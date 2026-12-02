defmodule NetRunner.Process.Protocol do
  @moduledoc false

  alias NetRunner.Process.Options

  # Single Elixir-side owner of the shepherd <-> BEAM wire protocol. The C
  # counterpart is c_src/protocol.h — any frame change must touch both files
  # and nowhere else. Mirror of protocol.h's frame table:
  #
  #   Direction: BEAM -> Shepherd
  #     CMD_KILL          [0x01] [signal_number: 1 byte]
  #     CMD_CLOSE_STDIN   [0x02] (no payload)
  #     CMD_SET_WINSIZE   [0x03] [rows: 2 bytes] [cols: 2 bytes] (big-endian)
  #     CMD_HANDOFF_ACK   [0x04] (handshake only)
  #
  #   Direction: Shepherd -> BEAM
  #     MSG_CHILD_STARTED [0x80] [pid: 4 bytes, big-endian]
  #     MSG_CHILD_EXITED  [0x81] [status: 4 bytes, big-endian]
  #     MSG_ERROR         [0x82] [length: 2 bytes, big-endian] [message: N bytes]

  @msg_child_started 0x80
  @msg_child_exited 0x81
  @msg_error 0x82

  @cmd_kill 0x01
  @cmd_close_stdin 0x02
  @cmd_set_winsize 0x03
  @cmd_handoff_ack 0x04

  # --- BEAM -> shepherd command encoders ---

  @doc """
  Encodes CMD_KILL for a resolved signal number (one byte on the wire).
  Limited to 1..31, the range the shepherd honours (`handle_command`), so an
  out-of-range signal fails here instead of being silently dropped there.
  """
  def kill(sig_num) when is_integer(sig_num) and sig_num in 1..31 do
    <<@cmd_kill, sig_num::8>>
  end

  @doc "Encodes CMD_CLOSE_STDIN."
  def close_stdin, do: <<@cmd_close_stdin>>

  @doc "Encodes CMD_SET_WINSIZE. Rows/cols must fit the 2-byte fields."
  def set_winsize(rows, cols) when rows in 0..65_535 and cols in 0..65_535 do
    <<@cmd_set_winsize, rows::big-16, cols::big-16>>
  end

  @doc "Commits the handoff and permits the shepherd to open the exec gate."
  def handoff_ack, do: <<@cmd_handoff_ack>>

  # --- shepherd -> BEAM frame parsing ---

  @doc """
  Parses a single frame out of a buffer without touching the socket.

  Returns `{:ok, result, rest}`, `:incomplete` when more bytes are needed, or
  `{:error, {:unknown_message, byte}}` for an unrecognised opcode.
  """
  def parse_uds_message(<<@msg_child_exited, status::big-unsigned-32, rest::binary>>) do
    {:ok, {:child_exited, status}, rest}
  end

  def parse_uds_message(<<@msg_error, len::big-unsigned-16, msg::binary-size(len), rest::binary>>) do
    {:ok, {:shepherd_error, msg}, rest}
  end

  # A second MSG_CHILD_STARTED should never arrive, but skipping it keeps the
  # parser making progress instead of stalling on a byte it will never consume.
  def parse_uds_message(<<@msg_child_started, _pid::big-unsigned-32, rest::binary>>) do
    parse_uds_message(rest)
  end

  def parse_uds_message(<<byte, _::binary>>)
      when byte not in [@msg_child_started, @msg_child_exited, @msg_error] do
    {:error, {:unknown_message, byte}}
  end

  def parse_uds_message(_partial), do: :incomplete

  # recvmsg consumes exactly the SCM_RIGHTS filler. Every subsequent read
  # is sized to the current frame and shares the handoff's absolute deadline.
  @doc false
  def recv_child_started(socket, deadline) do
    case recv_exact(socket, 1, deadline) do
      {:ok, <<@msg_child_started>>} ->
        with {:ok, <<pid::big-32>>} <- recv_exact(socket, 4, deadline), do: {:ok, pid}

      {:ok, <<@msg_child_exited>>} ->
        with {:ok, <<status::big-32>>} <- recv_exact(socket, 4, deadline),
             do: {:error, {:child_exited_immediately, status}}

      {:ok, <<@msg_error>>} ->
        recv_handoff_error(socket, deadline)

      {:ok, byte} ->
        {:error, {:unexpected_message, byte}}

      {:error, _} = error ->
        error
    end
  end

  @doc false
  def recv_handoff_error(socket, deadline) do
    with {:ok, <<size::big-16>>} <- recv_exact(socket, 2, deadline),
         {:ok, msg} <- recv_exact(socket, size, deadline) do
      {:error, {:shepherd_error, msg}}
    end
  end

  defp recv_exact(_socket, 0, _deadline), do: {:ok, <<>>}

  defp recv_exact(socket, size, deadline) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    case :socket.recv(socket, size, [], timeout) do
      {:ok, _data} = ok -> ok
      {:error, {reason, _partial}} -> {:error, {:recv_failed, reason}}
      {:error, reason} -> {:error, {:recv_failed, reason}}
    end
  end

  # --- BEAM -> shepherd process launch: argv ---

  @doc """
  Builds the shepherd's argv (after the executable) and the port
  environment for validated spawn `opts`. Mirrors `parse_args` in
  c_src/shepherd.c. Returns `{argv, port_env}`, `port_env` being `nil` when
  the BEAM's environment is inherited unchanged.
  """
  def shepherd_argv(uds_path, cmd, args, opts) do
    kill_timeout = Keyword.get(opts, :kill_timeout, Options.default_kill_timeout())

    # --token-fd, not --token <hex>: argv is world-readable via
    # /proc/<pid>/cmdline (Linux) and same-uid readable via KERN_PROCARGS2
    # (macOS), which is exactly the attacker the token exists to stop. The
    # token travels over the private fd-3 port channel instead.
    flags =
      ["--kill-timeout", to_string(kill_timeout), "--token-fd"] ++
        flag_if(Keyword.get(opts, :pty, false), ["--pty"]) ++
        value_flag("--cgroup-path", Keyword.get(opts, :cgroup_path)) ++
        value_flag("--cwd", Keyword.get(opts, :cwd)) ++
        flag_if(Keyword.get(opts, :no_new_privs, false), ["--no-new-privs"]) ++
        flag_if(Keyword.get(opts, :pipe_size, :grown) == :default, ["--default-pipe-size"])

    {environment_flags, port_environment} = environment_options(Keyword.get(opts, :env, nil))

    # "--" ends shepherd option parsing: a cmd beginning with "-" must reach
    # execvp verbatim, never be read as a shepherd flag (--cgroup-path,
    # --kill-timeout, --pty, --cwd, --replace-env, --no-new-privs).
    {[uds_path | flags ++ environment_flags] ++ ["--", cmd | args], port_environment}
  end

  defp flag_if(true, flags), do: flags
  defp flag_if(_, _flags), do: []

  defp value_flag(_flag, nil), do: []
  defp value_flag(flag, value), do: [flag, value]

  # The port interprets env charlists in the VM's native filename encoding:
  # under :utf8 each element is a codepoint, under :latin1 each element is one
  # byte. Byte lists on a UTF-8 VM double-encode non-ASCII text (`é` arrives as
  # c3 83 c2 a9); codepoint lists on a latin1 VM corrupt it (`é` arrives as
  # e9) or raise above U+00FF. Either way the child gets the binary's bytes.
  defp format_env(env) do
    Enum.map(env, fn
      {name, nil} -> {env_chars(name), false}
      {name, value} -> {env_chars(name), env_chars(value)}
    end)
  end

  defp env_chars(binary) do
    case :file.native_name_encoding() do
      :utf8 -> String.to_charlist(binary)
      :latin1 -> :binary.bin_to_list(binary)
    end
  end

  defp environment_options(nil), do: {[], nil}

  # Replacement mode uses two layers. The shepherd's --replace-env allowlist
  # is authoritative for the child: it drops every name outside the selection
  # just before fork, so the result does not depend on timing. In addition,
  # every variable in an :os.env/0 snapshot that the caller did not select is
  # unset (`false`) in the port environment, so the shepherd itself normally
  # never holds ambient values such as RELEASE_COOKIE. A variable put into the
  # BEAM environment between the snapshot and Port.open reaches the shepherd
  # but is still filtered out of the child.
  defp environment_options({:replace, environment}) do
    selected = format_env(environment)
    selected_names = MapSet.new(selected, fn {name, _value} -> name end)

    unset =
      for {name, _value} <- :os.env(), not MapSet.member?(selected_names, name), do: {name, false}

    kept_names = for {name, value} <- environment, value != nil, do: name
    flags = ["--replace-env", Integer.to_string(length(kept_names)) | kept_names]
    {flags, unset ++ selected}
  end

  defp environment_options(environment), do: {[], format_env(environment)}
end

defmodule NetRunner do
  @moduledoc """
  Safe OS process execution for Elixir.

  Combines NIF-based async I/O with a persistent shepherd binary to guarantee
  zero zombie processes, even under BEAM SIGKILL.

  ## Quick start

      # Simple command execution
      {output, 0} = NetRunner.run(~w(echo hello))

      # Streaming with input
      NetRunner.stream!(~w(cat), input: "hello world")
      |> Enum.to_list()
      # => ["hello world"]

      # Piping data through a command
      NetRunner.stream!(~w(wc -c), input: "hello")
      |> Enum.join()
      # => "       5\\n"
  """

  alias NetRunner.InputWriter
  alias NetRunner.Process, as: Proc
  alias NetRunner.Process.Options
  alias NetRunner.Stream, as: NRStream

  @doc """
  Runs a command and collects all output.

  Accepts either a command list `[executable | args]` or a `%NetRunner.Command{}` struct.

  Returns `{output, exit_status}` where output is the concatenated stdout.
  With `stderr: :capture` the shape becomes `{output, exit_status, stderr}`,
  where `stderr` is the retained stderr tail.

  Malformed options are programmer errors and raise `ArgumentError` — unknown
  keys (`Keyword.validate!/2`) as well as invalid values (`:output`,
  `:input_buffer`, `:stderr`, `:stderr_tail_bytes`, `:cgroup_path`, `:cwd`,
  `:env`, `:no_new_privs`, `:kill_timeout`, `:timeout`, `:max_output_size`).
  Runtime spawn failures (an invalid command, shepherd errors) return
  `{:error, reason}` instead. This convention holds at every NetRunner entry point.

  ## Options

    * `:stderr` - `:consume` (default, drained internally so the child never
      blocks on a full stderr pipe), `:capture` (drained the same way, and the
      retained tail is returned as a third element in the result tuple) or
      `:disabled` (drained and discarded). PTY output stays merged. In
      `:consume`/`:capture` mode only the most recent `:stderr_tail_bytes`
      are retained (see `NetRunner.Process.stderr_tail/1`).
    * `:stderr_tail_bytes` - cap (bytes) on the retained stderr tail. Default
      `8192`, max `1_048_576`. `0` retains nothing. The tail is raw bytes and
      may begin mid-character, so treat it as diagnostic text, not valid UTF-8.
    * `:input` - data to write to stdin. A binary or any `Enumerable` of
      iodata chunks — the same shapes `stream!/2` accepts. Written by a
      concurrent task while stdout is being read, so an input larger than the
      OS pipe buffers does not deadlock. Stdin is closed after the last chunk.
      If the enumerable raises, throws or exits part-way, the child is
      SIGKILLed (its input was incomplete) and the failure propagates to the
      caller through the writer task's link. A caller that traps exits gets
      `{:error, {:input_failed, reason}}` instead.
    * `:input_buffer` - bytes of stdin coalescing for a *lazy* `:input`
      enumerable. `0` (default) writes through element-by-element —
      interactive stdin (a PTY REPL fed by a `Stream`) depends on that
      granularity. A positive value batches elements into writes of up to
      that many bytes (elements are never split), trading stdin latency for
      throughput — `input_buffer: 65_536` makes `File.stream!` line input
      cheap. Eager lists always coalesce; a plain binary is a single write.
    * `:timeout` - milliseconds to wait for I/O and child exit, from `0` to
      `4_294_967_295`. `nil` (default) and `:infinity` mean no timeout.
      The wait starts after input preparation, process spawn and I/O task
      setup. On timeout, returns `{:error, :timeout}` after cleanup; a child
      that ignores SIGTERM gets up to `:kill_timeout` (default 5 000 ms)
      before SIGKILL.
    * `:max_output_size` - non-negative limit on collected stdout bytes, or
      `nil` (default) for no limit. Exceeding it kills the process and returns
      `{:error, {:max_output_exceeded, partial_output}}` with the first
      `:max_output_size` bytes as a binary. `0` accepts only empty stdout.
    * `:cwd` - working directory for the child. Defaults to the BEAM working
      directory. Relative values use the BEAM working directory as their base.
      The child resolves relative paths and executables from `:cwd`. A failed
      directory change returns `{:error, {:shepherd_error, reason}}`. This
      option does not change `PWD`. `:cwd` must come from trusted input: with a
      relative command or relative `PATH` entries it selects which file runs.
    * `:output` - result shape for collected stdout: `:binary` (default)
      concatenates chunks into one binary; `:iodata` returns the collected
      chunks as iodata and skips the final flatten — for a 64 MiB output
      that flatten is an extra full-size allocation and copy. Pass the
      iodata straight to `File.write!/2`, a socket, or
      `IO.iodata_to_binary/1` when you do need a binary.
    * `:env` - child environment changes as a map or a list of `{name, value}`
      pairs. A binary value sets a variable. `nil` and `""` remove it. Names
      and values must contain valid UTF-8 and no NUL. Names must not contain
      `=`. **The child's executable is resolved against the modified `PATH`.**
      `:env` must come from trusted input: never build `PATH` from untrusted
      input, and note that an absolute command path does not make untrusted
      `:env` safe (`LD_PRELOAD`, `DYLD_INSERT_LIBRARIES`, `BASH_ENV`, ...).
      Wrap the input in `{:replace, environment}` to remove every unselected
      variable; in that mode, leaving out `PATH` means only commands
      containing `/` can run. Other mode tags raise `ArgumentError`.
    * `:no_new_privs` - when `true`, the child calls
      `prctl(PR_SET_NO_NEW_PRIVS, 1)` before exec, so neither it nor anything
      it executes can gain privileges through setuid/setgid binaries or file
      capabilities. Linux only; `true` raises `ArgumentError` elsewhere.
      Default `false`. Must be a boolean.
    * `:pipe_size` - `:grown` (default) lets the shepherd grow the Linux
      pipes (stdout 1 MiB, stdin/stderr 256 KiB) for throughput; `:default`
      keeps the kernel's 64 KiB. Grown pipes are charged to the user's
      `pipe-user-pages-soft` budget for as long as they live, so long-lived,
      low-volume children should use `:default` (`NetRunner.Daemon` does).
      No effect off Linux.

  Also accepted and passed through to the underlying process: `:pty`,
  `:cgroup_path`, `:kill_timeout`.

  ## Spawn errors

    * `{:error, {:shepherd_spawn_failed, reason}}` - the shepherd did not
      start or exited before connecting. `reason` is `{:exit_status, n}`, a
      port exit reason, or a message string when `Port.open/2` itself raised
      (for example an argument list or environment over the OS limit).
    * `{:error, {:shepherd_error, message}}` - the shepherd connected but
      could not start the child (`chdir`, cgroup setup, `fork`, ...).
    * `{:error, :shepherd_connect_timeout}` - no authenticated shepherd
      connection within 10 s.
    * `{:error, {:accept_aborted, reason}}` - the spawn's UDS listener was
      torn down while waiting for the shepherd.
    * `{:error, :handoff_timeout}` or `{:error, {:recvmsg_failed, reason}}` -
      the descriptor handoff from the shepherd did not complete within 10 s.
      The command was not run.
    * `{:error, {:cgroup_cleanup_unconfirmed, reason, cause}}` - a
      `:cgroup_path` spawn failed with `reason`, and the removal of its
      cgroup could not be confirmed (`cause`).

  ## Examples

      {output, 0} = NetRunner.run(~w(echo hello))
      {"hello\\n", 0} = {output, 0}

      {_out, 1, stderr} = NetRunner.run(["sh", "-c", "echo oops >&2; exit 1"], stderr: :capture)

      {output, 0} = NetRunner.run(~w(cat), input: "from stdin")

      {:error, :timeout} = NetRunner.run(~w(sleep 100), timeout: 100)

      {:error, {:max_output_exceeded, _partial}} =
        NetRunner.run(["sh", "-c", "yes"], max_output_size: 1000)

      # With a Command struct:
      cmd = NetRunner.Command.new("echo", ["hello"], timeout: 5_000)
      {output, 0} = NetRunner.run(cmd)
  """
  @run_opts [
    :input,
    :input_buffer,
    :timeout,
    :max_output_size,
    :output,
    :cwd,
    :stderr,
    :stderr_tail_bytes,
    :pty,
    :cgroup_path,
    :kill_timeout,
    :env,
    :no_new_privs,
    :pipe_size
  ]

  @spec run(NetRunner.Command.t() | [String.t()], keyword()) ::
          {binary() | iodata(), non_neg_integer()}
          | {binary() | iodata(), non_neg_integer(), binary()}
          | {:error, term()}
  def run(command, opts \\ [])

  def run(%NetRunner.Command{} = command, opts) do
    {cmd, args, merged_opts} = NetRunner.Command.to_cmd_args_opts(command, opts)
    run_impl(cmd, args, merged_opts)
  end

  def run([], _opts), do: {:error, {:invalid_cmd, "empty command"}}

  def run([cmd | args], opts) do
    run_impl(cmd, args, opts)
  end

  # Largest finite `receive ... after` timeout supported across our OTP range.
  @max_timeout_ms 4_294_967_295

  defp run_impl(cmd, args, opts) do
    opts = Keyword.validate!(opts, @run_opts)
    # Eager lists coalesce (and are validated) here, before anything is
    # spawned, so a malformed list raises with no child to leak.
    input = InputWriter.prepare(Keyword.get(opts, :input, nil))
    input_buffer = InputWriter.validate_buffer!(Keyword.get(opts, :input_buffer, 0))
    timeout = validate_timeout!(Keyword.get(opts, :timeout))
    max_output_size = validate_output_size!(Keyword.get(opts, :max_output_size))
    output = validate_output!(Keyword.get(opts, :output, :binary))
    capture_stderr? = Keyword.get(opts, :stderr, :consume) == :capture

    validate_pty_combination!(opts, capture_stderr?)

    process_opts =
      opts
      |> Keyword.drop([:input, :input_buffer, :timeout, :max_output_size, :output])
      # run/2 never hands the pid out, so the caller's death must tear the
      # Process down — without an owner monitor a killed caller leaks the
      # GenServer, Watcher and child for the VM's lifetime.
      |> Keyword.put(:owner, self())
      |> Options.discard_disabled_stderr!()
      |> then(fn process_opts ->
        # :capture is run/2 sugar over :consume — the Process level only
        # knows :consume/:disabled; run/2 reads the tail back at the end.
        if capture_stderr?,
          do: Keyword.put(process_opts, :stderr, :consume),
          else: process_opts
      end)

    io = %{
      input: input,
      input_buffer: input_buffer,
      max_output_size: max_output_size,
      output: output,
      capture_stderr?: capture_stderr?,
      # The SIGTERM grace on run/2's own timeout/error path; same option and
      # default as the shepherd's escalation (issue #28).
      kill_timeout: Keyword.get(opts, :kill_timeout, Options.default_kill_timeout())
    }

    case Proc.start(cmd, args, process_opts) do
      {:ok, pid} ->
        run_with_pid(pid, timeout, io)

      {:error, _reason} = error ->
        error
    end
  end

  # PTY folds stderr into the master fd, so a captured tail would always be
  # "". And a PTY cannot signal end of :input: the master is one
  # bidirectional fd, closing the BEAM's dup does not hang up the terminal,
  # so a child reading to EOF would wait forever. Reject both rather than
  # silently ignore them, like every other option.
  defp validate_pty_combination!(opts, capture_stderr?) do
    if Keyword.get(opts, :pty, false) do
      if capture_stderr? do
        raise ArgumentError, "stderr: :capture is not supported with pty: true"
      end

      if Keyword.get(opts, :input) != nil do
        raise ArgumentError,
              ":input is not supported with pty: true (a PTY has no stdin EOF); " <>
                "use NetRunner.Process.write/2 on a pty process instead"
      end
    end

    :ok
  end

  defp validate_timeout!(timeout) when timeout in [nil, :infinity], do: :infinity
  defp validate_timeout!(ms) when is_integer(ms) and ms in 0..@max_timeout_ms, do: ms

  defp validate_timeout!(other) do
    raise ArgumentError,
          ":timeout must be nil, :infinity or an integer in 0..#{@max_timeout_ms} (ms), " <>
            "got: #{inspect(other)}"
  end

  defp validate_output_size!(nil), do: nil
  defp validate_output_size!(bytes) when is_integer(bytes) and bytes >= 0, do: bytes

  defp validate_output_size!(other) do
    raise ArgumentError,
          ":max_output_size must be nil or a non-negative integer (bytes), got: #{inspect(other)}"
  end

  defp validate_output!(mode) when mode in [:binary, :iodata], do: mode

  defp validate_output!(other) do
    raise ArgumentError, ":output must be :binary or :iodata, got: #{inspect(other)}"
  end

  defp run_with_pid(pid, timeout, io) do
    # The writer runs concurrently with the reader. Writing to completion
    # first deadlocks any filter command once the input exceeds
    # stdin_buffer + stdout_buffer (~128 KiB on macOS): the child fills its
    # stdout pipe, blocks in write(2), and therefore stops draining stdin,
    # while we are blocked filling stdin.
    #
    # It starts HERE, in the caller, not inside run_io: a closure copies
    # everything it captures into the process it spawns, so a lazy :input
    # (and the terms it captures, e.g. the list behind a Stream.map/2) used to
    # be copied twice — into the run_io task and again into the writer task
    # it started. Now it crosses one boundary, and run_io's closure carries
    # no input at all. Task.async links the writer to the caller exactly as
    # the run_io task already was, so a writer crash propagates the same way.
    writer = InputWriter.start(pid, io.input, io.input_buffer)
    run_with_writer(pid, writer, timeout, %{io | input: nil})
  after
    # The owner may rescue an exception and keep running; its monitor is
    # not a substitute for releasing this server and its shepherd here.
    Proc.stop(pid)
  end

  defp run_with_writer(pid, writer, timeout, io) do
    task = Task.async(fn -> run_io(pid, io) end)
    started = System.monotonic_time(:millisecond)
    reply = await_reader(task, timeout)
    result = handle_run_result(reply, pid, io.kill_timeout)

    # Reaped by its owner. :done only after a natural end of output, and the
    # join never runs past what is left of :timeout; on a timeout or error the
    # child is being killed and nothing is left to write. A failed :input
    # outranks the output of the child it was meant for.
    if match?({:error, _}, result) do
      InputWriter.reap(writer, :halted)
      result
    else
      with :ok <- InputWriter.reap(writer, :done, remaining_ms(timeout, started)), do: result
    end
  catch
    kind, reason ->
      InputWriter.reap(writer, :halted)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp await_reader(task, timeout) do
    Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill)
  catch
    kind, reason ->
      Task.shutdown(task, :brutal_kill)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp remaining_ms(:infinity, _started), do: :infinity

  defp remaining_ms(timeout, started),
    do: max(timeout - (System.monotonic_time(:millisecond) - started), 0)

  defp handle_run_result({:ok, {output, exit_status}}, _pid, _kill_timeout)
       when (is_binary(output) or is_list(output)) and is_integer(exit_status) do
    {output, exit_status}
  end

  defp handle_run_result({:ok, {output, exit_status, stderr}}, _pid, _kill_timeout)
       when (is_binary(output) or is_list(output)) and is_integer(exit_status) and
              is_binary(stderr) do
    {output, exit_status, stderr}
  end

  defp handle_run_result({:ok, {:error, _} = error}, pid, kill_timeout) do
    kill_and_cleanup(pid, kill_timeout)
    error
  end

  defp handle_run_result(nil, pid, kill_timeout) do
    kill_and_cleanup(pid, kill_timeout)
    {:error, :timeout}
  end

  defp handle_run_result({:exit, reason}, pid, kill_timeout) do
    kill_and_cleanup(pid, kill_timeout)
    {:error, {:task_crashed, reason}}
  end

  @doc """
  Creates a stream for incremental I/O with the command.

  Accepts either a command list `[executable | args]` or a `%NetRunner.Command{}` struct.

  Returns a `Stream` that yields stdout binary chunks. Raises
  `NetRunner.Error` on process start failure and on a mid-stream read error.

  ## Options

    * `:input` - data to write to stdin (binary or any `Enumerable` of
      iodata). If the enumerable raises, throws or exits part-way, the child
      is SIGKILLed and the failure propagates through the writer task's
      link; a consumer that traps exits gets a `NetRunner.Error` whose
      reason is `{:input_failed, reason}` when the stream ends
    * `:input_buffer` - bytes of stdin coalescing for a lazy `:input`
      enumerable; `0` (default) writes through element-by-element (what
      interactive stdin wants), a positive value batches elements into
      writes of up to that many bytes for throughput. Eager lists always
      coalesce.
    * `:stderr` - `:consume` (default) or `:disabled` (drain and discard);
      with a PTY, stderr is part of the streamed output
    * `:stderr_tail_bytes` - cap on the retained stderr tail, as in `run/2`
    * `:pty`, `:cgroup_path`, `:kill_timeout` - passed through to the
      underlying `NetRunner.Process`, as in `run/2`
    * `:cwd`, `:env`, `:no_new_privs`, `:pipe_size` - as in `run/2`
    * `:name`, `:owner` - passed to `NetRunner.Process.start_link/3`; the
      stream re-registers the consumer as owner once iteration starts

  `:timeout` and `:max_output_size` are `run/2`-only options and are rejected
  here — a lazy stream has no single wall-clock to bound. Unknown options
  raise `ArgumentError`.

  ## Examples

      # Stream through a command
      NetRunner.stream!(~w(sort))
      |> Enum.to_list()

      # With input
      NetRunner.stream!(~w(tr a-z A-Z), input: "hello")
      |> Enum.join()
      # => "HELLO"

      # With a Command struct:
      cmd = NetRunner.Command.new("cat", [], input: "hello")
      NetRunner.stream!(cmd) |> Enum.to_list()
  """
  @spec stream!(NetRunner.Command.t() | [String.t()], keyword()) :: Enumerable.t()
  def stream!(command, opts \\ [])

  def stream!(%NetRunner.Command{} = command, opts) do
    {cmd, args, merged_opts} = NetRunner.Command.to_cmd_args_opts(command, opts)
    NRStream.stream!(cmd, args, merged_opts)
  end

  def stream!([], _opts) do
    # Wrapped in :spawn_failed like every other spawn-stage failure raised
    # by the bang variants, so callers branching on e.reason see one shape.
    raise NetRunner.Error, reason: {:spawn_failed, {:invalid_cmd, "empty command"}}
  end

  def stream!([cmd | args], opts) do
    NRStream.stream!(cmd, args, opts)
  end

  @doc """
  Like `stream!/2` but returns `{:ok, stream}` or `{:error, reason}`.

  Accepts either a command list `[executable | args]` or a `%NetRunner.Command{}` struct.
  """
  @spec stream(NetRunner.Command.t() | [String.t()], keyword()) ::
          {:ok, Enumerable.t()} | {:error, term()}
  def stream(command, opts \\ [])

  def stream(%NetRunner.Command{} = command, opts) do
    {cmd, args, merged_opts} = NetRunner.Command.to_cmd_args_opts(command, opts)
    NRStream.stream(cmd, args, merged_opts)
  end

  def stream([], _opts), do: {:error, {:invalid_cmd, "empty command"}}

  def stream([cmd | args], opts) do
    NRStream.stream(cmd, args, opts)
  end

  # --- Private ---

  defp read_all_with_limits(pid, max_output_size, output_mode) do
    read_all_loop(pid, max_output_size, output_mode, 0, [])
  end

  defp read_all_loop(pid, max_size, output_mode, collected, acc) do
    case Proc.read_batch(pid) do
      {:ok, chunks} ->
        new_collected = collected + chunks_size(chunks)

        if max_size && new_collected > max_size do
          # Flatten exactly the first max_size bytes: `acc` holds `collected`
          # (≤ max_size) of them, the rest come from this batch. Flattening a
          # list always builds a fresh binary, so the partial pins nothing; a
          # binary_part of the whole flattened buffer kept up to max_size plus
          # one read alive for as long as the caller held the error (PERF-5).
          # The partial is always a binary, whatever the :output mode.
          partial = IO.iodata_to_binary([acc | take_bytes(chunks, max_size - collected)])
          {:error, {:max_output_exceeded, partial}}
        else
          # Nested iodata — no Enum.reverse, no per-batch list rebuild; the
          # single flatten (if :binary mode asks for one) happens at :eof.
          read_all_loop(pid, max_size, output_mode, new_collected, [acc | chunks])
        end

      :eof ->
        {:ok, finalize_output(acc, output_mode)}

      {:error, _} ->
        # Intentional (long-standing run/2 shape, unlike stream!'s raise):
        # :closed / :process_exited are ordinary end-of-output for a child
        # that died mid-stream, and the exit status the caller receives is
        # what reports the failure. A genuine read fault surfaces the same
        # way — as truncated output plus the child's status — rather than
        # discarding everything already collected.
        {:ok, finalize_output(acc, output_mode)}
    end
  end

  defp finalize_output(acc, :binary), do: IO.iodata_to_binary(acc)
  defp finalize_output(acc, :iodata), do: acc

  defp chunks_size(chunks), do: Enum.reduce(chunks, 0, &(byte_size(&1) + &2))

  # The first `n` bytes of `chunks` as iodata (n < their total).
  defp take_bytes([chunk | rest], n) when byte_size(chunk) < n,
    do: [chunk | take_bytes(rest, n - byte_size(chunk))]

  defp take_bytes([chunk | _rest], n), do: [binary_part(chunk, 0, n)]

  defp run_io(pid, io) do
    case read_all_with_limits(pid, io.max_output_size, io.output) do
      {:ok, output} ->
        {:ok, exit_status} = Proc.await_exit(pid)

        if io.capture_stderr? do
          # Read the tail only after the exit: the server drains whatever
          # stderr is still buffered before await_exit/2 replies.
          {output, exit_status, Proc.stderr_tail(pid)}
        else
          {output, exit_status}
        end

      {:error, _} = error ->
        error
    end
  end

  defp kill_and_cleanup(pid, kill_timeout) do
    # SIGTERM, wait the caller's :kill_timeout, then SIGKILL (the shepherd
    # SIGKILLs the whole group). No wait after the SIGKILL: Proc.stop/1
    # follows and the shepherd reaps.
    Proc.shutdown(pid, kill_timeout, 0)
    :ok
  end
end

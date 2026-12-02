defmodule NetRunner.Process do
  @moduledoc """
  GenServer managing a single OS process lifecycle.

  Handles read/write on pipes, graceful shutdown, and exit status tracking.
  Uses NIF-backed async I/O with `enif_select` for backpressure.

  In pipe mode with `stderr: :consume`, `await_exit/2` returns after the
  server has accounted for stderr already buffered at exit. `stderr_tail/1`
  then contains the final retained bytes in write order. The server does not
  wait for EOF from descendants that inherited stderr, or include their
  later writes. With `stderr: :disabled`, callers still read stderr themselves.

  ## PTY mode

  Pass `pty: true` to get a pseudo-terminal. This is for **interactive and
  long-running programs** (shells, REPLs, curses apps). Key differences from
  pipe mode:

    * No independent stdin close — the PTY is a single bidirectional FD.
      Use `kill/2` to terminate the process.
    * The terminal echoes input back, so reads include what you wrote.
    * Fast-exiting commands may lose output if you don't read immediately —
      the PTY buffer is torn down when the slave side closes.
    * For simple commands, use pipe mode (the default).
  """

  use GenServer

  require Logger

  alias NetRunner.Nif
  alias NetRunner.Process.{Cgroup, Exec, Operations, Options, Pipe, Protocol, Stats}
  alias NetRunner.Signal

  # Exactly the size of nif_read's stack buffer, and one macOS pipe buffer
  # (grown capacity). Linux pipes are grown to 1 MiB by the shepherd
  # (F_SETPIPE_SZ, best effort), so there a saturated pipe takes ~16 reads to
  # drain — still cheap, since each read is a full 64 KiB. The bounds remain
  # load-bearing: 65_535 leaves one byte in a saturated macOS pipe and costs a
  # whole extra GenServer round trip per chunk (+42% wall time on a 64 MiB
  # read), and anything above 65_536 falls off the NIF's stack fast path into
  # enif_alloc_binary + shrink. Do NOT change without a benchmark. See
  # docs/decisions.md.
  @default_read_size 65_536

  # Chunks a single stderr drain pass may consume before yielding back to
  # `receive`. @default_read_size each, so ~1 MiB per pass and one extra
  # message per MiB. Without a bound, consume_stderr/1 recurses inside
  # handle_info for as long as the pipe keeps producing and every concurrent
  # handle_call waits behind it.
  #
  # This and @write_budget are defaults for the undocumented
  # :stderr_drain_chunks / :write_budget start options, which exist so tests
  # can force the yield paths with a budget of 1. Neither is benchmark-pinned.
  @stderr_drain_chunks 16

  # Successful write(2) calls a single stdin write may issue before yielding
  # back to `receive` (mirrors @stderr_drain_chunks). A fast-draining child
  # otherwise keeps write_some/3 running for the whole payload and every
  # concurrent handle_call — kill/2 included — waits behind it. On yield the
  # caller stays parked and the remaining sub-binary resumes via self-send.
  @write_budget 16

  # Default max_chunks for read_batch/3 and read_stderr_batch/3: up to 1 MiB
  # per call, one Linux stdout pipe as the shepherd grows it. Independent of
  # the drain budget above, which merely shares the number.
  @read_batch_chunks 16

  # Stderr-tail reads smaller than this merge into the previous queue entry
  # (see push_tail_chunk/2), bounding per-entry overhead for tiny writes.
  @stderr_tail_coalesce_bytes 4_096

  # Graceful stop budget for stop/1. terminate/2 only closes FDs and a Port,
  # so this is a backstop against a wedged server, not an expected wait.
  @stop_timeout_ms 5_000

  # Largest portable finite BEAM receive timeout (unsigned 32-bit ms).
  @max_wait_timeout 0xFFFF_FFFF

  # --- Public API ---

  @doc """
  Starts the process GenServer linked to the caller.

  Malformed options — unknown keys or invalid values for `:stderr`,
  `:stderr_tail_bytes`, `:cgroup_path`, `:kill_timeout`, `:cwd`, `:env`,
  `:no_new_privs` or `:pipe_size` — are programmer errors and raise
  `ArgumentError` here, in the caller, matching every other NetRunner entry
  point. So do `:cgroup_path` and `no_new_privs: true` off Linux, where the
  isolation they ask for does not exist. `{:error, reason}` is reserved for
  runtime spawn failures (invalid command bytes, shepherd handshake errors,
  ...).

  `:cwd`, `:env`, `:no_new_privs` and `:pipe_size` behave as described in
  `NetRunner.run/2`.
  """
  @spec start_link(String.t(), [String.t()], keyword()) :: GenServer.on_start()
  def start_link(cmd, args \\ [], opts \\ []) do
    opts = validate_opts!(opts)
    gen_opts = Keyword.take(opts, [:name])
    GenServer.start_link(__MODULE__, {cmd, args, opts}, gen_opts)
  end

  @doc """
  Like `start_link/3` but without a link. Same option convention: malformed
  options raise `ArgumentError`; runtime spawn failures return
  `{:error, reason}`.
  """
  @spec start(String.t(), [String.t()], keyword()) :: GenServer.on_start()
  def start(cmd, args \\ [], opts \\ []) do
    opts = validate_opts!(opts)
    gen_opts = Keyword.take(opts, [:name])
    GenServer.start(__MODULE__, {cmd, args, opts}, gen_opts)
  end

  @doc """
  Validates spawn options as `start_link/3` does — unknown keys and bad
  values raise `ArgumentError` — and returns them. Exposed so wrappers such
  as `NetRunner.Daemon` can fail in their caller instead of inside `init/1`.
  """
  @spec validate_opts!(keyword()) :: keyword()
  def validate_opts!(opts), do: Options.validate!(opts)

  @doc """
  Stops the server, releasing its pipes, UDS socket and `Watcher` entry.

  Idempotent and safe on an already-dead server. Safe to call while the OS
  process is still running: `terminate/2` closes the pipes and the UDS, which
  the shepherd sees as POLLHUP and turns into a kill. Callers that want the
  child reaped first should `await_exit/2` (or `kill/2`) beforehand.

  Nothing else stops the server on its own — the owner monitor only fires when
  the owner dies — so any caller that holds a `NetRunner.Process` for a
  bounded span must call this or leak it.
  """
  @spec stop(GenServer.server()) :: :ok
  def stop(process) do
    if is_pid(process) and not Process.alive?(process) do
      :ok
    else
      GenServer.stop(process, :normal, @stop_timeout_ms)
    end
  catch
    :exit, _ -> :ok
  end

  @doc """
  Read from stdout. Blocks until data available or EOF.

  `max_bytes` is a request cap, not a promise: the NIF caps a single read at
  1 MiB (1_048_576 bytes), so a larger `max_bytes` still yields at most 1 MiB
  per call. Reads are "up to" `max_bytes` anyway, so the cap only shows up as
  extra round trips when a caller sizes reads to a >1 MiB pipe.

  With several callers parked reading the *same* pipe, wakeup order on
  readiness is arbitrary-but-sticky (map iteration order), not FIFO — the
  same bounded unfairness documented for concurrent `write/2` interleaving.
  """
  @spec read(GenServer.server(), pos_integer()) :: {:ok, binary()} | :eof | {:error, term()}
  def read(process, max_bytes \\ @default_read_size) do
    GenServer.call(process, {:read, :stdout, max_bytes}, :infinity)
  end

  @doc "Read from stderr. Same `max_bytes` cap and wakeup order as `read/2`."
  @spec read_stderr(GenServer.server(), pos_integer()) ::
          {:ok, binary()} | :eof | {:error, term()}
  def read_stderr(process, max_bytes \\ @default_read_size) do
    GenServer.call(process, {:read, :stderr, max_bytes}, :infinity)
  end

  @doc """
  Reads up to `max_chunks` chunks from stdout in one server round trip.

  Blocks like `read/2` until at least one chunk is available or EOF, but once
  the first chunk arrives it never waits for more: the batch stops at the
  first EAGAIN, so it cannot hold data back while the child is quiet.
  Returns `{:ok, chunks}` with chunks in read order. `:eof` (and read errors)
  are only returned when no data was collected in this call — a batch cut
  short by EOF is delivered and the *next* call returns `:eof`.

  `max_bytes` is capped at 1 MiB per chunk by the NIF, like `read/2`.
  """
  @spec read_batch(GenServer.server(), pos_integer(), pos_integer()) ::
          {:ok, [binary()]} | :eof | {:error, term()}
  def read_batch(process, max_bytes \\ @default_read_size, max_chunks \\ @read_batch_chunks) do
    GenServer.call(process, {:read_batch, :stdout, max_bytes, max_chunks}, :infinity)
  end

  @doc """
  Like `read_batch/3` but for stderr.

  Sensible when the internal stderr consumer is not running (`stderr:
  :disabled` — how `Daemon` drains); under `stderr: :consume` an external
  batch reader is safe but races the internal drain for chunks.
  """
  @spec read_stderr_batch(GenServer.server(), pos_integer(), pos_integer()) ::
          {:ok, [binary()]} | :eof | {:error, term()}
  def read_stderr_batch(
        process,
        max_bytes \\ @default_read_size,
        max_chunks \\ @read_batch_chunks
      ) do
    GenServer.call(process, {:read_batch, :stderr, max_bytes, max_chunks}, :infinity)
  end

  @doc """
  Write to stdin. Accepts iodata; normalised to a binary here, at the API
  boundary, so the NIF and the write loop deal in binaries only.

  A payload is not atomic against concurrent writers: a budget yield or a
  full-pipe park lets another caller's write splice between this payload's
  chunks. Serialise externally (as `Daemon` does via its forwarder) when
  payload atomicity matters.
  """
  @spec write(GenServer.server(), iodata()) :: :ok | {:error, term()}
  def write(process, data) do
    GenServer.call(process, {:write, IO.iodata_to_binary(data)}, :infinity)
  end

  @doc """
  Close stdin.

  In pipe mode the child sees EOF once both the BEAM's and the shepherd's
  write ends are closed (this call closes both). In PTY mode it only closes
  the BEAM's duplicate of the master fd: the terminal stays open, so the
  child does NOT see EOF; end a PTY child with `kill/2` instead.
  """
  @spec close_stdin(GenServer.server()) :: :ok | {:error, term()}
  def close_stdin(process) do
    GenServer.call(process, :close_stdin)
  end

  @doc "Send a signal to the OS process."
  @spec kill(GenServer.server(), atom() | pos_integer(), timeout()) :: :ok | {:error, term()}
  def kill(process, signal \\ :sigterm, timeout \\ 5_000) do
    GenServer.call(process, {:kill, signal}, timeout)
  end

  @doc """
  Graceful shutdown with escalation: SIGTERM, wait up to `term_grace_ms`,
  then SIGKILL and (when `kill_grace_ms > 0`) wait again.

  Returns `{:ok, exit_status}` when the exit was observed within the grace,
  `:timeout` otherwise. Safe on an already-dead or already-exited server —
  every call in here traps `:exit`.

  This is the single owner of the SIGTERM→SIGKILL ladder; do not hand-roll
  it at call sites.
  """
  @spec shutdown(GenServer.server(), non_neg_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | :timeout
  def shutdown(process, term_grace_ms, kill_grace_ms) do
    safe_signal(process, :sigterm)

    case safe_await_exit(process, term_grace_ms) do
      {:ok, _} = ok ->
        ok

      :timeout ->
        safe_signal(process, :sigkill)

        if kill_grace_ms > 0 do
          safe_await_exit(process, kill_grace_ms)
        else
          :timeout
        end
    end
  end

  defp safe_signal(process, signal) do
    # Short call timeout: shutdown/3 is used inside Daemon.terminate/2 whose
    # whole budget is 5 s — a wedged server must not consume it in one call.
    kill(process, signal, 1_000)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp safe_await_exit(process, timeout) do
    # await_exit only ever returns {:ok, status}; a timeout surfaces as an
    # :exit from GenServer.call, caught below.
    await_exit(process, timeout)
  catch
    :exit, _ -> :timeout
  end

  @doc """
  Wait for the process to exit. Returns `{:ok, exit_status}`.

  A finite timeout exits the caller like `GenServer.call/3`; abandoning the
  wait does not stop the OS process or affect other waiters.
  Finite timeouts are milliseconds in `0..4_294_967_295`; use `:infinity`
  for an unbounded wait.
  """
  @spec await_exit(GenServer.server(), timeout()) :: {:ok, non_neg_integer()}
  def await_exit(process, timeout \\ :infinity)

  def await_exit(process, :infinity), do: GenServer.call(process, :await_exit, :infinity)

  def await_exit(_process, timeout) when is_integer(timeout) and timeout > @max_wait_timeout do
    raise ArgumentError, "await_exit timeout exceeds #{@max_wait_timeout} milliseconds"
  end

  def await_exit(process, timeout) when is_integer(timeout) and timeout >= 0 do
    # GenServer.call starts its receive timeout after name resolution, which
    # can itself block (e.g. a custom :via registry). Start the cleanup
    # deadline at the same boundary, and don't look the name up twice.
    target = GenServer.whereis(process)
    if is_nil(target), do: exit_await_call(:noproc, process, timeout)

    request = {:await_exit, timeout, System.monotonic_time(:millisecond) + timeout}

    try do
      GenServer.call(target, request, timeout)
    catch
      # The timeout belongs to the call, not the server's housekeeping
      # timer. Preserve its public exit reason without exposing the payload.
      :exit, {reason, {GenServer, :call, [^target, ^request, ^timeout]}} ->
        exit_await_call(reason, process, timeout)
    end
  end

  defp exit_await_call(reason, process, timeout) do
    exit({reason, {GenServer, :call, [process, :await_exit, timeout]}})
  end

  @doc "Get the OS PID."
  @spec os_pid(GenServer.server()) :: non_neg_integer() | nil
  def os_pid(process) do
    GenServer.call(process, :os_pid)
  end

  @doc "Check if the process is alive."
  @spec alive?(GenServer.server()) :: boolean()
  def alive?(process) do
    GenServer.call(process, :alive?)
  end

  @doc "Get accumulated stats. See `t:NetRunner.Process.Stats.t/0`."
  @spec stats(GenServer.server()) :: Stats.t()
  def stats(process) do
    GenServer.call(process, :stats)
  end

  @doc """
  Returns the retained tail of consumed stderr.

  In the default `:consume` stderr mode, stderr is drained to keep the child
  from blocking on a full pipe; only the most-recent `:stderr_tail_bytes`
  bytes (default 8 KB) are retained and returned here. Useful for diagnosing
  why a command failed.

  The tail is raw bytes and may begin mid-character if stderr was truncated,
  so treat it as diagnostic text rather than guaranteed-valid UTF-8. Returns
  `""` in `:disabled` mode.
  """
  @spec stderr_tail(GenServer.server()) :: binary()
  def stderr_tail(process) do
    GenServer.call(process, :stderr_tail)
  end

  @doc """
  Set PTY window size (rows, cols). Returns `{:error, :not_pty}` for a
  process started without `pty: true`. Values outside 0..65535 do not fit the
  2-byte protocol fields and are rejected.
  """
  @spec set_window_size(GenServer.server(), non_neg_integer(), non_neg_integer()) ::
          :ok | {:error, term()}
  def set_window_size(process, rows, cols)
      when is_integer(rows) and rows in 0..65_535 and is_integer(cols) and cols in 0..65_535 do
    GenServer.call(process, {:set_window_size, rows, cols})
  end

  def set_window_size(_process, _rows, _cols), do: {:error, :invalid_window_size}

  @doc """
  Re-registers the process whose death should tear this OS process down.

  Replaces any previous owner monitor rather than stacking on it.
  `NetRunner.Stream` uses this to move the monitor from the process that
  *built* the stream to the one actually consuming it — otherwise the builder
  finishing first SIGKILLs a child the consumer is still reading.
  """
  @spec set_owner(GenServer.server(), pid()) :: :ok
  def set_owner(process, owner) when is_pid(owner) do
    GenServer.call(process, {:set_owner, owner})
  end

  # --- GenServer Callbacks ---

  @impl true
  def init({cmd, args, opts}) do
    case Exec.spawn_process(cmd, args, opts) do
      {:ok, state} ->
        # Optionally monitor an "owner" process (typically the stream
        # consumer). If it dies before the OS process exits we kill the
        # OS process and stop cleanly instead of leaking a GenServer.
        owner_ref =
          case Keyword.get(opts, :owner) do
            pid when is_pid(pid) -> Process.monitor(pid)
            _ -> nil
          end

        state = %{
          state
          | stats: Stats.new(),
            owner_ref: owner_ref,
            write_budget: Keyword.get(opts, :write_budget, @write_budget),
            stderr_drain_chunks: Keyword.get(opts, :stderr_drain_chunks, @stderr_drain_chunks)
        }

        # Register with watcher for belt-and-suspenders cleanup. Keep the pid:
        # once the exit status is delivered the Watcher is told to stand down,
        # so it can never signal a reused OS pid after the child was reaped.
        watcher =
          case NetRunner.Watcher.watch(self(), state.os_pid) do
            {:ok, pid} -> pid
            _ -> nil
          end

        state = %{state | watcher: watcher}

        # Commit any initial stderr bytes *before* parsing the exit report.
        # A self-send carrying the first read could otherwise run after a
        # later read, or even after an exit waiter has been answered.
        {:ok, state |> maybe_consume_stderr() |> arm_uds()}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:read, pipe_name, max_bytes}, from, state) do
    serve_read(state, pipe_name, max_bytes, from)
  end

  def handle_call({:read_batch, pipe_name, max_bytes, max_chunks}, from, state) do
    serve_read(state, pipe_name, {:batch, max_bytes, max_chunks}, from)
  end

  def handle_call({:write, data}, from, state) do
    if is_nil(state.stdin) do
      {:reply, {:error, :closed}, state}
    else
      do_write(data, from, state)
    end
  end

  def handle_call(:close_stdin, _from, state) do
    result =
      if state.stdin do
        # Close via NIF (BEAM side)
        Pipe.close(state.stdin)
      else
        :ok
      end

    # Also tell shepherd to close its copy
    _ = send_shepherd_command(state, Protocol.close_stdin())

    # Fail parked writes eagerly: an EAGAIN-parked writer registered select
    # on the resource that was just closed, so no readiness event will ever
    # wake it — left parked it hangs on its :infinity call until child exit.
    state = fail_parked_writes(state)

    {:reply, result, %{state | stdin: nil}}
  end

  def handle_call({:kill, signal}, _from, %{status: :exited} = state) do
    # The child was already reaped: its OS pid may belong to a brand-new
    # process by now, so signalling it would be a cross-process kill.
    _ = signal
    {:reply, {:error, :not_running}, state}
  end

  def handle_call({:kill, _signal}, _from, %{os_pid: nil} = state) do
    {:reply, {:error, :no_pid}, state}
  end

  def handle_call({:kill, signal}, _from, state) do
    with {:ok, sig_num} <- Signal.resolve(signal),
         :ok <- signal_child(state, sig_num) do
      {:reply, :ok, maybe_mark_exiting(state, signal)}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call(:await_exit, from, state), do: wait_for_exit(state, from, :infinity)

  def handle_call({:await_exit, timeout, deadline}, {caller, _tag} = from, state) do
    # Don't renew a local wait's budget after queueing behind other work.
    # Monotonic clocks aren't shared across nodes; there the timer bounds
    # retention from registration. The caller's own timeout always applies.
    remaining =
      if node(caller) == node(),
        do: max(0, deadline - System.monotonic_time(:millisecond)),
        else: timeout

    wait_for_exit(state, from, remaining)
  end

  def handle_call(:os_pid, _from, state) do
    {:reply, state.os_pid, state}
  end

  def handle_call(:alive?, _from, state) do
    {:reply, state.status in [:running, :exiting], state}
  end

  def handle_call(:stats, _from, state) do
    {:reply, state.stats, state}
  end

  def handle_call(:stderr_tail, _from, state) do
    {:reply, stderr_tail_binary(state.stderr_tail), state}
  end

  def handle_call({:set_window_size, _rows, _cols}, _from, %{pty_mode: false} = state) do
    {:reply, {:error, :not_pty}, state}
  end

  def handle_call({:set_window_size, rows, cols}, _from, state) do
    {:reply, send_shepherd_command(state, Protocol.set_winsize(rows, cols)), state}
  end

  def handle_call({:set_owner, owner}, _from, state) do
    # Replace, don't stack: Stream calls this on top of the spawn-time :owner.
    if state.owner_ref, do: Process.demonitor(state.owner_ref, [:flush])
    {:reply, :ok, %{state | owner_ref: Process.monitor(owner)}}
  end

  defp wait_for_exit(%{status: :exited} = state, _from, _timeout) do
    {:reply, {:ok, state.exit_status}, state}
  end

  defp wait_for_exit(state, _from, 0), do: {:noreply, state}

  defp wait_for_exit(state, {caller, _tag} = from, timeout) do
    ref = Process.monitor(caller)
    # A caught call timeout doesn't kill its caller. Expire each registration
    # independently, even if its registered server name is later rebound.
    timer =
      if timeout != :infinity, do: Process.send_after(self(), {:expire_waiter, ref}, timeout)

    {:noreply, %{state | awaiting_exit: Map.put(state.awaiting_exit, ref, {from, timer})}}
  end

  defp cancel_waiter_timer(nil), do: :ok
  defp cancel_waiter_timer(timer), do: Process.cancel_timer(timer, async: true, info: false)

  # Only signals whose default disposition terminates the child move the
  # state machine to :exiting; SIGSTOP/SIGCONT/SIGWINCH-style signals leave a
  # running child running.
  @terminating_signals [:sigterm, :sigkill, :sigint, :sighup, :sigquit, :sigpipe]
  @terminating_signal_numbers [1, 2, 3, 9, 13, 15]

  defp maybe_mark_exiting(state, signal)
       when signal in @terminating_signals or signal in @terminating_signal_numbers,
       do: %{state | status: :exiting}

  defp maybe_mark_exiting(state, _signal), do: state

  # --- enif_select notifications ---
  # When a FD becomes ready, enif_select sends:
  #   {:select, resource, ref, :ready_input | :ready_output}

  @impl true
  def handle_info({:select, resource, _ref, :ready_input}, state) do
    # enif_select is one-shot per fd and the resource says which pipe woke us.
    # Servicing both would cost a read(2) plus a select re-arm on the other
    # pipe for every chunk of this one.
    {:noreply, handle_ready_input(state, resource)}
  end

  def handle_info({:select, _resource, _ref, :ready_output}, state) do
    # Only stdin is ever selected for write, so there is nothing to discriminate.
    {:noreply, retry_pending_writes(state)}
  end

  # Shepherd port exit. Normally the exit status already arrived over the UDS
  # and this is a no-op. Otherwise the shepherd died (SIGKILL, OOM, crash)
  # without reporting it. Whatever it wrote before dying is already in the
  # socket buffer, so one sweep is final; if it finds nothing, the child is an
  # unsupervised orphan (on Linux the kernel has usually SIGKILLed it already
  # via PR_SET_PDEATHSIG).
  def handle_info({port, {:exit_status, shepherd_status}}, state)
      when port == state.shepherd_port do
    state = maybe_read_exit_status(state)

    if state.status == :exited do
      {:noreply, state}
    else
      {:noreply, finish_orphaned(state, shepherd_status)}
    end
  end

  # UDS readiness from the :nowait recv armed by arm_uds/1. This is how
  # MSG_CHILD_EXITED and MSG_ERROR normally arrive.
  def handle_info({:"$socket", socket, :select, _info}, state)
      when socket == state.uds_socket do
    {:noreply, arm_uds(state)}
  end

  def handle_info({:"$socket", socket, :abort, _info}, state)
      when socket == state.uds_socket do
    # Socket torn down — nothing further will arrive. The shepherd Port exit
    # still covers the exit status (finish_orphaned/2 if none was delivered).
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{owner_ref: ref} = state)
      when is_reference(ref) do
    on_owner_down(state)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.awaiting_exit, ref) do
      {{_from, timer}, waiters} ->
        cancel_waiter_timer(timer)
        {:noreply, %{state | awaiting_exit: waiters}}

      {nil, _} ->
        {_removed, ops} = Operations.pop_by_monitor(state.operations, ref)
        {:noreply, %{state | operations: ops}}
    end
  end

  def handle_info({:expire_waiter, ref}, state) do
    case Map.pop(state.awaiting_exit, ref) do
      {nil, _} ->
        {:noreply, state}

      {_expired, waiters} ->
        Process.demonitor(ref, [:flush])
        {:noreply, %{state | awaiting_exit: waiters}}
    end
  end

  # Resumption of a drain pass that hit @stderr_drain_chunks. MUST stay above
  # the catch-all below: matched by it instead, the message is silently
  # dropped, stderr stops draining, and the child deadlocks on a full stderr
  # pipe. maybe_consume_stderr/1 makes re-entry a no-op when stderr is
  # disabled or already closed, so a straggler arriving after :eof or
  # finish_exit/2 costs one function call.
  def handle_info(:consume_stderr_more, state) do
    {:noreply, maybe_consume_stderr(state)}
  end

  # Resumption of a write that exhausted @write_budget. The caller is parked
  # with the remaining sub-binary as context; this drives it exactly like a
  # :ready_output event would.
  def handle_info(:continue_writes, state) do
    # Clear the dedupe flag first: this pass may exhaust the budget again and
    # must be able to schedule its own resume.
    state = %{state | continue_writes_scheduled?: false}
    {:noreply, retry_pending_writes(state)}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  defp on_owner_down(%{status: :exited} = state) do
    # The child was already reaped — its OS pid may belong to a brand-new
    # process by now (same rule as the {:kill, _} clause above). Just stop.
    {:stop, :normal, state}
  end

  defp on_owner_down(state) do
    if state.os_pid do
      {:ok, sigkill} = Signal.resolve(:sigkill)
      _ = signal_child(state, sigkill)
    end

    {:stop, :normal, state}
  end

  # Signal routing. The shepherd owns the reap, so while it lives it is the
  # one party that can signal the child without racing OS pid reuse: it
  # holds the child as a zombie until waitpid, so CMD_KILL over the UDS is
  # the primary path. If the UDS send fails while the shepherd lives, the
  # direct kill is still safe for the same reason.
  #
  # Once the shepherd Port is dead the pid IS recyclable: an orphaned child
  # is reaped by PID 1 the moment it exits. The Port's exit message settles
  # the process (finish_orphaned/2, which signals the process group and the
  # leader's pidfd but never the leader by pid number), but a
  # kill/2 queued ahead of that message still lands here. On Linux the
  # shepherd hands over a pidfd, which names the process itself rather than
  # a pid number, so the direct path is race-free there unless the kernel
  # refuses pidfd_send_signal. Without a pidfd (macOS, pre-5.3 kernels) or
  # after such a refusal the direct path probes first, which narrows the
  # exposure to the microseconds between kill(pid, 0) and kill(pid, sig); it
  # cannot close it.
  defp signal_child(state, sig_num) do
    if shepherd_alive?(state) do
      case send_shepherd_command(state, Protocol.kill(sig_num)) do
        :ok -> :ok
        {:error, _reason} -> direct_kill(state, sig_num)
      end
    else
      direct_kill(state, sig_num)
    end
  end

  defp direct_kill(%{pidfd: %Pipe{resource: resource}} = state, sig_num)
       when is_reference(resource) do
    case Nif.nif_pidfd_send_signal(resource, sig_num) do
      :ok -> :ok
      {:error, :esrch} -> {:error, :not_running}
      # The kernel refused the pidfd path (e.g. seccomp-filtered syscall):
      # fall back to the probe-then-kill path rather than fail the signal.
      {:error, _reason} -> probe_and_kill(state, sig_num)
    end
  end

  defp direct_kill(state, sig_num), do: probe_and_kill(state, sig_num)

  defp probe_and_kill(state, sig_num) do
    if Nif.nif_is_os_pid_alive(state.os_pid) do
      Nif.nif_kill(state.os_pid, sig_num)
    else
      {:error, :not_running}
    end
  end

  @impl true
  def terminate(_reason, state) do
    # Best-effort cleanup. Order: close pipes (lets child see EOF), then
    # UDS (shepherd detects POLLHUP, kills child), then the shepherd Port.
    if state.stdin, do: Pipe.close(state.stdin)
    if state.stdout, do: Pipe.close(state.stdout)
    if state.stderr, do: Pipe.close(state.stderr)
    if state.pidfd, do: Pipe.close(state.pidfd)

    if state.uds_socket do
      :socket.close(state.uds_socket)
    end

    if is_port(state.shepherd_port) do
      try do
        Port.close(state.shepherd_port)
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  # --- Private helpers ---

  defp get_pipe(state, :stdout), do: state.stdout
  defp get_pipe(state, :stderr), do: state.stderr
  defp get_pipe(_, _), do: nil

  # read/2 and read_batch/3: read now, or park on EAGAIN with `ctx` so the
  # readiness path resumes the same kind of read (see read_once/2).
  defp serve_read(
         %{status: :exited, stderr_mode: :consume, pty_mode: false} = state,
         :stderr,
         _ctx,
         _from
       ),
       do: {:reply, :eof, state}

  defp serve_read(state, pipe_name, ctx, from) do
    case get_pipe(state, pipe_name) do
      nil ->
        {:reply, {:error, :closed}, state}

      pipe ->
        case read_once(pipe, ctx) do
          {:ok, reply, bytes, calls} ->
            {:reply, reply,
             %{state | stats: record_pipe_read(state.stats, pipe_name, bytes, calls)}}

          {:error, :eagain} ->
            {ops, _ref} = Operations.park(state.operations, {:read, pipe_name}, from, ctx)
            {:noreply, %{state | operations: ops}}

          terminal ->
            {:reply, terminal, state}
        end
    end
  end

  defp do_write(data, from, state) do
    {outcome, rest, written, calls} = write_some(state.stdin, data, state.write_budget)
    state = commit_write(state, written, calls)

    case outcome do
      :done ->
        {:reply, :ok, state}

      # enif_select is now registered for write readiness.
      :eagain ->
        {:noreply, park_write(state, from, rest)}

      # Budget exhausted: a fast-draining child would otherwise keep the
      # GenServer busy for the whole payload. Park the caller with the
      # remaining bytes and resume from the mailbox, letting queued calls
      # (kill/2, read/2) in between.
      :budget ->
        {:noreply, state |> park_write(from, rest) |> schedule_continue_writes()}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp park_write(state, from, data) do
    {ops, _ref} = Operations.park(state.operations, :write, from, data)
    %{state | operations: ops}
  end

  # The one write engine, shared by a fresh write (do_write/3) and the
  # parked-writer pass (retry_pending_write/2). Writes until the payload is
  # done, EAGAIN (which registers enif_select), an error, or `budget`
  # write(2) calls; partial writes retry immediately. Returns
  # {outcome, rest, written, calls} with outcome :done | :eagain | :budget |
  # {:error, reason}. The :budget exit is what keeps progress from depending
  # on a readiness event that was never registered: its callers self-send
  # :continue_writes. A zero-byte write on a non-empty buffer is mapped to
  # :eagain inside the NIF (which registers select), so it cannot spin here.
  #
  # Bytes and syscall count are carried as loop parameters and folded into the
  # state exactly once by the caller — a 1 MiB write takes ~16 iterations and
  # used to allocate a Stats struct and a state map on each of them.
  defp write_some(stdin, data, budget), do: write_some(stdin, data, budget, 0, 0)

  defp write_some(_stdin, <<>>, _budget, written, calls), do: {:done, <<>>, written, calls}

  defp write_some(_stdin, data, budget, written, calls) when calls >= budget,
    do: {:budget, data, written, calls}

  defp write_some(stdin, data, budget, written, calls) do
    case Pipe.write(stdin, data) do
      {:ok, bytes_written} ->
        total = byte_size(data)

        rest =
          if bytes_written >= total,
            do: <<>>,
            else: binary_part(data, bytes_written, total - bytes_written)

        write_some(stdin, rest, budget, written + bytes_written, calls + 1)

      {:error, :eagain} ->
        {:eagain, data, written, calls}

      {:error, _} = error ->
        {error, data, written, calls}
    end
  end

  defp commit_write(state, 0, 0), do: state

  defp commit_write(state, written, calls) do
    %{state | stats: Stats.record_write(state.stats, written, calls)}
  end

  # At most one :continue_writes is ever in flight: the flag is set here and
  # cleared when the message is received. Without it, every budget yield in a
  # multi-writer retry pass queued its own resume and the mailbox filled with
  # redundant wakeups.
  defp schedule_continue_writes(%{continue_writes_scheduled?: true} = state), do: state

  defp schedule_continue_writes(state) do
    send(self(), :continue_writes)
    %{state | continue_writes_scheduled?: true}
  end

  defp handle_ready_input(state, resource) do
    cond do
      pipe_matches?(state.stdout, resource) ->
        retry_reads_for(state, {:read, :stdout})

      pipe_matches?(state.stderr, resource) ->
        state
        |> retry_reads_for({:read, :stderr})
        |> maybe_consume_stderr()

      true ->
        # Unrecognised resource (pipe already closed). Service both rather
        # than drop a readiness event.
        state
        |> retry_reads_for({:read, :stdout})
        |> retry_reads_for({:read, :stderr})
        |> maybe_consume_stderr()
    end
  end

  defp pipe_matches?(%Pipe{resource: resource}, resource) when not is_nil(resource), do: true
  defp pipe_matches?(_pipe, _resource), do: false

  defp maybe_consume_stderr(%{stderr_mode: :consume, stderr: stderr} = state)
       when not is_nil(stderr),
       do: consume_stderr(state)

  defp maybe_consume_stderr(state), do: state

  defp retry_reads_for(state, type) do
    # The common case is nothing parked, so skip the map traversal entirely.
    if Operations.empty?(state.operations) do
      state
    else
      Enum.reduce(Operations.pending_by_type(state.operations, type), state, fn
        {ref, {_type, from, max_bytes, _mref}}, acc ->
          retry_single_read(acc, ref, type, pipe_for_type(acc, type), from, max_bytes)
      end)
    end
  end

  defp pipe_for_type(state, {:read, :stdout}), do: state.stdout
  defp pipe_for_type(state, {:read, :stderr}), do: state.stderr

  defp retry_single_read(state, ref, _type, nil, from, _ctx) do
    GenServer.reply(from, {:error, :closed})
    pop_op(state, ref)
  end

  # A parked batch read retries as a batch: the context shape carries the
  # batch parameters through the park/resume cycle (see read_once/2).
  defp retry_single_read(state, ref, {:read, pipe_name}, pipe, from, ctx) do
    case read_once(pipe, ctx) do
      {:ok, reply, bytes, calls} ->
        GenServer.reply(from, reply)
        state = pop_op(state, ref)
        %{state | stats: record_pipe_read(state.stats, pipe_name, bytes, calls)}

      {:error, :eagain} ->
        state

      terminal ->
        GenServer.reply(from, terminal)
        pop_op(state, ref)
    end
  end

  # The one read-result dispatch, shared by the call path (serve_read/4) and
  # the readiness path (retry_single_read/6). `ctx` is max_bytes for read/2
  # and {:batch, max_bytes, max_chunks} for read_batch/3. Data comes back as
  # {:ok, reply, bytes, read_calls}; :eof, {:error, :eagain} and errors pass
  # through unchanged.
  defp read_once(pipe, {:batch, max_bytes, max_chunks}) do
    case batch_read(pipe, max_bytes, max_chunks) do
      {:ok, chunks, bytes, calls} -> {:ok, {:ok, chunks}, bytes, calls}
      other -> other
    end
  end

  defp read_once(pipe, max_bytes) do
    case Pipe.read(pipe, max_bytes) do
      {:ok, data} = reply -> {:ok, reply, byte_size(data), 1}
      other -> other
    end
  end

  # Reads up to `max_chunks` chunks in one pass. Never waits once data has
  # been collected: the first EAGAIN after ≥1 chunk ends the batch, and an
  # EOF/error after ≥1 chunk is deferred to the caller's next call so data
  # already read is always delivered first.
  defp batch_read(pipe, max_bytes, max_chunks) do
    batch_read(pipe, max_bytes, max_chunks, [], 0, 0)
  end

  defp batch_read(_pipe, _max_bytes, 0, chunks, bytes, calls) do
    {:ok, Enum.reverse(chunks), bytes, calls}
  end

  defp batch_read(pipe, max_bytes, remaining, chunks, bytes, calls) do
    case Pipe.read(pipe, max_bytes) do
      {:ok, data} ->
        batch_read(
          pipe,
          max_bytes,
          remaining - 1,
          [data | chunks],
          bytes + byte_size(data),
          calls + 1
        )

      terminal when chunks == [] ->
        terminal

      _terminal ->
        {:ok, Enum.reverse(chunks), bytes, calls}
    end
  end

  # Bytes read from stderr are stderr bytes no matter who read them — the
  # internal drain or an external read_stderr/2 caller. Routing both through
  # record_read used to count external stderr reads as stdout traffic.
  defp record_pipe_read(stats, :stdout, bytes, calls), do: Stats.record_read(stats, bytes, calls)
  defp record_pipe_read(stats, :stderr, bytes, _calls), do: Stats.record_read_stderr(stats, bytes)

  defp retry_pending_writes(state) do
    # Driven by :ready_output (a write EAGAIN'd earlier) and by
    # :continue_writes (a budget yield); the empty? guard makes stragglers
    # from either source a cheap no-op. ONE @write_budget is shared across
    # the whole pass: with N parked writers a per-op budget multiplied the
    # GenServer's occupancy bound by N, starving queued calls (kill/2
    # included) at exactly the moment fan-in made the server busiest.
    # Map iteration order is arbitrary-but-sticky per ref, so one large
    # parked write can absorb the budget for several consecutive passes
    # while later refs wait. Bounded unfairness, not starvation: every pass
    # moves ≥1 budget's worth of someone's bytes and finished ops are popped.
    if Operations.empty?(state.operations) do
      state
    else
      {state, _budget} =
        state.operations
        |> Operations.pending_by_type(:write)
        |> Enum.reduce_while({state, state.write_budget}, &retry_pending_write/2)

      state
    end
  end

  defp fail_parked_writes(state) do
    state.operations
    |> Operations.pending_by_type(:write)
    |> Enum.reduce(state, fn {ref, {:write, from, _data, _mref}}, acc ->
      GenServer.reply(from, {:error, :closed})
      pop_op(acc, ref)
    end)
  end

  # Budget already spent by earlier ops in this pass: the rest stay parked
  # and one resume is queued for them.
  defp retry_pending_write(_op, {state, 0}), do: {:halt, {schedule_continue_writes(state), 0}}

  defp retry_pending_write({ref, {:write, from, _data, _mref}}, {%{stdin: nil} = state, budget}) do
    GenServer.reply(from, {:error, :closed})
    {:cont, {pop_op(state, ref), budget}}
  end

  defp retry_pending_write({ref, {:write, from, data, _mref}}, {state, budget}) do
    {outcome, rest, written, calls} = write_some(state.stdin, data, budget)
    state = commit_write(state, written, calls)

    case outcome do
      :done ->
        GenServer.reply(from, :ok)
        {:cont, {pop_op(state, ref), budget - calls}}

      :budget ->
        # Same yield as do_write/3: keep the op parked with the remaining
        # bytes and resume from the mailbox instead of monopolising the
        # GenServer.
        {:halt, {state |> keep_parked(ref, rest) |> schedule_continue_writes(), 0}}

      :eagain ->
        # The remaining bytes MUST be carried forward: leaving the original
        # payload in place restarts the write from offset 0 on every readiness
        # event, so the child receives the same bytes again and again and the
        # write never completes (observed as 5.8 GB written for a 100 KB
        # payload). The pipe is full, so the pass ends here: every other
        # parked writer would only EAGAIN too, each costing a write(2) and a
        # select re-arm. The select this EAGAIN registered wakes the next pass.
        {:halt, {keep_parked(state, ref, rest), budget - calls}}

      {:error, _} = error ->
        GenServer.reply(from, error)
        {:cont, {pop_op(state, ref), budget - calls}}
    end
  end

  defp pop_op(state, ref) do
    {_, ops} = Operations.pop(state.operations, ref)
    %{state | operations: ops}
  end

  defp keep_parked(state, ref, rest) do
    %{state | operations: Operations.update_context(state.operations, ref, rest)}
  end

  # Appends `data` to the retained stderr tail, keeping only the most-recent
  # `cap` bytes. A cap of 0 retains nothing (drain-and-drop); the pipe is
  # still drained so the child never blocks. All bytes are still counted in
  # stats — only retention is bounded.
  #
  # The tail is a queue of chunks plus their total size, trimmed at the front
  # in whole chunks and at most one binary_part, so an append costs O(chunk)
  # whatever the cap. The old flat binary was rebuilt at `cap` bytes on every
  # chunk once full: O(cap) per 64 KiB read, which made a 1 MiB tail drain
  # ~35% slower than the default 8 KiB one (PERF-3).
  defp append_stderr_tail(tail, 0, _data), do: tail

  defp append_stderr_tail(_tail, cap, data) when byte_size(data) >= cap do
    # The chunk alone fills the cap. The :binary.copy/1 is load-bearing:
    # binary_part/3 on a refc binary returns a sub-binary that would pin the
    # whole (up to 64 KiB) read buffer for a much smaller cap.
    size = byte_size(data)
    {:queue.from_list([:binary.copy(binary_part(data, size - cap, cap))]), cap}
  end

  defp append_stderr_tail({queue, size}, cap, data) do
    trim_stderr_tail(push_tail_chunk(queue, data), size + byte_size(data), cap)
  end

  # An unbuffered child writing a line at a time hands us tiny reads; one
  # queue cell each would cost ~40 bytes of overhead per few bytes kept, many
  # times the cap. Small chunks merge into the rear entry (a fresh binary, so
  # it pins nothing) until it reaches @stderr_tail_coalesce_bytes.
  defp push_tail_chunk(queue, data) when byte_size(data) < @stderr_tail_coalesce_bytes do
    case :queue.out_r(queue) do
      {{:value, rear}, rest}
      when byte_size(rear) + byte_size(data) <= @stderr_tail_coalesce_bytes ->
        :queue.in(<<rear::binary, data::binary>>, rest)

      _ ->
        :queue.in(data, queue)
    end
  end

  defp push_tail_chunk(queue, data), do: :queue.in(data, queue)

  # Each chunk here is smaller than `cap` (merged entries are trimmed back
  # under it), so a sliced front chunk pins well under 2 × cap.
  defp trim_stderr_tail(queue, size, cap) when size <= cap, do: {queue, size}

  defp trim_stderr_tail(queue, size, cap) do
    {{:value, front}, rest} = :queue.out(queue)
    excess = size - cap
    front_size = byte_size(front)

    if front_size <= excess do
      trim_stderr_tail(rest, size - front_size, cap)
    else
      {:queue.in_r(binary_part(front, excess, front_size - excess), rest), cap}
    end
  end

  defp stderr_tail_binary({queue, _size}), do: IO.iodata_to_binary(:queue.to_list(queue))

  defp consume_stderr(state) do
    consume_stderr(state, state.stderr_drain_chunks, state.stderr_tail, 0)
  end

  # Budget exhausted: yield to `receive` so concurrent handle_call work is not
  # queued behind an arbitrarily long drain, and resume from the mailbox.
  # enif_select is NOT armed on this path (we stopped short of EAGAIN), so the
  # self-send is the only thing that keeps the pipe draining.
  defp consume_stderr(state, 0, tail, bytes) do
    send(self(), :consume_stderr_more)
    commit_stderr(state, tail, bytes)
  end

  defp consume_stderr(state, budget, tail, bytes) do
    case Pipe.read(state.stderr, @default_read_size) do
      {:ok, data} ->
        tail = append_stderr_tail(tail, state.stderr_tail_bytes, data)
        consume_stderr(state, budget - 1, tail, bytes + byte_size(data))

      # :eof, {:error, :eagain} (enif_select re-armed) or a hard error — all
      # end the pass without scheduling a resume.
      _stop ->
        commit_stderr(state, tail, bytes)
    end
  end

  defp commit_stderr(state, _tail, 0), do: state

  defp commit_stderr(state, tail, bytes) do
    %{state | stderr_tail: tail, stats: Stats.record_read_stderr(state.stats, bytes)}
  end

  # Unlike the live drain's per-turn budget, the exit cutoff counts bytes
  # and never grows. A writer that inherited the fd cannot prolong the pass
  # by refilling the pipe between reads. Leave :disabled pipes to readers.
  defp finalize_stderr(%{stderr_mode: :consume, stderr: %Pipe{} = pipe} = state) do
    remaining =
      case Nif.nif_pipe_readable_bytes(pipe.resource) do
        {:ok, bytes} ->
          bytes

        {:error, reason} ->
          # A sandbox may refuse FIONREAD even though read works. Keep the
          # real exit status; make a bounded best effort rather than waiting
          # for EOF or silently treating the failed snapshot as an empty pipe.
          Logger.warning("[NetRunner] could not snapshot stderr at exit: #{inspect(reason)}")
          1_048_576
      end

    state = drain_stderr_snapshot(state, remaining)
    Pipe.close(pipe)
    %{state | stderr: nil}
  end

  defp finalize_stderr(state), do: state

  defp drain_stderr_snapshot(state, 0), do: state

  defp drain_stderr_snapshot(state, remaining) do
    case Pipe.read(state.stderr, min(@default_read_size, remaining)) do
      {:ok, data} ->
        bytes = byte_size(data)
        tail = append_stderr_tail(state.stderr_tail, state.stderr_tail_bytes, data)
        drain_stderr_snapshot(commit_stderr(state, tail, bytes), remaining - bytes)

      _terminal ->
        state
    end
  end

  # `:ok` only when the whole frame reached the shepherd's socket buffer.
  # Callers that must guarantee delivery (kill) fall back on failure; the
  # best-effort ones (close_stdin) ignore the result.
  defp send_shepherd_command(%{uds_socket: nil}, _command), do: {:error, :no_uds}

  defp send_shepherd_command(state, command) do
    case :socket.send(state.uds_socket, command) do
      :ok -> :ok
      {:ok, _rest} -> {:error, :partial_send}
      {:error, {reason, _rest}} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  # A live shepherd Port means a live shepherd: it still holds the child as
  # a zombie until waitpid, so the OS pid cannot be recycled and CMD_KILL
  # over the UDS is the preferred signalling path. Inside this GenServer the
  # Port only dies when the shepherd exits (see the {port, {:exit_status, _}}
  # clause), so the test is sound here — unlike in the Watcher, which runs
  # after this process (and with it the Port) is already gone.
  defp shepherd_alive?(state) do
    is_port(state.shepherd_port) and Port.info(state.shepherd_port) != nil
  end

  defp maybe_read_exit_status(%{status: :exited} = state), do: state

  defp maybe_read_exit_status(state) do
    # The shepherd is gone. Whatever it managed to write is either already in
    # our carry or still sitting in the socket buffer, so one non-blocking
    # sweep gets it. There is deliberately no retry ladder: a blocking recv
    # here wedges the GenServer (no calls answered, no readiness serviced, no
    # stderr drained), and a shepherd that wrote nothing at all is handled by
    # finish_orphaned/2.
    arm_uds(state)
  end

  # Drains every complete frame the socket will give us right now, then leaves
  # a :nowait select armed so the next frame arrives as a message.
  defp arm_uds(%{status: :exited} = state), do: state
  defp arm_uds(%{uds_socket: nil} = state), do: state

  defp arm_uds(state) do
    state = drain_uds_carry(state)

    if state.status == :exited do
      state
    else
      recv_uds(state)
    end
  end

  # One `:socket.recv` per call, then re-enter only on demonstrated progress.
  # A zero-byte read must terminate the loop: a peer at EOF is permanently
  # readable, so recursing on it would spin the GenServer forever and starve
  # every parked caller. Only a non-empty read earns another pass.
  defp recv_uds(state) do
    case :socket.recv(state.uds_socket, 0, [], :nowait) do
      {:ok, data} when byte_size(data) > 0 ->
        arm_uds(%{state | uds_carry: state.uds_carry <> data})

      {:ok, _empty} ->
        # Treated as EOF: nothing more will arrive, and re-arming a select on
        # an EOF socket would produce an endless readiness storm.
        drain_uds_carry(state)

      {:select, {_info, data}} when is_binary(data) and byte_size(data) > 0 ->
        # Partial data alongside the select registration — keep the bytes.
        drain_uds_carry(%{state | uds_carry: state.uds_carry <> data})

      {:select, _info} ->
        state

      {:error, {_reason, data}} when is_binary(data) and byte_size(data) > 0 ->
        drain_uds_carry(%{state | uds_carry: state.uds_carry <> data})

      {:error, _reason} ->
        # Includes :closed (shepherd gone) and :ealready (a select from an
        # earlier arm is still outstanding and will deliver on its own).
        state
    end
  end

  # Parses buffered bytes only — never reads the socket, so it cannot block.
  # Sticky after an unknown opcode: discard everything, never resynchronise.
  defp drain_uds_carry(%{protocol_error?: true} = state), do: %{state | uds_carry: <<>>}

  defp drain_uds_carry(state) do
    case Protocol.parse_uds_message(state.uds_carry) do
      {:ok, msg, rest} ->
        drain_uds_carry(apply_uds_message(%{state | uds_carry: rest}, msg))

      :incomplete ->
        state

      {:error, {:unknown_message, byte}} ->
        Logger.warning(
          "[NetRunner] unknown shepherd frame opcode 0x#{Integer.to_string(byte, 16)}; " <>
            "ignoring all further shepherd frames for #{inspect(state.cmd)}"
        )

        %{state | uds_carry: <<>>, protocol_error?: true}
    end
  end

  defp apply_uds_message(state, {:child_exited, status}), do: finish_exit(state, status)

  defp apply_uds_message(state, {:shepherd_error, msg}) do
    Logger.warning("[NetRunner] shepherd reported error: #{inspect(msg)}")
    # Recorded, not just logged: `stats/1` exposes it as `:shepherd_error`.
    %{state | stats: Stats.record_shepherd_error(state.stats, msg)}
  end

  # A shepherd that exited on its own (status < 128: its main() returned
  # after reaping the child and cleaning up its cgroup) only lost or never
  # sent its exit frame (a sticky protocol error, a dropped write). The
  # child is gone and its pgid may already be reused, so nothing is killed;
  # the real status is unknown, reported as 255 like the shepherd's own
  # EXIT_STATUS_UNKNOWN.
  defp finish_orphaned(state, shepherd_status) when shepherd_status < 128 do
    Logger.warning(
      "[NetRunner] shepherd for #{inspect(state.cmd)} exited normally (status " <>
        "#{shepherd_status}) but its exit report was lost; the child was already " <>
        "reaped, reporting 255"
    )

    finish_exit(state, 255)
  end

  # A shepherd killed by a signal (status >= 128) died without reporting the
  # child's exit, so nothing will ever reap or supervise the child: SIGKILL
  # its process group and report 137, the status a SIGKILL produces. The
  # child leads its group (setpgid/setsid), and the kernel never reuses a pid
  # as a group id while a member of that group lives, so this reaches the
  # orphan and anything it spawned in its group, not a stranger. ESRCH
  # (already dead, e.g. via PR_SET_PDEATHSIG) is fine.
  #
  # The shepherd reports the child only after it leads its group (parent
  # setpgid in pipe mode, the ready gate after setsid in PTY mode), so the
  # group kill normally covers the leader. A leader that moved itself to
  # another group is also signalled through its pidfd when there is one
  # (race-free). Without a pidfd a group ESRCH means the group is gone, and a
  # direct kill by number could hit a recycled pid, so none is attempted.
  defp finish_orphaned(state, shepherd_status) do
    {:ok, sigkill} = Signal.resolve(:sigkill)
    kill_orphan(state, sigkill)

    Logger.warning(
      "[NetRunner] shepherd for #{inspect(state.cmd)} exited (status " <>
        "#{shepherd_status}) without reporting the child's exit; killed the " <>
        "orphaned process group and reporting 137"
    )

    # The dead shepherd can no longer cgroup.kill and remove its leaf; left in
    # place it would make every later spawn on this path fail. Bounded
    # (~1 s) and only on this rare path.
    if state.cgroup, do: Cgroup.remove_orphaned_leaf(state.cgroup)

    finish_exit(state, 137)
  end

  # Never reaches direct_kill/2: its non-ESRCH fallback is probe_and_kill/2,
  # a kill by number on exactly the recyclable-pid path this function exists
  # for. The pidfd result is ignored — ESRCH means the leader is already gone.
  defp kill_orphan(state, sigkill) do
    _ = Nif.nif_kill_group(state.os_pid, sigkill)

    case state.pidfd do
      %Pipe{resource: resource} when is_reference(resource) ->
        _ = Nif.nif_pidfd_send_signal(resource, sigkill)

      _ ->
        :ok
    end

    :ok
  end

  # Reaped: the pidfd now names a dead process and can never be useful again.
  defp close_pidfd(%{pidfd: nil} = state), do: state

  defp close_pidfd(state) do
    Pipe.close(state.pidfd)
    %{state | pidfd: nil}
  end

  defp finish_exit(state, exit_status) do
    stats = Stats.finalize(state.stats, exit_status)

    # The exit status is in hand, so the belt-and-suspenders Watcher must
    # stand down: its whole purpose is covering a crash *before* the child
    # was reaped, and any later probe would race OS pid reuse.
    if state.watcher, do: NetRunner.Watcher.stand_down(state.watcher)

    # Service parked readers before the internal stderr drain. The child's
    # own writes precede the exit frame, but an inherited writer can keep the
    # pipe open and write more, so EOF need not be forthcoming.
    state =
      state
      |> Map.put(:stats, stats)
      |> retry_reads_for({:read, :stdout})
      |> retry_reads_for({:read, :stderr})
      |> finalize_stderr()
      |> close_pidfd()

    # Reply to all awaiting callers
    Enum.each(state.awaiting_exit, fn {ref, {from, timer}} ->
      Process.demonitor(ref, [:flush])
      cancel_waiter_timer(timer)
      GenServer.reply(from, {:ok, exit_status})
    end)

    # Anything still parked (writes, or a reader whose pipe is already gone)
    # can never be satisfied now.
    Operations.reply_all(state.operations, {:error, :process_exited})

    %{
      state
      | exit_status: exit_status,
        status: :exited,
        awaiting_exit: %{},
        operations: %Operations{}
    }
  end
end

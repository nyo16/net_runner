defmodule NetRunner.InputWriter do
  @moduledoc false

  # Single owner of the `:input` writer lifecycle for both entry points,
  # `NetRunner.run/2` and `NetRunner.Stream`.
  #
  # They must agree on which input shapes are accepted and on how a live writer
  # is reaped. When they did not, `run/2` wrote its input to completion before
  # reading a byte and deadlocked on any filter command whose input exceeded
  # stdin_buffer + stdout_buffer, while `stream!/2` — writing from a Task —
  # was immune. Two conventions for the same subsystem, only one of them
  # correct.

  alias NetRunner.Process, as: Proc

  # Grace for joining a writer once the reader has reached :eof. By then the
  # child has closed stdout, so the writer has either finished or is about to
  # fail its next write; longer than this means something is wedged and killing
  # it is the right answer.
  @reap_grace_ms 5_000

  # Batch size for coalescing an eager list's elements into iodata writes.
  # A list is fully realised, so write-through granularity is unobservable
  # from the outside — batching only changes how many GenServer round trips
  # the same bytes take (~13 µs each; 200k tiny elements = seconds of pure
  # messaging overhead without this). 1 MiB (not 64 KiB): each Proc.write
  # round trip is a writer→server→reply latency bubble during which the pipe
  # sits idle, so batches want to be a multiple of the pipe capacity — 64 KiB
  # batches measured 3.0× a single-binary write, 1 MiB batches close it.
  @list_coalesce_bytes 1_048_576

  @doc """
  Starts the stdin writer for `input`. Returns the `Task`, or `nil` when there
  is no input to write.

  Accepts a binary or any `Enumerable` of iodata chunks (a list, a `Stream`,
  a `File.stream!`, ...) — every element must itself be iodata, so an
  enumerable of bare integers (a `Range`, a charlist) is rejected at write
  time. `nil` closes stdin immediately and starts no task. Every clause
  closes stdin exactly once, after the last chunk.

  A producer that raises, throws or exits has delivered only part of its
  input. Closing stdin would tell the child that input was complete, so the
  child is SIGKILLed instead and the failure is re-raised in the task. The
  link takes an ordinary caller down with it; a caller that traps exits
  learns of it from `reap/3`.

  `buffer` (bytes) controls coalescing for *lazy* enumerables: `0` (the
  default) keeps today's element-granular write-through — interactive stdin
  (PTY REPLs) depends on it — while a positive value batches elements into
  iodata writes of up to that many bytes, trading stdin latency for
  throughput. Eager lists always coalesce: they are fully realised, so the
  granularity is unobservable.

  Call it in the process that should own the writer (it is a linked
  `Task.async`) and as early as possible: the task's closure copies `input`
  into the writer's heap. A binary or the coalesced batches of an eager
  list cost almost nothing to copy; a lazy enumerable copies its whole
  captured environment (the list behind a `Stream.map/2`, say), so it should
  cross exactly one process boundary on its way here.
  """
  @spec start(pid(), binary() | Enumerable.t() | nil, non_neg_integer()) :: Task.t() | nil
  def start(pid, input, buffer \\ 0)

  def start(pid, nil, _buffer) do
    Proc.close_stdin(pid)
    nil
  end

  def start(pid, input, _buffer) when is_binary(input) do
    start_writer(pid, fn -> Proc.write(pid, input) end)
  end

  def start(pid, list, _buffer) when is_list(list) do
    # Coalesce (and flatten) in the CALLER, before Task.async: the writer
    # closure otherwise captures the raw list, and spawning copies its entire
    # structure into the task heap — 200k tiny elements is ~3.4 MB of conses
    # plus a refc bump per binary, which measured ~20 ms alone. A handful of
    # flat batch binaries cross the boundary for free.
    batches = list_batches(list, @list_coalesce_bytes)
    start_writer(pid, fn -> write_all(batches, pid) end)
  end

  def start(pid, enumerable, 0) do
    start_writer(pid, fn -> write_all(enumerable, pid) end)
  end

  def start(pid, enumerable, buffer) when is_integer(buffer) and buffer > 0 do
    start_writer(pid, fn -> write_coalesced(pid, enumerable, buffer) end)
  end

  defp start_writer(pid, write) do
    Task.async(fn ->
      try do
        write.()
      catch
        kind, reason ->
          # Without this kill, a caller that traps exits kept reading from a
          # child that was itself still waiting for the rest of its input.
          kill_child(pid)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

      Proc.close_stdin(pid)
    end)
  end

  defp kill_child(pid) do
    Proc.kill(pid, :sigkill)
  catch
    # The server is already gone, and so is its child.
    :exit, _ -> :ok
  end

  @doc """
  Coalesces an eager list `:input` into flat batch binaries (validating every
  element as iodata); any other input passes through unchanged.

  Call it BEFORE spawning the process: a malformed list raises
  `ArgumentError` here, with nothing running yet. Raised inside `start/3`
  instead, after the spawn, it left the child and its server behind for a
  caller that rescued it. `start/3` on already-prepared input is a no-op
  pass (each batch is one element).
  """
  @spec prepare(term()) :: term()
  def prepare(list) when is_list(list), do: list_batches(list, @list_coalesce_bytes)
  def prepare(other), do: other

  # Writes every chunk, stopping at the first error: a child that exits (or
  # closes stdin) before consuming its input makes every later write fail,
  # and a lazy or infinite enumerable would otherwise keep producing chunks
  # until the reap grace killed the writer.
  defp write_all(enumerable, pid) do
    Enum.reduce_while(enumerable, :ok, fn chunk, :ok ->
      case Proc.write(pid, chunk) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  Validates an `:input_buffer` option value, raising `ArgumentError` on a
  malformed one. Returns the value.

  Shared by both entry points (`NetRunner.run/2` and `NetRunner.Stream`) so
  the accepted shapes and the error message cannot drift apart.
  """
  @spec validate_buffer!(term()) :: non_neg_integer()
  def validate_buffer!(bytes) when is_integer(bytes) and bytes >= 0, do: bytes

  def validate_buffer!(other) do
    raise ArgumentError,
          ":input_buffer must be a non-negative integer (bytes), got: #{inspect(other)}"
  end

  # Chunks the enumerable's iodata elements into batches of up to `limit`
  # bytes (soft limit: the element that crosses it is included, so a batch
  # can reach `limit - 1 + element_size`; elements are never split) and
  # writes each batch once (`IO.iodata_to_binary/1` happens at the
  # Proc.write boundary anyway).
  defp write_coalesced(pid, enumerable, limit) do
    enumerable
    |> Stream.chunk_while(
      {[], 0},
      fn el, {acc, n} ->
        size = IO.iodata_length(el)

        if n + size >= limit do
          {:cont, Enum.reverse([el | acc]), {[], 0}}
        else
          {:cont, {[el | acc], n + size}}
        end
      end,
      fn
        {[], _n} -> {:cont, {[], 0}}
        {acc, _n} -> {:cont, Enum.reverse(acc), {[], 0}}
      end
    )
    |> write_all(pid)
  end

  # Eager twin of write_coalesced/3 for lists: batches the elements into flat
  # binaries of up to `limit` bytes (soft limit, as above; elements are never
  # split). Returns the batches in write order.
  defp list_batches(list, limit) do
    {batches, acc, _n} =
      Enum.reduce(list, {[], [], 0}, fn el, {batches, acc, n} ->
        size = IO.iodata_length(el)

        if n + size >= limit do
          {[flush_batch(Enum.reverse([el | acc])) | batches], [], 0}
        else
          {batches, [el | acc], n + size}
        end
      end)

    batches =
      if acc == [],
        do: batches,
        else: [flush_batch(Enum.reverse(acc)) | batches]

    Enum.reverse(batches)
  end

  # A single-element batch that is already a binary passes through untouched:
  # `:erlang.iolist_to_binary/1` fast-paths a bare binary but memcpy's a
  # single-binary LIST, so a list of large binaries (each its own batch) is
  # never copied.
  defp flush_batch([bin]) when is_binary(bin), do: bin
  defp flush_batch(batch), do: IO.iodata_to_binary(batch)

  @doc """
  Reaps a writer started by `start/3`. Must run in the process that called
  `start/3`.

  `Task.async` links, so an *abnormal* writer exit has already torn down a
  caller that does not trap exits before this runs. The reap stops a *live*
  writer leaking, which a `:normal` exit signal from the caller would not do,
  and tells a caller that does trap exits that its input failed.

    * `:done` — the reader reached :eof. Join, then kill if wedged. Returns
      `{:error, {:input_failed, reason}}` when the writer died abnormally
      (`reason` is the task's exit reason: `{exception, stacktrace}` for a
      raise, `{{:nocatch, value}, stacktrace}` for a throw).
    * `:halted` — the reader stopped early and the child is being killed
      anyway. There is nothing left to write, so do not wait for it, and a
      failure of input nobody wanted any more is not reported.
  """
  @spec reap(Task.t() | nil, :done | :halted, timeout()) ::
          :ok | {:error, {:input_failed, term()}}
  def reap(writer, mode, grace_ms \\ @reap_grace_ms)

  def reap(nil, _mode, _grace_ms), do: :ok

  # `grace_ms` caps the join below the default (run/2 passes what is left of
  # its :timeout).
  def reap(writer, :done, grace_ms) do
    case Task.yield(writer, min(grace_ms, @reap_grace_ms)) ||
           Task.shutdown(writer, :brutal_kill) do
      {:exit, reason} -> {:error, {:input_failed, reason}}
      _joined_or_killed -> :ok
    end
  end

  def reap(writer, :halted, _grace_ms) do
    Task.shutdown(writer, :brutal_kill)
    :ok
  end
end

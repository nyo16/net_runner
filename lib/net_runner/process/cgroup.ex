defmodule NetRunner.Process.Cgroup do
  @moduledoc false

  require Logger

  @cleanup_timeout_ms 10_000

  @doc "Allow native cgroup creation only after the real connection is accepted."
  @spec permit(port()) :: :ok
  def permit(port) do
    Port.command(port, "C")
    :ok
  catch
    # If the shepherd has already exited, its socket reports the failure.
    :error, :badarg -> :ok
  end

  @doc """
  Abort a failed handoff (if still pending) and wait for the guardian's UDS
  reference to close. The native owner cleans up even if this caller dies.
  Never reopen the requested cgroup path: it may already have a successor.
  """
  @spec await_cleanup(:socket.socket()) :: :ok | {:error, term()}
  def await_cleanup(socket) do
    _ = :socket.shutdown(socket, :write)

    case await_eof(socket, System.monotonic_time(:millisecond) + @cleanup_timeout_ms) do
      :ok ->
        :ok

      {:error, reason} = error ->
        Logger.warning("[NetRunner] native cgroup cleanup not confirmed: #{inspect(reason)}")
        error
    end
  end

  defp await_eof(socket, deadline) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    case :socket.recv(socket, 0, [], timeout) do
      {:ok, data} when byte_size(data) > 0 ->
        await_eof(socket, deadline)

      {:error, :ealready} ->
        await_readiness(socket, deadline, timeout)

      {:error, reason} when reason in [:closed, :econnreset] ->
        :ok

      {:error, _} = error ->
        error

      {:ok, <<>>} ->
        :ok
    end
  end

  # Process may already have armed a :nowait read when the Port died.
  defp await_readiness(socket, deadline, timeout) do
    receive do
      {:"$socket", ^socket, :select, _} -> await_eof(socket, deadline)
      {:"$socket", ^socket, :abort, _} -> await_eof(socket, deadline)
    after
      timeout -> {:error, :timeout}
    end
  end
end

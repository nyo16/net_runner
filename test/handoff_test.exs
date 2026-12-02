defmodule NetRunner.HandoffTest do
  use ExUnit.Case, async: true

  import NetRunner.TestHelpers

  alias NetRunner.Nif
  alias NetRunner.Process.{Exec, Pipe, Protocol}

  test "owner death closes a handoff receiver with a live select registration" do
    {socket, peer} = uds_pair()
    parent = self()

    {owner, monitor} =
      spawn_monitor(fn ->
        {:ok, fd} = :socket.getopt(socket, {:otp, :fd})
        {:ok, receiver} = Nif.nif_handoff_receiver(fd)
        :eagain = Nif.nif_receive_fds(receiver, false)
        send(parent, {:waiting, receiver})
        Process.sleep(:infinity)
      end)

    on_exit(fn -> Process.exit(owner, :kill) end)
    assert_receive {:waiting, receiver}, 5_000
    :ok = :socket.close(socket)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, 5_000
    # EOF checks the actual kernel fd, even with the resource kept live here.
    assert {:error, :closed} = :socket.recv(peer, 1, [], 5_000)
    assert {:error, :closed} = Nif.nif_read(receiver, 1)
  end

  test "handoff timeout closes the selector, not the protocol socket" do
    {beam, peer} = uds_pair()
    deadline = System.monotonic_time(:millisecond)
    assert {:error, {:recvmsg_failed, :timeout}} = Exec.receive_fds(beam, false, deadline)

    :ok = :socket.send(peer, "x")
    assert {:ok, "x"} = :socket.recv(beam, 1, [], 1_000)
    :ok = :socket.close(beam)
    assert {:error, :closed} = :socket.recv(peer, 1, [], 1_000)
  end

  test "rejecting the trailing descriptor closes the entire batch, including a PTY duplicate" do
    for {pty, count} <- [{false, 4}, {true, 2}] do
      {beam, shepherd} = uds_pair()
      {transferred, observer} = uds_pair()
      {:ok, fd} = :socket.getopt(transferred, {:otp, :fd})
      # Each right is a real, distinct socket descriptor, but the last slot
      # requires a pidfd. Validation fails after the I/O slots are prepared.
      rights = :binary.copy(<<fd::native-signed-32>>, count)
      message = %{iov: [<<0>>], ctrl: [%{level: :socket, type: :rights, data: rights}]}
      :ok = :socket.sendmsg(shepherd, message)
      :ok = :socket.close(transferred)

      assert {:error, :unsupported_fd_type} = Exec.receive_fds(beam, pty)
      assert {:error, :closed} = :socket.recv(observer, 1, [], 5_000)
    end
  end

  for mode <- [:pipe, :pty] do
    @mode mode
    test "abandoning the #{@mode} handoff before ACK releases all resources without exec" do
      dir = tmp_dir("nr_ack")
      path = Path.join(dir, "s")
      marker = Path.join(dir, "ran")
      token = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      {:ok, listener} = :socket.open(:local, :stream)
      :ok = :socket.bind(listener, %{family: :local, path: path})
      :ok = :socket.listen(listener)
      args = ["-c", ~S(printf ran > "$1"), "sh", marker]
      {argv, nil} = Protocol.shepherd_argv(path, "/bin/sh", args, pty: @mode == :pty)
      shepherd = Path.join(to_string(:code.priv_dir(:net_runner)), "shepherd")
      port = Port.open({:spawn_executable, shepherd}, [:nouse_stdio, :exit_status, args: argv])
      true = Port.command(port, token)
      parent = self()

      {owner, monitor} =
        spawn_monitor(fn ->
          {:ok, conn} = :socket.accept(listener, 5_000)
          {:ok, ^token} = :socket.recv(conn, 32, [], 5_000)
          {:ok, pipes} = Exec.receive_fds(conn, @mode == :pty)
          deadline = System.monotonic_time(:millisecond) + 5_000
          {:ok, pid} = Protocol.recv_child_started(conn, deadline)
          send(parent, {:adopted, pid, pipes})
          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(owner, :kill) end)
      assert_receive {:adopted, pid, pipes}, 5_000
      :ok = :socket.close(listener)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, 5_000
      assert_receive {^port, {:exit_status, 1}}, 5_000
      refute File.exists?(marker)
      refute os_pid_alive?(pid)

      # Keeping every resource alive rules out GC as the reason it closed.
      for {_name, %Pipe{} = pipe} <- pipes do
        eventually(fn -> assert {:error, :closed} = Pipe.read(pipe, 1) end)
      end
    end
  end

  # The other side of the ACK: Process.start/3 has returned, but the shepherd
  # has not yet read the ACK when it is asked to terminate. The command must
  # not run, and the caller gets the parked child's status, not a ladder 143.
  test "a termination signal before the ACK is read aborts the spawn without exec" do
    dir = tmp_dir("nr_term")
    path = Path.join(dir, "s")
    marker = Path.join(dir, "ran")
    token = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    {:ok, listener} = :socket.open(:local, :stream)
    :ok = :socket.bind(listener, %{family: :local, path: path})
    :ok = :socket.listen(listener)
    args = ["-c", ~S(printf ran > "$1"), "sh", marker]
    {argv, nil} = Protocol.shepherd_argv(path, "/bin/sh", args, [])
    shepherd = Path.join(to_string(:code.priv_dir(:net_runner)), "shepherd")
    port = Port.open({:spawn_executable, shepherd}, [:nouse_stdio, :exit_status, args: argv])
    true = Port.command(port, token)

    {:ok, conn} = :socket.accept(listener, 5_000)
    :ok = :socket.close(listener)
    {:ok, ^token} = :socket.recv(conn, 32, [], 5_000)
    {:ok, pipes} = Exec.receive_fds(conn, false)
    {:ok, child} = Protocol.recv_child_started(conn, System.monotonic_time(:millisecond) + 5_000)

    # No ACK was sent, so the shepherd is still waiting for it.
    {:os_pid, shepherd_pid} = Port.info(port, :os_pid)
    {_, 0} = System.cmd("kill", ["-TERM", Integer.to_string(shepherd_pid)])

    assert {{:shepherd_error, message}, rest} = recv_frame(conn, <<>>)
    assert message =~ "terminated by signal"
    assert {{:child_exited, status}, <<>>} = recv_frame(conn, rest)
    # The parked child saw its gate close (127) or lost the race to SIGKILL (137).
    assert status in [127, 137]
    assert_receive {^port, {:exit_status, 1}}, 5_000
    refute File.exists?(marker)
    refute os_pid_alive?(child)
    for {_name, %Pipe{} = pipe} <- pipes, do: Pipe.close(pipe)
  end

  defp recv_frame(conn, buffer) do
    case Protocol.parse_uds_message(buffer) do
      {:ok, frame, rest} ->
        {frame, rest}

      :incomplete ->
        {:ok, more} = :socket.recv(conn, 0, [], 5_000)
        recv_frame(conn, buffer <> more)
    end
  end
end

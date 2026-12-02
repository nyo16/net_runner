defmodule NetRunner.ProcessFinalizationTest do
  # The startup-order test pauses the shared watcher supervisor before init's
  # first stderr read. No OS child or BEAM process needs a timed sleep.
  use ExUnit.Case, async: false

  import NetRunner.TestHelpers

  alias NetRunner.Process, as: Proc
  alias NetRunner.Process.Pipe

  test "finite waits keep their call timeout and don't accumulate on a live caller" do
    pid = start_proc("cat", [])
    caller = self()

    first =
      Task.async(fn ->
        send(caller, {:wait_result, Proc.await_exit(pid, 10_000)})
        receive do: (:finish -> :ok)
      end)

    eventually(fn -> assert monitored?(pid, first.pid) end)

    # The caller can time out while the server is unable even to register
    # the wait. Its timeout must not depend on mailbox service.
    :ok = :sys.suspend(pid)

    try do
      assert {:timeout, {GenServer, :call, [^pid, :await_exit, 10]}} =
               catch_exit(Proc.await_exit(pid, 10))
    after
      :sys.resume(pid)
    end

    for _ <- 1..3 do
      assert {:timeout, {GenServer, :call, [^pid, :await_exit, 10]}} =
               catch_exit(Proc.await_exit(pid, 10))
    end

    eventually(fn ->
      map_size(:sys.get_state(pid).awaiting_exit) == 1 and not monitored?(pid, caller)
    end)

    :ok = Proc.close_stdin(pid)
    assert_receive {:wait_result, {:ok, 0}}, 2_000
    refute monitored?(pid, first.pid)
    send(first.pid, :finish)
    assert :ok = Task.await(first)
    assert :sys.get_state(pid).awaiting_exit == %{}
  end

  test "a dead caller's unbounded wait is reclaimed before the child exits" do
    pid = start_proc("cat", [])
    {waiter, ref} = spawn_monitor(fn -> Proc.await_exit(pid) end)
    eventually(fn -> assert monitored?(pid, waiter) end)
    Process.exit(waiter, :kill)
    assert_receive {:DOWN, ^ref, :process, ^waiter, :killed}, 2_000
    eventually(fn -> assert :sys.get_state(pid).awaiting_exit == %{} end)
    assert Proc.alive?(pid)
  end

  test "initial stderr is committed before a call queued during startup" do
    dir = tmp_dir("nr_first_stderr")
    ready = Path.join(dir, "ready")
    name = __MODULE__.Starting
    owner = self()
    supervisor = NetRunner.WatcherSupervisor
    :ok = :sys.suspend(supervisor)

    {startup, request} =
      try do
        command = ~S(printf FIRST >&2; : > "$1"; read -r go; printf LAST >&2)

        startup =
          Task.async(fn ->
            Proc.start("sh", ["-c", command, "sh", ready], name: name, owner: owner)
          end)

        eventually(fn -> assert File.exists?(ready) end)
        # The child has written FIRST. Its server is still inside init, so
        # this request is ahead of any self-send from the first stderr read.
        {startup, :gen_server.send_request(name, :stderr_tail)}
      after
        :ok = :sys.resume(supervisor)
      end

    assert {:ok, pid} = Task.await(startup)
    on_exit(fn -> Proc.stop(pid) end)
    assert {:reply, "FIRST"} = :gen_server.receive_response(request, 2_000)
    assert :ok = Proc.write(pid, "go\n")
    assert {:ok, 0} = Proc.await_exit(pid, 2_000)
    assert Proc.stderr_tail(pid) == "FIRSTLAST"
    assert Proc.stats(pid).bytes_err == 9
  end

  test "exit consumes the buffered diagnostics, not subsequent writes or EOF" do
    # An independent, test-owned writer models an inherited write end without
    # letting an OS descendant escape cleanup. It keeps the pipe open until
    # *after* await_exit. Its stderr remains manual so it can't race the drain.
    writer = start_proc("sh", ["-c", writer_script()], stderr: :disabled)
    assert {:ok, count} = Proc.read(writer)
    buffered = count |> String.trim() |> String.to_integer()
    source = :sys.get_state(writer).stderr

    assert buffered > 0
    pid = start_proc("sh", ["-c", "read -r go"], stderr_drain_chunks: 1, stderr_tail_bytes: 32)

    :sys.replace_state(pid, fn state ->
      Pipe.close(state.stderr)
      %{state | stderr: source}
    end)

    # Queue the observations behind the exit but before any continuation the
    # old one-pass exit drain would post.
    :ok = :sys.suspend(pid)

    {stats_request, tail_request} =
      try do
        %{stdin: stdin, shepherd_port: port} = :sys.get_state(pid)
        {:ok, 3} = Pipe.write(stdin, "go\n")

        eventually(fn ->
          {:messages, messages} = Process.info(pid, :messages)
          assert Enum.any?(messages, &match?({^port, {:exit_status, _}}, &1))
        end)

        {:gen_server.send_request(pid, :stats), :gen_server.send_request(pid, :stderr_tail)}
      after
        :ok = :sys.resume(pid)
      end

    assert {:reply, %{exit_status: 0, bytes_err: ^buffered}} =
             :gen_server.receive_response(stats_request, 2_000)

    assert {:reply, tail} = :gen_server.receive_response(tail_request, 2_000)
    assert tail == :binary.copy("x", min(32, buffered))
    assert {:ok, 0} = Proc.await_exit(pid, 2_000)

    assert :ok = Proc.write(writer, "go\n")
    assert {:ok, _} = Proc.await_exit(writer, 2_000)
    assert :eof = Proc.read_stderr(pid)
    assert Proc.stats(pid).bytes_err == buffered
    assert Proc.stderr_tail(pid) == tail
  end

  test "an oversized await_exit timeout cannot crash the server timer" do
    pid = start_proc("cat", [])

    assert_raise ArgumentError, ~r/await_exit timeout/, fn ->
      Proc.await_exit(pid, 4_294_967_296)
    end

    assert :ok = Proc.close_stdin(pid)
    assert {:ok, 0} = Proc.await_exit(pid, 4_294_967_295)
  end

  test "explicit nil budgets are rejected in the caller" do
    for key <- [:write_budget, :stderr_drain_chunks] do
      assert_raise ArgumentError, ~r/#{key} must be a positive integer/, fn ->
        Proc.validate_opts!([{key, nil}])
      end
    end
  end

  # Fill up to this platform's actual pipe capacity without assuming Linux
  # granted pipe growth. On a grown pipe several 64 KiB reads are required.
  # Minimal images without perl still exercise the open-writer cutoff.
  defp writer_script do
    if System.find_executable("perl") do
      ~S"""
      exec perl -MFcntl=:DEFAULT -e '
        fcntl(STDERR, F_SETFL, O_NONBLOCK) or die "$!";
        my $block = "x" x 4096;
        my $count = 0;
        while (defined(my $n = syswrite(STDERR, $block))) { $count += $n; }
        die "$!" unless $!{EAGAIN} || $!{EWOULDBLOCK};
        syswrite(STDOUT, "$count\n");
        scalar <STDIN>;
        syswrite(STDERR, "LATE");'
      """
    else
      "printf x >&2; echo 1; read -r go; printf LATE >&2"
    end
  end

  defp start_proc(cmd, args, opts \\ []) do
    {:ok, pid} = Proc.start(cmd, args, opts)
    on_exit(fn -> Proc.stop(pid) end)
    pid
  end

  defp monitored?(server, pid) do
    {:monitors, monitors} = Process.info(server, :monitors)
    {:process, pid} in monitors
  end
end

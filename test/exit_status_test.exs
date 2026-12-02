defmodule NetRunner.ExitStatusTest do
  use ExUnit.Case, async: true

  import NetRunner.TestHelpers

  alias NetRunner.Process, as: Proc
  alias NetRunner.Process.Protocol

  @echo System.find_executable("echo") || raise("these tests require `echo`")

  # Fast exits used to be lost when the FD receive discarded coalesced
  # frames. The exec gate now holds the child until after adoption.
  describe "fast-exiting children" do
    test "reports the real exit status, not a synthetic 137" do
      assert {"hi\n", 0} = NetRunner.run([@echo, "hi"])
    end

    test "preserves a non-zero status" do
      assert {"", 3} = NetRunner.run(["/bin/sh", "-c", "exit 3"])
    end

    test "a slow child still reports correctly" do
      assert {"hi\n", 0} = NetRunner.run(["/bin/sh", "-c", "sleep 0.2; echo hi"])
      assert {"", 3} = NetRunner.run(["/bin/sh", "-c", "sleep 0.2; exit 3"])
    end

    test "output is complete even though the child already exited" do
      payload = String.duplicate("x", 40_000)
      assert {^payload, 0} = NetRunner.run(["/bin/sh", "-c", "printf %s #{payload}"])
    end
  end

  # Unit-level guard on the framing itself: these are the shapes a stream
  # socket can hand us, and every one of them has to be handled without
  # losing bytes.
  describe "parse_uds_message/1" do
    @started 0x80
    @exited 0x81
    @error 0x82

    test "parses a lone MSG_CHILD_EXITED" do
      assert {:ok, {:child_exited, 7}, <<>>} =
               Protocol.parse_uds_message(<<@exited, 7::big-unsigned-32>>)
    end

    test "parses MSG_CHILD_EXITED coalesced behind MSG_CHILD_STARTED" do
      buffer = <<@started, 4242::big-unsigned-32, @exited, 0::big-unsigned-32>>
      assert {:ok, {:child_exited, 0}, <<>>} = Protocol.parse_uds_message(buffer)
    end

    test "returns the unconsumed remainder so a second frame is not lost" do
      buffer = <<@exited, 1::big-unsigned-32, @exited, 2::big-unsigned-32>>
      assert {:ok, {:child_exited, 1}, rest} = Protocol.parse_uds_message(buffer)
      assert {:ok, {:child_exited, 2}, <<>>} = Protocol.parse_uds_message(rest)
    end

    test "parses a length-prefixed MSG_ERROR" do
      assert {:ok, {:shepherd_error, "boom"}, <<>>} =
               Protocol.parse_uds_message(<<@error, 4::big-unsigned-16, "boom">>)
    end

    test "reports :incomplete for a truncated frame instead of consuming it" do
      assert :incomplete = Protocol.parse_uds_message(<<>>)
      assert :incomplete = Protocol.parse_uds_message(<<@exited>>)
      assert :incomplete = Protocol.parse_uds_message(<<@exited, 0, 0>>)
      assert :incomplete = Protocol.parse_uds_message(<<@error, 4::big-unsigned-16, "bo">>)
      assert :incomplete = Protocol.parse_uds_message(<<@started, 0, 0>>)
    end

    test "rejects an unknown opcode rather than stalling" do
      assert {:error, {:unknown_message, 0x42}} = Protocol.parse_uds_message(<<0x42, 0, 0>>)
    end
  end

  describe "set_owner/2" do
    test "replaces the previous owner monitor instead of stacking on it" do
      first = spawn(fn -> Process.sleep(:infinity) end)
      {:ok, pid} = Proc.start("/bin/sh", ["-c", "sleep 5"], owner: first)

      # Hand ownership to a second process, then kill the original owner. The
      # OS process must survive: only the *current* owner's death tears it down.
      second = spawn(fn -> Process.sleep(:infinity) end)
      assert :ok = Proc.set_owner(pid, second)

      ref_first = Process.monitor(first)
      Process.exit(first, :kill)
      # Positive synchronization instead of a fixed window: once OUR monitor
      # fired, `first` has terminated and every monitor message it owed (the
      # stale one, if set_owner leaked it) has been dispatched. The get_state
      # round-trip then guarantees the Process drained its queue past any
      # would-be teardown before we probe.
      assert_receive {:DOWN, ^ref_first, :process, ^first, :killed}, 2_000
      _ = :sys.get_state(pid)
      assert Process.alive?(pid)
      assert Proc.alive?(pid)

      # The new owner dying does stop it.
      ref = Process.monitor(pid)
      Process.exit(second, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
    end
  end

  describe "post-spawn MSG_ERROR" do
    import ExUnit.CaptureLog

    test "is recorded in stats as :shepherd_error" do
      # The current shepherd only emits MSG_ERROR before the fd handshake, so
      # the post-spawn path is driven by injecting the frame into the UDS
      # carry and waking the drain the same way a readiness message would.
      {:ok, pid} = Proc.start("sleep", ["100"])
      assert Proc.stats(pid).shepherd_error == nil

      msg = "cgroup_cleanup: write to cgroup.kill failed"
      frame = <<0x82, byte_size(msg)::big-unsigned-16, msg::binary>>
      %{uds_socket: socket} = :sys.get_state(pid)

      log =
        capture_log(fn ->
          :sys.replace_state(pid, &%{&1 | uds_carry: &1.uds_carry <> frame})
          send(pid, {:"$socket", socket, :select, make_ref()})
          assert Proc.stats(pid).shepherd_error == msg
        end)

      assert log =~ "shepherd reported error"
      assert Proc.alive?(pid)

      Proc.kill(pid, :sigkill)
      Proc.await_exit(pid)
    end
  end

  # The wire path of a spawn-stage shepherd failure: the shepherd replaces the
  # expected SCM_RIGHTS payload with a bare MSG_ERROR frame on the UDS. A real
  # socket pair covers both the native recvmsg and length-prefixed diagnostic.
  describe "receive_fds/2 shepherd MSG_ERROR" do
    alias NetRunner.Process.Exec

    test "surfaces the diagnostic instead of an fd-count mismatch" do
      {beam_side, shepherd_side} = uds_pair()

      msg = "cgroup_setup: net_runner/x already exists; teardown would not be owned"
      :ok = :socket.send(shepherd_side, <<0x82, byte_size(msg)::big-unsigned-16, msg::binary>>)

      assert {:error, {:shepherd_error, ^msg}} = Exec.receive_fds(beam_side)
    end

    test "reads exactly one start frame and leaves following bytes for the command loop" do
      {beam_side, shepherd_side} = uds_pair()
      exited = <<0x81, 3::big-32>>
      :ok = :socket.send(shepherd_side, <<0x80, 42::big-32, exited::binary>>)
      deadline = System.monotonic_time(:millisecond) + 1_000

      assert {:ok, 42} = Protocol.recv_child_started(beam_side, deadline)
      assert {:ok, ^exited} = :socket.recv(beam_side, 5, [], 1_000)
    end

    test "reports errors, truncated frames, early exits and unknown opcodes during handoff" do
      for {bytes, expected} <- [
            {<<0x82, 5::big-16, "hello">>, {:shepherd_error, "hello"}},
            {<<0x82, 5::big-16, "he">>, {:recv_failed, :closed}},
            {<<0x80, 0, 0>>, {:recv_failed, :closed}},
            {<<0x81, 3::big-32>>, {:child_exited_immediately, 3}},
            {<<0x7F>>, {:unexpected_message, <<0x7F>>}}
          ] do
        {beam_side, shepherd_side} = uds_pair()
        :ok = :socket.send(shepherd_side, bytes)
        :ok = :socket.shutdown(shepherd_side, :write)
        deadline = System.monotonic_time(:millisecond) + 1_000

        assert {:error, ^expected} = Protocol.recv_child_started(beam_side, deadline)
      end
    end
  end

  describe "unknown shepherd frame opcode (N-4)" do
    import ExUnit.CaptureLog

    # Sticky, like the shepherd's own command parser: after an unknown
    # opcode nothing is parsed again, so payload bytes of a frame from a
    # newer protocol can never be misread as MSG_CHILD_EXITED.
    test "every later frame is ignored, even a valid MSG_CHILD_EXITED" do
      {:ok, pid} = Proc.start("sleep", ["100"])
      on_exit(fn -> Proc.stop(pid) end)
      %{uds_socket: socket} = :sys.get_state(pid)

      inject = fn bytes ->
        :sys.replace_state(pid, &%{&1 | uds_carry: &1.uds_carry <> bytes})
        send(pid, {:"$socket", socket, :select, make_ref()})
        :sys.get_state(pid)
      end

      log = capture_log(fn -> assert %{protocol_error?: true} = inject.(<<0x7F>>) end)
      assert log =~ "unknown shepherd frame opcode 0x7F"

      # A separate, later read: still ignored.
      assert %{status: :running, uds_carry: <<>>} = inject.(<<0x81, 0::big-32>>)
      assert Proc.alive?(pid)
    end

    # The shepherd still reaps the child and exits 0, but its exit frame was
    # ignored. A shepherd that exits on its own has already reaped, so the
    # BEAM must not group-kill a pgid that may be reused, and must not claim
    # 137: the status is unknown (255).
    test "a lost exit report from a normally-exiting shepherd is 255, not an orphan kill" do
      {:ok, pid} = Proc.start("sh", ["-c", "sleep 0.3; exit 3"])
      on_exit(fn -> Proc.stop(pid) end)
      %{uds_socket: socket} = :sys.get_state(pid)

      log =
        capture_log(fn ->
          :sys.replace_state(pid, &%{&1 | uds_carry: &1.uds_carry <> <<0x7F>>})
          send(pid, {:"$socket", socket, :select, make_ref()})
          assert {:ok, 255} = Proc.await_exit(pid, 5_000)
        end)

      # 255 (not the orphan path's 137) proves no orphan kill ran. Refuting
      # the orphan log line would race other async tests' captured logs.
      assert log =~ "exit report was lost"
    end
  end
end

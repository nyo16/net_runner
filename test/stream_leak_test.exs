defmodule NetRunner.StreamLeakTest do
  # Every way a stream (and run/2) can end, repeated inside ONE caller that
  # stays alive while the ledger is checked. A long-lived caller, such as a
  # GenServer or a LiveView streaming many commands, must be left with
  # nothing: no descriptor, port, BEAM process, socket file, OS process, link,
  # monitor or message.
  #
  # Not async: the ledger covers the whole VM.
  use ExUnit.Case, async: false

  import NetRunner.TestHelpers

  alias NetRunner.Process, as: Proc
  alias NetRunner.TestHelpers.Ledger

  @iterations 10
  @payload_size 262_144

  setup_all do
    # Load every code path once, so lazily started machinery is in the baseline.
    assert @payload_size == byte_count(NetRunner.stream!(~w(cat), input: payload()))
    assert [_] = NetRunner.stream!(["yes"]) |> Enum.take(1)
    _ = Ledger.settled()
    :ok
  end

  setup do
    # The previous test asserted an empty ledger, so one snapshot is settled.
    {:ok, ledger: Ledger.snapshot(), caller: Ledger.caller()}
  end

  # Built at run time: a 256 KiB literal in a pattern takes the compiler over a minute.
  defp payload, do: :binary.copy("0123456789abcdef", div(@payload_size, 16))

  defp byte_count(stream), do: Enum.reduce(stream, 0, &(byte_size(&1) + &2))

  defp repeat(context, iterations \\ @iterations, fun) do
    for _ <- 1..iterations, do: fun.()
    Ledger.assert_caller_clean(context.caller)
    Ledger.assert_no_residue(context.ledger)
  end

  # Runs `fun` in a process that is then killed once it reports a chunk.
  defp kill_consumer_after_first_chunk(stream_fun) do
    test = self()
    ref = make_ref()

    {consumer, monitor} =
      spawn_monitor(fn -> Enum.each(stream_fun.(), fn _chunk -> send(test, ref) end) end)

    assert_receive ^ref, 5_000
    Process.exit(consumer, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^consumer, :killed}
    flush(ref)
  end

  defp flush(ref) do
    receive do
      ^ref -> flush(ref)
    after
      0 -> :ok
    end
  end

  describe "a stream leaves nothing behind when" do
    test "it is consumed to the end", context do
      repeat(context, fn ->
        assert @payload_size == byte_count(NetRunner.stream!(~w(cat), input: payload()))
      end)
    end

    test "the consumer halts early", context do
      repeat(context, fn -> assert [_, _] = NetRunner.stream!(["yes"]) |> Enum.take(2) end)
    end

    test "the consumer halts while the writer still has input", context do
      repeat(context, fn ->
        input = Stream.repeatedly(fn -> payload() end)
        assert [_] = NetRunner.stream!(~w(cat), input: input) |> Enum.take(1)
      end)
    end

    test "the child exits without reading its input", context do
      input = :binary.copy(payload(), 8)

      repeat(context, fn ->
        assert 10 == byte_count(NetRunner.stream!(["head", "-c", "10"], input: input))
      end)
    end

    test "the consumer raises or throws", context do
      repeat(context, fn ->
        assert_raise RuntimeError, fn ->
          Enum.each(NetRunner.stream!(["yes"]), fn _ -> raise "consumer failed" end)
        end

        assert :thrown ==
                 catch_throw(Enum.each(NetRunner.stream!(["yes"]), fn _ -> throw(:thrown) end))
      end)
    end

    test "it is suspended and halted by zip, find and reduce_while", context do
      repeat(context, fn ->
        assert [_, _] = NetRunner.stream!(["yes"]) |> Stream.zip(1..2) |> Enum.to_list()
        assert is_binary(Enum.find(NetRunner.stream!(["yes"]), fn _ -> true end))

        assert :halted ==
                 Enum.reduce_while(NetRunner.stream!(["yes"]), 0, fn _, _ -> {:halt, :halted} end)
      end)
    end

    test "its consumer is killed mid-stream", context do
      repeat(context, fn ->
        kill_consumer_after_first_chunk(fn -> NetRunner.stream!(["yes"]) end)
      end)
    end

    test "its consumer is killed while the writer still has input", context do
      repeat(context, fn ->
        kill_consumer_after_first_chunk(fn ->
          NetRunner.stream!(~w(cat), input: Stream.repeatedly(fn -> payload() end))
        end)
      end)
    end

    test "it is built by a process that exits without consuming it", context do
      repeat(context, fn ->
        {builder, monitor} = spawn_monitor(fn -> NetRunner.stream!(["sleep", sleep_marker()]) end)
        assert_receive {:DOWN, ^monitor, :process, ^builder, :normal}, 5_000
      end)
    end

    test "it is built in one process and consumed in another", context do
      repeat(context, fn ->
        stream = NetRunner.stream!(~w(cat), input: payload())
        assert @payload_size == Task.await(Task.async(fn -> byte_count(stream) end))
      end)
    end

    test "the child is killed from outside", context do
      repeat(context, fn ->
        ["sh", "-c", "echo $$; exec sleep #{sleep_marker()}"]
        |> NetRunner.stream!()
        |> Enum.each(fn chunk ->
          assert {_, 0} = System.cmd("kill", ["-9", String.trim(chunk)])
        end)
      end)
    end

    @tag :capture_log
    test "its shepherd is killed", context do
      repeat(context, fn ->
        stream = NetRunner.stream!(["sh", "-c", "echo $$; exec sleep #{sleep_marker()}"])

        child =
          Enum.reduce(stream, nil, fn chunk, nil ->
            child = chunk |> String.trim() |> String.to_integer()
            assert {_, 0} = System.cmd("kill", ["-9", to_string(parent_pid!(child))])
            child
          end)

        # The BEAM's orphan kill, not the dead shepherd, ends the child.
        assert eventually(fn -> not os_pid_alive?(child) end)
      end)
    end

    test "it runs on a PTY", context do
      repeat(context, 3, fn ->
        assert NetRunner.stream!(["sh", "-c", "echo hi"], pty: true) |> Enum.join() =~ "hi"
        assert [_] = NetRunner.stream!(["yes"], pty: true) |> Enum.take(1)
      end)
    end

    test "the consumer halts while stderr is still flooding", context do
      for mode <- [:consume, :disabled] do
        repeat(context, 5, fn ->
          assert [_] =
                   ["sh", "-c", "echo hi; exec yes >&2"]
                   |> NetRunner.stream!(stderr: mode)
                   |> Enum.take(1)
        end)
      end
    end

    test "a background job in its group still holds stdout", context do
      repeat(context, fn ->
        script = "sleep #{sleep_marker()} & echo hi; wait"
        assert [_] = NetRunner.stream!(["sh", "-c", script]) |> Enum.take(1)
      end)
    end

    test "many run at once, some halted", context do
      repeat(context, 3, fn ->
        1..32
        |> Task.async_stream(
          fn
            i when rem(i, 2) == 0 -> byte_count(NetRunner.stream!(~w(cat), input: payload()))
            _ -> NetRunner.stream!(["yes"]) |> Enum.take(2) |> length()
          end,
          max_concurrency: 32,
          timeout: 30_000
        )
        |> Enum.each(fn {:ok, result} -> assert result in [@payload_size, 2] end)
      end)
    end
  end

  describe "run/2 leaves nothing behind when" do
    test "it succeeds, times out, overflows its cap or fails to spawn", context do
      repeat(context, fn ->
        assert {payload(), 0} == NetRunner.run(~w(cat), input: payload())
        assert {:error, :timeout} = NetRunner.run(["sleep", sleep_marker()], timeout: 20)

        assert {:error, {:max_output_exceeded, _}} =
                 NetRunner.run(["yes"], max_output_size: 4_096)

        assert {:error, {:shepherd_error, _}} =
                 NetRunner.run(~w(true), cwd: "/nonexistent/net_runner_ledger")
      end)
    end
  end

  describe "backpressure bounds memory" do
    test "a consumer that stops reading stalls the child instead of filling the VM" do
      {:ok, pid} = Proc.start("yes", [])
      assert {:ok, _} = Proc.read(pid)

      :erlang.garbage_collect()
      binary_before = :erlang.memory(:binary)
      # `yes` produces hundreds of MiB in this time when nothing holds it back.
      Process.sleep(300)

      info = Process.info(pid, [:memory, :message_queue_len])
      assert info[:message_queue_len] == 0
      assert info[:memory] < 1_048_576
      assert :erlang.memory(:binary) - binary_before < 8 * 1_048_576

      stats = Proc.stats(pid)
      Process.sleep(100)
      # Nothing was read on the caller's behalf while it was idle.
      assert Proc.stats(pid).bytes_out == stats.bytes_out

      Proc.stop(pid)
    end
  end
end

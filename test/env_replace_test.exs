defmodule NetRunner.EnvReplaceTest do
  use ExUnit.Case, async: true

  import NetRunner.TestHelpers

  alias NetRunner.Process.{Exec, Pipe, Protocol}

  @sh "/bin/sh"

  # The `+` form distinguishes an unset variable from an empty value.
  @report "echo \"[$PROBE_ONE][${PROBE_ONE+set}][$PROBE_TWO][${PROBE_TWO+set}]\""

  # The ambient probe is HOME, which the BEAM already has: System.put_env in
  # an async module would change the environment every concurrently spawned
  # child inherits.
  setup do
    if System.get_env("HOME") in [nil, ""],
      do: flunk("these tests need a non-empty HOME in the BEAM's environment")

    {:ok, ambient: "HOME"}
  end

  describe "env: {:replace, environment}" do
    test "gives the child the selection and nothing ambient", %{ambient: name} do
      script = "#{@report}; echo [${#{name}-absent}]"

      assert {"[one][set][two][set]\n[absent]\n", 0} =
               NetRunner.run([@sh, "-c", script],
                 env: {:replace, %{"PROBE_ONE" => "one", "PROBE_TWO" => "two"}}
               )
    end

    test "takes a list of pairs as readily as a map", %{ambient: name} do
      script = "#{@report}; echo [${#{name}-absent}]"

      assert {"[one][set][two][set]\n[absent]\n", 0} =
               NetRunner.run([@sh, "-c", script],
                 env: {:replace, [{"PROBE_ONE", "one"}, {"PROBE_TWO", "two"}]}
               )
    end

    test "an empty replacement leaves the child nothing the caller did not select" do
      env = System.find_executable("env") || flunk("this test needs `env` as an executable")

      for empty <- [%{}, []] do
        assert {"", 0} = NetRunner.run([env], env: {:replace, empty})
      end

      assert {"PROBE_ONE=one\n", 0} =
               NetRunner.run([env], env: {:replace, %{"PROBE_ONE" => "one"}})
    end

    @tag :linux_only
    test "the shepherd itself never receives an unselected variable", %{ambient: name} do
      # The child's parent is the shepherd, and /proc/<pid>/environ is the
      # environment block the port handed it. The shepherd is non-dumpable
      # (PR_SET_DUMPABLE 0), so reading that file needs CAP_SYS_PTRACE; without
      # it nothing can read it at all, the stronger guarantee the hardening
      # tests assert. Overlay mode inherits the variable, so it doubles as the
      # check that the probe can see the shepherd's environment here.
      script =
        "tr '\\0' '\\n' < /proc/$PPID/environ 2>/dev/null | grep -c '^#{name}=' || true"

      case NetRunner.run([@sh, "-c", script]) do
        {"1\n", 0} ->
          assert {"0\n", 0} =
                   NetRunner.run([@sh, "-c", script],
                     env: {:replace, %{"PATH" => "/usr/bin:/bin"}}
                   )

        {"0\n", 0} ->
          require Logger
          Logger.warning("[degraded] shepherd environ unreadable here (non-dumpable shepherd)")
      end
    end

    test "the shepherd filters the child's environment on its own" do
      # Drives the shepherd directly, so the BEAM-side unset layer is out of
      # the picture: NET_RUNNER_LATE_VARIABLE reaches the shepherd, and only
      # its --replace-env allowlist can keep it from the child.
      dir = tmp_dir("nr_allowlist")
      socket_path = Path.join(dir, "shepherd.sock")
      result_path = Path.join(dir, "result")
      shepherd = Path.join(to_string(:code.priv_dir(:net_runner)), "shepherd")
      token = String.duplicate("0", 32)

      {:ok, listener} = :socket.open(:local, :stream)
      :ok = :socket.bind(listener, %{family: :local, path: socket_path})
      :ok = :socket.listen(listener)

      script = "printf %s \"${NET_RUNNER_LATE_VARIABLE-absent}\" > #{result_path}"

      port =
        Port.open(
          {:spawn_executable, shepherd},
          [
            :nouse_stdio,
            :exit_status,
            :binary,
            args: [socket_path, "--token-fd", "--replace-env", "0", "--", @sh, "-c", script],
            env: [{~c"NET_RUNNER_LATE_VARIABLE", ~c"leaked"}]
          ]
        )

      true = Port.command(port, token)
      {:ok, connection} = :socket.accept(listener, 5_000)
      {:ok, ^token} = :socket.recv(connection, 32, [], 5_000)
      {:ok, pipes} = Exec.receive_fds(connection)
      deadline = System.monotonic_time(:millisecond) + 5_000
      {:ok, _pid} = Protocol.recv_child_started(connection, deadline)
      :ok = :socket.send(connection, Protocol.handoff_ack())
      for {_name, %Pipe{} = pipe} <- pipes, do: Pipe.close(pipe)

      assert_receive {^port, {:exit_status, 0}}, 5_000
      assert File.read!(result_path) == "absent"

      :socket.close(connection)
      :socket.close(listener)
    end

    test "flag-like names stay names, never shepherd flags" do
      # The allowlist sits before "--" in the shepherd argv and is consumed by
      # count; a name like "--cwd" must not be parsed as an option.
      env = System.find_executable("env") || flunk("this test needs `env` as an executable")

      assert {output, 0} =
               NetRunner.run([env],
                 env: {:replace, %{"--" => "a", "--cwd" => "/", "--pty" => "b"}}
               )

      assert output |> String.split("\n", trim: true) |> Enum.sort() ==
               ["--=a", "--cwd=/", "--pty=b"]
    end

    test "a non-ASCII UTF-8 name survives the replacement" do
      env = System.find_executable("env") || flunk("this test needs `env` as an executable")

      assert {"NAMÉ=x\n", 0} = NetRunner.run([env], env: {:replace, %{"NAMÉ" => "x"}})
    end

    test "a non-ASCII UTF-8 value survives the replacement" do
      assert {"héllo", 0} =
               NetRunner.run([@sh, "-c", "printf %s \"$PROBE_ONE\""],
                 env: {:replace, %{"PROBE_ONE" => "héllo"}}
               )
    end

    test "a selected name that is also ambient takes the selected value", %{ambient: name} do
      assert {"mine\n", 0} =
               NetRunner.run([@sh, "-c", "echo $#{name}"], env: {:replace, %{name => "mine"}})
    end

    test "the command is looked up in the replacement's PATH and nothing else" do
      dir = tmp_dir("net_runner_replace")
      script = Path.join(dir, "probe_only_here")
      File.write!(script, "#!/bin/sh\necho found\n")
      File.chmod!(script, 0o755)

      assert {"found\n", 0} =
               NetRunner.run(["probe_only_here"], env: {:replace, %{"PATH" => dir}})

      assert {"", 127} =
               NetRunner.run(["probe_only_here"], env: {:replace, %{"PROBE_ONE" => "one"}})

      assert {"", 127} = NetRunner.run(["sh", "-c", "echo found"], env: {:replace, %{}})
    end
  end

  describe "a replacement that is not an environment" do
    test "is refused before anything is spawned" do
      assert_raise ArgumentError, fn ->
        NetRunner.run([@sh, "-c", "echo hi"], env: {:replace, nil})
      end
    end

    test "an unknown tag is refused rather than treated as an overlay" do
      assert_raise ArgumentError, ~r/:overlay.*\{:replace, environment\}/s, fn ->
        NetRunner.run([@sh, "-c", "echo hi"], env: {:overlay, %{"PROBE_ONE" => "one"}})
      end
    end
  end
end

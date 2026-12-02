defmodule NetRunner.CgroupLifecycleTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import NetRunner.TestHelpers

  alias NetRunner.Process, as: Proc

  @root "/sys/fs/cgroup/"

  defp leaf(prefix) do
    path = "net_runner/#{prefix}_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      _ = File.rmdir(@root <> path <> "/b")
      _ = File.rmdir(@root <> path)
    end)

    path
  end

  describe "isolation options off Linux (S-05)" do
    @tag :non_linux
    test "cgroup_path and no_new_privs: true raise instead of running unconfined" do
      assert_raise ArgumentError, ~r/:cgroup_path requires Linux/, fn ->
        Proc.start("echo", ["x"], cgroup_path: "net_runner/x")
      end

      assert_raise ArgumentError, ~r/:cgroup_path requires Linux/, fn ->
        NetRunner.run(["echo", "x"], cgroup_path: "net_runner/x")
      end

      assert_raise ArgumentError, ~r/no_new_privs: true requires Linux/, fn ->
        NetRunner.run(["echo", "x"], no_new_privs: true)
      end

      assert_raise ArgumentError, ~r/no_new_privs: true requires Linux/, fn ->
        NetRunner.Daemon.start_link(cmd: "sleep", args: ["1"], process_opts: [no_new_privs: true])
      end

      # Shape errors still win, so they read the same on every platform.
      assert_raise ArgumentError, ~r/cannot contain '\.\.'/, fn ->
        Proc.start("echo", ["x"], cgroup_path: "net_runner/a/../b")
      end

      # Not asking for isolation is fine everywhere.
      assert {"x\n", 0} = NetRunner.run(["echo", "x"], no_new_privs: false)
    end
  end

  describe "shepherd death with a cgroup (S-06)" do
    @tag :linux_only
    test "await_exit waits for native cleanup, so the path can be reused" do
      path = leaf("orphan")

      case Proc.start("sleep", ["100"], cgroup_path: path) do
        {:ok, pid} ->
          os_pid = Proc.os_pid(pid)

          capture_log(fn ->
            System.cmd("kill", ["-KILL", to_string(parent_pid!(os_pid))])
            assert {:ok, 137} = Proc.await_exit(pid, 5_000)
          end)

          refute File.exists?(@root <> path), "orphaned leaf was left behind"
          assert {"again\n", 0} = NetRunner.run(["echo", "again"], cgroup_path: path)
          Proc.stop(pid)

        {:error, reason} ->
          assert match?({:shepherd_error, _}, reason)
          degraded("S-06 cgroup test ran the fail-closed path: #{inspect(reason)}")
      end
    end

    @tag :linux_only
    test "cleanup does not need the BEAM owner to handle the shepherd's death" do
      path = leaf("native_orphan")

      case Proc.start("sleep", ["100"], cgroup_path: path) do
        {:ok, pid} ->
          shepherd = parent_pid!(Proc.os_pid(pid))
          :ok = :sys.suspend(pid)

          try do
            {_, 0} = System.cmd("kill", ["-KILL", Integer.to_string(shepherd)])
            eventually(fn -> not File.exists?(@root <> path) end, 5_000)
            assert {"", 0} = NetRunner.run(["true"], cgroup_path: path)
          after
            :sys.resume(pid)
          end

          assert {:ok, 137} = Proc.await_exit(pid)
          Proc.stop(pid)

        {:error, {:shepherd_error, reason}} ->
          degraded("suspended owner test requires cgroup delegation: #{inspect(reason)}")
      end
    end
  end

  describe "nested cgroup_path (S-14)" do
    @tag :linux_only
    test "a path under another spawn's live leaf is refused; that spawn is unaffected" do
      outer = leaf("nest")

      case Proc.start("sleep", ["100"], cgroup_path: outer) do
        {:ok, pid} ->
          assert {:error, {:shepherd_error, msg}} =
                   Proc.start("echo", ["x"], cgroup_path: outer <> "/b")

          assert msg =~ "has live processes"
          refute File.exists?(@root <> outer <> "/b")
          assert Proc.alive?(pid)
          # The exit frame follows the shepherd's cgroup cleanup, so on_exit's
          # rmdir cannot race it.
          :ok = Proc.kill(pid, :sigkill)
          assert {:ok, 137} = Proc.await_exit(pid, 5_000)
          refute File.exists?(@root <> outer)
          Proc.stop(pid)

        {:error, reason} ->
          assert match?({:shepherd_error, _}, reason)
          degraded("S-14 cgroup test ran the fail-closed path: #{inspect(reason)}")
      end
    end
  end

  describe "cgroup creation identity and completion" do
    @tag :linux_only
    test "an old shepherd's death does not kill or remove the successor at its path" do
      # The migration between siblings needs write permission on their common
      # ancestor's cgroup.procs. The delegated net_runner/ directory may be
      # writable without granting that permission on its own control files.
      common = leaf("reused")
      path = common <> "/job"
      parking = common <> "/parking"
      on_exit(fn -> File.rmdir(@root <> parking) end)
      full = @root <> path

      case Proc.start("sleep", ["100"], cgroup_path: path) do
        {:ok, old} ->
          on_exit(fn -> Proc.stop(old) end)
          os_pid = Proc.os_pid(old)
          shepherd = parent_pid!(os_pid)
          :ok = File.mkdir(@root <> parking)
          :ok = File.write(@root <> parking <> "/cgroup.procs", Integer.to_string(os_pid))
          :ok = File.rmdir(full)

          {:ok, successor} = Proc.start("cat", [], cgroup_path: path)
          on_exit(fn -> Proc.stop(successor) end)

          capture_log(fn ->
            {_, 0} = System.cmd("kill", ["-KILL", Integer.to_string(shepherd)])
            assert {:ok, 137} = Proc.await_exit(old, 5_000)
          end)

          assert File.dir?(full)
          assert :ok = Proc.write(successor, "still here\n")
          assert {:ok, "still here\n"} = Proc.read(successor)
          assert :ok = Proc.close_stdin(successor)
          assert {:ok, 0} = Proc.await_exit(successor)
          refute File.exists?(full)
          Proc.stop(old)
          Proc.stop(successor)

        {:error, {:shepherd_error, reason}} ->
          degraded("successor test requires cgroup delegation: #{inspect(reason)}")
      end
    end

    @tag :linux_only
    test "setup death before command fork leaves the path reusable; normal cleanup reaps its owner" do
      with_probe(fn probe, path ->
        for mode <- ["crash", "normal"] do
          assert {_, 0} = System.cmd(probe, [mode, path], stderr_to_stdout: true)
          refute File.exists?(@root <> path)
          assert {"", 0} = NetRunner.run(["true"], cgroup_path: path)
        end
      end)
    end

    @tag :linux_only
    test "cleanup removes non-UTF-8 subgroups whose total path exceeds PATH_MAX" do
      with_probe(fn probe, path ->
        assert {"", 0} = NetRunner.run([probe, "deep", @root <> path], cgroup_path: path)
        refute File.exists?(@root <> path)
        assert {"", 0} = NetRunner.run(["true"], cgroup_path: path)
      end)
    end
  end

  defp with_probe(test) do
    # Its own parent: the crash fixture briefly locks that directory to
    # prove EOF does not arrive before rmdir. No other test contends on it.
    path = leaf("guardian") <> "/job"
    on_exit(fn -> File.rmdir(@root <> path) end)

    case NetRunner.run(["true"], cgroup_path: path) do
      {"", 0} ->
        probe = Path.join(tmp_dir("nr_cgroup"), "probe")
        c_src = Path.expand("../c_src", __DIR__)
        fixture = Path.join(__DIR__, "support/cgroup_setup_probe.c")
        [cc | flags] = OptionParser.split(System.get_env("CC", "cc"))

        flags =
          if System.get_env("SANITIZE") == "1",
            do: ["-fsanitize=address,undefined" | flags],
            else: flags

        args = ["-std=c99", "-D_GNU_SOURCE", "-I", c_src, fixture, Path.join(c_src, "cgroup.c")]

        assert {_, 0} =
                 System.cmd(cc, flags ++ args ++ ["-o", probe],
                   env: [{"LD_PRELOAD", nil}],
                   stderr_to_stdout: true
                 )

        test.(probe, path)

      {:error, {:shepherd_error, reason}} ->
        degraded("native cgroup ownership test requires delegation: #{inspect(reason)}")
    end
  end
end

defmodule NetRunner.TestHelpers.Ledger do
  @moduledoc """
  Everything a spawn can leave behind, compared by identity.

  A count with a margin hides a slow leak and cannot say what leaked. A
  snapshot here records which descriptors, ports, BEAM processes, socket
  files and OS descendants exist, so a failure names the extra ones.

  Take the baseline with `settled/0` and compare with `assert_no_residue/2`
  while the process that ran the workload is still alive: cleanup that only
  happens when an owner dies must not hide a leak in a long-lived caller.
  """

  import ExUnit.Assertions
  import NetRunner.TestHelpers, only: [eventually: 2]

  @uds_base_dir_key {NetRunner.Process.Exec, :uds_base_dir}

  @doc "What exists right now."
  def snapshot do
    %{
      os_processes: os_descendants(),
      fds: fds(),
      ports: Port.list(),
      sockets: :socket.number_of(),
      processes: Process.list(),
      watchers: DynamicSupervisor.count_children(NetRunner.WatcherSupervisor).active,
      socket_files: socket_files()
    }
  end

  @doc "A snapshot taken once two consecutive ones agree."
  def settled do
    eventually(
      fn ->
        first = snapshot()
        Process.sleep(20)
        assert residue(first, snapshot()) == []
        first
      end,
      10_000
    )
  end

  @doc """
  Asserts that nothing exists now that did not exist at `baseline`.
  Teardown is asynchronous, so this polls.
  """
  def assert_no_residue(baseline, timeout_ms \\ 5_000) do
    eventually(
      fn ->
        left = residue(baseline, snapshot())
        assert left == [], "left behind: " <> inspect(left, limit: 20, printable_limit: 200)
        true
      end,
      timeout_ms
    )
  end

  @doc "Links, monitors and mailbox of the calling process."
  def caller do
    info = Process.info(self(), [:links, :monitors, :messages])
    %{links: info[:links], monitors: info[:monitors], messages: info[:messages]}
  end

  @doc "Asserts the caller gained no link, monitor or message since `before`."
  def assert_caller_clean(before) do
    now = caller()

    left =
      for key <- [:links, :monitors, :messages], extra = now[key] -- before[key], extra != [] do
        {key, extra}
      end

    assert left == [], "the caller was left with: " <> inspect(left, limit: 10)
  end

  defp residue(baseline, now) do
    Enum.reject(
      [
        os_processes: now.os_processes -- baseline.os_processes,
        fds: extra_fds(baseline.fds, now.fds),
        ports: now.ports -- baseline.ports,
        sockets: max(now.sockets - baseline.sockets, 0),
        processes: now.processes |> Kernel.--(baseline.processes) |> Enum.map(&describe/1),
        watchers: max(now.watchers - baseline.watchers, 0),
        socket_files: now.socket_files -- baseline.socket_files
      ],
      fn {_key, extra} -> extra in [[], 0] end
    )
  end

  # Linux names every descriptor. macOS has no procfs, and lsof costs tens of
  # milliseconds per call, so there the comparison is by count.
  defp fds do
    case File.ls("/proc/self/fd") do
      {:ok, names} ->
        for name <- names,
            {:ok, target} <- [File.read_link("/proc/self/fd/#{name}")],
            # The descriptor this listing itself holds open.
            not String.ends_with?(target, "/fd"),
            do: {name, target}

      {:error, _} ->
        "/dev/fd" |> File.ls!() |> length()
    end
  end

  defp extra_fds(baseline, now) when is_list(now), do: now -- baseline
  defp extra_fds(baseline, now), do: max(now - baseline, 0)

  # proc_lib processes all report :proc_lib.init_p/5; the real entry point
  # is in the process dictionary.
  defp describe(pid) do
    case Process.info(pid, [:initial_call, :dictionary]) do
      nil -> {pid, :exited}
      info -> {pid, info[:dictionary][:"$initial_call"] || info[:initial_call]}
    end
  end

  defp socket_files do
    with {dir, _uid} <- :persistent_term.get(@uds_base_dir_key, nil),
         {:ok, names} <- File.ls(dir) do
      names
    else
      _ -> []
    end
  end

  # Every OS process below this VM: shepherds, their children, and anything
  # not yet reaped. The port helper and the probe itself are not ours.
  defp os_descendants do
    rows = process_table()
    by_parent = Enum.group_by(rows, & &1.ppid)

    [String.to_integer(System.pid())]
    |> descend(by_parent, [])
    |> Enum.reject(&(&1.name =~ ~r/erl_child_setup|inet_gethost|(^|\/)ps$/))
    |> Enum.map(&{&1.pid, &1.name})
    |> Enum.sort()
  end

  defp descend([], _by_parent, acc), do: acc

  defp descend([pid | rest], by_parent, acc) do
    children = Map.get(by_parent, pid, [])
    descend(Enum.map(children, & &1.pid) ++ rest, by_parent, children ++ acc)
  end

  defp process_table do
    case File.ls("/proc") do
      {:ok, names} ->
        for name <- names, name =~ ~r/^\d+$/, row = proc_stat(name), row != nil, do: row

      {:error, _} ->
        {out, 0} = System.cmd("ps", ["-A", "-o", "pid=,ppid=,comm="])

        for line <- String.split(out, "\n", trim: true),
            [pid, ppid, name] <- [String.split(line, ~r/\s+/, parts: 3, trim: true)] do
          %{pid: String.to_integer(pid), ppid: String.to_integer(ppid), name: name}
        end
    end
  end

  # "pid (comm) state ppid ..."; comm may itself contain spaces and parens.
  defp proc_stat(name) do
    with {:ok, stat} <- File.read("/proc/#{name}/stat"),
         [pid, rest] <- String.split(stat, " (", parts: 2),
         [{close, _} | _] <- rest |> :binary.matches(")") |> Enum.reverse(),
         [_state, ppid | _] <-
           rest |> binary_part(close + 2, byte_size(rest) - close - 2) |> String.split(" ") do
      %{
        pid: String.to_integer(pid),
        ppid: String.to_integer(ppid),
        name: binary_part(rest, 0, close)
      }
    else
      _ -> nil
    end
  end
end

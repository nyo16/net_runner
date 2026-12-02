# Memory probe for NetRunner.
#
#     MIX_ENV=prod mix run bench/memory.exs
#     MIX_ENV=prod mix run bench/memory.exs small     # 1/16 of every payload
#
# Answers three questions: what a live process costs, whether memory stays
# flat while data flows (it must not scale with the payload), and whether
# anything grows across thousands of calls. The full run moves about 4 GiB
# and peaks near 800 MiB of VM memory (rows 5c and 6 hold their data on
# purpose).
#
# "peak" columns are the highest value a 2 ms sampler saw, minus the value
# after a full GC right before the workload. A spike shorter than the
# sampling interval can be missed; peak_rss is the more conservative figure
# for the short concurrent row.

defmodule Mem do
  def linux?, do: :os.type() == {:unix, :linux}
  def gc_all, do: Enum.each(Process.list(), &:erlang.garbage_collect/1)
  def mib(bytes), do: Float.round(bytes / 1_048_576, 2)
  def kib(bytes), do: Float.round(bytes / 1024, 1)

  def rss_kb(pid \\ System.pid()) do
    if linux?() do
      case File.read("/proc/#{pid}/statm") do
        {:ok, s} -> s |> String.split(" ") |> Enum.at(1) |> String.to_integer() |> Kernel.*(4)
        _ -> 0
      end
    else
      case System.cmd("ps", ["-o", "rss=", "-p", to_string(pid)]) do
        {out, 0} -> out |> String.trim() |> String.to_integer()
        _ -> 0
      end
    end
  end

  def pss_kb(pid) do
    with true <- linux?(),
         {:ok, s} <- File.read("/proc/#{pid}/smaps_rollup"),
         [_, kb] <- Regex.run(~r/^Pss:\s+(\d+) kB/m, s) do
      String.to_integer(kb)
    else
      _ -> nil
    end
  end

  def with_peak(fun) do
    gc_all()
    base = :erlang.memory()
    rss0 = rss_kb()
    me = self()

    sampler =
      spawn(fn ->
        Process.flag(:priority, :high)
        sample(%{total: 0, binary: 0, processes: 0, rss_kb: 0}, 0, me)
      end)

    t0 = System.monotonic_time(:microsecond)
    result = fun.()
    us = System.monotonic_time(:microsecond) - t0
    send(sampler, :stop)

    peak =
      receive do
        {:peak, p} -> p
      end

    stats = %{
      ms: Float.round(us / 1000, 1),
      peak_total: max(peak.total - base[:total], 0),
      peak_binary: max(peak.binary - base[:binary], 0),
      peak_processes: max(peak.processes - base[:processes], 0),
      peak_rss_kb: max(peak.rss_kb - rss0, 0)
    }

    {result, stats}
  end

  defp sample(acc, i, parent) do
    receive do
      :stop -> send(parent, {:peak, acc})
    after
      2 ->
        m = :erlang.memory([:total, :binary, :processes])
        every = if linux?(), do: 5, else: 75
        rss = if rem(i, every) == 0, do: rss_kb(), else: acc.rss_kb

        sample(
          %{
            total: max(acc.total, m[:total]),
            binary: max(acc.binary, m[:binary]),
            processes: max(acc.processes, m[:processes]),
            rss_kb: max(acc.rss_kb, rss)
          },
          i + 1,
          parent
        )
    end
  end

  def line(name, fields) do
    IO.puts(String.pad_trailing(name, 56) <> Enum.map_join(fields, "  ", fn {k, v} -> "#{k}=#{v}" end))
  end

  def peak_fields(s, payload_bytes) do
    [
      ms: s.ms,
      "MiB/s": if(payload_bytes > 0 and s.ms > 0, do: Float.round(payload_bytes / 1_048_576 / (s.ms / 1000), 0), else: "-"),
      peak_total_MiB: mib(s.peak_total),
      peak_binary_MiB: mib(s.peak_binary),
      peak_procs_MiB: mib(s.peak_processes),
      peak_rss_MiB: Float.round(s.peak_rss_kb / 1024, 1)
    ]
  end
end

small? = "small" in System.argv()
scale = if small?, do: 16, else: 1
count = fn stream -> Enum.reduce(stream, 0, &(byte_size(&1) + &2)) end
chunk = :binary.copy(<<0>>, 65_536)
Logger.configure(level: :critical)

IO.puts("net_runner #{Application.spec(:net_runner, :vsn)} on #{inspect(:os.type())} OTP #{System.otp_release()} schedulers=#{System.schedulers_online()} wordsize=#{:erlang.system_info(:wordsize)}")
{"", 0} = NetRunner.run(~w(true))
65_536 = count.(NetRunner.stream!(~w(cat), input: chunk))
Mem.gc_all()
IO.puts("idle VM: total=#{Mem.mib(:erlang.memory(:total))} MiB rss=#{Float.round(Mem.rss_kb() / 1024, 1)} MiB\n")

# --- 1. Footprint of a live, idle process --------------------------------
n = 200
Mem.gc_all()
m0 = :erlang.memory()
rss0 = Mem.rss_kb()
fds0 = length(File.ls!(if Mem.linux?(), do: "/proc/self/fd", else: "/dev/fd"))
p0 = :erlang.system_info(:process_count)
ports0 = length(Port.list())
pids = for _ <- 1..n, do: (fn -> {:ok, p} = NetRunner.Process.start("sleep", ["31337"], []); p end).()
Process.sleep(500)
Mem.gc_all()
m1 = :erlang.memory()
os_pids = Enum.map(pids, &NetRunner.Process.os_pid/1)

shepherds =
  for os <- Enum.take(os_pids, 20) do
    {ppid, 0} = System.cmd("ps", ["-o", "ppid=", "-p", to_string(os)])
    String.trim(ppid)
  end

shep_rss = shepherds |> Enum.map(&Mem.rss_kb/1) |> Enum.sum() |> div(length(shepherds))
shep_pss = shepherds |> Enum.map(&Mem.pss_kb/1) |> Enum.reject(&is_nil/1)
gs = pids |> Enum.take(20) |> Enum.map(&(Process.info(&1, :memory) |> elem(1))) |> Enum.sum() |> div(20)

Mem.line("1. live idle process (N=#{n})",
  beam_total_KiB_each: Mem.kib((m1[:total] - m0[:total]) / n),
  beam_procs_KiB_each: Mem.kib((m1[:processes] - m0[:processes]) / n),
  genserver_heap_KiB: Mem.kib(gs),
  beam_rss_KiB_each: Float.round((Mem.rss_kb() - rss0) / n, 1),
  fds_each: Float.round((length(File.ls!(if Mem.linux?(), do: "/proc/self/fd", else: "/dev/fd")) - fds0) / n, 2),
  beam_procs_each: Float.round((:erlang.system_info(:process_count) - p0) / n, 2),
  ports_each: Float.round((length(Port.list()) - ports0) / n, 2),
  shepherd_rss_KiB: shep_rss,
  shepherd_pss_KiB: if(shep_pss == [], do: "n/a", else: div(Enum.sum(shep_pss), length(shep_pss)))
)

{us, _} = :timer.tc(fn -> pids |> Enum.map(&Task.async(fn -> NetRunner.Process.stop(&1) end)) |> Task.await_many(60_000) end)
Process.sleep(300)
Mem.gc_all()
m2 = :erlang.memory()

Mem.line("   after stopping all #{n}",
  stop_ms: Float.round(us / 1000, 0),
  beam_total_KiB_left: Mem.kib(m2[:total] - m0[:total]),
  fds_left: length(File.ls!(if Mem.linux?(), do: "/proc/self/fd", else: "/dev/fd")) - fds0,
  beam_procs_left: :erlang.system_info(:process_count) - p0,
  ports_left: length(Port.list()) - ports0
)

# --- 2. Large one-way stream: memory must not scale with the payload -----
size = div(1_073_741_824, scale)
{got, s} = Mem.with_peak(fn -> count.(NetRunner.stream!(["head", "-c", to_string(size), "/dev/zero"])) end)
^size = got
Mem.line("2. stream #{div(size, 1_048_576)} MiB from the child", Mem.peak_fields(s, size))

# --- 3. Pass-through with a lazy input ----------------------------------
chunks = div(8_192, scale)
size3 = chunks * 65_536
{got, s} = Mem.with_peak(fn -> count.(NetRunner.stream!(~w(cat), input: Stream.repeatedly(fn -> chunk end) |> Stream.take(chunks))) end)
^size3 = got
Mem.line("3. cat #{div(size3, 1_048_576)} MiB, lazy 64 KiB input", Mem.peak_fields(s, size3))

lines = div(2_000_000, scale)
line = String.duplicate("x", 79) <> "\n"
size3b = lines * 80
{got, s} = Mem.with_peak(fn -> count.(NetRunner.stream!(~w(cat), input: Stream.repeatedly(fn -> line end) |> Stream.take(lines), input_buffer: 65_536)) end)
^size3b = got
Mem.line("   cat #{div(size3b, 1_048_576)} MiB, 80-byte lines, input_buffer 64 KiB", Mem.peak_fields(s, size3b))

{got, s} = Mem.with_peak(fn -> count.(NetRunner.stream!(~w(cat), input: Stream.repeatedly(fn -> line end) |> Stream.take(div(lines, 10)))) end)
Mem.line("   cat #{div(got, 1_048_576)} MiB, 80-byte lines, unbuffered", Mem.peak_fields(s, got))

# --- 4. Slow consumer: the child must block, the VM must not buffer ------
{_, s} =
  Mem.with_peak(fn ->
    NetRunner.stream!(["yes"]) |> Stream.take(div(400, scale) + 20) |> Enum.each(fn _ -> Process.sleep(5) end)
  end)

Mem.line("4. slow consumer (yes, 5 ms per chunk)", Mem.peak_fields(s, 0))

# --- 5. Slow child: a fast writer must be held back ---------------------
size5 = div(268_435_456, scale)
chunks5 = div(size5, 65_536)

{_, s} =
  Mem.with_peak(fn ->
    NetRunner.stream!(["sh", "-c", "sleep 1; cat >/dev/null"], input: Stream.repeatedly(fn -> chunk end) |> Stream.take(chunks5)) |> Stream.run()
  end)

Mem.line("5. slow child, #{div(size5, 1_048_576)} MiB lazy input", Mem.peak_fields(s, size5))

big = :binary.copy(<<0>>, size5)

{_, s} =
  Mem.with_peak(fn ->
    NetRunner.stream!(["sh", "-c", "sleep 1; cat >/dev/null"], input: big) |> Stream.run()
  end)

Mem.line("   slow child, #{div(size5, 1_048_576)} MiB single binary (pre-allocated)", Mem.peak_fields(s, size5))

list_input = List.duplicate(chunk, chunks5)

{_, s} =
  Mem.with_peak(fn ->
    NetRunner.stream!(["sh", "-c", "sleep 1; cat >/dev/null"], input: list_input) |> Stream.run()
  end)

Mem.line("   slow child, #{div(size5, 1_048_576)} MiB eager list of one shared 64 KiB chunk", Mem.peak_fields(s, size5))

# --- 6. run/2 collecting a large output ---------------------------------
size6 = div(134_217_728, scale)
{{out, 0}, s} = Mem.with_peak(fn -> NetRunner.run(["head", "-c", to_string(size6), "/dev/zero"]) end)
^size6 = byte_size(out)
Mem.line("6. run/2 collects #{div(size6, 1_048_576)} MiB", Mem.peak_fields(s, size6) ++ [peak_over_output: Float.round(s.peak_total / size6, 2)])
out = nil
_ = out

{{out, 0}, s} = Mem.with_peak(fn -> NetRunner.run(~w(cat), input: big) end)
^size5 = byte_size(out)
Mem.line("   run/2 cat round trip of #{div(size5, 1_048_576)} MiB (input pre-allocated)", Mem.peak_fields(s, size5) ++ [peak_over_output: Float.round(s.peak_total / size5, 2)])
out = nil
_ = out

{r, s} = Mem.with_peak(fn -> NetRunner.run(["yes"], max_output_size: 1_048_576) end)
{:error, {:max_output_exceeded, partial}} = r
Mem.line("   run/2 yes with max_output_size 1 MiB", Mem.peak_fields(s, 0) ++ [partial_bytes: byte_size(partial)])

# --- 7. stderr flood ------------------------------------------------------
size7 = div(268_435_456, scale)

for mode <- [:consume, :disabled] do
  {{"done\n", 0}, s} = Mem.with_peak(fn -> NetRunner.run(["sh", "-c", "head -c #{size7} /dev/zero >&2; echo done"], stderr: mode) end)
  Mem.line("7. #{div(size7, 1_048_576)} MiB to stderr, stderr: #{inspect(mode)}", Mem.peak_fields(s, size7))
end

{{"done\n", 0, tail}, s} = Mem.with_peak(fn -> NetRunner.run(["sh", "-c", "head -c #{size7} /dev/zero >&2; echo done"], stderr: :capture) end)
Mem.line("   #{div(size7, 1_048_576)} MiB to stderr, stderr: :capture", Mem.peak_fields(s, size7) ++ [captured_bytes: byte_size(tail)])

# --- 8. Long-lived Process: does the GenServer retain binaries? ----------
{:ok, p} = NetRunner.Process.start("cat", [], [])
rounds = div(4_000, scale)

read_exact = fn read_exact, pid, left ->
  if left > 0 do
    {:ok, bin} = NetRunner.Process.read(pid, left)
    read_exact.(read_exact, pid, left - byte_size(bin))
  end
end

Mem.gc_all()
b0 = :erlang.memory(:binary)
t0 = :erlang.memory(:total)

for _ <- 1..rounds do
  :ok = NetRunner.Process.write(p, chunk)
  read_exact.(read_exact, p, 65_536)
end

# No forced GC here on purpose: this is what a real long-lived caller sees.
info = Process.info(p, [:memory, :total_heap_size, :binary, :message_queue_len, :garbage_collection])
held = info[:binary] |> Enum.map(fn {_id, size, _refs} -> size end) |> Enum.sum()
self_held = Process.info(self(), :binary) |> elem(1) |> Enum.map(fn {_id, size, _refs} -> size end) |> Enum.sum()

Mem.line("8. one cat process, #{rounds} x 64 KiB round trips (#{div(rounds * 65_536, 1_048_576)} MiB)",
  genserver_memory_KiB: Mem.kib(info[:memory]),
  genserver_refc_binaries_KiB: Mem.kib(held),
  caller_refc_binaries_KiB: Mem.kib(self_held),
  vm_binary_growth_KiB: Mem.kib(:erlang.memory(:binary) - b0),
  vm_total_growth_KiB: Mem.kib(:erlang.memory(:total) - t0),
  minor_gcs: info[:garbage_collection][:minor_gcs]
)

stats = NetRunner.Process.stats(p)
Mem.line("   stats", bytes_in: stats.bytes_in, bytes_out: stats.bytes_out, reads: stats.read_count, writes: stats.write_count)
NetRunner.Process.stop(p)

# --- 9. Many concurrent streams ------------------------------------------
conc = 200
per = div(4_194_304, scale)
in9 = :binary.copy(<<0>>, per)

{_, s} =
  Mem.with_peak(fn ->
    1..conc
    |> Task.async_stream(fn _ -> count.(NetRunner.stream!(~w(cat), input: in9)) end, max_concurrency: conc, timeout: 120_000)
    |> Enum.each(fn {:ok, ^per} -> :ok end)
  end)

Mem.line("9. #{conc} concurrent cat streams x #{div(per, 1024)} KiB", Mem.peak_fields(s, conc * per) ++ [peak_KiB_per_stream: Mem.kib(s.peak_total / conc)])

# --- 10. Soak: growth per call --------------------------------------------
soak = fn name, per_block, fun ->
  points =
    for b <- 0..5 do
      if b > 0, do: for(_ <- 1..per_block, do: fun.())
      Process.sleep(200)
      Mem.gc_all()
      {b * per_block, :erlang.memory(:total), Mem.rss_kb()}
    end

  [_, {n1, t1, r1} | _] = points
  {n2, t2, r2} = List.last(points)

  Mem.line("10. soak #{name} (#{n2} calls)",
    bytes_per_call_after_warmup: Float.round((t2 - t1) / (n2 - n1), 1),
    total_KiB: Enum.map_join(points, ",", fn {_, t, _} -> div(t, 1024) end),
    rss_drift_KiB: r2 - r1
  )
end

soak.("run(true)", div(1_000, scale), fn -> {"", 0} = NetRunner.run(~w(true)) end)
soak.("stream cat 64 KiB", div(600, scale), fn -> 65_536 = count.(NetRunner.stream!(~w(cat), input: chunk)) end)
soak.("stream yes |> take(2)", div(600, scale), fn -> NetRunner.stream!(["yes"]) |> Enum.take(2) end)
soak.("run timeout kill", div(60, scale) + 5, fn -> {:error, :timeout} = NetRunner.run(["sleep", "31337"], timeout: 20) end)

Mem.gc_all()
IO.puts("\nfinal VM: total=#{Mem.mib(:erlang.memory(:total))} MiB rss=#{Float.round(Mem.rss_kb() / 1024, 1)} MiB atoms=#{:erlang.system_info(:atom_count)}")

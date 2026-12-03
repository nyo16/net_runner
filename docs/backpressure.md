# Backpressure Deep-Dive

## The Problem

Erlang's built-in Port mechanism copies all data from the child's stdout into the BEAM's mailbox immediately. If a child produces data faster than Elixir code consumes it, the mailbox grows unbounded → OOM.

## NetRunner's Solution

NetRunner uses NIF-based I/O with `enif_select` to implement demand-driven backpressure. Data stays in the OS pipe buffer until explicitly read.

```mermaid
sequenceDiagram
    participant E as Elixir Consumer
    participant GS as GenServer
    participant NIF as NIF (normal scheduler)
    participant Pipe as OS Pipe Buffer
    participant Child as Child Process

    E->>GS: Process.read_batch(p)
    GS->>NIF: nif_read(fd, 65536)
    alt Data available
        NIF->>Pipe: read(fd, buf, 65536)
        Pipe-->>NIF: bytes
        NIF-->>GS: {:ok, binary}
        GS-->>E: {:ok, [binary, ...]}
    else Pipe empty (EAGAIN)
        NIF->>NIF: enif_select(fd, READ)
        NIF-->>GS: {:error, :eagain}
        GS->>GS: Park caller in operations queue
        Note over Pipe,Child: Child writes, pipe fills
        Pipe-->>GS: {:select, fd, ref, :ready_input}
        GS->>NIF: nif_read(fd, 65536) [retry]
        NIF-->>GS: {:ok, binary}
        GS-->>E: {:ok, [binary, ...]}
    end
```

## How It Works

### Read Path

1. `NetRunner.Stream` (and `NetRunner.run/2`) call `NetRunner.Process.read_batch/3`, i.e. `GenServer.call(pid, {:read_batch, :stdout, max_bytes, max_chunks}, :infinity)`; `read/2` is the single-chunk variant with the same path
2. GenServer tries `Pipe.read(pipe, max_bytes)` → calls `Nif.nif_read(resource, max_bytes)`, repeating up to `max_chunks` times until the first `EAGAIN` once a chunk is in hand
3. NIF runs on a normal scheduler (see ADR-6); `max_bytes` defaults to
   `65_536`, exactly one pipe buffer and exactly the NIF's stack-buffer size
   (see ADR-9):
   - Calls `read(fd, buf, max_bytes)`
   - If data available: returns `{:ok, binary}` immediately
   - If `EAGAIN`: calls `enif_select(fd, ERL_NIF_SELECT_READ)`, returns `{:error, :eagain}`
4. On `EAGAIN`, GenServer parks the caller in the operations queue
5. When data arrives, BEAM's event loop detects fd readiness via epoll/kqueue
6. BEAM sends `{:select, resource, ref, :ready_input}` to GenServer
7. GenServer retries the parked read operations of the woken pipe only
   (stdout readiness retries stdout reads; stderr readiness retries stderr
   reads and the stderr consumer)

### Write Path

1. `NetRunner.Process.write/2` calls `GenServer.call(pid, {:write, data}, :infinity)`
2. GenServer runs `write_some/3`, the one write engine shared by a fresh
   write and the parked-writer pass:
   - `Pipe.write(pipe, data)` → `Nif.nif_write(resource, data)`
   - If fully written: returns `:ok`
   - If partial write: retries immediately with remaining data
   - If `EAGAIN`: parks caller, waits for `{:select, ..., :ready_output}`
   - After `@write_budget` (16) `write(2)` calls in one pass: parks the caller
     with the remaining bytes and self-sends `:continue_writes`
3. Partial writes are retried immediately because the kernel may have room for more
4. On `:ready_output`, parked writers are retried in order sharing one
   `@write_budget`. An `EAGAIN` ends that pass: the pipe is full, so every
   other parked writer would only `EAGAIN` too; the select the `EAGAIN`
   registered wakes the next pass. A writer's remaining bytes are carried
   forward, never restarted from offset 0
5. The budget yield keeps a fast-draining child from letting one large payload
   occupy the GenServer for its whole duration — queued calls (`kill/2`,
   `read/2`, another caller's `write/2`) run between passes. Progress never
   depends on a readiness event that was never registered: the resume comes
   from the mailbox, not from `enif_select`.

### Why Partial Write Retry Matters

Without immediate retry, a partial write would park the caller, but `enif_select` might not fire again because the pipe buffer isn't actually full — the NIF just happened to write less than requested. `write_some/3` keeps writing until one of its three exits:
- Complete the write (all bytes sent)
- Get `EAGAIN` (pipe buffer truly full → `enif_select` registered → will get notified)
- Exhaust the 16-call `@write_budget` (caller parked → resumed via a
  self-sent `:continue_writes` message)

A consequence of the third exit: a payload is **not atomic** against
concurrent writers. A budget yield (or a full-pipe park) lets another
caller's write splice between this payload's chunks — documented on
`NetRunner.Process.write/2`; serialise externally (as `Daemon` does via its
forwarder) when payload atomicity matters. See `write_some/3` in
`lib/net_runner/process.ex`.

## Pipe Buffer Sizes

The OS pipe buffer acts as the natural flow control mechanism:

| Platform | Pipe Buffer | Effect |
|----------|-------------|--------|
| Linux | stdout 1 MiB, stdin and stderr 256 KiB — the shepherd grows each pipe from the 64 KiB default via `fcntl(F_SETPIPE_SZ, …)` (best effort; capped by `/proc/sys/fs/pipe-max-size` and refused once the user's pipe budget is spent, in which case the kernel's cap stands) | Child blocks on `write()` when buffer full |
| macOS | 64 KB (no equivalent knob) | Same blocking behavior |

The Linux growth is a throughput optimisation: every buffer-sized chunk costs
the BEAM a read → `EAGAIN` → `enif_select` → message round trip, so a 16x
bigger stdout buffer cuts round trips per MiB by ~16x. Reads still happen
64 KiB at a time (`@default_read_size`, sized to the NIF's stack fast path) —
a saturated 1 MiB stdout pipe simply drains over ~16 consecutive reads.

The growth is charged against the per-user pipe-buffer budget,
`/proc/sys/fs/pipe-user-pages-soft` (default 16384 pages = 64 MiB), for as long
as the pipes live. Once a user is at that limit, pipe(7): *"individual pipes
created by a user will be limited to two pages"* (8 KiB) and growth is
refused — for **every** new pipe that user creates, not only NetRunner's. A
pipe-mode spawn charges 256 + 64 + 64 = 384 pages, so roughly 42 concurrent
commands fit; growing all three pipes to 1 MiB (768 pages, before 1.5.0) ran
out at ~21, which is what made `io_pipelining_test.exs` read 8 KiB chunks under
a busy test suite. Sizes were chosen by A/B benchmark on Linux; see
`bench/LINUX_VERIFICATION.md` ("Pipe sizes and the per-user budget").

When the Elixir consumer stops reading:
1. OS pipe buffer fills up
2. Child's `write()` call blocks (kernel-level backpressure)
3. Child naturally slows down or stops producing
4. No memory growth on the BEAM side

### Opting out per spawn: `pipe_size:`

`pipe_size: :default` keeps the kernel's 64 KiB pipes and charges nothing
beyond them; `:grown` (the default for `run/2`, `stream/2` and
`NetRunner.Process`) is the growth described above. `NetRunner.Daemon`
defaults to `:default`: a Daemon holds its pipes for its whole lifetime, and a
few dozen grown daemons would keep the whole uid on 8 KiB pipes. The option
has no effect off Linux.

The cost is throughput. Linux Docker (`elixir:1.18`, OrbStack kernel 7.2,
`MIX_ENV=prod`), medians of 5 samples, 3 runs, 2026-11-15:

| Row | `:grown` (MB/s) | `:default` (MB/s) |
|---|---|---|
| 64 MiB `dd` via `stream!/2` | 4249–5087 | 1555–1629 |
| 16 MiB through `cat` via `run/2` | 1670–2296 | 992–1047 |
| 16 MiB stderr drain | 2429–2701 | 1313–1381 |

Reproduce the table on Linux with `MIX_ENV=prod mix run bench/linux_ab.exs`
(the same rows, `:grown` vs `:default`, medians of 5).

A Daemon that streams bulk data should pass `process_opts: [pipe_size: :grown]`.

## Comparison with Alternatives

| Approach | Backpressure | Memory Safety |
|----------|-------------|---------------|
| `System.cmd` / Ports | None — mailbox flooding | OOM on fast producers |
| `Exile` | Yes — NIF + enif_select | Safe |
| `MuonTrap` | Yes — acknowledgement window on its Port (`:stdio_window`) | Bounded by the window |
| `erlexec` | Limited — single port bottleneck | Bottleneck limits throughput |
| **NetRunner** | Yes — NIF + enif_select | Safe |

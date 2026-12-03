# NetRunner

[![Hex.pm](https://img.shields.io/hexpm/v/net_runner.svg)](https://hex.pm/packages/net_runner)
[![Docs](https://img.shields.io/badge/docs-hexdocs-blue.svg)](https://hexdocs.pm/net_runner)

Safe OS process execution for Elixir. Zero zombie processes, NIF-based backpressure, PTY support, and cgroup isolation.

NetRunner combines NIF-based async I/O (`enif_select`) with a persistent **shepherd binary** that watches over child processes. Four cleanup mechanisms guarantee zero zombies under every failure mode — BEAM crash, shepherd crash, GenServer crash, or resource leak.

## Installation

```elixir
def deps do
  [
    {:net_runner, "~> 1.7"}
  ]
end
```

Requires a C compiler (`gcc` or `clang`) and `make`.

## Quick Start

```elixir
# Run a command, collect output
{output, 0} = NetRunner.run(~w(echo hello))
# => {"hello\n", 0}

# Pipe data through stdin
{output, 0} = NetRunner.run(~w(cat), input: "from elixir")
# => {"from elixir", 0}

# Nonzero exit status
{"", 1} = NetRunner.run(~w(false))

# Multi-word commands with arguments
{output, 0} = NetRunner.run(["sh", "-c", "echo $HOME"])
```

## Streaming

Lazy, demand-driven streams with backpressure — data stays in the OS pipe buffer until you consume it, so you can stream gigabytes without OOM:

```elixir
# Stream stdout chunks with backpressure
NetRunner.stream!(~w(cat /usr/share/dict/words))
|> Stream.filter(&String.starts_with?(&1, "elixir"))
|> Enum.to_list()

# Pipe input through a command
NetRunner.stream!(~w(tr a-z A-Z), input: "hello world")
|> Enum.join()
# => "HELLO WORLD"

# Sort lines
NetRunner.stream!(~w(sort), input: "cherry\napple\nbanana\n")
|> Enum.join()
# => "apple\nbanana\ncherry\n"

# Process large files without loading into memory
NetRunner.stream!(~w(grep ERROR), input: File.stream!("huge.csv", 65_536))
|> Stream.each(&IO.write/1)
|> Stream.run()

# Non-raising variant
{:ok, stream} = NetRunner.stream(~w(sort), input: "c\nb\na\n")
Enum.to_list(stream)
# => ["a\nb\nc\n"]
```

## Timeouts and Limits

```elixir
# Kill process after 500ms
{:error, :timeout} = NetRunner.run(~w(sleep 100), timeout: 500)

# Cap output size — kills process if exceeded
{:error, {:max_output_exceeded, _partial}} =
  NetRunner.run(["sh", "-c", "yes"], max_output_size: 1000)

# Custom kill escalation: SIGTERM → wait 2s → SIGKILL
NetRunner.run(~w(my_server), kill_timeout: 2000, timeout: 10_000)
```

`run/2` starts its timeout after preparing the input, spawning the process,
and setting up the I/O tasks. Cleanup can take additional time (`:kill_timeout`
controls the SIGTERM grace). `nil` and `:infinity` both disable the timeout.
Invalid timeout and output limits raise `ArgumentError` before the child starts.

## Input Validation and Error Returns

`run/2` and `stream/2` return tagged errors for bad input instead of
crashing. NUL bytes inside `cmd` or `args` are rejected early (they
are undefined in `argv` on the C side).

```elixir
# Empty executable
{:error, {:invalid_cmd, _}} = NetRunner.run([""])

# NUL byte in an argument
{:error, {:invalid_args, _}} = NetRunner.run(["echo", "he\0llo"])

# Same behaviour for streaming
{:error, {:invalid_args, _}} = NetRunner.stream(["echo", "he\0llo"])

# Unknown signal atoms come back as tagged errors, not raises
{:error, :unknown_signal} = NetRunner.Signal.resolve(:sigwhatever)
{:error, :unknown_signal} = NetRunner.Signal.resolve(99)
```

## Working with Binary Output

stdout is delivered as a BEAM binary, not a String. It is safe to pass
bytes containing NUL, high-bit, or anything else through the pipeline.

```elixir
# NUL bytes round-trip unchanged
{out, 0} = NetRunner.run(["sh", "-c", ~S|printf 'a\0b\0c'|])
byte_size(out)          # => 5
out == "a\0b\0c"        # => true

# UTF-8 boundaries straddle chunks fine — just concatenate and then
# decode.
"héllo\n" =
  NetRunner.stream!(~w(echo héllo))
  |> Enum.join()
```

## Process API

For fine-grained control over the OS process lifecycle:

```elixir
alias NetRunner.Process, as: Proc

# Start a process
{:ok, pid} = Proc.start("cat", [])

# Write to stdin
:ok = Proc.write(pid, "hello world")
:ok = Proc.close_stdin(pid)

# Read from stdout (blocks until data available)
{:ok, "hello world"} = Proc.read(pid)
:eof = Proc.read(pid)

# Wait for exit
{:ok, 0} = Proc.await_exit(pid)
```

### Incremental reads and writes

```elixir
{:ok, pid} = Proc.start("cat", [])

# Write in chunks — useful for feeding large data
:ok = Proc.write(pid, "chunk 1 ")
:ok = Proc.write(pid, "chunk 2 ")
:ok = Proc.write(pid, "chunk 3")
:ok = Proc.close_stdin(pid)

# Read comes back in whatever chunks the OS delivers
{:ok, data} = Proc.read(pid)
# data => "chunk 1 chunk 2 chunk 3" (may come in multiple reads)
```

### Signals and process groups

```elixir
{:ok, pid} = Proc.start("sleep", ["100"])
:ok = Proc.kill(pid, :sigterm)
{:ok, 143} = Proc.await_exit(pid)  # 128 + SIGTERM(15)

# Signals kill the entire process group (catches grandchildren)
{:ok, pid} = Proc.start("sh", ["-c", "sleep 100 & sleep 100 & wait"])
:ok = Proc.kill(pid, :sigkill)
# All three processes (sh + both sleeps) are killed
```

The child always leads its own process group, and that group does not outlive
it: when the child exits — on its own or through the SIGTERM→SIGKILL ladder —
the shepherd SIGKILLs whatever is left in the group before reporting the exit.
So `sh -c "worker & exit 0"` takes `worker` down with it. A background job
that must outlive the command has to leave the group itself (`setsid worker &`).

A command that cannot be executed exits `127` when it was not found and `126`
when it was found but could not run (e.g. no execute permission); stderr names
the failure, e.g. `execvp: my_tool: No such file or directory (errno 2)`.

Supported signals: `:sigterm`, `:sigkill`, `:sigint`, `:sighup`, `:sigusr1`, `:sigusr2`, `:sigstop`, `:sigcont`, `:sigquit`, `:sigpipe`.

### Checking process state

```elixir
{:ok, pid} = Proc.start("sleep", ["10"])

Proc.alive?(pid)   # => true
Proc.os_pid(pid)   # => 12345 (the actual OS PID)

Proc.kill(pid, :sigkill)
Proc.await_exit(pid)

Proc.alive?(pid)   # => false
```

### Stats

Every process tracks I/O statistics automatically:

```elixir
{:ok, pid} = Proc.start("cat", [])
Proc.write(pid, "hello")
Proc.close_stdin(pid)
Proc.read(pid)
Proc.await_exit(pid)

stats = Proc.stats(pid)
stats.bytes_in     # => 5       (bytes written to stdin)
stats.bytes_out    # => 5       (bytes read from stdout)
stats.bytes_err    # => 0       (bytes read from stderr, :consume mode)
stats.read_count   # => 1       (number of read calls)
stats.write_count  # => 1       (number of write calls)
stats.duration_ms  # => 3       (wall-clock time)
stats.exit_status  # => 0       (exit code)
```

### Tying an OS process to an owner

If the calling process crashes, the OS process it launched should go
with it. Pass `:owner` to have the Process GenServer monitor a pid;
on `:DOWN` it SIGKILLs the child and stops cleanly. `NetRunner.stream/2`
does this automatically with `self()`.

```elixir
# Spawn a long-lived command tied to the caller
parent = self()

spawn(fn ->
  {:ok, pid} = Proc.start("sleep", ["30"], owner: self())
  send(parent, {:os_pid, Proc.os_pid(pid)})
  exit(:boom)   # caller dies → Process SIGKILLs sleep, stops itself
end)
```

### Per-call kill timeout

Tune the SIGTERM→SIGKILL escalation window per-process. Useful when a
command has its own graceful shutdown hook you want to honour, or when
you need a fast hard-kill.

```elixir
# Give my_server 10s to drain on SIGTERM before SIGKILL
{:ok, pid} = Proc.start("my_server", [], kill_timeout: 10_000)

# Or make it effectively immediate for tests
{:ok, pid} = Proc.start("sleep", ["100"], kill_timeout: 100)
```

## PTY Mode

Run commands with a pseudo-terminal for programs that require a TTY. PTY mode is designed for **interactive and long-running programs** — shells, REPLs, curses apps.

```elixir
# Programs see a real terminal
{:ok, pid} = Proc.start("python3", ["-c", "import sys; print(sys.stdout.isatty())"], pty: true)
{:ok, data} = Proc.read(pid)
# data =~ "True"

# Interactive REPL
{:ok, pid} = Proc.start("python3", ["-i"], pty: true)
Proc.write(pid, "print(1 + 2)\n")
{:ok, data} = Proc.read(pid)

# Resize the terminal window
Proc.set_window_size(pid, 40, 120)

# Clean up when done (PTY doesn't support independent stdin close)
Proc.kill(pid, :sigkill)
Proc.await_exit(pid)
```

### PTY caveats

PTY mode differs from pipe mode in important ways:

- **No independent stdin close** — the PTY is a single bidirectional FD. Use `kill/2` to terminate.
- **Echo** — the terminal echoes input back by default, so reads include what you wrote.
- **Fast-exiting commands** — if a command exits before you call `read/1` (e.g., in iex), the PTY buffer may be lost. PTY mode is meant for long-running programs. For simple commands, use pipe mode (the default).
- **Line buffering** — the terminal line discipline buffers input until `\n` by default.

```elixir
# DON'T: Use PTY for simple commands in iex (data may be lost)
{:ok, pid} = Proc.start("echo", ["hi"], pty: true)
# ... time passes while you type ...
Proc.read(pid)  # => :eof (too late, PTY torn down)

# DO: Use pipe mode (default) for simple commands
{:ok, pid} = Proc.start("echo", ["hi"])
{:ok, "hi\n"} = Proc.read(pid)

# DO: Use PTY for interactive programs that need a terminal
{:ok, pid} = Proc.start("bash", [], pty: true)
Proc.write(pid, "echo hello\n")
{:ok, data} = Proc.read(pid)  # works — bash stays alive
```

## Daemon Mode

Run long-lived processes under a supervision tree. Automatically drains stdout/stderr to prevent pipe blocking:

```elixir
# In your supervisor
children = [
  {NetRunner.Daemon,
   cmd: "redis-server",
   args: ["--port", "6380"],
   on_output: :log,
   name: MyApp.Redis}
]

Supervisor.start_link(children, strategy: :one_for_one)

# Interact with the daemon
NetRunner.Daemon.os_pid(MyApp.Redis)   # => 12345
NetRunner.Daemon.alive?(MyApp.Redis)   # => true
NetRunner.Daemon.write(MyApp.Redis, "PING\r\n")
```

Output handling options:
- `:discard` (default) — silently consume output to prevent pipe blocking
- `:log` — log each chunk via `Logger.info`
- `fun/1` — custom callback for each chunk

```elixir
# Custom output handler
{:ok, daemon} = NetRunner.Daemon.start_link(
  cmd: "tail",
  args: ["-f", "/var/log/system.log"],
  on_output: fn chunk -> MyApp.LogIngester.ingest(chunk) end
)
```

Graceful shutdown: on `terminate/2`, sends SIGTERM, waits 5 seconds, then SIGKILL.

## Working Directory

`cwd:` sets the child working directory:

```elixir
{output, 0} = NetRunner.run(~w(git status), cwd: "/srv/checkouts/job_123")
```

Relative paths and executable names use this directory. A relative `cwd:`
value uses the BEAM working directory as its base.

If the shepherd cannot enter the directory, NetRunner returns an error before
the command runs:

```elixir
NetRunner.run(~w(git status), cwd: "/srv/gone")
#=> {:error, {:shepherd_error, "chdir failed: No such file or directory"}}
```

`cwd:` does not change the `PWD` environment variable. Set `PWD` through `env:`
if the child requires it:

```elixir
NetRunner.run(~w(git status), cwd: dir, env: [{"PWD", dir}])
```

`cwd:` must come from trusted input. Combined with a relative command
(`./tool`) or relative `PATH` entries (`.` or empty), a caller-controlled
`cwd:` runs whatever files that directory contains.

The directory name is passed on the shepherd command line, so any local user
can see it (`ps`, `/proc/<pid>/cmdline`), just like the child's own arguments.
Keep secrets out of directory names.

## Environment

`env:` adds, overrides, or removes variables in the inherited environment. It
accepts a map or the same list format as `System.cmd/3`:

```elixir
NetRunner.run(~w(codex), env: [{"CODEX_HOME", "/srv/agents/7"}, {"SSH_AUTH_SOCK", nil}])
```

A `nil` or empty value removes a variable. The BEAM cannot set an empty value
through a port.

Names must be non-empty UTF-8 binaries without `=` or NUL. Values must be UTF-8
binaries without NUL, or `nil`. Invalid entries raise `ArgumentError`.

The port option keeps environment values out of the shepherd command line. The
values remain visible to processes that can inspect the shepherd or child
environment. The child uses its `PATH` to resolve the executable:

```elixir
{"found\n", 0} = NetRunner.run(["only_on_this_path"], env: [{"PATH", "/srv/tools"}])
```

`env:` must come from trusted input. An absolute command path does not make an
untrusted `env:` safe: variables such as `LD_PRELOAD`, `DYLD_INSERT_LIBRARIES`
or `BASH_ENV` still run code in the shepherd or the child, and a `PATH` built
from untrusted input changes which binary runs.

The operating system limits the environment size. NetRunner returns
`{:error, {:shepherd_spawn_failed, reason}}` if the environment exceeds that
limit.

### Replacing the inherited environment

Wrap the input in `{:replace, environment}` to define the complete child
environment:

```elixir
NetRunner.run(["/usr/bin/env"], env: {:replace, %{"PATH" => "/srv/tools", "HOME" => "/srv/agents/7"}})
```

The shepherd removes every unselected variable before it forks, and NetRunner
also unsets the unselected variables it can see in the port environment, so
ambient values such as `RELEASE_COOKIE` normally never reach the shepherd
either. The selected names (not values) appear in the shepherd command line.
The BEAM environment does not change. `env: {:replace, %{}}` gives the child
an empty environment.

Replacement mode uses the same validation as overlay mode. The child uses only
the selected `PATH` to resolve its executable. An unknown mode raises
`ArgumentError`.

## cgroup Support (Linux)

Run a command, and everything it starts, in its own cgroup v2 leaf, so the whole process tree is killed and removed together. NetRunner does not set resource limits: it enables no controller and writes no `memory.max`, `cpu.max` or `pids.max`.

```elixir
{:ok, pid} = Proc.start("my_worker", [],
  cgroup_path: "net_runner/job_123"
)
```

With `:cgroup_path`, a separate native guardian creates the leaf and keeps its directory and `cgroup.kill` descriptors open. The shepherd moves the child into the leaf **before exec**. On exit, or if the shepherd dies during setup or execution, the guardian kills the owned subtree and removes its directories. It never reopens a successor’s leaf to signal its processes. Shared parent directories remain. Under normal kernel operation the exit reply follows cleanup, so the same path is immediately reusable.

Setup fails closed with `{:error, {:shepherd_error, msg}}` if the leaf already exists, a parent is owned or populated, creation or migration fails, or the required cgroup v2 operations are unavailable. This is lifecycle management, not isolation from a hostile administrator or another program with write access to the delegated hierarchy. See [cgroup ownership and limits](docs/architecture.md#cgroup-support-linux-only).

`cgroup_path` values must not nest: `net_runner/a/b` while a spawn is live in `net_runner/a` is refused, because `a`'s teardown `cgroup.kill` is recursive and would kill the nested child.

Linux only: off Linux, `:cgroup_path` raises `ArgumentError` rather than running the child unconfined.

Requirements: cgroup v2, with `/sys/fs/cgroup` writable by the BEAM's user (root, or a delegated root), plus write access to the `cgroup.procs` of the nearest common ancestor of the BEAM's cgroup and the target (usually the root) so the child can be migrated. If an administrator pre-creates and delegates `/sys/fs/cgroup/net_runner` instead, only that subtree needs to be writable.

Paths must sit under `net_runner/`. An unprefixed path (accepted by 1.3.x, rejected by 1.4.0) is placed under the prefix since 1.4.1 — `"job"` becomes `"net_runner/job"` — with a once-per-VM deprecation warning; it will raise in 2.0.

## Command DSL

Bundle an executable, default args, and default options into a reusable
`%NetRunner.Command{}`. Both `run/2` and `stream/2` accept it, and
call-site options override the defaults.

```elixir
alias NetRunner.Command

# Inline construction
cmd = Command.new("curl", ["-sS"], timeout: 30_000)
{body, 0} = NetRunner.run(cmd, args: ["https://example.com"])

# Extend at call time (args append; opts merge with runtime winning)
listing = Command.new("ls", ["-la"])
{out, 0} = NetRunner.run(listing, args: ["/tmp"])

# `defcommand` in your own module captures a reusable template:
defmodule MyCmds do
  use NetRunner.Command

  defcommand :curl, "curl", ["-sS", "--max-time", "30"]
  defcommand :echo, "echo"
end

{out, 0} = NetRunner.run(MyCmds.echo(["hi"]))
{:ok, stream} = NetRunner.stream(MyCmds.curl(["https://example.com"]))
```

## Error Handling Cheatsheet

```elixir
case NetRunner.run(["my_tool", arg], timeout: 5_000) do
  {output, 0} ->
    {:ok, output}

  {_partial, status} when status != 0 ->
    {:error, {:nonzero_exit, status}}

  {:error, :timeout} ->
    {:error, :took_too_long}

  {:error, {:max_output_exceeded, partial}} ->
    {:error, {:too_much_output, byte_size(partial)}}

  {:error, {:invalid_cmd, msg}} ->
    {:error, {:bad_cmd, msg}}

  {:error, {:invalid_args, msg}} ->
    {:error, {:bad_args, msg}}
end
```

## Parallel Execution

Every NetRunner process is fully independent — no shared state, no singleton bottleneck:

```elixir
# Process files in parallel
files
|> Task.async_stream(fn file ->
  {out, 0} = NetRunner.run(["ffprobe", "-hide_banner", file])
  {file, out}
end, max_concurrency: System.schedulers_online())
|> Enum.to_list()

# Fan-out pattern
urls
|> Task.async_stream(fn url ->
  {body, 0} = NetRunner.run(["curl", "-s", url], timeout: 30_000)
  body
end, max_concurrency: 20)
|> Enum.to_list()
```

## Why NetRunner?

`System.cmd` uses Erlang ports which tie stdin/stdout lifecycle together, have no backpressure (mailbox flooding), and leave zombies when programs ignore stdin EOF. This was filed as [ERL-128](https://bugs.erlang.org/browse/ERL-128) and marked **Won't Fix**.

| Feature | System.cmd | MuonTrap | Exile | **NetRunner** |
|---------|-----------|----------|-------|---------------|
| No zombies (BEAM SIGKILL) | - | Yes | - | **Yes** |
| Backpressure | - | Flow-control window | Yes (NIF) | **Yes (NIF)** |
| Close stdin independently | - | - | Yes | **Yes** |
| Process group kills | - | Through the cgroup only | - | **Yes** |
| PTY / terminal emulation | - | - | - | **Yes** |
| cgroup containment (Linux) | - | Yes, with resource limits | - | **Yes**, no limits |
| Exit status from a stream | - | - | Yes | No (`run/2` and `NetRunner.Process` report it) |
| Per-process stats | - | Daemon only | - | **Yes** |
| Daemon mode (supervision) | - | Yes | - | **Yes** |

## Options Reference

### `NetRunner.run/2`

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `:input` | binary \| `Enumerable` of iodata | `nil` | Data to write to stdin. Written concurrently with reading stdout, so an input larger than the OS pipe buffers does not deadlock. Stdin is closed after the last chunk. |
| `:input_buffer` | integer | `0` | Bytes of stdin coalescing for a *lazy* `:input` enumerable. `0` writes through element-by-element (what interactive stdin wants); a positive value batches elements into writes of up to that many bytes (elements are never split), e.g. `input_buffer: 65_536` for `File.stream!` line input. Eager lists always coalesce; a plain binary is a single write. |
| `:timeout` | integer \| `nil` \| `:infinity` | `nil` | Time to wait for I/O and exit after setup, in ms (`0..4_294_967_295`, `run/2` only). |
| `:max_output_size` | integer \| `nil` | `nil` | Maximum stdout bytes to collect (`run/2` only). `nil` is unlimited; `0` accepts only empty stdout. On overflow the error includes the first `:max_output_size` bytes. |
| `:output` | atom | `:binary` | Result shape for collected stdout (`run/2` only): `:binary` concatenates chunks into one binary; `:iodata` returns the collected chunks as iodata and skips the final flatten (an extra full-size allocation + copy for large outputs). The `max_output_exceeded` partial is always a binary. |
| `:stderr` | atom | `:consume` | `:consume` (drain internally), `:capture` (also return the retained tail in `{output, exit_status, stderr}`, `run/2` only) or `:disabled` (drain and discard). PTY output stays merged. |
| `:stderr_tail_bytes` | integer | `8192` | Cap on the retained stderr tail; `0..1_048_576`. `0` retains nothing. |
| `:env` | map \| list of pairs \| `{:replace, map \| list}` | `nil` | Child environment changes. A binary sets a variable. `nil` removes it. `{:replace, environment}` removes all unselected variables. The child resolves its executable against the modified `PATH`; `env:` must come from trusted input (see [Environment](#environment)). |
| `:pty` | boolean | `false` | Use pseudo-terminal |
| `:kill_timeout` | integer | `5000` | SIGTERM→SIGKILL escalation timeout in ms |
| `:cgroup_path` | string | `nil` | cgroup v2 path (Linux only; raises elsewhere) under a `net_runner/` prefix, not nested under another live spawn's path, under 256 bytes; unprefixed paths are prefixed (deprecated) |
| `:cwd` | string | `nil` | Child working directory. Defaults to the BEAM working directory. |
| `:no_new_privs` | boolean | `false` | Set `PR_SET_NO_NEW_PRIVS` in the child before exec, so setuid/setgid binaries and file capabilities cannot raise its privileges (Linux only; `true` raises `ArgumentError` elsewhere). See [Security model](#security-model). |
| `:pipe_size` | `:grown` \| `:default` | `:grown` (`Daemon`: `:default`) | Linux pipe sizing. `:grown` grows stdout to 1 MiB and stdin/stderr to 256 KiB for throughput, charged to the user's `pipe-user-pages-soft` budget while the pipes live; `:default` keeps the kernel's 64 KiB. No effect off Linux. See [docs/backpressure.md](docs/backpressure.md). |

Unknown options raise `ArgumentError` (`Keyword.validate!/2`) instead of being
silently ignored. `stream!/2` rejects the run-only `:timeout`, `:max_output_size`
and `:output`, and does not offer stderr capture. It raises `NetRunner.Error`
(with the original reason in `:reason`) on spawn failure or a mid-stream read error.

### `NetRunner.Process.start/3`

Accepts all options above except `:input`, `:input_buffer`, `:timeout`,
`:max_output_size`, `:output`, and `:stderr` `:capture` (use `:consume` +
`NetRunner.Process.stderr_tail/1`). Unlike `run/2` and the streams, a low-level
pipe-mode process with `stderr: :disabled` leaves stderr for the caller to
drain with `NetRunner.Process.read_stderr/2`.
`NetRunner.Process.shutdown/3` owns the SIGTERM→await→SIGKILL escalation for
callers that manage processes directly.

## Architecture

```
BEAM Process (NetRunner.Process GenServer)
    |
    |-- Port.open(:code.priv_dir(:net_runner) <> "/shepherd", [:nouse_stdio, :exit_status])
    |     |
    |     v
    |   Shepherd Binary (stays alive for child's lifetime)
    |     |-- fork() → child (own process group, clean signal state,
    |     |            parked on an exec gate)
    |     |-- Passes pipe FDs (+ a pidfd on Linux) to BEAM via UDS + SCM_RIGHTS,
    |     |   reports the pid and waits for BEAM's adoption ACK before exec
    |     |-- poll() loop: watches UDS + port channel (fd 3) + signal pipe
    |     |     (SIGCHLD, SIGTERM/INT/HUP/QUIT)
    |     |-- BEAM dies (UDS POLLHUP, or fd-3 EOF/HUP) or shepherd is told to stop
    |     |     → SIGTERM group → SIGKILL group → reap → cgroup cleanup
    |     |-- Child dies (SIGCHLD) → SIGKILL leftover group members → reap
    |     |     → cgroup cleanup → notify BEAM, exit
    |
    |-- NIF (enif_select on raw O_NONBLOCK FDs, normal schedulers)
    |     |-- Demand-driven backpressure via OS pipe buffers
    |
    v
NetRunner.Watcher (belt-and-suspenders with shepherd)
    |-- Monitors GenServer; on a crash sends one SIGTERM probe (no escalation)
```

**Zombie prevention — four mechanisms:**

1. **Shepherd** — detects BEAM death via POLLHUP on UDS (after executing any commands still queued on it), EOF/HUP on its fd-3 port channel, or its own SIGTERM/SIGINT/SIGHUP/SIGQUIT, and always ends with a SIGKILL of the child's process group; also sweeps the group whenever the child exits on its own. On Linux the child additionally carries `PR_SET_PDEATHSIG(SIGKILL)`, so it dies with the shepherd
2. **`Process` orphan kill** — detects shepherd death via its Port exit; if no exit status arrived, SIGKILLs the orphaned child's process group by pgid (`killpg`; a pgid is not reused while any member lives), plus a pidfd signal to the leader where a pidfd exists (Linux); the leader is never signalled directly by pid number
3. **Watcher** — detects GenServer crash via `Process.monitor` and sends a single SIGTERM probe via NIF (no escalation; that is the shepherd's job)
4. **NIF owner monitor** — `io_resource_down` closes the BEAM's FDs when the owning process dies. The child sees broken pipe on stdout/stderr; it sees stdin EOF only once both the BEAM and the shepherd have closed their write ends (`close_stdin/1` → `CMD_CLOSE_STDIN`, ADR-18), which on the owner-death path happens when the shepherd tears down

## Security model

NetRunner contains **crashing, buggy or careless** children. It does **not**
contain an **adversarial child running under the BEAM's uid**: such a child can
SIGSTOP/SIGKILL its shepherd, migrate out of its cgroup leaf, ptrace the
shepherd (Yama permitting), or signal the BEAM. Untrusted code needs a separate
uid or a user+cgroup namespace (outside NetRunner's scope).

What *is* contained, for a child that is merely careless:

- **No orphans.** Every exit path — normal exit, `kill/2`, timeout, owner or
  BEAM death, shepherd SIGTERM — ends with a SIGKILL of the child's process
  group; with `:cgroup_path`, `cgroup.kill` also reaches processes that left
  the group.
- **No signal-state leaks.** The child starts with every signal disposition at
  its default and an empty signal mask, whatever the BEAM's launcher ignored
  or blocked.
- **No early exec.** The command is exec'd only after the shepherd has handed
  the BEAM its pipes and pid; a spawn that fails inside the shepherd (cgroup
  setup, fd hand-off) never runs the command. A failure on the BEAM side after
  the hand-off (for example the caller dying) is handled by normal teardown.
- **No pid-reuse kills on Linux.** Direct signals go through a pidfd, which
  names the process rather than a recyclable pid number.
- **Shepherd not inspectable (Linux).** The shepherd is non-dumpable, so a
  same-uid child cannot read its memory or environment through `/proc` or
  attach to it without `CAP_SYS_PTRACE`.
- **Opt-in `no_new_privs`.** `no_new_privs: true` stops the child and
  everything it execs from gaining privileges through setuid/setgid binaries
  or file capabilities. Linux only: elsewhere `no_new_privs: true` raises
  `ArgumentError`, so code that relies on it cannot silently run without it.

```elixir
NetRunner.run(["./untrusted_build_step"], no_new_privs: true, cgroup_path: "net_runner/build")
```

## Performance

Medians on an idle Apple M1 Max (10 cores), OTP 29, default VM flags:

| | |
|---|---|
| spawn (two `fork`+`exec`, UDS handshake, FD passing) | ~4.4–7.2 ms |
| stdout throughput, 64 KiB reads | ~2000 MB/s (`run/2`), ~2800 MB/s (`stream!/2`) |
| stdin+stdout round trip, 16 MiB through `cat` | ~1160 MB/s (`run/2`), ~1130 MB/s (`stream!/2`) |
| stderr drain, `:consume` mode with an 8 KiB tail | ~930–970 MB/s |
| `NetRunner.run(["/bin/echo", "hi"])` end to end | ~6 ms |

Spawn is a one-time cost and it is two `exec`s by design — the shepherd's is
the zero-zombie guarantee. One `fork`+`exec` on this host measures 2532 µs via
`System.cmd/2` and 2655 µs via a raw `Port`, so ~5.3 ms is the floor for this
architecture. See [Architecture](docs/architecture.md#spawn-cost-two-execs-by-design).

I/O after that is limited by the pipe, not by NetRunner. Reads are sized at
exactly one pipe buffer (65 536 bytes); see ADR-9 in
[Decisions](docs/decisions.md) before changing that constant.

Pipe reads and writes use bounded, non-blocking calls on normal schedulers.
Creating the private socket directory runs on a dirty I/O scheduler.
Readiness comes from `enif_select`, integrated with BEAM's epoll/kqueue, so an
idle process costs nothing. NetRunner used to run these calls on dirty IO
schedulers; each call then paid a scheduler handoff, which on a machine whose
dirty schedulers are contended cost milliseconds rather than nanoseconds and
capped throughput at single-digit MiB/s. See ADR-6 in
[Decisions](docs/decisions.md).

Absolute numbers are host-specific — re-measure on your own hardware before
relying on them.

## Documentation

- [API Reference (HexDocs)](https://hexdocs.pm/net_runner)
- [Architecture](docs/architecture.md) — component diagrams, spawn sequence, zombie prevention
- [Protocol](docs/protocol.md) — shepherd ↔ BEAM byte protocol spec
- [Backpressure](docs/backpressure.md) — how demand-driven I/O works
- [Decisions](docs/decisions.md) — architecture decision records
- [Comparison](docs/comparison.md) — feature matrix vs alternatives

## Requirements

- Elixir ≥ 1.17, Erlang/OTP ≥ 27 (tested floor: Elixir 1.17.3 / OTP 27.2)
- C compiler (`gcc` or `clang`)
- `make`
- Linux or macOS

### Building for another target

Under Mix, `make` writes the shepherd and NIF to the app's build directory,
`_build/<env>/lib/net_runner/priv` (`$MIX_APP_PATH/priv`, the directory
`:code.priv_dir(:net_runner)` resolves to). Run by hand, it writes to the same
place for `MIX_ENV`, `dev` by default. A `PRIV_DIR` on its command line
overrides that, and the build writes nothing else. A release for another
target, such as one that ships a musl BEAM to glibc hosts, can build into its
own `priv`. The NIF must be built against the ERTS that will load it. Run the
build on a Linux host, because the Makefile selects its platform flags from the
host's `uname`. Hardening flags (`-fstack-clash-protection`, `-fcf-protection`
or `-mbranch-protection=standard`, `_FORTIFY_SOURCE=3`) are each probed against
`CC` and used only where that compiler accepts them for its target.

```sh
make -B all \
  CC="zig cc -target x86_64-linux-musl" \
  ERTS_INCLUDE_DIR=/path/to/target/erts-VERSION/include \
  PRIV_DIR=/path/to/release/lib/net_runner-VERSION/priv
```

`-B` is required when `PRIV_DIR` already holds binaries, as an assembled
release's `priv` does: `mix release` copies the host-built shepherd and NIF
there with fresh timestamps, and make rebuilds only on source changes, not on
a different `CC` or flags, so without `-B` it would report nothing to do and
the host binaries would ship.

zig cc already links musl targets statically. With gcc or clang and a static
libc, such as musl's, `SHEPHERD_STATIC=1` links the shepherd as a static PIE.
CI exercises `SHEPHERD_STATIC=1` with musl only. A static shepherd carries the
libc it was linked against, so rebuild it to pick up libc security fixes.

## License

Apache-2.0 — see [LICENSE](LICENSE).

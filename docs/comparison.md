# NetRunner vs Alternatives

Cells about other projects reflect their own documentation and source as read
in December 2026 (Exile 0.15, MuonTrap 2.0, erlexec 2.6). They were not
re-tested here; corrections are welcome.

## Feature Matrix

| Feature | NetRunner | Exile | MuonTrap | erlexec | System.cmd |
|---------|-----------|-------|----------|---------|------------|
| Independent stdin close | Yes | Yes | No (no stdin) | Yes | No |
| Backpressure | Yes (enif_select) | Yes (enif_select) | Yes (`:stdio_window` flow control) | Limited | No (Port) |
| Child dies when the BEAM is killed | Yes (shepherd) | No (its docs: zombies still possible) | Yes (wrapper) | Yes (port program, per its README) | No |
| Child dies when its owner process dies | Yes | Partial | Yes | Yes | N/A |
| Process group kills | Yes (always) | No | Through the cgroup only | Yes (`kill_group`) | No |
| PTY support | Yes | No | No | Yes (with termios options) | No |
| Window size control | Yes | No | No | Yes (`winsz`) | No |
| cgroup placement and teardown | Yes (Linux, fail-closed) | No | Yes | Yes (best effort) | No |
| cgroup resource limits | **No** | No | Yes (`:cgroup` map, `cgset/3`) | Yes (`limits`) | No |
| Stream API | Yes | Yes | No | No | No |
| Exit status from a stream | **No** | Yes (raises or emits it) | N/A | N/A | N/A |
| Per-process stats | Yes (I/O bytes, duration) | No | Yes (Daemon: output bytes, cgroup) | Yes (`stats`: rusage) | No |
| Daemon mode | Yes | No | Yes | No | No |
| Kill escalation timeout | Configurable | Wait configurable, KILL grace fixed | Configurable (`:delay_to_sigkill`) | Configurable | N/A |
| Concurrency model | Process-per-cmd | Process-per-cmd | Process-per-cmd | Single manager | Blocking |
| Language | C NIF + Elixir | C NIF + Elixir | C wrapper + Elixir | C++ port + Erlang | Built-in |
| BEAM scheduler safe | Yes (bounded non-blocking NIFs on normal schedulers) | Yes (dirty IO) | N/A | N/A | No |

Not in the matrix: ExCmd (a Port plus a bundled helper binary; stream API with
backpressure and stream exit status; the only one of these with Windows
support), Rambo and Porcelain.

## Architecture Comparison

### System.cmd / Erlang Ports
```
BEAM → Port Driver → child (stdin+stdout coupled)
```
- Stdin and stdout lifecycle tied together
- No backpressure — data floods mailbox
- No zombie prevention on BEAM crash

### Exile
```
BEAM → NIF (enif_select) → child (spawner execvp's away)
```
- Excellent I/O model with backpressure
- Streams report the exit status (`stream!` raises on non-zero)
- Spawner calls execvp — no watchdog for BEAM crashes
- No process group kills

### MuonTrap
```
BEAM → Port → muontrap binary → child
```
- Persistent wrapper prevents zombies
- Port-based output with an acknowledgement window for flow control; no stdin
- cgroup support on Linux, including resource limits and statistics
- Descendants are reached through the cgroup; without one they can escape

### erlexec
```
BEAM → single exec-port → all children
```
- Single port manages all children — bottleneck
- Rich feature set (PTY with termios options, process groups, cgroup limits,
  running as another user, rusage statistics)
- Erlang-native, Elixir wrapper available

### NetRunner
```
BEAM → NIF (enif_select) + shepherd binary → child
```
- Best of Exile (NIF I/O) + MuonTrap (persistent wrapper)
- Process group kills with grandchild cleanup
- Four-mechanism zombie prevention
- PTY + cgroup placement + stats + daemon mode
- Not yet: cgroup resource limits, and the exit status of a streamed command

## When to Use What

| Use Case | Recommended |
|----------|-------------|
| Simple command execution, don't care about edge cases | `System.cmd` |
| Need backpressure for large data streams | **NetRunner** or Exile |
| Must guarantee no zombies under all failure modes | **NetRunner** or MuonTrap |
| Need PTY/terminal emulation | **NetRunner** or erlexec |
| Need a cgroup that contains and tears down the whole process tree (Linux) | **NetRunner** or MuonTrap |
| Need cgroup memory/CPU/pids limits | MuonTrap or erlexec |
| Need the exit status of a streamed command | Exile or ExCmd (with NetRunner, use `run/2` or `NetRunner.Process`) |
| Need Windows | ExCmd |
| Erlang-only project, no Elixir | erlexec |
| Streaming with backpressure, guaranteed teardown, PTY and cgroup containment in one library | **NetRunner** |

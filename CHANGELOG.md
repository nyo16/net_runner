# Changelog

All notable changes to this project will be documented in this file.

This project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.7.2] - 2026-12-02

### Fixed

- **A failing `:input` no longer hangs a caller that traps exits.** When an
  `:input` enumerable raised, threw or exited, the writer task died without
  closing stdin. An ordinary caller was taken down by the task's link, but a
  caller trapping exits (a GenServer, a LiveView) kept reading from a child
  that was still waiting for input: `stream!/2` and `run/2` without a
  `:timeout` never returned, and `run/2` with one reported `:timeout`. The
  child is now SIGKILLed when its input fails, `run/2` returns
  `{:error, {:input_failed, reason}}` and `stream!/2` raises `NetRunner.Error`
  with that reason. Callers that do not trap exits still exit with the
  original failure.
- **The README streaming example now runs.** It passed a `File.stream!` to
  `stream!/2` as the command, which raised `FunctionClauseError`; the file
  belongs in `:input`.
- **Comparison tables corrected.** MuonTrap has output flow control, a
  configurable kill delay, statistics and cgroup limits; erlexec has cgroup,
  window-size and statistics support. The tables also state what NetRunner
  does not do yet: set cgroup resource limits, and report the exit status of
  a streamed command.

## [1.7.1] - 2026-12-02

**1.7.0 was tagged but never published to Hex**, so this is the first Hex
release since 1.6.0 and also carries everything listed under 1.7.0 below,
including its breaking changes.

Native hardening of spawn, I/O and teardown (plan in #38; #39–#44). The
shepherd wire protocol gained a frame; the shepherd and the library always
ship together, so there is nothing to migrate.

### Changed

- **The command execs only after the BEAM holds its descriptors.** The
  shepherd now waits for a new `CMD_HANDOFF_ACK` frame before opening the exec
  gate, and the BEAM sends it only once the pipe/PTY descriptors (and the
  pidfd) are adopted and the pid is accepted. A spawn that fails before the
  ACK never ran the command. `NetRunner.Process.start/3` returns once the ACK
  is sent, which can be just before the `exec`: a termination signal that
  reaches the shepherd in that window aborts the spawn, and the process
  reports exit status 127 or 137 with the reason in `stats/1`
  `:shepherd_error`. A handoff the BEAM cannot complete within 10 s returns
  `{:error, :handoff_timeout}` or `{:error, {:recvmsg_failed, :timeout}}`.
- **A native guardian process owns each `:cgroup_path` leaf.** It creates the
  leaf before the command is forked, keeps the directory and `cgroup.kill`
  open, and removes the subtree when the shepherd exits or dies. The BEAM no
  longer looks the path up again to clean up after a shepherd crash. This
  costs one extra process per cgroup spawn (about 0.4 ms on a warm
  `/bin/true`, 1.74 → 2.11 ms on Linux x86_64); spawns without
  `:cgroup_path` are unaffected. A failed handoff whose cleanup cannot be
  confirmed within 10 s returns
  `{:error, {:cgroup_cleanup_unconfirmed, reason, cause}}`. Cleanup remains
  best effort against kernel errors and is coordination between NetRunner
  spawns, not protection from another writer in the same hierarchy (see
  `docs/architecture.md`).
- **Consumed stderr is final when the exit is reported.** At exit the
  `Process` reads the stderr bytes buffered at that moment and closes its end
  of the pipe, so `stderr_tail/1` and `stats/1` are complete when
  `await_exit/2` returns. Bytes a surviving descendant writes to an inherited
  stderr afterwards are no longer collected, and can no longer delay the
  exit reply. `stderr: :disabled` at the `Process` level still leaves the
  pipe to the caller.
- **`NetRunner.Process.await_exit/2` finite timeouts** must be in
  `0..4_294_967_295` ms; a larger value raises `ArgumentError`.
- The per-VM private socket directory is created on a dirty I/O scheduler.
  Pipe reads and writes stay on normal schedulers (ADR-6).

### Fixed

- `run/2`, `stream/2` and `stream!/2` now drain and discard pipe-mode stderr
  when `stderr: :disabled`, so a verbose child cannot stall on a full stderr
  pipe. Manual `NetRunner.Process` stderr reads and merged PTY output are unchanged.
- `run/2` accepts explicit `timeout: :infinity` as well as `nil`. Invalid
  timeouts and output caps now raise `ArgumentError` before spawning. A zero
  output cap accepts empty stdout and returns an empty partial on overflow.
- High-level calls clean up the spawned process and I/O tasks even if the
  caller catches an exception during I/O setup or collection.
- **A kill queued before the shepherd's Port closed is honoured.** When the
  Port closed while the UDS stayed open, only the first 64 bytes of queued
  commands were dispatched before the SIGTERM ladder ran, so a queued
  `SIGKILL` could be replaced by it. The shepherd now dispatches what is
  already queued (up to 64 KiB) first.
- **The final teardown SIGKILL always reaches the leader.** It is sent to the
  process group and to the unreaped leader directly, whatever group the
  leader is in at that instant. SIGTERM is still sent once to a leader that
  is in its own group.
- The shepherd refuses to start if its signal self-pipe cannot be made
  non-blocking, instead of risking a blocked event loop or signal handler.
- **Passed descriptors can no longer leak.** They are received and wrapped in
  monitored NIF resources in one call, including the PTY duplicate, so a
  spawning process killed mid-handoff leaves no raw descriptor behind; a
  rejected batch is closed whole.
- **Abandoned `await_exit/2` calls are forgotten.** A caller that timed out or
  died no longer stays registered until the child exits.
- The first stderr chunk read at startup is accounted for before any later
  one, so the retained tail keeps its order.
- **cgroup: a shepherd killed during setup no longer strands its leaf**, which
  made every later spawn on that path fail with "already exists".
- **cgroup: cleanup after a shepherd crash cannot reach a successor** that
  reused the same path; it acts only on the directory it created.
- **cgroup: sub-cgroups with very long or non-UTF-8 names are removed** with
  the leaf instead of pinning it.

## [1.7.0] - 2026-11-16

Remediation of the 2026-11-15 project-health audit: kill-path and teardown
fixes, shepherd protocol and handshake hardening, cgroup lifecycle, API
contracts, test-suite health, CI/build/supply-chain, and performance.
**Breaking (minor-version convention, as in 1.4.0):** isolation options are
rejected off Linux, and two PTY misuses now fail instead of silently
misbehaving. See Changed (breaking).

### Changed (breaking)

- **`cgroup_path` and `no_new_privs: true` raise `ArgumentError` off Linux**
  instead of running the child unconfined; the non-Linux shepherd also fails
  closed if handed a cgroup path. Malformed values still report their usual
  error first, on every platform (S-05).
- **`NetRunner.Process.set_window_size/3` returns `{:error, :not_pty}`** for a pipe-mode
  process instead of `:ok` (A-4).
- **`run/2` rejects `:input` together with `pty: true`**: a PTY has no stdin
  EOF, so a child reading to EOF waited forever (A-4).
- **Build artefacts live in `_build/<env>/lib/net_runner/priv`**, not a
  top-level `priv/`. Delete a stale top-level `priv/` from older checkouts
  (D1).

### Changed

- **`:kill_timeout` is honoured by `NetRunner.Daemon` and the `Stream` EOF
  grace.** A Daemon's SIGTERM grace is `process_opts[:kill_timeout]` (default
  still 3 000 ms), and `Daemon.child_spec/1` sizes the supervisor `shutdown:`
  to match; a stream that reached EOF waits `:kill_timeout` (default still
  1 000 ms). An early-halted stream keeps its fixed 200 ms (N-2).
- **`NetRunner.Daemon` defaults to `pipe_size: :default`** (see Added): a
  Daemon holds its pipes for its lifetime. Pass `pipe_size: :grown` in
  `process_opts` for bulk-streaming daemons (PERF-1r).
- **`Daemon.start_link/1` validates `:cmd` and `:on_output` in the caller**
  (`ArgumentError`) instead of failing in `init/1` or logging a
  `FunctionClauseError` per drained chunk; `on_output: nil` means
  `:discard` (A-3).
- **`NetRunner.Daemon.write/2` accepts iodata**, like `NetRunner.Process.write/2` (N-7).
- **End of PTY output is `:eof`**, not `{:error, :eio}` (Linux) (A-4).
- `NetRunner.Process.Stats` mutators are `@doc false`; the struct and type
  stay public (A-6).
- **A shepherd that exits normally without delivering the exit status is
  reported as 255 (unknown), not 137**, and nothing is killed: it already
  reaped the child, so the old orphan kill could hit a reused process group.
  A shepherd killed by a signal is still settled with a group SIGKILL and 137.
- **The `:input` writer stops at the first failed write**, so a child that
  exits early no longer keeps a lazy input running until a grace timeout;
  `run/2`'s join with the writer never runs past `:timeout`. A malformed list
  `:input` raises before anything is spawned.

### Added

- **`pipe_size: :grown | :default`** spawn option (`run/2`, `stream/2`,
  `Process`, Daemon `process_opts`) to opt out of Linux pipe growth and its
  per-user pipe budget. `:default` measured at 35–65% of `:grown`
  throughput on Linux (docs/backpressure.md) (PERF-1r).

### Fixed

- **The orphan path never signals the leader by pid number.** After a
  shepherd crash the BEAM signals the group by pgid (not reused while any
  member lives) and, where one exists, the leader's pidfd; it can no longer
  fall back to a probe-then-kill on a recyclable pid (N-1).
- **Teardown reaches a leader that left its process group.** The shepherd
  signals the group and, whenever the leader is no longer in it, the leader
  directly, so a leader that moved itself to another group no longer
  survives teardown (S-13).
- **An over-long or non-Latin-1 signal atom** returns
  `{:error, :unknown_signal}` instead of crashing the Process GenServer
  (and its child) (S-08).
- **An unknown shepherd frame is sticky on the BEAM side too**: nothing after
  it is parsed (N-4).
- **A silent same-uid connection** costs the real spawn at most 2 s (the
  per-connection token bound) instead of the whole 10 s accept deadline
  (S-07).
- **A split `MSG_CHILD_STARTED`** during the handshake is completed rather
  than misread (A-15).
- **Closing the shepherd Port tears the child down**: the shepherd now watches
  its port channel (fd 3), not only the UDS (S-15/F-08).
- **cgroup exit latency.** Removal retries back off from 1 ms instead of
  sleeping 100 ms, so exits of commands that leave background processes
  behind are no longer delayed by ~100 ms one time in ~14 (PERF-9).
- **A shepherd killed with a cgroup no longer leaks its leaf**: the BEAM
  `cgroup.kill`s and removes it, so the path stays reusable (S-06).
- **A nested `cgroup_path`** under another spawn's live leaf is refused
  instead of being killed by that spawn's recursive teardown (S-14).
- **A Daemon no longer loses stderr written just before its child exits.**
  It stopped as soon as stdout reached EOF and the exit status arrived,
  stopping the Process before its stderr drain had read the rest. It now
  waits for the stderr drain to finish, at most 1 s (an `:on_output` handler
  stalled on stderr cannot keep a Daemon over a dead child from stopping).

### Security

- The shepherd refuses a UDS listener not owned by its own uid before
  sending the handshake token (S-15).
- Received fds are close-on-exec in the BEAM (`MSG_CMSG_CLOEXEC` on Linux,
  `FD_CLOEXEC` in `nif_create_fd`, `F_DUPFD_CLOEXEC` for the PTY dup) (S-04).
- Compiler hardening flags, each probed: `-fstack-clash-protection`,
  `-fcf-protection` / `-mbranch-protection=standard`, `_FORTIFY_SOURCE=3`
  (S-11).
- CI: `persist-credentials: false`, pinned Alpine packages, `HEX_API_KEY`
  scoped to the publish steps, `--check-locked`, `mix deps.audit` (D4, D5,
  D9, D10).

### Performance

- A lazy `:input` is copied into one process, not two: `run/2` starts the
  writer from the caller. List-backed lazy input +29% (PERF-2).
- The retained stderr tail appends in O(chunk): a 1 MiB tail drains 64%
  faster, at parity with the 8 KiB default (PERF-3).
- A `max_output_size` partial no longer pins the read buffer (a 1000-byte
  partial held 64 KiB) (PERF-5).
- One write engine; an EAGAIN ends the parked-writer pass instead of every
  parked writer retrying a full pipe (A-8, PERF-6).

## [1.6.0] - 2026-10-31

Shepherd hardening from a six-slice audit of 1.5.0 (static security review,
ASan/UBSan, valgrind, strace, fuzzing, soak, threat model). The shepherd's
teardown now reaches the child's whole process group on every exit path, and
a documented security model states what is and is not contained.
**Behaviour change:** a child's process group no longer outlives it (see
Fixed, H2); use `setsid` for jobs that must.

### Added

- **`no_new_privs: true`** sets `PR_SET_NO_NEW_PRIVS` in the child before
  exec, so neither it nor anything it executes can gain privileges through
  setuid/setgid binaries or file capabilities. Accepted by `run/2`,
  `stream!/2`, `stream/2`, `NetRunner.Process.start/3`/`start_link/3` and
  `Daemon` `process_opts`; default `false`; a non-boolean raises
  `ArgumentError`. Linux only, accepted and ignored elsewhere.
- **pidfd-based kills on Linux.** The shepherd hands the BEAM a pidfd for the
  child (optional last `SCM_RIGHTS` fd; Linux ≥ 5.3). Direct kills from the
  BEAM — `kill/2` when the shepherd cannot take the command, the orphan path
  after a shepherd crash — go through it and can no longer hit a reused pid;
  a reaped child reports `{:error, :not_running}`. ADR-16.
- **README "Security model" section** stating the threat model: NetRunner
  contains crashing, buggy or careless children, not an adversarial child
  running under the BEAM's uid. ADR-13.

### Changed

- **Exec failures exit 126 or 127 and name the errno.** A command that is not
  found exits `127`; one that is found but cannot run (no execute
  permission, bad format, …) now exits `126` instead of `127`. stderr reads
  `execvp: <cmd>: <reason> (errno N)`.
- **Termination signals to the shepherd are handled.** SIGTERM, SIGINT,
  SIGHUP and SIGQUIT (e.g. `systemctl stop`, a stray `kill`) run the same
  teardown as BEAM death — ladder, group SIGKILL, cgroup cleanup — and the
  real exit status is still reported, instead of the shepherd dying
  silently and the BEAM synthesising `137`.
- **The command is exec'd only after the shepherd has handed the BEAM its
  fds and pid.** The exec gate is now unconditional; a spawn that fails inside
  the shepherd (cgroup setup, fd hand-off) returns `{:error, _}` without the
  command ever having run. ADR-15.
- **The child starts with a clean signal state**: every disposition at its
  default and an empty signal mask, instead of inheriting what the BEAM's
  launcher ignored or blocked (erts: SIGFPE; `nohup`/`+Bi`: SIGHUP/SIGINT).
- **The shepherd is non-dumpable on Linux**, so a same-uid child cannot read
  its memory or environment through `/proc` without `CAP_SYS_PTRACE`.
- **Unknown opcodes on the shepherd socket** are sticky: all further input on
  that connection is ignored (logged once) instead of resynchronising byte by
  byte.

### Fixed

- **`run/2` honours `:kill_timeout` on its own timeout path (#28).** When
  `:timeout` expired, `run/2` SIGTERMed the child and waited a hard-coded
  5 s before SIGKILL, so a TERM-ignoring child always returned at
  `timeout + 5 s` regardless of `:kill_timeout`. The grace is now the
  caller's `:kill_timeout` (default 5 000 ms, unchanged); the documented
  worst-case return is `timeout + kill_timeout`. The same grace applies when
  `run/2` aborts on `:max_output_size` or a crashed reader.
- **S-01 / H1: teardown always SIGKILLs the process group.** The SIGKILL
  step ran only if the group leader outlived `kill_timeout`; when the leader
  died on SIGTERM, TERM-ignoring members survived as orphans. The ladder now
  always ends in a group SIGKILL, with a direct-pid fallback (H12).
- **H2: a child's normal exit sweeps its process group.** `sh -c 'worker &
  exit 0'` left `worker` running, unreachable, with no cgroup (and killed it
  with one). The shepherd now SIGKILLs the remaining group members while the
  exited leader is still a zombie (so the pgid cannot be reused), then reaps.
  **Behaviour change:** background members of the child's group die with it;
  a job that must outlive the command must `setsid` itself. ADR-14.
- **H3: commands queued before the BEAM hangs up are honoured.** A
  `kill(pid, :sigkill)` followed immediately by `stop/1` was dropped in
  favour of the SIGTERM ladder, delaying the kill by up to `kill_timeout`.
  Readable commands are now drained before acting on the hang-up.
- **H4: SIGTERM/SIGINT/SIGHUP/SIGQUIT to the shepherd** no longer skip the
  ladder and leak the cgroup leaf (see Changed).
- **H5/H6: cgroup leaves are cleaned up reliably and before the exit is
  reported.** A child-created sub-cgroup made the leaf `rmdir` fail silently,
  so the leaf leaked and later spawns on that path failed "already exists".
  The leaf, including any sub-cgroups the child created, is now removed recursively
  (giving up is logged), and `MSG_CHILD_EXITED` is sent only after cleanup,
  so a same-path respawn (Daemon restart) right after `await_exit/2` works.
- **H7: the child leads its process group before it is reported.** The pipe
  mode parent now also calls `setpgid(child, child)` and PTY mode waits for
  the child's `setsid()`; the BEAM's orphan kill is a group SIGKILL, plus a
  pidfd signal to the leader where a pidfd exists; no direct kill by pid
  number.
- **H11: shepherd failure paths report the reaped status** when the socket is
  still usable, instead of reaping silently and leaving the BEAM to `killpg` a
  recyclable pgid.

## [1.5.0] - 2026-10-31

Child launch context (`:cwd`, `:env` lists and `{:replace, env}`, from #16 by
@mjrusso), cross-target and static shepherd builds (#20 by @mjrusso), and two
fixes from the 2026-10-31 audit: no orphaned child when the shepherd dies,
and Linux pipe growth that fits the per-user pipe budget. **Breaking:** `:env`
names and values must be valid UTF-8 (see Changed).

### Added

- **`SHEPHERD_STATIC=1`** links the shepherd as a static PIE (Linux only), for
  a release that runs where the build's libc may be absent.
- **`:cwd` sets the child working directory.** `NetRunner.run/2`, `stream!/2`,
  `stream/2`, and `NetRunner.Process.start/3` accept `cwd: path`.
  `NetRunner.Daemon` accepts it in `process_opts`. If the shepherd cannot enter
  the directory, the spawn returns `{:error, {:shepherd_error, reason}}`.
  Relative paths use the BEAM working directory. This option does not change
  `PWD`. See ADR-10 in `docs/decisions.md`.
- **`:env` accepts maps and lists of `{name, value}` pairs.** A `nil` or empty
  value removes the variable because a port cannot set an empty value. See
  ADR-11 in `docs/decisions.md`.
- **`env: {:replace, environment}` defines the complete child environment.**
  The shepherd removes every unselected variable before it forks, and the
  port environment already unsets the unselected variables the BEAM can see,
  so ambient values such as `RELEASE_COOKIE` normally never reach the
  shepherd either. An empty map or list gives the child an empty
  environment. The child uses only the selected `PATH` to resolve its
  executable. Untagged `env:` remains an overlay. See ADR-12 in
  `docs/decisions.md`.

### Changed

- **The native build writes no object files.** Each binary is compiled and
  linked in one step, so `make PRIV_DIR=…` leaves the source tree unchanged.
- **Breaking: `:env` names and values must be valid UTF-8.** 1.4.x passed
  values as raw bytes (and documented that non-UTF-8 values no longer
  raise); they are now converted to port charlists, and a non-UTF-8 name or
  value raises `ArgumentError`.
- **Linux pipe growth is smaller for stdin and stderr.** The shepherd grew
  all three pipes to 1 MiB, charging 768 pages per spawn to the user's
  `pipe-user-pages-soft` budget; at ~21 concurrent commands the budget ran
  out and the kernel capped every new pipe for that user (any program, not
  just NetRunner) at 8 KiB. stdout stays at 1 MiB; stdin and stderr now get
  256 KiB, for 384 pages per spawn (~42 concurrent). Measured: `run/2` with
  16 MiB of input within noise, bulk stderr drain about 22% slower
  (`bench/LINUX_VERIFICATION.md`).

### Fixed

- **The shepherd is compiled with `-fPIE`.** The flag was passed only when
  linking, so a compiler that does not produce position-independent code by
  default could not link the shepherd.
- **Non-ASCII `:env` values are no longer double-encoded.** Values were passed
  to the port as byte lists, which the port re-encoded byte by byte, so `é`
  reached the child as `c3 83 c2 a9`.
- **Startup failures return promptly.** If the OS rejects the shepherd's
  arguments or environment, NetRunner returns
  `{:error, {:shepherd_spawn_failed, reason}}` without waiting for the 10 s
  socket timeout. An immediate child exit remains a valid spawn.
- **A child is no longer orphaned when its shepherd dies.** If the shepherd
  was SIGKILLed, OOM-killed or crashed before reporting the child's exit, the
  child kept running unsupervised: after a 5 s wait `await_exit/2` reported a
  synthetic 137 and `kill/2` refused to signal it (a child could trigger this
  itself with `kill -9 $PPID`). The BEAM now SIGKILLs the child's process
  group as soon as the shepherd's port exits without a status and reports
  137 immediately; on Linux the child also has `PR_SET_PDEATHSIG` set, so the
  kernel kills it the moment the shepherd dies.

## [1.4.1] - 2026-10-31

### Fixed

- **cgroup parent is created on demand** ([#24](https://github.com/nyo16/net_runner/issues/24)).
  The shepherd now creates the shared `net_runner/` parent (and any
  intermediate components) when missing, tolerating `EEXIST` so concurrent
  sibling spawns do not race; the documented `cgroup_path: "net_runner/job"`
  failed with `mkdir failed: No such file or directory` on a fresh
  hierarchy. Ancestors are shared and never torn down; the ownership guard
  stays on the leaf. A parent that cannot be created gets its own error
  (`"cgroup_setup: cannot create parent cgroup net_runner: Permission
  denied"`) so a non-delegated root is distinguishable from a leaf
  collision. The delegated Linux CI leg pre-creates `net_runner/`, which is
  what hid this; a new test now spawns into a fresh nested parent so
  on-demand creation runs on every build.
- **Unprefixed `cgroup_path` works again** ([#24](https://github.com/nyo16/net_runner/issues/24)).
  1.4.0 raised `ArgumentError` for a path outside `net_runner/`, breaking
  1.3.x callers within a minor release. Such a path is now placed under the
  prefix (`"job"` → `"net_runner/job"`) with a once-per-VM deprecation
  warning; it will raise in 2.0.
- **`stderr_tail/1` is complete once `await_exit/2` returns** ([#22](https://github.com/nyo16/net_runner/issues/22)).
  In `:consume` mode (and `run/2` with `stderr: :capture`) the drain was only
  driven by stderr readiness events, so when the shepherd's exit message won
  the race the retained tail missed the child's last writes. The exit path
  now drains buffered stderr before replying, as it already did for parked
  readers.

## [1.4.0] - 2026-10-13

Released from `5f12e06`. This section was first drafted at the 2026-08-31
cut; the work from here down to "The 2026-08-31 cycles" landed afterwards
and shipped in the same release, but sat under Unreleased by mistake.

Performance follow-up cycle (from the 2026-08-31 `/phx:perf` reports; numbers
are medians on an Apple M1 Max, `MIX_ENV=prod`, harness under `bench/`).

Audit-remediation cycle (2026-08-31 project-health audit, second pass: all 39
remaining findings across shepherd/NIF, lib, tests, docs, and CI), followed by
the 2026-10-07 review of that cycle (14 findings, C security/perf audit).

### Security

- **cgroup isolation fails closed.** `cgroup_setup` now checks the
  `cgroup.procs` write *and* flush (migration errors like EPERM/EBUSY surface
  at `fclose` behind stdio buffering) and fails the spawn with a descriptive
  `MSG_ERROR` instead of silently running the child unconfined. A
  pre-existing cgroup leaf directory is now fatal too (teardown would not be
  owned), and the directory is created `0700`.
- **cgroup teardown requires `cgroup.kill`.** `cgroup_setup` probes the new
  leaf's `cgroup.kill` (Linux ≥ 5.14) and fails the spawn closed when it is
  not writable: without it the only kill vector is `kill(-pgid)`, which a
  `setsid()` daemoniser escapes. The cleanup write is now checked and logged
  instead of silently ignored.
- **cgroup attach no longer races `execvp`.** The child blocks on a sync
  pipe after `fork` and only execs once the shepherd has migrated it into
  the cgroup — descendants can no longer escape limits or `cgroup.kill`
  teardown. The gate is not created for non-cgroup spawns; those pay only
  the two `fcntl` calls that make the UDS nonblocking (see Fixed).
- **Shepherd argv is `--`-terminated.** The BEAM emits `--` after its flags
  so a command whose name starts with `-` (`"--cgroup-path"`,
  `"--kill-timeout"`, `"--pty"`) can no longer be parsed as a shepherd option
  and re-target the cgroup or stretch the kill ladder behind the API.
- **Signal routing is probe-then-signal.** While the shepherd Port lives,
  `CMD_KILL` over the UDS is the signaller (the shepherd holds the child as
  a zombie, so the pid cannot be recycled). Once the Port is dead — or the
  UDS send fails — `NetRunner.Process` probes `kill(pid, 0)` before
  `nif_kill`. This narrows, but does not close, the window in which a
  dropped `MSG_CHILD_EXITED` leaves a reaped pid looking live; the comments
  now say so. The Watcher's port-liveness gate was removed: the Port is owned
  by the GenServer whose death the Watcher handles, so it was always already
  closed and the gate was a no-op.
- **`nif_read` can no longer expose uninitialized heap.** The shrink of a
  >64 KiB read buffer now handles `enif_realloc_binary` failure with an
  alloc+copy fallback.

### Fixed (review of the audit cycle)

- **`kill/2` reports lost signals.** `send_shepherd_command` now returns
  `:ok | {:error, reason}`; a `CMD_KILL` that cannot reach a live shepherd
  falls back to the direct probe-and-kill, and `kill/2` returns
  `{:error, :not_running}` when the probe finds no process instead of a
  misleading `:ok`. `set_window_size/3` likewise surfaces a failed send.
- **Bounded UDS waits everywhere in the shepherd.** `send_fds` shared the
  `write_fully` design but restarted its 5 s window on every `EAGAIN`
  wakeup; both now use one `wait_pollout` helper with a single absolute
  deadline (lazily computed, so a first-try write never reads the clock) and
  a hard poll cap when the monotonic clock is unavailable.
- **Option validation really is uniform.** `NetRunner.Daemon.start_link/1`
  validates `:process_opts` in the caller (via the new
  `NetRunner.Process.validate_opts!/1`) instead of raising inside `init/1`
  and exiting the linked caller; `:kill_timeout` is range-checked
  (`1..60_000`) and `:cgroup_path` rejects NUL bytes and non-binaries, so a
  bad value raises `ArgumentError` instead of a silent 10 s
  `:shepherd_connect_timeout`.
- **NetRunner.Process.Protocol.kill/1** (internal) rejects signal numbers outside
  `1..255` instead of truncating them to one byte.
- **macOS test flake.** Timeout tests built a `sleep` duration from
  `System.unique_integer/1`, which crossed `INT32_MAX` late in a full run;
  macOS `/bin/sleep` then exited 1 with a usage error. `sleep_marker/0` keeps
  it in range.

### Added (review of the audit cycle)

- **`Stats.shepherd_error`** — a post-spawn `MSG_ERROR` from the shepherd is
  now exposed via `NetRunner.Process.stats/1` rather than buried in server
  state.
- Tests: Watcher probe on an orphaned child, direct `kill/2` after shepherd
  death, `Protocol` encoder byte layouts, post-spawn `MSG_ERROR` recording,
  Daemon client-side validation, `:kill_timeout` validation, `--` terminator;
  the PTY-resize test's sentinel no longer matches its own failure message.
  On the delegated Linux CI leg `NR_CGROUP_DELEGATED=1` makes the cgroup
  tests' fail-closed branch a hard failure.

### Fixed

- **EINTR is retried** in the NIF `read(2)`/`write(2)` loops and shepherd
  I/O; a transient signal can no longer permanently wedge a drain loop.
- **Shepherd diagnostics surface.** A spawn-stage `MSG_ERROR` (cgroup
  failure, fork failure, …) now returns `{:error, {:shepherd_error, msg}}`
  to the caller instead of a misleading fd-count mismatch; post-spawn errors
  are logged and recorded in state.
- **Shepherd UDS writes are nonblocking** with a bounded `poll(POLLOUT)`
  deadline, so a wedged peer cannot park the shepherd after reap and skip
  cgroup cleanup.

### Changed

- **NetRunner.Process.Nif renamed to NetRunner.Nif** (internal,
  `@moduledoc false`, but referenced in tests/benches).
- **Option-validation convention unified.** Malformed options (unknown keys,
  bad values for `:stderr`, `:stderr_tail_bytes`, `:cgroup_path`, `:env`,
  `:output`, `:input_buffer`) raise `ArgumentError` at every entry point;
  runtime spawn failures keep `{:error, reason}` returns, and `stream!/2`
  uniformly wraps spawn-stage reasons as
  `%NetRunner.Error{reason: {:spawn_failed, reason}}`.
- **Wire protocol centralized** in NetRunner.Process.Protocol (constants,
  parser, encoders); no inline frame bytes remain in `Process`/`Exec`.
- **`Daemon.os_pid/1`** answers from cached daemon state instead of a
  blocking double GenServer hop.
- **Docs corrected**: `--token-fd` handshake (never argv), Watcher's
  deliberate single-SIGTERM/no-escalation design, Layer-3 cleanup via the
  NIF owner monitor (not GC), write-budget loop exit in `backpressure.md`;
  `NetRunner.Process.read/2` documents the 1 MiB cap and non-FIFO reader wakeup.
- **CI supply chain**: Dependabot now covers GitHub Actions; every workflow
  action is SHA-pinned; `.credo.exs` committed; `mix deps.unlock
  --check-unused` gate added; musl container pinned by digest; the Linux
  test job delegates `/sys/fs/cgroup/net_runner` so cgroup positive-path
  tests actually execute.

### Added

- **`NetRunner.Process.read_batch/3` and `read_stderr_batch/3`.** Read up to
  `max_chunks` pipe chunks in one GenServer round trip. A batch never waits
  once it has data (it ends at the first EAGAIN), and an EOF/error after ≥1
  chunk is deferred to the next call so collected data is always delivered
  first. `read/2` is unchanged.
- **`:input_buffer` option for `run/2` and `stream!/2`.** Bytes of stdin
  coalescing for a *lazy* `:input` enumerable. Default `0` keeps
  element-granular write-through (interactive/PTY stdin depends on it);
  `input_buffer: 65_536` batches a `File.stream!`-style line stream into
  64 KiB writes (measured 12× faster on 16 MiB of ~80-byte lines).
- **`output: :iodata` option for `run/2`.** Returns collected stdout as
  iodata, skipping the terminal `IO.iodata_to_binary/1` flatten — an extra
  full-size allocation and copy for large outputs. Default `:binary`
  unchanged; the `max_output_exceeded` partial is always a binary.

### Changed

- **Internal read batching.** `run/2`, `stream!/2`, and `Daemon` drain
  stdout/stderr via batched reads, cutting GenServer round trips per MiB
  wherever the kernel pipe holds more than one chunk (Linux's 1 MiB
  shepherd-grown pipes; on macOS the 64 KiB pipe bounds batches at ~1 chunk).
  `stream!/2` may now emit several ≤64 KiB chunks per resource step; chunk
  sizes and ordering are unchanged, but code timing-coupled to
  one-read-per-element may observe the difference.
- **Eager list `:input` is written in coalesced batches.** A list is fully
  realised, so write-through granularity is unobservable; coalescing happens
  in the caller's process before any task closure captures the list (closure
  capture of a 200k-element list alone cost ~2×20 ms). 16 MiB of ~80-byte
  list elements: 711 ms → 30 ms (1.54× a single-binary write).
- **Parked-write bookkeeping slimmed and bounded.** `Operations` dropped two
  of its four maps (the monitor ref now rides in the pending entry), and a
  multi-writer resume pass shares ONE write budget with a deduplicated
  `:continue_writes` self-send — the server's occupancy bound no longer
  multiplies by the number of parked writers.
- **`Stats.read_count`** now counts read(2) calls under batched reads (one
  count per chunk), keeping its meaning unchanged.

**The 2026-08-31 cycles.**

Two cycles in one release. First, an audit-remediation pass over the
2026-08-31 project-health audit: security hardening of the shepherd/NIF
boundary, supervision-correctness fixes for `Daemon`/`Watcher`, API
validation, and test-suite health. Second, the measurement-driven performance
cycle below (numbers are medians on an Apple M1 Max, OTP 29 / erts 17.0.3,
`MIX_ENV=prod`; the harness is committed under `bench/`).

### Security

- **Authenticated FD channel.** The BEAM delivers a per-spawn 16-byte random
  token to the shepherd over the private fd-3 port channel (never argv —
  `/proc/<pid>/cmdline` is world-readable); the shepherd echoes it as the
  very first frame after connecting, and the BEAM verifies it (plus the peer
  uid, where the platform exposes credentials) before accepting any FDs via
  `SCM_RIGHTS`. A rejected connection no longer aborts the spawn: the BEAM
  keeps accepting until the deadline, so a rogue connect costs only itself
  rather than turning into a spawn DoS. Protocol documented in
  `docs/protocol.md`.
- **No signalling after reap, on every path.** Besides `kill/2` and the
  Watcher stand-down, the owner-DOWN path now also refuses to signal an
  `:exited` process, and the Watcher's timed SIGKILL escalation was removed
  outright — a 5-seconds-later alive?→kill from a process with no reap
  authority is a check-then-act race against OS pid reuse. Escalation is the
  shepherd's job (its POLLHUP SIGTERM→SIGKILL ladder); the Watcher keeps
  only its immediate SIGTERM probe for the shepherd-died-first case.
- **cgroup ownership guard.** The shepherd only `cgroup.kill`s and removes a
  cgroup directory it created itself; a pre-existing directory is attached to
  but never destroyed. `cgroup_path` must now sit under a `net_runner/`
  prefix and be under 256 bytes — over-length paths are rejected instead of
  silently truncated to a different cgroup. **Breaking** for callers passing
  an unprefixed path (they raise `ArgumentError`); 1.4.1 restores them with
  a deprecation warning. The `net_runner/` parent is not created by this
  release — pre-create `/sys/fs/cgroup/net_runner` or upgrade to 1.4.1
  ([#24](https://github.com/nyo16/net_runner/issues/24)).
- **Port FDs are CLOEXEC.** The shepherd marks fds 3/4 (the `:nouse_stdio`
  port channel) close-on-exec, so the child cannot inherit a handle to the
  BEAM.
- **Private UDS base directory, atomically.** The socket directory is created
  with a raw `mkdir(dir, 0700)` NIF (never observable with wider
  permissions), a pre-existing directory is never adopted, and the memoised
  path is re-verified (owner, mode, real directory) before every bind.
- **No FD leaks on spawn error paths.** FDs received via `SCM_RIGHTS` but not
  yet wrapped in NIF resources are closed on every failure path (new
  `nif_close_fd/1`), including the dup'd PTY write fd; `nif_create_fd`'s
  contract is now "on error the caller retains fd ownership", removing a
  latent double-close.
- **`io_resource_stop` marks the resource closed under its lock** before
  closing the fd, so the destructor can never close a recycled fd a second
  time.
- **No signalling after reap.** `kill/2` on an exited process returns
  `{:error, :not_running}`, and the `Watcher` stands down as soon as the exit
  status is delivered — a reused OS pid can never be signalled (found
  independently by two auditors as SEC-4/ARCH-M1).
- **`set_window_size/3` validates** rows/cols into `0..65535`
  (`{:error, :invalid_window_size}`), and `:stderr_tail_bytes` is capped at
  1 MiB.

### Added

- **`:env` option** (`run/2`, `stream!/2`, `NetRunner.Process.start/3`): a map of
  environment variables for the child; a binary value sets, `nil` unsets.
  PATH resolution happens before `:env` applies — pass absolute command
  paths when overriding `PATH`.
- **`stderr: :capture` for `run/2`** — returns the retained stderr tail as a
  third tuple element: `{output, exit_status, stderr}`.
- **`NetRunner.Error`** exception with the original reason in `:reason`;
  `stream!/2` raises it on spawn failure and mid-stream read errors instead
  of ad-hoc `RuntimeError`s.
- **`NetRunner.Process.shutdown/3`** — the single owner of the
  SIGTERM→await→SIGKILL escalation ladder, now used by `run/2`, `Stream`
  teardown and `Daemon.terminate/2`.

### Changed (potentially breaking for lax callers)

- **`run/2` now sets an owner monitor on its internal process**: a caller
  that dies mid-`run/2` tears down the child instead of leaking it (the
  Stream path already behaved this way).
- **`Daemon` stops on infrastructure failure too**: a crashed drain task or
  a dead stdin forwarder now stops the Daemon (`{:shutdown, :drain_crashed}`
  / `{:shutdown, :forwarder_down}`) instead of leaving a healthy-looking
  GenServer that silently stopped draining; `on_output` callbacks that
  *exit* (not just raise) are contained; and `Daemon` terminate explicitly
  stops its `NetRunner.Process` so `GenServer.stop(daemon)` leaks nothing.
- **`close_stdin/1` fails parked writers eagerly** with `{:error, :closed}`
  instead of leaving them parked until child exit.
- **`kill/3`** gained an optional call-timeout argument (default 5_000).
- **`run(cmd, pty: true, stderr: :capture)` raises `ArgumentError`** — PTY
  folds stderr into the master fd, so the captured tail would always be
  empty; rejecting beats silently returning `""`.
- **`:env` values travel as raw bytes** (`execve` semantics): non-UTF-8
  values no longer raise from inside spawn, and UTF-8 values are no longer
  transcoded to codepoints.
- **`Daemon` stops when its child exits**, with
  `{:shutdown, {:exit_status, n}}`, so `restart: :permanent` supervisors
  restart it; previously it lingered as a healthy-looking GenServer over a
  dead child. `Daemon` also traps exits so a supervisor shutdown runs the
  graceful SIGTERM→SIGKILL escalation.
- **Options are validated at every entry point** (`Keyword.validate!/2`):
  unknown or misplaced options (e.g. `:timeout` on the stream path) now raise
  `ArgumentError` instead of being silently ignored.
- **`run([])`/`stream!([])`** return `{:error, {:invalid_cmd, "empty
  command"}}` / raise `NetRunner.Error` instead of `FunctionClauseError`.
- **`:input` accepts any `Enumerable`** of iodata chunks (`File.stream!`,
  `Range`, function streams), not just binaries, lists and `%Stream{}`.
- **`NetRunner.Process.write/2` normalises iodata to a binary at the API boundary**;
  the NIF now accepts binaries only.
- **Stdin writes are bounded per scheduling slice**: a fast-draining child no
  longer keeps the write loop occupying the GenServer for the whole payload —
  `kill/2` and reads interleave; the write resumes from the mailbox.
- **Stats**: stderr bytes read by an external `read_stderr/2` caller now
  count in `bytes_err`, not `bytes_out`.
- The dead `:starting` state, `Pipe.owner`/`Pipe.type` fields and
  `Signal.resolve!/1` were removed.

---

The measurement-driven cycle:

### Fixed

- **`run/2` hung forever on `:input` larger than ~128 KiB.** `run_io/3` wrote
  the whole of `:input` to completion before the read loop started, so any
  filter command — `cat`, `gzip`, `jq` — filled its 64 KiB stdout pipe, blocked
  in `write(2)`, stopped draining stdin, and left us blocked filling a full
  stdin pipe. Neither side could move, and `run/2`'s default `:timeout` of
  `nil` means `:infinity`, so there was no escape. Measured: completed for
  input ≤ 131 072 bytes, hung indefinitely at ≥ 262 144. `stream!/2` was never
  affected — it has always written from a `Task`. The writer now runs
  concurrently with the reader in both entry points, sharing one
  implementation (`NetRunner.InputWriter`) so they cannot drift apart again.
  16 MiB through `cat`: `run/2` 1163 MB/s vs `stream!/2` 1130 MB/s.
  - `run/2`'s `:input` now accepts the same three shapes as `stream!/2` — a
    binary, a list of binaries, or a `Stream`. The docs previously advertised
    "binary or enumerable" while the code handled only binaries and lists.
- **`run/2` and `stream!/2` leaked a `NetRunner.Process` GenServer per call.**
  Neither hands the pid to the caller, so nothing could ever stop it; teardown
  relied on an owner monitor that only fires when the *caller* dies. A
  long-lived caller (a GenServer, a LiveView) accumulated one Process
  GenServer, one `Watcher`, a UDS socket and three pipe FDs per command, with
  no bound. Measured 100 leaked processes per 50 calls, now 0. New public
  `NetRunner.Process.stop/1`; the stream after-fun and every `run/2` exit path
  call it. This also resolves the teardown question 1.3.0 left open.
- **Exit status could be delayed up to 1 s on Linux with `--cgroup-path`.** The
  shepherd ran `cgroup_cleanup()` — which retries `rmdir` ten times with
  `usleep(100000)` between — *before* sending `MSG_CHILD_EXITED`, so a caller
  could wait a full second in `await_exit` for a status the shepherd already
  held in a local variable. The two calls are now swapped;
  nothing in `cgroup_cleanup` can change `child_status` or `uds_fd`. Ordering
  in `kill_child` is deliberately unchanged. **Not verified on Linux with a
  real cgroup** — this cycle was measured on macOS, where `cgroup_cleanup`
  returns immediately and the change is a no-op.

### Changed

- **Default read size is now 65 536, was 65 535.** One byte under pipe
  capacity leaves exactly one byte behind in a saturated pipe, and that byte
  costs a whole extra `GenServer.call` round trip. Measured on a 64 MiB stdout
  read: 1596–1826 chunks (572–802 of them ≤ 16 bytes) and 25–31 ms at 65 535,
  versus 1024 chunks (zero tiny) and 17–22 ms at 65 536 — +56–78% chunk count
  and +42% wall time for the one-byte shortfall. 65 536 is also the exact size
  of `nif_read`'s stack buffer, so it stays on the allocation-free fast path;
  see ADR-9. `Pipe.read/2`'s duplicate default was removed rather than
  updated. The win is macOS-shaped: Linux sets `F_SETPIPE_SZ` to 1 MiB, where
  the alignment argument is much weaker.
- **The stderr drain loop is bounded.** `consume_stderr/1` recursed inside
  `handle_info` for as long as the pipe kept producing. Now capped at 16 chunks
  (~1 MiB) per pass, resuming via a self-sent message, at a cost of one extra
  message per MiB. Honest scope: measured worst-case latency of a concurrent
  trivial `handle_call` under a 256 MB stderr flood was **279 µs**, not the
  "seconds of starvation" the unbounded recursion suggests — pipe capacity
  already caps what one burst can consume. It is now ~28 µs, at the idle jitter
  floor. Drain throughput is unchanged (928–969 MB/s).
- **`NetRunner.Daemon.write/2` no longer blocks the Daemon.** It called
  `NetRunner.Process.write/2` (an `:infinity` `GenServer.call`) from inside its
  own `handle_call`, so a child that stopped draining stdin wedged `os_pid/1`,
  `alive?/1` and — worst — the `Proc.alive?/1` in `terminate/2`, burning the
  supervisor's 5 000 ms shutdown budget before the SIGTERM/SIGKILL escalation
  could run. Writes are now forwarded through a single long-lived forwarder
  task, so the Daemon stays responsive, sequential writes from one caller
  stay ordered, and concurrent writers are serialised by the forwarder.
- **`Daemon` `on_output: :log` logs each drained chunk immediately.** A
  batch-across-reads scheme was tried during this cycle and reverted: a
  blocking read held already-drained bytes for as long as the child stayed
  quiet (log lines sitting unflushed for hours), and the OS pipe already
  coalesces bursts into large read chunks, so per-read `Logger` calls are
  bounded (~16/MiB at saturation). Custom `on_output` functions are
  unaffected and still see every chunk as it arrives.

### Performance

- `NetRunner.Stream` no longer polls the input writer with `Task.yield(writer,
  0)` on **every** stdout chunk. That is a selective `receive` with `after 0`,
  so its cost is O(mailbox length) per chunk: free for a bare consumer,
  pathological for a GenServer or LiveView with unrelated traffic in its
  mailbox. The writer is reaped once, in the after-fun.
- `append_stderr_tail/2`'s steady-state branch built `tail <> data` and then
  sliced it back down to the cap — ~2·cap + size bytes copied and a transient
  ~72 KiB refc binary per chunk. It now builds the result at exactly `cap` in
  one pass.
- The write and stderr-drain loops carry their byte and syscall counts as loop
  parameters and write state once on exit, instead of allocating a `Stats`
  struct and a state map per iteration (~16 iterations per 1 MiB write).

### Added

- `NetRunner.Process.stop/1` — stops the server, releasing its pipes, UDS
  socket and `Watcher` entry. Idempotent.
- `bench/` — the measurement harness, with `make bench`. Repo-only; it is not
  in the Hex package. Three of this cycle's findings are numbers rather than
  opinions only because it exists, and it demoted three static-analysis
  findings that reading the code had ranked high.

### Measured and deliberately not changed

- **Spawn latency (4.4–7.2 ms).** One `fork`+`exec` on this host costs 2532 µs
  (`System.cmd`) / 2655 µs (raw `Port`); NetRunner performs two by design and
  the second one *is* the zero-zombie guarantee, so ~5.3 ms is the floor.
  Everything addressable on the Elixir side sums to ~1% (`File.dir?/1` 35 µs,
  `:code.priv_dir` 5 µs, `Watcher.watch/2` 6.8 µs). Only shepherd pooling would
  move this, and that is a design project with real lifetime and security
  questions. See `docs/architecture.md`.
- **The per-child `Watcher` GenServer**, flagged as high-impact by static
  analysis, measures 6.8 µs; 128-way concurrent spawn runs at 846 µs/op with
  ~13% scheduler utilisation. Not a bottleneck.
- **`-flto` / `-O3`.** The NIF is a single translation unit, so `-O2` already
  inlines everything within it, and the hot path is `read(2)`/`write(2)`/
  `memcpy`. Build variance for no measurable win.

## [1.3.0] - 2026-07-28

Performance and correctness pass driven by measurement. Two defects dominated
every benchmark: all NIF I/O was routed through dirty IO schedulers, and the
exit status of any fast-exiting command was silently discarded. Numbers below
are medians on an Apple M1 Max (10 cores), OTP 29, default VM flags.

### Fixed

- **All NIF I/O moved off dirty IO schedulers** (`~280x` stdout throughput:
  6.3 -> ~650 MiB/s; `nif_is_os_pid_alive` 670 us -> 1.6 us per call). Every
  fd is `O_NONBLOCK` and readiness comes from `enif_select`, so no call in the
  NIF can block — the `ERL_NIF_DIRTY_JOB_IO_BOUND` flag bought nothing and cost
  a thread handoff on every call, twice per streamed chunk. See ADR-6 in
  `docs/decisions.md`; do not reintroduce it.
  - `nif_create_fd` now `fstat`s the fd and rejects anything that is not a
    FIFO, socket or character device (`{:error, :unsupported_fd_type}`). A
    regular file ignores `O_NONBLOCK` and would stall a scheduler, so the
    previously-implicit invariant is now enforced.
  - `nif_read`/`nif_write` report work via `enif_consume_timeslice`.
- **Exit status of fast-exiting commands was discarded** — `run(["/bin/echo",
  "hi"])` took 5.1 s and returned `137` instead of `0`. The UDS is a byte
  stream: for a child that exits before the BEAM's `recvmsg`, the `SCM_RIGHTS`
  iov byte, `MSG_CHILD_STARTED` and `MSG_CHILD_EXITED` coalesce into one
  11-byte read, and `extract_child_started/2` matched the first frame and threw
  the rest away. The tail is now carried in `State.uds_carry` and parsed by
  `Exec.parse_uds_message/1`. Same command is now ~7 ms and returns `0`.
- **The UDS was never watched** — nothing armed a `:socket` select, so the
  `{:"$socket", …, :select, …}` clause was dead code, `MSG_CHILD_EXITED` could
  only be read reactively after the shepherd `Port` died, and `MSG_ERROR`
  frames were invisible. The socket is now armed with a `:nowait` recv and
  re-armed after each frame. The 5 s `:force_exit_timeout` is demoted to a
  backstop and logs a warning when it fires.
- **`drain_uds_for_exit`'s blocking retry ladder removed** — up to 5 x 500 ms of
  blocking `:socket.recv` inside the GenServer, during which it answered no
  calls, serviced no readiness and drained no stderr. Replaced with a single
  non-blocking sweep.
- **A partially-completed write restarted from offset 0 on every readiness
  event** — `retry_write_loop/4` advanced through the payload internally but
  never wrote the remaining bytes back to the parked operation, so each
  `:ready_output` re-sent the payload from the beginning. The child received the
  same bytes over and over and the write never completed. Latent before this
  release and only reachable at particular pipe capacities; enlarging the pipes
  (below) exposed it as a hang, observed as **5.8 GB written for a 100 KB
  payload** across 707,801 writes. `Operations.update_context/3` now persists
  the remainder.
- **`arm_uds/1` could spin on a zero-byte read** — a peer at EOF is permanently
  readable, so recursing on `{:ok, <<>>}` would loop the GenServer forever and
  starve every parked caller. Only a non-empty read now earns another pass, and
  partial data delivered alongside a `:select` or an error tuple is retained
  instead of dropped.
- **`finish_exit/2` could truncate buffered output** — now that the exit status
  arrives as soon as the shepherd sends it, it can land while the child's output
  is still in the pipe. Parked readers were failed with
  `{:error, :process_exited}`, which `NetRunner.Stream` treats as a normal end
  of stream, silently losing data. Parked reads are now served from the pipe
  first; only what cannot be satisfied is failed.
- **Spawn latency recovered** (152 ms -> ~3 ms median): the per-spawn `0700`
  socket directory added `mkdir`, `chmod` and `rmdir` file syscalls to every
  spawn. The directory is now created once per VM, with the same traversal
  barrier.
- **`NetRunner.Daemon` drain loop leaked stack without bound** — `rescue`/
  `catch` clauses on `drain_loop/3` wrapped the body in a `try`, taking the
  recursive call out of tail position and retaining a frame per chunk
  (~64 KB/s of stack per drain task, two tasks per Daemon). The defensive
  handling moved into a `safe_read/2` helper.
- **`Daemon.terminate/2`'s SIGKILL escalation was unreachable** — the 5 s
  `await_exit` grace equalled the `use GenServer` shutdown budget, so the
  supervisor brutal-killed the Daemon first. Additionally `await_exit/2` is a
  `GenServer.call`, so exhausting the grace *exited* the caller and unwound
  past the escalation. Grace split into 3 s + 1 s with an exit-trapping wrapper.
- **Early-terminated streams stalled 5 s** — `stream!(~w(yes)) |> Enum.take(1)`
  waited out the full graceful-exit grace for a child that ignores stdin
  closure. Natural EOF and consumer-halt are now distinguished; a halt
  escalates immediately.
- **`:owner` monitored the wrong process** — it captured whoever *built* the
  stream, so building in one process and consuming in another SIGKILLed the
  child mid-consumption. `NetRunner.Process.set_owner/2` re-registers from the
  consumer.
- **`append_stderr_tail/2` copied and pinned more than the cap** — `tail <>
  data` then `binary_part/3` copied up to 8 KiB per chunk (~129x amplification
  on line-buffered stderr), discarded the whole concat whenever the chunk
  already exceeded the cap, and returned a sub-binary pinning its ~72 KiB
  parent. Now slices without concatenating when possible and copies to release
  the parent.
- **`:ready_input` ignored which fd fired** — every stdout chunk also issued a
  wasted `read(2)` plus `enif_select` re-arm on stderr. The select message's
  resource is now matched against the pipes.
- **Parked-caller monitors are refcounted per caller pid** — a streaming
  consumer parks once per chunk, so a `Process.monitor`/`demonitor` pair per
  operation was a per-chunk cost. `pop_by_monitor/2` now reclaims all of a dead
  caller's operations at once.
- **`enif_monitor_process` and `enif_select(STOP)` failures are no longer
  swallowed** — a resource whose select relation is never dissolved is never
  destructed, so a silently-failed monitor meant a permanently leaked fd.
  Surfaced as `{:error, :monitor_failed}` / `{:error, :select_failed}`.
- **Shepherd: `kill_child` no longer polls `waitpid` with `usleep(100000)`** —
  a child dying 1 ms after SIGTERM cost up to 100 ms, twice. Now waits on the
  existing SIGCHLD self-pipe with `poll()` against a `CLOCK_MONOTONIC`
  deadline.
- **Shepherd: `SIGPIPE` is ignored** so a write to a departed BEAM returns
  `EPIPE` instead of killing the shepherd and orphaning the child. The default
  disposition is restored in the child before `execvp`, since `SIG_IGN`
  survives exec.
- **Shepherd: pipe buffers grown to 1 MiB on Linux** (`F_SETPIPE_SZ`,
  best-effort), cutting readiness round trips per MiB by ~16x.

### Changed

- `-fvisibility=hidden` for the NIF; only `nif_init` needs to be exported.
- Removed `NetRunner.Stream.AbnormalExit`, which was defined but never raised.
  Streams do not surface non-zero child exit statuses; the module implied
  otherwise.

### Added

- `NetRunner.Process.set_owner/2` — re-register the process whose death tears
  the OS process down. Replaces the previous monitor rather than stacking.
- `NetRunner.Process.Exec.parse_uds_message/1` — pure framing parser for the
  shepherd protocol, with tests for coalesced, truncated and unknown frames.
- Regression tests: `test/exit_status_test.exs` (coalesced-frame exit status,
  framing, `set_owner/2` semantics) and `test/teardown_test.exs` (drain-task
  stack bound, Daemon shutdown budget, early-halted stream teardown, fd-type
  guard).

## [1.2.2] - 2026-06-28

Bounded the stderr buffer and made `Daemon` stderr handling deterministic.

### Added

- **`NetRunner.Process.stderr_tail/1`** — returns the retained tail of consumed
  stderr, with a `:stderr_tail_bytes` option (default 8 KB) controlling how
  much is kept. Useful for diagnosing why a command failed.

### Fixed

- **Unbounded `stderr_buffer` growth in `:consume` mode** — stderr was drained
  to keep the child from blocking on a full pipe, but every chunk was retained
  for the life of the process. Retention is now capped at
  `:stderr_tail_bytes`; a cap of 0 drains and drops. Stats still count every
  byte.
- **Lost initial stderr chunk in `:consume` mode**
  — `kick_stderr_read` in `init/1` sent `{:stderr_data, data}` to
  `self()` but no `handle_info/2` clause matched, so the first (and
  often only) chunk of stderr for fast-exiting processes was silently
  dropped. The missing handler now appends to the stderr buffer and
  drains any remainder.
- **`Daemon` stderr interleaving** — the Daemon now forces
  `stderr: :disabled` on its child process so its own drain task is the sole
  reader, instead of racing the process's internal consumer for chunks.

## [1.2.1] - 2026-06-06

Follow-up review pass: stderr API surface, UDS permissions, signal
validation, and Daemon drain isolation.

### Fixed

- **UDS socket permissions** — the socket lived directly in the
  world-traversable tmp dir, so a same-host attacker who won the accept race
  against the real shepherd would receive the child's pipe FDs via
  `SCM_RIGHTS`. It now lives inside a per-spawn `0700` directory, reducing the
  threat to same-uid processes.
- **`write_loop` spin on `{:ok, 0}`** — if the kernel ever returned
  0 bytes on a non-empty write, the GenServer would recurse forever.
  The NIF now maps a zero-byte write on a non-empty buffer to
  `:eagain` and registers `enif_select` for write readiness.
- **`nif_kill` signal range** — signals outside POSIX `1..31` are rejected in
  the NIF as well as in `Signal.resolve`, mirroring `shepherd.c`'s `CMD_KILL`
  validation and bounding the blast radius of a stray call.
- **`:stderr` option validation** — reject anything other than `:consume` or
  `:disabled` at the spawn boundary rather than silently ignoring it.
- **O(1) demonitor for parked callers** — `Operations` gained an
  `op_monitors` reverse index so popping a parked operation no longer scans
  the monitor map.
- **Daemon drain isolation** — drain tasks moved to
  `Task.Supervisor.async_nolink/2` under a new `NetRunner.TaskSupervisor`, so
  a drain-task crash cannot take the Daemon down through a linked task.

## [1.2.0] - 2026-04-17

### Fixed

- **`read_uds_message` race** — replaced the `:peek` + full-recv
  pattern (which could time out if the payload arrived a moment
  after the opcode) with an opcode-first read flow and longer
  timeouts.
- **Exit status lost on a slow UDS** — on slow CI runners (notably macOS) the
  socket buffer could trail the shepherd `Port`'s `{:exit_status, _}`
  notification, so the real status was missed. `drain_uds_for_exit/2` retries
  the read instead of falling straight through to the forced timeout.

## [1.1.2] - 2026-04-17

Focused code-review pass across the NIF, shepherd, and Elixir layers.
Correctness-first: closes two real-world race/leak bugs, hardens the
post-fork child window, and adds an AddressSanitizer + UBSan CI job.

### Fixed

- **FD leak in `nif_create_fd`** when `enif_mutex_create` failed
  — the destructor previously gated `close(fd)` on a non-NULL lock,
  so a failed mutex allocation leaked the file descriptor and armed
  a NULL-deref in any later `nif_close`. The mutex result is checked
  and the dtor now closes the fd unconditionally.
- **Use-after-close race in NIF read/write vs. close/down**
  — `nif_read`/`nif_write` copied `res->fd` under the mutex and
  released the lock before the syscall; a concurrent `nif_close` or
  owner-death callback could close the fd before the syscall ran,
  letting the read/write target a recycled fd. The mutex is now held
  across the syscall and the subsequent `enif_select` registration;
  the actual `close()` is deferred to the `io_resource_stop` callback
  so BEAM can drain pending selects before the fd is released.
- **Shepherd UDS command framing** — the event loop parsed only
  `buf[0]`, discarding any coalesced or tail commands (e.g.
  `CMD_CLOSE_STDIN` followed immediately by `CMD_KILL`). Frames are
  now length-dispatched per opcode with a carry-over buffer across
  `poll()` iterations.
- **Post-fork child stdio and signal safety** — replaced `fprintf` /
  `strerror` in the post-fork / pre-exec window with a `write(2)`-
  based `child_fail()` helper (async-signal-safe). Every `dup2`,
  `setsid`, and `TIOCSCTTY` return is now checked; on failure the
  child exits 127 with a diagnostic instead of running with broken
  stdio.
- **`waitpid` after SIGKILL** — replaced the unbounded
  `waitpid(child_pid, NULL, 0)` with a bounded WNOHANG loop
  (~3 s cap) so the shepherd cannot hang on a child stuck in
  uninterruptible kernel sleep (D-state).
- **SIGCHLD reap loop** — reap all pending children per SIGCHLD
  (`while waitpid(-1, ..., WNOHANG) > 0`) so a coalesced signal
  never leaks zombies.
- **Cgroup / UDS path hardening** — validate every `snprintf` return,
  reject too-long UDS paths, set `FD_CLOEXEC` on the PTY master,
  treat user-requested cgroup setup failure as fatal, and replace
  the fixed 100 ms `usleep` in `cgroup_cleanup` with a bounded
  polling `rmdir`.
- **`Stream` consumer crash cleanup** — `Stream.resource`'s `after`
  callback is only run on normal termination. A consumer crash
  orphaned the `NetRunner.Process` GenServer and its OS child.
  `NetRunner.Process.start/3` now accepts an `:owner` option that
  monitors the caller; `NetRunner.Stream.stream/3` passes `self()`,
  so a consumer crash SIGKILLs the OS process and stops the
  GenServer.
- **Watcher blocking on `Process.sleep`** — the 5 s sleep in
  `handle_info/2` wedged the Watcher unresponsive (including to
  supervisor shutdown). Replaced with `Process.send_after/3` and a
  new `:escalate_to_sigkill` handler.
- **Parked-caller tracking in `Operations`** — callers parked on
  EAGAIN are now `Process.monitor/1`-ed; dead callers are pruned on
  `:DOWN` instead of lingering in the pending map until process
  exit.
- **`cmd` / `args` validation** — reject non-binary, empty, or
  NUL-containing cmd and args at the spawn boundary. Passing NUL
  bytes through `Port.open`'s `args:` is undefined on the C side.
- **`NetRunner.run/2` error surface** — previously pattern-matched
  `{:ok, pid}` from `Proc.start`, raising `MatchError` when
  validation failed. Now returns `{:error, reason}` cleanly.
- **`File.rm` cleanup of UDS socket** — tolerate `:enoent`
  (shepherd may have unlinked), propagate other errors.
- **`Signal.resolve` integer range** — integer signals outside
  POSIX `1..31` now return `{:error, :unknown_signal}` instead of
  being forwarded to `kill(2)`.
- **`Signal` single source of truth** — `Signal.resolve` delegates
  to the NIF for known-atom lookup instead of maintaining a duplicate
  allow-list that drifted from the C side.
- **Daemon drain resilience** — drain-task crashes used to match a
  catch-all `:DOWN` handler and silently stop draining; the pipe
  then filled until the child blocked. Narrowed to recognised refs
  with a warning log; `drain_loop` wrapped in `try/rescue/catch` so
  a reader or logger exception cannot take the daemon down through
  the linked Task.
- **`terminate/2`** explicitly closes the shepherd `Port` after the
  UDS socket for deterministic teardown order.

### Added

- **AddressSanitizer + UBSan** — opt-in build via `SANITIZE=1 make all`
  or `make asan`. New CI job (`sanitizers`) rebuilds the NIF and
  shepherd with `-fsanitize=address,undefined`, preloads `libasan`,
  and runs the full `mix test`. The publish job depends on it.
- **Stale UDS socket sweep** in `test/test_helper.exs` (before and
  after the suite) — stops accumulation from test crashes before
  `cleanup_listener/2` runs.
- **Regression tests** for: NUL-byte validation in `cmd` and `args`,
  `Signal.resolve` range + type handling, `:owner` monitor SIGKILL
  path, stderr-only fast-exit stats, binary-with-NUL round-trip, and
  `NetRunner.run` / `NetRunner.stream` returning validation errors
  cleanly.

## [1.1.0] - 2026-03-21

### Added

- **Command DSL** — `NetRunner.Command` for reusable command templates, with
  `defcommand` for compile-time definitions. `NetRunner.run/2` and
  `NetRunner.stream/2` accept a `%NetRunner.Command{}` in place of a
  `[cmd | args]` list.

## [1.0.4] - 2026-03-01

### Fixed

- Publish pipeline ran with the wrong `MIX_ENV`, so `ex_doc` was unavailable
  when building docs for Hex.

## [1.0.1] - 2026-03-01

### Fixed

- Security hardening and file-descriptor leak fixes across the NIF and
  shepherd.

## [1.0.0] - 2026-02-26

Initial release.

### Core

- `NetRunner.run/2` — run a command and collect output as `{output, exit_status}`
- `NetRunner.stream!/2` / `NetRunner.stream/2` — lazy streaming I/O with backpressure
- `NetRunner.Process` — GenServer with full lifecycle control: `start/3`, `read/2`, `write/2`, `close_stdin/1`, `kill/2`, `await_exit/2`, `os_pid/1`, `alive?/1`

### Shepherd Binary (C)

- Persistent watchdog process that stays alive for the child's lifetime
- Detects BEAM death via UDS `POLLHUP` — guarantees child cleanup even under `SIGKILL`
- FD passing via `SCM_RIGHTS` over Unix domain sockets
- `poll()` event loop with self-pipe trick for `SIGCHLD` handling
- Process group kills: `setpgid(0,0)` + `kill(-pgid, sig)` catches grandchildren
- Configurable SIGTERM → SIGKILL escalation timeout (`--kill-timeout`)

### NIF I/O

- `enif_select` integration with BEAM's epoll/kqueue for async I/O
- All NIF functions on dirty IO schedulers
- Demand-driven backpressure via OS pipe buffers + `EAGAIN` + enif_select
- Resource-based FD management with destructor/stop/down callbacks

### Zombie Prevention (3 layers)

- **Shepherd** — detects BEAM crash via UDS POLLHUP, kills child process group
- **Watcher** — detects GenServer crash via `Process.monitor`, kills child via NIF
- **NIF resource destructor** — closes FDs on GC, child sees broken pipe

### PTY Support

- `pty: true` option for pseudo-terminal emulation
- `openpty()` with `setsid()` + `TIOCSCTTY` for controlling terminal
- `set_window_size/3` via `ioctl(TIOCSWINSZ)`
- Single bidirectional master FD, duped for independent stdin/stdout NIF resources
- Platform support: `<util.h>` on macOS, `<pty.h>` on Linux

### cgroup Support (Linux)

- `:cgroup_path` option for cgroup v2 resource isolation
- Creates cgroup directory, moves child to `cgroup.procs`
- Cleanup via `cgroup.kill` + `rmdir` on process exit
- No-op on macOS/BSD

### Daemon Mode

- `NetRunner.Daemon` — supervised long-running process for supervision trees
- Auto-drains stdout/stderr to prevent pipe blocking
- Output handling: `:discard` (default), `:log`, or custom `fun/1` callback
- Graceful shutdown: SIGTERM → 5s wait → SIGKILL

### Stats

- `NetRunner.Process.stats/1` — per-process I/O statistics
- Tracks: `bytes_in`, `bytes_out`, `bytes_err`, `read_count`, `write_count`, `duration_ms`, `exit_status`
- Zero-cost integer counters in GenServer state

### Safety

- Timeout enforcement on `run/2` via `:timeout` option
- Output size limits via `:max_output_size` option
- Platform support: macOS (Darwin) and Linux

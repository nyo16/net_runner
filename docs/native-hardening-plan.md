# NetRunner native hardening after 1.7.0

Base: `master` at `d14dc36`. Goal: close observed public API failures first; separate changes to resource ownership and the shepherd protocol from API fixes. An open contributor PR (#15) concerns kill routing: do not copy or replace it. Coordinate overlapping proposals before implementation.

## 1. High-level stderr and run limits (first implementation PR)

- [ ] Translate pipe-mode `stderr: :disabled` into drain-and-discard for `run/2`, `stream/2` and `stream!/2`. Preserve low-level `Process` manual reads and the Daemon’s stderr forwarder; do not flatten PTY output into a separate channel. Validate supplied tail settings even when no bytes are retained.
- [ ] Validate `timeout` and `max_output_size` in the caller before spawning. Support `nil` and explicit `:infinity` for no timeout; keep zero output cap meaningful. Guarantee cleanup after a successful spawn on exception. Document precisely when the timeout starts rather than implying spawn/argument preparation obeys it.
- [ ] Regressions: finite stderr above pipe capacity with `run` and streamed enumeration; compare stdout and status, keep capture/manual stderr intact; explicit infinite timeout; invalid limits before command side effects; zero caps, empty output and truncated output. Run affected wrapper/caller tests on macOS and Linux.

## 2. Crash-safe native ownership (separate protocol change)

- [ ] Establish cgroup identity and cleanup ownership at creation in a coordinator that survives setup failure. Avoid reopening a replacement path for destructive operations. Cover failure before handoff, immediate exit, sequential path reuse, and preserving a successor's leaf. Do not weaken fail-closed semantics or delete a pre-existing leaf.
- [ ] Eliminate the unowned SCM_RIGHTS interval: receive into native resource ownership before yielding to the BEAM. Document who closes each FD at each failure boundary, including PTY duplication and optional pidfd. Test receiver death at ownership transitions without relying on sleeps.
- [ ] Reconcile ADR-15's no-side-effects guarantee with BEAM-side handoff failure. Decide whether to add acknowledgment after successful adoption or narrow the guarantee; document retry implications. Do not assume a successful send is receipt.
- [ ] Make cgroup subdirectory traversal work for long paths and raw filesystem names without crossing the owned hierarchy.

## 3. Shepherd lifecycle and BEAM finalization

- [ ] In final teardown signal the unreaped leader unconditionally on SIGKILL as well as the group; retain graceful TERM semantics. Check relationship with third-party PR #15 before editing.
- [ ] On port EOF, drain already-queued UDS controls with a bounded nonblocking policy; verify earlier kill commands are not replaced by TERM. Fail startup if either self-pipe end cannot be configured nonblocking.
- [ ] Cancel timed-out exit waiters even when callers remain alive. Commit initial stderr bytes in order; delay final replies until buffered diagnostics are accounted for without blocking forever on inherited writers. Reject or normalize explicit nil for test-hook budgets.

## 4. Performance and verification gates

- [ ] Keep hot pipe I/O on normal schedulers. Isolate potentially blocking temp-directory creation on dirty I/O; skip redundant FD_CLOEXEC setter only when already set. Measure startup and bulk I/O separately before claiming improvements.
- [ ] Run focused ExUnit, strict native compilation, and Linux sanitizer tests. Exercise cgroup v2 with positive-path downgrade treated as failure and pidfds required, using a disposable delegated hierarchy. Include both pipe and PTY teardown and check absence of leftover test cgroups. Record platform and exclusions; a green smoke is not proof a race is closed.

#!/usr/bin/env python3
"""Formal explicit-state (BFS) model checker for Kolmogor concurrent lifecycles.

Exhaustively explores every reachable state and adversarial interleaving of:
  1. CodexAppServerRuntime.Core + SelectableCodexRuntime shutdown/coalescing/cancellation
  2. RemoteWorkspaceTransport (Import & Queue) URLSession + delegate + deinit lifecycle
  3. ComputaAppDelegate NSApplication termination + 10s watchdog reply-once contract

Checks both safety invariants (across every reachable state) and deadlock/liveness
termination (every non-terminal state can reach a clean terminal state).
"""
from __future__ import annotations

from collections import deque
from dataclasses import dataclass
import sys
from typing import Callable, Iterable, Tuple, TypeVar

S = TypeVar("S")


@dataclass(frozen=True)
class ModelResult:
    name: str
    states_explored: int
    transitions_explored: int
    violation: str | None
    counterexample: tuple[tuple[str, object], ...]


def bfs_verify(
    name: str,
    initial: S,
    step: Callable[[S], Iterable[tuple[str, S]]],
    invariant: Callable[[S], str | None],
    is_terminal: Callable[[S], bool],
) -> ModelResult:
    """Exhaustive BFS exploration checking `invariant` on every state and reachability of a terminal state."""
    visited: dict[S, tuple[S | None, str | None]] = {initial: (None, None)}
    queue: deque[S] = deque([initial])
    edges: dict[S, list[S]] = {}
    transitions = 0

    def trace_for(state: S) -> tuple[tuple[str, object], ...]:
        path: list[tuple[str, object]] = []
        cur: S | None = state
        while cur is not None:
            prev, act = visited[cur]
            path.append((act or "<init>", cur))
            cur = prev
        path.reverse()
        return tuple(path)

    while queue:
        s = queue.popleft()
        err = invariant(s)
        if err is not None:
            return ModelResult(name, len(visited), transitions, err, trace_for(s))
        succs: list[S] = []
        for action, nxt in step(s):
            transitions += 1
            succs.append(nxt)
            if nxt not in visited:
                visited[nxt] = (s, action)
                queue.append(nxt)
        edges[s] = succs

    # Reverse reachability check: every reachable state must be able to reach a terminal state
    # (catches deadlocks, livelock traps, and permanent retain cycles).
    rev: dict[S, list[S]] = {s: [] for s in visited}
    for s, succs in edges.items():
        for nxt in succs:
            rev[nxt].append(s)

    can_terminate: set[S] = {s for s in visited if is_terminal(s)}
    rqueue: deque[S] = deque(can_terminate)
    while rqueue:
        cur = rqueue.popleft()
        for prev in rev[cur]:
            if prev not in can_terminate:
                can_terminate.add(prev)
                rqueue.append(prev)

    for s in visited:
        if s not in can_terminate:
            return ModelResult(
                name,
                len(visited),
                transitions,
                "Liveness/termination violation: reachable state cannot reach any clean terminal state",
                trace_for(s),
            )

    return ModelResult(name, len(visited), transitions, None, ())


# ---------------------------------------------------------------------------
# Model 1: CodexAppServerRuntime.Core + SelectableCodexRuntime shutdown
# ---------------------------------------------------------------------------
# State:
#   server: "running" | "failed" | "stopped"
#   shutdown_phase: "idle" | "preparing" | "finishing" | "done"
#   finish_count: int (number of times finishShutdown ran)
#   waiters: int (0..2 concurrent shutdown callers awaiting shutdownTask)
#   cancelled_waiters: int (0..2 callers whose outer Task was cancelled)
#   report_issues: None | "empty" | "nonempty"
#   report_turns_valid: None | True | False  (False models LLVM DSE dropping @out.interruptedTurns)
#   late_output_accepted_after_shutdown: bool
RuntimeState = Tuple[str, str, int, int, int, object, object, bool]


def check_runtime_shutdown_model(inject_dse_bug: bool = False, inject_no_coalesce_bug: bool = False) -> ModelResult:
    init: RuntimeState = ("running", "idle", 0, 0, 0, None, None, False)

    def step(s: RuntimeState):
        server, phase, finish_n, waiters, cancelled, issues, turns_valid, late_ok = s

        # External shutdown() caller arrives (up to 2 concurrent callers)
        if waiters + cancelled < 2:
            if phase == "idle":
                yield ("shutdown_start", (server, "preparing", finish_n, waiters + 1, cancelled, issues, turns_valid, late_ok))
            elif phase in ("preparing", "finishing"):
                if inject_no_coalesce_bug:
                    # Buggy model: second caller starts an independent finish instead of coalescing
                    yield ("shutdown_uncoalesced", ("stopped", "finishing", finish_n + 1, waiters + 1, cancelled, issues, turns_valid, late_ok))
                else:
                    yield ("shutdown_coalesce", (server, phase, finish_n, waiters + 1, cancelled, issues, turns_valid, late_ok))
            elif phase == "done":
                # Idempotent re-entry returns cached report without re-running finishShutdown
                yield ("shutdown_idempotent", (server, "done", finish_n, waiters, cancelled, issues, turns_valid, late_ok))

        # A waiting caller cancels its outer Task; unstructured shutdownTask MUST continue uninterrupted
        if waiters > 0 and phase in ("preparing", "finishing"):
            yield ("caller_cancel", (server, phase, finish_n, waiters - 1, cancelled + 1, issues, turns_valid, late_ok))

        # Background server failure can race with preparing
        if server == "running" and phase in ("idle", "preparing"):
            yield ("server_crash", ("failed", phase, finish_n, waiters, cancelled, issues, turns_valid, late_ok))

        # Step 1 -> Step 2: prepareCommandShutdown completes -> isShuttingDown=true, serverFailed, finishShutdown begins
        if phase == "preparing":
            yield ("begin_finish", ("stopped", "finishing", finish_n + 1, waiters, cancelled, issues, turns_valid, late_ok))

        # Step 2 -> Done: finishShutdown returns either empty issues or non-empty issues (e.g., grounder failure)
        if phase == "finishing":
            yield ("finish_clean", ("stopped", "done", finish_n, 0, 0, "empty", True, late_ok))
            # Under the historical LLVM DSE bug, non-empty issues skipped writing @out.interruptedTurns (NULL -> SIGSEGV)
            turns_ok = not inject_dse_bug
            yield ("finish_with_issues", ("stopped", "done", finish_n, 0, 0, "nonempty", turns_ok, late_ok))

        # Late pipe output arrives from child process; must be ignored once isShuttingDown (finishing/done)
        if phase in ("finishing", "done"):
            accepted = server == "running"
            yield ("late_pipe_output", (server, phase, finish_n, waiters, cancelled, issues, turns_valid, late_ok or accepted))

    def invariant(s: RuntimeState) -> str | None:
        server, phase, finish_n, waiters, cancelled, issues, turns_valid, late_ok = s
        if finish_n > 1:
            return f"SingleFinishExecution violated: finishShutdown executed {finish_n} times"
        if phase == "done" and turns_valid is not True:
            return f"ValidReportRepresentation violated: interruptedTurns uninitialized/NULL when issues={issues}"
        if phase == "done" and server != "stopped":
            return f"NoActiveProcessAfterTerminalShutdown violated: server={server}"
        if late_ok:
            return "Late pipe output was accepted after shutdown started"
        return None

    def is_terminal(s: RuntimeState) -> bool:
        server, phase, finish_n, waiters, cancelled, issues, turns_valid, late_ok = s
        return phase == "done" and server == "stopped" and waiters == 0 and cancelled == 0 and turns_valid is True

    return bfs_verify("CodexAppServerRuntimeShutdown", init, step, invariant, is_terminal)


# ---------------------------------------------------------------------------
# Model 2: RemoteWorkspaceTransport (Import & Queue) URLSession & deinit
# ---------------------------------------------------------------------------
# State:
#   ext_refs: int (0..2 external strong references to transport)
#   delegate_holds_self: bool (True if URLSession retains self as delegate)
#   session: "nil" | "active" | "invalidating" | "invalidated"
#   session_creates: int (number of URLSession instances created)
#   deinit_started: bool
#   deallocated: bool
#   cf_callback_pending: bool (didBecomeInvalidWithError: queued on com.apple.NSURLSession-work)
#   resurrected: bool
#   uaf: bool
TransportState = Tuple[int, bool, str, int, bool, bool, bool, bool, bool]


def check_transport_lifecycle_model(
    inject_lazy_deinit_bug: bool = False,
    inject_self_delegate_bug: bool = False,
    inject_unsync_race_bug: bool = False,
) -> ModelResult:
    init: TransportState = (1, False, "nil", 0, False, False, False, False, False)

    def step(s: TransportState):
        ext_refs, del_self, sess, creates, deinit_s, dealloc, cf_cb, res, uaf = s

        # Clone/drop external reference while transport is alive
        if not deinit_s and ext_refs == 1:
            yield ("retain_ext", (2, del_self, sess, creates, deinit_s, dealloc, cf_cb, res, uaf))
        if not deinit_s and ext_refs > 0:
            new_ext = ext_refs - 1
            if new_ext == 0 and not del_self:
                # Last strong reference dropped -> enter deinit
                yield ("drop_last_ref_enter_deinit", (0, del_self, sess, creates, True, dealloc, cf_cb, res, uaf))
            else:
                # Either another ext ref exists OR delegate cycle keeps transport alive forever!
                yield ("drop_ext_ref", (new_ext, del_self, sess, creates, deinit_s, dealloc, cf_cb, res, uaf))

        # Request accesses activeSession() while external ref exists
        if not deinit_s and ext_refs > 0:
            if sess == "nil":
                new_del_self = inject_self_delegate_bug
                yield ("create_session", (ext_refs, new_del_self, "active", creates + 1, deinit_s, dealloc, cf_cb, res, uaf))
            elif inject_unsync_race_bug and ext_refs == 2 and creates == 1:
                # Two racing threads without NSLock both construct URLSession
                yield ("unsync_double_create", (ext_refs, del_self, "active", creates + 1, deinit_s, dealloc, cf_cb, res, uaf))

        # Inside deinit (ext_refs == 0, deinit_started == True, not yet deallocated)
        if deinit_s and not dealloc:
            if sess == "nil":
                if inject_lazy_deinit_bug:
                    # Accessing `lazy var session` inside deinit constructs a URLSession with refcount-0 `self`!
                    yield (
                        "deinit_lazy_resurrect",
                        (0, inject_self_delegate_bug, "invalidating", creates + 1, True, True, True, True, uaf),
                    )
                else:
                    # Safe: `_session` is nil -> do nothing, finish deallocation cleanly
                    yield ("deinit_noop_nil", (0, False, "nil", creates, True, True, cf_cb, res, uaf))
            elif sess == "active":
                # Safe: invalidate existing session (dedicated helper delegate owns callback, NOT self)
                yield ("deinit_invalidate", (0, del_self, "invalidating", creates, True, True, True, res, uaf))

        # CFNetwork background queue delivers didBecomeInvalidWithError:
        if cf_cb:
            # If delegate was `self` and `self` was already deallocated -> USE-AFTER-FREE!
            uaf_hit = uaf or (dealloc and (del_self or res))
            yield ("cfnetwork_did_become_invalid", (ext_refs, False, "invalidated", creates, deinit_s, dealloc, False, res, uaf_hit))

    def invariant(s: TransportState) -> str | None:
        ext_refs, del_self, sess, creates, deinit_s, dealloc, cf_cb, res, uaf = s
        if res:
            return "NoDeinitResurrection violated: URLSession lazily constructed inside deinit"
        if uaf:
            return "NoUseAfterFreeOnCFNetworkQueue violated: CFNetwork retained deallocated transport delegate"
        if creates > 1:
            return f"SingleSessionInitialization violated: created {creates} URLSessions"
        return None

    def is_terminal(s: TransportState) -> bool:
        ext_refs, del_self, sess, creates, deinit_s, dealloc, cf_cb, res, uaf = s
        return dealloc and not cf_cb and sess in ("nil", "invalidated") and not del_self

    return bfs_verify("RemoteWorkspaceTransportLifecycle", init, step, invariant, is_terminal)


# ---------------------------------------------------------------------------
# Model 3: ComputaAppDelegate NSApplication termination + watchdog contract
# ---------------------------------------------------------------------------
# State:
#   term_started: bool
#   shutdown_done: bool
#   watchdog_fired: bool
#   watchdog_cancelled: bool
#   reply_count: int
AppTermState = Tuple[bool, bool, bool, bool, int]


def check_app_termination_model(inject_missing_guard_bug: bool = False) -> ModelResult:
    init: AppTermState = (False, False, False, False, 0)

    def step(s: AppTermState):
        started, sd_done, wd_fired, wd_cancel, replies = s

        # Quit Apple Event arrives (can even arrive twice while terminating!)
        if not started:
            yield ("should_terminate_first", (True, sd_done, wd_fired, wd_cancel, replies))
        elif replies == 0:
            # Duplicate Quit event while in .terminateLater -> guarded by !terminationStarted
            yield ("should_terminate_duplicate", (True, sd_done, wd_fired, wd_cancel, replies))

        # Async shutdownRuntime() completes
        if started and not sd_done:
            if inject_missing_guard_bug or replies == 0:
                yield ("shutdown_completes_reply", (True, True, wd_fired, True, replies + 1))
            else:
                yield ("shutdown_completes_already_replied", (True, True, wd_fired, wd_cancel, replies))

        # 10s watchdog expires if not cancelled
        if started and not wd_fired and not wd_cancel:
            if inject_missing_guard_bug or replies == 0:
                yield ("watchdog_expires_reply", (True, sd_done, True, True, replies + 1))
            else:
                yield ("watchdog_expires_already_replied", (True, sd_done, True, wd_cancel, replies))

    def invariant(s: AppTermState) -> str | None:
        _, _, _, _, replies = s
        if replies > 1:
            return f"ReplyOnce violated: reply(toApplicationShouldTerminate:) invoked {replies} times"
        return None

    def is_terminal(s: AppTermState) -> bool:
        started, _, _, wd_cancel, replies = s
        return started and replies == 1 and wd_cancel

    return bfs_verify("AppDelegateTerminationContract", init, step, invariant, is_terminal)


def run_all_models() -> list[ModelResult]:
    return [
        check_runtime_shutdown_model(),
        check_transport_lifecycle_model(),
        check_app_termination_model(),
    ]


def main() -> int:
    results = run_all_models()
    failed = False
    for r in results:
        if r.violation is None:
            print(
                f"    PASS {r.name}: {r.states_explored} reachable states, "
                f"{r.transitions_explored} transitions, 0 invariant/liveness violations"
            )
        else:
            failed = True
            print(f"    FAIL {r.name}: {r.violation}")
            for act, st in r.counterexample:
                print(f"      -> {act}: {st}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

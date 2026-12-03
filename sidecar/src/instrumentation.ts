/**
 * Next.js instrumentation hook — runs once when the server process boots.
 *
 * Wires the self-wakeup scheduler (ADR-0031): injects the turn-dispatch
 * handler into the runtime scheduler (keeping the dependency direction
 * app → runtime) and re-arms any wakeups that were persisted before the
 * last shutdown. Past-due wakeups fire once; >24 h-stale are dropped.
 */
export async function register(): Promise<void> {
  // Only the Node.js server runtime has a filesystem + long-lived process;
  // the edge runtime can't host timers or read the data dir.
  if (process.env.NEXT_RUNTIME !== "nodejs") return;

  // First: once the app's pipe closes, a write error on stdout/stderr must
  // not become an uncaught exception that Next logs to the same dead pipe.
  const { guardStdio } = await import("@marvin/runtime/stdio-guard");
  guardStdio([process.stdout, process.stderr]);

  // Before any git child is spawned: MARVIN's background reads must never
  // hold a checkout's index.lock against the user's own merge or commit.
  const { gitReadsTakeNoLock } = await import("@marvin/runtime/git-env");
  gitReadsTakeNoLock();

  // 2026-12-03 heap OOM: one `process.memory` line now and every 10 minutes,
  // so the next heap growth shows in sidecar.log with its start and its rate.
  const { startMemoryTelemetry } = await import("@marvin/runtime/memory-telemetry");
  startMemoryTelemetry();

  const { setWakeupFireHandler, armAll } = await import(
    "@marvin/runtime/wakeup-scheduler"
  );
  const { startScheduledTurn } = await import("@/lib/turn-orchestrator");

  setWakeupFireHandler(startScheduledTurn);

  // ADR-0105 — the practice loop's nightly runner. A timer, not an agent:
  // it reads transcripts, updates a ledger, and stops.
  const { armPracticeSchedule } = await import("@marvin/runtime/practice");
  const { listProjects } = await import("@marvin/runtime/projects");
  armPracticeSchedule({ listProjectIds: () => listProjects().map((p) => p.id) });

  // ADR-0107 — stamp every turn the previous process cut off BEFORE any
  // past-due wakeup fires into the same session.
  try {
    const { markInterruptedAtBoot } = await import("@marvin/runtime/session-recovery");
    const { marked } = markInterruptedAtBoot();
    if (marked) {
      // eslint-disable-next-line no-console
      console.log(`[session-recovery] marked ${marked} interrupted turn(s) from the previous process`);
    }
  } catch (err) {
    // eslint-disable-next-line no-console
    console.error("[session-recovery] boot scan failed:", err);
  }

  // ADR-0111 — closed `empty` and `merged` session trees leave the disk at
  // boot, under ADR-0103's guards (never dirty, never ready, never live).
  // Bounded: one reconcile per registered project. In the BACKGROUND: Next
  // serves nothing until register() returns, and a sweep across every
  // project's worktrees is seconds of git. The busy-session guard covers any
  // turn that starts while it runs.
  void (async () => { try {
    const { sweepWorktreesAsync } = await import("@marvin/runtime/worktrees");
    const { getLiveTurn } = await import("@marvin/runtime/turn-registry");
    const { logTelemetry } = await import("@marvin/runtime/telemetry");
    let swept = 0;
    for (const p of listProjects()) {
      try {
        swept += (await sweepWorktreesAsync(p.workDir, Date.now(), { isSessionBusy: (id) => !!getLiveTurn(id) && !getLiveTurn(id)?.ended }))
          .filter((s) => s.deletedBranch).length;
      } catch {
        /* a project whose checkout is gone or not a repo: nothing to sweep */
      }
    }
    if (swept) {
      logTelemetry({ kind: "worktree.session.swept", trigger: "boot", swept });
      // eslint-disable-next-line no-console
      console.log(`[worktrees] reclaimed ${swept} spent session worktree(s) at boot`);
    }
  } catch (err) {
    // eslint-disable-next-line no-console
    console.error("[worktrees] boot sweep failed:", err);
  } })();
  const stats = armAll();
  if (stats.armed || stats.firedImmediately || stats.dropped) {
    // eslint-disable-next-line no-console
    console.log(
      `[wakeup-scheduler] re-armed ${stats.armed}, fired ${stats.firedImmediately} past-due, dropped ${stats.dropped} stale`,
    );
  }
  // ADR-0127 — re-arm every persisted supervisor and mint this boot's
  // capability token. State only: the wake loop starts from route code, in the
  // routes' module graph, where the project event bus lives.
  try {
    const { bootSupervisor } = await import("@marvin/runtime/supervisor-state");
    const { armed } = bootSupervisor();
    if (armed.length) {
      // eslint-disable-next-line no-console
      console.log(`[supervisor] re-armed ${armed.length} supervisor(s) in shadow mode`);
    }
  } catch (err) {
    // eslint-disable-next-line no-console
    console.error("[supervisor] boot failed:", err);
  }
  // ADR-0038 addendum (2026-09-29): jobs that were running when the sidecar
  // went away get a completion turn saying their result is unknown.
  try {
    const { recoverInterruptedJobs } = await import("@marvin/runtime/background-jobs");
    const jobs = recoverInterruptedJobs();
    if (jobs.reported || jobs.dropped) {
      // eslint-disable-next-line no-console
      console.log(`[background-jobs] reported ${jobs.reported} interrupted job(s), dropped ${jobs.dropped} stale`);
    }
  } catch (err) {
    // eslint-disable-next-line no-console
    console.error("[background-jobs] boot recovery failed:", err);
  }
}

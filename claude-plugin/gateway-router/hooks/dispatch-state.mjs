// Binds each dispatch on the active ledger to the result it returns, whether the agent ran in the
// foreground, in the background (result arrives at SubagentStop), or handed its report back through
// SubagentHandback. Keys: `tool:<tool_use_id>` from PreToolUse until launch, then `agent:<agentId>`.
// A reviewer's verdict counts only for the review round, the work and the rulings it was dispatched against.
import { appendLog, findTask, withTask, isReviewTask } from "./ledger.mjs";

export const IMPLEMENTERS = ["builder", "architect", "boilerplate-writer"];
// Entries for dispatches another gate blocked never resolve; they expire instead of being evicted by count,
// so a long-running review is never dropped for being old in a busy session.
const INFLIGHT_TTL_MS = 24 * 60 * 60 * 1000;
const SUMMARY_CHARS = 600;
const STOPPED_KEEP_CHARS = 2000; // the tail holds the verdict line

// The verdict is the reviewer's final non-empty line, exactly; a quoted or reworded one is no verdict.
export function lastVerdict(text) {
  const last = String(text ?? "").trim().split("\n").at(-1)?.trim() ?? "";
  return last.match(/^VERDICT: (approve|changes-required)$/)?.[1] ?? null;
}

// What a dispatch the gate let through changes on its task.
export function counted(task, role) {
  return {
    status: task.status === "todo" ? "doing" : task.status,
    dispatches_since_progress: task.dispatches_since_progress + 1,
    ...(role === "cross-reviewer" ? { rounds: task.rounds + 1, review_passed: false } : {}),
    // Implementation resumed, so no earlier approval covers what comes next.
    ...(IMPLEMENTERS.includes(role) ? { work_seq: (task.work_seq ?? 0) + 1, review_passed: false } : {}),
  };
}

// New implementation on any task voids a final review's approval, and reopens it if it was done.
export function reopenFinalReviews(ledger, role) {
  if (!IMPLEMENTERS.includes(role)) return ledger;
  return {
    ...ledger,
    tasks: ledger.tasks.map((t) =>
      isReviewTask(t) && t.final && t.status !== "abandoned"
        ? // work_seq moves too, so a review dispatched before this work cannot approve it when it reports back
          { ...t, review_passed: false, work_seq: (t.work_seq ?? 0) + 1, status: t.status === "done" ? "doing" : t.status }
        : t,
    ),
  };
}

function withInflight(ledger, change) {
  const inflight = change({ ...(ledger.inflight ?? {}) });
  const cutoff = Date.now() - INFLIGHT_TTL_MS;
  return { ...ledger, inflight: Object.fromEntries(Object.entries(inflight).filter(([, e]) => Date.parse(e.ts) > cutoff)) };
}

export function track(ledger, toolUseId, entry) {
  if (!toolUseId) return ledger;
  return withInflight(ledger, (m) => ({ ...m, [`tool:${toolUseId}`]: { ts: new Date().toISOString(), ...entry } }));
}

export function launched(ledger, toolUseId, agentId) {
  const entry = ledger.inflight?.[`tool:${toolUseId}`];
  if (!entry || !agentId) return ledger;
  const moved = withInflight(ledger, ({ [`tool:${toolUseId}`]: _moved, ...m }) => ({ ...m, [`agent:${agentId}`]: entry }));
  // The agent may already have stopped before its launch was recorded; settle it now.
  const early = ledger.inflight?.[`stopped:${agentId}`];
  if (!early) return moved;
  const settled = resolve(moved, { key: `agent:${agentId}`, agentId, text: early.message });
  return withInflight(settled, ({ [`stopped:${agentId}`]: _early, ...m }) => m);
}

// SubagentStop: settle a tracked background agent, or hold its text for a launch not yet recorded.
export function stopped(ledger, agentId, text) {
  if (!agentId) return ledger;
  if (ledger.inflight?.[`agent:${agentId}`]) return resolve(ledger, { key: `agent:${agentId}`, agentId, text });
  // Only a dispatch still awaiting its launch record can claim this stop; anything else is not ours.
  if (!Object.keys(ledger.inflight ?? {}).some((k) => k.startsWith("tool:"))) return ledger;
  const message = String(text).slice(-STOPPED_KEEP_CHARS);
  return withInflight(ledger, (m) => ({ ...m, [`stopped:${agentId}`]: { ts: new Date().toISOString(), message } }));
}

export function handback(ledger, agentId, message) {
  if (!agentId) return ledger;
  return withInflight(ledger, (m) => ({ ...m, [`handback:${agentId}`]: { ts: new Date().toISOString(), message } }));
}

// Record a finished dispatch. `key` names its inflight entry; without one (a dispatch the gate never
// saw) it is still logged from `fallback`, but its verdict cannot be bound to a round and is not applied.
export function resolve(ledger, { key, agentId, text, fallback }) {
  const entry = (key && ledger.inflight?.[key]) || null;
  const reportKey = agentId ? `handback:${agentId}` : null;
  const report = (reportKey && ledger.inflight?.[reportKey]?.message) || text;
  const { role, task: id } = entry ?? fallback ?? {};
  if (!role) return ledger;
  const cleared = withInflight(ledger, (m) => {
    const { [key]: _done, [reportKey]: _report, [`stopped:${agentId}`]: _stop, ...rest } = m;
    return rest;
  });
  const verdict = role === "cross-reviewer" ? lastVerdict(report) : null;
  const task = id ? findTask(cleared, id) : null;
  const current = Boolean(
    verdict &&
      entry &&
      task &&
      task.rounds === entry.round &&
      (task.work_seq ?? 0) === entry.work_seq &&
      task.rulings.length === entry.rulings,
  );
  const summary = String(report ?? "").replace(/\s+/g, " ").trim().slice(0, SUMMARY_CHARS) || "(no text returned)";
  const logged = appendLog(cleared, {
    role,
    task: id ?? null,
    summary,
    ...(verdict ? { verdict, verdict_applied: current } : {}),
  });
  return current ? withTask(logged, id, () => ({ review_passed: verdict === "approve" })) : logged;
}

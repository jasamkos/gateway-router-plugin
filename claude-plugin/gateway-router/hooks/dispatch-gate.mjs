// PreToolUse gate on Agent: bounds every loop the active ledger tracks, in code rather than prose.
// Builders and reviewers name their task with `Ledger-Task: <id>`. Review rounds past the cap, and
// dispatches that make no progress, are blocked and sent to the judge; blocked tasks wait for the user.
// Each counted dispatch is tracked so its result binds to the round it ran in (dispatch-state.mjs).
// No active ledger (quick mode) means no gate; the ledger is the one of the session the dispatch runs in. Runs inside subagents too, since an architect may
// dispatch its own reviewer. With GATEWAY_ROUTER_GATES=off it still counts and tracks, but never blocks.
// ponytail: hooks run in parallel, so a dispatch the model-pin gate blocks is still counted here; rare.
import { readInput, isInitialised, gatesOff, gatesInactive, projectDir, sessionOf, roleOf, rolesOf, block } from "./common.mjs";
import { activePath, update, load, findTask, withTask, openIds, taskIdFromPrompt, LedgerError } from "./ledger.mjs";
import { budgetHold } from "./budget-hold.mjs";
import { counted, track, reopenFinalReviews } from "./dispatch-state.mjs";

const LEDGER = "node .claude/ledger.mjs";
const NEEDS_TASK = ["builder", "cross-reviewer"];

function refusal(ledger, id, role) {
  const task = findTask(ledger, id);
  if (!task) {
    return [
      `DISPATCH GATE: Ledger-Task ${id} is not in the ledger. Open tasks: ${openIds(ledger) || "none"}.`,
      `Add it first: ${LEDGER} add-task --id ${id} --goal "…" --criterion "…" --check "<command>|judge" --mutation "<command>"`,
    ];
  }
  if (role === "judge") return null;
  if (task.status === "done" || task.status === "abandoned") {
    return [`DISPATCH GATE: ${id} is ${task.status}. Pick an open task: ${openIds(ledger) || "none"}.`];
  }
  if (task.status === "blocked") {
    const why = task.rulings.at(-1)?.text ?? "no ruling recorded";
    return [
      `DISPATCH GATE: ${id} is blocked waiting on the user: ${why}`,
      `Ask the user, then record their answer, which reopens the task: ${LEDGER} answer ${id} --text "<their answer>".`,
    ];
  }
  if (task.dispatches_since_progress >= ledger.caps.stalled_dispatches) {
    return [
      `DISPATCH GATE: ${id} had ${task.dispatches_since_progress} dispatches with no change in its check result.`,
      `Dispatch \`judge\` with "Ledger-Task: ${id}" and the disputed findings; it rules fix, reject, met, restate or escalate.`,
    ];
  }
  if (role === "cross-reviewer" && task.rounds >= ledger.caps.review_rounds) {
    return [
      `DISPATCH GATE: review cap reached on ${id} (${task.rounds}/${ledger.caps.review_rounds} rounds).`,
      `Dispatch \`judge\` with "Ledger-Task: ${id}" and the open findings instead of another review.`,
    ];
  }
  return null;
}

// Taskless dispatches are logged from their result alone (ledger-log); only task dispatches are tracked.
function account(ledger, id, role, toolUseId) {
  if (!id) return null;
  if (role === "judge" || !findTask(ledger, id)) return track(ledger, toolUseId, { role, task: id });
  const next = reopenFinalReviews(withTask(ledger, id, (t) => counted(t, role)), role);
  const task = findTask(next, id);
  return track(next, toolUseId, {
    role,
    task: id,
    // What the task had before this dispatch was counted: the model-pin gate sizes the effort from it.
    stalled: findTask(ledger, id).dispatches_since_progress,
    round: task.rounds,
    work_seq: task.work_seq ?? 0,
    rulings: task.rulings.length,
  });
}

const input = readInput();
if (!input || !isInitialised(projectDir(input))) process.exit(0);
const path = activePath(projectDir(input), sessionOf(input));
if (!path) process.exit(0);

const enforce = !gatesOff();
const role = roleOf(input.tool_input?.subagent_type);
const id = taskIdFromPrompt(input.tool_input?.prompt);
if (!id && NEEDS_TASK.includes(role) && enforce) {
  block([
    `DISPATCH GATE: a ${role} dispatch while a ledger is active must name its task, so it is counted and bounded.`,
    `Put "Ledger-Task: <id>" in the prompt; for work outside the plan, add a task first. Open tasks: ${LEDGER} resume.`,
  ]);
}
if (!id) process.exit(0);

// A dispatch the budget blocks (model-pin-gate, with the same budgetHold) never runs: counting it would push the
// task toward its stall cap and void approvals for work that was never done.
if (!gatesInactive(input) && process.env.GATEWAY_ROUTER_ALLOW_ANY_AGENT !== "1") {
  const cwd = projectDir(input);
  let task = null;
  try {
    task = findTask(load(path), id);
  } catch {
    task = null;
  }
  if (budgetHold({ cwd, role, isRole: rolesOf(cwd).includes(role), task, taskId: id })) process.exit(0);
}

let reason;
try {
  reason = update(path, (ledger) => {
    const why = refusal(ledger, id, role);
    if (why && enforce) return { ledger: null, out: why };
    return { ledger: account(ledger, id, role, input.tool_use_id), out: null };
  });
} catch (e) {
  // A broken ledger must not stop all work; say so and let the dispatch through.
  if (!(e instanceof LedgerError)) throw e;
  process.stderr.write(`dispatch-gate: ${e.message}\n`);
  process.exit(0);
}
if (reason) block([...reason, "User escape only: GATEWAY_ROUTER_GATES=off."]);

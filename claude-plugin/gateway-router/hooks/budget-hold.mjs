// The budget's say on one agent dispatch: null to let it run, or the lines of a block. One function, so the
// model-pin gate (which blocks) and the dispatch gate (which must not count a dispatch that will be blocked)
// always agree.
import { budgets, describe } from "./budget.mjs";

// Handoffs run Codex for minutes, longer than a foreground tool call may take.
export const HANDOFF_HOW = "Run it in the background (Bash with run_in_background), since Codex can take up to 30 minutes, and read its result when it finishes.";

// A provider the user set by hand stays; one plan-budget --apply chose (provider_by "plan") is a plan, which the
// budget may still move.
export const setByHand = (task, provider) => task?.provider === provider && task.provider_by !== "plan";

export function budgetHold({ cwd, role, isRole, task, taskId, budget = budgets(cwd) }) {
  if (budget.settings.enforce === false) return null;
  const builds = isRole ? role === "builder" || role === "boilerplate-writer" : Boolean(task);
  if (!builds) return null;
  const claudeLevel = budget.claude.level;
  const codexRoom = budget.codex && !["low", "exhausted"].includes(budget.codex.level);
  const handoff = taskId ? `node .claude/handoff.mjs codex --task ${taskId}` : `node .claude/handoff.mjs codex --prompt-file <file with the full task>`;
  const pause = `record the state (node .claude/ledger.mjs next "…"), pause (node .claude/ledger.mjs pause) and stop`;

  if (task?.provider === "codex") {
    if (budget.codex?.level === "exhausted") {
      return [
        `BUDGET GATE: task ${taskId} is assigned to Codex, and Codex is ${describe(budget.codex)}.`,
        `Either build it here (node .claude/ledger.mjs provider ${taskId} claude, then dispatch again), or ${pause} until Codex resets.`,
      ];
    }
    if (budget.codex) {
      return [
        `BUDGET GATE: task ${taskId} is assigned to Codex.`,
        `Run: ${handoff}`,
        HANDOFF_HOW,
        `Its ledger check decides whether it is done. To build it here instead: node .claude/ledger.mjs provider ${taskId} claude`,
      ];
    }
    return [
      `BUDGET GATE: task ${taskId} is assigned to Codex, which is not approved in this project.`,
      `Ask the user to approve it (rerun /gateway-router:init), or: node .claude/ledger.mjs provider ${taskId} claude`,
    ];
  }
  if (setByHand(task, "claude") || !["low", "exhausted"].includes(claudeLevel)) return null;
  if (codexRoom) {
    return [
      `BUDGET GATE: Claude is ${describe(budget.claude)}; Codex is ${describe(budget.codex)}.`,
      `Hand this build to Codex: ${handoff}`,
      HANDOFF_HOW,
      `Then record where things stand (node .claude/ledger.mjs next "…") so the work survives the limit.`,
      `To build it on Claude anyway: node .claude/ledger.mjs provider <id> claude, or the user sets GATEWAY_ROUTER_ALLOW_ANY_AGENT=1.`,
    ];
  }
  if (claudeLevel === "exhausted") {
    return [
      `BUDGET GATE: Claude is ${describe(budget.claude)}, and ${budget.codex ? `Codex is ${describe(budget.codex)}` : "Codex is not approved"}.`,
      `${pause[0].toUpperCase()}${pause.slice(1)}. Claude Code continues after the reset.`,
    ];
  }
  return null;
}

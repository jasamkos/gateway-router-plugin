// Stop hook: when Claude's plan is low or spent while a ledger is active, hold the stop once per usage window so
// the session records its state and either hands the next build tasks to an approved Codex or pauses until the
// reset. Claude Code continues by itself after the reset (autoContinueAtUsageLimit); SessionStart and the
// ledger's resume view carry the work across. Modeled on context-reset.mjs.
import { readInput, gatesInactive, projectDir, sessionOf } from "./common.mjs";
import { activePath, update, activePause, LedgerError } from "./ledger.mjs";
import { HANDOFF_HOW } from "./budget-hold.mjs";
import { budgets, describe } from "./budget.mjs";
import { notify } from "./notify.mjs";

const input = readInput();
if (gatesInactive(input) || input.stop_hook_active) process.exit(0);
const project = projectDir(input);
const path = activePath(project, sessionOf(input));
if (!path) process.exit(0);

const b = budgets(project);
if (!["low", "exhausted"].includes(b.claude.level) || b.settings.enforce === false) process.exit(0);
const codexRoom = b.codex && !["low", "exhausted"].includes(b.codex.level);
const key = `${input.session_id ?? "session"}:${b.claude.resets_at ?? "unknown"}`;

let first;
try {
  first = update(path, (ledger) => {
    if (activePause(ledger)) return { ledger: null, out: false };
    const warned = ledger.budget_warned ?? [];
    if (warned.includes(key)) return { ledger: null, out: false };
    return { ledger: { ...ledger, budget_warned: [...warned, key].slice(-20) }, out: true };
  });
} catch (e) {
  if (!(e instanceof LedgerError)) throw e;
  process.exit(0);
}
if (!first) process.exit(0);

const reason = [
  `BUDGET CHECKPOINT: Claude is ${describe(b.claude)}. Codex is ${b.codex ? describe(b.codex) : "not approved"}.`,
  `1. Record every decision or rejected approach not yet in the ledger: node .claude/ledger.mjs decide|reject --what "…" --why "…".`,
  `2. Set the exact next action: node .claude/ledger.mjs next "…".`,
  codexRoom
    ? `3. Move the open build tasks to Codex (node .claude/ledger.mjs plan-budget --apply) and run the next one: node .claude/handoff.mjs codex --task <id>. ${HANDOFF_HOW}`
    : `3. Pause until the reset: node .claude/ledger.mjs pause. Then stop; Claude Code continues after the reset and the ledger resumes the work.`,
  `4. Tell the user in one line what was saved and when work continues. If you have a push-notification tool, send that line to their phone too.`,
].join("\n");
await notify(project, codexRoom ? "Handing work to Codex" : "Pausing for the limit", `Claude is ${describe(b.claude)}. ${codexRoom ? "Open build tasks move to Codex." : "Work pauses until the reset."}`);
process.stdout.write(JSON.stringify({ decision: "block", reason }) + "\n");

// StopFailure hook (matcher rate_limit): a turn ended on the plan's limit. Marks Claude exhausted so every
// project's hooks plan around it until the status line reports a reset, and tells the user's phone.
// Claude Code itself waits for the reset and continues (autoContinueAtUsageLimit); the ledger resumes there.
import { readInput, gatesInactive, projectDir, readConfig } from "./common.mjs";
import { markClaudeExhausted, levelOf, budgetSettings } from "./budget.mjs";
import { notify } from "./notify.mjs";

const input = readInput();
if (gatesInactive(input) || input?.error !== "rate_limit") process.exit(0);
const project = projectDir(input);
let resets = null;
try {
  const record = markClaudeExhausted(project);
  resets = levelOf(record.claude, budgetSettings(readConfig(project))).resets_at;
} catch {
  process.exit(0);
}
const at = resets ? ` Resets ${new Date(resets * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })}.` : "";
await notify(project, "Claude limit reached", `Claude's usage limit stopped the session.${at} Codex can take over if approved; the ledger resumes after the reset.`);

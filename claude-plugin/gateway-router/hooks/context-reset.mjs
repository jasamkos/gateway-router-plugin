// Stop hook: once the main session's context passes GATEWAY_ROUTER_RESET_TOKENS while a ledger is
// active, hold the stop once so the session records its state, then has the user run /clear.
// A hook cannot clear the context itself (Claude Code hooks reference), so the user takes that one step.
// Warns once per session; SessionStart (resume.mjs) moves the ledger to the session the clear starts.
import { readInput, gatesInactive, projectDir, sessionOf, mainContextTokens } from "./common.mjs";
import { activePath, update, LedgerError } from "./ledger.mjs";

const DEFAULT_THRESHOLD = 100_000;

const input = readInput();
if (gatesInactive(input) || input.stop_hook_active) process.exit(0);
const path = activePath(projectDir(input), sessionOf(input));
if (!path) process.exit(0);

const threshold = Number(process.env.GATEWAY_ROUTER_RESET_TOKENS) || DEFAULT_THRESHOLD;
const tokens = mainContextTokens(input.transcript_path);
if (tokens === null || tokens < threshold) process.exit(0);

let first;
try {
  first = update(path, (ledger) => {
    const warned = ledger.warned_sessions ?? [];
    if (warned.includes(input.session_id)) return { ledger: null, out: false };
    return { ledger: { ...ledger, warned_sessions: [...warned, input.session_id].slice(-20) }, out: true };
  });
} catch (e) {
  if (!(e instanceof LedgerError)) throw e;
  process.exit(0);
}
if (!first) process.exit(0);

const reason = [
  `CONTEXT RESET: the main session is at ${tokens} tokens (threshold ${threshold}). Its state belongs in the ledger, not here.`,
  `1. Record every decision or rejected approach not yet in the ledger: node .claude/ledger.mjs decide|reject --what "…" --why "…".`,
  `2. Set the exact next action: node .claude/ledger.mjs next "…".`,
  `3. Tell the user, in one line: run /clear; the ledger resumes the work in the fresh session.`,
].join("\n");
process.stdout.write(JSON.stringify({ decision: "block", reason }) + "\n");

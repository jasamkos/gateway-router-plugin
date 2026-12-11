// Records what each dispatch on the active ledger returned, and a reviewer's verdict on its task.
// Deterministic; no model writes this part of the state. Three ways a result arrives:
//   PostToolUse Agent        foreground result, or `async_launched` for a background agent
//   SubagentStop             the background agent's final text
//   PostToolUse SubagentHandback  a report handed back instead of returned (auto mode)
import { readInput, isInitialised, projectDir, sessionOf, roleOf, resultText } from "./common.mjs";
import { activePath, update, taskIdFromPrompt, LedgerError } from "./ledger.mjs";
import { launched, handback, resolve, stopped } from "./dispatch-state.mjs";

function change(input) {
  if (input.hook_event_name === "SubagentStop") {
    return (ledger) => stopped(ledger, input.agent_id, String(input.last_assistant_message ?? ""));
  }
  if (input.tool_name === "SubagentHandback") {
    return (ledger) => handback(ledger, input.agent_id, String(input.tool_input?.message ?? ""));
  }
  const response = input.tool_response;
  const key = `tool:${input.tool_use_id}`;
  if (response?.status === "async_launched") return (ledger) => launched(ledger, input.tool_use_id, response.agentId);
  // Nested helpers that name no task stay out of the log; the main session's dispatches all go in.
  const id = taskIdFromPrompt(input.tool_input?.prompt);
  const fallback =
    id || !input.agent_id
      ? { role: roleOf(input.tool_input?.subagent_type) || String(input.tool_input?.subagent_type ?? "agent"), task: id }
      : null;
  return (ledger) => resolve(ledger, { key, agentId: response?.agentId, text: resultText(response), fallback });
}

const input = readInput();
if (!input || !isInitialised(projectDir(input))) process.exit(0);
const path = activePath(projectDir(input), sessionOf(input));
if (!path) process.exit(0);

try {
  const apply = change(input);
  update(path, (ledger) => ({ ledger: apply(ledger), out: null }));
} catch (e) {
  if (!(e instanceof LedgerError)) throw e;
  process.stderr.write(`ledger-log: ${e.message}\n`);
}

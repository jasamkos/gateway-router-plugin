// PreToolUse gate on Bash, Edit, Write: the ledger is written only through its CLI, and only the judge
// writes rulings. Without this, the main session could rule its own task `met`, or edit the JSON, and
// every bound the ledger enforces would be advisory. Applies inside subagents too: the judge is one.
// A guardrail against drift, not a sandbox: a shell command it does not parse still writes.
import { resolve } from "node:path";
import { isShellTool, readInput, gatesInactive, projectDir, profileOf, isPerTask, block, LEDGER_SUFFIX } from "./common.mjs";

const RULING = /ledger\.mjs["']?\s+ruling\b/;
// Names under .claude/briefs, matched without regard to letter case: on a case-insensitive checkout
// `briefs/mode` is the same file. The pointer's lock is what serialises ledger starts. A session's own
// pointer sits in its directory under sessions/.
const POINTER = String.raw`\.claude\/briefs\/(sessions\/[^\/\s]+\/)?ACTIVE(\.lock)?`;
// The per-task choice, the claim and the lock a session start holds on REVIEW, the record of approved commits,
// and each session's own choices, pointer and process id: the pane and the hooks write them, never a model.
const CHOICE = String.raw`\.claude\/briefs\/(MODE|REVIEW(\.reset|\.lock)?|review\.json|sessions)`;
const LEDGER_FILE = new RegExp(`${LEDGER_SUFFIX.replaceAll(".", "\\.")}\\b`, "i");
const SHELL_WRITE = /(>>?|\btee\b|\bsed\s+(-[a-zA-Z]*i|--in-place)|\bmv\b|\bcp\b|\brm\b|\.write\()/;
// In the PowerShell tool only, its cmdlets and aliases that write, move or delete a file count as writes too.
// (In Bash, words such as copy or del are ordinary text.)
const PS_WRITE = /(>>?|\b(Set-Content|Add-Content|Out-File|Move-Item|Copy-Item|Remove-Item|New-Item|Rename-Item|Clear-Content|tee|sc|ac|mi|mv|cp|cpi|rm|ri|del|erase|move|copy|ren)\b|::(WriteAll|AppendAll|Move|Copy|Delete))/i;

const input = readInput();
// The ledger belongs to the routed profile; elsewhere a file named like one is just a file.
if (gatesInactive(input) || profileOf(projectDir(input)) !== "routed") process.exit(0);
const tool = input.tool_name;
// Windows writes .claude\briefs\MODE as often as .claude/briefs/MODE (PowerShell, and Git Bash in quotes):
// every pattern below is written with slashes, so the command is matched with its backslashes as slashes.
const command = String(input.tool_input?.command ?? "").replace(/\\/g, "/");
const filePath = String(input.tool_input?.file_path ?? "");

// agent_type alone is also set on a main thread started with --agent; a judge is a subagent, so agent_id too.
const isJudge = Boolean(input.agent_id) && input.agent_type === "judge";
if (isShellTool(tool) && RULING.test(command) && !isJudge) {
  block([
    "LEDGER GUARD: only the judge records rulings.",
    'Dispatch `judge` with "Ledger-Task: <id>" and the disputed findings; it runs the evidence and rules.',
    "User escape only: GATEWAY_ROUTER_GATES=off.",
  ]);
}
// A file tool's path is resolved first (`briefs/./MODE` is the same file, Windows separators become slashes)
// and a name ends unless more of a file name follows: `active plan.md` is a brief, while `MODE.`, `MODE `
// and `MODE::$DATA` are the file itself on Windows. In a command a space ends the name as well.
const path = resolve(projectDir(input), filePath).replace(/\\/g, "/");
const writes = (name, other) =>
  isShellTool(tool)
    ? (tool === "PowerShell" ? PS_WRITE : SHELL_WRITE).test(command) && (new RegExp(`${name}(?![\\w-]|\\.+[\\w-])`, "i").test(command) || Boolean(other?.test(command)))
    : (tool === "Edit" || tool === "Write") && (new RegExp(`${name}(?![\\w-]|[. ]+[\\w-])`, "i").test(path) || Boolean(other?.test(path)));
if (isPerTask(projectDir(input)) && writes(CHOICE)) {
  block([
    "LEDGER GUARD: the mode, the review switch, a session's state and the record of reviewed commits are not written by hand.",
    "The user picks the mode and the review in the Gateway mode pane: /gateway-mode <mode>, /gateway-review on|off.",
    "User escape only: GATEWAY_ROUTER_GATES=off.",
  ]);
}
if (writes(POINTER, LEDGER_FILE)) {
  block([
    "LEDGER GUARD: the ledger is written only through `node .claude/ledger.mjs`, so its rules hold.",
    "Run `node .claude/ledger.mjs help` for the verbs. User escape only: GATEWAY_ROUTER_GATES=off.",
  ]);
}

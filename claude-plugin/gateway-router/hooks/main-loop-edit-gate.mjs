// PreToolUse gate: main session dispatches, it does not edit code or its own Claude Code setup.
// Redirects to the builder agent. Docs and other config stay editable. Subagents exempt.
// A guardrail against drift, not a sandbox: a shell command it does not parse still writes. Bash and PowerShell alike.
import { basename, extname } from "node:path";
import { readInput, skipGates, gatesInactive, projectDir, isPerTask, choiceOf, sessionOf, block, isShellTool } from "./common.mjs";

const CODE_EXTS = new Set([
  ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".py", ".go", ".rs", ".java", ".kt", ".scala",
  ".rb", ".php", ".c", ".h", ".cc", ".cpp", ".hpp", ".cs", ".swift", ".m", ".sh", ".bash", ".zsh",
  ".sql", ".tf", ".hcl", ".ipynb", ".vue", ".svelte", ".lua", ".ex", ".exs", ".erl", ".hs", ".ml",
]);
const CODE_BASENAMES = new Set(["makefile", "dockerfile", "justfile", "rakefile", "gemfile", "procfile"]);
const SEGMENT_SEPARATORS = /\|\||&&|;|\|/;
const PS_WRITE = /\b(Set-Content|Add-Content|Out-File|New-Item|Copy-Item|Move-Item|sc|ac)\b|::(WriteAll|AppendAll)/i;

function isCodePath(p) {
  if (!p) return false;
  const base = basename(p).toLowerCase();
  return CODE_BASENAMES.has(base) || CODE_EXTS.has(extname(base));
}

function isSetupPath(p) {
  const path = `/${String(p ?? "").replace(/\\/g, "/")}`;
  return /\/\.claude\/(settings(\.local)?|gateway-router)\.json$/.test(path) || path.includes("/.claude/agents/");
}

const isGuardedPath = (p) => isCodePath(p) || isSetupPath(p);

function stripQuotes(s) {
  const first = s[0], last = s[s.length - 1];
  if (s.length >= 2 && ((first === '"' && last === '"') || (first === "'" && last === "'"))) {
    return s.slice(1, -1);
  }
  return s;
}

function sedInPlaceTarget(segment) {
  const tokens = segment.trim().split(/\s+/).filter(Boolean).map(stripQuotes);
  const sedIndex = tokens.indexOf("sed");
  if (sedIndex === -1) return null;
  const hasI = tokens.slice(sedIndex).some((t) => t === "-i" || t.startsWith("-i."));
  if (!hasI) return null;
  return tokens.slice(sedIndex + 1).find((t) => isGuardedPath(t)) ?? null;
}

function teeTarget(tokens) {
  const teeIndex = tokens.indexOf("tee");
  if (teeIndex === -1) return null;
  return tokens.slice(teeIndex + 1).filter((t) => t !== "-a").find((t) => isGuardedPath(t)) ?? null;
}

// Every word a PowerShell command could name a file with: split on spaces, quotes, brackets, commas,
// semicolons and =, with -Param: prefixes and backslashes normalised.
function psWords(cmd) {
  return cmd
    .replace(/\\/g, "/")
    .split(/[\s"'`(),;=\[\]{}]+/)
    .map((w) => w.replace(/^-[A-Za-z]+:/, ""))
    .filter(Boolean);
}

function guardedPathFromBash(cmd, powershell = false) {
  for (const m of cmd.matchAll(/>>?\s*(\S+)/g)) {
    const target = stripQuotes(m[1]);
    if (isGuardedPath(target)) return target;
  }

  const tokens = cmd.trim().split(/\s+/).filter(Boolean).map(stripQuotes);
  const teePath = teeTarget(tokens);
  if (teePath) return teePath;

  for (const segment of cmd.split(SEGMENT_SEPARATORS)) {
    const sedPath = sedInPlaceTarget(segment);
    if (sedPath) return sedPath;
  }

  if (cmd.includes(".write(")) return tokens.find((t) => isGuardedPath(t)) ?? null;
  // PowerShell only: a writing cmdlet or .NET file call, with the target anywhere among its words. In Bash,
  // words such as sc or ac are ordinary text.
  if (powershell && PS_WRITE.test(cmd)) return psWords(cmd).find((t) => isGuardedPath(t)) ?? null;
  return null;
}

const input = readInput();
if (process.env.GATEWAY_ROUTER_ALLOW_MAIN_EDITS === "1") process.exit(0);
// On a version 2 config the setup stays the user's in every mode and inside subagents: it decides which
// gates apply, so the permission to edit code in direct mode does not reach it.
const perTask = !gatesInactive(input) && isPerTask(projectDir(input));
const skip = skipGates(input);
if (skip && !perTask) process.exit(0);

const path =
  isShellTool(input.tool_name)
    ? guardedPathFromBash(String(input.tool_input?.command ?? ""), input.tool_name === "PowerShell")
    : input.tool_input?.file_path ?? input.tool_input?.notebook_path ?? "";
if (!isGuardedPath(path)) process.exit(0);

if (isSetupPath(path)) {
  block([
    `MAIN-LOOP EDIT GATE: edit to ${path} blocked.`,
    `Claude Code settings and the role agents belong to the user: they decide which models run and whether these gates apply.`,
    `Ask the user to make this change, or to rerun /gateway-router:init.`,
  ]);
}
if (skip) process.exit(0);
const strict = perTask ? choiceOf(projectDir(input), sessionOf(input)).strict : null;

block([
  `MAIN-LOOP EDIT GATE: edit to ${path} blocked.`,
  `The main session is a router. It dispatches roles, it does not write code.`,
  `This also fires on Bash: redirects, tee, sed -i, and .write( into a code path.`,
  `Dispatch the builder agent with the task and let it make this change.`,
  ...(perTask ? ["Or the user lets this session edit by picking direct mode: /gateway-mode direct."] : []),
  ...(strict ? [strict] : []),
  `Docs, markdown, JSON and YAML remain editable here.`,
  `User escape only: GATEWAY_ROUTER_ALLOW_MAIN_EDITS=1, or GATEWAY_ROUTER_GATES=off for every gate.`,
]);

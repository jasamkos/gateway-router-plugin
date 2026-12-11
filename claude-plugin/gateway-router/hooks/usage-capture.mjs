// Status line command: the only place Claude Code hands out the plan's usage (rate_limits in the status JSON).
// Saves it for the hooks and the mode pane, then prints the status line: the one the project had before init,
// when init recorded one, followed by a short budget entry.
// Init points the project's statusLine at the shim .claude/usage-status.mjs, which imports main from here.
import { spawnSync } from "node:child_process";
import { readFileSync, existsSync } from "node:fs";
import { join, delimiter } from "node:path";
import { fileURLToPath } from "node:url";
import { readConfig } from "./common.mjs";
import { claudeFromStatus, saveClaudeUsage, budgets, levelOf, budgetSettings } from "./budget.mjs";

const WRAPPED_TIMEOUT_MS = 3000;

function shortEntry(claude, settings) {
  const level = levelOf(claude, settings).level;
  const five = claude.five_hour;
  if (!five) return `claude ${level}`;
  const at = five.resets_at ? new Date(five.resets_at * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" }) : null;
  return `claude 5h ${Math.round(five.pct)}%${at ? ` ↻${at}` : ""} (${level})`;
}

// Git Bash on Windows: the one Claude Code is told to use, else the one beside git on PATH (bin/bash.exe, never
// System32's bash.exe, which is WSL), else the default install.
export function gitBash(env = process.env) {
  const candidates = [];
  if (env.CLAUDE_CODE_GIT_BASH_PATH) candidates.push(env.CLAUDE_CODE_GIT_BASH_PATH);
  for (const dir of (env.PATH ?? env.Path ?? "").split(delimiter).filter(Boolean)) {
    if (existsSync(join(dir, "git.exe"))) candidates.push(join(dir, "..", "bin", "bash.exe"), join(dir, "..", "usr", "bin", "bash.exe"));
  }
  candidates.push("C:\\Program Files\\Git\\bin\\bash.exe");
  return candidates.find((c) => existsSync(c)) ?? null;
}

export function statusLine(raw, nowMs = Date.now()) {
  let status = null;
  try {
    status = JSON.parse(raw);
  } catch {
    // A status line must print something whatever it is given.
  }
  const project = status?.workspace?.project_dir || status?.cwd || process.env.CLAUDE_PROJECT_DIR || process.cwd();
  const config = readConfig(project);
  const parts = [];
  const wrapped = typeof config?.statusLine?.wrapped === "string" ? config.statusLine.wrapped : null;
  if (wrapped) {
    const opts = { input: raw, encoding: "utf8", timeout: WRAPPED_TIMEOUT_MS, cwd: project };
    // Claude Code runs status lines through Git Bash on Windows, so the user's line (~, $HOME, a .sh path) is
    // run there too; cmd.exe is only the fallback when no Git Bash is found.
    const bash = process.platform === "win32" ? gitBash() : null;
    const r = bash ? spawnSync(bash, ["-c", wrapped], opts) : spawnSync(wrapped, { ...opts, shell: true });
    const text = (r.stdout ?? "").trimEnd();
    if (text) parts.push(text);
  }
  const claude = claudeFromStatus(status);
  let entry = null;
  if (claude) {
    try {
      saveClaudeUsage(claude, project, nowMs);
    } catch {
      // The status line still shows; the hooks read the usage as stale.
    }
    entry = shortEntry({ ...claude, ts: Math.floor(nowMs / 1000) }, budgetSettings(config));
  }
  const codex = config ? budgets(project, nowMs).codex : null;
  if (codex) entry = [entry, `codex ${codex.level}${codex.five_hour ? ` ${Math.round(codex.five_hour.pct)}%` : ""}`].filter(Boolean).join(" · ");
  if (entry) {
    // A wrapped status line of several lines keeps its lines; the budget goes on the last one.
    if (parts.length) parts[parts.length - 1] += ` | ${entry}`;
    else parts.push(entry);
  }
  return parts.join("\n");
}

export function main() {
  let raw = "";
  try {
    raw = readFileSync(0, "utf8");
  } catch {
    // No stdin: nothing to save.
  }
  process.stdout.write(statusLine(raw) + "\n");
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) main();

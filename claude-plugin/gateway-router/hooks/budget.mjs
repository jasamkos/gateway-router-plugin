// Account usage and the budget level it gives each approved provider. Pure reads; writes only through
// saveClaudeUsage, which the status line (usage-capture.mjs) and the StopFailure hook call.
//
// Claude usage reaches Claude Code only in the status line's JSON (rate_limits.five_hour / seven_day, with
// used_percentage and resets_at in epoch seconds, for Pro/Max plans after the first API response). The status
// line saves it here, account-wide, so every project and hook sees what the account has left.
// Codex has no official usage API: its CLI writes rate_limits into its session logs, which codexUsage reads
// best effort. Anything that cannot be read is "unknown", never a guess.
import { readFileSync, writeFileSync, renameSync, mkdirSync, readdirSync, statSync } from "node:fs";
import { join, dirname } from "node:path";
import { homedir } from "node:os";
import { readConfig } from "./common.mjs";

export const LEVELS = ["ok", "tight", "low", "exhausted"];
// Percent used at which a window reaches each level. A weekly window is tightened later: it lasts days.
export const DEFAULT_BUDGET = {
  five_hour: { tight: 70, low: 85, exhausted: 98 },
  seven_day: { tight: 80, low: 90, exhausted: 98 },
  // Close to a reset, the rest of the window may be spent: low reads as tight within this many minutes of it.
  grace_minutes: 30,
  // Claude usage older than this is unknown: the status line has not run, so nothing says what is left.
  stale_minutes: 10,
};
export const PROJECT_MIRROR = ".claude/briefs/USAGE.json";

const userDir = () => process.env.CLAUDE_CONFIG_DIR || join(homedir(), ".claude");
export const usageFile = () => process.env.GATEWAY_ROUTER_USAGE_FILE || join(userDir(), "limit-router", "usage.json");
const codexHome = () => process.env.CODEX_HOME || join(homedir(), ".codex");

const isObject = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const pctOf = (v) => (typeof v === "number" && Number.isFinite(v) ? Math.max(0, Math.min(100, v)) : null);
const epochOf = (v) => (typeof v === "number" && Number.isFinite(v) && v > 0 ? v : null);

function writeAtomic(path, text) {
  mkdirSync(dirname(path), { recursive: true });
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, text);
  renameSync(tmp, path);
}

function readJson(path) {
  try {
    const value = JSON.parse(readFileSync(path, "utf8"));
    return isObject(value) ? value : null;
  } catch {
    return null;
  }
}

// One window from the status line: { pct, resets_at } or null.
function windowFrom(raw) {
  if (!isObject(raw)) return null;
  const pct = pctOf(raw.used_percentage);
  return pct === null ? null : { pct, resets_at: epochOf(raw.resets_at) };
}

// The Claude part of the status line's JSON, or null when it carries none (API key, gateway, first turn).
export function claudeFromStatus(status) {
  const limits = status?.rate_limits;
  if (!isObject(limits)) return null;
  const five_hour = windowFrom(limits.five_hour);
  const seven_day = windowFrom(limits.seven_day);
  return five_hour || seven_day ? { five_hour, seven_day } : null;
}

export function readUsage() {
  return readJson(usageFile()) ?? {};
}

// Saves Claude's usage account-wide and, for the mode pane (which reads project files only), in the project.
export function saveClaudeUsage(claude, project, nowMs = Date.now()) {
  const record = { ...readUsage(), claude: { ...claude, ts: Math.floor(nowMs / 1000) } };
  writeAtomic(usageFile(), JSON.stringify(record, null, 2) + "\n");
  if (project) {
    try {
      writeAtomic(join(project, PROJECT_MIRROR), JSON.stringify(record, null, 2) + "\n");
    } catch {
      // A project the session cannot write to still has the account-wide file.
    }
  }
  return record;
}

// Marks Claude exhausted after a rate-limit failure, keeping the last known windows.
export function markClaudeExhausted(project, nowMs = Date.now()) {
  const prior = readUsage().claude ?? {};
  return saveClaudeUsage({ five_hour: prior.five_hour ?? null, seven_day: prior.seven_day ?? null, exhausted: true }, project, nowMs);
}

// --- Codex (best effort) --------------------------------------------------------------------

// The most recent session logs under ~/.codex/sessions (YYYY/MM/DD/rollout-*.jsonl), newest first, at most
// `limit`. Directories are walked newest first and the walk stops once enough logs are found, so the whole
// tree is read only when it is small. A session that has not reported its limits yet (a new one) then does
// not hide the limits an earlier session reported.
const CODEX_LOGS = 10;
function recentCodexLogs(root, limit = CODEX_LOGS) {
  const found = [];
  const walk = (dir, depth) => {
    if (found.length >= limit || depth > 3) return;
    let entries;
    try {
      entries = readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    const logs = entries.filter((e) => e.isFile() && e.name.endsWith(".jsonl")).map((e) => join(dir, e.name));
    found.push(...logs.sort((a, b) => statSync(b).mtimeMs - statSync(a).mtimeMs).slice(0, limit - found.length));
    for (const sub of entries.filter((e) => e.isDirectory()).map((e) => e.name).sort().reverse()) walk(join(dir, sub), depth + 1);
  };
  walk(join(root, "sessions"), 0);
  return found;
}

// A Codex window: used_percent, and either resets_at (epoch) or resets_in_seconds counted from the event.
function codexWindow(raw, eventMs) {
  if (!isObject(raw)) return null;
  const pct = pctOf(raw.used_percent);
  if (pct === null) return null;
  const at = epochOf(raw.resets_at) ?? (epochOf(raw.resets_in_seconds) && eventMs ? Math.floor(eventMs / 1000) + raw.resets_in_seconds : null);
  return { pct, resets_at: at };
}

// { five_hour, seven_day, ts } from the newest Codex log that carries rate limits, or null.
export function codexUsage(root = codexHome()) {
  for (const log of recentCodexLogs(root)) {
    const usage = usageFromLog(log);
    if (usage) return usage;
  }
  return null;
}

function usageFromLog(log) {
  let lines;
  try {
    lines = readFileSync(log, "utf8").split("\n");
  } catch {
    return null;
  }
  for (let i = lines.length - 1; i >= 0; i--) {
    let entry;
    try {
      entry = JSON.parse(lines[i]);
    } catch {
      continue;
    }
    const limits = entry?.payload?.rate_limits ?? entry?.rate_limits ?? entry?.msg?.rate_limits;
    if (!isObject(limits)) continue;
    const eventMs = Date.parse(entry.timestamp ?? "") || statSync(log).mtimeMs;
    const five_hour = codexWindow(limits.primary, eventMs);
    const seven_day = codexWindow(limits.secondary, eventMs);
    if (five_hour || seven_day) return { five_hour, seven_day, ts: Math.floor(eventMs / 1000) };
  }
  return null;
}

// --- levels ---------------------------------------------------------------------------------

export function budgetSettings(config) {
  const own = isObject(config?.budget) ? config.budget : {};
  const merged = { ...DEFAULT_BUDGET, ...own };
  for (const key of ["five_hour", "seven_day"]) merged[key] = { ...DEFAULT_BUDGET[key], ...(isObject(own[key]) ? own[key] : {}) };
  return merged;
}

const worse = (a, b) => (LEVELS.indexOf(a) >= LEVELS.indexOf(b) ? a : b);

// The level of one window. A window whose reset has passed is spent no more: it reads as ok.
function windowLevel(win, limits, graceMinutes, nowS) {
  if (!win) return "ok";
  if (win.resets_at && win.resets_at <= nowS) return "ok";
  const level = win.pct >= limits.exhausted ? "exhausted" : win.pct >= limits.low ? "low" : win.pct >= limits.tight ? "tight" : "ok";
  const soon = win.resets_at && win.resets_at - nowS <= graceMinutes * 60;
  return level === "low" && soon ? "tight" : level;
}

// When an exhausted mark (from a rate-limit failure, stamped with the record's ts) stops counting: at the first
// 5-hour reset after the mark. If the record's reset time is from before the mark (the status line has not
// reported since that reset), it is out of date, and the mark holds for one 5-hour window instead. A weekly
// limit that is really spent still reads as exhausted from its own percentage. mode-core.ts has the same rule.
export const MARK_HOLD_S = 5 * 3600;
export function markEnd(usage) {
  const at = typeof usage?.ts === "number" ? usage.ts : 0;
  const reset = (usage?.five_hour ?? usage?.seven_day)?.resets_at;
  return typeof reset === "number" && reset > at ? reset : at + MARK_HOLD_S;
}

// { level, five_hour, seven_day, resets_at, known } for one provider's usage record.
export function levelOf(usage, settings, nowMs = Date.now(), { staleMinutes = null } = {}) {
  const nowS = Math.floor(nowMs / 1000);
  if (!isObject(usage)) return { level: "unknown", known: false };
  if (staleMinutes !== null && (!usage.ts || nowS - usage.ts > staleMinutes * 60) && !usage.exhausted) {
    return { level: "unknown", known: false, five_hour: usage.five_hour ?? null, seven_day: usage.seven_day ?? null };
  }
  const five = windowLevel(usage.five_hour, settings.five_hour, settings.grace_minutes, nowS);
  const week = windowLevel(usage.seven_day, settings.seven_day, settings.grace_minutes, nowS);
  let level = worse(five, week);
  // When the budget comes back: the reset of the window that sets the level (the weekly one only when it is
  // the worse), else the next reset of either.
  const driver = LEVELS.indexOf(week) > LEVELS.indexOf(five) ? usage.seven_day : usage.five_hour ?? usage.seven_day;
  const resets_at = driver?.resets_at && driver.resets_at > nowS ? driver.resets_at : null;
  // An exhausted mark from a rate-limit failure holds until the status line reports again after a reset
  // (it rewrites the record without the mark), or until the reset it knows of has passed.
  if (usage.exhausted && nowS < markEnd(usage)) level = "exhausted";
  return { level, known: true, five_hour: usage.five_hour ?? null, seven_day: usage.seven_day ?? null, resets_at };
}

// The providers the user approved at init. Claude is the session itself and always runs.
export function providers(config) {
  const codex = isObject(config?.providers?.codex) ? config.providers.codex : {};
  return { claude: { approved: true }, codex: { approved: codex.approved === true, model: typeof codex.model === "string" ? codex.model : null } };
}

// Everything a hook needs: each approved provider's level. Codex is null when not approved.
export function budgets(cwd, nowMs = Date.now()) {
  const config = readConfig(cwd);
  const settings = budgetSettings(config);
  const usage = readUsage();
  const approved = providers(config);
  const claude = levelOf(usage.claude, settings, nowMs, { staleMinutes: settings.stale_minutes });
  const codex = approved.codex.approved ? levelOf(codexUsage(), settings, nowMs) : null;
  return { claude, codex, codexModel: approved.codex.model, settings };
}

// "62% 5h (resets 15:40), 30% week" for one provider.
export function describe(b) {
  if (!b) return "not approved";
  const parts = [];
  const at = (s) => new Date(s * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
  if (b.five_hour) parts.push(`${Math.round(b.five_hour.pct)}% of 5h${b.five_hour.resets_at ? ` (resets ${at(b.five_hour.resets_at)})` : ""}`);
  if (b.seven_day) parts.push(`${Math.round(b.seven_day.pct)}% of week`);
  const usage = parts.length ? parts.join(", ") : "usage not reported";
  return `${b.level}: ${usage}`;
}

// The guidance each Claude level gives the session, one line.
export const ADVICE = {
  ok: "Work normally.",
  tight: "Prefer lower effort and smaller dispatches; keep the main session short.",
  low: "Checkpoint the ledger now; hand building to Codex if approved, else finish the current task and pause until the reset.",
  exhausted: "Claude's limit is reached: record state and stop; Claude Code continues after the reset.",
  unknown: "Usage not reported (it appears after the first reply on Pro/Max plans, through the status line); plan conservatively.",
};

import { readFileSync, existsSync, lstatSync, readdirSync } from "node:fs";
import { join, isAbsolute } from "node:path";
import { homedir } from "node:os";

export const ROLES = ["architect", "reasoner", "builder", "cross-reviewer", "judge", "bulk-reader", "boilerplate-writer"];

const PLUGIN_PREFIX = "gateway-router:";

// A bare role name or our plugin's prefix; another plugin's "x:builder" is not our builder.
export function roleOf(subagentType) {
  const name = String(subagentType ?? "");
  if (!name.includes(":")) return name;
  return name.startsWith(PLUGIN_PREFIX) ? name.slice(PLUGIN_PREFIX.length) : "";
}

export function readInput() {
  try {
    return JSON.parse(readFileSync(0, "utf8"));
  } catch {
    return null;
  }
}

// The tools that run a shell command in tool_input.command: Bash everywhere, PowerShell on Windows.
export const SHELL_TOOLS = ["Bash", "PowerShell"];
export const isShellTool = (name) => SHELL_TOOLS.includes(name);

export function isSubagent(input) {
  return Boolean(input?.agent_id);
}

export function gatesOff() {
  return process.env.GATEWAY_ROUTER_GATES === "off";
}

// CLAUDE_PROJECT_DIR is the project root; the input cwd follows a `cd`, so a subdirectory would switch the gates off.
export function projectDir(input) {
  return process.env.CLAUDE_PROJECT_DIR || input?.cwd || process.cwd();
}

// The session a hook or the ledger CLI runs for: the hook input names it, the environment does for Bash and
// hooks alike, and a subagent carries its parent's. null outside Claude Code or for an id unsafe in a path.
export function sessionOf(input) {
  const valid = (id) => typeof id === "string" && SESSION_ID.test(id);
  return [input?.session_id, process.env.CLAUDE_CODE_SESSION_ID].find(valid) ?? null;
}

export const sessionDir = (sid) => `${SESSIONS_DIR}/${sid}`;

// A choice or pointer file as this session reads it: its own when it has one, else the checkout's.
export function stateFile(cwd, sid, file) {
  if (!sid) return file;
  const own = `${sessionDir(sid)}/${file.split("/").pop()}`;
  return readChoice(cwd, own).absent ? file : own;
}

// The sessions that have a directory here. Their PID file pairs the sessions of one Claude process across a
// /clear. It is no proof that a session has ended: the number is the host's, and a sandboxed Bash cannot see it.
export function sessionIds(cwd) {
  try {
    // A link under sessions/ leads out of it and is no session.
    return readdirSync(join(cwd, SESSIONS_DIR), { withFileTypes: true })
      .filter((entry) => entry.isDirectory() && SESSION_ID.test(entry.name))
      .map((entry) => entry.name);
  } catch {
    return [];
  }
}

export function sessionPid(cwd, sid) {
  const pid = Number(readChoice(cwd, `${sessionDir(sid)}/${PID_FILE}`).value);
  return Number.isInteger(pid) && pid > 0 ? pid : null;
}

// The newest change in a session's directory, in ms since the epoch. Entries are read as links are, so a
// dangling choice has an age. When an age cannot be read the directory counts as just touched and stays.
export function sessionTouched(cwd, sid) {
  const dir = join(cwd, sessionDir(sid));
  try {
    return Math.max(lstatSync(dir).mtimeMs, ...readdirSync(dir).map((f) => lstatSync(join(dir, f)).mtimeMs));
  } catch {
    return Date.now();
  }
}

// Gates apply only where /gateway-router:init ran, so a user-wide install leaves every other project alone.
export function gatesInactive(input) {
  return !input || gatesOff() || !isInitialised(projectDir(input));
}

// The main-session gates (edits, large reads) apply where the main session only dispatches: the routed
// profile, and on a version 2 config every mode but direct.
export function skipGates(input) {
  if (isSubagent(input) || gatesInactive(input)) return true;
  const cwd = projectDir(input);
  if (profileOf(cwd) !== "routed") return true;
  return isPerTask(cwd) && choiceOf(cwd, sessionOf(input)).mode === "direct";
}

export function agentPath(role, cwd = process.cwd()) {
  return join(cwd, ".claude", "agents", `${role}.md`);
}

export const PROFILES = ["solo", "reviewed", "routed"];

export function configPath(cwd = process.cwd()) {
  return join(cwd, ".claude", "gateway-router.json");
}

// The config init writes, or null when it is missing or not a JSON object.
export function readConfig(cwd = process.cwd()) {
  try {
    const config = JSON.parse(readFileSync(configPath(cwd), "utf8"));
    return config && typeof config === "object" && !Array.isArray(config) ? config : null;
  } catch {
    return null;
  }
}

// No config, or one that cannot be read, means routed: the strictest profile, and what 0.7.0 projects are.
// A version 2 config has no profile: every role and the ledger are there, as in routed.
export function profileOf(cwd = process.cwd()) {
  const config = readConfig(cwd);
  return config?.version !== 2 && PROFILES.includes(config?.profile) ? config.profile : "routed";
}

// "native" means Claude's own tiers (Claude Enterprise, no gateway). Anything else is a gateway setup,
// which is also what a config from before this field existed means.
export function backendOf(cwd = process.cwd()) {
  return readConfig(cwd)?.backend === "native" ? "native" : "gateway";
}

// Version 2 of the config has no profile: the user picks a mode and the push review per task, and the
// config only holds what a new session starts with.
export const TASK_MODES = ["direct", "quick", "design", "build", "research"];
export const DEFAULT_MODES = ["direct", "auto"];
export const REVIEWS = ["on", "off"];
export const MODE_FILE = ".claude/briefs/MODE";
export const REVIEW_FILE = ".claude/briefs/REVIEW";
// A session start that takes a review-off pick away holds the file under this name meanwhile.
export const REVIEW_CLAIM = `${REVIEW_FILE}.reset`;
export const ACTIVE_FILE = ".claude/briefs/ACTIVE";
// Each Claude Code session keeps its own MODE, REVIEW and ACTIVE here, and the Claude process it runs in (PID).
// The files above, one per checkout, are what a session without its own file reads, as before this layout.
export const SESSIONS_DIR = ".claude/briefs/sessions";
export const PID_FILE = "PID";
const SESSION_ID = /^[A-Za-z0-9_-]{1,128}$/;
const MAX_CHOICE_BYTES = 64;
const MAX_POINTER_BYTES = 4096;
// The modes a ledger runs in; direct and quick have none.
const LEDGER_MODES = ["design", "build", "research"];
export const LEDGER_SUFFIX = ".ledger.json";

export function isPerTask(cwd = process.cwd()) {
  const config = readConfig(cwd);
  return config?.version === 2 && !("profile" in config) && DEFAULT_MODES.includes(config.defaultMode) && REVIEWS.includes(config.review);
}

// A config file that exists but cannot be read, or is neither a version 1 config with a profile init knows
// nor a version 2 config (which never carries a profile), is a hand edit gone wrong, not a missing setup:
// the push gate holds on it.
export function configInvalid(cwd = process.cwd()) {
  if (!existsSync(configPath(cwd))) return false;
  const config = readConfig(cwd);
  return config?.version === 2 ? !isPerTask(cwd) : !PROFILES.includes(config?.profile);
}

// One choice file: { absent }, { value } (trimmed, possibly empty) or { invalid }. A file that is there but
// cannot be read as a short regular file is invalid, never absent.
export function readChoice(cwd, file, maxBytes = MAX_CHOICE_BYTES) {
  const path = join(cwd, file);
  try {
    const stat = lstatSync(path);
    if (!stat.isFile() || stat.size > maxBytes) return { invalid: true };
    return { value: readFileSync(path, "utf8").trim() };
  } catch (e) {
    return e.code === "ENOENT" ? { absent: true } : { invalid: true };
  }
}

// A pointer file with something in it, readable as a pointer or not: the task it belongs to goes on.
export function hasPointer(cwd = process.cwd(), sid = null) {
  const pointer = readChoice(cwd, stateFile(cwd, sid, ACTIVE_FILE), MAX_POINTER_BYTES);
  return !pointer.absent && pointer.value !== "";
}

// A version 2 config, with or without valid values.
export function isVersion2(cwd = process.cwd()) {
  return readConfig(cwd)?.version === 2;
}

// The active ledger's mode: null with no pointer, undefined when the pointer leads to nothing readable.
function ledgerMode(cwd, file) {
  const pointer = readChoice(cwd, file, MAX_POINTER_BYTES);
  if (pointer.absent || pointer.value === "") return null;
  // Only a ledger file, which the ledger guard keeps from model writes, can set the mode.
  if (pointer.invalid || !pointer.value.endsWith(LEDGER_SUFFIX)) return undefined;
  try {
    const path = isAbsolute(pointer.value) ? pointer.value : join(cwd, pointer.value);
    const mode = JSON.parse(readFileSync(path, "utf8"))?.mode;
    return LEDGER_MODES.includes(mode) ? mode : undefined;
  } catch {
    return undefined;
  }
}

// The review pick. With no REVIEW but a claim on it, the pick is unknown for that instant and reads as on.
// A session's own REVIEW has no claim: a session start resets only the checkout's.
function readReview(cwd, sid) {
  const own = stateFile(cwd, sid, REVIEW_FILE);
  if (own !== REVIEW_FILE) return { ...readChoice(cwd, own), file: own };
  const toggled = readChoice(cwd, REVIEW_FILE);
  if (!toggled.absent) return toggled;
  if (!readChoice(cwd, REVIEW_CLAIM).absent) return { invalid: true, file: REVIEW_CLAIM };
  // No claim: one that ended between the two reads has left REVIEW as it should be.
  return readChoice(cwd, REVIEW_FILE);
}

// What applies to the task at hand on a version 2 config: { mode, review, modeFrom, reviewFrom, ledger, strict }.
// An active ledger sets the mode. A file that cannot be read gives the strict reading of what it decides
// (the mode: no main-session edits; the review: on) and strict names it, so a broken file never relaxes a gate.
// sid is the session asking: its own files apply, and the checkout's where it has none.
export function choiceOf(cwd = process.cwd(), sid = null) {
  const config = readConfig(cwd);
  const activeFile = stateFile(cwd, sid, ACTIVE_FILE);
  const modeFile = stateFile(cwd, sid, MODE_FILE);
  const fromLedger = ledgerMode(cwd, activeFile);
  const picked = readChoice(cwd, modeFile);
  let mode, modeFrom, modeBad, reviewBad;
  if (fromLedger === undefined) [mode, modeFrom, modeBad] = ["auto", "unreadable", activeFile];
  else if (fromLedger) [mode, modeFrom] = [fromLedger, "the active ledger"];
  else if (picked.absent) [mode, modeFrom] = [config.defaultMode, "the project default"];
  else if (picked.value === "" || picked.value === "auto") [mode, modeFrom] = ["auto", "picked"];
  else if (TASK_MODES.includes(picked.value)) [mode, modeFrom] = [picked.value, "picked"];
  else [mode, modeFrom, modeBad] = ["auto", "unreadable", modeFile];
  const toggled = readReview(cwd, sid);
  let review, reviewFrom;
  if (toggled.absent) [review, reviewFrom] = [config.review, "the project default"];
  else if (REVIEWS.includes(toggled.value)) [review, reviewFrom] = [toggled.value, "picked"];
  else [review, reviewFrom, reviewBad] = ["on", "unreadable", toggled.file ?? REVIEW_FILE];
  const claimed = reviewBad === REVIEW_CLAIM;
  const bad = [
    ...(modeBad ? [`${modeBad} cannot be read as a choice, so the main session does not edit.`] : []),
    ...(reviewBad && !claimed ? [`${reviewBad} cannot be read as a choice, so a push waits for a review.`] : []),
  ];
  // A claim can hold the user's pick, so it is never called a file to delete.
  const strict = [
    ...(bad.length ? [`${bad.join(" ")} Fix or delete the file.`] : []),
    ...(claimed ? [`${REVIEW_CLAIM} holds a review pick that a session start has not put back, so a push waits for a review. /gateway-review on|off sets it.`] : []),
  ];
  return { mode, review, modeFrom, reviewFrom, ledger: Boolean(fromLedger), strict: strict.length ? strict.join(" ") : null };
}

// The agents each profile renders. A role name counts as a role only where init wrote that agent.
export const PROFILE_ROLES = { solo: [], reviewed: ["cross-reviewer"], routed: ROLES };

export function rolesOf(cwd = process.cwd()) {
  return PROFILE_ROLES[profileOf(cwd)];
}

// What 0.7.0 init left: its builder agent and its block in CLAUDE.local.md. The ledger shim proves nothing:
// 0.7.0 wrote one at session start in any project that had an agent named builder.
export function isLegacyInit(cwd = process.cwd()) {
  if (!existsSync(agentPath("builder", cwd))) return false;
  try {
    return readFileSync(join(cwd, "CLAUDE.local.md"), "utf8").includes("<!-- gateway-router:start -->");
  } catch {
    return false;
  }
}

// Init's config file, or a 0.7.0 setup. A project's own builder agent alone is not ours.
export function isInitialised(cwd = process.cwd()) {
  return existsSync(configPath(cwd)) || isLegacyInit(cwd);
}

// Only the leading frontmatter, as Claude Code reads it; a `model:` line in the body means nothing.
function frontmatterModel(path) {
  if (!existsSync(path)) return null;
  const frontmatter = readFileSync(path, "utf8").match(/^---\r?\n([\s\S]*?)\r?\n---/);
  const match = frontmatter?.[1].match(/^model:\s*(\S+)/m);
  // YAML allows the value quoted.
  return match ? match[1].replace(/^["']|["']$/g, "") || null : null;
}

export function roleModel(role, cwd = process.cwd()) {
  return frontmatterModel(agentPath(role, cwd));
}

const SAFE_NAME = /^[A-Za-z0-9_-][A-Za-z0-9_.-]*$/;
const userDir = () => process.env.CLAUDE_CONFIG_DIR || join(homedir(), ".claude");

// Another plugin's agent ("plugin:agent") is defined in that plugin's install directory. undefined when the
// definition cannot be found: "this agent has no model" and "cannot tell" are different answers.
function pluginAgentModel(name, cwd) {
  const [plugin, agent, ...more] = name.split(":");
  if (more.length || !SAFE_NAME.test(plugin) || !SAFE_NAME.test(agent ?? "")) return undefined;
  try {
    const installed = JSON.parse(readFileSync(join(userDir(), "plugins", "installed_plugins.json"), "utf8")).plugins;
    const file = Object.entries(installed)
      .filter(([key]) => key.startsWith(`${plugin}@`))
      .flatMap(([, installs]) => installs)
      // The install Claude Code loads here: one scoped to this project wins over the user-wide one.
      .filter((install) => install.projectPath === cwd || !install.projectPath)
      .sort((a, b) => Boolean(b.projectPath) - Boolean(a.projectPath))
      .map((install) => join(String(install.installPath), "agents", `${agent}.md`))
      .find((path) => existsSync(path));
    return file ? frontmatterModel(file) : undefined;
  } catch {
    return undefined;
  }
}

// The model an agent's own definition names: null when it names none, undefined when the definition
// cannot be read. A project agent shadows a user agent of the same name, as in Claude Code.
export function agentFileModel(name, cwd) {
  if (name.includes(":")) return pluginAgentModel(name, cwd);
  if (!SAFE_NAME.test(name)) return null;
  return frontmatterModel(agentPath(name, cwd)) ?? frontmatterModel(join(userDir(), "agents", `${name}.md`));
}

// The text an Agent tool call returned, whatever shape the response has.
export function resultText(response) {
  if (typeof response === "string") return response;
  const content = response?.content;
  if (Array.isArray(content)) return content.map((c) => c?.text ?? "").join("\n");
  return typeof content === "string" ? content : "";
}

export function block(lines) {
  process.stderr.write(lines.join("\n") + "\n");
  process.exit(2);
}

// ponytail: gateway naming convention (smart-router, adaptive-router on the POC gateway, aiven-model on AI Gateway); read the model list if aliases stop following it
export function isAutoRouter(alias) {
  const bare = String(alias ?? "").replace(/\[[^\]]*\]$/, "");
  return /-router$/.test(bare) || bare === "aiven-model";
}

// The gateway echoes the requested alias as the response model, so the transcript
// records which alias the main session actually ran on, whatever settings said.
// ponytail: reads the whole transcript per dispatch; tail-read it if sessions reach hundreds of MB.
// Returns null until Claude Code has written a main turn, so a brand-new session's first dispatch goes unchecked.
export function mainSessionModel(transcriptPath) {
  const model = (entry) => entry.message?.model;
  const entry = lastMainTurn(transcriptPath, (e) => model(e) && model(e) !== "<synthetic>");
  return entry ? model(entry) : null;
}

// Tokens the main session sent on its latest turn: what its context costs now, cache included.
export function mainContextTokens(transcriptPath) {
  const usage = lastMainTurn(transcriptPath, (e) => e.message?.usage?.input_tokens !== undefined)?.message.usage;
  if (!usage) return null;
  return (usage.input_tokens ?? 0) + (usage.cache_read_input_tokens ?? 0) + (usage.cache_creation_input_tokens ?? 0);
}

function lastMainTurn(transcriptPath, matches) {
  let lines;
  try {
    lines = readFileSync(transcriptPath, "utf8").split("\n");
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
    if (entry?.type === "assistant" && !entry.isSidechain && matches(entry)) return entry;
  }
  return null;
}

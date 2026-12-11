// Writes the gateway-router project files: the config, the seven role agents, the ledger shim, settings.local.json
// env, the CLAUDE.local.md block, and keeps them (plus .claude/briefs/) out of git through .git/info/exclude,
// never the shared .gitignore. No network. Usage:
//   node render.mjs --project DIR --base-url URL [--backend gateway] [--default-mode direct|auto] [--review on|off]
//        [--gates on|off] [--preset recommended] [--main A] [--architect A] [--reasoner A] [--builder A]
//        [--cross-reviewer A] [--judge A] [--bulk-reader A] [--boilerplate-writer A]
//        [--model-info FILE] [--dry-run [--options]] [--force]
//   node render.mjs --project DIR --backend native [--default-mode ...] [--review ...] [--preset recommended] [slot flags] [--dry-run]
//   node render.mjs --project DIR --remove
// limit-router: --codex on|off approves Codex (the user's ChatGPT plan) for handoffs, --codex-model names its model,
// --ntfy <topic>|off sets phone notifications, --status-line on|off installs the usage status line (default on).
// A rerun keeps each of these unless its flag is given.
// The mode and the push review are picked per task; the config only holds what a new session starts with.
// A rerun keeps the stored start mode and review unless a flag gives them. A version 1 config (it has a profile)
// moves to version 2 with MIGRATED_PROFILE below.
// --backend native is Claude Enterprise or any plan without a gateway: a slot names a Claude tier (opus, sonnet,
// haiku, fable), nothing is fetched or validated against a gateway, and no gateway env keys are written.
// A slot's alias comes from its flag, else the preset, else the config an earlier run wrote. FILE is the
// gateway's model list JSON, /v1/model/info or /v1/models (models.mjs --json; /dev/stdin works); with it every
// alias is checked against the gateway. --options adds, to a dry run, the aliases init offers for each slot.
// In a session aiven-ai-gateway launched, the launcher sets the gateway and the tier models: see launcherSets.
import { readFileSync, writeFileSync, mkdirSync, existsSync, rmSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { execFileSync } from "node:child_process";
import { homedir } from "node:os";
import {
  ROLES,
  DEFAULT_MODES,
  REVIEWS,
  isAutoRouter,
  isLegacyInit,
  isPerTask,
  agentPath,
  configPath,
  readConfig,
} from "../../hooks/common.mjs";
import { writeShim, SHIM_HEADER } from "../../hooks/ledger.mjs";
import { writeToolShims, shimFile, isOurToolShim, TOOL_SHIMS } from "../../hooks/shims.mjs";
import { normalize, priced } from "./models.mjs";
import { perTaskBlock, EFFORT_RUBRIC, START, END } from "./block.mjs";

const SLOTS = ["main", ...ROLES];
const VALUE_FLAGS = ["project", "base-url", "backend", "gates", "default-mode", "review", "preset", "model-info", "codex", "codex-model", "ntfy", "status-line", ...SLOTS];
const BACKENDS = ["gateway", "native"];
const NATIVE_TIERS = ["opus", "sonnet", "haiku", "fable"];
const BOOLEAN_FLAGS = ["dry-run", "force", "remove", "options"];
// What a version 1 profile becomes: the start mode and the push review a new session gets.
const MIGRATED_PROFILE = {
  solo: { defaultMode: "direct", review: "off" },
  reviewed: { defaultMode: "direct", review: "on" },
  routed: { defaultMode: "auto", review: "off" },
};
// Built-in candidates per slot, used for a slot no gateway alias is tagged for; the first one the gateway
// serves wins. "main-edits" is the main slot when a new session starts in direct, where the main session edits code itself.
// Design runs on the frontier model at an effort sized to the task; building and volume run on cheap models;
// review runs on another vendor.
// A candidate is a family: AI Gateway (ai.aiven.io) serves it under a name with a version, and the newest one
// it serves is taken (see served).
const BUILT_IN = {
  main: ["claude-haiku", "deepseek-flash", "glm-fast", "claude-sonnet"],
  "main-edits": ["claude-sonnet", "claude-opus", "claude-haiku"],
  architect: ["claude-fable", "claude-opus", "gpt-sol", "claude-sonnet"],
  reasoner: ["claude-opus", "claude-fable", "gpt-sol", "gpt-astra"],
  builder: ["deepseek-flash", "glm-fast", "claude-haiku", "claude-sonnet"],
  "cross-reviewer": ["gpt-astra", "gpt-sol", "gpt-terra", "gemini-flash"],
  judge: ["claude-opus", "gpt-sol", "claude-fable", "gpt-astra"],
  "bulk-reader": ["verda", "deepseek-flash", "claude-haiku", "gpt-luna"],
  "boilerplate-writer": ["deepseek-flash", "claude-haiku", "verda", "gpt-luna"],
};
// The recommendation without a gateway: the frontier tier designs and reviews at an effort sized to the task
// (on the AA index fable at low or medium effort is level with opus at high or xhigh), the cheap tier builds and reads.
const NATIVE_BUILT_IN = {
  main: ["sonnet"],
  "main-edits": ["sonnet"],
  architect: ["fable"],
  reasoner: ["opus"],
  // Code worth keeping is written on sonnet; haiku only reads and fills patterns.
  builder: ["sonnet"],
  "cross-reviewer": ["fable"],
  judge: ["opus"],
  "bulk-reader": ["haiku"],
  "boilerplate-writer": ["haiku"],
};
const ONE_MILLION = 1_000_000;
const TEMPLATES = join(dirname(fileURLToPath(import.meta.url)), "templates", "agents");
// The last line of every agent file init writes: how a rerun and --remove tell our files from the user's.
const GENERATED = "<!-- gateway-router:generated -->";
const ENV_KEYS = [
  "ANTHROPIC_BASE_URL",
  "ANTHROPIC_MODEL",
  "ANTHROPIC_DEFAULT_OPUS_MODEL",
  "ANTHROPIC_DEFAULT_SONNET_MODEL",
  "ANTHROPIC_DEFAULT_HAIKU_MODEL",
  "ANTHROPIC_DEFAULT_FABLE_MODEL",
  "GATEWAY_ROUTER_GATES",
];
const TIER_KEYS = ENV_KEYS.filter((key) => key.startsWith("ANTHROPIC_DEFAULT_"));
// Rules are only ever added (see writeExclude).
const localPaths = () => [
  ...ROLES.map((role) => `.claude/agents/${role}.md`),
  ".claude/settings.local.json",
  ".claude/gateway-router.json",
  ".claude/briefs/",
  ".claude/ledger.mjs",
  ".claude/handoff.mjs",
  ".claude/usage-status.mjs",
  "CLAUDE.local.md",
];
const EXCLUDE_HEADER = "# gateway-router: local Claude Code setup, not shared";

function fail(message) {
  process.stderr.write(`render.mjs: ${message}\n`);
  process.exit(1);
}

const note = (message) => process.stderr.write(`note: ${message}\n`);

function parseArgs(argv) {
  const args = {};
  for (let i = 0; i < argv.length; i++) {
    const key = argv[i].replace(/^--/, "");
    if (key === "profile") fail("--profile is gone: the mode and the push review are picked per task. Use --default-mode direct|auto for what a new session starts in, and --review on|off for the push review default.");
    if (BOOLEAN_FLAGS.includes(key)) {
      args[key] = true;
      continue;
    }
    if (!VALUE_FLAGS.includes(key) || argv[i + 1] === undefined) fail(`unknown or valueless flag --${key}`);
    args[key] = argv[++i];
  }
  if (!args.project) fail("missing --project");
  return args;
}

// The gateway's alias table: input limits, the set of aliases, and the aliases whose requests lose reasoning effort.
function modelInfo(path) {
  if (!path) return null;
  let json;
  try {
    json = JSON.parse(readFileSync(path, "utf8"));
  } catch {
    fail(`--model-info ${path} is not gateway model list JSON`);
  }
  let rows;
  try {
    rows = normalize(json);
  } catch (err) {
    fail(`--model-info ${path}: ${err.message}`);
  }
  // AI Gateway's /v1/models carries neither tags nor drop params; only the LiteLLM shape (model_name) has them.
  const litellm = json.data.filter((m) => m?.model_name);
  const dropped = (m) => m.litellm_params?.additional_drop_params;
  return {
    limits: new Map(rows.map((r) => [r.alias, r.contextWindow])),
    aliases: new Set(rows.map((r) => r.alias)),
    rows: new Map(rows.map((r) => [r.alias, r])),
    ranks: slotRanks(litellm),
    dropsEffort: new Set(
      litellm.filter((m) => Array.isArray(dropped(m)) && dropped(m).includes("reasoning_effort")).map((m) => m.model_name),
    ),
  };
}

// The gateway can say which aliases it recommends for a slot, so the recommendation follows the gateway and
// not this file: model_info.gateway_router = {"architect": 1, "judge": 2} on an alias, lower rank first.
function slotRanks(data) {
  const ranks = new Map();
  for (const m of data) {
    const tags = m.model_info?.gateway_router;
    if (!tags || typeof tags !== "object") continue;
    for (const [slot, rank] of Object.entries(tags)) {
      if (typeof rank !== "number" || !Number.isFinite(rank)) continue;
      ranks.set(slot, [...(ranks.get(slot) ?? []), { alias: m.model_name, rank }]);
    }
  }
  return new Map([...ranks].map(([slot, list]) => [slot, list.sort((a, b) => a.rank - b.rank).map((entry) => entry.alias)]));
}

// A slot's recommended aliases, best first, and where the list came from.
function candidates(slot, defaultMode, info) {
  const key = slot === "main" && defaultMode === "direct" ? "main-edits" : slot;
  if (!info) return { options: NATIVE_BUILT_IN[key], source: "claude tiers" };
  const tagged = info.ranks.get(key);
  return tagged?.length ? { options: tagged, source: "gateway" } : { options: BUILT_IN[key], source: "built-in list" };
}

// An alias is a family name with a version in it: "claude-sonnet-5-5" and "gpt-6.2-sol" are "claude-sonnet" and
// "gpt-sol". A part of four or more digits is a snapshot date, not a version; a date at the end written
// 2026-12-10 is read as one part.
const VERSION_PART = /^v?\d+(\.\d+)*$/;
const DATE_PART = /^\d{4,}$/;
function family(alias) {
  const parts = alias.replace(/-(\d{4})-(\d{2})-(\d{2})$/, "-$1$2$3").split("-");
  return {
    name: parts.filter((part) => !VERSION_PART.test(part)).join("-"),
    version: parts.filter((part) => VERSION_PART.test(part) && !DATE_PART.test(part)).flatMap((part) => part.replace(/^v/, "").split(".").map(Number)),
    date: Number(parts.find((part) => DATE_PART.test(part)) ?? Infinity),
  };
}

// The newest version first. Of one version, the alias with no date first, since it follows the newest snapshot,
// then the later date.
function byNewest(a, b) {
  const [x, y] = [family(a), family(b)];
  for (let i = 0; i < Math.max(x.version.length, y.version.length); i++) {
    const diff = (y.version[i] ?? -1) - (x.version[i] ?? -1);
    if (diff) return diff;
  }
  return x.date === y.date ? 0 : y.date - x.date;
}

// The alias this gateway serves for a candidate: the candidate itself, else the newest alias of its family.
function served(candidate, info) {
  if (info.aliases.has(candidate)) return candidate;
  const { name } = family(candidate);
  return [...info.aliases].filter((alias) => family(alias).name === name).sort(byNewest)[0];
}

const firstServed = (options, info) => (info ? options.map((candidate) => served(candidate, info)).find(Boolean) : options[0]);

function recommend(slot, defaultMode, info) {
  const { options, source } = candidates(slot, defaultMode, info);
  const alias = firstServed(options, info);
  if (!alias) {
    fail(`no recommended candidate for --${slot} is an alias on this gateway (${options.join(", ")}); pass --${slot} <alias>`);
  }
  return [alias, `recommended, ${source}`];
}

// One slot's alias and where it came from: its flag, the preset, the config, or the role it follows.
function pick(slot, defaultMode, args, config, info, models, backend) {
  if (args[slot]) return [args[slot], "flag"];
  if (args.preset) return recommend(slot, defaultMode, info);
  const kept = config?.models?.[slot];
  if (typeof kept === "string" && kept) return [kept, "kept"];
  // A version 1 setup that moves to version 2 lacks the slots its profile never had: recommend those, keep the rest.
  // On a gateway that takes the model list: without it there is nothing to recommend from.
  if (config && (info || backend === "native")) return recommend(slot, defaultMode, info);
  // A dry run with no model list only shows what is stored; it must not fail before the user chose anything.
  if (config && args["dry-run"]) return ["(not set)", "new: recommended once the model list is given"];
  if (config) fail(`--${slot} is new for this setup: pass --${slot} <alias>, or --model-info so one can be recommended`);
  if (slot === "reasoner") return [models.architect, "same as architect"];
  if (slot === "judge") return [models.reasoner, "same as reasoner"];
  fail(`missing --${slot}`);
}

// A 0.7.0 setup kept its gate choice only as an env key; an upgrade must not switch the gates back on.
function legacyGates(project) {
  const env = readSettings(join(project, ".claude", "settings.local.json")).env ?? {};
  return env.GATEWAY_ROUTER_GATES === "off" ? "off" : "on";
}

// The start mode and review a stored setup stands for: its own, a version 1 profile's, or a 0.7.0 setup's.
function storedChoice(project, config) {
  if (!config) return isLegacyInit(project) ? MIGRATED_PROFILE.routed : {};
  if (isPerTask(project)) return { defaultMode: config.defaultMode, review: config.review };
  return MIGRATED_PROFILE[config.profile] ?? {};
}

function oneOf(flag, value, allowed) {
  if (!allowed.includes(value)) fail(`--${flag} must be ${allowed.join(" or ")}, got "${value}"`);
  return value;
}

function resolve(args, config, info) {
  const backend = args.backend ?? config?.backend ?? "gateway";
  if (!BACKENDS.includes(backend)) fail(`--backend must be one of ${BACKENDS.join(", ")}, got "${backend}"`);
  if (backend === "native" && (args["base-url"] || args["model-info"])) {
    fail("--base-url and --model-info belong to the gateway backend; drop them, or pass --backend gateway");
  }
  if (backend === "gateway" && !args["base-url"] && !args["dry-run"]) fail("missing --base-url");
  // Aliases kept from a setup on the other backend mean nothing here.
  const prior = (config?.backend ?? "gateway") === backend ? config : null;
  const stored = storedChoice(args.project, config);
  const defaultMode = oneOf("default-mode", args["default-mode"] ?? stored.defaultMode ?? "direct", DEFAULT_MODES);
  const review = oneOf("review", args.review ?? stored.review ?? "on", REVIEWS);
  const gates = oneOf("gates", args.gates ?? config?.gates ?? legacyGates(args.project), ["on", "off"]);
  if (args.preset && args.preset !== "recommended") fail(`--preset must be recommended, got "${args.preset}"`);
  if (args.preset && !info && backend === "gateway") fail("--preset needs --model-info, to pick aliases this gateway serves");
  const models = {};
  const sources = {};
  for (const slot of SLOTS) [models[slot], sources[slot]] = pick(slot, defaultMode, args, prior, info, models, backend);
  for (const [slot, alias] of Object.entries(models)) {
    if (isAutoRouter(alias)) {
      fail(
        `--${slot} ${alias} is an auto-router. The gateway binds a Claude Code session on an auto-router and routes every role agent through it, so no role keeps its pinned model. Pick a pinned alias.`,
      );
    }
    if (backend === "native" && !NATIVE_TIERS.includes(alias)) {
      fail(`--${slot} ${alias} is not a Claude tier. Tiers: ${NATIVE_TIERS.join(", ")}`);
    }
    if (info && !info.aliases.has(alias)) {
      fail(`--${slot} ${alias} is not an alias on this gateway. Aliases: ${[...info.aliases].sort().join(", ")}`);
    }
  }
  if (args.options && !info && backend === "gateway") fail("--options needs --model-info, to list aliases this gateway serves");
  return { backend, defaultMode, review, gates, models, sources, otherMain: otherMain(defaultMode, info, backend), launcher: launcherSets(backend, defaultMode, args["base-url"]), ...limitChoices(args, config) };
}

// limit-router's choices: which providers may run work, phone notifications, and the usage status line.
// Nothing runs on Codex unless the user said yes here; a rerun keeps the earlier answer.
function limitChoices(args, config) {
  const prior = config?.providers?.codex ?? {};
  const approved = args.codex ? oneOf("codex", args.codex, ["on", "off"]) === "on" : prior.approved === true;
  const model = args["codex-model"] ?? (typeof prior.model === "string" ? prior.model : null);
  if (model !== null && !/^[A-Za-z0-9._:-]{1,64}$/.test(model)) fail(`--codex-model "${model}" is not a model name`);
  if (args["codex-model"] && !approved) fail("--codex-model needs --codex on");
  const ntfy = args.ntfy === undefined ? (config?.notify?.ntfy ?? null) : args.ntfy === "off" ? null : args.ntfy;
  if (ntfy !== null && !/^[A-Za-z0-9_-]{6,64}$/.test(ntfy)) fail(`--ntfy must be a topic of 6 to 64 letters, digits, - or _, or off; got "${ntfy}"`);
  const statusLine = oneOf("status-line", args["status-line"] ?? (config?.statusLine?.installed === false ? "off" : "on"), ["on", "off"]);
  return { providers: { claude: { approved: true }, codex: { approved, model: approved ? model : null } }, ntfy, statusLine };
}

// A session aiven-ai-gateway launched has the gateway's url and a blank token (models.mjs reads its key file).
// The launcher sets the gateway, the model of each tier and the session's own model there, from what the user
// picked in its setup. The same keys in the project's settings would override those picks, so init leaves them:
// the tiers when the session carries all four, the session's model when it edits (in auto it must be a router).
function launcherSets(backend, defaultMode, baseUrl) {
  const url = process.env.ANTHROPIC_BASE_URL;
  const launched = backend === "gateway" && Boolean(url) && !process.env.ANTHROPIC_AUTH_TOKEN;
  const bare = (text) => text.replace(/\/+$/, "");
  return {
    gateway: launched,
    tiers: launched && TIER_KEYS.every((key) => process.env[key]),
    main: launched && defaultMode === "direct",
    otherUrl: launched && Boolean(baseUrl) && bare(baseUrl) !== bare(url),
  };
}

function launcherNote(plan) {
  const { gateway, tiers, main, otherUrl } = plan.launcher;
  if (!gateway) return;
  // Neither url is printed: one may carry a credential.
  if (otherUrl) note("--base-url is not the gateway this session was launched on. Init left the gateway to the launcher and did not apply --base-url; launch a session on the other gateway to set up for it");
  const left = ["the gateway", ...(tiers ? ["the model of each tier (opus, fable, sonnet, haiku)"] : []), ...(main ? ["this session's own model"] : [])];
  note(`aiven-ai-gateway launched this session and sets ${left.join(", ")}. Init leaves those to the launcher and writes none of them to .claude/settings.local.json; the seven roles run on the aliases above`);
}

// The pick, then what else is recommended for the slot, three at most: the aliases init offers for it.
function shortlist(slot, plan, info) {
  const { options } = candidates(slot, plan.defaultMode, info);
  const others = info ? options.map((candidate) => served(candidate, info)).filter((alias) => alias && !isAutoRouter(alias)) : [...options, ...NATIVE_TIERS];
  return [...new Set([plan.models[slot], ...others])].slice(0, 3);
}

function described(alias, info) {
  const row = info?.rows.get(alias);
  return row ? `${alias} (${priced(row)}, ${row.contextWindow ?? "?"} tokens)` : alias;
}

// The main model for the other start mode, for the block's /model hint; undefined when nothing is recommended or served.
function otherMain(defaultMode, info, backend) {
  if (!info && backend !== "native") return undefined;
  return firstServed(candidates("main", defaultMode === "direct" ? "auto" : "direct", info).options, info);
}

function printPlan(plan, info, withOptions) {
  for (const [label, value] of [["backend", plan.backend], ["start mode", plan.defaultMode], ["review", plan.review], ["gates", plan.gates], ["codex", plan.providers.codex.approved ? `approved${plan.providers.codex.model ? ` (${plan.providers.codex.model})` : " (its default model)"}` : "not approved"], ["notify", plan.ntfy ? `ntfy topic ${plan.ntfy}` : "off"], ["usage line", plan.statusLine]]) {
    console.log(`${label.padEnd(10)} ${value}`);
  }
  // The session's own model is not init's to set when the launcher set it.
  const asked = SLOTS.filter((slot) => !(slot === "main" && plan.launcher.main));
  if (plan.launcher.main) console.log(`${"main".padEnd(19)} ${"(launcher)".padEnd(18)} the session keeps the model the launcher set`);
  for (const slot of asked) console.log(`${slot.padEnd(19)} ${plan.models[slot].padEnd(18)} ${plan.sources[slot]}`);
  if (!withOptions) return;
  for (const slot of asked) console.log(`options ${slot}: ${shortlist(slot, plan, info).map((alias) => described(alias, info)).join("; ")}`);
}

function effortNotes(plan, info) {
  if (!info) return;
  for (const slot of SLOTS) {
    if (info.dropsEffort.has(plan.models[slot])) {
      note(`${slot} runs on ${plan.models[slot]}, where the gateway drops reasoning effort; effort settings do nothing for it`);
    }
  }
}

// Claude Code assumes 200K for model ids it does not recognise, so subagents and the main session
// on gateway aliases compact constantly. "[1m]" declares 1M; Claude Code strips it before the request.
// Without model info (a rerun that only changes the gates, say) the aliases a past run saw at 1M are kept in the config.
function withWindow(alias, info, windows) {
  const big = info ? info.limits.get(alias) >= ONE_MILLION : windows.includes(alias);
  return big ? `${alias}[1m]` : alias;
}

function claudeIds(models, info, windows) {
  const { main, ...roles } = models;
  return {
    main: withWindow(main, info, windows),
    roles: Object.fromEntries(Object.entries(roles).map(([role, alias]) => [role, withWindow(alias, info, windows)])),
  };
}

// The marker counts only as the file's last line, where init writes it.
const isGenerated = (path) => readFileSync(path, "utf8").trimEnd().endsWith(GENERATED);
const hasGeneratedAgent = (project) => ROLES.some((role) => existsSync(agentPath(role, project)) && isGenerated(agentPath(role, project)));

// Runs before anything is written: an agent file we did not write is the user's or their team's.
// A 0.7.0 project (its block in CLAUDE.local.md, no config) has our files without the marker, so those may be replaced.
function guardAgents(project, legacy, force) {
  if (force || legacy) return;
  const foreign = ROLES.map((role) => agentPath(role, project)).filter((path) => existsSync(path) && !isGenerated(path));
  if (foreign.length) {
    fail(`refusing to overwrite agents this plugin did not write: ${foreign.join(", ")}. Rename them, or rerun with --force to replace them.`);
  }
}

function writeAgents(project, ids, helperModel) {
  const dir = join(project, ".claude", "agents");
  mkdirSync(dir, { recursive: true });
  for (const role of ROLES) {
    const body = readFileSync(join(TEMPLATES, `${role}.md`), "utf8")
      .replaceAll("{{MODEL}}", ids[role])
      .replaceAll("{{HELPER_MODEL}}", helperModel)
      .replaceAll("{{EFFORT_RUBRIC}}", EFFORT_RUBRIC);
    const target = join(dir, `${role}.md`);
    writeFileSync(target, `${body.trimEnd()}\n\n${GENERATED}\n`);
    console.log(target);
  }
}

function readJson(path) {
  if (!existsSync(path)) return {};
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    fail(`${path} is not valid JSON`);
  }
}

const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);

// A settings file init reads or rewrites: an object, with an object under env when it has one.
function readSettings(path) {
  const settings = readJson(path);
  if (!isObject(settings) || (settings.env !== undefined && !isObject(settings.env))) {
    fail(`${path} must hold a JSON object${isObject(settings) ? ' with an object under "env"' : ""}`);
  }
  return settings;
}

// Only keys init writes, with string values: the config is a file anyone can edit, and what it says here ends
// up in the settings file.
const ourStrings = (record) =>
  Object.fromEntries(Object.entries(isObject(record) ? record : {}).filter(([key, value]) => ENV_KEYS.includes(key) && typeof value === "string"));

// The env keys an earlier run wrote, each with the values it may have left there: what the last run wrote,
// and what the run before it wrote, in case the last one stopped between saving this record and saving the
// settings. Only the config says so; a config without the record owns nothing. A setup from before there was
// a config (legacy) owned every key a gateway setup writes, with a value that cannot be checked.
function ownedEnv(config, legacy) {
  if (!config) return Object.fromEntries((legacy ? ENV_KEYS : []).map((key) => [key, undefined]));
  const [last, earlier] = [ourStrings(config.env), ourStrings(config.envBefore)];
  return Object.fromEntries(
    [...new Set([...Object.keys(last), ...Object.keys(earlier)])].map((key) => [key, [last[key], earlier[key]].filter((v) => v !== undefined)]),
  );
}

// env without what init wrote: a key still holding a written value goes back to the value it displaced,
// or goes; a key the user has changed since is theirs and stays.
function release(env, owned, displaced) {
  const next = { ...env };
  for (const [key, written] of Object.entries(owned)) {
    if (!(key in next) || (written !== undefined && !written.includes(next[key]))) continue;
    if (key in displaced) next[key] = displaced[key];
    else delete next[key];
  }
  return next;
}

function moveEnvOutOfSharedSettings(project) {
  const path = join(project, ".claude", "settings.json");
  const settings = readSettings(path);
  const moved = ENV_KEYS.filter((key) => key in (settings.env ?? {}));
  if (moved.length === 0) return;
  const env = Object.fromEntries(Object.entries(settings.env).filter(([key]) => !ENV_KEYS.includes(key)));
  const { env: _dropped, ...rest } = settings;
  writeFileSync(path, JSON.stringify(Object.keys(env).length ? { ...rest, env } : rest, null, 2) + "\n");
  process.stderr.write(`note: moved ${moved.join(", ")} from ${path} to .claude/settings.local.json\n`);
}

// Every run first takes back what the last one wrote, then writes its own keys, so a switch of backend leaves
// no gateway key behind and --remove can restore what was there before init. Returns the new settings file
// and the record of it; the caller saves the record first, so a run that stops in between can be repeated.
function planSettings(project, { backend, gates, launcher }, baseUrl, ids, owned, displacedBefore) {
  const path = join(project, ".claude", "settings.local.json");
  const settings = readSettings(path);
  const before = release(settings.env ?? {}, owned, displacedBefore);
  const sharedGatesOff = readSettings(join(project, ".claude", "settings.json")).env?.GATEWAY_ROUTER_GATES === "off";
  // No gateway: a tier is the Claude model itself, so only the main session's model is set.
  const written = {
    ...(backend === "gateway" && !launcher.gateway ? { ANTHROPIC_BASE_URL: baseUrl } : {}),
    ...(backend === "gateway" && !launcher.tiers
      ? {
          ANTHROPIC_DEFAULT_OPUS_MODEL: ids.roles.architect,
          ANTHROPIC_DEFAULT_SONNET_MODEL: ids.roles.builder,
          ANTHROPIC_DEFAULT_HAIKU_MODEL: ids.roles["bulk-reader"],
          ANTHROPIC_DEFAULT_FABLE_MODEL: ids.roles.architect,
        }
      : {}),
    ...(launcher.main ? {} : { ANTHROPIC_MODEL: ids.main }),
    // Gates on writes nothing unless the project's own settings, local or shared, switch them off: then the
    // local file has to say so, since it wins over the shared one.
    ...(gates === "off" ? { GATEWAY_ROUTER_GATES: "off" } : "GATEWAY_ROUTER_GATES" in before || sharedGatesOff ? { GATEWAY_ROUTER_GATES: "on" } : {}),
  };
  // What the settings hold now of ours, kept in the record until the next run has written its own.
  const earlier = Object.fromEntries(
    Object.entries(owned).filter(([key, values]) => values?.includes(settings.env?.[key])).map(([key]) => [key, settings.env[key]]),
  );
  // A value given back and not written over stays on record with the key, or the next run would take it for ours.
  const displaced = Object.fromEntries(Object.entries(before).filter(([key]) => key in written || key in earlier));
  // A file left with nothing in it is not written: text is null, and the caller removes the file.
  const { env: _old, ...rest } = settings;
  const env = { ...before, ...written };
  const next = Object.keys(env).length ? { ...rest, env } : rest;
  return { path, text: Object.keys(next).length ? JSON.stringify(next, null, 2) + "\n" : null, written, displaced, earlier };
}

// The usage status line (limit-router): the only place Claude Code reports the plan's usage. A status line the
// project or the user had is kept: its command is recorded and the usage script runs it first.
const ourStatusCommand = (project) => `node "${shimFile(project, "usage-status.mjs").replace(/\\/g, "/")}"`;
const isOurStatusLine = (line) => isObject(line) && typeof line.command === "string" && line.command.includes("usage-status.mjs");

// settings is the local settings object about to be written; returns it with the statusLine set or released,
// and the record for the config.
function planStatusLine(project, plan, config, settings) {
  const prior = isObject(config?.statusLine) ? config.statusLine : {};
  const local = settings.statusLine;
  const { statusLine: _drop, ...rest } = settings;
  const restored = prior.localBefore ? { ...rest, statusLine: prior.localBefore } : rest;
  if (plan.statusLine === "off") return { settings: isOurStatusLine(local) ? restored : settings, record: { installed: false } };
  if (isOurStatusLine(local)) return { settings: { ...rest, statusLine: { ...local, command: ourStatusCommand(project) } }, record: { ...prior, installed: true } };
  const shared = readSettings(join(project, ".claude", "settings.json")).statusLine;
  const user = readJson(join(process.env.CLAUDE_CONFIG_DIR || join(homedir(), ".claude"), "settings.json"))?.statusLine;
  const wrapped = [local, shared, user].find((line) => isObject(line) && line.type === "command" && typeof line.command === "string" && !isOurStatusLine(line))?.command ?? null;
  if (wrapped) note(`kept your status line: the usage line runs "${wrapped}" and adds the budget after it`);
  return { settings: { ...rest, statusLine: { type: "command", command: ourStatusCommand(project) } }, record: { installed: true, wrapped, localBefore: local ?? null } };
}

const shimPath = (project) => join(project, ".claude", "ledger.mjs");
const isOurShim = (path) => readFileSync(path, "utf8").startsWith(SHIM_HEADER);

// Keeps what the user added by hand (routes); everything init decides is replaced.
function writeConfig(project, plan, windows, env) {
  const path = configPath(project);
  const { profile: _old, ...kept } = readConfig(project) ?? {};
  const config = { ...kept, version: 2, backend: plan.backend, defaultMode: plan.defaultMode, review: plan.review, gates: plan.gates, models: plan.models, windows, env: env.written, envBefore: env.earlier, displaced: env.displaced, providers: plan.providers, notify: plan.ntfy ? { ...(kept.notify ?? {}), ntfy: plan.ntfy } : undefined, statusLine: env.statusLine };
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, JSON.stringify(config, null, 2) + "\n");
  console.log(path);
}

function stripBlock(current) {
  const start = current.indexOf(START);
  const end = current.indexOf(END);
  if (start === -1 || end === -1) return current;
  const rest = (current.slice(0, start).trimEnd() + current.slice(end + END.length)).trimEnd();
  return rest ? rest + "\n" : "";
}

function upsertBlock(current, block) {
  const start = current.indexOf(START);
  const end = current.indexOf(END);
  return start !== -1 && end !== -1
    ? current.slice(0, start) + block + current.slice(end + END.length)
    : current.trimEnd() + (current ? "\n\n" : "") + block + "\n";
}

function writeClaudeMd(project, plan) {
  const shared = join(project, "CLAUDE.md");
  const sharedText = existsSync(shared) ? readFileSync(shared, "utf8") : "";
  if (sharedText.includes(START)) {
    writeFileSync(shared, stripBlock(sharedText));
    process.stderr.write(`note: moved the gateway-router block from ${shared} to CLAUDE.local.md\n`);
  }
  const path = join(project, "CLAUDE.local.md");
  writeFileSync(path, upsertBlock(existsSync(path) ? readFileSync(path, "utf8") : "", perTaskBlock(plan)));
  console.log(path);
}

function git(project, ...args) {
  try {
    return execFileSync("git", ["-C", project, ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch {
    return null;
  }
}

// The exclude file keeps one block of ours, the header and the entries under it; everything around it is the user's.
function splitExclude(current) {
  const lines = current.split("\n");
  const start = lines.indexOf(EXCLUDE_HEADER);
  if (start === -1) return { before: current.trimEnd(), mine: [], after: "" };
  // Only a line init could have written is ours; a rule the user added under the block stays.
  // (Lines carry the project's path inside the repository, so one written from another subproject is ours too.)
  const ours = (line) => localPaths().some((p) => line.startsWith("/") && line.endsWith(`/${p}`));
  let end = start + 1;
  while (end < lines.length && ours(lines[end])) end++;
  return { before: lines.slice(0, start).join("\n").trimEnd(), mine: lines.slice(start + 1, end), after: lines.slice(end).join("\n").trim() };
}

const excludeFile = (project) => git(project, "rev-parse", "--path-format=absolute", "--git-path", "info/exclude");

// Rules are only ever added. Linked worktrees share this file, each with its own setup, and what --remove
// leaves behind (settings with the user's own keys, their notes in CLAUDE.local.md, the briefs) has to stay
// out of git. A rule for a file that is gone hides nothing.
function writeExclude(excludePath, current, entries) {
  const { before, mine, after } = splitExclude(current);
  const block = [EXCLUDE_HEADER, ...new Set([...mine, ...entries])].join("\n");
  mkdirSync(dirname(excludePath), { recursive: true });
  writeFileSync(excludePath, [before, block, after].filter(Boolean).join("\n") + "\n");
}

function excludeFromGit(project) {
  const excludePath = excludeFile(project);
  if (!excludePath) {
    process.stderr.write(`note: ${project} is not a git repository; nothing excluded\n`);
    return;
  }
  const current = existsSync(excludePath) ? readFileSync(excludePath, "utf8") : "";
  // Exclude patterns are anchored at the worktree root, and the project may be a directory inside it.
  // The prefix is a path, and an exclude line is a pattern: escape what a pattern would read as syntax.
  const prefix = (git(project, "rev-parse", "--show-prefix") ?? "").replace(/[\\[\]*?!# ]/g, "\\$&");
  writeExclude(excludePath, current, localPaths().map((p) => `/${prefix}${p}`));
  console.log(excludePath);
  const tracked = git(project, "ls-files", "--", ...localPaths());
  if (tracked) {
    process.stderr.write(
      `warning: already committed, so still shared: ${tracked.split("\n").join(", ")}. Stop sharing with: git rm --cached <path>\n`,
    );
  }
}

function warnUserModel() {
  const dir = process.env.CLAUDE_CONFIG_DIR || join(homedir(), ".claude");
  const settings = readJson(join(dir, "settings.json"));
  if (!settings?.model) return;
  process.stderr.write(
    `warning: ${join(dir, "settings.json")} sets "model": "${settings.model}", which overrides ANTHROPIC_MODEL. Remove it or pick the main-session alias with /model.\n`,
  );
}

// Undo init: delete what it generated and nothing else. Briefs and ledgers are the user's record and stay.
function remove(project) {
  if (!existsSync(configPath(project)) && !isLegacyInit(project)) {
    fail("nothing to remove: gateway-router did not set this project up");
  }
  // Parse what has to be parsed before deleting anything, and drop the config last: it is the marker that
  // lets a second --remove finish what a first one could not.
  const config = readConfig(project);
  // No config, but agents with this version's marker: the record of what init wrote is lost, and this is no
  // older setup whose keys were all ours. The settings are left as they are.
  const lost = !config && hasGeneratedAgent(project);
  if (lost) process.stderr.write("warning: .claude/gateway-router.json is gone, and it recorded which settings init wrote. Left .claude/settings.local.json as it is: remove the ANTHROPIC_* keys you do not want by hand.\n");
  const owned = ownedEnv(config, !config && !lost);
  const displaced = ourStrings(config?.displaced);
  const settingsPath = join(project, ".claude", "settings.local.json");
  const savedSettings = existsSync(settingsPath) ? readSettings(settingsPath) : null;
  const drop = (path) => {
    rmSync(path);
    console.log(`removed ${path}`);
  };
  for (const role of ROLES) {
    const path = agentPath(role, project);
    if (!existsSync(path)) continue;
    if (isGenerated(path)) drop(path);
    else note(`left ${path}: it has no gateway-router marker; delete it yourself if init wrote it`);
  }
  if (existsSync(shimPath(project)) && isOurShim(shimPath(project))) drop(shimPath(project));
  for (const name of Object.keys(TOOL_SHIMS)) if (isOurToolShim(shimFile(project, name))) drop(shimFile(project, name));
  if (savedSettings) {
    const unstatused = planStatusLine(project, { statusLine: "off" }, config, savedSettings).settings;
    const { env = {}, ...rest } = unstatused;
    const kept = release(env, owned, displaced);
    const settings = Object.keys(kept).length ? { ...rest, env: kept } : rest;
    if (Object.keys(settings).length === 0) drop(settingsPath);
    else {
      writeFileSync(settingsPath, JSON.stringify(settings, null, 2) + "\n");
      console.log(`cleaned ${settingsPath}`);
    }
  }
  const localMd = join(project, "CLAUDE.local.md");
  if (existsSync(localMd) && readFileSync(localMd, "utf8").includes(START)) {
    const rest = stripBlock(readFileSync(localMd, "utf8"));
    if (rest) {
      writeFileSync(localMd, rest);
      console.log(`cleaned ${localMd}`);
    } else drop(localMd);
  }
  if (existsSync(configPath(project))) drop(configPath(project));
  note("left .claude/briefs/ (briefs and ledgers) in place, and the git exclude rules that keep local files out of git");
}

// A version 1 setup moves to version 2 only when the files the old profile never wrote are not there: they
// belong to something else. Nothing is written before this passes.
const MOVE_STOPS = [
  { file: "ACTIVE", unless: "routed", what: "an active ledger" },
  { file: "MODE", unless: "routed", what: "a mode pick" },
  { file: "REVIEW", unless: null, what: "a review choice" },
  { file: "review.json", unless: "reviewed", what: "a push review record" },
];

function guardMove(project, config, legacy) {
  if (isPerTask(project) || !(config || legacy)) return;
  const old = config ? config.profile : "routed";
  for (const { file, unless, what } of MOVE_STOPS) {
    const path = join(project, ".claude", "briefs", file);
    if (old !== unless && existsSync(path)) {
      fail(`${path} is ${what}, and the ${old ?? "unknown"} profile this project has now never writes it, so it is not ours. Move it away or finish it, then rerun. Nothing was changed.`);
    }
  }
}

const args = parseArgs(process.argv.slice(2));
// The config records what init wrote here. One that cannot be read must not pass for "no setup yet": a fresh
// render would overwrite that record, and a removal would guess.
if (existsSync(configPath(args.project)) && !readConfig(args.project)) {
  fail(`${configPath(args.project)} is not valid JSON, and it records what init wrote here. Fix it, then run this again.`);
}
if (args.options && !args["dry-run"]) fail("--options belongs to --dry-run: it lists the aliases to offer and writes nothing");
if (args.remove) {
  if (args["dry-run"]) fail("--remove has no dry run: it prints each file as it removes it");
  remove(args.project);
  process.exit(0);
}
const config = readConfig(args.project);
const info = modelInfo(args["model-info"]);
const plan = resolve(args, config, info);
if (args["dry-run"]) {
  printPlan(plan, info, args.options);
  effortNotes(plan, info);
  launcherNote(plan);
  process.exit(0);
}
// Parse the settings files before the first write, so a typo cannot leave a half-switched setup.
for (const file of ["settings.json", "settings.local.json"]) readSettings(join(args.project, ".claude", file));
const sharedMd = join(args.project, "CLAUDE.md");
const sharedBlock = existsSync(sharedMd) && readFileSync(sharedMd, "utf8").includes(START);
const legacy = !existsSync(configPath(args.project)) && isLegacyInit(args.project);
guardAgents(args.project, legacy, args.force);
guardMove(args.project, config, legacy);
if (existsSync(shimPath(args.project)) && !isOurShim(shimPath(args.project))) {
  fail(`${shimPath(args.project)} exists and is not gateway-router's ledger shim; move it away, then rerun`);
}
const windows = info
  ? [...new Set(Object.values(plan.models).filter((alias) => info.limits.get(alias) >= ONE_MILLION))]
  : (config?.windows ?? []);
const ids = claudeIds(plan.models, info, windows);
const hasGenerated = hasGeneratedAgent(args.project);
// On a gateway the sonnet tier is the builder's alias. On a Claude plan a tier is the model, so the helper names the builder's tier.
const helperModel =
  plan.backend === "native" ? `\`model: ${plan.models.builder}\`` : plan.launcher.tiers ? "`model: sonnet`" : `\`model: sonnet\` (${plan.models.builder} here)`;
writeAgents(args.project, ids.roles, helperModel);
// An older init is known by what it left. Its keys in the local settings were all its own, unless agents with
// this version's marker say the setup is a newer one whose config was lost. Keys in the shared settings are
// moved only when its block is in the shared CLAUDE.md too: any other shared key is the team's.
const env = planSettings(args.project, plan, args["base-url"], ids, ownedEnv(config, legacy && !hasGenerated), ourStrings(config?.displaced));
{
  const status = planStatusLine(args.project, plan, config, env.text === null ? {} : JSON.parse(env.text));
  env.statusLine = status.record;
  env.text = Object.keys(status.settings).length ? JSON.stringify(status.settings, null, 2) + "\n" : null;
}
writeConfig(args.project, plan, windows, env);
if (!config && sharedBlock && plan.backend === "gateway") moveEnvOutOfSharedSettings(args.project);
if (env.text !== null) {
  mkdirSync(dirname(env.path), { recursive: true });
  writeFileSync(env.path, env.text);
  console.log(env.path);
} else if (existsSync(env.path)) {
  rmSync(env.path);
  console.log(`removed ${env.path}`);
}
console.log(writeShim(args.project));
{
  const shims = writeToolShims(args.project);
  for (const path of shims.written) console.log(path);
  for (const skipped of shims.skipped) note(skipped);
}
writeClaudeMd(args.project, plan);
excludeFromGit(args.project);
effortNotes(plan, info);
launcherNote(plan);
if ("ANTHROPIC_MODEL" in env.written) warnUserModel();
if (plan.backend === "native") {
  // Choosing Claude tiers does not choose how Claude Code signs in.
  const billedElsewhere = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"].filter((key) => process.env[key]);
  if (billedElsewhere.length) {
    process.stderr.write(
      `warning: this environment sets ${billedElsewhere.join(", ")}, so Claude Code bills that account or provider, not your Claude plan. Unset it and sign in with /login if the plan should pay; check with /status.\n`,
    );
  }
  if (process.env.ANTHROPIC_BASE_URL) {
    process.stderr.write(
      "warning: ANTHROPIC_BASE_URL is set in this environment. Project settings cannot unset it, so requests still go to that gateway until you relaunch Claude Code without ANTHROPIC_BASE_URL and ANTHROPIC_AUTH_TOKEN.\n",
    );
  }
  for (const file of ["settings.json", "settings.local.json"]) {
    const where = join(args.project, ".claude", file);
    const set = readSettings(where).env ?? {};
    if (set.ANTHROPIC_BASE_URL) {
      process.stderr.write(`warning: ${where} sets ANTHROPIC_BASE_URL, so requests still go to that gateway. Remove the key, then relaunch.\n`);
    }
    // A tier override of the project's own is kept, and it changes what a tier costs.
    for (const key of TIER_KEYS.filter((k) => set[k])) {
      const tier = key.split("_")[2].toLowerCase();
      process.stderr.write(`warning: ${where} sets ${key}, so the ${tier} tier runs ${set[key]} here, not ${tier}. Remove the key if that is not meant.\n`);
    }
  }
}

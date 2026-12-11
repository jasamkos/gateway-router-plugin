// PreToolUse gate: every agent dispatch, from the main session or a nested subagent, must run on a pinned
// gateway alias (a native setup has no gateway: every tier is a Claude model), and none may start while the
// main session itself runs on an auto-router.
// Pinned means a role agent, or any agent whose model is a tier init maps to an alias
// (opus, sonnet, haiku, fable) or an alias named outright. An agent with no model would inherit
// its parent's model, so it gets a default tier here instead; it is blocked only when that tier maps to no alias.
// The gate also sets effort: from the ledger task a dispatch names, or from the agent's route.
// It is the only Agent hook that rewrites the tool input, so two hooks never race on updatedInput.
// It rewrites and never decides: no permissionDecision, so the dispatch still goes through the host's
// normal permission flow, and a default tier never launches an agent the user would have been asked about.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
  ROLES,
  roleOf,
  readInput,
  gatesInactive,
  projectDir,
  roleModel,
  agentFileModel,
  readConfig,
  backendOf,
  rolesOf,
  block,
  isAutoRouter,
  mainSessionModel,
  sessionOf,
} from "./common.mjs";
import { EFFORTS, activePath, load, findTask, taskIdFromPrompt, effortFor } from "./ledger.mjs";
import { budgets, describe } from "./budget.mjs";

const PURPOSE = {
  architect: "design, spec, plan",
  reasoner: "deep reasoning, diagnosis",
  builder: "implement, test",
  "cross-reviewer": "review spec/plan/diff",
  judge: "rule on disputes, stop loops",
  "bulk-reader": "read many/large files",
  "boilerplate-writer": "pattern-matched file gen",
};
const TIER_ENV = {
  opus: "ANTHROPIC_DEFAULT_OPUS_MODEL",
  sonnet: "ANTHROPIC_DEFAULT_SONNET_MODEL",
  haiku: "ANTHROPIC_DEFAULT_HAIKU_MODEL",
  fable: "ANTHROPIC_DEFAULT_FABLE_MODEL",
};
const TIERS = Object.keys(TIER_ENV);
// Agents that only read or look things up; everything else defaults to the workhorse tier.
const BUILTIN_ROUTES = {
  Explore: { model: "haiku", effort: "low" },
  "claude-code-guide": { model: "haiku" },
  "statusline-setup": { model: "haiku" },
};
const DEFAULT_TIER = "sonnet";

function localEnv(cwd) {
  try {
    return JSON.parse(readFileSync(join(cwd, ".claude", "settings.local.json"), "utf8")).env ?? {};
  } catch {
    return {};
  }
}

// On a gateway a tier is only as good as the alias init mapped it to. Natively it is the Claude model itself,
// unless the project's own settings remap the tier: then that is what the dispatch runs on and what is reported.
function aliasFor(model, env, native) {
  if (!model || model === "inherit") return null;
  if (!TIER_ENV[model]) return model;
  return env[TIER_ENV[model]] ?? (native ? model : null);
}

function roleLine(role, cwd) {
  const model = roleModel(role, cwd) ?? "run /gateway-router:init";
  return `  ${role.padEnd(19)}${PURPOSE[role].padEnd(28)}(${model})`;
}

const own = (object, key) => (object && typeof object === "object" && Object.hasOwn(object, key) ? object[key] : undefined);

// The tier and effort an agent outside the seven roles runs at when it names neither. Config routes win
// over the built-ins, "*" replaces the default, and a field that is not a tier or a level is ignored.
function routeFor(type, config) {
  const picked = own(config?.routes, type) ?? own(BUILTIN_ROUTES, type) ?? own(config?.routes, "*") ?? {};
  return {
    model: TIERS.includes(picked?.model) ? picked.model : DEFAULT_TIER,
    effort: EFFORTS.includes(picked?.effort) ? picked.effort : null,
  };
}

// The dispatch gate runs beside this hook and may count this dispatch before or after the read below. It
// records the count it found (`stalled`) with the dispatch, so either order sizes the effort from the
// dispatches that came before this one.
function ledgerTask(cwd, sid, id) {
  try {
    const path = activePath(cwd, sid);
    return path ? findTask(load(path), id) : null;
  } catch {
    return null;
  }
}

function ledgerEffort(cwd, sid, prompt, toolUseId) {
  const id = taskIdFromPrompt(prompt);
  if (!id) return null;
  try {
    const path = activePath(cwd, sid);
    if (!path) return null;
    const ledger = load(path);
    const task = findTask(ledger, id);
    const before = ledger.inflight?.[`tool:${toolUseId}`]?.stalled;
    return effortFor(task && Number.isInteger(before) ? { ...task, dispatches_since_progress: before } : task);
  } catch {
    return null;
  }
}

const input = readInput();
if (gatesInactive(input) || process.env.GATEWAY_ROUTER_ALLOW_ANY_AGENT === "1") process.exit(0);

const cwd = projectDir(input);
const native = backendOf(cwd) === "native";
const rendered = localEnv(cwd);
const env = { ...rendered, ...process.env };

const mainModel = mainSessionModel(input.transcript_path);
if (isAutoRouter(mainModel)) {
  block([
    `MODEL-PIN GATE: the main session is running on ${mainModel}, an auto-router.`,
    `The gateway sends every subagent request of such a session through the same router, so no agent would get its pinned model.`,
    `Switch with /model ${rendered.ANTHROPIC_MODEL ?? "<main-session alias from the CLAUDE.local.md gateway-router block>"}, then dispatch again.`,
  ]);
}

const toolInput = input.tool_input ?? {};
const requested = toolInput.subagent_type;
const override = toolInput.model;
const role = roleOf(requested);
// Only an agent init rendered carries a pin; in solo a project's own "builder" is an agent like any other.
const isRole = rolesOf(cwd).includes(role);
const route = isRole ? { model: null, effort: null } : routeFor(String(requested ?? ""), readConfig(cwd));
const changes = [];
let next = toolInput;

// A role already carries its pinned model, so an override is dropped rather than refused: refusing cost
// a wasted turn in every live run, and the role runs on its pin either way.
if (isRole && override) {
  const { model: _dropped, ...rest } = next;
  next = rest;
  changes.push(`role "${role}" runs on its pinned model; dropped model "${override}"`);
}

// A fork inherits its parent's model and effort and ignores both fields, so a tier set here would not apply.
if (!isRole && requested === "fork") {
  block([
    "MODEL-PIN GATE: Agent dispatch with subagent_type \"fork\" blocked.",
    "A fork runs on its parent's model and effort and ignores the `model` and `effort` fields, so no tier can be pinned for it.",
    "Use an agent type that takes a model (general-purpose with model opus, fable, sonnet or haiku), or a role.",
    "User escape only: GATEWAY_ROUTER_ALLOW_ANY_AGENT=1, or GATEWAY_ROUTER_GATES=off for every gate.",
  ]);
}

if (!isRole) {
  // undefined: another plugin's agent whose definition cannot be read. It may carry its own model, which a
  // tier set here would replace, so it is left as dispatched unless the config routes it by name.
  const routed = own(readConfig(cwd)?.routes, String(requested ?? "")) !== undefined;
  const found = agentFileModel(String(requested ?? ""), cwd);
  const named = override ?? (found === undefined && routed ? null : found);
  const unpinned = named !== undefined && (!named || named === "inherit");
  const model = unpinned ? route.model : named;
  const alias = named === undefined ? "unknown" : aliasFor(model, env, native);
  if (!alias || isAutoRouter(alias)) {
    const tiers = Object.entries(TIER_ENV)
      .map(([tier, key]) => `${tier} -> ${env[key] ?? "unset, rerun /gateway-router:init"}`)
      .join(", ");
    block([
      `MODEL-PIN GATE: Agent dispatch with subagent_type "${requested ?? "(none)"}" blocked.`,
      alias
        ? `Its model resolves to ${alias}, an auto-router, which picks a model per request instead of pinning one.`
        : unpinned
          ? `It has no model, so it would inherit its parent's (built-ins such as Explore included), and its default tier "${model}" maps to no gateway alias in this project.`
          : `Its model "${model}" maps to no gateway alias in this project.`,
      `Give it a model the gateway pins (${tiers}), or use a role:`,
      ...ROLES.map((r) => roleLine(r, cwd)),
      `User escape only: GATEWAY_ROUTER_ALLOW_ANY_AGENT=1, or GATEWAY_ROUTER_GATES=off for every gate.`,
    ]);
  }
  if (unpinned) {
    next = { ...next, model };
    changes.push(`"${requested ?? "(none)"}" had no model; set model "${model}" (${alias})`);
  }
}

// Budget: what the user's plans have left (budget.mjs). A task the plan gave to Codex, or building while
// Claude is low and an approved Codex has room, goes to Codex through the handoff instead of a Claude agent.
// Code is never sent to a cheaper Claude tier for budget's sake; it moves to Codex or waits for the reset.
const budget = budgets(cwd);
const enforce = budget.settings.enforce !== false;
const taskId = taskIdFromPrompt(toolInput.prompt);
const task = taskId ? ledgerTask(cwd, sessionOf(input), taskId) : null;
const builds = isRole ? role === "builder" || role === "boilerplate-writer" : Boolean(task);
const claudeLevel = budget.claude.level;
const codexRoom = budget.codex && !["low", "exhausted"].includes(budget.codex.level);
const handoff = taskId ? `node .claude/handoff.mjs codex --task ${taskId}` : `node .claude/handoff.mjs codex --prompt-file <file with the full task>`;
if (enforce && builds && task?.provider === "codex") {
  block(
    budget.codex?.level === "exhausted"
      ? [`BUDGET GATE: task ${taskId} is assigned to Codex, and Codex is ${describe(budget.codex)}.`,
         `Either build it here (node .claude/ledger.mjs provider ${taskId} claude, then dispatch again), or record the state (node .claude/ledger.mjs next "…"), pause (node .claude/ledger.mjs pause) and stop until Codex resets.`]
      : budget.codex
      ? [`BUDGET GATE: task ${taskId} is assigned to Codex.`, `Run: ${handoff}`, `Its ledger check decides whether it is done. To build it here instead: node .claude/ledger.mjs provider ${taskId} claude`]
      : [`BUDGET GATE: task ${taskId} is assigned to Codex, which is not approved in this project.`, `Ask the user to approve it (rerun /gateway-router:init), or: node .claude/ledger.mjs provider ${taskId} claude`],
  );
}
if (enforce && builds && task?.provider !== "claude" && ["low", "exhausted"].includes(claudeLevel)) {
  if (codexRoom) {
    block([
      `BUDGET GATE: Claude is ${describe(budget.claude)}; Codex is ${describe(budget.codex)}.`,
      `Hand this build to Codex: ${handoff}`,
      `Then record where things stand (node .claude/ledger.mjs next "…") so the work survives the limit.`,
      `To build it on Claude anyway: node .claude/ledger.mjs provider <id> claude, or the user sets GATEWAY_ROUTER_ALLOW_ANY_AGENT=1.`,
    ]);
  }
  if (claudeLevel === "exhausted") {
    block([
      `BUDGET GATE: Claude is ${describe(budget.claude)}, and ${budget.codex ? `Codex is ${describe(budget.codex)}` : "Codex is not approved"}.`,
      `Record the state (node .claude/ledger.mjs next "…"), pause (node .claude/ledger.mjs pause), and stop. Claude Code continues after the reset.`,
    ]);
  }
}

// Effort the dispatcher passed stays. Otherwise the ledger task sizes its builder (or an outside agent
// doing a builder's job), and an outside agent falls back to its route. Other roles keep their own default.
// A tight budget takes one level off what that gives; a low one runs at low. Unknown (no report) changes nothing.
if (next.effort === undefined) {
  const fromLedger = !isRole || role === "builder" ? ledgerEffort(cwd, sessionOf(input), next.prompt, input.tool_use_id) : null;
  let effort = fromLedger ?? route.effort;
  let capped = "";
  if (enforce && effort && claudeLevel === "tight" && EFFORTS.indexOf(effort) > 0) {
    effort = EFFORTS[EFFORTS.indexOf(effort) - 1];
    capped = `, one level down: Claude budget ${claudeLevel}`;
  } else if (enforce && claudeLevel === "low" && (effort ? EFFORTS.indexOf(effort) > 0 : builds)) {
    // A build always runs at low (building is what spends the plan); any other role is lowered only from an
    // effort this gate would set anyway, so the architect, judge and reviewers keep their own default.
    effort = "low";
    capped = ", Claude budget low";
  }
  if (effort) {
    next = { ...next, effort };
    changes.push(`set effort "${effort}"${fromLedger ? " from the ledger task" : ""}${capped}`);
  }
}

if (next === toolInput) process.exit(0);
process.stdout.write(
  JSON.stringify({
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      additionalContext: `MODEL-PIN GATE: ${changes.join("; ")}.`,
      updatedInput: next,
    },
  }) + "\n",
);

# gateway-router

> **Usage-limit planning:** this plugin can also plan around your plan's usage limits and can split work with Codex. See [docs/limit-router.md](../../docs/limit-router.md).

Claude Code plugin for the Aiven LLM gateway. The model never chooses a model; it chooses a role. Seven role agents each pin a gateway alias, and hooks keep every agent on a pinned model, apply the effort a task was sized at, and in every mode but `direct` keep the main session to dispatching. The user picks the mode and the push review per task.

The companion pane is `gateway-router-mode` ([its README](../gateway-router-mode/README.md)). Each plugin's version is in its `.claude-plugin/plugin.json`.

Contents: [Quick start](#quick-start) · [Everyday commands](#everyday-commands) · [Modes](#modes) · [Push review](#push-review) · [Roles](#roles) · [Effort](#effort) · [Ledger and judge](#ledger-and-judge) · [Sessions](#sessions) · [What init does](#what-init-does) · [Hooks](#hooks) · [Upgrading](#upgrading) · [Why pinned roles](#why-pinned-roles-and-not-auto-routers) · [Porting](#porting-to-another-harness-pi-omp-codex-opencode-cursor)

## Quick start

1. Start Claude Code through your gateway. On a Claude plan with no gateway, start Claude Code as usual and skip to step 2; init asks which of the two you use.

   On AI Gateway (`ai.aiven.io`), where `setup` is needed once and sends a few 1-output-token test requests that can count as usage:

       aiven-ai-gateway setup claude
       aiven-ai-gateway launch claude

   On the LiteLLM gateway:

       aiven-llm claude

2. Install the plugin, in Claude Code:

       /plugin marketplace add jasamkos/gateway-router-plugin
       /plugin install gateway-router@aiven-internal-ai-infra

3. Install the mode pane, which lets you pick the mode and the push review per task:

       /plugin install gateway-router-mode@aiven-internal-ai-infra

4. Recommended alongside it, since the roles use it when present (see [Skills from other plugins](#skills-from-other-plugins)):

       /plugin install mattpocock-skills@aiven-internal-ai-infra

5. Set up the project. This is required, once per project:

       /gateway-router:init

6. Restart Claude Code, then run `/gateway-mode` to open the pane and pick a mode.

The gates act only in projects where init ran, so a user-wide install leaves other projects alone.

## Everyday commands

| Command | What it does |
|---|---|
| `/gateway-mode` | Opens the Gateway mode pane |
| `/gateway-mode <mode>` | Sets the mode: `direct`, `quick`, `design`, `build`, `research` or `auto`. On a version 2 config, while this session has a ledger active in another mode, it sets nothing and replies with what is in the ledger |
| `/gateway-mode <mode> --close` | The yes to that reply: sets the mode and closes the ledger that was active in another mode. The ledger file is kept. Version 2 configs only |
| `/gateway-review on`, `/gateway-review off` | Turns the push review on or off for this session. With no argument it says the current state |
| `/gateway-router:init` | Sets up the project. Rerun it to change a model, the start mode, the review default or the gates, or to remove the setup |
| `/gateway-router:gateway-router` | Explains the modes, the ledger and the judge |
| `node .claude/ledger.mjs resume` | Prints the active ledger: the goal, every open task with its criterion and last check, the decisions made, and what comes next |

The `/gateway-mode` and `/gateway-review` commands come from the `gateway-router-mode` mod. Without the mod, the project's start mode applies and the session proposes a mode in `auto`. How to pick a mode, what each one does, and how to update from an older gateway-router: [`../gateway-router-mode/README.md`](../gateway-router-mode/README.md).

## Modes

You pick the mode per task, and the push review per task, in the Gateway mode pane (`/gateway-mode <mode>`, `/gateway-review on|off`). Each session keeps its own pick and the pointer to its own ledger in `.claude/briefs/sessions/<session id>/`, so two chats in one checkout can run different modes. Init stores only what a new session starts with: a start mode (`direct` or `auto`) and a review default (`on` or `off`). A new session starts on those; `/clear` carries the pick and the ledger over to the new session id.

| Mode | Who edits | Ledger | For |
|---|---|---|---|
| `direct` | Your session, with subagents on pinned cheaper tiers (`haiku`, `sonnet`, `opus`/`fable`), a default tier for any agent sent without a model, effort guidance. No gate on your own edits or reads. | none | Everyday work |
| `quick` | One dispatched agent; the main session only dispatches | none | A one-off fix |
| `design`, `build` | Role agents; the main session only dispatches | yes, with capped review gates | A spec; feature work that runs for hours |
| `research` | Reasoner and bulk-reader | optional | Diagnosis, options |
| `auto` | Nobody until you pick: the session proposes a mode | | Letting the session suggest |

Init always writes the seven role agents and the ledger shim, whatever the start mode, so any mode can run in any project.

While a session's ledger is active, the ledger's mode is the session's mode. Picking another mode asks first and then closes the ledger for that session; the ledger file stays. See [Switch mode while a ledger is active](../gateway-router-mode/README.md#switch-mode-while-a-ledger-is-active).

## Push review

With the push review on, a push (`git push`, `gh pr create`) waits for the `VERDICT: approve` of a `cross-reviewer` on the current commit, in any mode.

How to pass it:

- The session must send the review with a `Push-Review: yes` line in the prompt; a review without it releases nothing.
- Close a finished ledger first: while a ledger is active, a reviewer dispatch that names none of its tasks is refused.
- Push with `git push <remote> HEAD`; delete a remote branch with `git push <remote> --delete <branch>`.
- Do not send the review with worktree isolation, which starts from another commit. A push review dispatched with isolation is refused.

What it vouches for: only a push that sends the checked-out commit, run as a command of its own. That is a bare `git push`, or one that names `HEAD` or the current branch, and `gh pr create` without `--head`, `-H`, `--repo` or `-R`.

What it holds:

- a push of another branch or several refs
- a flag it does not know (`--all`, `--mirror`, `--tags`, `--prune`)
- a bare push where `push.default=matching`, `remote.<name>.push` is set or `remote.<name>.mirror` is on
- a push after a `cd` or another git command in the same Bash call

What it is not:

- It is a Claude Code hook on the Bash tool, not a git pre-push hook or branch protection. A push inside a script, an alias or a make target is not seen, and a push from a terminal or CI never meets it.
- It cannot check which checkout the reviewer read.
- The review is by a separate agent with its own context. Whether it is also another model is your choice at init, and nothing enforces it: on a Claude plan the recommended reviewer is `fable`, the same model as a session switched to `/model fable`.
- It records the commit at dispatch, so a commit made during the review is not covered.

## Roles

| Role | Recommended alias (built-in list) | Job |
|---|---|---|
| main session | `claude-haiku` (Haiku 5.5 on the LiteLLM gateway) when it routes, `claude-sonnet` when a new session starts in `direct` | Routes work to roles; in `direct` it does the work itself |
| `architect` | `claude-fable` | Clarifies, proposes options, writes the spec and the task-by-task plan; writes only under `docs/` |
| `reasoner` | `claude-opus` | Deep reasoning on a hard question: diagnosis, root cause, trade-offs, verifying a claim; never edits code |
| `cross-reviewer` | `gpt-astra` (another vendor than the architect) | Reviews a spec, plan or diff; read-only |
| `judge` | `claude-opus` | Settles a dispute between roles by running the evidence, and records one ruling |
| `builder` | `deepseek-flash` | One task, test-first, commit |
| `bulk-reader` | `verda` (self-hosted, no token cost) | Answers a question over many or large files |
| `boilerplate-writer` | `deepseek-flash` | Produces a file that mirrors a reference file |

- The aliases above are the first entries of `BUILT_IN` in `skills/init/render.mjs`. A gateway can recommend others (see [Recommended models](#recommended-models)), and you can pick any alias per slot at init.
- Models are per project and per role. On a first setup with no preset and no judge given, the judge takes the reasoner's alias; after that it is a choice of its own.
- Agents deny only the tools their job forbids (`disallowedTools`) and inherit the rest, MCP and web tools included. The exception is `boilerplate-writer`, which has Read and Write only, so its task must name a reference file it can read. A frontier architect can hand reads to `bulk-reader` at `effort: low` and reasoning sub-questions to the workhorse alias at `effort: high` instead of loading everything into its own context.
- Templates live in `skills/init/templates/agents/`.

## Effort

A role's model is half of what a dispatch costs; how hard it thinks is the other half. Each role file but the cross-reviewer's has a default effort. On top of that:

- The architect sizes every ledger task (`add-task --effort low|medium|high|xhigh|max`). The model-pin hook applies that level to the builder dispatch naming the task, and one level higher after two dispatches that did not change the task's check.
- In `quick` and `direct`, the main session passes `effort` itself, following the rubric in its `CLAUDE.local.md` block.
- An effort passed on the dispatch always wins.
- The gateway drops reasoning effort for some aliases (today the `gpt-*` ones among them). Init names every role that runs on one; effort does nothing there.

Why effort carries the sizing: on the Artificial Analysis Intelligence Index (v5, 2026-11-19) the same model moves further across its effort levels than most models differ from each other. `fable` scores 53.9 at low, 56.4 at medium and 64.6 at max; `sonnet` 25.6 at low and 54.5 at max; `haiku` 18.6 at low and 36.5 at max. Higher effort also spends more output tokens, so the index is not a price per task.

## Ledger and judge

Spec: `../docs/gateway-router-modes-ledger-judge-spec.md`. Why: in user testing, one fixed loop ran 3 hours on a design document without changing a line of code.

- **Where state lives.** In `design` and `build`, and in `research` when it starts one, state lives in a task ledger next to the brief (`.claude/briefs/<brief>.ledger.json`), written only through `node .claude/ledger.mjs`.
- **What a task is.** Each task carries a criterion and a check. A command check comes with a mutation that must make it fail; a review or judge check is settled by a verdict or a ruling. Only `ledger.mjs check` marks a task done. Each command a check runs has 300 seconds (`GATEWAY_ROUTER_CHECK_TIMEOUT_S`).
- **How dispatches are counted.** Dispatches name their task with `Ledger-Task: <id>`. dispatch-gate caps review rounds (2) and dispatches without progress (4) and sends both to the `judge`.
- **What the judge does.** It settles disputes by running the evidence and records one ruling: fix, reject, met, restate or escalate. A third reopening is refused, so the judge ends loops too.
- **Long sessions.** context-reset holds the main session once past 100K tokens (`GATEWAY_ROUTER_RESET_TOKENS`) to record state and ask the user to `/clear`. resume moves the session's pick and ledger pointer to the new session id and hands it the ledger's resume view on SessionStart.
- **The mode pick.** With the `gateway-router-mode` mod installed the pick is made in the Gateway mode pane or with `/gateway-mode <mode>`. It rides along with every prompt, is saved to the session's `.claude/briefs/sessions/<session id>/MODE`, and is the default for `ledger.mjs init --mode`. The push review is saved beside it as `REVIEW`.
- **Why the mod is separate.** gateway-router's own hooks are plain command hooks any harness can port, while a pane needs Claude Code's mod runtime.

## Sessions

Since 0.11.0 the ledger belongs to the session that started it.

- **One pointer per session.** `ledger.mjs init` writes the pointer to `.claude/briefs/sessions/<session id>/ACTIVE`. The session id comes from `CLAUDE_CODE_SESSION_ID`, which a subagent shares with its parent. The gates, caps and dispatch counting apply in that session only, and another session can start a ledger of its own beside it.
- **One driver per ledger.** A ledger is driven by one session at a time, compared by the ledger file itself, not by the path a pointer spells. `init` on a brief whose ledger another session holds is refused, including an `init` that names no session.
- **Taking a ledger over.** `init --take-over` takes it, once the user confirms that session has ended. Nothing in the sandbox can prove a session ended: the Claude process id in a session's `PID` is the host's, which a sandboxed Bash cannot see, so `init` cannot use it. `--take-over` releases the former owner's pointer only after the new one is written. A ledger whose file is gone is never taken over.
- **`/clear` keeps the work.** SessionStart finds the earlier session of the same Claude process and, under the checkout lock, moves its `MODE`, `REVIEW` and `ACTIVE` (links included, so an unreadable choice stays unreadable) to the new id and records the new `PID`. If that move fails, the new session starts with an unreadable mode and the review on (gates strict), whatever the project default, and the old directory stays whole, so the next `/clear` tries again. The strict marker is best effort: where the new session's directory cannot be written at all, the project default applies.
- **When `/clear` cannot carry the state.** With no `CLAUDE_PID` in the environment the earlier session is unknown, and where the new session already has a mode, a review or a ledger of its own, nothing is moved. The session start says which case it is and where the earlier work stayed.
- **Closing from the pane.** An empty `ACTIVE` of a session's own reads as no ledger. The pane writes one when you switch mode away from an active ledger.
- **Cleanup.** The plugin's files in a session directory, and the directory once it is empty, are removed when it holds no `ACTIVE` file (an empty one, left by a switch in the pane, also keeps the directory), the Claude process in its `PID` is not running, and it was not touched for a week; its picks go back to the project default.
- **Checkout-wide files.** A session without its own file reads `.claude/briefs/MODE` and `.claude/briefs/REVIEW`, which an older pane writes for the whole checkout. A pointer in `.claude/briefs/ACTIVE`, from an older version or a run outside Claude Code, applies to every session without one of its own, as before; `init` on its brief moves it to the session.

## What init does

Init reads the gateway's model list, asks what a new session starts in (`direct` or `auto`), whether a push waits for a review by default, and whether to take the recommended models or pick one alias per slot. It shows the resolved setup, and writes on a yes. It shows the full model table only when you ask for it, or when a slot has no recommendation.

### What it writes

- the config `.claude/gateway-router.json`
- the seven role files in `.claude/agents/`
- the env block in `.claude/settings.local.json`, when there is something to write. A session `aiven-ai-gateway` launched that carries all four tier models and starts in `direct` usually needs none, and init then writes no file; a gates setting still gets written
- the ledger shim `.claude/ledger.mjs`
- the block in `CLAUDE.local.md`
- rules in `.git/info/exclude` for all of those plus `.claude/briefs/`, so the setup stays out of git. A file git already tracks stays shared, and init warns about each one

### What it guards

- With the alias table it rejects an alias the gateway does not serve.
- It refuses auto-routers.
- It never overwrites an agent file it did not write unless you pass `--force`. One exception: a project set up by 0.7.0 has role files without the marker, so the first upgrade rewrites them, including one a team replaced by hand after init; init says so before it renders. A project whose config file is missing while the old setup's files are there is read the same way.
- Beyond the files above it touches two shared files only to move things out of them: an older init's env keys out of `.claude/settings.json` and its block out of `CLAUDE.md`.
- A rerun keeps every choice you do not change. It writes the role files again from the templates, so an edit to a generated role file is lost. Restart afterwards.

### Sessions started by aiven-ai-gateway

In a session started with `aiven-ai-gateway launch claude`, the launcher already sets the gateway, the model of each tier (`opus`, `fable`, `sonnet`, `haiku`) and the session's own model, from what you picked in its setup. Init leaves those to the launcher and writes none of them to `.claude/settings.local.json`, so `/model` shows your picks, and a rerun takes back the keys an older version wrote there. The seven roles still run on the aliases in their agent files; an agent on a tier runs on the launcher's model for it. Two exceptions: a project that starts in `auto` still gets `ANTHROPIC_MODEL`, since its session must be a router, and a session that carries no model for one of the tiers gets all four from init. In any other gateway session (one with a token in `ANTHROPIC_AUTH_TOKEN`, as `aiven-llm claude` exports) init writes the gateway url, the four tier keys and `ANTHROPIC_MODEL`, as before.

A `--base-url` that is not the gateway the session was launched on is not applied; init prints a note and neither url.

### Claude plans without a gateway

Init asks whether you reach Claude through the Aiven gateway or a Claude plan such as Claude Enterprise. On a Claude plan (`--backend native`) a slot is a Claude tier, `fable`, `opus`, `sonnet` or `haiku`, nothing is fetched, and init writes no gateway keys. The same hooks apply: an agent sent without a model gets a default tier, and effort follows the task. The recommendation is `fable` for the architect and the reviewer, `opus` for the reasoner and judge, `haiku` for building and reading, `sonnet` for the session you work in. The reviewer is then the same vendor as the author, so it catches fewer shared blind spots than the gateway's cross-vendor review does. Switching backend on a rerun drops the old aliases and asks for models again.

### Recommended models

Init's `recommended` setup follows the gateway, not this plugin. An alias in `llm-gateway/config.yaml` can name the slots it is recommended for, lower rank first:

```yaml
- model_name: claude-fable
  model_info:
    gateway_router: { architect: 1, reasoner: 2 }
```

Init reads those tags from `/v1/model/info`, so adding a model to the gateway updates what init recommends, with no plugin release. Slots: `main` (the routing session), `main-edits` (the main session when a new session starts in `direct`), and the seven roles. A slot nobody tags uses the built-in list (`BUILT_IN` in `skills/init/render.mjs`). Its entries are families: where the gateway serves a family under names with a version, init takes the newest one (`claude-sonnet-5-5` over `claude-sonnet-5`); an alias served under the entry's exact name is taken as it is. The idea behind both: design runs on the frontier model at an effort sized to the task, building and volume on cheap models, review on another vendor.

### The config file and routes

The setup lives in `.claude/gateway-router.json`. Init owns it, except `routes`, which you may add by hand, beside the fields init wrote, to route agents from other plugins or workflows. Never replace the file with only `routes`: a config that is neither a version 1 config with a profile nor a version 2 config holds every push.

```json
{
  "version": 2,
  "defaultMode": "direct",
  "review": "on",
  "routes": {
    "superpowers:code-reviewer": { "model": "opus", "effort": "high" },
    "Explore": { "model": "haiku", "effort": "low" },
    "*": { "model": "sonnet" }
  }
}
```

A route applies to an agent that is not one of the seven roles and names no model of its own. An agent of another plugin (`plugin:agent`) is looked up in that plugin's install directory; when its definition cannot be found and it has no route of its own, it is left as dispatched, since it may carry a model a default tier would replace. `model` is a tier (`opus`, `sonnet`, `haiku`, `fable`), `effort` a level (`low`, `medium`, `high`, `xhigh`, `max`); `*` covers every agent without an entry. Without routes, Explore, claude-code-guide and statusline-setup get `haiku` and everything else `sonnet`. A route by name is looked up first, then those three built-in ones, then `*`, so `*` alone does not change them.

### Removing the setup

Rerun `/gateway-router:init` and choose Remove, or run `node skills/init/render.mjs --project <dir> --remove`.

- It deletes what init generated and leaves `.claude/briefs/` whole, the ledgers and the sessions' pointers to them included, and any agent file init did not write. A later setup resumes a ledger with `ledger.mjs init` on the same brief.
- In `.claude/settings.local.json` it undoes only what init wrote: a key init replaced gets its earlier value back, and a key you changed after init stays. That needs the config's record of what init wrote: a setup from before there was a config has none, and its known keys are removed.
- It refuses to run when `.claude/gateway-router.json` cannot be read, since that file records what init wrote.
- The rules in `.git/info/exclude` stay: they keep the local files that remain, and the setup of any linked worktree, out of git.

## Hooks

| Hook | Runs on | What it does |
|---|---|---|
| read-size-gate | PreToolUse: Read, Bash | Blocks a main-session read of a whole file over 350 lines (`GATEWAY_ROUTER_MIN_LINES`). A Read with a `limit` of up to that many lines passes, and so does a Bash read with an explicit count such as `head -n 100` |
| main-loop-edit-gate | PreToolUse: Edit, Write, NotebookEdit, Bash (redirects, tee, sed -i, .write( into a code path) | Blocks main-session code edits; docs, markdown, JSON and YAML stay editable. Also keeps the setup closed in every mode, to the session and its subagents: `.claude/gateway-router.json`, `.claude/settings*.json` and `.claude/agents/`, so the session cannot switch its own gates or models off |
| model-pin-gate | PreToolUse: Agent | Keeps agents on a pinned model: sets a default tier for an agent that names no model, refuses a `fork` (the host ignores its model), and applies a ledger task's effort. An agent of another plugin whose definition cannot be read is left as dispatched unless it has a route |
| dispatch-gate | PreToolUse: Agent, active ledger only | Review cap, stall cap, blocked and done tasks |
| review-gate | PreToolUse: Bash, Agent; PostToolUse and SubagentStop | Holds `git push` and `gh pr create` until a `cross-reviewer` dispatched at the current commit ends with `VERDICT: approve` |
| ledger-guard | PreToolUse: Bash, Edit, Write | Only the judge runs `ledger.mjs ruling`, and nobody edits the ledger file, `ACTIVE` or a session's directory directly |
| ledger-log | PostToolUse: Agent and SubagentHandback; SubagentStop | Appends each result to the ledger and records a reviewer's verdict, bound by `tool_use_id` and `agentId` to the round and the work it reviewed, so background and handed-back reports count too |
| context-reset | Stop | Holds the main session past the token threshold while a ledger is active |
| resume | SessionStart | Refreshes the shim, injects the resume view, carries a session's state over a `/clear` |

More on model-pin-gate:

- It allows a role, dropping any model override it carries since the role runs on its pin.
- It allows any agent whose `model` is a tier that maps to an alias, or an alias named in its agent file. Init maps `opus`/`fable` to the architect's alias, `sonnet` to the builder's, `haiku` to the bulk-reader's; in a session `aiven-ai-gateway` launched, the launcher maps them.
- It blocks role dispatch while the transcript shows the main session on an auto-router.
- It fires inside subagents too, so a role's helpers stay pinned.
- It rewrites a dispatch and never approves it: the call still goes through Claude Code's normal permission flow (in auto mode the classifier judges the rewritten call).

What the gates are and are not:

- read-size-gate and main-loop-edit-gate exempt subagent calls, and the main-session edit and read gates are off in `direct`, except for the setup files named above.
- The gates keep an honest model on the loop; they are not a sandbox, and a shell command they do not parse still runs.
- A config file that cannot be read, or that is neither a version 1 config with a profile nor a version 2 config, holds every push until it is fixed.

Switches for the user:

| Variable | Effect |
|---|---|
| `GATEWAY_ROUTER_GATES=off` | Every gate stops blocking, while dispatch-gate still counts and ledger-log still records, so the ledger stays true. Init with gates off sets it in the project env |
| `GATEWAY_ROUTER_MIN_LINES` | The read-size threshold, 350 by default |
| `GATEWAY_ROUTER_ALLOW_MAIN_EDITS=1` | Switches main-loop-edit-gate off |
| `GATEWAY_ROUTER_ALLOW_ANY_AGENT=1` | Switches model-pin-gate off |
| `GATEWAY_ROUTER_RESET_TOKENS` | The context-reset threshold, 100K tokens by default |
| `GATEWAY_ROUTER_CHECK_TIMEOUT_S` | The time limit of each command a ledger check runs (the check, then its mutation), 300 seconds by default |

Version 1 and version 2 configs:

- Version 2 (since 0.10.0): the main-session gates (read-size, main-loop-edit) act in every mode but `direct`, review-gate holds a push whenever the review is on, and the ledger hooks act in every mode.
- Version 1 (as since 0.9.0): the main-session gates and the ledger hooks act only in the `routed` profile, and review-gate (since 0.9.3) only in the `reviewed` profile.

## Upgrading

### From 0.10 to 0.11

A session still running 0.10 reads only `.claude/briefs/ACTIVE` and no longer sees a ledger a 0.11 session moved, so restart the other sessions of the checkout after the upgrade.

### Moving an old project

A project set up by 0.9.5 or older has a version 1 config with a profile, and keeps working as it did until you rerun `/gateway-router:init` and choose Keep and refresh. That rerun moves it to per-task picking: `solo` becomes start in `direct` with review off, `reviewed` becomes `direct` with review on, `routed` becomes `auto` with review off, and a 0.7.0 setup becomes `auto` with review off. Slots the old profile never had are recommended from the model table. It also rewrites the block in `CLAUDE.local.md`. It stops, and changes nothing, when `.claude/briefs/MODE` or `.claude/briefs/ACTIVE` exists and the old profile was not `routed`, when `.claude/briefs/REVIEW` exists, or when `.claude/briefs/review.json` exists and the old profile was not `reviewed`: those files are not ours. Update the pane too (`/plugin update gateway-router-mode@aiven-internal-ai-infra`): an older pane has no `direct` button and no review switch. Update `gateway-router` first, then the pane, then restart. Keep that order: a newer pane on an older core writes a session's review choice where the older core does not read it.

### Rolling back to 0.9.5

A version 2 config has no `profile`, so 0.9.5 reads it as invalid and holds every push. Pushes stay held until you rerun init on 0.9.5 with a profile you choose. What each keeps: `reviewed` keeps the push review and drops the role modes, `routed` keeps the role modes and drops the push review, `solo` keeps neither. No 0.9.5 profile has both.

## Why pinned roles, and not auto-routers

Auto-routers classify each request alone. In an agent loop that means a different model can pick up mid-task, so they are for chat, RAG, summarisation and one-shot tasks. For Claude Code, Codex and other agents use pinned aliases or the gateway-router plugin. That is why each role here pins one gateway alias instead of pointing at `smart-router` or `adaptive-router`: a role keeps the same alias for its whole loop, so context and tool-calling conventions stay consistent turn to turn. Keep the main session off them too: when a Claude Code main session runs on an auto-router, the gateway routes every subagent request in that session through the same router and the role pins stop applying. Init refuses auto-routers, and model-pin-gate blocks role dispatch while the transcript shows the main session on one, for example after `/model smart-router`

## Skills from other plugins

### Matt Pocock's skills (used when installed)

With `mattpocock-skills` installed, its flow runs inside the roles instead of beside them. The main session grills the user with `grill-with-docs` before a feature brief and writes PR bodies with `pr`. `architect` writes specs in the `to-spec` format and plans in the `to-tickets` slicing, to `docs/` rather than an issue tracker, turning each "check with the user" step into an `Assumed:` line. `builder` runs `tdd` at the seams the plan names. `cross-reviewer` reports on `code-review`'s Spec and Standards axes itself, without spawning its sub-agents, so the review stays on the one model the cross-reviewer is pinned to. `implement` and `implement-spec` are not used: they would run a second implementer loop outside the pinned roles. Without the plugin every role falls back to its built-in format

This marketplace pins it to an upstream commit (`sha` in `.claude-plugin/marketplace.json`), so an upstream push never reaches users unreviewed. To bump: read `git diff <pinned>..<new>` in mattpocock/skills, look hardest at anything that adds hooks, MCP servers, agents, commands or scripts (the pinned commit has none of the first four, only skills), then update the `sha` in a PR

### The superpowers plugin (not used)

`architect` and `reasoner` run autonomously as subagents, so they never invoke a skill that waits on the user. That rules out superpowers' `brainstorming` and `writing-plans` skills, and neither agent uses them; the architect's built-in process (decide open points, record `Assumed:` lines, write the artifact early) is what it follows. Superpowers can stay installed for your own main-session work — nothing in this plugin depends on it.

## Porting to another harness (Pi, OMP, Codex, Opencode, Cursor)

The plugin packaging is Claude Code only. The idea is not. Hand this section to your harness and ask it to replicate the pieces it supports; every piece is plain prompt text plus a pinned model alias, except the hooks.

**Principle.** The main session never picks a model. It picks a role, and each role is a subagent pinned to one gateway alias. Cheap models do volume work, frontier models do design and review. Model choice becomes a per-project config decision made once, not a per-turn judgement.

**Roles.** Recreate each as a named subagent, custom agent, or mode in your harness, pinned to a gateway alias via `OPENAI_BASE_URL`/`ANTHROPIC_BASE_URL` plus the alias as the model name. Prompt text lives in `skills/init/templates/agents/`. The templates carry placeholders init fills in, and name Claude Code's Agent and Edit tools, so copy the rendered files from `.claude/agents/` of a set-up project and adapt the tool names.

| Role | Default alias | Job | Returns |
|---|---|---|---|
| main session | `claude-haiku` | route work to roles, never edit code, never read big files | dispatches |
| `architect` | `claude-fable` | clarify, propose options, spec, task-by-task plan; writes only under `docs/` | file path + 3-line summary |
| `reasoner` | `claude-opus` | deep reasoning on a hard question: diagnosis, root cause, trade-offs, verifying a claim; never edits code | answer + `path:line` evidence + confidence |
| `cross-reviewer` | `gpt-astra` (different vendor from architect) | review spec, plan, or diff; read-only | `path:line: SEVERITY: problem. fix.` lines + `VERDICT:` |
| `builder` | `deepseek-flash` | one task, test-first, commit | files changed, test result, commit hash |
| `bulk-reader` | `verda` | answer a question over many or large files | structured bullets, symbol names and `path:line` |
| `boilerplate-writer` | `deepseek-flash` | produce a file that mirrors a reference file | target path only |

**Loop.** main session writes the user's request verbatim to a briefs directory git does not track (`.claude/briefs/` here) → architect writes spec → cross-reviewer reviews → architect writes plan → cross-reviewer reviews → builder does one task → cross-reviewer reviews the diff → repeat. Put this loop in the harness's project instructions file (`AGENTS.md`, `CLAUDE.md`, `.cursorrules`, whatever it reads) so the main session follows it. Copy the intent rules and the compact instructions from the rendered `CLAUDE.md` block too: every architect, reasoner and cross-reviewer prompt names the brief, and a pick from a label list gets its full definition echoed back before anyone builds on it.

**Gates (optional).** Three core Claude Code PreToolUse gates enforce the loop mechanically (the ledger hooks, listed under Hooks, come on top): block main-session code edits, block reads over 350 lines (`GATEWAY_ROUTER_MIN_LINES`), block agent dispatch to an agent with no pinned model. The first two exempt subagents; the third does not, so nested dispatches stay pinned. If your harness has no pre-tool hooks, skip them; the roles plus the loop in the instructions file give most of the benefit. If it does, port `read-size-gate.mjs`, `main-loop-edit-gate.mjs`, `model-pin-gate.mjs` and `common.mjs` (`model-pin-gate.mjs` also imports `ledger.mjs`); they read the tool name and input from stdin.

**Dependencies.** None outside the gateway. Superpowers is not used: architect and reasoner never invoke skills that wait on the user, so both follow their built-in process.

Live alias table with prices: `printf 'header = "Authorization: Bearer %s"\n' "$KEY" | curl -s -K - "$BASE_URL/v1/model/info"` (the key goes over stdin, not argv, so `ps` never shows it).

## Test

    bash claude-plugin/gateway-router/test.sh
    claude plugin test claude-plugin/gateway-router-mode
    node --test claude-plugin/gateway-router-mode/hooks/contract.check.mjs

CI runs the first. The other two cover the pane and its contract with this plugin, and run locally only (CI has no Claude Code).

## Status

Experimental. Wiring init into `aiven-llm` is a follow-up.

Design: `docs/superpowers/specs/2026-09-10-gateway-router-plugin-design.md`, `docs/superpowers/specs/2026-09-16-gateway-router-init-design.md`, `docs/superpowers/specs/2026-11-19-gateway-router-profiles-effort-design.md` and `docs/superpowers/specs/2026-11-30-gateway-router-per-task-mode-design.md`, at the repo root.

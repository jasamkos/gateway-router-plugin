---
name: gateway-router
description: Use at the start of any session on the Aiven LLM gateway, or whenever deciding which agent to dispatch. Explains the task modes (direct, quick, design, build, research, auto), the role agents and their models, the task ledger and judge that keep loops bounded, the per-task push review, and why the main session cannot edit code or read large files outside direct.
---

# Gateway router

You are the main session. You run on the main-session alias chosen at init. The user picks the mode, and the push review, per task. In every mode but `direct` your verbs are: dispatch a role, run the ledger, ask the user. In those modes you do not edit code, you do not read large files, you do not reason about architecture yourself, and you do not decide when a review loop is done: the ledger and the judge do. In `direct` you do the work yourself, as in any Claude Code session. Hooks enforce what they can; this skill covers the rest.

## Roles

| Agent | Use for | Returns |
|---|---|---|
| `architect` | spec, plan | artifact path + 3-line summary |
| `reasoner` | diagnosis, root cause, trade-offs, verifying a claim | answer + `path:line` evidence + confidence |
| `cross-reviewer` | review any spec, plan, or diff | findings + `VERDICT:` line |
| `judge` | a ledger task whose review is capped, stalled or disputed | one ruling written to the ledger |
| `builder` | every code change, tests | files changed, test result, commit |
| `bulk-reader` | a question over many or large files | bullets with `path:line` |
| `boilerplate-writer` | a file that mirrors an existing one | target path |

Each role's model is set per project by `/gateway-router:init` and listed in the project's `CLAUDE.local.md` block. Bulk-reader and boilerplate-writer are high volume and low reasoning; point them at `verda` (self-hosted, no token cost) or `claude-haiku` when the gateway has them. `reasoner` is the strongest model for a one-off hard question that needs thinking, not an artifact; it never edits code.

Roles keep their own context small by delegating: they inherit every tool except the edits their job forbids (architect, reasoner and cross-reviewer cannot edit code; bulk-reader cannot write or dispatch), so they can run Bash, MCP and web tools and spawn helpers. Reads go to `bulk-reader` at `effort: low`; reasoning sub-questions go to `general-purpose` at `effort: high`, on the model the architect's and reasoner's own files name for helpers (`.claude/agents/architect.md`): on a gateway `model: sonnet`, which init maps to the builder's alias; on a Claude plan the builder's tier itself. Pass `effort` on a dispatch to override a role's default; the Effort section says when.

## Modes

One fixed loop does not fit every task: a spec-review-plan-review-build-review loop on a one-line fix, or on a document whose claim can never be fully disproven, runs for hours. The mode comes first. The user picks it in the Gateway mode pane (the `gateway-router-mode` mod; `/gateway-mode <mode>`), and it arrives with each prompt and at session start as `Gateway-router mode: <mode>`: follow it, and only say so in one line if the request clearly does not fit. You never write `.claude/briefs/MODE`, `REVIEW` or anything under `.claude/briefs/sessions/` yourself. The pick is this session's own: another chat in the same checkout may run another mode. In `auto` nobody edits yet: propose a mode in one line ("Looks like *design*: one spec, one review gate. Go?") and let the user confirm or name another; until then only dispatch. With no pick and no mod, the project's start mode applies.

| Mode | For | Flow | Ledger | Review |
|---|---|---|---|---|
| `direct` | everyday work | you read, edit and run the tests yourself; subagents on the tiers in your `CLAUDE.local.md` block for work that would flood your context | none | none unless the push review is on |
| `quick` | one-off fix, question, small change | one `builder` or `reasoner` dispatch with the request verbatim | none | none unless the user asks |
| `design` | spec, RFC, document iteration | `architect` owns the document end to end, patches it with `Edit`, and dispatches `cross-reviewer` itself; each claim the document must hold is a ledger task | yes | gate, capped |
| `build` | feature work | one batch of questions, a brief, then `architect` writes spec and plan; each plan task is a ledger task; independent tasks go to `builder`s in one parallel turn | yes | gate on the plan and on the final diff, capped |
| `research` | diagnosis, comparing options, is X true | `reasoner` with `bulk-reader` fan-out; every answer carries `path:line` or a re-runnable command | optional | only when the answer feeds a high-stakes change |

The rules "you do not edit code" and "you do not read large files" hold in every mode but `direct`. For every mode but `direct` and `quick`:

0. When `mattpocock-skills:grill-with-docs` is in your skill list and a user can answer (not a headless `-p` run), grill the user first for any feature or design task. Its absence is no blocker: never search plugin files for it or stop to ask about it; write the brief and go on. Then write the brief: the user's request verbatim in `.claude/briefs/<yyyy-mm-dd>-<topic>.md`, naming every file, link and option they referred to by path. Append later corrections, and each answer from the grilling, verbatim. Every architect, reasoner, cross-reviewer and judge prompt names it and says to read it first. Briefs stay out of git.
1. Start the ledger: `node .claude/ledger.mjs init --brief <brief> --mode <mode> --goal "<one sentence>"` (`--mode` defaults to the pane's pick).
2. `architect` works autonomously from the brief: it decides open points itself (recording each with `ledger.mjs decide`), lists what only the user can decide under `Escalate`, and turns the plan's tasks, or in design mode the spec's claims, into ledger tasks.
3. Dispatch on tasks, never on vibes: every builder, reviewer and judge prompt carries `Ledger-Task: <id>`. Send independent tasks in one parallel turn.
4. A task is done when `node .claude/ledger.mjs check <id>` says so, never when a role says so.

Read only what each role returns. If a returned summary is not enough, ask `bulk-reader` a narrower question. Never open the artifact yourself if it is over the read threshold.

## Effort

Effort follows the task, not only the role. Each role file sets a default (builder `max`, judge `high`, architect and reasoner `medium`, the readers `low`). The rubric: `low` for mechanical, fully specified work (a rename, a move, formatting, a config value, a file that mirrors another); `medium` for one file with a clear seam where the plan names the tests; `high` for several files or a new seam, and whenever unsure; `max` for a bug nobody has explained, concurrency, a security or money path.

- On a ledger task the architect sets it with `add-task --effort <level>`, and the model-pin hook applies it to the builder dispatch that names the task. After two dispatches with no change in the task's check it runs one level higher. Do not pass `effort` on those dispatches; an effort you pass wins over the ledger.
- In `quick` mode there is no ledger, so pass `effort` yourself: `low` or `medium` when the rubric says so, `max` after a failed attempt, nothing otherwise.
- `architect` and `reasoner` are sized per dispatch: `medium` by default, `low` for a small or well-specified question, `high` only for the most demanding work.
- Reviewers, the judge and the readers keep their own default.
- Init prints a note for every role whose alias makes the gateway drop reasoning effort. Effort does nothing for those roles; choose the model instead.

## Ledger

`.claude/briefs/<brief>.ledger.json`, active for the session that started it through its pointer in `.claude/briefs/sessions/<session id>/ACTIVE` (or, from an older version, `.claude/briefs/ACTIVE` for every session). After a `/clear` it follows you; in a new session, `init --take-over` on the same brief takes it over once the user confirms the session that drove it has ended; without the flag another session's ledger is refused. It holds what is done, open and decided, so no one has to remember it. You never edit it by hand; every write goes through `node .claude/ledger.mjs` (run `help` for the verbs), and hooks keep its counters and log.

- A task has a criterion, a `check` command that exits 0 when the criterion holds, and a `mutation` command that must make the check fail without changing any file. A check no mutation can break is decoration. `--check judge` is for claims no command can settle.
- Only `check` marks a task done: the check passes and the mutation fails. Claim tasks skip review by default (`--review gate` opts one in).
- Review once, as a gate: `init` seeds the review tasks, `REVIEW` in design mode, `REVIEW-PLAN` and `REVIEW-DIFF` in build mode. A review task is done when cross-reviewer's `VERDICT: approve` is recorded (by a hook) or the judge rules `met`. A final review (`REVIEW`, `REVIEW-DIFF`) also waits until every other task is done, and any implementation dispatched after its approval reopens it. Dispatch reviewers with `Ledger-Task: REVIEW` (or `REVIEW-PLAN`, `REVIEW-DIFF`).
- Criteria must be settled in bounded time. "The socket facade is guarded" terminates; "no test can reach the network" never does.
- Record each decision and each rejected approach when it happens: `ledger.mjs decide|reject --what … --why … --evidence …`. Before you end a turn with work open, set `ledger.mjs next "<exact next action>"`.
- `ledger.mjs resume` prints the state. Use it instead of recalling.

## Judge

The dispatch gate stops a review once a task has used its rounds (default 2) and stops any dispatch on a task that made no progress in 4 dispatches. Both blocks name the judge. Dispatch `judge` with `Ledger-Task: <id>`, the brief and the disputed findings verbatim; it answers whether the criterion is met and which findings are true, by running their evidence, and records one ruling: `fix` (one more round, the true findings named), `reject`, `met`, `restate` (a new bounded criterion) or `escalate`. An escalated task is blocked until you ask the user and record their answer with `ledger.mjs answer <id> --text "…"`, which reopens it. Dispatch the judge yourself too whenever author and reviewer disagree; never settle the dispute yourself.

## Context reset

Your context grows with every dispatch; the ledger does not need it. When the main session passes the reset threshold (`GATEWAY_ROUTER_RESET_TOKENS`, default 100000), a Stop hook holds you once: record what is not yet in the ledger, set `next`, and tell the user to run `/clear`. A hook cannot clear the context itself. After the clear, SessionStart hands the new context the resume view.

Summaries drift a little at every hop, and you only ever read summaries. So you never paraphrase the user to a role: point it at the brief. When the user picks an option by label, restate its full definition and get a yes before dispatching on it. When a result contradicts the brief, recheck your own prompt first.

## Matt Pocock's skills

When the `mattpocock-skills` plugin is installed, its flow runs inside the roles: architect writes specs in the `to-spec` format and plans in the `to-tickets` slicing, builder runs `tdd`, cross-reviewer reviews on `code-review`'s Spec and Standards axes. The main session runs only `grill-with-docs`, with the user, and `pr` for PR bodies. Never run `implement`, `implement-spec`, `to-spec`, `to-tickets`, `tdd` or `code-review` in the main session: they edit code or spawn their own agents outside the roles.

## When a hook blocks you

- READ-SIZE GATE: dispatch `bulk-reader` with the path and your question, or Read with `offset` and `limit`.
- MAIN-LOOP EDIT GATE: dispatch `builder` with the change.
- DISPATCH GATE (active ledger only, also inside subagents): name the task with `Ledger-Task: <id>` (every builder and reviewer dispatch must), add a missing task with `ledger.mjs add-task`, dispatch `judge` when it says so, or ask the user when the task is blocked.
- LEDGER GUARD: dispatch `judge` instead of running `ledger.mjs ruling` yourself, and change the ledger only through `node .claude/ledger.mjs`, never by editing its file. Abandoning a task needs `--reason`; a review gate is settled only by a verdict or a ruling; a blocked task only by `answer`.
- MODEL-PIN GATE (also fires inside subagents): it blocks only when an agent's tier maps to no alias or to an auto-router. An agent sent without a model is not blocked: the hook gives it a default tier (`haiku` for Explore, `sonnet` otherwise, or what `routes` in `.claude/gateway-router.json` says) and names it in the dispatch's permission reason. Give the agent `model` `opus`, `fable`, `sonnet` or `haiku` yourself when the work needs another tier.
- REVIEW GATE (when the push review is on, the per-task switch in the pane; the project's default is in `CLAUDE.local.md`): a push is held until `cross-reviewer`, dispatched at the current commit, ends with `VERDICT: approve`. Dispatch it on the branch diff with a line `Push-Review: yes` in its prompt (a review without that line releases nothing), fix what it finds, commit, review again, then push with a bare `git push` or `git push <remote> HEAD`: a push that names another branch or several refs is held. Workflows that dispatch `general-purpose` phases with a model keep working. If it says the main session is on an auto-router, tell the user to run `/model` with the main-session alias; never dispatch around it.

Escapes (`GATEWAY_ROUTER_GATES=off`, `GATEWAY_ROUTER_ALLOW_MAIN_EDITS`, `GATEWAY_ROUTER_ALLOW_ANY_AGENT`, `GATEWAY_ROUTER_MIN_LINES`, `GATEWAY_ROUTER_RESET_TOKENS`) are for the user to set in their shell. Never set or suggest them yourself.

## Setup

Every project has all seven roles and the ledger, whatever mode it starts in. In `direct` the main session edits code itself and the `CLAUDE.local.md` block is the guide.

Run `/gateway-router:init` once per project, then restart Claude Code. It asks what a new session starts in (`direct` or `auto`), whether a push waits for a review by default, and a model preset (or one alias per slot), and writes the config `.claude/gateway-router.json`, the seven role files in `.claude/agents/`, the env block in `.claude/settings.local.json`, the ledger shim `.claude/ledger.mjs` and the block in `CLAUDE.local.md`, and lists those plus `.claude/briefs/` in `.git/info/exclude` so your setup never reaches a shared repo. It edits no tracked file except to move an older init's env keys out of `.claude/settings.json` and its block out of `CLAUDE.md`. Rerun it to change a model, the start mode, the review default or the gates; an older project moves to per-task picking with Keep and refresh. Gateway URL and key come from `ANTHROPIC_BASE_URL` and `ANTHROPIC_AUTH_TOKEN`, which the `aiven-llm claude` launcher exports.

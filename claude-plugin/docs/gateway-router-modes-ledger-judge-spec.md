# Spec: gateway-router modes, task ledger, judge, context reset

**Date:** 2026-10-23
**Status:** implemented on branch `gateway_router_modes_ledger`; §13 lists where the build differs from the draft
**Inputs:** `claude-plugin/docs/gateway-routing-friction-report.md` (cited as *report §n*),
`claude-plugin/gateway-router/skills/gateway-router/SKILL.md`, superlite post
(contextfirst.blog/superlite-hand-an-agent-a-spec), goal-ledger skill, `~/AI-projects/clef/routing.py`.

---

## 1. Problem

The gateway-router skill puts every task through one fixed loop: spec → review → plan → review → build → review
(`SKILL.md:25-32`). On a real task this ran for 3h 2m, with 312 coordinator turns, 1.05M input / 483k output
tokens, and zero lines of target code changed (report §1, §5.1.1).

The root causes:

1. **The loop doesn't fit the task.** Serial iteration on one document is the worst case for this topology:
   it cannot fan out, and it pays the full cost of re-sending context between roles (report §5.5).
2. **State lives in the coordinator's context.** Each dispatch restates every settled decision. Verdicts
   carry no provenance, so they get re-checked (report §5.3, §6.2).
3. **The weakest model settles disputes.** Both recorded factual errors were the router's (report §5.4, §5.8).
4. **Nothing stops the loop.** Stopping rules written as severity thresholds (report rec. 2–3) were applied,
   and they failed. The claim under review could never be fully disproven, so every round found a real
   issue (report §7.1).
5. **The coordinator's context only grows.** Compaction shrinks it but never resets it. The coordinator was
   the single most expensive component in the setup (report §9).

## 2. Goals and non-goals

**Goals**

- G1. Each task runs a flow that fits its shape. A one-off request never gets a spec-and-review loop.
- G2. What is done, open or decided is read from a file, never inferred from model context.
- G3. Every review loop ends in a bounded number of rounds. The bound is enforced by code.
- G4. Disputes and stop decisions are made by a strong model, against a written criterion.
- G5. The coordinator can drop its whole context and resume from the file with no loss of quality.

**Non-goals**

- Changing which gateway models exist, or changing the read-size, edit or model-pin gates.
- Automatic mode selection on day one. Clef is a later, optional layer (§9).
- Replacing the goal-ledger skill. We borrow its ideas, not its file format (§5.6).

## 3. Decisions so far

| # | Decision | Source |
|---|---|---|
| D1 | Task modes chosen at session start instead of one fixed loop | user, this design session |
| D2 | Progress is tracked by a task list with criteria, as goal-ledger does, not by model context | user: "keeping track … should be grounded in task list with criteria" |
| D3 | A judge agent settles disputes and stops loops | user: "some kind of judge agent would be needed so we don't end up in a loop" |
| D4 | The main session stays on the router alias. It does not switch to a frontier model for design mode | user, inbox i2 → "no" |
| D5 | Context reset uses a ledger written as work happens. A cheap model writing a summary afterwards is not enough | design session; reason in §8 |
| D6 | A strong model plans (`architect`), any model coordinates | synthesis of user and colleague views (§4) |

**Assumed:** the user did not choose which mode to build first (inbox i1 → "no"). The build order in §10 is my proposal.

## 4. Who plans, who coordinates, where state lives

A colleague's view: "Opus is the primary agent and the planner, which helps not lose track of what's going on."
That view and the user's position answer different questions:

| Question | Answer in this spec |
|---|---|
| Who plans? | A strong model: `architect`, as today |
| Where does state live? | The ledger (§5). Never in model context |
| Who coordinates? | Any model that can read the ledger, pick the next open task, dispatch it and run its check |
| Who makes judgment calls? | `judge` (§6), triggered by code |

The coordinator's verbs shrink to: read the ledger, dispatch, run `ledger check`, ask the user. Settling
disputes and deciding when to stop move out of the coordinator. That is why D4 is safe.

## 5. Task ledger

### 5.1 Location

- `.claude/briefs/<yyyy-mm-dd>-<topic>.ledger.json`, next to the brief it serves. `.claude/briefs/` is already
  in `.git/info/exclude`.
- `.claude/briefs/ACTIVE` holds the path of the active ledger. No active ledger means the ledger hooks do nothing.

### 5.2 Schema

```json
{
  "version": 1,
  "brief": ".claude/briefs/2026-10-23-scanner-retries.md",
  "mode": "build",
  "goal": "Scanner retries throttled calls without changing counts",
  "caps": { "review_rounds": 2, "stalled_dispatches": 4 },
  "tasks": [
    {
      "id": "T3",
      "status": "doing",
      "goal": "Retry throttled describe_* calls",
      "criterion": "Counts byte-identical to baseline on fixtures",
      "check": "python scripts/diff_baseline.py fixtures/",
      "mutation": "MUTATE=drop_region python scripts/diff_baseline.py fixtures/",
      "review": "gate",
      "rounds": 1,
      "dispatches_since_progress": 0,
      "last_check": { "ts": "2026-10-23T10:00:00Z", "check_exit": 1, "mutation_exit": 1 },
      "rulings": []
    }
  ],
  "decisions": [
    { "ts": "…", "by": "architect", "what": "Use botocore standard retry mode", "why": "…", "evidence": "…" }
  ],
  "rejected": [
    { "ts": "…", "what": "Monkeypatch _socket.socket", "why": "C type, cannot be patched", "evidence": "python -c …" }
  ],
  "log": [
    { "ts": "…", "role": "builder", "task": "T3", "summary": "…" }
  ],
  "next": "Dispatch builder on T3 with ruling R2"
}
```

Status values: `todo | doing | done | blocked | incomplete | abandoned`. These are goal-ledger's, minus HTML.
An `incomplete` status needs `reason`, `attempted` and `next_decision`, as goal-ledger requires.

### 5.3 Who writes what

Models never hand-edit the JSON. Every write goes through one script, `hooks/ledger.mjs`, run as `node .claude/ledger.mjs`: a shim init writes and SessionStart refreshes, so the command stays the same across plugin updates.
Running it from Bash does not trip the edit gate, because no redirect or code-file write takes place.

| Field | Writer | When |
|---|---|---|
| `tasks[]` (initial) | `architect` via `ledger.mjs add-task` | while writing the plan |
| `status: done` | **only** `ledger.mjs check <id>` | when `check` exits 0, `mutation` exits non-zero, and the review gate has passed or the judge ruled `met` |
| `rounds`, `dispatches_since_progress` | hooks (§7) | on each dispatch |
| `rulings[]` | `judge` via `ledger.mjs ruling` | §6 |
| `decisions[]`, `rejected[]` | the role or coordinator that decided, via `ledger.mjs decide/reject` | at the moment of decision, verbatim |
| `log[]` | PostToolUse hook on `Agent` | after each role returns |
| `next` | coordinator via `ledger.mjs next "<text>"` | before ending a turn |

### 5.4 Verbs

```
ledger.mjs init --brief <path> --mode <mode> --goal "<text>"
ledger.mjs add-task --id T3 --goal … --criterion … --check … [--mutation …] [--review gate|none]
ledger.mjs check <id>            # runs check + mutation, records exits, flips to done if all conditions hold
ledger.mjs ruling <id> <fix|reject|met|restate|escalate> --text … [--criterion … --check …]
ledger.mjs decide|reject --what … --why … [--evidence …]
ledger.mjs next "<text>"
ledger.mjs resume                # prints the Resume Here view (§8.2), ≤ ~2K tokens
```

`check` runs commands taken from the ledger. The ledger sits under `.claude/briefs/`, which the user owns and
which is excluded from git. It is not a trust boundary beyond what Bash already allows the session. Commands run
with the project root as cwd and a timeout (default 300 s, from `GATEWAY_ROUTER_CHECK_TIMEOUT_S`).

### 5.5 Rules for criteria

- **R1. A check is a command.** A sentence is not a criterion. Where no command can exist, the criterion is a
  claim the judge can rule on, and `check` is `"judge"`.
- **R2. Every check that guards a change has a mutation that makes it fail** (report rec. 9). `check` refuses
  to mark a task `done` if the mutation still passes.
- **R3. Claims must be disprovable in bounded time** (report §7.1). The architect writes criteria in that form.
  The judge's `restate` ruling enforces it afterwards.

### 5.6 Relation to goal-ledger

We keep its `Resume Here` idea, its status values, the `incomplete` honesty path and its escape hatch. We do not
use `implementation-notes.html` as the store: hooks cannot safely append to an inline JS array, and its escape
hatch ("looping without measurable progress") is prose the model has to notice. An HTML view rendered from
`ledger.json` is possible later (§9).

## 6. Judge agent

New role template: `skills/init/templates/agents/judge.md`.

- **Model:** the strongest alias. It should differ from the `architect` alias when the gateway has two frontier
  families; otherwise it leans toward the author. Init asks for it like any other role.
- **Tools:** read-only plus Bash to run evidence commands, plus `ledger.mjs ruling`. It cannot edit code or docs.
  It cannot dispatch `architect`, `builder` or `cross-reviewer`.
- **Triggered by hooks, not chosen by the coordinator** (§7). It can also be dispatched by hand.
- **Input:** the task's ledger entry, the disputed findings with their evidence commands, the brief path.
  Never session history.
- **The question it answers:** "Is this task's criterion met, and is each disputed finding true?" Never "is this good?"
- **Settles disputes by running code**, not by weighing arguments (report §7.1). A finding whose evidence
  doesn't reproduce is rejected.
- **Output: exactly one ruling per invocation,** written to the ledger:

| Ruling | Effect |
|---|---|
| `fix` | Findings accepted. One more builder/architect round is allowed, with the findings named verbatim. `rounds` resets to cap − 1 |
| `reject` | Findings contradicted by evidence it ran. Task proceeds; the evidence goes to `rejected[]` |
| `met` | Criterion satisfied. `ledger.mjs check` may now flip the task to `done` |
| `restate` | Claim was not bounded. Judge writes a new `criterion` (and `check`) at the altitude the threat model needs, and records the old one in `rejected[]` |
| `escalate` | Only the user can decide. Status `blocked`; coordinator asks the user one question |

- **Second-ruling limit:** if the judge has ruled `fix` on a task twice, any further trigger on that task
  forces `escalate`. This bounds the judge too.

## 7. Hooks

All hooks live in `hooks/`, use `common.mjs`, honour `GATEWAY_ROUTER_GATES=off`, and do nothing when there is
no active ledger.

| Hook | Event / matcher | Behaviour |
|---|---|---|
| `review-cap-gate.mjs` | PreToolUse `Agent` | When `subagent_type` is `cross-reviewer`: the prompt must contain `Task: <id>`, otherwise block ("name the ledger task"). Increment `rounds`. If `rounds > caps.review_rounds`, block: "Review cap reached on T3. Dispatch `judge` for T3." |
| `stall-gate.mjs` | PreToolUse `Agent` | For any non-judge dispatch naming `Task: <id>`: if `dispatches_since_progress >= caps.stalled_dispatches`, block and point at `judge`. Progress means `last_check` changed result, a ruling was added, or the status changed |
| `ledger-log.mjs` | PostToolUse `Agent` | Append `{role, task, summary}` to `log[]`. The summary is the first 600 chars of the result. No model involved |
| `context-reset.mjs` | Stop | Read the last assistant `usage` in `transcript_path`: input + cache_read + cache_creation. If it is over `GATEWAY_ROUTER_RESET_TOKENS` (default 100000) and `stop_hook_active` is false, block once with: "Run `ledger.mjs next` and record open decisions, then tell the user to run `/clear`." |
| `resume.mjs` | SessionStart, matcher `clear\|compact` | Inject the output of `ledger.mjs resume` and the line "Resume from this ledger. Read the brief before dispatching." |

**Unverified:** I believe a hook cannot issue `/clear` itself, so the reset needs one user action. Verify against
current Claude Code docs before building `context-reset.mjs`. If a programmatic clear exists, use it.
Otherwise the fully automatic option is an outer driver: one fresh `claude -p` per phase, each reading and
writing the ledger. Out of scope for v1.

## 8. Context reset

### 8.1 Why not have a cheap model summarize afterwards

The parts that get lost in a summary are the judgment-heavy ones: why a decision was made, what was rejected,
how a dispute was settled. Having a weaker model compress a stronger model's reasoning repeats the inversion in
report §5.8. So those parts are written verbatim at the moment they happen (§5.3). Only `log[]` is ever
compressed. It is the one section that loses nothing important when summarized.

### 8.2 Resume view

`ledger.mjs resume` prints:

1. Goal, mode, brief path, which tasks are active and their status.
2. Every non-`done` task: criterion, check, last check result, rounds, rulings.
3. All `decisions[]` and `rejected[]`, verbatim.
4. The last 10 `log[]` entries.
5. `next`.

Target: under 2K tokens for a 10-task ledger. After `/clear`, the coordinator's context is system prompt,
CLAUDE.md, skill and resume view, roughly 5–10K tokens. Compaction leaves a generic summary on top instead.

### 8.3 Log compression (deferred)

Once `log[]` pushes the resume view past about 4K tokens, a cheap model (bulk-reader alias) collapses entries
older than the last 10 into one paragraph per task. Not in v1. Plain truncation to the last 10 entries is enough
until measured otherwise.

### 8.4 Quality check

After a reset, the test asks the fresh session three questions that only the ledger can answer (for example
"why was X rejected?", "what is T3's criterion?", "what did the judge rule on T2?"). Any wrong answer is a
ledger gap. Add this to the replay test (§11).

## 9. Modes

Mode is stored in the ledger, `quick` excepted. At session start the coordinator proposes a mode in one line,
and the user confirms or names another.

| Mode | For | Flow | Ledger | Review | Judge |
|---|---|---|---|---|---|
| `quick` | One-off fix, question, small change | One `builder` or `reasoner` dispatch with the request verbatim | none | none, unless the user asks | n/a |
| `design` | Spec, RFC, document iteration | `architect` owns the doc end to end (with `Edit`). Tasks are the doc's claims, each with a criterion | yes | `cross-reviewer` as a gate, cap 2 | on dispute or cap |
| `build` | Feature work from a known goal | One batch of questions; `architect` writes spec + plan as ledger tasks; independent tasks dispatched to `builder`s in parallel | yes | gate on plan, gate on final diff, cap 2 each | on dispute, cap or stall |
| `research` | Diagnosis, comparing options, verifying a claim | `reasoner` + `bulk-reader` fan-out; answer with `path:line` evidence or a re-runnable command | optional | only if the answer feeds a high-stakes change | on contradiction |

Default with no signal: `quick`, with one line offering to step up.

**Deferred:**
- Clef as a mode suggester on `UserPromptSubmit`: one `choice` question for the mode and one `noul` question for
  stakes, with the policy in code as in `clef/routing.py`. Needs about 18GB on Apple Silicon, so it stays an
  optional layer, never a dependency.
- A status line showing `mode · task · review n/cap · elapsed`.
- An HTML view of the ledger.

## 10. Changes to existing files

| File | Change |
|---|---|
| `skills/gateway-router/SKILL.md` | Replace `## Loop` with `## Modes` (§9), `## Ledger` (verbs + R1–R3) and `## Judge`. Coordinator verbs become: read the ledger, dispatch, check, ask. Keep brief and summary-drift rules |
| `skills/init/templates/agents/architect.md` | Remove `Edit` from `disallowedTools` (report rec. 1). Add: write plan tasks with `ledger.mjs add-task`; criteria follow R1–R3 |
| `skills/init/templates/agents/cross-reviewer.md` | Every finding carries a re-runnable evidence command and the library version it read from (report rec. 4–5). Attack the claim, not the artifact (report §7.1) |
| `skills/init/templates/agents/builder.md` | Run `ledger.mjs check <id>` before reporting a task done |
| `skills/init/templates/agents/judge.md` | New (§6) |
| `skills/init/SKILL.md`, `render.mjs` | Ask for the judge alias; render `judge.md`; list 7 roles |
| `hooks/hooks.json` | Register the five hooks in §7 |
| `hooks/ledger.mjs` + 5 hook files | New |
| `test.sh` | Extend (§11) |
| `README.md` | Modes and ledger, short |

## 11. Build order and tests

Proposed order (Assumed, see §3). Each step ships on its own.

1. **`ledger.mjs` + tests.** Self-check covers init, add-task, check (pass, fail, and the vacuous-mutation
   refusal), ruling and resume. About 3 h.
2. **Judge + `review-cap-gate` + `stall-gate`.** Replay test: a fake reviewer that always returns a new
   finding must stop at round 3 with a block naming `judge`. A judge that rules `fix` twice must be forced to
   `escalate` on the next trigger. About 3 h.
3. **SKILL.md modes rewrite, architect `Edit`, cross-reviewer evidence rule.** About 1.5 h.
4. **`ledger-log` + `context-reset` + `resume`.** Test: a synthetic transcript over the threshold blocks once
   and not again with `stop_hook_active`; SessionStart `clear` injects the resume view; run the three-question
   check from §8.4 by hand once. About 2.5 h.
5. **Deferred:** Clef suggester, status line, log compression, HTML view.

Acceptance for the whole change: rerun the report's task shape (design-doc iteration with an unbounded claim) in
`design` mode. It must end within 2 review rounds plus 1 judge ruling, or escalate to the user, and must never
exceed 3 rounds.

## 12. Open questions (resolved in the build, see §13)

1. **Q1.** Judge model when the gateway has only one frontier family: use the same alias as the architect, or the
   cross-reviewer's? Proposal: the cross-reviewer's family. It is already the different-family check.
2. **Q2.** Should `quick` mode also be enforced? For example, block a `cross-reviewer` dispatch when no ledger is
   active. Proposal: no. Quick mode is a default, not a cage.
3. **Q3.** Reset threshold: 100K tokens, or a percentage of the main-session model's window? Proposal: absolute
   tokens. The cost argument is about absolute size.
4. **Q4.** Verify whether a hook can trigger `/clear` (§7).

## 13. As built: differences from the draft

- **One gate file, not two.** `review-cap-gate` and `stall-gate` became `hooks/dispatch-gate.mjs`: one read-modify-write under one lock.
- **Task marker** is `Ledger-Task: <id>`, not `Task: <id>`, so a plan's "Task: 3" never matches by accident. A dispatch naming an unknown task is blocked with the `add-task` command to run.
- **Stall cap is 4**, not 3. A normal fix cycle (builder, reviewer, builder, reviewer) makes 4 dispatches, and a builder's `check` that changes result resets the count.
- **Judge bound:** `fix` and `restate` together may reopen a task at most twice; the ledger refuses a third, leaving `met`, `reject` or `escalate`. `escalate` sets the task `blocked`, and the gate refuses dispatches on it until the user's answer is recorded.
- **Review verdict** is recorded by `ledger-log` from the reviewer's `VERDICT:` line. `check` needs it (or a judge `met`) before a gated task can be done.
- **Mutation guard:** `check` compares `git status` and `git diff HEAD` before and after the mutation, and refuses `done` if the mutation changed the tree.
- **Writes are locked** (`<ledger>.lock`, exclusive create, stale after 10 s), because parallel dispatches fire hooks in parallel.
- **`GATEWAY_ROUTER_GATES=off`** stops blocking (dispatch-gate, context-reset) but not accounting: dispatch-gate still counts and tracks, and ledger-log and resume still run, so the ledger stays true.
- **Results bind to the dispatch that produced them** (`hooks/dispatch-state.mjs`), found in cross-model review: PreToolUse tracks `tool:<tool_use_id>` with the review round and the task's `work_seq`; a background launch (`async_launched`) moves it to `agent:<agentId>`, resolved at SubagentStop; a SubagentHandback report replaces the returned text. A verdict applies only if its round is the latest and no implementer was dispatched on the task since; the last `VERDICT:` line counts.
- **Builder and reviewer dispatches must name their task** while a ledger is active; nested helpers that name none are not counted.
- **Done is revocable:** a failing recheck moves a done task back to doing. `check` refuses blocked and abandoned tasks, and discards results when the criterion, check, mutation or rulings changed while it ran.
- **`answer <id> --text`** records the user's answer to an escalation as a decision and reopens the task with fresh rounds. A judge `reject` satisfies the review gate.
- **Lock ownership:** the lock file holds pid and token; it is reclaimed only when its owner process is gone and released only by its owner. `init` checks and creates under the lock; `ACTIVE` is replaced atomically.
- **The mutation guard hashes untracked files' contents too**, since `git diff` skips them. Restating a task's current status does not reset its stall counter.
- **Q1:** the judge defaults to the reasoner's alias; init recommends a model different from both architect and reviewer.
- **Q2:** quick mode is not enforced. With no active ledger, the new hooks do nothing.
- **Q3:** the threshold is absolute tokens (`GATEWAY_ROUTER_RESET_TOKENS`, default 100000), counted as input + cache read + cache creation on the main session's latest turn.
- **Q4:** verified against the Claude Code hooks reference: no hook can clear the context, so `/clear` stays a user step. The Stop hook warns once per session.
- **Known ceiling:** hooks run in parallel, so a dispatch that model-pin-gate blocks is still counted by dispatch-gate. This is rare (a role with a model override, or the main session on an auto-router).
- **Architect gets `Edit`** (report rec. 1) and is told to revise by patching, never by rewriting a whole file.
- **Second verification pass** (cross-model, against the fix commit): the verdict is the reviewer's final non-empty line, exactly; a verdict also binds to the task's ruling count, so a review dispatched before a `restate` cannot approve after it; a SubagentStop that lands before its launch record is held and settled at launch; inflight entries expire after 24 h instead of being evicted by count; an empty lock older than 2 s (a writer that died between create and write) is reclaimed; repeating `status incomplete` keeps the stall count.
- **Known ceiling, accepted:** two processes reclaiming the same dead lock at the same instant can still lose one update. It needs a crashed writer first and a collision inside a microsecond window; writers hold the lock for milliseconds. Upgrade path if it ever shows up: reclaim by atomic rename and verify the renamed token.
- **Review once, as a gate** (from the live design run, where the main session improvised one review task): `init` seeds the review tasks, `REVIEW` in design mode, and `REVIEW-PLAN` plus `REVIEW-DIFF` in build mode. They use check `review`: done on a bound `VERDICT: approve` or a judge `met`. Claim tasks default to `--review none`, because their check proves them. A final review (`REVIEW`, `REVIEW-DIFF`) waits until every other task is done or abandoned, and an implementer dispatched on any task after its approval voids it and reopens it.
- **Hardening after a commit security review** (the review named 4 issues; its details for 2 were lost, so these come from re-reading the code for the same classes):
  - The new `ledger-guard` hook lets only the judge (`agent_type: judge`) run `ledger.mjs ruling`, and blocks Edit, Write and shell writes to `*.ledger.json` and `ACTIVE`. Without it the main session could rule its own task `met`.
  - An implementer dispatch moves a final review's `work_seq`, so a review dispatched before that work cannot approve it.
  - `status` cannot abandon or set a review gate, cannot unblock an escalated task (only `answer` does), and abandoning any task needs `--reason`, recorded in `rejected[]`.
  - A `restate` on a review gate may change its criterion only, never swap in a command check.

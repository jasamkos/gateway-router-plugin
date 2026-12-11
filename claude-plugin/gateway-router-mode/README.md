# gateway-router-mode

Pick how gateway-router runs your task, before it starts. A pane in Claude Code shows the task modes (four on a version 1 config, five on version 2). The one you pick tells the main session which flow to follow, so a one-line fix no longer goes through the spec, review, plan, review, build, review loop, and a document review no longer runs for hours.

It is a companion to the [gateway-router](../gateway-router/README.md) plugin and does nothing without it. It needs gateway-router 0.11.0 or later.

Contents: [Open the pane](#open-the-pane) · [Pick a mode](#pick-a-mode) · [Switch mode while a ledger is active](#switch-mode-while-a-ledger-is-active) · [Push review](#push-review) · [Where the choice lives](#where-the-choice-lives) · [Version 1 and version 2](#version-1-and-version-2) · [Install or update](#install-or-update) · [While it runs](#while-it-runs) · [Troubleshooting](#troubleshooting)

## Open the pane

Run `/gateway-mode` with no argument. The pane opens with focus, at any terminal width.

![The Gateway mode pane next to the prompt and status line, with design picked](docs/mode-pane.png)

*Captured from Claude Code with the mod loaded, after `/gateway-mode design`.*

The pane also opens by itself at session start, in a wide terminal (about 144 columns):

- when the session has no mode picked yet
- when a ledger task waits on you

Keys, with the pane focused, on a version 2 config:

| Key | Does |
|---|---|
| `1` to `5` | Picks `direct`, `quick`, `design`, `build`, `research` |
| `0` | Picks `auto`: the session proposes a mode |
| `r` | Turns the push review on or off |
| `y`, `n` | Answers the question before a ledger is closed |

On a version 1 config the keys are `1` to `4` for `quick`, `design`, `build`, `research`, and `0` for `auto`.

Below the modes the pane shows where the work stands: the active ledger's goal, how many tasks are done, the open tasks with their status and effort, the tasks waiting on you, and the project's default and model per role (on version 1, its profile). The first five open tasks are listed, with a pointer to `ledger.mjs resume` for the rest. It refreshes when it opens and when you pick a mode, and on version 2 with every prompt.

## What the mod is

Three parts, all in Claude Code's own UI:

1. **A pane** beside the conversation, with one button per mode. The current mode is marked `(current)`. It does not start any work.
2. **A status line entry**, `mode: design` in the screenshot, so the active mode is always visible.
3. **Two commands**, `/gateway-mode` and `/gateway-review`.

What a pick changes:

- **The main session is told the mode on every prompt.** The mod attaches one line to each message you send: the mode and the flow to follow for it, for example "follow this flow without re-asking: write the brief, start the ledger with `--mode design`, let the architect own the document". In `auto`, the line tells the session to propose a mode before its first dispatch.
- **The pick is saved** outside git, in the session's own directory (see [Where the choice lives](#where-the-choice-lives)), and `ledger.mjs init --mode` uses it as its default.

What it does not do: it does not pick a model, run an agent or enforce anything. Models come from `gateway-router`'s role pins and the gates and ledger come from its hooks; the mod only says which flow the session follows. It stays inactive in projects where `/gateway-router:init` has not run. For a project with no config it looks for both `.claude/agents/builder.md` and the gateway-router block in `CLAUDE.local.md`.

## Pick a mode

Two ways to set it, and one to get a suggestion:

- **The Gateway mode pane.** Click a mode, or focus the pane and press its key. The current choice is highlighted.
- **A command:** `/gateway-mode design` (or `direct`, `quick`, `build`, `research`, `auto`).
- **Just ask.** In `auto`, the main session proposes a mode in one line before it starts. You still set it with the pane or the command: agreeing in chat does not change the mode.

| Mode | Pick it when | What happens | Example |
|---|---|---|---|
| `direct` | Everyday work you want the session to do itself | The main session reads, edits and runs the tests. It uses subagents only for work that would flood its context. The gate on the session's own code edits is off in `direct` and on in every other mode; the setup files stay closed. No ledger. Version 2 only. | "Fix the failing test in `scanner_test.py`" |
| `quick` | A one-off change, a question, a small fix | One agent does it, with your request word for word. No ledger, no review. | "Rename `build` to `compile` in the CLI", "What does this regex match?" |
| `design` | You want a spec, an RFC or a design document | The architect owns the document and edits it in place. Each claim it must hold becomes a ledger task with a check. One review by the cross-reviewer, capped at 2 rounds, then the judge if needed. | "Write a spec for making the AWS resource scanner faster without changing its counts" |
| `build` | You want code changed, from a known goal or an existing spec | Spec and plan become ledger tasks. Independent tasks run in parallel. Review gates the plan once and the final diff once. | "Implement the scanner spec in `docs/specs/scanner.md`" |
| `research` | You want an answer: why X fails, which option is better, is X true | The reasoner answers with `path:line` evidence or a command you can re-run. Review only if the answer drives a risky change. | "Why does the scan hang on the third region?", "Is botocore's standard retry mode on by default?" |
| `auto` | You want the session to suggest | The session proposes a mode in one line and only dispatches until you pick one. | |

A large piece of work usually takes two modes: `design` for the spec, then `build` to implement it. Switch with `/gateway-mode build` when the spec is done.

## Switch mode while a ledger is active

While this session's ledger is active, the ledger's mode is the mode. On a version 2 config you can still switch, and nothing has to be run in a terminal. On a version 1 config `/gateway-mode <mode>` changes the pick without a question and leaves the ledger active, and `--close` is not known there.

In the pane:

1. Press another mode. The pane asks first: "Switching to quick closes this ledger (2 of 5 tasks done); the ledger file stays." The ledger's goal and open tasks are listed below.
2. Press "Close the ledger and switch to quick" (`y`), or "Keep the ledger" (`n`).
3. After a yes the pane shows what happened: "The ledger is closed (2 of 5 tasks done). Its file stays: to continue it, pick build again and ask the session to resume the ledger on its brief."

With the command:

1. `/gateway-mode quick` changes nothing and replies with the ledger's mode, goal and progress.
2. `/gateway-mode quick --close` goes ahead.

What going ahead does:

- It writes the mode and empties this session's `ACTIVE` pointer, which the core plugin reads as no ledger.
- The ledger file is kept. To continue it, pick the ledger's mode again and have the session run `ledger.mjs init` on its brief.
- If the mode is written and the pointer is not, the reply says so, and the ledger sets the mode until it is closed.

Special cases:

- **A pointer that leads to no readable ledger** is cleared by a pick without a question. A ledger whose `tasks` field holds something other than a list counts as unreadable; a missing or null one is an empty list.
- **Entries in a task list that are no tasks** are left out of the pane. When such a ledger is closed, the reply says it needs repair before resuming.
- **A session that reads the checkout's pointer** (see below) writes an empty pointer of its own and leaves the checkout's for the other sessions.
- **Where Claude Code names no session**, the pane works on the checkout's files. The question and the reply then say the ledger is closed for every session that reads the checkout's pointer; a session with a pointer of its own keeps its ledger.

## Push review

The pane has one review button. Press it, or run `/gateway-review on` or `/gateway-review off`. With review on, a `git push` or `gh pr create` waits until `cross-reviewer` has approved the branch diff. The toggle works in every mode, also while a ledger is active. `/gateway-review` with no argument says the current state. Version 2 only. What the review does and does not cover: [Push review](../gateway-router/README.md#push-review) in the core README.

## Where the choice lives

This section is about version 2 configs.

Each Claude Code session keeps its choice in its own directory, `.claude/briefs/sessions/<session id>/`: `MODE`, `REVIEW`, and `ACTIVE` when it runs a ledger. Two chats in one checkout can run different modes, and a ledger one of them starts does not lock or count the other. A session without its own file reads the checkout's `.claude/briefs/MODE` and `.claude/briefs/REVIEW`, which gateway-router-mode 0.3 and older write, so an older pane still works, with one choice for the whole checkout. The pane, the status line and each prompt read the files every time. The mod keeps no copy. It needs gateway-router 0.11.0 or later: an older core reads only the checkout's files and never sees a pick made here.

What the files mean:

- No file: the project default from the config.
- Empty `MODE`: `auto`.
- A mode name in `MODE`, `on` or `off` in `REVIEW`: that choice.
- Any other text, or more than 64 bytes: invalid. The pane names the file (for example `mode: unreadable (.claude/briefs/sessions/<id>/MODE), gates strict`) and the hooks take the strict reading. Pick a mode to rewrite the file.
- A failed write of a choice changes nothing. A command shows the error in its reply and the status line; a press shows it in the pane. A switch away from a ledger writes two files; what a half-done one leaves is described above.
- `gates off` appears next to the mode when the config sets `"gates": "off"`.

When the choice resets:

- A new session has no choice of its own, so it starts on the project default, unless the checkout's files from an older pane or a checkout-wide ledger apply.
- `/clear` starts a new session id in the same Claude process, and the core plugin moves the choice and the ledger to it.
- A resume and a compaction keep the id and the choice.
- The checkout's files, from an older pane, are reset by the core plugin as before: on a new session the mode goes back to the project default, and review is reset only from off.
- On version 2 the mod never writes the files at session start.

## Version 1 and version 2

A project's `.claude/gateway-router.json` is one of two config versions, and the mod follows it. The current init writes version 2; version 1 is an older setup that still works.

- **Version 1** (the config has a `profile`): the mod acts only for `routed`, with four modes and no review toggle. The pick is saved in `.claude/briefs/MODE` for the whole checkout.
- **Version 2** (the config has `defaultMode` and `review`, no `profile`): the pane is active in every project. It adds `direct`, the review toggle and one choice per session. To move a project to version 2, rerun `/gateway-router:init` and choose Keep and refresh.

On a version 1 setup the pick survives `/clear`, a resume and a compaction, and a restart while a ledger is active. There a fresh session with no active ledger starts in `auto`, so the mode of yesterday's feature does not run today's one-line fix. That reset needs a host that says how the session started. Claude Code 2.1.326 does not, so there the pick stays until you change it: check the status line, and run `/gateway-mode auto` to clear it.

## Install or update

In a terminal:

1. `claude plugin marketplace update aiven-internal-ai-infra`
2. `claude plugin update gateway-router@aiven-internal-ai-infra`. You need 0.11.0 or later for one choice per session; `claude plugin list` shows the version.
3. First time: `claude plugin install gateway-router-mode@aiven-internal-ai-infra`. Already installed: `claude plugin update gateway-router-mode@aiven-internal-ai-infra` (install does not update). You need 0.4.1 or later to switch mode while a ledger is active.

Then in Claude Code, started through your gateway when the project uses one (`aiven-ai-gateway launch claude` or `aiven-llm claude`). The `/plugin` menu does the same three steps if you prefer it:

4. In each project where you use gateway-router, run `/gateway-router:init` again. On a project that has a config, choose Keep and refresh: it keeps your models, and Change a model at the confirmation changes one. A 0.7.0 project has no config, so init upgrades it from the aliases it finds and goes to the confirmation. Either way it writes the role files and the ledger command (`.claude/ledger.mjs`) again. For the judge, pick a model different from both the architect and the reviewer if your gateway has one; otherwise take the default.
5. Restart Claude Code so the new agents and the mod load. Restart the other sessions of the checkout too.

The mod is active only in projects where `/gateway-router:init` has run. Elsewhere it stays out of the way. On a version 1 config it is active only for `routed`; on version 2 it is always active.

## While it runs

- **See where things stand:** `node .claude/ledger.mjs resume` prints the goal, every open task with its criterion and last check, the decisions made, and what comes next. Nobody needs to remember any of it.
- **A dispatch is blocked:** the message says why and what to do. Usually that means a review hit its cap and the judge takes over, or a task is waiting for you.
- **The session asks you a question** after the judge escalated: answer it in chat. The session records your answer with `ledger.mjs answer`, and the task continues.
- **"CONTEXT RESET"** appears past 100K tokens while a ledger is active: run `/clear`. The new session starts from the ledger, in the same mode.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| No pane, no `/gateway-mode` command | `/gateway-router:init` has not run in this project, or Claude Code was not restarted after installing. |
| The pane does not open by itself | It opens unasked only at session start, when the session has no mode yet or a ledger task waits on you, and then only in a wide terminal (about 144 columns). Run `/gateway-mode` to open it at any time and width. |
| No pane in a project with a version 1 config set to `solo` or `reviewed` | The pane is active in version 1 only for `routed`. Rerun `/gateway-router:init` and choose Keep and refresh to move to version 2, where the pane is always active. |
| `/gateway-review` says it needs a version 2 setup | The project config is version 1. Rerun `/gateway-router:init` and choose Keep and refresh. |
| `/gateway-mode <mode>` replies "A ledger is active in mode …" and nothing changes | The session has an active ledger, and the command asks before closing it. Run `/gateway-mode <mode> --close`, or press the mode in the pane and answer the question. |
| The status line says `mode: unreadable (…), gates strict` | The file it names cannot be read as what it should hold. If it names `.claude/gateway-router.json`, the config is invalid: rerun `/gateway-router:init`. Otherwise it is a choice file or a ledger pointer: pick a mode to rewrite it. |
| `/gateway-mode` registered twice | An older copy of the mod is loaded from a development folder. Restart without it. |
| The session ignores the mode | Check the status line shows the mode you picked. If the request clearly does not fit, the session says so in one line and suggests another mode; switch, or tell it to keep yours. |
| A gate blocks something you need | `GATEWAY_ROUTER_GATES=off` in your shell turns every gate off for that session. It is for you to set, not the model. The ledger still records everything. |

## What changed since you last used gateway-router

- **You pick the mode.** `direct`, `quick`, `design`, `build` or `research`, each with its own flow ([Pick a mode](#pick-a-mode)). Before, every task got the same loop.
- **Progress lives in a task ledger, not in the session's memory.** Each task has a criterion and a check. Only the check can mark a task done. A command check also names a deliberate break of the code ("mutation") that must fail, so a check that cannot fail is caught.
- **Review runs once, as a gate, and the loop is capped.** After 2 review rounds on a task, or 4 dispatches with no progress, the hooks stop and send the task to a new `judge` role. The judge settles disputes by running the evidence, not by weighing which model sounds surer, and its ruling is final for that round.
- **A long session can reset.** Past 100K tokens, while a ledger is active, the main session saves its state to the ledger and asks you to run `/clear`. The fresh session picks up from the ledger.
- **The architect patches its documents** instead of rewriting them whole, so a long spec no longer hits the output limit and gets lost.
- **Each session has its own mode, review and ledger** (gateway-router 0.11.0), so two chats in one checkout no longer share them.
- **You can leave a ledger from the pane** (0.4.1), after a question, without a terminal.

## Feedback

If a task still runs long or picks the wrong flow, send the gateway-router maintainers three things: the mode you picked, the output of `node .claude/ledger.mjs resume`, and the time it took.

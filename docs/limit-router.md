# limit-router guide

How this fork plans work around your plan's usage limits, splits it between Claude and Codex, and lets you steer from your phone.

Contents: [The budget](#the-budget) · [What each level does](#what-each-level-does) · [The Claude/Codex split](#the-claudecodex-split) · [Handoff](#handoff) · [Phone control](#phone-control) · [Settings](#settings) · [Known limits](#known-limits)

## The budget

Claude Code reports your plan's usage in one place only: the JSON it sends to a status line script. It reports `rate_limits.five_hour` and `rate_limits.seven_day`, each with `used_percentage` and `resets_at`, for Pro and Max subscribers after the session's first reply. No hook receives it.

So init installs a status line: `.claude/usage-status.mjs`, which runs `hooks/usage-capture.mjs`. On every refresh it:

1. Saves the usage account-wide in `~/.claude/limit-router/usage.json`, so every project sees what the account has left.
2. Saves a copy in the project's `.claude/briefs/USAGE.json` for the mode pane, which can read project files only.
3. Prints your old status line, if you had one, followed by `claude 5h 62% ↻15:40 (ok)`.

Codex usage is read on a best-effort basis from Codex's own session logs (`~/.codex/sessions/`). OpenAI has no official usage command, so when the logs can't be read, Codex counts as `unknown`.

Each provider gets a level from its worse window:

| Level | 5-hour window | Weekly window |
|---|---|---|
| `ok` | under 70% | under 80% |
| `tight` | 70% or more | 80% or more |
| `low` | 85% or more | 90% or more |
| `exhausted` | 98% or more, or a rate-limit error | 98% or more |

Some details:
- `low` within 30 minutes of the window's reset reads as `tight`, since the rest is about to come back anyway.
- A window whose reset has passed reads as `ok`.
- A report older than 10 minutes is `unknown`.
- With no report at all (an API key, a gateway, before the first reply), nothing is enforced.

## What each level does

You see the budget in three places: the status line, the mode pane, and a `Budget:` line attached to every prompt, so the session plans with it.

| Level | Dispatches (model-pin gate) | Stop (budget-guard) |
|---|---|---|
| `ok` | as configured | nothing |
| `tight` | one effort level lower, unless the dispatch set its own effort | nothing |
| `low` | build dispatches go to Codex if it's approved and has room; otherwise they run at `low` effort | once per usage window: record state, then hand tasks to Codex or pause |
| `exhausted` | build dispatches go to Codex, or are held with a pause instruction | the same |

Code is never moved to a cheaper Claude tier to save budget. It runs on the builder's model, on Codex, or after the reset. The native recommendation for the builder is `sonnet`; `haiku` only reads.

When Claude's limit is hit mid-turn, the `StopFailure` hook marks Claude `exhausted` and notifies your phone. Claude Code waits for the reset and continues (its `autoContinueAtUsageLimit` setting, on by default). At session start, the ledger's resume view shows the budget and any pause, so the work picks up where it stopped.

## The Claude/Codex split

Every ledger task has a `provider`: `claude`, `codex` or `auto` (the default).

    node .claude/ledger.mjs add-task --id T3 ... --provider codex
    node .claude/ledger.mjs provider T3 claude      # reassign
    node .claude/ledger.mjs plan-budget             # both budgets and the proposed split
    node .claude/ledger.mjs plan-budget --apply     # set it on the auto tasks

`plan-budget` decides each `auto` task like this:

| Situation | Goes to |
|---|---|
| Codex not approved | Claude |
| A judged claim (`--check judge`) | Claude |
| Claude `low` or `exhausted` | Codex |
| Codex `low` or `exhausted` | Claude |
| A big task (`high` effort or more) | Whichever plan has more room |
| A small task while Claude is `tight` | Codex |
| Anything else | Claude |

A task set to `claude` or `codex` keeps that setting. A dispatch of the Claude `builder` on a Codex task is blocked with the handoff command to run instead.

The architect runs `plan-budget` after writing a plan, and keeps tasks small enough to finish inside one usage window.

## Handoff

    node .claude/handoff.mjs codex --task <id>          # build one ledger task
    node .claude/handoff.mjs codex --prompt-file <f>    # free-form work, no ledger
    node .claude/handoff.mjs codex --review [--base <ref>]

- It refuses to run unless Codex was approved at init, and runs nothing in that case.
- Codex gets the plugin's own role instructions: the `builder` template for building, the `cross-reviewer` template for review. A Codex task therefore follows the same test-first, commit-and-evidence rules as a Claude one.
- After a build, the ledger's `check` runs. Codex saying it is done is not enough.
- Each handoff counts as a dispatch, so a task that never passes reaches the stall cap and goes to the judge.
- The brief and Codex's last message are kept in `.claude/briefs/handoffs/`.
- `--review` runs Codex read-only (`--sandbox read-only`) and ends with the same `VERDICT:` line the gates read.
- With Codex approved, the `cross-reviewer` agent runs Codex's review first. It re-runs the evidence of each serious finding and gives its own verdict, so the push review and the ledger's review tasks work unchanged, now with a second vendor's eyes.

It calls `codex exec` with `--full-auto` (build) or `--sandbox read-only` (review), plus `--model` when you picked one, `--output-last-message <file>`, and the prompt on stdin. Set `GATEWAY_ROUTER_CODEX_BIN` to use another binary. The timeout is `GATEWAY_ROUTER_HANDOFF_TIMEOUT_S` seconds (default 1800).

## Phone control

Work stays on your PC: your files, your Codex sign-in and the usage data. Your phone steers it.

1. **Remote Control.** Start a session with the script:

       powershell -ExecutionPolicy Bypass -File scripts\start-remote.ps1 -Project C:\path\to\project

   It runs `claude --remote-control <name>` in the project and keeps the PC awake (the screen may still turn off) until Claude exits. Open the session in the Claude mobile app or at claude.ai/code to read progress, answer questions, approve actions, and run `/gateway-mode` or `/gateway-review`.

   With `-Server` it runs `claude remote-control` instead, so you can start new sessions from the phone. `-Server -Continue` reattaches to the last one for that folder.

2. **Notifications (optional).** At init, pick an ntfy topic, a hard-to-guess name, and subscribe to it in the free ntfy app. You get one line when:
   - work checkpoints or pauses for the limit
   - the limit is hit
   - a Codex task passes or fails its check

   Messages carry the project folder name and that line, never code. Anyone who knows the topic name can read it, so pick a random one, or set `notify.server` in the config to your own ntfy server.

Cloud sessions (claude.ai/code without Remote Control) run on Anthropic's machines, where your Codex sign-in and usage files don't exist, so the split does not work there.

## Settings

Init writes these in `.claude/gateway-router.json`. Rerun `/gateway-router:init` to change them.

| Key | Meaning |
|---|---|
| `providers.codex.approved` | `true` only if you approved Codex (`--codex on`) |
| `providers.codex.model` | Codex model, or `null` for Codex's own default (`--codex-model`) |
| `notify.ntfy`, `notify.server` | ntfy topic (`--ntfy <topic>`, `--ntfy off`); server defaults to `https://ntfy.sh` and must be https |
| `statusLine` | whether the usage line is installed (`--status-line on/off`), and the status line it wraps |
| `budget` | optional: `five_hour` / `seven_day` thresholds, `grace_minutes`, `stale_minutes`, and `enforce: false` to show the budget but not act on it |

Escape hatches: `GATEWAY_ROUTER_ALLOW_ANY_AGENT=1` skips the model-pin and budget gate for a session, and `GATEWAY_ROUTER_GATES=off` turns off every gate.

## Known limits

- **Codex usage is unofficial.** It's read from Codex's session logs, whose format OpenAI can change. When they can't be read, Codex is `unknown`: handoffs still run, and `plan-budget` counts it as half full.
- **The Codex CLI flags are untested against a real Codex here.** At the time of writing Codex was not installed on the development machine. Run `node .claude/handoff.mjs codex --review` once after installing it. If a flag has changed, the error names it.
- **Claude usage needs a Pro or Max plan and one reply.** Before that, or on an API key, the budget is unknown and nothing is enforced.
- **The status line refreshes as the session talks.** During one very long subagent run it may go quiet. After 10 minutes the budget reads `unknown`, and the gates stop acting on it until it refreshes.
- **Hooks are guardrails, not a sandbox.** A push hidden in a script or alias is not seen, and the PowerShell parsing covers the common cmdlets, not every way to write a file.
- **Two $20 plans are still two $20 plans.** This spends them well; it does not make them bigger.

# claude-plugin

Claude Code plugins for the Aiven internal LLM gateway. The repo root is the plugin marketplace (`.claude-plugin/marketplace.json`, name `aiven-internal-ai-infra`).

## What it does

Works on AI Gateway (`ai.aiven.io`) and the POC gateway: init reads whichever model list the gateway serves.

The gateway offers many models, and choosing among them for every task is overwhelming. These plugins let you choose once, per project: `/gateway-router:init` reads the gateway's live model list, recommends an alias for the main session and each role, and lets you change any of them. In a session `aiven-ai-gateway` launched, the session's own model is the launcher's to set. After that your coding agent uses the models you picked, and you never name a model while working. Defaults are provided, so accepting them is a valid answer; rerun init to change a model.

Two pieces work together: the `gateway-router` plugin holds your model choices (one per role), and the optional `gateway-router-mode` mod lets you pick how a task runs (`direct`, `quick`, `design`, `build`, `research`) and whether a push waits for a review, without touching models.

How it works:

- **The model picks a role, never a model.** Seven role agents (`architect`, `reasoner`, `cross-reviewer`, `judge`, `builder`, `bulk-reader`, `boilerplate-writer`) each pin one gateway alias. Frontier models do design and review, cheap or self-hosted models do volume work, and a role keeps the same model for its whole loop.
- **Outside `direct`, the main session only dispatches.** Hooks block it from editing code or reading big files, and put an agent sent without a model on a default tier.
- **Loops are bounded.** Work runs in a mode (`quick`, `design`, `build`, `research`). In `design` and `build`, a task ledger tracks each task's check, review rounds are capped, and a `judge` role settles disputes by running the evidence.
- **The setup stays out of git.** Per-project setup is written to git-excluded files (`.claude/agents/`, `.claude/settings.local.json`, `CLAUDE.local.md`). A file git already tracks stays shared, and init warns about it.

Why pinned aliases and not `smart-router` or `adaptive-router`: auto-routers classify each request alone, so in an agent loop a different model can pick up mid-task. Fine for chat and one-shot calls, wrong for agents.

## Plugins

| Plugin | What it is | Docs |
|---|---|---|
| `gateway-router` | Role agents, modes, task ledger, judge, gates, `/gateway-router:init` | [README](gateway-router/README.md) |
| `gateway-router-mode` | Companion mod: a pane and `/gateway-mode` command to pick the mode. Does nothing without `gateway-router` | [README](gateway-router-mode/README.md) |
| `mattpocock-skills` | Third-party skills (grilling, tdd, code-review, pr), pinned to a reviewed upstream commit. Roles use them when installed. Not in this directory | `.claude-plugin/marketplace.json` |

## Install

```
aiven-llm claude
/plugin marketplace add jasamkos/gateway-router-plugin
/plugin install gateway-router@aiven-internal-ai-infra
/plugin install gateway-router-mode@aiven-internal-ai-infra   # optional: mode pane
/gateway-router:init                                          # required, once per project
```

Restart Claude Code after init. The gates act only in projects where init ran, so installing user-wide leaves other projects alone.

## Other harnesses (Pi, OMP, Codex, Opencode, Cursor)

The plugin packaging is Claude Code only, but the idea ports: roles are plain prompt text plus a pinned gateway alias. Point your coding agent at this repo and ask it to configure itself. For example:

> Read https://github.com/jasamkos/gateway-router-plugin, the section "Porting to another harness" in `claude-plugin/gateway-router/README.md`, and the role prompts in `claude-plugin/gateway-router/skills/init/templates/agents/`. Set up the same roles in this project for this harness. First show me the gateway's model aliases with prices and ask which alias I want for each role, and for the main session. Take the gateway URL and key from my environment, never write the key to a file, and keep the setup out of git.

Your agent needs the gateway URL and a key in its environment, and a harness that can pin a model per subagent or mode. Without pre-tool hooks you get the roles and the loop but not the gates; the ledger and judge also lean on hooks, so the porting section does not cover them. The mode pane is Claude Code only.

## Layout

```
claude-plugin/
  gateway-router/        plugin: hooks/ (gates, ledger), skills/ (gateway-router, init + agent templates), test.sh
  gateway-router-mode/   mod: hooks/register.tsx (pane, /gateway-mode, status line)
  docs/                  design: gateway-router-modes-ledger-judge-spec.md
```

Further design specs: `docs/superpowers/specs/` at the repo root.

## Test

```
bash claude-plugin/gateway-router/test.sh
claude plugin test claude-plugin/gateway-router-mode   # local only, CI has no Claude Code
node --test claude-plugin/gateway-router-mode/hooks/contract.check.mjs   # the pane's contract with the core plugin, local only
```

## Status

Experimental.

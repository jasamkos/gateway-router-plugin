# limit-router

Claude Code plugins that plan work around your plan's usage limits, and split it between Claude and Codex when you approve both.

This is a fork of [jasamkos/gateway-router-plugin](https://github.com/jasamkos/gateway-router-plugin) (MIT). Upstream routes each role to a pinned model. This fork adds:

- **A budget from your real usage.** Claude Code reports your Pro or Max plan's 5-hour and weekly usage only to the status line. limit-router installs a status line that records it, keeping any status line you already had. Every hook, every prompt and the mode pane then work from that budget: `ok`, `tight`, `low` or `exhausted`.
- **Planning with that budget.**
  - At `tight`, dispatches run one effort level lower.
  - At `low`, the ledger is checkpointed and building moves to Codex. If Codex isn't approved, the current task finishes and work pauses until the reset.
  - At `exhausted`, state is recorded and work stops. Claude Code continues by itself after the reset.
  - Code is never moved to a cheaper Claude model to save budget.
- **A Claude/Codex split you approve.** Init asks which plans may run work. With Codex approved, `node .claude/ledger.mjs plan-budget` proposes who builds each task from what each plan has left. `node .claude/handoff.mjs codex --task <id>` runs Codex with the builder role's own instructions, and the task's ledger check decides whether it is done. Codex also reviews diffs as a second vendor. Nothing runs on Codex unless you said yes at init.
- **Steering from your phone.** `scripts/start-remote.ps1` starts Claude Code with Remote Control and keeps the PC awake while it runs. Optional ntfy notifications tell you when work pauses, hands off or finishes.
- **Windows.** The gates now treat Claude's `PowerShell` tool like `Bash`, so a push or an edit from PowerShell is no longer missed.

The two plugins keep their upstream names, `gateway-router` and `gateway-router-mode`, so their commands are unchanged.

Status: experimental.

## Install

In Claude Code:

    /plugin marketplace add elraskoni/limit-router
    /plugin install gateway-router@limit-router
    /plugin install gateway-router-mode@limit-router
    /gateway-router:init

On a Claude plan, choose **Claude plan** when init asks about the backend. Init then asks which plans may run work and whether you want phone notifications. Restart Claude Code after init, then run `/gateway-mode` to pick a mode.

For Codex, install it and sign in with your ChatGPT account first:

    npm install -g @openai/codex
    codex login

Read [docs/limit-router.md](docs/limit-router.md) for how the budget, the split, the handoff and phone control work, and for their limits.

## Documentation

| Read | For |
|---|---|
| [docs/limit-router.md](docs/limit-router.md) | This fork: the budget, the Claude/Codex split, handoff, phone control, known limits |
| [claude-plugin/README.md](claude-plugin/README.md) | Overview of both plugins and how they fit together |
| [claude-plugin/gateway-router/README.md](claude-plugin/gateway-router/README.md) | Quick start, modes, push review, roles, ledger and judge, what init writes, hooks |
| [claude-plugin/gateway-router-mode/README.md](claude-plugin/gateway-router-mode/README.md) | The pane, picking a mode, switching mode while a ledger is active |
| [claude-plugin/docs/gateway-router-modes-ledger-judge-spec.md](claude-plugin/docs/gateway-router-modes-ledger-judge-spec.md) | Design of the modes, the ledger and the judge |

## Layout

    .claude-plugin/marketplace.json     the plugin marketplace
    claude-plugin/gateway-router/       plugin: hooks, skills, role templates, test.sh, test-limit.sh
    claude-plugin/gateway-router-mode/  mod: the pane, its commands and status line
    claude-plugin/docs/                 upstream design documents
    docs/limit-router.md                this fork's guide
    scripts/start-remote.ps1            Remote Control with the PC kept awake (Windows)
    test-linux.sh                       every suite in a Linux container

## Test

    bash test-linux.sh            # all suites in Docker: core, limit-router, contract, mod
    bash test-linux.sh --no-mod   # skips installing Claude Code in the container

The suites use POSIX paths, so on Windows run them through `test-linux.sh`, which needs Docker. On Linux or macOS you can also run them directly:

    bash claude-plugin/gateway-router/test.sh
    bash claude-plugin/gateway-router/test-limit.sh
    node --test claude-plugin/gateway-router-mode/hooks/contract.check.mjs
    claude plugin test claude-plugin/gateway-router-mode

## License

MIT, see [LICENSE](LICENSE). Upstream copyright Aiven Oy; this fork's changes copyright elraskoni. The `mattpocock-skills` entry in the marketplace points to [mattpocock/skills](https://github.com/mattpocock/skills), which has its own MIT license.

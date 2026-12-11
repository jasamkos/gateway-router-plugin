# gateway-router-plugin

Two Claude Code plugins that let you choose models once per project instead of per task.

- **`gateway-router`**: seven role agents (`architect`, `reasoner`, `cross-reviewer`, `judge`, `builder`, `bulk-reader`, `boilerplate-writer`), each pinned to one model. For a role the session picks the role, never a model; other agents run on a model tier. Hooks keep the roles on their pins, a task ledger tracks long work, and a judge ends review loops.
- **`gateway-router-mode`**: a pane and two commands, `/gateway-mode` and `/gateway-review`, to pick per task how the work runs (`direct`, `quick`, `design`, `build`, `research` or `auto`) and whether a push the session makes waits for a review. A push from a terminal or CI is not covered.

It was built for the Aiven LLM gateway and also works on a Claude plan with no gateway.

Status: experimental.

## Install

In Claude Code:

    /plugin marketplace add jasamkos/gateway-router-plugin
    /plugin install gateway-router@aiven-internal-ai-infra
    /plugin install gateway-router-mode@aiven-internal-ai-infra
    /gateway-router:init

Restart Claude Code after init, then run `/gateway-mode` to open the pane and pick a mode. Init is required once per project; the gates and the pane stay inactive in projects where it has not run.

The marketplace in this repository is named `aiven-internal-ai-infra`, which is why the install commands end in that name.

## Documentation

| Read | For |
|---|---|
| [claude-plugin/README.md](claude-plugin/README.md) | Overview of both plugins and how they fit together |
| [claude-plugin/gateway-router/README.md](claude-plugin/gateway-router/README.md) | Quick start, modes, push review, roles, ledger and judge, what init writes, hooks, upgrading, porting to another harness |
| [claude-plugin/gateway-router-mode/README.md](claude-plugin/gateway-router-mode/README.md) | Opening the pane, picking a mode, switching mode while a ledger is active, troubleshooting |
| [claude-plugin/docs/gateway-router-modes-ledger-judge-spec.md](claude-plugin/docs/gateway-router-modes-ledger-judge-spec.md) | Design of the modes, the ledger and the judge |

## Layout

    .claude-plugin/marketplace.json   the plugin marketplace
    claude-plugin/gateway-router/     plugin: hooks, skills, role templates, test.sh
    claude-plugin/gateway-router-mode/  mod: the pane, its commands and status line
    claude-plugin/docs/               design documents

## Test

    bash claude-plugin/gateway-router/test.sh
    claude plugin test claude-plugin/gateway-router-mode
    node --test claude-plugin/gateway-router-mode/hooks/contract.check.mjs

The first needs Node, git, perl and shasum, and runs shellcheck when it is installed. The second needs Claude Code installed. The third needs a Node version that can load TypeScript.

## License

MIT, see [LICENSE](LICENSE). The `mattpocock-skills` entry in the marketplace points to [mattpocock/skills](https://github.com/mattpocock/skills), which has its own MIT license.

## Usage-limit planning (Claude Pro/Max and ChatGPT Plus)

`gateway-router` can also plan around your plan's usage limits and split work with Codex CLI, but only between providers you approve at init. See [docs/limit-router.md](docs/limit-router.md).

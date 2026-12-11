---
name: init
description: Set up gateway-router in the current project, change its setup, or remove it. Required once per project. Asks how you reach Claude (the Aiven gateway or a Claude plan), what a new session starts in (direct or auto), whether a push waits for a review by default, and which models to use (the current recommendation or your own), then writes the config, agents, local settings and CLAUDE.local.md block, all kept out of git.
---

# gateway-router init

Run this once per project, and again to change a model, the start mode, the review default, toggle the gates or remove the setup. Nothing else in the plugin acts on a project until it has run.

There is one setup per project. You pick the mode and the push review per task afterwards, in the Gateway mode pane (`/gateway-mode <mode>`, `/gateway-review on|off`). Init only sets what a new session starts with: the start mode (`direct` or `auto`) and the review default (`on` or `off`). It always writes the seven role agents and the ledger shim, so any mode can run in any project.

## Steps

1. When `.claude/gateway-router.json` exists, start at step 3: its menu comes before any question about the backend or any check of gateway credentials, because Remove and a switch to a Claude plan need neither. Come back here only when step 3 sends you.

   Ask how the user reaches Claude, then check the environment. Run in Bash:

       node "${CLAUDE_PLUGIN_ROOT}/skills/init/models.mjs" --backend

   It prints `gateway` when `ANTHROPIC_BASE_URL` is set and a key is configured for it, else `native`. It does not test the key: the fetch in step 2 does. A blank `ANTHROPIC_AUTH_TOKEN` in a gateway session is normal: `aiven-ai-gateway launch claude` blanks it on purpose, and Claude Code gets the key through an `apiKeyHelper` that prints the launcher's key file for that gateway (`~/.config/aiven/ai-gateway-key`, or a file in `~/.config/aiven/ai-gateway-keys/`). `models.mjs` reads the same file. Do not look for the token in the environment, settings files or other processes, and never print a key. If the command fails (a key file it cannot use), take the answer as `native` for the recommendation; only when the user then picks the gateway, repeat its message and stop.

   The answer only picks which option to mark "(Recommended)". Ask one question: "How do you reach Claude in this project?" Options: `Aiven gateway`: "Models from the gateway, including other vendors and open-weight ones. Needs a session started through the gateway launcher." `Claude Enterprise or another Claude plan`: "Claude's own models only: fable, opus, sonnet and haiku. No gateway." When step 3 sent you here to keep the stored backend, skip the question: the config's `backend` field (absent means gateway) is the answer.

   - Gateway: if the command did not print `gateway`, stop and tell the user to relaunch through the gateway: `aiven-ai-gateway launch claude` (after `aiven-ai-gateway setup claude` once), or any launch that exports `ANTHROPIC_BASE_URL` and `ANTHROPIC_AUTH_TOKEN`, as `aiven-llm claude` does on the LiteLLM gateway. Go to step 2.
   - Claude plan, when the command printed `gateway`: the environment still points at a gateway, and a project setting cannot unset `ANTHROPIC_BASE_URL` or `ANTHROPIC_AUTH_TOKEN`. Say so: after init, relaunch Claude Code without both variables, or requests keep going to the gateway. Render also prints a warning. If `aiven-ai-gateway setup claude` made the gateway the default, `~/.claude/settings.json` holds the gateway's `apiKeyHelper`, base URL and model aliases too, and a relaunch without the variables still goes to the gateway: tell the user to undo setup's changes in that file, keeping their own (setup named a timestamped backup of the file it changed, to compare against), and check `/status`.
   - Claude plan, when `ANTHROPIC_API_KEY` is set (`test -n "$ANTHROPIC_API_KEY" && echo api-key`, never print the value): say that Claude Code then bills that API account, not the plan, until the key is unset and the user signs in with `/login`.
   - Claude plan: nothing to fetch. Skip step 2. In every command below, `R` stands for `node "${CLAUDE_PLUGIN_ROOT}/skills/init/render.mjs" --project "$PWD" --backend native`, and the models are the tiers `opus`, `fable`, `sonnet` and `haiku` instead of gateway aliases. Go to step 3.

2. Gateway only. Fetch the model list once. Run in Bash:

       f=$(mktemp "${TMPDIR:-/tmp}/gateway-router-models.XXXXXX") && node "${CLAUDE_PLUGIN_ROOT}/skills/init/models.mjs" --json > "$f" && node "${CLAUDE_PLUGIN_ROOT}/skills/init/models.mjs" --table "$f" > /dev/null && echo "saved: $f"

   `models.mjs` reads `/v1/model/info` (LiteLLM gateway) and falls back to `/v1/models` (AI Gateway, `ai.aiven.io`).; the upstream column is empty on AI Gateway. Aliases differ between the two (for example `claude-haiku` and `claude-haiku-5-5`, `gpt-astra` and `gpt-6-astra`); use the names the dry run shows. AI Gateway has no `claude-fable` and no `verda`, and `aiven-model` is its auto-router: never offer it.

   If it fails with `no response from <host>`, the connection failed before the gateway answered, which a wrong key does not cause: do not ask the user for a token first. Claude Code's sandbox blocking the network is one cause, so run the command once more unsandboxed. If that also fails, show the user the message and stop. To keep the sandbox on, the user adds the host to `sandbox.network.allowedDomains` in `~/.claude/settings.json`; Node then also has to use the sandbox's proxy (`NODE_USE_ENV_PROXY=1` on a Node that supports it).

   If the command fails, repeat its message to the user and stop: a missing or unusable key file is theirs to fix (`aiven-ai-gateway setup claude`), not a reason to search for the token.

   The second command only checks that the list can be read. Do not print the list: step 5 shows the setup, and the user sees the full table only when they ask for it there or when step 4 finds no recommendation for a slot. The shell does not keep `$f` between Bash calls: write the path the `saved:` line printed into every later command. Every later step passes `--model-info <that path>`, so init checks each alias against the gateway. The file holds no secret.

   In every command below, `R` stands for `node "${CLAUDE_PLUGIN_ROOT}/skills/init/render.mjs" --project "$PWD" --backend gateway --base-url "$ANTHROPIC_BASE_URL" --model-info "$f"`.

3. See what is already here. Run in Bash:

       test -f .claude/gateway-router.json && echo configured || { test -f .claude/agents/builder.md && grep -q 'gateway-router:start' CLAUDE.local.md 2>/dev/null && echo upgrade || echo new; }

   - `configured`: run `node "${CLAUDE_PLUGIN_ROOT}/skills/init/render.mjs" --project "$PWD" --dry-run` (no gateway arguments: it only prints the stored setup), show its output, and ask one question: "This project is set up as shown. What do you want to do?" Options: `Keep and refresh`, `Change something`, `Start over`, `Remove`. The dry run shows the start mode and review the project would get. A setup from gateway-router 0.9.5 or older is stored as a profile: it moves to per-task picking on the next write, as solo -> start in `direct`, review off; reviewed -> `direct`, review on; routed -> `auto`, review off. Tell the user so. Only now settle the backend and build `R` for it:
     - `Remove`: go to step 8. It needs no backend and no credentials.
     - `Start over`: do step 1 with its question (this is how a project switches between the gateway and a Claude plan), step 2 when the answer is the gateway, then step 4. `R` is the one step 1 or 2 gives for the backend the user picked, never the stored one.
     - `Keep and refresh` and `Change something`: the stored backend stays. Do step 1 without its question (on a gateway it checks the credentials), then step 2 on a gateway. Keep and refresh runs `R` with no other flag: same setup, files rewritten by this plugin version, and an older setup moved to per-task picking as above. Change something asks what, then passes only that flag, for example `R --builder glm`, `R --default-mode auto`, `R --review off` or `R --gates off`; go to step 5. An older solo or reviewed setup lacks slots (the reasoner, judge, boilerplate-writer, and the reviewer in solo): each needs its alias or, on a gateway, the model table from step 2, so it can be recommended.
   - `upgrade`: an earlier gateway-router version set this project up, on the gateway. If the user chose a Claude plan in step 1, its aliases mean nothing there: tell them the setup moves to Claude tiers and go to step 4. Otherwise keep its models: read them with `grep -H '^model:' .claude/agents/*.md` and `node -p 'JSON.parse(require("fs").readFileSync(".claude/settings.local.json","utf8")).env.ANTHROPIC_MODEL'` (never `grep` or `cat` that file: it can hold credentials), drop any `[1m]` suffix, and pass each as its flag (`--main`, `--architect` and so on). Whether its gates were on or off carries over by itself. A 0.7.0 setup moves to per-task picking starting in `auto` with review off, which is what it did; pass `--default-mode direct` or `--review on` only when the user asks. Tell the user the seven role files will be rewritten from this version's templates, as every init rerun does. Go to step 5.
   - `new`: go to step 4.

4. Show the modes, then ask. Print this table to the user as it is:

   | Mode | Who edits | Ledger | Good for |
   |---|---|---|---|
   | `direct` | Your session | None | Everyday work: edits, fixes, questions |
   | `quick` | One dispatched agent | None | A one-off fix, with the work kept out of your context |
   | `design` | Role agents | Yes, capped review | A spec, RFC or document |
   | `build` | Role agents, builders in parallel | Yes, plan and diff reviews | Feature work that runs for hours |
   | `research` | Reasoner and bulk-reader | Optional | Diagnosis, comparing options, is X true |
   | `auto` | Nobody until you pick | Depends on the pick | Let the session propose a mode for each task |

   You pick the mode per task in the Gateway mode pane, and the push review (a push waits until `cross-reviewer` approves the current commit) per task too. Then ask three questions in one AskUserQuestion call.

   - "What should a new session start in?" Options, in this order: `direct (Recommended)`: "Your session edits, as in any Claude Code session. Subagents run on pinned cheaper models." `auto`: "Your session proposes a mode for each task and only dispatches until you pick one."
   - "Review before a push by default?" Options, in this order: `on (Recommended)`: "A push the session makes waits until a reviewer agent approves the current commit." `off`: "Nothing waits. Switch it on for one task in the pane."
   - "Which models?" Options: `recommended (Recommended)`: "What the gateway recommends today: a frontier model for design at an effort sized to the task, cheap models for building and volume, another vendor for review." On a Claude plan: "`fable` for design and review, `opus` for hard questions and rulings, `sonnet` for building and for the session you work in, `haiku` only for reading. Effort is sized to the task." `customise`: "Pick each alias yourself."

   For `customise`, start from `recommended` and change slots in step 5.

   If a dry run stops with `no recommended candidate for --<slot>`, this gateway serves none of the plugin's candidates for that slot (a key limited to one vendor, for example). Print the table (`node "${CLAUDE_PLUGIN_ROOT}/skills/init/models.mjs" --table <the saved path>`), ask the user for an alias from it for that slot, add `--<slot> <alias>` and run the dry run again; repeat for each slot it names.

   **Providers and the phone (limit-router).** Nothing runs on a provider the user has not approved, so ask, every time init runs (on a rerun, the current answers are what the dry run shows; offer to keep them). First check Codex. Run in Bash:

       command -v codex >/dev/null 2>&1 && { codex --version; codex login status 2>&1 | head -1; } || echo "codex: not installed"

   Then ask in one AskUserQuestion call:

   - "Which plans may run work in this project?" Options: `Claude only (Recommended when Codex is not installed)`: "Everything runs on your Claude plan." `Claude + Codex`: "Your ChatGPT plan's Codex builds tasks the budget gives it and reviews diffs as a second vendor. Uses your ChatGPT usage, not Claude's." If Codex is not installed or not signed in, say so in the description and that `npm install -g @openai/codex` then `codex login` sets it up; the user may still approve it now.
   - "Phone notifications when work pauses, hands off or needs you?" Options: `Off (Recommended)`: "Use Remote Control in the Claude app to watch the session." `ntfy topic`: "Pushes a one-line status (project folder name and what happened, never code) to the free ntfy app. You pick a hard-to-guess topic name and subscribe to it in the app."

   For `Claude + Codex` add `--codex on`, and ask which Codex model to use only if the user wants a specific one (`--codex-model <name>`); otherwise Codex uses its own default. For Claude only add `--codex off`. For ntfy, ask for the topic (6 to 64 letters, digits, `-` or `_`) and add `--ntfy <topic>`; for Off add `--ntfy off`. The usage status line is always installed (`--status-line on`): it is the only place Claude Code reports how much of the plan is used. If the project or the user already has a status line, it keeps showing, with the budget added after it.

5. Show the setup before writing it. Run `R --default-mode <mode> --review <on|off> --preset <preset> --dry-run` (or, from step 3, the same flags you are about to use plus `--dry-run`). Print its output and every `note:` line. The last column says where each alias came from: `recommended, gateway` (the gateway tags that alias for the slot, so it reflects the newest models), `recommended, built-in list` (the plugin's own list, used until the gateway tags the slot), `kept` or `flag`. A note that an alias drops reasoning effort matters: effort settings do nothing for that role, so say so.

   In a session `aiven-ai-gateway` launched, a note says what init leaves to the launcher: the gateway, the model of each tier (`opus`, `fable`, `sonnet`, `haiku`) and, when a new session starts in `direct`, the session's own model. They stay what the user picked in the launcher's setup, and init writes none of them to the project, so `/model` keeps showing those picks. The `main` row then reads `(launcher)`: do not ask for `main`.

   On a Claude plan, say once that the reviewer is the same vendor as the author, so it catches fewer shared blind spots than a review from another vendor would; the gateway offers one.

   Ask one question: "Write this setup?" Options: `Yes`, `Change a model`, `Other start mode, review, providers or notifications`, and on a gateway `Show all models`. For `Show all models`, run `node "${CLAUDE_PLUGIN_ROOT}/skills/init/models.mjs" --table <the saved path>`, print the table, and ask again.

   For `Change a model` (and for `customise`), run the same command with `--dry-run --options`. It adds one `options <slot>:` line per slot: the aliases to offer, the current pick first, on a gateway each with its price and context window. Do not print those lines, and do not pick aliases from the full table yourself. Ask per slot the user wants to change, at most four questions per AskUserQuestion call. The options are that line's aliases in its order, the first marked "(Recommended)", on a gateway each with its price and context window as the description and `Show all models` last: on that answer print the table as above and ask for the slot again, and the user can type any alias from it. Every role is always asked or recommended, since any mode can run in any project:

   - main: when a new session starts in `direct` it edits code, so pick the model for everyday work, not the strongest one; when it starts in `auto` it only routes, so a cheap fast model. `/model` switches for a task, and the block names the other model. Not asked when the launcher sets it.
   - `architect` (also the `opus` and `fable` tier in `direct`): design, hard diagnosis. The frontier model. Its cost is steered by effort, not by picking a weaker model: it defaults to `medium`, runs at `low` for a small or well-specified question and at `high` only for the most demanding work.
   - `builder` (also the `sonnet` tier): every code change in a subagent. The workhorse: cheap, fast, good at following a plan.
   - `bulk-reader` (also the `haiku` tier): reads a lot, reasons little. The cheapest alias with a large context; a self-hosted one costs nothing per token.
   - `cross-reviewer`: reviews specs, plans and diffs, and a push. Ideally a different vendor from the architect.
   - `reasoner`, `judge`, `boilerplate-writer`: the strongest model for a one-off hard question; a strong model different from both architect and reviewer, since it settles disputes between them and runs rarely; a cheap model that copies a pattern.

   Never offer `smart-router`, `adaptive-router` or `aiven-model` (AI Gateway): they pick a model per request, the gateway then routes every agent of the session through them, and init refuses them. Add each answer as its flag and run the dry-run again until the user says yes.

6. Render: the dry-run command without `--dry-run`. It prints every file it wrote. Repeat any `warning:` or `note:` line on stderr to the user verbatim.

   - "refusing to overwrite agents this plugin did not write": the project has its own agent with a role's name. Tell the user which files, and let them choose: rename theirs, or rerun with `--force` to replace them. Never add `--force` yourself.
   - "warning: already committed": an earlier setup is in the repo history. Tell the user, and let them decide on `git rm --cached`.
   - "is an active ledger", "is a review choice" or "is a push review record", ending "Nothing was changed.": moving an older setup stopped at a file its old profile never wrote. Name the file, and let the user move it away or finish the ledger (`node .claude/ledger.mjs close`), then rerun. Never delete it yourself.

7. Check for two plugins, in every project: any mode can run in any project. First Matt Pocock's skills. Run in Bash:

       f=~/.claude/plugins/installed_plugins.json; grep -q '"mattpocock-skills@aiven-internal-ai-infra"' $f 2>/dev/null && echo installed || { grep -q '"mattpocock-skills@' $f 2>/dev/null && echo unpinned || echo missing; }

   If `installed`: tell the user the roles use it. The main session grills them with `grill-with-docs` before a feature brief and writes PR bodies with `pr`. Architect writes specs and plans in the `to-spec` and `to-tickets` formats into `docs/`, never an issue tracker. Builder runs `tdd`, and cross-reviewer reviews on the Spec and Standards axes. If `missing`: recommend installing it with `/plugin install mattpocock-skills@aiven-internal-ai-infra` (the marketplace this plugin came from, which pins it to an upstream commit Aiven reviewed), and say a restart is needed. If `unpinned`: the user installed it straight from upstream, which follows its main branch on every update. Recommend `/plugin uninstall mattpocock-skills@mattpocock` then the install command above, so two copies do not register the same skill names. Do not install it yourself: it is third-party prompt text the agents will follow, so the user decides. Until then the roles use their built-in formats.

   Then the mode pane, a separate plugin. Run in Bash:

       node -e 'try{const i=JSON.parse(require("fs").readFileSync(require("os").homedir()+"/.claude/plugins/installed_plugins.json","utf8")).plugins["gateway-router-mode@aiven-internal-ai-infra"];console.log(i?"installed "+(i[0]?.version??"unknown"):"missing")}catch{console.log("missing")}'

   It prints `installed <version>`, `installed unknown` or `missing`. If `installed` with a version of 0.4.0 or newer: "The Gateway mode pane opens at session start the first time you use it in a project, and when a task is already waiting on you. `/gateway-mode` opens it at any time. Pick the mode and the push review per task there; each session keeps its own." If `installed` with a 0.3 version: say "Your Gateway mode pane predates per-session picks: a pick it makes applies to every session in this checkout. Run `/plugin update gateway-router-mode@aiven-internal-ai-infra` and restart." If `installed` with an older version or `unknown`: the pane predates the `direct` mode and the review switch: say "Your Gateway mode pane is older than this gateway-router: it has no `direct` button and no review switch. Run `/plugin update gateway-router-mode@aiven-internal-ai-infra` and restart." If `missing`: "For a pane to pick the mode and the push review per task, run `/plugin install gateway-router-mode@aiven-internal-ai-infra`, then restart. Without it the session starts in the mode above, and `/gateway-mode` and `/gateway-review` do not exist." Do not install it yourself.

8. Remove (only when the user chose it): run `node "${CLAUDE_PLUGIN_ROOT}/skills/init/render.mjs" --project "$PWD" --remove` and print what it removed and what it left. It deletes the files init generated, puts back the settings init replaced, and leaves `.claude/briefs/`, any agent file init did not write and the git exclude rules. If it says the config is not valid JSON, show the message: the user fixes the file, then you run it again. Stop here.

9. Close with a summary of what the user now has: five short lines, filled from what render printed and the last dry-run table. Use the real aliases where a line shows `<...>`.

   - **Written:** sum up in plain words the paths render printed, for example the setup (`.claude/gateway-router.json`), the seven agent files, the ledger shim, the local settings and the block in `CLAUDE.local.md`; name only what it printed. Say render added exclude rules so git ignores them, unless it warned that one is already committed or that the project is not a git repository: then say that instead.
   - **On your next prompt:** "The session starts in `<start mode>`. Pick the mode per task in the Gateway mode pane (`/gateway-mode <mode>`); each session keeps its own pick and ledger, so two chats in one checkout can run different modes." Then, for `direct`: "Your session edits as before, on `<main>`. Subagents run on `<sonnet tier>` and `<haiku tier>` by default." When render noted that the launcher sets the tiers and the session's model, say instead: "Your session edits as before, on the model your launcher set. Subagents run on your launcher's `sonnet` and `haiku` models by default." With gates off, leave the subagent sentence out: nothing pins a subagent's model then. If render warned that a user-level model overrides the main model, say that instead of naming `<main>`. For `auto`: "Your session proposes a mode for each task and only dispatches until you pick one. Try a one-line fix in `quick`." On a Claude plan, add: "Subagents and the session now run on Claude tiers you can see in `/model`; a gateway would add other vendors."
   - **When the session pushes:** "Review is `<on|off>` by default. Switch it for one task with `/gateway-review on|off` in the pane. A new session starts on the default." With review on and gates on: "A push you ask the session to make waits until `cross-reviewer` (`<cross-reviewer>`) approves the current commit." With review off: "Nothing waits." With gates off: "Gates are off, so nothing waits. Rerun `/gateway-router:init` with gates on to hold a push for review."
   - **Budget:** "The status line now shows how much of your Claude plan is used; each prompt carries it and the session plans with it. `node .claude/ledger.mjs plan-budget` shows the Claude/Codex split." Add, when Codex is approved: "Codex builds the tasks the budget gives it and reviews diffs. You approved it; rerun init to withdraw that." With an ntfy topic: "Notifications go to ntfy topic `<topic>`." Then: "To steer from your phone, start sessions with `claude remote-control` and open them in the Claude app."
   - **To change or undo:** "Rerun `/gateway-router:init`: it changes a model, the start mode, the review default or the gates, and Remove undoes the setup. Restart Claude Code now so this setup loads."

Do not edit the rendered files by hand in this session. Rerunning init is the way to change a model, the start mode, the review default or the gates. The one file meant for hand edits is `.claude/gateway-router.json`, and only its `routes` object (see the README).

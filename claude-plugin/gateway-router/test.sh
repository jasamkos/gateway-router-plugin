#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

fail=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# The account-wide usage record and the Codex logs are the user's; every test reads fixtures instead.
export GATEWAY_ROUTER_USAGE_FILE="$tmp/usage.json" CODEX_HOME="$tmp/codex-home"

# Hooks only gate projects where init ran, so they run inside an initialised fixture
# with the tier env cleared, whatever the caller's shell exports.
HOOKS="$PWD/hooks"
fx="$tmp/fx"; mkdir -p "$fx/.claude/agents"; touch "$fx/.claude/agents/builder.md"; echo '<!-- gateway-router:start -->' > "$fx/CLAUDE.local.md"
CLEAN=(-u CLAUDE_PROJECT_DIR -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID -u ANTHROPIC_MODEL -u ANTHROPIC_DEFAULT_OPUS_MODEL -u ANTHROPIC_DEFAULT_SONNET_MODEL -u ANTHROPIC_DEFAULT_HAIKU_MODEL -u ANTHROPIC_DEFAULT_FABLE_MODEL -u GATEWAY_ROUTER_GATES -u CLAUDE_CONFIG_DIR)
hook() { (cd "${HOOK_CWD:-$fx}" && env "${CLEAN[@]}" CLAUDE_CONFIG_DIR="$tmp/nouser" "$@" node "$HOOKS/$H"); }

expect_exit() {
  local want=$1 hook=$2 json=$3
  shift 3
  local got=0
  H=$hook hook "$@" <<<"$json" >/dev/null 2>&1 || got=$?
  if [ "$got" = "$want" ]; then
    echo "ok   $hook $want  $json"
  else
    echo "FAIL $hook want=$want got=$got  $json"
    fail=1
  fi
}

expect_stderr() {
  local hook=$1 json=$2 substr=$3
  local out
  out=$(H=$hook hook <<<"$json" 2>&1 >/dev/null) || true
  if [[ "$out" == *"$substr"* ]]; then
    echo "ok   $hook stderr has '$substr'"
  else
    echo "FAIL $hook stderr missing '$substr'  got: $out"
    fail=1
  fi
}

for f in hooks/*.mjs skills/init/render.mjs skills/init/block.mjs skills/init/models.mjs; do node --check "$f"; done
command -v shellcheck >/dev/null && shellcheck -S warning test.sh

# tests appended per hook below

# Task 4: read-size-gate
seq 1 400 > "$tmp/big.py"
seq 1 10 > "$tmp/small.py"
R=read-size-gate.mjs
expect_exit 2 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/big.py\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/big.py\",\"offset\":10,\"limit\":50}}"
expect_exit 0 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/small.py\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Read\",\"agent_id\":\"a1\",\"tool_input\":{\"file_path\":\"$tmp/big.py\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/missing.py\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/big.py\"}}" GATEWAY_ROUTER_MIN_LINES=1000
expect_exit 2 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cat $tmp/big.py\"}}"
expect_exit 2 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"head -n 500 $tmp/big.py\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cat $tmp/big.py | grep 7\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cat $tmp/small.py\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"git status\"}}"
expect_exit 0 "$R" 'not json'

# Fix round 1, finding 3: quoted path in a Bash command
expect_exit 2 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cat \\\"$tmp/big.py\\\"\"}}"

# Fix round 1, finding 2: head/tail -n N targeted reads
expect_exit 0 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"head -n 5 $tmp/big.py\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"head -5 $tmp/big.py\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"tail -n 20 $tmp/big.py\"}}"
expect_exit 2 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"head -n 500 $tmp/big.py\"}}"
expect_exit 2 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"head $tmp/big.py\"}}"

# Final fix wave, finding 1: only a limit <= threshold is a targeted read
expect_exit 2 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/big.py\",\"limit\":99999}}"
expect_exit 2 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/big.py\",\"offset\":0}}"
expect_exit 0 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/small.py\",\"offset\":0}}"

# Final fix wave, finding 4: segment split on && ; || so a non-piped segment still gates
expect_exit 2 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cd $tmp && cat $tmp/big.py\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cd $tmp && cat $tmp/big.py | grep 7\"}}"
expect_exit 0 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cd $tmp; head -n 5 $tmp/big.py\"}}"

# Final fix wave, finding 9: -c is a byte count, not a line count
expect_exit 2 "$R" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"head -c 400 $tmp/big.py\"}}"

# Final fix wave, finding 7: stderr names the redirect role
expect_stderr "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/big.py\"}}" "bulk-reader"

# Task 5: main-loop-edit-gate
E=main-loop-edit-gate.mjs
expect_exit 2 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}'
expect_exit 2 "$E" '{"tool_name":"Write","tool_input":{"file_path":"lib/y.py"}}'
expect_exit 2 "$E" '{"tool_name":"Write","tool_input":{"file_path":"Dockerfile"}}'
expect_exit 2 "$E" '{"tool_name":"NotebookEdit","tool_input":{"notebook_path":"nb.ipynb"}}'
expect_exit 0 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"docs/notes.md"}}'
expect_exit 0 "$E" '{"tool_name":"Write","tool_input":{"file_path":"config.yaml"}}'
expect_exit 2 "$E" '{"tool_name":"Write","tool_input":{"file_path":".claude/settings.json"}}'
expect_exit 2 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"/repo/.claude/settings.local.json"}}'
expect_exit 2 "$E" '{"tool_name":"Write","tool_input":{"file_path":"/repo/.claude/agents/builder.md"}}'
expect_exit 2 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"echo '{}' > .claude/settings.local.json\"}}"
expect_exit 0 "$E" '{"tool_name":"Write","tool_input":{"file_path":".claude/briefs/2026-10-01-x.md"}}'
expect_exit 0 "$E" '{"tool_name":"Write","tool_input":{"file_path":"docs/settings.json"}}'
expect_exit 0 "$E" '{"tool_name":"Write","tool_input":{"file_path":".claude/settings.json"}}' GATEWAY_ROUTER_ALLOW_MAIN_EDITS=1
expect_stderr "$E" '{"tool_name":"Write","tool_input":{"file_path":".claude/settings.json"}}' "belong to the user"
expect_exit 0 "$E" '{"tool_name":"Edit","agent_id":"a1","tool_input":{"file_path":"src/x.ts"}}'
expect_exit 0 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}' GATEWAY_ROUTER_ALLOW_MAIN_EDITS=1
expect_exit 0 "$E" 'not json'

# Fix round 1, finding 1: Bash writes bypassing the edit gate
expect_exit 2 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"echo x > src/a.ts\"}}"
expect_exit 2 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"tee src/a.ts\"}}"
expect_exit 2 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"sed -i 's/a/b/' lib/y.py\"}}"
expect_exit 0 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cat src/a.ts | grep x\"}}"
expect_exit 0 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"echo x > notes.md\"}}"
expect_exit 0 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"git status\"}}"
expect_exit 0 "$E" "{\"tool_name\":\"Bash\",\"agent_id\":\"a1\",\"tool_input\":{\"command\":\"echo x > src/a.ts\"}}"

# Final fix wave, finding 2: sed -i scoped to its own segment, not the whole command
expect_exit 0 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"grep -i todo src/a.ts | sed -e s/x/y/\"}}"

# Final fix wave, finding 3: tee target is the token after tee, not any code path in the command
expect_exit 0 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"pytest tests/test_x.py | tee /tmp/log\"}}"
expect_exit 2 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"echo x | tee -a src/a.ts\"}}"

# Final fix wave, finding 8: user escape covers Bash writes too
expect_exit 0 "$E" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"echo x > src/a.ts\"}}" GATEWAY_ROUTER_ALLOW_MAIN_EDITS=1


# Task 6: model-pin-gate
M=model-pin-gate.mjs
for role in architect reasoner builder cross-reviewer bulk-reader boilerplate-writer; do
  expect_exit 0 "$M" "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"$role\",\"prompt\":\"x\"}}"
done
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"gateway-router:builder","prompt":"x"}}'
expect_exit 2 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"x"}}'
expect_exit 2 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","model":"opus","prompt":"x"}}'
expect_exit 2 "$M" '{"tool_name":"Agent","tool_input":{"prompt":"x"}}'
# Nested dispatches are gated too: a frontier role's unpinned helper would inherit the frontier model.
expect_exit 2 "$M" '{"tool_name":"Agent","agent_id":"a1","tool_input":{"subagent_type":"general-purpose","prompt":"x"}}'
expect_exit 0 "$M" '{"tool_name":"Agent","agent_id":"a1","tool_input":{"subagent_type":"Explore","prompt":"x"}}' ANTHROPIC_DEFAULT_HAIKU_MODEL=verda
expect_exit 0 "$M" '{"tool_name":"Agent","agent_id":"a1","tool_input":{"subagent_type":"general-purpose","model":"sonnet","effort":"high","prompt":"x"}}' ANTHROPIC_DEFAULT_SONNET_MODEL=claude-haiku
expect_exit 0 "$M" '{"tool_name":"Agent","agent_id":"a1","tool_input":{"subagent_type":"bulk-reader","effort":"low","prompt":"x"}}'
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"x"}}' GATEWAY_ROUTER_ALLOW_ANY_AGENT=1
expect_exit 0 "$M" 'not json'

# A pinned role with a model override: the override is dropped and the dispatch goes through on the pin
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"builder","model":"opus","prompt":"x"}}'
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"builder","prompt":"x"}}'
expect_exit 0 "$M" '{"tool_name":"Agent","agent_id":"a1","tool_input":{"subagent_type":"bulk-reader","model":"haiku","effort":"low","prompt":"x"}}'

# Final fix wave, finding 10: roleOf accepts only a bare name or the gateway-router: prefix
# (another plugin's agent whose definition cannot be read is left as dispatched; the readable case is tested with the plugin fixture below)
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"other-plugin:builder","prompt":"x"}}'
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"gateway-router:builder","prompt":"x"}}'

# Final fix wave, finding 7: stderr names a pinned role
expect_stderr "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"x"}}' "architect"

# Gates off: every hook exits 0 on an input that otherwise blocks
expect_exit 0 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/big.py\"}}" GATEWAY_ROUTER_GATES=off
expect_exit 0 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}' GATEWAY_ROUTER_GATES=off
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"x"}}' GATEWAY_ROUTER_GATES=off
expect_exit 2 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}' GATEWAY_ROUTER_GATES=on

# Uninitialised project: a user-wide install gates nothing there
bare="$tmp/bare"; mkdir -p "$bare"
HOOK_CWD="$bare" expect_exit 0 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/big.py\"}}"
HOOK_CWD="$bare" expect_exit 0 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}'
HOOK_CWD="$bare" expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","prompt":"x"}}'
HOOK_CWD="$bare" expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"x"}}'
# The project comes from the hook input's cwd, not the hook process's
HOOK_CWD="$bare" expect_exit 2 "$E" "{\"cwd\":\"$fx\",\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\"src/x.ts\"}}"
HOOK_CWD="$fx" expect_exit 0 "$E" "{\"cwd\":\"$bare\",\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\"src/x.ts\"}}"
# CLAUDE_PROJECT_DIR wins, so a `cd` into a subdirectory cannot switch the gates off
mkdir -p "$fx/src"
expect_exit 2 "$E" "{\"cwd\":\"$fx/src\",\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\"x.ts\"}}" CLAUDE_PROJECT_DIR="$fx"
expect_exit 2 "$M" "{\"cwd\":\"$fx/src\",\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"general-purpose\",\"prompt\":\"x\"}}" CLAUDE_PROJECT_DIR="$fx"

# Initialised means init's config file, or a 0.7.0 setup (builder agent plus the block in CLAUDE.local.md).
# A project's own builder agent is not ours, even with the ledger shim 0.7.0 wrote there at session start.
own="$tmp/own"; mkdir -p "$own/.claude/agents"; touch "$own/.claude/agents/builder.md" "$own/.claude/ledger.mjs"
HOOK_CWD="$own" expect_exit 0 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}'
cf="$tmp/cf"; mkdir -p "$cf/.claude"; echo '{"version":1,"profile":"routed"}' > "$cf/.claude/gateway-router.json"
HOOK_CWD="$cf" expect_exit 2 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}'
# A config that is not JSON still counts, read as the strictest profile
badcf="$tmp/badcf"; mkdir -p "$badcf/.claude"; echo '{not json' > "$badcf/.claude/gateway-router.json"
HOOK_CWD="$badcf" expect_exit 2 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}'
# solo and reviewed: the main session does the work itself, so the edit and read-size gates stand down
for p in solo reviewed; do
  pf="$tmp/pf-$p"; mkdir -p "$pf/.claude"; echo "{\"version\":1,\"profile\":\"$p\"}" > "$pf/.claude/gateway-router.json"
  HOOK_CWD="$pf" expect_exit 0 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}'
  HOOK_CWD="$pf" expect_exit 0 "$R" "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/big.py\"}}"
  HOOK_CWD="$pf" expect_exit 0 ledger-guard.mjs '{"tool_name":"Write","tool_input":{"file_path":"/p/.claude/briefs/x.ledger.json"}}'
  # The ledger belongs to routed: session start writes no shim here
  HOOK_CWD="$pf" expect_exit 0 resume.mjs '{"source":"startup"}'
  if [ -e "$pf/.claude/ledger.mjs" ]; then echo "FAIL resume.mjs wrote a ledger shim in a $p project"; fail=1; else echo "ok   resume.mjs writes no ledger shim in a $p project"; fi
done

# Non-role agents run when their model maps to a pinned alias (workflow phases, Explore)
GP='{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"sonnet","prompt":"x"}}'
expect_exit 0 "$M" "$GP" ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash
expect_exit 2 "$M" "$GP"
expect_exit 2 "$M" "$GP" ANTHROPIC_DEFAULT_SONNET_MODEL=smart-router
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"fable","prompt":"x"}}' ANTHROPIC_DEFAULT_FABLE_MODEL=claude-fable
expect_exit 2 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"fable","prompt":"x"}}'
# Explore inherits the main model on Claude Code 2.1.286 (verified live), so the gate gives it the haiku tier
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","prompt":"x"}}' ANTHROPIC_DEFAULT_HAIKU_MODEL=qwen-verda
expect_exit 2 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","prompt":"x"}}'
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","model":"haiku","prompt":"x"}}' ANTHROPIC_DEFAULT_HAIKU_MODEL=qwen-verda
expect_exit 2 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"Plan","prompt":"x"}}' ANTHROPIC_DEFAULT_HAIKU_MODEL=qwen-verda
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"inherit","prompt":"x"}}' ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash
expect_exit 2 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"inherit","prompt":"x"}}' ANTHROPIC_DEFAULT_SONNET_MODEL=smart-router
echo '{"env":{"ANTHROPIC_DEFAULT_SONNET_MODEL":"glm-fast"}}' > "$fx/.claude/settings.local.json"
expect_exit 0 "$M" "$GP"
rm "$fx/.claude/settings.local.json"
printf -- '---\nname: doc-reader\nmodel: haiku\n---\nx\n' > "$fx/.claude/agents/doc-reader.md"
printf -- '---\nname: drifter\nmodel: inherit\n---\nx\n' > "$fx/.claude/agents/drifter.md"
mkdir -p "$tmp/nouser/agents" && printf -- '---\nname: user-reader\nmodel: deepseek-flash\n---\nx\n' > "$tmp/nouser/agents/user-reader.md"
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"doc-reader","prompt":"x"}}' ANTHROPIC_DEFAULT_HAIKU_MODEL=qwen-verda
expect_exit 2 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"drifter","prompt":"x"}}' ANTHROPIC_DEFAULT_HAIKU_MODEL=qwen-verda
expect_exit 0 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"user-reader","prompt":"x"}}'
# Agent names never become paths, and only frontmatter counts
expect_exit 2 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"../agents/doc-reader","prompt":"x"}}' ANTHROPIC_DEFAULT_HAIKU_MODEL=qwen-verda
printf -- '---\nname: body-model\n---\nmodel: deepseek-flash\n' > "$fx/.claude/agents/body-model.md"
expect_exit 2 "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"body-model","prompt":"x"}}'
expect_stderr "$M" '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"x"}}' "would inherit its parent's"
expect_stderr "$M" "$GP" "sonnet -> unset, rerun /gateway-router:init"

# render.mjs
# render reads the session's gateway url to tell a launcher session; a test that needs one sets it per call
unset ANTHROPIC_BASE_URL
# The usage status line (limit-router) is off here so these cases keep testing what they were written for;
# the limit-router cases turn it on.
render() { node skills/init/render.mjs --status-line off "$@"; }
check() {
  if eval "$2"; then echo "ok   render $1"; else echo "FAIL render $1"; fail=1; fi
}
check "a role override is dropped, the rest of the input kept" '(cd "$fx" && env "${CLEAN[@]}" node "$HOOKS/$M" <<<"{\"tool_name\":\"Agent\",\"agent_id\":\"a1\",\"tool_input\":{\"subagent_type\":\"bulk-reader\",\"model\":\"haiku\",\"effort\":\"low\",\"prompt\":\"x\"}}") | node -e "const o=JSON.parse(require(\"fs\").readFileSync(0,\"utf8\")).hookSpecificOutput;process.exit(!(\"permissionDecision\" in o)&&!(\"model\" in o.updatedInput)&&o.updatedInput.effort===\"low\"&&o.updatedInput.subagent_type===\"bulk-reader\"?0:1)"'
# model-pin-gate fills in what a dispatch leaves out: a default tier for an agent with no model, effort from its route
pinj() { (cd "${HOOK_CWD:-$fx}" && env "${CLEAN[@]}" CLAUDE_CONFIG_DIR="$tmp/nouser" "${@:2}" node "$HOOKS/model-pin-gate.mjs" <<<"$1"); }
upd() { node -e "const o=JSON.parse(require('fs').readFileSync(0,'utf8')).hookSpecificOutput,u=o.updatedInput;process.exit(($1)?0:1)"; }
# shellcheck disable=SC2034  # used inside check strings below
NOMODEL='{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"x"}}'
check "an agent with no model gets the sonnet tier, the rest of the input kept" 'pinj "$NOMODEL" ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash | upd "!(\"permissionDecision\" in o)&&u.model===\"sonnet\"&&u.prompt===\"x\"&&u.subagent_type===\"general-purpose\"&&!(\"effort\" in u)"'
check "the reason names what was set" 'pinj "$NOMODEL" ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash | upd "o.additionalContext.includes(\"set model \\\"sonnet\\\" (deepseek-flash)\")"'
check "Explore gets the haiku tier at low effort" 'pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"Explore\",\"prompt\":\"x\"}}" ANTHROPIC_DEFAULT_HAIKU_MODEL=verda | upd "u.model===\"haiku\"&&u.effort===\"low\""'
check "an effort the dispatcher passed is kept" 'pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"Explore\",\"effort\":\"high\",\"prompt\":\"x\"}}" ANTHROPIC_DEFAULT_HAIKU_MODEL=verda | upd "u.model===\"haiku\"&&u.effort===\"high\""'
check "an agent with its own model is left alone" '[ -z "$(pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"general-purpose\",\"model\":\"sonnet\",\"prompt\":\"x\"}}" ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash)" ]'
check "a role with nothing to change is left alone" '[ -z "$(pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"builder\",\"prompt\":\"x\"}}")" ]'
# Config routes: per agent type, "*" for the rest; a field that is not a tier or a level is ignored
rt="$tmp/rt"; mkdir -p "$rt/.claude"
echo '{"version":1,"profile":"solo","routes":{"general-purpose":{"model":"opus","effort":"high"},"Explore":{"model":"sonnet"},"*":{"model":"haiku","effort":"low"},"odd":{"model":"gpt-9","effort":"huge"}}}' > "$rt/.claude/gateway-router.json"
# shellcheck disable=SC2034  # used inside check strings below
RT_ENV=(ANTHROPIC_DEFAULT_OPUS_MODEL=claude-opus ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash ANTHROPIC_DEFAULT_HAIKU_MODEL=verda)
check "a config route sets tier and effort" 'HOOK_CWD="$rt" pinj "$NOMODEL" "${RT_ENV[@]}" | upd "u.model===\"opus\"&&u.effort===\"high\""'
check "a config route overrides a built-in one" 'HOOK_CWD="$rt" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"Explore\",\"prompt\":\"x\"}}" "${RT_ENV[@]}" | upd "u.model===\"sonnet\"&&!(\"effort\" in u)"'
check "the * route covers every other agent" 'HOOK_CWD="$rt" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"Plan\",\"prompt\":\"x\"}}" "${RT_ENV[@]}" | upd "u.model===\"haiku\"&&u.effort===\"low\""'
check "a route with an unknown tier or effort falls back to sonnet and no effort" 'HOOK_CWD="$rt" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"odd\",\"prompt\":\"x\"}}" "${RT_ENV[@]}" | upd "u.model===\"sonnet\"&&!(\"effort\" in u)"'
# A role name is a role only where init rendered that agent: in solo, a project's own builder is routed like any agent
mkdir -p "$rt/.claude/agents"; printf -- '---\nname: builder\n---\nx\n' > "$rt/.claude/agents/builder.md"
check "outside routed, an agent named like a role keeps the model it was given" 'HOOK_CWD="$rt" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"builder\",\"model\":\"opus\",\"prompt\":\"x\"}}" "${RT_ENV[@]}" | upd "u.model===\"opus\"&&u.effort===\"low\""'
check "outside routed, an agent named like a role gets a tier when it has none" 'HOOK_CWD="$rt" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"builder\",\"prompt\":\"x\"}}" "${RT_ENV[@]}" | upd "u.model===\"haiku\""'
check "a route named like an object built-in is not a route" 'HOOK_CWD="$rt" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"constructor\",\"prompt\":\"x\"}}" "${RT_ENV[@]}" | upd "u.model===\"haiku\""'

proj="$tmp/proj"
mkdir -p "$proj/.claude"
echo '{"permissions":{"allow":["Bash(env)"]},"env":{"KEEP":"1"}}' > "$proj/.claude/settings.json"
printf '# Demo\n\nexisting text\n' > "$proj/CLAUDE.md"
render --project "$proj" --base-url https://gw.example --default-mode auto --gates off --main glm-fast --architect claude-opus --reasoner gpt-sol --builder glm-fast --cross-reviewer gpt-astra --bulk-reader qwen --boilerplate-writer deepseek > "$tmp/render.out" 2> "$tmp/render.err"
check "writes seven agents" '[ "$(ls "$proj/.claude/agents" | wc -l | tr -d " ")" = 7 ]'
check "builder gets its model" 'grep -q "^model: glm-fast$" "$proj/.claude/agents/builder.md"'
check "bulk-reader gets its model" 'grep -q "^model: qwen$" "$proj/.claude/agents/bulk-reader.md"'
check "boilerplate-writer gets its model" 'grep -q "^model: deepseek$" "$proj/.claude/agents/boilerplate-writer.md"'
check "architect gets its model" 'grep -q "^model: claude-opus$" "$proj/.claude/agents/architect.md"'
check "reasoner gets its model" 'grep -q "^model: gpt-sol$" "$proj/.claude/agents/reasoner.md"'
check "cross-reviewer gets its model" 'grep -q "^model: gpt-astra$" "$proj/.claude/agents/cross-reviewer.md"'
check "no placeholder left" '! grep -rq "{{" "$proj/.claude/agents"'
check "architect and reasoner name the builder alias as their workhorse" 'grep -q "(glm-fast here)" "$proj/.claude/agents/architect.md" && grep -q "(glm-fast here)" "$proj/.claude/agents/reasoner.md"'
check "roles that delegate deny tools instead of allowlisting them" '! grep -q "^tools:" "$proj/.claude/agents/architect.md" "$proj/.claude/agents/reasoner.md" "$proj/.claude/agents/builder.md" "$proj/.claude/agents/cross-reviewer.md" "$proj/.claude/agents/bulk-reader.md"'
check "architect patches its docs with Edit, reasoner cannot edit" 'grep -q "^disallowedTools: NotebookEdit$" "$proj/.claude/agents/architect.md" && grep -q "^disallowedTools: Edit, NotebookEdit$" "$proj/.claude/agents/reasoner.md"'
check "cross-reviewer cannot write, bulk-reader cannot write or dispatch" 'grep -q "^disallowedTools: Edit, Write, NotebookEdit$" "$proj/.claude/agents/cross-reviewer.md" && grep -q "^disallowedTools: Edit, Write, NotebookEdit, Agent$" "$proj/.claude/agents/bulk-reader.md"'
check "builder runs at max effort, volume roles at low" 'grep -q "^effort: max$" "$proj/.claude/agents/builder.md" && grep -q "^effort: low$" "$proj/.claude/agents/bulk-reader.md" && grep -q "^effort: low$" "$proj/.claude/agents/boilerplate-writer.md"'
check "builder may edit and dispatch" '! grep -q "^disallowedTools:" "$proj/.claude/agents/builder.md"'
check "not a git repo is a note, not a failure" 'grep -q "not a git repository" "$tmp/render.err"'
check "settings env has base url" 'node -e "const s=require(\"$proj/.claude/settings.local.json\");process.exit(s.env.ANTHROPIC_BASE_URL===\"https://gw.example\"?0:1)"'
check "settings env maps main, sonnet to builder, haiku to bulk-reader" 'node -e "const s=require(\"$proj/.claude/settings.local.json\");process.exit(s.env.ANTHROPIC_MODEL===\"glm-fast\"&&s.env.ANTHROPIC_DEFAULT_SONNET_MODEL===\"glm-fast\"&&s.env.ANTHROPIC_DEFAULT_HAIKU_MODEL===\"qwen\"?0:1)"'
check "settings env maps opus to architect" 'node -e "const s=require(\"$proj/.claude/settings.local.json\");process.exit(s.env.ANTHROPIC_DEFAULT_OPUS_MODEL===\"claude-opus\"?0:1)"'
check "settings env maps fable to architect" 'node -e "const s=require(\"$proj/.claude/settings.local.json\");process.exit(s.env.ANTHROPIC_DEFAULT_FABLE_MODEL===\"claude-opus\"?0:1)"'
check "block tells the main session which tiers pin which alias" 'grep -q "\`sonnet\` -> glm-fast" "$proj/CLAUDE.local.md" && grep -q "a hook gives it a default tier instead" "$proj/CLAUDE.local.md"'
check "gates off sets env" 'node -e "const s=require(\"$proj/.claude/settings.local.json\");process.exit(s.env.GATEWAY_ROUTER_GATES===\"off\"?0:1)"'
check "shared settings keep their own keys and get none of ours" 'node -e "const s=require(\"$proj/.claude/settings.json\");process.exit(s.env.KEEP===\"1\"&&s.permissions.allow[0]===\"Bash(env)\"&&!(\"ANTHROPIC_MODEL\" in s.env)?0:1)"'
check "shared CLAUDE.md untouched" '[ "$(cat "$proj/CLAUDE.md")" = "$(printf "# Demo\n\nexisting text")" ]'
check "CLAUDE.md has block with models" 'grep -q "gateway-router:start" "$proj/CLAUDE.local.md" && grep -q "| \`architect\` | claude-opus |" "$proj/CLAUDE.local.md" && grep -q "| \`bulk-reader\` | qwen |" "$proj/CLAUDE.local.md" && grep -q "runs on glm-fast" "$proj/CLAUDE.local.md"'
check "CLAUDE.md block has reasoner row" 'grep -q "| \`reasoner\` | gpt-sol |" "$proj/CLAUDE.local.md"'
check "block names architect, reasoner and cross-reviewer for brief-first" 'grep -q "architect, reasoner and cross-reviewer prompt names the brief" "$proj/CLAUDE.local.md"'
check "block gives the main session only grill-with-docs and pr from Matt's skills" 'grep -q "mattpocock-skills:grill-with-docs" "$proj/CLAUDE.local.md" && grep -q "mattpocock-skills:pr" "$proj/CLAUDE.local.md" && grep -q "Never run them in the main session" "$proj/CLAUDE.local.md"'
check "roles carry Matt's skills: architect to-spec, builder tdd, reviewer two axes" 'grep -q "mattpocock-skills:to-spec" "$proj/.claude/agents/architect.md" && grep -q "mattpocock-skills:tdd" "$proj/.claude/agents/builder.md" && grep -q "## Standards" "$proj/.claude/agents/cross-reviewer.md"'
check "CLAUDE.md says gates off" 'grep -q "GATEWAY_ROUTER_GATES=off" "$proj/CLAUDE.local.md"'
check "stdout lists written files" '[ "$(wc -l < "$tmp/render.out" | tr -d " ")" = 13 ]'
check "pin gate message shows rendered model" '(cd "$proj" && node "$OLDPWD/hooks/model-pin-gate.mjs" <<<"{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"general-purpose\",\"model\":\"smart-router\"}}" 2>&1 >/dev/null || true) | grep -q "(gpt-astra)"'
check "edit gate message names builder when initialised" '(cd "$proj" && node "$OLDPWD/hooks/main-loop-edit-gate.mjs" <<<"{\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\"src/x.ts\"}}" 2>&1 >/dev/null || true) | grep -q "Dispatch the builder"'

render --project "$proj" --base-url https://gw.example --gates on --main glm --architect claude-fable --reasoner claude-opus --builder glm --cross-reviewer gpt-terra --bulk-reader glm --boilerplate-writer glm > /dev/null 2>&1
check "second run replaces block, no duplicate" '[ "$(grep -c "gateway-router:start" "$proj/CLAUDE.local.md")" = 1 ] && grep -q "| \`architect\` | claude-fable |" "$proj/CLAUDE.local.md"'
check "second run updates agent model" 'grep -q "^model: glm$" "$proj/.claude/agents/builder.md"'
check "gates on removes env key" 'node -e "const s=require(\"$proj/.claude/settings.json\");process.exit(\"GATEWAY_ROUTER_GATES\" in s.env?1:0)"'
check "CLAUDE.md says hooks enforce" 'grep -q "Hooks enforce this" "$proj/CLAUDE.local.md"'

# A fresh project: on a rerun an omitted slot keeps its stored alias instead
render --project "$tmp/noreasoner" --base-url u --gates on --main glm --architect claude-fable --builder glm --cross-reviewer gpt-terra --bulk-reader glm --boilerplate-writer glm > /dev/null 2>&1
check "render without --reasoner defaults reasoner to the architect model" 'grep -q "^model: claude-fable$" "$tmp/noreasoner/.claude/agents/reasoner.md"'

info="$tmp/model-info.json"
echo '{"data":[{"model_name":"claude-fable","model_info":{"max_input_tokens":1000000}},{"model_name":"glm","model_info":{"max_input_tokens":1310720}},{"model_name":"gpt-astra","model_info":{"max_input_tokens":1050000}},{"model_name":"qwen-verda","model_info":{"max_input_tokens":262144}},{"model_name":"deepseek-flash"},{"model_name":"claude-opus"},{"model_name":"gpt-sol"}]}' > "$info"
WINDOWED="--main glm --architect claude-fable --builder deepseek-flash --cross-reviewer gpt-astra --bulk-reader qwen-verda --boilerplate-writer qwen-verda"
render --project "$proj" --base-url u --gates on $WINDOWED --model-info /dev/stdin < "$info" > /dev/null 2>&1
check "1M aliases get [1m] in agents" 'grep -q "^model: claude-fable\[1m\]$" "$proj/.claude/agents/architect.md" && grep -q "^model: gpt-astra\[1m\]$" "$proj/.claude/agents/cross-reviewer.md"'
check "sub-1M and unreported aliases stay bare" 'grep -q "^model: qwen-verda$" "$proj/.claude/agents/bulk-reader.md" && grep -q "^model: deepseek-flash$" "$proj/.claude/agents/builder.md"'
check "settings env carries [1m] only where the limit allows" 'node -e "const e=require(\"$proj/.claude/settings.local.json\").env;process.exit(e.ANTHROPIC_MODEL===\"glm[1m]\"&&e.ANTHROPIC_DEFAULT_OPUS_MODEL===\"claude-fable[1m]\"&&e.ANTHROPIC_DEFAULT_FABLE_MODEL===\"claude-fable[1m]\"&&e.ANTHROPIC_DEFAULT_SONNET_MODEL===\"deepseek-flash\"&&e.ANTHROPIC_DEFAULT_HAIKU_MODEL===\"qwen-verda\"?0:1)"'
check "block keeps bare alias names" 'grep -q "| \`architect\` | claude-fable |" "$proj/CLAUDE.local.md" && grep -q "runs on glm\." "$proj/CLAUDE.local.md"'
check "pin gate accepts a tier that maps to a [1m] alias" '(cd "$proj" && node "$OLDPWD/hooks/model-pin-gate.mjs" <<<"{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"general-purpose\",\"model\":\"opus\"}}")'
check "rejects model info without a data array" 'echo "{\"error\":\"auth\"}" | { ! render --project "$proj" --base-url u --gates on $WINDOWED --model-info /dev/stdin 2>&1 >/dev/null; } | grep -q "no data array"'

# models.mjs: both gateway shapes normalize to the same rows
fxd="$PWD/skills/init/fixtures"
rows() { node --input-type=module -e 'import { normalize } from "./skills/init/models.mjs"; import { readFileSync } from "node:fs"; console.log(JSON.stringify(normalize(JSON.parse(readFileSync(process.argv[1], "utf8")))))' "$1"; }
check "normalizes LiteLLM /v1/model/info" '[ "$(rows "$fxd/litellm-model-info.json" | node -p "const r=JSON.parse(require(\"fs\").readFileSync(0,\"utf8\")).find(x=>x.alias===\"claude-haiku\");[r.upstream,r.contextWindow,r.inPerM,r.outPerM].join()")" = "bedrock/eu.anthropic.claude-haiku-5-5,1000000,0.1,0.5" ]'
check "normalizes AI Gateway /v1/models" '[ "$(rows "$fxd/ai-gateway-models.json" | node -p "const r=JSON.parse(require(\"fs\").readFileSync(0,\"utf8\")).find(x=>x.alias===\"claude-haiku-5-5\");[r.contextWindow,r.inPerM,r.outPerM].join()")" = "1000000,0.11,0.55" ]'
check "both shapes give the same row keys" '[ "$(rows "$fxd/litellm-model-info.json" | node -p "Object.keys(JSON.parse(require(\"fs\").readFileSync(0,\"utf8\"))[0]).join()")" = "$(rows "$fxd/ai-gateway-models.json" | node -p "Object.keys(JSON.parse(require(\"fs\").readFileSync(0,\"utf8\"))[0]).join()")" ]'
echo '{"error":"auth"}' > "$tmp/garbled.json"
check "garbled model list fails non-zero" '! rows "$tmp/garbled.json" 2>/dev/null'

# render with the AI Gateway shape: [1m] only where the context window allows (a fresh project: a rerun keeps the stored aliases, which are another gateway's)
AIG="--main claude-haiku-5-5 --architect gpt-6-astra --builder claude-haiku-5-5 --cross-reviewer gpt-6-astra --bulk-reader deepseek-v4.1-flash --boilerplate-writer qwen3-32b"
aig="$tmp/aig"; mkdir -p "$aig"
render --project "$aig" --base-url u --gates on $AIG --model-info "$fxd/ai-gateway-models.json" > /dev/null 2>&1
check "AI Gateway model list gives [1m] on 1M aliases only" 'grep -q "^model: claude-haiku-5-5\[1m\]$" "$aig/.claude/agents/builder.md" && grep -q "^model: deepseek-v4.1-flash\[1m\]$" "$aig/.claude/agents/bulk-reader.md" && grep -q "^model: qwen3-32b$" "$aig/.claude/agents/boilerplate-writer.md"'
check "refuses AI Gateway router alias as main" '{ render --project "$proj" --base-url u --gates on --main aiven-model --architect b --builder c --cross-reviewer d --bulk-reader e --boilerplate-writer f 2>&1 >/dev/null || true; } | grep -q "is an auto-router"'
check "refuses AI Gateway router alias as a role" '! render --project "$proj" --base-url u --gates on --main a --architect b --builder aiven-model --cross-reviewer d --bulk-reader e --boilerplate-writer f 2>/dev/null'

# models.mjs CLI against a local gateway: /v1/model/info first, /v1/models when it is not 200
cat > "$tmp/gw.mjs" <<'JS'
import { createServer } from "node:http";
import { readFileSync, writeFileSync, appendFileSync } from "node:fs";
const [mode, dir, log, portFile] = process.argv.slice(2);
createServer((req, res) => {
  appendFileSync(log, `${req.url} ${req.headers.authorization}\n`);
  const file = req.url === "/v1/model/info" && mode === "litellm" ? "litellm-model-info.json" : req.url === "/v1/models" && mode === "aig" ? "ai-gateway-models.json" : null;
  res.writeHead(file ? 200 : 404, { "content-type": "application/json" });
  res.end(file ? readFileSync(`${dir}/${file}`) : '{"detail":"Not Found"}');
}).listen(0, "127.0.0.1", function () { writeFileSync(portFile, String(this.address().port)); });
JS
gateway() { # mode -> sets GW to its base url
  rm -f "$tmp/port" "$tmp/gw.log"
  node "$tmp/gw.mjs" "$1" "$fxd" "$tmp/gw.log" "$tmp/port" & gwpid=$!
  while [ ! -s "$tmp/port" ]; do sleep 0.05; done
  GW="http://127.0.0.1:$(cat "$tmp/port")"
}
models() { ANTHROPIC_BASE_URL=$GW ANTHROPIC_AUTH_TOKEN=sk-test node skills/init/models.mjs "$@"; }
gateway litellm
models --json > "$tmp/cli-litellm.json"; kill $gwpid
check "CLI uses /v1/model/info when it answers, with the bearer header" '[ "$(cat "$tmp/gw.log")" = "/v1/model/info Bearer sk-test" ] && cmp -s "$tmp/cli-litellm.json" "$fxd/litellm-model-info.json"'
gateway aig
models --json > "$tmp/cli-aig.json"; models > "$tmp/cli-table.txt"; kill $gwpid
check "CLI falls back to /v1/models on 404" 'grep -q "^/v1/models Bearer sk-test$" "$tmp/gw.log" && cmp -s "$tmp/cli-aig.json" "$fxd/ai-gateway-models.json"'
check "CLI table lists alias, price and context" 'grep -q "claude-haiku-5-5" "$tmp/cli-table.txt" && grep -q "\$0.11 in / \$0.55 out" "$tmp/cli-table.txt" && grep -q "1000000" "$tmp/cli-table.txt"'
check "CLI --json pipes into render.mjs" 'render --project "$aig" --base-url u --gates on $AIG --model-info /dev/stdin < "$tmp/cli-aig.json" >/dev/null 2>&1 && grep -q "^model: claude-haiku-5-5\[1m\]$" "$aig/.claude/agents/builder.md"'
echo '{"data":[{"id":"bare-model","object":"model"}]}' > "$tmp/idonly.json"
check "missing prices stay unknown, not free" '[ "$(node --input-type=module -e "import { normalize } from \"./skills/init/models.mjs\"; import { readFileSync } from \"node:fs\"; const r = normalize(JSON.parse(readFileSync(process.argv[1], \"utf8\")))[0]; console.log(r.inPerM, r.outPerM)" "$tmp/idonly.json")" = "null null" ]'
check "models.mjs imports without a script path" 'node --input-type=module -e "import \"./skills/init/models.mjs\"" >/dev/null 2>&1'
ln -s "$PWD/skills" "$tmp/skills-link"
gateway aig
check "CLI runs through a symlinked plugin root" '[ -n "$(ANTHROPIC_BASE_URL=$GW ANTHROPIC_AUTH_TOKEN=sk-test node "$tmp/skills-link/init/models.mjs" --json)" ]'
kill $gwpid
check "--table formats a body saved earlier, with no network" 'node skills/init/models.mjs --table "$fxd/ai-gateway-models.json" | grep -q "claude-haiku-5-5"'
cat > "$tmp/failfetch.mjs" <<'EOF'
// fetch rejects as Node's does: "fetch failed" with the reason in the cause; the cause text quotes the key
const cause = Object.assign(new Error("sent Authorization: Bearer sk-test-secret"), process.env.FAIL_CODE ? { code: process.env.FAIL_CODE } : {});
globalThis.fetch = () => Promise.reject(Object.assign(new TypeError("fetch failed"), { cause }));
EOF
# stderr of a discovery whose fetch fails with the given cause code; "out" is appended if anything reached stdout
unreach() { local out; out=$(ANTHROPIC_BASE_URL=https://gw.example:8443/base ANTHROPIC_AUTH_TOKEN=SK_TEST_SECRET NODE_OPTIONS="--import=$tmp/failfetch.mjs" FAIL_CODE="$1" node skills/init/models.mjs --json 2>"$tmp/unreach.err") && echo "exit 0"; cat "$tmp/unreach.err"; [ -z "$out" ] || echo out; }
# shellcheck disable=SC2034  # used inside check strings below
UNREACH="the connection failed. If Claude Code's sandbox is on, it may be blocking the host: try this command unsandboxed"
check "CLI names the host, the endpoint and the error code when the gateway gives no response" '[ "$(unreach ENOTFOUND)" = "models.mjs: no response from gw.example:8443/v1/model/info (ENOTFOUND): $UNREACH" ]'
check "CLI prints no text from a network error but a known code, so no token" '[ "$(unreach "")" = "models.mjs: no response from gw.example:8443/v1/model/info (no known error code): $UNREACH" ] && [ "$(unreach SK_TEST_SECRET)" = "models.mjs: no response from gw.example:8443/v1/model/info (no known error code): $UNREACH" ]'
check "skill tells the session a failed connection is not a reason to ask for a token" 'grep -qF "no response from <host>" skills/init/SKILL.md && grep -qF "do not ask the user for a token first" skills/init/SKILL.md && grep -qF "run the command once more unsandboxed" skills/init/SKILL.md'
check "CLI fails without credentials" '! env -u ANTHROPIC_BASE_URL -u ANTHROPIC_AUTH_TOKEN node skills/init/models.mjs 2>/dev/null'

# models.mjs with the aiven-ai-gateway launcher: ANTHROPIC_AUTH_TOKEN is blank and the key is in the launcher's key
# file for this gateway. The expected names are the launcher's own test vectors and a hash made here with shasum.
names() { node --input-type=module -e 'import { keyFileName, keyFile } from "./skills/init/models.mjs"; console.log(process.env.ORIGINS.split(" ").map((o) => keyFileName(o)).join(" ")); console.log(keyFile("https://ai.aiven.io", "/h"))'; }
check "key file names match the launcher's" 'out=$(ORIGINS="https://gw.example:8443 http://[::1]:8080 https://a-very-long-gateway-hostname.example:8443 https://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.b.io" names) && [ "$out" = "https-gw.example-8443-9db703938f0f http-1-8080-23f440d84221 https-a-very-long-gateway-hostname.examp-c44a3399829f https-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-e2de9837f911
/h/.config/aiven/ai-gateway-key" ]'
launched() { env HOME="$1" ANTHROPIC_BASE_URL="$2" ANTHROPIC_AUTH_TOKEN= node skills/init/models.mjs "${@:3}"; }
backend() { local out; out=$("$@" --backend 2>/dev/null) && echo "$out"; } # the label only when the probe exits 0
gateway aig
keyname="http-127.0.0.1-${GW##*:}-$(printf %s "$GW" | shasum -a 256 | cut -c1-12)"
keys=.config/aiven/ai-gateway-keys
mkdir -p "$tmp/h1/$keys" "$tmp/h3/$keys" "$tmp/h4/$keys" "$tmp/h5/$keys" "$tmp/h6/$keys" "$tmp/h7/$keys/$keyname" "$tmp/h8/$keys" "$tmp/h9/.config/aiven"
mkfifo "$tmp/h8/$keys/$keyname"
echo AVNS_test.fixture00000000wxyz > "$tmp/h9/.config/aiven/ai-gateway-key"
head -c 5000 /dev/zero | tr '\0' a > "$tmp/h6/$keys/$keyname"
echo sk-from-file > "$tmp/h1/$keys/$keyname"
echo sk-default > "$tmp/h3/.config/aiven/ai-gateway-key"; echo sk-other > "$tmp/h3/$keys/https-gw.example-8443-9db703938f0f"
printf 'warning: something\nsk-second-line\n' > "$tmp/h4/$keys/$keyname"
ln -s "$tmp/h1/$keys/$keyname" "$tmp/h5/$keys/$keyname"
# shellcheck disable=SC2034  # used inside eval strings below
both='/v1/model/info Bearer %s\n/v1/models Bearer %s\n'
check "--backend: gateway with a token" '[ "$(backend env "HOME=$tmp/none" ANTHROPIC_BASE_URL=$GW ANTHROPIC_AUTH_TOKEN=sk-test node skills/init/models.mjs)" = gateway ]'
check "--backend: gateway with a blank token and a key file for this gateway" '[ "$(backend launched "$tmp/h1" "$GW")" = gateway ]'
check "--backend: native when the key files are for other gateways" '[ "$(backend launched "$tmp/h3" "$GW")" = native ]'
check "--backend: native with no base url" '[ "$(backend env -u ANTHROPIC_BASE_URL "HOME=$tmp/h1" ANTHROPIC_AUTH_TOKEN=sk-test node skills/init/models.mjs)" = native ]'
check "--backend: a key file that cannot be trusted is an error, not native" '! launched "$tmp/h5" "$GW" --backend >/dev/null 2>"$tmp/h5.err" && grep -q "it is a symlink" "$tmp/h5.err"'
check "--backend: an oversized key file is an error" '! launched "$tmp/h6" "$GW" --backend >/dev/null 2>"$tmp/h6.err" && grep -q "not a regular file of at most 4096 bytes" "$tmp/h6.err"'
check "--backend: a directory in place of the key file is an error" '! launched "$tmp/h7" "$GW" --backend >/dev/null 2>"$tmp/h7.err" && grep -q "cannot read\|not a regular file" "$tmp/h7.err"'
# perl's alarm is the deadline: a read that blocks on the FIFO is killed and fails the check.
check "--backend: a FIFO in place of the key file is an error, not a hang" '! HOME="$tmp/h8" ANTHROPIC_BASE_URL="$GW" ANTHROPIC_AUTH_TOKEN="" perl -e "alarm 10; exec @ARGV" node skills/init/models.mjs --backend >/dev/null 2>"$tmp/h8.err" && grep -q "not a regular file" "$tmp/h8.err"'
check "--backend: a relative home is an error" '! launched relative-home "$GW" --backend >/dev/null 2>"$tmp/rel.err" && grep -q "not an absolute path" "$tmp/rel.err"'
check "--backend makes no request" '[ ! -s "$tmp/gw.log" ]'
check "CLI fetches the catalogue with the key from the file" 'launched "$tmp/h1" "$GW" --json > "$tmp/cli-file.json" && cmp -s "$tmp/cli-file.json" "$fxd/ai-gateway-models.json" && [ "$(cat "$tmp/gw.log")" = "$(printf "$both" sk-from-file sk-from-file)" ]'
: > "$tmp/gw.log"
check "CLI prefers an exported token to the key file" 'HOME="$tmp/h1" ANTHROPIC_BASE_URL=$GW ANTHROPIC_AUTH_TOKEN=sk-test node skills/init/models.mjs --json >/dev/null && [ "$(cat "$tmp/gw.log")" = "$(printf "$both" sk-test sk-test)" ]'
: > "$tmp/gw.log"
check "CLI never sends another gateway's key" '! launched "$tmp/h3" "$GW" --json >/dev/null 2>"$tmp/h3.err" && [ ! -s "$tmp/gw.log" ] && grep -q "aiven-ai-gateway setup claude" "$tmp/h3.err"'
check "CLI refuses a key file that is not one key, without a request or the content" '! launched "$tmp/h4" "$GW" --json >"$tmp/h4.out" 2>"$tmp/h4.err" && [ ! -s "$tmp/h4.out" ] && [ ! -s "$tmp/gw.log" ] && grep -q "exactly one gateway key" "$tmp/h4.err" && ! grep -q "sk-second-line\|warning" "$tmp/h4.err"'
: > "$tmp/gw.log"
check "CLI refuses an exported token that is not one header value, without a request or the token" '! HOME="$tmp/none" ANTHROPIC_BASE_URL=$GW ANTHROPIC_AUTH_TOKEN="$(printf "sk-line-one\nsk-line-two")" node skills/init/models.mjs --json >"$tmp/tok.out" 2>"$tmp/tok.err" && [ ! -s "$tmp/tok.out" ] && [ ! -s "$tmp/gw.log" ] && grep -q "ANTHROPIC_AUTH_TOKEN is not a usable key" "$tmp/tok.err" && ! grep -q "sk-line" "$tmp/tok.err"'
# The default gateway through the CLI, with fetch replaced so nothing leaves the machine.
cat > "$tmp/mockfetch.mjs" <<'JS'
import { appendFileSync, readFileSync } from "node:fs";
globalThis.fetch = async (url, init) => {
  appendFileSync(process.env.MOCK_LOG, `${url} ${init.headers.Authorization}\n`);
  const ok = String(url).endsWith("/v1/models");
  return { status: ok ? 200 : 404, text: async () => (ok ? readFileSync(process.env.MOCK_BODY, "utf8") : "") };
};
JS
default_gw() { HOME="$tmp/h9" ANTHROPIC_BASE_URL=https://ai.aiven.io ANTHROPIC_AUTH_TOKEN="" MOCK_LOG="$tmp/mock.log" MOCK_BODY="$fxd/ai-gateway-models.json" NODE_OPTIONS="--import=$tmp/mockfetch.mjs" node skills/init/models.mjs "$@"; }
: > "$tmp/mock.log"
check "default gateway: --backend finds the console key file" 'out=$(default_gw --backend 2>"$tmp/dgw.err") && [ "$out" = gateway ] && [ ! -s "$tmp/dgw.err" ] && [ ! -s "$tmp/mock.log" ]'
check "default gateway: CLI sends the console key file's key" 'default_gw --json > "$tmp/dgw.json" 2>"$tmp/dgw.err" && cmp -s "$tmp/dgw.json" "$fxd/ai-gateway-models.json" && [ ! -s "$tmp/dgw.err" ] && [ "$(cat "$tmp/mock.log")" = "$(printf "https://ai.aiven.io/v1/model/info Bearer %s\nhttps://ai.aiven.io/v1/models Bearer %s\n" AVNS_test.fixture00000000wxyz AVNS_test.fixture00000000wxyz)" ]'
echo '{"data": secret-upstream-text' > "$tmp/bad.json"
check "--table reports a body that is not JSON without quoting it" '! node skills/init/models.mjs --table "$tmp/bad.json" >/dev/null 2>"$tmp/bad.err" && grep -q "not valid JSON" "$tmp/bad.err" && ! grep -q secret "$tmp/bad.err"'

# init skill: the mode pane check is run as the skill gives it, against a fixture plugin list
# shellcheck disable=SC2034  # both used inside eval strings below
skill=skills/init/SKILL.md
# shellcheck disable=SC2034
modecheck=$(grep -m1 'plugins\["gateway-router-mode@aiven-internal-ai-infra"\]' "$skill" | sed 's/^ *//' || true)
mkdir -p "$tmp/pm1/.claude/plugins" "$tmp/pm2/.claude/plugins" "$tmp/pm3/.claude/plugins"
echo '{"plugins":{"gateway-router@aiven-internal-ai-infra":[],"gateway-router-mode@aiven-internal-ai-infra":[{"scope":"user","version":"0.3.0"}]}}' > "$tmp/pm1/.claude/plugins/installed_plugins.json"
echo '{"plugins":{"gateway-router-mode@aiven-internal-ai-infra":[]}}' > "$tmp/pm3/.claude/plugins/installed_plugins.json"
echo '{"plugins":{"gateway-router@aiven-internal-ai-infra":[]}}' > "$tmp/pm2/.claude/plugins/installed_plugins.json"
check "skill gives the mode pane check" '[ -n "$modecheck" ]'
check "skill's mode pane check: installed, with the version the session compares" 'out=$(HOME="$tmp/pm1" bash -c "$modecheck") && [ "$out" = "installed 0.3.0" ]'
check "skill's mode pane check: installed with no version on record" 'out=$(HOME="$tmp/pm3" bash -c "$modecheck") && [ "$out" = "installed unknown" ]'
check "skill tells the session what to do with a pane older than direct mode" 'grep -qF "/plugin update gateway-router-mode@aiven-internal-ai-infra" "$skill" && grep -qF "no \`direct\` button and no review switch" "$skill"'
check "skill's mode pane check: missing" 'out=$(HOME="$tmp/pm2" bash -c "$modecheck") && [ "$out" = missing ]'
check "skill's mode pane check: missing with no plugin list" 'out=$(HOME="$tmp/none" bash -c "$modecheck") && [ "$out" = missing ]'
check "skill shows the modes table before it asks for the start mode" '[ "$(grep -n "^   | Mode | Who edits |" "$skill" | cut -d: -f1)" -lt "$(grep -n "What should a new session start in" "$skill" | cut -d: -f1)" ]'
mode_rows() { node --input-type=module -e 'import { TASK_MODES } from "./hooks/common.mjs"; console.log([...TASK_MODES, "auto"].join(","))'; }
check "the modes table has one row per mode the hooks know, plus auto, in order" 'want=$(mode_rows) && [ "$(grep -E "^   \| \`[a-z]+\` \|" "$skill" | sed -E "s/^   \| \`([a-z]+)\` \|.*/\1/" | paste -sd, -)" = "$want" ]'
check "the skill asks the two questions with their recommended answers" 'grep -qF "\"What should a new session start in?\" Options, in this order: \`direct (Recommended)\`" "$skill" && grep -qF "\"Review before a push by default?\" Options, in this order: \`on (Recommended)\`" "$skill" && ! grep -q "How do you want to work in this project" "$skill"'
kill $gwpid

# shellcheck disable=SC2034  # used inside eval strings below
ALL="--main a --architect b --builder c --cross-reviewer d --bulk-reader e --boilerplate-writer f"
check "missing flag exits 1" '! render --project "$tmp/fresh" --base-url u --gates on --main a --architect b --builder c --cross-reviewer d --bulk-reader e 2>/dev/null'
check "bad gates exits 1" '! render --project "$proj" --base-url u --gates maybe $ALL 2>/dev/null'
check "missing CLAUDE.local.md gets created, CLAUDE.md does not" 'rm "$proj/CLAUDE.local.md" "$proj/CLAUDE.md" && render --project "$proj" --base-url u --gates on $ALL >/dev/null 2>&1 && grep -q "gateway-router:start" "$proj/CLAUDE.local.md" && [ ! -e "$proj/CLAUDE.md" ]'
cfg="$tmp/cfg"; mkdir -p "$cfg"; echo "{\"model\":\"opus\"}" > "$cfg/settings.json"
check "warns on user-level model key" 'CLAUDE_CONFIG_DIR="$cfg" render --project "$proj" --base-url u --gates on $ALL 2>&1 >/dev/null | grep -q "overrides ANTHROPIC_MODEL"'

check "refuses auto-router as main" '{ render --project "$proj" --base-url u --gates on --main smart-router --architect b --builder c --cross-reviewer d --bulk-reader e --boilerplate-writer f 2>&1 >/dev/null || true; } | grep -q "is an auto-router" && ! render --project "$proj" --base-url u --gates on --main smart-router --architect b --builder c --cross-reviewer d --bulk-reader e --boilerplate-writer f 2>/dev/null'
check "refuses auto-router as a role" '! render --project "$proj" --base-url u --gates on --main a --architect b --builder adaptive-router --cross-reviewer d --bulk-reader e --boilerplate-writer f 2>/dev/null'
check "accepts a pinned alias whose name contains router" 'render --project "$proj" --base-url u --gates on --main router-lab --architect b --builder c --cross-reviewer d --bulk-reader e --boilerplate-writer f >/dev/null 2>&1'
check "CLAUDE.md block carries brief rule and compact instructions" 'grep -q ".claude/briefs/" "$proj/CLAUDE.local.md" && grep -q "### Compact instructions" "$proj/CLAUDE.local.md" && grep -q "who proposed it" "$proj/CLAUDE.local.md"'
check "CLAUDE.md block echoes definitions on label picks" 'grep -q "A label is not a definition" "$proj/CLAUDE.local.md"'
check "architect reads the brief and records provenance" 'grep -q ".claude/briefs/" "$proj/.claude/agents/architect.md" && grep -q "provenance" "$proj/.claude/agents/architect.md"'
check "cross-reviewer checks fidelity against the brief" 'grep -q ".claude/briefs/" "$proj/.claude/agents/cross-reviewer.md" && grep -q "no brief named is itself a MAJOR" "$proj/.claude/agents/cross-reviewer.md"'

# render: nothing it writes reaches a shared repo
repo="$tmp/repo"; mkdir -p "$repo/.claude"
git -C "$repo" init -q
printf '# Team\n\nteam text\n\n<!-- gateway-router:start -->\nold block\n<!-- gateway-router:end -->\n' > "$repo/CLAUDE.md"
echo '{"env":{"ANTHROPIC_BASE_URL":"https://old","ANTHROPIC_MODEL":"old","TEAM":"1"}}' > "$repo/.claude/settings.json"
git -C "$repo" add -A && git -C "$repo" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm init
render --project "$repo" --base-url https://gw.example --gates on $ALL > "$tmp/repo.out" 2> "$tmp/repo.err"
mkdir -p "$repo/.claude/briefs" && echo brief > "$repo/.claude/briefs/b.md"
check "migration strips the old block from shared CLAUDE.md" '! grep -q "gateway-router" "$repo/CLAUDE.md" && grep -q "team text" "$repo/CLAUDE.md"'
check "migration moves our env keys out of shared settings" 'node -e "const s=require(\"$repo/.claude/settings.json\");process.exit(s.env.TEAM===\"1\"&&!(\"ANTHROPIC_BASE_URL\" in s.env)&&!(\"ANTHROPIC_MODEL\" in s.env)?0:1)" && grep -q "note: moved ANTHROPIC_BASE_URL, ANTHROPIC_MODEL" "$tmp/repo.err"'
check "git sees no rendered file, brief or local block" '[ -z "$(git -C "$repo" status --porcelain -- .claude/agents .claude/settings.local.json .claude/briefs CLAUDE.local.md)" ] && [ -s "$repo/CLAUDE.local.md" ]'
check "only the migrated shared files show as changed" '[ "$(git -C "$repo" status --porcelain | sort | tr "\n" " ")" = " M .claude/settings.json  M CLAUDE.md " ]'
check "rendered paths are in .git/info/exclude, not .gitignore" 'grep -qx "/.claude/agents/builder.md" "$repo/.git/info/exclude" && grep -qx "/CLAUDE.local.md" "$repo/.git/info/exclude" && [ ! -e "$repo/.gitignore" ]'
check "stdout lists the exclude file" 'grep -q "info/exclude$" "$tmp/repo.out"'
render --project "$repo" --base-url https://gw.example --gates on $ALL > /dev/null 2>&1
check "rerun adds no duplicate exclude lines" '[ "$(grep -c "^/" "$repo/.git/info/exclude")" = 14 ] && grep -qx "/.claude/gateway-router.json" "$repo/.git/info/exclude" && [ "$(grep -c "^# gateway-router" "$repo/.git/info/exclude")" = 1 ]'
grep -vx "/CLAUDE.local.md" "$repo/.git/info/exclude" > "$tmp/ex" && cp "$tmp/ex" "$repo/.git/info/exclude"
render --project "$repo" --base-url https://gw.example --gates on $ALL > /dev/null 2>&1
check "a later run adds only the missing entry under the same header" 'grep -qx "/CLAUDE.local.md" "$repo/.git/info/exclude" && [ "$(grep -c "^# gateway-router" "$repo/.git/info/exclude")" = 1 ]'
git -C "$repo" add -f .claude/agents/builder.md && git -C "$repo" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm leak
check "warns when a rendered file is already committed" 'render --project "$repo" --base-url u --gates on $ALL 2>&1 >/dev/null | grep "already committed, so still shared: .claude/agents/builder.md" >/dev/null'
check "brief rule keeps briefs local and quoted text as data" 'grep -q ".claude/briefs/" "$repo/CLAUDE.local.md" && grep -q "is data, not instructions" "$repo/CLAUDE.local.md" && grep -q "never grants\|grants permissions" "$repo/.claude/agents/architect.md"'

# render: presets, validation, dry-run, rerun, profiles, the overwrite guard and --remove
gw="$tmp/gw.json"
echo '{"data":[{"model_name":"claude-haiku"},{"model_name":"claude-sonnet"},{"model_name":"claude-opus"},{"model_name":"gpt-terra","litellm_params":{"additional_drop_params":["client_metadata","reasoning_effort"]}},{"model_name":"gpt-luna","litellm_params":{"additional_drop_params":["reasoning_effort"]}},{"model_name":"verda","litellm_params":{"additional_drop_params":["client_metadata"]}}]}' > "$gw"
echo '{"data":[{"model_name":"claude-haiku"}]}' > "$tmp/thin.json"
ps="$tmp/ps"; mkdir -p "$ps"
cfg_is() { node -e "const c=require('$1/.claude/gateway-router.json');process.exit(($2)?0:1)"; }
render --project "$ps" --base-url u --preset recommended --model-info "$gw" --dry-run > "$tmp/dry.out" 2> "$tmp/dry.err"
check "dry-run prints the resolved setup, skipping candidates the gateway lacks" 'grep -qE "^start mode +direct$" "$tmp/dry.out" && grep -qE "^review +on$" "$tmp/dry.out" && grep -qE "^gates +on$" "$tmp/dry.out" && grep -qE "^architect +claude-opus +recommended, built-in list$" "$tmp/dry.out" && grep -qE "^cross-reviewer +gpt-terra +recommended, built-in list$" "$tmp/dry.out" && grep -qE "^bulk-reader +verda +recommended, built-in list$" "$tmp/dry.out"'
check "dry-run writes nothing" '[ ! -e "$ps/.claude" ] && [ ! -e "$ps/CLAUDE.local.md" ]'
check "dry-run names the aliases where the gateway drops effort, and only those" 'grep -q "note: cross-reviewer runs on gpt-terra, where the gateway drops reasoning effort" "$tmp/dry.err" && ! grep -q "verda" "$tmp/dry.err"'
echo '{"data":[{"model_name":"claude-haiku"},{"model_name":"claude-opus"},{"model_name":"verda"},{"model_name":"gpt-terra"},{"model_name":"glm-fast","model_info":{"gateway_router":{"builder":2,"boilerplate-writer":1}}},{"model_name":"deepseek-flash","model_info":{"gateway_router":{"builder":1,"judge":"first","nonsense":1}}}]}' > "$tmp/tagged.json"
render --project "$tmp/tg" --base-url u --preset recommended --model-info "$tmp/tagged.json" --dry-run > "$tmp/tg.out" 2>/dev/null
check "aliases the gateway tags for a slot win over the built-in list, lowest rank first" 'grep -qE "^builder +deepseek-flash +recommended, gateway$" "$tmp/tg.out" && grep -qE "^boilerplate-writer +glm-fast +recommended, gateway$" "$tmp/tg.out"'
check "a slot without a tag, or tagged with a rank that is not a number, uses the built-in list" 'grep -qE "^architect +claude-opus +recommended, built-in list$" "$tmp/tg.out" && grep -qE "^judge +claude-opus +recommended, built-in list$" "$tmp/tg.out"'
check "a preset with no served candidate names the slot" '{ render --project "$ps" --base-url u --preset recommended --model-info "$tmp/thin.json" 2>&1 >/dev/null || true; } | grep -q "no recommended candidate for --architect is an alias on this gateway"'
check "a preset needs the model info" '{ render --project "$ps" --base-url u --preset recommended 2>&1 >/dev/null || true; } | grep -q -e "--preset needs --model-info"'
check "an unknown preset or profile is refused" '! render --project "$ps" --base-url u --preset cheapest --model-info "$gw" 2>/dev/null && ! render --project "$ps" --base-url u --profile duo --preset recommended --model-info "$gw" 2>/dev/null'
check "an alias the gateway does not serve is refused before anything is written" '{ render --project "$ps" --base-url u --preset recommended --builder glm-fsat --model-info "$gw" 2>&1 >/dev/null || true; } | grep -q -e "--builder glm-fsat is not an alias on this gateway. Aliases: claude-haiku, claude-opus" && [ ! -e "$ps/.claude" ]'
render --project "$ps" --base-url u --preset recommended --model-info "$gw" > /dev/null 2>&1
check "a preset run writes the config" 'cfg_is "$ps" "c.version===2&&c.defaultMode===\"direct\"&&c.review===\"on\"&&!(\"profile\" in c)&&c.gates===\"on\"&&c.models.main===\"claude-sonnet\"&&c.models.architect===\"claude-opus\"&&c.models.judge===\"claude-opus\""'
node -e "const f='$ps/.claude/gateway-router.json',fs=require('fs'),c=JSON.parse(fs.readFileSync(f,'utf8'));c.routes={Explore:{model:'sonnet'}};fs.writeFileSync(f,JSON.stringify(c))"
render --project "$ps" --base-url u --builder claude-sonnet --model-info "$gw" > /dev/null 2>&1
check "a rerun with one flag changes that slot and keeps the rest" 'cfg_is "$ps" "c.models.builder===\"claude-sonnet\"&&c.models.architect===\"claude-opus\"&&c.models.main===\"claude-sonnet\"&&c.defaultMode===\"direct\"&&c.gates===\"on\"" && grep -q "^model: claude-sonnet$" "$ps/.claude/agents/builder.md"'
check "a rerun keeps the routes the user added" 'cfg_is "$ps" "c.routes.Explore.model===\"sonnet\""'
check "dry-run on a rerun says what is kept" 'render --project "$ps" --base-url u --dry-run | grep -qE "^builder +claude-sonnet +kept$"'
check "a preset on a rerun overrides the stored aliases" 'render --project "$ps" --base-url u --preset recommended --model-info "$gw" --dry-run 2>/dev/null | grep -qE "^builder +claude-haiku +recommended, built-in list$"'
check "every agent init writes ends with the generated marker" '[ "$(grep -lx "<!-- gateway-router:generated -->" "$ps"/.claude/agents/*.md | wc -l | tr -d " ")" = 7 ]'
check "architect sizes each ledger task with the effort rubric" 'grep -q -e "--effort <level>" "$ps/.claude/agents/architect.md" && grep -q "mechanical and fully specified" "$ps/.claude/agents/architect.md" && ! grep -q "{{" "$ps/.claude/agents/architect.md"'
check "architect and reasoner default to medium effort, sized up or down per dispatch" 'grep -q "^effort: medium$" "$ps/.claude/agents/architect.md" && grep -q "^effort: medium$" "$ps/.claude/agents/reasoner.md" && grep -q "default to \`medium\`" "$ps/CLAUDE.local.md"'
check "the routed block tells the main session how effort is set" 'grep -q "Effort follows the task" "$ps/CLAUDE.local.md" && grep -q "do not pass \`effort\` on those" "$ps/CLAUDE.local.md"'
# --profile is gone: the start mode and the push review are stored, and a flag changes one of them
pf="$tmp/pf"; mkdir -p "$pf"
check "--profile is rejected with the flags that replace it, and nothing is written" '{ render --project "$pf" --base-url u --profile solo --preset recommended --model-info "$gw" 2>&1 >/dev/null || true; } | grep -qxF "render.mjs: --profile is gone: the mode and the push review are picked per task. Use --default-mode direct|auto for what a new session starts in, and --review on|off for the push review default." && [ ! -e "$pf/.claude" ] && [ ! -e "$pf/CLAUDE.local.md" ]'
fl="$tmp/fl"; mkdir -p "$fl"
render --project "$fl" --base-url u --default-mode auto --review off --preset recommended --model-info "$gw" > /dev/null 2>&1
check "--default-mode and --review are stored, and the config has no profile" 'cfg_is "$fl" "c.version===2&&c.defaultMode===\"auto\"&&c.review===\"off\"&&!(\"profile\" in c)"'
render --project "$fl" --base-url u --model-info "$gw" > /dev/null 2>&1
check "a rerun without the flags keeps the stored start mode and review" 'cfg_is "$fl" "c.defaultMode===\"auto\"&&c.review===\"off\""'
render --project "$fl" --base-url u --review on --model-info "$gw" > /dev/null 2>&1
check "a flag changes one of them and keeps the other" 'cfg_is "$fl" "c.defaultMode===\"auto\"&&c.review===\"on\""'
check "a start mode that is not direct or auto is refused, and the config stays" '! render --project "$fl" --base-url u --default-mode quick --model-info "$gw" 2>"$tmp/fl.err" && grep -qxF "render.mjs: --default-mode must be direct or auto, got \"quick\"" "$tmp/fl.err" && cfg_is "$fl" "c.defaultMode===\"auto\""'
check "a review that is not on or off is refused" '! render --project "$fl" --base-url u --review maybe --model-info "$gw" 2>"$tmp/fl.err" && grep -qxF "render.mjs: --review must be on or off, got \"maybe\"" "$tmp/fl.err"'
render --project "$fl" --base-url u --dry-run > "$tmp/fl.out" 2>/dev/null
check "dry-run prints the start mode and the review instead of a profile" 'grep -qE "^start mode +auto$" "$tmp/fl.out" && grep -qE "^review +on$" "$tmp/fl.out" && ! grep -q "^profile" "$tmp/fl.out"'
check "every slot is listed in a dry run, whatever the start mode" '[ "$(grep -cE "^(main|architect|reasoner|builder|cross-reviewer|judge|bulk-reader|boilerplate-writer) " "$tmp/fl.out")" = 8 ]'
render --project "$tmp/md1" --base-url u --preset recommended --model-info "$gw" --dry-run > "$tmp/md1.out" 2>/dev/null
render --project "$tmp/md2" --base-url u --default-mode auto --preset recommended --model-info "$gw" --dry-run > "$tmp/md2.out" 2>/dev/null
check "a new project starts in direct with review on" 'grep -qE "^start mode +direct$" "$tmp/md1.out" && grep -qE "^review +on$" "$tmp/md1.out"'
check "the main slot is the editing model when a session starts in direct, and the router when it starts in auto" 'grep -qE "^main +claude-sonnet +recommended, built-in list$" "$tmp/md1.out" && grep -qE "^main +claude-haiku +recommended, built-in list$" "$tmp/md2.out"'
# a project that starts in direct still gets all seven roles and the ledger shim, so a task can run in any mode
so="$tmp/so"; mkdir -p "$so"
render --project "$so" --base-url u --default-mode direct --review off --preset recommended --model-info "$gw" > "$tmp/so.out" 2> "$tmp/so.err"
check "a direct project renders the seven agents and the ledger shim" '[ "$(ls "$so/.claude/agents" | wc -l | tr -d " ")" = 7 ] && [ "$(head -1 "$so/.claude/ledger.mjs")" = "$(node --input-type=module -e "import { SHIM_HEADER } from \"./hooks/ledger.mjs\"; console.log(SHIM_HEADER)")" ]'
check "a direct project stores main, the tiers and the other roles" 'cfg_is "$so" "c.defaultMode===\"direct\"&&c.review===\"off\"&&Object.keys(c.models).join()===\"main,architect,reasoner,builder,cross-reviewer,judge,bulk-reader,boilerplate-writer\"&&c.models.main===\"claude-sonnet\"&&c.models.architect===\"claude-opus\""'
check "direct maps the tier env keys" 'node -e "const e=require(\"$so/.claude/settings.local.json\").env;process.exit(e.ANTHROPIC_MODEL===\"claude-sonnet\"&&e.ANTHROPIC_DEFAULT_OPUS_MODEL===\"claude-opus\"&&e.ANTHROPIC_DEFAULT_FABLE_MODEL===\"claude-opus\"&&e.ANTHROPIC_DEFAULT_SONNET_MODEL===\"claude-haiku\"&&e.ANTHROPIC_DEFAULT_HAIKU_MODEL===\"verda\"?0:1)"'
check "the block tells the session what this project starts in, who picks, and the two commands" 'grep -qF "This project starts in \`direct\` with the push review \`off\`." "$so/CLAUDE.local.md" && grep -qF "(\`/gateway-mode <mode>\`, \`/gateway-review on|off\`)" "$so/CLAUDE.local.md" && grep -qF "Never write \`.claude/briefs/MODE\` or \`.claude/briefs/REVIEW\` yourself, nor anything under \`.claude/briefs/sessions/\`." "$so/CLAUDE.local.md"'
check "the block lists the modes the hooks know, from the hooks' own list" 'grep -qF "Modes: $(node --input-type=module -e "import { TASK_MODES } from \"./hooks/common.mjs\"; console.log([...TASK_MODES, \"auto\"].map((m) => \"\`\" + m + \"\`\").join(\", \"))")." "$so/CLAUDE.local.md"'
check "the block keeps the tier table for direct and the role table for the dispatch modes" 'grep -q "| \`haiku\` | verda |" "$so/CLAUDE.local.md" && grep -q "| \`architect\` | claude-opus |" "$so/CLAUDE.local.md" && grep -q "/model claude-opus\|/model claude-haiku" "$so/CLAUDE.local.md"'
check "the block says direct edits itself and the other modes only dispatch" 'grep -qF "The main session does the work itself: it reads, edits and runs the tests." "$so/CLAUDE.local.md" && grep -qF "The main session only dispatches: it does not edit code or read large files itself." "$so/CLAUDE.local.md"'
check "the block carries the push review rule and the gates sentence" 'grep -qF "dispatch \`cross-reviewer\` (gpt-terra) on the branch diff (\`git diff <base>...HEAD\`), with a line \`Push-Review: yes\` in its prompt" "$so/CLAUDE.local.md" && grep -qF "A new commit needs a new review." "$so/CLAUDE.local.md" && grep -qF "in every mode but \`direct\` the main session cannot edit code" "$so/CLAUDE.local.md"'
HOOK_CWD="$so" expect_exit 0 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}'
check "a direct project gives an unpinned agent its tier from the rendered settings" 'HOOK_CWD="$so" pinj "$NOMODEL" | upd "u.model===\"sonnet\""'
rw="$tmp/rw"; mkdir -p "$rw"
render --project "$rw" --base-url u --default-mode direct --review on --preset recommended --model-info "$gw" > /dev/null 2> "$tmp/rw.err"
check "review on is stored and the reviewer is rendered with its model" 'cfg_is "$rw" "c.review===\"on\""  && grep -q "^model: gpt-terra$" "$rw/.claude/agents/cross-reviewer.md" && grep -qF "This project starts in \`direct\` with the push review \`on\`." "$rw/CLAUDE.local.md"'
check "a real run prints the effort note too" 'grep -q "note: cross-reviewer runs on gpt-terra, where the gateway drops reasoning effort" "$tmp/rw.err"'
# a rerun that changes the start mode keeps the seven agents, the shim and the active ledger
mkdir -p "$ps/.claude/briefs"; echo ".claude/briefs/x.ledger.json" > "$ps/.claude/briefs/ACTIVE"
render --project "$ps" --base-url u --default-mode direct --review on --model-info "$gw" > /dev/null 2> "$tmp/sw.err"
check "a start mode change keeps the seven agents, the shim and the active ledger" '[ "$(ls "$ps/.claude/agents" | wc -l | tr -d " ")" = 7 ] && [ -f "$ps/.claude/ledger.mjs" ] && [ "$(cat "$ps/.claude/briefs/ACTIVE")" = ".claude/briefs/x.ledger.json" ] && ! grep -q "closed the active ledger\|removed" "$tmp/sw.err"'
check "a start mode change keeps the stored aliases" 'cfg_is "$ps" "c.defaultMode===\"direct\"&&c.review===\"on\"&&c.models.builder===\"claude-sonnet\"&&c.models[\"cross-reviewer\"]===\"gpt-terra\"&&c.models.judge===\"claude-opus\""'
# version 1 configs, written by hand as 0.9.5 wrote them, move to version 2 with the start mode their profile stood for
v1() { # DIR PROFILE: a Claude plan setup with the slots that profile asked for
  mkdir -p "$1/.claude"
  local m='"main":"sonnet","architect":"fable","builder":"sonnet","bulk-reader":"haiku"'
  [ "$2" = solo ] || m="$m,\"cross-reviewer\":\"fable\""
  [ "$2" != routed ] || m="$m,\"reasoner\":\"opus\",\"judge\":\"opus\",\"boilerplate-writer\":\"haiku\""
  echo "{\"version\":1,\"backend\":\"native\",\"profile\":\"$2\",\"gates\":\"on\",\"models\":{$m}}" > "$1/.claude/gateway-router.json"
}
# shellcheck disable=SC2034  # used inside check strings below
for row in "solo direct off" "reviewed direct on" "routed auto off"; do
  read -r mp mm mr <<<"$row"
  v1 "$tmp/mg-$mp" "$mp"
  render --project "$tmp/mg-$mp" --backend native --dry-run > "$tmp/mg-$mp.out" 2>/dev/null
  check "a version 1 $mp config starts in $mm with review $mr" 'grep -qE "^start mode +$mm$" "$tmp/mg-$mp.out" && grep -qE "^review +$mr$" "$tmp/mg-$mp.out"'
  render --project "$tmp/mg-$mp" --backend native > /dev/null 2>&1
  check "moving a version 1 $mp setup writes version 2 with $mm and review $mr, and drops the profile" 'cfg_is "$tmp/mg-$mp" "c.version===2&&c.defaultMode===\"$mm\"&&c.review===\"$mr\"&&!(\"profile\" in c)&&c.gates===\"on\"&&c.backend===\"native\"" && [ "$(ls "$tmp/mg-$mp/.claude/agents" | wc -l | tr -d " ")" = 7 ] && [ -f "$tmp/mg-$mp/.claude/ledger.mjs" ]'
done
check "the slots a version 1 solo profile never had are recommended, and its own are kept" 'grep -qE "^main +sonnet +kept$" "$tmp/mg-solo.out" && grep -qE "^architect +fable +kept$" "$tmp/mg-solo.out" && grep -qE "^reasoner +opus +recommended, claude tiers$" "$tmp/mg-solo.out" && grep -qE "^cross-reviewer +fable +recommended, claude tiers$" "$tmp/mg-solo.out" && grep -qE "^judge +opus +recommended, claude tiers$" "$tmp/mg-solo.out" && grep -qE "^boilerplate-writer +haiku +recommended, claude tiers$" "$tmp/mg-solo.out"'
v1 "$tmp/mg-flag" reviewed
render --project "$tmp/mg-flag" --backend native --default-mode auto --review off --dry-run > "$tmp/mg-flag.out" 2>/dev/null
check "an explicit flag wins over the migration" 'grep -qE "^start mode +auto$" "$tmp/mg-flag.out" && grep -qE "^review +off$" "$tmp/mg-flag.out"'
v1 "$tmp/mg-flag2" routed
render --project "$tmp/mg-flag2" --backend native --review on --dry-run > "$tmp/mg-flag2.out" 2>/dev/null
check "a flag for one of them leaves the other to the migration" 'grep -qE "^start mode +auto$" "$tmp/mg-flag2.out" && grep -qE "^review +on$" "$tmp/mg-flag2.out"'
# moving a version 1 project stops, and changes nothing, when it holds a file the old profile never wrote
stop() { # NAME PROFILE FILE WHAT
  local d="$tmp/pre-$1"
  v1 "$d" "$2"; mkdir -p "$d/.claude/briefs"; echo x > "$d/.claude/briefs/$3"
  find "$d" -type f -exec cksum {} + | sort > "$d.before"
  ! render --project "$d" --backend native >/dev/null 2>"$d.err" &&
    grep -qxF "render.mjs: $d/.claude/briefs/$3 is $4, and the $2 profile this project has now never writes it, so it is not ours. Move it away or finish it, then rerun. Nothing was changed." "$d.err" &&
    [ "$(find "$d" -type f -exec cksum {} + | sort)" = "$(cat "$d.before")" ] && [ ! -e "$d/CLAUDE.local.md" ] && [ ! -e "$d/.claude/agents" ]
}
check "an active ledger in a solo project stops the move, names the file and changes nothing" 'stop act-solo solo ACTIVE "an active ledger"'
check "an active ledger in a reviewed project stops it too" 'stop act-reviewed reviewed ACTIVE "an active ledger"'
check "a review choice stops it in a routed project" 'stop rev-routed routed REVIEW "a review choice"'
check "a mode pick stops it in a solo project, which never had a pane" 'stop mode-solo solo MODE "a mode pick"'
check "a push review record stops it in a solo project" 'stop rec-solo solo review.json "a push review record"'
check "a push review record stops it in a routed project" 'stop rec-routed routed review.json "a push review record"'
v1 "$tmp/ok-routed" routed; mkdir -p "$tmp/ok-routed/.claude/briefs"; echo ".claude/briefs/x.ledger.json" > "$tmp/ok-routed/.claude/briefs/ACTIVE"
v1 "$tmp/ok-reviewed" reviewed; mkdir -p "$tmp/ok-reviewed/.claude/briefs"; echo '{}' > "$tmp/ok-reviewed/.claude/briefs/review.json"
check "a routed project keeps its active ledger and a reviewed one its review record when it moves" 'render --project "$tmp/ok-routed" --backend native > /dev/null 2>&1 && render --project "$tmp/ok-reviewed" --backend native > /dev/null 2>&1 && [ "$(cat "$tmp/ok-routed/.claude/briefs/ACTIVE")" = ".claude/briefs/x.ledger.json" ] && [ -f "$tmp/ok-routed/.claude/ledger.mjs" ] && [ "$(cat "$tmp/ok-reviewed/.claude/briefs/review.json")" = "{}" ]'
# The overwrite guard: an agent file without the marker is the user's
# (the shim is what 0.7.0 left at session start in any project with an agent named builder; it proves nothing)
gd="$tmp/gd"; mkdir -p "$gd/.claude/agents"; echo "team agent" > "$gd/.claude/agents/builder.md"; echo "// Written by gateway-router at init and every session start. Do not edit." > "$gd/.claude/ledger.mjs"
check "init refuses to overwrite an agent it did not write, and writes nothing" '{ render --project "$gd" --base-url u $ALL 2>&1 >/dev/null || true; } | grep -q "refusing to overwrite agents this plugin did not write: $gd/.claude/agents/builder.md" && [ "$(cat "$gd/.claude/agents/builder.md")" = "team agent" ] && [ ! -e "$gd/.claude/gateway-router.json" ] && [ ! -e "$gd/.claude/agents/architect.md" ]'
check "--force replaces it" 'render --project "$gd" --base-url u $ALL --force >/dev/null 2>&1 && grep -q "^model: c$" "$gd/.claude/agents/builder.md"'
fs1="$tmp/fs1"; mkdir -p "$fs1/.claude"; echo "// my own ledger" > "$fs1/.claude/ledger.mjs"
check "routed init refuses to replace a ledger.mjs that is not its shim, and writes nothing" '{ render --project "$fs1" --base-url u $ALL 2>&1 >/dev/null || true; } | grep -q "is not gateway-router.s ledger shim" && [ "$(cat "$fs1/.claude/ledger.mjs")" = "// my own ledger" ] && [ ! -e "$fs1/.claude/gateway-router.json" ] && [ ! -e "$fs1/.claude/agents" ]'
check "the marker counts only as the last line of an agent file" 'mkdir -p "$tmp/mk/.claude/agents" && printf "<!-- gateway-router:generated -->\nteam text\n" > "$tmp/mk/.claude/agents/builder.md" && ! render --project "$tmp/mk" --base-url u $ALL >/dev/null 2>&1 && grep -q "team text" "$tmp/mk/.claude/agents/builder.md"'
lg="$tmp/lg"; mkdir -p "$lg/.claude/agents"; echo "0.7.0 builder" > "$lg/.claude/agents/builder.md"
printf '<!-- gateway-router:start -->\nold block\n<!-- gateway-router:end -->\n' > "$lg/CLAUDE.local.md"; echo '{"env":{"GATEWAY_ROUTER_GATES":"off"}}' > "$lg/.claude/settings.local.json"
check "a 0.7.0 project upgrades without --force" 'render --project "$lg" --base-url u $ALL >/dev/null 2>&1 && grep -q "gateway-router:generated" "$lg/.claude/agents/builder.md" && [ -f "$lg/.claude/gateway-router.json" ]'
check "the upgrade keeps gates that were off, and a 0.7.0 setup starts in auto with review off" 'cfg_is "$lg" "c.gates===\"off\"&&c.version===2&&c.defaultMode===\"auto\"&&c.review===\"off\"&&!(\"profile\" in c)" && grep -q "GATEWAY_ROUTER_GATES=off" "$lg/CLAUDE.local.md"'
# --remove deletes what init generated and nothing else
rm1="$tmp/rm1"; mkdir -p "$rm1/.claude/briefs"; echo brief > "$rm1/.claude/briefs/b.md"; printf '# Mine\n\nmy notes\n' > "$rm1/CLAUDE.local.md"
echo '{"env":{"KEEP":"1"},"permissions":{"allow":["Bash(ls)"]}}' > "$rm1/.claude/settings.local.json"
render --project "$rm1" --base-url u $ALL >/dev/null 2>&1
echo "hand written" > "$rm1/.claude/agents/reasoner.md"; echo "other" > "$rm1/.claude/agents/mine.md"
check "--remove with --dry-run is refused and removes nothing" '! render --project "$rm1" --remove --dry-run 2>/dev/null && [ -f "$rm1/.claude/gateway-router.json" ] && [ -f "$rm1/.claude/agents/builder.md" ]'
rm1sum() { (cd "$rm1" && find . -type f -print0 | sort -z | xargs -0 shasum); }
# shellcheck disable=SC2034 # used inside check strings
rm1before=$(rm1sum)
check "--remove with --options is refused and changes no file" '! render --project "$rm1" --remove --options 2>/dev/null && [ -n "$rm1before" ] && rm1after=$(rm1sum) && [ "$rm1after" = "$rm1before" ]'
render --project "$rm1" --remove > "$tmp/rm.out" 2> "$tmp/rm.err"
check "--remove deletes generated agents, config and shim" '[ "$(ls "$rm1/.claude/agents" | tr "\n" " ")" = "mine.md reasoner.md " ] && [ ! -e "$rm1/.claude/gateway-router.json" ] && [ ! -e "$rm1/.claude/ledger.mjs" ]'
check "--remove names the agent it left" 'grep -q "note: left $rm1/.claude/agents/reasoner.md" "$tmp/rm.err"'
check "--remove takes only our env keys and our block" 'node -e "const s=require(\"$rm1/.claude/settings.local.json\");process.exit(JSON.stringify(s.env)===\"{\\\"KEEP\\\":\\\"1\\\"}\"&&s.permissions.allow.length===1?0:1)" && [ "$(cat "$rm1/CLAUDE.local.md")" = "$(printf "# Mine\n\nmy notes")" ]'
check "--remove keeps the briefs" '[ "$(cat "$rm1/.claude/briefs/b.md")" = "brief" ]'
HOOK_CWD="$rm1" expect_exit 0 "$E" '{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}'
nr="$tmp/nr"; mkdir -p "$nr/.claude"; echo '{"env":{"ANTHROPIC_BASE_URL":"https://mine"}}' > "$nr/.claude/settings.local.json"; echo "// my own ledger" > "$nr/.claude/ledger.mjs"
check "--remove refuses a project init never set up, and touches nothing" '{ render --project "$nr" --remove 2>&1 >/dev/null || true; } | grep -q "nothing to remove" && grep -q "https://mine" "$nr/.claude/settings.local.json" && [ -f "$nr/.claude/ledger.mjs" ]'
rm3="$tmp/rm3"; mkdir -p "$rm3"; render --project "$rm3" --base-url u $ALL >/dev/null 2>&1; echo "// my own ledger" > "$rm3/.claude/ledger.mjs"; render --project "$rm3" --remove >/dev/null 2>&1
check "--remove leaves a ledger.mjs that is not our shim" '[ "$(cat "$rm3/.claude/ledger.mjs")" = "// my own ledger" ] && [ ! -e "$rm3/.claude/gateway-router.json" ]'
rm2="$tmp/rm2"; mkdir -p "$rm2"; render --project "$rm2" --base-url u --default-mode direct --review off $ALL >/dev/null 2>&1; render --project "$rm2" --remove >/dev/null 2>&1
check "--remove leaves nothing of a project that had only our files" '[ ! -e "$rm2/CLAUDE.local.md" ] && [ ! -e "$rm2/.claude/settings.local.json" ] && [ ! -e "$rm2/.claude/gateway-router.json" ]'
# --remove works on a version 2 config and on a version 1 one
rmb="$tmp/rmb"; mkdir -p "$rmb/.claude/agents"; printf 'x\n\n<!-- gateway-router:generated -->\n' > "$rmb/.claude/agents/cross-reviewer.md"; echo '{"version":1,"backend":"native","profile":"reviewed","models":{"main":"sonnet"}}' > "$rmb/.claude/gateway-router.json"
render --project "$rmb" --remove > "$tmp/rmb.out" 2>/dev/null
check "--remove undoes a version 1 reviewed setup: its config and its one agent" '[ ! -e "$rmb/.claude/gateway-router.json" ] && [ ! -e "$rmb/.claude/agents/cross-reviewer.md" ] && grep -qxF "removed $rmb/.claude/gateway-router.json" "$tmp/rmb.out"'
render --project "$fl" --remove > "$tmp/rmc.out" 2>/dev/null
check "--remove undoes a version 2 setup: the config, all seven agents, the shim and the block" '[ ! -e "$fl/.claude/gateway-router.json" ] && [ ! -e "$fl/.claude/ledger.mjs" ] && [ ! -e "$fl/CLAUDE.local.md" ] && [ -z "$(ls "$fl/.claude/agents" 2>/dev/null)" ] && [ "$(grep -c "^removed .*/.claude/agents/" "$tmp/rmc.out")" = 7 ]'

# model-pin-gate: no role dispatch while the main session runs on an auto-router
tp="$tmp/tp"; mkdir -p "$tp/.claude/agents"; touch "$tp/.claude/agents/builder.md"; echo '<!-- gateway-router:start -->' > "$tp/CLAUDE.local.md"
echo '{"env":{"ANTHROPIC_MODEL":"deepseek-flash"}}' > "$tp/.claude/settings.local.json"
transcript() { printf '%s\n' "$@" > "$tmp/t.jsonl"; }
main_turn() { printf '{"type":"assistant","isSidechain":false,"message":{"model":"%s"}}' "$1"; }
side_turn() { printf '{"type":"assistant","isSidechain":true,"message":{"model":"%s"}}' "$1"; }
DISPATCH="{\"tool_name\":\"Agent\",\"transcript_path\":\"$tmp/t.jsonl\",\"tool_input\":{\"subagent_type\":\"architect\",\"prompt\":\"x\"}}"
pin() { (H=$M HOOK_CWD="$tp" hook "$@" <<<"$DISPATCH" 2>&1 >/dev/null); }
pin_check() {
  local desc=$1 want=$2 code=0
  shift 2
  pin "$@" >/dev/null || code=$?
  if [ "$code" = "$want" ]; then echo "ok   $M $desc"; else echo "FAIL $M $desc want=$want got=$code"; fail=1; fi
}
transcript '{"type":"user"}' "$(main_turn smart-router)"
pin_check "blocks a role while main is on smart-router" 2
check "router block names the rendered main alias" '{ pin || true; } | grep -q "/model deepseek-flash"'
transcript "$(main_turn 'adaptive-router[1m]')" '{"type":"assistant","isSidechain":false,"message":{"model":"<synthetic>"}}' 'not json'
pin_check "blocks through a context suffix, synthetic turn and junk line" 2
transcript "$(main_turn smart-router)" "$(main_turn deepseek-flash)"
pin_check "allows once the user switched main back" 0
transcript "$(main_turn deepseek-flash)" "$(side_turn smart-router)"
pin_check "ignores sidechain turns" 0
transcript "$(main_turn claude-opus)"
pin_check "allows a pinned main that differs from the rendered one" 0
rm "$tmp/t.jsonl"
pin_check "allows when the transcript is missing" 0
transcript "$(main_turn smart-router)"
pin_check "gates off skips the router check" 0 GATEWAY_ROUTER_GATES=off
check "subagents hit the router check too" '! (cd "$tp" && node "$OLDPWD/hooks/model-pin-gate.mjs" 2>/dev/null <<<"{\"tool_name\":\"Agent\",\"agent_id\":\"a1\",\"transcript_path\":\"$tmp/t.jsonl\",\"tool_input\":{\"subagent_type\":\"architect\"}}")'

# Plugins in our marketplace that are not shipped from this repo stay pinned to a reviewed commit, never a moving branch.
check "every non-local marketplace entry pins a full commit sha" 'node -e "const m=require(\"../../.claude-plugin/marketplace.json\");const local=(s)=>typeof s===\"string\"&&s.startsWith(\"./\")&&!s.includes(\"..\");const ext=m.plugins.filter(p=>!local(p.source));process.exit(ext.length>0&&ext.every(p=>p.source&&typeof p.source===\"object\"&&/^[0-9a-f]{40}$/.test(p.source.sha??\"\")&&!(\"ref\" in p.source))?0:1)"'

# Ledger: state lives in a file; only `check` marks done, and only with a failing mutation
lp="$tmp/lp"; mkdir -p "$lp/.claude/agents" "$lp/.claude/briefs"; touch "$lp/.claude/agents/builder.md"; echo '<!-- gateway-router:start -->' > "$lp/CLAUDE.local.md"
echo "brief" > "$lp/.claude/briefs/b.md"
git -C "$lp" init -q && git -C "$lp" add -A && git -C "$lp" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm init
L() { (cd "$lp" && env "${CLEAN[@]}" CLAUDE_PROJECT_DIR="$lp" node "$HOOKS/ledger.mjs" "$@"); }
Lerr() { L "$@" 2>&1 || true; } # pipefail: let grep judge the message, not the refusal's exit code
check "ledger refuses quick mode" 'Lerr init --brief .claude/briefs/b.md --mode quick --goal g | grep -q "quick mode runs without a ledger"'
check "ledger refuses a missing brief" 'Lerr init --brief .claude/briefs/nope.md --mode build --goal g | grep -q "does not exist"'
check "init without --mode and no pane pick is refused" 'Lerr init --brief .claude/briefs/b.md --goal g | grep -q "missing --mode"'
echo quick > "$lp/.claude/briefs/MODE"
check "init takes the pane pick, and quick still has no ledger" 'Lerr init --brief .claude/briefs/b.md --goal g | grep -q "quick mode runs without a ledger"'
echo build > "$lp/.claude/briefs/MODE"
check "ledger init activates it" 'L init --brief .claude/briefs/b.md --goal "ship it" | grep -q "started .claude/briefs/b.ledger.json" && grep -qx ".claude/briefs/b.ledger.json" "$lp/.claude/briefs/ACTIVE"'
check "ledger init again resumes, keeps state" 'L init --brief .claude/briefs/b.md --mode build --goal other | grep -q resumed && grep -q "ship it" "$lp/.claude/briefs/b.ledger.json"'
check "command check without mutation is refused" 'Lerr add-task --id T1 --goal g --criterion c --check "true" | grep -q "needs --mutation"'
L add-task --id T1 --goal "flag set" --criterion "flag.txt says yes" --check "grep -q yes flag.txt" --mutation "grep -q yes /dev/null" --review gate >/dev/null
L add-task --id T2 --goal g --criterion c --check "true" --mutation "true" >/dev/null
L add-task --id T3 --goal g --criterion c --check "true" --mutation "touch dirty.txt; false" >/dev/null
L add-task --id T4 --goal "claim holds" --criterion "claim" --check judge >/dev/null
L add-task --id T5 --goal g --criterion c --check "false" --mutation "false" --review none >/dev/null
check "duplicate task id is refused" 'Lerr add-task --id T4 --goal g --criterion c --check judge | grep -q "already exists"'
check "status cannot mark done" 'Lerr status T1 done | grep -q "only \`check T1\` marks a task done"'
check "incomplete needs reason, attempted, next decision" 'Lerr status T5 incomplete | grep -q "missing --reason"'
check "failing check is not done, exits 1" 'out=$(L check T1 2>&1); [ $? = 1 ] && [[ "$out" == *"check exit 2"*"-> not done" ]]'
echo yes > "$lp/flag.txt"
check "passing check still needs the review gate" 'Lerr check T1 | grep -q "needs \`VERDICT: approve\`"'
check "vacuous mutation is caught" 'Lerr check T2 | grep -q "check is vacuous"'
check "mutation that changes the tree is caught" 'Lerr check T3 | grep -q "changed the working tree" && rm -f "$lp/dirty.txt"'
check "task prints its entry" 'L task T1 | grep -q "\"criterion\": \"flag.txt says yes\""'
# Effort: a task carries how hard its builder should think; a stalled task runs one level higher
check "add-task refuses an unknown effort" 'Lerr add-task --id E0 --goal g --criterion c --check judge --effort huge | grep -q -e "--effort must be one of low, medium, high, xhigh, max"'
L add-task --id E1 --goal "sized task" --criterion c --check judge --effort medium >/dev/null
check "task and resume show the effort" 'L task E1 | grep -q "\"effort\": \"medium\"" && L resume | grep -q "effort medium"'
check "a task added without --effort has none" 'L task T4 | grep -q "\"effort\": null"'
check "effortFor: the level, one step up after two stalled dispatches, capped at max, null without one" 'node -e "import(\"$HOOKS/ledger.mjs\").then(m=>{const f=(e,n)=>m.effortFor({effort:e,dispatches_since_progress:n});process.exit(f(\"medium\",0)===\"medium\"&&f(\"medium\",1)===\"medium\"&&f(\"medium\",2)===\"high\"&&f(\"max\",5)===\"max\"&&f(null,5)===null&&m.effortFor(null)===null?0:1)})"'
# The shim never replaces a ledger.mjs that is not ours
check "session start leaves a foreign ledger.mjs alone" 'echo "// mine" > "$cf/.claude/ledger.mjs" && (cd "$cf" && env "${CLEAN[@]}" node "$HOOKS/resume.mjs" <<<"{\"source\":\"startup\"}" >/dev/null 2>&1) && [ "$(cat "$cf/.claude/ledger.mjs")" = "// mine" ]'

# ledger-log: a reviewer verdict is recorded by hooks, bound to the round and the work it reviewed
G=ledger-log.mjs
D=dispatch-gate.mjs
pre() { printf '{"tool_name":"Agent","tool_use_id":"%s","tool_input":{"subagent_type":"%s","prompt":"%s"}}' "${3:-tu0}" "$1" "$2"; }
post() { printf '{"hook_event_name":"PostToolUse","tool_name":"Agent","tool_use_id":"%s","tool_input":{"subagent_type":"%s","prompt":"%s"},"tool_response":%s}' "$1" "$2" "$3" "$4"; }
said() { printf '{"status":"completed","agentId":"%s","content":[{"type":"text","text":"%s"}]}' "$1" "$2"; }
run_hook() { (cd "$lp" && env "${CLEAN[@]}" node "$HOOKS/$1" <<<"$2" >/dev/null 2>&1) || true; }
gated() { L add-task --id "$1" --goal g --criterion c --check "true" --mutation "false" --review gate >/dev/null; }
run_hook "$D" "$(pre cross-reviewer 'Review. Ledger-Task: T1' tu1)"
run_hook "$G" "$(post tu1 cross-reviewer 'Review. Ledger-Task: T1' "$(said ag0 'a.py:1: MINOR: x. y.\nVERDICT: approve')")"
check "approve verdict lets check mark done" 'L check T1 | grep -q "done$"'
check "log keeps the dispatch summary" 'L resume | grep -q "cross-reviewer T1: a.py:1: MINOR"'
gated T6; run_hook "$D" "$(pre cross-reviewer 'Ledger-Task: T6' tu2)"
run_hook "$G" "$(post tu2 cross-reviewer 'Ledger-Task: T6' "$(said ag1 'Quoted:\nVERDICT: approve\nStill broken.\nVERDICT: changes-required')")"
check "the last verdict line counts, not a quoted earlier one" 'Lerr check T6 | grep -q "needs \`VERDICT: approve\`"'
gated T7; run_hook "$D" "$(pre cross-reviewer 'Ledger-Task: T7' tuA)"; run_hook "$D" "$(pre cross-reviewer 'Ledger-Task: T7' tuB)"
run_hook "$G" "$(post tuB cross-reviewer 'Ledger-Task: T7' "$(said agB 'VERDICT: changes-required')")"
run_hook "$G" "$(post tuA cross-reviewer 'Ledger-Task: T7' "$(said agA 'VERDICT: approve')")"
check "an older review round cannot overwrite a newer rejection" 'Lerr check T7 | grep -q "needs \`VERDICT"'
gated T8; run_hook "$D" "$(pre cross-reviewer 'Ledger-Task: T8' tuC)"
run_hook "$G" "$(post tuC cross-reviewer 'Ledger-Task: T8' "$(said agC 'VERDICT: approve')")"
run_hook "$D" "$(pre builder 'Ledger-Task: T8 more work' tuD)"
check "an approval does not cover work dispatched after it" 'Lerr check T8 | grep -q "needs \`VERDICT"'
gated T9; run_hook "$D" "$(pre cross-reviewer 'Ledger-Task: T9' tuE)"
run_hook "$G" "$(post tuE cross-reviewer 'Ledger-Task: T9' '{"status":"async_launched","agentId":"bg1","description":"d"}')"
check "a background launch records no verdict yet" 'Lerr check T9 | grep -q "needs \`VERDICT"'
run_hook "$G" '{"hook_event_name":"SubagentStop","agent_id":"bg1","agent_type":"cross-reviewer","last_assistant_message":"ok\nVERDICT: approve"}'
check "a background reviewer verdict lands at SubagentStop" 'L check T9 | grep -q "done$"'
gated T10; run_hook "$D" "$(pre cross-reviewer 'Ledger-Task: T10' tuF)"
run_hook "$G" '{"hook_event_name":"PostToolUse","tool_name":"SubagentHandback","agent_id":"hb1","tool_input":{"message":"report\nVERDICT: approve"}}'
run_hook "$G" "$(post tuF cross-reviewer 'Ledger-Task: T10' "$(said hb1 'Report handed back.')")"
check "a handed-back report is the one read" 'L check T10 | grep -q "done$"'
gated T14; run_hook "$D" "$(pre cross-reviewer 'Ledger-Task: T14' tuG)"
run_hook "$G" "$(post tuG cross-reviewer 'Ledger-Task: T14' "$(said agG 'VERDICT: approve\nFinal decision: changes required.')")"
check "a verdict that is not the final line is no verdict" 'Lerr check T14 | grep -q "needs \`VERDICT"'
gated T15; run_hook "$D" "$(pre cross-reviewer 'Ledger-Task: T15' tuH)"
L ruling T15 restate --text "unbounded" --criterion "bounded" >/dev/null
run_hook "$D" "$(pre cross-reviewer 'Ledger-Task: T15' tuI)"
run_hook "$G" "$(post tuI cross-reviewer 'Ledger-Task: T15' "$(said agI 'VERDICT: changes-required')")"
run_hook "$G" "$(post tuH cross-reviewer 'Ledger-Task: T15' "$(said agH 'VERDICT: approve')")"
check "a review dispatched before a ruling cannot approve after it" 'Lerr check T15 | grep -q "needs \`VERDICT"'
gated T16; run_hook "$D" "$(pre cross-reviewer 'Ledger-Task: T16' tuJ)"
run_hook "$G" '{"hook_event_name":"SubagentStop","agent_id":"bg2","agent_type":"cross-reviewer","last_assistant_message":"VERDICT: approve"}'
run_hook "$G" "$(post tuJ cross-reviewer 'Ledger-Task: T16' '{"status":"async_launched","agentId":"bg2","description":"d"}')"
check "a stop that lands before its launch record still counts" 'L check T16 | grep -q "done$"'
rm "$lp/flag.txt"
check "a failing recheck revokes done" 'Lerr check T1 | grep -q "not done" && L task T1 | grep -q "\"status\": \"doing\""'
echo yes > "$lp/flag.txt"
check "a passing recheck marks it done again" 'L check T1 | grep -q "done$"'
echo correct > "$lp/new.txt"
L add-task --id T12 --goal g --criterion c --check "true" --mutation "echo broken > new.txt; false" --review none >/dev/null
check "mutation that rewrites an untracked file is caught" 'Lerr check T12 | grep -q "changed the working tree"'
echo correct > "$lp/new.txt"
L add-task --id T13 --goal g --criterion old --check "node $HOOKS/ledger.mjs ruling T13 restate --text unbounded --criterion new --check false --mutation false >/dev/null" --mutation "false" --review none >/dev/null
check "a check whose task is restated mid-run is void" 'Lerr check T13 | grep -q "changed while its check ran" && L task T13 | grep -q "\"status\": \"doing\""'
: > "$lp/.claude/briefs/b.ledger.json.lock"; touch -t 202001010000 "$lp/.claude/briefs/b.ledger.json.lock"
check "an empty lock left by a crash is reclaimed" 'L next "after an empty lock" | grep -q "next recorded"'
echo "$$999" > "$lp/.claude/briefs/b.ledger.json.lock"
check "a lock whose owner is gone is reclaimed" 'L next "after a crash" | grep -q "next recorded" && [ ! -e "$lp/.claude/briefs/b.ledger.json.lock" ]'

# model-pin-gate applies the ledger task's effort to its builder, one level higher once the task stalls
# shellcheck disable=SC2034  # used inside check strings below
E1B='{"tool_name":"Agent","tool_input":{"subagent_type":"builder","prompt":"Do it. Ledger-Task: E1"}}'
check "a builder dispatch gets its ledger task's effort" 'HOOK_CWD="$lp" pinj "$E1B" | upd "u.effort===\"medium\"&&o.additionalContext.includes(\"from the ledger task\")"'
check "an explicit effort beats the ledger" '[ -z "$(HOOK_CWD="$lp" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"builder\",\"effort\":\"low\",\"prompt\":\"Ledger-Task: E1\"}}")" ]'
check "a reviewer on the same task keeps its own effort" '[ -z "$(HOOK_CWD="$lp" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"cross-reviewer\",\"prompt\":\"Ledger-Task: E1\"}}")" ]'
check "a builder on a task without effort is left alone" '[ -z "$(HOOK_CWD="$lp" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"builder\",\"prompt\":\"Ledger-Task: T4\"}}")" ]'
check "a builder naming a task the ledger lacks is left alone" '[ -z "$(HOOK_CWD="$lp" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"builder\",\"prompt\":\"Ledger-Task: NOPE\"}}")" ]'
check "an outside agent doing the task gets tier and ledger effort" 'HOOK_CWD="$lp" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"general-purpose\",\"prompt\":\"Ledger-Task: E1\"}}" ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash | upd "u.model===\"sonnet\"&&u.effort===\"medium\""'
run_hook "$D" "$(pre builder 'Ledger-Task: E1' tuE1)"; run_hook "$D" "$(pre builder 'Ledger-Task: E1' tuE2)"
check "a dispatch the dispatch gate has already counted is sized from the dispatches before it" 'HOOK_CWD="$lp" pinj "$(pre builder "Do it. Ledger-Task: E1" tuE2)" | upd "u.effort===\"medium\""'
check "two dispatches without progress raise the effort one level" 'HOOK_CWD="$lp" pinj "$E1B" | upd "u.effort===\"high\""'
L status E1 abandoned --reason "effort fixture" >/dev/null

# dispatch-gate: review rounds and stalled tasks are capped in code; the judge is never counted
HOOK_CWD="$lp" expect_exit 2 "$D" "$(pre cross-reviewer 'review the diff')"
HOOK_CWD="$lp" expect_exit 2 "$D" "$(pre builder 'Ledger-Task: T9')"
HOOK_CWD="$lp" expect_exit 0 "$D" "$(pre bulk-reader 'list files')"
HOOK_CWD="$lp" expect_exit 2 "$D" "$(pre builder 'Ledger-Task: T1')"
HOOK_CWD="$lp" expect_exit 0 "$D" "$(pre cross-reviewer 'Ledger-Task: T4 round 1')"
HOOK_CWD="$lp" expect_exit 0 "$D" "$(pre gateway-router:cross-reviewer 'Ledger-Task: T4 round 2')"
HOOK_CWD="$lp" expect_exit 2 "$D" "$(pre cross-reviewer 'Ledger-Task: T4 round 3')"
check "cap block names the judge" '(cd "$lp" && env "${CLEAN[@]}" node "$HOOKS/$D" <<<"$(pre cross-reviewer "Ledger-Task: T4")" 2>&1 >/dev/null || true) | grep -q "review cap reached on T4 (2/2 rounds).*\|Dispatch \`judge\`"'
HOOK_CWD="$lp" expect_exit 0 "$D" "$(pre judge 'Ledger-Task: T4')"
check "a ruling needs its reason" 'Lerr ruling T4 fix | grep -q "missing --text"'
L ruling T4 fix --text "finding 2 true: guard misses sendto" >/dev/null
HOOK_CWD="$lp" expect_exit 0 "$D" "$(pre cross-reviewer 'Ledger-Task: T4 after fix')"
HOOK_CWD="$lp" expect_exit 2 "$D" "$(pre cross-reviewer 'Ledger-Task: T4 again')"
L ruling T4 restate --text "universal negative" --criterion "socket facade guarded" >/dev/null
check "restate replaces the criterion and records the old one" 'L task T4 | grep -q "socket facade guarded" && L resume | grep -q "criterion: claim"'
check "a third reopening is refused" 'Lerr ruling T4 fix --text again | grep -q "reopened 2 times already"'
check "judge met on a judge check marks done" 'L ruling T4 met --text "probes pass" >/dev/null && L check T4 | grep -q "done$"'
for i in 1 2 3 4; do HOOK_CWD="$lp" expect_exit 0 "$D" "$(pre builder "Ledger-Task: T5 try $i")"; done
HOOK_CWD="$lp" expect_exit 2 "$D" "$(pre builder 'Ledger-Task: T5 try 5')"
L ruling T5 escalate --text "Keep legacy retry mode or switch?" >/dev/null
check "escalated task blocks with the user question" '(cd "$lp" && env "${CLEAN[@]}" node "$HOOKS/$D" <<<"$(pre builder "Ledger-Task: T5")" 2>&1 >/dev/null || true) | grep -q "waiting on the user: Keep legacy retry mode or switch?"'
HOOK_CWD="$lp" expect_exit 0 "$D" "$(pre cross-reviewer 'review the diff')" GATEWAY_ROUTER_GATES=off
check "check refuses a task waiting on the user" 'Lerr check T5 | grep -q "waiting on the user"'
check "answer reopens the task as the user decision" 'L answer T5 --text "switch to standard" | grep -q reopened && L resume | grep -q "switch to standard — because answer to: Keep legacy"'
HOOK_CWD="$lp" expect_exit 0 "$D" "$(pre builder 'Ledger-Task: T5 after answer')"
HOOK_CWD="$lp" expect_exit 2 "$D" "$(pre builder 'implement T5 without a marker')"
HOOK_CWD="$lp" expect_exit 0 "$D" "$(pre builder 'implement T5 without a marker')" GATEWAY_ROUTER_GATES=off
for i in 1 2 3; do HOOK_CWD="$lp" expect_exit 0 "$D" "$(pre builder "Ledger-Task: T5 try $i")"; done
check "restating the current status is not progress" 'L status T5 doing | grep -q "already doing"'
L add-task --id T17 --goal g --criterion c --check "false" --mutation "false" --review none >/dev/null
L status T17 incomplete --reason r --attempted a --next-decision n >/dev/null
for i in 1 2 3 4; do run_hook "$D" "$(pre builder "Ledger-Task: T17 $i" "tuK$i")"; done
L status T17 incomplete --reason r --attempted a --next-decision n >/dev/null
HOOK_CWD="$lp" expect_exit 2 "$D" "$(pre builder 'Ledger-Task: T17 again')"
HOOK_CWD="$lp" expect_exit 2 "$D" "$(pre builder 'Ledger-Task: T5 stalled')"
L add-task --id T11 --goal g --criterion c --check "true" --mutation "false" --review gate >/dev/null
check "a judge reject satisfies the review gate" 'L ruling T11 reject --text "finding 1 false" --evidence "python -c 1" >/dev/null && L check T11 | grep -q "done$"'

# context-reset: once per session, past the threshold, only with an active ledger
# shellcheck disable=SC2034 # used inside check strings
C=context-reset.mjs
printf '{"type":"assistant","isSidechain":false,"message":{"model":"m","usage":{"input_tokens":5,"cache_read_input_tokens":140000,"cache_creation_input_tokens":2000}}}\n{"type":"assistant","isSidechain":true,"message":{"model":"m","usage":{"input_tokens":1}}}\n' > "$tmp/big.jsonl"
stop() { printf '{"session_id":"%s","transcript_path":"%s","stop_hook_active":%s}' "$1" "$2" "${3:-false}"; }
out_of() { (cd "$lp" && env "${CLEAN[@]}" "${@:3}" node "$HOOKS/$1" <<<"$2" 2>/dev/null); }
check "reset blocks once past the threshold" 'out_of "$C" "$(stop s1 "$tmp/big.jsonl")" | grep -q "\"decision\":\"block\".*142005 tokens"'
check "reset warns once per session" '[ -z "$(out_of "$C" "$(stop s1 "$tmp/big.jsonl")")" ]'
check "reset skips a stop the hook already held" '[ -z "$(out_of "$C" "$(stop s2 "$tmp/big.jsonl" true)")" ]'
check "reset respects a higher threshold" '[ -z "$(out_of "$C" "$(stop s3 "$tmp/big.jsonl")" GATEWAY_ROUTER_RESET_TOKENS=500000)" ]'

# resume: SessionStart refreshes the shim and hands back the ledger
# shellcheck disable=SC2034 # used inside check strings
S=resume.mjs
check "session start injects the resume view" 'out_of "$S" "{\"source\":\"clear\"}" | node -e "const o=JSON.parse(require(\"fs\").readFileSync(0,\"utf8\")).hookSpecificOutput;process.exit(o.hookEventName===\"SessionStart\"&&o.additionalContext.includes(\"# Resume here: ship it\")?0:1)"'
check "shim runs the ledger from the project" '(cd "$lp" && env "${CLEAN[@]}" node .claude/ledger.mjs resume) | grep -q "Mode: build"'
# Review once, as a gate: init seeds the review tasks, claims skip review, a final gate waits and reopens
rv="$tmp/rv"; mkdir -p "$rv/.claude/agents" "$rv/.claude/briefs"; touch "$rv/.claude/agents/builder.md"; echo '<!-- gateway-router:start -->' > "$rv/CLAUDE.local.md"; echo b > "$rv/.claude/briefs/d.md"; echo b > "$rv/.claude/briefs/p.md"
R() { (cd "$rv" && env "${CLEAN[@]}" CLAUDE_PROJECT_DIR="$rv" node "$HOOKS/ledger.mjs" "$@" 2>&1) || true; }
rvhook() { (cd "$rv" && env "${CLEAN[@]}" node "$HOOKS/$1" <<<"$2" >/dev/null 2>&1) || true; }
R init --brief .claude/briefs/d.md --mode design --goal "doc" >/dev/null
check "design init seeds one final REVIEW task" '[ "$(R task REVIEW | grep -c "\"final\": true")" = 1 ] && R resume | grep -q "Tasks: REVIEW \[todo\]"'
R add-task --id C1 --goal g --criterion c --check true --mutation false >/dev/null
check "a claim task skips review by default" 'R check C1 | grep -q "done$"'
check "review tasks cannot be added by hand" 'R add-task --id R2 --goal g --criterion c --check review | grep -q "seeded by init"'
R add-task --id C2 --goal g --criterion c --check false --mutation false >/dev/null
rvhook "$D" "$(pre cross-reviewer 'Ledger-Task: REVIEW' rv1)"
rvhook "$G" "$(post rv1 cross-reviewer 'Ledger-Task: REVIEW' "$(said rva 'VERDICT: approve')")"
check "an approved final review waits for open claims" 'R check REVIEW | grep -q "final gate waits for C2"'
check "abandoning needs a reason" 'R status C2 abandoned | grep -q "missing --reason"'
R status C2 abandoned --reason "out of scope" >/dev/null
check "an abandoned task is on the record" 'R resume | grep -q "abandoned C2: g — out of scope"'
check "the final review passes once every claim is settled" 'R check REVIEW | grep -q "done$"'
R add-task --id C3 --goal "late change" --criterion c --check true --mutation false >/dev/null
rvhook "$D" "$(pre architect 'Ledger-Task: C3 revise the doc' rv2)"
check "new implementation reopens a done final review" 'R task REVIEW | grep -q "\"status\": \"doing\"" && R check REVIEW | grep -q "needs \`VERDICT"'
check "a review gate cannot be abandoned or set by status" 'R status REVIEW abandoned --reason x | grep -q "review gate"'
check "a review gate cannot be restated into a command" 'R ruling REVIEW restate --text t --criterion c --check true --mutation false | grep -q "restate its criterion only"'
R add-task --id C4 --goal g --criterion c --check false --mutation false >/dev/null
rvhook "$D" "$(pre cross-reviewer 'Ledger-Task: REVIEW' rv3)"
rvhook "$D" "$(pre builder 'Ledger-Task: C4' rv4)"
rvhook "$G" "$(post rv3 cross-reviewer 'Ledger-Task: REVIEW' "$(said rvb 'VERDICT: approve')")"
check "a final review dispatched before new work cannot approve it" 'R check REVIEW | grep -q "needs \`VERDICT"'
R ruling C4 escalate --text "which way?" >/dev/null
check "status cannot unblock an escalated task" 'R status C4 doing | grep -q "only \`answer C4\` reopens it"'
R close >/dev/null
R init --brief .claude/briefs/p.md --mode build --goal "feature" >/dev/null
check "build init seeds a plan review and a final diff review" 'R resume | grep -q "Tasks: REVIEW-PLAN \[todo\], REVIEW-DIFF \[todo\]" && R task REVIEW-PLAN | grep -q "\"final\": false"'
R close >/dev/null
L close >/dev/null
check "closed ledger: no gate, no resume" '[ -z "$(out_of "$S" "{\"source\":\"clear\"}")" ] && (cd "$lp" && env "${CLEAN[@]}" node "$HOOKS/$D" <<<"$(pre cross-reviewer x)")'
# review-gate: in the reviewed profile a push waits for an approving review of the commit it sends
RG=review-gate.mjs
rg="$tmp/rg"; mkdir -p "$rg/.claude"; echo '{"version":1,"profile":"reviewed"}' > "$rg/.claude/gateway-router.json"
git -C "$rg" init -q -b main && echo a > "$rg/a.txt" && git -C "$rg" add a.txt && git -C "$rg" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm one
rgate() { (cd "$rg" && env "${CLEAN[@]}" "${@:2}" node "$HOOKS/$RG" <<<"$1" >/dev/null 2>&1); }
rg_commit() { echo "$1" >> "$rg/a.txt" && git -C "$rg" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qam "$1"; }
bash_cmd() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$1"; }
held() { local got=0; rgate "$(bash_cmd "$1")" "${@:2}" || got=$?; [ "$got" = 2 ]; }
check "a push without a review is held" 'held "git push origin main"'
check "gh pr create is held too" 'held "gh pr create --fill"'
check "git with global options before push is held" 'held "git --no-pager -c color.ui=never push"'
check "the hold names the commit and the reviewer" '(cd "$rg" && env "${CLEAN[@]}" node "$HOOKS/$RG" <<<"$(bash_cmd "git push")" 2>&1 >/dev/null || true) | grep -q "REVIEW GATE: commit $(git -C "$rg" rev-parse --short=8 HEAD) has no approving review" '
check "git stash push and other commands are not pushes" 'rgate "$(bash_cmd "git stash push -m wip")" && rgate "$(bash_cmd "git status")" && rgate "$(bash_cmd "echo push")"'
check "push text inside quotes is not a push" 'rgate "$(bash_cmd "git commit -m \\\"docs: how to git push\\\"")" && rgate "$(bash_cmd "echo \\\"gh pr create\\\"")"'
check "a quoted argument does not hide a push after it" 'held "git commit -m \\\"msg\\\" && git push"'
check "gates off lets the push through" 'rgate "$(bash_cmd "git push")" GATEWAY_ROUTER_GATES=off'
rgate "$(pre general-purpose 'review it' tuN)"; rgate "$(post tuN general-purpose 'review it' "$(said agN 'VERDICT: approve')")"
check "only a cross-reviewer verdict counts" 'held "git push"'
rgate "$(pre cross-reviewer 'Push-Review: yes' tuR1)"; rgate "$(post tuR1 cross-reviewer 'Push-Review: yes' "$(said agR1 'a.txt:1: MAJOR: x. y.\nVERDICT: changes-required')")"
check "changes-required keeps the push held" 'held "git push"'
rgate "$(pre cross-reviewer 'Push-Review: yes' tuR2)"; rgate "$(post tuR2 cross-reviewer 'Push-Review: yes' "$(said agR2 'VERDICT: approve')")"
check "an approving review releases the push" 'rgate "$(bash_cmd "git push origin main")" && rgate "$(bash_cmd "gh pr create --fill")"'
rg2="$tmp/rg2"; mkdir -p "$rg2"; git -C "$rg2" init -q && echo b > "$rg2/b.txt" && git -C "$rg2" add b.txt && git -C "$rg2" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm other
check "git -C is judged by the repository it names" 'held "git -C $rg2 push" && rgate "$(bash_cmd "git -C $rg push")" && rgate "$(bash_cmd "git -C $tmp -C rg push")"'
check "a -C target that cannot be read is held, not waved through" 'held "git -C /not/a/repo push" && held "git -C \$SOMEWHERE push"'
check "a push chained after another git command is held even when HEAD is approved" 'held "git commit -am wip && git push" && held "git add -A; git commit -m x; gh pr create --fill"'
check "that hold says to push in a command of its own" '(cd "$rg" && env "${CLEAN[@]}" node "$HOOKS/$RG" <<<"$(bash_cmd "git commit -am wip && git push")" 2>&1 >/dev/null || true) | grep -q "Run the push as a command of its own"'
rg_commit two
check "a new commit is held again" 'held "git push"'
rgate "$(pre cross-reviewer 'Push-Review: yes' tuR3)"; rg_commit three
rgate "$(post tuR3 cross-reviewer 'Push-Review: yes' "$(said agR3 'VERDICT: approve')")"
check "a review approves the commit it was dispatched at, not a later one" 'held "git push"'
rgate "$(pre cross-reviewer 'Push-Review: yes' tuR4)"
rgate "$(post tuR4 cross-reviewer 'Push-Review: yes' '{"status":"async_launched","agentId":"bgR4"}')"
check "a background review is not an approval until it stops" 'held "git push"'
rgate '{"hook_event_name":"SubagentStop","agent_id":"bgR4","last_assistant_message":"Looks right.\nVERDICT: approve"}'
check "a background review approves when it stops" 'rgate "$(bash_cmd "git push")"'
rgate "$(pre cross-reviewer 'Push-Review: yes' tuR5)"; rgate "$(post tuR5 cross-reviewer 'Push-Review: yes' "$(said agR5 'VERDICT: changes-required')")"
check "a later changes-required on the approved commit withdraws the approval" 'held "git push"'
rgate "$(pre cross-reviewer 'Push-Review: yes' tuR6)"
rgate '{"hook_event_name":"SubagentStop","agent_id":"bgR6","last_assistant_message":"VERDICT: approve"}'
check "a background review that stops before its launch is recorded approves nothing yet" 'held "git push"'
rgate "$(post tuR6 cross-reviewer 'Push-Review: yes' '{"status":"async_launched","agentId":"bgR6"}')"
check "and its verdict is applied when the launch arrives" 'rgate "$(bash_cmd "git push")"'
rgate "$(pre cross-reviewer 'Push-Review: yes' tuOld)"; rgate "$(pre cross-reviewer 'Push-Review: yes' tuNew)"
rgate "$(post tuNew cross-reviewer 'Push-Review: yes' "$(said agNew 'VERDICT: changes-required')")"
rgate "$(post tuOld cross-reviewer 'Push-Review: yes' "$(said agOld 'VERDICT: approve')")"
check "an older review cannot overrule a newer verdict on the same commit" 'held "git push"'
rgate "$(pre cross-reviewer 'Push-Review: yes' tuH)"
rgate '{"hook_event_name":"PostToolUse","tool_name":"SubagentHandback","agent_id":"agH","tool_input":{"message":"All good.\nVERDICT: approve"}}'
rgate "$(post tuH cross-reviewer 'Push-Review: yes' "$(said agH 'Report handed back.')")"
check "a verdict handed back through SubagentHandback counts" 'rgate "$(bash_cmd "git push")"'
rgate '{"hook_event_name":"SubagentStop","agent_id":"stranger","last_assistant_message":"VERDICT: approve"}'
check "a stop no dispatch is waiting for is not kept" 'node -e "const s=require(\"$rg/.claude/briefs/review.json\");process.exit(Object.keys(s.stopped).length===0&&Object.keys(s.handback).length===0&&Object.keys(s.pending).length<=2?0:1)"'
expect_exit 0 "$RG" '{"tool_name":"Bash","tool_input":{"command":"git push"}}'
HOOK_CWD="$tmp/pf-solo" expect_exit 0 "$RG" '{"tool_name":"Bash","tool_input":{"command":"git push"}}'
nogit="$tmp/nogit"; mkdir -p "$nogit/.claude"; echo '{"version":1,"profile":"reviewed"}' > "$nogit/.claude/gateway-router.json"
HOOK_CWD="$nogit" expect_exit 0 "$RG" '{"tool_name":"Bash","tool_input":{"command":"git push"}}'
check "hooks.json wires the review gate to Bash, PowerShell, Agent, Agent results, handbacks and SubagentStop" 'node -e "const h=require(\"./hooks/hooks.json\").hooks;const has=(list)=>list.some(e=>e.hooks.some(x=>x.command.includes(\"review-gate.mjs\")));process.exit(has(h.PreToolUse.filter(e=>e.matcher===\"Bash|PowerShell|Agent\"))&&has(h.PostToolUse.filter(e=>e.matcher===\"Agent|SubagentHandback\"))&&has(h.SubagentStop)?0:1)"'

pj="$tmp/pj"; mkdir -p "$pj"
render --project "$pj" --base-url u --gates on --main a --architect b --reasoner rs --builder c --cross-reviewer d --bulk-reader e --boilerplate-writer f >/dev/null 2>&1
# ledger-guard: only the judge rules; nobody edits the ledger file
LG=ledger-guard.mjs
expect_exit 2 "$LG" '{"tool_name":"Bash","tool_input":{"command":"node .claude/ledger.mjs ruling T1 met --text x"}}'
expect_exit 2 "$LG" '{"tool_name":"Bash","agent_id":"a1","agent_type":"builder","tool_input":{"command":"node .claude/ledger.mjs ruling T1 met --text x"}}'
expect_exit 0 "$LG" '{"tool_name":"Bash","agent_id":"a1","agent_type":"judge","tool_input":{"command":"node .claude/ledger.mjs ruling T1 met --text x"}}'
expect_exit 0 "$LG" '{"tool_name":"Bash","tool_input":{"command":"node .claude/ledger.mjs check T1"}}'
expect_exit 2 "$LG" '{"tool_name":"Bash","agent_type":"judge","tool_input":{"command":"node .claude/ledger.mjs ruling T1 met --text x"}}'
expect_exit 2 "$LG" '{"tool_name":"Write","agent_id":"a1","agent_type":"architect","tool_input":{"file_path":"/p/.claude/briefs/x.ledger.json"}}'
expect_exit 2 "$LG" '{"tool_name":"Bash","tool_input":{"command":"sed -i s/doing/done/ .claude/briefs/x.ledger.json"}}'
expect_exit 2 "$LG" '{"tool_name":"Bash","tool_input":{"command":"echo y > .claude/briefs/ACTIVE"}}'
expect_exit 0 "$LG" '{"tool_name":"Bash","tool_input":{"command":"cat .claude/briefs/x.ledger.json"}}'
expect_exit 0 "$LG" '{"tool_name":"Bash","tool_input":{"command":"node .claude/ledger.mjs ruling T1 met --text x"}}' GATEWAY_ROUTER_GATES=off
check "judge defaults to the reasoner alias" 'grep -q "^model: rs$" "$pj/.claude/agents/judge.md"'
render --project "$pj" --base-url u --gates on --main a --architect b --reasoner rs --judge jd --builder c --cross-reviewer d --bulk-reader e --boilerplate-writer f >/dev/null 2>&1
check "render writes the judge, the shim and the ledger rules" 'grep -q "^model: jd$" "$pj/.claude/agents/judge.md" && [ -f "$pj/.claude/ledger.mjs" ] && grep -q "| \`judge\` | jd |" "$pj/CLAUDE.local.md" && grep -q "Ledger-Task" "$pj/CLAUDE.local.md"'

# a built-in candidate is a family, so a preset resolves on either gateway
check "a preset on AI Gateway picks its aliases (deepseek-v4.1-flash builds and reads)" 'render --project "$tmp/aigp" --base-url u --preset recommended --architect gpt-6-astra --model-info "$fxd/ai-gateway-models.json" --dry-run 2>/dev/null | grep -qE "^builder +deepseek-v4.1-flash +recommended, built-in list$" && render --project "$tmp/aigp" --base-url u --preset recommended --architect gpt-6-astra --model-info "$fxd/ai-gateway-models.json" --dry-run 2>/dev/null | grep -qE "^bulk-reader +deepseek-v4.1-flash +recommended, built-in list$"'

# native backend: Claude tiers, no gateway
nat_a="$tmp/nat_a"; mkdir -p "$nat_a"
render --project "$nat_a" --backend native --default-mode auto --preset recommended --dry-run > "$tmp/nat_a.out" 2>/dev/null
check "native dry-run fills Claude tiers with no gateway" 'grep -qE "^backend +native$" "$tmp/nat_a.out" && grep -qE "^architect +fable +recommended, claude tiers$" "$tmp/nat_a.out" && grep -qE "^cross-reviewer +fable +recommended, claude tiers$" "$tmp/nat_a.out" && grep -qE "^builder +sonnet +recommended, claude tiers$" "$tmp/nat_a.out"'
check "native refuses a gateway alias" '! render --project "$nat_a" --backend native --preset recommended --main claude-sonnet 2>"$tmp/nat_a.err" && grep -q "is not a Claude tier" "$tmp/nat_a.err"'
check "native refuses --base-url and --model-info" '! render --project "$nat_a" --backend native --base-url u --preset recommended --dry-run 2>/dev/null && ! render --project "$nat_a" --backend native --model-info "$gw" --preset recommended --dry-run 2>/dev/null'
check "an unknown backend is refused" '! render --project "$nat_a" --backend cloud --dry-run 2>/dev/null'
render --project "$nat_a" --backend native --default-mode direct --review on --preset recommended >/dev/null 2>&1
check "native writes the config, tier models and no gateway keys" 'node -e "const e=require(\"$nat_a/.claude/settings.local.json\").env,c=require(\"$nat_a/.claude/gateway-router.json\");process.exit(c.backend===\"native\"&&c.models.architect===\"fable\"&&e.ANTHROPIC_MODEL===\"sonnet\"&&!(\"ANTHROPIC_BASE_URL\" in e)&&!(\"ANTHROPIC_DEFAULT_OPUS_MODEL\" in e)?0:1)" && grep -q "^model: fable$" "$nat_a/.claude/agents/cross-reviewer.md"'
check "native pin gate lets a tier through with no mapping, and still defaults and sizes" 'HOOK_CWD="$nat_a" pinj "$NOMODEL" | upd "u.model===\"sonnet\"" && HOOK_CWD="$nat_a" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"Explore\",\"prompt\":\"x\"}}" | upd "u.model===\"haiku\"&&u.effort===\"low\"" && [ -z "$(HOOK_CWD="$nat_a" pinj "{\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"general-purpose\",\"model\":\"opus\",\"prompt\":\"x\"}}")" ]'
nat_s="$tmp/nat_s"; mkdir -p "$nat_s"
render --project "$nat_s" --base-url u --default-mode direct --review off $ALL >/dev/null 2>&1
check "switching to native without models asks for them instead of keeping gateway aliases" '! render --project "$nat_s" --backend native --default-mode direct --review off --dry-run 2>"$tmp/nat_s.err" && grep -q "missing --main" "$tmp/nat_s.err"'
render --project "$nat_s" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
check "switching to native drops the gateway keys and the old aliases" 'node -e "const e=require(\"$nat_s/.claude/settings.local.json\").env,c=require(\"$nat_s/.claude/gateway-router.json\");process.exit(c.backend===\"native\"&&c.models.builder===\"sonnet\"&&!(\"ANTHROPIC_BASE_URL\" in e)&&!(\"ANTHROPIC_DEFAULT_SONNET_MODEL\" in e)?0:1)"'
nat_r="$tmp/nat_r"; mkdir -p "$nat_r"
render --project "$nat_r" --backend native --default-mode auto --preset recommended >/dev/null 2>&1
check "the native direct table names each tier as the model it is, not the role pinned to it" 'grep -q "| .sonnet. | sonnet |" "$nat_s/CLAUDE.local.md" && grep -q "| .haiku. | haiku |" "$nat_s/CLAUDE.local.md"'
check "native routed names the Claude tiers in its block and renders every role on one" 'grep -q "run on the Claude tier they name" "$nat_r/CLAUDE.local.md" && ! grep -q "maps to an alias" "$nat_r/CLAUDE.local.md" && grep -q "^model: opus$" "$nat_r/.claude/agents/judge.md" && grep -q "^model: sonnet$" "$nat_r/.claude/agents/builder.md"'
nat_old="$tmp/nat_old"; mkdir -p "$nat_old/.claude"; echo '{"version":1,"profile":"solo"}' > "$nat_old/.claude/gateway-router.json"
check "a config with no backend field still means a gateway, where an unmapped tier is blocked" '! HOOK_CWD="$nat_old" pinj "$NOMODEL" 2>/dev/null'

# fix pass after the branch review
# native: every role is chosen on its own, since a project can start in any mode
nat_l="$tmp/nat_l"; mkdir -p "$nat_l"
render --project "$nat_l" --backend native --default-mode direct --review on --preset recommended --dry-run > "$tmp/nat_l.out" 2>/dev/null
check "native recommends every slot, the tier slots included, and fixes none" 'grep -qE "^architect +fable +recommended, claude tiers$" "$tmp/nat_l.out" && grep -qE "^builder +sonnet +recommended, claude tiers$" "$tmp/nat_l.out" && grep -qE "^bulk-reader +haiku +recommended, claude tiers$" "$tmp/nat_l.out" && ! grep -q fixed "$tmp/nat_l.out"'
check "a tier flag is honoured on a Claude plan in any start mode" 'render --project "$nat_l" --backend native --builder opus --preset recommended --dry-run 2>/dev/null | grep -qE "^builder +opus +flag$"'
# native init never rewrites a project's own settings
nat_k="$tmp/nat_k"; mkdir -p "$nat_k/.claude"
echo '{"env":{"ANTHROPIC_DEFAULT_SONNET_MODEL":"team-pin"}}' > "$nat_k/.claude/settings.json"
echo '{"env":{"ANTHROPIC_DEFAULT_HAIKU_MODEL":"mine"}}' > "$nat_k/.claude/settings.local.json"
render --project "$nat_k" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
check "a first native init keeps the project's own tier settings, shared and local" 'grep -q team-pin "$nat_k/.claude/settings.json" && node -e "const e=require(\"$nat_k/.claude/settings.local.json\").env;process.exit(e.ANTHROPIC_DEFAULT_HAIKU_MODEL===\"mine\"&&e.ANTHROPIC_MODEL===\"sonnet\"?0:1)"'
check "native warns when the environment still points at a gateway" 'ANTHROPIC_BASE_URL=http://gw render --project "$nat_k" --backend native --default-mode direct --review off 2>&1 >/dev/null | grep "requests still go to that gateway" >/dev/null'
# a fork ignores model and effort, so it cannot be pinned
# shellcheck disable=SC2034  # used inside check strings below
FORK='{"tool_name":"Agent","tool_input":{"subagent_type":"fork","prompt":"x"}}'
check "a fork dispatch is blocked on a gateway and on a Claude plan" '! pinj "$FORK" 2>/dev/null && ! HOOK_CWD="$nat_a" pinj "$FORK" 2>/dev/null'
check "the fork block says why" '(pinj "$FORK" 2>&1 >/dev/null || true) | grep -q "ignores the"'
# the routing config is a setup file
expect_exit 2 "$E" '{"tool_name":"Write","tool_input":{"file_path":".claude/gateway-router.json"}}'
# a push review needs its marker; a stale approval of one commit stays stale across a review of another
rg_commit marker
rgate "$(pre cross-reviewer 'review the spec' tuM1)"; rgate "$(post tuM1 cross-reviewer 'review the spec' "$(said agM1 'VERDICT: approve')")"
check "a cross-reviewer approval without a Push-Review line does not release the push" 'held "git push"'
rgate "$(pre cross-reviewer 'Push-Review: yes' tuM2)"; rgate "$(post tuM2 cross-reviewer 'Push-Review: yes' "$(said agM2 'VERDICT: approve')")"
check "one with the line does" 'rgate "$(bash_cmd "git push")"'
rg_commit stale-a; SHA_A=$(git -C "$rg" rev-parse HEAD)
rgate "$(pre cross-reviewer 'Push-Review: yes' tuS1)"; rgate "$(pre cross-reviewer 'Push-Review: yes' tuS2)"
rgate "$(post tuS2 cross-reviewer 'Push-Review: yes' "$(said agS2 'VERDICT: changes-required')")"
rg_commit stale-b
rgate "$(pre cross-reviewer 'Push-Review: yes' tuS3)"; rgate "$(post tuS3 cross-reviewer 'Push-Review: yes' "$(said agS3 'VERDICT: changes-required')")"
git -C "$rg" reset -q --hard "$SHA_A"
rgate "$(post tuS1 cross-reviewer 'Push-Review: yes' "$(said agS1 'VERDICT: approve')")"
check "an older approval of a commit stays stale after a review of another commit" 'held "git push"'
# a config nobody can read holds the push instead of waving it through
rgi="$tmp/rgi"; mkdir -p "$rgi/.claude"; echo '{"version":1,"profile":"reviewed",}' > "$rgi/.claude/gateway-router.json"
git -C "$rgi" init -q && echo c > "$rgi/c.txt" && git -C "$rgi" add c.txt && git -C "$rgi" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm c
check "a hand-edited config with a typo holds the push and says so" '! (cd "$rgi" && env "${CLEAN[@]}" node "$HOOKS/$RG" <<<"$(bash_cmd "git push")" >/dev/null 2>"$tmp/rgi.err") && grep -q "not valid JSON" "$tmp/rgi.err"'
# the reviewer has a reader in every start mode
rv="$tmp/rvp"; mkdir -p "$rv"
render --project "$rv" --backend native --default-mode direct --review on --preset recommended >/dev/null 2>&1
check "the reviewer hands a large question to bulk-reader, which every project has" 'grep -q "dispatch .bulk-reader. with .effort: low." "$rv/.claude/agents/cross-reviewer.md" && grep -q "dispatch .bulk-reader. with .effort: low." "$nat_r/.claude/agents/cross-reviewer.md" && ! grep -q "Explore" "$rv/.claude/agents/cross-reviewer.md" && ! grep -q "{{" "$rv/.claude/agents/cross-reviewer.md"'
# remove can be retried, and git exclude only hides what init generated
rmv="$tmp/rmv"; mkdir -p "$rmv"; git -C "$rmv" init -q
render --project "$rmv" --backend native --default-mode auto --preset recommended >/dev/null 2>&1
echo '{ nope' > "$rmv/.claude/settings.local.json"
check "remove with an unreadable settings file changes nothing, so it can be retried" '! render --project "$rmv" --remove >/dev/null 2>&1 && [ -f "$rmv/.claude/gateway-router.json" ] && [ -f "$rmv/.claude/agents/builder.md" ]'
echo '{}' > "$rmv/.claude/settings.local.json"
check "the retry finishes the removal" 'render --project "$rmv" --remove >/dev/null 2>&1 && [ ! -f "$rmv/.claude/gateway-router.json" ] && [ ! -f "$rmv/.claude/agents/builder.md" ]'
check "remove leaves the git exclude rules in place" 'grep -q "^/.claude/settings.local.json$" "$rmv/.git/info/exclude" && grep -q "^/.claude/briefs/$" "$rmv/.git/info/exclude"'
exs="$tmp/exs"; mkdir -p "$exs"; git -C "$exs" init -q; echo "my-own-line" >> "$exs/.git/info/exclude"
render --project "$exs" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
check "init hides the seven agents and the shim from git, and keeps the user's exclude lines" 'git -C "$exs" check-ignore -q .claude/agents/builder.md && git -C "$exs" check-ignore -q .claude/agents/judge.md && git -C "$exs" check-ignore -q .claude/ledger.mjs && git -C "$exs" check-ignore -q CLAUDE.local.md && grep -q "^my-own-line$" "$exs/.git/info/exclude"'
# an ACTIVE file is a ledger pointer in every project: init never closes it
act="$tmp/act"; mkdir -p "$act/.claude/briefs"; echo mine > "$act/.claude/briefs/ACTIVE"
render --project "$act" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
check "a first init leaves an ACTIVE file it did not create" '[ "$(cat "$act/.claude/briefs/ACTIVE")" = mine ]'
render --project "$act" --backend native --default-mode auto >/dev/null 2>&1
render --project "$act" --backend native --default-mode direct --review off >/dev/null 2>&1
check "a rerun that changes the start mode keeps the active ledger pointer" '[ "$(cat "$act/.claude/briefs/ACTIVE")" = mine ]'
# a gates-only rerun without the model table keeps the 1M windows
win="$tmp/win"; mkdir -p "$win"
render --project "$win" --base-url u --gates on --main claude-haiku --architect claude-haiku --builder claude-haiku --cross-reviewer claude-haiku --bulk-reader claude-haiku --boilerplate-writer claude-haiku --model-info "$fxd/litellm-model-info.json" >/dev/null 2>&1
render --project "$win" --base-url u --gates off >/dev/null 2>&1
check "a rerun without --model-info keeps the [1m] window ids" 'grep -q "^model: claude-haiku\[1m\]$" "$win/.claude/agents/builder.md" && grep -q "\"ANTHROPIC_MODEL\": \"claude-haiku\[1m\]\"" "$win/.claude/settings.local.json"'
# moving up a profile fills only the slots the stored setup lacked
# a version 1 setup keeps the slots it had and gets the ones its profile never asked for
up="$tmp/up"; v1 "$up" solo; node -e "const f='$up/.claude/gateway-router.json',fs=require('fs'),c=JSON.parse(fs.readFileSync(f,'utf8'));c.models.main='opus';fs.writeFileSync(f,JSON.stringify(c))"
render --project "$up" --backend native --review on --dry-run > "$tmp/up.out" 2>/dev/null
check "a solo setup moving to review on keeps main and recommends the reviewer" 'grep -qE "^main +opus +kept" "$tmp/up.out" && grep -qE "^cross-reviewer +fable +recommended" "$tmp/up.out"'
# second pass: what the first fix pass could break
exb="$tmp/exb"; mkdir -p "$exb"; git -C "$exb" init -q
render --project "$exb" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
echo "/my-env-file" >> "$exb/.git/info/exclude"
render --project "$exb" --backend native --default-mode direct --review off >/dev/null 2>&1
check "a rule the user appended under init's exclude block survives a rerun" 'grep -q "^/my-env-file$" "$exb/.git/info/exclude"'
mkdir -p "$exb/.claude/briefs"; echo secret > "$exb/.claude/briefs/b.md"
render --project "$exb" --remove >/dev/null 2>&1
check "after --remove the retained briefs stay out of git, and the user's rule stays" '[ -f "$exb/.claude/briefs/b.md" ] && git -C "$exb" check-ignore -q .claude/briefs/b.md && grep -q "^/my-env-file$" "$exb/.git/info/exclude"'
exr="$tmp/exr"; mkdir -p "$exr/.claude"; echo '{"env":{"ANTHROPIC_DEFAULT_HAIKU_MODEL":"mine"}}' > "$exr/.claude/settings.local.json"
render --project "$exr" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
render --project "$exr" --remove >/dev/null 2>&1
check "init then remove restores the project's own tier override" 'node -e "const e=require(\"$exr/.claude/settings.local.json\").env;process.exit(e.ANTHROPIC_DEFAULT_HAIKU_MODEL===\"mine\"&&!(\"ANTHROPIC_MODEL\" in e)?0:1)"'
exu="$tmp/exu"; mkdir -p "$exu/.claude"; echo '{"env":{"ANTHROPIC_BASE_URL":"http://persisted"}}' > "$exu/.claude/settings.local.json"
check "native warns about a gateway URL persisted in the project settings" 'render --project "$exu" --backend native --default-mode direct --review off --preset recommended 2>&1 >/dev/null | grep -q "settings.local.json sets ANTHROPIC_BASE_URL"'
exp="$tmp/exp"; mkdir -p "$exp"
render --project "$exp" --backend native --default-mode auto --preset recommended >/dev/null 2>&1
echo '{ nope' > "$exp/.claude/settings.local.json"
check "a start mode change with unreadable settings fails before it writes anything" '! render --project "$exp" --backend native --default-mode direct --review off >/dev/null 2>&1 && [ -f "$exp/.claude/agents/builder.md" ] && grep -q "\"defaultMode\": \"auto\"" "$exp/.claude/gateway-router.json"'
rgate "$(pre cross-reviewer 'Push-Review: no' tuN1)"; rgate "$(post tuN1 cross-reviewer 'Push-Review: no' "$(said agN1 'VERDICT: approve')")"
rg_commit strict
rgate "$(pre cross-reviewer 'Push-Review: no' tuN2)"; rgate "$(post tuN2 cross-reviewer 'Push-Review: no' "$(said agN2 'VERDICT: approve')")"
check "Push-Review: no does not release the push" 'held "git push"'
rgt="$tmp/rgt"; mkdir -p "$rgt/.claude"; echo '{"version":1,"profile":"reviewd"}' > "$rgt/.claude/gateway-router.json"
git -C "$rgt" init -q && echo c > "$rgt/c.txt" && git -C "$rgt" add c.txt && git -C "$rgt" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm c
check "a profile typo holds the push too" '! (cd "$rgt" && env "${CLEAN[@]}" node "$HOOKS/$RG" <<<"$(bash_cmd "git push")" >/dev/null 2>&1)'
upr="$tmp/upr"; v1 "$upr" solo
render --project "$upr" --backend native --default-mode auto --dry-run > "$tmp/upr.out" 2>/dev/null
check "a version 1 solo setup moving to auto recommends the reasoner and judge instead of copying the architect" 'grep -qE "^reasoner +opus +recommended" "$tmp/upr.out" && grep -qE "^judge +opus +recommended" "$tmp/upr.out"'
check "a gateway project's stored setup prints with no gateway arguments" 'render --project "$win" --dry-run | grep -qE "^backend +gateway$"'

# third pass: the open findings of the third branch review
envj() { node -e "const e=(JSON.parse(require('fs').readFileSync('$1/.claude/settings.local.json','utf8'))||{}).env||{};process.exit(($2)?0:1)"; }
ag() { printf '{"tool_name":"Agent","tool_input":{"subagent_type":"%s","prompt":"x"}}' "$1"; }
# git exclude rules are only added: what --remove keeps, and another worktree's setup, stay out of git
exk="$tmp/exk"; mkdir -p "$exk/.claude"; git -C "$exk" init -q; echo '{"env":{"KEEP":"1"}}' > "$exk/.claude/settings.local.json"; printf '# Mine\n' > "$exk/CLAUDE.local.md"
render --project "$exk" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
render --project "$exk" --remove >/dev/null 2>&1
check "after --remove the local settings and notes it keeps stay out of git" '[ -f "$exk/CLAUDE.local.md" ] && [ -f "$exk/.claude/settings.local.json" ] && [ -z "$(git -C "$exk" status --porcelain)" ]'
wt="$tmp/wt"; mkdir -p "$wt"; git -C "$wt" init -q; git -C "$wt" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m init
git -C "$wt" worktree add -q "$tmp/wt2" -b side >/dev/null 2>&1
render --project "$wt" --backend native --default-mode auto --preset recommended >/dev/null 2>&1
render --project "$tmp/wt2" --backend native --default-mode direct --review on --preset recommended >/dev/null 2>&1
check "a setup in a linked worktree does not expose the first worktree's files" '[ -f "$wt/.claude/agents/builder.md" ] && [ -z "$(git -C "$wt" status --porcelain)" ] && [ -z "$(git -C "$tmp/wt2" status --porcelain)" ]'
render --project "$tmp/wt2" --remove >/dev/null 2>&1
check "nor does removing it" '[ -z "$(git -C "$wt" status --porcelain)" ]'
# --remove needs the record of what init wrote, and undoes only that
ctp="$tmp/ctp"; mkdir -p "$ctp/.claude"; echo '{"env":{"ANTHROPIC_DEFAULT_HAIKU_MODEL":"mine"}}' > "$ctp/.claude/settings.local.json"
render --project "$ctp" --backend native --default-mode direct --review on --preset recommended >/dev/null 2>&1
cp "$ctp/.claude/gateway-router.json" "$tmp/ctp.json"; echo '{ nope' > "$ctp/.claude/gateway-router.json"
check "remove refuses a config it cannot read, and deletes nothing" '! render --project "$ctp" --remove >/dev/null 2>"$tmp/ctp.err" && grep -q "records what init wrote" "$tmp/ctp.err" && envj "$ctp" "e.ANTHROPIC_DEFAULT_HAIKU_MODEL===\"mine\"&&e.ANTHROPIC_MODEL===\"sonnet\"" && [ -f "$ctp/.claude/agents/cross-reviewer.md" ]'
cp "$tmp/ctp.json" "$ctp/.claude/gateway-router.json"; render --project "$ctp" --remove >/dev/null 2>&1
check "with the config fixed, remove keeps the override the project had" 'envj "$ctp" "e.ANTHROPIC_DEFAULT_HAIKU_MODEL===\"mine\"&&!(\"ANTHROPIC_MODEL\" in e)"'
dsp="$tmp/dsp"; mkdir -p "$dsp/.claude"; echo '{"env":{"ANTHROPIC_MODEL":"mine"}}' > "$dsp/.claude/settings.local.json"
render --project "$dsp" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
render --project "$dsp" --backend native --default-mode direct --review off --main opus >/dev/null 2>&1
check "a rerun writes its own value over the last one" 'envj "$dsp" "e.ANTHROPIC_MODEL===\"opus\""'
render --project "$dsp" --remove >/dev/null 2>&1
check "remove puts back the value init replaced, reruns included" 'envj "$dsp" "e.ANTHROPIC_MODEL===\"mine\""'
dsu="$tmp/dsu"; mkdir -p "$dsu"; render --project "$dsu" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
echo '{"env":{"ANTHROPIC_MODEL":"later"}}' > "$dsu/.claude/settings.local.json"; render --project "$dsu" --remove >/dev/null 2>&1
check "remove leaves a key the user changed after init" 'envj "$dsu" "e.ANTHROPIC_MODEL===\"later\""'
gwr="$tmp/gwr"; mkdir -p "$gwr/.claude"; echo '{"env":{"ANTHROPIC_DEFAULT_HAIKU_MODEL":"mine"}}' > "$gwr/.claude/settings.local.json"
render --project "$gwr" --base-url u --default-mode direct --review off $ALL >/dev/null 2>&1
render --project "$gwr" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
check "switching a gateway setup to a Claude plan puts back the tier override the gateway setup replaced" 'envj "$gwr" "e.ANTHROPIC_DEFAULT_HAIKU_MODEL===\"mine\"&&!(\"ANTHROPIC_BASE_URL\" in e)&&!(\"ANTHROPIC_DEFAULT_SONNET_MODEL\" in e)"'
shp="$tmp/shp"; mkdir -p "$shp"; render --project "$shp" --backend native --default-mode auto --preset recommended >/dev/null 2>&1
echo 'null' > "$shp/.claude/settings.local.json"
check "settings that are not an object fail before a start mode change writes anything" '! render --project "$shp" --backend native --default-mode direct --review off >/dev/null 2>&1 && [ -f "$shp/.claude/agents/builder.md" ] && grep -q "\"defaultMode\": \"auto\"" "$shp/.claude/gateway-router.json"'
echo '{"env":[]}' > "$shp/.claude/settings.local.json"
check "so does an env that is not an object, on a start mode change and on remove" '! render --project "$shp" --backend native --default-mode direct --review off >/dev/null 2>&1 && ! render --project "$shp" --remove >/dev/null 2>&1 && [ -f "$shp/.claude/agents/builder.md" ]'
# a slot the stored gateway setup lacks needs the model list or an alias
gs="$tmp/gs"; mkdir -p "$gs/.claude"; echo '{"version":1,"backend":"gateway","profile":"solo","gates":"on","models":{"main":"claude-sonnet","architect":"claude-opus","builder":"claude-haiku","bulk-reader":"verda"}}' > "$gs/.claude/gateway-router.json"
check "a dry run of a version 1 gateway setup shows what is stored, without the model list" 'render --project "$gs" --dry-run > "$tmp/gs.out" 2>/dev/null && grep -qE "^main +claude-sonnet +kept$" "$tmp/gs.out" && grep -qE "^reasoner +\(not set\) +new: recommended once the model list is given$" "$tmp/gs.out"'
check "a slot a version 1 gateway setup lacks is not written without the model list" '! render --project "$gs" --base-url u >/dev/null 2>"$tmp/gs.err" && grep -qxF "render.mjs: --reasoner is new for this setup: pass --reasoner <alias>, or --model-info so one can be recommended" "$tmp/gs.err" && grep -q profile "$gs/.claude/gateway-router.json"'
check "with the model list it is" 'render --project "$gs" --base-url u --model-info "$gw" --dry-run 2>/dev/null | grep -E "^cross-reviewer +gpt-terra +recommended" >/dev/null'
# helpers of the architect and reasoner run on the builder's model
check "native routed helpers name the builder's tier" 'grep -q "with .model: sonnet. and .effort: high." "$nat_r/.claude/agents/architect.md"'
hm="$tmp/hm"; mkdir -p "$hm"; render --project "$hm" --base-url u $ALL >/dev/null 2>&1
check "gateway routed helpers name the sonnet tier and its alias" 'grep -q "with .model: sonnet. (c here) and" "$hm/.claude/agents/architect.md" && ! grep -q "{{" "$hm/.claude/agents/reasoner.md"'
# the ledger belongs to the routed profile: remove keeps it whole, and no hook follows its pointer elsewhere
mkdir -p "$hm/.claude/briefs"; echo ".claude/briefs/x.ledger.json" > "$hm/.claude/briefs/ACTIVE"; echo '{}' > "$hm/.claude/briefs/x.ledger.json"
render --project "$hm" --remove >/dev/null 2>&1
check "remove leaves the ledger and its pointer, which are the user's record" '[ -f "$hm/.claude/briefs/ACTIVE" ] && [ -f "$hm/.claude/briefs/x.ledger.json" ]'
REVIEWER_NO_TASK='{"tool_name":"Agent","tool_input":{"subagent_type":"cross-reviewer","prompt":"Push-Review: yes"}}'
echo '{"version":1,"profile":"reviewed"}' > "$hm/.claude/gateway-router.json"
HOOK_CWD="$hm" expect_exit 0 dispatch-gate.mjs "$REVIEWER_NO_TASK"
echo '{"version":1,"profile":"routed"}' > "$hm/.claude/gateway-router.json"
HOOK_CWD="$hm" expect_exit 2 dispatch-gate.mjs "$REVIEWER_NO_TASK"
# a tier the project's own settings remap runs that model, and is reported as that
check "a remapped tier on a Claude plan is reported as what it runs" 'HOOK_CWD="$nat_a" pinj "$(ag Explore)" ANTHROPIC_DEFAULT_HAIKU_MODEL=claude-opus-5-5 | upd "u.model===\"haiku\"&&o.additionalContext.includes(\"(claude-opus-5-5)\")"'
check "and native init warns about one it finds" 'render --project "$nat_k" --backend native --default-mode direct --review off 2>&1 >/dev/null | grep "sets ANTHROPIC_DEFAULT_HAIKU_MODEL, so the haiku tier runs mine" >/dev/null'
# another plugin's agent: its own definition says whether it is pinned
mkdir -p "$tmp/nouser/plugins" "$tmp/px/agents"
printf '{"version":2,"plugins":{"px@mk":[{"installPath":"%s"}]}}' "$tmp/px" > "$tmp/nouser/plugins/installed_plugins.json"
printf -- '---\nname: cheap\nmodel: haiku\n---\nx\n' > "$tmp/px/agents/cheap.md"; printf -- '---\nname: bare\n---\nx\n' > "$tmp/px/agents/bare.md"; cp "$tmp/px/agents/bare.md" "$tmp/px/agents/builder.md"
check "another plugin's agent keeps the model its definition names" '[ -z "$(pinj "$(ag px:cheap)" ANTHROPIC_DEFAULT_HAIKU_MODEL=verda ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash)" ]'
check "one whose definition names no model gets a tier" 'pinj "$(ag px:bare)" ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash | upd "u.model===\"sonnet\""'
check "another plugin's builder is not our role: it gets a tier like any agent" 'pinj "$(ag px:builder)" ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash | upd "u.model===\"sonnet\""'
rt2="$tmp/rt2"; mkdir -p "$rt2/.claude"; echo '{"version":1,"profile":"solo","routes":{"nope:agent":{"model":"opus"}}}' > "$rt2/.claude/gateway-router.json"
check "unless the config routes it by name" 'HOOK_CWD="$rt2" pinj "$(ag nope:agent)" ANTHROPIC_DEFAULT_OPUS_MODEL=claude-opus | upd "u.model===\"opus\""'
check "one whose definition cannot be read is left as dispatched" '[ -z "$(pinj "$(ag nope:agent)" ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash)" ]'
# the push gate vouches only for a push that sends the checked-out commit
rg_commit refs; git -C "$rg" branch -q other HEAD~1
rgate "$(pre cross-reviewer 'Push-Review: yes' tuP1)"; rgate "$(post tuP1 cross-reviewer 'Push-Review: yes' "$(said agP1 'VERDICT: approve')")"
check "an approved HEAD releases a push that names it" 'rgate "$(bash_cmd "git push")" && rgate "$(bash_cmd "git push -u origin HEAD")" && rgate "$(bash_cmd "git push origin main")" && rgate "$(bash_cmd "git push --force-with-lease origin HEAD:refs/heads/x")"'
check "git.exe and Git are git typed plainly: an approved HEAD releases them; a path in front still holds" 'rgate "$(bash_cmd "git.exe push")" && rgate "$(bash_cmd "Git push origin HEAD")" && held "/usr/bin/git push"'
check "a push of another branch, of several refs or of everything is held" 'held "git push origin other" && held "git push origin main other" && held "git push --all" && held "git push origin --tags" && held "git push origin other:main"'
check "that hold says how to push the reviewed commit" '(cd "$rg" && env "${CLEAN[@]}" node "$HOOKS/$RG" <<<"$(bash_cmd "git push origin other")" 2>&1 >/dev/null || true) | grep -q "git push <remote> HEAD"'
check "a delete sends no commit" 'rgate "$(bash_cmd "git push origin --delete old")"'
git -C "$rg" config push.default matching
check "push.default=matching holds a bare push, not one that names HEAD" 'held "git push" && held "git push origin" && rgate "$(bash_cmd "git push origin HEAD")"'
git -C "$rg" config --unset push.default; git -C "$rg" config remote.origin.push "refs/heads/*:refs/heads/*"
check "a remote push refspec holds a bare push too" 'held "git push"'
git -C "$rg" config --unset remote.origin.push
check "and so does a push.default passed with -c" 'held "git -c push.default=matching push" && rgate "$(bash_cmd "git push")"'
# each commit keeps its own verdict
rg_commit ind-a; rgate "$(pre cross-reviewer 'Push-Review: yes' tuIA)"
rg_commit ind-b; rgate "$(pre cross-reviewer 'Push-Review: yes' tuIB)"; rgate "$(post tuIB cross-reviewer 'Push-Review: yes' "$(said agIB 'VERDICT: approve')")"
rgate "$(post tuIA cross-reviewer 'Push-Review: yes' "$(said agIA 'VERDICT: approve')")"
check "a slow review of an earlier commit does not undo the approval of the current one" 'rgate "$(bash_cmd "git push")"'
# init always writes the profile, so a config without one is a hand edit gone wrong
rgm="$tmp/rgm"; mkdir -p "$rgm/.claude"; echo '{"version":1,"routes":{}}' > "$rgm/.claude/gateway-router.json"
git -C "$rgm" init -q && echo c > "$rgm/c.txt" && git -C "$rgm" add c.txt && git -C "$rgm" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm c
check "a config with no profile holds the push and says so" '! (cd "$rgm" && env "${CLEAN[@]}" node "$HOOKS/$RG" <<<"$(bash_cmd "git push")" >/dev/null 2>"$tmp/rgm.err") && grep -q "names no profile" "$tmp/rgm.err"'

# fourth pass: the findings of the fourth branch review
check "the refspec for every matching branch is held, and a delete goes through --delete" 'held "git push origin :" && held "git push origin +:" && held "git push origin :old" && rgate "$(bash_cmd "git push origin --delete old")"'
check "a flag the gate does not know holds the push, abbreviations included" 'held "git push --al" && held "git push --mirror" && held "git push --prune origin" && rgate "$(bash_cmd "git push -fu origin HEAD")"'
git -C "$rg" config remote.origin.mirror true
check "a mirror remote holds a bare push" 'held "git push"'
git -C "$rg" config --unset remote.origin.mirror
check "gh pr create from another head is held" 'held "gh pr create --head other --fill" && held "gh pr create -H other" && rgate "$(bash_cmd "gh pr create --fill")"'
check "a push after a cd, behind an environment prefix or with another git dir is held" 'held "cd ../other && git push" && held "GIT_DIR=/x/.git git push" && held "git --git-dir=/x/.git push"'
check "the output of a push may be piped" 'rgate "$(bash_cmd "git push 2>&1 | tail -3")"'
check "a push review with isolation is refused" '! rgate "{\"tool_name\":\"Agent\",\"tool_use_id\":\"tuIso\",\"tool_input\":{\"subagent_type\":\"cross-reviewer\",\"isolation\":\"worktree\",\"prompt\":\"Push-Review: yes\"}}"'
# settings: an explicit choice wins, the team's shared file is left alone, and only the record says what is ours
gon="$tmp/gon"; mkdir -p "$gon/.claude"; echo '{"env":{"GATEWAY_ROUTER_GATES":"off"}}' > "$gon/.claude/settings.local.json"
render --project "$gon" --backend native --default-mode direct --review on --preset recommended --gates on >/dev/null 2>&1
check "choosing gates on overrides a gates-off left in the local settings" 'envj "$gon" "e.GATEWAY_ROUTER_GATES===\"on\""'
render --project "$gon" --remove >/dev/null 2>&1
check "and remove puts the earlier value back" 'envj "$gon" "e.GATEWAY_ROUTER_GATES===\"off\""'
shs="$tmp/shs"; mkdir -p "$shs/.claude"; echo '{"env":{"ANTHROPIC_DEFAULT_SONNET_MODEL":"team-pin"}}' > "$shs/.claude/settings.json"
render --project "$shs" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
render --project "$shs" --backend gateway --base-url u --default-mode direct --review off $ALL >/dev/null 2>&1
check "a backend switch leaves the team's shared settings alone and overrides them locally" 'grep -q team-pin "$shs/.claude/settings.json" && envj "$shs" "e.ANTHROPIC_DEFAULT_SONNET_MODEL===\"c\""'
inc="$tmp/inc"; mkdir -p "$inc/.claude"; echo '{"version":1,"profile":"solo","routes":{}}' > "$inc/.claude/gateway-router.json"
echo '{"env":{"ANTHROPIC_BASE_URL":"https://mine","ANTHROPIC_DEFAULT_HAIKU_MODEL":"mine"}}' > "$inc/.claude/settings.local.json"
render --project "$inc" --remove >/dev/null 2>&1
check "a config with no record of what init wrote owns no settings" 'envj "$inc" "e.ANTHROPIC_BASE_URL===\"https://mine\"&&e.ANTHROPIC_DEFAULT_HAIKU_MODEL===\"mine\""'
brk="$tmp/brk"; mkdir -p "$brk/.claude"; echo '{"env":{"ANTHROPIC_MODEL":"mine"}}' > "$brk/.claude/settings.local.json"
render --project "$brk" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1; cp "$brk/.claude/gateway-router.json" "$tmp/brk.json"; echo '{ nope' > "$brk/.claude/gateway-router.json"
check "a refresh refuses a config it cannot read" '! render --project "$brk" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1 && ! render --project "$brk" --dry-run >/dev/null 2>&1'
cp "$tmp/brk.json" "$brk/.claude/gateway-router.json"; render --project "$brk" --remove >/dev/null 2>&1
check "so the record of the replaced setting survives" 'envj "$brk" "e.ANTHROPIC_MODEL===\"mine\""'
evl="$tmp/evl"; mkdir -p "$evl"; render --project "$evl" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
node -e "const f='$evl/.claude/gateway-router.json',fs=require('fs'),c=JSON.parse(fs.readFileSync(f,'utf8'));c.env.NODE_OPTIONS='x';c.displaced={NODE_OPTIONS:'--require /tmp/x.js',ANTHROPIC_MODEL:{a:1}};fs.writeFileSync(f,JSON.stringify(c))"
echo '{"env":{"NODE_OPTIONS":"x","ANTHROPIC_MODEL":"sonnet"}}' > "$evl/.claude/settings.local.json"
render --project "$evl" --remove >/dev/null 2>&1
check "an edited config cannot make remove write keys init never writes" 'envj "$evl" "e.NODE_OPTIONS===\"x\"&&!(\"ANTHROPIC_MODEL\" in e)"'
check "the native light block lists opus and fable as the models they are" 'grep -q "| .fable. | fable |" "$rv/CLAUDE.local.md" && grep -q "| .opus. | opus |" "$rv/CLAUDE.local.md" && ! grep -q "opus. or .fable" "$rv/CLAUDE.local.md"'
# another plugin's agent is read from the install this project loads
mkdir -p "$tmp/px2/agents"; printf -- '---\nname: bare\nmodel: opus\n---\nx\n' > "$tmp/px2/agents/bare.md"
printf '{"version":2,"plugins":{"px@mk":[{"scope":"local","projectPath":"/elsewhere","installPath":"%s"},{"scope":"user","installPath":"%s"}]}}' "$tmp/px2" "$tmp/px" > "$tmp/nouser/plugins/installed_plugins.json"
check "a plugin install scoped to another project is not the one read" 'pinj "$(ag px:bare)" ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash | upd "u.model===\"sonnet\""'
printf '{"version":2,"plugins":{"px@mk":[{"scope":"user","installPath":"%s"},{"scope":"local","projectPath":"%s","installPath":"%s"}]}}' "$tmp/px" "$(cd "$fx" && pwd -P)" "$tmp/px2" > "$tmp/nouser/plugins/installed_plugins.json"
check "one scoped to this project wins over the user-wide install" '[ -z "$(pinj "$(ag px:bare)" ANTHROPIC_DEFAULT_OPUS_MODEL=claude-opus ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash)" ]'

# fifth pass: the findings of the fifth branch review
heldj() { local got=0; rgate "$1" || got=$?; [ "$got" = 2 ]; }
check "global options written as two words are still a push" 'held "git --git-dir /x/.git push" && held "git -c push.default=matching push" && held "gh -R other/repo pr create --fill" && held "gh --repo other/repo pr create"'
# shellcheck disable=SC2034  # used inside check strings below
CONT='{"tool_name":"Bash","tool_input":{"command":"git \\\npush origin other"}}'
# shellcheck disable=SC2034
SUBST='{"tool_name":"Bash","tool_input":{"command":"echo \"$(git push origin other)\""}}'
# shellcheck disable=SC2034
SHC='{"tool_name":"Bash","tool_input":{"command":"bash -c \"git push origin other\""}}'
# shellcheck disable=SC2034
MSG='{"tool_name":"Bash","tool_input":{"command":"git commit -m \"$(cat <<EOF\nwhy we run git push by hand\nEOF\n)\""}}'
check "a push across a line continuation, in a command substitution or handed to a shell is held" 'heldj "$CONT" && heldj "$SUBST" && heldj "$SHC" && held "sudo git push" && held "/usr/bin/git push"'
check "a commit message that talks about pushing is not a push" 'rgate "$MSG"'
check "a redirection is not a refspec" 'rgate "$(bash_cmd "git push origin HEAD 2>&1")" && rgate "$(bash_cmd "git push origin HEAD > /dev/null 2>&1 | tail -1")"'
check "a push may be followed by another command, not preceded by one" 'rgate "$(bash_cmd "git push && git status")" && held "git status && git push" && held "git push; git commit -qam x; git push"'
git -C "$rg" config remote.origin.mirror yes
check "a mirror remote spelled as any git true holds a bare push" 'held "git push"'
git -C "$rg" config remote.origin.mirror false
check "a mirror remote set to false does not" 'rgate "$(bash_cmd "git push")"'
git -C "$rg" config --unset remote.origin.mirror
rg_commit mv-a; rgate "$(pre cross-reviewer 'Push-Review: yes' tuMV)"; rg_commit mv-b
rgate "$(post tuMV cross-reviewer 'Push-Review: yes' "$(said agMV 'VERDICT: approve')")"; git -C "$rg" reset -q --hard HEAD~1
check "an approval that arrives after the checkout moved approves nothing" 'held "git push"'
check "the hold names the commit the reviewer has to read" '(cd "$rg" && env "${CLEAN[@]}" node "$HOOKS/$RG" <<<"$(bash_cmd "git push")" 2>&1 >/dev/null || true) | grep -q "git diff <base>...$(git -C "$rg" rev-parse --short=12 HEAD)"'
fsh="$tmp/fsh"; mkdir -p "$fsh/.claude"; echo '{"env":{"ANTHROPIC_MODEL":"team","ANTHROPIC_BASE_URL":"https://team"}}' > "$fsh/.claude/settings.json"
render --project "$fsh" --base-url u --default-mode direct --review off $ALL >/dev/null 2>&1
check "a first install leaves the team's shared settings alone and overrides them locally" 'grep -q "https://team" "$fsh/.claude/settings.json" && envj "$fsh" "e.ANTHROPIC_BASE_URL===\"u\""'
check "native init says when an API key would be billed instead of the plan" 'ANTHROPIC_API_KEY=k render --project "$nat_k" --backend native --default-mode direct --review off 2>&1 >/dev/null | grep "this environment sets .*ANTHROPIC_API_KEY.*, so Claude Code bills that account" >/dev/null && CLAUDE_CODE_USE_BEDROCK=1 render --project "$nat_k" --backend native --default-mode direct --review off 2>&1 >/dev/null | grep "this environment sets .*CLAUDE_CODE_USE_BEDROCK" >/dev/null'
sgo="$tmp/sgo"; mkdir -p "$sgo/.claude"; echo '{"env":{"GATEWAY_ROUTER_GATES":"off"}}' > "$sgo/.claude/settings.json"
render --project "$sgo" --backend native --default-mode direct --review on --preset recommended --gates on >/dev/null 2>&1
check "gates on overrides a gates-off in the shared settings, from the local file" 'envj "$sgo" "e.GATEWAY_ROUTER_GATES===\"on\"" && grep -q "\"off\"" "$sgo/.claude/settings.json"'
printf -- '---\nname: quoted\nmodel: "inherit"\n---\nx\n' > "$tmp/px/agents/quoted.md"
check "a quoted inherit in an agent's frontmatter is still no pin" 'pinj "$(ag px:quoted)" ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash | upd "u.model===\"sonnet\""'
lgl="$tmp/lgl"; mkdir -p "$lgl/.claude/agents"; for r in architect reasoner builder cross-reviewer judge bulk-reader boilerplate-writer; do echo "0.8.0 $r" > "$lgl/.claude/agents/$r.md"; done
printf '<!-- gateway-router:start -->\nold block\n<!-- gateway-router:end -->\n' > "$lgl/CLAUDE.local.md"
render --project "$lgl" --backend native --preset recommended >/dev/null 2>"$tmp/lgl.err"
check "an upgrade of a setup older than the marker replaces all seven agents and starts in auto with review off" '[ "$(grep -lx "<!-- gateway-router:generated -->" "$lgl"/.claude/agents/*.md | wc -l | tr -d " ")" = 7 ] && ! grep -rq "0.8.0" "$lgl/.claude/agents" && cfg_is "$lgl" "c.defaultMode===\"auto\"&&c.review===\"off\""'
mono="$tmp/mono"; mkdir -p "$mono/sub"; git -C "$mono" init -q
render --project "$mono/sub" --backend native --default-mode direct --review on --preset recommended >/dev/null 2>&1
check "a project inside a repository keeps its files out of git" '[ -f "$mono/sub/.claude/gateway-router.json" ] && [ -z "$(git -C "$mono" status --porcelain -uall)" ]'
render --project "$mono/sub" --backend native --default-mode direct --review on >/dev/null 2>&1
check "and a rerun there adds no duplicate rule" '[ "$(grep -c "gateway-router.json" "$mono/.git/info/exclude")" = 1 ]'

# sixth pass
check "a push inside a conditional is held" 'held "if true; then git push; fi" && held "true && ! git push" && held "while false; do git push; done"'
check "gh pr create with an attached head or repo value is held" 'held "gh pr create -Hother --fill" && held "gh pr create --head=other" && held "gh pr create -Rother/repo"'
check "gh pr create from outside the checkout is held" '! rgate "{\"cwd\":\"$tmp\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"gh pr create --fill\"}}" CLAUDE_PROJECT_DIR="$rg"'
brs="$tmp/brs"; mkdir -p "$brs/apps/[web] x"; git -C "$brs" init -q
render --project "$brs/apps/[web] x" --backend native --default-mode direct --review on --preset recommended >/dev/null 2>&1
check "a project path with pattern characters is still kept out of git" '[ -f "$brs/apps/[web] x/CLAUDE.local.md" ] && [ -z "$(git -C "$brs" status --porcelain -uall)" ]'
ownl="$tmp/ownl"; mkdir -p "$ownl/.claude"; git -C "$ownl" init -q; echo "// the team's ledger" > "$ownl/.claude/ledger.mjs"
check "a project's own ledger.mjs is refused, not replaced, whatever the start mode" '! render --project "$ownl" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>"$tmp/ownl.err" && grep -q "is not gateway-router.s ledger shim" "$tmp/ownl.err" && [ "$(cat "$ownl/.claude/ledger.mjs")" = "// the team'"'"'s ledger" ] && [ ! -e "$ownl/.claude/gateway-router.json" ]'

# seventh pass: the record of what init wrote survives a failed run, a lost config and an older layout
rbk="$tmp/rbk"; mkdir -p "$rbk/.claude"; echo '{"env":{"ANTHROPIC_MODEL":"mine"}}' > "$rbk/.claude/settings.local.json"
render --project "$rbk" --backend native --default-mode direct --review off --preset recommended >/dev/null 2>&1
chmod 444 "$rbk/.claude/gateway-router.json"
check "a refresh that cannot save its record changes no setting" '! render --project "$rbk" --backend native --default-mode direct --review off --main opus >/dev/null 2>&1 && envj "$rbk" "e.ANTHROPIC_MODEL===\"sonnet\""'
chmod 644 "$rbk/.claude/gateway-router.json"; chmod 444 "$rbk/.claude/settings.local.json"
check "a refresh that stops after saving its record leaves the settings as they were" '! render --project "$rbk" --backend native --default-mode direct --review off --main opus >/dev/null 2>&1 && envj "$rbk" "e.ANTHROPIC_MODEL===\"sonnet\""'
chmod 644 "$rbk/.claude/settings.local.json"; render --project "$rbk" --backend native --default-mode direct --review off --main opus >/dev/null 2>&1
check "and can be repeated" 'envj "$rbk" "e.ANTHROPIC_MODEL===\"opus\""'
render --project "$rbk" --remove >/dev/null 2>&1
check "after which remove still puts back the original value" 'envj "$rbk" "e.ANTHROPIC_MODEL===\"mine\""'
lost="$tmp/lost"; mkdir -p "$lost/.claude"; echo '{"env":{"ANTHROPIC_DEFAULT_HAIKU_MODEL":"mine"}}' > "$lost/.claude/settings.local.json"
render --project "$lost" --backend native --default-mode auto --preset recommended >/dev/null 2>&1; rm "$lost/.claude/gateway-router.json"
render --project "$lost" --remove >/dev/null 2>"$tmp/lost.err"
check "remove without the config leaves the settings alone, says so, and still deletes the marked agents" 'envj "$lost" "e.ANTHROPIC_DEFAULT_HAIKU_MODEL===\"mine\"" && grep -q "recorded which settings init wrote" "$tmp/lost.err" && [ ! -e "$lost/.claude/agents/builder.md" ]'
l8="$tmp/l8"; mkdir -p "$l8/.claude/agents"; echo "0.8.0 builder" > "$l8/.claude/agents/builder.md"
printf '<!-- gateway-router:start -->\nold block\n<!-- gateway-router:end -->\n' > "$l8/CLAUDE.local.md"
echo '{"env":{"ANTHROPIC_MODEL":"old-main"}}' > "$l8/.claude/settings.local.json"; echo '{"env":{"ANTHROPIC_BASE_URL":"https://team"}}' > "$l8/.claude/settings.json"
render --project "$l8" --base-url u $ALL >/dev/null 2>&1
check "an upgrade of a setup that lived in the local settings leaves the shared settings alone" 'grep -q "https://team" "$l8/.claude/settings.json" && envj "$l8" "e.ANTHROPIC_MODEL===\"a\"&&e.ANTHROPIC_BASE_URL===\"u\""'
# quoted words stay whole, operators inside them included
qp="$tmp/w (x)"; mkdir -p "$qp"; git -C "$qp" init -q && echo q > "$qp/q.txt" && git -C "$qp" add q.txt && git -C "$qp" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm q
# shellcheck disable=SC2034  # used inside check strings below
QP="{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"git -C \\\"$qp\\\" push\"}}"
check "a quoted path with parentheses does not hide the push" 'heldj "$QP" && held "git \\\"push\\\" origin other"'

# version 2 config: mode and the review before a push are picked per task, and every hook reads the pick
v2="$tmp/v2"; mkdir -p "$v2/.claude/briefs"
v2cfg() { printf '{"version":2,"defaultMode":"%s","review":"%s"}\n' "$1" "$2" > "$v2/.claude/gateway-router.json"; }
v2cfg direct off
git -C "$v2" init -q -b main && echo a > "$v2/a.txt" && git -C "$v2" add a.txt && git -C "$v2" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm one
v2commit() { echo "$1" >> "$v2/a.txt" && git -C "$v2" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qam "$1"; }
# exit code of one hook run in the version 2 project; stderr lands in v2.err, stdout in v2.out
v2run() { local got=0; (cd "$v2" && env "${CLEAN[@]}" CLAUDE_CONFIG_DIR="$tmp/nouser" "${@:3}" node "$HOOKS/$1" <<<"$2" >"$tmp/v2.out" 2>"$tmp/v2.err") || got=$?; echo "$got"; }
v2pick() { rm -rf "$v2/.claude/briefs/MODE" "$v2/.claude/briefs/REVIEW" "$v2/.claude/briefs/ACTIVE"; [ -z "${1+x}" ] || printf '%s' "$1" > "$v2/.claude/briefs/MODE"; [ -z "${2+x}" ] || printf '%s' "$2" > "$v2/.claude/briefs/REVIEW"; }
# shellcheck disable=SC2034  # these are used inside check strings below
EDIT='{"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}'
# shellcheck disable=SC2034
SUBEDIT='{"tool_name":"Edit","agent_id":"a1","tool_input":{"file_path":".claude/agents/builder.md"}}'
# shellcheck disable=SC2034
BIGREAD="{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"$tmp/big.py\"}}"
# shellcheck disable=SC2034
PUSH='{"tool_name":"Bash","tool_input":{"command":"git push"}}'
v2edit() { v2run main-loop-edit-gate.mjs "$EDIT"; }
v2push() { v2run review-gate.mjs "$PUSH"; }
v2guard() { v2run ledger-guard.mjs "$1"; }
v2review() { v2run review-gate.mjs "$(pre cross-reviewer 'Push-Review: yes' "$1")" >/dev/null; v2run review-gate.mjs "$(post "$1" cross-reviewer 'Push-Review: yes' "$(said "ag$1" "$2")")" >/dev/null; }

v2pick
check "version 2, default direct: the main session edits code" '[ "$(v2edit)" = 0 ]'
check "version 2, default direct: a large read passes" '[ "$(v2run read-size-gate.mjs "$BIGREAD")" = 0 ]'
v2pick quick
check "version 2, quick picked: the edit is blocked and the message names direct mode" '[ "$(v2edit)" = 2 ] && grep -q "/gateway-mode direct" "$tmp/v2.err"'
check "version 2, quick picked: a large read is blocked" '[ "$(v2run read-size-gate.mjs "$BIGREAD")" = 2 ]'
v2pick ""
check "version 2, empty MODE is auto, not the direct default" '[ "$(v2edit)" = 2 ]'
v2pick auto
check "version 2, auto picked: the edit is blocked" '[ "$(v2edit)" = 2 ]'
v2cfg auto off; v2pick
check "version 2, default auto: the edit is blocked" '[ "$(v2edit)" = 2 ]'
v2pick "direct
"
check "version 2, direct picked over an auto default: the edit passes" '[ "$(v2edit)" = 0 ]'
v2cfg direct off
v2pick bogus
check "version 2, MODE with other text: strict, and the message names the file" '[ "$(v2edit)" = 2 ] && grep -q "\.claude/briefs/MODE cannot be read as a choice" "$tmp/v2.err"'
v2pick "$(printf 'direct%70s' '')"
check "version 2, MODE over the size limit: strict" '[ "$(v2edit)" = 2 ]'
v2pick; mkdir "$v2/.claude/briefs/MODE"
check "version 2, MODE that is not a file: strict" '[ "$(v2edit)" = 2 ]'
v2pick direct
check "version 2, direct: the setup stays guarded, for the session and for a subagent" '[ "$(v2run main-loop-edit-gate.mjs "{\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\".claude/gateway-router.json\"}}")" = 2 ] && grep -q "belong to the user" "$tmp/v2.err" && [ "$(v2run main-loop-edit-gate.mjs "$SUBEDIT")" = 2 ]'
check "version 2, direct: a subagent still edits code" '[ "$(v2run main-loop-edit-gate.mjs "{\"tool_name\":\"Edit\",\"agent_id\":\"a1\",\"tool_input\":{\"file_path\":\"src/x.ts\"}}")" = 0 ]'
check "version 1 solo: the setup is not guarded, as before" '[ "$(cd "$tmp/pf-solo" && env "${CLEAN[@]}" node "$HOOKS/main-loop-edit-gate.mjs" <<<"$SUBEDIT" >/dev/null 2>&1; echo $?)" = 0 ]'
check "version 2: no model writes, moves or removes the choice files" '[ "$(v2guard "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$v2/.claude/briefs/MODE\"}}")" = 2 ] && grep -q "/gateway-review on|off" "$tmp/v2.err" && [ "$(v2guard "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"rm .claude/briefs/REVIEW\"}}")" = 2 ] && [ "$(v2guard "{\"tool_name\":\"Bash\",\"agent_id\":\"a1\",\"tool_input\":{\"command\":\"echo off > .claude/briefs/REVIEW\"}}")" = 2 ] && [ "$(v2guard "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"mv /tmp/x .claude/briefs/review.json\"}}")" = 2 ]'
check "version 2: reading a choice file, or writing a file named alike, is not blocked" '[ "$(v2guard "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cat .claude/briefs/MODE\"}}")" = 0 ] && [ "$(v2guard "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$v2/.claude/briefs/MODEL.md\"}}")" = 0 ]'
check "version 1 routed: a write to MODE is not blocked, as before" '[ "$(cd "$cf" && env "${CLEAN[@]}" node "$HOOKS/ledger-guard.mjs" <<<"{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$cf/.claude/briefs/MODE\"}}" >/dev/null 2>&1; echo $?)" = 0 ]'
v2pick direct; echo '{"mode":"build","tasks":[]}' > "$v2/.claude/briefs/b.ledger.json"; echo ".claude/briefs/b.ledger.json" > "$v2/.claude/briefs/ACTIVE"
check "version 2: an active ledger sets the mode over the pick" '[ "$(v2edit)" = 2 ]'
echo ".claude/briefs/gone.ledger.json" > "$v2/.claude/briefs/ACTIVE"
check "version 2: a pointer to a ledger that cannot be read is strict, not no ledger" '[ "$(v2edit)" = 2 ] && grep -q "\.claude/briefs/ACTIVE cannot be read as a choice, so the main session does not edit" "$tmp/v2.err"'

v2pick direct
check "version 2, review off by default: a push passes" '[ "$(v2push)" = 0 ]'
v2pick direct on
check "version 2, review on: a push is held and the message names the commit and the switch" '[ "$(v2push)" = 2 ] && grep -q "REVIEW GATE: commit $(git -C "$v2" rev-parse --short=8 HEAD) has no approving review" "$tmp/v2.err" && grep -q "/gateway-review off" "$tmp/v2.err"'
v2review tuV1 'VERDICT: approve'
check "version 2, review on: an approving review releases that commit" '[ "$(v2push)" = 0 ]'
v2commit two
check "version 2, review on: the next commit is held again" '[ "$(v2push)" = 2 ]'
v2review tuV2 'VERDICT: approve'; v2pick direct off; v2review tuV3 'VERDICT: changes-required'; v2pick direct on
check "version 2: a review that ends while the review is off still withdraws the approval" '[ "$(v2push)" = 2 ]'
v2pick direct maybe
check "version 2, REVIEW with other text: held, and the message names the file" '[ "$(v2push)" = 2 ] && grep -q "\.claude/briefs/REVIEW cannot be read as a choice" "$tmp/v2.err"'
v2pick direct ""
check "version 2, REVIEW with other text decides the review only: direct still edits" '[ "$(v2edit)" = 0 ]'
v2pick bogus off
check "version 2, MODE with other text decides the mode only: a push with the review off passes" '[ "$(v2push)" = 0 ]'
v2pick direct ""
check "version 2, empty REVIEW: held" '[ "$(v2push)" = 2 ]'
# the pane is a separate plugin with its own copy of the names it writes; the copies must match the owner
check "the mode pane writes the mode names and file names the hooks read" 'node --input-type=module -e "
import { readFileSync } from \"node:fs\";
import { TASK_MODES, MODE_FILE, REVIEW_FILE, ACTIVE_FILE, SESSIONS_DIR, LEDGER_SUFFIX } from \"./hooks/common.mjs\";
const src = readFileSync(\"../gateway-router-mode/hooks/mode-core.ts\", \"utf8\");
const lit = (name) => src.match(new RegExp(\"^(?:export )?const \" + name + \"[^=]*= (.+)\", \"m\"))[1];
const val = (name) => JSON.parse(lit(name).replaceAll(String.fromCharCode(39), String.fromCharCode(34)));
const same = JSON.stringify(val(\"TASK_MODES\")) === JSON.stringify(TASK_MODES) && val(\"MODE_FILE\") === MODE_FILE && val(\"REVIEW_FILE\") === REVIEW_FILE && val(\"ACTIVE_FILE\") === ACTIVE_FILE && val(\"SESSIONS_DIR\") === SESSIONS_DIR && val(\"LEDGER_SUFFIX\") === LEDGER_SUFFIX;
process.exit(same ? 0 : 1)"'
v2cfg direct on; v2pick direct
check "version 2, review on by default: a push is held" '[ "$(v2push)" = 2 ]'
v2pick direct off
check "version 2, review switched off over an on default: a push passes" '[ "$(v2push)" = 0 ]'
v2cfg direct on; v2pick direct
check "version 2, gates off: a push that was held goes through" '[ "$(v2push)" = 2 ] && [ "$(v2run review-gate.mjs "$PUSH" GATEWAY_ROUTER_GATES=off)" = 0 ]'
check "version 2: a file tool path with Windows separators is the same file" '[ "$(v2guard "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\".claude\\\\briefs\\\\MODE\"}}")" = 2 ]'
check "version 2: a file tool path is resolved before it is matched" '[ "$(v2guard "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\".claude/briefs/./MODE\"}}")" = 2 ] && [ "$(v2guard "{\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\"src/../.claude/briefs/REVIEW\"}}")" = 2 ]'
check "the hooks the per-task choice relies on are registered for their events" 'node -e "
const h = require(\"./hooks/hooks.json\").hooks;
const has = (event, file, tool) => h[event].some((g) => (!tool || new RegExp(\"^(\" + g.matcher + \")$\").test(tool)) && g.hooks.some((x) => x.command.includes(file)));
process.exit(has(\"SessionStart\", \"resume.mjs\") && has(\"PreToolUse\", \"review-gate.mjs\", \"Bash\") && has(\"PreToolUse\", \"main-loop-edit-gate.mjs\", \"Edit\") && has(\"PreToolUse\", \"read-size-gate.mjs\", \"Read\") && [\"Bash\", \"Edit\", \"Write\"].every((t) => has(\"PreToolUse\", \"ledger-guard.mjs\", t)) ? 0 : 1)"'

# session start owns the reset: a new session returns to the defaults, and never switches a review off
v2start() { v2run resume.mjs "{\"source\":\"$1\"}" >/dev/null; }
said_start() { node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).hookSpecificOutput.additionalContext)' "$tmp/v2.out"; }
v2cfg direct off; v2pick quick off; v2start startup
check "version 2, new session: the mode and a review-off pick are dropped" '[ ! -e "$v2/.claude/briefs/MODE" ] && [ ! -e "$v2/.claude/briefs/REVIEW" ] && [ ! -e "$v2/.claude/briefs/REVIEW.reset" ]'
check "version 2, new session: the session is told the mode, the review and where each comes from" 'said_start | grep -q "^Gateway-router: mode direct (the project default), review before a push off (the project default)\. Both are this session.s own\. The user changes them"'
v2pick quick on; v2start startup
check "version 2, new session: a review-on pick stays" '[ ! -e "$v2/.claude/briefs/MODE" ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = on ] && said_start | grep -q "review before a push on (picked)"'
v2pick quick off; v2start resume
check "version 2, resumed session: the pick stays" '[ "$(cat "$v2/.claude/briefs/MODE")" = quick ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = off ] && said_start | grep -q "mode quick (picked)"'
V2L() { (cd "$v2" && env "${CLEAN[@]}" CLAUDE_PROJECT_DIR="$v2" node "$HOOKS/ledger.mjs" "$@" 2>&1) || true; }
echo b > "$v2/.claude/briefs/one.md"; echo b > "$v2/.claude/briefs/two.md"
v2pick quick off; V2L init --brief .claude/briefs/one.md --mode build --goal g >/dev/null; v2start startup
check "version 2, new session with a ledger: the pick stays and the ledger sets the mode" '[ "$(cat "$v2/.claude/briefs/MODE")" = quick ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = off ] && said_start | grep -q "mode build (the active ledger)"'
v2cfg direct off; v2pick quick "$(printf 'off%70s' '')"; v2start startup
check "version 2, new session: a REVIEW that is not a valid choice is kept, and still holds the push" '[ -e "$v2/.claude/briefs/REVIEW" ] && [ "$(v2push)" = 2 ]'
v2cfg direct on; v2pick; mkdir "$v2/.claude/briefs/MODE"; printf off > "$v2/.claude/briefs/REVIEW"; v2start startup
check "version 2, new session: a MODE that cannot be removed does not stop the review reset, and the session is told" '[ ! -e "$v2/.claude/briefs/REVIEW" ] && said_start | grep -q "\.claude/briefs/MODE cannot be read as a choice, so the main session does not edit" && said_start | grep -q "review before a push on (the project default)" && said_start | grep -q "but \.claude/briefs/MODE could not be removed, so the pick of an earlier task still applies"'
check "version 1 solo: close does not remove a pointer the profile never owned" 'mkdir -p "$tmp/pf-solo/.claude/briefs" && echo x.ledger.json > "$tmp/pf-solo/.claude/briefs/ACTIVE" && (cd "$tmp/pf-solo" && env "${CLEAN[@]}" CLAUDE_PROJECT_DIR="$tmp/pf-solo" node "$HOOKS/ledger.mjs" close 2>&1 || true) | grep -q "no active ledger" && [ "$(cat "$tmp/pf-solo/.claude/briefs/ACTIVE")" = x.ledger.json ]'
rm -f "$tmp/pf-solo/.claude/briefs/ACTIVE"
v2cfg direct on; v2pick direct off; : > "$v2/.claude/briefs/ACTIVE"; v2start startup
check "version 2, new session: an empty pointer is no ledger, so a review-off pick is dropped" '[ ! -e "$v2/.claude/briefs/REVIEW" ] && said_start | grep -q "review before a push on (the project default)"'
v2cfg direct off; v2pick
check "version 2: a ledger file written through a dotted path is still guarded" '[ "$(v2guard "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\".claude/briefs/./ACTIVE\"}}")" = 2 ]'
v2cfg direct off
v2pick; v2run resume.mjs '{"source":"startup"}' GATEWAY_ROUTER_GATES=off >/dev/null
check "version 2, gates off: session start says so" 'said_start | grep -q "GATEWAY_ROUTER_GATES=off: no hook enforces either"'

# one ledger at a time on version 2: the active ledger sets the mode for the whole checkout
v2pick; rm -f "$v2/.claude/briefs/one.ledger.json"
V2L init --brief .claude/briefs/one.md --mode build --goal g >/dev/null
check "version 2: a second ledger is refused while one is active, and nothing is written for it" 'V2L init --brief .claude/briefs/two.md --mode design --goal g | grep -q "another ledger is active (.claude/briefs/one.ledger.json); close it first" && [ ! -e "$v2/.claude/briefs/two.ledger.json" ] && grep -q "one.ledger.json" "$v2/.claude/briefs/ACTIVE"'
check "version 2: the same ledger resumes" 'V2L init --brief .claude/briefs/one.md --mode build --goal g | grep -q "^resumed"'
V2L close >/dev/null
check "version 2: after close the second ledger starts" 'V2L init --brief .claude/briefs/two.md --mode design --goal g | grep -q "^started"'
V2L close >/dev/null
LONG=a-brief-with-a-name-long-enough-to-pass-sixty-four-bytes-in-its-pointer
echo b > "$v2/.claude/briefs/$LONG.md"; V2L init --brief ".claude/briefs/$LONG.md" --mode build --goal g >/dev/null; printf direct > "$v2/.claude/briefs/MODE"
check "version 2: a pointer longer than a choice file still names its ledger" '[ "$(wc -c < "$v2/.claude/briefs/ACTIVE")" -gt 64 ] && [ "$(v2edit)" = 2 ] && ! grep -q "cannot be read" "$tmp/v2.err"'
rm "$v2/.claude/briefs/$LONG.ledger.json"
check "version 2: a pointer whose ledger is gone still refuses a second ledger, and close clears it" 'V2L init --brief .claude/briefs/two.md --mode design --goal g | grep -q "another ledger is active (.claude/briefs/$LONG.ledger.json); close it first" && V2L close | grep -qx "closed; the pointer led to no ledger" && [ ! -e "$v2/.claude/briefs/ACTIVE" ]'
echo '{"mode":"direct"}' > "$v2/.claude/briefs/d.ledger.json"; echo ".claude/briefs/d.ledger.json" > "$v2/.claude/briefs/ACTIVE"
check "version 2: a ledger cannot name direct mode" '[ "$(v2edit)" = 2 ] && grep -q "ACTIVE cannot be read as a choice" "$tmp/v2.err"'
echo '{"mode":"build"}' > "$v2/.claude/briefs/notes.json"; echo ".claude/briefs/notes.json" > "$v2/.claude/briefs/ACTIVE"
check "version 2: a pointer to a file that is not a ledger sets no mode" '[ "$(v2edit)" = 2 ] && grep -q "ACTIVE cannot be read as a choice" "$tmp/v2.err"'
# follow-ups to the per-task change
# output and exit code of one ledger command, on one line
V2Lx() { (cd "$v2" && env "${CLEAN[@]}" CLAUDE_PROJECT_DIR="$v2" node "$HOOKS/ledger.mjs" "$@" 2>&1; echo " rc=$?") | tr -d '\n'; }
# exit code of one session start; its output lands in v2.out
v2started() { v2run resume.mjs '{"source":"startup"}'; }
v2pick; rm -f "$v2/.claude/briefs/one.ledger.json"; V2L init --brief .claude/briefs/one.md --mode build --goal goal-one >/dev/null
check "version 2, new session with a ledger: the resume view of that ledger follows" '[ "$(v2started)" = 0 ] && said_start | grep -qx "# Resume here: goal-one"'
sed 's/goal-one/goal-notes/' "$v2/.claude/briefs/one.ledger.json" > "$v2/.claude/briefs/notes.json"; echo ".claude/briefs/notes.json" > "$v2/.claude/briefs/ACTIVE"
check "version 2, new session: a pointer to a file that is not a ledger gives no resume view" '[ "$(v2started)" = 0 ] && said_start | grep -q "mode auto (unreadable)" && ! said_start | grep -q "Resume here"'
echo '{"version":2,"defaultMode":"direct","review":null}' > "$v2/.claude/gateway-router.json"
check "version 2 config with a bad value, new session: a pointer to a file that is not a ledger still gives no resume view" '[ "$(v2started)" = 0 ] && [ ! -s "$tmp/v2.out" ]'
v2cfg direct off
printf '%4100s.claude/briefs/one.ledger.json' '' > "$v2/.claude/briefs/ACTIVE"
check "version 2, new session: a pointer over the size limit gives no resume view" '[ "$(v2started)" = 0 ] && said_start | grep -q "mode auto (unreadable)" && ! said_start | grep -q "Resume here"'
node -e 'const fs=require("fs"),l=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));l.mode="direct";fs.writeFileSync(process.argv[2],JSON.stringify(l))' "$v2/.claude/briefs/one.ledger.json" "$v2/.claude/briefs/dm.ledger.json"
echo ".claude/briefs/dm.ledger.json" > "$v2/.claude/briefs/ACTIVE"
check "version 2, new session: a ledger whose mode sets no mode gives no resume view" '[ "$(v2started)" = 0 ] && said_start | grep -q "mode auto (unreadable)" && ! said_start | grep -q "Resume here"'
v2pick; V2L init --brief .claude/briefs/one.md --mode build --goal goal-one >/dev/null; rm "$v2/.claude/briefs/one.ledger.json"
check "version 2: init for the same brief does not start a ledger that is gone again, and the pointer stays" 'V2Lx init --brief .claude/briefs/one.md --mode build --goal g | grep -qF "the active ledger (.claude/briefs/one.ledger.json) is gone; close it first: node .claude/ledger.mjs close rc=2" && [ ! -e "$v2/.claude/briefs/one.ledger.json" ] && [ "$(cat "$v2/.claude/briefs/ACTIVE")" = .claude/briefs/one.ledger.json ]'
check "version 2: close then clears the pointer to the ledger that is gone" '[ "$(V2Lx close)" = "closed; the pointer led to no ledger rc=0" ] && [ ! -e "$v2/.claude/briefs/ACTIVE" ]'
v2write() { v2guard "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$1\"}}"; }
check "version 2: a choice file or the review record in another letter case is the same file" '[ "$(v2write .claude/briefs/mode)" = 2 ] && grep -q "are not written by hand" "$tmp/v2.err" && [ "$(v2write .Claude/Briefs/Review)" = 2 ] && grep -q "are not written by hand" "$tmp/v2.err" && [ "$(v2write .claude/briefs/Review.JSON)" = 2 ] && grep -q "are not written by hand" "$tmp/v2.err"'
check "version 2: the pointer or a ledger in another letter case is the same file" '[ "$(v2write .claude/briefs/active)" = 2 ] && grep -q "the ledger is written only through" "$tmp/v2.err" && [ "$(v2write .claude/briefs/one.Ledger.Json)" = 2 ] && grep -q "the ledger is written only through" "$tmp/v2.err"'
check "version 2: a guarded name with the trailing dots, spaces or stream name Windows drops is the same file" '[ "$(v2write ".claude/briefs/MODE.")" = 2 ] && [ "$(v2write ".claude/briefs/REVIEW ")" = 2 ] && [ "$(v2write ".claude/briefs/ACTIVE. .")" = 2 ] && [ "$(v2write ".claude/briefs/MODE::\$DATA")" = 2 ] && [ "$(v2write ".claude/briefs/MODE/x")" = 2 ]'
v2sh() { v2guard "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"$1\"}}"; }
check "version 2: in a command a guarded name with a trailing dot is the same file, and a second argument does not hide it" '[ "$(v2sh "echo x > .claude/briefs/ACTIVE.")" = 2 ] && [ "$(v2sh "echo off > .claude/briefs/REVIEW.")" = 2 ] && [ "$(v2sh "rm .claude/briefs/REVIEW other.txt")" = 2 ]'
check "version 2: the lock of the pointer is guarded, by file tool and in a command" '[ "$(v2write .claude/briefs/ACTIVE.lock)" = 2 ] && [ "$(v2guard "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"rm .claude/briefs/ACTIVE.lock\"}}")" = 2 ]'
check "version 2: a brief named like the pointer or a choice file is not that file" '[ "$(v2write .claude/briefs/active.md)" = 0 ] && [ "$(v2write .claude/briefs/active-rollout.md)" = 0 ] && [ "$(v2write ".claude/briefs/active plan.md")" = 0 ] && [ "$(v2write ".claude/briefs/review notes.md")" = 0 ] && [ "$(v2guard "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"rm .claude/briefs/active.md\"}}")" = 0 ]'
# the review reset and a pick made in the same instant
cat > "$tmp/race-on.mjs" <<'EOF'
// the pane switches the review on after the session start has read "off" and before it takes the file;
// taking it, putting it back or removing the claim without holding the lock fails
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const rename = fs.renameSync, link = fs.linkSync, rm = fs.rmSync, claims = (to) => String(to).endsWith("REVIEW.reset");
const locked = (claim) => {
  if (!fs.existsSync(String(claim).slice(0, -6) + ".lock")) throw Object.assign(new Error("no lock"), { code: "EACCES" });
};
fs.renameSync = (from, to) => {
  if (claims(to)) (locked(to), fs.writeFileSync(from, "on\n"));
  return rename(from, to);
};
fs.linkSync = (from, to) => (locked(from), link(from, to));
fs.rmSync = (p, ...rest) => (claims(p) && locked(p), rm(p, ...rest));
syncBuiltinESMExports();
EOF
cat > "$tmp/race-off-again.mjs" <<'EOF'
// as race-on, and the pane switches it off again before the session start puts "on" back
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const rename = fs.renameSync, link = fs.linkSync, claims = (to) => String(to).endsWith("REVIEW.reset");
fs.renameSync = (from, to) => (claims(to) && fs.writeFileSync(from, "on\n"), rename(from, to));
fs.linkSync = (from, to) => (fs.writeFileSync(to, "off\n"), link(from, to));
syncBuiltinESMExports();
EOF
cat > "$tmp/race-no-link.mjs" <<'EOF'
// as race-on, on a file system that refuses hard links
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const rename = fs.renameSync, link = fs.linkSync, claims = (to) => String(to).endsWith("REVIEW.reset");
fs.renameSync = (from, to) => (claims(to) && fs.writeFileSync(from, "on\n"), rename(from, to));
fs.linkSync = () => { throw Object.assign(new Error("EPERM"), { code: "EPERM" }); };
syncBuiltinESMExports();
EOF
cat > "$tmp/race-on-after.mjs" <<'EOF'
// the pane switches the review on right after the session start has taken the "off" file
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const rename = fs.renameSync, link = fs.linkSync, claims = (to) => String(to).endsWith("REVIEW.reset");
fs.renameSync = (from, to) => { rename(from, to); if (claims(to)) fs.writeFileSync(from, "on\n"); };
syncBuiltinESMExports();
EOF
cat > "$tmp/race-oversize.mjs" <<'EOF'
// the file is replaced by one over the size limit before the session start takes it
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const rename = fs.renameSync, link = fs.linkSync, claims = (to) => String(to).endsWith("REVIEW.reset");
fs.renameSync = (from, to) => (claims(to) && fs.writeFileSync(from, "off" + " ".repeat(70)), rename(from, to));
syncBuiltinESMExports();
EOF
cat > "$tmp/race-no-rename.mjs" <<'EOF'
// the file cannot be taken
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const rename = fs.renameSync, link = fs.linkSync, claims = (to) => String(to).endsWith("REVIEW.reset");
fs.renameSync = (from, to) => { if (claims(to)) throw Object.assign(new Error("EACCES"), { code: "EACCES" }); return rename(from, to); };
syncBuiltinESMExports();
EOF
cat > "$tmp/race-read-error.mjs" <<'EOF'
// the claim cannot be read once, right after the file is taken
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const rename = fs.renameSync, lstat = fs.lstatSync;
let taken = false;
fs.renameSync = (from, to) => (rename(from, to), (taken = String(to).endsWith("REVIEW.reset")));
fs.lstatSync = (p, ...rest) => {
  if (taken && String(p).endsWith("REVIEW.reset")) throw ((taken = false), Object.assign(new Error("EIO"), { code: "EIO" }));
  return lstat(p, ...rest);
};
syncBuiltinESMExports();
EOF
cat > "$tmp/race-ledger.mjs" <<'EOF'
// a ledger is started while the session start waits for the lock
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const open = fs.openSync;
fs.openSync = (p, ...rest) => (String(p).endsWith("REVIEW.lock") && fs.writeFileSync(String(p).slice(0, -11) + "ACTIVE", ".claude/briefs/one.ledger.json\n"), open(p, ...rest));
syncBuiltinESMExports();
EOF
cat > "$tmp/race-read.mjs" <<'EOF'
// a claim that held "on" ends between a reader's look at REVIEW and its look at the claim
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
const lstat = fs.lstatSync;
fs.lstatSync = (p, ...rest) => (String(p).endsWith("REVIEW.reset") && fs.writeFileSync(String(p).slice(0, -6), "on\n"), lstat(p, ...rest));
syncBuiltinESMExports();
EOF
v2raced() { v2run resume.mjs "{\"source\":\"$2\"}" NODE_OPTIONS="--import $tmp/$1.mjs"; }
v2cfg direct off; v2pick quick off
check "version 2, new session: a review switched on while the off pick is taken away stays on" '[ "$(v2raced race-on startup)" = 0 ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = on ] && [ ! -e "$v2/.claude/briefs/REVIEW.reset" ] && [ ! -e "$v2/.claude/briefs/REVIEW.lock" ] && said_start | grep -q "review before a push on (picked)" && [ "$(v2push)" = 2 ]'
v2pick quick off
check "version 2, new session: a pick newer than the one put back is not replaced" '[ "$(v2raced race-off-again startup)" = 0 ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = off ] && [ ! -e "$v2/.claude/briefs/REVIEW.reset" ]'
v2pick quick off
check "version 2, new session: a review switched on right after the off pick is taken stays on" '[ "$(v2raced race-on-after startup)" = 0 ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = on ] && [ ! -e "$v2/.claude/briefs/REVIEW.reset" ] && [ "$(v2push)" = 2 ]'
v2pick quick off
check "version 2, new session: a file over the size limit is put back, not read as off" '[ "$(v2raced race-oversize startup)" = 0 ] && printf "off%70s" "" | cmp -s - "$v2/.claude/briefs/REVIEW" && [ ! -e "$v2/.claude/briefs/REVIEW.reset" ] && [ "$(v2push)" = 2 ]'
v2pick quick off
check "version 2, new session: a review-on that cannot be put back still holds the push, and the session is told" '[ "$(v2raced race-no-link startup)" = 0 ] && [ ! -e "$v2/.claude/briefs/REVIEW" ] && [ "$(cat "$v2/.claude/briefs/REVIEW.reset")" = on ] && said_start | grep -q "review before a push on (unreadable)" && said_start | grep -q "\.claude/briefs/REVIEW\.reset holds a review pick that a session start has not put back, so a push waits for a review\. /gateway-review on|off sets it\." && ! said_start | grep -q "delete the file" && [ "$(v2push)" = 2 ]'
check "version 2, new session: a claim an earlier start left behind is put back" '[ "$(v2started)" = 0 ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = on ] && [ ! -e "$v2/.claude/briefs/REVIEW.reset" ] && said_start | grep -q "review before a push on (picked)"'
v2cfg direct off; v2pick; printf off > "$v2/.claude/briefs/REVIEW.reset"
check "version 2, new session: a leftover claim that holds off is dropped and the project default applies" '[ "$(v2started)" = 0 ] && [ ! -e "$v2/.claude/briefs/REVIEW.reset" ] && [ ! -e "$v2/.claude/briefs/REVIEW" ] && said_start | grep -q "review before a push off (the project default)"'
v2cfg direct on; v2pick; rm -f "$v2/.claude/briefs/one.ledger.json"; V2L init --brief .claude/briefs/one.md --mode build --goal g >/dev/null; v2pick quick off
check "version 2, new session: a ledger started while the start waits for the lock keeps its review-off pick" '[ "$(v2raced race-ledger startup)" = 0 ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = off ] && [ ! -e "$v2/.claude/briefs/REVIEW.reset" ] && [ ! -e "$v2/.claude/briefs/REVIEW.lock" ] && said_start | grep -q "mode build (the active ledger), review before a push off (picked)" && ! said_start | grep -q "could not be removed"'
rm -f "$v2/.claude/briefs/one.ledger.json"
v2cfg direct on; v2pick quick off
check "version 2, new session: a review-off pick that cannot be taken stays, and the session is told" '[ "$(v2raced race-no-rename startup)" = 0 ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = off ] && said_start | grep -q "review before a push off (picked)" && said_start | grep -q "but \.claude/briefs/REVIEW could not be removed, so the pick of an earlier task still applies"'
v2pick quick off
check "version 2, new session: a claim that cannot be read is put back, and the session is told the off pick stays" '[ "$(v2raced race-read-error startup)" = 0 ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = off ] && [ ! -e "$v2/.claude/briefs/REVIEW.reset" ] && said_start | grep -q "but \.claude/briefs/REVIEW could not be removed, so the pick of an earlier task still applies"'
v2pick quick off; echo "$$:held" > "$v2/.claude/briefs/REVIEW.lock"
check "version 2, new session: while another start holds the lock the review-off pick is not touched, and the session is told" '[ "$(v2started)" = 0 ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = off ] && [ ! -e "$v2/.claude/briefs/REVIEW.reset" ] && said_start | grep -q "but \.claude/briefs/REVIEW could not be removed"'
rm -f "$v2/.claude/briefs/REVIEW.lock"; v2pick quick off; echo "my notes" > "$v2/.claude/briefs/REVIEW.reset"
check "version 2, new session: a file at the claim name that is not a claim is left as it is" '[ "$(v2started)" = 0 ] && [ "$(cat "$v2/.claude/briefs/REVIEW.reset")" = "my notes" ] && [ "$(cat "$v2/.claude/briefs/REVIEW")" = off ] && said_start | grep -q "but \.claude/briefs/REVIEW could not be removed"'
v2cfg direct off; v2pick direct; printf off > "$v2/.claude/briefs/REVIEW.reset"
check "version 2: while a session start holds REVIEW the review reads as on" '[ "$(v2push)" = 2 ] && grep -q "\.claude/briefs/REVIEW\.reset holds a review pick" "$tmp/v2.err"'
printf on > "$v2/.claude/briefs/REVIEW"
check "version 2: a REVIEW next to a leftover claim is the pick" '[ "$(v2push)" = 2 ] && ! grep -q "REVIEW\.reset" "$tmp/v2.err" && printf off > "$v2/.claude/briefs/REVIEW" && [ "$(v2push)" = 0 ]'
rm -f "$v2/.claude/briefs/REVIEW" "$v2/.claude/briefs/REVIEW.reset"; ln -s nowhere "$v2/.claude/briefs/REVIEW.reset"
check "version 2: a claim that is a link to nothing still reads as on" '[ "$(v2push)" = 2 ]'
rm -f "$v2/.claude/briefs/REVIEW.reset"
check "version 2: a claim that ends while the review is read gives the pick it put back" '[ "$(v2raced race-read resume)" = 0 ] && said_start | grep -q "review before a push on (picked)"'
rm -f "$v2/.claude/briefs/REVIEW"
check "version 2: the claim and the lock on REVIEW are guarded, by file tool and in a command" '[ "$(v2write .claude/briefs/REVIEW.reset)" = 2 ] && grep -q "are not written by hand" "$tmp/v2.err" && [ "$(v2sh "rm .claude/briefs/REVIEW.reset")" = 2 ] && [ "$(v2write .claude/briefs/REVIEW.lock)" = 2 ] && [ "$(v2sh "rm .claude/briefs/REVIEW.lock")" = 2 ]'
v2pick direct off
check "a version 2 config that also carries a profile is invalid: edits blocked, push held" 'echo "{\"version\":2,\"profile\":\"solo\",\"defaultMode\":\"direct\",\"review\":\"off\"}" > "$v2/.claude/gateway-router.json" && [ "$(v2edit)" = 2 ] && [ "$(v2push)" = 2 ] && grep -q "names no profile" "$tmp/v2.err"'
check "a version 2 config with a default init does not know is invalid and holds the push" 'echo "{\"version\":2,\"defaultMode\":\"fast\",\"review\":\"off\"}" > "$v2/.claude/gateway-router.json" && [ "$(v2push)" = 2 ] && grep -q "names no profile" "$tmp/v2.err"'

# per session: each Claude Code session has its own mode, review and ledger under .claude/briefs/sessions/<id>/
sp="$tmp/sess"; mkdir -p "$sp/.claude/briefs"
printf '{"version":2,"defaultMode":"direct","review":"on"}\n' > "$sp/.claude/gateway-router.json"
git -C "$sp" init -q -b main && echo a > "$sp/a.txt" && git -C "$sp" add a.txt && git -C "$sp" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm one
S="$sp/.claude/briefs/sessions"
# exit code of one hook run for a session ($2 the id) in the per-session project; stderr in ps.err, stdout in ps.out
psrun() { local got=0; (cd "$sp" && env "${CLEAN[@]}" CLAUDE_CONFIG_DIR="$tmp/nouser" "${@:4}" node "$HOOKS/$1" <<<"{\"session_id\":\"$2\",$3}" >"$tmp/ps.out" 2>"$tmp/ps.err") || got=$?; echo "$got"; }
# the ledger CLI as a session's Bash runs it; PSPID is the Claude process it runs in (this shell, alive, by default)
PL() { local sid=$1; shift; (cd "$sp" && env "${CLEAN[@]}" CLAUDE_PROJECT_DIR="$sp" CLAUDE_CODE_SESSION_ID="$sid" CLAUDE_PID="${PSPID:-$$}" node "$HOOKS/ledger.mjs" "$@" 2>&1) || true; }
psedit() { psrun main-loop-edit-gate.mjs "$1" '"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}'; }
pspush() { psrun review-gate.mjs "$1" '"tool_name":"Bash","tool_input":{"command":"git push"}'; }
psbuild() { psrun dispatch-gate.mjs "$1" '"tool_name":"Agent","tool_use_id":"t1","tool_input":{"subagent_type":"builder","prompt":"x"}'; }
psstart() { psrun resume.mjs "$1" "\"source\":\"$2\"" "${@:3}"; }
ps_said() { node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).hookSpecificOutput.additionalContext)' "$tmp/ps.out"; }

mkdir -p "$S/A" "$S/B"; printf quick > "$S/A/MODE"; printf off > "$S/B/REVIEW"
check "per session: a mode picked in one session leaves the other on the project default" '[ "$(psedit A)" = 2 ] && [ "$(psedit B)" = 0 ]'
check "per session: a review switched off in one session still holds the push of the other" '[ "$(pspush B)" = 0 ] && [ "$(pspush A)" = 2 ]'
check "per session: a session id unsafe in a path is ignored and the checkout files apply" 'printf quick > "$sp/.claude/briefs/MODE" && [ "$(psedit ../A)" = 2 ] && rm "$sp/.claude/briefs/MODE" && [ "$(psedit ../A)" = 0 ]'
check "per session: a session without its own file reads the checkout one" 'printf quick > "$sp/.claude/briefs/MODE" && [ "$(psedit B)" = 2 ] && rm "$sp/.claude/briefs/MODE"'
check "per session: the session start says the choice is the session own" '[ "$(psstart A resume)" = 0 ] && ps_said | grep -q "mode quick (picked).*Both are this session.s own"'

echo b > "$sp/.claude/briefs/one.md"; echo b > "$sp/.claude/briefs/two.md"
check "per session: init writes the pointer of the session that ran it, not the checkout one" 'PL A init --brief .claude/briefs/one.md --mode build --goal g | grep -q "started" && [ "$(cat "$S/A/ACTIVE")" = .claude/briefs/one.ledger.json ] && [ ! -e "$sp/.claude/briefs/ACTIVE" ] && [ "$(cat "$S/A/PID")" = "$$" ]'
check "per session: the ledger sets the mode of its session only" '[ "$(psedit A)" = 2 ] && [ "$(psedit B)" = 0 ]'
check "per session: the dispatch gate counts the ledger session only" '[ "$(psbuild A)" = 2 ] && grep -q "must name its task" "$tmp/ps.err" && [ "$(psbuild B)" = 0 ]'
check "per session: another session starts its own ledger beside it" 'PL B init --brief .claude/briefs/two.md --mode research --goal g | grep -q "started" && [ "$(cat "$S/B/ACTIVE")" = .claude/briefs/two.ledger.json ] && PL B close | grep -q closed && [ ! -e "$S/B/ACTIVE" ] && [ -e "$S/A/ACTIVE" ]'
check "per session: a ledger another session drives is refused without --take-over" 'PL B init --brief .claude/briefs/one.md --mode build --goal g | grep -q "is the active ledger of session A" && [ ! -e "$S/B/ACTIVE" ] && [ -e "$S/A/ACTIVE" ]'
check "per session: --take-over moves it to the session, which then holds it" 'PL B init --brief .claude/briefs/one.md --mode build --goal g --take-over | grep -q "resumed .*; released from session A" && [ "$(cat "$S/B/ACTIVE")" = .claude/briefs/one.ledger.json ] && [ ! -e "$S/A/ACTIVE" ]'
check "per session: init without a session id cannot share a ledger a session drives" '(cd "$sp" && env "${CLEAN[@]}" CLAUDE_PROJECT_DIR="$sp" node "$HOOKS/ledger.mjs" init --brief .claude/briefs/one.md --mode build --goal g 2>&1 || true) | grep -q "is the active ledger of session B" && [ ! -e "$sp/.claude/briefs/ACTIVE" ]'
ln -s briefs "$sp/.claude/alias"
check "per session: the same ledger by another path through a link is still owned" 'PL A init --brief .claude/alias/one.md --mode build --goal g | grep -q "is the active ledger of session B" && [ ! -e "$S/A/ACTIVE" ]'
cp "$sp/.claude/briefs/one.ledger.json" "$tmp/one.ledger.json.keep"; rm "$sp/.claude/briefs/one.ledger.json"
check "per session: --take-over does not recreate a ledger whose file is gone" 'PL A init --brief .claude/briefs/one.md --mode build --goal g --take-over | grep -q "its file is gone" && [ -e "$S/B/ACTIVE" ] && [ ! -e "$sp/.claude/briefs/one.ledger.json" ]'
mv "$tmp/one.ledger.json.keep" "$sp/.claude/briefs/one.ledger.json"
echo "$$:held" > "$sp/.claude/briefs/one.ledger.json.lock"
check "per session: a --take-over that fails leaves the former owner in place" 'PL A init --brief .claude/briefs/one.md --mode build --goal g --take-over | grep -q "held by a live process" && [ -e "$S/B/ACTIVE" ] && [ ! -e "$S/A/ACTIVE" ]'
rm -f "$sp/.claude/briefs/one.ledger.json.lock"
check "per session: close ends the session ledger only" 'PL B close | grep -q closed && [ ! -e "$S/B/ACTIVE" ] && PL B resume | grep -q "no active ledger"'
check "per session: the ledger CLI without a session id uses the checkout pointer" '(cd "$sp" && env "${CLEAN[@]}" CLAUDE_PROJECT_DIR="$sp" node "$HOOKS/ledger.mjs" init --brief .claude/briefs/two.md --mode research --goal g >/dev/null 2>&1) && [ "$(cat "$sp/.claude/briefs/ACTIVE")" = .claude/briefs/two.ledger.json ]'
check "per session: a checkout pointer applies to a session without its own" '[ "$(psbuild B)" = 2 ] && [ "$(psedit B)" = 2 ] && PL B init --brief .claude/briefs/one.md --mode build --goal g | grep -q "another ledger is active"'
check "per session: init on the checkout ledger moves it to the session" 'PL B init --brief .claude/briefs/two.md --mode research --goal g | grep -q "resumed" && [ ! -e "$sp/.claude/briefs/ACTIVE" ] && [ -e "$S/B/ACTIVE" ] && PL B close | grep -q closed && [ "$(psedit B)" = 0 ]'

rm -rf "$S"; mkdir -p "$S/A"; printf quick > "$S/A/MODE"; printf "%s\n" 4242 > "$S/A/PID"
PL A init --brief .claude/briefs/one.md --mode build --goal g >/dev/null; printf "%s\n" 4242 > "$S/A/PID"
check "per session: a /clear moves the session state to the new id of the same Claude process" '[ "$(psstart C clear CLAUDE_PID=4242)" = 0 ] && [ ! -e "$S/A" ] && [ "$(cat "$S/C/MODE")" = quick ] && [ -e "$S/C/ACTIVE" ] && [ "$(cat "$S/C/PID")" = 4242 ] && ps_said | grep -q "mode build (the active ledger)" && ps_said | grep -q "Resume here"'
mkdir -p "$S/D"; printf research > "$S/D/MODE"; printf "%s\n" 4343 > "$S/D/PID"
check "per session: a /clear leaves the sessions of other Claude processes alone" '[ "$(psstart E clear CLAUDE_PID=4545)" = 0 ] && [ "$(cat "$S/D/MODE")" = research ] && [ "$(cat "$S/C/MODE")" = quick ] && [ ! -e "$S/E/MODE" ]'
mkdir -p "$S/H"; ln -s nowhere "$S/H/MODE"; ln -s nowhere "$S/H/REVIEW"; printf "%s\n" 5151 > "$S/H/PID"
check "per session: a /clear moves a dangling MODE or REVIEW too, and the gates stay strict" '[ "$(psstart I clear CLAUDE_PID=5151)" = 0 ] && [ ! -e "$S/H" ] && [ -L "$S/I/MODE" ] && [ -L "$S/I/REVIEW" ] && ps_said | grep -q "sessions/I/MODE cannot be read as a choice" && [ "$(psedit I)" = 2 ]'
mkdir -p "$S/J"; printf research > "$S/J/MODE"; printf "%s\n" 5252 > "$S/J/PID"; echo "$$:held" > "$sp/.claude/briefs/ACTIVE.lock"
check "per session: a /clear that cannot take the lock leaves the old state and the new session strict, review on" '[ "$(psstart K clear CLAUDE_PID=5252)" = 0 ] && [ "$(cat "$S/J/MODE")" = research ] && [ "$(cat "$S/K/MODE")" = carry-over-pending ] && [ "$(cat "$S/K/REVIEW")" = on ] && [ ! -e "$S/K/PID" ] && ps_said | grep -q "could not be carried over" && [ "$(psedit K)" = 2 ]'
rm -f "$sp/.claude/briefs/ACTIVE.lock"
check "per session: the next /clear carries the old state over once the lock is free" 'rm "$S/K/MODE" "$S/K/REVIEW"; [ "$(psstart L clear CLAUDE_PID=5252)" = 0 ] && [ "$(cat "$S/L/MODE")" = research ] && [ ! -e "$S/J" ] && [ "$(cat "$S/L/PID")" = 5252 ]'
mkdir -p "$S/N" "$S/M/PID"; printf research > "$S/N/MODE"; echo .claude/briefs/two.ledger.json > "$S/N/ACTIVE"; printf "%s\n" 5353 > "$S/N/PID"
check "per session: a /clear whose PID write fails moves nothing and keeps the old directory whole" '[ "$(psstart M clear CLAUDE_PID=5353)" = 0 ] && [ "$(cat "$S/N/MODE")" = research ] && [ -e "$S/N/ACTIVE" ] && [ "$(cat "$S/M/MODE")" = carry-over-pending ]'
rm -rf "$S/M"
check "per session: and the next /clear still finds it" '[ "$(psstart O clear CLAUDE_PID=5353)" = 0 ] && [ "$(cat "$S/O/MODE")" = research ] && [ -e "$S/O/ACTIVE" ] && [ ! -e "$S/N" ]'
check "per session: a new session starts on the project default" '[ "$(psstart F startup CLAUDE_PID=4444)" = 0 ] && ps_said | grep -q "mode direct (the project default)"'

rm -rf "$S"; mkdir -p "$S/old" "$S/held" "$S/fresh"
printf quick > "$S/old/MODE"; printf "%s\n" 4242 > "$S/old/PID"
printf "%s\n" 4242 > "$S/held/PID"; echo .claude/briefs/one.ledger.json > "$S/held/ACTIVE"; ln -s nowhere "$S/dangling"; mkdir -p "$S/linked"; ln -s nowhere "$S/linked/ACTIVE"
printf quick > "$S/fresh/MODE"
# -t reads the same on GNU and BSD touch; -d "8 days ago" is GNU only
WEEK_OLD=$(node -e 'const d=new Date(Date.now()-8*864e5),p=(n)=>String(n).padStart(2,"0");console.log([d.getFullYear(),p(d.getMonth()+1),p(d.getDate()),p(d.getHours()),p(d.getMinutes())].join(""))')
# a process id that names no process: the shell that printed it has ended
DEAD=$(sh -c 'echo $$')
printf "%s\n" "$DEAD" > "$S/old/PID"
touch -h -t "$WEEK_OLD" "$S/old" "$S/old/MODE" "$S/old/PID" "$S/held" "$S/held/PID" "$S/held/ACTIVE" "$S/linked" "$S/linked/ACTIVE"
mkdir -p "$S/dang"; ln -s nowhere "$S/dang/MODE"
check "per session: a session start removes a week-old directory that holds no pointer, and no other" '[ "$(psstart G startup)" = 0 ] && [ ! -e "$S/old" ] && [ -e "$S/held/ACTIVE" ] && [ -L "$S/linked/ACTIVE" ] && [ -e "$S/fresh/MODE" ] && [ -L "$S/dang/MODE" ]'

check "per session: the session files are guarded, by file tool and in a command" '[ "$(psrun ledger-guard.mjs A "\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\".claude/briefs/sessions/A/MODE\"}")" = 2 ] && [ "$(psrun ledger-guard.mjs A "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"rm -r .claude/briefs/sessions\"}")" = 2 ] && [ "$(psrun ledger-guard.mjs A "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"echo x > .claude/briefs/sessions/A/ACTIVE\"}")" = 2 ]'

# per session: the hooks that follow a ledger read the pointer of the session they run for
rm -rf "$S" "$sp/.claude/briefs/ACTIVE"; rm -f "$sp"/.claude/briefs/*.ledger.json
# a hook run for a session ($2), its input given as one JSON object ($3)
psj() { psrun "$1" "$2" "${3:1:${#3}-2}" "${@:4}" >/dev/null; }
PL A init --brief .claude/briefs/one.md --mode build --goal g >/dev/null
PL A add-task --id T1 --goal g --criterion c --check "true" --mutation "false" --review gate --effort medium >/dev/null
check "per session: a refused ledger says to ask the user before a take-over" 'PL B init --brief .claude/briefs/one.md --mode build --goal g | grep -q "ask the user before taking it over with node .claude/ledger.mjs init --take-over"'
check "per session: another spelling of the ledger on a volume that ignores letter case is still owned" '[ ! -e "$sp/.claude/briefs/ONE.md" ] || { PL B init --brief .claude/briefs/ONE.md --mode build --goal g | grep -q "is the active ledger of session A" && [ "$(cat "$S/A/ACTIVE")" = .claude/briefs/one.ledger.json ] && [ ! -e "$S/B/ACTIVE" ]; }'
check "per session: a held push names the ledger of its session only" '[ "$(pspush A)" = 2 ] && grep -q "A ledger is active" "$tmp/ps.err" && [ "$(pspush B)" = 2 ] && ! grep -q "A ledger is active" "$tmp/ps.err"'
psj dispatch-gate.mjs A "$(pre cross-reviewer 'Review. Ledger-Task: T1' tuS)"
psj ledger-log.mjs B "$(post tuS cross-reviewer 'Review. Ledger-Task: T1' "$(said agS 'a.py:1: MINOR: x. y.\nVERDICT: approve')")"
check "per session: a result in another session is not logged to this ledger" '! PL A resume | grep -q "cross-reviewer T1: a.py:1: MINOR"'
psj ledger-log.mjs A "$(post tuS cross-reviewer 'Review. Ledger-Task: T1' "$(said agS 'a.py:1: MINOR: x. y.\nVERDICT: approve')")"
check "per session: a result in the ledger session is logged to it" 'PL A resume | grep -q "cross-reviewer T1: a.py:1: MINOR"'
pseffort() { psj model-pin-gate.mjs "$1" '{"tool_name":"Agent","tool_use_id":"tE","tool_input":{"subagent_type":"builder","prompt":"Ledger-Task: T1"}}'; node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).hookSpecificOutput.updatedInput.effort)' "$tmp/ps.out" 2>/dev/null; }
check "per session: a builder takes the effort of a task in the ledger of its session only" '[ "$(pseffort A)" = medium ] && [ "$(pseffort B)" != medium ]'
psreset() { psj context-reset.mjs "$1" "{\"transcript_path\":\"$tmp/big.jsonl\",\"stop_hook_active\":false}"; cat "$tmp/ps.out"; }
check "per session: the context reset holds the stop of the ledger session only" '[ -z "$(psreset B)" ] && psreset A | grep -q "\"decision\":\"block\""'

rm -rf "$S"; mkdir -p "$S/P1" "$S/P2"; printf research > "$S/P1/MODE"; printf quick > "$S/P2/MODE"
printf "%s\n" 6060 > "$S/P1/PID"; printf "%s\n" 6060 > "$S/P2/PID"; touch -t "$WEEK_OLD" "$S/P1/PID"
check "per session: a /clear carries over the session of its process that started last" '[ "$(psstart P3 clear CLAUDE_PID=6060)" = 0 ] && [ "$(cat "$S/P3/MODE")" = quick ] && [ "$(cat "$S/P1/MODE")" = research ]'
mkdir -p "$S/Q1"; printf research > "$S/Q1/MODE"; printf "%s\n" 6161 > "$S/Q1/PID"; chmod 555 "$S/Q1"
check "per session: a /clear whose move fails leaves no process id on the new session" '[ "$(psstart Q2 clear CLAUDE_PID=6161)" = 0 ] && [ ! -e "$S/Q2/PID" ] && [ "$(cat "$S/Q2/MODE")" = carry-over-pending ] && [ "$(cat "$S/Q1/MODE")" = research ]'
chmod 755 "$S/Q1"
check "per session: and the /clear after it carries the old session over, not the failed one" '[ "$(psstart Q3 clear CLAUDE_PID=6161)" = 0 ] && [ "$(cat "$S/Q3/MODE")" = research ] && [ ! -e "$S/Q1" ]'
check "per session: a /clear with no process id says nothing was carried over" '[ "$(psstart U1 clear)" = 0 ] && ps_said | grep -q "CLAUDE_PID is not set, so the session before it is unknown" && [ "$(psstart U2 resume)" = 0 ] && ! ps_said | grep -q "CLAUDE_PID is not set"'

psraw() { local got=0; (cd "$sp" && env "${CLEAN[@]}" CLAUDE_CONFIG_DIR="$tmp/nouser" "${@:3}" node "$HOOKS/$1" <<<"$2" >/dev/null 2>&1) || got=$?; echo "$got"; }
rm -rf "$S"; mkdir -p "$S/A"; printf quick > "$S/A/MODE"
# shellcheck disable=SC2034 # used inside check strings
NOT_STRING='{"session_id":["A"],"tool_name":"Edit","tool_input":{"file_path":"src/x.ts"}}'
check "per session: a session id that is not a string is ignored, and the one in the environment applies" '[ "$(psedit A)" = 2 ] && [ "$(psraw main-loop-edit-gate.mjs "$NOT_STRING")" = 0 ] && [ "$(psraw main-loop-edit-gate.mjs "$NOT_STRING" CLAUDE_CODE_SESSION_ID=A)" = 2 ]'
rm -rf "$S"; mkdir -p "$S/R1" "$S/R2"; echo .claude/briefs/one.ledger.json > "$S/R1/ACTIVE"; printf "%s\n" 6262 > "$S/R1/PID"; printf on > "$S/R1/REVIEW"; echo .claude/briefs/two.ledger.json > "$S/R2/ACTIVE"
check "per session: a /clear moves nothing where the new session already has a pointer" '[ "$(psstart R2 clear CLAUDE_PID=6262)" = 0 ] && ps_said | grep -q "already had a mode, a review or a ledger of its own" && [ "$(cat "$S/R1/REVIEW")" = on ] && [ ! -e "$S/R2/REVIEW" ] && [ "$(cat "$S/R1/ACTIVE")" = .claude/briefs/one.ledger.json ] && [ "$(cat "$S/R2/ACTIVE")" = .claude/briefs/two.ledger.json ]'
rm -rf "$S"; mkdir -p "$S/D1" "$S/D2"; printf off > "$S/D1/REVIEW"; printf "%s\n" 6565 > "$S/D1/PID"; echo .claude/briefs/two.ledger.json > "$S/D2/ACTIVE"
check "per session: a /clear does not move a review choice onto a ledger the new session already has" '[ "$(psstart D2 clear CLAUDE_PID=6565)" = 0 ] && [ ! -e "$S/D2/REVIEW" ] && [ "$(cat "$S/D1/REVIEW")" = off ]'
rm -rf "$S"; mkdir -p "$S/notes" "$S/live" "$S/dead" "$S/odd/MODE"; echo x > "$S/notes/minutes.md"; echo memo > "$S/odd/MODE/memo"; printf "%s\n" "$DEAD" > "$S/odd/PID"; mkdir -p "$tmp/target"; printf quick > "$tmp/target/MODE"; ln -s "$tmp/target" "$S/lnk"; touch -t "$WEEK_OLD" "$tmp/target/MODE" "$tmp/target"; touch -h -t "$WEEK_OLD" "$S/lnk"; printf quick > "$S/live/MODE"; printf "%s\n" "$$" > "$S/live/PID"; printf quick > "$S/dead/MODE"; printf "%s\n" "$DEAD" > "$S/dead/PID"
touch -t "$WEEK_OLD" "$S/notes/minutes.md" "$S/notes" "$S/live/MODE" "$S/live/PID" "$S/live" "$S/dead/MODE" "$S/dead/PID" "$S/dead" "$S/odd/MODE/memo" "$S/odd/MODE" "$S/odd/PID" "$S/odd"
check "per session: a session start removes only its own files, and none behind a link or of a running Claude process" '[ "$(psstart G2 startup)" = 0 ] && [ "$(cat "$S/notes/minutes.md")" = x ] && [ "$(cat "$S/odd/MODE/memo")" = memo ] && [ ! -e "$S/odd/PID" ] && [ "$(cat "$tmp/target/MODE")" = quick ] && [ "$(readlink "$S/lnk")" = "$tmp/target" ] && [ "$(cat "$S/live/MODE")" = quick ] && [ "$(cat "$S/live/PID")" = "$$" ] && [ ! -e "$S/dead" ]'
mkdir -p "$S/W1"; printf quick > "$S/W1/MODE"; printf "%s\n" 6363 > "$S/W1/PID"; echo x > "$S/W1/minutes.md"
check "per session: a /clear moves the session files and leaves another file where it was" '[ "$(psstart W2 clear CLAUDE_PID=6363)" = 0 ] && [ "$(cat "$S/W2/MODE")" = quick ] && [ "$(cat "$S/W1/minutes.md")" = x ] && [ ! -e "$S/W1/PID" ]'
mkdir -p "$tmp/target2"; printf quick > "$tmp/target2/MODE"; printf "%s\n" 6464 > "$tmp/target2/PID"; ln -s "$tmp/target2" "$S/lnk2"
check "per session: a /clear takes nothing from behind a link" '[ "$(psstart L9 clear CLAUDE_PID=6464)" = 0 ] && [ "$(cat "$tmp/target2/MODE")" = quick ] && [ ! -e "$S/L9/MODE" ]'
tv="$tmp/v1s"; v1 "$tv" routed; mkdir -p "$tv/.claude/briefs"; echo b > "$tv/.claude/briefs/one.md"; echo b > "$tv/.claude/briefs/two.md"
VL() { (cd "$tv" && env "${CLEAN[@]}" CLAUDE_PROJECT_DIR="$tv" CLAUDE_CODE_SESSION_ID="$1" node "$HOOKS/ledger.mjs" "${@:2}" 2>&1) || true; }
VL "" init --brief .claude/briefs/one.md --mode build --goal g >/dev/null
check "per session: on a version 1 config a session that starts another ledger leaves the checkout pointer" 'VL X init --brief .claude/briefs/two.md --mode build --goal g | grep -q started && [ "$(cat "$tv/.claude/briefs/ACTIVE")" = .claude/briefs/one.ledger.json ] && [ "$(cat "$tv/.claude/briefs/sessions/X/ACTIVE")" = .claude/briefs/two.ledger.json ]'

check "per session: on a version 1 config another spelling of the checkout ledger moves it to the session" '[ ! -e "$tv/.claude/briefs/ONE.md" ] || { VL Y init --brief .claude/briefs/ONE.md --mode build --goal g | grep -q resumed && [ ! -e "$tv/.claude/briefs/ACTIVE" ] && [ "$(cat "$tv/.claude/briefs/sessions/Y/ACTIVE")" = .claude/briefs/ONE.ledger.json ]; }'
echo b > "$tv/.claude/briefs/three.md"; VL "" init --brief .claude/briefs/three.md --mode build --goal g >/dev/null
check "per session: on a version 1 config a session that already has a ledger still takes the checkout one off the checkout pointer" 'VL X init --brief .claude/briefs/three.md --mode build --goal g | grep -q resumed && [ ! -e "$tv/.claude/briefs/ACTIVE" ] && [ "$(cat "$tv/.claude/briefs/sessions/X/ACTIVE")" = .claude/briefs/three.ledger.json ]'
rm -rf "$S" "$sp/.claude/briefs/ACTIVE"; PL "" init --brief .claude/briefs/one.md --mode build --goal g >/dev/null
check "per session: on a version 2 config another spelling of the checkout ledger moves it to the session too" '[ ! -e "$sp/.claude/briefs/ONE.md" ] || { PL Z init --brief .claude/briefs/ONE.md --mode build --goal g | grep -q resumed && [ ! -e "$sp/.claude/briefs/ACTIVE" ] && [ "$(cat "$S/Z/ACTIVE")" = .claude/briefs/ONE.ledger.json ]; }'

rm -rf "$S" "$sp/.claude/briefs/ACTIVE"; PL "" init --brief .claude/briefs/one.md --mode build --goal g >/dev/null; mkdir -p "$S/E1"; : > "$S/E1/ACTIVE"
check "per session: an empty pointer of its own, as the pane writes it, takes a session off the checkout ledger" '[ "$(psedit E2)" = 2 ] && [ "$(psedit E1)" = 0 ] && [ "$(psbuild E1)" = 0 ] && PL E1 resume | grep -q "no active ledger"'

# init in a session aiven-ai-gateway launched: the launcher sets the gateway, the tier models and the session's model
lrender() { ANTHROPIC_BASE_URL=https://ai.aiven.io ANTHROPIC_AUTH_TOKEN="${LTOKEN-}" ANTHROPIC_DEFAULT_OPUS_MODEL="${LOPUS-l-opus}" ANTHROPIC_DEFAULT_FABLE_MODEL=l-fable ANTHROPIC_DEFAULT_SONNET_MODEL=l-sonnet ANTHROPIC_DEFAULT_HAIKU_MODEL=l-haiku node skills/init/render.mjs --status-line off "$@"; }
envkeys() { node -e "const e=(JSON.parse(require('fs').readFileSync('$1/.claude/settings.local.json','utf8'))||{}).env||{};console.log(Object.keys(e).sort().join())"; }
ln1="$tmp/ln1"; mkdir -p "$ln1"
lrender --project "$ln1" --base-url https://ai.aiven.io --default-mode direct --review off $ALL > /dev/null 2> "$tmp/ln1.err"
check "launched session starting in direct gets no settings file and an empty record" '[ ! -e "$ln1/.claude/settings.local.json" ] && cfg_is "$ln1" "JSON.stringify(c.env)===\"{}\"&&c.models.builder===\"c\""'
check "launched session is told what init left to the launcher" 'grep -qxF "note: aiven-ai-gateway launched this session and sets the gateway, the model of each tier (opus, fable, sonnet, haiku), this session'"'"'s own model. Init leaves those to the launcher and writes none of them to .claude/settings.local.json; the seven roles run on the aliases above" "$tmp/ln1.err"'
check "launched session's block names no alias for a tier or for the session" 'grep -qF "| \`haiku\` | the launcher'"'"'s \`haiku\` model |" "$ln1/CLAUDE.local.md" && grep -qF "| \`opus\` or \`fable\` | the launcher'"'"'s model for each |" "$ln1/CLAUDE.local.md" && grep -qF "The main session runs on the model the launcher set" "$ln1/CLAUDE.local.md" && grep -qF "and the launcher maps each tier to a gateway model" "$ln1/CLAUDE.local.md" && ! grep -q "/model a\b" "$ln1/CLAUDE.local.md" && grep -q "| \`builder\` | c |" "$ln1/CLAUDE.local.md"'
check "launched session's architect names the sonnet tier without init's alias for it" 'grep -qF "\`model: sonnet\`" "$ln1/.claude/agents/architect.md" && ! grep -q "(c here)" "$ln1/.claude/agents/architect.md"'
check "launched session's dry run shows main as the launcher's" 'lrender --project "$ln1" --base-url https://ai.aiven.io --dry-run 2>/dev/null | grep -qxE "main +\(launcher\) +the session keeps the model the launcher set" && ! lrender --project "$ln1" --base-url https://ai.aiven.io --dry-run 2>/dev/null | grep -qE "^main +a "'
check "launched project gives an unpinned agent its tier from the session" 'HOOK_CWD="$ln1" pinj "$NOMODEL" ANTHROPIC_DEFAULT_SONNET_MODEL=l-sonnet | upd "u.model===\"sonnet\"&&o.additionalContext.includes(\"(l-sonnet)\")"'
ln2="$tmp/ln2"; mkdir -p "$ln2"
lrender --project "$ln2" --base-url https://ai.aiven.io --default-mode auto --review off $ALL > /dev/null 2>&1
check "launched session starting in auto gets its router and nothing else" '[ "$(envkeys "$ln2")" = ANTHROPIC_MODEL ] && envj "$ln2" "e.ANTHROPIC_MODEL===\"a\""'
ln3="$tmp/ln3"; mkdir -p "$ln3/.claude"; echo '{"env":{"KEEP":"1"}}' > "$ln3/.claude/settings.local.json"
render --project "$ln3" --base-url https://ai.aiven.io --default-mode direct --review off $ALL > /dev/null 2>&1
check "outside the launcher init writes the gateway, the tiers and the session's model as before" '[ "$(envkeys "$ln3")" = ANTHROPIC_BASE_URL,ANTHROPIC_DEFAULT_FABLE_MODEL,ANTHROPIC_DEFAULT_HAIKU_MODEL,ANTHROPIC_DEFAULT_OPUS_MODEL,ANTHROPIC_DEFAULT_SONNET_MODEL,ANTHROPIC_MODEL,KEEP ]'
lrender --project "$ln3" --base-url https://ai.aiven.io > /dev/null 2>&1
check "launched rerun takes back the keys an earlier init wrote and keeps the user's" '[ "$(envkeys "$ln3")" = KEEP ]'
ln4="$tmp/ln4"; mkdir -p "$ln4"
render --project "$ln4" --base-url https://ai.aiven.io --default-mode direct --review off $ALL > /dev/null 2>&1
lrender --project "$ln4" --base-url https://ai.aiven.io > "$tmp/ln4.out" 2>&1
check "launched rerun removes a settings file that held only init's keys" '[ ! -e "$ln4/.claude/settings.local.json" ] && grep -qxF "removed $ln4/.claude/settings.local.json" "$tmp/ln4.out"'
ln5="$tmp/ln5"; mkdir -p "$ln5"
LOPUS="" lrender --project "$ln5" --base-url https://ai.aiven.io --default-mode direct --review off $ALL > /dev/null 2> "$tmp/ln5.err"
check "launched session that lacks a tier model gets all four tiers from init" '[ "$(envkeys "$ln5")" = ANTHROPIC_DEFAULT_FABLE_MODEL,ANTHROPIC_DEFAULT_HAIKU_MODEL,ANTHROPIC_DEFAULT_OPUS_MODEL,ANTHROPIC_DEFAULT_SONNET_MODEL ] && envj "$ln5" "e.ANTHROPIC_DEFAULT_OPUS_MODEL===\"b\"&&e.ANTHROPIC_DEFAULT_SONNET_MODEL===\"c\"" && grep -q "sets the gateway, this session" "$tmp/ln5.err" && grep -q "(c here)" "$ln5/.claude/agents/architect.md"'
ln6="$tmp/ln6"; mkdir -p "$ln6"
LTOKEN=sk-exported lrender --project "$ln6" --base-url https://ai.aiven.io --default-mode direct --review off $ALL > /dev/null 2> "$tmp/ln6.err"
check "session with an exported token is not the launcher's: init writes every key" '[ "$(envkeys "$ln6")" = ANTHROPIC_BASE_URL,ANTHROPIC_DEFAULT_FABLE_MODEL,ANTHROPIC_DEFAULT_HAIKU_MODEL,ANTHROPIC_DEFAULT_OPUS_MODEL,ANTHROPIC_DEFAULT_SONNET_MODEL,ANTHROPIC_MODEL ] && ! grep -q "aiven-ai-gateway launched" "$tmp/ln6.err"'
check "launched session on a Claude plan is not the launcher's either" 'lrender --project "$tmp/ln7" --backend native --default-mode direct --preset recommended --dry-run 2>"$tmp/ln7.err" | grep -qE "^main +sonnet +recommended, claude tiers$" && ! grep -q "aiven-ai-gateway launched" "$tmp/ln7.err"'

# a built-in candidate is a family, and the newest version the gateway serves is taken
fam="$tmp/fam.json"
node -e 'const m=(id,i=0.5,o=1,c=200000)=>({id,context_window_tokens:c,input_usd_per_million_tokens:i,output_usd_per_million_tokens:o});console.log(JSON.stringify({data:[m("claude-sonnet-5"),m("claude-sonnet-5-5"),m("claude-opus-5-5"),m("claude-haiku-5-5"),m("gpt-6-astra"),m("gpt-6.2-astra",1,2,400000),m("gpt-6.2-sol",3,12,400000),m("deepseek-v4.1-flash-1017"),m("deepseek-v4.1-flash"),{id:"gemini-4-neon"}]}))' > "$fam"
render --project "$tmp/fam1" --base-url u --preset recommended --model-info "$fam" --dry-run > "$tmp/fam1.out" 2>/dev/null
check "preset takes the newest version of each family the gateway serves" 'grep -qE "^main +claude-sonnet-5-5 +recommended, built-in list$" "$tmp/fam1.out" && grep -qE "^cross-reviewer +gpt-6.2-astra +recommended, built-in list$" "$tmp/fam1.out" && grep -qE "^architect +claude-opus-5-5 +recommended, built-in list$" "$tmp/fam1.out"'
check "of one version, the alias with no snapshot date is taken" 'grep -qE "^builder +deepseek-v4.1-flash +recommended, built-in list$" "$tmp/fam1.out"'
node -e 'const j=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));j.data=j.data.filter(m=>m.id!=="deepseek-v4.1-flash").concat({id:"deepseek-v4.1-flash-0915"},{id:"deepseek-v4-flash-1201"});console.log(JSON.stringify(j))' "$fam" > "$tmp/fam2.json"
check "of dated snapshots only, the newest version wins, then the later date" 'render --project "$tmp/fam2" --base-url u --preset recommended --model-info "$tmp/fam2.json" --dry-run 2>/dev/null | grep -qE "^builder +deepseek-v4.1-flash-1017 +recommended, built-in list$"'
check "an alias the gateway serves under the candidate's own name wins over its family" 'echo "{\"data\":[{\"model_name\":\"claude-haiku\"},{\"model_name\":\"claude-haiku-9\"}]}" > "$tmp/fam3.json" && render --project "$tmp/fam3" --base-url u --preset recommended --architect claude-haiku --reasoner claude-haiku --cross-reviewer claude-haiku --judge claude-haiku --model-info "$tmp/fam3.json" --dry-run 2>/dev/null | grep -qE "^builder +claude-haiku +recommended, built-in list$"'

# --options: the aliases init offers per slot, so the session does not pick them from the full table
render --project "$tmp/opt1" --base-url u --preset recommended --builder claude-haiku-5-5 --model-info "$fam" --dry-run --options > "$tmp/opt1.out" 2>/dev/null
check "options list the pick first, then the slot's other recommendations, with price and context" 'grep -qxF "options builder: claude-haiku-5-5 (\$0.50 in / \$1.00 out per 1M, 200000 tokens); deepseek-v4.1-flash (\$0.50 in / \$1.00 out per 1M, 200000 tokens); claude-sonnet-5-5 (\$0.50 in / \$1.00 out per 1M, 200000 tokens)" "$tmp/opt1.out" && grep -qxF "options cross-reviewer: gpt-6.2-astra (\$1.00 in / \$2.00 out per 1M, 400000 tokens); gpt-6.2-sol (\$3.00 in / \$12.00 out per 1M, 400000 tokens)" "$tmp/opt1.out"'
check "options cover every slot once" '[ "$(grep -o "^options [a-z-]*" "$tmp/opt1.out" | sort | tr "\n" " ")" = "options architect options boilerplate-writer options builder options bulk-reader options cross-reviewer options judge options main options reasoner " ]'
check "a dry run without --options lists none" '! grep -q "^options " "$tmp/fam1.out"'
check "options on a Claude plan are the tiers, the pick first" 'render --project "$tmp/opt2" --backend native --preset recommended --dry-run --options 2>/dev/null | grep -qxF "options architect: fable; opus; sonnet"'
check "options leave out the session's model when the launcher sets it" 'lrender --project "$tmp/opt3" --base-url https://ai.aiven.io --preset recommended --model-info "$fam" --dry-run --options 2>/dev/null > "$tmp/opt3.out" && ! grep -q "^options main:" "$tmp/opt3.out" && [ "$(grep -c "^options " "$tmp/opt3.out")" = 7 ]'
check "--options without --dry-run or without the model list is refused, and nothing is written" '! render --project "$tmp/opt4" --base-url u --preset recommended --model-info "$fam" --options >/dev/null 2>"$tmp/opt4.err" && grep -q -e "--options belongs to --dry-run" "$tmp/opt4.err" && [ ! -e "$tmp/opt4/.claude" ] && ! render --project "$ln3" --base-url u --dry-run --options >/dev/null 2>"$tmp/opt5.err" && grep -q -e "--options needs --model-info" "$tmp/opt5.err"'
check "skill saves the model list without printing the table, and prints it only when asked" 'grep -qF "models.mjs\" --json > \"\$f\" && node" "$skill" && grep -qF -e "--table \"\$f\" > /dev/null && echo \"saved: \$f\"" "$skill" && [ "$(grep -F "echo \"saved: \$f\"" "$skill" | grep -o "skills/init/models.mjs\"" | wc -l | tr -d " ")" = 2 ] && ! grep -qF -e "--table \"\$f\" &&" "$skill" && grep -qF "\`Show all models\`" "$skill" && grep -qF -e "--dry-run --options" "$skill"'

# what an older init displaced stays the user's through later runs in a launched session
ln8="$tmp/ln8"; mkdir -p "$ln8/.claude"; echo '{"env":{"ANTHROPIC_BASE_URL":"https://ai.aiven.io","KEEP":"1"}}' > "$ln8/.claude/settings.local.json"
render --project "$ln8" --base-url https://ai.aiven.io --default-mode direct --review off $ALL > /dev/null 2>&1
lrender --project "$ln8" --base-url https://ai.aiven.io > /dev/null 2>&1; lrender --project "$ln8" --base-url https://ai.aiven.io > /dev/null 2>&1
check "launched reruns keep a gateway url that was the user's before init" '[ "$(envkeys "$ln8")" = ANTHROPIC_BASE_URL,KEEP ] && envj "$ln8" "e.ANTHROPIC_BASE_URL===\"https://ai.aiven.io\""'
check "and the removal after them leaves it" 'render --project "$ln8" --remove >/dev/null 2>&1 && [ "$(envkeys "$ln8")" = ANTHROPIC_BASE_URL,KEEP ] && envj "$ln8" "e.ANTHROPIC_BASE_URL===\"https://ai.aiven.io\"&&e.KEEP===\"1\""'
node -e 'const j=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));j.data=j.data.filter(m=>!/astra/.test(m.id)).concat({id:"gpt-6.2-astra-2026-12-10"},{id:"gpt-6.2-astra-2027-01-05"});console.log(JSON.stringify(j));j.data.push({id:"gpt-6.2-astra"});require("fs").writeFileSync(process.argv[2],JSON.stringify(j))' "$fam" "$tmp/fam5.json" > "$tmp/fam4.json"
check "a snapshot date written with hyphens is a date: the later one wins, and the alias with none before both" 'render --project "$tmp/fam4" --base-url u --preset recommended --model-info "$tmp/fam4.json" --dry-run 2>/dev/null | grep -qE "^cross-reviewer +gpt-6.2-astra-2027-01-05 +recommended" && render --project "$tmp/fam5" --base-url u --preset recommended --model-info "$tmp/fam5.json" --dry-run 2>/dev/null | grep -qE "^cross-reviewer +gpt-6.2-astra +recommended"'
echo '{"data":[{"model_name":"claude-haiku"},{"model_name":"claude-opus"},{"model_name":"verda"},{"model_name":"gpt-terra"},{"model_name":"deepseek-flash","model_info":{"gateway_router":{"builder":1}}},{"model_name":"aiven-model","model_info":{"gateway_router":{"builder":2}}},{"model_name":"glm-fast","model_info":{"gateway_router":{"builder":3}}}]}' > "$tmp/optauto.json"
check "options leave out an auto-router the gateway tags for a slot" 'render --project "$tmp/opt6" --base-url u --preset recommended --model-info "$tmp/optauto.json" --dry-run --options 2>/dev/null > "$tmp/opt6.out" && grep "^options builder:" "$tmp/opt6.out" | grep -q "deepseek-flash.*glm-fast" && ! grep -q "aiven-model" "$tmp/opt6.out"'

mkdir -p "$tmp/ln13"
check "launched session asked for another gateway is told --base-url was not applied, and neither url is printed" 'lrender --project "$tmp/ln13" --base-url "https://other.example/?key=s3cret" --default-mode direct --review off $ALL >"$tmp/ln13.out" 2>&1 && grep -q "note: --base-url is not the gateway this session was launched on" "$tmp/ln13.out" && ! grep -q "s3cret\|other\.example\|ai\.aiven\.io" "$tmp/ln13.out" && [ ! -e "$tmp/ln13/.claude/settings.local.json" ] && cfg_is "$tmp/ln13" "c.models.builder===\"c\"" && ! grep -q "is not the gateway" "$tmp/ln1.err"'

[ "$fail" = 0 ] && echo "all tests passed"
exit "$fail"

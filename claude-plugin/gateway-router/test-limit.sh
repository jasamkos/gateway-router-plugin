#!/usr/bin/env bash
# limit-router: usage budget, Claude/Codex split, handoff, notifications, status line, PowerShell gates.
# Runs beside test.sh with the same conventions: fixtures in a temp dir, a scrubbed env, one ok/FAIL line each.
set -euo pipefail
cd "$(dirname "$0")"

fail=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export GATEWAY_ROUTER_USAGE_FILE="$tmp/usage.json" CODEX_HOME="$tmp/codex-home"
HOOKS="$PWD/hooks"
CLEAN=(-u CLAUDE_PROJECT_DIR -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID -u ANTHROPIC_MODEL -u ANTHROPIC_DEFAULT_OPUS_MODEL -u ANTHROPIC_DEFAULT_SONNET_MODEL -u ANTHROPIC_DEFAULT_HAIKU_MODEL -u ANTHROPIC_DEFAULT_FABLE_MODEL -u GATEWAY_ROUTER_GATES -u CLAUDE_CONFIG_DIR -u GATEWAY_ROUTER_ALLOW_ANY_AGENT -u GATEWAY_ROUTER_NOTIFY_DRY)
check() {
  if eval "$2"; then echo "ok   limit $1"; else echo "FAIL limit $1"; fail=1; fi
}
NOW=$(date +%s)
# usage <5h pct> [resets in s] [ts age in s] [exhausted]: the account-wide record the status line writes.
usage() {
  local ex=""
  [ "${4:-}" = exhausted ] && ex=',"exhausted":true'
  printf '{"claude":{"five_hour":{"pct":%s,"resets_at":%s},"seven_day":{"pct":10,"resets_at":%s},"ts":%s%s}}' \
    "$1" "$((NOW + ${2:-10800}))" "$((NOW + 400000))" "$((NOW - ${3:-0}))" "$ex" > "$GATEWAY_ROUTER_USAGE_FILE"
}
render() { node skills/init/render.mjs "$@"; }
gitrepo() { mkdir -p "$1" && git -C "$1" init -q -b main && git -C "$1" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m init; }
B="$HOOKS/budget.mjs"
bj() { node --input-type=module -e "import * as b from '$B'; $1"; }

# --- budget levels -------------------------------------------------------------------------
lvl() { bj "const r=b.levelOf($1, b.budgetSettings(null), ${2:-Date.now()}, {staleMinutes: ${3:-null}}); process.stdout.write(r.level)"; }
W() { printf '{five_hour:{pct:%s,resets_at:%s},seven_day:{pct:%s,resets_at:%s},ts:%s}' "$1" "$((NOW + ${2:-10800}))" "${3:-10}" "$((NOW + 400000))" "$NOW"; }
check "69% of 5h is ok, 70 tight, 85 low, 98 exhausted" '[ "$(lvl "$(W 69)")" = ok ] && [ "$(lvl "$(W 70)")" = tight ] && [ "$(lvl "$(W 85)")" = low ] && [ "$(lvl "$(W 98)")" = exhausted ]'
check "the weekly window counts too, with its own thresholds" '[ "$(lvl "$(W 10 10800 80)")" = tight ] && [ "$(lvl "$(W 10 10800 91)")" = low ]'
check "low close to the reset reads as tight: the rest may be spent" '[ "$(lvl "$(W 90 600)")" = tight ]'
check "a window whose reset has passed is ok" '[ "$(lvl "$(W 99 -60)")" = ok ]'
check "an exhausted mark ends with the 5-hour reset, even while the week is tight" '[ "$(lvl "{five_hour:{pct:99,resets_at:$((NOW - 60))},seven_day:{pct:85,resets_at:$((NOW + 400000))},exhausted:true,ts:$((NOW - 3600))}")" = tight ]'
check "a mark whose recorded reset is older than the mark holds for one 5-hour window" '[ "$(lvl "{five_hour:{pct:40,resets_at:$((NOW - 7200))},exhausted:true,ts:$((NOW - 60))}")" = exhausted ] && [ "$(lvl "{five_hour:{pct:40,resets_at:$((NOW - 30000))},exhausted:true,ts:$((NOW - 18060))}")" = ok ]'
check "an exhausted mark holds until its reset passes" '[ "$(lvl "{five_hour:{pct:50,resets_at:$((NOW + 600))},exhausted:true,ts:$NOW}")" = exhausted ] && [ "$(lvl "{five_hour:{pct:50,resets_at:$((NOW - 1))},exhausted:true,ts:$((NOW - 3600))}")" = ok ]'
check "stale usage is unknown, no usage is unknown" '[ "$(lvl "{five_hour:{pct:50},ts:$((NOW - 3600))}" Date.now\(\) 10)" = unknown ] && [ "$(lvl null)" = unknown ]'
check "thresholds come from the config" '[ "$(bj "process.stdout.write(b.levelOf({five_hour:{pct:60},ts:$NOW}, b.budgetSettings({budget:{five_hour:{tight:50}}})).level)")" = tight ]'
check "Codex is not approved unless the config says so" 'bj "const p=b.providers({}); process.exit(p.codex.approved===false && p.claude.approved ? 0 : 1)" && bj "process.exit(b.providers({providers:{codex:{approved:\"yes\"}}}).codex.approved===false ? 0 : 1)"'

# --- Codex usage (best effort, from its session logs) ------------------------------------------
check "no Codex logs: no usage" 'bj "process.exit(b.codexUsage() === null ? 0 : 1)"'
mkdir -p "$CODEX_HOME/sessions/2026/12/10" "$CODEX_HOME/sessions/2026/12/11"
echo '{"timestamp":"2026-12-10T10:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":99}}}}' > "$CODEX_HOME/sessions/2026/12/10/rollout-a.jsonl"
TS=$(node -e 'console.log(new Date().toISOString())')
printf '%s\n%s\nnot json\n' \
  "{\"timestamp\":\"$TS\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"rate_limits\":{\"primary\":{\"used_percent\":12,\"window_minutes\":300,\"resets_in_seconds\":3600}}}}" \
  "{\"timestamp\":\"$TS\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"rate_limits\":{\"primary\":{\"used_percent\":40,\"window_minutes\":300,\"resets_in_seconds\":3600},\"secondary\":{\"used_percent\":7,\"window_minutes\":10080,\"resets_in_seconds\":90000}}}}" \
  > "$CODEX_HOME/sessions/2026/12/11/rollout-b.jsonl"
check "the newest log's last rate limits are read" 'bj "const u=b.codexUsage(); process.exit(u.five_hour.pct===40 && u.seven_day.pct===7 && u.five_hour.resets_at>Date.now()/1000 ? 0 : 1)"'
mkdir -p "$CODEX_HOME/sessions/2026/12/12"; echo '{"type":"session_meta","payload":{}}' > "$CODEX_HOME/sessions/2026/12/12/rollout-new.jsonl"
check "a new session with no limits yet does not hide an earlier session's" 'bj "const u=b.codexUsage(); process.exit(u && u.five_hour.pct===40 ? 0 : 1)"'
rm -rf "$CODEX_HOME/sessions/2026/12/12"

# --- status line -----------------------------------------------------------------------------
sl="$tmp/sl"; mkdir -p "$sl/.claude"; echo '{"version":2}' > "$sl/.claude/gateway-router.json"
STATUS="{\"workspace\":{\"project_dir\":\"$sl\"},\"rate_limits\":{\"five_hour\":{\"used_percentage\":62,\"resets_at\":$((NOW + 3600))},\"seven_day\":{\"used_percentage\":30,\"resets_at\":$((NOW + 400000))}}}"
check "the status line saves usage account-wide and in the project, and shows it" 'out=$(env "${CLEAN[@]}" node "$HOOKS/usage-capture.mjs" <<<"$STATUS") && [[ "$out" == "claude 5h 62%"* ]] && node -e "const u=require(\"$GATEWAY_ROUTER_USAGE_FILE\").claude,m=require(\"$sl/.claude/briefs/USAGE.json\").claude;process.exit(u.five_hour.pct===62&&u.seven_day.pct===30&&m.five_hour.pct===62?0:1)"'
check "a status JSON with no rate limits saves nothing and still prints" 'rm -f "$GATEWAY_ROUTER_USAGE_FILE"; env "${CLEAN[@]}" node "$HOOKS/usage-capture.mjs" <<<"{\"workspace\":{\"project_dir\":\"$sl\"}}" >/dev/null && [ ! -e "$GATEWAY_ROUTER_USAGE_FILE" ]'
echo '{"version":2,"statusLine":{"installed":true,"wrapped":"echo my-line"}}' > "$sl/.claude/gateway-router.json"
check "a status line the project had runs first, the budget after it" '[ "$(env "${CLEAN[@]}" node "$HOOKS/usage-capture.mjs" <<<"$STATUS")" = "my-line | claude 5h 62% ↻$(node -e "console.log(new Date(($NOW+3600)*1000).toLocaleTimeString([], {hour: \"2-digit\", minute: \"2-digit\"}))") (ok)" ]'
check "garbage in still prints a line" 'env "${CLEAN[@]}" CLAUDE_PROJECT_DIR="$sl" node "$HOOKS/usage-capture.mjs" <<<"not json" | grep -q "my-line"'

# --- init: providers, notifications, status line ----------------------------------------------
lp="$tmp/lp"; gitrepo "$lp"
check "init refuses a Codex model without approving Codex" '! render --project "$lp" --backend native --codex off --codex-model gpt-x >/dev/null 2>&1'
check "init refuses a short ntfy topic" '! render --project "$lp" --backend native --ntfy abc >/dev/null 2>&1'
check "the dry run shows the providers, notify and the usage line" 'render --project "$lp" --backend native --preset recommended --codex on --dry-run 2>/dev/null | grep -qE "^codex +approved \(its default model\)$"'
check "native recommends sonnet for building" 'render --project "$lp" --backend native --preset recommended --dry-run 2>/dev/null | grep -qE "^builder +sonnet +recommended"'
mkdir -p "$lp/.claude"; echo '{"statusLine":{"type":"command","command":"bash ~/my-status.sh"},"permissions":{"allow":["Bash(ls)"]}}' > "$lp/.claude/settings.local.json"
render --project "$lp" --backend native --preset recommended --default-mode auto --review on --codex on --codex-model gpt-5-codex --ntfy lr-test-topic > "$tmp/lp.out" 2>&1
check "init records Codex approval, its model and the topic" 'node -e "const c=require(\"$lp/.claude/gateway-router.json\");process.exit(c.providers.codex.approved===true&&c.providers.codex.model===\"gpt-5-codex\"&&c.notify.ntfy===\"lr-test-topic\"?0:1)"'
check "init installs the usage line and keeps the user's as wrapped" 'node -e "const s=require(\"$lp/.claude/settings.local.json\"),c=require(\"$lp/.claude/gateway-router.json\");process.exit(s.statusLine.command.includes(\"usage-status.mjs\")&&s.permissions.allow[0]===\"Bash(ls)\"&&c.statusLine.wrapped===\"bash ~/my-status.sh\"&&c.statusLine.localBefore.command===\"bash ~/my-status.sh\"?0:1)" && grep -q "kept your status line" "$tmp/lp.out"'
check "init writes the handoff and status shims, and git ignores them" '[ -f "$lp/.claude/handoff.mjs" ] && [ -f "$lp/.claude/usage-status.mjs" ] && grep -qx "/.claude/handoff.mjs" "$lp/.git/info/exclude" && grep -qx "/.claude/usage-status.mjs" "$lp/.git/info/exclude"'
check "the block tells the session about the budget and the approved Codex" 'grep -q "### Budget and the Claude/Codex split" "$lp/CLAUDE.local.md" && grep -q "Codex (the user.s ChatGPT plan) is approved on .gpt-5-codex." "$lp/CLAUDE.local.md"'
check "the Codex review paragraph is in the cross-reviewer, for Claude only" 'grep -q "claude-only:start" "$lp/.claude/agents/cross-reviewer.md" && grep -q "plan-budget" "$lp/.claude/agents/architect.md"'
check "the session and the reviewer are told to run handoffs in the background" 'grep -q "run_in_background" "$lp/CLAUDE.local.md" && grep -q "run_in_background" "$lp/.claude/agents/cross-reviewer.md"'
render --project "$lp" --backend native > /dev/null 2>&1
check "a rerun keeps every limit-router choice and the wrapped line" 'node -e "const c=require(\"$lp/.claude/gateway-router.json\");process.exit(c.providers.codex.approved&&c.providers.codex.model===\"gpt-5-codex\"&&c.notify.ntfy===\"lr-test-topic\"&&c.statusLine.wrapped===\"bash ~/my-status.sh\"?0:1)"'
check "the status shim prints a line in the project" '(cd "$lp" && env "${CLEAN[@]}" node .claude/usage-status.mjs <<<"{\"workspace\":{\"project_dir\":\"$lp\"}}") | grep -q .'

# --- ledger: provider, split, pause ------------------------------------------------------------
L() { (cd "$lp" && env "${CLEAN[@]}" CLAUDE_CODE_SESSION_ID=S1 node .claude/ledger.mjs "$@"); }
mkdir -p "$lp/.claude/briefs"; echo brief > "$lp/.claude/briefs/f.md"
L init --brief .claude/briefs/f.md --mode build --goal "feature" >/dev/null
check "add-task takes a provider and refuses an unknown one" 'L add-task --id T1 --goal g --criterion c --check "test -f ok.txt" --mutation "test -f nope.txt" --effort high >/dev/null && L add-task --id T2 --goal g --criterion c --check "true" --mutation "false" --effort low >/dev/null && L add-task --id T3 --goal g --criterion c --check judge --provider claude >/dev/null && ! L add-task --id T4 --goal g --criterion c --check judge --provider gemini 2>/dev/null && L task T1 | grep -q "\"provider\": \"auto\""'
usage 90
check "plan-budget: Claude low sends auto tasks to Codex, keeps a set provider" 'L plan-budget > "$tmp/pb.out" && grep -q "T1 -> codex (Claude is low)" "$tmp/pb.out" && grep -q "T3 -> claude (set on the task)" "$tmp/pb.out" && grep -q "^Claude: low: 90% of 5h" "$tmp/pb.out"'
usage 75
check "plan-budget: Claude tight sends small tasks to Codex, big ones where there is more room" 'L plan-budget > "$tmp/pb2.out" && grep -q "T2 -> codex (Claude is tight; small task)" "$tmp/pb2.out" && grep -q "T1 -> codex (big task, more room on Codex)" "$tmp/pb2.out"'
check "plan-budget --apply sets auto tasks only, and resume shows it" 'L plan-budget --apply | grep -q "Applied to 2 auto task" && L task T2 | grep -q "\"provider\": \"codex\"" && L task T3 | grep -q "\"provider\": \"claude\"" && L resume | grep -q "provider codex"'
check "provider reassigns a task, never a review gate" 'L provider T2 claude | grep -q "T2 -> claude" && ! L provider REVIEW-DIFF codex 2>/dev/null'
check "a provider plan-budget chose is re-planned later; one set by hand is not" 'L provider T2 auto >/dev/null && usage 50 && L plan-budget --apply >/dev/null && L task T2 | grep -q "\"provider_by\": \"plan\"" && usage 90 && L plan-budget > "$tmp/pb3.out" && grep -q "T2 -> codex (Claude is low)" "$tmp/pb3.out" && grep -q "T3 -> claude (set on the task)" "$tmp/pb3.out"'
check "pause defaults to the next Claude reset; resume says so; unpause clears it" 'L pause | grep -q "paused until" && L resume | grep -q "^Paused until" && L unpause | grep -q resumed && ! L resume | grep -q "^Paused until"'
check "a pause whose time has passed is over: resume no longer shows it" 'L pause --until "$(node -e "console.log(new Date(Date.now()-60000).toISOString())")" >/dev/null && ! L resume | grep -q "^Paused until" && L unpause >/dev/null'
check "pause takes HH:MM and refuses nonsense" 'L pause --until 23:59 --reason test | grep -q "paused until" && ! L pause --until soon 2>/dev/null && L unpause >/dev/null'
SP() { node --input-type=module -e "import {splitPlan} from '$HOOKS/ledger.mjs'; const r=splitPlan({tasks:[{id:'T9',status:'todo',provider:'auto',check:'true',effort:'low'}]}, {claude:{level:'$1'},codex:{level:'$2'}}); process.stdout.write(r[0].provider)"; }
check "split: a short Claude never hands work to a Codex that is short too" '[ "$(SP low ok)" = codex ] && [ "$(SP low low)" = claude ] && [ "$(SP low exhausted)" = claude ] && [ "$(SP exhausted low)" = codex ] && [ "$(SP exhausted exhausted)" = claude ] && [ "$(SP ok exhausted)" = claude ]'

# --- model-pin-gate: budget ---------------------------------------------------------------------
pin() { (cd "$lp" && env "${CLEAN[@]}" CLAUDE_CODE_SESSION_ID=S1 "${@:2}" node "$HOOKS/model-pin-gate.mjs" <<<"$1"); }
pin_exit() { local got=0; pin "$@" >/dev/null 2>"$tmp/pin.err" || got=$?; echo "$got"; }
builder() { printf '{"tool_name":"Agent","session_id":"S1","tool_input":{"subagent_type":"builder","prompt":"Ledger-Task: %s\\nbuild it"}}' "$1"; }
L provider T1 auto >/dev/null; L provider T2 codex >/dev/null
usage 50
check "ok budget: a builder on an auto task runs at the task's effort" 'pin "$(builder T1)" | node -e "const u=JSON.parse(require(\"fs\").readFileSync(0,\"utf8\")).hookSpecificOutput.updatedInput;process.exit(u.effort===\"high\"?0:1)"'
check "a task assigned to Codex never goes to a Claude builder" '[ "$(pin_exit "$(builder T2)")" = 2 ] && grep -q "node .claude/handoff.mjs codex --task T2" "$tmp/pin.err"'
mkdir -p "$CODEX_HOME/sessions/2026/12/13"; printf '{"timestamp":"%s","payload":{"rate_limits":{"primary":{"used_percent":99,"resets_in_seconds":3600}}}}\n' "$TS" > "$CODEX_HOME/sessions/2026/12/13/rollout-x.jsonl"
check "a Codex task while Codex is exhausted is not sent to a handoff that would refuse it" '[ "$(pin_exit "$(builder T2)")" = 2 ] && grep -q "provider T2 claude" "$tmp/pin.err" && grep -q "ledger.mjs pause" "$tmp/pin.err" && ! grep -q "^Run: node .claude/handoff.mjs" "$tmp/pin.err"'
rm -rf "$CODEX_HOME/sessions/2026/12/13"
usage 75
check "tight budget: effort one level down, and the reason says why" 'pin "$(builder T1)" | node -e "const o=JSON.parse(require(\"fs\").readFileSync(0,\"utf8\")).hookSpecificOutput;process.exit(o.updatedInput.effort===\"medium\"&&o.additionalContext.includes(\"Claude budget tight\")?0:1)"'
check "an effort the dispatcher passed is kept even when tight: nothing to rewrite" '[ -z "$(pin "{\"tool_name\":\"Agent\",\"session_id\":\"S1\",\"tool_input\":{\"subagent_type\":\"builder\",\"effort\":\"max\",\"prompt\":\"Ledger-Task: T1\"}}")" ]'
usage 90
check "low budget with Codex approved: the build goes to Codex" '[ "$(pin_exit "$(builder T1)")" = 2 ] && grep -q "Hand this build to Codex: node .claude/handoff.mjs codex --task T1" "$tmp/pin.err"'
L provider T1 claude >/dev/null
check "low budget: a task set to claude still builds on Claude, at low effort" 'pin "$(builder T1)" | node -e "const u=JSON.parse(require(\"fs\").readFileSync(0,\"utf8\")).hookSpecificOutput.updatedInput;process.exit(u.effort===\"low\"?0:1)"'
L provider T1 auto >/dev/null
check "low budget: reading agents are not redirected" '[ "$(pin_exit "{\"tool_name\":\"Agent\",\"session_id\":\"S1\",\"tool_input\":{\"subagent_type\":\"bulk-reader\",\"prompt\":\"read\"}}")" = 0 ]'
check "low budget: a role with no effort of its own keeps its default" '! for r in architect judge cross-reviewer; do pin "{\"tool_name\":\"Agent\",\"session_id\":\"S1\",\"tool_input\":{\"subagent_type\":\"$r\",\"prompt\":\"x\"}}" 2>/dev/null || true; done | grep -q "\"effort\""'
check "the user escape skips the budget gate" '[ "$(pin_exit "$(builder T1)" GATEWAY_ROUTER_ALLOW_ANY_AGENT=1)" = 0 ]'
L add-task --id T7 --goal g --criterion c --check "true" --mutation "false" >/dev/null
DG() { (cd "$lp" && env "${CLEAN[@]}" CLAUDE_CODE_SESSION_ID=S1 "${@:2}" node "$HOOKS/dispatch-gate.mjs" <<<"$1" >/dev/null 2>&1) || true; }
stalled() { L task "$1" | grep -o '"dispatches_since_progress": [0-9]*' | grep -o '[0-9]*$'; }
check "a build the budget blocks is not counted against its task; one it lets through is" 'b=$(stalled T7); DG "$(builder T7)"; [ "$(stalled T7)" = "$b" ] && DG "$(builder T7)" GATEWAY_ROUTER_ALLOW_ANY_AGENT=1 && [ "$(stalled T7)" = "$((b + 1))" ]'
nc="$tmp/nc"; gitrepo "$nc"; render --project "$nc" --backend native --preset recommended --codex off --status-line off >/dev/null 2>&1
ncpin() { local got=0; (cd "$nc" && env "${CLEAN[@]}" node "$HOOKS/model-pin-gate.mjs" <<<"$1" >"$tmp/nc.out" 2>"$tmp/nc.err") || got=$?; echo "$got"; }
NCB='{"tool_name":"Agent","tool_input":{"subagent_type":"builder","prompt":"build"}}'
check "low budget without Codex: the build runs on Claude at low effort" '[ "$(ncpin "$NCB")" = 0 ] && grep -q "\"effort\":\"low\"" "$tmp/nc.out"'
usage 99 10800 0 exhausted
check "exhausted without Codex: the build is held with a pause instruction" '[ "$(ncpin "$NCB")" = 2 ] && grep -q "node .claude/ledger.mjs pause" "$tmp/nc.err"'
rm -f "$GATEWAY_ROUTER_USAGE_FILE"
check "no usage reported: nothing changes" '[ "$(ncpin "$NCB")" = 0 ] && ! grep -q "effort" "$tmp/nc.out"'

# --- handoff -------------------------------------------------------------------------------------
# A fake codex: records its arguments and prompt, writes the final message, and for a build creates ok.txt.
fake="$tmp/fake-codex"
cat > "$fake" <<'EOF'
#!/usr/bin/env node
const fs = require("fs");
const args = process.argv.slice(2);
const out = args[args.indexOf("--output-last-message") + 1];
const prompt = fs.readFileSync(0, "utf8");
fs.writeFileSync(process.env.FAKE_LOG, JSON.stringify({ args, prompt }));
if (args.includes("read-only")) fs.writeFileSync(out, "src/a.ts:1: MINOR: style. fix. evidence: cat\nVERDICT: approve\n");
else { if (process.env.FAKE_BUILD === "1") fs.writeFileSync("ok.txt", "x"); fs.writeFileSync(out, "built it"); }
EOF
chmod +x "$fake"
H() { (cd "$lp" && env "${CLEAN[@]}" CLAUDE_CODE_SESSION_ID=S1 GATEWAY_ROUTER_CODEX_BIN="$fake" FAKE_LOG="$tmp/fake.json" "${@:2}" node .claude/handoff.mjs codex $1); }
usage 50
check "handoff refuses where Codex is not approved, and runs nothing" '! (cd "$nc" && env "${CLEAN[@]}" GATEWAY_ROUTER_CODEX_BIN="$fake" FAKE_LOG="$tmp/never.json" node .claude/handoff.mjs codex --prompt-file /dev/null 2>"$tmp/h.err") && grep -q "not approved" "$tmp/h.err" && [ ! -e "$tmp/never.json" ]'
check "handoff needs exactly one of its modes" '! H "--task T1 --review" 2>/dev/null && ! H "" 2>/dev/null'
check "a Codex build that does not pass its check leaves the task open, checked and logged" '! H "--task T1" >/dev/null 2>&1 && L task T1 | grep -q "\"status\": \"doing\"" && L task T1 | grep -q "\"check_exit\": 1" && L resume | grep -q "codex T1: check not passing"'
check "Codex gets the builder's instructions, the task and the approved model" 'node -e "const f=require(\"$tmp/fake.json\");process.exit(f.args.includes(\"--full-auto\")&&f.args.includes(\"gpt-5-codex\")&&f.prompt.includes(\"You implement exactly the task\")&&f.prompt.includes(\"Ledger-Task: T1\")&&f.prompt.includes(\"test -f ok.txt\")?0:1)"'
check "a Codex build that passes its check is done" 'H "--task T1" FAKE_BUILD=1 > "$tmp/h1.out" 2>&1 && grep -q "T1: check exit 0; mutation exit 1 -> done" "$tmp/h1.out" && L task T1 | grep -q "\"status\": \"done\"" && [ -f "$lp/.claude/briefs/handoffs/T1.result.md" ]'
check "a done task is not handed off again" '! H "--task T1" 2>&1 | grep -q "Codex finished"'
L add-task --id T5 --goal g --criterion c --check "false" --mutation "true" >/dev/null
# The first check is progress (nothing to compare with), so the count starts after it: four more reach the cap.
for _ in 1 2 3 4 5; do H "--task T5" >/dev/null 2>&1 || true; done
check "the stall cap sends a looping handoff to the judge" '! H "--task T5" 2>"$tmp/h5.err" && grep -q "dispatch the judge with Ledger-Task: T5" "$tmp/h5.err"'
L add-task --id T8 --goal g --criterion c --check "false" --mutation "true" >/dev/null
printf '#!/bin/sh\nexit 1\n' > "$tmp/fail-codex"; chmod +x "$tmp/fail-codex"
mkdir -p "$lp/.claude/briefs/handoffs"; echo "OLD REPLY: all done" > "$lp/.claude/briefs/handoffs/T8.result.md"
check "a Codex run that writes nothing does not show an earlier run's reply" '! H "--task T8" GATEWAY_ROUTER_CODEX_BIN="$tmp/fail-codex" > "$tmp/h8.out" 2>&1; ! grep -q "OLD REPLY" "$tmp/h8.out" && grep -q "(no final message)" "$tmp/h8.out"'
L add-task --id T6 --goal g --criterion c --check "false" --mutation "true" >/dev/null
ws() { L task "$1" | grep -o '"work_seq": [0-9]*' | grep -o '[0-9]*$'; }
before=$(ws REVIEW-DIFF)
check "a Codex build voids approvals like a Claude build: its task and the final review move on" 'H "--task T6" >/dev/null 2>&1; [ "$(ws T6)" = 1 ] && [ "$(ws REVIEW-DIFF)" = "$((before + 1))" ]'
check "a Codex review relays the verdict and gets the reviewer's instructions without the Claude-only part" 'H "--review --base HEAD" > "$tmp/r.out" && grep -q "^VERDICT: approve" "$tmp/r.out" && node -e "const f=require(\"$tmp/fake.json\");process.exit(f.args.includes(\"read-only\")&&f.prompt.includes(\"Fidelity comes before consistency\")&&!f.prompt.includes(\"handoff.mjs codex --review\")&&f.prompt.includes(\"git diff HEAD...HEAD\")?0:1)"'
check "a review base that is not a ref is refused" '! H "--review --base \$(rm)" 2>/dev/null'
check "a review with no verdict is not an approval" '(cd "$lp" && printf "#!/bin/sh\nexit 0\n" > "$tmp/mute" && chmod +x "$tmp/mute" && ! env "${CLEAN[@]}" GATEWAY_ROUTER_CODEX_BIN="$tmp/mute" node .claude/handoff.mjs codex --review >"$tmp/r2.out" 2>&1) && grep -q "No VERDICT line came back" "$tmp/r2.out"'
check "a missing codex CLI says how to install it" '! (cd "$lp" && env "${CLEAN[@]}" GATEWAY_ROUTER_CODEX_BIN=/nonexistent/codex node .claude/handoff.mjs codex --review 2>&1) | grep -q "npm install -g @openai/codex"'

# --- budget-guard (Stop) and usage-exhausted (StopFailure) ----------------------------------------
stop() { (cd "$lp" && env "${CLEAN[@]}" CLAUDE_CODE_SESSION_ID=S1 GATEWAY_ROUTER_NOTIFY_DRY=1 node "$HOOKS/budget-guard.mjs" <<<"{\"session_id\":\"S1\"${1:-}}" 2>"$tmp/stop.err"); }
usage 50
check "budget-guard is quiet while there is room" '[ -z "$(stop)" ]'
usage 90
check "budget-guard holds the stop once when Claude is low, pointing at Codex, and notifies" 'stop | grep -q "\"decision\":\"block\"" && grep -q "notify https://ntfy.sh/lr-test-topic" "$tmp/stop.err" && [ -z "$(stop)" ]'
usage 90 7200
check "a new usage window warns again" 'stop | grep -q "plan-budget --apply"'
usage 95 9000
check "budget-guard does nothing on a paused ledger or a hook-continued stop" 'L pause >/dev/null && [ -z "$(stop)" ] && L unpause >/dev/null && [ -z "$(stop ",\"stop_hook_active\":true")" ]'
check "without Codex the checkpoint says to pause" '(cd "$nc" && env "${CLEAN[@]}" CLAUDE_CODE_SESSION_ID=S9 node .claude/ledger.mjs init --brief .claude/briefs/x.md --mode build --goal g >/dev/null 2>&1 || { mkdir -p "$nc/.claude/briefs"; echo b > "$nc/.claude/briefs/x.md"; env "${CLEAN[@]}" CLAUDE_CODE_SESSION_ID=S9 node .claude/ledger.mjs init --brief .claude/briefs/x.md --mode build --goal g >/dev/null; }) && (cd "$nc" && env "${CLEAN[@]}" CLAUDE_CODE_SESSION_ID=S9 node "$HOOKS/budget-guard.mjs" <<<"{\"session_id\":\"S9\"}") | grep -q "node .claude/ledger.mjs pause"'
SF() { (cd "$lp" && env "${CLEAN[@]}" GATEWAY_ROUTER_NOTIFY_DRY=1 node "$HOOKS/usage-exhausted.mjs" <<<"$1" 2>"$tmp/sf.err"); }
usage 60
check "a rate-limit failure marks Claude exhausted and notifies; another error does not" 'SF "{\"error\":\"server_error\"}" && ! grep -q exhausted "$GATEWAY_ROUTER_USAGE_FILE" && SF "{\"error\":\"rate_limit\"}" && node -e "process.exit(require(\"$GATEWAY_ROUTER_USAGE_FILE\").claude.exhausted===true?0:1)" && grep -q "Claude limit reached" "$tmp/sf.err"'
check "the session-start resume view shows the budget" '(cd "$lp" && env "${CLEAN[@]}" CLAUDE_CODE_SESSION_ID=S1 node "$HOOKS/resume.mjs" <<<"{\"session_id\":\"S1\",\"source\":\"resume\"}") | grep -q "Claude: exhausted"'

# --- notify ----------------------------------------------------------------------------------------
mkdir -p "$tmp/gitw/cmd" "$tmp/gitw/bin" "$tmp/wsl"; touch "$tmp/gitw/cmd/git.exe" "$tmp/gitw/bin/bash.exe" "$tmp/wsl/bash.exe"
GB() { node --input-type=module -e "import {gitBash} from '$HOOKS/usage-capture.mjs'; process.stdout.write(String(gitBash($1)))"; }
check "the wrapped status line runs in Git Bash beside git, never a bare bash.exe (WSL)" '[ "$(GB "{PATH: \"$tmp/wsl:$tmp/gitw/cmd\"}")" = "$tmp/gitw/bin/bash.exe" ] && [ "$(GB "{PATH: \"$tmp/wsl\"}")" = null ] && [ "$(GB "{CLAUDE_CODE_GIT_BASH_PATH: \"$tmp/wsl/bash.exe\", PATH: \"\"}")" = "$tmp/wsl/bash.exe" ]'

check "notify sends nothing without a topic, and only to https servers" 'bj "" && node --input-type=module -e "import {notifyTarget} from \"$HOOKS/notify.mjs\"; process.exit(notifyTarget({})===null && notifyTarget({notify:{ntfy:\"abc\"}})===null && notifyTarget({notify:{ntfy:\"topic-123\",server:\"http://evil\"}})===\"https://ntfy.sh/topic-123\" && notifyTarget({notify:{ntfy:\"topic-123\",server:\"https://ntfy.example\"}})===\"https://ntfy.example/topic-123\" ? 0 : 1)"'

# --- PowerShell is gated like Bash ------------------------------------------------------------------
ps() { printf '{"tool_name":"PowerShell","session_id":"S1","tool_input":{"command":"%s"}}' "$1"; }
gate() { local got=0; (cd "$lp" && env "${CLEAN[@]}" CLAUDE_CODE_SESSION_ID=S1 node "$HOOKS/$1" <<<"$2" >/dev/null 2>&1) || got=$?; echo "$got"; }
seq 1 400 > "$lp/big.py"
L close >/dev/null
printf 'build\n' > "$lp/.claude/briefs/sessions/S1/MODE" 2>/dev/null || { mkdir -p "$lp/.claude/briefs/sessions/S1"; printf 'build\n' > "$lp/.claude/briefs/sessions/S1/MODE"; }
check "PowerShell Set-Content into code is a main-session edit" '[ "$(gate main-loop-edit-gate.mjs "$(ps "Set-Content -Path src/x.ts -Value 1")")" = 2 ] && [ "$(gate main-loop-edit-gate.mjs "$(ps "Get-ChildItem src")")" = 0 ]'
check "PowerShell .NET writes and -Path: forms are edits too" '[ "$(gate main-loop-edit-gate.mjs "$(ps "[IO.File]::WriteAllText('"'"'src/a.ts'"'"','"'"'x'"'"')")")" = 2 ] && [ "$(gate main-loop-edit-gate.mjs "$(ps "Set-Content -Path:src\\\\a.ts -Value 1")")" = 2 ]'
check "PowerShell aliases count as edits only in PowerShell" '[ "$(gate main-loop-edit-gate.mjs "$(ps "sc src/x.ts 1")")" = 2 ] && [ "$(gate main-loop-edit-gate.mjs "{\"tool_name\":\"Bash\",\"session_id\":\"S1\",\"tool_input\":{\"command\":\"grep -n sc src/x.ts\"}}")" = 0 ]'
check "PowerShell Get-Content of a big file is a whole read, a counted one is not" '[ "$(gate read-size-gate.mjs "$(ps "Get-Content big.py")")" = 2 ] && [ "$(gate read-size-gate.mjs "$(ps "Get-Content big.py -TotalCount 50")")" = 0 ] && [ "$(gate read-size-gate.mjs "$(ps "gc -Path big.py")")" = 2 ]'
check "a -Param:value carries its own value: the file after it is still read whole" '[ "$(gate read-size-gate.mjs "$(ps "Get-Content -Encoding:utf8 big.py")")" = 2 ] && [ "$(gate read-size-gate.mjs "$(ps "Get-Content -Path:big.py")")" = 2 ] && [ "$(gate read-size-gate.mjs "$(ps "Get-Content -TotalCount:40 big.py")")" = 0 ]'
check "a switch such as -Raw takes no value: the file after it is still read whole" '[ "$(gate read-size-gate.mjs "$(ps "Get-Content -Raw big.py")")" = 2 ] && [ "$(gate read-size-gate.mjs "$(ps "Get-Content -Encoding utf8 big.py")")" = 2 ] && [ "$(gate read-size-gate.mjs "$(ps "Get-Content -TotalCount 40 big.py")")" = 0 ]'
check "PowerShell cannot write the ledger" '[ "$(gate ledger-guard.mjs "$(ps "Set-Content .claude/briefs/f.ledger.json x")")" = 2 ]'
check "Windows backslash paths are the same files to the ledger guard" '[ "$(gate ledger-guard.mjs "$(ps "Set-Content .claude\\\\briefs\\\\MODE quick")")" = 2 ] && [ "$(gate ledger-guard.mjs "$(ps "Remove-Item .claude\\\\briefs\\\\REVIEW")")" = 2 ]'
bashc() { printf '{"tool_name":"Bash","session_id":"S1","tool_input":{"command":"%s"}}' "$1"; }
check "PowerShell's write words count only in PowerShell: a Bash read that mentions them passes" '[ "$(gate ledger-guard.mjs "$(bashc "grep copy .claude/briefs/f.ledger.json")")" = 0 ] && [ "$(gate ledger-guard.mjs "$(ps "copy x .claude/briefs/f.ledger.json")")" = 2 ] && [ "$(gate ledger-guard.mjs "$(bashc "cp x .claude/briefs/f.ledger.json")")" = 2 ]'
git -C "$lp" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m two
check "a PowerShell git push waits for the review like a Bash one" '[ "$(gate review-gate.mjs "$(ps "git push origin main")")" = 2 ] && [ "$(gate review-gate.mjs "$(ps "& git.exe push")")" = 2 ] && [ "$(gate review-gate.mjs "$(ps "git status")")" = 0 ]'

# --- removal ------------------------------------------------------------------------------------------
render --project "$lp" --remove > /dev/null 2>&1
check "remove puts the user's status line back and drops the shims" 'node -e "const s=require(\"$lp/.claude/settings.local.json\");process.exit(s.statusLine.command===\"bash ~/my-status.sh\"&&s.permissions.allow[0]===\"Bash(ls)\"?0:1)" && [ ! -e "$lp/.claude/handoff.mjs" ] && [ ! -e "$lp/.claude/usage-status.mjs" ]'

[ "$fail" = 0 ] && echo "all limit tests passed"
exit "$fail"

// The reviewed profile's one gate: a push waits for an approving cross-reviewer verdict on the commit it sends.
//   PreToolUse Agent (cross-reviewer)   remember which commit this review looks at (only with a Push-Review: line)
//   PostToolUse Agent / SubagentStop    record the verdict against that commit
//   PostToolUse SubagentHandback        a report handed back instead of returned carries the verdict
//   PreToolUse Bash                     hold `git push` and `gh pr create` until HEAD is the approved commit
// The commit is taken at dispatch, so a commit made while the review runs is not approved by it.
// A guardrail against forgetting the review, not a sandbox.
// It vouches only for a push it can tell sends the checked-out commit: no refspec (and no setting that makes
// a bare push send other branches), or HEAD or the current branch named outright. Anything else is held.
// ponytail: a `cd` inside the same command and push text inside a heredoc are not followed; parse the
// command properly if those ever matter.
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync, mkdirSync, renameSync } from "node:fs";
import { join, dirname, resolve } from "node:path";
import { isShellTool, readInput, gatesInactive, projectDir, profileOf, configInvalid, isPerTask, choiceOf, hasPointer, sessionOf, roleOf, resultText, block } from "./common.mjs";
import { lastVerdict } from "./dispatch-state.mjs";
import { withLock, LedgerError } from "./ledger.mjs";

const QUOTED = /"(?:[^"\\]|\\.)*"|'[^']*'/g;
// Inside quotes, spaces and shell operators are text. They are moved out of the way while the command is
// split into commands and words, and put back when a word is read.
const HIDE = /[\s;&|(){}`<>]/g;
const hide = (text) => text.replace(HIDE, (c) => String.fromCharCode(0xe000 + c.charCodeAt(0)));
const KEEP = 20; // reviews another gate blocked never report back; keep only the newest entries
const STOPPED_KEEP_CHARS = 2000; // the tail holds the verdict line

const statePath = (cwd) => join(cwd, ".claude", "briefs", "review.json");

// Words in front of a command that still run it, shells that run their argument as code, and git's global
// options whose value is the next word.
const WRAPPERS = ["sudo", "command", "env", "exec", "time", "nohup", "builtin", "noglob", "if", "then", "else", "elif", "do", "while", "until", "!"];
// PowerShell's own ways to run a string as code count as shells too.
const SHELLS = ["eval", "sh", "bash", "zsh", "dash", "ksh", "pwsh", "powershell", "cmd", "invoke-expression", "iex", "start-process"];
const GIT_VALUE_GLOBALS = ["-c", "--git-dir", "--work-tree", "--namespace", "--config-env", "--super-prefix"];
const PUSH_TEXT = /\bgit\b[\s\S]*\bpush\b|\bgh\b[\s\S]*\bpr\b[\s\S]*\bcreate\b/;
const unquote = (word) => word.replace(/[\ue000-\ue0ff]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0xe000)).replace(/^["']|["']$/g, "");

// One simple command as words, redirections dropped.
function words(segment) {
  const all = segment.trim().split(/\s+/).filter(Boolean);
  const kept = [];
  for (let i = 0; i < all.length; i++) {
    if (!/^\d*(>>?|<)/.test(all[i])) kept.push(unquote(all[i]));
    else if (/^\d*(>>?|<)$/.test(all[i])) i++; // the target is the next word
  }
  return kept;
}

// One simple command: a push ({dir, named, plain, and args with globals for git or gh for gh pr create}),
// "other" for anything else, null when empty. plain: nothing stands in front of git or gh.
function readCommand(tokens, here) {
  let i = 0;
  while (i < tokens.length && (/^\w+=/.test(tokens[i]) || WRAPPERS.includes(tokens[i]))) i++;
  if (i === tokens.length) return tokens.length ? "other" : null;
  // A Windows path or git.exe names the same program.
  const name = tokens[i].split(/[\/\\]/).pop().replace(/\.exe$/i, "").toLowerCase();
  // Plain: nothing in front and no path. git.exe and Git (Windows is case-insensitive) are still plain git.
  const plain = i === 0 && !/[\/\\]/.test(tokens[i]);
  if (SHELLS.includes(name)) {
    return PUSH_TEXT.test(tokens.slice(i + 1).map(unquote).join(" ")) ? { dir: here, named: false, plain: false, args: [], globals: "" } : "other";
  }
  let j = i + 1;
  if (name === "git") {
    const dirs = [];
    const globals = [];
    for (; j < tokens.length && tokens[j].startsWith("-"); j++) {
      if (tokens[j] === "-C") dirs.push(unquote(tokens[++j] ?? ""));
      else if (GIT_VALUE_GLOBALS.includes(tokens[j])) globals.push(tokens[j], tokens[++j] ?? "");
      else globals.push(tokens[j]);
    }
    if (tokens[j] !== "push") return "other";
    const dir = dirs.reduce((dir, next) => resolve(dir, next), here);
    return { dir, named: dirs.length > 0, plain, globals: globals.join(" "), args: tokens.slice(j + 1).map(unquote) };
  }
  if (name === "gh") {
    const before = [];
    for (; j < tokens.length && tokens[j].startsWith("-"); j++) {
      before.push(tokens[j]);
      if (tokens[j] === "-R" || tokens[j] === "--repo") j++;
    }
    if (tokens[j] !== "pr" || tokens[j + 1] !== "create") return "other";
    return { dir: here, named: false, plain, gh: [...before, ...tokens.slice(j + 2).map(unquote)] };
  }
  return "other";
}

// The simple commands of a Bash call, in order. Quoted text is one word, so a commit message that mentions
// git push is not a push; a double-quoted string holding a command substitution runs code, so it stays readable.
// ponytail: a push inside a script, an alias, a make target or a variable is not seen. The gate reminds a
// session that forgot the review; it does not stop one that hides the push.
function readCommands(command, here) {
  const flat = command
    .replace(/\\\n/g, " ")
    .replace(QUOTED, (quoted) => (quoted[0] === '"' && /\$\(|`/.test(quoted) ? quoted : hide(quoted)))
    .replace(/\d*>&\d+|\d*>&-|&>>?\s*\S+/g, " ");
  return flat
    .split(/[;&|\n(){}`]/)
    .map((segment) => readCommand(words(segment), here))
    .filter(Boolean);
}

function gitOut(dir, ...args) {
  try {
    return execFileSync("git", ["-C", dir, ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch {
    return null;
  }
}

const head = (dir) => gitOut(dir, "rev-parse", "HEAD");

// Flags that change how a push is sent, never which commits. Any other flag (--all, --mirror, --tags, --prune,
// an abbreviation git would accept) holds the push: the list names what is known to be safe.
const PLAIN_FLAG =
  /^(-[fuqvn46]+|-o|--(set-upstream|force|force-with-lease(=.*)?|force-if-includes|quiet|verbose|progress|verify|no-verify|atomic|dry-run|porcelain|follow-tags|no-follow-tags|thin|no-thin|ipv4|ipv6|signed(=.*)?|no-signed|push-option(=.*)?))$/;
const TAKES_VALUE = ["-o", "--push-option"];

// What a git push sends, as far as it can be told without running it: "head" (the checked-out commit),
// "nothing" (it only deletes), or null. A bare push follows push.default and the remote's push and mirror
// settings, which can send other branches; a refspec counts only when it names HEAD or the current branch.
function pushSends(push) {
  if (/--git-dir|--work-tree|--namespace|push\.default|remote\.\S*\.(push|mirror)/.test(push.globals)) return null;
  const tokens = push.args;
  const flags = tokens.filter((t) => t.startsWith("-"));
  const deletes = flags.some((f) => f === "--delete" || f === "-d");
  if (!flags.every((f) => PLAIN_FLAG.test(f) || f === "--delete" || f === "-d")) return null;
  if (deletes) return "nothing";
  const [, ...refspecs] = tokens.filter((t, i) => !t.startsWith("-") && !TAKES_VALUE.includes(tokens[i - 1]));
  if (refspecs.length === 0) {
    const settings = gitOut(push.dir, "config", "--get-regexp", "^(push\\.default|remote\\..*\\.(push|mirror))$") ?? "";
    // mirror is a git boolean: anything but an explicit false counts, a key with no value included.
    const sendsMore = settings.split("\n").some((line) => /^push\.default matching$|\.push |\.mirror( (?!(false|no|off|0)$)|$)/i.test(line));
    return sendsMore ? null : "head";
  }
  if (refspecs.length > 1) return null;
  // ":" alone means every matching branch, and ":name" deletes: neither is a push of HEAD (use --delete to delete).
  const source = refspecs[0].replace(/^\+/, "").split(":")[0];
  const branch = gitOut(push.dir, "symbolic-ref", "--short", "-q", "HEAD");
  return source === "HEAD" || (branch && (source === branch || source === `refs/heads/${branch}`)) ? "head" : null;
}

// pending: reviews dispatched and not yet reported, each with its commit and dispatch number.
// stopped, handback: text that arrived before the event that settles it. ruled: the review whose verdict stands.
// approved: the commits whose latest review approved them, newest last.
const EMPTY = { pending: {}, stopped: {}, handback: {}, approved: [], ruled: {}, seq: 0 };
// Only a review whose prompt carries this line is the push review; a cross-reviewer reading a spec or plan is not.
const PUSH_REVIEW = /^\s*Push-Review:\s*yes\s*$/im;

function readState(cwd) {
  try {
    const state = JSON.parse(readFileSync(statePath(cwd), "utf8"));
    // An earlier version kept one approved commit, as a string.
    return { ...EMPTY, ...state, approved: [].concat(state.approved ?? []) };
  } catch {
    return EMPTY;
  }
}

const newest = (entries) => Object.fromEntries(Object.entries(entries).slice(-KEEP));

// Every change is one read-modify-write under the ledger's file lock. Hooks of parallel dispatches run at
// the same time, and an unlocked writer could put back an approval another one had just withdrawn.
// fn returns the next state, or null to leave the file alone.
function change(cwd, fn) {
  const path = statePath(cwd);
  mkdirSync(dirname(path), { recursive: true });
  try {
    withLock(path, () => {
      const next = fn(readState(cwd));
      if (!next) return;
      const tmp = `${path}.${process.pid}.tmp`;
      const state = { ...next, pending: newest(next.pending), stopped: newest(next.stopped), handback: newest(next.handback) };
      writeFileSync(tmp, JSON.stringify(state, null, 2) + "\n");
      renameSync(tmp, path);
    });
  } catch (e) {
    if (!(e instanceof LedgerError)) throw e;
    process.stderr.write(`review-gate: ${e.message}\n`);
  }
}

// A report handed back through SubagentHandback replaces the text the Agent call returned.
function reported(state, agentId, text) {
  if (!agentId || state.handback[agentId] === undefined) return [text, state];
  const { [agentId]: handed, ...handback } = state.handback;
  return [handed, { ...state, handback }];
}

// The state after the review under `key` reported `text`, or null when no such review is pending.
function settled(state, key, text) {
  const review = state.pending[key];
  if (!review) return null;
  const { [key]: _done, ...pending } = state.pending;
  const verdict = lastVerdict(text);
  // A review dispatched before one that already ruled on the same commit is stale: the newer verdict stands.
  // Kept per commit, so a review of another commit in between does not make a stale approval current.
  const ruled = state.ruled ?? {};
  const stale = (ruled[review.sha] ?? 0) > review.seq;
  // The reviewer read whatever was checked out. If that is no longer the commit it was dispatched at, its
  // approval may be of another commit, so it approves nothing.
  const moved = verdict === "approve" && head(here) !== review.sha;
  if (!verdict || stale || moved) return { ...state, pending };
  // Each commit keeps its own verdict: a slow review of one commit does not undo the approval of another.
  const others = state.approved.filter((sha) => sha !== review.sha);
  const approved = (verdict === "approve" ? [...others, review.sha] : others).slice(-KEEP);
  return { ...state, pending, approved, ruled: Object.fromEntries(Object.entries({ ...ruled, [review.sha]: review.seq }).slice(-KEEP)) };
}

const input = readInput();
if (gatesInactive(input)) process.exit(0);
const cwd = projectDir(input);
const invalid = configInvalid(cwd);
// On a version 2 config reviews are always recorded, so one that ends after the user switched the review
// off still settles; only the hold on a push follows the switch.
const perTask = isPerTask(cwd);
if (!perTask && profileOf(cwd) !== "reviewed" && !invalid) process.exit(0);
// Where git runs: the shell's directory when the hook input names one (it follows a `cd` into a worktree).
const here = input.cwd || cwd;

if (input.hook_event_name === "SubagentStop") {
  const agentKey = `agent:${input.agent_id}`;
  const text = String(input.last_assistant_message ?? "");
  change(cwd, (state) => {
    if (state.pending[agentKey]) {
      const [said, rest] = reported(state, input.agent_id, text);
      return settled(rest, agentKey, said);
    }
    // A background agent can stop before its launch is recorded; hold its text for a dispatch still waiting.
    if (!input.agent_id || !Object.keys(state.pending).some((k) => k.startsWith("tool:"))) return null;
    return { ...state, stopped: { ...state.stopped, [input.agent_id]: text.slice(-STOPPED_KEEP_CHARS) } };
  });
  process.exit(0);
}

if (input.tool_name === "SubagentHandback") {
  const message = String(input.tool_input?.message ?? "").slice(-STOPPED_KEEP_CHARS);
  change(cwd, (state) =>
    input.agent_id && Object.keys(state.pending).length
      ? { ...state, handback: { ...state.handback, [input.agent_id]: message } }
      : null,
  );
  process.exit(0);
}

if (isShellTool(input.tool_name)) {
  const commands = readCommands(String(input.tool_input?.command ?? ""), here);
  const pushes = commands.filter((c) => c !== "other");
  if (!pushes.length) process.exit(0);
  const choice = perTask ? choiceOf(cwd, sessionOf(input)) : null;
  if (choice?.review === "off") process.exit(0);
  // HEAD is read before the command runs, so anything run before a push (a commit, a cd, a config change)
  // could change what goes out. Pushes come first; what follows them (a pipe, an echo) cannot change them.
  const firstOther = commands.indexOf("other");
  if (!pushes.every((p) => p.plain) || (firstOther !== -1 && firstOther < commands.lastIndexOf(pushes.at(-1)))) {
    block([
      "REVIEW GATE: this command runs something before the push, or runs the push through a wrapper, an environment prefix, a shell or a command substitution, so the gate cannot tell which commit goes out.",
      "Run the push as a command of its own.",
      "User escape only: GATEWAY_ROUTER_GATES=off.",
    ]);
  }
  if (invalid) {
    block([
      "REVIEW GATE: .claude/gateway-router.json is not valid JSON or names no profile (solo, reviewed, routed), so this project's profile is unknown and the push is held.",
      "Fix the file (or rerun /gateway-router:init), then push again.",
      "User escape only: GATEWAY_ROUTER_GATES=off.",
    ]);
  }
  for (const push of pushes) {
    const sha = head(push.dir);
    if (!sha) {
      // A project that is not a git repository has nothing to review; a -C target that cannot be read cannot be judged.
      // gh can open a PR without a checkout, so there an unread HEAD is unverified, not harmless.
      if (!push.named && !push.gh) continue;
      block([
        "REVIEW GATE: cannot read HEAD of the repository this push runs in (the one -C names, or the directory gh pr create runs from), so it is held.",
        "Run it from inside the reviewed checkout, without -C.",
        "User escape only: GATEWAY_ROUTER_GATES=off.",
      ]);
    }
    // gh pr create opens the PR from the current branch unless told otherwise.
    const elsewhere = (push.gh ?? []).some((word) => /^(--head|--repo|-H|-R)/.test(word));
    const sends = push.gh ? (elsewhere ? null : "head") : pushSends(push);
    if (sends === "nothing") continue;
    if (!sends) {
      block([
        "REVIEW GATE: this push names something other than the checked-out commit (another ref, several refs, --head, a flag the gate does not know), or a git setting (push.default=matching, remote.<name>.push, remote.<name>.mirror) makes a bare push send other branches. The gate cannot tell that only the reviewed commit goes out.",
        "Push the checked-out commit by name: git push <remote> HEAD. Delete a remote branch with: git push <remote> --delete <branch>.",
        "User escape only: GATEWAY_ROUTER_GATES=off.",
      ]);
    }
    if (readState(cwd).approved.includes(sha)) continue;
    block([
      `REVIEW GATE: commit ${sha.slice(0, 8)} has no approving review, so this push is held.`,
      `Dispatch \`cross-reviewer\` on the branch diff up to that commit (git diff <base>...${sha.slice(0, 12)}) with a line \`Push-Review: yes\` in its prompt. When its last line is \`VERDICT: approve\`, push again.`,
      "A review without that line does not release the push.",
      "A new commit needs a new review.",
      ...(perTask ? ["The user can switch the review off for this task: /gateway-review off."] : []),
      ...(perTask && hasPointer(cwd, sessionOf(input)) ? ["A ledger is active and refuses a reviewer dispatch that names none of its tasks: when its work is done, close it first (node .claude/ledger.mjs close)."] : []),
      ...(choice?.strict ? [choice.strict] : []),
      "User escape only: GATEWAY_ROUTER_GATES=off.",
    ]);
  }
  process.exit(0);
}

if (input.tool_name !== "Agent" || roleOf(input.tool_input?.subagent_type) !== "cross-reviewer") process.exit(0);
const key = `tool:${input.tool_use_id}`;

if (input.hook_event_name === "PostToolUse") {
  const response = input.tool_response;
  change(cwd, (state) => {
    if (response?.status !== "async_launched" || !response.agentId) {
      const [said, rest] = reported(state, response?.agentId, resultText(response));
      return settled(rest, key, said);
    }
    const { [key]: review, ...pending } = state.pending;
    if (!review) return null;
    const agentKey = `agent:${response.agentId}`;
    const { [response.agentId]: early, ...stopped } = state.stopped;
    const launched = { ...state, pending: { ...pending, [agentKey]: review }, stopped };
    if (early === undefined) return launched;
    const [said, rest] = reported(launched, response.agentId, early);
    return settled(rest, agentKey, said);
  });
  process.exit(0);
}

const sha = head(here);
const pushReview = PUSH_REVIEW.test(String(input.tool_input?.prompt ?? ""));
if (pushReview && input.tool_input?.isolation) {
  block([
    "REVIEW GATE: a push review has to read this checkout. With isolation the reviewer starts from another commit, so its verdict would not cover the commit that is pushed.",
    "Dispatch it again without isolation.",
    "User escape only: GATEWAY_ROUTER_GATES=off.",
  ]);
}
if (sha && input.tool_use_id && pushReview) {
  change(cwd, (state) => ({ ...state, seq: state.seq + 1, pending: { ...state.pending, [key]: { sha, seq: state.seq + 1 } } }));
}

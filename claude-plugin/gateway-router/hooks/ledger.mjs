// Task ledger: what is done, open or decided lives in a file, never in a model's context.
// Models call it through the project shim (`node .claude/ledger.mjs <verb>`); hooks import it.
// Only `check` can mark a task done, and only when its command passes and its mutation fails.
import { readFileSync, writeFileSync, renameSync, existsSync, rmSync, openSync, closeSync, writeSync, mkdirSync, statSync, realpathSync } from "node:fs";
import { join, dirname, relative, isAbsolute } from "node:path";
import { spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { fileURLToPath, pathToFileURL } from "node:url";
import { profileOf, isPerTask, LEDGER_SUFFIX, ACTIVE_FILE, MODE_FILE, PID_FILE, sessionOf, sessionDir, stateFile, sessionIds, sessionPid } from "./common.mjs";
import { budgets, describe, ADVICE } from "./budget.mjs";

export const STATES = ["todo", "doing", "done", "blocked", "incomplete", "abandoned"];
export const RULINGS = ["fix", "reject", "met", "restate", "escalate"];
export const MODES = ["design", "build", "research"];
export const EFFORTS = ["low", "medium", "high", "xhigh", "max"];
// Who builds a task. auto lets plan-budget split by what each approved plan has left; codex runs only when the
// user approved it at init (handoff.mjs refuses otherwise).
export const PROVIDERS = ["claude", "codex", "auto"];
// Checks a model rules on rather than a command: a judge ruling, or the review gate itself.
const RULED_CHECKS = ["judge", "review"];
const isCommand = (t) => !RULED_CHECKS.includes(t.check);

// Review once, as a gate: init seeds one review task per gate, and claim tasks skip review by default.
// A final gate passes only once every other task is done, and any later implementation reopens it.
const REVIEW_TASKS = {
  design: [
    {
      id: "REVIEW",
      goal: "Cross-family review of the document against the brief",
      criterion: "cross-reviewer approves with no BLOCKER or MAJOR standing against the brief, or the judge rules met",
      final: true,
    },
  ],
  build: [
    {
      id: "REVIEW-PLAN",
      goal: "Cross-family review of the spec and plan before any build task",
      criterion: "cross-reviewer approves the spec and plan against the brief, or the judge rules met",
      final: false,
    },
    {
      id: "REVIEW-DIFF",
      goal: "Cross-family review of the final diff",
      criterion: "cross-reviewer approves the whole diff against the brief and plan, or the judge rules met",
      final: true,
    },
  ],
  research: [],
};

export const isReviewTask = (t) => t.check === "review";

function newTask(fields) {
  return {
    status: "todo",
    rounds: 0,
    dispatches_since_progress: 0,
    review_passed: false,
    work_seq: 0,
    last_check: null,
    rulings: [],
    ...fields,
  };
}
export const DEFAULT_CAPS = { review_rounds: 2, stalled_dispatches: 4 };
const REOPENING = ["fix", "restate"];
const MAX_REOPENINGS = 2;
const LOG_KEEP = 200; // ponytail: plain truncation; compress older entries with a cheap model if resumes need them
const LOCK_WAIT_MS = 5000;
const EMPTY_LOCK_MS = 2000; // a writer dying between create and write leaves an empty lock; it is stale after this
const ID = /^[A-Za-z0-9_-]{1,40}$/;
export const TASK_MARKER = /\bLedger-Task:\s*([A-Za-z0-9_-]{1,40})/;

const now = () => new Date().toISOString();
const sleep = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

export class LedgerError extends Error {}
const fail = (message) => {
  throw new LedgerError(message);
};

// The pointer a session writes: its own, or the checkout's when no session is known.
export function activeFile(project, sid = null) {
  return join(project, sid ? `${sessionDir(sid)}/ACTIVE` : ACTIVE_FILE);
}

// The pointer a session reads: its own when it has one, else the checkout's.
export function pointerFile(project, sid = null) {
  return join(project, stateFile(project, sid, ACTIVE_FILE));
}

// The active ledger's absolute path, or null when no ledger is active (quick mode, or none started).
// The ledger belongs to the routed profile: in solo and reviewed a pointer left behind is nobody's, so every
// hook that asks for the active ledger gets none.
export function activePath(project, sid = null) {
  if (profileOf(project) !== "routed") return null;
  const pointer = pointerFile(project, sid);
  if (!existsSync(pointer)) return null;
  const rel = readFileSync(pointer, "utf8").trim();
  const path = isAbsolute(rel) ? rel : join(project, rel);
  return rel && existsSync(path) ? path : null;
}

export function load(path) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    fail(`${path} is not a readable ledger`);
  }
}

function writeAtomic(path, text) {
  const tmp = `${path}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(tmp, text);
  renameSync(tmp, path);
}

const save = (path, ledger) => writeAtomic(path, JSON.stringify(ledger, null, 2) + "\n");

const readLock = (lockPath) => {
  try {
    return readFileSync(lockPath, "utf8");
  } catch {
    return null;
  }
};

function lockAge(lockPath) {
  try {
    return Date.now() - statSync(lockPath).mtimeMs;
  } catch {
    return 0;
  }
}

// Whether a process is there to signal; one this process may not signal is there too.
export function processAlive(pid) {
  if (!Number.isInteger(pid) || pid < 1) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return e.code === "EPERM";
  }
}

function ownerAlive(token) {
  return processAlive(Number(String(token).split(":")[0]));
}

// Parallel dispatches fire hooks in parallel, so every write takes an exclusive lock file holding its
// owner's pid and a token. A lock is reclaimed only when its owner process is gone, never by age, and
// released only by its owner.
// ponytail: two processes reclaiming the same dead lock can still race in the gap between re-read and
// unlink; it needs a crashed writer first, and writers hold the lock for milliseconds.
export function withLock(path, fn) {
  const lockPath = `${path}.lock`;
  const token = `${process.pid}:${randomBytes(8).toString("hex")}`;
  const deadline = Date.now() + LOCK_WAIT_MS;
  for (;;) {
    try {
      const fd = openSync(lockPath, "wx");
      writeSync(fd, token);
      closeSync(fd);
      break;
    } catch (e) {
      if (e.code !== "EEXIST") throw e;
      const holder = readLock(lockPath);
      const dead = holder === "" ? lockAge(lockPath) > EMPTY_LOCK_MS : holder !== null && !ownerAlive(holder);
      if (dead && readLock(lockPath) === holder) rmSync(lockPath, { force: true });
      else if (Date.now() > deadline) fail(`${lockPath} held by a live process for over ${LOCK_WAIT_MS} ms`);
      else sleep(20);
    }
  }
  try {
    return fn();
  } finally {
    if (readLock(lockPath) === token) rmSync(lockPath, { force: true });
  }
}

// fn receives the current ledger and returns { ledger, out }; the new ledger is written atomically.
export function update(path, fn) {
  return withLock(path, () => {
    const { ledger, out } = fn(load(path));
    if (ledger) save(path, ledger);
    return out;
  });
}

export function findTask(ledger, id) {
  return ledger.tasks.find((t) => t.id === id) ?? null;
}

export function withTask(ledger, id, change) {
  if (!findTask(ledger, id)) fail(`no task ${id}; open tasks: ${openIds(ledger) || "none"}`);
  return { ...ledger, tasks: ledger.tasks.map((t) => (t.id === id ? { ...t, ...change(t) } : t)) };
}

export function openIds(ledger) {
  return ledger.tasks
    .filter((t) => !["done", "abandoned"].includes(t.status))
    .map((t) => t.id)
    .join(", ");
}

export function appendLog(ledger, entry) {
  return { ...ledger, log: [...ledger.log, { ts: now(), ...entry }].slice(-LOG_KEEP) };
}

export function taskIdFromPrompt(prompt) {
  return String(prompt ?? "").match(TASK_MARKER)?.[1] ?? null;
}

const lastRuling = (task) => task.rulings.at(-1)?.ruling ?? null;

// The effort a dispatch on this task runs at: the task's own level, one step higher once two dispatches
// have gone by without its check changing. null when the task has no effort.
export function effortFor(task) {
  const base = EFFORTS.indexOf(task?.effort);
  if (base === -1) return null;
  const bump = (task.dispatches_since_progress ?? 0) >= 2 ? 1 : 0;
  return EFFORTS[Math.min(base + bump, EFFORTS.length - 1)];
}

// --- verbs ---------------------------------------------------------------------------------

// The mode the user picked in the gateway-router-mode pane, if any: this session's pick, else the checkout's.
export function pickedMode(project, sid = null) {
  try {
    const picked = readFileSync(join(project, stateFile(project, sid, MODE_FILE)), "utf8").trim();
    return picked && picked !== "auto" ? picked : null;
  } catch {
    return null;
  }
}

function init(project, sid, opts) {
  need(opts, ["brief", "goal"]);
  const mode = opts.mode ?? pickedMode(project, sid) ?? fail("missing --mode (no mode picked in the Gateway mode pane either)");
  if (mode === "quick") fail("quick mode runs without a ledger: dispatch one builder or reasoner instead");
  if (!MODES.includes(mode)) fail(`--mode must be one of ${MODES.join(", ")}`);
  const brief = isAbsolute(opts.brief) ? opts.brief : join(project, opts.brief);
  if (!existsSync(brief)) fail(`brief ${opts.brief} does not exist; write it first`);
  const path = brief.replace(/\.md$/, "") + LEDGER_SUFFIX;
  const caps = {
    review_rounds: positiveInt(opts["review-rounds"], DEFAULT_CAPS.review_rounds),
    stalled_dispatches: positiveInt(opts.stalled, DEFAULT_CAPS.stalled_dispatches),
  };
  mkdirSync(dirname(activeFile(project, sid)), { recursive: true });
  // Pointers are claimed under one lock for the checkout, so two starts cannot both take one ledger.
  mkdirSync(dirname(activeFile(project)), { recursive: true });
  return withLock(activeFile(project), () => activate(project, sid, path, { brief, mode, goal: opts.goal, caps, takeOver: "take-over" in opts }));
}

// The pointer as written, whether or not its ledger is still there.
function pointer(project, sid = null) {
  const file = pointerFile(project, sid);
  try {
    return readFileSync(file, "utf8").trim();
  } catch (e) {
    if (e.code === "ENOENT") return "";
    fail(`${file} cannot be read, so it is unknown whether a ledger is active; fix or remove it`);
  }
}

// Records the Claude process a session runs in, so another session can tell whether it is still there.
// A session start always writes it: its time tells which session of a process started last.
export function writePid(project, sid, always = false) {
  const pid = Number(process.env.CLAUDE_PID);
  if (!sid || !Number.isInteger(pid) || pid < 1) return;
  const file = join(project, sessionDir(sid), PID_FILE);
  mkdirSync(dirname(file), { recursive: true });
  if (always || sessionPid(project, sid) !== pid) writeAtomic(file, `${pid}\n`);
}

// A ledger by what it is, not by the path a pointer spells: two paths through a link, or two spellings on a
// volume that ignores letter case, are one ledger.
function identity(project, rel) {
  const path = isAbsolute(rel) ? rel : join(project, rel);
  let real = path;
  try {
    real = realpathSync(path);
  } catch {
    try {
      real = join(realpathSync(dirname(path)), path.slice(dirname(path).length));
    } catch {}
  }
  let file = null;
  try {
    const { dev, ino } = statSync(path, { bigint: true });
    file = `${dev}:${ino}`;
  } catch {}
  return { real, file };
}

// The path settles it where it can: a save replaces the file, so its number can change between two looks.
const sameLedger = (a, b) => a.real === b.real || (a.file !== null && a.file === b.file);

// One ledger is driven by one session. Another session's pointer to it is released only on --take-over, and
// only once this session's own pointer is published, so a failure in between leaves the former owner in place:
// nothing can tell from here whether that session is still running (the Claude process id is the host's).
// Runs for the checkout's pointer too (sid null), so a session-less init cannot share a ledger a session drives.
function owningSessions(project, sid, rel, force) {
  const wanted = identity(project, rel);
  const owners = sessionIds(project).filter((other) => {
    if (other === sid) return false;
    const file = activeFile(project, other);
    if (!existsSync(file)) return false;
    const pointed = readFileSync(file, "utf8").trim();
    return pointed !== "" && sameLedger(identity(project, pointed), wanted);
  });
  if (!owners.length) return [];
  const gone = !existsSync(isAbsolute(rel) ? rel : join(project, rel));
  const named = owners.map((o) => `session ${o}`).join(", ");
  if (gone) fail(`${rel} is the active ledger of ${named}, and its file is gone; close it in that session, or remove ${sessionDir(owners[0])}/ACTIVE yourself`);
  if (!force) fail(`${rel} is the active ledger of ${named}; continue there. Nothing here can tell whether that session has ended: ask the user before taking it over with node .claude/ledger.mjs init --take-over …`);
  return owners;
}

function activate(project, sid, path, { brief, mode, goal, caps, takeOver: force }) {
  // On a version 2 config the active ledger sets the mode of the session that started it.
  writePid(project, sid);
  const current = pointer(project, sid);
  // The checkout's pointer, which every session without its own reads.
  const checkout = sid ? pointer(project) : "";
  const wanted = identity(project, path);
  const held = isPerTask(project) && current;
  const close = "close it first: node .claude/ledger.mjs close";
  if (held && !sameLedger(identity(project, current), wanted)) fail(`another ledger is active (${current}); ${close}`);
  const owners = owningSessions(project, sid, relative(project, path), force);
  // Existence check and creation under one lock, so a second init can never blank a ledger in use.
  const resumed = withLock(path, () => {
    if (existsSync(path)) return true;
    // Starting the active ledger again would hide that its tasks and decisions were lost.
    if (held) fail(`the active ledger (${current}) is gone; ${close}`);
    save(path, {
      version: 1,
      brief: relative(project, brief),
      mode,
      goal,
      caps,
      tasks: REVIEW_TASKS[mode].map((r) => newTask({ ...r, check: "review", mutation: null, review: "none" })),
      decisions: [],
      rejected: [],
      log: [],
      inflight: {},
      next: "",
      warned_sessions: [],
    });
    return false;
  });
  writeAtomic(activeFile(project, sid), relative(project, path) + "\n");
  for (const other of owners) rmSync(activeFile(project, other), { force: true });
  // A ledger the checkout's pointer held moves to this session, so closing it here ends it.
  if (checkout && sameLedger(identity(project, checkout), wanted)) rmSync(activeFile(project), { force: true });
  const released = owners.length ? `; released from session ${owners.join(", ")}` : "";
  return `${resumed ? "resumed" : "started"} ${relative(project, path)} (active)${released}`;
}

function addTask(path, opts) {
  need(opts, ["id", "goal", "criterion", "check"]);
  if (!ID.test(opts.id)) fail(`--id must match ${ID}`);
  if (opts.check === "review") fail("review tasks are seeded by init; dispatch cross-reviewer on REVIEW instead");
  if (opts.check !== "judge" && !opts.mutation) {
    fail("a command check needs --mutation: a command that must make the check fail, proving it is not vacuous");
  }
  if (opts.review && !["gate", "none"].includes(opts.review)) fail("--review must be gate or none");
  if (opts.effort && !EFFORTS.includes(opts.effort)) fail(`--effort must be one of ${EFFORTS.join(", ")}`);
  if (opts.provider && !PROVIDERS.includes(opts.provider)) fail(`--provider must be one of ${PROVIDERS.join(", ")}`);
  return update(path, (ledger) => {
    if (findTask(ledger, opts.id)) fail(`task ${opts.id} already exists`);
    const task = newTask({
      id: opts.id,
      goal: opts.goal,
      criterion: opts.criterion,
      check: opts.check,
      mutation: opts.check === "judge" ? null : opts.mutation,
      // Claims are proven by their check; review happens once, on the seeded review tasks.
      review: opts.review ?? "none",
      // Sized by whoever wrote the plan; the model-pin hook applies it to the dispatch.
      effort: opts.effort ?? null,
      // Who builds it; plan-budget decides for auto.
      provider: opts.provider ?? "auto",
    });
    return { ledger: { ...ledger, tasks: [...ledger.tasks, task] }, out: `added ${opts.id}` };
  });
}

function setStatus(path, id, state, opts) {
  if (!STATES.includes(state)) fail(`state must be one of ${STATES.join(", ")}`);
  if (state === "done") fail(`only \`check ${id}\` marks a task done`);
  if (state === "incomplete") need(opts, ["reason", "attempted", "next-decision"]);
  // Abandoning settles a task for the final gate, so it leaves a reason on the record.
  if (state === "abandoned") need(opts, ["reason"]);
  const extra =
    state === "incomplete"
      ? { incomplete: { reason: opts.reason, attempted: opts.attempted, next_decision: opts["next-decision"] } }
      : {};
  return update(path, (ledger) => {
    const task = findTask(ledger, id) ?? fail(`no task ${id}`);
    if (task.status === "done") fail(`${id} is done; a failing \`check ${id}\` reopens it`);
    if (task.status === "blocked") fail(`${id} waits on the user; only \`answer ${id}\` reopens it`);
    if (isReviewTask(task)) fail(`${id} is a review gate; only a review verdict or a judge ruling settles it`);
    // Restating the current status is not progress: it may update an incomplete note, never the stall counter.
    const changed = task.status !== state;
    if (!changed && state !== "incomplete") return { ledger: null, out: `${id} already ${state}` };
    const settled = withTask(ledger, id, (t) => ({
      status: state,
      dispatches_since_progress: changed ? 0 : t.dispatches_since_progress,
      ...extra,
    }));
    const dropped = { ts: now(), task: id, what: `abandoned ${id}: ${task.goal}`, why: opts.reason, evidence: null };
    return {
      ledger: state === "abandoned" ? { ...settled, rejected: [...settled.rejected, dropped] } : settled,
      out: `${id} -> ${state}`,
    };
  });
}

// The user's answer to an escalation: recorded as their decision, and the task reopens with fresh rounds.
function answer(path, id, opts) {
  need(opts, ["text"]);
  return update(path, (ledger) => {
    const task = findTask(ledger, id) ?? fail(`no task ${id}`);
    if (task.status !== "blocked") fail(`${id} is ${task.status}, not waiting on the user`);
    const question = task.rulings.at(-1)?.text ?? "escalation";
    const decision = { ts: now(), by: "user", what: opts.text, why: `answer to: ${question}`, evidence: null };
    const next = withTask({ ...ledger, decisions: [...ledger.decisions, decision] }, id, () => ({
      status: "doing",
      rounds: 0,
      dispatches_since_progress: 0,
    }));
    return { ledger: next, out: `${id}: answer recorded, task reopened` };
  });
}

function runShell(command, cwd) {
  const timeout = positiveInt(process.env.GATEWAY_ROUTER_CHECK_TIMEOUT_S, 300) * 1000;
  const r = spawnSync("sh", ["-c", command], { cwd, encoding: "utf8", timeout });
  const exit = r.status ?? 124;
  return { exit, tail: `${r.stdout ?? ""}${r.stderr ?? ""}`.trim().slice(-600) };
}

// A mutation must not leave the working tree changed: compare git status, the tracked diff, and the
// contents of untracked files (git diff skips those) before and after.
function treeFingerprint(cwd) {
  const git = (...args) => spawnSync("git", args, { cwd, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  const status = git("status", "--porcelain=v1", "--untracked-files=all");
  if (status.status !== 0) return null;
  const hash = createHash("sha256").update(status.stdout).update(git("diff", "HEAD").stdout ?? "");
  const untracked = (git("ls-files", "--others", "--exclude-standard", "-z").stdout ?? "").split("\0").filter(Boolean);
  for (const file of untracked) {
    try {
      hash.update(file).update(readFileSync(join(cwd, file)));
    } catch {
      hash.update(`${file}:unreadable`);
    }
  }
  return hash.digest("hex");
}

// A judge or review check reads the ledger itself, so it runs under the lock against the current state.
function evaluateRuled(task, ledger) {
  const met = lastRuling(task) === "met";
  if (task.check === "judge") {
    return { result: { check_exit: met ? 0 : 1, mutation_exit: null }, notes: [met ? "judge ruled met" : "judge has not ruled met"] };
  }
  const approved = task.review_passed || met;
  const open = task.final
    ? ledger.tasks.filter((t) => t.id !== task.id && !isReviewTask(t) && !["done", "abandoned"].includes(t.status)).map((t) => t.id)
    : [];
  const notes = [
    approved ? "review approved" : "needs `VERDICT: approve` from cross-reviewer or a judge `met` ruling",
    ...(open.length ? [`final gate waits for ${open.join(", ")}`] : []),
  ];
  return { result: { check_exit: approved && !open.length ? 0 : 1, mutation_exit: null }, notes };
}

function evaluate(task, project) {
  const check = runShell(task.check, project);
  const notes = [`check exit ${check.exit}${check.exit ? `: ${check.tail}` : ""}`];
  if (check.exit !== 0) return { result: { check_exit: check.exit, mutation_exit: null }, notes };
  const before = treeFingerprint(project);
  const mutation = runShell(task.mutation, project);
  const dirty = before !== null && treeFingerprint(project) !== before;
  notes.push(`mutation exit ${mutation.exit}${mutation.exit === 0 ? " (check is vacuous: the mutation did not make it fail)" : ""}`);
  if (dirty) notes.push("mutation changed the working tree; restore it and make the mutation side-effect free");
  return { result: { check_exit: 0, mutation_exit: mutation.exit, mutation_dirty: dirty }, notes };
}

function check(path, project, id) {
  const task = findTask(load(path), id) ?? fail(`no task ${id}`);
  const commandRun = isCommand(task) ? evaluate(task, project) : null;
  return update(path, (ledger) => {
    const current = findTask(ledger, id) ?? fail(`no task ${id}`);
    const { result, notes } = commandRun ?? evaluateRuled(current, ledger);
    // The commands ran outside the lock; results for a criterion that changed meanwhile are void.
    if (testedRevision(current) !== testedRevision(task)) {
      return { ledger: null, out: { done: false, text: `${id}: the task changed while its check ran; run check again` } };
    }
    if (["blocked", "abandoned"].includes(current.status)) {
      const why = current.status === "blocked" ? `waiting on the user; record their answer with \`answer ${id}\`` : "abandoned";
      return { ledger: null, out: { done: false, text: `${id} is ${why}; not checked` } };
    }
    const passed =
      result.check_exit === 0 && (!isCommand(task) || (result.mutation_exit !== 0 && !result.mutation_dirty));
    const reviewed = current.review === "none" || current.review_passed || lastRuling(current) === "met";
    const done = passed && reviewed;
    const prev = current.last_check;
    const progressed = !prev || prev.check_exit !== result.check_exit || prev.mutation_exit !== result.mutation_exit;
    if (passed && !reviewed) notes.push("needs `VERDICT: approve` from cross-reviewer or a judge `met` ruling");
    const next = withTask(ledger, id, (t) => ({
      last_check: { ts: now(), ...result },
      // A failing recheck revokes done: done means the check holds now, not that it held once.
      status: done ? "done" : ["todo", "done"].includes(t.status) ? "doing" : t.status,
      dispatches_since_progress: progressed || done ? 0 : t.dispatches_since_progress,
    }));
    return { ledger: next, out: { done, text: `${id}: ${notes.join("; ")} -> ${done ? "done" : "not done"}` } };
  });
}

const testedRevision = (t) => JSON.stringify([t.criterion, t.check, t.mutation, t.rulings.length]);

function ruling(path, id, verdict, opts) {
  if (!RULINGS.includes(verdict)) fail(`ruling must be one of ${RULINGS.join(", ")}`);
  need(opts, ["text"]);
  if (verdict === "restate") need(opts, ["criterion"]);
  return update(path, (ledger) => {
    const task = findTask(ledger, id) ?? fail(`no task ${id}`);
    const reopenings = task.rulings.filter((r) => REOPENING.includes(r.ruling)).length;
    if (REOPENING.includes(verdict) && reopenings >= MAX_REOPENINGS) {
      fail(`${id} was reopened ${reopenings} times already; rule met, reject or escalate`);
    }
    const entry = { ts: now(), ruling: verdict, text: opts.text };
    const change = {
      fix: () => ({ rounds: Math.max(0, ledger.caps.review_rounds - 1), review_passed: false, status: "doing" }),
      // Every disputed finding is false, so the review it came from no longer stands against the task.
      reject: () => ({ review_passed: true }),
      met: () => ({}),
      restate: (t) => {
        // A review gate stays a review gate: a restate may reword what it reviews, never swap in a command.
        if (isReviewTask(t) && opts.check) fail(`${id} is a review gate; restate its criterion only`);
        const check = opts.check ?? t.check;
        const mutation =
          check === "judge" ? null : opts.check ? (opts.mutation ?? fail("a new command --check needs --mutation")) : t.mutation;
        return { criterion: opts.criterion, check, mutation, rounds: 0, review_passed: false, last_check: null, status: "doing" };
      },
      escalate: () => ({ status: "blocked" }),
    }[verdict];
    const rejected =
      verdict === "reject" || verdict === "restate"
        ? [...ledger.rejected, { ts: now(), task: id, what: verdict === "restate" ? `criterion: ${task.criterion}` : opts.text, why: opts.text, evidence: opts.evidence ?? null }]
        : ledger.rejected;
    const next = withTask({ ...ledger, rejected }, id, (t) => ({
      ...change(t),
      rulings: [...t.rulings, entry],
      dispatches_since_progress: 0,
    }));
    return { ledger: next, out: `${id}: ruled ${verdict}` };
  });
}

function record(path, list, opts) {
  need(opts, ["what", "why"]);
  const entry = { ts: now(), by: opts.by ?? null, what: opts.what, why: opts.why, evidence: opts.evidence ?? null };
  return update(path, (ledger) => ({ ledger: { ...ledger, [list]: [...ledger[list], entry] }, out: `recorded in ${list}` }));
}

export function resumeView(ledger, path, budget = []) {
  const open = ledger.tasks.filter((t) => t.status !== "done" && t.status !== "abandoned");
  const lines = [
    `# Resume here: ${ledger.goal}`,
    `Mode: ${ledger.mode}. Brief: ${ledger.brief} (read it before dispatching). Ledger: ${path}`,
    ...(activePause(ledger) ? [`Paused until ${ledger.paused.until} (${ledger.paused.reason}). Once the budget is back: node .claude/ledger.mjs unpause`] : []),
    `Tasks: ${ledger.tasks.map((t) => `${t.id} [${t.status}]`).join(", ") || "none yet"}`,
    ...(budget.length ? ["", "## Budget", ...budget] : []),
    "",
    "## Open tasks",
    ...(open.length ? open.flatMap(taskLines) : ["none"]),
    "",
    "## Decisions",
    ...(ledger.decisions.length ? ledger.decisions.map((d) => `- ${d.what} — because ${d.why}${d.evidence ? ` (evidence: ${d.evidence})` : ""}`) : ["none"]),
    "",
    "## Rejected",
    ...(ledger.rejected.length ? ledger.rejected.map((r) => `- ${r.what} — ${r.why}${r.evidence ? ` (evidence: ${r.evidence})` : ""}`) : ["none"]),
    "",
    "## Recent dispatches",
    ...(ledger.log.length ? ledger.log.slice(-10).map((l) => `- ${l.role}${l.task ? ` ${l.task}` : ""}: ${l.summary}`) : ["none"]),
    "",
    `## Next\n${ledger.next || "(not set)"}`,
  ];
  return lines.join("\n");
}

function taskLines(t) {
  const last = t.last_check ? `check ${t.last_check.check_exit}, mutation ${t.last_check.mutation_exit ?? "-"}` : "never checked";
  return [
    `- ${t.id} [${t.status}] ${t.goal}`,
    `  criterion: ${t.criterion}`,
    `  check: ${t.check}${t.mutation ? ` | mutation: ${t.mutation}` : ""}`,
    `  last: ${last}; review ${t.review}${t.review_passed ? " (approved)" : ""}; rounds ${t.rounds}; stalled ${t.dispatches_since_progress}${t.effort ? `; effort ${t.effort}` : ""}${t.provider && t.provider !== "auto" ? `; provider ${t.provider}` : ""}`,
    ...t.rulings.map((r) => `  ruling ${r.ruling}: ${r.text}`),
    ...(t.incomplete ? [`  incomplete: ${t.incomplete.reason}; next decision: ${t.incomplete.next_decision}`] : []),
  ];
}

// --- budget -------------------------------------------------------------------------------

function setProvider(path, id, provider) {
  if (!PROVIDERS.includes(provider)) fail(`provider must be one of ${PROVIDERS.join(", ")}`);
  return update(path, (ledger) => {
    const task = findTask(ledger, id) ?? fail(`no task ${id}`);
    if (isReviewTask(task)) fail(`${id} is a review gate; the cross-reviewer settles it (it runs Codex's review when Codex is approved)`);
    if (task.provider === provider && task.provider_by !== "plan") return { ledger: null, out: `${id} already on ${provider}` };
    // Set by hand: plan-budget leaves it alone from now on (provider_by "plan" marks its own choices).
    return { ledger: withTask(ledger, id, () => ({ provider, provider_by: "hand" })), out: `${id} -> ${provider}` };
  });
}

// An ISO time, a HH:MM later today (tomorrow if passed), or epoch seconds.
function parseUntil(text, nowMs = Date.now()) {
  if (/^\d{9,11}$/.test(text)) return new Date(Number(text) * 1000);
  const hm = /^(\d{1,2}):(\d{2})$/.exec(text);
  if (hm) {
    const d = new Date(nowMs);
    d.setHours(Number(hm[1]), Number(hm[2]), 0, 0);
    if (d.getTime() <= nowMs) d.setDate(d.getDate() + 1);
    return d;
  }
  const d = new Date(text);
  return Number.isNaN(d.getTime()) ? fail(`--until must be an ISO time, HH:MM or epoch seconds, got "${text}"`) : d;
}

function pause(path, project, opts) {
  // No --until: the reset of the binding Claude window, as the status line last reported it.
  const resets = budgets(project).claude.resets_at;
  const until = opts.until ? parseUntil(opts.until) : resets ? new Date(resets * 1000) : fail("--until needed: no Claude reset time is known yet");
  const paused = { until: until.toISOString(), reason: opts.reason ?? "usage limit", ts: now() };
  return update(path, (ledger) => ({ ledger: { ...ledger, paused }, out: `paused until ${paused.until}` }));
}

function unpause(path) {
  return update(path, (ledger) => {
    if (!ledger.paused) return { ledger: null, out: "not paused" };
    const { paused: _gone, ...rest } = ledger;
    return { ledger: rest, out: "resumed" };
  });
}

// Room left on a provider's tightest window, in percent; an unknown one counts as half.
function headroom(b) {
  if (!b || b.level === "exhausted") return 0;
  const used = Math.max(b.five_hour?.pct ?? 50, b.seven_day?.pct ?? 0);
  return b.known ? 100 - used : 50;
}

const BIG = ["high", "xhigh", "max"];

// Which provider each open build task should go to, from what each approved plan has left. A provider set
// by hand (claude or codex) stays; auto is decided here. Review tasks always stay with the cross-reviewer.
// The ledger's pause, or null once its time has passed: Claude Code continues by itself after a reset, and
// nobody may have run unpause, so an old pause must not keep silencing the budget.
export function activePause(ledger, nowMs = Date.now()) {
  const p = ledger?.paused;
  if (!p) return null;
  const until = Date.parse(p.until ?? "");
  return Number.isFinite(until) && until <= nowMs ? null : p;
}

export function splitPlan(ledger, b) {
  const codexOn = Boolean(b.codex);
  const claudeRoom = headroom(b.claude);
  const codexRoom = codexOn ? headroom(b.codex) : -1;
  const claudeLevel = b.claude.level === "unknown" ? "tight" : b.claude.level;
  const open = ledger.tasks.filter((t) => !["done", "abandoned"].includes(t.status) && !isReviewTask(t));
  return open.map((t) => {
    // A provider an earlier plan-budget --apply chose is re-decided: the budget has moved since.
    const set = t.provider_by === "plan" ? "auto" : t.provider ?? "auto";
    if (set !== "auto") return { id: t.id, provider: set, why: "set on the task" };
    if (!codexOn) return { id: t.id, provider: "claude", why: "Codex not approved" };
    if (t.check === "judge") return { id: t.id, provider: "claude", why: "a judged claim stays with the Claude roles" };
    const short = (level) => level === "exhausted" || level === "low";
    const codexLevel = b.codex.level;
    // Both short: the one that is not exhausted takes it; when both are, it waits on Claude for the reset.
    if (short(claudeLevel) && short(codexLevel)) {
      if (codexLevel !== "exhausted" && claudeLevel === "exhausted") return { id: t.id, provider: "codex", why: "Claude is exhausted; Codex is low but not out" };
      return { id: t.id, provider: "claude", why: `Claude is ${claudeLevel} and Codex is ${codexLevel}: wait for a reset` };
    }
    if (short(claudeLevel)) return { id: t.id, provider: "codex", why: `Claude is ${claudeLevel}` };
    if (short(codexLevel)) return { id: t.id, provider: "claude", why: `Codex is ${codexLevel}` };
    // Both have room: big tasks to whichever has more, small ones to Codex while Claude is tight.
    if (BIG.includes(t.effort)) return { id: t.id, provider: claudeRoom >= codexRoom ? "claude" : "codex", why: `big task, more room on ${claudeRoom >= codexRoom ? "Claude" : "Codex"}` };
    if (claudeLevel === "tight") return { id: t.id, provider: "codex", why: "Claude is tight; small task" };
    return { id: t.id, provider: "claude", why: "Claude has room" };
  });
}

export function budgetLines(project) {
  const b = budgets(project);
  return [
    `Claude: ${describe(b.claude)}. ${ADVICE[b.claude.level]}`,
    `Codex: ${b.codex ? describe(b.codex) : "not approved (rerun /gateway-router:init to approve it)"}`,
  ];
}

function planBudget(path, project, opts) {
  const ledger = load(path);
  const b = budgets(project);
  const split = splitPlan(ledger, b);
  const lines = ["## Budget", ...budgetLines(project), "", "## Split"];
  lines.push(...(split.length ? split.map((s) => `- ${s.id} -> ${s.provider} (${s.why})`) : ["no open build tasks"]));
  if (b.codex) lines.push("", "Review: cross-reviewer runs Codex's review (another vendor) via node .claude/handoff.mjs codex --review.");
  lines.push("", "Codex tasks run with: node .claude/handoff.mjs codex --task <id>. Claude tasks dispatch builder with Ledger-Task: <id>.");
  if (opts.apply) {
    // Checked again under the lock: a task whose provider was set meanwhile keeps it.
    const isAuto = (t) => t && (!t.provider || t.provider === "auto" || t.provider_by === "plan");
    let applied = 0;
    update(path, (l) => ((applied = 0), {
      ledger: split.reduce((acc, s) => (isAuto(findTask(acc, s.id)) ? (applied++, withTask(acc, s.id, () => ({ provider: s.provider, provider_by: "plan" }))) : acc), l),
      out: null,
    }));
    lines.push(`Applied to ${applied} auto task(s).`);
  }
  return lines.join("\n");
}

// --- CLI -----------------------------------------------------------------------------------

function need(opts, keys) {
  const missing = keys.filter((k) => !opts[k]);
  if (missing.length) fail(`missing ${missing.map((k) => `--${k}`).join(", ")}`);
}

function positiveInt(value, fallback) {
  if (value === undefined) return fallback;
  const n = Number(value);
  if (!Number.isInteger(n) || n < 1) fail(`expected a positive integer, got "${value}"`);
  return n;
}

const FLAGS = ["take-over", "apply"];

function parse(argv) {
  const positional = [];
  const opts = {};
  for (let i = 0; i < argv.length; i++) {
    if (!argv[i].startsWith("--")) {
      positional.push(argv[i]);
      continue;
    }
    if (FLAGS.includes(argv[i].slice(2))) {
      opts[argv[i].slice(2)] = true;
      continue;
    }
    if (argv[i + 1] === undefined) fail(`${argv[i]} needs a value`);
    opts[argv[i].slice(2)] = argv[++i];
  }
  return { positional, opts };
}

const USAGE = `usage: node .claude/ledger.mjs <verb>
  init --brief <path> [--mode design|build|research] --goal "<text>" [--review-rounds N] [--stalled N] [--take-over]
                                  --mode defaults to this session's pick in the Gateway mode pane
                                  The ledger is this session's: its mode, gates and caps apply here only.
                                  After a /clear it follows the session. In a new session, init the same brief with --take-over
                                  once the user confirms the session that drove it has ended; without the flag another session's ledger is refused.
  add-task --id T1 --goal "<text>" --criterion "<text>" --check "<command>|judge" --mutation "<command>" [--review gate|none]
           [--effort low|medium|high|xhigh|max]   how hard the builder should think on this task
           [--provider claude|codex|auto]         who builds it; auto (default) lets plan-budget decide
  provider <id> claude|codex|auto  reassigns who builds a task
  plan-budget [--apply]           both plans' usage and the proposed Claude/Codex split; --apply sets it on auto tasks
  pause [--until <ISO|HH:MM|epoch>] [--reason "<text>"]   holds the work until a reset (default: Claude's next reset)
  unpause                         clears the pause once the budget is back
  status <id> todo|doing|blocked|incomplete|abandoned [--reason … --attempted … --next-decision …]
  answer <id> --text "<the user's answer>"   records it as the user's decision and reopens a blocked task
  check <id>                      runs check + mutation; the only way a task becomes done
  ruling <id> fix|reject|met|restate|escalate --text "<why>" [--criterion … --check … --mutation … --evidence …]
  decide|reject --what "<text>" --why "<text>" [--evidence "<command>"] [--by <role>]
  next "<exact next action>"
  task <id> | resume | close`;

export function run(argv, project = process.env.CLAUDE_PROJECT_DIR || process.cwd(), sid = sessionOf(null)) {
  const { positional, opts } = parse(argv);
  const [verb, ...rest] = positional;
  if (!verb || verb === "help") return { code: verb ? 0 : 2, text: USAGE };
  if (verb === "init") return { code: 0, text: init(project, sid, opts) };
  // A pointer whose ledger is gone still holds the session's mode, so close has to work on it.
  if (verb === "close" && isPerTask(project) && !activePath(project, sid) && pointer(project, sid)) {
    rmSync(pointerFile(project, sid), { force: true });
    return { code: 0, text: "closed; the pointer led to no ledger" };
  }
  const path = activePath(project, sid) ?? fail("no active ledger; start one with `init`");
  const ledger = () => load(path);
  switch (verb) {
    case "add-task":
      return { code: 0, text: addTask(path, opts) };
    case "status":
      return { code: 0, text: setStatus(path, rest[0], rest[1], opts) };
    case "check": {
      const out = check(path, project, rest[0]);
      return { code: out.done ? 0 : 1, text: out.text };
    }
    case "ruling":
      return { code: 0, text: ruling(path, rest[0], rest[1], opts) };
    case "answer":
      return { code: 0, text: answer(path, rest[0], opts) };
    case "decide":
      return { code: 0, text: record(path, "decisions", opts) };
    case "reject":
      return { code: 0, text: record(path, "rejected", opts) };
    case "next":
      if (!rest[0]) fail("next needs the exact next action");
      return { code: 0, text: update(path, (l) => ({ ledger: { ...l, next: rest.join(" ") }, out: "next recorded" })) };
    case "task":
      return { code: 0, text: JSON.stringify(findTask(ledger(), rest[0]) ?? fail(`no task ${rest[0]}`), null, 2) };
    case "resume":
      return { code: 0, text: resumeView(ledger(), relative(project, path), budgetLines(project)) };
    case "provider":
      return { code: 0, text: setProvider(path, rest[0], rest[1]) };
    case "plan-budget":
      return { code: 0, text: planBudget(path, project, opts) };
    case "pause":
      return { code: 0, text: pause(path, project, opts) };
    case "unpause":
      return { code: 0, text: unpause(path) };
    case "close":
      rmSync(pointerFile(project, sid), { force: true });
      return { code: 0, text: `closed; ${relative(project, path)} kept for the record` };
    default:
      fail(`unknown verb ${verb}\n${USAGE}`);
  }
}

export function main(argv) {
  try {
    const { code, text } = run(argv);
    (code === 0 ? process.stdout : process.stderr).write(text + "\n");
    process.exitCode = code;
  } catch (e) {
    if (!(e instanceof LedgerError)) throw e;
    process.stderr.write(`ledger: ${e.message}\n`);
    process.exitCode = 2;
  }
}

// The shim gives every model one stable command whatever the plugin's install path; it follows updates
// because SessionStart rewrites it.
export const SHIM_HEADER = "// Written by gateway-router at init and every session start. Do not edit.";

export function writeShim(project) {
  const target = join(project, ".claude", "ledger.mjs");
  const body = [
    SHIM_HEADER,
    `import { main } from ${JSON.stringify(pathToFileURL(fileURLToPath(import.meta.url)).href)};`,
    "main(process.argv.slice(2));",
    "",
  ].join("\n");
  if (existsSync(target)) {
    const current = readFileSync(target, "utf8");
    if (current === body) return target;
    // A ledger.mjs without our header is the project's own file; never replace it.
    if (!current.startsWith(SHIM_HEADER)) fail(`${target} exists and is not gateway-router's ledger shim; move it away, then rerun`);
  }
  mkdirSync(dirname(target), { recursive: true });
  writeFileSync(target, body);
  return target;
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) main(process.argv.slice(2));

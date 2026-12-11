// SessionStart: refresh the project's ledger shim (it follows plugin updates), and when a ledger is
// active, hand the fresh session its resume view so it continues from the file, not from memory.
// On a version 2 config it also owns the per-task choice: a new session goes back to the project's
// defaults, and every session is told which mode and review apply.
// Each session keeps its choices and its ledger pointer in its own directory. A /clear starts a new session
// id in the same Claude process, so its mode, review and ledger pointer move to the new id; the plugin's files in one
// that holds no ledger, names no running Claude process and has not been touched for a week are removed.
import { readInput, isInitialised, projectDir, profileOf, isPerTask, isVersion2, choiceOf, readChoice, hasPointer, gatesOff, sessionOf, sessionDir, sessionIds, sessionPid, sessionTouched, MODE_FILE, REVIEW_FILE, REVIEW_CLAIM, REVIEWS, PID_FILE } from "./common.mjs";
import { activePath, activeFile, load, resumeView, writeShim, writePid, withLock, processAlive, LedgerError, budgetLines } from "./ledger.mjs";
import { writeToolShims } from "./shims.mjs";
import { linkSync, lstatSync, mkdirSync, renameSync, rmdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";

const SESSION_FILES = ["MODE", "REVIEW", "ACTIVE"];
const SESSION_KEEP_MS = 7 * 24 * 60 * 60 * 1000;
// What a session reads as an invalid mode until its state is carried over: gates strict, the pane says which file.
const PENDING_MODE = "carry-over-pending\n";

// Removes the files a session keeps and then its directory, and nothing else: a file that is not the plugin's,
// or a directory under one of its names, stays, and so does the directory that holds it.
const removeOurs = (dir) => {
  // A link under sessions/ leads out of it, and nothing behind it is touched.
  try {
    if (!lstatSync(dir).isDirectory()) return;
  } catch {
    return;
  }
  for (const file of [...SESSION_FILES, PID_FILE]) {
    try {
      rmSync(join(dir, file), { force: true });
    } catch {}
  }
  try {
    rmdirSync(dir);
  } catch {}
};

// A link counts, whatever it points at: a dangling MODE or REVIEW is an invalid choice, and it moves with the rest.
const present = (path) => {
  try {
    lstatSync(path);
    return true;
  } catch {
    return false;
  }
};

// The session this process ran before a /clear: the one whose process id is this process's, started last.
function clearedSession(project, sid) {
  const pid = Number(process.env.CLAUDE_PID);
  const started = (id) => statSync(join(project, sessionDir(id), PID_FILE)).mtimeMs;
  return sessionIds(project)
    .filter((id) => id !== sid && sessionPid(project, id) === pid)
    .sort((a, b) => started(b) - started(a))[0];
}

// Moves the state of the session before a /clear to the new id and records the new session's process id, in
// one hold of the checkout lock, so a ledger start never sees a session that owns a pointer and no process id.
// The old directory goes only after everything else worked, and a failure puts back what it moved, so the
// next /clear finds the same state. "failed" gives the new session an unreadable mode and a review that is on:
// gates strict until then.
function carryOver(project, sid) {
  const next = join(project, sessionDir(sid));
  const moved = [];
  let kept = false;
  try {
    withLock(activeFile(project), () => {
      const from = clearedSession(project, sid);
      mkdirSync(next, { recursive: true });
      // The likeliest write to fail comes first, before anything moves.
      writePid(project, sid, true);
      try {
        if (from) {
          const files = SESSION_FILES.map((file) => [join(project, sessionDir(from), file), join(next, file)]).filter(([source]) => present(source));
          // A new session that already has a mode, a review or a ledger keeps them and nothing moves: a choice
          // stays with the ledger it was picked for.
          if (files.length && SESSION_FILES.some((file) => present(join(next, file)))) kept = true;
          else {
            for (const [source, target] of files) {
              renameSync(source, target);
              moved.push([source, target]);
            }
            removeOurs(join(project, sessionDir(from)));
          }
        }
      } catch (e) {
        for (const [source, target] of moved.reverse()) {
          try {
            renameSync(target, source);
          } catch {}
        }
        // A new session that still names this process would be taken for the one before the next /clear.
        rmSync(join(next, PID_FILE), { recursive: true, force: true });
        throw e;
      }
    });
    return kept ? "kept" : "moved";
  } catch (e) {
    process.stderr.write(`resume: the session before the /clear could not be carried over: ${e.message}\n`);
    try {
      mkdirSync(next, { recursive: true });
      if (!present(join(next, "MODE"))) writeFileSync(join(next, "MODE"), PENDING_MODE);
      if (!present(join(next, "REVIEW"))) writeFileSync(join(next, "REVIEW"), "on\n");
    } catch {}
    return "failed";
  }
}


// Under the lock a ledger start holds, and checked again there: a session reactivated since the listing stays.
function prune(project, sid) {
  try {
    withLock(activeFile(project), () => {
      for (const id of sessionIds(project)) {
        if (id === sid || present(activeFile(project, id))) continue;
        // A process id that was reused only keeps a directory longer.
        if (processAlive(sessionPid(project, id))) continue;
        if (Date.now() - sessionTouched(project, id) < SESSION_KEEP_MS) continue;
        removeOurs(join(project, sessionDir(id)));
      }
    });
  } catch {}
}

// A choice belongs to the task it was picked for. A start never switches a review off: "on" stays until
// the user turns it off. A pointer to a ledger means the task goes on, readable or not.
// What cannot be removed or read as a choice stays, and choiceOf reports it with the strict reading.
// Returns the files it could not remove.
// REVIEW is removed only while it says off. The rename claims the file, so a pick the pane writes after the
// read is either in the claim, and put back, or in a new REVIEW, which the link does not replace. Session
// starts take turns under a lock, so one never takes the file another is putting back.
function dropReviewOff(project) {
  const file = join(project, REVIEW_FILE);
  const claim = join(project, REVIEW_CLAIM);
  const isOff = () => readChoice(project, REVIEW_FILE).value === "off";
  if (!isOff() && readChoice(project, REVIEW_CLAIM).absent) return [];
  // Only a valid "off" is dropped. A failure leaves the claim, which choiceOf reads as review on, naming it.
  const settle = () => {
    try {
      if (readChoice(project, REVIEW_CLAIM).value !== "off") {
        try {
          linkSync(claim, file);
        } catch (e) {
          if (e.code !== "EEXIST") throw e;
        }
      }
      rmSync(claim, { force: true });
    } catch {}
  };
  try {
    return withLock(file, () => {
      // A claim an earlier start left behind is finished first; a file that is not one is never renamed over.
      const left = readChoice(project, REVIEW_CLAIM);
      if (REVIEWS.includes(left.value)) settle();
      // A ledger started while this start waited for the lock: its task goes on, and so does its pick.
      if (hasPointer(project) || !isOff()) return [];
      if (!left.absent && !REVIEWS.includes(left.value)) return [REVIEW_FILE];
      try {
        renameSync(file, claim);
      } catch (e) {
        return e.code === "ENOENT" ? [] : [REVIEW_FILE];
      }
      settle();
      // Still off: the claim could not be read or removed, or a new off pick came in. Either way it applies.
      return isOff() ? [REVIEW_FILE] : [];
    });
  } catch {
    return isOff() ? [REVIEW_FILE] : [];
  }
}

function resetChoice(project) {
  if (hasPointer(project)) return [];
  const kept = (file) => {
    try {
      rmSync(join(project, file), { force: true });
      return [];
    } catch {
      return [file];
    }
  };
  return [...kept(MODE_FILE), ...dropReviewOff(project)];
}

function choiceLine(project, sid, stuck, carried) {
  const { mode, review, modeFrom, reviewFrom, strict } = choiceOf(project, sid);
  return [
    `Gateway-router: mode ${mode} (${modeFrom}), review before a push ${review} (${reviewFrom}).`,
    ...(strict ? [strict] : []),
    ...(stuck.length ? [`This is a new session, but ${stuck.join(" and ")} could not be removed, so the pick of an earlier task still applies. Tell the user before the first push.`] : []),
    ...(carried === "failed" ? ["This is a /clear, but the mode, the review and the ledger of the session before it could not be carried over, so the mode here is unreadable and the gates are strict. Tell the user: /gateway-mode <mode> sets it for now, and another /clear tries the move again."] : []),
    ...(carried === "kept" ? ["This is a /clear, but this session already had a mode, a review or a ledger of its own, so those of the session before it stayed where they were. Tell the user: a ledger of that session continues once they agree to node .claude/ledger.mjs init --take-over on its brief."] : []),
    ...(carried === "unpaired" ? ["This is a /clear, but CLAUDE_PID is not set, so the session before it is unknown and its mode, review and ledger were not carried over. Tell the user: the picks are back on the project default, and a ledger continues once they agree to node .claude/ledger.mjs init --take-over on its brief."] : []),
    ...(gatesOff() ? ["GATEWAY_ROUTER_GATES=off: no hook enforces either."] : []),
    "Both are this session's own. The user changes them with /gateway-mode <mode> and /gateway-review on|off; do not write those files.",
  ].join(" ");
}

function ledgerView(project, sid) {
  // On a version 2 config the view is of the ledger that sets the mode, or of none.
  if (isVersion2(project) && !choiceOf(project, sid).ledger) return [];
  const path = activePath(project, sid);
  if (!path) return [];
  try {
    return [
      "A gateway-router ledger is active. Continue from it, not from memory: what is done, open and decided is below.",
      "Read the brief before the next dispatch. Ledger commands: node .claude/ledger.mjs help.",
      "",
      resumeView(load(path), relative(project, path), budgetLines(project)),
    ];
  } catch (e) {
    if (!(e instanceof LedgerError)) throw e;
    process.stderr.write(`resume: ${e.message}\n`);
    return [];
  }
}

const input = readInput();
if (!input || !isInitialised(projectDir(input))) process.exit(0);
const project = projectDir(input);
// The ledger belongs to the routed profile; solo and reviewed projects get no shim.
if (profileOf(project) !== "routed") process.exit(0);
try {
  writeShim(project);
} catch (e) {
  if (!(e instanceof LedgerError)) throw e;
  process.stderr.write(`resume: ${e.message}\n`);
}
try {
  for (const note of writeToolShims(project).skipped) process.stderr.write(`resume: ${note}\n`);
} catch (e) {
  process.stderr.write(`resume: could not write the limit-router shims: ${e.message}\n`);
}

const sid = sessionOf(input);
let carried = "none";
if (sid) {
  if (input.source === "clear" && process.env.CLAUDE_PID) carried = carryOver(project, sid);
  else {
    if (input.source === "clear") carried = "unpaired";
    try {
      writePid(project, sid, true);
    } catch (e) {
      process.stderr.write(`resume: ${e.message}\n`);
    }
  }
  prune(project, sid);
}
const perTask = isPerTask(project);
const stuck = perTask && input.source === "startup" ? resetChoice(project) : [];
const lines = [...(perTask ? [choiceLine(project, sid, stuck, carried)] : []), ...ledgerView(project, sid)];
if (!lines.length) process.exit(0);
process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: "SessionStart", additionalContext: lines.join("\n") } }) + "\n");

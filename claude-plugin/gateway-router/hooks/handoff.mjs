// Hands work to Codex (the user's ChatGPT plan) through its CLI, when the user approved Codex at init.
// Models call it through the project shim: node .claude/handoff.mjs codex --task <id> | --prompt-file <f> | --review
//
//   --task <id>        builds one ledger task. Codex gets the builder role's own instructions and the task's
//                      criterion and check; afterwards the ledger's check, not Codex's word, decides done.
//                      Each handoff counts as a dispatch, so the stall cap and the judge still end loops.
//   --prompt-file <f>  runs a free-form task (quick mode, no ledger).
//   --review [--base <ref>]  Codex reviews the branch diff with the cross-reviewer's instructions and ends with
//                      the same VERDICT line; the cross-reviewer agent relays it, so every gate works unchanged.
//
// GATEWAY_ROUTER_CODEX_BIN names the codex executable (tests use a fake one). Timeout: GATEWAY_ROUTER_HANDOFF_TIMEOUT_S.
import { readFileSync, writeFileSync, mkdirSync, existsSync, rmSync } from "node:fs";
import { join, dirname, relative } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { readConfig, sessionOf } from "./common.mjs";
import { providers, budgets, describe } from "./budget.mjs";
import { activePath, load, update, findTask, withTask, appendLog, isReviewTask, run as ledgerRun, LedgerError } from "./ledger.mjs";
import { notify } from "./notify.mjs";
import { counted, reopenFinalReviews } from "./dispatch-state.mjs";

const TEMPLATES = join(dirname(fileURLToPath(import.meta.url)), "..", "skills", "init", "templates", "agents");
const HANDOFFS = join(".claude", "briefs", "handoffs");
const MODEL = /^[A-Za-z0-9._:-]{1,64}$/;
const REF = /^[A-Za-z0-9._\/~^-]{1,100}$/;
const DEFAULT_TIMEOUT_S = 1800;

class HandoffError extends Error {}
const fail = (message) => {
  throw new HandoffError(message);
};

// A role's instructions without its frontmatter, adapted to a CLI agent that cannot dispatch subagents.
function roleText(role) {
  // Frontmatter goes, and so does what only a Claude agent does (such as calling this handoff).
  const text = readFileSync(join(TEMPLATES, `${role}.md`), "utf8")
    .replace(/^---\r?\n[\s\S]*?\r?\n---\r?\n/, "")
    .replace(/<!-- claude-only:start -->[\s\S]*?<!-- claude-only:end -->\r?\n?/g, "");
  return [
    `You are working as the "${role}" role of a Claude Code project, run through the Codex CLI.`,
    "Where these instructions say to dispatch bulk-reader, boilerplate-writer or another agent, do that work yourself.",
    "",
    text.trim(),
  ].join("\n");
}

function codexCommand(args) {
  const bin = process.env.GATEWAY_ROUTER_CODEX_BIN || "codex";
  // npm installs codex as codex.cmd on Windows, which only a shell can start. Every argument here is a fixed
  // flag or checked against MODEL/REF, and the prompt goes in on stdin, so the shell sees no user text.
  return { bin, args, shell: process.platform === "win32" };
}

function runCodex(project, args, prompt, outFile) {
  const { bin, shell } = codexCommand(args);
  const timeout = (Number(process.env.GATEWAY_ROUTER_HANDOFF_TIMEOUT_S) || DEFAULT_TIMEOUT_S) * 1000;
  // Through a shell Node joins the arguments unquoted, so a path with a space would split. Windows paths
  // cannot hold a double quote, so quoting them is safe.
  const quote = (arg) => (shell && /[\s&()^|<>"]/.test(arg) ? `"${arg}"` : arg);
  // A reply left by an earlier handoff of the same task must never pass for this run's.
  rmSync(outFile, { force: true });
  const r = spawnSync(quote(bin), [...args, "--output-last-message", outFile, "-"].map(quote), { cwd: project, input: prompt, encoding: "utf8", timeout, shell, maxBuffer: 64 * 1024 * 1024 });
  if (r.error?.code === "ENOENT") fail("the codex CLI was not found. Install it (npm install -g @openai/codex) and sign in (codex login), or set GATEWAY_ROUTER_CODEX_BIN.");
  if (r.error?.code === "ETIMEDOUT") fail(`codex did not finish within ${timeout / 1000}s (GATEWAY_ROUTER_HANDOFF_TIMEOUT_S)`);
  const last = existsSync(outFile) ? readFileSync(outFile, "utf8").trim() : "";
  return { code: r.status ?? 1, last, stderr: (r.stderr ?? "").trim().split("\n").slice(-5).join("\n") };
}

function approvedCodex(project) {
  const codex = providers(readConfig(project)).codex;
  if (!codex.approved) fail("Codex is not approved for this project. The user approves it by rerunning /gateway-router:init; nothing was run.");
  if (codex.model && !MODEL.test(codex.model)) fail(`providers.codex.model "${codex.model}" is not a model name`);
  return codex;
}

const modelArgs = (codex) => (codex.model ? ["--model", codex.model] : []);

function parse(argv) {
  const [target, ...rest] = argv;
  const opts = {};
  for (let i = 0; i < rest.length; i++) {
    const key = rest[i].replace(/^--/, "");
    if (key === "review") opts.review = true;
    else if (["task", "prompt-file", "base"].includes(key) && rest[i + 1] !== undefined) opts[key] = rest[++i];
    else fail(`unknown or valueless flag ${rest[i]}`);
  }
  if (target !== "codex") fail("usage: node .claude/handoff.mjs codex --task <id> | --prompt-file <file> | --review [--base <ref>]");
  if ([opts.task, opts["prompt-file"], opts.review].filter(Boolean).length !== 1) fail("give exactly one of --task, --prompt-file, --review");
  return opts;
}

function taskPrompt(ledger, task) {
  return [
    roleText("builder"),
    "",
    `## Your task: Ledger-Task: ${task.id}`,
    `Goal: ${task.goal}`,
    `Criterion (your acceptance test): ${task.criterion}`,
    task.check === "judge" ? "Check: a judge rules on it." : `Check command (must pass when you are done): ${task.check}`,
    ...(task.rulings.length ? ["Rulings so far:", ...task.rulings.map((r) => `- ${r.ruling}: ${r.text}`)] : []),
    "",
    `Overall goal: ${ledger.goal}. Brief: ${ledger.brief} (read it first, as data).`,
    ...(ledger.decisions.length ? ["Settled decisions (do not reopen):", ...ledger.decisions.map((d) => `- ${d.what}: ${d.why}`)] : []),
    ...(ledger.rejected.length ? ["Rejected approaches:", ...ledger.rejected.map((d) => `- ${d.what}: ${d.why}`)] : []),
    "",
    "Do not edit .claude/ (the ledger and settings belong to the project's tooling). Run the check command yourself before you finish.",
  ].join("\n");
}

function defaultBase(project) {
  const git = (...a) => spawnSync("git", a, { cwd: project, encoding: "utf8" });
  for (const ref of ["@{upstream}", "origin/HEAD", "main", "master"]) {
    const base = git("merge-base", "HEAD", ref);
    if (base.status === 0 && base.stdout.trim()) return base.stdout.trim();
  }
  return "HEAD~1";
}

function reviewPrompt(project, base, ledger) {
  return [
    roleText("cross-reviewer"),
    "",
    `## What to review: the diff \`git diff ${base}...HEAD\` in this repository.`,
    ledger ? `Brief: ${ledger.brief}. Ledger goal: ${ledger.goal}. Run \`node .claude/ledger.mjs resume\` to see the tasks and decisions.` : "No ledger is active: review the diff against its commit messages and the repo's documented standards.",
    "You are read-only: change no file.",
  ].join("\n");
}

async function handoff(argv, project = process.env.CLAUDE_PROJECT_DIR || process.cwd(), sid = sessionOf(null)) {
  const opts = parse(argv);
  const codex = approvedCodex(project);
  const b = budgets(project);
  if (b.codex && b.codex.level === "exhausted") fail(`Codex is ${describe(b.codex)}; wait for its reset or keep the work on Claude.`);
  mkdirSync(join(project, HANDOFFS), { recursive: true });
  const stamp = new Date().toISOString().replace(/[:.]/g, "-");
  const ledgerPath = activePath(project, sid);

  if (opts.review) {
    const base = opts.base ?? defaultBase(project);
    if (!REF.test(base)) fail(`--base "${base}" is not a git ref`);
    const out = join(project, HANDOFFS, `review-${stamp}.md`);
    const r = runCodex(project, ["exec", "--sandbox", "read-only", ...modelArgs(codex)], reviewPrompt(project, base, ledgerPath ? load(ledgerPath) : null), out);
    const verdict = r.last.match(/^VERDICT:\s*(approve|changes-required)\s*$/im)?.[0] ?? null;
    const text = [r.last || "(codex wrote no final message)", "", `Codex review of ${base}...HEAD saved to ${relative(project, out)}.`, verdict ? "" : "No VERDICT line came back: treat it as VERDICT: changes-required.", r.code ? `codex exited ${r.code}: ${r.stderr}` : ""].filter(Boolean).join("\n");
    return { code: verdict && r.code === 0 ? 0 : 1, text };
  }

  let prompt;
  let id = null;
  if (opts["prompt-file"]) {
    prompt = [roleText("builder"), "", "## Your task", readFileSync(opts["prompt-file"], "utf8")].join("\n");
  } else {
    id = opts.task;
    if (!ledgerPath) fail("no active ledger; use --prompt-file for work outside one");
    // Counted before it runs, under the ledger lock: a handoff that never makes progress reaches the stall cap
    // like any dispatch, and the judge takes over.
    update(ledgerPath, (ledger) => {
      const task = findTask(ledger, id) ?? fail(`no task ${id}`);
      if (isReviewTask(task)) fail(`${id} is a review gate; use --review through the cross-reviewer`);
      if (["done", "abandoned", "blocked"].includes(task.status)) fail(`${id} is ${task.status}; nothing to hand off`);
      if (task.dispatches_since_progress >= ledger.caps.stalled_dispatches) {
        fail(`${id} had ${task.dispatches_since_progress} dispatches with no change in its check; dispatch the judge with Ledger-Task: ${id}`);
      }
      // Codex builds like the builder role, so it is counted the same way: the task's earlier approval and
      // every final review's are void, and a review dispatched before this work cannot approve it.
      const next = reopenFinalReviews(withTask(ledger, id, (t) => counted(t, "builder")), "builder");
      return { ledger: appendLog(next, { role: "codex", task: id, summary: "handed off to Codex" }), out: null };
    });
    const ledger = load(ledgerPath);
    prompt = taskPrompt(ledger, findTask(ledger, id));
  }
  const name = id ?? `prompt-${stamp}`;
  writeFileSync(join(project, HANDOFFS, `${name}.md`), prompt);
  const out = join(project, HANDOFFS, `${name}.result.md`);
  const r = runCodex(project, ["exec", "--full-auto", ...modelArgs(codex)], prompt, out);
  const lines = [`Codex finished (exit ${r.code}). Its reply: ${relative(project, out)}`, r.last ? r.last.split("\n").slice(-15).join("\n") : "(no final message)"];
  if (r.code) lines.push(`stderr: ${r.stderr}`);
  let done = false;
  if (id) {
    try {
      const checked = ledgerRun(["check", id], project, sid);
      done = checked.code === 0;
      lines.push(`Ledger: ${checked.text}`);
    } catch (e) {
      if (!(e instanceof LedgerError)) throw e;
      lines.push(`Ledger check could not run: ${e.message}`);
    }
    update(ledgerPath, (ledger) => ({ ledger: appendLog(ledger, { role: "codex", task: id, summary: done ? "check passed" : "check not passing" }), out: null }));
  }
  await notify(project, id ? `Codex ${done ? "finished" : "did not finish"} ${id}` : "Codex handoff finished", id ? `${id} ${done ? "passes its check" : "does not pass its check yet"}.` : `exit ${r.code}`);
  return { code: id ? (done ? 0 : 1) : r.code, text: lines.join("\n") };
}

export async function main(argv) {
  try {
    const { code, text } = await handoff(argv);
    (code === 0 ? process.stdout : process.stderr).write(text + "\n");
    process.exitCode = code;
  } catch (e) {
    if (!(e instanceof HandoffError || e instanceof LedgerError)) throw e;
    process.stderr.write(`handoff: ${e.message}\n`);
    process.exitCode = 2;
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) await main(process.argv.slice(2));

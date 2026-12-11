// PreToolUse gate: main session may not pull a large file whole into context.
// Redirects to the bulk-reader agent. Subagents exempt.
import { readFileSync, existsSync } from "node:fs";
import { readInput, skipGates, block, isShellTool } from "./common.mjs";

const MIN_LINES = Number(process.env.GATEWAY_ROUTER_MIN_LINES) || 350;
// PowerShell's Get-Content and its aliases read a file whole unless a count is given.
const READERS = new Set(["cat", "head", "tail", "less", "more", "get-content", "gc", "type"]);
const SEGMENT_SEPARATORS = /\|\||&&|;/;

function lineCount(path) {
  if (!path || !existsSync(path)) return 0;
  try {
    return readFileSync(path, "utf8").split("\n").length;
  } catch {
    return 0;
  }
}

function bigFileFromRead(input) {
  const t = input.tool_input ?? {};
  const targeted = typeof t.limit === "number" && t.limit <= MIN_LINES;
  if (targeted) return null;
  return lineCount(t.file_path) > MIN_LINES ? t.file_path : null;
}

function stripQuotes(s) {
  const first = s[0], last = s[s.length - 1];
  if (s.length >= 2 && ((first === '"' && last === '"') || (first === "'" && last === "'"))) {
    return s.slice(1, -1);
  }
  return s;
}

function targetedCount(words) {
  for (let i = 0; i < words.length; i++) {
    const w = words[i];
    const attached = /^-n(\d+)$/.exec(w);
    if (attached) return Number(attached[1]);
    if (w === "-n" && /^\d+$/.test(words[i + 1] ?? "")) return Number(words[i + 1]);
    const short = /^-(\d+)$/.exec(w);
    if (short) return Number(short[1]);
  }
  return null;
}

function bigFileFromSegment(segment) {
  if (segment.includes("|")) return null;
  const words = segment.trim().split(/\s+/).filter(Boolean).map(stripQuotes);
  const reader = (words[0] ?? "").toLowerCase();
  if (!READERS.has(reader)) return null;
  if (["get-content", "gc", "type"].includes(reader)) {
    const at = words.findIndex((w) => /^-(TotalCount|Head|Tail|First|Last)$/i.test(w));
    if (at !== -1 && /^\d+$/.test(words[at + 1] ?? "")) return Number(words[at + 1]) <= MIN_LINES ? null : psTarget(words);
    const colon = words.map((w) => /^-(TotalCount|Head|Tail|First|Last):(\d+)$/i.exec(w)?.[2]).find(Boolean);
    if (colon) return Number(colon) <= MIN_LINES ? null : psTarget(words);
    return psTarget(words);
  }

  if (words[0] === "head" || words[0] === "tail") {
    const n = targetedCount(words);
    if (n !== null) {
      if (n <= MIN_LINES) return null;
      return words.slice(1).find((w) => !w.startsWith("-") && !/^\d+$/.test(w)) ?? null;
    }
  }

  const files = words.slice(1).filter((w) => !w.startsWith("-") && !/^\d+$/.test(w));
  return files.find((f) => lineCount(f) > MIN_LINES) ?? null;
}

// Get-Content parameters that take a value; anything else with a dash (-Raw, -Wait, -Force) is a switch,
// so the word after it is still a path.
const PS_VALUE_FLAG = /^-(Path|LiteralPath|TotalCount|Head|First|Tail|Last|ReadCount|Encoding|Delimiter|Filter|Include|Exclude|Stream|Credential)$/i;
function psTarget(words) {
  const bound = words.map((w) => /^-(Path|LiteralPath):(.+)$/i.exec(w)?.[2]).find(Boolean);
  if (bound) return lineCount(bound) > MIN_LINES ? bound : null;
  const at = words.findIndex((w) => /^-(Path|LiteralPath)$/i.test(w));
  const files = at !== -1 ? [words[at + 1]] : words.slice(1).filter((w, i, all) => !w.startsWith("-") && !PS_VALUE_FLAG.test(all[i - 1] ?? "") && !/^\d+$/.test(w));
  return files.find((f) => lineCount(f) > MIN_LINES) ?? null;
}

function bigFileFromBash(input) {
  const cmd = String(input.tool_input?.command ?? "");
  for (const segment of cmd.split(SEGMENT_SEPARATORS)) {
    const path = bigFileFromSegment(segment);
    if (path) return path;
  }
  return null;
}

const input = readInput();
if (skipGates(input)) process.exit(0);

const path = input.tool_name === "Read" ? bigFileFromRead(input) : isShellTool(input.tool_name) ? bigFileFromBash(input) : null;
if (!path) process.exit(0);

block([
  `READ-SIZE GATE: ${path} is over ${MIN_LINES} lines.`,
  `Reading it whole into the main session is what the gateway router exists to prevent.`,
  `Do one of these instead:`,
  `  1. Dispatch the bulk-reader agent with the file path and your question; read its bullets.`,
  `  2. Read a targeted range: Read with offset and limit, or a piped command (grep, sed -n).`,
  `Threshold: GATEWAY_ROUTER_MIN_LINES (default 350).`,
]);

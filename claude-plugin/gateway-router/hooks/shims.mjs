// Project shims for the limit-router commands, like the ledger's: written at init and every session start, so
// they follow the plugin's install path across updates. A file at one of these paths without our header is
// the project's own and is never replaced.
import { readFileSync, writeFileSync, mkdirSync, existsSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

export const TOOL_SHIM_HEADER = "// Written by limit-router at init and every session start. Do not edit.";
const here = dirname(fileURLToPath(import.meta.url));

// The status line runs usage-status.mjs; the session runs handoff.mjs.
export const TOOL_SHIMS = {
  "handoff.mjs": { module: "handoff.mjs", call: "await main(process.argv.slice(2));" },
  "usage-status.mjs": { module: "usage-capture.mjs", call: "main();" },
};

export const shimFile = (project, name) => join(project, ".claude", name);
export const isOurToolShim = (path) => existsSync(path) && readFileSync(path, "utf8").startsWith(TOOL_SHIM_HEADER);

// Writes every shim; returns the paths written and a note for each one left alone.
export function writeToolShims(project) {
  const written = [];
  const skipped = [];
  for (const [name, { module, call }] of Object.entries(TOOL_SHIMS)) {
    const target = shimFile(project, name);
    const body = [TOOL_SHIM_HEADER, `import { main } from ${JSON.stringify(pathToFileURL(join(here, module)).href)};`, call, ""].join("\n");
    if (existsSync(target)) {
      const current = readFileSync(target, "utf8");
      if (current === body) {
        written.push(target);
        continue;
      }
      if (!current.startsWith(TOOL_SHIM_HEADER)) {
        skipped.push(`${target} exists and is not limit-router's; left it alone`);
        continue;
      }
    }
    mkdirSync(dirname(target), { recursive: true });
    writeFileSync(target, body);
    written.push(target);
  }
  return { written, skipped };
}

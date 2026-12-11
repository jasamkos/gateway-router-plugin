// Phone notifications for the moments that need the user: a pause before the limit, a limit hit, a Codex
// handoff that finished or failed its check. Opt-in only: the config's notify.ntfy names an ntfy topic the
// user subscribes to in the ntfy app (https://ntfy.sh). Without one this does nothing.
// Messages carry the project folder name and a status line, never code or file contents.
import { basename } from "node:path";
import { readConfig } from "./common.mjs";

const TOPIC = /^[A-Za-z0-9_-]{6,64}$/;
const TIMEOUT_MS = 4000;

export function notifyTarget(config) {
  const ntfy = config?.notify?.ntfy;
  if (typeof ntfy !== "string" || !TOPIC.test(ntfy)) return null;
  const server = typeof config.notify.server === "string" && /^https:\/\/[^\s/]+$/.test(config.notify.server) ? config.notify.server : "https://ntfy.sh";
  return `${server}/${ntfy}`;
}

// Never throws and never holds a hook longer than TIMEOUT_MS. GATEWAY_ROUTER_NOTIFY_DRY=1 prints instead.
export async function notify(project, title, message) {
  const url = notifyTarget(readConfig(project));
  if (!url) return false;
  const body = `${basename(project)}: ${message}`;
  if (process.env.GATEWAY_ROUTER_NOTIFY_DRY === "1") {
    process.stderr.write(`notify ${url} [${title}] ${body}\n`);
    return true;
  }
  try {
    const res = await fetch(url, { method: "POST", body, headers: { Title: `limit-router: ${title}` }, signal: AbortSignal.timeout(TIMEOUT_MS) });
    return res.ok;
  } catch {
    return false;
  }
}

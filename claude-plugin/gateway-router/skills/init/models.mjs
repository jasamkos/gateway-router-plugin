// Lists the gateway's models as one row shape, whichever endpoint the gateway serves.
// LiteLLM gateway: /v1/model/info. AI Gateway (ai.aiven.io): /v1/models, which has no /v1/model/info.
// As a CLI it reads ANTHROPIC_BASE_URL and the key (which goes in a header, never argv or output). The key is
// ANTHROPIC_AUTH_TOKEN, or, when that is blank, the aiven-ai-gateway key file for this gateway: a session started with
// `aiven-ai-gateway launch claude` has a blank token by design.
//   node models.mjs --backend gateway when the base url and a token or key file are there, else native; no network
//   node models.mjs           table: alias, upstream, price per 1M tokens, context window
//   node models.mjs --json    the raw body of the endpoint that answered, for render.mjs --model-info /dev/stdin
//   node models.mjs --table F the table for a body saved earlier with --json, so one fetch serves the table and the render
import { createHash } from "node:crypto";
import { closeSync, constants, fstatSync, lstatSync, openSync, readFileSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join } from "node:path";
import { pathToFileURL } from "node:url";

const ENDPOINTS = ["/v1/model/info", "/v1/models"];
const NETWORK_CODES = ["ENOTFOUND", "EAI_AGAIN", "ECONNREFUSED", "ECONNRESET", "ETIMEDOUT", "EHOSTUNREACH", "ENETUNREACH", "EPERM", "EACCES", "UND_ERR_SOCKET", "UND_ERR_CONNECT_TIMEOUT", "CERT_HAS_EXPIRED", "SELF_SIGNED_CERT_IN_CHAIN", "UNABLE_TO_VERIFY_LEAF_SIGNATURE"];

// $ per 1M tokens, rounded so 1e-7 per token reads 0.1 and not 0.09999999999999999. null = gateway sent no price, not free.
const perM = (value) => (typeof value === "number" ? Number((value * 1e6).toFixed(4)) : null);

function fromLiteLLM(m) {
  const info = m.model_info ?? {};
  return {
    alias: m.model_name,
    upstream: m.litellm_params?.model ?? "",
    contextWindow: info.max_input_tokens ?? null,
    inPerM: perM(info.input_cost_per_token),
    outPerM: perM(info.output_cost_per_token),
  };
}

function fromAiGateway(m) {
  return {
    alias: m.id,
    upstream: "",
    contextWindow: m.context_window_tokens ?? null,
    inPerM: m.input_usd_per_million_tokens ?? null,
    outPerM: m.output_usd_per_million_tokens ?? null,
  };
}

export function normalize(json) {
  const data = json?.data;
  if (!Array.isArray(data)) throw new Error("no data array; is the gateway key valid?");
  if (data.every((m) => m?.model_name)) return data.map(fromLiteLLM);
  if (data.every((m) => m?.id)) return data.map(fromAiGateway);
  throw new Error("unknown model list shape: entries have neither model_name nor id");
}

// ponytail: first 200 wins; a 200 that is not model JSON surfaces in normalize, not as a fallback
async function fetchBody(base, token) {
  for (const path of ENDPOINTS) {
    const res = await fetch(base.replace(/\/$/, "") + path, { headers: { Authorization: `Bearer ${token}` } }).catch((err) => {
      // fetch says only "fetch failed"; the cause's code tells DNS, TLS and a refused or blocked connection apart.
      // Only a known code is printed: other text in a cause can quote the request, and the request carries the key.
      const code = NETWORK_CODES.includes(err.cause?.code) ? err.cause.code : "no known error code";
      throw new Error(`no response from ${new URL(base).host}${path} (${code}): the connection failed. If Claude Code's sandbox is on, it may be blocking the host: try this command unsandboxed`);
    });
    if (res.status === 200) return res.text();
  }
  throw new Error(`neither ${ENDPOINTS.join(" nor ")} answered 200 at ${base}`);
}

// Where aiven-ai-gateway (its internal/creds package, v0.2.0) keeps each gateway's key: the default gateway's in the
// file the Aiven Console instructions write, any other in a file named by a slug and a hash of its base url. The
// apiKeyHelper it gives Claude Code prints that file, so reading it here uses the key the session itself uses, and
// never another gateway's.
const DEFAULT_GATEWAY = "https://ai.aiven.io";
const KEY_PATTERN = /^[A-Za-z0-9._-]+$/;
const MAX_KEY_BYTES = 4096;

export function keyFileName(origin) {
  let slug = origin.replace(/[^a-z0-9.-]+/g, "-").replace(/^[.-]+|[.-]+$/g, "");
  if (slug.length > 40) slug = slug.slice(0, 40).replace(/[.-]+$/, "");
  return `${slug}-${createHash("sha256").update(origin).digest("hex").slice(0, 12)}`;
}

export function keyFile(base, home = homedir()) {
  if (!isAbsolute(home)) throw new Error("the home directory is not an absolute path, so the gateway key file cannot be located");
  return base === DEFAULT_GATEWAY ? join(home, ".config/aiven/ai-gateway-key") : join(home, ".config/aiven/ai-gateway-keys", keyFileName(base));
}

// The key in the file at path, or null when there is no file. Anything else there is an error, never "no key": a
// symlink, a FIFO (which must not block the read), an oversized file or content that is not one key. No message
// carries the content.
export function readKey(path) {
  let fd;
  try {
    // lstat as well as O_NOFOLLOW, which is 0 on Windows.
    if (lstatSync(path).isSymbolicLink()) throw Object.assign(new Error(), { code: "ELOOP" });
    fd = openSync(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0));
  } catch (err) {
    if (err.code === "ENOENT") return null;
    throw new Error(`cannot read the gateway key file ${path} (${err.code === "ELOOP" ? "it is a symlink" : err.code})`);
  }
  try {
    const info = fstatSync(fd);
    if (!info.isFile() || info.size > MAX_KEY_BYTES) throw new Error(`the gateway key file ${path} is not a regular file of at most ${MAX_KEY_BYTES} bytes`);
    const key = readFileSync(fd, "utf8").trim();
    if (!KEY_PATTERN.test(key)) throw new Error(`the gateway key file ${path} does not hold exactly one gateway key`);
    return key;
  } finally {
    closeSync(fd);
  }
}

function gatewayKey(base, token) {
  if (token) {
    // Checked here with a fixed message: fetch's own error for a bad header value quotes the value.
    if (!/^[\x21-\x7e]+$/.test(token)) throw new Error("ANTHROPIC_AUTH_TOKEN is not a usable key: it holds whitespace or characters no header value can");
    return token;
  }
  const path = keyFile(base);
  const key = readKey(path);
  if (key === null) {
    throw new Error(`no key for this gateway: ANTHROPIC_AUTH_TOKEN is blank and ${path} does not exist. Run \`aiven-ai-gateway setup claude\` (with AIVEN_AI_GATEWAY_BASE_URL set to this gateway when it is not the default), or export ANTHROPIC_AUTH_TOKEN`);
  }
  return key;
}

// JSON.parse's own message quotes the text it rejects, which here is whatever the gateway or a proxy sent.
function parse(text) {
  try {
    return JSON.parse(text);
  } catch {
    throw new Error("the model list is not valid JSON");
  }
}

const price = (value) => (value === null ? "?" : value.toFixed(2));
export const priced = (row) => `$${price(row.inPerM)} in / $${price(row.outPerM)} out per 1M`;

function table(rows) {
  return [...rows]
    .sort((a, b) => a.alias.localeCompare(b.alias))
    .map((r) => [r.alias.padEnd(20), r.upstream.padEnd(40), priced(r).padEnd(34), r.contextWindow ?? "?"].join(" "))
    .join("\n");
}

async function main() {
  const saved = process.argv.indexOf("--table");
  if (saved !== -1) {
    console.log(table(normalize(parse(readFileSync(process.argv[saved + 1], "utf8")))));
    return;
  }
  const { ANTHROPIC_BASE_URL: base, ANTHROPIC_AUTH_TOKEN: token } = process.env;
  if (process.argv.includes("--backend")) {
    console.log(base && (token || readKey(keyFile(base)) !== null) ? "gateway" : "native");
    return;
  }
  if (!base) throw new Error("set ANTHROPIC_BASE_URL");
  const body = await fetchBody(base, gatewayKey(base, token));
  console.log(process.argv.includes("--json") ? body.trimEnd() : table(normalize(parse(body))));
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  main().catch((err) => {
    process.stderr.write(`models.mjs: ${err.message}\n`);
    process.exit(1);
  });
}

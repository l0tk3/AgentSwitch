/** The agent's end of the Chatroom Kit (docs/chatroom-v0.md §6): an MCP server on stdio with the tools a session has
 *  in AgentSwitch's Chat Room. It keeps nothing and decides nothing: which tools there are and what each call answers
 *  is asked of the service, with this terminal's own hook token — so the service knows which session speaks, and the
 *  session never says so itself. When the tools change (the session was seated in its first room, or left its last)
 *  the agent is told to list them again.
 *
 *  An agent that takes MCP servers from its own configuration files only (agy, Grok: launch.ts
 *  `KIT_BROWSER_HARNESSES`) has this server as the one entry of ours there, so it carries AgentSwitch's browser too
 *  (user #712): the service gives it the browser session its terminal was given, and the browser's tools are listed
 *  beside the room's and their calls carried by the agent bridge (browser/bridgeClient.ts), run in this process.
 *
 *    node roomKitClient.js      with AGENTSWITCH_TERMINAL_URL, AGENTSWITCH_TERMINAL_ID, AGENTSWITCH_TERMINAL_HOOK_TOKEN
 *
 *  Runs as a plain script under the service's own node (no imports beyond node, erasable types only), so the same file
 *  works from dist/ and from src/ under node's type stripping. */

import { request } from "node:http";
import { createInterface } from "node:readline";
import { PassThrough } from "node:stream";

const url = process.env.AGENTSWITCH_TERMINAL_URL ?? "";
const id = process.env.AGENTSWITCH_TERMINAL_ID ?? "";
const token = process.env.AGENTSWITCH_TERMINAL_HOOK_TOKEN ?? "";

type Rpc = { readonly jsonrpc?: string; readonly id?: string | number; readonly method?: string; readonly params?: Record<string, unknown> };

const AWAY = "Channel service did not answer (it may be restarting). Try again in a moment.";
/** A watch is held by the service for minutes; a call is answered at once. */
const WATCH_WAIT_MS = 7 * 60_000, CALL_WAIT_MS = 60_000, RETRY_MS = 4000;
/** A service that does not know this terminal (yet: it is starting again and has not taken its terminals up) is asked
 *  again this often, for as long as the agent runs (user #878: one 403 across an update ended the watch for good). */
const UNKNOWN_RETRY_MS = 30_000;

function ask(body: unknown, waitMs: number): Promise<{ status: number; body: Record<string, unknown> }> {
  return new Promise((resolve, reject) => {
    const text = JSON.stringify(body);
    const req = request(`${url}/terminals/room`, { method: "POST", agent: false, headers: { "content-type": "application/json", "content-length": String(Buffer.byteLength(text)), authorization: `Bearer ${token}`, "x-agentswitch-terminal": id } }, (res) => {
      const parts: Buffer[] = [];
      res.on("data", (chunk: Buffer) => parts.push(chunk));
      res.on("end", () => { try { resolve({ status: res.statusCode ?? 0, body: JSON.parse(Buffer.concat(parts).toString("utf8") || "{}") as Record<string, unknown> }); } catch (err) { reject(err as Error); } });
      res.on("error", reject);
    });
    const timer = setTimeout(() => req.destroy(new Error("no answer in time")), waitMs);
    req.on("close", () => clearTimeout(timer));
    req.on("error", reject);
    req.end(text);
  });
}

const say = (message: unknown): void => { process.stdout.write(`${JSON.stringify(message)}\n`); };
const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));

/** The browser carried beside the room (above): its tools, and a call of one. */
type BrowserLink = { readonly tools: readonly { readonly name: string }[]; call(name: string, args: unknown): Promise<unknown>; readonly ended: () => boolean };
/** How long a browser call is waited for: the service gives one up after 330 s (browser/agents.ts CALL_DEADLINE_MS). */
const BROWSER_WAIT_MS = 6 * 60_000;
const BROWSER_AWAY = "AgentSwitch's shared browser did not answer (its service may be restarting). Try again in a moment.";
const BROWSER_GREET_MS = 5000;
const BROWSER_INSTRUCTIONS =
  "This terminal runs in AgentSwitch. To open, look at, check or operate anything in a web browser (a site, a local dev " +
  "server, a page or picture you made), use this server's browser_* tools (browser_navigate, browser_snapshot, " +
  "browser_take_screenshot, browser_click, browser_type and the rest). They drive AgentSwitch's shared browser, which the " +
  "user watches and can take over from the Mac and the iPhone, signed in as the user. It opens http(s) pages only: serve a " +
  "local file from a local server (python3 -m http.server on 127.0.0.1) and open that. Do not use any other browser (a " +
  "browser tool or agent of your own, Chrome DevTools, Playwright scripts) unless the user asks for that one by name.";
let browserLink: Promise<BrowserLink | "none" | null> | null = null;
let agentProtocol = "2025-06-18";

/** The bridge to this terminal's browser session, started once in this process; "none": this terminal has none (its
 *  browser tool is its own, or there is no browser); null: not reached now (asked again at the next list). */
async function linkBrowser(): Promise<BrowserLink | "none" | null> {
  const res = await ask({ op: "browser" }, CALL_WAIT_MS);
  if (res.status === 400) return "none";   // a service from before it carried the browser
  if (res.status !== 200) return null;
  const given = res.body.browser as { session?: unknown; token?: unknown; key?: unknown } | null | undefined;
  if (!given || typeof given.session !== "string" || typeof given.token !== "string") return "none";
  const ext = import.meta.url.endsWith(".ts") ? "ts" : "js";
  const { runBridge } = await import(new URL(`../browser/bridgeClient.${ext}`, import.meta.url).href) as { runBridge: (o: { url: string; session: string; token: string }, i: NodeJS.ReadableStream, o2: NodeJS.WritableStream, log: (line: string) => void) => Promise<number> };
  const toBridge = new PassThrough(), fromBridge = new PassThrough();
  const pending = new Map<string, (m: { result?: unknown; error?: { message?: string } } | null) => void>();
  let over = false, n = 0;
  const end = () => { over = true; for (const done of pending.values()) done(null); pending.clear(); };
  const key = typeof given.key === "string" && /^[a-z0-9.-]+$/.test(given.key) ? given.key : null;
  void runBridge({ url: key ? `${url}/profile-browser/${key}` : url, session: given.session, token: given.token }, toBridge, fromBridge, (line) => process.stderr.write(`${line}\n`))
    .catch(() => 1).then(end);
  createInterface({ input: fromBridge }).on("line", (line) => {
    let m: { id?: string | number; method?: string; result?: unknown; error?: { message?: string } };
    try { m = JSON.parse(line) as typeof m; } catch { return; }
    if (m.method) {
      // Its tools changed: the agent lists them again (and gets the browser's with the room's).
      if (m.method === "notifications/tools/list_changed") { say({ jsonrpc: "2.0", method: m.method }); return; }
      if (m.id !== undefined) toBridge.write(`${JSON.stringify(m.method === "ping" ? { jsonrpc: "2.0", id: m.id, result: {} } : { jsonrpc: "2.0", id: m.id, error: { code: -32601, message: `Method not found: ${m.method}` } })}\n`);
      return;
    }
    const done = m.id === undefined ? undefined : pending.get(String(m.id));
    if (done) { pending.delete(String(m.id)); done(m); }
  });
  const rpc = (method: string, params: unknown, waitMs = BROWSER_WAIT_MS) => new Promise<{ result?: unknown; error?: { message?: string } } | null>((resolve) => {
    if (over) { resolve(null); return; }
    const id = `kit-browser-${++n}`;
    const timer = setTimeout(() => { pending.delete(id); resolve(null); }, waitMs);
    pending.set(id, (m) => { clearTimeout(timer); resolve(m); });
    toBridge.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
  });
  const hello = await rpc("initialize", { protocolVersion: agentProtocol, capabilities: {}, clientInfo: { name: "agentswitch-chatroom", version: "1" } }, CALL_WAIT_MS);
  if (!hello?.result) { toBridge.end(); return null; }
  toBridge.write(`${JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" })}\n`);
  const listed = await rpc("tools/list", {}, CALL_WAIT_MS);
  const tools = (listed?.result as { tools?: unknown } | undefined)?.tools;
  if (!Array.isArray(tools)) { toBridge.end(); return null; }
  return {
    tools: tools.filter((t): t is { name: string } => !!t && typeof (t as { name?: unknown }).name === "string"),
    call: async (name, args) => {
      const answer = await rpc("tools/call", { name, arguments: args });
      if (!answer) return { content: [{ type: "text", text: BROWSER_AWAY }], isError: true };
      if (answer.error) return { content: [{ type: "text", text: `AgentSwitch's shared browser: ${answer.error.message ?? "the call failed"}` }], isError: true };
      return answer.result;
    },
    ended: () => over,
  };
}

/** The browser's tools for the list, the link made the first time (and again after it was lost). */
async function browser(): Promise<BrowserLink | null> {
  const had = browserLink ? await browserLink : null;
  if (had === "none") return null;
  if (had && !had.ended()) return had;
  browserLink = linkBrowser().catch(() => null);
  const now = await browserLink;
  if (now === "none") return null;
  if (!now) { browserLink = null; return null; }
  return now;
}

let known = "";       // the tools the agent was last given, as the service names that set
let watching = false;
let over = false;

/** Asks the service again and again whether the tools are still the ones the agent knows; tells the agent when not. */
async function watch(): Promise<void> {
  if (watching) return;
  watching = true;
  while (!over) {
    try {
      const res = await ask({ op: "watch", version: known }, WATCH_WAIT_MS);
      if (res.status === 403) { await sleep(UNKNOWN_RETRY_MS); continue; }   // not one the service knows — or not yet
      if (res.status !== 200) { await sleep(RETRY_MS); continue; }
      const now = String(res.body.version ?? "");
      if (now !== known) { known = now; say({ jsonrpc: "2.0", method: "notifications/tools/list_changed" }); }
    } catch { await sleep(RETRY_MS); }
  }
}

async function answer(m: Rpc): Promise<void> {
  const reply = (result: unknown): void => { if (m.id !== undefined) say({ jsonrpc: "2.0", id: m.id, result }); };
  switch (m.method) {
    case "initialize": {
      if (typeof m.params?.protocolVersion === "string") agentProtocol = m.params.protocolVersion;
      // With the browser: told to use it rather than a browser of its own (as launch.ts BROWSER_GUIDANCE tells the
      // others), the link made now, waited for a few seconds at most.
      const link = outside ? null : await Promise.race([browser().catch(() => null), sleep(BROWSER_GREET_MS).then(() => null)]);
      reply({
        protocolVersion: typeof m.params?.protocolVersion === "string" ? m.params.protocolVersion : "2025-06-18",
        capabilities: { tools: { listChanged: true } },
        serverInfo: { name: "agentswitch-chatroom", version: "1" },
        ...(link ? { instructions: BROWSER_INSTRUCTIONS } : {}),
      });
      return;
    }
    case "notifications/initialized": if (!outside) void watch(); return;
    case "ping": reply({}); return;
    case "tools/list": {
      if (outside) { reply({ tools: [] }); return; }
      const [room, link] = await Promise.all([
        ask({ op: "tools" }, CALL_WAIT_MS).then((res) => {
          if (res.status === 200) known = String(res.body.version ?? "");
          return res.status === 200 && Array.isArray(res.body.tools) ? res.body.tools as unknown[] : [];
        }).catch(() => [] as unknown[]),
        browser().catch(() => null),
      ]);
      reply({ tools: [...room, ...(link?.tools ?? [])] });
      void watch();
      return;
    }
    case "tools/call": {
      if (outside) { reply({ content: [{ type: "text", text: "Channel tools are only available inside a managed terminal." }], isError: true }); return; }
      const name = String(m.params?.name ?? "");
      const had = browserLink ? await browserLink.catch(() => null) : null;
      if (had && had !== "none" && had.tools.some((t) => t.name === name)) {
        // Lost (the service was away longer than the bridge waits for it): made again for this call.
        const link = had.ended() ? await browser().catch(() => null) : had;
        reply(link ? await link.call(name, m.params?.arguments ?? {}) : { content: [{ type: "text", text: BROWSER_AWAY }], isError: true });
        return;
      }
      try {
        const res = await ask({ op: "call", name, args: m.params?.arguments && typeof m.params.arguments === "object" ? m.params.arguments : {} }, CALL_WAIT_MS);
        if (res.status !== 200) { reply({ content: [{ type: "text", text: typeof res.body.error === "string" ? `Channel: ${res.body.error}` : AWAY }], isError: true }); return; }
        reply({ content: [{ type: "text", text: String(res.body.text ?? "") }], ...(res.body.isError === true ? { isError: true } : {}) });
      } catch { reply({ content: [{ type: "text", text: AWAY }], isError: true }); }
      return;
    }
    default:
      if (m.id !== undefined && m.method) say({ jsonrpc: "2.0", id: m.id, error: { code: -32601, message: `Method not found: ${m.method}` } });
  }
}

/** `--quiet-outside`: where the agent's own configuration names this server for every start of it (Grok's config.toml,
 *  Antigravity's mcp_config.json: neither takes a server for one start), a start outside an AgentSwitch terminal has
 *  a server with no tools instead of one that fails. */
const outside = !url || !id || !token;
if (outside && !process.argv.includes("--quiet-outside")) { process.stderr.write("Channel tools run inside a managed terminal.\n"); process.exit(1); }
const lines = createInterface({ input: process.stdin });
lines.on("line", (line) => {
  if (!line.trim()) return;
  let message: Rpc;
  try { message = JSON.parse(line) as Rpc; } catch { return; }
  void answer(message);
});
lines.on("close", () => { over = true; process.exit(0); });

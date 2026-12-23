/** Agents in the shared browser (docs/browser-v0.md §2 给 agent, §5 step 3). An agent session (a terminal's agent; a
 *  dispatched task later) gets a token the daemon mints for it alone, revoked when the session ends. Its browser tool is
 *  the bridge (bridgeClient.ts), which carries MCP to the daemon, one connection per bridge process — for a terminal's
 *  agent the bridge itself (since 2026-10-08: a terminal is not behind the credential gate, docs/profiles-v0.md §8), for
 *  a session minted with the gate `secret-gate browser -- <bridge>`. Behind each connection runs Playwright MCP, in
 *  this process, against the host's Chrome (agentMcp.ts), seeing only the session's own tabs. Between the two, this
 *  module adds what the screens need and what the gate does not see:
 *  - one call at a time per session, in order; a call on a tab a person holds waits for the hand-back (up to two
 *    minutes), then fails with words for the model; the hold is looked at again right before the call is handed over;
 *  - the tab's status (busy while a call runs) and the agent's last action for the screens' overlay, with the box of the
 *    element it acts on;
 *  - refusals of its own, whatever the gate does: no file written for an agent (`filename`) and none read (`paths`)
 *    but what a terminal's agent uploads (below), only http(s) and about:blank, no resizing of a tab the screens size, `browser_close` closing the agent's own tabs only
 *    (each once handed back), no code but the gate's own probes (probes.ts: `browser_run_code_unsafe` runs in this
 *    process) and none at all where no gate is in front, and no network or console log of a tab whose hold could not
 *    be kept out of them (heldTraffic.ts);
 *  - with no gate in front, the list the model reads: Playwright MCP's own, without the tools refused here and
 *    without the parameters that name files but an upload's (`directTools`), and answers without their links to this
 *    module's private folder (`withoutFileLinks`);
 *  - with no gate in front, uploads (2026-10-11, docs/browser-v0.md §5 上传): the files `browser_file_upload` and
 *    `browser_drop` name, each one the host lets a page have (`BrowserHost.uploadable`: no credentials, none of
 *    AgentSwitch's data, no folder), copied into the connection's folder and handed over from there — Playwright MCP
 *    takes files from its own workspace only, and what was checked is what is read;
 *  - Playwright MCP's files (unredacted snapshots, console logs) in a private folder per connection under
 *    `$AGENTSWITCH_HOME/browser` (read-denied to the executors), emptied after every call, removed with the connection.
 *  Tool arguments are never logged or audited: after the gate, a fill's text is the plaintext; with no gate, what a
 *  model types is whatever it was given. The one exception is an upload: which files went to which site is audited. */

import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { constants, copyFileSync, mkdirSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import type { BrowserAudit } from "./audit.js";
import type { BrowserHost } from "./host.js";
import { codeRefusal, EVALUATE_TOOL, RUN_CODE_TOOL } from "./probes.js";
import { CIPHERTEXT, FillRefused, type FillResolver } from "./fill.js";
import { auditUrl, UPLOAD_MAX_BYTES } from "./rules.js";
import type { MeasuredBox } from "./actionBox.js";
import { BrowserError, type TabOwner } from "./types.js";

/** The bridge script next to this module: bridgeClient.js in dist/, bridgeClient.ts under tsx (node strips its types). */
const EXT = import.meta.url.endsWith(".ts") ? "ts" : "js";
export const BRIDGE_SCRIPT = fileURLToPath(new URL(`./bridgeClient.${EXT}`, import.meta.url));

/** A call on a tab a person holds waits this long for the hand-back (browser-v0 §1 接手). */
export const HOLD_WAIT_MS = 120_000;
/** A call handed to Playwright MCP that has not answered by then is given up (Codex gives up on a tool after 300 s):
 *  the session's calls run one at a time, so one that never answers would hold up every later one for good. */
export const CALL_DEADLINE_MS = 330_000;
export const CALL_TIMED_OUT = "AgentSwitch's shared browser gave up on this call: the browser did not answer in time. Try again.";
/** Bridge processes of one session kept at once (an agent restarting its tool leaves the old one to time out). */
const MAX_CONNECTIONS = 8;
/** The box of the element a call acts on is given this long; the call does not wait longer for it. */
const BOX_MS = 1_000;
/** The engine's answers about its tabs (which is current, which is at an index, its page's kind, the grace after a
 *  hold) are waited for this long: the call fails rather than wait on a browser process that is stuck. */
export const ENGINE_ASK_MS = 10_000;
const DESCRIPTION_CHARS = 60;

export const USER_HOLDS_TAB = "The user is using this tab in AgentSwitch (they took it over) and did not hand it back within 2 minutes, so this call was not run. Try again later, or ask the user to hand the tab back.";
export const NOT_FILLED = "The ciphertext was not filled in:";
export const FILES_REFUSED = "AgentSwitch's shared browser writes no files for agents (filename) and reads none (paths) but the ones a terminal's agent uploads (browser_file_upload, browser_drop).";
export const NOT_UPLOADED = "Not uploaded in AgentSwitch's shared browser:";
const UPLOAD_RULE = "A page is given no credentials (keys, .env files, logins, tokens), none of AgentSwitch's own data, and no folders.";
/** The tools whose `paths` are files for a page. */
const UPLOAD_TOOLS = new Set(["browser_file_upload", "browser_drop"]);
/** Files in one call. */
export const MAX_UPLOAD_FILES = 16;
/** A file handed to a page is kept this long (a form may read it only when it is sent), then goes at the next call. */
export const UPLOAD_KEEP_MS = 30 * 60_000;
/** Under a connection's folder: the files handed to pages, a folder per call. Not emptied with the rest after a call. */
const UPLOADS_DIR = "uploads";
export const RESIZE_REFUSED = "In AgentSwitch's shared browser a tab's size belongs to the screens showing it; browser_resize is not available.";
export const HELD_LOGS_REFUSED = "The user used this tab in AgentSwitch; its network requests and console messages are not available to agents.";
/** Tools that read a tab's network and console records (heldTraffic.ts keeps a hold's out of them). */
const LOG_TOOLS = new Set(["browser_network_requests", "browser_network_request", "browser_console_messages"]);
/** Tools that neither point at the page nor take its picture: they run on a view drawn at a scale (browser-v0 §5).
 *  Every other one, a newer Playwright MCP's too, gets the agent's tabs at the CSS size first
 *  (`BrowserHost.agentActing`). A screenshot is one of those: Playwright's capture of a tab whose view is drawn at a
 *  scale lays the page out at the view's size in pixels and leaves it so (review, 2026-10-03, Chrome 154: a 1280×800
 *  page watched at 2 saw itself 2560×1600 from then on, what is anchored to its far edges was not in the picture, and
 *  the screens showed it at half size). Through the gate a screenshot is its masked one, which comes as
 *  `browser_run_code_unsafe` like its other checks. */
const POINTLESS_TOOLS = new Set([...LOG_TOOLS, "browser_snapshot", "browser_tabs", "browser_wait_for", "browser_navigate", "browser_navigate_back",
  "browser_evaluate"]);
const NOT_OPENED = "Not opened in AgentSwitch's shared browser:";
/** The calls whose answer is the page as a snapshot. */
const READS_PAGE = new Set(["browser_navigate", "browser_navigate_back", "browser_snapshot"]);

export type JsonRpcId = string | number;
export type JsonRpcMessage = {
  readonly jsonrpc: "2.0";
  readonly id?: JsonRpcId;
  readonly method?: string;
  readonly params?: unknown;
  readonly result?: unknown;
  readonly error?: unknown;
};

/** One connection's MCP engine (Playwright MCP, agentMcp.ts, in the browser's own process: worker/remote.ts; a fake in
 *  the tests). */
export interface EngineConnection {
  /** A message from the agent, after this module's checks. */
  receive(message: JsonRpcMessage): void;
  /** The tab the agent's next call acts on (Playwright MCP's current tab); null before it has one. */
  currentTab(): Promise<string | null>;
  /** The tab at `index` of the agent's own list (`browser_tabs` select and close). */
  tabAt(index: number): Promise<string | null>;
  /** Where `target` (a snapshot ref or a selector) is on the current tab, in the page's CSS pixels, with how far the
   *  page is scrolled there where that is known; null when unknown. */
  box(target: string): Promise<MeasuredBox | null>;
  /** Before a call is handed over: waits out the grace after a hand-back (heldTraffic.ts) and returns the tabs, held
   *  before, whose logs could not be kept clear of the hold (their log tools are then refused). */
  settle?(): Promise<readonly string[]>;
  /** The content type of a tab's document that has no body of its own (an SVG file opened as a page): there is
   *  nothing to snapshot, and the answer says so. Null for an HTML page. */
  bodiless?(tab: string): Promise<string | null>;
  /** Answers `browser_network_requests`, `browser_network_request`, and `browser_console_messages` directly from our
   *  public-event store (heldTraffic.ts, #1368 step 3) without forwarding to Playwright MCP. */
  logs?(tool: string, tab: string, args: Record<string, unknown>): Promise<string | null>;
  close(): Promise<void>;
}

export type EngineOptions = {
  readonly owner: TabOwner;
  /** The connection's private folder: Playwright MCP's output and its workspace root. */
  readonly outputDir: string;
  /** A message for the agent. */
  readonly send: (message: JsonRpcMessage) => void;
  /** The engine went away by itself (the browser's process ended): the connection is over, and the agent's bridge
   *  connects again. */
  readonly ended?: () => void;
};
export type AgentEngine = (opts: EngineOptions) => Promise<EngineConnection>;

/** What this module needs of the host. */
export type AgentHost = Pick<BrowserHost, "get" | "tabsOf" | "watch" | "setStatus" | "setAction" | "close" | "allowed" | "uploadable" | "agentActing" | "agentDone" | "fronted">;

export type BrowserAgentsOptions = {
  readonly host: AgentHost;
  readonly engine: AgentEngine;
  /** `$AGENTSWITCH_HOME/browser`: token files under `sessions/`, the connections' folders under `agents/`. */
  readonly dir: string;
  readonly audit?: BrowserAudit;
  readonly holdWaitMs?: number;
  /** Tests: how long a call handed to the engine may take (`CALL_DEADLINE_MS`). */
  readonly callDeadlineMs?: number;
  /** Tests: how long the engine's answers about its tabs are waited for (`ENGINE_ASK_MS`). */
  readonly engineAskMs?: number;
  /** Tests: how long a file handed to a page is kept (`UPLOAD_KEEP_MS`). */
  readonly uploadKeepMs?: number;
  /** Tests: the clock a file handed to a page is dated and swept by (`Date.now`). */
  readonly now?: () => number;
  readonly log?: (line: string) => void;
  /** The gate's fill (fill.ts): an agent with no gate in front types a ciphertext and the page gets its value (user
   *  #312: 一定要易用). Absent: a ciphertext is typed as the text it is. */
  readonly fill?: FillResolver;
};

/** A session as its launcher gets it: the id and token for the bridge, and the 0600 file holding the token (the bridge
 *  reads it there, so it is in no command line, environment or model context). */
export type MintedSession = { readonly id: string; readonly token: string; readonly tokenFile: string };

/** Who is at the other end of a session's bridge. `gate`: `secret-gate browser -- <bridge>` — the gate lists the tools
 *  for the model and calls the code tools itself, for its checks (probes.ts). Without it (the default: a terminal's
 *  agent) the caller is the model: no code at all, and a list without what it could never use here. */
export type MintOptions = { readonly gate?: boolean };

/** One bridge process's connection, as the API serves it. */
export type AgentConnection = {
  readonly id: string;
  readonly session: string;
  receive(message: JsonRpcMessage): void;
  close(): Promise<void>;
};

/** The browser tool of one session, as a command (a terminal's agent runs it as its `browser` MCP server; the gate, in
 *  front of a session of its own, as what `secret-gate browser --` runs): the bridge under the service's own node,
 *  pointed at the daemon's local address, with the token's file (never the token) on its command line. */
export function bridgeCommand(session: Pick<MintedSession, "id" | "tokenFile">, url: string, node: string = process.execPath, script: string = BRIDGE_SCRIPT): string[] {
  return [node, script, "--url", url, "--session", session.id, "--token-file", session.tokenFile];
}

/** The owner of a terminal's agent's tabs, named as the screens list it: `codex · AgentSwitch` (agent · folder). */
export function terminalOwner(id: string, agent: string, cwd: string): TabOwner {
  const short = agent === "claude-code" ? "claude" : agent;
  return { kind: "terminal", id, label: `${short} · ${basename(cwd) || cwd}` };
}

type Session = {
  readonly id: string;
  readonly owner: TabOwner;
  /** The gate is the bridge's client (MintOptions). */
  readonly gate: boolean;
  readonly digest: Buffer;
  readonly tokenFile: string;
  readonly connections: Map<string, Connection>;
  queue: Promise<void>;
  /** Values the gate filled for it, each with what is said in its place: taken out of every answer it gets after. */
  readonly filled: Map<string, string>;
};

type Connection = {
  readonly id: string;
  readonly session: Session;
  readonly outputDir: string;
  readonly out: (message: JsonRpcMessage) => void;
  readonly onEnd: () => void;
  engine: EngineConnection | null;
  /** Calls handed to the engine, by id: their answers come back here instead of going straight to the agent. */
  readonly pending: Map<JsonRpcId, (answer: JsonRpcMessage | null) => void>;
  /** Calls in the session's queue, not started yet. */
  readonly queued: Set<JsonRpcId>;
  /** Calls the agent cancelled before they ran (queued, or waiting for a hand-back). */
  readonly cancelled: Set<JsonRpcId>;
  /** Calls waiting for a hand-back, by id: calling one ends the wait. */
  readonly waits: Map<JsonRpcId, () => void>;
  /** `tools/list` requests of a session with no gate, by id: their answers are the model's list (`directTools`). */
  readonly listing: Set<JsonRpcId>;
  /** Calls given up while the engine had them (cancelled by the agent, or past the deadline): a late answer is dropped. */
  readonly abandoned: Set<JsonRpcId>;
  closed: boolean;
};

type Args = Record<string, unknown>;

const digest = (token: string): Buffer => createHash("sha256").update(token).digest();
const isRequest = (m: JsonRpcMessage): boolean => typeof m.method === "string" && m.id !== undefined;
const isAnswer = (m: JsonRpcMessage): boolean => m.method === undefined && m.id !== undefined;
const sameOwner = (a: Pick<TabOwner, "kind" | "id">, b: Pick<TabOwner, "kind" | "id">): boolean => a.kind === b.kind && a.id === b.id;

/** A tool result the model reads as a failure. */
const failure = (id: JsonRpcId, text: string): JsonRpcMessage => ({ jsonrpc: "2.0", id, result: { content: [{ type: "text", text: `### Error\n${text}` }], isError: true } });
const success = (id: JsonRpcId, text: string): JsonRpcMessage => ({ jsonrpc: "2.0", id, result: { content: [{ type: "text", text }] } });

/** Text from the model shown on the screens: one line, short, ciphertexts left out. */
function clean(value: unknown, max = DESCRIPTION_CHARS): string {
  const text = String(value ?? "").replace(/enc:(?:v1|ref):[A-Za-z0-9_=-]+/g, "[ciphertext]").replace(/\s+/g, " ").trim();
  return text.length > max ? `${text.slice(0, max - 1)}…` : text;
}
const quoted = (value: unknown): string => (typeof value === "string" && value.trim() ? ` "${clean(value)}"` : "");

function siteOf(raw: unknown): string {
  try { return new URL(String(raw)).host.replace(/^www\./, "") || String(raw); } catch { return clean(raw, 40); }
}

/** What the screens' overlay says the agent does (`click "Merge"`), or null for calls that leave it as it is (reading
 *  logs, the gate's own checks). Never the text typed: after the gate, it is the plaintext. */
export function describeCall(tool: string, args: Args): string | null {
  switch (tool) {
    case "browser_click": return `${args.doubleClick ? "double-click" : args.button === "right" ? "right-click" : "click"}${quoted(args.element)}`;
    case "browser_type": return `type into${quoted(args.element) || " a field"}`;
    case "browser_fill_form": {
      const fields = Array.isArray(args.fields) ? args.fields as Args[] : [];
      return fields.length === 1 ? `fill${quoted(fields[0]?.name) || " a field"}` : `fill ${fields.length} fields`;
    }
    case "browser_select_option": return `select in${quoted(args.element) || " a list"}`;
    case "browser_hover": return `hover${quoted(args.element)}`;
    case "browser_drag": return `drag${quoted(args.startElement)} to${quoted(args.endElement) || " a place"}`;
    case "browser_press_key": return `press ${clean(args.key, 20)}`;
    case "browser_navigate": return `open ${siteOf(args.url)}`;
    case "browser_navigate_back": return "back";
    case "browser_snapshot": return "read the page";
    case "browser_take_screenshot": return "screenshot";
    case "browser_wait_for": return "wait";
    case "browser_handle_dialog": return args.accept ? "accept the dialog" : "dismiss the dialog";
    case "browser_file_upload": return fileNames(args.paths) ? `upload ${fileNames(args.paths)}` : "dismiss the file chooser";
    case "browser_drop": return `drop${fileNames(args.paths) ? ` ${fileNames(args.paths)}` : ""} on${quoted(args.element) || " the page"}`;
    case "browser_tabs": return args.action === "new" ? "new tab" : null;
    default: return null;
  }
}

/** The element a call acts on, for its box. */
function targetArg(tool: string, args: Args): string | null {
  const pick = (v: unknown) => (typeof v === "string" && v.trim() ? v : null);
  if (tool === "browser_drag") return pick(args.startTarget);
  if (tool === "browser_fill_form") return Array.isArray(args.fields) ? pick((args.fields[0] as Args | undefined)?.target) : null;
  return ["browser_click", "browser_type", "browser_hover", "browser_select_option", "browser_drop"].includes(tool) ? pick(args.target) : null;
}

/** An address as Playwright MCP completes it before navigating (`localhost…` → http, anything else bare → https). */
function completed(raw: string): string {
  try { new URL(raw); return raw; } catch { return raw.startsWith("localhost") ? `http://${raw}` : `https://${raw}`; }
}

/** Every file Playwright MCP left (snapshots, console logs, a download it tried), the folder itself kept — and the
 *  files handed to pages, until they are `keepMs` old. */
function sweep(dir: string, keepMs: number, now: number = Date.now()): void {
  let entries: string[] = [];
  try { entries = readdirSync(dir); } catch { return; }
  for (const entry of entries) if (entry !== UPLOADS_DIR) rmSync(join(dir, entry), { recursive: true, force: true });
  const uploads = join(dir, UPLOADS_DIR);
  let batches: string[] = [];
  try { batches = readdirSync(uploads); } catch { return; }
  for (const batch of batches) {
    const made = Number(batch.split("-")[0]);
    if (!Number.isFinite(made) || now - made >= keepMs) rmSync(join(uploads, batch), { recursive: true, force: true });
  }
}

/** The files of an upload as the overlay names them: `"shot.png"`, or `3 files`. Empty when there are none. */
function fileNames(paths: unknown): string {
  const list = Array.isArray(paths) ? paths.filter((p): p is string => typeof p === "string" && p.trim() !== "") : [];
  return list.length === 1 ? `"${clean(basename(list[0]!))}"` : list.length ? `${list.length} files` : "";
}

export class BrowserAgents {
  private readonly sessions = new Map<string, Session>();
  private readonly log: (line: string) => void;
  private readonly sessionsDir: string;
  private readonly agentsDir: string;
  private readonly stopWatching: () => void;

  constructor(private readonly opts: BrowserAgentsOptions) {
    this.log = opts.log ?? console.error;
    this.sessionsDir = join(opts.dir, "sessions");
    this.agentsDir = join(opts.dir, "agents");
    // Nothing of an earlier run is valid now: its tokens died with it.
    for (const dir of [this.sessionsDir, this.agentsDir]) {
      rmSync(dir, { recursive: true, force: true });
      mkdirSync(dir, { recursive: true, mode: 0o700 });
    }
    this.stopWatching = opts.host.watch((ev) => {
      if (ev.type === "opened" && ev.owner.kind !== "you") opts.audit?.record({ tab: ev.id, action: "open", via: "agent", detail: { owner: `${ev.owner.kind}:${ev.owner.id}` } });
    });
  }

  /** A new session for `owner`'s agent: its id, its token and the token's file. */
  mint(owner: TabOwner, o: MintOptions = {}): MintedSession {
    let id = randomBytes(6).toString("hex");
    while (this.sessions.has(id)) id = randomBytes(6).toString("hex");
    const token = randomBytes(32).toString("base64url");
    const tokenFile = join(this.sessionsDir, `${id}.token`);
    mkdirSync(this.sessionsDir, { recursive: true, mode: 0o700 });
    writeFileSync(tokenFile, `${token}\n`, { mode: 0o600 });
    this.sessions.set(id, { id, owner, gate: o.gate === true, digest: digest(token), tokenFile, connections: new Map(), queue: Promise.resolve(), filled: new Map() });
    return { id, token, tokenFile };
  }

  /** A session a terminal that outlived the last daemon was given (docs/terminal-v0.md §10), made again with its id and
   *  its token: the agent's bridge connects again with them. */
  adopt(id: string, token: string, owner: TabOwner): void {
    if (!/^[\w-]{1,64}$/.test(id) || !token) return;
    const tokenFile = join(this.sessionsDir, `${id}.token`);
    mkdirSync(this.sessionsDir, { recursive: true, mode: 0o700 });
    writeFileSync(tokenFile, `${token}\n`, { mode: 0o600 });
    this.sessions.set(id, { id, owner, gate: false, digest: digest(token), tokenFile, connections: new Map(), queue: Promise.resolve(), filled: new Map() });
  }

  /** True when `token` is session `id`'s own and the session is live. */
  verify(id: string, token: string): boolean {
    return this.session(id, token) !== null;
  }

  /** The owner a live session acts for. */
  ownerOf(id: string): TabOwner | null {
    return this.sessions.get(id)?.owner ?? null;
  }

  /** A bridge process connects: its own Playwright MCP over the session's tabs. `send` gets every message for the agent;
   *  `onEnd` is called when the connection ends from this side (the session was revoked). */
  async connect(id: string, token: string, send: (message: JsonRpcMessage) => void, onEnd: () => void = () => undefined): Promise<AgentConnection> {
    const session = this.session(id, token);
    if (!session) throw new BrowserError("forbidden", "unknown or revoked browser session");
    if (session.connections.size >= MAX_CONNECTIONS) await this.closeConnection([...session.connections.values()][0]!);
    let connId = randomBytes(4).toString("hex");
    while (session.connections.has(connId)) connId = randomBytes(4).toString("hex");
    const outputDir = join(this.agentsDir, `${session.id}-${connId}`);
    mkdirSync(outputDir, { recursive: true, mode: 0o700 });
    const conn: Connection = { id: connId, session, outputDir, out: send, onEnd, engine: null, pending: new Map(), queued: new Set(), cancelled: new Set(), waits: new Map(), listing: new Set(), abandoned: new Set(), closed: false };
    session.connections.set(connId, conn);
    try {
      conn.engine = await this.opts.engine({ owner: session.owner, outputDir, send: (m) => this.fromEngine(conn, m), ended: () => { void this.closeConnection(conn); } });
    } catch (err) {
      session.connections.delete(connId);
      rmSync(outputDir, { recursive: true, force: true });
      this.log(`browser: agent connection did not start: ${(err as Error).message?.split("\n")[0]}`);
      throw new BrowserError("unavailable", "the shared browser's agent tools did not start");
    }
    if (conn.closed || !this.sessions.has(session.id)) {
      await conn.engine.close().catch(() => undefined);
      throw new BrowserError("forbidden", "unknown or revoked browser session");
    }
    return { id: connId, session: session.id, receive: (m) => this.fromAgent(conn, m), close: () => this.closeConnection(conn) };
  }

  /** A live connection of the session, for the bridge's next message. */
  connection(id: string, token: string, connId: string): AgentConnection | null {
    const conn = this.session(id, token)?.connections.get(connId);
    if (!conn || conn.closed) return null;
    return { id: conn.id, session: id, receive: (m) => this.fromAgent(conn, m), close: () => this.closeConnection(conn) };
  }

  /** The session ends: its token stops working, its connections close, its token file goes (one that cannot be removed
   *  is said in the log, and works no more: the token is checked against the session). */
  revoke(id: string): void {
    const session = this.sessions.get(id);
    if (!session) return;
    this.sessions.delete(id);
    for (const conn of [...session.connections.values()]) void this.closeConnection(conn);
    try { rmSync(session.tokenFile, { force: true }); } catch (err) { this.log(`browser: a session's token file was not removed: ${(err as Error)?.message?.split("\n")[0]}`); }
  }

  /** `owner`'s agent is gone (its terminal exited or was deleted): every session of it is revoked and its tabs go idle,
   *  or close with `closeTabs`. */
  end(owner: Pick<TabOwner, "kind" | "id">, closeTabs = false): void {
    for (const session of [...this.sessions.values()]) if (sameOwner(session.owner, owner)) this.revoke(session.id);
    for (const tab of this.opts.host.tabsOf(owner)) {
      if (closeTabs) void this.opts.host.close(tab.id).catch(() => undefined);
      else this.quietly(() => this.opts.host.setStatus(tab.id, "idle"));
    }
  }

  async shutdown(): Promise<void> {
    this.stopWatching();
    for (const id of [...this.sessions.keys()]) this.revoke(id);
  }

  // ---- messages

  private session(id: string, token: string): Session | null {
    const session = this.sessions.get(id);
    if (!session || typeof token !== "string" || !token) return null;
    return timingSafeEqual(session.digest, digest(token)) ? session : null;
  }

  private fromAgent(conn: Connection, message: JsonRpcMessage): void {
    if (conn.closed || !conn.engine) return;
    if (message.method === "tools/call" && isRequest(message)) { this.enqueue(conn, message); return; }
    if (message.method === "initialize" && isRequest(message)) { conn.engine.receive(withRoots(message)); return; }
    if (message.method === "tools/list" && isRequest(message) && !conn.session.gate) conn.listing.add(message.id!);
    if (message.method === "notifications/cancelled") {
      const id = (message.params as { requestId?: JsonRpcId } | undefined)?.requestId;
      if (id !== undefined && (conn.queued.has(id) || conn.waits.has(id))) { conn.cancelled.add(id); conn.waits.get(id)?.(); }
      // Already with the engine: Playwright MCP sends no answer to a cancelled call, so the queue is let go of here.
      const waiting = id !== undefined ? conn.pending.get(id) : undefined;
      if (waiting) { conn.pending.delete(id!); conn.abandoned.add(id!); waiting(null); }
    }
    conn.engine.receive(message);
  }

  private fromEngine(conn: Connection, message: JsonRpcMessage): void {
    if (conn.closed) return;
    // Playwright MCP asks the client for its roots (its workspace): the connection's private folder, answered here.
    if (message.method === "roots/list" && isRequest(message)) {
      conn.engine?.receive({ jsonrpc: "2.0", id: message.id!, result: { roots: [{ uri: pathToFileURL(conn.outputDir).href, name: "agentswitch-browser" }] } });
      return;
    }
    if (isAnswer(message)) {
      const waiting = conn.pending.get(message.id!);
      if (waiting) { conn.pending.delete(message.id!); waiting(message); return; }
      if (conn.abandoned.delete(message.id!)) return;
      if (conn.listing.delete(message.id!)) { this.send(conn, directTools(message)); return; }
    }
    this.send(conn, message);
  }

  private send(conn: Connection, message: JsonRpcMessage): void {
    if (conn.closed) return;
    try { conn.out(message); } catch (err) { this.log(`browser: agent message not sent: ${(err as Error).message}`); }
  }

  /** One call after another, per session: the agent's order is the order they run in. */
  private enqueue(conn: Connection, request: JsonRpcMessage): void {
    const session = conn.session;
    const run = () => this.call(conn, request);
    conn.queued.add(request.id!);
    session.queue = session.queue.then(run, run);
  }

  private async call(conn: Connection, request: JsonRpcMessage): Promise<void> {
    const id = request.id!;
    const owner = conn.session.owner;
    // The call stays queued until it is handed over, so the agent may cancel it during any of the waits on the way;
    // after each, a call cancelled or a connection closed goes no further.
    const gone = () => this.gone(conn, id);
    let acting = false;
    try {
      if (gone()) return;
      const params = (request.params ?? {}) as { name?: unknown; arguments?: unknown };
      const tool = typeof params.name === "string" ? params.name : "";
      const args = (params.arguments && typeof params.arguments === "object" ? params.arguments : {}) as Args;
      const refused = this.refusal(conn.session, tool, args);
      if (refused) { this.send(conn, failure(id, refused)); return; }
      const engine = conn.engine!;
      if (tool === "browser_close") {
        if (!(await this.free(conn, id, this.reachFrom(owner, tool, args, null)))) { if (!gone()) this.send(conn, failure(id, USER_HOLDS_TAB)); return; }
        if (!gone()) await this.closeAll(conn, id, owner);
        return;
      }
      const shown = describeCall(tool, args);
      const element = targetArg(tool, args);
      const pointing = !POINTLESS_TOOLS.has(tool);
      // Nobody may hold what the call acts on when it is handed over: wait for the hand-back, then make it ready (the
      // engine's answers, the element's box, the gate, the redraw), and look again with nothing awaited between that
      // look and the handing over. A screen may take a tab meanwhile, or close one so that the engine's current tab is
      // another: the call is then made ready again.
      let target: string | null = null;
      let before: string | null = null;
      let box: MeasuredBox | null = null;
      let staged = null as { readonly args: Args; readonly shown: readonly string[] } | null;
      let unsealed = null as { readonly page: string; readonly args: Args | null } | null;
      for (;;) {
        // Made ready again: the agent's tabs go back to their scale while it waits.
        if (acting) { acting = false; this.quietly(() => this.opts.host.agentDone(owner)); }
        const reach = await this.asked(this.reachOf(engine, owner, tool, args));
        if (gone()) return;
        if (!(await this.free(conn, id, reach))) { if (!gone()) this.send(conn, failure(id, USER_HOLDS_TAB)); return; }
        if (gone()) return;
        const moves = this.moves(owner);
        try {
          target = await this.asked(this.targetOf(engine, tool, args));
          before = tool === "browser_tabs" ? await this.asked(engine.currentTab()) : target;
          if (gone()) return;
          // Finding the element's box scrolls it into view: not on a tab a screen took meanwhile (review #1408).
          if (!this.unmoved(moves, owner, tool, args, target)) continue;
          box = target && element ? await this.boxOf(engine, element) : null;
          // Whether the hold's records could be kept out of the tab's logs: no answer is no call (review #1407).
          const exposed = engine.settle ? await this.asked(engine.settle()) : [];
          if (gone()) return;
          if (LOG_TOOLS.has(tool) && target && exposed.includes(target)) { this.send(conn, failure(id, HELD_LOGS_REFUSED)); return; }
          // An upload's files, checked again now (the wait above may have been long) and handed over as copies.
          if (!staged && UPLOAD_TOOLS.has(tool) && Array.isArray(args.paths) && args.paths.length) {
            const files = this.stage(conn, args.paths);
            if (typeof files === "string") { this.send(conn, failure(id, files)); return; }
            staged = { args: { ...args, paths: files.map((f) => f.copy) }, shown: files.map((f) => f.shown) };
          }
          // A room secret typed as its ciphertext (user #312): the gate gives the value for the page the field is on,
          // and the page gets that; the agent is answered without it, now and after.
          if (!conn.session.gate && this.opts.fill && (tool === "browser_type" || tool === "browser_fill_form")) {
            const page = target ? this.opts.host.get(target)?.url ?? "" : "";
            if (unsealed?.page !== page) {
              const swapped = await this.unsealed(conn.session, tool, staged?.args ?? args, page);
              if (gone()) return;
              if (typeof swapped === "string") { this.send(conn, failure(id, swapped)); return; }
              unsealed = { page, args: swapped };
            }
          }
          // Playwright's points are CSS pixels: the agent's tabs at the CSS size while it may point at the page.
          if (pointing && !acting) {
            acting = true;
            await this.opts.host.agentActing(owner).catch((err: unknown) => this.log(`browser: agent's tabs not redrawn: ${(err as Error)?.message}`));
            if (gone()) return;
          }
          if (this.unmoved(moves, owner, tool, args, target)) break;
        } finally {
          moves.stop();
        }
      }
      const handedArgs = unsealed?.args ?? staged?.args;
      const handed = handedArgs ? { ...request, params: { ...params, arguments: handedArgs } } : request;
      const uploaded = staged?.shown ?? [];
      if (target) {
        this.quietly(() => this.opts.host.setStatus(target!, "busy"));
        // The box with where the page stood when it was measured: the host moves it as the page scrolls (actionBox.ts).
        if (shown) this.quietly(() => this.opts.host.setAction(target!, { tool, description: shown, ...(box ? { box: { x: box.x, y: box.y, width: box.width, height: box.height } } : {}) }, box?.scroll));
      }
      // Handed over: a cancel now goes to the engine's pending call.
      conn.queued.delete(id);
      let answer: JsonRpcMessage | null;
      if (LOG_TOOLS.has(tool) && engine.logs) {
        const text = target ? await this.asked(engine.logs(tool, target, args)) : "No open tab.";
        answer = text === null ? await this.forward(conn, handed) : { jsonrpc: "2.0", id, result: { content: [{ type: "text", text }] } };
      } else {
        try {
          answer = await this.forward(conn, handed);
        } finally {
          if (acting) { acting = false; this.quietly(() => this.opts.host.agentDone(owner)); }
        }
      }
      const after = conn.closed ? null : await this.asked(engine.currentTab()).catch(() => null);
      // Playwright MCP brings the tab it selects to the front of Chrome's window.
      if (tool === "browser_tabs" && args.action === "select" && after) this.quietly(() => this.opts.host.fronted(after));
      for (const tab of new Set([target, after])) if (tab && this.opts.host.get(tab)) this.quietly(() => this.opts.host.setStatus(tab, "idle"));
      if (!target && after && shown) this.quietly(() => this.opts.host.setAction(after, { tool, description: shown }));
      sweep(conn.outputDir, this.opts.uploadKeepMs ?? UPLOAD_KEEP_MS, (this.opts.now ?? Date.now)());
      if (!answer) return;
      if (uploaded.length && !failed(answer)) {
        const onto = target ?? after;
        this.opts.audit?.record({ tab: onto, action: "upload", via: "agent", detail: { owner: `${owner.kind}:${owner.id}`, site: auditUrl(onto ? this.opts.host.get(onto)?.url ?? "" : ""), files: uploaded } });
      }
      if (tool === "browser_navigate" && after && !failed(answer)) {
        this.opts.audit?.record({ tab: after, action: "navigate", via: "agent", detail: { owner: `${owner.kind}:${owner.id}`, target: auditUrl(completed(String(args.url ?? ""))) } });
      }
      // A page that is not HTML (an SVG file): its snapshot is empty, which reads as a page that failed to load.
      if (READS_PAGE.has(tool) && after && !failed(answer)) {
        const type = engine.bodiless ? await this.asked(engine.bodiless(after)).catch(() => null) : null;
        if (type) answer = withNote(answer, `This page is a ${type} document, not HTML: there is nothing to snapshot. It is open and showing; use browser_take_screenshot to look at it.`);
      }
      // With no gate in front (which drops them), the answer's links to this connection's folder, emptied above.
      if (!conn.session.gate) answer = withoutFileLinks(answer, conn.outputDir);
      answer = scrubbed(answer, conn.session.filled);
      this.send(conn, !before && after && !failed(answer) ? withNote(answer, `Opened in tab "${owner.label}" of AgentSwitch's shared browser: the user sees it in AgentSwitch and can take it over.`) : answer);
    } catch (err) {
      this.log(`browser: agent call failed: ${(err as Error)?.message?.split("\n")[0]}`);
      if (!gone()) this.send(conn, failure(id, "AgentSwitch's shared browser could not run this call."));
    } finally {
      if (acting) this.quietly(() => this.opts.host.agentDone(owner));
      conn.queued.delete(id);
      conn.cancelled.delete(id);
    }
  }

  /** A person filled a value into one of `owner`'s tabs: its sessions are answered without it. */
  filledBy(owner: TabOwner, value: string, label: string): void {
    for (const session of this.sessions.values()) if (session.owner.kind === owner.kind && session.owner.id === owner.id) session.filled.set(value, `[REDACTED:${label}]`);
  }

  /** A call's ciphertexts (a whole `enc:v1:` text) given their values by the gate for `page`; null: none in it; a
   *  string: the gate's refusal, in words for the model. */
  private async unsealed(session: Session, tool: string, args: Args, page: string): Promise<Args | string | null> {
    const fill = this.opts.fill!;
    const open = async (text: unknown): Promise<string | null> => {
      if (typeof text !== "string" || !CIPHERTEXT.test(text.trim())) return null;
      if (!/^https?:/.test(page)) throw new FillRefused("a ciphertext is filled only on an http(s) page.");
      const { value, label } = await fill(text.trim(), [page]);
      session.filled.set(value, `[REDACTED:${label}]`);
      return value;
    };
    try {
      if (tool === "browser_type") {
        const value = await open(args.text);
        return value === null ? null : { ...args, text: value };
      }
      if (!Array.isArray(args.fields)) return null;
      let any = false;
      const fields = [];
      for (const f of args.fields as Args[]) {
        const value = f && typeof f === "object" ? await open(f.value) : null;
        if (value !== null) any = true;
        fields.push(value === null ? f : { ...f, value });
      }
      return any ? { ...args, fields } : null;
    } catch (err) {
      return `${NOT_FILLED} ${err instanceof FillRefused ? err.message : "the credential gate could not handle it."}`;
    }
  }

  /** The bridge's own refusals (the gate refuses most of them too; these hold whoever calls). */
  private refusal(session: Session, tool: string, args: Args): string | null {
    const owner = session.owner;
    if ("filename" in args) return FILES_REFUSED;
    if ("paths" in args) {
      if (session.gate || !UPLOAD_TOOLS.has(tool)) return FILES_REFUSED;
      const files = this.uploads(args.paths);
      if (typeof files === "string") return files;
    }
    if (tool === "browser_resize") return RESIZE_REFUSED;
    const code = codeRefusal(tool, args, session.gate);
    if (code) return code;
    const url = tool === "browser_navigate" ? args.url : tool === "browser_tabs" && args.action === "new" ? args.url : undefined;
    if (url === undefined || url === null) return null;
    if (typeof url !== "string") return `${NOT_OPENED} the address must be text.`;
    try { this.opts.host.allowed(owner, completed(url)); return null; }
    catch (err) { return `${NOT_OPENED} ${err instanceof BrowserError ? err.message : "the address was refused."}`; }
  }

  /** The files an upload names, each one a page may have, or why not in words for the model. No `paths`, or none in
   *  it, is no upload (the tool then dismisses the chooser). */
  private uploads(paths: unknown): ReturnType<AgentHost["uploadable"]>[] | string {
    if (paths === undefined || paths === null) return [];
    if (!Array.isArray(paths) || paths.some((p) => typeof p !== "string")) return `${NOT_UPLOADED} paths must be a list of absolute file paths.`;
    if (paths.length > MAX_UPLOAD_FILES) return `${NOT_UPLOADED} at most ${MAX_UPLOAD_FILES} files in one call.`;
    const files: ReturnType<AgentHost["uploadable"]>[] = [];
    for (const path of paths as string[]) {
      try { files.push(this.opts.host.uploadable(path)); }
      catch (err) {
        if (!(err instanceof BrowserError)) return `${NOT_UPLOADED} the file was refused.`;
        return `${NOT_UPLOADED} ${err.message}${err.code === "forbidden" ? ` ${UPLOAD_RULE}` : ""}`;
      }
    }
    return files;
  }

  /** The files of an upload copied into the connection's folder (a clone where the volume makes one), a folder per
   *  call and one per file under it so each keeps its name: what Playwright MCP is given, and what the page reads. */
  private stage(conn: Connection, paths: unknown): { readonly copy: string; readonly shown: string }[] | string {
    const files = this.uploads(paths);
    if (typeof files === "string") return files;
    const batch = join(conn.outputDir, UPLOADS_DIR, `${(this.opts.now ?? Date.now)()}-${randomBytes(3).toString("hex")}`);
    try {
      return files.map((file, i) => {
        const dir = join(batch, String(i));
        mkdirSync(dir, { recursive: true, mode: 0o700 });
        const copy = join(dir, file.name);
        copyFileSync(file.real, copy, constants.COPYFILE_FICLONE);
        // Not what it turned into since the check: something else than a file, or one past the limit.
        const made = statSync(copy);
        if (!made.isFile() || made.size > UPLOAD_MAX_BYTES) throw new Error("not the file that was checked");
        return { copy, shown: file.shown };
      });
    } catch {
      rmSync(batch, { recursive: true, force: true });
      return `${NOT_UPLOADED} the file could not be read.`;
    }
  }

  /** `browser_close`: the agent's own tabs, each once nobody holds it (a screen may take one while others close). */
  private async closeAll(conn: Connection, id: JsonRpcId, owner: TabOwner): Promise<void> {
    let closed = 0;
    // A cancel between two tabs closes no more of them, and is not answered (review #1406).
    for (const tab of this.opts.host.tabsOf(owner)) {
      if (this.gone(conn, id)) return;
      if (!(await this.free(conn, id, [tab.id]))) {
        if (!this.gone(conn, id)) this.send(conn, failure(id, closed ? `Closed ${closed} tab(s); ${USER_HOLDS_TAB}` : USER_HOLDS_TAB));
        return;
      }
      if (this.gone(conn, id)) return;
      if (!this.opts.host.get(tab.id)) continue;
      await this.opts.host.close(tab.id).catch(() => undefined);
      closed += 1;
    }
    if (!this.gone(conn, id)) this.send(conn, success(id, `Closed ${closed} tab(s) of this agent in AgentSwitch's shared browser.`));
  }

  /** The call was cancelled, or its connection closed: it goes no further, and is not answered. */
  private gone(conn: Connection, id: JsonRpcId): boolean {
    return conn.closed || conn.cancelled.has(id);
  }

  /** Nobody took or closed a tab of the agent's since `moves` began, and nobody holds what the call reaches. */
  private unmoved(moves: { readonly moved: () => boolean }, owner: TabOwner, tool: string, args: Args, target: string | null): boolean {
    return !moves.moved() && !this.reachFrom(owner, tool, args, target).some((tab) => this.heldNow(tab));
  }

  /** The tab the call acts on (for its status and overlay): Playwright MCP's current tab, or the one `browser_tabs`
   *  selects or closes; null for one it opens or lists. */
  private async targetOf(engine: EngineConnection, tool: string, args: Args): Promise<string | null> {
    if (tool !== "browser_tabs") return engine.currentTab();
    if (args.action !== "select" && args.action !== "close") return null;
    return typeof args.index === "number" ? engine.tabAt(args.index) : engine.currentTab();
  }

  /** Every tab the call may act on, which nobody may hold when it starts: the target; when the engine cannot tell it
   *  (no current tab known, an index it does not have), every tab of the agent's; for `browser_close`, all of them. */
  private async reachOf(engine: EngineConnection, owner: TabOwner, tool: string, args: Args): Promise<string[]> {
    const targeted = tool !== "browser_close" && (tool !== "browser_tabs" || args.action === "select" || args.action === "close");
    return this.reachFrom(owner, tool, args, targeted ? await this.targetOf(engine, tool, args) : null);
  }

  /** `reachOf` with the call's target known (`targetOf`). */
  private reachFrom(owner: TabOwner, tool: string, args: Args, target: string | null): string[] {
    const all = () => this.opts.host.tabsOf(owner).map((t) => t.id);
    if (tool === "browser_close") return all();
    if (tool === "browser_tabs" && args.action !== "select" && args.action !== "close") return [];
    return target ? [target] : all();
  }

  private heldNow(tab: string): boolean {
    return (this.opts.host.get(tab)?.heldBy ?? null) !== null;
  }

  /** Whether a tab of `owner`'s was taken or closed since: what the engine said of its tabs may be out of date then
   *  (a closed tab makes another its current one). Stopped with `stop`. */
  private moves(owner: TabOwner): { readonly moved: () => boolean; readonly stop: () => void } {
    const mine = new Set(this.opts.host.tabsOf(owner).map((t) => t.id));
    let moved = false;
    const stop = this.opts.host.watch((ev) => {
      if (ev.type === "opened") { if (sameOwner(ev.owner, owner)) mine.add(ev.id); return; }
      if (mine.has(ev.id) && (ev.type === "closed" || ev.heldBy !== null)) moved = true;
    });
    return { moved: () => moved, stop };
  }

  /** What the engine answers, or an error once it has not for `ENGINE_ASK_MS` (the browser's process may be stuck). */
  private asked<T>(answer: Promise<T>): Promise<T> {
    let timer: NodeJS.Timeout | undefined;
    const late = new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new Error("the browser did not answer in time")), this.opts.engineAskMs ?? ENGINE_ASK_MS);
      timer.unref?.();
    });
    return Promise.race([answer, late]).finally(() => clearTimeout(timer));
  }

  /** True once nobody holds any of `tabs` (at once when nobody does, or they are gone); false after the wait, or when
   *  the call was cancelled or the connection closed meanwhile. */
  private free(conn: Connection, id: JsonRpcId, tabs: readonly string[]): Promise<boolean> {
    if (this.gone(conn, id)) return Promise.resolve(false);
    if (!tabs.some((tab) => this.heldNow(tab))) return Promise.resolve(true);
    return new Promise((resolve) => {
      const done = (free: boolean) => { clearTimeout(timer); stop(); conn.waits.delete(id); resolve(free); };
      const stop = this.opts.host.watch((ev) => {
        if (!tabs.includes(ev.id) || ev.type === "opened") return;
        if (!tabs.some((tab) => this.heldNow(tab))) done(true);
      });
      const timer = setTimeout(() => done(false), this.opts.holdWaitMs ?? HOLD_WAIT_MS);
      timer.unref?.();
      conn.waits.set(id, () => done(false));
    });
  }

  private async boxOf(engine: EngineConnection, element: string): Promise<MeasuredBox | null> {
    let timer: NodeJS.Timeout | undefined;
    const late = new Promise<null>((r) => { timer = setTimeout(() => r(null), BOX_MS); timer.unref?.(); });
    const box = await Promise.race([engine.box(element).catch(() => null), late]);
    clearTimeout(timer);
    return box;
  }

  private forward(conn: Connection, request: JsonRpcMessage): Promise<JsonRpcMessage | null> {
    return new Promise((resolve) => {
      if (conn.closed || !conn.engine) { resolve(null); return; }
      const id = request.id!;
      const timer = setTimeout(() => {
        if (conn.pending.get(id) !== done) return;
        conn.pending.delete(id);
        conn.abandoned.add(id);
        this.log("browser: agent call gave no answer in time; given up so the session's next calls can run");
        resolve(failure(id, CALL_TIMED_OUT));
      }, this.opts.callDeadlineMs ?? CALL_DEADLINE_MS);
      timer.unref?.();
      const done = (answer: JsonRpcMessage | null) => { clearTimeout(timer); resolve(answer); };
      conn.pending.set(id, done);
      conn.engine.receive(request);
    });
  }

  private async closeConnection(conn: Connection): Promise<void> {
    if (conn.closed) return;
    conn.closed = true;
    conn.session.connections.delete(conn.id);
    for (const [, answer] of conn.pending) answer(null);
    conn.pending.clear();
    for (const [, stop] of conn.waits) stop();
    try { conn.onEnd(); } catch { /* the stream is gone already */ }
    await conn.engine?.close().catch((err: unknown) => this.log(`browser: agent connection did not close cleanly: ${(err as Error)?.message?.split("\n")[0]}`));
    try { rmSync(conn.outputDir, { recursive: true, force: true }); } catch (err) { this.log(`browser: an agent connection's folder was not removed: ${(err as Error)?.message?.split("\n")[0]}`); }
  }

  private quietly(fn: () => void): void {
    try { fn(); } catch { /* the tab closed meanwhile */ }
  }
}

/** Playwright MCP's `initialize`, with the roots capability declared: it then asks for the workspace, answered with the
 *  connection's private folder (rather than the daemon's working directory). */
function withRoots(message: JsonRpcMessage): JsonRpcMessage {
  const params = (message.params && typeof message.params === "object" ? message.params : {}) as Args;
  const capabilities = (params.capabilities && typeof params.capabilities === "object" ? params.capabilities : {}) as Args;
  return { ...message, params: { ...params, capabilities: { ...capabilities, roots: {} } } };
}

/** Tools left out of the list a model reads directly: the ones refused here whatever their arguments. */
const NOT_LISTED = new Set(["browser_resize", RUN_CODE_TOOL, EVALUATE_TOOL]);
/** Parameters that name a file to write or to read (`FILES_REFUSED`). */
const FILE_PARAMETERS = ["filename", "paths"];
/** What an upload tool's description says besides Playwright MCP's own. */
const UPLOAD_NOTE = `In AgentSwitch's shared browser \`paths\` are absolute paths of files on this Mac, at most ${MAX_UPLOAD_FILES}. ${UPLOAD_RULE}`;

type ListedTool = { name?: unknown; description?: unknown; inputSchema?: { properties?: Record<string, unknown>; required?: unknown } & Record<string, unknown> } & Record<string, unknown>;

/** Playwright MCP's `tools/list` answer as a model with no gate in front reads it (the gate makes the same cuts for
 *  its model: BOUNDARY.md 工具与参数): without the tools this module refuses whatever they are given, without the
 *  parameters that name files — a call with one is refused, so the model is not offered it — but the upload tools'
 *  `paths`, with the rule for them in their descriptions. Anything else of the answer is as it came. */
export function directTools(answer: JsonRpcMessage): JsonRpcMessage {
  const result = answer.result as ({ tools?: unknown } & Record<string, unknown>) | undefined;
  if (!result || !Array.isArray(result.tools)) return answer;
  const tools = (result.tools as ListedTool[]).filter((tool) => !(typeof tool?.name === "string" && NOT_LISTED.has(tool.name))).map((tool) => {
    const schema = tool?.inputSchema;
    const uploads = typeof tool?.name === "string" && UPLOAD_TOOLS.has(tool.name);
    const cut = FILE_PARAMETERS.filter((p) => !(uploads && p === "paths"));
    const named = schema?.properties && cut.some((p) => p in schema.properties!);
    if (!named && !uploads) return tool;
    const properties = Object.fromEntries(Object.entries(schema?.properties ?? {}).filter(([key]) => !cut.includes(key)));
    const required = Array.isArray(schema?.required) ? (schema.required as unknown[]).filter((key) => !cut.includes(String(key))) : schema?.required;
    return {
      ...tool,
      ...(uploads ? { description: `${typeof tool.description === "string" ? `${tool.description.replace(/\.\s*$/, "")}. ` : ""}${UPLOAD_NOTE}` } : {}),
      ...(schema ? { inputSchema: { ...schema, properties, ...(required !== undefined ? { required } : {}) } } : {}),
    };
  });
  return { ...answer, result: { ...result, tools } };
}

/** An answer's text without Playwright MCP's links to the files it also wrote (a snapshot or a log as `./page-….yml`,
 *  the file of a screenshot whose picture is in the answer; seen with the real program, scripts/browser_smoke.ts): they
 *  are in the connection's own folder `dir`, emptied after every call and not the agent's to read. Where a snapshot
 *  was only such a link, the answer says how to read the page instead. */
export function withoutFileLinks(answer: JsonRpcMessage, dir: string): JsonRpcMessage {
  const result = answer.result as ({ content?: unknown } & Record<string, unknown>) | undefined;
  if (!result || !Array.isArray(result.content)) return answer;
  const link = /^\s*-?\s*\[[^\]\n]*\]\((?:\.\/|file:\/\/|\/)[^)\n]*\)\s*$/;
  let changed = false;
  const content = (result.content as ({ type?: unknown; text?: unknown } & Record<string, unknown>)[]).map((block) => {
    if (block?.type !== "text" || typeof block.text !== "string") return block;
    const lines = block.text.split("\n");
    const kept: string[] = [];
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i]!;
      if (link.test(line)) {
        if (/^###\s+Snapshot\s*$/.test(kept[kept.length - 1] ?? "")) kept.push("Call browser_snapshot to read the page.");
        continue;
      }
      kept.push(dir && line.includes(dir) ? line.split(dir).join("(not kept)") : line);
    }
    const text = kept.join("\n");
    if (text !== block.text) changed = true;
    return text === block.text ? block : { ...block, text };
  });
  return changed ? { ...answer, result: { ...result, content } } : answer;
}

function failed(answer: JsonRpcMessage): boolean {
  return answer.error !== undefined || (answer.result as { isError?: unknown } | undefined)?.isError === true;
}

/** An answer with every value the gate filled for the session put back as its stand-in: as it is, and as code or
 *  JSON quote it (Playwright MCP shows the code it ran). */
export function scrubbed(answer: JsonRpcMessage, filled: ReadonlyMap<string, string>): JsonRpcMessage {
  if (!filled.size) return answer;
  const forms: [string, string][] = [];
  for (const [value, said] of filled) {
    for (const form of new Set([value, JSON.stringify(value).slice(1, -1), value.replace(/\\/g, "\\\\").replace(/'/g, "\\'")])) if (form) forms.push([form, said]);
  }
  forms.sort((x, y) => y[0].length - x[0].length);
  const walk = (v: unknown): unknown => {
    if (typeof v === "string") { let t = v; for (const [form, said] of forms) t = t.split(form).join(said); return t; }
    if (Array.isArray(v)) return v.map(walk);
    if (v && typeof v === "object") return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, walk(x)]));
    return v;
  };
  return walk(answer) as JsonRpcMessage;
}

function withNote(answer: JsonRpcMessage, note: string): JsonRpcMessage {
  const result = (answer.result ?? {}) as { content?: unknown[] };
  return { ...answer, result: { ...result, content: [...(Array.isArray(result.content) ? result.content : []), { type: "text", text: note }] } };
}

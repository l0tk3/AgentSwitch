/** The program of a terminal whose agent is spoken to over the Agent Client Protocol (docs/acp-v0.md) instead of
 *  through its own screen. It starts the agent as a child (`agy acp`, `opencode acp`, an adapter for Claude Code,
 *  Codex or pi), speaks JSON-RPC with it on the child's stdin and stdout, writes the conversation as plain text on
 *  this terminal, and tells the service — over the terminal's own hook channel, as pi's extension does — the session,
 *  when a turn starts and ends (and on what error), what is being written, each tool call, and each permission the
 *  agent asks for (answered by a card). What is typed into the terminal is a message to the agent; Esc stops a turn.
 *
 *  Run by node as it is (as hookClient.ts and piExtension.ts are): node's own modules, erasable types, no imports of
 *  other modules here.
 *
 *  What it is told, in the environment: AGENTSWITCH_TERMINAL_URL / _ID / _HOOK_TOKEN (the hook channel) and
 *  AGENTSWITCH_ACP_SPEC, a JSON `Spec`. */

import { spawn, type ChildProcess } from "node:child_process";
import { request } from "node:http";

type Json = Record<string, unknown>;

export type AcpSpec = {
  /** The agent's ACP program and its arguments. */
  readonly command: readonly string[];
  /** More environment for the agent alone (not for this driver). */
  readonly env?: Readonly<Record<string, string>>;
  /** The `authenticate` method to call after the handshake (agy: `gemini-api-key`), if any. */
  readonly auth?: string;
  /** A session to go on with (`session/load`); none: a new one. */
  readonly resume?: string;
  /** Set once the session is there: its mode, model and level, by the names the agent gave. */
  readonly mode?: string;
  readonly model?: string;
  readonly effort?: string;
  /** The MCP servers of the session (the Chat Room's tools). */
  readonly mcp?: readonly Json[];
  /** Sent with `session/new` and `session/load` beside the rest (`_meta`, an agent's own fields). */
  readonly sessionExtra?: Json;
  /** Where an agent departs from the protocol. */
  readonly quirks?: {
    /** A turn whose text matches this ended on an error, though it said `end_turn` (agy). */
    readonly errorText?: string;
    /** A turn that said `end_turn` with no text and no tool call ended on an error (pi). */
    readonly emptyIsError?: boolean;
    /** The config options that are the model and the level, where their ids do not say so. */
    readonly modelOption?: string;
    readonly effortOption?: string;
    /** Skip startup `set_config_option` for `effort` when the model exposes no effort option or already matches (#8431). */
    readonly optionalEffort?: boolean;
    /** Lines of the agent's stderr not worth showing. */
    readonly quietStderr?: string;
  };
};

const URL_ = process.env.AGENTSWITCH_TERMINAL_URL ?? "";
const ID = process.env.AGENTSWITCH_TERMINAL_ID ?? "";
const TOKEN = process.env.AGENTSWITCH_TERMINAL_HOOK_TOKEN ?? "";
/** How long a permission's card may take to be answered: the service's own limit is 30 minutes. */
const ASK_MS = 31 * 60_000;
const TELL_MS = 10_000;
const WRITING_MS = 150;
/** The service's control of this driver, written into the terminal as an OSC of AgentSwitch's own. */
const CONTROL = "\x1b]7502;";

// ---- the service -------------------------------------------------------------------------------------------------

function post(path: string, body: Json, waitMs: number, signal?: AbortSignal): Promise<{ status: number; body: Json }> {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) { reject(new Error("given up")); return; }
    const data = JSON.stringify(body);
    const req = request(`${URL_}${path}`, { method: "POST", agent: false, headers: { "content-type": "application/json", "content-length": Buffer.byteLength(data), authorization: `Bearer ${TOKEN}`, "x-agentswitch-terminal": ID } }, (res) => {
      let text = "";
      res.setEncoding("utf8");
      res.on("data", (d: string) => { text += d; });
      res.on("end", () => { let parsed: Json = {}; try { parsed = JSON.parse(text) as Json; } catch { /* no body */ } resolve({ status: res.statusCode ?? 0, body: parsed }); });
    });
    req.setTimeout(waitMs, () => req.destroy(new Error("no answer")));
    // Given up (a turn stopped while its permission waited): the request is closed, and the service takes its card away.
    signal?.addEventListener("abort", () => req.destroy(new Error("given up")), { once: true });
    req.on("error", reject);
    req.end(data);
  });
}

let sessionId = "";
/** One thing told to the service; its answer (`output`), or null when it gave none or could not be reached. */
async function tell(event: string, payload: Json = {}, waitMs = TELL_MS, signal?: AbortSignal): Promise<Json | null> {
  if (!URL_ || !ID || !TOKEN) return null;
  try {
    const res = await post("/terminals/hook", { event, payload: { ...(sessionId ? { session_id: sessionId } : {}), ...payload } }, waitMs, signal);
    return res.status === 200 && res.body.output && typeof res.body.output === "object" ? (res.body.output as Json) : null;
  } catch { return null; }
}

// ---- the screen --------------------------------------------------------------------------------------------------

const DIM = "\x1b[2m", BOLD = "\x1b[1m", RED = "\x1b[31m", YELLOW = "\x1b[33m", CYAN = "\x1b[36m", OFF = "\x1b[0m";
let column = 0;
function out(text: string): void {
  if (!text) return;
  process.stdout.write(text.replace(/\r?\n/g, "\r\n"));
  const last = text.lastIndexOf("\n");
  column = last < 0 ? column + text.length : text.length - last - 1;
}
/** A line of its own: what was being written is ended first. */
function line(text: string): void { out(`${column ? "\n" : ""}${text}\n`); }
const plain = (s: unknown, max = 400): string => String(s ?? "").replace(/[\x00-\x08\x0b-\x1f\x7f]/g, " ").slice(0, max);

// ---- the agent ---------------------------------------------------------------------------------------------------

type Pending = { resolve: (v: Json) => void; reject: (e: Error & { data?: unknown }) => void };

class Agent {
  private readonly child: ChildProcess;
  private buf = "";
  private next = 1;
  private readonly waiting = new Map<number, Pending>();
  private readonly stderrLines: string[] = [];
  private stderrRest = "";
  onUpdate: (update: Json) => void = () => undefined;
  onAsk: (method: string, params: Json) => Promise<Json> = async () => { throw new Error("not supported"); };
  onExit: (code: number | null, signal: string | null) => void = () => undefined;
  stderrTail(): readonly string[] { return this.stderrRest.trim() ? [...this.stderrLines, this.stderrRest.trim()] : this.stderrLines; }

  constructor(spec: AcpSpec) {
    const own = { ...process.env };
    delete own.AGENTSWITCH_ACP_SPEC;
    this.child = spawn(spec.command[0]!, spec.command.slice(1), { cwd: process.cwd(), env: { ...own, ...(spec.env ?? {}) }, stdio: ["pipe", "pipe", "pipe"] });
    const quiet = spec.quirks?.quietStderr ? new RegExp(spec.quirks.quietStderr) : null;
    this.child.stdout!.setEncoding("utf8");
    this.child.stdout!.on("data", (d: string) => this.read(d));
    this.child.stderr!.setEncoding("utf8");
    this.child.stderr!.on("data", (d: string) => {
      this.stderrRest += d;
      for (let i = this.stderrRest.indexOf("\n"); i >= 0; i = this.stderrRest.indexOf("\n")) {
        const l = this.stderrRest.slice(0, i).trim();
        this.stderrRest = this.stderrRest.slice(i + 1);
        if (l) {
          this.stderrLines.push(l);
          if (this.stderrLines.length > 20) this.stderrLines.shift();
          if (!quiet?.test(l)) line(`${DIM}${plain(l, 300)}${OFF}`);
        }
      }
    });
    this.child.on("error", (e) => { line(`${RED}${plain(e.message)}${OFF}`); this.gone(null, null); });
    this.child.on("exit", (code, signal) => this.gone(code, signal));
    this.child.stdin!.on("error", () => undefined);
  }

  private ended = false;
  private gone(code: number | null, signal: string | null): void {
    if (this.ended) return;
    this.ended = true;
    for (const p of this.waiting.values()) p.reject(new Error("the agent ended"));
    this.waiting.clear();
    this.onExit(code, signal);
  }

  private read(data: string): void {
    this.buf += data;
    for (let i = this.buf.indexOf("\n"); i >= 0; i = this.buf.indexOf("\n")) {
      const raw = this.buf.slice(0, i).trim();
      this.buf = this.buf.slice(i + 1);
      if (!raw) continue;
      let m: Json;
      try { m = JSON.parse(raw) as Json; } catch { continue; }   // not the protocol's: a stray line of its own
      if (typeof m.method === "string" && m.id !== undefined && m.id !== null) void this.asked(m.id, m.method, (m.params ?? {}) as Json);
      else if (typeof m.method === "string") { if (m.method === "session/update") this.onUpdate((((m.params ?? {}) as Json).update ?? {}) as Json); }
      else if (typeof m.id === "number") {
        const p = this.waiting.get(m.id);
        if (!p) continue;
        this.waiting.delete(m.id);
        if (m.error) {
          const e = m.error as Json;
          const data = (e.data ?? null) as Json | string | null;
          const more = typeof data === "string" ? data : data && typeof data === "object" && typeof data.message === "string" ? data.message : "";
          // (JSON-RPC's own name for the kind of error says nothing beside what the agent says went wrong.)
          const kind = typeof e.message === "string" && !(more && /^(?:internal error|server error)$/i.test(e.message.trim())) ? e.message : "";
          p.reject(Object.assign(new Error([kind, more].filter((x) => x).join(": ") || "error"), { data: e }));
        } else p.resolve((m.result ?? {}) as Json);
      }
    }
  }

  private async asked(id: unknown, method: string, params: Json): Promise<void> {
    try { this.send({ jsonrpc: "2.0", id, result: await this.onAsk(method, params) }); }
    catch (e) { this.send({ jsonrpc: "2.0", id, error: { code: -32601, message: e instanceof Error ? e.message : "not supported" } }); }
  }

  private send(message: Json): void {
    if (this.ended) return;
    try { this.child.stdin!.write(`${JSON.stringify(message)}\n`); } catch { /* it ended */ }
  }

  call(method: string, params: Json): Promise<Json> {
    const id = this.next++;
    return new Promise((resolve, reject) => {
      if (this.ended) { reject(new Error("the agent ended")); return; }
      this.waiting.set(id, { resolve, reject });
      this.send({ jsonrpc: "2.0", id, method, params });
    });
  }

  notify(method: string, params: Json): void { this.send({ jsonrpc: "2.0", method, params }); }

  /** The agent ended: asked to, and killed if it has not gone within two seconds (Claude Code's adapter does not
   *  always). Resolves once it is gone. It is in this driver's own process group — the terminal's — so the service's
   *  ending of the terminal, which signals the group, ends it and what it started even when this driver is killed
   *  outright. */
  kill(): Promise<void> {
    return new Promise((resolve) => {
      if (this.ended || !this.child.pid) { resolve(); return; }
      const hard = setTimeout(() => { try { this.child.kill("SIGKILL"); } catch { /* gone */ } }, 2000);
      this.child.once("exit", () => { clearTimeout(hard); resolve(); });
      try { this.child.stdin!.end(); } catch { /* closed */ }
      try { this.child.kill("SIGTERM"); } catch { /* gone */ }
    });
  }
}

// ---- a tool call in the words the service reads (Claude Code's tools) ----------------------------------------------

/** ACP's kind of a tool call and what it was given, as the tool and input the service's activity line and its
 *  protected paths read. */
export function toolOf(call: Json): { tool: string; input: Json } {
  const raw = (call.rawInput && typeof call.rawInput === "object" ? call.rawInput : {}) as Json;
  const locations = Array.isArray(call.locations) ? (call.locations as Json[]) : [];
  const path = [raw.file_path, raw.target_file, raw.path, raw.filePath, raw.abs_path, raw.target_directory, locations[0]?.path].find((x) => typeof x === "string" && x) as string | undefined;
  const command = [raw.command, raw.cmd, raw.CommandLine].map((x) => (Array.isArray(x) ? x.join(" ") : x)).find((x) => typeof x === "string" && x) as string | undefined;
  const title = plain(call.title, 200);
  switch (call.kind) {
    case "execute": return { tool: "Bash", input: { command: command ?? title } };
    case "read": return { tool: "Read", input: { file_path: path ?? title } };
    case "edit": case "delete": case "move": return { tool: "Edit", input: { file_path: path ?? title } };
    case "search": return { tool: "Grep", input: { pattern: plain(raw.pattern ?? raw.query ?? title, 200), ...(path ? { path } : {}) } };
    case "fetch": return { tool: "WebFetch", input: { url: plain(raw.url ?? title, 400) } };
    default: {
      const head = title.split(/[\s:(]/, 1)[0] ?? "";
      if (command || head === "run_terminal_command" || head === "monitor") return { tool: "Bash", input: { command: command ?? title } };
      if (head === "read_file") return { tool: "Read", input: { file_path: path ?? title } };
      if (head === "search_replace" || head === "hashline_edit") return { tool: "Edit", input: { file_path: path ?? title } };
      if (head === "write") return { tool: "Write", input: { file_path: path ?? title } };
      if (head === "grep") return { tool: "Grep", input: { pattern: plain(raw.pattern ?? raw.query ?? title, 200), ...(path ? { path } : {}) } };
      if (head === "list_dir") return { tool: "LS", input: path ? { path } : raw };
      if (head === "web_fetch") return { tool: "WebFetch", input: { url: plain(raw.url ?? title, 400) } };
      return { tool: title || "Tool", input: path ? { file_path: path } : raw };
    }
  }
}

/** The option of a permission request that says `allow` or not, by its kind: once before always. */
export function optionFor(options: readonly Json[], allow: boolean): string | null {
  const kinds = allow ? ["allow_once", "allow_always"] : ["reject_once", "reject_always"];
  for (const k of kinds) { const o = options.find((x) => x.kind === k); if (o && typeof o.optionId === "string") return o.optionId; }
  return null;
}

// ---- what is typed -------------------------------------------------------------------------------------------------

type Typed = { readonly kind: "text"; readonly text: string } | { readonly kind: "enter" | "stop" | "end" | "erase" } | { readonly kind: "control"; readonly body: string };

/** The terminal's input, cut into what it means here: text (a paste whole, its line ends kept), Enter, Esc or ^C
 *  (stop), ^D (end), backspace, and a control of the service's (`ESC ] 7502 ; json BEL`). Other escape sequences —
 *  arrows, reports — mean nothing here. A sequence cut by the end of a chunk is kept for the next. */
export class Keys {
  private rest = "";
  private pasting = false;
  feed(chunk: string): Typed[] {
    const out: Typed[] = [];
    let s = this.rest + chunk;
    this.rest = "";
    const text = (t: string) => { if (t) { const last = out[out.length - 1]; if (last?.kind === "text") out[out.length - 1] = { kind: "text", text: last.text + t }; else out.push({ kind: "text", text: t }); } };
    while (s) {
      if (this.pasting) {
        const end = s.indexOf("\x1b[201~");
        if (end < 0) {
          // The end mark may be cut: what could be its start is kept back.
          const keep = Math.max(0, s.length - 5), cut = s.indexOf("\x1b", keep);
          if (cut >= 0) { text(s.slice(0, cut).replace(/\r\n?/g, "\n")); this.rest = s.slice(cut); } else text(s.replace(/\r\n?/g, "\n"));
          return out;
        }
        text(s.slice(0, end).replace(/\r\n?/g, "\n"));
        s = s.slice(end + 6);
        this.pasting = false;
        continue;
      }
      const c = s[0]!;
      if (c === "\x1b") {
        if (s.startsWith("\x1b[200~")) { this.pasting = true; s = s.slice(6); continue; }
        if (s.startsWith(CONTROL)) {
          const end = s.indexOf("\x07");
          if (end < 0) { this.rest = s; return out; }
          out.push({ kind: "control", body: s.slice(CONTROL.length, end) });
          s = s.slice(end + 1);
          continue;
        }
        if (s.length === 1) { out.push({ kind: "stop" }); return out; }   // Esc alone, as it is typed
        if ("\x1b[200~".startsWith(s) || CONTROL.startsWith(s)) { this.rest = s; return out; }
        const csi = /^\x1b\[[0-9;?<>=]*[ -/]*[@-~]/.exec(s) ?? /^\x1b[O][@-~]/.exec(s) ?? /^\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/.exec(s);
        if (csi) { s = s.slice(csi[0].length); continue; }
        if (/^\x1b[\[\]O][0-9;?<>=]*$/.test(s)) { this.rest = s; return out; }   // one cut short
        out.push({ kind: "stop" });
        s = s.slice(1);
        continue;
      }
      if (c === "\r" || c === "\n") { out.push({ kind: "enter" }); s = s.slice(c === "\r" && s[1] === "\n" ? 2 : 1); continue; }
      if (c === "\x03") { out.push({ kind: "stop" }); s = s.slice(1); continue; }
      if (c === "\x04") { out.push({ kind: "end" }); s = s.slice(1); continue; }
      if (c === "\x7f" || c === "\b") { out.push({ kind: "erase" }); s = s.slice(1); continue; }
      if (c < " " && c !== "\t") { s = s.slice(1); continue; }
      const m = /^[^\x00-\x08\x0a-\x1f\x7f]+/.exec(s)!;
      text(m[0]);
      s = s.slice(m[0].length);
    }
    return out;
  }
}

// ---- the conversation ---------------------------------------------------------------------------------------------

async function main(): Promise<void> {
  let spec: AcpSpec;
  try { spec = JSON.parse(process.env.AGENTSWITCH_ACP_SPEC ?? "") as AcpSpec; if (!Array.isArray(spec.command) || !spec.command.length) throw new Error("no command"); }
  catch { process.stderr.write("acpDriver: AGENTSWITCH_ACP_SPEC is missing or not a spec\n"); process.exit(2); }
  const quirks = spec.quirks ?? {};
  const errorText = quirks.errorText ? new RegExp(quirks.errorText) : null;

  process.stdout.write("\x1b[?2004h");   // a pasted message comes marked, its line ends kept
  line(`${DIM}AgentSwitch · ACP · ${plain(spec.command.map((a) => a.split("/").pop()).slice(0, 3).join(" "), 80)}${OFF}`);

  const agent = new Agent(spec);
  let options: Json[] = [];          // the session's config options, as last told
  let hasSetModel = false;           // `session/set_model`, where the model is no config option
  let running = false, prompting = false, stopping = false, exiting = false;
  let said = "", thought = "", tools = 0;
  const queue: { readonly text: string; readonly handoff?: string }[] = [];
  const pendingDropped = new Set<string>();
  let flushingDropped = false;
  let activeHandoffId: string | null = null;
  const asks = new Set<() => void>();   // permission requests open now: each ended when the turn is stopped
  const flushDropped = (): void => {
    if (flushingDropped || exiting || !pendingDropped.size || !URL_ || !ID || !TOKEN) return;
    flushingDropped = true;
    void (async () => {
      try {
        while (!exiting && pendingDropped.size) {
          const batch = [...pendingDropped];
          try {
            const r = await post("/terminals/hook", { event: "AcpHandoffsDropped", payload: { ...(sessionId ? { session_id: sessionId } : {}), droppedHandoffs: batch } }, TELL_MS);
            if (r.status === 200 || r.status === 403) { for (const id of batch) pendingDropped.delete(id); continue; }
          } catch { /* retry until confirmed */ }
          await new Promise<void>((r) => { setTimeout(r, 200).unref?.(); });
        }
      } finally { flushingDropped = false; }
    })();
  };

  // What is being written, to the service: its text so far, at most so often.
  let writingTimer: NodeJS.Timeout | null = null;
  let writingDue: Json | null = null;
  const writing = (w: Json | null) => {
    if (w === null) { if (writingTimer) clearTimeout(writingTimer); writingTimer = null; writingDue = null; void tell("AcpWriting", { done: true }); return; }
    writingDue = w;
    if (writingTimer) return;
    writingTimer = setTimeout(() => { writingTimer = null; const due = writingDue; writingDue = null; if (due) void tell("AcpWriting", due); }, WRITING_MS);
  };

  let section: "" | "said" | "thought" = "";
  let loading = false;
  agent.onUpdate = (u) => {
    if (loading) return;   // a session gone on with replays what was said in it: it is in its record already
    const content = (u.content ?? {}) as Json;
    switch (u.sessionUpdate) {
      case "agent_message_chunk": {
        const t = typeof content.text === "string" ? content.text : "";
        if (!t) return;
        if (section !== "said") { if (column) out("\n"); section = "said"; thought = ""; }
        said += t;
        out(t);
        writing({ text: said.slice(-60_000) });
        return;
      }
      case "agent_thought_chunk": {
        const t = typeof content.text === "string" ? content.text : "";
        if (!t) return;
        if (section !== "thought") { if (column) out("\n"); section = "thought"; thought = ""; }
        thought += t;
        out(`${DIM}${t}${OFF}`);
        writing({ text: thought.slice(-60_000), thinking: true });
        return;
      }
      case "tool_call": {
        tools++;
        section = "";
        const { tool, input } = toolOf(u);
        line(`${CYAN}●${OFF} ${plain(u.title || tool, 200)}`);
        void tell("AcpTool", { tool_name: tool, tool_input: input, tool_use_id: String(u.toolCallId ?? "") });
        return;
      }
      case "tool_call_update": {
        if (u.status === "completed" || u.status === "failed") {
          section = "";
          line(`  ${u.status === "failed" ? `${RED}✗` : `${DIM}✓`}${OFF}${u.title ? ` ${DIM}${plain(u.title, 160)}${OFF}` : ""}`);
          void tell("AcpToolEnd", { tool_use_id: String(u.toolCallId ?? ""), failed: u.status === "failed" });
        }
        return;
      }
      case "plan": {
        section = "";
        for (const e of Array.isArray(u.entries) ? (u.entries as Json[]) : []) line(`${DIM}${e.status === "completed" ? "☑" : e.status === "in_progress" ? "▸" : "☐"} ${plain(e.content, 200)}${OFF}`);
        return;
      }
      case "config_option_update": case "config_options_update": if (Array.isArray(u.configOptions)) options = u.configOptions as Json[]; return;
      case "session_info_update": if (typeof u.title === "string" && u.title.trim()) process.stdout.write(`\x1b]2;${plain(u.title, 120)}\x07`); return;
      default: return;
    }
  };

  agent.onAsk = async (method, params) => {
    if (method !== "session/request_permission") throw new Error(`${method}: not supported by this client`);
    const call = (params.toolCall ?? {}) as Json;
    const offered = Array.isArray(params.options) ? (params.options as Json[]) : [];
    const { tool, input } = toolOf(call);
    section = "";
    line(`${YELLOW}?${OFF} ${plain(call.title || tool, 200)} ${DIM}— answer on the card${OFF}`);
    const given = new AbortController();
    const stop = () => given.abort();
    asks.add(stop);
    const answer = await tell("AcpPermission", { tool_name: tool, tool_input: input, tool_use_id: String(call.toolCallId ?? ""), title: plain(call.title, 200) }, ASK_MS, given.signal);
    asks.delete(stop);
    if (stopping) return { outcome: { outcome: "cancelled" } };
    const allow = answer?.decision === "allow";
    const optionId = optionFor(offered, allow);
    line(`  ${allow ? `${DIM}allowed` : `${RED}not allowed`}${OFF}`);
    return optionId ? { outcome: { outcome: "selected", optionId } } : { outcome: { outcome: "cancelled" } };
  };

  const finish = (code: number) => {
    if (exiting) return;
    exiting = true;
    process.stdout.write("\x1b[?2004l");
    try { process.stdin.setRawMode?.(false); } catch { /* not a terminal */ }
    process.stdin.pause();
    void agent.kill().then(() => process.exit(code));
  };
  agent.onExit = (code, signal) => {
    if (exiting) return;
    const why = `the agent ended${signal ? ` (${signal})` : code ? ` (exit ${code})` : ""}`;
    line(`${RED}${why}${OFF}`);
    void (running ? tell("AcpTurnEnd", { error: why }) : Promise.resolve(null)).then(() => finish(code ?? 1));
  };
  for (const sig of ["SIGHUP", "SIGTERM", "SIGINT"] as const) process.on(sig, () => finish(129));

  // What is typed is read from the start — a terminal not yet in raw mode cuts a long line and takes ^C for its own —
  // and kept until the session is there.
  const early: string[] = [];
  const earlyControls: string[] = [];
  let submit = (text: string, _handoff?: string): void => { if (text.trim()) early.push(text); };
  let stopTurn = (): void => undefined;
  let control = async (body: string): Promise<void> => { earlyControls.push(body); };
  let prompt = (): void => undefined;
  // What is typed.
  const keys = new Keys();
  let typed = "";
  let endAsked = 0;
  try { process.stdin.setRawMode?.(true); } catch { /* not a terminal: lines as they come */ }
  process.stdin.setEncoding("utf8");
  process.stdin.on("data", (d: string) => {
    for (const k of keys.feed(d)) {
      if (k.kind === "control") { void control(k.body); continue; }
      if (k.kind === "text") { typed += k.text; out(k.text); continue; }
      if (k.kind === "erase") { if (typed) { typed = [...typed].slice(0, -1).join(""); process.stdout.write("\b \b"); column = Math.max(0, column - 1); } continue; }
      if (k.kind === "enter") { const t = typed; typed = ""; if (t.trim()) { out("\n"); submit(t); } continue; }
      if (k.kind === "stop") { if (running) stopTurn(); else if (typed) { typed = ""; out("\n"); prompt(); } continue; }
      if (k.kind === "end") { if (running || typed) continue; const now = Date.now(); if (now - endAsked < 2000) finish(0); else { endAsked = now; line(`${DIM}^D again to end this session${OFF}`); prompt(); } }
    }
  });
  process.stdin.on("end", () => finish(0));


  // The handshake, and the session.
  const optionId = (want: "model" | "effort"): string | null => {
    const named = want === "model" ? quirks.modelOption : quirks.effortOption;
    const find = (test: (o: Json) => boolean) => options.find(test)?.id;
    const id = named ? find((o) => o.id === named) : want === "model"
      ? find((o) => o.category === "model") ?? find((o) => o.id === "model")
      : find((o) => o.category === "thought_level") ?? find((o) => typeof o.id === "string" && /effort|thought|reasoning|thinking/i.test(o.id));
    return typeof id === "string" ? id : null;
  };
  const currentOptionValue = (want: "model" | "effort"): string | null => {
    const id = optionId(want);
    const v = id ? options.find((o) => o.id === id)?.currentValue : undefined;
    return typeof v === "string" ? v : null;
  };
  const setOption = async (want: "model" | "effort", value: string): Promise<void> => {
    const id = optionId(want);
    if (id) { const r = await agent.call("session/set_config_option", { sessionId, configId: id, value }); if (Array.isArray(r.configOptions)) options = r.configOptions as Json[]; }
    else if (want === "model" && hasSetModel) await agent.call("session/set_model", { sessionId, modelId: value });
    else throw new Error(want === "model" ? "this agent takes no other model over ACP" : "this agent takes no level over ACP");
    if (want === "model") void tell("PostModelSwitch", { to_model: value });
    else void tell("AcpEffort", { effort: value });
  };

  try {
    const hello = await agent.call("initialize", { protocolVersion: 1, clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false }, clientInfo: { name: "agentswitch", title: "AgentSwitch", version: "1" } });
    const can = (hello.agentCapabilities ?? {}) as Json;
    if (spec.auth) await agent.call("authenticate", { methodId: spec.auth });
    const base = { cwd: process.cwd(), mcpServers: spec.mcp ?? [], ...(spec.sessionExtra ?? {}) };
    let made: Json;
    if (spec.resume) {
      if (can.loadSession !== true) throw new Error("this agent cannot go on with a session over ACP");
      loading = true;
      made = await agent.call("session/load", { sessionId: spec.resume, ...base });
      loading = false;
      sessionId = spec.resume;
    } else {
      made = await agent.call("session/new", base);
      sessionId = String(made.sessionId ?? "");
      if (!sessionId) throw new Error("the agent gave no session");
    }
    if (Array.isArray(made.configOptions)) options = made.configOptions as Json[];
    hasSetModel = !!made.models && typeof made.models === "object";
    await tell("AcpSession", {});
    const modes = (((made.modes ?? {}) as Json).availableModes ?? []) as Json[];
    if (spec.mode && modes.some((m) => m.id === spec.mode) && ((made.modes ?? {}) as Json).currentModeId !== spec.mode) await agent.call("session/set_mode", { sessionId, modeId: spec.mode });
    if (spec.model) await setOption("model", spec.model).catch((e: Error) => line(`${YELLOW}model ${plain(spec.model)}: ${plain(e.message)}${OFF}`));
    if (spec.effort && (!quirks.optionalEffort || (optionId("effort") !== null && currentOptionValue("effort") !== spec.effort))) {
      await setOption("effort", spec.effort).catch((e: Error) => line(`${YELLOW}level ${plain(spec.effort)}: ${plain(e.message)}${OFF}`));
    }
  } catch (e) {
    loading = false;
    const unsupportedCliDir = agent.stderrTail().some((l) => /flags provided but not defined:.*cli_dir_name/i.test(l));
    const unsupportedGrokGuard = agent.stderrTail().some((l) => /unexpected argument ['"]?--(?:plugin-dir|no-leader)/i.test(l));
    const msg = unsupportedCliDir
      ? "当前 agy 版本不支持 --cli_dir_name，无法在 ACP 下保护敏感路径，请升级 agy 或关闭 agy 的 ACP 开关"
      : unsupportedGrokGuard
      ? "当前 grok 版本不支持 ACP 安全参数（--no-leader / --plugin-dir），无法在 ACP 下保护敏感路径，请升级 grok 或关闭 grok 的 ACP 开关"
      : `ACP: ${plain(e instanceof Error ? e.message : e, 600)}`;
    line(`${RED}${msg}${OFF}`);
    // Not signed in: over ACP there is no sign-in screen of the agent's. Said, so the terminal's end is understood.
    if (!unsupportedCliDir && !unsupportedGrokGuard && /authenticat|sign.?in|log.?in|unauthori/i.test(String(e instanceof Error ? e.message : e))) line("这个 agent 还没有登录。ACP 下没有它自己的登录界面：先在「设置 › Profiles」里为这个配置登录（或关掉它的 ACP 开关开一个终端登录），再开会话。");
    await tell("AcpTurnEnd", { error: msg, start: true });
    finish(1);
    return;
  }

  prompt = () => { if (!running && !exiting) out(`${column ? "\n" : ""}${BOLD}›${OFF} `); };

  const turn = async (text: string, handoff?: string): Promise<void> => {
    running = true; prompting = false; stopping = false; activeHandoffId = handoff ?? null; said = ""; thought = ""; tools = 0; section = "";
    if (handoff) {
      // Idempotently confirm handoff start with daemon before invoking session/prompt; require explicit
      // `{ accepted: true, handoff }` echo so a rejected/stale batch never invokes the model (#7078, #7084).
      let accepted = false;
      let daemonRejected = false;
      while (!stopping && !exiting) {
        try {
          const r = await post("/terminals/hook", { event: "AcpTurnStart", payload: { ...(sessionId ? { session_id: sessionId } : {}), prompt: text.slice(0, 4000), handoff } }, TELL_MS);
          if (r.status === 200) {
            const outObj = r.body.output && typeof r.body.output === "object" ? (r.body.output as Json) : null;
            accepted = outObj?.accepted === true && outObj?.handoff === handoff;
            if (!accepted) daemonRejected = true;
            break;
          }
          if (r.status === 403) { daemonRejected = true; break; }
        } catch { /* retry until daemon answers or turn is stopped */ }
        await new Promise<void>((r) => { setTimeout(r, 150).unref?.(); });
      }
      if (!accepted) {
        if (!daemonRejected) {
          // Stopped/cancelled while AcpTurnStart was in-flight or 503: release any unconfirmed staged handoff AND
          // close any already-accepted turn on the daemon so status returns to idle and receipts settle (#7084).
          pendingDropped.add(handoff);
          flushDropped();
          const inputClear = !typed && queue.length === 0 && early.length === 0;
          await tell("AcpTurnEnd", { cancelled: true, handoff, inputClear, text: "" });
        }
        activeHandoffId = null;
        running = false;
        const more = queue.shift();
        if (more !== undefined && !exiting) { line(`${BOLD}›${OFF} ${plain(more.text, 2000)}`); void turn(more.text, more.handoff); } else prompt();
        return;
      }
    } else {
      await tell("AcpTurnStart", { prompt: text.slice(0, 4000) });
    }
    let error: string | null = null, stop = "";
    if (stopping || exiting) {
      stop = "cancelled";
    } else {
      prompting = true;
      try {
        const r = await agent.call("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
        stop = typeof r.stopReason === "string" ? r.stopReason : "";
        if (stop === "refusal") error = "the model refused";
        // (What marks it as an error is the agent's own lead-in, not the error: said without it.)
        else if (stop === "end_turn" && errorText && errorText.test(said)) error = (said.replace(errorText, "").replace(/^[\s:：]+/, "").trim() || said.trim()).slice(0, 2000);
        else if (stop === "end_turn" && quirks.emptyIsError && !said.trim() && !tools) error = "the turn ended without an answer";
      } catch (e) { error = plain(e instanceof Error ? e.message : e, 2000); }
      finally { prompting = false; }
    }
    for (const s of [...asks]) s();
    writing(null);
    if (error && !said.includes(error)) line(`${RED}${plain(error, 600)}${OFF}`);
    else if (stop === "cancelled") line(`${DIM}stopped${OFF}`);
    else if (stop && stop !== "end_turn") line(`${DIM}${plain(stop, 40)}${OFF}`);
    const inputClear = !typed && queue.length === 0 && early.length === 0;
    await tell("AcpTurnEnd", { ...(error ? { error } : {}), ...(stop === "cancelled" ? { cancelled: true } : {}), ...(handoff ? { handoff } : {}), inputClear, text: said.slice(-4000) });
    activeHandoffId = null;
    running = false;
    const more = queue.shift();
    if (more !== undefined && !exiting) { line(`${BOLD}›${OFF} ${plain(more.text, 2000)}`); void turn(more.text, more.handoff); } else prompt();
  };
  submit = (text: string, handoff?: string) => { if (!text.trim() || exiting) return; if (running) queue.push({ text, ...(handoff ? { handoff } : {}) }); else void turn(text, handoff); };
  stopTurn = () => {
    if (!running || stopping) return;
    stopping = true;
    let anyDropped = false;
    for (const q of queue.splice(0)) if (q.handoff) { pendingDropped.add(q.handoff); anyDropped = true; }
    if (anyDropped) flushDropped();
    for (const s of [...asks]) s();
    if (prompting) agent.notify("session/cancel", { sessionId });
  };

  control = async (body: string): Promise<void> => {
    let c: Json;
    try { c = JSON.parse(body) as Json; } catch { return; }
    try {
      if (typeof c.autoRetry === "string") {
        // Only auto-retry when resting with no typed draft and no queued user messages (review #2805); otherwise tell
        // the host it was skipped so normal failure reporting is restored.
        if (!running && !exiting && !typed && queue.length === 0 && early.length === 0 && c.autoRetry.trim()) {
          line(`${BOLD}›${OFF} ${plain(c.autoRetry, 2000)}`);
          void turn(c.autoRetry);
        } else {
          void tell("AcpAutoRetrySkipped", {});
        }
        return;
      }
      // The user's Retry of a failed turn (review #4315): the same look, and the host is told which it was.
      if (typeof c.retry === "string" && typeof c.ask === "string") {
        const why = typed ? "draft" : running || exiting || queue.length || early.length || !c.retry.trim() ? "busy" : null;
        if (!why) { line(`${BOLD}›${OFF} ${plain(c.retry, 2000)}`); void turn(c.retry); }
        void tell("AcpRetry", { ask: c.ask, ok: !why, ...(why ? { why } : {}) });
        return;
      }
      if (typeof c.model === "string") await setOption("model", c.model);
      if (typeof c.effort === "string") {
        if (typeof c.ask === "string") {
          try {
            await setOption("effort", c.effort);
            await tell("AcpEffortResult", { ask: c.ask, ok: true, effort: c.effort });
          } catch (e) {
            await tell("AcpEffortResult", { ask: c.ask, ok: false, error: plain(e instanceof Error ? e.message : e, 200) });
          }
          return;
        }
        await setOption("effort", c.effort);
      }
      // (How it asks is set when the terminal is opened and not here: what can be written into a terminal must not
      // be able to lift it.)
    } catch (e) { line(`${YELLOW}${plain(e instanceof Error ? e.message : e)}${OFF}`); if (!running) prompt(); }
  };
  for (const pending of earlyControls.splice(0)) void control(pending);

  // A room's messages for this session, while it sits in one: each a message to the agent, after the turn at work.
  void (async () => {
    if (!URL_ || !ID || !TOKEN) return;
    const sleep = (ms: number) => new Promise<void>((r) => { setTimeout(r, ms).unref?.(); });
    while (!exiting) {
      try {
        const handoffs = [...(activeHandoffId ? [activeHandoffId] : []), ...queue.flatMap((q) => (q.handoff ? [q.handoff] : []))];
        const res = await post("/terminals/room", { op: "wait", handoffs }, 4 * 60_000);
        if (res.status === 403) return;
        if (res.status !== 200) { await sleep(1000); continue; }
        if (typeof res.body.text === "string" && res.body.text) {
          const handoff = typeof res.body.handoff === "string" && res.body.handoff ? res.body.handoff : undefined;
          if (res.body.poke === true && !exiting && res.body.text.trim() && running && asks.size === 0) {
            if (!stopping) {
              stopping = true;
              if (prompting) agent.notify("session/cancel", { sessionId });
            }
            queue.unshift({ text: res.body.text, ...(handoff ? { handoff } : {}) });
          } else {
            if (!running) line(`${DIM}${plain(res.body.text, 300)}${OFF}`);
            submit(res.body.text, handoff);
          }
        }
        else if (res.body.again !== true) await sleep(2000);
      } catch { await sleep(4000); }
    }
  })();

  const first = early.shift();
  for (const more of early.splice(0)) queue.push({ text: more });
  if (first !== undefined) void turn(first); else prompt();
}

if (process.argv[1] && /acpDriver\.(?:ts|js)$/.test(process.argv[1])) void main();

/** A session's record for the simple view (docs/simple-view-v0.md §2–§4): what the user said, what the agent answered,
 *  and each run of work between two answers as its steps — read from what the agent itself writes as it goes (Claude
 *  Code's session file, Codex's rollout), never from the terminal's screen. Read-only.
 *
 *  An item's id is where its first line begins in the file (the files only grow), so a page ends where the next one
 *  starts and a run of work is found again by its id for its changes. */

import { createHash } from "node:crypto";
import { closeSync, openSync, readFileSync, readSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { agyDbSummary, agyDbSummaryState, agyErrors, agyPrompt, agyReadableTranscript, agyStepIndex, alignAgyLineBefore, pruneAgyLines, scanAgyStepsInRange, type AgyDbSummary } from "./agy.js";
import { isTypedText, obj, str, time, unwrapPastes, type Json } from "./jsonl.js";
import { codexLimits, type UsageLimit } from "./usageLimits.js";
import { errorNote, type SessionMessage } from "./types.js";
import { grokTool } from "../util/grok.js";
import { grokLiveRanges, isGrokOffsetLive, type GrokLivePlan } from "./grok.js";

export type StepKind = "read" | "search" | "list" | "run" | "edit" | "write" | "web" | "agent" | "todo" | "think" | "tool";

export type RecordStep = {
  readonly kind: StepKind;
  /** One line: the file, the command, the query, what a sub-agent was sent to do. */
  readonly text: string;
  /** The tool's own name, for a step that is none of the kinds (`tool`), e.g. `browser · navigate`. */
  readonly tool?: string;
  /** What the agent said the step is for, in its own words (Claude Code's `description` of a command). */
  readonly note?: string;
  /** The end of what a command printed. */
  readonly out?: string;
  readonly failed?: boolean;
  /** Lines an edit added and took away. */
  readonly added?: number;
  readonly removed?: number;
  /** Pictures the step brought back (a picture file read, a screenshot taken): how many, each read by its place. */
  readonly images?: number;
  /** Linked child sub-agent session/agent id when this step spawned a sub-agent (#5887). */
  readonly subagentId?: string;
};

export type RecordItem =
  // `from`: sent by another session, not typed by you (Claude Code's cross-session messages, docs/talk-v0.md §10.5) —
  // the name it gave, or "" when it gave none.
  | { readonly type: "user"; readonly id: string; readonly ts: number; readonly text: string; readonly images?: number; readonly queued?: boolean; readonly clipped?: boolean; readonly from?: string }
  // `thinking`: what the agent thought on the way, where it wrote that down — said like an answer, quieter (a screen
  // that does not know the mark shows it as an answer, which is how the agents' own apps show it).
  // `questions`: what it asks at the end of the message, each with the answers it offers (Codex): to answer is to
  // send one as your reply.
  // `files`: the files the message points at, taken out of its text (Codex's file citations): a screen shows each as a
  // file to open.
  | { readonly type: "answer"; readonly id: string; readonly ts: number; readonly text: string; readonly clipped?: boolean; readonly thinking?: boolean; readonly questions?: readonly RecordQuestion[]; readonly files?: readonly RecordFile[] }
  | { readonly type: "work"; readonly id: string; readonly ts: number; readonly secs: number; readonly steps: readonly RecordStep[] }
  | { readonly type: "note"; readonly id: string; readonly ts: number; readonly text: string };

export type RecordQuestion = { readonly title: string; readonly options: readonly string[] };
/** A file an answer points at: its whole path on the node, and what kind of thing it is in the agent's word
 *  (`workbook`, `document`…) when it says. */
export type RecordFile = { readonly path: string; readonly kind?: string };
export type PlanEntry = { readonly text: string; readonly state: "todo" | "doing" | "done" };
/** `used`: tokens in the context at the last turn; `window`: how many it holds, when the record says. */
export type RecordUsage = { readonly model?: string; readonly used?: number; readonly window?: number; /** How hard it thought at the last turn, in the agent's word. */ readonly effort?: string;
  /** The account's allowances as the record said last (Codex's `rate_limits`, terminals/meter.ts), the shorter first. */ readonly limits?: readonly UsageLimit[] };

export type DiffHunk = { readonly header: string; readonly lines: readonly string[] };
export type FileDiff = { readonly path: string; readonly added: number; readonly removed: number; readonly hunks: readonly DiffHunk[]; readonly clipped?: boolean };

export type SessionRecord = {
  readonly items: readonly RecordItem[];
  /** There is more before `cursor` (`before=<cursor>` gets it). */
  readonly more: boolean;
  readonly cursor: number;
  /** Changes when the record does. */
  readonly rev: string;
  readonly plan: readonly PlanEntry[];
  readonly usage: RecordUsage | null;
  /** The permission mode the record last named, as the agent writes it (`acceptEdits`, `plan`, `on-request`…). */
  readonly mode: string | null;
};

export type RecordHarness = "claude-code" | "codex" | "agy" | "grok";

export const TEXT_CHARS = 20_000;
export const STEP_CHARS = 300;
export const OUTPUT_CHARS = 600;
export const DIFF_LINES = 400;
export const RECORD_LIMIT = 60;
export const MAX_RECORD_LIMIT = 200;
/** How far back one read looks for `limit` items: a session with screenshots in it has lines of hundreds of kilobytes. */
const WINDOWS = [2, 8, 32].map((mb) => mb * 1024 * 1024);

// ---------------------------------------------------------------------------------------------------------------------
// lines, with where each begins
// ---------------------------------------------------------------------------------------------------------------------

type Line = { readonly at: number; readonly value: Json; /** Live-range index when reading around Grok rewind gaps. */ readonly range?: number };

/** The whole lines in `[start, end)`: one cut at the start is dropped, one still being written at the end too. */
function readLines(path: string, start: number, end: number): { lines: Line[]; from: number } {
  const begin = Math.max(0, start - 1);
  const buf = Buffer.alloc(Math.max(0, end - begin));
  const fd = openSync(path, "r");
  let n = 0;
  try { while (n < buf.length) { const got = readSync(fd, buf, n, buf.length - n, begin + n); if (got <= 0) break; n += got; } } finally { closeSync(fd); }
  const data = buf.subarray(0, n);
  let i = 0;
  if (start > 0) {
    // A line begins at `start` only when the byte before it ends one.
    i = data[0] === 10 ? 1 : data.indexOf(10) + 1;
    if (i === 0) return { lines: [], from: end };
  }
  const from = begin + i;
  const lines: Line[] = [];
  while (i < data.length) {
    let stop = data.indexOf(10, i);
    if (stop < 0) stop = data.length;
    if (stop > i) {
      try { const value = JSON.parse(data.toString("utf8", i, stop)) as unknown; lines.push({ at: begin + i, value: obj(value) }); } catch { /* cut, or still being written */ }
    }
    i = stop + 1;
  }
  return { lines, from };
}

// ---------------------------------------------------------------------------------------------------------------------
// building items from what the lines say
// ---------------------------------------------------------------------------------------------------------------------

type Patch = { path: string; added: number; removed: number; hunks: DiffHunk[] };
type Step = { kind: StepKind; text: string; tool?: string; note?: string; out?: string; failed?: boolean; added?: number; removed?: number; patches?: Patch[];
  /** A command and what it printed, whole: for the one step a screen opens (`readStep`), never in the record. */
  cmd?: string; printed?: string;
  images?: number;
  subagentId?: string;
  /** Where the step's pictures are, never in the record: the line its result is on and the result's id (Claude Code
   *  keeps them there), the file it looked at (Codex), the files its media array named (Antigravity), or a Grok
   *  tool-call update stream (`grokAt`, `callId`). */
  shots?: { at: number; id: string } | { file: string } | { files: readonly string[] } | { grokAt: number; callId: string } };
type Built =
  | { type: "user"; at: number; ts: number; text: string; images: number; queued?: boolean; from?: string }
  | { type: "answer"; at: number; ts: number; text: string; thinking?: boolean; questions?: readonly RecordQuestion[]; files?: RecordFile[] }
  | { type: "work"; at: number; ts: number; end: number; steps: Step[] }
  | { type: "note"; at: number; ts: number; text: string };

class Builder {
  readonly items: Built[] = [];
  plan: PlanEntry[] = [];
  usage: RecordUsage | null = null;
  mode: string | null = null;
  private open: Extract<Built, { type: "work" }> | null = null;

  user(at: number, ts: number, text: string, images = 0, queued = false, from?: string): void {
    this.close();
    this.items.push({ type: "user", at, ts, text, images, ...(queued ? { queued } : {}), ...(from !== undefined ? { from } : {}) });
  }

  /** The agent's words. A run of work before them ends when they come. `thinking`: what it thought on the way.
   *  `files`: the files the words point at, taken out of them. */
  answer(at: number, ts: number, text: string, thinking = false, questions: readonly RecordQuestion[] = [], files: readonly RecordFile[] = []): void {
    this.close(ts);
    const last = this.items[this.items.length - 1];
    if (questions.length) { this.items.push({ type: "answer", at, ts, text, questions, ...(files.length ? { files: [...files] } : {}) }); return; }
    // One answer written as several lines in a row (Claude Code writes a line per block) reads as one; a thought and
    // an answer stay two.
    if (last?.type === "answer" && !last.questions && !last.thinking === !thinking && ts - last.ts < 2000 && last.at !== at) {
      last.text = [last.text, text].filter(Boolean).join("\n\n");
      if (files.length) last.files = [...(last.files ?? []), ...files.filter((f) => !last.files?.some((had) => had.path === f.path))];
      return;
    }
    this.items.push({ type: "answer", at, ts, text, ...(thinking ? { thinking } : {}), ...(files.length ? { files: [...files] } : {}) });
  }

  note(at: number, ts: number, text: string): void {
    this.close();
    this.items.push({ type: "note", at, ts, text });
  }

  step(at: number, ts: number, step: Step, end = ts): Step {
    if (!this.open) { this.open = { type: "work", at, ts, end, steps: [] }; this.items.push(this.open); }
    this.open.steps.push(step);
    this.touch(end);
    return step;
  }

  /** Something of the open run happened at `ts` (a tool's result came back). */
  touch(ts: number): void {
    if (this.open && ts > this.open.end) this.open.end = ts;
  }

  close(end?: number): void {
    if (this.open && end !== undefined) this.touch(end);
    this.open = null;
  }
}

const clip = (text: string, limit: number): string => (text.length > limit ? `${text.slice(0, limit - 1)}…` : text);
const firstLine = (text: string, limit = STEP_CHARS): string => clip(text.trim().split("\n")[0]?.trim() ?? "", limit);
/** A command on one line: its lines joined, clipped. */
const commandLine = (text: string): string => clip(text.trim().replace(/\s*\n\s*/g, " ⏎ "), STEP_CHARS);
/** The end of what a command printed: the last lines, at most `OUTPUT_CHARS`. */
function tail(text: string): string {
  const t = text.replace(/\s+$/, "");
  if (t.length <= OUTPUT_CHARS) return t;
  const cut = t.slice(t.length - OUTPUT_CHARS);
  const nl = cut.indexOf("\n");
  return `…${nl >= 0 && nl < OUTPUT_CHARS / 2 ? cut.slice(nl) : cut}`;
}

/** A path as the screens write it: under the session's folder, relative to it; under the home folder, `~/…`. */
export function shortPath(path: string, cwd: string, home = homedir()): string {
  if (!path) return "";
  const base = cwd.replace(/\/+$/, "");
  if (base && path.startsWith(`${base}/`)) return path.slice(base.length + 1);
  if (home && path.startsWith(`${home}/`)) return `~/${path.slice(home.length + 1)}`;
  return path;
}

const whole = (prefix: string, text: string): string[] => (text ? text.replace(/\n$/, "").split("\n").map((l) => prefix + l) : []);

/** A file's change as a patch: its hunks, and how many lines went in and out. */
function patchOf(path: string, hunks: DiffHunk[]): Patch {
  let added = 0, removed = 0;
  for (const h of hunks) for (const l of h.lines) { if (l.startsWith("+")) added += 1; else if (l.startsWith("-")) removed += 1; }
  return { path, added, removed, hunks };
}

/** A unified diff's hunks (`@@ … @@` and the lines under each); the file headers are left out. */
export function unifiedHunks(diff: string): DiffHunk[] {
  const hunks: { header: string; lines: string[] }[] = [];
  for (const l of diff.replace(/\n$/, "").split("\n")) {
    if (l.startsWith("@@")) hunks.push({ header: l, lines: [] });
    else if (l.startsWith("--- ") || l.startsWith("+++ ") || l.startsWith("diff ") || l.startsWith("index ")) continue;
    else if (hunks.length) hunks[hunks.length - 1]!.lines.push(l);
    else if (/^[+\- ]/.test(l)) hunks.push({ header: "", lines: [l] });
  }
  return hunks;
}

// ---------------------------------------------------------------------------------------------------------------------
// Claude Code
// ---------------------------------------------------------------------------------------------------------------------

function parts(line: Json): Json[] {
  const c = obj(line.message).content;
  return Array.isArray(c) ? c.map(obj) : typeof c === "string" ? [{ type: "text", text: c }] : [];
}

/** `mcp__browser__browser_navigate` → `browser · navigate`: the server, and the tool without the server's name again. */
function mcpName(name: string): string {
  const [, server = "", ...rest] = name.split("__");
  const tool = rest.join("__").replace(new RegExp(`^${server.replace(/[^A-Za-z0-9]/g, ".")}_`), "");
  return `${server} · ${tool.replace(/_/g, " ")}`;
}

function inputLine(input: Json): string {
  for (const key of ["command", "file_path", "path", "pattern", "url", "query", "description", "title", "prompt", "skill", "name"]) {
    if (str(input[key])) return firstLine(str(input[key]));
  }
  const first = Object.values(input).find((v) => typeof v === "string" && v);
  return typeof first === "string" ? firstLine(first) : "";
}

function todoState(status: string): PlanEntry["state"] {
  return status === "completed" ? "done" : status === "in_progress" ? "doing" : "todo";
}

function claudeStep(name: string, input: Json, cwd: string): Step {
  const file = shortPath(str(input.file_path) || str(input.path) || str(input.notebook_path), cwd);
  switch (name) {
    case "Read": return { kind: "read", text: file };
    case "Grep": return { kind: "search", text: clip(str(input.pattern), STEP_CHARS) };
    case "Glob": return { kind: "search", text: clip(str(input.pattern), STEP_CHARS) };
    case "LS": return { kind: "list", text: file };
    case "Bash": return { kind: "run", text: commandLine(str(input.command)), cmd: str(input.command), ...(firstLine(str(input.description)) ? { note: firstLine(str(input.description)) } : {}) };
    case "Edit": case "MultiEdit": case "NotebookEdit": return { kind: "edit", text: file };
    case "Write": return { kind: "write", text: file };
    case "WebFetch": return { kind: "web", text: clip(str(input.url), STEP_CHARS) };
    case "WebSearch": return { kind: "web", text: clip(str(input.query), STEP_CHARS) };
    case "Agent": case "Task": return { kind: "agent", text: firstLine(str(input.description) || str(input.prompt)) };
    case "TodoWrite": {
      const todos = Array.isArray(input.todos) ? input.todos.map(obj) : [];
      const doing = todos.find((t) => t.status === "in_progress");
      return { kind: "todo", text: firstLine(str(doing?.activeForm) || str(doing?.content) || `${todos.filter((t) => t.status === "completed").length}/${todos.length}`) };
    }
    default: return { kind: "tool", tool: name.startsWith("mcp__") ? mcpName(name) : name, text: inputLine(input) };
  }
}

/** What a tool's result adds to its step: a command's output, an edit's patch, a failure. */
function claudeResult(step: Step, part: Json, result: unknown, cwd: string): void {
  const r = obj(result);
  const said = Array.isArray(part.content) ? part.content.map((p) => str(obj(p).text)).join("\n") : str(part.content);
  if (step.kind === "agent") {
    const aid = str(r.agentId) || str(r.agent_id) || /\bagentId:\s*([A-Za-z0-9_-]{6,80})\b/.exec(said)?.[1] || "";
    if (aid) step.subagentId = aid;
  }
  if (part.is_error === true) { step.failed = true; step.out = tail(typeof result === "string" ? result : said); return; }
  if (step.kind === "agent") return;
  if (step.kind === "run") {
    const out = [str(r.stdout), str(r.stderr)].filter((s) => s.trim()).join("\n");
    if (out.trim()) { step.out = tail(out); step.printed = out; }
    if (r.interrupted === true) step.failed = true;
    return;
  }
  if (step.kind !== "edit" && step.kind !== "write") return;
  const path = shortPath(str(r.filePath) || str(r.file_path), cwd) || step.text;
  const patch = Array.isArray(r.structuredPatch) ? r.structuredPatch.map(obj) : [];
  let hunks: DiffHunk[] = patch.map((h) => ({
    header: `@@ -${Number(h.oldStart) || 0},${Number(h.oldLines) || 0} +${Number(h.newStart) || 0},${Number(h.newLines) || 0} @@`,
    lines: Array.isArray(h.lines) ? h.lines.filter((l): l is string => typeof l === "string") : [],
  }));
  // A new file has no patch: all of it went in.
  if (!hunks.length && typeof r.content === "string" && (r.type === "create" || !r.originalFile)) hunks = [{ header: "", lines: whole("+", r.content) }];
  if (!hunks.length) return;
  const p = patchOf(path, hunks);
  step.patches = [p]; step.added = p.added; step.removed = p.removed;
}

/** A number of tokens as the screens write it: `899k`, `1.2M`. */
function tokens(n: number): string {
  if (n >= 1_000_000) return `${(n / 1_000_000).toFixed(1).replace(/\.0$/, "")}M`;
  return `${Math.max(1, Math.round(n / 1000))}k`;
}

/** The ways Claude Code heads another session's message, and how it ends one with what it tells the model about it
 *  (2.1.294: the head on a line of its own, the body, then one of its notes). */
const PEER_HEAD = /^(?:Another Claude session sent a message(?: while you were working)?|A peer session sent a message while you were working):[ \t]*\n?/;
const PEER_NOTE = /\n+[ \t]*(?:This came from another Claude session|That "other Claude session" is an agent|This is from another Claude session|IMPORTANT: This is NOT from your user)[\s\S]*$/;
const PEER_ENVELOPE = /^<cross-session-message\b([^>]*)>\n([\s\S]*)\n<\/cross-session-message>$/;

/** Another session's message as it was sent: who it said it was ("" for none) and its body, without Claude Code's head
 *  and note around it. Its envelope's name and body where Claude Code read them (`origin.name`, `origin.body`), else
 *  from the text. Null for none. */
export function peerMessage(origin: Json, said: string): { from: string; text: string } | null {
  let text = unwrapPastes(said).replace(/\r\n/g, "\n").trim().replace(PEER_HEAD, "").replace(PEER_NOTE, "").trim();
  let from = str(origin.name);
  const envelope = PEER_ENVELOPE.exec(text);
  if (envelope) {
    text = envelope[2]!.trim();
    from ||= /\bfrom-name="([^"]*)"/.exec(envelope[1]!)?.[1] ?? "";
  }
  if (typeof origin.body === "string" && origin.body.trim()) text = origin.body.trim();
  return text ? { from, text } : null;
}

function claudeBuild(lines: readonly Line[], includeSidechain = false): Builder {
  const b = new Builder();
  const waiting = new Map<string, Step>();
  let queue: { at: number; ts: number; text: string }[] = [];
  for (const { at, value: line } of lines) {
    if (str(line.permissionMode)) b.mode = str(line.permissionMode);
    if (line.isSidechain && !includeSidechain) continue;
    const ts = time(line.timestamp);
    const cwd = str(line.cwd);
    if (line.type === "queue-operation") {
      const text = unwrapPastes(str(line.content));
      if (line.operation === "enqueue") { if (isTypedText(text)) queue.push({ at, ts, text }); }
      else if (line.operation === "dequeue") queue.shift();
      else if (line.operation === "remove") { const i = queue.findIndex((q) => q.text === text); queue.splice(i < 0 ? 0 : i, 1); }
      continue;
    }
    if (line.type === "system") {
      if (line.subtype === "compact_boundary") {
        // How much it held before and holds now, where the file says (Claude Code 2.1.292: `compactMetadata`); the
        // context is as full as the latter until its next answer says otherwise.
        const meta = obj(line.compactMetadata);
        const pre = Number(meta.preTokens) || 0, post = Number(meta.postTokens) || 0;
        b.note(at, ts, pre > 0 && post > 0 ? `Compacted · ${tokens(pre)} → ${tokens(post)}` : "Compacted");
        if (post > 0 && b.usage) b.usage = { ...b.usage, used: post };
      }
      continue;
    }
    // A message typed while it worked and taken in mid-turn is written as an attachment, not as a user line.
    if (line.type === "attachment") {
      const a = obj(line.attachment);
      if (a.type !== "queued_command" || a.commandMode !== "prompt") continue;
      const ps = Array.isArray(a.prompt) ? a.prompt.map(obj) : [{ type: "text", text: str(a.prompt) }];
      const said = ps.map((p) => (p.type === "text" ? str(p.text) : "")).join("\n");
      const peer = obj(a.origin).kind === "peer" ? peerMessage(obj(a.origin), said) : null;
      if (peer) { b.user(at, ts, peer.text, 0, false, peer.from); continue; }
      if (obj(a.origin).kind !== "human") continue;
      const text = unwrapPastes(said).trim();
      const images = ps.filter((p) => p.type === "image").length;
      if (isTypedText(text) || images) b.user(at, ts, text, images);
      continue;
    }
    if (line.type === "user") {
      const ps = parts(line);
      for (const part of ps) {
        if (part.type !== "tool_result") continue;
        const step = waiting.get(str(part.tool_use_id));
        if (step) {
          claudeResult(step, part, line.toolUseResult, cwd);
          const shots = Array.isArray(part.content) ? part.content.filter((p) => obj(p).type === "image").length : 0;
          if (shots) { step.images = shots; step.shots = { at, id: str(part.tool_use_id) }; }
          waiting.delete(str(part.tool_use_id));
        }
        b.touch(ts);
      }
      // Another session's message: written as the harness's own (`isMeta`), with where it came from.
      const peer = line.isMeta && obj(line.origin).kind === "peer" ? peerMessage(obj(line.origin), ps.map((p) => (p.type === "text" ? str(p.text) : "")).join("\n")) : null;
      if (peer) { b.user(at, ts, peer.text, 0, false, peer.from); continue; }
      if (line.isMeta || line.isCompactSummary || line.isVisibleInTranscriptOnly) continue;
      const text = unwrapPastes(ps.map((p) => (p.type === "text" ? str(p.text) : "")).join("\n")).trim();
      if (text.startsWith("[Request interrupted")) { b.note(at, ts, "Interrupted"); continue; }
      const images = ps.filter((p) => p.type === "image").length;
      if (isTypedText(text) || (images && !text)) b.user(at, ts, text, images);
      continue;
    }
    if (line.type !== "assistant") continue;
    // A turn that ended on an API error (a 400, a rate limit, a refused key): Claude Code writes what went wrong as an
    // answer of its own (`isApiErrorMessage`, `API Error: 400 …`, Claude Code 2.1.332). It is no answer of the
    // model's: a note, as Codex's (codexError).
    if (line.isApiErrorMessage === true) {
      const said = parts(line).map((p) => (p.type === "text" ? str(p.text) : "")).join("\n").trim().replace(/^API Error:\s*/i, "");
      b.note(at, ts, `Error: ${firstLine(said, ERROR_CHARS) || "这一轮出错结束"}`);
      continue;
    }
    const message = obj(line.message);
    const usage = obj(message.usage);
    const model = str(message.model);
    if (model && !model.startsWith("<")) {
      const used = (Number(usage.input_tokens) || 0) + (Number(usage.cache_read_input_tokens) || 0) + (Number(usage.cache_creation_input_tokens) || 0);
      const effort = str(line.effort) || b.usage?.effort;
      b.usage = { model, ...(used > 0 ? { used } : b.usage?.used ? { used: b.usage.used } : {}), ...(effort ? { effort } : {}) };
    }
    for (const part of parts(line)) {
      if (part.type === "text" && str(part.text).trim()) b.answer(at, ts, str(part.text).trim());
      // Thinking it wrote down (most of it is kept sealed: only what has words): said on the way, as its own app does.
      else if (part.type === "thinking" && str(part.thinking).trim()) b.answer(at, ts, str(part.thinking).trim(), true);
      else if (part.type === "tool_use") {
        const input = obj(part.input);
        const step = b.step(at, ts, claudeStep(str(part.name), input, cwd));
        if (str(part.id)) waiting.set(str(part.id), step);
        if (part.name === "TodoWrite" && Array.isArray(input.todos)) {
          b.plan = input.todos.map(obj).map((t) => ({ text: firstLine(str(t.content)), state: todoState(str(t.status)) })).filter((t) => t.text);
        }
      }
    }
  }
  // Typed while it worked and not read yet.
  for (const q of queue) b.user(q.at, q.ts, q.text, 0, true);
  return b;
}

// ---------------------------------------------------------------------------------------------------------------------
// Codex
// ---------------------------------------------------------------------------------------------------------------------

/** Codex desktop puts the files the user attached ahead of the request: the request is what the user typed. An
 *  answer to one of its questions (below) travels in an envelope of Codex's own; what you answered is what is shown. */
function codexTyped(text: string): string | null {
  const marker = /^##\s*My request[^:\n]*:\s*$/im.exec(text);
  const typed = marker ? text.slice(marker.index + marker[0].length).trim() : text.trim();
  const answered = codexAnswers(typed);
  if (answered !== null) return answered;
  return isTypedText(typed) && !typed.startsWith("# Files mentioned") ? typed : null;
}

/** `<send_user_message_question_reply>{"questionItemId":…,"question":…,"answer":…}</send_user_message_question_reply>`
 *  (one object or a list; Codex 0.162, its TUI's `async_question_reply.rs`): the answers, a line each; null for
 *  anything else. */
function codexAnswers(text: string): string | null {
  const m = /^<send_user_message_question_reply>([\s\S]*)<\/send_user_message_question_reply>$/.exec(text.trim());
  if (!m) return null;
  try {
    const parsed: unknown = JSON.parse(m[1]!);
    const answers = (Array.isArray(parsed) ? parsed : [parsed]).map((r) => str(obj(r).answer).trim()).filter(Boolean);
    return answers.length ? answers.join("\n") : null;
  } catch { return null; }
}

/** What Codex asks at the end of a message and the answers it offers (`questions`, each a title and options; Codex
 *  0.162). It does not wait for one: its own screen shows them for half a minute, or until the turn ends, and goes on
 *  (2026-10-08, user: codex里的对话回复也不太管用，直接跳过去了). In the record they stay with the message, for a screen
 *  to offer as answers: taking one sends it as your reply. */
function codexQuestions(questions: unknown): RecordQuestion[] {
  if (!Array.isArray(questions)) return [];
  return questions.map(obj).map((q) => ({
    title: str(q.title).trim().slice(0, 600),
    options: (Array.isArray(q.options) ? q.options : []).filter((o): o is string => typeof o === "string" && !!o.trim()).slice(0, 12).map((o) => o.trim().replace(/\s+/g, " ").slice(0, 400)),
  })).filter((q) => q.title || q.options.length).slice(0, 6);
}

/** Codex's file citations, taken out of a message's text (Codex 0.163: a message that made a file writes
 *  `:codex-file-citation{path="/…/x.xlsx" purpose="output" artifact_kind="workbook"}` into its text — a Markdown
 *  directive its own app draws as a file card, which a screen that does not know it shows as is; 2026-11-08, the user's
 *  picture of one on the phone). Each is a file of the answer, by its path (the same path once), with the kind it names;
 *  what is left of the text loses the blank lines they stood on. */
const CITATION = /:codex-file-citation\{([^}]*)\}/g;
export function codexCitations(text: string): { text: string; files: RecordFile[] } {
  const files: RecordFile[] = [];
  const stripped = text.replace(CITATION, (_whole, attrs: string) => {
    const read = (name: string): string => { const m = new RegExp(`(?:^|\\s)${name}="([^"]*)"`).exec(attrs); return m?.[1]?.trim() ?? ""; };
    const path = read("path");
    if (path.startsWith("/") && !files.some((f) => f.path === path)) { const kind = read("artifact_kind"); files.push({ path, ...(kind ? { kind } : {}) }); }
    return "";
  });
  if (!files.length && stripped === text) return { text, files };
  return { text: stripped.split("\n").map((l) => l.trimEnd()).join("\n").replace(/\n{3,}/g, "\n\n").trim(), files };
}

/** One file of a Codex change: added whole, deleted whole, or a unified diff. */
function codexPatch(path: string, change: Json, cwd: string): Patch {
  const kind = str(change.type);
  const hunks = kind === "add" ? [{ header: "", lines: whole("+", str(change.content)) }]
    : kind === "delete" ? [{ header: "", lines: whole("-", str(change.content)) }]
    : unifiedHunks(str(change.unified_diff));
  return patchOf(shortPath(path, cwd), hunks);
}

function codexItem(b: Builder, at: number, ts: number, payload: Json, cwd: string): void {
  const item = obj(payload.item);
  const began = Number(payload.started_at_ms) || ts;
  const ended = Number(payload.completed_at_ms) || ts;
  const texts = (v: unknown): string => (Array.isArray(v) ? v.map((p) => (typeof p === "string" ? p : str(obj(p).text))).join("\n").trim() : str(v).trim());
  switch (item.type) {
    case "UserMessage": {
      const content = Array.isArray(item.content) ? item.content.map(obj) : [];
      const typed = codexTyped(texts(content));
      const images = content.filter((p) => /image/i.test(str(p.type))).length;
      if (typed !== null || images) b.user(at, ended, typed ?? "", images);
      return;
    }
    case "AgentMessage": {
      const { text, files } = codexCitations(texts(item.content));
      const questions = codexQuestions(item.questions);
      // A question the message does not already say is written out with it.
      const said = [text, ...questions.map((q) => q.title).filter((title) => title && !text.includes(title))].filter(Boolean).join("\n\n");
      if (said || questions.length || files.length) b.answer(at, ended, said, false, questions, files);
      return;
    }
    case "Reasoning": { const text = texts(item.summary_text); if (text) b.answer(at, ended, text, true); return; }
    case "CommandExecution": {
      const parsed = Array.isArray(item.parsed_cmd) ? item.parsed_cmd.map(obj) : [];
      const failed = (typeof item.exit_code === "number" && item.exit_code !== 0) || item.status === "failed";
      const kinds: Record<string, StepKind> = { read: "read", list_files: "list", listFiles: "list", search: "search" };
      // Codex names what a command is for when it only looks (reads, lists, searches): the screens say that.
      if (parsed.length && parsed.every((p) => kinds[str(p.type)]) && !failed) {
        for (const p of parsed) {
          const kind = kinds[str(p.type)]!;
          const text = kind === "search" ? [str(p.query), shortPath(str(p.path), cwd)].filter(Boolean).join(" · ") : shortPath(str(p.path), cwd) || str(p.name);
          b.step(at, began, { kind, text: clip(text || str(p.cmd), STEP_CHARS) }, ended);
        }
        return;
      }
      const command = Array.isArray(item.command) ? str(item.command[item.command.length - 1]) : str(item.command);
      const out = str(item.aggregated_output) || [str(item.stdout), str(item.stderr)].filter(Boolean).join("\n");
      const shown = str(parsed[0]?.cmd) && parsed.length === 1 ? str(parsed[0]?.cmd) : command;
      b.step(at, began, { kind: "run", text: commandLine(shown), cmd: shown, ...(out.trim() ? { out: tail(out), printed: out } : {}), ...(failed ? { failed } : {}) }, ended);
      return;
    }
    case "FileChange": {
      for (const [path, v] of Object.entries(obj(item.changes))) {
        const change = obj(v);
        const p = codexPatch(path, change, cwd);
        b.step(at, began, { kind: change.type === "add" ? "write" : "edit", text: p.path, added: p.added, removed: p.removed, patches: [p], ...(item.status === "failed" ? { failed: true } : {}) }, ended);
      }
      return;
    }
    case "McpToolCall": {
      b.step(at, began, { kind: "tool", tool: `${str(item.server)} · ${str(item.tool).replace(/_/g, " ")}`, text: inputLine(obj(item.arguments)), ...(item.status === "failed" ? { failed: true } : {}) }, ended);
      return;
    }
    case "Extension": {
      const kind = str(item.kind);
      if (kind === "web.search") b.step(at, began, { kind: "web", text: clip(str(item.query) || str(obj(item.action).url), STEP_CHARS) }, ended);
      else if (kind !== "clock.sleep") b.step(at, began, { kind: "tool", tool: kind, text: firstLine(str(item.revisedPrompt) || str(item.query)) }, ended);
      return;
    }
    case "SubAgentActivity": if (item.kind === "started") {
      const subId = str(item.thread_id) || str(item.agent_thread_id) || str(item.session_id);
      b.step(at, began, { kind: "agent", text: firstLine(str(item.agent_path).split("/").pop() ?? ""), ...(subId ? { subagentId: subId } : {}) }, ended);
    } return;
    case "ImageView": {
      const file = str(item.path);
      const shown = file.startsWith("/") && IMAGE_TYPES[file.split(".").pop()?.toLowerCase() ?? ""];
      b.step(at, began, { kind: "read", text: shortPath(file, cwd), ...(shown ? { images: 1, shots: { file } } : {}) }, ended);
      return;
    }
    case "ContextCompaction": b.note(at, ended, "Compacted"); return;
    default: return;
  }
}

/** A Codex turn's error as a line of the record: `Error: <what the API said>`. Codex keeps the API's answer whole as
 *  the message (`{"error": {"message": …}}`); the message inside is what is shown, else its first line. */
export function codexError(error: unknown): string {
  const said = str(obj(error).message).trim() || (typeof error === "string" ? error.trim() : "");
  let text = said;
  try { text = str(obj(obj(JSON.parse(said)).error).message).trim() || said; } catch { /* not JSON: as it is */ }
  return `Error: ${firstLine(text, ERROR_CHARS) || "这一轮出错结束"}`;
}
const ERROR_CHARS = 300;

function codexBuild(lines: readonly Line[], cwd: string): Builder {
  const b = new Builder();
  let folder = cwd;
  for (const { at, value: line } of lines) {
    const ts = time(line.timestamp);
    const payload = obj(line.payload);
    if (line.type === "session_meta" && str(payload.cwd)) folder = str(payload.cwd);
    if (line.type === "turn_context") {
      if (str(payload.cwd)) folder = str(payload.cwd);
      if (str(payload.model)) b.usage = { ...(b.usage ?? {}), model: str(payload.model) };
      if (str(payload.effort)) b.usage = { ...(b.usage ?? {}), effort: str(payload.effort) };
      if (str(payload.approval_policy)) b.mode = str(payload.approval_policy);
      continue;
    }
    if (line.type === "response_item" && payload.type === "function_call" && payload.name === "update_plan") {
      try {
        const plan = obj(JSON.parse(str(payload.arguments))).plan;
        if (Array.isArray(plan)) b.plan = plan.map(obj).map((p) => ({ text: firstLine(str(p.step)), state: todoState(str(p.status)) })).filter((p) => p.text);
      } catch { /* not a plan */ }
      continue;
    }
    if (line.type !== "event_msg") continue;
    if (payload.type === "item_completed") codexItem(b, at, ts, payload, folder);
    else if (payload.type === "turn_aborted") b.note(at, ts, "Interrupted");
    // A turn that ended on an error (an API's 400, say) says so only here: no answer, no item (Codex 0.171).
    else if (payload.type === "task_complete" && payload.error) b.note(at, ts, codexError(payload.error));
    else if (payload.type === "token_count") {
      const info = obj(payload.info);
      const used = Number(obj(info.last_token_usage).total_tokens) || 0;
      const window = Number(info.model_context_window) || 0;
      if (used || window) b.usage = { ...(b.usage ?? {}), ...(used ? { used } : {}), ...(window ? { window } : {}) };
      const limits = codexLimits(payload.rate_limits);
      if (limits.length) b.usage = { ...(b.usage ?? {}), limits };
    }
  }
  return b;
}

/** Whether a rollout's lines carry the thread's items (`item_completed`): older ones have only the model's raw turns. */
const hasItems = (lines: readonly Line[]): boolean => lines.some((l) => l.value.type === "event_msg" && obj(l.value.payload).type === "item_completed");

// ---------------------------------------------------------------------------------------------------------------------
// the record
// ---------------------------------------------------------------------------------------------------------------------

function ids(items: readonly Built[]): string[] {
  const seen = new Map<number, number>();
  return items.map((it) => {
    const n = seen.get(it.at) ?? 0;
    seen.set(it.at, n + 1);
    return n ? `${it.at}.${n}` : String(it.at);
  });
}

function shown(it: Built, id: string): RecordItem {
  const long = (text: string) => (text.length > TEXT_CHARS ? { text: text.slice(0, TEXT_CHARS), clipped: true as const } : { text });
  switch (it.type) {
    case "user": return { type: "user", id, ts: it.ts, ...long(it.text), ...(it.images ? { images: it.images } : {}), ...(it.queued ? { queued: true } : {}), ...(it.from !== undefined ? { from: it.from } : {}) };
    case "answer": return { type: "answer", id, ts: it.ts, ...long(it.text), ...(it.thinking ? { thinking: true } : {}), ...(it.questions?.length ? { questions: it.questions } : {}), ...(it.files?.length ? { files: it.files } : {}) };
    case "note": return { type: "note", id, ts: it.ts, text: it.text };
    case "work": return {
      type: "work", id, ts: it.ts, secs: Math.max(0, Math.round((it.end - it.ts) / 1000)),
      steps: it.steps.map(({ patches: _patches, cmd: _cmd, printed: _printed, shots: _shots, ...step }) => step),
    };
  }
}

function fileRevWithStamp(path: string): { rev: string; size: number; stamp: string } {
  const st = statSync(path);
  return {
    rev: `${st.size.toString(36)}-${Math.round(st.mtimeMs).toString(36)}`,
    size: st.size,
    stamp: `${st.ino}:${st.size}:${st.mtimeMs}:${st.ctimeMs}`,
  };
}

export function fileRev(path: string): { rev: string; size: number } {
  const { rev, size } = fileRevWithStamp(path);
  return { rev, size };
}

function agyDbRevPart(db: AgyDbSummary): string {
  const base = `${db.stepCount.toString(36)}.${db.maxStepIdx < 0 ? "e" : db.maxStepIdx.toString(36)}`;
  if (db.errorCount <= 0) return base;
  const err = `${db.errorCount.toString(36)}_${db.lastErrorIdx.toString(36)}${db.errorDigest ? `_${db.errorDigest}` : ""}`;
  return `${base}.x${err}`;
}

/** Revision token for a session record file, incorporating `conversations/<id>.db` step bounds for `agy` and
 *  sibling `summary.json` metadata for `grok` so sidecar mutations trigger record SSE & ETag updates. */
export function recordRev(harness: string, path: string): { rev: string; size: number } {
  const effective = harness === "agy" ? agyReadableTranscript(path) : path;
  const { rev, size } = fileRevWithStamp(effective);
  if (harness === "agy") {
    const db = agyDbSummary(effective);
    return { rev: db ? `${rev}-${agyDbRevPart(db)}` : rev, size };
  }
  if (harness === "grok") {
    const sum = grokSummaryRevPart(effective);
    return { rev: sum ? `${rev}-g${sum}` : rev, size };
  }
  return { rev, size };
}

function grokSummaryStamp(path: string): { readonly stamp: string; readonly revPart: string } {
  const sumPath = join(dirname(path), "summary.json");
  try {
    const st = statSync(sumPath, { bigint: true });
    const stamp = `${st.ino}:${st.size}:${st.mtimeNs}:${st.ctimeNs}`;
    return {
      stamp,
      revPart: createHash("sha256").update(stamp).digest("hex").slice(0, 12),
    };
  } catch {
    return { stamp: "", revPart: "" };
  }
}

function grokSummaryRevPart(path: string): string {
  return grokSummaryStamp(path).revPart;
}

function agyArgText(value: unknown): string {
  if (typeof value !== "string") return value === undefined || value === null ? "" : JSON.stringify(value);
  try { const v: unknown = JSON.parse(value); return typeof v === "string" ? v : value; } catch { return value; }
}

const AGY_PATH_KEYS = ["Path", "AbsolutePath", "TargetFile", "DirectoryPath", "SearchPath"];
const AGY_SUMMARY_KEYS = ["CommandLine", "AbsolutePath", "TargetFile", "Path", "DirectoryPath", "SearchPath", "Query", "Pattern", "Url", "toolSummary"];

function agyStepOf(name: string, args: Json, cwd: string): Step {
  const kind = coarseKind(name);
  const pick = (keys: readonly string[]) => { for (const k of keys) { const v = agyArgText(args[k]).trim(); if (v) return v; } return ""; };
  const note = agyArgText(args.toolSummary).trim();
  if (kind === "run") {
    const cmd = agyArgText(args.CommandLine).trim() || agyArgText(args.command).trim();
    return { kind: "run", text: commandLine(cmd || note || name), ...(cmd ? { cmd } : {}), ...(note ? { note: firstLine(note) } : {}) };
  }
  if (kind === "read" || kind === "edit" || kind === "write" || kind === "list") {
    const file = pick(AGY_PATH_KEYS);
    return { kind, text: clip(file ? shortPath(file, cwd) : (note || name), STEP_CHARS) };
  }
  if (kind === "search") {
    const query = agyArgText(args.Query).trim() || agyArgText(args.Pattern).trim();
    const where = pick(AGY_PATH_KEYS);
    const text = [query, where ? shortPath(where, cwd) : ""].filter(Boolean).join(" · ");
    return { kind: "search", text: clip(text || note || name, STEP_CHARS) };
  }
  if (kind === "web") {
    const text = agyArgText(args.Url).trim() || agyArgText(args.Query).trim() || agyArgText(args.query).trim() || note;
    return { kind: "web", text: clip(text || name, STEP_CHARS) };
  }
  if (kind === "agent") {
    const role = agyArgText(args.Role).trim(), prompt = agyArgText(args.Prompt).trim();
    return { kind: "agent", text: clip([role, firstLine(prompt)].filter(Boolean).join(" · ") || note || name, STEP_CHARS) };
  }
  const summary = pick(AGY_SUMMARY_KEYS) || Object.entries(args).filter(([k]) => k !== "toolSummary").map(([k, v]) => `${k}: ${agyArgText(v)}`).join(", ");
  return { kind, text: firstLine(summary || name), ...(kind === "tool" ? { tool: name } : {}) };
}

const AGY_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function agyMinStepInRange(path: string, start: number, end: number): number {
  return scanAgyStepsInRange(path, start, end, Infinity).minStep;
}

function agyBuild(lines: readonly Line[], cwd: string, path?: string, atTail = true, ceiling = Infinity): Builder {
  const b = new Builder();
  let pending: Step[] = [];
  const stepAts: { stepIndex: number; at: number }[] = [];
  const errorSteps = new Set<number>();
  for (const { at, value: line } of lines) {
    const ts = time(line.created_at);
    const stepIndex = agyStepIndex(line);
    if (stepIndex !== null) stepAts.push({ stepIndex, at });
    const type = str(line.type);
    if (type === "USER_INPUT") {
      pending = [];
      const text = agyPrompt(str(line.content));
      if (text) b.user(at, ts, text);
      continue;
    }
    if (type === "PLANNER_RESPONSE") {
      pending = [];
      const model = str(line.model).trim();
      const used = (Number(line.input_tokens) || 0) + (Number(line.cache_read_tokens) || 0);
      if (model || used) b.usage = { ...(b.usage ?? {}), ...(model ? { model } : {}), ...(used ? { used } : {}) };
      const thought = str(line.thinking).trim();
      if (thought) b.answer(at, ts, thought, true);
      const reply = str(line.content).trim();
      if (reply) b.answer(at, ts, reply);
      const calls = Array.isArray(line.tool_calls) ? line.tool_calls.map(obj) : [];
      for (const c of calls) {
        const name = str(c.name);
        if (!name) continue;
        pending.push(b.step(at, ts, agyStepOf(name, obj(c.args), cwd)));
      }
      if (line.status === "ERROR" && str(line.error).trim()) {
        if (stepIndex !== null) errorSteps.add(stepIndex);
        b.note(at, ts, errorNote(str(line.error).trim()));
      }
      continue;
    }
    if (type === "GENERIC" && str(line.source) !== "SYSTEM") {
      const step = pending.shift();
      if (!step) continue;
      const out = str(line.content);
      const err = str(line.error).trim();
      const failed = line.status === "ERROR" || !!err || (typeof line.exit_code === "number" && line.exit_code !== 0);
      if (failed) step.failed = true;
      const body = err ? (out.trim() ? `${err}\n${out}` : err) : out;
      if (step.kind === "agent" && !step.subagentId) {
        const m = /"conversationId"\s*:\s*"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})"/i.exec(out);
        if (m) step.subagentId = m[1]!;
      }
      if (body.trim() && (step.kind === "run" || failed)) {
        step.out = tail(body);
        step.printed = body;
      }
      const media = Array.isArray(line.media) ? line.media.map(obj) : [];
      const files: string[] = [];
      for (const m of media) {
        const uri = str(m.uri);
        if (!uri) continue;
        let file = uri;
        if (uri.startsWith("file://")) { try { file = fileURLToPath(uri); } catch { continue; } }
        if (pictureType(file)) files.push(file);
      }
      if (files.length) {
        step.images = files.length;
        step.shots = { files };
      }
      b.touch(ts);
      continue;
    }
    if (type === "ERROR_MESSAGE") {
      const err = str(line.error).trim();
      if (err) {
        if (stepIndex !== null) errorSteps.add(stepIndex);
        b.note(at, ts, errorNote(err));
      }
      continue;
    }
    if (type === "CHECKPOINT") {
      pending = [];
      b.note(at, ts, "Compacted");
      continue;
    }
    if (type && type !== "GENERIC" && str(line.source) !== "SYSTEM") {
      b.step(at, ts, { kind: coarseKind(type), text: firstLine(str(line.content) || type.toLowerCase()), ...(coarseKind(type) === "tool" ? { tool: type.toLowerCase() } : {}) });
    }
  }
  // Splice API/cancellation errors recorded only in `conversations/<id>.db` (agy.ts `agyErrors`).
  if (path && stepAts.length) {
    const brain = dirname(dirname(dirname(dirname(path))));
    const id = basename(dirname(dirname(dirname(path))));
    if (basename(brain) === "brain" && AGY_UUID.test(id)) {
      const firstStep = stepAts[0]!.stepIndex, lastStep = stepAts[stepAts.length - 1]!.stepIndex;
      const maxErrStep = Number.isFinite(ceiling) ? ceiling : (atTail ? Infinity : lastStep);
      const dbErrors = agyErrors(dirname(brain), id).filter((e) => e.n >= firstStep && e.n <= maxErrStep && !errorSteps.has(e.n));
      for (const e of dbErrors) {
        let prev = stepAts[0]!;
        for (const s of stepAts) if (s.stepIndex <= e.n) prev = s; else break;
        const insertAt = b.items.findIndex((it) => it.at > prev.at);
        const note: Built = { type: "note", at: prev.at, ts: e.at, text: e.text };
        if (insertAt < 0) b.items.push(note);
        else b.items.splice(insertAt, 0, note);
      }
    }
  }
  return b;
}

/** Reads and builds the live (post-`/rewind`) `agy` record ending at byte `end`, walking backwards in bounded chunks
 *  while carrying the active `step_index` ceiling right-to-left across chunk and rewind boundaries. */
function readAgyRecord(
  effective: string,
  end: number,
  size: number,
  limit: number,
  cwd: string,
  atTail: boolean,
  db: AgyDbSummary | null,
  skipDbErrors = false,
): { built: Builder; from: number } {
  const alignedEnd = end < size ? alignAgyLineBefore(effective, end) : size;
  let initialCeiling = db ? db.maxStepIdx : Infinity;
  if (alignedEnd < size && initialCeiling >= 0) {
    const minAfter = agyMinStepInRange(effective, alignedEnd, size);
    if (Number.isFinite(minAfter)) initialCeiling = Math.min(initialCeiling, minAfter - 1);
  }
  if (initialCeiling < 0 || alignedEnd <= 0) return { built: new Builder(), from: 0 };

  const errorSource = skipDbErrors ? undefined : effective;
  let ceiling: number = initialCeiling;
  let carryNulls: Line[] = [];
  let chunkEnd = alignedEnd;
  let from = alignedEnd;
  let spanIdx = 0;
  let spanOverride = 0;
  const chunks: Line[][] = [];
  let built = new Builder();

  while (chunkEnd > 0) {
    const baseSpan = WINDOWS[Math.min(spanIdx, WINDOWS.length - 1)]!;
    const span = Math.max(baseSpan, spanOverride);
    const start = Math.max(0, chunkEnd - span);
    const read = readLines(effective, start, chunkEnd);
    if (read.from === chunkEnd && start > 0) {
      // Single JSONL line ending at `chunkEnd` exceeds `span`: widen window instead of stalling.
      spanOverride = Math.min(chunkEnd, span * 2);
      continue;
    }
    spanOverride = 0;
    spanIdx++;
    const atFileStart = read.from === 0;
    const pruned: { readonly kept: Line[]; readonly nextCeiling: number; readonly leadingNulls: Line[] } = pruneAgyLines(
      read.lines,
      (l) => agyStepIndex(l.value),
      ceiling,
      carryNulls,
      atFileStart,
    );
    ceiling = pruned.nextCeiling;
    carryNulls = pruned.leadingNulls;
    if (pruned.kept.length) chunks.push(pruned.kept);
    from = read.from;
    chunkEnd = read.from;
    if (ceiling < 0) {
      // Step 0 already reached: any bytes before `chunkEnd` belong solely to superseded rewind branches.
      from = 0;
      built = agyBuild(chunks.slice().reverse().flat(), cwd, errorSource, atTail, initialCeiling);
      break;
    }
    built = agyBuild(chunks.slice().reverse().flat(), cwd, errorSource, atTail, initialCeiling);
    if (chunkEnd === 0 || built.items.length > limit) break;
  }
  return { built, from };
}

/** Reads an `agy` work slice starting at `at` and prunes superseded `/rewind` branches & steps above the active DB cap. */
function readAgyWorkSlice(effective: string, at: number, size: number, cwd: string): Builder {
  const db = agyDbSummary(effective);
  const rawSliceEnd = Math.min(size, at + WINDOWS[1]!);
  const sliceEnd = rawSliceEnd < size ? alignAgyLineBefore(effective, rawSliceEnd) : size;
  let ceiling = db ? db.maxStepIdx : Infinity;
  if (sliceEnd < size && ceiling >= 0) {
    const minAfter = agyMinStepInRange(effective, sliceEnd, size);
    if (Number.isFinite(minAfter)) ceiling = Math.min(ceiling, minAfter - 1);
  }
  if (ceiling < 0 || sliceEnd <= at) return new Builder();
  const lines = readLines(effective, at, sliceEnd).lines.filter((l) => l.at >= at);
  const pruned = pruneAgyLines(lines, (l) => agyStepIndex(l.value), ceiling);
  return agyBuild(pruned.kept, cwd, undefined, sliceEnd >= size, ceiling);
}

// ---------------------------------------------------------------------------------------------------------------------
// Grok Build (`updates.jsonl` + sibling `summary.json`, ACP-style session/update lines)
// ---------------------------------------------------------------------------------------------------------------------

function grokStamp(line: Json): number {
  const ms = obj(obj(line.params)._meta).agentTimestampMs;
  if (typeof ms === "number" && Number.isFinite(ms)) return ms;
  return typeof line.timestamp === "number" && Number.isFinite(line.timestamp) ? line.timestamp * 1000 : 0;
}

type GrokImageRef = { readonly kind: "base64"; readonly type: string; readonly data: string } | { readonly kind: "file"; readonly path: string };

function grokUriToFile(uri: string): string | null {
  if (!uri) return null;
  let file = uri;
  if (uri.startsWith("file://")) {
    try { file = fileURLToPath(uri); } catch { return null; }
  }
  return pictureType(file) ? file : null;
}

function grokExtractImagesFromBlock(block: Json, out: GrokImageRef[]): void {
  const inner = block.type === "content" && block.content && typeof block.content === "object" ? obj(block.content) : block;
  const type = str(inner.type);
  if (type === "image") {
    const data = str(inner.data) || str(obj(inner.source).data);
    const mime = str(inner.mimeType) || str(inner.media_type) || str(obj(inner.source).media_type);
    if (data && mime && SERVED.has(mime.toLowerCase())) {
      out.push({ kind: "base64", type: mime, data });
      return;
    }
    const url = str(inner.url) || str(inner.image_url) || str(inner.uri);
    const inline = /^data:(image\/[a-z0-9.+-]+);base64,(.+)$/i.exec(url);
    if (inline && SERVED.has(inline[1]!.toLowerCase())) {
      out.push({ kind: "base64", type: inline[1]!, data: inline[2]! });
      return;
    }
    const file = grokUriToFile(url || str(inner.path));
    if (file) out.push({ kind: "file", path: file });
    return;
  }
  if (type === "resource_link" || type === "resource") {
    const res = type === "resource" ? obj(inner.resource) : inner;
    const blob = str(res.blob);
    const mime = str(res.mimeType);
    if (blob && SERVED.has(mime.toLowerCase())) {
      out.push({ kind: "base64", type: mime, data: blob });
      return;
    }
    const file = grokUriToFile(str(res.uri));
    if (file) out.push({ kind: "file", path: file });
  }
}

function grokContentBlocks(content: unknown): Json[] {
  if (Array.isArray(content)) return content.map(obj);
  if (content && typeof content === "object") return [obj(content)];
  return [];
}

function grokTextDiffPatch(path: string, oldText: string, newText: string, cwd: string): Patch | null {
  if (!oldText && !newText) return null;
  const short = shortPath(path, cwd) || path;
  if (!oldText) return patchOf(short, [{ header: "", lines: whole("+", newText) }]);
  if (!newText) return patchOf(short, [{ header: "", lines: whole("-", oldText) }]);
  const a = oldText.replace(/\r\n?/g, "\n").replace(/\n$/, "").split("\n");
  const b = newText.replace(/\r\n?/g, "\n").replace(/\n$/, "").split("\n");
  let pre = 0;
  const minLen = Math.min(a.length, b.length);
  while (pre < minLen && a[pre] === b[pre]) pre++;
  let suf = 0;
  while (suf < minLen - pre && a[a.length - 1 - suf] === b[b.length - 1 - suf]) suf++;
  if (pre === a.length && pre === b.length) return null;
  const ctxPre = Math.max(0, pre - 3);
  const ctxSufEndA = Math.min(a.length, a.length - suf + 3);
  const ctxSufEndB = Math.min(b.length, b.length - suf + 3);
  const lines: string[] = [];
  for (let i = ctxPre; i < pre; i++) lines.push(` ${a[i]!}`);
  for (let i = pre; i < a.length - suf; i++) lines.push(`-${a[i]!}`);
  for (let i = pre; i < b.length - suf; i++) lines.push(`+${b[i]!}`);
  for (let i = a.length - suf; i < ctxSufEndA; i++) lines.push(` ${a[i]!}`);
  const header = `@@ -${ctxPre + 1},${ctxSufEndA - ctxPre} +${ctxPre + 1},${ctxSufEndB - ctxPre} @@`;
  return patchOf(short, [{ header, lines }]);
}

function grokAcpKind(kind: string): StepKind | null {
  switch (kind.toLowerCase()) {
    case "execute": return "run";
    case "read": return "read";
    case "edit": case "delete": case "move": return "edit";
    case "search": return "search";
    case "fetch": return "web";
    case "think": return "think";
    default: return null;
  }
}

function grokStepOf(u: Json, cwd: string): { step: Step; plan?: PlanEntry[] } {
  const rawName = str(obj(obj(u._meta)["x.ai/tool"]).name) || str(u.title);
  const rawInput = obj(u.rawInput);
  const { tool, input: mapped } = grokTool(rawName, rawInput);
  const input = obj(mapped);
  const locations = Array.isArray(u.locations) ? u.locations.map(obj) : [];
  const locPath = str(locations[0]?.path);
  const fileRaw = str(input.file_path) || str(input.target_file) || str(input.path) || locPath;
  const file = shortPath(fileRaw, cwd);
  const title = str(u.title);
  let plan: PlanEntry[] | undefined;

  if (tool === "Bash") {
    const cmd = str(input.command) || str(input.cmd);
    const note = firstLine(str(input.description));
    return { step: { kind: "run", text: commandLine(cmd || title || rawName), ...(cmd ? { cmd } : {}), ...(note ? { note } : {}) } };
  }
  if (tool === "Read") {
    return { step: { kind: "read", text: clip(file || title || rawName, STEP_CHARS) } };
  }
  if (tool === "Edit") {
    const step: Step = { kind: "edit", text: clip(file || title || rawName, STEP_CHARS) };
    const oldStr = typeof input.old_string === "string" ? input.old_string : (typeof input.old_str === "string" ? input.old_str : "");
    const newStr = typeof input.new_string === "string" ? input.new_string : (typeof input.new_str === "string" ? input.new_str : "");
    if ((oldStr || newStr) && fileRaw) {
      const p = grokTextDiffPatch(fileRaw, oldStr, newStr, cwd);
      if (p) { step.patches = [p]; step.added = p.added; step.removed = p.removed; }
    }
    return { step };
  }
  if (tool === "Write") {
    const step: Step = { kind: "write", text: clip(file || title || rawName, STEP_CHARS) };
    if (typeof input.content === "string" && fileRaw) {
      const p = grokTextDiffPatch(fileRaw, "", input.content, cwd);
      if (p) { step.patches = [p]; step.added = p.added; step.removed = p.removed; }
    }
    return { step };
  }
  if (tool === "Grep") {
    const pat = str(input.pattern) || str(input.query);
    const where = shortPath(str(input.path) || str(input.target_directory) || locPath, cwd);
    return { step: { kind: "search", text: clip([pat, where].filter(Boolean).join(" · ") || title || rawName, STEP_CHARS) } };
  }
  if (tool === "LS") {
    return { step: { kind: "list", text: clip(shortPath(str(input.path) || str(input.target_directory) || locPath, cwd) || title || rawName, STEP_CHARS) } };
  }
  if (tool === "WebSearch" || tool === "WebFetch") {
    return { step: { kind: "web", text: clip(str(input.url) || str(input.query) || title || rawName, STEP_CHARS) } };
  }
  if (tool === "Task") {
    const subType = str(input.subagent_type);
    const desc = firstLine(str(input.description) || str(input.prompt) || title);
    const label = [subType && subType !== "general-purpose" ? subType : "", desc].filter(Boolean).join(" · ");
    return { step: { kind: "agent", text: clip(label || rawName, STEP_CHARS) } };
  }
  if (tool === "TodoWrite") {
    const todos = Array.isArray(input.todos) ? input.todos.map(obj) : [];
    if (todos.length) {
      plan = todos.map((t) => ({ text: firstLine(str(t.content) || str(t.text)), state: todoState(str(t.status)) })).filter((t) => t.text);
    }
    const doing = todos.find((t) => t.status === "in_progress");
    const done = todos.filter((t) => t.status === "completed").length;
    return { step: { kind: "todo", text: firstLine(str(doing?.activeForm) || str(doing?.content) || (todos.length ? `${done}/${todos.length}` : title || rawName)) }, ...(plan ? { plan } : {}) };
  }
  const acpKind = grokAcpKind(str(u.kind) || str(obj(obj(u._meta)["x.ai/tool"]).kind));
  const kind = acpKind ?? coarseKind(rawName);
  const summary = inputLine(input) || title || rawName;
  return {
    step: {
      kind,
      text: kind === "run" ? commandLine(summary) : clip(summary, STEP_CHARS),
      ...(kind === "tool" ? { tool: rawName.includes("__") ? mcpName(rawName.startsWith("mcp__") ? rawName : `mcp__${rawName}`) : (rawName || "tool") } : {}),
    },
  };
}

function grokRawOutputText(rawOutput: unknown): string {
  if (typeof rawOutput === "string") return rawOutput;
  if (!rawOutput || typeof rawOutput !== "object") return "";
  const r = obj(rawOutput);
  const parts: string[] = [];
  for (const key of ["error", "stdout", "stderr", "output", "content", "text"]) {
    const v = str(r[key]);
    if (v.trim()) parts.push(v);
  }
  return parts.join("\n");
}

function grokApplyToolUpdate(step: Step, u: Json, at: number, callId: string, cwd: string, hasAcpDiff: WeakSet<Step>): void {
  const status = str(u.status).toLowerCase();
  const rawOut = obj(u.rawOutput);
  const failed = status === "failed" || status === "error" || u.isError === true
    || (typeof rawOut.exit_code === "number" && rawOut.exit_code !== 0)
    || (typeof rawOut.exitCode === "number" && rawOut.exitCode !== 0);
  const aborted = status === "cancelled" || status === "canceled" || status === "rejected" || status === "denied";
  if (failed) step.failed = true;

  const texts: string[] = [];
  const diffs: Patch[] = [];
  const imgs: GrokImageRef[] = [];
  for (const block of grokContentBlocks(u.content)) {
    const bType = str(block.type);
    if (bType === "diff") {
      const p = grokTextDiffPatch(str(block.path), str(block.oldText), str(block.newText), cwd);
      if (p) diffs.push(p);
      continue;
    }
    const inner = bType === "content" && block.content && typeof block.content === "object" ? obj(block.content) : block;
    if (str(inner.type) === "text" && str(inner.text)) texts.push(str(inner.text));
    grokExtractImagesFromBlock(block, imgs);
  }

  const rawText = grokRawOutputText(u.rawOutput);
  const body = texts.length ? texts.join("\n") : rawText;
  if (body.trim()) {
    step.printed = body;
    if (step.kind === "run" || step.failed) step.out = tail(body);
  } else if (step.failed && !step.out && step.printed) {
    step.out = tail(step.printed);
  }

  if (diffs.length) {
    // Merge ACP diff blocks across sequential updates of one toolCallId: keep distinct paths, dedupe/replace same path (#8244).
    const merged: Patch[] = hasAcpDiff.has(step) ? [...(step.patches ?? [])] : [];
    for (const d of diffs) {
      const existing = merged.findIndex((p) => p.path === d.path);
      if (existing >= 0) merged[existing] = d;
      else merged.push(d);
    }
    step.patches = merged;
    step.added = merged.reduce((acc, p) => acc + p.added, 0);
    step.removed = merged.reduce((acc, p) => acc + p.removed, 0);
    hasAcpDiff.add(step);
  } else if ((step.failed || aborted) && !hasAcpDiff.has(step)) {
    // A failed/cancelled/rejected edit/write that emitted no actual ACP diff must not leave speculative rawInput patches in Changes (#8244, #8250).
    delete step.patches;
    delete step.added;
    delete step.removed;
  }

  if (imgs.length) {
    step.images = (step.images ?? 0) + imgs.length;
    if (!step.shots) step.shots = { grokAt: at, callId };
  }

  if (step.kind === "agent" && !step.subagentId) {
    const sid = str(rawOut.subagent_id) || str(rawOut.subagentId) || str(rawOut.session_id) || str(rawOut.sessionId)
      || /\b(?:subagent_?id|session_?id)\s*[:=]\s*"?([A-Za-z0-9_-]{6,80})"?/i.exec(body)?.[1] || "";
    if (sid) step.subagentId = sid;
  }
}

/** Reads up to `windowBytes` of live Grok lines ending before `end` (skipping rewound gaps while preserving exact file offsets). */
function readGrokLiveTail(path: string, plan: GrokLivePlan, end: number, windowBytes: number): { lines: Line[]; from: number; reachedStart: boolean } {
  if (!plan.hasRewind) {
    const start = Math.max(0, end - windowBytes);
    const read = readLines(path, start, end);
    return { lines: read.lines, from: read.from, reachedStart: start === 0 };
  }
  const chunks: Line[][] = [];
  let remaining = windowBytes;
  let earliestFrom = end;
  let reachedStart = true;
  const firstRangeStart = plan.ranges[0]?.start ?? 0;
  for (let i = plan.ranges.length - 1; i >= 0; i--) {
    const r = plan.ranges[i]!;
    if (r.start >= end) continue;
    const rEnd = Math.min(r.end, end);
    if (rEnd <= r.start) continue;
    const len = rEnd - r.start;
    if (len <= remaining) {
      const read = readLines(path, r.start, rEnd);
      chunks.push(read.lines.map((l) => ({ ...l, range: i })));
      earliestFrom = Math.min(earliestFrom, read.from);
      remaining -= len;
    } else {
      const cut = rEnd - remaining;
      const read = readLines(path, cut, rEnd);
      chunks.push(read.lines.map((l) => ({ ...l, range: i })));
      earliestFrom = Math.min(earliestFrom, read.from);
      reachedStart = false;
      break;
    }
  }
  chunks.reverse();
  const lines = chunks.flat();
  if (reachedStart || earliestFrom <= firstRangeStart) return { lines, from: 0, reachedStart: true };
  return { lines, from: earliestFrom, reachedStart: false };
}

/** Reads up to `maxBytes` of live Grok lines starting at exact offset `at`; returns null if `at` was rewound. */
function readGrokLiveForward(path: string, plan: GrokLivePlan, at: number, maxBytes: number): Line[] | null {
  if (!plan.hasRewind) return readLines(path, at, Math.min(plan.size, at + maxBytes)).lines.filter((l) => l.at >= at);
  if (!isGrokOffsetLive(plan, at)) return null;
  const out: Line[] = [];
  let remaining = maxBytes;
  for (let i = 0; i < plan.ranges.length && remaining > 0; i++) {
    const r = plan.ranges[i]!;
    if (r.end <= at) continue;
    const segStart = Math.max(r.start, at);
    const segEnd = Math.min(r.end, segStart + remaining);
    if (segEnd <= segStart) continue;
    const read = readLines(path, segStart, segEnd);
    for (const l of read.lines) {
      if (l.at >= segStart) out.push({ ...l, range: i });
    }
    remaining -= (segEnd - segStart);
  }
  return out;
}

function grokBuild(lines: readonly Line[], cwd: string, path?: string, atTail = true): Builder {
  const b = new Builder();
  const byId = new Map<string, Step>();
  const hasAcpDiff = new WeakSet<Step>();
  let stream: { kind: "user" | "thought" | "answer"; at: number; ts: number; text: string; images: number; promptIndex: number | null; range: number | undefined } | null = null;

  const flushStream = () => {
    if (!stream) return;
    const s = stream;
    stream = null;
    if (s.kind === "user") {
      const trimmed = s.text.trim();
      const typed = trimmed && isTypedText(trimmed) ? trimmed : "";
      if (typed || s.images) b.user(s.at, s.ts, typed, s.images);
    } else if (s.kind === "thought") {
      const trimmed = s.text.trim();
      if (trimmed) b.answer(s.at, s.ts, trimmed, true);
    } else {
      const trimmed = s.text.trim();
      if (trimmed) b.answer(s.at, s.ts, trimmed);
    }
  };

  let prevRange: number | undefined;
  for (const { at, value: line, range } of lines) {
    if (prevRange !== undefined && range !== prevRange) {
      flushStream();
      b.close();
      // An orphaned update on the new branch may reuse an earlier call ID (#8284).
      byId.clear();
    }
    prevRange = range;
    const ts = grokStamp(line);
    const u = obj(obj(line.params).update);
    const kind = str(u.sessionUpdate);
    if (!kind) continue;

    if (kind === "user_message_chunk") {
      const blocks = grokContentBlocks(u.content);
      let text = "";
      const imgs: GrokImageRef[] = [];
      for (const blk of blocks) {
        if (str(blk.type) === "text") text += str(blk.text);
        grokExtractImagesFromBlock(blk, imgs);
      }
      if (!text && !imgs.length) continue;
      const rawIdx = obj(u._meta).promptIndex ?? obj(u._meta).prompt_index;
      const pIdx = typeof rawIdx === "number" && Number.isInteger(rawIdx) && rawIdx >= 0 ? rawIdx : null;
      const samePrompt = stream?.kind === "user" && stream.range === range && (
        stream.promptIndex !== null && pIdx !== null
          ? stream.promptIndex === pIdx
          : (stream.ts === 0 || ts === 0 || ts - stream.ts < 2000)
      );
      if (samePrompt && stream) {
        stream.text += text;
        stream.images += imgs.length;
        if (ts > stream.ts) stream.ts = ts;
      } else {
        flushStream();
        stream = { kind: "user", at, ts, text, images: imgs.length, promptIndex: pIdx, range };
      }
      continue;
    }

    if (kind === "agent_thought_chunk" || kind === "agent_message_chunk") {
      const targetKind = kind === "agent_thought_chunk" ? "thought" : "answer";
      const blocks = grokContentBlocks(u.content);
      let text = "";
      for (const blk of blocks) if (str(blk.type) === "text") text += str(blk.text);
      if (!text) continue;
      if (stream?.kind === targetKind && stream.range === range) {
        stream.text += text;
        if (ts > stream.ts) stream.ts = ts;
      } else {
        flushStream();
        stream = { kind: targetKind, at, ts, text, images: 0, promptIndex: null, range };
      }
      continue;
    }

    // Metadata-only updates must NOT flush an active streaming message/thought (#8246).
    if (kind === "plan") {
      const entries = Array.isArray(u.entries) ? u.entries.map(obj) : [];
      b.plan = entries.map((e) => ({ text: firstLine(str(e.content) || str(e.text)), state: todoState(str(e.status)) })).filter((e) => e.text);
      continue;
    }

    if (kind === "current_mode_update") {
      const mode = str(u.currentModeId) || str(u.modeId) || str(u.mode);
      if (mode) b.mode = mode;
      continue;
    }

    if (kind === "usage_update") {
      const used = Number(u.used ?? u.input_tokens) || 0;
      const window = Number(u.size ?? u.context_window) || 0;
      if (used || window) b.usage = { ...(b.usage ?? {}), ...(used ? { used } : {}), ...(window ? { window } : {}) };
      continue;
    }

    if (kind === "tool_call") {
      flushStream();
      const callId = str(u.toolCallId);
      const { step, plan } = grokStepOf(u, cwd);
      const added = b.step(at, ts, step);
      if (callId) byId.set(callId, added);
      if (plan) b.plan = plan;
      continue;
    }

    if (kind === "tool_call_update") {
      flushStream();
      const callId = str(u.toolCallId);
      let step = callId ? byId.get(callId) : undefined;
      if (!step) {
        const created = grokStepOf(u, cwd);
        step = b.step(at, ts, created.step);
        if (callId) byId.set(callId, step);
        if (created.plan) b.plan = created.plan;
      }
      grokApplyToolUpdate(step, u, at, callId, cwd, hasAcpDiff);
      b.touch(ts);
      continue;
    }

    if (kind === "turn_completed") {
      flushStream();
      const stopReason = str(u.stop_reason).toLowerCase();
      const err = str(u.error).trim();
      if (stopReason === "cancelled") b.note(at, ts, "Interrupted");
      else if (err) b.note(at, ts, errorNote(err));
      continue;
    }

    if (kind === "hook_execution") {
      if (str(u.event_name) === "post_compact") {
        flushStream();
        b.note(at, ts, "Compacted");
      }
      continue;
    }
  }
  flushStream();

  // Fill latest model/effort/mode from sibling `summary.json` when reading the tail of a Grok session.
  if (path && atTail) {
    try {
      const summary = obj(JSON.parse(readFileSync(join(dirname(path), "summary.json"), "utf8")));
      const model = str(summary.current_model_id).trim();
      const effort = str(summary.reasoning_effort).trim();
      if (model || effort) {
        b.usage = {
          ...(b.usage ?? {}),
          ...(model && !b.usage?.model ? { model } : {}),
          ...(effort && !b.usage?.effort ? { effort } : {}),
        };
      }
      const mode = str(summary.permission_mode).trim() || str(summary.mode).trim();
      if (mode && !b.mode) b.mode = mode;
    } catch { /* summary.json absent or being written */ }
  }
  return b;
}

function build(harness: RecordHarness, lines: readonly Line[], cwd: string, path?: string, atTail = true, includeSidechain = false): Builder | null {
  if (harness === "claude-code") return claudeBuild(lines, includeSidechain);
  if (harness === "agy") return agyBuild(lines, cwd, path, atTail);
  if (harness === "grok") return grokBuild(lines, cwd, path, atTail);
  return hasItems(lines) ? codexBuild(lines, cwd) : null;
}

function resolveRecordPath(harness: RecordHarness, path: string): string {
  return harness === "agy" ? agyReadableTranscript(path) : path;
}

/** Bounded LRU cache for parsed `SessionRecord` pages keyed by exact file stat stamp and query options so 304 polls on
 *  large sparse transcripts avoid re-reading tens of megabytes from disk without missing sub-ms rewrites (`#6374` #5, `#6436`). */
const RECORD_CACHE = new Map<string, SessionRecord | null>();
const RECORD_CACHE_MAX = 64;

/** The last `limit` items before `before` (the file's end without it). Null when the file holds no record this reads
 *  (an older Codex rollout): the caller falls back to the coarse messages. */
export function readRecord(harness: RecordHarness, path: string, o: { limit?: number; before?: number; cwd?: string; includeSidechain?: boolean } = {}): SessionRecord | null {
  const effective = resolveRecordPath(harness, path);
  const { rev: baseRev, size, stamp } = fileRevWithStamp(effective);
  const limit = Math.max(1, Math.min(o.limit ?? RECORD_LIMIT, MAX_RECORD_LIMIT));
  const end = Math.max(0, Math.min(o.before ?? size, size));
  const dbState = harness === "agy" ? agyDbSummaryState(effective) : null;
  const grokSum = harness === "grok" ? grokSummaryStamp(effective) : null;
  const sidecarStamp = harness === "agy" ? (dbState?.stamp ?? "") : (grokSum?.stamp ?? "");
  const db = dbState?.status === "ok" ? dbState.summary : null;
  const dbBusy = dbState?.status === "busy";
  const cacheKey = `${harness}\0${effective}\0${stamp}\0${sidecarStamp}\0${limit}\0${o.before ?? ""}\0${o.cwd ?? ""}\0${o.includeSidechain === true ? 1 : 0}`;
  if (!dbBusy && RECORD_CACHE.has(cacheKey)) {
    const cached = RECORD_CACHE.get(cacheKey) ?? null;
    RECORD_CACHE.delete(cacheKey);
    RECORD_CACHE.set(cacheKey, cached);
    return cached;
  }
  const rev = db ? `${baseRev}-${agyDbRevPart(db)}` : grokSum?.revPart ? `${baseRev}-g${grokSum.revPart}` : baseRev;
  let built: Builder | null = null;
  let from = end;
  if (harness === "agy") {
    const res = readAgyRecord(effective, end, size, limit, o.cwd ?? "", o.before === undefined, db, dbBusy);
    built = res.built;
    from = res.from;
  } else if (harness === "grok") {
    const plan = grokLiveRanges(effective);
    for (const window of WINDOWS) {
      let read = readGrokLiveTail(effective, plan, end, window);
      // A single output line larger than the widest window can leave us at the very same
      // cursor. Skip only that incomplete line, reopening the earlier live history on its boundary.
      if (window === WINDOWS.at(-1)) {
        let before = end;
        while (!read.reachedStart && !read.lines.length && read.from === before) {
          before = alignAgyLineBefore(effective, Math.max(0, before - window));
          read = readGrokLiveTail(effective, plan, before, window);
        }
      }
      from = read.from;
      built = grokBuild(read.lines, o.cwd ?? "", effective, o.before === undefined);
      if (read.reachedStart || built.items.length > limit) break;
    }
  } else {
    for (const window of WINDOWS) {
      const start = Math.max(0, end - window);
      const read = readLines(effective, start, end);
      from = read.from;
      built = build(harness, read.lines, o.cwd ?? "", effective, o.before === undefined, o.includeSidechain === true);
      // One more than asked for: the first may be a run of work the window cut in two.
      if (start === 0 || (built && built.items.length > limit)) break;
      // A rollout with no items in its last megabytes has none earlier either.
      if (!built) break;
    }
  }
  const result: SessionRecord | null = built ? (() => {
    const all = built.items;
    const kept = all.slice(-limit);
    const names = ids(all).slice(-limit);
    const cursor = kept.length < all.length ? kept[0]!.at : from;
    return {
      items: kept.map((it, i) => shown(it, names[i]!)), more: cursor > 0, cursor, rev,
      // The plan, the usage and the mode are the session's latest: an earlier page does not carry them.
      plan: o.before === undefined ? built.plan : [], usage: o.before === undefined ? built.usage : null, mode: o.before === undefined ? built.mode : null,
    };
  })() : null;
  // Never poison RECORD_CACHE with a transient SQLITE_BUSY degraded read (#8140).
  if (!dbBusy) {
    if (RECORD_CACHE.size >= RECORD_CACHE_MAX) {
      const oldest = RECORD_CACHE.keys().next().value;
      if (oldest !== undefined) RECORD_CACHE.delete(oldest);
    }
    RECORD_CACHE.set(cacheKey, result);
  }
  return result;
}

/** What changed, file by file: in one run of work (`work`, its id), else in the last turn (since the user last spoke). */
export function readChanges(harness: RecordHarness, path: string, o: { work?: string; cwd?: string; includeSidechain?: boolean } = {}): FileDiff[] | null {
  const effective = resolveRecordPath(harness, path);
  const { size } = fileRev(effective);
  let works: Extract<Built, { type: "work" }>[];
  if (o.work !== undefined) {
    const at = Number(o.work.split(".")[0]);
    if (!Number.isInteger(at) || at < 0 || at >= size) return null;
    let built: Builder | null;
    if (harness === "agy") {
      built = readAgyWorkSlice(effective, at, size, o.cwd ?? "");
    } else if (harness === "grok") {
      const slice = readGrokLiveForward(effective, grokLiveRanges(effective), at, WINDOWS[1]!);
      built = slice ? grokBuild(slice, o.cwd ?? "", undefined, true) : null;
    } else {
      built = build(harness, readLines(effective, at, Math.min(size, at + WINDOWS[1]!)).lines.filter((l) => l.at >= at), o.cwd ?? "", undefined, true, o.includeSidechain === true);
    }
    const all = built?.items ?? [];
    const i = ids(all).indexOf(o.work);
    const hit = all[i];
    if (!hit || hit.type !== "work" || hit.at !== at) return null;
    works = [hit];
  } else {
    let built: Builder | null;
    if (harness === "agy") {
      built = readAgyRecord(effective, size, size, RECORD_LIMIT, o.cwd ?? "", true, agyDbSummary(effective)).built;
    } else if (harness === "grok") {
      const read = readGrokLiveTail(effective, grokLiveRanges(effective), size, WINDOWS[1]!);
      built = grokBuild(read.lines, o.cwd ?? "", undefined, true);
    } else {
      built = build(harness, readLines(effective, Math.max(0, size - WINDOWS[1]!), size).lines, o.cwd ?? "", undefined, true, o.includeSidechain === true);
    }
    if (!built) return null;
    const last = built.items.findLastIndex((it) => it.type === "user" && !it.queued);
    works = built.items.slice(last + 1).filter((it): it is Extract<Built, { type: "work" }> => it.type === "work");
  }
  const files = new Map<string, { added: number; removed: number; hunks: DiffHunk[] }>();
  for (const w of works) for (const step of w.steps) for (const p of step.patches ?? []) {
    const f = files.get(p.path) ?? { added: 0, removed: 0, hunks: [] };
    f.added += p.added; f.removed += p.removed; f.hunks.push(...p.hunks);
    files.set(p.path, f);
  }
  return [...files].map(([path, f]) => {
    let left = DIFF_LINES;
    const hunks: DiffHunk[] = [];
    for (const h of f.hunks) {
      if (left <= 0) break;
      hunks.push(h.lines.length > left ? { header: h.header, lines: h.lines.slice(0, left) } : h);
      left -= h.lines.length;
    }
    return { path, added: f.added, removed: f.removed, hunks, ...(left < 0 || hunks.length < f.hunks.length ? { clipped: true } : {}) };
  });
}

// ---------------------------------------------------------------------------------------------------------------------
// one step, whole
// ---------------------------------------------------------------------------------------------------------------------

/** A command as it was written and what it printed: this much of each. */
export const STEP_TEXT_CHARS = 20000;
export type StepDetail = { readonly kind: StepKind; readonly text: string; readonly note?: string; readonly out?: string; readonly failed?: boolean;
  readonly images?: number;
  /** The command, or what it printed, is longer than is sent: the command's start, the output's end. */
  readonly clipped?: boolean };

/** The `n`-th step of the run of work `work`, with its command whole (its lines kept) and all it printed — the record
 *  itself carries one line and the end of the output. Null: no such run, no such step. */
export function readStep(harness: RecordHarness, path: string, o: { work: string; n: number; cwd?: string; includeSidechain?: boolean }): StepDetail | null {
  const step = stepOf(harness, path, o);
  if (!step) return null;
  const text = (step.cmd ?? step.text).replace(/\r\n?/g, "\n").trim();
  const out = (step.printed ?? step.out ?? "").replace(/\r\n?/g, "\n").replace(/\s+$/, "");
  const long = text.length > STEP_TEXT_CHARS || out.length > STEP_TEXT_CHARS;
  return {
    kind: step.kind, text: text.slice(0, STEP_TEXT_CHARS), ...(step.note ? { note: step.note } : {}),
    ...(out ? { out: out.length > STEP_TEXT_CHARS ? out.slice(out.length - STEP_TEXT_CHARS) : out } : {}),
    ...(step.failed ? { failed: true } : {}), ...(step.images ? { images: step.images } : {}), ...(long ? { clipped: true } : {}),
  };
}

function stepOf(harness: RecordHarness, path: string, o: { work: string; n: number; cwd?: string; includeSidechain?: boolean }): Step | null {
  const effective = resolveRecordPath(harness, path);
  const { size } = fileRev(effective);
  const at = Number(o.work.split(".")[0]);
  if (!Number.isInteger(at) || at < 0 || at >= size || !Number.isInteger(o.n) || o.n < 0) return null;
  let built: Builder | null;
  if (harness === "agy") {
    built = readAgyWorkSlice(effective, at, size, o.cwd ?? "");
  } else if (harness === "grok") {
    const slice = readGrokLiveForward(effective, grokLiveRanges(effective), at, WINDOWS[1]!);
    built = slice ? grokBuild(slice, o.cwd ?? "", undefined, true) : null;
  } else {
    built = build(harness, readLines(effective, at, Math.min(size, at + WINDOWS[1]!)).lines.filter((l) => l.at >= at), o.cwd ?? "", undefined, true, o.includeSidechain === true);
  }
  const all = built?.items ?? [];
  const hit = all[ids(all).indexOf(o.work)];
  if (!hit || hit.type !== "work" || hit.at !== at) return null;
  return hit.steps[o.n] ?? null;
}

// ---------------------------------------------------------------------------------------------------------------------
// a picture the user sent with a message
// ---------------------------------------------------------------------------------------------------------------------

export type RecordImage = { readonly type: string; readonly data: Buffer };
/** A picture is shown as a thumbnail: one larger than this is not sent. */
export const IMAGE_BYTES = 12 * 1024 * 1024;
/** A line with pictures in it is long (base64): this much is read for one. */
const IMAGE_LINE_BYTES = 48 * 1024 * 1024;
const IMAGE_TYPES: Readonly<Record<string, string>> = { png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", gif: "image/gif", webp: "image/webp", heic: "image/heic" };
/** What is served as a picture: never a type a browser would run (SVG), whatever the record calls it. */
const SERVED = new Set(Object.values(IMAGE_TYPES));

/** How a picture that is a file somewhere is read: the file itself (`pictureFile`), or a reader that also keeps a copy
 *  and shows it once the file is gone (sessions/pictures.ts). */
export type PictureReader = (file: string) => RecordImage | null;

/** The `n`-th picture of the user's message `item` (its id: where its line begins). Claude Code keeps the picture in
 *  the line itself; Codex keeps where the file is (`local_image`), which `file` reads — by default the file itself,
 *  if it is still there and a picture by its name. Null: no such message, no such picture, or one too large. */
export function readImage(harness: RecordHarness, path: string, item: string, n: number, file: PictureReader = pictureFile): RecordImage | null {
  const effective = resolveRecordPath(harness, path);
  const at = Number(item.split(".")[0]);
  const { size } = fileRev(effective);
  if (!Number.isInteger(at) || at < 0 || at >= size || !Number.isInteger(n) || n < 0) return null;
  if (harness === "grok") {
    const grokSlice = readGrokLiveForward(effective, grokLiveRanges(effective), at, IMAGE_LINE_BYTES);
    if (!grokSlice) return null;
    const gIdx = grokSlice.findIndex((l) => l.at === at);
    if (gIdx < 0) return null;
    const startRange = grokSlice[gIdx]!.range;
    const imgs: GrokImageRef[] = [];
    let prevTs = 0;
    let firstPromptIndex: number | null = null;
    for (let i = gIdx; i < grokSlice.length; i++) {
      const entry = grokSlice[i]!;
      if (entry.range !== startRange) break;
      const line = entry.value;
      const u = obj(obj(line.params).update);
      const k = str(u.sessionUpdate);
      if (!k) continue;
      if (k === "user_message_chunk") {
        const blocks = grokContentBlocks(u.content);
        let hasText = false;
        const chunkImgs: GrokImageRef[] = [];
        for (const blk of blocks) {
          if (str(blk.type) === "text" && str(blk.text)) hasText = true;
          grokExtractImagesFromBlock(blk, chunkImgs);
        }
        if (!hasText && !chunkImgs.length) continue;
        const rawIdx = obj(u._meta).promptIndex ?? obj(u._meta).prompt_index;
        const pIdx = typeof rawIdx === "number" && Number.isInteger(rawIdx) && rawIdx >= 0 ? rawIdx : null;
        if (i === gIdx) firstPromptIndex = pIdx;
        else if (firstPromptIndex !== null && pIdx !== null) {
          if (pIdx !== firstPromptIndex) break;
        } else {
          const ts = grokStamp(line);
          if (prevTs > 0 && ts > 0 && ts - prevTs >= 2000) break;
        }
        const ts = grokStamp(line);
        if (ts > prevTs) prevTs = ts;
        imgs.push(...chunkImgs);
        continue;
      }
      // Match `grokBuild`: skip metadata-only updates and empty-text agent chunks (#8250, #8257).
      if (k === "agent_thought_chunk" || k === "agent_message_chunk") {
        if (grokContentBlocks(u.content).some((blk) => str(blk.type) === "text" && str(blk.text))) break;
        continue;
      }
      if (k === "tool_call" || k === "tool_call_update" || k === "turn_completed" || (k === "hook_execution" && str(u.event_name) === "post_compact")) break;
    }
    const hit = imgs[n];
    if (!hit) return null;
    return hit.kind === "base64" ? decoded(hit.type, hit.data) : file(hit.path);
  }
  const slice = readLines(effective, at, Math.min(size, at + IMAGE_LINE_BYTES)).lines;
  const idx = slice.findIndex((l) => l.at === at);
  if (idx < 0) return null;
  const line = slice[idx]!.value;
  const pictures: Json[] = harness === "claude-code"
    ? (line.type === "attachment" ? (Array.isArray(obj(line.attachment).prompt) ? (obj(line.attachment).prompt as unknown[]).map(obj) : []) : parts(line)).filter((p) => p.type === "image")
    : (Array.isArray(obj(obj(line.payload).item).content) ? (obj(obj(line.payload).item).content as unknown[]).map(obj) : []).filter((p) => /image/i.test(str(p.type)));
  const picture = pictures[n];
  if (!picture) return null;
  const source = obj(picture.source);
  if (source.type === "base64" && str(source.data)) return decoded(str(source.media_type), str(source.data));
  // Codex: a data URL, or a file on this Mac.
  const url = str(picture.image_url) || str(picture.url);
  const inline = /^data:(image\/[a-z0-9.+-]+);base64,(.+)$/i.exec(url);
  if (inline) return decoded(inline[1]!, inline[2]!);
  const kept = str(picture.path);
  return kept ? file(kept) : null;
}

/** The picture files a Codex line names: `sent` with a message (`local_image`), `seen` by a step (`ImageView`). Only
 *  what the line says; none of them is opened here. */
export function codexPictureFiles(line: Json): { sent: string[]; seen: string[] } {
  if (line.type !== "event_msg" || obj(line.payload).type !== "item_completed") return { sent: [], seen: [] };
  const item = obj(obj(line.payload).item);
  if (item.type === "UserMessage") {
    return { sent: (Array.isArray(item.content) ? item.content.map(obj) : []).filter((p) => /image/i.test(str(p.type))).map((p) => str(p.path)).filter(Boolean), seen: [] };
  }
  return { sent: [], seen: item.type === "ImageView" && str(item.path) ? [str(item.path)] : [] };
}

/** The `k`-th picture a step brought back (2026-10-07, user: 这种readpng能不能展开后看到真的png内容呢): of the `n`-th step of
 *  the run of work `work`. Claude Code keeps it in the line of the tool's result; for Codex the file it looked at is
 *  read, if it is still there and a picture by its name. Null: no such step, no such picture, or one too large. */
export function readStepImage(harness: RecordHarness, path: string, o: { work: string; n: number; k: number; cwd?: string }, file: PictureReader = pictureFile): RecordImage | null {
  if (!Number.isInteger(o.k) || o.k < 0) return null;
  const effective = resolveRecordPath(harness, path);
  const shots = stepOf(harness, effective, o)?.shots;
  if (!shots) return null;
  if ("file" in shots) return o.k === 0 ? file(shots.file) : null;
  if ("files" in shots) return shots.files[o.k] ? file(shots.files[o.k]!) : null;
  if ("grokAt" in shots) {
    const grokSlice = readGrokLiveForward(effective, grokLiveRanges(effective), shots.grokAt, IMAGE_LINE_BYTES);
    if (!grokSlice?.length) return null;
    const startRange = grokSlice[0]!.range;
    const imgs: GrokImageRef[] = [];
    for (const l of grokSlice) {
      if (l.range !== startRange) break;
      const u = obj(obj(l.value.params).update);
      const k = str(u.sessionUpdate);
      if (!shots.callId) {
        if (l.at !== shots.grokAt) break;
        if (k === "tool_call_update") for (const blk of grokContentBlocks(u.content)) grokExtractImagesFromBlock(blk, imgs);
        break;
      }
      if (k === "turn_completed" || (k === "tool_call" && str(u.toolCallId) === shots.callId)) break;
      if (k !== "tool_call_update" || str(u.toolCallId) !== shots.callId) continue;
      for (const blk of grokContentBlocks(u.content)) grokExtractImagesFromBlock(blk, imgs);
    }
    const hit = imgs[o.k];
    if (!hit) return null;
    return hit.kind === "base64" ? decoded(hit.type, hit.data) : file(hit.path);
  }
  const line = readLines(effective, shots.at, Math.min(fileRev(effective).size, shots.at + IMAGE_LINE_BYTES)).lines.find((l) => l.at === shots.at)?.value;
  const result = line && parts(line).find((p) => p.type === "tool_result" && str(p.tool_use_id) === shots.id);
  const picture = (Array.isArray(result?.content) ? result.content.map(obj) : []).filter((p) => p.type === "image")[o.k];
  const source = obj(picture?.source);
  return source.type === "base64" && str(source.data) ? decoded(str(source.media_type), str(source.data)) : null;
}

/** The type a file is served as, by its name: null for a name that is not a picture's (or not a whole path). */
export function pictureType(file: string): string | null {
  return (file.startsWith("/") && IMAGE_TYPES[file.split(".").pop()?.toLowerCase() ?? ""]) || null;
}

/** A picture file on this Mac, by its name a picture and no larger than is shown. */
export function pictureFile(file: string): RecordImage | null {
  const type = pictureType(file);
  if (!type) return null;
  try {
    const st = statSync(file);
    if (!st.isFile() || st.size > IMAGE_BYTES) return null;
    const fd = openSync(file, "r");
    try { const data = Buffer.alloc(st.size); readSync(fd, data, 0, st.size, 0); return { type, data }; } finally { closeSync(fd); }
  } catch { return null; }
}

function decoded(type: string, base64: string): RecordImage | null {
  const kind = type.toLowerCase() === "image/jpg" ? "image/jpeg" : type.toLowerCase();
  if (!SERVED.has(kind) || base64.length > IMAGE_BYTES * 1.4) return null;
  const data = Buffer.from(base64, "base64");
  return data.length && data.length <= IMAGE_BYTES ? { type: kind, data } : null;
}

// ---------------------------------------------------------------------------------------------------------------------
// agents whose record is read coarsely (OpenCode, pi, an older Codex rollout): words, and one line per tool
// ---------------------------------------------------------------------------------------------------------------------

function coarseKind(tool: string): StepKind {
  const t = tool.toLowerCase();
  if (/^(read|read_file|view|cat|view_file|view_file_outline|view_code_item|read_terminal)$/.test(t)) return "read";
  if (/^(grep|glob|search|find|rg|grep_search|find_by_name)$/.test(t)) return "search";
  if (/^(ls|list|list_dir)$/.test(t)) return "list";
  if (/^(bash|shell|exec|run|local_shell|run_command)$/.test(t)) return "run";
  if (/^(edit|edit_file|multiedit|patch|apply_patch|replace_file_content|multi_replace_file_content)$/.test(t)) return "edit";
  if (/^(write|write_file|write_to_file)$/.test(t)) return "write";
  if (/^(webfetch|websearch|web_search|fetch|search_web|read_url_content)$/.test(t)) return "web";
  if (/^(task|agent|invoke_subagent|browser_subagent)$/.test(t)) return "agent";
  if (/^(todowrite|todoread|update_plan|update_steps|task_boundary)$/.test(t)) return "todo";
  return "tool";
}

export function recordFromMessages(messages: readonly SessionMessage[], rev: string): SessionRecord {
  const b = new Builder();
  // Named by where each stands in its session when that is known (`at`), so an item is the same item at the next
  // read: named by its place in what was read, every item of a long session changed its name with each new message,
  // and a screen drew the whole record afresh (2026-10-13, user: opencode的简略主题有的时候对话框会抽搐).
  messages.forEach((m, n) => {
    const i = m.at ?? n;
    if (m.role === "user") b.user(i, m.ts, m.text);
    else if (m.role === "assistant") b.answer(i, m.ts, m.text);
    else if (m.role === "note") b.note(i, m.ts, m.text);
    else {
      const kind = coarseKind(m.tool ?? "");
      // A command keeps all its lines: opened, it is the whole script, not its first line (user #918). These agents'
      // steps are not read again whole (`readStep` is Claude Code's and Codex's), so what is here is what is shown.
      const text = kind === "run" ? m.text.replace(/\r\n?/g, "\n").trim() : firstLine(m.text);
      b.step(i, m.ts, { kind, text, ...(kind === "tool" && m.tool ? { tool: m.tool } : {}) });
    }
  });
  const names = ids(b.items);
  return { items: b.items.map((it, i) => shown(it, `m${names[i]!}`)), more: false, cursor: 0, rev, plan: [], usage: null, mode: null };
}

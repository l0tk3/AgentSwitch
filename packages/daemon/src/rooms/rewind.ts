/** Taking a member back to before a room's message (user #288, #290, #293): its conversation goes on from the moment
 *  before it was given a message, or before it sent one, as Claude Code's own rewind (Esc Esc) does — but without
 *  touching its screen. Claude Code has no switch for that in a running terminal, so its record is copied up to that
 *  moment as a new session, and the terminal goes on with that one (the old record is deleted once it does,
 *  user #921: api/roomRewind.ts).
 *
 *  Everything here reads and makes lines of a Claude Code record (`~/.claude/projects/<dir>/<id>.jsonl`); nothing
 *  here starts or stops a terminal (api/roomRewind.ts does). */

import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, join } from "node:path";
import { isProgramNote, isProgramTagged, isProgramTurn, pastAllWrapping } from "../util/programWords.js";
import { appendLine, readLines, writeLines } from "../util/lines.js";

type Json = Record<string, unknown>;
const obj = (v: unknown): Json => (v && typeof v === "object" && !Array.isArray(v) ? v as Json : {});
const str = (v: unknown): string => (typeof v === "string" ? v : "");
const parse = (line: string): Json | null => { try { const v = JSON.parse(line) as unknown; return v && typeof v === "object" && !Array.isArray(v) ? v as Json : null; } catch { return null; } };

/** A message's envelope as a room gives it (delivery.ts): `[Room <name> · #<seq>]`. */
export const envelope = (room: string, seq: number): string => `[Room ${room} · #${seq}]`;
const escape = (s: string): string => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const envelopes = (room: string): RegExp => new RegExp(`\\[Room ${escape(room)} · #(\\d+)\\]`, "g");

/** The room's message a line hands: the one its delivery opens with (delivery.ts `envelope`: `[Room <name> · #<seq>]`
 *  first, with its sender on the next line), once what it may come wrapped in is put aside — the agent's own words for
 *  an Esc (戳一下 types it in after one), a paste's wrapper, a notification's tag (delivery.ts `userTyped`). One
 *  anywhere further on, in a message's words or under what the user typed, is not (review #2294, #2300). */
const HEADER = /^\[Room (.+?) · #(\d+)\]\nFrom: @/;
export function delivered(text: string): { readonly room: string; readonly seq: number } | null {
  const m = HEADER.exec(pastAllWrapping(text));
  return m ? { room: m[1]!, seq: Number(m[2]) } : null;
}

/** What a hook said, as Claude Code keeps its output: the words it added (`additionalContext`, Codex's `reason`) out of
 *  its JSON, else as it printed it. */
function hookSaid(stdout: string): string {
  const v = parse(stdout.trim());
  if (!v) return stdout;
  const out = obj(v.hookSpecificOutput);
  return str(out.additionalContext) || str(v.reason) || stdout;
}
const deliveredOf = (text: string | null, room: string): number | null => { const d = text === null ? null : delivered(text); return d && d.room === room ? d.seq : null; };

/** What a line hands the agent: a prompt (typed, a hook's notification, 戳一下), a hook's added context, or the
 *  queue a prompt waits in. Not a tool's result (a command may print a record), not the agent's own words. */
function handed(e: Json): string | null {
  if (e.isSidechain === true) return null;
  if (e.type === "user") {
    const c = obj(e.message).content;
    if (typeof c === "string") return c;
    if (!Array.isArray(c)) return null;
    if (c.some((p) => obj(p).type === "tool_result")) return null;
    return c.map((p) => (obj(p).type === "text" ? str(obj(p).text) : "")).join("\n");
  }
  if (e.type === "attachment") {
    const a = obj(e.attachment);
    if (a.type === "hook_additional_context") return Array.isArray(a.content) ? a.content.map(str).join("\n") : str(a.content);
    if (a.type === "hook_success") return [hookSaid(str(a.stdout)), str(a.content)].filter(Boolean).join("\n");
    return null;
  }
  if (e.type === "queue-operation") return str(e.content);
  return null;
}

/** A line of the agent's turn proper (what the conversation is made of), not bookkeeping beside it. */
const conversational = (e: Json): boolean => e.type === "user" || e.type === "assistant" || e.type === "attachment" || e.type === "system";

export type Cut = {
  /** The first line that goes. */
  readonly line: number;
  /** The messages of the room the lines that go handed the agent (they are given again, but for those left out). */
  readonly handed: readonly number[];
  /** When the first line that goes was written (ms), when it says. */
  readonly at: number | null;
  /** The messages the first line that goes handed it (what a refused reply answered). */
  readonly first: readonly number[];
  /** It had them by reading the room itself (room_read), not handed. */
  readonly read?: true;
  /** Read so: the line its latest read of the room gave it back, in that stretch (which room it answers, when it was
   *  handed none: review #2307). */
  readonly lastRead?: number;
};

function cutAt(lines: readonly string[], line: number, room: string): Cut {
  const seqs = new Set<number>();
  let at: number | null = null;
  for (let i = line; i < lines.length; i++) {
    const e = parse(lines[i]!);
    if (!e) continue;
    if (at === null && typeof e.timestamp === "string") { const t = Date.parse(e.timestamp); if (Number.isFinite(t)) at = t; }
    const seq = deliveredOf(handed(e), room);
    if (seq !== null) seqs.add(seq);
  }
  const head = parse(lines[line] ?? "");
  const said = head ? deliveredOf(handed(head), room) : null;
  const first = said === null ? [] : [said];
  return { line, handed: [...seqs].sort((a, b) => a - b), at, first };
}

/** Before the agent was first handed message `seq` of room `room`; null when its record never had it (it read it with
 *  room_read, or it is another agent's record). */
export function cutBeforeHanded(lines: readonly string[], room: string, seq: number): Cut | null {
  const mark = envelope(room, seq);
  for (let i = 0; i < lines.length; i++) {
    if (!lines[i]!.includes(mark)) continue;
    const e = parse(lines[i]!);
    if (e && handed(e)?.includes(mark)) return cutAt(lines, i, room);
  }
  return null;
}

/** Before the agent sent message `seq` of room `room` (its room_post): from the reply that made the call, so the
 *  record never ends in a call without its answer. Null when its record has no such call. */
export function cutBeforeSent(lines: readonly string[], room: string, seq: number): Cut | null {
  const said = `#${seq} sent in "${room}"`;
  let call: string | null = null;
  const raw = JSON.stringify(said).slice(1, -1);
  for (const line of lines) {
    if (!line.includes(raw)) continue;
    const e = parse(line);
    const r = e ? results(e).find((x) => x.text.includes(said)) : undefined;
    if (r) { call = r.id; break; }
  }
  return call ? cutBeforeCall(lines, room, call) : null;
}

/** The tool results a line hands back, by their call's id. */
function results(e: Json): { readonly id: string; readonly text: string }[] {
  const c = obj(e.message).content;
  if (e.type !== "user" || !Array.isArray(c)) return [];
  return c.map(obj).filter((p) => p.type === "tool_result").map((p) => ({
    id: str(p.tool_use_id),
    text: typeof p.content === "string" ? p.content : Array.isArray(p.content) ? p.content.map((x) => str(obj(x).text)).join("\n") : "",
  }));
}

/** From the reply that made call `call`: one reply is written as several lines (its text, each call), each with the
 *  same message id — from its first. */
function cutBeforeCall(lines: readonly string[], room: string, call: string): Cut | null {
  for (let i = 0; i < lines.length; i++) {
    if (!lines[i]!.includes(call)) continue;
    const e = parse(lines[i]!);
    const c = obj(e?.message).content;
    if (e?.type !== "assistant" || !Array.isArray(c) || !c.some((p) => obj(p).type === "tool_use" && obj(p).id === call)) continue;
    const id = str(obj(e.message).id);
    let first = i;
    for (let j = i - 1; j >= 0 && id; j--) {
      const p = parse(lines[j]!);
      if (!p || !conversational(p)) continue;
      if (p.type === "assistant" && str(obj(p.message).id) === id) first = j; else break;
    }
    return cutAt(lines, first, room);
  }
  return null;
}

/** The agent's room_read calls (any MCP server's name for the tool), with what they asked. */
function readCalls(lines: readonly string[]): Map<string, Json> {
  const calls = new Map<string, Json>();
  for (const line of lines) {
    if (!line.includes("room_read")) continue;
    const e = parse(line);
    const c = obj(e?.message).content;
    if (e?.type !== "assistant" || e.isSidechain === true || !Array.isArray(c)) continue;
    for (const p of c.map(obj)) if (p.type === "tool_use" && /(^|__)room_read$/.test(str(p.name))) calls.set(str(p.id), obj(p.input));
  }
  return calls;
}

/** The messages of room `room` a line gives back from a room_read of the agent's own: a message whole, or a line of
 *  an index (`#<seq> <time> @from…` at a line's start). One of another room it asked for by name or by id (`id`, this
 *  room's: a message read whole by it says no room's name; review #2296) is not this room's. */
function readIn(e: Json, room: string, calls: ReadonlyMap<string, Json>, id?: string): { readonly call: string; readonly seqs: number[] } | null {
  if (e.isSidechain === true) return null;
  for (const r of results(e)) {
    const input = calls.get(r.id);
    if (!input) continue;
    const named = str(input.room).trim().toLowerCase();
    const head = /^(?:Room )?"([^"\n]+)"/.exec(r.text)?.[1] ?? /^Nothing new in "([^"\n]+)"/.exec(r.text)?.[1];
    if ((head && head !== room) || (!head && named && named !== room.toLowerCase() && named !== id?.toLowerCase())) continue;
    const seqs = [...new Set([...r.text.matchAll(/(?:^|\n)#(\d+) \d/g)].map((m) => Number(m[1])))];
    if (seqs.length) return { call: r.id, seqs };
  }
  return null;
}

/** Before the agent read message `seq` of room `room` itself, with room_read (user #390: one not named in it read it,
 *  and its recall left that one as it was): from the reply that made the call. Null when it never did. */
export function cutBeforeRead(lines: readonly string[], room: string, seq: number, id?: string): Cut | null {
  const calls = readCalls(lines);
  if (!calls.size) return null;
  for (const line of lines) {
    if (!line.includes(`#${seq} `)) continue;
    const e = parse(line);
    const r = e ? readIn(e, room, calls, id) : null;
    if (r?.seqs.includes(seq)) { const cut = cutBeforeCall(lines, room, r.call); return cut && { ...cut, first: [seq], read: true }; }
  }
  return null;
}

/** The agent's last reply was refused on Claude's usage policy (its "safeguard": `stop_reason: refusal`, or the API
 *  error it shows for one — "…usage policy…" before, "…'s safeguards flagged this message (…/legal/aup)" since
 *  Claude Code 2.1.33x, user #481). */
const REFUSAL = /usage polic|safeguards? (?:flagged|stopped)|anthropic\.com\/legal\/aup/i;
export function refusedLast(lines: readonly string[]): { readonly line: number; readonly uuid: string } | null {
  for (let i = lines.length - 1; i >= 0; i--) {
    const e = parse(lines[i]!);
    if (!e || e.type !== "assistant" || e.isSidechain === true) continue;
    const m = obj(e.message);
    const text = Array.isArray(m.content) ? m.content.map((p) => str(obj(p).text)).join("\n") : "";
    const refused = m.stop_reason === "refusal" || (e.isApiErrorMessage === true && REFUSAL.test(text));
    return refused ? { line: i, uuid: str(e.uuid) } : null;
  }
  return null;
}

/** Before the room's message the refused reply was an answer to: the last one handed it before that reply, in the
 *  same stretch of work (a prompt the user typed in between makes it the user's, not the room's; another room's
 *  message handed after this one's, that room's). `id`: the room's, as a room_read may name it. */
export function cutBeforeRefused(lines: readonly string[], room: string, refused: number, id?: string): Cut | null {
  // What it read of the room itself in that stretch, the earliest of it (user #390: one that read the room, said
  // nothing and was refused was left as it was).
  const calls = readCalls(lines);
  let read: { readonly call: string; readonly seqs: number[] } | null = null;
  let lastRead = -1;
  const fromRead = (): Cut | null => {
    if (!read) return null;
    const cut = cutBeforeCall(lines, room, read.call);
    return cut && { ...cut, first: read.seqs, read: true, lastRead };
  };
  for (let i = refused - 1; i >= 0; i--) {
    const e = parse(lines[i]!);
    if (!e) continue;
    const text = handed(e);
    if (text === null) {
      const r = calls.size ? readIn(e, room, calls, id) : null;
      if (r) { read = r; if (lastRead < 0) lastRead = i; }
      continue;
    }
    const d = delivered(text);
    if (d?.room === room) {
      // The first line that handed the same message (the queue, the hook's answer, the prompt are written one after another).
      let first = i;
      for (let j = i - 1; j >= 0; j--) {
        const p = parse(lines[j]!);
        if (p && deliveredOf(handed(p), room) === d.seq) first = j;
        else if (p && conversational(p)) break;
      }
      return cutAt(lines, first, room);
    }
    // Another room's message handed after this one's last: the reply answered that room, not this one (a member
    // sitting in two; it goes back in that room's turn).
    if (d) return fromRead();
    // What Claude Code says itself (its retry after a safeguard's stop, "continuing once with that noted"; a
    // notification, a reminder it opens with) is not a prompt the user typed; one that only names a room's message, or
    // has such a tag in its words, is (review #2312).
    if (e.type === "user" && e.isMeta !== true && !isProgramTagged(text)) return fromRead();
  }
  return fromRead();
}

/** The record cut: the lines before `cut`, as session `id` — each line's `sessionId` says so, and what names the
 *  newest prompt (Claude Code goes on from what it names) is left out, as is the queue the last line left behind. */
export function cutRecord(lines: readonly string[], cut: number, id: string): string[] {
  const kept: string[] = [];
  for (const line of lines.slice(0, cut)) {
    const e = parse(line);
    if (!e) continue;
    if (e.type === "last-prompt") continue;
    kept.push(JSON.stringify("sessionId" in e ? { ...e, sessionId: id } : e));
  }
  while (kept.length && parse(kept[kept.length - 1]!)?.type === "queue-operation") kept.pop();
  return kept;
}

/** Its lines, read a line at a time: a record can be larger than one string can be (user #903). */
export function readRecord(path: string, chunk?: number): string[] {
  return readLines(path, chunk);
}

/** Writes the cut record beside the old one as a new session; its id. */
export function writeCut(path: string, lines: readonly string[], cut: number): { readonly id: string; readonly path: string } {
  const id = randomUUID();
  const next = join(dirname(path), `${id}.jsonl`);
  writeLines(next, cutRecord(lines, cut, id), { mode: 0o600 });
  return { id, path: next };
}

// ---- the files (退代码: only when the user asks, user #290)

export type FileBack = {
  readonly path: string;
  /** `restore`: written back as it was; `remove`: it was made after that moment. */
  readonly action: "restore" | "remove";
  /** Changed since by someone else (another member, a command, the user): it is not touched unless asked. */
  readonly changed: boolean;
  /** Its content before that moment is not in the record (too large to be kept): it can not be put back. */
  readonly unknown?: true;
};

type FilePlan = FileBack & { readonly before: string | null; readonly after: string | null };

/** What the agent's own edits after line `cut` did to files (Write, Edit; not what its commands did): for each file,
 *  how it was before the first and how it should be after the last. */
function filePlans(lines: readonly string[], cut: number): FilePlan[] {
  const firsts = new Map<string, { before: string | null; unknown: boolean }>();
  const lasts = new Map<string, string | null>();
  for (const line of lines.slice(cut)) {
    if (!line.includes("\"filePath\"")) continue;
    const e = parse(line);
    if (!e || e.type !== "user" || e.isSidechain === true) continue;
    const r = obj(e.toolUseResult);
    const path = str(r.filePath);
    if (!path || !isAbsolute(path)) continue;
    const original = typeof r.originalFile === "string" ? r.originalFile : null;
    let after: string | null | undefined;
    if (r.type === "create" || r.type === "update") after = str(r.content);
    else if (typeof r.oldString === "string" && typeof r.newString === "string" && original !== null) after = r.replaceAll === true ? original.split(r.oldString).join(r.newString) : original.replace(r.oldString, () => str(r.newString));
    if (after === undefined) continue;
    if (!firsts.has(path)) firsts.set(path, { before: r.type === "create" ? null : original, unknown: r.type !== "create" && original === null });
    lasts.set(path, after);
  }
  return [...firsts].map(([path, first]) => {
    const after = lasts.get(path) ?? null;
    return { path, action: first.before === null && !first.unknown ? "remove" : "restore", changed: !holds(path, after), ...(first.unknown ? { unknown: true as const } : {}), before: first.before, after };
  });
}

/** Whether the file at `path` is `text` (null: it is not there), compared as bytes: a file can be too large for a
 *  string. */
function holds(path: string, text: string | null): boolean {
  if (!existsSync(path)) return text === null;
  if (text === null) return false;
  try { return statSync(path).size === Buffer.byteLength(text) && readFileSync(path).equals(Buffer.from(text)); } catch { return false; }
}

/** What putting the files back would do (shown before it is done). */
export function filesBack(lines: readonly string[], cut: number): FileBack[] {
  return filePlans(lines, cut).map(({ before: _b, after: _a, ...f }) => f);
}

/** Puts the files back; `force`: also those changed since. The ones put back. */
export function putFilesBack(lines: readonly string[], cut: number, force = false): string[] {
  const done: string[] = [];
  for (const f of filePlans(lines, cut)) {
    if (f.unknown || (f.changed && !force)) continue;
    if (f.action === "remove") { if (existsSync(f.path)) rmSync(f.path); }
    else writeFileSync(f.path, f.before ?? "");
    done.push(f.path);
  }
  return done;
}

// ---- Codex (user #296: 所有agent都加上支持): `rollout-<time>-<id>.jsonl`, lines `{timestamp, type, payload}`. The cut is
// copied as a new thread, as Claude Code's is: Codex finds a rollout by its id in the file's name.

/** The room's messages named by their envelopes in `texts`. */
export const seqsOf = (texts: readonly string[], room: string): number[] => {
  const seqs = new Set<number>();
  for (const t of texts) for (const m of t.matchAll(envelopes(room))) seqs.add(Number(m[1]));
  return [...seqs].sort((a, b) => a - b);
};

/** What a Codex line hands the agent: a message to it (not its own, not a tool's output), as the record or its events
 *  say it. */
function codexHanded(e: Json): string | null {
  const p = obj(e.payload);
  if (e.type === "response_item") return p.type === "message" && p.role !== "assistant" ? JSON.stringify(p.content ?? "") : null;
  if (e.type === "event_msg") {
    if (p.type === "user_message") return str(p.message) || JSON.stringify(p);
    if (p.type === "item_completed" && obj(p.item).type === "UserMessage") return JSON.stringify(obj(p.item).content ?? "");
  }
  return null;
}

/** JSON keeps the envelope's words as they are but for quotes and line breaks: matched in what a line holds. */
const said = (s: string): string => JSON.stringify(s).slice(1, -1);

function codexCutAt(lines: readonly string[], line: number, room: string): Cut {
  const texts: string[] = [];
  let at: number | null = null;
  for (let i = line; i < lines.length; i++) {
    const e = parse(lines[i]!);
    if (!e) continue;
    if (at === null && typeof e.timestamp === "string") { const t = Date.parse(e.timestamp); if (Number.isFinite(t)) at = t; }
    const t = codexHanded(e);
    if (t) texts.push(t.replace(/\\n/g, "\n"));
  }
  const first = seqsOf(texts.filter((t) => envelopes(room).test(t)).slice(0, 1), room);
  return { line, handed: seqsOf(texts, room), at, first };
}

/** A turn's opening lines (its settings, the state of the world it starts in) go with what starts it. */
function codexTurnStart(lines: readonly string[], i: number): number {
  let first = i;
  for (let j = i - 1; j >= 0; j--) {
    const e = parse(lines[j]!);
    if (!e) continue;
    const t = str(obj(e.payload).type);
    if (e.type === "turn_context" || e.type === "world_state" || (e.type === "event_msg" && (t === "task_started" || t === "thread_settings_applied"))) first = j;
    else break;
  }
  return first;
}

export function codexCutBeforeHanded(lines: readonly string[], room: string, seq: number): Cut | null {
  const mark = said(envelope(room, seq));
  for (let i = 0; i < lines.length; i++) {
    if (!lines[i]!.includes(mark)) continue;
    const e = parse(lines[i]!);
    if (e && codexHanded(e)?.includes(mark)) return codexCutAt(lines, codexTurnStart(lines, i), room);
  }
  return null;
}

/** Before the call in which it sent `seq` (Codex calls the room's tools itself, or from a script it runs: the call
 *  that was at work when the post was made), and the thinking that led to it. */
export function codexCutBeforeSent(lines: readonly string[], room: string, seq: number): Cut | null {
  const mark = said(said(`#${seq} sent in "${room}"`));
  const plain = said(`#${seq} sent in "${room}"`);
  let found = -1;
  for (let i = 0; i < lines.length; i++) {
    if (!lines[i]!.includes(plain) && !lines[i]!.includes(mark)) continue;
    const e = parse(lines[i]!);
    const p = obj(e?.payload);
    if (e && !(e.type === "response_item" && p.type === "message")) { found = i; break; }
  }
  if (found < 0) return null;
  for (let i = found; i >= 0; i--) {
    const e = parse(lines[i]!);
    const t = str(obj(e?.payload).type);
    if (e?.type !== "response_item" || (t !== "function_call" && t !== "custom_tool_call" && t !== "local_shell_call")) continue;
    let first = i;
    for (let j = i - 1; j >= 0; j--) {
      const p = parse(lines[j]!);
      if (!p) continue;
      const pt = str(obj(p.payload).type);
      if (p.type === "response_item" ? pt === "reasoning" : p.type === "token_usage_record" || (p.type === "event_msg" && (pt === "token_count" || pt === "agent_reasoning" || (pt === "item_completed" && obj(obj(p.payload).item).type === "Reasoning")))) first = j;
      else break;
    }
    return codexCutAt(lines, first, room);
  }
  return null;
}

/** Writes the cut beside the others of the day as a new thread: every mention of the old id is the new one's. */
export function writeCodexCut(path: string, lines: readonly string[], cut: number, now = new Date()): { readonly id: string; readonly path: string } {
  const old = /([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$/i.exec(path)?.[1];
  const at = path.lastIndexOf("/sessions/");
  if (!old || at < 0) throw new Error("not a Codex rollout");
  const id = randomUUID();
  const pad = (n: number) => String(n).padStart(2, "0");
  const day = join(path.slice(0, at), "sessions", String(now.getFullYear()), pad(now.getMonth() + 1), pad(now.getDate()));
  mkdirSync(day, { recursive: true, mode: 0o700 });
  const stamp = `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}T${pad(now.getHours())}-${pad(now.getMinutes())}-${pad(now.getSeconds())}`;
  const next = join(day, `rollout-${stamp}-${id}.jsonl`);
  const kept = lines.slice(0, cut).map((l) => l.split(old).join(id));
  // A turn started and nothing in it any more: it goes too.
  while (kept.length) { const e = parse(kept[kept.length - 1]!); if (e?.type === "event_msg" && obj(e.payload).type === "task_started") kept.pop(); else break; }
  writeLines(next, kept, { mode: 0o600 });
  return { id, path: next };
}

// ---- pi: `<time>_<id>.jsonl`, a tree of entries (`id`, `parentId`); the last one written is where it is. Taken back
// as its own /tree does: an entry whose parent is the one before the cut, so the session and its id stay, and what
// was there stays on a branch of its own.

export type PiCut = Cut & { readonly parent: string | null; readonly leaf: string | null };

function piPath(lines: readonly string[]): Json[] {
  const entries = lines.map(parse).filter((e): e is Json => !!e && e.type !== "session" && typeof e.id === "string");
  const byId = new Map(entries.map((e) => [str(e.id), e]));
  const path: Json[] = [];
  for (let at: Json | undefined = entries[entries.length - 1]; at; at = typeof at.parentId === "string" ? byId.get(at.parentId) : undefined) path.push(at);
  return path.reverse();
}

function piText(e: Json): string {
  const c = e.type === "custom_message" ? e.content : obj(e.message).content;
  return typeof c === "string" ? c : Array.isArray(c) ? c.map((p) => (typeof p === "string" ? p : str(obj(p).text))).join("\n") : "";
}

function piHanded(e: Json): string | null {
  if (e.type === "custom_message") return piText(e);
  if (e.type === "message" && obj(e.message).role === "user") return piText(e);
  return null;
}

function piCutAt(path: readonly Json[], i: number, room: string): PiCut {
  const target = path[i]!;
  const texts = path.slice(i).map(piHanded).filter((t): t is string => t !== null);
  const t = Date.parse(str(target.timestamp));
  return { line: i, handed: seqsOf(texts, room), at: Number.isFinite(t) ? t : null, first: seqsOf([piHanded(target) ?? ""], room), parent: typeof target.parentId === "string" ? target.parentId : null, leaf: str(path[path.length - 1]?.id) || null };
}

export function piCutBeforeHanded(lines: readonly string[], room: string, seq: number): PiCut | null {
  const path = piPath(lines), mark = envelope(room, seq);
  const i = path.findIndex((e) => piHanded(e)?.includes(mark));
  return i < 0 ? null : piCutAt(path, i, room);
}

export function piCutBeforeSent(lines: readonly string[], room: string, seq: number): PiCut | null {
  const path = piPath(lines), mark = `#${seq} sent in "${room}"`;
  const result = path.find((e) => e.type === "message" && obj(e.message).role === "toolResult" && piText(e).includes(mark));
  const call = str(obj(result?.message).toolCallId);
  if (!call) return null;
  const i = path.findIndex((e) => e.type === "message" && obj(e.message).role === "assistant" && Array.isArray(obj(e.message).content) && (obj(e.message).content as unknown[]).some((p) => obj(p).type === "toolCall" && obj(p).id === call));
  return i < 0 ? null : piCutAt(path, i, room);
}

/** Appends the entry that takes the session back (an empty branch summary: no words for the model). */
export function appendPiBranch(path: string, cut: PiCut, now = new Date()): void {
  const id = randomUUID().replace(/-/g, "").slice(0, 8);
  const entry = { type: "branch_summary", id, parentId: cut.parent, timestamp: now.toISOString(), fromId: cut.leaf ?? "root", summary: "" };
  appendLine(path, JSON.stringify(entry));
}

// ---- the records taken back from (user #921): once a member goes on in the cut, the record it was cut from is deleted.
// Those left before that are known by what a cut does: two records of the same member that begin the same, the older
// going another way exactly where a room's message was handed to it or sent by it.

/** Whether `old` (session `oldId`) is a record a member was taken back from, `now` (session `nowId`) going on from a
 *  cut of it (or of a cut of it): `now` begins as `old` does, and `old` goes another way at a message of one of
 *  `rooms` (handed to it, or one it sent). */
export function cutFrom(old: readonly string[], now: readonly string[], agent: "claude-code" | "codex", oldId: string, nowId: string, rooms: readonly string[]): boolean {
  if (oldId === nowId || !rooms.length) return false;
  type Key = { readonly key: string; readonly at: number };
  const keys = (lines: readonly string[], mine: boolean): Key[] => {
    const out: Key[] = [];
    lines.forEach((line, at) => {
      if (agent === "codex") { out.push({ key: mine ? line.split(oldId).join(nowId) : line, at }); return; }
      if (!line.includes("\"uuid\"")) return;
      const e = parse(line);
      if (e && typeof e.uuid === "string" && e.type !== "last-prompt") out.push({ key: e.uuid, at });
    });
    return out;
  };
  const a = keys(old, true), b = keys(now, false);
  let k = 0;
  while (k < a.length && k < b.length && a[k]!.key === b[k]!.key) k++;
  if (k === 0 || k >= a.length) return false;
  // Where it was cut: before the line that handed it a room's message (Codex's from its turn's start, a few lines
  // before), or before the reply whose call sent one (the call's result a few lines on).
  const split = a[k]!.at, near = 8;
  const marks = rooms.map((r) => `[Room ${r} · #`);
  const sent = new RegExp(`#\\d+ sent in \\\\*"(?:${rooms.map(escape).join("|")})\\\\*"`);
  for (let i = a[k - 1]!.at + 1; i <= Math.min(old.length - 1, split + (agent === "codex" ? near : 0)); i++) if (marks.some((m) => old[i]!.includes(m))) return true;
  for (let i = split; i < Math.min(old.length, split + near); i++) if (sent.test(old[i]!)) return true;
  return false;
}

// ---- a terminal taken back from its own page (user #395, #397): to before any of what it was given — what the user
// typed, a room's message (a hook's, the Stop hook's, 戳一下's) — whatever its agent.

/** A point a conversation can be taken back to: before this was given it. `id`: where it is (a record's line, pi's
 *  entry, OpenCode's message). `room`/`seqs`: a room's message, by the room's name. */
export type RewindPoint = { readonly id: string; readonly kind: "you" | "room"; readonly text: string; readonly at: number | null; readonly room?: string; readonly seqs?: readonly number[] };

const ANY_ENVELOPE = /\[Room (.+?) · #(\d+)\]/g;
const POINT_TEXT = 240;

const clip = (s: string): string => { const t = [...s.replace(/\s+/g, " ").trim()]; return t.length > POINT_TEXT ? `${t.slice(0, POINT_TEXT).join("")}…` : t.join(""); };

/** What a thing given to the agent is as a point, or null when it is none (the program's own notes, a command's
 *  output, a reminder). */
export function pointOf(id: string, text: string, at: number | null): RewindPoint | null {
  const found = [...text.matchAll(ANY_ENVELOPE)];
  if (found.length) {
    const room = found[found.length - 1]![1]!;
    const seqs = [...new Set(found.filter((m) => m[1] === room).map((m) => Number(m[2])))];
    // The last message's words: after its envelope's head, up to the delivery's own note.
    const last = found[found.length - 1]!;
    const body = text.slice(last.index! + last[0].length).split("\n\n").slice(1).join("\n\n").split("\n\n---\n\n")[0] ?? "";
    return { id, kind: "room", room, seqs, text: clip(body), at };
  }
  const t = text.trim();
  if (!t || t.startsWith("<") || isProgramNote(t) || isProgramTurn(t)) return null;
  return { id, kind: "you", text: clip(t), at };
}

const timeOf = (e: Json): number | null => { const t = Date.parse(str(e.timestamp)); return Number.isFinite(t) ? t : null; };
const keyOf = (p: RewindPoint): string => (p.kind === "room" ? `${p.room}#${p.seqs!.join(",")}` : `you:${p.text}`);

/** Claude Code's points: each prompt, hook's words or room's message it was given, once (the queue a prompt waited in
 *  is not one: the prompt is). Never the first: before it there is nothing to go on with. */
export function claudePoints(lines: readonly string[]): RewindPoint[] {
  const out: RewindPoint[] = [];
  let last: string | null = null;
  for (let i = 0; i < lines.length; i++) {
    const e = parse(lines[i]!);
    if (!e || e.isSidechain === true || e.type === "queue-operation") continue;
    if (e.type === "assistant") { last = null; continue; }
    const text = handed(e) ?? (e.type === "attachment" && obj(e.attachment).type === "hook_blocking_error" ? JSON.stringify(e.attachment) : null);
    if (text === null) continue;
    const p = pointOf(String(i), text, timeOf(e));
    if (!p || (e.isMeta === true && p.kind === "you")) continue;
    if (keyOf(p) === last) continue;
    last = keyOf(p);
    out.push(p);
  }
  return out.slice(1);
}

/** Codex's: what each turn was started with, and a room's message handed it in the middle of one. From the turn's
 *  start (its settings go with it). */
export function codexPoints(lines: readonly string[]): RewindPoint[] {
  const out: RewindPoint[] = [];
  let last: string | null = null;
  for (let i = 0; i < lines.length; i++) {
    const e = parse(lines[i]!);
    if (!e) continue;
    const p = obj(e.payload);
    if (e.type === "response_item" && (p.role === "assistant" || p.type === "function_call" || p.type === "custom_tool_call")) { last = null; continue; }
    let text: string | null = null;
    if (e.type === "event_msg" && p.type === "user_message") text = str(p.message);
    else if (e.type === "response_item" && p.type === "message" && p.role !== "assistant") {
      const t = Array.isArray(p.content) ? p.content.map((c) => str(obj(c).text)).join("\n") : str(p.content);
      if (p.role === "user" || ANY_ENVELOPE.test(t)) text = t;
      ANY_ENVELOPE.lastIndex = 0;
    }
    if (text === null) continue;
    const point = pointOf(String(codexTurnStart(lines, i)), text, timeOf(e));
    if (!point || keyOf(point) === last) continue;
    last = keyOf(point);
    out.push(point);
  }
  return out.slice(1);
}

/** pi's, along the branch it is on now: by entry. */
export function piPoints(lines: readonly string[]): RewindPoint[] {
  const out: RewindPoint[] = [];
  for (const e of piPath(lines)) {
    const t = piHanded(e);
    const p = t === null ? null : pointOf(str(e.id), t, timeOf(e));
    if (p) out.push(p);
  }
  return out.slice(1);
}

/** OpenCode's, from its server's messages: by message. */
export function opencodePoints(messages: readonly Json[]): RewindPoint[] {
  const out: RewindPoint[] = [];
  for (const m of messages) {
    if (m.type !== "user") continue;
    const created = Number(obj(m.time).created);
    const p = pointOf(str(m.id), str(m.text), Number.isFinite(created) ? created : null);
    if (p) out.push(p);
  }
  return out.slice(1);
}

/** Codex's cut at a point (its turn's start), as for a room's message. */
export function codexCutAtPoint(lines: readonly string[], line: number, room: string): Cut { return codexCutAt(lines, line, room); }
/** Claude Code's. */
export function cutAtPoint(lines: readonly string[], line: number, room: string): Cut { return cutAt(lines, line, room); }
/** pi's, by entry id; null when that entry is not on its branch. */
export function piCutAtPoint(lines: readonly string[], id: string, room: string): PiCut | null {
  const path = piPath(lines);
  const i = path.findIndex((e) => str(e.id) === id);
  return i < 0 ? null : piCutAt(path, i, room);
}

// ---- Antigravity CLI (`agy`): `brain/<id>/.system_generated/logs/transcript[_full].jsonl` beside
// `conversations/<id>.db`. ACP `session/fork` with `_meta.jetbrains.air.fork.messageId = "step-<prevTurnStep>"` keeps
// the entire turn containing `<prevTurnStep>` and truncates strictly before the next `USER_INPUT` step (`beforeStep`).

export type AgyCut = Cut & {
  /** First `USER_INPUT` step index removed by the cut. */
  readonly beforeStep: number;
  /** Preceding `USER_INPUT` step index passed to `agy acp` `session/fork`, or null when `beforeStep` is the first turn. */
  readonly prevTurnStep: number | null;
  /** Normalized prompt text of the `USER_INPUT` step at `beforeStep` (used for fail-closed chat-only revert matching). */
  readonly promptText: string;
};

type AgyEntry = { readonly step: number; readonly e: Json };
type AgyMcpCall = { readonly tool: "room_post" | "room_read"; readonly input: Json };

const AGY_STOP_HOOK = /Stop hook blocked termination:\s*([\s\S]*?)(?:\s*<\/SYSTEM_MESSAGE>\s*)?$/;

function agyStepIndex(e: Json): number | null {
  return typeof e.step_index === "number" && Number.isInteger(e.step_index) && e.step_index >= 0 ? e.step_index : null;
}

function agyCreatedAt(e: Json): number | null {
  const s = str(e.created_at).trim();
  if (!s) return null;
  const t = Date.parse(s.includes("T") ? s : s.replace(" ", "T"));
  return Number.isFinite(t) && t > 0 ? t : null;
}

function agyPromptText(content: string): string {
  const m = /<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/.exec(content);
  if (m) return m[1]!.trim();
  // Compact `transcript.jsonl` may truncate long prompts before `</USER_REQUEST>`: strip the opening tag while
  // keeping any `<truncated N bytes>` marker so preview verification knows the expected text was truncated.
  return content
    .replace(/^\s*<USER_REQUEST>\s*/i, "")
    .replace(/<ADDITIONAL_METADATA>[\s\S]*$/, "")
    .trim();
}

function agyStopHookText(content: string): string | null {
  const m = AGY_STOP_HOOK.exec(content);
  return m ? m[1]!.trim() || null : null;
}

/** What an `agy` transcript step hands to the model: a `USER_INPUT` prompt or a `SYSTEM_MESSAGE` Stop-hook room
 *  delivery. Compaction `CHECKPOINT`, tool outputs (`GENERIC`), and model replies are excluded. */
function agyHanded(e: Json): string | null {
  if (e.type === "USER_INPUT") return agyPromptText(str(e.content));
  if (e.type === "SYSTEM_MESSAGE") return agyStopHookText(str(e.content));
  return null;
}

function agyUnwrapArg(v: unknown): unknown {
  if (typeof v !== "string") return v;
  try { return JSON.parse(v); } catch { return v; }
}

function agyRoomToolCalls(e: Json): AgyMcpCall[] {
  if (e.type !== "PLANNER_RESPONSE" || !Array.isArray(e.tool_calls)) return [];
  const out: AgyMcpCall[] = [];
  for (const raw of e.tool_calls) {
    const c = obj(raw);
    const name = str(c.name);
    const args = obj(c.args);
    if (name === "call_mcp_tool") {
      const toolName = str(agyUnwrapArg(args.ToolName));
      if (/(^|__)room_post$/.test(toolName)) out.push({ tool: "room_post", input: obj(agyUnwrapArg(args.Arguments)) });
      else if (/(^|__)room_read$/.test(toolName)) out.push({ tool: "room_read", input: obj(agyUnwrapArg(args.Arguments)) });
    } else if (/(^|__)room_post$/.test(name)) {
      const input: Json = {};
      for (const [k, v] of Object.entries(args)) input[k] = agyUnwrapArg(v);
      out.push({ tool: "room_post", input });
    } else if (/(^|__)room_read$/.test(name)) {
      const input: Json = {};
      for (const [k, v] of Object.entries(args)) input[k] = agyUnwrapArg(v);
      out.push({ tool: "room_read", input });
    }
  }
  return out;
}

function agyGenericBody(content: string): string {
  return content.replace(/^(?:Created At: [^\n]*\n)?(?:Completed At: [^\n]*\n)?/, "");
}

function agyParseEntries(lines: readonly string[]): { readonly entries: AgyEntry[]; readonly userSteps: number[] } {
  const entries: AgyEntry[] = [];
  const userSet = new Set<number>();
  for (const line of lines) {
    const e = parse(line);
    if (!e) continue;
    const step = agyStepIndex(e);
    if (step === null) continue;
    entries.push({ step, e });
    if (e.type === "USER_INPUT") userSet.add(step);
  }
  return { entries, userSteps: [...userSet].sort((a, b) => a - b) };
}

function agyEnclosingTurn(userSteps: readonly number[], step: number): number | null {
  let found: number | null = null;
  for (const u of userSteps) {
    if (u <= step) found = u;
    else break;
  }
  return found;
}

function agyPrevTurn(userSteps: readonly number[], beforeStep: number): number | null {
  let prev: number | null = null;
  for (const u of userSteps) {
    if (u < beforeStep) prev = u;
    else break;
  }
  return prev;
}

function agyCutAtEntries(entries: readonly AgyEntry[], userSteps: readonly number[], beforeStep: number, room: string, firstOverride?: readonly number[], read?: true): AgyCut {
  const prevTurnStep = agyPrevTurn(userSteps, beforeStep);
  const seqs = new Set<number>();
  let at: number | null = null;
  let headSeq: number | null = null;
  let promptText = "";
  let sawPrompt = false;
  for (const { step, e } of entries) {
    if (step < beforeStep) continue;
    if (step === beforeStep && e.type === "USER_INPUT" && !sawPrompt) {
      promptText = agyPromptText(str(e.content));
      sawPrompt = true;
    }
    if (at === null) {
      const t = agyCreatedAt(e);
      if (t !== null) at = t;
    }
    const seq = deliveredOf(agyHanded(e), room);
    if (seq !== null) {
      seqs.add(seq);
      if (step === beforeStep && headSeq === null) headSeq = seq;
    }
  }
  const first = firstOverride ? [...firstOverride] : headSeq === null ? [] : [headSeq];
  return {
    line: prevTurnStep === null ? 0 : beforeStep,
    handed: [...seqs].sort((a, b) => a - b),
    at,
    first,
    beforeStep,
    prevTurnStep,
    promptText,
    ...(read ? { read: true as const } : {}),
  };
}

/** Antigravity's terminal rewind points: every `USER_INPUT` turn boundary that has an earlier `USER_INPUT` anchor
 *  (cutting before the very first `USER_INPUT` would empty the conversation, even if that first turn is metadata that
 *  `pointOf` hides). */
export function agyPoints(lines: readonly string[]): RewindPoint[] {
  const { entries, userSteps } = agyParseEntries(lines);
  if (userSteps.length < 2) return [];
  const firstStep = userSteps[0]!;
  const byStep = new Map<number, Json>();
  for (const { step, e } of entries) {
    if (e.type === "USER_INPUT" && !byStep.has(step)) byStep.set(step, e);
  }
  const out: RewindPoint[] = [];
  for (const step of userSteps) {
    if (step === firstStep) continue;
    const e = byStep.get(step);
    if (!e) continue;
    const p = pointOf(String(step), agyPromptText(str(e.content)), agyCreatedAt(e));
    if (p) out.push(p);
  }
  return out;
}

/** Antigravity's cut at a specific `USER_INPUT` step index; null when that step is not a `USER_INPUT` boundary. */
export function agyCutAtPoint(lines: readonly string[], beforeStep: number, room: string): AgyCut | null {
  const { entries, userSteps } = agyParseEntries(lines);
  if (!userSteps.includes(beforeStep)) return null;
  return agyCutAtEntries(entries, userSteps, beforeStep, room);
}

/** Before an `agy` session was handed message `seq` of room `room` (either as a `USER_INPUT` prompt or as a
 *  `SYSTEM_MESSAGE` Stop-hook delivery). Cuts at the enclosing `USER_INPUT` turn boundary. */
export function agyCutBeforeHanded(lines: readonly string[], room: string, seq: number): AgyCut | null {
  const { entries, userSteps } = agyParseEntries(lines);
  for (const { step, e } of entries) {
    if (deliveredOf(agyHanded(e), room) !== seq) continue;
    const beforeStep = agyEnclosingTurn(userSteps, step);
    if (beforeStep === null) return null;
    return agyCutAtEntries(entries, userSteps, beforeStep, room, [seq]);
  }
  return null;
}

/** Before an `agy` session sent message `seq` of room `room` via `room_post` (direct or `call_mcp_tool`). Matches
 *  every receipt shape `rooms/kit.ts` emits (`sent in`, `posted in`, `written into`, optional `topic #N of`,
 *  `(and the room)`, and paused-room notes). */
export function agyCutBeforeSent(lines: readonly string[], room: string, seq: number): AgyCut | null {
  const { entries, userSteps } = agyParseEntries(lines);
  const sentRe = new RegExp(`^#${seq} (?:sent in|posted in|written into) (?:topic #\\d+ of )?"${escape(room)}"(?: \\(and the room\\))?(?: \\([^\\n]*\\))?\\.(?:\\s|$)`);
  let hasPostCall = false;
  for (const { step, e } of entries) {
    if (e.type === "USER_INPUT") { hasPostCall = false; continue; }
    if (e.type === "PLANNER_RESPONSE") { hasPostCall = agyRoomToolCalls(e).some((c) => c.tool === "room_post"); continue; }
    if (e.type !== "GENERIC" || !hasPostCall) continue;
    const body = agyGenericBody(str(e.content));
    if (!sentRe.test(body)) continue;
    const beforeStep = agyEnclosingTurn(userSteps, step);
    if (beforeStep === null) return null;
    return agyCutAtEntries(entries, userSteps, beforeStep, room, [seq]);
  }
  return null;
}

/** Before an `agy` session read message `seq` of room `room` via `room_read` (direct or `call_mcp_tool`). */
export function agyCutBeforeRead(lines: readonly string[], room: string, seq: number, id?: string): AgyCut | null {
  const { entries, userSteps } = agyParseEntries(lines);
  const roomLower = room.toLowerCase();
  const idLower = id?.toLowerCase();
  let readInputs: Json[] = [];
  for (const { step, e } of entries) {
    if (e.type === "USER_INPUT") { readInputs = []; continue; }
    if (e.type === "PLANNER_RESPONSE") { readInputs = agyRoomToolCalls(e).filter((c) => c.tool === "room_read").map((c) => c.input); continue; }
    if (e.type !== "GENERIC" || !readInputs.length) continue;
    const body = agyGenericBody(str(e.content));
    if (!body.includes(`#${seq} `)) continue;
    const head = /^(?:Room )?"([^"\n]+)"/.exec(body)?.[1] ?? /^Nothing new in "([^"\n]+)"/.exec(body)?.[1];
    if (head && head !== room) continue;
    if (!head) {
      const bySeq = readInputs.filter((input) => Number(input.seq) === seq);
      const candidates = bySeq.length ? bySeq : readInputs;
      const hasEmpty = candidates.some((input) => !str(input.room).trim());
      const hasNamed = candidates.some((input) => Boolean(str(input.room).trim()));
      if (hasEmpty && hasNamed) continue;
      const allMatchThisRoom = candidates.length > 0 && candidates.every((input) => {
        const named = str(input.room).trim().toLowerCase();
        return !named || named === roomLower || (idLower !== undefined && named === idLower);
      });
      if (!allMatchThisRoom) continue;
    }
    const seqs = head
      ? [...new Set([...body.matchAll(/(?:^|\n)#(\d+) \d/g)].map((m) => Number(m[1])))]
      : (() => { const m = /^#(\d+) \d/.exec(body); return m ? [Number(m[1])] : []; })();
    if (!seqs.includes(seq)) continue;
    const beforeStep = agyEnclosingTurn(userSteps, step);
    if (beforeStep === null) return null;
    return agyCutAtEntries(entries, userSteps, beforeStep, room, [seq], true);
  }
  return null;
}

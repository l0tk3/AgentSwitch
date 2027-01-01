/** Grok sessions (xAI's Grok Build): `~/.grok/sessions/<folder, URL-encoded>/<session id>/` (`GROK_HOME` moves
 *  `~/.grok`), a folder a session. In it `summary.json` — its id and folder (`info`), the title Grok gave it, when it
 *  began and was last written, its model — and `updates.jsonl`, the conversation as it was shown, an update a line:
 *  `user_message_chunk` and `agent_message_chunk` carry what was said (`content.text`), `tool_call` a tool with what it
 *  was given (`rawInput`), and beside them its thinking, its hooks' runs and each turn's end. A sub-agent's session is
 *  kept the same way among the others, marked `session_kind: "subagent"`: it is its parent's work, not a session of the
 *  user's. Read 2026-11-11 from Grok 1.0.77 (docs/terminal-v0.md §3 Grok). */

import { closeSync, existsSync, openSync, readFileSync, readSync, statSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import { GROK_RECORD, grokChildren } from "../util/grok.js";
import { isTypedText, obj, str, tailLines, time, type Json } from "./jsonl.js";
import { clipText, MESSAGE_CHARS, type SessionMessage } from "./types.js";

export { GROK_RECORD, grokChildren };
export type GrokFacts = { readonly id: string; readonly cwd: string; readonly title: string; readonly named?: true; readonly lastText: string; readonly updatedAt: number; readonly startedAt?: number; readonly model?: string };
export type GrokByteRange = { readonly start: number; readonly end: number };
export type GrokLivePlan = { readonly size: number; readonly hasRewind: boolean; readonly ranges: readonly GrokByteRange[] };

const SUMMARY = "summary.json";
const REWIND_NEEDLE = Buffer.from("rewind_marker", "utf8");
const USER_NEEDLE = Buffer.from("user_message_chunk", "utf8");
const BOUNDARY_NEEDLES = [
  Buffer.from("agent_message_chunk", "utf8"),
  Buffer.from("agent_thought_chunk", "utf8"),
  Buffer.from("tool_call", "utf8"),
  Buffer.from("turn_completed", "utf8"),
  Buffer.from("post_compact", "utf8"),
];
const GROK_LIVE_CACHE = new Map<string, GrokLivePlan>();
const GROK_LIVE_CACHE_MAX = 64;
const SCAN_CHUNK = 1024 * 1024;
const PARSE_CHUNK = 256 * 1024;
const LIVE_TAIL_BYTES = 512 * 1024;
const LIVE_HEAD_BYTES = 256 * 1024;

/** Grok's own folder: `GROK_HOME`, else `~/.grok`. Null when there is no home to look under. */
export function grokHome(env: NodeJS.ProcessEnv = process.env): string | null {
  const set = env.GROK_HOME?.trim();
  if (set) return set;
  return env.HOME ? join(env.HOME, ".grok") : null;
}

const update = (line: Json): Json => obj(obj(line.params).update);
const kind = (line: Json): string => str(update(line).sessionUpdate);

/** When a line was written: the agent's own clock in milliseconds, else the line's (whole seconds). */
function stamp(line: Json): number {
  const ms = obj(obj(line.params)._meta).agentTimestampMs;
  if (typeof ms === "number" && Number.isFinite(ms)) return ms;
  return typeof line.timestamp === "number" && Number.isFinite(line.timestamp) ? line.timestamp * 1000 : 0;
}

function contentBlocks(content: unknown): Json[] {
  if (Array.isArray(content)) return content.map(obj);
  if (content && typeof content === "object") return [obj(content)];
  return [];
}

function said(line: Json, which: "user_message_chunk" | "agent_message_chunk"): string | null {
  if (kind(line) !== which) return null;
  let text = "";
  for (const blk of contentBlocks(update(line).content)) {
    if (str(blk.type) === "text") text += str(blk.text);
  }
  const trimmed = text.trim();
  return trimmed || null;
}

function hasNonEmptyText(content: unknown): boolean {
  return contentBlocks(content).some((blk) => str(blk.type) === "text" && str(blk.text).length > 0);
}

function hasUserChunkContent(content: unknown): boolean {
  return contentBlocks(content).some((blk) => {
    const inner = blk.type === "content" && blk.content && typeof blk.content === "object" ? obj(blk.content) : blk;
    const t = str(inner.type);
    if (t === "text") return str(inner.text).length > 0;
    return t === "image" || t === "resource" || t === "resource_link";
  });
}

function appendRange(list: { start: number; end: number }[], start: number, end: number): void {
  if (end <= start) return;
  const last = list.length ? list[list.length - 1]! : null;
  if (last && last.end === start) last.end = end;
  else list.push({ start, end });
}

function fileContainsRewindMarker(fd: number, size: number): boolean {
  const overlap = REWIND_NEEDLE.length;
  const buf = Buffer.alloc(Math.min(SCAN_CHUNK, Math.max(1, size)) + overlap);
  let carryLen = 0;
  let pos = 0;
  while (pos < size) {
    const toRead = Math.min(SCAN_CHUNK, size - pos);
    const n = readSync(fd, buf, carryLen, toRead, pos);
    if (n <= 0) break;
    const total = carryLen + n;
    if (buf.subarray(0, total).indexOf(REWIND_NEEDLE) >= 0) return true;
    carryLen = Math.min(overlap, total);
    buf.copy(buf, 0, total - carryLen, total);
    pos += n;
  }
  return false;
}

/** Computes the sorted, disjoint live byte ranges of a Grok `updates.jsonl` after applying every `rewind_marker`
 *  (`target_prompt_index`) in order (#8267/#8270). Fast-paths files without any `rewind_marker` in O(size) byte scan
 *  with zero JSON parsing, and caches results by exact stat stamp (`ino:size:mtimeNs:ctimeNs`). */
export function grokLiveRanges(path: string): GrokLivePlan {
  let st;
  try { st = statSync(path, { bigint: true }); } catch { return { size: 0, hasRewind: false, ranges: [] }; }
  const size = Number(st.size);
  if (size <= 0) return { size: 0, hasRewind: false, ranges: [] };
  const cacheKey = `${path}\0${st.ino}:${st.size}:${st.mtimeNs}:${st.ctimeNs}`;
  const hit = GROK_LIVE_CACHE.get(cacheKey);
  if (hit) {
    GROK_LIVE_CACHE.delete(cacheKey);
    GROK_LIVE_CACHE.set(cacheKey, hit);
    return hit;
  }
  const store = (plan: GrokLivePlan): GrokLivePlan => {
    if (GROK_LIVE_CACHE.size >= GROK_LIVE_CACHE_MAX) {
      const oldest = GROK_LIVE_CACHE.keys().next().value;
      if (oldest !== undefined) GROK_LIVE_CACHE.delete(oldest);
    }
    GROK_LIVE_CACHE.set(cacheKey, plan);
    return plan;
  };
  let fd: number;
  try { fd = openSync(path, "r"); } catch { return { size: 0, hasRewind: false, ranges: [] }; }
  try {
    if (!fileContainsRewindMarker(fd, size)) {
      return store({ size, hasRewind: false, ranges: [{ start: 0, end: size }] });
    }
    const preamble: { start: number; end: number }[] = [];
    const turns: { promptIndex: number; ranges: { start: number; end: number }[]; lastUserTs: number; inUserRun: boolean }[] = [];
    const activeRanges = () => (turns.length ? turns[turns.length - 1]!.ranges : preamble);
    let actuallyRewound = false;

    const processLine = (lineBuf: Buffer, lineStart: number, lineEnd: number) => {
      if (lineEnd <= lineStart) return;
      const top = turns.length ? turns[turns.length - 1]! : null;
      const hasRewind = lineBuf.indexOf(REWIND_NEEDLE) >= 0;
      const hasUser = lineBuf.indexOf(USER_NEEDLE) >= 0;
      const maybeBoundary = top?.inUserRun === true && BOUNDARY_NEEDLES.some((b) => lineBuf.indexOf(b) >= 0);
      if (!hasRewind && !hasUser && !maybeBoundary) {
        appendRange(activeRanges(), lineStart, lineEnd);
        return;
      }
      let parsed: Json;
      try { parsed = obj(JSON.parse(lineBuf.toString("utf8"))); } catch {
        appendRange(activeRanges(), lineStart, lineEnd);
        return;
      }
      const u = update(parsed);
      const k = str(u.sessionUpdate);
      if (k === "rewind_marker") {
        const rawTarget = u.target_prompt_index ?? u.targetPromptIndex;
        if (typeof rawTarget === "number" && Number.isInteger(rawTarget) && rawTarget >= 0) {
          actuallyRewound = true;
          while (turns.length > 0 && turns[turns.length - 1]!.promptIndex >= rawTarget) turns.pop();
          if (turns.length > 0) turns[turns.length - 1]!.inUserRun = false;
          return;
        }
        appendRange(activeRanges(), lineStart, lineEnd);
        return;
      }
      if (k === "user_message_chunk") {
        if (!hasUserChunkContent(u.content)) {
          appendRange(activeRanges(), lineStart, lineEnd);
          return;
        }
        const meta = obj(u._meta);
        const rawIdx = meta.promptIndex ?? meta.prompt_index;
        const hasExplicitIdx = typeof rawIdx === "number" && Number.isInteger(rawIdx) && rawIdx >= 0;
        const ts = stamp(parsed);
        const continuesTop = top !== null && top.inUserRun && (
          hasExplicitIdx
            ? rawIdx === top.promptIndex
            : (top.lastUserTs === 0 || ts === 0 || ts - top.lastUserTs < 2000)
        );
        if (continuesTop) {
          appendRange(top.ranges, lineStart, lineEnd);
          if (ts > top.lastUserTs) top.lastUserTs = ts;
        } else {
          const nextIdx = hasExplicitIdx ? rawIdx : (top ? top.promptIndex + 1 : 0);
          turns.push({ promptIndex: nextIdx, ranges: [{ start: lineStart, end: lineEnd }], lastUserTs: ts, inUserRun: true });
        }
        return;
      }
      if (top?.inUserRun) {
        if (k === "agent_message_chunk" || k === "agent_thought_chunk") {
          if (hasNonEmptyText(u.content)) top.inUserRun = false;
        } else if (k === "tool_call" || k === "tool_call_update" || k === "turn_completed" || (k === "hook_execution" && str(u.event_name) === "post_compact")) {
          top.inUserRun = false;
        }
      }
      appendRange(activeRanges(), lineStart, lineEnd);
    };

    // Keep slices of a split line and join once, not once per chunk of a multi-megabyte tool result.
    const pending: Buffer[] = [];
    let pos = 0;
    let lineStart = 0;
    while (pos < size) {
      const chunk = Buffer.allocUnsafe(Math.min(PARSE_CHUNK, size - pos));
      const n = readSync(fd, chunk, 0, chunk.length, pos);
      if (n <= 0) break;
      const buf = chunk.subarray(0, n);
      let off = 0;
      let nl: number;
      while ((nl = buf.indexOf(10, off)) >= 0) {
        const part = buf.subarray(off, nl);
        const line = pending.length ? Buffer.concat([...pending, part]) : part;
        pending.length = 0;
        off = nl + 1;
        processLine(line, lineStart, pos + off);
        lineStart = pos + off;
      }
      if (off < n) pending.push(buf.subarray(off));
      pos += n;
    }
    if (pending.length) processLine(pending.length === 1 ? pending[0]! : Buffer.concat(pending), lineStart, pos);

    if (!actuallyRewound) return store({ size, hasRewind: false, ranges: [{ start: 0, end: size }] });
    const merged: { start: number; end: number }[] = [];
    for (const r of preamble) appendRange(merged, r.start, r.end);
    for (const t of turns) for (const r of t.ranges) appendRange(merged, r.start, r.end);
    return store({ size, hasRewind: true, ranges: merged });
  } finally {
    closeSync(fd);
  }
}

/** True when byte offset `at` belongs to a surviving live range of `plan` (never a rewound turn). */
export function isGrokOffsetLive(plan: GrokLivePlan, at: number): boolean {
  let lo = 0;
  let hi = plan.ranges.length - 1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    const r = plan.ranges[mid]!;
    if (at < r.start) hi = mid - 1;
    else if (at >= r.end) lo = mid + 1;
    else return true;
  }
  return false;
}

/** Reads up to `maxBytes` of parsed JSON lines from the tail of `path`'s live ranges (skipping rewound gaps). */
export function grokLiveTailLines(path: string, maxBytes = LIVE_TAIL_BYTES): Json[] {
  const plan = grokLiveRanges(path);
  if (!plan.hasRewind) return tailLines(path, maxBytes).map(obj);
  if (!plan.ranges.length) return [];
  const fd = openSync(path, "r");
  const chunks: Json[][] = [];
  let left = maxBytes;
  try {
    for (let i = plan.ranges.length - 1; i >= 0 && left > 0; i--) {
      const r = plan.ranges[i]!;
      const len = r.end - r.start;
      const take = Math.min(len, left);
      const start = r.end - take;
      const cutMid = start > r.start;
      const buf = Buffer.alloc(take);
      let n = 0;
      while (n < take) {
        const got = readSync(fd, buf, n, take - n, start + n);
        if (got <= 0) break;
        n += got;
      }
      const raw = buf.subarray(0, n).toString("utf8");
      const lines = raw.split("\n");
      if (cutMid) lines.shift();
      const parsed: Json[] = [];
      for (const l of lines) {
        if (!l.trim()) continue;
        try { parsed.push(obj(JSON.parse(l))); } catch { /* skip malformed */ }
      }
      chunks.push(parsed);
      left -= take;
    }
  } finally {
    closeSync(fd);
  }
  chunks.reverse();
  return chunks.flat();
}

/** Reads up to `maxBytes` of parsed JSON lines from the head of `path`'s live ranges (for fallback title after rewind). */
function grokLiveHeadLines(path: string, plan: GrokLivePlan, maxBytes = LIVE_HEAD_BYTES): Json[] {
  if (!plan.ranges.length) return [];
  const fd = openSync(path, "r");
  const out: Json[] = [];
  let left = maxBytes;
  try {
    for (let i = 0; i < plan.ranges.length && left > 0; i++) {
      const r = plan.ranges[i]!;
      const len = r.end - r.start;
      const take = Math.min(len, left);
      const buf = Buffer.alloc(take);
      let n = 0;
      while (n < take) {
        const got = readSync(fd, buf, n, take - n, r.start + n);
        if (got <= 0) break;
        n += got;
      }
      const lines = buf.subarray(0, n).toString("utf8").split("\n");
      if (take < len) lines.pop();
      for (const l of lines) {
        if (!l.trim()) continue;
        try { out.push(obj(JSON.parse(l))); } catch { /* skip malformed */ }
      }
      left -= take;
    }
  } finally {
    closeSync(fd);
  }
  return out;
}

function userText(line: Json): string | null {
  const text = said(line, "user_message_chunk");
  return text && isTypedText(text) ? text : null;
}

const assistantText = (line: Json): string | null => said(line, "agent_message_chunk");

/** What a line says, for search: a prompt the user typed or the agent's reply (not its thinking, its tools, its hooks). */
export function grokSaid(line: Json): string | null {
  return userText(line) ?? assistantText(line);
}

/** The folder a group of sessions ran in, from the group folder's name where `summary.json` does not say: the path
 *  URL-encoded, or (a name too long for that) kept in a `.cwd` file inside. */
function groupFolder(group: string): string {
  try {
    const kept = join(group, ".cwd");
    if (existsSync(kept)) return readFileSync(kept, "utf8").trim();
    const name = decodeURIComponent(basename(group));
    return name.startsWith("/") ? name : "";
  } catch {
    return "";
  }
}

/** What the list shows of the session whose conversation is `path` (`…/<id>/updates.jsonl`): its title as Grok named
 *  it (else the first typed prompt read), the latest reply, the model and where it ran. Null for a sub-agent's session
 *  and for a folder that is not a session's. */
export function grokFacts(path: string, mtime: number): GrokFacts | null {
  const dir = dirname(path);
  let summary: Json = {};
  try { summary = obj(JSON.parse(readFileSync(join(dir, SUMMARY), "utf8"))); } catch { /* not written yet, or being written */ }
  if (summary.session_kind === "subagent") return null;
  const info = obj(summary.info);
  const id = str(info.id) || basename(dir);
  const cwd = str(info.cwd) || groupFolder(dirname(dir));
  if (!id || !cwd) return null;
  const plan = grokLiveRanges(path);
  const lines = grokLiveTailLines(path);
  const last = [...lines].reverse();
  // Grok names its sessions itself: that name stands, whatever a terminal's title said (sessions/titles.ts).
  const own = str(summary.generated_title).trim() || str(summary.session_summary).trim();
  const title = own || ((plan.hasRewind ? grokLiveHeadLines(path, plan) : lines).map(userText).find((t) => t !== null) ?? "");
  const lastText = last.map(assistantText).find((t) => t !== null) ?? "";
  const written = Math.max(time(summary.updated_at), time(summary.last_active_at), stamp(last[0] ?? {}));
  const started = time(summary.created_at);
  const model = str(summary.current_model_id);
  return {
    id, cwd, title, ...(own ? { named: true as const } : {}), lastText, updatedAt: Math.max(written, mtime),
    ...(started ? { startedAt: started } : {}), ...(model ? { model } : {}),
  };
}

/** The last `limit` messages: typed prompts, replies, and one line per tool call. */
export function grokMessages(path: string, limit: number, chars = MESSAGE_CHARS): SessionMessage[] {
  const out: SessionMessage[] = [];
  for (const line of grokLiveTailLines(path)) {
    const ts = stamp(line);
    const user = userText(line);
    if (user) { out.push({ role: "user", text: clipText(user, chars), ts }); continue; }
    const reply = assistantText(line);
    if (reply) { out.push({ role: "assistant", text: clipText(reply, chars), ts }); continue; }
    if (kind(line) !== "tool_call") continue;
    const u = update(line);
    const tool = str(obj(obj(u._meta)["x.ai/tool"]).name) || str(u.title);
    out.push({ role: "tool", tool, text: clipText(toolSummary(obj(u.rawInput)), chars), ts });
  }
  return out.slice(-limit);
}

function toolSummary(input: Json): string {
  for (const key of ["command", "target_file", "file_path", "target_directory", "path", "pattern", "url", "query", "description"]) {
    if (str(input[key])) return str(input[key]);
  }
  return JSON.stringify(input);
}

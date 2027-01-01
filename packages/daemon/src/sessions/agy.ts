/** Antigravity CLI conversations (`agy` 1.5.17, 2026-11-26, user #508). Its home is `~/.gemini/antigravity-cli`
 *  (`agyHome`): an index of every conversation in `conversation_summaries.db` (SQLite, written while it runs: opened
 *  read-only each time), and what was said as lines of JSON in `brain/<id>/.system_generated/logs/transcript.jsonl`
 *  — `{step_index, source, type, status, created_at, content, model?}`, `type` USER_INPUT (the prompt wrapped in
 *  `<USER_REQUEST>…</USER_REQUEST>` and followed by what the program adds), PLANNER_RESPONSE (the reply), and a
 *  step's own type for a tool. The conversation itself is `conversations/<id>.db` (protobuf: not read here).
 *
 *  A tool, as a turn that used one wrote it (seen 2026-11-26 with a real turn that ran a command): the reply's line
 *  carries `tool_calls: [{ name, args }]` and no `content` — each value of `args` is itself JSON
 *  (`"CommandLine": "\"rm x.txt\""`) — and the line after it, `type: "GENERIC"`, is what the tool answered.
 *
 *  A conversation belongs to the folders it was started in (`workspace_uris`, `file://` addresses); the first is its
 *  folder. Sub-agents' conversations (`parent_conversation_id`) are left out of the list.
 *
 *  A turn that ended on an error (an API's 400, say) is in the transcript as the prompt alone, its status line says
 *  `idle` all along (never `error`), and what went wrong is only on the screen and in the conversation's own file: a
 *  step of its own in `conversations/<id>.db` (`steps`, `step_type` 17), whose protobuf payload has the error's words
 *  (seen 2026-11-28 with agy 1.5.18 and a stand-in answering 400: `agyErrors`). */

import { createHash } from "node:crypto";
import { closeSync, existsSync, openSync, readSync, rmSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { fileURLToPath } from "node:url";
import { obj, str, headLines as headOf, time, type Json } from "./jsonl.js";
import { clipText, errorNote, MESSAGE_CHARS, type SessionMessage } from "./types.js";

export type AgyFacts = { readonly id: string; readonly cwd: string; readonly title: string; readonly lastText: string; readonly updatedAt: number; readonly startedAt?: number; readonly model?: string };
export type AgyDbSummary = { readonly stepCount: number; readonly maxStepIdx: number; readonly errorCount: number; readonly lastErrorIdx: number; readonly errorDigest?: string };
export type AgyDbSummaryResult =
  | { readonly status: "ok"; readonly stamp: string; readonly summary: AgyDbSummary }
  | { readonly status: "absent"; readonly stamp: string }
  | { readonly status: "busy"; readonly stamp: string };

/** The folder Antigravity keeps everything under: `<HOME>/.gemini` — `antigravity-cli/` the CLI's own, `config/` what
 *  it shares with the Antigravity app. The program has no variable for it; `AGENTSWITCH_AGY_HOME` is AgentSwitch's own,
 *  for tests and probes: a terminal is then started with the program's `--gemini_dir` naming the same folder
 *  (terminals/launch.ts), which the one sign-in in the keychain serves too. */
export const AGY_HOME_VAR = "AGENTSWITCH_AGY_HOME";
export function agyGeminiDir(env: Readonly<Record<string, string | undefined>> = process.env): string {
  return env[AGY_HOME_VAR]?.trim() || join(env.HOME || homedir(), ".gemini");
}

/** Where the CLI keeps its own data: `<gemini dir>/antigravity-cli`. */
export function agyHome(env: Readonly<Record<string, string | undefined>> = process.env): string {
  return join(agyGeminiDir(env), "antigravity-cli");
}

/** A transcript's leading lines; none where it is not there (a conversation with nothing said yet, or one deleted). */
const headLines = (path: string): unknown[] => (existsSync(path) ? headOf(path) : []);

const BUSY_MS = 1_500;
/** Short lock wait for read-only metadata / record probes so an external SQLite exclusive lock never stalls HTTP/SSE. */
const PROBE_BUSY_MS = 150;
/** A conversation id is a UUID: nothing else is taken for a file's name. */
const ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function withDb<T>(path: string, fallback: T, read: (db: DatabaseSync) => T): T {
  if (!existsSync(path)) return fallback;
  let db: DatabaseSync | null = null;
  try {
    db = new DatabaseSync(path, { readOnly: true });
    db.exec(`PRAGMA busy_timeout=${BUSY_MS}`);
    return read(db);
  } catch {
    return fallback;
  } finally {
    try { db?.close(); } catch { /* it never opened whole */ }
  }
}

/** `2026-11-26 03:58:34.533384+00:00` (as the index writes a time) in milliseconds; 0 when it is not one or sentinel `0001-01-01`. */
export function agyTime(text: unknown): number {
  const s = str(text).trim();
  if (!s) return 0;
  const at = Date.parse(s.includes("T") ? s : s.replace(" ", "T"));
  return Number.isFinite(at) && at > 0 ? at : 0;
}

/** The first folder of `["file:///Users/x/work", …]`; "" when there is none. */
export function agyFolder(uris: unknown): string {
  let list: unknown;
  try { list = JSON.parse(str(uris)); } catch { return ""; }
  for (const uri of Array.isArray(list) ? list : []) {
    if (typeof uri !== "string") continue;
    try { if (uri.startsWith("file://")) return fileURLToPath(uri); } catch { /* not a path */ }
    if (uri.startsWith("/")) return uri;
  }
  return "";
}

export function agyTranscript(home: string, id: string): string {
  return join(home, "brain", id, ".system_generated", "logs", "transcript.jsonl");
}

/** Antigravity's untruncated companion transcript beside `transcript.jsonl`. */
export function agyFullTranscript(home: string, id: string): string {
  return join(home, "brain", id, ".system_generated", "logs", "transcript_full.jsonl");
}

/** Prefer `transcript_full.jsonl` beside `transcript.jsonl` when present and non-empty so long replies/prompts are not
 *  cut by agy's compact `<truncated N bytes>` placeholders; fall back cleanly to `transcript.jsonl` (#6290). */
export function agyReadableTranscript(path: string): string {
  if (basename(path) !== "transcript.jsonl") return path;
  const full = join(dirname(path), "transcript_full.jsonl");
  try {
    if (statSync(full).size > 0) return full;
  } catch { /* older agy or full transcript not written yet */ }
  return path;
}

/** What the user typed, out of the wrapping the program puts around it. */
export function agyPrompt(content: string): string {
  const m = /<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/.exec(content);
  return (m ? m[1]! : content.replace(/<ADDITIONAL_METADATA>[\s\S]*$/, "")).trim();
}

const userText = (line: Json): string | null => (line.type === "USER_INPUT" ? agyPrompt(str(line.content)) || null : null);
const replyText = (line: Json): string | null => (line.type === "PLANNER_RESPONSE" ? str(line.content).trim() || null : null);

/** A tool's argument out of its own JSON: `"\"rm x\""` is `rm x`; what is not JSON is itself. */
function argText(value: unknown): string {
  if (typeof value !== "string") return value === undefined || value === null ? "" : JSON.stringify(value);
  try { const v: unknown = JSON.parse(value); return typeof v === "string" ? v : value; } catch { return value; }
}

/** What a tool call is about, in a line: the command, the file, the pattern — else what the model said it is for. */
const ARG_KEYS = ["CommandLine", "AbsolutePath", "TargetFile", "Path", "DirectoryPath", "SearchPath", "Query", "Pattern", "Url", "toolSummary"];
function callSummary(args: Json): string {
  for (const key of ARG_KEYS) { const text = argText(args[key]).trim(); if (text) return text; }
  return Object.entries(args).filter(([k]) => k !== "toolSummary").map(([k, v]) => `${k}: ${argText(v)}`).join(", ");
}

/** The tools a reply's line calls: `[{ name, args }]`. */
export function agyToolCalls(line: Json): { tool: string; text: string }[] {
  const calls = Array.isArray(line.tool_calls) ? line.tool_calls.map(obj) : [];
  return calls.flatMap((c) => (str(c.name) ? [{ tool: str(c.name), text: callSummary(obj(c.args)) }] : []));
}

/** What a line says, for search: a prompt or a reply (not a tool's step). */
export function agySaid(line: Json): string | null {
  return userText(line) ?? replyText(line);
}

/** Where an `agy` transcript's companion conversation SQLite file lives (`<home>/conversations/<id>.db`). */
export function agyConversationDb(transcriptPath: string): { readonly home: string; readonly id: string; readonly dbPath: string } | null {
  const brain = dirname(dirname(dirname(dirname(transcriptPath))));
  const id = basename(dirname(dirname(dirname(transcriptPath))));
  if (basename(brain) !== "brain" || !ID.test(id)) return null;
  const home = dirname(brain);
  return { home, id, dbPath: join(home, "conversations", `${id}.db`) };
}

function statPart(path: string, headerOffset = 0, headerBytes = 0): { readonly stamp: string; readonly size: bigint } | null {
  try {
    const st = statSync(path, { bigint: true });
    let hdr = "";
    if (headerBytes > 0 && st.size >= BigInt(headerOffset + headerBytes)) {
      const fd = openSync(path, "r");
      try {
        const b = Buffer.allocUnsafe(headerBytes);
        const n = readSync(fd, b, 0, headerBytes, headerOffset);
        if (n > 0) hdr = b.subarray(0, n).toString("hex");
      } finally {
        closeSync(fd);
      }
    }
    return { stamp: `${st.ino}:${st.size}:${st.mtimeNs}:${st.ctimeNs}:${hdr}`, size: st.size };
  } catch {
    return null;
  }
}

/** Stat + SQLite commit-counter fingerprint of `conversations/<id>.db`, `-wal`, and `-shm` so caches and record
 *  watchers reliably detect same-tick / constant-size SQLite mutations (rollback-journal `DELETE`, WAL frame reuse
 *  after passive checkpoint, in-place `/rewind`, and SQLite-only error steps) even when `transcript*.jsonl` is untouched. */
export function agyDbStamp(transcriptPath: string): string {
  const info = agyConversationDb(transcriptPath);
  if (!info) return "";
  // SQLite file format: main[24..27] = file change counter; wal[12..23] = checkpoint seq + salts;
  // shm[8..31] = WAL-index iChange + flags + mxFrame + nPage + aFrameCksum.
  const main = statPart(info.dbPath, 24, 4);
  if (!main) return "";
  const wal = statPart(`${info.dbPath}-wal`, 12, 12);
  const shm = statPart(`${info.dbPath}-shm`, 8, 24);
  return `${main.stamp}|${wal?.stamp ?? ""}|${shm?.stamp ?? ""}`;
}

type AgyDbSummaryEntry = { readonly stamp: string; readonly summary: AgyDbSummary | null };
const AGY_DB_SUMMARY_CACHE = new Map<string, AgyDbSummaryEntry>();
const AGY_DB_SUMMARY_CACHE_MAX = 256;

function putDbSummaryCache(key: string, entry: AgyDbSummaryEntry): void {
  AGY_DB_SUMMARY_CACHE.delete(key);
  if (AGY_DB_SUMMARY_CACHE.size >= AGY_DB_SUMMARY_CACHE_MAX) {
    const first = AGY_DB_SUMMARY_CACHE.keys().next().value;
    if (first !== undefined) AGY_DB_SUMMARY_CACHE.delete(first);
  }
  AGY_DB_SUMMARY_CACHE.set(key, entry);
}

/** Active step bounds and error-step summary of `conversations/<id>.db` (`steps` table).
 *  Distinguishes `"absent"` (missing DB, 0-byte stub, or permanent schema absence — safe for outer caches) from
 *  `"busy"` (transient lock / unreadable DB — callers must NOT poison outer caches with un-pruned fallback results). */
export function agyDbSummaryState(transcriptPath: string): AgyDbSummaryResult {
  const info = agyConversationDb(transcriptPath);
  if (!info) return { status: "absent", stamp: "" };
  const main = statPart(info.dbPath, 24, 4);
  if (!main) {
    AGY_DB_SUMMARY_CACHE.delete(info.dbPath);
    return { status: "absent", stamp: "" };
  }
  const wal = statPart(`${info.dbPath}-wal`, 12, 12);
  const shm = statPart(`${info.dbPath}-shm`, 8, 24);
  const stamp = `${main.stamp}|${wal?.stamp ?? ""}|${shm?.stamp ?? ""}`;
  const cached = AGY_DB_SUMMARY_CACHE.get(info.dbPath);
  if (cached && cached.stamp === stamp) {
    AGY_DB_SUMMARY_CACHE.delete(info.dbPath);
    AGY_DB_SUMMARY_CACHE.set(info.dbPath, cached);
    return cached.summary ? { status: "ok", stamp, summary: cached.summary } : { status: "absent", stamp };
  }
  // Empty placeholder DB (e.g. unit-test stubs) with no WAL: avoid opening SQLite repeatedly.
  if (main.size === 0n && !wal) {
    putDbSummaryCache(info.dbPath, { stamp, summary: null });
    return { status: "absent", stamp };
  }
  let db: DatabaseSync | null = null;
  try {
    db = new DatabaseSync(info.dbPath, { readOnly: true });
    db.exec(`PRAGMA busy_timeout=${PROBE_BUSY_MS}`);
    let row: { c?: unknown; mx?: unknown; ec?: unknown; emx?: unknown } | undefined;
    let hasStepType = true;
    try {
      row = db.prepare(
        "SELECT COUNT(*) AS c, MAX(idx) AS mx, SUM(CASE WHEN step_type = ? THEN 1 ELSE 0 END) AS ec, MAX(CASE WHEN step_type = ? THEN idx ELSE NULL END) AS emx FROM steps",
      ).get(ERROR_STEP, ERROR_STEP) as { c?: unknown; mx?: unknown; ec?: unknown; emx?: unknown } | undefined;
    } catch (err) {
      const msg = err instanceof Error ? err.message : "";
      if (/no such column/i.test(msg)) {
        hasStepType = false;
        row = db.prepare("SELECT COUNT(*) AS c, MAX(idx) AS mx FROM steps").get() as { c?: unknown; mx?: unknown } | undefined;
      } else {
        throw err;
      }
    }
    const stepCount = Number(row?.c ?? 0);
    const maxStepIdx = stepCount > 0 && row?.mx !== null && row?.mx !== undefined ? Number(row.mx) : -1;
    const errorCount = Number(row?.ec ?? 0);
    const lastErrorIdx = errorCount > 0 && row?.emx !== null && row?.emx !== undefined ? Number(row.emx) : -1;
    let errorDigest: string | undefined;
    if (hasStepType && errorCount > 0) {
      const errRows = db.prepare("SELECT idx, step_payload FROM steps WHERE step_type = ? ORDER BY idx DESC LIMIT ?")
        .all(ERROR_STEP, ERRORS_READ) as { idx: number; step_payload: Uint8Array | null }[];
      const h = createHash("sha256");
      for (const r of errRows) {
        const parsed = r.step_payload ? agyErrorOf(r.step_payload) : null;
        if (parsed) {
          h.update(`${Number(r.idx)}:${parsed.at}:${parsed.cancelled ? 1 : 0}:${parsed.text}\0`);
        } else {
          h.update(`${Number(r.idx)}:raw:`);
          if (r.step_payload) h.update(r.step_payload);
          h.update("\0");
        }
      }
      errorDigest = h.digest("hex").slice(0, 8);
    }
    const summary: AgyDbSummary = {
      stepCount: Number.isFinite(stepCount) && stepCount > 0 ? stepCount : 0,
      maxStepIdx: Number.isFinite(maxStepIdx) ? maxStepIdx : -1,
      errorCount: Number.isFinite(errorCount) && errorCount > 0 ? errorCount : 0,
      lastErrorIdx: Number.isFinite(lastErrorIdx) ? lastErrorIdx : -1,
      ...(errorDigest ? { errorDigest } : {}),
    };
    putDbSummaryCache(info.dbPath, { stamp, summary });
    return { status: "ok", stamp, summary };
  } catch (err) {
    // Only cache `"absent"` for permanent schema absence / non-SQLite stubs, never for transient SQLITE_BUSY lock errors.
    const msg = err instanceof Error ? err.message : "";
    if (/no such table|not a database/i.test(msg)) {
      putDbSummaryCache(info.dbPath, { stamp, summary: null });
      return { status: "absent", stamp };
    }
    return { status: "busy", stamp };
  } finally {
    try { db?.close(); } catch { /* never opened whole */ }
  }
}

/** Active step bounds and error-step summary of `conversations/<id>.db` (`steps` table); `null` when absent or busy. */
export function agyDbSummary(transcriptPath: string): AgyDbSummary | null {
  const res = agyDbSummaryState(transcriptPath);
  return res.status === "ok" ? res.summary : null;
}

/** Valid non-negative integer `step_index` on an `agy` transcript line; `null` when absent. */
export function agyStepIndex(line: Json): number | null {
  return typeof line.step_index === "number" && Number.isInteger(line.step_index) && line.step_index >= 0 ? line.step_index : null;
}

/** Drops abandoned `/rewind` branches and steps beyond `initialCeiling` (the active `conversations/<id>.db` max `idx`,
 *  or the step before a later page) by scanning right-to-left: whenever `agy` rewinds in-place, `transcript*.jsonl` is
 *  append-only, so later turns reuse lower `step_index` values and supersede all earlier lines with `step_index >= s`.
 *  Unindexed lines (`step_index === null`) inherit the fate of their preceding indexed line (or survive if leading). */
export function pruneAgyLines<T>(
  lines: readonly T[],
  stepOf: (item: T) => number | null,
  initialCeiling = Infinity,
  carryNulls: readonly T[] = [],
  flushLeadingNulls = true,
): { readonly kept: T[]; readonly nextCeiling: number; readonly leadingNulls: T[] } {
  if (initialCeiling < 0) return { kept: [], nextCeiling: -1, leadingNulls: [] };
  let ceiling = initialCeiling;
  // Stored in reverse order (later items first) until attached to the preceding indexed line or flushed at file start.
  let pendingNulls: T[] = [...carryNulls];
  const rev: T[] = [];
  for (let i = lines.length - 1; i >= 0; i--) {
    const item = lines[i]!;
    const s = stepOf(item);
    if (s === null) {
      pendingNulls.push(item);
    } else if (s <= ceiling) {
      if (pendingNulls.length) {
        for (const n of pendingNulls) rev.push(n);
        pendingNulls = [];
      }
      rev.push(item);
      ceiling = s - 1;
    } else {
      pendingNulls = [];
    }
  }
  if (flushLeadingNulls && pendingNulls.length) {
    for (const n of pendingNulls) rev.push(n);
    pendingNulls = [];
  }
  rev.reverse();
  return { kept: rev, nextCeiling: ceiling, leadingNulls: pendingNulls };
}

const AGY_LIVE_SPANS = [512 * 1024, 2 * 1024 * 1024, 8 * 1024 * 1024, 32 * 1024 * 1024];

function readJsonSlice(path: string, start: number, end: number): { readonly lines: Json[]; readonly from: number } {
  const begin = Math.max(0, start - 1);
  const buf = Buffer.allocUnsafe(Math.max(0, end - begin));
  const fd = openSync(path, "r");
  let n = 0;
  try {
    while (n < buf.length) {
      const got = readSync(fd, buf, n, buf.length - n, begin + n);
      if (got <= 0) break;
      n += got;
    }
  } finally {
    closeSync(fd);
  }
  const data = buf.subarray(0, n);
  let i = 0;
  if (start > 0) {
    i = data[0] === 10 ? 1 : data.indexOf(10) + 1;
    if (i === 0) return { lines: [], from: end };
  }
  const from = begin + i;
  const lines: Json[] = [];
  while (i < data.length) {
    let stop = data.indexOf(10, i);
    if (stop < 0) stop = data.length;
    if (stop > i) {
      try { lines.push(obj(JSON.parse(data.toString("utf8", i, stop)) as unknown)); } catch { /* cut or partial line */ }
    }
    i = stop + 1;
  }
  return { lines, from };
}

/** Walks backwards from EOF in growing chunks while pruning abandoned `/rewind` branches until `enough(kept)` holds,
 *  the file's start is reached, or step 0 is encountered (`reachedStart = true` means `kept[0]` is live step 0). */
function readAgyLiveTail(
  path: string,
  initialCeiling: number,
  enough: (kept: readonly Json[]) => boolean,
): { readonly kept: Json[]; readonly reachedStart: boolean } {
  if (initialCeiling < 0 || !existsSync(path)) return { kept: [], reachedStart: true };
  let size: number;
  try { size = statSync(path).size; } catch { return { kept: [], reachedStart: true }; }
  if (size <= 0) return { kept: [], reachedStart: true };

  let ceiling: number = initialCeiling;
  let carryNulls: Json[] = [];
  let chunkEnd = size;
  let spanIdx = 0;
  let spanOverride = 0;
  const chunks: Json[][] = [];
  let kept: Json[] = [];

  while (chunkEnd > 0) {
    const baseSpan = AGY_LIVE_SPANS[Math.min(spanIdx, AGY_LIVE_SPANS.length - 1)]!;
    const span = Math.max(baseSpan, spanOverride);
    const start = Math.max(0, chunkEnd - span);
    const slice = readJsonSlice(path, start, chunkEnd);
    if (slice.from === chunkEnd && start > 0) {
      spanOverride = Math.min(chunkEnd, span * 2);
      continue;
    }
    spanOverride = 0;
    spanIdx++;
    const atFileStart = slice.from === 0;
    const pruned: { readonly kept: Json[]; readonly nextCeiling: number; readonly leadingNulls: Json[] } = pruneAgyLines(
      slice.lines,
      agyStepIndex,
      ceiling,
      carryNulls,
      atFileStart,
    );
    ceiling = pruned.nextCeiling;
    carryNulls = pruned.leadingNulls;
    if (pruned.kept.length) chunks.push(pruned.kept);
    chunkEnd = slice.from;
    kept = chunks.slice().reverse().flat();
    if (ceiling < 0 || chunkEnd === 0) return { kept, reachedStart: true };
    if (enough(kept)) return { kept, reachedStart: false };
  }
  return { kept, reachedStart: true };
}

/** Maximum bytes buffered when a non-standard JSONL line does not place `step_index` in its first 64 bytes. */
const AGY_STEP_LINE_CAP = 48 * 1024 * 1024;
const AGY_STEP_HEAD_RE = /^\s*\{\s*"step_index"\s*:\s*(\d+)\s*[,}]/;
const AGY_STEP_SCAN_CHUNK = 4 * 1024 * 1024;
const AGY_STEP_HEAD_BYTES = 64;

/** If `offset` lands strictly inside a line (not at byte 0 and not right after `\n`), walks backwards to that
 *  straddling line's starting byte so `[..., aligned)` and `[aligned, size)` partition complete lines with zero gap (#8143). */
export function alignAgyLineBefore(path: string, offset: number): number {
  if (offset <= 0) return 0;
  const fd = openSync(path, "r");
  try {
    const prev = Buffer.allocUnsafe(1);
    if (readSync(fd, prev, 0, 1, offset - 1) <= 0 || prev[0] === 10) return offset;
    const step = 64 * 1024;
    let pos = offset - 1;
    const buf = Buffer.allocUnsafe(step);
    while (pos > 0) {
      const start = Math.max(0, pos - step);
      const len = pos - start;
      let got = 0;
      while (got < len) {
        const n = readSync(fd, buf, got, len - got, start + got);
        if (n <= 0) break;
        got += n;
      }
      if (got <= 0) break;
      const nl = buf.subarray(0, got).lastIndexOf(10);
      if (nl >= 0) return start + nl + 1;
      pos = start;
    }
    return 0;
  } finally {
    closeSync(fd);
  }
}

/** Scans complete JSONL lines in `[start, end)` of an `agy` transcript for the minimum valid `step_index <= ceiling`
 *  and the byte offset of its rightmost occurrence (fast 64-byte head regex on standard `agy` lines, full JSON fallback
 *  for arbitrary key order or non-newline EOF). */
export function scanAgyStepsInRange(
  path: string,
  start: number,
  end: number,
  ceiling = Infinity,
): { readonly minStep: number; readonly lastMinOffset: number } {
  if (start >= end || ceiling < 0) return { minStep: Infinity, lastMinOffset: -1 };
  const fd = openSync(path, "r");
  let minStep = Infinity;
  let lastMinOffset = -1;
  try {
    let skip = false;
    if (start > 0) {
      const prev = Buffer.allocUnsafe(1);
      const got = readSync(fd, prev, 0, 1, start - 1);
      skip = got <= 0 || prev[0] !== 10;
    }
    const buf = Buffer.allocUnsafe(Math.min(AGY_STEP_SCAN_CHUNK, end - start));
    type State = "head" | "fast_wait_nl" | "collect" | "skip";
    let state: State = skip ? "skip" : "head";
    let headLen = 0;
    const head = Buffer.allocUnsafe(AGY_STEP_HEAD_BYTES);
    let pendingFastStep = -1;
    let lineStartPos = start;
    let collectChunks: Buffer[] = [];
    let collectBytes = 0;

    const recordStep = (s: number | null, at: number) => {
      if (s === null || s > ceiling) return;
      if (s < minStep || s === minStep) {
        minStep = s;
        lastMinOffset = at;
      }
    };

    const parseJsonStep = (raw: Buffer): number | null => {
      if (!raw.includes("step_index")) return null;
      try {
        return agyStepIndex(obj(JSON.parse(raw.toString("utf8")) as unknown));
      } catch {
        return null;
      }
    };

    const finishLine = (atEof: boolean, curEndPos: number) => {
      if (state === "head") {
        if (headLen > 0) {
          const slice = head.subarray(0, headLen);
          const s = atEof ? parseJsonStep(slice) : (() => {
            const m = AGY_STEP_HEAD_RE.exec(slice.toString("utf8"));
            if (m) return Number(m[1]);
            return parseJsonStep(slice);
          })();
          recordStep(s, lineStartPos);
        }
      } else if (state === "fast_wait_nl") {
        if (!atEof) {
          if (pendingFastStep >= 0) recordStep(pendingFastStep, lineStartPos);
        } else if (curEndPos - lineStartPos <= AGY_STEP_LINE_CAP) {
          const len = curEndPos - lineStartPos;
          const tailBuf = Buffer.allocUnsafe(len);
          let off = 0;
          while (off < len) {
            const g = readSync(fd, tailBuf, off, len - off, lineStartPos + off);
            if (g <= 0) break;
            off += g;
          }
          recordStep(parseJsonStep(tailBuf.subarray(0, off)), lineStartPos);
        }
      } else if (state === "collect") {
        if (collectBytes > 0) {
          const s = parseJsonStep(collectChunks.length === 1 ? collectChunks[0]! : Buffer.concat(collectChunks, collectBytes));
          recordStep(s, lineStartPos);
        }
      }
      state = "head";
      headLen = 0;
      pendingFastStep = -1;
      collectChunks = [];
      collectBytes = 0;
    };

    let pos = start;
    while (pos < end) {
      const want = Math.min(buf.length, end - pos);
      const n = readSync(fd, buf, 0, want, pos);
      if (n <= 0) break;
      const view = buf.subarray(0, n);
      let i = 0;
      while (i < n) {
        const nl = view.indexOf(10, i);
        const segEnd = nl >= 0 ? nl : n;
        const hasNl = nl >= 0;
        if (state === "skip") {
          // Discard bytes until newline.
        } else if (state === "head") {
          const segLen = segEnd - i;
          const take = Math.min(AGY_STEP_HEAD_BYTES - headLen, segLen);
          if (take > 0) {
            view.copy(head, headLen, i, i + take);
            headLen += take;
          }
          if (headLen === AGY_STEP_HEAD_BYTES) {
            const m = AGY_STEP_HEAD_RE.exec(head.toString("utf8"));
            if (m) {
              pendingFastStep = Number(m[1]);
              state = "fast_wait_nl";
            } else {
              state = "collect";
              const headCopy = Buffer.from(head.subarray(0, headLen));
              collectChunks = [headCopy];
              collectBytes = headCopy.length;
              const remLen = segLen - take;
              if (remLen > 0) {
                if (collectBytes + remLen <= AGY_STEP_LINE_CAP) {
                  collectChunks.push(Buffer.from(view.subarray(i + take, segEnd)));
                  collectBytes += remLen;
                } else {
                  collectChunks = [];
                  collectBytes = 0;
                  state = "skip";
                }
              }
            }
          }
        } else if (state === "collect") {
          const segLen = segEnd - i;
          if (segLen > 0) {
            if (collectBytes + segLen <= AGY_STEP_LINE_CAP) {
              collectChunks.push(Buffer.from(view.subarray(i, segEnd)));
              collectBytes += segLen;
            } else {
              collectChunks = [];
              collectBytes = 0;
              state = "skip";
            }
          }
        }
        if (hasNl) {
          finishLine(false, pos + nl);
          lineStartPos = pos + nl + 1;
          i = nl + 1;
        } else {
          i = n;
        }
      }
      pos += n;
    }
    finishLine(true, pos);
  } finally {
    closeSync(fd);
  }
  return { minStep, lastMinOffset };
}

const AGY_HEAD_SPANS = [64 * 1024, 512 * 1024, 2 * 1024 * 1024, 8 * 1024 * 1024];

/** Reads the live branch's leading metadata (`startedAt`, `firstUser`) starting at `headOffset`, widening the window
 *  if the leading prompt line exceeds 64 KiB. */
function readAgyLiveHeadAt(
  path: string,
  headOffset: number,
  size: number,
  ceiling: number,
): { readonly startedAt?: number; readonly firstUser: string | null; readonly headMaxStep: number | null } {
  let lines: Json[] = [];
  for (const span of AGY_HEAD_SPANS) {
    const end = Math.min(size, headOffset + span);
    const slice = readJsonSlice(path, headOffset, end);
    if (slice.lines.length) {
      lines = pruneAgyLines(slice.lines, agyStepIndex, ceiling).kept;
      if (lines.length) break;
    }
    if (end >= size) break;
  }
  const startedLine = lines.find((l) => time(l.created_at) > 0);
  const userLine = lines.find((l) => userText(l) !== null);
  const startedAt = startedLine ? time(startedLine.created_at) : undefined;
  const firstUser = userLine ? userText(userLine) : null;
  const s1 = startedLine ? agyStepIndex(startedLine) : null;
  const s2 = userLine ? agyStepIndex(userLine) : null;
  const headMaxStep = s1 !== null && s2 !== null ? Math.max(s1, s2) : (s1 ?? s2);
  return { firstUser, headMaxStep, ...(startedAt ? { startedAt } : {}) };
}

type AgyTranscriptMeta = {
  readonly ino: number;
  readonly mtimeMs: number;
  readonly size: number;
  readonly dbStamp: string;
  readonly headMaxStep: number | null;
  readonly model?: string;
  readonly startedAt?: number;
  readonly firstUser: string | null;
  readonly lastText: string;
};
const AGY_META_CACHE = new Map<string, AgyTranscriptMeta>();
const AGY_META_CACHE_MAX = 512;

function agyTranscriptMeta(path: string): AgyTranscriptMeta | null {
  const effective = agyReadableTranscript(path);
  let st;
  try { st = statSync(effective); } catch { return null; }
  // Single atomic DB stat + summary lookup avoids TOCTOU mismatch between stamp and cached summary (#8143).
  const dbState = agyDbSummaryState(effective);
  const dbStamp = dbState.stamp;
  const cached = AGY_META_CACHE.get(effective);
  if (dbState.status !== "busy" && cached && cached.ino === st.ino && cached.mtimeMs === st.mtimeMs && cached.size === st.size && cached.dbStamp === dbStamp) {
    return cached;
  }
  const ceiling = dbState.status === "ok" ? dbState.summary.maxStepIdx : Infinity;
  const tailScan = readAgyLiveTail(
    effective,
    ceiling,
    (kept) => kept.some((l) => replyText(l) !== null) && kept.some((l) => !!str(l.model)),
  );
  const tail = [...tailScan.kept].reverse();

  let startedAt: number | undefined;
  let firstUser: string | null = null;
  let headMaxStep: number | null = null;
  if (ceiling < 0) {
    // Rewound to 0 steps: live branch is empty.
  } else if (tailScan.reachedStart) {
    const startedLine = tailScan.kept.find((l) => time(l.created_at) > 0);
    const userLine = tailScan.kept.find((l) => userText(l) !== null);
    startedAt = startedLine ? time(startedLine.created_at) : undefined;
    firstUser = userLine ? userText(userLine) : null;
    const s1 = startedLine ? agyStepIndex(startedLine) : null;
    const s2 = userLine ? agyStepIndex(userLine) : null;
    headMaxStep = s1 !== null && s2 !== null ? Math.max(s1, s2) : (s1 ?? s2);
  } else {
    // Live branch exceeds the tail scan window. On append-only growth, scan only the newly appended suffix to see if a
    // rewind superseded the cached head step; otherwise (cold start or superseded head), resolve the rightmost minimum
    // surviving step_index <= ceiling without full JSON parsing (#8155).
    let reused = false;
    let resolvedOffset = -1;
    if (cached && cached.ino === st.ino && st.size >= cached.size && cached.headMaxStep !== null && ceiling >= cached.headMaxStep) {
      if (st.size === cached.size) {
        reused = true;
      } else {
        const scanFrom = cached.size > 0 ? alignAgyLineBefore(effective, cached.size) : 0;
        const delta = scanAgyStepsInRange(effective, scanFrom, st.size, ceiling);
        if (delta.minStep > cached.headMaxStep) {
          reused = true;
        } else if (delta.lastMinOffset >= 0 && delta.minStep === 0) {
          resolvedOffset = delta.lastMinOffset;
        }
      }
    }
    if (reused && cached) {
      startedAt = cached.startedAt;
      firstUser = cached.firstUser;
      headMaxStep = cached.headMaxStep;
    } else {
      const headOffset = resolvedOffset >= 0 ? resolvedOffset : scanAgyStepsInRange(effective, 0, st.size, ceiling).lastMinOffset;
      if (headOffset >= 0) {
        const liveHead = readAgyLiveHeadAt(effective, headOffset, st.size, ceiling);
        startedAt = liveHead.startedAt;
        firstUser = liveHead.firstUser;
        headMaxStep = liveHead.headMaxStep;
      } else {
        const fallbackHead = pruneAgyLines(headLines(effective).map(obj), agyStepIndex, ceiling).kept;
        startedAt = fallbackHead.map((l) => time(l.created_at)).find((t) => t > 0);
        firstUser = fallbackHead.map(userText).find((t) => t !== null) ?? null;
      }
    }
  }
  let model = tail.map((l) => str(l.model)).find(Boolean);
  let lastText = tail.map(replyText).find((t) => t !== null) ?? "";
  // If a huge trailing tool block or rewound tail in `transcript_full.jsonl` pushed the latest reply out of the first pass, fall back to compact `transcript.jsonl`.
  if (effective !== path && ceiling >= 0 && (!lastText || !model)) {
    const compactScan = readAgyLiveTail(
      path,
      ceiling,
      (kept) => kept.some((l) => replyText(l) !== null) && kept.some((l) => !!str(l.model)),
    );
    const compactTail = [...compactScan.kept].reverse();
    if (!model) model = compactTail.map((l) => str(l.model)).find(Boolean);
    if (!lastText) lastText = compactTail.map(replyText).find((t) => t !== null) ?? "";
  }
  const entry: AgyTranscriptMeta = {
    ino: st.ino,
    mtimeMs: st.mtimeMs,
    size: st.size,
    dbStamp,
    headMaxStep,
    firstUser,
    lastText,
    ...(startedAt ? { startedAt } : {}),
    ...(model ? { model } : {}),
  };
  // Never poison the meta cache with an un-pruned fallback read while the SQLite DB is transiently locked (#8140).
  if (dbState.status !== "busy") {
    if (AGY_META_CACHE.size >= AGY_META_CACHE_MAX) {
      const first = AGY_META_CACHE.keys().next().value;
      if (first !== undefined) AGY_META_CACHE.delete(first);
    }
    AGY_META_CACHE.set(effective, entry);
  }
  return entry;
}

/** The conversations, the latest first. The title is the program's own; the latest reply and the model are read from
 *  the end of each one's transcript. Streams past deleted rows before applying `limit` (#5070). */
export function agySessions(home: string, limit: number): AgyFacts[] {
  if (limit <= 0) return [];
  return withDb(join(home, "conversation_summaries.db"), [] as AgyFacts[], (db) => {
    const stmt = db.prepare("SELECT conversation_id, title, preview, last_modified_time, workspace_uris FROM conversation_summaries WHERE parent_conversation_id = '' AND killed = 0 ORDER BY last_modified_time DESC");
    const out: AgyFacts[] = [];
    for (const r of stmt.iterate() as Iterable<Record<string, unknown>>) {
      const id = str(r.conversation_id), cwd = agyFolder(r.workspace_uris);
      // A conversation deleted here keeps its row in the index (the program's own to write): skipped before `limit`.
      if (!ID.test(id) || !cwd || !existsSync(join(home, "conversations", `${id}.db`))) continue;
      const meta = agyTranscriptMeta(agyTranscript(home, id));
      out.push({
        id,
        cwd,
        title: str(r.title).trim() || (meta?.firstUser ?? str(r.preview).trim()),
        lastText: meta?.lastText ?? "",
        updatedAt: agyTime(r.last_modified_time),
        ...(meta?.startedAt ? { startedAt: meta.startedAt } : {}),
        ...(meta?.model ? { model: meta.model } : {}),
      });
      if (out.length >= limit) break;
    }
    return out;
  });
}

/** One conversation's row, whether or not the list reaches it. */
export function agyFacts(home: string, id: string): AgyFacts | null {
  if (!ID.test(id)) return null;
  return withDb(join(home, "conversation_summaries.db"), null as AgyFacts | null, (db) => {
    const r = db.prepare("SELECT conversation_id, title, preview, last_modified_time, workspace_uris FROM conversation_summaries WHERE conversation_id = ?").get(id) as Record<string, unknown> | undefined;
    const cwd = r ? agyFolder(r.workspace_uris) : "";
    if (!r || !cwd) return null;
    const compact = agyTranscript(home, id);
    const effective = agyReadableTranscript(compact);
    const dbSummary = agyDbSummary(effective);
    const ceiling = dbSummary ? dbSummary.maxStepIdx : Infinity;
    const tailScan = readAgyLiveTail(
      effective,
      ceiling,
      (kept) => kept.some((l) => replyText(l) !== null) && kept.some((l) => !!str(l.model)),
    );
    const tail = [...tailScan.kept].reverse();
    let model = tail.map((l) => str(l.model)).find(Boolean);
    let lastText = tail.map(replyText).find((t) => t !== null) ?? "";
    if (effective !== compact && ceiling >= 0 && (!lastText || !model)) {
      const compactTail = [...readAgyLiveTail(
        compact,
        ceiling,
        (kept) => kept.some((l) => replyText(l) !== null) && kept.some((l) => !!str(l.model)),
      ).kept].reverse();
      if (!model) model = compactTail.map((l) => str(l.model)).find(Boolean);
      if (!lastText) lastText = compactTail.map(replyText).find((t) => t !== null) ?? "";
    }
    return { id, cwd, title: str(r.title).trim() || str(r.preview).trim(), lastText, updatedAt: agyTime(r.last_modified_time), ...(model ? { model } : {}) };
  });
}

// ── A turn that ended on an error ───────────────────────────────────────────────────────────────────────────────────

/** The step a turn that ended on an error leaves in the conversation's file (`steps.step_type`; agy 1.5.18). */
const ERROR_STEP = 17;
/** The error steps read, the latest last: more is not shown. */
const ERRORS_READ = 50;

export type AgyError = { /** Its step, the transcript's `step_index` beside it. */ readonly n: number; /** When it was written (ms). */ readonly at: number; readonly text: string;
  /** A turn you stopped (Esc, an ACP cancel): written as an error step too, `API error (attempt 1): context canceled by
   *  user` (1.5.18) — an `Interrupted` note, not a failed turn. */
  readonly cancelled?: true };

/** Protobuf's fields, as `[field, value]`: a number for a varint, bytes for anything length-delimited. Throws on what
 *  is not protobuf. */
function protoFields(b: Uint8Array): [number, number | Uint8Array][] {
  const out: [number, number | Uint8Array][] = [];
  let i = 0;
  const varint = (): number => {
    let v = 0, mul = 1;
    for (let k = 0; k < 10; k++) {
      if (i >= b.length) throw new Error("short");
      const c = b[i++]!;
      v += (c & 0x7f) * mul;
      if (c < 0x80) return v;
      mul *= 128;
    }
    throw new Error("varint");
  };
  while (i < b.length) {
    const key = varint(), field = Math.floor(key / 8), wire = key % 8;
    if (wire === 0) out.push([field, varint()]);
    else if (wire === 2) { const n = varint(); if (i + n > b.length) throw new Error("short"); out.push([field, b.subarray(i, i + n)]); i += n; }
    else if (wire === 1) i += 8;
    else if (wire === 5) i += 4;
    else throw new Error("wire");
  }
  return out;
}
const field = (b: Uint8Array, n: number): Uint8Array | null => { const f = protoFields(b).find(([k, v]) => k === n && typeof v !== "number"); return f ? (f[1] as Uint8Array) : null; };
const number = (b: Uint8Array, n: number): number => { const f = protoFields(b).find(([k, v]) => k === n && typeof v === "number"); return f ? (f[1] as number) : 0; };

/** An error step's words: `Error: 400 <the API's message>` where its detail has that shape (`… Error 400, Message: …,
 *  Status: …`), else the detail without the program's own lead-in (`agent executor error: …: `), else its headline.
 *  The payload (seen): 5 its metadata (1 when: seconds, nanos), 24 → 3 the error (1 headline, 2 detail, 7 status). */
export function agyErrorOf(payload: Uint8Array): { at: number; text: string; cancelled?: true } | null {
  try {
    const error = field(field(payload, 24) ?? new Uint8Array(), 3);
    if (!error) return null;
    const words = (n: number) => { const b = field(error, n); return b ? new TextDecoder().decode(b).trim() : ""; };
    const detail = words(2).split("\n")[0]!.trim(), headline = words(1);
    const api = /\bError (\d{3}), Message: ([\s\S]*?)(?:, Status: [^,]*)?(?:, Details: .*)?$/.exec(detail);
    const said = api ? `${api[1]} ${api[2]!.trim()}` : detail.replace(/^(?:[a-z][a-z ]*: )+/, "") || headline;
    const when = field(field(payload, 5) ?? new Uint8Array(), 1);
    const at = when ? number(when, 1) * 1000 + Math.floor(number(when, 2) / 1e6) : 0;
    if (/\bcontext canceled by user\b/.test(detail)) return { at, text: "Interrupted", cancelled: true };
    return { at, text: errorNote(said) };
  } catch {
    return null;
  }
}

/** A conversation's error steps, the latest last (none where its file cannot be read). */
export function agyErrors(home: string, id: string, limit = ERRORS_READ): AgyError[] {
  if (!ID.test(id)) return [];
  return withDb(join(home, "conversations", `${id}.db`), [] as AgyError[], (db) => {
    const rows = db.prepare("SELECT idx, step_payload FROM steps WHERE step_type = ? ORDER BY idx DESC LIMIT ?").all(ERROR_STEP, limit) as { idx: number; step_payload: Uint8Array | null }[];
    return rows.reverse().flatMap((r) => {
      const e = r.step_payload ? agyErrorOf(r.step_payload) : null;
      return e ? [{ n: Number(r.idx), ...e }] : [];
    });
  });
}

/** The last `limit` messages: prompts, replies, and a line for each step that is a tool's. */
export function agyMessages(home: string, id: string, limit: number, chars = MESSAGE_CHARS): SessionMessage[] {
  return ID.test(id) ? agyMessagesIn(agyTranscript(home, id), limit, chars) : [];
}

function parseAgyMessages(lines: readonly Json[], chars: number): SessionMessage[] {
  const out: SessionMessage[] = [];
  for (const line of lines) {
    const ts = time(line.created_at), at = typeof line.step_index === "number" ? line.step_index : undefined;
    const where = at === undefined ? {} : { at };
    const user = userText(line);
    if (user) { out.push({ role: "user", text: clipText(user, chars), ts, ...where }); continue; }
    const reply = replyText(line);
    if (reply) out.push({ role: "assistant", text: clipText(reply, chars), ts, ...where });
    // The tools a reply calls, each a line of its own; what a tool answered (`GENERIC`) is not shown beside them.
    const calls = line.type === "PLANNER_RESPONSE" ? agyToolCalls(line) : [];
    for (const call of calls) out.push({ role: "tool", tool: call.tool, text: clipText(call.text, chars), ts, ...where });
    if (reply || calls.length) continue;
    const type = str(line.type);
    // Any other step of a tool's: its kind as the program names it (`RUN_COMMAND`, `VIEW_FILE`, …) and what it says.
    if (type && type !== "USER_INPUT" && type !== "PLANNER_RESPONSE" && type !== "GENERIC" && str(line.source) !== "SYSTEM") {
      out.push({ role: "tool", tool: type.toLowerCase(), text: clipText(str(line.content), chars), ts, ...where });
    }
  }
  return out;
}

/** The same, from a transcript's own file (upgrading compact `transcript.jsonl` to `transcript_full.jsonl` when present). */
export function agyMessagesIn(path: string, limit: number, chars = MESSAGE_CHARS): SessionMessage[] {
  const effective = agyReadableTranscript(path);
  const dbState = agyDbSummaryState(effective);
  const ceiling = dbState.status === "ok" ? dbState.summary.maxStepIdx : Infinity;
  const need = Math.max(1, limit);
  const live = readAgyLiveTail(effective, ceiling, (kept) => parseAgyMessages(kept, chars).length >= need);
  let out = parseAgyMessages(live.kept, chars);
  // If a huge trailing GENERIC tool output or rewound tail in `transcript_full.jsonl` yielded nothing, fall back to compact `transcript.jsonl`.
  if (!out.length && effective !== path && ceiling >= 0) {
    out = parseAgyMessages(readAgyLiveTail(path, ceiling, (kept) => parseAgyMessages(kept, chars).length >= need).kept, chars);
  }
  return (dbState.status === "busy" ? out : withErrors(out, effective)).slice(-limit);
}

/** The error steps of the conversation whose transcript is `path` (`<home>/brain/<id>/.system_generated/logs/…`), each
 *  a note in its place among the transcript's steps (its step's number beside theirs); none before what was read. */
function withErrors(out: SessionMessage[], path: string): SessionMessage[] {
  const brain = dirname(dirname(dirname(dirname(path))));
  const id = basename(dirname(dirname(dirname(path))));
  if (basename(brain) !== "brain" || !ID.test(id)) return out;
  const first = out.find((m) => m.at !== undefined)?.at ?? 0;
  const errors = agyErrors(dirname(brain), id).filter((e) => e.n >= first);
  if (!errors.length) return out;
  const notes: SessionMessage[] = errors.map((e) => ({ role: "note", text: e.text, ts: e.at, at: e.n }));
  return [...out, ...notes].map((m, i) => ({ m, i })).sort((a, b) => (a.m.at ?? -1) - (b.m.at ?? -1) || a.i - b.i).map((x) => x.m);
}

/** Whether its record is being written now: the index says when it was last touched, the transcript may be newer. */
export function agyTouched(home: string, id: string): number {
  let latest = 0;
  for (const p of [agyFullTranscript(home, id), agyTranscript(home, id)]) {
    try { latest = Math.max(latest, statSync(p).mtimeMs); } catch { /* absent */ }
  }
  return latest;
}

/** A conversation gone: its own file, its folder of artefacts and transcript, its title and its presence mark. The
 *  index is the program's own to write (it is open while the program runs): its row is left, and the list skips a
 *  conversation whose file is gone. Answers whether anything was there. */
export function agyDelete(home: string, id: string): boolean {
  if (!ID.test(id)) return false;
  const targets = [join(home, "conversations", `${id}.db`), join(home, "conversations", `${id}.db-wal`), join(home, "conversations", `${id}.db-shm`),
    join(home, "brain", id), join(home, "annotations", `${id}.pbtxt`), join(home, "presence", `${id}.lock`)];
  let found = false;
  for (const path of targets) {
    if (!existsSync(path)) continue;
    found = true;
    rmSync(path, { recursive: true, force: true });
  }
  return found;
}

/** A conversation the index still lists is there while its own file is. */
export function agyExists(home: string, id: string): boolean {
  return ID.test(id) && existsSync(join(home, "conversations", `${id}.db`));
}

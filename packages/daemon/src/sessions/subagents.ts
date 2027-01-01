/** Sub-agent discovery and metadata across all five subagent-capable harnesses (Claude Code, Codex, Antigravity,
 *  OpenCode, Grok; #5887). Strictly scoped to direct and nested descendants of a parent session id so an arbitrary
 *  unrelated session id can never be resolved through a parent's subagent routes. */

import { existsSync, lstatSync, readdirSync, readFileSync, statSync } from "node:fs";
import { dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { OWN_OPENCODE_AGENTS } from "../core/probes.js";
import { agyFolder, agyPrompt, agyReadableTranscript, agyTime, agyTranscript } from "./agy.js";
import { GROK_RECORD, grokChildren, grokLiveTailLines } from "./grok.js";
import { headLines, isTypedText, obj, str, tailLines, time, unwrapPastes, type Json } from "./jsonl.js";
import { oneLine } from "./types.js";

export type SubagentStatus = "running" | "done" | "error";

export type SubagentActivity = {
  readonly tool: string;
  readonly target: string;
  readonly note?: string;
};

export type SubagentSummary = {
  readonly id: string;
  readonly parentId: string;
  /** Same-turn / same-wave grouping key under `parentId` so modal tabs scope to sibling dispatches rather than the entire session history (#5984). */
  readonly batchId?: string;
  readonly name: string;
  readonly type: string;
  readonly status: SubagentStatus;
  readonly startedAt: number;
  readonly updatedAt: number;
  readonly steps?: number;
  readonly summary?: string;
  readonly model?: string;
  readonly activity?: SubagentActivity | null;
};

export type ResolvedSubagent = {
  readonly info: SubagentSummary;
  /** On-disk transcript file path (undefined for OpenCode which lives in SQLite). */
  readonly path?: string;
  readonly cwd: string;
};

/** Safe sub-agent id token (never a path segment or traversal). */
export const SUBAGENT_ID = /^[A-Za-z0-9_-]{1,80}$/;
const AGY_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
/** Disk-inferred live window when the parent terminal is idle/detached (25 s). */
export const DISK_LIVE_MS = 25_000;
/** Disk-inferred live window while the parent terminal is actively busy (15 min: long test/build tool calls). */
export const BUSY_LIVE_MS = 15 * 60_000;
/** Codex scan window for active-subagent polling: keeps multi-hour parent→nested-child chains intact. */
export const CODEX_ACTIVE_SCAN_MS = 24 * 3600_000;
const MAX_DEPTH = 8;
const MAX_SUBAGENTS = 100;
const SUMMARY_CHARS = 160;
const NAME_CHARS = 96;
const BUSY_MS = 1_500;
const CODEX_SCAN_AGE_MS = 90 * 24 * 3600_000;
/** Full-transcript scan limit for cached parent turn/hint indexing (64 MiB); larger files fall back to head+tail (#5984). */
const FULL_SCAN_MAX_BYTES = 64 * 1024 * 1024;
const HINT_CACHE_MAX = 128;
/** Time gap used to cluster same-wave sibling subagents for harnesses without explicit parent turn ids (#5984). */
const WAVE_GAP_MS = 90_000;

/** Clusters subagents lacking an explicit `batchId` into per-parent time waves (`wave:<n>`) based on `startedAt` gaps (#5984). */
function withWaveBatchIds(items: ResolvedSubagent[]): ResolvedSubagent[] {
  const byParent = new Map<string, ResolvedSubagent[]>();
  for (const item of items) {
    if (item.info.batchId || item.info.startedAt <= 0) continue;
    const list = byParent.get(item.info.parentId);
    if (list) list.push(item); else byParent.set(item.info.parentId, [item]);
  }
  const assigned = new Map<string, string>();
  for (const group of byParent.values()) {
    const sorted = [...group].sort((a, b) => a.info.startedAt - b.info.startedAt || a.info.id.localeCompare(b.info.id));
    let wave = 0;
    let prevStart = -Infinity;
    for (const item of sorted) {
      if (wave === 0 || item.info.startedAt - prevStart > WAVE_GAP_MS) wave++;
      assigned.set(item.info.id, `wave:${wave}`);
      prevStart = item.info.startedAt;
    }
  }
  if (!assigned.size) return items;
  return items.map((item) => {
    const batchId = assigned.get(item.info.id);
    return batchId ? { ...item, info: { ...item.info, batchId } } : item;
  });
}

function safeEntries(dir: string): { name: string; isDir: boolean; isFile: boolean }[] {
  try {
    return readdirSync(dir, { withFileTypes: true }).map((e) => ({ name: e.name, isDir: e.isDirectory(), isFile: e.isFile() }));
  } catch {
    return [];
  }
}

function readJson(path: string): Json {
  try { return obj(JSON.parse(readFileSync(path, "utf8"))); } catch { return {}; }
}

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
    try { db?.close(); } catch { /* closed */ }
  }
}

function clipName(text: string, fallback: string): string {
  const clean = oneLine(text, NAME_CHARS);
  return clean || fallback;
}

function summaryProp(text: string): { readonly summary: string } | Record<string, never> {
  const clean = oneLine(text, SUMMARY_CHARS);
  return clean ? { summary: clean } : {};
}

function argStr(v: unknown): string {
  if (typeof v !== "string") return "";
  try { const parsed: unknown = JSON.parse(v); return typeof parsed === "string" ? parsed : v; } catch { return v; }
}

// ---------------------------------------------------------------------------------------------------------------------
// 1. Claude Code (`<project>/<parentId>/subagents/agent-<id>.jsonl` + `.meta.json`)
// ---------------------------------------------------------------------------------------------------------------------

function claudeContent(line: Json): Json[] {
  const c = obj(line.message).content;
  return Array.isArray(c) ? c.map(obj) : typeof c === "string" ? [{ type: "text", text: c }] : [];
}

function claudePrompt(line: Json): string | null {
  if (line.type !== "user" || line.isMeta) return null;
  const text = unwrapPastes(claudeContent(line).map((p) => (p.type === "text" ? str(p.text) : "")).join("\n")).trim();
  return isTypedText(text) ? text : null;
}

function claudeToolHint(name: string, input: Json): SubagentActivity {
  const target = str(input.file_path) || str(input.path) || str(input.command) || str(input.pattern) || str(input.query) || str(input.url) || str(input.description);
  const note = str(input.description);
  return { tool: name, target: oneLine(target, 120), ...(note && note !== target ? { note: oneLine(note, 120) } : {}) };
}

const CLAUDE_BATCH_CACHE = new Map<string, { readonly mtime: number; readonly size: number; readonly batches: ReadonlyMap<string, string> }>();

/** Maps Claude Code child `agentId` → parent turn key (`turn:<n>`) from the parent transcript (cached by mtime+size; #5984). */
function claudeBatchIds(parentPath: string): ReadonlyMap<string, string> {
  if (!existsSync(parentPath)) return new Map();
  let st;
  try { st = statSync(parentPath); } catch { return new Map(); }
  const hit = CLAUDE_BATCH_CACHE.get(parentPath);
  if (hit && hit.mtime === st.mtimeMs && hit.size === st.size) return hit.batches;

  const batches = new Map<string, string>();
  const scanLines = (lines: Iterable<Json>) => {
    let turn = 0;
    for (const l of lines) {
      if (l.type !== "user") continue;
      if (!l.isMeta && claudePrompt(l) !== null) turn++;
      const aid = str(obj(l.toolUseResult).agentId).trim();
      if (aid && SUBAGENT_ID.test(aid)) batches.set(aid, `turn:${turn}`);
    }
  };
  if (st.size <= FULL_SCAN_MAX_BYTES) {
    try {
      const text = readFileSync(parentPath, "utf8");
      let turn = 0;
      for (const raw of text.split("\n")) {
        if (!raw || !raw.includes('"user"')) continue;
        let l: Json;
        try { l = obj(JSON.parse(raw)); } catch { continue; }
        if (l.type !== "user") continue;
        if (!l.isMeta && claudePrompt(l) !== null) turn++;
        const aid = str(obj(l.toolUseResult).agentId).trim();
        if (aid && SUBAGENT_ID.test(aid)) batches.set(aid, `turn:${turn}`);
      }
    } catch { /* unreadable */ }
  } else {
    scanLines([...headLines(parentPath).map(obj), ...tailLines(parentPath).map(obj)]);
  }

  if (CLAUDE_BATCH_CACHE.size >= HINT_CACHE_MAX) {
    const oldest = CLAUDE_BATCH_CACHE.keys().next().value;
    if (oldest !== undefined) CLAUDE_BATCH_CACHE.delete(oldest);
  }
  CLAUDE_BATCH_CACHE.set(parentPath, { mtime: st.mtimeMs, size: st.size, batches });
  return batches;
}

export function claudeSubagents(parentPath: string, parentId: string, cwd: string): ResolvedSubagent[] {
  const dir = join(dirname(parentPath), parentId, "subagents");
  const batches = claudeBatchIds(parentPath);
  const out: ResolvedSubagent[] = [];
  for (const entry of safeEntries(dir)) {
    if (!entry.isFile || !entry.name.startsWith("agent-") || !entry.name.endsWith(".jsonl")) continue;
    const id = entry.name.slice("agent-".length, -".jsonl".length);
    if (!SUBAGENT_ID.test(id)) continue;
    const path = join(dir, entry.name);
    let st;
    try { st = statSync(path); } catch { continue; }
    const meta = readJson(join(dir, `agent-${id}.meta.json`));
    const head = headLines(path).map(obj);
    const tail = tailLines(path).map(obj);
    const last = [...tail].reverse();

    const firstPrompt = head.map(claudePrompt).find((t) => t !== null) ?? "";
    const model = last.map((l) => (l.type === "assistant" ? str(obj(l.message).model) : "")).find((m) => m && !m.startsWith("<"));
    let summary = "";
    let status: SubagentStatus = "done";
    let steps = 0;
    let lastActivity: SubagentActivity | null = null;
    for (const l of tail) {
      if (l.type !== "assistant") continue;
      for (const p of claudeContent(l)) if (p.type === "tool_use") steps++;
    }
    for (const l of last) {
      if (l.type !== "assistant") continue;
      if (l.isApiErrorMessage === true) {
        status = "error";
        summary = claudeContent(l).map((p) => (p.type === "text" ? str(p.text) : "")).join(" ").trim();
        break;
      }
      const text = claudeContent(l).map((p) => (p.type === "text" ? str(p.text) : "")).join(" ").trim();
      if (text) { summary = text; break; }
      const tool = [...claudeContent(l)].reverse().find((p) => p.type === "tool_use");
      if (tool && str(tool.name)) {
        lastActivity = claudeToolHint(str(tool.name), obj(tool.input));
        summary = [lastActivity.tool, lastActivity.target].filter(Boolean).join(" ");
        break;
      }
    }
    const startedAt = Math.round(head.map((l) => time(l.timestamp)).find((t) => t > 0) || st.birthtimeMs || st.ctimeMs || st.mtimeMs);
    const updatedAt = Math.round(Math.max(last.map((l) => time(l.timestamp)).find((t) => t > 0) || 0, st.mtimeMs));
    const type = str(meta.agentType) || "subagent";
    const name = clipName(str(meta.description) || firstPrompt || type, id);
    const batchId = batches.get(id);
    out.push({
      path,
      cwd: str(last.find((l) => str(l.cwd))?.cwd) || cwd,
      info: {
        id, parentId, ...(batchId ? { batchId } : {}), name, type, status,
        startedAt: Math.min(startedAt, updatedAt), updatedAt,
        ...(steps > 0 ? { steps } : {}),
        ...summaryProp(summary),
        ...(model ? { model } : {}),
        ...(lastActivity ? { activity: lastActivity } : {}),
      },
    });
    if (out.length >= MAX_SUBAGENTS) break;
  }
  return withWaveBatchIds(out.sort((a, b) => a.info.startedAt - b.info.startedAt || a.info.id.localeCompare(b.info.id)));
}

// ---------------------------------------------------------------------------------------------------------------------
// 2. Codex (`rollout-*.jsonl` with `session_meta.payload.source.subagent.thread_spawn.parent_thread_id`)
// ---------------------------------------------------------------------------------------------------------------------

type CodexSubCached = {
  readonly mtime: number;
  readonly size: number;
  readonly entry: {
    readonly id: string;
    readonly parentId: string;
    readonly path: string;
    readonly cwd: string;
    readonly name: string;
    readonly type: string;
    readonly status: SubagentStatus;
    readonly finished: boolean;
    readonly startedAt: number;
    readonly updatedAt: number;
    readonly steps: number;
    readonly summary?: string;
    readonly model?: string;
    readonly activity?: SubagentActivity | null;
  } | null;
};

/** Actual sub-agent rollout cache (LRU, `#6374` #4): isolated from normal rollouts so regular threads never evict sub-agents. */
const CODEX_SUB_CACHE = new Map<string, { readonly mtime: number; readonly size: number; readonly entry: NonNullable<CodexSubCached["entry"]> }>();
const CODEX_SUB_CACHE_MAX = 4_000;
/** Compact negative cache for non-subagent rollout files (only `{ mtime, size }`, `#6374` #4). */
const CODEX_NON_SUB_CACHE = new Map<string, { readonly mtime: number; readonly size: number }>();
const CODEX_NON_SUB_CACHE_MAX = 20_000;
/** Short-TTL shared parent-index cache for concurrent background `activeSubagents` polls (`#6374` #1). */
const CODEX_SCAN_SHARE = new Map<string, { readonly at: number; readonly byParent: Map<string, NonNullable<CodexSubCached["entry"]>[]> }>();

function lookupCodexSubCache(path: string, mtime: number, size: number): { readonly hit: true; readonly entry: CodexSubCached["entry"] } | { readonly hit: false } {
  const pos = CODEX_SUB_CACHE.get(path);
  if (pos && pos.mtime === mtime && pos.size === size) {
    CODEX_SUB_CACHE.delete(path);
    CODEX_SUB_CACHE.set(path, pos);
    return { hit: true, entry: pos.entry };
  }
  const neg = CODEX_NON_SUB_CACHE.get(path);
  if (neg && neg.mtime === mtime && neg.size === size) {
    CODEX_NON_SUB_CACHE.delete(path);
    CODEX_NON_SUB_CACHE.set(path, neg);
    return { hit: true, entry: null };
  }
  return { hit: false };
}

function storeCodexSubCache(path: string, mtime: number, size: number, entry: CodexSubCached["entry"]): void {
  if (entry) {
    CODEX_NON_SUB_CACHE.delete(path);
    if (CODEX_SUB_CACHE.has(path)) CODEX_SUB_CACHE.delete(path);
    else if (CODEX_SUB_CACHE.size >= CODEX_SUB_CACHE_MAX) {
      const oldest = CODEX_SUB_CACHE.keys().next().value;
      if (oldest !== undefined) CODEX_SUB_CACHE.delete(oldest);
    }
    CODEX_SUB_CACHE.set(path, { mtime, size, entry });
  } else {
    CODEX_SUB_CACHE.delete(path);
    if (CODEX_NON_SUB_CACHE.has(path)) CODEX_NON_SUB_CACHE.delete(path);
    else if (CODEX_NON_SUB_CACHE.size >= CODEX_NON_SUB_CACHE_MAX) {
      const oldest = CODEX_NON_SUB_CACHE.keys().next().value;
      if (oldest !== undefined) CODEX_NON_SUB_CACHE.delete(oldest);
    }
    CODEX_NON_SUB_CACHE.set(path, { mtime, size });
  }
}

function parseCodexSubEntry(path: string, mtime: number, size: number, born: number): CodexSubCached["entry"] {
  let entry: CodexSubCached["entry"] = null;
  try {
    const head = headLines(path).map(obj);
    const meta = obj(head.find((l) => l.type === "session_meta")?.payload);
    const spawn = obj(obj(obj(meta.source).subagent).thread_spawn);
    const parentId = str(spawn.parent_thread_id);
    const id = str(meta.id) || str(meta.session_id);
    const isSub = str(meta.thread_source) === "subagent" || Boolean(obj(meta.source).subagent);
    if (isSub && parentId && id && SUBAGENT_ID.test(id)) {
      const tail = tailLines(path).map(obj);
      const last = [...tail].reverse();
      const firstPrompt = head
        .filter((l) => l.type === "response_item")
        .map((l) => obj(l.payload))
        .filter((p) => p.type === "message" && p.role === "user")
        .map((p) => (Array.isArray(p.content) ? p.content.map((x) => str(obj(x).text)).join(" ").trim() : ""))
        .find((t) => isTypedText(t)) ?? "";

      const model = last.map((l) => (l.type === "turn_context" ? str(obj(l.payload).model) : "")).find(Boolean);
      const cwd = last.map((l) => (l.type === "turn_context" ? str(obj(l.payload).cwd) : "")).find(Boolean) || str(meta.cwd);
      let steps = 0;
      let summary = "";
      let activity: SubagentActivity | null = null;
      let finished = false;
      let status: SubagentStatus = "done";

      for (const l of tail) {
        if (l.type === "event_msg" && obj(l.payload).type === "item_completed") {
          const kind = str(obj(obj(l.payload).item).type);
          if (kind && kind !== "UserMessage" && kind !== "AgentMessage") steps++;
        } else if (l.type === "response_item") {
          const pt = str(obj(l.payload).type);
          if (pt === "function_call" || pt === "custom_tool_call" || pt === "local_shell_call") steps++;
        }
      }

      for (const l of last) {
        if (l.type === "event_msg") {
          const ev = obj(l.payload);
          if (ev.type === "task_complete") {
            finished = true;
            if (ev.error) {
              status = "error";
              summary = str(obj(ev.error).message) || (typeof ev.error === "string" ? ev.error : "Error");
            }
            break;
          }
          if (ev.type === "turn_aborted") {
            finished = true;
            break;
          }
          // A newer turn began or produced items after any older `task_complete`: stop so old terminal markers never
          // overwrite an active multi-turn sub-agent (#5928).
          if (ev.type === "task_started" || ev.type === "item_completed") break;
        }
        if (l.type === "response_item") {
          const pt = str(obj(l.payload).type);
          if (pt === "message" || pt === "function_call" || pt === "custom_tool_call" || pt === "local_shell_call" || pt === "function_call_output") break;
        }
      }

      for (const l of last) {
        if (summary) break;
        if (l.type === "response_item") {
          const p = obj(l.payload);
          if (p.type === "message" && p.role === "assistant") {
            const text = (Array.isArray(p.content) ? p.content.map((x) => str(obj(x).text)).join(" ") : "").trim();
            if (text) { summary = text; break; }
          }
          if (p.type === "function_call" || p.type === "custom_tool_call" || p.type === "local_shell_call") {
            const tool = str(p.name) || "shell";
            const target = str(p.arguments) || str(p.input);
            activity = { tool, target: oneLine(target, 120) };
            summary = [tool, activity.target].filter(Boolean).join(" ");
            break;
          }
        }
        if (l.type === "event_msg" && obj(l.payload).type === "item_completed") {
          const item = obj(obj(l.payload).item);
          if (item.type === "AgentMessage") {
            const text = (Array.isArray(item.content) ? item.content.map((x) => str(obj(x).text)).join(" ") : str(item.text)).trim();
            if (text) { summary = text; break; }
          }
          if (item.type === "CommandExecution") {
            const cmd = str(item.command);
            activity = { tool: "shell", target: oneLine(cmd, 120) };
            summary = oneLine(cmd, SUMMARY_CHARS);
            break;
          }
        }
      }

      const startedAt = Math.round(head.map((l) => time(l.timestamp)).find((t) => t > 0) || born || mtime);
      const updatedAt = Math.round(Math.max(last.map((l) => time(l.timestamp)).find((t) => t > 0) || 0, mtime));
      const pathSlug = str(spawn.agent_path).split("/").filter(Boolean).pop() ?? "";
      const nick = str(spawn.agent_nickname) || str(meta.agent_nickname);
      const role = str(spawn.agent_role) || str(meta.agent_role);
      const label = [nick, pathSlug && pathSlug !== nick ? pathSlug : ""].filter(Boolean).join(" · ") || firstPrompt || id;
      entry = {
        id, parentId, path, cwd,
        name: clipName(label, id),
        type: role || "subagent",
        status, finished,
        startedAt: Math.min(startedAt, updatedAt), updatedAt,
        steps,
        ...summaryProp(summary),
        ...(model ? { model } : {}),
        ...(activity ? { activity } : {}),
      };
    }
  } catch { entry = null; }

  storeCodexSubCache(path, mtime, size, entry);
  return entry;
}

function codexSubParentIndex(roots: readonly string[], now: number, maxAgeMs: number, shareTtlMs: number): Map<string, NonNullable<CodexSubCached["entry"]>[]> {
  const key = shareTtlMs > 0 ? `${maxAgeMs}\0${roots.join("\0")}` : "";
  if (key) {
    const shared = CODEX_SCAN_SHARE.get(key);
    if (shared && now - shared.at >= 0 && now - shared.at < shareTtlMs) return shared.byParent;
  }

  // Two-pass lookup (#6374 #4): collect candidates first, consume all cache hits BEFORE parsing/inserting misses so
  // fixed-order directory walks never thrash the cache even above the entry cap.
  const candidates: { readonly p: string; readonly mtime: number; readonly size: number; readonly born: number }[] = [];
  const walk = (dir: string, left: number) => {
    for (const e of safeEntries(dir)) {
      const p = join(dir, e.name);
      if (left > 0) {
        if (e.isDir) walk(p, left - 1);
        continue;
      }
      if (!e.isFile || !e.name.startsWith("rollout-") || !e.name.endsWith(".jsonl")) continue;
      let st;
      try { st = statSync(p); } catch { continue; }
      if (now - st.mtimeMs > maxAgeMs) continue;
      candidates.push({ p, mtime: st.mtimeMs, size: st.size, born: st.birthtimeMs || st.ctimeMs });
    }
  };
  for (const root of roots) walk(root, 3);

  const bestById = new Map<string, NonNullable<CodexSubCached["entry"]>>();
  const misses: typeof candidates = [];
  const record = (sub: CodexSubCached["entry"]) => {
    if (!sub) return;
    const prev = bestById.get(sub.id);
    if (!prev || sub.updatedAt > prev.updatedAt) bestById.set(sub.id, sub);
  };
  for (const c of candidates) {
    const got = lookupCodexSubCache(c.p, c.mtime, c.size);
    if (got.hit) record(got.entry);
    else misses.push(c);
  }
  // Parse oldest misses first so Map FIFO eviction keeps the newest files resident if total files exceed CODEX_NON_SUB_CACHE_MAX.
  if (misses.length > 1) misses.sort((a, b) => a.mtime - b.mtime);
  for (const c of misses) {
    record(parseCodexSubEntry(c.p, c.mtime, c.size, c.born));
  }

  const byParent = new Map<string, NonNullable<CodexSubCached["entry"]>[]>();
  for (const sub of bestById.values()) {
    const arr = byParent.get(sub.parentId);
    if (arr) arr.push(sub); else byParent.set(sub.parentId, [sub]);
  }
  if (key) {
    if (CODEX_SCAN_SHARE.size >= 16) CODEX_SCAN_SHARE.clear();
    CODEX_SCAN_SHARE.set(key, { at: now, byParent });
  }
  return byParent;
}

export function codexSubagents(roots: readonly string[], rootId: string, cwd: string, now: number, parentBusy = false, maxAgeMs = CODEX_SCAN_AGE_MS, shareTtlMs = 0): ResolvedSubagent[] {
  const byParent = codexSubParentIndex(roots, now, maxAgeMs, shareTtlMs);

  const out: ResolvedSubagent[] = [];
  const seen = new Set<string>([rootId]);
  let frontier = [rootId];
  for (let depth = 0; depth < MAX_DEPTH && frontier.length && out.length < MAX_SUBAGENTS; depth++) {
    const next: string[] = [];
    for (const pid of frontier) {
      const children = (byParent.get(pid) ?? []).sort((a, b) => a.startedAt - b.startedAt || a.id.localeCompare(b.id));
      for (const c of children) {
        if (seen.has(c.id)) continue;
        seen.add(c.id);
        next.push(c.id);
        const liveWindow = parentBusy ? BUSY_LIVE_MS : DISK_LIVE_MS;
        const live = !c.finished && c.status !== "error" && now - c.updatedAt < liveWindow;
        out.push({
          path: c.path,
          cwd: c.cwd || cwd,
          info: {
            id: c.id, parentId: c.parentId, name: c.name, type: c.type,
            status: live ? "running" : c.status,
            startedAt: c.startedAt, updatedAt: c.updatedAt,
            ...(c.steps > 0 ? { steps: c.steps } : {}),
            ...(c.summary ? { summary: c.summary } : {}),
            ...(c.model ? { model: c.model } : {}),
            ...(live && c.activity ? { activity: c.activity } : {}),
          },
        });
        if (out.length >= MAX_SUBAGENTS) break;
      }
      if (out.length >= MAX_SUBAGENTS) break;
    }
    frontier = next;
  }
  return withWaveBatchIds(out);
}

// ---------------------------------------------------------------------------------------------------------------------
// 3. Antigravity (`conversation_summaries.db` `parent_conversation_id` + `brain/<id>/.../transcript.jsonl`)
// ---------------------------------------------------------------------------------------------------------------------

type AgyInvokeHint = { readonly role: string; readonly typeName: string; readonly prompt: string; readonly batchId: string };
const AGY_HINTS_CACHE = new Map<string, { readonly mtime: number; readonly size: number; readonly hints: ReadonlyMap<string, AgyInvokeHint> }>();

/** Extracts a concise task line from an Agy child transcript's first `USER_INPUT` or `SYSTEM_MESSAGE` (`#5979`, `#5984`). */
function agyFirstTask(head: readonly Json[]): string {
  const user = head.map((l) => (l.type === "USER_INPUT" ? agyPrompt(str(l.content)) : "")).find(Boolean);
  if (user) return user;
  for (const l of head) {
    if (l.type !== "SYSTEM_MESSAGE") continue;
    const raw = str(l.content);
    const contentMatch = /\bcontent=([\s\S]+)/.exec(raw);
    const body = (contentMatch ? contentMatch[1]! : raw)
      .replace(/<\/?SYSTEM_MESSAGE>/gi, "")
      .replace(/^The following is a <SYSTEM_MESSAGE>[^\n]*\n*/i, "")
      .trim();
    const firstLine = body.split("\n").map((s) => s.trim()).find(Boolean) ?? "";
    if (firstLine) return firstLine;
  }
  return "";
}

/** Maps child `conversationId` → `{ role, typeName, prompt, batchId }` across the full parent transcript (cached by mtime+size; #5984). */
function agyInvokeHints(transcriptPath: string): ReadonlyMap<string, AgyInvokeHint> {
  if (!existsSync(transcriptPath)) return new Map();
  let st;
  try { st = statSync(transcriptPath); } catch { return new Map(); }
  const hit = AGY_HINTS_CACHE.get(transcriptPath);
  if (hit && hit.mtime === st.mtimeMs && hit.size === st.size) return hit.hints;

  const hints = new Map<string, AgyInvokeHint>();
  const seenStep = new Set<number>();
  let pending: (AgyInvokeHint | null)[] = [];
  let turn = 0;

  const processLine = (line: Json) => {
    const idx = typeof line.step_index === "number" ? line.step_index : null;
    if (idx !== null) {
      if (seenStep.has(idx)) return;
      seenStep.add(idx);
    }
    const type = str(line.type);
    if (type === "USER_INPUT") {
      turn++;
      return;
    }
    if (type === "PLANNER_RESPONSE") {
      pending = [];
      const calls = Array.isArray(line.tool_calls) ? line.tool_calls.map(obj) : [];
      for (const c of calls) {
        const name = str(c.name);
        if (name === "invoke_subagent" || name === "browser_subagent") {
          const args = obj(c.args);
          pending.push({
            role: argStr(args.Role).trim() || argStr(args.TaskName).trim(),
            typeName: argStr(args.TypeName).trim() || (name === "browser_subagent" ? "browser" : "subagent"),
            prompt: argStr(args.Prompt).trim() || argStr(args.Task).trim(),
            batchId: `turn:${turn}`,
          });
        } else {
          pending.push(null);
        }
      }
      return;
    }
    if (type === "GENERIC" && str(line.source) !== "SYSTEM") {
      const hint = pending.shift();
      if (!hint) return;
      const m = /"conversationId"\s*:\s*"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})"/i.exec(str(line.content));
      if (m) hints.set(m[1]!, hint);
    }
  };

  if (st.size <= FULL_SCAN_MAX_BYTES) {
    try {
      const text = readFileSync(transcriptPath, "utf8");
      for (const raw of text.split("\n")) {
        if (!raw) continue;
        if (!raw.includes("USER_INPUT") && !raw.includes("PLANNER_RESPONSE") && !(pending.length > 0 && raw.includes("GENERIC"))) continue;
        let parsed: Json;
        try { parsed = obj(JSON.parse(raw)); } catch { continue; }
        processLine(parsed);
      }
    } catch { /* unreadable */ }
  } else {
    for (const line of [...headLines(transcriptPath).map(obj), ...tailLines(transcriptPath).map(obj)]) processLine(line);
  }

  if (AGY_HINTS_CACHE.size >= HINT_CACHE_MAX) {
    const oldest = AGY_HINTS_CACHE.keys().next().value;
    if (oldest !== undefined) AGY_HINTS_CACHE.delete(oldest);
  }
  AGY_HINTS_CACHE.set(transcriptPath, { mtime: st.mtimeMs, size: st.size, hints });
  return hints;
}

export function agySubagents(home: string, rootId: string, cwd: string, now: number, parentBusy = false): ResolvedSubagent[] {
  if (!AGY_UUID.test(rootId)) return [];
  type Row = { conversation_id: string; parent_conversation_id: string; title: string; preview: string; last_modified_time: string; workspace_uris: string };
  const rows = withDb(join(home, "conversation_summaries.db"), [] as Row[], (db) => {
    const out: Row[] = [];
    const seen = new Set<string>([rootId]);
    let frontier = [rootId];
    for (let depth = 0; depth < MAX_DEPTH && frontier.length && out.length < MAX_SUBAGENTS; depth++) {
      const placeholders = frontier.map(() => "?").join(", ");
      const found = db.prepare(`SELECT conversation_id, parent_conversation_id, title, preview, last_modified_time, workspace_uris FROM conversation_summaries WHERE parent_conversation_id IN (${placeholders}) AND killed = 0 ORDER BY last_modified_time ASC`).all(...frontier) as Row[];
      const next: string[] = [];
      for (const r of found) {
        const cid = str(r.conversation_id);
        if (!AGY_UUID.test(cid) || seen.has(cid)) continue;
        seen.add(cid);
        out.push(r);
        next.push(cid);
        if (out.length >= MAX_SUBAGENTS) break;
      }
      frontier = next;
    }
    return out;
  });

  if (!rows.length) return [];
  const hintsByParent = new Map<string, ReadonlyMap<string, AgyInvokeHint>>();
  const hintFor = (parentId: string, childId: string): AgyInvokeHint | undefined => {
    let m = hintsByParent.get(parentId);
    if (!m) { m = agyInvokeHints(agyTranscript(home, parentId)); hintsByParent.set(parentId, m); }
    return m.get(childId);
  };

  const out: ResolvedSubagent[] = [];
  for (const r of rows) {
    const id = str(r.conversation_id);
    const parentId = str(r.parent_conversation_id);
    const compactPath = agyTranscript(home, id);
    const path = agyReadableTranscript(compactPath);
    const hasTranscript = existsSync(path);
    const dbPath = join(home, "conversations", `${id}.db`);
    const hasDb = existsSync(dbPath);
    if (!hasTranscript && !hasDb) continue;

    let stMtime = 0, stBorn = 0;
    if (hasTranscript) {
      try { const st = statSync(path); stMtime = st.mtimeMs; stBorn = st.birthtimeMs || st.ctimeMs; } catch { /* gone */ }
    } else if (hasDb) {
      try { const st = statSync(dbPath); stMtime = st.mtimeMs; stBorn = st.birthtimeMs || st.ctimeMs; } catch { /* gone */ }
    }
    const head = hasTranscript ? headLines(path).map(obj) : [];
    const fullTail = hasTranscript ? tailLines(path).map(obj) : [];
    const scanTail = (lines: readonly Json[]) => {
      const last = [...lines].reverse();
      const model = last.map((l) => str(l.model)).find(Boolean);
      let steps = 0;
      for (const l of lines) {
        if (l.type === "PLANNER_RESPONSE" && Array.isArray(l.tool_calls)) steps += l.tool_calls.length;
      }
      let summary = "";
      let status: SubagentStatus = "done";
      let finished = false;
      let activity: SubagentActivity | null = null;
      let sawTurn = false;
      for (const l of last) {
        const t = str(l.type);
        // A newer turn's prompt arrived after an earlier reply: never fall through to a prior turn's PLANNER_RESPONSE (#5928).
        if (t === "USER_INPUT") { sawTurn = true; break; }
        if (t === "ERROR_MESSAGE" || (l.status === "ERROR" && str(l.error).trim())) {
          sawTurn = true;
          status = "error";
          finished = true;
          summary = str(l.error).trim() || str(l.content).trim();
          break;
        }
        if (t === "PLANNER_RESPONSE") {
          sawTurn = true;
          const calls = Array.isArray(l.tool_calls) ? l.tool_calls.map(obj) : [];
          const reply = str(l.content).trim();
          if (calls.length) {
            const c = calls[calls.length - 1]!;
            const tool = str(c.name) || "tool";
            const args = obj(c.args);
            const target = argStr(args.CommandLine) || argStr(args.Path) || argStr(args.AbsolutePath) || argStr(args.Query) || argStr(args.toolSummary);
            activity = { tool, target: oneLine(target, 120) };
            summary = reply || [tool, activity.target].filter(Boolean).join(" ");
          } else if (reply) {
            finished = true;
            summary = reply;
          }
          break;
        }
        if (t === "GENERIC" && str(l.source) !== "SYSTEM") {
          // Tool finished, planner is still thinking next step.
          continue;
        }
      }
      const tailTime = last.map((l) => time(l.created_at)).find((t) => t > 0) || 0;
      return { model, steps, summary, status, finished, activity, sawTurn, tailTime };
    };

    const primary = scanTail(fullTail);
    const fallback = hasTranscript && path !== compactPath && (!primary.sawTurn || !primary.model) && existsSync(compactPath)
      ? scanTail(tailLines(compactPath).map(obj))
      : null;
    const state = !primary.sawTurn && fallback ? fallback : primary;
    const model = state.model || fallback?.model;
    const steps = Math.max(state.steps, fallback?.steps ?? 0);
    const { summary, status, finished, activity } = state;
    const firstPrompt = agyFirstTask(head);

    const dbTime = agyTime(r.last_modified_time);
    const tailTime = Math.max(primary.tailTime, fallback?.tailTime ?? 0);
    const updatedAt = Math.round(Math.max(dbTime, stMtime, tailTime));
    const rawStarted = Math.round(head.map((l) => time(l.created_at)).find((t) => t > 0) || stBorn || updatedAt);
    const startedAt = rawStarted > 0 && updatedAt > 0 ? Math.min(rawStarted, updatedAt) : rawStarted || updatedAt;
    const liveWindow = parentBusy ? BUSY_LIVE_MS : DISK_LIVE_MS;
    const live = !finished && status !== "error" && updatedAt > 0 && now - updatedAt < liveWindow;
    const hint = hintFor(parentId, id);
    const name = clipName(hint?.role || str(r.title).trim() || hint?.prompt || firstPrompt || str(r.preview).trim(), id);
    const type = hint?.typeName || "subagent";

    out.push({
      ...(hasTranscript ? { path } : {}),
      cwd: agyFolder(r.workspace_uris) || cwd,
      info: {
        id, parentId, ...(hint?.batchId ? { batchId: hint.batchId } : {}), name, type,
        status: live ? "running" : status,
        startedAt, updatedAt,
        ...(steps > 0 ? { steps } : {}),
        ...summaryProp(summary),
        ...(model ? { model } : {}),
        ...(live && activity ? { activity } : {}),
      },
    });
  }
  return withWaveBatchIds(out.sort((a, b) => a.info.startedAt - b.info.startedAt || a.info.id.localeCompare(b.info.id)));
}

// ---------------------------------------------------------------------------------------------------------------------
// 4. OpenCode (`opencode.db` `session_v2.parent_id`)
// ---------------------------------------------------------------------------------------------------------------------

export function openCodeSubagents(dbPath: string, rootId: string, cwd: string, now: number, parentBusy = false): ResolvedSubagent[] {
  if (!SUBAGENT_ID.test(rootId)) return [];
  return withDb(dbPath, [] as ResolvedSubagent[], (db) => {
    const columns = (db.prepare("PRAGMA table_info(session_v2)").all() as { name: string }[]).map((c) => c.name);
    if (!columns.includes("parent_id")) return [];
    const hasAgent = columns.includes("agent");
    const created = columns.includes("time_created") ? "time_created" : "NULL AS time_created";
    const agentCol = hasAgent ? "agent" : "NULL AS agent";
    const notOurs = hasAgent ? ` AND (agent IS NULL OR agent NOT IN (${OWN_OPENCODE_AGENTS.map(() => "?").join(", ")}))` : "";

    type Row = { id: string; parent_id: string; directory: string; title: string; model: string; agent: string | null; time_created: number | null; time_updated: number };
    const rows: Row[] = [];
    const seen = new Set<string>([rootId]);
    let frontier = [rootId];
    for (let depth = 0; depth < MAX_DEPTH && frontier.length && rows.length < MAX_SUBAGENTS; depth++) {
      const marks = frontier.map(() => "?").join(", ");
      const found = db.prepare(`SELECT id, parent_id, directory, title, model, ${agentCol}, ${created}, time_updated FROM session_v2 WHERE parent_id IN (${marks})${notOurs} ORDER BY time_updated ASC`)
        .all(...frontier, ...(hasAgent ? OWN_OPENCODE_AGENTS : [])) as Row[];
      const next: string[] = [];
      for (const r of found) {
        const cid = String(r.id ?? "");
        if (!SUBAGENT_ID.test(cid) || seen.has(cid)) continue;
        seen.add(cid);
        rows.push(r);
        next.push(cid);
        if (rows.length >= MAX_SUBAGENTS) break;
      }
      frontier = next;
    }

    const msgStmt = db.prepare("SELECT type, data FROM session_message WHERE session_id = ? AND type IN ('user', 'assistant', 'idle') ORDER BY seq DESC LIMIT 5");
    const countStmt = db.prepare("SELECT COUNT(*) AS n FROM session_message WHERE session_id = ? AND type = 'assistant'");
    const mapped = rows.map((r) => {
      const id = String(r.id);
      const msgs = msgStmt.all(id) as { type: string; data: string }[];
      let status: SubagentStatus = "done";
      let summary = "";
      // Only treat the sub-agent as finished when its newest message is `idle`; an older turn's `idle` must never
      // overwrite a newly started multi-turn prompt/response (#5928).
      const newest = msgs[0];
      let finished = false;
      if (newest?.type === "idle") {
        finished = true;
        let data: Json = {};
        try { data = obj(JSON.parse(newest.data)); } catch { /* malformed */ }
        if (data.outcome === "failed") { status = "error"; summary = str(obj(data.error).message); }
      }
      for (const m of msgs) {
        if (summary) break;
        if (m.type !== "assistant") continue;
        let data: Json = {};
        try { data = obj(JSON.parse(m.data)); } catch { /* malformed */ }
        const parts = Array.isArray(data.content) ? data.content.map(obj) : [];
        const text = parts.filter((p) => p.type === "text").map((p) => str(p.text)).join(" ").trim();
        if (text) summary = text;
        else {
          const tool = [...parts].reverse().find((p) => p.type === "tool" || p.type === "tool-call");
          if (tool) summary = str(tool.tool) || str(tool.name);
        }
      }
      let model = "";
      try { model = str(obj(JSON.parse(str(r.model))).id); } catch { /* plain */ }
      const updatedAt = Math.round(Number(r.time_updated) || 0);
      const startedAt = Math.round(Number(r.time_created) || updatedAt);
      const liveWindow = parentBusy ? BUSY_LIVE_MS : DISK_LIVE_MS;
      const live = !finished && status !== "error" && now - updatedAt < liveWindow;
      const steps = Number((countStmt.get(id) as { n?: number } | undefined)?.n) || 0;
      const finalStatus: SubagentStatus = live ? "running" : status;
      return {
        cwd: str(r.directory) || cwd,
        info: {
          id, parentId: String(r.parent_id),
          name: clipName(str(r.title) || str(r.agent), id),
          type: str(r.agent) || "subagent",
          status: finalStatus,
          startedAt: Math.min(startedAt, updatedAt), updatedAt,
          ...(steps > 0 ? { steps } : {}),
          ...summaryProp(summary),
          ...(model ? { model } : {}),
        },
      };
    });
    return withWaveBatchIds(mapped.sort((a, b) => a.info.startedAt - b.info.startedAt || a.info.id.localeCompare(b.info.id)));
  });
}

// ---------------------------------------------------------------------------------------------------------------------
// 5. Grok (`<parentDir>/subagents/<childId>` → `<group>/<childId>/updates.jsonl` + `summary.json`)
// ---------------------------------------------------------------------------------------------------------------------

export function grokSubagents(parentPath: string, _roots: readonly string[], rootId: string, cwd: string, now: number = Date.now(), parentBusy = false): ResolvedSubagent[] {
  // Scope strictly to the parent's own GROK_HOME sessions root so two profiles with a colliding child ID never cross-read (#8208).
  const parentSessionsRoot = dirname(dirname(dirname(parentPath)));
  const isRealDir = (p: string): boolean => {
    try { const st = lstatSync(p); return st.isDirectory() && !st.isSymbolicLink(); } catch { return false; }
  };
  const isRealFile = (p: string): boolean => {
    try { const st = lstatSync(p); return st.isFile() && !st.isSymbolicLink(); } catch { return false; }
  };
  const locateChild = (groupDir: string, childId: string): string | null => {
    const siblingDir = join(groupDir, childId);
    const sibling = join(siblingDir, GROK_RECORD);
    if (isRealDir(siblingDir) && isRealFile(sibling)) return sibling;
    if (!isRealDir(parentSessionsRoot)) return null;
    for (const e of safeEntries(parentSessionsRoot)) {
      if (!e.isDir) continue;
      const gDir = join(parentSessionsRoot, e.name);
      if (!isRealDir(gDir)) continue;
      const cDir = join(gDir, childId);
      const p = join(cDir, GROK_RECORD);
      if (isRealDir(cDir) && isRealFile(p)) return p;
    }
    return null;
  };
  const grokTextOf = (content: unknown): string => {
    const blocks = Array.isArray(content) ? content.map(obj) : (content && typeof content === "object" ? [obj(content)] : []);
    let text = "";
    for (const blk of blocks) {
      if (str(blk.type) === "text") text += str(blk.text);
    }
    return text;
  };
  const TERMINAL_TOOL_STATUSES = new Set(["completed", "done", "failed", "error", "cancelled", "canceled", "rejected", "denied"]);

  const out: ResolvedSubagent[] = [];
  const seen = new Set<string>([rootId]);
  let frontier: { id: string; dir: string }[] = [{ id: rootId, dir: dirname(parentPath) }];
  for (let depth = 0; depth < MAX_DEPTH && frontier.length && out.length < MAX_SUBAGENTS; depth++) {
    const next: { id: string; dir: string }[] = [];
    for (const { id: pid, dir } of frontier) {
      const groupDir = dirname(dir);
      const children = grokChildren(dir, (d) => safeEntries(d).map((e) => e.name));
      for (const cid of children) {
        if (!SUBAGENT_ID.test(cid) || seen.has(cid)) continue;
        const childPath = locateChild(groupDir, cid);
        if (!childPath) continue;
        seen.add(cid);
        const childDir = dirname(childPath);
        next.push({ id: cid, dir: childDir });

        let st;
        try { st = statSync(childPath); } catch { continue; }
        const summaryJson = readJson(join(childDir, "summary.json"));
        const lines = grokLiveTailLines(childPath);
        let steps = 0;
        let firstUser = "";
        let lastAssistant = "";
        let assistantRun = "";
        let lastTool = "";
        let finished = false;
        let lastTurnError = "";
        const inFlight = new Map<string, SubagentActivity>();
        const flushAssistant = () => {
          if (assistantRun.trim()) lastAssistant = assistantRun.trim();
          assistantRun = "";
        };
        for (const l of lines) {
          const u = obj(obj(l.params).update);
          const k = str(u.sessionUpdate);
          if (k === "agent_message_chunk") {
            finished = false;
            lastTurnError = "";
            assistantRun += grokTextOf(u.content);
            continue;
          }
          flushAssistant();
          if (k === "tool_call") {
            finished = false;
            lastTurnError = "";
            steps++;
            const tool = str(obj(obj(u._meta)["x.ai/tool"]).name) || str(u.title) || "tool";
            lastTool = tool;
            const rawInput = obj(u.rawInput);
            const target = oneLine(str(rawInput.command) || str(rawInput.target_file) || str(rawInput.file_path) || str(rawInput.path) || str(rawInput.pattern) || str(rawInput.query) || str(u.title), 120);
            const callId = str(u.toolCallId);
            if (callId) inFlight.set(callId, { tool, target });
          } else if (k === "tool_call_update") {
            finished = false;
            lastTurnError = "";
            const callId = str(u.toolCallId);
            const stText = str(u.status).toLowerCase();
            if (callId && TERMINAL_TOOL_STATUSES.has(stText)) inFlight.delete(callId);
          } else if (k === "user_message_chunk") {
            finished = false;
            lastTurnError = "";
            if (!firstUser) {
              const txt = grokTextOf(u.content).trim();
              if (txt && isTypedText(txt)) firstUser = txt;
            }
          } else if (k === "agent_thought_chunk") {
            finished = false;
            lastTurnError = "";
          } else if (k === "turn_completed") {
            finished = true;
            inFlight.clear();
            const sr = str(u.stop_reason).toLowerCase();
            const err = str(u.error).trim();
            lastTurnError = err || sr === "error" || sr === "failed" ? (err || sr) : "";
          }
        }
        flushAssistant();
        const info = obj(summaryJson.info);
        const startedAt = Math.round(time(summaryJson.created_at) || st.birthtimeMs || st.ctimeMs || st.mtimeMs);
        const updatedAt = Math.round(Math.max(time(summaryJson.updated_at), time(summaryJson.last_active_at), st.mtimeMs));
        const liveWindow = parentBusy ? BUSY_LIVE_MS : DISK_LIVE_MS;
        const activeTool = [...inFlight.values()].at(-1) ?? null;
        let status: SubagentStatus = "done";
        let lastText = lastAssistant || lastTool;
        if (finished && lastTurnError) {
          status = "error";
          lastText = lastTurnError;
        } else if (!finished && now - updatedAt < liveWindow && (activeTool !== null || parentBusy || lines.length > 0)) {
          status = "running";
        }
        const model = str(summaryJson.current_model_id);
        const type = str(summaryJson.agent_name).trim() || "subagent";
        const name = clipName(str(summaryJson.generated_title) || str(summaryJson.session_summary) || firstUser, cid);
        out.push({
          path: childPath,
          cwd: str(info.cwd) || cwd,
          info: {
            id: cid, parentId: pid, name, type, status,
            startedAt: Math.min(startedAt, updatedAt), updatedAt,
            ...(steps > 0 ? { steps } : {}),
            ...summaryProp(lastText),
            ...(status === "running" && activeTool ? { activity: activeTool } : {}),
            ...(model ? { model } : {}),
          },
        });
        if (out.length >= MAX_SUBAGENTS) break;
      }
      if (out.length >= MAX_SUBAGENTS) break;
    }
    frontier = next;
  }
  return withWaveBatchIds(out.sort((a, b) => a.info.startedAt - b.info.startedAt || a.info.id.localeCompare(b.info.id)));
}

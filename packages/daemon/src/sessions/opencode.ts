/** OpenCode sessions: `~/.local/share/opencode/opencode.db`, tables `session_v2` (directory, title, times, model) and
 *  `session_message` (type user / assistant / system, JSON `data`). Opened read-only; child sessions (sub-agents) are
 *  left out, and so are AgentSwitch's own model calls (`OWN_OPENCODE_AGENTS`). OpenCode writes the file while it runs:
 *  every read opens and closes it. */

import { execFile } from "node:child_process";
import { existsSync, statSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { dirname } from "node:path";
import { promisify } from "node:util";
import { OWN_OPENCODE_AGENTS } from "../core/probes.js";
import { obj, str } from "./jsonl.js";
import { clipText, errorNote, MESSAGE_CHARS, type SessionMessage } from "./types.js";

export type OpenCodeFacts = { readonly id: string; readonly cwd: string; readonly title: string; readonly lastText: string; readonly updatedAt: number; readonly startedAt?: number; readonly model?: string };

/** How long a read waits for OpenCode to let go of the file before it is given up. */
const BUSY_MS = 1_500;
/** A part's place in its row: a row never has this many. */
const PARTS = 1_000;

function withDb<T>(path: string, fallback: T, read: (db: DatabaseSync) => T, busyMs = BUSY_MS): T {
  if (!existsSync(path)) return fallback;
  let db: DatabaseSync | null = null;
  try {
    db = new DatabaseSync(path, { readOnly: true });
    db.exec(`PRAGMA busy_timeout=${busyMs}`);
    return read(db);
  } catch {
    return fallback;
  } finally {
    try { db?.close(); } catch { /* it never opened whole */ }
  }
}

function tableColumns(db: DatabaseSync, table: string): Set<string> {
  try {
    return new Set((db.prepare(`PRAGMA table_info(${table})`).all() as { name: string }[]).map((c) => c.name));
  } catch {
    return new Set();
  }
}

function hasSessionPartTable(db: DatabaseSync): boolean {
  try {
    return Boolean(db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'session_part'").get());
  } catch {
    return false;
  }
}

function partsFromTable(db: DatabaseSync, sessionId: string, messageIds: readonly string[]): Map<string, Record<string, unknown>[]> {
  const out = new Map<string, Record<string, unknown>[]>();
  if (!messageIds.length || !hasSessionPartTable(db)) return out;
  const cols = tableColumns(db, "session_part");
  if (!cols.has("message_id") || !cols.has("session_id") || !cols.has("data")) return out;
  const typeCol = cols.has("type") ? "type" : "'' AS type";
  const orderCol = cols.has("ordinal") ? "ordinal ASC" : "rowid ASC";
  for (let i = 0; i < messageIds.length; i += 400) {
    const chunk = messageIds.slice(i, i + 400);
    const placeholders = chunk.map(() => "?").join(", ");
    const rows = db.prepare(`SELECT message_id, ${typeCol}, data FROM session_part WHERE session_id = ? AND message_id IN (${placeholders}) ORDER BY message_id ASC, ${orderCol}`)
      .all(sessionId, ...chunk) as { message_id: string; type: string; data: string }[];
    for (const row of rows) {
      const parsed = obj(parse(row.data));
      const part: Record<string, unknown> = { ...parsed, type: str(parsed.type) || str(row.type) };
      const list = out.get(row.message_id);
      if (list) list.push(part); else out.set(row.message_id, [part]);
    }
  }
  return out;
}

function assistantParts(data: Record<string, unknown>, messageId: string, byMessage: ReadonlyMap<string, Record<string, unknown>[]>): Record<string, unknown>[] {
  if (Array.isArray(data.content) && data.content.length > 0) return data.content.map(obj);
  const fromTable = messageId ? byMessage.get(messageId) : undefined;
  if (fromTable && fromTable.length > 0) return fromTable;
  const plain = str(data.text).trim();
  return plain ? [{ type: "text", text: plain }] : [];
}

function partText(part: Record<string, unknown>): string {
  return str(part.text) || (typeof part.content === "string" ? part.content : "");
}

function replyTextFromParts(parts: readonly Record<string, unknown>[]): string {
  return parts.filter((p) => p.type === "text").map(partText).join("\n").trim();
}

function parse(json: string): unknown {
  try { return JSON.parse(json); } catch { return {}; }
}

function buildFacts(db: DatabaseSync, r: Record<string, unknown>, lastStmt: ReturnType<DatabaseSync["prepare"]>): OpenCodeFacts {
  const sid = String(r.id);
  const msgRows = lastStmt.all(sid) as { id?: string | null; data: string }[];
  const parsedRows = msgRows.map((m) => ({ id: typeof m.id === "string" ? m.id : "", data: obj(parse(m.data)) }));
  const needParts = parsedRows.filter((m) => m.id && !(Array.isArray(m.data.content) && m.data.content.length > 0) && !str(m.data.text).trim()).map((m) => m.id);
  const byMessage = partsFromTable(db, sid, needParts);
  const replies = parsedRows.map((m) => replyTextFromParts(assistantParts(m.data, m.id, byMessage))).filter(Boolean);
  const model = str(obj(parse(str(r.model))).id);
  return { id: sid, cwd: str(r.directory), title: str(r.title), lastText: replies[0] ?? "", updatedAt: Number(r.time_updated) || 0, ...(Number(r.time_created) ? { startedAt: Number(r.time_created) } : {}), ...(model ? { model } : {}) };
}

export function openCodeSessions(path: string, limit: number): OpenCodeFacts[] {
  return withDb(path, [] as OpenCodeFacts[], (db) => {
    // Older OpenCode builds have no `agent` column: then nothing tells our model calls apart here.
    const columns = tableColumns(db, "session_v2");
    const hasAgent = columns.has("agent");
    // When it began (the tree's fixed order); a build without the column says only when it was last touched.
    const created = columns.has("time_created") ? "time_created" : "NULL AS time_created";
    const notOurs = hasAgent ? ` AND (agent IS NULL OR agent NOT IN (${OWN_OPENCODE_AGENTS.map(() => "?").join(", ")}))` : "";
    const rows = db.prepare(`SELECT id, directory, title, model, ${created}, time_updated FROM session_v2 WHERE parent_id IS NULL${notOurs} ORDER BY time_updated DESC LIMIT ?`)
      .all(...(hasAgent ? OWN_OPENCODE_AGENTS : []), limit) as Record<string, unknown>[];
    const msgId = tableColumns(db, "session_message").has("id") ? "id" : "NULL AS id";
    const last = db.prepare(`SELECT ${msgId}, data FROM session_message WHERE session_id = ? AND type = 'assistant' ORDER BY seq DESC LIMIT 5`);
    return rows.map((r) => buildFacts(db, r, last));
  });
}

/** Direct primary-key lookup for one OpenCode session owned by a terminal (even before it is titled or listed, `#6398`). */
export function openCodeFacts(path: string, id: string): OpenCodeFacts | null {
  return withDb(path, null as OpenCodeFacts | null, (db) => {
    const columns = tableColumns(db, "session_v2");
    const hasAgent = columns.has("agent");
    const created = columns.has("time_created") ? "time_created" : "NULL AS time_created";
    const notOurs = hasAgent ? ` AND (agent IS NULL OR agent NOT IN (${OWN_OPENCODE_AGENTS.map(() => "?").join(", ")}))` : "";
    const row = db.prepare(`SELECT id, directory, title, model, ${created}, time_updated FROM session_v2 WHERE id = ? AND parent_id IS NULL${notOurs}`)
      .get(id, ...(hasAgent ? OWN_OPENCODE_AGENTS : [])) as Record<string, unknown> | undefined;
    if (!row) return null;
    const msgId = tableColumns(db, "session_message").has("id") ? "id" : "NULL AS id";
    const last = db.prepare(`SELECT ${msgId}, data FROM session_message WHERE session_id = ? AND type = 'assistant' ORDER BY seq DESC LIMIT 5`);
    return buildFacts(db, row, last);
  });
}

/** Bounded stat-stamp cache for `openCodeRevision` so 300ms `watchRecord` polling avoids reopening SQLite while the DB
 *  and WAL files are unchanged (`#6402`). */
const OC_REV_CACHE = new Map<string, { readonly stamp: string; readonly rev: string | null }>();
const OC_REV_CACHE_MAX = 256;
const REV_BUSY_MS = 150;
const DB_ERROR = Symbol("db_error");

function dbFileStamp(path: string): string | null {
  let main: ReturnType<typeof statSync>;
  try { main = statSync(path); } catch { return null; }
  let wal = "";
  try {
    const w = statSync(`${path}-wal`);
    wal = `${w.mtimeMs}:${w.size}`;
  } catch { /* no WAL file */ }
  return `${main.mtimeMs}:${main.size}|${wal}`;
}

/** Lightweight indexed revision string for one OpenCode session so SSE `watchRecord` and HTTP ETag detect new messages
 *  and `session_part` writes without scanning the database (`#6398`). Null when the DB or session row is absent. */
export function openCodeRevision(path: string, id: string): string | null {
  const stamp = dbFileStamp(path);
  if (stamp === null) return null;
  const key = `${path}\0${id}`;
  const hit = OC_REV_CACHE.get(key);
  if (hit && hit.stamp === stamp) return hit.rev;
  const rev = withDb<string | null | typeof DB_ERROR>(path, DB_ERROR, (db) => {
    const sess = db.prepare("SELECT time_updated FROM session_v2 WHERE id = ?").get(id) as { time_updated?: number } | undefined;
    if (!sess) return null;
    const msgCols = tableColumns(db, "session_message");
    const msgUpd = msgCols.has("time_updated") ? "MAX(time_updated)" : "MAX(time_created)";
    const msg = db.prepare(`SELECT MAX(seq) AS maxSeq, ${msgUpd} AS msgUpdated, COUNT(*) AS msgCount FROM session_message WHERE session_id = ?`)
      .get(id) as { maxSeq?: number | null; msgUpdated?: number | null; msgCount?: number } | undefined;
    let partCount = 0;
    let partUpdated = 0;
    if (hasSessionPartTable(db)) {
      const partCols = tableColumns(db, "session_part");
      if (partCols.has("session_id")) {
        const partUpd = partCols.has("time_updated") ? "MAX(time_updated)" : partCols.has("time_created") ? "MAX(time_created)" : "0";
        const part = db.prepare(`SELECT COUNT(*) AS partCount, ${partUpd} AS partUpdated FROM session_part WHERE session_id = ?`)
          .get(id) as { partCount?: number; partUpdated?: number | null } | undefined;
        partCount = Number(part?.partCount) || 0;
        partUpdated = Number(part?.partUpdated) || 0;
      }
    }
    return `oc:${Number(sess.time_updated) || 0}:${Number(msg?.maxSeq) || 0}:${Number(msg?.msgUpdated) || 0}:${Number(msg?.msgCount) || 0}:${partCount}:${partUpdated}`;
  }, REV_BUSY_MS);
  // Never cache transient SQLite errors (e.g. SQLITE_BUSY) or subsequent polls at the same stamp would stick on null.
  if (rev === DB_ERROR) return null;
  if (OC_REV_CACHE.has(key)) {
    OC_REV_CACHE.delete(key);
  } else if (OC_REV_CACHE.size >= OC_REV_CACHE_MAX) {
    const oldest = OC_REV_CACHE.keys().next().value;
    if (oldest !== undefined) OC_REV_CACHE.delete(oldest);
  }
  OC_REV_CACHE.set(key, { stamp, rev });
  return rev;
}

/** A session's last messages. Null: the database could not be read just now (OpenCode is writing it) — which is not
 *  a session with nothing said: a screen keeps what it shows (2026-10-13, user: 有的时候对话完成会白屏). Each message
 *  says where it stands (`at`: its row and its part), so the same one is the same one at the next read. */
export function openCodeMessages(path: string, id: string, limit: number, chars = MESSAGE_CHARS): SessionMessage[] | null {
  return withDb(path, null as SessionMessage[] | null, (db) => {
    const msgId = tableColumns(db, "session_message").has("id") ? "id" : "NULL AS id";
    const rows = db.prepare(`SELECT ${msgId}, seq, type, data, time_created FROM session_message WHERE session_id = ? AND type IN ('user', 'assistant', 'idle') ORDER BY seq DESC LIMIT ?`).all(id, limit * 3) as { id?: string | null; seq: number; type: string; data: string; time_created: number }[];
    const ordered = rows.reverse().map((row) => ({ ...row, id: typeof row.id === "string" ? row.id : "", parsed: obj(parse(row.data)) }));
    const needParts = ordered
      .filter((r) => r.id && (
        (r.type === "assistant" && !(Array.isArray(r.parsed.content) && r.parsed.content.length > 0))
        || (r.type === "user" && !str(r.parsed.text).trim())
      ))
      .map((r) => r.id);
    const byMessage = partsFromTable(db, id, needParts);
    const out: SessionMessage[] = [];
    for (const row of ordered) {
      const data = row.parsed, base = Number(row.seq) * PARTS;
      // How its turn ended (`idle`, OpenCode 2: `outcome` succeeded | failed | interrupted, with the API's `error`
      // when it failed): a note of the record when it did not end well.
      if (row.type === "idle") {
        if (data.outcome === "failed") out.push({ role: "note", text: errorNote(str(obj(data.error).message)), ts: row.time_created, at: base });
        else if (data.outcome === "interrupted") out.push({ role: "note", text: "Interrupted", ts: row.time_created, at: base });
        continue;
      }
      if (row.type === "user") {
        const rawText = str(data.text) || replyTextFromParts(byMessage.get(row.id) ?? []);
        const text = rawText.split("\n\nUser environment context")[0]!.trim();
        if (text) out.push({ role: "user", text: clipText(text, chars), ts: row.time_created, at: base });
        continue;
      }
      assistantParts(data, row.id, byMessage).forEach((part, n) => {
        const at = base + Math.min(n, PARTS - 1);
        const text = partText(part);
        if (part.type === "text" && text.trim()) out.push({ role: "assistant", text: clipText(text, chars), ts: row.time_created, at });
        if (part.type === "tool" || part.type === "tool-call" || part.type === "tool_call") {
          const input = obj(part.input ?? obj(part.state).input);
          out.push({ role: "tool", tool: str(part.tool) || str(part.name), text: clipText(str(input.command) || str(input.filePath) || str(input.path) || JSON.stringify(input), chars), ts: row.time_created, at });
        }
      });
    }
    return out.slice(-limit);
  });
}

/** Deleting one of the user's OpenCode sessions (docs/terminal-v0.md §5, 2026-10-01): through OpenCode's own command,
 *  `opencode session delete --standalone <id>` — the session and its child sessions, on a private server so the
 *  background service is not involved; the database is the one the list reads (`XDG_DATA_HOME` set to match). true:
 *  deleted; false: OpenCode has no such session; throws when the command fails otherwise. */
export type OpenCodeDelete = (id: string) => Promise<boolean>;

const runFile = promisify(execFile);

export function openCodeDeleter(binary: string, db: string, env: NodeJS.ProcessEnv = process.env): OpenCodeDelete {
  return async (id) => {
    // An id is a word of OpenCode's (`ses_…`): never a path, never read as an option.
    if (!/^[A-Za-z0-9_][A-Za-z0-9_-]{0,79}$/.test(id)) return false;
    try {
      await runFile(binary, ["session", "delete", "--standalone", id], {
        timeout: 30_000, cwd: env.HOME ?? "/", env: { ...env, XDG_DATA_HOME: dirname(dirname(db)) },
      });
      return true;
    } catch (err) {
      const e = err as { stderr?: string; stdout?: string; message?: string };
      if (/session not found/i.test(`${e.stderr ?? ""}${e.stdout ?? ""}`)) return false;
      throw new Error((e.stderr || e.message || "opencode session delete failed").trim().split("\n").slice(-1)[0]);
    }
  };
}

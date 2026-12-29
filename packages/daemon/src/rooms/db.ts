/** Where the rooms are kept (2026-11-24, user: 能不能用一个高效的数据库存储): one SQLite file, `rooms.db`. A room's
 *  state (its seats, tasks, notes, receipts) is one row, written in place; what was said is a table, one row a
 *  message, indexed by room and number and by task, with a full-text index of its words (trigram: Chinese reads
 *  as it is typed, three characters and up). Messages are not all held in memory any more: a room is asked for what
 *  it needs. The files of before (`rooms/<id>.json`, `rooms/<id>.jsonl`) are read in once and the folder kept aside
 *  as `rooms-before-db`. */

import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync, type StatementSync } from "node:sqlite";

const SCHEMA = `
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
CREATE TABLE IF NOT EXISTS rooms (id TEXT PRIMARY KEY, state TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS messages (
  room TEXT NOT NULL, seq INTEGER NOT NULL, at INTEGER NOT NULL, sender TEXT NOT NULL, task INTEGER,
  to_you INTEGER NOT NULL, to_others INTEGER NOT NULL, body TEXT NOT NULL, words TEXT NOT NULL,
  PRIMARY KEY (room, seq)
);
CREATE INDEX IF NOT EXISTS messages_task ON messages (room, task, seq);
CREATE TABLE IF NOT EXISTS secrets (room TEXT NOT NULL, id TEXT NOT NULL, at INTEGER NOT NULL, body TEXT NOT NULL, PRIMARY KEY (room, id));
CREATE TABLE IF NOT EXISTS avatars (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS federation_ops (
  room_id TEXT NOT NULL, member TEXT NOT NULL, lease_epoch INTEGER NOT NULL, op_id TEXT NOT NULL,
  op_seq INTEGER NOT NULL, req_hash TEXT NOT NULL, status INTEGER NOT NULL, response_json TEXT NOT NULL,
  tool TEXT NOT NULL, content_rev INTEGER NOT NULL, redacted INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL,
  read_seqs_json TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (room_id, member, lease_epoch, op_id)
);
CREATE TABLE IF NOT EXISTS federation_op_floors (
  room_id TEXT NOT NULL, member TEXT NOT NULL, lease_epoch INTEGER NOT NULL, min_op_seq INTEGER NOT NULL,
  PRIMARY KEY (room_id, member, lease_epoch)
);
CREATE TABLE IF NOT EXISTS federation_deliveries (
  delivery_id TEXT PRIMARY KEY, room_id TEXT NOT NULL, member TEXT NOT NULL, lease_epoch INTEGER NOT NULL,
  handle TEXT NOT NULL, node_id TEXT NOT NULL, peer_fingerprint TEXT NOT NULL, seqs_json TEXT NOT NULL,
  payload_hash TEXT NOT NULL, text TEXT NOT NULL, mode TEXT NOT NULL, phase TEXT NOT NULL,
  content_rev INTEGER NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS federation_deliveries_seat ON federation_deliveries (room_id, member, lease_epoch, phase);
CREATE TABLE IF NOT EXISTS federation_uploads (
  room_id TEXT NOT NULL, member TEXT NOT NULL, lease_epoch INTEGER NOT NULL, upload_id TEXT NOT NULL,
  rel_path TEXT NOT NULL, abs_path TEXT NOT NULL, sha256 TEXT NOT NULL, size INTEGER NOT NULL, created_at INTEGER NOT NULL,
  PRIMARY KEY (room_id, member, lease_epoch, upload_id)
);
CREATE VIRTUAL TABLE IF NOT EXISTS messages_words USING fts5(words, room UNINDEXED, seq UNINDEXED, tokenize = 'trigram');
CREATE TABLE IF NOT EXISTS messages_words_map (
  room TEXT NOT NULL,
  seq INTEGER NOT NULL,
  fts_rowid INTEGER NOT NULL,
  PRIMARY KEY (room, seq)
);
`;

export type FederationOpRow = {
  readonly room_id: string; readonly member: string; readonly lease_epoch: number; readonly op_id: string;
  readonly op_seq: number; readonly req_hash: string; readonly status: number; readonly response_json: string;
  readonly tool: string; readonly content_rev: number; readonly redacted: number; readonly created_at: number;
  readonly read_seqs_json?: string;
};

export type FederationDeliveryPhase = "sending" | "peer_accepted" | "handed" | "uncertain" | "settled" | "cancelled";

export type FederationDeliveryRow = {
  readonly delivery_id: string; readonly room_id: string; readonly member: string; readonly lease_epoch: number;
  readonly handle: string; readonly node_id: string; readonly peer_fingerprint: string; readonly seqs_json: string;
  readonly payload_hash: string; readonly text: string; readonly mode: string; readonly phase: FederationDeliveryPhase;
  readonly content_rev: number; readonly created_at: number; readonly updated_at: number;
};

export type FederationUploadRow = {
  readonly room_id: string; readonly member: string; readonly lease_epoch: number; readonly upload_id: string;
  readonly rel_path: string; readonly abs_path: string; readonly sha256: string; readonly size: number; readonly created_at: number;
};

/** One message as the store has it; `body` is its JSON. */
export type StoredMessage = { readonly seq: number; readonly body: string };
/** What a search of a room's messages may narrow by; each given one must hold. `since`/`until`: ms since 1970. */
export type MessageFilter = { readonly words?: string | undefined; readonly from?: string | undefined; readonly since?: number | undefined; readonly until?: number | undefined; readonly task?: number | undefined; readonly replyTo?: number | undefined;
  /** The replies said in the room in a chain from this first message (user #1493). */
  readonly thread?: number | undefined; readonly beforeSeq?: number | undefined; readonly afterSeq?: number | undefined;
  /** One topic's replies (by its first message's number); `main`: the room's own talk — what is not said in a topic, or
   *  was sent to the room as well (user #568). */
  readonly topic?: number | undefined; readonly main?: boolean | undefined;
  /** What was said after a first message: in its topic, or in the room in a chain of replies from it (user #1512). */
  readonly conversation?: number | undefined;
  /** Not the deleted ones (user #4907). */
  readonly live?: boolean | undefined;
  /** With `conversation`: replies of the chain that are topics of their own (a status beside the first's, review #1812),
   *  their topics not read with it. */
  readonly apart?: readonly number[] | undefined };

/** Numbers put in a statement as they are: whole numbers only. */
const notIn = (column: string, ns: readonly number[] | undefined): string => {
  const whole = (ns ?? []).filter((n) => Number.isSafeInteger(n));
  return whole.length ? ` AND ${column} NOT IN (${whole.join(",")})` : "";
};
/** Message `t` said in the room in the chain of replies from `head`: by the first it was given (`thread`), or, given
 *  none, by what it answers. */
const inChain = (t: string, head: number): string =>
  `${t}.topic IS NULL AND (json_extract(${t}.body, '$.thread') = ${head} OR (json_extract(${t}.body, '$.thread') IS NULL AND json_extract(${t}.body, '$.replyTo') = ${head}))`;
/** Messages `m` of the conversation from `head`, but for `head` itself: the chain of replies said in the room, what is
 *  said in its topic, and in the topics hung on a reply of the chain but those of their own (`apart`). Where a message
 *  is said first, by what it answers last (review #1829: one said in #2's topic answering #1 was read in both). `room`:
 *  the room as a parameter of the statement — not `m.room`, which made the topics of the chain looked for again for
 *  every message (review #1845: a second and a half for 1600). */
const ofConversation = (room: string, head: number, apart: readonly number[] | undefined): string => {
  const h = Number.isSafeInteger(head) ? head : -1;
  return `((${inChain("m", h)}) OR m.topic = ${h}
    OR m.topic IN (SELECT c.seq FROM messages c WHERE c.room = ${room} AND ${inChain("c", h)}${notIn("c.seq", apart)}))`;
};
/** A topic as its replies make it: how many, the last, who spoke in it first to last; the answers to its first message
 *  said in the room, which its page shows with its replies (user #724); its last two replies, shown under the message it
 *  hangs from (user #782, as Feishu does). */
export type TopicRow = { readonly replies: number; readonly last: { readonly seq: number; readonly from: string; readonly at: number }; readonly people: readonly string[];
  readonly answers: number; readonly recent: readonly StoredMessage[] };

/** A room's state as kept, with topic `from`'s moved to `to` (the store's: the states are its own). */
export type MoveTopic = (state: string, from: number, to: number) => string;

/** Whether a status is given on both: a chain's reply that had one beside its first's own stays a topic of its own,
 *  all of it — its messages, what is kept of it, its status (review #1686, #1732, #1782: moved, or half moved, the
 *  reply's conclusion was lost and the first's reopened by the reply's status). */
export function bothTracked(state: string, a: number, b: number): boolean {
  try {
    const tasks = (JSON.parse(state) as { tasks?: { topic?: number }[] }).tasks ?? [];
    return tasks.some((t) => t.topic === a) && tasks.some((t) => t.topic === b);
  } catch { return false; }
}

export class RoomDb {
  private readonly db: DatabaseSync;
  private readonly q: Record<string, StatementSync>;
  /** Monotonic per-room counter bumped on every message mutation so `RoomStore` caches stay exact (`#6374` #5). */
  private readonly msgRev = new Map<string, number>();

  constructor(readonly path: string, private readonly moveTopic: MoveTopic = (state) => state) {
    if (path !== ":memory:") mkdirSync(join(path, ".."), { recursive: true, mode: 0o700 });
    this.db = new DatabaseSync(path);
    this.db.exec(SCHEMA);
    // Topics (user #568): which topic a message is said in, a column of its own to be found by (added to a file of before).
    if (!(this.db.prepare("PRAGMA table_info(messages)").all() as { name: string }[]).some((c) => c.name === "topic")) {
      this.db.exec("ALTER TABLE messages ADD COLUMN topic INTEGER");
      this.db.exec("UPDATE messages SET topic = json_extract(body, '$.topic') WHERE json_extract(body, '$.topic') IS NOT NULL");
    }
    this.db.exec("CREATE INDEX IF NOT EXISTS messages_topic ON messages (room, topic, seq)");
    // A phone's own number for what it sends (lead #2490): the one already kept when it sends it again.
    this.db.exec("CREATE INDEX IF NOT EXISTS messages_cid ON messages (room, json_extract(body, '$.cid'))");
    // A chain of replies is one conversation (user #1493): each reply names the first message of its chain, `thread`.
    // A file of before is given its index and its replies theirs once, together (`user_version` 1) — also one that
    // got the index but not all of them: rooms read in from files after it was made (review #1614).
    // Then the topics begun from a reply of a chain before chains were one go to its first message (`hoist`); and (3)
    // every reply's is worked out again from what it answers, not only those without one (review #1690: a service of
    // before gave the replies to a reply it had not given its own the reply as their first).
    const version = (this.db.prepare("PRAGMA user_version").get() as { user_version: number }).user_version;
    if (version < 3) {
      this.tx(() => {
        this.db.exec("CREATE INDEX IF NOT EXISTS messages_thread ON messages (room, json_extract(body, '$.thread'))");
        this.threads();
        this.hoist();
        this.db.exec("PRAGMA user_version = 3");
      });
    }
    if (version < 4) {
      // Backfill `(room, seq) -> fts_rowid` so FTS5 deletes & replacements use O(log N) rowid lookups instead of
      // scanning all `messages_words` rows across every room (`#6374` #3).
      this.tx(() => {
        this.db.exec("DELETE FROM messages_words_map");
        this.db.exec("INSERT OR REPLACE INTO messages_words_map (room, seq, fts_rowid) SELECT room, seq, rowid FROM messages_words");
        this.db.exec("DELETE FROM messages_words WHERE rowid NOT IN (SELECT fts_rowid FROM messages_words_map)");
        this.db.exec("PRAGMA user_version = 4");
      });
    }
    const fedOpCols = new Set((this.db.prepare("PRAGMA table_info(federation_ops)").all() as { name: string }[]).map((c) => c.name));
    if (!fedOpCols.has("read_seqs_json")) {
      this.db.exec("ALTER TABLE federation_ops ADD COLUMN read_seqs_json TEXT NOT NULL DEFAULT ''");
    }
    const p = (sql: string): StatementSync => this.db.prepare(sql);
    this.q = {
      rooms: p("SELECT state FROM rooms"),
      putRoom: p("INSERT INTO rooms (id, state) VALUES (?, ?) ON CONFLICT (id) DO UPDATE SET state = excluded.state"),
      dropRoom: p("DELETE FROM rooms WHERE id = ?"),
      dropMessages: p("DELETE FROM messages WHERE room = ?"),
      dropWordsMapped: p("DELETE FROM messages_words WHERE rowid IN (SELECT fts_rowid FROM messages_words_map WHERE room = ?)"),
      dropWordsMapRoom: p("DELETE FROM messages_words_map WHERE room = ?"),
      add: p("INSERT OR REPLACE INTO messages (room, seq, at, sender, task, to_you, to_others, body, words, topic) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"),
      addWords: p("INSERT INTO messages_words (words, room, seq) VALUES (?, ?, ?)"),
      wordRowOf: p("SELECT fts_rowid FROM messages_words_map WHERE room = ? AND seq = ?"),
      putWordRow: p("INSERT OR REPLACE INTO messages_words_map (room, seq, fts_rowid) VALUES (?, ?, ?)"),
      delWordRow: p("DELETE FROM messages_words_map WHERE room = ? AND seq = ?"),
      delWordById: p("DELETE FROM messages_words WHERE rowid = ?"),
      last: p("SELECT seq, body FROM messages WHERE room = ? ORDER BY seq DESC LIMIT 1"),
      tail: p("SELECT seq, body FROM messages WHERE room = ? ORDER BY seq DESC LIMIT ?"),
      after: p("SELECT seq, body FROM messages WHERE room = ? AND seq > ? ORDER BY seq LIMIT ?"),
      before: p("SELECT seq, body FROM messages WHERE room = ? AND seq < ? ORDER BY seq DESC LIMIT ?"),
      all: p("SELECT seq, body FROM messages WHERE room = ? ORDER BY seq"),
      byCid: p("SELECT seq, body FROM messages WHERE room = ? AND json_extract(body, '$.cid') = ? AND sender = 'you' ORDER BY seq LIMIT 1"),
      taskTail: p("SELECT seq, body FROM messages WHERE room = ? AND task = ? ORDER BY seq DESC LIMIT ?"),
      unread: p("SELECT COUNT(*) AS n, MAX(to_you) AS you FROM messages WHERE room = ? AND seq > ? AND sender != 'you'"),
      lastFromYou: p("SELECT MAX(seq) AS seq FROM messages WHERE room = ? AND sender = 'you' AND seq > ?"),
      rounds: p("SELECT COUNT(*) AS n FROM messages WHERE room = ? AND seq > ? AND to_others = 1"),
      search: p("SELECT m.seq AS seq, m.body AS body FROM messages_words w JOIN messages m ON m.room = w.room AND m.seq = w.seq WHERE messages_words MATCH ? AND w.room = ? ORDER BY m.seq DESC LIMIT ?"),
      like: p("SELECT seq, body FROM messages WHERE room = ? AND words LIKE ? ESCAPE '\\' ORDER BY seq DESC LIMIT ?"),
      sentByYou: p("SELECT seq, at, json_extract(body, '$.cid') AS cid FROM messages WHERE room = ? AND sender = 'you' AND json_extract(body, '$.cid') IS NOT NULL ORDER BY seq DESC LIMIT ?"),
      count: p("SELECT COUNT(*) AS n FROM messages WHERE room = ?"),
      dropSecrets: p("DELETE FROM secrets WHERE room = ?"),
      avatar: p("SELECT value FROM avatars WHERE key = ?"),
      putAvatar: p("INSERT INTO avatars (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value"),
      byTask: p("SELECT task, COUNT(*) AS n FROM messages WHERE room = ? AND seq > ? AND task IS NOT NULL GROUP BY task"),
      topics: p("SELECT topic, COUNT(*) AS n, MAX(seq) AS last FROM messages WHERE room = ? AND topic IS NOT NULL GROUP BY topic"),
      topicPeople: p("SELECT topic, sender, MIN(seq) AS first FROM messages WHERE room = ? AND topic IS NOT NULL GROUP BY topic, sender ORDER BY topic, first"),
      topicOf: p("SELECT seq, body FROM messages WHERE room = ? AND topic = ? ORDER BY seq"),
      topicRecent: p("SELECT topic, seq, body FROM (SELECT topic, seq, body, ROW_NUMBER() OVER (PARTITION BY topic ORDER BY seq DESC) AS r FROM messages WHERE room = ? AND topic IS NOT NULL) WHERE r <= 2 ORDER BY seq"),
      unreadTopics: p("SELECT DISTINCT topic FROM messages WHERE room = ? AND seq > ? AND topic IS NOT NULL AND sender != 'you'"),
      fedOpGet: p("SELECT * FROM federation_ops WHERE room_id = ? AND member = ? AND lease_epoch = ? AND op_id = ?"),
      fedOpPut: p("INSERT INTO federation_ops (room_id, member, lease_epoch, op_id, op_seq, req_hash, status, response_json, tool, content_rev, redacted, created_at, read_seqs_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"),
      fedOpRedactReads: p("UPDATE federation_ops SET redacted = 1, response_json = '{\"redacted\":true}' WHERE room_id = ? AND tool = 'room_read' AND content_rev < ?"),
      fedOpFloorGet: p("SELECT min_op_seq FROM federation_op_floors WHERE room_id = ? AND member = ? AND lease_epoch = ?"),
      fedOpFloorSet: p("INSERT INTO federation_op_floors (room_id, member, lease_epoch, min_op_seq) VALUES (?, ?, ?, ?) ON CONFLICT (room_id, member, lease_epoch) DO UPDATE SET min_op_seq = MAX(federation_op_floors.min_op_seq, excluded.min_op_seq)"),
      fedOpPrune: p("DELETE FROM federation_ops WHERE room_id = ? AND member = ? AND lease_epoch = ? AND op_seq < ?"),
      fedOpDropRoom: p("DELETE FROM federation_ops WHERE room_id = ?"),
      fedFloorDropRoom: p("DELETE FROM federation_op_floors WHERE room_id = ?"),
      fedDelGet: p("SELECT * FROM federation_deliveries WHERE delivery_id = ?"),
      fedDelPut: p("INSERT INTO federation_deliveries (delivery_id, room_id, member, lease_epoch, handle, node_id, peer_fingerprint, seqs_json, payload_hash, text, mode, phase, content_rev, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"),
      fedDelPhase: p("UPDATE federation_deliveries SET phase = ?, updated_at = ? WHERE delivery_id = ?"),
      fedDelScrubCancel: p("UPDATE federation_deliveries SET phase = 'cancelled', text = '', updated_at = ? WHERE delivery_id = ?"),
      fedDelScrubRoom: p("UPDATE federation_deliveries SET phase = 'cancelled', text = '', updated_at = ? WHERE room_id = ?"),
      fedDelActiveSeat: p("SELECT * FROM federation_deliveries WHERE room_id = ? AND member = ? AND lease_epoch = ? AND phase NOT IN ('settled', 'cancelled') ORDER BY created_at ASC"),
      fedDelActiveRoom: p("SELECT * FROM federation_deliveries WHERE room_id = ? AND phase NOT IN ('settled', 'cancelled') ORDER BY created_at ASC"),
      fedDelActiveAll: p("SELECT * FROM federation_deliveries WHERE phase NOT IN ('settled', 'cancelled') ORDER BY created_at ASC"),
      fedDelCancelSeat: p("UPDATE federation_deliveries SET phase = 'cancelled', text = '', updated_at = ? WHERE room_id = ? AND member = ? AND lease_epoch = ? AND phase NOT IN ('settled', 'cancelled')"),
      fedDelDropRoom: p("DELETE FROM federation_deliveries WHERE room_id = ?"),
      fedUploadGet: p("SELECT * FROM federation_uploads WHERE room_id = ? AND member = ? AND lease_epoch = ? AND upload_id = ?"),
      fedUploadPut: p("INSERT OR IGNORE INTO federation_uploads (room_id, member, lease_epoch, upload_id, rel_path, abs_path, sha256, size, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"),
      fedUploadDropRoom: p("DELETE FROM federation_uploads WHERE room_id = ?"),
    };
  }

  /** In one transaction: all of it or none (within one already, part of it). */
  tx<T>(fn: () => T): T {
    if (this.db.isTransaction) return fn();
    this.db.exec("BEGIN");
    try { const out = fn(); this.db.exec("COMMIT"); return out; } catch (err) { this.db.exec("ROLLBACK"); throw err; }
  }

  messageRev(room: string): number { return this.msgRev.get(room) ?? 0; }
  private bumpRev(room: string): void { this.msgRev.set(room, (this.msgRev.get(room) ?? 0) + 1); }

  rooms(): string[] { return (this.q.rooms!.all() as { state: string }[]).map((r) => r.state); }
  putRoom(id: string, state: string): void { this.q.putRoom!.run(id, state); }
  dropRoom(id: string): void {
    this.tx(() => {
      this.q.dropRoom!.run(id);
      this.q.dropMessages!.run(id);
      this.q.dropWordsMapped!.run(id);
      this.q.dropWordsMapRoom!.run(id);
      this.q.dropSecrets!.run(id);
      this.q.fedOpDropRoom!.run(id);
      this.q.fedFloorDropRoom!.run(id);
      this.q.fedDelDropRoom!.run(id);
      this.q.fedUploadDropRoom!.run(id);
    });
    this.bumpRev(id);
  }

  // ---- cross-node federation persistence (#6064)

  federationOp(roomId: string, member: string, leaseEpoch: number, opId: string): FederationOpRow | null {
    return (this.q.fedOpGet!.get(roomId, member, leaseEpoch, opId) as FederationOpRow | undefined) ?? null;
  }

  putFederationOp(row: FederationOpRow): void {
    this.q.fedOpPut!.run(row.room_id, row.member, row.lease_epoch, row.op_id, row.op_seq, row.req_hash, row.status, row.response_json, row.tool, row.content_rev, row.redacted, row.created_at, row.read_seqs_json ?? "");
  }

  redactFederationReads(roomId: string, nextContentRev: number): void {
    this.q.fedOpRedactReads!.run(roomId, nextContentRev);
  }

  federationOpFloor(roomId: string, member: string, leaseEpoch: number): number {
    const row = this.q.fedOpFloorGet!.get(roomId, member, leaseEpoch) as { min_op_seq: number } | undefined;
    return row?.min_op_seq ?? 0;
  }

  advanceFederationOpFloor(roomId: string, member: string, leaseEpoch: number, minOpSeq: number): void {
    this.tx(() => {
      this.q.fedOpFloorSet!.run(roomId, member, leaseEpoch, minOpSeq);
      this.q.fedOpPrune!.run(roomId, member, leaseEpoch, minOpSeq);
    });
  }

  federationDelivery(deliveryId: string): FederationDeliveryRow | null {
    return (this.q.fedDelGet!.get(deliveryId) as FederationDeliveryRow | undefined) ?? null;
  }

  putFederationDelivery(row: FederationDeliveryRow): void {
    this.q.fedDelPut!.run(row.delivery_id, row.room_id, row.member, row.lease_epoch, row.handle, row.node_id, row.peer_fingerprint, row.seqs_json, row.payload_hash, row.text, row.mode, row.phase, row.content_rev, row.created_at, row.updated_at);
  }

  setFederationDeliveryPhase(deliveryId: string, phase: FederationDeliveryPhase, updatedAt: number): void {
    this.q.fedDelPhase!.run(phase, updatedAt, deliveryId);
  }

  /** Cancels a delivery and physically scrubs its stored text (#6086). */
  scrubCancelFederationDelivery(deliveryId: string, updatedAt: number): void {
    this.q.fedDelScrubCancel!.run(updatedAt, deliveryId);
  }

  /** Cancels and physically scrubs text from ALL deliveries of a cleared room (#6086). */
  scrubCancelFederationDeliveriesForRoom(roomId: string, updatedAt: number): void {
    this.q.fedDelScrubRoom!.run(updatedAt, roomId);
  }

  activeFederationDeliveriesForSeat(roomId: string, member: string, leaseEpoch: number): FederationDeliveryRow[] {
    return this.q.fedDelActiveSeat!.all(roomId, member, leaseEpoch) as FederationDeliveryRow[];
  }

  activeFederationDeliveriesForRoom(roomId: string): FederationDeliveryRow[] {
    return this.q.fedDelActiveRoom!.all(roomId) as FederationDeliveryRow[];
  }

  activeFederationDeliveries(): FederationDeliveryRow[] {
    return this.q.fedDelActiveAll!.all() as FederationDeliveryRow[];
  }

  cancelFederationDeliveriesForSeat(roomId: string, member: string, leaseEpoch: number, updatedAt: number): void {
    this.q.fedDelCancelSeat!.run(updatedAt, roomId, member, leaseEpoch);
  }

  federationUpload(roomId: string, member: string, leaseEpoch: number, uploadId: string): FederationUploadRow | null {
    return (this.q.fedUploadGet!.get(roomId, member, leaseEpoch, uploadId) as FederationUploadRow | undefined) ?? null;
  }

  putFederationUpload(row: FederationUploadRow): void {
    this.q.fedUploadPut!.run(row.room_id, row.member, row.lease_epoch, row.upload_id, row.rel_path, row.abs_path, row.sha256, row.size, row.created_at);
  }

  /** All that was said in a room, and its search entries; the room stays. */
  clearMessages(room: string): void {
    this.tx(() => {
      this.q.dropMessages!.run(room);
      this.q.dropWordsMapped!.run(room);
      this.q.dropWordsMapRoom!.run(room);
    });
    this.bumpRev(room);
  }
  /** The user's last `n` messages that have the app's own number, oldest first. */
  sentByYou(room: string, n: number): { cid: string; seq: number; at: number }[] { return (this.q.sentByYou!.all(room, n) as { cid: string; seq: number; at: number }[]).map(({ cid, seq, at }) => ({ cid, seq, at })).reverse(); }

  add(room: string, m: { readonly seq: number; readonly at: number; readonly from: string; readonly task?: number; readonly to: readonly string[]; readonly text: string; readonly topic?: number }, body: string): void {
    this.q.add!.run(room, m.seq, m.at, m.from, m.task ?? null, m.to.includes("you") ? 1 : 0, m.to.some((h) => h !== "you") ? 1 : 0, body, m.text, m.topic ?? null);
    const old = this.q.wordRowOf!.get(room, m.seq) as { fts_rowid: number } | undefined;
    if (old) {
      this.q.delWordById!.run(old.fts_rowid);
      this.q.delWordRow!.run(room, m.seq);
    }
    if (m.text) {
      const info = this.q.addWords!.run(m.text, room, m.seq);
      this.q.putWordRow!.run(room, m.seq, Number(info.lastInsertRowid));
    }
    this.bumpRev(room);
  }

  last(room: string): StoredMessage | null { return (this.q.last!.get(room) as StoredMessage | undefined) ?? null; }
  /** The last `n`, oldest first. */
  tail(room: string, n: number): StoredMessage[] { return (this.q.tail!.all(room, n) as StoredMessage[]).reverse(); }
  after(room: string, seq: number, n: number): StoredMessage[] { return this.q.after!.all(room, seq, n) as StoredMessage[]; }
  /** The `n` before `seq`, oldest first. */
  before(room: string, seq: number, n: number): StoredMessage[] { return (this.q.before!.all(room, seq, n) as StoredMessage[]).reverse(); }
  all(room: string): StoredMessage[] { return this.q.all!.all(room) as StoredMessage[]; }
  /** The message the user's app gave its own number `cid` (lead #2490); a member's with the same is not it (review #2505). */
  byCid(room: string, cid: string): StoredMessage | null { return (this.q.byCid!.get(room, cid) as StoredMessage | undefined) ?? null; }
  /** The last `n` about a task, oldest first. */
  taskTail(room: string, task: number, n: number): StoredMessage[] { return (this.q.taskTail!.all(room, task, n) as StoredMessage[]).reverse(); }
  unread(room: string, after: number): { count: number; forYou: boolean } {
    const r = this.q.unread!.get(room, after) as { n: number; you: number | null };
    return { count: r.n, forYou: r.you === 1 };
  }
  lastFromYou(room: string, after: number): number | null { return (this.q.lastFromYou!.get(room, after) as { seq: number | null }).seq; }
  rounds(room: string, after: number): number { return (this.q.rounds!.get(room, after) as { n: number }).n; }
  count(room: string): number { return (this.q.count!.get(room) as { n: number }).n; }
  /** How many messages after `seq` are about each task. */
  byTask(room: string, after: number): Map<number, number> {
    return new Map((this.q.byTask!.all(room, after) as { task: number; n: number }[]).map((r) => [r.task, r.n]));
  }

  /** The newest messages whose words contain `text`: by the full-text index for three characters and more, by a
   *  plain scan below that (the trigram index has nothing shorter). */
  search(room: string, text: string, n: number): StoredMessage[] {
    const t = text.trim();
    if (!t) return [];
    if ([...t].length >= 3) return this.q.search!.all(`"${t.replace(/"/g, '""')}"`, room, n) as StoredMessage[];
    return this.q.like!.all(room, `%${t.replace(/[\\%_]/g, (c) => `\\${c}`)}%`, n) as StoredMessage[];
  }


  /** The messages that meet all of what is given (user #554: by words, by one member, within a time, answering one
   *  message, of a task, before or after a number): the newest `n`, or with `afterSeq` the oldest `n` after it;
   *  oldest first. Words go by the full-text index from three characters, by a plain scan below that. */
  find(room: string, f: MessageFilter, n: number): StoredMessage[] {
    const [where, args] = this.filter(room, f);
    const oldest = f.afterSeq !== undefined;
    const rows = this.db.prepare(`SELECT m.seq AS seq, m.body AS body FROM messages m WHERE ${where} ORDER BY m.seq ${oldest ? "ASC" : "DESC"} LIMIT ?`).all(...args, n) as StoredMessage[];
    return oldest ? rows : rows.reverse();
  }

  /** The numbers of those that meet a filter and are not deleted: the newest `n`, oldest first; and how many in all. */
  numbers(room: string, f: MessageFilter, n: number): { readonly seqs: number[]; readonly total: number } {
    const [where, args] = this.filter(room, { ...f, live: true }), of = `FROM messages m WHERE ${where}`;
    const seqs = (this.db.prepare(`SELECT m.seq AS seq ${of} ORDER BY m.seq DESC LIMIT ?`).all(...args, n) as { seq: number }[]).map((r) => r.seq).reverse();
    return { seqs, total: seqs.length < n ? seqs.length : (this.db.prepare(`SELECT COUNT(*) AS n ${of}`).get(...args) as { n: number }).n };
  }

  /** How many messages meet a filter, all of them (past a page). */
  howMany(room: string, f: MessageFilter): number {
    const [where, args] = this.filter(room, f);
    return (this.db.prepare(`SELECT COUNT(*) AS n FROM messages m WHERE ${where}`).get(...args) as { n: number }).n;
  }

  private filter(room: string, f: MessageFilter): [string, (string | number)[]] {
    const where = ["m.room = ?"], args: (string | number)[] = [room];
    const t = f.words?.trim();
    if (t) {
      if ([...t].length >= 3) { where.push("m.seq IN (SELECT seq FROM messages_words WHERE messages_words MATCH ? AND room = ?)"); args.push(`"${t.replace(/"/g, '""')}"`, room); }
      else { where.push("m.words LIKE ? ESCAPE '\\'"); args.push(`%${t.replace(/[\\%_]/g, (c) => `\\${c}`)}%`); }
    }
    if (f.from !== undefined) { where.push("m.sender = ?"); args.push(f.from); }
    if (f.since !== undefined) { where.push("m.at >= ?"); args.push(f.since); }
    if (f.until !== undefined) { where.push("m.at <= ?"); args.push(f.until); }
    if (f.task !== undefined) { where.push("m.task = ?"); args.push(f.task); }
    if (f.replyTo !== undefined) { where.push("json_extract(m.body, '$.replyTo') = ?"); args.push(f.replyTo); }
    if (f.thread !== undefined) { where.push("json_extract(m.body, '$.thread') = ?"); args.push(f.thread); }
    if (f.beforeSeq !== undefined) { where.push("m.seq < ?"); args.push(f.beforeSeq); }
    if (f.afterSeq !== undefined) { where.push("m.seq > ?"); args.push(f.afterSeq); }
    if (f.topic !== undefined) { where.push("m.topic = ?"); args.push(f.topic); }
    // The same as a conversation's page has (review #1614: room_read left out the topics begun from a reply of the
    // chain, which the screens show with it).
    if (f.conversation !== undefined) { where.push(ofConversation("?", f.conversation, f.apart)); args.push(room); }
    if (f.main) where.push("(m.topic IS NULL OR json_extract(m.body, '$.alsoRoom') = 1)");
    if (f.live) where.push("json_extract(m.body, '$.deleted') IS NULL");
    return [where.join(" AND "), args];
  }

  /** Every topic of a room by its first message's number: its replies, the last, who spoke in it. */
  topics(room: string): Map<number, TopicRow> {
    const rows = this.q.topics!.all(room) as { topic: number; n: number; last: number }[];
    if (!rows.length) return new Map();
    const lasts = new Map((this.db.prepare(`SELECT seq, sender, at FROM messages WHERE room = ? AND seq IN (${rows.map(() => "?").join(",")})`).all(room, ...rows.map((r) => r.last)) as { seq: number; sender: string; at: number }[]).map((r) => [r.seq, r]));
    const people = new Map<number, string[]>();
    for (const r of this.q.topicPeople!.all(room) as { topic: number; sender: string }[]) people.set(r.topic, [...(people.get(r.topic) ?? []), r.sender]);
    const recent = new Map<number, StoredMessage[]>();
    for (const r of this.q.topicRecent!.all(room) as { topic: number; seq: number; body: string }[]) recent.set(r.topic, [...(recent.get(r.topic) ?? []), { seq: r.seq, body: r.body }]);
    // Said in the room in a chain of replies from its first message, not in the topic itself.
    const answers = this.replies(room, rows.map((r) => r.topic));
    return new Map(rows.map((r) => { const l = lasts.get(r.last)!; return [r.topic, { replies: r.n, last: { seq: l.seq, from: l.sender, at: l.at }, people: people.get(r.topic) ?? [], answers: answers.get(r.topic) ?? 0, recent: recent.get(r.topic) ?? [] }]; }));
  }

  /** The chains of replies said in the room whose first message no topic hangs from (user #1508: 有回复的消息也放进话题
   *  列表), the latest `limit` by their last reply: as a topic's row, by the first message's number. */
  chains(room: string, limit: number): Map<number, Omit<TopicRow, "answers">> {
    const rows = this.db.prepare(`SELECT json_extract(body, '$.thread') AS n, COUNT(*) AS c, MAX(seq) AS last FROM messages
      WHERE room = ? AND topic IS NULL AND json_extract(body, '$.thread') IS NOT NULL
        AND json_extract(body, '$.thread') NOT IN (SELECT topic FROM messages WHERE room = ? AND topic IS NOT NULL)
      GROUP BY n ORDER BY last DESC LIMIT ?`).all(room, room, limit) as { n: number; c: number; last: number }[];
    if (!rows.length) return new Map();
    const marks = rows.map(() => "?").join(",");
    const ns = rows.map((r) => r.n);
    const lasts = new Map((this.db.prepare(`SELECT seq, sender, at FROM messages WHERE room = ? AND seq IN (${marks})`).all(room, ...rows.map((r) => r.last)) as { seq: number; sender: string; at: number }[]).map((r) => [r.seq, r]));
    const people = new Map<number, string[]>();
    for (const r of this.db.prepare(`SELECT json_extract(body, '$.thread') AS n, sender, MIN(seq) AS first FROM messages WHERE room = ? AND topic IS NULL
      AND json_extract(body, '$.thread') IN (${marks}) GROUP BY n, sender ORDER BY n, first`).all(room, ...ns) as { n: number; sender: string }[]) people.set(r.n, [...(people.get(r.n) ?? []), r.sender]);
    const recent = new Map<number, StoredMessage[]>();
    for (const r of this.db.prepare(`SELECT n, seq, body FROM (SELECT json_extract(body, '$.thread') AS n, seq, body, ROW_NUMBER() OVER (PARTITION BY json_extract(body, '$.thread') ORDER BY seq DESC) AS r
      FROM messages WHERE room = ? AND topic IS NULL AND json_extract(body, '$.thread') IN (${marks})) WHERE r <= 2 ORDER BY seq`).all(room, ...ns) as { n: number; seq: number; body: string }[]) recent.set(r.n, [...(recent.get(r.n) ?? []), { seq: r.seq, body: r.body }]);
    return new Map(rows.map((r) => { const l = lasts.get(r.last)!; return [r.n, { replies: r.c, last: { seq: l.seq, from: l.sender, at: l.at }, people: people.get(r.n) ?? [], recent: recent.get(r.n) ?? [] }]; }));
  }

  /** A conversation from its first message `head` (user #1497): that message, what answers it and the rest of its chain,
   *  what is said in its topic, and in the topics begun from a reply of the chain before chains were one — `n` of them
   *  (review #1614: a long one cut past `n` lost the one it was opened from): the latest, those before `before` or after
   *  `after`, or as many on either side of `around` as there are up to `n`; oldest first, the first message always
   *  among them. Whether there are more before and after them. */
  conversation(room: string, head: number, page: { readonly before?: number | undefined; readonly after?: number | undefined; readonly around?: number | undefined }, n: number, apart: readonly number[] = []): { readonly rows: StoredMessage[]; readonly before: boolean; readonly after: boolean } {
    const of = `m.room = $room AND ((m.seq = $head AND m.topic IS NULL) OR ${ofConversation("$room", head, apart)})`;
    const pick = (where: string, order: "ASC" | "DESC", at: number, k: number): StoredMessage[] =>
      this.db.prepare(`SELECT m.seq AS seq, m.body AS body FROM messages m WHERE ${of} AND m.seq <> $head AND ${where} ORDER BY m.seq ${order} LIMIT $n`).all({ room, head, at, n: k }) as StoredMessage[];
    const take = Math.max(n - 1, 1);
    let rows: StoredMessage[];
    if (page.before !== undefined) rows = pick("m.seq < $at", "DESC", page.before, take).reverse();
    else if (page.after !== undefined) rows = pick("m.seq > $at", "ASC", page.after, take);
    else if (page.around !== undefined && page.around !== head) {
      const older = pick("m.seq < $at", "DESC", page.around, take), newer = pick("m.seq >= $at", "ASC", page.around, take);
      // Half on each side, what one side has not given to the other.
      let b = Math.min(older.length, Math.floor(take / 2));
      const a = Math.min(newer.length, take - b);
      b = Math.min(older.length, take - a);
      rows = [...older.slice(0, b).reverse(), ...newer.slice(0, a)];
    } else rows = pick("m.seq > $at", "DESC", 0, take).reverse();
    const first = this.db.prepare(`SELECT m.seq AS seq, m.body AS body FROM messages m WHERE m.room = $room AND m.seq = $head AND m.topic IS NULL`).get({ room, head }) as StoredMessage | undefined;
    const more = (where: string, at: number): boolean => !!this.db.prepare(`SELECT 1 FROM messages m WHERE ${of} AND m.seq <> $head AND ${where} LIMIT 1`).get({ room, head, at });
    // An empty page counts from where it was asked (review #1688: past the last, it said there was more after).
    const lo = rows[0]?.seq ?? (page.before ?? (page.after !== undefined ? page.after + 1 : head));
    const hi = rows.at(-1)?.seq ?? (page.after ?? (page.before !== undefined ? page.before - 1 : head));
    return { rows: [...(first ? [first] : []), ...rows], before: more("m.seq < $at", lo), after: more("m.seq > $at", hi) };
  }

  /** A topic's replies, oldest first. */
  topicOf(room: string, topic: number): StoredMessage[] { return this.q.topicOf!.all(room, topic) as StoredMessage[]; }
  /** The numbers of the messages topics hang from. */
  topicNumbers(room: string): Set<number> {
    return new Set((this.db.prepare("SELECT DISTINCT topic FROM messages WHERE room = ? AND topic IS NOT NULL").all(room) as { topic: number }[]).map((r) => r.topic));
  }

  /** Each reply said in the room (not in a topic) is given the first message of its chain (`thread`): what it answers,
   *  or what that answers, up to one that answers nothing; a reply to a message said in a topic, that topic. Worked out
   *  oldest first from what each answers — one named wrong before is put right (review #1690). Those of before this
   *  (user #1493), and those of a room brought in; `room`: that room's only. */
  threads(room?: string): void {
    const rows = this.db.prepare(`SELECT room, seq, json_extract(body, '$.replyTo') AS r, json_extract(body, '$.thread') AS t, topic FROM messages
      WHERE ${room === undefined ? "" : "room = ? AND "}(json_extract(body, '$.replyTo') IS NOT NULL OR topic IS NOT NULL) ORDER BY room, seq`)
      .all(...(room === undefined ? [] : [room])) as { room: string; seq: number; r: number | null; t: number | null; topic: number | null }[];
    const set = this.db.prepare("UPDATE messages SET body = json_set(body, '$.thread', ?) WHERE room = ? AND seq = ?");
    const known = new Map<string, { r: number | null; t: number | null; topic: number | null }>();
    const rootOf = (r: string, seq: number): number => {
      // Oldest first: what a reply answers came before it, its root already known.
      const m = known.get(`${r}\u0000${seq}`);
      if (!m) return seq;
      return m.topic ?? m.t ?? seq;
    };
    this.tx(() => {
      for (const m of rows) {
        let t = m.t;
        if (m.topic === null && m.r !== null) { t = rootOf(m.room, m.r); if (t !== m.t) set.run(t, m.room, m.seq); }
        known.set(`${m.room}\u0000${m.seq}`, { r: m.r, t, topic: m.topic });
      }
    });
  }
  /** Topics begun from a reply of a chain before chains were one conversation (user #1493) go to the chain's first
   *  message, where one is begun now (review #1614: the conversation was listed twice — the chain by its first, the
   *  topic by the reply — and read not the same from one and the other): their messages, the replies that named them
   *  as their first, and the rooms' states kept here (`moveTopic`). `room`: that room's only; `only`: that topic's only.
   *  The moves made. */
  hoist(room?: string, only?: number): { readonly room: string; readonly from: number; readonly to: number }[] {
    const find = this.db.prepare(`SELECT DISTINCT m.room AS room, m.topic AS src, json_extract(r.body, '$.thread') AS dst FROM messages m
      JOIN messages r ON r.room = m.room AND r.seq = m.topic
      WHERE ${room === undefined ? "" : "m.room = ? AND "}m.topic IS NOT NULL AND r.topic IS NULL AND json_extract(r.body, '$.thread') IS NOT NULL
        AND json_extract(r.body, '$.thread') <> m.topic ORDER BY m.room, src`);
    const move = this.db.prepare("UPDATE messages SET topic = ?, body = json_set(body, '$.topic', ?) WHERE room = ? AND topic = ?");
    const rethread = this.db.prepare("UPDATE messages SET body = json_set(body, '$.thread', ?) WHERE room = ? AND json_extract(body, '$.thread') = ?");
    const state = this.db.prepare("SELECT state FROM rooms WHERE id = ?"), put = this.db.prepare("UPDATE rooms SET state = ? WHERE id = ?");
    const done: { room: string; from: number; to: number }[] = [];
    this.tx(() => {
      // A topic's first moved may be one moved again (a chain's reply hanging from another's): until none is left.
      for (let i = 0; i < 8; i++) {
        // Not a reply with a status beside its first's own: that stays a topic of its own (review #1782).
        const moves = (find.all(...(room === undefined ? [] : [room])) as { room: string; src: number; dst: number }[])
          .filter((m) => only === undefined || m.src === only)
          .filter((m) => !bothTracked((state.get(m.room) as { state: string } | undefined)?.state ?? "{}", m.src, m.dst));
        if (!moves.length) break;
        for (const m of moves) {
          // As the state is now: a move before this one may have given the first a status (review #1811: two replies
          // of one chain each with its own, the second's messages went and its status stayed).
          const s = state.get(m.room) as { state: string } | undefined;
          if (s && bothTracked(s.state, m.src, m.dst)) continue;
          move.run(m.dst, m.dst, m.room, m.src);
          rethread.run(m.dst, m.room, m.src);
          if (s) put.run(this.moveTopic(s.state, m.src, m.dst), m.room);
          done.push({ room: m.room, from: m.src, to: m.dst });
        }
      }
      // What was kept of a reply of a chain with nothing said in its topic — followed, read or closed there, a status
      // given it — goes too (review #1733: it stayed on the reply, read and written by the first).
      const ids = room === undefined ? (this.db.prepare("SELECT id FROM rooms").all() as { id: string }[]).map((r) => r.id) : [room];
      const head = this.db.prepare("SELECT topic, json_extract(body, '$.thread') AS thread FROM messages WHERE room = ? AND seq = ?");
      for (const id of ids) {
        const row = state.get(id) as { state: string } | undefined;
        if (!row) continue;
        let kept: { topics?: Record<string, unknown>; tasks?: { topic?: unknown }[] };
        try { kept = JSON.parse(row.state) as typeof kept; } catch { continue; }
        const keys = new Set([...Object.keys(kept.topics ?? {}).map(Number), ...(kept.tasks ?? []).map((t) => t.topic)].filter((n): n is number => Number.isInteger(n) && (n as number) > 0));
        let next = row.state;
        for (const k of [...keys].sort((x, y) => x - y)) {
          if (only !== undefined && k !== only) continue;
          const m = head.get(id, k) as { topic: number | null; thread: number | null } | undefined;
          if (!m || m.topic !== null || m.thread === null || m.thread === k) continue;
          const moved = this.moveTopic(next, k, m.thread);
          // A status left on the reply beside its first's own (review #1686) stays: nothing moved, nothing said.
          if (moved === next) continue;
          next = moved;
          done.push({ room: id, from: k, to: m.thread });
        }
        if (next !== row.state) put.run(next, id);
      }
    });
    return done;
  }

  /** The topics another than the user said something in after `seq`. */
  /** The last `n` from others after `after` and before `before` that are for the user — named, or in one of `topics` —
   *  the latest first (review #2265: chosen here, not among the last few of any kind). */
  forYou(room: string, after: number, before: number, topics: readonly number[], n: number): StoredMessage[] {
    const inTopics = topics.length ? ` OR topic IN (${topics.map(() => "?").join(", ")})` : "";
    return this.db.prepare(`SELECT seq, body FROM messages WHERE room = ? AND seq > ? AND seq < ? AND sender != 'you' AND (to_you = 1${inTopics}) ORDER BY seq DESC LIMIT ?`)
      .all(room, after, before, ...topics, n) as StoredMessage[];
  }
  unreadTopics(room: string, after: number): number[] { return (this.q.unreadTopics!.all(room, after) as { topic: number }[]).map((r) => r.topic); }
  /** These messages, by number (those there are). */
  bodies(room: string, seqs: readonly number[]): StoredMessage[] {
    if (!seqs.length) return [];
    return this.db.prepare(`SELECT seq, body FROM messages WHERE room = ? AND seq IN (${seqs.map(() => "?").join(",")}) ORDER BY seq`).all(room, ...seqs) as StoredMessage[];
  }
  /** The senders of these messages, by number. */
  senders(room: string, seqs: readonly number[]): Map<number, string> {
    if (!seqs.length) return new Map();
    return new Map((this.db.prepare(`SELECT seq, sender FROM messages WHERE room = ? AND seq IN (${seqs.map(() => "?").join(",")})`).all(room, ...seqs) as { seq: number; sender: string }[]).map((r) => [r.seq, r.sender]));
  }
  /** Updates both the indexed `sender` column and `$.from` inside JSON `body` atomically (#5898). */
  setSender(room: string, seq: number, sender: string): boolean {
    const res = this.db.prepare("UPDATE messages SET sender = ?, body = json_set(body, '$.from', ?) WHERE room = ? AND seq = ? AND sender != ?")
      .run(sender, sender, room, seq, sender);
    if (Number(res.changes) > 0) { this.bumpRev(room); return true; }
    return false;
  }

  /** How many replies said in the room each of these begins a chain of (an answer to an answer counts for the first,
   *  user #1493). */
  replies(room: string, seqs: readonly number[]): Map<number, number> {
    if (!seqs.length) return new Map();
    const rows = this.db.prepare(`SELECT json_extract(body, '$.thread') AS n, COUNT(*) AS c FROM messages WHERE room = ? AND json_extract(body, '$.thread') IN (${seqs.map(() => "?").join(",")}) GROUP BY n`).all(room, ...seqs) as { n: number; c: number }[];
    return new Map(rows.map((r) => [r.n, r.c]));
  }

  /** A session's avatar (avatars.ts), by one of its keys. */
  avatar(key: string): string | null { return (this.q.avatar!.get(key) as { value: string } | undefined)?.value ?? null; }
  putAvatar(key: string, value: string): void { this.q.putAvatar!.run(key, value); }

  close(): void { this.db.close(); }
}

/** The rooms kept as files before (`<home>/rooms/`), read into the database once: their states and every message.
 *  The folder is then moved aside, not deleted. Returns how many rooms came in. */
export function importFiles(db: RoomDb, dir: string, parse: { room: (raw: unknown) => { id: string } | null; message: (raw: unknown) => { seq: number; at: number; from: string; task?: number; to: readonly string[]; text: string } | null }): number {
  if (!existsSync(dir)) return 0;
  let names: string[] = [];
  try { names = readdirSync(dir); } catch { return 0; }
  let n = 0;
  db.tx(() => {
    for (const name of names.filter((f) => f.endsWith(".json"))) {
      let room: { id: string } | null = null;
      try { room = parse.room(JSON.parse(readFileSync(join(dir, name), "utf8"))); } catch { /* not a room */ }
      if (!room || `${room.id}.json` !== name) continue;
      db.putRoom(room.id, JSON.stringify(room));
      n++;
      let text = "";
      try { text = readFileSync(join(dir, `${room.id}.jsonl`), "utf8"); } catch { /* nothing said */ }
      for (const line of text.split("\n")) {
        if (!line) continue;
        try { const m = parse.message(JSON.parse(line)); if (m) db.add(room.id, m, JSON.stringify(m)); } catch { /* a torn last line */ }
      }
    }
    // Their replies given the first message of their chain, as those already here were, and their topics on a reply of
    // one moved to its first (review #1614).
    db.threads();
    db.hoist();
  });
  let aside = `${dir}-before-db`, i = 2;
  while (existsSync(aside)) aside = `${dir}-before-db-${i++}`;
  try { renameSync(dir, aside); } catch { /* left where it is: it is not read again, the database has it */ }
  return n;
}

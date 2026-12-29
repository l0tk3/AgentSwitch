/** Regression tests for #6374 performance optimizations (Daemon #1, #3, #4, #5) + #6402 OpenCode rev fast-path. */

import { appendFileSync, mkdirSync, mkdtempSync, realpathSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { afterEach, describe, expect, it } from "vitest";
import { RoomDb } from "../src/rooms/db.js";
import { RoomStore } from "../src/rooms/store.js";
import { SessionMonitor, type SessionSources } from "../src/sessions/monitor.js";
import { openCodeRevision } from "../src/sessions/opencode.js";
import { readRecord } from "../src/sessions/record.js";
import { codexSubagents } from "../src/sessions/subagents.js";

const tempDirs: string[] = [];
afterEach(() => {
  for (const d of tempDirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

function makeTemp(prefix: string): string {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  tempDirs.push(dir);
  return dir;
}

function writeCodexRollout(sessionsRoot: string, id: string, cwd: string, prompt: string, parentId?: string): string {
  const day = join(sessionsRoot, "2026", "12", "29");
  mkdirSync(day, { recursive: true });
  const path = join(day, `rollout-2026-12-29T00-00-00-${id}.jsonl`);
  const meta: Record<string, unknown> = { id, cwd, timestamp: "2026-12-29T00:00:00.000Z" };
  if (parentId) {
    meta.thread_source = "subagent";
    meta.source = { subagent: { thread_spawn: { parent_thread_id: parentId, agent_nickname: "Worker", agent_role: "explore" } } };
  }
  const lines = [
    JSON.stringify({ timestamp: "2026-12-29T00:00:00.000Z", type: "session_meta", payload: meta }),
    JSON.stringify({ timestamp: "2026-12-29T00:00:01.000Z", type: "response_item", payload: { type: "message", role: "user", content: [{ type: "input_text", text: prompt }] } }),
    JSON.stringify({ timestamp: "2026-12-29T00:00:02.000Z", type: "response_item", payload: { type: "message", role: "assistant", content: [{ type: "output_text", text: "Done." }] } }),
  ];
  writeFileSync(path, lines.join("\n") + "\n");
  return path;
}

describe("#6374 Daemon performance optimizations", () => {
  it("#1: list() loads profile/excluded metadata once per call, preserves live Codex SQLite title updates, and activeSubagents skips full list()", () => {
    const dir = makeTemp("as-perf1-");
    const repo = join(dir, "repo");
    mkdirSync(repo, { recursive: true });
    const home1 = join(dir, "codex-default");
    const home2 = join(dir, "codex-work");
    const s1 = join(home1, "sessions");
    const s2 = join(home2, "sessions");
    for (let i = 0; i < 8; i++) {
      writeCodexRollout(s1, `00000000-0000-0000-0000-00000000000${i}`, repo, `Prompt ${i}`);
    }
    const parentId = "11111111-1111-1111-1111-111111111111";
    const subId = "22222222-2222-2222-2222-222222222222";
    writeCodexRollout(s2, parentId, repo, "Parent task");
    writeCodexRollout(s2, subId, repo, "Sub task", parentId);

    // Codex SQLite title store on home2
    const stateDbPath = join(home2, "state_1.sqlite");
    const stateDb = new DatabaseSync(stateDbPath);
    stateDb.exec("CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT)");
    stateDb.prepare("INSERT INTO threads VALUES (?, ?)").run(parentId, "Initial SQLite Title");

    let codexProfileCalls = 0;
    let ownFolderCalls = 0;
    let claudeProfileCalls = 0;
    const sources: SessionSources = {
      claudeProjects: join(dir, "claude"),
      codexSessions: s1,
      opencodeDb: join(dir, "opencode.db"),
      excluded: [],
      codexProfileSessions: () => { codexProfileCalls++; return [s2]; },
      claudeProfileProjects: () => { claudeProfileCalls++; return []; },
      ownFolders: () => { ownFolderCalls++; return []; },
    };
    const monitor = new SessionMonitor(sources);

    const first = monitor.list();
    expect(first.find((s) => s.id === parentId)?.title).toBe("Initial SQLite Title");
    // Loaded once per list() call, not once per Codex session!
    expect(codexProfileCalls).toBe(1);
    expect(ownFolderCalls).toBe(1);

    // SQLite title change must be observed on the very next list() call.
    stateDb.prepare("UPDATE threads SET name = ? WHERE id = ?").run("Renamed SQLite Title", parentId);
    const future = new Date(Date.now() + 2_000);
    utimesSync(stateDbPath, future, future);
    const second = monitor.list();
    expect(second.find((s) => s.id === parentId)?.title).toBe("Renamed SQLite Title");
    stateDb.close();

    // activeSubagents() must NOT trigger list() (no claudeProfileProjects or ownFolders calls).
    claudeProfileCalls = 0;
    ownFolderCalls = 0;
    const active = monitor.activeSubagents("codex", parentId);
    expect(claudeProfileCalls).toBe(0);
    expect(ownFolderCalls).toBe(0);
    expect(active.map((a) => a.id)).toEqual([subId]);
  });

  it("#3: RoomDb migrates legacy v3 FTS5 into messages_words_map and keeps search exact across inserts, rewrites, cross-room deletes, and clears", () => {
    const dir = makeTemp("as-perf3-");
    const dbPath = join(dir, "rooms.db");

    // Create a legacy v3 database with duplicate FTS entries to verify migration cleans & maps cleanly.
    const legacy = new DatabaseSync(dbPath);
    legacy.exec(`
      CREATE TABLE rooms (id TEXT PRIMARY KEY, state TEXT NOT NULL);
      CREATE TABLE messages (room TEXT NOT NULL, seq INTEGER NOT NULL, at INTEGER NOT NULL, sender TEXT NOT NULL, task INTEGER, to_you INTEGER NOT NULL, to_others INTEGER NOT NULL, body TEXT NOT NULL, words TEXT NOT NULL, topic INTEGER, PRIMARY KEY (room, seq));
      CREATE VIRTUAL TABLE messages_words USING fts5(words, room UNINDEXED, seq UNINDEXED, tokenize = 'trigram');
      PRAGMA user_version = 3;
    `);
    const body1 = JSON.stringify({ seq: 1, from: "you", to: [], text: "alphaSearchToken", at: 100 });
    legacy.prepare("INSERT INTO messages VALUES ('r1', 1, 100, 'you', NULL, 0, 0, ?, 'alphaSearchToken', NULL)").run(body1);
    legacy.prepare("INSERT INTO messages VALUES ('r2', 1, 100, 'you', NULL, 0, 0, ?, 'alphaSearchToken', NULL)").run(body1);
    // Duplicate FTS row for (r1, 1) + valid row for (r2, 1) with identical seq=1
    legacy.prepare("INSERT INTO messages_words (words, room, seq) VALUES ('alphaSearchToken', 'r1', 1)").run();
    legacy.prepare("INSERT INTO messages_words (words, room, seq) VALUES ('alphaSearchToken', 'r1', 1)").run();
    legacy.prepare("INSERT INTO messages_words (words, room, seq) VALUES ('alphaSearchToken', 'r2', 1)").run();
    legacy.close();

    const db = new RoomDb(dbPath);
    try {
      expect(db.search("r1", "alphaSearchToken", 10)).toHaveLength(1);
      expect(db.search("r2", "alphaSearchToken", 10)).toHaveLength(1);

      // Rewrite (r1, 1) -> old token gone in r1, new token searchable, r2 unaffected!
      const updated = { seq: 1, from: "you", to: [], text: "betaUpdatedToken", at: 101 };
      db.add("r1", updated, JSON.stringify(updated));
      expect(db.search("r1", "alphaSearchToken", 10)).toHaveLength(0);
      expect(db.search("r1", "betaUpdatedToken", 10)).toHaveLength(1);
      expect(db.search("r2", "alphaSearchToken", 10)).toHaveLength(1);

      // Delete/clear (r1, 1) by replacing with empty text -> unindexed in r1, r2 unaffected!
      const deleted = { seq: 1, from: "you", to: [], text: "", at: 101 };
      db.add("r1", deleted, JSON.stringify(deleted));
      expect(db.search("r1", "betaUpdatedToken", 10)).toHaveLength(0);
      expect(db.search("r2", "alphaSearchToken", 10)).toHaveLength(1);

      // Fresh inserts + clearMessages in r1 must leave r2's FTS intact!
      const m2 = { seq: 2, from: "you", to: [], text: "gammaFreshToken", at: 102 };
      db.add("r1", m2, JSON.stringify(m2));
      expect(db.search("r1", "gammaFreshToken", 10)).toHaveLength(1);
      db.clearMessages("r1");
      expect(db.search("r1", "gammaFreshToken", 10)).toHaveLength(0);
      expect(db.search("r2", "alphaSearchToken", 10)).toHaveLength(1);
    } finally {
      db.close();
    }

    // Verify RoomStore batch deleteMessages + digestCache invalidation on topics/threads
    const storeDir = makeTemp("as-perf3-store-");
    const store = new RoomStore(storeDir);
    const rA = store.create({ name: "room-a" });
    const rB = store.create({ name: "room-b" });
    store.post(rB.id, { from: "you", text: "keepMeOtherRoom" });
    const root = store.post(rA.id, { from: "you", text: "deleteBatchTarget root" });
    store.post(rA.id, { from: "you", text: "deleteBatchTarget reply", topic: root.seq });
    expect(Object.keys(store.topicsOf(rA.id))).toEqual([String(root.seq)]);
    // Cached digest hit returns same shape; closing topic invalidates immediately.
    store.closeTopic(rA.id, root.seq, "you", "done");
    expect(store.topicsOf(rA.id)[String(root.seq)]?.closed?.text).toBe("done");
    // Batch delete clears FTS in rA and leaves rB searchable.
    store.deleteMessages(rA.id, [root.seq, root.seq + 1]);
    expect(store.find(rA.id, { words: "deleteBatchTarget" }, 10).messages).toHaveLength(0);
    expect(store.find(rB.id, { words: "keepMeOtherRoom" }, 10).messages).toHaveLength(1);
    // findMessages returns identical rows without computing total count.
    expect(store.findMessages(rB.id, { main: true }, 10).map((m) => m.seq)).toEqual([1]);
  });

  it("#4: codexSubagents handles >2,000 rollout files without thrashing cache and detects newly added subagents", () => {
    const dir = makeTemp("as-perf4-");
    const root = join(dir, "sessions");
    const day = join(root, "2026", "12", "29");
    mkdirSync(day, { recursive: true });
    const repo = join(dir, "repo");
    const parentId = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
    const subId1 = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb";
    const subId2 = "cccccccc-cccc-cccc-cccc-cccccccccccc";
    const normalLine = JSON.stringify({ timestamp: "2026-12-29T00:00:00.000Z", type: "session_meta", payload: { id: "x", cwd: repo } }) + "\n";

    // Create 2,005 normal rollout files (above old 2,000 cap) + 1 subagent.
    for (let i = 0; i < 2005; i++) {
      const hex = i.toString(16).padStart(12, "0");
      writeFileSync(join(day, `rollout-2026-12-29T00-00-00-00000000-0000-0000-0000-${hex}.jsonl`), normalLine);
    }
    writeCodexRollout(root, subId1, repo, "First subagent", parentId);

    const now = Date.now() + 1_000;
    const first = codexSubagents([root], parentId, repo, now, false);
    expect(first.map((r) => r.info.id)).toEqual([subId1]);

    // Warm scan above 2,000 files still finds subId1 and picks up a newly added subId2.
    writeCodexRollout(root, subId2, repo, "Second subagent", parentId);
    const second = codexSubagents([root], parentId, repo, now + 500, false);
    expect(second.map((r) => r.info.id).sort()).toEqual([subId1, subId2]);
  });

  it("#5 & #6402: readRecord reuses bounded cache on unchanged file rev and invalidates on append; openCodeRevision stat fast-path updates on DB write", () => {
    const dir = makeTemp("as-perf5-");
    const file = join(dir, "c1.jsonl");
    const mkUser = (s: number, text: string) => JSON.stringify({ type: "user", cwd: dir, timestamp: new Date(1700000000000 + s * 1000).toISOString(), message: { role: "user", content: text } });
    const mkAsst = (s: number, text: string) => JSON.stringify({ type: "assistant", cwd: dir, timestamp: new Date(1700000000000 + s * 1000).toISOString(), message: { role: "assistant", content: [{ type: "text", text }] } });
    writeFileSync(file, [mkUser(1, "hello"), mkAsst(2, "world")].join("\n") + "\n");

    const r1 = readRecord("claude-code", file, { limit: 20, cwd: dir });
    const r2 = readRecord("claude-code", file, { limit: 20, cwd: dir });
    expect(r1).not.toBeNull();
    expect(r2).toBe(r1); // Cache hit returns identical object on unchanged rev

    appendFileSync(file, mkUser(3, "follow-up") + "\n");
    const r3 = readRecord("claude-code", file, { limit: 20, cwd: dir });
    expect(r3).not.toBe(r1);
    expect(r3?.items.length).toBeGreaterThan(r1!.items.length);

    // OpenCode revision stat fast-path (#6402)
    const ocPath = join(dir, "opencode.db");
    const oc = new DatabaseSync(ocPath);
    oc.exec("CREATE TABLE session_v2 (id TEXT PRIMARY KEY, time_updated INTEGER); CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, seq INTEGER, type TEXT, data TEXT, time_created INTEGER);");
    oc.prepare("INSERT INTO session_v2 VALUES ('s1', 100)").run();
    const rev1 = openCodeRevision(ocPath, "s1");
    expect(rev1).toBe("oc:100:0:0:0:0:0");
    expect(openCodeRevision(ocPath, "s1")).toBe(rev1);
    oc.prepare("INSERT INTO session_message VALUES ('m1', 's1', 1, 'user', '{}', 101)").run();
    const rev2 = openCodeRevision(ocPath, "s1");
    expect(rev2).not.toBe(rev1);
    oc.close();
  });

  it("#6420 #1: agy readRecord invalidates cache when conversations/<id>.db records an error without touching transcript.jsonl", () => {
    const dir = makeTemp("as-perf-agy-");
    const id = "33333333-3333-3333-3333-333333333333";
    const logs = join(dir, "brain", id, ".system_generated", "logs");
    const convs = join(dir, "conversations");
    mkdirSync(logs, { recursive: true });
    mkdirSync(convs, { recursive: true });
    const transcript = join(logs, "transcript.jsonl");
    writeFileSync(
      transcript,
      [
        JSON.stringify({ step_index: 1, type: "USER_INPUT", content: "hi", created_at: "2026-12-29T00:00:01.000Z" }),
        JSON.stringify({ step_index: 2, type: "PLANNER_RESPONSE", content: "working", created_at: "2026-12-29T00:00:02.000Z" }),
      ].join("\n") + "\n",
    );

    const before = readRecord("agy", transcript, { limit: 20, cwd: dir });
    expect(before?.items.some((i) => i.type === "note")).toBe(false);

    // Encode a minimal protobuf payload matching agyErrorOf: field 24 -> field 3 -> field 2 (detail string).
    const encodeVarint = (n: number): number[] => {
      const out: number[] = [];
      let v = n >>> 0;
      while (v >= 0x80) { out.push((v & 0x7f) | 0x80); v >>>= 7; }
      out.push(v);
      return out;
    };
    const encodeField = (num: number, bytes: Uint8Array): Uint8Array => {
      const tag = encodeVarint((num << 3) | 2);
      const len = encodeVarint(bytes.length);
      return Uint8Array.from([...tag, ...len, ...bytes]);
    };
    const detail = new TextEncoder().encode("Error 429, Message: rate limited, Status: RESOURCE_EXHAUSTED");
    const payload = encodeField(24, encodeField(3, encodeField(2, detail)));

    const dbPath = join(convs, `${id}.db`);
    const db = new DatabaseSync(dbPath);
    db.exec("CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)");
    db.prepare("INSERT INTO steps (idx, step_type, step_payload) VALUES (3, 17, ?)").run(payload);
    db.close();

    const after = readRecord("agy", transcript, { limit: 20, cwd: dir });
    expect(after).not.toBe(before);
    expect(after?.items.some((i) => i.type === "note" && i.text.includes("429 rate limited"))).toBe(true);
  });

  it("#6420 #2: openCodeRevision does not cache transient SQLITE_BUSY errors", () => {
    const dir = makeTemp("as-perf-ocbusy-");
    const ocPath = join(dir, "opencode.db");
    const writer = new DatabaseSync(ocPath);
    writer.exec("CREATE TABLE session_v2 (id TEXT PRIMARY KEY, time_updated INTEGER); CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, seq INTEGER, type TEXT, data TEXT, time_created INTEGER);");
    writer.prepare("INSERT INTO session_v2 VALUES ('s1', 100)").run();

    // Hold an exclusive lock so openCodeRevision hits SQLITE_BUSY at this exact file stamp.
    writer.exec("BEGIN EXCLUSIVE");
    expect(openCodeRevision(ocPath, "s1")).toBeNull();
    writer.exec("ROLLBACK");

    // Same file stamp, lock released: must NOT return cached null.
    expect(openCodeRevision(ocPath, "s1")).toBe("oc:100:0:0:0:0:0");
    writer.close();
  });

  it("#6420 #3: openOwned preserves opencode customTitle and recomputes active on cache hit", () => {
    const dir = makeTemp("as-perf-owned-");
    const repo = join(dir, "repo");
    mkdirSync(repo, { recursive: true });
    const ocPath = join(dir, "opencode.db");
    const oc = new DatabaseSync(ocPath);
    oc.exec("CREATE TABLE session_v2 (id TEXT PRIMARY KEY, directory TEXT, title TEXT, model TEXT, time_created INTEGER, time_updated INTEGER, parent_id TEXT); CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, seq INTEGER, type TEXT, data TEXT, time_created INTEGER);");
    oc.prepare("INSERT INTO session_v2 VALUES ('oc_sess_1', ?, 'Original', NULL, 1000, 2000, NULL)").run(repo);
    oc.prepare("INSERT INTO session_message VALUES ('m1', 'oc_sess_1', 1, 'user', ?, 2000)").run(JSON.stringify({ text: "hello" }));
    oc.close();

    const codexSessions = join(dir, "codex", "sessions");
    const cid = "44444444-4444-4444-4444-444444444444";
    const rollout = writeCodexRollout(codexSessions, cid, repo, "Ping");
    const t0 = Date.now();
    utimesSync(rollout, t0 / 1000, t0 / 1000);

    let clock = t0 + 1_000;
    const monitor = new SessionMonitor({
      claudeProjects: join(dir, "claude"),
      codexSessions,
      opencodeDb: ocPath,
      piSessions: join(dir, "pi"),
      excluded: [],
      customTitle: (h, id) => (h === "opencode" && id === "oc_sess_1" ? "My Renamed OC" : null),
    }, () => clock);

    // OpenCode ours=true preserves customTitle via titled().
    const ocFound = monitor.record("opencode", "oc_sess_1", {}, true);
    expect(ocFound?.session.title).toBe("My Renamed OC");

    // Codex ours=true cache hit recomputes `active` as clock moves past ACTIVE_MS (2m).
    const first = monitor.record("codex", cid, {}, true);
    expect(first?.session.active).toBe(true);
    clock = t0 + 10 * 60 * 1000;
    const later = monitor.record("codex", cid, {}, true);
    expect(later?.session.active).toBe(false);
  });

  it("#6436 #1: Codex multi-page thread continuation preserves page-1 title/startedAt and sees new page via record(..., true)", () => {
    const dir = makeTemp("as-perf-pages-");
    const repo = join(dir, "repo");
    mkdirSync(repo, { recursive: true });
    const codexSessions = join(dir, "codex", "sessions");
    const tid = "55555555-5555-5555-5555-555555555555";
    const page2Id = "66666666-6666-6666-6666-666666666666";
    const page1 = writeCodexRollout(codexSessions, tid, repo, "Page one prompt");
    const t0 = Math.floor(Date.now() / 1000) - 60;
    utimesSync(page1, t0, t0);

    const sources: SessionSources = {
      claudeProjects: join(dir, "claude"),
      codexSessions,
      opencodeDb: join(dir, "oc.db"),
      piSessions: join(dir, "pi"),
      excluded: [],
    };
    const monitor = new SessionMonitor(sources);
    const old = monitor.record("codex", tid, {}, true);
    expect(old?.session.title).toBe("Page one prompt");

    // Add continuation rollout page (`_<pageId>.jsonl`) while keeping page 1 on disk.
    const day = join(codexSessions, "2026", "12", "29");
    const page2 = join(day, `rollout-2026-12-29T00-01-00-${tid}_${page2Id}.jsonl`);
    writeFileSync(
      page2,
      [
        JSON.stringify({ timestamp: "2026-12-29T00:01:00.000Z", type: "session_meta", payload: { id: tid, cwd: repo, timestamp: "2026-12-29T00:01:00.000Z" } }),
        JSON.stringify({ timestamp: "2026-12-29T00:01:01.000Z", type: "response_item", payload: { type: "message", role: "user", content: [{ type: "input_text", text: "Page two follow-up" }] } }),
        JSON.stringify({ timestamp: "2026-12-29T00:01:02.000Z", type: "response_item", payload: { type: "message", role: "assistant", content: [{ type: "output_text", text: "Output from page two" }] } }),
      ].join("\n") + "\n",
    );
    utimesSync(page2, t0 + 120, t0 + 120);

    const updated = monitor.record("codex", tid, {}, true);
    expect(JSON.stringify(updated?.record.items)).toContain("Output from page two");
    expect(updated?.session.title).toBe("Page one prompt");
    expect(updated?.session.startedAt).toBe(old?.session.startedAt);

    // Cold SessionMonitor also sees page 2 content with page 1 title/startedAt.
    const cold = new SessionMonitor(sources).record("codex", tid, {}, true);
    expect(JSON.stringify(cold?.record.items)).toContain("Output from page two");
    expect(cold?.session.title).toBe("Page one prompt");
    expect(cold?.session.startedAt).toBe(old?.session.startedAt);
  });

  it("#6436 #2: readRecord cache invalidates on equal-length sub-millisecond rewrite where rounded rev matches", () => {
    const dir = makeTemp("as-perf-subms-");
    const file = join(dir, "c1.jsonl");
    const baseSec = Math.floor(Date.now() / 1000);
    const write = (answer: string, subSec: number) => {
      writeFileSync(
        file,
        [
          JSON.stringify({ type: "user", cwd: dir, timestamp: "2026-12-29T00:00:01.000Z", message: { role: "user", content: "hi" } }),
          JSON.stringify({ type: "assistant", cwd: dir, timestamp: "2026-12-29T00:00:02.000Z", message: { role: "assistant", content: [{ type: "text", text: answer }] } }),
        ].join("\n") + "\n",
      );
      utimesSync(file, baseSec, baseSec + subSec);
    };

    write("Answer A", 0.0001);
    const r1 = readRecord("claude-code", file, { limit: 20, cwd: dir });
    expect(JSON.stringify(r1?.items)).toContain("Answer A");

    write("Answer B", 0.0004);
    const r2 = readRecord("claude-code", file, { limit: 20, cwd: dir });
    expect(r2).not.toBe(r1);
    expect(JSON.stringify(r2?.items)).toContain("Answer B");
  });
});

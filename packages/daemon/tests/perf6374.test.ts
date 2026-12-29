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
});

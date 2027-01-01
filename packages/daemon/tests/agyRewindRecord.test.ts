import { appendFileSync, mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { mountSessions } from "../src/api/sessions.js";
import type { ApiDeps } from "../src/api/shared.js";
import { watchRecord } from "../src/api/terminals.js";
import { agyFacts, agyFullTranscript, agyMessages, agySessions, agyTranscript, pruneAgyLines } from "../src/sessions/agy.js";
import { SessionMonitor } from "../src/sessions/monitor.js";
import { readChanges, readRecord, readStep, recordRev, type RecordItem } from "../src/sessions/record.js";
import type { TerminalHost } from "../src/terminals/host.js";

const CONV_ID = "db8eb24f-79dd-498c-bbf7-3a149d27352d";
const CONV_ID_2 = "34f086b1-2807-42d4-80e7-746324d4bcb4";
const CWD = "/work/demo";

function createAgyHome(): string {
  const dir = mkdtempSync(join(tmpdir(), "agentswitch-agy-rewind-rec-"));
  const sum = new DatabaseSync(join(dir, "conversation_summaries.db"));
  sum.exec(
    "CREATE TABLE conversation_summaries (" +
    "conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT '', preview text NOT NULL DEFAULT '', " +
    "step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, workspace_uris text NOT NULL, " +
    "parent_conversation_id text NOT NULL DEFAULT '', killed numeric NOT NULL DEFAULT false)",
  );
  sum.close();
  mkdirSync(join(dir, "conversations"), { recursive: true });
  return dir;
}

function registerSummary(home: string, id: string, title = "Rewind Test"): void {
  const sum = new DatabaseSync(join(home, "conversation_summaries.db"));
  sum.prepare(
    "INSERT OR REPLACE INTO conversation_summaries (conversation_id, title, last_modified_time, workspace_uris) VALUES (?, ?, ?, ?)",
  ).run(id, title, "2027-01-01 03:00:00+00:00", JSON.stringify([`file://${CWD}`]));
  sum.close();
}

function openConvDb(home: string, id: string, wal = false): DatabaseSync {
  const db = new DatabaseSync(join(home, "conversations", `${id}.db`));
  if (wal) db.exec("PRAGMA journal_mode=WAL;");
  db.exec("CREATE TABLE IF NOT EXISTS steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL DEFAULT 1, step_payload BLOB)");
  return db;
}

function seedSteps(db: DatabaseSync, count: number): void {
  const stmt = db.prepare("INSERT OR REPLACE INTO steps (idx, step_type, step_payload) VALUES (?, 1, NULL)");
  // Commit each fixture in one batch to avoid thousands of disk syncs on CI.
  db.exec("BEGIN");
  try {
    for (let i = 0; i < count; i++) stmt.run(i);
    db.exec("COMMIT");
  } catch (error) {
    db.exec("ROLLBACK");
    throw error;
  }
}

/** Minimal protobuf payload matching `agyErrorOf` (field 5 -> 1 timestamp, field 24 -> 3 -> 1 headline / 2 detail). */
function encodeErrorPayload(detail: string, secs = 1_798_772_410): Uint8Array {
  const varint = (v: number): number[] => {
    const out: number[] = [];
    let n = v >>> 0;
    while (n >= 0x80) { out.push((n & 0x7f) | 0x80); n >>>= 7; }
    out.push(n);
    return out;
  };
  const bytes = (fieldNum: number, payload: Uint8Array): Uint8Array => {
    const key = varint((fieldNum << 3) | 2);
    const len = varint(payload.length);
    const out = new Uint8Array(key.length + len.length + payload.length);
    out.set(key, 0);
    out.set(len, key.length);
    out.set(payload, key.length + len.length);
    return out;
  };
  const num = (fieldNum: number, val: number): Uint8Array => new Uint8Array([...varint(fieldNum << 3), ...varint(val)]);
  const concat = (...parts: Uint8Array[]): Uint8Array => {
    const total = parts.reduce((a, p) => a + p.length, 0);
    const out = new Uint8Array(total);
    let off = 0;
    for (const p of parts) { out.set(p, off); off += p.length; }
    return out;
  };
  const tsMsg = num(1, secs);
  const metaMsg = bytes(1, tsMsg);
  const errInner = concat(bytes(1, new TextEncoder().encode("API Error")), bytes(2, new TextEncoder().encode(detail)));
  const errOuter = bytes(3, errInner);
  return concat(bytes(5, metaMsg), bytes(24, errOuter));
}

function userLine(step: number, text: string, tsSec = step): object {
  const sec = String(tsSec % 60).padStart(2, "0");
  const min = String(Math.floor(tsSec / 60) % 60).padStart(2, "0");
  return {
    step_index: step,
    source: "USER_EXPLICIT",
    type: "USER_INPUT",
    status: "DONE",
    created_at: `2027-01-01T03:${min}:${sec}Z`,
    content: `<USER_REQUEST>\n${text}\n</USER_REQUEST>`,
  };
}

function replyLine(step: number, text: string, tokens = 1000 + step * 100, tsSec = step): object {
  const sec = String(tsSec % 60).padStart(2, "0");
  const min = String(Math.floor(tsSec / 60) % 60).padStart(2, "0");
  return {
    step_index: step,
    source: "MODEL",
    type: "PLANNER_RESPONSE",
    status: "DONE",
    created_at: `2027-01-01T03:${min}:${sec}Z`,
    model: "gemini-4-neon-high",
    input_tokens: tokens,
    content: text,
  };
}

function toolCallLine(step: number, cmd: string, tsSec = step): object {
  const sec = String(tsSec % 60).padStart(2, "0");
  const min = String(Math.floor(tsSec / 60) % 60).padStart(2, "0");
  return {
    step_index: step,
    source: "MODEL",
    type: "PLANNER_RESPONSE",
    status: "DONE",
    created_at: `2027-01-01T03:${min}:${sec}Z`,
    model: "gemini-4-neon-high",
    input_tokens: 1000 + step * 100,
    tool_calls: [{ name: "run_command", args: { CommandLine: JSON.stringify(cmd) } }],
  };
}

function toolOutLine(step: number, out: string, tsSec = step): object {
  const sec = String(tsSec % 60).padStart(2, "0");
  const min = String(Math.floor(tsSec / 60) % 60).padStart(2, "0");
  return {
    step_index: step,
    source: "MODEL",
    type: "GENERIC",
    status: "DONE",
    exit_code: 0,
    created_at: `2027-01-01T03:${min}:${sec}Z`,
    content: out,
  };
}

function writeTranscript(path: string, lines: readonly object[], trailingNewline = true): void {
  mkdirSync(join(path, ".."), { recursive: true });
  writeFileSync(path, lines.map((l) => JSON.stringify(l)).join("\n") + (trailingNewline ? "\n" : ""));
}

function itemSummary(items: readonly RecordItem[]): string[] {
  return items.map((it) => (it.type === "work" ? `work:${it.steps.map((s) => s.text).join(",")}` : `${it.type}:${it.text}`));
}

describe("agy in-place /rewind reflection in Simple View record & watchRecord (#8132)", () => {
  it("Stage A: immediately shrinks record, usage, messages, preview, ETag, and watchRecord rev when SQLite steps are deleted without touching transcript", async () => {
    const home = createAgyHome();
    registerSummary(home, CONV_ID);
    const db = openConvDb(home, CONV_ID, true);
    seedSteps(db, 7);

    const compactPath = agyTranscript(home, CONV_ID);
    const fullPath = agyFullTranscript(home, CONV_ID);
    const initialLines = [
      userLine(0, "turn 1 prompt"),
      toolCallLine(1, "echo live-step"),
      toolOutLine(2, "live-step"),
      replyLine(3, "turn 1 reply", 1500),
      userLine(4, "turn 2 prompt (to rewind)"),
      toolCallLine(5, "echo dead-step"),
      toolOutLine(6, "dead-step"),
    ];
    writeTranscript(compactPath, initialLines);
    writeTranscript(fullPath, initialLines);

    const monitor = new SessionMonitor({
      agyHome: home,
      claudeProjects: join(home, "no-claude"),
      codexSessions: join(home, "no-codex"),
      opencodeDb: join(home, "no-opencode.db"),
      excluded: [],
    });
    const app = new Hono();
    mountSessions(app, { sessions: monitor, targets: {} as ApiDeps["targets"], uploads: {} as ApiDeps["uploads"], version: "test", cwdRules: {} as ApiDeps["cwdRules"] });

    // Initial full state before rewind
    const beforeRec = readRecord("agy", compactPath, { cwd: CWD })!;
    expect(itemSummary(beforeRec.items)).toEqual([
      "user:turn 1 prompt",
      "work:echo live-step",
      "answer:turn 1 reply",
      "user:turn 2 prompt (to rewind)",
      "work:echo dead-step",
    ]);
    const liveWork = beforeRec.items[1]!;
    const deadWork = beforeRec.items[4]!;
    expect(readStep("agy", compactPath, { work: liveWork.id, n: 0, cwd: CWD })?.out).toBe("live-step");
    expect(readStep("agy", compactPath, { work: deadWork.id, n: 0, cwd: CWD })?.out).toBe("dead-step");

    const httpBefore = await app.request(`/sessions/agy/${CONV_ID}/record`);
    expect(httpBefore.status).toBe(200);
    const etagBefore = httpBefore.headers.get("etag")!;
    expect((await app.request(`/sessions/agy/${CONV_ID}/record`, { headers: { "if-none-match": etagBefore } })).status).toBe(304);

    // Start watchRecord before rewind
    const fakeHost = {
      get: (id: string) => (id === "t1" ? { id: "t1", harness: "agy", agentSessionId: CONV_ID } : undefined),
      recordFileOf: () => null,
    } as unknown as TerminalHost;
    const revs: string[] = [];
    const stop = watchRecord(fakeHost, monitor, "t1", (rev) => { revs.push(rev); }, 15);
    try {
      expect(revs).toEqual([beforeRec.rev]);

      // Simulate `agy /rewind` to before turn 2 (idx >= 4 deleted in live WAL DB; transcript files untouched!)
      db.exec("DELETE FROM steps WHERE idx >= 4;");

      await new Promise((r) => setTimeout(r, 80));
      const afterRec = readRecord("agy", compactPath, { cwd: CWD })!;
      expect(afterRec.rev).not.toBe(beforeRec.rev);
      expect(revs[revs.length - 1]).toBe(afterRec.rev);
      expect(itemSummary(afterRec.items)).toEqual([
        "user:turn 1 prompt",
        "work:echo live-step",
        "answer:turn 1 reply",
      ]);
      expect(afterRec.usage).toEqual({ model: "gemini-4-neon-high", used: 1500 });

      // Live work step still expands; rewound work step is rejected.
      expect(readStep("agy", compactPath, { work: liveWork.id, n: 0, cwd: CWD })?.out).toBe("live-step");
      expect(readStep("agy", compactPath, { work: deadWork.id, n: 0, cwd: CWD })).toBeNull();

      // ETag invalidates cleanly (200 instead of stale 304).
      const httpAfter = await app.request(`/sessions/agy/${CONV_ID}/record`, { headers: { "if-none-match": etagBefore } });
      expect(httpAfter.status).toBe(200);
      expect(httpAfter.headers.get("etag")).not.toBe(etagBefore);
      const httpAfterJson = (await httpAfter.json()) as { items: RecordItem[]; rev: string };
      expect(itemSummary(httpAfterJson.items)).toEqual(itemSummary(afterRec.items));
      expect(httpAfterJson.rev).toBe(afterRec.rev);

      // Messages and session previews also reflect the rewound state.
      expect(agyMessages(home, CONV_ID, 20).map((m) => `${m.role}:${m.text}`)).toEqual([
        "user:turn 1 prompt",
        "tool:echo live-step",
        "assistant:turn 1 reply",
      ]);
      expect(agyFacts(home, CONV_ID)?.lastText).toBe("turn 1 reply");
      expect(agySessions(home, 10)[0]?.lastText).toBe("turn 1 reply");

      // Simulate WAL passive-checkpoint frame reuse + second rewind all the way to empty (0 steps)!
      db.exec("PRAGMA wal_checkpoint(RESTART);");
      db.exec("DELETE FROM steps WHERE idx >= 1;");
      const revMid = recordRev("agy", compactPath).rev;
      expect(revMid).not.toBe(afterRec.rev);
      expect(itemSummary(readRecord("agy", compactPath, { cwd: CWD })!.items)).toEqual(["user:turn 1 prompt"]);

      db.exec("DELETE FROM steps;");
      await new Promise((r) => setTimeout(r, 80));
      const emptyRec = readRecord("agy", compactPath, { cwd: CWD })!;
      expect(emptyRec.items).toEqual([]);
      expect(emptyRec.more).toBe(false);
      expect(emptyRec.cursor).toBe(0);
      expect(emptyRec.usage).toBeNull();
      expect(revs[revs.length - 1]).toBe(emptyRec.rev);
      expect(agyMessages(home, CONV_ID, 20)).toEqual([]);
      expect(agyFacts(home, CONV_ID)?.lastText).toBe("");
      expect(agySessions(home, 10)[0]?.lastText).toBe("");
    } finally {
      stop();
      db.close();
    }
  });

  it("Stage B: collapses appended backward step_index rewind branches (both M < N and M > N, multiple rewinds, with and without DB)", () => {
    const home = createAgyHome();
    registerSummary(home, CONV_ID);
    const db = openConvDb(home, CONV_ID, false);
    seedSteps(db, 6);

    const fullPath = agyFullTranscript(home, CONV_ID);
    const compactPath = agyTranscript(home, CONV_ID);
    const v1 = [
      userLine(0, "q1"),
      replyLine(1, "a1", 1000),
      userLine(2, "q2-old"),
      toolCallLine(3, "echo old-tool"),
      toolOutLine(4, "old-tool-out"),
      replyLine(5, "a2-old", 5000),
    ];
    writeTranscript(compactPath, v1);
    writeTranscript(fullPath, v1);

    const oldRec = readRecord("agy", compactPath, { cwd: CWD })!;
    const oldWorkId = oldRec.items[3]!.id;
    expect(readStep("agy", compactPath, { work: oldWorkId, n: 0, cwd: CWD })?.out).toBe("old-tool-out");

    // Rewind to step 2 and send a shorter branch (M = 3 < N = 5) appended to transcript_full.jsonl
    db.exec("DELETE FROM steps WHERE idx >= 2;");
    seedSteps(db, 4);
    const v2Short = [userLine(2, "q2-new"), replyLine(3, "a2-new", 2200)];
    appendFileSync(fullPath, v2Short.map((l) => JSON.stringify(l)).join("\n") + "\n");
    appendFileSync(compactPath, v2Short.map((l) => JSON.stringify(l)).join("\n") + "\n");

    const recShort = readRecord("agy", compactPath, { cwd: CWD })!;
    expect(itemSummary(recShort.items)).toEqual(["user:q1", "answer:a1", "user:q2-new", "answer:a2-new"]);
    expect(recShort.usage).toEqual({ model: "gemini-4-neon-high", used: 2200 });
    expect(readStep("agy", compactPath, { work: oldWorkId, n: 0, cwd: CWD })).toBeNull();

    // Continue past old N (M = 7 > N = 5) with a new tool call
    seedSteps(db, 8);
    const v2More = [
      userLine(4, "q3-new"),
      toolCallLine(5, "echo new-tool"),
      toolOutLine(6, "new-tool-out"),
      replyLine(7, "a3-new", 3300),
    ];
    appendFileSync(fullPath, v2More.map((l) => JSON.stringify(l)).join("\n") + "\n");
    const recLong = readRecord("agy", compactPath, { cwd: CWD })!;
    expect(itemSummary(recLong.items)).toEqual([
      "user:q1",
      "answer:a1",
      "user:q2-new",
      "answer:a2-new",
      "user:q3-new",
      "work:echo new-tool",
      "answer:a3-new",
    ]);
    const newWorkId = recLong.items[5]!.id;
    expect(readStep("agy", compactPath, { work: newWorkId, n: 0, cwd: CWD })?.out).toBe("new-tool-out");
    expect(readStep("agy", compactPath, { work: oldWorkId, n: 0, cwd: CWD })).toBeNull();

    // Second rewind back to step 4 (Stage A: v2 steps 4..7 deleted in DB), then third branch v3
    db.exec("DELETE FROM steps WHERE idx >= 4;");
    expect(itemSummary(readRecord("agy", compactPath, { cwd: CWD })!.items)).toEqual([
      "user:q1",
      "answer:a1",
      "user:q2-new",
      "answer:a2-new",
    ]);
    expect(readStep("agy", compactPath, { work: newWorkId, n: 0, cwd: CWD })).toBeNull();

    seedSteps(db, 6);
    const v3 = [userLine(4, "q3-v3"), replyLine(5, "a3-v3", 4400)];
    appendFileSync(fullPath, v3.map((l) => JSON.stringify(l)).join("\n") + "\n");
    expect(itemSummary(readRecord("agy", compactPath, { cwd: CWD })!.items)).toEqual([
      "user:q1",
      "answer:a1",
      "user:q2-new",
      "answer:a2-new",
      "user:q3-v3",
      "answer:a3-v3",
    ]);
    expect(agyMessages(home, CONV_ID, 20).map((m) => m.text)).toEqual(["q1", "a1", "q2-new", "a2-new", "q3-v3", "a3-v3"]);
    db.close();

    // Standalone transcript file without a companion DB still collapses backward step_index branches.
    const standalone = join(home, "standalone-transcript.jsonl");
    writeTranscript(standalone, [...v1, ...v2Short, ...v2More, ...v3]);
    expect(itemSummary(readRecord("agy", standalone, { cwd: CWD })!.items)).toEqual([
      "user:q1",
      "answer:a1",
      "user:q2-new",
      "answer:a2-new",
      "user:q3-v3",
      "answer:a3-v3",
    ]);
  });

  it("paginates cleanly across rewind boundaries without resurrecting dead branches (including cursor right on rewind point, non-first step_index key, and rewind-to-0)", () => {
    const home = createAgyHome();
    registerSummary(home, CONV_ID_2);
    const db = openConvDb(home, CONV_ID_2, false);
    seedSteps(db, 20);

    const fullPath = agyFullTranscript(home, CONV_ID_2);
    const lines: object[] = [];
    for (let i = 0; i < 10; i++) lines.push(userLine(i, `base-${i}`));
    for (let i = 10; i < 20; i++) lines.push(userLine(i, `dead-${i}`));
    // Put `step_index` AFTER a >64-byte content field on the rewind boundary line to exercise agyMinStepInRange fallback parser!
    lines.push({
      source: "USER_EXPLICIT",
      type: "USER_INPUT",
      status: "DONE",
      created_at: "2027-01-01T03:05:10Z",
      content: `<USER_REQUEST>\nlive-10 ${"x".repeat(80)}\n</USER_REQUEST>`,
      step_index: 10,
    });
    for (let i = 11; i < 20; i++) lines.push(userLine(i, `live-${i}`));
    // Omit trailing newline on final line to exercise EOF validation in agyMinStepInRange!
    writeTranscript(fullPath, lines, false);

    // Page backwards with limit = 10 so page 1 cursor lands EXACTLY on live-10 (right after dead-19)!
    const page1 = readRecord("agy", fullPath, { cwd: CWD, limit: 10 })!;
    expect(page1.more).toBe(true);
    expect(page1.items.map((it) => (it.type === "user" ? it.text.split(" ")[0] : it.type))).toEqual(
      Array.from({ length: 10 }, (_, k) => `live-${10 + k}`),
    );

    const page2 = readRecord("agy", fullPath, { cwd: CWD, limit: 10, before: page1.cursor })!;
    expect(page2.more).toBe(false);
    expect(page2.items.map((it) => (it.type === "user" ? it.text : it.type))).toEqual(
      Array.from({ length: 10 }, (_, k) => `base-${k}`),
    );

    // Also paginate in small pages of 4 across the whole transcript.
    const collected: RecordItem[] = [];
    let before: number | undefined;
    for (let guard = 0; guard < 10; guard++) {
      const p = readRecord("agy", fullPath, { cwd: CWD, limit: 4, ...(before !== undefined ? { before } : {}) })!;
      collected.unshift(...p.items);
      if (!p.more) break;
      before = p.cursor;
    }
    expect(collected.map((it) => (it.type === "user" ? it.text.split(" ")[0] : it.type))).toEqual([
      ...Array.from({ length: 10 }, (_, k) => `base-${k}`),
      ...Array.from({ length: 10 }, (_, k) => `live-${10 + k}`),
    ]);

    // Truncated half-written EOF line must never poison minStepAfterBefore.
    appendFileSync(fullPath, '\n{"step_index":0,"type":"USER_INPUT","content":"half');
    const page2WithTruncEof = readRecord("agy", fullPath, { cwd: CWD, limit: 10, before: page1.cursor })!;
    expect(page2WithTruncEof.items.map((it) => (it.type === "user" ? it.text : it.type))).toEqual(
      Array.from({ length: 10 }, (_, k) => `base-${k}`),
    );

    // Full rewind to step 0 followed by 6 new steps: no phantom `more: true` for dead steps before 0(new).
    db.exec("DELETE FROM steps;");
    seedSteps(db, 6);
    const rewindZeroLines = [
      ...Array.from({ length: 8 }, (_, k) => userLine(k, `ancient-${k}`)),
      ...Array.from({ length: 6 }, (_, k) => userLine(k, `fresh-${k}`)),
    ];
    writeTranscript(fullPath, rewindZeroLines);
    const allFresh = readRecord("agy", fullPath, { cwd: CWD, limit: 6 })!;
    expect(allFresh.more).toBe(false);
    expect(allFresh.cursor).toBe(0);
    expect(allFresh.items.map((it) => (it.type === "user" ? it.text : it.type))).toEqual(
      Array.from({ length: 6 }, (_, k) => `fresh-${k}`),
    );
    const tail3 = readRecord("agy", fullPath, { cwd: CWD, limit: 3 })!;
    expect(tail3.more).toBe(true);
    const prev3 = readRecord("agy", fullPath, { cwd: CWD, limit: 3, before: tail3.cursor })!;
    expect(prev3.more).toBe(false);
    expect(prev3.cursor).toBe(0);
    expect(prev3.items.map((it) => (it.type === "user" ? it.text : it.type))).toEqual(["fresh-0", "fresh-1", "fresh-2"]);
    db.close();
  });

  it("walks cleanly across >2MB dead rewound tails in both Stage A and Stage B", () => {
    const home = createAgyHome();
    registerSummary(home, CONV_ID);
    const db = openConvDb(home, CONV_ID, false);
    const fullPath = agyFullTranscript(home, CONV_ID);

    // Build >2.5 MB of dead steps after step 1 (exceeds WINDOWS[0] = 2 MB).
    const bigPayload = "D".repeat(300 * 1024);
    const lines: object[] = [userLine(0, "kept-prompt"), replyLine(1, "kept-reply", 1200)];
    let step = 2;
    for (let i = 0; i < 9; i++) {
      lines.push(toolCallLine(step++, `echo big-${i}`));
      lines.push(toolOutLine(step++, bigPayload));
    }
    writeTranscript(fullPath, lines);

    // Stage A: DB truncated back to steps 0..1 while >2.7 MB of dead tail sits at EOF!
    seedSteps(db, 2);
    const stageA = readRecord("agy", fullPath, { cwd: CWD })!;
    expect(itemSummary(stageA.items)).toEqual(["user:kept-prompt", "answer:kept-reply"]);
    expect(stageA.more).toBe(false);
    expect(stageA.cursor).toBe(0);

    // Stage B: append new steps 2..3 after the >2.7 MB dead tail!
    seedSteps(db, 4);
    appendFileSync(fullPath, [userLine(2, "after-big-dead"), replyLine(3, "fresh-answer", 1800)].map((l) => JSON.stringify(l)).join("\n") + "\n");
    const stageB = readRecord("agy", fullPath, { cwd: CWD })!;
    expect(itemSummary(stageB.items)).toEqual([
      "user:kept-prompt",
      "answer:kept-reply",
      "user:after-big-dead",
      "answer:fresh-answer",
    ]);
    expect(stageB.more).toBe(false);
    db.close();
  });

  it("notifies watchRecord and updates record when SQLite-only error steps are added or rewound away, and preserves 0-byte DB stub compatibility", async () => {
    const home = createAgyHome();
    registerSummary(home, CONV_ID);
    const db = openConvDb(home, CONV_ID, true);
    seedSteps(db, 2);

    const compactPath = agyTranscript(home, CONV_ID);
    writeTranscript(compactPath, [userLine(0, "hello"), replyLine(1, "world")]);

    const monitor = new SessionMonitor({
      agyHome: home,
      claudeProjects: join(home, "no-claude"),
      codexSessions: join(home, "no-codex"),
      opencodeDb: join(home, "no-opencode.db"),
      excluded: [],
    });
    const fakeHost = {
      get: (id: string) => (id === "t1" ? { id: "t1", harness: "agy", agentSessionId: CONV_ID } : undefined),
      recordFileOf: () => null,
    } as unknown as TerminalHost;

    const revs: string[] = [];
    const stop = watchRecord(fakeHost, monitor, "t1", (rev) => { revs.push(rev); }, 15);
    try {
      const r0 = readRecord("agy", compactPath, { cwd: CWD })!;
      expect(itemSummary(r0.items)).toEqual(["user:hello", "answer:world"]);

      // Insert SQLite-only step_type=17 error at idx=2 without modifying transcript.jsonl.
      db.prepare("INSERT INTO steps (idx, step_type, step_payload) VALUES (2, 17, ?)").run(
        encodeErrorPayload("API error (attempt 1): Error 429, Message: rate limited, Status: RESOURCE_EXHAUSTED"),
      );
      await new Promise((r) => setTimeout(r, 80));
      const r1 = readRecord("agy", compactPath, { cwd: CWD })!;
      expect(r1.rev).not.toBe(r0.rev);
      expect(revs[revs.length - 1]).toBe(r1.rev);
      expect(itemSummary(r1.items)).toEqual(["user:hello", "answer:world", "note:Error: 429 rate limited"]);

      // Rewind removes the error step.
      db.exec("DELETE FROM steps WHERE idx >= 2;");
      await new Promise((r) => setTimeout(r, 80));
      const r2 = readRecord("agy", compactPath, { cwd: CWD })!;
      expect(r2.rev).not.toBe(r1.rev);
      expect(revs[revs.length - 1]).toBe(r2.rev);
      expect(itemSummary(r2.items)).toEqual(["user:hello", "answer:world"]);
    } finally {
      stop();
      db.close();
    }

    // 0-byte placeholder DB stub must NOT wipe transcript lines.
    registerSummary(home, CONV_ID_2);
    writeFileSync(join(home, "conversations", `${CONV_ID_2}.db`), "");
    const stubPath = agyTranscript(home, CONV_ID_2);
    writeTranscript(stubPath, [userLine(0, "stub-ok"), replyLine(1, "stub-reply")]);
    expect(itemSummary(readRecord("agy", stubPath, { cwd: CWD })!.items)).toEqual(["user:stub-ok", "answer:stub-reply"]);

    // Pure helper edge cases: lines without step_index kept in live sections, dropped inside abandoned branches.
    const mixed = [
      { s: 0, id: "a" },
      { s: null, id: "no-idx-live" },
      { s: 1, id: "b-old" },
      { s: null, id: "no-idx-dead" },
      { s: 2, id: "c-old" },
      { s: 1, id: "b-new" },
    ];
    expect(pruneAgyLines(mixed, (x) => x.s, Infinity).kept.map((x) => x.id)).toEqual(["a", "no-idx-live", "b-new"]);
  });

  it("recovers cleanly after transient SQLITE_BUSY without poisoning RECORD_CACHE or AGY_META_CACHE, and detects same-idx error replacement (#8140)", () => {
    for (const which of ["page", "preview", "wal"] as const) {
      const home = createAgyHome();
      registerSummary(home, CONV_ID, "");
      const db = openConvDb(home, CONV_ID, which === "wal");
      try {
        seedSteps(db, 4);
        const path = agyTranscript(home, CONV_ID);
        writeTranscript(path, [userLine(0, "keep"), replyLine(1, "kept"), userLine(2, "old"), replyLine(3, "removed")]);
        if (which === "preview") expect(agySessions(home, 1)[0]?.lastText).toBe("removed");
        else expect(itemSummary(readRecord("agy", path, { cwd: CWD })!.items)).toContain("answer:removed");

        db.exec("DELETE FROM steps WHERE idx >= 2;");
        db.exec("BEGIN EXCLUSIVE;");
        const started = performance.now();
        if (which === "preview") agySessions(home, 1);
        else readRecord("agy", path, { cwd: CWD });
        const elapsed = performance.now() - started;
        db.exec("ROLLBACK;");
        // Bounded busy wait (well under 1s, never double-blocking for 3s+).
        expect(elapsed).toBeLessThan(1_000);

        if (which === "preview") {
          expect(agySessions(home, 1)[0]?.lastText).toBe("kept");
        } else {
          const post = readRecord("agy", path, { cwd: CWD })!;
          expect(itemSummary(post.items)).toEqual(["user:keep", "answer:kept"]);
          expect(post.rev).toBe(recordRev("agy", path).rev);
        }
      } finally {
        db.close();
      }
    }

    // Replacing a SQLite-only error step at the exact same idx (429 -> 500) must change both recordRev and readRecord.rev.
    for (const wal of [false, true]) {
      const home = createAgyHome();
      registerSummary(home, CONV_ID);
      const db = openConvDb(home, CONV_ID, wal);
      try {
        const path = agyTranscript(home, CONV_ID);
        writeTranscript(path, [userLine(0, "hello"), replyLine(1, "world")]);
        seedSteps(db, 2);
        const put = db.prepare("INSERT INTO steps (idx, step_type, step_payload) VALUES (2, 17, ?)");
        put.run(encodeErrorPayload("API error (attempt 1): Error 429, Message: rate limited, Status: RESOURCE_EXHAUSTED"));
        const a = readRecord("agy", path, { cwd: CWD })!;
        expect(itemSummary(a.items)).toEqual(["user:hello", "answer:world", "note:Error: 429 rate limited"]);

        db.exec("DELETE FROM steps WHERE idx >= 2;");
        put.run(encodeErrorPayload("API error (attempt 2): Error 500, Message: server died, Status: INTERNAL"));
        const b = readRecord("agy", path, { cwd: CWD })!;
        expect(itemSummary(b.items)).toEqual(["user:hello", "answer:world", "note:Error: 500 server died"]);
        expect(b.rev).not.toBe(a.rev);
        expect(recordRev("agy", path).rev).toBe(b.rev);
      } finally {
        db.close();
      }
    }
  });

  it("keeps agyMessages, agyFacts, agySessions preview/empty-title fallback, and readChanges consistent across >512KB abandoned tails (#8142)", () => {
    // 1) 400 abandoned turns (~680 KB > 512 KB TAIL_BYTES) rewound back to step 1: preview & messages recover kept turn.
    {
      const home = createAgyHome();
      registerSummary(home, CONV_ID, "");
      const db = openConvDb(home, CONV_ID, false);
      try {
        const path = agyTranscript(home, CONV_ID);
        const rows: object[] = [userLine(0, "keep"), replyLine(1, "kept-answer")];
        for (let i = 0; i < 400; i++) rows.push(userLine(2 + i * 2, `old-${i}`), replyLine(3 + i * 2, `old-${i}${"x".repeat(1600)}`));
        writeTranscript(path, rows);
        seedSteps(db, rows.length);
        db.exec("DELETE FROM steps WHERE idx >= 2;");

        expect(itemSummary(readRecord("agy", path, { cwd: CWD })!.items)).toEqual(["user:keep", "answer:kept-answer"]);
        expect(agyFacts(home, CONV_ID)?.lastText).toBe("kept-answer");
        expect(agySessions(home, 1)[0]?.lastText).toBe("kept-answer");
        expect(agyMessages(home, CONV_ID, 10).map((m) => m.text)).toEqual(["keep", "kept-answer"]);
      } finally {
        db.close();
      }
    }

    // 2) Rewind to step 0 past 400 abandoned turns then new chat: empty-title fallback must pick `new-title`, not `old-0`.
    {
      const home = createAgyHome();
      registerSummary(home, CONV_ID, "");
      const db = openConvDb(home, CONV_ID, false);
      try {
        const path = agyTranscript(home, CONV_ID);
        const rows: object[] = [];
        for (let i = 0; i < 400; i++) rows.push(userLine(i * 2, `old-${i}`), replyLine(1 + i * 2, `old-${i}${"x".repeat(1600)}`));
        writeTranscript(path, rows);
        seedSteps(db, rows.length);
        db.exec("DELETE FROM steps;");
        seedSteps(db, 2);
        appendFileSync(path, [userLine(0, "new-title"), replyLine(1, "new-answer")].map((l) => JSON.stringify(l)).join("\n") + "\n");

        expect(itemSummary(readRecord("agy", path, { cwd: CWD })!.items)).toEqual(["user:new-title", "answer:new-answer"]);
        expect(agySessions(home, 1)[0]?.title).toBe("new-title");
        expect(agySessions(home, 1)[0]?.lastText).toBe("new-answer");
      } finally {
        db.close();
      }
    }

    // 3) Abandoned work item whose live replacement straddles the exact `at + 8 MiB` slice boundary (or starts just before/after it)
    //    must NEVER leak through readStep/readChanges, and unaligned `before` mid-line must NEVER leak through readRecord (#8143).
    for (const delta of [-40, 0, 512]) {
      const home = createAgyHome();
      registerSummary(home, CONV_ID);
      const db = openConvDb(home, CONV_ID, false);
      try {
        const path = agyTranscript(home, CONV_ID);
        seedSteps(db, 6);
        const keepLines = [userLine(0, "keep")];
        const deadLines = [toolCallLine(1, "echo dead-work"), toolOutLine(2, "dead-out"), userLine(3, "dead-q"), replyLine(4, "dead-a")];
        writeTranscript(path, [...keepLines, ...deadLines]);
        const work = readRecord("agy", path, { cwd: CWD })!.items.find((i) => i.type === "work")!.id;
        const workAt = Number(work.split(".")[0]);
        expect(readStep("agy", path, { work, n: 0, cwd: CWD })?.out).toBe("dead-out");

        const currentSize = Buffer.byteLength([...keepLines, ...deadLines].map((l) => JSON.stringify(l) + "\n").join(""));
        const targetStart = workAt + 8 * 1024 * 1024 + delta;
        const emptyFillerLen = Buffer.byteLength(JSON.stringify(toolOutLine(5, "")) + "\n");
        const padLen = Math.max(0, targetStart - currentSize - emptyFillerLen);
        appendFileSync(path, JSON.stringify(toolOutLine(5, "x".repeat(padLen))) + "\n");
        const newAnchorOffset = Buffer.byteLength([...keepLines, ...deadLines, toolOutLine(5, "x".repeat(padLen))].map((l) => JSON.stringify(l) + "\n").join(""));

        // Rewind back to step 1 (exact step_index of dead work!) and write new branch starting at step_index=1 straddling `workAt + 8 MiB` when delta = -40.
        db.exec("DELETE FROM steps WHERE idx >= 1;");
        seedSteps(db, 3);
        appendFileSync(path, [userLine(1, "new-anchor-prompt"), replyLine(2, "new-anchor-reply")].map((l) => JSON.stringify(l)).join("\n") + "\n");

        expect(readStep("agy", path, { work, n: 0, cwd: CWD })).toBeNull();
        expect(readChanges("agy", path, { work, cwd: CWD })).toBeNull();

        expect(readRecord("agy", path, { cwd: CWD, before: newAnchorOffset + 25 })!.items.map((i) => (i.type === "user" ? i.text : i.type))).toEqual(["keep"]);
      } finally {
        db.close();
      }
    }
  });

  it("resolves live first-turn title and startedAt even when post-rewind-to-0 chat exceeds 512 KiB (#8155)", () => {
    // 1) 180 old turns -> rewind to 0 -> 300 new turns (>512 KiB new branch, warm cache + cold cache)
    for (const warm of [true, false]) {
      const home = createAgyHome();
      registerSummary(home, CONV_ID, "");
      const db = openConvDb(home, CONV_ID, false);
      try {
        const path = agyTranscript(home, CONV_ID);
        const makeTurns = (count: number, tag: string, baseSec: number) =>
          Array.from({ length: count }, (_, i) => [
            userLine(2 * i, `${tag}-q${i}`, baseSec + 2 * i),
            replyLine(2 * i + 1, `${tag}-a${i} ${"r".repeat(1600)}`, 1000, baseSec + 2 * i + 1),
          ]).flat();
        seedSteps(db, 180 * 2);
        writeTranscript(path, makeTurns(180, "old", 0));
        if (warm) expect(agySessions(home, 1)[0]?.title).toBe("old-q0");

        db.exec("DELETE FROM steps;");
        seedSteps(db, 300 * 2);
        appendFileSync(path, makeTurns(300, "new", 12).map((l) => JSON.stringify(l)).join("\n") + "\n");

        const meta = agySessions(home, 1)[0]!;
        expect(meta.title).toBe("new-q0");
        expect(meta.startedAt).toBe(Date.parse("2027-01-01T03:00:12Z"));
        expect(meta.lastText.startsWith("new-a299 ")).toBe(true);

        // Subsequent normal append keeps cached head without reverting to old-q0.
        seedSteps(db, 301 * 2);
        appendFileSync(path, [userLine(600, "new-q300", 700), replyLine(601, "new-a300", 1000, 701)].map((l) => JSON.stringify(l)).join("\n") + "\n");
        const meta2 = agySessions(home, 1)[0]!;
        expect(meta2.title).toBe("new-q0");
        expect(meta2.startedAt).toBe(Date.parse("2027-01-01T03:00:12Z"));
        expect(meta2.lastText).toBe("new-a300");
      } finally {
        db.close();
      }
    }

    // 2) Single new turn with 600 KiB tool output in transcript_full.jsonl (both compact & full present)
    {
      const home = createAgyHome();
      registerSummary(home, CONV_ID, "");
      const db = openConvDb(home, CONV_ID, false);
      try {
        const compact = agyTranscript(home, CONV_ID);
        const full = agyFullTranscript(home, CONV_ID);
        const makeOne = (tag: string, chars: number, baseSec: number) => [
          userLine(0, tag, baseSec),
          toolCallLine(1, "echo example", baseSec + 1),
          toolOutLine(2, "x".repeat(chars), baseSec + 2),
          replyLine(3, `${tag}-last`, 1000, baseSec + 3),
        ];
        seedSteps(db, 4);
        writeTranscript(compact, makeOne("old", 60, 0));
        writeTranscript(full, makeOne("old", 300 * 1024, 0));
        expect(agySessions(home, 1)[0]?.title).toBe("old");

        db.exec("DELETE FROM steps;");
        seedSteps(db, 4);
        appendFileSync(compact, makeOne("new", 60, 12).map((l) => JSON.stringify(l)).join("\n") + "\n");
        appendFileSync(full, makeOne("new", 600 * 1024, 12).map((l) => JSON.stringify(l)).join("\n") + "\n");

        const meta = agySessions(home, 1)[0]!;
        expect(meta.title).toBe("new");
        expect(meta.lastText).toBe("new-last");
        expect(meta.startedAt).toBe(Date.parse("2027-01-01T03:00:12Z"));
      } finally {
        db.close();
      }
    }
  });
});

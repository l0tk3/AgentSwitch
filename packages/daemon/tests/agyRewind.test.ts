/** Antigravity (`agy`) Rewind tests: transcript turn-boundary cutting, ACP `session/fork` helper (with fail-closed
 *  truncation verification & transcript prefix seeding), and `SeatRewind` end-to-end terminal rewind & room recall. */

import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, expect, it } from "vitest";
import { SeatRewind, type RewindDeps } from "../src/api/roomRewind.js";
import {
  agyCutAtPoint,
  agyCutBeforeHanded,
  agyCutBeforeRead,
  agyCutBeforeSent,
  agyPoints,
} from "../src/rooms/rewind.js";
import { RoomError, RoomStore } from "../src/rooms/store.js";
import { agyFullTranscript, agyTranscript } from "../src/sessions/agy.js";
import { forkAgySession } from "../src/sessions/agyFork.js";
import type { TerminalHost, TerminalInfo } from "../src/terminals/host.js";

const OLD_ID = "11111111-1111-4111-8111-111111111111";
const NEW_ID = "22222222-2222-4222-8222-222222222222";
const ts = (m: number) => new Date(Date.UTC(2026, 11, 30, 10, m, 0)).toISOString();

function roomEnv(room: string, seq: number, body: string, from = "you"): string {
  return `[Room ${room} · #${seq}]\nFrom: @${from} (the user)\nTo: @dev (you)\n10:0${seq}\n\n${body}\n\n---\n\nMessage from the user.`;
}

function sampleTranscript(): string[] {
  return [
    { step_index: 0, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(0), content: "<USER_REQUEST>\ninitial setup\n</USER_REQUEST>\n<ADDITIONAL_METADATA>meta</ADDITIONAL_METADATA>" },
    { step_index: 1, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: ts(1), content: "ready" },
    { step_index: 2, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(2), content: `<USER_REQUEST>\n${roomEnv("login", 2, "please check auth")}\n</USER_REQUEST>` },
    {
      step_index: 3, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: ts(3), content: "",
      tool_calls: [{ name: "call_mcp_tool", args: { ServerName: "\"agentswitch\"", ToolName: "\"room_post\"", Arguments: "{\"text\":\"checking\"}" } }],
    },
    { step_index: 4, source: "MODEL", type: "GENERIC", status: "DONE", created_at: ts(3), content: "Created At: 2026-12-30T18:03:00+08:00\nCompleted At: 2026-12-30T18:03:01+08:00\n#3 sent in \"login\".\n@you: sees it" },
    {
      step_index: 5, source: "SYSTEM", type: "SYSTEM_MESSAGE", status: "DONE", created_at: ts(4),
      content: `The following is a <SYSTEM_MESSAGE> not actually sent by the user.\n\n<SYSTEM_MESSAGE>\nStop hook blocked termination: ${roomEnv("login", 4, "also check tokens")}\n</SYSTEM_MESSAGE>`,
    },
    { step_index: 6, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: ts(5), content: "done checking" },
    { step_index: 7, source: "SYSTEM", type: "CHECKPOINT", status: "DONE", created_at: ts(6), content: "# Resuming from a compaction\n[Room login · #2]" },
    { step_index: 8, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(7), content: "<USER_REQUEST>\nnow run tests\n</USER_REQUEST>" },
    {
      step_index: 9, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: ts(8), content: "",
      tool_calls: [
        { name: "call_mcp_tool", args: { ServerName: "\"agentswitch\"", ToolName: "\"room_read\"", Arguments: "{\"room\":\"other\",\"seq\":5}" } },
        { name: "call_mcp_tool", args: { ServerName: "\"agentswitch\"", ToolName: "\"room_read\"", Arguments: "{\"room\":\"room-login-id\",\"seq\":6}" } },
      ],
    },
    { step_index: 10, source: "MODEL", type: "GENERIC", status: "DONE", created_at: ts(8), content: "Created At: 2026-12-30T18:08:00+08:00\nCompleted At: 2026-12-30T18:08:01+08:00\n#5 12-30 10:08 @you\nother room message" },
    { step_index: 11, source: "MODEL", type: "GENERIC", status: "DONE", created_at: ts(8), content: "Created At: 2026-12-30T18:08:01+08:00\nCompleted At: 2026-12-30T18:08:02+08:00\n#6 12-30 10:08 @you → @ui\nread by id" },
    { step_index: 12, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(9), content: `<USER_REQUEST>\n${roomEnv("login", 7, "final check")}\n</USER_REQUEST>` },
    { step_index: 13, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: ts(10), content: "all good" },
  ].map((e) => JSON.stringify(e));
}

describe("agy transcript rewind points and cuts", () => {
  const lines = sampleTranscript();

  it("agyPoints lists USER_INPUT turns after the first, stripping wrappers and skipping CHECKPOINT/SYSTEM_MESSAGE", () => {
    const pts = agyPoints(lines);
    expect(pts.map((p) => ({ id: p.id, kind: p.kind, room: p.room, seqs: p.seqs, text: p.text }))).toEqual([
      { id: "2", kind: "room", room: "login", seqs: [2], text: "please check auth" },
      { id: "8", kind: "you", room: undefined, seqs: undefined, text: "now run tests" },
      { id: "12", kind: "room", room: "login", seqs: [7], text: "final check" },
    ]);
  });

  it("agyCutAtPoint returns exact prevTurnStep and collects both USER_INPUT and Stop-hook SYSTEM_MESSAGE deliveries", () => {
    const cut = agyCutAtPoint(lines, 2, "login")!;
    expect(cut).toMatchObject({ line: 2, beforeStep: 2, prevTurnStep: 0, handed: [2, 4, 7], first: [2], at: Date.parse(ts(2)) });
    expect(agyCutAtPoint(lines, 8, "login")).toMatchObject({ line: 8, beforeStep: 8, prevTurnStep: 2, handed: [7], first: [] });
    expect(agyCutAtPoint(lines, 0, "login")).toMatchObject({ line: 0, beforeStep: 0, prevTurnStep: null });
    // Non-USER_INPUT steps are not valid cut points.
    expect(agyCutAtPoint(lines, 5, "login")).toBeNull();
    expect(agyCutAtPoint(lines, 7, "login")).toBeNull();
  });

  it("agyCutBeforeHanded matches both PTY USER_INPUT and Stop-hook SYSTEM_MESSAGE, cutting at enclosing turn", () => {
    // PTY delivery at step 2
    expect(agyCutBeforeHanded(lines, "login", 2)).toMatchObject({ line: 2, beforeStep: 2, prevTurnStep: 0, handed: [2, 4, 7], first: [2] });
    // Stop-hook delivery at step 5 -> encloses back to turn step 2 (prevTurnStep 0), and preserves #2 and #7 in handed!
    expect(agyCutBeforeHanded(lines, "login", 4)).toMatchObject({ line: 2, beforeStep: 2, prevTurnStep: 0, handed: [2, 4, 7], first: [4] });
    // Quoted envelope inside plain prompt is ignored.
    const quoted = [
      lines[0]!, lines[1]!,
      JSON.stringify({ step_index: 2, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(2), content: `<USER_REQUEST>\nplease inspect:\n${roomEnv("login", 99, "quoted")}\n</USER_REQUEST>` }),
    ];
    expect(agyCutBeforeHanded(quoted, "login", 99)).toBeNull();
    // First-turn delivery yields line 0 (cannot empty conversation).
    const firstTurnOnly = [
      JSON.stringify({ step_index: 0, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(0), content: `<USER_REQUEST>\n${roomEnv("login", 1, "first")}\n</USER_REQUEST>` }),
    ];
    expect(agyCutBeforeHanded(firstTurnOnly, "login", 1)).toMatchObject({ line: 0, beforeStep: 0, prevTurnStep: null });
  });

  it("agyCutBeforeSent matches room_post (call_mcp_tool and direct) and ignores non-room_post tool output", () => {
    expect(agyCutBeforeSent(lines, "login", 3)).toMatchObject({ line: 2, beforeStep: 2, prevTurnStep: 0, handed: [2, 4, 7], first: [3] });
    expect(agyCutBeforeSent(lines, "other", 3)).toBeNull();

    // Direct eager MCP tool name
    const eager = [
      lines[0]!, lines[1]!, lines[2]!,
      JSON.stringify({ step_index: 3, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: ts(3), content: "", tool_calls: [{ name: "mcp__agentswitch__room_post", args: { text: "\"hi\"" } }] }),
      JSON.stringify({ step_index: 4, source: "MODEL", type: "GENERIC", status: "DONE", created_at: ts(3), content: "#8 sent in \"login\"." }),
    ];
    expect(agyCutBeforeSent(eager, "login", 8)).toMatchObject({ line: 2, beforeStep: 2, prevTurnStep: 0, first: [8] });

    // False positive guard: run_command printing `#3 sent in "login"` is NOT a room_post.
    const fakeShell = [
      lines[0]!, lines[1]!, lines[2]!,
      JSON.stringify({ step_index: 3, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: ts(3), content: "", tool_calls: [{ name: "run_command", args: { CommandLine: "\"echo #3 sent in login\"" } }] }),
      JSON.stringify({ step_index: 4, source: "MODEL", type: "GENERIC", status: "DONE", created_at: ts(3), content: "#3 sent in \"login\"." }),
    ];
    expect(agyCutBeforeSent(fakeShell, "login", 3)).toBeNull();
  });

  it("agyCutBeforeRead distinguishes rooms accurately even across parallel room_read calls", () => {
    // seq 5 was read from room "other", NOT "login" (even though a sibling call in the same reply read "room-login-id" seq 6)
    expect(agyCutBeforeRead(lines, "login", 5, "room-login-id")).toBeNull();
    expect(agyCutBeforeRead(lines, "other", 5)).toMatchObject({ line: 8, beforeStep: 8, prevTurnStep: 2, read: true, first: [5] });
    // seq 6 was read by roomId "room-login-id"
    expect(agyCutBeforeRead(lines, "login", 6)).toBeNull();
    expect(agyCutBeforeRead(lines, "login", 6, "room-login-id")).toMatchObject({ line: 8, beforeStep: 8, prevTurnStep: 2, read: true, first: [6], handed: [7] });
  });
});

function createStepsDb(dbPath: string, maxIdx: number): void {
  mkdirSync(join(dbPath, ".."), { recursive: true });
  const db = new DatabaseSync(dbPath);
  db.exec("CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)");
  const ins = db.prepare("INSERT INTO steps (idx, step_type, step_payload) VALUES (?, 1, X'00')");
  for (let i = 0; i <= maxIdx; i++) ins.run(i);
  db.close();
}

function makeFakeAgyScript(dir: string, behavior: string): string {
  const scriptPath = join(dir, "fake-agy.mjs");
  const src = `#!/usr/bin/env node
import { DatabaseSync } from "node:sqlite";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const geminiArg = process.argv.find((a) => a.startsWith("--gemini_dir="));
const geminiDir = geminiArg ? geminiArg.slice("--gemini_dir=".length) : "";
const home = join(geminiDir, "antigravity-cli");
const behavior = ${JSON.stringify(behavior)};
const seen = [];

let buf = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  buf += chunk;
  for (let i = buf.indexOf("\\n"); i >= 0; i = buf.indexOf("\\n")) {
    const raw = buf.slice(0, i).trim();
    buf = buf.slice(i + 1);
    if (!raw) continue;
    const msg = JSON.parse(raw);
    seen.push(msg);
    if (msg.method === "initialize") {
      if (behavior === "no_fork_cap") {
        process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentCapabilities: { sessionCapabilities: {} } } }) + "\\n");
        continue;
      }
      process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentCapabilities: { sessionCapabilities: { fork: {} } } } }) + "\\n");
      continue;
    }
    if (msg.method === "session/fork") {
      writeFileSync(join(geminiDir, "last-fork.json"), JSON.stringify({ argv: process.argv.slice(2), params: msg.params }));
      if (behavior === "hang") continue;
      if (behavior === "subagent_error") {
        process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, error: { code: -32603, message: "failed to fork conversation: forking is not supported for conversations that have invoked subagents" } }) + "\\n");
        continue;
      }
      const newId = ${JSON.stringify(NEW_ID)};
      const dbPath = join(home, "conversations", newId + ".db");
      mkdirSync(join(home, "conversations"), { recursive: true });
      const db = new DatabaseSync(dbPath);
      db.exec("CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)");
      const maxIdx = behavior === "untruncated" ? 13 : 1;
      const ins = db.prepare("INSERT INTO steps (idx, step_type, step_payload) VALUES (?, 1, X'00')");
      for (let k = 0; k <= maxIdx; k++) ins.run(k);
      db.close();
      process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { sessionId: newId } }) + "\\n");
    }
  }
});
`;
  writeFileSync(scriptPath, src, { mode: 0o755 });
  chmodSync(scriptPath, 0o755);
  return scriptPath;
}

describe("forkAgySession (ACP session/fork helper)", () => {
  function setupEnv(behavior: string) {
    const root = mkdtempSync(join(tmpdir(), "as-agy-fork-"));
    const geminiDir = join(root, "gemini");
    const home = join(geminiDir, "antigravity-cli");
    createStepsDb(join(home, "conversations", `${OLD_ID}.db`), 13);
    const lines = sampleTranscript();
    mkdirSync(join(home, "brain", OLD_ID, ".system_generated", "logs"), { recursive: true });
    writeFileSync(agyTranscript(home, OLD_ID), `${lines.join("\n")}\n`);
    writeFileSync(agyFullTranscript(home, OLD_ID), `${lines.join("\n")}\n`);
    const bin = makeFakeAgyScript(root, behavior);
    return { root, geminiDir, home, bin };
  }

  it("sends exact _meta.jetbrains.air.fork.messageId, validates DB truncation, and seeds truncated transcripts with 0o600", async () => {
    const { geminiDir, home, bin } = setupEnv("ok");
    const res = await forkAgySession({
      agyBinary: bin,
      geminiDir,
      sessionId: OLD_ID,
      cwd: geminiDir,
      beforeStepIndex: 2,
      prevTurnStepIndex: 0,
    });
    expect(res.id).toBe(NEW_ID);
    expect(existsSync(res.dbPath)).toBe(true);

    const recorded = JSON.parse(readFileSync(join(geminiDir, "last-fork.json"), "utf8")) as { argv: string[]; params: Record<string, unknown> };
    expect(recorded.argv).toContain("acp");
    expect(recorded.argv).toContain(`--gemini_dir=${geminiDir}`);
    expect(recorded.params).toMatchObject({
      sessionId: OLD_ID,
      cwd: geminiDir,
      mcpServers: [],
      _meta: { jetbrains: { air: { fork: { messageId: "step-0" } } } },
    });

    const compactLines = readFileSync(agyTranscript(home, NEW_ID), "utf8").trim().split("\n").map((l) => JSON.parse(l) as { step_index: number });
    const fullLines = readFileSync(agyFullTranscript(home, NEW_ID), "utf8").trim().split("\n").map((l) => JSON.parse(l) as { step_index: number });
    expect(compactLines.map((x) => x.step_index)).toEqual([0, 1]);
    expect(fullLines.map((x) => x.step_index)).toEqual([0, 1]);
    expect(statSync(agyTranscript(home, NEW_ID)).mode & 0o777).toBe(0o600);
  });

  it("fails closed and deletes bogus fork DB when agy ignores the fork anchor (MAX(idx) >= beforeStepIndex)", async () => {
    const { geminiDir, home, bin } = setupEnv("untruncated");
    await expect(forkAgySession({
      agyBinary: bin,
      geminiDir,
      sessionId: OLD_ID,
      cwd: geminiDir,
      beforeStepIndex: 2,
      prevTurnStepIndex: 0,
    })).rejects.toThrow(/未按指定回退点截断/);
    expect(existsSync(join(home, "conversations", `${NEW_ID}.db`))).toBe(false);
  });

  it("translates subagent fork error into a clear Chinese message", async () => {
    const { geminiDir, bin } = setupEnv("subagent_error");
    await expect(forkAgySession({
      agyBinary: bin,
      geminiDir,
      sessionId: OLD_ID,
      cwd: geminiDir,
      beforeStepIndex: 2,
      prevTurnStepIndex: 0,
    })).rejects.toThrow(/子代理/);
  });

  it("rejects cleanly when agy does not advertise sessionCapabilities.fork", async () => {
    const { geminiDir, bin } = setupEnv("no_fork_cap");
    await expect(forkAgySession({
      agyBinary: bin,
      geminiDir,
      sessionId: OLD_ID,
      cwd: geminiDir,
      beforeStepIndex: 2,
      prevTurnStepIndex: 0,
    })).rejects.toThrow(/不支持会话分叉/);
  });

  it("enforces timeoutMs and kills hung agy acp child", async () => {
    const { geminiDir, bin } = setupEnv("hang");
    await expect(forkAgySession({
      agyBinary: bin,
      geminiDir,
      sessionId: OLD_ID,
      cwd: geminiDir,
      beforeStepIndex: 2,
      prevTurnStepIndex: 0,
      timeoutMs: 300,
    })).rejects.toThrow(/超时/);
  });

  it("validates sessionId UUID and source DB existence before spawning", async () => {
    const root = mkdtempSync(join(tmpdir(), "as-agy-fork-bad-"));
    await expect(forkAgySession({
      agyBinary: "/bin/false",
      geminiDir: root,
      sessionId: "not-a-uuid",
      cwd: root,
      beforeStepIndex: 2,
      prevTurnStepIndex: 0,
    })).rejects.toThrow(/无效的 Antigravity 会话 ID/);
    await expect(forkAgySession({
      agyBinary: "/bin/false",
      geminiDir: root,
      sessionId: OLD_ID,
      cwd: root,
      beforeStepIndex: 2,
      prevTurnStepIndex: 0,
    })).rejects.toThrow(/找不到该 Antigravity 会话的数据库文件/);
  });
});

describe("SeatRewind end-to-end for agy", () => {
  function setupSeat(forkImpl?: NonNullable<RewindDeps["forkAgy"]>) {
    const home = mkdtempSync(join(tmpdir(), "as-agy-seat-"));
    let now = Date.UTC(2026, 11, 30, 10, 0, 0);
    const store = new RoomStore(home, () => now);
    const room = store.create({ name: "login" });
    const otherRoom = store.create({ name: "design" });
    const was = { agent: "agy", name: "dev", cwd: "/work", model: "gemini-4-neon-high", profile: "work-key" };
    const dev = store.seat(room.id, { terminal: "t-agy-1", was }).handle;
    const otherHandle = store.seat(otherRoom.id, { terminal: "t-agy-1", was }).handle;
    store.note(room.id, dev, { id: OLD_ID, cwd: "/work", profile: "work-key" });
    store.note(otherRoom.id, otherHandle, { id: OLD_ID, cwd: "/work", profile: "work-key" });

    const post = (text: string, from: string, to: string[]) => {
      now += 60_000;
      const seq = store.post(room.id, { from, text, to }).seq;
      for (const h of to) store.setReceipt(room.id, seq, h, null);
      return seq;
    };
    post("first", "you", [dev]);        // #1
    post("please check auth", "you", [dev]); // #2
    post("checking", dev, []);          // #3
    post("also check tokens", "you", [dev]); // #4 (Stop hook)
    post("other", "you", []);           // #5
    post("read by id", "you", []);      // #6
    post("final check", "you", [dev]);  // #7

    const transcriptDir = join(home, "agy-logs");
    mkdirSync(transcriptDir, { recursive: true });
    const transcriptPath = join(transcriptDir, "transcript_full.jsonl");
    // Patch roomId placeholder for read-by-id test
    const lines = sampleTranscript().map((l) => l.replace("room-login-id", room.id));
    writeFileSync(transcriptPath, `${lines.join("\n")}\n`);

    const infos = new Map<string, TerminalInfo>([
      ["t-agy-1", { id: "t-agy-1", harness: "agy", status: "idle", agentSessionId: OLD_ID, cwd: "/work", profile: "work-key" } as unknown as TerminalInfo],
      ["t-agy-2", { id: "t-agy-2", harness: "agy", status: "idle", agentSessionId: NEW_ID, cwd: "/work", profile: "work-key" } as unknown as TerminalInfo],
    ]);
    const host = {
      get: (id: string) => infos.get(id) ?? null,
      recordFileOf: () => null,
    } as unknown as TerminalHost;

    const events: string[] = [];
    const callLocal = async (method: string, p: string, body?: unknown) => {
      events.push(`${method} ${p}${body ? ` ${(body as { agentSessionId?: string }).agentSessionId ?? ""}` : ""}`.trim());
      if (method === "POST" && p === "/terminals/resume") return { status: 201, body: { terminal: { id: "t-agy-2" } } };
      if (method === "DELETE" && p.startsWith("/sessions/agy/")) return { status: 200, body: { ok: true } };
      return { status: 200, body: { ok: true } };
    };
    const noted: { session: string; profile: string | null; agent: string | undefined }[] = [];
    const reidentified: { agent: string; from: string; to: string }[] = [];
    const forkCalls: unknown[] = [];

    const rewind = new SeatRewind({
      rooms: store,
      host: () => host,
      callLocal,
      locate: (agent, id) => (agent === "agy" && id === OLD_ID ? transcriptPath : null),
      forkAgy: forkImpl ?? (async (opts) => {
        events.push(`FORK ${opts.sessionId} prev=${opts.prevTurnStepIndex} before=${opts.beforeStepIndex}`);
        forkCalls.push(opts);
        return { id: NEW_ID };
      }),
      noteProfile: (session, profile, agent) => noted.push({ session, profile, agent }),
      sessionOf: (i) => {
        if (!i.agentSessionId) return null;
        const prof = (i as unknown as { profile?: string }).profile;
        return prof ? { id: i.agentSessionId, cwd: i.cwd, profile: prof } : { id: i.agentSessionId, cwd: i.cwd };
      },
      wasOf: () => was,
      keep: join(home, "rewound"),
      reidentified: (agent, from, to) => reidentified.push({ agent, from, to }),
    });

    return { store, room, otherRoom, dev, otherHandle, rewind, events, noted, reidentified, forkCalls };
  }

  it("pointsOf and rewindTerminal fork BEFORE stopping old terminal, rebind all rooms, redeliver Stop-hook msgs, and drop old record", async () => {
    const { store, room, otherRoom, dev, otherHandle, rewind, events, noted, reidentified } = setupSeat();
    const pts = await rewind.pointsOf("t-agy-1");
    expect(pts.agent).toBe("agy");
    expect(pts.files).toBe(false);
    expect(pts.points.map((p) => p.id)).toEqual(["2", "8", "12"]);

    const done = await rewind.rewindTerminal("t-agy-1", "2", false);
    await rewind.dropping;

    expect(done).toEqual({ terminal: "t-agy-2", restored: [] });
    // Fork happens BEFORE stopping the running terminal!
    const forkIdx = events.findIndex((e) => e.startsWith("FORK "));
    const stopIdx = events.indexOf("DELETE /terminals/t-agy-1");
    expect(forkIdx).toBeGreaterThanOrEqual(0);
    expect(stopIdx).toBeGreaterThan(forkIdx);
    expect(events).toContain(`POST /terminals/resume ${NEW_ID}`);
    expect(events).toContain(`DELETE /sessions/agy/${OLD_ID}`);
    expect(noted).toEqual([{ session: NEW_ID, profile: "work-key", agent: "agy" }]);
    expect(reidentified).toEqual([{ agent: "agy", from: OLD_ID, to: NEW_ID }]);

    // Both rooms were rebound to the new terminal & new session id.
    expect(store.get(room.id).seats.find((s) => s.handle === dev)).toMatchObject({ terminal: "t-agy-2", session: { id: NEW_ID } });
    expect(store.get(otherRoom.id).seats.find((s) => s.handle === otherHandle)).toMatchObject({ terminal: "t-agy-2", session: { id: NEW_ID } });
    // Point #2 itself is skipped, while Stop-hook #4 and later #7 are redelivered!
    expect(store.get(room.id).receipts[4]?.[dev]).toBe("sent");
    expect(store.get(room.id).receipts[7]?.[dev]).toBe("sent");
  });

  it("does NOT stop the running terminal when forkAgy fails (e.g. subagent conversation)", async () => {
    const { rewind, events } = setupSeat(async () => {
      throw new Error("Antigravity 不支持退回调用过子代理（subagent）的会话");
    });
    await expect(rewind.rewindTerminal("t-agy-1", "2", false)).rejects.toThrow(RoomError);
    expect(events).not.toContain("DELETE /terminals/t-agy-1");
  });

  it("recall on a Stop-hook delivered message rewinds agy seat to enclosing turn and redelivers earlier turn message", async () => {
    const { store, room, dev, rewind, forkCalls } = setupSeat();
    const res = await rewind.recall(room.id, 4);
    await rewind.dropping;
    expect(res.rewound).toEqual([{ handle: dev, ok: true, terminal: "t-agy-2", again: [2, 7] }]);
    expect(forkCalls[0]).toMatchObject({ sessionId: OLD_ID, beforeStepIndex: 2, prevTurnStepIndex: 0 });
    expect(store.get(room.id).receipts[2]?.[dev]).toBe("sent");
    expect(store.get(room.id).receipts[7]?.[dev]).toBe("sent");
    // Rewind Files is Claude-Code-only
    expect(() => rewind.filesOf(room.id, dev)).toThrow(/只有 Claude Code 能退代码/);
  });

  it("recall on a room_read message rewinds agy seat cleanly", async () => {
    const { store, room, dev, rewind, forkCalls } = setupSeat();
    store.markRead(room.id, dev, [6]);
    const res = await rewind.recall(room.id, 6);
    await rewind.dropping;
    expect(res.rewound).toEqual([{ handle: dev, ok: true, terminal: "t-agy-2", again: [7] }]);
    expect(forkCalls[0]).toMatchObject({ sessionId: OLD_ID, beforeStepIndex: 8, prevTurnStepIndex: 2 });
  });
});

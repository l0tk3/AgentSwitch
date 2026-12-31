/** Antigravity (`agy`) Rewind tests: transcript turn-boundary cutting, ACP `session/fork` helper (with fail-closed
 *  truncation verification & transcript prefix seeding), and `SeatRewind` end-to-end terminal rewind & room recall. */

import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { SeatRewind, type RewindDeps } from "../src/api/roomRewind.js";
import { mountRooms } from "../src/api/rooms.js";
import { mountSessions } from "../src/api/sessions.js";
import type { ApiDeps } from "../src/api/shared.js";
import { follow } from "../src/rooms/follow.js";
import {
  agyCutAtPoint,
  agyCutBeforeHanded,
  agyCutBeforeRead,
  agyCutBeforeSent,
  agyPoints,
} from "../src/rooms/rewind.js";
import { RoomError, RoomStore } from "../src/rooms/store.js";
import { agyFullTranscript, agyTranscript } from "../src/sessions/agy.js";
import { AgySubagentForkUnsupportedError, forkAgySession } from "../src/sessions/agyFork.js";
import {
  AgyRevertPostCommitError,
  parseChatOnlyRewindPicker,
  pickerPreviewMatches,
  revertAgySession,
  type AgyPtyHandle,
  type AgyPtySpawner,
} from "../src/terminals/agyRevert.js";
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

    // Topic, topic + room, paused-room, quiet-mode, and full written-into receipt variants (rooms/kit.ts)
    for (const receipt of [
      "#3 sent in topic #2 of \"login\".",
      "#3 sent in topic #2 of \"login\" (and the room).",
      "#3 sent in \"login\" (the user has paused this room: nothing is given until they resume it).",
      "#3 posted in \"login\" (quiet mode: user sees it in the room without @you).",
      "#3 written into \"login\". It is addressed to nobody, so nobody is woken; @name a member to send it to them.",
      "#3 written into topic #2 of \"login\". It is addressed to nobody, so nobody is woken; @name a member to send it to them.",
    ]) {
      const t = lines.slice();
      t[4] = JSON.stringify({ ...JSON.parse(t[4]!), content: receipt });
      expect(agyCutBeforeSent(t, "login", 3)?.beforeStep).toBe(2);
    }

    // False positive guard: run_command printing `#3 sent in "login"` is NOT a room_post.
    const fakeShell = [
      lines[0]!, lines[1]!, lines[2]!,
      JSON.stringify({ step_index: 3, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: ts(3), content: "", tool_calls: [{ name: "run_command", args: { CommandLine: "\"echo #3 sent in login\"" } }] }),
      JSON.stringify({ step_index: 4, source: "MODEL", type: "GENERIC", status: "DONE", created_at: ts(3), content: "#3 sent in \"login\"." }),
    ];
    expect(agyCutBeforeSent(fakeShell, "login", 3)).toBeNull();
  });

  it("agyPoints still offers turn 2 when turn 0 is hidden metadata (#6836)", () => {
    const t = lines.slice();
    t[0] = JSON.stringify({ ...JSON.parse(t[0]!), content: "<program_metadata/>" });
    expect(agyCutAtPoint(t, 2, "login")?.prevTurnStep).toBe(0);
    expect(agyPoints(t).map((p) => p.id)).toContain("2");
  });

  it("agyCutBeforeRead distinguishes rooms accurately and refuses ambiguous parallel same-seq headerless reads", () => {
    // seq 5 was read from room "other", NOT "login" (even though a sibling call in the same reply read "room-login-id" seq 6)
    expect(agyCutBeforeRead(lines, "login", 5, "room-login-id")).toBeNull();
    expect(agyCutBeforeRead(lines, "other", 5)).toMatchObject({ line: 8, beforeStep: 8, prevTurnStep: 2, read: true, first: [5] });
    // seq 6 was read by roomId "room-login-id"
    expect(agyCutBeforeRead(lines, "login", 6)).toBeNull();
    expect(agyCutBeforeRead(lines, "login", 6, "room-login-id")).toMatchObject({ line: 8, beforeStep: 8, prevTurnStep: 2, read: true, first: [6], handed: [7] });

    // Ambiguous parallel reads for the same seq across two different rooms without a room header -> neither claims it.
    const amb = lines.slice(0, 11);
    const calls = JSON.parse(amb[9]!) as { tool_calls: { args: { Arguments: string } }[] };
    calls.tool_calls[1]!.args.Arguments = JSON.stringify({ room: "login", seq: 5 });
    amb[9] = JSON.stringify(calls);
    expect(agyCutBeforeRead(amb, "login", 5)).toBeNull();
    expect(agyCutBeforeRead(amb, "other", 5)).toBeNull();

    // Single-seq read quoting another `#5 <time>` line inside its body must NOT count as reading #5 (#6870)
    const quotedRead = lines.slice();
    const p = JSON.parse(quotedRead[9]!) as { tool_calls: unknown[] };
    p.tool_calls = p.tool_calls.slice(1);
    quotedRead[9] = JSON.stringify(p);
    quotedRead.splice(10, 2, JSON.stringify({ ...JSON.parse(quotedRead[11]!), content: "#6 12-30 10:08 @you → @ui\nEarlier request:\n#5 12-30 10:01 @you\nquoted text" }));
    expect(agyCutBeforeRead(quotedRead, "login", 6, "room-login-id")?.beforeStep).toBe(8);
    expect(agyCutBeforeRead(quotedRead, "login", 5, "room-login-id")).toBeNull();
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
      if (behavior === "existing_id") {
        process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { sessionId: newId } }) + "\\n");
        continue;
      }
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
    })).rejects.toThrow(/未按指定回退点完整截断/);
    expect(existsSync(join(home, "conversations", `${NEW_ID}.db`))).toBe(false);
  });

  it("refuses a fork missing the requested previous turn or truncated too short, and preserves pre-existing DBs (#6831)", async () => {
    // Missing prevTurnStep 2 (fake ACP returns only 0..1 when beforeStepIndex=8)
    const env1 = setupEnv("ok");
    await expect(forkAgySession({
      agyBinary: env1.bin,
      geminiDir: env1.geminiDir,
      sessionId: OLD_ID,
      cwd: env1.geminiDir,
      beforeStepIndex: 8,
      prevTurnStepIndex: 2,
    })).rejects.toThrow(/未按指定回退点完整截断/);
    expect(existsSync(join(env1.home, "conversations", `${NEW_ID}.db`))).toBe(false);

    // Incomplete preceding turn (0..3 instead of 0..7)
    const env2 = setupEnv("ok");
    writeFileSync(env2.bin, readFileSync(env2.bin, "utf8").replace('"untruncated" ? 13 : 1', '"untruncated" ? 13 : 3'));
    await expect(forkAgySession({
      agyBinary: env2.bin,
      geminiDir: env2.geminiDir,
      sessionId: OLD_ID,
      cwd: env2.geminiDir,
      beforeStepIndex: 8,
      prevTurnStepIndex: 2,
    })).rejects.toThrow(/未按指定回退点完整截断/);

    // Complete 0..7 prefix succeeds
    const env3 = setupEnv("ok");
    writeFileSync(env3.bin, readFileSync(env3.bin, "utf8").replace('"untruncated" ? 13 : 1', '"untruncated" ? 13 : 7'));
    const ok = await forkAgySession({
      agyBinary: env3.bin,
      geminiDir: env3.geminiDir,
      sessionId: OLD_ID,
      cwd: env3.geminiDir,
      beforeStepIndex: 8,
      prevTurnStepIndex: 2,
    });
    expect(ok.id).toBe(NEW_ID);

    // If ACP unexpectedly returns an already-existing conversation ID, reject WITHOUT deleting that DB
    const env4 = setupEnv("existing_id");
    const preExisting = join(env4.home, "conversations", `${NEW_ID}.db`);
    createStepsDb(preExisting, 13);
    await expect(forkAgySession({
      agyBinary: env4.bin,
      geminiDir: env4.geminiDir,
      sessionId: OLD_ID,
      cwd: env4.geminiDir,
      beforeStepIndex: 2,
      prevTurnStepIndex: 0,
    })).rejects.toThrow(/已存在的会话 ID/);
    expect(existsSync(preExisting)).toBe(true);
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

function createTypedStepsDb(dbPath: string, steps: readonly { idx: number; stepType: number }[]): void {
  mkdirSync(join(dbPath, ".."), { recursive: true });
  const db = new DatabaseSync(dbPath);
  db.exec("CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)");
  const ins = db.prepare("INSERT INTO steps (idx, step_type, step_payload) VALUES (?, ?, X'00')");
  for (const s of steps) ins.run(s.idx, s.stepType);
  db.close();
}

function makeFakeRevertPty(opts: {
  readonly dbPath: string;
  readonly items: readonly string[]; // user prompt items (without `(current)`)
  readonly mode?:
    | "ok"
    | "drop-one-up"
    | "wrong-count"
    | "wrong-preview"
    | "file-rewind"
    | "already-open"
    | "cleared-error"
    | "wrong-truncate"
    | "scrollback-noise"
    | "late-cut"
    | "no-exit"
    | "drift-at-exit"
    | "delayed-exit";
  readonly windowSize?: number;
  readonly userStepByItem?: readonly number[];
  readonly onBeforeExit?: () => void;
  readonly log?: { args?: string[]; env?: Record<string, string>; writes: string[]; kills?: string[]; killed: boolean };
}): AgyPtySpawner {
  const mode = opts.mode ?? "ok";
  const allItems = mode === "wrong-count" ? [...opts.items.slice(0, -1), "(current)"] : [...opts.items, "(current)"];
  const windowSize = opts.windowSize ?? 9;
  return (_file, args, spawnOpts): AgyPtyHandle => {
    if (opts.log) {
      opts.log.args = args;
      opts.log.env = spawnOpts.env;
    }
    let onDataCb: ((d: string) => void) | null = null;
    let onExitCb: ((e: { exitCode: number; signal?: number }) => void) | null = null;
    let exited = false;
    let state: "prompt" | "esc1" | "picker" | "done" = "prompt";
    let cursor = allItems.length - 1; // 0-based index into allItems
    let droppedOnce = false;

    const emit = (s: string) => { if (!exited) onDataCb?.(s); };
    const clearAndDraw = (lines: string[]) => emit(`\x1b[2J\x1b[H${lines.join("\r\n")}\r\n`);

    const renderPicker = () => {
      const total = allItems.length;
      const paginated = total > windowSize;
      let start = 0;
      let end = total - 1;
      if (paginated) {
        if (cursor <= total - windowSize) {
          start = cursor;
          end = start + windowSize - 1;
        } else {
          start = total - windowSize;
          end = total - 1;
        }
      }
      const lines: string[] = [
        mode === "file-rewind" ? "Rewind Conversation" : "Rewind Conversation (chat only)",
        mode === "file-rewind" ? "This will revert workspace files." : "Workspace and artifact files are left untouched.",
        "",
      ];
      for (let i = start; i <= end; i++) {
        const raw = allItems[i]!;
        const text = mode === "wrong-preview" && i !== total - 1 ? "completely unrelated prompt" : raw;
        lines.push(i === cursor ? `> ${text}` : `  ${text}`);
        if (i !== total - 1) lines.push("    (Dec 31)");
        lines.push("");
      }
      if (paginated) lines.push(`  [${start + 1}-${end + 1} of ${total} items]`);
      lines.push("");
      lines.push("Keyboard: ↑/↓ Navigate  enter Select  esc Cancel");
      lines.push("__AS_REWIND_READY__");
      clearAndDraw(lines);
    };

    const startScreen = () => {
      const lines: string[] = [];
      if (mode === "scrollback-noise") {
        lines.push("Previous chat mentioned Continue with Google and Yes, I trust this folder and press esc again to rewind");
        lines.push("Also discussed Conversation already open in another terminal with /fork and cannot revert to step 99");
      }
      if (mode === "already-open") {
        lines.push("⚠ Conversation already open in another terminal. Use /fork to branch.");
      }
      lines.push("────────────────────────────────────────");
      lines.push("> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)");
      lines.push("────────────────────────────────────────");
      lines.push("__AS_REWIND_READY__");
      clearAndDraw(lines);
    };

    setTimeout(() => {
      emit("\x1b[6n");
      startScreen();
    }, 10);

    const handleKey = (tok: string) => {
      if (exited) return;
      if (tok === "\x1b") {
        if (state === "prompt") {
          state = "esc1";
          clearAndDraw([
            "────────────────────────────────────────",
            "> Auto mode",
            "────────────────────────────────────────",
            "  press esc again to rewind",
            "__AS_REWIND_READY__",
          ]);
        } else if (state === "esc1") {
          state = "picker";
          renderPicker();
        } else if (state === "picker") {
          state = "prompt";
          startScreen();
        }
        return;
      }
      if (state === "picker" && tok === "\x1b[A") {
        if (mode === "drop-one-up" && !droppedOnce) {
          droppedOnce = true;
          return; // simulate dropped arrow key; closed-loop nav must recover!
        }
        if (cursor > 0) cursor--;
        renderPicker();
        return;
      }
      if (state === "picker" && tok === "\x1b[B") {
        if (cursor < allItems.length - 1) cursor++;
        renderPicker();
        return;
      }
      if (state === "picker" && tok === "\r") {
        if (mode === "cleared-error") {
          clearAndDraw([
            "Error: cannot revert to step 8: step 8 was cleared to save space and can no longer be reverted",
            "__AS_REWIND_READY__",
          ]);
          return;
        }
        if (mode === "late-cut") {
          state = "done";
          return;
        }
        const cutStep = opts.userStepByItem?.[cursor];
        if (cutStep !== undefined) {
          const db = new DatabaseSync(opts.dbPath);
          const effectiveCut = mode === "wrong-truncate" ? Math.max(1, cutStep - 1) : cutStep;
          db.prepare("DELETE FROM steps WHERE idx >= ?").run(effectiveCut);
          db.close();
        }
        state = "done";
        clearAndDraw(["Rewound conversation", "__AS_REWIND_READY__"]);
      }
    };

    return {
      onData: (cb) => { onDataCb = cb; },
      onExit: (cb) => { onExitCb = cb; },
      write: (data) => {
        opts.log?.writes.push(data);
        // Tokenize ESC[A, ESC[B, ESC, \r while ignoring DSR reply \x1b[1;1R
        let i = 0;
        while (i < data.length) {
          if (data.startsWith("\x1b[1;1R", i)) { i += 6; continue; }
          if (data.startsWith("\x1b[A", i)) { handleKey("\x1b[A"); i += 3; continue; }
          if (data.startsWith("\x1b[B", i)) { handleKey("\x1b[B"); i += 3; continue; }
          handleKey(data[i]!);
          i += 1;
        }
      },
      kill: (signal) => {
        opts.log?.kills?.push(signal ?? "");
        if (mode === "no-exit") return;
        if (opts.log) opts.log.killed = true;
        if (exited) return;
        const finish = () => {
          if (mode === "late-cut" && state === "done") {
            const cutStep = opts.userStepByItem?.[cursor];
            if (cutStep !== undefined) {
              const db = new DatabaseSync(opts.dbPath);
              db.prepare("DELETE FROM steps WHERE idx >= ?").run(cutStep);
              db.close();
            }
          }
          if (mode === "drift-at-exit") {
            const db = new DatabaseSync(opts.dbPath);
            db.exec("INSERT INTO steps (idx, step_type, step_payload) VALUES (2, 14, X'07')");
            db.close();
          }
          opts.onBeforeExit?.();
          exited = true;
          onExitCb?.({ exitCode: 0 });
        };
        setTimeout(finish, mode === "delayed-exit" ? 120 : 5);
      },
    };
  };
}

describe("agy in-place chat-only rewind (agyRevert)", () => {
  it("parseChatOnlyRewindPicker parses paginated and unpaginated chat-only pickers and rejects file-reverting pickers", () => {
    const paginated = [
      "Rewind Conversation (chat only)",
      "Workspace and artifact files are left untouched.",
      "",
      "  first message",
      "    (Dec 24)",
      "",
      "> second message...",
      "    (Dec 24) · 6 files changed +451 -258",
      "",
      "  (current)",
      "  [12-14 of 14 items]",
      "",
      "Keyboard: ↑/↓ Navigate  enter Select  esc Cancel",
    ];
    expect(parseChatOnlyRewindPicker(paginated)).toMatchObject({
      windowStart: 12,
      windowEnd: 14,
      totalItems: 14,
      selectedIndex: 13,
      selectedText: "second message...",
    });

    const small = [
      "Rewind Conversation (chat only)",
      "Workspace and artifact files are left untouched.",
      "",
      "  hello",
      "    (Dec 31)",
      "",
      "> (current)",
      "",
      "Keyboard: ↑/↓ Navigate  enter Select  esc Cancel",
    ];
    expect(parseChatOnlyRewindPicker(small)).toMatchObject({
      windowStart: 1,
      windowEnd: 2,
      totalItems: 2,
      selectedIndex: 2,
      selectedText: "(current)",
    });

    // Must refuse non-chat-only picker!
    const fileRewind = [...small];
    fileRewind[0] = "Rewind Conversation";
    fileRewind[1] = "Workspace files will be reverted.";
    expect(parseChatOnlyRewindPicker(fileRewind)).toBeNull();
  });

  it("pickerPreviewMatches enforces non-(current), requires exact equality without ellipsis, handles ellipsis & whitespace collapse, and supports media-only turns", () => {
    expect(pickerPreviewMatches("(current)", "(current)")).toBe(false);
    expect(pickerPreviewMatches("please check auth...", "please check auth\nwith extra lines")).toBe(true);
    expect(pickerPreviewMatches("please check auth…", "please   check\tauth and tokens")).toBe(true);
    expect(pickerPreviewMatches("target prompt", "target prompt")).toBe(true);
    expect(pickerPreviewMatches("target pr", "target prompt")).toBe(false);
    expect(pickerPreviewMatches("target prompt for another task", "target prompt")).toBe(false);
    expect(pickerPreviewMatches("wrong turn", "please check auth")).toBe(false);
    expect(pickerPreviewMatches("(attached media)", "")).toBe(true);

    // Compact transcript truncating closing `</USER_REQUEST>` must still strip opening `<USER_REQUEST>` and match (#7688).
    const compactTruncated = [
      JSON.stringify({ step_index: 0, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(0), content: "<USER_REQUEST>\ninitial\n</USER_REQUEST>" }),
      JSON.stringify({ step_index: 1, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: ts(1), content: "ok" }),
      JSON.stringify({ step_index: 2, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(2), content: "<USER_REQUEST>\nlong prompt body here\n<truncated 512 bytes>" }),
    ];
    const cut = agyCutAtPoint(compactTruncated, 2, "");
    expect(cut?.promptText).toBe("long prompt body here\n<truncated 512 bytes>");
    expect(pickerPreviewMatches("long prompt body here and more full text", cut?.promptText)).toBe(true);
    expect(pickerPreviewMatches("long prompt body…", cut?.promptText)).toBe(true);
    // Both picker ellipsis and compact `<truncated N bytes>` allow bidirectional prefix matching when overlap >= 8 (#7696).
    expect(pickerPreviewMatches("long prompt body here and even longer before picker ellipsis…", cut?.promptText)).toBe(true);
    expect(pickerPreviewMatches("long…", cut?.promptText)).toBe(false);
  });

  it("forkAgySession throws AgySubagentForkUnsupportedError ONLY on explicit session/fork subagent refusal (#7686)", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-agy-fork-sub-"));
    const geminiDir = join(dir, "gemini");
    createStepsDb(join(geminiDir, "antigravity-cli", "conversations", `${OLD_ID}.db`), 13);
    const fakeBin = makeFakeAgyScript(dir, "subagent_error");
    await expect(
      forkAgySession({ agyBinary: fakeBin, geminiDir, sessionId: OLD_ID, cwd: dir, beforeStepIndex: 8, prevTurnStepIndex: 2 }),
    ).rejects.toBeInstanceOf(AgySubagentForkUnsupportedError);

    // Must NOT throw AgySubagentForkUnsupportedError on initialize error, stderr crash, or transient error mentioning subagents.
    for (const mode of ["initialize", "stderr", "unrelated"] as const) {
      const bin = join(dir, `fake-${mode}.cjs`);
      writeFileSync(bin, `#!/usr/bin/env node
const rl = require("node:readline").createInterface({ input: process.stdin });
const mode = ${JSON.stringify(mode)};
rl.on("line", (line) => {
  const { method, id } = JSON.parse(line);
  if (id === undefined) return;
  const msg = "forking is not supported for conversations that have invoked subagents";
  const err = (message) => console.log(JSON.stringify({ jsonrpc: "2.0", id, error: { code: -32603, message } }));
  if (method === "initialize" && mode === "initialize") return err(msg);
  if (method === "initialize") return console.log(JSON.stringify({ jsonrpc: "2.0", id, result: { protocolVersion: 1, agentCapabilities: { sessionCapabilities: { fork: {} } } } }));
  if (mode === "stderr") { console.error(msg); process.exit(17); }
  err("Temporary error: cannot read list of invoked subagents");
});
`, { mode: 0o755 });
      const err = await forkAgySession({ agyBinary: bin, geminiDir, sessionId: OLD_ID, cwd: dir, beforeStepIndex: 8, prevTurnStepIndex: 2 }).catch((e: Error) => e);
      expect(err).toBeInstanceOf(Error);
      expect(err).not.toBeInstanceOf(AgySubagentForkUnsupportedError);
    }
  });

  it("revertAgySession navigates multi-batch paginated picker without resending keys, verifies DB prefix, and truncates both transcripts", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-agy-rev-ok-"));
    const geminiDir = join(dir, "gemini");
    const home = join(geminiDir, "antigravity-cli");
    const dbPath = join(home, "conversations", `${OLD_ID}.db`);
    // 14 USER_INPUT steps (stepType 14) interleaved with model steps (stepType 1) → 15 picker items;
    // moving from item 15 `(current)` to item 3 requires 12 Up keys = batch of 10 (confirmed at 5) + batch of 2 (confirmed at 3).
    const userStepByItem = Array.from({ length: 14 }, (_, i) => i * 2);
    const allSteps: { idx: number; stepType: number }[] = [];
    for (let i = 0; i < 28; i++) allSteps.push({ idx: i, stepType: i % 2 === 0 ? 14 : 1 });
    createTypedStepsDb(dbPath, allSteps);

    const items = userStepByItem.map((s) => `prompt at step ${s} with details`);
    const trLines = allSteps.map((s) => JSON.stringify(
      s.stepType === 14
        ? { step_index: s.idx, type: "USER_INPUT", content: `<USER_REQUEST>\nprompt at step ${s.idx} with details\n</USER_REQUEST>` }
        : { step_index: s.idx, type: "PLANNER_RESPONSE", content: `reply ${s.idx}` },
    ));
    for (const p of [agyTranscript(home, OLD_ID), agyFullTranscript(home, OLD_ID)]) {
      mkdirSync(dirname(p), { recursive: true });
      writeFileSync(p, `${trLines.join("\n")}\n`);
    }

    const log: { args?: string[]; env?: Record<string, string>; writes: string[]; killed: boolean } = { writes: [], killed: false };
    const res = await revertAgySession({
      agyBinary: "/fake/agy",
      geminiDir,
      sessionId: OLD_ID,
      cwd: dir,
      beforeStepIndex: 4, // turn index 2 (3rd item out of 15)
      expectedPromptText: "prompt at step 4 with details",
      apiKeyProfile: true,
      timeoutMs: 8_000,
      spawnPty: makeFakeRevertPty({ dbPath, items, mode: "ok", windowSize: 5, userStepByItem, log }),
    });

    expect(res.id).toBe(OLD_ID);
    expect(log.killed).toBe(true);
    // Exactly 12 Up keys total (10 + 2), never re-sent.
    const upWrites = log.writes.join("").match(/\x1b\[A/g)?.length ?? 0;
    expect(upWrites).toBe(12);
    expect(log.env?.GEMINI_API_KEY).toBeTruthy();
    expect(log.env?.AGENTSWITCH_TERMINAL_ID).toBeUndefined();
    const settingsIdx = log.args!.indexOf("--settings");
    expect(JSON.parse(log.args![settingsIdx + 1]!)).toMatchObject({
      altScreenMode: "never",
      editorMode: "default",
      showFeedbackSurvey: false,
      agentViewOnStart: false,
      modelProvider: "gemini",
    });

    // DB truncated strictly to steps 0..3
    const db = new DatabaseSync(dbPath, { readOnly: true });
    const rows = db.prepare("SELECT idx FROM steps ORDER BY idx ASC").all() as { idx: number }[];
    db.close();
    expect(rows.map((r) => r.idx)).toEqual([0, 1, 2, 3]);

    // Both compact and full transcripts truncated atomically to step_index < 4
    for (const p of [agyTranscript(home, OLD_ID), agyFullTranscript(home, OLD_ID)]) {
      const kept = readFileSync(p, "utf8").trim().split("\n").map((l) => JSON.parse(l).step_index);
      expect(kept).toEqual([0, 1, 2, 3]);
    }
  });

  it("revertAgySession never resends unconfirmed Up keys on slow FIFO rendering and fails closed without Enter if a key is lost (#7701)", async () => {
    for (const scenario of ["slow-partial", "slow-first", "dropped-key"] as const) {
      const dir = mkdtempSync(join(tmpdir(), `as-agy-rev-${scenario}-`));
      const geminiDir = join(dir, "gemini");
      const home = join(geminiDir, "antigravity-cli");
      const dbPath = join(home, "conversations", `${OLD_ID}.db`);
      const allSteps = Array.from({ length: 12 }, (_, idx) => ({ idx, stepType: idx % 2 === 0 ? 14 : 1 }));
      createTypedStepsDb(dbPath, allSteps);
      const compact = agyTranscript(home, OLD_ID);
      const full = agyFullTranscript(home, OLD_ID);
      const original = `${allSteps.map((s) => JSON.stringify({ step_index: s.idx, type: s.stepType === 14 ? "USER_INPUT" : "PLANNER_RESPONSE", content: s.stepType === 14 ? `<USER_REQUEST>Turn ${1 + s.idx / 2}</USER_REQUEST>` : "ack" })).join("\n")}\n`;
      for (const p of [compact, full]) {
        mkdirSync(dirname(p), { recursive: true });
        writeFileSync(p, original);
      }

      let selected = 7;
      let pressed: number | null = null;
      let arrowWrites = 0;
      let consumed = 0;
      let stopped = false;
      const spawnPty: AgyPtySpawner = () => {
        let onData: ((d: string) => void) | null = null;
        let onExit: ((e: { exitCode: number }) => void) | null = null;
        const draw = (...lines: string[]) => onData?.(`\x1b[2J\x1b[H${[...lines, "__AS_REWIND_READY__", ""].join("\r\n")}`);
        const panel = () => draw(
          "Rewind Conversation (chat only)",
          "Workspace and artifact files are left untouched.",
          "",
          ...Array.from({ length: 7 }, (_, i) => [
            `${selected === i + 1 ? "> " : "  "}${i === 6 ? "(current)" : `Turn ${i + 1}`}`,
            "    (Dec 31)",
            "",
          ]).flat(),
          "Keyboard: ↑/↓ Navigate  enter Select  esc Cancel",
        );
        let esc = 0;
        let fifo = Promise.resolve();
        return {
          onData(cb) { onData = cb; setTimeout(() => draw("─────────────────", "> Auto mode", "─────────────────"), 5); },
          onExit(cb) { onExit = cb; },
          write(s) {
            if (s === "\x1b") {
              if (++esc === 1) draw("─────────────────", "> Auto mode", "─────────────────", "  press esc again to rewind");
              else if (esc === 2) panel();
              return;
            }
            for (const k of s.match(/\x1b\[[AB]|\r/g) ?? []) {
              if (k !== "\r") arrowWrites++;
              fifo = fifo.then(async () => {
                if (stopped) return;
                if (k === "\r") {
                  pressed = selected;
                  const live = new DatabaseSync(dbPath);
                  live.prepare("DELETE FROM steps WHERE idx >= ?").run((selected - 1) * 2);
                  live.close();
                  draw("Done");
                  return;
                }
                if (scenario === "dropped-key" && consumed === 1) {
                  consumed++;
                  return; // swallow one key; must time out without resending or pressing Enter!
                }
                if (scenario === "slow-first" && consumed === 0) await new Promise((r) => setTimeout(r, 1_400));
                if (scenario === "slow-partial" && consumed === 1) await new Promise((r) => setTimeout(r, 480));
                if (stopped) return;
                consumed++;
                selected = Math.max(1, Math.min(7, selected + (k === "\x1b[A" ? -1 : 1)));
                panel();
              });
            }
          },
          kill() { stopped = true; onExit?.({ exitCode: 0 }); },
        };
      };

      const ok = await revertAgySession({
        agyBinary: "/fake/agy",
        geminiDir,
        sessionId: OLD_ID,
        cwd: dir,
        beforeStepIndex: 6,
        expectedPromptText: "Turn 4",
        timeoutMs: scenario === "dropped-key" ? 700 : 4_000,
        spawnPty,
      }).then(() => true, () => false);

      expect(arrowWrites, scenario).toBe(3);
      const db = new DatabaseSync(dbPath, { readOnly: true });
      const count = (db.prepare("SELECT COUNT(*) AS n FROM steps").get() as { n: number }).n;
      db.close();
      if (scenario === "dropped-key") {
        expect(ok, scenario).toBe(false);
        expect(pressed, scenario).toBeNull();
        expect(count, scenario).toBe(12);
        for (const p of [compact, full]) expect(readFileSync(p, "utf8"), scenario).toBe(original);
      } else {
        expect(ok, scenario).toBe(true);
        expect(pressed, scenario).toBe(4);
        expect(count, scenario).toBe(6);
        for (const p of [compact, full]) expect(readFileSync(p, "utf8").trim().split("\n"), scenario).toHaveLength(6);
      }
    }
  }, 15_000);

  it("revertAgySession ignores scrollback noise containing auth/trust/esc phrases", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-agy-rev-noise-"));
    const geminiDir = join(dir, "gemini");
    const home = join(geminiDir, "antigravity-cli");
    const dbPath = join(home, "conversations", `${OLD_ID}.db`);
    createTypedStepsDb(dbPath, [
      { idx: 0, stepType: 14 }, { idx: 1, stepType: 1 },
      { idx: 2, stepType: 14 }, { idx: 3, stepType: 1 },
    ]);
    const log: { args?: string[]; env?: Record<string, string>; writes: string[]; killed: boolean } = { writes: [], killed: false };
    await revertAgySession({
      agyBinary: "/fake/agy",
      geminiDir,
      sessionId: OLD_ID,
      cwd: dir,
      beforeStepIndex: 2,
      expectedPromptText: "second turn",
      timeoutMs: 6_000,
      spawnPty: makeFakeRevertPty({ dbPath, items: ["first turn", "second turn"], mode: "scrollback-noise", userStepByItem: [0, 2], log }),
    });
    const settingsIdx = log.args!.indexOf("--settings");
    const parsedSettings = JSON.parse(log.args![settingsIdx + 1]!) as { modelProvider?: string; trustedWorkspaces?: string[] };
    expect(parsedSettings.modelProvider).toBe("");
    expect(Array.isArray(parsedSettings.trustedWorkspaces) && parsedSettings.trustedWorkspaces.length > 0).toBe(true);
    const db = new DatabaseSync(dbPath, { readOnly: true });
    expect((db.prepare("SELECT COUNT(*) AS n FROM steps").get() as { n: number }).n).toBe(2);
    db.close();
  });

  it("revertAgySession classifies pre-Enter, post-Enter unchanged, wrong-cut, late-cut, drift-at-exit, delayed-exit, and no-exit safely (#7697, #7698)", async () => {
    const cases: {
      mode: NonNullable<Parameters<typeof makeFakeRevertPty>[0]["mode"]>;
      match?: RegExp;
      postCommit?: boolean;
      dbUnchanged: boolean;
      expectSuccess?: boolean;
    }[] = [
      { mode: "wrong-count", match: /轮次不一致/, postCommit: false, dbUnchanged: true },
      { mode: "wrong-preview", match: /定位校验未通过/, postCommit: false, dbUnchanged: true },
      { mode: "already-open", match: /正在其他窗口打开/, postCommit: false, dbUnchanged: true },
      { mode: "file-rewind", match: /超时/, postCommit: false, dbUnchanged: true },
      { mode: "cleared-error", match: /cleared to save space/, postCommit: false, dbUnchanged: true },
      { mode: "wrong-truncate", match: /数据库状态与预期回退点不符/, postCommit: true, dbUnchanged: false },
      { mode: "drift-at-exit", match: /数据库状态与预期回退点不符/, postCommit: true, dbUnchanged: false },
      { mode: "no-exit", match: /未确认退出/, postCommit: true, dbUnchanged: false },
      { mode: "late-cut", expectSuccess: true, dbUnchanged: false },
      { mode: "delayed-exit", expectSuccess: true, dbUnchanged: false },
    ];
    for (const c of cases) {
      const dir = mkdtempSync(join(tmpdir(), `as-agy-rev-${c.mode}-`));
      const geminiDir = join(dir, "gemini");
      const home = join(geminiDir, "antigravity-cli");
      const dbPath = join(home, "conversations", `${OLD_ID}.db`);
      const steps = [
        { idx: 0, stepType: 14 }, { idx: 1, stepType: 1 },
        { idx: 2, stepType: 14 }, { idx: 3, stepType: 1 },
        { idx: 4, stepType: 14 }, { idx: 5, stepType: 1 },
      ];
      createTypedStepsDb(dbPath, steps);
      const compact = agyTranscript(home, OLD_ID);
      const full = agyFullTranscript(home, OLD_ID);
      const original = `${steps.map((s) => JSON.stringify({ step_index: s.idx, type: s.stepType === 14 ? "USER_INPUT" : "PLANNER_RESPONSE", content: `step ${s.idx}` })).join("\n")}\n`;
      for (const p of [compact, full]) {
        mkdirSync(dirname(p), { recursive: true });
        writeFileSync(p, original);
      }
      let earlyPublish = false;
      const log: { args?: string[]; env?: Record<string, string>; writes: string[]; kills: string[]; killed: boolean } = { writes: [], kills: [], killed: false };
      const outcome = await revertAgySession({
        agyBinary: "/fake/agy",
        geminiDir,
        sessionId: OLD_ID,
        cwd: dir,
        beforeStepIndex: 2,
        expectedPromptText: "second turn",
        timeoutMs: c.mode === "file-rewind" || c.mode === "wrong-truncate" || c.mode === "late-cut" ? 700 : 4_000,
        spawnPty: makeFakeRevertPty({
          dbPath,
          items: ["first turn", "second turn", "third turn"],
          mode: c.mode,
          userStepByItem: [0, 2, 4],
          onBeforeExit: () => {
            if (readFileSync(compact, "utf8") !== original || readFileSync(full, "utf8") !== original) earlyPublish = true;
          },
          log,
        }),
      }).catch((e: Error) => e);
      expect(earlyPublish, c.mode).toBe(false);
      if (c.expectSuccess) {
        expect(outcome, c.mode).not.toBeInstanceOf(Error);
        expect(log.killed, c.mode).toBe(true);
        const db = new DatabaseSync(dbPath, { readOnly: true });
        expect((db.prepare("SELECT COUNT(*) AS n FROM steps").get() as { n: number }).n, c.mode).toBe(2);
        db.close();
        for (const p of [compact, full]) {
          expect(readFileSync(p, "utf8").trim().split("\n"), c.mode).toHaveLength(2);
        }
      } else {
        expect(outcome, c.mode).toBeInstanceOf(Error);
        expect((outcome as Error).message, c.mode).toMatch(c.match!);
        expect(outcome instanceof AgyRevertPostCommitError, c.mode).toBe(Boolean(c.postCommit));
        if (c.mode === "no-exit") expect(log.kills).toContain("SIGKILL");
        else expect(log.killed, c.mode).toBe(true);
        for (const p of [compact, full]) {
          expect(readFileSync(p, "utf8"), c.mode).toBe(original);
        }
        if (c.dbUnchanged) {
          const db = new DatabaseSync(dbPath, { readOnly: true });
          expect((db.prepare("SELECT COUNT(*) AS n FROM steps").get() as { n: number }).n, c.mode).toBe(6);
          db.close();
        }
      }
    }
  }, 20_000);
  it("revertAgySession detects kept-prefix payload mutation and pre-Enter DB mutation as AgyRevertPostCommitError (#7712)", async () => {
    for (const scenario of ["changed-prefix", "changed-before-enter"] as const) {
      const dir = mkdtempSync(join(tmpdir(), `as-agy-rev-${scenario}-`));
      const geminiDir = join(dir, "gemini");
      const home = join(geminiDir, "antigravity-cli");
      const dbPath = join(home, "conversations", `${OLD_ID}.db`);
      const steps = [
        { idx: 0, stepType: 14 }, { idx: 1, stepType: 1 },
        { idx: 2, stepType: 14 }, { idx: 3, stepType: 1 },
      ];
      createTypedStepsDb(dbPath, steps);
      const compact = agyTranscript(home, OLD_ID);
      const full = agyFullTranscript(home, OLD_ID);
      const original = `${steps.map((s) => JSON.stringify({ step_index: s.idx, type: s.stepType === 14 ? "USER_INPUT" : "PLANNER_RESPONSE", content: `step ${s.idx}` })).join("\n")}\n`;
      for (const p of [compact, full]) {
        mkdirSync(dirname(p), { recursive: true });
        writeFileSync(p, original);
      }
      const err = await revertAgySession({
        agyBinary: "/fake/agy",
        geminiDir,
        sessionId: OLD_ID,
        cwd: dir,
        beforeStepIndex: 2,
        expectedPromptText: scenario === "changed-before-enter" ? "mismatched preview" : "second turn",
        timeoutMs: 2_000,
        spawnPty: makeFakeRevertPty({
          dbPath,
          items: ["first turn", "second turn"],
          mode: "ok",
          userStepByItem: [0, 2],
          onBeforeExit: () => {
            const live = new DatabaseSync(dbPath);
            live.exec("UPDATE steps SET step_payload = X'07' WHERE idx = 0");
            live.close();
          },
        }),
      }).catch((e: Error) => e);
      expect(err, scenario).toBeInstanceOf(AgyRevertPostCommitError);
      for (const p of [compact, full]) expect(readFileSync(p, "utf8"), scenario).toBe(original);
    }
  });

  it("revertAgySession atomically truncates >100KiB multi-shard chunks/{transcript,transcript_full} across UTF-8 JSON boundaries, deletes excess tail shards, and fails closed on non-file chunk entries (#7727, #7732, #7733)", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-agy-rev-chunks-"));
    const geminiDir = join(dir, "gemini");
    const home = join(geminiDir, "antigravity-cli");
    const dbPath = join(home, "conversations", `${OLD_ID}.db`);
    const steps = [
      { idx: 0, stepType: 14 }, { idx: 1, stepType: 1 },
      { idx: 2, stepType: 14 }, { idx: 3, stepType: 1 },
      { idx: 4, stepType: 14 }, { idx: 5, stepType: 1 },
    ];
    createTypedStepsDb(dbPath, steps);
    const compact = agyTranscript(home, OLD_ID);
    const full = agyFullTranscript(home, OLD_ID);
    const logDir = dirname(compact);
    // Construct a >220 KiB transcript whose kept prefix (~120 KiB) crosses the 102,400-byte shard boundary right
    // inside a multi-byte UTF-8 Chinese JSON string, while the full transcript spans 3 shards (00000000..00000002).
    const chunkSize = 102_400;
    const bigChinese = "中文分片边界校验测试数据".repeat(3_600); // ~129.6 KiB UTF-8
    const trLines = steps.map((s) => JSON.stringify({
      step_index: s.idx,
      type: s.stepType === 14 ? "USER_INPUT" : "PLANNER_RESPONSE",
      content: s.idx === 1 ? bigChinese : s.idx === 3 ? bigChinese : s.idx === 2 ? "second turn" : `step ${s.idx}`,
    }));
    const fullBytes = Buffer.from(`${trLines.join("\n")}\n`, "utf8");
    const expectedBytes = Buffer.from(`${trLines.slice(0, 2).join("\n")}\n`, "utf8");
    expect(fullBytes.length).toBeGreaterThan(chunkSize * 2);
    expect(expectedBytes.length).toBeGreaterThan(chunkSize);
    expect(expectedBytes.length).toBeLessThan(chunkSize * 2);
    for (const [kind, p] of [["transcript", compact], ["transcript_full", full]] as const) {
      mkdirSync(join(logDir, "chunks", kind), { recursive: true });
      writeFileSync(p, fullBytes);
      for (let off = 0, idx = 0; off < fullBytes.length; off += chunkSize, idx++) {
        writeFileSync(join(logDir, "chunks", kind, `${String(idx).padStart(8, "0")}.jsonl`), fullBytes.subarray(off, Math.min(off + chunkSize, fullBytes.length)));
      }
    }

    // 1) Non-file chunk entry (directory at chunk path) must abort BEFORE spawning agy (0 DB mutation).
    const badChunk = join(logDir, "chunks", "transcript_full", "00000099.jsonl");
    mkdirSync(badChunk);
    let spawned = false;
    await expect(revertAgySession({
      agyBinary: "/fake/agy",
      geminiDir,
      sessionId: OLD_ID,
      cwd: dir,
      beforeStepIndex: 2,
      expectedPromptText: "second turn",
      spawnPty: (...args) => { spawned = true; return makeFakeRevertPty({ dbPath, items: ["a", "b", "c"], userStepByItem: [0, 2, 4] })(...args); },
    })).rejects.toThrow(/分片文件不可读写/);
    expect(spawned).toBe(false);
    const { rmSync } = await import("node:fs");
    rmSync(badChunk, { recursive: true, force: true });

    // 2) Non-numeric `.jsonl` file inside chunks dir must be preserved untouched (never read or deleted), AND an
    // inconsistent/empty top-level transcript alongside populated chunks must abort preflight before spawning agy (#7741).
    const extraBackup = join(logDir, "chunks", "transcript_full", "backup.jsonl");
    writeFileSync(extraBackup, "keep me\n");
    writeFileSync(full, "");
    await expect(revertAgySession({
      agyBinary: "/fake/agy",
      geminiDir,
      sessionId: OLD_ID,
      cwd: dir,
      beforeStepIndex: 2,
      expectedPromptText: "second turn",
      spawnPty: (...args) => { spawned = true; return makeFakeRevertPty({ dbPath, items: ["a", "b", "c"], userStepByItem: [0, 2, 4] })(...args); },
    })).rejects.toThrow(/保留内容不一致/);
    expect(spawned).toBe(false);
    expect(readFileSync(extraBackup, "utf8")).toBe("keep me\n");
    // Restore consistent full transcript and run real revert.
    writeFileSync(full, fullBytes);

    await revertAgySession({
      agyBinary: "/fake/agy",
      geminiDir,
      sessionId: OLD_ID,
      cwd: dir,
      beforeStepIndex: 2,
      expectedPromptText: "second turn",
      timeoutMs: 4_000,
      spawnPty: makeFakeRevertPty({
        dbPath,
        items: ["step 0", "second turn", "step 4"],
        mode: "ok",
        userStepByItem: [0, 2, 4],
      }),
    });

    expect(readFileSync(extraBackup, "utf8")).toBe("keep me\n");
    for (const [kind, p] of [["transcript", compact], ["transcript_full", full]] as const) {
      expect(readFileSync(p)).toEqual(expectedBytes);
      const cdir = join(logDir, "chunks", kind);
      const files = readdirSync(cdir).filter((f) => /^\d+\.jsonl$/.test(f)).sort();
      // 3 initial 102,400-byte shards shrink to 2 shards (preserving UTF-8 JSON line straddling byte 102,400) and shard 00000002 is deleted.
      expect(files).toEqual(["00000000.jsonl", "00000001.jsonl"]);
      expect(readFileSync(join(cdir, "00000000.jsonl")).length).toBe(chunkSize);
      expect(Buffer.concat(files.map((f) => readFileSync(join(cdir, f))))).toEqual(expectedBytes);
    }
  });
});

describe("SeatRewind end-to-end for agy", () => {
  function setupSeat(
    forkImpl?: NonNullable<RewindDeps["forkAgy"]>,
    skipNote = false,
    revertImpl?: NonNullable<RewindDeps["revertAgy"]>,
  ) {
    const home = mkdtempSync(join(tmpdir(), "as-agy-seat-"));
    let now = Date.UTC(2026, 11, 30, 10, 0, 0);
    const store = new RoomStore(home, () => now);
    const room = store.create({ name: "login" });
    const otherRoom = store.create({ name: "design" });
    const was = { agent: "agy", name: "dev", cwd: "/work", model: "gemini-4-neon-high", profile: "work-key" };
    const dev = store.seat(room.id, { terminal: "t-agy-1", was }).handle;
    const otherHandle = store.seat(otherRoom.id, { terminal: "t-agy-1", was }).handle;
    if (!skipNote) {
    store.note(room.id, dev, { id: OLD_ID, cwd: "/work", profile: "work-key" });
    store.note(otherRoom.id, otherHandle, { id: OLD_ID, cwd: "/work", profile: "work-key" });
    }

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

    let resumed = false;
    const infos = new Map<string, TerminalInfo>([
      ["t-agy-1", { id: "t-agy-1", harness: "agy", status: "idle", agentSessionId: OLD_ID, cwd: "/work", profile: "work-key" } as unknown as TerminalInfo],
      ["t-agy-2", { id: "t-agy-2", harness: "agy", status: "idle", agentSessionId: NEW_ID, cwd: "/work", profile: "work-key" } as unknown as TerminalInfo],
    ]);
    const host = {
      get: (id: string) => infos.get(id) ?? null,
      list: () => [...infos.values()].filter((t) => t.id !== "t-agy-2" || resumed),
      recordFileOf: () => null,
    } as unknown as TerminalHost;

    const events: string[] = [];
    const callLocal = async (method: string, p: string, body?: unknown) => {
      events.push(`${method} ${p}${body ? ` ${(body as { agentSessionId?: string }).agentSessionId ?? ""}` : ""}`.trim());
      if (method === "DELETE" && p.startsWith("/terminals/")) {
        const tid = p.slice("/terminals/".length).split("?")[0]!;
        const cur = infos.get(tid);
        if (cur) infos.set(tid, { ...cur, status: "exited" } as unknown as TerminalInfo);
      }
      if (method === "POST" && p === "/terminals/resume") {
        resumed = true;
        const sid = (body as { agentSessionId?: string } | undefined)?.agentSessionId;
        const cur = infos.get("t-agy-2");
        if (cur && sid) infos.set("t-agy-2", { ...cur, status: "idle", agentSessionId: sid } as unknown as TerminalInfo);
        return { status: 201, body: { terminal: { id: "t-agy-2" } } };
      }
      if (method === "DELETE" && p.startsWith("/sessions/agy/")) return { status: 200, body: { ok: true } };
      return { status: 200, body: { ok: true } };
    };
    const noted: { session: string; profile: string | null; agent: string | undefined }[] = [];
    const reidentified: { agent: string; from: string; to: string }[] = [];
    const forkCalls: unknown[] = [];
    const revertCalls: unknown[] = [];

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
      ...(revertImpl ? { revertAgy: async (opts) => {
        events.push(`REVERT ${opts.sessionId} before=${opts.beforeStepIndex}`);
        revertCalls.push(opts);
        return revertImpl(opts);
      } } : {}),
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

    return { store, room, otherRoom, dev, otherHandle, rewind, events, noted, reidentified, forkCalls, revertCalls, infos, transcriptPath, was };
  }

  it("pointsOf and rewindTerminal bind points to sessionId, fork BEFORE stopping old terminal, rebind all rooms, redeliver Stop-hook msgs, and drop old record", async () => {
    const { store, room, otherRoom, dev, otherHandle, rewind, events, noted, reidentified } = setupSeat();
    const pts = await rewind.pointsOf("t-agy-1");
    expect(pts.agent).toBe("agy");
    expect(pts.files).toBe(false);
    expect(pts.points.map((p) => p.id)).toEqual([`${OLD_ID}:2`, `${OLD_ID}:8`, `${OLD_ID}:12`]);

    const done = await rewind.rewindTerminal("t-agy-1", pts.points[0]!.id, false);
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

  it("refuses stale point ID after terminal switches to another session with identical step indices (#6836)", async () => {
    const s = setupSeat();
    const picked = (await s.rewind.pointsOf("t-agy-1")).points[0]!.id;
    s.infos.set("t-agy-1", { ...s.infos.get("t-agy-1")!, agentSessionId: "33333333-3333-4333-8333-333333333333" } as unknown as TerminalInfo);
    await expect(s.rewind.rewindTerminal("t-agy-1", picked)).rejects.toThrow(RoomError);
    await s.rewind.dropping;
    expect(s.forkCalls).toHaveLength(0);
    expect(s.events).not.toContain("DELETE /terminals/t-agy-1");
  });

  it("preserves replacement member and avoids stopping changed terminal when state changes mid-fork (#6831)", async () => {
    for (const mode of ["terminal", "recall"] as const) {
      const s = setupSeat(async () => {
        s.store.rebind(s.room.id, s.dev, "replacement", s.was, { fresh: true });
        s.store.note(s.room.id, s.dev, { id: "replacement-session", cwd: "/else" });
        return { id: NEW_ID };
      });
      if (mode === "terminal") {
        const picked = (await s.rewind.pointsOf("t-agy-1")).points[0]!.id;
        await s.rewind.rewindTerminal("t-agy-1", picked).catch(() => null);
      } else {
        await s.rewind.recall(s.room.id, 4).catch(() => null);
      }
      await s.rewind.dropping;
      expect(s.store.get(s.room.id).seats.find((x) => x.handle === s.dev)).toMatchObject({ terminal: "replacement", session: { id: "replacement-session" } });
    }

    const s2 = setupSeat(async () => {
      s2.infos.set("t-agy-1", { ...s2.infos.get("t-agy-1")!, agentSessionId: "another" } as unknown as TerminalInfo);
      return { id: NEW_ID };
    });
    const picked2 = (await s2.rewind.pointsOf("t-agy-1")).points[0]!.id;
    await expect(s2.rewind.rewindTerminal("t-agy-1", picked2)).rejects.toThrow(RoomError);
    await s2.rewind.dropping;
    expect(s2.events).not.toContain("DELETE /terminals/t-agy-1");
    expect(s2.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);
    expect(s2.events).toContain(`DELETE /sessions/agy/${NEW_ID}`);
  });

  it("preserves replacement member and cleans up orphan terminal+fork if seat is replaced during org.resume (#6862)", async () => {
    const s = setupSeat();
    // Intercept resume to replace the seat mid-resume
    const origCallLocal = (s.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d.callLocal;
    (s.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d.callLocal = async (m, p, b) => {
      const res = await origCallLocal(m, p, b);
      if (m === "POST" && p === "/terminals/resume") {
        s.store.rebind(s.room.id, s.dev, "replacement", s.was, { fresh: true });
        s.store.note(s.room.id, s.dev, { id: "replacement-session", cwd: "/else" });
      }
      return res;
    };
    const r = await s.rewind.recall(s.room.id, 4);
    await s.rewind.dropping;
    expect(r.rewound).toEqual([{ handle: s.dev, ok: false, error: "成员会话已变更，已取消退回" }]);
    expect(s.store.get(s.room.id).seats.find((x) => x.handle === s.dev)).toMatchObject({ terminal: "replacement", session: { id: "replacement-session" } });
    expect(s.events).toContain("DELETE /terminals/t-agy-2");
    expect(s.events).toContain(`DELETE /sessions/agy/${NEW_ID}`);
    expect(s.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);
  });

  it("mutually excludes concurrent rewindTerminal and room recall on the same agy session (#6836)", async () => {
    let count = 0;
    let release!: () => void;
    const waiting = new Promise<void>((resolve) => { release = resolve; });
    let entered!: () => void;
    const forked = new Promise<void>((resolve) => { entered = resolve; });
    const s = setupSeat(async () => {
      count++;
      entered();
      await waiting;
      return { id: NEW_ID };
    });
    const picked = (await s.rewind.pointsOf("t-agy-1")).points[0]!.id;
    const a = s.rewind.rewindTerminal("t-agy-1", picked).catch(() => null);
    await forked;
    const b = s.rewind.recall(s.room.id, 4).catch(() => null);
    await new Promise((r) => setTimeout(r, 15));
    release();
    await Promise.all([a, b]);
    await s.rewind.dropping;
    expect(count).toBe(1);
  });

  it("cross-room recall requeues lost deliveries in sibling room without leaking primary skip (#6832)", async () => {
    const s = setupSeat();
    const seq = s.store.post(s.otherRoom.id, { from: "you", text: "check design", to: [s.otherHandle] }).seq;
    s.store.setReceipt(s.otherRoom.id, seq, s.otherHandle, null);
    const lines = sampleTranscript();
    lines[12] = JSON.stringify({ ...JSON.parse(lines[12]!), content: `<USER_REQUEST>\n${roomEnv("design", seq, "check design")}\n</USER_REQUEST>` });
    writeFileSync(s.transcriptPath, `${lines.join("\n")}\n`);
    await s.rewind.recall(s.room.id, 4);
    await s.rewind.dropping;
    expect(s.store.get(s.otherRoom.id).receipts[seq]?.[s.otherHandle]).toBe("sent");
  });

  it("does NOT stop the running terminal when forkAgy fails (e.g. subagent conversation)", async () => {
    const { rewind, events } = setupSeat(async () => {
      throw new Error("Antigravity 不支持退回调用过子代理（subagent）的会话");
    });
    const picked = (await rewind.pointsOf("t-agy-1")).points[0]!.id;
    await expect(rewind.rewindTerminal("t-agy-1", picked, false)).rejects.toThrow(RoomError);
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

  it("refuses remote seats explicitly before touching local records (#6834)", async () => {
    const { store, room, rewind, forkCalls } = setupSeat();
    const remoteSeat = store.seatRemote(room.id, {
      nodeId: "node-1",
      nodeName: "Studio",
      peerFingerprint: "fp-1",
      terminal: "t-remote-1",
      was: { agent: "agy", name: "remote-agy", cwd: "/remote", model: null, profile: null },
    }).handle;
    const r = await rewind.rewind(room.id, remoteSeat, { kind: "recall", points: [{ kind: "handed", seq: 2 }] }, "recall");
    expect(r).toEqual({ handle: remoteSeat, ok: false, error: "远端节点成员暂不支持退回" });
    expect(forkCalls).toHaveLength(0);
  });

  it("preserves rejoined member (different member id) and keeps old record on failed sibling rebind or new mid-fork room (#6870)", async () => {
    for (const how of ["terminal", "recall"] as const) {
      const run = async (s: ReturnType<typeof setupSeat>) => {
        if (how === "terminal") await s.rewind.rewindTerminal("t-agy-1", (await s.rewind.pointsOf("t-agy-1")).points[0]!.id).catch(() => null);
        else await s.rewind.recall(s.room.id, 4).catch(() => null);
        await s.rewind.dropping;
      };

      // 1) Failed sibling rebind -> keep OLD_ID
      const sFail = setupSeat();
      const origRebind = sFail.store.rebind.bind(sFail.store);
      sFail.store.rebind = (...args) => {
        if (args[0] === sFail.otherRoom.id) throw new Error("synthetic save failure");
        return origRebind(...args);
      };
      await run(sFail);
      expect(sFail.store.get(sFail.otherRoom.id).seats.find((x) => x.handle === sFail.otherHandle)?.session?.id).toBe(OLD_ID);
      expect(sFail.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);

      // 2) Unseat + re-seat same terminal/session (new member id) -> do not overwrite rejoined member
      let beforeMember: string | undefined;
      let afterMember: string | undefined;
      const sRejoin = setupSeat(async () => {
        beforeMember = sRejoin.store.get(sRejoin.room.id).seats.find((x) => x.handle === sRejoin.dev)!.member;
        sRejoin.store.unseat(sRejoin.room.id, sRejoin.dev);
        afterMember = sRejoin.store.seat(sRejoin.room.id, { terminal: "t-agy-1", was: sRejoin.was }).member;
        sRejoin.store.note(sRejoin.room.id, sRejoin.dev, { id: OLD_ID, cwd: "/work" });
        return { id: NEW_ID };
      });
      await run(sRejoin);
      expect(afterMember).toBeTruthy();
      expect(afterMember).not.toBe(beforeMember);
      expect(sRejoin.store.get(sRejoin.room.id).seats.find((x) => x.handle === sRejoin.dev)).toMatchObject({ member: afterMember, terminal: "t-agy-1", session: { id: OLD_ID } });
      expect(sRejoin.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);

      // 3) Third room binds OLD_ID mid-fork -> do not delete OLD_ID
      let thirdId = "";
      const sThird = setupSeat(async () => {
        thirdId = sThird.store.create({ name: "third" }).id;
        const seat = sThird.store.seat(thirdId, { terminal: "t-agy-1", was: sThird.was });
        sThird.store.note(thirdId, seat.handle, { id: OLD_ID, cwd: "/work" });
        return { id: NEW_ID };
      });
      await run(sThird);
      expect(sThird.store.get(thirdId).seats.find((x) => x.kind === "session")?.session?.id).toBe(OLD_ID);
      expect(sThird.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);
    }
  });

  it("re-checks active room references before every 409 retry in dropRecord (#6872)", async () => {
    for (const boundDuring409 of [false, true]) {
      const s = setupSeat();
      const d = (s.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }>; retryMs?: number } }).d;
      d.retryMs = 2;
      const origCall = d.callLocal;
      let first = true;
      d.callLocal = async (m, p, b) => {
        if (m === "DELETE" && p === `/sessions/agy/${OLD_ID}` && first) {
          first = false;
          s.events.push(`${m} ${p}`);
          if (boundDuring409) {
            const extra = s.store.create({ name: "third" }).id;
            const seat = s.store.seat(extra, { terminal: "t-agy-1", was: s.was });
            s.store.note(extra, seat.handle, { id: OLD_ID, cwd: "/work" });
          }
          return { status: 409, body: { error: "still busy" } };
        }
        return origCall(m, p, b);
      };
      await s.rewind.rewindTerminal("t-agy-1", (await s.rewind.pointsOf("t-agy-1")).points[0]!.id);
      await s.rewind.dropping;
      expect(s.events.filter((x) => x === `DELETE /sessions/agy/${OLD_ID}`)).toHaveLength(boundDuring409 ? 1 : 2);
    }
  });

  it("refuses replacement on stop failure, retains source on partial sibling failure, and protects orphan cleanup with auto (#6906)", async () => {
    for (const how of ["terminal", "recall"] as const) {
      // 1) DELETE /terminals/:id fails (503) while old terminal is still live -> never resume replacement
      const sStop = setupSeat();
      const dStop = (sStop.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d;
      const origStopCall = dStop.callLocal;
      dStop.callLocal = async (m, p, b) => {
        if (m === "DELETE" && p === "/terminals/t-agy-1") {
          sStop.events.push(`${m} ${p}`);
          return { status: 503, body: { error: "not stopped" } };
        }
        return origStopCall(m, p, b);
      };
      if (how === "terminal") {
        await expect(sStop.rewind.rewindTerminal("t-agy-1", (await sStop.rewind.pointsOf("t-agy-1")).points[0]!.id)).rejects.toThrow(/原终端未能停止/);
      } else {
        const res = await sStop.rewind.recall(sStop.room.id, 4);
        expect(res.rewound[0]).toMatchObject({ ok: false, error: "原终端未能停止，已取消退回" });
      }
      await sStop.rewind.dropping;
      expect(sStop.events).toContain("DELETE /terminals/t-agy-1");
      expect(sStop.events).not.toContain(`POST /terminals/resume ${NEW_ID}`);
      expect(sStop.reidentified).toEqual([]);

      // 2) Sibling rebind+note succeed, then redeliver throws -> report failure and retain OLD_ID
      const sPart = setupSeat();
      const seq = sPart.store.post(sPart.otherRoom.id, { from: "you", text: "design", to: [sPart.otherHandle] }).seq;
      sPart.store.setReceipt(sPart.otherRoom.id, seq, sPart.otherHandle, null);
      const lines = sampleTranscript();
      lines[12] = JSON.stringify({ ...JSON.parse(lines[12]!), content: `<USER_REQUEST>\n${roomEnv("design", seq, "design")}\n</USER_REQUEST>` });
      writeFileSync(sPart.transcriptPath, `${lines.join("\n")}\n`);
      const origRedeliver = sPart.store.redeliver.bind(sPart.store);
      sPart.store.redeliver = (...args) => {
        if (args[0] === sPart.otherRoom.id) throw new Error("simulated redeliver failure");
        return origRedeliver(...args);
      };
      if (how === "terminal") {
        await expect(sPart.rewind.rewindTerminal("t-agy-1", (await sPart.rewind.pointsOf("t-agy-1")).points[0]!.id)).rejects.toThrow(/部分群席位同步失败/);
      } else {
        const res = await sPart.rewind.recall(sPart.room.id, 4);
        expect(res.rewound[0]).toMatchObject({ ok: false, error: "部分跨群席位同步失败，已保留原会话记录" });
      }
      await sPart.rewind.dropping;
      expect(sPart.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);
      expect(sPart.reidentified).toEqual([]);
    }

    // 3) Orphan fork cleanup passes { auto: true } so a room referencing NEW_ID inside elsewhere blocks removal
    const sOrphan = setupSeat();
    const removed: string[] = [];
    let duringHit = false;
    const api = new Hono();
    mountSessions(api, {
      rooms: sOrphan.store,
      sessions: {
        find: () => ({ active: false }),
        remove: async (_a: string, id: string) => { removed.push(id); return { removed: [id], failed: [] }; },
      },
      terminals: {
        host: { list: () => [] },
        elsewhere: async () => {
          if (!duringHit) {
            duringHit = true;
            const other = sOrphan.store.create({ name: "another" });
            const x = sOrphan.store.seat(other.id, { terminal: "different", was: sOrphan.was });
            sOrphan.store.note(other.id, x.handle, { id: NEW_ID, cwd: "/work" });
          }
          return null;
        },
      },
    } as never);
    const dOrphan = (sOrphan.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d;
    const origOrphanCall = dOrphan.callLocal;
    dOrphan.callLocal = async (m, p, b) => {
      if (m === "POST" && p === "/terminals/resume") {
        sOrphan.store.rebind(sOrphan.room.id, sOrphan.dev, "replacement", sOrphan.was, { fresh: true });
      }
      if (m === "DELETE" && p.startsWith("/sessions/agy/")) {
        const res = await api.request(p, {
          method: m,
          ...(b === undefined ? {} : { headers: { "content-type": "application/json" }, body: JSON.stringify(b) }),
        });
        return { status: res.status, body: await res.json() };
      }
      return origOrphanCall(m, p, b);
    };
    const res = await sOrphan.rewind.recall(sOrphan.room.id, 4);
    await sOrphan.rewind.dropping;
    expect(res.rewound[0]).toMatchObject({ ok: false });
    expect(duringHit).toBe(true);
    expect(removed).not.toContain(NEW_ID);
  });

  it("persists verified session on un-noted local seats before org.stop removes terminal from host (#6909)", async () => {
    for (const how of ["terminal", "recall"] as const) {
      const s = setupSeat(undefined, true);
      expect(s.store.get(s.room.id).seats.find((x) => x.handle === s.dev)?.session).toBeUndefined();
      expect(s.store.get(s.otherRoom.id).seats.find((x) => x.handle === s.otherHandle)?.session).toBeUndefined();
      const d = (s.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d;
      const origCall = d.callLocal;
      d.callLocal = async (m, p, b) => {
        if (m === "DELETE" && p.split("?")[0] === "/terminals/t-agy-1") s.infos.delete("t-agy-1");
        return origCall(m, p, b);
      };
      if (how === "terminal") {
        await s.rewind.rewindTerminal("t-agy-1", (await s.rewind.pointsOf("t-agy-1")).points[0]!.id);
      } else {
        const res = await s.rewind.recall(s.room.id, 4);
        expect(res.rewound.find((r) => r.handle === s.dev)).toMatchObject({ ok: true, terminal: "t-agy-2" });
      }
      await s.rewind.dropping;
      expect(s.infos.has("t-agy-1")).toBe(false);
      expect(s.store.get(s.room.id).seats.find((x) => x.handle === s.dev)).toMatchObject({
        terminal: "t-agy-2",
        session: { id: NEW_ID },
      });
      expect(s.store.get(s.otherRoom.id).seats.find((x) => x.handle === s.otherHandle)).toMatchObject({
        terminal: "t-agy-2",
        session: { id: NEW_ID },
      });
    }
  });

  it("notes un-noted third-room seats added mid-fork before stop so follow() cannot misbind and OLD_ID is retained (#6926)", async () => {
    for (const via of ["terminal", "recall"] as const) {
      for (const noted of [true, false]) {
        let thirdRoomId = "";
        let thirdMember = "";
        const s = setupSeat(async () => {
          thirdRoomId = s.store.create({ name: "new-third" }).id;
          const st = s.store.seat(thirdRoomId, { terminal: "t-agy-1", was: s.was });
          thirdMember = st.member!;
          if (noted) s.store.note(thirdRoomId, st.handle, { id: OLD_ID, cwd: "/work" });
          return { id: NEW_ID };
        });
        const d = (s.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d;
        const origCall = d.callLocal;
        d.callLocal = async (m, p, b) => {
          if (m === "DELETE" && p.split("?")[0] === "/terminals/t-agy-1") s.infos.delete("t-agy-1");
          if (m === "POST" && p === "/terminals/resume") {
            follow(s.store, [{
              id: "unrelated",
              session: "another-session",
              cwd: "/work",
              exited: false,
              resumedFrom: null,
              forked: false,
              was: s.was,
            }]);
          }
          return origCall(m, p, b);
        };
        if (via === "terminal") {
          await s.rewind.rewindTerminal("t-agy-1", (await s.rewind.pointsOf("t-agy-1")).points[0]!.id);
        } else {
          await s.rewind.recall(s.room.id, 4);
        }
        await s.rewind.dropping;
        const after = s.store.get(thirdRoomId).seats.find((row) => row.member === thirdMember)!;
        expect(after.terminal).not.toBe("unrelated");
        expect(after.session?.id).toBe(OLD_ID);
        expect(s.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);
      }
    }
  });

  it("RoomStore.save does not pollute memory cache on putRoom failure so retry persists third-room session to SQLite (#6933/#6935)", async () => {
    for (const via of ["terminal", "recall"] as const) {
      let thirdRoomId = "";
      let thirdMember = "";
      let failOnce = true;
      const s = setupSeat(async () => {
        if (!thirdRoomId) {
          thirdRoomId = s.store.create({ name: "disk-fail-third" }).id;
          const st = s.store.seat(thirdRoomId, { terminal: "t-agy-1", was: s.was });
          thirdMember = st.member!;
        }
        return { id: NEW_ID };
      });
      const db = (s.store as unknown as { db: { putRoom: (id: string, body: string) => void } }).db;
      const origPut = db.putRoom.bind(db);
      db.putRoom = (id, body) => {
        if (id === thirdRoomId && body.includes(OLD_ID) && failOnce) {
          failOnce = false;
          throw new Error("simulated disk write failure");
        }
        return origPut(id, body);
      };

      // First attempt fails during note(thirdRoomId) -> aborts before stopping t-agy-1 AND leaves cache clean
      if (via === "terminal") {
        await expect(s.rewind.rewindTerminal("t-agy-1", (await s.rewind.pointsOf("t-agy-1")).points[0]!.id)).rejects.toThrow();
      } else {
        const first = await s.rewind.recall(s.room.id, 4);
        expect(first.rewound[0]).toMatchObject({ ok: false });
      }
      expect(s.store.get(thirdRoomId).seats.find((row) => row.member === thirdMember)?.session).toBeUndefined();

      // Second attempt: disk recovers, org.stop succeeds, then resume fails -> third-room OLD_ID must be persisted in SQLite
      const d = (s.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d;
      const origCall = d.callLocal;
      d.callLocal = async (m, p, b) => {
        if (m === "DELETE" && p.split("?")[0] === "/terminals/t-agy-1") s.infos.delete("t-agy-1");
        if (m === "POST" && p === "/terminals/resume") return { status: 500, body: { error: "resume failed" } };
        return origCall(m, p, b);
      };
      if (via === "terminal") {
        await expect(s.rewind.rewindTerminal("t-agy-1", (await s.rewind.pointsOf("t-agy-1")).points[0]!.id)).rejects.toThrow();
      } else {
        const second = await s.rewind.rewind(s.room.id, s.dev, { kind: "recall", points: [{ kind: "handed", seq: 4 }] }, "recall");
        expect(second.ok).toBe(false);
      }
      await s.rewind.dropping;

      // Reopen RoomStore from disk to prove third-room session was persisted in SQLite, not just memory
      const reopened = new RoomStore(dirname(dirname(s.transcriptPath)));
      follow(reopened, [{
        id: "unrelated",
        session: "another-session",
        cwd: "/work",
        exited: false,
        resumedFrom: null,
        forked: false,
        was: s.was,
      }]);
      const reloadedSeat = reopened.get(thirdRoomId).seats.find((row) => row.member === thirdMember)!;
      expect(reloadedSeat.session?.id).toBe(OLD_ID);
      expect(reloadedSeat.terminal).not.toBe("unrelated");
    }
  });

  it("falls back to in-place chat-only revertAgy on AgySubagentForkUnsupportedError (stops terminal BEFORE revert, keeps OLD_ID, never deletes OLD_ID)", async () => {
    for (const via of ["recall", "terminal"] as const) {
      const s = setupSeat(
        async () => { throw new AgySubagentForkUnsupportedError(); },
        false,
        async (opts) => {
          expect(opts.sessionId).toBe(OLD_ID);
          expect(opts.beforeStepIndex).toBe(2);
          expect(opts.expectedPromptText).toContain("please check auth");
          expect(opts.profile).toBe("work-key");
          return { id: OLD_ID };
        },
      );
      if (via === "recall") {
        const res = await s.rewind.recall(s.room.id, 4);
        expect(res.rewound).toEqual([{ handle: s.dev, ok: true, terminal: "t-agy-2", again: [2, 7] }]);
      } else {
        const pts = await s.rewind.pointsOf("t-agy-1");
        const done = await s.rewind.rewindTerminal("t-agy-1", pts.points[0]!.id, false);
        expect(done).toEqual({ terminal: "t-agy-2", restored: [] });
      }
      await s.rewind.dropping;

      // Terminal MUST be stopped with wait=1 BEFORE in-place revert runs!
      const stopIdx = s.events.indexOf("DELETE /terminals/t-agy-1?wait=1");
      const revertIdx = s.events.findIndex((e) => e.startsWith("REVERT "));
      const resumeIdx = s.events.indexOf(`POST /terminals/resume ${OLD_ID}`);
      expect(stopIdx).toBeGreaterThanOrEqual(0);
      expect(revertIdx).toBeGreaterThan(stopIdx);
      expect(resumeIdx).toBeGreaterThan(revertIdx);

      // In-place revert MUST NEVER delete OLD_ID or call reidentified!
      expect(s.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);
      expect(s.reidentified).toEqual([]);
      expect(s.store.get(s.room.id).seats.find((x) => x.handle === s.dev)).toMatchObject({ terminal: "t-agy-2", session: { id: OLD_ID } });
      expect(s.store.get(s.otherRoom.id).seats.find((x) => x.handle === s.otherHandle)).toMatchObject({ terminal: "t-agy-2", session: { id: OLD_ID } });
    }
  });

  it("refuses in-place revert BEFORE stopping terminal when another live terminal holds the same agy session", async () => {
    for (const via of ["recall", "terminal"] as const) {
      const s = setupSeat(
        async () => { throw new AgySubagentForkUnsupportedError(); },
        false,
        async () => ({ id: OLD_ID }),
      );
      s.infos.set("t-agy-other", { id: "t-agy-other", harness: "agy", status: "idle", agentSessionId: OLD_ID, cwd: "/work" } as unknown as TerminalInfo);
      if (via === "recall") {
        const res = await s.rewind.recall(s.room.id, 4);
        expect(res.rewound[0]).toMatchObject({ ok: false, error: expect.stringContaining("另一个终端正在使用") });
      } else {
        const pts = await s.rewind.pointsOf("t-agy-1");
        await expect(s.rewind.rewindTerminal("t-agy-1", pts.points[0]!.id)).rejects.toThrow(/另一个终端正在使用/);
      }
      expect(s.revertCalls).toHaveLength(0);
      expect(s.events).not.toContain("DELETE /terminals/t-agy-1?wait=1");
      expect(s.events).not.toContain("DELETE /terminals/t-agy-1");
    }
  });

  it("re-checks late live holders and seat replacement AFTER await stop(wait=1) and BEFORE in-place revert (#7687)", async () => {
    for (const via of ["recall", "terminal"] as const) {
      for (const race of ["lateHolder", "lateSeat"] as const) {
        const s = setupSeat(
          async () => { throw new AgySubagentForkUnsupportedError(); },
          false,
          async () => ({ id: OLD_ID }),
        );
        const d = (s.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d;
        const orig = d.callLocal;
        d.callLocal = async (m, p, b) => {
          const res = await orig(m, p, b);
          if (m === "DELETE" && p === "/terminals/t-agy-1?wait=1") {
            if (race === "lateHolder") {
              s.infos.set("t-third", { ...s.infos.get("t-agy-1")!, id: "t-third", status: "idle", agentSessionId: OLD_ID } as unknown as TerminalInfo);
            } else {
              for (const [rid, h] of [[s.room.id, s.dev], [s.otherRoom.id, s.otherHandle]] as const) {
                s.store.rebind(rid, h, "replacement", s.was, { fresh: true });
                s.store.note(rid, h, { id: "new-session", cwd: "/other" });
              }
            }
          }
          return res;
        };
        if (via === "recall") {
          const res = await s.rewind.recall(s.room.id, 4);
          expect(res.rewound[0]?.ok).toBe(false);
        } else {
          const pts = await s.rewind.pointsOf("t-agy-1");
          await expect(s.rewind.rewindTerminal("t-agy-1", pts.points[0]!.id)).rejects.toThrow(RoomError);
        }
        expect(s.revertCalls).toHaveLength(0);
        expect(s.events).not.toContain(`POST /terminals/resume ${OLD_ID}`);
      }
    }
  });

  it("best-effort restarts stopped terminal on OLD_ID when revertAgy fails, without marking rewind succeeded", async () => {
    for (const via of ["recall", "terminal"] as const) {
      const s = setupSeat(
        async () => { throw new AgySubagentForkUnsupportedError(); },
        false,
        async () => { throw new Error("agy 退回定位校验未通过，已取消退回"); },
      );
      if (via === "recall") {
        const res = await s.rewind.recall(s.room.id, 4);
        expect(res.rewound[0]).toMatchObject({ ok: false, error: expect.stringContaining("定位校验未通过") });
      } else {
        const pts = await s.rewind.pointsOf("t-agy-1");
        await expect(s.rewind.rewindTerminal("t-agy-1", pts.points[0]!.id)).rejects.toThrow(/定位校验未通过/);
      }
      // Stopped t-agy-1 with wait=1, tried revert, then restored terminal on OLD_ID and rebound seats
      expect(s.events).toContain("DELETE /terminals/t-agy-1?wait=1");
      expect(s.events).toContain(`POST /terminals/resume ${OLD_ID}`);
      expect(s.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);
      expect(s.store.get(s.room.id).seats.find((x) => x.handle === s.dev)).toMatchObject({ terminal: "t-agy-2", session: { id: OLD_ID } });
      expect(s.store.get(s.otherRoom.id).seats.find((x) => x.handle === s.otherHandle)).toMatchObject({ terminal: "t-agy-2", session: { id: OLD_ID } });
    }
  });

  it("does NOT fall back to revertAgy or stop terminal on non-subagent forkAgy failures", async () => {
    const s = setupSeat(
      async () => { throw new Error("agy 会话退回超时（30s）"); },
      false,
      async () => ({ id: OLD_ID }),
    );
    const res = await s.rewind.recall(s.room.id, 4);
    expect(res.rewound[0]).toMatchObject({ ok: false, error: expect.stringContaining("超时") });
    expect(s.revertCalls).toHaveLength(0);
    expect(s.events).not.toContain("DELETE /terminals/t-agy-1");
  });

  it("does NOT silently resume OLD_ID on AgyRevertPostCommitError when DB was already truncated (#7688)", async () => {
    for (const via of ["recall", "terminal"] as const) {
      const s = setupSeat(
        async () => { throw new AgySubagentForkUnsupportedError(); },
        false,
        async () => { throw new AgyRevertPostCommitError("agy 对话数据库已退回，但同步 transcript 失败"); },
      );
      if (via === "recall") {
        const res = await s.rewind.recall(s.room.id, 4);
        expect(res.rewound[0]).toMatchObject({ ok: false, error: expect.stringContaining("数据库已退回") });
      } else {
        const pts = await s.rewind.pointsOf("t-agy-1");
        await expect(s.rewind.rewindTerminal("t-agy-1", pts.points[0]!.id)).rejects.toThrow(/数据库已退回/);
      }
      expect(s.events).toContain("DELETE /terminals/t-agy-1?wait=1");
      expect(s.events).not.toContain(`POST /terminals/resume ${OLD_ID}`);
      expect(s.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);
    }
  });

  it("preserves replacement seat, still redelivers intact sibling rooms, and never deletes OLD_ID if primary seat changes during revertAgy (#7712)", async () => {
    const s = setupSeat(
      async () => { throw new AgySubagentForkUnsupportedError(); },
      false,
      async () => {
        s.store.rebind(s.room.id, s.dev, "replacement", s.was, { fresh: true });
        s.store.note(s.room.id, s.dev, { id: "replacement-session", cwd: "/else" });
        return { id: OLD_ID };
      },
    );
    const siblingSeq = s.store.post(s.otherRoom.id, { from: "you", text: "sibling work", to: [s.otherHandle] }).seq;
    s.store.setReceipt(s.otherRoom.id, siblingSeq, s.otherHandle, null);
    writeFileSync(
      s.transcriptPath,
      `${readFileSync(s.transcriptPath, "utf8")}${JSON.stringify({ step_index: 20, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(20), content: `<USER_REQUEST>\n${roomEnv("design", siblingSeq, "sibling work")}\n</USER_REQUEST>` })}\n`,
    );
    const res = await s.rewind.recall(s.room.id, 4);
    expect(res.rewound[0]).toMatchObject({ ok: false, error: expect.stringMatching(/成员会话已变更/) });
    expect(s.store.get(s.room.id).seats.find((x) => x.handle === s.dev)).toMatchObject({ terminal: "replacement", session: { id: "replacement-session" } });
    expect(s.store.get(s.otherRoom.id).receipts[siblingSeq]?.[s.otherHandle]).toBe("sent");
    expect(s.events).not.toContain(`POST /terminals/resume ${OLD_ID}`);
    expect(s.events).not.toContain(`DELETE /sessions/agy/${OLD_ID}`);
  });

  it("re-reads drained transcript after stop(wait=1) for primary & sibling redelivery and tolerates follow() moving seat onto same-ID resumed terminal (#7692)", async () => {
    for (const via of ["recall", "terminal"] as const) {
      for (const mode of ["during-fork", "during-stop", "follow", "recover-follow"] as const) {
        let lateMain = 0;
        let lateSibling = 0;
        let s!: ReturnType<typeof setupSeat>;
        const appendLateDeliveries = () => {
          lateMain = s.store.post(s.room.id, { from: "you", text: "late main", to: [s.dev] }).seq;
          s.store.setReceipt(s.room.id, lateMain, s.dev, null);
          lateSibling = s.store.post(s.otherRoom.id, { from: "you", text: "late side", to: [s.otherHandle] }).seq;
          s.store.setReceipt(s.otherRoom.id, lateSibling, s.otherHandle, null);
          const extra = [
            JSON.stringify({ step_index: 20, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(20), content: `<USER_REQUEST>\n${roomEnv("login", lateMain, "late main")}\n</USER_REQUEST>` }),
            JSON.stringify({ step_index: 22, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(22), content: `<USER_REQUEST>\n${roomEnv("design", lateSibling, "late side")}\n</USER_REQUEST>` }),
          ].join("\n");
          writeFileSync(s.transcriptPath, `${readFileSync(s.transcriptPath, "utf8")}${extra}\n`);
        };
        s = setupSeat(
          async () => {
            if (mode === "during-fork") appendLateDeliveries();
            throw new AgySubagentForkUnsupportedError();
          },
          false,
          async () => {
            if (mode === "recover-follow") throw new Error("pre-commit abort");
            return { id: OLD_ID };
          },
        );
        if (mode === "follow" || mode === "recover-follow") appendLateDeliveries();
        const d = (s.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d;
        const orig = d.callLocal;
        d.callLocal = async (m, p, b) => {
          if (m === "DELETE" && p === "/terminals/t-agy-1?wait=1" && mode === "during-stop") appendLateDeliveries();
          const res = await orig(m, p, b);
          if (m === "POST" && p === "/terminals/resume" && (mode === "follow" || mode === "recover-follow")) {
            follow(s.store, [{
              id: "t-agy-2",
              exited: false,
              session: OLD_ID,
              resumedFrom: OLD_ID,
              forked: false,
              cwd: "/work",
              model: "gemini-4-neon-high",
              profile: "work-key",
              was: s.was,
            }]);
          }
          return res;
        };

        if (via === "recall") {
          const res = await s.rewind.recall(s.room.id, 4);
          expect(res.rewound[0]?.ok, `${via}:${mode}`).toBe(mode !== "recover-follow");
        } else {
          const pts = await s.rewind.pointsOf("t-agy-1");
          if (mode === "recover-follow") {
            await expect(s.rewind.rewindTerminal("t-agy-1", pts.points[0]!.id, false)).rejects.toThrow(/pre-commit abort/);
          } else {
            const done = await s.rewind.rewindTerminal("t-agy-1", pts.points[0]!.id, false);
            expect(done.terminal, `${via}:${mode}`).toBe("t-agy-2");
          }
        }
        // `t-agy-2` must stay alive (NOT killed by false seat-changed mismatch!) and seats rebound to it.
        expect(s.events, `${via}:${mode}`).not.toContain("DELETE /terminals/t-agy-2");
        expect(s.store.get(s.room.id).seats.find((x) => x.handle === s.dev)?.terminal, `${via}:${mode}`).toBe("t-agy-2");
        expect(s.store.get(s.otherRoom.id).seats.find((x) => x.handle === s.otherHandle)?.terminal, `${via}:${mode}`).toBe("t-agy-2");
        if (mode !== "recover-follow") {
          expect(s.store.get(s.room.id).receipts[lateMain]?.[s.dev], `${via}:${mode}`).toBe("sent");
          expect(s.store.get(s.otherRoom.id).receipts[lateSibling]?.[s.otherHandle], `${via}:${mode}`).toBe("sent");
        }
      }
    }
  });

  it("picks up mid-fork/pre-stop newly joined local rooms and preserves redelivery receipts even if post-revert resume returns 503 (#7705)", async () => {
    for (const via of ["recall", "terminal"] as const) {
      for (const mode of ["join-in-fork", "join-before-stop", "resume-503"] as const) {
        let thirdRoomId = "";
        let thirdHandle = "";
        let lateMain = 0;
        let lateThird = 0;
        let s!: ReturnType<typeof setupSeat>;
        const joinAndDeliver = () => {
          if (!thirdRoomId) {
            thirdRoomId = s.store.create({ name: "ops" }).id;
            thirdHandle = s.store.seat(thirdRoomId, { terminal: "t-agy-1", was: s.was }).handle;
            s.store.note(thirdRoomId, thirdHandle, { id: OLD_ID, cwd: "/work", profile: "work-key" });
          }
          lateMain = s.store.post(s.room.id, { from: "you", text: "after cut main", to: [s.dev] }).seq;
          s.store.setReceipt(s.room.id, lateMain, s.dev, null);
          lateThird = s.store.post(thirdRoomId, { from: "you", text: "after cut ops", to: [thirdHandle] }).seq;
          s.store.setReceipt(thirdRoomId, lateThird, thirdHandle, null);
          const extra = [
            JSON.stringify({ step_index: 20, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(20), content: `<USER_REQUEST>\n${roomEnv("login", lateMain, "after cut main")}\n</USER_REQUEST>` }),
            JSON.stringify({ step_index: 22, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: ts(22), content: `<USER_REQUEST>\n${roomEnv("ops", lateThird, "after cut ops")}\n</USER_REQUEST>` }),
          ].join("\n");
          writeFileSync(s.transcriptPath, `${readFileSync(s.transcriptPath, "utf8")}${extra}\n`);
        };
        s = setupSeat(
          async () => {
            if (mode === "join-in-fork") joinAndDeliver();
            throw new AgySubagentForkUnsupportedError();
          },
          false,
          async () => ({ id: OLD_ID }),
        );
        if (mode === "resume-503") joinAndDeliver();
        const d = (s.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d;
        const orig = d.callLocal;
        d.callLocal = async (m, p, b) => {
          if (m === "DELETE" && p === "/terminals/t-agy-1?wait=1" && mode === "join-before-stop") joinAndDeliver();
          if (m === "POST" && p === "/terminals/resume" && mode === "resume-503") {
            return { status: 503, body: { error: "service unavailable" } };
          }
          return orig(m, p, b);
        };

        if (via === "recall") {
          const res = await s.rewind.recall(s.room.id, 4);
          expect(res.rewound[0]?.ok, `${via}:${mode}`).toBe(mode !== "resume-503");
          if (mode === "resume-503") {
            expect(res.rewound[0]).toMatchObject({ ok: false, error: expect.stringMatching(/对话已退回，但重开终端失败/) });
          }
        } else {
          const pts = await s.rewind.pointsOf("t-agy-1");
          if (mode === "resume-503") {
            await expect(s.rewind.rewindTerminal("t-agy-1", pts.points[0]!.id, false)).rejects.toThrow(/对话已退回，但重开终端失败/);
          } else {
            const done = await s.rewind.rewindTerminal("t-agy-1", pts.points[0]!.id, false);
            expect(done.terminal, `${via}:${mode}`).toBe("t-agy-2");
          }
        }
        expect(s.store.get(s.room.id).receipts[lateMain]?.[s.dev], `${via}:${mode}`).toBe("sent");
        expect(s.store.get(thirdRoomId).receipts[lateThird]?.[thirdHandle], `${via}:${mode}`).toBe("sent");
        if (mode !== "resume-503") {
          expect(s.store.get(thirdRoomId).seats.find((x) => x.handle === thirdHandle)?.terminal, `${via}:${mode}`).toBe("t-agy-2");
        }
      }
    }
  });

  it("mountRooms rejects seating an agy terminal while its in-place rewind lock is held and notes agy session on creation (#7715)", async () => {
    let lockedSeatStatus = 0;
    const s = setupSeat(
      async () => { throw new AgySubagentForkUnsupportedError(); },
      false,
      async () => ({ id: OLD_ID }),
    );
    const extraRoom = s.store.create({ name: "extra" });
    const beforeRoom = s.store.create({ name: "before" });
    const app = new Hono();
    const rewindHost = (s.rewind as unknown as { d: { host: () => TerminalHost } }).d.host();
    // Populate minimal `TerminalInfo` fields used by `mountRooms` (`notices`, `name`, object `profile`).
    s.infos.set("t-agy-1", {
      ...s.infos.get("t-agy-1")!,
      name: "dev",
      notices: [],
      profile: { id: "work-key", name: "work-key" },
    } as unknown as TerminalInfo);
    const deps = {
      rooms: s.store,
      seatRewind: s.rewind,
      terminals: { host: rewindHost, audit: { record() {} }, agents: ["agy"], elsewhere: async () => null },
    } as unknown as ApiDeps;
    mountRooms(app, deps);

    // Before rewind: seating `t-agy-1` succeeds (201) AND immediately notes `OLD_ID` onto the seat.
    const beforeRes = await app.request(`/rooms/${beforeRoom.id}/seats`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ terminal: "t-agy-1" }),
    });
    expect(beforeRes.status).toBe(201);
    expect(s.store.get(beforeRoom.id).seats.find((x) => x.kind === "session" && x.left === undefined)?.session?.id).toBe(OLD_ID);

    // During `DELETE /terminals/t-agy-1?wait=1` drain (while `agy:<OLD_ID>` lock is held and `t-agy-1` is still exiting):
    // seating `t-agy-1` in a new room MUST return 409 and create no seat.
    const d = (s.rewind as unknown as { d: { callLocal: (m: string, p: string, b?: unknown) => Promise<{ status: number; body: unknown }> } }).d;
    const orig = d.callLocal;
    d.callLocal = async (m, p, b) => {
      if (m === "DELETE" && p === "/terminals/t-agy-1?wait=1") {
        const res = await app.request(`/rooms/${extraRoom.id}/seats`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ terminal: "t-agy-1" }),
        });
        lockedSeatStatus = res.status;
      }
      return orig(m, p, b);
    };
    const rec = await s.rewind.recall(s.room.id, 4);
    expect(rec.rewound[0]?.ok).toBe(true);
    expect(lockedSeatStatus).toBe(409);
    expect(s.store.get(extraRoom.id).seats.find((x) => x.kind === "session" && x.left === undefined)).toBeUndefined();
  });
});

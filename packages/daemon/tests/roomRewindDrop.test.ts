/** The record a member was taken back from goes once it goes on in the cut (user #921): deleted as the user deleting it
 *  would, what Rewind Files… needs kept first; those left before are found by what a cut does and cleared once. */

import { existsSync, mkdtempSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { recordSiblings, SeatRewind } from "../src/api/roomRewind.js";
import { cutFrom, readRecord, writeCodexCut, writeCut } from "../src/rooms/rewind.js";
import { RoomStore } from "../src/rooms/store.js";
import type { TerminalHost, TerminalInfo } from "../src/terminals/host.js";

const S = "0ld5e55-0000-4000-8000-000000000001";
const at = (m: number) => new Date(2026, 10, 25, 10, m).toISOString();
const env = (n: number) => `[Room login · #${n}]\nFrom: @you (the user)\nTo: @api (you)\n\nhello ${n}`;

function record(file: string, id = S): string[] {
  return [
    { type: "user", uuid: "u1", sessionId: id, timestamp: at(0), message: { role: "user", content: "start" } },
    { type: "assistant", uuid: "a1", sessionId: id, timestamp: at(1), message: { id: "m0", role: "assistant", content: [{ type: "text", text: "ok" }] } },
    { type: "user", uuid: "u2", sessionId: id, timestamp: at(2), message: { role: "user", content: `<task-notification>\n${env(2)}` } },
    { type: "assistant", uuid: "a2", sessionId: id, timestamp: at(3), message: { id: "m1", role: "assistant", content: [{ type: "tool_use", id: "toolu_1", name: "mcp__chatroom__room_post", input: { text: "hi" } }] } },
    { type: "user", uuid: "u3", sessionId: id, timestamp: at(3), message: { role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_1", content: [{ type: "text", text: "#3 sent in \"login\"." }] }] } },
    { type: "user", uuid: "u4", sessionId: id, timestamp: at(4), message: { role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_2", content: "edited" }] }, toolUseResult: { filePath: file, oldString: "a", newString: "b", originalFile: "a\n", replaceAll: false } },
  ].map((l) => JSON.stringify(l));
}

function world() {
  const home = mkdtempSync(join(tmpdir(), "as-rewind-drop-"));
  let now = new Date(2026, 10, 25, 10, 0).getTime();
  const store = new RoomStore(home, () => now);
  const room = store.create({ name: "login" });
  const was = { agent: "claude-code", name: "api", cwd: "/w", model: null, profile: null };
  const api = store.seat(room.id, { terminal: "t1", was }).handle;
  store.note(room.id, api, { id: S, cwd: "/w" });
  const dir = mkdtempSync(join(tmpdir(), "as-rewind-drop-rec-"));
  const path = join(dir, `${S}.jsonl`);
  const post = (text: string, from: string, to: string[]) => { now += 60_000; const seq = store.post(room.id, { from, text, to }).seq; for (const h of to) store.setReceipt(room.id, seq, h, null); return seq; };
  post("first", "you", [api]); post("hello 2", "you", [api]); post("hi", api, []);
  const file = join(dir, "f.txt");
  writeFileSync(file, "b\n");
  writeFileSync(path, `${record(file).join("\n")}\n`);
  // A session of the user's own beside it: never touched.
  const mine = join(dir, "0ther000-0000-4000-8000-000000000009.jsonl");
  writeFileSync(mine, `${JSON.stringify({ type: "user", uuid: "z1", sessionId: "x", message: { role: "user", content: "mine" } })}\n`);
  const infos = new Map<string, TerminalInfo>([["t1", { id: "t1", harness: "claude-code", status: "idle", agentSessionId: S, cwd: "/w" } as unknown as TerminalInfo]]);
  let busy = 1;
  const host = { get: (id: string) => infos.get(id) ?? null, list: () => [...infos.values()], recordFileOf: (id: string) => (id === "t1" ? path : null) } as unknown as TerminalHost;
  const calls: string[] = [];
  const callLocal = async (method: string, p: string) => {
    calls.push(`${method} ${p}`);
    if (method === "POST" && p === "/terminals/resume") return { status: 201, body: { terminal: { id: "t9" } } };
    if (method === "GET") return { status: 200, body: { terminals: [] } };
    const del = /^\/sessions\/claude-code\/(.+)$/.exec(p);
    if (method === "DELETE" && del) {
      // The terminal it ran in closing: held the first time asked.
      if (busy-- > 0) return { status: 409, body: { error: "会话正在终端中打开，请先关闭终端。" } };
      const f = join(dir, `${decodeURIComponent(del[1]!)}.jsonl`);
      if (!existsSync(f)) return { status: 404, body: {} };
      rmSync(f);
      return { status: 200, body: { ok: true } };
    }
    return { status: 200, body: { ok: true } };
  };
  const moved: string[] = [];
  const keep = join(home, "rooms", "rewound");
  const locate = (_a: string, id: string) => { const f = join(dir, `${id}.jsonl`); return existsSync(f) ? f : null; };
  const rewind = new SeatRewind({
    rooms: store, host: () => host, callLocal, locate, noteProfile: () => {}, sessionOf: (i) => ({ id: i.agentSessionId!, cwd: i.cwd }), wasOf: () => was,
    keep, reidentified: (agent, from, to) => moved.push(`${agent} ${from} ${to}`), siblings: (_a, id) => recordSiblings(locate("claude-code", id)), retryMs: 1,
  });
  return { store, room, api, rewind, calls, path, dir, file, mine, moved, keep, infos };
}

describe("the record taken back from", () => {
  it("is deleted once the member goes on, as the user deleting it would; Rewind Files… works as before", async () => {
    const { store, room, api, rewind, calls, path, file, mine, moved, keep } = world();
    const done = await rewind.recall(room.id, 3);
    expect(done.rewound).toEqual([{ handle: api, ok: true, terminal: "t9", again: [] }]);
    expect(await rewind.dropping).toBe(true);
    const seat = store.get(room.id).seats.find((s) => s.handle === api)!;
    expect(existsSync(path)).toBe(false);
    expect(calls.filter((c) => c === `DELETE /sessions/claude-code/${S}`)).toHaveLength(2);
    expect(moved).toEqual([`claude-code ${S} ${seat.session!.id}`]);
    expect(existsSync(mine)).toBe(true);
    // What Rewind Files… reads is kept by AgentSwitch, only the lines that say what its edits did.
    expect(seat.rewound).toMatchObject({ line: 0 });
    expect(seat.rewound!.record.startsWith(keep)).toBe(true);
    expect(readRecord(seat.rewound!.record)).toHaveLength(1);
    expect(rewind.filesOf(room.id, api)).toEqual([{ path: file, action: "restore", changed: false }]);
    expect(rewind.putBack(room.id, api, false)).toEqual([file]);
    expect(readFileSync(file, "utf8")).toBe("a\n");
  });

  it("those left before: only one a member's session was cut from, never the user's own or one in use", async () => {
    const { store, room, api, rewind, path, dir, mine, file, infos } = world();
    // As the service before did it: the cut written beside, the seat on it, the old record left.
    const lines = readRecord(path);
    const made = writeCut(path, lines, 3);
    store.note(room.id, api, { id: made.id, cwd: "/w" });
    store.rewind(room.id, api, null, [], { at: 1, why: "recall", seq: 3, record: path, line: 3, marked: false, agent: "claude-code" });
    infos.set("t1", { ...infos.get("t1")!, agentSessionId: made.id } as TerminalInfo);
    // A copy the user made of the record taken back from, written to since the cut was made: not one.
    const copy = join(dir, "c0py0000-0000-4000-8000-000000000002.jsonl");
    writeFileSync(copy, `${record(file, "c0py").join("\n")}\n`);
    const later = new Date(Date.now() + 10 * 60_000);
    utimesSync(copy, later, later);
    expect((await rewind.leftovers(true)).found).toEqual([{ agent: "claude-code", id: S }]);
    expect(existsSync(path)).toBe(true);
    const r = await rewind.leftovers();
    expect(r).toEqual({ found: [{ agent: "claude-code", id: S }], deleted: 1 });
    expect(existsSync(path)).toBe(false);
    expect(existsSync(mine) && existsSync(copy) && existsSync(made.path)).toBe(true);
    // Its Rewind Files… was reading the old record: what it needs was kept before it went.
    expect(rewind.filesOf(room.id, api)).toEqual([{ path: file, action: "restore", changed: false }]);
  });

  it("a cut is told from the record it was cut from", () => {
    const old = record("/f");
    const id = "n3w00000-0000-4000-8000-000000000003";
    const now = [...old.slice(0, 5).map((l) => l.replace(S, id)), JSON.stringify({ type: "assistant", uuid: "n1", sessionId: id, message: { role: "assistant", content: "again" } })];
    expect(cutFrom(old, now, "claude-code", S, id, ["login"])).toBe(false);   // went another way after the message, not at it
    const cut = [...old.slice(0, 2).map((l) => l.replace(S, id)), JSON.stringify({ type: "user", uuid: "n2", sessionId: id, message: { role: "user", content: "x" } })];
    expect(cutFrom(old, cut, "claude-code", S, id, ["login"])).toBe(true);
    expect(cutFrom(old, cut, "claude-code", S, id, ["other"])).toBe(false);
    expect(cutFrom(old, old, "claude-code", S, S, ["login"])).toBe(false);
    // Codex: the same lines with its id, cut where it sent one.
    const C = "01a2093d-6b8d-7c92-9b53-9e1acf5f1e9d";
    const codex = [
      { type: "session_meta", payload: { id: C, cwd: "/w" } },
      { type: "response_item", payload: { type: "message", role: "user", content: [{ type: "input_text", text: "start" }] } },
      { type: "response_item", payload: { type: "custom_tool_call", call_id: "c1", name: "exec", input: "post" } },
      { type: "event_msg", payload: { type: "item_completed", thread_id: C, item: { type: "McpToolCall", result: { content: [{ type: "text", text: "#3 sent in \"login\"." }] } } } },
    ].map((l) => JSON.stringify(l));
    const dir = mkdtempSync(join(tmpdir(), "as-rewind-drop-codex-"));
    const m = writeCodexCut(join(dir, "sessions", "2026", "11", "24", `rollout-2026-11-24T00-29-09-${C}.jsonl`), codex, 2);
    expect(cutFrom(codex, readRecord(m.path), "codex", C, m.id, ["login"])).toBe(true);
  });
});

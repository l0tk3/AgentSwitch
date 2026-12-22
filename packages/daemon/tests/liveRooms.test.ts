/** The island's rooms (user #338: 群聊完全没体现): rooms with something going on in `GET /live`, and the room a terminal
 *  sits in on its row. Made-up names only. */

import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import type { ApiDeps } from "../src/api/shared.js";
import { liveSnapshot, plain, withNodes } from "../src/api/live.js";
import { mountTerminals } from "../src/api/terminals.js";
import { RoomStore } from "../src/rooms/store.js";
import type { TerminalHost, TerminalInfo } from "../src/terminals/host.js";

const info = (id: string, status: string) => ({ id, harness: "codex", cwd: "/w", workdir: "/w", name: id, status, permissions: [], activity: null, statusSince: 1, lastOutputAt: 1, notices: [] }) as unknown as TerminalInfo;
const host = (list: TerminalInfo[]) => ({ list: () => list, get: (id: string) => list.find((t) => t.id === id) ?? null, lastTurn: () => null }) as unknown as TerminalHost;

describe("rooms on the island", () => {
  it("lists rooms with a question for you, a message for you, members at work or unread, the question first", () => {
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-liverooms-")));
    const quiet = store.create({ name: "Quiet" });
    const busy = store.create({ name: "Busy" });
    const asks = store.create({ name: "Asks" });
    const a = store.seat(busy.id, { terminal: "t1", was: { agent: "codex", name: "alpha", cwd: "/w", model: null, profile: null } });
    const b = store.seat(asks.id, { terminal: "t2", was: { agent: "codex", name: "beta", cwd: "/w", model: null, profile: null } });
    store.post(busy.id, { from: a.handle, text: "working on it" });
    store.post(asks.id, { from: b.handle, text: "which one?\nA or B", to: ["you"], expects: "answer" });
    const snap = liveSnapshot(host([info("t1", "working"), info("t2", "idle")]), 10, store);
    expect(snap.rooms!.map((r) => r.name)).toEqual(["Asks", "Busy"]);
    expect(snap.rooms![0]).toMatchObject({ questions: 1, forYou: true, unread: 1, working: 0, last: { from: b.handle, text: "which one? A or B", toYou: true } });
    expect(snap.rooms![1]!.last).toMatchObject({ toYou: false });
    expect(snap.rooms![1]).toMatchObject({ working: 1, faces: [{ handle: a.handle, working: true }] });
    expect(snap.rooms!.some((r) => r.id === quiet.id)).toBe(false);
    // The row of a terminal that sits in a room says which, and as whom.
    expect(snap.rows[0]!.seat).toMatchObject({ room: busy.id, roomName: "Busy", handle: a.handle });
  });

  it("marks a member at work only in the room whose message started its turn (user #636)", () => {
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-liverooms-")));
    const one = store.create({ name: "One" });
    const two = store.create({ name: "Two" });
    const was = { agent: "codex", name: "alpha", cwd: "/w", model: null, profile: null };
    store.seat(one.id, { terminal: "t1", was });
    store.seat(two.id, { terminal: "t1", was });
    const snap = liveSnapshot(host([info("t1", "working")]), 10, store, () => true, (_t, room) => room === two.id);
    expect(snap.rooms!.map((r) => [r.name, r.working])).toEqual([["Two", 1]]);
  });

  it("a terminal's row says the room whose message started its turn (`forRoom`): the room's work; none for the user's own (user #2235)", () => {
    const snap = liveSnapshot(host([info("t1", "working"), info("t2", "working"), info("t3", "waiting")]), 10, undefined, () => false, () => true, (t) => t === "t2" ? null : `room-${t}`);
    expect(snap.rows.map((r) => [r.id, r.forRoom])).toEqual([["t3", "room-t3"], ["t1", "room-t1"], ["t2", undefined]]);
    expect("forRoom" in snap.rows.find((r) => r.id === "t2")!).toBe(false);
  });

  it("and so does the terminal as the screens list it, one by one and all (user #2235)", async () => {
    const list = [{ ...info("t1", "working"), subagents: [] }, { ...info("t2", "working"), subagents: [] }] as unknown as TerminalInfo[];
    const app = new Hono();
    mountTerminals(app, { terminals: { host: { ...host(list), onWorkDone() { /* not used */ } }, audit: { record() { /* not looked at */ } }, agents: [] },
      roomDelivery: { turnRoomOf: (t: string) => (t === "t1" ? "room-1" : null) } } as unknown as ApiDeps);
    const all = (await (await app.request("/terminals")).json()) as { terminals: { id: string; forRoom?: string }[] };
    expect(all.terminals.map((t) => [t.id, t.forRoom])).toEqual([["t1", "room-1"], ["t2", undefined]]);
    expect("forRoom" in all.terminals[1]!).toBe(false);
    const one = async (id: string) => ((await (await app.request(`/terminals/${id}`)).json()) as { terminal: { forRoom?: string } }).terminal.forRoom;
    expect([await one("t1"), await one("t2")]).toEqual(["room-1", undefined]);
  });

  it("says the latest unread message for the user when another came after it — named, or in a topic the user follows; none deleted, read or not for the user (review #2253)", () => {
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-liverooms-")));
    const room = store.create({ name: "Room" });
    const was = { agent: "codex", name: "alpha", cwd: "/w", model: null, profile: null };
    const a = store.seat(room.id, { terminal: "t1", was }), b = store.seat(room.id, { terminal: "t2", was: { ...was, name: "beta" } });
    const look = () => liveSnapshot(host([]), 10, store).rooms!.find((r) => r.id === room.id)!;
    // For the user, then another: the one for the user is said apart from the last.
    const named = store.post(room.id, { from: a.handle, text: "@you 好了", to: ["you"] });
    expect("mention" in look()).toBe(false);   // it is the last itself
    const other = store.post(room.id, { from: b.handle, text: "我也好了" });
    expect([look().last!.seq, look().last!.toYou, look().mention]).toEqual([other.seq, false, expect.objectContaining({ seq: named.seq, from: a.handle, text: "@you 好了", toYou: true })]);
    // Seen: none.
    store.read(room.id, other.seq);
    // A topic the user began: a reply in it is for the user; a topic of others' is not.
    const root = store.post(room.id, { from: "you", text: "看一下这个" });
    store.read(room.id, root.seq);
    const reply = store.post(room.id, { from: a.handle, text: "看了", topic: root.seq });
    const theirs = store.post(room.id, { from: b.handle, text: "另一件事" });
    store.post(room.id, { from: a.handle, text: "回 beta", topic: theirs.seq });
    expect(look().mention).toMatchObject({ seq: reply.seq, text: "看了" });
    store.read(room.id, store.last(room.id)!.seq);
    store.post(room.id, { from: b.handle, text: "只是聊天", topic: theirs.seq });
    store.post(room.id, { from: a.handle, text: "又一句" });
    expect(look().forYou).toBe(false);
    expect("mention" in look()).toBe(false);
    // Deleted since: not said.
    const gone = store.post(room.id, { from: a.handle, text: "@you 删掉的", to: ["you"] });
    store.post(room.id, { from: b.handle, text: "之后" });
    store.deleteMessage(room.id, gone.seq);
    expect("mention" in look()).toBe(false);
  });

  it("finds the latest for the user behind any number of others in a topic the user does not follow, and past many deleted (review #2265)", () => {
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-liverooms-")));
    const room = store.create({ name: "Room" });
    const was = { agent: "codex", name: "alpha", cwd: "/w", model: null, profile: null };
    const a = store.seat(room.id, { terminal: "t1", was }), b = store.seat(room.id, { terminal: "t2", was: { ...was, name: "beta" } });
    const look = () => liveSnapshot(host([]), 10, store).rooms!.find((r) => r.id === room.id)!;
    const named = store.post(room.id, { from: a.handle, text: "@you 看这条", to: ["you"] });
    const theirs = store.post(room.id, { from: b.handle, text: "另一件事" });
    for (let i = 0; i < 60; i++) store.post(room.id, { from: i % 2 ? a.handle : b.handle, text: `回 ${i}`, topic: theirs.seq });
    expect(look().mention).toMatchObject({ seq: named.seq, text: "@you 看这条" });
    // Sixty for the user after it, deleted since: still that one.
    for (let i = 0; i < 60; i++) store.deleteMessage(room.id, store.post(room.id, { from: a.handle, text: `@you 删 ${i}`, to: ["you"] }).seq);
    expect(look().mention).toMatchObject({ seq: named.seq });
  });

  it("takes another node's mention as it sends it, for the user and not the last; anything else, none (review #2253)", () => {
    const line = (seq: number, toYou: boolean) => ({ seq, from: "alpha", text: "t", at: 1, toYou });
    const theirs = (mention: unknown, last = line(5, false)) => withNodes({ rows: [], running: 0, waiting: 0, ended: [], open: 0, now: 10 },
      [{ id: "n2", name: "Studio", body: { now: 10, rooms: [{ id: "r1", name: "R", unread: 2, forYou: true, questions: 0, working: 0, last, faces: [], mention }] } }]).rooms![0]!;
    expect(theirs(line(4, true)).mention).toMatchObject({ seq: 4, toYou: true });
    expect("mention" in theirs(line(4, false))).toBe(false);
    expect("mention" in theirs(line(5, true), line(5, true))).toBe(false);
    expect("mention" in theirs("x")).toBe(false);
  });

  it("takes another node's rooms, marked with the node, read field by field", () => {
    const own = liveSnapshot(host([]), 10, new RoomStore(mkdtempSync(join(tmpdir(), "as-liverooms-"))));
    const merged = withNodes(own, [{ id: "n1", name: "Studio", body: { rows: [], ended: [], rooms: [{ id: "r1", name: "Launch", unread: 2, forYou: true, questions: 0, working: 1, last: { seq: 3, from: "alpha", text: "done", at: 5 }, faces: [{ handle: "alpha", working: true }] }, { id: "r2", node: { id: "x" } }] } }]);
    expect(merged.rooms).toHaveLength(1);
    expect(merged.rooms![0]).toMatchObject({ node: { id: "n1", name: "Studio" }, name: "Launch", unread: 2, forYou: true, working: 1 });
  });

  it("tells a turn by who started it as it ended, not who starts the terminal's turn now (review #2074)", () => {
    const t = (id: string) => ({ ...info(id, "idle") });
    const turns: Record<string, { at: number; ok: boolean; line: string; byRoom: boolean }> = {
      r1: { at: 100, ok: true, line: "done", byRoom: true }, u1: { at: 100, ok: true, line: "done", byRoom: false }, r2: { at: 100, ok: false, line: "API error", byRoom: true },
    };
    const h = { list: () => [t("r1"), t("u1"), t("r2")], get: () => null, lastTurn: (id: string) => turns[id] ?? null } as unknown as TerminalHost;
    // Now the other way round: the user typed in r1, a room's message went to u1.
    const snap = liveSnapshot(h, 110, undefined, (id) => id === "u1");
    expect(snap.ended.map((e) => e.id).sort()).toEqual(["r2", "u1"]);
  });

  it("tells a turn the room started by the room's reply, not as a result of its own; a failure all the same", () => {
    const t = (id: string) => ({ ...info(id, "idle") });
    const turns: Record<string, { at: number; ok: boolean; line: string }> = { r1: { at: 100, ok: true, line: "done" }, r2: { at: 100, ok: false, line: "API error" }, u1: { at: 100, ok: true, line: "done" } };
    const h = { list: () => [t("r1"), t("r2"), t("u1")], get: () => null, lastTurn: (id: string) => turns[id] ?? null } as unknown as TerminalHost;
    const snap = liveSnapshot(h, 110, undefined, (id) => id.startsWith("r"));
    expect(snap.ended.map((e) => e.id).sort()).toEqual(["r2", "u1"]);
    // The failure the room started says so: shown on the island, not alerted for (user #2235).
    expect(snap.ended.map((e) => [e.id, e.byRoom]).sort()).toEqual([["r2", true], ["u1", undefined]]);
  });
});

import { seatView } from "../src/api/rooms.js";
import type { Seat } from "../src/rooms/store.js";

describe("a member compacting (user #344)", () => {
  it("is said to be compacting while its agent compacts its context", () => {
    const seat = { handle: "alpha", kind: "session", terminal: "t1", face: null, joinedAt: 0, addedBy: "you", canAdd: false, byAgent: false } as Seat;
    const at = (tool: string | null) => ({ get: () => ({ ...info("t1", "working"), activity: tool ? { tool, target: "" } : null }) }) as unknown as TerminalHost;
    expect(seatView(seat, at("Compact")).compacting).toBe(true);
    expect(seatView(seat, at("Bash")).compacting).toBe(false);
  });
});

describe("a member whose turn failed (user #350)", () => {
  it("says the error until it works again, and its service's retry countdown", () => {
    const seat = { handle: "alpha", kind: "session", terminal: "t1", face: null, joinedAt: 0, addedBy: "you", canAdd: false, byAgent: false } as Seat;
    const at = (status: string, ok: boolean, since: number) => ({
      get: () => ({ ...info("t1", status), statusSince: since, retry: status === "working" ? { text: "Retrying", retryAt: 9, attempt: "2/10" } : null }),
      lastTurn: () => ({ at: 100, ok, line: "API Error: Connection error.", session: "s1" }),
    }) as unknown as TerminalHost;
    expect(seatView(seat, at("idle", false, 100)).failed).toEqual({ at: 100, line: "API Error: Connection error.", session: "s1" });
    expect(seatView(seat, at("idle", true, 100)).failed).toBeNull();
    expect(seatView(seat, at("working", false, 200)).failed).toBeNull();
    expect(seatView(seat, at("working", false, 200)).retrying).toMatchObject({ attempt: "2/10" });
  });
});

describe("a room's line on the Live Activity (user #445)", () => {
  it("is plain: Markdown's marks off, what they mark kept", () => {
    expect(plain("@you 一共成功 **74** 个，`npm test` 过了")).toBe("@you 一共成功 74 个，npm test 过了");
    expect(plain("## 结果\n- [x] 改好 [文档](http://a/b)\n> 引用 ~~旧~~")).toBe("结果 改好 文档 引用 旧");
    expect(plain("a*b*c 2*3*4 *斜体*")).toBe("a*b*c 2*3*4 斜体");
  });
});

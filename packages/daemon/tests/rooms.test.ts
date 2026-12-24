/** Chat Room as it is kept and as the screens get it (docs/chatroom-v0.md §1–§5): names and faces, who a message is
 *  for, receipts, and the routes. */

import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it, vi } from "vitest";
import { mountRooms, seatState, sessionOf } from "../src/api/rooms.js";
import type { ApiDeps } from "../src/api/shared.js";
import { RoomDb } from "../src/rooms/db.js";
import { apart, faceOf, MIN_APART } from "../src/rooms/face.js";
import { freeHandle, handleFrom, mentions } from "../src/rooms/names.js";
import { RoomError, RoomStore } from "../src/rooms/store.js";
import type { TerminalInfo } from "../src/terminals/host.js";

const home = () => mkdtempSync(join(tmpdir(), "as-rooms-"));
const was = (name: string, agent = "claude-code") => ({ agent, name, cwd: `/work/${name}`, model: "fable", profile: null });

describe("a seat's name and face", () => {
  it("makes a handle from a name, of any script, and keeps it apart from the taken and the reserved", () => {
    expect(handleFrom("Mac App")).toBe("mac-app");
    expect(handleFrom("  fix: login/expiry  ")).toBe("fix-login-expiry");
    expect(handleFrom("重构 登录")).toBe("重构-登录");
    expect(handleFrom("!!!", "codex")).toBe("codex");
    expect(freeHandle("daemon", new Set(["daemon", "daemon-2"]))).toBe("daemon-3");
    expect(freeHandle("you", new Set())).toBe("you-1");
    expect(freeHandle("all", new Set())).toBe("all-1");
  });

  it("reads the @names of a text, and not an address or a package's scope", () => {
    expect(mentions("@daemon 看一下，@ios-app 也是；@Daemon 别忘了")).toEqual(["daemon", "ios-app"]);
    expect(mentions("mail a@b.com, install @types/node… (@web)")).toEqual(["types", "web"]);
    expect(mentions("x@y @all")).toEqual(["all"]);
  });

  it("gives a name the same face every time, a shape and not a bar, and one apart from those seated", () => {
    const a = faceOf("daemon");
    expect(faceOf("daemon")).toEqual(a);
    expect(a.rows).toHaveLength(5);
    for (const row of a.rows) { expect(row).toMatch(/^[#.]{5}$/); expect(row).toBe([...row].reverse().join("")); }
    expect(a.color).toBeGreaterThanOrEqual(0); expect(a.color).toBeLessThan(10);
    const lit = a.rows.join("").split("#").length - 1;
    expect(lit).toBeGreaterThanOrEqual(9); expect(lit).toBeLessThanOrEqual(17);
    // With its own face taken, it takes its next.
    const next = faceOf("daemon", [a]);
    expect(apart(next.rows, a.rows)).toBeGreaterThanOrEqual(MIN_APART);
    const names = ["daemon", "mac-app", "ios-app", "android", "web", "gate", "infra", "review", "docs", "tests", "design", "release"];
    const seated: ReturnType<typeof faceOf>[] = [];
    for (const n of names) { const f = faceOf(n, seated); for (const s of seated) expect(apart(f.rows, s.rows)).toBeGreaterThanOrEqual(MIN_APART); seated.push(f); }
  });
});

describe("rooms as kept", () => {
  it("seats sessions under names that stay, and gives a returning one its old seat", () => {
    const store = new RoomStore(home());
    const room = store.create({ name: "  重构   登录模块 ", topic: "接口先定" });
    expect(room.name).toBe("重构 登录模块");
    expect(room.seats.map((s) => s.handle)).toEqual(["you"]);
    const a = store.seat(room.id, { terminal: "t1", was: was("daemon") });
    const b = store.seat(room.id, { terminal: "t2", was: was("daemon") });
    expect([a.handle, b.handle]).toEqual(["daemon", "daemon-2"]);
    expect(a.canAdd).toBe(false);
    expect(() => store.seat(room.id, { terminal: "t1", was: was("daemon") })).toThrow(RoomError);
    store.unseat(room.id, "daemon");
    expect(store.roomsOf("t1")).toEqual([]);
    const back = store.seat(room.id, { terminal: "t1", was: was("renamed") });
    expect(back.handle).toBe("daemon");
    expect(back.face).toEqual(a.face);
    expect(() => store.unseat(room.id, "you")).toThrow(RoomError);
  });

  it("starts a session another session started with Admin off, and lets the user toggle it manually", () => {
    const store = new RoomStore(home());
    const room = store.create({ name: "r" });
    store.seat(room.id, { terminal: "t1", was: was("lead"), canAdd: true });
    const child = store.seat(room.id, { terminal: "t2", was: was("helper"), byAgent: true, canAdd: true, by: "lead" });
    expect(child.canAdd).toBe(false);
    expect(store.setCanAdd(room.id, "helper", true).canAdd).toBe(true);
    expect(store.setCanAdd(room.id, "helper", false).canAdd).toBe(false);
    expect(store.setCanAdd(room.id, "helper", true).canAdd).toBe(true);
    // Kicked and brought back: an agent still cannot re-seat it as Admin, while the user keeps or sets it.
    store.unseat(room.id, "helper", "you");
    expect(store.seat(room.id, { terminal: "t2", was: was("helper"), by: "lead" }).canAdd).toBe(false);
    store.unseat(room.id, "helper", "lead");
    expect(store.seat(room.id, { terminal: "t2", was: was("helper"), canAdd: true }).canAdd).toBe(true);
    expect(store.setCanAdd(room.id, "lead", false).canAdd).toBe(false);
  });

  it("lets the user or an admin mute a spammer, and stops its posts and notes — but not its work", () => {
    const dir = home(), store = new RoomStore(dir);
    const room = store.create({ name: "r" });
    store.seat(room.id, { terminal: "t1", was: was("lead"), canAdd: true });
    store.seat(room.id, { terminal: "t2", was: was("bot") });
    store.seat(room.id, { terminal: "t3", was: was("other"), canAdd: true });
    const muted = store.setMuted(room.id, "lead", "bot", true);
    expect(muted.muted?.by).toBe("lead");
    expect(() => store.post(room.id, { from: "bot", text: "spam" })).toThrow(/muted/);
    expect(() => store.setNotes(room.id, "bot", "x")).toThrow(/muted/);
    // It still takes and finishes tasks: a mute is about speaking, not about working.
    expect(() => store.addTask(room.id, "bot", { title: "still works" })).not.toThrow();
    expect(store.setMuted(room.id, "lead", "bot", false).muted).toBeUndefined();
    // An admin may not mute another admin or itself; the user may.
    expect(() => store.setMuted(room.id, "lead", "other", true)).toThrow(/Only the user/);
    expect(() => store.setMuted(room.id, "lead", "lead", true)).toThrow(/itself/);
    expect(store.setMuted(room.id, "you", "other", true).muted?.by).toBe("you");
    expect(() => store.setMuted(room.id, "you", "you", true)).toThrow(/用户/);
    // A muted admin loses its admin actions until unmuted; a plain member never had them.
    store.setMuted(room.id, "you", "lead", true);
    expect(() => store.setMuted(room.id, "lead", "bot", true)).toThrow(/muted/);
    store.setMuted(room.id, "you", "lead", false);
    expect(() => store.setMuted(room.id, "bot", "lead", true)).toThrow(/admin/);
    // It survives a restart as it was.
    expect(new RoomStore(dir).get(room.id).seats.find((s) => s.handle === "other")?.muted?.by).toBe("you");
    // A kick drops it from the room and the mute goes with it; brought back, it is not still muted.
    store.setMuted(room.id, "you", "bot", true);
    store.unseat(room.id, "bot", "lead");
    expect(store.roomsOf("t2")).toEqual([]);
    expect(() => store.post(room.id, { from: "bot", text: "x" })).toThrow(/离开/);
    const back = store.seat(room.id, { terminal: "t2", was: was("bot") });
    expect(back.handle).toBe("bot");
    expect(back.muted).toBeUndefined();
  });

  it("gives a resumed session its old seat, name and switch", () => {
    const store = new RoomStore(home());
    const room = store.create({ name: "r" });
    const before = store.seat(room.id, { terminal: "t1", was: was("daemon"), canAdd: true });
    store.setMuted(room.id, "you", "daemon", true);
    const back = store.rebind(room.id, before.handle, "t2", was("daemon"));
    expect(back.handle).toBe("daemon");
    expect(back.face).toEqual(before.face);
    expect(back.canAdd).toBe(true);
    expect(back.muted?.by).toBe("you");
    expect(store.roomsOf("t2")[0]?.seat.handle).toBe("daemon");
    expect(store.roomsOf("t1")).toEqual([]);
    expect(() => store.rebind(room.id, "daemon", "t2", was("daemon"))).not.toThrow();
    expect(() => store.rebind(room.id, "you", "t3", was("you"))).toThrow(/用户/);
  });

  it("addresses a message by its @names, keeps a receipt per seat until it is dealt with, and survives a restart", () => {
    const dir = home();
    let at = 1000;
    const store = new RoomStore(dir, () => at++);
    const room = store.create({ name: "r" });
    store.seat(room.id, { terminal: "t1", was: was("daemon") });
    store.seat(room.id, { terminal: "t2", was: was("ios") });
    const m1 = store.post(room.id, { from: "you", text: "@daemon @nobody @you 接口改完了吗" });
    expect(m1).toMatchObject({ seq: 1, from: "you", to: ["daemon"] });
    const m2 = store.post(room.id, { from: "daemon", text: "改完了 @you，另见附注", to: ["@ios"], replyTo: 1 });
    expect([...m2.to].sort()).toEqual(["ios", "you"]);
    expect(store.post(room.id, { from: "you", text: "@all 停一下" }).to).toEqual(["daemon", "ios"]);
    expect(() => store.post(room.id, { from: "ios", text: "  " })).toThrow(RoomError);
    expect(() => store.post(room.id, { from: "ios", text: "x", replyTo: 9 })).toThrow(/#9/);
    expect(store.post(room.id, { from: "ios", text: "只是记一笔" }).to).toEqual([]);
    expect(store.get(room.id).receipts).toEqual({ 1: { daemon: "sent" }, 2: { ios: "sent" }, 3: { daemon: "sent", ios: "sent" } });
    store.setReceipt(room.id, 1, "daemon", "delivered");
    store.setReceipt(room.id, 3, "ios", null);
    store.setReceipt(room.id, 2, "ios", null);
    expect(store.get(room.id).receipts).toEqual({ 1: { daemon: "delivered" }, 3: { daemon: "sent" } });
    // The user's own words are seen; the two after them are not, and one of those is not for the user.
    expect(store.unread(room.id)).toEqual({ count: 1, forYou: false });
    // Each seat's count at once is what it is one seat at a time.
    const counts = store.unreadCounts(room.id);
    for (const seat of store.get(room.id).seats) expect(counts.get(seat.handle)).toBe(store.unreadOf(room.id, seat.handle).length);
    expect(store.read(room.id, 99).readSeq).toBe(4);
    // A seat that leaves takes what was on its way to it.
    store.unseat(room.id, "daemon");
    expect(store.get(room.id).receipts).toEqual({});
    expect(() => store.post(room.id, { from: "daemon", text: "x" })).toThrow(/离开/);

    const again = new RoomStore(dir);
    expect(again.list().map((r) => r.id)).toEqual([room.id]);
    expect(again.messages(room.id).map((m) => m.seq)).toEqual([1, 2, 3, 4]);
    expect(again.messages(room.id, { after: 2 }).map((m) => m.seq)).toEqual([3, 4]);
    expect(again.messages(room.id, { limit: 1 }).map((m) => m.seq)).toEqual([4]);
    expect(again.post(room.id, { from: "you", text: "继续" }).seq).toBe(5);
    again.remove(room.id);
    expect(new RoomStore(dir).list()).toEqual([]);
  });
});

describe("bringing a seat back and keeping it quiet (§6.2)", () => {
  it("resumes an ended seat under the same name, and refuses one still running", async () => {
    const { call, store, resumed, terminals } = made();
    const t3 = terminals.get("t3")!;
    terminals.set("t3", { ...t3, status: "idle" });   // it sat down while running
    const id = (await call("POST", "/rooms", { name: "r", terminals: ["t1", "t3"] })).body.room.id as string;
    terminals.set("t3", { ...t3, status: "exited" });  // then its program ended
    expect((await call("POST", `/rooms/${id}/seats/daemon/resume`)).status).toBe(409);
    const back = await call("POST", `/rooms/${id}/seats/old/resume`);
    expect(back.status).toBe(201);
    expect(back.body.seat).toMatchObject({ handle: "old", terminal: "t9", state: "idle" });
    expect(store.roomsOf("t9")[0]?.seat.handle).toBe("old");
    // Where it was started (not where the agent has gone since), under its profile and its mode.
    expect(resumed[0]?.body).toMatchObject({ harness: "claude-code", cwd: "/w", agentSessionId: "sess-1", profile: "p" });
  });

  it("keeps the session as it goes on: the model chosen before Claude Code fell back on its own, how it asks now (user #2273)", () => {
    // Fallen back from fable, and moved to auto with ⇧Tab after starting as asking each time.
    const fell = terminal("t1", "daemon", { model: "fable", modelNow: "sonnet", modelBeforeFallback: "fable", mode: "manual", modeNow: "auto" });
    expect(sessionOf(fell)).toMatchObject({ id: "sess-1", model: "fable", mode: "auto" });
    // Chosen with /model since: that one; one narrower than auto asks each time; bypass stays bypass.
    expect(sessionOf(terminal("t1", "daemon", { model: "fable", modelNow: "opus", modelBeforeFallback: null, mode: "auto", modeNow: "acceptEdits" }))).toMatchObject({ model: "opus", mode: "manual" });
    expect(sessionOf(terminal("t1", "daemon", { mode: "manual", modeNow: "bypassPermissions" }))).toMatchObject({ model: "fable", mode: "bypass" });
    // Nothing said yet: as it started.
    expect(sessionOf(terminal("t1", "daemon", { mode: "auto" }))).toMatchObject({ model: "fable", mode: "auto" });
  });

  it("resumes a seat whose terminal's record is gone (the service started again) from what the seat kept", async () => {
    const { call, store, resumed, terminals } = made();
    terminals.set("t3", { ...terminals.get("t3")!, status: "idle" });
    const id = (await call("POST", "/rooms", { name: "r", terminals: ["t3"] })).body.room.id as string;
    terminals.delete("t3");
    // Nothing kept: it says so, and what to do.
    expect(await call("POST", `/rooms/${id}/seats/old/resume`)).toMatchObject({ status: 409, body: { error: expect.stringContaining("重新拉进来") } });
    store.note(id, "old", { id: "sess-7", cwd: "/start/old", mode: "bypass", profile: "work" });
    const back = await call("POST", `/rooms/${id}/seats/old/resume`);
    expect(back.status).toBe(201);
    expect(back.body.seat).toMatchObject({ handle: "old", terminal: "t9" });
    expect(resumed[0]?.body).toEqual({ harness: "claude-code", cwd: "/start/old", agentSessionId: "sess-7", profile: "work", mode: "bypass" });
  });

  it("mutes and unmutes from a card, and says who did it", async () => {
    const { call, store } = made();
    const id = (await call("POST", "/rooms", { name: "r", terminals: ["t1", "t2"] })).body.room.id as string;
    const on = await call("PATCH", `/rooms/${id}/seats/daemon`, { muted: true });
    expect(on.status).toBe(200);
    expect(on.body.seat).toMatchObject({ handle: "daemon", muted: true, mutedBy: "you" });
    expect(() => store.post(id, { from: "daemon", text: "x" })).toThrow(/muted/);
    const off = await call("PATCH", `/rooms/${id}/seats/daemon`, { muted: false });
    expect(off.body.seat).toMatchObject({ muted: false, mutedBy: null });
    expect((await call("PATCH", `/rooms/${id}/seats/daemon`, {})).status).toBe(400);
  });

  it("shows a room's end and takes it off for the user (user #252)", async () => {
    const { call, store } = made();
    const id = (await call("POST", "/rooms", { name: "r", terminals: ["t1"] })).body.room.id as string;
    const at = Date.now() + 2 * 3_600_000;
    expect((await call("PATCH", `/rooms/${id}`, { endsAt: Date.now() + 60_000 })).status).toBe(400);
    expect((await call("PATCH", `/rooms/${id}`, { endsAt: at })).body.room).toMatchObject({ endsAt: at });
    expect((await call("GET", "/rooms")).body.rooms.find((r: { id: string }) => r.id === id)).toMatchObject({ endsAt: at });
    expect((await call("GET", `/rooms/${id}`)).body.room).toMatchObject({ endsAt: at });
    const off = await call("PATCH", `/rooms/${id}`, { endsAt: null });
    expect(off.body.room.endsAt).toBeUndefined();
    expect(store.get(id).endsAt).toBeUndefined();
    // Kept across a restart of the store: read back as written.
    store.update(id, { endsAt: at });
    expect(store.list().find((r) => r.id === id)?.endsAt).toBe(at);
  });
});

function terminal(id: string, name: string, over: Partial<TerminalInfo> = {}): TerminalInfo {
  return { id, harness: "claude-code", cwd: "/w", workdir: `/w/${name}`, model: "fable", modelNow: null, modeNow: null, mode: "default", name, status: "idle", notices: [], agentSessionId: "sess-1", profile: { id: "p", name: "Work", color: "teal" }, ...over } as unknown as TerminalInfo;
}

function made() {
  const terminals = new Map<string, TerminalInfo>([["t1", terminal("t1", "daemon")], ["t2", terminal("t2", "Mac App", { status: "working", modelNow: "opus" })], ["t3", terminal("t3", "old", { status: "exited" })]]);
  const store = new RoomStore(home());
  const changed: string[] = [];
  const resumed: { terminal: string; body: unknown }[] = [];
  const callLocal = async (method: string, path: string, body?: unknown) => {
    if (method === "GET" && path.startsWith("/terminals/")) {
      const t = terminals.get(path.slice("/terminals/".length));
      return t ? { status: 200, body: { terminal: t } } : { status: 404, body: { error: "not found" } };
    }
    if (method === "POST" && path === "/terminals/resume") {
      const id = "t9";
      terminals.set(id, terminal(id, "old", { status: "idle", agentSessionId: (body as { agentSessionId?: string } | undefined)?.agentSessionId ?? "sess-1" }));
      resumed.push({ terminal: id, body });
      return { status: 201, body: { terminal: terminals.get(id) } };
    }
    return { status: 404, body: { error: "no such route" } };
  };
  const app = new Hono();
  mountRooms(app, { rooms: store, roomsChanged: (id: string) => { changed.push(id); }, callLocal, terminals: { host: { get: (id: string) => terminals.get(id) ?? null } } } as unknown as ApiDeps);
  const call = async (method: string, path: string, body?: unknown, headers: Record<string, string> = {}) => {
    const res = await app.request(path, { method, headers: { ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers }, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
    return { status: res.status, etag: res.headers.get("etag"), body: res.status === 304 ? null : await res.json() as any };
  };
  return { call, terminals, store, changed, resumed };
}

describe("sessions talking among themselves", () => {
  it("are not told to the user however many rounds go by (user #575)", async () => {
    const { call, store } = made();
    const id = (await call("POST", "/rooms", { name: "r", terminals: ["t1", "t2"] })).body.room.id as string;
    await call("PATCH", `/rooms/${id}`, { roundsLimit: 3 });
    for (const n of [1, 2, 3, 4]) store.post(id, { from: n % 2 ? "daemon" : "mac-app", text: `@${n % 2 ? "mac-app" : "daemon"} ${n}` });
    expect((await call("GET", `/rooms/${id}`)).body.room).toMatchObject({ rounds: null, roundsLimit: 3 });
    expect((await call("GET", "/rooms")).body.rooms[0].rounds).toBeNull();
    expect((await call("GET", "/rooms/attention")).body.items.filter((i: { kind: string }) => i.kind === "rounds")).toEqual([]);
    expect((await call("POST", `/rooms/${id}/rounds/ok`)).status).toBe(200);
  });
});

describe("the user's message sent again (lead #2490)", () => {
  it("is the one already said when it comes with the same Idempotency-Key: not a second, nobody woken again", async () => {
    const { call, store, changed } = made();
    const id = (await call("POST", "/rooms", { name: "r", terminals: ["t1"] })).body.room.id as string;
    const other = (await call("POST", "/rooms", { name: "o" })).body.room.id as string;
    changed.length = 0;
    const key = { "idempotency-key": "phone-0001_abcd" };
    const first = await call("POST", `/rooms/${id}/messages`, { text: "@daemon 先看接口" }, key);
    expect(first.status).toBe(201);
    expect(first.body.message).toMatchObject({ seq: 1, cid: "phone-0001_abcd", to: ["daemon"] });
    // Its answer lost on the way: the phone sends it again.
    const again = await call("POST", `/rooms/${id}/messages`, { text: "@daemon 先看接口" }, key);
    expect(again.status).toBe(200);
    expect(again.body).toMatchObject({ message: { seq: 1, cid: "phone-0001_abcd" }, receipts: { daemon: "sent" }, repeated: true });
    expect((await call("GET", `/rooms/${id}`)).body.messages).toHaveLength(1);
    expect(changed).toEqual([id]);
    // Another room's number is that room's.
    expect((await call("POST", `/rooms/${other}/messages`, { text: "另一个群" }, key)).status).toBe(201);
    // Without one, as before: each its own.
    const plain = await call("POST", `/rooms/${id}/messages`, { text: "再说一句" });
    expect(plain.status).toBe(201);
    expect(plain.body.message.seq).toBe(2);
    expect(plain.body.message.cid).toBeUndefined();
    expect((await call("POST", `/rooms/${id}/messages`, { text: "x" }, { "idempotency-key": "short" })).status).toBe(400);
    expect((await call("POST", `/rooms/${id}/messages`, { text: "x" }, { "idempotency-key": "has space in it" })).status).toBe(400);
    // Deleted since: sent again it stays deleted, not said a second time.
    store.deleteMessage(id, 1);
    const late = await call("POST", `/rooms/${id}/messages`, { text: "@daemon 先看接口" }, key);
    expect(late.status).toBe(200);
    expect(late.body.message).toMatchObject({ seq: 1, deleted: { by: "you" } });
    expect(store.messages(id)).toHaveLength(2);
  });

  it("is known by its number after the service starts again, and only the user's", () => {
    const dir = home();
    const store = new RoomStore(dir);
    const id = store.create({ name: "r" }).id;
    store.seat(id, { terminal: "t1", was: was("lead") });
    store.post(id, { from: "you", text: "一句", cid: "mac-0001-abcd" });
    store.post(id, { from: "lead", text: "收到", cid: "mac-0002-abcd" });
    expect(new RoomStore(dir).sentAs(id, "mac-0001-abcd")).toMatchObject({ seq: 1, text: "一句", cid: "mac-0001-abcd" });
    expect(new RoomStore(dir).sentAs(id, "mac-0002-abcd")).toBeNull();
    expect(new RoomStore(dir).sentAs(id, "mac-0003-abcd")).toBeNull();
    // A member's with the same number before it does not hide the user's (review #2505).
    store.post(id, { from: "you", text: "同号", cid: "mac-0002-abcd" });
    expect(new RoomStore(dir).sentAs(id, "mac-0002-abcd")).toMatchObject({ seq: 3, from: "you", text: "同号" });
  });

  it("is not kept when its room could not be: sent again it is said then, to those it is for (review #2507)", () => {
    const dir = home();
    const store = new RoomStore(dir);
    const id = store.create({ name: "r" }).id;
    store.seat(id, { terminal: "t1", was: was("lead") });
    const db = (store as unknown as { db: { putRoom: (id: string, state: string) => void } }).db;
    const put = db.putRoom.bind(db);
    db.putRoom = () => { throw new Error("disk full"); };
    expect(() => store.post(id, { from: "you", text: "@lead 一句", cid: "mac-0009-abcd" })).toThrow(/disk full/);
    db.putRoom = put;
    // Neither here nor after a start again: not said, so not taken for said.
    expect(store.sentAs(id, "mac-0009-abcd")).toBeNull();
    expect(store.get(id).lastSeq).toBe(0);
    expect(store.get(id).stats.you?.posts ?? 0).toBe(0);
    const again = new RoomStore(dir);
    expect(again.sentAs(id, "mac-0009-abcd")).toBeNull();
    expect(again.post(id, { from: "you", text: "@lead 一句", cid: "mac-0009-abcd" }).seq).toBe(1);
    expect(again.get(id).receipts[1]).toEqual({ lead: "sent" });
    expect(again.get(id).stats.you?.posts).toBe(1);
  });

  it("is in the room's log once, also where the log was not there (review #2513)", () => {
    const store = new RoomStore(home());
    const id = store.create({ name: "r" }).id;
    store.post(id, { from: "you", text: "第一句" });
    const log = join(store.recordDir(id), "log.md");
    rmSync(log);
    store.post(id, { from: "you", text: "第二句" });
    const text = readFileSync(log, "utf8");
    expect(text.match(/## #1 /g)).toHaveLength(1);
    expect(text.match(/## #2 /g)).toHaveLength(1);
    store.post(id, { from: "you", text: "第三句" });
    expect(readFileSync(log, "utf8").match(/## #3 /g)).toHaveLength(1);
  });
});

describe("rooms for the screens", () => {
  it("says a terminal's state in the room's words", () => {
    expect(seatState(null)).toBe("exited");
    expect(seatState(terminal("a", "a", { status: "working" }))).toBe("busy");
    expect(seatState(terminal("a", "a", { status: "waiting" }))).toBe("waiting");
    expect(seatState(terminal("a", "a", { status: "working", notices: [{ id: "trouble", text: "Retrying in 4s", at: 1 }] }))).toBe("reconnecting");
    expect(seatState(terminal("a", "a", { status: "exited", notices: [{ id: "trouble", text: "x", at: 1 }] }))).toBe("exited");
  });

  it("makes a room with the sessions named, shows each seat as its terminal is now, and takes the user's words", async () => {
    const { call, terminals, changed } = made();
    const created = await call("POST", "/rooms", { name: "登录", topic: "先定接口", terminals: ["t1", "t2", "t3", "nope"] });
    expect(created.status).toBe(201);
    expect(created.body.problems).toHaveLength(2);
    const id = created.body.room.id as string;
    expect(created.body.seats.map((s: any) => [s.handle, s.state])).toEqual([["you", null], ["daemon", "idle"], ["mac-app", "busy"]]);
    expect(created.body.seats[2].card).toEqual({ agent: "claude-code", name: "Mac App", cwd: "/w/Mac App", model: "opus", profile: "Work", profileId: "p", color: "teal", mode: "default", node: null });

    const said = await call("POST", `/rooms/${id}/messages`, { text: "@mac-app 模型要加 expiresAt" });
    expect(said.status).toBe(201);
    expect(said.body).toMatchObject({ message: { seq: 1, to: ["mac-app"] }, receipts: { "mac-app": "sent" } });
    expect(changed).toEqual([id]);

    const first = await call("GET", `/rooms/${id}`);
    expect(first.body.messages).toHaveLength(1);
    expect(first.body.receipts).toEqual({ 1: { "mac-app": "sent" } });
    // Unchanged: not sent again.
    expect((await call("GET", `/rooms/${id}`, undefined, { "if-none-match": first.etag! })).status).toBe(304);
    expect((await call("GET", `/rooms/${id}?after=1`)).body.messages).toEqual([]);

    // Its terminal gone, a seat shows as it was, ended.
    terminals.delete("t2");
    const later = await call("GET", `/rooms/${id}`);
    expect(later.body.seats[2]).toMatchObject({ handle: "mac-app", state: "exited", card: { name: "Mac App", model: "opus", mode: null } });

    const list = await call("GET", "/rooms");
    expect(list.body.rooms).toMatchObject([{ id, name: "登录", members: 3, unread: 0, forYou: false, last: { seq: 1, from: "you" } }]);
  });

  it("seats, switches, pauses, and refuses what a room can not have", async () => {
    const { call, store } = made();
    const id = (await call("POST", "/rooms", { name: "r" })).body.room.id as string;
    expect((await call("POST", "/rooms", { name: "   " })).status).toBe(400);
    expect((await call("POST", `/rooms/${id}/seats`, { terminal: "t3" })).status).toBe(409);
    expect((await call("POST", `/rooms/${id}/seats`, { terminal: "gone" })).status).toBe(404);
    expect((await call("POST", `/rooms/${id}/seats`, { terminal: "t1", canAdd: true })).body.seat).toMatchObject({ handle: "daemon", canAdd: true });
    expect((await call("POST", `/rooms/${id}/seats`, { terminal: "t1" })).status).toBe(409);
    expect((await call("PATCH", `/rooms/${id}/seats/daemon`, { canAdd: false })).body.seat.canAdd).toBe(false);
    expect((await call("PATCH", `/rooms/${id}/seats/you`, { canAdd: false })).status).toBe(400);
    store.seat(id, { terminal: "t2", was: was("helper"), by: "daemon", byAgent: true, starter: "t1" });
    expect((await call("PATCH", `/rooms/${id}/seats/helper`, { canAdd: true })).body.seat).toMatchObject({ handle: "helper", byAgent: true, canAdd: true });
    expect((await call("PATCH", `/rooms/${id}/seats/helper`, { canAdd: false })).body.seat).toMatchObject({ handle: "helper", byAgent: true, canAdd: false });
    expect((await call("PATCH", `/rooms/${id}`, { paused: true, topic: "新的" })).body.room).toMatchObject({ paused: true, topic: "新的" });
    expect((await call("POST", `/rooms/${id}/messages`, { text: "" })).status).toBe(400);
    expect((await call("POST", `/rooms/${id}/messages`, { text: "x", from: "daemon" })).status).toBe(400);
    expect((await call("POST", `/rooms/${id}/read`, { seq: 5 })).body).toEqual({ readSeq: 0 });
    expect((await call("DELETE", `/rooms/${id}/seats/daemon`)).status).toBe(200);
    expect((await call("GET", `/rooms/${id}`)).body.seats[1]).toMatchObject({ handle: "daemon" });
    expect((await call("GET", `/rooms/${id}`)).body.seats[1].left).not.toBeNull();
    expect((await call("DELETE", `/rooms/${id}`)).status).toBe(200);
    expect((await call("GET", `/rooms/${id}`)).status).toBe(404);
  });

  it("logs when persisting a seat member migration fails instead of swallowing it (review #4773)", () => {
    const dir = home();
    try {
      const seed = new RoomStore(dir);
      const made = seed.create({ name: "old" });
      const db = new RoomDb(join(dir, "rooms.db"));
      const raw = JSON.parse(db.rooms()[0]!) as { seats: Record<string, unknown>[] };
      for (const s of raw.seats) delete s.member;
      db.putRoom(made.id, JSON.stringify(raw));
      db.close();
      const putSpy = vi.spyOn(RoomDb.prototype, "putRoom").mockImplementationOnce(() => { throw new Error("disk full"); });
      const errSpy = vi.spyOn(console, "error").mockImplementation(() => undefined);
      try {
        const store = new RoomStore(dir);
        const room = store.get(made.id);
        expect(room.seats[0]?.member).toBeTruthy();
        expect(errSpy).toHaveBeenCalledWith(expect.stringContaining(`failed to persist member migration for room ${made.id}: disk full`));
      } finally {
        putSpy.mockRestore();
        errSpy.mockRestore();
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

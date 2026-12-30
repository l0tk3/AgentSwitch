/** How a room's messages reach the sessions they are for, and what a session can do in a room (docs/chatroom-v0.md
 *  §3, §5, §6): the envelope, the two moments a message is given, receipts as they go, and the Kit's tools. */

import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { mountRooms } from "../src/api/rooms.js";
import type { ApiDeps } from "../src/api/shared.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { RoomKit } from "../src/rooms/kit.js";
import { endRooms, lifetimeOf } from "../src/rooms/lifetime.js";
import type { SeatLive, SeatState } from "../src/rooms/state.js";
import { RoomStore } from "../src/rooms/store.js";

function made(push?: (terminal: string, text: string) => Promise<boolean>) {
  const states = new Map<string, SeatState>([["t1", "idle"], ["t2", "busy"], ["t3", "idle"]]);
  const names: Record<string, string> = { t1: "daemon", t2: "mac-app", t3: "ios" };
  const seat = (terminal: string): SeatLive | null => {
    const state = states.get(terminal);
    return state ? { state, card: { agent: "claude-code", name: names[terminal]!, cwd: `/Users/x/proj/${names[terminal]}`, model: "Fable 5.2", profile: "Work", mode: "acceptEdits", node: null } } : null;
  };
  const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-roomd-")), () => new Date(2026, 10, 23, 20, 41).getTime());
  const delivery = new RoomDelivery({ store, seat, home: "/Users/x", ...(push ? { push } : {}) });
  const kit = new RoomKit({ store, seat, delivery });
  const room = store.create({ name: "重构登录模块", topic: "接口先定" });
  for (const t of ["t1", "t2", "t3"]) store.seat(room.id, { terminal: t, was: seat(t)!.card });
  const receipts = () => store.get(room.id).receipts;
  return { store, delivery, kit, room, states, receipts };
}

describe("戳一下: a message given now (user #236)", () => {
  it("types what waits for a busy member into its terminal now, and says why when it can not", async () => {
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-poke-")));
    const states = new Map<string, SeatState>([["t1", "busy"], ["t2", "busy"]]);
    const seat = (terminal: string): SeatLive | null => (states.has(terminal) ? { state: states.get(terminal)!, card: { agent: "claude-code", name: terminal === "t1" ? "api" : "ui", cwd: "/w", model: null, profile: null, mode: "default", node: null } } : null);
    const poked: [string, string][] = [];
    const delivery = new RoomDelivery({ store, seat, poke: async (terminal, text) => (terminal === "t2" ? { given: false, why: "它在等你回答或批准，先处理那个" } : (poked.push([terminal, text]), { given: true })) });
    const room = store.create({ name: "r" });
    for (const t of ["t1", "t2"]) store.seat(room.id, { terminal: t, was: seat(t)!.card });
    store.post(room.id, { from: "you", text: "@api @ui 先停一下" });
    delivery.look();
    expect(store.get(room.id).receipts).toEqual({ 1: { api: "queued", ui: "queued" } });
    expect(await delivery.poke(room.id, "api")).toEqual({ given: true });
    expect(poked[0]![1].startsWith("[Room r · #1]")).toBe(true);
    expect(await delivery.poke(room.id, "ui")).toEqual({ given: false, why: "它在等你回答或批准，先处理那个" });
    expect(store.get(room.id).receipts).toEqual({ 1: { api: "delivered", ui: "queued" } });
    expect(await delivery.poke(room.id, "api")).toMatchObject({ given: false });
    // Over the API: everyone something waits for, or one.
    const app = new Hono();
    mountRooms(app, { rooms: store, roomDelivery: delivery } as unknown as ApiDeps);
    const res = await app.request(`/rooms/${room.id}/poke`, { method: "POST", headers: { "content-type": "application/json" }, body: "{}" });
    expect(await res.json()).toEqual({ results: [{ handle: "ui", given: false, why: "它在等你回答或批准，先处理那个" }] });
  });

  it("sends poke: true to a busy ACP waiter and refuses a waiting waiter without waking it (#6883)", async () => {
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-poke-waiter-")));
    const states = new Map<string, SeatState>([["t1", "busy"], ["t2", "waiting"]]);
    const seat = (terminal: string): SeatLive | null => (states.has(terminal) ? { state: states.get(terminal)!, card: { agent: "agy", name: terminal === "t1" ? "dev" : "ops", cwd: "/w", model: null, profile: null, mode: "default", node: null } } : null);
    const delivery = new RoomDelivery({ store, seat });
    const room = store.create({ name: "r" });
    for (const t of ["t1", "t2"]) store.seat(room.id, { terminal: t, was: seat(t)!.card });
    const ac = new AbortController();
    const wait1 = delivery.wait("t1", ac.signal);
    const wait2 = delivery.wait("t2", ac.signal);
    let wait2Resolved = false;
    void wait2.then(() => { wait2Resolved = true; });
    store.post(room.id, { from: "you", text: "@dev @ops 立刻看下" });
    delivery.look();
    // Waiting seat must be refused BEFORE waking its waiter
    expect(await delivery.poke(room.id, "ops")).toEqual({ given: false, why: "它在等你回答或批准，先处理那个" });
    await new Promise((r) => setTimeout(r, 10));
    expect(wait2Resolved).toBe(false);
    // Busy ACP seat receives poke: true so acpDriver cancels the running turn before submitting
    expect(await delivery.poke(room.id, "dev")).toEqual({ given: true });
    const ans1 = await wait1;
    expect(ans1).toMatchObject({ poke: true });
    expect("text" in ans1 && ans1.text).toContain("立刻看下");
    ac.abort();
  });

  it("refuses ACP poke without falling back to PTY host.poke when waiter is absent (#7055)", async () => {
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-poke-acp-nowaiter-")));
    const seat = (terminal: string): SeatLive | null => (terminal === "t1"
      ? { state: "busy", acp: true, card: { agent: "agy", name: "dev", cwd: "/w", model: null, profile: null, mode: "default", node: null } }
      : null);
    let hostPokeCalls = 0;
    const delivery = new RoomDelivery({ store, seat, poke: async () => { hostPokeCalls++; return { given: true }; } });
    const room = store.create({ name: "r" });
    store.seat(room.id, { terminal: "t1", was: seat("t1")!.card });
    store.post(room.id, { from: "you", text: "@dev 请看下" });
    delivery.look();
    // No active waiter registered (e.g. between long-poll rounds or disconnected): must refuse and keep message pending
    const res = await delivery.poke(room.id, "dev");
    expect(res.given).toBe(false);
    expect(hostPokeCalls).toBe(0);
    expect(store.get(room.id).receipts[1]?.dev).toBe("queued");

    // Cross-node pokeWaiter also refuses when waiter is absent, and delivers with poke: true once waiter returns (#7058)
    expect(delivery.pokeWaiter("t1", "[Remote] urgent")).toBe(false);
    const ac = new AbortController();
    const wait = delivery.wait("t1", ac.signal);
    expect(delivery.pokeWaiter("t1", "[Remote] urgent")).toBe(true);
    expect(await wait).toEqual({ text: "[Remote] urgent", poke: true });
    ac.abort();
  });

  it("refuses idle ACP auto-delivery and remote wakeWaiter when waiter is absent or busy, delivering once waiter reconnects (#7067)", async () => {
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-acp-idle-nowaiter-")));
    let state: SeatState = "idle";
    const seat = (terminal: string): SeatLive | null => (terminal === "t1"
      ? { state, acp: true, card: { agent: "agy", name: "dev", cwd: "/w", model: null, profile: null, mode: "default", node: null } }
      : null);
    let pushCalls = 0;
    const delivery = new RoomDelivery({ store, seat, push: async () => { pushCalls++; return true; } });
    const room = store.create({ name: "r" });
    store.seat(room.id, { terminal: "t1", was: seat("t1")!.card });
    store.post(room.id, { from: "you", text: "@dev 请看下" });
    // Idle ACP with no waiter must NOT fall back to PTY push; receipt stays undelivered
    delivery.look();
    await new Promise((r) => setTimeout(r, 20));
    expect(pushCalls).toBe(0);
    expect(store.get(room.id).receipts[1]?.dev).toBe("sent");
    // Remote wakeWaiter refuses when waiter is absent or when seat is busy
    expect(delivery.wakeWaiter("t1", "[Remote] wake")).toBe(false);
    state = "busy";
    const acBusy = new AbortController();
    const busyWait = delivery.wait("t1", acBusy.signal);
    expect(delivery.wakeWaiter("t1", "[Remote] wake")).toBe(false);
    acBusy.abort();
    await busyWait;
    // Once idle and waiter reconnects, both local auto-delivery and remote wakeWaiter deliver via waiter without PTY
    state = "idle";
    const ac1 = new AbortController();
    const w1 = delivery.wait("t1", ac1.signal);
    const ans1 = await w1;
    expect("text" in ans1 && ans1.text).toContain("请看下");
    expect("poke" in ans1).toBe(false);
    expect("handoff" in ans1 && typeof ans1.handoff === "string").toBe(true);
    expect(pushCalls).toBe(0);
    // Receipt stays queued until AcpTurnStart confirms the handoff (#7069, #7070)
    expect(store.get(room.id).receipts[1]?.dev).toBe("queued");
    delivery.beginHandoff("t1", ("handoff" in ans1 ? ans1.handoff : undefined)!);
    expect(store.get(room.id).receipts[1]?.dev).toBe("delivered");
    const ac2 = new AbortController();
    const w2 = delivery.wait("t1", ac2.signal);
    expect(delivery.wakeWaiter("t1", "[Remote] wake")).toBe(true);
    expect(await w2).toEqual({ text: "[Remote] wake" });
    ac1.abort();
    ac2.abort();
  });
});

describe("giving a room's messages to sessions", () => {
  it("hands a busy session its messages when its turn ends, in an envelope that says who and to whom", () => {
    const { store, delivery, room, receipts } = made();
    store.post(room.id, { from: "you", text: "@mac-app 先别动接口" });
    store.post(room.id, { from: "daemon", text: "接口我改完了，/login 的返回多了一个 expiresAt 字段。", to: ["mac-app", "ios"], replyTo: 1 });
    delivery.look();
    expect(receipts()).toEqual({ 1: { "mac-app": "queued" }, 2: { "mac-app": "queued", ios: "sent" } });
    const text = delivery.atTurnEnd("t2")!;
    // The newest whole; the earlier one in a line, and the room to be read for the rest.
    expect(text.startsWith("[Room 重构登录模块 · #2]\nFrom: @daemon (Claude Code · Fable 5.2 · ~/proj/daemon)\nTo: @mac-app (you), @ios\nReply to: #1\n20:41\n\n接口我改完了")).toBe(true);
    expect(text).toContain("Also for you, earlier, not shown whole (1):\n  #1 from @you: @mac-app 先别动接口");
    expect(text).not.toContain("[Room 重构登录模块 · #1]");
    expect(text).toContain("From @you is the user; others are colleagues");
    expect(text).not.toContain("AgentSwitch");
    expect(text).toContain("room_read");
    expect(receipts()).toEqual({ 1: { "mac-app": "delivered" }, 2: { "mac-app": "delivered", ios: "sent" } });
    // The turn it went on with ends: those are dealt with, and nothing more waits.
    expect(delivery.atTurnEnd("t2")).toBeNull();
    expect(receipts()).toEqual({ 2: { ios: "sent" } });
  });

  it("wakes a resting session through the program it left waiting, one per terminal", async () => {
    const { store, delivery, room, receipts } = made();
    const first = delivery.wait("t1");
    const second = delivery.wait("t1");
    expect(await first).toEqual({ stop: true });
    expect(delivery.canWake("t1")).toBe(true);
    store.post(room.id, { from: "you", text: "@daemon 看一下 #1" });
    delivery.look();
    const woke = await second;
    expect("text" in woke && woke.text).toContain("@daemon 看一下 #1");
    expect(receipts()).toEqual({ 1: { daemon: "delivered" } });
    // Mail that came before it waited is there when it starts to.
    store.post(room.id, { from: "you", text: "@ios 你也是" });
    expect(await delivery.wait("t3")).toMatchObject({ text: expect.stringContaining("@ios 你也是") });
  });

  it("gives nothing in a paused room, nothing to a session that waits for the user, and says when a session is over", async () => {
    const { store, delivery, room, states, receipts } = made();
    store.update(room.id, { paused: true });
    store.post(room.id, { from: "you", text: "@all 停一下" });
    delivery.look();
    expect(delivery.atTurnEnd("t2")).toBeNull();
    expect(receipts()).toEqual({ 1: { daemon: "sent", "mac-app": "sent", ios: "sent" } });
    store.update(room.id, { paused: false });
    states.set("t1", "waiting"); states.set("t3", "exited");
    delivery.look();
    expect(receipts()).toEqual({ 1: { daemon: "queued", "mac-app": "queued", ios: "ended" } });
    states.delete("t2");
    delivery.look();
    expect(receipts()[1]).toMatchObject({ "mac-app": "ended" });
  });

  it("tells a member once, after ten things said with the default name or avatar, that it may choose its own (user #417, #581)", async () => {
    const pushed: string[] = [];
    const { store, delivery, room } = made(async (terminal, text) => { if (terminal === "t3") pushed.push(text); return true; });
    const ask = async () => { store.post(room.id, { from: "you", text: "@ios 继续" }); delivery.look(); await new Promise((r) => setTimeout(r, 0)); };
    for (let i = 0; i < 9; i++) store.post(room.id, { from: "ios", text: `第 ${i} 句` });
    await ask();
    expect(pushed.at(-1)).not.toContain("Tip (once)");
    store.post(room.id, { from: "ios", text: "第十句" });
    await ask();
    expect(pushed.at(-1)).toContain("your @name and avatar here are still the defaults");
    expect(store.get(room.id).stats.ios).toMatchObject({ posts: 10, tips: 1 });
    await ask();
    expect(pushed.at(-1)).not.toContain("Tip (once)");
    // One that chose its picture is told only of its name.
    store.setAvatar("t1", { classic: { kind: "emoji", emoji: "🦊", bg: 1 } });
    for (let i = 0; i < 12; i++) store.post(room.id, { from: "daemon", text: `第 ${i} 句` });
    const mine: string[] = [];
    const d2 = new RoomDelivery({ store, seat: () => ({ state: "idle", card: { agent: "claude-code", name: "daemon", cwd: "/w", model: "m", profile: "p", mode: "default", node: null } }), home: "/Users/x", push: async (_t, text) => { mine.push(text); return true; } });
    store.post(room.id, { from: "you", text: "@daemon 继续" });
    d2.look();
    await new Promise((r) => setTimeout(r, 0));
    expect(mine.join("")).toContain("your @name here is still the default");
    expect(mine.join("")).not.toContain("avatar");
  });

  it("uses the other way in for an agent that leaves no program waiting", async () => {
    const pushed: string[] = [];
    const { store, delivery, room, receipts } = made(async (terminal, text) => { pushed.push(`${terminal}: ${text.split("\n")[0]}`); return terminal === "t3"; });
    store.post(room.id, { from: "you", text: "@daemon @ios 开始吧" });
    delivery.look();
    await new Promise((r) => setTimeout(r, 0));
    expect(pushed.sort()).toEqual(["t1: [Room 重构登录模块 · #1]", "t3: [Room 重构登录模块 · #1]"]);
    expect(receipts()).toEqual({ 1: { daemon: "sent", ios: "delivered" } });
    // An agent that takes nothing at the end of its turn is only told: what it was given is dealt with.
    expect(delivery.atTurnEnd("t3", false)).toBeNull();
    expect(receipts()).toEqual({ 1: { daemon: "sent" } });
  });
});

describe("the Chatroom Kit", () => {
  it("is there only while the session sits in a room", async () => {
    const { kit, store, room } = made();
    expect(kit.tools("t1").map((t) => t.name)).toEqual(["room_post", "room_read", "room_topics", "room_info", "room_update"]);
    expect(kit.tools("t9")).toEqual([]);
    expect((await kit.call("t9", "room_post", { text: "hi" }))).toMatchObject({ isError: true, text: expect.stringContaining("sits in no Chat Room") });
    const before = kit.version("t1");
    store.unseat(room.id, "daemon");
    expect(kit.version("t1")).not.toBe(before);
    expect(kit.tools("t1")).toEqual([]);
  });

  it("posts as the calling session, tells it what each addressee's state means, and reads the room", async () => {
    const { kit, store, room, receipts } = made();
    const sent = (await kit.call("t1", "room_post", { text: "接口改完了 @mac-app，@you 请看", to: ["ios", "nobody"], reply_to: undefined }));
    expect(sent.isError).toBeUndefined();
    expect(sent.text).toContain("#1 sent in \"重构登录模块\"");
    expect(sent.text).toContain("@mac-app: busy: it gets the message when its current turn ends");
    expect(sent.text).toContain("@ios: idle: it gets the message now");
    expect(sent.text).toContain("@you: the user sees it in the room");
    expect(store.messages(room.id)[0]).toMatchObject({ from: "daemon", to: ["you", "mac-app", "ios"] });
    expect(receipts()).toEqual({ 1: { "mac-app": "queued", ios: "sent" } });
    expect((await kit.call("t1", "room_post", { text: "记一笔" })).text).toContain("addressed to nobody");
    expect((await kit.call("t2", "room_post", { text: "@all hi" })).text).toContain("addressed to nobody");
    expect((await kit.call("t1", "room_nope", {}))).toMatchObject({ isError: true });

    const read = (await kit.call("t2", "room_read", { from: "@daemon", limit: 5 })).text;
    expect(read).toContain("2 of 2 messages from @daemon");
    expect(read).toContain("#1 11-23 20:41 @daemon → @you @mac-app @ios: 接口改完了");
    expect((await kit.call("t2", "room_read", { search: "一笔", after: 1 })).text).toContain('1 of 1 message containing "一笔", after #1');
    expect((await kit.call("t2", "room_read", { seq: 1 })).text).toContain("#1 11-23 20:41 @daemon → @you @mac-app @ios\n接口改完了");

    const members = (await kit.call("t2", "room_members", {})).text;
    expect(members).toContain("4 members");
    expect(members).toContain("@mac-app (you) — Claude Code · Fable 5.2 · /Users/x/proj/mac-app · mode acceptEdits");
    expect(members).toContain("@you — the user");
  });

  it("keeps the room's pinned notes, one text any member replaces, and carries a message's files in its envelope", async () => {
    const { kit, store, delivery, room } = made();
    expect((await kit.call("t1", "room_notes", {})).text).toContain("no pinned notes yet");
    expect((await kit.call("t1", "room_notes", { text: "接口：/login 返回 expiresAt（毫秒）\n" })).text).toContain("are now your text");
    expect(store.get(room.id).notes).toMatchObject({ text: "接口：/login 返回 expiresAt（毫秒）", by: "daemon" });
    expect((await kit.call("t2", "room_notes", {})).text).toContain("last written by @daemon");
    expect((await kit.call("t2", "room_notes", { text: "" })).text).toContain("now empty");
    expect(store.get(room.id).notes).toBeNull();
    expect((await kit.call("t1", "room_post", { text: "@ios 看这个", files: ["/w/api.md", "/w/api.md"] })).isError).toBeUndefined();
    expect(await kit.call("t1", "room_post", { text: "@ios x", files: ["relative.md"] })).toMatchObject({ isError: true });
    expect(store.messages(room.id)[0]!.files).toEqual(["/w/api.md"]);
    expect(delivery.atTurnEnd("t3")).toContain("20:41\nFiles: /w/api.md\n\n@ios 看这个");
  });

  it("gives what the user says naming nobody to the room's admins; with no admin it calls nobody (user #363)", () => {
    const { store, room } = made();
    expect(store.post(room.id, { from: "you", text: "大家看一下" }).to).toEqual([]);
    store.setCanAdd(room.id, "mac-app", true);
    expect(store.post(room.id, { from: "you", text: "大家看一下" }).to).toEqual(["mac-app"]);
    expect(store.post(room.id, { from: "you", text: "@ios 你看" }).to).toEqual(["ios"]);
    expect(store.post(room.id, { from: "daemon", text: "记一笔" }).to).toEqual([]);
  });

  it("asks which room when the session sits in several, and takes that room by its name or id", async () => {
    const { kit, store } = made();
    const other = store.create({ name: "Release" });
    store.seat(other.id, { terminal: "t1", was: { agent: "codex", name: "daemon", cwd: "/w", model: null, profile: null } });
    expect((await kit.call("t1", "room_members", {}))).toMatchObject({ isError: true, text: expect.stringContaining("say which with `room`") });
    expect((await kit.call("t1", "room_members", { room: "release" })).text).toContain("Room \"Release\"");
    expect((await kit.call("t1", "room_members", { room: other.id })).text).toContain("Room \"Release\"");
    expect((await kit.call("t1", "room_members", { room: "nope" }))).toMatchObject({ isError: true });
  });

});

describe("a terminal's own programs", () => {
  it("are known by the terminal's hook token, and get the tools, the calls and the wake", async () => {
    const { kit, delivery, store, room } = made();
    const app = new Hono();
    const host = { get: (id: string) => (id === "c9" ? { harness: "codex" } : null), profileOf: (id: string, token: string) => { if (token !== `tok-${id}`) throw new Error("forbidden"); return { harness: "claude-code", profile: null }; } };
    mountRooms(app, { rooms: store, roomKit: kit, roomDelivery: delivery, roomWatchMs: 30, terminals: { host } } as unknown as ApiDeps);
    const ask = async (id: string, body: unknown, token = `tok-${id}`) => {
      const res = await app.request("/terminals/room", { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${token}`, "x-agentswitch-terminal": id }, body: JSON.stringify(body) });
      return { status: res.status, body: await res.json() as any };
    };
    expect((await ask("t1", { op: "tools" }, "wrong")).status).toBe(403);
    expect((await ask("t1", { op: "nope" })).status).toBe(400);
    expect(kit.has("t1")).toBe(false);
    const tools = await ask("t1", { op: "tools" });
    expect(tools.body.tools.map((t: any) => t.name)).toEqual(["room_post", "room_read", "room_topics", "room_info", "room_update"]);
    expect(kit.has("t1")).toBe(true);
    expect((await ask("t9", { op: "tools" })).body).toEqual({ tools: [], version: "" });
    // Codex lists its tools once, at its start: it has them before it sits anywhere, and a call then says why not.
    expect((await ask("c9", { op: "tools" })).body.tools.map((t: any) => t.name)).toEqual(tools.body.tools.map((t: any) => t.name));
    expect((await ask("c9", { op: "call", name: "room_post", args: { text: "hi" } })).body).toMatchObject({ isError: true, text: expect.stringContaining("sits in no Chat Room") });
    // Unchanged: held its while, then the same; changed: told at once.
    expect((await ask("t1", { op: "watch", version: tools.body.version })).body.version).toBe(tools.body.version);
    expect((await ask("t9", { op: "watch", version: "room_post" })).body.version).toBe("");
    expect((await ask("t1", { op: "call", name: "room_post", args: { text: "@ios 好了" } })).body.text).toContain("#1 sent");
    expect(await ask("t3", { op: "wait" })).toMatchObject({ status: 200, body: { text: expect.stringContaining("@ios 好了") } });
    expect(store.get(room.id).receipts).toEqual({ 1: { ios: "delivered" } });
  });

  it("give agy's and Grok's Kit server their terminal's browser session, and nobody else's (user #712)", async () => {
    const { kit, delivery, store } = made();
    const app = new Hono();
    const harness: Record<string, string> = { a1: "agy", g1: "grok", c1: "codex", a2: "agy" };
    const given: Record<string, unknown> = { a1: { session: "s-a1", token: "t-a1" }, g1: { session: "s-g1", token: "t-g1", key: "work" }, c1: { session: "s-c1", token: "t-c1" } };
    const host = { get: (id: string) => (harness[id] ? { harness: harness[id] } : null), browserGiven: (id: string) => given[id] ?? null,
      profileOf: (id: string, token: string) => { if (token !== `tok-${id}`) throw new Error("forbidden"); return { harness: harness[id], profile: null }; } };
    mountRooms(app, { rooms: store, roomKit: kit, roomDelivery: delivery, terminals: { host } } as unknown as ApiDeps);
    const ask = async (id: string, token = `tok-${id}`) => {
      const res = await app.request("/terminals/room", { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${token}`, "x-agentswitch-terminal": id }, body: JSON.stringify({ op: "browser" }) });
      return { status: res.status, body: await res.json() as any };
    };
    expect(await ask("a1")).toEqual({ status: 200, body: { browser: { session: "s-a1", token: "t-a1" } } });
    expect((await ask("g1")).body.browser).toEqual({ session: "s-g1", token: "t-g1", key: "work" });
    // Codex has its own `browser` server: its Kit carries none.
    expect((await ask("c1")).body).toEqual({ browser: null });
    expect((await ask("a2")).body).toEqual({ browser: null });
    expect((await ask("a1", "tok-g1")).status).toBe(403);
  });
});

describe("bringing sessions in (Admin)", () => {
  it("makes a room and sits in it, the switch still on, keeping its seat in the first", async () => {
    const { kit, store, room } = org();
    store.setCanAdd(room.id, "daemon", true);
    const made = await kit.call("t1", "room_create", { name: "发布检查", topic: "发版前过一遍" });
    expect(made.text).toContain("Room \"发布检查\"");
    const other = store.list().find((r) => r.name === "发布检查")!;
    expect(other).toMatchObject({ topic: "发版前过一遍", createdBy: "daemon" });
    expect(other.seats.map((s) => [s.handle, s.canAdd])).toEqual([["you", true], ["t1", true]]);
    expect(store.roomsOf("t1").map((s) => s.room.id).sort()).toEqual([room.id, other.id].sort());
  });

  function org(startLimit?: (terminal: string) => number | null) {
    const { store, delivery, room, states } = made();
    const started: unknown[] = [];
    const stopped: string[] = [];
    const seat = (terminal: string): SeatLive | null => (states.has(terminal) ? { state: states.get(terminal)!, card: { agent: terminal.startsWith("new") ? "codex" : "claude-code", name: terminal, cwd: `/w/${terminal}`, model: null, profile: null, mode: terminal === "t3" ? "bypassPermissions" : "default", node: null } } : null);
    const kit = new RoomKit({
      store, seat, delivery, now: () => 10 * 3_600_000, kitWaitMs: 0, ...(startLimit ? { startLimit } : {}),
      org: () => ({
        profiles: async () => [{ agent: "claude-code", id: "default", name: "Default", kind: "subscription", health: { status: "healthy", checkedAt: 8 * 3_600_000, message: "" } }, { agent: "codex", id: "abc123", name: "Work", kind: "api", health: null }],
        models: async () => ({ "claude-code": [{ id: "opus", name: "Opus", description: "Opus 5.5" }], pi: [] }),
        sessions: async () => ({ running: [{ terminal: "t1", agent: "claude-code", name: "daemon", cwd: "/w/d", state: "idle", profile: null }, { terminal: "t8", agent: "codex", name: "spare", cwd: "/w/s", state: "idle", profile: "Work" }], resumable: [{ agent: "codex", id: "sess-1", title: "fix login", cwd: "/w/l", updatedAt: 9 * 3_600_000, profile: null }] }),
        check: async (agent, profile) => ({ status: "unhealthy", checkedAt: 1, message: `${agent}/${profile} signed out` }),
        start: async (req) => { started.push(req); const id = `new${started.length}`; states.set(id, "idle"); return id; },
        stop: async (t) => { stopped.push(t); return true; },
        rename: async () => undefined,
        resume: async (terminal) => { const id = `back-${terminal}`; states.set(id, "idle"); return { id }; },
      }),
    });
    return { kit, store, room, states, started, stopped };
  }

  it("makes a room with its members at once (拉群), and dissolves it: the sessions started for it end, the others go on", async () => {
    const { kit, store, room, states, stopped } = org();
    store.setCanAdd(room.id, "daemon", true);
    states.set("t8", "idle");
    const made = await kit.call("t1", "room_admin", { action: "create", name: "登录重构", terminals: ["t8", "nope", "t1"] });
    expect(made.text).toContain("@t8 now sits in");
    expect(made.text).toContain("nope: not brought in");
    const other = store.list().find((r) => r.name === "登录重构")!;
    expect(other.seats.map((s) => s.handle)).toEqual(["you", "t1", "t8"]);
    expect((await kit.call("t1", "room_admin", { action: "add", room: other.id, agent: "codex", cwd: "/w/x" })).text).toContain("@new1 now sits in");
    const gone = await kit.call("t1", "room_admin", { action: "dissolve", room: other.id });
    expect(gone.text).toContain("is dissolved");
    expect(stopped).toEqual(["new1"]);
    expect(store.list().some((r) => r.id === other.id)).toBe(false);
    expect(states.get("t8")).toBe("idle");
    // The desk is not dissolved, by an admin or the user.
    const desk = store.create({ name: "调度台", desk: true });
    expect(() => store.remove(desk.id)).toThrow("调度台不能解散");
    // A room the dispatch makes is marked as its own (listed under Dispatch); one another admin makes is not.
    expect(other.byDesk).toBeUndefined();
    store.seat(desk.id, { terminal: "t1", was: { agent: "claude-code", name: "daemon", cwd: "/w/d", model: null, profile: null }, canAdd: true, by: "you" });
    await kit.call("t1", "room_admin", { action: "create", name: "查登录超时" });
    expect(store.list().find((r) => r.name === "查登录超时")!.byDesk).toBe(true);
  });

  it("lets the dispatch read and search every room, join one to speak there and leave it (user #252); others may not", async () => {
    const { kit, store, room } = org();
    store.post(room.id, { from: "mac-app", text: "登录接口改成 /v2/login 了", to: ["daemon"] });
    store.post(room.id, { from: "ios", text: "iOS 这边跟上", to: [] });
    const desk = store.create({ name: "调度台", desk: true });
    store.seat(desk.id, { terminal: "d1", was: { agent: "claude-code", name: "dispatch", cwd: "/w/Dispatch", model: null, profile: null }, canAdd: true, by: "you" });
    // An admin of an ordinary room is not the dispatch.
    store.setCanAdd(room.id, "daemon", true);
    expect(await kit.call("t1", "room_admin", { action: "read", room: room.id })).toMatchObject({ isError: true, text: expect.stringContaining("Only the dispatch") });
    // The dispatch reads a room it does not sit in, by its name too, and finds words in every room.
    const read = (await kit.call("d1", "room_admin", { action: "read", room: "重构登录模块" })).text;
    expect(read).toContain("#1 @mac-app → @daemon");
    expect(read).toContain("/v2/login");
    expect((await kit.call("d1", "room_admin", { action: "read", room: room.id, after: 1 })).text).not.toContain("/v2/login");
    const found = (await kit.call("d1", "room_admin", { action: "search", search: "v2/login" })).text;
    expect(found).toContain(`"重构登录模块" (${room.id}) #1 @mac-app`);
    expect((await kit.call("d1", "room_admin", { action: "search", search: "没有这句话" })).text).toContain("Nothing said holds");
    expect(await kit.call("d1", "room_admin", { action: "read", room: "nope" })).toMatchObject({ isError: true, text: expect.stringContaining("There is no room") });
    // It joins as a member (not the admin), speaks there, and leaves.
    const joined = (await kit.call("d1", "room_admin", { action: "join", room: room.id })).text;
    expect(joined).toContain("a member (not its admin)");
    const seat = store.get(room.id).seats.find((s) => s.terminal === "d1")!;
    expect(seat.canAdd).toBe(false);
    expect((await kit.call("d1", "room_post", { room: room.id, text: "进度如何？" })).isError).toBeFalsy();
    expect(store.messages(room.id).at(-1)).toMatchObject({ from: seat.handle, text: "进度如何？" });
    expect((await kit.call("d1", "room_admin", { action: "join", room: room.id })).text).toContain("already");
    expect((await kit.call("d1", "room_admin", { action: "leave", room: room.id })).text).toContain("You left");
    expect(store.roomsOf("d1").map((s) => s.room.id)).toEqual([desk.id]);
    expect(await kit.call("d1", "room_admin", { action: "leave", room: desk.id })).toMatchObject({ isError: true });
  });

  it("gives a room a lifetime: told 10 minutes before, dissolved at it; taken off with off (user #252)", async () => {
    const { kit, store } = org();
    const now = 10 * 3_600_000;
    const desk = store.create({ name: "调度台", desk: true });
    store.seat(desk.id, { terminal: "d1", was: { agent: "claude-code", name: "dispatch", cwd: "/w/Dispatch", model: null, profile: null }, canAdd: true, by: "you" });
    expect(await kit.call("d1", "room_admin", { action: "create", name: "临时排查", lifetime: "2 minutes" })).toMatchObject({ isError: true, text: expect.stringContaining("90m, 2h, 3d") });
    expect((await kit.call("d1", "room_admin", { action: "create", name: "临时排查", lifetime: "2h" })).text).toContain("dissolved by itself in 2 小时");
    const temp = store.list().find((r) => r.name === "临时排查")!;
    expect(temp.endsAt).toBe(now + 2 * 3_600_000);
    expect((await kit.call("d1", "room_admin", { action: "rooms" })).text).toContain("dissolved by itself in 2 小时");
    const ended: string[] = [];
    const end = async (id: string) => { ended.push(id); store.remove(id); };
    // Not yet near: nothing. Ten minutes before: told once. At its time: dissolved.
    expect(await endRooms(store, end, now + 60 * 60_000)).toEqual([]);
    expect(store.messages(temp.id)).toHaveLength(0);
    await endRooms(store, end, temp.endsAt! - 9 * 60_000);
    await endRooms(store, end, temp.endsAt! - 8 * 60_000);
    expect(store.messages(temp.id).map((m) => m.text)).toEqual([expect.stringContaining("〔自动解散〕这个房间 9 分钟后解散")]);
    // A new end is told again; off takes it away.
    expect((await kit.call("d1", "room_admin", { action: "lifetime", room: temp.id, lifetime: "1d" })).text).toContain("in 1 天");
    expect(store.get(temp.id).endsTold).toBeUndefined();
    expect((await kit.call("d1", "room_admin", { action: "lifetime", room: temp.id, lifetime: "off" })).text).toContain("not dissolved by itself any more");
    expect(store.get(temp.id).endsAt).toBeUndefined();
    expect(await endRooms(store, end, now + 400 * 3_600_000)).toEqual([]);
    expect((await kit.call("d1", "room_admin", { action: "lifetime", room: temp.id, lifetime: "30m" })).text).toContain("in 30 分钟");
    expect(await endRooms(store, end, now + 31 * 60_000)).toEqual([temp.id]);
    expect(ended).toEqual([temp.id]);
    expect(store.list().some((r) => r.id === temp.id)).toBe(false);
    // The desk never has one.
    expect(await kit.call("d1", "room_admin", { action: "lifetime", room: desk.id, lifetime: "1h" })).toMatchObject({ isError: true });
    expect(() => store.update(desk.id, { endsAt: now + 3_600_000 })).toThrow("调度台不会自己解散");
  });

  it("reads a lifetime as written", () => {
    expect(lifetimeOf("90m")).toBe(90 * 60_000);
    expect(lifetimeOf("1d12h")).toBe(36 * 3_600_000);
    expect(lifetimeOf(" 2H ")).toBe(2 * 3_600_000);
    expect(lifetimeOf("off")).toBeNull();
    expect(lifetimeOf("3m")).toContain("5 minutes at least");
    expect(lifetimeOf("31d")).toContain("30 days at most");
    expect(lifetimeOf("soon")).toContain("is not one");
  });

  it("has the organizing tools only with the switch on, and refuses a call the moment it is off", async () => {
    const { kit, store, room } = org();
    expect(kit.tools("t1").map((t) => t.name)).toEqual(["room_post", "room_read", "room_topics", "room_info", "room_update"]);
    // LISTS_ONCE agents (always = true, e.g. agy/codex) must list room_admin from start so turning Admin on later works immediately (#5070).
    expect(kit.tools("t9", true).map((t) => t.name)).toEqual(["room_post", "room_read", "room_topics", "room_info", "room_update", "room_admin"]);
    expect(kit.tools("t1", true).map((t) => t.name)).toEqual(["room_post", "room_read", "room_topics", "room_info", "room_update", "room_admin"]);
    expect(await kit.call("t1", "profiles", {})).toMatchObject({ isError: true, text: expect.stringContaining("is not an admin of the room") });
    store.setCanAdd(room.id, "daemon", true);
    expect(kit.tools("t1").map((t) => t.name)).toEqual(["room_post", "room_read", "room_topics", "room_info", "room_update", "room_admin"]);
    expect((await kit.call("t1", "profiles", {})).text).toBe("2 profiles:\nclaude-code · default · \"Default\" · subscription · healthy, checked 2 h ago\ncodex · abc123 · \"Work\" · API key · not checked yet");
    expect((await kit.call("t1", "models", { agent: "claude-code" })).text).toBe("claude-code:\n  opus — Opus · Opus 5.5");
    const sessions = (await kit.call("t1", "sessions", {})).text;
    expect(sessions).toContain("t1 · claude-code · \"daemon\" · /w/d · idle · (you)");
    expect(sessions).toContain("codex · sess-1 · \"fix login\" · /w/l · 1 h ago");
    expect((await kit.call("t1", "profile_check", { agent: "codex", profile: "abc123" })).text).toContain("unhealthy — codex/abc123 signed out");
    expect((await kit.call("t1", "rooms", {})).text).toContain("\"重构登录模块\"");
    store.setCanAdd(room.id, "daemon", false);
    expect(await kit.call("t1", "room_add", { agent: "codex", cwd: "/w" })).toMatchObject({ isError: true });
  });

  it("seats a running session, starts new ones without a hardcoded 4-session cap (honoring explicit startLimit), in bypass unless told otherwise", async () => {
    const { kit, store, room, states, started } = org();
    store.setCanAdd(room.id, "daemon", true);
    states.set("t8", "idle");
    expect((await kit.call("t1", "room_add", { terminal: "t8" })).text).toContain("@t8 now sits in");
    expect(store.get(room.id).seats.find((s) => s.handle === "t8")).toMatchObject({ addedBy: "daemon", byAgent: false, canAdd: false });
    expect(await kit.call("t1", "room_add", { terminal: "t1" })).toMatchObject({ isError: true });
    expect(await kit.call("t1", "room_add", { terminal: "nope" })).toMatchObject({ isError: true });
    const added = await kit.call("t1", "room_add", { agent: "codex", cwd: "/w/x", model: "gpt", resume: "sess-1" });
    expect(added.text).toContain("@new1 now sits in");
    // Resumed or new, a session started for a room runs in bypass unless the caller gives a mode.
    expect(started).toEqual([{ agent: "codex", cwd: "/w/x", model: "gpt", mode: "bypass", resume: "sess-1" }]);
    const child = store.get(room.id).seats.find((s) => s.handle === "new1")!;
    expect(child).toMatchObject({ byAgent: true, starter: "t1", canAdd: false, addedBy: "daemon" });
    // Starts off: the session it started has no organizing tools until the user manually turns Admin on.
    expect(kit.tools("new1").map((t) => t.name)).toEqual(["room_post", "room_read", "room_topics", "room_info", "room_update"]);
    expect(store.setCanAdd(room.id, "new1", true).canAdd).toBe(true);
    expect(kit.tools("new1").map((t) => t.name)).toEqual(["room_post", "room_read", "room_topics", "room_info", "room_update", "room_admin"]);
    expect((await kit.call("new1", "rooms", {})).text).toContain("\"重构登录模块\"");
    expect(store.setCanAdd(room.id, "new1", false).canAdd).toBe(false);
    expect(await kit.call("new1", "rooms", {})).toMatchObject({ isError: true });
    // No hardcoded per-agent cap: an admin can start 5+ active sessions (user #5361).
    for (let i = 0; i < 4; i++) expect((await kit.call("t1", "room_add", { agent: "codex", cwd: "/w" })).isError).toBeUndefined();
    // Explicit startLimit (e.g. Dispatch Desk setting) is still enforced when configured.
    const capped = org((t) => (t === "t1" ? 2 : null));
    capped.store.setCanAdd(capped.room.id, "daemon", true);
    for (let i = 0; i < 2; i++) expect((await capped.kit.call("t1", "room_add", { agent: "codex", cwd: "/w" })).isError).toBeUndefined();
    expect(await capped.kit.call("t1", "room_add", { agent: "codex", cwd: "/w" })).toMatchObject({ isError: true, text: expect.stringContaining("the most you may") });
    // A mode given is kept; bypass needs no bypass of the caller's own.
    store.setCanAdd(room.id, "ios", true);
    expect((await kit.call("t3", "room_add", { agent: "codex", cwd: "/w", mode: "manual" })).isError).toBeUndefined();
    expect(started.at(-1)).toMatchObject({ mode: "manual" });
  });
});

describe("quiet mentions & multi-channel isolation (#5424)", () => {
  it("applies global default, per-channel override, persists OFF reset across restarts, and isolates multi-channel sessions", () => {
    const home = mkdtempSync(join(tmpdir(), "as-quiet-"));
    try {
      const store = new RoomStore(home);
      const alpha = store.create({ name: "Alpha" });
      const beta = store.create({ name: "Beta" });
      const card = { agent: "claude-code", name: "dev", cwd: "/w", model: null, profile: null, mode: "default", node: null } as const;
      store.seat(alpha.id, { terminal: "t1", was: card });
      store.seat(beta.id, { terminal: "t1", was: card });
      let globalQuiet = false;
      const seat = (): SeatLive => ({ state: "idle", card });
      const delivery = new RoomDelivery({ store, seat, quietMentions: () => globalQuiet });

      // Default OFF: neither channel mentions quiet mode, and no AgentSwitch brand leaks.
      store.post(alpha.id, { from: "you", text: "@dev one" });
      const a0 = delivery.atTurnEnd("t1")!;
      expect(a0).not.toContain("quiet mode");
      expect(a0).not.toContain("AgentSwitch");

      // Turn quiet ON for Alpha only while Beta stays OFF: multi-channel session gets explicit channel-scoped rules.
      store.update(alpha.id, { quiet: true });
      store.post(alpha.id, { from: "you", text: "@dev alpha quiet" });
      const a1 = delivery.atTurnEnd("t1")!;
      expect(a1).toContain("Reply in the channel: use room_post (no @you needed)");
      expect(a1).not.toContain("Reply to @you");
      expect(a1).toContain('Channel "Alpha" quiet mode ON: still post normal replies and updates via room_post');
      expect(a1).toContain("omit @you (even in direct replies) except for key decisions or blockers.");
      expect(a1).not.toContain("except for direct replies");
      expect(store.get(alpha.id).seats.find((s) => s.handle === "dev")?.quietSeen).toBe(true);

      store.post(beta.id, { from: "you", text: "@dev beta normal" });
      const b1 = delivery.atTurnEnd("t1")!;
      expect(b1).toContain("Reply to @you: use room_post (@ recipients)");
      expect(b1).toContain('Channel "Beta" quiet mode OFF:');
      expect(store.get(beta.id).seats.find((s) => s.handle === "dev")?.quietSeen).toBeUndefined();

      // Restart RoomStore + RoomDelivery, then turn Alpha back to inherit global (OFF):
      // persisted quietSeen guarantees a one-shot OFF reset naming "Alpha", then next turn omits it.
      const reloadedStore = new RoomStore(home);
      expect(reloadedStore.get(alpha.id).quiet).toBe(true);
      expect(reloadedStore.get(alpha.id).seats.find((s) => s.handle === "dev")?.quietSeen).toBe(true);
      reloadedStore.update(alpha.id, { quiet: null });
      expect(reloadedStore.get(alpha.id).quiet).toBeUndefined();

      const reloadedDelivery = new RoomDelivery({ store: reloadedStore, seat, quietMentions: () => globalQuiet });
      reloadedStore.post(alpha.id, { from: "you", text: "@dev alpha reset" });
      const a2 = reloadedDelivery.atTurnEnd("t1")!;
      expect(a2).toContain('Channel "Alpha" quiet mode OFF:');
      expect(reloadedStore.get(alpha.id).seats.find((s) => s.handle === "dev")?.quietSeen).toBeUndefined();

      reloadedStore.post(alpha.id, { from: "you", text: "@dev alpha clean" });
      expect(reloadedDelivery.atTurnEnd("t1")!).not.toContain("quiet mode");

      // Global ON + per-channel explicit OFF override on Beta.
      globalQuiet = true;
      reloadedStore.update(beta.id, { quiet: false });
      reloadedStore.post(alpha.id, { from: "you", text: "@dev alpha global on" });
      expect(reloadedDelivery.atTurnEnd("t1")!).toContain('Channel "Alpha" quiet mode ON:');
      reloadedStore.post(beta.id, { from: "you", text: "@dev beta explicit off" });
      expect(reloadedDelivery.atTurnEnd("t1")!).toContain('Channel "Beta" quiet mode OFF:');
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });

  it("omits @you on direct replies, auto-relays, and /btw in quiet mode while preserving explicit @you and colleague replies (#6044)", async () => {
    const home = mkdtempSync(join(tmpdir(), "as-quiet-6044-"));
    try {
      const store = new RoomStore(home);
      const room = store.create({ name: "cwork-ops" });
      store.update(room.id, { quiet: true });
      const states = new Map<string, SeatState>([["t1", "idle"], ["t2", "idle"]]);
      const cardOf = (t: string) => ({ agent: "claude-code" as const, name: t === "t1" ? "ops" : "peer", cwd: "/w", model: null, profile: null, mode: "default", node: null });
      const seat = (t: string): SeatLive | null => {
        const state = states.get(t);
        return state ? { state, card: cardOf(t) } : null;
      };
      const delivery = new RoomDelivery({ store, seat, aside: async () => ({ ok: true, answer: "流量日志配置检查中" }) });
      const kit = new RoomKit({ store, seat, delivery });
      store.seat(room.id, { terminal: "t1", was: cardOf("t1") });
      store.seat(room.id, { terminal: "t2", was: cardOf("t2") });

      // 1. User message in quiet mode -> direct reply with reply_to does NOT auto-add @you, and tool text reassures the model.
      const u1 = store.post(room.id, { from: "you", text: "@ops 流量日志打开" });
      const wakeUser = delivery.atTurnEnd("t1")!;
      expect(wakeUser).toContain("Reply in the channel: use room_post (no @you needed)");
      expect(wakeUser).toContain("omit @you (even in direct replies) except for key decisions or blockers.");
      const r1 = await kit.call("t1", "room_post", { reply_to: u1.seq, text: "已打开，保留 30 天" });
      expect(r1.text).toContain("quiet mode: user sees it in the room without @you");
      const m1 = store.messages(room.id, { after: u1.seq })[0]!;
      expect(m1.replyTo).toBe(u1.seq);
      expect(m1.to).toEqual([]);
      expect(store.unread(room.id).forYou).toBe(false);

      // 2. Explicit @you in quiet mode (key decision / blocker) STILL reaches @you.
      const r2 = await kit.call("t1", "room_post", { reply_to: u1.seq, text: "@you 需要确认是否允许重启线上" });
      expect(r2.text).toContain("@you: the user sees it in the room");
      const m2 = store.messages(room.id, { after: m1.seq })[0]!;
      expect(m2.to).toEqual(["you"]);
      expect(store.unread(room.id).forYou).toBe(true);

      // 3. Follow-up ownAnswer replying to a post that had [you, peer] keeps peer and drops you in quiet mode.
      const ownBase = store.post(room.id, { from: "ops", text: "@you @peer 需要决定方案" });
      await kit.call("t1", "room_post", { reply_to: ownBase.seq, text: "补充一个日志细节" });
      const ownFollow = store.messages(room.id, { after: ownBase.seq })[0]!;
      expect(ownFollow.to).toEqual(["peer"]);

      // 4. Colleague message in quiet mode still keeps (@ recipients) and reply_to auto-targets the colleague.
      const c1 = store.post(room.id, { from: "peer", text: "@ops 帮我看一下配置" });
      const wakePeer = delivery.atTurnEnd("t1")!;
      expect(wakePeer).toContain("use room_post (@ recipients)");
      await kit.call("t1", "room_post", { reply_to: c1.seq, text: "看完了，没问题" });
      const cReply = store.messages(room.id, { after: c1.seq })[0]!;
      expect(cReply.to).toEqual(["peer"]);

      // 5. Auto-relayed turnSaid reply to @you omits @you in quiet mode; colleague expects:answer still targets colleague.
      const u2 = store.post(room.id, { from: "you", text: "@ops 再确认一下端口" });
      delivery.atTurnEnd("t1");
      const relayedUser = delivery.turnSaid("t1", "端口是 8443");
      expect(relayedUser?.replyTo).toBe(u2.seq);
      expect(relayedUser?.to).toEqual([]);
      const c2 = store.post(room.id, { from: "peer", text: "@ops 端口对吗", expects: "answer" });
      delivery.atTurnEnd("t1");
      const relayedPeer = delivery.turnSaid("t1", "对的");
      expect(relayedPeer?.replyTo).toBe(c2.seq);
      expect(relayedPeer?.to).toEqual(["peer"]);

      // 5b. User message inside a topic in quiet mode also uses (no @you needed) and omits "Reply to @you".
      const tTopic = store.post(room.id, { from: "you", text: "@ops 话题里跟一下", topic: u1.seq });
      const wakeTopic = delivery.atTurnEnd("t1")!;
      expect(wakeTopic).toContain(`Reply in the channel in topic #${u1.seq} (room_post { topic: ${u1.seq} }, no @you needed)`);
      expect(wakeTopic).not.toContain("Reply to @you");
      expect(tTopic.topic).toBe(u1.seq);

      // 6. /btw quickAnswer in quiet mode posts aside without pinging @you.
      states.set("t1", "busy");
      const u3 = store.post(room.id, { from: "you", text: "@ops 进度如何", expects: "answer" });
      await delivery.quickAnswer(room.id, u3.seq);
      const asideMsg = store.messages(room.id, { after: u3.seq }).find((m) => m.aside);
      expect(asideMsg?.replyTo).toBe(u3.seq);
      expect(asideMsg?.to).toEqual([]);

      // 7. Quiet mode OFF restores reply_to auto-targeting @you as before.
      store.update(room.id, { quiet: false });
      const u4 = store.post(room.id, { from: "you", text: "@ops 关闭勿扰测试" });
      await kit.call("t1", "room_post", { reply_to: u4.seq, text: "收到" });
      const m4 = store.messages(room.id, { after: u4.seq })[0]!;
      expect(m4.to).toEqual(["you"]);
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });
});

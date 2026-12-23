/** A room's messages cleared (user #4555), and several deleted or recalled together (user #4561). */

import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { recalledLine, SeatRewind } from "../src/api/roomRewind.js";
import { mountRooms } from "../src/api/rooms.js";
import type { ApiDeps } from "../src/api/shared.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import type { SeatLive } from "../src/rooms/state.js";
import { RoomStore } from "../src/rooms/store.js";
import type { TerminalHost, TerminalInfo } from "../src/terminals/host.js";

const S = "old-session";
const at = (m: number) => new Date(2026, 10, 25, 10, m).toISOString();
const was = { agent: "claude-code", name: "api", cwd: "/w", model: null, profile: null };
const env = (n: number) => `[Room login · #${n}]\nFrom: @you (the user)\n\nhello ${n}`;
const started = [
  { type: "user", uuid: "u0", sessionId: S, timestamp: at(0), message: { role: "user", content: "start" } },
  { type: "assistant", uuid: "a0", sessionId: S, timestamp: at(0), message: { id: "m0", role: "assistant", content: [{ type: "text", text: "ok" }] } },
];
/** Handed #n, and what it did then. */
const handed = (n: number, m: number) => [
  { type: "user", uuid: `u${n}`, sessionId: S, timestamp: at(m), message: { role: "user", content: `<task-notification>\n${env(n)}` } },
  { type: "assistant", uuid: `a${n}`, sessionId: S, timestamp: at(m), message: { id: `m${n}`, role: "assistant", content: [{ type: "text", text: `did ${n}` }] } },
];

function made() {
  let now = new Date(2026, 10, 25, 10, 0).getTime();
  const home = mkdtempSync(join(tmpdir(), "as-room-clear-"));
  const store = new RoomStore(home, () => (now += 1000));
  const room = store.create({ name: "login" });
  const api = store.seat(room.id, { terminal: "t1", was }).handle;
  const ui = store.seat(room.id, { terminal: "t2", was: { ...was, name: "ui" } }).handle;
  const dir = mkdtempSync(join(tmpdir(), "as-room-clear-rec-"));
  const paths = new Map([["t1", join(dir, "s1.jsonl")], ["t2", join(dir, "s2.jsonl")]]);
  store.note(room.id, api, { id: "s1", cwd: "/w" });
  store.note(room.id, ui, { id: "s2", cwd: "/w" });
  const write = (terminal: string, lines: readonly object[]) => writeFileSync(paths.get(terminal)!, `${[...started, ...lines].map((l) => JSON.stringify(l)).join("\n")}\n`);
  write("t1", []); write("t2", []);
  const infos = new Map([["t1", "s1"], ["t2", "s2"]].map(([t, s]) => [t, { id: t, harness: "claude-code", status: "idle", agentSessionId: s, cwd: "/w" } as unknown as TerminalInfo]));
  const host = { get: (id: string) => infos.get(id) ?? null, recordFileOf: (id: string) => paths.get(id) ?? null, list: () => [] } as unknown as TerminalHost;
  let n = 0, gate: Promise<void> | null = null;
  const resumed: string[] = [];
  const callLocal = async (method: string, p: string) => {
    if (method === "POST" && p === "/terminals/resume") { if (gate) await gate; const id = `new${++n}`; resumed.push(id); return { status: 201, body: { terminal: { id } } }; }
    if (method === "GET") return { status: 200, body: { terminals: [] } };
    return { status: 200, body: { ok: true } };
  };
  const rewind = new SeatRewind({ rooms: store, host: () => host, callLocal, locate: () => null, noteProfile: () => {}, sessionOf: (i) => ({ id: i.agentSessionId!, cwd: i.cwd }), wasOf: () => was });
  const app = new Hono();
  mountRooms(app, { rooms: store, seatRewind: rewind, terminals: { host: { get: () => null, list: () => [] } } } as unknown as ApiDeps);
  const call = async (method: string, path: string, body?: unknown, key?: string) => {
    const res = await app.request(path, { method, headers: { ...(body === undefined ? {} : { "content-type": "application/json" }), ...(key ? { "idempotency-key": key } : {}) }, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
    return { status: res.status, body: await res.json() as any };
  };
  /** Said to them, and dealt with. */
  const say = (text: string, to: string[], done = true) => { const { seq } = store.post(room.id, { from: "you", text, to }); if (done) for (const h of to) store.setReceipt(room.id, seq, h, null); return seq; };
  return { home, store, room, api, ui, call, say, write, rewind, resumed, hold: () => { let go = () => {}; gate = new Promise((r) => { go = () => { gate = null; r(); }; }); return go; } };
}

describe("clearing a room's messages (user #4555)", () => {
  it("messages, topics, search and the log go, what is on its way too; members, notes and files stay, and the numbers go on", async () => {
    const { home, store, room, api, call, say } = made();
    say("密码是 hunter2", [api]);
    const root = say("a topic", [api], false);
    store.post(room.id, { from: api, text: "in it", topic: root });
    store.setNotes(room.id, "you", "agreed");
    writeFileSync(join(store.folder(room.id), "plan.md"), "the plan");
    const res = await call("POST", `/rooms/${room.id}/clear`);
    expect(res).toMatchObject({ status: 200, body: { ok: true, cleared: { seq: 3 } } });
    const now = store.get(room.id);
    expect(store.messages(room.id)).toEqual([]);
    expect(store.search(room.id, "hunter2", 10)).toEqual([]);
    expect(now).toMatchObject({ receipts: {}, topics: {}, reads: {}, lastSeq: 3, readSeq: 3, notes: { text: "agreed" } });
    expect(now.seats).toHaveLength(3);
    expect(store.unread(room.id)).toMatchObject({ count: 0 });
    expect(readFileSync(join(store.recordDir(room.id), "log.md"), "utf8")).not.toContain("hunter2");
    expect(readFileSync(join(store.folder(room.id), "plan.md"), "utf8")).toBe("the plan");
    expect(say("after", [api], false)).toBe(4);
    expect((await call("GET", `/rooms/${room.id}`)).body).toMatchObject({ room: { cleared: { seq: 3 } }, messages: [{ seq: 4 }] });
    expect((await call("GET", "/rooms")).body.rooms.find((r: { id: string }) => r.id === room.id)).toMatchObject({ cleared: { seq: 3 } });
    // Kept over a restart.
    expect(new RoomStore(home).get(room.id)).toMatchObject({ cleared: { seq: 3 }, lastSeq: 4 });
  });

  it("another room's messages are not touched", () => {
    const { store, room, api, say } = made();
    const other = store.create({ name: "other" });
    store.post(other.id, { from: "you", text: "stay here" });
    say("x", [api]);
    store.clearMessages(room.id);
    expect(store.messages(other.id)).toHaveLength(1);
    expect(store.search(other.id, "stay here", 10)).toHaveLength(1);
  });

  it("work not done has a topic anew; what is done stays on the list, and the service starting again says none of it once more", () => {
    const { home, store, room, api } = made();
    const [open, done] = ["Form", "Page"].map((title) => store.addTask(room.id, "you", { title }));
    store.setTask(room.id, api, open!.n, { state: "doing" });
    store.setTask(room.id, "you", done!.n, { state: "done", note: "ok" });
    store.clearMessages(room.id);
    const check = (s: RoomStore) => {
      const now = s.get(room.id);
      expect(s.messages(room.id).map((m) => m.text)).toEqual(["Form"]);
      expect(now.tasks.map((t) => [t.title, t.state, t.topic])).toEqual([["Form", "doing", now.lastSeq], ["Page", "done", undefined]]);
      expect(s.unread(room.id).count).toBe(0);
    };
    check(store);
    const again = new RoomStore(home);
    expect(again.giveTopics()).toBe(0);
    check(again);
  });

  it("the user's message sent again late by the phone is not said anew", async () => {
    const { store, room, call } = made();
    const sent = await call("POST", `/rooms/${room.id}/messages`, { text: "deploy" }, "phone-key-0001");
    expect(sent.status).toBe(201);
    store.clearMessages(room.id);
    const again = await call("POST", `/rooms/${room.id}/messages`, { text: "deploy" }, "phone-key-0001");
    expect(again).toMatchObject({ status: 200, body: { repeated: true, message: { seq: sent.body.message.seq, text: "", deleted: { by: "you" } } } });
    expect(store.messages(room.id)).toEqual([]);
  });

  it("a member at work as they go: its answer is still said, in the room; a topic that went is said to be gone", () => {
    const { store, room, api, say } = made();
    const seat = (): SeatLive => ({ state: "idle", card: { ...was, mode: "default", node: null } });
    const delivery = new RoomDelivery({ store, seat });
    const root = say("a topic", []);
    store.post(room.id, { from: "you", text: "how far?", to: [api], topic: root });
    expect(delivery.atTurnEnd("t1")).toContain("how far?");
    store.clearMessages(room.id);
    const said = delivery.turnSaid("t1", "all done")!;
    expect(said).toMatchObject({ from: api, to: ["you"], text: "all done" });
    expect(said.topic ?? said.replyTo).toBeUndefined();
    expect(() => store.post(room.id, { from: api, text: "more", topic: root })).toThrow(/cleared/);
  });
});

describe("a question asked before another clearing (review #4633, #4639)", () => {
  it("cleared since it was asked: refused with where it is now, and what was said after stays", async () => {
    const { store, room, call, say } = made();
    const path = `/rooms/${room.id}/clear`;
    say("one", []); say("two", []);
    expect(await call("POST", path, { after: 0 })).toMatchObject({ status: 200, body: { cleared: { seq: 2 } } });
    say("three", []);
    // The other device's, asked before that: and the same request sent twice.
    expect(await call("POST", path, { after: 0 })).toMatchObject({ status: 409, body: { cleared: { seq: 2 } } });
    expect(store.messages(room.id).map((m) => m.text)).toEqual(["three"]);
    expect(await call("POST", path, { after: 2 })).toMatchObject({ status: 200, body: { cleared: { seq: 3 } } });
    expect(store.messages(room.id)).toEqual([]);
  });

  it("messages that only came meanwhile do not refuse it; without the number it is as before; a wrong one clears nothing", async () => {
    const { store, room, call, say } = made();
    const path = `/rooms/${room.id}/clear`;
    say("one", []);
    for (const body of [{ after: -1 }, { after: "0" }, { before: 1 }]) expect((await call("POST", path, body)).status).toBe(400);
    expect(await call("POST", path, { after: 5 })).toMatchObject({ status: 409 });
    expect(store.messages(room.id)).toHaveLength(1);
    say("two", []);
    expect((await call("POST", path, { after: 0 })).status).toBe(200);
    say("three", []);
    expect((await call("POST", path)).status).toBe(200);
    expect(store.messages(room.id)).toEqual([]);
  });
});

describe("clearing reaches nobody by mistake (review #4588)", () => {
  it("a task's topic made anew calls none of those its words name", () => {
    const { store, room, api, ui } = made();
    const task = store.addTask(room.id, "you", { title: `ask @${api}`, detail: `@${ui} test` });
    for (const h of [api, ui]) store.setReceipt(room.id, task.topic!, h, null);
    store.clearMessages(room.id);
    expect(store.get(room.id).tasks[0]!.topic).toBeGreaterThan(task.topic!);
    expect(store.get(room.id).receipts).toEqual({});
    expect(store.last(room.id)!.to).toEqual([]);
  });

  it("a late answer to a message that went is refused, not given to the room's admin", async () => {
    const { store, room, api, ui, call } = made();
    store.setCanAdd(room.id, ui, true);
    const asked = store.post(room.id, { from: api, text: "ready?", to: ["you"] });
    const sent = await call("POST", `/rooms/${room.id}/messages`, { text: "yes", replyTo: asked.seq }, "phone-key-0002");
    store.clearMessages(room.id);
    expect(await call("POST", `/rooms/${room.id}/messages`, { text: "go", replyTo: asked.seq })).toMatchObject({ status: 409, body: { error: expect.stringContaining("清空") } });
    expect(store.messages(room.id)).toEqual([]);
    // One already said, sent again: still the one said.
    expect(await call("POST", `/rooms/${room.id}/messages`, { text: "yes", replyTo: asked.seq }, "phone-key-0002")).toMatchObject({ status: 200, body: { repeated: true, message: { seq: sent.body.message.seq } } });
  });

  it("an answer beside the turn that comes after is said, without quoting or promising what went", async () => {
    const { store, room, api } = made();
    const seat = (): SeatLive => ({ state: "busy", card: { ...was, mode: "default", node: null } });
    const delivery = new RoomDelivery({ store, seat, aside: async () => ({ ok: true, answer: "half way" }) });
    const { seq } = store.post(room.id, { from: "you", text: "how far?", to: [api], expects: "answer" });
    const answered = delivery.quickAnswer(room.id, seq);
    store.clearMessages(room.id);
    await answered;
    expect(store.last(room.id)).toMatchObject({ from: api, text: "〔快速回答 · /btw〕half way" });
    expect(store.last(room.id)!.replyTo).toBeUndefined();
  });

  it("a done task taken up again has a topic at once; one only edited stays without, also over a restart", () => {
    const { home, store, room } = made();
    const [a, b] = ["work", "past"].map((title) => store.addTask(room.id, "you", { title }));
    for (const t of [a!, b!]) store.setTask(room.id, "you", t.n, { state: "done" });
    store.clearMessages(room.id);
    store.setTask(room.id, "you", b!.n, { note: "see plan.md" });
    const again = store.setTask(room.id, "you", a!.n, { state: "doing" });
    expect(again.topic).toBeGreaterThan(b!.topic!);
    expect(store.messages(room.id, { after: again.topic! }).every((m) => m.topic === again.topic)).toBe(true);
    const later = new RoomStore(home);
    expect(later.giveTopics()).toBe(0);
    expect(later.get(room.id).tasks.map((t) => t.topic)).toEqual([again.topic, undefined]);
  });
});

describe("several messages at once (user #4561)", () => {
  it("deleted: all of them or none, withdrawn where on their way, told in one line about those that had arrived", async () => {
    const { store, room, api, ui, call, say } = made();
    const a = say("one", [api]), b = say("two", [ui], false), c = say("three", []);
    expect((await call("POST", `/rooms/${room.id}/messages/delete`, { seqs: [a, 99] })).status).toBe(404);
    expect(store.messages(room.id).some((m) => m.deleted)).toBe(false);
    const res = await call("POST", `/rooms/${room.id}/messages/delete`, { seqs: [c, a, b, a], tell: true });
    expect(res.body).toMatchObject({ ok: true, reached: [api], withdrawn: [ui], told: 4 });
    expect(store.messages(room.id).filter((m) => m.deleted).map((m) => m.seq)).toEqual([a, b, c]);
    expect(store.last(room.id)).toMatchObject({ to: [api], text: `〔撤回〕#${a} 已被删除，请忽略它说的内容。` });
  });

  it("one member's, by their numbers, also what is not loaded; the room's own talk; between two; never the deleted (user #4742)", async () => {
    const { store, room, api, call, say } = made();
    const mine = say("mine", []), first = store.post(room.id, { from: api, text: "a", to: [], expects: "none" }).seq;
    for (let i = 0; i < 250; i++) store.post(room.id, { from: api, text: `n${i}`, to: [], expects: "none" });
    const topic = store.post(room.id, { from: api, text: "in it", to: [], expects: "none", topic: mine }).seq;
    const numbers = async (q: string) => (await call("GET", `/rooms/${room.id}/messages/numbers?${q}`)).body as unknown as { seqs: number[]; total: number };
    const { member } = store.get(room.id).seats.find((s) => s.handle === api)!;
    const all = await numbers(`from=${api}&member=${member}`);
    expect(all).toMatchObject({ total: 252 });
    expect(all.seqs).toEqual(Array.from({ length: 252 }, (_, i) => first + i));
    expect((await numbers("main=1")).seqs).toEqual([mine, ...all.seqs.filter((n) => n !== topic)]);
    expect((await numbers(`topic=${mine}`)).seqs).toEqual([topic]);
    expect((await numbers(`after=${first}&before=${first + 4}`)).seqs).toEqual([first + 1, first + 2, first + 3]);
    for (const q of ["after=x", "after=", "from=", "from=%20", "from=@", "main=", "main=0", "topic=", "form=api", `from=${api}`, `from=${api}&from=x`]) expect((await call("GET", `/rooms/${room.id}/messages/numbers?${q}`)).status, q).toBe(400);
    const shown = (await call("GET", `/rooms/${room.id}/messages?from=${api}&main=1&limit=5`)).body as unknown as { messages: { seq: number }[] };
    expect(shown.messages.map((m) => m.seq)).toEqual([topic - 1, topic - 2, topic - 3, topic - 4, topic - 5]);
    expect((await call("POST", `/rooms/${room.id}/messages/delete`, { seqs: all.seqs, rewind: true })).status).toBe(400);
    expect((await call("POST", `/rooms/${room.id}/messages/delete`, { seqs: all.seqs })).status).toBe(200);
    expect(await numbers(`from=${api}&member=${member}`)).toEqual({ seqs: [], total: 0 });
    expect((await numbers("")).seqs).toEqual([mine]);
  });

  it("one member's without the deleted ones, a page full of those that stand (`live`, user #4907)", async () => {
    const { store, room, api, call } = made();
    const said = Array.from({ length: 12 }, (_, i) => store.post(room.id, { from: api, text: `n${i}`, to: [], expects: "none" }).seq);
    store.deleteMessages(room.id, said.slice(4, 11));
    const page = async (q: string) => { const r = await call("GET", `/rooms/${room.id}/messages?${q}`); return [r.status, (r.body as unknown as { messages?: { seq: number }[] }).messages?.map((m) => m.seq)]; };
    expect(await page(`from=${api}&live=1&limit=3`)).toEqual([200, [said[11], said[3], said[2]]]);
    expect(await page(`from=${api}&live=1&limit=3&before=${said[2]}`)).toEqual([200, [said[1], said[0]]]);
    expect(await page(`from=${api}&limit=3`)).toEqual([200, [said[11], said[10], said[9]]]);
    for (const q of ["live=1", `from=${api}&live=0`, `from=${api}&live=`, `from=${api}&live=1&topic=${said[0]}`]) expect((await page(q))[0], q).toBe(400);
  });

  it("asked for as one member's, a name another has by now is refused; one that left and kept its name is not (reviews #4763, #4769)", async () => {
    // The clock stands still: all of them came at the same moment.
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-room-member-")), () => 1000), room = store.create({ name: "login" });
    const app = new Hono();
    mountRooms(app, { rooms: store, terminals: { host: { get: () => null, list: () => [] } } } as unknown as ApiDeps);
    const status = async (path: string, from: string, member: string) => (await app.request(`/rooms/${room.id}/${path}?${new URLSearchParams({ from, member })}`)).status;
    const both = async (from: string, member: string) => [await status("messages", from, member), await status("messages/numbers", from, member)];
    const sit = (terminal: string, name: string) => store.seat(room.id, { terminal, was: { ...was, name } });
    const a = sit("t1", "web"), b = sit("t2", "ui");
    expect(a.joinedAt).toBe(b.joinedAt);
    store.post(room.id, { from: "web", text: "old", to: [], expects: "none" });
    store.unseat(room.id, "web");
    expect(await both("web", a.member)).toEqual([200, 200]);
    store.rename(room.id, "you", "ui", "web");
    store.post(room.id, { from: "web", text: "new", to: [], expects: "none" });
    expect(await both("web", a.member)).toEqual([409, 409]);
    expect(await both("ui", b.member)).toEqual([409, 409]);
    expect(await both("web", b.member)).toEqual([200, 200]);
    expect(await both("web", "")).toEqual([400, 400]);
    // The same session back in the room sits down anew.
    store.unseat(room.id, "web");
    expect(sit("t2", "web").member).not.toBe(b.member);
    expect(await both("web", b.member)).toEqual([409, 409]);
  });

  it("files are shown and put back only for the member they were shown of (review #4816)", async () => {
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-room-member-")), () => 1000), room = store.create({ name: "login" });
    const asked: string[] = [], app = new Hono();
    const seatRewind = { filesOf: (_: string, h: string) => { asked.push(`show ${h}`); return []; }, putBack: (_: string, h: string) => { asked.push(`put ${h}`); return []; } };
    mountRooms(app, { rooms: store, seatRewind, terminals: { host: { get: () => null, list: () => [] } } } as unknown as ApiDeps);
    const both = async (q: string) => {
      const path = `/rooms/${room.id}/seats/web/rewind/files${q}`;
      return [(await app.request(path)).status, (await app.request(path, { method: "POST", headers: { "content-type": "application/json" }, body: "{}" })).status];
    };
    const a = store.seat(room.id, { terminal: "t1", was: { ...was, name: "web" } });
    expect(await both(`?member=${a.member}`)).toEqual([200, 200]);
    expect(await both("")).toEqual([200, 200]);
    // The rewind they were shown of, and no later one.
    const rewound = (at: number) => store.rewind(room.id, "web", null, [], { at, why: "recall", seq: 1, record: "/r", line: 1, marked: true });
    rewound(5000);
    const shown = await (await app.request(`/rooms/${room.id}/seats/web/rewind/files?member=${a.member}`)).json() as { rewound: number };
    expect(shown.rewound).toBe(5000);
    expect(await both(`?member=${a.member}&rewound=5000`)).toEqual([200, 200]);
    // The same moment, or a clock set back: another one all the same.
    rewound(5000);
    expect(store.get(room.id).seats.find((x) => x.member === a.member)!.rewound!.at).toBe(5001);
    rewound(10);
    expect(store.get(room.id).seats.find((x) => x.member === a.member)!.rewound!.at).toBe(5002);
    asked.length = 0;
    expect(await both(`?member=${a.member}&rewound=5000`)).toEqual([409, 409]);
    expect(await both("?rewound=")).toEqual([400, 400]);
    expect(asked).toEqual([]);
    asked.length = 0;
    store.unseat(room.id, "web");
    const b = store.seat(room.id, { terminal: "t2", was: { ...was, name: "web" } });
    expect(b.handle).toBe("web");
    expect(await both(`?member=${a.member}`)).toEqual([409, 409]);
    expect(await both("?member=")).toEqual([400, 400]);
    expect(asked).toEqual([]);
  });

  it("a room kept from before `member` gives each seat its own once, and keeps it over a restart", () => {
    const home = mkdtempSync(join(tmpdir(), "as-room-member-")), store = new RoomStore(home, () => 1000), { id } = store.create({ name: "login" });
    for (const t of ["t1", "t2"]) store.seat(id, { terminal: t, was });
    const db = (store as unknown as { db: { rooms(): string[]; putRoom(id: string, state: string): void } }).db;
    const state = JSON.parse(db.rooms()[0]!) as { seats: { member?: string }[] };
    for (const s of state.seats) delete s.member;
    db.putRoom(id, JSON.stringify(state));
    const members = () => new RoomStore(home).get(id).seats.map((s) => s.member);
    const first = members();
    expect(new Set(first).size).toBe(3);
    expect(members()).toEqual(first);
  });

  it("a topic's numbers are those its page shows: said in it, and the room's chain of replies (review #4748)", async () => {
    const { store, room, api, call } = made();
    const post = (o: object) => store.post(room.id, { from: api, text: "x", to: [], expects: "none", ...o }).seq;
    const head = post({}), a = post({ replyTo: head });
    post({});
    const b = post({ replyTo: a }), c = post({ topic: head });
    const page = (await call("GET", `/rooms/${room.id}/messages?topic=${head}`)).body as unknown as { messages: { seq: number }[] };
    expect(page.messages.map((m) => m.seq)).toEqual([head, a, b, c]);
    for (const of of [head, b, c]) expect((await call("GET", `/rooms/${room.id}/messages/numbers?topic=${of}`)).body).toEqual({ seqs: [a, b, c], total: 3 });
    expect((await call("GET", `/rooms/${room.id}/messages/numbers?topic=${head}&after=${a}&before=${c}`)).body).toEqual({ seqs: [b], total: 1 });
  });

  it("the line about very many stays short", () => {
    expect(recalledLine([9, 3, 4, 5, 7, 8])).toBe("〔撤回〕#3–#5、#7–#9 已被删除，请忽略它们说的内容。");
    expect(recalledLine([2, 1])).toBe("〔撤回〕#1、#2 已被删除，请忽略它们说的内容。");
    const many = recalledLine(Array.from({ length: 2500 }, (_, i) => 2 * i + 1));
    expect(many).toContain("#4999，还有更早的 2440 条，已被删除");
    expect(many.length).toBeLessThan(800);
  });

  it("recalled: a member goes back once, to before the first it came by in its own record, and none of them is given it again", async () => {
    const { store, room, api, say, write, rewind, resumed } = made();
    const [one, two, three, four] = ["1", "2", "3", "4"].map((t) => say(t, [api])) as [number, number, number, number];
    // #3 reached it before #2, which had waited.
    write("t1", [...handed(one, 1), ...handed(three, 2), ...handed(two, 3), ...handed(four, 4)]);
    const done = await rewind.recallAll(room.id, [two, three]);
    expect(done.rewound).toEqual([{ handle: api, ok: true, terminal: "new1", again: [four] }]);
    expect(resumed).toHaveLength(1);
    const now = store.get(room.id);
    expect(now.seats.find((s) => s.handle === api)!.rewound).toMatchObject({ seq: three, line: 4 });
    expect(now.receipts).toEqual({ [four]: { [api]: "sent" } });
    expect(done.told).toBeUndefined();
  });

  it("one whose record has only some of them goes back to those and is told of the rest; one that can not go back keeps nobody", async () => {
    const { store, room, api, ui, say, write, rewind } = made();
    const a = say("a", [api, ui]), b = say("b", [api]);
    write("t1", handed(b, 2));
    const done = await rewind.recallAll(room.id, [a, b]);
    expect(done.rewound).toEqual([{ handle: api, ok: true, terminal: "new1", again: [] }, { handle: ui, ok: false, error: expect.any(String) }]);
    expect(store.messages(room.id).find((m) => m.seq === done.told)).toMatchObject({ to: [api, ui], text: `〔撤回〕#${a} 已被删除，请忽略它说的内容。` });
  });

  it("while members go back, no other recall, deletion of several, or clearing", async () => {
    const { room, api, call, say, write, rewind, hold } = made();
    const a = say("a", [api]), b = say("b", [api]);
    write("t1", [...handed(a, 1), ...handed(b, 2)]);
    const go = hold();
    const first = rewind.recallAll(room.id, [a]);
    for (const [path, body] of [["messages/delete", { seqs: [b], rewind: true }], ["messages/delete", { seqs: [b] }], ["clear", undefined]] as const) expect((await call("POST", `/rooms/${room.id}/${path}`, body)).status).toBe(409);
    go();
    expect((await first).rewound).toMatchObject([{ ok: true }]);
    expect((await call("POST", `/rooms/${room.id}/clear`)).status).toBe(200);
  });
});

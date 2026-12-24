import { existsSync, mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { RoomDelivery } from "../src/rooms/delivery.js";
import type { SeatLive } from "../src/rooms/state.js";
import { MAX_SESSION_TEXT, RoomStore } from "../src/rooms/store.js";

const was = (name: string) => ({ agent: "claude-code", name, cwd: `/work/${name}`, model: "fable", profile: null });

function made() {
  const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-relay-")), () => Date.now());
  const room = store.create({ name: "r" });
  store.seat(room.id, { terminal: "t1", was: was("web") });
  store.seat(room.id, { terminal: "t2", was: was("mac") });
  const seat = (terminal: string): SeatLive | null => ({ state: "busy", card: { agent: "claude-code", name: terminal, cwd: "/w", model: null, profile: null, mode: "default", node: null } });
  const delivery = new RoomDelivery({ store, seat });
  return { store, room, delivery };
}

describe("what a session said in its terminal after the room woke it (user #586: 默认全在群里回复)", () => {
  it("is posted for it, to whoever woke it, when it posted nothing", () => {
    const { store, room, delivery } = made();
    store.post(room.id, { from: "you", text: "@web 登录为什么失败" });
    const given = delivery.atTurnEnd("t1");
    expect(given).toContain("use room_post (@ recipients), not the terminal");
    const m = delivery.turnSaid("t1", "回调地址写错了，\n已改好。");
    expect(m).toMatchObject({ from: "web", to: ["you"], replyTo: 1, relayed: true, text: "回调地址写错了，\n已改好。" });
    // Read back as it was written.
    expect(store.messages(room.id, { after: 1 })[0]).toMatchObject({ relayed: true });
    // Once: the turn's next end says nothing more.
    expect(delivery.turnSaid("t1", "again")).toBeNull();
  });

  it("is not, when it posted in the room itself, or the turn was the user's in the terminal", () => {
    const { store, room, delivery } = made();
    store.post(room.id, { from: "you", text: "@web 看下" });
    delivery.atTurnEnd("t1");
    store.post(room.id, { from: "web", text: "看了，没问题", replyTo: 1 });
    expect(delivery.turnSaid("t1", "done")).toBeNull();

    store.post(room.id, { from: "you", text: "@web 再看下" });
    delivery.atTurnEnd("t1");
    delivery.userTyped("t1", "先别管群里，帮我改个 bug");
    expect(delivery.turnSaid("t1", "改好了")).toBeNull();
  });

  it("is not, for a colleague's message that asked nothing, or a report", () => {
    const { store, room, delivery } = made();
    store.post(room.id, { from: "mac", text: "@web 我改了网关" });
    delivery.atTurnEnd("t1");
    expect(delivery.turnSaid("t1", "收到")).toBeNull();
    store.post(room.id, { from: "you", text: "@web 发布了", expects: "none" });
    delivery.atTurnEnd("t1");
    expect(delivery.turnSaid("t1", "好的")).toBeNull();
    // A colleague's question is answered.
    store.post(room.id, { from: "mac", text: "@web 端口是多少？", expects: "answer" });
    delivery.atTurnEnd("t1");
    expect(delivery.turnSaid("t1", "4711")).toMatchObject({ from: "web", to: ["mac"], relayed: true });
  });

  it("goes back into the topic it came from, and what is long goes into a file", () => {
    const { store, room, delivery } = made();
    store.post(room.id, { from: "you", text: "@web 登录" });                                  // #1
    store.post(room.id, { from: "web", text: "看下", topic: 1 });                              // #2
    store.post(room.id, { from: "you", text: "细说", topic: 1 });                              // #3, to web
    delivery.atTurnEnd("t1");
    const long = "长".repeat(MAX_SESSION_TEXT + 50);
    const m = delivery.turnSaid("t1", long)!;
    expect(m).toMatchObject({ topic: 1, replyTo: 3, relayed: true });
    expect([...m.text].length).toBeLessThan(MAX_SESSION_TEXT);
    expect(m.files).toHaveLength(1);
    expect(existsSync(m.files![0]!)).toBe(true);
    expect(readFileSync(m.files![0]!, "utf8").trim()).toBe(long);
  });
});

describe("the room a session works for (user #636: 把对应的群标记成工作中)", () => {
  it("is the room whose message started its turn; none after the user's word in its terminal; every room before it is known", () => {
    const { store, room, delivery } = made();
    const other = store.create({ name: "o" });
    store.seat(other.id, { terminal: "t1", was: was("web") });
    expect(delivery.workingFor("t1", room.id)).toBe(true);
    expect(delivery.workingFor("t1", other.id)).toBe(true);
    store.post(other.id, { from: "you", text: "@web 看下" });
    delivery.atTurnEnd("t1");
    expect(delivery.workingFor("t1", other.id)).toBe(true);
    expect(delivery.workingFor("t1", room.id)).toBe(false);
    delivery.userTyped("t1", "帮我改个 bug");
    expect(delivery.workingFor("t1", other.id)).toBe(false);
    expect(delivery.workingFor("t1", room.id)).toBe(false);
  });
});

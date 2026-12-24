/** What a program puts in the user's place, told from what the user typed (util/programWords.ts, user #4189). */
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { cutBeforeRefused, delivered, pointOf } from "../src/rooms/rewind.js";
import type { SeatLive } from "../src/rooms/state.js";
import { RoomStore } from "../src/rooms/store.js";
import { isTypedText } from "../src/sessions/jsonl.js";

describe("a program's words in the user's place", () => {
  const ESC = "[Request interrupted by user for tool use]\n";
  it("are none of the user's, and what the user typed is", () => {
    for (const own of ["<task-notification>\n<task-id>a</task-id>", "<system-reminder>x</system-reminder>", "Caveat: the messages below", "# AGENTS.md instructions", "[Request interrupted by user]"]) {
      expect(isTypedText(own), own).toBe(false);
      expect(pointOf("p", own, null), own).toBeNull();
    }
    for (const mine of ["修一下登录", "[Request] a form", "1 < 2"]) {
      expect(isTypedText(mine), mine).toBe(true);
      expect(pointOf("p", mine, null), mine).toMatchObject({ kind: "you", text: mine });
    }
    // These words can be typed: the list of sessions keeps them.
    expect(isTypedText("Stop hook 是什么")).toBe(true);
  });

  it("are put aside before a room's message, which is known after them", () => {
    const said = "[Room login · #4]\nFrom: @you (the user)";
    for (const before of ["", ESC, `${ESC}${ESC}`, `${ESC}<pasted_content id="x">\n`, "<task-notification>\n", `<task-notification>\n${ESC}`, "<task-notification>\n<pasted_content id=\"x\">\n"]) expect(delivered(before + said), before).toEqual({ room: "login", seq: 4 });
    expect(delivered(`看看这个\n${said}`)).toBeNull();
  });
});

describe("a member taken back after a refused reply", () => {
  it("is not taken past what the user typed, even words a program also uses (review #4282)", () => {
    const said = (uuid: string, content: string) => JSON.stringify({ type: "user", uuid, sessionId: "s", message: { role: "user", content } });
    const refused = JSON.stringify({ type: "assistant", uuid: "3", message: { stop_reason: "refusal" } });
    const cut = (text: string) => cutBeforeRefused([said("1", "[Room login · #4]\nFrom: @you (the user)\n\nhello"), said("2", text), refused], "login", 2);
    expect(cut("Stop hook 是什么")).toBeNull();
    expect(cut("<task-notification>\ndone")).not.toBeNull();
  });
});

describe("a room's message typed into a terminal, come back as its prompt", () => {
  function made(push: () => boolean | Promise<boolean>) {
    let now = 1_000_000, idle = true;
    const live = (): SeatLive => ({ state: idle ? "idle" : "busy", card: { agent: "codex", name: "dev", cwd: "/w", model: null, profile: null, mode: "default", node: null } });
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-words-")), () => now);
    const typed: string[] = [];
    const delivery = new RoomDelivery({ store, seat: live, now: () => now, push: async (_t: string, text: string): Promise<boolean> => { typed.push(text); return push(); } });
    const room = store.create({ name: "login" });
    store.seat(room.id, { terminal: "t1", was: live().card });
    return { store, delivery, room, typed, advance: (ms: number) => { now += ms; }, rest: (on: boolean) => { idle = on; } };
  }
  const settled = () => new Promise((r) => setTimeout(r, 0));

  it("is the room's, however late and whatever stands before it; the next words are the user's", async () => {
    const { store, delivery, room, typed, advance } = made(() => true);
    store.post(room.id, { from: "you", text: "@dev 看一下" });
    delivery.look();
    await settled();
    expect(typed).toHaveLength(1);
    advance(5 * 60_000);
    expect(delivery.userTyped("t1", `<some-new-wrapper>\n${typed[0]}`)).toBeNull();
    expect(delivery.userTyped("t1", `你刚收到的：\n${typed[0]!.split("\n")[0]}`)).toContain('You are in channel "login" (@dev)');
  });

  it.each(["refused", "failed"])("is not looked for when it was not given: %s", async (how) => {
    const { store, delivery, room, typed } = made(() => (how === "refused" ? false : Promise.reject(new Error("gone"))));
    store.post(room.id, { from: "you", text: "@dev 看一下" });
    delivery.look();
    await settled();
    expect(delivery.userTyped("t1", `这条怎么没到：\n${typed[0]!.split("\n")[0]}`)).toContain('You are in channel "login" (@dev)');
  });
});

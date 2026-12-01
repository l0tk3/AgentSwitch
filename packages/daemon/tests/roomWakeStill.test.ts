/** A resting Claude Code member that was never woken (user #878): what the room wrote it stayed `Sent` until the user
 *  typed into its terminal. The cause: across a restart its waiting program and its Kit stopped asking (a 403 ended
 *  them), and the service typed in only for a terminal whose Kit had spoken since it started. Delivery types in once no
 *  program takes it, and settles a seat stuck at "busy" whose screen is at rest. */

import { spawn } from "node:child_process";
import { mkdtempSync } from "node:fs";
import type { AddressInfo } from "node:net";
import { createServer as createHttp } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { TerminalHost, type Launcher } from "../src/terminals/host.js";
import { HOOK_SCRIPT } from "../src/terminals/launch.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import type { SeatLive, SeatState } from "../src/rooms/state.js";
import { RoomStore } from "../src/rooms/store.js";

function made(o: { push?: (terminal: string, text: string) => Promise<boolean>; settle?: (terminal: string) => boolean } = {}) {
  let now = 1_000_000;
  const states = new Map<string, SeatState>([["t1", "idle"]]);
  const seat = (terminal: string): SeatLive | null => {
    const state = states.get(terminal);
    return state ? { state, card: { agent: "claude-code", name: "dev", cwd: "/w", model: null, profile: null, mode: "default", node: null } } : null;
  };
  const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-wake-")), () => now);
  const delivery = new RoomDelivery({ store, seat, now: () => now, ...o });
  const room = store.create({ name: "dev" });
  store.seat(room.id, { terminal: "t1", was: seat("t1")!.card });
  return { store, delivery, room, states, advance: (ms: number) => { now += ms; }, receipt: () => store.get(room.id).receipts[1]?.dev };
}

describe("a resting member that was not woken (user #878)", () => {
  it("gets the message typed in once its waiting program has gone — a service started again knows no program at all", async () => {
    const pushed: string[] = [];
    const { store, delivery, room, advance, receipt } = made({ push: async (_t, text) => (pushed.push(text), true) });
    // A program asked, and went (its request ended without an answer: the service restarting under it).
    const gone = new AbortController();
    const asked = delivery.wait("t1", gone.signal);
    gone.abort();
    await asked;
    store.post(room.id, { from: "you", text: "@dev 帮我安装一下更新" });
    delivery.look();
    expect(pushed).toHaveLength(0);   // left to the program for a moment: it may come back
    expect(receipt()).toBe("sent");
    advance(16_000);
    delivery.look();
    await new Promise((r) => setTimeout(r, 0));
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toContain("帮我安装一下更新");
    expect(receipt()).toBe("delivered");
    // A service that started again: no program known, typed in at once.
    const fresh = made({ push: async (_t, text) => (pushed.push(text), true) });
    fresh.store.post(fresh.room.id, { from: "you", text: "@dev 再来一条" });
    fresh.delivery.look();
    await new Promise((r) => setTimeout(r, 0));
    expect(fresh.receipt()).toBe("delivered");
  });

  it("settles a seat said to be at work whose screen is at rest, and gives it the message; one really at work waits", async () => {
    const pushed: string[] = [];
    let resting = false;
    const { store, delivery, room, states, receipt } = made({ push: async (_t, text) => (pushed.push(text), true), settle: () => { if (!resting) return false; states.set("t1", "idle"); return true; } });
    states.set("t1", "busy");
    store.post(room.id, { from: "you", text: "@dev 在吗" });
    delivery.look();
    expect(receipt()).toBe("queued");
    resting = true;
    delivery.look();
    await new Promise((r) => setTimeout(r, 0));
    expect(pushed).toHaveLength(1);
    expect(receipt()).toBe("delivered");
  });

  it("a program that is there takes it at once, as before", async () => {
    const pushed: string[] = [];
    const { store, delivery, room, receipt } = made({ push: async (_t, text) => (pushed.push(text), true) });
    const waiting = delivery.wait("t1");
    store.post(room.id, { from: "you", text: "@dev 你好" });
    delivery.look();
    expect(await waiting).toMatchObject({ text: expect.stringContaining("你好") });
    expect(pushed).toHaveLength(0);
    expect(receipt()).toBe("delivered");
  });
});

describe("a Claude Code said to be at work, at rest on its screen", () => {
  const FAKE = join(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs");
  const closers: (() => void)[] = [];
  afterEach(() => { for (const c of closers.splice(0)) c(); });
  const launcher: Launcher = (req) => ({ file: process.execPath, args: [FAKE], env: { ...(process.env as Record<string, string>), AGENTSWITCH_TERMINAL_ID: req.id }, hooks: true });
  const until = async (get: () => boolean, ms = 8000) => { const end = Date.now() + ms; while (!get()) { if (Date.now() > end) throw new Error("timed out"); await new Promise((r) => setTimeout(r, 20)); } };

  async function working(lines: string[]) {
    let now = 5_000_000;
    const host = new TerminalHost({ launcher, idleAfterMs: 10_000_000, now: () => now });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await until(() => host.screenTail(info.id, 20).join("\n").includes("fake agent ready"));
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    await host.hook(info.id, token, { event: "UserPromptSubmit", payload: { session_id: "s-1" } });
    for (const line of lines) host.write(info.id, `${line}\r`);
    await until(() => host.screenTail(info.id, 20).join("\n").includes(lines.at(-1)!.startsWith("suggest") ? "❯" : "Pondering"));
    return { host, id: info.id, advance: (ms: number) => { now += ms; } };
  }

  it("is put right — its turn's end was lost — once its screen has stayed at rest a while", async () => {
    const { host, id, advance } = await working(["suggest Ask anything"]);
    expect(host.get(id)!.status).toBe("working");
    expect(host.restingOnScreen(id)).toBe(false);   // just started its turn
    advance(21_000);
    expect(host.restingOnScreen(id)).toBe(false);   // at rest from now on: counted
    advance(21_000);
    expect(host.restingOnScreen(id)).toBe(true);
    expect(host.get(id)!.status).toBe("idle");
  }, 30_000);

  it("is left at work while its working line is on its screen", async () => {
    const { host, id, advance } = await working(["working 3.4k"]);
    advance(21_000);
    expect(host.restingOnScreen(id)).toBe(false);
    advance(21_000);
    expect(host.restingOnScreen(id)).toBe(false);
    expect(host.get(id)!.status).toBe("working");
  }, 30_000);
});

describe("Claude Code's waiting program across a restart of the service", () => {
  it("asks again when the service does not know its terminal yet (403), and wakes the agent with what comes", async () => {
    let asked = 0;
    const server = createHttp((req, res) => {
      asked += 1;
      req.resume();
      // The service started again and has not taken this terminal up yet: twice; then the message.
      if (asked <= 2) { res.writeHead(403, { "content-type": "application/json" }); res.end('{"error":"unknown terminal or hook token"}'); return; }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ text: "[Room dev · #187] 帮我安装一下更新" }));
    });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", () => r()));
    const port = (server.address() as AddressInfo).port;
    const child = spawn(process.execPath, [HOOK_SCRIPT, "wait"], { env: { ...process.env, AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${port}`, AGENTSWITCH_TERMINAL_ID: "t1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok" }, stdio: ["ignore", "ignore", "pipe"] });
    let said = "";
    child.stderr!.on("data", (d: Buffer) => { said += d.toString(); });
    const code = await new Promise<number | null>((r) => child.on("exit", r));
    server.close();
    expect(asked).toBe(3);
    expect(code).toBe(2);   // Claude Code's asyncRewake: exit 2 with the text on stderr wakes the session
    expect(said).toContain("帮我安装一下更新");
  }, 30_000);
});

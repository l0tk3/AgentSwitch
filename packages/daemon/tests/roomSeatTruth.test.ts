/** A resting seat tells the truth when `host.say` cannot deliver to it (lead #2895): draft in input box, list on
 *  screen, first-run setup, auto-retry in flight, post-turn confirmation hold, missing prompt, or unsupported harness
 *  without a live waiter. Never leaks terminal input text; delivers automatically on `look()` once the blocker clears. */

import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { seatLive, seatState, seatView } from "../src/api/rooms.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { RoomKit } from "../src/rooms/kit.js";
import { WAITER_RECONNECTING } from "../src/rooms/state.js";
import { RoomStore } from "../src/rooms/store.js";
import { SAY_BLOCK_REASONS, TerminalHost, type Companion, type Launcher, type TerminalEvent, type TerminalInfo } from "../src/terminals/host.js";
import { AGY_STATUS_EVENT } from "../src/terminals/agy.js";
import { OpenCodeCompanion } from "../src/terminals/opencodeTerminal.js";
import type { StdioServe } from "../src/harness/opencodeStdio.js";

const FAKE = join(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs");

function fakeLauncher(extra: { companion?: () => Companion; acp?: boolean } = {}): Launcher {
  return (req) => ({
    file: process.execPath,
    args: [FAKE],
    env: { ...(process.env as Record<string, string>), AGENTSWITCH_TERMINAL_ID: req.id },
    hooks: true,
    ...(extra.acp ? { acp: true } : {}),
    ...(extra.companion ? { companion: extra.companion() } : {}),
  });
}

function hookTokenOf(host: TerminalHost, id: string): string {
  return (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
}

const outText = (events: readonly TerminalEvent[]): string => events.filter((e) => e.type === "output").map((e) => e.data).join("");
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const until = async (ok: () => boolean, ms = 5000) => {
  const end = Date.now() + ms;
  while (!ok()) {
    if (Date.now() > end) throw new Error("timed out");
    await sleep(15);
  }
};

describe("idle seat truth when host.say refuses (#2895)", () => {
  const closers: (() => void)[] = [];
  afterEach(() => { for (const c of closers.splice(0)) c(); });

  it("reports draft in agy input without leaking its text, keeps receipt sent, and delivers via look() once cleared (user #3972: back after #3903)", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-seat-truth-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20 });
    closers.push(() => host.closeAll());

    const lead = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const pixel = await host.spawn({ harness: "agy", cwd: tmpdir() });
    const pixelEvents: TerminalEvent[] = [];
    host.subscribe(pixel.id, null, (e) => pixelEvents.push(e));
    await until(() => host.get(lead.id)!.title === "fake agent" && host.get(pixel.id)!.title === "fake agent");

    const store = new RoomStore(dir);
    let delivery!: RoomDelivery;
    const seat = (id: string) => seatLive(host.get(id), delivery.waiterState(id));
    delivery = new RoomDelivery({ store, seat, push: (id, text) => host.say(id, text) });
    const kit = new RoomKit({ store, seat, delivery });

    const room = store.create({ name: "开发组" });
    const leadSeat = store.seat(room.id, { terminal: lead.id, was: { agent: "claude-code", name: "lead", cwd: tmpdir(), model: null, profile: null } });
    const pixelSeat = store.seat(room.id, { terminal: pixel.id, was: { agent: "agy", name: "pixel", cwd: tmpdir(), model: null, profile: null } });

    // Leave a secret draft in agy's input box while agy is idle.
    const secret = "top-secret-unsent-draft-9942";
    host.write(pixel.id, `agy-typed ${secret}\r`);
    await until(() => host.screen(pixel.id).rows.some((r) => r.includes(secret)));

    const pixelInfo = host.get(pixel.id)!;
    expect(pixelInfo.status).toBe("idle");
    expect(seatState(pixelInfo)).toBe("idle");
    expect(seatLive(pixelInfo)).toMatchObject({ state: "idle", sayBlocked: "输入框里有字" });
    expect(seatView(pixelSeat, host).sayBlocked).toBe("输入框里有字");

    // room_info reports the truth and NEVER leaks the draft contents.
    const infoBlocked = (await kit.call(lead.id, "room_info", { show: "members" })).text;
    expect(infoBlocked).toContain("idle，但现在打不进去：输入框里有字");
    expect(infoBlocked).not.toContain(secret);
    expect(JSON.stringify(pixelInfo)).not.toContain(secret);

    // room_post also reports blocked status; receipt stays "sent" and nothing is typed into pixel's terminal.
    const posted = (await kit.call(lead.id, "room_post", { text: `@${pixelSeat.handle} 看下这个需求` })).text;
    expect(posted).toContain(`@${pixelSeat.handle}: idle，但现在打不进去：输入框里有字`);
    expect(posted).not.toContain(secret);
    await sleep(30);
    expect(store.get(room.id).receipts[1]?.[pixelSeat.handle]).toBe("sent");
    expect(outText(pixelEvents)).not.toContain("看下这个需求");

    // Repeated look() while draft remains keeps receipt "sent" without typing.
    delivery.look();
    await sleep(30);
    expect(store.get(room.id).receipts[1]?.[pixelSeat.handle]).toBe("sent");
    expect(outText(pixelEvents)).not.toContain("看下这个需求");

    // Clear the draft -> empty `> ` prompt returns -> room_info reports ready, look() delivers automatically.
    host.write(pixel.id, "agy-answer\r");
    await until(() => !host.screen(pixel.id).rows.some((r) => r.includes(secret)) && host.screen(pixel.id).rows.some((r) => r.includes("pong")));
    expect(seatLive(host.get(pixel.id))).toMatchObject({ state: "idle" });
    expect(seatLive(host.get(pixel.id))?.sayBlocked).toBeUndefined();
    expect(seatView(pixelSeat, host).sayBlocked).toBeUndefined();

    const infoClear = (await kit.call(lead.id, "room_info", { show: "members" })).text;
    const pixelSection = infoClear.slice(infoClear.indexOf(`@${pixelSeat.handle}`));
    expect(pixelSection).toContain("idle: it gets the message now");
    expect(pixelSection).not.toContain("打不进去");

    delivery.look();
    await until(() => outText(pixelEvents).includes("看下这个需求"));
    await until(() => store.get(room.id).receipts[1]?.[pixelSeat.handle] === "delivered");
    expect(leadSeat.handle).toBe("lead");
  }, 20_000);

  it("explains missing input line, person-opened /model list, agent trust list, and first-run setup accurately", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-seat-screens-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 60 });
    closers.push(() => host.closeAll());

    const cc = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const agy = await host.spawn({ harness: "agy", cwd: tmpdir() });
    await until(() => host.get(cc.id)!.title === "fake agent" && host.get(agy.id)!.title === "fake agent");

    // 1. Fresh fake terminal has no `❯` prompt line yet -> "屏幕上没看到输入框".
    expect(seatLive(host.get(cc.id))).toMatchObject({ state: "idle", sayBlocked: "屏幕上没看到输入框" });
    expect(await host.say(cc.id, "nope")).toBe(false);

    // Draw empty `❯ ` prompt -> ready!
    host.write(cc.id, "setup-done\r");
    await until(() => host.screen(cc.id).rows.some((r) => r.includes("❯")));
    expect(seatLive(host.get(cc.id))?.sayBlocked).toBeUndefined();

    // 2. Person-opened `/model` list (`choices.own === true`): seatState stays "idle", sayBlocked explains list on screen.
    host.byPerson(cc.id, { command: true });
    host.write(cc.id, "/model\r");
    await until(() => host.get(cc.id)?.choices?.own === true);
    expect(seatState(host.get(cc.id))).toBe("idle");
    expect(seatLive(host.get(cc.id))).toMatchObject({ state: "idle", sayBlocked: "屏幕上有选项列表" });
    expect(await host.say(cc.id, "blocked-by-menu")).toBe(false);

    // Confirm menu item & redraw empty prompt -> unblocked.
    host.write(cc.id, "\r");
    await until(() => host.screen(cc.id).rows.some((r) => r.includes("Model changed to")));
    host.write(cc.id, "setup-done\r");
    await until(() => host.screen(cc.id).rows.some((r) => r.includes("❯")) && !host.screen(cc.id).rows.some((r) => r.includes("Select Model")));
    expect(seatLive(host.get(cc.id))?.sayBlocked).toBeUndefined();

    // 3. Agent-initiated `trust` list: immediately blocked before choiceLookMs, then transitions to `waiting`.
    host.write(cc.id, "trust\r");
    await until(() => host.screen(cc.id).rows.some((r) => r.includes("Yes, I trust this folder")));
    // Right away (or after choiceLookMs): never falsely says ready.
    const liveTrustNow = seatLive(host.get(cc.id))!;
    expect(liveTrustNow.state === "waiting" || liveTrustNow.sayBlocked === "屏幕上有选项列表").toBe(true);
    await until(() => host.get(cc.id)?.choices !== null && !host.get(cc.id)?.choices?.own);
    expect(seatState(host.get(cc.id))).toBe("waiting");
    expect(seatLive(host.get(cc.id))?.sayBlocked).toBeUndefined();

    // 4. First-run setup screen (`setup-agy`) -> "正在做首次设置" (not falsely "输入框里有字").
    host.write(agy.id, "setup-agy\r");
    await until(() => host.screen(agy.id).rows.some((r) => r.includes("Terms of Service")));
    expect(seatLive(host.get(agy.id))).toMatchObject({ state: "idle", sayBlocked: "正在做首次设置" });
    expect(await host.say(agy.id, "blocked-by-setup")).toBe(false);
    host.write(agy.id, "agy-answer\r");
    await until(() => host.screen(agy.id).rows.some((r) => r.includes("pong")));
    expect(seatLive(host.get(agy.id))?.sayBlocked).toBeUndefined();
  }, 20_000);

  it("reports auto-retry in flight and post-turn confirmation holds (codexLook, agyHolding), then delivers when settled", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-seat-retry-hold-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 80,
      autoRetryStartMs: 140,
      agyError: () => null,
    });
    closers.push(() => host.closeAll());

    const cc = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const codex = await host.spawn({ harness: "codex", cwd: tmpdir() });
    const agy = await host.spawn({ harness: "agy", cwd: tmpdir() });
    await until(() => host.get(cc.id)!.title === "fake agent" && host.get(codex.id)!.title === "fake agent" && host.get(agy.id)!.title === "fake agent");

    // 1. Claude Code auto-retry pending & awaiting-start -> "正在自动重试".
    host.write(cc.id, "setup-done\r");
    await until(() => host.screen(cc.id).rows.some((r) => r.includes("❯")));
    const ccTok = hookTokenOf(host, cc.id);
    await host.hook(cc.id, ccTok, { event: "UserPromptSubmit", payload: { prompt: "work" } });
    await host.hook(cc.id, ccTok, { event: "StopFailure", payload: { last_assistant_message: "API Error: 503 Service Unavailable" } });
    expect(seatLive(host.get(cc.id))).toMatchObject({ state: "idle", sayBlocked: "正在自动重试" });
    expect(await host.say(cc.id, "wait")).toBe(false);

    // Wait for auto-retry to send and expire autoRetryStartMs -> ready again.
    await until(() => seatLive(host.get(cc.id))?.sayBlocked === undefined, 3000);
    expect(await host.say(cc.id, "ready-now")).toBe(true);

    // 2. Codex error confirmation hold (`codexLook !== null`, OSC error arrives before error block) -> "正在确认上一轮结果".
    const codexTok = hookTokenOf(host, codex.id);
    await host.hook(codex.id, codexTok, { event: "UserPromptSubmit", payload: { prompt: "go" } });
    host.write(codex.id, "codex-err-late 400 Bad Request\r");
    await until(() => host.get(codex.id)?.sayBlocked === "正在确认上一轮结果", 2000);
    expect(seatLive(host.get(codex.id))).toMatchObject({ state: "idle", sayBlocked: "正在确认上一轮结果" });
    expect(await host.say(codex.id, "hold")).toBe(false);
    await until(() => seatLive(host.get(codex.id))?.sayBlocked === undefined, 2000);

    // 3. Agy post-turn confirmation hold (`agyHolding`) -> "正在确认上一轮结果".
    host.write(agy.id, "agy-answer\r");
    await until(() => host.screen(agy.id).rows.some((r) => r.includes("pong")));
    const agyTok = hookTokenOf(host, agy.id);
    await host.hook(agy.id, agyTok, { event: AGY_STATUS_EVENT, payload: { agent_state: "working", session_id: "c1", at: 100 } });
    await host.hook(agy.id, agyTok, { event: AGY_STATUS_EVENT, payload: { agent_state: "error", session_id: "c1", at: 200 } });
    expect(seatLive(host.get(agy.id))).toMatchObject({ state: "idle", sayBlocked: "正在确认上一轮结果" });
    expect(await host.say(agy.id, "hold-agy")).toBe(false);
    await until(() => seatLive(host.get(agy.id))?.sayBlocked === undefined, 2000);
    expect(await host.say(agy.id, "after-agy-hold")).toBe(true);
  }, 20_000);

  it("handles pi, active waiting programs, OpenCode companion, ACP, and permission waits accurately", async () => {
    let now = 1_000_000;
    const dir = mkdtempSync(join(tmpdir(), "as-seat-ways-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));

    let ocReady = true;
    const ocSent: string[] = [];
    const ocCompanion = (): Companion => ({
      start: async () => ({ args: [FAKE], env: { ...(process.env as Record<string, string>) } }),
      attach: () => undefined,
      stop: () => undefined,
      sayState: () => (ocReady ? "ready" : "none"),
      say: async (text) => { if (!ocReady) return false; ocSent.push(text); return true; },
    });

    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, now: () => now });
    const ocHost = new TerminalHost({ launcher: fakeLauncher({ companion: ocCompanion }), choiceLookMs: 20, now: () => now });
    const acpHost = new TerminalHost({ launcher: fakeLauncher({ acp: true }), choiceLookMs: 20, autoRetryDelayMs: 80, autoRetryStartMs: 140, now: () => now });
    closers.push(() => { host.closeAll(); ocHost.closeAll(); acpHost.closeAll(); });

    const pi = await host.spawn({ harness: "pi", cwd: tmpdir() });
    const cc = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const oc = await ocHost.spawn({ harness: "opencode", cwd: tmpdir() });
    const acp = await acpHost.spawn({ harness: "codex", cwd: tmpdir() });
    await until(() => host.get(pi.id)!.title === "fake agent" && host.get(cc.id)!.title === "fake agent" && ocHost.get(oc.id)!.title === "fake agent" && acpHost.get(acp.id)!.title === "fake agent");

    const store = new RoomStore(dir, () => now);
    // Deliberately pass 1-arg `seatLive(host.get(id))` (without `waitingNow`) to verify RoomKit + RoomDelivery still honor active waiters!
    const delivery = new RoomDelivery({ store, seat: (id) => seatLive(host.get(id)), push: (id, text) => host.say(id, text), now: () => now });
    const kit = new RoomKit({ store, seat: (id) => seatLive(host.get(id)), delivery });
    const room = store.create({ name: "r" });
    store.seat(room.id, { terminal: cc.id, was: { agent: "claude-code", name: "cc", cwd: tmpdir(), model: null, profile: null } });
    store.seat(room.id, { terminal: pi.id, was: { agent: "pi", name: "pi", cwd: tmpdir(), model: null, profile: null } });

    // 1. pi without waiter -> blocked ("该终端不支持直接输入投递").
    expect(seatLive(host.get(pi.id))).toMatchObject({ state: "idle", sayBlocked: "该终端不支持直接输入投递" });
    expect((await kit.call(cc.id, "room_info", { show: "members" })).text).toContain("idle，但现在打不进去：该终端不支持直接输入投递");
    expect(await host.say(pi.id, "nope")).toBe(false);

    // pi WITH active waiter -> room_info reports ready and delivery wakes via waiter!
    const piWait = delivery.wait(pi.id);
    expect((await kit.call(cc.id, "room_info", { show: "members" })).text).toContain("idle: it gets the message now");
    const piPost = (await kit.call(cc.id, "room_post", { text: "@pi 收到吗" })).text;
    expect(piPost).toContain("@pi: idle: it gets the message now");
    expect(await piWait).toMatchObject({ text: expect.stringContaining("@pi 收到吗") });
    expect(store.get(room.id).receipts[1]?.pi).toBe("delivered");

    // 2. Claude Code with draft + active waiter -> wakes via waiter; after waiter aborts & GONE_MS passes -> blocked by draft!
    host.write(cc.id, "noinput draft-secret\r");
    await until(() => host.screen(cc.id).rows.some((r) => r.includes("draft-secret")));
    const ctl = new AbortController();
    const ccWait = delivery.wait(cc.id, ctl.signal);
    expect(seatLive(host.get(cc.id), delivery.waiterState(cc.id))?.sayBlocked).toBeUndefined();
    ctl.abort();
    await ccWait;
    expect(seatLive(host.get(cc.id), delivery.waiterState(cc.id))).toMatchObject({ state: "idle", sayBlocked: WAITER_RECONNECTING });
    now += 20_000;
    expect(seatLive(host.get(cc.id), delivery.waiterState(cc.id))).toMatchObject({ state: "idle", sayBlocked: "屏幕上没看到输入框" });
    expect((await kit.call(pi.id, "room_info", { show: "members" })).text).toContain("idle，但现在打不进去：屏幕上没看到输入框");

    // 3. OpenCode companion ready -> not blocked even with no prompt line; when companion has no session yet -> falls back to typing checks.
    expect(seatLive(ocHost.get(oc.id))?.sayBlocked).toBeUndefined();
    expect(await ocHost.say(oc.id, "hello-oc")).toBe(true);
    expect(ocSent).toEqual(["hello-oc"]);
    ocReady = false;
    expect(seatLive(ocHost.get(oc.id))).toMatchObject({ state: "idle", sayBlocked: "屏幕上没看到输入框" });
    ocHost.write(oc.id, "noinput oc-draft\r");
    await until(() => ocHost.screen(oc.id).rows.some((r) => r.includes("oc-draft")));
    expect(seatLive(ocHost.get(oc.id))).toMatchObject({ state: "idle", sayBlocked: "屏幕上没看到输入框" });
    expect(await ocHost.say(oc.id, "blocked-oc")).toBe(false);

    // 4. ACP delivery requires a live waiter, never direct terminal input (#7067, #7115).
    expect(seatLive(acpHost.get(acp.id))?.sayBlocked).toBe(WAITER_RECONNECTING);
    expect(seatLive(acpHost.get(acp.id), "live")?.sayBlocked).toBeUndefined();
    expect(await acpHost.say(acp.id, "hello-acp")).toBe(false);

    // 5. Waiting on permission -> `host.sayBlocked` explains waiting, `seatState` is `waiting`.
    const ccTok = hookTokenOf(host, cc.id);
    const perm = host.hook(cc.id, ccTok, { event: "PermissionRequest", payload: { tool_name: "Bash", tool_input: { command: "ls" } } });
    await until(() => host.get(cc.id)?.permissions.length === 1);
    expect(host.sayBlocked(cc.id)).toBe("正在等权限或回答");
    expect(seatState(host.get(cc.id))).toBe("waiting");
    host.decide(cc.id, host.get(cc.id)!.permissions[0]!.id, "deny");
    await perm;

    // 6. Synthetic TerminalInfo with `choices.own === true` or `permissions` still works in `seatLive`, and no reason uses `。`.
    const synthOwn = { id: "s1", harness: "codex", cwd: "/w", workdir: "/w", model: null, modelNow: null, modeNow: null, mode: "default", name: "x", status: "idle", notices: [], permissions: [], choices: { title: "Models", options: [{ label: "a" }], selected: 0, own: true }, profile: null } as unknown as TerminalInfo;
    expect(seatLive(synthOwn)).toMatchObject({ state: "idle", sayBlocked: "屏幕上有选项列表" });
    for (const reason of [...Object.values(SAY_BLOCK_REASONS), WAITER_RECONNECTING]) expect(reason).not.toContain("。");
  }, 20_000);

  it("distinguishes live waiter from 15s reconnect grace window and keeps delivered reply accurate (review #2902)", async () => {
    let now = 2_000_000;
    const dir = mkdtempSync(join(tmpdir(), "as-seat-grace-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, now: () => now });
    closers.push(() => host.closeAll());

    const sender = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const cc = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const ccEvents: TerminalEvent[] = [];
    host.subscribe(cc.id, null, (e) => ccEvents.push(e));
    await until(() => host.get(sender.id)!.title === "fake agent" && host.get(cc.id)!.title === "fake agent");

    const store = new RoomStore(dir, () => now);
    let delivery!: RoomDelivery;
    const seat = (id: string) => seatLive(host.get(id), delivery.waiterState(id));
    delivery = new RoomDelivery({ store, seat, push: (id, text) => host.say(id, text), now: () => now });
    const kit = new RoomKit({ store, seat, delivery });

    const room = store.create({ name: "宽限期验证" });
    store.seat(room.id, { terminal: sender.id, was: { agent: "claude-code", name: "lead", cwd: tmpdir(), model: null, profile: null } });
    store.seat(room.id, { terminal: cc.id, was: { agent: "claude-code", name: "cc", cwd: tmpdir(), model: null, profile: null } });

    const secret = "grace-secret-draft-77";
    host.write(cc.id, `noinput ${secret}\r`);
    await until(() => host.screen(cc.id).rows.some((r) => r.includes(secret)));

    // 1. Live waiter picks up message -> room_post answers as delivered ("idle: it gets the message now"), NOT reconnecting!
    const liveWait = delivery.wait(cc.id);
    expect((await kit.call(sender.id, "room_info", { show: "members" })).text).toContain("@cc —");
    const liveInfo = (await kit.call(sender.id, "room_info", { show: "members" })).text;
    expect(liveInfo.slice(liveInfo.indexOf("@cc"))).toContain("idle: it gets the message now");
    const firstPost = (await kit.call(sender.id, "room_post", { text: "@cc 活跃接走" })).text;
    expect(firstPost).toContain("@cc: idle: it gets the message now");
    expect(firstPost).not.toContain(WAITER_RECONNECTING);
    expect(await liveWait).toMatchObject({ text: expect.stringContaining("@cc 活跃接走") });
    expect(store.get(room.id).receipts[1]?.cc).toBe("delivered");

    // 2. Aborted waiter enters 15s grace window -> 0ms..14999ms reports WAITER_RECONNECTING and keeps receipt "sent".
    const ctl = new AbortController();
    const aborted = delivery.wait(cc.id, ctl.signal);
    ctl.abort();
    await aborted;

    const gracePost = (await kit.call(sender.id, "room_post", { text: "@cc 宽限期内" })).text;
    expect(gracePost).toContain(`@cc: idle，但现在打不进去：${WAITER_RECONNECTING}`);
    expect(gracePost).not.toContain("it gets the message now");
    expect(gracePost).not.toContain(secret);
    expect(store.get(room.id).receipts[2]?.cc).toBe("sent");

    // At 14999ms: still in grace window -> still WAITER_RECONNECTING, still "sent", nothing typed.
    now += 14_999;
    delivery.look();
    await sleep(25);
    expect(store.get(room.id).receipts[2]?.cc).toBe("sent");
    const info14999 = (await kit.call(sender.id, "room_info", { show: "members" })).text;
    expect(info14999.slice(info14999.indexOf("@cc"))).toContain(`idle，但现在打不进去：${WAITER_RECONNECTING}`);
    expect(info14999).not.toContain(secret);
    expect(outText(ccEvents)).not.toContain("宽限期内");

    // At 15000ms: grace ends -> falls back to host.say -> reports draft without leaking text, receipt stays "sent".
    now += 1;
    delivery.look();
    await sleep(25);
    expect(store.get(room.id).receipts[2]?.cc).toBe("sent");
    const info15000 = (await kit.call(sender.id, "room_info", { show: "members" })).text;
    expect(info15000.slice(info15000.indexOf("@cc"))).toContain("idle，但现在打不进去：屏幕上没看到输入框");
    expect(info15000).not.toContain(secret);
    expect(outText(ccEvents)).not.toContain("宽限期内");

    // 3. Clear draft -> room_info reports ready, next look() delivers automatically!
    host.write(cc.id, "setup-done\r");
    await until(() => !host.screen(cc.id).rows.some((r) => r.includes(secret)) && host.screen(cc.id).rows.some((r) => r.includes("❯")));
    const infoReady = (await kit.call(sender.id, "room_info", { show: "members" })).text;
    expect(infoReady.slice(infoReady.indexOf("@cc"))).toContain("idle: it gets the message now");
    delivery.look();
    await until(() => outText(ccEvents).includes("宽限期内"));
    await until(() => store.get(room.id).receipts[2]?.cc === "delivered");
  }, 20_000);

  it("reports learning commands while learnCommands holds `/` in the input box, then clears once done", async () => {
    const slashLauncher: Launcher = (req) => ({
      file: process.execPath,
      args: [FAKE],
      env: { ...(process.env as Record<string, string>), AGENTSWITCH_TERMINAL_ID: req.id, FAKE_SLASH: "1" },
      hooks: true,
    });
    const host = new TerminalHost({ launcher: slashLauncher, choiceLookMs: 20 });
    closers.push(() => host.closeAll());
    const codex = await host.spawn({ harness: "codex", cwd: tmpdir() });
    await until(() => host.get(codex.id)!.title === "fake agent");
    host.write(codex.id, "raw\r");
    await until(() => host.screen(codex.id).rows.some((r) => r.includes("raw on")));
    host.write(codex.id, "suggest Ask anything\r");
    await until(() => host.screen(codex.id).rows.some((r) => r.includes("❯")));
    expect(seatLive(host.get(codex.id))?.sayBlocked).toBeUndefined();

    const learning = host.learnCommands(codex.id);
    await until(() => host.get(codex.id)?.sayBlocked === "正在读取命令列表", 2000);
    expect(seatLive(host.get(codex.id))).toMatchObject({ state: "idle", sayBlocked: "正在读取命令列表" });
    expect(await host.say(codex.id, "during-learn")).toBe(false);
    await learning;
    await until(() => seatLive(host.get(codex.id))?.sayBlocked === undefined, 3000);
    expect(await host.say(codex.id, "after-learn")).toBe(true);
  }, 20_000);

  it("handles real OpenCodeCompanion 503 failure, recovery, first-try 204, and 404->new-session failover (#2903, #2904)", async () => {
    let sessions: { id: string; parentID?: string; time: { created: number } }[] = [];
    let activeSessions: Record<string, unknown> = {};
    let sessionDetails: Record<string, { id: string; parentID?: string; title?: string; agent?: string }> = {};
    let promptHandler: (id: string) => { status: number; body?: string } | Promise<{ status: number; body?: string }> = () => ({ status: 204 });
    const postedSessions: string[] = [];

    const server = createServer((req, res) => {
      req.resume();
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      if (url.pathname === "/api/session/active") { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ data: activeSessions })); return; }
      if (url.pathname === "/api/permission/request" || url.pathname === "/api/form") { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ data: [] })); return; }
      if (url.pathname === "/api/event") { res.writeHead(200, { "content-type": "text/event-stream" }); return; }
      if (req.method === "GET" && url.pathname === "/api/session") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ data: sessions }));
        return;
      }
      const sm = /^\/api\/session\/([^/]+)$/.exec(url.pathname);
      if (req.method === "GET" && sm) {
        const sid = decodeURIComponent(sm[1]!);
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ data: sessionDetails[sid] ?? { id: sid, title: sid, agent: "build" } }));
        return;
      }
      const pm = /^\/api\/session\/([^/]+)\/prompt$/.exec(url.pathname);
      if (req.method === "POST" && pm) {
        const sid = decodeURIComponent(pm[1]!);
        postedSessions.push(sid);
        void Promise.resolve(promptHandler(sid)).then((reply) => {
          res.writeHead(reply.status, { "content-type": "application/json" });
          res.end(reply.body ?? "");
        });
        return;
      }
      res.writeHead(404).end();
    });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", () => r()));
    closers.push(() => server.close());
    const port = (server.address() as AddressInfo).port;
    const fakeServe = async (): Promise<StdioServe> => ({
      url: `http://127.0.0.1:${port}`,
      password: "pw",
      stderrTail: () => "",
      child: { once: () => undefined, kill: () => true } as unknown as StdioServe["child"],
    });

    const spawnOc = async (o: { args?: readonly string[]; pollMs?: number } = {}) => {
      const comp = new OpenCodeCompanion({ binary: "opencode", cwd: tmpdir(), env: {}, args: o.args ?? [], asks: false, pollMs: o.pollMs ?? 60_000, serve: fakeServe });
      const launcher: Launcher = (req) => ({
        file: process.execPath,
        args: [FAKE],
        env: { ...(process.env as Record<string, string>), AGENTSWITCH_TERMINAL_ID: req.id },
        hooks: false,
        companion: {
          start: async () => { await comp.start(); return { args: [FAKE], env: { ...(process.env as Record<string, string>), AGENTSWITCH_TERMINAL_ID: req.id } }; },
          attach: (link) => comp.attach(link),
          stop: () => comp.stop(),
          sayState: () => comp.sayState(),
          say: (text) => comp.say(text),
        },
      });
      const host = new TerminalHost({ launcher, choiceLookMs: 20 });
      closers.push(() => host.closeAll());
      const sender = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
      const oc = await host.spawn({ harness: "opencode", cwd: tmpdir() });
      await until(() => host.get(sender.id)!.title === "fake agent" && host.get(oc.id)!.title === "fake agent");
      const dir = mkdtempSync(join(tmpdir(), "as-seat-oc-"));
      closers.push(() => rmSync(dir, { recursive: true, force: true }));
      const store = new RoomStore(dir);
      let delivery!: RoomDelivery;
      const seat = (id: string) => seatLive(host.get(id), delivery.waiterState(id));
      delivery = new RoomDelivery({ store, seat, push: (id, text) => host.say(id, text) });
      const kit = new RoomKit({ store, seat, delivery });
      const room = store.create({ name: "oc-room" });
      store.seat(room.id, { terminal: sender.id, was: { agent: "claude-code", name: "lead", cwd: tmpdir(), model: null, profile: null } });
      store.seat(room.id, { terminal: oc.id, was: { agent: "opencode", name: "oc", cwd: tmpdir(), model: null, profile: null } });
      return { host, sender, oc, store, delivery, kit, room };
    };

    // A (#2903): GET finds ses_1, POST returns 503 while terminal has draft -> sending during post, failed afterwards (no 503/draft leaked), recovers on 204!
    {
      const { host, sender, oc, store, delivery, kit, room } = await spawnOc();
      host.write(oc.id, "noinput oc-secret-draft\r");
      await until(() => host.screen(oc.id).rows.some((r) => r.includes("oc-secret-draft")));
      sessions = [{ id: "ses_1", time: { created: Date.now() } }];
      promptHandler = () => ({ status: 503, body: '{"error":"upstream-secret-503"}' });

      const postText = (await kit.call(sender.id, "room_post", { text: "@oc 试一下" })).text;
      expect(postText).toContain("@oc: idle，正在尝试投递");
      expect(postText).not.toContain("屏幕上没看到输入框");
      expect(postText).not.toContain("oc-secret-draft");

      await until(() => host.get(oc.id)?.sayBlocked === SAY_BLOCK_REASONS.companionFailed);
      expect(store.get(room.id).receipts[1]?.oc).toBe("sent");
      const failInfo = (await kit.call(sender.id, "room_info", { show: "members" })).text;
      expect(failInfo.slice(failInfo.indexOf("@oc"))).toContain(`idle，但现在打不进去：${SAY_BLOCK_REASONS.companionFailed}`);
      expect(failInfo).not.toContain("503");
      expect(failInfo).not.toContain("upstream-secret-503");
      expect(failInfo).not.toContain("oc-secret-draft");

      // Server recovers -> look() retries and delivers!
      promptHandler = () => ({ status: 204 });
      delivery.look();
      await until(() => store.get(room.id).receipts[1]?.oc === "delivered");
      const okInfo = (await kit.call(sender.id, "room_info", { show: "members" })).text;
      expect(okInfo.slice(okInfo.indexOf("@oc"))).toContain("idle: it gets the message now");
    }

    // B (#2903 reverse): first GET finds ses_ok and POST returns 204 while terminal has draft -> room_post says 正在尝试投递 (not 输入框里有字), then delivered!
    {
      const { host, sender, oc, store, kit, room } = await spawnOc();
      host.write(oc.id, "noinput oc-reverse-draft\r");
      await until(() => host.screen(oc.id).rows.some((r) => r.includes("oc-reverse-draft")));
      sessions = [{ id: "ses_ok", time: { created: Date.now() } }];
      promptHandler = () => ({ status: 204 });

      const postText = (await kit.call(sender.id, "room_post", { text: "@oc 首次成功" })).text;
      expect(postText).toContain("@oc: idle，正在尝试投递");
      expect(postText).not.toContain("屏幕上没看到输入框");
      await until(() => store.get(room.id).receipts[1]?.oc === "delivered");
      const okInfo = (await kit.call(sender.id, "room_info", { show: "members" })).text;
      expect(okInfo.slice(okInfo.indexOf("@oc"))).toContain("idle: it gets the message now");
    }

    // C (#2904): ses_old returns 404, then list replaces it with ses_new returning 204 -> next look() must NOT stay stuck on ses_old!
    {
      postedSessions.length = 0;
      const { host, sender, oc, store, delivery, kit, room } = await spawnOc();
      host.write(oc.id, "noinput oc-404-draft\r");
      await until(() => host.screen(oc.id).rows.some((r) => r.includes("oc-404-draft")));
      sessions = [{ id: "ses_old", time: { created: Date.now() } }];
      promptHandler = (sid) => (sid === "ses_new" ? { status: 204 } : { status: 404 });

      await kit.call(sender.id, "room_post", { text: "@oc 换会话" });
      await until(() => host.get(oc.id)?.sayBlocked === SAY_BLOCK_REASONS.companionFailed);
      expect(postedSessions).toEqual(["ses_old"]);
      expect(store.get(room.id).receipts[1]?.oc).toBe("sent");

      // Server now lists only ses_new -> next look() discovers ses_new and delivers!
      sessions = [{ id: "ses_new", time: { created: Date.now() } }];
      delivery.look();
      await until(() => store.get(room.id).receipts[1]?.oc === "delivered");
      expect(postedSessions).toEqual(["ses_old", "ses_new"]);
      const okInfo = (await kit.call(sender.id, "room_info", { show: "members" })).text;
      expect(okInfo.slice(okInfo.indexOf("@oc"))).toContain("idle: it gets the message now");
    }

    // D (#2908): ignore sub-agent sessions with `parentID` when choosing a session from GET /api/session,
    // and never POST when only a sub-agent session is listed.
    {
      postedSessions.length = 0;
      const { host, sender, oc, store, kit, room } = await spawnOc();
      host.write(oc.id, "noinput oc-child-draft\r");
      await until(() => host.screen(oc.id).rows.some((r) => r.includes("oc-child-draft")));
      const t0 = Date.now();
      sessions = [{ id: "ses_1", time: { created: t0 } }];
      promptHandler = () => ({ status: 204 });

      await kit.call(sender.id, "room_post", { text: "@oc 第一条" });
      await until(() => store.get(room.id).receipts[1]?.oc === "delivered");
      expect(postedSessions).toEqual(["ses_1"]);

      // A newer child session with parentID appears -> second message MUST still POST to ses_1, not ses_child!
      sessions = [
        { id: "ses_1", time: { created: t0 } },
        { id: "ses_child", parentID: "ses_1", time: { created: t0 + 100 } },
      ];
      await kit.call(sender.id, "room_post", { text: "@oc 第二条" });
      await until(() => store.get(room.id).receipts[2]?.oc === "delivered");
      expect(postedSessions).toEqual(["ses_1", "ses_1"]);

      // Only a sub-agent session is listed -> must NOT POST to ses_child; falls back to typing (blocked by draft).
      sessions = [{ id: "ses_child", parentID: "ses_1", time: { created: t0 + 200 } }];
      await kit.call(sender.id, "room_post", { text: "@oc 只有子会话" });
      await until(() => host.get(oc.id)?.sayBlocked === "屏幕上没看到输入框");
      expect(postedSessions).toEqual(["ses_1", "ses_1"]);
      expect(store.get(room.id).receipts[3]?.oc).toBe("sent");
    }

    // E (#2909, #2912): lastActive learned from /api/session/active returns 404 -> invalidated so next look() re-queries
    // /api/session and delivers to ses_2; on 503 or explicit --session it must NOT switch targets!
    {
      // E1: active poll learns ses_1 -> goes idle -> 404 invalidates lastActive -> next look() switches to ses_2 and delivers.
      postedSessions.length = 0;
      activeSessions = { ses_1: { status: "running" } };
      sessionDetails = { ses_1: { id: "ses_1", title: "s1", agent: "build" } };
      sessions = [{ id: "ses_1", time: { created: Date.now() } }];
      const { host, sender, oc, store, delivery, kit, room } = await spawnOc({ pollMs: 25 });
      await until(() => host.get(oc.id)?.status === "working" && host.get(oc.id)?.agentSessionId === "ses_1");
      activeSessions = {};
      await until(() => host.get(oc.id)?.status === "idle");
      host.write(oc.id, "noinput oc-active-404-draft\r");
      await until(() => host.screen(oc.id).rows.some((r) => r.includes("oc-active-404-draft")));

      promptHandler = (sid) => (sid === "ses_2" ? { status: 204 } : { status: 404 });
      await kit.call(sender.id, "room_post", { text: "@oc 活跃旧会话失效" });
      await until(() => host.get(oc.id)?.sayBlocked === SAY_BLOCK_REASONS.companionFailed);
      expect(postedSessions).toEqual(["ses_1"]);
      expect(store.get(room.id).receipts[1]?.oc).toBe("sent");

      sessions = [{ id: "ses_2", time: { created: Date.now() } }];
      delivery.look();
      await until(() => store.get(room.id).receipts[1]?.oc === "delivered");
      expect(postedSessions).toEqual(["ses_1", "ses_2"]);

      // E2: 503 on lastActive ses_a MUST NOT switch target to ses_b.
      postedSessions.length = 0;
      activeSessions = { ses_a: { status: "running" } };
      sessionDetails = { ses_a: { id: "ses_a", title: "sa", agent: "build" } };
      const e2 = await spawnOc({ pollMs: 25 });
      await until(() => e2.host.get(e2.oc.id)?.status === "working" && e2.host.get(e2.oc.id)?.agentSessionId === "ses_a");
      activeSessions = {};
      await until(() => e2.host.get(e2.oc.id)?.status === "idle");
      e2.host.write(e2.oc.id, "noinput oc-503-draft\r");
      await until(() => e2.host.screen(e2.oc.id).rows.some((r) => r.includes("oc-503-draft")));

      sessions = [{ id: "ses_b", time: { created: Date.now() } }];
      promptHandler = () => ({ status: 503 });
      await e2.kit.call(e2.sender.id, "room_post", { text: "@oc 503 不换目标" });
      await until(() => e2.host.get(e2.oc.id)?.sayBlocked === SAY_BLOCK_REASONS.companionFailed);
      promptHandler = (sid) => (sid === "ses_a" ? { status: 204 } : { status: 404 });
      e2.delivery.look();
      await until(() => e2.store.get(e2.room.id).receipts[1]?.oc === "delivered");
      expect(postedSessions).toEqual(["ses_a", "ses_a"]);

      // E3: explicit `--session ses_pin` MUST NOT switch target to ses_other even on 404.
      postedSessions.length = 0;
      activeSessions = {};
      const e3 = await spawnOc({ args: ["--session", "ses_pin"] });
      e3.host.write(e3.oc.id, "noinput oc-pin-draft\r");
      await until(() => e3.host.screen(e3.oc.id).rows.some((r) => r.includes("oc-pin-draft")));
      sessions = [{ id: "ses_other", time: { created: Date.now() } }];
      promptHandler = (sid) => (sid === "ses_other" ? { status: 204 } : { status: 404 });
      await e3.kit.call(e3.sender.id, "room_post", { text: "@oc 指定会话不换目标" });
      await until(() => e3.host.get(e3.oc.id)?.sayBlocked === SAY_BLOCK_REASONS.companionFailed);
      e3.delivery.look();
      await until(() => postedSessions.length === 2);
      expect(postedSessions).toEqual(["ses_pin", "ses_pin"]);
      expect(e3.store.get(e3.room.id).receipts[1]?.oc).toBe("sent");

      // E4 (#2914): late 404 for A arriving AFTER poll already moved lastActive to B must NOT clear lastActive
      // even when /api/session lists a newer C -> next look() must POST to B, not C!
      postedSessions.length = 0;
      activeSessions = { ses_A: { status: "running" } };
      sessionDetails = {
        ses_A: { id: "ses_A", title: "sA", agent: "build" },
        ses_B: { id: "ses_B", title: "sB", agent: "build" },
      };
      const e4 = await spawnOc({ pollMs: 25 });
      await until(() => e4.host.get(e4.oc.id)?.status === "working" && e4.host.get(e4.oc.id)?.agentSessionId === "ses_A");
      activeSessions = {};
      await until(() => e4.host.get(e4.oc.id)?.status === "idle");
      e4.host.write(e4.oc.id, "noinput oc-late-404-draft\r");
      await until(() => e4.host.screen(e4.oc.id).rows.some((r) => r.includes("oc-late-404-draft")));

      let finishA!: (r: { status: number }) => void;
      promptHandler = (sid) => (sid === "ses_A"
        ? new Promise<{ status: number }>((resolve) => { finishA = resolve; })
        : sid === "ses_B" ? { status: 204 } : { status: 404 });

      await e4.kit.call(e4.sender.id, "room_post", { text: "@oc 迟到 404 保住 B" });
      await until(() => postedSessions.length === 1 && postedSessions[0] === "ses_A");

      // While POST ses_A is still in flight, poll discovers ses_B is active, then ses_B becomes idle, and ses_C appears.
      activeSessions = { ses_B: { status: "running" } };
      await until(() => e4.host.get(e4.oc.id)?.status === "working" && e4.host.get(e4.oc.id)?.agentSessionId === "ses_B");
      activeSessions = {};
      await until(() => e4.host.get(e4.oc.id)?.status === "idle");
      sessions = [{ id: "ses_C", time: { created: Date.now() + 1000 } }];

      // Now the stale POST ses_A returns late 404 -> must NOT clear lastActive (which is already ses_B)!
      finishA({ status: 404 });
      await until(() => e4.host.get(e4.oc.id)?.sayBlocked === SAY_BLOCK_REASONS.companionFailed);
      expect(e4.store.get(e4.room.id).receipts[1]?.oc).toBe("sent");

      e4.delivery.look();
      await until(() => e4.store.get(e4.room.id).receipts[1]?.oc === "delivered");
      expect(postedSessions).toEqual(["ses_A", "ses_B"]);

      // E5 (lead #2922): without `--session` or `lastActive`, failed deliveries do NOT pin a target; if a newer main
      // session B appears after A returned 503, the next look() delivers to the latest main session B.
      postedSessions.length = 0;
      activeSessions = {};
      const t5 = Date.now();
      sessions = [{ id: "ses_5a", time: { created: t5 } }];
      promptHandler = (sid) => (sid === "ses_5b" ? { status: 204 } : { status: 503 });
      const e5 = await spawnOc();
      e5.host.write(e5.oc.id, "noinput oc-503-latest-draft\r");
      await until(() => e5.host.screen(e5.oc.id).rows.some((r) => r.includes("oc-503-latest-draft")));

      await e5.kit.call(e5.sender.id, "room_post", { text: "@oc 无活跃会话 503 后投最新主会话" });
      await until(() => e5.host.get(e5.oc.id)?.sayBlocked === SAY_BLOCK_REASONS.companionFailed);
      expect(postedSessions).toEqual(["ses_5a"]);
      expect(e5.store.get(e5.room.id).receipts[1]?.oc).toBe("sent");

      sessions = [
        { id: "ses_5a", time: { created: t5 } },
        { id: "ses_5b", time: { created: t5 + 100 } },
      ];
      e5.delivery.look();
      await until(() => e5.store.get(e5.room.id).receipts[1]?.oc === "delivered");
      expect(postedSessions).toEqual(["ses_5a", "ses_5b"]);
    }
  }, 20_000);

  it("reports ACP idle seat deliverable only while its room waiter is live, never falling back to PTY say (#7115)", async () => {
    for (const mode of ["cold", "gone", "live"] as const) {
      let now = 2_000_000;
      const dir = mkdtempSync(join(tmpdir(), `as-acptruth-${mode}-`));
      closers.push(() => rmSync(dir, { recursive: true, force: true }));
      const host = new TerminalHost({ launcher: fakeLauncher({ acp: true }), now: () => now });
      closers.push(() => host.closeAll());
      const sender = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
      const acp = await host.spawn({ harness: "codex", cwd: tmpdir() });
      await until(() => host.get(acp.id)!.title === "fake agent" && host.get(sender.id)!.title === "fake agent");
      const store = new RoomStore(dir, () => now);
      let delivery!: RoomDelivery;
      const seat = (id: string) => seatLive(host.get(id), delivery.waiterState(id));
      delivery = new RoomDelivery({ store, seat, push: (id, text) => host.say(id, text), now: () => now });
      const kit = new RoomKit({ store, seat, delivery });
      const room = store.create({ name: "acp-truth" });
      for (const [t, name] of [[sender, "lead"], [acp, "cp"]] as const) {
        store.seat(room.id, { terminal: t.id, was: { agent: t.harness, name, cwd: tmpdir(), model: null, profile: null } });
      }
      if (mode === "gone") {
        const c = new AbortController();
        const first = delivery.wait(acp.id, c.signal, []);
        c.abort();
        await first;
        expect(seat(acp.id)?.sayBlocked).toBe(WAITER_RECONNECTING);
        now += 20_000;
      }
      const waiting = mode === "live" ? delivery.wait(acp.id, undefined, []) : null;
      expect(await host.say(acp.id, "never-type")).toBe(false);
      const info = (await kit.call(sender.id, "room_info", { show: "members" })).text;
      const reply = (await kit.call(sender.id, "room_post", { text: "@cp test" })).text;
      expect(store.get(room.id).receipts[1]?.cp).toBe("sent");
      const got = await (waiting ?? delivery.wait(acp.id, undefined, []));
      expect(got).toMatchObject({ text: expect.stringContaining("@cp test"), handoff: expect.any(String) });
      if (!("handoff" in got) || !got.handoff) throw new Error("no handoff");
      expect(delivery.beginHandoff(acp.id, got.handoff).accepted).toBe(true);
      expect(store.get(room.id).receipts[1]?.cp).toBe("delivered");
      const target = info.split("@cp —")[1]!;
      expect(target.includes("idle: it gets the message now")).toBe(mode === "live");
      if (mode !== "live") expect(reply).not.toContain("@cp: idle: it gets the message now");
    }
  }, 20_000);
});

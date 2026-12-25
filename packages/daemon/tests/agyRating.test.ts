/** Antigravity CLI proactive feedback rating prompt (#2956, #2962, #3631):
 *  - Detected strictly at the bottom of the screen (both prompt text + `[1] Good  [2] Fine  [3] Bad  [0] Skip`, no
 *    active input box below it); identical text in conversation body is NOT treated as the rating box.
 *  - Not misclassified as `draft`; sets terminal status to `waiting`, `sayBlocked` to `agy 在请你打分`, and surfaces a
 *    single `跳过` choice whose key is `0` (never auto-skipped by the daemon; only sent when the user chooses it).
 *  - Live Activity / push sees it as waiting (`step: "agy 在请你打分"`), room delivery holds the message, and once the
 *    user clicks `跳过`, the empty input box returns and the next `look()` delivers immediately. */

import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { liveSnapshot } from "../src/api/live.js";
import { seatLive, seatState, seatView } from "../src/api/rooms.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { RoomKit } from "../src/rooms/kit.js";
import { RoomStore } from "../src/rooms/store.js";
import { AGY_STATUS_EVENT, agyInputState } from "../src/terminals/agy.js";
import { TerminalHost, type Launcher, type TerminalEvent } from "../src/terminals/host.js";
import { choicesOnScreen } from "../src/terminals/screenChoices.js";

const FAKE = join(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs");

function fakeLauncher(): Launcher {
  return (req) => ({
    file: process.execPath,
    args: [FAKE],
    env: { ...(process.env as Record<string, string>), AGENTSWITCH_TERMINAL_ID: req.id },
    hooks: true,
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

describe("agy proactive rating prompt (#2956, #2962, #3631)", () => {
  const closers: (() => void)[] = [];
  afterEach(() => { for (const c of closers.splice(0)) c(); });

  it("strictly matches bottom rating box (including 2-line wrap) and rejects body text / partial lines", () => {
    const real = [
      "────────────────────────────────────────────────────────────",
      "> still not working",
      "",
      "  ok-from-fake-gemini",
      "",
      " How's the CLI experience so far? Help us improve:",
      " [1] Good  [2] Fine  [3] Bad  [0] Skip",
      "",
      "? for shortcuts                                                       Gemini 3.1 Pro · low",
    ];
    expect(choicesOnScreen(real, 90, "agy")).toEqual({
      title: "agy 在请你打分",
      options: [{ label: "跳过", key: "0" }],
      selected: 0,
    });
    expect(agyInputState(real.map((text) => ({ text, dim: Array(text.length).fill(false) })))).toBe("missing");

    // Narrow terminal where prompt wraps across 2 lines.
    const wrapped = [
      "> still not working",
      "",
      " How's the CLI experience so far?",
      " Help us improve:",
      " [1] Good  [2] Fine  [3] Bad  [0] Skip",
      "? for shortcuts",
    ];
    expect(choicesOnScreen(wrapped, 40, "agy")).toEqual({
      title: "agy 在请你打分",
      options: [{ label: "跳过", key: "0" }],
      selected: 0,
    });

    // Same lines inside a model answer, with the real input box below -> MUST NOT match.
    const inBody = [
      "> show me the prompt",
      " How's the CLI experience so far? Help us improve:",
      " [1] Good  [2] Fine  [3] Bad  [0] Skip",
      "────────────────────────────────────────────────────────────",
      "> ",
      "────────────────────────────────────────────────────────────",
      "? for shortcuts",
    ];
    expect(choicesOnScreen(inBody, 90, "agy")).toBeNull();
    expect(agyInputState(inBody.map((text) => ({ text, dim: Array(text.length).fill(false) })))).toBe("empty");

    // Only `[0] Skip` line without the prompt sentence -> MUST NOT match.
    const onlyOptions = [
      "> hi",
      " [1] Good  [2] Fine  [3] Bad  [0] Skip",
      "? for shortcuts",
    ];
    expect(choicesOnScreen(onlyOptions, 90, "agy")).toBeNull();

    // Prompt line prefixed with a markdown bullet -> MUST NOT match.
    const bulleted = [
      "● How's the CLI experience so far? Help us improve:",
      " [1] Good  [2] Fine  [3] Bad  [0] Skip",
      "? for shortcuts",
    ];
    expect(choicesOnScreen(bulleted, 90, "agy")).toBeNull();

    // Non-agy harness -> MUST NOT match.
    expect(choicesOnScreen(real, 90, "claude-code")).toBeNull();

    // Body prose following both lines (without an input box) -> MUST NOT match (review #3636, #3643).
    const survey = [" How's the CLI experience so far? Help us improve:", " [1] Good  [2] Fine  [3] Bad  [0] Skip"];
    expect(choicesOnScreen([...survey, "This is an example.", "Here is how I would implement it."], 90, "agy")).toBeNull();
    for (const last of [
      "Gemini will ask for feedback after some errors",
      "Gemini 3.1 Pro is affected.",
      "Gemini 3.1 does this.",
      "Ctrl+C stops the command",
      "风险等级 (High)",
      "> 我的草稿 (High)",
      "> 切到 Gemini · low",
    ]) {
      const lines = [...survey, last];
      expect(choicesOnScreen(lines, 90, "agy")).toBeNull();
      if (last.startsWith(">")) {
        expect(agyInputState(lines.map((text) => ({ text, dim: Array(text.length).fill(false) })))).toBe("draft");
      }
    }

    // Actual two-row footer (`? for shortcuts` + model badge), three-row footer with `└ Tip:` + `Orchestrator (Neon)`,
    // and custom session model status line -> MUST match (review #3643, #3659, user #5710).
    expect(choicesOnScreen([...survey, "? for shortcuts", "Gemini 3.1 Pro · low"], 90, "agy")).toEqual({
      title: "agy 在请你打分",
      options: [{ label: "跳过", key: "0" }],
      selected: 0,
    });
    const withTipAndOrchestrator = [
      "────────────────────────────────────────────────────────────",
      "> previous prompt",
      "● done",
      ...survey,
      "└ Tip: Press shift+tab to cycle modes",
      "? for shortcuts",
      "Orchestrator (Neon)",
    ];
    expect(choicesOnScreen(withTipAndOrchestrator, 90, "agy")).toEqual({
      title: "agy 在请你打分",
      options: [{ label: "跳过", key: "0" }],
      selected: 0,
    });
    expect(agyInputState(withTipAndOrchestrator.map((text) => ({ text, dim: Array(text.length).fill(false) })))).toBe("missing");
    expect(choicesOnScreen([...survey, "CustomRelayModel"], 90, "agy")).toBeNull();
    expect(choicesOnScreen([...survey, "CustomRelayModel"], 90, "agy", "CustomRelayModel")).toEqual({
      title: "agy 在请你打分",
      options: [{ label: "跳过", key: "0" }],
      selected: 0,
    });
  });

  it("auto-skips the rating prompt by default and delivers queued room messages immediately (#5036, #5079)", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-agy-rating-auto-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20 });
    closers.push(() => host.closeAll());

    const lead = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const agy = await host.spawn({ harness: "agy", cwd: tmpdir() });
    const agyEvents: TerminalEvent[] = [];
    host.subscribe(agy.id, null, (e) => agyEvents.push(e));
    await until(() => host.get(lead.id)!.title === "fake agent" && host.get(agy.id)!.title === "fake agent");

    const store = new RoomStore(dir);
    let delivery!: RoomDelivery;
    const seat = (id: string) => seatLive(host.get(id), delivery.waiterState(id));
    delivery = new RoomDelivery({ store, seat, push: (id, text) => host.say(id, text) });
    const kit = new RoomKit({ store, seat, delivery });

    const room = store.create({ name: "开发组" });
    store.seat(room.id, { terminal: lead.id, was: { agent: "claude-code", name: "lead", cwd: tmpdir(), model: null, profile: null } });
    const agySeat = store.seat(room.id, { terminal: agy.id, was: { agent: "agy", name: "agy", cwd: tmpdir(), model: null, profile: null } });

    await host.hook(agy.id, hookTokenOf(host, agy.id), { event: AGY_STATUS_EVENT, payload: { agent_state: "idle", at: Date.now() } });
    let everWaited = false;
    let everEmittedRatingChoice = false;
    host.subscribe(agy.id, null, (e) => {
      if (e.type === "status" && e.status === "waiting") everWaited = true;
      if (e.type === "choices" && e.choices?.title === "agy 在请你打分") everEmittedRatingChoice = true;
    });
    host.write(agy.id, "agy-rating\r");
    // Daemon automatically sends `0`, closing the rating box and returning to idle without alerting the user (#5403).
    await until(() => host.get(agy.id)!.status === "idle" && host.get(agy.id)!.choices === null && host.sayBlocked(agy.id) === null && outText(agyEvents).includes("[0] Skip"));
    expect(host.sayBlocked(agy.id)).toBeNull();
    expect(everWaited).toBe(false);
    expect(everEmittedRatingChoice).toBe(false);
    expect(liveSnapshot(host, Date.now(), store).waiting).toBe(0);

    await kit.call(lead.id, "room_post", { text: "@agy 自动跳过后立刻送达" });
    await until(() => outText(agyEvents).includes("自动跳过后立刻送达"));
    expect(store.get(room.id)!.receipts[1]?.[agySeat.handle]).toBe("delivered");
  });

  it("auto-skips rating box after post-turn agyHolding error-check window clears under default autoRetry without waiting alert (#5101, #5403)", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-agy-rating-hold-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      agyErrorLookMs: 120,
      autoRetry: true,
      agyError: () => null,
    });
    closers.push(() => host.closeAll());

    const agy = await host.spawn({ harness: "agy", cwd: tmpdir() });
    const agyEvents: TerminalEvent[] = [];
    let everWaited = false;
    let everEmittedRatingChoice = false;
    host.subscribe(agy.id, null, (e) => {
      agyEvents.push(e);
      if (e.type === "status" && e.status === "waiting") everWaited = true;
      if (e.type === "choices" && e.choices?.title === "agy 在请你打分") everEmittedRatingChoice = true;
    });
    await until(() => host.get(agy.id)!.title === "fake agent");

    const tok = hookTokenOf(host, agy.id);
    const sid = "22222222-3333-4444-5555-666666666666";
    // Transition working -> idle to enter agyHolding for agyErrorLookMs.
    await host.hook(agy.id, tok, { event: AGY_STATUS_EVENT, payload: { agent_state: "working", conversation_id: sid, at: Date.now() } });
    await host.hook(agy.id, tok, { event: AGY_STATUS_EVENT, payload: { agent_state: "idle", conversation_id: sid, at: Date.now() + 1 } });
    // Rating prompt appears DURING the agyErrorLookMs hold window.
    host.write(agy.id, "agy-rating\r");
    // Once agyHolding expires, daemon must re-run choiceLooks, send `0`, and return to idle with no waiting alert.
    await until(() => host.get(agy.id)!.status === "idle" && host.get(agy.id)!.choices === null && host.sayBlocked(agy.id) === null && outText(agyEvents).includes("[0] Skip"), 3000);
    expect(host.sayBlocked(agy.id)).toBeNull();
    expect(everWaited).toBe(false);
    expect(everEmittedRatingChoice).toBe(false);
  });

  it("falls back to waiting + manual Skip only after both auto-skip attempts fail and cooldown elapses (#5403)", async () => {
    const stuckLauncher: Launcher = () => ({
      file: "sh",
      args: ["-c", "printf \" How's the CLI experience so far? Help us improve:\\r\\n [1] Good  [2] Fine  [3] Bad  [0] Skip\\r\\n? for shortcuts\\r\\n\"; stty -echo; read x; read y; read z"],
      env: { PATH: process.env.PATH ?? "/usr/bin:/bin", TERM: "xterm-256color" },
      hooks: false,
    });
    const host = new TerminalHost({ launcher: stuckLauncher, choiceLookMs: 20, agyRatingRetryMs: 60 });
    closers.push(() => host.closeAll());

    const agy = await host.spawn({ harness: "agy", cwd: tmpdir(), cols: 90, rows: 20 });
    await until(() => host.screen(agy.id).rows.some((r) => r.includes("[0] Skip")));
    await host.hook(agy.id, hookTokenOf(host, agy.id), { event: AGY_STATUS_EVENT, payload: { agent_state: "idle", at: Date.now() } });
    // Initially stays non-waiting while auto-skip tries 1 & 2 run.
    expect(host.get(agy.id)!.status).not.toBe("waiting");
    // After 2 failed attempts + cooldown (~150ms), falls back to waiting + manual Skip.
    await until(() => host.get(agy.id)!.status === "waiting" && host.get(agy.id)!.choices?.title === "agy 在请你打分", 2000);
    expect(host.get(agy.id)!.choices).toEqual({
      title: "agy 在请你打分",
      options: [{ label: "跳过", key: "0" }],
      selected: 0,
    });
  });

  it("sets waiting + sayBlocked + single Skip choice when autoSkipAgyRating is off, and delivers via look() once user skips (#2962 ①②)", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-agy-rating-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoSkipAgyRating: false });
    closers.push(() => host.closeAll());

    const lead = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const agy = await host.spawn({ harness: "agy", cwd: tmpdir() });
    const agyEvents: TerminalEvent[] = [];
    host.subscribe(agy.id, null, (e) => agyEvents.push(e));
    await until(() => host.get(lead.id)!.title === "fake agent" && host.get(agy.id)!.title === "fake agent");

    const store = new RoomStore(dir);
    let delivery!: RoomDelivery;
    const seat = (id: string) => seatLive(host.get(id), delivery.waiterState(id));
    delivery = new RoomDelivery({ store, seat, push: (id, text) => host.say(id, text) });
    const kit = new RoomKit({ store, seat, delivery });

    const room = store.create({ name: "开发组" });
    store.seat(room.id, { terminal: lead.id, was: { agent: "claude-code", name: "lead", cwd: tmpdir(), model: null, profile: null } });
    const agySeat = store.seat(room.id, { terminal: agy.id, was: { agent: "agy", name: "agy", cwd: tmpdir(), model: null, profile: null } });

    // Simulate agy finishing a turn (status line reports idle) and displaying the bottom rating box.
    await host.hook(agy.id, hookTokenOf(host, agy.id), { event: AGY_STATUS_EVENT, payload: { agent_state: "idle", at: Date.now() } });
    host.write(agy.id, "agy-rating\r");
    await until(() => host.get(agy.id)!.status === "waiting" && host.get(agy.id)!.choices?.title === "agy 在请你打分");

    const info = host.get(agy.id)!;
    expect(info.status).toBe("waiting");
    expect(info.sayBlocked).toBe("agy 在请你打分");
    expect(host.sayBlocked(agy.id)).toBe("agy 在请你打分");
    expect(info.choices).toEqual({
      title: "agy 在请你打分",
      options: [{ label: "跳过", key: "0" }],
      selected: 0,
    });
    expect(seatState(info)).toBe("waiting");
    expect(seatLive(info)).toMatchObject({ state: "waiting", sayBlocked: "agy 在请你打分" });
    expect(seatView(agySeat, host)).toMatchObject({
      state: "waiting",
      sayBlocked: "agy 在请你打分",
      asks: { title: "agy 在请你打分", options: ["跳过"], selected: 0, trust: false },
    });

    // Live Activity / push sees it as waiting with "agy 在请你打分".
    const snap = liveSnapshot(host, Date.now(), store);
    expect(snap.waiting).toBe(1);
    const waitingRow = snap.rows.find((r) => r.id === agy.id);
    expect(waitingRow).toBeDefined();
    expect(waitingRow?.step).toBe("agy 在请你打分");

    // room_info and room_post report waiting with reason; message is NOT delivered while rating box stands.
    const infoText = (await kit.call(lead.id, "room_info", { show: "members" })).text;
    expect(infoText).toContain("agy 在请你打分");

    const posted = await kit.call(lead.id, "room_post", { text: "@agy 请处理这条消息" });
    expect(posted.text).toContain("agy 在请你打分");
    expect(await host.say(agy.id, "direct")).toBe(false);

    // Daemon must NOT auto-skip: wait well past choiceLookMs and verify it stays waiting and undelivered.
    await sleep(120);
    expect(host.get(agy.id)!.status).toBe("waiting");
    expect(outText(agyEvents)).not.toContain("请处理这条消息");
    expect(store.get(room.id)!.receipts[1]?.[agySeat.handle]).toBe("queued");

    // User clicks "跳过" in simple view -> daemon sends `0` -> rating box closes, input box returns, look() delivers.
    host.choose(agy.id, 0, "跳过");
    await until(() => host.get(agy.id)!.status === "idle" && host.get(agy.id)!.choices === null);
    expect(host.sayBlocked(agy.id)).toBeNull();
    expect(host.get(agy.id)!.sayBlocked).toBeNull();

    delivery.look();
    await until(() => outText(agyEvents).includes("请处理这条消息"));
    expect(store.get(room.id)!.receipts[1]?.[agySeat.handle]).toBe("delivered");
  });

  it("delivers normally when idle without a rating box, even if identical text appeared in conversation body (#2962 ③)", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-agy-rating-idle-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20 });
    closers.push(() => host.closeAll());

    const lead = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const agy = await host.spawn({ harness: "agy", cwd: tmpdir() });
    const agyEvents: TerminalEvent[] = [];
    host.subscribe(agy.id, null, (e) => agyEvents.push(e));
    await until(() => host.get(lead.id)!.title === "fake agent" && host.get(agy.id)!.title === "fake agent");

    const store = new RoomStore(dir);
    let delivery!: RoomDelivery;
    const seat = (id: string) => seatLive(host.get(id), delivery.waiterState(id));
    delivery = new RoomDelivery({ store, seat, push: (id, text) => host.say(id, text) });
    const kit = new RoomKit({ store, seat, delivery });

    const room = store.create({ name: "开发组" });
    store.seat(room.id, { terminal: lead.id, was: { agent: "claude-code", name: "lead", cwd: tmpdir(), model: null, profile: null } });
    const agySeat = store.seat(room.id, { terminal: agy.id, was: { agent: "agy", name: "agy", cwd: tmpdir(), model: null, profile: null } });

    await host.hook(agy.id, hookTokenOf(host, agy.id), { event: AGY_STATUS_EVENT, payload: { agent_state: "idle", at: Date.now() } });
    host.write(agy.id, "agy-rating-in-body\r");
    await until(() => host.screen(agy.id).rows.some((r) => r.includes("[0] Skip")));
    await sleep(60);

    const info = host.get(agy.id)!;
    expect(info.status).toBe("idle");
    expect(info.choices).toBeNull();
    expect(info.sayBlocked).toBeNull();

    await kit.call(lead.id, "room_post", { text: "@agy 正常闲置投递" });
    await until(() => outText(agyEvents).includes("正常闲置投递"));
    expect(store.get(room.id)!.receipts[1]?.[agySeat.handle]).toBe("delivered");
  });

  it("never marks rating box as own even right after a command, and clears waiting when user presses 0 in terminal", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoSkipAgyRating: false });
    closers.push(() => host.closeAll());

    const agy = await host.spawn({ harness: "agy", cwd: tmpdir() });
    await until(() => host.get(agy.id)!.title === "fake agent");
    await host.hook(agy.id, hookTokenOf(host, agy.id), { event: AGY_STATUS_EVENT, payload: { agent_state: "idle", at: Date.now() } });

    // Record a recent user command right before the rating box appears.
    host.byPerson(agy.id, { command: true });
    host.write(agy.id, "agy-rating\r");
    await until(() => host.get(agy.id)!.status === "waiting" && host.get(agy.id)!.choices?.title === "agy 在请你打分");

    expect(host.get(agy.id)!.choices?.own).toBeUndefined();
    expect(host.get(agy.id)!.sayBlocked).toBe("agy 在请你打分");

    // User presses `0` directly in the terminal -> rating box closes and status returns to idle.
    host.write(agy.id, "0");
    await until(() => host.get(agy.id)!.status === "idle" && host.get(agy.id)!.choices === null);
    expect(host.sayBlocked(agy.id)).toBeNull();

    // Clicking the stale "跳过" button after the rating box closed must fail and write nothing to the terminal.
    const eventsAfterClose: TerminalEvent[] = [];
    host.subscribe(agy.id, null, (e) => eventsAfterClose.push(e));
    expect(() => host.choose(agy.id, 0, "跳过")).toThrow(/no longer shows that choice/i);
    await sleep(60);
    expect(outText(eventsAfterClose)).toBe("");
  });

  it("clears own=true when an active user-opened /model menu is replaced by the rating box (#3632 ①)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoSkipAgyRating: false });
    closers.push(() => host.closeAll());

    const agy = await host.spawn({ harness: "agy", cwd: tmpdir() });
    await until(() => host.get(agy.id)!.title === "fake agent");
    await host.hook(agy.id, hookTokenOf(host, agy.id), { event: AGY_STATUS_EVENT, payload: { agent_state: "idle", at: Date.now() } });

    // Open a user-owned list (`/model`) -> `own: true`, status stays `idle`.
    host.byPerson(agy.id, { command: true });
    host.write(agy.id, "agy-model\r");
    await until(() => host.get(agy.id)!.choices?.own === true);
    expect(host.get(agy.id)!.status).toBe("idle");

    // Rating box directly replaces the active own menu -> must NOT inherit `own: true`, and must flip to `waiting`.
    host.write(agy.id, "agy-rating\r");
    await until(() => host.get(agy.id)!.status === "waiting" && host.get(agy.id)!.choices?.title === "agy 在请你打分");
    expect(host.get(agy.id)!.choices?.own).toBeUndefined();
    expect(seatState(host.get(agy.id)!)).toBe("waiting");
  });

  it("preserves failed turn on extra idle, immediate error step, and delayed second-look error while rating box is visible (#3635)", async () => {
    const setup = async (track: boolean) => {
      let err: { at: number; text: string } | null = null;
      let seq = 0;
      const host = new TerminalHost({
        launcher: fakeLauncher(),
        choiceLookMs: 20,
        agyErrorLookMs: 120,
        autoSkipAgyRating: false,
        ...(track ? { agyError: () => err } : {}),
      });
      closers.push(() => host.closeAll());
      const { id } = await host.spawn({ harness: "agy", cwd: tmpdir() });
      await until(() => host.get(id)!.title === "fake agent");
      const status = (state: string) => host.hook(id, hookTokenOf(host, id), {
        event: AGY_STATUS_EVENT,
        payload: { at: ++seq, agent_state: state, session_id: "a351c1cc-b89b-4864-b864-b3cdb46bafa8" },
      });
      const showRating = async () => {
        host.write(id, "agy-rating\r");
        await until(() => host.get(id)!.choices?.title === "agy 在请你打分");
      };
      return { host, id, status, showRating, fail: () => { err = { at: Date.now(), text: "Error: 500 Internal error encountered" }; } };
    };

    // Case 1: working -> error -> rating -> duplicate idle must keep the failed lastTurn intact.
    {
      const { host, id, status, showRating } = await setup(false);
      await status("working");
      await status("error");
      const before = host.lastTurn(id);
      expect(before?.ok).toBe(false);
      await showRating();
      await status("idle");
      expect(host.lastTurn(id)).toEqual(before);
    }

    // Case 2: working -> rating -> error step lands -> idle must record failed turn and stay waiting.
    {
      const { host, id, status, showRating, fail } = await setup(true);
      await status("working");
      await showRating();
      fail();
      await status("idle");
      expect(host.get(id)?.status).toBe("waiting");
      expect(host.lastTurn(id)).toMatchObject({ ok: false });
    }

    // Case 3: working -> rating -> idle (no error yet) -> error step lands before second look -> must record failed turn without retrying.
    {
      const { host, id, status, showRating, fail } = await setup(true);
      await status("working");
      await showRating();
      await status("idle");
      fail();
      await until(() => host.lastTurn(id)?.ok === false);
      expect(host.get(id)?.status).toBe("waiting");
      expect(host.lastTurn(id)).toMatchObject({ ok: false });
      expect(host.lastTurn(id)?.retrying).toBeUndefined();
    }
  });

  it("recognizes agy PTY readiness in isRecoverReady via > prompt and AGY_STATUS_EVENT (#5070)", async () => {
    const host = new TerminalHost({ choiceLookMs: 20, launcher: fakeLauncher() });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "agy", cwd: tmpdir(), mode: "auto", startingRecover: true });
    await until(() => host.get(info.id)?.title === "fake agent");
    expect(host.isRecoverReady(info.id)).toBe(false);
    // Fake agent draws the empty `>` prompt when told `agy-answer` (without any SessionStart hook).
    host.write(info.id, "agy-answer\r");
    await until(() => host.isRecoverReady(info.id));
    expect(host.isRecoverReady(info.id)).toBe(true);

    // Also ready immediately on AGY_STATUS_EVENT even before a `>` prompt is on screen.
    const info2 = await host.spawn({ harness: "agy", cwd: tmpdir(), mode: "auto", startingRecover: true });
    await until(() => host.get(info2.id)?.title === "fake agent");
    expect(host.isRecoverReady(info2.id)).toBe(false);
    await host.hook(info2.id, hookTokenOf(host, info2.id), { event: AGY_STATUS_EVENT, payload: { agent_state: "idle", at: Date.now() } });
    expect(host.isRecoverReady(info2.id)).toBe(true);
  });
});

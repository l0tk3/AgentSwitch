/** Automatic one-shot retry when a turn ends on a transient API drop (user #2753):
 *  classifier coverage (every transient and non-transient kind), Codex screen error parsing, focus/mouse filtering,
 *  and TerminalHost + Live Activity + Room Seat integration across Claude Code, Codex, Antigravity, OpenCode, Grok,
 *  ACP, and native pi. Uses fakeTerminalAgent and synthetic hooks only; never calls a real model. */

import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { liveSnapshot } from "../src/api/live.js";
import { seatLive, seatView } from "../src/api/rooms.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { RoomStore, type Seat } from "../src/rooms/store.js";
import type { AcpSpec } from "../src/terminals/acpDriver.js";
import { AUTO_RETRY_NOTICE_ID, AUTO_RETRY_NOTICE_TEXT, AUTO_RETRY_TEXT, codexErrorOnScreen, isExplicitNonTransientTurnError, isTransientTurnError, isUserTyping } from "../src/terminals/autoRetry.js";
import { TerminalHost, type Companion, type CompanionLink, type Launcher, type TerminalEvent } from "../src/terminals/host.js";
import { ACP_DRIVER, HOOK_SCRIPT } from "../src/terminals/launch.js";

const FAKE = resolve(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs");
const FAKE_ACP = resolve(import.meta.dirname, "fixtures", "fakeAcpAgent.mjs");
const A = "a351c1cc-b89b-4864-b864-b3cdb46bafa8";
const closers: (() => void)[] = [];
afterEach(() => { for (const c of closers.splice(0)) c(); });

const fakeLauncher = (opts?: { acp?: true; companion?: Companion }): Launcher => (req) => ({
  file: process.execPath,
  args: [FAKE],
  env: { ...(process.env as Record<string, string>), FAKE_HOOK_SCRIPT: HOOK_SCRIPT, AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:9", AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken },
  hooks: true,
  ...(opts?.acp ? { acp: true as const } : {}),
  ...(opts?.companion ? { companion: opts.companion } : {}),
});

async function until<T>(get: () => T | undefined | null | false, ms = 5000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = get();
    if (v) return v;
    if (Date.now() > end) throw new Error("timed out");
    await new Promise((r) => setTimeout(r, 15));
  }
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const outText = (events: TerminalEvent[]): string => events.map((e) => (e.type === "snapshot" || e.type === "output" ? e.data : "")).join("");
const hookTokenOf = (host: TerminalHost, id: string): string =>
  (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;

function seatFor(terminal: string): Seat {
  return { handle: "worker", kind: "session", terminal, joinedAt: 1, addedBy: "you", canAdd: false, byAgent: false, face: null };
}

describe("auto-retry error classifier, Codex screen error parser, and user typing detector", () => {
  it("accepts every transient API/network/5xx/overload error kind", () => {
    const transient = [
      "API Error: Connection error.",
      "Error: read ECONNRESET",
      "Error: socket hang up",
      "TypeError: fetch failed",
      "Error: network error while streaming",
      "Error: Request timed out",
      "Error: context deadline exceeded",
      "Error: 500 Internal Server Error",
      "Error: 502 Bad Gateway",
      "Error: 503 Service Unavailable",
      "Error: 504 Gateway Timeout",
      'API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}',
      "Error: 500 Internal error encountered",
      "Error: Internal error encountered",
      "Error: 503.",
      "stream disconnected before completion: error decoding response body",
      "Error: 500 upstream failed after 400ms",
      "Error: 500 upstream failed after 408ms",
      "Error: 503 on req_404",
      "Error: connection aborted",
      "Error: read ECONNABORTED (connection aborted)",
      "Error: socket aborted",
      "Error: stream aborted",
    ];
    for (const msg of transient) expect(isTransientTurnError(msg), msg).toBe(true);
  });

  it("rejects every non-transient error kind (even when mixed with transient words)", () => {
    const nonTransient = [
      "",
      "这一轮出错结束",
      "Error: 这一轮出错结束",
      "API Error: 400 bench: request refused (E400)",
      "API Error: 400.",
      "Error: 400 Bad Request: connection timeout",
      "API Error: 401 Unauthorized",
      "API Error: 403 Forbidden",
      "API Error: 408 Request Timeout",
      "451 Unavailable For Legal Reasons: connection closed",
      "API Error: 499 Client Closed Request — connection error",
      "Error: authentication_failed",
      "Error: invalid_api_key",
      "Error: 429 Too Many Requests",
      "Error: 429 RESOURCE_EXHAUSTED",
      "rate_limit: You have hit your limit, resets at 3pm",
      "Error: usage limit reached, resets in 2h (connection closed)",
      "Error: insufficient_quota",
      "Error: context_length_exceeded",
      "context_length_exceeded: stream disconnected",
      "Error: prompt is too long: 210000 tokens > 200000 maximum",
      "Interrupted",
      "API error (attempt 1): context canceled by user",
      "Turn cancelled by the user: stream disconnected",
      "Error: connection aborted by the user",
      "Error: stream aborted by user",
      "Error: socket aborted by the user",
      "Error: Turn aborted: stream disconnected",
      "Error: Step interrupted",
      "Error: turn_aborted",
      "Error: permission denied on Bash",
      "在 AgentSwitch 上被拒绝。",
      "the model refused",
      "Error: failed on id_500",
    ];
    for (const msg of nonTransient) expect(isTransientTurnError(msg), msg).toBe(false);
  });

  it("reads Codex's trailing error block above its input prompt and rejects older errors or plain replies", () => {
    expect(codexErrorOnScreen([
      "› fix the bug",
      "■ stream disconnected before completion:",
      "  error decoding response body",
      "",
      "› ",
      "  ? for shortcuts",
    ])).toBe("stream disconnected before completion: error decoding response body");

    expect(codexErrorOnScreen([
      "Error: 503 Service Unavailable",
      "────────────",
      "› ",
      "────────────",
      "gpt-6-sol high",
    ])).toBe("503 Service Unavailable");

    // Trailing error when bottom prompt has not drawn yet still matches.
    expect(codexErrorOnScreen([
      "› fix the bug",
      "■ 503 Service Unavailable",
    ])).toBe("503 Service Unavailable");

    // Old error above a newer turn / answer must NOT match (with or without bottom prompt).
    expect(codexErrorOnScreen([
      "■ stream disconnected before completion",
      "› next question",
      "Here is the answer.",
      "› ",
    ])).toBeNull();
    expect(codexErrorOnScreen([
      "■ stream disconnected before completion",
      "› next question",
      "Here is the answer.",
    ])).toBeNull();

    // Blank line between error and indented answer must NOT merge.
    expect(codexErrorOnScreen([
      "■ stream disconnected",
      "",
      "  indented reply",
      "› ",
    ])).toBeNull();

    // Plain prose mentioning 502 or empty screen must NOT match.
    expect(codexErrorOnScreen(["The log had 502 Bad Gateway", "› "])).toBeNull();
    expect(codexErrorOnScreen(["fake agent ready"])).toBeNull();
    expect(codexErrorOnScreen([])).toBeNull();
  });

  it("ignores terminal focus and mouse tracking reports while catching real keyboard input", () => {
    expect(isUserTyping("\x1b[I")).toBe(false);
    expect(isUserTyping("\x1b[O")).toBe(false);
    expect(isUserTyping("\x1b[<35;10;5M")).toBe(false);
    expect(isUserTyping("\x1b[<0;1;1m\x1b[I")).toBe(false);
    expect(isUserTyping("\x1b[M !#")).toBe(false);
    expect(isUserTyping("a")).toBe(true);
    expect(isUserTyping("\x1b")).toBe(true);
    expect(isUserTyping("\x03")).toBe(true);
    expect(isUserTyping("\r")).toBe(true);
    expect(isUserTyping("\x1b[Ix")).toBe(true);
  });
});

describe("TerminalHost automatic one-shot retry", () => {
  it("retries once on every transient Claude Code StopFailure, posts the notice, suppresses Live Activity/room failed while retrying, stops on 2nd failure, and resets after a successful turn", async () => {
    const failedCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 90,
      failed: (id) => failedCalls.push(id),
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const retryCount = () => (outText(events).match(new RegExp(`got: (?:\\x1b\\[[IO]|\\x1b\\[<[\\d;]+[Mm])*${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // Empty `❯ ` prompt on screen so inputClear() passes.
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));

    // 1. First transient failure (503): pending -> suppresses opts.failed, Live Activity, and room seat failed.
    await hook("UserPromptSubmit", { prompt: "hi" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(failedCalls).toEqual([]);
    expect(host.lastTurn(info.id)).toMatchObject({ ok: false, retrying: true });
    expect(liveSnapshot(host, Date.now()).ended).toEqual([]);
    expect(seatView(seatFor(info.id), host).failed).toBeNull();

    // Focus/mouse noise during the settle delay must NOT cancel auto-retry.
    host.write(info.id, "\x1b[I\x1b[<35;10;5M");

    // After autoRetryDelayMs: types `继续` once and emits the exact notice without Chinese full stop.
    await until(() => retryCount() === 1);
    const notice = host.get(info.id)!.notices.find((n) => n.id === AUTO_RETRY_NOTICE_ID);
    expect(notice?.text).toBe(AUTO_RETRY_NOTICE_TEXT);
    expect(notice?.text).toBe("连接断了，已自动重试一次");
    expect(notice?.text).not.toContain("。");
    expect(failedCalls).toEqual([]);

    // 2. Retried turn starts and fails a SECOND time -> stops, surfaces failure, calls opts.failed, alerts Live Activity & room seat.
    await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    await hook("StopFailure", { last_assistant_message: "API Error: 502 Bad Gateway" });
    expect(failedCalls).toEqual([info.id]);
    expect(host.lastTurn(info.id)?.ok).toBe(false);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(liveSnapshot(host, Date.now()).ended.some((e) => e.id === info.id && !e.ok)).toBe(true);
    expect(seatView(seatFor(info.id), host).failed).not.toBeNull();
    await sleep(160);
    expect(retryCount()).toBe(1);

    // 3. A turn that succeeds resets the retry counter -> subsequent transient kinds each retry once.
    const kinds = [
      "API Error: Connection error.",
      "API Error: read ECONNRESET",
      "API Error: socket hang up",
      "API Error: fetch failed",
      "API Error: network timeout",
      "API Error: 500 Internal Server Error",
      "API Error: 504 Gateway Timeout",
      "API Error: 529 overloaded_error",
      'API Error: {"type":"error","error":{"type":"overloaded_error","message":"please try again"}}',
      "API Error: Internal error encountered",
    ];
    let expected = 1;
    for (const msg of kinds) {
      await hook("UserPromptSubmit", { prompt: "ok" });
      await hook("Stop", { last_assistant_message: "done" });
      await hook("UserPromptSubmit", { prompt: "next" });
      await hook("StopFailure", { last_assistant_message: msg });
      expected += 1;
      await until(() => retryCount() === expected);
      // Redraw the empty prompt as the real CLI does; history pushes the old one above the bottom rows inputState reads.
      host.write(info.id, "setup-done\r");
      await until(() => host.screen(info.id).rows.length === 1 && host.screen(info.id).rows[0]!.includes("❯"));
    }
  });

  it("never retries non-transient StopFailure kinds and calls opts.failed right away", async () => {
    const failedCalls: string[] = [];
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoRetryDelayMs: 60, failed: (id) => failedCalls.push(id) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });

    const cases = [
      { error: "unknown", last_assistant_message: "API Error: 400 bench: request refused (E400)" },
      { error: "authentication_error", last_assistant_message: "API Error: 401 Unauthorized" },
      { error: "permission_error", last_assistant_message: "API Error: 403 Forbidden" },
      { error: "rate_limit", error_details: "You have hit your limit, resets at 3pm" },
      { error: "invalid_request", last_assistant_message: "API Error: context_length_exceeded" },
      { error: "cancelled", last_assistant_message: "context canceled by user" },
      { error: "permission", last_assistant_message: "permission denied" },
    ];
    for (const payload of cases) {
      const before = failedCalls.length;
      await hook("UserPromptSubmit", { prompt: "hi" });
      await hook("StopFailure", payload);
      expect(failedCalls.length).toBe(before + 1);
      expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    }
    await sleep(140);
    expect(outText(events)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);
    expect(host.get(info.id)!.notices.find((n) => n.id === AUTO_RETRY_NOTICE_ID)).toBeUndefined();
  });

  it("cancels or blocks auto-retry on user typing, non-empty input, a list on screen, agent's own retry line, or autoRetry: false", async () => {
    const failedCalls: string[] = [];
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoRetryDelayMs: 110, failed: (id) => failedCalls.push(id) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });

    // 1. User types during settle delay -> cancels immediately and triggers deferred opts.failed.
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("UserPromptSubmit", { prompt: "a" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(failedCalls).toHaveLength(0);
    expect(host.lastTurn(info.id)?.retrying).toBe(true);
    host.write(info.id, "wait");
    expect(failedCalls).toHaveLength(1);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    await sleep(160);
    expect(outText(events)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);

    // 2. Non-empty input already in box -> blocked at timer fire, deferred opts.failed called.
    host.write(info.id, "\rtyped half a draft\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("half a draft")));
    await hook("UserPromptSubmit", { prompt: "b" });
    await hook("StopFailure", { last_assistant_message: "API Error: ECONNRESET" });
    expect(failedCalls).toHaveLength(1);
    await until(() => failedCalls.length === 2);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(outText(events)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);

    // 3. List pops up on screen during settle delay (without user typing) -> blocked, deferred opts.failed called.
    host.write(info.id, "setup-done\r");
    await until(() => !host.screen(info.id).rows.some((r) => r.includes("half a draft")));
    host.write(info.id, "menu-in 30\r");
    await hook("UserPromptSubmit", { prompt: "c" });
    await hook("StopFailure", { last_assistant_message: "API Error: 502 Bad Gateway" });
    await until(() => failedCalls.length === 3);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(outText(events)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);

    // 4. Agent's own retry line on screen -> does not schedule auto-retry.
    host.write(info.id, "\x1b\rretry\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("Retrying in 5 seconds")));
    await hook("UserPromptSubmit", { prompt: "d" });
    await hook("StopFailure", { last_assistant_message: "API Error: Connection error." });
    expect(failedCalls).toHaveLength(4);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    await sleep(150);
    expect(outText(events)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);

    // 5. `autoRetry: false` disables automatic retry entirely.
    const offFailed: string[] = [];
    const offHost = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoRetry: false, autoRetryDelayMs: 40, failed: (id) => offFailed.push(id) });
    closers.push(() => offHost.closeAll());
    const offInfo = await offHost.spawn({ harness: "claude-code", cwd: tmpdir() });
    const offEvents: TerminalEvent[] = [];
    offHost.subscribe(offInfo.id, null, (e) => offEvents.push(e));
    await until(() => offHost.get(offInfo.id)!.title === "fake agent");
    offHost.write(offInfo.id, "setup-done\r");
    await until(() => offHost.screen(offInfo.id).rows.some((r) => r.includes("❯")));
    const offToken = hookTokenOf(offHost, offInfo.id);
    await offHost.hook(offInfo.id, offToken, { event: "UserPromptSubmit", payload: { prompt: "e" } });
    await offHost.hook(offInfo.id, offToken, { event: "StopFailure", payload: { last_assistant_message: "API Error: 503 Service Unavailable" } });
    expect(offFailed).toEqual([offInfo.id]);
    await sleep(120);
    expect(outText(offEvents)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);
  });

  it("handles Codex screen errors (immediate and delayed after OSC 7501), and skips bare or 400 errors", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoRetryDelayMs: 80, codexErrorLookMs: 60 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const retryCount = () => (outText(events).match(new RegExp(`got: (?:\\x1b\\[[IO]|\\x1b\\[<[\\d;]+[Mm])*${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // Bare `state error` with no error block on screen -> does NOT retry.
    await hook("UserPromptSubmit");
    host.write(info.id, "state error\r");
    await until(() => host.get(info.id)!.status === "idle");
    await sleep(180);
    expect(retryCount()).toBe(0);

    // Non-transient `■ 400 Bad Request` -> does NOT retry.
    await hook("UserPromptSubmit");
    host.write(info.id, "codex-err 400 Bad Request\r");
    await until(() => host.get(info.id)!.status === "idle");
    await sleep(180);
    expect(retryCount()).toBe(0);

    // Transient `■ stream disconnected before completion` -> retries once.
    await hook("UserPromptSubmit");
    host.write(info.id, "codex-err stream disconnected before completion\r");
    await until(() => retryCount() === 1);
    expect(host.get(info.id)!.notices.find((n) => n.id === AUTO_RETRY_NOTICE_ID)?.text).toBe(AUTO_RETRY_NOTICE_TEXT);

    // Success resets -> delayed screen error after OSC 7501 (`codex-err-late`) also retries once.
    await hook("UserPromptSubmit");
    await hook("Stop", { last_assistant_message: "ok" });
    await hook("UserPromptSubmit");
    host.write(info.id, "codex-err-late 502 Bad Gateway\r");
    await until(() => retryCount() === 2);
  });

  it("handles Antigravity Internal error encountered (including late 2nd error step without looping) and suppresses opts.failed during retry", async () => {
    let agyErr: { at: number; text: string } | null = null;
    const failedCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 80,
      agyErrorLookMs: 60,
      agyError: () => agyErr,
      failed: (id) => failedCalls.push(id),
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "agy", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "agy-answer\r");
    await until(() => host.screen(info.id).rows.some((r) => r.trim() === ">"));
    const token = hookTokenOf(host, info.id);
    let at = 1;
    const says = (agent_state: string) => host.hook(info.id, token, { event: "AgyStatus", payload: { at: ++at, agent_state, session_id: A } });
    const retryCount = () => (outText(events).match(new RegExp(`got: (?:\\x1b\\[[IO]|\\x1b\\[<[\\d;]+[Mm])*${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // 1. User #2616 case: agy status says `error`, agyError has `Error: 500 Internal error encountered`.
    await says("working");
    agyErr = { at: Date.now() + 10, text: "Error: 500 Internal error encountered" };
    await says("error");
    expect(failedCalls).toEqual([]);
    await until(() => retryCount() === 1);
    expect(host.get(info.id)!.notices.find((n) => n.id === AUTO_RETRY_NOTICE_ID)?.text).toBe(AUTO_RETRY_NOTICE_TEXT);

    // 2. Retried turn fails a 2nd time with status `idle` and a LATE error step -> must NOT retry a 2nd time!
    await says("working");
    await says("idle");
    agyErr = { at: Date.now() + 20, text: "Error: 500 Internal error encountered" };
    await until(() => host.lastTurn(info.id)?.ok === false && host.lastTurn(info.id)?.retrying === undefined);
    await sleep(160);
    expect(retryCount()).toBe(1);

    // 3. A clean turn (no new error step) resets after agyErrorLookMs -> next 500 retries once again.
    await says("working");
    await says("idle");
    await sleep(100);
    await says("working");
    agyErr = { at: Date.now() + 30, text: "Error: 500 Internal error encountered" };
    await says("idle");
    await until(() => retryCount() === 2);
  });

  it("handles OpenCode companion, Grok StopFailure, ACP AcpTurnEnd (skipping start/cancelled), and skips native pi", async () => {
    // 1. OpenCode companion `failed` -> calls `companion.say("继续")`.
    let link!: CompanionLink;
    const said: string[] = [];
    const companion: Companion = {
      start: async () => null,
      attach: (l) => { link = l; },
      stop: () => undefined,
      say: async (text) => { said.push(text); return true; },
    };
    // Make start() return args/env so host attaches the companion.
    const ocHost = new TerminalHost({
      launcher: (req) => ({
        file: process.execPath,
        args: [FAKE],
        env: { ...(process.env as Record<string, string>), FAKE_HOOK_SCRIPT: HOOK_SCRIPT, AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:9", AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken },
        hooks: false,
        companion: { ...companion, start: async () => ({ args: [FAKE], env: { ...(process.env as Record<string, string>), FAKE_HOOK_SCRIPT: HOOK_SCRIPT } }) },
      }),
      autoRetryDelayMs: 60,
    });
    closers.push(() => ocHost.closeAll());
    const oc = await ocHost.spawn({ harness: "opencode", cwd: tmpdir() });
    link.status("working");
    link.failed!("Error: ECONNRESET");
    // Room delivery (`say`) waits while auto-retry is pending.
    expect(await ocHost.say(oc.id, "from room")).toBe(false);
    await until(() => said.length === 1);
    expect(said).toEqual([AUTO_RETRY_TEXT]);
    expect(ocHost.get(oc.id)!.notices.find((n) => n.id === AUTO_RETRY_NOTICE_ID)?.text).toBe(AUTO_RETRY_NOTICE_TEXT);
    // 2nd failure stops; success resets.
    link.status("working");
    link.failed!("Error: 503 Service Unavailable");
    await sleep(120);
    expect(said).toHaveLength(1);
    link.status("working");
    link.status("idle");
    link.status("working");
    link.failed!("Error: 503 Service Unavailable");
    await until(() => said.length === 2);

    // 2. Grok StopFailure -> retries once.
    const grokHost = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoRetryDelayMs: 60 });
    closers.push(() => grokHost.closeAll());
    const grok = await grokHost.spawn({ harness: "grok", cwd: tmpdir() });
    const grokEvents: TerminalEvent[] = [];
    grokHost.subscribe(grok.id, null, (e) => grokEvents.push(e));
    await until(() => grokHost.get(grok.id)!.title === "fake agent");
    grokHost.write(grok.id, "setup-done\r");
    await until(() => grokHost.screen(grok.id).rows.some((r) => r.includes("❯")));
    const gTok = hookTokenOf(grokHost, grok.id);
    await grokHost.hook(grok.id, gTok, { event: "UserPromptSubmit", payload: {} });
    await grokHost.hook(grok.id, gTok, { event: "StopFailure", payload: { error: "connection_error", error_details: "socket hang up" } });
    await until(() => outText(grokEvents).includes(`got: ${AUTO_RETRY_TEXT}`));

    // 3. Fake ACP terminal: skips `start: true`, `cancelled: true`, AND unconfirmed input (missing `inputClear: true`, review #2805).
    const acpHost = new TerminalHost({ launcher: fakeLauncher({ acp: true }), autoRetryDelayMs: 60 });
    closers.push(() => acpHost.closeAll());
    const acp = await acpHost.spawn({ harness: "pi", cwd: tmpdir() });
    const acpEvents: TerminalEvent[] = [];
    acpHost.subscribe(acp.id, null, (e) => acpEvents.push(e));
    await until(() => outText(acpEvents).includes("fake agent ready"));
    const aTok = hookTokenOf(acpHost, acp.id);
    await acpHost.hook(acp.id, aTok, { event: "AcpTurnStart", payload: {} });
    await acpHost.hook(acp.id, aTok, { event: "AcpTurnEnd", payload: { error: "503 Service Unavailable", start: true, inputClear: true } });
    await acpHost.hook(acp.id, aTok, { event: "AcpTurnStart", payload: {} });
    await acpHost.hook(acp.id, aTok, { event: "AcpTurnEnd", payload: { error: "503 Service Unavailable", cancelled: true, inputClear: true } });
    await acpHost.hook(acp.id, aTok, { event: "AcpTurnStart", payload: {} });
    acpHost.write(acp.id, "unfinished-draft");
    await acpHost.hook(acp.id, aTok, { event: "AcpTurnEnd", payload: { error: "503 Service Unavailable" } });
    await sleep(120);
    expect(outText(acpEvents)).not.toContain(AUTO_RETRY_TEXT);
    expect(acpHost.lastTurn(acp.id)).toMatchObject({ ok: false });
    expect(acpHost.lastTurn(acp.id)?.retrying).toBeUndefined();

    // 4. Native pi (non-ACP) is skipped for now.
    const piHost = new TerminalHost({ launcher: fakeLauncher(), autoRetryDelayMs: 60 });
    closers.push(() => piHost.closeAll());
    const pi = await piHost.spawn({ harness: "pi", cwd: tmpdir() });
    const piEvents: TerminalEvent[] = [];
    piHost.subscribe(pi.id, null, (e) => piEvents.push(e));
    await until(() => piHost.get(pi.id)!.title === "fake agent");
    const pTok = hookTokenOf(piHost, pi.id);
    await piHost.hook(pi.id, pTok, { event: "PiAgentStart", payload: {} });
    await piHost.hook(pi.id, pTok, { event: "PiAgentEnd", payload: { error: "503 Service Unavailable" } });
    await sleep(140);
    expect(outText(piEvents)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);
  });

  it("preserves room turn attribution, blocks host.say before the working hook arrives, and still treats a hand-typed 继续 as user speech (review #2802, user #2070)", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-autoretry-room-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));
    const store = new RoomStore(dir);
    let host!: TerminalHost;
    const delivery = new RoomDelivery({
      store,
      seat: (id) => seatLive(host.get(id)),
      push: (id, text) => host.say(id, text),
    });
    host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 60,
      autoRetryStartMs: 200,
      prompted: (id, prompt) => delivery.userTyped(id, prompt),
      turnByRoom: (id) => delivery.turnByRoom(id),
      turnSaid: (id, said) => { delivery.turnSaid(id, said); },
      mail: (id, takes) => delivery.atTurnEnd(id, takes),
    });
    closers.push(() => host.closeAll());

    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });

    const room1 = store.create({ name: "开发群" });
    const room2 = store.create({ name: "二号群" });
    const seat1 = store.seat(room1.id, { terminal: info.id, was: seatLive(host.get(info.id))!.card });
    const seat2 = store.seat(room2.id, { terminal: info.id, was: seatLive(host.get(info.id))!.card });

    // 1. Room 1 wakes the terminal; delivery marks startedBy=room, turnRoom=room1, lastGiven=room1 #1.
    store.post(room1.id, { from: "you", text: `@${seat1.handle} 修一下登录`, expects: "answer" });
    delivery.look();
    await until(() => outText(events).includes("[Room 开发群") && delivery.turnByRoom(info.id));
    expect(delivery.turnByRoom(info.id)).toBe(true);
    expect(delivery.turnRoomOf(info.id)).toBe(room1.id);

    // Redraw empty `❯ ` prompt (the long room envelope scrolled row 0 off the 24-row fake terminal).
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.length === 1 && host.screen(info.id).rows[0]!.includes("❯"));

    await hook("UserPromptSubmit", { prompt: `[Room 开发群 · #1]\n@${seat1.handle} 修一下登录` });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });

    // During settle delay: room2 delivery is blocked and must NOT clobber room1's attribution.
    expect(await host.say(info.id, "room2")).toBe(false);
    store.post(room2.id, { from: "you", text: `@${seat2.handle} 顺便看下这里`, expects: "answer" });
    delivery.look();
    await sleep(15);
    expect(delivery.turnRoomOf(info.id)).toBe(room1.id);

    // 2. Auto-retry submits `继续`: BEFORE UserPromptSubmit arrives, host.say("room2") and room2 delivery stay blocked.
    await until(() => outText(events).includes(`got: ${AUTO_RETRY_TEXT}`));
    expect(host.get(info.id)!.status).toBe("idle");
    expect(await host.say(info.id, "room2")).toBe(false);
    delivery.look();
    await sleep(15);
    expect(delivery.turnRoomOf(info.id)).toBe(room1.id);
    expect(store.get(room2.id).receipts[1]?.[seat2.handle]).toBe("sent");

    // 3. Auto-retry's own `UserPromptSubmit("继续")` is claimed: byRoom stays true, room1 stays intact, NO "用户直接跟它说了话".
    const submitReply = await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    expect(submitReply).toBeNull();
    expect(delivery.turnByRoom(info.id)).toBe(true);
    expect(delivery.turnRoomOf(info.id)).toBe(room1.id);
    expect(store.messages(room1.id).some((m) => m.text.includes("直接跟我说了话"))).toBe(false);

    // 4. Retried turn succeeds -> byRoom is still true (not listed standalone in /live), and turnSaid relays to room1!
    await hook("Stop", { last_assistant_message: "登录问题已修好" });
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true, byRoom: true });
    expect(liveSnapshot(host, Date.now(), store, (t) => delivery.turnByRoom(t), (t, r) => delivery.workingFor(t, r), (t) => delivery.turnRoomOf(t)).ended).toEqual([]);
    expect(store.messages(room1.id).some((m) => m.from === seat1.handle && m.text.includes("登录问题已修好"))).toBe(true);
    // And Stop's mail handoff delivered room2's waiting message now that room1's turn completed.
    await until(() => store.get(room2.id).receipts[1]?.[seat2.handle] === "delivered");

    // 5. A hand-typed `继续` from the user on a later turn MUST NOT be ignored: treated as user speech in terminal.
    await hook("Stop", { last_assistant_message: "二号群也好了" });
    const handSubmit = await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    expect(handSubmit).not.toBeNull();
    expect(delivery.turnByRoom(info.id)).toBe(false);
    expect(delivery.turnRoomOf(info.id)).toBeNull();
    expect(store.messages(room1.id).some((m) => m.text.includes("直接跟我说了话"))).toBe(true);
    await hook("Stop", { last_assistant_message: "终端里直接回复" });
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true, byRoom: false });
    expect(liveSnapshot(host, Date.now(), store, (t) => delivery.turnByRoom(t)).ended.some((e) => e.id === info.id && e.ok)).toBe(true);

    // 6. If the agent never fires a working hook after auto-retry, both the say guard and the prompt claim expire after autoRetryStartMs.
    store.post(room1.id, { from: "you", text: `@${seat1.handle} 再看一条`, expects: "answer" });
    const again = store.messages(room1.id).at(-1)!;
    delivery.look();
    await until(() => outText(events).includes("再看一条") && store.get(room1.id).receipts[again.seq]?.[seat1.handle] === "delivered");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.length === 1 && host.screen(info.id).rows[0]!.includes("❯"));
    await hook("UserPromptSubmit", { prompt: `[Room 开发群 · #4]\n@${seat1.handle} 再看一条` });
    await hook("StopFailure", { last_assistant_message: "API Error: 502 Bad Gateway" });
    await until(() => (outText(events).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length === 2);
    expect(await host.say(info.id, "room2")).toBe(false);
    await sleep(240);
    // Prompt claim expired without any host.write: hand-typed `继续` is still treated as user speech.
    const lateHand = await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    expect(lateHand).not.toBeNull();
    expect(delivery.turnByRoom(info.id)).toBe(false);
    await hook("Stop", { last_assistant_message: "好了" });

    // And `host.say` itself unblocks once autoRetryStartMs expires even with no hooks at all.
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.length === 1 && host.screen(info.id).rows[0]!.includes("❯"));
    await hook("UserPromptSubmit", { prompt: "x" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => (outText(events).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length === 3);
    expect(await host.say(info.id, "still-blocked")).toBe(false);
    await sleep(240);
    expect(await host.say(info.id, "after-expiry")).toBe(true);
  });

  it("ACP driver confirms empty input and no queued message before auto-retry; skips and leaves unfinished drafts untouched (review #2805)", async () => {
    let host!: TerminalHost;
    // Minimal local hook endpoint forwarding `acpDriver.ts` hooks into `host.hook`.
    const server = createServer((req, res) => {
      if (req.url === "/terminals/room") { res.writeHead(403).end(); return; }
      if (req.url !== "/terminals/hook") { res.writeHead(404).end(); return; }
      const id = String(req.headers["x-agentswitch-terminal"] ?? "");
      const auth = String(req.headers.authorization ?? "");
      const token = auth.startsWith("Bearer ") ? auth.slice(7) : "";
      const chunks: Buffer[] = [];
      req.on("data", (c: Buffer) => chunks.push(c));
      req.on("end", () => {
        const body = JSON.parse(Buffer.concat(chunks).toString("utf8")) as { event: string; payload?: Record<string, unknown> };
        void host.hook(id, token, { event: body.event, payload: body.payload ?? {} }).then((output) => {
          res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ output }));
        }, () => res.writeHead(500).end());
      });
    });
    await new Promise<void>((ok) => server.listen(0, "127.0.0.1", ok));
    closers.push(() => { server.closeAllConnections(); server.close(); });
    const base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
    const spec: AcpSpec = { command: [process.execPath, FAKE_ACP], auth: "key" };
    host = new TerminalHost({
      launcher: (req) => ({
        file: process.execPath,
        args: [ACP_DRIVER],
        hooks: true,
        acp: true,
        env: { ...(process.env as Record<string, string>), TERM: "xterm-256color", AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: base, AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken, AGENTSWITCH_ACP_SPEC: JSON.stringify(spec) },
      }),
      autoRetryDelayMs: 60,
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "pi", cwd: tmpdir() });
    const screen = () => host.screenTail(info.id, 60).join("\n");
    await until(() => host.get(info.id)!.agentSessionId === "acp-session-1", 8000);

    // 1. Draft typed during a failing 503 turn (no Enter): driver reports inputClear=false -> NO auto-retry, draft NOT submitted with `继续`!
    host.write(info.id, "fail503\r");
    await until(() => host.get(info.id)!.status === "working");
    host.write(info.id, "unfinished-draft");
    await until(() => host.get(info.id)!.status === "idle" && host.lastTurn(info.id)?.ok === false);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    await sleep(140);
    expect(screen()).not.toContain(`Hello: unfinished-draft`);
    expect(screen()).not.toContain(`Hello: ${AUTO_RETRY_TEXT}`);
    expect(host.get(info.id)!.notices.find((n) => n.id === AUTO_RETRY_NOTICE_ID)).toBeUndefined();

    // Clear the draft with ^C, then test queued user message during a failing 503 turn: no auto-retry, queued message runs.
    host.write(info.id, "\x03");
    host.write(info.id, "fail503\r");
    await until(() => host.get(info.id)!.status === "working");
    host.write(info.id, "queued-next\r");
    await until(() => screen().includes("Hello: queued-next") && host.get(info.id)!.status === "idle");
    expect(screen()).not.toContain(`Hello: ${AUTO_RETRY_TEXT}`);

    // 2. Clean 503 failure (empty input, no queue): driver reports inputClear=true -> auto-retries once via control OSC!
    host.write(info.id, "fail503\r");
    await until(() => screen().includes(`Hello: ${AUTO_RETRY_TEXT}`) && host.get(info.id)!.status === "idle", 8000);
    expect(host.get(info.id)!.notices.find((n) => n.id === AUTO_RETRY_NOTICE_ID)?.text).toBe(AUTO_RETRY_NOTICE_TEXT);
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true });
  }, 15_000);

  it("holds liveSnapshot.ended and mail across delayed Codex/agy look windows, and rejects agy retry after Esc or arrow key across duplicate idle (review #2803, #2808)", async () => {
    // 1. Codex delayed look: while OSC error waits for screen row, liveSnapshot.ended must NOT prematurely report failure.
    const cHost = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoRetryDelayMs: 80, codexErrorLookMs: 90 });
    closers.push(() => cHost.closeAll());
    const codex = await cHost.spawn({ harness: "codex", cwd: tmpdir() });
    const cEvents: TerminalEvent[] = [];
    cHost.subscribe(codex.id, null, (e) => cEvents.push(e));
    await until(() => cHost.get(codex.id)!.title === "fake agent");
    const cTok = hookTokenOf(cHost, codex.id);
    await cHost.hook(codex.id, cTok, { event: "UserPromptSubmit", payload: {} });
    cHost.write(codex.id, "codex-err-late 503 Service Unavailable\r");
    await until(() => cHost.get(codex.id)!.status === "idle");
    expect(liveSnapshot(cHost, Date.now()).ended).toEqual([]);
    await until(() => outText(cEvents).includes(`got: ${AUTO_RETRY_TEXT}`));

    // Bare Codex error (no screen error ever draws): once codexErrorLookMs finishes, liveSnapshot.ended surfaces failure.
    await cHost.hook(codex.id, cTok, { event: "UserPromptSubmit", payload: {} });
    await cHost.hook(codex.id, cTok, { event: "Stop", payload: { last_assistant_message: "ok" } });
    await cHost.hook(codex.id, cTok, { event: "UserPromptSubmit", payload: {} });
    cHost.write(codex.id, "setup-done\r");
    await until(() => !cHost.screen(codex.id).rows.some((r) => r.includes("503")));
    cHost.write(codex.id, "state error\r");
    await until(() => cHost.get(codex.id)!.status === "idle");
    expect(liveSnapshot(cHost, Date.now()).ended).toEqual([]);
    await until(() => liveSnapshot(cHost, Date.now()).ended.some((e) => e.id === codex.id && !e.ok));

    // 2. Antigravity delayed look on both `error` and `idle`: no premature liveSnapshot.ended or mail; normal idle still reports once confirmed.
    let agyErr: { at: number; text: string } | null = null;
    const agyFailedCalls: string[] = [];
    const agyMailCalls: string[] = [];
    const aHost = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 60,
      agyErrorLookMs: 70,
      agyError: () => agyErr,
      failed: (id) => agyFailedCalls.push(id),
      mail: (id) => { agyMailCalls.push(id); return null; },
    });
    closers.push(() => aHost.closeAll());
    const agy = await aHost.spawn({ harness: "agy", cwd: tmpdir() });
    const aEvents: TerminalEvent[] = [];
    aHost.subscribe(agy.id, null, (e) => aEvents.push(e));
    await until(() => aHost.get(agy.id)!.title === "fake agent");
    aHost.write(agy.id, "agy-answer\r");
    await until(() => aHost.screen(agy.id).rows.some((r) => r.trim() === ">"));
    const aTok = hookTokenOf(aHost, agy.id);
    let seq = 1;
    const status = (state: string) => aHost.hook(agy.id, aTok, { event: "AgyStatus", payload: { at: ++seq, agent_state: state, session_id: A } });
    const agyRetries = () => (outText(aEvents).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // 2a. working -> idle (late error arrives on second look): no premature success in /live and no premature mail.
    await status("working");
    await status("idle");
    expect(liveSnapshot(aHost, Date.now()).ended).toEqual([]);
    expect(agyMailCalls).toEqual([]);
    agyErr = { at: Date.now() + 50, text: "Error: 500 Internal error encountered" };
    await until(() => agyRetries() === 1);
    expect(agyMailCalls).toEqual([]);

    // 2b. Normal clean turn (working -> idle, NO error step ever arrives): once look finishes, /live reports ok and mail runs.
    await status("working");
    await status("idle");
    expect(liveSnapshot(aHost, Date.now()).ended).toEqual([]);
    await until(() => liveSnapshot(aHost, Date.now()).ended.some((e) => e.id === agy.id && e.ok));
    expect(agyMailCalls).toHaveLength(1);

    // 2c. working -> error (late transient step arrives on second look): no premature failure in /live, no premature mail, retries once.
    await status("working");
    await status("error");
    expect(liveSnapshot(aHost, Date.now()).ended).toEqual([]);
    expect(agyFailedCalls).toHaveLength(0);
    expect(agyMailCalls).toHaveLength(1);
    agyErr = { at: Date.now() + 120, text: "Error: 500 Internal error encountered" };
    await until(() => agyRetries() === 2);
    expect(agyFailedCalls).toHaveLength(0);
    expect(agyMailCalls).toHaveLength(1);
    // Reset with a clean turn before the Esc / arrow-key checks.
    await status("working");
    await status("idle");
    await until(() => agyMailCalls.length === 2);

    // 2d. working -> error (no step yet) -> user presses Esc -> step lands -> duplicate idle arrives: NO retry, opts.failed once.
    await status("working");
    await status("error");
    expect(liveSnapshot(aHost, Date.now()).ended).toEqual([]);
    expect(agyFailedCalls).toHaveLength(0);
    aHost.write(agy.id, "\x1b");
    expect(agyFailedCalls).toHaveLength(1);
    agyErr = { at: Date.now() + 250, text: "Error: 500 Internal error encountered" };
    await status("idle");
    await sleep(150);
    expect(agyRetries()).toBe(2);
    expect(agyFailedCalls).toHaveLength(1);

    // 2e. Same with arrow key (\x1b[A]) AND step landing AFTER duplicate idle (#2808): NO retry, opts.failed once.
    await status("working");
    await status("error");
    aHost.write(agy.id, "\x1b[A");
    expect(agyFailedCalls).toHaveLength(2);
    await status("idle");
    agyErr = { at: Date.now() + 400, text: "Error: 500 Internal error encountered" };
    await sleep(160);
    expect(agyRetries()).toBe(2);
    expect(agyFailedCalls).toHaveLength(2);
  });

  it("ignores stale Codex error from a previous turn when a new turn draws a late 400 or no new error (review #2806)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoRetryDelayMs: 60, codexErrorLookMs: 70 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });

    // Turn 1: `codex-err 503 Service Unavailable` displayed, user intervenes to cancel retry (503 remains on screen).
    await hook("UserPromptSubmit", { prompt: "first" });
    host.write(info.id, "codex-err 503 Service Unavailable\r");
    await until(() => host.get(info.id)!.status === "idle" && host.lastTurn(info.id)?.retrying === true);
    host.write(info.id, "\x1b");
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();

    // Turn 2: UserPromptSubmit -> codex-err-late 400 Bad Request (OSC arrives while Turn 1's 503 is still on screen!).
    await hook("UserPromptSubmit", { prompt: "second" });
    host.write(info.id, "\x15codex-err-late 400 Bad Request\r");
    await until(() => host.get(info.id)!.status === "idle");
    await sleep(180);
    expect(outText(events)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);
    expect(host.lastTurn(info.id)?.line).toContain("400 Bad Request");
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();

    // Turn 3: stale 503 still on screen, bare `state error` (no new error drawn) -> unattributable, must NOT retry.
    await hook("UserPromptSubmit", { prompt: "reset-stale" });
    host.write(info.id, "codex-err 503 Service Unavailable\r");
    await until(() => host.get(info.id)!.status === "idle" && host.lastTurn(info.id)?.retrying === true);
    host.write(info.id, "\x1b");
    await hook("UserPromptSubmit", { prompt: "third" });
    host.write(info.id, "\x15state error\r");
    await until(() => host.get(info.id)!.status === "idle");
    await sleep(180);
    expect(outText(events)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
  });

  it("cancels pending auto-retry and settles deferred opts.failed exactly once on Grok StopCancelled (review #2808)", async () => {
    const failedCalls: string[] = [];
    const host = new TerminalHost({ launcher: fakeLauncher(), choiceLookMs: 20, autoRetryDelayMs: 80, failed: (id) => failedCalls.push(id) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "grok", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const retries = () => (outText(events).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // 1. StopFailure(503) -> StopCancelled while pending (no keyboard bytes): stops timer, calls opts.failed once.
    await hook("UserPromptSubmit", { prompt: "a" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(failedCalls).toHaveLength(0);
    await hook("StopCancelled");
    await hook("StopCancelled");   // duplicate cancel must not double-report
    expect(failedCalls).toHaveLength(1);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    await sleep(140);
    expect(retries()).toBe(0);

    // 2. StopFailure(503) -> auto-retry fires -> StopCancelled during retried turn: settles deferred opts.failed once.
    await hook("UserPromptSubmit", { prompt: "b" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => retries() === 1);
    expect(failedCalls).toHaveLength(1);
    await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    await hook("StopCancelled");
    await hook("StopCancelled");
    expect(failedCalls).toHaveLength(2);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
  });

  it("does not attribute an earlier agy turn's late error step to a newer turn or auto-retry on initial idle without working (review #2823)", async () => {
    // 1. Turn A working -> error (no step yet) -> 30ms later Turn B working -> Turn A's error step (with at < B start) lands -> Turn B idle:
    //    Turn B must remain ok and must NOT auto-retry.
    let agyErr: { at: number; text: string } | null = null;
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 60,
      agyErrorLookMs: 60,
      agyError: () => agyErr,
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "agy", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "agy-answer\r");
    await until(() => host.screen(info.id).rows.some((r) => r.trim() === ">"));
    const token = hookTokenOf(host, info.id);
    let seq = 1;
    const status = (state: string) => host.hook(info.id, token, { event: "AgyStatus", payload: { at: ++seq, agent_state: state, session_id: A } });

    await status("working");
    const turnAErrorAt = Date.now();
    await status("error");
    await sleep(30);
    await status("working");
    // Turn A's late error step flushes to disk after Turn B started, carrying Turn A's earlier timestamp.
    agyErr = { at: turnAErrorAt, text: "Error: 500 Internal error encountered" };
    await status("idle");
    await until(() => host.lastTurn(info.id)?.ok === true && host.lastTurn(info.id)?.retrying === undefined);
    await sleep(120);
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true });
    expect(outText(events)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);

    // 2. Fresh agy terminal that has NEVER worked (only initial idle) sees an error step newer than createdAt -> must NOT auto-retry.
    let freshErr: { at: number; text: string } | null = null;
    const freshHost = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 60,
      agyErrorLookMs: 60,
      agyError: () => freshErr,
    });
    closers.push(() => freshHost.closeAll());
    const fresh = await freshHost.spawn({ harness: "agy", cwd: tmpdir() });
    const freshEvents: TerminalEvent[] = [];
    freshHost.subscribe(fresh.id, null, (e) => freshEvents.push(e));
    await until(() => freshHost.get(fresh.id)!.title === "fake agent");
    freshHost.write(fresh.id, "agy-answer\r");
    await until(() => freshHost.screen(fresh.id).rows.some((r) => r.trim() === ">"));
    freshErr = { at: Date.now() + 50, text: "Error: 500 Internal error encountered" };
    const fTok = hookTokenOf(freshHost, fresh.id);
    await freshHost.hook(fresh.id, fTok, { event: "AgyStatus", payload: { at: 1, agent_state: "idle", session_id: A } });
    await sleep(140);
    expect(outText(freshEvents)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);
  });

  it("keeps post-send say guard and prompt claim intact across arrow keys, while arrow keys before send still cancel (review #2824)", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-autoretry-arrow-"));
    closers.push(() => rmSync(dir, { recursive: true, force: true }));
    const store = new RoomStore(dir);
    let host!: TerminalHost;
    const delivery = new RoomDelivery({
      store,
      seat: (id) => seatLive(host.get(id)),
      push: (id, text) => host.say(id, text),
    });
    host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 60,
      autoRetryStartMs: 400,
      prompted: (id, prompt) => delivery.userTyped(id, prompt),
      turnByRoom: (id) => delivery.turnByRoom(id),
      mail: (id, takes) => delivery.atTurnEnd(id, takes),
    });
    closers.push(() => host.closeAll());

    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });

    const room = store.create({ name: "开发群" });
    const seat = store.seat(room.id, { terminal: info.id, was: seatLive(host.get(info.id))!.card });
    store.post(room.id, { from: "you", text: `@${seat.handle} 查一下`, expects: "answer" });
    delivery.look();
    await until(() => outText(events).includes("[Room 开发群") && delivery.turnByRoom(info.id));
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));

    // 1. BEFORE auto-retry sends: pressing left arrow cancels pending retry immediately.
    await hook("UserPromptSubmit", { prompt: `[Room 开发群 · #1]\n@${seat.handle} 查一下` });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(host.lastTurn(info.id)?.retrying).toBe(true);
    host.byPerson(info.id, { data: "\x1b[D" });
    host.write(info.id, "\x1b[D");
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    await sleep(120);
    expect(outText(events)).not.toContain(`got: ${AUTO_RETRY_TEXT}`);

    // 2. AFTER auto-retry sends `继续` (before UserPromptSubmit arrives): pressing left arrow must NOT unblock `say` or drop claim.
    host.write(info.id, "\x15setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("UserPromptSubmit", { prompt: `[Room 开发群 · #1]\n@${seat.handle} 查一下` });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => outText(events).includes(`got: ${AUTO_RETRY_TEXT}`));
    host.byPerson(info.id, { data: "\x1b[D" });
    host.write(info.id, "\x1b[D");
    expect(await host.say(info.id, "second")).toBe(false);
    const submitReply = await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    expect(submitReply).toBeNull();
    expect(delivery.turnByRoom(info.id)).toBe(true);
    expect(delivery.turnRoomOf(info.id)).toBe(room.id);
    expect(store.messages(room.id).some((m) => m.text.includes("直接跟我说了话"))).toBe(false);
    await hook("Stop", { last_assistant_message: "查完了" });
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true, byRoom: true });
  });

  it("settles deferred failure once and restores liveSnapshot.ended when autoRetryStartMs expires with no working hook (review #2825)", async () => {
    const failedCalls: string[] = [];
    const mailCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 50,
      autoRetryStartMs: 80,
      failed: (id) => failedCalls.push(id),
      mail: (id) => { mailCalls.push(id); return null; },
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });

    await hook("UserPromptSubmit", { prompt: "hi" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => outText(events).includes(`got: ${AUTO_RETRY_TEXT}`));
    expect(failedCalls).toEqual([]);
    expect(host.lastTurn(info.id)?.retrying).toBe(true);
    expect(liveSnapshot(host, Date.now()).ended).toEqual([]);

    // No working hook ever arrives -> after autoRetryStartMs, ticket settles once, strips retrying, surfaces failure, and releases mail/say.
    await sleep(140);
    expect(failedCalls).toEqual([info.id]);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(liveSnapshot(host, Date.now()).ended.some((e) => e.id === info.id && !e.ok)).toBe(true);
    expect(mailCalls).toEqual([info.id]);
    expect(await host.say(info.id, "after-timeout")).toBe(true);

    // A later StopCancelled must not fire opts.failed a second time.
    await hook("StopCancelled");
    expect(failedCalls).toEqual([info.id]);
  });

  it("does not revive a cancelled turn on duplicate StopFailure(503), while a genuinely new turn still retries (review #2831)", async () => {
    const failedCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 60,
      failed: (id) => failedCalls.push(id),
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const retries = () => (outText(events).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // 1. UserPromptSubmit -> StopFailure(503) -> left arrow cancels -> duplicate StopFailure(503) for SAME turn:
    //    must NOT reopen a retry ticket, retrying stays undefined, opts.failed stays 1, and never types `继续`.
    await hook("UserPromptSubmit", { prompt: "first" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(host.lastTurn(info.id)?.retrying).toBe(true);
    host.write(info.id, "\x1b[D");
    expect(failedCalls).toEqual([info.id]);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    const beforeDup = host.lastTurn(info.id);

    await sleep(30);
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    // Entire lastTurn (including `at` used by pusher.ts) must stay identical (review #2838).
    expect(host.lastTurn(info.id)).toEqual(beforeDup);
    expect(failedCalls).toEqual([info.id]);
    await sleep(160);
    expect(retries()).toBe(0);
    expect(host.lastTurn(info.id)).toEqual(beforeDup);

    // 2. A genuinely new turn (new UserPromptSubmit) still gets its one-shot retry!
    host.write(info.id, "\x15setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("UserPromptSubmit", { prompt: "second" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(host.lastTurn(info.id)?.retrying).toBe(true);
    await until(() => retries() === 1);
  });

  it("ignores sub-agent StopFailure (with agent_id) before ending or overwriting main session turn or retry ticket (review #2832)", async () => {
    const failedCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 50,
      autoRetryStartMs: 90,
      failed: (id) => failedCalls.push(id),
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });

    // 1. Sub-agent StopFailure arrives after main auto-retry sent `继续` (before UserPromptSubmit):
    //    must NOT cancel startTimer, overwrite main 503, or wedge host.say / opts.failed.
    await hook("UserPromptSubmit", { prompt: "main-1" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => outText(events).includes(`got: ${AUTO_RETRY_TEXT}`));
    await hook("StopFailure", { agent_id: "child", error: "child failure" });
    expect(host.lastTurn(info.id)?.line).toContain("503");
    await sleep(140);
    expect(failedCalls).toEqual([info.id]);
    expect(host.lastTurn(info.id)?.line).toContain("503");
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(await host.say(info.id, "after-child-timeout")).toBe(true);

    // 2. Sub-agent StopFailure arrives while main session is working:
    //    main session stays `working`, and main `Stop` succeeds cleanly as `ok: true`.
    await hook("UserPromptSubmit", { prompt: "main-2" });
    await hook("StopFailure", { agent_id: "child", error: "child failure" });
    expect(host.get(info.id)!.status).toBe("working");
    await hook("Stop", { last_assistant_message: "main done" });
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true, line: "main done" });
  });

  it("ignores duplicate StopFailure after a retried turn succeeds or fails a second time (review #2837)", async () => {
    const failedCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 50,
      failed: (id) => failedCalls.push(id),
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const retries = () => (outText(events).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // 1. 503 -> auto-retry -> UserPromptSubmit("继续") -> Stop ok -> 30ms later duplicate 503 with NO new turn:
    //    must keep ok: true, must NOT send a 2nd `继续`, and must NOT call opts.failed.
    await hook("UserPromptSubmit", { prompt: "p1" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => retries() === 1);
    await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    await hook("Stop", { last_assistant_message: "all good" });
    const afterOk = host.lastTurn(info.id);
    expect(afterOk).toMatchObject({ ok: true, line: "all good" });
    await sleep(30);
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await sleep(120);
    expect(host.lastTurn(info.id)).toEqual(afterOk);
    expect(retries()).toBe(1);
    expect(failedCalls).toEqual([]);

    // 2. 503 -> auto-retry -> UserPromptSubmit("继续") -> 2nd failure (502) -> duplicate 503 with NO new turn:
    //    opts.failed must stay 1 (not 2), entire lastTurn stays unchanged on the 502 error, and no extra retry.
    await hook("UserPromptSubmit", { prompt: "p2" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => retries() === 2);
    await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    await hook("StopFailure", { last_assistant_message: "API Error: 502 Bad Gateway" });
    expect(failedCalls).toEqual([info.id]);
    const afterSecondFail = host.lastTurn(info.id);
    expect(afterSecondFail?.line).toContain("502");
    await sleep(30);
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await sleep(120);
    expect(failedCalls).toEqual([info.id]);
    expect(host.lastTurn(info.id)).toEqual(afterSecondFail);
    expect(retries()).toBe(2);

    // 3. After auto-retry sent `继续` (before UserPromptSubmit arrives), duplicate 503 must NOT settle early or alter lastTurn (#2838).
    await hook("UserPromptSubmit", { prompt: "reset" });
    await hook("Stop", { last_assistant_message: "ok" });
    await hook("UserPromptSubmit", { prompt: "p3" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => retries() === 3);
    const awaitingTurn = host.lastTurn(info.id);
    expect(awaitingTurn?.retrying).toBe(true);
    await sleep(30);
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(host.lastTurn(info.id)).toEqual(awaitingTurn);
    expect(failedCalls).toEqual([info.id]);
    expect(liveSnapshot(host, Date.now()).ended).toEqual([]);
    // Once UserPromptSubmit("继续") + Stop arrives, the retried turn completes cleanly!
    await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    await hook("Stop", { last_assistant_message: "recovered" });
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true, line: "recovered" });
    expect(failedCalls).toEqual([info.id]);

    // 4. While still `pending` (before send), duplicate 503 keeps lastTurn unchanged, while an explicit non-transient 400 cancels (#2838, #2839).
    await hook("UserPromptSubmit", { prompt: "p4" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    const pendingTurn = host.lastTurn(info.id);
    expect(pendingTurn?.retrying).toBe(true);
    await sleep(15);
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(host.lastTurn(info.id)).toEqual(pendingTurn);
    await hook("StopFailure", { last_assistant_message: "API Error: 400 Bad Request" });
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(host.lastTurn(info.id)?.line).toContain("400 Bad Request");
    expect(failedCalls).toEqual([info.id, info.id]);
    await sleep(120);
    expect(retries()).toBe(3);

    // 5. While `awaiting-start`, an explicit non-transient 400 still cancels waiting and reveals the error (#2839).
    await hook("UserPromptSubmit", { prompt: "p5" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => retries() === 4);
    expect(host.lastTurn(info.id)?.retrying).toBe(true);
    await hook("StopFailure", { last_assistant_message: "API Error: 400 Bad Request" });
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(host.lastTurn(info.id)?.line).toContain("400 Bad Request");
    expect(failedCalls).toEqual([info.id, info.id, info.id]);
    // Duplicate 503 right after that 400 settled must also be dropped without changing lastTurn.
    const settled400 = host.lastTurn(info.id);
    await sleep(30);
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(host.lastTurn(info.id)).toEqual(settled400);
    expect(failedCalls).toEqual([info.id, info.id, info.id]);
  });

  it("keeps retry wait intact on empty or bare unknown StopFailure during pending/awaiting-start, while first bare unknown still fails immediately (review #2848)", async () => {
    expect(isExplicitNonTransientTurnError("")).toBe(false);
    expect(isExplicitNonTransientTurnError("unknown")).toBe(false);
    expect(isExplicitNonTransientTurnError("503 Service Unavailable")).toBe(false);
    expect(isExplicitNonTransientTurnError("400 Bad Request")).toBe(true);
    expect(isExplicitNonTransientTurnError("rate_limit")).toBe(true);
    expect(isExplicitNonTransientTurnError("permission_denied")).toBe(true);
    expect(isExplicitNonTransientTurnError("cancelled")).toBe(true);
    expect(isExplicitNonTransientTurnError("aborted by user")).toBe(true);

    const failedCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 60,
      failed: (id) => failedCalls.push(id),
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const retries = () => (outText(events).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // 1. Baseline: first StopFailure with empty payload or bare error="unknown" fails immediately and does NOT retry.
    await hook("UserPromptSubmit", { prompt: "u0" });
    await hook("StopFailure", { error: "unknown" });
    expect(failedCalls).toEqual([info.id]);
    expect(host.lastTurn(info.id)).toMatchObject({ ok: false, line: "unknown" });
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    await hook("UserPromptSubmit", { prompt: "u1" });
    await hook("StopFailure", {});
    expect(failedCalls).toEqual([info.id, info.id]);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    await sleep(110);
    expect(retries()).toBe(0);

    // 2. 503 -> pending -> empty StopFailure AND error="unknown": must NOT overwrite 503, call failed, expose /live, or unblock say; retry proceeds!
    await hook("UserPromptSubmit", { prompt: "p1" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    const pendingTurn = host.lastTurn(info.id);
    expect(pendingTurn?.retrying).toBe(true);
    await sleep(15);
    await hook("StopFailure", {});
    await hook("StopFailure", { error: "unknown" });
    expect(host.lastTurn(info.id)).toEqual(pendingTurn);
    expect(failedCalls).toEqual([info.id, info.id]);
    expect(liveSnapshot(host, Date.now()).ended).toEqual([]);
    expect(await host.say(info.id, "room-msg")).toBe(false);
    await until(() => retries() === 1);

    // 3. 503 -> awaiting-start -> empty StopFailure AND error="unknown": must keep waiting intact and block host.say!
    const awaitingTurn = host.lastTurn(info.id);
    expect(awaitingTurn?.retrying).toBe(true);
    await sleep(20);
    await hook("StopFailure", {});
    await hook("StopFailure", { error: "unknown" });
    expect(host.lastTurn(info.id)).toEqual(awaitingTurn);
    expect(failedCalls).toEqual([info.id, info.id]);
    expect(liveSnapshot(host, Date.now()).ended).toEqual([]);
    expect(await host.say(info.id, "room-msg")).toBe(false);
    // Retried turn completes cleanly once working hook arrives.
    await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    await hook("Stop", { last_assistant_message: "recovered" });
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true, line: "recovered" });
    expect(failedCalls).toEqual([info.id, info.id]);

    // 4. Real Claude Code 400 (`error: "unknown"` paired with `last_assistant_message: "API Error: 400 ..."`) still cancels waiting.
    await hook("UserPromptSubmit", { prompt: "p2" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => retries() === 2);
    await hook("StopFailure", { error: "unknown", last_assistant_message: "API Error: 400 bench: request refused (E400)" });
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(host.lastTurn(info.id)?.line).toContain("400 bench: request refused");
    expect(failedCalls).toEqual([info.id, info.id, info.id]);
    expect(liveSnapshot(host, Date.now()).ended.some((e) => e.id === info.id)).toBe(true);
  });

  it("does not let a background sub-agent PermissionRequest claim main's awaiting-start retry ticket or clear its start timer (review #2870)", async () => {
    const failedCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 40,
      autoRetryStartMs: 200,
      failed: (id) => failedCalls.push(id),
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const now = () => host.get(info.id)!;
    const retries = () => (outText(events).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // 1. Main 503 -> auto-retry sent (awaiting-start, main never starts) -> sub-agent PreToolUse -> PermissionRequest ->
    //    allow -> PostToolUse -> SubagentStop: must keep awaiting-start, keep host.say blocked until start timeout,
    //    and settle start-timeout once with failed=1 and retrying cleared.
    await hook("UserPromptSubmit", { prompt: "m1" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => retries() === 1);
    expect(host.lastTurn(info.id)?.retrying).toBe(true);

    await hook("PreToolUse", { agent_id: "bg1", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "ls" }, tool_use_id: "b1" });
    const ask1 = hook("PermissionRequest", { agent_id: "bg1", tool_name: "Bash", tool_input: { command: "ls" } });
    await until(() => now().permissions.length === 1);
    host.decide(info.id, now().permissions[0]!.id, "allow");
    await ask1;
    await hook("PostToolUse", { agent_id: "bg1", tool_name: "Bash", tool_input: { command: "ls" }, tool_use_id: "b1" });
    await hook("SubagentStop", { agent_id: "bg1", agent_type: "Explore" });
    // Before 200ms start timeout: main returned to idle visually, but retry ticket is still awaiting-start so say stays blocked!
    expect(now().status).toBe("idle");
    expect(host.lastTurn(info.id)?.retrying).toBe(true);
    expect(failedCalls).toEqual([]);
    expect(await host.say(info.id, "too-early")).toBe(false);

    // Wait past autoRetryStartMs (200ms): start timer fires and settles once!
    await until(() => failedCalls.length === 1, 1000);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(failedCalls).toEqual([info.id]);
    expect(liveSnapshot(host, Date.now()).ended.some((e) => e.id === info.id)).toBe(true);
    host.write(info.id, "\x15setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    expect(await host.say(info.id, "after-timeout")).toBe(true);

    // 2. If autoRetryStartMs expires WHILE the sub-agent PermissionRequest is STILL waiting, opts.failed must still fire once!
    host.write(info.id, "\x15setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("UserPromptSubmit", { prompt: "reset" });
    await hook("Stop", { last_assistant_message: "ok" });
    await hook("UserPromptSubmit", { prompt: "m2" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => retries() === 2);
    await hook("PreToolUse", { agent_id: "bg2", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "pwd" }, tool_use_id: "b2" });
    const ask2 = hook("PermissionRequest", { agent_id: "bg2", tool_name: "Bash", tool_input: { command: "pwd" } });
    await until(() => now().permissions.length === 1);
    expect(now().status).toBe("waiting");
    await until(() => failedCalls.length === 2, 1000);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    host.decide(info.id, now().permissions[0]!.id, "allow");
    await ask2;
    await hook("SubagentStop", { agent_id: "bg2", agent_type: "Explore" });
    expect(now().status).toBe("idle");
    expect(failedCalls).toEqual([info.id, info.id]);
  });

  it("suppresses duplicate 503/empty/unknown StopFailure while main is idle and a background sub-agent PermissionRequest is waiting, while explicit 400 still cancels (review #2877)", async () => {
    const failedCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 90,
      autoRetryStartMs: 250,
      failed: (id) => failedCalls.push(id),
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const now = () => host.get(info.id)!;
    const retries = () => (outText(events).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // 1. pending + unanswered sub-agent PermissionRequest -> duplicate 503, empty, bare unknown must keep card=1,
    //    lastTurn identical (including `at`), and failed=0; answering sub-agent then lets retry fire cleanly.
    await hook("UserPromptSubmit", { prompt: "p1" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    const pendingTurn = host.lastTurn(info.id);
    expect(pendingTurn?.retrying).toBe(true);
    await hook("PreToolUse", { agent_id: "bg1", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "ls" }, tool_use_id: "b1" });
    const ask1 = hook("PermissionRequest", { agent_id: "bg1", tool_name: "Bash", tool_input: { command: "ls" } });
    await until(() => now().permissions.length === 1);
    await sleep(20);
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await hook("StopFailure", {});
    await hook("StopFailure", { error: "unknown" });
    expect(now().permissions).toHaveLength(1);
    expect(now().status).toBe("waiting");
    expect(host.lastTurn(info.id)).toEqual(pendingTurn);
    expect(failedCalls).toEqual([]);
    host.decide(info.id, now().permissions[0]!.id, "allow");
    await ask1;
    await hook("SubagentStop", { agent_id: "bg1", agent_type: "Explore" });
    await until(() => retries() === 1);

    // 2. awaiting-start + unanswered sub-agent PermissionRequest -> duplicate 503, empty, bare unknown must keep
    //    card=1, lastTurn identical, and failed=0; explicit 400 still cancels retry once while keeping sub card open.
    const awaitingTurn = host.lastTurn(info.id);
    expect(awaitingTurn?.retrying).toBe(true);
    await hook("PreToolUse", { agent_id: "bg2", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "pwd" }, tool_use_id: "b2" });
    const ask2 = hook("PermissionRequest", { agent_id: "bg2", tool_name: "Bash", tool_input: { command: "pwd" } });
    await until(() => now().permissions.length === 1);
    await sleep(20);
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await hook("StopFailure", {});
    await hook("StopFailure", { error: "unknown" });
    expect(now().permissions).toHaveLength(1);
    expect(now().status).toBe("waiting");
    expect(host.lastTurn(info.id)).toEqual(awaitingTurn);
    expect(failedCalls).toEqual([]);

    // Explicit 400 cancels the awaiting-start retry once, updates lastTurn, and preserves bg2's unanswered card.
    await hook("StopFailure", { error: "unknown", last_assistant_message: "API Error: 400 Bad Request" });
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(host.lastTurn(info.id)?.line).toContain("400 Bad Request");
    expect(failedCalls).toEqual([info.id]);
    expect(now().permissions).toHaveLength(1);
    expect(now().status).toBe("waiting");
    host.decide(info.id, now().permissions[0]!.id, "allow");
    await ask2;
    await hook("SubagentStop", { agent_id: "bg2", agent_type: "Explore" });
    expect(now().status).toBe("idle");
    expect(failedCalls).toEqual([info.id]);
  });

  it("keeps sub-agent waits and awaiting-start retry intact when main sends Notification(idle_prompt) (review #2879)", async () => {
    const failedCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 80,
      autoRetryStartMs: 200,
      failed: (id) => failedCalls.push(id),
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const now = () => host.get(info.id)!;
    const retries = () => (outText(events).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // 1. Main 503 (pending) -> Sub PreToolUse + Notification(permission_prompt) -> Main Notification(idle_prompt):
    //    must stay waiting and cancel the pending auto-retry at timer fire (0 retries, failed=1).
    await hook("UserPromptSubmit", { prompt: "m1" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await hook("PreToolUse", { agent_id: "bg1", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "ls" }, tool_use_id: "b1" });
    await hook("Notification", { agent_id: "bg1", notification_type: "permission_prompt" });
    await hook("Notification", { notification_type: "idle_prompt" });
    expect(now().status).toBe("waiting");
    await sleep(160);
    expect(retries()).toBe(0);
    expect(failedCalls).toEqual([info.id]);
    await hook("SubagentStop", { agent_id: "bg1", agent_type: "Explore" });
    expect(now().status).toBe("idle");

    // 2. Main 503 -> auto-retry sent (awaiting-start) -> Sub PreToolUse + PermissionRequest -> Main Notification(idle_prompt)
    //    -> answer sub request & SubagentStop: must NOT claim awaiting-start; host.say stays false until start timeout,
    //    then timeout settles failed once and clears retrying.
    host.write(info.id, "\x15setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("UserPromptSubmit", { prompt: "reset" });
    await hook("Stop", { last_assistant_message: "ok" });
    await hook("UserPromptSubmit", { prompt: "m2" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => retries() === 1);
    await hook("PreToolUse", { agent_id: "bg2", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "pwd" }, tool_use_id: "b2" });
    const ask2 = hook("PermissionRequest", { agent_id: "bg2", tool_name: "Bash", tool_input: { command: "pwd" } });
    await until(() => now().permissions.length === 1);
    await hook("Notification", { notification_type: "idle_prompt" });
    expect(now().status).toBe("waiting");
    host.decide(info.id, now().permissions[0]!.id, "allow");
    await ask2;
    await hook("PostToolUse", { agent_id: "bg2", tool_name: "Bash", tool_input: { command: "pwd" }, tool_use_id: "b2" });
    await hook("SubagentStop", { agent_id: "bg2", agent_type: "Explore" });
    // Still awaiting-start before 200ms: host.say MUST be false!
    expect(now().status).toBe("idle");
    expect(host.lastTurn(info.id)?.retrying).toBe(true);
    expect(await host.say(info.id, "too-early")).toBe(false);
    // Past 200ms start timeout: failed fires once, retrying clears!
    await until(() => failedCalls.length === 2, 1000);
    expect(host.lastTurn(info.id)?.retrying).toBeUndefined();
    expect(failedCalls).toEqual([info.id, info.id]);
    host.write(info.id, "\x15setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    expect(await host.say(info.id, "after-timeout")).toBe(true);
  });

  it("keeps waiting sub-agent cards across retry UserPromptSubmit and suppresses auto-retry when StopFailure(503) arrives with a waiting sub-agent (review #2882, #2883)", async () => {
    const failedCalls: string[] = [];
    const promptedCalls: string[] = [];
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      choiceLookMs: 20,
      autoRetryDelayMs: 60,
      autoRetryStartMs: 250,
      failed: (id) => failedCalls.push(id),
      prompted: (_id, prompt) => { promptedCalls.push(prompt); return null; },
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = hookTokenOf(host, info.id);
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const now = () => host.get(info.id)!;
    const retries = () => (outText(events).match(new RegExp(`got: ${AUTO_RETRY_TEXT}`, "g")) ?? []).length;

    // 1. Main 503 -> awaiting-start -> sub PreToolUse + PermissionRequest -> main UserPromptSubmit("继续"):
    //    sub card MUST stay pending (decide returns true), status stays waiting until answered, then working;
    //    auto-retry prompt is still claimed so prompted() does not treat it as user speech (#2882).
    await hook("UserPromptSubmit", { prompt: "m1" });
    expect(promptedCalls).toEqual(["m1"]);
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    await until(() => retries() === 1);
    await hook("PreToolUse", { agent_id: "bg1", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "ls" }, tool_use_id: "b1" });
    const ask1 = hook("PermissionRequest", { agent_id: "bg1", tool_name: "Bash", tool_input: { command: "ls" } });
    await until(() => now().permissions.length === 1);
    const card1 = now().permissions[0]!.id;
    await hook("UserPromptSubmit", { prompt: AUTO_RETRY_TEXT });
    expect(promptedCalls).toEqual(["m1"]);
    expect(now().status).toBe("waiting");
    expect(now().permissions.map((p) => p.id)).toEqual([card1]);
    expect(host.decide(info.id, card1, "allow")).toBe(true);
    await ask1;
    expect(now().status).toBe("working");
    await hook("SubagentStop", { agent_id: "bg1", agent_type: "Explore" });
    await hook("Stop", { last_assistant_message: "recovered" });

    // 2. Main working + sub PermissionRequest -> main first StopFailure(503):
    //    sub card MUST stay pending, status stays waiting, and NO auto-retry fires (#2883).
    host.write(info.id, "\x15setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("UserPromptSubmit", { prompt: "m2" });
    await hook("PreToolUse", { agent_id: "bg2", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "pwd" }, tool_use_id: "b2" });
    const ask2 = hook("PermissionRequest", { agent_id: "bg2", tool_name: "Bash", tool_input: { command: "pwd" } });
    await until(() => now().permissions.length === 1);
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(now().status).toBe("waiting");
    expect(now().permissions).toHaveLength(1);
    expect(failedCalls).toEqual([info.id]);
    await sleep(140);
    expect(retries()).toBe(1);
    expect(host.decide(info.id, now().permissions[0]!.id, "allow")).toBe(true);
    await ask2;
    await hook("SubagentStop", { agent_id: "bg2", agent_type: "Explore" });
    expect(now().status).toBe("idle");

    // 3. Main working + sub Notification(permission_prompt) -> main first StopFailure(503):
    //    sub prompt wait MUST stay active, status stays waiting, and NO auto-retry fires (#2883).
    await hook("UserPromptSubmit", { prompt: "m3" });
    await hook("Stop", { last_assistant_message: "reset" });
    await hook("UserPromptSubmit", { prompt: "m4" });
    await hook("PreToolUse", { agent_id: "bg3", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "id" }, tool_use_id: "b3" });
    await hook("Notification", { agent_id: "bg3", notification_type: "permission_prompt" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(now().status).toBe("waiting");
    expect(failedCalls).toEqual([info.id, info.id]);
    await sleep(140);
    expect(retries()).toBe(1);
    await hook("PostToolUse", { agent_id: "bg3", tool_name: "Bash", tool_input: { command: "id" }, tool_use_id: "b3" });
    await hook("SubagentStop", { agent_id: "bg3", agent_type: "Explore" });
    expect(now().status).toBe("idle");
  });
});

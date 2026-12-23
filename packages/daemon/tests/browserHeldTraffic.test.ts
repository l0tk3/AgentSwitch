/** Public-API network/console log store and hold guard (src/browser/heldTraffic.ts, #1368 step 3):
 *  - Collects requests, responses, failures, console messages, and page errors strictly from public `Page` events.
 *  - Bounds storage to `TAB_REQUESTS` (100) and `TAB_EVENTS` (200), resetting requests on main-frame navigation.
 *  - Drops everything occurring during a human hold or within `HOLD_GRACE_MS` after hand-back.
 *  - Calls public `clearConsoleMessages()` and `clearPageErrors()` and fires `onHandBack` once grace expires.
 *  - Answers `browser_network_requests`, `browser_network_request`, and `browser_console_messages` directly. */

import { EventEmitter } from "node:events";
import { describe, expect, it, vi } from "vitest";
import { HeldTraffic, type TrafficHost } from "../src/browser/heldTraffic.js";
import type { HostEvent } from "../src/browser/host.js";
import { TAB_EVENTS, TAB_REQUESTS } from "../src/browser/tabLimits.js";
import type { TabInfo, TabOwner } from "../src/browser/types.js";

const CODEX: TabOwner = { kind: "terminal", id: "t1", label: "codex · AgentSwitch" };
const SECRET = "hunter2-typed-by-hand";
const GRACE = 60;

function makeRequest(url: string, startTime: number, opts: { body?: string | null; resourceType?: string; headers?: Record<string, string> } = {}) {
  return {
    url: () => url,
    method: () => (opts.body ? "POST" : "GET"),
    postData: () => opts.body ?? null,
    resourceType: () => opts.resourceType ?? "fetch",
    headers: () => opts.headers ?? { accept: "*/*" },
    timing: () => ({ startTime }),
    failure: () => null as { errorText?: string } | null,
  };
}

function makeResponse(req: ReturnType<typeof makeRequest>, status = 200, statusText = "OK", body = "ok-body", headers: Record<string, string> = { "content-type": "text/plain" }) {
  return {
    request: () => req,
    status: () => status,
    statusText: () => statusText,
    headers: () => headers,
    text: async () => body,
  };
}

function makeConsole(text: string, at: number, type = "log") {
  return { type: () => type, text: () => text, timestamp: () => at, location: () => ({ url: "https://login.example/", lineNumber: 7 }) };
}

class FakePwPage extends EventEmitter {
  readonly main = { id: "main" };
  clearedConsole = 0;
  clearedErrors = 0;
  mainFrame() { return this.main; }
  async clearConsoleMessages() { this.clearedConsole += 1; }
  async clearPageErrors() { this.clearedErrors += 1; }
  send(req: ReturnType<typeof makeRequest>, res?: ReturnType<typeof makeResponse>) {
    this.emit("request", req);
    if (res) this.emit("response", res);
  }
  log(msg: ReturnType<typeof makeConsole>) { this.emit("console", msg); }
  pageError(err: Error) { this.emit("pageerror", err); }
  navigate(frame: unknown = this.main) { this.emit("framenavigated", frame); }
}

function setup() {
  const clock = { now: 1_000_000 };
  const page = new FakePwPage();
  const watchers: ((ev: HostEvent) => void)[] = [];
  const info = { id: "tab1", owner: CODEX } as TabInfo;
  const host: TrafficHost = {
    list: () => [info],
    watch: (l) => { watchers.push(l); return () => undefined; },
    page: () => ({ playwright: () => page }) as unknown as ReturnType<TrafficHost["page"]>,
  };
  const traffic = new HeldTraffic(host, { graceMs: GRACE, now: () => clock.now, log: () => undefined });
  const announce = (ev: HostEvent) => { for (const w of watchers) w(ev); };
  const at = (ms: number) => (clock.now += ms);
  return {
    page, traffic, at,
    take: () => announce({ type: "held", id: "tab1", heldBy: "phone-1" }),
    handBack: () => announce({ type: "held", id: "tab1", heldBy: null }),
    close: () => announce({ type: "closed", id: "tab1" }),
  };
}

describe("public-API HeldTraffic log store", () => {
  it("drops requests, console messages, and page errors during a hold and grace, clears page buffers, and fires onHandBack", async () => {
    const { page, traffic, at, take, handBack } = setup();
    const handBacks = vi.fn();
    traffic.onHandBack(handBacks);

    const r1 = makeRequest("https://login.example/start", at(1));
    page.send(r1, makeResponse(r1, 200, "OK", "hello-start"));
    page.log(makeConsole("agent was here", at(1), "log"));

    at(10);
    take();
    const rHeld = makeRequest("https://login.example/session", at(5_000), { body: `user=me&password=${SECRET}` });
    page.send(rHeld, makeResponse(rHeld, 200, "OK", `token=${SECRET}`));
    page.log(makeConsole(`typed ${SECRET}`, at(1), "error"));
    page.pageError(new Error(`page error with ${SECRET}`));

    at(1_000);
    handBack();
    const rLate = makeRequest("https://login.example/late", at(GRACE - 10), { body: `password=${SECRET}` });
    page.send(rLate, makeResponse(rLate, 200));

    expect(traffic.everHeld(page)).toBe(true);
    await traffic.settled(page);
    expect(page.clearedConsole).toBe(1);
    expect(page.clearedErrors).toBe(1);
    expect(handBacks).toHaveBeenCalledWith("tab1");

    at(GRACE);
    const r2 = makeRequest("https://login.example/next", at(1));
    page.send(r2, makeResponse(r2, 201, "Created", "after-hold"));
    page.log(makeConsole("agent again", at(1), "warning"));

    const reqList = await traffic.query("browser_network_requests", "tab1", { static: false });
    expect(reqList).toContain("https://login.example/start");
    expect(reqList).toContain("https://login.example/next");
    expect(reqList).not.toContain(SECRET);
    expect(reqList).not.toContain("/session");
    expect(reqList).not.toContain("/late");

    const reqDetail = await traffic.query("browser_network_request", "tab1", { index: 2, part: "response-body" });
    expect(reqDetail).toBe("after-hold");

    const consoleOut = await traffic.query("browser_console_messages", "tab1", { level: "debug", all: true });
    expect(consoleOut).toContain("agent was here");
    expect(consoleOut).toContain("agent again");
    expect(consoleOut).not.toContain(SECRET);
  });

  it("caps requests and console messages at TAB_REQUESTS and TAB_EVENTS, filters static/regex/level, and resets on navigation", async () => {
    const { page, traffic, at } = setup();
    for (let i = 0; i < TAB_REQUESTS + 50; i++) {
      const r = makeRequest(`https://app.example/api/${i}`, at(1), { resourceType: i === TAB_REQUESTS + 49 ? "image" : "fetch" });
      page.send(r, makeResponse(r, 200));
    }
    for (let i = 0; i < TAB_EVENTS + 40; i++) {
      page.log(makeConsole(`msg-${i}`, at(1), i % 2 === 0 ? "debug" : "error"));
    }

    const withStatic = (await traffic.query("browser_network_requests", "tab1", { static: true }))!.split("\n");
    expect(withStatic).toHaveLength(TAB_REQUESTS);
    expect(withStatic[0]).toContain(`/api/${50}`);
    expect(withStatic.at(-1)).toContain(`/api/${TAB_REQUESTS + 49}`);

    const noStatic = await traffic.query("browser_network_requests", "tab1", { static: false });
    expect(noStatic).not.toContain(`/api/${TAB_REQUESTS + 49}`);
    const filtered = await traffic.query("browser_network_requests", "tab1", { static: true, filter: "/api/14[0-9]$" });
    expect(filtered!.split("\n")).toHaveLength(10);

    const allDebug = (await traffic.query("browser_console_messages", "tab1", { level: "debug", all: true }))!.split("\n");
    expect(allDebug).toHaveLength(TAB_EVENTS);
    const errorsOnly = (await traffic.query("browser_console_messages", "tab1", { level: "error", all: true }))!.split("\n");
    expect(errorsOnly).toHaveLength(TAB_EVENTS / 2);

    // Subframe navigation does NOT reset requests; main-frame navigation does.
    page.navigate({ id: "subframe" });
    expect((await traffic.query("browser_network_requests", "tab1", { static: true }))!.split("\n")).toHaveLength(TAB_REQUESTS);
    page.navigate(page.main);
    expect(await traffic.query("browser_network_requests", "tab1", { static: true })).toBe("No matching network requests.");
    expect(await traffic.query("browser_console_messages", "tab1", { level: "debug", all: false })).toBe("No matching console messages.");
    expect((await traffic.query("browser_console_messages", "tab1", { level: "debug", all: true }))!.split("\n")).toHaveLength(TAB_EVENTS);
  });
});

/** Contract tests against the real installed playwright-core / Playwright MCP bundle (#1368 step 3, proposal.md):
 *  verifies sustained continuous output + idle MCP recycle, navigation reset, downloads, before/during/after human hold,
 *  and transparent reconnect after idle or hand-back — using only public Playwright page APIs. */

import { EventEmitter } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { playwrightEngine, type AgentContextHost } from "../src/browser/agentMcp.js";
import type { JsonRpcMessage } from "../src/browser/agents.js";
import { HeldTraffic } from "../src/browser/heldTraffic.js";
import type { HostEvent } from "../src/browser/host.js";
import { TAB_EVENTS, TAB_REQUESTS } from "../src/browser/tabLimits.js";
import type { TabOwner } from "../src/browser/types.js";

const CODEX: TabOwner = { kind: "terminal", id: "t-contract", label: "codex · contract" };
const SECRET = "super-secret-hold-password";
const dirs: string[] = [];

afterEach(() => {
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

function makeReq(url: string, at: number, body: string | null = null) {
  return {
    url: () => url,
    method: () => (body ? "POST" : "GET"),
    postData: () => body,
    resourceType: () => "fetch",
    headers: () => ({ accept: "*/*" }),
    timing: () => ({ startTime: at }),
    existingResponse: () => null,
    failure: () => null,
    isNavigationRequest: () => false,
  };
}

function makeRes(req: ReturnType<typeof makeReq>, status = 200, body = "ok") {
  return { request: () => req, status: () => status, statusText: "OK", statusTextFn: () => "OK", headers: () => ({ "content-type": "text/plain" }), text: async () => body };
}

function makeConsole(text: string, at: number, type = "log") {
  return { type: () => type, text: () => text, timestamp: () => at, location: () => ({ url: "https://example.test/", lineNumber: 1 }), args: () => [] };
}

class ContractPage extends EventEmitter {
  readonly main = { id: "main" };
  clearedConsole = 0;
  clearedErrors = 0;
  url() { return "https://example.test/"; }
  async title() { return "Contract"; }
  mainFrame() { return this.main; }
  async requests() { return []; }
  async consoleMessages() { return []; }
  async pageErrors() { return []; }
  async clearConsoleMessages() { this.clearedConsole += 1; }
  async clearPageErrors() { this.clearedErrors += 1; }
  async addInitScript() { /* public API */ }
  async evaluate() { return null; }
  send(req: ReturnType<typeof makeReq>, body = "ok") {
    this.emit("request", req);
    const res = makeRes(req, 200, body);
    this.emit("response", { request: res.request, status: res.status, statusText: () => "OK", headers: res.headers, text: res.text });
  }
  log(text: string, at: number, type = "log") { this.emit("console", makeConsole(text, at, type)); }
  err(msg: string) { this.emit("pageerror", new Error(msg)); }
  nav() { this.emit("framenavigated", this.main); }
}

function makeHost(page: ContractPage) {
  const watchers = new Set<(ev: HostEvent) => void>();
  const tabs = [{ id: "tab-1", owner: CODEX }];
  const host: AgentContextHost = {
    tabsOf: (owner) => (owner.kind === CODEX.kind && owner.id === CODEX.id ? tabs : []),
    watch: (l) => { watchers.add(l); return () => { watchers.delete(l); }; },
    page: (id) => (id === "tab-1" ? { playwright: () => page } : null),
    open: async () => ({ id: "tab-1" }),
    close: async () => undefined,
    list: () => tabs,
  };
  const emit = (ev: HostEvent) => { for (const w of watchers) w(ev); };
  return { host, emit };
}

describe("playwright-core public-API contract (#1368 step 3)", () => {
  it("bounds sustained output, resets on navigation, isolates hold traffic, and recycles/reopens real Playwright MCP on idle and hand-back", async () => {
    const outDir = mkdtempSync(join(tmpdir(), "agentswitch-contract-"));
    dirs.push(outDir);
    const page = new ContractPage();
    const { host, emit } = makeHost(page);
    let now = 2_000_000;
    const traffic = new HeldTraffic(host, { graceMs: 40, now: () => now, log: () => undefined });
    const lifecycle: string[] = [];
    const engine = playwrightEngine(host, () => undefined, traffic, { idleMs: 80, onServer: (e) => lifecycle.push(e) });
    const received: JsonRpcMessage[] = [];
    const conn = await engine({ owner: CODEX, outputDir: outDir, send: (m) => received.push(m) });
    try {
      // 1. Handshake with the real Playwright MCP server.
      conn.receive({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "contract", version: "1" } } });
      await vi.waitFor(() => expect(received.find((m) => m.id === 1)).toBeDefined(), { timeout: 10_000 });
      conn.receive({ jsonrpc: "2.0", method: "notifications/initialized" });
      conn.receive({ jsonrpc: "2.0", id: 2, method: "tools/list" });
      await vi.waitFor(() => expect(received.find((m) => m.id === 2)).toBeDefined(), { timeout: 10_000 });
      const toolNames = ((received.find((m) => m.id === 2)!.result as { tools: { name: string }[] }).tools).map((t) => t.name);
      expect(toolNames).toContain("browser_network_requests");
      expect(toolNames).toContain("browser_console_messages");

      // 2. Sustained continuous output stays bounded & idle timeout recycles inner Playwright MCP server.
      for (let i = 0; i < 600; i++) {
        now += 1;
        page.send(makeReq(`https://example.test/tick/${i}`, now));
        page.log(`tick ${i}`, now);
      }
      expect((await conn.logs!("browser_network_requests", "tab-1", { static: true }))!.split("\n")).toHaveLength(TAB_REQUESTS);
      expect((await conn.logs!("browser_console_messages", "tab-1", { level: "debug", all: true }))!.split("\n")).toHaveLength(TAB_EVENTS);
      // Download event on page does not break public listeners or MCP connection.
      page.emit("download", { suggestedFilename: () => "report.pdf" });
      await vi.waitFor(() => expect(lifecycle).toEqual(["opened", "recycled"]), { timeout: 5_000 });

      // 3. Reopen transparently after idle recycle (no duplicate initialize response sent to client).
      conn.receive({ jsonrpc: "2.0", id: 3, method: "tools/list" });
      await vi.waitFor(() => expect(received.find((m) => m.id === 3)).toBeDefined(), { timeout: 10_000 });
      expect(received.filter((m) => m.id === 1)).toHaveLength(1);
      expect(lifecycle).toEqual(["opened", "recycled", "opened"]);

      // 4. Navigation reset clears per-navigation requests and advances console nav boundary.
      page.nav();
      expect(await conn.logs!("browser_network_requests", "tab-1", { static: true })).toBe("No matching network requests.");
      expect(await conn.logs!("browser_console_messages", "tab-1", { level: "debug", all: false })).toBe("No matching console messages.");

      // 5. Before / during / after human hold: zero leaked secrets, public clears called, MCP server recycled on hand-back.
      now += 10;
      page.send(makeReq("https://example.test/before", now), "before-ok");
      page.log("before-hold", now);

      now += 10;
      emit({ type: "held", id: "tab-1", heldBy: "phone-1" });
      now += 20;
      page.send(makeReq("https://example.test/login", now, `password=${SECRET}`), `token=${SECRET}`);
      page.log(`secret=${SECRET}`, now, "error");
      page.err(`boom ${SECRET}`);

      now += 20;
      emit({ type: "held", id: "tab-1", heldBy: null });
      now += 10;
      page.send(makeReq("https://example.test/during-grace", now, `password=${SECRET}`));

      await conn.settle!();
      expect(page.clearedConsole).toBe(1);
      expect(page.clearedErrors).toBe(1);
      await vi.waitFor(() => expect(lifecycle.filter((e) => e === "recycled").length).toBeGreaterThanOrEqual(2), { timeout: 5_000 });

      now += 100;
      page.send(makeReq("https://example.test/after", now), "after-ok");
      page.log("after-hold", now);

      const reqs = await conn.logs!("browser_network_requests", "tab-1", { static: true });
      expect(reqs).toContain("/before");
      expect(reqs).toContain("/after");
      expect(reqs).not.toContain("/login");
      expect(reqs).not.toContain("/during-grace");
      expect(reqs).not.toContain(SECRET);

      const detail = await conn.logs!("browser_network_request", "tab-1", { index: 2, part: "response-body" });
      expect(detail).toBe("after-ok");

      const logs = await conn.logs!("browser_console_messages", "tab-1", { level: "debug", all: false });
      expect(logs).toContain("before-hold");
      expect(logs).toContain("after-hold");
      expect(logs).not.toContain(SECRET);

      // 6. After hand-back recycle, a fresh MCP call still works seamlessly.
      conn.receive({ jsonrpc: "2.0", id: 4, method: "tools/list" });
      await vi.waitFor(() => expect(received.find((m) => m.id === 4)).toBeDefined(), { timeout: 10_000 });
    } finally {
      await conn.close();
    }
  }, 30_000);
});

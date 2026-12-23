/** Public-API limits and handle cleanup for agent tabs (src/browser/tabLimits.ts, #1368 step 3): no private Playwright
 *  MCP fields are touched. Bounded request/console retention lives in HeldTraffic via public page events, idle MCP
 *  connections are recycled, and console argument handles are disposed as they arrive via `page.on("console")`. */

import { EventEmitter } from "node:events";
import { describe, expect, it } from "vitest";
import { IDLE_RECYCLE_MS, TAB_EVENTS, TAB_REQUESTS, releaseConsoleArgs } from "../src/browser/tabLimits.js";

describe("tabLimits constants", () => {
  it("exports positive request, event, and idle recycle bounds", () => {
    expect(TAB_REQUESTS).toBe(100);
    expect(TAB_EVENTS).toBe(200);
    expect(IDLE_RECYCLE_MS).toBeGreaterThan(0);
  });
});

describe("an agent page's console messages", () => {
  it("let go of their argument handles as they arrive", async () => {
    const page = new EventEmitter();
    releaseConsoleArgs(page);
    const disposed: string[] = [];
    const handle = (name: string) => ({ dispose: async () => { disposed.push(name); } });
    page.emit("console", { args: () => [handle("a"), handle("b")] });
    page.emit("console", { args: () => [] });
    page.emit("console", {});   // a message without arguments to give
    const failing = { dispose: async () => { throw new Error("target closed"); } };
    page.emit("console", { args: () => [failing, handle("c")] });
    await new Promise((r) => setTimeout(r, 0));
    expect(disposed).toEqual(["a", "b", "c"]);
    releaseConsoleArgs({});   // not a page that tells its console: nothing to do
  });
});

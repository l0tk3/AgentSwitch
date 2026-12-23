/** The browser's own process (docs/browser-v0.md §10 浏览器进程), started by the service (process.ts), never by hand:
 *
 *    browser   the service's browsers (Camoufox, Chrome) and the agents' Playwright MCP (serve.ts)
 *    check     one engine self-check (engine/selfCheck.ts), asked by an engine update (check.ts)
 *
 *  Playwright is loaded here and nowhere in the service. When the service goes (its channel closes), what runs here is
 *  closed and the process ends. */

import { handleWorkerRejection, playwrightEngine } from "../agentMcp.js";
import { camoufoxDriver } from "../camoufoxDriver.js";
import type { BrowserDriver } from "../driver.js";
import { engineSelfCheck } from "../engine/selfCheck.js";
import { EngineStore } from "../engine/store.js";
import type { Candidate } from "../engine/update.js";
import { playwrightDriver } from "../playwrightDriver.js";
import { Peer, type Channel, type Wire } from "./peer.js";
import { copyOf, type DriverSpec } from "./protocol.js";
import { serveBrowser } from "./serve.js";

/** How long what runs here is given to close once the service has gone. */
const LEAVE_MS = 10_000;

const log = (line: string): void => console.error(line);

function parentChannel(): Channel {
  const send = process.send?.bind(process);
  if (!send) throw new Error("the browser's process is started by the service");
  return {
    send(message: Wire): void { send(message, undefined, undefined, (err: Error | null) => { if (err && process.connected) log(`browser process: a message not sent: ${err.message}`); }); },
    onMessage(listener: (message: Wire) => void): void { process.on("message", (message) => listener(message as Wire)); },
    onClose(listener: () => void): void { process.once("disconnect", listener); },
    async close(): Promise<void> { if (process.connected) process.disconnect(); },
  };
}

/** The driver a spec asks for, with the Playwright it names. */
function driverFor(spec: DriverSpec): BrowserDriver {
  const copy = copyOf(spec.playwright);
  if (!copy) throw new Error("the Playwright to start the browser with does not load");
  if (spec.kind === "camoufox") {
    return camoufoxDriver({ executable: spec.executable, playwright: copy, headless: spec.headless, log,
      ...(spec.config ? { config: spec.config } : {}), ...(spec.proxy ? { proxy: spec.proxy } : {}) });
  }
  const proxy = spec.proxy;
  return playwrightDriver({ playwright: () => copy, log, ...(proxy ? { proxy: async () => proxy } : {}), ...(spec.window !== undefined ? { window: spec.window } : {}) });
}

/** One self-check of an update's pair; `abort`, or the service going, cancels it. */
function serveCheck(peer: Peer): void {
  const controller = new AbortController();
  peer.on("abort", () => controller.abort());
  peer.onClose(() => controller.abort());
  peer.handle("check", (root: string, platform: string, candidate: Candidate) => engineSelfCheck(new EngineStore(root), platform)(candidate, controller.signal));
}

const peer = new Peer(parentChannel(), log);
const leave = (): void => { setTimeout(() => process.exit(0), LEAVE_MS); };
if (process.argv[2] === "check") {
  serveCheck(peer);
  peer.onClose(leave);
} else {
  process.on("unhandledRejection", (reason) => handleWorkerRejection(reason, log, () => process.exit(1)));
  const served = serveBrowser(peer, { driver: driverFor, engine: (tabs) => playwrightEngine(tabs, log), log });
  peer.onClose(() => { leave(); void served.stop().finally(() => process.exit(0)); });
}

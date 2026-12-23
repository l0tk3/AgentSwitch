/** The shared browser as the daemon builds it (docs/browser-v0.md §2): the `main` profile under
 *  `$AGENTSWITCH_HOME/browser-profiles` (read-denied to the executors, protected.ts), password manager and autofill off
 *  as in the session slots, a Chrome left on the profile by an earlier run stopped before each launch, the audit, the
 *  agents' sessions and Playwright MCP's files under `$AGENTSWITCH_HOME/browser` (read-denied to the executors too), the
 *  gate's fill for people, and the local servers without AgentSwitch's own. */

import { exitLookup, exitProbe } from "./exit.js";
import { BrowserIdentity } from "./identity.js";
import { WINDOW_HOLDER } from "./types.js";
import { camoufoxDriver, type CamoufoxDriverOptions } from "./camoufoxDriver.js";
import type { EngineKit } from "./engine/kit.js";
import { bundledPlaywright } from "./engine/loader.js";
import { Forwarder } from "./forwarder.js";
import { mkdirSync, readdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import { closeBrowsersOf, disablePasswordManager } from "../core/browserSlots.js";
import { BROWSER_PROFILES_DIR, BROWSER_STATE_DIR, canonicalPath, type ProtectedPaths } from "../core/protected.js";
import { playwrightEngine } from "./agentMcp.js";
import { BrowserAgents, type AgentEngine } from "./agents.js";
import { BrowserAudit } from "./audit.js";
import type { BrowserDriver } from "./driver.js";
import type { FillResolver } from "./fill.js";
import { BrowserHost, LaunchProblem } from "./host.js";
import { listLocalServers, type LocalServer, type Run } from "./servers.js";
import { forkBrowserProcess } from "./worker/process.js";
import { copyRef } from "./worker/protocol.js";
import { BrowserWorker } from "./worker/remote.js";

/** The persistent profile people and the terminals' agents share (browser-v0 §4.3). */
export const MAIN_PROFILE = "main";

/** How long a browser is given to close in order (the agents' connections, the tabs, the browser) when the service
 *  stops it; then its process is given `LATE_STOP_MS` to close what it still has, and is ended (review #1384, #1396). */
const CLOSE_MS = 10_000;
const LATE_STOP_MS = 2_000;

/** What the API serves the browser from (api/browser.ts). */
export type SharedBrowser = {
  readonly host: BrowserHost;
  readonly audit: BrowserAudit;
  /** The agents' sessions and connections (the agent bridge). */
  readonly agents: BrowserAgents;
  /** The gate's answer for a person's Fill Ciphertext; absent without the gate. */
  readonly fill?: FillResolver;
  /** The user's home folder (`~` in paths typed into the address bar). */
  readonly home: string;
  /** The user's local servers now, AgentSwitch's own left out. */
  readonly servers: () => Promise<readonly LocalServer[]>;
  /** Which browser the host starts now (docs/browser-v0.md §7.2 第 2 条): Camoufox once it is installed, else Chrome. */
  readonly engine: () => "camoufox" | "chrome";
  /** Its tabs have windows of their own (Camoufox, not headless). */
  readonly windows: () => boolean;
  /** What it shows can be seen on this Mac as it is — windows of its own (Camoufox's, or a profile's Chrome). */
  readonly visible: () => boolean;
  /** Stops it all, once (again: the same): the agents' connections, the tabs and the browser, for `CLOSE_MS` at most,
   *  then its own process (waited for until it has exited, a browser still starting given up with it), then the
   *  forwarder. About 15 s at the very most. */
  readonly shutdown: () => Promise<void>;
  /** Restarts the browser's worker process cleanly (stopping the current one so the next launch starts a fresh process
   *  loading only the switched Playwright copy; #1368 step 2). Absent when running on an in-process fake driver. */
  readonly recycle?: () => Promise<void>;
  /** The fingerprint Camoufox is started with and the proxy its traffic leaves through (§7.2 第 5 条). */
  readonly identity: BrowserIdentity;
};

export type SharedBrowserOptions = {
  /** `$AGENTSWITCH_HOME`. */
  readonly home: string;
  /** The user's home folder (`~`). */
  readonly userHome: string;
  /** What no tab may open: the executors' table (`defaultProtected`). */
  readonly protected: ProtectedPaths;
  /** The gate's home (`SECRET_GATE_HOME`): its name, like AgentSwitch's home's, is refused anywhere (a copy elsewhere). */
  readonly gateHome?: string;
  readonly ownPorts: () => readonly number[];
  /** Tests: a fake browser (no Chrome, no stale-browser sweep), in this process. */
  readonly driver?: BrowserDriver;
  /** Tests: the browser's own process, where the browser and the agents' Playwright MCP run (docs/browser-v0.md §10);
   *  default: one started when first needed (worker/process.ts). Not with `driver`. */
  readonly worker?: BrowserWorker;
  /** The engine on disk (§7): with a Camoufox installed the host starts it, through a forwarder of its own; without
   *  one, or without a kit, Chrome as before. */
  readonly kit?: EngineKit;
  /** Camoufox without a window (the default; the service on a Mac with its app asks for windows — §7.2 第 1 条). */
  readonly headless?: boolean;
  /** Tests: the agents' MCP engine (default: Playwright MCP in the browser's own process; in this one with `driver`). */
  readonly engine?: AgentEngine;
  /** People's fill through the gate (fill.ts `gateFill`); absent: fill answers that the gate is not there. */
  readonly fill?: FillResolver;
  readonly holdWaitMs?: number;
  /** Tests: how long `shutdown` waits for the browser to close in order. */
  readonly closeMs?: number;
  /** Tests: how `lsof` and `ps` are run. */
  readonly exec?: Run;
  readonly afterExit?: () => void;
  readonly holdIdleMs?: number;
  readonly idleCloseMs?: number;
  /** A browser of a profile's own rather than the shared one (fleet.ts): `name` is its folder beside `main` and its
   *  state's; everything it sends goes through `forwarder` — the profile's, which is not this browser's to stop. */
  readonly own?: { readonly name: string; readonly forwarder: Pick<Forwarder, "start">;
    /** The time zone where the profile's proxy lets traffic out, as last found (null: not known): Camoufox is
     *  started in it, as the shared one is in its own proxy's. */
    readonly zone?: () => string | null;
    /** Called when this browser has started, before its first page (the profile's sign-in, profiles-v0 §3.4). */
    readonly launched?: (host: BrowserHost) => Promise<void> };
};

export function sharedBrowser(opts: SharedBrowserOptions): SharedBrowser {
  const userHome = canonicalPath(opts.userHome);
  // A profile's own browser keeps what it keeps apart from the shared one's: its audit, its fingerprint, its agents.
  const state = opts.own ? join(opts.home, BROWSER_STATE_DIR, "of", opts.own.name) : join(opts.home, BROWSER_STATE_DIR);
  if (opts.own) mkdirSync(state, { recursive: true, mode: 0o700 });
  const audit = new BrowserAudit(join(state, "audit.jsonl"));
  const real = !opts.driver;
  const lookup = real && !opts.own ? exitLookup() : null;
  const identity: BrowserIdentity = new BrowserIdentity({
    file: join(state, "identity.json"), ...(opts.fill && !opts.own ? { resolve: opts.fill } : {}), ...(opts.own?.zone ? { zone: opts.own.zone } : {}),
    ...(lookup ? { probe: () => exitProbe({ forwarder: () => forwarder.start(), url: lookup })() } : {}),
    firefox: () => opts.kit?.store.installed("camoufox")?.version.split(".")[0] ?? opts.kit?.status().playwright.firefox?.split(".")[0] ?? null,
  });
  const shared = opts.own ? null : new Forwarder({ ownPorts: opts.ownPorts, upstream: () => identity.upstream(), log: (line) => console.error(line) });
  const forwarder: Pick<Forwarder, "start"> = opts.own?.forwarder ?? shared!;
  if (!opts.own) void identity.start();
  // The browser and the agents' Playwright MCP run in a process of their own (docs/browser-v0.md §10), started when
  // first needed; a fake browser in the tests runs here.
  const worker = opts.driver ? null : opts.worker ?? new BrowserWorker({ start: () => forkBrowserProcess("browser") });
  // A profile's Chrome goes through the profile's forwarder too (the shared Chrome goes straight, as before), and has
  // a window where the service is asked for windows: a sign-in under the profile is done in it by hand.
  const chosen = worker ? engineDriver({
    ...(opts.kit ? { kit: opts.kit } : {}), identity, forwarder, headless: opts.headless ?? true,
    chrome: worker.driver(async () => ({ kind: "chrome", playwright: copyRef(opts.kit?.playwright() ?? bundledPlaywright()),
      ...(opts.own ? { proxy: await opts.own.forwarder.start(), window: opts.headless === false } : {}) })),
    camoufox: (o: CamoufoxDriverOptions) => worker.driver(async () => ({ kind: "camoufox", playwright: copyRef(o.playwright), executable: o.executable,
      headless: o.headless, ...(o.config ? { config: o.config } : {}), ...(o.proxy ? { proxy: o.proxy } : {}) })),
  }) : null;
  let agentsLate: BrowserAgents | null = null;
  const host: BrowserHost = new BrowserHost({
    driver: opts.driver ?? chosen!,
    filledForAgent: (owner, value, label) => agentsLate?.filledBy(owner, value, label),
    profileDir: join(opts.home, BROWSER_PROFILES_DIR, opts.own?.name ?? MAIN_PROFILE),
    files: { protected: opts.protected, home: userHome, ownFolders: [opts.home, ...(opts.gateHome ? [opts.gateHome] : [])] },
    ownPorts: opts.ownPorts,
    prepareProfile: (dir) => {
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      if (real) closeBrowsersOf(dir);
      disablePasswordManager(dir);
    },
    onIdleRelease: (tab, holder) => audit.record({ tab, action: "release", via: "daemon", detail: { screen: holder, reason: "idle" } }),
    onWindowTake: (tab) => audit.record({ tab, action: "take", via: "daemon", detail: { screen: WINDOW_HOLDER, reason: "input in its window" } }),
    ...(opts.afterExit ? { afterExit: opts.afterExit } : {}),
    ...(opts.own?.launched ? { afterLaunch: () => opts.own!.launched!(host) } : {}),
    ...(opts.holdIdleMs !== undefined ? { holdIdleMs: opts.holdIdleMs } : {}),
    ...(opts.idleCloseMs !== undefined ? { idleCloseMs: opts.idleCloseMs } : {}),
  });
  worker?.attach(host);
  const agents: BrowserAgents = new BrowserAgents({
    host, audit, dir: state, engine: opts.engine ?? worker?.engine ?? playwrightEngine(host),
    ...(opts.fill ? { fill: opts.fill } : {}),
    ...(opts.holdWaitMs !== undefined ? { holdWaitMs: opts.holdWaitMs } : {}),
  });
  agentsLate = agents;
  let closing: Promise<void> | null = null;
  const shutdown = async (): Promise<void> => {
    const closeMs = opts.closeMs ?? CLOSE_MS;
    const failed = (what: string) => (err: unknown): false => {
      console.error(`browser: ${what} did not close in order: ${String((err as Error)?.message ?? err).split("\n")[0]}`);
      return false;
    };
    // The tabs and the browser are closed even when the agents' sessions are not (review #1397).
    const orderly = (async () => {
      const agentsClosed = await agents.shutdown().then(() => true, failed("the agents' sessions"));
      return await host.shutdown().then(() => agentsClosed, failed("the browser"));
    })();
    let timer: NodeJS.Timeout | undefined;
    const late = new Promise<"late">((resolve) => { timer = setTimeout(() => resolve("late"), closeMs); });
    const closed = await Promise.race([orderly, late]);
    clearTimeout(timer);
    // A browser still starting, or a process that does not answer: given up with the process.
    if (closed === "late") console.error(`browser: did not close within ${closeMs / 1000} s; its process is ended`);
    // Closed in order, its process has nothing left to close: either way it is given the same short while.
    await worker?.stop(Math.min(LATE_STOP_MS, closeMs));
    await shared?.stop();
  };
  return {
    host, audit, agents, home: userHome, ...(opts.fill ? { fill: opts.fill } : {}),
    engine: () => chosen?.engine() ?? "chrome",
    windows: () => chosen?.engine() === "camoufox" && opts.headless === false,
    visible: () => opts.headless === false && (chosen?.engine() === "camoufox" || !!opts.own),
    shutdown: () => closing ??= shutdown(),
    ...(worker ? { recycle: () => worker.recycle(Math.min(LATE_STOP_MS, opts.closeMs ?? CLOSE_MS)) } : {}),
    identity,
    servers: () => listLocalServers({ ports: opts.ownPorts(), pid: process.pid, home: userHome }, ...(opts.exec ? [opts.exec] : [])),
  };
}

/** The driver that starts whichever browser there is to start: Camoufox when the engine has one installed — on a
 *  profile of its own beside Chrome's (the two cannot share one), its traffic through the forwarder — else Chrome.
 *  Asked at every launch, so a Camoufox installed while Chrome runs is used from the next start. */
export function engineDriver(opts: { readonly kit?: EngineKit; readonly chrome: BrowserDriver; readonly forwarder: Pick<Forwarder, "start">; readonly headless: boolean; readonly identity?: BrowserIdentity;
  /** The driver for a Camoufox (default: in this process; the service's runs in the browser's own process). */
  readonly camoufox?: (o: CamoufoxDriverOptions) => BrowserDriver }): BrowserDriver & { engine(): "camoufox" | "chrome" } {
  const camoufox = opts.camoufox ?? camoufoxDriver;
  const executable = () => opts.kit?.executable() ?? null;
  return {
    engine: () => executable() ? "camoufox" : "chrome",
    // A switch of the engine being made is waited for, so no browser starts on a copy about to go (review #1145).
    ready: async () => { await opts.kit?.switched(); },
    async launch(launch) {
      // The engine is fetched first when there is none, and looked after from here on (kit.ts `ensure`).
      await opts.kit?.ensure();
      const program = executable();
      if (!program || !opts.kit) return opts.chrome.launch(launch);
      const proxy = await opts.forwarder.start();
      try { return await camoufox({ executable: program, playwright: opts.kit.playwright(), headless: opts.headless, proxy, ...(opts.identity ? { config: opts.identity.launchConfig() } : {}) }).launch({ ...launch, profileDir: `${launch.profileDir}${CAMOUFOX_PROFILE_SUFFIX}` }); }
      catch (err) { throw new LaunchProblem(camoufoxLaunchFailure(err)); }
    },
  };
}

/** Why Camoufox did not start, in the user's words: its program is gone, or it would not run (the first line of what
 *  it said — an engine that no longer matches the Playwright in use says so there). Both end where it can be put right. */
export function camoufoxLaunchFailure(err: unknown): string {
  const text = String((err as Error)?.message ?? err);
  const where = "可在 Browser 页状态栏右端的引擎一栏重新下载。";
  if (/executable doesn't exist|ENOENT|EACCES/i.test(text)) return `未找到 Camoufox 的程序。${where}`;
  return `Camoufox 未能启动：${text.split("\n")[0]!.trim()}。${where}`;
}

/** What profile `key`'s own browser keeps on disk: its Chrome and Camoufox folders (cookies, sign-ins, cache) and its
 *  state (audit, fingerprint, agents' folders). */
function ownBrowserFolders(home: string, key: string): string[] {
  return [join(home, BROWSER_PROFILES_DIR, key), join(home, BROWSER_PROFILES_DIR, `${key}${CAMOUFOX_PROFILE_SUFFIX}`), join(home, BROWSER_STATE_DIR, "of", key)];
}

/** A removed profile's browser goes with it (docs/profiles-v0.md §2 删除): called once that browser has stopped. */
export function removeOwnBrowserFiles(home: string, key: string): void {
  if (!OWN_KEY.test(key)) return;
  for (const dir of ownBrowserFolders(home, key)) { try { rmSync(dir, { recursive: true, force: true }); } catch { /* swept at the next start */ } }
}

/** Browser folders of profiles that are no more (removed before this was done, or while a removal failed): swept at
 *  start. Only `<agent>.<id>` names are looked at — `main`, the slots and everything else stay. Returns the keys. */
export function sweepOwnBrowserFiles(home: string, known: (key: string) => boolean): string[] {
  const keys = new Set<string>();
  for (const [dir, strip] of [[join(home, BROWSER_PROFILES_DIR), true], [join(home, BROWSER_STATE_DIR, "of"), false]] as const) {
    let names: string[] = [];
    try { names = readdirSync(dir, { withFileTypes: true }).filter((d) => d.isDirectory()).map((d) => d.name); } catch { /* none */ }
    for (const name of names) {
      const key = strip && name.endsWith(CAMOUFOX_PROFILE_SUFFIX) ? name.slice(0, -CAMOUFOX_PROFILE_SUFFIX.length) : name;
      if (OWN_KEY.test(key) && !known(key)) keys.add(key);
    }
  }
  for (const key of keys) removeOwnBrowserFiles(home, key);
  return [...keys].sort();
}

/** A profile's key as the folders are named: `<agent>.<id>` (api/profiles.ts `exitKey`). */
const OWN_KEY = /^[a-z][a-z-]*\.[A-Za-z0-9]+$/;

/** Camoufox's profile beside Chrome's `main`: `main-camoufox`. */
export const CAMOUFOX_PROFILE_SUFFIX = "-camoufox";

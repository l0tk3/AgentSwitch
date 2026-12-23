/** Playwright MCP in the daemon, behind the agent bridge (agents.ts; docs/browser-v0.md §2 给 agent). Its library
 *  interface, `createConnection(config, contextGetter)` (what `@playwright/mcp` 0.0.82 exports: playwright-core's
 *  `tools.createConnection`, the same build the host drives Chrome with), runs on an `AgentContext`: a stand-in for the
 *  `BrowserContext` that holds only the agent's own tabs.
 *
 *  Why a stand-in over the shared context rather than a second context seeded from the `main` profile: decision 3 is
 *  that the terminals' agents share the user's logins, and in one context they share everything as it changes (cookies
 *  both ways, local storage, IndexedDB, service workers), with nothing to copy back and forth and no second login state
 *  to drift. What Playwright MCP may see of the context is exactly what this class offers: the agent's pages (its tabs
 *  and their popups), new pages (opened as the agent's tabs through the host), and the `page` event for those alone.
 *  Everything that acts on the whole context (routes, init scripts, cookies, storage, permissions, CDP) throws, so a
 *  newer Playwright MCP that reaches for more fails rather than touches the user's tabs.
 *
 *  Each agent tab's network and console records are collected from public Playwright page events with bounded caps and
 *  hold filtering (heldTraffic.ts), and answered directly by the bridge without patching Playwright MCP's `Tab`. After
 *  an idle window or a human hand-back, the inner Playwright MCP server is closed and transparently reopened on the next
 *  call so Playwright MCP's own `Tab` buffers are released (docs/browser-v0.md §10, #1368 step 3).
 *
 *  Each connection talks MCP over an in-memory transport; its workspace root and output folder are the private folder
 *  agents.ts gives it. Unhandled rejections belong to the browser's own process (worker/main.ts): Playwright's own
 *  (a refused download it tries to save) are logged, anything else exits the worker process rather than touching the
 *  service. */

import { playwrightInUse } from "./engine/loader.js";
import { EventEmitter } from "node:events";
import type { Page } from "playwright-core";
import type { AgentEngine, EngineConnection, JsonRpcMessage } from "./agents.js";
import type { DriverPage } from "./driver.js";
import { HeldTraffic } from "./heldTraffic.js";
import type { HostEvent } from "./host.js";
import { IDLE_RECYCLE_MS, releaseConsoleArgs } from "./tabLimits.js";
import type { MeasuredBox } from "./actionBox.js";
import type { Box, TabOwner } from "./types.js";

/** How long the box of the element a call acts on may take. */
const BOX_TIMEOUT_MS = 500;
/** How long asking a page what kind of document it holds may take. */
const KIND_TIMEOUT_MS = 500;

/** Runs in every document of an agent's tab before the page's own scripts. A document without a `body` — an SVG file
 *  opened as a page — never gets a snapshot: Playwright's (`ariaSnapshotJSONForFrame`) looks for `body,frameset` and
 *  tries again until the call's 30 s are up, so `browser_navigate` and `browser_snapshot` timed out on a page that had
 *  opened fine (2026-10-03, user: 怎么还能超时的？… 但是确实成功打开浏览器了). Such a document is given an empty body to
 *  find (an XHTML element under an SVG root is not drawn); the bridge then says what the page is. As text, not a
 *  function: a function's source carries the helpers of whatever compiled it (tsx's `__name`), which no page has. */
const STAND_IN_BODY = `(() => {
  const ensure = () => {
    const root = document.documentElement;
    if (!root || document.querySelector("body,frameset")) return;
    const body = document.createElementNS("http://www.w3.org/1999/xhtml", "body");
    body.setAttribute("data-agentswitch-stand-in", "");
    root.appendChild(body);
  };
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", ensure, { once: true });
  else ensure();
})();`;
/** The content type of a document that has the stand-in body, else null. */
const BODILESS_TYPE = `document.querySelector("body[data-agentswitch-stand-in]") ? document.contentType : null`;
/** Pages that have the stand-in script (one page may be in several connections' contexts). */
const prepared = new WeakSet<object>();

type McpLocator = {
  boundingBox(options: { timeout: number }): Promise<Box | null>;
  /** Playwright's own; absent on a fake. */
  scrollIntoViewIfNeeded?(options: { timeout: number }): Promise<void>;
  page?(): { evaluate?(expression: string): Promise<unknown> };
};
/** What is read of Playwright MCP's own tab and context objects (public members of `tools.Tab` and its `context`). */
export type McpTab = {
  readonly page: unknown;
  readonly context: McpContext;
  targetLocator(params: { target: string }): Promise<{ readonly locator: McpLocator }>;
};
export type McpContext = { currentTab(): McpTab | undefined; tabs(): readonly McpTab[] };
type McpServer = { connect(transport: MemoryTransport): Promise<void>; close(): Promise<void> };
type McpTools = {
  createConnection(config: object, contextGetter: () => Promise<unknown>): Promise<McpServer>;
  Tab: { forPage(page: unknown): McpTab | undefined };
};

/** What an agent's context needs of the host (BrowserHost; in the browser's own process, its mirror there:
 *  worker/serve.ts `MirroredTabs`). */
export type AgentContextHost = {
  tabsOf(owner: Pick<TabOwner, "kind" | "id">): readonly { readonly id: string }[];
  watch(listener: (ev: HostEvent) => void): () => void;
  page(id: string): Pick<DriverPage, "playwright"> | null;
  open(owner: TabOwner, url: string): Promise<{ readonly id: string }>;
  close(id: string): Promise<void>;
  list(): readonly { readonly id: string; readonly owner: Pick<TabOwner, "kind" | "id"> }[];
};

let tools: { readonly dir: string; readonly tools: McpTools } | null = null;
/** playwright-core's bundle (CommonJS), loaded with the first agent connection — of the copy the browser was started
 *  with (docs/browser-v0.md §7.3: Playwright may be the bundled one or one installed by an engine update). */
function mcpTools(): McpTools {
  const copy = playwrightInUse();
  if (tools?.dir !== copy.dir) tools = { dir: copy.dir, tools: (copy.require("playwright-core/lib/coreBundle") as { tools: McpTools }).tools };
  return tools.tools;
}

const refused = (what: string): Error => new Error(`${what} is not available to agents in AgentSwitch's shared browser`);

/** The `BrowserContext` an agent's Playwright MCP gets: its own tabs only. */
export class AgentContext extends EventEmitter {
  /** The agent's pages by tab id, in the order they opened. */
  private readonly byTab = new Map<string, unknown>();
  /** Playwright MCP's context object of this connection, once it made a tab of one of these pages. */
  private mcp: McpContext | null = null;
  private readonly stopWatching: () => void;
  /** Read by Playwright MCP's responses (is a debugger paused?): never here; nothing else of the real one is offered. */
  readonly debugger = { pausedDetails: (): null => null };

  constructor(private readonly host: AgentContextHost, private readonly owner: Pick<TabOwner, "kind" | "id" | "label">, private readonly tabOf: (page: unknown) => McpTab | undefined,
              private readonly traffic: HeldTraffic | null = null) {
    super();
    for (const tab of host.tabsOf(owner)) this.add(tab.id);
    this.stopWatching = host.watch((ev) => {
      if (ev.type === "opened" && ev.owner.kind === owner.kind && ev.owner.id === owner.id) this.add(ev.id);
      else if (ev.type === "closed") this.byTab.delete(ev.id);
    });
  }

  // ---- what Playwright MCP calls

  browser(): null { return null; }

  pages(): unknown[] { return [...this.byTab.values()]; }

  /** A new tab of the agent's (about:blank), through the host: it shows up in the app under the agent's name. */
  async newPage(): Promise<unknown> {
    const tab = await this.host.open(this.owner as TabOwner, "about:blank");
    const page = this.byTab.get(tab.id);
    if (!page) throw new Error("the new tab closed before it could be used");
    return page;
  }

  /** Playwright MCP's context subscribes right after it made tabs of the pages there are: those tabs are its own, and
   *  are guarded before any call uses them. */
  override on(event: string | symbol, listener: (...args: unknown[]) => void): this {
    super.on(event, listener);
    if (event === "page") for (const page of this.byTab.values()) this.learn(page);
    return this;
  }

  override addListener(event: string | symbol, listener: (...args: unknown[]) => void): this { return this.on(event, listener); }

  /** Closes the agent's own tabs (never another's). */
  async close(): Promise<void> {
    for (const id of [...this.byTab.keys()]) await this.host.close(id).catch(() => undefined);
  }

  async route(): Promise<never> { throw refused("context.route"); }
  async unroute(): Promise<never> { throw refused("context.unroute"); }
  async routeFromHAR(): Promise<never> { throw refused("context.routeFromHAR"); }
  async routeWebSocket(): Promise<never> { throw refused("context.routeWebSocket"); }
  async addInitScript(): Promise<never> { throw refused("context.addInitScript"); }
  async exposeBinding(): Promise<never> { throw refused("context.exposeBinding"); }
  async exposeFunction(): Promise<never> { throw refused("context.exposeFunction"); }
  async cookies(): Promise<never> { throw refused("context.cookies"); }
  async addCookies(): Promise<never> { throw refused("context.addCookies"); }
  async clearCookies(): Promise<never> { throw refused("context.clearCookies"); }
  async storageState(): Promise<never> { throw refused("context.storageState"); }
  async setStorageState(): Promise<never> { throw refused("context.setStorageState"); }
  async grantPermissions(): Promise<never> { throw refused("context.grantPermissions"); }
  async clearPermissions(): Promise<never> { throw refused("context.clearPermissions"); }
  async setGeolocation(): Promise<never> { throw refused("context.setGeolocation"); }
  async setExtraHTTPHeaders(): Promise<never> { throw refused("context.setExtraHTTPHeaders"); }
  async setOffline(): Promise<never> { throw refused("context.setOffline"); }
  async setHTTPCredentials(): Promise<never> { throw refused("context.setHTTPCredentials"); }
  async newCDPSession(): Promise<never> { throw refused("context.newCDPSession"); }

  // ---- what the bridge asks

  /** The tab the agent's next call acts on, or null when it has none. Before Playwright MCP set up its context (a new
   *  connection, before its first call) it has no current tab yet, but will take the first of `pages()`: that one. */
  currentTabId(): string | null {
    if (this.mcp) return this.idOf(this.mcp.currentTab()?.page);
    return this.byTab.keys().next().value ?? null;
  }

  /** The tab at `index` of the agent's own list (in `pages()` order until Playwright MCP has its own). */
  tabIdAt(index: number): string | null {
    if (this.mcp) return this.idOf(this.mcp.tabs()[index]?.page);
    return [...this.byTab.keys()][index] ?? null;
  }

  /** Before a call: the grace after a hand-back has passed (heldTraffic.ts). */
  async settle(): Promise<readonly string[]> {
    if (!this.traffic) return [];
    const traffic = this.traffic;
    await Promise.all([...this.byTab.values()].map((page) => traffic.settled(page)));
    return [];
  }

  /** Where `target` is on the current tab (Playwright MCP's own resolution of a ref or selector), in CSS pixels, and
   *  how far the page is scrolled there. The element is brought into view first, as the call about to act on it will
   *  bring it: measured before that, an element further down the page had its box below the picture, and the frame
   *  stayed there after the click scrolled it up (2026-11-10). */
  async box(target: string): Promise<MeasuredBox | null> {
    const tab = this.mcp?.currentTab();
    if (!tab) return null;
    const { locator } = await tab.targetLocator({ target });
    await locator.scrollIntoViewIfNeeded?.({ timeout: BOX_TIMEOUT_MS }).catch(() => undefined);
    const box = await locator.boundingBox({ timeout: BOX_TIMEOUT_MS });
    if (!box) return null;
    const page = typeof locator.page === "function" ? locator.page() : null;
    const scroll = page && typeof page.evaluate === "function" ? await page.evaluate("[scrollX, scrollY]").then((s) => s as [number, number], () => null) : null;
    return { x: Math.round(box.x), y: Math.round(box.y), width: Math.round(box.width), height: Math.round(box.height),
      ...(scroll ? { scroll: { x: Math.round(Number(scroll[0]) || 0), y: Math.round(Number(scroll[1]) || 0) } } : {}) };
  }

  /** The content type of tab `id`'s document when it has no body of its own (`image/svg+xml`): its snapshot is empty.
   *  Null for an HTML page, an unknown tab, or a page that does not answer in time. */
  async bodiless(id: string): Promise<string | null> {
    const page = this.byTab.get(id) as Page | undefined;
    if (!page) return null;
    if (typeof page.evaluate !== "function") return null;
    const asked = page.evaluate<string | null>(BODILESS_TYPE).catch(() => null);
    return Promise.race([asked, new Promise<null>((resolve) => setTimeout(() => resolve(null), KIND_TIMEOUT_MS))]);
  }

  dispose(): void {
    this.stopWatching();
    this.removeAllListeners();
  }

  private add(id: string): void {
    const page = (this.host.page(id)?.playwright?.() ?? null) as Page | null;
    if (!page || this.byTab.has(id)) return;
    this.byTab.set(id, page);
    if (!prepared.has(page)) {
      prepared.add(page);
      // Every document from now on, and the one it holds already (a stand-in page in the tests takes no scripts).
      try {
        void page.addInitScript?.({ content: STAND_IN_BODY })?.catch(() => undefined);
        void page.evaluate?.(STAND_IN_BODY)?.catch(() => undefined);
      } catch { /* not a page that runs scripts */ }
      releaseConsoleArgs(page);
    }
    // A tab opened now (new, a popup, another connection of the same agent): Playwright MCP's listener makes a tab of
    // it at once, which tells this connection's context object.
    if (this.listenerCount("page") === 0) return;
    this.emit("page", page);
    this.learn(page);
  }

  private learn(page: unknown): void {
    if (this.mcp || this.listenerCount("page") === 0) return;
    this.mcp = this.tabOf(page)?.context ?? null;
  }

  private idOf(page: unknown): string | null {
    if (!page) return null;
    for (const [id, p] of this.byTab) if (p === page) return id;
    return null;
  }
}

/** MCP between the bridge and Playwright MCP's server, in memory (the SDK's Transport shape). */
class MemoryTransport {
  onmessage?: ((message: unknown, extra?: unknown) => void) | undefined;
  onclose?: (() => void) | undefined;
  onerror?: ((error: Error) => void) | undefined;

  constructor(private readonly out: (message: JsonRpcMessage) => void) {}

  async start(): Promise<void> { /* nothing to open */ }
  async send(message: unknown): Promise<void> { this.out(message as JsonRpcMessage); }
  async close(): Promise<void> {
    const closed = this.onclose;
    this.onclose = undefined;
    closed?.();
  }
  deliver(message: JsonRpcMessage): void { this.onmessage?.(message); }
}

// ---- unhandled rejections in the browser's own process (worker/main.ts; #1368 step 2)

type ErrorClass = abstract new (...args: never[]) => Error;
let playwrightError: { readonly dir: string; readonly known: ErrorClass | null } | null = null;
/** Playwright's own error class (what a refused download's `saveAs` rejects with; its stack points at the caller). */
function playwrightErrorClass(): ErrorClass | null {
  const copy = playwrightInUse();
  if (playwrightError?.dir === copy.dir) return playwrightError.known;
  let known: ErrorClass | null = null;
  try {
    const { errors } = copy.require("playwright-core") as { errors: { TimeoutError: { prototype: object } } };
    known = (Object.getPrototypeOf(errors.TimeoutError.prototype) as { constructor: ErrorClass }).constructor;
  } catch { known = null; }
  playwrightError = { dir: copy.dir, known };
  return known;
}

export function isPlaywrightRejection(reason: unknown): boolean {
  if (!(reason instanceof Error)) return false;
  const known = playwrightErrorClass();
  return (known !== null && reason instanceof known) || /[\\/]playwright-core[\\/]/.test(reason.stack ?? "");
}

/** Handles an unhandled rejection inside the browser worker process: Playwright's own are logged so the worker keeps
 *  serving; anything else logs and triggers `onFatal` (exiting the worker so the service starts a fresh one next time). */
export function handleWorkerRejection(reason: unknown, log: (line: string) => void = console.error, onFatal: () => void = () => process.exit(1)): void {
  if (isPlaywrightRejection(reason)) {
    log(`browser: Playwright MCP: ${String((reason as Error).message).split("\n")[0]}`);
    return;
  }
  log(`browser process: unhandled rejection: ${String((reason as Error)?.stack ?? reason)}`);
  onFatal();
}

export type PlaywrightEngineOptions = {
  /** Close the inner Playwright MCP server after this many ms of inactivity to free Tab buffers (default `IDLE_RECYCLE_MS`). */
  readonly idleMs?: number;
  /** Test hook: called whenever the inner Playwright MCP server is opened or recycled. */
  readonly onServer?: (event: "opened" | "recycled") => void;
};

/** The engine agents.ts runs each agent connection on. Holds and bounded logs are tracked via public page events
 *  (heldTraffic.ts), and the inner Playwright MCP server is recycled on idle or after a hand-back (#1368 step 3). */
export function playwrightEngine(host: AgentContextHost, log: (line: string) => void = console.error, traffic: HeldTraffic = new HeldTraffic(host, { log }), opts: PlaywrightEngineOptions = {}): AgentEngine {
  const idleMs = opts.idleMs ?? IDLE_RECYCLE_MS;
  return async ({ owner, outputDir, send }): Promise<EngineConnection> => {
    const mcp = mcpTools();
    type Inner = { readonly context: AgentContext; readonly server: McpServer; readonly transport: MemoryTransport };
    let inner: Inner | null = null;
    let initRequest: JsonRpcMessage | null = null;
    let initializedNote: JsonRpcMessage | null = null;
    let closed = false;
    let idleTimer: NodeJS.Timeout | null = null;
    let chain: Promise<void> = Promise.resolve();
    const inFlight = new Set<string | number>();

    const clearIdle = (): void => {
      if (idleTimer) { clearTimeout(idleTimer); idleTimer = null; }
    };
    const armIdle = (): void => {
      clearIdle();
      if (closed || !inner || inFlight.size > 0 || idleMs <= 0) return;
      idleTimer = setTimeout(() => { idleTimer = null; void scheduleRecycle(); }, idleMs);
      idleTimer.unref?.();
    };

    const closeInner = async (reason: "recycle" | "close"): Promise<void> => {
      clearIdle();
      const cur = inner;
      if (!cur) return;
      inner = null;
      try { await cur.server.close(); } catch { /* closing */ } finally { cur.context.dispose(); }
      if (reason === "recycle") opts.onServer?.("recycled");
    };

    const openInner = async (replayInit: boolean): Promise<Inner> => {
      const context = new AgentContext(host, owner, (page) => mcp.Tab.forPage(page), traffic);
      let suppressInitId: string | number | undefined;
      let initDone: (() => void) | null = null;
      const transport = new MemoryTransport((message) => {
        if (suppressInitId !== undefined && message.id === suppressInitId) {
          suppressInitId = undefined;
          initDone?.();
          initDone = null;
          return;
        }
        if (message.id !== undefined && ("result" in message || "error" in message)) {
          inFlight.delete(message.id);
          armIdle();
        }
        send(message);
      });
      let server: McpServer;
      try {
        server = await mcp.createConnection({ outputDir }, async () => context);
        await server.connect(transport);
      } catch (err) {
        context.dispose();
        throw err;
      }
      const made: Inner = { context, server, transport };
      inner = made;
      opts.onServer?.("opened");
      if (replayInit && initRequest) {
        suppressInitId = initRequest.id;
        await new Promise<void>((resolve) => {
          initDone = resolve;
          made.transport.deliver(initRequest!);
          setTimeout(resolve, 2_000).unref?.();
        });
        if (initializedNote) made.transport.deliver(initializedNote);
      }
      return made;
    };

    const scheduleRecycle = (): Promise<void> => {
      const next = chain.then(async () => {
        if (closed || !inner || inFlight.size > 0) return;
        await closeInner("recycle");
      });
      chain = next.catch(() => undefined);
      return next;
    };

    const unsubHandBack = traffic.onHandBack((tabId) => {
      if (host.tabsOf(owner).some((t) => t.id === tabId)) void scheduleRecycle();
    });

    await openInner(false);

    const ensure = async (): Promise<Inner> => {
      if (closed) throw new Error("the agent's connection is closed");
      return inner ?? await openInner(true);
    };

    return {
      receive: (message) => {
        if (closed) return;
        if (message.method === "initialize" && message.id !== undefined) initRequest = message;
        else if (message.method === "notifications/initialized") initializedNote = message;
        else if (message.method === "notifications/cancelled") {
          const reqId = (message.params as { requestId?: string | number } | undefined)?.requestId;
          if (reqId !== undefined) inFlight.delete(reqId);
        }
        clearIdle();
        if (message.id !== undefined && message.method) inFlight.add(message.id);
        chain = chain.then(async () => {
          if (closed) return;
          const live = await ensure();
          live.transport.deliver(message);
          if (inFlight.size === 0) armIdle();
        }).catch((err: unknown) => {
          if (message.id !== undefined) inFlight.delete(message.id);
          log(`browser: agent MCP deliver failed: ${String((err as Error)?.message ?? err).split("\n")[0]}`);
        });
      },
      currentTab: async () => {
        await chain;
        if (inner) return inner.context.currentTabId();
        return host.tabsOf(owner)[0]?.id ?? null;
      },
      tabAt: async (index) => {
        await chain;
        if (inner) return inner.context.tabIdAt(index);
        return host.tabsOf(owner)[index]?.id ?? null;
      },
      box: async (target) => {
        await chain;
        return inner ? inner.context.box(target) : null;
      },
      settle: async () => {
        const tabs = host.tabsOf(owner);
        await Promise.all(tabs.map((t) => traffic.settledTab(t.id)));
        await chain;
        return [];
      },
      bodiless: async (tab) => {
        await chain;
        if (inner) return inner.context.bodiless(tab);
        const page = host.page(tab)?.playwright?.() as Page | undefined;
        if (!page || typeof page.evaluate !== "function") return null;
        const asked = page.evaluate<string | null>(BODILESS_TYPE).catch(() => null);
        return Promise.race([asked, new Promise<null>((resolve) => setTimeout(() => resolve(null), KIND_TIMEOUT_MS))]);
      },
      logs: (tool, tab, args) => traffic.query(tool, tab, args),
      close: async () => {
        closed = true;
        unsubHandBack();
        clearIdle();
        await chain;
        await closeInner("close");
      },
    };
  };
}

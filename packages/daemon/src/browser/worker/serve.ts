/** The browser's own process, its side (docs/browser-v0.md §10 浏览器进程): the browsers the service starts (Camoufox,
 *  Chrome) and the agents' Playwright MCP run here, and nothing else of the service does. The service's host keeps the
 *  tabs, the holds, the screens and the rules; it drives each page here by its number (worker/remote.ts), and tells
 *  this side of every tab that opens, is held or closes, so that the agents' contexts (agentMcp.ts) and what keeps a
 *  hold out of their logs (heldTraffic.ts) know the tabs as before. An agent's new tab is opened by the service's host,
 *  as before: its page is made here at the host's asking, and the tab is told here before the opening is answered. */

import type { AgentEngine, EngineConnection, JsonRpcMessage } from "../agents.js";
import type { AgentContextHost } from "../agentMcp.js";
import type { BrowserDriver, DriverBrowser, DriverCookie, DriverPage, FocusedField } from "../driver.js";
import type { HostEvent } from "../host.js";
import type { TabOwner } from "../types.js";
import type { Peer } from "./peer.js";
import { PAGE_CALLS, PAGE_FEATURES, type DriverSpec, type FieldRef, type GuardAsk, type Launched, type PageAnswer, type PageCall, type PageRef } from "./protocol.js";

/** A tab as the service tells this process of it: opened (with its page's number), held or let go, closed. */
export type TabNote =
  | { readonly type: "opened"; readonly id: string; readonly owner: TabOwner; readonly page: number }
  | { readonly type: "held"; readonly id: string; readonly heldBy: string | null }
  | { readonly type: "closed"; readonly id: string };

/** The service's tabs as this process knows them, for the agents' contexts: what `BrowserHost` offers them in one
 *  process. Opening and closing a tab is asked of the service's host. */
export class MirroredTabs implements AgentContextHost {
  private readonly tabs = new Map<string, { readonly owner: TabOwner; readonly page: number }>();
  private readonly watchers = new Set<(ev: HostEvent) => void>();

  constructor(private readonly pageOf: (id: number) => DriverPage | null, private readonly peer: Pick<Peer, "call">,
              private readonly log: (line: string) => void = console.error) {}

  note(ev: TabNote): void {
    if (ev.type === "opened") {
      this.tabs.set(ev.id, { owner: ev.owner, page: ev.page });
      this.tell({ type: "opened", id: ev.id, owner: ev.owner });
    } else if (ev.type === "held") {
      if (this.tabs.has(ev.id)) this.tell({ type: "held", id: ev.id, heldBy: ev.heldBy });
    } else if (this.tabs.delete(ev.id)) {
      this.tell({ type: "closed", id: ev.id });
    }
  }

  list(): { readonly id: string; readonly owner: TabOwner }[] {
    return [...this.tabs].map(([id, tab]) => ({ id, owner: tab.owner }));
  }

  tabsOf(owner: Pick<TabOwner, "kind" | "id">): { readonly id: string; readonly owner: TabOwner }[] {
    return this.list().filter((t) => t.owner.kind === owner.kind && t.owner.id === owner.id);
  }

  watch(listener: (ev: HostEvent) => void): () => void {
    this.watchers.add(listener);
    return () => { this.watchers.delete(listener); };
  }

  page(id: string): DriverPage | null {
    const tab = this.tabs.get(id);
    return tab ? this.pageOf(tab.page) : null;
  }

  open(owner: TabOwner, url: string): Promise<{ readonly id: string }> {
    return this.peer.call<{ readonly id: string }>("host.open", owner, url);
  }

  close(id: string): Promise<void> {
    return this.peer.call<void>("host.close", id);
  }

  private tell(ev: HostEvent): void {
    for (const watcher of [...this.watchers]) {
      try { watcher(ev); } catch (err) { this.log(`browser process: a tab's watcher: ${firstLine(err)}`); }
    }
  }
}

export type BrowserProcessDeps = {
  /** The driver for a spec (the real ones in the process; a fake in the tests). */
  readonly driver: (spec: DriverSpec) => BrowserDriver;
  /** The agents' engine (Playwright MCP, agentMcp.ts `playwrightEngine`) over the mirrored tabs; made at once, so
   *  that it follows every tab from its opening, whether or not an agent is connected. */
  readonly engine: (tabs: MirroredTabs) => AgentEngine;
  readonly log?: (line: string) => void;
};

/** Answers the service over `peer` until it goes. `stop` closes the agents' connections and the browsers. */
export function serveBrowser(peer: Peer, deps: BrowserProcessDeps): { readonly stop: () => Promise<void> } {
  const log = deps.log ?? console.error;
  const browsers = new Map<number, DriverBrowser>();
  const portsOf = new Map<number, readonly number[]>();
  const pages = new Map<number, { readonly page: DriverPage; readonly browser: number }>();
  const pageIds = new WeakMap<DriverPage, number>();
  const fields = new Map<number, { readonly field: FocusedField; readonly browser: number }>();
  const connections = new Map<number, EngineConnection>();
  let nextPage = 1, nextField = 1;
  const tabs = new MirroredTabs((id) => pages.get(id)?.page ?? null, peer, log);
  const engine = deps.engine(tabs);

  /** The page as the service is told of it; numbered, and followed, the first time it is seen. A page that closed
   *  keeps its number: calls on it are refused. */
  const ref = (page: DriverPage, browser: number): PageRef => {
    let id = pageIds.get(page);
    if (id === undefined) {
      id = nextPage++;
      pageIds.set(page, id);
      pages.set(id, { page, browser });
      follow(page, id, browser);
    }
    return { id, url: safely(() => page.url(), ""), title: safely(() => page.title(), ""), windowed: safely(() => page.windowed?.() ?? false, false),
      can: PAGE_FEATURES.filter((f) => typeof page[f] === "function") };
  };

  const follow = (page: DriverPage, id: number, browser: number): void => {
    page.on("changed", (state) => peer.emit("page.changed", id, { url: state.url, title: state.title }));
    page.on("loading", (loading) => peer.emit("page.loading", id, loading));
    page.on("popup", (popup) => peer.emit("page.popup", id, ref(popup, browser)));
    page.on("frame", (frame) => peer.emit("page.frame", id, frame));
    page.on("touched", () => peer.emit("page.touched", id));
    page.on("closed", () => { pages.delete(id); peer.emit("page.closed", id); });
  };

  const browserOf = (id: number): DriverBrowser => {
    const browser = browsers.get(id);
    if (!browser) throw new Error("the browser is not running");
    return browser;
  };

  /** What a browser that ended leaves: its pages and fields. */
  const forget = (id: number): void => {
    browsers.delete(id);
    portsOf.delete(id);
    for (const [pid, entry] of pages) if (entry.browser === id) pages.delete(pid);
    for (const [fid, entry] of fields) if (entry.browser === id) fields.delete(fid);
  };

  const connection = (id: number): EngineConnection => {
    const conn = connections.get(id);
    if (!conn) throw new Error("the agent's connection is closed");
    return conn;
  };

  // ---- browsers

  peer.handle("launch", async (id: number, spec: DriverSpec, profileDir: string, ports: readonly number[]): Promise<Launched> => {
    portsOf.set(id, ports);
    let browser: DriverBrowser;
    try {
      browser = await deps.driver(spec).launch({
        profileDir,
        guard: (req) => peer.call("guard", id, { url: req.url, page: req.page ? ref(req.page, id) : null, navigation: req.navigation } satisfies GuardAsk),
        ownPorts: () => portsOf.get(id) ?? [],
      });
    } catch (err) {
      portsOf.delete(id);
      throw err;
    }
    browsers.set(id, browser);
    browser.onExit((expected) => { forget(id); peer.emit("browser.exit", id, expected); });
    browser.onPage?.((page) => peer.emit("browser.page", id, ref(page, id)));
    return { cookies: typeof browser.setCookie === "function", pages: typeof browser.onPage === "function" };
  });
  peer.on("ports", (id: number, ports: readonly number[]) => { if (portsOf.has(id)) portsOf.set(id, ports); });
  peer.handle("browser.newPage", async (id: number): Promise<PageRef> => {
    const browser = browserOf(id);
    const page = await browser.newPage();
    // The browser ended while the page was made: the page is not numbered (nothing would forget it).
    if (browsers.get(id) !== browser) {
      void page.close().catch(() => undefined);
      throw new Error("the browser is not running");
    }
    return ref(page, id);
  });
  peer.handle("browser.setCookie", async (id: number, cookie: DriverCookie, site: string, keep: boolean): Promise<boolean> => {
    const browser = browserOf(id);
    if (!browser.setCookie) throw new Error("this browser cannot be given a cookie");
    return browser.setCookie(cookie, site, keep);
  });
  peer.handle("browser.close", async (id: number): Promise<void> => { await browsers.get(id)?.close(); });

  // ---- pages

  peer.handle("page", async (id: number, method: PageCall, args: readonly unknown[]): Promise<PageAnswer> => {
    if (!PAGE_CALLS.includes(method)) throw new Error(`a page has no call ${String(method)}`);
    const entry = pages.get(id);
    if (!entry) {
      if (method === "close") return { value: undefined };
      throw new Error("Target page has been closed");
    }
    const page = entry.page;
    let value: unknown;
    if (method === "opener") {
      const opener = await page.opener();
      value = opener ? ref(opener, entry.browser) : null;
    } else if (method === "focusedField") {
      if (!page.focusedField) throw new Error("this page cannot fill a field");
      const field = await page.focusedField();
      if (field) {
        const fid = nextField++;
        fields.set(fid, { field, browser: entry.browser });
        value = { id: fid, frames: field.frames, secret: field.secret } satisfies FieldRef;
      } else value = null;
    } else {
      const call = (page as unknown as Record<string, ((...a: readonly unknown[]) => Promise<unknown>) | undefined>)[method];
      if (typeof call !== "function") throw new Error(`this page has no ${method}`);
      value = await call.apply(page, [...args]);
    }
    return { value, url: safely(() => page.url(), ""), title: safely(() => page.title(), "") };
  });
  peer.on("page.watchTouches", (id: number, on: boolean) => { pages.get(id)?.page.watchTouches?.(on); });
  peer.handle("field.insert", async (id: number, text: string): Promise<boolean> => {
    const entry = fields.get(id);
    return entry ? entry.field.insert(text) : false;
  });
  peer.handle("field.release", async (id: number): Promise<void> => {
    const entry = fields.get(id);
    fields.delete(id);
    await entry?.field.release();
  });

  // ---- the agents

  peer.on("tabs", (note: TabNote) => tabs.note(note));
  peer.handle("engine.connect", async (id: number, owner: TabOwner, outputDir: string): Promise<void> => {
    const conn = await engine({ owner, outputDir, send: (message: JsonRpcMessage) => peer.emit("engine.send", id, message) });
    connections.set(id, conn);
  });
  peer.on("engine.receive", (id: number, message: JsonRpcMessage) => { connections.get(id)?.receive(message); });
  peer.handle("engine.currentTab", (id: number) => connection(id).currentTab());
  peer.handle("engine.tabAt", (id: number, index: number) => connection(id).tabAt(index));
  peer.handle("engine.box", (id: number, target: string) => connection(id).box(target));
  peer.handle("engine.settle", async (id: number) => (await connection(id).settle?.()) ?? []);
  peer.handle("engine.bodiless", async (id: number, tab: string) => (await connection(id).bodiless?.(tab)) ?? null);
  peer.handle("engine.logs", async (id: number, tool: string, tab: string, args: Record<string, unknown>) => (await connection(id).logs?.(tool, tab, args)) ?? null);
  peer.handle("engine.close", async (id: number): Promise<void> => {
    const conn = connections.get(id);
    connections.delete(id);
    await conn?.close();
  });

  const stop = async (): Promise<void> => {
    const open = [...connections.values()];
    connections.clear();
    await Promise.all(open.map((conn) => conn.close().catch((err: unknown) => log(`browser process: an agent's connection did not close: ${firstLine(err)}`))));
    await Promise.all([...browsers.values()].map((browser) => browser.close().catch((err: unknown) => log(`browser process: a browser did not close: ${firstLine(err)}`))));
  };
  peer.handle("stop", stop);
  return { stop };
}

function safely<T>(read: () => T, otherwise: T): T {
  try { return read(); } catch { return otherwise; }
}

function firstLine(err: unknown): string {
  return String((err as Error)?.message ?? err).split("\n")[0]!.slice(0, 300);
}

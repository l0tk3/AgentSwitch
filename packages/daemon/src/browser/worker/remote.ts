/** The service's side of the browser's own process (docs/browser-v0.md §10 浏览器进程): a `BrowserDriver` whose browsers
 *  and pages are there (worker/serve.ts), and the agents' engine that runs there, each behind the interface the host
 *  and the agent bridge already use (driver.ts, agents.ts). The process is started when it is first needed, and again
 *  after it ended: its end is, to the host, the browser's (the tabs close; the next tab starts it again), and, to the
 *  agent bridge, the end of the agents' connections (their bridges connect again). */

import type { MeasuredBox } from "../actionBox.js";
import { ENGINE_ASK_MS, type AgentEngine, type EngineConnection, type EngineOptions, type JsonRpcMessage } from "../agents.js";
import type { BrowserDriver, DriverBrowser, DriverCookie, DriverPage, FocusedField, InputMethod, LaunchOptions, PageEvents, RawFrame, RequestGuard,
  ScreencastParams } from "../driver.js";
import type { HostEvent } from "../host.js";
import type { TabOwner, Viewport } from "../types.js";
import { Peer, PeerGone, type Channel } from "./peer.js";
import type { DriverSpec, FieldRef, GuardAsk, Launched, PageAnswer, PageCall, PageRef } from "./protocol.js";
import type { TabNote } from "./serve.js";

/** How often a running browser's process is told AgentSwitch's ports again when they changed (servers come and go). */
const PORTS_EVERY_MS = 500;
/** How long the process is given to close its browsers when the service stops it. */
const STOP_MS = 10_000;

/** What the process needs of the service's host: its tabs' pages (which tab is which page there), and opening and
 *  closing an agent's tab (Playwright MCP's new tab and `browser_tabs` close, done by the host as before). */
export type WorkerHost = {
  watch(listener: (ev: HostEvent) => void): () => void;
  page(id: string): DriverPage | null;
  open(owner: TabOwner, url: string): Promise<{ readonly id: string }>;
  close(id: string): Promise<void>;
};

export type BrowserWorkerOptions = {
  /** Starts the process and gives the way to it (process.ts `forkBrowserProcess`; a pair in memory in the tests). */
  readonly start: () => Channel;
  readonly log?: (line: string) => void;
  readonly portsEveryMs?: number;
  /** How long the process is given to close what runs there when it is stopped, before it is ended anyway. */
  readonly stopMs?: number;
};

export class BrowserWorker {
  private link: Link | null = null;
  /** Runs whose channel has ended and whose process has not exited yet (it let go of its channel): `stop` waits for
   *  them too, and a new one may start meanwhile (review #1405). */
  private readonly leaving = new Set<Link>();
  private host: WorkerHost | null = null;
  private unwatch: (() => void) | null = null;
  private stopped = false;
  private readonly log: (line: string) => void;

  constructor(private readonly opts: BrowserWorkerOptions) {
    this.log = opts.log ?? console.error;
  }

  /** Whether the process runs now. */
  get running(): boolean { return this.link !== null; }

  /** The host whose tabs the process follows: each tab that opens, is held or closes is told there. */
  attach(host: WorkerHost): void {
    this.unwatch?.();
    this.host = host;
    this.unwatch = host.watch((ev) => this.link?.tab(ev, host));
  }

  /** A driver whose browser is started there, as `spec` says at each launch. */
  driver(spec: () => Promise<DriverSpec>): BrowserDriver {
    return { launch: async (opts) => { const chosen = await spec(); return this.connect().launch(chosen, opts); } };
  }

  /** The agents' engine, there. */
  readonly engine: AgentEngine = (opts) => this.connect().engine(opts);

  /** Closes what runs there (for `ms` at most), then ends the process and waits for it to exit, an earlier one that
   *  let go of its channel with it; unlike `stop`, leaves the worker ready to start a fresh process on the next launch
   *  or agent connection (engine switch: docs/browser-v0.md §10, #1368 step 2). */
  async recycle(ms: number = this.opts.stopMs ?? STOP_MS): Promise<void> {
    const link = this.link;
    this.link = null;
    await Promise.all([link?.stop(ms), ...[...this.leaving].map((gone) => gone.peer.close())]);
  }

  /** Closes what runs there (for `ms` at most), then ends the process and waits for it to exit, an earlier one that
   *  let go of its channel with it; nothing starts it again. Every call under way there is given up (a browser still
   *  starting among them). */
  async stop(ms: number = this.opts.stopMs ?? STOP_MS): Promise<void> {
    this.stopped = true;
    this.unwatch?.();
    this.unwatch = null;
    const link = this.link;
    this.link = null;
    // A run that has let go of its channel is ended now (SIGTERM, then SIGKILL) and waited for until it has exited.
    await Promise.all([link?.stop(ms), ...[...this.leaving].map((gone) => gone.peer.close())]);
  }

  private connect(): Link {
    if (this.stopped) throw new Error("the browser's process has been stopped");
    if (this.link) return this.link;
    const channel = this.opts.start();
    const link = new Link(channel, this.log, () => this.host, this.opts.portsEveryMs ?? PORTS_EVERY_MS);
    link.peer.onClose(() => {
      if (this.link === link) this.link = null;
      this.leaving.add(link);
      void (channel.exited ?? Promise.resolve()).then(() => this.leaving.delete(link));
    });
    this.link = link;
    return link;
  }
}

/** One run of the process: what is known of it lasts as long as it does (its pages' numbers start again with the next). */
class Link {
  readonly peer: Peer;
  private readonly browsers = new Map<number, RemoteBrowser>();
  private readonly pages = new Map<number, RemotePage>();
  private readonly connections = new Map<number, RemoteConnection>();
  private nextBrowser = 1;
  private nextConnection = 1;
  private portsTimer: NodeJS.Timeout | null = null;

  constructor(channel: Channel, log: (line: string) => void, host: () => WorkerHost | null, private readonly portsEveryMs: number) {
    const peer = this.peer = new Peer(channel, log);
    peer.on("browser.exit", (id: number, expected: boolean) => this.browsers.get(id)?.exited(expected));
    peer.on("browser.page", (id: number, ref: PageRef) => { const page = this.page(ref); this.browsers.get(id)?.appeared(page); });
    peer.on("page.changed", (id: number, state: { readonly url: string; readonly title: string }) => this.pages.get(id)?.changed(state));
    peer.on("page.loading", (id: number, loading: boolean) => this.pages.get(id)?.fire("loading", loading));
    peer.on("page.popup", (id: number, ref: PageRef) => { const popup = this.page(ref); this.pages.get(id)?.fire("popup", popup); });
    peer.on("page.frame", (id: number, frame: RawFrame) => this.pages.get(id)?.fire("frame", frame));
    peer.on("page.touched", (id: number) => this.pages.get(id)?.fire("touched"));
    peer.on("page.closed", (id: number) => { const page = this.pages.get(id); this.pages.delete(id); page?.fire("closed"); });
    peer.on("engine.send", (id: number, message: JsonRpcMessage) => this.connections.get(id)?.deliver(message));
    peer.handle("guard", async (id: number, ask: GuardAsk) => {
      const browser = this.browsers.get(id);
      if (!browser) throw new Error("the browser is not running");
      return browser.guard({ url: ask.url, page: ask.page ? this.page(ask.page) : null, navigation: ask.navigation });
    });
    peer.handle("host.open", async (owner: TabOwner, url: string) => {
      const tabs = host();
      if (!tabs) throw new Error("the browser's tabs are not there");
      return { id: (await tabs.open(owner, url)).id };
    });
    peer.handle("host.close", async (id: string) => {
      const tabs = host();
      if (!tabs) throw new Error("the browser's tabs are not there");
      await tabs.close(id);
    });
    peer.onClose(() => this.ended());
  }

  async launch(spec: DriverSpec, opts: LaunchOptions): Promise<DriverBrowser> {
    const id = this.nextBrowser++;
    const ports = portsNow(opts.ownPorts);
    const browser = new RemoteBrowser(this, id, opts.guard, opts.ownPorts ?? (() => []), ports);
    this.browsers.set(id, browser);
    try {
      browser.started(await this.peer.call<Launched>("launch", id, spec, opts.profileDir, ports));
    } catch (err) {
      this.browsers.delete(id);
      throw err;
    }
    this.portsTimer ??= setInterval(() => this.sendPorts(), this.portsEveryMs);
    this.portsTimer.unref?.();
    return browser;
  }

  async engine(opts: EngineOptions): Promise<EngineConnection> {
    const id = this.nextConnection++;
    const conn = new RemoteConnection(this, id, opts);
    this.connections.set(id, conn);
    try {
      await this.peer.call<void>("engine.connect", id, opts.owner, opts.outputDir);
    } catch (err) {
      this.connections.delete(id);
      throw err;
    }
    return conn;
  }

  /** A tab of the host's opened, was held or let go, or closed: told there (an opened one with its page's number). */
  tab(ev: HostEvent, host: WorkerHost): void {
    if (ev.type !== "opened") { this.peer.emit("tabs", ev satisfies TabNote); return; }
    const page = host.page(ev.id);
    if (!(page instanceof RemotePage) || page.link !== this) return;
    this.peer.emit("tabs", { type: "opened", id: ev.id, owner: ev.owner, page: page.id } satisfies TabNote);
  }

  /** The page with this number, made the first time it is told of. */
  page(ref: PageRef): RemotePage {
    let page = this.pages.get(ref.id);
    if (page) page.learn(ref);
    else { page = new RemotePage(this, ref); this.pages.set(ref.id, page); }
    return page;
  }

  field(ref: FieldRef): FocusedField {
    return {
      frames: ref.frames,
      secret: ref.secret,
      insert: (text) => this.peer.call<boolean>("field.insert", ref.id, text),
      release: () => this.peer.call<void>("field.release", ref.id).catch(quietIfGone),
    };
  }

  dropBrowser(id: number): void {
    this.browsers.delete(id);
    if (this.browsers.size || !this.portsTimer) return;
    clearInterval(this.portsTimer);
    this.portsTimer = null;
  }

  dropConnection(id: number): void { this.connections.delete(id); }

  async stop(ms: number): Promise<void> {
    if (this.peer.alive) {
      let timer: NodeJS.Timeout | undefined;
      const late = new Promise<void>((resolve) => { timer = setTimeout(resolve, ms); });
      await Promise.race([this.peer.call<void>("stop").catch(() => undefined), late]);
      clearTimeout(timer);
    }
    await this.peer.close();
  }

  private sendPorts(): void {
    for (const browser of this.browsers.values()) {
      const ports = portsNow(browser.ownPorts);
      const key = ports.join(",");
      if (key === browser.portsKey) continue;
      browser.portsKey = key;
      this.peer.emit("ports", browser.id, ports);
    }
  }

  private ended(): void {
    if (this.portsTimer) clearInterval(this.portsTimer);
    this.portsTimer = null;
    const browsers = [...this.browsers.values()], connections = [...this.connections.values()];
    this.browsers.clear();
    this.connections.clear();
    this.pages.clear();
    for (const browser of browsers) browser.exited(false);
    for (const conn of connections) conn.ended();
  }
}

class RemoteBrowser implements DriverBrowser {
  setCookie?: (cookie: DriverCookie, site: string, keep: boolean) => Promise<boolean>;
  onPage?: (listener: (page: DriverPage) => void) => void;
  portsKey: string;
  private readonly exitListeners: ((expected: boolean) => void)[] = [];
  private readonly pageListeners: ((page: DriverPage) => void)[] = [];
  private closing = false;
  private gone = false;

  constructor(private readonly link: Link, readonly id: number, readonly guard: RequestGuard, readonly ownPorts: () => readonly number[], ports: readonly number[]) {
    this.portsKey = ports.join(",");
  }

  started(launched: Launched): void {
    if (launched.cookies) this.setCookie = (cookie, site, keep) => this.link.peer.call<boolean>("browser.setCookie", this.id, cookie, site, keep);
    if (launched.pages) this.onPage = (listener) => { this.pageListeners.push(listener); };
  }

  async newPage(): Promise<DriverPage> {
    return this.link.page(await this.link.peer.call<PageRef>("browser.newPage", this.id));
  }

  onExit(listener: (expected: boolean) => void): void { this.exitListeners.push(listener); }

  async close(): Promise<void> {
    this.closing = true;
    await this.link.peer.call<void>("browser.close", this.id).catch(quietIfGone);
  }

  /** It ended (closed, died, or its process went); once. */
  exited(expected: boolean): void {
    if (this.gone) return;
    this.gone = true;
    this.link.dropBrowser(this.id);
    for (const listener of this.exitListeners) listener(expected || this.closing);
  }

  appeared(page: DriverPage): void {
    for (const listener of this.pageListeners) listener(page);
  }
}

export class RemotePage implements DriverPage {
  readonly id: number;
  focusedField?: () => Promise<FocusedField | null>;
  windowed?: () => boolean;
  restoreSize?: () => Promise<void>;
  show?: () => Promise<void>;
  picture?: () => Promise<Buffer>;
  watchTouches?: (on: boolean) => void;
  private place: { url: string; title: string; windowed: boolean };
  private readonly listeners: { [K in keyof PageEvents]: PageEvents[K][] } = { changed: [], loading: [], popup: [], frame: [], closed: [], touched: [] };

  constructor(readonly link: Link, ref: PageRef) {
    this.id = ref.id;
    this.place = { url: ref.url, title: ref.title, windowed: ref.windowed };
    const can = new Set(ref.can);
    if (can.has("focusedField")) this.focusedField = async () => { const field = await this.call<FieldRef | null>("focusedField"); return field ? this.link.field(field) : null; };
    if (can.has("windowed")) this.windowed = () => this.place.windowed;
    if (can.has("restoreSize")) this.restoreSize = () => this.call<void>("restoreSize");
    if (can.has("show")) this.show = () => this.call<void>("show");
    if (can.has("picture")) this.picture = async () => { const data = await this.call<Uint8Array>("picture"); return Buffer.from(data.buffer, data.byteOffset, data.byteLength); };
    if (can.has("watchTouches")) this.watchTouches = (on) => this.link.peer.emit("page.watchTouches", this.id, on);
  }

  /** Told of again: where it is now. */
  learn(ref: PageRef): void { this.place = { url: ref.url, title: ref.title, windowed: ref.windowed }; }

  url(): string { return this.place.url; }
  title(): string { return this.place.title; }

  async opener(): Promise<DriverPage | null> {
    const ref = await this.call<PageRef | null>("opener");
    return ref ? this.link.page(ref) : null;
  }

  navigate(url: string): Promise<void> { return this.call("navigate", url); }
  history(action: "back" | "forward" | "reload"): Promise<void> { return this.call("history", action); }
  close(): Promise<void> { return this.call<void>("close").catch(quietIfGone); }
  setViewport(viewport: Viewport, render?: number): Promise<number> { return this.call("setViewport", viewport, ...(render === undefined ? [] : [render])); }
  input(method: InputMethod, params: Record<string, unknown>): Promise<void> { return this.call("input", method, params); }
  startScreencast(params: ScreencastParams): Promise<void> { return this.call("startScreencast", params); }
  stopScreencast(): Promise<void> { return this.call("stopScreencast"); }
  ackFrame(ackId: number): Promise<void> { return this.call("ackFrame", ackId); }

  on<K extends keyof PageEvents>(event: K, listener: PageEvents[K]): void { (this.listeners[event] as PageEvents[K][]).push(listener); }

  fire<K extends keyof PageEvents>(event: K, ...args: Parameters<PageEvents[K]>): void {
    for (const listener of [...this.listeners[event]]) (listener as (...a: Parameters<PageEvents[K]>) => void)(...args);
  }

  changed(state: { readonly url: string; readonly title: string }): void {
    this.place = { ...this.place, url: state.url, title: state.title };
    this.fire("changed", { url: state.url, title: state.title });
  }

  private async call<T>(method: PageCall, ...args: unknown[]): Promise<T> {
    const answer = await this.link.peer.call<PageAnswer>("page", this.id, method, args);
    if (answer.url !== undefined) this.place = { ...this.place, url: answer.url, title: answer.title ?? this.place.title };
    return answer.value as T;
  }
}

class RemoteConnection implements EngineConnection {
  private over = false;

  constructor(private readonly link: Link, private readonly id: number, private readonly opts: EngineOptions) {}

  receive(message: JsonRpcMessage): void { this.link.peer.emit("engine.receive", this.id, message); }
  // The bridge's questions: given up there too when the bridge gives up on them (agents.ts `asked`), so that none
  // stays waiting for an answer that may never come (review #1409).
  currentTab(): Promise<string | null> { return this.link.peer.callWithin(ENGINE_ASK_MS, "engine.currentTab", this.id); }
  tabAt(index: number): Promise<string | null> { return this.link.peer.callWithin(ENGINE_ASK_MS, "engine.tabAt", this.id, index); }
  box(target: string): Promise<MeasuredBox | null> { return this.link.peer.callWithin(ENGINE_ASK_MS, "engine.box", this.id, target); }
  settle(): Promise<readonly string[]> { return this.link.peer.callWithin(ENGINE_ASK_MS, "engine.settle", this.id); }
  bodiless(tab: string): Promise<string | null> { return this.link.peer.callWithin(ENGINE_ASK_MS, "engine.bodiless", this.id, tab); }
  logs(tool: string, tab: string, args: Record<string, unknown>): Promise<string | null> { return this.link.peer.callWithin(ENGINE_ASK_MS, "engine.logs", this.id, tool, tab, args); }

  async close(): Promise<void> {
    this.over = true;
    this.link.dropConnection(this.id);
    await this.link.peer.call<void>("engine.close", this.id).catch(quietIfGone);
  }

  deliver(message: JsonRpcMessage): void { if (!this.over) this.opts.send(message); }

  /** The process went: the connection is over (once). */
  ended(): void {
    if (this.over) return;
    this.over = true;
    this.opts.ended?.();
  }
}

function portsNow(ports: (() => readonly number[]) | undefined): number[] {
  try { return [...(ports?.() ?? [])]; } catch { return []; }
}

/** What closing something there comes to once the process has gone: nothing left to close. */
function quietIfGone(err: unknown): void {
  if (!(err instanceof PeerGone)) throw err;
}

/** Public-API network/console log store and hold guard for agent tabs (docs/browser-v0.md §6 & §10, #1368 step 3).
 *
 *  Instead of monkey-patching Playwright MCP's private `Tab` methods, we listen solely to Playwright's public `Page`
 *  events (`request`, `response`, `requestfailed`, `console`, `pageerror`, `framenavigated`):
 *  - Each agent tab keeps bounded records (newest `TAB_REQUESTS` requests since last main-frame navigation, newest
 *    `TAB_EVENTS` console/pageerror entries).
 *  - Anything occurring during a human hold or within `HOLD_GRACE_MS` after hand-back is dropped and never stored.
 *  - Once the grace after hand-back expires, we call Playwright's public `page.clearConsoleMessages()` and
 *    `page.clearPageErrors()` and notify listeners (`onHandBack`) so live Playwright MCP connections recycle their
 *    internal `Tab` state.
 *  - The bridge answers `browser_network_requests`, `browser_network_request`, and `browser_console_messages` directly
 *    from this store instead of forwarding them to Playwright MCP. */

import type { AgentContextHost } from "./agentMcp.js";
import { TAB_EVENTS, TAB_REQUESTS } from "./tabLimits.js";

/** A request or console message still counts as the hold's this long after the hand-back. */
export const HOLD_GRACE_MS = 1_500;
const RESPONSE_BODY_MAX = 64 * 1024;
const STATIC_RESOURCE_TYPES = new Set(["image", "stylesheet", "font", "media", "script", "manifest"]);
const LEVEL_RANK: Record<ConsoleLevel, number> = { debug: 0, info: 1, warning: 2, error: 3 };

type ConsoleLevel = "debug" | "info" | "warning" | "error";
type Window = { readonly start: number; readonly end: number | null };

type StoredRequest = {
  readonly request: RequestLike;
  readonly method: string;
  readonly url: string;
  readonly resourceType: string;
  readonly postData: string | null;
  requestHeaders: Record<string, string> | null;
  status: number | null;
  statusText: string;
  failure: string | null;
  response: ResponseLike | null;
  responseHeaders: Record<string, string> | null;
};

type StoredMessage = {
  readonly seq: number;
  readonly level: ConsoleLevel;
  readonly rawType: string;
  readonly text: string;
  readonly location: string;
};

type PageTraffic = {
  readonly id: string;
  readonly windows: Window[];
  readonly tainted: WeakSet<object>;
  readonly requests: StoredRequest[];
  readonly reqMap: WeakMap<object, StoredRequest>;
  readonly messages: StoredMessage[];
  nextMsgSeq: number;
  navMsgSeq: number;
  /** Resolves once the grace after the last hold has passed and the page's logs/errors are cleared. */
  settled: Promise<void>;
  detach: () => void;
};

type RequestLike = {
  url?(): string;
  method?(): string;
  resourceType?(): string;
  postData?(): string | null;
  headers?(): Record<string, string>;
  allHeaders?(): Promise<Record<string, string>>;
  timing?(): { readonly startTime?: number };
  failure?(): { readonly errorText?: string } | null;
};

type ResponseLike = {
  request?(): RequestLike;
  status?(): number;
  statusText?(): string;
  headers?(): Record<string, string>;
  allHeaders?(): Promise<Record<string, string>>;
  text?(): Promise<string>;
};

type ConsoleMessageLike = {
  type?(): string;
  text?(): string;
  timestamp?(): number;
  location?(): { readonly url?: string; readonly lineNumber?: number };
};

type PageLike = {
  on?(event: string, listener: (...args: unknown[]) => void): unknown;
  off?(event: string, listener: (...args: unknown[]) => void): unknown;
  mainFrame?(): unknown;
  clearPageErrors?(): Promise<void>;
  clearConsoleMessages?(): Promise<void>;
};

export type HeldTrafficOptions = { readonly graceMs?: number; readonly now?: () => number; readonly log?: (line: string) => void };
export type TrafficHost = Pick<AgentContextHost, "watch" | "page" | "list">;

const sleep = (ms: number) => new Promise<void>((resolve) => { setTimeout(resolve, ms).unref?.(); });

function consoleLevel(rawType: string): ConsoleLevel {
  if (rawType === "error" || rawType === "assert") return "error";
  if (rawType === "warning") return "warning";
  if (rawType === "debug" || rawType === "trace") return "debug";
  return "info";
}

function parseLevel(raw: unknown): ConsoleLevel {
  if (raw === "error" || raw === "warning" || raw === "info" || raw === "debug") return raw;
  return "info";
}

function formatHeaders(headers: Record<string, string> | null): string {
  if (!headers) return "(none)";
  const entries = Object.entries(headers);
  return entries.length ? entries.map(([k, v]) => `${k}: ${v}`).join("\n") : "(none)";
}

function isStaticSuccess(r: StoredRequest): boolean {
  return STATIC_RESOURCE_TYPES.has(r.resourceType) && r.status !== null && r.status >= 200 && r.status < 400;
}

export class HeldTraffic {
  private readonly byTab = new Map<string, PageTraffic>();
  private readonly pages = new WeakMap<object, PageTraffic>();
  private readonly handBackListeners = new Set<(tabId: string) => void>();
  private readonly graceMs: number;
  private readonly now: () => number;
  private readonly log: (line: string) => void;

  constructor(private readonly host: TrafficHost, opts: HeldTrafficOptions = {}) {
    this.graceMs = opts.graceMs ?? HOLD_GRACE_MS;
    this.now = opts.now ?? Date.now;
    this.log = opts.log ?? console.error;
    for (const tab of host.list()) if (tab.owner.kind !== "you") this.follow(tab.id);
    host.watch((ev) => {
      if (ev.type === "opened" && ev.owner.kind !== "you") this.follow(ev.id);
      else if (ev.type === "held") this.held(ev.id, ev.heldBy !== null);
      else if (ev.type === "closed") this.forget(ev.id);
    });
  }

  /** Registers a listener invoked after a tab's hold grace finishes (used to recycle Playwright MCP connections). */
  onHandBack(listener: (tabId: string) => void): () => void {
    this.handBackListeners.add(listener);
    return () => { this.handBackListeners.delete(listener); };
  }

  /** Was the page ever held? */
  everHeld(page: unknown): boolean {
    return (this.of(page)?.windows.length ?? 0) > 0;
  }

  /** Resolves once the page is past its last hold's grace (at once when it has none). */
  settled(page: unknown): Promise<void> {
    return this.of(page)?.settled ?? Promise.resolve();
  }

  /** Resolves once tab `id` is past its last hold's grace. */
  settledTab(id: string): Promise<void> {
    return this.byTab.get(id)?.settled ?? Promise.resolve();
  }

  /** True for a request made while the page was held, or within the grace after. */
  hides(page: unknown, request: object): boolean {
    const traffic = this.of(page);
    if (!traffic) return false;
    if (traffic.tainted.has(request)) return true;
    const start = (request as RequestLike).timing?.().startTime ?? 0;
    return start > 0 && this.within(traffic, start);
  }

  /** True for a time (ms) within one of the page's holds or the grace after it. */
  during(page: unknown, at: number | undefined): boolean {
    const traffic = this.of(page);
    return traffic !== undefined && typeof at === "number" && this.within(traffic, at);
  }

  /** Answers `browser_network_requests`, `browser_network_request`, and `browser_console_messages` for `tabId` directly
   *  from the public-event records, or null for any other tool name. */
  async query(tool: string, tabId: string, args: Record<string, unknown>): Promise<string | null> {
    if (tool === "browser_network_requests") return this.networkRequests(tabId, args);
    if (tool === "browser_network_request") return this.networkRequest(tabId, args);
    if (tool === "browser_console_messages") return this.consoleMessages(tabId, args);
    return null;
  }

  networkRequests(tabId: string, args: Record<string, unknown> = {}): string {
    const traffic = this.byTab.get(tabId);
    if (!traffic) return "No network requests recorded.";
    const includeStatic = args.static === true;
    let regex: RegExp | null = null;
    if (typeof args.filter === "string" && args.filter.length > 0) {
      try { regex = new RegExp(args.filter); } catch (err) { return `Invalid filter regular expression: ${(err as Error).message}`; }
    }
    const lines: string[] = [];
    for (let i = 0; i < traffic.requests.length; i++) {
      const r = traffic.requests[i]!;
      if (!includeStatic && isStaticSuccess(r)) continue;
      if (regex && !regex.test(r.url)) continue;
      const tail = r.status !== null ? ` => [${r.status}] ${r.statusText}`.trimEnd() : r.failure ? ` => [FAILED] ${r.failure}` : " => [PENDING]";
      lines.push(`[${i + 1}] [${r.method}] ${r.url}${tail}`);
    }
    return lines.length ? lines.join("\n") : "No matching network requests.";
  }

  async networkRequest(tabId: string, args: Record<string, unknown> = {}): Promise<string> {
    const traffic = this.byTab.get(tabId);
    const index = typeof args.index === "number" ? args.index : Number(args.index);
    if (!traffic || !Number.isInteger(index) || index < 1 || index > traffic.requests.length) {
      return `No network request at index ${String(args.index ?? "")} (${traffic?.requests.length ?? 0} recorded).`;
    }
    const r = traffic.requests[index - 1]!;
    const part = typeof args.part === "string" ? args.part : undefined;
    const reqHeaders = async () => {
      if (r.requestHeaders) return r.requestHeaders;
      try { r.requestHeaders = (await r.request.allHeaders?.()) ?? r.request.headers?.() ?? null; } catch { r.requestHeaders = r.request.headers?.() ?? null; }
      return r.requestHeaders;
    };
    const resHeaders = async () => {
      if (r.responseHeaders) return r.responseHeaders;
      if (!r.response) return null;
      try { r.responseHeaders = (await r.response.allHeaders?.()) ?? r.response.headers?.() ?? null; } catch { r.responseHeaders = r.response.headers?.() ?? null; }
      return r.responseHeaders;
    };
    const resBody = async () => {
      if (!r.response?.text) return "(unavailable)";
      try {
        const text = await r.response.text();
        return text.length > RESPONSE_BODY_MAX ? `${text.slice(0, RESPONSE_BODY_MAX)}\n...(truncated ${text.length - RESPONSE_BODY_MAX} chars)` : text;
      } catch {
        return "(unavailable)";
      }
    };
    if (part === "request-headers") return formatHeaders(await reqHeaders());
    if (part === "request-body") return r.postData ?? "(empty)";
    if (part === "response-headers") return formatHeaders(await resHeaders());
    if (part === "response-body") return await resBody();
    const statusLine = r.status !== null ? `${r.status} ${r.statusText}`.trim() : r.failure ? `FAILED: ${r.failure}` : "PENDING";
    return [
      `[${r.method}] ${r.url}`,
      `Status: ${statusLine}`,
      `Request Headers:\n${formatHeaders(await reqHeaders())}`,
      `Request Body:\n${r.postData ?? "(empty)"}`,
      `Response Headers:\n${formatHeaders(await resHeaders())}`,
      `Response Body:\n${await resBody()}`,
    ].join("\n\n");
  }

  consoleMessages(tabId: string, args: Record<string, unknown> = {}): string {
    const traffic = this.byTab.get(tabId);
    if (!traffic) return "No console messages.";
    const minRank = LEVEL_RANK[parseLevel(args.level)];
    const all = args.all === true;
    const lines = traffic.messages
      .filter((m) => (all || m.seq >= traffic.navMsgSeq) && LEVEL_RANK[m.level] >= minRank)
      .map((m) => `[${m.rawType.toUpperCase()}] ${m.text}${m.location ? ` @ ${m.location}` : ""}`);
    return lines.length ? lines.join("\n") : "No matching console messages.";
  }

  // ---- holds & public page events

  private of(page: unknown): PageTraffic | undefined {
    return page && typeof page === "object" ? this.pages.get(page) : undefined;
  }

  private pageOf(id: string): PageLike | null {
    const page = this.host.page(id)?.playwright?.();
    return page && typeof page === "object" ? page as PageLike : null;
  }

  private follow(id: string): void {
    if (this.byTab.has(id)) return;
    const page = this.pageOf(id);
    const traffic: PageTraffic = {
      id, windows: [], tainted: new WeakSet(), requests: [], reqMap: new WeakMap(),
      messages: [], nextMsgSeq: 0, navMsgSeq: 0, settled: Promise.resolve(), detach: () => undefined,
    };
    this.byTab.set(id, traffic);
    if (!page) return;
    this.pages.set(page, traffic);
    if (!page.on) return;

    const onRequest = (raw: unknown) => {
      if (!raw || typeof raw !== "object") return;
      const req = raw as RequestLike;
      const start = req.timing?.().startTime ?? 0;
      if (this.quiet(page) || (start > 0 && this.within(traffic, start))) {
        traffic.tainted.add(raw);
        return;
      }
      const entry: StoredRequest = {
        request: req,
        method: req.method?.() ?? "GET",
        url: req.url?.() ?? "",
        resourceType: req.resourceType?.() ?? "other",
        postData: req.postData?.() ?? null,
        requestHeaders: req.headers?.() ?? null,
        status: null,
        statusText: "",
        failure: null,
        response: null,
        responseHeaders: null,
      };
      traffic.requests.push(entry);
      if (traffic.requests.length > TAB_REQUESTS) traffic.requests.splice(0, traffic.requests.length - TAB_REQUESTS);
      traffic.reqMap.set(raw, entry);
    };

    const onResponse = (raw: unknown) => {
      if (!raw || typeof raw !== "object") return;
      const res = raw as ResponseLike;
      const req = res.request?.();
      if (!req || typeof req !== "object" || traffic.tainted.has(req)) return;
      const entry = traffic.reqMap.get(req);
      if (!entry) return;
      entry.status = res.status?.() ?? null;
      entry.statusText = res.statusText?.() ?? "";
      entry.response = res;
      entry.responseHeaders = res.headers?.() ?? null;
    };

    const onRequestFailed = (raw: unknown) => {
      if (!raw || typeof raw !== "object" || traffic.tainted.has(raw)) return;
      const entry = traffic.reqMap.get(raw);
      if (!entry) return;
      entry.failure = (raw as RequestLike).failure?.()?.errorText ?? "failed";
    };

    const onConsole = (raw: unknown) => {
      if (!raw || typeof raw !== "object") return;
      const msg = raw as ConsoleMessageLike;
      const ts = msg.timestamp?.();
      if (this.quiet(page) || (typeof ts === "number" && this.within(traffic, ts))) return;
      const rawType = msg.type?.() ?? "log";
      const loc = msg.location?.();
      const location = loc?.url ? `${loc.url}${loc.lineNumber !== undefined ? `:${loc.lineNumber}` : ""}` : "";
      traffic.messages.push({ seq: traffic.nextMsgSeq++, level: consoleLevel(rawType), rawType, text: msg.text?.() ?? "", location });
      if (traffic.messages.length > TAB_EVENTS) traffic.messages.splice(0, traffic.messages.length - TAB_EVENTS);
    };

    const onPageError = (raw: unknown) => {
      if (this.quiet(page)) return;
      const text = raw instanceof Error ? raw.message : String(raw ?? "");
      traffic.messages.push({ seq: traffic.nextMsgSeq++, level: "error", rawType: "error", text, location: "" });
      if (traffic.messages.length > TAB_EVENTS) traffic.messages.splice(0, traffic.messages.length - TAB_EVENTS);
    };

    const onFrameNavigated = (frame: unknown) => {
      if (typeof page.mainFrame === "function" && frame !== page.mainFrame()) return;
      traffic.requests.length = 0;
      traffic.navMsgSeq = traffic.nextMsgSeq;
    };

    page.on("request", onRequest);
    page.on("response", onResponse);
    page.on("requestfailed", onRequestFailed);
    page.on("console", onConsole);
    page.on("pageerror", onPageError);
    page.on("framenavigated", onFrameNavigated);
    traffic.detach = () => {
      page.off?.("request", onRequest);
      page.off?.("response", onResponse);
      page.off?.("requestfailed", onRequestFailed);
      page.off?.("console", onConsole);
      page.off?.("pageerror", onPageError);
      page.off?.("framenavigated", onFrameNavigated);
    };
  }

  private held(id: string, held: boolean): void {
    const traffic = this.byTab.get(id);
    if (!traffic) return;
    const last = traffic.windows.at(-1);
    const open = last !== undefined && last.end === null;
    if (held) {
      if (!open) traffic.windows.push({ start: this.now(), end: null });
      return;
    }
    if (!open) return;
    traffic.windows[traffic.windows.length - 1] = { start: last.start, end: this.now() };
    const page = this.pageOf(id);
    // After the grace: clear both console messages and page errors via public Playwright APIs, then notify listeners so
    // any live Playwright MCP connection recycles its internal Tab state (proposal #1368 step 3).
    traffic.settled = sleep(this.graceMs).then(async () => {
      if (traffic.windows.at(-1)?.end === null) return;
      await Promise.all([
        page?.clearConsoleMessages?.().catch((err: unknown) => this.log(`browser: console messages not cleared: ${String((err as Error)?.message ?? err).split("\n")[0]}`)),
        page?.clearPageErrors?.().catch((err: unknown) => this.log(`browser: page errors not cleared: ${String((err as Error)?.message ?? err).split("\n")[0]}`)),
      ]);
      for (const listener of [...this.handBackListeners]) listener(id);
    });
  }

  private forget(id: string): void {
    this.byTab.get(id)?.detach();
    this.byTab.delete(id);
  }

  /** Held now, or within the grace after the last hold. */
  private quiet(page: unknown): boolean {
    const last = this.of(page)?.windows.at(-1);
    return last !== undefined && (last.end === null || this.now() <= last.end + this.graceMs);
  }

  /** After the take (what the agent did up to it is its own) and up to the grace after the hand-back. */
  private within(traffic: PageTraffic, at: number): boolean {
    return traffic.windows.some((w) => at > w.start && (w.end === null || at <= w.end + this.graceMs));
  }
}

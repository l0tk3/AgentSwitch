/** The browser in a process of its own (docs/browser-v0.md §10 浏览器进程): the host drives pages there by number and
 *  hears what they do; the agents' engine there knows the host's tabs; the process ending is the browser's ending to
 *  the host and the connections' to the agents; the service's ports follow the browser there. On a fake browser over a
 *  channel in memory; then the real process: its program starts under tsx, Playwright MCP answers from it, and an
 *  engine check loads the new Playwright there, never here. */

import { fork } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { handleWorkerRejection } from "../src/browser/agentMcp.js";
import { BrowserAgents, type AgentEngine, type EngineConnection, type EngineOptions, type JsonRpcMessage } from "../src/browser/agents.js";
import { bundledPlaywright, playwrightIn } from "../src/browser/engine/loader.js";
import { BrowserHost } from "../src/browser/host.js";
import { AGENT_FILE_REFUSAL, type FileRules } from "../src/browser/rules.js";
import { sharedBrowser } from "../src/browser/setup.js";
import { BrowserError, YOU, type BrowserEvent, type TabOwner } from "../src/browser/types.js";
import { selfCheckApart } from "../src/browser/worker/check.js";
import { channelPair, Peer, PeerGone, type Channel } from "../src/browser/worker/peer.js";
import { forkBrowserProcess, processChannel } from "../src/browser/worker/process.js";
import { copyOf, copyRef, type DriverSpec } from "../src/browser/worker/protocol.js";
import { BrowserWorker, RemotePage } from "../src/browser/worker/remote.js";
import { serveBrowser, type MirroredTabs } from "../src/browser/worker/serve.js";
import { defaultProtected } from "../src/core/protected.js";
import { FakeDriver, type FakePage } from "./fakeBrowser.js";

const CODEX: TabOwner = { kind: "terminal", id: "t1", label: "codex · AgentSwitch" };
const CHROME: DriverSpec = { kind: "chrome", playwright: { from: "bundled" } };
/** The process's program under tsx, as `npm run serve` starts the service. */
const TSX = ["--import", "tsx"];

let home: string;
let rules: FileRules;

beforeAll(() => {
  home = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-browser-worker-")));
  mkdirSync(join(home, "site"), { recursive: true });
  writeFileSync(join(home, "site", "index.html"), "<p>hi</p>");
  rules = { protected: defaultProtected({ HOME: home, AGENTSWITCH_HOME: join(home, ".agentswitch"), SECRET_GATE_HOME: join(home, ".secret-gate") }), home };
});

const cleanups: (() => Promise<void> | void)[] = [];
afterEach(async () => {
  vi.useRealTimers();
  for (const c of cleanups.splice(0).reverse()) await c();
});

/** A moment for what crosses the channel (each message a turn of the loop later). */
const settle = async (turns = 20): Promise<void> => { for (let i = 0; i < turns; i++) await new Promise((r) => setImmediate(r)); };

type FakeConn = EngineConnection & { readonly owner: TabOwner; closed: boolean; readonly received: JsonRpcMessage[] };

/** The bridge's questions to the engine there (which tab is current, which at an index): how many so far, and what
 *  runs as each is asked, before it is answered. */
type Asks = { count: number; on: ((n: number) => void) | null; atCall: number[] };

/** An engine there that answers from the mirrored tabs: `open` opens a tab through the host and says whether the
 *  tab was known there by the time the opening was answered. */
function fakeEngine(tabs: MirroredTabs, conns: FakeConn[], asks: Asks): AgentEngine {
  const asked = <T>(answer: T): T => { asks.count += 1; asks.on?.(asks.count); return answer; };
  return async ({ owner, send }) => {
    const conn: FakeConn = {
      owner, closed: false, received: [],
      receive(m) {
        conn.received.push(m);
        if (m.method === "tools/call") asks.atCall.push(asks.count);
        if (m.method === "open") {
          void tabs.open(owner, "about:blank").then((tab) => send({ jsonrpc: "2.0", id: m.id!, result: { tab: tab.id, known: tabs.tabsOf(owner).some((t) => t.id === tab.id) } }));
          return;
        }
        send({ jsonrpc: "2.0", id: m.id!, result: { echo: m.params ?? null } });
      },
      currentTab: async () => asked(tabs.tabsOf(owner)[0]?.id ?? null),
      tabAt: async (index) => asked(tabs.tabsOf(owner)[index]?.id ?? null),
      box: async (target) => target === "e1" ? { x: 1, y: 2, width: 3, height: 4 } : null,
      close: async () => { conn.closed = true; },
    };
    conns.push(conn);
    return conn;
  };
}

type World = {
  readonly host: BrowserHost;
  readonly worker: BrowserWorker;
  readonly fake: FakeDriver;
  readonly specs: DriverSpec[];
  /** The process's ends of the channels, one per start. */
  readonly sides: Channel[];
  readonly mirrors: MirroredTabs[];
  readonly conns: FakeConn[];
  readonly asks: Asks;
  ports: number[];
};

function world(): World {
  const fake = new FakeDriver();
  const w: World = { fake, specs: [], sides: [], mirrors: [], conns: [], asks: { count: 0, on: null, atCall: [] }, ports: [4711] } as unknown as World;
  const worker = new BrowserWorker({
    log: () => undefined, portsEveryMs: 5,
    start: () => {
      const [service, side] = channelPair();
      w.sides.push(side);
      serveBrowser(new Peer(side, () => undefined), {
        driver: (spec) => { w.specs.push(spec); return fake; },
        engine: (tabs) => { w.mirrors.push(tabs); return fakeEngine(tabs, w.conns, w.asks); },
        log: () => undefined,
      });
      return service;
    },
  });
  const host = new BrowserHost({ driver: worker.driver(async () => CHROME), profileDir: join(home, "profile"), files: rules, ownPorts: () => w.ports, log: () => undefined, mac: true });
  worker.attach(host);
  Object.assign(w, { host, worker });
  cleanups.push(async () => { await host.shutdown(); await worker.stop(); });
  return w;
}

describe("the peer", () => {
  it("answers calls, carries an error's name and message, keeps an event ahead of the answer after it, and gives up on a closed channel", async () => {
    const [a, b] = channelPair();
    const one = new Peer(a, () => undefined), two = new Peer(b, () => undefined);
    const heard: string[] = [];
    one.on("note", (text: string) => heard.push(text));
    two.handle("add", (x: number, y: number) => { two.emit("note", "adding"); return x + y; });
    two.handle("fail", () => { const err = new Error("net::ERR_NAME_NOT_RESOLVED\n  at somewhere"); err.name = "TimeoutError"; throw err; });
    two.handle("function", () => () => 1);
    expect(await one.call("add", 2, 3)).toBe(5);
    expect(heard).toEqual(["adding"]);
    const failed = await one.call("fail").catch((e: Error) => e);
    expect(failed).toBeInstanceOf(Error);
    expect((failed as Error).name).toBe("TimeoutError");
    expect((failed as Error).message).toBe("net::ERR_NAME_NOT_RESOLVED\n  at somewhere");
    await expect(one.call("nothing")).rejects.toThrow("unknown call nothing");
    // An answer that is not plain data comes back as an error, not as silence.
    await expect(one.call("function")).rejects.toThrow("could not be sent");
    // A call under way when the other side goes is given up.
    const waiting = one.call("add", 1, 1);
    b.close();
    await expect(waiting).rejects.toBeInstanceOf(PeerGone);
    expect(one.alive).toBe(false);
    await expect(one.call("add", 1, 1)).rejects.toBeInstanceOf(PeerGone);
    let closed = 0;
    one.onClose(() => { closed += 1; });
    expect(closed).toBe(1);
  });
});

describe("the peer's questions with a deadline", () => {
  it("are given up then, forgotten here, and their late answers dropped (review #1409)", async () => {
    const [a, b] = channelPair();
    const one = new Peer(a, () => undefined), two = new Peer(b, () => undefined);
    const late: (() => void)[] = [];
    two.handle("slow", () => new Promise<string>((r) => { late.push(() => r("late")); }));
    two.handle("quick", () => "quick");
    for (let i = 0; i < 3; i++) await expect(one.callWithin(20, "slow")).rejects.toThrow("did not answer slow within 0.02 s");
    expect(await one.callWithin(1_000, "quick")).toBe("quick");
    expect(one.waiting).toBe(0);
    for (const answer of late) answer();
    await settle();
    expect(one.waiting).toBe(0);
    expect(await one.call("quick")).toBe("quick");
  });
});

describe("the browser there, driven from here", () => {
  it("starts the browser there with the profile and the ports, and a tab's page is driven by number", async () => {
    const w = world();
    expect(w.worker.running).toBe(false);
    const tab = await w.host.open(YOU, "https://a.example/");
    expect(w.worker.running).toBe(true);
    expect(w.specs).toEqual([CHROME]);
    expect(w.fake.launches[0]!.profileDir).toBe(join(home, "profile"));
    expect(w.fake.launches[0]!.ownPorts!()).toEqual([4711]);
    await settle();
    const page = w.fake.page(0);
    expect(page.navigations).toEqual(["https://a.example/"]);
    expect(page.viewports).toHaveLength(1);
    expect(w.host.page(tab.id)).toBeInstanceOf(RemotePage);
    // Where the page went, and its title, as the browser there says.
    page.change("https://a.example/home", "Home");
    await settle();
    expect(w.host.get(tab.id)).toMatchObject({ url: "https://a.example/home", title: "Home" });
    expect(w.host.page(tab.id)!.url()).toBe("https://a.example/home");
    page.loading(true);
    await settle();
    expect(w.host.get(tab.id)!.loading).toBe(true);
    // A failure there is the same failure here.
    page.navigateError = new Error("net::ERR_NAME_NOT_RESOLVED at https://nowhere.example/");
    await expect(w.host.page(tab.id)!.navigate("https://nowhere.example/")).rejects.toThrow("net::ERR_NAME_NOT_RESOLVED at https://nowhere.example/");
    // A picture's bytes come as they are.
    expect(await w.host.page(tab.id)!.picture!()).toEqual(Buffer.from("picture 1"));
    // The ports as they change.
    w.ports = [4711, 52000];
    await vi.waitFor(() => expect(w.fake.launches[0]!.ownPorts!()).toEqual([4711, 52000]));
  });

  it("frames come here and are acknowledged there; input goes there", async () => {
    const w = world();
    const tab = await w.host.open(YOU, "https://a.example/");
    const events: BrowserEvent[] = [];
    w.host.subscribe(tab.id, { quality: 50, fps: 10 }, (e) => events.push(e));
    await settle();
    const page = w.fake.page(0);
    expect(page.screencasts).toHaveLength(1);
    page.frame(1280, 800, 1280, 800, 7);
    await vi.waitFor(() => expect(events.some((e) => e.type === "frame")).toBe(true));
    await vi.waitFor(() => expect(page.acks).toContain(7));
    await w.host.input(tab.id, "mac", [{ type: "text", text: "hi" }]);
    expect(page.inputs).toEqual([{ method: "Input.insertText", params: { text: "hi" } }]);
  });

  it("a popup is a tab of the same owner's, its opener the very page here; a window's own tab is the person's", async () => {
    const w = world();
    const parent = await w.host.open(CODEX, "https://a.example/");
    await settle();
    const child: FakePage = w.fake.page(0).popup();
    await settle();
    const tabs = w.host.tabsOf(CODEX);
    expect(tabs).toHaveLength(2);
    const childTab = tabs.find((t) => t.id !== parent.id)!;
    expect(await w.host.page(childTab.id)!.opener()).toBe(w.host.page(parent.id));
    expect(child.closed).toBe(false);
    w.fake.browser.appear("https://mine.example/");
    await settle();
    expect(w.host.list().filter((t) => t.owner.kind === "you").map((t) => t.url)).toEqual(["https://mine.example/"]);
  });

  it("the guard there is the host's: an agent's file is refused, a person's allowed one passes", async () => {
    const w = world();
    const agentTab = await w.host.open(CODEX, "https://a.example/");
    const yours = await w.host.open(YOU, "https://b.example/");
    await settle();
    const file = pathToFileURL(join(home, "site", "index.html")).href;
    const agentPage = w.fake.browser.pages.find((p) => p === w.fake.page(0))!;
    expect(await w.fake.browser.guard({ url: file, page: agentPage, navigation: true })).toEqual({ action: "block", reason: AGENT_FILE_REFUSAL });
    expect(await w.fake.browser.guard({ url: file, page: w.fake.page(1), navigation: true })).toEqual({ action: "continue" });
    expect([agentTab.id, yours.id]).toHaveLength(2);
  });

  it("a cookie, a focused field and its fill, a closed page", async () => {
    const w = world();
    const tab = await w.host.open(YOU, "https://a.example/");
    await settle();
    expect(await w.host.setCookie({ name: "sid", value: "1", domain: "a.example", path: "/", secure: true, httpOnly: true, sameSite: "Lax", expires: 0 }, "a.example", false)).toBe(true);
    expect(w.fake.browser.cookies.get("sid")?.value).toBe("1");
    const page = w.fake.page(0);
    page.focused = { frames: ["https://a.example/login"], secret: true };
    const field = await w.host.page(tab.id)!.focusedField!();
    expect(field).toMatchObject({ frames: ["https://a.example/login"], secret: true });
    expect(await field!.insert("value")).toBe(true);
    await field!.release();
    expect(page.fills).toEqual(["value"]);
    expect(page.released).toBe(1);
    await w.host.close(tab.id);
    expect(page.closed).toBe(true);
    expect(w.host.list()).toEqual([]);
    // Closing a page that has gone there is nothing.
    await w.fake.page(0).close();
  });

  it("a tab whose browser dies while it is opened is not opened: no tab of a browser that is gone, its late page let go of (review #1386)", async () => {
    // A page made while the browser dies: refused there, and here when there it came all the same.
    for (const where of ["there", "here"] as const) {
      const w = where === "there" ? world() : null;
      const fake = w?.fake ?? new FakeDriver();
      const host = w?.host ?? new BrowserHost({ driver: fake, profileDir: join(home, "profile"), files: rules, ownPorts: () => [4711], log: () => undefined, mac: true });
      if (!w) cleanups.push(() => host.shutdown());
      await host.open(YOU, "https://a.example/");
      const browser = fake.browser;
      const make = browser.newPage.bind(browser);
      let made!: () => void;
      browser.newPage = async () => { await new Promise<void>((r) => { made = r; }); return make(); };
      const opening = host.open(YOU, "https://b.example/").then(() => null, (err: unknown) => err);
      await vi.waitFor(() => expect(made).toBeTypeOf("function"));
      browser.crash();
      await vi.waitFor(() => expect(host.running).toBe(false));
      made();
      const err = await opening;
      expect(err, where).toBeInstanceOf(BrowserError);
      expect((err as BrowserError).code).toBe("unavailable");
      expect(host.list()).toEqual([]);
      await vi.waitFor(() => expect(browser.pages.at(-1)!.closed).toBe(true));
    }
  });

  it("a tab whose browser dies while it is sized is not opened, and nothing reads a tab that is gone (review #1386)", async () => {
    const w = world();
    await w.host.open(YOU, "https://a.example/");
    const browser = w.fake.browser;
    const make = browser.newPage.bind(browser);
    let sized!: () => void;
    browser.newPage = async () => {
      const page = (await make()) as FakePage;
      const set = page.setViewport.bind(page);
      page.setViewport = async (v, r) => { await new Promise<void>((go) => { sized = go; }); return set(v, r); };
      return page;
    };
    const opening = w.host.open(YOU, "https://b.example/").then(() => null, (err: unknown) => err);
    await vi.waitFor(() => expect(sized).toBeTypeOf("function"));
    browser.crash();
    await vi.waitFor(() => expect(w.host.running).toBe(false));
    sized();
    const err = await opening;
    expect(err).toBeInstanceOf(BrowserError);
    expect((err as BrowserError).code).toBe("unavailable");
    expect(w.host.list()).toEqual([]);
  });

  it("the browser dying there closes the tabs here, as Chrome dying does; the next tab starts it again", async () => {
    const w = world();
    const tab = await w.host.open(YOU, "https://a.example/");
    const events: BrowserEvent[] = [];
    w.host.subscribe(tab.id, { quality: 50, fps: 10 }, (e) => events.push(e));
    w.fake.browser.crash();
    await vi.waitFor(() => expect(w.host.running).toBe(false));
    expect(events.at(-1)).toEqual({ type: "closed", reason: "browser-exited" });
    expect(w.host.list()).toEqual([]);
    await w.host.open(YOU, "https://b.example/");
    expect(w.fake.launches).toHaveLength(2);
  });

  it("the process ending is the browser's ending here, and the agents' connections'; the next tab starts another process", async () => {
    const w = world();
    const tab = await w.host.open(YOU, "https://a.example/");
    const events: BrowserEvent[] = [];
    w.host.subscribe(tab.id, { quality: 50, fps: 10 }, (e) => events.push(e));
    let ended = 0;
    await w.worker.engine({ owner: CODEX, outputDir: home, send: () => undefined, ended: () => { ended += 1; } });
    w.sides[0]!.close();
    await vi.waitFor(() => expect(w.host.running).toBe(false));
    expect(events.at(-1)).toEqual({ type: "closed", reason: "browser-exited" });
    expect(ended).toBe(1);
    expect(w.worker.running).toBe(false);
    await w.host.open(YOU, "https://b.example/");
    expect(w.sides).toHaveLength(2);
    expect(w.fake.launches).toHaveLength(2);
  });

  it("stopping it closes the browser there, and nothing starts it again", async () => {
    const w = world();
    await w.host.open(YOU, "https://a.example/");
    await w.worker.stop();
    expect(w.fake.browser.closed).toBe(true);
    expect(w.worker.running).toBe(false);
    await expect(w.worker.driver(async () => CHROME).launch({ profileDir: home, guard: async () => ({ action: "continue" }) })).rejects.toThrow("stopped");
  });
});

describe("shutting it down", () => {
  it("is bounded, and done once: a browser whose start is never answered, in a process that answers nothing, is given up with the process (review #1384)", async () => {
    const sides: Channel[] = [];
    const worker = new BrowserWorker({ log: () => undefined, stopMs: 50, start: () => { const [service, side] = channelPair(); sides.push(side); return service; } });
    const browser = sharedBrowser({ home: mkdtempSync(join(home, "shut-")), userHome: home, protected: rules.protected, ownPorts: () => [], worker, closeMs: 50,
      own: { name: "codex.x1", forwarder: { start: async () => ({ server: "http://127.0.0.1:1", username: "a", password: "b" }) } } });
    const opening = browser.host.open(YOU, "https://a.example/").then(() => null, (err: unknown) => err);
    await vi.waitFor(() => expect(worker.running).toBe(true));
    let ended = false;
    sides[0]!.onClose(() => { ended = true; });
    const started = Date.now();
    const first = browser.shutdown();
    expect(browser.shutdown()).toBe(first);
    await first;
    expect(Date.now() - started).toBeLessThan(2_000);
    expect(worker.running).toBe(false);
    await vi.waitFor(() => expect(ended).toBe(true));
    expect(await opening).toBeInstanceOf(BrowserError);
    await expect(worker.driver(async () => CHROME).launch({ profileDir: home, guard: async () => ({ action: "continue" }) })).rejects.toThrow("stopped");
  });

  it("within its budget: a start that fails late, then a process that never answers its stop, given up with it (review #1396)", async () => {
    const worker = new BrowserWorker({ log: () => undefined, stopMs: 60_000, start: () => {
      const [service, side] = channelPair();
      const there = new Peer(side, () => undefined);
      there.handle("launch", async () => { await new Promise((r) => setTimeout(r, 150)); throw new Error("no browser here"); });
      there.handle("stop", () => new Promise(() => undefined));
      return service;
    } });
    const browser = sharedBrowser({ home: mkdtempSync(join(home, "shut-")), userHome: home, protected: rules.protected, ownPorts: () => [], worker, closeMs: 200,
      own: { name: "codex.x2", forwarder: { start: async () => ({ server: "http://127.0.0.1:1", username: "a", password: "b" }) } } });
    const opening = browser.host.open(YOU, "https://a.example/").then(() => null, (err: unknown) => err);
    await vi.waitFor(() => expect(worker.running).toBe(true));
    const started = Date.now();
    await browser.shutdown();
    // Its 0.2 s to close in order (the start's failure came within them), then as long again at most for the process.
    expect(Date.now() - started).toBeLessThan(700);
    expect(worker.running).toBe(false);
    expect(await opening).toBeInstanceOf(BrowserError);
  });

  it("the tabs and the browser are closed though the agents' sessions are not (review #1397)", async () => {
    const worker = new BrowserWorker({ log: () => undefined, start: () => {
      const [service, side] = channelPair();
      serveBrowser(new Peer(side, () => undefined), { driver: () => new FakeDriver(), engine: (tabs) => fakeEngine(tabs, [], { count: 0, on: null, atCall: [] }), log: () => undefined });
      return service;
    } });
    const browser = sharedBrowser({ home: mkdtempSync(join(home, "shut-")), userHome: home, protected: rules.protected, ownPorts: () => [], worker,
      own: { name: "codex.x3", forwarder: { start: async () => ({ server: "http://127.0.0.1:1", username: "a", password: "b" }) } } });
    await browser.host.open(YOU, "https://a.example/");
    vi.spyOn(browser.agents, "shutdown").mockRejectedValueOnce(new Error("EACCES"));
    const said = vi.spyOn(console, "error").mockImplementation(() => undefined);
    await browser.shutdown();
    expect(said.mock.calls.map((c) => String(c[0]))).toContain("browser: the agents' sessions did not close in order: EACCES");
    said.mockRestore();
    expect(browser.host.list()).toEqual([]);
    expect(browser.host.running).toBe(false);
    await expect(browser.host.open(YOU, "https://b.example/")).rejects.toBeInstanceOf(BrowserError);
    expect(worker.running).toBe(false);
  });

  it("waits for a process that let go of its channel and stays, beside the one started after it (review #1405)", async () => {
    const script = join(home, "let-go-stay.mjs");
    writeFileSync(script, 'process.on("SIGTERM", () => undefined); process.on("message", () => { process.disconnect(); setTimeout(() => undefined, 30_000); });\n');
    const alive = (pid: number): boolean => { try { process.kill(pid, 0); return true; } catch { return false; } };
    let pid = 0;
    let starts = 0;
    const worker = new BrowserWorker({ log: () => undefined, start: () => {
      if (starts++ === 0) {
        const child = fork(script, [], { serialization: "advanced", stdio: ["ignore", "inherit", "inherit", "ipc"], execArgv: [] });
        pid = child.pid!;
        cleanups.push(() => { if (alive(pid)) process.kill(pid, "SIGKILL"); });
        // Not ended by itself within the test: only the shutdown ends it (it does not heed SIGTERM).
        return processChannel(child, "browser", { log: () => undefined, letGoMs: 60_000, killAfterMs: 300 });
      }
      const [service, side] = channelPair();
      serveBrowser(new Peer(side, () => undefined), { driver: () => new FakeDriver(), engine: (tabs) => fakeEngine(tabs, [], { count: 0, on: null, atCall: [] }), log: () => undefined });
      return service;
    } });
    const browser = sharedBrowser({ home: mkdtempSync(join(home, "shut-")), userHome: home, protected: rules.protected, ownPorts: () => [], worker,
      own: { name: "codex.x4", forwarder: { start: async () => ({ server: "http://127.0.0.1:1", username: "a", password: "b" }) } } });
    expect(await browser.host.open(YOU, "https://a.example/").then(() => null, (err: unknown) => err)).toBeInstanceOf(BrowserError);
    await browser.host.open(YOU, "https://b.example/");
    expect(starts).toBe(2);
    expect(alive(pid)).toBe(true);
    await browser.shutdown();
    expect(alive(pid)).toBe(false);
    expect(worker.running).toBe(false);
  });

  it("in order when it answers: the browser there is closed before its process ends", async () => {
    const w = world();
    await w.host.open(YOU, "https://a.example/");
    await w.host.shutdown();
    expect(w.fake.browser.closed).toBe(true);
    await w.worker.stop();
    expect(w.worker.running).toBe(false);
  });
});

describe("the agents' engine there", () => {
  it("knows the host's tabs as they open, are held and close, and its page there; answers the bridge's questions", async () => {
    const w = world();
    const sent: JsonRpcMessage[] = [];
    const conn = await w.worker.engine({ owner: CODEX, outputDir: home, send: (m) => sent.push(m) });
    const mirror = w.mirrors[0]!;
    const seen: string[] = [];
    mirror.watch((ev) => seen.push(ev.type));
    const tab = await w.host.open(CODEX, "https://a.example/");
    await settle();
    expect(mirror.tabsOf(CODEX).map((t) => t.id)).toEqual([tab.id]);
    expect(mirror.page(tab.id)).toBe(w.fake.page(0));
    expect(await conn.currentTab()).toBe(tab.id);
    expect(await conn.tabAt(1)).toBeNull();
    expect(await conn.box("e1")).toEqual({ x: 1, y: 2, width: 3, height: 4 });
    expect(await conn.settle!()).toEqual([]);
    expect(await conn.bodiless!(tab.id)).toBeNull();
    conn.receive({ jsonrpc: "2.0", id: 1, method: "tools/list" });
    await vi.waitFor(() => expect(sent).toEqual([{ jsonrpc: "2.0", id: 1, result: { echo: null } }]));
    w.host.take(tab.id, "phone-1");
    w.host.release(tab.id, "phone-1");
    await w.host.close(tab.id);
    await settle();
    expect(seen).toEqual(["opened", "held", "held", "closed"]);
    expect(mirror.tabsOf(CODEX)).toEqual([]);
    await conn.close();
    expect(w.conns[0]!.closed).toBe(true);
  });

  it("a tab the engine opens is opened by the host, under the agent's name, and known there before the opening is answered", async () => {
    const w = world();
    const sent: JsonRpcMessage[] = [];
    const conn = await w.worker.engine({ owner: CODEX, outputDir: home, send: (m) => sent.push(m) });
    conn.receive({ jsonrpc: "2.0", id: 2, method: "open" });
    await vi.waitFor(() => expect(sent).toHaveLength(1));
    const { tab, known } = sent[0]!.result as { tab: string; known: boolean };
    expect(known).toBe(true);
    expect(w.host.get(tab)?.owner).toEqual(CODEX);
  });
});

describe("the bridge in front of the engine there", () => {
  /** The bridge on the world's engine, an agent's tab open, and a connection of its. */
  async function bridged() {
    const w = world();
    const agents = new BrowserAgents({ host: w.host, engine: w.worker.engine, dir: realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-worker-agents-"))), log: () => undefined });
    cleanups.push(() => agents.shutdown());
    const tab = await w.host.open(CODEX, "https://a.example/");
    await settle();
    const session = agents.mint(CODEX);
    const sent: JsonRpcMessage[] = [];
    const conn = await agents.connect(session.id, session.token, (m) => sent.push(m));
    const call = (id: number, name: string): Promise<JsonRpcMessage> => {
      conn.receive({ jsonrpc: "2.0", id, method: "tools/call", params: { name, arguments: {} } });
      return vi.waitFor(() => { const answer = sent.find((m) => m.id === id); if (!answer) throw new Error("no answer yet"); return answer; });
    };
    const handed = () => w.conns.flatMap((c) => c.received).filter((m) => m.method === "tools/call");
    return { w, tab: tab.id, call, handed };
  }

  it("a take while any of the bridge's questions before the call is handed over is on its way across sends the call back to waiting (review #1387)", async () => {
    const plain = await bridged();
    plain.w.asks.count = 0;
    await plain.call(1, "browser_click");
    const asks = plain.w.asks.atCall[0]!;
    expect(asks).toBeGreaterThanOrEqual(2);
    for (let at = 1; at <= asks; at += 1) {
      const { w, tab, call, handed } = await bridged();
      w.asks.count = 0;
      w.asks.on = (n) => { if (n === at) w.host.take(tab, "phone-1"); };
      const answered = call(1, "browser_click");
      await new Promise((r) => setTimeout(r, 30));
      expect(handed(), `taken at question ${at} of ${asks}`).toEqual([]);
      w.host.release(tab, "phone-1");
      expect((await answered).result).not.toHaveProperty("isError");
      expect(handed()).toHaveLength(1);
    }
  });
});

describe("Playwright's copy, named across", () => {
  it("the bundled one and an installed one are named by their folder and found again", () => {
    expect(copyOf(copyRef(bundledPlaywright()))!.dir).toBe(bundledPlaywright().dir);
    const folder = fakePlaywright("1.64.0", "ok");
    const copy = playwrightIn(folder)!;
    expect(copyRef(copy)).toEqual({ from: "installed", dir: copy.dir });
    expect(copyOf(copyRef(copy))!.dir).toBe(copy.dir);
  });
});

/** A playwright-core of its own, in an update's folder: loading it writes the loading process's id beside it.
 *  `ok`: it has the agents' tools; `bare`: it has not; `stuck`: loading it never ends. */
function fakePlaywright(version: string, kind: "ok" | "bare" | "stuck"): string {
  const folder = mkdtempSync(join(home, "update-"));
  const pkg = join(folder, "node_modules", "playwright-core");
  mkdirSync(join(pkg, "lib"), { recursive: true });
  writeFileSync(join(pkg, "package.json"), JSON.stringify({ name: "playwright-core", version, main: "index.js" }));
  const stamp = `require("node:fs").writeFileSync(${JSON.stringify(join(folder, "loaded-by"))}, String(process.pid));`;
  const stuck = kind === "stuck" ? "Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 60000);" : "";
  writeFileSync(join(pkg, "index.js"), `${stamp}${stuck}module.exports = { firefox: {} };`);
  writeFileSync(join(pkg, "lib", "coreBundle.js"), kind === "bare" ? "module.exports = {};" : "module.exports = { tools: { createConnection: async () => ({ close: async () => undefined }) } };");
  return folder;
}

const loadedBy = (folder: string): number => Number(readFileSync(join(folder, "loaded-by"), "utf8"));
const alive = (pid: number): boolean => { try { process.kill(pid, 0); return true; } catch { return false; } };

describe("the real process", () => {
  it("one that lets go of its channel and stays: what was asked of it is given up then, and it is ended a moment later (review #1389)", async () => {
    const script = join(home, "let-go.mjs");
    writeFileSync(script, 'process.on("message", () => { process.disconnect(); setTimeout(() => undefined, 10_000); });\n');
    const child = fork(script, [], { serialization: "advanced", stdio: ["ignore", "inherit", "inherit", "ipc"], execArgv: [] });
    const exited = new Promise<number>((r) => child.once("exit", () => r(Date.now())));
    cleanups.push(() => { child.kill("SIGKILL"); });
    const lines: string[] = [];
    const channel = processChannel(child, "browser", { log: (line) => lines.push(line), letGoMs: 100, killAfterMs: 1_000 });
    const peer = new Peer(channel, () => undefined);
    const started = Date.now();
    await expect(peer.call("launch")).rejects.toBeInstanceOf(PeerGone);
    expect(Date.now() - started).toBeLessThan(1_000);
    expect(peer.alive).toBe(false);
    await expect(peer.call("launch")).rejects.toBeInstanceOf(PeerGone);
    expect(await exited - started).toBeLessThan(3_000);
    expect(lines).toEqual(["browser: its process let go of its channel; it is ended"]);
    await channel.close();
  });

  it("stopping it resolves once it has exited", async () => {
    const channel = forkBrowserProcess("browser", { execArgv: TSX, log: () => undefined });
    const peer = new Peer(channel, () => undefined);
    await expect(peer.call("engine.currentTab", 1)).rejects.toThrow("the agent's connection is closed");
    expect(alive(channel.pid!)).toBe(true);
    await peer.close();
    expect(alive(channel.pid!)).toBe(false);
    await peer.close();
  }, 30_000);

  it("starts under tsx, and the agents' Playwright MCP answers from it", async () => {
    const worker = new BrowserWorker({ start: () => forkBrowserProcess("browser", { execArgv: TSX, log: () => undefined }), log: () => undefined });
    cleanups.push(() => worker.stop());
    const sent: JsonRpcMessage[] = [];
    const out = mkdtempSync(join(home, "agent-"));
    const opts: EngineOptions = { owner: CODEX, outputDir: out, send: (m) => sent.push(m) };
    const conn = await worker.engine(opts);
    conn.receive({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "1" } } });
    await vi.waitFor(() => expect(sent.find((m) => m.id === 1)).toBeDefined(), { timeout: 20_000 });
    conn.receive({ jsonrpc: "2.0", method: "notifications/initialized" });
    conn.receive({ jsonrpc: "2.0", id: 2, method: "tools/list" });
    await vi.waitFor(() => expect(sent.find((m) => m.id === 2)).toBeDefined(), { timeout: 20_000 });
    const tools = ((sent.find((m) => m.id === 2)!.result as { tools: { name: string }[] }).tools).map((t) => t.name);
    expect(tools).toContain("browser_navigate");
    expect(await conn.currentTab()).toBeNull();
    await conn.close();
  }, 40_000);

  it("an engine check loads the new Playwright in a process of its own, never here, and that process is gone after", async () => {
    const check = selfCheckApart(mkdtempSync(join(home, "engine-")), { start: () => forkBrowserProcess("check", { execArgv: TSX, log: () => undefined }) });
    const good = fakePlaywright("1.64.1", "ok");
    expect(await check({ camoufox: null, playwright: good }, new AbortController().signal)).toEqual({ ok: true });
    const pid = loadedBy(good);
    expect(pid).not.toBe(process.pid);
    await vi.waitFor(() => expect(alive(pid)).toBe(false), { timeout: 5_000 });
    const bare = fakePlaywright("1.64.2", "bare");
    expect(await check({ camoufox: null, playwright: bare }, new AbortController().signal)).toEqual({ ok: false, reason: "自检未通过：Playwright：这一版没有 agent 的浏览器工具所需的接口。" });
    expect(loadedBy(bare)).not.toBe(process.pid);
    // Back to the bundled one: checked there too.
    expect(await check({ camoufox: null, playwright: null, bundled: true }, new AbortController().signal)).toEqual({ ok: true });
  }, 60_000);

  it("a check that is cancelled, or does not end in time, has its process ended", async () => {
    const root = mkdtempSync(join(home, "engine-"));
    const start = () => forkBrowserProcess("check", { execArgv: TSX, log: () => undefined });
    const stuck = fakePlaywright("1.64.3", "stuck");
    const cancel = new AbortController();
    const cancelled = selfCheckApart(root, { start, graceMs: 200 })({ camoufox: null, playwright: stuck }, cancel.signal);
    await vi.waitFor(() => expect(() => loadedBy(stuck)).not.toThrow(), { timeout: 20_000 });
    cancel.abort();
    expect(await cancelled).toEqual({ ok: false, reason: "自检未通过：已取消。" });
    await vi.waitFor(() => expect(alive(loadedBy(stuck))).toBe(false), { timeout: 5_000 });
    const late = fakePlaywright("1.64.4", "stuck");
    expect(await selfCheckApart(root, { start, checkMs: 4_000 })({ camoufox: null, playwright: late }, new AbortController().signal))
      .toEqual({ ok: false, reason: "自检未通过：4 秒内没有做完。" });
    await vi.waitFor(() => expect(alive(loadedBy(late))).toBe(false), { timeout: 5_000 });
  }, 60_000);

  it("handles worker unhandled rejections by logging Playwright's own and failing fast on others (#1368 step 2)", () => {
    const lines: string[] = [];
    let fatal = 0;
    const pwErr = new Error("Download refused\nextra line");
    pwErr.stack = "Error: Download refused\n    at /x/node_modules/playwright-core/lib/client/download.js:12:5";
    handleWorkerRejection(pwErr, (l) => lines.push(l), () => { fatal += 1; });
    expect(fatal).toBe(0);
    expect(lines).toEqual(["browser: Playwright MCP: Download refused"]);

    const other = new Error("unexpected worker bug");
    other.stack = "Error: unexpected worker bug\n    at /x/src/browser/worker/serve.ts:10:1";
    handleWorkerRejection(other, (l) => lines.push(l), () => { fatal += 1; });
    expect(fatal).toBe(1);
    expect(lines[1]).toContain("browser process: unhandled rejection:");
  });

  it("recycles the browser worker process so the next use starts a fresh PID (#1368 step 2)", async () => {
    const pids: number[] = [];
    const worker = new BrowserWorker({
      start: () => {
        const ch = forkBrowserProcess("browser", { execArgv: TSX, log: () => undefined });
        if (ch.pid) pids.push(ch.pid);
        return ch;
      },
      log: () => undefined,
    });
    cleanups.push(() => worker.stop());
    const ended = vi.fn();
    const out1 = mkdtempSync(join(home, "agent-r1-"));
    const conn1 = await worker.engine({ owner: CODEX, outputDir: out1, send: () => undefined, ended });
    expect(pids).toHaveLength(1);
    expect(alive(pids[0]!)).toBe(true);
    expect(worker.running).toBe(true);

    await worker.recycle();
    expect(worker.running).toBe(false);
    expect(alive(pids[0]!)).toBe(false);
    expect(ended).toHaveBeenCalledTimes(1);

    const sent: JsonRpcMessage[] = [];
    const out2 = mkdtempSync(join(home, "agent-r2-"));
    const conn2 = await worker.engine({ owner: CODEX, outputDir: out2, send: (m) => sent.push(m) });
    expect(pids).toHaveLength(2);
    expect(pids[1]).not.toBe(pids[0]);
    expect(alive(pids[1]!)).toBe(true);
    conn2.receive({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "1" } } });
    await vi.waitFor(() => expect(sent.find((m) => m.id === 1)).toBeDefined(), { timeout: 20_000 });
    await conn1.close();
    await conn2.close();
  }, 40_000);
});

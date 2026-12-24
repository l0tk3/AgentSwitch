/** A profile's own browser (docs/profiles-v0.md §5.1, §5.5): one beside the shared browser for each profile but the
 *  Mac's own, with its own folder, state and fingerprint, everything it sends through the profile's forwarder — its
 *  proxy when it has one, straight out when it has none; served like the shared one under its own address; the place
 *  a web address the agent asks the system to open is opened in. */

import { spawn } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { Hono } from "hono";
import { mountBrowser, mountProfileBrowsers } from "../src/api/browser.js";
import { LocalAuth } from "../src/api/localAuth.js";
import { listenLocal } from "../src/daemon.js";
import { exitKey, profileBrowserSpec, profileOfKey } from "../src/api/profiles.js";
import { ProfileStore } from "../src/profiles/store.js";
import type { ApiDeps } from "../src/api/shared.js";
import { markRemote } from "../src/core/caller.js";
import { ProfileBrowsers } from "../src/browser/fleet.js";
import type { ProxySetting } from "../src/browser/identity.js";
import { sharedBrowser, type SharedBrowser } from "../src/browser/setup.js";
import { mountLive } from "../src/api/live.js";
import { mountTerminals } from "../src/api/terminals.js";
import { ExitError } from "../src/browser/exits.js";
import { TerminalError } from "../src/terminals/host.js";
import { agentLauncher, openInProfileBrowser } from "../src/terminals/launch.js";
import { FakeDriver } from "./fakeBrowser.js";

/** A store with nothing under way, as the live snapshot reads it. */
const liveStore = () => ({ pendingApprovals: () => [], unfinishedTasks: () => [], tasksUpdatedSince: () => [] }) as never;

const closers: (() => unknown)[] = [];
afterEach(async () => { for (const c of closers.splice(0)) await c(); });

function world() {
  const home = mkdtempSync(join(tmpdir(), "agentswitch-profile-browser-"));
  const driver = new FakeDriver();
  const options = { home, userHome: home, driver, ownPorts: () => [4711], protected: { roots: [], exempt: [] } };
  // The profiles there are, by key, each with its proxy (null: it has none of its own).
  const proxies: Record<string, ProxySetting | null> = { "claude-code.abc123def0": { server: "http://proxy.example:8080" }, "claude-code.plain00000": null };
  const asked: string[] = [];
  const made: SharedBrowser[] = [];
  /** What each browser was given to send its traffic through, by key (the made-up driver does not start it itself). */
  const through: Record<string, { start(): Promise<unknown> }> = {};
  const fleet = new ProfileBrowsers((key, forwarder) => { const b = sharedBrowser({ ...options, own: { name: key, forwarder } }); made.push(b); through[key] = forwarder; return b; },
    { address: async (key, proxy) => { asked.push(`${key} ${proxy?.server ?? "direct"}`); return { server: "http://127.0.0.1:50123", username: "agentswitch", password: "pw" }; } },
    (key) => (key in proxies ? { proxy: proxies[key]! } : null));
  const shared = sharedBrowser(options);
  closers.push(() => fleet.stop(), () => shared.host.shutdown());
  return { home, driver, fleet, shared, proxies, asked, made, through };
}

describe("a profile's own browser", () => {
  it("is made once for a profile, anew when its proxy changes or is taken away, and not at all for what is no profile", async () => {
    const { fleet, proxies, made } = world();
    const key = "claude-code.abc123def0";
    expect(fleet.get(key)).toBeNull();
    const first = fleet.of(key);
    expect(first).not.toBeNull();
    expect(fleet.of(key)).toBe(first);
    expect(fleet.get(key)).toBe(first);
    expect(fleet.of("claude-code.0000000000")).toBeNull();
    // Another proxy: the browser made for the old one is not used again.
    proxies[key] = { server: "socks5://10.0.0.2:1080" };
    const second = fleet.of(key);
    expect(second).not.toBe(first);
    expect(made).toHaveLength(2);
    // The proxy taken away: its browser is made anew once more — what it sends is not to go the old way.
    proxies[key] = null;
    const third = fleet.of(key);
    expect(third).not.toBeNull();
    expect(third).not.toBe(second);
    expect(fleet.of(key)).toBe(third);
    expect(made).toHaveLength(3);
    // The profile removed: its browser goes with it.
    delete proxies[key];
    expect(fleet.of(key)).toBeNull();
    expect(fleet.get(key)).toBeNull();
    expect(fleet.keys()).toEqual([]);
  });

  it("is there for a profile without a proxy too: folder, sign-ins, fingerprint and tabs of its own, straight out", async () => {
    const { fleet, shared, driver, home, asked, through } = world();
    const work = fleet.of("claude-code.abc123def0")!, plain = fleet.of("claude-code.plain00000")!;
    expect(plain).not.toBeNull();
    expect(plain).not.toBe(work);
    const you = { kind: "you" as const, id: "you", label: "You" };
    const mine = await plain.host.open(you, "https://claude.ai/login");
    await work.host.open(you, "https://claude.ai/login");
    await shared.host.open(you, "https://claude.ai/");
    // Three browsers, three folders: what is signed in to in one (cookies, storage) is not in the others.
    expect(driver.launches.map((l) => l.profileDir.replace(home, ""))).toEqual(["/browser-profiles/claude-code.plain00000", "/browser-profiles/claude-code.abc123def0", "/browser-profiles/main"]);
    // Each is given its own forwarder: the profile's proxy behind one, nothing behind the other.
    await through["claude-code.plain00000"]!.start();
    await through["claude-code.abc123def0"]!.start();
    expect(asked).toEqual(["claude-code.plain00000 direct", "claude-code.abc123def0 http://proxy.example:8080"]);
    // A fingerprint each, kept with the profile's own state; none is the shared browser's.
    const prints = [plain, work, shared].map((b) => JSON.stringify(b.identity.config()));
    expect(new Set(prints).size).toBe(3);
    expect(existsSync(join(home, "browser", "of", "claude-code.plain00000", "identity.json"))).toBe(true);
    expect(existsSync(join(home, "browser", "of", "claude-code.abc123def0", "identity.json"))).toBe(true);
    // Made once and kept: the same profile is the same browser to a site the next time.
    expect(JSON.stringify(sharedBrowser({ home, userHome: home, driver, ownPorts: () => [], protected: { roots: [], exempt: [] },
      own: { name: "claude-code.plain00000", forwarder: { start: async () => ({ server: "http://127.0.0.1:1", username: "a", password: "b" }) } } }).identity.config())).toBe(prints[0]);
    // Neither knows the other's tabs.
    expect(work.host.get(mine.id)).toBeNull();
    expect(shared.host.get(mine.id)).toBeNull();
  });

  it("has its own folder and state beside the shared browser's, and is started through the profile's forwarder", async () => {
    const { fleet, shared, driver, home } = world();
    const own = fleet.of("claude-code.abc123def0")!;
    const mine = await own.host.open({ kind: "you", id: "you", label: "You" }, "https://claude.ai/login");
    await shared.host.open({ kind: "you", id: "you", label: "You" }, "https://example.com/");
    expect(driver.launches.map((l) => l.profileDir.replace(home, ""))).toEqual(["/browser-profiles/claude-code.abc123def0", "/browser-profiles/main"]);
    // Each lists its own tabs; neither knows the other's.
    expect(own.host.list().map((t) => t.url)).toEqual(["https://claude.ai/login"]);
    expect(shared.host.list().map((t) => t.url)).toEqual(["https://example.com/"]);
    expect(shared.host.get(mine.id)).toBeNull();
    own.audit.record({ tab: mine.id, action: "open", via: "test" });
    expect(existsSync(join(home, "browser", "of", "claude-code.abc123def0", "audit.jsonl"))).toBe(true);
    expect(existsSync(join(home, "browser", "audit.jsonl"))).toBe(false);
    // The shared one has no window unless it is Camoufox with windows; a profile's shows when the service has windows.
    expect([shared.visible(), own.visible()]).toEqual([false, false]);
    const windowed = sharedBrowser({ home, userHome: home, driver, ownPorts: () => [], protected: { roots: [], exempt: [] }, headless: false, own: { name: "x", forwarder: { start: async () => ({ server: "http://127.0.0.1:1", username: "a", password: "b" }) } } });
    expect(windowed.visible()).toBe(true);
  });

  it("has a fingerprint of its own, in the time zone where the profile's proxy lets traffic out", () => {
    const { home, driver, shared } = world();
    let zone: string | null = "Asia/Tokyo";
    const make = (name: string) => sharedBrowser({ home, userHome: home, driver, ownPorts: () => [], protected: { roots: [], exempt: [] },
      own: { name, forwarder: { start: async () => ({ server: "http://127.0.0.1:1", username: "a", password: "b" }) }, zone: () => zone } });
    const one = make("claude-code.aaaaaaaaaa"), two = make("claude-code.bbbbbbbbbb");
    // What Camoufox would be started with: each profile's own, kept in its own state, and not the shared browser's.
    expect(one.identity.config().timezone).toBe("Asia/Tokyo");
    expect(JSON.stringify(one.identity.config())).not.toBe(JSON.stringify(two.identity.config()));
    expect(existsSync(join(home, "browser", "of", "claude-code.aaaaaaaaaa", "identity.json"))).toBe(true);
    expect(shared.identity.config().timezone).toBeUndefined();
    // The exit found elsewhere now, or not known: the next start is in that zone, or in this Mac's own.
    zone = "America/Los_Angeles";
    expect(one.identity.launchConfig().timezone).toBe("America/Los_Angeles");
    zone = null;
    expect(one.identity.config().timezone).toBeUndefined();
  });

  it("is served like the shared one under its own address, the agents' bridge included", async () => {
    const { fleet, shared } = world();
    const key = "claude-code.abc123def0";
    const app = new Hono();
    let defaultProxy = false;
    const profiles = { all: () => ({ "claude-code": { current: "default", creatable: true, profiles: [
      { id: "default", name: "Default", kind: "subscription", createdAt: 0, ...(defaultProxy ? { proxy: { server: "http://proxy.example:8080" } } : {}) },
      { id: "abc123def0", name: "cwork1", kind: "subscription", createdAt: 1, proxy: { server: "http://proxy.example:8080", sealed: true }, exit: { ip: "203.0.113.9", place: "Tokyo", timezone: "Asia/Tokyo", checkedAt: 2 } },
      { id: "plain00000", name: "Plain", kind: "subscription", createdAt: 3 }] }, codex: { current: "default", creatable: false, profiles: [{ id: "default", name: "Default", kind: "subscription", createdAt: 0 }] } }) };
    const deps = { browser: shared, profileBrowsers: fleet, profiles, sseHeartbeatMs: 20 } as unknown as ApiDeps;
    mountBrowser(app, deps);
    mountProfileBrowsers(app, deps);
    // The browsers there are: the shared one, then one for each profile but the Mac's own — not yet started.
    const listedFirst = await (await app.request("/browsers")).json() as { browsers: unknown[] };
    expect(listedFirst.browsers).toEqual([{ key: null, name: "Shared", running: false },
      { key, name: "cwork1", agent: "claude-code", exit: { ip: "203.0.113.9", place: "Tokyo" }, running: false },
      // One without a proxy has a browser of its own too (§5.5).
      { key: "claude-code.plain00000", name: "Plain", agent: "claude-code", running: false }]);
    // A paired phone is told too, and may look into a profile's browser as it may into the shared one.
    expect((await app.request("/browsers", {}, markRemote({}, { deviceId: "phone" }))).status).toBe(200);
    defaultProxy = true;
    expect((await (await app.request("/browsers")).json()).browsers).toContainEqual({ key: "claude-code.default", name: "Default", agent: "claude-code", running: false });
    defaultProxy = false;
    // Asked for by its address it is there (made, not started): an empty list, as the shared one's before its first tab.
    expect(await (await app.request(`/profile-browser/${key}/browser/tabs`)).json()).toMatchObject({ running: false, groups: [] });
    expect((await app.request(`/profile-browser/${key}/browser/tabs`, {}, markRemote({}, { deviceId: "phone" }))).status).toBe(200);
    expect((await app.request(`/profile-browser/${key}/browser/identity`, {}, markRemote({}, { deviceId: "phone" }))).status).toBe(403);
    // The shared browser's proxy is a phone's to set (browser-v0 §7.6); this one's follows its profile, and none of its identity is.
    expect((await app.request(`/profile-browser/${key}/browser/identity/restart`, { method: "POST" }, markRemote({}, { deviceId: "phone" }))).status).toBe(403);
    expect((await app.request(`/profile-browser/${key}/browser/identity`, { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ fingerprint: "new" }) }, markRemote({}, { deviceId: "phone" }))).status).toBe(403);
    const own = fleet.of(key)!;
    await own.host.open({ kind: "you", id: "you", label: "You" }, "https://claude.ai/login");
    const listed = await (await app.request(`/profile-browser/${key}/browser/tabs`)).json() as { running: boolean; groups: { tabs: { url: string }[] }[] };
    expect(listed.groups.flatMap((g) => g.tabs.map((t) => t.url))).toEqual(["https://claude.ai/login"]);
    expect(((await (await app.request("/browser/tabs")).json()) as { groups: unknown[] }).groups).toEqual([]);
    // A tab opened through its address is its own.
    const opened = await app.request(`/profile-browser/${key}/browser/tabs`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ url: "https://console.anthropic.com/" }) });
    expect(opened.status).toBe(201);
    expect(own.host.list()).toHaveLength(2);
    expect(shared.host.list()).toHaveLength(0);
    expect((await app.request("/profile-browser/claude-code.nope000000/browser/tabs")).status).toBe(404);
    expect(((await (await app.request("/browsers")).json()) as { browsers: { running: boolean }[] }).browsers[1]!.running).toBe(true);
    // Its identity is its own (a fingerprint); its proxy is the profile's and is not changed from here.
    expect((await (await app.request(`/profile-browser/${key}/browser/identity`)).json()) as { proxy: unknown }).toMatchObject({ proxy: null });
    const put = (body: unknown) => app.request(`/profile-browser/${key}/browser/identity`, { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    expect(await (await put({ proxy: { server: "http://other.example:1" } })).json()).toEqual({ error: expect.stringContaining("跟着它的配置") });
    expect((await put({ proxy: null })).status).toBe(409);
    expect((await app.request("/profile-browser/Bad Key/browser/tabs")).status).toBe(404);
    // The local listener lets its agents' bridge through as it does the shared browser's — and nothing else of it.
    const auth = new LocalAuth("local-token-0123456789abcdefghijklmnopqrstuv");
    const open = (path: string, method = "GET") => auth.check(new Request(`http://127.0.0.1:4711${path}`, { method })) === null;
    expect([open(`/profile-browser/${key}/browser/agent/mcp`), open(`/profile-browser/${key}/browser/agent/mcp/c-1`, "POST"), open("/terminals/open", "POST")]).toEqual([true, true, true]);
    expect([open(`/profile-browser/${key}/browser/tabs`), open(`/profile-browser/${key}/browser/tabs`, "POST"), open("/terminals/open"), open("/profile-browser/x/../browser/agent/mcp")]).toEqual([false, false, false, false]);
  });

  it("is not started while its profile's proxy lets nothing out", async () => {
    const { fleet, shared } = world();
    const key = "claude-code.abc123def0";
    let down = true;
    const exits: string[] = [];
    const deps = { browser: shared, profileBrowsers: fleet, sseHeartbeatMs: 20,
      exits: { check: async () => { if (down) throw new ExitError("经这个代理连不出去（the proxy answered 502）。"); return { ip: "203.0.113.9", place: "Tokyo", timezone: "Asia/Tokyo" }; } },
      profiles: { all: () => ({}), proxyOf: () => ({ server: "http://proxy.example:8080" }), nameOf: () => "cwork1", setExit: (_a: string, _i: string, exit: { ip: string } | null) => { exits.push(exit?.ip ?? "none"); } } } as unknown as ApiDeps;
    const app = new Hono();
    mountProfileBrowsers(app, deps);
    const open = () => app.request(`/profile-browser/${key}/browser/tabs`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ url: "https://claude.ai/" }) });
    // Its first tab would start it: the proxy is asked first, and says no.
    const refused = await open();
    expect([refused.status, await refused.json()]).toEqual([502, { error: "配置 cwork1 的代理没有通，浏览器没有开：经这个代理连不出去（the proxy answered 502）。" }]);
    expect(fleet.get(key)!.host.running).toBe(false);
    // The list is still read (nothing is started by reading it).
    expect((await app.request(`/profile-browser/${key}/browser/tabs`)).status).toBe(200);
    down = false;
    expect((await open()).status).toBe(201);
    expect(exits).toEqual(["none", "203.0.113.9"]);
    // Running, it is not asked again for every tab.
    down = true;
    expect((await open()).status).toBe(201);
  });

  it("is named by a key that says whose it is", () => {
    expect(exitKey("claude-code", "abc123def0")).toBe("claude-code.abc123def0");
    expect(profileOfKey("claude-code.abc123def0")).toEqual({ agent: "claude-code", id: "abc123def0" });
    expect([profileOfKey("nobody.abc123def0"), profileOfKey("claude-code"), profileOfKey("")]).toEqual([null, null, null]);
  });

  it("includes non-Default API-only profiles (e.g. agy/opencode/pi) that have no agent home folder or proxy (#5298)", () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-profile-spec-"));
    const store = new ProfileStore({ home, userHome: home });
    const agy = store.create("agy", "cwork_agy", "api", { key: "sealed:test" });
    const oc = store.create("opencode", "oc_key", "api", { key: "sealed:test", baseUrl: "https://api.example.com/v1", model: "gpt-4o" });
    expect(store.homeOf("agy", agy.id)).toBeNull();
    expect(store.proxyOf("agy", agy.id)).toBeNull();
    expect(profileBrowserSpec(store, exitKey("agy", agy.id))).toEqual({ proxy: null });
    expect(profileBrowserSpec(store, exitKey("opencode", oc.id))).toEqual({ proxy: null });
    expect(profileBrowserSpec(store, exitKey("agy", "default"))).toBeNull();
    expect(profileBrowserSpec(store, exitKey("agy", "deadbeef00"))).toBeNull();
    expect(profileBrowserSpec(store, exitKey("claude-code", "default"))).toEqual({ proxy: null });
  });
});

describe("a web address the agent asks the system to open", () => {
  /** The service, made up: it keeps what it was asked and answers `status`. */
  async function service(status: number) {
    const asked: { path: string; terminal: string; auth: string; type: string; body: string }[] = [];
    const server = createServer((req, res) => {
      let body = ""; req.on("data", (c) => (body += c));
      req.on("end", () => { asked.push({ path: String(req.url), terminal: String(req.headers["x-agentswitch-terminal"]), auth: String(req.headers.authorization), type: String(req.headers["content-type"]), body }); res.writeHead(status).end("{}"); });
    });
    await new Promise<void>((ok) => server.listen(0, "127.0.0.1", ok));
    closers.push(() => new Promise<void>((ok) => server.close(() => ok())));
    return { url: `http://127.0.0.1:${(server.address() as import("node:net").AddressInfo).port}`, asked };
  }
  const run = (file: string, args: string[], env: Record<string, string>) => new Promise<{ code: number | null; err: string }>((resolve) => {
    const child = spawn(file, args, { env, stdio: ["ignore", "ignore", "pipe"] });
    let err = ""; child.stderr.on("data", (d) => (err += d));
    child.on("close", (code) => resolve({ code, err }));
  });

  it("goes to the terminal's own browser by way of the service; one the service does not take is not opened elsewhere", async () => {
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-open-"));
    const env = openInProfileBrowser(dir, "/usr/bin:/bin");
    expect(env).toEqual({ PATH: `${join(dir, "bin")}:/usr/bin:/bin`, BROWSER: join(dir, "bin", "open") });
    const taken = await service(200);
    const mine = { ...env, AGENTSWITCH_TERMINAL_URL: taken.url, AGENTSWITCH_TERMINAL_ID: "t1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "hook-token" };
    const link = "https://claude.ai/oauth/authorize?code=true&client_id=abc&scope=a+b";
    expect(await run(env.BROWSER!, [link], mine)).toEqual({ code: 0, err: "" });
    // As JSON: the service's local listener takes no other body.
    expect(taken.asked).toEqual([{ path: "/terminals/open", terminal: "t1", auth: "Bearer hook-token", type: "application/json", body: JSON.stringify({ url: link }) }]);
    // As Claude Code calls it: by the name `open`, found first on the PATH.
    expect((await run("/bin/sh", ["-c", `open "${link}"`], mine)).code).toBe(0);
    expect(taken.asked).toHaveLength(2);
    // An address with what JSON has to have written another way: it arrives as it was given.
    const odd = 'https://example.com/a?q="x"&p=C:\\dir\\f&z=$HOME`id`';
    expect((await run(env.BROWSER!, [odd], mine)).code).toBe(0);
    expect(JSON.parse(taken.asked[2]!.body)).toEqual({ url: odd });
    // The service says no (no window to sign in in): it fails and says so; nothing else is opened.
    const refused = await service(409);
    const said = await run(env.BROWSER!, [link], { ...mine, AGENTSWITCH_TERMINAL_URL: refused.url });
    expect(said.code).toBe(1);
    expect(said.err).toContain("was not opened in the profile's browser (409)");
    expect((await run(env.BROWSER!, [link], { ...mine, AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:1" })).code).toBe(1);
  });

  it("on Linux it is `xdg-open` too, and hands anything else to the system's own `xdg-open`, not to itself", async () => {
    const sys = mkdtempSync(join(tmpdir(), "agentswitch-open-sys-"));
    const said = join(sys, "said");
    writeFileSync(join(sys, "xdg-open"), `#!/bin/sh\nprintf '%s' "$*" > ${JSON.stringify(said)}\n`, { mode: 0o755 });
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-open-"));
    const env = openInProfileBrowser(dir, `${sys}:/usr/bin:/bin`, "linux");
    const taken = await service(200);
    const mine = { ...env, AGENTSWITCH_TERMINAL_URL: taken.url, AGENTSWITCH_TERMINAL_ID: "t1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "hook-token" };
    expect((await run("/bin/sh", ["-c", `xdg-open "https://claude.ai/login"`], mine)).code).toBe(0);
    expect(taken.asked.map((a) => JSON.parse(a.body))).toEqual([{ url: "https://claude.ai/login" }]);
    expect((await run("/bin/sh", ["-c", "xdg-open /home/u/report.pdf"], mine)).code).toBe(0);
    expect(readFileSync(said, "utf8")).toBe("/home/u/report.pdf");
    // No opener on the machine (a server): it says so rather than looping.
    const bare = openInProfileBrowser(mkdtempSync(join(tmpdir(), "agentswitch-open-")), "/nonexistent", "linux");
    const none = await run(bare.BROWSER!, ["/home/u/report.pdf"], { ...bare });
    expect(none.code).toBe(1);
    expect(none.err).toContain("no program here opens");
  });

  it("gets there for real: the opener itself, asking the local listener as the service runs it — its guard and its token in front", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-open-real-"));
    const driver = new FakeDriver();
    // A profile without a proxy of its own: a browser of its own all the same, with a window.
    const fleet = new ProfileBrowsers((key, forwarder) => sharedBrowser({ home, userHome: home, driver, ownPorts: () => [4711], protected: { roots: [], exempt: [] }, headless: false, own: { name: key, forwarder } }),
      { address: async () => ({ server: "http://127.0.0.1:50123", username: "agentswitch", password: "pw" }) }, (key) => (key === "claude-code.plain00000" ? { proxy: null } : null));
    closers.push(() => fleet.stop());
    const host = { onWorkDone() { /* not used */ }, list: () => [], browserOf: (id: string, token: string) => {
      if (token !== "hook-token" || id !== "t1") throw new TerminalError("forbidden", "unknown terminal or hook token");
      return "claude-code.plain00000";
    } };
    const app = new Hono();
    mountTerminals(app, { terminals: { host, audit: { record() { /* not looked at */ } }, agents: [] }, profileBrowsers: fleet } as unknown as ApiDeps);
    // The listener as the service has it (daemon.ts `listenLocal`): bodies in JSON only, and the local token — which
    // the opener does not have and does not need (the terminal's own hook token is what proves the call).
    const port = await new Promise<number>((ok) => { const server = listenLocal({ app }, 0, (info) => ok(info.port), new LocalAuth("local-token-0123456789abcdefghijklmnopqrstuv")); closers.push(() => new Promise<void>((done) => server.close(() => done()))); });
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-open-"));
    const env = { ...openInProfileBrowser(dir, "/usr/bin:/bin"), AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${port}`, AGENTSWITCH_TERMINAL_ID: "t1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "hook-token",
      // A proxy in the terminal's environment is not asked for what is on this Mac.
      HTTP_PROXY: "http://127.0.0.1:1", http_proxy: "http://127.0.0.1:1", ALL_PROXY: "http://127.0.0.1:1" };
    const link = "https://claude.com/cai/oauth/authorize?code=true&client_id=abc&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&scope=a+b";
    expect(await run("/bin/sh", ["-c", `open "${link}"`], env)).toEqual({ code: 0, err: "" });
    expect(fleet.get("claude-code.plain00000")!.host.list().map((t) => t.url)).toEqual([link]);
    expect(fleet.shown?.browser).toBe("claude-code.plain00000");
    // Not this terminal's token: turned away, and said so.
    const not = await run("/bin/sh", ["-c", `open "${link}"`], { ...env, AGENTSWITCH_TERMINAL_HOOK_TOKEN: "another" });
    expect(not.code).toBe(1);
    expect(not.err).toContain("(403)");
    // A body that is not JSON does not get past the listener (the guard a web page's form meets), whoever sends it.
    const form = await fetch(`http://127.0.0.1:${port}/terminals/open`, { method: "POST", headers: { "x-agentswitch-terminal": "t1", authorization: "Bearer hook-token", "content-type": "application/x-www-form-urlencoded" }, body: new URLSearchParams({ url: link }).toString() });
    expect(form.status).toBe(415);
    expect(fleet.get("claude-code.plain00000")!.host.list()).toHaveLength(1);
  });

  it("is opened by the service in that terminal's own browser, for a call proven by the terminal's hook token", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-open-route-"));
    const driver = new FakeDriver();
    const options = { home, userHome: home, driver, ownPorts: () => [4711], protected: { roots: [], exempt: [] } };
    const fleetOf = (headless: boolean) => new ProfileBrowsers((key, forwarder) => sharedBrowser({ ...options, headless, own: { name: key, forwarder } }),
      { address: async () => ({ server: "http://127.0.0.1:50123", username: "agentswitch", password: "pw" }) }, (key) => (key === "claude-code.abc123def0" ? { proxy: { server: "http://proxy.example:8080" } } : null));
    // The terminals, made up: `t1` runs under the profile with a browser of its own, `t2` under the Mac's own.
    const host = { onWorkDone() { /* not used */ }, list: () => [], browserOf: (id: string, token: string) => {
      if (token !== "hook-token" || (id !== "t1" && id !== "t2")) throw new TerminalError("forbidden", "unknown terminal or hook token");
      return id === "t1" ? "claude-code.abc123def0" : null;
    } };
    const served = (fleet: ProfileBrowsers) => {
      closers.push(() => fleet.stop());
      const app = new Hono();
      mountTerminals(app, { terminals: { host, audit: { record() { /* not looked at */ } }, agents: [] }, profileBrowsers: fleet } as unknown as ApiDeps);
      return (terminal: string, token: string, url: string) => app.request("/terminals/open", { method: "POST", headers: { "x-agentswitch-terminal": terminal, authorization: `Bearer ${token}`, "content-type": "application/json" }, body: JSON.stringify({ url }) });
    };
    const link = "https://claude.com/cai/oauth/authorize?code=true&client_id=abc&redirect_uri=http%3A%2F%2Flocalhost%3A55473%2Fcallback";
    const windows = fleetOf(false), open = served(windows);
    expect(windows.shown).toBeNull();
    expect((await open("t1", "hook-token", link)).status).toBe(200);
    expect(windows.get("claude-code.abc123def0")!.host.list().map((t) => [t.url, t.owner.kind])).toEqual([[link, "you"]]);
    // The Mac's app is told which browser's window to bring forward — through the live snapshot, and only there.
    expect(windows.shown).toMatchObject({ browser: "claude-code.abc123def0", tab: windows.get("claude-code.abc123def0")!.host.list()[0]!.id });
    const live = new Hono();
    mountLive(live, { store: liveStore(), profileBrowsers: windows } as unknown as ApiDeps);
    expect(((await (await live.request("/live")).json()) as { shown?: { browser: string } }).shown?.browser).toBe("claude-code.abc123def0");
    expect(((await (await live.request("/live", {}, markRemote({}, { deviceId: "phone" }))).json()) as { shown?: unknown }).shown).toBeUndefined();
    // What is kept of it names the site, not the whole address (it carries the sign-in's own secrets).
    expect(readFileSync(join(home, "browser", "of", "claude-code.abc123def0", "audit.jsonl"), "utf8")).toContain('"url":"https://claude.com"');
    expect(readFileSync(join(home, "browser", "of", "claude-code.abc123def0", "audit.jsonl"), "utf8")).not.toContain("client_id");
    // Not this terminal's token, a terminal with no browser of its own, something that is not a web address.
    expect((await open("t1", "wrong", link)).status).toBe(403);
    expect((await open("t2", "hook-token", link)).status).toBe(409);
    expect((await open("t1", "hook-token", "file:///etc/passwd")).status).toBe(400);
    // A browser that shows no window on this Mac: nobody could sign in there, so it is not opened.
    const hidden = fleetOf(true);
    expect((await served(hidden)("t1", "hook-token", link)).status).toBe(409);
    expect(hidden.get("claude-code.abc123def0")!.host.list()).toEqual([]);
  });

  it("is set up for a terminal whose profile has a browser of its own, and for no other", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-open-launch-"));
    const keys: (string | undefined)[] = [];
    const launch = agentLauncher({ binaries: { "claude-code": "/bin/claude", codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, env: { PATH: "/usr/bin", HOME: "/Users/u" },
      browser: (req) => { keys.push(req.browserKey); return ["node", "bridge.js", "--session", req.id]; } });
    const own = launch({ id: "c1", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/p/home", proxy: "http://agentswitch:pw@127.0.0.1:50123", browserKey: "claude-code.abc123def0" });
    expect(own.env.BROWSER).toBe(join(stateDir, "c1", "bin", "open"));
    expect(own.env.PATH).toBe(`${join(stateDir, "c1", "bin")}:/usr/bin`);
    expect(readFileSync(own.env.BROWSER!, "utf8")).toContain("/terminals/open");
    const plain = launch({ id: "c2", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok" });
    expect([plain.env.BROWSER, plain.env.PATH]).toEqual([undefined, "/usr/bin"]);
    // The agent's browser tool is asked for with the profile's browser named, or not.
    expect(keys).toEqual(["claude-code.abc123def0", undefined]);
  });
});

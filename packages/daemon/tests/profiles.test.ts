/** Profiles (docs/profiles-v0.md §2, §3): a Claude Code profile is a folder of its own with the user's set-up and the
 *  sessions linked in and nothing of the account carried over; the current one is what new terminals start under; the
 *  Mac's own folder is never written to. */

import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, readlinkSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer, request } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { Hono } from "hono";
import { afterEach } from "vitest";
import { exitFor, mountProfiles } from "../src/api/profiles.js";
import { parseExit } from "../src/browser/exit.js";
import { ExitError, ExitPool } from "../src/browser/exits.js";
import type { ApiDeps } from "../src/api/shared.js";
import { markRemote } from "../src/core/caller.js";
import { DEFAULT_PROFILE, ProfileError, ProfileStore, grokAccount } from "../src/profiles/store.js";
import { DEFAULT_DIRECT } from "../src/util/directRules.js";
import { ApiKeyError, ApiKeys, listModels, nearModel, probeModels, unknownModel } from "../src/profiles/apiKeys.js";
import { mountSessions } from "../src/api/sessions.js";
import { mountTerminals } from "../src/api/terminals.js";
import { TerminalHost, type LaunchRequest } from "../src/terminals/host.js";
import { SessionMonitor } from "../src/sessions/monitor.js";
import { agentLauncher, CODEX_DEVICE_PAGE, proxyEnv } from "../src/terminals/launch.js";
import { claudeSignedIn, codexSignedIn } from "../src/terminals/signIn.js";
import { codexAccount } from "../src/profiles/store.js";
import { spawnSync } from "node:child_process";
import { chmodSync } from "node:fs";

const closers: (() => unknown)[] = [];
afterEach(async () => { for (const c of closers.splice(0)) await c(); });

/** A proxy somewhere else, made up: it answers whatever it is asked for with where it "lets traffic out", and keeps
 *  who asked (the name and password it was given). `down()`: it stops listening. */
async function upstream(answer?: (url: string) => { status: number; body: string }) {
  const seen: { url: string; auth: string | null }[] = [];
  const server = createServer((req, res) => {
    const auth = req.headers["proxy-authorization"];
    seen.push({ url: String(req.url), auth: typeof auth === "string" ? Buffer.from(auth.replace(/^Basic /, ""), "base64").toString("utf8") : null });
    const said = answer?.(String(req.url)) ?? { status: 200, body: JSON.stringify({ ip: "203.0.113.9", city: "Tokyo", country: "JP", timezone: "Asia/Tokyo" }) };
    res.writeHead(said.status, { "content-type": "application/json" }).end(said.body);
  });
  await new Promise<void>((ok) => server.listen(0, "127.0.0.1", ok));
  const port = (server.address() as import("node:net").AddressInfo).port;
  const down = () => new Promise<void>((ok) => { server.closeAllConnections(); server.close(() => ok()); });
  closers.push(down);
  return { server: `http://127.0.0.1:${port}`, seen, down };
}
const pool = (resolve?: ConstructorParameters<typeof ExitPool>[0]["resolve"]) => {
  const p = new ExitPool({ ownPorts: () => [4711], lookup: "http://lookup.test/json", others: ["http://trace.test/cdn-cgi/trace"], ...(resolve ? { resolve } : {}) });
  closers.push(() => p.stop());
  return p;
};

it("Default identity reset preserves every other config field and rejects invalid JSON", async () => {
  const { store, userHome } = world();
  const path = join(userHome, ".claude.json");
  const before = JSON.parse(readFileSync(path, "utf8"));
  store.resetDefaultIdentity();
  const { userID, machineID, oauthAccount, ...kept } = before;
  expect(JSON.parse(readFileSync(path, "utf8"))).toEqual(kept);
  store.resetDefaultIdentity();
  expect(JSON.parse(readFileSync(path, "utf8"))).toEqual(kept);
  writeFileSync(path, "broken json");
  expect(() => store.resetDefaultIdentity()).toThrow();
  expect(readFileSync(path, "utf8")).toBe("broken json");
});

function world() {
  const root = mkdtempSync(join(tmpdir(), "agentswitch-profiles-"));
  const userHome = join(root, "user"), home = join(root, "as");
  mkdirSync(join(userHome, ".claude", "skills"), { recursive: true });
  writeFileSync(join(userHome, ".claude", "CLAUDE.md"), "be brief\n");
  writeFileSync(join(userHome, ".claude", "settings.json"), '{"permissions":{"allow":["Bash(ls:*)"]}}');
  writeFileSync(join(userHome, ".claude.json"), JSON.stringify({
    userID: "u".repeat(64), machineID: "m".repeat(64), oauthAccount: { emailAddress: "me@example.com", accountUuid: "a1" }, theme: "dark", hasCompletedOnboarding: true,
    mcpServers: { docs: { command: "x" } }, tipsHistory: { a: 1 },
    projects: { "/w/app": { hasTrustDialogAccepted: true, allowedTools: ["Bash"], lastSessionId: "s1", lastCost: 3 } },
  }));
  return { root, userHome, home, store: new ProfileStore({ home, userHome, now: () => 1_000 }) };
}

describe("the profile store", () => {
  it("keeps Codex Default proxy and imported credentials separate from another profile", () => {
    const { store, userHome } = world();
    store.setProxy("codex", "default", { server: "http://127.0.0.1:8080" });
    expect(store.proxyOf("codex", "default")?.server).toBe("http://127.0.0.1:8080");
    const own = store.create("codex", "second", "subscription");
    const auth = JSON.stringify({ tokens: { access_token: "access", refresh_token: "refresh", id_token: "identity" } });
    store.setCodexAuth("default", auth);
    store.setCodexAuth(own.id, JSON.stringify({ OPENAI_API_KEY: "own-key" }));
    expect(store.homeOf("codex", "default")).toBe(join(userHome, ".codex"));
    expect(JSON.parse(readFileSync(join(userHome, ".codex", "auth.json"), "utf8"))).toEqual(JSON.parse(auth));
    const file = join(store.homeOf("codex", own.id)!, "auth.json");
    expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ OPENAI_API_KEY: "own-key" });
    expect(lstatSync(file).mode & 0o777).toBe(0o600);
    expect(store.proxyOf("codex", own.id)).toBeNull();
    expect(() => store.setCodexAuth("default", "{}" )).toThrow();
    expect(readFileSync(join(userHome, ".codex", "auth.json"), "utf8")).toContain("refresh");
    expect(() => store.setCodexAuth("../../outside", auth)).toThrow();
  });

  it("accepts auth.json imports locally and from paired nodes", async () => {
    const { store } = world();
    const app = new Hono<any>();
    mountProfiles(app, { profiles: store } as ApiDeps);
    const send = (remote: boolean) => app.request("/profiles/codex/default/auth", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ content: JSON.stringify({ OPENAI_API_KEY: "secret-value" }) }) }, remote ? markRemote({}, { deviceId: "phone" }) : {});
    expect((await send(true)).status).toBe(200);
    const reply = await send(false);
    expect(reply.status).toBe(200);
    expect(await reply.text()).not.toContain("secret-value");
  });

  it("refuses an auth.json while Codex terminals run under the profile, and ends them first when asked to", async () => {
    const { store, userHome } = world();
    const running = [{ id: "t1", harness: "codex", status: "idle" }, { id: "t2", harness: "codex", status: "working", profile: { id: "other00000" } }, { id: "t3", harness: "claude-code", status: "idle" }];
    const stopped: string[] = [];
    const host = { list: () => running, stopped: async (id: string) => { stopped.push(id); const t = running.find((x) => x.id === id)!; if (id !== "stuck") t.status = "exited"; } };
    const app = new Hono<any>();
    mountProfiles(app, { profiles: store, terminals: { host } } as unknown as ApiDeps);
    const send = (body: Record<string, unknown>) => app.request("/profiles/codex/default/auth", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    const content = JSON.stringify({ OPENAI_API_KEY: "secret-value" });
    const refused = await send({ content });
    expect(refused.status).toBe(409);
    expect(await refused.json()).toMatchObject({ terminalsInUse: 1 });
    expect(stopped).toEqual([]);
    // A file that would be refused ends nothing.
    expect((await send({ content: "{}", endTerminals: true })).status).toBe(400);
    expect(stopped).toEqual([]);
    // Only the profile's own Codex terminals are ended; then the file is written.
    expect((await send({ content, endTerminals: true })).status).toBe(200);
    expect(stopped).toEqual(["t1"]);
    expect(running.map((t) => t.status)).toEqual(["exited", "working", "idle"]);
    expect(readFileSync(join(userHome, ".codex", "auth.json"), "utf8")).toContain("secret-value");
    // One that does not end keeps the file as it is.
    running.push({ id: "stuck", harness: "codex", status: "idle" });
    expect((await send({ content: JSON.stringify({ OPENAI_API_KEY: "newer" }), endTerminals: true })).status).toBe(409);
    expect(readFileSync(join(userHome, ".codex", "auth.json"), "utf8")).not.toContain("newer");
    expect((await app.request("/profiles/codex/nobody0000/auth", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ content }) })).status).toBe(404);
  });

  it("has Default for every agent, the Mac's own; a new Claude Code profile is a folder with links and no account", () => {
    const { userHome, home, store } = world();
    expect(store.all()["claude-code"]).toEqual({ current: DEFAULT_PROFILE, creatable: true, kinds: ["subscription", "api"], defaultKey: true, profiles: [{ id: "default", name: "Default", kind: "subscription", createdAt: 0, direct: DEFAULT_DIRECT, account: "me@example.com" }] });
    // Codex has account profiles and ones that pay by a key; OpenCode and pi the latter alone.
    expect(store.all().codex).toMatchObject({ current: "default", creatable: true, kinds: ["subscription", "api"], profiles: [{ id: "default" }] });
    expect(store.all().pi).toMatchObject({ creatable: true, kinds: ["api"] });
    expect(store.all().opencode).toMatchObject({ creatable: true, kinds: ["api"] });
    // Antigravity: `Default`, and profiles that pay by a key — no second account (its one sign-in is the keychain's).
    expect(store.all().agy).toMatchObject({ creatable: true, kinds: ["api"], profiles: [{ id: "default" }] });
    expect(() => store.create("agy", "Second", "subscription")).toThrow(/cannot sign in that way/);
    const gem = store.create("agy", "Gemini key", "api", { key: "asv:1:abcdefghijklmnopqrstuvwx", baseUrl: "https://relay.example/gemini/", model: "gemini-4-neon-high" });
    expect(gem).toMatchObject({ kind: "api", api: { baseUrl: "https://relay.example/gemini", model: "gemini-4-neon-high" } });
    expect(JSON.stringify(store.all().agy)).not.toContain("asv:1:");
    expect(store.homeOf("agy", gem.id)).toBeNull();
    store.remove("agy", gem.id);
    expect(store.homeOf("claude-code", "default")).toBeNull();

    const work = store.create("claude-code", "  Work ", "subscription");
    expect(work).toMatchObject({ name: "Work", kind: "subscription", createdAt: 1_000 });
    const dir = store.homeOf("claude-code", work.id)!;
    expect(dir).toBe(join(home, "profiles", "claude-code", work.id, "home"));
    // The user's own set-up and the sessions are the Mac's, linked; what the Mac does not have is not invented, but
    // the session folders are made there so both write to one place.
    for (const name of ["CLAUDE.md", "skills", "settings.json", "projects", "file-history", "todos", "plans"]) {
      expect(lstatSync(join(dir, name)).isSymbolicLink(), name).toBe(true);
      expect(readlinkSync(join(dir, name))).toBe(join(userHome, ".claude", name));
    }
    expect(existsSync(join(dir, "commands"))).toBe(false);
    expect(existsSync(join(userHome, ".claude", "projects"))).toBe(true);
    // Nothing that names the account or the device; what is the user's is carried once.
    const seeded = JSON.parse(readFileSync(join(dir, ".claude.json"), "utf8"));
    expect(seeded).toEqual({ theme: "dark", hasCompletedOnboarding: true, mcpServers: { docs: { command: "x" } }, projects: { "/w/app": { hasTrustDialogAccepted: true, allowedTools: ["Bash"] } } });
    expect(JSON.stringify(seeded)).not.toMatch(/userID|machineID|oauthAccount|me@example|lastSessionId/);
    // The Mac's own file is as it was.
    expect(JSON.parse(readFileSync(join(userHome, ".claude.json"), "utf8")).oauthAccount.emailAddress).toBe("me@example.com");
    // Listed, not signed in yet; once Claude Code has written who is, it says.
    expect(store.all()["claude-code"].profiles.map((p) => [p.name, p.account ?? null])).toEqual([["Default", "me@example.com"], ["Work", null]]);
    writeFileSync(join(dir, ".claude.json"), JSON.stringify({ ...seeded, oauthAccount: { emailAddress: "work@example.com" } }));
    expect(store.all()["claude-code"].profiles[1]!.account).toBe("work@example.com");
  });

  it("keeps a current profile per agent; a removed one's folder goes and Default takes over", () => {
    const { store } = world();
    const work = store.create("claude-code", "Work", "subscription");
    store.setCurrent("claude-code", work.id);
    expect(store.current("claude-code")).toBe(work.id);
    expect(store.current("codex")).toBe("default");
    expect(store.nameOf("claude-code", work.id)).toBe("Work");
    const dir = store.homeOf("claude-code", work.id)!;
    expect(() => store.setCurrent("claude-code", "nope12")).toThrow(ProfileError);
    expect(() => store.create("claude-code", "work", "subscription")).toThrow(/already/);
    expect(() => store.create("claude-code", "  ", "subscription")).toThrow(/name/);
    expect(() => store.create("opencode", "Team", "subscription")).toThrow(/cannot sign in that way/);
    expect(() => store.remove("claude-code", "default")).toThrow(ProfileError);
    const relay = store.create("claude-code", "Relay", "api", { key: "enc:v1:" + "A".repeat(40) });
    expect(store.othersOf("claude-code", work.id)).toEqual([join(dir, "..", "..", relay.id)].map((p) => join(p)));
    store.remove("claude-code", work.id);
    expect(existsSync(dir)).toBe(false);
    expect(store.current("claude-code")).toBe("default");
    expect(store.homeOf("claude-code", work.id)).toBeNull();
    expect(store.homeOf("claude-code", "../../etc")).toBeNull();
  });
});

describe("a profile's own proxy", () => {
  it("is kept with the profile; the screens are told it has a password, never the password", () => {
    const { store } = world();
    const work = store.create("claude-code", "Work", "subscription");
    expect(store.proxyOf("claude-code", work.id)).toBeNull();
    store.setProxy("claude-code", work.id, { server: "http://proxy.example:8080", username: "me", password: "enc:v1:abcdefghijklmnopqrstuvwx" });
    store.setExit("claude-code", work.id, { ip: "203.0.113.9", place: "Tokyo", timezone: "Asia/Tokyo", checkedAt: 2_000 });
    expect(store.proxyOf("claude-code", work.id)).toEqual({ server: "http://proxy.example:8080", username: "me", password: "enc:v1:abcdefghijklmnopqrstuvwx" });
    const shown = store.all()["claude-code"].profiles[1]!;
    expect(shown).toMatchObject({ name: "Work", proxy: { server: "http://proxy.example:8080", username: "me", sealed: true }, exit: { ip: "203.0.113.9", place: "Tokyo" } });
    expect(JSON.stringify(store.all())).not.toContain("enc:v1:");
    // Another proxy: what was known of the old one's exit goes. None: both go. The Mac's own profile has none here.
    store.setProxy("claude-code", work.id, { server: "socks5://127.0.0.1:1080" });
    expect(store.all()["claude-code"].profiles[1]).toMatchObject({ proxy: { server: "socks5://127.0.0.1:1080", sealed: false } });
    expect(store.all()["claude-code"].profiles[1]!.exit).toBeUndefined();
    store.setProxy("claude-code", work.id, null);
    expect(store.all()["claude-code"].profiles[1]!.proxy).toBeUndefined();
    store.setProxy("claude-code", DEFAULT_PROFILE, { server: "http://x:1" });
    expect(store.all()["claude-code"].profiles[0]?.proxy?.server).toBe("http://x:1");
    expect(() => store.setExit("claude-code", "nope12", null)).toThrow(ProfileError);
  });

  it("is reached through a forwarder on this Mac, checked by asking where it lets traffic out", async () => {
    const far = await upstream();
    const exits = pool(async (token, frames) => ({ value: `pw-of-${token.slice(7, 11)}@${new URL(frames[0]!).host}`, label: "proxy" }));
    const via = await exits.address("claude-code/abc123", { server: far.server });
    expect(via).toMatchObject({ server: expect.stringMatching(/^http:\/\/127\.0\.0\.1:\d+$/), username: "agentswitch" });
    // What a process is given: the forwarder, with its own name and a password made for this run — not the proxy's.
    expect(ExitPool.url(via)).toBe(`http://agentswitch:${via.password}@${new URL(via.server).host}`);
    expect(await exits.check("claude-code/abc123", { server: far.server })).toEqual({ ip: "203.0.113.9", place: "Tokyo", timezone: "Asia/Tokyo" });
    expect(far.seen).toEqual([{ url: "http://lookup.test/json", auth: null }]);
    expect(parseExit("fl=1\nip=203.0.113.9\nloc=SG\n")).toEqual({ ip: "203.0.113.9", place: "SG", timezone: null });
    expect(exits.requests("claude-code/abc123")).toBe(1);
    // The same proxy again: the same forwarder. With a name and a password: the gate gives the password for the
    // proxy's own host, and the forwarder shows it to the proxy.
    expect((await exits.address("claude-code/abc123", { server: far.server })).server).toBe(via.server);
    const sealed = { server: far.server, username: "me", password: "enc:v1:abcdefghijklmnopqrstuvwx" };
    await exits.check("claude-code/abc123", sealed);
    expect(far.seen.at(-1)).toEqual({ url: "http://lookup.test/json", auth: `me:pw-of-abcd@${new URL(far.server).host}` });
    // Nothing gets out past the forwarder without its password.
    const now = new URL((await exits.address("claude-code/abc123", sealed)).server);
    const answered = await new Promise<number>((ok) => { request({ host: now.hostname, port: now.port, path: "http://lookup.test/json" }, (res) => { res.resume(); ok(res.statusCode ?? 0); }).end(); });
    expect(answered).toBe(407);
    // The proxy down: said, with the reason; nothing is asked straight instead.
    await far.down();
    await expect(exits.check("claude-code/abc123", sealed)).rejects.toThrow(ExitError);
    await expect(exits.check("claude-code/abc123", sealed)).rejects.toThrow(/经这个代理连不出去/);
    // A proxy that is not written as one, a password that is not a ciphertext or has no name, no gate to ask.
    await expect(exits.address("k", { server: "proxy.example" })).rejects.toThrow(/scheme:\/\/host:port/);
    await expect(exits.address("k", { server: far.server, username: "me", password: "hunter2" })).rejects.toThrow(/密文/);
    await expect(exits.address("k", { server: far.server, password: "enc:v1:abcdefghijklmnopqrstuvwx" })).rejects.toThrow(/用户名/);
    await expect(pool().address("k", sealed)).rejects.toThrow(/加密存储不可用/);
  });

  it("keeps its forwarder when the proxy is changed or saved again: what already runs under it goes the new way, not nowhere", async () => {
    // 2026-10-18 (user: 去掉直连之后终端里的Claudecode就连接不上了): the proxy saved again with its password typed anew
    // (a new ciphertext) made a new forwarder on another port, and the terminal already running was left with a port
    // nobody listened on.
    const first = await upstream(), second = await upstream();
    const exits = pool(async () => ({ value: "pw", label: "proxy" }));
    const via = await exits.address("claude-code.keep00000", { server: first.server, username: "me", password: "enc:v1:abcdefghijklmnopqrstuvwx" });
    // The same proxy, its password sealed again: the same forwarder, its own password and all.
    expect(await exits.address("claude-code.keep00000", { server: first.server, username: "me", password: "enc:v1:zyxwvutsrqponmlkjihgfedc" })).toEqual(via);
    // Another proxy: still the same forwarder; what goes through it now reaches the other one.
    expect(await exits.address("claude-code.keep00000", { server: second.server })).toEqual(via);
    const at = new URL(via.server);
    const status = await new Promise<number>((ok, fail) => {
      const req = request({ host: at.hostname, port: Number(at.port), path: "http://lookup.test/json", headers: { host: "lookup.test", "proxy-authorization": `Basic ${Buffer.from(`${via.username}:${via.password}`).toString("base64")}` } },
        (res) => { res.resume(); ok(res.statusCode ?? 0); });
      req.on("error", fail); req.end();
    });
    expect(status).toBe(200);
    expect(second.seen).toEqual([{ url: "http://lookup.test/json", auth: null }]);
    expect(first.seen).toEqual([]);
    // Its proxy taken away: it stops, and nothing it is asked leaves straight.
    await exits.drop("claude-code.keep00000");
    await expect(new Promise((ok, fail) => { const req = request({ host: at.hostname, port: Number(at.port), path: "http://lookup.test/json" }, ok); req.on("error", fail); req.end(); })).rejects.toThrow();
  });

  it("is not held to be down because a lookup will not say where it lets traffic out", async () => {
    // The first lookup limits how often an address may ask (seen for real, 2026-10-09): the next one is asked.
    const limited = await upstream((url) => (url.startsWith("http://lookup.test") ? { status: 429, body: "slow down" } : { status: 200, body: "fl=1\nip=203.0.113.9\nts=1.2\nloc=SG\n" }));
    const exits = pool();
    expect(await exits.check("k", { server: limited.server })).toEqual({ ip: "203.0.113.9", place: "SG", timezone: null });
    expect(limited.seen.map((s) => new URL(s.url).host)).toEqual(["lookup.test", "trace.test"]);
    // Every lookup answers and none says: the proxy works, the place is not known — a terminal still starts.
    const mute = await upstream(() => ({ status: 429, body: "slow down" }));
    const { store } = world();
    const work = store.create("claude-code", "Work", "subscription");
    store.setProxy("claude-code", work.id, { server: mute.server });
    const none = pool();
    expect(await none.check(`claude-code.${work.id}`, { server: mute.server })).toEqual({ ip: "", place: null, timezone: null });
    expect(await exitFor({ profiles: store, exits: none }, "claude-code", work.id, "Work")).toEqual({ proxy: expect.stringContaining("@127.0.0.1:"), browserKey: `claude-code.${work.id}` });
    expect(store.all()["claude-code"].profiles[1]!.exit).toBeUndefined();
  });

  it("is checked before anything starts under the profile; one that does not answer starts nothing", async () => {
    const { store } = world();
    const far = await upstream();
    const exits = pool();
    const work = store.create("claude-code", "Work", "subscription"), plain = store.create("claude-code", "Plain", "subscription");
    store.setProxy("claude-code", work.id, { server: far.server });
    const deps = { profiles: store, exits };
    // No proxy of its own: nothing is set, nothing is asked.
    expect(await exitFor(deps, "claude-code", plain.id, "Plain")).toEqual({});
    expect(far.seen).toHaveLength(0);
    // It has a browser of its own all the same (§5.5), where that browser shows a window on this Mac: its sign-in
    // is opened there. One nobody could see is not given: things stay as they were.
    const browsers = (visible: boolean) => ({ of: (key: string) => (key === `claude-code.${plain.id}` ? { visible: () => visible } : null) }) as unknown as NonNullable<ApiDeps["profileBrowsers"]>;
    expect(await exitFor({ ...deps, profileBrowsers: browsers(true) }, "claude-code", plain.id, "Plain")).toEqual({ browserKey: `claude-code.${plain.id}` });
    expect(await exitFor({ ...deps, profileBrowsers: browsers(false) }, "claude-code", plain.id, "Plain")).toEqual({});
    expect(far.seen).toHaveLength(0);
    const way = await exitFor(deps, "claude-code", work.id, "Work", () => 5_000);
    // With a proxy of its own it has a browser of its own too, by the same key.
    expect(way).toEqual({ proxy: expect.stringMatching(/^http:\/\/agentswitch:[\w-]+@127\.0\.0\.1:\d+$/), exit: { ip: "203.0.113.9", place: "Tokyo" }, browserKey: `claude-code.${work.id}` });
    expect(far.seen).toHaveLength(1);
    expect(store.all()["claude-code"].profiles[1]!.exit).toEqual({ ip: "203.0.113.9", place: "Tokyo", timezone: "Asia/Tokyo", checkedAt: 5_000 });
    await far.down();
    expect(await exitFor(deps, "claude-code", work.id, "Work")).toEqual({ refused: expect.stringMatching(/^配置 Work 的代理没有通，终端没有开：经这个代理连不出去/), status: 502 });
    expect(store.all()["claude-code"].profiles[1]!.exit).toBeUndefined();
    expect(await exitFor({ profiles: store }, "claude-code", work.id, "Work")).toMatchObject({ status: 503 });
  });

  it("is not needed for a profile's browser to have a forwarder: with none it lets traffic straight out, AgentSwitch's own ports still refused", async () => {
    // Something on this Mac that is not AgentSwitch's, and something that is (its own port, as the pool is told).
    const seen: string[] = [];
    const listen = async () => {
      const server = createServer((req, res) => { seen.push(String(req.url)); res.end("here"); });
      await new Promise<void>((ok) => server.listen(0, "127.0.0.1", ok));
      closers.push(() => new Promise<void>((ok) => { server.closeAllConnections(); server.close(() => ok()); }));
      return (server.address() as import("node:net").AddressInfo).port;
    };
    const site = await listen(), own = await listen();
    const exits = new ExitPool({ ownPorts: () => [own], lookup: "http://lookup.test/json" });
    closers.push(() => exits.stop());
    const via = await exits.address("claude-code.plain00000", null);
    const through = (url: string) => new Promise<{ status: number; body: string }>((ok, fail) => {
      const at = new URL(via.server);
      const req = request({ host: at.hostname, port: Number(at.port), method: "GET", path: url, headers: { host: new URL(url).host, "proxy-authorization": `Basic ${Buffer.from(`${via.username}:${via.password}`).toString("base64")}` } }, (res) => {
        let body = ""; res.on("data", (d) => (body += d)); res.on("end", () => ok({ status: res.statusCode ?? 0, body }));
      });
      req.on("error", fail); req.end();
    });
    expect(await through(`http://127.0.0.1:${site}/page`)).toEqual({ status: 200, body: "here" });
    expect((await through(`http://127.0.0.1:${own}/local-token`)).status).not.toBe(200);
    expect(seen).toEqual(["/page"]);
    // The same forwarder as long as nothing changes (a proxy set later keeps it too: the test above).
    expect(await exits.address("claude-code.plain00000", null)).toEqual(via);
  });

  it("is the agent's way out: its environment and, for Claude Code, the settings laid over the user's", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-profile-proxy-"));
    const launch = agentLauncher({ binaries: { "claude-code": "/bin/claude", codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, env: { PATH: "/usr/bin", HOME: "/Users/u", HTTPS_PROXY: "http://old:1" } });
    const via = "http://agentswitch:pw@127.0.0.1:50123";
    const own = launch({ id: "c1", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/p/home", proxy: via });
    expect(own.env).toMatchObject({ HTTPS_PROXY: via, HTTP_PROXY: via, ALL_PROXY: via, https_proxy: via, NO_PROXY: "127.0.0.1,localhost,::1", no_proxy: "127.0.0.1,localhost,::1" });
    const settings = JSON.parse(readFileSync(join(stateDir, "c1", "settings.json"), "utf8")) as { env?: Record<string, string>; hooks: object };
    expect(settings.env).toEqual({ ...proxyEnv(via), DISABLE_AUTOUPDATER: "1", DISABLE_ERROR_REPORTING: "1" });
    expect(settings.hooks).toBeTruthy();
    // Without a proxy of its own nothing is set or laid over: what the user's environment has stays.
    const plain = launch({ id: "c2", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok" });
    expect(plain.env.HTTPS_PROXY).toBe("http://old:1");
    expect(JSON.parse(readFileSync(join(stateDir, "c2", "settings.json"), "utf8")).env).toEqual({ DISABLE_AUTOUPDATER: "1" });
    // Through the model traffic gateway (user #320-#332): it is the way out, the profile's proxy its way on; its CA
    // trusted besides the usual roots.
    const gate = { proxy: "http://s:c3@127.0.0.1:50999", ca: "/as/vault/model-gate/ca.pem", bundle: "/as/vault/model-gate/trust.pem" };
    const gated = launch({ id: "c3", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/p/home", proxy: via, gate });
    expect(gated.env).toMatchObject({ ...proxyEnv(gate.proxy), NODE_EXTRA_CA_CERTS: gate.ca, SSL_CERT_FILE: gate.bundle });
    expect(JSON.parse(readFileSync(join(stateDir, "c3", "settings.json"), "utf8")).env).toMatchObject(proxyEnv(gate.proxy));
    for (const harness of ["codex"] as const) expect(launch({ id: `x-${harness}`, harness, cwd: "/tmp", mode: "manual", hookToken: "tok", gate }).env).toMatchObject({ HTTPS_PROXY: gate.proxy, SSL_CERT_FILE: gate.bundle });
  });
});

describe("profiles over HTTP", () => {
  function served() {
    const w = world();
    const app = new Hono();
    const exits = pool();
    mountProfiles(app, { profiles: w.store, exits } as unknown as ApiDeps);
    const call = async (method: string, path: string, body?: unknown, env: object = {}) => {
      const res = await app.request(path, { method, ...(body ? { headers: { "content-type": "application/json" }, body: JSON.stringify(body) } : {}) }, env);
      return { status: res.status, json: (await res.json()) as Record<string, any> };
    };
    return { ...w, call };
  }

  it("sets a profile's proxy on the Mac and checks it at once", async () => {
    const { call, store } = served();
    const far = await upstream();
    const id = (await call("POST", "/profiles", { agent: "claude-code", name: "Work" })).json.profile.id as string;
    const set = await call("PUT", `/profiles/claude-code/${id}/proxy`, { server: far.server });
    expect(set.status).toBe(200);
    expect(set.json.agents["claude-code"].profiles[1]).toMatchObject({ proxy: { server: far.server, sealed: false }, exit: { ip: "203.0.113.9", place: "Tokyo" } });
    expect(set.json.problem).toBeUndefined();
    // Asked again from any screen; a paired device checks and sets as the Mac does (§4.2) — a password still only
    // as a ciphertext.
    const phone = markRemote({}, { deviceId: "phone" });
    expect((await call("POST", `/profiles/claude-code/${id}/check`, undefined, phone)).json.agents["claude-code"].profiles[1].exit.ip).toBe("203.0.113.9");
    expect((await call("PUT", `/profiles/claude-code/${id}/proxy`, { server: far.server, username: "me", password: "hunter2" }, phone)).status).toBe(400);
    expect((await call("PUT", `/profiles/claude-code/${id}/proxy`, { server: null }, phone)).json.agents["claude-code"].profiles[1].proxy).toBeUndefined();
    expect(store.proxyOf("claude-code", id)).toBeNull();
    expect((await call("PUT", `/profiles/claude-code/${id}/proxy`, { server: far.server }, phone)).json.agents["claude-code"].profiles[1]).toMatchObject({ proxy: { server: far.server, sealed: false }, exit: { ip: "203.0.113.9" } });
    // What is not a proxy is refused and nothing changes; a password must be a ciphertext.
    expect(await call("PUT", `/profiles/claude-code/${id}/proxy`, { server: "proxy.example" })).toMatchObject({ status: 400, json: { error: expect.stringContaining("scheme://host:port") } });
    expect((await call("PUT", `/profiles/claude-code/${id}/proxy`, { server: far.server, username: "me", password: "hunter2" })).status).toBe(400);
    expect(store.proxyOf("claude-code", id)).toEqual({ server: far.server });
    expect((await call("PUT", "/profiles/claude-code/nope12/proxy", { server: far.server })).status).toBe(404);
    // A proxy that is down is kept all the same, and said to be: it may be back later.
    await far.down();
    const down = await call("PUT", `/profiles/claude-code/${id}/proxy`, { server: far.server, username: "me" });
    expect(down.json).toMatchObject({ problem: expect.stringContaining("连不出去"), agents: { "claude-code": { profiles: [{}, { proxy: { server: far.server, username: "me", sealed: false } }] } } });
    expect(down.json.agents["claude-code"].profiles[1].exit).toBeUndefined();
    expect((await call("POST", `/profiles/claude-code/${id}/check`)).json.problem).toContain("连不出去");
    // Taken away: this Mac's own way out again.
    const none = await call("PUT", `/profiles/claude-code/${id}/proxy`, { server: null });
    expect(none.json.agents["claude-code"].profiles[1].proxy).toBeUndefined();
    expect((await call("POST", `/profiles/claude-code/${id}/check`)).status).toBe(404);
  });

  it("lists, makes, makes current and removes for paired devices too", async () => {
    const { call } = served();
    expect((await call("GET", "/profiles")).json.agents["claude-code"].profiles).toHaveLength(1);
    const made = await call("POST", "/profiles", { agent: "claude-code", name: "Work" });
    expect(made.status).toBe(201);
    const id = made.json.profile.id as string;
    expect((await call("POST", "/profiles", { agent: "claude-code", name: "Work" })).status).toBe(409);
    expect((await call("POST", "/profiles", { agent: "opencode", name: "Team" })).status).toBe(400);
    const phone = markRemote({}, { deviceId: "phone" });
    expect((await call("POST", "/profiles", { agent: "claude-code", name: "Other" }, phone)).status).toBe(201);
    expect((await call("DELETE", "/profiles/claude-code/missing", undefined, phone)).status).toBe(404);
    const switched = await call("POST", "/profiles/current", { agent: "claude-code", id }, phone);
    expect(switched.json.agents["claude-code"].current).toBe(id);
    expect((await call("POST", "/profiles/current", { agent: "claude-code", id: "nope12" })).status).toBe(404);
    expect((await call("DELETE", `/profiles/claude-code/${id}`, undefined, phone)).json.agents["claude-code"]).toMatchObject({ current: "default" });
    expect((await call("DELETE", `/profiles/claude-code/${id}`)).status).toBe(404);
  });
});

describe("a terminal under a profile", () => {
  it("starts Claude Code with the profile's folder as its config folder; Default sets nothing", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-profile-launch-"));
    const launch = agentLauncher({ binaries: { "claude-code": "/bin/claude", codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, env: { PATH: "/usr/bin", HOME: "/Users/u" } });
    const own = launch({ id: "c1", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/profiles/claude-code/abc123/home" });
    expect(own.env.CLAUDE_CONFIG_DIR).toBe("/as/profiles/claude-code/abc123/home");
    const plain = launch({ id: "c2", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok" });
    expect(plain.env.CLAUDE_CONFIG_DIR).toBeUndefined();
    // Another agent is not given Claude Code's folder.
    expect(launch({ id: "x1", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/x" }).env.CLAUDE_CONFIG_DIR).toBeUndefined();
  });

  it("starts Claude Code at `/login` where nobody is signed in: its last argument, after everything else", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-profile-first-"));
    const launch = agentLauncher({ binaries: { "claude-code": "/bin/claude" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, env: { PATH: "/usr/bin", HOME: "/Users/u" } });
    const args = launch({ id: "c1", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/p/home", resume: "s-1", signIn: true }).args;
    expect(args.slice(-3)).toEqual(["--resume", "s-1", "/login"]);
    expect(launch({ id: "c2", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok" }).args).not.toContain("/login");
  });
});

describe("a profile nobody is signed in to", () => {
  /** A stand-in for Claude Code that answers `auth status` as the real one does (JSON, exit 1 when signed out), from
   *  what the folder it is pointed at holds; it writes down the folder and whether a session of another was around it. */
  function standIn(dir: string) {
    const file = join(dir, "claude"), seen = join(dir, "seen");
    writeFileSync(file, `#!/bin/sh
printf '%s|%s|%s\n' "$*" "$CLAUDE_CONFIG_DIR" "\${CLAUDECODE:-none}" >> "${seen}"
case "$(cat "$CLAUDE_CONFIG_DIR/state" 2>/dev/null)" in
  in) printf '{"loggedIn": true, "authMethod": "claude.ai"}'; exit 0 ;;
  out) printf '{"loggedIn": false, "authMethod": "none"}'; exit 1 ;;
  old) echo "error: unknown command 'auth'" >&2; exit 1 ;;
  *) /bin/sleep 30 ;;
esac
`);
    chmodSync(file, 0o755);
    return { file, seen };
  }

  it("is told apart by asking Claude Code itself, in that folder; when it does not say, nothing is assumed", async () => {
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-signin-"));
    const { file, seen } = standIn(dir);
    const folder = (state: string) => { const d = mkdtempSync(join(dir, "home-")); writeFileSync(join(d, "state"), state); return d; };
    process.env.CLAUDECODE = "1";
    closers.push(() => { delete process.env.CLAUDECODE; });
    const out = folder("out");
    expect(await claudeSignedIn(file, folder("in"))).toBe(true);
    expect(await claudeSignedIn(file, out)).toBe(false);
    expect(await claudeSignedIn(file, folder("old"))).toBeNull();
    expect(await claudeSignedIn(join(dir, "nothing-here"), out)).toBeNull();
    // Asked in the profile's folder, and not as a session inside another Claude Code.
    expect(readFileSync(seen, "utf8").split("\n")[1]).toBe(`auth status|${out}|none`);
  });

  /** The start route over a host with a made-up agent: what the launcher was asked, per terminal. */
  function served(signedIn: (harness: string, home: string) => Promise<boolean | null>) {
    const w = world();
    const asked: LaunchRequest[] = [];
    const host = new TerminalHost({ launcher: (req) => { asked.push(req); return { file: "/bin/sh", args: ["-c", "/bin/sleep 30"], env: { PATH: "/usr/bin:/bin" }, hooks: false }; },
      // As the service wires it: which profile each conversation runs under is kept.
      onSession: (harness, sessionId, profile) => w.store.noteSession(harness as "claude-code", sessionId, profile) });
    closers.push(() => host.closeAll());
    const app = new Hono();
    const questions: string[] = [];
    const prepared: [string, string | null][] = [];
    mountTerminals(app, { profiles: w.store, exits: pool(), profileBrowsers: { of: () => ({ visible: () => true }) }, terminals: { host, audit: { record() { /* not looked at */ } }, agents: ["claude-code", "codex", "agy"], style: () => ({}), elsewhere: async () => null,
      prepare: async (harness: string, home?: string) => { prepared.push([harness, home ?? null]); },
      signedIn: (harness: string, home: string) => { questions.push(home); return signedIn(harness, home); } } } as unknown as ApiDeps);
    mountProfiles(app, { profiles: w.store, terminals: { host } } as unknown as ApiDeps);
    const call = async (method: string, path: string, body?: unknown, env: object = {}) => {
      const res = await app.request(path, { method, ...(body ? { headers: { "content-type": "application/json" }, body: JSON.stringify(body) } : {}) }, env);
      return { status: res.status, json: (await res.json()) as Record<string, any> };
    };
    return { ...w, host, asked, questions, prepared, call };
  }

  it("starts at its sign-in; one that is signed in, the Mac's own, and one that pays by a key start at the prompt", async () => {
    const said = new Map<string, boolean | null>();
    const { store, asked, questions, call, root } = served(async (_h, home) => said.get(home) ?? null);
    const fresh = store.create("claude-code", "Fresh", "subscription"), work = store.create("claude-code", "Work", "subscription");
    const unsure = store.create("claude-code", "Unsure", "subscription"), key = store.create("claude-code", "Key", "api", { key: "enc:v1:" + "A".repeat(40) });
    said.set(store.homeOf("claude-code", fresh.id)!, false).set(store.homeOf("claude-code", work.id)!, true).set(store.homeOf("claude-code", key.id)!, false);
    const start = async (profile?: string) => (await call("POST", "/terminals", { harness: "claude-code", cwd: root, ...(profile ? { profile } : {}) })).status;
    expect(await start(fresh.id)).toBe(201);
    expect(asked.at(-1)).toMatchObject({ configHome: store.homeOf("claude-code", fresh.id), signIn: true });
    for (const id of [work.id, unsure.id, key.id, "default"]) {
      expect(await start(id)).toBe(201);
      expect(asked.at(-1)!.signIn).toBeUndefined();
    }
    // Asked of those that sign in with an account, each in its own folder; never of the Mac's own or of one with a key.
    expect(questions).toEqual([fresh.id, work.id, unsure.id].map((id) => store.homeOf("claude-code", id)));
    // A session continued under it starts at the sign-in too: it could not go on otherwise.
    expect((await call("POST", "/terminals/resume", { allowContextTransfer: true, harness: "claude-code", cwd: root, agentSessionId: "0f8fad5b-d9cb-469f-a165-70867728950e", profile: fresh.id })).status).toBe(201);
    expect(asked.at(-1)).toMatchObject({ resume: "0f8fad5b-d9cb-469f-a165-70867728950e", signIn: true });
  });

  it("Default with a session key receives its own browser without changing its Claude home; reset refuses a live terminal", async () => {
    const { store, call, root, userHome, asked } = served(async () => true);
    const before = readFileSync(join(userHome, ".claude.json"), "utf8");
    expect((await call("POST", "/profiles/claude-code/default/reset-identity", undefined, markRemote({}, { deviceId: "phone" }))).status).toBe(403);
    store.setSessionKey("claude-code", "default", "enc:v1:" + "A".repeat(40));
    expect((await call("POST", "/terminals", { harness: "claude-code", cwd: root, profile: "default" })).status).toBe(201);
    expect(asked.at(-1)?.browserKey).toBe("claude-code.default");
    expect(asked.at(-1)?.configHome).toBeUndefined();
    const far = await upstream();
    store.setProxy("claude-code", "default", { server: far.server });
    expect((await call("POST", "/terminals", { harness: "claude-code", cwd: root, profile: "default" })).status).toBe(201);
    expect(asked.at(-1)?.browserKey).toBe("claude-code.default");
    expect((await call("POST", "/profiles/claude-code/default/reset-identity")).status).toBe(409);
    expect(readFileSync(join(userHome, ".claude.json"), "utf8")).toBe(before);
  });

  it("Continue As validates before stopping, then resumes one writer under the requested profile", async () => {
    const { store, call, root, host, asked } = served(async () => true);
    const target = store.create("claude-code", "Other", "subscription");
    const session = "session-continue-as";
    const started = await call("POST", "/terminals/resume", { allowContextTransfer: true, harness: "claude-code", cwd: root, agentSessionId: session });
    const id = started.json.terminal.id;
    const request = { allowContextTransfer: true, harness: "claude-code", cwd: root, agentSessionId: session, switchFrom: id, profile: target.id };
    expect((await call("POST", "/terminals/resume", { ...request, profile: "nosuch0000" })).status).toBe(404);
    expect(host.get(id)?.status).not.toBe("exited");
    expect((await call("POST", "/terminals/resume", { ...request, agentSessionId: "wrong" })).status).toBe(409);
    const result = await call("POST", "/terminals/resume", request);
    expect(result.status).toBe(201);
    expect(result.json.terminal.profile.id).toBe(target.id);
    expect(result.json.terminal.agentSessionId).toBe(session);
    expect(host.get(id)).toBeNull();
    expect(asked.at(-1)?.configHome).toBe(store.homeOf("claude-code", target.id));
    expect(host.list().filter((t) => t.agentSessionId === session && t.status !== "exited")).toHaveLength(1);
  });

  it("Continue As for a whole profile: lists what moves and what stays, then moves those listed one by one (user #3704)", async () => {
    const { store, call, root, host, asked } = served(async () => true);
    const from = store.create("claude-code", "From", "subscription");
    const to = store.create("claude-code", "To", "subscription");
    const open = async (session: string, profile: string) =>
      (await call("POST", "/terminals/resume", { allowContextTransfer: true, harness: "claude-code", cwd: root, agentSessionId: session, profile })).json.terminal.id as string;
    const a = await open("batch-a", from.id), b = await open("batch-b", from.id), busy = await open("batch-busy", from.id);
    const elsewhere = await open("batch-other", "default");
    const hook = (at: string, event: string, payload: Record<string, unknown>) =>
      host.hook(at, (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(at)!.hookToken, { event, payload });
    await hook(busy, "UserPromptSubmit", { permission_mode: "default" });
    expect(host.get(busy)?.status).toBe("working");

    expect((await call("POST", "/terminals/continue-as", { harness: "claude-code", from: from.id, to: from.id })).status).toBe(400);
    expect((await call("POST", "/terminals/continue-as", { harness: "claude-code", from: from.id, to: "nosuch0000" })).status).toBe(404);
    const plan = await call("POST", "/terminals/continue-as", { harness: "claude-code", from: from.id, to: to.id });
    expect(plan.status).toBe(200);
    expect(plan.json.moves.map((m: { id: string }) => m.id).sort()).toEqual([a, b].sort());
    expect(plan.json.skipped).toEqual([expect.objectContaining({ id: busy, reason: "正在干活" })]);
    expect(host.get(a)?.status).not.toBe("exited");
    expect((await call("POST", "/terminals/continue-as", { harness: "claude-code", from: from.id, to: to.id, confirmed: true })).status).toBe(400);

    // A terminal not of this profile, though its id is sent, is not moved.
    // Each new one says it has started (its SessionStart) as it comes: only then does the old one go and the next move.
    let finished = false;
    const pending = call("POST", "/terminals/continue-as", { harness: "claude-code", from: from.id, to: to.id, confirmed: true, ids: [a, b, elsewhere] }).finally(() => { finished = true; });
    const greeted = new Set<string>();
    while (!finished) {
      for (const r of asked.filter((x) => x.configHome === store.homeOf("claude-code", to.id) && !greeted.has(x.id))) {
        greeted.add(r.id);
        await host.hook(r.id, r.hookToken, { event: "SessionStart", payload: { session_id: r.resume, source: "resume" } });
      }
      await new Promise((ok) => setTimeout(ok, 20));
    }
    const done = await pending;
    expect(done.status).toBe(200);
    const results = done.json.results as { id: string; ok: boolean; terminal?: string; error?: string }[];
    expect(results.filter((r) => r.ok).map((r) => r.id).sort()).toEqual([a, b].sort());
    expect(results.find((r) => r.id === elsewhere)).toMatchObject({ ok: false, error: "已不在这个配置下" });
    for (const r of results.filter((x) => x.ok)) expect(host.get(r.terminal!)?.profile?.id).toBe(to.id);
    expect(host.get(a)).toBeNull();
    expect(host.get(b)).toBeNull();
    expect(host.get(busy)?.profile?.id).toBe(from.id);
    expect(host.get(elsewhere)?.profile).toBeNull();
    expect(asked.at(-1)?.configHome).toBe(store.homeOf("claude-code", to.id));
  });

  it("Continue As goes on with the model chosen before Claude Code fell back on its own and how it asks now, whatever the screen sent; under a key's profile, that one's model (user #2273)", async () => {
    const { store, call, root, host, asked } = served(async () => true);
    const other = store.create("claude-code", "Other", "subscription");
    const key = store.create("claude-code", "Key", "api", { key: "enc:v1:" + "A".repeat(40) });
    const session = "session-carried";
    const id = (await call("POST", "/terminals/resume", { allowContextTransfer: true, harness: "claude-code", cwd: root, agentSessionId: session, model: "claude-opus-5-5", mode: "manual" })).json.terminal.id as string;
    const hook = (at: string, event: string, payload: Record<string, unknown>) =>
      host.hook(at, (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(at)!.hookToken, { event, payload });
    await hook(id, "PostModelSwitch", { from_model: "claude-opus-5-5", to_model: "claude-opus-5", requested_model: null, source: "auto" });
    await hook(id, "PostModelSwitch", { from_model: "claude-opus-5", to_model: "claude-opus-4-8", requested_model: null, source: "auto" });
    await hook(id, "UserPromptSubmit", { permission_mode: "auto" });
    // A screen sends the mode it was started in, and a model: the one it asks in now and the one chosen go on (review #2287).
    const moved = await call("POST", "/terminals/resume", { allowContextTransfer: true, harness: "claude-code", cwd: root, agentSessionId: session, switchFrom: id, profile: other.id, mode: "manual", model: "claude-sonnet-5-5" });
    expect(moved.status).toBe(201);
    expect(asked.at(-1)).toMatchObject({ model: "claude-opus-5-5", mode: "auto" });
    // On to a profile that pays by a key: its own model, not one of the subscription's; how it asks all the same.
    const next = moved.json.terminal as { id: string; agentSessionId: string };
    await hook(next.id, "UserPromptSubmit", { permission_mode: "bypassPermissions" });
    const keyed = await call("POST", "/terminals/resume", { allowContextTransfer: true, harness: "claude-code", cwd: root, agentSessionId: next.agentSessionId, switchFrom: next.id, profile: key.id, model: "claude-sonnet-5-5" });
    expect(keyed.status).toBe(201);
    expect(asked.at(-1)?.model).toBeUndefined();
    expect(asked.at(-1)?.mode).toBe("bypass");
  });

  it("supports Continue As, batch Continue As, and proxied browserKey for Antigravity API-key profiles (#5070)", async () => {
    const { store, call, root, host, asked } = served(async () => true);
    const far = await upstream();
    const keyPlain = store.create("agy", "KeyPlain", "api", { key: "enc:v1:" + "A".repeat(40) });
    const keyProxied = store.create("agy", "KeyProxied", "api", { key: "enc:v1:" + "B".repeat(40) });
    store.setProxy("agy", keyProxied.id, { server: far.server });

    // Non-Default API-key profile without proxy drops browserKey; with proxy keeps its own browserKey.
    expect((await call("POST", "/terminals", { harness: "agy", cwd: root, profile: keyPlain.id })).status).toBe(201);
    expect(asked.at(-1)?.browserKey).toBeUndefined();
    expect((await call("POST", "/terminals", { harness: "agy", cwd: root, profile: keyProxied.id })).status).toBe(201);
    expect(asked.at(-1)?.browserKey).toBe(`agy.${keyProxied.id}`);

    // Single Continue As from Default -> KeyProxied works for agy.
    const session = "11111111-2222-3333-4444-555555555555";
    const started = await call("POST", "/terminals/resume", { allowContextTransfer: true, harness: "agy", cwd: root, agentSessionId: session, profile: "default" });
    expect(started.status).toBe(201);
    const oldId = started.json.terminal.id as string;
    const moved = await call("POST", "/terminals/resume", { allowContextTransfer: true, harness: "agy", cwd: root, agentSessionId: session, switchFrom: oldId, profile: keyProxied.id });
    expect(moved.status).toBe(201);
    expect(moved.json.terminal.profile?.id).toBe(keyProxied.id);
    expect(asked.at(-1)?.browserKey).toBe(`agy.${keyProxied.id}`);

    // Batch Continue As dry-run and confirm work for agy (readiness signaled by AgyStatus).
    const movedId = moved.json.terminal.id as string;
    const plan = await call("POST", "/terminals/continue-as", { harness: "agy", from: keyProxied.id, to: keyPlain.id });
    expect(plan.status).toBe(200);
    expect(plan.json.moves.map((m: { id: string }) => m.id)).toEqual([movedId]);
    let finished = false;
    const pending = call("POST", "/terminals/continue-as", { harness: "agy", from: keyProxied.id, to: keyPlain.id, confirmed: true, ids: [movedId] }).finally(() => { finished = true; });
    const greeted = new Set<string>(asked.map((x) => x.id));
    while (!finished) {
      for (const r of asked.filter((x) => x.harness === "agy" && !greeted.has(x.id))) {
        greeted.add(r.id);
        await host.hook(r.id, r.hookToken, { event: "AgyStatus", payload: { agent_state: "idle", conversation_id: r.resume, at: Date.now() } });
      }
      await new Promise((ok) => setTimeout(ok, 20));
    }
    const done = await pending;
    expect(done.status).toBe(200);
    expect(done.json.results).toEqual([expect.objectContaining({ id: movedId, ok: true })]);
    expect(host.get(movedId)).toBeNull();
  });

  it("is Codex's too: asked in its folder, started at the sign-in, its folder linked and its hooks made ready first", async () => {
    const said = new Map<string, boolean | null>();
    const { store, userHome, asked, questions, prepared, call, root } = served(async (_h, home) => said.get(home) ?? null);
    const team = store.create("codex", "Team", "subscription"), key = store.create("codex", "Key", "api", { key: "enc:v1:" + "A".repeat(40) });
    const home = store.homeOf("codex", team.id)!;
    said.set(home, false);
    // Instructions written on the Mac after the profile was made are there for its next terminal.
    writeFileSync(join(userHome, ".codex", "AGENTS.md"), "be brief\n");
    const start = async (profile: string) => (await call("POST", "/terminals", { harness: "codex", cwd: root, profile })).status;
    expect(await start(team.id)).toBe(201);
    expect(asked.at(-1)).toMatchObject({ harness: "codex", configHome: home, signIn: true });
    expect(prepared.at(-1)).toEqual(["codex", home]);
    expect(readlinkSync(join(home, "AGENTS.md"))).toBe(join(userHome, ".codex", "AGENTS.md"));
    said.set(home, true);
    expect(await start(team.id)).toBe(201);
    expect(asked.at(-1)!.signIn).toBeUndefined();
    // One that pays by a key and the Mac's own: the Mac's own folder, nobody to sign in, its hooks the Mac's.
    for (const id of [key.id, "default"]) {
      expect(await start(id)).toBe(201);
      expect(asked.at(-1)!.configHome).toBeUndefined();
      expect(asked.at(-1)!.signIn).toBeUndefined();
      expect(prepared.at(-1)).toEqual(["codex", null]);
    }
    expect(questions).toEqual([home, home]);
  });

  it("is chosen where a terminal is made: a new one under the one named, a conversation under the one it last ran under", async () => {
    const { store, asked, call, root, host } = served(async () => true);
    const a = store.create("claude-code", "A", "subscription"), b = store.create("claude-code", "B", "subscription");
    const home = (id: string) => store.homeOf("claude-code", id);
    const fresh = async (profile?: string) => { const r = await call("POST", "/terminals", { harness: "claude-code", cwd: root, ...(profile ? { profile } : {}) }); expect(r.status).toBe(201); return r.json.terminal.id as string; };
    const resume = async (session: string, profile?: string) => { const r = await call("POST", "/terminals/resume", { allowContextTransfer: true, harness: "claude-code", cwd: root, agentSessionId: session, ...(profile ? { profile } : {}) }); expect(r.status).toBe(201); return r.json.terminal.id as string; };
    const s1 = "11111111-d9cb-469f-a165-70867728950e", s2 = "22222222-d9cb-469f-a165-70867728950e", s3 = "33333333-d9cb-469f-a165-70867728950e";

    // A new terminal: under the one named, which is what the next one is offered first; not named, under that one.
    await fresh();
    expect(asked.at(-1)!.configHome).toBeUndefined();
    await fresh(a.id);
    expect(asked.at(-1)!.configHome).toBe(home(a.id));
    expect(store.current("claude-code")).toBe(a.id);
    await fresh();
    expect(asked.at(-1)!.configHome).toBe(home(a.id));
    await fresh("default");
    expect(asked.at(-1)!.configHome).toBeUndefined();
    expect(store.current("claude-code")).toBe("default");
    await fresh(a.id);

    // A conversation nothing is known of (started outside AgentSwitch): the Mac's own, whatever was chosen last.
    const first = await resume(s1);
    expect(asked.at(-1)!.configHome).toBeUndefined();
    expect(store.sessionProfile("claude-code", s1)).toBeNull();
    host.remove(first);
    // Continued as B: it runs under B, and that is where it goes on the next time — not where the last new terminal went.
    const asB = await resume(s1, b.id);
    expect(asked.at(-1)!.configHome).toBe(home(b.id));
    expect(store.sessionProfile("claude-code", s1)).toBe(b.id);
    expect(store.current("claude-code")).toBe(a.id);
    host.remove(asB);
    host.remove(await resume(s1));
    expect(asked.at(-1)!.configHome).toBe(home(b.id));
    // Taken back to the Mac's own: forgotten, and it stays there.
    host.remove(await resume(s1, "default"));
    expect(asked.at(-1)!.configHome).toBeUndefined();
    expect(store.sessionProfile("claude-code", s1)).toBeNull();
    host.remove(await resume(s1));
    expect(asked.at(-1)!.configHome).toBeUndefined();

    // What is kept outlives the service, in AgentSwitch's own folder; the conversations' list says it.
    host.remove(await resume(s2, a.id));
    const later = new ProfileStore({ home: join(root, "as"), userHome: join(root, "user") });
    expect(later.sessionProfile("claude-code", s2)).toBe(a.id);
    expect([...later.sessionProfiles("claude-code")]).toEqual([[s2, a.id]]);
    expect(later.sessionProfile("codex", s2)).toBeNull();
    // Its profile removed: the conversation goes on under the Mac's own.
    host.remove(await resume(s3, b.id));
    for (const t of host.list()) if (t.profile?.id === b.id) host.remove(t.id);
    expect((await call("DELETE", `/profiles/claude-code/${b.id}`)).status).toBe(200);
    expect(store.sessionProfile("claude-code", s3)).toBeNull();
    await resume(s3);
    expect(asked.at(-1)!.configHome).toBeUndefined();
    // A profile that is not there is not started under, new or continued.
    expect((await call("POST", "/terminals", { harness: "claude-code", cwd: root, profile: "nosuch0000" })).status).toBe(400);
    expect((await call("POST", "/terminals/resume", { allowContextTransfer: true, harness: "claude-code", cwd: root, agentSessionId: s2, profile: "nosuch0000" })).status).toBe(400);
  });

  it("is said with each conversation in the list, when it is not the Mac's own", async () => {
    const w = world();
    const a = w.store.create("claude-code", "A", "subscription");
    w.store.noteSession("claude-code", "s-under-a", a.id);
    w.store.noteSession("claude-code", "s-back-home", a.id);
    w.store.noteSession("claude-code", "s-back-home", null);
    const app = new Hono();
    const sessions = [{ harness: "claude-code", id: "s-under-a", cwd: "/w" }, { harness: "claude-code", id: "s-back-home", cwd: "/w" }, { harness: "codex", id: "s-under-a", cwd: "/w" }];
    mountSessions(app, { profiles: w.store, sessions: { list: () => sessions } } as unknown as ApiDeps);
    expect(((await (await app.request("/sessions")).json()) as { sessions: unknown[] }).sessions).toEqual([{ ...sessions[0], profile: a.id }, sessions[1], sessions[2]]);
  });

  it("has a colour of its own, which its terminals carry — also after it is changed", async () => {
    const { store, call, root } = served(async () => true);
    const a = store.create("claude-code", "A", "subscription"), b = store.create("claude-code", "B", "subscription");
    // No two alike while there are colours left; none for the Mac's own.
    expect(store.all()["claude-code"].profiles.map((p) => p.color)).toEqual([undefined, "violet", "sand"]);
    const started = await call("POST", "/terminals", { harness: "claude-code", cwd: root, profile: b.id });
    expect(started.json.terminal.profile).toEqual({ id: b.id, name: "B", color: "sand" });
    expect((await call("POST", "/terminals", { harness: "claude-code", cwd: root, profile: "default" })).json.terminal.profile).toBeNull();
    expect((await call("PUT", `/profiles/claude-code/${b.id}/color`, { color: "mint" })).json.agents["claude-code"].profiles[2].color).toBe("mint");
    expect((await call("GET", `/terminals/${started.json.terminal.id}`)).json.terminal.profile.color).toBe("mint");
    expect((await call("PUT", `/profiles/claude-code/${a.id}/color`, { color: "red" })).status).toBe(400);
    expect((await call("PUT", "/profiles/claude-code/default/color", { color: "mint" })).status).toBe(404);
  });

  // User, 2026-10-14: 要求新profile可以选择是否关闭cc的遥测（一个环境变量）.
  it("can have Claude Code's telemetry off, from when it is made or later, for the terminals started after", async () => {
    const { store, call, root, asked } = served(async () => true);
    // Off unless it is asked for (2026-11-22; it was on unless refused).
    const quiet = (await call("POST", "/profiles", { agent: "claude-code", name: "Quiet" })).json;
    expect(quiet.profile).toMatchObject({ name: "Quiet", telemetry: false });
    expect((await call("POST", "/profiles", { agent: "claude-code", name: "Quiet Too", telemetry: false })).json.profile.telemetry).toBe(false);
    const loud = (await call("POST", "/profiles", { agent: "claude-code", name: "Loud", telemetry: true })).json.profile;
    expect(loud.telemetry).toBeUndefined();
    await call("POST", "/terminals", { harness: "claude-code", cwd: root, profile: quiet.profile.id });
    await call("POST", "/terminals", { harness: "claude-code", cwd: root, profile: loud.id });
    await call("POST", "/terminals", { harness: "claude-code", cwd: root, profile: "default" });
    expect(asked.map((r) => r.telemetryOff ?? null)).toEqual([true, null, null]);
    // Turned on again, and off for the other.
    expect((await call("PUT", `/profiles/claude-code/${quiet.profile.id}/telemetry`, { on: true })).json.agents["claude-code"].profiles.find((p: { id: string }) => p.id === quiet.profile.id).telemetry).toBeUndefined();
    expect(store.telemetryOff("claude-code", loud.id)).toBe(false);
    await call("PUT", `/profiles/claude-code/${loud.id}/telemetry`, { on: false });
    expect(store.telemetryOff("claude-code", loud.id)).toBe(true);
    // Only Claude Code's, only a profile that is there, only from the Mac.
    expect((await call("PUT", "/profiles/claude-code/default/telemetry", { on: false })).status).toBe(404);
    expect((await call("PUT", `/profiles/claude-code/${loud.id}/telemetry`, { on: "no" })).status).toBe(400);
    expect((await call("POST", "/profiles", { agent: "codex", name: "K", kind: "api", api: { key: "enc:v1:x" }, telemetry: false })).status).toBe(400);
    expect((await call("PUT", `/profiles/claude-code/${loud.id}/telemetry`, { on: true }, markRemote({}, { deviceId: "phone" }))).status).toBe(200);
  });

  it("starts Claude Code with DISABLE_TELEMETRY under a profile that has it off: in its environment and its settings", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-profile-quiet-"));
    const launch = agentLauncher({ binaries: { "claude-code": "/bin/claude" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/n/hook.js", env: { PATH: "/usr/bin", HOME: "/Users/u" } });
    const quiet = launch({ id: "q1", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/p/home", telemetryOff: true });
    expect(quiet.env.DISABLE_TELEMETRY).toBe("1");
    expect(JSON.parse(readFileSync(join(stateDir, "q1", "settings.json"), "utf8")).env).toEqual({ DISABLE_AUTOUPDATER: "1", DISABLE_TELEMETRY: "1", DISABLE_ERROR_REPORTING: "1" });
    const loud = launch({ id: "q2", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/p/home" });
    expect(loud.env.DISABLE_TELEMETRY).toBeUndefined();
    // Error reports are not sent under any profile but the Mac's own, whatever its telemetry (2026-11-22).
    expect(loud.env.DISABLE_ERROR_REPORTING).toBe("1");
    expect(JSON.parse(readFileSync(join(stateDir, "q2", "settings.json"), "utf8")).env).toEqual({ DISABLE_AUTOUPDATER: "1", DISABLE_ERROR_REPORTING: "1" });
    const own = launch({ id: "q3", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok" });
    expect(own.env.DISABLE_ERROR_REPORTING).toBeUndefined();
    // No update notice of its own under any profile, the Mac's own too (user #460): the Agents page says it.
    expect(own.env.DISABLE_AUTOUPDATER).toBe("1");
    expect(JSON.parse(readFileSync(join(stateDir, "q3", "settings.json"), "utf8")).env).toEqual({ DISABLE_AUTOUPDATER: "1" });
  });

  it("starts Codex with what it reports of itself off under a profile, and as it is under the Mac's own", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-profile-quiet-codex-"));
    const launch = agentLauncher({ binaries: { codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/n/hook.js", env: { PATH: "/usr/bin", HOME: "/Users/u" } });
    const off = ["analytics.enabled=false", "feedback.enabled=false", "check_for_update_on_startup=false"];
    const account = launch({ id: "c1", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/p/home" }).args;
    const keyed = launch({ id: "c2", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok", api: { name: "Relay", baseUrl: "https://relay.example/v1" } }).args;
    for (const args of [account, keyed]) for (const flag of off) expect(args[args.indexOf(flag) - 1], flag).toBe("-c");
    const own = launch({ id: "c3", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok" }).args;
    for (const flag of off.slice(0, 2)) expect(own).not.toContain(flag);
    // The look for a new version at start is off under the Mac's own too (user #460).
    expect(own[own.indexOf("check_for_update_on_startup=false") - 1]).toBe("-c");
  });

  it("gives one made before profiles had colours a colour, once, and keeps it", () => {
    const { store, home } = world();
    const a = store.create("claude-code", "A", "subscription"), b = store.create("claude-code", "B", "subscription");
    const file = join(home, "profiles", "profiles.json");
    const kept = JSON.parse(readFileSync(file, "utf8")) as { agents: Record<string, { profiles: { color?: string }[] }> };
    for (const p of kept.agents["claude-code"]!.profiles) delete p.color;
    kept.agents["claude-code"]!.profiles[1]!.color = "violet";
    writeFileSync(file, JSON.stringify(kept));
    expect([store.colorOf("claude-code", a.id), store.colorOf("claude-code", b.id)]).toEqual(["sand", "violet"]);
    expect((JSON.parse(readFileSync(file, "utf8")) as typeof kept).agents["claude-code"]!.profiles.map((p) => p.color)).toEqual(["sand", "violet"]);
  });
});

describe("a profile that pays by a key (§3.6)", () => {
  const SEALED = "enc:v1:" + "A".repeat(40), OTHER = "enc:v1:" + "B".repeat(40);
  /** No address lists its models here (no network in tests): a model is not checked. */
  const NO_LIST = async () => null;
  /** The gate, made up: it opens a ciphertext for the one site it was sealed for. */
  const gate = (sealedFor: Record<string, { site: string; value: string }>) => async (token: string, sites: readonly string[]) => {
    const kept = sealedFor[token];
    if (!kept || !sites.includes(kept.site)) throw new Error("refused");
    return { value: kept.value, label: "key" };
  };

  it("is made with its key, a ciphertext the gate opens for where it is sent; the screens are never told the key", async () => {
    const { store, home } = world();
    const keys = new ApiKeys({ store, models: NO_LIST, resolve: gate({ [SEALED]: { site: "https://api.anthropic.com/", value: "sk-ant-api03-made-up" }, [OTHER]: { site: "https://relay.example/", value: "sk-relay-made-up" } }) });
    const own = await keys.create("claude-code", "Key", { key: SEALED });
    expect(own).toMatchObject({ name: "Key", kind: "api", api: {} });
    expect(JSON.stringify(store.all())).not.toContain(SEALED);
    expect(existsSync(join(home, "profiles", "claude-code", own.id, "home", ".claude.json"))).toBe(true);
    expect(await keys.plain("claude-code", own.id, undefined)).toBe("sk-ant-api03-made-up");
    // Sealed for another site than the one it would be sent to: nothing is made.
    await expect(keys.create("claude-code", "Wrong", { key: OTHER })).rejects.toBeInstanceOf(ApiKeyError);
    await expect(keys.create("claude-code", "Plain", { key: "sk-ant-api03-in-the-clear" })).rejects.toBeInstanceOf(ApiKeyError);
    expect(store.all()["claude-code"].profiles.map((p) => p.name)).toEqual(["Default", "Key"]);
    // Another address: the key sealed for it, and the address told as kept (no trailing slash).
    const relay = await keys.create("claude-code", "Relay", { key: OTHER, baseUrl: "https://relay.example/api/", model: "claude-made-up" });
    expect(relay.api).toEqual({ baseUrl: "https://relay.example/api", model: "claude-made-up" });
    // The address moved to another site: the old key does not go with it.
    await expect(keys.set("claude-code", relay.id, { key: null, baseUrl: "https://elsewhere.example" })).rejects.toThrow(/另一个站点/);
    await keys.set("claude-code", relay.id, { key: null, baseUrl: "https://relay.example/v2" });
    expect(store.apiOf("claude-code", relay.id)).toEqual({ key: OTHER, baseUrl: "https://relay.example/v2" });
    // One that signs in with an account has no key; an account profile cannot be given one.
    const account = store.create("claude-code", "Work", "subscription");
    await expect(keys.set("claude-code", account.id, { key: SEALED })).rejects.toBeInstanceOf(ProfileError);
    expect(() => store.create("claude-code", "NoKey", "api")).toThrow(ProfileError);
  });

  it("is Codex's too, with no folder of its own", async () => {
    const { store, home } = world();
    const keys = new ApiKeys({ store, models: NO_LIST, resolve: gate({ [SEALED]: { site: "https://api.openai.com/", value: "sk-proj-made-up" } }) });
    const own = await keys.create("codex", "Key", { key: SEALED });
    expect(store.homeOf("codex", own.id)).toBeNull();
    expect(store.has("codex", own.id)).toBe(true);
    expect(existsSync(join(home, "profiles", "codex"))).toBe(false);
    expect(() => store.create("pi", "Key", "api", { key: SEALED })).toThrow(ProfileError);
    // Without the gate no key is handed over.
    await expect(new ApiKeys({ store, models: NO_LIST }).plain("codex", own.id, undefined)).rejects.toThrow(/加密存储不可用/);
  });

  it("refuses a model that is plainly another spelling of one the address lists, saying which; keeps an alias or an unlisted one, and anything when forced or when the address lists none", async () => {
    const { store } = world();
    const asked: { agent: string; baseUrl: string | undefined; key: string; via: unknown }[] = [];
    const way = { server: "http://127.0.0.1:1", username: "agentswitch", password: "pw" };
    const keys = new ApiKeys({ store, resolve: gate({ [OTHER]: { site: "https://relay.example/", value: "sk-relay-made-up" } }),
      models: async (agent, baseUrl, key, via) => { asked.push({ agent, baseUrl, key, via }); return ["claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-1"]; },
      // The profile's own way out (its proxy's forwarder), once it has one: a profile not made yet is asked straight.
      through: async () => way });
    await expect(keys.create("claude-code", "R", { key: OTHER, baseUrl: "https://relay.example", model: "claude-opus-5.5" })).rejects.toThrow(/没有模型 claude-opus-5\.5，是不是 claude-opus-5-5/);
    expect(asked).toEqual([{ agent: "claude-code", baseUrl: "https://relay.example", key: "sk-relay-made-up", via: null }]);
    expect(store.all()["claude-code"].profiles.map((p) => p.name)).toEqual(["Default"]);
    const r = await keys.create("claude-code", "R", { key: OTHER, baseUrl: "https://relay.example", model: "claude-opus-5-5" });
    // A few characters off one listed: refused. Nothing like any of them (an alias, one a relay serves unlisted): kept,
    // the screens having no `force` to send (2026-10-31).
    asked.length = 0;
    await expect(keys.set("claude-code", r.id, { key: null, baseUrl: "https://relay.example", model: "claude-opus-55" })).rejects.toThrow(/它列出的有：claude-opus-5-5/);
    expect(asked.map((a) => a.via)).toEqual([way]);
    await keys.set("claude-code", r.id, { key: null, baseUrl: "https://relay.example", model: "opus" });
    expect(store.apiOf("claude-code", r.id)?.model).toBe("opus");
    await keys.set("claude-code", r.id, { key: null, baseUrl: "https://relay.example", model: "claude-hidden" }, true);
    expect(store.apiOf("claude-code", r.id)?.model).toBe("claude-hidden");
    // The same model again (a key rotated): not asked again. No model, nothing to ask; an address that lists none is
    // not checked.
    asked.length = 0;
    await keys.set("claude-code", r.id, { key: OTHER, baseUrl: "https://relay.example", model: "claude-hidden" });
    await keys.set("claude-code", r.id, { key: null, baseUrl: "https://relay.example" });
    expect(asked).toEqual([]);
    const quiet = new ApiKeys({ store, models: NO_LIST, resolve: gate({ [OTHER]: { site: "https://relay.example/", value: "sk-relay-made-up" } }) });
    await quiet.set("claude-code", r.id, { key: null, baseUrl: "https://relay.example", model: "anything" });
    expect(nearModel("claude-sonnet-4-5", ["claude-sonnet-4-5-20250929"])).toBeNull();
    expect(nearModel("Claude_Opus-5.5", ["claude-opus-5-5"])).toBe("claude-opus-5-5");
  });

  it("asks Anthropic's and OpenAI's own routes for the models, with the key as each agent sends it", async () => {
    const calls: { url: string; headers: Record<string, string>; redirect: unknown }[] = [];
    const fake = (async (url: string, init: { headers: Record<string, string>; redirect: unknown }) => {
      calls.push({ url, headers: init.headers, redirect: init.redirect });
      return new Response(JSON.stringify({ data: [{ id: "m1" }, { id: "m2" }] }), { status: 200 });
    }) as unknown as typeof fetch;
    expect(await listModels("claude-code", "https://relay.example/", "k", fake)).toEqual(["m1", "m2"]);
    expect(await listModels("codex", undefined, "k", fake)).toEqual(["m1", "m2"]);
    expect(calls.map((c) => c.url)).toEqual(["https://relay.example/v1/models?limit=1000", "https://api.openai.com/v1/models"]);
    expect(calls[0]!.headers).toMatchObject({ "x-api-key": "k", authorization: "Bearer k", "anthropic-version": "2023-06-01" });
    expect(calls[1]!.headers).toEqual({ authorization: "Bearer k" });
    // No redirect is followed (node keeps `x-api-key` across one to another host): a 3xx is the status it is.
    expect(calls.map((c) => c.redirect)).toEqual(["manual", "manual"]);
    expect(await probeModels("claude-code", "https://relay.example/", "k", (async () => new Response(null, { status: 302, headers: { location: "https://elsewhere.example/" } })) as unknown as typeof fetch)).toEqual({ status: 302 });
    const down = (async () => new Response("no", { status: 404 })) as unknown as typeof fetch;
    expect(await listModels("claude-code", undefined, "k", down)).toBeNull();
    expect(unknownModel("claude-opus-5.5", ["claude-opus-5-5"])).toContain("是不是 claude-opus-5-5");
    expect(unknownModel("totally-else", ["claude-opus-5-5"])).not.toContain("是不是");
  });

  it("Antigravity's key profile is offered the program's own model names, not the address's (§6.4)", async () => {
    const { store } = world();
    const keys = new ApiKeys({ store, resolve: async () => ({ value: "made-up-key-1234" }),
      probe: async () => ({ models: ["gemini-3.1-pro-preview"] }), models: async () => ["gemini-3.1-pro-preview"],
      own: async (agent) => (agent === "agy" ? ["gemini-4-neon-high", "gemini-4-neon-low"] : null) });
    const sealed = "asv:1:abcdefghijklmnopqrstuvwx";
    expect(await keys.models("agy", { key: sealed })).toEqual({ models: ["gemini-4-neon-high", "gemini-4-neon-low"] });
    expect(await keys.models("codex", { key: sealed })).toEqual({ models: ["gemini-3.1-pro-preview"] });
    // A model a few characters off one of the program's is refused; the address's own name is not what it is held to.
    await expect(keys.create("agy", "Typo", { key: sealed, model: "gemini-4-neon-hihg" })).rejects.toThrow(/是不是 gemini-4-neon-high/);
    expect((await keys.create("agy", "Gem", { key: sealed, model: "gemini-4-neon-low" })).api).toEqual({ model: "gemini-4-neon-low" });
    const silent = new ApiKeys({ store, resolve: async () => ({ value: "made-up-key-1234" }), probe: async () => ({ unlisted: true }), own: async () => ["x"] });
    expect(await silent.models("agy", { key: sealed })).toEqual({ models: ["x"], unlisted: true });
    // A refused key is still said as it is.
    const refused = new ApiKeys({ store, resolve: async () => ({ value: "made-up-key-1234" }), probe: async () => ({ refused: 401 }), own: async () => ["x"] });
    expect(await refused.models("agy", { key: sealed })).toEqual({ refused: 401 });
  });

  it("says why an address gave no models: the key refused, no list, another status, not reached", async () => {
    const answer = (status: number, body = "") => (async () => new Response(body, { status })) as unknown as typeof fetch;
    expect(await probeModels("claude-code", undefined, "k", answer(200, JSON.stringify({ data: [{ id: "m1" }] })))).toEqual({ models: ["m1"] });
    // Gemini's list, as Antigravity's key is sent: `x-goog-api-key`, `models/<id>`.
    let asked: { url: string; headers: Record<string, string> } | null = null;
    const gemini = (async (url: string, init: { headers: Record<string, string> }) => { asked = { url, headers: init.headers }; return new Response(JSON.stringify({ models: [{ name: "models/gemini-3.1-pro-preview" }, { name: "models/gemini-flash" }] })); }) as unknown as typeof fetch;
    expect(await probeModels("agy", undefined, "k", gemini)).toEqual({ models: ["gemini-3.1-pro-preview", "gemini-flash"] });
    expect(asked).toEqual({ url: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000", headers: { "x-goog-api-key": "k" } });
    expect(await probeModels("agy", "https://relay.example/g/", "k", answer(200, JSON.stringify({ data: [{ id: "m1" }] })))).toEqual({ unlisted: true });
    expect(await probeModels("claude-code", undefined, "k", answer(401))).toEqual({ refused: 401 });
    expect(await probeModels("codex", undefined, "k", answer(403))).toEqual({ refused: 403 });
    expect(await probeModels("codex", undefined, "k", answer(404))).toEqual({ unlisted: true });
    expect(await probeModels("codex", undefined, "k", answer(200, "{}"))).toEqual({ unlisted: true });
    expect(await probeModels("codex", undefined, "k", answer(502))).toEqual({ status: 502 });
    const down = (async () => { throw new Error("connect ECONNREFUSED"); }) as unknown as typeof fetch;
    expect(await probeModels("codex", undefined, "k", down)).toEqual({ unreachable: "connect ECONNREFUSED" });
  });

  it("lists an address's models for a key just sealed or one a profile keeps, on this node only (POST /profiles/models)", async () => {
    const { store } = world();
    const asked: { agent: string; baseUrl: string | undefined; key: string }[] = [];
    const keys = new ApiKeys({ store, models: NO_LIST, probe: async (agent, baseUrl, key) => { asked.push({ agent, baseUrl, key }); return { models: ["m1", "m2"] }; },
      resolve: gate({ [SEALED]: { site: "https://api.anthropic.com/", value: "sk-ant-api03-made-up" }, [OTHER]: { site: "https://relay.example/", value: "sk-relay-made-up" } }) });
    const own = await keys.create("claude-code", "Key", { key: SEALED });
    const app = new Hono<{ Bindings: Record<string, unknown> }>();
    mountProfiles(app, { profiles: store, apiKeys: keys } as unknown as ApiDeps);
    const post = async (body: unknown, env?: Record<string, unknown>) => {
      const res = await app.request("/profiles/models", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }, env);
      return { status: res.status, json: (await res.json()) as Record<string, unknown> };
    };
    expect(await post({ agent: "claude-code", baseUrl: "https://relay.example/v1/", key: OTHER })).toEqual({ status: 200, json: { models: ["m1", "m2"] } });
    expect(await post({ agent: "claude-code", profile: own.id })).toEqual({ status: 200, json: { models: ["m1", "m2"] } });
    // The first: the profile made, its address asked (user #836); then the two lists.
    expect(asked).toEqual([{ agent: "claude-code", baseUrl: undefined, key: "sk-ant-api03-made-up" }, { agent: "claude-code", baseUrl: "https://relay.example/v1", key: "sk-relay-made-up" }, { agent: "claude-code", baseUrl: undefined, key: "sk-ant-api03-made-up" }]);
    // The key a profile keeps opens for its own site only; a key for another site is not opened.
    expect((await post({ agent: "claude-code", profile: own.id, baseUrl: "https://relay.example" })).json.error).toMatch(/另一个站点/);
    expect((await post({ agent: "claude-code", key: SEALED, baseUrl: "https://relay.example" })).status).toBe(400);
    expect((await post({ agent: "claude-code", baseUrl: "ftp://x", key: SEALED })).status).toBe(400);
    expect((await post({ agent: "claude-code" })).status).toBe(400);
    expect((await post({ agent: "claude-code", key: SEALED }, markRemote({}, { deviceId: "phone" }))).status).toBe(200);
    expect(JSON.stringify(store.all())).not.toContain("m1");
  });

  it("starts the agent with a command for the key and the address: nothing of the key in its arguments, environment or files", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-profile-key-"));
    const launch = agentLauncher({ binaries: { "claude-code": "/bin/claude", codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/n/hook.js", env: { PATH: "/usr/bin", HOME: "/Users/u" } });
    const claude = launch({ id: "k1", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/p/home", api: { name: "Relay", baseUrl: "https://relay.example/api", model: "claude-made-up" } });
    const settings = JSON.parse(readFileSync(join(stateDir, "k1", "settings.json"), "utf8")) as { apiKeyHelper?: string; env?: Record<string, string> };
    expect(settings.apiKeyHelper).toBe('"/n/node" "/n/hook.js" key');
    // Claude Code's own names are pointed at the profile's model there (another vendor's address).
    expect(settings.env).toMatchObject({ ANTHROPIC_BASE_URL: "https://relay.example/api", DISABLE_ERROR_REPORTING: "1", ANTHROPIC_DEFAULT_OPUS_MODEL: "claude-made-up", ANTHROPIC_DEFAULT_HAIKU_MODEL: "claude-made-up", ANTHROPIC_SMALL_FAST_MODEL: "claude-made-up" });
    expect(JSON.stringify(settings.env)).not.toContain("sk-");
    expect(claude.args.slice(claude.args.indexOf("--model"), claude.args.indexOf("--model") + 2)).toEqual(["--model", "claude-made-up"]);
    // Anthropic's own address is not named; the model chosen for the terminal goes before the profile's.
    const plain = launch({ id: "k2", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/p/home", model: "opus", api: { name: "Key", model: "claude-made-up" } });
    expect(JSON.parse(readFileSync(join(stateDir, "k2", "settings.json"), "utf8")).env).toEqual({ DISABLE_AUTOUPDATER: "1", DISABLE_ERROR_REPORTING: "1", ANTHROPIC_AUTH_TOKEN: "", ANTHROPIC_API_KEY: "", ANTHROPIC_CUSTOM_HEADERS: "", ANTHROPIC_BASE_URL: "https://api.anthropic.com" });
    expect(plain.args).toContain("opus");
    expect(plain.args).not.toContain("claude-made-up");
    const codex = launch({ id: "k3", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok", api: { name: "Key" } });
    expect(codex.args).toContain('model_provider="agentswitch"');
    expect(codex.args).toContain('model_providers.agentswitch={ name = "Key", base_url = "https://api.openai.com/v1", wire_api = "responses", auth = { command = "/n/node", args = ["/n/hook.js","key"] } }');
    expect(codex.env.CODEX_HOME).toBeUndefined();
    // One that signs in with an account is started as before.
    launch({ id: "k4", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/p/home" });
    expect(JSON.parse(readFileSync(join(stateDir, "k4", "settings.json"), "utf8")).apiKeyHelper).toBeUndefined();
    expect(launch({ id: "k5", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok" }).args.join(" ")).not.toContain("model_provider");
  });

  it("hands the key to the agent of a terminal under it, proven by the terminal's hook token, and to nobody else", async () => {
    const { store } = world();
    const keys = new ApiKeys({ store, models: NO_LIST, resolve: gate({ [SEALED]: { site: "https://api.openai.com/", value: "sk-proj-made-up" } }) });
    const own = await keys.create("codex", "Key", { key: SEALED });
    const asked: LaunchRequest[] = [];
    const host = new TerminalHost({ launcher: (req) => { asked.push(req); return { file: "/bin/sh", args: ["-c", "/bin/sleep 30"], env: { PATH: "/usr/bin:/bin" }, hooks: false }; } });
    closers.push(() => host.closeAll());
    const app = new Hono();
    mountTerminals(app, { profiles: store, apiKeys: keys, terminals: { host, audit: { record() { /* not looked at */ } }, agents: ["codex"], style: () => ({}), elsewhere: async () => null } } as unknown as ApiDeps);
    const post = async (path: string, body: unknown, headers: Record<string, string> = {}) => {
      const res = await app.request(path, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(body) });
      return { status: res.status, json: (await res.json()) as Record<string, any> };
    };
    const made = await post("/terminals", { harness: "codex", cwd: tmpdir(), profile: own.id });
    expect(made.status).toBe(201);
    expect(made.json.terminal.profile).toMatchObject({ id: own.id, name: "Key" });
    expect(asked[0]).toMatchObject({ api: { name: "Key" } });
    expect(asked[0]!.configHome).toBeUndefined();
    const id = made.json.terminal.id as string, token = asked[0]!.hookToken;
    expect((await post("/terminals/key", {}, { "x-agentswitch-terminal": id, authorization: `Bearer ${token}` })).json).toEqual({ key: "sk-proj-made-up" });
    expect((await post("/terminals/key", {}, { "x-agentswitch-terminal": id, authorization: "Bearer not-it" })).status).toBe(403);
    // A terminal on the Mac's own has no key to ask for.
    const plain = await post("/terminals", { harness: "codex", cwd: tmpdir(), profile: "default" });
    expect((await post("/terminals/key", {}, { "x-agentswitch-terminal": plain.json.terminal.id, authorization: `Bearer ${asked[1]!.hookToken}` })).status).toBe(409);
  });
});

describe("a Codex thread that last ran under a key profile, resumed (2026-10-24: Model provider `agentswitch` not found)", () => {
  const SEALED = "enc:v1:" + "A".repeat(40);
  const gate = (sealedFor: Record<string, { site: string; value: string }>) => async (token: string, sites: readonly string[]) => {
    const kept = sealedFor[token];
    if (!kept || !sites.includes(kept.site)) throw new Error("refused");
    return { value: kept.value, label: "key" };
  };
  async function resumeWith(o: { profiles: number; asked?: string; noted?: boolean; provider?: string }) {
    const { store } = world();
    const keys = new ApiKeys({ store, resolve: gate({ [SEALED]: { site: "https://api.openai.com/", value: "sk-proj-made-up" } }) });
    const made = [];
    for (let i = 0; i < o.profiles; i++) made.push(await keys.create("codex", `Key ${i + 1}`, { key: SEALED }));
    if (o.noted) store.noteSession("codex", "t1", made[1]!.id);
    const asked: LaunchRequest[] = [];
    const host = new TerminalHost({ launcher: (req) => { asked.push(req); return { file: "/bin/sh", args: ["-c", "/bin/sleep 30"], env: { PATH: "/usr/bin:/bin" }, hooks: false }; } });
    closers.push(() => host.closeAll());
    const app = new Hono();
    const sessions = { codexProvider: (id: string) => (id === "t1" ? o.provider ?? "agentswitch" : null), find: () => null, list: () => [] };
    mountTerminals(app, { profiles: store, apiKeys: keys, sessions, terminals: { host, audit: { record() { /* not looked at */ } }, agents: ["codex"], style: () => ({}), elsewhere: async () => null } } as unknown as ApiDeps);
    const res = await app.request("/terminals/resume", { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ allowContextTransfer: true, harness: "codex", cwd: tmpdir(), agentSessionId: "t1", ...(o.asked ? { profile: o.asked === "first" ? made[0]!.id : o.asked } : {}) }) });
    expect(res.status).toBe(201);
    return { req: asked[0]!, made };
  }

  it("goes on under the only key profile there is when nothing noted which", async () => {
    const { req, made } = await resumeWith({ profiles: 1 });
    expect(req).toMatchObject({ resume: "t1", api: { name: "Key 1" } });
    expect(req.ownProvider).toBeUndefined();
    expect(made).toHaveLength(1);
  });

  it("goes on under the one noted, among several", async () => {
    const { req } = await resumeWith({ profiles: 2, noted: true });
    expect(req).toMatchObject({ api: { name: "Key 2" } });
  });

  it("under one that pays by no key — chosen, or none to tell among several — runs under the user's own provider", async () => {
    for (const o of [{ profiles: 1, asked: "default" }, { profiles: 2 }]) {
      const { req } = await resumeWith(o);
      expect(req.api).toBeUndefined();
      expect(req.ownProvider).toBe(true);
    }
  });

  it("leaves a thread that ran under the account as it was", async () => {
    const { req } = await resumeWith({ profiles: 1, provider: "openai" });
    expect(req.api).toBeUndefined();
    expect(req.ownProvider).toBeUndefined();
    // Asked for under a key profile: that one.
    expect((await resumeWith({ profiles: 1, provider: "openai", asked: "first" })).req).toMatchObject({ api: { name: "Key 1" } });
  });

  it("tells Codex the user's own provider: config.toml's, else OpenAI's, never AgentSwitch's own", () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-codex-home-"));
    const launch = agentLauncher({ binaries: { codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:9", stateDir: mkdtempSync(join(tmpdir(), "agentswitch-state-")), env: { HOME: "/nowhere", CODEX_HOME: home, PATH: "/usr/bin" } });
    const args = (more: Partial<LaunchRequest>) => launch({ id: `c${Math.random().toString(36).slice(2, 8)}`, harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok", resume: "t1", ...more }).args.join(" ");
    expect(args({ ownProvider: true })).toContain('model_provider="openai"');
    writeFileSync(join(home, "config.toml"), 'model = "gpt-6-astra"\nmodel_provider = "azure"\n\n[model_providers.azure]\nname = "Azure"\n');
    expect(args({ ownProvider: true })).toContain('model_provider="azure"');
    writeFileSync(join(home, "config.toml"), '[profiles.x]\nmodel_provider = "elsewhere"\n');
    expect(args({ ownProvider: true })).toContain('model_provider="openai"');
    writeFileSync(join(home, "config.toml"), 'model_provider = "agentswitch"\n');
    expect(args({ ownProvider: true })).toContain('model_provider="openai"');
    // Without it, as before; and a key profile's own provider is never replaced.
    expect(args({})).not.toContain("model_provider");
    expect(args({ ownProvider: true, api: { name: "Key" } })).not.toContain('model_provider="openai"');
  });
});

/** A ChatGPT sign-in as Codex keeps it in `auth.json`: an identity token (a JWT; only its middle part is read) and the
 *  rest, made up. */
const codexAuth = (email: string) => JSON.stringify({ auth_mode: "chatgpt", OPENAI_API_KEY: null, last_refresh: "2026-10-20T00:00:00Z",
  tokens: { id_token: `e30.${Buffer.from(JSON.stringify({ email, "https://api.openai.com/auth": { chatgpt_plan_type: "pro" } })).toString("base64url")}.c2ln`, access_token: "made-up", refresh_token: "made-up", account_id: "acct" } });

describe("a Codex profile that signs in with a ChatGPT account (§6.2)", () => {
  /** The Mac's own Codex folder as the user has it: settings, instructions, a skill, a session, a sign-in. */
  function codexWorld() {
    const w = world();
    const own = join(w.userHome, ".codex");
    mkdirSync(join(own, "skills", "mine"), { recursive: true });
    mkdirSync(join(own, "sessions", "2026", "10", "19"), { recursive: true });
    writeFileSync(join(own, "sessions", "2026", "10", "19", "rollout-2026-10-19T10-00-00-0199-a.jsonl"), "{}\n");
    writeFileSync(join(own, "config.toml"), 'model = "gpt-5.5"\n[projects."/w/app"]\ntrust_level = "trusted"\n');
    writeFileSync(join(own, "AGENTS.md"), "be brief\n");
    writeFileSync(join(own, "auth.json"), codexAuth("me@example.com"));
    return { ...w, own };
  }

  it("is a folder with the user's set-up and the sessions linked and nothing of the account; who is signed in is its own file's", () => {
    const { own, home, store } = codexWorld();
    // The Mac's own says who is signed in there.
    expect(store.all().codex.profiles[0]).toMatchObject({ id: "default", account: "me@example.com" });
    const team = store.create("codex", "Team", "subscription");
    const dir = store.homeOf("codex", team.id)!;
    expect(dir).toBe(join(home, "profiles", "codex", team.id, "home"));
    for (const name of ["config.toml", "AGENTS.md", "skills", "sessions", "archived_sessions"]) {
      expect(lstatSync(join(dir, name)).isSymbolicLink(), name).toBe(true);
      expect(readlinkSync(join(dir, name))).toBe(join(own, name));
    }
    // What the Mac does not have is not invented, but the session folders are made there so both write to one place.
    for (const name of ["rules", "prompts", "plugins", "auth.json", "installation_id"]) expect(existsSync(join(dir, name)), name).toBe(false);
    expect(existsSync(join(own, "archived_sessions"))).toBe(true);
    expect(store.all().codex.profiles.map((p) => [p.name, p.account ?? null])).toEqual([["Default", "me@example.com"], ["Team", null]]);
    writeFileSync(join(dir, "auth.json"), codexAuth("team@example.com"));
    expect(store.all().codex.profiles[1]!.account).toBe("team@example.com");
    // The Mac's own file is as it was.
    expect(codexAccount(join(own, "auth.json"))).toEqual({ account: "me@example.com" });
  });

  it("is kept linked: what the Mac's own has since is linked before a start, a file of the profile's own is never replaced", () => {
    const { own, store } = codexWorld();
    const team = store.create("codex", "Team", "subscription");
    const dir = store.homeOf("codex", team.id)!;
    mkdirSync(join(own, "rules"));
    mkdirSync(join(dir, "prompts"));
    mkdirSync(join(own, "prompts"));
    store.keepLinked("codex", team.id);
    expect(readlinkSync(join(dir, "rules"))).toBe(join(own, "rules"));
    expect(lstatSync(join(dir, "prompts")).isSymbolicLink()).toBe(false);
    // Nothing for one that pays by a key (it has no folder), nor for Default.
    const key = store.create("codex", "Key", "api", { key: "enc:v1:" + "A".repeat(40) });
    store.keepLinked("codex", key.id);
    store.keepLinked("codex", "default");
    expect(store.homeOf("codex", key.id)).toBeNull();
  });

  it("shares the Mac's folder of thread locks, so a thread open in the Mac's own Codex is not written from it too (user #3465)", () => {
    const { own, home, userHome, store } = codexWorld();
    const team = store.create("codex", "Team", "subscription");
    const dir = store.homeOf("codex", team.id)!;
    expect(readlinkSync(join(dir, "thread-writer-locks"))).toBe(join(own, "thread-writer-locks"));
    expect(lstatSync(join(own, "thread-writer-locks")).isDirectory()).toBe(true);
    // A profile from before, whose Codex made a folder of its own: its lock files go, the link takes its place.
    const old = store.create("codex", "Old", "subscription");
    const oldDir = store.homeOf("codex", old.id)!;
    rmSync(join(oldDir, "thread-writer-locks"));
    mkdirSync(join(oldDir, "thread-writer-locks"));
    writeFileSync(join(oldDir, "thread-writer-locks", "0199-a.lock"), "");
    store.keepLinked("codex", old.id);
    expect(readlinkSync(join(oldDir, "thread-writer-locks"))).toBe(join(own, "thread-writer-locks"));
    // Anything else in it — another file, a lock file with something in it, a folder or a link by a lock's name — and
    // the folder is left as it is, everything in it, not linked (review #3498).
    const odd = store.create("codex", "Odd", "subscription");
    const oddDir = store.homeOf("codex", odd.id)!;
    const oddLocks = join(oddDir, "thread-writer-locks");
    const kinds: [string, () => void, () => void][] = [
      ["notes.txt", () => writeFileSync(join(oddLocks, "notes.txt"), "mine"), () => expect(readFileSync(join(oddLocks, "notes.txt"), "utf8")).toBe("mine")],
      ["full lock", () => writeFileSync(join(oddLocks, "0199-b.lock"), "held"), () => expect(readFileSync(join(oddLocks, "0199-b.lock"), "utf8")).toBe("held")],
      ["folder", () => { mkdirSync(join(oddLocks, "0199-c.lock")); writeFileSync(join(oddLocks, "0199-c.lock", "memo.txt"), "m"); }, () => expect(readFileSync(join(oddLocks, "0199-c.lock", "memo.txt"), "utf8")).toBe("m")],
      ["link", () => symlinkSync(join(own, "AGENTS.md"), join(oddLocks, "0199-d.lock")), () => expect(lstatSync(join(oddLocks, "0199-d.lock")).isSymbolicLink()).toBe(true)],
    ];
    for (const [name, make, kept] of kinds) {
      rmSync(oddLocks, { recursive: true, force: true });
      mkdirSync(oddLocks);
      writeFileSync(join(oddLocks, "0199-a.lock"), "");
      make();
      store.keepLinked("codex", odd.id);
      expect(lstatSync(oddLocks).isSymbolicLink(), name).toBe(false);
      expect(existsSync(join(oddLocks, "0199-a.lock")), name).toBe(true);
      kept();
    }
    expect(readFileSync(join(own, "AGENTS.md"), "utf8")).toBe("be brief\n");
    // Held by a Codex of the profile still running (review #3499): kept until no one has it open, then linked.
    const held = { pids: [4242] as number[] | null };
    const asked: string[][] = [];
    const busy = new ProfileStore({ home, userHome, holders: (files) => { asked.push([...files]); return held.pids; } });
    const busyDir = busy.homeOf("codex", old.id)!;
    rmSync(join(busyDir, "thread-writer-locks"));
    mkdirSync(join(busyDir, "thread-writer-locks"));
    writeFileSync(join(busyDir, "thread-writer-locks", "0199-e.lock"), "");
    busy.keepLinked("codex", old.id);
    expect(asked).toEqual([[join(busyDir, "thread-writer-locks", "0199-e.lock")]]);
    expect(lstatSync(join(busyDir, "thread-writer-locks")).isSymbolicLink()).toBe(false);
    expect(existsSync(join(busyDir, "thread-writer-locks", "0199-e.lock"))).toBe(true);
    // Could not be told (no lsof): kept too.
    held.pids = null;
    busy.keepLinked("codex", old.id);
    expect(lstatSync(join(busyDir, "thread-writer-locks")).isSymbolicLink()).toBe(false);
    held.pids = [];
    busy.keepLinked("codex", old.id);
    expect(readlinkSync(join(busyDir, "thread-writer-locks"))).toBe(join(own, "thread-writer-locks"));
    // Isolated, it has its own again.
    store.isolateCodex(team.id, []);
    expect(existsSync(join(dir, "thread-writer-locks"))).toBe(false);
    expect(existsSync(join(own, "thread-writer-locks"))).toBe(true);
  });

  it("goes with its folder, the sessions staying where they are", () => {
    const { own, store } = codexWorld();
    const team = store.create("codex", "Team", "subscription");
    const dir = store.homeOf("codex", team.id)!;
    writeFileSync(join(dir, "auth.json"), codexAuth("team@example.com"));
    store.remove("codex", team.id);
    expect(existsSync(dir)).toBe(false);
    expect(existsSync(join(own, "sessions", "2026", "10", "19", "rollout-2026-10-19T10-00-00-0199-a.jsonl"))).toBe(true);
    expect(readFileSync(join(own, "config.toml"), "utf8")).toContain("gpt-5.5");
    expect(codexAccount(join(own, "auth.json"))).toEqual({ account: "me@example.com" });
  });

  it("reads nobody out of a sign-in by a key, a token that says no address, or no file", () => {
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-codex-auth-"));
    const file = (text: string) => { const f = join(dir, `${Math.random()}.json`); writeFileSync(f, text); return f; };
    expect(codexAccount(file(JSON.stringify({ auth_mode: "apikey", OPENAI_API_KEY: "sk-made-up", tokens: null })))).toEqual({});
    expect(codexAccount(file(JSON.stringify({ tokens: { id_token: `e30.${Buffer.from("{}").toString("base64url")}.x` } })))).toEqual({});
    expect(codexAccount(file(JSON.stringify({ tokens: { id_token: "not a token" } })))).toEqual({});
    expect(codexAccount(file("not json"))).toEqual({});
    expect(codexAccount(join(dir, "missing.json"))).toEqual({});
  });

  it("starts Codex in its folder, its sign-in kept in a file there, on OpenAI's own provider; the hooks asked of that folder", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-codex-profile-launch-"));
    const homes: (string | undefined)[] = [];
    const launch = agentLauncher({ binaries: { codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, env: { PATH: "/usr/bin", HOME: "/Users/u" },
      codexHooks: (home) => { homes.push(home); return true; } });
    const own = launch({ id: "x1", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/profiles/codex/abc123/home" });
    expect(own.env.CODEX_HOME).toBe("/as/profiles/codex/abc123/home");
    expect(own.args.slice(0, 4)).toEqual(["-c", 'cli_auth_credentials_store="file"', "-c", 'model_provider="openai"']);
    expect(own.file).toBe("/bin/codex");
    // The Mac's own: nothing of the kind.
    const plain = launch({ id: "x2", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok" });
    expect(plain.env.CODEX_HOME).toBeUndefined();
    expect(plain.args.join(" ")).not.toMatch(/cli_auth_credentials_store|model_provider/);
    // What is selected on its screen goes to whoever is looking: Codex tells the terminal only where it takes itself to be over SSH.
    expect(plain.env.SSH_TTY).toBe("/dev/tty");
    const others = agentLauncher({ binaries: { "claude-code": "/bin/claude" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, env: { PATH: "/usr/bin", HOME: "/Users/u" } });
    expect(others({ id: "x4", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok" }).env.SSH_TTY).toBeUndefined();
    // One that pays by a key runs in the Mac's own folder, on a provider of its own.
    const keyed = launch({ id: "x3", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok", api: { name: "Key" } });
    expect(keyed.env.CODEX_HOME).toBeUndefined();
    expect(keyed.args.join(" ")).not.toMatch(/cli_auth_credentials_store|model_provider="openai"/);
    expect(homes).toEqual(["/as/profiles/codex/abc123/home", undefined, undefined]);
    // Resumed, the conversation's id still comes first.
    expect(launch({ id: "x4", harness: "codex", cwd: "/w", mode: "manual", hookToken: "tok", configHome: "/as/h", resume: "0199-a" }).args.slice(0, 4)).toEqual(["resume", "-C", "/w", "0199-a"]);
  });

  /** A stand-in for Codex: writes down how it was started (its arguments and folder); `login` answers as told. */
  function fakeCodex(dir: string) {
    const file = join(dir, "codex"), seen = join(dir, "seen"), opened = join(dir, "opened");
    writeFileSync(file, `#!/bin/sh
printf '%s|%s\\n' "$*" "$CODEX_HOME" >> "${seen}"
case " $* " in
  *" login status "*) case "$(cat "$CODEX_HOME/state" 2>/dev/null)" in in) echo "Logged in using ChatGPT" >&2; exit 0 ;; out) echo "Not logged in" >&2; exit 1 ;; *) echo "Error loading configuration: x" >&2; exit 1 ;; esac ;;
  *" login --device-auth "*) [ "$FAKE_LOGIN" = "fail" ] && { echo "device code request failed with status 403" >&2; exit 1; }; echo "Successfully logged in"; exit 0 ;;
esac
echo "codex itself"
`);
    chmodSync(file, 0o755);
    const browser = join(dir, "browser");
    writeFileSync(browser, `#!/bin/sh\nprintf '%s\\n' "$*" >> "${opened}"\n`);
    chmodSync(browser, 0o755);
    return { file, seen, opened, browser };
  }

  it("starts at Codex's device sign-in where nobody is signed in: its page in the profile's browser, then Codex in the same process", () => {
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-codex-signin-"));
    const { file, seen, opened, browser } = fakeCodex(dir);
    const launch = agentLauncher({ binaries: { codex: file }, hookUrl: () => "http://127.0.0.1:4711", stateDir: join(dir, "state"), env: { PATH: "/usr/bin:/bin", HOME: "/Users/u" } });
    const home = join(dir, "home");
    const plan = launch({ id: "s1", harness: "codex", cwd: dir, mode: "manual", hookToken: "tok", configHome: home, signIn: true, browserKey: "codex.abc123" });
    expect(plan.file).toBe("/bin/sh");
    // The terminal's `BROWSER` is the program that asks the service to open a page in the profile's browser; here a
    // stand-in that writes the page down.
    const run = (env: Record<string, string>) => spawnSync(plan.file, plan.args, { env: { ...plan.env, ...env, BROWSER: browser }, encoding: "utf8", timeout: 10_000 });
    const ok = run({});
    expect(ok.status).toBe(0);
    expect(ok.stdout).toContain("Successfully logged in");
    expect(ok.stdout).toContain("codex itself");
    // (Its `--help`, asked once when the terminal was planned, is not part of the sign-in.)
    const lines = readFileSync(seen, "utf8").trim().split("\n").filter((l) => !l.startsWith("--help|"));
    expect(lines[0]).toBe(`-c cli_auth_credentials_store="file" login --device-auth|${home}`);
    expect(lines[1]).toMatch(new RegExp(`^-c cli_auth_credentials_store="file" -c model_provider="openai" -c notify=.*\\|${home}$`));
    // The page is opened in the background: given a moment.
    for (let i = 0; i < 50 && !existsSync(opened); i++) spawnSync("/bin/sleep", ["0.1"]);
    expect(readFileSync(opened, "utf8").trim()).toBe(CODEX_DEVICE_PAGE);
    // A sign-in that does not finish ends the terminal, saying so; Codex itself is not started (its own first screen
    // would offer the system's browser).
    writeFileSync(seen, "");
    const failed = run({ FAKE_LOGIN: "fail" });
    expect(failed.status).toBe(1);
    expect(failed.stderr).toContain("没有登录上");
    expect(failed.stdout).not.toContain("codex itself");
    expect(readFileSync(seen, "utf8").trim().split("\n")).toHaveLength(1);
    // A profile without a browser of its own: the page is not opened anywhere; the screen says where to go.
    const bare = launch({ id: "s2", harness: "codex", cwd: dir, mode: "manual", hookToken: "tok", configHome: home, signIn: true });
    expect(bare.env.AGENTSWITCH_SIGN_IN_PAGE).toBeUndefined();
    expect(plan.env.AGENTSWITCH_SIGN_IN_PAGE).toBe(CODEX_DEVICE_PAGE);
  });

  it("is told apart by asking Codex itself, in that folder; when it does not say, nothing is assumed", async () => {
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-codex-status-"));
    const { file, seen } = fakeCodex(dir);
    const folder = (state: string) => { const d = mkdtempSync(join(dir, "home-")); writeFileSync(join(d, "state"), state); return d; };
    const out = folder("out");
    expect(await codexSignedIn(file, folder("in"))).toBe(true);
    expect(await codexSignedIn(file, out)).toBe(false);
    expect(await codexSignedIn(file, folder("broken"))).toBeNull();
    expect(await codexSignedIn(join(dir, "nothing-here"), out)).toBeNull();
    expect(readFileSync(seen, "utf8").split("\n")[1]).toBe(`-c cli_auth_credentials_store="file" login status|${out}`);
  });
});

describe("a Claude sign-in put away (profiles/claudeLogin.ts)", () => {
  it("names the keychain entry after the config folder, and the user's own without one", async () => {
    const { claudeKeychainService, forgetClaudeLogin } = await import("../src/profiles/claudeLogin.js");
    expect(claudeKeychainService(null)).toBe("Claude Code-credentials");
    // sha256("/tmp/x/home") starts 9b2f…: the first eight, as Claude Code names it.
    expect(claudeKeychainService("/tmp/x/home")).toMatch(/^Claude Code-credentials-[0-9a-f]{8}$/);
    expect(claudeKeychainService("/tmp/x/home")).not.toBe(claudeKeychainService("/tmp/y/home"));
    const ran: string[][] = [];
    await forgetClaudeLogin("/tmp/x/home", "/nowhere", "darwin", async (file, args) => { ran.push([file, ...args]); });
    await forgetClaudeLogin(null, "/nowhere", "darwin", async () => { throw new Error("The specified item could not be found in the keychain."); });
    expect(ran).toEqual([["/usr/bin/security", "delete-generic-password", "-s", claudeKeychainService("/tmp/x/home")]]);
  });

  it("is asked for when a Claude profile is deleted and when Default's identity is reset, and for nothing else", async () => {
    const { mountProfiles } = await import("../src/api/profiles.js");
    const { ProfileStore } = await import("../src/profiles/store.js");
    const { Hono } = await import("hono");
    const { mkdtempSync, writeFileSync } = await import("node:fs");
    const { tmpdir } = await import("node:os");
    const { join } = await import("node:path");
    const home = mkdtempSync(join(tmpdir(), "as-login-")), userHome = mkdtempSync(join(tmpdir(), "as-login-user-"));
    writeFileSync(join(userHome, ".claude.json"), JSON.stringify({ userID: "u" }));
    const store = new ProfileStore({ home, userHome });
    const forgotten: (string | null)[] = [];
    const app = new Hono();
    mountProfiles(app, { profiles: store, forgetClaudeLogin: async (dir: string | null) => { forgotten.push(dir); } } as never);
    const claude = store.create("claude-code", "Work", "subscription"), codex = store.create("codex", "Work", "subscription");
    const claudeHome = store.homeOf("claude-code", claude.id);
    expect((await app.request(`/profiles/codex/${codex.id}`, { method: "DELETE" })).status).toBe(200);
    expect(forgotten).toEqual([]);
    expect((await app.request(`/profiles/claude-code/${claude.id}`, { method: "DELETE" })).status).toBe(200);
    expect(forgotten).toEqual(claudeHome ? [claudeHome] : []);
    expect(claudeHome).not.toBeNull();
    expect((await app.request("/profiles/claude-code/default/reset-identity", { method: "POST" })).status).toBe(200);
    expect(forgotten).toEqual([claudeHome, null]);
  });
});

describe("Grok profiles", () => {
  it("gives an account profile a folder of its own: GROK_HOME, the email in its auth.json, and nothing else of it", () => {
    const { store, home } = world();
    // A Grok profile signs in with an account, in a folder of its own.
    expect(store.all().grok).toMatchObject({ creatable: true, kinds: ["subscription", "api"] });
    const work = store.create("grok", "Work", "subscription");
    const dir = store.homeOf("grok", work.id)!;
    expect(dir).toBe(join(home, "profiles", "grok", work.id, "home"));
    expect(existsSync(dir)).toBe(true);
    // Nobody is signed in there yet: the folder is made empty, not copied from the Mac's own.
    expect(store.all().grok.profiles.find((p) => p.id === work.id)?.account).toBeUndefined();

    // Who is signed in is the `email` of its one entry; a token beside it is never read, nor stored.
    writeFileSync(join(dir, "auth.json"), JSON.stringify({ "xai-account": { email: "work@example.com", access_token: "must-not-be-read" } }));
    expect(store.all().grok.profiles.find((p) => p.id === work.id)?.account).toBe("work@example.com");
    expect(JSON.stringify(store.all())).not.toContain("must-not-be-read");

    // `Default` is the Mac's own folder (the tests' `GROK_HOME`).
    writeFileSync(join(process.env.GROK_HOME!, "auth.json"), JSON.stringify({ a: { email: "me@example.com" } }));
    expect(store.accountOf("grok", "default")).toBe("me@example.com");

    // Not a folder that shares the Mac's own, and no key: a Grok profile cannot be made that way.
    expect(() => store.create("grok", "Key", "api", { key: "enc:v1:" + "A".repeat(40) })).toThrow(ProfileError);
    // Gone whole, its sign-in with it.
    store.remove("grok", work.id);
    expect(existsSync(join(home, "profiles", "grok", work.id))).toBe(false);
  });

  it("reads only the email from Grok's auth.json", () => {
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-grok-auth-"));
    const file = (text: string) => { const f = join(dir, `${Math.random()}.json`); writeFileSync(f, text); return f; };
    expect(grokAccount(file(JSON.stringify({ xai: { email: "a@example.com", access_token: "secret" } })))).toEqual({ account: "a@example.com" });
    expect(grokAccount(file(JSON.stringify({ xai: { access_token: "secret", refresh_token: "also-secret" } })))).toEqual({});
    expect(grokAccount(file(JSON.stringify({})))).toEqual({});
    expect(grokAccount(file(JSON.stringify([])))).toEqual({});
    expect(grokAccount(file("not json"))).toEqual({});
    expect(grokAccount(join(dir, "missing.json"))).toEqual({});
  });

  it("starts Grok in its profile's folder: GROK_HOME, and the hooks and the kit written there", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-grok-profile-launch-"));
    const homes: (string | undefined)[] = [], kits: (string | undefined)[] = [];
    const launch = agentLauncher({ binaries: { grok: "/bin/grok" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/h/hook.js", env: { PATH: "/usr/bin", HOME: "/Users/u" },
      grokHooks: (home) => { homes.push(home); return true; }, grokKit: (home) => { kits.push(home); return true; } });
    const own = launch({ id: "g1", harness: "grok", cwd: "/tmp", mode: "manual", hookToken: "tok", configHome: "/as/profiles/grok/abc123/home" });
    expect(own.env.GROK_HOME).toBe("/as/profiles/grok/abc123/home");
    expect(homes).toEqual(["/as/profiles/grok/abc123/home"]);
    expect(kits).toEqual(["/as/profiles/grok/abc123/home"]);
    expect(own.env.AGENTSWITCH_TERMINAL_NODE).toBe("/n/node");
    // The Mac's own: no folder of ours, so the hooks and the kit are asked with none and Grok keeps its own `GROK_HOME`.
    const plain = launch({ id: "g2", harness: "grok", cwd: "/tmp", mode: "manual", hookToken: "tok" });
    expect(plain.env.GROK_HOME).toBeUndefined();
    expect(homes.at(-1)).toBeUndefined();
    expect(kits.at(-1)).toBeUndefined();
  });

  it("marks a trusted folder in the profile's own trusted_folders.toml", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-grok-trust-"));
    const grok = mkdtempSync(join(tmpdir(), "agentswitch-grok-trust-home-"));
    const launch = agentLauncher({ binaries: { grok: "/bin/grok" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, env: { PATH: "/usr/bin", HOME: "/Users/u" }, trustedFolders: () => ["/w/app"] });
    launch({ id: "g1", harness: "grok", cwd: "/w/app", mode: "manual", hookToken: "tok", configHome: grok });
    // `GROK_HOME` is set before the trusted folders are written, so they land in the profile's folder, not the Mac's own.
    expect(readFileSync(join(grok, "trusted_folders.toml"), "utf8")).toContain('[folders."/w/app"]');
    expect(existsSync(join(process.env.GROK_HOME!, "trusted_folders.toml"))).toBe(false);
  });

  it("lists a Grok profile's sessions beside the Mac's own, and opens and deletes them where they are", async () => {
    const root = mkdtempSync(join(tmpdir(), "agentswitch-grok-sessions-"));
    const own = join(root, "own"), theirs = join(root, "theirs");
    const write = (sessions: string, id: string, cwd: string, text: string) => {
      const dir = join(sessions, encodeURIComponent(cwd), id);
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "summary.json"), JSON.stringify({ info: { id, cwd }, created_at: 1_790_000_000, updated_at: 1_790_000_100 }));
      writeFileSync(join(dir, "updates.jsonl"), [
        JSON.stringify({ timestamp: 1_790_000_000, params: { update: { sessionUpdate: "user_message_chunk", content: { type: "text", text } } } }),
        JSON.stringify({ timestamp: 1_790_000_050, params: { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "ok" } } } }),
      ].join("\n") + "\n");
      return dir;
    };
    const mine = write(own, "a1b2c3d4e5f6", "/w/one", "the Mac's own session");
    const profile = write(theirs, "b1b2c3d4e5f6", "/w/two", "the profile's session");
    const monitor = new SessionMonitor({ claudeProjects: join(root, "none"), codexSessions: join(root, "none-codex"), opencodeDb: join(root, "none.db"), grokSessions: own, grokProfileSessions: () => [theirs], excluded: [] });
    expect(monitor.list().map((s) => [s.harness, s.id, s.cwd])).toEqual(expect.arrayContaining([
      ["grok", "a1b2c3d4e5f6", "/w/one"], ["grok", "b1b2c3d4e5f6", "/w/two"],
    ]));
    expect(monitor.locate("grok", "b1b2c3d4e5f6")).toBe(join(profile, "updates.jsonl"));
    expect(monitor.read("grok", "b1b2c3d4e5f6")?.messages[0]?.text).toContain("the profile's session");
    expect((await monitor.remove("grok", "b1b2c3d4e5f6")).removed).toEqual([profile]);
    expect(existsSync(profile)).toBe(false);
    expect(existsSync(mine)).toBe(true);
  });
});

describe("Grok profiles over HTTP", () => {
  it("makes one with no telemetry word sent, renames it, and refuses a name another has", async () => {
    const { store } = world();
    const app = new Hono<any>();
    mountProfiles(app, { profiles: store } as ApiDeps);
    // The Mac sends no `telemetry` for an agent that is not Claude Code (it would be refused as Claude's alone).
    const made = await app.request("/profiles", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ agent: "grok", name: "Work", kind: "subscription" }) });
    expect(made.status).toBe(201);
    const id = (await made.json()).profile.id;
    expect(store.homeOf("grok", id)).not.toBeNull();

    const renamed = await app.request(`/profiles/grok/${id}/name`, { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ name: "  Home  " }) });
    expect(renamed.status).toBe(200);
    expect((await renamed.json()).agents.grok.profiles.find((p: { id: string }) => p.id === id).name).toBe("Home");
    expect((await app.request(`/profiles/grok/${id}/name`, { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ name: "Default" }) })).status).toBe(409);
    expect((await app.request(`/profiles/grok/default/name`, { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ name: "Mine" }) })).status).toBe(404);
  });
});

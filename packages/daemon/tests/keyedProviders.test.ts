/** OpenCode, pi and Grok under a profile that pays by a key (docs/profiles-v0.md §3.6.3). */
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { afterEach, describe, expect, it } from "vitest";
import { ApiKeys, probeModels } from "../src/profiles/apiKeys.js";
import { ProfileStore } from "../src/profiles/store.js";
import { mountProfiles } from "../src/api/profiles.js";
import { claudeAcpSettings } from "../src/terminals/acp.js";
import agentswitch from "../src/terminals/piExtension.js";
import { withGrokProvider } from "../src/terminals/keyedProviders.js";
import { agentLauncher } from "../src/terminals/launch.js";

const dirs: string[] = [];
const tmp = () => { const d = mkdtempSync(join(tmpdir(), "as-keyed-")); dirs.push(d); return d; };
afterEach(() => { for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true }); });

const KEY = "asv:1:abcdefghijklmnopqrstuvwx";
const relay = { name: "Relay", baseUrl: "https://relay.example/v1", model: "z/glm-5", models: ["b.2", "z/glm-5"] };
const launcher = (stateDir: string, more: Record<string, unknown> = {}) => agentLauncher({ binaries: { pi: "/bin/pi", opencode: "/bin/opencode", grok: "/bin/grok" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/h/it's.js", env: { PATH: "/usr/bin", HOME: "/nowhere" }, ...more });
const base = { cwd: "/tmp", mode: "manual" as const, hookToken: "tok" };

describe("a key profile of OpenCode, pi and Grok", () => {
  it("is kept with its address, model and API; without an address or a model it is refused", () => {
    const store = new ProfileStore({ home: tmp(), userHome: tmp() });
    for (const agent of ["opencode", "pi", "grok"] as const) {
      const p = store.create(agent, "Relay", "api", { key: KEY, baseUrl: "https://relay.example/v1/", model: "z/glm-5", wire: "messages" });
      expect(store.all()[agent].profiles.find((x) => x.id === p.id)?.api).toEqual({ baseUrl: "https://relay.example/v1", model: "z/glm-5", wire: "messages" });
      expect(JSON.stringify(store.all())).not.toContain(KEY);
      expect(() => store.create(agent, "No model", "api", { key: KEY, baseUrl: "https://relay.example/v1" })).toThrow(/模型/);
      store.setApi(agent, p.id, { key: KEY, baseUrl: "https://relay.example/v1", model: "z/glm-5" });
      expect(store.apiOf(agent, p.id)?.wire).toBe("chat");
    }
    expect(() => store.create("pi", "No address", "api", { key: KEY, model: "m" })).toThrow(/地址/);
    expect(() => store.create("codex", "Chat", "api", { key: KEY, wire: "chat" })).toThrow(/one API/);
    expect(store.homeOf("grok", store.all().grok.profiles[1]!.id)).not.toBeNull();
    expect(store.homeOf("pi", store.all().pi.profiles[1]!.id)).toBeNull();
  });

  it("is asked for its models as its API is, and keeps the API it has unless told another", async () => {
    const asked: { url: string; headers: Record<string, string> }[] = [];
    const answer = (async (url: string, init: { headers: Record<string, string> }) => { asked.push({ url: String(url), headers: init.headers }); return new Response(JSON.stringify({ data: [{ id: "m1" }] }), { headers: { "content-type": "application/json" } }); }) as unknown as typeof fetch;
    await probeModels("pi", "https://relay.example/v1", "sk-made-up", answer, { wire: "messages" });
    await probeModels("pi", "https://relay.example/v1", "sk-made-up", answer, { wire: "chat" });
    expect(asked.map((a) => a.url)).toEqual(["https://relay.example/v1/models?limit=1000", "https://relay.example/v1/models"]);
    expect(asked[0]!.headers["x-api-key"]).toBe("sk-made-up");
    expect(asked[1]!.headers["x-api-key"]).toBeUndefined();

    const store = new ProfileStore({ home: tmp(), userHome: tmp() });
    const wires: unknown[] = [];
    const keys = new ApiKeys({ store, resolve: async () => ({ value: "sk-made-up" }), probe: async (_a, _b, _k, _v, o) => { wires.push(o?.wire); return { models: ["m1", "m2"] }; } });
    const p = await keys.create("opencode", "Relay", { key: KEY, baseUrl: "https://relay.example/v1", model: "m1", wire: "responses" });
    await keys.set("opencode", p.id, { key: null, baseUrl: "https://relay.example/v1", model: "m2" });
    expect(store.apiOf("opencode", p.id)).toMatchObject({ wire: "responses", model: "m2", models: ["m1", "m2"] });
    expect(wires).toEqual(["responses", "responses"]);
    // Another API at the same address: its list is asked for again.
    await keys.set("opencode", p.id, { key: null, baseUrl: "https://relay.example/v1", model: "m2", wire: "messages" });
    expect(wires).toEqual(["responses", "responses", "messages"]);
    await expect(keys.models("pi", { key: KEY })).rejects.toThrow(/地址/);
  });

  it("pi: the address is a provider its extension registers, the key a command", () => {
    const plan = launcher(tmp())({ ...base, id: "p1", harness: "pi", api: { ...relay, wire: "messages" } });
    expect(plan.args.slice(-2)).toEqual(["--model", "agentswitch/z/glm-5"]);
    const given: [string, any][] = [];
    const was = process.env.AGENTSWITCH_PI_PROVIDER;
    process.env.AGENTSWITCH_PI_PROVIDER = plan.env.AGENTSWITCH_PI_PROVIDER;
    try { agentswitch({ on: () => undefined, registerProvider: (n: string, c: unknown) => given.push([n, c]) } as never); }
    finally { if (was === undefined) delete process.env.AGENTSWITCH_PI_PROVIDER; else process.env.AGENTSWITCH_PI_PROVIDER = was; }
    // Anthropic's SDK adds the `/v1` itself.
    expect(given[0]).toMatchObject(["agentswitch", { baseUrl: "https://relay.example", api: "anthropic-messages", apiKey: "!'/n/node' '/h/it'\\''s.js' key" }]);
    expect(given[0]![1].models.map((m: { id: string }) => m.id)).toEqual(["z/glm-5", "b.2"]);
    // One gone on with names its model with the provider before it, once.
    expect(launcher(tmp())({ ...base, id: "p2", harness: "pi", model: "agentswitch/b.2", resume: "s1", api: relay }).args).toContain("agentswitch/b.2");
    // Another terminal is told of none, whatever the service's own environment has.
    expect(launcher(tmp(), { env: { PATH: "/usr/bin", AGENTSWITCH_PI_PROVIDER: "{}" } })({ ...base, id: "p3", harness: "pi" }).env.AGENTSWITCH_PI_PROVIDER).toBeUndefined();
  });

  it("OpenCode: a provider in the terminal's own configuration, the program started with the key asked for", () => {
    const stateDir = tmp(), dir = tmp();
    const hook = join(dir, "it's.cjs"), program = join(dir, "opencode");
    writeFileSync(hook, 'if (process.env.NO_KEY) process.exit(1); console.log("the-key")');
    writeFileSync(program, '#!/bin/sh\necho "$AGENTSWITCH_API_KEY $*"\n', { mode: 0o700 });
    const launch = launcher(stateDir, { node: process.execPath, hookScript: hook, binaries: { opencode: program } });
    const plan = launch({ ...base, id: "o1", harness: "opencode", effort: "high", api: relay });
    const config = JSON.parse(readFileSync(plan.env.OPENCODE_CONFIG!, "utf8"));
    expect(config.providers.agentswitch).toMatchObject({ package: "@opencode/ai/providers/openai-compatible", settings: { baseURL: "https://relay.example/v1", apiKey: "{env:AGENTSWITCH_API_KEY}" }, models: { "z/glm-5": {}, "b.2": {} } });
    expect(JSON.parse(plan.env.OPENCODE_CONFIG_CONTENT!).model).toBe("agentswitch/z/glm-5");
    expect(plan.env.AGENTSWITCH_API_KEY).toBeUndefined();
    expect(statSync(plan.file).mode & 0o077).toBe(0);
    expect(execFileSync(plan.file, ["--standalone", "a b"], { encoding: "utf8" })).toBe("the-key --standalone a b\n");
    expect(() => execFileSync(plan.file, [], { env: { ...process.env, NO_KEY: "1" }, stdio: "ignore" })).toThrow();
    // Without a key: the program itself, no provider.
    const plain = launch({ ...base, id: "o2", harness: "opencode" });
    expect(plain.file).toBe(program);
    expect(JSON.parse(readFileSync(plain.env.OPENCODE_CONFIG!, "utf8")).providers).toBeUndefined();
  });

  it("Grok: tables of ours in the profile's own config.toml, replaced one by one; what else is there stays", () => {
    const home = tmp();
    writeFileSync(join(home, "config.toml"), '[ui]\ntheme = "dark"\n\n[model."b.2"]\nmodel = "mine"\n');
    const launch = launcher(tmp());
    const plan = launch({ ...base, id: "g1", harness: "grok", configHome: home, api: { ...relay, wire: "responses" } });
    expect(JSON.parse(plan.env.GROK_CONFIG!)).toEqual({ models: { default: "z/glm-5" } });
    const text = readFileSync(join(home, "config.toml"), "utf8");
    expect(text).toContain('[model."z/glm-5"]\nmodel = "z/glm-5"\nname = "z/glm-5"\nbase_url = "https://relay.example/v1"\napi_backend = "responses"\nauth_provider = "agentswitch"');
    expect(text.match(/\[model\."b\.2"\]/g)).toHaveLength(1);
    // Grok writes a table of its own between ours: it stays, ours are not doubled, a model gone from the list goes.
    const mixed = text.replace('[model."z/glm-5"]', '[marketplace]\nkept = true\n\n[model."z/glm-5"]');
    const next = withGrokProvider(mixed, { ...relay, model: "new", models: ["new"] }, undefined, "/n/node", "/h/hook.js");
    expect(next).toContain("[marketplace]\nkept = true");
    expect(next).toContain('theme = "dark"');
    expect(next).toContain('model = "mine"');
    expect(next).not.toContain("z/glm-5");
    expect(next.match(/\[auth_provider\.agentswitch\]/g)).toHaveLength(1);
    expect(withGrokProvider(next, { ...relay, model: "new", models: ["new"] }, undefined, "/n/node", "/h/hook.js")).toBe(next);
    expect(() => launch({ ...base, id: "g2", harness: "grok", api: relay })).toThrow(/目录/);
    expect(existsSync("/nowhere/.grok")).toBe(false);
  });
});

describe("Default with an address and a key", () => {
  it("is given them and goes back to the Mac's own sign-in; Grok's is not", async () => {
    const store = new ProfileStore({ home: tmp(), userHome: tmp() });
    const app = new Hono();
    mountProfiles(app, { profiles: store, apiKeys: new ApiKeys({ store, resolve: async () => ({ value: "sk-made-up" }), probe: async () => ({ models: ["m1"] }) }) } as never);
    const put = (agent: string, id: string, body: unknown) => app.request(`/profiles/${agent}/${id}/api`, { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    for (const agent of ["claude-code", "codex", "opencode", "pi", "agy"] as const) {
      expect(store.all()[agent].defaultKey).toBe(true);
      expect((await put(agent, "default", { key: KEY, baseUrl: "https://relay.example/v1", model: "m1" })).status).toBe(200);
      expect(store.all()[agent].profiles).toMatchObject([{ id: "default", name: "Default", kind: "api", api: { baseUrl: "https://relay.example/v1", model: "m1" } }]);
      expect((await put(agent, "default", { off: true })).status).toBe(200);
      expect(store.kindOf(agent, "default")).toBe("subscription");
      expect(store.apiOf(agent, "default")).toBeNull();
      expect((await put(agent, "default", { off: true })).status).toBe(200);
    }
    expect(store.all().grok.defaultKey).toBeUndefined();
    expect((await put("grok", "default", { key: KEY, baseUrl: "https://relay.example/v1", model: "m1" })).status).toBe(400);
    const own = store.create("pi", "Relay", "api", { key: KEY, baseUrl: "https://relay.example/v1", model: "m1" });
    expect((await put("pi", own.id, { off: true })).status).toBe(400);
    const account = store.create("codex", "Work", "subscription");
    expect((await put("codex", account.id, { key: KEY, model: "m1" })).status).toBe(400);
  });

  it("Claude Code: the user's own token and address are not used beside the key", () => {
    const launch = launcher(tmp(), { binaries: { "claude-code": "/bin/claude" }, env: { PATH: "/usr/bin", HOME: "/nowhere", ANTHROPIC_AUTH_TOKEN: "users-own", ANTHROPIC_API_KEY: "users-own" } });
    const settings = (req: Record<string, unknown>) => { const p = launch({ ...base, id: "c1", harness: "claude-code", ...req }); return { p, env: JSON.parse(readFileSync(p.args[1]!, "utf8")).env ?? {} }; };
    const blank = { ANTHROPIC_AUTH_TOKEN: "", ANTHROPIC_API_KEY: "" };
    const keyed = settings({ api: { name: "Default", baseUrl: "https://relay.example", model: "m1" } });
    expect(keyed.env).toMatchObject({ ...blank, ANTHROPIC_BASE_URL: "https://relay.example" });
    expect(JSON.stringify(keyed.p)).not.toContain("users-own");
    expect(settings({ api: { name: "Default" } }).env).toMatchObject({ ...blank, ANTHROPIC_BASE_URL: "https://api.anthropic.com" });
    // One linked to the user's settings the same; one with settings of its own keeps what the user wrote there.
    expect(settings({ configHome: tmp(), api: { name: "Old" } }).env).toMatchObject(blank);
    expect(settings({ configHome: tmp(), isolated: true, api: { name: "New" } }).env.ANTHROPIC_AUTH_TOKEN).toBeUndefined();
    // Without a key nothing of the user's is touched.
    const plain = settings({});
    expect(plain.env.ANTHROPIC_AUTH_TOKEN).toBeUndefined();
    expect(plain.p.env.ANTHROPIC_AUTH_TOKEN).toBe("users-own");
    // Over ACP the same, in the settings its adapter is given.
    const file = join(tmp(), "settings.json");
    writeFileSync(file, JSON.stringify({ apiKeyHelper: "k", env: blank }));
    expect(JSON.parse(readFileSync(claudeAcpSettings(file, true)!, "utf8"))).toEqual({ apiKeyHelper: "k", env: blank });
    expect(JSON.parse(readFileSync(claudeAcpSettings(file)!, "utf8"))).toEqual({});
  });
});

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
    writeFileSync(join(home, "config.toml"), '# mine\n[ui]\ntheme = "dark"\n\n[model."b.2"]\nmodel = "mine"\n');
    const launch = launcher(tmp());
    const plan = launch({ ...base, id: "g1", harness: "grok", configHome: home, api: { ...relay, wire: "responses" } });
    expect(JSON.parse(plan.env.GROK_CONFIG!)).toEqual({ models: { default: "z/glm-5" } });
    const text = readFileSync(join(home, "config.toml"), "utf8");
    expect(text).toContain('[model."z/glm-5"] # AgentSwitch\nmodel = "z/glm-5"\nname = "z/glm-5"\nbase_url = "https://relay.example/v1"\napi_backend = "responses"\nauth_provider = "agentswitch"');
    expect(text.match(/\[model\."b\.2"\]/g)).toHaveLength(1);
    // Grok writes a table of its own between ours: it stays, ours are not doubled, a model gone from the list goes.
    const mixed = text.replace('[model."z/glm-5"]', '[marketplace]\nkept = true\n\n# about the next\n[model."z/glm-5"]');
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

describe("Grok's config.toml (review #4713)", () => {
  const api = { name: "Relay", baseUrl: "https://relay.example/v1", model: "m" };
  const render = (text: string, over: Partial<typeof api> = {}) => withGrokProvider(text, { ...api, ...over }, undefined, "/n/node", "/h/hook.js");

  it("goes to xAI's own address when the profile names none", () => {
    expect(withGrokProvider("", { name: "Own", model: "m" }, undefined, "/n", "/h")).toContain('base_url = "https://api.x.ai/v1"');
  });

  it("keeps what is the user's: comments, a table that only uses our key, a line added to a table of ours", () => {
    const user = '# top\n[model.custom]\nmodel = "custom"\nbase_url = "https://relay.example/v1"\nauth_provider = "agentswitch"\ncontext_window = 4096\n';
    expect(render(user)).toContain(user);
    const mixed = `${render("")}\n# my notes on the UI\n[ui]\ntheme = "dark"\n`;
    expect(render(mixed)).toContain("# my notes on the UI\n[ui]");
    // Added to a table of ours: it stays with it, at the address of now, also when the model is no longer listed.
    const added = render("").replace('api_backend = "chat_completions"\n', 'api_backend = "chat_completions"\ncontext_window = 4096\n');
    const moved = render(added, { baseUrl: "https://other.example/v1", model: "n" });
    expect(moved).toContain("context_window = 4096");
    expect(moved).not.toContain("relay.example");
    expect(render(moved, { baseUrl: "https://other.example/v1", model: "n" })).toBe(moved);
  });

  it("knows a header from a string, an array or a comment that looks like one", () => {
    for (const user of [
      'notes = """\n[auth_provider.agentswitch]\n\\"""quoted\n"""\n',
      "notes = \'\'\'\n[model.m]\n\'\'\'\n",
      'list = [\n  "a", # ]\n  [ "[model.m]" ],\n]\n# [model.m]\n',
      'four = """a""""\nnext = 1\n',
    ]) {
      const out = render(user);
      expect(out.startsWith(user.trimEnd())).toBe(true);
      expect(out).toContain('[model."m"] # AgentSwitch');
      expect(render(out)).toBe(out);
    }
  });

  it.each(["[model.m] # mine", "[model.'m']", '[ model . "m" ]', '[model."\\u006d"]'])("a model the user has as %s is not named twice", (head) => {
    const user = `${head}\nmodel = "mine"\n`;
    const out = render(user);
    expect(out).toContain(user);
    expect(out).not.toContain('[model."m"] # AgentSwitch');
  });

  it("leaves a file it cannot follow, or that says otherwise where ours must stand, as it is, and starts nothing", () => {
    for (const user of ['a = """\nnot closed', "[model", "x = [1,\n", "= 1", 'model.m.model = "x"\n', '[model]\nm = { model = "x" }\n', "[auth_provider.agentswitch]\ncommand = \"mine\"\n",
      '[model.away]\nauth_provider = "agentswitch"\n',
      '[model.away]\nbase_url = "https://elsewhere.example/v1"\nauth_provider = "agentswitch"\n']) {
      expect(() => render(user), user).toThrow(/config\.toml/);
      const home = tmp();
      writeFileSync(join(home, "config.toml"), user);
      expect(() => launcher(tmp())({ ...base, id: "gx", harness: "grok", configHome: home, api })).toThrow(/config\.toml/);
      expect(readFileSync(join(home, "config.toml"), "utf8")).toBe(user);
    }
  });
});

describe("whole keys and values, and saves that cross (review #4722)", () => {
  const api = { name: "Relay", baseUrl: "https://relay.example/v1", model: "m" };
  const render = (text: string) => withGrokProvider(text, api, undefined, "/n/node", "/h/hook.js");

  it("keeps the user's fields under their own header, a long value whole, and a key once however it is written", () => {
    const helper = render(render("").replace("command =", "timeout = 30\ncommand ="));
    expect(helper).toMatch(/\[auth_provider\.agentswitch\] # AgentSwitch\ncommand = .*\ntimeout = 30\n/);
    expect(helper.match(/\[auth_provider/g)).toHaveLength(1);
    expect(render(helper)).toBe(helper);
    const notes = 'notes = """\nname = blue\nmodel = red\n"""\n';
    const long = render(render("") + notes);
    expect(long).toContain(notes);
    expect(render(long)).toBe(long);
    const quoted = render(`${render("").replace("name =", '"name" =').replace("model = ", "'model' = ")}context_window = 1\n`);
    expect(quoted.match(/^["']?name["']? =/gm)).toHaveLength(1);
    expect(quoted).toContain("context_window = 1");
    expect(() => render(`${render("")}name.first = "x"\n`)).toThrow(/config\.toml/);
  });

  it("tables under ours, comments after our values and a mark only mentioned are the user's (review #4727)", () => {
    const sub = '\n[model."m".options]\nx = 1\n';
    const out = render(render("") + sub);
    expect(out).toContain('[model."m".options]\nx = 1');
    expect(out).toContain('[model."m"] # AgentSwitch\nmodel = "m"');
    expect(render(out)).toBe(out);
    // The model no longer listed: what is under it keeps it.
    expect(withGrokProvider(out, { ...api, model: "n" }, undefined, "/n", "/h")).toContain('[model."m"] # AgentSwitch\nmodel = "m"');
    const mine = '[model.mine] # like # AgentSwitch\nmodel = "mine"\n';
    expect(render(mine)).toContain(mine);
    const said = render(render("").replace('name = "m"', 'name = "m" # my note'));
    expect(said).toContain("# my note");
    expect(render(said)).toBe(said);
  });

  it("a file that already says something twice is left as it is, also in a table of ours", () => {
    const ours = render("");
    for (const user of [ours.replace('name = "m"\n', 'name = "m"\nname = "other"\n'), `${ours}\n[model."m"] # AgentSwitch\nmodel = "m"\n`, ours.replace("command =", 'command = "x"\ncommand =')]) {
      expect(user).not.toBe(ours);
      expect(() => render(user), user).toThrow(/config\.toml/);
    }
  });

  it("a value where a table stands is refused, by the whole name; arrays of tables are each their own", () => {
    for (const user of ["[auth_provider.agentswitch.command]\nx = 1\n", '[model."m".name]\nx = 1\n', "a.b = 1\n[a.b.c]\n", "a.b = 1\na.b.c = 2\n", "[a]\nb.c = 1\n[a.b]\n", "[a]\n[a]\n", "[[a]]\n[a]\n", "[a.b]\n[[a]]\n", "a.b = 1\n[[a]]\n"])
      expect(() => render(user), user).toThrow(/config\.toml/);
    for (const user of ["a.b = 1\n[a.c]\nx = 1", "[[a]]\nx = 1\n[a.b]\nx = 1\n[[a]]\nx = 1\n[a.b]\nx = 1", "[a.b]\nx = 1\n[a]\ny = 1", "[[a]]\n[[a.b]]\n[[a.b]]\n[[a]]\n[[a.b]]"])
      expect(render(`${user}\n`), user).toContain(user);
  });

  it("our key goes to no other site by any spelling, and what cannot be read is refused", () => {
    for (const at of ['"base_url" = "https://other.example/v1"', "'base_url' = 'https://other.example/v1' # x", 'base_url = """https://relay.example/v1"""', 'base_url = "https:\\u002f/other.example/v1"'])
      expect(() => render(`[model.custom]\n"auth_provider" = 'agentswitch'\n${at}\n`), at).toThrow(/config\.toml/);
    expect(render('[model.custom]\nauth_provider = "agentswitch"\nbase_url = "https://relay.example/v2" # same\n')).toContain("[model.custom]");
  });

  it("a save begun before the key was taken away or changed is refused, forced or not, also when nothing was there", async () => {
    for (const force of [false, true]) for (const had of [false, true]) for (const meanwhile of ["off", "changed"]) {
      const store = new ProfileStore({ home: tmp(), userHome: tmp() });
      if (had) store.setApi("pi", "default", { key: KEY, baseUrl: api.baseUrl, model: "old" });
      let act = () => { if (meanwhile === "off") store.clearDefaultApi("pi"); else store.setApi("pi", "default", { key: `${KEY}2`, baseUrl: api.baseUrl, model: "other" }); };
      const keys = new ApiKeys({ store, resolve: async () => { act(); act = () => undefined; return { value: "sk-made-up" }; }, probe: async () => ({ models: ["new"] }) });
      await expect(keys.set("pi", "default", { key: `${KEY}3`, baseUrl: api.baseUrl, model: "new" }, force)).rejects.toMatchObject({ code: "conflict" });
      expect(store.apiOf("pi", "default")?.key).toBe(meanwhile === "off" ? undefined : `${KEY}2`);
      await keys.set("pi", "default", { key: `${KEY}3`, baseUrl: api.baseUrl, model: "new" }, force);
      expect(store.apiOf("pi", "default")?.key).toBe(`${KEY}3`);
    }
  });
});

describe("refused before a key is opened (review #4724)", () => {
  it("Grok's Default and a profile that signs in with an account: nothing is asked of any address", async () => {
    const store = new ProfileStore({ home: tmp(), userHome: tmp() });
    let opened = 0;
    const keys = new ApiKeys({ store, resolve: async () => { opened++; return { value: "sk-made-up" }; }, probe: async () => ({ models: ["m"] }) });
    const next = { key: KEY, baseUrl: "https://relay.example/v1", model: "m" };
    await expect(keys.set("grok", "default", next)).rejects.toThrow(/Default/);
    await expect(keys.set("codex", store.create("codex", "Work", "subscription").id, next)).rejects.toThrow(/account/);
    await expect(keys.set("pi", "nobody0000", next)).rejects.toMatchObject({ code: "not_found" });
    expect(opened).toBe(0);
  });
});

describe("the key and what is said of it (reviews #4712–#4714)", () => {
  it("is given to a terminal only while the profile is on the site it was started for", async () => {
    const store = new ProfileStore({ home: tmp(), userHome: tmp() });
    const keys = new ApiKeys({ store, resolve: async (t) => ({ value: t === KEY ? "key-of-first" : "key-of-second" }) });
    const p = store.create("pi", "Relay", "api", { key: KEY, baseUrl: "https://first.example/v1", model: "m" });
    expect(await keys.plain("pi", p.id, "https://first.example/v1")).toBe("key-of-first");
    store.setApi("pi", p.id, { key: `${KEY}2`, baseUrl: "https://second.example/v1", model: "m" });
    await expect(keys.plain("pi", p.id, "https://first.example/v1")).rejects.toThrow(/重开/);
    // Another path of the site, a new key for it: as it is now.
    expect(await keys.plain("pi", p.id, "https://second.example/v2")).toBe("key-of-second");
    // The vendor's own address is a site too.
    const own = store.create("codex", "Own", "api", { key: KEY });
    expect(await keys.plain("codex", own.id, undefined)).toBe("key-of-first");
    await expect(keys.plain("codex", own.id, "https://first.example/v1")).rejects.toThrow(/重开/);
  });

  it("a list asked for with a key not saved, or by one replaced meanwhile, is not kept", async () => {
    const store = new ProfileStore({ home: tmp(), userHome: tmp() });
    const p = store.create("pi", "Relay", "api", { key: KEY, baseUrl: "https://relay.example/v1", model: "m", models: ["m", "had"] });
    let during = () => undefined as void;
    const keys = new ApiKeys({ store, resolve: async () => ({ value: "sk-made-up" }), probe: async () => { during(); return { models: ["m", "asked"] }; } });
    await keys.models("pi", { key: `${KEY}2`, profile: p.id, baseUrl: "https://relay.example/v1" });
    expect(store.apiOf("pi", p.id)?.models).toEqual(["m", "had"]);
    during = () => store.setApi("pi", p.id, { key: `${KEY}2`, baseUrl: "https://relay.example/v1", model: "m", models: ["m", "new"] });
    await keys.models("pi", { profile: p.id, baseUrl: "https://relay.example/v1" });
    expect(store.apiOf("pi", p.id)?.models).toEqual(["m", "new"]);
    during = () => undefined;
    await keys.models("pi", { profile: p.id, baseUrl: "https://relay.example/v1" });
    expect(store.apiOf("pi", p.id)?.models).toEqual(["m", "asked"]);
  });

  it("no terminal inherits another's, and what OpenCode's server says with a key is not logged", async () => {
    const dir = tmp(), hook = join(dir, "hook.cjs"), stub = join(dir, "stub");
    writeFileSync(hook, 'console.log("A-MARKER")');
    writeFileSync(stub, '#!/bin/sh\necho "said: $AGENTSWITCH_API_KEY" >&2\nexit 1\n', { mode: 0o700 });
    for (const harness of ["opencode", "pi", "grok"] as const)
      expect(launcher(tmp(), { env: { PATH: "/usr/bin", AGENTSWITCH_API_KEY: "A-MARKER" } })({ ...base, id: "e1", harness }).env.AGENTSWITCH_API_KEY).toBeUndefined();
    const started = async (api?: typeof relay) => {
      const plan = launcher(tmp(), { env: { PATH: "/usr/bin:/bin" }, node: process.execPath, hookScript: hook, binaries: { opencode: stub }, opencodeServer: true })({ ...base, cwd: dir, id: "e2", harness: "opencode", ...(api ? { api } : {}) });
      const said: string[] = [], log = console.error;
      console.error = (line: string) => { said.push(line); };
      try { await plan.companion!.start(); } finally { console.error = log; plan.companion!.stop(); }
      return { plan, said: said.join("\n") };
    };
    const paid = await started(relay);
    expect(paid.said).toMatch(/did not start/);
    expect(paid.said).not.toContain("A-MARKER");
    expect(paid.said).not.toContain("said:");
    // Its own program is what is compared when a new version comes, not the script before it.
    expect(paid.plan.program).toBe(stub);
    // Without a key it is said as before.
    expect((await started()).said).toContain("said:");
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

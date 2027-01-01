/** Terminals whose agent is spoken to over ACP (docs/acp-v0.md): the driver against a stand-in agent, through the
 *  service — a session, turns and their errors, a permission's card, stopping, another model and level — and the
 *  switch per agent with its adapters. */

import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { createServer, request as httpRequest, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { ensureLocalToken, LocalAuth } from "../src/api/localAuth.js";
import { buildDaemon, listenLocal, type DaemonConfig } from "../src/daemon.js";
import { remoteAllowed } from "../src/remote/routes.js";
import { ACP_ADAPTERS, AcpAgents, acpPlan } from "../src/terminals/acp.js";
import { Keys, optionFor, toolOf, type AcpSpec } from "../src/terminals/acpDriver.js";
import type { Launcher, LaunchRequest } from "../src/terminals/host.js";
import { ACP_DRIVER, agentLauncher } from "../src/terminals/launch.js";
import { TARGETS_PATH } from "./helpers.js";

const FAKE = resolve(import.meta.dirname, "fixtures", "fakeAcpAgent.mjs");
const closers: (() => void)[] = [];
afterEach(() => { for (const c of closers.splice(0)) c(); });
const until = async (ok: () => boolean | Promise<boolean>, ms = 8000) => { const end = Date.now() + ms; while (!(await ok())) { if (Date.now() > end) throw new Error("timed out"); await new Promise((r) => setTimeout(r, 25)); } };

describe("what is typed into the driver's terminal", () => {
  const kinds = (k: Keys, s: string) => k.feed(s).map((t) => (t.kind === "text" ? t.text : t.kind === "control" ? `control:${t.body}` : `<${t.kind}>`));
  it("is text, Enter, a stop, an end, and a control of the service's; a paste keeps its line ends; other sequences mean nothing", () => {
    const k = new Keys();
    expect(kinds(k, "hi there\r")).toEqual(["hi there", "<enter>"]);
    expect(kinds(k, "\x1b[200~line one\r\nline two\x1b[201~\r")).toEqual(["line one\nline two", "<enter>"]);
    expect(kinds(k, "\x1b")).toEqual(["<stop>"]);
    expect(kinds(k, "\x03\x04\x7f")).toEqual(["<stop>", "<end>", "<erase>"]);
    expect(kinds(k, "a\x1b[Ab\x1b[1;5Cc\x1bOPd")).toEqual(["abcd"]);
    expect(kinds(k, '\x1b]7502;{"model":"m2"}\x07x')).toEqual(['control:{"model":"m2"}', "x"]);
  });
  it("keeps what a chunk cut short for the next: a paste's marks, a control, a sequence", () => {
    const k = new Keys();
    expect(kinds(k, "\x1b[20")).toEqual([]);
    expect(kinds(k, "0~pas")).toEqual(["pas"]);
    expect(kinds(k, "ted\x1b[20")).toEqual(["ted"]);
    expect(kinds(k, "1~\r")).toEqual(["<enter>"]);
    expect(kinds(k, '\x1b]7502;{"eff')).toEqual([]);
    expect(kinds(k, 'ort":"high"}\x07')).toEqual(['control:{"effort":"high"}']);
    // A paste may hold what looks like a key: it is text there.
    expect(kinds(k, "\x1b[200~a\x03b\x1b[201~")).toEqual(["a\x03b"]);
  });
});

describe("the agent's words in the service's", () => {
  it("a tool call by its kind, as the tool and input the activity line and the protected paths read", () => {
    expect(toolOf({ kind: "execute", title: "Run ls", rawInput: { command: ["ls", "-la"] } })).toEqual({ tool: "Bash", input: { command: "ls -la" } });
    expect(toolOf({ kind: "edit", title: "Edit a.txt", locations: [{ path: "/w/a.txt" }] })).toEqual({ tool: "Edit", input: { file_path: "/w/a.txt" } });
    expect(toolOf({ kind: "read", title: "Read", rawInput: { path: "/w/b" } })).toEqual({ tool: "Read", input: { file_path: "/w/b" } });
    expect(toolOf({ kind: "other", title: "probe_echo", rawInput: { x: 1 } })).toEqual({ tool: "probe_echo", input: { x: 1 } });
  });
  it("an answer picks the agent's own option by its kind, once before always; none of that kind is none", () => {
    const options = [{ optionId: "approved", kind: "allow_once" }, { optionId: "always", kind: "allow_always" }, { optionId: "abort", kind: "reject_once" }];
    expect(optionFor(options, true)).toBe("approved");
    expect(optionFor(options, false)).toBe("abort");
    expect(optionFor([{ optionId: "always", kind: "allow_always" }], true)).toBe("always");
    expect(optionFor([{ optionId: "always", kind: "allow_always" }], false)).toBeNull();
  });
});

describe("the switch per agent and its adapters", () => {
  const made = (binaries: Record<string, string>, installer?: (dir: string, spec: string) => { file: string; args: string[] }) => {
    const home = mkdtempSync(join(tmpdir(), "as-acp-"));
    return { home, acp: (unfinished: string[] = []) => new AcpAgents({ home, binaries, node: process.execPath, unfinished: new Set(unfinished), ...(installer ? { installer } : {}) }) };
  };
  it("is off at first; an agent with its own `acp` is ready when it is installed; one that needs an adapter is not until that is", () => {
    const { home, acp } = made({ agy: "/bin/agy", "claude-code": "/bin/claude" });
    const a = acp();
    expect(a.state().agents).toMatchObject({
      agy: { on: false, ready: true, needs: null }, opencode: { on: false, ready: false, needs: "agent" },
      "claude-code": { on: false, ready: false, needs: "install" }, codex: { ready: false, needs: "install" }, pi: { ready: false, needs: "agent" },
      grok: { on: false, ready: false, needs: "agent" },
    });
    expect(a.command("agy")).toBeNull();
    expect(a.set("agy", true).agents.agy).toMatchObject({ on: true });
    expect(a.command("agy")).toEqual(["/bin/agy", "acp"]);
    expect(() => a.set("codex", true)).toThrow("先安装");
    expect(() => a.set("opencode", true)).toThrow("没有装");
    expect(() => a.set("grok", true)).toThrow("没有装");
    expect(() => a.set("unknown-agent", true)).toThrow();
    // One not finished over ACP is not to be turned on, whatever is installed.
    expect(acp(["agy"]).state().agents.agy).toMatchObject({ on: false, ready: false, needs: "later" });
    expect(() => acp(["agy"]).set("agy", true)).toThrow("还没有接完");
    // Kept: another service on the same folder has it on, and off once turned off.
    expect(acp().command("agy")).toEqual(["/bin/agy", "acp"]);
    expect(JSON.parse(readFileSync(join(home, "acp.json"), "utf8"))).toEqual({ v: 1, agents: { agy: true } });
    a.set("agy", false);
    expect(acp().command("agy")).toBeNull();
  });
  it("installs an adapter into the data folder alone, at the one version, and says while it does and why it failed", async () => {
    const asked: string[] = [];
    // A stand-in for npm: makes what an install would leave, or fails.
    const script = (ok: boolean) => (dir: string, spec: string) => {
      asked.push(spec);
      const a = ACP_ADAPTERS.codex!;
      const body = ok ? `const fs=require("fs"),p=require("path");const d=p.join(${JSON.stringify(dir)},"node_modules");fs.mkdirSync(p.join(d,".bin"),{recursive:true});fs.mkdirSync(p.join(d,${JSON.stringify(a.pkg)}),{recursive:true});fs.writeFileSync(p.join(d,${JSON.stringify(a.pkg)},"package.json"),JSON.stringify({version:${JSON.stringify(a.version)}}));fs.writeFileSync(p.join(d,${JSON.stringify(a.pkg)},"cli.js"),"");fs.symlinkSync(p.join(d,${JSON.stringify(a.pkg)},"cli.js"),p.join(d,".bin",${JSON.stringify(a.bin)}));`
        : `process.stderr.write("npm ERR! network unreachable\\n");process.exit(1);`;
      return { file: process.execPath, args: ["-e", body] };
    };
    const bad = made({}, script(false));
    const b = bad.acp();
    expect(b.install("codex").agents.codex).toMatchObject({ installing: true, ready: false });
    await until(() => !b.state().agents.codex!.installing);
    expect(b.state().agents.codex).toMatchObject({ ready: false, needs: "install", error: expect.stringContaining("network unreachable") });
    expect(() => b.install("agy")).toThrow();

    const good = made({}, script(true));
    const g = good.acp();
    g.install("codex");
    await until(() => !g.state().agents.codex!.installing);
    expect(asked.at(-1)).toBe(`${ACP_ADAPTERS.codex!.pkg}@${ACP_ADAPTERS.codex!.version}`);
    expect(g.state().agents.codex).toMatchObject({ ready: true, needs: null, version: ACP_ADAPTERS.codex!.version });
    expect(g.state().agents.codex!.error).toBeUndefined();
    g.set("codex", true);
    const command = g.command("codex")!;
    expect(command[0]).toBe(process.execPath);
    expect(command[1]).toContain(join("acp", "codex", "node_modules"));
  });
  it("is set from another paired node too", () => {
    for (const [m, p] of [["GET", "/settings/acp"], ["PUT", "/settings/acp"], ["POST", "/settings/acp/install"]] as const) expect(remoteAllowed(m, p)).toBe(true);
  });
});

describe("a terminal's plan over ACP", () => {
  const ctx = { node: "/n/node", driver: "/d/acpDriver.js", hookScript: "/d/hookClient.js", roomKitScript: "/d/roomKit.js", binaries: { "claude-code": "/bin/claude", codex: "/bin/codex", agy: "/bin/agy" } };
  const req = (over: Partial<LaunchRequest>): LaunchRequest => ({ id: "t1", harness: "codex", cwd: "/w", mode: "manual", hookToken: "tok", ...over });
  const env = { PATH: "/usr/bin", CODEX_HOME: "/profiles/p1", HTTPS_PROXY: "http://s:t1@127.0.0.1:9", AGENTSWITCH_TERMINAL_ID: "t1", AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok" };
  const specOf = (plan: { env: Record<string, string> }) => JSON.parse(plan.env.AGENTSWITCH_ACP_SPEC!) as AcpSpec;
  it("is the driver as the program, in the terminal's own environment, with the Chat Room's tools as the session's", () => {
    const plan = acpPlan(req({ model: "gpt-x", effort: "high", resume: "s-9" }), { file: "/bin/codex", args: ["-c", 'model_provider="agentswitch"', "-c", "notify=[1]", "-c", "tui.x=1", "-c", "mcp_servers.chatroom.command=1", "-m", "gpt-x"], env, hooks: true }, ["/n/node", "/a/codex-acp.js"], ctx);
    expect(plan).toMatchObject({ file: "/n/node", args: ["/d/acpDriver.js"], hooks: true, acp: true });
    expect(plan.env).toMatchObject({ CODEX_HOME: "/profiles/p1", HTTPS_PROXY: "http://s:t1@127.0.0.1:9", AGENTSWITCH_TERMINAL_ID: "t1" });
    const spec = specOf(plan);
    // Codex's own settings of this terminal go to the adapter; its screen's, its hooks' and its MCP servers' do not.
    expect(spec.command).toEqual(["/n/node", "/a/codex-acp.js", "-c", 'model_provider="agentswitch"']);
    expect(spec).toMatchObject({ resume: "s-9", mode: "read-only", model: "gpt-x", effort: "high" });
    expect(spec.mcp).toEqual([{ name: "chatroom", command: "/n/node", args: ["/d/roomKit.js"], env: [{ name: "AGENTSWITCH_TERMINAL_ID", value: "t1" }, { name: "AGENTSWITCH_TERMINAL_URL", value: "http://127.0.0.1:1" }, { name: "AGENTSWITCH_TERMINAL_HOOK_TOKEN", value: "tok" }] }]);
    expect(specOf(acpPlan(req({ mode: "bypass" }), { file: "x", args: [], env, hooks: true }, ["a"], ctx)).mode).toBe("full-access");
  });
  it("a profile that pays by a key: the key is asked of the service for the agent alone, never written in the plan", () => {
    const agy = acpPlan(req({ harness: "agy", api: { name: "k" }, mode: "auto" }), { file: "/bin/agy", args: [], env, hooks: true }, ["/bin/agy", "acp"], ctx);
    const spec = specOf(agy);
    expect(spec.auth).toBe("gemini-api-key");
    expect(spec.command.slice(0, 2)).toEqual(["/bin/sh", "-c"]);
    expect(spec.command.slice(3)).toEqual(["sh", "/n/node", "/d/hookClient.js", "GEMINI_API_KEY", "/bin/agy", "acp"]);
    expect(spec.quirks?.errorText).toBeTruthy();
    // A key profile's own model where none was named (user #4189): it has none of it from its arguments.
    const keyed = (more: object) => specOf(acpPlan(req({ harness: "agy", api: { name: "k", model: "gemini-own" }, ...more }), { file: "/bin/agy", args: [], env, hooks: true }, ["/bin/agy", "acp"], ctx)).model;
    expect([keyed({}), keyed({ model: "gemini-named" })]).toEqual(["gemini-own", "gemini-named"]);
    const settings = join(mkdtempSync(join(tmpdir(), "as-acp-key-")), "settings.json");
    writeFileSync(settings, JSON.stringify({ apiKeyHelper: "k", env: { ANTHROPIC_AUTH_TOKEN: "" } }));
    const claudeWith = (args: string[]) => specOf(acpPlan(req({ harness: "claude-code", api: { name: "k", baseUrl: "https://relay.example" } }), { file: "/bin/claude", args, env, hooks: true }, ["/n/node", "/a/claude.js"], ctx));
    const claude = claudeWith(["--settings", settings]);
    // Without its settings the user's own token would go to that address: no plan (review #4724).
    expect(() => claudeWith([])).toThrow(/没有启动/);
    expect(() => claudeWith(["--settings", `${settings}.gone`])).toThrow(/没有启动/);
    expect(claude.env).toEqual({ CLAUDE_CODE_EXECUTABLE: "/bin/claude", ANTHROPIC_BASE_URL: "https://relay.example" });
    expect(claude.command.slice(3, 7)).toEqual(["sh", "/n/node", "/d/hookClient.js", "ANTHROPIC_API_KEY"]);
    // The Mac's own profile: no key asked, no sign-in named.
    expect(specOf(acpPlan(req({ harness: "agy" }), { file: "/bin/agy", args: [], env, hooks: true }, ["/bin/agy", "acp"], ctx)).command).toEqual(["/bin/agy", "acp"]);
  });
  it("agy: default for manual, accept-edits for auto (its own auto is refused over ACP), its flag for bypass, its folder, a Chat Room server with no env of its own", () => {
    const plan = (over: Partial<LaunchRequest>, args: string[] = []) => specOf(acpPlan(req({ harness: "agy", ...over }), { file: "/bin/agy", args, env, hooks: true }, ["/bin/agy", "acp"], ctx));
    expect(plan({ mode: "manual" }).mode).toBe("default");
    expect(plan({ mode: "auto" }).mode).toBe("accept-edits");
    const bypass = plan({ mode: "bypass" });
    expect(bypass.mode).toBeUndefined();
    expect(bypass.command).toEqual(["/bin/agy", "acp", "--dangerously-skip-permissions"]);
    // Under a key profile the flag goes to agy itself, after the key is asked for.
    expect(plan({ mode: "bypass", api: { name: "k" } }).command.slice(-3)).toEqual(["/bin/agy", "acp", "--dangerously-skip-permissions"]);
    expect(plan({}, ["--gemini_dir=/g", "--settings", "{}"]).command).toEqual(["/bin/agy", "acp", "--gemini_dir=/g"]);
    // agy keeps a session's MCP servers with their env in the conversation's file: the token is inherited instead.
    expect(plan({}).mcp).toEqual([{ name: "chatroom", command: "/n/node", args: ["/d/roomKit.js"], env: [] }]);
  });
  it("Claude Code keeps its protected paths' rules and PreToolUse hook, in settings of its own the adapter hands to it", () => {
    const root = mkdtempSync(join(tmpdir(), "as-acp-cl-"));
    const file = join(root, "settings.json");
    writeFileSync(file, JSON.stringify({ permissions: { deny: ["Read(//v/**)"], allow: ["Read(//r/**)"] }, hooks: { PreToolUse: [{ matcher: "*", hooks: [{ type: "command", command: "h" }] }], Stop: [{}], PermissionRequest: [{}] }, statusLine: {}, apiKeyHelper: "h key" }));
    const plan = (args: string[]) => specOf(acpPlan(req({ harness: "claude-code" }), { file: "/bin/claude", args, env, hooks: true }, ["/n/node", "/a/claude.js"], ctx));
    const spec = plan(["--settings", file, "--setting-sources", "user", "--mcp-config", "/m.json"]);
    const own = join(root, "settings-acp.json");
    expect(spec.sessionExtra).toEqual({ _meta: { claudeCode: { options: { extraArgs: { settings: own }, settingSources: ["user"] } } } });
    // Only the rules and the floor's hook: the driver says the turns and asks for permissions itself.
    expect(JSON.parse(readFileSync(own, "utf8"))).toEqual({ permissions: { deny: ["Read(//v/**)"], allow: ["Read(//r/**)"] }, hooks: { PreToolUse: [{ matcher: "*", hooks: [{ type: "command", command: "h" }] }] } });
    expect(plan(["--settings", file]).sessionExtra).toEqual({ _meta: { claudeCode: { options: { extraArgs: { settings: own } } } } });
    expect(plan([]).sessionExtra).toBeUndefined();
  });
  it("pi is started with our extension (the protected paths' check), which leaves the turns to the driver", () => {
    const root = mkdtempSync(join(tmpdir(), "as-acp-pi-"));
    const spec = specOf(acpPlan(req({ harness: "pi" }), { file: "/bin/pi", args: ["--extension", "/d/piExt'n.ts", "--model", "m"], env, hooks: true }, ["/n/node", "/a/pi-acp.js"], { ...ctx, binaries: { pi: "/bin/pi" }, dir: root }));
    const file = join(root, "pi-acp-pi");
    expect(spec.env).toEqual({ PI_ACP_PI_COMMAND: file, AGENTSWITCH_PI_ACP: "1" });
    expect(readFileSync(file, "utf8")).toBe(`#!/bin/sh\nexec '/bin/pi' --extension '/d/piExt'\\''n.ts' "$@"\n`);
    expect(spec.quirks).toEqual({ emptyIsError: true });
    // No folder of its own (or no extension): pi as the adapter finds it.
    expect(specOf(acpPlan(req({ harness: "pi" }), { file: "/bin/pi", args: [], env, hooks: true }, ["/n/node", "/a/pi-acp.js"], { ...ctx, dir: root })).env).toBeUndefined();
  });
  it("OpenCode in manual asks for commands, edits and fetches, the protected paths still denied by its own rules", () => {
    const root = mkdtempSync(join(tmpdir(), "as-acp-oc-"));
    const file = join(root, "opencode.json");
    writeFileSync(file, JSON.stringify({ $schema: "s", permission: { read: { "/v/*": "deny" }, bash: { "*/v/*": "deny" }, edit: { "/v/*": "deny" }, external_directory: { "*": "allow", "/v": "deny" } }, mcp: { chatroom: {} } }));
    const plan = (mode: LaunchRequest["mode"]) => acpPlan(req({ harness: "opencode", mode }), { file: "/bin/opencode", args: [], env: { ...env, OPENCODE_CONFIG: file }, hooks: true }, ["/bin/opencode", "acp"], ctx);
    const manual = plan("manual");
    expect(manual.env.OPENCODE_CONFIG).toBe(join(root, "opencode-acp.json"));
    const cfg = JSON.parse(readFileSync(manual.env.OPENCODE_CONFIG!, "utf8")) as { permission: Record<string, Record<string, string>>; mcp: unknown };
    // `*` first: OpenCode's last matching pattern decides, so the deny after it holds.
    expect(Object.entries(cfg.permission.bash!)).toEqual([["*", "ask"], ["*/v/*", "deny"]]);
    expect(Object.entries(cfg.permission.edit!)).toEqual([["*", "ask"], ["/v/*", "deny"]]);
    expect(cfg.permission.webfetch).toEqual({ "*": "ask" });
    expect(cfg.permission.read).toEqual({ "/v/*": "deny" });
    expect(cfg.mcp).toEqual({ chatroom: {} });
    // Auto and bypass: OpenCode's own way over ACP, which asks nothing but what is denied.
    expect(plan("auto").env.OPENCODE_CONFIG).toBe(file);
    expect(plan("bypass").env.OPENCODE_CONFIG).toBe(file);
  });
  it("the launcher makes it where the agent's switch is on, and the agent's own screen for a fork or a sign-in", () => {
    const root = mkdtempSync(join(tmpdir(), "as-acp-launch-"));
    let on = false;
    const launch = agentLauncher({ binaries: { pi: "/bin/pi" }, hookUrl: () => "http://127.0.0.1:1", stateDir: join(root, "state"), env: { PATH: "/usr/bin", HOME: root }, acp: (h) => (on && h === "pi" ? ["/n/node", "/a/pi-acp.js"] : null) });
    expect(launch(req({ harness: "pi" })).file).toBe("/bin/pi");
    on = true;
    const plan = launch(req({ harness: "pi" }));
    expect(plan).toMatchObject({ args: [ACP_DRIVER], acp: true, hooks: true });
    expect(specOf(plan)).toMatchObject({ command: ["/n/node", "/a/pi-acp.js"], quirks: { emptyIsError: true } });
    expect(launch(req({ harness: "pi", resume: "s1", fork: true })).file).toBe("/bin/pi");
  });
});

describe("a terminal over ACP, through the service", () => {
  it("has its session, its turns and their errors, a permission's card, a stop, another model and level", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-acp-home-"));
    const cwd = mkdtempSync(join(tmpdir(), "agentswitch-acp-cwd-"));
    let base = "";
    const spec: AcpSpec = { command: [process.execPath, FAKE], auth: "key", quirks: { errorText: "^\\s*⚠\\s*agent executor error", emptyIsError: true } };
    const launcher: Launcher = (req) => ({ file: process.execPath, args: [ACP_DRIVER], hooks: true, acp: true,
      env: { ...(process.env as Record<string, string>), TERM: "xterm-256color", AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: base, AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken, AGENTSWITCH_ACP_SPEC: JSON.stringify(spec) } });
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const daemon = buildDaemon(cfg, { terminalLauncher: launcher });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const server = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { daemon.terminals?.closeAll(); server.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const call = async (method: string, path: string, body?: unknown) => {
      const res = await fetch(base + path, { method, headers: { authorization: `Bearer ${token}`, ...(body ? { "content-type": "application/json" } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    const started = await call("POST", "/terminals", { harness: "pi", cwd });
    expect(started.status).toBe(201);
    const id = started.json.terminal.id as string;
    const host = daemon.terminals!;
    const info = () => host.get(id)!;
    const screen = () => host.screenTail(id, 60).join("\n");
    const say = async (text: string) => expect((await call("POST", `/terminals/${id}/input`, { text })).status).toBe(200);

    // The session the agent made is the terminal's; the terminal says it is one over ACP.
    await until(() => info().agentSessionId === "acp-session-1");
    expect(info()).toMatchObject({ acp: true, hooks: true, sets: true, status: "idle" });

    // A turn: working, then at rest with the turn ended well.
    const events: { type: string; writing?: { text: string; thinking?: boolean } | null }[] = [];
    const stop = host.subscribe(id, null, (e) => { if (e.type === "writing" || e.type === "status") events.push(e as never); });
    await say("hello there");
    await until(() => screen().includes("Hello: hello there") && info().status === "idle" && host.lastTurn(id) !== null);
    expect(host.lastTurn(id)).toMatchObject({ ok: true });

    // A tool it asks leave for: a card; allowed, the agent's own "allow" option is picked and it goes on.
    await say("tool one");
    await until(() => info().permissions.length === 1);
    expect(info()).toMatchObject({ status: "waiting", permissions: [{ tool: "Bash" }] });
    expect(info().activity).toMatchObject({ tool: "Bash" });
    expect((await call("POST", `/terminals/${id}/permissions/${info().permissions[0]!.id}`, { decision: "allow" })).status).toBe(200);
    await until(() => screen().includes("ran it") && info().status === "idle");
    // Refused: its "reject" option, and it says so.
    await say("tool two");
    await until(() => info().permissions.length === 1);
    await call("POST", `/terminals/${id}/permissions/${info().permissions[0]!.id}`, { decision: "deny" });
    await until(() => screen().includes("was not allowed") && info().status === "idle");

    // A turn stopped while its card waits: the card is taken away, not left for its half hour.
    await say("tool three");
    await until(() => info().permissions.length === 1);
    expect((await call("POST", `/terminals/${id}/keys`, { keys: ["esc"] })).status).toBe(200);
    await until(() => info().permissions.length === 0 && info().status === "idle");

    // A turn that ends on the API's error: as a JSON-RPC error, as an answer that is an error's words, as nothing.
    await say("fail");
    await until(() => host.lastTurn(id)?.ok === false && info().status === "idle");
    expect(JSON.stringify(host.lastTurn(id))).toContain("E400");
    expect(JSON.stringify(host.lastTurn(id))).not.toContain("Internal error");
    // Retry (review #4315): never with what is typed and not sent, which only the driver knows of; once that is gone, once.
    const retry = () => call("POST", `/terminals/${id}/retry`, { session: "acp-session-1", failedAt: host.lastTurn(id)!.at });
    host.write(id, "MY-DRAFT");
    await until(() => screen().includes("MY-DRAFT"));
    expect(await retry()).toMatchObject({ status: 409, json: { code: "blocked", error: "输入框里有字" } });
    expect(host.lastTurn(id)?.ok).toBe(false);
    host.write(id, "\x7f".repeat(8));
    const both = await Promise.all([retry(), retry()]);
    expect(both.map((r) => r.status).sort()).toEqual([200, 409]);
    await until(() => host.lastTurn(id)?.ok === true && info().status === "idle");
    expect(screen()).toContain("Hello: continue");
    expect(screen()).not.toContain("DRAFTcontinue");
    await say("hello again");
    await until(() => host.lastTurn(id)?.ok === true && screen().includes("hello again"));
    await say("softfail");
    await until(() => host.lastTurn(id)?.ok === false && info().status === "idle");
    // The agent's own lead-in to it is not part of what is said went wrong.
    expect(JSON.stringify(host.lastTurn(id))).toContain("Error 400 refused");
    expect(JSON.stringify(host.lastTurn(id))).not.toContain("agent executor error");
    await say("hello thrice");
    await until(() => host.lastTurn(id)?.ok === true);
    await say("empty");
    await until(() => host.lastTurn(id)?.ok === false && info().status === "idle");

    // Esc stops the turn at work.
    await say("slow");
    await until(() => info().status === "working" && screen().includes("piece2"));
    // What it writes on the way is told as it comes.
    await until(() => events.some((e) => e.type === "writing" && !!e.writing?.text.includes("piece1")));
    stop();
    expect((await call("POST", `/terminals/${id}/keys`, { keys: ["esc"] })).status).toBe(200);
    await until(() => info().status === "idle" && screen().includes("stopped"));

    // Another model and another level: asked of the agent, and the terminal knows what it is on.
    expect((await call("POST", `/terminals/${id}/model`, { model: "m2" })).json).toEqual({ ok: true });
    await until(() => info().modelNow === "m2");
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "high" })).json).toEqual({ ok: true });
    await until(() => screen().includes("[reasoning_effort=high]"));
    expect(info().effort).toBe("high");

    // A message with several lines goes as one.
    await say("hello line one\nline two");
    await until(() => screen().includes("Hello: hello line one"));
    expect(screen()).toContain("line two");

    // TerminalHost.poke never writes Esc/text into an ACP terminal's PTY stdin (#7055);
    // live room waiter poke cancels the running turn without wiping queued user prompts.
    const createdRoom = await call("POST", "/rooms", { name: "acp-poke-room" });
    expect(createdRoom.status).toBe(201);
    const roomId = createdRoom.json.room.id as string;
    const seated = await call("POST", `/rooms/${roomId}/seats`, { terminal: id });
    expect(seated.status).toBe(201);
    const seatHandle = seated.json.seat.handle as string;
    await say("slow");
    await until(() => info().status === "working" && screen().includes("piece2"));
    await say("next-user");
    const hostPoke = await host.poke(id, "poke-via-pty", { stepMs: 40, waitMs: 300 });
    expect(hostPoke.given).toBe(false);
    expect(info().status).toBe("working");
    expect(screen()).not.toContain("poke-via-pty");
    // Now poke through the room's live ACP waiter: interrupts `slow`, runs poke, then preserves `next-user`!
    expect((await call("POST", `/rooms/${roomId}/messages`, { text: `@${seatHandle} urgent-poke` })).status).toBe(201);
    const roomPoke = await call("POST", `/rooms/${roomId}/poke`, { handle: seatHandle });
    expect(roomPoke.status).toBe(200);
    expect(roomPoke.json.results).toEqual([{ handle: seatHandle, given: true }]);
    await until(() => screen().includes("Hello: next-user") && info().status === "idle");
    expect(screen()).toContain("urgent-poke");
    expect(screen()).not.toContain("poke-via-pty");

    // Removed: the driver and the agent it started are gone.
    const pid = info().pid!;
    expect((await call("DELETE", `/terminals/${id}`)).status).toBe(200);
    await until(() => { try { process.kill(pid, 0); return false; } catch { return true; } });
  }, 40_000);

  it("cancels before session/prompt when poke arrives during AcpTurnStart and preserves queued user prompts (#7055)", async () => {
    const starts: string[] = [];
    const ends: boolean[] = [];
    const waits: ServerResponse[] = [];
    let holdStart: ServerResponse | null = null;
    const srv = createServer(async (req, res) => {
      let raw = "";
      for await (const chunk of req) raw += chunk;
      const body = JSON.parse(raw) as { event?: string; payload?: { prompt?: string; cancelled?: boolean } };
      if (req.url === "/terminals/room") { waits.push(res); return; }
      if (body.event === "AcpTurnStart") {
        starts.push(body.payload?.prompt ?? "");
        if (starts.length === 1) { holdStart = res; return; }
      }
      if (body.event === "AcpTurnEnd") ends.push(body.payload?.cancelled ?? false);
      res.end("{}");
    });
    srv.listen(0, "127.0.0.1");
    await once(srv, "listening");
    const port = (srv.address() as AddressInfo).port;
    const spec: AcpSpec = { command: [process.execPath, FAKE], auth: "key" };
    const child = spawn(process.execPath, [ACP_DRIVER], {
      env: {
        ...process.env,
        AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${port}`,
        AGENTSWITCH_TERMINAL_ID: "t-acp-start-poke",
        AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok",
        AGENTSWITCH_ACP_SPEC: JSON.stringify(spec),
      },
    });
    let out = "";
    child.stdout.on("data", (d: Buffer) => { out += d.toString(); });
    child.stderr.on("data", (d: Buffer) => { out += d.toString(); });
    const exited = once(child, "exit");
    try {
      await until(() => waits.length >= 1);
      child.stdin.write("slow test\r");
      await until(() => holdStart !== null);
      child.stdin.write("queued user\r");
      await new Promise((r) => setTimeout(r, 40));
      waits[0]!.end(JSON.stringify({ text: "poke", poke: true }));
      await until(() => waits.length >= 2);
      holdStart!.end("{}");
      await until(() => starts.length >= 3 && ends.length >= 3, 6000);
      expect(starts).toEqual(["slow test", "poke", "queued user"]);
      expect(ends[0]).toBe(true);
      expect(out).not.toContain("piece6");
    } finally {
      child.stdin.end();
      await exited;
      srv.closeAllConnections();
      srv.close();
    }
  }, 15_000);

  it.each(["late", "active", "idle", "two-rooms"] as const)("keeps ACP room relays strictly scoped to their own handoff turn (%s) (#7069, #7070)", async (mode) => {
    const home = mkdtempSync(join(tmpdir(), `agentswitch-acp-handoff-${mode}-`));
    const cwd = mkdtempSync(join(tmpdir(), `agentswitch-acp-handoff-cwd-${mode}-`));
    let base = "", via = "", localKit = "";
    const spec: AcpSpec = { command: [process.execPath, FAKE], auth: "key", quirks: { errorText: "^\\s*⚠\\s*agent executor error", emptyIsError: true } };
    const launcher: Launcher = (req) => ({
      file: process.execPath,
      args: [ACP_DRIVER],
      hooks: true,
      acp: true,
      env: { ...(process.env as Record<string, string>), TERM: "xterm-256color", AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: via, AGENTSWITCH_TERMINAL_HOOK_TOKEN: (localKit = req.hookToken), AGENTSWITCH_ACP_SPEC: JSON.stringify(spec) },
    });
    const daemon = buildDaemon({ home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { terminalLauncher: launcher });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const server = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { daemon.terminals?.closeAll(); server.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const call = async (method: string, path: string, body?: unknown) => {
      const res = await fetch(base + path, { method, headers: { authorization: `Bearer ${token}`, ...(body ? { "content-type": "application/json" } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    let heldEnd = false, release = () => {};
    const gate = new Promise<void>((r) => { release = r; });
    const proxy = createServer((req, res) => {
      const fwd = httpRequest(base + req.url!, { method: "POST", headers: { ...req.headers, host: new URL(base).host } }, (rr) => { res.writeHead(rr.statusCode!, rr.headers); rr.pipe(res); });
      fwd.on("error", () => { res.destroy(); });
      if (req.url === "/terminals/room") { req.pipe(fwd); return; }
      let raw = "";
      req.on("data", (b: Buffer) => { raw += b.toString(); });
      req.on("end", async () => {
        const ev = JSON.parse(raw || "{}") as { event?: string };
        if ((mode === "late" || mode === "two-rooms") && !heldEnd && ev.event === "AcpTurnEnd") { heldEnd = true; await gate; }
        fwd.end(raw);
      });
    });
    await new Promise<void>((done) => { proxy.listen(0, "127.0.0.1", done); });
    via = `http://127.0.0.1:${(proxy.address() as AddressInfo).port}`;
    closers.push(() => { proxy.closeAllConnections(); proxy.close(); });
    const started = await call("POST", "/terminals", { harness: "pi", cwd });
    const id = started.json.terminal.id as string;
    const host = daemon.terminals!;
    const info = () => host.get(id)!;
    const screen = () => host.screenTail(id, 60).join("\n");
    const say = async (text: string) => expect((await call("POST", `/terminals/${id}/input`, { text })).status).toBe(200);
    await until(() => info().agentSessionId === "acp-session-1");
    // Register Room Kit tools so turnSaid auto-relay is active
    const tools = await fetch(`${base}/terminals/room`, { method: "POST", headers: { "x-agentswitch-terminal": id, authorization: `Bearer ${localKit}`, "content-type": "application/json" }, body: JSON.stringify({ op: "tools" }) });
    expect(tools.status).toBe(200);
    await tools.json();

    const roomA = (await call("POST", "/rooms", { name: "room-a", terminals: [id] })).json;
    const handleA = roomA.seats[1].handle as string;

    if (mode === "two-rooms") {
      const roomB = (await call("POST", "/rooms", { name: "room-b", terminals: [id] })).json;
      const handleB = roomB.seats[1].handle as string;
      const msgA = (await call("POST", `/rooms/${roomA.room.id}/messages`, { text: `@${handleA} room-a-question` })).json.message.seq as number;
      await until(() => heldEnd);
      const msgB = (await call("POST", `/rooms/${roomB.room.id}/messages`, { text: `@${handleB} room-b-poke` })).json.message.seq as number;
      const pokeB = await call("POST", `/rooms/${roomB.room.id}/poke`, { handle: handleB });
      expect(pokeB.json.results).toEqual([{ handle: handleB, given: true }]);
      release();
      await until(async () => {
        const a = (await call("GET", `/rooms/${roomA.room.id}`)).json.messages as { from: string; replyTo?: number; text: string }[];
        const b = (await call("GET", `/rooms/${roomB.room.id}`)).json.messages as { from: string; replyTo?: number; text: string }[];
        return a.some((m) => m.from === handleA && m.replyTo === msgA) && b.some((m) => m.from === handleB && m.replyTo === msgB);
      });
      const repliesA = ((await call("GET", `/rooms/${roomA.room.id}`)).json.messages as { from: string; replyTo?: number; text: string }[]).filter((m) => m.from === handleA && m.replyTo === msgA).map((m) => m.text).join(" ");
      const repliesB = ((await call("GET", `/rooms/${roomB.room.id}`)).json.messages as { from: string; replyTo?: number; text: string }[]).filter((m) => m.from === handleB && m.replyTo === msgB).map((m) => m.text).join(" ");
      expect(repliesA).toContain("room-a-question");
      expect(repliesA).not.toContain("room-b-poke");
      expect(repliesB).toContain("room-b-poke");
      expect(repliesB).not.toContain("room-a-question");
      return;
    }

    if (mode === "late") {
      await say("private-terminal-text");
      await until(() => heldEnd);
    } else if (mode === "active") {
      await say("slow");
      await until(() => info().status === "working" && screen().includes("piece2"));
    }
    const sent = await call("POST", `/rooms/${roomA.room.id}/messages`, { text: `@${handleA} poke-text` });
    const msgSeq = sent.json.message.seq as number;
    const poke = await call("POST", `/rooms/${roomA.room.id}/poke`, { handle: handleA });
    if (mode !== "idle") expect(poke.json.results).toEqual([{ handle: handleA, given: true }]);
    release();
    await until(async () => {
      const msgs = (await call("GET", `/rooms/${roomA.room.id}`)).json.messages as { from: string; replyTo?: number; text: string }[];
      return msgs.some((m) => m.from === handleA && m.replyTo === msgSeq);
    });
    const replies = ((await call("GET", `/rooms/${roomA.room.id}`)).json.messages as { from: string; replyTo?: number; text: string }[]).filter((m) => m.from === handleA && m.replyTo === msgSeq).map((m) => m.text).join(" ");
    expect(replies).toContain("poke-text");
    expect(replies).not.toMatch(/piece0|private-terminal-text/);
  }, 15_000);

  it.each(["lostWait", "lostStart", "rejoinBefore", "rejoinDuring"] as const)("recovers lost ACP wait/start handoffs and rejects relays after seat leave+rejoin (%s) (#7078)", async (mode) => {
    const home = mkdtempSync(join(tmpdir(), `agentswitch-acp-7078-${mode}-`));
    const cwd = mkdtempSync(join(tmpdir(), `agentswitch-acp-7078-cwd-${mode}-`));
    let base = "", via = "", localKit = "";
    const spec: AcpSpec = { command: [process.execPath, FAKE], auth: "key", quirks: { errorText: "^\\s*⚠\\s*agent executor error", emptyIsError: true } };
    const launcher: Launcher = (req) => ({
      file: process.execPath,
      args: [ACP_DRIVER],
      hooks: true,
      acp: true,
      env: { ...(process.env as Record<string, string>), TERM: "xterm-256color", AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: via, AGENTSWITCH_TERMINAL_HOOK_TOKEN: (localKit = req.hookToken), AGENTSWITCH_ACP_SPEC: JSON.stringify(spec) },
    });
    const daemon = buildDaemon({ home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { terminalLauncher: launcher });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const server = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { daemon.terminals?.closeAll(); server.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const call = async (method: string, path: string, body?: unknown) => {
      const res = await fetch(base + path, { method, headers: { authorization: `Bearer ${token}`, ...(body ? { "content-type": "application/json" } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    let waits = 0, ends = 0, held = false, release = () => {};
    const gate = new Promise<void>((r) => { release = r; });
    const proxy = createServer((req, res) => {
      const fwd = httpRequest(base + req.url!, { method: "POST", headers: { ...req.headers, host: new URL(base).host } }, (rr) => {
        if (req.url === "/terminals/room" && mode === "lostWait" && waits === 1) {
          rr.resume();
          rr.on("end", () => { held = true; res.writeHead(503); res.end("{}"); });
          return;
        }
        res.writeHead(rr.statusCode!, rr.headers);
        rr.pipe(res);
      });
      fwd.on("error", () => { res.destroy(); });
      if (req.url === "/terminals/room") { waits++; req.pipe(fwd); return; }
      let raw = "";
      req.on("data", (b: Buffer) => { raw += b.toString(); });
      req.on("end", async () => {
        const ev = JSON.parse(raw || "{}") as { event?: string };
        if (ev.event === "AcpTurnEnd") ends++;
        if (!held && ev.event === "AcpTurnStart" && mode === "lostStart") {
          held = true;
          res.writeHead(503);
          res.end("{}");
          fwd.destroy();
          return;
        }
        if (!held && ((mode === "rejoinBefore" && ev.event === "AcpTurnStart") || (mode === "rejoinDuring" && ev.event === "AcpTurnEnd"))) {
          held = true;
          await gate;
        }
        fwd.end(raw);
      });
    });
    await new Promise<void>((done) => { proxy.listen(0, "127.0.0.1", done); });
    via = `http://127.0.0.1:${(proxy.address() as AddressInfo).port}`;
    closers.push(() => { proxy.closeAllConnections(); proxy.close(); });
    const started = await call("POST", "/terminals", { harness: "pi", cwd });
    const id = started.json.terminal.id as string;
    const host = daemon.terminals!;
    await until(() => host.get(id)?.agentSessionId === "acp-session-1");
    const tools = await fetch(`${base}/terminals/room`, { method: "POST", headers: { "x-agentswitch-terminal": id, authorization: `Bearer ${localKit}`, "content-type": "application/json" }, body: JSON.stringify({ op: "tools" }) });
    expect(tools.status).toBe(200);
    await tools.json();
    const created = (await call("POST", "/rooms", { name: "r", terminals: [id] })).json;
    const roomUrl = `/rooms/${created.room.id}`;
    const handle = created.seats[1].handle as string;
    await until(() => waits > 0);
    const sent = await call("POST", `${roomUrl}/messages`, { text: `@${handle} handoff-7078` });
    const msgSeq = sent.json.message.seq as number;
    await until(() => held);
    if (mode.startsWith("rejoin")) {
      try {
        expect((await call("DELETE", `${roomUrl}/seats/${handle}`)).status).toBe(200);
        expect((await call("POST", `${roomUrl}/seats`, { terminal: id })).status).toBeLessThan(300);
      } finally { release(); }
      if (mode === "rejoinDuring") await until(() => ends >= 1);
      await new Promise((r) => setTimeout(r, 200));
      const snap = (await call("GET", roomUrl)).json;
      const answers = (snap.messages as { from: string; replyTo?: number }[]).filter((m) => m.from === handle && m.replyTo === msgSeq);
      expect(answers).toHaveLength(0);
      if (mode === "rejoinBefore") expect(ends).toBe(0);
    } else {
      await until(async () => {
        const snap = (await call("GET", roomUrl)).json;
        return ends === 1
          && (snap.messages as { from: string; replyTo?: number }[]).some((m) => m.from === handle && m.replyTo === msgSeq)
          && snap.receipts[msgSeq]?.[handle] === undefined;
      });
      expect(ends).toBe(1);
    }
  }, 15_000);

  it("immediately releases queued room handoffs dropped by user Esc while previous AcpTurnEnd response is delayed (#7079)", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-acp-7079-"));
    const cwd = mkdtempSync(join(tmpdir(), "agentswitch-acp-7079-cwd-"));
    let base = "", via = "", localKit = "";
    const spec: AcpSpec = { command: [process.execPath, FAKE], auth: "key", quirks: { errorText: "^\\s*⚠\\s*agent executor error", emptyIsError: true } };
    const launcher: Launcher = (req) => ({
      file: process.execPath,
      args: [ACP_DRIVER],
      hooks: true,
      acp: true,
      env: { ...(process.env as Record<string, string>), TERM: "xterm-256color", AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: via, AGENTSWITCH_TERMINAL_HOOK_TOKEN: (localKit = req.hookToken), AGENTSWITCH_ACP_SPEC: JSON.stringify(spec) },
    });
    const daemon = buildDaemon({ home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { terminalLauncher: launcher });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const server = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { daemon.terminals?.closeAll(); server.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const call = async (method: string, path: string, body?: unknown) => {
      const res = await fetch(base + path, { method, headers: { authorization: `Bearer ${token}`, ...(body ? { "content-type": "application/json" } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    let waits = 0, ends = 0, heldEnd = false, release = () => {};
    const gate = new Promise<void>((r) => { release = r; });
    const proxy = createServer((req, res) => {
      let event = "";
      const fwd = httpRequest(base + req.url!, { method: "POST", headers: { ...req.headers, host: new URL(base).host } }, (rr) => {
        if (event === "AcpTurnEnd" && !heldEnd) {
          heldEnd = true;
          void gate.then(() => { res.writeHead(rr.statusCode!, rr.headers); rr.pipe(res); });
          return;
        }
        res.writeHead(rr.statusCode!, rr.headers);
        rr.pipe(res);
      });
      fwd.on("error", () => { res.destroy(); });
      if (req.url === "/terminals/room") { waits++; req.pipe(fwd); return; }
      let raw = "";
      req.on("data", (b: Buffer) => { raw += b.toString(); });
      req.on("end", () => {
        const ev = JSON.parse(raw || "{}") as { event?: string };
        event = ev.event ?? "";
        if (event === "AcpTurnEnd") ends++;
        fwd.end(raw);
      });
    });
    await new Promise<void>((done) => { proxy.listen(0, "127.0.0.1", done); });
    via = `http://127.0.0.1:${(proxy.address() as AddressInfo).port}`;
    closers.push(() => { proxy.closeAllConnections(); proxy.close(); });
    const started = await call("POST", "/terminals", { harness: "pi", cwd });
    const id = started.json.terminal.id as string;
    const host = daemon.terminals!;
    await until(() => host.get(id)?.agentSessionId === "acp-session-1");
    const tools = await fetch(`${base}/terminals/room`, { method: "POST", headers: { "x-agentswitch-terminal": id, authorization: `Bearer ${localKit}`, "content-type": "application/json" }, body: JSON.stringify({ op: "tools" }) });
    expect(tools.status).toBe(200);
    await tools.json();
    const created = (await call("POST", "/rooms", { name: "r", terminals: [id] })).json;
    const roomUrl = `/rooms/${created.room.id}`;
    const handle = created.seats[1].handle as string;
    await until(() => waits > 0);
    // Run a user turn whose AcpTurnEnd response is delayed after daemon already marked idle
    host.write(id, "plain control\r");
    await until(() => heldEnd && host.get(id)?.status === "idle");
    const sent = await call("POST", `${roomUrl}/messages`, { text: `@${handle} handoff-7079` });
    const msgSeq = sent.json.message.seq as number;
    await until(() => waits >= 2);
    // Press Esc while AcpTurnEnd response is still held: drops the queued room handoff
    host.write(id, "\x1b");
    await new Promise((r) => setTimeout(r, 150));
    release();
    await new Promise((r) => setTimeout(r, 250));
    // Re-poking must succeed because AcpHandoffsDropped released the dropped handoff immediately
    const again = await call("POST", `${roomUrl}/poke`, { handle });
    expect(again.json.results).toEqual([{ handle, given: true }]);
    await until(async () => {
      const snap = (await call("GET", roomUrl)).json;
      return ends === 2
        && (snap.messages as { from: string; replyTo?: number }[]).some((m) => m.from === handle && m.replyTo === msgSeq)
        && snap.receipts[msgSeq]?.[handle] === undefined;
    });
  }, 15_000);

  it.each(["leaveB", "onlyB", "cancelFirstStart", "lostAckEsc", "delete", "clear", "mute", "ackRejoin"] as const)("rejects whole ACP batch when a seat/message becomes invalid before AcpTurnStart and recovers cancelled/lost-ack starts (%s) (#7084, #7086)", async (mode) => {
    const home = mkdtempSync(join(tmpdir(), `agentswitch-acp-7084-${mode}-`));
    const cwd = mkdtempSync(join(tmpdir(), `agentswitch-acp-7084-cwd-${mode}-`));
    let base = "", via = "", localKit = "";
    const spec: AcpSpec = { command: [process.execPath, FAKE], auth: "key", quirks: { errorText: "^\\s*⚠\\s*agent executor error", emptyIsError: true } };
    const launcher: Launcher = (req) => ({
      file: process.execPath,
      args: [ACP_DRIVER],
      hooks: true,
      acp: true,
      env: { ...(process.env as Record<string, string>), TERM: "xterm-256color", AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: via, AGENTSWITCH_TERMINAL_HOOK_TOKEN: (localKit = req.hookToken), AGENTSWITCH_ACP_SPEC: JSON.stringify(spec) },
    });
    const daemon = buildDaemon({ home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { terminalLauncher: launcher });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const server = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { daemon.terminals?.closeAll(); server.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const call = async (method: string, path: string, body?: unknown) => {
      const res = await fetch(base + path, { method, headers: { authorization: `Bearer ${token}`, ...(body ? { "content-type": "application/json" } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    const texts: string[] = [];
    let open = false, waits = 0, held = false, release = () => {};
    const gate = new Promise<void>((r) => { release = r; });
    const proxy = createServer((req, res) => {
      if (!open && req.url === "/terminals/room") { waits++; req.resume(); res.writeHead(503); res.end("{}"); return; }
      let event = "";
      const fwd = httpRequest(base + req.url!, { method: "POST", headers: { ...req.headers, host: new URL(base).host } }, (rr) => {
        if ((mode === "lostAckEsc" || mode === "ackRejoin") && event === "AcpTurnStart" && !held) {
          rr.resume();
          rr.on("end", async () => { held = true; await gate; res.writeHead(503); res.end("{}"); });
          return;
        }
        res.writeHead(rr.statusCode!, rr.headers);
        rr.pipe(res);
      });
      fwd.on("error", () => { res.destroy(); });
      if (req.url === "/terminals/room") { waits++; req.pipe(fwd); return; }
      let raw = "";
      req.on("data", (b: Buffer) => { raw += b.toString(); });
      req.on("end", async () => {
        const ev = JSON.parse(raw || "{}") as { event?: string; payload?: { text?: string } };
        event = ev.event ?? "";
        if (event === "AcpTurnEnd") texts.push(ev.payload?.text ?? "");
        if (!held && event === "AcpTurnStart" && mode !== "lostAckEsc" && mode !== "ackRejoin") {
          held = true;
          await gate;
          if (mode === "cancelFirstStart") { res.writeHead(503); res.end("{}"); fwd.destroy(); return; }
        }
        fwd.end(raw);
      });
    });
    await new Promise<void>((done) => { proxy.listen(0, "127.0.0.1", done); });
    via = `http://127.0.0.1:${(proxy.address() as AddressInfo).port}`;
    closers.push(() => { proxy.closeAllConnections(); proxy.close(); });
    const started = await call("POST", "/terminals", { harness: "pi", cwd });
    const id = started.json.terminal.id as string;
    const host = daemon.terminals!;
    await until(() => host.get(id)?.agentSessionId === "acp-session-1");
    const tools = await fetch(`${base}/terminals/room`, { method: "POST", headers: { "x-agentswitch-terminal": id, authorization: `Bearer ${localKit}`, "content-type": "application/json" }, body: JSON.stringify({ op: "tools" }) });
    expect(tools.status).toBe(200);
    await tools.json();
    const roomA = (await call("POST", "/rooms", { name: "r", terminals: [id] })).json;
    const handleA = roomA.seats[1].handle as string;
    const roomB = (await call("POST", "/rooms", { name: "B", terminals: [id] })).json;
    const handleB = roomB.seats[1].handle as string;
    await until(() => waits > 0);
    if (mode === "leaveB") expect((await call("POST", `/rooms/${roomA.room.id}/messages`, { text: `@${handleA} only-A` })).status).toBe(201);
    expect((await call("POST", `/rooms/${roomB.room.id}/messages`, { text: `@${handleB} only-B` })).status).toBe(201);
    open = true;
    await until(() => held);
    try {
      if (mode === "leaveB" || mode === "onlyB") expect((await call("DELETE", `/rooms/${roomB.room.id}/seats/${handleB}`)).status).toBe(200);
      if (mode === "ackRejoin") {
        expect((await call("DELETE", `/rooms/${roomB.room.id}/seats/${handleB}`)).status).toBe(200);
        expect((await call("POST", `/rooms/${roomB.room.id}/seats`, { terminal: id })).status).toBeLessThan(300);
      }
      if (mode === "mute") expect((await call("PATCH", `/rooms/${roomB.room.id}/seats/${handleB}`, { muted: true })).status).toBe(200);
      if (mode === "delete") expect((await call("POST", `/rooms/${roomB.room.id}/messages/delete`, { seqs: [1] })).status).toBe(200);
      if (mode === "clear") expect((await call("POST", `/rooms/${roomB.room.id}/clear`, {})).status).toBe(200);
      if (mode === "cancelFirstStart" || mode === "lostAckEsc") { host.write(id, "\x1b"); await new Promise((r) => setTimeout(r, 150)); }
    } finally { release(); }
    await new Promise((r) => setTimeout(r, 600));
    await call("POST", `/rooms/${roomB.room.id}/poke`, { handle: handleB });
    await new Promise((r) => setTimeout(r, 400));
    const snapA = (await call("GET", `/rooms/${roomA.room.id}`)).json;
    const snapB = (await call("GET", `/rooms/${roomB.room.id}`)).json;
    const relayedA = (snapA.messages as { relayed?: boolean; text: string }[]).filter((m) => m.relayed).map((m) => m.text).join(" ");
    const relayedB = (snapB.messages as { relayed?: boolean; text: string }[]).filter((m) => m.relayed).map((m) => m.text).join(" ");
    expect(relayedA).not.toContain("only-B");
    if (mode === "leaveB") expect(relayedA).toContain("only-A");
    if (mode !== "cancelFirstStart" && mode !== "lostAckEsc") {
      expect(texts.some((t) => t.includes("only-B"))).toBe(false);
      expect(relayedB).not.toContain("only-B");
    }
    if (mode === "cancelFirstStart" || mode === "lostAckEsc" || mode === "ackRejoin") {
      expect(host.get(id)?.status).toBe("idle");
      if (mode !== "ackRejoin") expect(Object.keys(snapB.receipts as Record<string, unknown>)).toHaveLength(0);
    }
  }, 15_000);

  it.each(["ackDelete", "ackRemove", "ackMute", "ackClear", "ackOk"] as const)("re-validates deleted messages and restores still-valid sibling room receipts on rejected idempotent retry (%s) (#7091)", async (mode) => {
    const home = mkdtempSync(join(tmpdir(), `agentswitch-acp-7091-${mode}-`));
    const cwd = mkdtempSync(join(tmpdir(), `agentswitch-acp-7091-cwd-${mode}-`));
    let base = "", via = "", localKit = "";
    const spec: AcpSpec = { command: [process.execPath, FAKE], auth: "key", quirks: { errorText: "^\\s*⚠\\s*agent executor error", emptyIsError: true } };
    const launcher: Launcher = (req) => ({
      file: process.execPath,
      args: [ACP_DRIVER],
      hooks: true,
      acp: true,
      env: { ...(process.env as Record<string, string>), TERM: "xterm-256color", AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: via, AGENTSWITCH_TERMINAL_HOOK_TOKEN: (localKit = req.hookToken), AGENTSWITCH_ACP_SPEC: JSON.stringify(spec) },
    });
    const daemon = buildDaemon({ home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { terminalLauncher: launcher });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const server = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { daemon.terminals?.closeAll(); server.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const call = async (method: string, path: string, body?: unknown) => {
      const res = await fetch(base + path, { method, headers: { authorization: `Bearer ${token}`, ...(body ? { "content-type": "application/json" } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    const texts: string[] = [];
    let open = false, waits = 0, ends = 0, held = false, release = () => {};
    const gate = new Promise<void>((r) => { release = r; });
    const proxy = createServer((req, res) => {
      if (!open && req.url === "/terminals/room") { waits++; req.resume(); res.writeHead(503); res.end("{}"); return; }
      let event = "";
      const fwd = httpRequest(base + req.url!, { method: "POST", headers: { ...req.headers, host: new URL(base).host } }, (rr) => {
        if (event === "AcpTurnStart" && !held) {
          rr.resume();
          rr.on("end", async () => { held = true; await gate; res.writeHead(503); res.end("{}"); });
          return;
        }
        res.writeHead(rr.statusCode!, rr.headers);
        rr.pipe(res);
      });
      fwd.on("error", () => { res.destroy(); });
      if (req.url === "/terminals/room") { waits++; req.pipe(fwd); return; }
      let raw = "";
      req.on("data", (b: Buffer) => { raw += b.toString(); });
      req.on("end", () => {
        const ev = JSON.parse(raw || "{}") as { event?: string; payload?: { text?: string } };
        event = ev.event ?? "";
        if (event === "AcpTurnEnd") { ends++; texts.push(ev.payload?.text ?? ""); }
        fwd.end(raw);
      });
    });
    await new Promise<void>((done) => { proxy.listen(0, "127.0.0.1", done); });
    via = `http://127.0.0.1:${(proxy.address() as AddressInfo).port}`;
    closers.push(() => { proxy.closeAllConnections(); proxy.close(); });
    const started = await call("POST", "/terminals", { harness: "pi", cwd });
    const id = started.json.terminal.id as string;
    const host = daemon.terminals!;
    await until(() => host.get(id)?.agentSessionId === "acp-session-1");
    const tools = await fetch(`${base}/terminals/room`, { method: "POST", headers: { "x-agentswitch-terminal": id, authorization: `Bearer ${localKit}`, "content-type": "application/json" }, body: JSON.stringify({ op: "tools" }) });
    expect(tools.status).toBe(200);
    await tools.json();
    const roomA = (await call("POST", "/rooms", { name: "r", terminals: [id] })).json;
    const handleA = roomA.seats[1].handle as string;
    const roomB = (await call("POST", "/rooms", { name: "B", terminals: [id] })).json;
    const handleB = roomB.seats[1].handle as string;
    await until(() => waits > 0);
    expect((await call("POST", `/rooms/${roomA.room.id}/messages`, { text: `@${handleA} only-A` })).status).toBe(201);
    expect((await call("POST", `/rooms/${roomB.room.id}/messages`, { text: `@${handleB} only-B` })).status).toBe(201);
    open = true;
    await until(() => held);
    try {
      if (mode === "ackRemove") expect((await call("DELETE", `/rooms/${roomB.room.id}/seats/${handleB}`)).status).toBe(200);
      if (mode === "ackMute") expect((await call("PATCH", `/rooms/${roomB.room.id}/seats/${handleB}`, { muted: true })).status).toBe(200);
      if (mode === "ackDelete") expect((await call("POST", `/rooms/${roomB.room.id}/messages/delete`, { seqs: [1] })).status).toBe(200);
      if (mode === "ackClear") expect((await call("POST", `/rooms/${roomB.room.id}/clear`, {})).status).toBe(200);
    } finally { release(); }
    await until(async () => {
      const snapA = (await call("GET", `/rooms/${roomA.room.id}`)).json;
      const snapB = (await call("GET", `/rooms/${roomB.room.id}`)).json;
      const relayedA = (snapA.messages as { relayed?: boolean; text: string }[]).filter((m) => m.relayed).map((m) => m.text).join(" ");
      const relayedB = (snapB.messages as { relayed?: boolean; text: string }[]).filter((m) => m.relayed).map((m) => m.text).join(" ");
      return mode === "ackOk" ? relayedB.includes("only-B") : (relayedA.includes("only-A") && snapA.receipts[1]?.[handleA] === undefined);
    });
    const snapA = (await call("GET", `/rooms/${roomA.room.id}`)).json;
    const snapB = (await call("GET", `/rooms/${roomB.room.id}`)).json;
    const relayedA = (snapA.messages as { relayed?: boolean; text: string }[]).filter((m) => m.relayed).map((m) => m.text).join(" ");
    const relayedB = (snapB.messages as { relayed?: boolean; text: string }[]).filter((m) => m.relayed).map((m) => m.text).join(" ");
    expect(relayedA).not.toContain("only-B");
    if (mode === "ackOk") {
      expect(relayedB).toContain("only-B");
      expect(ends).toBe(1);
    } else {
      expect(texts.some((t) => t.includes("only-B"))).toBe(false);
      expect(relayedA).toContain("only-A");
      expect(snapA.receipts[1]?.[handleA]).toBeUndefined();
      if (mode === "ackMute") {
        // Unmuting B later must deliver B cleanly because its receipt was reverted to queued (#7093)
        expect(snapB.receipts[1]?.[handleB]).toBe("queued");
        expect((await call("PATCH", `/rooms/${roomB.room.id}/seats/${handleB}`, { muted: false })).status).toBe(200);
        await until(async () => {
          const after = (await call("GET", `/rooms/${roomB.room.id}`)).json;
          return (after.messages as { relayed?: boolean; text: string }[]).some((m) => m.relayed && m.text.includes("only-B"))
            && after.receipts[1]?.[handleB] === undefined;
        });
      }
    }
  }, 15_000);

  it.each(["replayStart", "replayEnd"] as const)("ignores replayed stale ACP Start/End hooks without disturbing the active turn (%s) (#7092, #7093)", async (mode) => {
    const home = mkdtempSync(join(tmpdir(), `agentswitch-acp-7092-${mode}-`));
    const cwd = mkdtempSync(join(tmpdir(), `agentswitch-acp-7092-cwd-${mode}-`));
    let base = "", via = "", localKit = "";
    const spec: AcpSpec = { command: [process.execPath, FAKE], auth: "key", quirks: { errorText: "^\\s*⚠\\s*agent executor error", emptyIsError: true } };
    const launcher: Launcher = (req) => ({
      file: process.execPath,
      args: [ACP_DRIVER],
      hooks: true,
      acp: true,
      env: { ...(process.env as Record<string, string>), TERM: "xterm-256color", AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: via, AGENTSWITCH_TERMINAL_HOOK_TOKEN: (localKit = req.hookToken), AGENTSWITCH_ACP_SPEC: JSON.stringify(spec) },
    });
    const daemon = buildDaemon({ home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { terminalLauncher: launcher });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const server = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { daemon.terminals?.closeAll(); server.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const call = async (method: string, path: string, body?: unknown) => {
      const res = await fetch(base + path, { method, headers: { authorization: `Bearer ${token}`, ...(body ? { "content-type": "application/json" } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    const first: Record<string, string> = {};
    let endCount = 0, release = () => {};
    const gate = new Promise<void>((r) => { release = r; });
    const proxy = createServer((req, res) => {
      const fwd = httpRequest(base + req.url!, { method: "POST", headers: { ...req.headers, host: new URL(base).host } }, (rr) => { res.writeHead(rr.statusCode!, rr.headers); rr.pipe(res); });
      fwd.on("error", () => { res.destroy(); });
      if (req.url === "/terminals/room") { req.pipe(fwd); return; }
      let raw = "";
      req.on("data", (b: Buffer) => { raw += b.toString(); });
      req.on("end", async () => {
        const ev = JSON.parse(raw || "{}") as { event?: string };
        if (ev.event === "AcpTurnStart" || ev.event === "AcpTurnEnd") first[ev.event] ??= raw;
        if (ev.event === "AcpTurnEnd" && ++endCount === 2) await gate;
        fwd.end(raw);
      });
    });
    await new Promise<void>((done) => { proxy.listen(0, "127.0.0.1", done); });
    via = `http://127.0.0.1:${(proxy.address() as AddressInfo).port}`;
    closers.push(() => { proxy.closeAllConnections(); proxy.close(); });
    const started = await call("POST", "/terminals", { harness: "pi", cwd });
    const id = started.json.terminal.id as string;
    const host = daemon.terminals!;
    await until(() => host.get(id)?.agentSessionId === "acp-session-1");
    const tools = await fetch(`${base}/terminals/room`, { method: "POST", headers: { "x-agentswitch-terminal": id, authorization: `Bearer ${localKit}`, "content-type": "application/json" }, body: JSON.stringify({ op: "tools" }) });
    expect(tools.status).toBe(200);
    await tools.json();
    const created = (await call("POST", "/rooms", { name: "r", terminals: [id] })).json;
    const roomUrl = `/rooms/${created.room.id}`;
    const handle = created.seats[1].handle as string;
    const hasAnswer = async (seq: number) => ((await call("GET", roomUrl)).json.messages as { relayed?: boolean; replyTo?: number }[]).some((m) => m.relayed && m.replyTo === seq);
    const a = await call("POST", `${roomUrl}/messages`, { text: `@${handle} first` });
    await until(() => hasAnswer(a.json.message.seq as number));
    const b = await call("POST", `${roomUrl}/messages`, { text: `@${handle} second` });
    const bSeq = b.json.message.seq as number;
    await until(() => endCount === 2);
    try {
      expect(host.get(id)?.status).toBe("working");
      expect((await call("GET", roomUrl)).json.receipts[bSeq]?.[handle]).toBe("delivered");
      const replay = await fetch(`${base}/terminals/hook`, { method: "POST", headers: { "x-agentswitch-terminal": id, authorization: `Bearer ${localKit}`, "content-type": "application/json" }, body: first[mode === "replayStart" ? "AcpTurnStart" : "AcpTurnEnd"]! });
      expect(replay.status).toBe(200);
      expect(host.get(id)?.status).toBe("working");
      expect((await call("GET", roomUrl)).json.receipts[bSeq]?.[handle]).toBe("delivered");
    } finally { release(); }
    await until(() => hasAnswer(bSeq));
  }, 15_000);
});

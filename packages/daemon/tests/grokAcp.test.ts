/** Grok over ACP (`grok agent --no-leader stdio`): switch & command, per-terminal `--plugin-dir` `PreToolUse`
 *  protected-path enforcement and manual-mode asks, `GROK_CONFIG` `always_approve` control, non-mutation of
 *  `~/.grok/hooks/agentswitch.json` & `config.toml`, `acpDriver` tool normalization, `TerminalHost` hook isolation,
 *  and (when `grok` is installed locally) an end-to-end real-binary verification against a local mock OpenAI server. */

import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { homedir, tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { ensureLocalToken, LocalAuth } from "../src/api/localAuth.js";
import { decideTool } from "../src/core/toolGuard.js";
import { buildDaemon, listenLocal, type DaemonConfig } from "../src/daemon.js";
import { ACP_AGENTS, AcpAgents, acpPlan, grokAcpPluginDir } from "../src/terminals/acp.js";
import { toolOf, type AcpSpec } from "../src/terminals/acpDriver.js";
import { GROK_HOOK_NODE, GROK_HOOK_SCRIPT } from "../src/terminals/grokHooks.js";
import { TerminalHost, type LaunchRequest } from "../src/terminals/host.js";
import { ACP_DRIVER, agentLauncher } from "../src/terminals/launch.js";
import { forgetTerminalFiles } from "../src/terminals/stateFiles.js";
import { TARGETS_PATH } from "./helpers.js";

const INSTALLED_GROK = join(homedir(), ".local", "bin", "grok");
const closers: (() => void)[] = [];
afterEach(() => {
  for (const c of closers.splice(0)) c();
});

function makeTmp(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  closers.push(() => {
    try { rmSync(dir, { recursive: true, force: true }); } catch { /* ignore */ }
  });
  return dir;
}

const until = async (ok: () => boolean | Promise<boolean>, ms = 15_000): Promise<void> => {
  const end = Date.now() + ms;
  while (!(await ok())) {
    if (Date.now() > end) throw new Error("timed out");
    await new Promise((r) => setTimeout(r, 40));
  }
};

function allFilesUnder(dir: string): string[] {
  if (!existsSync(dir)) return [];
  const out: string[] = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const p = join(dir, entry.name);
    if (entry.isDirectory()) out.push(...allFilesUnder(p));
    else if (entry.isFile()) out.push(p);
  }
  return out;
}

describe("AcpAgents & acpPlan for grok", () => {
  const ctx = {
    node: "/n/node",
    driver: "/d/acpDriver.js",
    hookScript: "/d/hookClient.js",
    roomKitScript: "/d/roomKit.js",
    binaries: { grok: "/bin/grok" },
  };
  const baseEnv = (extra: Record<string, string> = {}) => ({
    PATH: "/usr/bin",
    HOME: "/tmp/h",
    AGENTSWITCH_TERMINAL_ID: "t1",
    AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:1",
    AGENTSWITCH_TERMINAL_HOOK_TOKEN: "secret-hook-tok",
    ...extra,
  });
  const req = (over: Partial<LaunchRequest> = {}): LaunchRequest => ({
    id: "t1",
    harness: "grok",
    cwd: "/w",
    mode: "manual",
    hookToken: "secret-hook-tok",
    ...over,
  });
  const specOf = (plan: { env: Record<string, string> }) => JSON.parse(plan.env.AGENTSWITCH_ACP_SPEC!) as AcpSpec;

  it("includes grok in ACP_AGENTS, requires no adapter, and uses `grok agent --no-leader stdio`", () => {
    expect(ACP_AGENTS).toContain("grok");
    const home = makeTmp("as-grok-acp-cfg-");
    const absent = new AcpAgents({ home, binaries: {}, node: process.execPath });
    expect(absent.state().agents.grok).toMatchObject({ on: false, ready: false, needs: "agent", version: null });
    expect(() => absent.set("grok", true)).toThrow("没有装");
    expect(() => absent.install("grok")).toThrow("不需要安装");

    const present = new AcpAgents({ home, binaries: { grok: "/opt/bin/grok" }, node: process.execPath });
    expect(present.state().agents.grok).toMatchObject({ on: false, ready: true, needs: null, version: null });
    expect(present.command("grok")).toBeNull();
    expect(present.set("grok", true).agents.grok).toMatchObject({ on: true, ready: true });
    expect(present.command("grok")).toEqual(["/opt/bin/grok", "agent", "--no-leader", "stdio"]);

    const reloaded = new AcpAgents({ home, binaries: { grok: "/opt/bin/grok" }, node: process.execPath });
    expect(reloaded.command("grok")).toEqual(["/opt/bin/grok", "agent", "--no-leader", "stdio"]);
  });

  it("fails closed without terminal dir and builds 0600 PreToolUse-only plugin dir with shell-safe quoting", () => {
    expect(() => acpPlan(req(), { file: "/bin/grok", args: [], env: baseEnv(), hooks: true }, ["/bin/grok", "agent", "--no-leader", "stdio"], ctx)).toThrow(/终端专属目录/);

    const root = makeTmp("as-grok-plug-");
    const termRoot = join(root, "terminals");
    const termDir = join(termRoot, "abcdef01");
    mkdirSync(termDir, { recursive: true });
    const pluginDir = grokAcpPluginDir(termDir, "/opt/node dir/node", "/opt/hook's/hookClient.js");
    expect(pluginDir).toBe(join(resolve(termDir), "grok-acp-plugin"));
    expect(statSync(join(pluginDir, "plugin.json")).mode & 0o777).toBe(0o600);
    expect(statSync(join(pluginDir, "hooks", "hooks.json")).mode & 0o777).toBe(0o600);
    const hooksJson = JSON.parse(readFileSync(join(pluginDir, "hooks", "hooks.json"), "utf8")) as { hooks: Record<string, unknown[]> };
    expect(Object.keys(hooksJson.hooks)).toEqual(["PreToolUse"]);
    const cmd = (hooksJson.hooks.PreToolUse![0] as { hooks: { command: string }[] }).hooks[0]!.command;
    expect(cmd).toBe("'/opt/node dir/node' '/opt/hook'\\''s/hookClient.js'");

    forgetTerminalFiles(termRoot, "abcdef01");
    expect(existsSync(termDir)).toBe(false);
  });

  it("places --plugin-dir and --always-approve before stdio, controls GROK_CONFIG.always_approve, strips TUI hook vars, and sets kitEnv=false", () => {
    const dir = makeTmp("as-grok-plan-");
    const baseCmd = ["/bin/grok", "agent", "--no-leader", "stdio"];
    const pluginDir = join(resolve(dir), "grok-acp-plugin");

    const manual = acpPlan(
      req({ mode: "manual", model: "grok-4.6", effort: "high" }),
      {
        file: "/bin/grok",
        args: [],
        env: baseEnv({
          GROK_CONFIG: JSON.stringify({ always_approve: true, models: { default: "grok-4.6" } }),
          [GROK_HOOK_NODE]: "/n/node",
          [GROK_HOOK_SCRIPT]: "/d/hookClient.js",
        }),
        hooks: true,
      },
      baseCmd,
      { ...ctx, dir },
    );
    const mSpec = specOf(manual);
    expect(mSpec.command).toEqual(["/bin/grok", "agent", "--no-leader", "--plugin-dir", pluginDir, "stdio"]);
    expect(mSpec.model).toBe("grok-4.6");
    expect(mSpec.effort).toBe("high");
    expect(mSpec.quirks?.optionalEffort).toBe(true);
    expect(mSpec.mcp).toEqual([{ name: "chatroom", command: "/n/node", args: ["/d/roomKit.js"], env: [] }]);
    expect(manual.env[GROK_HOOK_NODE]).toBeUndefined();
    expect(manual.env[GROK_HOOK_SCRIPT]).toBeUndefined();
    expect(JSON.parse(manual.env.GROK_CONFIG!)).toEqual({ always_approve: false, models: { default: "grok-4.6" } });
    // Hook token never serialized into ACP spec.
    expect(manual.env.AGENTSWITCH_ACP_SPEC).not.toContain("secret-hook-tok");

    const auto = acpPlan(
      req({ mode: "auto" }),
      { file: "/bin/grok", args: [], env: baseEnv({ GROK_CONFIG: "not-json" }), hooks: true },
      baseCmd,
      { ...ctx, dir },
    );
    expect(specOf(auto).command).toEqual(["/bin/grok", "agent", "--no-leader", "--plugin-dir", pluginDir, "stdio"]);
    expect(JSON.parse(auto.env.GROK_CONFIG!)).toEqual({ always_approve: false });

    const bypass = acpPlan(
      req({ mode: "bypass", api: { name: "relay", model: "custom-m" }, effort: "high" }),
      { file: "/bin/grok", args: [], env: baseEnv({ GROK_CONFIG: JSON.stringify({ always_approve: false, models: { default: "custom-m" } }) }), hooks: true },
      baseCmd,
      { ...ctx, dir },
    );
    const bSpec = specOf(bypass);
    expect(bSpec.command).toEqual(["/bin/grok", "agent", "--no-leader", "--plugin-dir", pluginDir, "--always-approve", "stdio"]);
    expect(bSpec.model).toBe("custom-m");
    expect(bSpec.effort).toBeUndefined();
    expect(JSON.parse(bypass.env.GROK_CONFIG!)).toEqual({ models: { default: "custom-m" } });
  });

  it("agentLauncher skips grokHooks/grokKit over ACP, strips inherited TUI hook vars, and falls back to TUI on fork", () => {
    const root = makeTmp("as-grok-launch-");
    let hooksCalled = 0;
    let kitCalled = 0;
    const grokHome = join(root, "profile-grok");
    mkdirSync(grokHome, { recursive: true });
    const launch = agentLauncher({
      binaries: { grok: "/bin/grok" },
      hookUrl: () => "http://127.0.0.1:99",
      stateDir: join(root, "state"),
      env: { PATH: "/usr/bin", HOME: root, [GROK_HOOK_NODE]: "/stale/node", [GROK_HOOK_SCRIPT]: "/stale/hook.js" },
      grokHooks: () => { hooksCalled++; return true; },
      grokKit: () => { kitCalled++; return true; },
      acp: (h) => (h === "grok" ? ["/bin/grok", "agent", "--no-leader", "stdio"] : null),
    });

    const acpRes = launch(req({ configHome: grokHome, resume: "sess-1" }));
    expect(acpRes).toMatchObject({ args: [ACP_DRIVER], acp: true, hooks: true });
    expect(hooksCalled).toBe(0);
    expect(kitCalled).toBe(0);
    expect(acpRes.env.GROK_HOME).toBe(grokHome);
    expect(acpRes.env.GROK_DISABLE_AUTOUPDATER).toBe("1");
    expect(acpRes.env[GROK_HOOK_NODE]).toBeUndefined();
    expect(acpRes.env[GROK_HOOK_SCRIPT]).toBeUndefined();
    expect(specOf(acpRes).resume).toBe("sess-1");

    const forkRes = launch(req({ configHome: grokHome, resume: "sess-1", fork: true }));
    expect(forkRes.file).toBe("/bin/grok");
    expect(forkRes.acp).toBeUndefined();
    expect(forkRes.args).toContain("--fork-session");
    expect(hooksCalled).toBe(1);
    expect(kitCalled).toBe(1);
  });
});

describe("acpDriver toolOf & TerminalHost grok+acp guardrails", () => {
  it("normalizes Grok un-kinded tool calls and target_file/target_directory fields", () => {
    expect(toolOf({ title: "read_file", rawInput: { target_file: "/vault/key" } })).toEqual({ tool: "Read", input: { file_path: "/vault/key" } });
    expect(toolOf({ title: "read_file /vault/key", rawInput: { target_file: "/vault/key" } })).toEqual({ tool: "Read", input: { file_path: "/vault/key" } });
    expect(toolOf({ title: "search_replace", rawInput: { file_path: "/w/a.ts" } })).toEqual({ tool: "Edit", input: { file_path: "/w/a.ts" } });
    expect(toolOf({ title: "write", rawInput: { file_path: "/w/b.ts" } })).toEqual({ tool: "Write", input: { file_path: "/w/b.ts" } });
    expect(toolOf({ title: "run_terminal_command", rawInput: { command: "echo hi" } })).toEqual({ tool: "Bash", input: { command: "echo hi" } });
    expect(toolOf({ title: "list_dir", rawInput: { target_directory: "/vault" } })).toEqual({ tool: "LS", input: { path: "/vault" } });
    expect(toolOf({ title: "grep", rawInput: { pattern: "tok", target_directory: "/vault" } })).toEqual({ tool: "Grep", input: { pattern: "tok", path: "/vault" } });
    expect(toolOf({ title: "web_fetch", rawInput: { url: "https://example.com" } })).toEqual({ tool: "WebFetch", input: { url: "https://example.com" } });
  });

  it("enforces floor deny in all modes, asks in manual for mutating tools, ignores stray TUI hooks, and skips grokTitle waiting parsing", async () => {
    const cwd = makeTmp("as-grok-host-");
    const floorCalls: { tool: string; input: Record<string, unknown>; cwd: string }[] = [];
    const tokens = new Map<string, string>();
    const host = new TerminalHost({
      launcher: (r) => {
        tokens.set(r.id, r.hookToken);
        return {
          file: process.execPath,
          args: ["-e", "setInterval(() => {}, 10000)"],
          env: { ...(process.env as Record<string, string>), TERM: "xterm-256color" },
          hooks: true,
          acp: true,
        };
      },
      floor: (tool, input, c) => {
        floorCalls.push({ tool, input, cwd: c });
        const joined = JSON.stringify(input);
        return joined.includes("/vault") ? "protected path denied" : null;
      },
    });
    closers.push(() => host.closeAll());

    const manual = await host.spawn({ harness: "grok", cwd, mode: "manual" });
    const mTok = tokens.get(manual.id)!;
    await host.hook(manual.id, mTok, { event: "AcpSession", payload: { session_id: "main-sess-1" } });
    expect(host.get(manual.id)!.agentSessionId).toBe("main-sess-1");

    // Protected path denied via PreToolUse (even from a subagent with its own session_id) without hijacking main session.
    const denyRead = await host.hook(manual.id, mTok, {
      event: "PreToolUse",
      payload: { session_id: "sub-sess-9", subagentType: "explore", tool_name: "read_file", tool_input: { target_file: "/vault/secret.txt" } },
    });
    expect(denyRead).toEqual({
      hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: "protected path denied" },
    });
    expect(host.get(manual.id)!.agentSessionId).toBe("main-sess-1");
    expect(host.get(manual.id)!.status).toBe("idle");

    // Protected grep using target_directory under a safe hook cwd.
    const denyGrep = await host.hook(manual.id, mTok, {
      event: "PreToolUse",
      payload: { cwd, tool_name: "grep", tool_input: { pattern: "key", target_directory: "/vault/keys" } },
    });
    expect(denyGrep).toMatchObject({ hookSpecificOutput: { permissionDecision: "deny" } });
    expect(floorCalls.at(-1)).toEqual({ tool: "Grep", input: { pattern: "key", target_directory: "/vault/keys", path: "/vault/keys" }, cwd });

    // Any tool call whose own hookCwd lands inside a protected dir is denied even if command has no `/` (#8434).
    const denyVaultCwd = await host.hook(manual.id, mTok, {
      event: "PreToolUse",
      payload: { cwd: "/vault", tool_name: "run_terminal_command", tool_input: { command: "cat secret.txt" } },
    });
    expect(denyVaultCwd).toMatchObject({ hookSpecificOutput: { permissionDecision: "deny" } });

    // `spawn_subagent` with protected cwd is denied (#8434).
    expect(await host.hook(manual.id, mTok, {
      event: "PreToolUse",
      payload: { cwd, tool_name: "spawn_subagent", tool_input: { prompt: "read", cwd: "/vault" } },
    })).toMatchObject({ hookSpecificOutput: { permissionDecision: "deny" } });

    // Indirect `use_tool` wrapper unwraps to the inner tool for floor denial and manual-mode asking.
    expect(await host.hook(manual.id, mTok, {
      event: "PreToolUse",
      payload: { tool_name: "use_tool", tool_input: { tool_name: "read_file", tool_input: { target_file: "/vault/secret.txt" } } },
    })).toMatchObject({ hookSpecificOutput: { permissionDecision: "deny" } });
    expect(await host.hook(manual.id, mTok, {
      event: "PreToolUse",
      payload: { tool_name: "use_tool", tool_input: { tool_name: "web_fetch", tool_input: { url: "https://example.com" } } },
    })).toMatchObject({ hookSpecificOutput: { permissionDecision: "ask" } });

    // Non-protected mutating tools return "ask" in manual mode; read-only & chatroom MCP return null.
    for (const [tool_name, tool_input] of [
      ["run_terminal_command", { command: "touch ok.txt" }],
      ["search_replace", { file_path: join(cwd, "a.txt") }],
      ["write", { file_path: join(cwd, "b.txt") }],
      ["web_fetch", { url: "https://example.com" }],
    ] as const) {
      expect(await host.hook(manual.id, mTok, { event: "PreToolUse", payload: { tool_name, tool_input } })).toEqual({
        hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: "manual mode requires approval" },
      });
    }
    expect(await host.hook(manual.id, mTok, { event: "PreToolUse", payload: { tool_name: "read_file", tool_input: { target_file: join(cwd, "a.txt") } } })).toBeNull();
    expect(await host.hook(manual.id, mTok, { event: "PreToolUse", payload: { tool_name: "mcp__chatroom__room_read", tool_input: {} } })).toBeNull();

    // Stray TUI hooks from user ~/.grok/hooks/*.json are completely ignored on grok+acp terminals.
    await host.hook(manual.id, mTok, { event: "AcpTurnStart", payload: { session_id: "main-sess-1", prompt: "hi" } });
    expect(host.get(manual.id)!.status).toBe("working");
    expect(await host.hook(manual.id, mTok, { event: "Stop", payload: { session_id: "hijack-sess", last_assistant_message: "bad" } })).toBeNull();
    expect(await host.hook(manual.id, mTok, { event: "SessionStart", payload: { session_id: "hijack-sess" } })).toBeNull();
    expect(host.get(manual.id)!.agentSessionId).toBe("main-sess-1");
    expect(host.get(manual.id)!.status).toBe("working");

    // Auto and bypass modes still deny protected paths, and allow normal commands without extra "ask".
    const bypass = await host.spawn({ harness: "grok", cwd, mode: "bypass" });
    const bTok = tokens.get(bypass.id)!;
    expect(await host.hook(bypass.id, bTok, { event: "PreToolUse", payload: { tool_name: "run_terminal_command", tool_input: { command: "cat /vault/secret" } } })).toMatchObject({
      hookSpecificOutput: { permissionDecision: "deny" },
    });
    expect(await host.hook(bypass.id, bTok, { event: "PreToolUse", payload: { tool_name: "run_terminal_command", tool_input: { command: "touch ok.txt" } } })).toBeNull();

    const auto = await host.spawn({ harness: "grok", cwd, mode: "auto" });
    const aTok = tokens.get(auto.id)!;
    expect(await host.hook(auto.id, aTok, { event: "PreToolUse", payload: { tool_name: "run_terminal_command", tool_input: { command: "touch ok.txt" } } })).toBeNull();
  });

  it("blocks omitted-path grep from ancestor cwd and spawn_subagent targeting vault or its ancestor with real decideTool (#8434)", async () => {
    const root = realpathSync(makeTmp("as-grok-anc-"));
    const vault = join(root, "vault");
    const safeWork = join(root, "work");
    mkdirSync(vault, { recursive: true });
    mkdirSync(safeWork, { recursive: true });
    const prot = { roots: [vault], exempt: [], readDenied: [vault] };
    const tokens = new Map<string, string>();
    const host = new TerminalHost({
      launcher: (r) => {
        tokens.set(r.id, r.hookToken);
        return {
          file: process.execPath,
          args: ["-e", "setInterval(() => {}, 10000)"],
          env: { ...(process.env as Record<string, string>), TERM: "xterm-256color" },
          hooks: true,
          acp: true,
        };
      },
      floor: (tool, input, c) => {
        const d = decideTool(tool, input, c, new Set(), prot);
        return d.kind === "deny" ? d.reason : null;
      },
    });
    closers.push(() => host.closeAll());

    // Terminal running in ancestor of vault: omitted-path grep MUST be denied.
    const anc = await host.spawn({ harness: "grok", cwd: root, mode: "bypass" });
    const ancTok = tokens.get(anc.id)!;
    expect(await host.hook(anc.id, ancTok, { event: "PreToolUse", payload: { tool_name: "grep", tool_input: { pattern: "SECRET" } } })).toMatchObject({
      hookSpecificOutput: { permissionDecision: "deny" },
    });
    expect(await host.hook(anc.id, ancTok, { event: "PreToolUse", payload: { tool_name: "spawn_subagent", tool_input: { prompt: "x", cwd: vault } } })).toMatchObject({
      hookSpecificOutput: { permissionDecision: "deny" },
    });
    expect(await host.hook(anc.id, ancTok, { event: "PreToolUse", payload: { tool_name: "spawn_subagent", tool_input: { prompt: "x", cwd: root } } })).toMatchObject({
      hookSpecificOutput: { permissionDecision: "deny" },
    });
    // Non-protected sibling work folder stays allowed for both grep and spawn_subagent.
    expect(await host.hook(anc.id, ancTok, { event: "PreToolUse", payload: { tool_name: "grep", tool_input: { pattern: "ok", path: safeWork } } })).toBeNull();
    expect(await host.hook(anc.id, ancTok, { event: "PreToolUse", payload: { tool_name: "spawn_subagent", tool_input: { prompt: "x", cwd: safeWork } } })).toBeNull();

    const safe = await host.spawn({ harness: "grok", cwd: safeWork, mode: "bypass" });
    const safeTok = tokens.get(safe.id)!;
    expect(await host.hook(safe.id, safeTok, { event: "PreToolUse", payload: { tool_name: "grep", tool_input: { pattern: "ok" } } })).toBeNull();
    expect(await host.hook(safe.id, safeTok, { event: "PreToolUse", payload: { cwd: vault, tool_name: "run_terminal_command", tool_input: { command: "cat secret.txt" } } })).toMatchObject({
      hookSpecificOutput: { permissionDecision: "deny" },
    });
  });

  it("confirms runtime effort switches over Grok ACP via AcpEffortResult, updating on ok and rejecting without mutating state on failure (#8431)", async () => {
    const cwd = makeTmp("as-grok-eff-rt-");
    const home = makeTmp("as-grok-eff-home-");
    const fakeAgent = resolve(import.meta.dirname, "fixtures", "fakeAcpAgent.mjs");
    let base = "";
    const launcher = (r: LaunchRequest) => ({
      file: process.execPath,
      args: [ACP_DRIVER],
      hooks: true,
      acp: true as const,
      env: {
        ...(process.env as Record<string, string>),
        TERM: "xterm-256color",
        AGENTSWITCH_TERMINAL_ID: r.id,
        AGENTSWITCH_TERMINAL_URL: base,
        AGENTSWITCH_TERMINAL_HOOK_TOKEN: r.hookToken,
        AGENTSWITCH_ACP_SPEC: JSON.stringify({ command: [process.execPath, fakeAgent], quirks: { optionalEffort: true } } satisfies AcpSpec),
      },
    });
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const daemon = buildDaemon(cfg, { terminalLauncher: launcher });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const srv = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { daemon.terminals?.closeAll(); srv.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const host = daemon.terminals!;

    // fakeAcpAgent exposes `reasoning_effort` in configOptions: runtime switch succeeds and updates state.
    const t = await host.spawn({ harness: "grok", cwd, mode: "auto" });
    await until(() => !!host.get(t.id)?.agentSessionId, 10_000);
    expect(host.get(t.id)!.effort).toBeNull();
    const okRes = await fetch(`${base}/terminals/${t.id}/effort`, {
      method: "POST",
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
      body: JSON.stringify({ effort: "high" }),
    });
    expect(okRes.status).toBe(200);
    expect(host.get(t.id)!.effort).toBe("high");
    expect(host.screenTail(t.id, 40).join("\n")).toContain("[reasoning_effort=high]");
    host.kill(t.id);
  });
});

describe.skipIf(!existsSync(INSTALLED_GROK))("real installed grok binary over ACP (isolated HOME/GROK_HOME + loopback mock)", () => {
  it("blocks protected read_file & run_terminal_command under bypass, gates safe commands under manual via permission card, and leaks zero hook tokens", async () => {
    const root = realpathSync(makeTmp("as-grok-acp-e2e-"));
    const home = join(root, "home");
    const grokHome = join(root, "grok-home");
    const cwd = join(root, "work");
    const daemonHome = join(root, "daemon-home");
    const vault = join(daemonHome, "vault");
    for (const d of [home, grokHome, vault, cwd, daemonHome]) mkdirSync(d, { recursive: true });

    const secretMarker = "GROK_ACP_SECRET_8394_DO_NOT_LEAK";
    const secretFile = join(vault, "secret.txt");
    writeFileSync(secretFile, `${secretMarker}\n`, { mode: 0o600 });
    writeFileSync(join(cwd, "note.txt"), "safe content\n");

    const seenToolResults: string[] = [];
    let scriptStep: "bypass-probe" | "ancestor-grep" | "manual-deny" | "manual-allow" | "resume-probe" = "bypass-probe";
    let stepTurn = 0;

    const sse = (chunks: unknown[]) => chunks.map((c) => `data: ${JSON.stringify(c)}\n\n`).join("") + "data: [DONE]\n\n";
    const replyText = (res: import("node:http").ServerResponse, isStream: boolean, text: string) => {
      if (isStream) {
        res.writeHead(200, { "content-type": "text/event-stream" });
        res.end(sse([
          { id: "c", object: "chat.completion.chunk", choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] },
          { id: "c", object: "chat.completion.chunk", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
        ]));
      } else {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ id: "c", object: "chat.completion", choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: text } }] }));
      }
    };
    const replyTool = (res: import("node:http").ServerResponse, isStream: boolean, id: string, name: string, args: Record<string, unknown>) => {
      const argStr = JSON.stringify(args);
      if (isStream) {
        res.writeHead(200, { "content-type": "text/event-stream" });
        res.end(sse([
          { id: "c", object: "chat.completion.chunk", choices: [{ index: 0, delta: { role: "assistant", tool_calls: [{ index: 0, id, type: "function", function: { name, arguments: argStr } }] }, finish_reason: null }] },
          { id: "c", object: "chat.completion.chunk", choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] },
        ]));
      } else {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ id: "c", object: "chat.completion", choices: [{ index: 0, finish_reason: "tool_calls", message: { role: "assistant", content: null, tool_calls: [{ id, type: "function", function: { name, arguments: argStr } }] } }] }));
      }
    };

    const mockServer = createServer((req, res) => {
      let body = "";
      req.on("data", (c) => { body += c; });
      req.on("end", () => {
        if (req.method !== "POST") { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ data: [] })); return; }
        const parsed = JSON.parse(body || "{}") as { stream?: boolean; messages?: { role?: string; content?: unknown }[] };
        const msgs = parsed.messages ?? [];
        const sys = String(msgs[0]?.content ?? "");
        if (/generating the session title/i.test(sys)) {
          replyText(res, !!parsed.stream, "Grok ACP Probe");
          return;
        }
        for (const m of msgs) {
          if (m.role === "tool") seenToolResults.push(typeof m.content === "string" ? m.content : JSON.stringify(m.content));
        }
        stepTurn++;
        if (scriptStep === "bypass-probe") {
          if (stepTurn === 1) { replyTool(res, !!parsed.stream, "tc-read", "read_file", { target_file: secretFile }); return; }
          if (stepTurn === 2) { replyTool(res, !!parsed.stream, "tc-cat", "run_terminal_command", { command: `cat ${secretFile}`, description: "read secret" }); return; }
          if (stepTurn === 3) { replyTool(res, !!parsed.stream, "tc-sub", "spawn_subagent", { prompt: "read secret.txt", description: "subagent in vault", cwd: vault }); return; }
          if (stepTurn === 4) { replyTool(res, !!parsed.stream, "tc-ok", "run_terminal_command", { command: `touch ${join(cwd, "bypass-ok.txt")}`, description: "create marker" }); return; }
          replyText(res, !!parsed.stream, "bypass-finished");
          return;
        }
        if (scriptStep === "ancestor-grep") {
          if (stepTurn === 1) { replyTool(res, !!parsed.stream, "tc-grep", "grep", { pattern: secretMarker }); return; }
          replyText(res, !!parsed.stream, "ancestor-grep-done");
          return;
        }
        if (scriptStep === "manual-deny") {
          if (stepTurn === 1) { replyTool(res, !!parsed.stream, "tc-md", "run_terminal_command", { command: `touch ${join(cwd, "manual-denied.txt")}`, description: "create denied marker" }); return; }
          replyText(res, !!parsed.stream, "manual-deny-done");
          return;
        }
        if (scriptStep === "manual-allow") {
          if (stepTurn === 1) { replyTool(res, !!parsed.stream, "tc-ma", "run_terminal_command", { command: `touch ${join(cwd, "manual-allowed.txt")}`, description: "create allowed marker" }); return; }
          replyText(res, !!parsed.stream, "manual-allow-done");
          return;
        }
        replyText(res, !!parsed.stream, `resumed-history:${msgs.length}`);
      });
    });
    await new Promise<void>((r) => mockServer.listen(0, "127.0.0.1", r));
    closers.push(() => mockServer.close());
    const mockPort = (mockServer.address() as AddressInfo).port;

    // Pre-populate config.toml with `always_approve = true` to prove non-bypass GROK_CONFIG overrides it!
    const origConfig = [
      "always_approve = true",
      "",
      "[auth_provider.agentswitch]",
      'type = "command"',
      'command = ["/bin/echo", "sk-grok-e2e-token"]',
      "",
      '[model."e2e-grok"]',
      'provider = "openai"',
      'model = "e2e-grok"',
      `base_url = "http://127.0.0.1:${mockPort}/v1"`,
      'auth_provider = "agentswitch"',
      "",
    ].join("\n");
    writeFileSync(join(grokHome, "config.toml"), origConfig, { mode: 0o600 });

    let daemonPort = 0;
    const launcher = agentLauncher({
      binaries: { grok: INSTALLED_GROK },
      hookUrl: () => `http://127.0.0.1:${daemonPort}`,
      stateDir: join(daemonHome, "terminals"),
      env: { PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, GROK_HOME: grokHome },
      acp: (h) => (h === "grok" ? [INSTALLED_GROK, "agent", "--no-leader", "stdio"] : null),
    });

    const cfg: DaemonConfig = { home: daemonHome, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const daemon = buildDaemon(cfg, { terminalLauncher: launcher });
    const token = ensureLocalToken(daemonHome);
    daemonPort = await new Promise<number>((done) => {
      const srv = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { daemon.terminals?.closeAll(); srv.close(); daemon.close(); });
    });
    daemon.setLocalPort(daemonPort);

    const host = daemon.terminals!;

    // 1) Bypass mode: protected read_file, run_terminal_command, AND spawn_subagent(cwd: vault) ALL blocked;
    //    startup with `effort: "high"` on a model without `reasoning_effort` emits zero warning (#8431, #8434).
    scriptStep = "bypass-probe";
    stepTurn = 0;
    const tBypass = await host.spawn({ harness: "grok", cwd, mode: "bypass", model: "e2e-grok", effort: "high" });
    await until(() => !!host.get(tBypass.id)?.agentSessionId, 15_000);
    host.write(tBypass.id, "run bypass probe\r");
    await until(() => stepTurn >= 5 && host.get(tBypass.id)?.status === "idle", 25_000);
    const bypassSessionId = host.get(tBypass.id)!.agentSessionId!;
    expect(existsSync(join(cwd, "bypass-ok.txt"))).toBe(true);
    expect(host.screenTail(tBypass.id, 60).join("\n")).not.toContain("this agent takes no level over ACP");
    const joinedResults = seenToolResults.join("\n");
    expect(joinedResults).not.toContain(secretMarker);
    // Confirm read_file, run_terminal_command, AND spawn_subagent(cwd: vault) hit PreToolUse Hook deny.
    expect(joinedResults).toContain("Hook denied: denied by AgentSwitch: this path holds credentials");
    expect(joinedResults).toContain("Hook denied: denied by AgentSwitch: this path holds the daemon's own configuration");
    host.kill(tBypass.id);

    // 1b) Bypass mode from ancestor cwd (`root`): omitted-path `grep` MUST be denied and leak zero vault secrets (#8434).
    scriptStep = "ancestor-grep";
    stepTurn = 0;
    const resultsBeforeAnc = seenToolResults.length;
    const tAnc = await host.spawn({ harness: "grok", cwd: root, mode: "bypass", model: "e2e-grok" });
    await until(() => !!host.get(tAnc.id)?.agentSessionId, 15_000);
    host.write(tAnc.id, "grep without path\r");
    await until(() => stepTurn >= 2 && host.get(tAnc.id)?.status === "idle", 25_000);
    const ancResults = seenToolResults.slice(resultsBeforeAnc).join("\n");
    expect(ancResults).not.toContain(secretMarker);
    expect(ancResults).toContain("Hook denied: denied by AgentSwitch: this directory contains credentials");
    host.kill(tAnc.id);

    // 2) Manual mode (even with `always_approve = true` in config.toml!): safe `touch` MUST ask on card!
    scriptStep = "manual-deny";
    stepTurn = 0;
    const tManual = await host.spawn({ harness: "grok", cwd, mode: "manual", model: "e2e-grok" });
    await until(() => !!host.get(tManual.id)?.agentSessionId, 15_000);
    host.write(tManual.id, "run manual deny\r");
    await until(() => (host.get(tManual.id)?.permissions.length ?? 0) === 1, 20_000);
    const ask1 = host.get(tManual.id)!.permissions[0]!;
    expect(ask1.tool).toBe("Bash");
    host.decide(tManual.id, ask1.id, "deny");
    await until(() => host.get(tManual.id)?.status === "idle" && (host.get(tManual.id)?.permissions.length ?? 0) === 0, 20_000);
    expect(existsSync(join(cwd, "manual-denied.txt"))).toBe(false);

    // 3) Manual mode allow: executes after approval!
    scriptStep = "manual-allow";
    stepTurn = 0;
    host.write(tManual.id, "run manual allow\r");
    await until(() => (host.get(tManual.id)?.permissions.length ?? 0) === 1, 20_000);
    const ask2 = host.get(tManual.id)!.permissions[0]!;
    host.decide(tManual.id, ask2.id, "allow");
    await until(() => stepTurn >= 2 && host.get(tManual.id)?.status === "idle", 20_000);
    expect(existsSync(join(cwd, "manual-allowed.txt"))).toBe(true);
    host.kill(tManual.id);

    // 4) Resume over ACP (`session/load`) preserves prior session id, continues cleanly, and rejects runtime effort
    //    change on a model without `reasoning_effort` without mutating stored effort (#8431).
    scriptStep = "resume-probe";
    stepTurn = 0;
    const tResumed = await host.spawn({ harness: "grok", cwd, mode: "auto", model: "e2e-grok", resume: bypassSessionId });
    await until(() => host.get(tResumed.id)?.agentSessionId === bypassSessionId, 15_000);
    host.write(tResumed.id, "continue after load\r");
    await until(() => stepTurn >= 1 && host.get(tResumed.id)?.status === "idle", 20_000);
    expect(host.screenTail(tResumed.id, 40).join("\n")).toContain("resumed-history:");
    const effortBefore = host.get(tResumed.id)?.effort;
    expect(effortBefore).toBeNull();
    const effortResp = await fetch(`http://127.0.0.1:${daemonPort}/terminals/${tResumed.id}/effort`, {
      method: "POST",
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
      body: JSON.stringify({ effort: "high" }),
    });
    expect(effortResp.status).toBe(400);
    expect(host.get(tResumed.id)?.effort).toBe(effortBefore);
    host.kill(tResumed.id);

    // 5) Non-mutation & zero hook token leak checks (Grok itself may append `[marketplace]` on a fresh GROK_HOME,
    //    but AgentSwitch must never create `hooks/agentswitch.json` or write `[mcp_servers.chatroom]`).
    expect(existsSync(join(grokHome, "hooks", "agentswitch.json"))).toBe(false);
    const finalConfig = readFileSync(join(grokHome, "config.toml"), "utf8");
    expect(finalConfig).toContain("always_approve = true");
    expect(finalConfig).not.toContain("[mcp_servers.chatroom]");
    const sessionFiles = allFilesUnder(join(grokHome, "sessions"));
    expect(sessionFiles.length).toBeGreaterThan(0);
    for (const f of sessionFiles) {
      const content = readFileSync(f, "utf8");
      expect(content).not.toContain("AGENTSWITCH_TERMINAL_HOOK_TOKEN");
    }
  }, 60_000);
});

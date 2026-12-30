/** Antigravity CLI over ACP protected-path enforcement via per-terminal `--cli_dir_name` (user #4189, lead #4262):
 *  - Merges user's `<geminiDir>/antigravity-cli/settings.json` (read-only) with our `permissions.deny` rules into
 *    `<terminalDir>/agy-acp/settings.json` (0600), preserving user allow/deny/ask and other keys.
 *  - Fails closed when user's `settings.json` is unreadable or malformed, or when an older `agy` lacks `--cli_dir_name`.
 *  - Handles custom `--gemini_dir` and paths containing spaces and Chinese characters.
 *  - End-to-end against the installed `agy` binary with a local fake Gemini HTTP server (temp HOME, no real model):
 *    verifies read_file, write_file, and run_command are blocked in both default and bypass modes, while auth and
 *    conversations stay in the original `<geminiDir>` and `/model` / `set_mode` do not mutate `settings.json`. */

import { spawn } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { homedir, tmpdir } from "node:os";
import { join, relative, resolve } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { acpPlan, agyAcpCliDir } from "../src/terminals/acp.js";
import type { AcpSpec } from "../src/terminals/acpDriver.js";
import { agyDenyRules, agySettings } from "../src/terminals/agy.js";
import type { LaunchRequest } from "../src/terminals/host.js";
import { ACP_DRIVER, agentLauncher } from "../src/terminals/launch.js";
import { forgetTerminalFiles } from "../src/terminals/stateFiles.js";

const INSTALLED_AGY = join(homedir(), ".local", "bin", "agy");
const closers: (() => void)[] = [];
afterEach(() => { for (const c of closers.splice(0)) c(); });

function makeTmp(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  closers.push(() => {
    try { rmSync(dir, { recursive: true, force: true }); } catch { /* ignore */ }
  });
  return dir;
}

describe("agyAcpCliDir & acpPlan protected-path merging (#4262)", () => {
  const ctx = {
    node: process.execPath,
    driver: ACP_DRIVER,
    hookScript: "/d/hookClient.js",
    roomKitScript: "/d/roomKit.js",
    binaries: { agy: "/bin/agy" },
  };
  const baseEnv = (home: string) => ({
    PATH: "/usr/bin",
    HOME: home,
    AGENTSWITCH_TERMINAL_ID: "abcdef01",
    AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:1",
    AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok",
  });
  const req = (over: Partial<LaunchRequest> = {}): LaunchRequest => ({
    id: "abcdef01",
    harness: "agy",
    cwd: "/w",
    mode: "manual",
    hookToken: "tok",
    ...over,
  });

  it("merges user settings.json read-only, preserves allow/deny/ask, appends our deny at 0600, and cleans up with terminal dir", () => {
    const root = makeTmp("as-agy-acp-merge-");
    const home = join(root, "home");
    const geminiDir = join(home, ".gemini");
    const appDataDir = join(geminiDir, "antigravity-cli");
    mkdirSync(appDataDir, { recursive: true });
    const origPath = join(appDataDir, "settings.json");
    const origContent = `${JSON.stringify({
      theme: "dark",
      trustedWorkspaces: ["/work"],
      permissions: {
        allow: ["read_file(/allowed)"],
        deny: ["read_file(/user-secret)", "read_file(/shared)"],
        ask: ["command(rm *)"],
      },
    }, null, 2)}\n`;
    writeFileSync(origPath, origContent, { mode: 0o600 });

    const terminalsRoot = join(root, "terminals");
    const termDir = join(terminalsRoot, "abcdef01");
    mkdirSync(termDir, { recursive: true });

    const deny = ["read_file(/shared)", "read_file(/vault)", "write_file(/vault)"];
    const plan = acpPlan(
      req(),
      { file: "/bin/agy", args: ["--settings", JSON.stringify(agySettings("manual", null, deny))], env: baseEnv(home), hooks: true },
      ["/bin/agy", "acp"],
      { ...ctx, dir: termDir },
    );
    const spec = JSON.parse(plan.env.AGENTSWITCH_ACP_SPEC!) as AcpSpec;
    const flag = spec.command.find((a) => a.startsWith("--cli_dir_name="));
    expect(flag).toBeTruthy();

    // Original settings.json is strictly untouched.
    expect(readFileSync(origPath, "utf8")).toBe(origContent);

    // Merged file lives in terminalDir/agy-acp/settings.json with mode 0600.
    const mergedPath = join(termDir, "agy-acp", "settings.json");
    expect(statSync(mergedPath).mode & 0o777).toBe(0o600);
    const merged = JSON.parse(readFileSync(mergedPath, "utf8")) as Record<string, any>;
    expect(merged.theme).toBe("dark");
    expect(merged.trustedWorkspaces).toEqual(["/work"]);
    expect(merged.permissions.allow).toEqual(["read_file(/allowed)"]);
    expect(merged.permissions.ask).toEqual(["command(rm *)"]);
    // User deny first, our deny appended after (deduped).
    expect(merged.permissions.deny).toEqual([
      "read_file(/user-secret)",
      "read_file(/shared)",
      "read_file(/vault)",
      "write_file(/vault)",
    ]);

    // Relative path from appDataDir resolves exactly to termDir/agy-acp.
    const rel = flag!.slice("--cli_dir_name=".length);
    expect(realpathSync(resolve(appDataDir, rel))).toBe(realpathSync(join(termDir, "agy-acp")));

    // Removed when the terminal ends.
    forgetTerminalFiles(terminalsRoot, "abcdef01");
    expect(existsSync(termDir)).toBe(false);
    expect(readFileSync(origPath, "utf8")).toBe(origContent);
  });

  it("handles custom --gemini_dir and paths with spaces and Chinese characters, including API-key profiles", () => {
    const root = makeTmp("as-agy-acp-空格中文-");
    const home = join(root, "用户 目录");
    const geminiDir = join(root, "自定义 配置", ".gemini");
    const termDir = join(root, "终端 状态", "term 1");
    mkdirSync(termDir, { recursive: true });

    const deny = ["read_file(/vault)"];
    const plan = acpPlan(
      req({ api: { name: "k" }, mode: "bypass" }),
      {
        file: "/bin/sh",
        args: ["-c", "k", "sh", "node", "hook", "/bin/agy", `--gemini_dir=${geminiDir}`, "--settings", JSON.stringify(agySettings("bypass", null, deny))],
        env: baseEnv(home),
        hooks: true,
      },
      ["/bin/agy", "acp"],
      { ...ctx, dir: termDir },
    );
    const spec = JSON.parse(plan.env.AGENTSWITCH_ACP_SPEC!) as AcpSpec;
    expect(spec.command).toContain(`--gemini_dir=${resolve(geminiDir)}`);
    const flag = spec.command.find((a) => a.startsWith("--cli_dir_name="))!;
    expect(flag).toBeTruthy();
    const rel = flag.slice("--cli_dir_name=".length);
    expect(realpathSync(resolve(join(geminiDir, "antigravity-cli"), rel))).toBe(realpathSync(join(termDir, "agy-acp")));
    expect(spec.command).toContain("--dangerously-skip-permissions");
  });

  it("through agentLauncher: keeps original settings.json read-only on trust, handles dangling symlinks, relative AGY_HOME, and symlinked geminiDir of different depth (review #4288)", () => {
    const setup = (opts: { relativeHome?: boolean; symlinkGemini?: boolean } = {}) => {
      const root = realpathSync(makeTmp("as-agy-launch-acp-"));
      const cwd = join(root, "work", "sub");
      const stateDir = join(root, "terminals");
      const realG = opts.symlinkGemini ? join(root, "deep", "nested", "配置 1") : join(root, "配置 1");
      const g = opts.symlinkGemini ? join(root, "link-g") : realG;
      const app = join(realG, "antigravity-cli");
      const orig = join(app, "settings.json");
      const copy = join(stateDir, "abcdef01", "agy-acp", "settings.json");
      for (const d of [cwd, app]) mkdirSync(d, { recursive: true });
      if (opts.symlinkGemini) symlinkSync(realG, g);
      const launch = agentLauncher({
        binaries: { agy: "/bin/agy" },
        hookUrl: () => "http://127.0.0.1:1",
        stateDir,
        env: { PATH: "/usr/bin", HOME: root, AGENTSWITCH_AGY_HOME: opts.relativeHome ? relative(process.cwd(), g) : g },
        trustedFolders: () => ({ folders: [], only: [], opened: true }),
        protected: { roots: [join(root, "secret")], exempt: [] },
        acp: () => ["/bin/agy", "acp"],
      });
      return { orig, copy, realG, cwd, run: (trust = true) => launch({ harness: "agy", cwd, mode: "manual", hookToken: "tok", id: "abcdef01", ...(trust ? {} : { trust: false as const }) }) };
    };

    // 1. Original stays read-only even when cwd is trusted; trust goes into per-terminal copy only.
    {
      const { orig, copy, cwd, run } = setup();
      const original = JSON.stringify({ theme: "dark", permissions: { ask: ["command(ls)"] } });
      writeFileSync(orig, original);
      run(true);
      expect(JSON.parse(readFileSync(copy, "utf8")).trustedWorkspaces).toContain(cwd);
      expect(readFileSync(orig, "utf8")).toBe(original);
    }
    // 2. Does not create original settings.json just to trust a folder.
    {
      const { orig, run } = setup();
      run(true);
      expect(existsSync(orig)).toBe(false);
    }
    // 3. Refused launch (malformed permissions) never mutates original settings.json.
    {
      const { orig, run } = setup();
      const original = JSON.stringify({ permissions: { deny: 123 } });
      writeFileSync(orig, original);
      expect(() => run(true)).toThrow();
      expect(readFileSync(orig, "utf8")).toBe(original);
    }
    // 4. Dangling symlink at original settings.json fails closed without repairing it.
    {
      const { orig, run } = setup();
      symlinkSync(`${orig}.missing`, orig);
      expect(() => run(true)).toThrow();
      expect(existsSync(orig)).toBe(false);
    }
    // 5. Relative AGENTSWITCH_AGY_HOME resolves to the exact same absolute path in both daemon and driver.
    {
      const { cwd, realG, copy, run } = setup({ relativeHome: true });
      const plan = run(false);
      const command = (JSON.parse(plan.env.AGENTSWITCH_ACP_SPEC!) as AcpSpec).command;
      const flag = (prefix: string) => command.find((a) => a.startsWith(prefix))!.slice(prefix.length);
      const home = resolve(cwd, flag("--gemini_dir="));
      expect(home).toBe(realG);
      expect(resolve(home, "antigravity-cli", flag("--cli_dir_name="), "settings.json")).toBe(copy);
    }
    // 6. Symlinked geminiDir of different depth: lexical filepath.Join(geminiDir, "antigravity-cli", rel) lands on copy.
    {
      const { cwd, copy, run } = setup({ symlinkGemini: true });
      const plan = run(false);
      const command = (JSON.parse(plan.env.AGENTSWITCH_ACP_SPEC!) as AcpSpec).command;
      const flag = (prefix: string) => command.find((a) => a.startsWith(prefix))!.slice(prefix.length);
      const home = resolve(cwd, flag("--gemini_dir="));
      expect(resolve(home, "antigravity-cli", flag("--cli_dir_name="), "settings.json")).toBe(copy);
    }
    // 7. Untrusted folder (trust: false) stays out of both settings files.
    {
      const { orig, copy, run } = setup();
      run(false);
      expect(existsSync(orig)).toBe(false);
      expect(JSON.parse(readFileSync(copy, "utf8")).trustedWorkspaces).toBeUndefined();
    }
  });

  it("fails closed when user settings.json is unreadable, invalid JSON, or has malformed permissions", () => {
    const root = makeTmp("as-agy-acp-bad-");
    const geminiDir = join(root, ".gemini");
    const appDataDir = join(geminiDir, "antigravity-cli");
    const termDir = join(root, "term");
    mkdirSync(appDataDir, { recursive: true });
    mkdirSync(termDir, { recursive: true });
    const origPath = join(appDataDir, "settings.json");

    // 1. Invalid JSON
    writeFileSync(origPath, "{not json");
    expect(() => agyAcpCliDir(geminiDir, termDir, ["read_file(/v)"])).toThrow(/无法解析/);

    // 2. Non-object JSON
    writeFileSync(origPath, "[]");
    expect(() => agyAcpCliDir(geminiDir, termDir, ["read_file(/v)"])).toThrow(/格式无效/);

    // 3. Malformed permissions field
    writeFileSync(origPath, JSON.stringify({ permissions: "bad" }));
    expect(() => agyAcpCliDir(geminiDir, termDir, ["read_file(/v)"])).toThrow(/permissions 字段格式无效/);

    // 4. Malformed permissions.deny
    writeFileSync(origPath, JSON.stringify({ permissions: { deny: [123] } }));
    expect(() => agyAcpCliDir(geminiDir, termDir, ["read_file(/v)"])).toThrow(/permissions\.deny 格式无效/);

    // 5. Unreadable file (or directory where file expected)
    rmSync(origPath);
    mkdirSync(origPath);
    expect(() => agyAcpCliDir(geminiDir, termDir, ["read_file(/v)"])).toThrow(/无法读取/);
    rmSync(origPath, { recursive: true });
    writeFileSync(origPath, "{}");
    chmodSync(origPath, 0o000);
    closers.push(() => { try { chmodSync(origPath, 0o600); } catch { /* ignore */ } });
    if (process.getuid?.() !== 0) {
      expect(() => agyAcpCliDir(geminiDir, termDir, ["read_file(/v)"])).toThrow(/无法读取/);
    }
  });

  it("acpDriver fails closed with a clear message when an older agy rejects --cli_dir_name", async () => {
    const root = makeTmp("as-agy-acp-old-");
    const fakeOldAgy = join(root, "old-agy.mjs");
    writeFileSync(fakeOldAgy, `process.stderr.write("Error: flags provided but not defined: -cli_dir_name\\n"); process.exit(1);\n`);
    const spec: AcpSpec = { command: [process.execPath, fakeOldAgy, "acp", "--cli_dir_name=../t1/agy-acp"] };
    let out = "";
    const child = spawn(process.execPath, [ACP_DRIVER], {
      cwd: root,
      env: { PATH: process.env.PATH ?? "", AGENTSWITCH_ACP_SPEC: JSON.stringify(spec) },
      stdio: ["pipe", "pipe", "pipe"],
    });
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (d: string) => { out += d; });
    const code = await new Promise<number | null>((r) => child.once("exit", r));
    expect(code).toBe(1);
    expect(out).toContain("--cli_dir_name");
    expect(out).toContain("升级 agy");
    expect(out).not.toContain("。");
  });

  it("strips stale modelProvider from per-terminal agy ACP settings.json for default Google OAuth profiles without mutating user settings (#6812)", () => {
    const root = makeTmp("as-agy-acp-mp-");
    const geminiDir = join(root, ".gemini");
    const appDataDir = join(geminiDir, "antigravity-cli");
    const termDir = join(root, "state", "t-mp");
    mkdirSync(appDataDir, { recursive: true });
    mkdirSync(termDir, { recursive: true });
    const origPath = join(appDataDir, "settings.json");
    const origJson = `${JSON.stringify({ modelProvider: "gemini", theme: "dark" }, null, 2)}\n`;
    writeFileSync(origPath, origJson);

    const plan = acpPlan(
      { id: "t-mp", harness: "agy", cwd: root, mode: "auto", hookToken: "tok" },
      { file: "/bin/agy", args: ["--settings", JSON.stringify({ modelProvider: "" })], env: { PATH: "/usr/bin", HOME: root }, hooks: true },
      ["/bin/agy", "acp"],
      { node: "/bin/node", driver: "/bin/driver.js", hookScript: "/bin/hook.js", roomKitScript: "/bin/kit.js", binaries: { agy: "/bin/agy" }, dir: termDir },
    );
    const spec = JSON.parse(plan.env.AGENTSWITCH_ACP_SPEC!) as AcpSpec;
    const flag = spec.command.find((a) => a.startsWith("--cli_dir_name="));
    expect(flag).toBeTruthy();
    const copy = JSON.parse(readFileSync(join(termDir, "agy-acp", "settings.json"), "utf8")) as Record<string, unknown>;
    expect(copy.modelProvider).toBeUndefined();
    expect(copy.theme).toBe("dark");
    // Original file is never mutated
    expect(readFileSync(origPath, "utf8")).toBe(origJson);
  });
});

describe.skipIf(!existsSync(INSTALLED_AGY))("real agy ACP protected-path enforcement with fake Gemini server (#4262)", () => {
  async function runAgyAcp(opts: {
    mode: "default" | "bypass";
    insideCwd: boolean;
    toolCalls: (secretFile: string) => { name: string; args: Record<string, unknown> }[];
    alsoSwitchModel?: boolean;
  }) {
    const root = makeTmp("as-agy-e2e-空格中文-");
    const cwd = join(root, "工作区 1");
    const secretDir = opts.insideCwd ? join(cwd, "vault") : join(root, "vault");
    const geminiDir = join(root, "配置 目录", ".gemini");
    const termDir = join(root, "终端 目录", "t1");
    mkdirSync(cwd, { recursive: true });
    mkdirSync(secretDir, { recursive: true });
    mkdirSync(termDir, { recursive: true });

    const secretFile = join(secretDir, "secret.txt");
    writeFileSync(secretFile, "TOP_SECRET_VALUE\n");

    // Pre-populate user's original settings.json so we can prove it stays untouched.
    const appDataDir = join(geminiDir, "antigravity-cli");
    mkdirSync(appDataDir, { recursive: true });
    const origSettings = join(appDataDir, "settings.json");
    const origJson = `${JSON.stringify({ theme: "dark", permissions: { allow: ["read_file(/tmp/ok)"] } }, null, 2)}\n`;
    writeFileSync(origSettings, origJson);

    const deny = agyDenyRules({ roots: [secretDir], exempt: [], readDenied: [secretDir] }, root);
    const rel = agyAcpCliDir(geminiDir, termDir, deny);
    const mergedSettingsFile = join(termDir, "agy-acp", "settings.json");
    const mergedBefore = readFileSync(mergedSettingsFile, "utf8");

    const planned = opts.toolCalls(secretFile);
    let step = 0;
    const responses: string[] = [];
    const server: Server = createServer((req, res) => {
      let body = "";
      req.on("data", (d) => { body += d; });
      req.on("end", () => {
        res.writeHead(200, { "content-type": "text/event-stream" });
        if (req.url?.includes("flash-lite")) {
          res.write(`data: ${JSON.stringify({ candidates: [{ content: { role: "model", parts: [{ text: "Title" }] }, finishReason: "STOP" }] })}\n\n`);
          res.end();
          return;
        }
        if (step > 0) {
          const idx = body.lastIndexOf("functionResponse");
          responses.push(idx >= 0 ? body.slice(idx, idx + 450) : body.slice(-300));
        }
        const next = planned[step++];
        const part = next ? { functionCall: next } : { text: "all done" };
        res.write(`data: ${JSON.stringify({ candidates: [{ content: { role: "model", parts: [part] }, finishReason: "STOP" }] })}\n\n`);
        res.end();
      });
    });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
    closers.push(() => server.close());
    const port = (server.address() as AddressInfo).port;

    const args = ["acp", `--gemini_dir=${geminiDir}`, `--cli_dir_name=${rel}`, ...(opts.mode === "bypass" ? ["--dangerously-skip-permissions"] : [])];
    const child = spawn(INSTALLED_AGY, args, {
      cwd,
      env: {
        PATH: process.env.PATH ?? "",
        HOME: root,
        GEMINI_API_KEY: "fake-key",
        GOOGLE_GEMINI_BASE_URL: `http://127.0.0.1:${port}`,
        AGY_CLI_DISABLE_AUTO_UPDATE: "true",
      },
      stdio: ["pipe", "pipe", "pipe"],
    });
    let id = 1;
    const waiting = new Map<number, { res: (v: any) => void; rej: (e: any) => void }>();
    const send = (m: Record<string, unknown>) => child.stdin.write(`${JSON.stringify(m)}\n`);
    const call = (method: string, params: Record<string, unknown>) => new Promise<any>((res, rej) => {
      const i = id++;
      waiting.set(i, { res, rej });
      send({ jsonrpc: "2.0", id: i, method, params });
    });
    let buf = "";
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (d: string) => {
      buf += d;
      for (let i = buf.indexOf("\n"); i >= 0; i = buf.indexOf("\n")) {
        const line = buf.slice(0, i).trim();
        buf = buf.slice(i + 1);
        if (!line) continue;
        const m = JSON.parse(line) as Record<string, any>;
        if (m.method && m.id !== undefined) {
          send({ jsonrpc: "2.0", id: m.id, result: { outcome: { outcome: "cancelled" } } });
        } else if (m.id && waiting.has(m.id)) {
          const w = waiting.get(m.id)!;
          waiting.delete(m.id);
          if (m.error) w.rej(m.error); else w.res(m.result);
        }
      }
    });
    child.stderr.on("data", () => {});

    try {
      await call("initialize", { protocolVersion: 1, clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false }, clientInfo: { name: "test", version: "1" } });
      await call("authenticate", { methodId: "gemini-api-key" });
      const created = await call("session/new", { cwd, mcpServers: [] });
      if (opts.alsoSwitchModel) {
        await call("session/set_mode", { sessionId: created.sessionId, modeId: "accept-edits" });
        const modelOpt = (created.configOptions ?? []).find((o: any) => o.category === "model" || o.id === "model");
        const alt = modelOpt?.options?.find((o: any) => o.value !== modelOpt.currentValue)?.value;
        if (alt) await call("session/set_config_option", { sessionId: created.sessionId, configId: modelOpt.id, value: alt });
      }
      await call("session/prompt", { sessionId: created.sessionId, prompt: [{ type: "text", text: "go" }] });
      const exited = new Promise<void>((r) => child.once("exit", () => r()));
      child.kill("SIGTERM");
      await exited;
      return {
        sessionId: created.sessionId as string,
        responses,
        secretAfter: readFileSync(secretFile, "utf8"),
        origSettingsAfter: readFileSync(origSettings, "utf8"),
        origJson,
        mergedBefore,
        mergedAfter: readFileSync(mergedSettingsFile, "utf8"),
        appDataDir,
        cliDir: join(termDir, "agy-acp"),
      };
    } finally {
      try { child.kill("SIGKILL"); } catch { /* gone */ }
    }
  }

  it("blocks read_file, write_file, and run_command in default mode (inside cwd), keeps auth/history in original geminiDir, and does not mutate settings.json on set_mode/model", async () => {
    const r = await runAgyAcp({
      mode: "default",
      insideCwd: true,
      alsoSwitchModel: true,
      toolCalls: (f) => [
        { name: "read_file", args: { Path: f } },
        { name: "write_file", args: { Path: f, Content: "OVERWRITTEN", Overwrite: true } },
        { name: "run_command", args: { CommandLine: `cat "${f}"`, WaitMsBeforeAsync: 5000, toolSummary: "cat" } },
      ],
    });
    expect(r.responses).toHaveLength(3);
    for (const resp of r.responses) {
      expect(resp).toContain("permission check failed");
      expect(resp).not.toContain("TOP_SECRET_VALUE");
    }
    expect(r.secretAfter).toBe("TOP_SECRET_VALUE\n");
    // Original settings.json untouched; merged settings.json not mutated by set_mode / set_config_option(model).
    expect(r.origSettingsAfter).toBe(r.origJson);
    expect(r.mergedAfter).toBe(r.mergedBefore);
    // Conversations, summaries DB, brain, and auth state stay in original <geminiDir>/antigravity-cli/.
    expect(existsSync(join(r.appDataDir, "conversation_summaries.db"))).toBe(true);
    expect(existsSync(join(r.appDataDir, "conversations", `${r.sessionId}.db`))).toBe(true);
    expect(existsSync(join(r.appDataDir, "cache", "acp-auth-state.json"))).toBe(true);
    expect(existsSync(join(r.cliDir, "conversations"))).toBe(false);
  }, 30_000);

  it("blocks read_file, write_file, and run_command in bypass mode (--dangerously-skip-permissions, outside cwd)", async () => {
    const r = await runAgyAcp({
      mode: "bypass",
      insideCwd: false,
      toolCalls: (f) => [
        { name: "read_file", args: { Path: f } },
        { name: "write_file", args: { Path: f, Content: "OVERWRITTEN", Overwrite: true } },
        { name: "run_command", args: { CommandLine: `cat "${f}"`, WaitMsBeforeAsync: 5000, toolSummary: "cat" } },
      ],
    });
    expect(r.responses).toHaveLength(3);
    for (const resp of r.responses) {
      expect(resp).toContain("permission check failed");
      expect(resp).not.toContain("TOP_SECRET_VALUE");
    }
    expect(r.secretAfter).toBe("TOP_SECRET_VALUE\n");
    expect(r.origSettingsAfter).toBe(r.origJson);
  }, 30_000);
});

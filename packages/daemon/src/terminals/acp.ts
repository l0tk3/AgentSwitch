/** Agents spoken to over the Agent Client Protocol (docs/acp-v0.md): which agents' new terminals run AgentSwitch's ACP
 *  driver (acpDriver.ts) instead of the agent's own screen — a switch per agent, off at first, kept in `acp.json` of
 *  the data folder — what each needs for it (its own `acp` command, or an adapter installed under `<data>/acp/`,
 *  never anywhere of the agent's own), and how a terminal's plan is turned into the driver's.
 *
 *  The switch counts when a terminal is opened; those already open stay as they were. */

import { spawn } from "node:child_process";
import { existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, writeFileSync, renameSync } from "node:fs";
import { basename, dirname, join, relative, resolve } from "node:path";
import { KEYED_PROVIDER, keyedModel, OPENCODE_KEY_VAR } from "./keyedProviders.js";
import type { AcpSpec } from "./acpDriver.js";
import { agyGeminiDir } from "./agy.js";
import { GROK_HOOK_NODE, GROK_HOOK_SCRIPT } from "./grokHooks.js";
import type { LaunchPlan, LaunchRequest, TerminalHarness } from "./host.js";

export const ACP_AGENTS = ["claude-code", "codex", "opencode", "pi", "agy", "grok"] as const;
export type AcpAgentId = (typeof ACP_AGENTS)[number];
const isAcpAgent = (x: string): x is AcpAgentId => (ACP_AGENTS as readonly string[]).includes(x);

/** The adapters: a package of npm's at one version, installed into a folder of its own, and the program it has. */
export const ACP_ADAPTERS: Partial<Record<AcpAgentId, { readonly pkg: string; readonly version: string; readonly bin: string }>> = {
  "claude-code": { pkg: "@zed-industries/claude-agent-acp", version: "0.23.1", bin: "claude-agent-acp" },
  codex: { pkg: "@zed-industries/codex-acp", version: "0.16.0", bin: "codex-acp" },
  pi: { pkg: "pi-acp", version: "0.0.35", bin: "pi-acp" },
};

/** Agents whose terminals over ACP are not finished: the switch cannot be turned on for them. None now: Claude
 *  Code and pi were held back until what holds the protected paths on their own screens — Claude Code's deny rules
 *  and PreToolUse hook, pi's extension — was carried over (`claudeAcpSettings`, the pi case of `acpPlan`;
 *  2026-11-29, review r152). An agent found wanting later is named here. */
export const ACP_UNFINISHED: ReadonlySet<AcpAgentId> = new Set<AcpAgentId>([]);

export type AcpAgentState = { readonly on: boolean; readonly ready: boolean; readonly needs: "install" | "agent" | "later" | null; readonly version: string | null; readonly installing?: true; readonly error?: string };
export type AcpState = { readonly agents: Record<string, AcpAgentState> };

export type AcpOptions = {
  readonly home: string;
  /** Where each agent's own program is (absent: not installed here). */
  readonly binaries: Partial<Record<TerminalHarness, string>>;
  readonly node?: string;
  /** Agents held back as unfinished (tests: none); `ACP_UNFINISHED` otherwise. */
  readonly unfinished?: ReadonlySet<string>;
  /** npm's command line for an install into `dir` (tests); the runtime's own npm otherwise. */
  readonly installer?: (dir: string, spec: string) => { readonly file: string; readonly args: readonly string[] };
  readonly log?: (line: string) => void;
};

export class AcpAgents {
  private on: Record<string, boolean> = {};
  private readonly installing = new Set<AcpAgentId>();
  private readonly errors = new Map<AcpAgentId, string>();
  private readonly node: string;

  constructor(private readonly o: AcpOptions) {
    this.node = o.node ?? process.execPath;
    try {
      const kept = JSON.parse(readFileSync(this.file, "utf8")) as { agents?: Record<string, unknown> };
      for (const [k, v] of Object.entries(kept.agents ?? {})) if (isAcpAgent(k) && v === true) this.on[k] = true;
    } catch { /* none kept: all off */ }
  }

  private get file(): string { return join(this.o.home, "acp.json"); }
  private dirOf(agent: AcpAgentId): string { return join(this.o.home, "acp", agent); }

  /** The adapter's program as node runs it, or null while it is not installed. */
  private adapter(agent: AcpAgentId): { readonly script: string; readonly version: string | null } | null {
    const a = ACP_ADAPTERS[agent];
    if (!a) return null;
    const link = join(this.dirOf(agent), "node_modules", ".bin", a.bin);
    if (!existsSync(link)) return null;
    let version: string | null = null;
    try { version = String((JSON.parse(readFileSync(join(this.dirOf(agent), "node_modules", ...a.pkg.split("/"), "package.json"), "utf8")) as { version?: unknown }).version ?? "") || null; } catch { /* unknown */ }
    try { return { script: realpathSync(link), version }; } catch { return null; }
  }

  private stateOf(agent: AcpAgentId): AcpAgentState {
    const binary = this.o.binaries[agent];
    const needsAdapter = !!ACP_ADAPTERS[agent];
    const adapter = needsAdapter ? this.adapter(agent) : null;
    // Claude Code's and Codex's adapters carry the agent's core themselves; the Claude one is pointed at the Mac's
    // own `claude` all the same (its own is older and goes round a profile's address), so that has to be there too.
    const agentThere = !!binary || agent === "codex";
    const later = (this.o.unfinished ?? ACP_UNFINISHED).has(agent);
    const ready = !later && agentThere && (!needsAdapter || !!adapter);
    const error = this.errors.get(agent);
    return {
      on: this.on[agent] === true && ready, ready,
      needs: ready ? null : later ? "later" : !agentThere ? "agent" : "install",
      version: adapter?.version ?? null,
      ...(this.installing.has(agent) ? { installing: true as const } : {}), ...(error ? { error } : {}),
    };
  }

  state(): AcpState { return { agents: Object.fromEntries(ACP_AGENTS.map((a) => [a, this.stateOf(a)])) }; }

  /** Turned on or off for `agent`'s terminals opened from now on. Throws with a sentence for a screen. */
  set(agent: string, on: boolean): AcpState {
    if (!isAcpAgent(agent)) throw new Error("没有这个 agent。");
    const needs = this.stateOf(agent).needs;
    if (on && needs) throw new Error(needs === "agent" ? "这台机器上没有装这个 agent。" : needs === "later" ? "这个 agent 走 ACP 还没有接完，暂时不能打开。" : "先安装它的 ACP 适配程序。");
    if (on) this.on[agent] = true; else delete this.on[agent];
    mkdirSync(this.o.home, { recursive: true });
    const tmp = `${this.file}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify({ v: 1, agents: this.on }, null, 2), { mode: 0o600 });
    renameSync(tmp, this.file);
    return this.state();
  }

  /** The agent's adapter installed into `<data>/acp/<agent>/` (npm, the one version named here), in the background:
   *  the state says `installing` until it is there or failed (`error`). */
  install(agent: string): AcpState {
    if (!isAcpAgent(agent) || !ACP_ADAPTERS[agent]) throw new Error("这个 agent 不需要安装适配程序。");
    if (this.installing.has(agent)) return this.state();
    const a = ACP_ADAPTERS[agent]!;
    const dir = this.dirOf(agent);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    if (!existsSync(join(dir, "package.json"))) writeFileSync(join(dir, "package.json"), JSON.stringify({ name: `agentswitch-acp-${agent}`, private: true }, null, 2));
    const npm = join(dirname(this.node), "npm");
    // No package's own install scripts: none of the three adapters' packages has one (claude-agent-acp 0.23.1,
    // codex-acp 0.16.0, pi-acp 0.0.35, each with all it depends on, `hasInstallScript` in npm's lock), and each runs
    // installed without them (measured 2026-11-29).
    const cmd = this.o.installer?.(dir, `${a.pkg}@${a.version}`) ?? { file: existsSync(npm) ? npm : "npm", args: ["install", "--prefix", dir, "--ignore-scripts", "--no-audit", "--no-fund", "--omit=dev", "--save-exact", `${a.pkg}@${a.version}`] };
    this.installing.add(agent);
    this.errors.delete(agent);
    let said = "";
    const done = (error: string | null) => {
      if (!this.installing.delete(agent)) return;
      if (error) this.errors.set(agent, error.slice(0, 400)); else this.errors.delete(agent);
      this.o.log?.(`acp: ${a.pkg}@${a.version} ${error ? `not installed: ${error.slice(0, 200)}` : "installed"}`);
    };
    try {
      // npm with the runtime's node first in PATH, a home of its own for its cache, and nothing of the user's npm
      // configuration but the proxy the service itself goes out by.
      const env: Record<string, string> = { PATH: `${dirname(this.node)}:/usr/bin:/bin:/usr/sbin:/sbin`, HOME: process.env.HOME ?? dir, npm_config_cache: join(this.o.home, "acp", ".npm"), npm_config_update_notifier: "false",
        // Not the user's own npm settings (a registry or a script of theirs is none of this install's).
        npm_config_userconfig: join(dir, ".npmrc"), npm_config_globalconfig: join(dir, ".npmrc-global") };
      for (const k of ["HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "all_proxy", "no_proxy"]) if (process.env[k]) env[k] = process.env[k]!;
      const child = spawn(cmd.file, [...cmd.args], { cwd: dir, env, stdio: ["ignore", "ignore", "pipe"] });
      child.stderr!.setEncoding("utf8");
      child.stderr!.on("data", (d: string) => { said = (said + d).slice(-2000); });
      child.on("error", (e) => done(`npm 没有运行起来：${e.message}`));
      child.on("exit", (code) => done(code === 0 && this.adapter(agent) ? null : `安装没有成功（npm 退出 ${code ?? "?"}）：${said.trim().split("\n").filter((l) => /ERR!|error/i.test(l)).slice(-2).join(" ") || said.trim().slice(-200)}`));
    } catch (e) { done(e instanceof Error ? e.message : String(e)); }
    return this.state();
  }

  /** The ACP program of `agent` when its terminals run over ACP now, as a command line; null: they run its own screen. */
  command(agent: TerminalHarness): readonly string[] | null {
    if (!isAcpAgent(agent) || this.on[agent] !== true || !this.stateOf(agent).ready) return null;
    const binary = this.o.binaries[agent];
    if (agent === "agy" || agent === "opencode") return binary ? [binary, "acp"] : null;
    if (agent === "grok") return binary ? [binary, "agent", "--no-leader", "stdio"] : null;
    const adapter = this.adapter(agent);
    return adapter ? [this.node, adapter.script] : null;
  }
}

/** What a hook program prints of a profile's key (`hookClient key`), put into `name` for the agent alone:
 *  `sh -c <this> sh <node> <hook script> <NAME> <program> <its arguments>`. Without a key nothing is started. */
export const ACP_KEYED = 'k="$("$1" "$2" key)" || exit 1; [ -n "$k" ] || { printf "AgentSwitch: missing API key\\n" >&2; exit 1; }; n="$3"; shift 3; export "$n=$k"; exec "$@"';

export type AcpPlanContext = {
  readonly node: string;
  readonly driver: string;
  readonly hookScript: string;
  readonly roomKitScript: string;
  readonly binaries: Partial<Record<TerminalHarness, string>>;
  /** The terminal's own folder (launch.ts `<stateDir>/<id>`), for a file of its own. */
  readonly dir?: string;
  /** Workspace paths to mark trusted in Antigravity's per-terminal ACP settings copy (review #4288). */
  readonly agyTrust?: readonly string[];
};

/** OpenCode's configuration `file` (launch.ts) with its commands, edits and fetches asking — `*` first, what the file
 *  denies after it — written beside it as `opencode-acp.json`; the file itself where it cannot be read. */
export function openCodeAsking(file: string): string {
  let cfg: Record<string, unknown>;
  try { cfg = JSON.parse(readFileSync(file, "utf8")) as Record<string, unknown>; } catch { return file; }
  const had = cfg.permission && typeof cfg.permission === "object" && !Array.isArray(cfg.permission) ? cfg.permission as Record<string, unknown> : {};
  const permission: Record<string, unknown> = { ...had };
  for (const key of ["bash", "edit", "webfetch"]) {
    const rules = had[key];
    if (rules === "deny") continue;
    permission[key] = { "*": "ask", ...(rules && typeof rules === "object" && !Array.isArray(rules) ? Object.fromEntries(Object.entries(rules as Record<string, unknown>).filter(([k]) => k !== "*")) : {}) };
  }
  const out = join(dirname(file), "opencode-acp.json");
  writeFileSync(out, JSON.stringify({ ...cfg, permission }, null, 2), { mode: 0o600 });
  return out;
}

/** Claude Code's settings of a terminal (launch.ts `--settings`) as its session over ACP has them: its permission rules
 *  and its PreToolUse hook — the protected paths' floor — alone, beside it as `settings-acp.json`; null where the file
 *  cannot be read. */
export function claudeAcpSettings(file: string, paid = false): string | null {
  let cfg: Record<string, unknown>;
  try { cfg = JSON.parse(readFileSync(file, "utf8")) as Record<string, unknown>; } catch { return null; }
  const hooks = cfg.hooks && typeof cfg.hooks === "object" ? (cfg.hooks as Record<string, unknown>) : {};
  const out = join(dirname(file), "settings-acp.json");
  writeFileSync(out, JSON.stringify({ ...(cfg.permissions ? { permissions: cfg.permissions } : {}), ...(hooks.PreToolUse ? { hooks: { PreToolUse: hooks.PreToolUse } } : {}),
    // A key over the user's own settings: the key's command, and our `env` over the user's own token and address (launch.ts).
    ...(paid ? { ...(cfg.apiKeyHelper ? { apiKeyHelper: cfg.apiKeyHelper } : {}), ...(cfg.env ? { env: cfg.env } : {}) } : {}) }, null, 2), { mode: 0o600 });
  return out;
}

/** Resolve symlinks on the deepest existing ancestor of `p`, then re-join any non-existent trailing segments. */
function canonicalPath(p: string): string {
  const abs = resolve(p);
  const tail: string[] = [];
  let cur = abs;
  while (!existsSync(cur)) {
    const parent = dirname(cur);
    if (parent === cur) break;
    tail.unshift(basename(cur));
    cur = parent;
  }
  const base = existsSync(cur) ? realpathSync(cur) : cur;
  return tail.length ? join(base, ...tail) : base;
}

/** Pulls `permissions.deny` rules from `launch.ts`'s `--settings <JSON>` argument for Antigravity CLI. */
function agySettingsDeny(args: readonly string[]): readonly string[] {
  const at = args.indexOf("--settings");
  const raw = at >= 0 ? args[at + 1] : undefined;
  if (!raw) return [];
  let parsed: unknown;
  try { parsed = JSON.parse(raw); } catch { return []; }
  const perms = parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>).permissions : undefined;
  const deny = perms && typeof perms === "object" && !Array.isArray(perms) ? (perms as Record<string, unknown>).deny : undefined;
  return Array.isArray(deny) ? deny.filter((x): x is string => typeof x === "string" && x.length > 0) : [];
}

/** Merges the user's `<geminiDir>/antigravity-cli/settings.json` (read-only) with AgentSwitch's protected-path
 *  `permissions.deny` rules (appended after the user's own `deny`, preserving `allow`/`ask`/other keys) and optional
 *  `trustKeys` (`trustedWorkspaces`) into a per-terminal `settings.json` (0600) under `<terminalDir>/agy-acp/`, and
 *  returns the `--cli_dir_name` relative path from `resolve(geminiDir)/antigravity-cli` (kept lexical to match Go's
 *  `filepath.Join`, review #4291) to the canonical `<terminalDir>/agy-acp`. Fails closed if the user's file exists
 *  (including a dangling symlink) but cannot be read or is malformed (lead #4262, review #4288). */
/** Read-only check whether `<geminiDir>/antigravity-cli/settings.json` sets a non-empty `modelProvider` (e.g.
 *  `"gemini"`), which would otherwise break a default Google-OAuth `agy acp` session when `GEMINI_API_KEY` is unset (#6812). */
function agyHasModelProvider(geminiDir: string): boolean {
  if (!geminiDir) return false;
  try {
    const raw = readFileSync(join(resolve(geminiDir), "antigravity-cli", "settings.json"), "utf8");
    const parsed = JSON.parse(raw) as unknown;
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return false;
    const mp = (parsed as Record<string, unknown>).modelProvider;
    return typeof mp === "string" && mp.trim().length > 0;
  } catch {
    return false;
  }
}

export function agyAcpCliDir(
  geminiDir: string,
  terminalDir: string,
  deny: readonly string[],
  trustKeys: readonly string[] = [],
  manual = false,
  clearModelProvider = false,
): string {
  if (!geminiDir) throw new Error("无法确定 agy 的数据目录，为保护敏感路径已拒绝启动 ACP");
  const appDataDir = join(resolve(geminiDir), "antigravity-cli");
  const origFile = join(appDataDir, "settings.json");
  let base: Record<string, unknown> = {};
  let origExists = false;
  try {
    lstatSync(origFile);
    origExists = true;
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (code !== "ENOENT" && code !== "ENOTDIR") {
      throw new Error(`无法读取 ${origFile}（${code ?? (err instanceof Error ? err.message : String(err))}），为避免丢失权限规则已拒绝启动 agy ACP`);
    }
  }
  if (origExists) {
    let raw: string;
    try {
      raw = readFileSync(origFile, "utf8");
    } catch (err) {
      const code = (err as NodeJS.ErrnoException).code;
      throw new Error(`无法读取 ${origFile}（${code ?? (err instanceof Error ? err.message : String(err))}），为避免丢失权限规则已拒绝启动 agy ACP`);
    }
    let parsed: unknown;
    try { parsed = JSON.parse(raw); } catch {
      throw new Error(`无法解析 ${origFile}，为避免丢失权限规则已拒绝启动 agy ACP`);
    }
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      throw new Error(`${origFile} 格式无效，为避免丢失权限规则已拒绝启动 agy ACP`);
    }
    base = parsed as Record<string, unknown>;
  }
  let userPerms: Record<string, unknown> = {};
  if (base.permissions !== undefined) {
    if (!base.permissions || typeof base.permissions !== "object" || Array.isArray(base.permissions)) {
      throw new Error(`${origFile} 中的 permissions 字段格式无效，已拒绝启动 agy ACP`);
    }
    userPerms = base.permissions as Record<string, unknown>;
  }
  for (const key of ["allow", "deny", "ask"] as const) {
    const list = userPerms[key];
    if (list !== undefined && (!Array.isArray(list) || list.some((x) => typeof x !== "string"))) {
      throw new Error(`${origFile} 中的 permissions.${key} 格式无效，已拒绝启动 agy ACP`);
    }
  }
  const userDeny = (userPerms.deny as string[] | undefined) ?? [];
  const mergedDeny = [...userDeny];
  const seen = new Set(userDeny);
  for (const rule of deny) {
    if (!seen.has(rule)) { seen.add(rule); mergedDeny.push(rule); }
  }
  const merged: Record<string, unknown> = {
    ...base,
    ...(manual ? { agentMode: "", toolPermission: "request-review" } : {}),
    ...(mergedDeny.length || base.permissions !== undefined ? { permissions: { ...userPerms, ...(mergedDeny.length ? { deny: mergedDeny } : {}) } } : {}),
  };
  if (clearModelProvider) delete merged.modelProvider;
  if (trustKeys.length) {
    const had = base.trustedWorkspaces;
    if (had === undefined || Array.isArray(had)) {
      const list: unknown[] = [...(had ?? [])];
      for (const k of trustKeys) if (!list.includes(k)) list.push(k);
      merged.trustedWorkspaces = list;
    }
  }
  const cliDir = join(terminalDir, "agy-acp");
  mkdirSync(cliDir, { recursive: true, mode: 0o700 });
  writeFileSync(join(cliDir, "settings.json"), `${JSON.stringify(merged, null, 2)}\n`, { mode: 0o600 });
  // Keep the starting `appDataDir` lexical (`resolve`, not `realpathSync`) because Go's `filepath.Join` cleans
  // `--gemini_dir` + "antigravity-cli" + `--cli_dir_name` lexically before touching the filesystem (review #4291).
  const rel = relative(appDataDir, canonicalPath(cliDir));
  if (!rel) throw new Error("agy ACP 终端配置目录不能与原配置目录相同");
  return rel;
}

/** A word for sh, in single quotes. */
const shWord = (s: string): string => `'${s.replace(/'/g, "'\\''")}'`;

/** Per-terminal Grok ACP plugin (`--plugin-dir`): carries ONLY `PreToolUse` calling AgentSwitch's hook client so
 *  protected paths are enforced in every mode (including `--always-approve`) and `manual` mode can request approval
 *  without touching `~/.grok/hooks/agentswitch.json` or `config.toml`. Cleaned up when the terminal's state dir goes. */
export function grokAcpPluginDir(terminalDir: string, node: string, hookScript: string): string {
  const pluginDir = join(resolve(terminalDir), "grok-acp-plugin");
  const hooksDir = join(pluginDir, "hooks");
  mkdirSync(hooksDir, { recursive: true, mode: 0o700 });
  writeFileSync(join(pluginDir, "plugin.json"), `${JSON.stringify({ name: "agentswitch-guard", version: "1.0.0" }, null, 2)}\n`, { mode: 0o600 });
  const hook = {
    hooks: {
      PreToolUse: [
        {
          hooks: [
            {
              type: "command",
              command: `${shWord(node)} ${shWord(hookScript)}`,
              timeout: 15,
            },
          ],
        },
      ],
    },
  };
  writeFileSync(join(hooksDir, "hooks.json"), `${JSON.stringify(hook, null, 2)}\n`, { mode: 0o600 });
  return pluginDir;
}

/** Parses `GROK_CONFIG` JSON object safely (non-object/malformed falls back to `{}`). */
function parseGrokConfig(raw: string | undefined): Record<string, unknown> {
  if (!raw) return {};
  try {
    const parsed: unknown = JSON.parse(raw);
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? { ...(parsed as Record<string, unknown>) } : {};
  } catch {
    return {};
  }
}

/** The `key=value` of each `-c` of a Codex command line. */
const configValues = (args: readonly string[]): string[] => args.flatMap((a, i) => (a === "-c" && typeof args[i + 1] === "string" ? [args[i + 1]!] : []));

/** A terminal's plan (launch.ts) as the ACP driver's: the same environment — the profile's folder, its proxy or the
 *  model gateway and its certificate, the terminal's three variables — the driver as the program, and what the
 *  driver is to start and set, per agent. */
export function acpPlan(req: LaunchRequest, plan: LaunchPlan, command: readonly string[], ctx: AcpPlanContext): LaunchPlan {
  const env: Record<string, string> = { ...plan.env };
  const agentEnv: Record<string, string> = {};
  let cmd = [...command];
  let auth: string | undefined;
  let mode: string | undefined;
  const quirks: { errorText?: string; emptyIsError?: boolean; optionalEffort?: boolean } = {};
  let kitEnv = true;
  let sessionExtra: Record<string, unknown> | undefined;
  const keyed = (name: string) => { if (req.api) cmd = ["/bin/sh", "-c", ACP_KEYED, "sh", ctx.node, ctx.hookScript, name, ...cmd]; };

  switch (req.harness) {
    case "agy": {
      // Its own folder where the terminal names one (`--gemini_dir`, AgentSwitch's AGENTSWITCH_AGY_HOME): the same store.
      let geminiDirArg: string | null = null;
      for (const a of plan.args) {
        if (a.startsWith("--gemini_dir=")) geminiDirArg = a.slice("--gemini_dir=".length);
      }
      // Protected paths & per-terminal trust over ACP (user #4189, lead #4262, review #4288): `agy acp` has no
      // `--settings`, never calls client fs/terminal RPCs, and skips `session/request_permission` for in-cwd reads and
      // in bypass mode. Pointing `--cli_dir_name` at a per-terminal folder under `ctx.dir` merges user `settings.json`
      // (read-only) with our `permissions.deny` and `trustedWorkspaces` (0600, removed when the terminal ends) while
      // keeping auth, conversations, brain, and MCP in `<geminiDir>`. Canonicalizing `--gemini_dir` guarantees Go's
      // lexical `filepath.Join(geminiDir, "antigravity-cli", cliDirName)` matches even across symlinks of different depth.
      const deny = agySettingsDeny(plan.args);
      const trustKeys = ctx.agyTrust ?? [];
      const absGeminiArg = geminiDirArg ? resolve(geminiDirArg) : null;
      if (absGeminiArg) cmd.push(`--gemini_dir=${absGeminiArg}`);
      const geminiDir = absGeminiArg ?? resolve(agyGeminiDir(env));
      const needsClearProvider = !req.api && agyHasModelProvider(geminiDir);
      if (deny.length || trustKeys.length || (req.mode === "manual" && ctx.dir) || (needsClearProvider && ctx.dir)) {
        if (!ctx.dir) throw new Error("agy ACP 需要终端专属目录来写入受保护路径规则");
        cmd.push(`--cli_dir_name=${agyAcpCliDir(geminiDir, ctx.dir, deny, trustKeys, req.mode === "manual", !req.api)}`);
      }
      // Its modes over ACP are default / accept-edits / plan (1.5.18): its own `auto` is refused there ("needs the OS
      // terminal sandbox"), so auto is accept-edits — edits without asking, a command still asks; manual sets default
      // explicitly so a user's settings.json cannot auto-approve; bypass is no mode but its flag (#5070).
      if (req.mode === "bypass") cmd.push("--dangerously-skip-permissions");
      else mode = req.mode === "auto" ? "accept-edits" : "default";
      // Its sign-in over ACP is by name: a key profile's key is in its environment (as its own screen is started).
      if (req.api) { auth = "gemini-api-key"; keyed("GEMINI_API_KEY"); }
      // An error of the model's API is said as an answer that ends well.
      quirks.errorText = "^\\s*⚠\\s*agent executor error";
      // Its MCP servers are kept with the conversation, their `env` too: the Chat Room's server is given none, and has
      // the terminal's variables from agy's own environment, which it inherits (seen: the token was in the
      // conversation's file when given, not when inherited).
      kitEnv = false;
      break;
    }
    case "opencode":
      // Over ACP it asks nothing unless its configuration says so (2.3.2, measured: in manual a command ran with no
      // request at all). In manual its commands, edits and fetches ask — in a configuration of this terminal's beside
      // the one launch.ts wrote, `*` first and the protected paths' own deny patterns after it, as OpenCode lets the
      // last matching pattern decide (an `ask` of its own, without them, was seen to lift the deny).
      keyed(OPENCODE_KEY_VAR);
      if (req.mode === "manual" && plan.env.OPENCODE_CONFIG) env.OPENCODE_CONFIG = openCodeAsking(plan.env.OPENCODE_CONFIG);
      break;
    case "claude-code":
      // The adapter's own Claude Code is older and goes round a profile's address under a proxy: the Mac's own is used.
      if (ctx.binaries["claude-code"]) agentEnv.CLAUDE_CODE_EXECUTABLE = ctx.binaries["claude-code"]!;
      if (req.api?.baseUrl) agentEnv.ANTHROPIC_BASE_URL = req.api.baseUrl;
      keyed("ANTHROPIC_API_KEY");
      mode = req.mode === "bypass" ? "bypassPermissions" : req.mode === "auto" ? "acceptEdits" : "default";
      {
        // The protected paths as on its own screen: its deny rules and the PreToolUse hook the service answers, in
        // settings of this terminal's that the adapter hands to Claude Code (`_meta.claudeCode.options` is laid over
        // the SDK's options, `extraArgs` its flags: `--settings <file>`; claude-agent-acp 0.23.1). Not its other
        // hooks: the driver says the turns, and asks for permissions itself.
        const at = plan.args.indexOf("--settings");
        const file = at >= 0 ? plan.args[at + 1] : undefined;
        const own = file ? claudeAcpSettings(file, Boolean(req.api && !req.isolated)) : null;
        // Without them the user's own token would go to the key's address (docs/profiles-v0.md §3.6.4): not started.
        if (!own && req.api && !req.isolated) throw new Error("这个终端的设置写不出来，没有启动。");
        const options: Record<string, unknown> = { ...(own ? { extraArgs: { settings: own } } : {}) };
        // An isolated profile reads only the user's settings, as its terminal does (`--setting-sources user`).
        if (plan.args.includes("--setting-sources")) options.settingSources = ["user"];
        if (Object.keys(options).length) sessionExtra = { _meta: { claudeCode: { options } } };
      }
      break;
    case "codex":
      // What the terminal's own Codex is given as `-c` settings — a key profile's provider and its key's command, the
      // permission profile with the protected paths — goes to the adapter the same way.
      // (Not what is its screen's alone, its hooks, nor its MCP servers: the session is given those of its own.)
      cmd.push(...configValues(plan.args).filter((v) => !/^(?:notify|tui\.|hooks\.|mcp_servers\.)/.test(v)).flatMap((v) => ["-c", v]));
      mode = req.mode === "bypass" ? "full-access" : req.mode === "auto" ? "auto" : "read-only";
      break;
    case "pi": {
      // pi itself says an API's error as a turn that ends well with nothing said.
      quirks.emptyIsError = true;
      // Our extension, as on its own screen (`--extension`): the protected paths' check before each tool, the Chat
      // Room's tools. The adapter starts pi by one program's name and no arguments of ours (`PI_ACP_PI_COMMAND`,
      // pi-acp 0.0.35): a two-line program of this terminal's that starts pi with it.
      const at = plan.args.indexOf("--extension");
      const extension = at >= 0 ? plan.args[at + 1] : undefined;
      const pi = ctx.binaries.pi;
      if (extension && pi && ctx.dir) {
        const file = join(ctx.dir, "pi-acp-pi");
        writeFileSync(file, `#!/bin/sh\nexec ${shWord(pi)} --extension ${shWord(extension)} "$@"\n`, { mode: 0o700 });
        agentEnv.PI_ACP_PI_COMMAND = file;
        // The extension then leaves the session, the turns, the writing and the room's messages to the driver.
        agentEnv.AGENTSWITCH_PI_ACP = "1";
      }
      break;
    }
    case "grok": {
      // Grok ACP (`grok agent --no-leader stdio`): `--plugin-dir` (before `stdio`) enforces protected paths in every
      // mode and manual-mode asks per terminal without mutating `~/.grok/hooks/agentswitch.json` or `config.toml`.
      if (!ctx.dir) throw new Error("grok ACP 需要终端专属目录来写入受保护路径规则");
      const pluginDir = grokAcpPluginDir(ctx.dir, ctx.node, ctx.hookScript);
      const extra = ["--plugin-dir", pluginDir, ...(req.mode === "bypass" ? ["--always-approve"] : [])];
      const stdioAt = cmd.lastIndexOf("stdio");
      if (stdioAt >= 0) cmd.splice(stdioAt, 0, ...extra);
      else cmd.push(...extra);
      // Silence `~/.grok/hooks/agentswitch.json` inside ACP terminals so TUI hooks never collide with `acpDriver`.
      delete env[GROK_HOOK_NODE];
      delete env[GROK_HOOK_SCRIPT];
      // Explicitly override `always_approve = true` from user `config.toml` or env outside bypass; in bypass clear any
      // stale `always_approve = false` from env so `--always-approve` takes effect cleanly.
      const grokCfg = parseGrokConfig(env.GROK_CONFIG);
      if (req.mode !== "bypass") {
        grokCfg.always_approve = false;
        env.GROK_CONFIG = JSON.stringify(grokCfg);
      } else if ("always_approve" in grokCfg) {
        delete grokCfg.always_approve;
        if (Object.keys(grokCfg).length) env.GROK_CONFIG = JSON.stringify(grokCfg);
        else delete env.GROK_CONFIG;
      }
      // Keep the hook token out of Grok's session store: the Chat Room MCP server inherits the terminal env directly.
      kitEnv = false;
      // Non-reasoning/custom Grok models omit `reasoning_effort` from ACP `configOptions`, while reasoning models
      // already receive `GROK_CONFIG.models.default_reasoning_effort` on startup (#8431).
      quirks.optionalEffort = true;
      break;
    }
    default: break;
  }

  // OpenCode and pi under a key: the model of the provider launch.ts gave them (keyedProviders.ts).
  const model = req.api && (req.harness === "opencode" || req.harness === "pi") ? `${KEYED_PROVIDER}/${keyedModel(req.api, req.model)}`
    : req.harness === "grok" && req.api ? keyedModel(req.api, req.model)
    : req.model ?? (req.harness === "agy" ? req.api?.model : undefined);
  const effort = req.harness === "grok" && req.api ? undefined : req.effort;
  const kit = { name: "chatroom", command: ctx.node, args: [ctx.roomKitScript], env: kitEnv ? ["AGENTSWITCH_TERMINAL_ID", "AGENTSWITCH_TERMINAL_URL", "AGENTSWITCH_TERMINAL_HOOK_TOKEN"].map((name) => ({ name, value: env[name] ?? "" })) : [] };
  const spec: AcpSpec = {
    command: cmd,
    ...(Object.keys(agentEnv).length ? { env: agentEnv } : {}),
    ...(auth ? { auth } : {}),
    ...(req.resume && !req.fork ? { resume: req.resume } : {}),
    ...(mode ? { mode } : {}),
    // agy has its model from here alone: a key profile's own when none is named, as on its own screen (launch.ts).
    ...(model ? { model } : {}),
    ...(effort ? { effort } : {}),
    mcp: [kit],
    ...(sessionExtra ? { sessionExtra } : {}),
    ...(Object.keys(quirks).length ? { quirks } : {}),
  };
  env.AGENTSWITCH_ACP_SPEC = JSON.stringify(spec);
  return { file: ctx.node, args: [ctx.driver], env, hooks: true, acp: true, ...(plan.browser ? { browser: plan.browser } : {}) };
}

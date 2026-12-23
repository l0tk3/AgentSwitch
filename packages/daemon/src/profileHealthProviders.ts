import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { ExitPool } from "./browser/exits.js";
import { probeRateLimits } from "./quota/claudeProbe.js";
import { codexQuota } from "./quota/codex.js";
import { RateLimitCache, type Window } from "./quota/windows.js";
import { AGY_HOME_VAR } from "./sessions/agy.js";
import { proxyEnv } from "./terminals/launch.js";
import { CODEX_FILE_STORE } from "./terminals/signIn.js";
import type { ProfileAgent, ProfileStore } from "./profiles/store.js";
import type { ProfileHealth } from "./profiles/health.js";

/** Parses `agy usage --json` output into normalized quota windows (shorter window first per group). Returns null when
 *  the JSON is unrecognized or reports a non-SUCCESS status. */
export function parseAgyUsageWindows(stdout: string): Window[] | null {
  let raw: { status?: unknown; command?: { data?: { groups?: unknown } } };
  try { raw = JSON.parse(stdout) as typeof raw; } catch { return null; }
  if (raw.status !== "SUCCESS") return null;
  const groups = raw.command?.data?.groups;
  if (!Array.isArray(groups)) return null;
  const out: Window[] = [];
  for (const g of groups) {
    if (!g || typeof g !== "object") continue;
    const group = g as { name?: unknown; buckets?: unknown };
    const groupName = typeof group.name === "string" ? group.name.trim() : "";
    const isPrimary = groups.length <= 1 || /^gemini\b/i.test(groupName);
    const suffix = isPrimary ? "" : /claude|gpt|3p/i.test(groupName) ? " 3P" : groupName ? ` ${groupName.slice(0, 16)}` : "";
    if (!Array.isArray(group.buckets)) continue;
    const picked: { order: number; win: Window }[] = [];
    for (const b of group.buckets) {
      if (!b || typeof b !== "object") continue;
      const bucket = b as { id?: unknown; window?: unknown; remaining_fraction?: unknown; reset_time?: unknown };
      if (typeof bucket.remaining_fraction !== "number" || !Number.isFinite(bucket.remaining_fraction)) continue;
      const w = typeof bucket.window === "string" ? bucket.window.trim().toLowerCase() : "";
      const base = w === "weekly" ? "7d" : w === "5h" ? "5h" : (w || (typeof bucket.id === "string" ? bucket.id : "?"));
      const usedPercent = Math.max(0, Math.min(100, Math.round((1 - bucket.remaining_fraction) * 100)));
      const resetMs = typeof bucket.reset_time === "string" && bucket.reset_time ? Date.parse(bucket.reset_time) : NaN;
      const resetsAt = Number.isFinite(resetMs) ? Math.floor(resetMs / 1000) : null;
      const order = base === "5h" ? 0 : base === "7d" ? 1 : 2;
      picked.push({ order, win: { label: `${base}${suffix}`, usedPercent, resetsAt } });
    }
    picked.sort((a, b) => a.order - b.order);
    for (const item of picked) out.push(item.win);
  }
  return out;
}

export function subscriptionHealth(store: ProfileStore, exits: ExitPool, binaries: Partial<Record<string, string>>) {
  return async (agent: ProfileAgent, id: string, signal: AbortSignal): Promise<Omit<ProfileHealth, "checkedAt">> => {
    const binary = binaries[agent];
    if (!binary || !["claude-code", "codex", "agy"].includes(agent)) return { status: "unknown", message: "此 agent 尚不支持订阅检查，或 CLI 未安装。", windows: [] };
    const env: NodeJS.ProcessEnv = { ...process.env };
    for (const key of Object.keys(env)) if (/^(CLAUDE|ANTHROPIC_|CODEX_|OPENAI_API_KEY|GEMINI_API_KEY|GOOGLE_GEMINI_BASE_URL)/.test(key)) env[key] = undefined;
    const home = store.homeOf(agent, id);
    if (agent === "claude-code") env.CLAUDE_CONFIG_DIR = home ?? undefined;
    else if (agent === "codex") env.CODEX_HOME = home ?? undefined;
    else if (agent === "agy") env.AGY_CLI_DISABLE_AUTO_UPDATE = "true";
    const proxy = store.proxyOf(agent, id);
    if (proxy) Object.assign(env, proxyEnv(ExitPool.url(await exits.address(`${agent}.${id}`, proxy))));
    let windows: Window[];
    if (agent === "claude-code") {
      let stdout = "";
      try { stdout = (await promisify(execFile)(binary, ["auth", "status"], { env, signal, timeout: 6000, maxBuffer: 65536 })).stdout; }
      catch (err) { stdout = String((err as { stdout?: string }).stdout ?? ""); }
      const auth = JSON.parse(stdout) as { loggedIn?: boolean; authMethod?: string };
      if (auth.loggedIn === false) return { status: "unhealthy", message: "尚未登录，请在这个 Profile 的终端中登录。", windows: [] };
      if (auth.loggedIn !== true) return { status: "unknown", message: "CLI 没有返回可识别的登录状态。", windows: [] };
      if (auth.authMethod && auth.authMethod !== "claude.ai") return { status: "unknown", message: "CLI 当前未使用 Claude 订阅登录，无法读取订阅用量。", windows: [] };
      const cache = new RateLimitCache();
      for (const info of await probeRateLimits(undefined, binary, signal, env)) cache.record(info);
      windows = cache.list();
    } else if (agent === "agy") {
      const agyArgs = [...(env[AGY_HOME_VAR]?.trim() ? [`--gemini_dir=${env[AGY_HOME_VAR]!.trim()}`] : []), "usage", "--json"];
      let stdout = "";
      try { stdout = (await promisify(execFile)(binary, agyArgs, { env, signal, timeout: 20000, maxBuffer: 262144 })).stdout; }
      catch (err) {
        if (signal.aborted) throw err;
        return { status: "unhealthy", message: "无法读取 Antigravity 订阅用量，请检查登录和代理。", windows: [] };
      }
      const parsed = parseAgyUsageWindows(stdout);
      if (!parsed) return { status: "unhealthy", message: "无法读取 Antigravity 订阅用量，请检查登录和代理。", windows: [] };
      windows = parsed;
    } else {
      const reading = await codexQuota({ binary, env, preserveProxy: true, timeoutMs: 20000, ...(home ? { args: CODEX_FILE_STORE } : {}) }).read(true, signal);
      if (reading.error) return { status: "unhealthy", message: "无法读取 Codex 订阅用量，请检查登录和代理。", windows: [] };
      windows = (reading.detail.windows as Window[] | undefined) ?? [];
    }
    if (!windows.length) return { status: "unknown", message: "未取得用量窗口，暂不能确认订阅健康。", windows: [] };
    const exhausted = windows.some((w) => w.usedPercent >= 100);
    return { status: exhausted ? "warning" : "healthy", message: exhausted ? "已连接，至少一个用量窗口已耗尽。" : "已连接，订阅用量读取成功。", windows };
  };
}

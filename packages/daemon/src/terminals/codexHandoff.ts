/** Per-session Codex -> ChatGPT read-only handoff (#7204, #7228).
 *
 *  AgentSwitch launches Codex terminals with transient `-c default_permissions="agentswitch"` and
 *  `-c permissions.agentswitch={...}`. Codex persists the chosen profile name per thread, so external apps
 *  (ChatGPT / Codex Desktop) fail with `Could not load saved permission profile 'agentswitch'` unless the user's
 *  config defines it.
 *
 *  Instead of mutating global `~/.codex/config.toml` (#7102), this helper converts ONLY the single thread the user
 *  explicitly chose to hand off:
 *  1. Spawns a clean `codex app-server` (zero `-c` AS flags, zero room tools, refuses every server-initiated request).
 *  2. Probes plain `thread/resume({ threadId, excludeTurns: true })`:
 *     - If it already succeeds (normal external thread or user-defined profile), unsubscribes, exits cleanly, and
 *       returns `already_compatible` without touching permissions.
 *     - If it fails with missing `agentswitch` profile, verifies `:read-only` is allowed via paginated
 *       `permissionProfile/list({ cwd })`, sends ONE `thread/resume({ threadId, permissions: ":read-only",
 *       approvalPolicy: "on-request", excludeTurns: true })` (never `sandbox`, `turn/start`, or `thread/fork`),
 *       verifies the resulting thread/profile/sandbox/approvalPolicy, unsubscribes, and waits for clean process exit.
 *  3. Spawns a SECOND fresh clean `codex app-server` (zero overrides) to verify plain `thread/resume` succeeds with
 *     `:read-only` + `readOnly` + `on-request`, unsubscribes, and waits for clean exit so zero writer lock remains
 *     before Mac opens `codex://threads/<id>`. */

import { spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync } from "node:fs";
import { createInterface } from "node:readline";
import { setTimeout as delay } from "node:timers/promises";

type Json = Record<string, unknown>;

const DEFAULT_RPC_TIMEOUT_MS = 12_000;
const DEFAULT_SHUTDOWN_TIMEOUT_MS = 3_000;
const MAX_PROFILE_LIST_PAGES = 20;

const MISSING_AGENTSWITCH_RE = /Could not load saved permission profile ['"`]?agentswitch['"`]?/i;
const BUSY_LOCK_RE = /active writer|already.*open|writer[- ]?lock|lock(?:ed)?/i;

export type CodexHandoffErrorCode =
  | "codex_handoff_busy"
  | "codex_handoff_missing_cwd"
  | "codex_handoff_policy_denied"
  | "codex_handoff_unsupported"
  | "codex_handoff_verify_failed"
  | "codex_handoff_failed";

export class CodexHandoffError extends Error {
  constructor(
    readonly status: 400 | 403 | 409 | 502,
    readonly code: CodexHandoffErrorCode,
    message: string,
    /** True when Phase 1 (`thread/resume` to `:read-only`) had already been attempted/applied before a later step failed. */
    readonly permissionChanged: boolean,
  ) {
    super(message);
    this.name = "CodexHandoffError";
  }
}

export type CodexHandoffResult = {
  readonly ok: true;
  readonly threadId: string;
  readonly status: "converted" | "already_compatible";
  readonly permissionChanged: boolean;
  readonly profile?: ":read-only";
  readonly approvalPolicy?: "on-request";
};

export type CodexHandoffOptions = {
  readonly binary: string;
  /** Optional separate binary for Phase 2 clean verification (defaults to `binary`). */
  readonly verifyBinary?: string;
  readonly threadId: string;
  readonly cwd: string;
  /** Clean base environment (defaults to `process.env`). Never injects AgentSwitch hook/permission flags. */
  readonly env?: NodeJS.ProcessEnv;
  readonly rpcTimeoutMs?: number;
  readonly shutdownTimeoutMs?: number;
};

type RpcFn = (method: string, params?: Json) => Promise<Json>;

const isRecord = (v: unknown): v is Json => Boolean(v && typeof v === "object" && !Array.isArray(v));

function withTimeout<T>(promise: Promise<T>, ms: number, label: string): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<never>((_resolve, reject) => {
    timer = setTimeout(() => reject(new Error(`Codex app-server timed out during ${label}`)), ms);
    timer.unref?.();
  });
  return Promise.race([promise, timeout]).finally(() => {
    if (timer !== undefined) clearTimeout(timer);
  });
}

/** Spawns a disposable clean `codex app-server` (zero `-c` flags), rejects every server-initiated RPC request,
 *  and requires graceful shutdown on stdin EOF so writer locks are fully released before returning. */
async function runCleanAppServer<T>(
  opts: {
    readonly binary: string;
    readonly cwd: string;
    readonly env: NodeJS.ProcessEnv;
    readonly rpcTimeoutMs: number;
    readonly shutdownTimeoutMs: number;
  },
  fn: (rpc: RpcFn) => Promise<T>,
): Promise<T> {
  const child = spawn(opts.binary, ["app-server"], {
    cwd: opts.cwd,
    env: opts.env,
    stdio: ["pipe", "pipe", "pipe"],
  });
  const closed = once(child, "close");
  const pending = new Map<number, { resolve: (v: Json) => void; reject: (e: Error) => void }>();
  let stderr = "";
  let exited = false;
  let spawnErr: Error | null = null;

  child.stderr.on("data", (chunk: Buffer) => {
    stderr = (stderr + chunk.toString("utf8")).slice(-2_000);
  });
  child.stdin.on("error", () => { /* handled by exit/pending rejection */ });
  child.on("error", (err: Error) => {
    spawnErr = err;
    for (const p of pending.values()) p.reject(err);
    pending.clear();
  });

  const writeMsg = (payload: Json): void => {
    if (exited || child.stdin.destroyed || !child.stdin.writable) return;
    child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", ...payload })}\n`);
  };

  let serial = 0;
  const rl = createInterface({ input: child.stdout });
  rl.on("line", (line) => {
    let msg: unknown;
    try { msg = JSON.parse(line); } catch { return; }
    if (!isRecord(msg)) return;
    if (typeof msg.method === "string") {
      // Strictly reject any server-initiated tool/approval/config request during handoff (#7228 §5).
      if (msg.id !== undefined && msg.id !== null) {
        writeMsg({ id: msg.id, error: { code: -32601, message: "unexpected server request during handoff" } });
      }
      return;
    }
    if (typeof msg.id !== "number") return;
    const waiter = pending.get(msg.id);
    if (!waiter) return;
    pending.delete(msg.id);
    if (isRecord(msg.error)) {
      const m = typeof msg.error.message === "string" && msg.error.message.trim()
        ? msg.error.message.trim()
        : JSON.stringify(msg.error);
      waiter.reject(new Error(m));
      return;
    }
    waiter.resolve(isRecord(msg.result) ? msg.result : {});
  });

  child.on("close", (code, signal) => {
    exited = true;
    const suffix = stderr.trim() ? `: ${stderr.trim().slice(-240)}` : "";
    const reason = spawnErr ?? new Error(`codex app-server exited unexpectedly (code=${code ?? "null"}, signal=${signal ?? "null"})${suffix}`);
    for (const p of pending.values()) p.reject(reason);
    pending.clear();
  });

  const rpc: RpcFn = (method, params = {}) => {
    if (spawnErr) return Promise.reject(spawnErr);
    if (exited) return Promise.reject(new Error(`codex app-server already exited before ${method}`));
    return withTimeout(
      new Promise<Json>((resolve, reject) => {
        const id = ++serial;
        pending.set(id, { resolve, reject });
        writeMsg({ id, method, params });
      }),
      opts.rpcTimeoutMs,
      method,
    );
  };

  let result: T | undefined;
  let bodyError: unknown = null;
  let hasBodyError = false;

  try {
    await rpc("initialize", {
      clientInfo: { name: "agentswitch-handoff", version: "1" },
      capabilities: { experimentalApi: true },
    });
    writeMsg({ method: "initialized" });
    result = await fn(rpc);
  } catch (err) {
    hasBodyError = true;
    bodyError = err;
  } finally {
    rl.close();
    try { child.stdin.end(); } catch { /* ignore */ }
    if (!exited && !spawnErr) {
      const clean = await Promise.race([
        closed.then(() => true),
        delay(opts.shutdownTimeoutMs, false, { ref: false }),
      ]);
      if (!clean) {
        try { child.kill("SIGKILL"); } catch { /* ignore */ }
        await Promise.race([closed, delay(1_000, undefined, { ref: false })]);
        if (!hasBodyError) {
          hasBodyError = true;
          bodyError = new Error("codex app-server did not exit cleanly after handoff");
        }
      }
    }
  }

  if (hasBodyError) throw bodyError;
  return result as T;
}

async function unsubscribeThread(rpc: RpcFn, threadId: string): Promise<void> {
  const reply = await rpc("thread/unsubscribe", { threadId });
  if (reply.status !== "unsubscribed") {
    throw new Error(`thread/unsubscribe returned unexpected status: ${String(reply.status ?? "unknown")}`);
  }
}

function assertReadOnlyResume(reply: Json, threadId: string): void {
  const thread = isRecord(reply.thread) ? reply.thread : null;
  const activeProfile = isRecord(reply.activePermissionProfile) ? reply.activePermissionProfile : null;
  const sandbox = isRecord(reply.sandbox) ? reply.sandbox : null;
  if (thread?.id !== threadId) {
    throw new Error(`thread/resume returned mismatched thread id (${String(thread?.id ?? "missing")})`);
  }
  if (activeProfile?.id !== ":read-only") {
    throw new Error(`activePermissionProfile was ${String(activeProfile?.id ?? "missing")}, expected :read-only`);
  }
  if (sandbox?.type !== "readOnly") {
    throw new Error(`sandbox.type was ${String(sandbox?.type ?? "missing")}, expected readOnly`);
  }
  if (reply.approvalPolicy !== "on-request") {
    throw new Error(`approvalPolicy was ${String(reply.approvalPolicy ?? "missing")}, expected on-request`);
  }
}

async function isReadOnlyProfileAllowed(rpc: RpcFn, cwd: string): Promise<boolean> {
  let cursor: string | undefined;
  const seenCursors = new Set<string>();
  for (let page = 0; page < MAX_PROFILE_LIST_PAGES; page++) {
    const res = await rpc("permissionProfile/list", cursor ? { cwd, cursor } : { cwd });
    const data = Array.isArray(res.data) ? res.data : [];
    for (const entry of data) {
      if (isRecord(entry) && entry.id === ":read-only") {
        return entry.allowed === true;
      }
    }
    const next = typeof res.nextCursor === "string" && res.nextCursor.trim()
      ? res.nextCursor.trim()
      : typeof res.cursor === "string" && res.cursor.trim()
        ? res.cursor.trim()
        : undefined;
    if (!next || seenCursors.has(next)) break;
    seenCursors.add(next);
    cursor = next;
  }
  return false;
}

/** Prepares a single default-profile Codex thread for external opening in ChatGPT without mutating global config. */
export async function prepareCodexChatGPTHandoff(opts: CodexHandoffOptions): Promise<CodexHandoffResult> {
  if (!existsSync(opts.cwd)) {
    throw new CodexHandoffError(400, "codex_handoff_missing_cwd", `会话工作目录不存在：${opts.cwd}`, false);
  }
  const env = opts.env ?? process.env;
  const rpcTimeoutMs = opts.rpcTimeoutMs ?? DEFAULT_RPC_TIMEOUT_MS;
  const shutdownTimeoutMs = opts.shutdownTimeoutMs ?? DEFAULT_SHUTDOWN_TIMEOUT_MS;

  let convertedInPhase1 = false;
  let alreadyCompatible = false;

  // Phase 0 + Phase 1 in Process #1 (clean app-server, zero AS flags).
  try {
    await runCleanAppServer(
      { binary: opts.binary, cwd: opts.cwd, env, rpcTimeoutMs, shutdownTimeoutMs },
      async (rpc) => {
        // Phase 0: probe plain resume first — untouched threads & custom user profiles need zero conversion.
        try {
          const probe = await rpc("thread/resume", { threadId: opts.threadId, excludeTurns: true });
          const thread = isRecord(probe.thread) ? probe.thread : null;
          if (thread?.id !== opts.threadId) {
            throw new CodexHandoffError(502, "codex_handoff_failed", "Codex 返回了不匹配的会话 ID，已保留原记录。", false);
          }
          await unsubscribeThread(rpc, opts.threadId);
          alreadyCompatible = true;
          return;
        } catch (err) {
          if (err instanceof CodexHandoffError) throw err;
          const msg = err instanceof Error ? err.message : String(err);
          if (BUSY_LOCK_RE.test(msg)) {
            throw new CodexHandoffError(409, "codex_handoff_busy", "会话仍被其他进程占用，请稍候或关闭后再试。", false);
          }
          if (!MISSING_AGENTSWITCH_RE.test(msg)) {
            throw new CodexHandoffError(502, "codex_handoff_failed", `无法检查会话权限状态：${msg}`, false);
          }
        }

        // Phase 1: confirmed AS transient `agentswitch` profile -> verify `:read-only` allowed, then convert once.
        let allowed: boolean;
        try {
          allowed = await isReadOnlyProfileAllowed(rpc, opts.cwd);
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          throw new CodexHandoffError(502, "codex_handoff_unsupported", `当前 Codex 不支持权限档检查：${msg}`, false);
        }
        if (!allowed) {
          throw new CodexHandoffError(403, "codex_handoff_policy_denied", "当前 Codex 策略不允许切换到内置只读权限档，无法自动交接。", false);
        }

        let switched: Json;
        try {
          switched = await rpc("thread/resume", {
            threadId: opts.threadId,
            permissions: ":read-only",
            approvalPolicy: "on-request",
            excludeTurns: true,
          });
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          if (BUSY_LOCK_RE.test(msg)) {
            throw new CodexHandoffError(409, "codex_handoff_busy", "会话刚被其他进程占用，请稍候重试。", false);
          }
          throw new CodexHandoffError(502, "codex_handoff_failed", `切换会话为只读权限失败：${msg}`, false);
        }

        convertedInPhase1 = true;
        try {
          assertReadOnlyResume(switched, opts.threadId);
          await unsubscribeThread(rpc, opts.threadId);
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          throw new CodexHandoffError(502, "codex_handoff_verify_failed", `会话权限可能已切换为只读，但收尾校验失败（可重试）：${msg}`, true);
        }
      },
    );
  } catch (err) {
    if (err instanceof CodexHandoffError) throw err;
    const msg = err instanceof Error ? err.message : String(err);
    if (convertedInPhase1) {
      throw new CodexHandoffError(502, "codex_handoff_verify_failed", `会话权限可能已切换为只读，但原进程未能正常退出释放锁（可重试）：${msg}`, true);
    }
    if (BUSY_LOCK_RE.test(msg)) {
      throw new CodexHandoffError(409, "codex_handoff_busy", "会话仍被其他进程占用，请稍候重试。", false);
    }
    throw new CodexHandoffError(502, "codex_handoff_failed", `交接准备失败：${msg}`, false);
  }

  if (alreadyCompatible) {
    return { ok: true, threadId: opts.threadId, status: "already_compatible", permissionChanged: false };
  }

  // Phase 2: independent clean verification in a brand-new process (zero overrides), confirming lock release too.
  try {
    await runCleanAppServer(
      { binary: opts.verifyBinary ?? opts.binary, cwd: opts.cwd, env, rpcTimeoutMs, shutdownTimeoutMs },
      async (rpc) => {
        const verified = await rpc("thread/resume", { threadId: opts.threadId, excludeTurns: true });
        assertReadOnlyResume(verified, opts.threadId);
        await unsubscribeThread(rpc, opts.threadId);
      },
    );
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    throw new CodexHandoffError(
      502,
      "codex_handoff_verify_failed",
      `会话权限已切换为只读，但独立复验未通过（记录已保留，可重试）：${msg}`,
      true,
    );
  }

  return {
    ok: true,
    threadId: opts.threadId,
    status: "converted",
    permissionChanged: true,
    profile: ":read-only",
    approvalPolicy: "on-request",
  };
}

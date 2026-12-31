/** Forking an Antigravity CLI (`agy`) conversation at an earlier `USER_INPUT` turn boundary via the official ACP
 *  stdio protocol (`agy acp` → `initialize` → `session/fork` with `_meta.jetbrains.air.fork.messageId = "step-<n>"`).
 *
 *  Live verification on `agy` 1.6.4 showed:
 *  - `session/fork` with `messageId: "step-<prevTurnStep>"` creates a brand-new `conversations/<newId>.db` keeping the
 *    entire turn containing `<prevTurnStep>` and truncating strictly before the next `USER_INPUT` step (`beforeStep`).
 *  - Passing a non-turn step id (e.g. a `GENERIC` tool result) falls back to a full copy, so callers MUST pass a
 *    preceding `USER_INPUT` step index and we fail closed by inspecting `MAX(idx) < beforeStepIndex` on the forked DB
 *    (deleting the bogus fork if `agy` ignored the anchor).
 *  - `session/fork` writes `conversations/<newId>.db` immediately, while `brain/<newId>/.system_generated/logs/` is
 *    not created until the next turn; we seed the truncated transcript prefix (`step_index < beforeStepIndex`) so
 *    SessionMonitor and subsequent Rewind queries see the exact rewound history immediately. */

import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { readLines } from "../util/lines.js";
import { agyDelete, agyFullTranscript, agyGeminiDir, agyTranscript } from "./agy.js";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const DEFAULT_TIMEOUT_MS = 30_000;
const BUSY_MS = 1_500;
const MAX_STDERR_LINES = 20;

/** Raised when `agy acp` `session/fork` rejects a conversation because it has invoked subagents, signaling callers
 *  that they may fall back to official in-place chat-only rewind (`terminals/agyRevert.ts`). */
export class AgySubagentForkUnsupportedError extends Error {
  constructor(message = "Antigravity 不支持退回调用过子代理（subagent）的会话") {
    super(message);
    this.name = "AgySubagentForkUnsupportedError";
  }
}

type Json = Record<string, unknown>;

export type AgyForkOptions = {
  /** Path to the `agy` executable (e.g. from `terminalBinaries`). */
  readonly agyBinary: string;
  /** Optional `--gemini_dir` directory (defaults to `agyGeminiDir()`). */
  readonly geminiDir?: string;
  /** Source conversation UUID. */
  readonly sessionId: string;
  /** Working directory passed to ACP `session/fork`. */
  readonly cwd: string;
  /** First `USER_INPUT` step index being cut away: forked DB must satisfy `MAX(idx) < beforeStepIndex`. */
  readonly beforeStepIndex: number;
  /** Immediately preceding `USER_INPUT` step index passed as `step-<prevTurnStepIndex>`. */
  readonly prevTurnStepIndex: number;
  /** Optional explicit source transcript file (used to locate its `.system_generated/logs/` sibling directory). */
  readonly sourceTranscriptPath?: string | null;
  /** Timeout in ms for the ACP initialize + session/fork exchange (default 30s). */
  readonly timeoutMs?: number;
};

export type AgyForkResult = {
  readonly id: string;
  readonly dbPath: string;
  readonly transcriptPath: string;
};

/** Exact upstream `agy acp` `session/fork` rejection wording when a conversation invoked subagents. */
const SUBAGENT_FORK_UNSUPPORTED_RE = /forking is not supported for conversations that have invoked subagents/i;

/** Translates known `agy` ACP fork error messages into clear user-facing errors. Only explicit `session/fork`
 *  unsupported-subagent rejections return `AgySubagentForkUnsupportedError` so transient errors, `initialize`
 *  failures, or stderr-on-crash never trigger an in-place fallback. */
function makeForkError(raw: string, method?: string): Error {
  if (method === "session/fork" && SUBAGENT_FORK_UNSUPPORTED_RE.test(raw)) {
    return new AgySubagentForkUnsupportedError();
  }
  if (/method not found|-32601|not supported/i.test(raw)) return new Error("当前版本的 agy 不支持会话分叉（session/fork），请升级 agy");
  return new Error(raw ? `agy 会话退回失败：${raw}` : "agy 会话退回失败");
}

export type AgyStepSignature = { readonly idx: number; readonly stepType: number };

export function readAgyStepPrefix(dbPath: string, beforeStepIndex?: number): AgyStepSignature[] | null {
  if (!existsSync(dbPath)) return null;
  let db: DatabaseSync | null = null;
  try {
    db = new DatabaseSync(dbPath, { readOnly: true });
    db.exec(`PRAGMA busy_timeout=${BUSY_MS}`);
    const rows = (beforeStepIndex === undefined
      ? db.prepare("SELECT idx, step_type FROM steps ORDER BY idx ASC").all()
      : db.prepare("SELECT idx, step_type FROM steps WHERE idx < ? ORDER BY idx ASC").all(beforeStepIndex)
    ) as { idx?: unknown; step_type?: unknown }[];
    const out: AgyStepSignature[] = [];
    for (const r of rows) {
      const idx = Number(r.idx), stepType = Number(r.step_type);
      if (!Number.isInteger(idx) || !Number.isInteger(stepType)) return null;
      out.push({ idx, stepType });
    }
    return out;
  } catch {
    return null;
  } finally {
    try { db?.close(); } catch { /* ignore */ }
  }
}

export function stageTruncatedAgyTranscript(srcPath: string, dstPath: string, beforeStepIndex: number): string | null {
  if (!existsSync(srcPath)) return null;
  const lines = readLines(srcPath);
  const kept: string[] = [];
  for (const line of lines) {
    try {
      const parsed = JSON.parse(line) as unknown;
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) continue;
      const step = (parsed as Json).step_index;
      if (typeof step === "number" && Number.isInteger(step) && step < beforeStepIndex) kept.push(line);
    } catch { /* skip malformed line */ }
  }
  mkdirSync(dirname(dstPath), { recursive: true, mode: 0o700 });
  const tmp = `${dstPath}.tmp-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
  try {
    writeFileSync(tmp, kept.length ? `${kept.join("\n")}\n` : "", { mode: 0o600 });
    return tmp;
  } catch (err) {
    try { rmSync(tmp, { force: true }); } catch { /* best effort */ }
    throw err;
  }
}

export function copyTruncatedAgyTranscript(srcPath: string, dstPath: string, beforeStepIndex: number): boolean {
  const tmp = stageTruncatedAgyTranscript(srcPath, dstPath, beforeStepIndex);
  if (!tmp) return false;
  try {
    renameSync(tmp, dstPath);
  } catch (err) {
    try { rmSync(tmp, { force: true }); } catch { /* best effort */ }
    throw err;
  }
  return true;
}

function killChild(child: ChildProcess): Promise<void> {
  return new Promise((resolveDone) => {
    if (child.exitCode !== null || child.signalCode !== null || !child.pid) {
      resolveDone();
      return;
    }
    const hard = setTimeout(() => {
      try { child.kill("SIGKILL"); } catch { /* already gone */ }
    }, 1_500);
    hard.unref();
    child.once("exit", () => {
      clearTimeout(hard);
      resolveDone();
    });
    try { child.stdin?.end(); } catch { /* ignore */ }
    try { child.kill("SIGTERM"); } catch { /* ignore */ }
  });
}

/** Runs a short-lived `agy acp` stdio JSON-RPC session to execute `session/fork` at `step-<prevTurnStepIndex>`,
 *  verifies the resulting SQLite DB was actually truncated strictly before `beforeStepIndex`, and seeds the new
 *  conversation's truncated transcript files. */
export async function forkAgySession(opts: AgyForkOptions): Promise<AgyForkResult> {
  if (!opts.agyBinary?.trim()) throw new Error("未找到 agy 可执行文件，无法退回 Antigravity 会话");
  if (!UUID_RE.test(opts.sessionId)) throw new Error("无效的 Antigravity 会话 ID");
  if (!Number.isInteger(opts.beforeStepIndex) || opts.beforeStepIndex <= 0) throw new Error("无效的回退点位置");
  if (!Number.isInteger(opts.prevTurnStepIndex) || opts.prevTurnStepIndex < 0 || opts.prevTurnStepIndex >= opts.beforeStepIndex) {
    throw new Error("无效的前序轮次锚点");
  }

  const geminiDir = resolve(opts.geminiDir?.trim() || agyGeminiDir());
  const home = join(geminiDir, "antigravity-cli");
  const convDir = join(home, "conversations");
  const srcDb = join(convDir, `${opts.sessionId}.db`);
  if (!existsSync(srcDb)) throw new Error("找不到该 Antigravity 会话的数据库文件");

  const expectedPrefix = readAgyStepPrefix(srcDb, opts.beforeStepIndex);
  if (!expectedPrefix || expectedPrefix.length === 0 || !expectedPrefix.some((s) => s.idx === opts.prevTurnStepIndex)) {
    throw new Error("源 Antigravity 会话数据库缺少回退点前序步骤，已取消退回");
  }
  const existingDbs = new Set<string>(existsSync(convDir) ? readdirSync(convDir) : []);

  const timeoutMs = opts.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const child = spawn(opts.agyBinary, ["acp", `--gemini_dir=${geminiDir}`], {
    cwd: opts.cwd && existsSync(opts.cwd) ? opts.cwd : process.cwd(),
    env: { ...process.env, AGY_CLI_DISABLE_AUTO_UPDATE: "true" },
    stdio: ["pipe", "pipe", "pipe"],
  });

  const stderrLines: string[] = [];
  let stderrRest = "";
  let stdoutBuf = "";
  let nextId = 1;
  let ended = false;
  const pending = new Map<number, { method: string; resolve: (v: Json) => void; reject: (e: Error) => void }>();

  const failAll = (err: Error) => {
    if (ended) return;
    ended = true;
    for (const p of pending.values()) p.reject(err);
    pending.clear();
  };

  child.stderr?.setEncoding("utf8");
  child.stderr?.on("data", (chunk: string) => {
    stderrRest += chunk;
    for (let i = stderrRest.indexOf("\n"); i >= 0; i = stderrRest.indexOf("\n")) {
      const l = stderrRest.slice(0, i).trim();
      stderrRest = stderrRest.slice(i + 1);
      if (l) {
        stderrLines.push(l.slice(0, 300));
        if (stderrLines.length > MAX_STDERR_LINES) stderrLines.shift();
      }
    }
  });

  child.stdout?.setEncoding("utf8");
  child.stdout?.on("data", (chunk: string) => {
    stdoutBuf += chunk;
    for (let i = stdoutBuf.indexOf("\n"); i >= 0; i = stdoutBuf.indexOf("\n")) {
      const raw = stdoutBuf.slice(0, i).trim();
      stdoutBuf = stdoutBuf.slice(i + 1);
      if (!raw) continue;
      let msg: Json;
      try { msg = JSON.parse(raw) as Json; } catch { continue; }
      if (typeof msg.id !== "number") continue;
      const p = pending.get(msg.id);
      if (!p) continue;
      pending.delete(msg.id);
      if (msg.error && typeof msg.error === "object") {
        const errObj = msg.error as Json;
        const data = errObj.data;
        const detail = typeof data === "string"
          ? data
          : data && typeof data === "object" && typeof (data as Json).message === "string"
            ? String((data as Json).message)
            : "";
        const base = typeof errObj.message === "string" ? errObj.message : "";
        const combined = [base, detail].filter(Boolean).join(": ");
        p.reject(makeForkError(combined, p.method));
      } else {
        p.resolve((msg.result && typeof msg.result === "object" ? msg.result : {}) as Json);
      }
    }
  });

  child.stdin?.on("error", () => undefined);
  child.on("error", (err) => failAll(new Error(`无法启动 agy acp：${err.message}`)));
  child.on("close", (code, signal) => {
    const tail = stderrRest.trim() ? [...stderrLines, stderrRest.trim()].slice(-3).join(" | ") : stderrLines.slice(-3).join(" | ");
    failAll(makeForkError(tail || `agy acp 提前退出 (code=${code ?? "null"}, signal=${signal ?? "null"})`));
  });

  const rpc = (method: string, params: Json): Promise<Json> => {
    const id = nextId++;
    return new Promise((resolveRpc, rejectRpc) => {
      if (ended) {
        rejectRpc(new Error("agy acp 进程已结束"));
        return;
      }
      pending.set(id, { method, resolve: resolveRpc, reject: rejectRpc });
      try {
        child.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
      } catch (err) {
        pending.delete(id);
        rejectRpc(err instanceof Error ? err : new Error(String(err)));
      }
    });
  };

  let timer: ReturnType<typeof setTimeout> | null = null;
  const timeoutPromise = new Promise<never>((_, rejectTimeout) => {
    timer = setTimeout(() => {
      const err = new Error(`agy 会话退回超时（${Math.round(timeoutMs / 1000)}s）`);
      failAll(err);
      rejectTimeout(err);
    }, timeoutMs);
    timer.unref();
  });
  timeoutPromise.catch(() => undefined);

  let newId = "";
  try {
    const init = await Promise.race([
      rpc("initialize", { protocolVersion: 1, clientCapabilities: {} }),
      timeoutPromise,
    ]);
    const agentCaps = init.agentCapabilities && typeof init.agentCapabilities === "object" ? (init.agentCapabilities as Json) : null;
    const sessionCaps = agentCaps?.sessionCapabilities && typeof agentCaps.sessionCapabilities === "object" ? (agentCaps.sessionCapabilities as Json) : null;
    if (sessionCaps && !("fork" in sessionCaps)) {
      throw new Error("当前版本的 agy 不支持会话分叉（session/fork），请升级 agy");
    }

    const forked = await Promise.race([
      rpc("session/fork", {
        sessionId: opts.sessionId,
        cwd: opts.cwd,
        mcpServers: [],
        _meta: {
          jetbrains: {
            air: {
              fork: {
                messageId: `step-${opts.prevTurnStepIndex}`,
              },
            },
          },
        },
      }),
      timeoutPromise,
    ]);
    newId = typeof forked.sessionId === "string" ? forked.sessionId.trim() : "";
  } finally {
    if (timer) clearTimeout(timer);
    await killChild(child);
  }

  if (!UUID_RE.test(newId) || newId === opts.sessionId) {
    throw new Error("agy 返回了无效的新会话 ID");
  }
  if (existingDbs.has(`${newId}.db`)) {
    // Never touch or delete a pre-existing conversation DB if ACP unexpectedly returned an existing ID.
    throw new Error("agy 返回了已存在的会话 ID，已取消退回");
  }

  const newDbPath = join(convDir, `${newId}.db`);
  const actualSteps = readAgyStepPrefix(newDbPath);
  const exactPrefix =
    actualSteps !== null &&
    actualSteps.length === expectedPrefix.length &&
    actualSteps.every((s, i) => s.idx === expectedPrefix[i]!.idx && s.stepType === expectedPrefix[i]!.stepType);
  if (!exactPrefix) {
    // Fail closed: never switch the user's seat to an untruncated, truncated-short, or corrupted fork.
    try { agyDelete(home, newId); } catch { /* best-effort cleanup */ }
    throw new Error("agy 未按指定回退点完整截断会话，已取消退回");
  }

  // Seed truncated transcript files so SessionMonitor and subsequent Rewind lookups immediately reflect the cut.
  const srcCompact = agyTranscript(home, opts.sessionId);
  const srcFull = agyFullTranscript(home, opts.sessionId);
  const dstCompact = agyTranscript(home, newId);
  const dstFull = agyFullTranscript(home, newId);
  const srcLogDir = opts.sourceTranscriptPath ? dirname(opts.sourceTranscriptPath) : null;
  const compactSource = existsSync(srcCompact) ? srcCompact : (srcLogDir ? join(srcLogDir, "transcript.jsonl") : srcCompact);
  const fullSource = existsSync(srcFull) ? srcFull : (srcLogDir ? join(srcLogDir, "transcript_full.jsonl") : srcFull);
  try {
    copyTruncatedAgyTranscript(compactSource, dstCompact, opts.beforeStepIndex);
    copyTruncatedAgyTranscript(fullSource, dstFull, opts.beforeStepIndex);
  } catch (err) {
    try { agyDelete(home, newId); } catch { /* best-effort cleanup */ }
    throw err;
  }

  return { id: newId, dbPath: newDbPath, transcriptPath: dstCompact };
}

/** In-place chat-only rewind for Antigravity CLI (`agy`) conversations that have invoked subagents.
 *
 *  `agy acp` `session/fork` rejects conversations that invoked subagents (`forking is not supported for conversations
 *  that have invoked subagents`), whereas `agy`'s own documented inline-mode double-Esc picker (`Rewind Conversation
 *  (chat only)` — "Workspace and artifact files are left untouched.") rewinds conversation history in place without
 *  touching workspace or artifact files, even across subagent calls and checkpoints.
 *
 *  This module launches a short-lived `agy --conversation <id>` inside an isolated headless PTY (`node-pty` +
 *  `@xterm/headless`) with session-only `--settings` (`altScreenMode: "never"`, `editorMode: "default"`,
 *  `showFeedbackSurvey: false`, `agentViewOnStart: false`), opens the chat-only rewind picker via `Esc` + `Esc`,
 *  performs closed-loop 1-based item index AND prompt-preview verification before pressing `Enter` (aborting with
 *  `Esc` and zero DB mutation on any mismatch), verifies the exact resulting SQLite step prefix (`idx < beforeStep`),
 *  and atomically truncates `transcript.jsonl` / `transcript_full.jsonl` once the helper exits. */

import headless from "@xterm/headless";
import * as pty from "node-pty";
import { existsSync, lstatSync, realpathSync, renameSync, rmSync } from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import { agyFullTranscript, agyGeminiDir, agyTranscript } from "../sessions/agy.js";
import { readAgyStepPrefix, stageTruncatedAgyTranscript, type AgyStepSignature } from "../sessions/agyFork.js";
import { sleep } from "../util/sleep.js";
import { AGY_HOOK_NODE, AGY_HOOK_SCRIPT } from "./agy.js";
import { ensureSpawnHelper } from "./host.js";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const DEFAULT_TIMEOUT_MS = 45_000;
const TERM_COLS = 160;
const TERM_ROWS = 45;
const READY_MARKER = "__AS_REWIND_READY__";

const HEADER_RE = /^\s*Rewind Conversation \(chat only\)\s*$/;
const UNTOUCHED_RE = /^\s*Workspace and artifact files are left untouched\.\s*$/;
const FOOTER_RE = /^\s*Keyboard:\s*↑\/↓/;
const COUNTER_RE = /^\s*\[(\d+)-(\d+)\s+of\s+(\d+)\s+items\]\s*$/;
const ESC_HINT_RE = /^\s*press esc again to rewind\s*$/i;
const ALREADY_OPEN_RE = /^\s*⚠\s*Conversation already open\b/im;
const TRUST_PROMPT_RE = /^\s*>\s*Yes,\s*I trust this folder\b/m;
const ONBOARDING_RE = /(?:^\s*>\s*(?:Continue with Google|Use enterprise SSO)\b|^\s*\[Next\]\s*$\n[\s\S]{0,120}enter Confirm|^\s*\[Previous\]\s+\[Done\]\s*$)/m;
const PROMPT_RULE_RE = /^[─━]{10,}/;
const PROMPT_LINE_RE = /^>(?:\s|$)/;
const REVERT_ERROR_RE = /(?:cannot revert to step[^\n]*|failed to revert[^\n]*|was cleared to save space[^\n]*|step_index out of bounds[^\n]*)/i;

/** Raised when `agy` already committed the SQLite conversation truncation but a subsequent step (e.g. syncing
 *  transcript files) failed, signaling callers NOT to silently resume the mutated DB under a failed-rewind result. */
export class AgyRevertPostCommitError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "AgyRevertPostCommitError";
  }
}

export type AgyPtyHandle = {
  onData(cb: (data: string) => void): void;
  onExit(cb: (e: { exitCode: number; signal?: number }) => void): void;
  write(data: string): void;
  kill(signal?: string): void;
};

export type AgyPtySpawner = (
  file: string,
  args: string[],
  options: {
    readonly name: string;
    readonly cols: number;
    readonly rows: number;
    readonly cwd: string;
    readonly env: Record<string, string>;
  },
) => AgyPtyHandle;

export type AgyRevertOptions = {
  /** Path to the `agy` executable. */
  readonly agyBinary: string;
  /** Optional `--gemini_dir` directory (defaults to `agyGeminiDir()`). */
  readonly geminiDir?: string;
  /** Conversation UUID to rewind in place. */
  readonly sessionId: string;
  /** Working directory for `agy`. */
  readonly cwd: string;
  /** First `USER_INPUT` step index being cut away: resulting DB must satisfy exact prefix `idx < beforeStepIndex`. */
  readonly beforeStepIndex: number;
  /** Expected prompt text of `beforeStepIndex` (stripped of `<USER_REQUEST>` wrappers) for fail-closed preview verification. */
  readonly expectedPromptText?: string;
  /** Optional explicit source transcript file (used to locate its `.system_generated/logs/` directory). */
  readonly sourceTranscriptPath?: string | null;
  /** True when the session uses an API-key `agy` profile (`modelProvider: "gemini"`). */
  readonly apiKeyProfile?: boolean;
  /** Overall timeout in ms (default 45s). */
  readonly timeoutMs?: number;
  /** Optional PTY spawner override for deterministic unit tests. */
  readonly spawnPty?: AgyPtySpawner;
};

export type AgyRevertResult = {
  readonly id: string;
  readonly dbPath: string;
  readonly transcriptPath: string;
};

export type ParsedRewindPickerItem = {
  readonly index: number;
  readonly selected: boolean;
  readonly text: string;
};

export type ParsedRewindPicker = {
  readonly windowStart: number;
  readonly windowEnd: number;
  readonly totalItems: number;
  readonly selectedIndex: number;
  readonly selectedText: string;
  readonly items: readonly ParsedRewindPickerItem[];
};

/** Parses `agy`'s rendered inline `Rewind Conversation (chat only)` picker from `@xterm/headless` screen lines.
 *  Returns `null` unless BOTH the chat-only header AND the `"Workspace and artifact files are left untouched."`
 *  guarantee line AND the keyboard footer are present with a single unambiguously highlighted item. */
export function parseChatOnlyRewindPicker(lines: readonly string[]): ParsedRewindPicker | null {
  let headerIdx = -1;
  for (let i = lines.length - 1; i >= 0; i--) {
    if (HEADER_RE.test(lines[i]!)) { headerIdx = i; break; }
  }
  if (headerIdx < 0) return null;
  if (headerIdx + 1 >= lines.length || !UNTOUCHED_RE.test(lines[headerIdx + 1]!)) return null;

  let footerIdx = -1;
  for (let i = headerIdx + 2; i < lines.length; i++) {
    if (FOOTER_RE.test(lines[i]!)) { footerIdx = i; break; }
  }
  if (footerIdx < 0) return null;

  const body = lines.slice(headerIdx + 2, footerIdx);
  let lastNonEmpty = body.length - 1;
  while (lastNonEmpty >= 0 && !body[lastNonEmpty]!.trim()) lastNonEmpty--;
  if (lastNonEmpty < 0) return null;

  let windowStart: number | null = null;
  let windowEnd: number | null = null;
  let totalItems: number | null = null;
  const counterMatch = COUNTER_RE.exec(body[lastNonEmpty]!);
  const itemLines = counterMatch ? body.slice(0, lastNonEmpty) : body.slice(0, lastNonEmpty + 1);
  if (counterMatch) {
    windowStart = Number(counterMatch[1]);
    windowEnd = Number(counterMatch[2]);
    totalItems = Number(counterMatch[3]);
    if (!Number.isInteger(windowStart) || !Number.isInteger(windowEnd) || !Number.isInteger(totalItems) || windowStart < 1 || windowEnd < windowStart || totalItems < windowEnd) {
      return null;
    }
  }

  // Extract visible item headers: `agy` renders each selected row at column 0 (`> <text>`) and each unselected row at
  // column 2 (`  <text>`), followed by a 4-space indented date/diff subline (`    (Dec 24) ...`) and a blank spacer.
  const rawItems: { selected: boolean; text: string }[] = [];
  for (const line of itemLines) {
    if (!line.trim()) continue;
    if (line.startsWith("> ")) {
      rawItems.push({ selected: true, text: line.slice(2).trim() });
    } else if (/^ {2}\S/.test(line)) {
      rawItems.push({ selected: false, text: line.slice(2).trim() });
    }
    // 4-space-indented metadata lines (`    (Dec 24) ...`) are intentionally skipped.
  }
  if (!rawItems.length) return null;

  const start = windowStart ?? 1;
  const end = windowEnd ?? rawItems.length;
  const total = totalItems ?? rawItems.length;
  if (rawItems.length !== end - start + 1) return null;

  const items: ParsedRewindPickerItem[] = rawItems.map((it, offset) => ({
    index: start + offset,
    selected: it.selected,
    text: it.text,
  }));
  const selected = items.filter((it) => it.selected);
  if (selected.length !== 1) return null;

  return {
    windowStart: start,
    windowEnd: end,
    totalItems: total,
    selectedIndex: selected[0]!.index,
    selectedText: selected[0]!.text,
    items,
  };
}

function normalizePreview(text: string): string {
  return text
    .replace(/<truncated \d+ bytes>[\s\S]*$/i, "")
    .replace(/[\p{Cc}\s]+/gu, " ")
    .trim();
}

/** Verifies the highlighted picker row matches the target turn's expected prompt text (fail-closed: never matches
 *  `"(current)"`). Only allows prefix matching when the picker explicitly truncated the row with an ellipsis
 *  (`...` / `…`) or when the source transcript entry itself carried a `<truncated N bytes>` marker; otherwise
 *  requires exact normalized equality. */
export function pickerPreviewMatches(selectedText: string, expectedPromptText?: string): boolean {
  const trimmed = selectedText.trim();
  if (!trimmed || trimmed === "(current)") return false;
  if (expectedPromptText === undefined) return true;

  const expWasCompactTruncated = /<truncated \d+ bytes>/i.test(expectedPromptText);
  const selHasEllipsis = /(?:\.{3}|…)$/.test(trimmed);
  const exp = normalizePreview(expectedPromptText);
  const sel = normalizePreview(selHasEllipsis ? trimmed.replace(/(?:\.{3}|…)$/, "") : trimmed);
  if (!exp) return sel === "" || /^\(attached media\)$/i.test(sel);
  if (!sel) return false;

  if (selHasEllipsis) {
    const minOverlap = Math.min(8, exp.length);
    return sel.length >= minOverlap && exp.startsWith(sel);
  }
  if (expWasCompactTruncated) {
    const minOverlap = Math.min(8, exp.length);
    return exp.length >= minOverlap && sel.startsWith(exp);
  }
  return sel === exp;
}

function stepsEqual(actual: readonly AgyStepSignature[] | null, expected: readonly AgyStepSignature[]): boolean {
  return (
    actual !== null &&
    actual.length === expected.length &&
    actual.every((s, i) => s.idx === expected[i]!.idx && s.stepType === expected[i]!.stepType)
  );
}

function defaultSpawnPty(): AgyPtySpawner {
  ensureSpawnHelper();
  return (file, args, options) => pty.spawn(file, args, options);
}

function cleanHelperEnv(apiKeyProfile: boolean): Record<string, string> {
  const env: Record<string, string> = {};
  for (const [k, v] of Object.entries(process.env)) {
    if (v === undefined) continue;
    // Strip AgentSwitch terminal/hook markers so `hooks.json` stays a pure no-op inside this helper PTY.
    if (k === "AGENTSWITCH_TERMINAL_ID" || k === AGY_HOOK_NODE || k === AGY_HOOK_SCRIPT) continue;
    env[k] = v;
  }
  env.AGY_CLI_DISABLE_AUTO_UPDATE = "true";
  env.TERM = "xterm-256color";
  if (apiKeyProfile && !env.GEMINI_API_KEY) env.GEMINI_API_KEY = "rewind-only";
  return env;
}

/** Rewinds an Antigravity (`agy`) conversation in place strictly before `beforeStepIndex` using `agy`'s official
 *  inline-mode `Esc Esc` chat-only rewind picker (`Workspace and artifact files are left untouched.`). */
export async function revertAgySession(opts: AgyRevertOptions): Promise<AgyRevertResult> {
  if (!opts.agyBinary?.trim()) throw new Error("未找到 agy 可执行文件，无法退回 Antigravity 会话");
  if (!UUID_RE.test(opts.sessionId)) throw new Error("无效的 Antigravity 会话 ID");
  if (!Number.isInteger(opts.beforeStepIndex) || opts.beforeStepIndex <= 0) throw new Error("无效的回退点位置");

  const geminiDir = resolve(opts.geminiDir?.trim() || agyGeminiDir());
  const home = join(geminiDir, "antigravity-cli");
  const srcDb = join(home, "conversations", `${opts.sessionId}.db`);
  if (!existsSync(srcDb)) throw new Error("找不到该 Antigravity 会话的数据库文件");

  const allSteps = readAgyStepPrefix(srcDb);
  const expectedPrefix = readAgyStepPrefix(srcDb, opts.beforeStepIndex);
  if (!allSteps || !expectedPrefix || expectedPrefix.length === 0) {
    throw new Error("源 Antigravity 会话数据库缺少回退点前序步骤，已取消退回");
  }
  const targetStep = allSteps.find((s) => s.idx === opts.beforeStepIndex);
  if (!targetStep) throw new Error("源 Antigravity 会话数据库找不到指定的回退点，已取消退回");

  const dbUserSteps = allSteps.filter((s) => s.stepType === targetStep.stepType).map((s) => s.idx);
  const targetTurnIdx = dbUserSteps.indexOf(opts.beforeStepIndex);
  if (targetTurnIdx < 1) throw new Error("退回去对话就空了");

  const expectedTotalItems = dbUserSteps.length + 1; // all USER_INPUT turns + `(current)`
  const wantIndex = targetTurnIdx + 1; // 1-based item index in the picker

  // Pre-verify and stage every existing transcript file BEFORE spawning `agy` or confirming rewind, so an unreadable
  // or non-regular path (e.g. a directory at `transcript_full.jsonl`) aborts cleanly with zero DB mutation.
  const compactPath = agyTranscript(home, opts.sessionId);
  const fullPath = agyFullTranscript(home, opts.sessionId);
  const srcLogDir = opts.sourceTranscriptPath ? dirname(opts.sourceTranscriptPath) : null;
  const targetPaths = new Set<string>([compactPath, fullPath]);
  if (srcLogDir) {
    targetPaths.add(join(srcLogDir, "transcript.jsonl"));
    targetPaths.add(join(srcLogDir, "transcript_full.jsonl"));
  }
  const stagedTranscripts: { readonly path: string; readonly tmp: string; committed: boolean }[] = [];
  const cleanupStaged = () => {
    for (const s of stagedTranscripts) {
      if (s.committed) continue;
      try { rmSync(s.tmp, { force: true }); } catch { /* best effort */ }
    }
  };
  try {
    for (const p of targetPaths) {
      if (!existsSync(p)) continue;
      if (!lstatSync(p).isFile()) {
        throw new Error(`会话记录文件不可读写（${basename(p)}），已取消退回`);
      }
      const tmp = stageTruncatedAgyTranscript(p, p, opts.beforeStepIndex);
      if (tmp) stagedTranscripts.push({ path: p, tmp, committed: false });
    }
  } catch (err) {
    cleanupStaged();
    throw err;
  }

  const timeoutMs = opts.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const deadline = Date.now() + timeoutMs;
  const remaining = () => Math.max(0, deadline - Date.now());

  const effectiveCwd = opts.cwd && existsSync(opts.cwd) ? opts.cwd : process.cwd();
  const trustedWorkspaces = [...new Set([
    resolve(effectiveCwd),
    (() => { try { return realpathSync(effectiveCwd); } catch { return resolve(effectiveCwd); } })(),
  ])];

  const settingsObj: Record<string, unknown> = {
    altScreenMode: "never",
    editorMode: "default",
    showFeedbackSurvey: false,
    showTips: false,
    notifications: false,
    agentViewOnStart: false,
    hideActiveItems: true,
    trustedWorkspaces,
    modelProvider: opts.apiKeyProfile ? "gemini" : "",
    statusLine: { type: "command", command: `cat >/dev/null; printf ${READY_MARKER}`, enabled: true },
  };

  const args = [
    `--gemini_dir=${geminiDir}`,
    "--conversation",
    opts.sessionId,
    "--settings",
    JSON.stringify(settingsObj),
  ];

  const xterm = new headless.Terminal({ cols: TERM_COLS, rows: TERM_ROWS, scrollback: 250, allowProposedApi: true });
  let disposed = false;
  let writeChain = Promise.resolve();
  const flushScreen = async (): Promise<string[]> => {
    await writeChain;
    if (disposed) return [];
    const b = xterm.buffer.active;
    const out: string[] = [];
    for (let i = 0; i < b.length; i++) out.push(b.getLine(i)?.translateToString(true) ?? "");
    while (out.length && !out[out.length - 1]!.trim()) out.pop();
    return out;
  };

  const spawner = opts.spawnPty ?? defaultSpawnPty();
  let proc: AgyPtyHandle;
  try {
    proc = spawner(opts.agyBinary, args, {
      name: "xterm-256color",
      cols: TERM_COLS,
      rows: TERM_ROWS,
      cwd: effectiveCwd,
      env: cleanHelperEnv(Boolean(opts.apiKeyProfile)),
    });
  } catch (err) {
    cleanupStaged();
    disposed = true;
    xterm.dispose();
    throw new Error(`无法启动 agy 退回进程：${err instanceof Error ? err.message : String(err)}`);
  }

  let exited = false;
  let exitCode: number | null = null;
  let resolveExit: (() => void) | null = null;
  const exitPromise = new Promise<void>((r) => { resolveExit = r; });

  proc.onExit((e) => {
    exited = true;
    exitCode = e.exitCode;
    resolveExit?.();
  });

  proc.onData((chunk) => {
    if (disposed) return;
    // Answer standard terminal capability queries so `agy` does not stall waiting for cursor position / DA1 / Kitty probes.
    if (chunk.includes("\x1b[6n")) try { proc.write("\x1b[1;1R"); } catch { /* ignore */ }
    if (chunk.includes("\x1b[?u")) try { proc.write("\x1b[?0u"); } catch { /* ignore */ }
    if (chunk.includes("\x1b[c")) try { proc.write("\x1b[?62;c"); } catch { /* ignore */ }
    writeChain = writeChain.then(() => new Promise<void>((resolveWrite) => {
      if (disposed) { resolveWrite(); return; }
      try { xterm.write(chunk, resolveWrite); } catch { resolveWrite(); }
    }));
  });

  const stopHelper = async (): Promise<void> => {
    if (!exited) {
      try { proc.kill("SIGTERM"); } catch { /* already gone */ }
      await Promise.race([exitPromise, sleep(1_500)]);
    }
    if (!exited) {
      try { proc.kill("SIGKILL"); } catch { /* already gone */ }
      await Promise.race([exitPromise, sleep(800)]);
    }
    disposed = true;
    try { xterm.dispose(); } catch { /* ignore */ }
  };

  let verified = false;
  try {
    // Phase 1: Wait until `agy` finishes loading the conversation and responds to Esc with `"press esc again to rewind"`.
    let picker: ParsedRewindPicker | null = null;
    let lastEscProbe = 0;
    while (remaining() > 0) {
      if (exited) {
        const lines = await flushScreen();
        const errLine = lines.slice(-TERM_ROWS).find((l) => /error|invalid|not found|failed/i.test(l))?.trim() ?? "";
        throw new Error(errLine ? `agy 退回进程提前退出：${errLine}` : `agy 退回进程提前退出 (code=${exitCode ?? "null"})`);
      }
      const lines = await flushScreen();
      const visible = lines.slice(-TERM_ROWS);
      const bottomBanner = visible.slice(-15).join("\n");
      const footerTail = visible.slice(-6);
      const hasReady = footerTail.some((l) => l.includes(READY_MARKER));
      const hasPromptBox = visible.slice(-12).some((l) => PROMPT_RULE_RE.test(l.trim()))
        && visible.slice(-12).some((l) => PROMPT_LINE_RE.test(l.trim()));

      const alreadyOpenMatch = ALREADY_OPEN_RE.exec(bottomBanner);
      if (alreadyOpenMatch) {
        const afterAlert = bottomBanner.slice(alreadyOpenMatch.index, alreadyOpenMatch.index + 240);
        if (/another|\/fork/i.test(afterAlert)) {
          throw new Error("该 Antigravity 会话正在其他窗口打开，请先关闭后再退回");
        }
      }
      if (!hasPromptBox && TRUST_PROMPT_RE.test(bottomBanner)) {
        throw new Error("Antigravity 尚未信任该工作目录，请先信任后再退回");
      }
      if (!hasPromptBox && ONBOARDING_RE.test(bottomBanner)) {
        throw new Error("Antigravity 当前需要登录或完成初始化，无法自动退回");
      }

      picker = parseChatOnlyRewindPicker(visible);
      if (picker) break;

      if (footerTail.some((l) => ESC_HINT_RE.test(l))) {
        proc.write("\x1b");
        const openDeadline = Math.min(deadline, Date.now() + 3_000);
        while (Date.now() < openDeadline && !exited) {
          await sleep(100);
          picker = parseChatOnlyRewindPicker((await flushScreen()).slice(-TERM_ROWS));
          if (picker) break;
        }
        if (picker) break;
      } else if (hasReady && hasPromptBox && Date.now() - lastEscProbe >= 350) {
        lastEscProbe = Date.now();
        proc.write("\x1b");
      }
      await sleep(150);
    }

    if (!picker) throw new Error(`等待 agy 打开仅对话退回面板超时（${Math.round(timeoutMs / 1000)}s）`);

    // Phase 2: Fail-closed initial picker validation (exact item count and cursor on `(current)`).
    if (picker.totalItems !== expectedTotalItems || picker.selectedIndex !== expectedTotalItems || picker.selectedText !== "(current)") {
      try { proc.write("\x1b"); } catch { /* ignore */ }
      await sleep(120);
      throw new Error(`agy 退回列表与会话记录轮次不一致（面板 ${picker.totalItems} 项，预期 ${expectedTotalItems} 项），已取消退回`);
    }

    // Phase 3: Closed-loop navigation to exact 1-based `wantIndex`. Wait until the cursor settles after each burst
    // so queued arrow keys are never double-sent while `agy` is still draining the PTY buffer.
    let stalledRounds = 0;
    for (let round = 0; round < 16 && remaining() > 0; round++) {
      const delta = picker.selectedIndex - wantIndex;
      if (delta === 0) break;
      const key = delta > 0 ? "\x1b[A" : "\x1b[B";
      const count = Math.abs(delta);
      const prevIdx = picker.selectedIndex;
      for (let sent = 0; sent < count && remaining() > 0; sent += 10) {
        const batch = Math.min(10, count - sent);
        proc.write(key.repeat(batch));
        await sleep(20);
      }
      const settleDeadline = Math.min(deadline, Date.now() + Math.max(1_200, count * 20));
      let updated: ParsedRewindPicker | null = null;
      let lastSeenIdx = prevIdx;
      let stablePolls = 0;
      while (Date.now() < settleDeadline && !exited) {
        await sleep(90);
        const cur = parseChatOnlyRewindPicker((await flushScreen()).slice(-TERM_ROWS));
        if (!cur) continue;
        updated = cur;
        if (cur.selectedIndex === wantIndex) break;
        if (cur.selectedIndex !== prevIdx && cur.selectedIndex === lastSeenIdx) {
          stablePolls++;
          if (stablePolls >= 2) break;
        } else {
          lastSeenIdx = cur.selectedIndex;
          stablePolls = 0;
        }
      }
      if (!updated) {
        try { proc.write("\x1b"); } catch { /* ignore */ }
        throw new Error("agy 退回面板在定位期间意外关闭，已取消退回");
      }
      if (updated.totalItems !== expectedTotalItems) {
        try { proc.write("\x1b"); } catch { /* ignore */ }
        await sleep(120);
        throw new Error(`agy 退回列表轮次在定位期间发生变化（面板 ${updated.totalItems} 项，预期 ${expectedTotalItems} 项），已取消退回`);
      }
      if (updated.selectedIndex === prevIdx) {
        stalledRounds++;
        if (stalledRounds >= 3) break;
      } else {
        stalledRounds = 0;
      }
      picker = updated;
    }

    // Phase 4: Final pre-commit gate on the latest rendered screen — chat-only picker, total item count, exact
    // 1-based index, AND prompt preview MUST all match immediately before pressing Enter.
    const latestPicker = parseChatOnlyRewindPicker((await flushScreen()).slice(-TERM_ROWS));
    if (
      !latestPicker ||
      latestPicker.totalItems !== expectedTotalItems ||
      latestPicker.selectedIndex !== wantIndex ||
      !pickerPreviewMatches(latestPicker.selectedText, opts.expectedPromptText)
    ) {
      try { proc.write("\x1b"); } catch { /* ignore */ }
      await sleep(120);
      throw new Error("agy 退回定位校验未通过，已取消退回");
    }

    // Phase 5: Confirm chat-only rewind and poll SQLite until exact step prefix matches `expectedPrefix`.
    const preCommitLines = await flushScreen();
    const preCommitErrorCount = preCommitLines.filter((l) => REVERT_ERROR_RE.test(l)).length;
    proc.write("\r");
    const commitDeadline = timeoutMs >= 10_000 ? Math.max(deadline, Date.now() + 10_000) : deadline;
    while (Date.now() < commitDeadline) {
      if (stepsEqual(readAgyStepPrefix(srcDb), expectedPrefix)) {
        verified = true;
        break;
      }
      const lines = await flushScreen();
      const errLines = lines.filter((l) => REVERT_ERROR_RE.test(l));
      if (errLines.length > preCommitErrorCount) {
        const m = REVERT_ERROR_RE.exec(errLines[errLines.length - 1]!);
        if (m) throw new Error(`agy 退回对话失败：${m[0].trim()}`);
      }
      if (exited) break;
      await sleep(120);
    }

    if (!verified && stepsEqual(readAgyStepPrefix(srcDb), expectedPrefix)) verified = true;
    if (!verified) throw new Error("agy 未按指定回退点完成对话截断，请重试");
  } catch (err) {
    cleanupStaged();
    throw err;
  } finally {
    await stopHelper();
  }

  // Final post-exit DB prefix verification before atomically committing the staged transcripts (ensures clean WAL
  // flush after helper exit).
  if (!stepsEqual(readAgyStepPrefix(srcDb), expectedPrefix)) {
    cleanupStaged();
    throw new AgyRevertPostCommitError("agy 退出后数据库回退校验失败，请检查会话状态");
  }

  try {
    for (const s of stagedTranscripts) {
      renameSync(s.tmp, s.path);
      s.committed = true;
    }
  } catch (err) {
    cleanupStaged();
    throw new AgyRevertPostCommitError(`agy 对话数据库已退回，但同步 transcript 失败：${err instanceof Error ? err.message : String(err)}`);
  }

  return { id: opts.sessionId, dbPath: srcDb, transcriptPath: compactPath };
}

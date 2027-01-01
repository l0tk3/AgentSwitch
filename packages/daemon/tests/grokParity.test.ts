/** Grok Parity Phase 1 (#8181): structured Simple View (`updates.jsonl` + `summary.json`), rich subagent tracking
 *  scoped to the parent's `GROK_HOME`, TUI header context meter & working token progress, cross-profile session
 *  migration (`moveGrokSession` + `rollbackGrokMove`) with Continue As / Batch Continue As rollback, and shared
 *  trusted folders across Grok profiles. */

import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, renameSync, rmSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { afterEach, describe, expect, it, vi } from "vitest";
import { mountProfiles } from "../src/api/profiles.js";
import type { ApiDeps } from "../src/api/shared.js";
import { mountTerminals, watchRecord } from "../src/api/terminals.js";
import { ExitPool } from "../src/browser/exits.js";
import { findGrokSessionInRoot, moveGrokSession, rollbackGrokMove } from "../src/profiles/context.js";
import { ProfileStore } from "../src/profiles/store.js";
import { grokFacts, grokMessages } from "../src/sessions/grok.js";
import { SessionMonitor, type SessionSources } from "../src/sessions/monitor.js";
import { readChanges, readImage, readRecord, readStep, readStepImage, recordRev } from "../src/sessions/record.js";
import { SessionSearch } from "../src/sessions/search.js";
import { grokSubagents } from "../src/sessions/subagents.js";
import { TerminalHost, type LaunchRequest } from "../src/terminals/host.js";
import { grokMeterOnScreen, grokWorkingOnScreen, screenTopRows } from "../src/terminals/screenDetect.js";
import { grokTrustFile, pretrust, sharedTrust, trustInGrokFile, trustListed, trustedElsewhere } from "../src/terminals/trustedFolders.js";

const PNG_1X1 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2ioAAAAASUVORK5CYII=";

const dirs: string[] = [];
const closers: (() => unknown)[] = [];

afterEach(async () => {
  for (const c of closers.splice(0)) await c();
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

function tmp(tag: string): string {
  const dir = mkdtempSync(join(tmpdir(), `agentswitch-grok-parity-${tag}-`));
  dirs.push(dir);
  return dir;
}

type GrokUpdate = { type: string; more: Record<string, unknown>; at: number };

function writeGrokSession(
  sessionsRoot: string,
  cwd: string,
  id: string,
  o: {
    groupName?: string;
    cwdFile?: boolean;
    summary?: Record<string, unknown> | null;
    updates: readonly (GrokUpdate | string)[];
    children?: readonly string[];
  },
): { groupDir: string; dir: string; updatesPath: string } {
  const groupName = o.groupName ?? encodeURIComponent(cwd);
  const groupDir = join(sessionsRoot, groupName);
  const dir = join(groupDir, id);
  mkdirSync(dir, { recursive: true });
  if (o.cwdFile) writeFileSync(join(groupDir, ".cwd"), `${cwd}\n`);
  if (o.summary !== null) {
    writeFileSync(
      join(dir, "summary.json"),
      JSON.stringify({
        info: { id, cwd },
        created_at: new Date(1_700_000_000_000).toISOString(),
        updated_at: new Date(1_700_000_050_000).toISOString(),
        last_active_at: new Date(1_700_000_050_000).toISOString(),
        current_model_id: "grok-4.7",
        reasoning_effort: "high",
        ...(o.summary ?? {}),
      }),
    );
  }
  const body = o.updates
    .map((u) => {
      if (typeof u === "string") return u;
      return JSON.stringify({
        timestamp: Math.floor(u.at / 1000),
        method: u.type.startsWith("hook") || u.type === "turn_completed" ? "_x.ai/session/update" : "session/update",
        params: { sessionId: id, update: { sessionUpdate: u.type, ...u.more }, _meta: { agentTimestampMs: u.at } },
      });
    })
    .join("\n") + "\n";
  const updatesPath = join(dir, "updates.jsonl");
  writeFileSync(updatesPath, body);
  for (const child of o.children ?? []) mkdirSync(join(dir, "subagents", child), { recursive: true });
  return { groupDir, dir, updatesPath };
}

const chunk = (type: "user_message_chunk" | "agent_message_chunk" | "agent_thought_chunk", text: string, at: number): GrokUpdate => ({
  type,
  more: { content: { type: "text", text } },
  at,
});

describe("Grok structured Simple View (record, step, changes, images, pagination)", () => {
  it("coalesces streaming chunks, maps built-in & MCP tools, parses diffs/plans/usage/notes, and skips malformed lines", () => {
    const root = tmp("record");
    const sessions = join(root, "sessions");
    const cwd = "/Users/u/work/proj";
    const shotPath = join(root, "shot.png");
    writeFileSync(shotPath, Buffer.from(PNG_1X1, "base64"));

    const t0 = 1_700_000_000_000;
    const { dir, updatesPath } = writeGrokSession(sessions, cwd, "grok-main-1", {
      summary: { generated_title: "Refactor auth", current_model_id: "grok-4.7", reasoning_effort: "xhigh", permission_mode: "auto" },
      updates: [
        // User turn 1 split across two chunks + inline base64 image within 2s
        chunk("user_message_chunk", "Fix login ", t0),
        { type: "user_message_chunk", more: { content: [{ type: "text", text: "bug" }, { type: "image", data: PNG_1X1, mimeType: "image/png" }] }, at: t0 + 500 },
        // Corrupt line must be skipped without breaking neighboring records
        "{not-valid-json",
        // Streaming thought coalesced into thinking item
        chunk("agent_thought_chunk", "Checking ", t0 + 1_000),
        chunk("agent_thought_chunk", "auth.ts first.", t0 + 1_100),
        // Built-in tools + updates
        { type: "tool_call", more: { toolCallId: "c-read", rawInput: { target_file: `${cwd}/src/auth.ts` }, _meta: { "x.ai/tool": { name: "read_file", kind: "read" } } }, at: t0 + 2_000 },
        { type: "tool_call_update", more: { toolCallId: "c-read", status: "completed", rawOutput: { stdout: "export const ok = true;\n" } }, at: t0 + 2_100 },
        {
          type: "tool_call",
          more: {
            toolCallId: "c-edit",
            rawInput: { file_path: `${cwd}/src/auth.ts`, old_string: "const a = 1;", new_string: "const a = 2;" },
            _meta: { "x.ai/tool": { name: "search_replace", kind: "edit" } },
          },
          at: t0 + 2_200,
        },
        {
          type: "tool_call_update",
          more: {
            toolCallId: "c-edit",
            status: "completed",
            content: [{ type: "diff", path: `${cwd}/src/auth.ts`, oldText: "line1\nconst a = 1;\nline3\n", newText: "line1\nconst a = 2;\nconst b = 3;\nline3\n" }],
          },
          at: t0 + 2_300,
        },
        {
          type: "tool_call",
          more: { toolCallId: "c-run", rawInput: { command: "npm test", description: "Run tests" }, _meta: { "x.ai/tool": { name: "run_terminal_command", kind: "execute" } } },
          at: t0 + 2_400,
        },
        { type: "tool_call_update", more: { toolCallId: "c-run", status: "in_progress", rawOutput: { stdout: "running...\n" } }, at: t0 + 2_500 },
        { type: "tool_call_update", more: { toolCallId: "c-run", status: "failed", rawOutput: { exit_code: 1 } }, at: t0 + 2_600 },
        {
          type: "tool_call",
          more: { toolCallId: "c-mcp", rawInput: { selector: "#login" }, _meta: { "x.ai/tool": { name: "browser__screenshot" } } },
          at: t0 + 2_700,
        },
        {
          type: "tool_call_update",
          more: {
            toolCallId: "c-mcp",
            status: "completed",
            content: [
              { type: "image", data: PNG_1X1, mimeType: "image/png" },
              { type: "resource_link", uri: `file://${shotPath}` },
            ],
          },
          at: t0 + 2_800,
        },
        {
          type: "tool_call",
          more: { toolCallId: "c-sub", rawInput: { description: "Audit routes", subagent_type: "research" }, _meta: { "x.ai/tool": { name: "spawn_subagent" } } },
          at: t0 + 2_900,
        },
        { type: "tool_call_update", more: { toolCallId: "c-sub", status: "completed", rawOutput: { subagent_id: "grok-sub-1" } }, at: t0 + 3_000 },
        { type: "plan", more: { entries: [{ content: "Fix auth", status: "completed" }, { content: "Add tests", status: "in_progress" }] }, at: t0 + 3_100 },
        { type: "current_mode_update", more: { currentModeId: "plan" }, at: t0 + 3_200 },
        { type: "usage_update", more: { used: 32000, size: 256000 }, at: t0 + 3_300 },
        chunk("agent_message_chunk", "Fixed ", t0 + 3_400),
        chunk("agent_message_chunk", "the auth bug.", t0 + 3_500),
        { type: "turn_completed", more: { stop_reason: "end_turn" }, at: t0 + 3_600 },
        { type: "hook_execution", more: { event_name: "post_compact" }, at: t0 + 4_000 },
        // Second user turn >= 2s later with its own image (must stay separate from turn 1)
        { type: "user_message_chunk", more: { content: [{ type: "text", text: "Check second shot" }, { type: "image", uri: `file://${shotPath}` }] }, at: t0 + 9_000 },
        { type: "turn_completed", more: { stop_reason: "cancelled" }, at: t0 + 9_500 },
      ],
    });

    const rec = readRecord("grok", updatesPath, { cwd })!;
    expect(rec).not.toBeNull();
    expect(rec.items.map((i) => i.type)).toEqual(["user", "answer", "work", "answer", "note", "user", "note"]);
    expect(rec.items[0]).toMatchObject({ type: "user", text: "Fix login bug", images: 1 });
    expect(rec.items[1]).toMatchObject({ type: "answer", text: "Checking auth.ts first.", thinking: true });
    const work = rec.items[2]!;
    expect(work.type).toBe("work");
    if (work.type === "work") {
      expect(work.steps.map((s) => s.kind)).toEqual(["read", "edit", "run", "tool", "agent"]);
      expect(work.steps[0]!.text).toBe("src/auth.ts");
      expect(work.steps[1]).toMatchObject({ kind: "edit", text: "src/auth.ts", added: 2, removed: 1 });
      // Late failed status preserves prior in-progress output as `out`
      expect(work.steps[2]).toMatchObject({ kind: "run", text: "npm test", note: "Run tests", failed: true, out: "running..." });
      expect(work.steps[3]).toMatchObject({ kind: "tool", tool: "browser · screenshot", images: 2 });
      expect(work.steps[4]).toMatchObject({ kind: "agent", text: "research · Audit routes", subagentId: "grok-sub-1" });
    }
    expect(rec.items[3]).toMatchObject({ type: "answer", text: "Fixed the auth bug." });
    expect(rec.items[4]).toMatchObject({ type: "note", text: "Compacted" });
    expect(rec.items[5]).toMatchObject({ type: "user", text: "Check second shot", images: 1 });
    expect(rec.items[6]).toMatchObject({ type: "note", text: "Interrupted" });
    expect(rec.plan).toEqual([{ text: "Fix auth", state: "done" }, { text: "Add tests", state: "doing" }]);
    expect(rec.mode).toBe("plan");
    expect(rec.usage).toEqual({ used: 32000, window: 256000, model: "grok-4.7", effort: "xhigh" });

    // `readStep` expands full command & output
    const runDetail = readStep("grok", updatesPath, { work: work.id, n: 2, cwd });
    expect(runDetail).toMatchObject({ kind: "run", text: "npm test", note: "Run tests", out: "running...", failed: true });

    // `readChanges` returns ACP diff hunks for work item
    const diffs = readChanges("grok", updatesPath, { work: work.id, cwd });
    expect(diffs).toHaveLength(1);
    expect(diffs![0]).toMatchObject({ path: "src/auth.ts", added: 2, removed: 1 });
    expect(diffs![0]!.hunks[0]!.lines).toContain("-const a = 1;");
    expect(diffs![0]!.hunks[0]!.lines).toContain("+const b = 3;");

    // `readImage` serves turn 1 & turn 2 images strictly within their own turn boundaries
    const img1 = readImage("grok", updatesPath, rec.items[0]!.id, 0);
    expect(img1?.type).toBe("image/png");
    expect(readImage("grok", updatesPath, rec.items[0]!.id, 1)).toBeNull();
    const img2 = readImage("grok", updatesPath, rec.items[5]!.id, 0);
    expect(img2?.type).toBe("image/png");

    // `readStepImage` serves both inline base64 (k=0) and file:// resource_link (k=1)
    expect(readStepImage("grok", updatesPath, { work: work.id, n: 3, k: 0, cwd })?.type).toBe("image/png");
    expect(readStepImage("grok", updatesPath, { work: work.id, n: 3, k: 1, cwd })?.type).toBe("image/png");
    expect(readStepImage("grok", updatesPath, { work: work.id, n: 3, k: 2, cwd })).toBeNull();

    // Mutating sibling `summary.json` alone invalidates `recordRev` and `RECORD_CACHE`
    const revBefore = recordRev("grok", updatesPath).rev;
    writeFileSync(
      join(dir, "summary.json"),
      JSON.stringify({ info: { id: "grok-main-1", cwd }, current_model_id: "grok-4.8", reasoning_effort: "medium" }),
    );
    const revAfter = recordRev("grok", updatesPath).rev;
    expect(revAfter).not.toBe(revBefore);
    const recAfter = readRecord("grok", updatesPath, { cwd })!;
    expect(recAfter.rev).toBe(revAfter);
    expect(recAfter.usage?.model).toBe("grok-4.8");
    expect(recAfter.usage?.effort).toBe("medium");
  });

  it("paginates cleanly with limit/before and handles slices starting at an orphan tool_call_update", () => {
    const root = tmp("paginate");
    const sessions = join(root, "sessions");
    const cwd = "/Users/u/work/pag";
    const t0 = 1_700_000_000_000;
    const updates: GrokUpdate[] = [];
    for (let i = 0; i < 6; i++) {
      updates.push(chunk("user_message_chunk", `Prompt ${i}`, t0 + i * 10_000));
      updates.push({ type: "tool_call", more: { toolCallId: `c-${i}`, rawInput: { command: `echo ${i}` }, _meta: { "x.ai/tool": { name: "run_terminal_command" } } }, at: t0 + i * 10_000 + 500 });
      updates.push({ type: "tool_call_update", more: { toolCallId: `c-${i}`, status: "completed", rawOutput: { stdout: `${i}\n` } }, at: t0 + i * 10_000 + 700 });
      updates.push(chunk("agent_message_chunk", `Answer ${i}`, t0 + i * 10_000 + 1_000));
    }
    const { updatesPath } = writeGrokSession(sessions, cwd, "grok-pag", { updates });

    const page1 = readRecord("grok", updatesPath, { cwd, limit: 4 })!;
    expect(page1.more).toBe(true);
    expect(page1.items).toHaveLength(4);
    expect(page1.usage?.model).toBe("grok-4.7");

    const page2 = readRecord("grok", updatesPath, { cwd, limit: 4, before: page1.cursor })!;
    expect(page2.items).toHaveLength(4);
    expect(page2.usage).toBeNull();
    expect(page2.mode).toBeNull();
    expect(page2.plan).toEqual([]);
    expect(Number(page2.items.at(-1)!.id.split(".")[0])).toBeLessThan(Number(page1.items[0]!.id.split(".")[0]));

    // Orphan `tool_call_update` with no preceding `tool_call` in slice still builds a valid work step
    const orphanFile = join(root, "orphan.jsonl");
    writeFileSync(
      orphanFile,
      JSON.stringify({
        timestamp: 1700000001,
        params: {
          update: {
            sessionUpdate: "tool_call_update",
            toolCallId: "orphan-1",
            kind: "execute",
            title: "run_terminal_command",
            status: "completed",
            rawOutput: { stdout: "ok\n" },
          },
          _meta: { agentTimestampMs: t0 },
        },
      }) + "\n",
    );
    const orphanRec = readRecord("grok", orphanFile, { cwd })!;
    expect(orphanRec.items).toHaveLength(1);
    expect(orphanRec.items[0]!.type).toBe("work");
  });

  it("handles metadata mid-stream, failed/multi-update diffs, empty callId base64 step images, and sub-ms/rename summary rev (#8244/#8245/#8246)", () => {
    const root = tmp("audit-record");
    const sessions = join(root, "sessions");
    const cwd = "/project";
    const t0 = 1_700_000_000_000;
    const { dir, updatesPath } = writeGrokSession(sessions, cwd, "grok-edge", {
      updates: [
        chunk("user_message_chunk", "Do edits", t0),
        // Interleaved metadata must NOT split streaming text chunks (#8246 ①)
        chunk("agent_message_chunk", "Hello ", t0 + 100),
        { type: "usage_update", more: { used: 1000, size: 256000 }, at: t0 + 120 },
        { type: "current_mode_update", more: { currentModeId: "auto" }, at: t0 + 140 },
        chunk("agent_message_chunk", "world!", t0 + 160),
        // Failed & cancelled/rejected/denied edits without ACP diff must NOT leak rawInput patch into Changes (#8244 ②, #8250 ②)
        { type: "tool_call", more: { toolCallId: "e-fail", rawInput: { file_path: `${cwd}/fail.ts`, old_string: "a", new_string: "b" }, _meta: { "x.ai/tool": { name: "search_replace" } } }, at: t0 + 200 },
        { type: "tool_call_update", more: { toolCallId: "e-fail", status: "failed" }, at: t0 + 210 },
        { type: "tool_call", more: { toolCallId: "e-cancel", rawInput: { file_path: `${cwd}/cancel.ts`, old_string: "a", new_string: "b" }, _meta: { "x.ai/tool": { name: "search_replace" } } }, at: t0 + 220 },
        { type: "tool_call_update", more: { toolCallId: "e-cancel", status: "rejected" }, at: t0 + 230 },
        // Multi-update ACP diffs on one toolCallId keep distinct files & dedupe same file (#8244 ②)
        { type: "tool_call", more: { toolCallId: "e-multi", rawInput: { file_path: `${cwd}/a.ts` }, _meta: { "x.ai/tool": { name: "search_replace" } } }, at: t0 + 300 },
        { type: "tool_call_update", more: { toolCallId: "e-multi", status: "in_progress", content: [{ type: "diff", path: `${cwd}/a.ts`, oldText: "1\n", newText: "2\n" }] }, at: t0 + 310 },
        { type: "tool_call_update", more: { toolCallId: "e-multi", status: "in_progress", content: [{ type: "diff", path: `${cwd}/b.ts`, oldText: "3\n", newText: "4\n" }] }, at: t0 + 320 },
        { type: "tool_call_update", more: { toolCallId: "e-multi", status: "completed", content: [{ type: "diff", path: `${cwd}/a.ts`, oldText: "1\n", newText: "2b\n" }] }, at: t0 + 330 },
        // Empty callId with inline base64 image must remain readable via readStepImage (#8246 ④)
        { type: "tool_call_update", more: { title: "snap", status: "completed", content: [{ type: "image", data: PNG_1X1, mimeType: "image/png" }] }, at: t0 + 400 },
        // User image split across interleaved metadata update remains readable via readImage (#8250 ②)
        chunk("user_message_chunk", "Look at this", t0 + 5_000),
        { type: "usage_update", more: { used: 1200, size: 256000 }, at: t0 + 5_050 },
        { type: "user_message_chunk", more: { content: { type: "image", data: PNG_1X1, mimeType: "image/png" } }, at: t0 + 5_100 },
      ],
    });

    const rec = readRecord("grok", updatesPath, { cwd })!;
    const answers = rec.items.filter((i) => i.type === "answer");
    expect(answers).toHaveLength(1);
    expect(answers[0]!.type === "answer" && answers[0]!.text).toBe("Hello world!");

    const work = rec.items.find((i) => i.type === "work")!;
    expect(readChanges("grok", updatesPath, { work: work.id, cwd })?.map((f) => f.path)).toEqual(["a.ts", "b.ts"]);
    expect(readChanges("grok", updatesPath, { cwd })?.map((f) => f.path)).toEqual([]);
    expect(readStepImage("grok", updatesPath, { work: work.id, n: 3, k: 0, cwd })?.type).toBe("image/png");
    const lastUser = rec.items.at(-1)!;
    expect(lastUser).toMatchObject({ type: "user", images: 1 });
    expect(readImage("grok", updatesPath, lastUser.id, 0)?.type).toBe("image/png");

    // Sub-millisecond mtime change and atomic same-mtime rename must both change recordRev and trigger watchRecord (#8245)
    const sum = join(dir, "summary.json");
    const tSec = 1_700_000_000;
    writeFileSync(sum, JSON.stringify({ current_model_id: "grok-1" }));
    utimesSync(sum, tSec, tSec);
    const rev1 = recordRev("grok", updatesPath).rev;

    writeFileSync(sum, JSON.stringify({ current_model_id: "grok-2" }));
    utimesSync(sum, tSec + 0.0003, tSec + 0.0003);
    const rev2 = recordRev("grok", updatesPath).rev;
    expect(rev2).not.toBe(rev1);

    const tmpSum = `${sum}.tmp`;
    writeFileSync(tmpSum, JSON.stringify({ current_model_id: "grok-3" }));
    utimesSync(tmpSum, tSec + 0.0003, tSec + 0.0003);
    renameSync(tmpSum, sum);
    const rev3 = recordRev("grok", updatesPath).rev;
    expect(rev3).not.toBe(rev2);

    const events: string[] = [];
    vi.useFakeTimers();
    const off = watchRecord(
      { get: () => ({ agentSessionId: "grok-edge", harness: "grok" }), recordFileOf: () => updatesPath } as unknown as Parameters<typeof watchRecord>[0],
      { locate: () => updatesPath } as unknown as Parameters<typeof watchRecord>[1],
      "term-1",
      (r) => events.push(r),
      50,
    );
    try {
      writeFileSync(sum, JSON.stringify({ current_model_id: "grok-4" }));
      utimesSync(sum, tSec + 0.0006, tSec + 0.0006);
      vi.advanceTimersByTime(150);
      expect(events).toHaveLength(2);
    } finally {
      off();
      vi.useRealTimers();
    }

    // Empty-text agent_message_chunk / agent_thought_chunk between user text & image does not break readImage (#8257)
    for (const midKind of ["agent_message_chunk", "agent_thought_chunk"] as const) {
      const { updatesPath: imgPath } = writeGrokSession(sessions, cwd, `grok-empty-${midKind}`, {
        updates: [
          chunk("user_message_chunk", "See pic", t0),
          { type: midKind, more: { content: { type: "text", text: "" } }, at: t0 + 50 },
          { type: "user_message_chunk", more: { content: { type: "image", data: PNG_1X1, mimeType: "image/png" } }, at: t0 + 100 },
        ],
      });
      const r = readRecord("grok", imgPath, { cwd })!;
      expect(r.items).toHaveLength(1);
      expect(r.items[0]).toMatchObject({ type: "user", images: 1 });
      expect(readImage("grok", imgPath, r.items[0]!.id, 0)?.type).toBe("image/png");
    }
  });

  it("applies Grok 1.0.122 rewind_marker across readRecord, pagination, readStep, readChanges, images, facts, messages, and search (#8267/#8270)", async () => {
    const root = tmp("grok-rewind");
    const sessions = join(root, "sessions");
    const cwd = "/demo";
    const t0 = 1_798_781_606_000;
    const uChunk = (text: string, promptIndex: number, at: number): GrokUpdate => ({
      type: "user_message_chunk",
      more: { content: { type: "text", text }, _meta: { modelId: "qa8265", promptIndex } },
      at,
    });

    const beforeRewindUpdates: GrokUpdate[] = [
      uChunk("QAONE first prompt", 0, t0),
      { type: "tool_call", more: { toolCallId: "c1", rawInput: { file_path: `${cwd}/note.txt`, old_string: "v0", new_string: "v1" }, _meta: { "x.ai/tool": { name: "search_replace" } } }, at: t0 + 1_000 },
      { type: "tool_call_update", more: { toolCallId: "c1", status: "completed", content: [{ type: "diff", path: `${cwd}/note.txt`, oldText: "v0\n", newText: "v1\n" }] }, at: t0 + 1_500 },
      chunk("agent_message_chunk", "ACKONE reply.", t0 + 2_000),
      { type: "turn_completed", more: { stop_reason: "end_turn" }, at: t0 + 2_500 },
      uChunk("QATWO second prompt", 1, t0 + 10_000),
      chunk("agent_message_chunk", "ACKTWO reply.", t0 + 11_000),
      { type: "turn_completed", more: { stop_reason: "end_turn" }, at: t0 + 11_500 },
      // Turn 2 (to be rewound): edits note.txt + attaches user image + step image
      { type: "user_message_chunk", more: { content: [{ type: "text", text: "QATHREE doomed prompt" }, { type: "image", data: PNG_1X1, mimeType: "image/png" }], _meta: { modelId: "qa8265", promptIndex: 2 } }, at: t0 + 20_000 },
      { type: "tool_call", more: { toolCallId: "c2", rawInput: { file_path: `${cwd}/note.txt`, old_string: "v1", new_string: "v2" }, _meta: { "x.ai/tool": { name: "search_replace" } } }, at: t0 + 21_000 },
      {
        type: "tool_call_update",
        more: {
          toolCallId: "c2",
          status: "completed",
          content: [
            { type: "diff", path: `${cwd}/note.txt`, oldText: "v1\n", newText: "v2\n" },
            { type: "image", data: PNG_1X1, mimeType: "image/png" },
          ],
        },
        at: t0 + 21_500,
      },
      chunk("agent_message_chunk", "ACKTHREE doomed reply.", t0 + 22_000),
      { type: "turn_completed", more: { stop_reason: "end_turn" }, at: t0 + 22_500 },
    ];

    const { updatesPath } = writeGrokSession(sessions, cwd, "grok-rw", {
      summary: { generated_title: "" },
      updates: beforeRewindUpdates,
    });
    const recBefore = readRecord("grok", updatesPath, { cwd })!;
    const worksBefore = recBefore.items.filter((i) => i.type === "work");
    const survivingWork = worksBefore[0]!.id;
    const doomedWork = worksBefore[1]!.id;
    const doomedUser = recBefore.items.filter((i) => i.type === "user")[2]!.id;
    expect(readStep("grok", updatesPath, { cwd, work: doomedWork, n: 0 })?.kind).toBe("edit");
    expect(readImage("grok", updatesPath, doomedUser, 0)?.type).toBe("image/png");
    expect(readStepImage("grok", updatesPath, { cwd, work: doomedWork, n: 0, k: 0 })?.type).toBe("image/png");

    // 1) Rewind marker (target_prompt_index: 2) without continuation yet
    const rewindOnly: GrokUpdate[] = [
      ...beforeRewindUpdates,
      { type: "rewind_marker", more: { target_prompt_index: 2 }, at: t0 + 30_000 },
    ];
    writeGrokSession(sessions, cwd, "grok-rw", { summary: { generated_title: "" }, updates: rewindOnly });

    const recMid = readRecord("grok", updatesPath, { cwd })!;
    expect(recMid.items.filter((i) => i.type === "user").map((i) => i.text.split(" ")[0])).toEqual(["QAONE", "QATWO"]);
    expect(readStep("grok", updatesPath, { cwd, work: doomedWork, n: 0 })).toBeNull();
    expect(readChanges("grok", updatesPath, { cwd, work: doomedWork })).toBeNull();
    expect(readImage("grok", updatesPath, doomedUser, 0)).toBeNull();
    expect(readStepImage("grok", updatesPath, { cwd, work: doomedWork, n: 0, k: 0 })).toBeNull();
    // Surviving work from turn 0 stays readable, while latest turn (turn 1) has no changes
    expect(readStep("grok", updatesPath, { cwd, work: survivingWork, n: 0 })?.kind).toBe("edit");
    expect(readChanges("grok", updatesPath, { cwd, work: survivingWork })?.map((f) => f.path)).toEqual(["note.txt"]);
    expect(readChanges("grok", updatesPath, { cwd })).toEqual([]);
    expect(grokFacts(updatesPath, t0 + 30_000)).toMatchObject({ title: "QAONE first prompt", lastText: "ACKTWO reply." });
    expect(grokMessages(updatesPath, 20).map((m) => m.text)).not.toContain("QATHREE doomed prompt");

    // 2) Continue after rewind reusing promptIndex: 2 + paginate across the rewind gap
    const continued: GrokUpdate[] = [
      ...rewindOnly,
      uChunk("QAFOUR new branch", 2, t0 + 40_000),
      chunk("agent_message_chunk", "ACKFOUR new reply.", t0 + 41_000),
      { type: "turn_completed", more: { stop_reason: "end_turn" }, at: t0 + 41_500 },
    ];
    writeGrokSession(sessions, cwd, "grok-rw", { summary: { generated_title: "" }, updates: continued });

    const fullAfter = readRecord("grok", updatesPath, { cwd, limit: 20 })!;
    expect(fullAfter.items.filter((i) => i.type === "user").map((i) => i.text.split(" ")[0])).toEqual(["QAONE", "QATWO", "QAFOUR"]);
    expect(readStep("grok", updatesPath, { cwd, work: doomedWork, n: 0 })).toBeNull();
    expect(readChanges("grok", updatesPath, { cwd, work: doomedWork })).toBeNull();

    // Paginate 2 items at a time across the rewind gap and verify exact reassembly
    let page = readRecord("grok", updatesPath, { cwd, limit: 2 })!;
    const collected = [...page.items];
    for (let guard = 0; guard < 10 && page.more; guard++) {
      page = readRecord("grok", updatesPath, { cwd, limit: 2, before: page.cursor })!;
      collected.unshift(...page.items);
    }
    expect(page.more).toBe(false);
    expect(collected).toEqual(fullAfter.items);

    // Search drops rewound branch and finds new branch
    const monitor = new SessionMonitor({
      claudeProjects: join(root, "none-c"),
      codexSessions: join(root, "none-x"),
      opencodeDb: join(root, "none.db"),
      grokSessions: sessions,
      excluded: [],
    });
    const search = new SessionSearch(monitor);
    expect(await search.search("doomed")).toEqual([]);
    expect((await search.search("QAFOUR")).map((h) => h.id)).toEqual(["grok-rw"]);

    // 3) Rewind to 0 + >512 KiB dead tail + new prompt 0 resolves live title & lastText cleanly
    const hugeDead = "D".repeat(600_000);
    const { updatesPath: zeroPath } = writeGrokSession(sessions, cwd, "grok-rw-zero", {
      summary: { generated_title: "" },
      updates: [
        uChunk("OLDZERO", 0, t0),
        chunk("agent_message_chunk", hugeDead, t0 + 1_000),
        { type: "rewind_marker", more: { target_prompt_index: 0 }, at: t0 + 2_000 },
        uChunk("NEWZERO title", 0, t0 + 3_000),
        chunk("agent_message_chunk", "NEWZERO reply", t0 + 4_000),
      ],
    });
    const zeroRec = readRecord("grok", zeroPath, { cwd })!;
    expect(zeroRec.items.map((i) => i.type)).toEqual(["user", "answer"]);
    expect(zeroRec.items[0]!.type === "user" && zeroRec.items[0]!.text).toBe("NEWZERO title");
    expect(zeroRec.more).toBe(false);
    expect(grokFacts(zeroPath, t0 + 4_000)).toMatchObject({ title: "NEWZERO title", lastText: "NEWZERO reply" });

    // 4) Literal "rewind_marker" text inside a normal message does not trigger a false rewind
    const { updatesPath: litPath } = writeGrokSession(sessions, cwd, "grok-literal-rw", {
      updates: [
        uChunk("Explain rewind_marker in updates.jsonl", 0, t0),
        chunk("agent_message_chunk", "rewind_marker trims prompts", t0 + 1_000),
      ],
    });
    expect(readRecord("grok", litPath, { cwd })!.items).toHaveLength(2);
  });
});

describe("Grok subagents (status/activity, multi-turn, cross-profile isolation, monitor routes)", () => {
  it("tracks running/error/done, avoids stale running status, and isolates strictly to parent GROK_HOME (#8208)", () => {
    const root = tmp("subagents");
    const homeA = join(root, "profile-a", "sessions");
    const homeB = join(root, "profile-b", "sessions");
    const cwd = "/Users/u/work/app";
    const now = 1_700_000_100_000;

    const parent = writeGrokSession(homeA, cwd, "parent-1", {
      updates: [chunk("user_message_chunk", "Run subagents", now - 20_000)],
      children: ["sub-run", "sub-err", "sub-stale", "sub-only-in-b"],
    });
    // Running subagent: Turn 1 completed, Turn 2 has in-flight tool_call
    writeGrokSession(homeA, cwd, "sub-run", {
      summary: { session_kind: "subagent", agent_name: "explorer", generated_title: "Scan repo", updated_at: new Date(now - 2_000).toISOString() },
      updates: [
        chunk("user_message_chunk", "Step 1", now - 15_000),
        chunk("agent_message_chunk", "Done step 1", now - 14_000),
        { type: "turn_completed", more: { stop_reason: "end_turn" }, at: now - 13_000 },
        chunk("user_message_chunk", "Step 2", now - 3_000),
        { type: "tool_call", more: { toolCallId: "t2", rawInput: { command: "git status" }, _meta: { "x.ai/tool": { name: "run_terminal_command" } } }, at: now - 2_000 },
      ],
    });
    // Error subagent: earlier assistant text must NOT overwrite turn_completed error summary
    writeGrokSession(homeA, cwd, "sub-err", {
      summary: { session_kind: "subagent", agent_name: "reviewer", updated_at: new Date(now - 5_000).toISOString() },
      updates: [
        chunk("user_message_chunk", "Check diff", now - 10_000),
        chunk("agent_message_chunk", "Starting review...", now - 8_000),
        { type: "tool_call", more: { toolCallId: "e1", rawInput: { file_path: `${cwd}/a.ts`, old_string: "x", new_string: "y" }, _meta: { "x.ai/tool": { name: "search_replace" } } }, at: now - 7_000 },
        { type: "tool_call_update", more: { toolCallId: "e1", status: "completed", content: [{ type: "diff", path: `${cwd}/a.ts`, oldText: "x\n", newText: "y\n" }] }, at: now - 6_500 },
        { type: "turn_completed", more: { stop_reason: "error", error: "429 Too Many Requests" }, at: now - 5_000 },
      ],
    });
    // Stale orphaned subagent (no turn_completed, 20 minutes old > BUSY_LIVE_MS -> must NOT stay stuck as running)
    const stale = writeGrokSession(homeA, cwd, "sub-stale", {
      summary: { session_kind: "subagent", updated_at: new Date(now - 1_200_000).toISOString(), last_active_at: new Date(now - 1_200_000).toISOString() },
      updates: [
        chunk("user_message_chunk", "Old task", now - 1_201_000),
        { type: "tool_call", more: { toolCallId: "s1", rawInput: { command: "sleep 1" }, _meta: { "x.ai/tool": { name: "run_terminal_command" } } }, at: now - 1_200_000 },
      ],
    });
    // Backdate mtime so statSync reflects age
    const staleTime = new Date(now - 1_200_000);
    utimesSync(stale.updatesPath, staleTime, staleTime);

    // Subagent existing ONLY in Profile B with colliding ID must NEVER be resolved by Profile A's parent!
    writeGrokSession(homeB, cwd, "sub-only-in-b", {
      summary: { session_kind: "subagent", generated_title: "Secret Profile B subagent" },
      updates: [chunk("user_message_chunk", "secret", now - 1_000)],
    });

    const resolved = grokSubagents(parent.updatesPath, [homeA, homeB], "parent-1", cwd, now, true);
    expect(resolved.map((r) => r.info.id).sort()).toEqual(["sub-err", "sub-run", "sub-stale"]);
    const byId = new Map(resolved.map((r) => [r.info.id, r.info]));
    expect(byId.get("sub-run")).toMatchObject({
      status: "running",
      type: "explorer",
      name: "Scan repo",
      activity: { tool: "run_terminal_command", target: "git status" },
    });
    expect(byId.get("sub-err")).toMatchObject({
      status: "error",
      type: "reviewer",
      summary: "429 Too Many Requests",
    });
    expect(byId.get("sub-stale")!.status).toBe("done");

    // SessionMonitor subagentRecord / subagentStep / subagentChanges work on verified descendants & reject outsiders
    const sources: SessionSources = {
      claudeProjects: join(root, "none-c"),
      codexSessions: join(root, "none-x"),
      opencodeDb: join(root, "none.db"),
      grokSessions: homeA,
      grokProfileSessions: () => [homeB],
      excluded: [],
    };
    const monitor = new SessionMonitor(sources, () => now);
    const subRec = monitor.subagentRecord("grok", "parent-1", "sub-err")!;
    expect(subRec).not.toBeNull();
    const subWork = subRec.record.items.find((i) => i.type === "work")!;
    expect(monitor.subagentStep("grok", "parent-1", "sub-err", subWork.id, 0)).toMatchObject({ kind: "edit", text: "a.ts" });
    expect(monitor.subagentChanges("grok", "parent-1", "sub-err", subWork.id)).toEqual([
      expect.objectContaining({ path: "a.ts", added: 1, removed: 1 }),
    ]);
    // Outsider in Profile B cannot be read through parent-1
    expect(monitor.subagentRecord("grok", "parent-1", "sub-only-in-b")).toBeNull();

    // Array content blocks & cancelled/rejected tool updates clear inFlight (#8246 ②)
    const parent2 = writeGrokSession(homeA, cwd, "parent-2", {
      updates: [chunk("user_message_chunk", "Parent 2", now - 5_000)],
      children: ["sub-arr"],
    });
    writeGrokSession(homeA, cwd, "sub-arr", {
      summary: { session_kind: "subagent", updated_at: new Date(now - 1_000).toISOString() },
      updates: [
        { type: "user_message_chunk", more: { content: [{ type: "text", text: "Array prompt title" }] }, at: now - 4_000 },
        { type: "tool_call", more: { toolCallId: "tc-cancel", rawInput: { command: "rm -rf /tmp/x" }, _meta: { "x.ai/tool": { name: "run_terminal_command" } } }, at: now - 3_000 },
        { type: "tool_call_update", more: { toolCallId: "tc-cancel", status: "cancelled" }, at: now - 2_000 },
        { type: "agent_message_chunk", more: { content: [{ type: "text", text: "Cancelled cleanly" }] }, at: now - 1_500 },
      ],
    });
    const res2 = grokSubagents(parent2.updatesPath, [homeA], "parent-2", cwd, now, true);
    expect(res2).toHaveLength(1);
    expect(res2[0]!.info).toMatchObject({
      id: "sub-arr",
      name: "Array prompt title",
      summary: "Cancelled cleanly",
      status: "running",
    });
    expect(res2[0]!.info.activity).toBeUndefined();
  });
});

describe("Grok TUI context meter & turn progress (screenDetect + live TerminalHost)", () => {
  it("parses real Grok 1.0.77/1.0.92 header bar and working row while ignoring chat body text", () => {
    const top = ["  /p/t/c/-/4/s/grokprobe/trustme   24K / 256K │ [Dashboard]", "  body line"];
    expect(grokMeterOnScreen(top, 1234)).toEqual({
      context: { percent: 9.375, used: 24_000, window: 256_000 },
      limits: [],
      at: 1234,
    });
    // Row 5 (index 4) is outside top 4 rows -> ignored so body text cannot spoof context fill
    expect(grokMeterOnScreen(["a", "b", "c", "d", "  200K / 256K │ [Dashboard]"], 1234)).toBeNull();

    expect(grokWorkingOnScreen(["   ◆ Remove probe-file.txt as requested… 1.5s   10s ⇣24.0k [↓][stop]"])).toEqual({
      tokens: 24_000,
      way: "down",
    });
    expect(grokWorkingOnScreen(["   ◆ Remove probe-file.txt… 0.0s   17.3k ⇣17.3k [↓][stop]"])).toEqual({
      tokens: 17_300,
      way: "down",
    });
    expect(grokWorkingOnScreen(["   ◆ Uploading… 0.5s ⇡1.5k [↓][stop]"])).toEqual({
      tokens: 1_500,
      way: "up",
    });
    expect(grokWorkingOnScreen(["  just a line mentioning 24.0k tokens"])).toBeNull();
  });

  it("parses Grok 1.0.122 spinner and tool rows with a single stop control (#8265/#8268)", () => {
    expect(grokWorkingOnScreen(["    ⠦ Waiting for response… 0.0s       0.0s ⇣1.33k [stop]"])).toEqual({ tokens: 1_330, way: "down" });
    expect(grokWorkingOnScreen(["    ⠋ Responding… 2.0s       13s ⇣24.5k [stop]"])).toEqual({ tokens: 24_500, way: "down" });
    expect(grokWorkingOnScreen(["    ◆ Running Edit note.txt 1.6s       5.3s ⇣24.5k [stop]"])).toEqual({ tokens: 24_500, way: "down" });
    expect(grokWorkingOnScreen(["  ◆ in a message ⇣24.5k [stop]", "Responding… 2.0s 13s ⇣24.5k [stop]", "⠋ Reply 13s ⇣24.5k"])).toBeNull();
  });

  it("emits live meter and progress SSE events from a Grok terminal on TerminalHost", async () => {
    const cwd = tmp("host-cwd");
    const host = new TerminalHost({
      launcher: () => ({
        file: "/bin/sh",
        args: [
          "-c",
          // Draw top header bar on row 1 and working row on row 3, then stay open briefly
          `printf '\\033[2J\\033[1;1H  /p/grok   48K / 256K │ [Dashboard]\\033[3;1H   ◆ Editing files… 1.2s   8s ⇣12.5k [↓][stop]\\r\\n'; sleep 5`,
        ],
        env: { PATH: "/usr/bin:/bin", TERM: "xterm-256color" },
        hooks: true,
      }),
      progressLookMs: 30,
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "grok", cwd, cols: 100, rows: 12 });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const events: { type: string; [k: string]: unknown }[] = [];
    const unsub = host.subscribe(info.id, null, (ev) => events.push(ev as { type: string; [k: string]: unknown }));
    closers.push(unsub);

    // Enter working state so progressLooks triggers
    await host.hook(info.id, token, { event: "UserPromptSubmit", payload: { prompt: "hi" } });

    const waitUntil = async (fn: () => boolean, ms = 2500) => {
      const end = Date.now() + ms;
      while (Date.now() < end) {
        if (fn()) return;
        await new Promise((r) => setTimeout(r, 25));
      }
      throw new Error("timed out waiting for event");
    };

    await waitUntil(() => events.some((e) => e.type === "meter") && events.some((e) => e.type === "progress"));
    const meterEv = events.find((e) => e.type === "meter")!;
    expect(meterEv.meter).toMatchObject({ context: { used: 48_000, window: 256_000, percent: 18.75 } });
    const progEv = events.find((e) => e.type === "progress")!;
    expect(progEv.progress).toEqual({ tokens: 12_500, way: "down" });

    // Stop hook also reads updated header immediately
    await host.hook(info.id, token, { event: "Stop", payload: { last_assistant_message: "done" } });
    expect(host.get(info.id)?.meter?.context).toEqual({ used: 48_000, window: 256_000, percent: 18.75 });
  });

  it("bounds screenTopRows strictly to the physical top 4 rows so body lines below blank top rows cannot spoof meter (#8246 ③)", () => {
    const fakeTerm = {
      rows: 14,
      cols: 80,
      buffer: {
        active: {
          baseY: 0,
          getLine: (y: number) => ({
            getCell: (x: number) => {
              const text = y === 11 ? "  /spoof   200K / 256K │ [Dashboard]" : "";
              return {
                getChars: () => (x < text.length ? text[x]! : ""),
                getWidth: () => 1,
                isDim: () => false,
                isFgPalette: () => false,
                isFgRGB: () => false,
                getFgColor: () => 0,
              };
            },
          }),
        },
      },
    };
    const top = screenTopRows(fakeTerm as unknown as Parameters<typeof screenTopRows>[0], 4);
    expect(top).toEqual([]);
    expect(grokMeterOnScreen(top, 1234)).toBeNull();
  });
});

describe("Grok cross-profile migration, Continue As, and Batch Continue As (#8208, #8209)", () => {
  it("moves nested recursive subagents + .cwd across groups, rolls back cleanly, and fails closed on conflicts/symlinks", () => {
    const root = tmp("move");
    const srcRoot = join(root, "src", "sessions");
    const dstRoot = join(root, "dst", "sessions");
    const cwdMain = "/Users/u/work/main";
    const cwdSub = "/Users/u/work/other";

    // Parent -> Child (different cwd group) -> Grandchild (same group as child)
    const parent = writeGrokSession(srcRoot, cwdMain, "p-1", {
      groupName: "hash-main",
      cwdFile: true,
      updates: [chunk("user_message_chunk", "main", 1_000)],
      children: ["c-1"],
    });
    const child = writeGrokSession(srcRoot, cwdSub, "c-1", {
      groupName: "hash-sub",
      cwdFile: true,
      summary: { session_kind: "subagent" },
      updates: [chunk("user_message_chunk", "child", 2_000)],
      children: ["gc-1"],
    });
    const grandchild = writeGrokSession(srcRoot, cwdSub, "gc-1", {
      groupName: "hash-sub",
      summary: { session_kind: "subagent" },
      updates: [chunk("user_message_chunk", "grandchild", 3_000)],
    });

    // Target conflict on nested grandchild fails closed BEFORE moving anything
    const conflictGc = join(dstRoot, "hash-sub", "gc-1");
    mkdirSync(conflictGc, { recursive: true });
    expect(() => moveGrokSession(parent.updatesPath, dstRoot)).toThrow(/already has/);
    expect(existsSync(parent.dir)).toBe(true);
    expect(existsSync(child.dir)).toBe(true);
    expect(existsSync(grandchild.dir)).toBe(true);
    rmSync(dstRoot, { recursive: true, force: true });

    // Happy move: parent + child + grandchild + both `.cwd` files move together
    const moved = moveGrokSession(parent.updatesPath, dstRoot);
    expect(moved.items).toHaveLength(3);
    expect(existsSync(parent.dir)).toBe(false);
    expect(existsSync(child.dir)).toBe(false);
    expect(existsSync(grandchild.dir)).toBe(false);
    expect(existsSync(join(dstRoot, "hash-main", "p-1", "updates.jsonl"))).toBe(true);
    expect(existsSync(join(dstRoot, "hash-sub", "c-1", "updates.jsonl"))).toBe(true);
    expect(existsSync(join(dstRoot, "hash-sub", "gc-1", "updates.jsonl"))).toBe(true);
    expect(readFileSync(join(dstRoot, "hash-main", ".cwd"), "utf8").trim()).toBe(cwdMain);
    expect(readFileSync(join(dstRoot, "hash-sub", ".cwd"), "utf8").trim()).toBe(cwdSub);

    // Rollback restores all 3 sessions to source and cleans newly created `.cwd` & empty group dirs at dst
    rollbackGrokMove(moved);
    expect(existsSync(parent.updatesPath)).toBe(true);
    expect(existsSync(child.updatesPath)).toBe(true);
    expect(existsSync(grandchild.updatesPath)).toBe(true);
    expect(existsSync(join(dstRoot, "hash-main"))).toBe(false);
    expect(existsSync(join(dstRoot, "hash-sub"))).toBe(false);

    // Symlink inside session directory is rejected fail-closed without mutating anything
    const secretFile = join(root, "secret.txt");
    writeFileSync(secretFile, "secret");
    symlinkSync(secretFile, join(parent.dir, "leak.txt"));
    expect(() => moveGrokSession(parent.updatesPath, dstRoot)).toThrow(/symlink/);
    expect(existsSync(parent.updatesPath)).toBe(true);
    rmSync(join(parent.dir, "leak.txt"));

    // Symlinked `.cwd` is rejected fail-closed
    rmSync(join(parent.groupDir, ".cwd"));
    symlinkSync(secretFile, join(parent.groupDir, ".cwd"));
    expect(() => moveGrokSession(parent.updatesPath, dstRoot)).toThrow(/\.cwd/);
    expect(existsSync(parent.updatesPath)).toBe(true);

    // `findGrokSessionInRoot` rejects path traversal & symlinks (including symlinked source root, #8242 ①)
    expect(findGrokSessionInRoot(srcRoot, "../evil")).toBeNull();
    expect(findGrokSessionInRoot(srcRoot, "p-1")).toBe(parent.updatesPath);
    const symSessions = join(root, "sym-sessions");
    symlinkSync(srcRoot, symSessions, "dir");
    expect(findGrokSessionInRoot(symSessions, "p-1")).toBeNull();
    expect(() => moveGrokSession(join(symSessions, "hash-main", "p-1", "updates.jsonl"), dstRoot)).toThrow();
    rmSync(symSessions);
    // Restore regular `.cwd` for subsequent conflict checks
    rmSync(join(parent.groupDir, ".cwd"));
    writeFileSync(join(parent.groupDir, ".cwd"), `${cwdMain}\n`);

    // Cross-group target ID collision & conflicting `.cwd` fail closed (#8242 ③)
    writeGrokSession(dstRoot, "/Users/u/work/other-place", "p-1", { groupName: "archive", updates: [chunk("user_message_chunk", "dup", 1_000)] });
    expect(() => moveGrokSession(parent.updatesPath, dstRoot)).toThrow(/already has/);
    expect(existsSync(parent.updatesPath)).toBe(true);
    rmSync(dstRoot, { recursive: true, force: true });

    writeGrokSession(dstRoot, "/Users/u/work/different", "other-1", { groupName: "hash-main", cwdFile: true, updates: [chunk("user_message_chunk", "x", 1_000)] });
    expect(() => moveGrokSession(parent.updatesPath, dstRoot)).toThrow(/\.cwd conflicts/);
    expect(existsSync(parent.updatesPath)).toBe(true);
    rmSync(dstRoot, { recursive: true, force: true });

    // Chain exceeding depth 16 fails closed intact without splitting (#8242 ②)
    const deepSrc = join(root, "deep-src", "sessions");
    const deepDst = join(root, "deep-dst", "sessions");
    const chain = Array.from({ length: 18 }, (_, i) =>
      writeGrokSession(deepSrc, cwdMain, `item${i}`, {
        groupName: "main",
        updates: [chunk("user_message_chunk", `n${i}`, 1_000 + i)],
        ...(i < 17 ? { children: [`item${i + 1}`] } : {}),
      }),
    );
    expect(() => moveGrokSession(chain[0]!.updatesPath, deepDst)).toThrow(/depth limit/);
    expect(chain.every((c) => existsSync(c.updatesPath))).toBe(true);

    // Dangling subagent reference in source must still collide against an unrelated target session with that ID (#8250 ①)
    const dangleSrc = join(root, "dangle-src", "sessions");
    const dangleDst = join(root, "dangle-dst", "sessions");
    const dParent = writeGrokSession(dangleSrc, cwdMain, "dp-1", {
      groupName: "main",
      updates: [chunk("user_message_chunk", "p", 1_000)],
      children: ["lost-sub"],
    });
    writeGrokSession(dangleDst, cwdSub, "lost-sub", { groupName: "side", updates: [chunk("user_message_chunk", "unrelated", 1_000)] });
    expect(() => moveGrokSession(dParent.updatesPath, dangleDst)).toThrow(/already has/);
    expect(existsSync(dParent.updatesPath)).toBe(true);

    // Rollback must throw when moved target disappeared and source was not restored (#8242 ④)
    const movedForLoss = moveGrokSession(parent.updatesPath, dstRoot);
    rmSync(movedForLoss.items[0]!.to, { recursive: true, force: true });
    expect(() => rollbackGrokMove(movedForLoss)).toThrow(/missing during rollback/);
  });

  it("isolates Continue As source to previousProfile GROK_HOME, supports single & batch Continue As, and rolls back on batch startup timeout (#8208)", async () => {
    const root = tmp("http-continue");
    const userHome = join(root, "user");
    const home = join(root, "as");
    const workdir = join(root, "project");
    mkdirSync(workdir, { recursive: true });
    const store = new ProfileStore({ home, userHome, now: () => 1_000 });
    const pA = store.create("grok", "Alpha", "subscription");
    const pB = store.create("grok", "Beta", "subscription");
    const pC = store.create("grok", "Gamma", "subscription");

    const asked: LaunchRequest[] = [];
    const host = new TerminalHost({
      launcher: (req) => {
        asked.push(req);
        return { file: "/bin/sh", args: ["-c", "/bin/sleep 30"], env: { PATH: "/usr/bin:/bin" }, hooks: true };
      },
      onSession: (harness, sessionId, profile) => store.noteSession(harness as "grok", sessionId, profile),
    });
    closers.push(() => host.closeAll());
    const pool = new ExitPool({ ownPorts: () => [4711], lookup: "http://lookup.test/json", others: [] });
    closers.push(() => pool.stop());

    let recoverWaitMs = 15_000;
    const app = new Hono();
    mountTerminals(app, {
      profiles: store,
      exits: pool,
      profileBrowsers: { of: () => ({ visible: () => true }) },
      terminals: {
        host,
        audit: { record() {} },
        agents: ["grok"],
        style: () => ({}),
        elsewhere: async () => null,
        get recoverWaitMs() { return recoverWaitMs; },
      },
    } as unknown as ApiDeps);
    mountProfiles(app, { profiles: store, terminals: { host } } as unknown as ApiDeps);

    const call = async (method: string, path: string, body?: unknown) => {
      const res = await app.request(path, {
        method,
        ...(body ? { headers: { "content-type": "application/json" }, body: JSON.stringify(body) } : {}),
      });
      return { status: res.status, json: (await res.json()) as Record<string, any> };
    };

    // Case 1 (#8208): Profile A has NO session `shared-id`, while Profile B DOES have `shared-id`.
    // Continuing a live terminal running under Profile A to Profile C must return 409 and NOT steal Profile B's record!
    writeGrokSession(store.grokSessionsOf(pB.id), workdir, "shared-id", {
      updates: [chunk("user_message_chunk", "from-B", 1_000)],
    });
    const termA = await call("POST", "/terminals", { harness: "grok", cwd: workdir, profile: pA.id });
    expect(termA.status).toBe(201);
    const termAId = termA.json.terminal.id as string;
    const tokA = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(termAId)!.hookToken;
    await host.hook(termAId, tokA, { event: "SessionStart", payload: { session_id: "shared-id", source: "startup" } });

    const stolenAttempt = await call("POST", "/terminals/resume", {
      allowContextTransfer: true,
      harness: "grok",
      cwd: workdir,
      agentSessionId: "shared-id",
      switchFrom: termAId,
      profile: pC.id,
    });
    expect(stolenAttempt.status).toBe(409);
    expect(existsSync(findGrokSessionInRoot(store.grokSessionsOf(pB.id), "shared-id")!)).toBe(true);
    expect(findGrokSessionInRoot(store.grokSessionsOf(pC.id), "shared-id")).toBeNull();
    expect(host.get(termAId)?.status).not.toBe("exited");

    // Case 2 (#8208): Both Profile A and Profile B have `shared-id` with DIFFERENT contents.
    // Continuing Profile A's terminal to Profile C migrates ONLY Profile A's session + nested subagent!
    writeGrokSession(store.grokSessionsOf(pA.id), workdir, "shared-id", {
      updates: [chunk("user_message_chunk", "from-A", 2_000)],
      children: ["sub-of-A"],
    });
    writeGrokSession(store.grokSessionsOf(pA.id), workdir, "sub-of-A", {
      summary: { session_kind: "subagent" },
      updates: [chunk("user_message_chunk", "child-A", 2_500)],
    });
    const movedSingle = await call("POST", "/terminals/resume", {
      allowContextTransfer: true,
      harness: "grok",
      cwd: workdir,
      agentSessionId: "shared-id",
      switchFrom: termAId,
      profile: pC.id,
    });
    expect(movedSingle.status).toBe(201);
    const termCId = movedSingle.json.terminal.id as string;
    expect(movedSingle.json.terminal.profile.id).toBe(pC.id);
    expect(asked.at(-1)?.configHome).toBe(store.homeOf("grok", pC.id));
    expect(findGrokSessionInRoot(store.grokSessionsOf(pA.id), "shared-id")).toBeNull();
    const inC = findGrokSessionInRoot(store.grokSessionsOf(pC.id), "shared-id")!;
    expect(readFileSync(inC, "utf8")).toContain("from-A");
    expect(findGrokSessionInRoot(store.grokSessionsOf(pC.id), "sub-of-A")).not.toBeNull();
    // Profile B's colliding session stays untouched!
    expect(readFileSync(findGrokSessionInRoot(store.grokSessionsOf(pB.id), "shared-id")!, "utf8")).toContain("from-B");
    expect(store.sessionProfile("grok", "shared-id")).toBe(pC.id);

    // Case 3 (#8208): Batch Continue As startup TIMEOUT rolls back Grok session + subagent + noteSession to Profile C!
    const plan = await call("POST", "/terminals/continue-as", { harness: "grok", from: pC.id, to: pA.id });
    expect(plan.status).toBe(200);
    expect(plan.json.moves.map((m: { id: string }) => m.id)).toEqual([termCId]);

    recoverWaitMs = 120;
    const timedOut = await call("POST", "/terminals/continue-as", {
      harness: "grok",
      from: pC.id,
      to: pA.id,
      confirmed: true,
      ids: [termCId],
    });
    expect(timedOut.status).toBe(200);
    expect(timedOut.json.results).toEqual([expect.objectContaining({ id: termCId, ok: false })]);
    // Session & nested subagent rolled back to Profile C, Profile A stays clean, noteSession restored to pC
    expect(findGrokSessionInRoot(store.grokSessionsOf(pC.id), "shared-id")).not.toBeNull();
    expect(findGrokSessionInRoot(store.grokSessionsOf(pC.id), "sub-of-A")).not.toBeNull();
    expect(findGrokSessionInRoot(store.grokSessionsOf(pA.id), "shared-id")).toBeNull();
    expect(store.sessionProfile("grok", "shared-id")).toBe(pC.id);
    // Old terminal kept (exited) for retry
    expect(host.get(termCId)?.status).toBe("exited");

    // Case 4: Batch Continue As happy path with SessionStart readiness succeeds
    recoverWaitMs = 5_000;
    const reopened = await call("POST", "/terminals/resume", {
      allowContextTransfer: true,
      harness: "grok",
      cwd: workdir,
      agentSessionId: "shared-id",
      profile: pC.id,
    });
    expect(reopened.status).toBe(201);
    const liveCId = reopened.json.terminal.id as string;
    let finished = false;
    const pending = call("POST", "/terminals/continue-as", {
      harness: "grok",
      from: pC.id,
      to: pA.id,
      confirmed: true,
      ids: [liveCId],
    }).finally(() => { finished = true; });
    const greeted = new Set<string>(asked.map((x) => x.id));
    while (!finished) {
      for (const r of asked.filter((x) => x.harness === "grok" && !greeted.has(x.id))) {
        greeted.add(r.id);
        await host.hook(r.id, r.hookToken, { event: "SessionStart", payload: { session_id: r.resume, source: "resume" } });
      }
      await new Promise((ok) => setTimeout(ok, 20));
    }
    const batchOk = await pending;
    expect(batchOk.status).toBe(200);
    expect(batchOk.json.results).toEqual([expect.objectContaining({ id: liveCId, ok: true })]);
    expect(findGrokSessionInRoot(store.grokSessionsOf(pA.id), "shared-id")).not.toBeNull();
    expect(findGrokSessionInRoot(store.grokSessionsOf(pA.id), "sub-of-A")).not.toBeNull();
    expect(findGrokSessionInRoot(store.grokSessionsOf(pC.id), "shared-id")).toBeNull();
    expect(store.sessionProfile("grok", "shared-id")).toBe(pA.id);

    // Case 5: Resuming an un-noted Grok session that already exists in Profile B succeeds in place without 409
    writeGrokSession(store.grokSessionsOf(pB.id), workdir, "unnoted-b-only", {
      updates: [chunk("user_message_chunk", "already-in-B", 5_000)],
    });
    const resumedInPlace = await call("POST", "/terminals/resume", {
      allowContextTransfer: true,
      harness: "grok",
      cwd: workdir,
      agentSessionId: "unnoted-b-only",
      profile: pB.id,
    });
    expect(resumedInPlace.status).toBe(201);
    expect(findGrokSessionInRoot(store.grokSessionsOf(pB.id), "unnoted-b-only")).not.toBeNull();
  });
});

describe("Grok shared trusted folders across profiles", () => {
  it("detects shared trust across Default and Grok profiles, propagates on pretrust, and respects trusted = false", () => {
    const root = tmp("trust");
    const home = join(root, "as");
    const userHome = join(root, "user");
    const repo = join(root, "proj");
    const sub = join(repo, "sub");
    mkdirSync(join(repo, ".git"), { recursive: true });
    mkdirSync(sub, { recursive: true });

    const defaultGrok = join(userHome, ".grok");
    const profA = join(home, "profiles", "grok", "aaaa1111", "home");
    const profB = join(home, "profiles", "grok", "bbbb2222", "home");
    const profRefused = join(home, "profiles", "grok", "cccc3333", "home");
    mkdirSync(defaultGrok, { recursive: true });
    mkdirSync(profA, { recursive: true });
    mkdirSync(profB, { recursive: true });
    mkdirSync(profRefused, { recursive: true });

    // Profile A trusts the repository root using literal TOML string + trailing comment
    writeFileSync(
      grokTrustFile({ GROK_HOME: profA }),
      `[folders.'${repo}']\ntrusted = true # accepted\ndecided_at = 1700000000\n`,
    );
    // Profile Refused explicitly says `trusted = false` on `sub`
    writeFileSync(
      grokTrustFile({ GROK_HOME: profRefused }),
      `[folders.${JSON.stringify(sub)}]\ntrusted = false\ndecided_at = 1700000000\n`,
    );

    const shared = sharedTrust(home, userHome);
    expect(shared.grok).toContain(grokTrustFile({ HOME: userHome }));
    expect(shared.grok).toContain(grokTrustFile({ GROK_HOME: profA }));

    const list = { folders: [] as string[], only: [] as string[], shared: () => shared };
    expect(trustListed(sub, list, "grok")).toBe(true);
    expect(trustedElsewhere("grok", sub, [grokTrustFile({ GROK_HOME: profRefused })])).toEqual([]);

    // Pretrust into Profile B propagates trust from Profile A
    expect(pretrust("grok", sub, { GROK_HOME: profB }, list)).toBe("written");
    expect(trustedElsewhere("grok", sub, [grokTrustFile({ GROK_HOME: profB })]).length).toBeGreaterThan(0);
    // Second call sees it is already trusted
    expect(pretrust("grok", sub, { GROK_HOME: profB }, list)).toBe("already");
    // Profile Refused with `trusted = false` must NOT be overwritten
    expect(pretrust("grok", sub, { GROK_HOME: profRefused }, list)).toBe("skipped");
    expect(readFileSync(grokTrustFile({ GROK_HOME: profRefused }), "utf8")).toContain("trusted = false");

    // All valid TOML forms of `trusted = false` (header comment, spaces, quoted key, dotted key) are respected (#8244 ①)
    const realRepo = realpathSync(repo);
    const hdr = `folders.${JSON.stringify(realRepo)}`;
    const variants: [string, string][] = [
      ["header-comment", `[${hdr}] # repo\ntrusted = false\n`],
      ["spaces", `[ folders . ${JSON.stringify(realRepo)} ]\ntrusted = false\n`],
      ["quoted", `[${hdr}]\n"trusted" = false\n`],
      ["dotted", `${hdr}.trusted = false\n`],
    ];
    for (const [label, body] of variants) {
      const targetHome = join(root, `grok-${label}`);
      mkdirSync(targetHome, { recursive: true });
      const dstFile = grokTrustFile({ GROK_HOME: targetHome });
      writeFileSync(dstFile, body);
      expect(pretrust("grok", realRepo, { GROK_HOME: targetHome }, list)).toBe("skipped");
      expect(readFileSync(dstFile, "utf8")).toBe(body);
    }

    // Existing `[folders."<path>"]` with `decided_at` or `"decided_at"` must not get a duplicate `decided_at` key (#8251)
    for (const field of ["decided_at = 1700000000", '"decided_at" = 1700000000']) {
      const hDir = join(root, `grok-stamp-${field.startsWith('"') ? "q" : "p"}`);
      mkdirSync(hDir, { recursive: true });
      const f = join(hDir, "trusted_folders.toml");
      writeFileSync(f, `[folders.${JSON.stringify(realRepo)}]\n${field}\n`);
      expect(trustInGrokFile(f, [realRepo], 1_800_000_000_000).outcome).toBe("written");
      const out = readFileSync(f, "utf8");
      expect(out).toContain("trusted = true");
      expect((out.match(/decided_at/g) ?? []).length).toBe(1);
    }
  });
});

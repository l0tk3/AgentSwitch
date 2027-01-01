/** Grok Parity Phase 1 (#8181): structured Simple View (`updates.jsonl` + `summary.json`), rich subagent tracking
 *  scoped to the parent's `GROK_HOME`, TUI header context meter & working token progress, cross-profile session
 *  migration (`moveGrokSession` + `rollbackGrokMove`) with Continue As / Batch Continue As rollback, and shared
 *  trusted folders across Grok profiles. */

import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { afterEach, describe, expect, it } from "vitest";
import { mountProfiles } from "../src/api/profiles.js";
import type { ApiDeps } from "../src/api/shared.js";
import { mountTerminals } from "../src/api/terminals.js";
import { ExitPool } from "../src/browser/exits.js";
import { findGrokSessionInRoot, moveGrokSession, rollbackGrokMove } from "../src/profiles/context.js";
import { ProfileStore } from "../src/profiles/store.js";
import { SessionMonitor, type SessionSources } from "../src/sessions/monitor.js";
import { readChanges, readImage, readRecord, readStep, readStepImage, recordRev } from "../src/sessions/record.js";
import { grokSubagents } from "../src/sessions/subagents.js";
import { TerminalHost, type LaunchRequest } from "../src/terminals/host.js";
import { grokMeterOnScreen, grokWorkingOnScreen } from "../src/terminals/screenDetect.js";
import { grokTrustFile, pretrust, sharedTrust, trustListed, trustedElsewhere } from "../src/terminals/trustedFolders.js";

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

    // `findGrokSessionInRoot` rejects path traversal & symlinks
    expect(findGrokSessionInRoot(srcRoot, "../evil")).toBeNull();
    expect(findGrokSessionInRoot(srcRoot, "p-1")).toBe(parent.updatesPath);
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
  });
});

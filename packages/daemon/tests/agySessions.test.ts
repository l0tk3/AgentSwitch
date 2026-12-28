import { mkdirSync, mkdtempSync, writeFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, expect, it } from "vitest";
import { agyDelete, agyFacts, agyFolder, agyFullTranscript, agyMessages, agyPrompt, agyReadableTranscript, agySaid, agySessions, agyTime, agyTouched, agyTranscript } from "../src/sessions/agy.js";
import { SessionMonitor } from "../src/sessions/monitor.js";
import { fileRev, readRecord, readStep, recordFromMessages } from "../src/sessions/record.js";
import { SessionSearch } from "../src/sessions/search.js";
import { agySubagents } from "../src/sessions/subagents.js";
import { watchRecord } from "../src/api/terminals.js";
import type { TerminalHost } from "../src/terminals/host.js";

/** A home as Antigravity CLI 1.5.17 leaves it: the index, a conversation's own file, its transcript. */
function home(): string {
  const dir = mkdtempSync(join(tmpdir(), "agentswitch-agy-"));
  const db = new DatabaseSync(join(dir, "conversation_summaries.db"));
  db.exec("CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT '', preview text NOT NULL DEFAULT '', step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, workspace_uris text NOT NULL, parent_conversation_id text NOT NULL DEFAULT '', killed numeric NOT NULL DEFAULT false)");
  db.close();
  return dir;
}

function conversation(dir: string, id: string, o: { title?: string; cwd: string; at: string; parent?: string; lines?: object[] }): void {
  const db = new DatabaseSync(join(dir, "conversation_summaries.db"));
  db.prepare("INSERT INTO conversation_summaries (conversation_id, title, last_modified_time, workspace_uris, parent_conversation_id) VALUES (?, ?, ?, ?, ?)")
    .run(id, o.title ?? "", o.at, JSON.stringify([`file://${o.cwd}`]), o.parent ?? "");
  db.close();
  mkdirSync(join(dir, "conversations"), { recursive: true });
  writeFileSync(join(dir, "conversations", `${id}.db`), "");
  const path = agyTranscript(dir, id);
  mkdirSync(join(path, ".."), { recursive: true });
  writeFileSync(path, (o.lines ?? []).map((l) => JSON.stringify(l)).join("\n") + "\n");
}

const A = "ae24b0dd-490b-46c9-8171-746335de2ae8", B = "be24b0dd-490b-46c9-8171-746335de2ae8", C = "ce24b0dd-490b-46c9-8171-746335de2ae8";

describe("Antigravity CLI conversations", () => {
  it("reads a time, a folder and a prompt as the program writes them", () => {
    expect(agyTime("2026-11-26 03:58:34.533384+00:00")).toBe(Date.parse("2026-11-26T03:58:34.533Z"));
    expect(agyTime("")).toBe(0);
    expect(agyFolder('["file:///Users/x/My%20Work","file:///other"]')).toBe("/Users/x/My Work");
    expect(agyFolder("nonsense")).toBe("");
    expect(agyPrompt("<USER_REQUEST>\n你好\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>")).toBe("你好");
    expect(agySaid({ type: "PLANNER_RESPONSE", content: " hi " })).toBe("hi");
    expect(agySaid({ type: "RUN_COMMAND", content: "ls" })).toBeNull();
  });

  it("lists conversations latest first with title, last reply and model; a sub-agent's and a deleted one are left out", () => {
    const dir = home();
    conversation(dir, A, { title: "Chinese Greeting", cwd: "/w/a", at: "2026-11-26 03:58:34+00:00", lines: [
      { step_index: 0, source: "USER_EXPLICIT", type: "USER_INPUT", created_at: "2026-11-26T03:58:32Z", content: "<USER_REQUEST>\n你好\n</USER_REQUEST>" },
      { step_index: 1, source: "MODEL", type: "RUN_COMMAND", created_at: "2026-11-26T03:58:33Z", content: "ls -la" },
      { step_index: 2, source: "MODEL", type: "PLANNER_RESPONSE", created_at: "2026-11-26T03:58:34Z", model: "gemini-4-hydrogen-high", content: "你好！" }] });
    conversation(dir, B, { cwd: "/w/b", at: "2026-11-26 05:00:00+00:00", lines: [{ step_index: 0, type: "USER_INPUT", created_at: "2026-11-26T05:00:00Z", content: "<USER_REQUEST>fix it</USER_REQUEST>" }] });
    conversation(dir, C, { cwd: "/w/a", at: "2026-11-26 06:00:00+00:00", parent: A });
    const list = agySessions(dir, 10);
    expect(list.map((s) => s.id)).toEqual([B, A]);
    expect(list[0]).toMatchObject({ cwd: "/w/b", title: "fix it", lastText: "" });
    expect(list[1]).toMatchObject({ cwd: "/w/a", title: "Chinese Greeting", lastText: "你好！", model: "gemini-4-hydrogen-high", startedAt: Date.parse("2026-11-26T03:58:32Z") });
    expect(agyFacts(dir, A)).toMatchObject({ title: "Chinese Greeting", cwd: "/w/a" });
    expect(agyMessages(dir, A, 10)).toEqual([
      { role: "user", text: "你好", ts: Date.parse("2026-11-26T03:58:32Z"), at: 0 },
      { role: "tool", tool: "run_command", text: "ls -la", ts: Date.parse("2026-11-26T03:58:33Z"), at: 1 },
      { role: "assistant", text: "你好！", ts: Date.parse("2026-11-26T03:58:34Z"), at: 2 }]);
    // Deleted: its files go, the index keeps its row, the list no longer has it.
    expect(agyDelete(dir, A)).toBe(true);
    expect(existsSync(agyTranscript(dir, A))).toBe(false);
    expect(agySessions(dir, 10).map((s) => s.id)).toEqual([B]);
    expect(agyDelete(dir, A)).toBe(false);
    expect(agyDelete(dir, "../../etc")).toBe(false);

    // Limit is applied AFTER filtering deleted rows, so deleting the newest row still returns older live rows (#5070).
    expect(agyDelete(dir, B)).toBe(true);
    const D = "de24b0dd-490b-46c9-8171-746335de2ae8";
    conversation(dir, D, { title: "Older Live", cwd: "/w/d", at: "2026-11-25 01:00:00+00:00", lines: [{ step_index: 0, type: "USER_INPUT", created_at: "2026-11-25T01:00:00Z", content: "<USER_REQUEST>still here</USER_REQUEST>" }] });
    expect(agySessions(dir, 1).map((s) => s.id)).toEqual([D]);

    // Native agy tool names map to structured StepKinds instead of generic "tool" (#5070).
    const rec = recordFromMessages([
      { role: "tool", tool: "run_command", text: "echo 1\necho 2", ts: 1, at: 0 },
      { role: "tool", tool: "view_file", text: "a.ts", ts: 2, at: 1 },
      { role: "tool", tool: "replace_file_content", text: "a.ts", ts: 3, at: 2 },
      { role: "tool", tool: "grep_search", text: "foo", ts: 4, at: 3 },
      { role: "tool", tool: "write_to_file", text: "b.ts", ts: 5, at: 4 },
      { role: "tool", tool: "list_dir", text: "/w", ts: 6, at: 5 },
      { role: "tool", tool: "search_web", text: "docs", ts: 7, at: 6 },
    ], "r1");
    expect(rec.items.map((it) => (it.type === "work" ? it.steps.map((s) => s.kind) : []))).toEqual([["run", "read", "edit", "search", "write", "list", "web"]]);
    expect(rec.items[0]?.type === "work" ? rec.items[0].steps[0]?.text : "").toBe("echo 1\necho 2");
  });

  it("has nothing where the program was never run", () => {
    expect(agySessions(join(tmpdir(), "agentswitch-agy-none"), 10)).toEqual([]);
    expect(agyMessages(join(tmpdir(), "agentswitch-agy-none"), A, 10)).toEqual([]);
  });

  it("prefers transcript_full.jsonl over compact transcript.jsonl to avoid <truncated N bytes> (#6290)", () => {
    const dir = home();
    const compactPath = agyTranscript(dir, A);
    const fullPath = agyFullTranscript(dir, A);
    const fullBody = "每月两次付款压力大：附件 3\n中间完整段落内容不会被截断\n中几乎不会对联通造成实质不利影响：";
    const compactBody = "每月两次付款压力大：附件 3\n<truncated 4015 bytes>\n中几乎不会对联通造成实质不利影响：";

    // Start with only compact transcript.jsonl (and an empty 0-byte transcript_full.jsonl): falls back to compact.
    conversation(dir, A, {
      title: "Full Transcript Test",
      cwd: "/w/a",
      at: "2026-12-28 07:18:00+00:00",
      lines: [
        { step_index: 0, source: "USER_EXPLICIT", type: "USER_INPUT", created_at: "2026-12-28T07:17:00Z", content: "<USER_REQUEST>审一下合同</USER_REQUEST>" },
        { step_index: 1, source: "MODEL", type: "PLANNER_RESPONSE", created_at: "2026-12-28T07:17:30Z", model: "gemini-4-neon-high", tool_calls: [{ name: "run_command", args: { CommandLine: "\"echo ok\"" } }] },
        { step_index: 2, source: "MODEL", type: "GENERIC", status: "DONE", exit_code: 0, created_at: "2026-12-28T07:17:35Z", content: "<truncated 200 bytes>" },
        { step_index: 3, source: "MODEL", type: "PLANNER_RESPONSE", created_at: "2026-12-28T07:18:00Z", model: "gemini-4-neon-high", content: compactBody, truncated_fields: ["content"] },
      ],
    });
    expect(agyReadableTranscript(compactPath)).toBe(compactPath);
    writeFileSync(fullPath, "");
    expect(agyReadableTranscript(compactPath)).toBe(compactPath);

    // Cache compact path in SessionMonitor first to prove locate() upgrades once transcript_full.jsonl is written.
    const mon = new SessionMonitor({ agyHome: dir, claudeProjects: join(dir, "no-claude"), codexSessions: join(dir, "no-codex"), opencodeDb: join(dir, "no-opencode.db"), excluded: [] });
    expect(mon.locate("agy", A)).toBe(compactPath);

    // Write complete companion transcript_full.jsonl.
    writeFileSync(fullPath, [
      { step_index: 0, source: "USER_EXPLICIT", type: "USER_INPUT", created_at: "2026-12-28T07:17:00Z", content: "<USER_REQUEST>审一下合同</USER_REQUEST>" },
      { step_index: 1, source: "MODEL", type: "PLANNER_RESPONSE", created_at: "2026-12-28T07:17:30Z", model: "gemini-4-neon-high", tool_calls: [{ name: "run_command", args: { CommandLine: "\"echo ok\"" } }] },
      { step_index: 2, source: "MODEL", type: "GENERIC", status: "DONE", exit_code: 0, created_at: "2026-12-28T07:17:35Z", content: "full command output" },
      { step_index: 3, source: "MODEL", type: "PLANNER_RESPONSE", created_at: "2026-12-28T07:18:00Z", model: "gemini-4-neon-high", content: fullBody },
    ].map((l) => JSON.stringify(l)).join("\n") + "\n");

    expect(agyReadableTranscript(compactPath)).toBe(fullPath);
    expect(mon.locate("agy", A)).toBe(fullPath);
    expect(agyTouched(dir, A)).toBeGreaterThan(0);

    // Messages, facts, sessions list, record, and step detail all read untruncated content even when given compactPath.
    const msgs = agyMessages(dir, A, 10);
    expect(msgs.find((m) => m.role === "assistant")?.text).toBe(fullBody);
    expect(agyFacts(dir, A)?.lastText).toBe(fullBody);
    expect(agySessions(dir, 10)[0]?.lastText).toBe(fullBody);

    const rec = readRecord("agy", compactPath, { cwd: "/w/a" });
    const answer = rec?.items.find((it) => it.type === "answer");
    expect(answer?.type === "answer" ? answer.text : "").toBe(fullBody);
    const work = rec?.items.find((it) => it.type === "work");
    expect(work?.type).toBe("work");
    if (work?.type === "work") {
      expect(readStep("agy", compactPath, { work: work.id, n: 0, cwd: "/w/a" })?.out).toBe("full command output");
    }

    // Child subagent also resolves to transcript_full.jsonl.
    conversation(dir, C, {
      title: "Child Subagent",
      cwd: "/w/a",
      at: "2026-12-28 07:18:10+00:00",
      parent: A,
      lines: [
        { step_index: 0, type: "USER_INPUT", created_at: "2026-12-28T07:18:05Z", content: "<USER_REQUEST>subtask</USER_REQUEST>" },
        { step_index: 1, type: "PLANNER_RESPONSE", created_at: "2026-12-28T07:18:10Z", content: compactBody, truncated_fields: ["content"] },
      ],
    });
    const childFull = agyFullTranscript(dir, C);
    writeFileSync(childFull, [
      { step_index: 0, type: "USER_INPUT", created_at: "2026-12-28T07:18:05Z", content: "<USER_REQUEST>subtask</USER_REQUEST>" },
      { step_index: 1, type: "PLANNER_RESPONSE", created_at: "2026-12-28T07:18:10Z", content: fullBody },
    ].map((l) => JSON.stringify(l)).join("\n") + "\n");
    const subs = agySubagents(dir, A, "/w/a", Date.now());
    expect(subs).toHaveLength(1);
    expect(subs[0]?.path).toBe(childFull);
  });

  it("handles search/watchRecord hot-upgrade and >512KB trailing GENERIC fallback cleanly (#6290, #6294)", async () => {
    const dir = home();
    const compactPath = agyTranscript(dir, A);
    const fullPath = agyFullTranscript(dir, A);
    const compactReply = "前文\n<truncated 4015 bytes>\n后文";
    const fullReply = "前文\n隐藏在中间的唯一关键词XYZZY\n后文";

    conversation(dir, A, {
      title: "Hot Upgrade",
      cwd: "/w/a",
      at: "2026-12-28 07:20:00+00:00",
      lines: [
        { step_index: 0, source: "USER_EXPLICIT", type: "USER_INPUT", created_at: "2026-12-28T07:19:00Z", content: "<USER_REQUEST>找一下</USER_REQUEST>" },
        { step_index: 1, source: "MODEL", type: "PLANNER_RESPONSE", created_at: "2026-12-28T07:20:00Z", model: "gemini-4-neon-high", content: compactReply, truncated_fields: ["content"] },
      ],
    });

    const mon = new SessionMonitor({ agyHome: dir, claudeProjects: join(dir, "no-claude"), codexSessions: join(dir, "no-codex"), opencodeDb: join(dir, "no-opencode.db"), excluded: [] });
    const search = new SessionSearch(mon);

    // 1) Search caches compact transcript.jsonl first (sees `<truncated`, misses middle keyword).
    expect((await search.search("truncated")).map((h) => h.id)).toEqual([A]);
    expect(await search.search("XYZZY")).toEqual([]);

    // 2) watchRecord starts watching compact transcript.jsonl.
    const fakeHost = {
      get: (id: string) => (id === "t1" ? { id: "t1", harness: "agy", agentSessionId: A } : undefined),
      recordFileOf: () => null,
    } as unknown as TerminalHost;
    const revs: string[] = [];
    const stop = watchRecord(fakeHost, mon, "t1", (rev) => { revs.push(rev); }, 20);
    try {
      expect(revs).toEqual([fileRev(compactPath).rev]);

      // Write transcript_full.jsonl AFTER search & watchRecord already cached compactPath.
      writeFileSync(fullPath, [
        { step_index: 0, source: "USER_EXPLICIT", type: "USER_INPUT", created_at: "2026-12-28T07:19:00Z", content: "<USER_REQUEST>找一下</USER_REQUEST>" },
        { step_index: 1, source: "MODEL", type: "PLANNER_RESPONSE", created_at: "2026-12-28T07:20:00Z", model: "gemini-4-neon-high", content: fullReply },
      ].map((l) => JSON.stringify(l)).join("\n") + "\n");

      // Search must re-read fullPath from offset 0 (no stale `<truncated`, finds XYZZY cleanly).
      expect((await search.search("XYZZY")).map((h) => h.id)).toEqual([A]);
      expect(await search.search("truncated")).toEqual([]);

      // watchRecord must upgrade to fullPath and emit its rev.
      await new Promise((r) => setTimeout(r, 80));
      expect(revs[revs.length - 1]).toBe(fileRev(fullPath).rev);
    } finally {
      stop();
    }

    // 3) >512KB trailing GENERIC output in transcript_full.jsonl: agyMessages & agySubagents fall back to compact transcript.jsonl.
    const giantOutput = "X".repeat(600 * 1024);
    conversation(dir, B, {
      title: "Giant Tail",
      cwd: "/w/a",
      at: "2026-12-28 07:25:00+00:00",
      parent: A,
      lines: [
        { step_index: 0, type: "USER_INPUT", created_at: "2026-12-28T07:24:00Z", content: "<USER_REQUEST>run huge</USER_REQUEST>" },
        { step_index: 1, type: "PLANNER_RESPONSE", created_at: "2026-12-28T07:24:30Z", model: "gemini-4-neon-high", content: "已完成核查" },
        { step_index: 2, type: "GENERIC", source: "MODEL", created_at: "2026-12-28T07:25:00Z", content: "<truncated 600000 bytes>" },
      ],
    });
    const fullB = agyFullTranscript(dir, B);
    writeFileSync(fullB, [
      { step_index: 0, type: "USER_INPUT", created_at: "2026-12-28T07:24:00Z", content: "<USER_REQUEST>run huge</USER_REQUEST>" },
      { step_index: 1, type: "PLANNER_RESPONSE", created_at: "2026-12-28T07:24:30Z", model: "gemini-4-neon-high", content: "已完成核查" },
      { step_index: 2, type: "GENERIC", source: "MODEL", created_at: "2026-12-28T07:25:00Z", content: giantOutput },
    ].map((l) => JSON.stringify(l)).join("\n") + "\n");

    const msgsB = agyMessages(dir, B, 10);
    expect(msgsB.find((m) => m.role === "assistant")?.text).toBe("已完成核查");

    const subs = agySubagents(dir, A, "/w/a", Date.parse("2026-12-28T07:25:05Z"), true);
    const subB = subs.find((s) => s.info.id === B);
    expect(subB?.path).toBe(fullB);
    expect(subB?.info.status).toBe("done");
    expect(subB?.info.model).toBe("gemini-4-neon-high");
    expect(subB?.info.summary).toBe("已完成核查");
  });
});

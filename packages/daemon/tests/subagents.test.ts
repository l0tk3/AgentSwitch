import { mkdirSync, mkdtempSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { Hono } from "hono";
import { afterEach, describe, expect, it } from "vitest";
import { mountSessions } from "../src/api/sessions.js";
import { REMOTE_ROUTES } from "../src/remote/routes.js";
import { SessionMonitor } from "../src/sessions/monitor.js";
import { TerminalHost } from "../src/terminals/host.js";

const dirs: string[] = [];
function tempDir(): string {
  const d = mkdtempSync(join(tmpdir(), "as-subagents-"));
  dirs.push(d);
  return d;
}

afterEach(() => {
  while (dirs.length) rmSync(dirs.pop()!, { recursive: true, force: true });
});

function makeFixture() {
  const root = tempDir();
  const project = join(root, "work-project");
  mkdirSync(project, { recursive: true });
  const claudeProjects = join(root, "claude", "projects");
  const codexSessions = join(root, "codex", "sessions");
  const opencodeDb = join(root, "opencode", "opencode.db");
  const grokSessions = join(root, "grok", "sessions");
  const agyHome = join(root, "agy");
  mkdirSync(claudeProjects, { recursive: true });
  mkdirSync(codexSessions, { recursive: true });
  mkdirSync(join(root, "opencode"), { recursive: true });
  mkdirSync(grokSessions, { recursive: true });
  mkdirSync(join(agyHome, "conversations"), { recursive: true });
  mkdirSync(join(agyHome, "brain"), { recursive: true });

  const monitor = new SessionMonitor({
    claudeProjects,
    codexSessions,
    opencodeDb,
    grokSessions,
    agyHome,
    excluded: [],
  });
  return { root, project, claudeProjects, codexSessions, opencodeDb, grokSessions, agyHome, monitor };
}

function writeJsonl(path: string, lines: unknown[]): void {
  mkdirSync(join(path, ".."), { recursive: true });
  writeFileSync(path, `${lines.map((l) => JSON.stringify(l)).join("\n")}\n`);
}

describe("subagents across all 5 harnesses (#5887)", () => {
  it("lists and reads Claude Code sidechain subagent records, steps, changes, and links RecordStep.subagentId", () => {
    const { project, claudeProjects, monitor } = makeFixture();
    const projDir = join(claudeProjects, "-work-project");
    const parentId = "parent-claude-1";
    const otherParentId = "parent-claude-2";
    const subId = "a9322b6a21f3aa84b";
    const otherSubId = "b1111111111111111";
    const now = new Date().toISOString();

    writeJsonl(join(projDir, `${parentId}.jsonl`), [
      { type: "user", cwd: project, timestamp: now, message: { content: [{ type: "text", text: "Audit login redirect" }] } },
      { type: "assistant", cwd: project, timestamp: now, message: { model: "claude-opus-4-6", content: [{ type: "tool_use", id: "tu-1", name: "Agent", input: { description: "Auth Auditor", subagent_type: "Explore" } }] } },
      { type: "user", cwd: project, timestamp: now, toolUseResult: { agentId: subId, status: "completed" }, message: { content: [{ type: "tool_result", tool_use_id: "tu-1", content: "Found open redirect check." }] } },
      { type: "assistant", cwd: project, timestamp: now, message: { model: "claude-opus-4-6", content: [{ type: "text", text: "Done auditing." }] } },
    ]);
    writeJsonl(join(projDir, `${otherParentId}.jsonl`), [
      { type: "user", cwd: project, timestamp: now, message: { content: [{ type: "text", text: "Other session" }] } },
    ]);

    const subDir = join(projDir, parentId, "subagents");
    mkdirSync(subDir, { recursive: true });
    writeFileSync(join(subDir, `agent-${subId}.meta.json`), JSON.stringify({ agentType: "Explore", description: "Auth Auditor" }));
    writeJsonl(join(subDir, `agent-${subId}.jsonl`), [
      { type: "user", isSidechain: true, agentId: subId, sessionId: parentId, cwd: project, timestamp: now, message: { content: [{ type: "text", text: "Check open redirect in auth.ts" }] } },
      { type: "assistant", isSidechain: true, agentId: subId, sessionId: parentId, cwd: project, timestamp: now, message: { model: "claude-sonnet-4-6", content: [{ type: "tool_use", id: "s-1", name: "Bash", input: { command: "grep -n redirect auth.ts", description: "Search redirect" } }] } },
      { type: "user", isSidechain: true, agentId: subId, sessionId: parentId, cwd: project, timestamp: now, toolUseResult: { stdout: "auth.ts:42: redirect(next)", stderr: "" }, message: { content: [{ type: "tool_result", tool_use_id: "s-1", content: "auth.ts:42: redirect(next)" }] } },
      { type: "assistant", isSidechain: true, agentId: subId, sessionId: parentId, cwd: project, timestamp: now, message: { model: "claude-sonnet-4-6", content: [{ type: "text", text: "Verified redirect guard." }] } },
    ]);

    // Sibling session's subagent — must NEVER be accessible via parentId!
    const otherSubDir = join(projDir, otherParentId, "subagents");
    mkdirSync(otherSubDir, { recursive: true });
    writeJsonl(join(otherSubDir, `agent-${otherSubId}.jsonl`), [
      { type: "user", isSidechain: true, agentId: otherSubId, sessionId: otherParentId, cwd: project, timestamp: now, message: { content: [{ type: "text", text: "Secret other subagent" }] } },
    ]);

    // Parent record step carries subagentId!
    const parentRec = monitor.record("claude-code", parentId)!;
    const workItem = parentRec.record.items.find((i) => i.type === "work")!;
    expect(workItem.type).toBe("work");
    if (workItem.type === "work") {
      expect(workItem.steps[0]).toMatchObject({ kind: "agent", text: "Auth Auditor", subagentId: subId });
    }

    // Subagent list + sidechain record + expanded step
    const subs = monitor.subagents("claude-code", parentId)!;
    expect(subs).toHaveLength(1);
    expect(subs[0]).toMatchObject({ id: subId, parentId, name: "Auth Auditor", type: "Explore", status: "done", model: "claude-sonnet-4-6", steps: 1 });

    const subRec = monitor.subagentRecord("claude-code", parentId, subId)!;
    expect(subRec.record.items.some((i) => i.type === "user" && i.text.includes("Check open redirect"))).toBe(true);
    expect(subRec.record.items.some((i) => i.type === "answer" && i.text.includes("Verified redirect guard"))).toBe(true);
    const subWork = subRec.record.items.find((i) => i.type === "work")!;
    const detail = monitor.subagentStep("claude-code", parentId, subId, subWork.id, 0)!;
    expect(detail.text).toContain("grep -n redirect auth.ts");
    expect(detail.out).toContain("auth.ts:42");

    // Cross-session isolation + path traversal rejection
    expect(monitor.subagentRecord("claude-code", parentId, otherSubId)).toBeNull();
    expect(monitor.subagentRecord("claude-code", parentId, "../evil")).toBeNull();
  });

  it("discovers Codex direct + nested subagents, infers live running status, and reads child rollouts", () => {
    const { project, codexSessions, monitor } = makeFixture();
    const dayDir = join(codexSessions, "2026", "12", "26");
    const parentId = "01a259ae-cb93-7193-aa29-735ff0eba37c";
    const child1 = "01a2874a-ce7c-75e2-a5b2-40d7e5e3778f";
    const grandChild = "01a2874a-ce7c-75e2-a5b2-40d7e5e37790";
    const now = new Date().toISOString();

    writeJsonl(join(dayDir, `rollout-2026-12-26T16-00-00-${parentId}.jsonl`), [
      { timestamp: now, type: "session_meta", payload: { id: parentId, cwd: project } },
      { timestamp: now, type: "response_item", payload: { type: "message", role: "user", content: [{ type: "input_text", text: "Check subagents" }] } },
    ]);
    writeJsonl(join(dayDir, `rollout-2026-12-26T16-00-05-${child1}.jsonl`), [
      { timestamp: now, type: "session_meta", payload: { id: child1, cwd: project, thread_source: "subagent", source: { subagent: { thread_spawn: { parent_thread_id: parentId, depth: 1, agent_path: "/root/recent_ops", agent_nickname: "Einstein", agent_role: "researcher" } } } } },
      { timestamp: now, type: "turn_context", payload: { cwd: project, model: "gpt-5.4" } },
      { timestamp: now, type: "event_msg", payload: { type: "item_completed", item: { type: "UserMessage", content: [{ text: "Inspect recent ops" }] } } },
      { timestamp: now, type: "event_msg", payload: { type: "item_completed", item: { type: "CommandExecution", command: "ls -la", aggregated_output: "ok", exit_code: 0 } } },
    ]);
    writeJsonl(join(dayDir, `rollout-2026-12-26T16-00-10-${grandChild}.jsonl`), [
      { timestamp: now, type: "session_meta", payload: { id: grandChild, cwd: project, thread_source: "subagent", source: { subagent: { thread_spawn: { parent_thread_id: child1, depth: 2, agent_path: "/root/recent_ops/leaf", agent_nickname: "Curie", agent_role: "helper" } } } } },
      { timestamp: now, type: "event_msg", payload: { type: "item_completed", item: { type: "AgentMessage", content: [{ type: "Text", text: "Leaf finished." }] } } },
      { timestamp: now, type: "event_msg", payload: { type: "task_complete" } },
    ]);

    // Subagent rollouts stay hidden from top-level session list.
    expect(monitor.list().map((s) => s.id)).toEqual([parentId]);

    // Both direct and nested children appear with accurate parentId & live status.
    const subs = monitor.subagents("codex", parentId, false, true)!;
    expect(subs.map((s) => [s.id, s.parentId, s.status])).toEqual([
      [child1, parentId, "running"],
      [grandChild, child1, "done"],
    ]);
    expect(subs[0]!.name).toContain("Einstein");
    expect(subs[0]!.type).toBe("researcher");
    expect(subs[0]!.model).toBe("gpt-5.4");

    // Live polling helper returns only the currently running child.
    const active = monitor.activeSubagents("codex", parentId);
    expect(active.map((a) => a.id)).toEqual([child1]);

    // Child record reads cleanly via existing Codex record parser.
    const rec = monitor.subagentRecord("codex", parentId, child1)!;
    expect(rec.record.items.some((i) => i.type === "work")).toBe(true);
    expect(monitor.subagentRecord("codex", parentId, grandChild)!.record.items.some((i) => i.type === "answer" && i.text.includes("Leaf finished"))).toBe(true);
  });

  it("discovers Antigravity (agy) subagents via parent_conversation_id, links invoke_subagent, and parses child transcript", () => {
    const { project, agyHome, monitor } = makeFixture();
    const parentId = "19503583-4ef8-40be-a1b7-bb8184275d2b";
    const childId = "4aef55f3-4cf2-4c50-9988-664c23f5c910";
    const now = new Date().toISOString();

    const db = new DatabaseSync(join(agyHome, "conversation_summaries.db"));
    db.exec(`CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, parent_conversation_id TEXT, title TEXT, preview TEXT, last_modified_time TEXT, workspace_uris TEXT, killed INTEGER)`);
    db.prepare("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, 0)").run(parentId, "", "Main Agy Task", "", now, JSON.stringify([`file://${project}`]));
    db.prepare("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, 0)").run(childId, parentId, "", "", now, JSON.stringify([`file://${project}`]));
    db.close();
    writeFileSync(join(agyHome, "conversations", `${parentId}.db`), "");
    writeFileSync(join(agyHome, "conversations", `${childId}.db`), "");

    writeJsonl(join(agyHome, "brain", parentId, ".system_generated", "logs", "transcript.jsonl"), [
      { step_index: 1, type: "USER_INPUT", created_at: now, content: "<USER_REQUEST>Investigate daemon</USER_REQUEST>" },
      { step_index: 2, type: "PLANNER_RESPONSE", created_at: now, model: "gemini-4-neon", tool_calls: [{ name: "invoke_subagent", args: { Role: "\"Codebase Researcher\"", TypeName: "\"research\"", Prompt: "\"Scan sessions\"" } }] },
      { step_index: 3, type: "GENERIC", source: "USER", created_at: now, content: `Created the following subagent:\n{"conversationId": "${childId}"}` },
    ]);
    writeJsonl(join(agyHome, "brain", childId, ".system_generated", "logs", "transcript.jsonl"), [
      { step_index: 1, type: "USER_INPUT", created_at: now, content: "<USER_REQUEST>Scan sessions</USER_REQUEST>" },
      { step_index: 2, type: "PLANNER_RESPONSE", created_at: now, model: "gemini-4-neon", content: "Found 5 harnesses." },
    ]);

    // Parent record step links directly to childId!
    const parentRec = monitor.record("agy", parentId)!;
    const work = parentRec.record.items.find((i) => i.type === "work")!;
    if (work.type === "work") {
      expect(work.steps[0]).toMatchObject({ kind: "agent", subagentId: childId });
    }

    // Child metadata enriched with Role/TypeName from parent invoke_subagent call.
    const subs = monitor.subagents("agy", parentId)!;
    expect(subs).toHaveLength(1);
    expect(subs[0]).toMatchObject({ id: childId, parentId, name: "Codebase Researcher", type: "research", status: "done", model: "gemini-4-neon" });

    const rec = monitor.subagentRecord("agy", parentId, childId)!;
    expect(rec.record.items.some((i) => i.type === "answer" && i.text.includes("Found 5 harnesses"))).toBe(true);
  });

  it("discovers OpenCode & Grok subagents and serves unified HTTP routes with live terminal merge + remote whitelist", async () => {
    const { project, opencodeDb, grokSessions, monitor } = makeFixture();
    const now = Date.now();

    // OpenCode fixture
    const db = new DatabaseSync(opencodeDb);
    db.exec(`CREATE TABLE session_v2 (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT, model TEXT, agent TEXT, time_created INTEGER, time_updated INTEGER)`);
    db.exec(`CREATE TABLE session_message (session_id TEXT, seq INTEGER, type TEXT, data TEXT, time_created INTEGER)`);
    db.prepare("INSERT INTO session_v2 VALUES (?, NULL, ?, ?, ?, NULL, ?, ?)").run("ses_parent", project, "Main OpenCode", JSON.stringify({ id: "sonnet" }), now - 5000, now);
    db.prepare("INSERT INTO session_v2 VALUES (?, ?, ?, ?, ?, ?, ?, ?)").run("ses_child", "ses_parent", project, "Sub Explorer", JSON.stringify({ id: "haiku" }), "explore", now - 2000, now);
    db.prepare("INSERT INTO session_message VALUES (?, 1, 'user', ?, ?)").run("ses_parent", JSON.stringify({ text: "Run checks" }), now - 5000);
    db.prepare("INSERT INTO session_message VALUES (?, 1, 'user', ?, ?)").run("ses_child", JSON.stringify({ text: "Check tests" }), now - 2000);
    db.prepare("INSERT INTO session_message VALUES (?, 2, 'assistant', ?, ?)").run("ses_child", JSON.stringify({ content: [{ type: "text", text: "All tests pass." }] }), now - 1000);
    db.prepare("INSERT INTO session_message VALUES (?, 3, 'idle', ?, ?)").run("ses_child", JSON.stringify({ outcome: "succeeded" }), now - 500);
    db.close();

    // Grok fixture
    const groupDir = join(grokSessions, encodeURIComponent(project));
    const grokParent = "grok_parent_1";
    const grokChild = "grok_child_1";
    mkdirSync(join(groupDir, grokParent, "subagents"), { recursive: true });
    writeFileSync(join(groupDir, grokParent, "subagents", grokChild), "");
    writeFileSync(join(groupDir, grokParent, "summary.json"), JSON.stringify({ info: { id: grokParent, cwd: project }, generated_title: "Main Grok", created_at: now - 4000, updated_at: now }));
    writeJsonl(join(groupDir, grokParent, "updates.jsonl"), [
      { timestamp: now / 1000, params: { update: { sessionUpdate: "user_message_chunk", content: { type: "text", text: "Check repo" } } } },
    ]);
    mkdirSync(join(groupDir, grokChild), { recursive: true });
    writeFileSync(join(groupDir, grokChild, "summary.json"), JSON.stringify({ session_kind: "subagent", info: { id: grokChild, cwd: project }, generated_title: "Grok Reviewer", created_at: now - 3000, updated_at: now, current_model_id: "grok-4" }));
    writeJsonl(join(groupDir, grokChild, "updates.jsonl"), [
      { timestamp: now / 1000, params: { update: { sessionUpdate: "user_message_chunk", content: { type: "text", text: "Review diff" } } } },
      { timestamp: now / 1000, params: { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Diff looks clean." } } } },
    ]);

    // Mount HTTP routes with a live terminal reporting an in-flight subagent not yet on disk!
    const app = new Hono();
    const fakeHost = {
      list: () => [{
        harness: "opencode",
        agentSessionId: "ses_parent",
        status: "working",
        subagents: [{ id: "ses_live_only", type: "research", name: "Live Explorer", activity: { tool: "read", target: "host.ts" }, since: now }],
      }],
    } as unknown as TerminalHost;
    mountSessions(app, { sessions: monitor, terminals: { host: fakeHost } as any } as any);

    // OpenCode HTTP: merges on-disk ses_child + live ses_live_only
    const ocList = await app.request("/sessions/opencode/ses_parent/subagents");
    expect(ocList.status).toBe(200);
    const ocBody = await ocList.json() as { subagents: any[] };
    expect(ocBody.subagents.map((s) => [s.id, s.status])).toEqual([
      ["ses_child", "done"],
      ["ses_live_only", "running"],
    ]);

    const ocRec = await app.request("/sessions/opencode/ses_parent/subagents/ses_child/record");
    expect(ocRec.status).toBe(200);
    const ocRecBody = await ocRec.json() as { subagent: any; items: any[] };
    expect(ocRecBody.subagent.id).toBe("ses_child");
    expect(ocRecBody.items.some((i) => i.type === "answer" && i.text.includes("All tests pass"))).toBe(true);

    // Live-only subagent returns empty live record with status: running (no 404 while starting!)
    const liveRec = await app.request("/sessions/opencode/ses_parent/subagents/ses_live_only/record");
    expect(liveRec.status).toBe(200);
    const liveBody = await liveRec.json() as { subagent: any; items: any[] };
    expect(liveBody.subagent).toMatchObject({ id: "ses_live_only", status: "running", name: "Live Explorer" });
    expect(liveBody.items).toEqual([]);

    // Grok HTTP
    const gkList = await app.request(`/sessions/grok/${grokParent}/subagents`);
    expect(gkList.status).toBe(200);
    expect(((await gkList.json()) as { subagents: any[] }).subagents).toEqual([
      expect.objectContaining({ id: grokChild, parentId: grokParent, name: "Grok Reviewer", model: "grok-4" }),
    ]);
    const gkRec = await app.request(`/sessions/grok/${grokParent}/subagents/${grokChild}/record`);
    expect(gkRec.status).toBe(200);
    expect(((await gkRec.json()) as { items: any[] }).items.some((i) => i.type === "answer" && i.text.includes("Diff looks clean"))).toBe(true);

    // Remote route whitelist includes all 4 subagent routes.
    const paths = new Set(REMOTE_ROUTES.filter(([m]) => m === "GET").map(([, p]) => p));
    expect(paths.has("/sessions/:harness/:id/subagents")).toBe(true);
    expect(paths.has("/sessions/:harness/:id/subagents/:subId/record")).toBe(true);
    expect(paths.has("/sessions/:harness/:id/subagents/:subId/steps/:item/:n")).toBe(true);
    expect(paths.has("/sessions/:harness/:id/subagents/:subId/changes")).toBe(true);
  });

  it("polls activeSubagents in TerminalHost for working Codex/Agy terminals and clears on idle", async () => {
    const polled: [string, string][] = [];
    let currentSubs: { id: string; type: string; name: string; activity: { tool: string; target: string } | null; since: number }[] = [
      { id: "sub-codex-1", type: "researcher", name: "Einstein", activity: { tool: "shell", target: "ls -la" }, since: 1000 },
    ];
    const host = new TerminalHost({
      activeSubagents: (harness, sessionId) => {
        polled.push([harness, sessionId]);
        return currentSubs;
      },
      launcher: () => ({
        file: process.execPath,
        args: ["-e", "setInterval(() => {}, 10000)"],
        env: process.env as Record<string, string>,
        hooks: true,
      }),
    });
    try {
      const info = await host.spawn({ harness: "codex", cwd: tmpdir(), mode: "auto" });
      const session = (host as any).sessions.get(info.id);
      session.agentSessionId = "codex-main-1";

      // Transition to working triggers immediate poll and populates `TerminalInfo.subagents`.
      (host as any).setMainStatus(session, "working");
      expect(polled).toEqual([["codex", "codex-main-1"]]);
      expect(host.get(info.id)!.subagents).toEqual([
        { id: "sub-codex-1", type: "researcher", name: "Einstein", activity: { tool: "shell", target: "ls -la" }, since: 1000 },
      ]);

      // Updating activity via `subagentsAre` refreshes existing subagent live.
      currentSubs = [{ id: "sub-codex-1", type: "researcher", name: "Einstein", activity: { tool: "shell", target: "git status" }, since: 1000 }];
      (host as any).subagentsAre(session, currentSubs);
      expect(host.get(info.id)!.subagents[0]!.activity).toEqual({ tool: "shell", target: "git status" });

      // Transition to idle stops polling and clears idle subagents.
      (host as any).setMainStatus(session, "idle");
      expect(session.subagentPoll).toBeNull();
      expect(host.get(info.id)!.subagents).toEqual([]);
    } finally {
      host.closeAll();
    }
  });

  it("handles multi-turn running subagents, long >50s tool calls under parentBusy, and failed Claude Agent subagentId (#5928)", () => {
    const { project, claudeProjects, codexSessions, opencodeDb, agyHome, monitor } = makeFixture();
    const nowMs = Date.now();
    const threeMinAgoMs = nowMs - 3 * 60_000;
    const twoHoursAgoMs = nowMs - 2 * 3600_000;
    const nowIso = new Date(nowMs).toISOString();
    const threeMinAgoIso = new Date(threeMinAgoMs).toISOString();
    const twoHoursAgoIso = new Date(twoHoursAgoMs).toISOString();

    // 1. Failed Claude Agent step (`is_error: true`) must still preserve `subagentId`.
    const projDir = join(claudeProjects, "-work-project");
    const claudeParent = "parent-claude-err";
    const claudeFailSub = "afail1234567890ab";
    writeJsonl(join(projDir, `${claudeParent}.jsonl`), [
      { type: "user", cwd: project, timestamp: nowIso, message: { content: [{ type: "text", text: "Run failing subagent" }] } },
      { type: "assistant", cwd: project, timestamp: nowIso, message: { model: "claude-opus-4-6", content: [{ type: "tool_use", id: "tu-err", name: "Agent", input: { description: "Failing Auditor" } }] } },
      { type: "user", cwd: project, timestamp: nowIso, toolUseResult: { agentId: claudeFailSub }, message: { content: [{ type: "tool_result", tool_use_id: "tu-err", is_error: true, content: "Subagent crashed" }] } },
    ]);
    const claudeWork = monitor.record("claude-code", claudeParent)!.record.items.find((i) => i.type === "work")!;
    if (claudeWork.type === "work") {
      expect(claudeWork.steps[0]).toMatchObject({ kind: "agent", failed: true, subagentId: claudeFailSub });
    }

    // 2. Codex: (a) multi-turn child with prior `task_complete` followed by `task_started` stays `running`,
    //           (b) long-running child untouched for 3 min stays `running` while `parentBusy` and drops to `done` when idle,
    //           (c) nested grandchild whose parent child finished 2 h ago still appears in `activeSubagents`.
    const dayDir = join(codexSessions, "2026", "12", "26");
    const cxParent = "01b259ae-cb93-7193-aa29-735ff0eba37c";
    const cxMulti = "01b2874a-ce7c-75e2-a5b2-40d7e5e3778f";
    const cxOldParentChild = "01b2874a-ce7c-75e2-a5b2-40d7e5e37790";
    const cxLongGrand = "01b2874a-ce7c-75e2-a5b2-40d7e5e37791";

    writeJsonl(join(dayDir, `rollout-2026-12-26T14-00-00-${cxParent}.jsonl`), [
      { timestamp: twoHoursAgoIso, type: "session_meta", payload: { id: cxParent, cwd: project } },
      { timestamp: twoHoursAgoIso, type: "response_item", payload: { type: "message", role: "user", content: [{ type: "input_text", text: "Multi-turn Codex" }] } },
    ]);
    const multiPath = join(dayDir, `rollout-2026-12-26T16-00-01-${cxMulti}.jsonl`);
    writeJsonl(multiPath, [
      { timestamp: threeMinAgoIso, type: "session_meta", payload: { id: cxMulti, cwd: project, thread_source: "subagent", source: { subagent: { thread_spawn: { parent_thread_id: cxParent, depth: 1, agent_nickname: "Bohr" } } } } },
      { timestamp: threeMinAgoIso, type: "event_msg", payload: { type: "task_complete" } },
      { timestamp: threeMinAgoIso, type: "event_msg", payload: { type: "task_started" } },
    ]);
    utimesSync(multiPath, new Date(threeMinAgoMs), new Date(threeMinAgoMs));

    const oldMidPath = join(dayDir, `rollout-2026-12-26T14-05-00-${cxOldParentChild}.jsonl`);
    writeJsonl(oldMidPath, [
      { timestamp: twoHoursAgoIso, type: "session_meta", payload: { id: cxOldParentChild, cwd: project, thread_source: "subagent", source: { subagent: { thread_spawn: { parent_thread_id: cxParent, depth: 1, agent_nickname: "Fermi" } } } } },
      { timestamp: twoHoursAgoIso, type: "event_msg", payload: { type: "task_complete" } },
    ]);
    utimesSync(oldMidPath, new Date(twoHoursAgoMs), new Date(twoHoursAgoMs));

    const grandPath = join(dayDir, `rollout-2026-12-26T16-00-02-${cxLongGrand}.jsonl`);
    writeJsonl(grandPath, [
      { timestamp: threeMinAgoIso, type: "session_meta", payload: { id: cxLongGrand, cwd: project, thread_source: "subagent", source: { subagent: { thread_spawn: { parent_thread_id: cxOldParentChild, depth: 2, agent_nickname: "Dirac" } } } } },
      { timestamp: threeMinAgoIso, type: "response_item", payload: { type: "function_call", name: "shell", arguments: "{\"command\":\"swift build -c release\"}" } },
    ]);
    utimesSync(grandPath, new Date(threeMinAgoMs), new Date(threeMinAgoMs));

    const cxBusy = monitor.subagents("codex", cxParent, false, true)!;
    expect(new Map(cxBusy.map((s) => [s.id, s.status]))).toEqual(new Map([
      [cxOldParentChild, "done"],
      [cxMulti, "running"],
      [cxLongGrand, "running"],
    ]));
    expect(monitor.activeSubagents("codex", cxParent).map((a) => a.id).sort()).toEqual([cxMulti, cxLongGrand].sort());
    // When parent is idle, 3-minute-old unclosed child drops back to done (25s window).
    const cxIdle = monitor.subagents("codex", cxParent, false, false)!;
    expect(cxIdle.every((s) => s.status === "done")).toBe(true);

    // 3. Antigravity: multi-turn child with earlier PLANNER_RESPONSE followed by new USER_INPUT + 3min wait under parentBusy stays `running`.
    const agyParent = "29503583-4ef8-40be-a1b7-bb8184275d2b";
    const agyChild = "5aef55f3-4cf2-4c50-9988-664c23f5c910";
    const agyDb = new DatabaseSync(join(agyHome, "conversation_summaries.db"));
    agyDb.exec(`CREATE TABLE IF NOT EXISTS conversation_summaries (conversation_id TEXT PRIMARY KEY, parent_conversation_id TEXT, title TEXT, preview TEXT, last_modified_time TEXT, workspace_uris TEXT, killed INTEGER)`);
    agyDb.prepare("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, 0)").run(agyParent, "", "Agy Parent", "", nowIso, JSON.stringify([`file://${project}`]));
    agyDb.prepare("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, 0)").run(agyChild, agyParent, "Agy Multi", "", threeMinAgoIso, JSON.stringify([`file://${project}`]));
    agyDb.close();
    writeFileSync(join(agyHome, "conversations", `${agyParent}.db`), "");
    writeFileSync(join(agyHome, "conversations", `${agyChild}.db`), "");
    const agyChildTranscript = join(agyHome, "brain", agyChild, ".system_generated", "logs", "transcript.jsonl");
    writeJsonl(agyChildTranscript, [
      { step_index: 1, type: "USER_INPUT", created_at: twoHoursAgoIso, content: "<USER_REQUEST>Turn 1</USER_REQUEST>" },
      { step_index: 2, type: "PLANNER_RESPONSE", created_at: twoHoursAgoIso, content: "Turn 1 answer." },
      { step_index: 3, type: "USER_INPUT", created_at: threeMinAgoIso, content: "<USER_REQUEST>Turn 2 long check</USER_REQUEST>" },
    ]);
    utimesSync(agyChildTranscript, new Date(threeMinAgoMs), new Date(threeMinAgoMs));

    expect(monitor.subagents("agy", agyParent, false, true)![0]!.status).toBe("running");
    expect(monitor.activeSubagents("agy", agyParent).map((a) => a.id)).toEqual([agyChild]);
    expect(monitor.subagents("agy", agyParent, false, false)![0]!.status).toBe("done");

    // 4. OpenCode: multi-turn child with old `idle` followed by new `user` stays `running` under parentBusy.
    const ocDb = new DatabaseSync(opencodeDb);
    ocDb.exec(`CREATE TABLE IF NOT EXISTS session_v2 (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT, model TEXT, agent TEXT, time_created INTEGER, time_updated INTEGER)`);
    ocDb.exec(`CREATE TABLE IF NOT EXISTS session_message (session_id TEXT, seq INTEGER, type TEXT, data TEXT, time_created INTEGER)`);
    ocDb.prepare("INSERT INTO session_v2 VALUES (?, NULL, ?, ?, ?, NULL, ?, ?)").run("ses_oc_p", project, "OC Main", "{}", twoHoursAgoMs, nowMs);
    ocDb.prepare("INSERT INTO session_v2 VALUES (?, ?, ?, ?, ?, ?, ?, ?)").run("ses_oc_c", "ses_oc_p", project, "OC Multi", "{}", "explore", twoHoursAgoMs, threeMinAgoMs);
    ocDb.prepare("INSERT INTO session_message VALUES (?, 1, 'user', ?, ?)").run("ses_oc_p", JSON.stringify({ text: "Main" }), twoHoursAgoMs);
    ocDb.prepare("INSERT INTO session_message VALUES (?, 1, 'assistant', ?, ?)").run("ses_oc_c", JSON.stringify({ content: [{ type: "text", text: "Turn 1 done" }] }), twoHoursAgoMs);
    ocDb.prepare("INSERT INTO session_message VALUES (?, 2, 'idle', ?, ?)").run("ses_oc_c", JSON.stringify({ outcome: "succeeded" }), twoHoursAgoMs);
    ocDb.prepare("INSERT INTO session_message VALUES (?, 3, 'user', ?, ?)").run("ses_oc_c", JSON.stringify({ text: "Turn 2 follow-up" }), threeMinAgoMs);
    ocDb.close();

    expect(monitor.subagents("opencode", "ses_oc_p", false, true)![0]!.status).toBe("running");
    expect(monitor.subagents("opencode", "ses_oc_p", false, false)![0]!.status).toBe("done");
  });
});

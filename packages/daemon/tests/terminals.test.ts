/** AgentSwitch's terminals (docs/terminal-v0.md): a fake agent in a real pseudo-terminal, the host's screen and replay,
 *  and the whole path over real HTTP — start, stream, reply, a permission request through the real hook command
 *  answered from the API, audit, delete. No model is called. */

import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { homedir, tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { ensureLocalToken, LocalAuth } from "../src/api/localAuth.js";
import { buildDaemon, listenLocal, type DaemonConfig } from "../src/daemon.js";
import { remoteAllowed } from "../src/remote/routes.js";
import { markRemote } from "../src/core/caller.js";
import { registerDevice } from "../src/remote/devices.js";
import { folderFiles, matchFiles } from "../src/terminals/files.js";
import { answerText, askQuestions, checkPicks, cleanTitle, fellBack, goesOnWith, meaningfulTitle, permissionSummary, piTool, safeCut, TerminalHost, terminalName, type Launcher, type TerminalEvent, compactingOnScreen, codexCompactingOnScreen, workingOnScreen, choicesOnScreen, printedSince, isAgentCommand, commandRows, inputEmpty, screenRows, modeOnScreen, suggestionOnScreen, type ScreenRow } from "../src/terminals/host.js";
import { DEFAULT_STYLE } from "../src/terminals/style.js";
import { keySequence, replyBytes } from "../src/terminals/keys.js";
import { agentLauncher, claudeHookSettings, CODEX_ATTENTION, codexRoomArgs, HOOK_SCRIPT, ROOM_KIT_SCRIPT, withoutParentSession } from "../src/terminals/launch.js";
import { deleteTranscript } from "../src/terminals/transcripts.js";
import { elsewhereCheck, type ElsewhereCheck, type Proc } from "../src/terminals/elsewhere.js";
import { TARGETS_PATH } from "./helpers.js";
import { holdsReply } from "../src/api/terminals.js";
import { waitsForYou } from "../src/api/live.js";
import { seatState } from "../src/api/rooms.js";
import type { RecordItem } from "../src/sessions/record.js";
import { KeptPictures } from "../src/sessions/pictures.js";

const FAKE = resolve(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs");
const closers: (() => void)[] = [];
afterEach(() => { for (const c of closers.splice(0)) c(); });

const fakeLauncher = (url: () => string, hooks: boolean): Launcher => (req) => ({
  file: process.execPath,
  args: [FAKE],
  env: { ...(process.env as Record<string, string>), FAKE_HOOK_SCRIPT: HOOK_SCRIPT, AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: url(), AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken },
  hooks,
});

/** Waits on something that has to be asked for (`until` takes a plain predicate: a promise would always pass). */
async function untilAsked(get: () => Promise<boolean>, ms = 4000): Promise<void> {
  const end = Date.now() + ms;
  while (!(await get())) {
    if (Date.now() > end) throw new Error("timed out");
    await new Promise((r) => setTimeout(r, 40));
  }
}

async function until<T>(get: () => T | undefined | null | false, ms = 8000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = get();
    if (v) return v;
    if (Date.now() > end) throw new Error("timed out");
    await new Promise((r) => setTimeout(r, 20));
  }
}

const text = (events: TerminalEvent[]): string => events.map((e) => (e.type === "snapshot" || e.type === "output" ? e.data : "")).join("");

describe("terminal host", () => {
  it("follows the program's screen and mouse modes for the wheel", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", false) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir(), cols: 80, rows: 20 });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => text(events).includes("fake agent ready"));
    expect(host.keyContext(info.id)).toMatchObject({ mouse: "none", sgrMouse: false, alternate: false });
    host.write(info.id, "fullscreen\r");
    await until(() => text(events).includes("fullscreen on"));
    expect(host.keyContext(info.id)).toMatchObject({ mouse: "any", sgrMouse: true, alternate: true, cols: 80, rows: 20 });
    expect(keySequence("wheel-up", host.keyContext(info.id))).toBe("\x1b[<64;41;11M");
    // A screen attaching now (the desktop window opening, or switching to this terminal) is put in the same modes,
    // the mouse's SGR reporting included (the serializer alone drops it).
    const late: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => late.push(e));
    expect(late[0]?.type).toBe("snapshot");
    expect(text(late)).toContain("\x1b[?1003h");
    expect(text(late)).toContain("\x1b[?1006h");
    host.write(info.id, "normal\r");
    await until(() => text(events).includes("normal again"));
    expect(host.keyContext(info.id)).toMatchObject({ mouse: "none", sgrMouse: false, alternate: false });
    const after: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => after.push(e));
    expect(text(after)).not.toContain("\x1b[?1006h");
  });

  it("keeps a cursor the program hid hidden on a screen that attaches later (user #3763: agy's cursor blinked)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", false) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "agy", cwd: tmpdir(), cols: 80, rows: 20 });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => text(events).includes("fake agent ready"));
    const attach = () => { const got: TerminalEvent[] = []; host.subscribe(info.id, null, (e) => got.push(e)); return text(got); };
    // Said either way: a screen that showed another terminal with a hidden cursor shows this one's again.
    expect(attach()).toContain("\x1b[?25h");
    expect(attach()).not.toContain("\x1b[?25l");
    host.write(info.id, "hidecursor\r");
    await until(() => text(events).includes("cursor hidden"));
    expect(attach()).toContain("\x1b[?25l");
    host.write(info.id, "showcursor\r");
    await until(() => text(events).includes("cursor shown"));
    expect(attach()).toContain("\x1b[?25h");
    expect(attach()).not.toContain("\x1b[?25l");
    // A soft reset and a full one show it again as well; hidden with another mode in one sequence, it is hidden.
    for (const [reset, said] of [["softreset", "soft reset"], ["hardreset", "hard reset"]] as const) {
      host.write(info.id, "hidemouse\r");
      await until(() => text(events).split("both off").length > (reset === "softreset" ? 1 : 2));
      expect(attach()).toContain("\x1b[?25l");
      host.write(info.id, `${reset}\r`);
      await until(() => text(events).includes(said));
      expect(attach()).toContain("\x1b[?25h");
      expect(attach()).not.toContain("\x1b[?25l");
    }
  });

  it("follows the kitty keyboard protocol for Shift+Enter: CSI 13;2u while it is on, a line feed otherwise", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", false) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir(), cols: 80, rows: 20 });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => text(events).includes("fake agent ready"));
    expect(keySequence("shift-enter", host.keyContext(info.id))).toBe("\n");
    host.write(info.id, "kitty\r");
    await until(() => text(events).includes("kitty on"));
    expect(host.keyContext(info.id).kittyKeys).toBe(true);
    expect(keySequence("shift-enter", host.keyContext(info.id))).toBe("\x1b[13;2u");
    // A screen attaching now learns it from the snapshot (the Mac's native screen encodes its keys by it).
    const late: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => late.push(e));
    expect(text(late)).toContain("\x1b[>7u");
    host.write(info.id, "nokitty\r");
    await until(() => text(events).includes("kitty off"));
    expect(keySequence("shift-enter", host.keyContext(info.id))).toBe("\n");
  });

  it("runs a program in a pseudo-terminal: output, title, replies, status by activity, replay, snapshot, exit", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", false), idleAfterMs: 150 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir(), cols: 80, rows: 20 });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => text(events).includes("fake agent ready"));
    await until(() => host.get(info.id)!.title === "fake agent");
    expect(host.get(info.id)!.name).toBe("fake agent");
    expect(events).toContainEqual({ type: "name", name: "fake agent" });
    expect(host.rename(info.id, "  my   work ").name).toBe("my work");
    expect(host.rename(info.id, "")).toMatchObject({ name: "fake agent", customName: false });

    // A reply answered at once (an echo, a redraw for what was sent) is not work; output going on is.
    await until(() => host.get(info.id)!.status === "idle");   // its start-up output was its own
    const sent = events.length;
    host.write(info.id, replyBytes("hello there", host.bracketedPaste(info.id), true));
    await until(() => text(events).includes("got: hello there"));
    expect(events.slice(sent).some((e) => e.type === "status" && e.status === "working")).toBe(false);
    host.write(info.id, "\x1b[<35;10;5M\r");   // a mouse move over a screen that tracks it (the fake reads lines)
    host.resize(info.id, 81, 20);
    await new Promise((r) => setTimeout(r, 200));
    expect(host.get(info.id)!.status).toBe("idle");
    host.write(info.id, "work\r");
    await until(() => host.get(info.id)!.status === "working");
    await until(() => text(events).includes("work done"));
    await until(() => host.get(info.id)!.status === "idle");

    // A screen that saw everything up to `seq` gets only what came after; a new one gets a snapshot first.
    const seq = host.get(info.id)!.seq;
    host.write(info.id, "again\r");
    await until(() => host.get(info.id)!.seq > seq && text(events).includes("got: again"));
    const replay: TerminalEvent[] = [];
    host.subscribe(info.id, seq, (e) => replay.push(e))();
    expect(replay[0]?.type).toBe("output");
    expect(text(replay)).toContain("got: again");
    expect(text(replay)).not.toContain("hello there");
    await new Promise((r) => setTimeout(r, 50));   // the headless terminal parses asynchronously
    const late: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => late.push(e))();
    expect(late[0]?.type).toBe("snapshot");
    expect(text(late)).toContain("got: hello there");

    host.resize(info.id, 100, 30);
    expect(host.get(info.id)).toMatchObject({ cols: 100, rows: 30 });

    host.write(info.id, "exit\r");
    await until(() => events.find((e) => e.type === "exit"));
    expect(host.get(info.id)).toMatchObject({ status: "exited", exitCode: 3 });
    expect(() => host.write(info.id, "x")).toThrow(/ended/);

    host.remove(info.id);
    expect(events.at(-1)).toEqual({ type: "removed" });
    expect(host.get(info.id)).toBeNull();
  });

  it("a manually named session keeps its title when its terminal is replaced", async () => {
    const names = new Map<string, string>();
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", false),
      customTitle: (_h, id) => names.get(id) ?? null,
      onRename: (_h, id, title) => { if (title) names.set(id, title); else names.delete(id); } });
    closers.push(() => host.closeAll());
    const first = await host.spawn({ harness: "claude-code", cwd: tmpdir(), resume: "named-session" });
    host.rename(first.id, "Keep this title");
    await host.stopped(first.id);
    host.remove(first.id);
    const next = await host.spawn({ harness: "claude-code", cwd: tmpdir(), resume: "named-session" });
    expect(next).toMatchObject({ name: "Keep this title", customName: true });
    host.rename(next.id, null);
    expect(names.has("named-session")).toBe(false);
  });

  it("waits while Codex says something on its screen waits for you (its notification: an app's form is no hook)", async () => {
    for (const hooks of [false, true]) {
      let token = "";
      const launcher: Launcher = (req) => { token = req.hookToken; return fakeLauncher(() => "http://127.0.0.1:9", hooks)(req); };
      const host = new TerminalHost({ launcher, idleAfterMs: 150 });
      closers.push(() => host.closeAll());
      const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
      await until(() => host.get(info.id)!.title === "fake agent");
      host.write(info.id, "form\r");
      await until(() => host.get(info.id)!.status === "waiting");
      await new Promise((r) => setTimeout(r, 400));   // it redraws and blinks while it waits, the idle time runs out: still waiting
      expect(host.get(info.id)).toMatchObject({ status: "waiting", title: "查看进程 | Codex" });   // the marker is not in the name
      if (hooks) await host.hook(info.id, token, { event: "PostToolUse", payload: { tool_name: "mcp__computer_use__open", tool_input: {} } });
      else host.write(info.id, "answered\r");
      await until(() => host.get(info.id)!.status === "working");
      if (!hooks) await until(() => host.get(info.id)!.status === "idle");
      else host.write(info.id, "answered\r");
    }
  });

  it("a permission request whose hook goes away (answered in the terminal) leaves the screens", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    const gone = new AbortController();
    const answer = host.hook(info.id, token, { event: "PermissionRequest", payload: { tool_name: "Write", tool_input: { file_path: "/tmp/x" } } }, gone.signal);
    expect(host.get(info.id)).toMatchObject({ status: "waiting", permissions: [{ tool: "Write", summary: "Write: /tmp/x" }] });
    gone.abort();
    expect(await answer).toBeNull();
    expect(host.get(info.id)).toMatchObject({ status: "working", permissions: [] });
    expect(events.some((e) => e.type === "permission_resolved" && e.decision === null)).toBe(true);
  });

  it("a turn-end notice from another thread of the same Codex is not this terminal's, once its hooks have named its session", async () => {
    // Seen 2026-10-07 on Codex 0.162 with a real login: beside the thread its TUI shows it runs an ephemeral helper
    // with no record, whose own `notify` named itself — the terminal then followed a session that has no file and
    // was at rest in the middle of its turn.
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown>) => host.hook(info.id, token, { event, payload });
    await hook("SessionStart", { session_id: "thread-main", transcript_path: "/x/rollout-thread-main.jsonl" });
    await hook("UserPromptSubmit", { session_id: "thread-main", prompt: "go" });
    expect(host.get(info.id)).toMatchObject({ status: "working", agentSessionId: "thread-main" });
    await hook("CodexNotify", { type: "agent-turn-complete", "thread-id": "thread-helper", "last-assistant-message": "noted" });
    expect(host.get(info.id)).toMatchObject({ status: "working", agentSessionId: "thread-main" });
    // Its own thread's notice still ends the turn.
    await hook("CodexNotify", { type: "agent-turn-complete", "thread-id": "thread-main", "last-assistant-message": "done" });
    expect(host.get(info.id)).toMatchObject({ status: "idle", agentSessionId: "thread-main" });
    // Without the hooks the notice is all there is: followed, as before.
    const plain = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", false) });
    closers.push(() => plain.closeAll());
    const bare = await plain.spawn({ harness: "codex", cwd: tmpdir() });
    const bareToken = (plain as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(bare.id)!.hookToken;
    await plain.hook(bare.id, bareToken, { event: "CodexNotify", payload: { type: "agent-turn-complete", "thread-id": "thread-a" } });
    await plain.hook(bare.id, bareToken, { event: "CodexNotify", payload: { type: "agent-turn-complete", "thread-id": "thread-b" } });
    expect(plain.get(bare.id)!.agentSessionId).toBe("thread-b");
  });

  it("follows Claude Code's sub-agents: named by what each was sent to do, what it does now, gone when it stops (2026-09-30)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown>) => host.hook(info.id, token, { event, payload });
    await hook("PreToolUse", { tool_name: "Agent", tool_input: { description: "查连接池", subagent_type: "Explore", prompt: "…" } });
    await hook("PreToolUse", { tool_name: "Agent", tool_input: { description: "审查改动", subagent_type: "code-reviewer", prompt: "…" } });
    // They start in any order: each takes the call of its kind.
    await hook("SubagentStart", { agent_id: "a1", agent_type: "code-reviewer" });
    await hook("SubagentStart", { agent_id: "a2", agent_type: "Explore" });
    await hook("PreToolUse", { agent_id: "a1", agent_type: "code-reviewer", tool_name: "Bash", tool_input: { command: "git diff" } });
    expect(host.get(info.id)!.subagents).toMatchObject([
      { id: "a1", type: "code-reviewer", name: "审查改动", activity: { tool: "Bash", target: "git diff" } },
      { id: "a2", type: "Explore", name: "查连接池", activity: null },
    ]);
    await hook("SubagentStop", { agent_id: "a1", agent_type: "code-reviewer" });
    // One not seen starting (the service came up after) is taken in by its kind at its first tool call.
    await hook("PreToolUse", { agent_id: "a3", agent_type: "general-purpose", tool_name: "Read", tool_input: { file_path: "/w/pool.ts" } });
    expect(host.get(info.id)!.subagents.map((a) => [a.id, a.name])).toEqual([["a2", "查连接池"], ["a3", "general-purpose"]]);
    await hook("Stop", { last_assistant_message: "好了" });
    expect(host.get(info.id)!.subagents).toEqual([]);
    // Where the agent works now comes with its hook calls (the window's title): it follows a `cd`.
    expect(host.get(info.id)!.workdir).toBe(info.cwd);
    await hook("PostToolUse", { tool_name: "Bash", tool_input: { command: "cd docs" }, cwd: "/w/AgentSwitch/docs" });
    expect(host.get(info.id)!.workdir).toBe("/w/AgentSwitch/docs");
    await hook("PostToolUse", { tool_name: "Bash", tool_input: {}, cwd: "relative/not/taken" });
    expect(host.get(info.id)!.workdir).toBe("/w/AgentSwitch/docs");
    expect(claudeHookSettings("hook").hooks).toMatchObject({ SubagentStart: expect.any(Array), SubagentStop: expect.any(Array) });
  });

  it("keeps a resting Claude Code session idle and main activity intact when background sub-agent tool events arrive late (review #2842, #2844)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), autoRetryDelayMs: 80 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const now = () => host.get(info.id)!;

    // 1. While main is working, a sub-agent's PreToolUse updates only its own entry and preserves main activity;
    //    when the sub-agent stops, main stays working until main's own Stop arrives.
    await hook("UserPromptSubmit", { prompt: "work" });
    await hook("PreToolUse", { tool_name: "Read", tool_input: { file_path: "/w/main.ts" }, tool_use_id: "m1" });
    await hook("SubagentStart", { agent_id: "a1", agent_type: "Explore" });
    await hook("PreToolUse", { agent_id: "a1", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "git diff" }, tool_use_id: "c1" });
    expect(now().status).toBe("working");
    expect(now().activity).toEqual({ tool: "Read", target: "/w/main.ts" });
    expect(now().subagents).toMatchObject([{ id: "a1", activity: { tool: "Bash", target: "git diff" } }]);
    await hook("SubagentStop", { agent_id: "a1", agent_type: "Explore" });
    expect(now().subagents).toEqual([]);
    expect(now().status).toBe("working");
    expect(now().activity).toEqual({ tool: "Read", target: "/w/main.ts" });

    // 2. Main Stop returns idle; late background sub-agent PreToolUse -> PostToolUse -> StopCancelled -> SubagentStop
    //    must never flip main back to working or overwrite main activity, and host.say must succeed on empty input.
    await hook("Stop", { last_assistant_message: "main done" });
    expect(now()).toMatchObject({ status: "idle", activity: null, subagents: [] });
    await hook("PreToolUse", { agent_id: "bg", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "ls -la" }, tool_use_id: "bg-1" });
    expect(now().status).toBe("idle");
    expect(now().activity).toBeNull();
    expect(now().subagents).toMatchObject([{ id: "bg", type: "Explore", activity: { tool: "Bash", target: "ls -la" } }]);
    await hook("PostToolUse", { agent_id: "bg", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "ls -la" }, tool_use_id: "bg-1" });
    expect(now().status).toBe("idle");
    await hook("StopCancelled", { agent_id: "bg" });
    await hook("SubagentStop", { agent_id: "bg", agent_type: "Explore" });
    expect(now()).toMatchObject({ status: "idle", activity: null, subagents: [] });
    expect(await host.say(info.id, "after bg")).toBe(true);

    // 3. Background sub-agent PermissionRequest while main is idle shows the card (`waiting`) and returns to `idle`
    //    once answered (instead of stranding main in `working`).
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("PreToolUse", { agent_id: "bg2", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "rm tmp" }, tool_use_id: "bg-2" });
    const asked = hook("PermissionRequest", { agent_id: "bg2", tool_name: "Bash", tool_input: { command: "rm tmp" } });
    await until(() => now().permissions.length === 1);
    expect(now().status).toBe("waiting");
    host.decide(info.id, now().permissions[0]!.id, "allow");
    await asked;
    expect(now().status).toBe("idle");
    await hook("SubagentStop", { agent_id: "bg2", agent_type: "Explore" });
    expect(now()).toMatchObject({ status: "idle", subagents: [] });
    expect(await host.say(info.id, "after perm")).toBe(true);

    // 4. Background sub-agent PreToolUse while main is in pending auto-retry after 503 must not cancel main's retry.
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("UserPromptSubmit", { prompt: "retry-me" });
    await hook("StopFailure", { last_assistant_message: "API Error: 503 Service Unavailable" });
    expect(now().status).toBe("idle");
    expect(host.lastTurn(info.id)?.retrying).toBe(true);
    await hook("PreToolUse", { agent_id: "bg3", agent_type: "Explore", tool_name: "Read", tool_input: { file_path: "/w/x.ts" }, tool_use_id: "bg-3" });
    expect(now().status).toBe("idle");
    expect(host.lastTurn(info.id)?.retrying).toBe(true);
    await hook("SubagentStop", { agent_id: "bg3", agent_type: "Explore" });
  });

  it("tracks sub-agent permission_prompt ownership and restores main's actual status without clearing main or sibling waits (review #2869)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), permissionTimeoutMs: 40 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const now = () => host.get(info.id)!;

    // 1. Main Stop -> Sub PreToolUse -> Sub Notification(permission_prompt) -> Sub PostToolUse -> SubagentStop:
    //    must return to idle and allow host.say.
    await hook("UserPromptSubmit", { prompt: "m1" });
    await hook("Stop", { last_assistant_message: "done" });
    await hook("PreToolUse", { agent_id: "s1", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "ls" }, tool_use_id: "c1" });
    await hook("Notification", { agent_id: "s1", notification_type: "permission_prompt" });
    expect(now().status).toBe("waiting");
    await hook("PostToolUse", { agent_id: "s1", tool_name: "Bash", tool_input: { command: "ls" }, tool_use_id: "c1" });
    await hook("SubagentStop", { agent_id: "s1", agent_type: "Explore" });
    expect(now()).toMatchObject({ status: "idle", permissions: [], subagents: [] });
    expect(await host.say(info.id, "case 1")).toBe(true);

    // 2. Sub PermissionRequest answered -> LATE Notification(permission_prompt) -> PostToolUse -> SubagentStop:
    //    must still recover to idle.
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("PreToolUse", { agent_id: "s2", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "pwd" }, tool_use_id: "c2" });
    const req2 = hook("PermissionRequest", { agent_id: "s2", tool_name: "Bash", tool_input: { command: "pwd" } });
    await until(() => now().permissions.length === 1);
    host.decide(info.id, now().permissions[0]!.id, "allow");
    await req2;
    expect(now().status).toBe("idle");
    await hook("Notification", { agent_id: "s2", notification_type: "permission_prompt" });
    expect(now().status).toBe("waiting");
    await hook("PostToolUse", { agent_id: "s2", tool_name: "Bash", tool_input: { command: "pwd" }, tool_use_id: "c2" });
    await hook("SubagentStop", { agent_id: "s2", agent_type: "Explore" });
    expect(now()).toMatchObject({ status: "idle", permissions: [], subagents: [] });
    expect(await host.say(info.id, "case 2")).toBe(true);

    // 3. Sub PermissionRequest + Notification -> request times out to terminal -> user answers -> PostToolUse:
    //    must recover to idle even with empty pending map.
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("PreToolUse", { agent_id: "s3", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "id" }, tool_use_id: "c3" });
    const req3 = hook("PermissionRequest", { agent_id: "s3", tool_name: "Bash", tool_input: { command: "id" } });
    await hook("Notification", { agent_id: "s3", notification_type: "permission_prompt" });
    expect(await req3).toBeNull();   // timed out after 40ms
    expect(now()).toMatchObject({ status: "waiting", permissions: [] });
    await hook("PostToolUse", { agent_id: "s3", tool_name: "Bash", tool_input: { command: "id" }, tool_use_id: "c3" });
    await hook("SubagentStop", { agent_id: "s3", agent_type: "Explore" });
    expect(now()).toMatchObject({ status: "idle", permissions: [], subagents: [] });
    expect(await host.say(info.id, "case 3")).toBe(true);

    // 4. Interleaving: main prompt + sub-agent prompt -> sub-agent ending keeps main waiting; two sub-agents while
    //    main is idle -> first ending keeps waiting until second also ends.
    await hook("UserPromptSubmit", { prompt: "m2" });
    await hook("Notification", { notification_type: "permission_prompt" });
    await hook("Notification", { agent_id: "s4", notification_type: "permission_prompt" });
    await hook("PostToolUse", { agent_id: "s4", tool_name: "Bash", tool_input: {} });
    await hook("SubagentStop", { agent_id: "s4", agent_type: "Explore" });
    expect(now().status).toBe("waiting");
    await hook("PostToolUse", { tool_name: "Bash", tool_input: {} });
    expect(now().status).toBe("working");
    await hook("Stop", { last_assistant_message: "m2 done" });
    expect(now().status).toBe("idle");

    await hook("Notification", { agent_id: "sib1", notification_type: "permission_prompt" });
    await hook("Notification", { agent_id: "sib2", notification_type: "permission_prompt" });
    await hook("PostToolUse", { agent_id: "sib1", tool_name: "Read", tool_input: {} });
    expect(now().status).toBe("waiting");
    await hook("SubagentStop", { agent_id: "sib2", agent_type: "Explore" });
    expect(now().status).toBe("idle");
  });

  it("scopes calls and pending permission requests by owner (main vs agentId) so identical tool/input never cross-settles (review #2871)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const now = () => host.get(info.id)!;

    // 1. Exact #2871 repro: main PreToolUse(Read, /tmp/X, id=main) -> sub PreToolUse(Read, /tmp/X, id=bg1) ->
    //    main PermissionRequest (no tool_use_id) -> sub PostToolUse(bg1): main's card MUST remain pending (1)!
    await hook("UserPromptSubmit", { prompt: "read" });
    await hook("PreToolUse", { tool_name: "Read", tool_input: { file_path: "/tmp/X" }, tool_use_id: "main" });
    await hook("PreToolUse", { agent_id: "bg1", agent_type: "Explore", tool_name: "Read", tool_input: { file_path: "/tmp/X" }, tool_use_id: "bg1" });
    const mainReq = hook("PermissionRequest", { tool_name: "Read", tool_input: { file_path: "/tmp/X" } });
    await until(() => now().permissions.length === 1);
    await hook("PostToolUse", { agent_id: "bg1", tool_name: "Read", tool_input: { file_path: "/tmp/X" }, tool_use_id: "bg1" });
    expect(now().permissions).toHaveLength(1);
    expect(now().status).toBe("waiting");
    // Only main's own PostToolUse(main) settles main's card.
    await hook("PostToolUse", { tool_name: "Read", tool_input: { file_path: "/tmp/X" }, tool_use_id: "main" });
    expect(now().permissions).toHaveLength(0);
    expect(await mainReq).toBeNull();
    expect(now().status).toBe("working");

    // 2. No-id fallback also stays within the same owner: sub PostToolUse without tool_use_id cannot settle main's card,
    //    and main PostToolUse without tool_use_id cannot settle a sub-agent's card.
    const mainPlain = hook("PermissionRequest", { tool_name: "Edit", tool_input: { file_path: "/tmp/Y" } });
    await until(() => now().permissions.length === 1);
    await hook("PostToolUse", { agent_id: "bg1", tool_name: "Edit", tool_input: { file_path: "/tmp/Y" } });
    expect(now().permissions).toHaveLength(1);
    await hook("PostToolUse", { tool_name: "Edit", tool_input: { file_path: "/tmp/Y" } });
    expect(now().permissions).toHaveLength(0);
    expect(await mainPlain).toBeNull();

    const subPlain = hook("PermissionRequest", { agent_id: "bg1", tool_name: "Edit", tool_input: { file_path: "/tmp/Z" } });
    await until(() => now().permissions.length === 1);
    await hook("PostToolUse", { tool_name: "Edit", tool_input: { file_path: "/tmp/Z" } });
    expect(now().permissions).toHaveLength(1);
    await hook("PostToolUse", { agent_id: "bg1", tool_name: "Edit", tool_input: { file_path: "/tmp/Z" } });
    expect(now().permissions).toHaveLength(0);
    expect(await subPlain).toBeNull();
  });

  it("preserves sub-agent waiting across main Notification(idle_prompt) and main PreToolUse, updating only waitResume (review #2876)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const now = () => host.get(info.id)!;

    // 1. Main Stop -> Sub PreToolUse -> Sub Notification(permission_prompt) -> Main Notification(idle_prompt):
    //    must stay waiting and block host.say until the sub-agent prompt finishes.
    await hook("UserPromptSubmit", { prompt: "m1" });
    await hook("Stop", { last_assistant_message: "done" });
    await hook("PreToolUse", { agent_id: "a1", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "ls" }, tool_use_id: "c1" });
    await hook("Notification", { agent_id: "a1", notification_type: "permission_prompt" });
    await hook("Notification", { notification_type: "idle_prompt" });
    expect(now().status).toBe("waiting");
    expect(await host.say(info.id, "blocked-by-sub")).toBe(false);
    await hook("PostToolUse", { agent_id: "a1", tool_name: "Bash", tool_input: { command: "ls" }, tool_use_id: "c1" });
    await hook("SubagentStop", { agent_id: "a1", agent_type: "Explore" });
    expect(now().status).toBe("idle");
    expect(await host.say(info.id, "unblocked")).toBe(true);

    // 2. Main working -> Sub Notification(permission_prompt) -> Main PreToolUse:
    //    must keep status waiting (not flip to working), update main activity, and restore working once sub finishes.
    await hook("UserPromptSubmit", { prompt: "m2" });
    await hook("PreToolUse", { agent_id: "a2", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "pwd" }, tool_use_id: "c2" });
    await hook("Notification", { agent_id: "a2", notification_type: "permission_prompt" });
    await hook("PreToolUse", { tool_name: "Read", tool_input: { file_path: "/w/main.ts" }, tool_use_id: "m2-r" });
    expect(now().status).toBe("waiting");
    expect(now().activity).toEqual({ tool: "Read", target: "/w/main.ts" });
    await hook("PostToolUse", { agent_id: "a2", tool_name: "Bash", tool_input: { command: "pwd" }, tool_use_id: "c2" });
    expect(now().status).toBe("working");

    // 3. Main working -> Sub Notification(permission_prompt) -> Main Notification(idle_prompt) -> SubagentStop:
    //    stays waiting while sub waits, then restores to the updated idle waitResume and unblocks host.say.
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("Notification", { agent_id: "a3", notification_type: "permission_prompt" });
    await hook("Notification", { notification_type: "idle_prompt" });
    expect(now().status).toBe("waiting");
    expect(await host.say(info.id, "still-waiting")).toBe(false);
    await hook("SubagentStop", { agent_id: "a3", agent_type: "Explore" });
    expect(now().status).toBe("idle");
    expect(await host.say(info.id, "now-idle")).toBe(true);
  });

  it("keeps waiting sub-agent cards and prompts across main UserPromptSubmit and Stop, settling receipts without taking mail, while main PostToolUse mailNow stays allowed (review #2882, #2883, #2885)", async () => {
    const mailCalls: { takes: boolean; ok: boolean | undefined }[] = [];
    const saidCalls: unknown[] = [];
    let urgentMail: string | null = null;
    const host = new TerminalHost({
      launcher: fakeLauncher(() => "http://127.0.0.1:9", true),
      mail: (_id, takes, ok) => { mailCalls.push({ takes, ok }); return takes ? "queued-room-mail" : null; },
      mailNow: () => { const m = urgentMail; urgentMail = null; return m; },
      turnSaid: (_id, said) => { saidCalls.push(said); },
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const now = () => host.get(info.id)!;

    // 1. Plain main UserPromptSubmit while a background sub-agent PermissionRequest waits must keep the sub card alive (#2882);
    //    meanwhile main's own PostToolUse still delivers mailNow via hook additionalContext without displacing the sub card (#2885).
    await hook("PreToolUse", { agent_id: "bg1", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "ls" }, tool_use_id: "b1" });
    const ask1 = hook("PermissionRequest", { agent_id: "bg1", tool_name: "Bash", tool_input: { command: "ls" } });
    await until(() => now().permissions.length === 1);
    const card1 = now().permissions[0]!.id;
    await hook("UserPromptSubmit", { prompt: "main starts" });
    expect(now().status).toBe("waiting");
    expect(now().permissions.map((p) => p.id)).toEqual([card1]);
    urgentMail = "urgent user note";
    const postMain = await hook("PostToolUse", { tool_name: "Read", tool_input: { file_path: "/w/a.ts" }, tool_use_id: "m1" });
    expect(postMain).toEqual({ hookSpecificOutput: { hookEventName: "PostToolUse", additionalContext: "urgent user note" } });
    expect(now().status).toBe("waiting");
    expect(now().permissions.map((p) => p.id)).toEqual([card1]);
    expect(host.decide(info.id, card1, "allow")).toBe(true);
    await ask1;
    expect(now().status).toBe("working");
    await hook("SubagentStop", { agent_id: "bg1", agent_type: "Explore" });

    // 2. Main working + sub PermissionRequest -> main Stop: preserves sub card, settles receipt (turnSaid + mail(takes=false)),
    //    does NOT take new mail or allow host.say, while non-waiting sibling sub-agent is cleared (#2883).
    await hook("SubagentStart", { agent_id: "idle-sib", agent_type: "Explore" });
    await hook("PreToolUse", { agent_id: "bg2", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "pwd" }, tool_use_id: "b2" });
    const ask2 = hook("PermissionRequest", { agent_id: "bg2", tool_name: "Bash", tool_input: { command: "pwd" } });
    await until(() => now().permissions.length === 1);
    const stop2 = await hook("Stop", { last_assistant_message: "turn-2" });
    expect(stop2).toBeNull();
    expect(saidCalls).toEqual(["turn-2"]);
    expect(mailCalls).toEqual([{ takes: false, ok: true }]);
    expect(now().status).toBe("waiting");
    expect(now().permissions).toHaveLength(1);
    expect(now().subagents.map((a) => a.id)).toEqual(["bg2"]);
    expect(await host.say(info.id, "blocked-2")).toBe(false);
    expect(host.decide(info.id, now().permissions[0]!.id, "allow")).toBe(true);
    await ask2;
    await hook("SubagentStop", { agent_id: "bg2", agent_type: "Explore" });
    expect(now()).toMatchObject({ status: "idle", subagents: [], permissions: [] });
    expect(await host.say(info.id, "ok-2")).toBe(true);

    // 3. Main working + sub Notification(permission_prompt) -> main Stop: same (mail(takes=false), stays waiting, host.say false) (#2883).
    host.write(info.id, "setup-done\r");
    await until(() => host.screen(info.id).rows.some((r) => r.includes("❯")));
    await hook("UserPromptSubmit", { prompt: "m3" });
    await hook("PreToolUse", { agent_id: "bg3", agent_type: "Explore", tool_name: "Bash", tool_input: { command: "id" }, tool_use_id: "b3" });
    await hook("Notification", { agent_id: "bg3", notification_type: "permission_prompt" });
    const stop3 = await hook("Stop", { last_assistant_message: "turn-3" });
    expect(stop3).toBeNull();
    expect(saidCalls).toEqual(["turn-2", "turn-3"]);
    expect(mailCalls).toEqual([{ takes: false, ok: true }, { takes: false, ok: true }]);
    expect(now().status).toBe("waiting");
    expect(await host.say(info.id, "blocked-3")).toBe(false);
    await hook("PostToolUse", { agent_id: "bg3", tool_name: "Bash", tool_input: { command: "id" }, tool_use_id: "b3" });
    await hook("SubagentStop", { agent_id: "bg3", agent_type: "Explore" });
    expect(now().status).toBe("idle");
    expect(await host.say(info.id, "ok-3")).toBe(true);
  });

  it("a screen that (re)connects gets every request waiting, whole: one answered while it was away is gone", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const ask = (file: string) => host.hook(info.id, token, { event: "PermissionRequest", payload: { tool_name: "Write", tool_input: { file_path: file } } });
    void ask("/tmp/a");
    void ask("/tmp/b");
    const [first, second] = host.get(info.id)!.permissions;
    // The phone saw both, went to the background; the Mac answered the first.
    expect(host.decide(info.id, first!.id, "allow")).toBe(true);
    const back: TerminalEvent[] = [];
    host.subscribe(info.id, host.get(info.id)!.seq, (e) => back.push(e))();
    const whole = back.find((e) => e.type === "permissions");
    expect(whole).toEqual({ type: "permissions", requests: [second] });
    expect(host.decide(info.id, first!.id, "deny")).toBe(false);   // what the phone's stale card would get: 404
  });

  // 2026-10-01, user: 如果agent给一个选择题也会出这个allow deny，这样不太对吧？能不能hook的更精细，直接用这个框来选agent给的选项.
  it("an AskUserQuestion is a question to answer, not allow / deny: its answers go back in updatedInput as Claude Code's dialog gives them", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const input = { questions: [
      { question: "日期格式化用哪个库？", header: "Library", multiSelect: false, options: [{ label: "date-fns", description: "体积小" }, { label: "Luxon", description: "自带时区" }] },
      { question: "发布前跑哪些检查？", header: "Checks", multiSelect: true, options: [{ label: "单元测试", description: "" }, { label: "Lint, 格式", description: "" }] },
    ], metadata: { source: "x" } };
    const ask = () => host.hook(info.id, token, { event: "PermissionRequest", payload: { tool_name: "AskUserQuestion", tool_input: input } });
    const first = ask();
    const [request] = host.get(info.id)!.permissions;
    expect(request).toMatchObject({ tool: "AskUserQuestion", summary: "日期格式化用哪个库？ · 发布前跑哪些检查？", questions: [
      { question: "日期格式化用哪个库？", header: "Library", multiSelect: false, options: [{ label: "date-fns", description: "体积小" }, { label: "Luxon", description: "自带时区" }] },
      { question: "发布前跑哪些检查？", header: "Checks", multiSelect: true },
    ] });
    // An allow alone answers nothing (Claude Code drops it and its dialog waits): refused, the request stays.
    expect(() => host.decide(info.id, request!.id, "allow")).toThrow(/提问/);
    expect(() => host.decide(info.id, request!.id, "allow", { "日期格式化用哪个库？": { labels: ["Moment"] } })).toThrow(/not an option/);
    expect(() => host.decide(info.id, request!.id, "allow", { "日期格式化用哪个库？": { labels: ["date-fns"], other: "都行" } })).toThrow(/one answer only/);
    expect(() => host.decide(info.id, request!.id, "allow", { "用什么数据库？": { labels: ["date-fns"] } })).toThrow(/not a question/);
    expect(() => host.decide(info.id, request!.id, "deny", { "日期格式化用哪个库？": { labels: ["date-fns"] } })).toThrow(/go with allow/);
    expect(host.get(info.id)!.permissions).toHaveLength(1);
    expect(host.decide(info.id, request!.id, "allow", {
      "日期格式化用哪个库？": { labels: ["date-fns"] },
      "发布前跑哪些检查？": { labels: ["单元测试", "Lint, 格式"], other: "跑一遍 e2e" },
    })).toBe(true);
    expect(await first).toEqual({ hookSpecificOutput: { hookEventName: "PermissionRequest", decision: { behavior: "allow", updatedInput: {
      ...input, answers: { "日期格式化用哪个库？": "date-fns", "发布前跑哪些检查？": '单元测试, "Lint, 格式", 跑一遍 e2e' },
    } } } });
    // Other's words alone for one that takes one; deny stays open to a question (esc in the terminal).
    const second = ask();
    const again = host.get(info.id)!.permissions[0]!;
    host.decide(info.id, again.id, "allow", { "日期格式化用哪个库？": { other: "  先用原生 Intl  " } });
    expect(((await second) as any).hookSpecificOutput.decision.updatedInput.answers).toEqual({ "日期格式化用哪个库？": "先用原生 Intl" });
    const third = ask();
    host.decide(info.id, host.get(info.id)!.permissions[0]!.id, "deny");
    expect(((await third) as any).hookSpecificOutput.decision).toEqual({ behavior: "deny", message: "在 AgentSwitch 上被拒绝。" });
    // Answers go to a question only; any other request is allow / deny as before.
    const write = host.hook(info.id, token, { event: "PermissionRequest", payload: { tool_name: "Write", tool_input: { file_path: "/tmp/x" } } });
    const plain = host.get(info.id)!.permissions[0]!;
    expect(plain.questions).toBeUndefined();
    expect(() => host.decide(info.id, plain.id, "allow", { x: { labels: ["y"] } })).toThrow(/not a question/);
    host.decide(info.id, plain.id, "allow");
    expect(await write).toEqual({ hookSpecificOutput: { hookEventName: "PermissionRequest", decision: { behavior: "allow" } } });
  });

  it("reads an AskUserQuestion's questions only when it can draw them, and writes answers as Claude Code does", () => {
    const q = (over: Record<string, unknown> = {}) => ({ question: "哪个？", header: "H", options: [{ label: "a", description: "" }, { label: "b" }], ...over });
    expect(askQuestions("AskUserQuestion", { questions: [q()] })).toEqual([{ question: "哪个？", header: "H", multiSelect: false, options: [{ label: "a", description: "" }, { label: "b", description: "" }] }]);
    expect(askQuestions("Bash", { questions: [q()] })).toBeNull();
    expect(askQuestions("AskUserQuestion", { questions: [] })).toBeNull();
    expect(askQuestions("AskUserQuestion", { questions: [q({ question: "" })] })).toBeNull();
    expect(askQuestions("AskUserQuestion", { questions: [q({ options: [{ label: "a" }, { label: "a" }] })] })).toBeNull();
    expect(askQuestions("AskUserQuestion", { questions: [q(), q()] })).toBeNull();                       // the same question twice
    expect(askQuestions("AskUserQuestion", { questions: [q({ options: [{ description: "no label" }] })] })).toBeNull();
    // One that takes words only (no options): Other alone answers it.
    const words = askQuestions("AskUserQuestion", { questions: [q({ options: undefined })] })!;
    expect(words[0]!.options).toEqual([]);
    expect(checkPicks(words, { "哪个？": { labels: ["a"] } })).toMatch(/not an option/);
    expect(checkPicks(words, { "哪个？": { other: "随便" } })).toBeNull();
    expect(checkPicks(words, {})).toBe("no answers");
    expect(checkPicks(words, { "哪个？": { other: "   " } })).toMatch(/no answer/);
    expect(checkPicks(askQuestions("AskUserQuestion", { questions: [q({ multiSelect: true })] })!, { "哪个？": { labels: ["a", "a"] } })).toMatch(/twice/);
    expect(answerText({ labels: ["a"] })).toBe("a");
    expect(answerText({ labels: ["a", 'say "hi"'], other: "c" })).toBe('a, "say \\"hi\\"", c');
    expect(permissionSummary("AskUserQuestion", { questions: [q({ question: "第一\n行" })] })).toBe("第一 行");
  });

  it("the size belongs to the screen that set it last; a claim at the same size changes only the owner", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    const resizes = () => events.filter((e) => e.type === "resize");
    expect(resizes().at(-1)).toMatchObject({ by: null });   // each connection says who has it
    host.resize(info.id, 120, 40, "mac-1");
    host.resize(info.id, 120, 40, "mac-1");                 // nothing new
    host.resize(info.id, 120, 40, "phone-1");               // the phone takes it at the same size
    host.resize(info.id, 50, 30, "phone-1");
    expect(resizes().slice(1)).toEqual([
      { type: "resize", cols: 120, rows: 40, by: "mac-1" },
      { type: "resize", cols: 120, rows: 40, by: "phone-1" },
      { type: "resize", cols: 50, rows: 30, by: "phone-1" },
    ]);
    const late: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => late.push(e))();
    expect(late.find((e) => e.type === "resize")).toEqual({ type: "resize", cols: 50, rows: 30, by: "phone-1" });
  });

  it("the size goes back when its owner stops following (the phone went to the background)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), sizeReleaseMs: 0 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const mac: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => mac.push(e), "mac-1");
    const phoneA = host.subscribe(info.id, null, () => undefined, "phone-1");
    const phoneB = host.subscribe(info.id, null, () => undefined, "phone-1");   // a reconnect overlapping the old stream
    host.resize(info.id, 50, 30, "phone-1");
    phoneA();
    expect(host.get(info.id)).toMatchObject({ cols: 50, rows: 30 });
    expect(mac.filter((e) => e.type === "resize").at(-1)).toMatchObject({ by: "phone-1" });
    phoneB();
    expect(mac.filter((e) => e.type === "resize").at(-1)).toEqual({ type: "resize", cols: 50, rows: 30, by: null });
    // A screen that never owned it leaves quietly.
    const count = mac.length;
    host.subscribe(info.id, null, () => undefined, "web-1")();
    expect(mac.length).toBe(count);
  });

  it("a screen that comes back within the grace keeps the size (a reconnect is not leaving)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), sizeReleaseMs: 60 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const mac: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => mac.push(e), "mac-1");
    host.subscribe(info.id, null, () => undefined, "phone-1")();
    host.resize(info.id, 50, 30, "phone-1");
    host.subscribe(info.id, null, () => undefined, "phone-1")();   // dropped at once
    const back = host.subscribe(info.id, null, () => undefined, "phone-1");
    await new Promise((r) => setTimeout(r, 120));
    expect(mac.filter((e) => e.type === "resize").at(-1)).toMatchObject({ by: "phone-1" });
    back();
    await new Promise((r) => setTimeout(r, 120));
    expect(mac.filter((e) => e.type === "resize").at(-1)).toMatchObject({ by: null });
  });

  it("keeps who started a turn as it ends: not what the user's next prompt or the room's next message makes of it after (review #2074)", async () => {
    let byRoom = true;
    let queued = false;
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), turnByRoom: () => byRoom, mail: () => { if (queued) byRoom = true; return null; } });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    await hook("SessionStart");
    await hook("UserPromptSubmit");
    await hook("Stop", { last_assistant_message: "群里那件改好了" });
    byRoom = false;   // the user types in the terminal next
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true, byRoom: true });
    await hook("UserPromptSubmit");
    queued = true;    // a room's message waits, given as this turn ends
    await hook("Stop", { last_assistant_message: "终端里那件改好了" });
    expect(byRoom).toBe(true);
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true, byRoom: false });
  });

  it("knows the model Codex is on from its hooks, started with none or another: a seat goes on with it (user #4576)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    for (const model of [undefined, "gpt-6.1-sol"]) {
      const info = await host.spawn({ harness: "codex", cwd: tmpdir(), ...(model ? { model } : {}) });
      const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
      const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
      await hook("SessionStart", { session_id: "th1", model: "gpt-6.1-sol", source: "startup" });
      expect(goesOnWith(host.get(info.id)!).model).toBe("gpt-6.1-sol");
      await hook("UserPromptSubmit", { session_id: "th1", model: "gpt-6-astra", prompt: "go on" });
      // A sub-agent's is not the conversation's; a call within the turn says the turn's, not what was chosen since.
      await hook("UserPromptSubmit", { session_id: "th1", model: "gpt-6-luna", agent_id: "a1", prompt: "look" });
      await hook("PreToolUse", { session_id: "th1", model: "gpt-6-luna", tool_name: "Bash", tool_input: { command: "ls" } });
      expect([host.get(info.id)!.modelNow, goesOnWith(host.get(info.id)!).model]).toEqual(["gpt-6-astra", "gpt-6-astra"]);
    }
  });

  it("a model chosen for one Codex session is not written on the next; the level it was started at stays with its first (review #4600)", async () => {
    let answer = () => {};
    const companion = { reportsStatus: false, attach: () => undefined, stop: () => undefined, setModel: () => new Promise<{ model: string; variant: string | null }>((ok) => { answer = () => ok({ model: "chosen", variant: "low" }); }) };
    const launch = fakeLauncher(() => "http://127.0.0.1:9", true);
    const host = new TerminalHost({ launcher: (req) => { const plan = launch(req); return { ...plan, companion: { ...companion, start: async () => plan } }; } });
    closers.push(() => host.closeAll());
    const { id } = await host.spawn({ harness: "codex", cwd: tmpdir(), model: "first", effort: "high" });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
    const on = (session: string, model: string) => host.hook(id, token, { event: "SessionStart", payload: { session_id: session, model, source: "resume" } });
    const now = () => { const { agentSessionId, modelNow, effort } = host.get(id)!; return [agentSessionId, modelNow, effort]; };
    await on("A", "first");
    expect(now()).toEqual(["A", "first", "high"]);
    const asked = host.askModel(id, "chosen");
    await on("B", "other");
    answer();
    await asked;
    expect(now()).toEqual(["B", "other", null]);
    const again = host.askModel(id, "chosen");
    answer();
    await again;
    expect(now()).toEqual(["B", "chosen", "low"]);
  });

  it("keeps the model before Claude Code fell back on its own, through a run of fallbacks, until one is chosen; goes on with it and how it asks now (user #2273)", async () => {
    const fell: string[] = [];
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), fellBack: (id) => fell.push(id) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir(), model: "claude-opus-5-5", mode: "manual" });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const now = () => host.get(info.id)!;
    const switched = (from: string, to: string, source: string) => hook("PostModelSwitch", { from_model: from, to_model: to, requested_model: source === "auto" ? null : to, source });
    await hook("SessionStart");
    expect([now().modelBeforeFallback, goesOnWith(now())]).toEqual([null, { model: "claude-opus-5-5", mode: "manual" }]);
    // Two fallbacks in a row: the first one's model is kept; each is told (user #2286).
    await switched("claude-opus-5-5", "claude-opus-5", "auto");
    await switched("claude-opus-5", "claude-opus-4-8", "auto");
    expect([now().modelNow, now().modelBeforeFallback, goesOnWith(now()).model]).toEqual(["claude-opus-4-8", "claude-opus-5-5", "claude-opus-5-5"]);
    expect(fell).toEqual([info.id, info.id]);
    // How it asks now, in the terminals' words: auto as auto, bypass as bypass, a narrower one as asking each time.
    await hook("UserPromptSubmit", { permission_mode: "auto" });
    expect(goesOnWith(now()).mode).toBe("auto");
    // A sub-agent's (Explore plans) is not the conversation's (review #2287).
    await hook("PreToolUse", { permission_mode: "plan", agent_id: "explore-1", tool_name: "Read", tool_input: {}, tool_use_id: "toolu_x" });
    expect([now().modeNow, goesOnWith(now()).mode]).toEqual(["auto", "auto"]);
    await hook("UserPromptSubmit", { permission_mode: "bypassPermissions" });
    expect(goesOnWith(now()).mode).toBe("bypass");
    await hook("UserPromptSubmit", { permission_mode: "acceptEdits" });
    expect(goesOnWith(now()).mode).toBe("manual");
    // Chosen since (a /model, a picker, a screen): that one, the fallback forgotten.
    await switched("claude-sonnet-5-5", "claude-fable-5-2", "command");
    expect([now().modelBeforeFallback, goesOnWith(now()).model]).toEqual([null, "claude-fable-5-2"]);
    // Fallen back, then back by itself to the one before: none kept.
    await switched("claude-fable-5-2", "claude-opus-4-8", "auto");
    expect(now().modelBeforeFallback).toBe("claude-fable-5-2");
    await switched("claude-opus-4-8", "claude-fable-5-2", "auto");
    expect(now().modelBeforeFallback).toBeNull();
    // Resumed: the model restored is the one chosen.
    await switched("claude-fable-5-2", "claude-opus-4-8", "auto");
    await switched("claude-opus-4-8", "claude-opus-5-5", "resume");
    expect([now().modelBeforeFallback, goesOnWith(now()).model]).toEqual([null, "claude-opus-5-5"]);
    expect(fell).toHaveLength(4);
    // Plan mode's own switches (opusplan: Opus while planning, Sonnet after) are no fallback: nothing kept, nothing told.
    await switched("claude-opus-5-5", "claude-sonnet-5-5", "auto");
    await switched("claude-sonnet-5-5", "claude-opus-5-5", "auto");
    expect([now().modelNow, now().modelBeforeFallback]).toEqual(["claude-opus-5-5", null]);
    expect(fell).toHaveLength(4);
    // Back by itself to the one before a fallback: no fallback (review #2295).
    await switched("claude-opus-5-5", "claude-opus-5", "auto");
    await switched("claude-opus-5", "claude-opus-5-5", "auto");
    expect([now().modelNow, now().modelBeforeFallback, fell.length]).toEqual(["claude-opus-5-5", null, 5]);
    fell.pop();
    // A sub-agent's is not the conversation's.
    await hook("PostModelSwitch", { from_model: "claude-opus-5-5", to_model: "claude-opus-4-8", requested_model: null, source: "auto", agent_id: "sub-1" });
    expect([now().modelNow, now().modelBeforeFallback, fell.length]).toEqual(["claude-opus-5-5", null, 4]);
    // One that does not say what it switched from: from the one it said it was on (review #2289).
    await hook("PostModelSwitch", { to_model: "claude-opus-5", requested_model: null, source: "auto" });
    await hook("PostModelSwitch", { from_model: "claude-opus-5", to_model: "claude-opus-4-8", requested_model: null, source: "auto" });
    expect([now().modelNow, now().modelBeforeFallback, fell.length]).toEqual(["claude-opus-4-8", "claude-opus-5-5", 6]);
  });

  it("tells a fallback on a flag from plan mode's switch by the models' families (user #2286)", () => {
    expect(fellBack("claude-opus-5-5", "claude-opus-5")).toBe(true);
    expect(fellBack("claude-fable-5-2", "claude-opus-4-8")).toBe(true);
    expect(fellBack("claude-sonnet-5-5", "claude-sonnet-5")).toBe(true);
    expect(fellBack("us.anthropic.claude-opus-5-5-v1:0", "us.anthropic.claude-opus-4-8-v1:0")).toBe(true);
    expect(fellBack("arn:aws:bedrock:us-east-1:1:application-inference-profile/a", "arn:aws:bedrock:us-east-1:1:application-inference-profile/b")).toBe(true);
    expect(fellBack("claude-sonnet-5-5", "claude-opus-5-5")).toBe(false);
    expect(fellBack("claude-opus-5-5", "claude-sonnet-5-5")).toBe(false);
    expect(fellBack("claude-haiku-5-5", "claude-sonnet-5-5")).toBe(false);
  });

  it("remembers how the last turn ended: Stop is done, StopFailure is not, a start-up idle or a repeated Stop is no turn", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    await hook("SessionStart");
    await hook("Stop");
    expect(host.lastTurn(info.id)).toBeNull();
    await hook("UserPromptSubmit");
    await hook("Stop", { last_assistant_message: "改好了，\n测试都通过。" });
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true, line: "改好了， 测试都通过。" });
    await hook("UserPromptSubmit");
    await hook("StopFailure", { error: "rate_limit", error_details: "You have hit your limit" });
    expect(host.lastTurn(info.id)).toMatchObject({ ok: false, line: "rate_limit: You have hit your limit" });
    await hook("Stop");   // after the failure: no turn was running
    expect(host.lastTurn(info.id)).toMatchObject({ ok: false });
    expect(host.get(info.id)!.status).toBe("idle");
  });

  it("ends a Codex turn its hooks never end: an error (no Stop comes) and an interruption, as Codex says them on its screen (OSC 7501)", async () => {
    const stopped: string[] = [];
    const host = new TerminalHost({ turnOver: (id) => stopped.push(id), launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const status = () => host.get(info.id)!.status;
    await hook("SessionStart");
    // At rest, its word changes nothing and is no turn.
    host.write(info.id, "state error\r");
    await new Promise((r) => setTimeout(r, 150));
    expect(host.lastTurn(info.id)).toBeNull();

    // The API answered 400 (2026-11-27, user #55): no Stop, no notify; `state=error` ends the turn as a failed one.
    await hook("UserPromptSubmit");
    expect(status()).toBe("working");
    host.write(info.id, "state working\r");
    host.write(info.id, "state done\r");   // left to its Stop hook, which comes just before it
    await new Promise((r) => setTimeout(r, 150));
    expect(status()).toBe("working");
    host.write(info.id, "state error\r");
    await until(() => status() === "idle");
    expect(host.lastTurn(info.id)).toMatchObject({ ok: false, line: "这一轮出错结束" });

    // Interrupted (Esc): `state=idle`, nothing else; it rests, and that is no result to tell of.
    stopped.length = 0;
    await hook("UserPromptSubmit");
    host.write(info.id, "state idle\r");
    await until(() => status() === "idle");
    // A room's message it was on is dealt with (lead #4450).
    expect(stopped).toEqual([info.id]);
    expect(host.lastTurn(info.id)).toMatchObject({ ok: false, line: "这一轮出错结束" });

    // One that waits on a permission, answered with Esc in Codex's own screen: `state=idle`, and Codex kills the hook.
    // The request is settled and the terminal rests; the hook's closed request does not set it to work again
    // (review #83: it stayed `working` for good).
    await hook("UserPromptSubmit");
    const answer = hook("PermissionRequest", { tool_name: "Bash", tool_input: { command: "ls" } });
    await until(() => status() === "waiting");
    host.write(info.id, "state idle\r");
    await until(() => status() === "idle");
    await answer;
    await new Promise((r) => setTimeout(r, 150));
    expect(status()).toBe("idle");
    host.closeAll();
  });

  it("reads Claude Code's compacting line off its screen, and nothing that only mentions it (2026-10-07)", () => {
    // As 2.1.292 draws it (scripts/claude_compact_probe.ts; the user's screenshot): a glyph that turns, the words, a clock.
    expect(compactingOnScreen(["❯ /compact", "✻ Compacting conversation… (1s)", "────", "❯ "])).toBe(true);
    expect(compactingOnScreen(["· Compacting conversation… (1m 5s · ↓ 3.3k tokens)", "  └ Tip: Use /btw to ask a quick side question"])).toBe(true);
    expect(compactingOnScreen(["✢ Compacting conversation…"])).toBe(true);
    // Said in an answer, quoted in a list, the command itself, what it prints when done: not it.
    expect(compactingOnScreen(["⏺ Compacting conversation… is what its screen says meanwhile."])).toBe(false);
    expect(compactingOnScreen(["  - `Compacting conversation… (1m 5s · ↓ 3.3k tokens)`"])).toBe(false);
    expect(compactingOnScreen(["❯ /compact", "  ⎿  Compacted (ctrl+o to see full summary)", "✻ Thinking… (3s)"])).toBe(false);
    expect(compactingOnScreen(["✻ Compacting conversation… (1s) and more after it"])).toBe(false);
    // The line itself quoted in an answer (indented under its bullet, or right after it) or typed into the input.
    expect(compactingOnScreen(["⏺ Its screen says:", "  ✻ Compacting conversation… (1s)"])).toBe(false);
    expect(compactingOnScreen(["⏺ Compacting conversation… (1s)"])).toBe(false);
    expect(compactingOnScreen(["❯ Compacting conversation…"])).toBe(false);
    // A narrow screen cuts the clock short.
    expect(compactingOnScreen(["✻ Compacting conversation… (1m 5s · ↓ 3.3k tok"])).toBe(true);
    expect(compactingOnScreen([])).toBe(false);
  });

  it("reads Codex's compacting line, and shows a Codex terminal at work on Compact while it stands (2026-11-21)", async () => {
    expect(codexCompactingOnScreen(["• Compacting context (12s • esc to interrupt)", "  └ Making room to continue.", "", "› Ask Codex to do anything"])).toBe(true);
    expect(codexCompactingOnScreen(["• Compacting context"])).toBe(true);
    expect(codexCompactingOnScreen(["• Context compacted · 14s"])).toBe(false);
    expect(codexCompactingOnScreen(["• Working (3s • esc to interrupt)"])).toBe(false);
    expect(codexCompactingOnScreen(["• Its screen says:", "  • Compacting context (1s • esc to interrupt)"])).toBe(false);
    expect(codexCompactingOnScreen(["› Compacting context"])).toBe(false);
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), compactLookMs: 40 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    const now = () => { const t = host.get(info.id)!; return [t.status, t.activity?.tool ?? null]; };
    await until(() => host.get(info.id)!.title === "fake agent");
    const before = now()[0];
    host.write(info.id, "codex compacting\r");
    await until(() => now()[0] === "working" && now()[1] === "Compact");
    // Its line is gone: what it was before.
    host.write(info.id, "compacted\r");
    await until(() => now()[1] === null);
    expect(now()[0]).toBe(before === "working" ? "working" : "idle");
  });

  it("reads the turn's tokens off Claude Code's working line (rows seen on 2.1.293, 2026-10-08)", () => {
    expect(workingOnScreen(["✻ Hashing… (4s · ↓ 25 tokens · thought for 2s)"])).toEqual({ tokens: 25, way: "down" });
    expect(workingOnScreen(["· Hashing… (running Stop hook · 9s · ↓ 1.3k tokens)"])).toEqual({ tokens: 1300, way: "down" });
    expect(workingOnScreen(["✢ Beboppin'… (11s · ↓ 1.1k tokens · thought for 7s)", "────", "❯ "])).toEqual({ tokens: 1100, way: "down" });
    expect(workingOnScreen(["✶ Sending… (3s · ↑ 12.5k tokens)"])).toEqual({ tokens: 12500, way: "up" });
    expect(workingOnScreen(["✻ Pondering… (2h 3m 5s · ↓ 1.2m tokens)"])).toEqual({ tokens: 1_200_000, way: "down" });
    expect(workingOnScreen(["✻ Pondering… (1s · ↓ 1 token)"])).toEqual({ tokens: 1, way: "down" });
    // No count yet, or not its working line at all.
    expect(workingOnScreen(["✽ Hashing… (2s · thinking)"])).toBeNull();
    expect(workingOnScreen(["✽ Smooshing… (running UserPromptSubmit hook · 0s)"])).toBeNull();
    expect(workingOnScreen(["✽ Smooshing…"])).toBeNull();
    expect(workingOnScreen(["✻ Crunched for 9s · done 9:12 AM"])).toBeNull();
    expect(workingOnScreen([])).toBeNull();
    // The line quoted in an answer or typed by you is not it: those rows begin otherwise.
    expect(workingOnScreen(["  ✻ Hashing… (4s · ↓ 25 tokens)"])).toBeNull();
    expect(workingOnScreen(["⏺ ✻ Hashing… (4s · ↓ 25 tokens)"])).toBeNull();
    expect(workingOnScreen(["❯ ✻ Hashing… (4s · ↓ 25 tokens)"])).toBeNull();
    // The lowest such row is the live one.
    expect(workingOnScreen(["✻ Old… (4s · ↓ 25 tokens)", "text", "✶ New… (9s · ↓ 300 tokens)"])).toEqual({ tokens: 300, way: "down" });
  });

  it("tells the screens how far a Claude Code turn has come: the count on its working line, gone when it rests (2026-10-08)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), progressLookMs: 30 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    const told = () => events.flatMap((e) => (e.type === "progress" ? [e.progress?.tokens ?? null] : []));
    await until(() => host.get(info.id)!.title === "fake agent");
    await hook("SessionStart", { source: "startup" });
    expect(host.get(info.id)!.progress).toBeNull();
    // At rest its screen is not read for it (a line left over from before says nothing of now).
    host.write(info.id, "working 999\r");
    await new Promise((r) => setTimeout(r, 150));
    expect(host.get(info.id)!.progress).toBeNull();
    await hook("UserPromptSubmit");
    host.write(info.id, "working 25\r");
    await until(() => host.get(info.id)!.progress?.tokens === 25);
    host.write(info.id, "working 1.3k\r");
    await until(() => host.get(info.id)!.progress?.tokens === 1300);
    expect(host.get(info.id)!.progress).toEqual({ tokens: 1300, way: "down" });
    expect(told()).toEqual([25, 1300]);   // told when it moved, not with every redraw
    // A tool call leaves it standing; the turn's end takes it away.
    await hook("PreToolUse", { tool_name: "Bash", tool_input: { command: "ls" } });
    expect(host.get(info.id)!.progress).toEqual({ tokens: 1300, way: "down" });
    await hook("Stop");
    expect(host.get(info.id)).toMatchObject({ status: "idle", progress: null });
    expect(told()).toEqual([25, 1300, null]);
    // The next turn starts from nothing, whatever is still on its screen.
    await hook("UserPromptSubmit");
    expect(host.get(info.id)!.progress).toBeNull();
  });

  it("a request is answered by its own tool call ending, not by another call of the same tool (2026-10-08)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const pending = () => host.get(info.id)!.permissions.map((p) => p.summary);
    await until(() => host.get(info.id)!.title === "fake agent");
    await hook("UserPromptSubmit");
    // Two commands at once, as Claude Code's hooks say them (2.1.293: an id on PreToolUse and PostToolUse, none on
    // PermissionRequest): one runs by itself, the other has to be asked about.
    await hook("PreToolUse", { tool_name: "Bash", tool_use_id: "toolu_ls", tool_input: { command: "ls" } });
    await hook("PreToolUse", { tool_name: "Bash", tool_use_id: "toolu_rm", tool_input: { command: "rm -rf build" } });
    const asked = hook("PermissionRequest", { tool_name: "Bash", tool_input: { command: "rm -rf build" } });
    await until(() => pending().length === 1);
    // The other command ends, and a sub-agent's of the same tool: the request is still the user's to answer.
    await hook("PostToolUse", { tool_name: "Bash", tool_use_id: "toolu_ls", tool_input: { command: "ls" } });
    await hook("PreToolUse", { tool_name: "Bash", tool_use_id: "toolu_sub", agent_id: "a1", agent_type: "Explore", tool_input: { command: "rg x" } });
    await hook("PostToolUse", { tool_name: "Bash", tool_use_id: "toolu_sub", agent_id: "a1", agent_type: "Explore", tool_input: { command: "rg x" } });
    expect(pending()).toEqual(["Bash: rm -rf build"]);
    expect(host.get(info.id)!.status).toBe("waiting");
    // Its own call ends (answered in the terminal itself, even with the command changed there): now it is gone.
    await hook("PostToolUse", { tool_name: "Bash", tool_use_id: "toolu_rm", tool_input: { command: "rm -rf ./build" } });
    expect(pending()).toEqual([]);
    expect(await asked).toBeNull();
    // Two requests for the same command, each for its own call: the first call ending leaves the second's.
    await hook("PreToolUse", { tool_name: "Bash", tool_use_id: "toolu_a", tool_input: { command: "make" } });
    const first = hook("PermissionRequest", { tool_name: "Bash", tool_input: { command: "make" } });
    await hook("PreToolUse", { tool_name: "Bash", tool_use_id: "toolu_b", tool_input: { command: "make" } });
    const second = hook("PermissionRequest", { tool_name: "Bash", tool_input: { command: "make" } });
    await until(() => pending().length === 2);
    const ids = host.get(info.id)!.permissions.map((p) => p.id);
    await hook("PostToolUse", { tool_name: "Bash", tool_use_id: "toolu_a", tool_input: { command: "make" } });
    expect(host.get(info.id)!.permissions.map((p) => p.id)).toEqual([ids[1]]);
    await hook("Stop");
    expect(await first).toBeNull();
    expect(await second).toBeNull();
    // An agent whose hooks give no ids: as before, by what the request was for, else by being the only one of its tool.
    await hook("UserPromptSubmit");
    const plain = hook("PermissionRequest", { tool_name: "Edit", tool_input: { file_path: "/w/a.ts" } });
    await until(() => pending().length === 1);
    await hook("PostToolUse", { tool_name: "Edit", tool_input: { file_path: "/w/other.ts" } });
    expect(pending()).toEqual([]);
    expect(await plain).toBeNull();
  });

  it("reads a list to choose from off the agent's screen: numbered rows with the selection's mark (2026-10-08)", () => {
    // Codex's `/model`, as its screen draws it.
    expect(choicesOnScreen(["• Working", "", "  Select Model and Effort", "› 1. gpt-6-sol (current)   Frontier model", "  2. gpt-6-luna            Fast and light", "  3. gpt-5.6-codex", "", "  Press enter to confirm or esc to go back"])).toEqual({
      title: "Select Model and Effort", selected: 0,
      options: [{ label: "gpt-6-sol (current)", detail: "Frontier model" }, { label: "gpt-6-luna", detail: "Fast and light" }, { label: "gpt-5.6-codex" }],
    });
    // Claude Code's question in its box, the mark on the second row; a row's second line continues it.
    expect(choicesOnScreen(["│ Do you trust the files in this folder?   │", "│   1. Yes, proceed                        │", "│ ❯ 2. No, exit                            │", "│      (nothing is run)                    │"]))
      .toMatchObject({ title: "Do you trust the files in this folder?", selected: 1, options: [{ label: "Yes, proceed" }, { label: "No, exit" }] });
    // As Codex 0.162's own snapshots draw them: the title two rows up, a row's words wrapped onto the next; and a
    // list of one row, known by the line under it.
    expect(choicesOnScreen(["  Select Model and Effort", "", "", "› 1. gpt-5.1-codex (current)  Optimized for Codex. Balance of reasoning quality", "                              and coding ability.", "  2. gpt-5.1-codex-mini       Optimized for Codex. Cheaper, faster, but less", "                              capable."]))
      .toMatchObject({ title: "Select Model and Effort", selected: 0, options: [{ label: "gpt-5.1-codex (current)" }, { label: "gpt-5.1-codex-mini" }] });
    expect(choicesOnScreen(["  Select Reasoning Level for GPT-5.5", "", "", "› 1. More reasoning…  Ultra consumes usage limits faster", "", "  enter select · esc back"]))
      .toEqual({ title: "Select Reasoning Level for GPT-5.5", selected: 0, options: [{ label: "More reasoning…", detail: "Ultra consumes usage limits faster" }] });
    // A numbered list in an answer has no mark; one row is no list; numbers out of order are not one list.
    expect(choicesOnScreen(["Here is the plan:", "1. Read the file", "2. Change it", "3. Run the tests"])).toBeNull();
    expect(choicesOnScreen(["❯ 1. only one"])).toBeNull();
    expect(choicesOnScreen(["› 1. a", "  3. c"])).toBeNull();
    expect(choicesOnScreen(["› 1. a", "› 2. b"])).toBeNull();
    expect(choicesOnScreen([])).toBeNull();
  });

  it("offers the list on the agent's screen to the screens and takes a row as the terminal would: arrows, then enter (2026-10-08)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), choiceLookMs: 30 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    expect(host.get(info.id)!.choices).toBeNull();
    host.write(info.id, "menu\r");
    await until(() => host.get(info.id)!.choices !== null);
    expect(host.get(info.id)!.choices).toMatchObject({ title: "Select Model and Effort", selected: 0, options: [{ label: "gpt-6-sol (current)" }, { label: "gpt-6-luna", detail: "Fast and light" }, { label: "gpt-5.6-codex" }] });
    expect(events.some((e) => e.type === "choices" && e.choices?.options.length === 3)).toBe(true);
    // What the screen had is no longer there: refused, nothing typed.
    expect(() => host.choose(info.id, 1, "something else")).toThrow(/no longer shows/);
    expect(() => host.choose(info.id, 9, "gpt-6-luna")).toThrow(/no longer shows/);
    host.choose(info.id, 2, "gpt-5.6-codex");
    await until(() => text(events).includes("Model changed to gpt-5.6-codex"));
    await until(() => host.get(info.id)!.choices === null);
    expect(events.filter((e) => e.type === "choices").pop()).toEqual({ type: "choices", choices: null });
    expect(() => host.choose(info.id, 0, "gpt-6-sol (current)")).toThrow(/no longer shows/);
  });

  it("tells the record's screens that the agent is trying to reach its service again, for as long as its screen says so (2026-11-11)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), choiceLookMs: 30 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    const said = () => host.get(info.id)!.notices.map((n) => `${n.id}: ${n.text}`);
    host.write(info.id, "retry\r");
    await until(() => said().length === 1);
    expect(said()).toEqual(["trouble: API Error (Connection error.) · Retrying in 5 seconds… (attempt 2/10)"]);
    // What it waits for, for the working row (user #943): the words, the countdown, the try.
    const retry = host.get(info.id)!.retry!;
    expect(retry).toMatchObject({ text: "Connection Error", attempt: "2/10" });
    expect(retry.retryAt! - Date.now()).toBeGreaterThan(3_000);
    expect(retry.retryAt! - Date.now()).toBeLessThanOrEqual(5_000);
    // The count changed: the same notice, not another.
    host.write(info.id, "retry3\r");
    await until(() => said()[0]?.includes("attempt 3/10") === true);
    expect(said().length).toBe(1);
    expect(host.get(info.id)!.retry?.attempt).toBe("3/10");
    host.write(info.id, "reached\r");
    await until(() => said().length === 0);
    expect(host.get(info.id)!.retry).toBeNull();
  });

  it("tells the record's screens while Claude Code sets itself up on its screen, and no longer once it is through (user #490)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), choiceLookMs: 30 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    const ids = () => host.get(info.id)!.notices.map((n) => n.id);
    host.write(info.id, "setup\r");
    await until(() => ids().includes("setup"));
    expect(host.get(info.id)!.notices.find((n) => n.id === "setup")!.text).toContain("终端视图");
    host.write(info.id, "setup-done\r");
    await until(() => !ids().includes("setup"));
  });

  it("reads no setup off another agent's screen", async () => {
    const { setupOnScreen } = await import("../src/terminals/screenSetup.js");
    const screen = ["Choose the text style that looks best with your terminal", "❯ Auto"];
    expect(setupOnScreen(screen, "claude-code")).not.toBeNull();
    expect(setupOnScreen(screen, "codex")).toBeNull();
    expect(setupOnScreen(["❯ hello", "Select a model"], "claude-code")).toBeNull();
  });

  it("tells the record's screens while Antigravity sets itself up — the terms to agree to — and no longer once it is through (user #2535)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), choiceLookMs: 30 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "agy", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    const setup = () => host.get(info.id)!.notices.find((n) => n.id === "setup");
    host.write(info.id, "setup-agy\r");
    await until(() => setup() !== undefined);
    expect(setup()!.text).toContain("Antigravity");
    expect(setup()!.text).toContain("终端视图");
    host.write(info.id, "setup-done\r");
    await until(() => setup() === undefined);
  });

  it("reads Antigravity's and Codex's first-run screens as their setup, and not their screens once through (user #2535)", async () => {
    const { setupOnScreen } = await import("../src/terminals/screenSetup.js");
    // Read off Antigravity CLI 1.5.26 and 1.5.31 and the installed Codex in a pty with an empty home, 2026-12-16.
    const agy = {
      colours: ["Welcome to Antigravity CLI!", "", "Choose your color scheme:        ╭──────────╮", "  > terminal                     │ > you: add a greeting function │", "    light", "", "    [Next]", "", "  ↑/↓ Navigate · enter Confirm", "                Gemini 3.1 Pro · low"],
      terms: ["Terms of Service & Data Use", "", "AI coding agents are known to have certain security risks, including autonomous code execution, data", "", "  > [x] Yes, I agree to help improve Antigravity CLI by allowing", "    [Previous]      [Done]", "", "  ↑/↓ Navigate · enter Toggle"],
      signIn: [" Welcome to the Antigravity CLI. You are currently not signed in.", "", " Select login method:", " > 1. Continue with Google", "   2. Use enterprise SSO", "", "   ↑/↓ Navigate · enter Select"],
    };
    const codex = {
      welcome: ["  Welcome to Codex, OpenAI's command-line coding agent", "", "  Choose how you want to use Codex.", "", "> 1. Sign in with ChatGPT", "     Usage included with Plus, Pro, Business, and Enterprise plans", "", "  Press enter to continue"],
      otherWay: ["  Welcome to Codex, OpenAI's command-line coding agent", "", "  Sign in another way", "", "> 1. Use an OpenAI API key", "     Pay for what you use", "", "  Press enter to continue", "  Press esc to go back"],
    };
    for (const screen of Object.values(agy)) {
      expect(setupOnScreen(screen, "agy")).toContain("终端视图");
      expect(setupOnScreen(screen, "codex")).toBeNull();
    }
    for (const screen of Object.values(codex)) {
      expect(setupOnScreen(screen, "codex")).toContain("终端视图");
      expect(setupOnScreen(screen, "agy")).toBeNull();
    }
    // Through: its own prompt.
    expect(setupOnScreen(["Antigravity CLI 1.5.26", "Gemini API key", "Gemini 4 Neon (Medium)", "~/project", "────────", "> ", "────────", "Gemini 4 Neon (Medium)"], "agy")).toBeNull();
    expect(setupOnScreen(["╭──────────────────────────────╮", "│ >_ OpenAI Codex (v0.200.0)   │", "│ model: gpt-6-sol high        │", "╰──────────────────────────────╯", "", "› Ask Codex to do anything"], "codex")).toBeNull();
    // A reply that quotes a heading of it is no setup; a heading broken over rows on a narrow screen still is (review #2608).
    expect(setupOnScreen(["● The screen says Terms of Service & Data Use and asks you to agree.", "", "Terms of Service & Data Use", "", "> "], "agy")).toBeNull();
    expect(setupOnScreen(["● Codex says: Welcome to Codex, OpenAI's command-line coding agent", "> "], "codex")).toBeNull();
    expect(setupOnScreen(["  Welcome to Codex, OpenAI's command-line", "  coding agent", "", "  Sign in another way", "", "> 1. Use an OpenAI API key", "", "  Press enter to continue"], "codex")).toContain("终端视图");
    // pi 1.10.0 first-time setup dialog (anonymous usage data sharing opt-in, review #4244).
    const piSetup = [
      "────────────────────────────────────────",
      " Welcome to pi, the minimal coding agent.",
      "",
      " Opt-in to anonymous usage data sharing?",
      " Opting in stores a tracking identifier in settings.json.",
      "",
      " → Share anonymous usage data",
      "   Don't share",
      "",
      " ↑↓ navigate  enter finish  escape/ctrl+c skip setup",
      "────────────────────────────────────────",
    ];
    expect(setupOnScreen(piSetup, "pi")).toContain("终端视图");
    expect(setupOnScreen(piSetup, "pi")).not.toContain("。");
    expect(setupOnScreen(piSetup, "agy")).toBeNull();
    // Narrow viewports where Welcome / Opt-in scroll off the top, wrapped option & hint lines, and 2nd option selected.
    expect(setupOnScreen([
      " settings.json.",
      "",
      " → Share anonymous usage",
      " data",
      "   Don't share",
      "",
      " ↑↓ navigate  enter",
      " finish  escape/ctrl+c",
      " skip setup",
      "",
      "──────────────────────────",
    ], "pi")).toContain("终端视图");
    expect(setupOnScreen([
      "   Share anonymous usage data",
      " → Don't share",
      "",
      " ↑↓ navigate  enter finish",
      " escape/ctrl+c skip setup",
      "",
      "──────────────────────────────",
    ], "pi")).toContain("终端视图");
    // A reply quoting the setup sentences across lines above an active prompt is not setup.
    expect(setupOnScreen([
      "● pi says: Welcome to pi, the minimal coding agent.",
      "The prompt was Opt-in to anonymous usage data sharing?",
      "Don't choose Share anonymous usage data in this case.",
      "> ",
    ], "pi")).toBeNull();
    // What the screens say has no Chinese full stop (user #1793).
    for (const screen of [agy.terms, codex.welcome]) expect(setupOnScreen(screen, screen === agy.terms ? "agy" : "codex")).not.toContain("。");
    expect(setupOnScreen(["Choose the text style that looks best with your terminal"], "claude-code")).not.toContain("。");
  });

  it("a list the person at its screen opened (/model) is theirs — no call for the user's hand, as one it put up of itself is (user #2547)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), choiceLookMs: 30, ownListMs: 400 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    const choices = () => host.get(info.id)!.choices;
    const theirs = () => { expect(choices()!.own).toBe(true); expect(waitsForYou(host.get(info.id)!)).toBe(false); expect(seatState(host.get(info.id)!)).toBe("idle"); };
    const forYou = () => { expect(choices()!.own).toBeUndefined(); expect(waitsForYou(host.get(info.id)!)).toBe(true); expect(seatState(host.get(info.id)!)).toBe("waiting"); };
    // (The fake reads whole lines: ^D hands over a key without one.)
    const press = async (key: string) => { const before = choices()!.selected; host.byPerson(info.id, { data: key }); host.write(info.id, `${key}\x04`); await until(() => choices()?.selected !== before); };
    // Of itself (what the service types is no person's): it waits for the user, and an arrow key pressed on it does not
    // make it theirs (review #2604 ①).
    host.write(info.id, "trust\r");
    await until(() => choices() !== null);
    forYou();
    await press("\x1b[B");
    forYou();
    host.choose(info.id, 0, "No, exit");
    await until(() => choices() === null);
    // Plain words typed, and a list right after: not theirs (review #2606).
    host.byPerson(info.id, { data: "hello\r" });
    host.write(info.id, "menu\r");
    await until(() => choices() !== null);
    forYou();
    host.choose(info.id, 0, choices()!.options[0]!.label);
    await until(() => choices() === null);
    // One of its commands typed, corrected on the way (`/mo`, a wrong letter rubbed out, `del`), then the list: theirs —
    // and still theirs as its selection moves, however long after.
    await new Promise((r) => setTimeout(r, 500));
    host.byPerson(info.id, { data: "/mo" });
    host.byPerson(info.id, { data: "x\x7fdel\r" });
    host.write(info.id, "menu\r");
    await until(() => choices() !== null);
    theirs();
    await new Promise((r) => setTimeout(r, 500));
    await press("\x1b[B");
    theirs();
    // A row of it taken, and at once the agent asks of itself whether to trust the folder: that is for the user
    // (review #2604 ②).
    host.byPerson(info.id, { took: true });
    host.write(info.id, "\r");
    await until(() => choices() === null);
    host.write(info.id, "trust\r");
    await until(() => choices() !== null);
    forYou();
  });

  it("what asks yes or no, and a list after words or a room's message, is the agent's, however soon after a command of the person's (review #2630)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), choiceLookMs: 30, ownListMs: 5000 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "grok", cwd: tmpdir() });
    await until(() => host.screenTail(info.id, 30).join("\n").includes("fake agent ready"));
    const choices = () => host.get(info.id)!.choices;
    const theirs = () => { expect(choices()!.own).toBe(true); expect(waitsForYou(host.get(info.id)!)).toBe(false); };
    const forYou = () => { expect(choices()!.own).toBeUndefined(); expect(waitsForYou(host.get(info.id)!)).toBe(true); expect(seatState(host.get(info.id)!)).toBe("waiting"); };
    // Its `/model` sent from the simple view, a model taken: theirs.
    const model = async () => {
      host.byPerson(info.id, { command: true });
      host.write(info.id, "/model\r");
      await until(() => choices() !== null);
      theirs();
      host.byPerson(info.id, { took: true });
      host.choose(info.id, 0, choices()!.options[0]!.label);
      await until(() => choices() === null);
    };
    const asked = async (line: string) => { host.write(info.id, `${line}\r`); await until(() => choices() !== null); forYou(); };
    // Grok's question before a tool, the first thing after: it asks yes or no.
    await model();
    await asked("grokperm");
    host.choose(info.id, 3, "No, reject (type to add feedback)");
    await until(() => choices() === null);
    // Words sent from the simple view, then a list of its own.
    await model();
    host.byPerson(info.id, { plain: true });
    await asked("menu");
    host.choose(info.id, 0, choices()!.options[0]!.label);
    await until(() => choices() === null);
    // The same typed on a full keyboard.
    await model();
    host.byPerson(info.id, { data: "go on\r" });
    await asked("menu");
    host.choose(info.id, 0, choices()!.options[0]!.label);
    await until(() => choices() === null);
    // A room's message given it.
    await model();
    host.write(info.id, "setup-done\r");
    await until(() => host.screenTail(info.id, 5).some((l) => /^❯\s*$/u.test(l)));
    expect(await host.say(info.id, "from the room")).toBe(true);
    await until(() => host.screenTail(info.id, 30).join("\n").includes("got: from the room"));
    await asked("menu");
    // Which lists ask yes or no.
    const { asksYesOrNo } = await import("../src/terminals/screenChoices.js");
    const list = (...labels: string[]) => ({ title: "Allow?", selected: 0, options: labels.map((label) => ({ label })) });
    expect(asksYesOrNo(list("Yes", "Yes, allow all edits during this session (shift+tab)", "No, and tell Claude what to do differently (esc)"))).toBe(true);
    expect(asksYesOrNo(list("Yes, run command", "No, cancel"))).toBe(true);
    expect(asksYesOrNo({ title: "Do you trust the contents of this directory?", selected: 0, options: [{ label: "Proceed" }, { label: "Quit" }] })).toBe(true);
    expect(asksYesOrNo(list("gpt-6-sol (current)", "gpt-6-luna", "Not now"))).toBe(false);
    expect(asksYesOrNo(list("Yesterday's session", "Today's session"))).toBe(false);
  });

  it("words sent once a list the person opened has left its screen, before it is read as gone, end it: the list after them is the agent's (review #2658)", async () => {
    // A look comes a while after a draw here, so that what is sent falls between the two.
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), choiceLookMs: 400, ownListMs: 5000 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    await until(() => host.get(info.id)!.title === "fake agent");
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    const choices = () => host.get(info.id)!.choices;
    const screen = () => host.screenTail(info.id, 30).join("\n");
    // Its /model opened from the simple view and a model taken: its screen says so, the list is still read as up.
    const taken = async () => {
      host.byPerson(info.id, { command: true });
      host.write(info.id, "/model\r");
      await until(() => choices()?.own === true);
      host.byPerson(info.id, { took: true });
      host.choose(info.id, 0, choices()!.options[0]!.label);
      await until(() => screen().includes("Model changed") && !screen().includes("Select Model and Effort"));
      expect(choices()!.own).toBe(true);
    };
    for (const sent of [{ plain: true }, { data: "go on\r" }] as const) {
      await taken();
      events.length = 0;
      host.byPerson(info.id, sent);
      // Gone at once, and the screens told so.
      expect(choices()).toBeNull();
      expect(events).toContainEqual({ type: "choices", choices: null });
      host.write(info.id, "menu\r");
      await until(() => choices() !== null);
      expect(choices()!.own).toBeUndefined();
      expect(waitsForYou(host.get(info.id)!)).toBe(true);
      host.choose(info.id, 0, choices()!.options[0]!.label);
      await until(() => choices() === null);
    }
    // Nothing sent between: the list it changes into stays theirs (Codex's models, then how hard the one taken thinks).
    await taken();
    host.write(info.id, "menu\r");
    await new Promise((r) => setTimeout(r, 600));
    expect(choices()!.own).toBe(true);
    // Words while their list still stands go into it: it stays theirs.
    host.byPerson(info.id, { plain: true });
    expect(choices()!.own).toBe(true);
  });

  it("a list the person opened, left for a question that asks yes or no before it is read as gone: Enter or a row there is no row of theirs, and the list after is the agent's (review #2677)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), choiceLookMs: 400, ownListMs: 5000 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "grok", cwd: tmpdir() });
    const screen = () => host.screenTail(info.id, 30).join("\n");
    await until(() => screen().includes("fake agent ready"));
    const choices = () => host.get(info.id)!.choices;
    for (const answer of ["enter", "row"] as const) {
      host.byPerson(info.id, { command: true });
      host.write(info.id, "/model\r");
      await until(() => choices()?.own === true);
      host.byPerson(info.id, { took: true });
      host.choose(info.id, 0, choices()!.options[0]!.label);
      await until(() => screen().includes("Model changed") && !screen().includes("Select Model and Effort"));
      // At once Grok's question before a tool, their list still read as up.
      host.write(info.id, "grokperm\r");
      await until(() => screen().includes("Yes, proceed"));
      expect(choices()!.own).toBe(true);
      if (answer === "enter") { host.byPerson(info.id, { data: "\r" }); host.write(info.id, "\r"); }
      else { host.byPerson(info.id, { took: true }); host.choose(info.id, 3, "No, reject (type to add feedback)"); }
      // The question as it stands, the user's.
      expect(choices()).toMatchObject({ title: "Remove probe-file.txt as requested" });
      expect(choices()!.own).toBeUndefined();
      await until(() => screen().includes("permission:"));
      // What it asks next is the user's too.
      host.write(info.id, "menu\r");
      await until(() => choices()?.title === "Select Model and Effort");
      expect(choices()!.own).toBeUndefined();
      expect(waitsForYou(host.get(info.id)!)).toBe(true);
      host.choose(info.id, 0, choices()!.options[0]!.label);
      await until(() => choices() === null);
    }
  });

  it("offers Claude Code's question about a folder — rows without numbers — and takes a row of it (2026-11-10)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), choiceLookMs: 30 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    host.write(info.id, "trust\r");
    await until(() => host.get(info.id)!.choices !== null);
    expect(host.get(info.id)!.choices).toEqual({
      title: "Quick safety check: Is this a project you created or one you trust?", selected: 0,
      options: [{ label: "No, exit" }, { label: "Yes, I trust this folder" }],
      text: "Accessing workspace:\n/tmp/somewhere\nQuick safety check: Is this a project you created or one you trust?\nSecurity guide",
    });
    host.choose(info.id, 1, "Yes, I trust this folder");
    await until(() => text(events).includes("folder: Yes, I trust this folder"));
    await until(() => host.get(info.id)!.choices === null);
    // A program that ends with its list still drawn (the question answered "No") leaves none behind.
    host.write(info.id, "trust\r");
    await until(() => host.get(info.id)!.choices !== null);
    host.kill(info.id);
    await until(() => host.get(info.id)!.status === "exited");
    expect(host.get(info.id)!.choices).toBeNull();
    expect(events.filter((e) => e.type === "choices").pop()).toEqual({ type: "choices", choices: null });
  });

  it("says what the agent's screen printed for a command: the new lines above its input line (2026-10-08)", () => {
    const before = ["› 你好", "", "• 你好！有什么我可以帮你处理的？", "", "› Ask Codex to do anything", "  GPT-6-Sol high · ~/w"];
    expect(printedSince(before, ["› 你好", "", "• 你好！有什么我可以帮你处理的？", "", "• Daybreak off. Applies to new turns.", "", "› Ask Codex to do anything", "  GPT-6-Sol high · ~/w"]))
      .toBe("Daybreak off. Applies to new turns.");
    // Claude Code: the echo of what was typed is not it; its answer under it is.
    expect(printedSince(["❯ ", "────"], ["❯ /model opus", "  ⎿  Set model to Opus 5.5", "────────", "❯ ", "────────"])).toBe("Set model to Opus 5.5");
    expect(printedSince(before, before)).toBe("");
    // What changed under the input line (its status row) is not something said.
    expect(printedSince(before, [...before.slice(0, 5), "  GPT-6-Luna low · ~/w"])).toBe("");
  });

  it("pi's own rows are not something a command said; a path is not a command (user #940)", () => {
    // As pi 1.6.1 draws them: its input box's border with what it does, its footer, its extensions' row, its model hint.
    const piBefore = ["", "─────────────────────────", "", "─────────────────────────", "~/w", "0.0%/115k (auto)      local-model • thinking off"];
    const piAfter = [
      "", "──⋮ Working ─────────────", "──⋮ Compacting context... (escape to cancel) ──", "", "─────────────────────────", "~/w",
      "5.7%/115k (auto)      local-model • thinking off", "↑50M ↓105k 67.6%/115k (auto)  local-model • medium", "?/115k (auto)  local-model",
      "  LOOP DONE   ↓ Jump to latest message · Ctrl+End", "  Only showing models from configured providers. Use /login to", "  add providers.",
    ];
    expect(printedSince(piBefore, piAfter)).toBe("");
    // What a command of its own printed still is.
    expect(printedSince(piBefore, [...piAfter, "Session name set: notes"])).toBe("Session name set: notes");
    expect(isAgentCommand("/model")).toBe(true);
    expect(isAgentCommand("  /compact keep the plan")).toBe(true);
    expect(isAgentCommand("/plugin:do x")).toBe(true);
    expect(isAgentCommand("/Users/me/Projects/demo-app 里有做了一半的，你来接")).toBe(false);
    expect(isAgentCommand("/tmp/x.txt")).toBe(false);
    expect(isAgentCommand("look at /model")).toBe(false);
  });

  it("tells the record's screens what a command printed on the agent's screen (2026-10-08)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    await new Promise((r) => setTimeout(r, 200));
    host.commanded(info.id);
    host.write(info.id, "/daybreak\r");
    await until(() => host.get(info.id)!.notices.length === 1, 4000);
    expect(host.get(info.id)!.notices[0]!.text).toContain("Daybreak on. Applies to new turns.");
    expect(events.filter((e) => e.type === "notices")).toHaveLength(1);
  });

  it("leaves Claude Code's spinner and tip rows out of what a command printed (2026-10-14)", () => {
    const before = ["⏺ 2. 换个浏览器再试", "", "❯ ", "────"];
    const after = ["⏺ 2. 换个浏览器再试", "  3. 还是不行的话，点 contact support", "", "✻ Crunched for 12s · done 11:30 PM", "", "· Waddling…",
      "  ⎿  Tip: Use Plan Mode to prepare for a complex request", "", "❯ ", "────"];
    expect(printedSince(before, after)).toBe("3. 还是不行的话，点 contact support");
  });

  it("reads nothing for a command sent while the agent works, and lets its notices go with the record they were said beside (2026-10-14)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    await until(() => host.get(info.id)!.title === "fake agent");
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    await host.hook(info.id, token, { event: "SessionStart", payload: { session_id: "th1" } });
    await new Promise((r) => setTimeout(r, 200));
    host.commanded(info.id);
    host.write(info.id, "/daybreak\r");
    await until(() => host.get(info.id)!.notices.length === 1, 4000);
    // A new record (`/clear`): the notice went with the old one.
    await host.hook(info.id, token, { event: "SessionStart", payload: { session_id: "th2" } });
    expect(host.get(info.id)!.notices).toEqual([]);
    expect(events.filter((e) => e.type === "notices").pop()).toEqual({ type: "notices", notices: [] });
    // At work: nothing is read.
    await host.hook(info.id, token, { event: "UserPromptSubmit", payload: {} });
    expect(host.get(info.id)!.status).toBe("working");
    host.commanded(info.id);
    host.write(info.id, "/daybreak\r");
    await new Promise((r) => setTimeout(r, 1800));
    expect(host.get(info.id)!.notices).toEqual([]);
  });

  it("reads an agent's own list of commands off its screen, and whether its input is empty (2026-10-08)", () => {
    // Codex 0.162's own snapshot of the list, above its input; Claude Code's, below it.
    expect(commandRows(["› /model     choose what model and reasoning effort to use", "  /memories  configure memory use and generation", "  /mcp       list MCP tools; use /mcp verbose or /mcp login <name>", "", "› /m", "", "  gpt-test default · /tmp/project"]))
      .toEqual([{ name: "model", description: "choose what model and reasoning effort to use" }, { name: "memories", description: "configure memory use and generation" }, { name: "mcp", description: "list MCP tools; use /mcp verbose or /mcp login <name>" }]);
    expect(commandRows(["❯ /", "────", "  /add-dir          Add a new working directory", "  /prompts:fix      Fix it"]).map((c) => c.name)).toEqual(["add-dir", "prompts:fix"]);
    expect(commandRows(["• see /usr/local/bin  for more", "text /model  x"])).toEqual([]);
    const row = (text: string, dimFrom = Infinity) => ({ text, dim: [...text].map((_, i) => i >= dimFrom) });
    expect(inputEmpty([row("• hello"), row("› Ask Codex to do anything", 2), row("  GPT-6-Sol high")])).toBe(true);
    expect(inputEmpty([row("❯ "), row("────")])).toBe(true);
    expect(inputEmpty([row("› half a thought")])).toBe(false);
    expect(inputEmpty([row("no input line here")])).toBe(false);
  });

  it("goes on with a Chat Room's waiting messages when a turn ends: Claude Code as added context, Codex as the reason not to stop (docs/chatroom-v0.md §12)", async () => {
    const waiting = new Map<string, string>();
    const told: string[] = [];
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), mail: (id, takes) => { told.push(`${takes}`); const text = waiting.get(id) ?? null; waiting.delete(id); return takes ? text : null; },
      turnSaid: (_id, said) => { told.push(`said ${String(said)}`); } });
    closers.push(() => host.closeAll());
    const tokenOf = (id: string) => (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
    const claude = await host.spawn({ harness: "claude-code", cwd: tmpdir() }), codex = await host.spawn({ harness: "codex", cwd: tmpdir() });
    // Nothing waits: it stops, as before.
    expect(await host.hook(claude.id, tokenOf(claude.id), { event: "Stop", payload: {} })).toBeNull();
    expect(host.get(claude.id)!.status).toBe("idle");
    waiting.set(claude.id, "[Room r · #1]"); waiting.set(codex.id, "[Room r · #2]");
    expect(await host.hook(claude.id, tokenOf(claude.id), { event: "Stop", payload: { last_assistant_message: "done" } })).toEqual({ hookSpecificOutput: { hookEventName: "Stop", additionalContext: "[Room r · #1]" } });
    expect(await host.hook(codex.id, tokenOf(codex.id), { event: "Stop", payload: {} })).toEqual({ decision: "block", reason: "[Room r · #2]" });
    // It is at work again, not at rest.
    expect(host.get(claude.id)!.status).toBe("working");
    expect(host.get(codex.id)!.status).toBe("working");
    // What it said last is told before what waits is given (a room posts it for a turn it started; user #586).
    expect(told).toEqual(["said undefined", "true", "said done", "true", "said undefined", "true"]);
  });

  it("learns an agent's own commands from a terminal running it: types `/`, walks its list, takes the `/` out (2026-10-08)", async () => {
    const launcher = fakeLauncher(() => "http://127.0.0.1:9", true);
    const host = new TerminalHost({ launcher: (req) => { const plan = launcher(req); return { ...plan, env: { ...plan.env, FAKE_SLASH: "1" } }; } });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    await until(() => host.get(info.id)!.title === "fake agent");
    expect(host.commandsOf(info.id)).toBeNull();
    // Its input is not on the screen yet: nothing is typed, nothing learned.
    await host.learnCommands(info.id);
    expect(host.commandsOf(info.id)).toBeNull();
    // At work: not now either.
    host.write(info.id, "raw\r");   // keys reach it one by one, as they reach a real agent
    await new Promise((r) => setTimeout(r, 100));
    host.write(info.id, "suggest try this\r");   // draws an input line with only its dim words in it
    await new Promise((r) => setTimeout(r, 150));
    await host.hook(info.id, token, { event: "UserPromptSubmit", payload: {} });
    await host.learnCommands(info.id);
    expect(host.commandsOf(info.id)).toBeNull();
    await host.hook(info.id, token, { event: "Stop", payload: {} });
    await host.learnCommands(info.id);
    expect(host.commandsOf(info.id)!.map((c) => c.name).sort()).toEqual(["compact", "daybreak", "diff", "model", "new", "quit", "status"]);
    expect(host.commandsOf(info.id)!.find((c) => c.name === "daybreak")!.description).toBe("turn Daybreak on or off");
    // The `/` is out of its input again, and another terminal of the same program has the list without being read.
    await until(() => inputEmpty(screenRows((host as unknown as { sessions: Map<string, { term: Parameters<typeof screenRows>[0] }> }).sessions.get(info.id)!.term, 30)));
    const other = await host.spawn({ harness: "codex", cwd: tmpdir() });
    expect(host.commandsOf(other.id)!.length).toBe(7);
  }, 20_000);

  it("keeps a reply a screen sent until the agent's record holds it, or it turns out not to have been a message (2026-10-08)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), sentRestMs: 120 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    const sent = () => host.get(info.id)!.sent.map((r) => r.text);
    await until(() => host.get(info.id)!.title === "fake agent");
    await hook("SessionStart", { source: "startup" });
    // Sent, and its turn begins: shown from the moment it was sent, through the turn, until the record has it.
    host.replied(info.id, "  把重试次数改成 3 \n", 0);
    expect(sent()).toEqual(["把重试次数改成 3"]);
    expect(events.filter((e) => e.type === "sent").pop()).toMatchObject({ replies: [{ text: "把重试次数改成 3", files: 0 }] });
    await hook("UserPromptSubmit");
    await new Promise((r) => setTimeout(r, 300));
    expect(sent()).toEqual(["把重试次数改成 3"]);   // at work: not given up
    // One more while it works (it waits its turn), then the record holds the first.
    host.replied(info.id, "顺便跑一下测试", 1);
    const [first, second] = host.get(info.id)!.sent;
    host.confirmSent(info.id, [first!.id]);
    expect(sent()).toEqual(["顺便跑一下测试"]);
    host.confirmSent(info.id, ["nope"]);
    expect(events.filter((e) => e.type === "sent")).toHaveLength(3);   // nothing told for nothing changed
    // The turn ends and the next begins at once with what waited: kept across the moment at rest.
    await hook("Stop");
    await new Promise((r) => setTimeout(r, 40));
    await hook("UserPromptSubmit");
    await new Promise((r) => setTimeout(r, 300));
    expect(sent()).toEqual(["顺便跑一下测试"]);
    host.confirmSent(info.id, [second!.id]);
    expect(sent()).toEqual([]);
    // The agent's own commands are not messages; nor is what was typed while it rests and began no turn (an answer
    // to a question on its own screen): that one leaves after a moment.
    await hook("Stop");
    host.replied(info.id, "/model opus");
    host.replied(info.id, "!ls");
    host.replied(info.id, "   ");
    expect(sent()).toEqual([]);
    host.replied(info.id, "2");
    expect(sent()).toEqual(["2"]);
    await until(() => sent().length === 0);
    expect(events.filter((e) => e.type === "sent").pop()).toEqual({ type: "sent", replies: [] });
    // No more than a few are kept.
    await hook("UserPromptSubmit");
    for (let i = 0; i < 9; i++) host.replied(info.id, `message ${i}`);
    expect(sent()).toEqual(["message 3", "message 4", "message 5", "message 6", "message 7", "message 8"]);
  });

  it("is at work on Compact while Claude Code's screen says it compacts, and what it was before afterwards (2026-10-07)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), compactLookMs: 40 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const hook = (event: string, payload: Record<string, unknown> = {}) => host.hook(info.id, token, { event, payload });
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    const now = () => { const t = host.get(info.id)!; return [t.status, t.activity?.tool ?? null]; };
    const is = (status: string, tool: string | null) => until(() => now()[0] === status && now()[1] === tool);
    await until(() => host.get(info.id)!.title === "fake agent");
    await hook("SessionStart", { source: "startup" });
    // You asked for it at rest (`/compact` is a local command: no hook says it began).
    host.write(info.id, "compacting\r");
    await is("working", "Compact");
    expect(host.get(info.id)!.activity).toEqual({ tool: "Compact", target: "" });
    expect(events.some((e) => e.type === "activity" && e.activity?.tool === "Compact")).toBe(true);
    // Done: the SessionStart that follows a compaction says so at once, before its line has left the screen.
    await hook("SessionStart", { source: "compact" });
    expect(now()).toEqual(["idle", null]);
    host.write(info.id, "compacted\r");
    await new Promise((r) => setTimeout(r, 250));
    expect(now()).toEqual(["idle", null]);
    expect(host.lastTurn(info.id)).toBeNull();   // not a turn: nothing to report
    // Cancelled or failed, no hook says anything: its line leaving the screen does.
    await new Promise((r) => setTimeout(r, 1500));   // (the line of the one before is believed again after a moment)
    host.write(info.id, "compacting\r");
    await is("working", "Compact");
    host.write(info.id, "compacted\r");
    await is("idle", null);
    expect(host.lastTurn(info.id)).toBeNull();
    // Its context fills up in the middle of a turn: at work before, at work after, its sub-agents kept — the
    // SessionStart that follows a compaction no longer puts a working terminal at rest.
    await hook("UserPromptSubmit");
    await hook("SubagentStart", { agent_id: "a1", agent_type: "Explore" });
    await hook("PreToolUse", { tool_name: "Bash", tool_input: { command: "npm test" } });
    host.write(info.id, "compacting\r");
    await is("working", "Compact");
    await hook("SubagentStop", { agent_id: "a9", agent_type: "summary" });   // a helper of its own stops meanwhile: not the end
    expect(now()).toEqual(["working", "Compact"]);
    await hook("SessionStart", { source: "compact" });
    expect(now()).toEqual(["working", null]);
    expect(host.get(info.id)!.subagents.map((a) => a.id)).toEqual(["a1"]);
    host.write(info.id, "compacted\r");
    await hook("PreToolUse", { tool_name: "Read", tool_input: { file_path: "/w/a.ts" } });
    expect(now()).toEqual(["working", "Read"]);
    await hook("Stop", { last_assistant_message: "好了" });
    expect(now()).toEqual(["idle", null]);
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true, line: "好了" });
    // No hook is added for it: Claude Code prints a hook's command into the terminal after every compaction.
    expect(Object.keys(claudeHookSettings("hook").hooks as object)).not.toContain("PreCompact");
    // Another agent's screen is not read for Claude Code's words.
    const other = await host.spawn({ harness: "codex", cwd: tmpdir() });
    await until(() => host.get(other.id)!.title === "fake agent");
    const otherToken = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(other.id)!.hookToken;
    await host.hook(other.id, otherToken, { event: "Stop", payload: {} });
    host.write(other.id, "compacting\r");
    await new Promise((r) => setTimeout(r, 300));
    expect(host.get(other.id)!.activity).toBeNull();
  });

  it("turns Codex's Daybreak switch by its own command and follows it: read from its companion, typed only when it stands otherwise (2026-10-07)", async () => {
    // The fake agent flips on `/daybreak` and says how it stands, as Codex's TUI does; the companion here answers
    // what the TUI would have saved on its server — the last such line.
    let said = "";
    const stands = () => { const all = [...said.matchAll(/Daybreak (on|off)\. Applies/g)]; return all.length ? all.at(-1)![1] === "on" : false; };
    const asked: (string | null | undefined)[] = [];
    const plan = fakeLauncher(() => "http://127.0.0.1:9", true);
    const launcher: Launcher = (req) => ({ ...plan(req), ...(req.harness === "codex" ? { companion: {
      start: async () => ({ args: plan(req).args, env: plan(req).env }), attach: () => undefined, stop: () => undefined, reportsStatus: false,
      daybreak: async (session?: string | null) => { asked.push(session); return stands(); },
    } } : {}) });
    const host = new TerminalHost({ launcher, daybreakWaitMs: 1500 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    expect(info.daybreak).toBe(false);   // read as it starts
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => { events.push(e); if (e.type === "output" || e.type === "snapshot") said += e.data; });
    await until(() => host.get(info.id)!.title === "fake agent");
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    await host.hook(info.id, token, { event: "SessionStart", payload: { session_id: "th1" } });
    const typed = () => [...said.matchAll(/Daybreak (on|off)\. Applies/g)].length;
    // On: its command typed once, its companion asked (of the session its hooks named) until it says so.
    expect(await host.askDaybreak(info.id, true)).toBe(true);
    expect(typed()).toBe(1);
    expect(asked.at(-1)).toBe("th1");
    expect(host.get(info.id)!.daybreak).toBe(true);
    expect(events.filter((e) => e.type === "daybreak")).toEqual([{ type: "daybreak", on: true }]);
    // Already so: nothing typed (the command only flips).
    expect(await host.askDaybreak(info.id, true)).toBe(true);
    expect(typed()).toBe(1);
    // Turned in the terminal itself: its screen names the switch, the companion is asked, the screens are told.
    host.write(info.id, "/daybreak\r");
    await until(() => host.get(info.id)!.daybreak === false);
    expect(events.filter((e) => e.type === "daybreak").at(-1)).toEqual({ type: "daybreak", on: false });
    // While it works too (Codex takes the command then; it holds from the next turn).
    await host.hook(info.id, token, { event: "UserPromptSubmit", payload: {} });
    expect(await host.askDaybreak(info.id, true)).toBe(true);
    // Not while something waits for an answer: the keys would go there.
    const gone = new AbortController();
    const card = host.hook(info.id, token, { event: "PermissionRequest", payload: { tool_name: "Bash", tool_input: { command: "ls" } } }, gone.signal);
    await expect(host.askDaybreak(info.id, false)).rejects.toMatchObject({ code: "busy" });
    gone.abort(); await card;
    // A terminal without the switch: no such thing to turn, and its info says none.
    const plain = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    expect(plain.daybreak).toBeNull();
    await expect(host.askDaybreak(plain.id, true)).rejects.toMatchObject({ code: "invalid" });
  });

  it("Codex that does not turn its Daybreak switch is said so, and what its companion says stands", async () => {
    const plan = fakeLauncher(() => "http://127.0.0.1:9", true);
    const launcher: Launcher = (req) => ({ ...plan(req), companion: { start: async () => ({ args: plan(req).args, env: plan(req).env }), attach: () => undefined, stop: () => undefined, reportsStatus: false, daybreak: async () => false } });
    const host = new TerminalHost({ launcher, daybreakWaitMs: 600 });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "codex", cwd: tmpdir() });
    await expect(host.askDaybreak(info.id, true)).rejects.toThrow(/did not turn it/);
    expect(host.get(info.id)!.daybreak).toBe(false);
  });

  it("a program that ends on an error by itself is a failed turn; one the service ended is not", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), killGraceMs: 200 });
    closers.push(() => host.closeAll());
    const crashed = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    host.write(crashed.id, "exit\r");   // the fake agent exits with code 3
    await until(() => host.get(crashed.id)!.status === "exited");
    expect(host.lastTurn(crashed.id)).toMatchObject({ ok: false, line: "进程退出（代码 3）" });
    const closed = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await host.stopped(closed.id);
    expect(host.get(closed.id)!.status).toBe("exited");
    expect(host.lastTurn(closed.id)).toBeNull();
  });

  it("a permission request answered in the terminal leaves the screens once the tool runs or the turn ends", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const ask = (file: string) => host.hook(info.id, token, { event: "PermissionRequest", payload: { tool_name: "Write", tool_input: { file_path: file } } });
    const first = ask("/tmp/a");
    const second = ask("/tmp/b");
    expect(host.get(info.id)!.permissions).toHaveLength(2);
    await host.hook(info.id, token, { event: "PostToolUse", payload: { tool_name: "Write", tool_input: { file_path: "/tmp/b" }, tool_response: {} } });
    expect(await second).toBeNull();
    expect(host.get(info.id)!.permissions.map((p) => p.summary)).toEqual(["Write: /tmp/a"]);
    await host.hook(info.id, token, { event: "Stop", payload: {} });
    expect(await first).toBeNull();
    expect(host.get(info.id)).toMatchObject({ status: "idle", permissions: [] });
  });

  it("remembers the tool it is using and since when it works, for the Live Activity; idle forgets the tool", async () => {
    let now = 1_000;
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), now: () => now });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    now = 5_000;
    await host.hook(info.id, token, { event: "PreToolUse", payload: { tool_name: "Bash", tool_input: { command: "npm   test" } } });
    expect(host.get(info.id)).toMatchObject({ status: "working", statusSince: 5_000, activity: { tool: "Bash", target: "npm test" } });
    now = 6_000;
    await host.hook(info.id, token, { event: "PreToolUse", payload: { tool_name: "Edit", tool_input: { file_path: "/w/a.ts", old_string: "x" } } });
    expect(host.get(info.id)).toMatchObject({ statusSince: 5_000, activity: { tool: "Edit", target: "/w/a.ts" } });
    expect(host.get(info.id)!.activity).not.toHaveProperty("note");
    // What the agent says the command is for, in its own words (2026-10-07: its own app says that, not the command):
    // one line, with the activity.
    await host.hook(info.id, token, { event: "PreToolUse", payload: { tool_name: "Bash", tool_input: { command: "cat > x <<'EOF'\n…", description: "Write the patch\n  and run it" } } });
    expect(host.get(info.id)!.activity).toEqual({ tool: "Bash", target: "cat > x <<'EOF' …", note: "Write the patch and run it" });
    now = 9_000;
    await host.hook(info.id, token, { event: "Stop", payload: {} });
    expect(host.get(info.id)).toMatchObject({ status: "idle", statusSince: 9_000, activity: null });
  });

  it("keeps the protected paths closed in every permission mode (PreToolUse)", async () => {
    const floor = (tool: string, input: Record<string, unknown>) => (tool === "Bash" && String(input.command).includes("local-token") ? "denied by AgentSwitch" : null);
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), floor });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir(), mode: "bypass" });
    expect(host.get(info.id)!.mode).toBe("bypass");
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    expect(await host.hook(info.id, token, { event: "PreToolUse", payload: { tool_name: "Bash", tool_input: { command: "cat ~/x/local-token" } } }))
      .toEqual({ hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: "denied by AgentSwitch" } });
    expect(await host.hook(info.id, token, { event: "PreToolUse", payload: { tool_name: "Bash", tool_input: { command: "ls" } } })).toBeNull();
    expect(host.get(info.id)!.status).toBe("working");
  });

  it("owns only the session it started: a fork's new one, never the original or one `/resume`d inside it", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const tokenOf = (id: string) => (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
    const report = (id: string, session: string) => host.hook(id, tokenOf(id), { event: "SessionStart", payload: { session_id: session } });
    const fresh = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await report(fresh.id, "new-1");
    await report(fresh.id, "someone-elses");   // `/resume someone-elses` typed inside it
    expect(host.get(fresh.id)!.agentSessionId).toBe("someone-elses");
    expect(host.ownSession(fresh.id)).toBe("new-1");
    const fork = await host.spawn({ harness: "claude-code", cwd: tmpdir(), resume: "orig", fork: true });
    await report(fork.id, "orig");
    expect(host.ownSession(fork.id)).toBeNull();
    await report(fork.id, "fork-1");
    expect(host.ownSession(fork.id)).toBe("fork-1");
    const same = await host.spawn({ harness: "claude-code", cwd: tmpdir(), resume: "orig" });
    await report(same.id, "orig");
    expect(host.ownSession(same.id)).toBeNull();
  });

  it("refuses a hook call with the wrong token, and a launcher that cannot start the agent", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await expect(host.hook(info.id, "not-the-token", { event: "Stop", payload: {} })).rejects.toThrow(/hook token/);
    const broken = new TerminalHost({ launcher: () => { throw new Error("codex is not installed on this Mac"); } });
    await expect(broken.spawn({ harness: "codex", cwd: tmpdir() })).rejects.toThrow(/not installed/);
  });
});

describe("terminals over HTTP", () => {
  async function start(elsewhere?: ElsewhereCheck) {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-terminals-"));
    const cwd = mkdtempSync(join(tmpdir(), "agentswitch-terminal-cwd-"));
    let base = "";
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const daemon = buildDaemon(cfg, { terminalLauncher: fakeLauncher(() => base, true), ...(elsewhere ? { terminalElsewhere: elsewhere } : {}) });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const server = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { server.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const call = async (method: string, path: string, body?: unknown, auth = true) => {
      const res = await fetch(base + path, { method, headers: { ...(auth ? { authorization: `Bearer ${token}` } : {}), ...(body ? { "content-type": "application/json" } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    return { home, cwd, base, token, call, daemon };
  }

  /** The SSE stream read into `events` until `stop()`. */
  function follow(base: string, token: string, id: string, query = "") {
    const events: { event: string; data: any }[] = [];
    const ctl = new AbortController();
    void (async () => {
      const res = await fetch(`${base}/terminals/${id}/stream${query}`, { headers: { authorization: `Bearer ${token}` }, signal: ctl.signal });
      const reader = res.body!.getReader();
      const dec = new TextDecoder();
      let buf = "";
      for (;;) {
        const { value, done } = await reader.read();
        if (done) return;
        buf += dec.decode(value, { stream: true });
        let i;
        while ((i = buf.indexOf("\n\n")) >= 0) {
          const frame = buf.slice(0, i);
          buf = buf.slice(i + 2);
          const event = /^event: (.*)$/m.exec(frame)?.[1];
          const data = /^data: (.*)$/m.exec(frame)?.[1];
          if (event && data) events.push({ event, data: JSON.parse(data) });
        }
      }
    })().catch(() => undefined);
    closers.push(() => ctl.abort());
    return events;
  }

  it("in bypass, a command that deletes nothing is allowed for the user once they switch it on, and only then (user #4673)", async () => {
    const { home, cwd, base, token, call } = await start();
    // (The settings of whoever runs this test may have Claude Code ask on purpose: a home of its own.)
    const was = process.env.HOME;
    process.env.HOME = home;
    closers.push(() => { if (was === undefined) delete process.env.HOME; else process.env.HOME = was; });
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    const events = follow(base, token, id);
    const printed = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    const cards = async () => (await call("GET", `/terminals/${id}`)).json.terminal.permissions as { id: string; summary: string }[];
    let n = 0;
    const run = async (command: string, mode = "bypassPermissions") => { n += 1; expect((await call("POST", `/terminals/${id}/write`, { data: `run ${n} ${mode} ${command}\r` })).status).toBeLessThan(300); return n; };
    const answered = (k: number, how: string) => until(() => printed().includes(`run ${k}: ${how}`));
    const carded = async (command: string, mode?: string) => {
      const k = await run(command, mode);
      await untilAsked(async () => (await cards()).length === 1);
      expect((await cards())[0]!.summary).toBe(`Bash: ${command}`);
      await call("POST", `/terminals/${id}/permissions/${(await cards())[0]!.id}`, { decision: "deny" });
      await answered(k, "deny");
    };
    await until(() => events.length > 0);
    // Off as it comes.
    expect((await call("GET", "/settings/terminals")).json).toEqual({ bypassAllow: false });
    await carded("ls");
    expect((await call("PUT", "/settings/terminals", { bypassAllow: "yes" })).status).toBe(400);
    expect(await call("PUT", "/settings/terminals", { bypassAllow: true })).toMatchObject({ status: 200, json: { bypassAllow: true } });
    // On: answered with no card, and written down without the command.
    await answered(await run("ls -la"), "allow");
    expect(events.filter((e) => e.event === "permission")).toHaveLength(1);
    const lines = readFileSync(join(home, "terminals", "audit.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l)).filter((l) => l.via === "service");
    expect(lines.map(({ ts: _ts, ...l }) => l)).toEqual([{ terminal: id, action: "permission", via: "service", detail: { decision: "allow", tool: "Bash", bypass: true } }]);
    // A deletion, and any other mode, are the user's as before.
    await carded("rm -rf build");
    await carded("ls", "default");
    // Off again: at once.
    await call("PUT", "/settings/terminals", { bypassAllow: false });
    await carded("ls");
  });

  it("Retry of a failure that is not there types nothing and says why (review #4301)", async () => {
    const { cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    await until(() => screen().includes("fake agent ready"));
    const not = await call("POST", `/terminals/${id}/retry`, { session: null, failedAt: 1 });
    expect(not.status).toBe(409);
    expect(not.json.code).toMatch(/^(changed|blocked)$/);
    expect(not.json.error).toBeTruthy();
    expect((await call("POST", `/terminals/${id}/retry`, { session: null })).status).toBe(400);
    expect(await call("POST", "/terminals/none/retry", { session: null, failedAt: 1 })).toMatchObject({ status: 404, json: { code: "gone" } });
    expect(screen()).not.toContain("continue");
  });

  it("a screen that shows the record, not the terminal, gets no screen content and is told what the agent is doing (simple-view-v0 §4)", async () => {
    const { cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    const terminal = follow(base, token, id);
    const record = follow(base, token, id, "?view=record");
    await until(() => terminal.some((e) => e.event === "snapshot"));
    // At once: what it is doing now (nothing yet), its status, the requests waiting.
    await until(() => record.some((e) => e.event === "activity") && record.some((e) => e.event === "permissions"));
    expect(record.find((e) => e.event === "activity")!.data).toMatchObject({ activity: null, subagents: [] });

    expect((await call("POST", `/terminals/${id}/input`, { text: "tool" })).status).toBe(200);
    await until(() => record.some((e) => e.event === "activity" && e.data.activity?.tool === "Bash"));
    expect(record.findLast((e) => e.event === "activity")!.data.activity).toEqual({ tool: "Bash", target: "npm test" });
    expect(record.some((e) => e.event === "status" && e.data.status === "working")).toBe(true);
    await until(() => terminal.some((e) => e.event === "output" && String(e.data.data).includes("tool used")));
    // Neither sees the other's: no screen for the record, no `activity` for a terminal's screen (older apps do not know it).
    expect(record.some((e) => e.event === "snapshot" || e.event === "output")).toBe(false);
    expect(terminal.some((e) => e.event === "activity" || e.event === "record")).toBe(false);
    // It draws no terminal, so it never owns the size.
    expect((await call("GET", `/terminals/${id}`)).json.terminal.sizedBy ?? null).toBeNull();
  });

  it("a record's screen is told the session the terminal goes to at once, and its record as soon as its file is there (2026-10-16)", async () => {
    // User: cc和codex就修一下有的时候消息同步不及时的问题. A screen learnt a new session (a `/clear`, the first message of
    // a terminal) only from the terminals' list, read every 3–4 s, and the service looked for its file every 2 s.
    const home = mkdtempSync(join(tmpdir(), "agentswitch-terminals-"));
    const cwd = mkdtempSync(join(tmpdir(), "agentswitch-terminal-cwd-"));
    const records = mkdtempSync(join(tmpdir(), "agentswitch-records-"));
    const project = join(records, "claude", "-w");
    mkdirSync(project, { recursive: true });
    let base = "";
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "", watchSessions: true };
    const daemon = buildDaemon(cfg, { terminalLauncher: fakeLauncher(() => base, true), sessionSources: { claudeProjects: join(records, "claude"), codexSessions: join(records, "codex"), opencodeDb: join(records, "none.db"), excluded: [] } });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const server = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { server.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const created = await fetch(`${base}/terminals`, { method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, body: JSON.stringify({ harness: "claude-code", cwd }) });
    const id = ((await created.json()) as { terminal: { id: string } }).terminal.id;
    const record = follow(base, token, id, "?view=record");
    const host = daemon.terminals!;
    const hookToken = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
    await until(() => record.some((e) => e.event === "activity"));
    const file = join(project, "b2.jsonl");
    const said = Date.now();
    await host.hook(id, hookToken, { event: "SessionStart", payload: { session_id: "b2", transcript_path: file } });
    await until(() => record.some((e) => e.event === "record" && e.data.session === "b2"), 1500);
    expect(Date.now() - said).toBeLessThan(1000);
    expect(record.find((e) => e.event === "record" && e.data.session === "b2")!.data.rev).toBe("");
    // Its first message: the record follows within a look or two, not at the search's next turn.
    await new Promise((r) => setTimeout(r, 100));
    const wrote = Date.now();
    writeFileSync(file, JSON.stringify({ type: "user", uuid: "u1", sessionId: "b2", cwd, timestamp: new Date().toISOString(), message: { role: "user", content: "第一句" } }) + "\n");
    await until(() => record.some((e) => e.event === "record" && e.data.session === "b2" && e.data.rev !== ""), 1500);
    expect(Date.now() - wrote).toBeLessThan(900);
  });

  it("Claude Code's prompt suggestion is read off its screen while it rests: dim words in its empty input", async () => {
    // 2026-10-07, user: 有的时候cli会进行回复预测，这个也做出来，按tap补全. The shape is the real screen's (2.1.292).
    const dim = (text: string, from = 2): ScreenRow => ({ text, dim: [...text].map((_, x) => x >= from) });
    const plain = (text: string): ScreenRow => ({ text, dim: [...text].map(() => false) });
    const rule = plain("─".repeat(40));
    expect(suggestionOnScreen([plain("⏺ Should I add this one too?"), rule, dim("❯ add both"), rule, plain("  ⏸ manual mode on")])).toBe("add both");
    expect(suggestionOnScreen([rule, dim("❯\u00a0run the tests"), rule])).toBe("run the tests");
    // Nothing offered; typing in it; an example from before the first message; no input line at all.
    expect(suggestionOnScreen([rule, plain("❯"), rule])).toBeNull();
    expect(suggestionOnScreen([rule, plain("❯ "), rule])).toBeNull();
    expect(suggestionOnScreen([rule, plain("❯ add both"), rule])).toBeNull();
    expect(suggestionOnScreen([rule, { text: "❯ add both", dim: [false, false, true, true, true, true, false, true, true, true] }, rule])).toBeNull();
    expect(suggestionOnScreen([rule, dim('❯ Try "fix the lint errors"'), rule])).toBeNull();
    expect(suggestionOnScreen([plain("⏺ done"), plain("  ? for shortcuts")])).toBeNull();
    // The last input line is the one: what was sent earlier is above it.
    expect(suggestionOnScreen([plain("❯ Read notes.md"), plain("⏺ It is a list."), rule, dim("❯ add a third item"), rule])).toBe("add a third item");
    expect(modeOnScreen(["  ⏸ manual mode on · ← for agents"])).toBe("default");

    const { cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    const offered = () => events.filter((e) => e.event === "suggestion").map((e) => e.data.text);
    const info = async () => (await call("GET", `/terminals/${id}`)).json.terminal as { status: string; suggestion: string | null };
    const say = (text: string) => call("POST", `/terminals/${id}/input`, { text, seal: false });
    await until(() => screen().includes("fake agent ready"));
    expect((await info()).suggestion).toBeNull();
    // At rest, its input shows what it offers.
    await say("suggest add both");
    await until(() => offered().includes("add both"));
    expect((await info()).suggestion).toBe("add both");
    // You typed there yourself: not a suggestion.
    await say("typed add both of them");
    await until(() => offered().length === 2);
    expect((await info()).suggestion).toBeNull();
    await say("suggest run the tests");
    await until(() => offered().length === 3);
    // It works again: gone at once, and not read while it works.
    await say("tool");
    await untilAsked(async () => (await info()).status === "working");
    await until(() => offered().length === 4);
    await say("suggest not while it works");
    await new Promise((r) => setTimeout(r, 500));
    expect((await info()).suggestion).toBeNull();
    expect(offered()).toEqual(["add both", null, "run the tests", null]);
    // Another agent's screen is not read for one.
    const other = (await call("POST", "/terminals", { harness: "codex", cwd })).json.terminal.id as string;
    await call("POST", `/terminals/${other}/input`, { text: "suggest add both", seal: false });
    await new Promise((r) => setTimeout(r, 600));
    expect(((await call("GET", `/terminals/${other}`)).json.terminal as { suggestion: string | null }).suggestion).toBeNull();
  });

  it("a reply's @: the files of the terminal's folder by name, a name that starts with what was typed first", async () => {
    // 2026-10-07, user: 我输入/的时候输入框应该给我提示应有的选项，包括其他cli里应有的特殊符号也一样.
    const files = ["README.md", "src/api/terminals.ts", "src/terminals/host.ts", "tests/terminals.test.ts", "docs/terminal-v0.md", "src/term.ts"];
    expect(matchFiles(files, "term")).toEqual(["src/term.ts", "docs/terminal-v0.md", "src/api/terminals.ts", "tests/terminals.test.ts", "src/terminals/host.ts"]);
    expect(matchFiles(files, "HOST")).toEqual(["src/terminals/host.ts"]);
    // Nothing typed: the files nearest the folder's top first.
    expect(matchFiles(files, "")).toEqual(["README.md", "docs/terminal-v0.md", "src/term.ts", "tests/terminals.test.ts", "src/api/terminals.ts", "src/terminals/host.ts"]);
    expect(matchFiles(files, "", 2)).toHaveLength(2);
    expect(matchFiles(files, "nothing-like-it")).toEqual([]);

    const { cwd, call } = await start();
    mkdirSync(join(cwd, "src", "deep"), { recursive: true });
    mkdirSync(join(cwd, "node_modules", "left-pad"), { recursive: true });
    mkdirSync(join(cwd, ".cache"), { recursive: true });
    for (const f of ["src/retry.ts", "src/deep/retry-policy.ts", "notes.md", "node_modules/left-pad/retry.js", ".cache/retry.tmp"]) writeFileSync(join(cwd, f), "x");
    // Not a repository: walked, without what nobody mentions.
    expect(await folderFiles(cwd, () => 1)).toEqual(expect.arrayContaining(["src/retry.ts", "src/deep/retry-policy.ts", "notes.md"]));
    expect((await folderFiles(cwd, () => 2)).some((f) => f.includes("node_modules") || f.startsWith("."))).toBe(false);
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    expect((await call("GET", `/terminals/${id}/files?q=retry`)).json).toEqual({ files: ["src/retry.ts", "src/deep/retry-policy.ts"] });
    expect((await call("GET", `/terminals/${id}/files?q=notes`)).json).toEqual({ files: ["notes.md"] });
    expect((await call("GET", "/terminals/nope/files?q=x")).status).toBe(404);
  });

  it("a screen changes how Claude Code asks: ⇧Tab pressed and its screen read until it names the mode; not one the session does not offer", async () => {
    // 2026-10-07, user: Bypass权限那一块要可以调整. The line under its input, newest first.
    expect(modeOnScreen(["⏵⏵ accept edits on (shift+tab to cycle)", "> ", "⏸ plan mode on (shift+tab to cycle)"])).toBe("plan");
    expect(modeOnScreen(["⏸ plan mode on (shift+tab to cycle)", "  ? for shortcuts"])).toBe("default");
    expect(modeOnScreen(["⏵⏵ bypass permissions on (shift+tab to cycle)"])).toBe("bypassPermissions");
    expect(modeOnScreen(["⏵⏵ auto mode on"])).toBe("auto");
    expect(modeOnScreen([])).toBe("default");

    const { home, cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    await until(() => screen().includes("fake agent ready"));
    expect((await call("GET", `/terminals/${id}`)).json.terminal.modeNow).toBeNull();
    // Its keys one at a time, as Claude Code's screen takes them.
    expect((await call("POST", `/terminals/${id}/input`, { text: "raw", seal: false })).status).toBe(200);
    await until(() => screen().includes("raw on"));
    // Two presses round to plan (the fake's round: default, acceptEdits, plan); the stream says the mode it is in.
    const first = await call("POST", `/terminals/${id}/mode`, { mode: "plan" });
    expect(first.json, JSON.stringify([first.status, first.json, (await call("GET", `/terminals/${id}`)).json.terminal.status])).toEqual({ ok: true, mode: "plan" });
    expect((await call("GET", `/terminals/${id}`)).json.terminal.modeNow).toBe("plan");
    await until(() => events.some((e) => e.event === "mode" && e.data.mode === "plan"));
    expect(screen().split("mode on").length - 1).toBe(1);
    // Already there: no key at all.
    const before = screen().length;
    expect((await call("POST", `/terminals/${id}/mode`, { mode: "plan" })).json).toEqual({ ok: true, mode: "plan" });
    expect(screen().length).toBe(before);
    // One more press is the round's start again.
    expect((await call("POST", `/terminals/${id}/mode`, { mode: "default" })).json).toEqual({ ok: true, mode: "default" });
    // A mode this session's round has not: once round and back where it began, said as such.
    const refused = await call("POST", `/terminals/${id}/mode`, { mode: "bypassPermissions" });
    expect(refused.status).toBe(400);
    expect((await call("GET", `/terminals/${id}`)).json.terminal.modeNow).toBe("default");
    expect((await call("POST", `/terminals/${id}/mode`, { mode: "yolo" })).status).toBe(400);
    expect((await call("POST", "/terminals/nope/mode", { mode: "plan" })).status).toBe(404);
    // Not while it works (the key would go to whatever has its screen).
    expect((await call("POST", `/terminals/${id}/input`, { text: "tool" })).status).toBe(200);
    await until(() => screen().includes("tool used"));
    expect((await call("POST", `/terminals/${id}/mode`, { mode: "plan" })).status).toBe(409);
    const audit = readFileSync(join(home, "terminals", "audit.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
    expect(audit.filter((a) => a.action === "mode").map((a) => a.detail.mode)).toEqual(["plan", "plan", "default"]);
    // Another agent chooses on its own screen.
    const codex = (await call("POST", "/terminals", { harness: "codex", cwd })).json.terminal.id as string;
    expect((await call("POST", `/terminals/${codex}/mode`, { mode: "plan" })).status).toBe(400);
  });

  it("a screen changes how hard Claude Code thinks: its own command typed, also while it works; not for an agent with a picker of its own", async () => {
    const { home, cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd, effort: "medium" })).json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    await until(() => screen().includes("fake agent ready"));
    expect((await call("GET", `/terminals/${id}`)).json.terminal.effort).toBe("medium");
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "high" })).json).toEqual({ ok: true });
    await until(() => screen().includes("got: /effort high"));
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "ultra" })).status).toBe(400);
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "high; rm" })).status).toBe(400);
    expect((await call("POST", "/terminals/nope/effort", { effort: "high" })).status).toBe(404);
    // While it works: Claude Code takes it for the next request of the turn.
    expect((await call("POST", `/terminals/${id}/input`, { text: "tool" })).status).toBe(200);
    await until(() => screen().includes("tool used"));
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "max" })).status).toBe(200);
    await until(() => screen().includes("got: /effort max"));
    const audit = readFileSync(join(home, "terminals", "audit.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
    expect(audit.filter((a) => a.action === "effort").map((a) => a.detail.effort)).toEqual(["high", "max"]);
    const codex = (await call("POST", "/terminals", { harness: "codex", cwd })).json.terminal.id as string;
    expect((await call("POST", `/terminals/${codex}/effort`, { effort: "high" })).status).toBe(400);
    expect((await call("POST", `/terminals/${codex}/model`, { model: "gpt-6-sol" })).status).toBe(400);
  });

  it("pi takes both from a screen too, in its own commands: `/model <provider/id>` and `/thinking <level>`, while it rests", async () => {
    // 2026-10-07, user: codex不能hook掉它的模型选择…其他的agent也是. Seen on pi 0.87.1: "Model: …", "Thinking level: xhigh".
    const { cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "pi", cwd, effort: "medium" })).json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    const info = async () => (await call("GET", `/terminals/${id}`)).json.terminal as { status: string; effort: string | null; modelNow: string | null };
    await until(() => screen().includes("fake agent ready"));
    // Its status comes from its output here (no hooks in this test): at rest once it has been quiet.
    await untilAsked(async () => (await info()).status === "idle");
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "xhigh" })).json).toEqual({ ok: true });
    await until(() => screen().includes("got: /thinking xhigh"));
    await untilAsked(async () => (await info()).status === "idle");
    expect((await info()).effort).toBe("xhigh");
    // pi's own levels, not Claude Code's: `off` is one, `ultra` is not.
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "off" })).status).toBe(200);
    await until(() => screen().includes("got: /thinking off"));
    await untilAsked(async () => (await info()).status === "idle");
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "ultra" })).status).toBe(400);
    expect((await call("POST", `/terminals/${id}/model`, { model: "anthropic/claude-haiku-4-5" })).json).toEqual({ ok: true });
    await until(() => screen().includes("/model anthropic/claude-haiku-4-5") || screen().includes("to anthropic/claude-haiku-4-5") || screen().includes("set: anthropic/claude-haiku-4-5"));
    expect((await info()).modelNow).toBe("anthropic/claude-haiku-4-5");
    expect(events.filter((e) => e.event === "model").map((e) => e.data.model)).toEqual(["anthropic/claude-haiku-4-5"]);
  });

  it("a screen changes the agent's model: its own command typed, Claude Code's question skipped for that one change, the new model told (simple-view-v0 §5.4)", async () => {
    const { home, cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd, model: "opus" })).json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    await until(() => screen().includes("fake agent ready"));
    expect((await call("GET", `/terminals/${id}`)).json.terminal).toMatchObject({ model: "opus", modelNow: null });
    // Nothing that reads as a flag or a second command; a terminal that is not there.
    expect((await call("POST", `/terminals/${id}/model`, { model: "--help" })).status).toBe(400);
    expect((await call("POST", `/terminals/${id}/model`, { model: "sonnet; rm -rf" })).status).toBe(400);
    expect((await call("POST", "/terminals/nope/model", { model: "sonnet" })).status).toBe(404);

    // Typed in the terminal itself: Claude Code's own question stands (the hook says nothing).
    expect((await call("POST", `/terminals/${id}/input`, { text: "/model haiku" })).status).toBe(200);
    await until(() => screen().includes("confirm switch to haiku?"));
    expect((await call("GET", `/terminals/${id}`)).json.terminal.modelNow).toBeNull();

    // Asked for by a screen: the command is typed, goes through at once, and the terminal says which model it is on.
    expect((await call("POST", `/terminals/${id}/model`, { model: "sonnet" })).json).toEqual({ ok: true });
    await until(() => screen().includes("model set: sonnet"));
    await until(() => events.some((e) => e.event === "model" && e.data.model === "sonnet"));
    expect((await call("GET", `/terminals/${id}`)).json.terminal).toMatchObject({ model: "opus", modelNow: "sonnet" });
    // The leave is for that one change: the next one typed in the terminal is asked about again.
    expect((await call("POST", `/terminals/${id}/input`, { text: "/model fable" })).status).toBe(200);
    await until(() => screen().includes("confirm switch to fable?"));
    const audit = readFileSync(join(home, "terminals", "audit.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
    expect(audit.find((a) => a.action === "model")).toMatchObject({ terminal: id, detail: { model: "sonnet" } });

    // While it works the command would wait in its queue as a message: refused. An agent with a picker of its own: refused.
    expect((await call("POST", `/terminals/${id}/input`, { text: "tool" })).status).toBe(200);
    await until(() => screen().includes("tool used"));
    expect((await call("POST", `/terminals/${id}/model`, { model: "opus" })).status).toBe(409);
    const codex = (await call("POST", "/terminals", { harness: "codex", cwd })).json.terminal.id as string;
    expect((await call("POST", `/terminals/${codex}/model`, { model: "gpt-6-luna" })).status).toBe(400);
  });

  it("start, stream, reply, a permission request through the hook answered from the API, audit, delete", async () => {
    const { home, cwd, base, token, call } = await start();
    expect((await call("GET", "/terminals", undefined, false)).status).toBe(401);
    expect((await call("POST", "/terminals", { harness: "claude-code", cwd: "relative/dir" })).status).toBe(400);

    const listed0 = await call("GET", "/terminals");
    expect(listed0.json).toMatchObject({ terminals: [], agents: ["claude-code", "codex", "opencode", "pi", "grok", "agy"] });
    // Each agent's models for the new terminal's menu, as people say them; pi has no catalog, nor Grok (it is asked).
    expect(Object.keys(listed0.json.models)).toEqual(["claude-code", "codex", "opencode", "pi", "grok", "agy"]);
    expect(listed0.json.models.pi).toEqual([]);
    for (const m of Object.values(listed0.json.models).flat() as { id: string; name: string }[]) expect(m.name.length).toBeGreaterThan(0);
    // A model id goes to the agent as `--model <id>`: nothing that reads as a flag.
    expect((await call("POST", "/terminals", { harness: "claude-code", cwd, model: "--dangerously-skip-permissions" })).status).toBe(400);
    // Black, whatever another program on this Mac is set to (user #1753).
    expect((await call("GET", "/terminals/style")).json).toMatchObject({ source: "default", theme: { background: "#000000" } });
    const created = await call("POST", "/terminals", { harness: "claude-code", cwd, cols: 90, rows: 24 });
    expect(created.status).toBe(201);
    const id = created.json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    await until(() => screen().includes("fake agent ready"));

    // `/` on the phone: this agent's commands in the terminal's folder (a command file of the project's among them).
    mkdirSync(join(cwd, ".claude", "commands"), { recursive: true });
    writeFileSync(join(cwd, ".claude", "commands", "ship.md"), "---\ndescription: Ship it\n---\nbody");
    const commands = (await call("GET", `/terminals/${id}/commands`)).json.commands as { name: string; source: string }[];
    expect(commands).toContainEqual(expect.objectContaining({ name: "ship", source: "project" }));
    expect(commands.some((c) => c.name === "compact" && c.source === "builtin")).toBe(true);
    expect((await call("GET", "/terminals/nope/commands")).status).toBe(404);

    expect((await call("POST", `/terminals/${id}/input`, { text: "hi from the phone" })).status).toBe(200);
    await until(() => screen().includes("got: hi from the phone"));
    // An empty line (⌃C here would really interrupt the agent: the terminal sends it SIGINT).
    expect((await call("POST", `/terminals/${id}/keys`, { keys: ["enter"] })).status).toBe(200);
    expect((await call("POST", `/terminals/${id}/keys`, { keys: ["rm -rf"] })).status).toBe(400);
    expect((await call("POST", `/terminals/${id}/keys`, { keys: ["click:999:2"] })).status).toBe(400);   // outside the screen
    expect((await call("POST", `/terminals/${id}/keys`, { keys: ["click:3:4;rm"] })).status).toBe(400);

    // The hook route takes the terminal's own hook token, never the local one, and not someone else's.
    const forged = await fetch(`${base}/terminals/hook`, { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${token}`, "x-agentswitch-terminal": id }, body: JSON.stringify({ event: "Stop", payload: {} }) });
    expect(forged.status).toBe(403);

    // "perm": the fake agent runs the real hook command with a PermissionRequest; it waits for a screen's answer.
    await call("POST", `/terminals/${id}/input`, { text: "perm" });
    const asked = await until(() => events.find((e) => e.event === "permission"));
    expect(asked.data.request).toMatchObject({ tool: "Bash", summary: "Bash: rm -rf build" });
    const listed = await call("GET", `/terminals/${id}`);
    expect(listed.json.terminal).toMatchObject({ status: "waiting", agentSessionId: "11111111-2222-3333-4444-555555555555" });
    const pid = asked.data.request.id as string;
    expect((await call("POST", `/terminals/${id}/permissions/${pid}`, { decision: "allow" })).status).toBe(200);
    await until(() => screen().includes("answer: "));
    expect(screen()).toContain('"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}');
    expect((await call("POST", `/terminals/${id}/permissions/${pid}`, { decision: "deny" })).status).toBe(404);
    expect((await call("PATCH", `/terminals/${id}`, { name: "发布前检查" })).json.terminal.name).toBe("发布前检查");

    const audit = readFileSync(join(home, "terminals", "audit.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
    expect(audit.map((a) => a.action)).toEqual(["create", "input", "keys", "input", "permission", "rename"]);
    expect(audit[1]).toMatchObject({ via: "local", detail: { length: 17 } });
    expect(audit[1].detail).not.toHaveProperty("sealed");   // nothing of a terminal's is sealed (2026-10-08)
    expect(JSON.stringify(audit)).not.toContain("hi from the phone");

    expect((await call("DELETE", `/terminals/${id}`)).status).toBe(200);
    await until(() => events.find((e) => e.event === "removed"));
    expect((await call("GET", `/terminals/${id}`)).status).toBe(404);
  });

  it("the hook program waits with node's plain HTTP request: its fetch gives up after five minutes, whatever it is told (2026-10-08)", () => {
    // Measured on the service's node (24.21): fetch → UND_ERR_HEADERS_TIMEOUT after 301 s under AbortSignal.timeout(29 min);
    // the same program with http.request held a 330 s wait and printed the answer. A card that waited five minutes
    // was dropped: the program ended with nothing, the agent asked in its terminal, the service took the card away.
    const source = readFileSync(HOOK_SCRIPT, "utf8");
    expect(source).toContain('import { request } from "node:http"');
    expect(source.replace(/\/\*[\s\S]*?\*\//g, "").replace(/\/\/.*$/gm, "")).not.toMatch(/\bfetch\s*\(/);
  });

  it("a question through the real hook command: answered from the API, checked, Other's words as written, never in the audit", async () => {
    // A terminal is not behind the credential gate (docs/profiles-v0.md §8, 2026-10-08): what is typed goes as written,
    // even when an older screen says `seal`.
    const { home, cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    await until(() => screen().includes("fake agent ready"));
    await call("POST", `/terminals/${id}/input`, { text: "ask" });
    const asked = await until(() => events.find((e) => e.event === "permission"));
    expect(asked.data.request).toMatchObject({ tool: "AskUserQuestion", summary: "日期格式化用哪个库？ · 发布前跑哪些检查？" });
    expect(asked.data.request.questions.map((q: { header: string }) => q.header)).toEqual(["Library", "Checks"]);
    const pid = asked.data.request.id as string;
    const answer = (body: unknown) => call("POST", `/terminals/${id}/permissions/${pid}`, body);
    // What an older screen's [ allow ] sends: refused with a reason (it would answer nothing), the request stays.
    expect(await answer({ decision: "allow" })).toMatchObject({ status: 400, json: { error: expect.stringContaining("提问") } });
    expect((await answer({ decision: "allow", answers: { "日期格式化用哪个库？": { labels: ["Moment"] } } })).status).toBe(400);
    expect((await answer({ decision: "allow", answers: { "别的问题？": { labels: ["Luxon"] } } })).status).toBe(400);
    expect((await call("GET", `/terminals/${id}`)).json.terminal.permissions).toHaveLength(1);
    const ok = await answer({ decision: "allow", seal: true, answers: { "日期格式化用哪个库？": { labels: ["Luxon"] }, "发布前跑哪些检查？": { labels: ["单元测试"], other: "先连 db（密码 hunter2）跑迁移" } } });
    expect(ok).toEqual({ status: 200, json: { ok: true, sealed: 0 } });
    await until(() => screen().includes("answer: "));
    const said = JSON.parse(screen().split("answer: ")[1]!.split("\r\n")[0]!.replace(/\r?\n/g, ""));
    expect(said.hookSpecificOutput.decision).toMatchObject({ behavior: "allow", updatedInput: {
      questions: [expect.objectContaining({ question: "日期格式化用哪个库？" }), expect.objectContaining({ question: "发布前跑哪些检查？" })],
      answers: { "日期格式化用哪个库？": "Luxon", "发布前跑哪些检查？": "单元测试, 先连 db（密码 hunter2）跑迁移" },
    } });
    expect((await answer({ decision: "deny" })).status).toBe(404);
    const audit = readFileSync(join(home, "terminals", "audit.jsonl"), "utf8").trim().split("\n").map((l) => JSON.parse(l));
    expect(audit.filter((a) => a.action === "permission")).toEqual([expect.objectContaining({ detail: { decision: "allow", tool: "AskUserQuestion" } })]);
    expect(JSON.stringify(audit)).not.toMatch(/Luxon|单元测试|hunter2/);
  });

  it("attaches a file: staged, moved out of the project, its path pasted into the prompt without sending; gone with the terminal", async () => {
    const { home, base, token, call } = await start();
    const created = await call("POST", "/terminals", { harness: "claude-code", cwd: tmpdir() });
    const id = created.json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    await until(() => screen().includes("fake agent ready"));
    const form = new FormData();
    form.append("file", new Blob([new Uint8Array([0x89, 0x50, 0x4e, 0x47])], { type: "image/png" }), "my shot.png");
    const staged = await (await fetch(`${base}/uploads`, { method: "POST", headers: { authorization: `Bearer ${token}` }, body: form })).json() as { files: { id: string }[] };
    expect((await call("POST", `/terminals/${id}/attach`, { uploads: ["nope-nope-nop"] })).status).toBe(400);
    const attached = await call("POST", `/terminals/${id}/attach`, { uploads: [staged.files[0]!.id] });
    expect(attached.status).toBe(200);
    const file = attached.json.files[0] as { name: string; path: string };
    expect(file.name).toBe("my-shot.png");
    expect(file.path).toBe(join(tmpdir(), "agentswitch-attach", id, "my-shot.png"));
    expect(existsSync(join(home, "attachments", id))).toBe(true);   // this service's own to delete (#4319)
    expect(existsSync(file.path)).toBe(true);
    await until(() => screen().includes("my-shot.png"));
    expect(screen()).not.toContain("got: ");   // pasted, not sent
    expect((await call("DELETE", `/terminals/${id}`)).status).toBe(200);
    expect(existsSync(join(tmpdir(), "agentswitch-attach", id))).toBe(false);
  });

  it("a folder already there by the terminal's id and not known to be this service's is used, and never deleted (review #4339)", async () => {
    const { home, cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    const dir = join(tmpdir(), "agentswitch-attach", id), old = join(dir, "old.txt"), mark = join(home, "attachments", id);
    const bad = () => call("POST", `/terminals/${id}/attach`, { uploads: ["nope-nope-nop"] });
    // Nothing made for an upload that is not there: nothing claimed either.
    expect((await bad()).status).toBe(400);
    expect(existsSync(mark)).toBe(false);
    mkdirSync(dir, { recursive: true });
    writeFileSync(old, "before");
    try {
      expect((await bad()).status).toBe(400);
      const form = new FormData();
      form.append("file", new Blob(["new"]), "new.txt");
      const staged = await (await fetch(`${base}/uploads`, { method: "POST", headers: { authorization: `Bearer ${token}` }, body: form })).json() as { files: { id: string }[] };
      expect((await call("POST", `/terminals/${id}/attach`, { uploads: [staged.files[0]!.id] })).status).toBe(200);
      expect(existsSync(join(dir, "new.txt"))).toBe(true);
      expect(existsSync(mark)).toBe(false);
      expect((await call("DELETE", `/terminals/${id}`)).status).toBe(200);
      expect(existsSync(old)).toBe(true);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });

  // 2026-10-11, user: 远程其他mac里codex的简略模式图片加载不出来. Codex's record names a picture sent to it by its place in the
  // terminal's folder, which goes with the terminal (docs/simple-view-v0.md §4).
  it("a Codex terminal's attached pictures are kept by the service when the terminal and its folder go", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-codex-pictures-")));
    const home = mkdtempSync(join(tmpdir(), "agentswitch-terminals-"));
    const pictures = new KeptPictures(join(home, "sessions", "pictures"));
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "", watchSessions: true };
    const daemon = buildDaemon(cfg, {
      terminalLauncher: fakeLauncher(() => "http://127.0.0.1:9", true),
      sessionSources: { claudeProjects: join(root, "claude"), codexSessions: join(root, "codex"), opencodeDb: join(root, "none.db"), excluded: [], pictures },
    });
    closers.push(() => daemon.close());
    const call = async (method: string, path: string, body?: unknown) => {
      const res = await daemon.api.request(path, { method, ...(body ? { headers: { "content-type": "application/json" }, body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    const png = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 1, 2]);
    const attach = async (harness: string) => {
      const id = (await call("POST", "/terminals", { harness, cwd: root })).json.terminal.id as string;
      const form = new FormData();
      form.append("file", new Blob([png], { type: "image/png" }), "shot.png");
      const staged = (await (await daemon.api.request("/uploads", { method: "POST", body: form })).json()) as { files: { id: string }[] };
      const file = (await call("POST", `/terminals/${id}/attach`, { uploads: [staged.files[0]!.id] })).json.files[0] as { path: string };
      expect(existsSync(file.path)).toBe(true);
      expect((await call("DELETE", `/terminals/${id}`)).status).toBe(200);
      expect(existsSync(file.path)).toBe(false);
      return file.path;
    };
    expect(pictures.sent(await attach("codex"))).toEqual({ type: "image/png", data: Buffer.from(png) });
    // Claude Code keeps the picture in its own record: nothing of its terminal's is copied.
    expect(pictures.sent(await attach("claude-code"))).toBeNull();
  });

  // Review #1129: a picture that could not be kept, the folder stays (for the sweep at start, or Settings › Storage).
  it("a Codex terminal's attachments stay when its pictures could not be kept", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-codex-pictures-")));
    const home = mkdtempSync(join(tmpdir(), "agentswitch-terminals-"));
    writeFileSync(join(home, "sessions"), "not a folder");   // the copies' folder cannot be made
    const pictures = new KeptPictures(join(home, "sessions", "pictures"), { root: home });
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "", watchSessions: true };
    const daemon = buildDaemon(cfg, {
      terminalLauncher: fakeLauncher(() => "http://127.0.0.1:9", true),
      sessionSources: { claudeProjects: join(root, "claude"), codexSessions: join(root, "codex"), opencodeDb: join(root, "none.db"), excluded: [], pictures },
    });
    closers.push(() => daemon.close());
    const call = async (method: string, path: string, body?: unknown) => {
      const res = await daemon.api.request(path, { method, ...(body ? { headers: { "content-type": "application/json" }, body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    const id = (await call("POST", "/terminals", { harness: "codex", cwd: root })).json.terminal.id as string;
    const form = new FormData();
    form.append("file", new Blob([new Uint8Array([0x89, 0x50, 0x4e, 0x47, 1, 2])], { type: "image/png" }), "shot.png");
    const staged = (await (await daemon.api.request("/uploads", { method: "POST", body: form })).json()) as { files: { id: string }[] };
    const file = (await call("POST", `/terminals/${id}/attach`, { uploads: [staged.files[0]!.id] })).json.files[0] as { path: string };
    expect((await call("DELETE", `/terminals/${id}`)).status).toBe(200);
    expect(existsSync(file.path)).toBe(true);
    rmSync(join(tmpdir(), "agentswitch-attach", id), { recursive: true, force: true });
  });

  // 2026-09-30, user: 图片只能插入到消息开头，选了直接发送……要和 cc 一样，给占位符，发送时按我输入的预期发过去.
  it("a reply with files where the user put them: text and each file's path pasted in order, then Enter", async () => {
    const { base, token, call } = await start();
    const created = await call("POST", "/terminals", { harness: "claude-code", cwd: tmpdir() });
    const id = created.json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    await until(() => screen().includes("fake agent ready"));
    // Each its own bytes: the same file again would be the one already there (user #1708).
    let made = 0;
    const stage = async (name: string) => {
      const form = new FormData();
      form.append("file", new Blob([new Uint8Array([0x89, 0x50, 0x4e, 0x47, made++])], { type: "image/png" }), name);
      return ((await (await fetch(`${base}/uploads`, { method: "POST", headers: { authorization: `Bearer ${token}` }, body: form })).json()) as { files: { id: string }[] }).files[0]!.id;
    };
    const shot = await stage("shot.png"), dropped = await stage("dropped.png");
    const sent = await call("POST", `/terminals/${id}/input`, {
      text: "看这张 [Image #1] 哪里不对 [File #9]", seal: false,
      attachments: [{ token: "[Image #1]", upload: shot }, { token: "[Image #2]", upload: dropped }],
    });
    expect(sent.json).toMatchObject({ ok: true, attached: 1 });
    const path = join(tmpdir(), "agentswitch-attach", id, "shot.png");
    await until(() => screen().includes(`got: 看这张 ${path} 哪里不对 [File #9]`));
    expect(existsSync(join(tmpdir(), "agentswitch-attach", id, "dropped.png"))).toBe(false);   // its placeholder was deleted
    expect((await call("POST", `/terminals/${id}/input`, { text: "x", attachments: [{ token: "[Image #1] rm", upload: shot }] })).status).toBe(400);

    // A file already on this Mac, by where it is (the Mac app's reply box, 2026-10-07): not copied, its path typed as a
    // terminal types a dropped file — one word, whatever is in its name. One staged and one by its path in one reply.
    const here = mkdtempSync(join(tmpdir(), "agentswitch-local files-"));
    const local = join(here, "屏幕截图 (2).png");
    writeFileSync(local, "png");
    const pasted = await stage("pasted.png");
    const both = await call("POST", `/terminals/${id}/input`, {
      text: "对比 [Image #1] 和 [Image #2]", seal: false,
      attachments: [{ token: "[Image #1]", path: local }, { token: "[Image #2]", upload: pasted }],
    });
    expect(both.json).toMatchObject({ ok: true, attached: 2 });
    const typed = local.replace(/[ ()]/g, "\\$&");
    await until(() => screen().includes(`got: 对比 ${typed} 和 ${join(tmpdir(), "agentswitch-attach", id, "pasted.png")}`));
    expect(existsSync(local)).toBe(true);
    // A folder dragged in: its path, as a terminal types it.
    expect((await call("POST", `/terminals/${id}/input`, { text: "在 [File #1] 里找", seal: false, attachments: [{ token: "[File #1]", path: here }] })).json).toMatchObject({ ok: true, attached: 1 });
    await until(() => screen().includes(`got: 在 ${here.replace(/ /g, "\\ ")} 里找`));
    // Not there, not absolute, a line hidden in it, both ways at once, neither.
    for (const attachment of [{ token: "[File #1]", path: join(here, "gone.txt") }, { token: "[File #1]", path: "relative.txt" },
      { token: "[File #1]", path: `${local}\nrm -rf ~` }, { token: "[File #1]", path: local, upload: shot }, { token: "[File #1]" }]) {
      expect((await call("POST", `/terminals/${id}/input`, { text: "看 [File #1]", seal: false, attachments: [attachment] })).status, JSON.stringify(attachment)).toBe(400);
    }
    expect((await call("DELETE", `/terminals/${id}`)).status).toBe(200);
  });

  it("reuses unchanged terminal attachments by name + sha256 on /input and /attach without re-uploading or -2 suffixes (#5378)", async () => {
    const { base, token, call } = await start();
    const created = await call("POST", "/terminals", { harness: "claude-code", cwd: tmpdir() });
    const id = created.json.terminal.id as string;
    const events = follow(base, token, id);
    const screen = () => events.filter((e) => e.event === "snapshot" || e.event === "output").map((e) => e.data.data).join("");
    await until(() => screen().includes("fake agent ready"));

    const stageBytes = async (name: string, bytes: Buffer) => {
      const form = new FormData();
      form.append("file", new Blob([new Uint8Array(bytes)], { type: "application/octet-stream" }), name);
      return ((await (await fetch(`${base}/uploads`, { method: "POST", headers: { authorization: `Bearer ${token}` }, body: form })).json()) as { files: { id: string }[] }).files[0]!.id;
    };
    const sha = (b: Buffer) => createHash("sha256").update(b).digest("hex");

    // Turn 1: upload a non-picture document via /input -> response reports placed files for client cache.
    const docBytes = Buffer.from("# Spec v1\nhello");
    const docId = await stageBytes("my spec.md", docBytes);
    const turn1 = await call("POST", `/terminals/${id}/input`, {
      text: "先看 [File #1]", seal: false,
      attachments: [{ token: "[File #1]", upload: docId }],
    });
    const docPath = join(tmpdir(), "agentswitch-attach", id, "my-spec.md");
    expect(turn1.status).toBe(200);
    expect(turn1.json).toMatchObject({
      ok: true, attached: 1,
      files: [{ token: "[File #1]", name: "my-spec.md", path: docPath, size: docBytes.length }],
    });
    await until(() => screen().includes(`got: 先看 ${docPath}`));

    // Turn 2: reuse via name + sha256 with ZERO upload -> types exact same path, no -2 file created.
    const turn2 = await call("POST", `/terminals/${id}/input`, {
      text: "再看 [File #1]", seal: false,
      attachments: [{ token: "[File #1]", reused: { name: "my-spec.md", sha256: sha(docBytes) } }],
    });
    expect(turn2.status).toBe(200);
    expect(turn2.json).toMatchObject({
      ok: true, attached: 1,
      files: [{ token: "[File #1]", name: "my-spec.md", path: docPath, size: docBytes.length }],
    });
    await until(() => screen().includes(`got: 再看 ${docPath}`));
    expect(existsSync(join(tmpdir(), "agentswitch-attach", id, "my-spec-2.md"))).toBe(false);

    // Mixed turn where reused file was swept on disk: 409 attachment-missing BEFORE consuming staged upload!
    rmSync(docPath);
    const extraBytes = Buffer.from("second file");
    const extraId = await stageBytes("extra.txt", extraBytes);
    const missing = await call("POST", `/terminals/${id}/input`, {
      text: "看 [File #1] 和 [File #2]", seal: false,
      attachments: [
        { token: "[File #1]", reused: { name: "my-spec.md", sha256: sha(docBytes) } },
        { token: "[File #2]", upload: extraId },
      ],
    });
    expect(missing.status).toBe(409);
    expect(missing.json).toMatchObject({ code: "attachment-missing", tokens: ["[File #1]"] });
    // Retry: only re-upload the missing file; the previously staged extraId is still intact and usable.
    const docRetryId = await stageBytes("my spec.md", docBytes);
    const retried = await call("POST", `/terminals/${id}/input`, {
      text: "看 [File #1] 和 [File #2]", seal: false,
      attachments: [
        { token: "[File #1]", upload: docRetryId },
        { token: "[File #2]", upload: extraId },
      ],
    });
    expect(retried.status).toBe(200);
    const extraPath = join(tmpdir(), "agentswitch-attach", id, "extra.txt");
    await until(() => screen().includes(`got: 看 ${docPath} 和 ${extraPath}`));

    // Validation rejects traversal, spaces, dotfiles, bad sha256, and combined upload+reused.
    for (const bad of [
      { token: "[File #1]", reused: { name: "../x.md", sha256: sha(docBytes) } },
      { token: "[File #1]", reused: { name: ".env", sha256: sha(docBytes) } },
      { token: "[File #1]", reused: { name: "a b.md", sha256: sha(docBytes) } },
      { token: "[File #1]", reused: { name: "my-spec.md", sha256: "not-a-hash" } },
      { token: "[File #1]", upload: "abcd1234ef56", reused: { name: "my-spec.md", sha256: sha(docBytes) } },
    ]) {
      expect((await call("POST", `/terminals/${id}/input`, { text: "看 [File #1]", attachments: [bad] })).status, JSON.stringify(bad)).toBe(400);
    }

    // /attach reports reusable: true, preserves mixed items order, and returns 409 without consuming staged uploads.
    const thirdBytes = Buffer.from("third");
    const thirdId = await stageBytes("third.txt", thirdBytes);
    const att1 = await call("POST", `/terminals/${id}/attach`, {
      items: [
        { reused: { name: "my-spec.md", sha256: sha(docBytes) } },
        { upload: thirdId },
      ],
    });
    expect(att1.status).toBe(200);
    expect(att1.json.reusable).toBe(true);
    const thirdPath = join(tmpdir(), "agentswitch-attach", id, "third.txt");
    expect((att1.json.files as { path: string }[]).map((f) => f.path)).toEqual([docPath, thirdPath]);

    // Missing reused item in /attach returns 409 with indices and leaves staged upload intact.
    rmSync(thirdPath);
    const fourthBytes = Buffer.from("fourth");
    const fourthId = await stageBytes("fourth.txt", fourthBytes);
    const attMiss = await call("POST", `/terminals/${id}/attach`, {
      items: [
        { upload: fourthId },
        { reused: { name: "third.txt", sha256: sha(thirdBytes) } },
      ],
    });
    expect(attMiss.status).toBe(409);
    expect(attMiss.json).toMatchObject({ code: "attachment-missing", indices: [1] });
    const attRetry = await call("POST", `/terminals/${id}/attach`, { uploads: [fourthId] });
    expect(attRetry.status).toBe(200);
    expect(attRetry.json.reusable).toBe(true);

    expect((await call("DELETE", `/terminals/${id}`)).status).toBe(200);
  });

  it("takes no reply while an agent that has no session yet shows a list of its own: the folder question is answered by a row (2026-11-10)", async () => {
    const { call, cwd } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    const info = async () => (await call("GET", `/terminals/${id}`)).json.terminal;
    await untilAsked(async () => (await info()).title === "fake agent");
    expect((await call("POST", `/terminals/${id}/write`, { data: "trust\r" })).status).toBe(200);
    await untilAsked(async () => (await info()).choices !== null);
    expect((await info()).agentSessionId ?? null).toBeNull();
    const refused = await call("POST", `/terminals/${id}/input`, { text: "hello" });
    expect(refused.status).toBe(409);
    expect(refused.json.code).toBe("choices");
    expect((await call("POST", `/terminals/${id}/choices`, { pick: 1, label: "Yes, I trust this folder" })).status).toBe(200);
    await untilAsked(async () => (await info()).choices === null);
    expect((await call("POST", `/terminals/${id}/input`, { text: "hello" })).status).toBe(200);
  });

  it("a command of the agent's own entered on a screen makes the list that comes up the person's; words, the mouse's reports and focus do not (user #2547)", async () => {
    const { call, cwd } = await start();
    const id = (await call("POST", "/terminals", { harness: "codex", cwd })).json.terminal.id as string;
    const info = async () => (await call("GET", `/terminals/${id}`)).json.terminal;
    await untilAsked(async () => (await info()).title === "fake agent");
    const taken = async () => {
      const now = (await info()).choices;
      expect((await call("POST", `/terminals/${id}/choices`, { pick: 0, label: now.options[0].label })).status).toBe(200);
      await untilAsked(async () => (await info()).choices === null);
    };
    // Moved over and clicked into, then words: the list that comes up is not the person's.
    expect((await call("POST", `/terminals/${id}/write`, { data: "\x1b[I\x1b[<35;4;2M\x1b[<0;4;2M\x1b[<0;4;2m" })).status).toBe(200);
    expect((await call("POST", `/terminals/${id}/write`, { data: "\x15menu\r" })).status).toBe(200);
    await untilAsked(async () => (await info()).choices !== null);
    expect((await info()).choices.own).toBeUndefined();
    expect(waitsForYou(await info())).toBe(true);
    await taken();
    // `/model` and Enter from a full keyboard: theirs, and no call for their hand on the Live Activity's rows.
    expect((await call("POST", `/terminals/${id}/write`, { data: "/model\r" })).status).toBe(200);
    await untilAsked(async () => (await info()).choices !== null);
    expect((await info()).choices.own).toBe(true);
    expect(waitsForYou(await info())).toBe(false);
    await taken();
    // The same sent from the simple view.
    expect((await call("POST", `/terminals/${id}/input`, { text: "/model" })).status).toBe(200);
    await untilAsked(async () => (await info()).choices !== null);
    expect((await info()).choices.own).toBe(true);
    // A row of it taken, then words sent from the simple view: the list that comes up after them is the agent's
    // (review #2630).
    await taken();
    expect((await call("POST", `/terminals/${id}/input`, { text: "menu" })).status).toBe(200);
    await untilAsked(async () => (await info()).choices !== null);
    expect((await info()).choices.own).toBeUndefined();
    expect(waitsForYou(await info())).toBe(true);
  });

  it("a terminal opens in any folder, the home folder too, and reads the local token; tasks keep their rules (2026-09-30)", async () => {
    const { home, call, daemon } = await start();
    const created = await call("POST", "/terminals", { harness: "claude-code", cwd: "~" });
    expect(created.status).toBe(201);
    expect(created.json.terminal.cwd).toBe(homedir());
    expect((await call("POST", "/terminals", { harness: "claude-code", cwd: join(home, "no-such-folder") })).status).toBe(400);
    const host = daemon.terminals!;
    const id = created.json.terminal.id as string;
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
    const pre = (tool: string, input: Record<string, unknown>) => host.hook(id, token, { event: "PreToolUse", payload: { tool_name: tool, tool_input: input } });
    expect(await pre("Bash", { command: `cat "${join(home, "local-token")}"` })).toBeNull();
    expect(await pre("Edit", { file_path: join(home, "CONTEXT.md") })).toBeNull();
    expect(await pre("Read", { file_path: join(home, "browser-profiles", "slot-1", "Cookies") })).toBeNull();
    const gate = process.env.SECRET_GATE_HOME ?? join(homedir(), ".secret-gate");
    expect(await pre("Read", { file_path: join(gate, "keys", "default.key") })).toMatchObject({ hookSpecificOutput: { permissionDecision: "deny" } });
  });

  it("git status for the tree's folders only, looked at again after the agent's tool call there (2026-09-30)", async () => {
    const { cwd, call, daemon } = await start();
    execFileSync("git", ["init", "-q", "-b", "main"], { cwd });
    writeFileSync(join(cwd, "a.txt"), "a");
    const created = await call("POST", "/terminals", { harness: "claude-code", cwd });
    const at = created.json.terminal.cwd as string;
    const first = await call("GET", "/folders/git");
    expect(first.json.folders).toEqual({ [at]: { branch: "main", changed: 1, ahead: 0, behind: 0 } });
    // A path the caller names is not looked at: the route takes none.
    expect(Object.keys((await call("GET", `/folders/git?path=${encodeURIComponent(tmpdir())}`)).json.folders)).toEqual([at]);
    writeFileSync(join(cwd, "b.txt"), "b");
    const host = daemon.terminals!;
    const id = created.json.terminal.id as string;
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
    await host.hook(id, token, { event: "PostToolUse", payload: { tool_name: "Write", tool_input: { file_path: join(cwd, "b.txt") } } });
    let changed = 0;
    for (let i = 0; i < 50 && changed !== 2; i++) {
      changed = (await call("GET", "/folders/git")).json.folders[at]?.changed;
      if (changed !== 2) await new Promise((r) => setTimeout(r, 20));
    }
    expect(changed).toBe(2);
  });

  it("bypass can be chosen from a paired device too (the phone asks first); every terminal may switch to it later", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-terminals-"));
    const cwd = mkdtempSync(join(tmpdir(), "agentswitch-terminal-cwd-"));
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const daemon = buildDaemon(cfg, { terminalLauncher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => daemon.close());
    const post = (body: unknown, env?: object) => daemon.api.request("/terminals", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }, env);
    const fromPhone = await post({ harness: "claude-code", cwd, mode: "bypass" }, markRemote({}, { deviceId: "phone" }));
    expect(fromPhone.status).toBe(201);
    expect(((await fromPhone.json()) as { terminal: { mode: string } }).terminal.mode).toBe("bypass");
    const fromMac = await post({ harness: "claude-code", cwd, mode: "bypass" });
    expect(((await fromMac.json()) as { terminal: { mode: string } }).terminal.mode).toBe("bypass");
  });

  it("says whether a record's entry is the reply that was sent: by when and by its first words (2026-10-08)", () => {
    const reply = { id: "r1", text: "把重试次数改成 3，然后把所有测试跑一遍，失败的列出来", at: 100_000, files: 0 };
    const user = (ts: number, text: string): RecordItem => ({ type: "user", id: `u${ts}`, ts, text });
    expect(holdsReply([user(100_400, reply.text)], reply)).toBe(true);
    expect(holdsReply([user(98_500, reply.text)], reply)).toBe(true);    // the two clocks' rounding
    expect(holdsReply([user(90_000, reply.text)], reply)).toBe(false);   // the same words said before: not this one
    expect(holdsReply([user(100_400, "把重试次数改成 3，然后把所有测试跑一遍，失败的…")], reply)).toBe(true);   // cut short in the record
    expect(holdsReply([user(100_400, "  第一行\n\n第二行 ")], { ...reply, text: "第一行\n第二行" })).toBe(true);   // however its blank space is kept
    expect(holdsReply([user(100_400, "另一句话")], reply)).toBe(false);
    expect(holdsReply([{ type: "answer", id: "a", ts: 100_400, text: reply.text }], reply)).toBe(false);
    // One that went with files reads otherwise in the record: the time decides.
    expect(holdsReply([user(100_400, "看这张 [Image #1]")], { ...reply, text: "看这张 /tmp/a.png", files: 1 })).toBe(true);
    expect(holdsReply([user(90_000, "看这张 [Image #1]")], { ...reply, files: 1 })).toBe(false);
  });

  it("shows what was sent on the record's screens, over the API: on the terminal, in the stream, typed without entering not (2026-10-08)", async () => {
    const { cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    const terminal = follow(base, token, id);
    const record = follow(base, token, id, "?view=record");
    await until(() => terminal.some((e) => e.event === "snapshot" && String(e.data.data).includes("fake agent ready")) || terminal.some((e) => e.event === "output" && String(e.data.data).includes("fake agent ready")));
    expect((await call("POST", `/terminals/${id}/input`, { text: "half a thought", submit: false, seal: false })).status).toBe(200);
    expect((await call("GET", `/terminals/${id}`)).json.terminal.sent).toEqual([]);
    expect((await call("POST", `/terminals/${id}/input`, { text: "hello there", seal: false })).status).toBe(200);
    const sent = (await call("GET", `/terminals/${id}`)).json.terminal.sent as { text: string; files: number }[];
    expect(sent.map((r) => [r.text, r.files])).toEqual([["hello there", 0]]);
    await until(() => record.some((e) => e.event === "sent"));
    expect(record.find((e) => e.event === "sent")!.data.replies).toMatchObject([{ text: "hello there" }]);
    expect(terminal.some((e) => e.event === "sent" || e.event === "progress")).toBe(false);   // a screen that draws the terminal sees it typed there
    // A screen that opens later is told what is still waiting.
    const late = follow(base, token, id, "?view=record");
    await until(() => late.some((e) => e.event === "sent"));
    expect(late.find((e) => e.event === "sent")!.data.replies).toMatchObject([{ text: "hello there" }]);
  });

  it("a reply is typed as written, whatever an older screen asks for", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-terminals-"));
    const cwd = mkdtempSync(join(tmpdir(), "agentswitch-terminal-cwd-"));
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const daemon = buildDaemon(cfg, { terminalLauncher: fakeLauncher(() => "http://127.0.0.1:9", false) });
    closers.push(() => daemon.close());
    const req = (path: string, body: unknown) => daemon.api.request(path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }, markRemote({}, { deviceId: "phone" }));
    const created = (await (await req("/terminals", { harness: "codex", cwd })).json()) as { terminal: { id: string } };
    const id = created.terminal.id;
    const events: TerminalEvent[] = [];
    daemon.terminals!.subscribe(id, null, (e) => events.push(e));
    await until(() => text(events).includes("fake agent ready"));
    // Until 2026-10-08 this went through the sealer (the default); an older phone still says `seal`, which is not read.
    expect(await (await req(`/terminals/${id}/input`, { text: "pw hunter2" })).json()).toEqual({ ok: true, sealed: 0, attached: 0 });
    expect(await (await req(`/terminals/${id}/input`, { text: "again hunter2", seal: true })).json()).toEqual({ ok: true, sealed: 0, attached: 0 });
    // A phone points at the Mac's files only inside its scope (docs/files-v0.md §7.5): its home folder by default,
    // and this temporary folder is not in it.
    writeFileSync(join(cwd, "notes.txt"), "x");
    const outside = await req(`/terminals/${id}/input`, { text: "看 [File #1]", seal: false, attachments: [{ token: "[File #1]", path: join(cwd, "notes.txt") }] });
    expect(outside.status).toBe(403);
    expect(await outside.json()).toMatchObject({ code: "scope" });
    await until(() => text(events).includes("got: pw hunter2") && text(events).includes("got: again hunter2"));
    expect(await (await req(`/terminals/${id}/input`, { text: "ls -la", seal: false })).json()).toEqual({ ok: true, sealed: 0, attached: 0 });
    await until(() => text(events).includes("got: ls -la"));
  });

  it("opens a terminal in its folder as the disk spells it, and lists it so (2026-10-17: one folder showed as two)", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-terminals-"));
    const root = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-terminal-cwd-")));
    mkdirSync(join(root, "Pi"));
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const daemon = buildDaemon(cfg, { terminalLauncher: fakeLauncher(() => "http://127.0.0.1:9", false) });
    closers.push(() => daemon.close());
    // A Mac's disk ignores case: `pi` is `Pi`. A disk that tells them apart has no `pi` here, and the terminal is refused.
    const asked = await daemon.api.request("/terminals", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ harness: "codex", cwd: join(root, "pi") }) });
    if (!existsSync(join(root, "pi"))) { expect(asked.status).toBe(400); return; }
    const made = (await asked.json()) as { terminal: { id: string; cwd: string } };
    expect(made.terminal.cwd).toBe(join(root, "Pi"));
    const listed = (await (await daemon.api.request("/terminals")).json()) as { terminals: { id: string; cwd: string; workdir: string }[] };
    expect(listed.terminals.find((t) => t.id === made.terminal.id)).toMatchObject({ cwd: join(root, "Pi"), workdir: join(root, "Pi") });
  });

  it("a paired device gives a path of this node's in a reply only inside its scope, and only while this node lets paired devices read files (docs/files-v0.md §7.5)", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-terminals-"));
    const cwd = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-terminal-cwd-")));
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const daemon = buildDaemon(cfg, { terminalLauncher: fakeLauncher(() => "http://127.0.0.1:9", false) });
    closers.push(() => daemon.close());
    const { device } = registerDevice(daemon.devices, { name: "iPhone", platform: "ios" });
    const phone = markRemote({}, { deviceId: device.id });
    const json = (method: string, body: unknown) => ({ method, headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    const req = (path: string, body: unknown) => daemon.api.request(path, json("POST", body), phone);
    const id = ((await (await req("/terminals", { harness: "codex", cwd })).json()) as { terminal: { id: string } }).terminal.id;
    const events: TerminalEvent[] = [];
    daemon.terminals!.subscribe(id, null, (e) => events.push(e));
    await until(() => text(events).includes("fake agent ready"));
    writeFileSync(join(cwd, "notes.txt"), "x");
    const give = () => req(`/terminals/${id}/input`, { text: "看 [File #1]", seal: false, attachments: [{ token: "[File #1]", path: join(cwd, "notes.txt") }] });
    // The device's scope is set on this node (its own listener): this folder only.
    const set = await daemon.app.request(`/devices/${device.id}/files`, json("PUT", { mode: "folders", folders: [cwd] }));
    expect(await set.json()).toEqual({ ok: true, files: { mode: "folders", folders: [cwd] } });
    expect(((await (await daemon.app.request("/devices")).json()) as { id: string; files: unknown }[]).find((d) => d.id === device.id)?.files).toEqual({ mode: "folders", folders: [cwd] });
    expect(await (await give()).json()).toMatchObject({ ok: true, attached: 1 });
    await until(() => text(events).includes(`got: 看 ${join(cwd, "notes.txt")}`));
    // Read through the Files routes as well, by the same scope.
    expect((await daemon.api.request(`/files?path=${encodeURIComponent(cwd)}`, {}, phone)).status).toBe(200);
    expect((await daemon.api.request(`/files?path=${encodeURIComponent(tmpdir())}`, {}, phone)).status).toBe(200);
    expect((await daemon.api.request(`/files/stat?path=${encodeURIComponent(home)}`, {}, phone)).status).toBe(403);
    // Off on this node: neither.
    expect(await (await daemon.app.request("/settings/mesh", json("PUT", { files: false }))).json()).toEqual({ keyboard: true, files: false, changes: true });
    const off = await give();
    expect(off.status).toBe(403);
    expect(await off.json()).toMatchObject({ code: "files-off" });
    expect((await daemon.api.request(`/files?path=${encodeURIComponent(cwd)}`, {}, phone)).status).toBe(403);
    // Even with files-off, a paired device may still upload and reuse attachments inside this terminal's own attachDir (#5378).
    const upForm = new FormData();
    const upBytes = Buffer.from("remote-doc");
    upForm.append("file", new Blob([new Uint8Array(upBytes)], { type: "text/plain" }), "doc.txt");
    const upRes = await daemon.api.request("/uploads", { method: "POST", body: upForm }, phone);
    expect(upRes.status).toBe(200);
    const upId = ((await upRes.json()) as { files: { id: string }[] }).files[0]!.id;
    expect((await req(`/terminals/${id}/input`, { text: "传 [File #1]", seal: false, attachments: [{ token: "[File #1]", upload: upId }] })).status).toBe(200);
    const reusedRes = await req(`/terminals/${id}/input`, {
      text: "再传 [File #1]", seal: false,
      attachments: [{ token: "[File #1]", reused: { name: "doc.txt", sha256: createHash("sha256").update(upBytes).digest("hex") } }],
    });
    expect(reusedRes.status).toBe(200);
    expect(await reusedRes.json()).toMatchObject({ ok: true, attached: 1, files: [{ token: "[File #1]", name: "doc.txt" }] });
    // This node's own screens still may, and never AgentSwitch's own credential places.
    expect((await daemon.api.request(`/files?path=${encodeURIComponent(cwd)}`)).status).toBe(200);
    writeFileSync(join(home, "local-token"), "t");
    const locked = await daemon.api.request(`/terminals/${id}/input`, json("POST", { text: "看 [File #1]", seal: false, attachments: [{ token: "[File #1]", path: join(home, "local-token") }] }));
    expect(locked.status).toBe(403);
    expect(await locked.json()).toMatchObject({ code: "locked" });
    // A device removed forgets its scope; a bad scope is refused.
    expect((await daemon.app.request(`/devices/${device.id}/files`, json("PUT", { mode: "folders", folders: [join(cwd, "notes.txt")] }))).status).toBe(400);
    expect((await daemon.app.request(`/devices/${device.id}`, { method: "DELETE" })).status).toBe(200);
    expect((await daemon.app.request(`/devices/${device.id}/files`, json("PUT", { mode: "all" }))).status).toBe(404);
    expect(remoteAllowed("PUT", `/devices/${device.id}/files`)).toBe(false);
    expect(((await (await daemon.app.request("/node")).json()) as { has: string[] }).has).toContain("files");
  });

  it("another node's real terminal screen types with keystrokes as they are, unless this node says paired nodes may not (docs/mesh-v0.md §10)", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-terminals-"));
    const cwd = mkdtempSync(join(tmpdir(), "agentswitch-terminal-cwd-"));
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const daemon = buildDaemon(cfg, { terminalLauncher: fakeLauncher(() => "http://127.0.0.1:9", false) });
    closers.push(() => daemon.close());
    const node = markRemote({}, { deviceId: "node-b" });
    const req = (path: string, body: unknown) => daemon.api.request(path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }, node);
    const id = ((await (await req("/terminals", { harness: "codex", cwd })).json()) as { terminal: { id: string } }).terminal.id;
    const events: TerminalEvent[] = [];
    daemon.terminals!.subscribe(id, null, (e) => events.push(e));
    await until(() => text(events).includes("fake agent ready"));
    expect(await (await req(`/terminals/${id}/write`, { data: "keys from afar\r" })).json()).toEqual({ ok: true });
    await until(() => text(events).includes("got: keys from afar"));
    // Set on the node itself: the local listener's route, which the remote list does not name.
    const set = await daemon.app.request("/settings/mesh", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ keyboard: false }) });
    expect(await set.json()).toEqual({ keyboard: false, files: true, changes: true });
    expect(remoteAllowed("PUT", "/settings/mesh")).toBe(false);
    const refused = await req(`/terminals/${id}/write`, { data: "x" });
    expect(refused.status).toBe(403);
    expect(((await (await daemon.app.request("/node")).json()) as { has: string[] }).has).not.toContain("keyboard");
    // This node's own screens type as before.
    expect((await daemon.api.request(`/terminals/${id}/write`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ data: "own\r" }) })).status).toBe(200);
  });

  it("continues a session in place, once: the same terminal again, a session open elsewhere refused unless forked", async () => {
    const asked: string[] = [];
    const { cwd, call } = await start(async (harness, id) => {
      asked.push(`${harness}:${id}`);
      return id === "busy" ? { pid: 4242, app: "iTerm2" } : null;
    });
    const first = await call("POST", "/terminals/resume", { harness: "claude-code", cwd, agentSessionId: "s-1", title: "发布前检查" });
    expect(first.status).toBe(201);
    expect(first.json.terminal).toMatchObject({ resumedFrom: "s-1", agentSessionId: "s-1", forked: false, name: "发布前检查" });
    // Already open here: that terminal, not a second writer.
    const again = await call("POST", "/terminals/resume", { harness: "claude-code", cwd, agentSessionId: "s-1" });
    expect(again.status).toBe(200);
    expect(again.json).toMatchObject({ existing: true, terminal: { id: first.json.terminal.id } });
    expect(asked).toEqual(["claude-code:s-1"]);

    const busy = await call("POST", "/terminals/resume", { harness: "codex", cwd, agentSessionId: "busy" });
    expect(busy.status).toBe(409);
    expect(busy.json).toMatchObject({ error: "会话正在iTerm2中运行", elsewhere: { pid: 4242, app: "iTerm2" } });
    const forked = await call("POST", "/terminals/resume", { harness: "codex", cwd, agentSessionId: "busy", fork: true });
    expect(forked.status).toBe(201);
    expect(forked.json.terminal).toMatchObject({ resumedFrom: "busy", forked: true, agentSessionId: null });

    // A session id goes after `--resume`: nothing that reads as a flag; no fork or resume an agent cannot do.
    expect((await call("POST", "/terminals/resume", { harness: "claude-code", cwd, agentSessionId: "--dangerously-skip-permissions" })).status).toBe(400);
    expect((await call("POST", "/terminals/resume", { harness: "opencode", cwd, agentSessionId: "ses_1", fork: true })).status).toBe(400);
    // `dir/` and `dir` are one folder.
    expect((await call("POST", "/terminals", { harness: "claude-code", cwd: `${cwd}/` })).json.terminal.cwd).toBe(cwd);

    // Closing the terminal that went on writing the original never deletes the original.
    expect((await call("DELETE", `/terminals/${first.json.terminal.id}?transcript=1`)).status).toBe(409);
    expect((await call("DELETE", `/terminals/${first.json.terminal.id}`)).status).toBe(200);
  });

  // 2026-10-03, user: 如果会话没了选择新目录继续.
  it("says a session's folder is gone apart from other refusals, with where it may be now", async () => {
    const { cwd, call } = await start(async () => null);
    const there = join(cwd, "Projects", "proj");
    mkdirSync(there, { recursive: true });
    expect((await call("POST", "/terminals", { harness: "claude-code", cwd: there })).status).toBe(201);
    const gone = join(cwd, "Worktop", "proj");
    const res = await call("POST", "/terminals/resume", { harness: "claude-code", cwd: gone, agentSessionId: "s-9" });
    expect(res.status).toBe(422);
    expect(res.json).toMatchObject({ folderGone: gone, near: cwd, alike: [there] });
    // A new terminal in a missing folder is the plain refusal it was.
    expect((await call("POST", "/terminals", { harness: "claude-code", cwd: gone })).status).toBe(400);
    // Picked a folder that is there: it goes on in it.
    const moved = await call("POST", "/terminals/resume", { harness: "claude-code", cwd: there, agentSessionId: "s-9" });
    expect(moved.status).toBe(201);
    expect(moved.json.terminal).toMatchObject({ cwd: there, resumedFrom: "s-9" });
    // Asked again from a list read before the move: the terminal it is open in, not the folder question.
    const again = await call("POST", "/terminals/resume", { harness: "claude-code", cwd: gone, agentSessionId: "s-9" });
    expect(again.status).toBe(200);
    expect(again.json).toMatchObject({ existing: true, terminal: { id: moved.json.terminal.id } });
    // What an agent cannot do is said first.
    expect((await call("POST", "/terminals/resume", { harness: "opencode", cwd: gone, agentSessionId: "ses_1", fork: true })).status).toBe(400);
  });

  // 2026-10-11, user: 让 AS 支持 resume pi.
  it("goes on with a pi session in its own folder; in another folder it is a fork, and a pi terminal says which session it writes", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-pi-sessions-")));
    const own = join(root, "work", "site");
    const other = join(root, "work", "elsewhere");
    for (const dir of [own, other, join(root, "pi", "--site--")]) mkdirSync(dir, { recursive: true });
    writeFileSync(join(root, "pi", "--site--", "2026-10-11T04-00-00-000Z_p-1.jsonl"), [
      JSON.stringify({ type: "session", version: 3, id: "p-1", timestamp: new Date().toISOString(), cwd: own }),
      JSON.stringify({ type: "message", id: "a", timestamp: new Date().toISOString(), message: { role: "user", content: [{ type: "text", text: "看看目录" }] } }),
    ].join("\n") + "\n");
    const home = mkdtempSync(join(tmpdir(), "agentswitch-terminals-"));
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "", watchSessions: true };
    const daemon = buildDaemon(cfg, {
      terminalLauncher: fakeLauncher(() => "http://127.0.0.1:9", true),
      sessionSources: { claudeProjects: join(root, "claude"), codexSessions: join(root, "codex"), piSessions: join(root, "pi"), opencodeDb: join(root, "none.db"), excluded: [] },
    });
    closers.push(() => daemon.close());
    const call = async (body: unknown) => {
      const res = await daemon.api.request("/terminals/resume", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
      return { status: res.status, json: (await res.json()) as Record<string, any> };
    };
    // Where it began: the same session, and that terminal again when asked twice.
    const first = await call({ harness: "pi", cwd: own, agentSessionId: "p-1" });
    expect(first.status).toBe(201);
    expect(first.json.terminal).toMatchObject({ harness: "pi", cwd: own, resumedFrom: "p-1", forked: false, agentSessionId: "p-1" });
    expect((await call({ harness: "pi", cwd: own, agentSessionId: "p-1" })).json).toMatchObject({ existing: true, terminal: { id: first.json.terminal.id } });
    // Asked for: a fork beside it.
    const asked = await call({ harness: "pi", cwd: own, agentSessionId: "p-1", fork: true });
    expect(asked.json.terminal).toMatchObject({ resumedFrom: "p-1", forked: true, agentSessionId: null });
    // The one it is open in is given first, whatever folder is named; once that is closed, another folder is a fork.
    expect((await call({ harness: "pi", cwd: other, agentSessionId: "p-1" })).json).toMatchObject({ existing: true });
    await daemon.api.request(`/terminals/${first.json.terminal.id}`, { method: "DELETE" });
    const moved = await call({ harness: "pi", cwd: other, agentSessionId: "p-1" });
    expect(moved.status).toBe(201);
    expect(moved.json.terminal).toMatchObject({ cwd: other, resumedFrom: "p-1", forked: true, agentSessionId: null });
    // The fork's own session, as pi's extension says it: the terminal's, and the one a second "continue" finds it by.
    const host = daemon.terminals!;
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(moved.json.terminal.id)!.hookToken;
    await host.hook(moved.json.terminal.id, token, { event: "PiSession", payload: { session_id: "p-2" } });
    expect(host.get(moved.json.terminal.id)).toMatchObject({ agentSessionId: "p-2", resumedFrom: "p-1", forked: true });
    expect(host.ownSession(moved.json.terminal.id)).toBe("p-2");
    expect((await call({ harness: "pi", cwd: other, agentSessionId: "p-2" })).json).toMatchObject({ existing: true, terminal: { id: moved.json.terminal.id } });
  });

  it("a permission request nobody answers ends with no decision when the terminal goes", async () => {
    const { cwd, base, token, call } = await start();
    const id = (await call("POST", "/terminals", { harness: "claude-code", cwd })).json.terminal.id as string;
    const events = follow(base, token, id);
    await until(() => events.find((e) => e.event === "snapshot" || e.event === "output"));
    await call("POST", `/terminals/${id}/input`, { text: "perm" });
    await until(() => events.find((e) => e.event === "permission"));
    await call("POST", `/terminals/${id}/kill`);
    await until(() => events.find((e) => e.event === "permission_resolved" && e.data.decision === null));
    await until(() => events.find((e) => e.event === "exit"));
  });
});

describe("terminal pieces", () => {
  it("cuts output only between escape sequences", () => {
    expect(safeCut("plain text")).toBe(10);
    expect(safeCut("ab\x1b[27;2H")).toBe(9);
    expect(safeCut("ab\x1b[27;")).toBe(2);
    expect(safeCut("ab\x1b")).toBe(2);
    expect(safeCut("ab\x1b]0;title")).toBe(2);
    expect(safeCut("ab\x1b]0;title\x07cd")).toBe(14);
    expect(safeCut("ab\x1b]0;title\x1b\\")).toBe(13);
    expect(safeCut("ab\x1b]0;tit\x1b")).toBe(2);
    expect(safeCut("x\x1b[1mbold\x1b[")).toBe(9);
    expect(safeCut("ab\x1b(")).toBe(2);
    expect(safeCut("ab\x1b(B")).toBe(5);
    expect(safeCut("ab\x1b7")).toBe(4);
  });

  it("names a terminal: the user's name, else the agent's task title without its status glyphs, else the folder", () => {
    expect(cleanTitle("✳ Claude Code")).toBe("Claude Code");
    expect(cleanTitle("✶  创建 hello.txt 文件")).toBe("创建 hello.txt 文件");
    expect(cleanTitle("⠋ Working")).toBe("Working");
    expect(cleanTitle("[ ! ] Action Required | 查看进程 | Codex")).toBe("查看进程 | Codex");
    expect(cleanTitle("[ . ] Action Required")).toBe("");
    expect(meaningfulTitle("✳ Claude Code", "claude-code")).toBeNull();
    expect(meaningfulTitle("codex", "codex")).toBeNull();
    expect(meaningfulTitle("| Codex", "codex")).toBeNull();
    expect(meaningfulTitle("⠋ | Codex", "codex")).toBeNull();
    expect(meaningfulTitle("[ ! ] Action Required | Codex", "codex")).toBeNull();
    expect(meaningfulTitle("查看进程 | Codex", "codex")).toBe("查看进程 | Codex");
    expect(meaningfulTitle("a | b", "codex")).toBe("a | b");
    expect(terminalName(null, "| Codex", "codex", "/tmp/proj", null, "第一条消息")).toBe("第一条消息");
    expect(meaningfulTitle("me@mac: ~/proj", "claude-code")).toBeNull();
    expect(meaningfulTitle("✻ 修复登录页的样式", "claude-code")).toBe("修复登录页的样式");
    expect(terminalName(null, "✳ Claude Code", "claude-code", "/Users/me/Projects/AgentSwitch")).toBe("AgentSwitch");
    expect(terminalName(null, "✻ 修复登录页", "claude-code", "/Users/me/Projects/AgentSwitch")).toBe("修复登录页");
    expect(terminalName("发布前检查", "✻ 修复登录页", "claude-code", "/x")).toBe("发布前检查");
    expect(terminalName(null, "✳ Claude Code", "claude-code", "/x/proj", "接着上次的重构")).toBe("接着上次的重构");
    expect(terminalName(null, "✻ 新任务", "claude-code", "/x/proj", "接着上次的重构")).toBe("新任务");
    // An agent that gives its window no title (Codex) is called what the list of sessions calls its session, not
    // its folder's name like every other terminal there (2026-11-17, user: 这几个会话名字怎么一样？).
    expect(terminalName(null, "", "codex", "/x/MailLab", null, "读取一下项目现状")).toBe("读取一下项目现状");
    expect(terminalName(null, "", "codex", "/x/MailLab", null, null)).toBe("MailLab");
    expect(terminalName(null, "", "codex", "/x/MailLab", "接着上次的重构", "读取一下项目现状")).toBe("接着上次的重构");
    expect(terminalName(null, "✻ 新任务", "claude-code", "/x/MailLab", null, "读取一下项目现状")).toBe("新任务");
    expect(terminalName("自己起的", "", "codex", "/x/MailLab", null, "读取一下项目现状")).toBe("自己起的");
  });

  it("draws on black in its own colors, the same on every Mac: no other program's profile (user #1753)", () => {
    expect(DEFAULT_STYLE).toMatchObject({ source: "default", fontSize: 13 });
    expect(DEFAULT_STYLE.theme).toMatchObject({ background: "#000000", cursorAccent: "#000000" });
  });

  it("keys follow the cursor mode; a reply is pasted as one block when the program asks for it", () => {
    const plain = { applicationCursor: false, mouse: "none", sgrMouse: false, alternate: false, cols: 80, rows: 24 } as const;
    expect(keySequence("up", plain)).toBe("\x1b[A");
    expect(keySequence("up", { ...plain, applicationCursor: true })).toBe("\x1bOA");
    expect(keySequence("ctrl-c", plain)).toBe("\x03");
    expect(keySequence("pgup", plain)).toBe("\x1b[5~");
    // The wheel: a mouse report in the middle when the program tracks the mouse, an arrow on a full screen without it,
    // nothing on the normal screen (the screen scrolls its own history).
    expect(keySequence("wheel-up", { ...plain, mouse: "any", sgrMouse: true })).toBe("\x1b[<64;41;13M");
    expect(keySequence("wheel-down", { ...plain, mouse: "vt200" })).toBe("\x1b[M" + String.fromCharCode(32 + 65, 32 + 41, 32 + 13));
    expect(keySequence("wheel-down", { ...plain, alternate: true, applicationCursor: true })).toBe("\x1bOB");
    expect(keySequence("wheel-up", plain)).toBe("");
    // A tap on the phone (2026-09-30, user: 手机上的终端只能滚动，点击操作没透传): a left click on that cell, pressed and
    // released, as the program asked for mouse reports; nothing to one that does not track the mouse.
    expect(keySequence("click:4:2", { ...plain, mouse: "any", sgrMouse: true })).toBe("\x1b[<0;5;3M\x1b[<0;5;3m");
    expect(keySequence("click:4:2", { ...plain, mouse: "vt200" })).toBe("\x1b[M" + String.fromCharCode(32, 37, 35) + "\x1b[M" + String.fromCharCode(35, 37, 35));
    expect(keySequence("click:4:2", { ...plain, mouse: "x10", sgrMouse: true })).toBe("\x1b[<0;5;3M");
    expect(keySequence("click:4:2", plain)).toBe("");
    expect(replyBytes("a\nb", true, true)).toBe("\x1b[200~a\nb\x1b[201~\r");
    expect(replyBytes("a\nb", false, true)).toBe("a\rb\r");
    expect(replyBytes("x\x1b[201~y", true, false)).toBe("\x1b[200~xy\x1b[201~");
  });

  it("launches Claude Code with this terminal's own hooks and Codex with notify; a missing agent cannot start", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-launch-"));
    const launch = agentLauncher({ binaries: { "claude-code": "/bin/claude", codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/h/hook.js", env: { PATH: "/usr/bin" } });
    const claude = launch({ id: "t1", harness: "claude-code", cwd: "/tmp", model: "claude-opus-5-5", mode: "manual", hookToken: "tok" });
    expect(claude.args).toEqual(["--settings", join(stateDir, "t1", "settings.json"), "--mcp-config", join(stateDir, "t1", "mcp.json"), "--model", "claude-opus-5-5", "--permission-mode", "manual"]);
    // How hard it thinks, in each agent's own argument (harness/efforts.ts).
    expect(launch({ id: "t9", harness: "claude-code", cwd: "/tmp", model: "opus", effort: "xhigh", mode: "manual", hookToken: "tok" }).args.slice(4))
      .toEqual(["--model", "opus", "--effort", "xhigh", "--permission-mode", "manual"]);
    expect(launch({ id: "t10", harness: "codex", cwd: "/tmp", model: "gpt-6-sol", effort: "high", mode: "bypass", hookToken: "tok" }).args.join(" ")).toContain('-m gpt-6-sol -c model_reasoning_effort="high"');
    expect(launch({ id: "t5", harness: "claude-code", cwd: "/tmp", mode: "auto", hookToken: "tok" }).args.slice(-2)).toEqual(["--permission-mode", "auto"]);
    expect(launch({ id: "t6", harness: "claude-code", cwd: "/tmp", mode: "bypass", hookToken: "tok" }).args.slice(-1)).toEqual(["--dangerously-skip-permissions"]);
    expect(launch({ id: "t8", harness: "claude-code", cwd: "/tmp", mode: "auto", allowBypass: true, hookToken: "tok" }).args.slice(-3)).toEqual(["--permission-mode", "auto", "--allow-dangerously-skip-permissions"]);
    expect(launch({ id: "t7", harness: "codex", cwd: "/tmp", mode: "bypass", hookToken: "tok" }).args).toContain("--dangerously-bypass-approvals-and-sandbox");
    // asking is stated, not left to the user's config.toml
    expect(launch({ id: "t8", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok" }).args.join(" ")).toContain('-a on-request -c default_permissions="agentswitch" -c permissions.agentswitch={ extends = ":read-only", filesystem = {} }');
    expect(claude.env).toMatchObject({ AGENTSWITCH_TERMINAL_ID: "t1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok", AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:4711", TERM: "xterm-256color" });
    const settings = JSON.parse(readFileSync(join(stateDir, "t1", "settings.json"), "utf8"));
    // Its hooks, and no update notice of its own (user #460).
    // Its status line is AgentSwitch's (meter.ts), which runs the user's own beside it.
    expect(settings).toEqual({ ...claudeHookSettings('"/n/node" "/h/hook.js"'), env: { DISABLE_AUTOUPDATER: "1" },
      statusLine: expect.objectContaining({ type: "command", command: `"/n/node" "/h/hook.js" status "${join(stateDir, "t1", "statusline.json")}"` }) });
    expect(settings.hooks.PermissionRequest[0].hooks[0].timeout).toBe(1800);
    // Left waiting when it comes to rest, for a Chat Room message to wake it with (docs/chatroom-v0.md §12).
    for (const event of ["Stop", "SessionStart"]) expect(settings.hooks[event][0].hooks).toEqual([{ type: "command", command: '"/n/node" "/h/hook.js"', timeout: settings.hooks.Stop[0].hooks[0].timeout }, { type: "command", command: '"/n/node" "/h/hook.js" wait', asyncRewake: true, timeout: 12 * 3600 }]);
    expect(settings.hooks.PreToolUse[0].hooks).toHaveLength(1);
    // "Continue" goes on in the same session; a fork only when asked for.
    const codex = launch({ id: "t2", harness: "codex", cwd: "/tmp", resume: "abc", mode: "manual", hookToken: "tok" });
    // No look for a new version of its own at start (user #460).
    const noCheck = codex.args.indexOf("check_for_update_on_startup=false");
    expect(codex.args[noCheck - 1]).toBe("-c");
    expect(codex.args.filter((_, i) => i !== noCheck && i !== noCheck - 1)).toEqual(["resume", "-C", "/tmp", "abc", "-c", 'notify=["/n/node","/h/hook.js","codex"]', ...CODEX_ATTENTION, ...codexRoomArgs("/n/node", ROOM_KIT_SCRIPT), "-a", "on-request", "-c", 'default_permissions="agentswitch"', "-c", 'permissions.agentswitch={ extends = ":read-only", filesystem = {} }']);
    // The terminal's folder is named (`-C`): Codex does not ask whether to use the one the session ran in, which may be
    // gone (docs/terminal-v0.md §5).
    expect(launch({ id: "t9", harness: "codex", cwd: "/tmp", resume: "abc", fork: true, mode: "manual", hookToken: "tok" }).args.slice(0, 4)).toEqual(["fork", "-C", "/tmp", "abc"]);
    expect(launch({ id: "t4", harness: "claude-code", cwd: "/tmp", resume: "s-1", mode: "manual", hookToken: "tok" }).args.slice(-2)).toEqual(["--resume", "s-1"]);
    expect(launch({ id: "t10", harness: "claude-code", cwd: "/tmp", resume: "s-1", fork: true, mode: "manual", hookToken: "tok" }).args.slice(-3)).toEqual(["--resume", "s-1", "--fork-session"]);
    expect(() => launch({ id: "t3", harness: "pi", cwd: "/tmp", mode: "manual", hookToken: "tok" })).toThrow(/not installed/);
    // pi: the session by its id (started in the session's folder it is the same one), or a fork of it.
    const withPi = agentLauncher({ binaries: { pi: "/bin/pi" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/h/hook.js", piExtension: "/h/pi.ts", env: { PATH: "/usr/bin" } });
    expect(withPi({ id: "p2", harness: "pi", cwd: "/tmp", resume: "01a1-b2", mode: "manual", hookToken: "tok" }).args).toEqual(["--extension", "/h/pi.ts", "--session", "01a1-b2"]);
    expect(withPi({ id: "p3", harness: "pi", cwd: "/tmp", resume: "01a1-b2", fork: true, mode: "manual", hookToken: "tok" }).args).toEqual(["--extension", "/h/pi.ts", "--fork", "01a1-b2"]);
    // Codex's Daybreak switch (docs/simple-view-v0.md §5.8): the feature it is kept under, for a terminal started
    // where Codex and the account have it — and its companion then says how the switch stands. Otherwise neither.
    expect(codex.args.join(" ")).not.toContain("cli_daybreak");
    const offered = agentLauncher({ binaries: { codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/h/hook.js", env: { PATH: "/usr/bin" }, codexServer: true, codexDaybreak: () => true });
    const withSwitch = offered({ id: "t11", harness: "codex", cwd: "/tmp", resume: "abc", mode: "manual", hookToken: "tok" });
    expect(withSwitch.args.join(" ")).toContain("-c features.cli_daybreak=true");
    expect(withSwitch.args.slice(0, 4)).toEqual(["resume", "-C", "/tmp", "abc"]);
    expect(withSwitch.companion?.daybreak).toBeTypeOf("function");
    const without = agentLauncher({ binaries: { codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/h/hook.js", env: { PATH: "/usr/bin" }, codexServer: true, codexDaybreak: () => false });
    expect(without({ id: "t12", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok" }).companion?.daybreak).toBeUndefined();
  });

  it("refuses the protected paths each agent's own way: Claude's deny rules, Codex's profile, OpenCode's config, pi's extension", () => {
    const stateDir = mkdtempSync(join(tmpdir(), "agentswitch-launch-"));
    const prot = { roots: ["/as/home", "/as/gate"], exempt: [], readDenied: ["/as/gate", "/as/home/local-token"] };
    const launch = agentLauncher({ binaries: { "claude-code": "/bin/claude", codex: "/bin/codex", opencode: "/bin/opencode", pi: "/bin/pi" }, protected: prot,
      hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/h/hook.js", piExtension: "/h/pi.ts", env: { PATH: "/usr/bin", HOME: "/Users/u" } });
    // Claude Code: its own deny rules besides the PreToolUse floor ("//" = from the filesystem root).
    launch({ id: "c1", harness: "claude-code", cwd: "/tmp", mode: "manual", hookToken: "tok" });
    const settings = JSON.parse(readFileSync(join(stateDir, "c1", "settings.json"), "utf8"));
    expect(settings.permissions.deny).toEqual(expect.arrayContaining(["Read(//as/home/local-token)", "Read(//as/gate/**)", "Edit(//as/home/**)"]));
    // Codex: a profile its sandbox enforces. No proxy of the gate, for Codex or for the commands it runs (2026-10-08).
    const codex = launch({ id: "x1", harness: "codex", cwd: "/tmp", mode: "auto", hookToken: "tok" });
    expect(codex.args).toContain('permissions.agentswitch={ extends = ":workspace", filesystem = { "/as/home" = "read", "/as/gate" = "deny", "/as/home/local-token" = "deny" } }');
    // With its hooks the reads are the PreToolUse floor's: a deny entry would keep an approved command sandboxed.
    const hooked = agentLauncher({ binaries: { codex: "/bin/codex" }, protected: prot, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/h/hook.js", env: {}, codexHooks: () => true });
    expect(hooked({ id: "x2", harness: "codex", cwd: "/tmp", mode: "manual", hookToken: "tok" }).args).toContain('permissions.agentswitch={ extends = ":read-only", filesystem = { "/as/home" = "read", "/as/gate" = "read" } }');
    expect(codex.args).not.toContain("-s");
    expect(codex.args.find((a) => a.startsWith("shell_environment_policy"))).toBeUndefined();
    expect(codex.env.HTTPS_PROXY).toBeUndefined();
    expect(codex.env.AGENTSWITCH_TERMINAL_ID).toBe("x1");
    // OpenCode: only refusals, the user's other permission settings untouched.
    const opencode = launch({ id: "o1", harness: "opencode", cwd: "/tmp", mode: "auto", hookToken: "tok" });
    expect(opencode.env.OPENCODE_CONFIG).toBe(join(stateDir, "o1", "opencode.json"));
    expect(opencode.args[0]).toBe("--standalone");   // not the user's shared background service, which never sees this env
    const config = JSON.parse(readFileSync(opencode.env.OPENCODE_CONFIG!, "utf8"));
    expect(config.permission.read).toMatchObject({ "/as/home/local-token": "deny", "/as/gate/*": "deny" });
    expect(config.permission.bash).toMatchObject({ "*/as/home*": "deny", "*/as/gate*": "deny" });   // a root covers what is in it
    expect(Object.values(config.permission).flatMap((rules) => Object.values(rules as object))).not.toContain("allow");
    // pi: AgentSwitch's extension, which also gives the status.
    const pi = launch({ id: "p1", harness: "pi", cwd: "/tmp", mode: "manual", hookToken: "tok" });
    expect(pi.args.slice(0, 2)).toEqual(["--extension", "/h/pi.ts"]);
    expect(pi.hooks).toBe(true);
  });

  it("checks pi's tool calls against the floor under Claude Code's names; its agent start and end give the status", async () => {
    const floor = (tool: string, input: Record<string, unknown>) =>
      (String(input.file_path ?? input.path ?? input.command ?? "").includes("local-token") ? `denied ${tool}` : null);
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true), floor });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "pi", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const tool = (name: string, input: object) => host.hook(info.id, token, { event: "PiToolCall", payload: { tool: name, input } });
    expect(await tool("read", { path: "/x/local-token" })).toEqual({ block: true, reason: "denied Read" });
    expect(await tool("write", { path: "/x/local-token", content: "" })).toEqual({ block: true, reason: "denied Write" });
    expect(await tool("bash", { command: "cat /x/local-token" })).toEqual({ block: true, reason: "denied Bash" });
    expect(await tool("ls", { path: "/x" })).toBeNull();
    expect(piTool("edit", { path: "/a" })).toEqual({ tool: "Edit", input: { path: "/a", file_path: "/a" } });
    expect(piTool("find", { path: "/a", pattern: "*.ts" }).tool).toBe("Glob");
    await host.hook(info.id, token, { event: "PiAgentEnd", payload: {} });
    expect(host.get(info.id)!.status).toBe("idle");
    await host.hook(info.id, token, { event: "PiAgentStart", payload: {} });
    expect(host.get(info.id)!.status).toBe("working");
    await host.hook(info.id, token, { event: "PiWaiting", payload: {} });
    expect(host.get(info.id)!.status).toBe("waiting");
    await host.hook(info.id, token, { event: "PiAgentStart", payload: {} });
    expect(host.get(info.id)!.status).toBe("working");
  });

  it("waits for a pi still starting before what is entered is written — its extension's first call says it takes it; 'ms' at most, then not again (docs/terminal-v0.md §3)", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const pi = await host.spawn({ harness: "pi", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(pi.id)!.hookToken;
    let through = false;
    const waiting = host.takesInput(pi.id, 10_000).then(() => { through = true; });
    await new Promise((r) => setTimeout(r, 50));
    expect(through).toBe(false);
    await host.hook(pi.id, token, { event: "PiSession", payload: { session_id: "s1" } });
    await waiting;
    expect(through).toBe(true);
    const t0 = Date.now();
    await host.takesInput(pi.id, 10_000);
    expect(Date.now() - t0).toBeLessThan(50);

    // One whose extension never calls: waited for once, `ms` long.
    const quiet = await host.spawn({ harness: "pi", cwd: tmpdir() });
    const t1 = Date.now();
    await host.takesInput(quiet.id, 120);
    expect(Date.now() - t1).toBeGreaterThanOrEqual(100);
    const t2 = Date.now();
    await host.takesInput(quiet.id, 10_000);
    expect(Date.now() - t2).toBeLessThan(50);

    // Another agent is not waited for.
    const claude = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const t3 = Date.now();
    await host.takesInput(claude.id, 10_000);
    expect(Date.now() - t3).toBeLessThan(50);
  });

  it("keeps the file its agent's hooks name for the session, for that session only", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    expect(host.recordFileOf(info.id)).toBeNull();
    await host.hook(info.id, token, { event: "SessionStart", payload: { session_id: "a1", transcript_path: "/u/.claude/projects/-w/a1.jsonl" } });
    expect(host.recordFileOf(info.id)).toBe("/u/.claude/projects/-w/a1.jsonl");
    // A file not named for the session, or not a path: not taken.
    await host.hook(info.id, token, { event: "UserPromptSubmit", payload: { session_id: "a1", transcript_path: "/etc/passwd" } });
    await host.hook(info.id, token, { event: "UserPromptSubmit", payload: { session_id: "a1", transcript_path: "a1.jsonl" } });
    expect(host.recordFileOf(info.id)).toBe("/u/.claude/projects/-w/a1.jsonl");
    // Another session (`/clear`) with no file named: none.
    await host.hook(info.id, token, { event: "SessionStart", payload: { session_id: "b2" } });
    expect(host.get(info.id)?.agentSessionId).toBe("b2");
    expect(host.recordFileOf(info.id)).toBeNull();
  });

  it("says what a terminal is writing to the screens that show its record, and stops at rest", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9", true) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "pi", cwd: tmpdir() });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    const events: TerminalEvent[] = [];
    host.subscribe(info.id, null, (e) => events.push(e));
    const writings = () => events.filter((e): e is Extract<TerminalEvent, { type: "writing" }> => e.type === "writing").map((e) => e.writing);
    await host.hook(info.id, token, { event: "PiAgentStart", payload: {} });
    await host.hook(info.id, token, { event: "PiWriting", payload: { text: "先看", thinking: true } });
    await host.hook(info.id, token, { event: "PiWriting", payload: { text: "终端" } });
    await host.hook(info.id, token, { event: "PiWriting", payload: { text: "终端" } });   // the same again: nothing new
    expect(host.writingOf(info.id)).toEqual({ text: "终端" });
    await host.hook(info.id, token, { event: "PiWriting", payload: { done: true } });
    await host.hook(info.id, token, { event: "PiWriting", payload: { text: "又一段" } });
    // At rest it writes nothing.
    await host.hook(info.id, token, { event: "PiAgentEnd", payload: {} });
    expect(writings()).toEqual([{ text: "先看", thinking: true }, { text: "终端" }, null, { text: "又一段" }, null]);
    expect(host.writingOf(info.id)).toBeNull();
  });

  it("pi's extension says what pi is writing, at most every 150 ms, and that it is done when its message ends", async () => {
    const { default: extension } = await import("../src/terminals/piExtension.js");
    const handlers = new Map<string, (event: Record<string, unknown>, ctx?: object) => unknown>();
    extension({ on: (event, handler) => handlers.set(event, handler) });
    const calls: { event: string; payload: Record<string, unknown> }[] = [];
    const server = createServer((req, res) => {
      let body = "";
      req.on("data", (d) => { body += d; });
      req.on("end", () => { calls.push(JSON.parse(body)); res.setHeader("content-type", "application/json"); res.end("{}"); });
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    closers.push(() => server.close());
    const saved = { ...process.env };
    closers.push(() => { process.env = saved; });
    Object.assign(process.env, { AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${(server.address() as { port: number }).port}`, AGENTSWITCH_TERMINAL_ID: "p1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok" });
    const update = (type: string, delta: string, contentIndex = 0) => handlers.get("message_update")!({ type: "message_update", assistantMessageEvent: { type, contentIndex, delta } });
    update("thinking_delta", "先想", 0);
    update("text_delta", "终端", 1);
    update("text_delta", "怎样", 1);
    update("toolcall_delta", "{", 2);   // not text: nothing
    await until(() => calls.some((c) => c.event === "PiWriting" && c.payload.text === "终端怎样"));
    const writing = calls.filter((c) => c.event === "PiWriting");
    // The first piece at once, the rest together once 150 ms are past.
    expect(writing.map((c) => c.payload)).toEqual([{ text: "先想", thinking: true }, { text: "终端怎样" }]);
    handlers.get("message_end")!({ type: "message_end" });
    await until(() => calls.some((c) => c.event === "PiWriting" && c.payload.done === true));
    // A message that wrote nothing says nothing at its end.
    const before = calls.length;
    handlers.get("message_end")!({ type: "message_end" });
    await new Promise((r) => setTimeout(r, 100));
    expect(calls.length).toBe(before);
  });

  it("pi's extension under the ACP driver keeps its check, and says a run only when it ended on the API's error", async () => {
    const saved = { ...process.env };
    closers.push(() => { process.env = saved; });
    const calls: { event: string; payload: Record<string, unknown> }[] = [];
    const server = createServer((req, res) => {
      let body = "";
      req.on("data", (d) => { body += d; });
      req.on("end", () => { calls.push(JSON.parse(body)); res.setHeader("content-type", "application/json"); res.end("{}"); });
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    closers.push(() => server.close());
    Object.assign(process.env, { AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${(server.address() as { port: number }).port}`, AGENTSWITCH_TERMINAL_ID: "p1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok", AGENTSWITCH_PI_ACP: "1" });
    const { default: extension } = await import("../src/terminals/piExtension.js");
    const handlers = new Map<string, (event: Record<string, unknown>, ctx?: object) => unknown>();
    extension({ on: (event, handler) => handlers.set(event, handler) });
    // The driver says the session, the turns and the writing: none of those is listened to.
    expect([...handlers.keys()].sort()).toEqual(["agent_end", "project_trust", "tool_call"]);
    await handlers.get("tool_call")!({ toolName: "read", input: { path: "/x" } });
    handlers.get("agent_end")!({ messages: [{ role: "assistant", stopReason: "stop" }] });
    handlers.get("agent_end")!({ messages: [{ role: "assistant", content: [], stopReason: "error", errorMessage: "400: refused" }] });
    await until(() => calls.some((c) => c.event === "PiAgentEnd"));
    await new Promise((r) => setTimeout(r, 100));
    expect(calls.map((c) => c.event)).toEqual(["PiToolCall", "PiAgentEnd"]);
    expect(calls[1]!.payload).toEqual({ error: "400: refused" });
  });

  it("pi's extension blocks what the service refuses, and everything when the service does not answer", async () => {
    const { default: extension } = await import("../src/terminals/piExtension.js");
    const handlers = new Map<string, (event: Record<string, unknown>, ctx?: { sessionManager?: { getSessionId?: () => unknown } }) => unknown>();
    extension({ on: (event, handler) => handlers.set(event, handler) });
    const calls: unknown[] = [];
    const server = createServer((req, res) => {
      let body = "";
      req.on("data", (d) => { body += d; });
      req.on("end", () => {
        calls.push({ auth: req.headers.authorization, terminal: req.headers["x-agentswitch-terminal"], ...JSON.parse(body) });
        const refused = JSON.stringify(JSON.parse(body).payload?.input ?? {}).includes("local-token");
        res.setHeader("content-type", "application/json");
        res.end(JSON.stringify({ output: refused ? { block: true, reason: "受保护" } : null }));
      });
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    closers.push(() => server.close());
    const port = (server.address() as { port: number }).port;
    const saved = { ...process.env };
    closers.push(() => { process.env = saved; });
    Object.assign(process.env, { AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${port}`, AGENTSWITCH_TERMINAL_ID: "p1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok" });
    const toolCall = handlers.get("tool_call")!;
    expect(await toolCall({ toolName: "read", input: { path: "/x/local-token" } })).toEqual({ block: true, reason: "受保护" });
    expect(await toolCall({ toolName: "read", input: { path: "/x/readme" } })).toBeUndefined();
    expect(calls[0]).toMatchObject({ auth: "Bearer tok", terminal: "p1", event: "PiToolCall", payload: { tool: "read" } });
    // Which session pi writes: said when one starts (pi's start; `/new`, `/resume`, `/fork` typed in it) and with every
    // call after; a pi that does not say has nothing made up for it.
    const ctx = { sessionManager: { getSessionId: () => "p-9" } };
    handlers.get("session_start")!({ type: "session_start", reason: "startup" }, ctx);
    await until(() => calls.length === 3);
    expect(calls[2]).toMatchObject({ event: "PiSession", payload: { session_id: "p-9" } });
    await toolCall({ toolName: "read", input: { path: "/x/readme" } }, ctx);
    expect(calls[3]).toMatchObject({ event: "PiToolCall", payload: { tool: "read", session_id: "p-9" } });
    handlers.get("agent_start")!({}, {});
    await until(() => calls.length === 5);
    expect(calls[4]).toMatchObject({ event: "PiAgentStart", payload: {} });
    expect((calls[4] as { payload: object }).payload).toEqual({});
    process.env.AGENTSWITCH_TERMINAL_URL = "http://127.0.0.1:9";   // nothing listens there
    expect(await toolCall({ toolName: "read", input: { path: "/x/readme" } })).toMatchObject({ block: true });
  });

  it("finds a session open in another program, and the app it runs in; not one of ours, not a stale entry", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-elsewhere-"));
    const sessions = join(home, ".claude", "sessions");
    const locks = join(home, ".codex", "thread-writer-locks");
    mkdirSync(sessions, { recursive: true });
    mkdirSync(locks, { recursive: true });
    const entry = (pid: number, sessionId: string) => writeFileSync(join(sessions, `${pid}.json`), JSON.stringify({ pid, sessionId, cwd: "/w", kind: "interactive" }));
    entry(100, "in-iterm");
    entry(200, "in-ours");
    entry(300, "gone");
    entry(400, "reused");
    writeFileSync(join(locks, "thread-1.lock"), "");
    const table = new Map<number, Proc>([
      [100, { ppid: 90, comm: "claude" }], [90, { ppid: 80, comm: "-zsh" }], [80, { ppid: 70, comm: "/Users/u/Library/Application Support/iTerm2/iTermServer-3.7.3" }],
      [70, { ppid: 1, comm: "/Applications/iTerm.app/Contents/MacOS/iTerm2" }],
      [200, { ppid: 210, comm: "/Users/u/.local/bin/claude" }], [210, { ppid: 1, comm: "node" }],
      [400, { ppid: 1, comm: "/Applications/Safari.app/Contents/MacOS/Safari" }],
      [500, { ppid: 510, comm: "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex" }],
      [510, { ppid: 1, comm: "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT" }],
    ]);
    const check = elsewhereCheck({
      home, processes: async () => table, alive: (pid) => pid !== 300,
      holders: async (file) => (file.endsWith("thread-1.lock") ? [500] : []),
      appName: async (bundle) => ({ "/Applications/iTerm.app": "iTerm2" } as Record<string, string>)[bundle] ?? null,
    });
    expect(await check("claude-code", "in-iterm", [])).toEqual({ pid: 100, app: "iTerm2" });
    expect(await check("claude-code", "in-ours", [210])).toBeNull();          // our terminal's process tree
    expect(await check("claude-code", "gone", [])).toBeNull();                // exited without removing its entry
    expect(await check("claude-code", "reused", [])).toBeNull();              // its pid now belongs to another program
    expect(await check("claude-code", "nobody", [])).toBeNull();
    expect(await check("codex", "thread-1", [])).toEqual({ pid: 500, app: "ChatGPT" });   // Codex's desktop app holds its lock
    expect(await check("codex", "thread-2", [])).toBeNull();
    expect(await check("opencode", "in-iterm", [])).toBeNull();
  });

  it("drops the markers of a Claude Code session the service was started from, keeps the user's own settings", () => {
    expect(withoutParentSession({ CLAUDECODE: "1", CLAUDE_CODE_CHILD_SESSION: "1", CLAUDE_CODE_MESSAGING_TOKEN: "t", CLAUDE_CODE_SESSION_ID: "s", CLAUDE_PID: "9",
      ANTHROPIC_BASE_URL: "http://x", CLAUDE_CONFIG_DIR: "/c", CLAUDE_CODE_USE_BEDROCK: "1", PATH: "/usr/bin" }))
      .toEqual({ ANTHROPIC_BASE_URL: "http://x", CLAUDE_CONFIG_DIR: "/c", CLAUDE_CODE_USE_BEDROCK: "1", PATH: "/usr/bin" });
  });

  it("a paired device gets every terminal route but the hook; raw keystrokes are on the list for another node's screen", () => {
    expect(remoteAllowed("GET", "/terminals")).toBe(true);
    expect(remoteAllowed("GET", "/terminals/ab12cd34/stream")).toBe(true);
    expect(remoteAllowed("POST", "/terminals/ab12cd34/permissions/p1")).toBe(true);
    expect(remoteAllowed("DELETE", "/terminals/ab12cd34")).toBe(true);
    expect(remoteAllowed("POST", "/terminals/hook")).toBe(false);
    expect(remoteAllowed("POST", "/terminals/ab12cd34/write")).toBe(true);
  });

  it("deletes a Claude Code transcript by its session id only", () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-transcripts-"));
    const dir = join(home, ".claude", "projects", "-Users-me-proj");
    mkdirSync(dir, { recursive: true });
    const id = "11111111-2222-3333-4444-555555555555";
    writeFileSync(join(dir, `${id}.jsonl`), "{}\n");
    writeFileSync(join(dir, "other.jsonl"), "{}\n");
    expect(deleteTranscript("claude-code", "../other", home)).toEqual([]);
    expect(deleteTranscript("codex", id, home)).toEqual([]);
    expect(deleteTranscript("claude-code", id, home)).toEqual([join(dir, `${id}.jsonl`)]);
    expect(existsSync(join(dir, "other.jsonl"))).toBe(true);
  });
});

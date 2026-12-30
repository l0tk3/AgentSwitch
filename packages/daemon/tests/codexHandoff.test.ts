import { Hono } from "hono";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { createServer, type IncomingMessage } from "node:http";
import type { AddressInfo, Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { mountSessions } from "../src/api/sessions.js";
import { mountTerminals } from "../src/api/terminals.js";
import type { ApiDeps } from "../src/api/shared.js";
import { markRemote } from "../src/core/caller.js";
import { ProfileStore } from "../src/profiles/store.js";
import { REMOTE_ROUTES } from "../src/remote/routes.js";
import { SessionMonitor } from "../src/sessions/monitor.js";
import { prepareCodexChatGPTHandoff } from "../src/terminals/codexHandoff.js";
import { CodexCompanion } from "../src/terminals/codexTerminal.js";
import { TerminalHost, type Launcher } from "../src/terminals/host.js";
import type { Elsewhere } from "../src/terminals/elsewhere.js";

const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) {
    try { cleanups.pop()!(); } catch { /* ignore */ }
  }
});

function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function writeCodexRollout(sessionsRoot: string, id: string, cwd: string): string {
  const dir = join(sessionsRoot, "2026", "12", "30");
  mkdirSync(dir, { recursive: true });
  const file = join(dir, `rollout-2026-12-30T10-00-00-${id}.jsonl`);
  const lines = [
    JSON.stringify({ timestamp: "2026-12-30T10:00:00.000Z", type: "session_meta", payload: { id, cwd, originator: "codex_cli_rs" } }),
    JSON.stringify({ timestamp: "2026-12-30T10:00:01.000Z", type: "response_item", payload: { type: "message", role: "user", content: [{ type: "input_text", text: "hello handoff" }] } }),
  ];
  writeFileSync(file, `${lines.join("\n")}\n`, "utf8");
  return file;
}

/** Creates an executable Node script that emulates `codex app-server` across multiple invocations via a state file. */
function makeFakeCodexBinary(dir: string, stateFile: string, initial: Record<string, unknown>): string {
  writeFileSync(stateFile, JSON.stringify({ calls: [], serverRequestResponses: [], ...initial }), "utf8");
  const script = join(dir, "fake-codex");
  writeFileSync(script, `#!/usr/bin/env node
const fs = require("node:fs");
const readline = require("node:readline");
const stateFile = ${JSON.stringify(stateFile)};
const argv = process.argv.slice(2);
const readState = () => JSON.parse(fs.readFileSync(stateFile, "utf8"));
const writeState = (s) => fs.writeFileSync(stateFile, JSON.stringify(s));
if (argv.length !== 1 || argv[0] !== "app-server") {
  process.stderr.write("unexpected args: " + JSON.stringify(argv));
  process.exit(2);
}
const st0 = readState();
const runIndex = (st0.runCount || 0) + 1;
st0.runCount = runIndex;
writeState(st0);
const send = (obj) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...obj }) + "\\n");
const rl = readline.createInterface({ input: process.stdin });
rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  const st = readState();
  if (!msg.method) {
    st.serverRequestResponses.push(msg);
    writeState(st);
    return;
  }
  st.calls.push({ run: runIndex, method: msg.method, params: msg.params || {} });
  writeState(st);
  if (msg.method === "initialize") {
    send({ id: msg.id, result: { userAgent: "fake-codex" } });
    if (st.sendServerRequestOnInit) {
      send({ id: 9001, method: "item/commandExecution/requestApproval", params: { command: "rm -rf /" } });
    }
    return;
  }
  if (msg.method === "initialized") return;
  if (msg.method === "permissionProfile/list") {
    const cursor = msg.params && msg.params.cursor;
    if (st.paginateProfiles && !cursor) {
      send({ id: msg.id, result: { data: [{ id: ":workspace", allowed: true }], nextCursor: "page-2" } });
      return;
    }
    send({ id: msg.id, result: { data: [{ id: ":read-only", allowed: st.allowReadOnly !== false }] } });
    return;
  }
  if (msg.method === "thread/resume") {
    const p = msg.params || {};
    if (p.sandbox !== undefined) {
      send({ id: msg.id, error: { code: -32602, message: "sandbox must not be sent" } });
      return;
    }
    if (st.busyOnRun === runIndex) {
      send({ id: msg.id, error: { code: -32000, message: "thread has an active writer lock" } });
      return;
    }
    if (st.mode === "already_compatible") {
      send({ id: msg.id, result: { thread: { id: p.threadId }, activePermissionProfile: { id: ":workspace" }, sandbox: { type: "workspaceWrite" }, approvalPolicy: "on-request" } });
      return;
    }
    if (st.mode === "other_missing_profile") {
      send({ id: msg.id, error: { code: -32000, message: "Could not load saved permission profile '" + (st.missingProfileName || "corp-custom") + "'" } });
      return;
    }
    if (!p.permissions) {
      if (st.converted) {
        if (st.failVerify) {
          send({ id: msg.id, error: { code: -32000, message: "verify failed intentionally" } });
          return;
        }
        send({ id: msg.id, result: { thread: { id: p.threadId }, activePermissionProfile: { id: ":read-only" }, sandbox: { type: "readOnly" }, approvalPolicy: "on-request" } });
        return;
      }
      send({ id: msg.id, error: { code: -32000, message: "Could not load saved permission profile 'agentswitch'" } });
      return;
    }
    if (p.permissions === ":read-only" && p.approvalPolicy === "on-request" && p.excludeTurns === true) {
      if (st.disconnectOnWrite) {
        process.exit(1);
      }
      st.converted = true;
      writeState(st);
      send({ id: msg.id, result: { thread: { id: p.threadId }, activePermissionProfile: { id: ":read-only" }, sandbox: { type: "readOnly" }, approvalPolicy: "on-request" } });
      return;
    }
    send({ id: msg.id, error: { code: -32602, message: "unexpected resume params" } });
    return;
  }
  if (msg.method === "thread/unsubscribe") {
    send({ id: msg.id, result: { status: "unsubscribed" } });
    return;
  }
  send({ id: msg.id, error: { code: -32601, message: "unknown method " + msg.method } });
});
rl.on("close", () => {
  const st = readState();
  process.exit(st.exitCodeOnRun && st.exitCodeOnRun[String(runIndex)] ? st.exitCodeOnRun[String(runIndex)] : 0);
});
`, "utf8");
  chmodSync(script, 0o755);
  return script;
}

describe("prepareCodexChatGPTHandoff (#7204, #7228)", () => {
  it("converts an agentswitch thread to :read-only across two clean processes, paginating permissionProfile/list and rejecting server requests", async () => {
    const dir = makeTempDir("as-handoff-");
    const cwd = makeTempDir("as-handoff-cwd-");
    const stateFile = join(dir, "state.json");
    const binary = makeFakeCodexBinary(dir, stateFile, { paginateProfiles: true, sendServerRequestOnInit: true });

    const out = await prepareCodexChatGPTHandoff({ binary, threadId: "th-as-1", cwd });
    expect(out).toEqual({
      ok: true,
      threadId: "th-as-1",
      status: "converted",
      permissionChanged: true,
      profile: ":read-only",
      approvalPolicy: "on-request",
    });

    const state = JSON.parse(readFileSync(stateFile, "utf8")) as {
      runCount: number;
      calls: { run: number; method: string; params: Record<string, unknown> }[];
      serverRequestResponses: { id: number; error?: { code: number } }[];
    };
    expect(state.runCount).toBe(2);
    expect(state.calls.some((c) => c.method === "turn/start" || c.method === "thread/fork")).toBe(false);
    expect(state.calls.filter((c) => c.method === "permissionProfile/list")).toHaveLength(2);
    expect(state.calls.filter((c) => c.run === 2 && c.method === "thread/resume")).toEqual([
      { run: 2, method: "thread/resume", params: { threadId: "th-as-1", excludeTurns: true } },
    ]);
    expect(state.serverRequestResponses.length).toBeGreaterThanOrEqual(2);
    expect(state.serverRequestResponses.every((r) => r.error?.code === -32601)).toBe(true);
  });

  it("leaves already-compatible threads untouched without mutating permissions", async () => {
    const dir = makeTempDir("as-handoff-ok-");
    const cwd = makeTempDir("as-handoff-ok-cwd-");
    const stateFile = join(dir, "state.json");
    const binary = makeFakeCodexBinary(dir, stateFile, { mode: "already_compatible" });

    const out = await prepareCodexChatGPTHandoff({ binary, threadId: "th-plain-1", cwd });
    expect(out).toEqual({
      ok: true,
      threadId: "th-plain-1",
      status: "already_compatible",
      permissionChanged: false,
    });
    const state = JSON.parse(readFileSync(stateFile, "utf8")) as { runCount: number; calls: { method: string }[] };
    expect(state.runCount).toBe(1);
    expect(state.calls.some((c) => c.method === "permissionProfile/list")).toBe(false);
  });

  it("refuses when :read-only is disallowed by policy, or when another unknown profile is missing, without changing permissions", async () => {
    const dir = makeTempDir("as-handoff-deny-");
    const cwd = makeTempDir("as-handoff-deny-cwd-");

    const denyBin = makeFakeCodexBinary(dir, join(dir, "deny.json"), { allowReadOnly: false });
    await expect(prepareCodexChatGPTHandoff({ binary: denyBin, threadId: "th-1", cwd })).rejects.toMatchObject({
      status: 403,
      code: "codex_handoff_policy_denied",
      permissionChanged: false,
    });

    const otherBin = makeFakeCodexBinary(dir, join(dir, "other.json"), { mode: "other_missing_profile" });
    await expect(prepareCodexChatGPTHandoff({ binary: otherBin, threadId: "th-2", cwd })).rejects.toMatchObject({
      status: 502,
      code: "codex_handoff_failed",
      permissionChanged: false,
    });

    // Exact case-sensitive profile matching: prefix or different-case profiles MUST NOT be treated as `agentswitch` (#7308, #7309, #7311).
    for (const name of ["agentswitch-team", "AgentSwitch"]) {
      const bin = makeFakeCodexBinary(dir, join(dir, `${name}.json`), { mode: "other_missing_profile", missingProfileName: name });
      await expect(prepareCodexChatGPTHandoff({ binary: bin, threadId: `th-${name}`, cwd })).rejects.toMatchObject({
        status: 502,
        code: "codex_handoff_failed",
        permissionChanged: false,
      });
    }
  });

  it("handles spawn ENOENT without unhandled rejection, rejects non-zero exit codes, and marks permissionChanged=true on write disconnect (#7308, #7309)", async () => {
    const dir = makeTempDir("as-handoff-err-");
    const cwd = makeTempDir("as-handoff-err-cwd-");
    const unhandled: unknown[] = [];
    const onUnhandled = (reason: unknown) => { unhandled.push(reason); };
    process.on("unhandledRejection", onUnhandled);
    try {
      await expect(prepareCodexChatGPTHandoff({ binary: join(dir, "missing-codex-bin"), threadId: "th-enoent", cwd })).rejects.toMatchObject({
        status: 502,
        code: "codex_handoff_failed",
        permissionChanged: false,
      });
      await new Promise((r) => setTimeout(r, 40));
      expect(unhandled).toEqual([]);
    } finally {
      process.off("unhandledRejection", onUnhandled);
    }

    const discBin = makeFakeCodexBinary(dir, join(dir, "disc.json"), { disconnectOnWrite: true });
    await expect(prepareCodexChatGPTHandoff({ binary: discBin, threadId: "th-disc", cwd })).rejects.toMatchObject({
      status: 502,
      code: "codex_handoff_verify_failed",
      permissionChanged: true,
    });

    const badExit1 = makeFakeCodexBinary(dir, join(dir, "exit1.json"), { mode: "already_compatible", exitCodeOnRun: { "1": 17 } });
    await expect(prepareCodexChatGPTHandoff({ binary: badExit1, threadId: "th-exit1", cwd })).rejects.toMatchObject({
      status: 502,
      permissionChanged: false,
    });

    const badExit2 = makeFakeCodexBinary(dir, join(dir, "exit2.json"), { exitCodeOnRun: { "2": 17 } });
    await expect(prepareCodexChatGPTHandoff({ binary: badExit2, threadId: "th-exit2", cwd })).rejects.toMatchObject({
      status: 502,
      code: "codex_handoff_verify_failed",
      permissionChanged: true,
    });
  });

  it("reports permissionChanged=true when Phase 1 switched permissions but Phase 2 verification fails", async () => {
    const dir = makeTempDir("as-handoff-vfail-");
    const cwd = makeTempDir("as-handoff-vfail-cwd-");
    const binary = makeFakeCodexBinary(dir, join(dir, "vfail.json"), { failVerify: true });

    await expect(prepareCodexChatGPTHandoff({ binary, threadId: "th-vfail", cwd })).rejects.toMatchObject({
      status: 502,
      code: "codex_handoff_verify_failed",
      permissionChanged: true,
    });
  });

  it("rejects active writer lock errors with 409 codex_handoff_busy", async () => {
    const dir = makeTempDir("as-handoff-busy-");
    const cwd = makeTempDir("as-handoff-busy-cwd-");
    const binary = makeFakeCodexBinary(dir, join(dir, "busy.json"), { busyOnRun: 1 });

    await expect(prepareCodexChatGPTHandoff({ binary, threadId: "th-busy", cwd })).rejects.toMatchObject({
      status: 409,
      code: "codex_handoff_busy",
      permissionChanged: false,
    });
  });
});

describe("POST /sessions/codex/:id/handoff-chatgpt route guards (#7204, #7228)", () => {
  it("stays local-only, enforces default profile, checks active/external locks, serializes concurrent calls, and blocks delete mid-handoff", async () => {
    const dir = makeTempDir("as-handoff-api-");
    const cwd = makeTempDir("as-handoff-api-cwd-");
    const defaultSessions = join(dir, "default-codex", "sessions");
    const isolatedSessions = join(dir, "isolated-codex", "sessions");
    writeCodexRollout(defaultSessions, "sess-def-1", cwd);
    writeCodexRollout(defaultSessions, "sess-prof-1", cwd);
    writeCodexRollout(isolatedSessions, "sess-iso-1", cwd);
    // API-key relay session (`model_provider: "agentswitch"`) must be rejected (#7314).
    const keyDir = join(defaultSessions, "2026", "12", "30");
    writeFileSync(
      join(keyDir, "rollout-2026-12-30T10-00-00-sess-key-1.jsonl"),
      `${JSON.stringify({ timestamp: "2026-12-30T10:00:00.000Z", type: "session_meta", payload: { id: "sess-key-1", cwd, originator: "codex_cli_rs", model_provider: "agentswitch" } })}\n${JSON.stringify({ timestamp: "2026-12-30T10:00:01.000Z", type: "response_item", payload: { type: "message", role: "user", content: [{ type: "input_text", text: "api key session" }] } })}\n`,
      "utf8",
    );

    const sessions = new SessionMonitor({
      claudeProjects: join(dir, "no-claude"),
      codexSessions: defaultSessions,
      codexProfileSessions: () => [isolatedSessions],
      opencodeDb: join(dir, "no-opencode.db"),
      agyHome: join(dir, "no-agy"),
      excluded: [],
    });

    let external: Elsewhere | null = null;
    const launcher: Launcher = () => ({ file: "/bin/sh", args: ["-c", "sleep 30"], env: {}, hooks: false });
    const host = new TerminalHost({ launcher, killGraceMs: 200 });
    cleanups.push(() => { for (const t of host.list()) { try { host.remove(t.id); } catch { /* ignore */ } } });

    const profiles = new ProfileStore({ home: join(dir, "as-home"), userHome: dir });
    const workProfile = profiles.create("codex", "Work", "subscription");
    profiles.noteSession("codex", "sess-prof-1", workProfile.id);

    let releaseHandoff: (() => void) | null = null;
    let notifyEntered!: () => void;
    const handoffEntered = new Promise<void>((resolve) => { notifyEntered = resolve; });
    const handoffCalls: { threadId: string; cwd: string; codexHome: string }[] = [];
    const app = new Hono();
    const deps = {
      sessions,
      profiles,
      terminals: {
        host,
        audit: { record() {} },
        agents: ["codex"],
        style: () => ({}),
        elsewhere: async () => external,
      },
      codexHandoff: async (req: { threadId: string; cwd: string; codexHome: string }) => {
        handoffCalls.push(req);
        if (releaseHandoff === null && req.threadId === "sess-def-1") {
          await new Promise<void>((resolve) => {
            releaseHandoff = resolve;
            notifyEntered();
          });
        }
        return { ok: true as const, threadId: req.threadId, status: "converted" as const, permissionChanged: true, profile: ":read-only" as const, approvalPolicy: "on-request" as const };
      },
    } as unknown as ApiDeps;
    mountSessions(app, deps);
    mountTerminals(app, deps);

    // 1. NEVER on REMOTE_ROUTES and rejects remote caller with 403.
    expect(REMOTE_ROUTES.some(([, p]) => p.includes("handoff-chatgpt"))).toBe(false);
    const remoteRes = await app.request("/sessions/codex/sess-def-1/handoff-chatgpt", { method: "POST" }, markRemote({}, { deviceId: "dev-1", role: "phone" }));
    expect(remoteRes.status).toBe(403);

    // 2. Rejects invalid session ID, missing session, non-default profile (map AND isolated folder).
    expect((await app.request("/sessions/codex/..bad/handoff-chatgpt", { method: "POST" })).status).toBe(400);
    expect((await app.request("/sessions/codex/no-such-id/handoff-chatgpt", { method: "POST" })).status).toBe(404);
    expect((await app.request("/sessions/codex/sess-prof-1/handoff-chatgpt", { method: "POST" })).status).toBe(400);
    expect((await app.request("/sessions/codex/sess-iso-1/handoff-chatgpt", { method: "POST" })).status).toBe(400);
    expect((await app.request("/sessions/codex/sess-key-1/handoff-chatgpt", { method: "POST" })).status).toBe(400);

    // 3. Rejects when occupied by external writer.
    external = { pid: 99999, app: "ChatGPT" };
    const extRes = await app.request("/sessions/codex/sess-def-1/handoff-chatgpt", { method: "POST" });
    expect(extRes.status).toBe(409);
    external = null;

    // 4. Rejects when open in an active AgentSwitch terminal; succeeds after DELETE /terminals/:id?wait=1.
    const resumedRes = await app.request("/terminals/resume", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ harness: "codex", cwd, agentSessionId: "sess-def-1" }),
    });
    expect(resumedRes.status).toBe(201);
    const tid = ((await resumedRes.json()) as { terminal: { id: string } }).terminal.id;
    const termRes = await app.request("/sessions/codex/sess-def-1/handoff-chatgpt", { method: "POST" });
    expect(termRes.status).toBe(409);
    // DELETE with mismatched or empty expectedSessionId refuses with 409/400 without stopping the terminal (#7336, #7337).
    const emptyExpected = await app.request(`/terminals/${tid}?wait=1&expectedSessionId=`, { method: "DELETE" });
    expect(emptyExpected.status).toBe(400);
    const wrongExpected = await app.request(`/terminals/${tid}?wait=1&expectedSessionId=sess-other`, { method: "DELETE" });
    expect(wrongExpected.status).toBe(409);
    expect(host.get(tid)?.status).not.toBe("exited");
    const closedRes = await app.request(`/terminals/${tid}?wait=1&expectedSessionId=sess-def-1`, { method: "DELETE" });
    expect(closedRes.status).toBe(200);

    // 5. Serializes concurrent handoffs and blocks DELETE while handoff is in-flight.
    const firstPromise = Promise.resolve(app.request("/sessions/codex/sess-def-1/handoff-chatgpt", { method: "POST" }));
    const entered = await Promise.race([
      handoffEntered.then(() => "entered"),
      firstPromise.then(async (r) => `early:${r.status}:${await r.clone().text()}`),
    ]);
    expect(entered).toBe("entered");
    const dupRes = await app.request("/sessions/codex/sess-def-1/handoff-chatgpt", { method: "POST" });
    expect(dupRes.status).toBe(409);
    const resumeDuring = await app.request("/terminals/resume", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ harness: "codex", cwd, agentSessionId: "sess-def-1" }),
    });
    expect(resumeDuring.status).toBe(409);
    const delDuring = await app.request("/sessions/codex/sess-def-1", { method: "DELETE" });
    expect(delDuring.status).toBe(409);

    releaseHandoff!();
    const okRes = await firstPromise;
    expect(okRes.status).toBe(200);
    expect(await okRes.json()).toMatchObject({ ok: true, threadId: "sess-def-1", status: "converted", permissionChanged: true });
    expect(handoffCalls).toEqual([{ threadId: "sess-def-1", cwd, codexHome: join(dir, "default-codex") }]);
  });
});

describe("CodexCompanion server-mode permission rebind on resume (#7228 §6)", () => {
  async function wsMock(answer: (method: string, params: Record<string, unknown>) => unknown) {
    const seen: { method?: string; params?: Record<string, unknown> }[] = [];
    const sockets = new Set<Socket>();
    const server = createServer((_req, res) => res.writeHead(404).end());
    server.on("upgrade", (req: IncomingMessage, socket: Socket) => {
      const accept = createHash("sha1").update(`${req.headers["sec-websocket-key"]}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64");
      socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
      sockets.add(socket);
      const send = (text: string) => {
        const body = Buffer.from(text, "utf8");
        const head = body.length < 126 ? Buffer.from([0x81, body.length]) : Buffer.from([0x81, 126, body.length >> 8, body.length & 0xff]);
        socket.write(Buffer.concat([head, body]));
      };
      let pending = Buffer.alloc(0);
      socket.on("data", (d: Buffer) => {
        pending = Buffer.concat([pending, d]);
        for (;;) {
          if (pending.length < 2) return;
          let n = pending[1]! & 0x7f, at = 2;
          if (n === 126) { if (pending.length < 4) return; n = pending.readUInt16BE(2); at = 4; }
          if (pending.length < at + 4 + n) return;
          const mask = pending.subarray(at, at + 4), payload = Buffer.from(pending.subarray(at + 4, at + 4 + n));
          const opcode = pending[0]! & 0x0f;
          pending = pending.subarray(at + 4 + n);
          if (opcode === 0x8) { socket.end(); return; }
          for (let i = 0; i < n; i++) payload[i] = payload[i]! ^ mask[i & 3]!;
          const msg = JSON.parse(payload.toString("utf8")) as { id?: number; method?: string; params?: Record<string, unknown> };
          seen.push(msg);
          if (msg.id === undefined) continue;
          try { send(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: answer(msg.method!, msg.params ?? {}) ?? {} })); }
          catch (err) { send(JSON.stringify({ jsonrpc: "2.0", id: msg.id, error: { code: -32000, message: (err as Error).message } })); }
        }
      });
      socket.on("close", () => sockets.delete(socket));
    });
    await new Promise<void>((ok) => server.listen(0, "127.0.0.1", ok));
    cleanups.push(() => { for (const s of sockets) s.destroy(); server.close(); });
    return { url: `ws://127.0.0.1:${(server.address() as AddressInfo).port}`, seen };
  }

  it("rebinds resumed thread to agentswitch+on-request before attaching TUI, and falls back to CLI TUI if verification fails", async () => {
    const dir = makeTempDir("as-codex-rebind-");
    const okMock = await wsMock((method, params) => {
      if (method === "initialize") return {};
      if (method === "thread/resume") return { thread: { id: params.threadId }, activePermissionProfile: { id: "agentswitch" }, approvalPolicy: "on-request" };
      if (method === "thread/unsubscribe") return { status: "unsubscribed" };
      return {};
    });
    let stopped = 0;
    const comp = new CodexCompanion({
      binary: "codex",
      cwd: dir,
      env: {},
      dir,
      args: ["resume", "-C", dir, "th-rebind-1", "-a", "on-request", "-c", 'default_permissions="agentswitch"', "-c", 'permissions.agentswitch={ extends = ":workspace" }'],
      serve: async () => ({ url: okMock.url, token: "t1", proc: { onExit: () => {}, stop: async () => { stopped++; }, detach: () => {} } }),
    });
    const started = await comp.start();
    expect(started).not.toBeNull();
    expect(okMock.seen.find((m) => m.method === "thread/resume")?.params).toEqual({
      threadId: "th-rebind-1",
      permissions: "agentswitch",
      approvalPolicy: "on-request",
      excludeTurns: true,
    });
    expect(okMock.seen.some((m) => m.method === "thread/unsubscribe")).toBe(true);
    comp.stop();

    // If the server leaves the thread on `:read-only`, CodexCompanion must stop the server and return null (CLI TUI fallback).
    const badMock = await wsMock((method, params) => {
      if (method === "initialize") return {};
      if (method === "thread/resume") return { thread: { id: params.threadId }, activePermissionProfile: { id: ":read-only" } };
      return {};
    });
    const badComp = new CodexCompanion({
      binary: "codex",
      cwd: dir,
      env: {},
      dir,
      args: ["resume", "-C", dir, "th-rebind-2", "-a", "on-request", "-c", 'default_permissions="agentswitch"'],
      serve: async () => ({ url: badMock.url, token: "t2", proc: { onExit: () => {}, stop: async () => { stopped++; }, detach: () => {} } }),
    });
    const fallback = await badComp.start();
    expect(fallback).toBeNull();
    expect(stopped).toBeGreaterThanOrEqual(1);

    // Mismatched thread.id or approvalPolicy !== "on-request" must also stop server and fall back (#7310).
    const badPolicyMock = await wsMock((method, params) => {
      if (method === "initialize") return {};
      if (method === "thread/resume") return { thread: { id: params.threadId }, activePermissionProfile: { id: "agentswitch" }, approvalPolicy: "never" };
      return {};
    });
    const badPolicyComp = new CodexCompanion({
      binary: "codex",
      cwd: dir,
      env: {},
      dir,
      args: ["resume", "-C", dir, "th-rebind-3", "-a", "on-request", "-c", 'default_permissions="agentswitch"'],
      serve: async () => ({ url: badPolicyMock.url, token: "t3", proc: { onExit: () => {}, stop: async () => { stopped++; }, detach: () => {} } }),
    });
    expect(await badPolicyComp.start()).toBeNull();
  });
});

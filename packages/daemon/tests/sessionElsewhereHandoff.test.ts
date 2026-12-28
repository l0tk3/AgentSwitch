import { Hono } from "hono";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { mountSessions } from "../src/api/sessions.js";
import { mountTerminals } from "../src/api/terminals.js";
import type { ApiDeps } from "../src/api/shared.js";
import { REMOTE_ROUTES } from "../src/remote/routes.js";
import { SessionMonitor } from "../src/sessions/monitor.js";
import { TerminalHost, type Companion, type Launcher } from "../src/terminals/host.js";
import type { Elsewhere } from "../src/terminals/elsewhere.js";

const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) {
    try { cleanups.pop()!(); } catch { /* ignore */ }
  }
});

describe("external session elsewhere status & handoff lock release (#6312)", () => {
  it("reports external lock status, release transition, openTerminalId, forkable/checked, and validates input", async () => {
    const dir = mkdtempSync(join(tmpdir(), "as-6312-"));
    const cwd = mkdtempSync(join(tmpdir(), "as-6312-cwd-"));
    const sessions = new SessionMonitor({
      claudeProjects: join(dir, "no-claude"),
      codexSessions: join(dir, "no-codex"),
      opencodeDb: join(dir, "no-opencode.db"),
      agyHome: join(dir, "no-agy"),
      excluded: [],
    });

    let external: Elsewhere | null = { pid: 63697, app: "ChatGPT" };
    let elsewhereCalls = 0;
    const launcher: Launcher = () => ({ file: "/bin/sh", args: ["-c", "sleep 30"], env: {}, hooks: false });
    const host = new TerminalHost({ launcher, killGraceMs: 200 });
    cleanups.push(() => { for (const t of host.list()) { try { host.remove(t.id); } catch { /* ignore */ } } });

    const app = new Hono();
    const deps = {
      sessions,
      terminals: {
        host,
        audit: { record() {} },
        agents: ["codex", "claude-code", "agy", "opencode", "pi"],
        style: () => ({}),
        elsewhere: async () => {
          elsewhereCalls += 1;
          return external;
        },
      },
    } as unknown as ApiDeps;
    mountSessions(app, deps);
    mountTerminals(app, deps);

    // 1) Remote route whitelist allows paired iOS/Android/Mac clients to poll `/elsewhere`.
    expect(REMOTE_ROUTES.some(([m, p]) => m === "GET" && p === "/sessions/:harness/:id/elsewhere")).toBe(true);

    // 2) Validation guards against unknown harness and path traversal.
    expect((await app.request("/sessions/unknown/sess-1/elsewhere")).status).toBe(404);
    expect((await app.request("/sessions/codex/..foo/elsewhere")).status).toBe(400);

    // 3) Locked in ChatGPT.app -> reports elsewhere, forkable=true, checked=true.
    const lockedRes = await app.request("/sessions/codex/sess-1/elsewhere");
    expect(lockedRes.status).toBe(200);
    expect(await lockedRes.json()).toEqual({
      elsewhere: { pid: 63697, app: "ChatGPT" },
      openTerminalId: null,
      forkable: true,
      checked: true,
    });

    // 4) POST /terminals/resume returns 409 with both `elsewhere` and `forkable` for forkable (codex) and non-forkable (agy).
    const codex409 = await app.request("/terminals/resume", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ harness: "codex", cwd, agentSessionId: "sess-1" }),
    });
    expect(codex409.status).toBe(409);
    expect(await codex409.json()).toMatchObject({ elsewhere: { pid: 63697, app: "ChatGPT" }, forkable: true });

    const agy409 = await app.request("/terminals/resume", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ harness: "agy", cwd, agentSessionId: "sess-agy" }),
    });
    expect(agy409.status).toBe(409);
    expect(await agy409.json()).toMatchObject({ elsewhere: { pid: 63697, app: "ChatGPT" }, forkable: false });

    // 5) Non-forkable and unchecked harness flags.
    const agyStatus = await app.request("/sessions/agy/sess-agy/elsewhere");
    expect(await agyStatus.json()).toEqual({
      elsewhere: { pid: 63697, app: "ChatGPT" },
      openTerminalId: null,
      forkable: false,
      checked: true,
    });
    const piStatus = await app.request("/sessions/pi/sess-pi/elsewhere");
    expect(await piStatus.json()).toEqual({
      elsewhere: null,
      openTerminalId: null,
      forkable: true,
      checked: false,
    });

    // 5b) Forking an externally-occupied session (`fork: true` sets `resumedFrom: "sess-1"` without claiming `agentSessionId: "sess-1"`)
    // MUST NOT mask `sess-1`'s external lock or return the fork terminal as `openTerminalId` (#6315).
    const forked = await app.request("/terminals/resume", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ harness: "codex", cwd, agentSessionId: "sess-1", fork: true }),
    });
    expect(forked.status).toBe(201);
    const afterFork = await app.request("/sessions/codex/sess-1/elsewhere");
    expect(await afterFork.json()).toEqual({
      elsewhere: { pid: 63697, app: "ChatGPT" },
      openTerminalId: null,
      forkable: true,
      checked: true,
    });

    // 6) External lock released -> elsewhere becomes null, ready to take over.
    external = null;
    const releasedRes = await app.request("/sessions/codex/sess-1/elsewhere");
    expect(await releasedRes.json()).toEqual({
      elsewhere: null,
      openTerminalId: null,
      forkable: true,
      checked: true,
    });

    // 7) Resume succeeds -> /elsewhere now reports openTerminalId without invoking elsewhereCheck.
    const resumed = await app.request("/terminals/resume", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ harness: "codex", cwd, agentSessionId: "sess-1" }),
    });
    expect(resumed.status).toBe(201);
    const tid = ((await resumed.json()) as { terminal: { id: string } }).terminal.id;
    const callsBefore = elsewhereCalls;
    const openRes = await app.request("/sessions/codex/sess-1/elsewhere");
    expect(await openRes.json()).toEqual({
      elsewhere: null,
      openTerminalId: tid,
      forkable: true,
      checked: true,
    });
    expect(elsewhereCalls).toBe(callsBefore);
  });

  it("DELETE /terminals/:id?wait=1 awaits companion.stopAndWait() so Codex app-server releases writer lock before returning", async () => {
    const cwd = mkdtempSync(join(tmpdir(), "as-6312-wait-"));
    let companionStopped = false;
    let releaseCompanion!: () => void;
    const companionDone = new Promise<void>((resolve) => { releaseCompanion = resolve; });

    const companion: Companion = {
      reportsStatus: false,
      async start() { return { args: ["-c", "sleep 30"], env: {} }; },
      attach() {},
      stop() {},
      async stopAndWait() {
        await companionDone;
        companionStopped = true;
      },
    };
    const host = new TerminalHost({
      launcher: () => ({ file: "/bin/sh", args: ["-c", "sleep 30"], env: {}, hooks: false, companion }),
      killGraceMs: 500,
    });
    cleanups.push(() => { for (const t of host.list()) { try { host.remove(t.id); } catch { /* ignore */ } } });

    const app = new Hono();
    mountTerminals(app, {
      terminals: {
        host,
        audit: { record() {} },
        agents: ["codex"],
        style: () => ({}),
        elsewhere: async () => null,
      },
    } as unknown as ApiDeps);

    const created = await app.request("/terminals", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ harness: "codex", cwd, mode: "auto" }),
    });
    expect(created.status).toBe(201);
    const tid = ((await created.json()) as { terminal: { id: string } }).terminal.id;

    let deleteDone = false;
    const delPromise = Promise.resolve(app.request(`/terminals/${tid}?wait=1`, { method: "DELETE" })).then((r) => {
      deleteDone = true;
      return r;
    });

    // Wait briefly: PTY exits quickly, but DELETE ?wait=1 MUST still wait for companion.stopAndWait().
    await new Promise((r) => setTimeout(r, 80));
    expect(companionStopped).toBe(false);
    expect(deleteDone).toBe(false);

    releaseCompanion();
    const res = await delPromise;
    expect(res.status).toBe(200);
    expect(companionStopped).toBe(true);
  });
});

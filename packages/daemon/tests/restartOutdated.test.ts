/** An agent updated while its terminals still run the old build (user #4059): they are said to be `outdated`, and
 *  `POST /terminals/restart` ends each one at rest and goes on with the same session under the same profile and
 *  mode on the build there is now; a busy one waits until it rests. */

import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it } from "vitest";
import { Hono } from "hono";
import type { ApiDeps } from "../src/api/shared.js";
import { ProfileStore } from "../src/profiles/store.js";
import { mountTerminals } from "../src/api/terminals.js";
import { TerminalHost, type LaunchRequest } from "../src/terminals/host.js";
import { cachedPrints } from "../src/terminals/programPrint.js";

const closers: (() => unknown)[] = [];
afterEach(async () => { for (const c of closers.splice(0)) await c(); });

function world() {
  const root = mkdtempSync(join(tmpdir(), "agentswitch-restart-"));
  const userHome = join(root, "user"), home = join(root, "as");
  mkdirSync(join(userHome, ".claude"), { recursive: true });
  writeFileSync(join(userHome, ".claude.json"), JSON.stringify({ hasCompletedOnboarding: true }));
  return { root, store: new ProfileStore({ home, userHome, now: () => 1_000 }) };
}

/** Terminals of a made-up Claude Code: "/bin/sh" is its program, and `build` which build that path stands for. */
async function setUp() {
  const w = world();
  const state = { build: "2.1.0", other: false };
  const launches: LaunchRequest[] = [];
  const host = new TerminalHost({
    currentProgram: () => "/bin/sh",
    programPrint: (file) => (file === "/bin/sh" ? `sh\n${state.build}` : null),
    launcher(req) {
      launches.push(req);
      // `other`: a program other than the agent's own (as the sign-in's shell): never said outdated.
      return { file: state.other ? "/bin/zsh" : "/bin/sh", args: ["-c", "printf '❯ '; exec /bin/sleep 30"], env: { PATH: "/usr/bin:/bin" }, hooks: true };
    },
  });
  closers.push(() => host.closeAll());
  const app = new Hono();
  const audit: unknown[] = [];
  mountTerminals(app, { sessions: { find: () => null, locate: () => null }, profiles: w.store, profileBrowsers: { of: () => ({ visible: () => false }) },
    terminals: { host, recoverWaitMs: 2000, restartLookMs: 40, audit: { record: (x: unknown) => audit.push(x) }, agents: ["claude-code", "codex"], style: () => ({}), elsewhere: async () => null, signedIn: async () => true } } as unknown as ApiDeps);
  const call = async (path: string, body: unknown) => {
    const res = await app.request(path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    return { status: res.status, ...(await res.json()) as any };
  };
  const open = async (session: string, extra: Record<string, unknown> = {}) =>
    { const r = await call("/terminals/resume", { harness: "claude-code", agentSessionId: session, cwd: w.root, ...extra }); if (!r.terminal) throw new Error(JSON.stringify(r)); return r.terminal.id as string; };
  const hook = (id: string, event: string, payload: Record<string, unknown>) => host.hook(id, (host as any).sessions.get(id).hookToken, { event, payload });
  return { w, state, launches, host, call, open, hook, audit };
}

it("a terminal is outdated once its agent's program is another build than it started; not one that runs another program", async () => {
  const { state, host, open } = await setUp();
  const a = await open("sess-a");
  state.other = true;
  const b = await open("sess-b");
  expect(host.get(a)?.outdated).toBeUndefined();
  state.build = "2.2.0";
  expect(host.get(a)?.outdated).toBe(true);
  expect(host.get(b)?.outdated).toBeUndefined();
});

it("lists the outdated ones, then restarts one at rest on the same session, profile and mode; the old one goes", async () => {
  const { w, state, host, call, open, launches } = await setUp();
  const own = w.store.create("claude-code", "Work", "subscription").id;
  const a = await open("sess-a", { profile: own, mode: "auto", allowContextTransfer: true });
  await open("sess-b");
  state.build = "2.2.0";
  await expect.poll(() => host.get(a)?.status).toBe("idle");
  const plan = await call("/terminals/restart", {});
  expect(plan.restarts.map((r: { id: string }) => r.id).sort()).toEqual(host.list().map((x) => x.id).sort());
  const before = launches.length;
  const done = await call("/terminals/restart", { confirmed: true, ids: [a] });
  expect(done.results[0]).toMatchObject({ id: a, ok: true });
  const now = host.get(done.results[0].terminal)!;
  expect(launches.length).toBe(before + 1);
  expect(launches.at(-1)).toMatchObject({ resume: "sess-a", mode: "auto" });
  expect({ session: now.agentSessionId, profile: now.profile?.id, mode: now.mode, outdated: now.outdated, old: host.get(a) ?? undefined }).toEqual({ session: "sess-a", profile: own, mode: "auto", outdated: undefined, old: undefined });
});

it("a busy one waits and is restarted once it rests; `now` leaves it alone; a wait can be given up", { timeout: 20000 }, async () => {
  const { state, host, call, open, hook } = await setUp();
  const a = await open("sess-a"), b = await open("sess-b"), c = await open("sess-c");
  state.build = "2.2.0";
  for (const id of [a, b, c]) await hook(id, "UserPromptSubmit", { session_id: host.get(id)!.agentSessionId, prompt: "go" });
  expect(host.get(a)?.status).toBe("working");
  const now = await call("/terminals/restart", { confirmed: true, ids: [b], now: true });
  expect(now.results[0]).toMatchObject({ ok: false, code: "working" });
  expect(host.get(b)?.restartPending).toBeUndefined();
  const later = await call("/terminals/restart", { confirmed: true, ids: [a, c] });
  expect(later.results.map((r: { pending?: boolean }) => r.pending)).toEqual([true, true]);
  expect(host.get(a)?.restartPending).toBe(true);
  expect((await call(`/terminals/${c}/restart/cancel`, {})).ok).toBe(true);
  expect(host.get(c)?.restartPending).toBeUndefined();
  await hook(a, "Stop", { session_id: "sess-a" });
  await hook(c, "Stop", { session_id: "sess-c" });
  await expect.poll(() => host.get(a) ?? undefined, { timeout: 5000 }).toBeUndefined();
  const fresh = host.list().find((x) => x.agentSessionId === "sess-a")!;
  expect({ outdated: fresh.outdated, pending: fresh.restartPending }).toEqual({ outdated: undefined, pending: undefined });
  await new Promise((r) => setTimeout(r, 200));
  expect(host.get(c)?.agentSessionId).toBe("sess-c");
  expect(host.get(b)?.agentSessionId).toBe("sess-b");
});

it("the build a path stands for is asked again only after a while", () => {
  let t = 0, asked = 0;
  const print = cachedPrints(1000, () => t, () => `x${++asked}`);
  expect([print("/a"), print("/a")]).toEqual(["x1", "x1"]);
  t = 1500;
  expect(print("/a")).toBe("x2");
});

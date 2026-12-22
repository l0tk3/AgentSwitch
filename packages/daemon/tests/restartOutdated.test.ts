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
  const state = { build: "2.1.0", other: false, wrapped: false, during: async () => {} };
  const launches: LaunchRequest[] = [];
  const host = new TerminalHost({
    currentProgram: () => "/bin/sh",
    programPrint: (file) => (file === "/bin/sh" ? `sh\n${state.build}` : null),
    launcher(req) {
      launches.push(req);
      // `other`: a program other than the agent's own (as the sign-in's shell): never said outdated.
      return { file: state.other || state.wrapped ? "/bin/zsh" : "/bin/sh", ...(state.wrapped ? { program: "/bin/sh" } : {}), args: ["-c", "printf '❯ '; exec /bin/sleep 30"], env: { PATH: "/usr/bin:/bin" }, hooks: true };
    },
  });
  closers.push(() => host.closeAll());
  const app = new Hono();
  const audit: unknown[] = [];
  // A profile's proxy, made up: its check runs `state.during` first.
  const exits = { check: async () => { await state.during(); return { ip: "", place: null, timezone: null }; }, address: async () => ({ server: "http://127.0.0.1:9", username: "u", password: "p" }), drop: async () => {}, directChanged: () => {} };
  mountTerminals(app, { sessions: { find: () => null, locate: () => null }, profiles: w.store, exits, profileBrowsers: { of: () => ({ visible: () => false }) },
    apiKeys: { plain: async () => "a-key" }, terminals: { host, recoverWaitMs: 2000, restartLookMs: 40, audit: { record: (x: unknown) => audit.push(x) }, agents: ["claude-code", "codex"], style: () => ({}), elsewhere: async () => null, signedIn: async () => true } } as unknown as ApiDeps);
  const call = async (path: string, body: unknown) => {
    const res = await app.request(path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    return { status: res.status, ...(await res.json()) as any };
  };
  const open = async (session: string, extra: Record<string, unknown> = {}) =>
    { const r = await call("/terminals/resume", { harness: "claude-code", agentSessionId: session, cwd: w.root, ...extra }); if (!r.terminal) throw new Error(JSON.stringify(r)); return r.terminal.id as string; };
  const hook = (id: string, event: string, payload: Record<string, unknown>) => host.hook(id, (host as any).sessions.get(id).hookToken, { event, payload });
  /** What a terminal is answered that asks for its key. */
  const keyOf = async (id: string) => (await app.request("/terminals/key", { method: "POST", headers: { "x-agentswitch-terminal": id, authorization: `Bearer ${(host as any).sessions.get(id).hookToken}` } })).status;
  return { w, state, launches, host, call, open, hook, audit, keyOf };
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
  // One started through a shell that asks for its key first is known by its own program (review #4714).
  Object.assign(state, { other: false, wrapped: true });
  const c = await open("sess-c");
  expect(host.get(c)?.outdated).toBeUndefined();
  state.build = "2.3.0";
  expect(host.get(c)?.outdated).toBe(true);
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

it("the build a path stands for is asked again only after a while, or at once for a program being started", () => {
  let t = 0, asked = 0;
  const print = cachedPrints(1000, () => t, () => `x${++asked}`);
  expect([print.get("/a"), print.get("/a")]).toEqual(["x1", "x1"]);
  t = 1500;
  expect(print.get("/a")).toBe("x2");
  expect(print.fresh("/a")).toBe("x3");
  expect(print.get("/a")).toBe("x3");
});

it("one that went busy again while its profile's proxy was checked keeps waiting, and is restarted at its next rest (review #4078)", { timeout: 15000 }, async () => {
  const { w, state, host, call, open, hook, launches } = await setUp();
  const own = w.store.create("claude-code", "Proxied", "subscription").id;
  w.store.setProxy("claude-code", own, { server: "http://127.0.0.1:9" } as never);
  const a = await open("sess-p", { profile: own, allowContextTransfer: true });
  state.build = "2.2.0";
  await hook(a, "UserPromptSubmit", { session_id: "sess-p", prompt: "go" });
  expect((await call("/terminals/restart", { confirmed: true, ids: [a] })).results[0].pending).toBe(true);
  let once = true;
  state.during = async () => { if (once) { once = false; await hook(a, "UserPromptSubmit", { session_id: "sess-p", prompt: "again" }); } };
  const before = launches.length;
  await hook(a, "Stop", { session_id: "sess-p" });
  await expect.poll(() => once).toBe(false);
  await new Promise((r) => setTimeout(r, 200));
  expect({ status: host.get(a)?.status, pending: host.get(a)?.restartPending, launched: launches.length - before }).toEqual({ status: "working", pending: true, launched: 0 });
  await hook(a, "Stop", { session_id: "sess-p" });
  await expect.poll(() => host.get(a) ?? undefined, { timeout: 5000 }).toBeUndefined();
  expect(host.list().find((x) => x.agentSessionId === "sess-p")?.profile?.id).toBe(own);
});

// Review #4071's cases (its file review4066.test.ts).
it('same API profile keeps its chosen model',async()=>{
 const {w,state,open,launches,call}=await setUp();
 const own=w.store.create("claude-code","Key","api",{key:"enc:v1:" + "A".repeat(40)}).id;
 const id=await open("api-profile",{profile:own,model:"chosen-model",allowContextTransfer:true});
 expect(launches.at(-1)?.model).toBe("chosen-model");
 state.build="3";
 const done=await call("/terminals/restart",{ids:[id],confirmed:true});
 expect(done.results[0].ok).toBe(true);
 expect(launches.at(-1)?.model).toBe("chosen-model");
});
it('working session cannot be restarted by a plain resume',async()=>{
 const {w,host,open,hook,call}=await setUp();
 const id=await open("s-work");
 await hook(id,"UserPromptSubmit",{session_id:"s-work",prompt:"running"});
 expect(host.get(id)?.status).toBe("working");
 const r=await call("/terminals/resume",{harness:"claude-code",agentSessionId:"s-work",switchFrom:id,restart:true,cwd:w.root});
 expect([400,409]).toContain(r.status);
 expect(host.get(id)?.status).toBe("working");
});
it('a pending restart cancelled while an earlier one starts does not fire',async()=>{
 const {host,open,hook,call,state,launches}=await setUp();
 const a=await open("aa"),b=await open("bb");
 state.build="3";
 for (const id of [a,b]) await hook(id,"UserPromptSubmit",{session_id:host.get(id)!.agentSessionId,prompt:"go"});
 await call("/terminals/restart",{ids:[a,b],confirmed:true});
 const original=host.stopped.bind(host);
 let entered!:()=>void,release!:()=>void;
 const gate=new Promise<void>(r=>release=r), start=new Promise<void>(r=>entered=r);
 host.stopped=async(id)=>{ if (id===a){entered();await gate;} return original(id); };
 await hook(a,"Stop",{session_id:"aa"});await hook(b,"Stop",{session_id:"bb"});
 await start;
 expect((await call("/terminals/"+b+"/restart/cancel",{})).ok).toBe(true);
 expect(host.get(b)?.restartPending).toBeUndefined();
 release();
 await expect.poll(()=>host.get(a)).toBeNull();
 await new Promise(r=>setTimeout(r,150));
 expect(launches.filter(x=>x.resume==="bb").length).toBe(1);
});
it('print of a new process cannot come from cached status of the last one',{timeout:10000},async()=>{
 const w=world();
 const f=join(w.root,"program");
 writeFileSync(f,"#!/bin/sh\nexec /bin/sleep 25\n",{mode:0o755});
 const h=new TerminalHost({currentProgram:()=>f,launcher(){return {file:f,args:[],env:{PATH:"/bin"},hooks:false}}});
 closers.push(()=>h.closeAll());
 const a=await h.spawn({harness:"claude-code",cwd:w.root});
 writeFileSync(f,"#!/bin/sh\n# updated\nexec /bin/sleep 25\n");
 const b=await h.spawn({harness:"claude-code",cwd:w.root});
 await new Promise(r=>setTimeout(r,3100));
 expect(h.get(a.id)?.outdated).toBe(true);
 expect(h.get(b.id)?.outdated).toBeUndefined();
});

it("Default given a key, or back on its own sign-in: a terminal gone on with is not started on the other's model (user #4704)", async () => {
  const { w, state, host, call, open, launches, keyOf } = await setUp();
  const again = async (id: string, build: string) => {
    state.build = build;
    await expect.poll(() => host.get(id)?.status).toBe("idle");
    const done = await call("/terminals/restart", { confirmed: true, ids: [id] });
    expect(done.results[0]).toMatchObject({ ok: true });
    return done.results[0].terminal as string;
  };
  const a = await open("sess-a", { model: "opus" });
  expect(launches.at(-1)).toMatchObject({ model: "opus" });
  expect(launches.at(-1)!.api).toBeUndefined();
  w.store.setApi("claude-code", "default", { key: "asv:1:abcdefghijklmnopqrstuvwx", baseUrl: "https://relay.example", model: "m1", models: ["m1", "m2"] });
  // What is open stays as it was started; restarted, it is the key's, on the key's model.
  expect(host.get(a)?.profile).toBeFalsy();
  const paid = await again(a, "2.2.0");
  expect(launches.at(-1)).toMatchObject({ resume: "sess-a", api: { baseUrl: "https://relay.example", model: "m1" } });
  expect(launches.at(-1)!.model).toBeUndefined();
  expect(host.get(paid)?.profile).toMatchObject({ id: "default", keyed: true });
  // No browser of its own for a key alone.
  expect(launches.at(-1)!.browserKey).toBeUndefined();
  // A conversation gone on with by a model remembered: one the address has, one it has not.
  const b = await open("sess-b", { model: "m2" });
  expect(launches.at(-1)!.model).toBe("m2");
  await open("sess-c", { model: "opus" });
  expect(launches.at(-1)!.model).toBeUndefined();
  // The same payment: its model goes on.
  const b2 = await again(b, "2.3.0");
  expect(launches.at(-1)!.model).toBe("m2");
  w.store.clearDefaultApi("claude-code");
  await again(b2, "2.4.0");
  expect(launches.at(-1)!.api).toBeUndefined();
  expect(launches.at(-1)!.model).toBeUndefined();
  // On the Mac's own sign-in under a proxy it is a profile too, but one with no key to ask for, also once Default has one.
  w.store.setProxy("claude-code", "default", { server: "http://127.0.0.1:9" });
  const own = await open("sess-d");
  w.store.setApi("claude-code", "default", { key: "asv:1:abcdefghijklmnopqrstuvwx", model: "m1" });
  expect(host.get(own)?.profile).toMatchObject({ id: "default" });
  expect(await keyOf(own)).toBe(409);
  expect(await keyOf(await open("sess-e"))).toBe(200);
});

/** A wait given up while a batch is under way is not taken up again by that batch when it comes to the terminal
 *  (review #4116 ①: a screen that asked the Mac for every outdated one sent a queued one along). */

import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it } from "vitest";
import { Hono } from "hono";
import type { ApiDeps } from "../src/api/shared.js";
import { ProfileStore } from "../src/profiles/store.js";
import { mountTerminals } from "../src/api/terminals.js";
import { TerminalHost, type LaunchRequest } from "../src/terminals/host.js";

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
  const state = { build: "2.1.0", other: false, during: async () => {} };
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
  // A profile's proxy, made up: its check runs `state.during` first.
  const exits = { check: async () => { await state.during(); return { ip: "", place: null, timezone: null }; }, address: async () => ({ server: "http://127.0.0.1:9", username: "u", password: "p" }), drop: async () => {}, directChanged: () => {} };
  mountTerminals(app, { sessions: { find: () => null, locate: () => null }, profiles: w.store, exits, profileBrowsers: { of: () => ({ visible: () => false }) },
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

it("a batch that comes to a terminal whose wait was given up meanwhile leaves it as it is", async () => {
 const {state,host,open,call,hook}=await setUp();
 const a=await open("one"), b=await open("two");
 state.build="new";
 await hook(b,"UserPromptSubmit",{session_id:"two",prompt:"start"});
 await call("/terminals/restart",{confirmed:true,ids:[b]});
 expect(host.get(b)?.restartPending).toBe(true);
 let enter!:()=>void,release!:()=>void;
 const entered=new Promise<void>(r=>enter=r),gate=new Promise<void>(r=>release=r);
 const stop=host.stopped.bind(host);
 host.stopped=async id=>{enter();await gate;await stop(id)};
 const batch=call("/terminals/restart",{ids:[a,b],confirmed:true});
 await entered;
 let done:any;
 try{
   expect((await call("/terminals/"+b+"/restart/cancel",{})).ok).toBe(true);
 } finally {release();done=await batch;}
 expect(done.results.find((r:any)=>r.id===b)).toMatchObject({ok:false,code:"cancelled"});
 expect(!!host.get(b)?.restartPending).toBe(false);
 await new Promise(r=>setTimeout(r,150));
 await hook(b,"Stop",{session_id:"two"});
 await new Promise(r=>setTimeout(r,200));
 expect(host.get(b)?.agentSessionId).toBe("two");
});

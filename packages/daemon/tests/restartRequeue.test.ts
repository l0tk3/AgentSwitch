// Review #4080's and #4081's cases (review4076/review4079.test.ts): a terminal that goes busy again while its restart is under way waits again; one that changed session does not.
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
async function setUp(check = async () => {}) {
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
  mountTerminals(app, { exits: { check: async () => { await check(); return {ip:null}; }, address:async()=>({server:"http://localhost:8888",username:"fake",password:"fake"}) }, sessions: { find: () => null, locate: () => null }, profiles: w.store, profileBrowsers: { of: () => ({ visible: () => false }) },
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

for (const which of ["restart","continue-as"] as const) it("lock "+which+" then the other",async()=>{
 const {host,call,w,open}=await setUp();
 const id=await open("locked");const target=w.store.create("claude-code","work","subscription").id;
 const restart=()=>call("/terminals/restart",{ids:[id],confirmed:true});
 const change=()=>call("/terminals/continue-as",{ids:[id],confirmed:true,harness:"claude-code",from:"default",to:target});
 let enter!:()=>void,release!:()=>void;
 const started=new Promise<void>(r=>enter=r),gate=new Promise<void>(r=>release=r);
 const stop=host.stopped.bind(host);
 host.stopped=async(id)=>{enter();await gate;await stop(id)};
 const p=which==="restart"?restart():change();
 await started;
 try {
  expect((await (which==="restart"?change():restart())).status).toBe(409);
  if(which==="restart"){
   expect((await call("/terminals/"+id+"/restart/cancel",{})).status).toBe(409);
   expect((await call("/terminals/resume",{harness:"claude-code",cwd:w.root,agentSessionId:"locked",switchFrom:id})).status).toBe(409);
  }
 } finally {release();await p}
});
for(const kind of ["working","waiting"] as const)it("a queued restart survives a new "+kind+" while checking its proxy",async()=>{
 let callback=async()=>{};
 const {host,w,open,call,hook,state,launches}=await setUp(()=>callback());
 const profile=w.store.create("claude-code","profile","subscription").id;
 const id=await open("one",{profile,allowContextTransfer:true});
 w.store.setProxy("claude-code",profile,{server:"http://localhost:8888"});
 state.build="3";
 await hook(id,"UserPromptSubmit",{session_id:"one",prompt:"start"});
 const r=await call("/terminals/restart",{ids:[id],confirmed:true});
 expect(r.results[0].pending).toBe(true);
 callback=async()=>{
  callback=async()=>{};
  if (kind==="working") await hook(id,"UserPromptSubmit",{session_id:"one",prompt:"again"});
  else await hook(id,"Notification",{notification_type:"permission_prompt",message:"approval"});
 };
 await hook(id,"Stop",{session_id:"one"});
 await expect.poll(()=>host.get(id)?.status).toBe(kind);
 await expect.poll(async()=> (await call("/terminals/restart",{ids:[],confirmed:true})).status).toBe(200);
 expect(launches.length).toBe(1);
 expect(host.get(id)?.restartPending).toBe(true);

 if (kind==="working") {
  await hook(id,"Stop",{session_id:"one"});
  await expect.poll(()=>host.get(id),{timeout:3000}).toBeNull();
  expect(launches.length).toBe(2);
 }
});
for(const now of [false,true])it("going busy in the first check, now="+now,async()=>{
 let callback=async()=>{};
 const {host,w,open,call,hook,state,launches}=await setUp(()=>callback());
 const profile=w.store.create("claude-code","profile","subscription").id;
 const id=await open("one",{profile,allowContextTransfer:true});
 w.store.setProxy("claude-code",profile,{server:"http://localhost:8888"});
 state.build="3";
 callback=async()=>{
  callback=async()=>{};
  await hook(id,"UserPromptSubmit",{session_id:"one",prompt:"again"});
 };
 const r=await call("/terminals/restart",{ids:[id],confirmed:true,now});
 expect(host.get(id)?.status).toBe("working");
 expect(launches.length).toBe(1);
 expect(!!r.results[0].pending).toBe(!now);
 expect(!!host.get(id)?.restartPending).toBe(!now);
 await hook(id,"Stop",{session_id:"one"});
 if(!now) await expect.poll(()=>host.get(id),{timeout:3000}).toBeNull();
 else expect(host.get(id)).toBeTruthy();
});
it("a session change while checking its proxy is not a busy retry",async()=>{
 let callback=async()=>{};
 const {host,w,open,call,hook,state,launches}=await setUp(()=>callback());
 const profile=w.store.create("claude-code","profile","subscription").id;
 const id=await open("one",{profile,allowContextTransfer:true});
 w.store.setProxy("claude-code",profile,{server:"http://localhost:8888"});
 state.build="3";
 await hook(id,"UserPromptSubmit",{session_id:"one",prompt:"start"});
 expect((await call("/terminals/restart",{ids:[id],confirmed:true})).results[0].pending).toBe(true);
 callback=async()=>{
  callback=async()=>{};
  await hook(id,"SessionStart",{session_id:"two",source:"resume"});
  await hook(id,"UserPromptSubmit",{session_id:"two",prompt:"go"});
 };
 await hook(id,"Stop",{session_id:"one"});
 await expect.poll(()=>host.get(id)?.agentSessionId).toBe("two");
 await expect.poll(async()=> (await call("/terminals/restart",{ids:[],confirmed:true})).status).toBe(200);
 expect(launches.length).toBe(1);
 expect(host.get(id)?.restartPending).toBeUndefined();
});

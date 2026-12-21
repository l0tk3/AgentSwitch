// The same reading on a real TerminalHost with a fake Codex that draws a fixed screen when typed to (review #3883,
// the auditor's cases). On b6a066b0 the last three fail: auto-retry took a 503 above an old message's dim › for this
// turn's error, and what a command printed ended at that › (nothing told, or the footer told with it).
import {it,expect,afterEach} from "vitest";
import {TerminalHost, inputState, screenRows} from "../src/terminals/host.js";
import {tmpdir} from "node:os";
const cleanups: (()=>void)[]=[];
afterEach(()=>{for(const c of cleanups.splice(0)) c()});
const wait=(ms:number)=>new Promise(r=>setTimeout(r,ms))
async function scenario(body:string) {
 const host=new TerminalHost({launcher:()=>({file:process.execPath,args:["-e", 'process.stdin.resume();process.stdout.write("probe-ready\\r\\n");process.stdin.on("data",()=>process.stdout.write('+JSON.stringify("\x1b[2J\x1b[H"+body)+'))'],env:{PATH:"/usr/bin:/bin"},hooks:true}),autoRetryDelayMs:3000,codexErrorLookMs:50});
 cleanups.push(()=>host.closeAll());
 const {id}=await host.spawn({harness:"codex",cwd:tmpdir(),cols:80,rows:24});
 const s=(host as any).sessions.get(id);
 for(let i=0;i<150 && !host.screen(id).rows.includes("probe-ready");i++)await wait(10)
 expect(host.screen(id).rows).toContain("probe-ready");
 const run=async()=>{host.write(id,"go\r");for(let i=0;i<150 && host.screen(id).rows[0]==="probe-ready";i++)await wait(10);expect(host.screen(id).rows[0]).not.toBe("probe-ready")};
 return {host,id,s,run};
}
const hist="\x1b[2m› \x1b[22mold question";
const rule="──────────";
const prompt="» \x1b[2mAsk Codex to do anything\x1b[22m";
it("Shell input never gets a delivery with old dim history",async()=>{
 const {host,id,run}=await scenario([hist,rule,"! ",rule].join("\r\n"));await run();
 expect(await host.say(id,"hello")).toBe(false)
});
it("indented dims and normal markers",async()=>{
 const {run,s}=await scenario(["  │ "+prompt,"  │ "+hist].join("\r\n"));await run();
 expect(inputState(screenRows(s.term))).toBe("empty")
});
it("an old dim question below an error is not the real prompt",async()=>{
 const {host,id,run,s}=await scenario(["■ 503 Service Unavailable",hist,rule,"  ? for shortcuts","\x1b]7501;state=error:app=codex\x07"].join("\r\n"));
 await host.hook(id,s.hookToken,{event:"UserPromptSubmit",payload:{prompt:"fake"}});await run();await wait(160);
 expect(inputState(screenRows(s.term))).toBe("missing")
 expect(host.lastTurn(id)?.line).not.toContain("503");
});
it("a dim historical question followed by the answer, no prompt drawn yet",async()=>{
 const {host,id,run}=await scenario([hist,"• Model changed to ultra"].join("\r\n"));
 host.commanded(id);await run();await wait(1650);
 expect(host.get(id)?.notices.map(n=>n.text)).toContain("Model changed to ultra");
 expect(host.get(id)?.notices.map(n=>n.text).join("\n")).not.toContain("old question");
});
it("a dim history row below the mark is not where command output ends",async()=>{
 const {host,id,run}=await scenario(["• Model changed to ultra",prompt,"  GPT-6 ultra · ~/work",hist].join("\r\n"));
 host.commanded(id);await run();await wait(650);
 expect(host.get(id)?.notices.map(n=>n.text)).toContain("Model changed to ultra");
});

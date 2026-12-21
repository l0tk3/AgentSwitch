// The auditor's cases from when drafts were let through (review #3910, #3916; user #3903): a first-run screen, Codex's
// `!` shell (one line or more) and a screen that changes after a poke's Esc get nothing typed (but that Esc). A draft is
// held back again (user #3972).
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, it, expect } from 'vitest';
import { TerminalHost, type Launcher } from '../src/terminals/host.js';
const launcher:Launcher = req => ({ file: process.execPath, args:[join(import.meta.dirname,'fixtures','fakeTerminalAgent.mjs')],env:{...(process.env as Record<string,string>), AGENTSWITCH_TERMINAL_ID:req.id},hooks:true });
let host:TerminalHost;
afterEach(()=>host.closeAll());
async function testScreen(screen:string, working=false, agent:'codex'|'claude-code'='claude-code'){
  host = new TerminalHost({launcher});
  const {id}=await host.spawn({harness:agent,cwd:tmpdir()});
  await expect.poll(()=>host.get(id)?.title).toBe('fake agent');
  const s=(host as any).sessions.get(id);
  if(working) await host.hook(id,s.hookToken,{event:'UserPromptSubmit',payload:{}});
  const draw=async(t:string)=>new Promise<void>(r=>s.term.write('\x1b[2J\x1b[H'+t,r));
  await draw(screen);
  const writes:string[]=[];
  s.proc.write=(t:string)=>writes.push(t);
  return {id,writes,draw};
}
const opts={stepMs:5,waitMs:20};
const setup='Paste code here if prompted\r\n❯ ';
it('idle setup with empty prompt blocks say',async()=>{
 const {id,writes}=await testScreen(setup);
 expect(await host.say(id,'room-text'),JSON.stringify(writes)).toBe(false);
});
it('existing setup prevents even Esc on poke',async()=>{
 const {id,writes}=await testScreen('Choose the text style that looks best with your terminal\r\n ❯ ✔ Auto (match terminal)\r\n   Dark mode',true);
 expect((await host.poke(id,'poke-text',opts)).given).toBe(false);
 expect(writes).toEqual([]);
});
it.each(['› 示例\r\n! ls','› 示例\r\n│ ! ls','› 示例\r\n!','› 示例\r\n! ls\r\n  › other\r\n────────\r\n   Shell mode'])('shell %s', async(screen)=>{
 const {id,writes}=await testScreen(screen,false,'codex');
 await host.say(id,'room-text');
 await host.poke(id,'poke-text',opts);
 expect(writes).toEqual([]);
});
it.each([setup,'› 示例\r\n! ls','Select login method\r\n❯ option','no input'])('changes after esc %s',async screen=>{
 const {id,writes,draw}=await testScreen('❯ ',true);
 const run=host.poke(id,'poke-text',opts);
 await draw(screen);
 expect((await run).given).toBe(false);
 expect(writes).toEqual(['\x1b']);
});
it.each(['❯ draft','› draft','» draft'])('holds drafts back %s',async screen=>{
 const {id,writes}=await testScreen(screen);
 expect(host.sayBlocked(id)).toBe('输入框里有字');
 expect(await host.say(id,'room-text')).toBe(false);
 expect(await host.poke(id,'poke-text',opts)).toEqual({given:false,why:'它的输入框里有没发出的字'});
 expect(writes).toEqual([]);
});

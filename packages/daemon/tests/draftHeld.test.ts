// The auditor's cases for a draft held back (review #3975, user #3972): one that comes after a poke's Esc (typed meanwhile
// or put back by the agent), a line of a box's input other than the mark's, and a `|` or `│` typed (review #3982).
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
it.each(['❯ newly typed','› recovered','» restored'])('poke draft appears after Esc: %s',async text=>{
 const {id,writes,draw}=await testScreen('❯ ',true);
 const run=host.poke(id,'poke-text',{stepMs:20, waitMs:400});
 expect(writes).toEqual(['\x1b']);
 await draw(text);
 const s=(host as any).sessions.get(id);
 await host.hook(id,s.hookToken,{event:'Stop',payload:{}});
 const result=await run;
 expect(writes).toEqual(['\x1b']);
 expect(result.given).toBe(false);
});
const rule='─'.repeat(36);
it.each([['› first','  ›'],['» first','  »'],['›','  next line'],['› |'],['› first','  more'],['›','  |'],['»','  │'],['› │']])('multiline or symbol draft %#',async (...lines)=>{
 const {id,writes}=await testScreen([rule,...lines,rule,'  GPT-6.3-Astra default · ~/work'].join('\r\n'),false,'codex');
 const reason=host.sayBlocked(id);
 await host.say(id,'room-text');
 await host.poke(id,'poke-text',opts);
 expect(writes).toEqual([]);
 expect(reason).toBe('输入框里有字');
});
it.each(['›','»','❯'])('empty %s',async screen=>{
 const {id,writes}=await testScreen([rule,screen,rule].join('\r\n'));
 expect(await host.say(id,'room-text')).toBe(true);
 expect(writes).toEqual(['room-text\r']);
});
// A dim placeholder in the input and the bar under the box are not typed (review #3982).
it.each(['›','»','❯'])('empty placeholder with footer %s',async mark=>{
 const {id,writes}=await testScreen([rule,mark+' \x1b[2mAsk Codex to do anything\x1b[0m',rule,'  GPT-6.3-Astra default · ~/work','  ? for shortcuts'].join('\r\n'),false,'codex');
 expect(await host.say(id,'room-text')).toBe(true);
 expect(writes).toEqual(['room-text\r']);
});

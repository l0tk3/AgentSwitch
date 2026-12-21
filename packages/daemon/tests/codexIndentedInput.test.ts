// The auditor's cases from a real Codex 0.177.3 (review #3929): in Shell mode, a pasted, indented line of `─` is not the
// rule over the input, and in the agent's input an indented `!` on a continued line is text typed, not Shell mode.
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
const rule='─'.repeat(36);
it.each([['! example','  ›'],['! example','  › other'],['! example','  › other','  ────────','  › next']])('Codex shell, no typing %#',async (...lines)=>{
 const {id,writes}=await testScreen([rule,...lines,rule,'  GPT-6.3-Astra default · ~/work','                         Shell mode'].join('\r\n'),false,'codex');
 await host.say(id,'room-text');
 await host.poke(id,'poke-text',opts);
 expect(writes).toEqual([]);
});
it.each([['› example','  ! example'],['› example','  ! example','  › other'],['» example','  text']])('normal Codex multiline draft %#',async (...lines)=>{
 const {id,writes}=await testScreen([rule,...lines,rule,'  GPT-6.3-Astra default · ~/work'].join('\r\n'),false,'codex');
 // Read as a draft, not Shell mode: held back as one (user #3972).
 expect(host.sayBlocked(id)).toBe('输入框里有字');
 await host.say(id,'room-text');
 expect(await host.poke(id,'poke-text',opts)).toEqual({given:false,why:'它的输入框里有没发出的字'});
 expect(writes).toEqual([]);
});

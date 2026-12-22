// Whether unsent text in a member's input holds a room's message is a setting (user #4150): on as before; off, the
// message is typed in after that text. Everything else on the screen that holds one still does.
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it } from "vitest";
import { TerminalHost, type Launcher } from "../src/terminals/host.js";

const launcher: Launcher = (req) => ({ file: process.execPath, args: [join(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs")], env: { ...(process.env as Record<string, string>), AGENTSWITCH_TERMINAL_ID: req.id }, hooks: true });
let host: TerminalHost;
afterEach(() => host.closeAll());
const opts = { stepMs: 5, waitMs: 20 };

async function on(screen: string, hold: () => boolean, working = false, agent: "codex" | "claude-code" | "agy" = "claude-code") {
  host = new TerminalHost({ launcher, holdForDraft: hold });
  const { id } = await host.spawn({ harness: agent, cwd: tmpdir() });
  await expect.poll(() => host.get(id)?.title).toBe("fake agent");
  const s = (host as any).sessions.get(id);
  if (working) await host.hook(id, s.hookToken, { event: "UserPromptSubmit", payload: {} });
  const draw = (t: string) => new Promise<void>((r) => s.term.write("\x1b[2J\x1b[H" + t, r));
  await draw(screen);
  const writes: string[] = [];
  s.proc.write = (t: string) => writes.push(t);
  return { id, s, writes, draw };
}

it.each(["❯ draft", "› draft", "» draft"])("off: a message is typed in after the text there, and nothing says it cannot be: %s", async (screen) => {
  const { id, writes } = await on(screen, () => false);
  expect(host.sayBlocked(id)).toBeNull();
  expect(await host.say(id, "room-text")).toBe(true);
  expect(await host.poke(id, "poke-text", opts)).toEqual({ given: true });
  expect(writes).toEqual(["room-text\r", "poke-text\r"]);
});

it("is asked at each look: turned off and on while the terminal runs", async () => {
  let hold = true;
  const { id, writes } = await on("❯ draft", () => hold);
  expect(host.sayBlocked(id)).toBe("输入框里有字");
  hold = false;
  expect(host.sayBlocked(id)).toBeNull();
  hold = true;
  expect(await host.say(id, "room-text")).toBe(false);
  expect(writes).toEqual([]);
});

it("off: text that comes after a poke's Esc does not hold it back either", async () => {
  const { id, s, writes, draw } = await on("❯ ", () => false, true);
  const run = host.poke(id, "poke-text", { stepMs: 20, waitMs: 400 });
  await draw("❯ newly typed");
  await host.hook(id, s.hookToken, { event: "Stop", payload: {} });
  expect(await run).toEqual({ given: true });
  expect(writes).toEqual(["\x1b", "poke-text\r"]);
});

it.each(["❯ /clear", "│ › /new", "› /compact now"])("off: a command there still holds it back, it would be run: %s", async (screen) => {
  const { id, writes } = await on(screen, () => false);
  expect(host.sayBlocked(id)).toBe("输入框里有命令");
  expect(await host.say(id, "room-text")).toBe(false);
  expect(await host.poke(id, "poke-text", opts)).toEqual({ given: false, why: "它的输入框里有没发出的命令" });
  expect(writes).toEqual([]);
});

it.each([["no input", "屏幕上没看到输入框"], ["› 示例\r\n! ls", "屏幕上没看到输入框"], ["Paste code here if prompted\r\n❯ abc", "正在做首次设置"]])("off: what else is on the screen still holds it back: %j", async (screen, why) => {
  const { id, writes } = await on(screen, () => false, false, screen.startsWith("Paste") ? "claude-code" : "codex");
  expect(host.sayBlocked(id)).toBe(why);
  expect(await host.say(id, "room-text")).toBe(false);
  expect((await host.poke(id, "poke-text", opts)).given).toBe(false);
  expect(writes).toEqual([]);
});

it("off: a question asked of the user still holds it back", async () => {
  const { id, s, writes } = await on("❯ draft", () => false);
  s.status = s.mainStatus = "waiting";
  expect(await host.say(id, "room-text")).toBe(false);
  expect((await host.poke(id, "poke-text", opts)).given).toBe(false);
  expect(writes).toEqual([]);
});

// The auditor's cases (review #4161): a command under an empty first line, an old command above the box, what comes
// back after the Esc, the setting turned on meanwhile, and a Claude at work with a draft, whose state is not touched.
it.each(["claude-code","agy","codex"] as const)("off: slash on first nonblank line in %s is still a command", async (agent)=>{
  const mark = agent==="agy" ? ">" : agent==="codex"?"›":"❯";
  const {id,writes}=await on("──────────\r\n"+mark+" \r\n  /clear\r\n──────────",()=>false,false,agent);
  const reason = host.sayBlocked(id);
  const said = await host.say(id,"room-text");
  const poked = await host.poke(id,"poke-text",opts);
  expect({reason,said,given:poked.given,writes}).toEqual({reason:"输入框里有命令",said:false,given:false,writes:[]});
});
it("off: an old dim Codex slash above a new ordinary draft",async()=>{
  const {id}=await on("\x1b[2m› /model\x1b[0m\r\n──────────\r\n» normal draft\r\n──────────",()=>false,false,"codex");
  expect(host.sayBlocked(id)).toBeNull();
  expect(await host.say(id,"room-text")).toBe(true);
});
it("off: a command returned by Esc is held",async()=>{
  const {id,s,writes,draw}=await on("❯ draft",()=>false,true);
  const p=host.poke(id,"poke-text",{stepMs:20,waitMs:400});
  await draw("❯ /clear");
  await host.hook(id,s.hookToken,{event:"Stop",payload:{}});
  expect((await p).given).toBe(false);
  expect(writes).toEqual(["\x1b"]);
});
it("off -> on: Esc does not use the previous setting",async()=>{
  let hold = false;
  const {id,s,writes,draw}=await on("❯ draft",()=>hold,true);
  const p=host.poke(id,"poke-text",{stepMs:20,waitMs:400});
  hold=true;
  await draw("❯ new draft");
  await host.hook(id,s.hookToken,{event:"Stop",payload:{}});
  expect((await p).given).toBe(false);
  expect(writes).toEqual(["\x1b"]);
});
it("off: wait for a real busy Claude even if the input has text",async()=>{
  const {id,s}=await on("✻ Pondering… (esc to interrupt)\r\n❯ my draft",()=>false,true);
  let now=s.statusSince+21000;
  (host as any).o.now=()=>now;
  expect(host.restingOnScreen(id)).toBe(false);
  now+=21000;
  expect(host.restingOnScreen(id)).toBe(false);
  expect(host.get(id)?.status).toBe("working");
});
it("off: a draft whose later line begins with a slash, or that has a mark in a later line, goes; a command with such a line does not", async () => {
  const rule = "─".repeat(36), box = (...lines: string[]) => [rule, ...lines, rule].join("\r\n");
  const { id, draw } = await on(box("› look at", "  /usr/bin"), () => false, false, "codex");
  expect(host.sayBlocked(id)).toBeNull();
  await draw(box("› first", "  › /quoted"));
  expect(host.sayBlocked(id)).toBeNull();
  await draw(box("› /clear", "  › more"));
  expect(host.sayBlocked(id)).toBe("输入框里有命令");
  // A rule in what the agent said before, not the box's: its words do not hide the command.
  await draw([rule, "an answer", "› /clear", rule].join("\r\n"));
  expect(host.sayBlocked(id)).toBe("输入框里有命令");
});

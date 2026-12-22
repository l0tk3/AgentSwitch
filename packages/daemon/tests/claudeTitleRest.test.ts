/** A Claude Code turn stopped with Esc runs no hook: the terminal stayed "working" until the next message (user #4189, seen
 *  on 2.1.354). Its window's title says it: `◐`/`◑` while it works, `✳` at rest. */
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { TerminalHost, type Launcher } from "../src/terminals/host.js";

const FAKE = join(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs");
const closers: (() => void)[] = [];
afterEach(() => { for (const c of closers.splice(0)) c(); });
const launcher: Launcher = (req) => ({ file: process.execPath, args: [FAKE], env: { ...(process.env as Record<string, string>), AGENTSWITCH_TERMINAL_ID: req.id }, hooks: true });
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const until = async (get: () => boolean, ms = 8000) => { const end = Date.now() + ms; while (!get()) { if (Date.now() > end) throw new Error("timed out"); await sleep(10); } };

async function atWork() {
  const stopped: string[] = [];
  const host = new TerminalHost({ launcher, idleAfterMs: 10_000_000, titleRestMs: 150, turnOver: (id) => stopped.push(id) });
  closers.push(() => host.closeAll());
  const { id } = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
  await until(() => host.screenTail(id, 20).join("\n").includes("fake agent ready"));
  const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
  const hook = (event: string, payload: Record<string, unknown> = {}, signal?: AbortSignal) => host.hook(id, token, { event, payload: { session_id: "s-1", ...payload } }, signal);
  let titled = 0;
  const title = async (words: string) => { titled += 1; host.write(id, `title ${words}\r`); await until(() => host.screenTail(id, 40).join("\n").split("\n").filter((l) => l === "titled").length >= titled); };
  await hook("UserPromptSubmit");
  return { host, id, hook, title, stopped, status: () => host.get(id)!.status };
}

describe("a Claude Code turn stopped with Esc", () => {
  it("is over when its title goes from work to rest, with no result to tell of", async () => {
    const { host, id, title, status, stopped } = await atWork();
    await title("◐ Fix the login");
    await title("✳ Fix the login");
    await until(() => status() === "idle", 2000);
    expect(host.lastTurn(id)).toBeNull();
    // A room's message it was on is dealt with (lead #4450).
    expect(stopped).toEqual([id]);
  }, 20_000);

  it("goes on when the title does within the moment", async () => {
    const { title, status } = await atWork();
    await title("◐ Fix the login");
    await title("✳ Fix the login");
    await title("◑ Fix the login");
    await sleep(400);
    expect(status()).toBe("working");
  }, 20_000);

  it("is not taken from a title that never said it worked", async () => {
    const { title, status } = await atWork();
    await title("✳ Fix the login");
    await sleep(400);
    expect(status()).toBe("working");
  }, 20_000);

  it("is over after a permission was refused with Esc, and not while it is asked", async () => {
    const { hook, title, status } = await atWork();
    await title("◐ Fix the login");
    const gone = new AbortController();
    const asked = hook("PermissionRequest", { tool_name: "Bash", tool_input: { command: "touch a" } }, gone.signal);
    await until(() => status() === "waiting");
    await title("✳ Fix the login");
    await sleep(400);
    expect(status()).toBe("waiting");
    gone.abort();   // Claude Code ends the hook with the dialog
    await asked;
    await until(() => status() === "idle", 2000);
  }, 20_000);
});

/** Review #4237, #4238. */
describe("a title at rest belongs to the turn that showed it", () => {
  it("does not use the previous completed turn's idle title for a new prompt", async () => {
    const { title, hook, status } = await atWork();
    await title("◐ first");
    await title("✳ first");
    await hook("Stop", {last_assistant_message:"answer"});
    expect(status()).toBe("idle");
    await hook("UserPromptSubmit", {prompt:"another task"});
    expect(status()).toBe("working");
    await sleep(440);
    expect(status()).toBe("working");
  });
  it("does not use the cancelled turn's title for a tool in the next turn", async () => {
    const { title, hook, status } = await atWork();
    await title("◑ first"); await title("✳ first");
    await until(() => status() === "idle", 2000);
    await hook("UserPromptSubmit", {prompt:"second"});
    await hook("PreToolUse", {tool_name:"Read", tool_input:{file_path:"demo.txt"}, tool_use_id:"t1"});
    expect(status()).toBe("working");
    await sleep(440);
    expect(status()).toBe("working");
  });
  it("does not carry the spinner over to a new turn that has only a static title", async () => {
    const { title, hook, status } = await atWork();
    await title("◑ first"); await hook("Stop");
    await hook("UserPromptSubmit", {prompt:"second"});
    await title("✳ static title");
    await sleep(440);
    expect(status()).toBe("working");
  });
  it("does not let a pending rest timer swallow the next prompt arriving before it fires", async () => {
    const { title, hook, status } = await atWork();
    await title("◐ first");
    await title("✳ first");
    await hook("UserPromptSubmit", {prompt:"next"});
    await sleep(440);
    expect(status()).toBe("working");
  });
  it("keeps a new spinner that arrived before the prompt hook", async () => {
    const { title, hook, status } = await atWork();
    await hook("Stop");
    await title("◐ second");
    await hook("UserPromptSubmit", {prompt:"next"});
    await title("✳ second");
    await until(() => status() === "idle", 2000);
  });
});

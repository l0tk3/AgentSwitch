/** 戳一下 (user #236) looks at the agent's screen again after its Esc (review #3907): interrupted, it may have left its
 *  input (its `!` shell, a first-run screen), and then only the Esc is sent — never the words, never an Enter. A draft in
 *  its input holds a poke back, before any Esc (user #3972). */
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { TerminalHost, type Launcher, type TerminalEvent } from "../src/terminals/host.js";

const FAKE = join(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs");
const launcher: Launcher = (req) => ({ file: process.execPath, args: [FAKE], env: { ...(process.env as Record<string, string>), AGENTSWITCH_TERMINAL_ID: req.id }, hooks: true });
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const until = async (ok: () => boolean, ms = 5000) => { const end = Date.now() + ms; while (!ok()) { if (Date.now() > end) throw new Error("timed out"); await sleep(15); } };
const written = (events: readonly TerminalEvent[]) => events.filter((e) => e.type === "output").map((e) => e.data).join("");

describe("poke", () => {
  const hosts: TerminalHost[] = [];
  afterEach(() => { for (const h of hosts.splice(0)) h.closeAll(); });

  async function atWork(o: { titleRestMs?: number } = {}): Promise<{ host: TerminalHost; id: string; events: TerminalEvent[]; sent: string[] }> {
    const host = new TerminalHost({ launcher, ...o });
    hosts.push(host);
    const { id } = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    const events: TerminalEvent[] = [];
    host.subscribe(id, null, (e) => events.push(e));
    await until(() => host.get(id)!.title === "fake agent");
    host.write(id, "setup-done\r");
    await until(() => host.screen(id).rows.some((r) => r.includes("❯")));
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
    await host.hook(id, token, { event: "UserPromptSubmit", payload: {} });
    await until(() => host.get(id)!.status === "working");
    // What the host writes into the terminal, seen as the agent's input.
    const sent: string[] = [];
    const real = host.write.bind(host);
    (host as unknown as { write: (id: string, data: string) => void }).write = (tid, data) => { sent.push(data); real(tid, data); };
    return { host, id, events, sent };
  }

  it("sends only the Esc when its input is gone after it (review #3907)", async () => {
    const { host, id, events, sent } = await atWork();
    host.write(id, "noinput-in 80 shell-now\r");
    sent.length = 0;
    expect(await host.poke(id, "poke-words", { stepMs: 40, waitMs: 300 })).toEqual({ given: false, why: "屏幕上没看到它的输入框" });
    expect(sent.join("")).not.toContain("poke-words");
    expect(written(events)).not.toContain("poke-words");
  }, 15_000);

  it("is given as soon as Claude Code's title says it stopped, not after the whole wait (user #4189)", async () => {
    const { host, id, sent } = await atWork({ titleRestMs: 100 });
    host.write(id, "title ◐ Login\r");
    await until(() => host.get(id)!.title === "Login");
    sent.length = 0;
    const began = Date.now(), poked = host.poke(id, "poke-words", { stepMs: 40, waitMs: 6000 });
    // What Claude Code does on the Esc: no hook, its title at rest.
    host.write(id, "\r");   // the stand-in reads lines: the Esc alone on one
    host.write(id, "title ✳ Login\r");
    host.write(id, "suggest Ask anything\r");
    expect(await poked).toEqual({ given: true });
    expect(Date.now() - began).toBeLessThan(3000);
    expect(sent.at(-1)).toContain("poke-words");
  }, 15_000);

  it("is not given over a draft in its input, not even its Esc (user #3972)", async () => {
    const { host, id, sent } = await atWork();
    host.write(id, "typed a-draft\r");
    await until(() => host.screen(id).rows.some((r) => r.includes("a-draft")));
    sent.length = 0;
    expect(await host.poke(id, "poke-words", { stepMs: 40, waitMs: 300 })).toEqual({ given: false, why: "它的输入框里有没发出的字" });
    expect(sent.join("")).toBe("");
  }, 15_000);

  it("says there is no input when learning its commands has just been stopped and none is drawn (review #4272)", async () => {
    const host = new TerminalHost({ launcher });
    hosts.push(host);
    const { id } = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
    await until(() => host.get(id)!.title === "fake agent");
    Object.assign((host as unknown as { sessions: Map<string, object> }).sessions.get(id)!, { learning: true, learnCut: true });
    expect(await host.poke(id, "poke-words", { stepMs: 5, waitMs: 20 })).toEqual({ given: false, why: "屏幕上没看到它的输入框" });
  }, 15_000);

  it("sends Esc when working terminal temporarily hides its input box, then delivers once input returns (#6883)", async () => {
    const { host, id, sent } = await atWork();
    const s = (host as unknown as { sessions: Map<string, { term: { write: (d: string, cb: () => void) => void }; hookToken: string; ptyInput: { dirty: boolean; onTurnStarted: () => void; onTurnEnded: (ok: boolean) => void } }> }).sessions.get(id)!;
    // Simulate a busy tool run whose output scrolled/hid the input prompt
    await new Promise<void>((r) => s.term.write("\x1b[2J\x1b[HRunning long build...\r\nstep 1/4", r));
    sent.length = 0;
    const poked = host.poke(id, "poke-after-hidden", { stepMs: 20, waitMs: 400 });
    await sleep(30);
    // Input prompt returns once Esc interrupts the turn
    await new Promise<void>((r) => s.term.write("\x1b[2J\x1b[H❯ ", r));
    await host.hook(id, s.hookToken, { event: "Stop", payload: {} });
    expect(await poked).toEqual({ given: true });
    expect(sent.at(-1)).toContain("poke-after-hidden");
    // Successful poke clears pendingDraft/interruptedInTurn via onSystemSubmit so next clean turn clears dirty
    s.ptyInput.onTurnStarted();
    s.ptyInput.onTurnEnded(true);
    expect(s.ptyInput.dirty).toBe(false);
  }, 15_000);

  it("still refuses even Esc when working terminal is in ! shell mode (#6883)", async () => {
    const { host, id, sent } = await atWork();
    const s = (host as unknown as { sessions: Map<string, { term: { write: (d: string, cb: () => void) => void } }> }).sessions.get(id)!;
    await new Promise<void>((r) => s.term.write("\x1b[2J\x1b[H› example\r\n! ls", r));
    sent.length = 0;
    expect(await host.poke(id, "poke-words", { stepMs: 20, waitMs: 100 })).toEqual({ given: false, why: "屏幕上没看到它的输入框" });
    expect(sent).toEqual([]);
  }, 15_000);

  it("does not send follow-up Esc when screen becomes draft, /clear, ! shell, or setup after first Esc, but retries when still working with hidden input (#7053)", async () => {
    for (const [label, screen, expectEscCount] of [
      ["draft", "❯ user draft", 1],
      ["slash", "❯ /clear", 1],
      ["shell", "› example\r\n! ls", 1],
      ["setup", "Paste code here if prompted\r\n❯ ", 1],
      ["still-working-hidden", "Building target...\r\nstep 2/4", 2],
    ] as const) {
      let nowMs = 1_000_000;
      const host = new TerminalHost({ launcher, now: () => nowMs });
      hosts.push(host);
      const { id } = await host.spawn({ harness: "claude-code", cwd: tmpdir() });
      await until(() => host.get(id)!.title === "fake agent");
      const s = (host as unknown as { sessions: Map<string, { term: { write: (d: string, cb: () => void) => void }; proc: { write: (d: string) => void }; hookToken: string }> }).sessions.get(id)!;
      await new Promise<void>((r) => s.term.write("\x1b[2J\x1b[H❯ ", r));
      await host.hook(id, s.hookToken, { event: "UserPromptSubmit", payload: {} });
      await until(() => host.get(id)!.status === "working");
      const writes: string[] = [];
      s.proc.write = (d: string) => { writes.push(d); };
      const poked = host.poke(id, "poke-msg", { stepMs: 10, waitMs: 2500 });
      await new Promise<void>((r) => s.term.write(`\x1b[2J\x1b[H${screen}`, r));
      // Advance fake clock past 1500ms retry threshold and then past 2500ms timeout
      await sleep(25);
      nowMs += 1600;
      await sleep(30);
      nowMs += 1200;
      const res = await poked;
      expect(res.given, label).toBe(false);
      expect(writes.filter((w) => w === "\x1b").length, label).toBe(expectEscCount);
      expect(writes.join(""), label).not.toContain("poke-msg");
    }
  }, 15_000);
});

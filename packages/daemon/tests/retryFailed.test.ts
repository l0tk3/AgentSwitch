// The user's Retry of a failed turn (review #4301) types a word and Enter: only if the failure the screen showed is
// still the last thing that happened there, and never over a draft, a command, a list or a screen with no input.
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it } from "vitest";
import { TerminalHost, type Launcher } from "../src/terminals/host.js";

const launcher: Launcher = (req) => ({ file: process.execPath, args: [join(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs")], env: { ...(process.env as Record<string, string>), FAKE_HARNESS: req.harness, FAKE_HOOK_URL: "" }, hooks: false });
let host: TerminalHost;
afterEach(() => host.closeAll());

async function failedOn(screen: string, o: { hold?: boolean; harness?: "claude-code" | "pi" } = {}) {
  let now = 1_000_000;
  host = new TerminalHost({ launcher, holdForDraft: () => o.hold ?? true, now: () => now });
  const { id } = await host.spawn({ harness: o.harness ?? "claude-code", cwd: tmpdir() });
  await expect.poll(() => host.get(id)?.title).toBe("fake agent");
  const s = (host as any).sessions.get(id);
  s.agentSessionId = "s1";
  s.mainStatus = s.status = "idle";
  s.lastTurn = { at: 500, ok: false, line: "API Error" };
  await new Promise<void>((r) => s.term.write("\x1b[2J\x1b[H" + screen, r));
  const writes: string[] = [];
  s.proc.write = (t: string) => writes.push(t);
  return { id, s, writes, pass: (ms: number) => { now += ms; }, retry: (session: string | null = "s1", failedAt = 500) => host.retryFailed(id, { session, failedAt }) };
}

it("types the word once into an empty input; a second press for the same failure types nothing", async () => {
  const { retry, writes, pass } = await failedOn("❯ ");
  expect(await retry()).toBeNull();
  expect(writes).toEqual(["continue\r"]);
  expect(await retry()).toMatchObject({ code: "changed" });
  expect(writes).toHaveLength(1);
  // It never began: it can be tried again.
  pass(11_000);
  expect(await retry()).toBeNull();
  expect(writes).toHaveLength(2);
});

it.each([
  ["a draft", "❯ my words", true, "输入框里有字"],
  ["a draft, the rooms' setting off", "❯ my words", false, "输入框里有字"],
  ["a command", "❯ /clear", false, "输入框里有命令"],
  ["no input", "$ ls", true, "屏幕上没看到输入框"],
  ["a list", "Pick one\r\n❯ 1. Yes\r\n  2. No\r\n\r\nEnter to confirm · Esc to cancel", true, "屏幕上有选项列表"],
])("types nothing over %s", async (_what, screen, hold, why) => {
  const { retry, writes } = await failedOn(screen, { hold });
  expect(await retry()).toEqual({ code: "blocked", why });
  expect(writes).toEqual([]);
});

it("types nothing for another session, another failure, a turn that went well since, or one at work", async () => {
  const { retry, writes, s } = await failedOn("❯ ");
  expect(await retry("s2")).toMatchObject({ code: "changed" });
  expect(await retry(null)).toMatchObject({ code: "changed" });
  expect(await retry("s1", 499)).toMatchObject({ code: "changed" });
  s.lastTurn = { at: 500, ok: true, line: "" };
  expect(await retry()).toMatchObject({ code: "changed" });
  s.lastTurn = { at: 500, ok: false, line: "API Error" };
  s.mainStatus = "working";
  expect(await retry()).toEqual({ code: "blocked", why: "正在工作" });
  expect(writes).toEqual([]);
});

it("an agent whose input cannot be read is not typed into", async () => {
  const { retry, writes } = await failedOn("words", { harness: "pi" });
  expect(await retry()).toMatchObject({ code: "blocked" });
  expect(writes).toEqual([]);
});

it("goes through the agent's own server where it has one; looked at again when that fails", async () => {
  const { retry, writes, s } = await failedOn("❯ ");
  const said: string[] = [];
  s.companion = { say: async (t: string) => { said.push(t); return true; }, stop() {} };
  expect(await retry()).toBeNull();
  expect(said).toEqual(["continue"]);
  expect(writes).toEqual([]);
  s.retried = null;
  s.companion = { say: async () => { s.mainStatus = "working"; return false; }, stop() {} };
  expect(await retry()).toEqual({ code: "blocked", why: "正在工作" });
  expect(writes).toEqual([]);
});

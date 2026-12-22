// The user's Retry of a failed turn (review #4301) types a word and Enter: only if the failure the screen showed is
// still the last thing that happened there, and never over a draft, a command, a list or a screen with no input.
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it } from "vitest";
import { TerminalHost, type Launcher } from "../src/terminals/host.js";
import { OpenCodeCompanion } from "../src/terminals/opencodeTerminal.js";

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
  s.lastTurn = { at: 500, ok: false, line: "API Error", session: "s1", turn: s.turnSeq };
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
  s.lastTurn = { at: 500, ok: false, line: "API Error", session: "s1", turn: s.turnSeq };
  s.mainStatus = "working";
  expect(await retry()).toEqual({ code: "blocked", why: "正在工作" });
  expect(writes).toEqual([]);
});

it("an agent whose input cannot be read is not typed into", async () => {
  const { retry, writes } = await failedOn("words", { harness: "pi" });
  expect(await retry()).toMatchObject({ code: "blocked" });
  expect(writes).toEqual([]);
});

it("goes through the agent's own server where it has one, to that session; not typed in when that fails", async () => {
  const { retry, writes, s } = await failedOn("❯ ");
  const said: unknown[] = [];
  let takes = true;
  s.companion = { sayTo: async (...a: unknown[]) => { said.push(a); return takes ? "given" : "refused"; }, stop() {} };
  expect(await retry()).toBeNull();
  expect(said).toEqual([["continue", "s1"]]);
  s.retried = null;
  takes = false;
  expect(await retry()).toMatchObject({ code: "blocked" });
  expect(writes).toEqual([]);
});

it("two presses at once: one is given", async () => {
  const { retry, writes, s } = await failedOn("❯ ");
  expect((await Promise.all([retry(), retry()])).filter((r) => r === null)).toHaveLength(1);
  expect(writes).toHaveLength(1);
  s.retried = null;
  let said = 0;
  s.companion = { sayTo: async () => { said += 1; return "given"; }, stop() {} };
  expect((await Promise.all([retry(), retry()])).filter((r) => r === null)).toHaveLength(1);
  expect(said).toBe(1);
});

it("an ACP driver from before the question never answers: not known, nothing typed as a message; a turn begun meanwhile may be the user's own (review #4338)", async () => {
  const { retry, writes, s } = await failedOn("");
  s.acp = true;
  expect(await retry()).toMatchObject({ code: "unknown" });
  expect(writes).toHaveLength(1);
  expect(writes[0]).toMatch(/^\x1b\]7502;.*\x07$/);
  s.retried = null;
  const again = retry();
  s.turnSeq += 1;
  expect(await again).toMatchObject({ code: "unknown" });
}, 15_000);

it("a failure is of the session and the turn it happened in: not another session's, not after a turn stopped since (review #4318)", async () => {
  const { s, id, writes, pass } = await failedOn("❯ ");
  s.agentSessionId = null;
  const hook = (event: string, payload: Record<string, unknown>) => host.hook(id, s.hookToken, { event, payload });
  const fail = async () => {
    await hook("UserPromptSubmit", { session_id: "s1", prompt: "first" });
    pass(200);
    await hook("StopFailure", { session_id: "s1", last_assistant_message: "API Error: 400 invalid request" });
    expect(host.lastTurn(id)).toMatchObject({ ok: false, session: "s1" });
    return host.lastTurn(id)!.at;
  };
  const first = await fail();
  await hook("UserPromptSubmit", { session_id: "s1", prompt: "another" });
  pass(11_000);
  await hook("StopCancelled", { session_id: "s1" });
  expect(await host.retryFailed(id, { session: "s1", failedAt: first })).toMatchObject({ code: "changed" });
  const second = await fail();
  await hook("SessionStart", { session_id: "s2", source: "resume" });
  for (const session of ["s1", "s2"]) expect(await host.retryFailed(id, { session, failedAt: second })).toMatchObject({ code: "changed" });
  expect(writes).toEqual([]);
  await hook("SessionStart", { session_id: "s1", source: "resume" });
  const third = await fail();
  expect(await host.retryFailed(id, { session: "s1", failedAt: third })).toBeNull();
  expect(writes).toEqual(["continue\r"]);
});

it("OpenCode: to the session its screen is on, not the one it was started with; none known, or a lost answer, is not sent elsewhere or again", async () => {
  const { retry, s, writes, pass } = await failedOn("❯ ");
  const posts: string[] = [];
  let lost = false;
  const companion = (args: string[], active: string | null) => {
    const c = new OpenCodeCompanion({ args, cwd: tmpdir() } as any) as any;
    c.server = {}; c.lastActive = active;
    c.call = async (m: string, path: string) => { if (m === "POST") { posts.push(path.split("?")[0]!); if (lost) throw new Error("reply lost"); } return { data: [{ id: "other", time: { created: Date.now() } }] }; };
    s.companion = c;
    s.retried = null;
  };
  try {
    companion(["--session", "pinned-old"], "s1");
    expect(await retry()).toBeNull();
    expect(posts).toEqual(["/api/session/s1/prompt"]);
    companion(["--session", "s1"], "other");
    expect(await retry()).toMatchObject({ code: "blocked" });
    companion([], null);
    expect(await retry()).toMatchObject({ code: "blocked" });
    s.agentSessionId = null; s.retried = null; s.lastTurn = { ...s.lastTurn, session: null };
    expect(await retry(null)).toMatchObject({ code: "blocked" });
    expect(posts).toHaveLength(1);
    s.agentSessionId = "s1"; s.lastTurn = { ...s.lastTurn, session: "s1" };
    companion([], "s1"); lost = true;
    expect(await retry()).toMatchObject({ code: "unknown" });
    expect(await retry()).toMatchObject({ code: "changed" });
    expect(posts).toHaveLength(2);
    // Still on its way after the ten seconds: not sent again.
    let release!: () => void;
    let calls = 0;
    s.retried = null;
    s.companion = { sayTo: () => { calls += 1; return new Promise<string>((r) => { release = () => r("given"); }); }, stop() {} };
    const one = retry(); pass(10_001);
    expect(await retry()).toMatchObject({ code: "changed" });
    release(); expect(await one).toBeNull();
    expect(calls).toBe(1);
  } finally { s.companion = null; }
  expect(writes).toEqual([]);
});

it("OpenCode: a failure its server says of another session is that session's, not the one on the screen (review #4327)", async () => {
  const { s, id, writes } = await failedOn("❯ ");
  s.lastTurn = null;
  let link: any;
  const posts: string[] = [];
  s.companion = { attach: (l: unknown) => { link = l; }, sayTo: async (_t: string, to: string) => { posts.push(to); return "given"; }, stop() {} };
  (host as any).wire(s, s.proc);
  link.failed("400 invalid request", "s2");
  const end = host.lastTurn(id)!;
  expect(end).toMatchObject({ ok: false, session: "s2" });
  for (const session of ["s1", "s2"]) expect(await host.retryFailed(id, { session, failedAt: end.at })).toMatchObject({ code: "changed" });
  link.failed("400 invalid request", "s1");
  expect(await host.retryFailed(id, { session: "s1", failedAt: host.lastTurn(id)!.at })).toBeNull();
  expect(posts).toEqual(["s1"]);
  expect(writes).toEqual([]);
  s.companion = null;
});

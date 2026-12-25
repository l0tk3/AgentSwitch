/** Tests for `#5730`: unified CLI screen detection (`screenDetect.ts`), 1-bit privacy-preserving PTY input tracking
 *  (`ptyInput.ts`), and Antigravity CLI native `Stop` hook (`ensureAgyHooks`, `hookClient.ts agy-stop`, `AgyStop`). */

import { execFileSync, spawn } from "node:child_process";
import { chmodSync, existsSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { Terminal } from "@xterm/headless";
import { afterEach, describe, expect, it } from "vitest";
import { seatLive } from "../src/api/rooms.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { RoomStore } from "../src/rooms/store.js";
import {
  AGY_HOOK_COMMAND,
  AGY_HOOK_NAME,
  AGY_HOOK_NODE,
  AGY_HOOK_SCRIPT,
  AGY_STATUS_EVENT,
  AGY_STOP_EVENT,
  agyHookEntry,
  ensureAgyHooks,
} from "../src/terminals/agy.js";
import { SAY_BLOCK_REASONS, TerminalHost, type Launcher } from "../src/terminals/host.js";
import { agentLauncher, HOOK_SCRIPT } from "../src/terminals/launch.js";
import { PtyInputTracker } from "../src/terminals/ptyInput.js";
import {
  agyInputState,
  agyRatingOnScreen,
  asideOnScreen,
  choicesOnScreen,
  claudeBgRunningId,
  codexCompactingOnScreen,
  commandRows,
  compactingOnScreen,
  inputEmpty,
  inputState,
  isAgentCommand,
  modeOnScreen,
  mutedRgb,
  printedSince,
  readHarnessInput,
  readInput,
  screenAllRows,
  screenRows,
  setupOnScreen,
  suggestionOnScreen,
  workingOnScreen,
} from "../src/terminals/screenDetect.js";

const FAKE = resolve(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs");
const closers: (() => void)[] = [];
afterEach(() => { for (const c of closers.splice(0)) c(); });

const tmp = (name: string): string => {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), `agentswitch-5730-${name}-`)));
  closers.push(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
};

const fakeLauncher = (): Launcher => (req) => ({
  file: process.execPath,
  args: [FAKE],
  env: { ...(process.env as Record<string, string>), AGENTSWITCH_TERMINAL_ID: req.id },
  hooks: true,
});

const row = (text: string, dimFrom = Infinity) => ({ text, dim: [...text].map((_, i) => i >= dimFrom) });

async function until<T>(get: () => T | undefined | null | false, ms = 5000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = get();
    if (v) return v;
    if (Date.now() > end) throw new Error("timed out");
    await new Promise((r) => setTimeout(r, 15));
  }
}

describe("screenDetect unified CLI screen detection module", () => {
  it("dispatches input-box inspection by harness and exports every screen detector", async () => {
    // Generic harnesses (`claude-code`, `codex`)
    expect(readHarnessInput("codex", [row("──────────"), row("› "), row("──────────")])).toEqual({ state: "empty", first: null });
    expect(readHarnessInput("codex", [row("──────────"), row("› /model"), row("──────────")])).toEqual({ state: "draft", first: "/" });
    expect(readHarnessInput("codex", [row("› hi"), row("! ls")])).toEqual({ state: "missing", first: null });

    // Antigravity (`>`)
    expect(readHarnessInput("agy", [row("────"), row("> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)", 2), row("──────────── 8% ctx ──")])).toEqual({ state: "empty", first: null });
    expect(readHarnessInput("agy", [row("────"), row("> /effort high"), row("────")])).toEqual({ state: "draft", first: "/" });
    expect(readHarnessInput("agy", [row("────"), row("! ls"), row("────")])).toEqual({ state: "missing", first: null });

    // Direct screen buffer & detector exports
    const term = new Terminal({ cols: 60, rows: 6, allowProposedApi: true });
    await new Promise<void>((done) => term.write("──────────\r\n❯ \x1b[2madd tests\x1b[0m\r\n──────────", done));
    const rows = screenRows(term, 6);
    const all = screenAllRows(term);
    term.dispose();
    expect(inputState(rows)).toBe("empty");
    expect(inputEmpty(rows)).toBe(true);
    expect(readInput(all)).toEqual({ state: "empty", first: null });
    expect(suggestionOnScreen(rows)).toBe("add tests");
    expect(mutedRgb(90, 114, 160)).toBe(true);
    expect(mutedRgb(232, 234, 237)).toBe(false);
    expect(modeOnScreen(["  ⏸ plan mode on"])).toBe("plan");
    expect(compactingOnScreen(["✻ Compacting conversation…"])).toBe(true);
    expect(codexCompactingOnScreen(["• Compacting context (4s)"])).toBe(true);
    expect(commandRows(["  /model   pick a model"])).toEqual([{ name: "model", description: "pick a model" }]);
    expect(isAgentCommand("/model")).toBe(true);
    expect(printedSince(["a"], ["a", "Model set", "❯ "])).toBe("Model set");
    expect(asideOnScreen(["▔".repeat(12), "  /btw ok?", "", "    yes", "Esc to close"])?.answer).toBe("yes");
    expect(workingOnScreen(["✻ Pondering… (5s · ↓ 1.2k tokens)"])).toEqual({ tokens: 1200, way: "down" });
    expect(claudeBgRunningId("running in the background (abcdef12). Run claude attach abcdef12 or claude stop abcdef12 --fork-session")).toBe("abcdef12");
    expect(agyInputState([row("────"), row("> "), row("────")])).toBe("empty");
    expect(agyRatingOnScreen(["How's the CLI experience so far? Help us improve:", "[1] Good  [2] Fine  [3] Bad  [0] Skip"])).toBe(true);
    expect(setupOnScreen(["Paste code here if prompted"], "claude-code")).toBeTruthy();
    expect(choicesOnScreen(["Pick", "❯ 1. Yes", "  2. No", "", "Enter to confirm"], 80, "claude-code")?.options).toHaveLength(2);
  });
});

describe("PtyInputTracker 1-bit dirty tracking and privacy invariants", () => {
  it("never retains non-slash typing, file paths, or slash-command arguments in memory", () => {
    const t = new PtyInputTracker();
    expect(t.dirty).toBe(true);

    // Ordinary secret / password typing
    t.onUserRaw("my-super-secret-password-999");
    expect(JSON.stringify(t)).not.toContain("secret");
    expect(JSON.stringify(t)).not.toContain("password");
    expect(t.onUserRaw("\r").submits).toEqual([false]);

    // File path starting with `/` -> discarded at the second `/`
    t.onUserRaw("/Users/alice/vault/private-key.pem");
    expect(JSON.stringify(t)).not.toContain("alice");
    expect(JSON.stringify(t)).not.toContain("private");
    expect(t.onUserRaw("\r").submits).toEqual([false]);

    // Slash command with secret argument -> only `/login` token checked, argument never stored
    t.onUserRaw("  /login sk-live-secret-token-12345");
    const serialized = JSON.stringify(t);
    expect(serialized).not.toContain("sk-live");
    expect(serialized).not.toContain("secret");
    expect(serialized).not.toContain("12345");
    expect(t.onUserRaw("\r").submits).toEqual([true]);
    expect(JSON.stringify(t)).not.toContain("login");
  });

  it("ignores focus and mouse reports, handles bracketed paste newlines, and tracks slash backspaces", () => {
    const t = new PtyInputTracker();
    t.onScreenEmpty();
    expect(t.dirty).toBe(false);

    // Focus & mouse reports leave `dirty === false` and `typing === false`
    expect(t.onUserRaw("\x1b[I\x1b[O\x1b[<0;10;5M\x1b[<64;10;5m\x1b[M !#")).toEqual({ typing: false, submits: [] });
    expect(t.dirty).toBe(false);

    // Viewport-only named keys leave `dirty === false`
    expect(t.onUserKeys(["wheel-up", "wheel-down", "pgup", "pgdn", "ctrl-l", "click:1:2"])).toEqual({ typing: false, submitted: false });
    expect(t.dirty).toBe(false);

    // Split bracketed paste with newlines does NOT submit and marks dirty
    expect(t.onUserRaw("\x1b[200~line1\n")).toEqual({ typing: true, submits: [] });
    expect(t.dirty).toBe(true);
    expect(t.onUserRaw("line2\rline3\x1b[201~")).toEqual({ typing: true, submits: [] });
    expect(t.onUserRaw("\r")).toEqual({ typing: true, submits: [false] });

    // Slash command backspaced back to non-slash, plus multi-Enter chunk & Kitty Enter
    expect(t.onUserRaw("/model\x7f\x7f\x7f\x7f\x7f\x7fhello\r")).toEqual({ typing: true, submits: [false] });
    expect(t.onUserRaw("/model\rgo on\r")).toEqual({ typing: true, submits: [true, false] });
    expect(t.onUserRaw("/effort\x1b[13u")).toEqual({ typing: true, submits: [true] });
    expect(t.onUserRaw("/effort\x1b[13;2u")).toEqual({ typing: true, submits: [] });
  });

  it("clears dirty only on untouched clean turn end or empty screen; preserves draft across hook turns and interrupts", () => {
    const t = new PtyInputTracker();
    expect(t.dirty).toBe(true);

    // Clean daemon-submitted turn clears dirty
    t.onSystemSubmit();
    t.onTurnStarted();
    expect(t.dirty).toBe(true);
    t.onTurnEnded(true);
    expect(t.dirty).toBe(false);

    // Failed turn conservatively marks dirty
    t.onTurnStarted();
    t.onTurnEnded(false);
    expect(t.dirty).toBe(true);

    // Clear via screen empty, then user types while idle -> hook/background turn does NOT clear pending draft!
    t.onScreenEmpty();
    expect(t.dirty).toBe(false);
    t.onUserRaw("half a thought");
    expect(t.dirty).toBe(true);
    t.onTurnStarted();
    t.onTurnEnded(true);
    expect(t.dirty).toBe(true);

    // User presses Enter and clean turn runs -> clears dirty
    t.onUserRaw("\r");
    t.onTurnStarted();
    t.onTurnEnded(true);
    expect(t.dirty).toBe(false);

    // User types during a working turn -> turn end keeps dirty
    t.onTurnStarted();
    t.onUserKeys(["up"]);
    t.onTurnEnded(true);
    expect(t.dirty).toBe(true);

    // Interrupt during a working turn -> turn end keeps dirty (CLI may restore interrupted prompt)
    t.onScreenEmpty();
    t.onTurnStarted();
    t.onInterrupt();
    t.onTurnEnded(true);
    expect(t.dirty).toBe(true);
  });
});

describe("TerminalHost 1-bit PTY dirty safety boundaries", () => {
  it("bypasses false screen draft artifacts when untouched, while keeping choices/setup/rating/shell blocks enforced", async () => {
    const host = new TerminalHost({ launcher: fakeLauncher() });
    closers.push(() => host.closeAll());
    const { id } = await host.spawn({ harness: "agy", cwd: tmpdir(), mode: "auto" });
    await until(() => host.get(id)?.title === "fake agent");
    const s = (host as unknown as { sessions: Map<string, any> }).sessions.get(id)!;
    const draw = (text: string) => new Promise<void>((r) => s.term.write(`\x1b[2J\x1b[H${text}`, r));
    const writes: string[] = [];
    s.proc.write = (data: string) => writes.push(data);

    // Clean turn finishes untouched -> dirty becomes false
    await draw("────\r\n> \r\n────");
    expect(await host.say(id, "first")).toBe(true);
    await host.hook(id, s.hookToken, { event: AGY_STATUS_EVENT, payload: { at: 1, agent_state: "working", session_id: "s1" } });
    await host.hook(id, s.hookToken, { event: AGY_STATUS_EVENT, payload: { at: 2, agent_state: "idle", session_id: "s1" } });

    // Unrecognized future CLI hint/theme text that screen scraping reads as `draft`: untouched -> NOT falsely blocked!
    await draw("────\r\n> Brand-new agy 2.0 custom hint\r\n────");
    expect(host.sayBlocked(id)).toBeNull();
    expect(await host.say(id, "second")).toBe(true);
    expect(writes.at(-1)).toContain("second");

    // Safety boundaries ALWAYS remain enforced even when untouched (`dirty === false`):
    await draw("────\r\n! ls\r\n────");
    expect(host.sayBlocked(id)).toBe(SAY_BLOCK_REASONS.noInput);

    await draw("How's the CLI experience so far? Help us improve:\r\n[1] Good  [2] Fine  [3] Bad  [0] Skip");
    expect(host.sayBlocked(id)).toBe(SAY_BLOCK_REASONS.agyRating);

    await draw("Terms of Service & Data Use\r\n[Done]");
    expect(host.sayBlocked(id)).toBe(SAY_BLOCK_REASONS.setup);

    await draw("Do you trust the contents of this project?\r\n> Yes, I trust this folder\r\n  No, exit\r\n\r\n  ↑/↓ Navigate · enter Confirm");
    expect(host.sayBlocked(id)).toBe(SAY_BLOCK_REASONS.choices);

    // User actually types a draft -> dirty flips true -> screen draft immediately blocks again!
    await draw("────\r\n> real user draft\r\n────");
    host.byPerson(id, { data: "real user draft" });
    expect(host.sayBlocked(id)).toBe(SAY_BLOCK_REASONS.draft);
    expect(await host.say(id, "blocked")).toBe(false);

    // User attaches a file (`draft: true`) or presses Up (`keys: ["up"]`) -> stays dirty; empty prompt clears it
    await draw("────\r\n> \r\n────");
    expect(host.sayBlocked(id)).toBeNull();
    host.byPerson(id, { draft: true });
    await draw("────\r\n> /tmp/img.png\r\n────");
    expect(host.sayBlocked(id)).toBe(SAY_BLOCK_REASONS.draft);

    // TerminalInfo never exposes any internal PTY dirty/input metadata
    const info = host.get(id) as Record<string, unknown>;
    expect("dirty" in info).toBe(false);
    expect("ptyInput" in info).toBe(false);
    expect("userTouchedInput" in info).toBe(false);
    expect("typedLine" in info).toBe(false);
  });
});

describe("Antigravity CLI native Stop hook", () => {
  it("writes hooks.json idempotently, preserves user hooks/enabled:false, skips invalid JSON & opt-out, and is a fast {} no-op outside AgentSwitch", () => {
    const gem = tmp("hooks");
    const file = join(gem, "config", "hooks.json");

    // Opt-out and missing geminiDir do nothing
    expect(ensureAgyHooks(gem, 10, { AGENTSWITCH_AGY_HOOKS: "0" })).toBe(false);
    expect(existsSync(file)).toBe(false);
    expect(ensureAgyHooks(join(gem, "missing"), 10)).toBe(false);

    // First write creates hooks.json with exact flat `Stop` schema
    expect(ensureAgyHooks(gem, 10)).toBe(true);
    expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ [AGY_HOOK_NAME]: agyHookEntry(10) });
    expect(statSync(file).mode & 0o777).toBe(0o600);

    // Preserves other user hooks and file mode, and is idempotent
    writeFileSync(file, JSON.stringify({ "my-linter": { PostToolUse: [{ matcher: "run_command", hooks: [{ type: "command", command: "./lint.sh" }] }] } }, null, 2));
    chmodSync(file, 0o640);
    expect(ensureAgyHooks(gem, 10)).toBe(true);
    const merged = JSON.parse(readFileSync(file, "utf8")) as Record<string, unknown>;
    expect(merged["my-linter"]).toBeTruthy();
    expect(merged[AGY_HOOK_NAME]).toEqual(agyHookEntry(10));
    expect(statSync(file).mode & 0o777).toBe(0o640);
    const mtime = statSync(file).mtimeMs;
    expect(ensureAgyHooks(gem, 10)).toBe(true);
    expect(statSync(file).mtimeMs).toBe(mtime);

    // User-disabled `enabled: false` stays disabled and returns false
    writeFileSync(file, JSON.stringify({ [AGY_HOOK_NAME]: { enabled: false, ...agyHookEntry(10) } }));
    expect(ensureAgyHooks(gem, 10)).toBe(false);
    expect((JSON.parse(readFileSync(file, "utf8")) as Record<string, { enabled?: boolean }>)[AGY_HOOK_NAME]?.enabled).toBe(false);

    // Unparseable JSON is left untouched
    writeFileSync(file, "{ bad json");
    expect(ensureAgyHooks(gem, 10)).toBe(false);
    expect(readFileSync(file, "utf8")).toBe("{ bad json");

    // Outside AgentSwitch terminals, AGY_HOOK_COMMAND drains stdin and prints valid `{}` without running Node
    const out = execFileSync("/bin/sh", ["-c", AGY_HOOK_COMMAND], {
      input: JSON.stringify({ conversationId: "c1", terminationReason: "NO_TOOL_CALL" }),
      env: { PATH: "/usr/bin:/bin" },
      encoding: "utf8",
    });
    expect(out).toBe("{}");
  });

  it("wires AGY_HOOK_NODE/SCRIPT in agentLauncher for native agy only and strips inherited values (#5735)", () => {
    const stateDir = tmp("launch");
    const inherited = { PATH: "/usr/bin", HOME: "/nowhere", [AGY_HOOK_NODE]: "/stale/node", [AGY_HOOK_SCRIPT]: "/stale/hook.js" };
    let hookCalls = 0;
    const launch = agentLauncher({
      binaries: { agy: "/bin/agy", grok: "/bin/grok", "claude-code": "/bin/claude" },
      hookUrl: () => "http://127.0.0.1:4711",
      stateDir,
      node: "/n/node",
      hookScript: "/h/hook.js",
      env: inherited,
      agyHooks: () => { hookCalls += 1; return true; },
    });
    const native = launch({ id: "a1", harness: "agy", cwd: "/tmp", mode: "auto", hookToken: "tok" });
    expect(hookCalls).toBe(1);
    expect(native.env[AGY_HOOK_NODE]).toBe("/n/node");
    expect(native.env[AGY_HOOK_SCRIPT]).toBe("/h/hook.js");

    // Disabled agyHooks (opt-out / enabled:false) and non-hook harnesses strip inherited hook runner vars
    const disabledLaunch = agentLauncher({
      binaries: { agy: "/bin/agy", grok: "/bin/grok", "claude-code": "/bin/claude" },
      hookUrl: () => "http://127.0.0.1:4711",
      stateDir,
      node: "/n/node",
      hookScript: "/h/hook.js",
      env: inherited,
      agyHooks: () => false,
      grokHooks: () => false,
    });
    for (const harness of ["agy", "grok", "claude-code"] as const) {
      const plan = disabledLaunch({ id: `d-${harness}`, harness, cwd: "/tmp", mode: "auto", hookToken: "tok" });
      expect(plan.env[AGY_HOOK_NODE]).toBeUndefined();
      expect(plan.env[AGY_HOOK_SCRIPT]).toBeUndefined();
    }

    // ACP launch skips agyHooks and strips inherited hook runner vars
    const acpLaunch = agentLauncher({
      binaries: { agy: "/bin/agy" },
      hookUrl: () => "http://127.0.0.1:4711",
      stateDir,
      node: "/n/node",
      hookScript: "/h/hook.js",
      env: inherited,
      acp: (h) => (h === "agy" ? ["/bin/agy", "acp"] : null),
      agyHooks: () => { hookCalls += 1; return true; },
    });
    const overAcp = acpLaunch({ id: "a2", harness: "agy", cwd: "/tmp", mode: "auto", hookToken: "tok" });
    expect(hookCalls).toBe(1);
    expect(overAcp.env[AGY_HOOK_NODE]).toBeUndefined();
    expect(overAcp.env[AGY_HOOK_SCRIPT]).toBeUndefined();
  });

  it("hookClient agy-stop outputs strict protojson and fails open with {} outside AgentSwitch or on daemon error", async () => {
    const got: { event?: string; payload?: Record<string, unknown> }[] = [];
    let replyBody: Record<string, unknown> = { output: { decision: "continue", reason: "[Room Dev · #9] hello", extraIgnored: true } };
    let replyStatus = 200;
    const server = createServer((req, res) => {
      const parts: Buffer[] = [];
      req.on("data", (c: Buffer) => parts.push(c));
      req.on("end", () => {
        got.push(JSON.parse(Buffer.concat(parts).toString("utf8")) as never);
        res.statusCode = replyStatus;
        res.setHeader("content-type", "application/json");
        res.end(JSON.stringify(replyBody));
      });
    });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
    closers.push(() => server.close());
    const port = (server.address() as AddressInfo).port;

    const run = (stdin: Record<string, unknown>, env: Record<string, string>) => new Promise<string>((done, fail) => {
      const child = spawn(process.execPath, [HOOK_SCRIPT, "agy-stop"], { env: { PATH: process.env.PATH ?? "", ...env }, stdio: ["pipe", "pipe", "inherit"] });
      let out = "";
      child.stdout.on("data", (c: Buffer) => { out += c.toString("utf8"); });
      child.on("error", fail);
      child.on("close", () => done(out));
      child.stdin.end(JSON.stringify(stdin));
    });

    const authEnv = { AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${port}`, AGENTSWITCH_TERMINAL_ID: "t1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok" };
    const stdinPayload = {
      conversationId: "conv-1",
      cwd: "/work/repo",
      executionNum: 0,
      terminationReason: "NO_TOOL_CALL",
      error: "",
      fullyIdle: true,
      continuationActive: false,
      finalModelOutput: "All done!",
      email: "private@example.com",
    };

    // Continue response -> strict protojson containing ONLY `decision` and `reason`
    const cont = await run(stdinPayload, authEnv);
    expect(JSON.parse(cont)).toEqual({ decision: "continue", reason: "[Room Dev · #9] hello" });
    expect(got).toHaveLength(1);
    expect(got[0]!.event).toBe(AGY_STOP_EVENT);
    expect(got[0]!.payload).toMatchObject({
      session_id: "conv-1",
      cwd: "/work/repo",
      execution_num: 0,
      termination_reason: "NO_TOOL_CALL",
      fully_idle: true,
      continuation_active: false,
      last_assistant_message: "All done!",
    });
    expect(JSON.stringify(got[0])).not.toContain("private@example.com");

    // Empty output -> `{}`
    replyBody = {};
    expect(await run(stdinPayload, authEnv)).toBe("{}");

    // Server error -> `{}` (fail open)
    replyStatus = 500;
    expect(await run(stdinPayload, authEnv)).toBe("{}");

    // Outside AgentSwitch -> `{}` without contacting daemon
    expect(await run(stdinPayload, {})).toBe("{}");
    expect(got).toHaveLength(3);
  });

  it("delivers queued room messages via AgyStop without PTY typing, relays finalModelOutput, and guards error/cancel/ACP", async () => {
    const dir = tmp("room");
    const store = new RoomStore(dir);
    const writes: string[] = [];
    let delivery!: RoomDelivery;
    const host = new TerminalHost({
      launcher: fakeLauncher(),
      mail: (id, takes) => delivery.atTurnEnd(id, takes),
      turnOver: (id) => delivery.dealtWith(id),
      turnSaid: (id, said) => delivery.turnSaid(id, said),
      turnByRoom: (id) => delivery.turnByRoom(id),
    });
    closers.push(() => host.closeAll());
    delivery = new RoomDelivery({
      store,
      seat: (tid) => seatLive(host.get(tid)),
      push: (tid, text) => host.say(tid, text),
    });

    const { id } = await host.spawn({ harness: "agy", cwd: dir, mode: "auto" });
    await until(() => host.get(id)?.title === "fake agent");
    const s = (host as unknown as { sessions: Map<string, any> }).sessions.get(id)!;
    s.proc.write = (data: string) => writes.push(data);
    const draw = (text: string) => new Promise<void>((r) => s.term.write(`\x1b[2J\x1b[H${text}`, r));

    // Seat the agy terminal in a room and start a room-initiated turn
    const room = store.create({ name: "Dev" });
    const seat = store.seat(room.id, { terminal: id, was: { name: "dev", agent: "agy", cwd: dir, model: null, profile: null } });
    const handle = seat.handle;
    await draw("────\r\n> \r\n────");
    const m1 = store.post(room.id, { from: "you", to: [handle], text: "check status" });
    delivery.look();
    await until(() => writes.length === 1);
    await host.hook(id, s.hookToken, { event: AGY_STATUS_EVENT, payload: { at: 100, agent_state: "working", session_id: "c1" } });

    // While working, user sends a second message (queued)
    const m2 = store.post(room.id, { from: "you", to: [handle], text: "also fix tests" });
    delivery.look();
    expect(store.get(room.id).receipts[m2.seq]?.[handle]).toBe("queued");

    // Turn 1 ends via AgyStop with finalModelOutput -> relays m1's answer AND continues with m2 without PTY typing!
    const ans = await host.hook(id, s.hookToken, {
      event: AGY_STOP_EVENT,
      payload: { at: 200, session_id: "c1", termination_reason: "NO_TOOL_CALL", error: "", fully_idle: true, continuation_active: false, last_assistant_message: "Status is green." },
    });
    expect(ans).toMatchObject({ decision: "continue" });
    expect((ans as { reason: string }).reason).toContain("also fix tests");
    expect(writes).toHaveLength(1); // ZERO PTY typing for m2!
    expect(host.get(id)?.status).toBe("working");
    expect(store.get(room.id).receipts[m2.seq]?.[handle]).toBe("delivered");
    // m1's answer was relayed automatically since the agent didn't call room_post
    const relayed = store.messages(room.id).find((m) => m.relayed);
    expect(relayed?.text).toBe("Status is green.");
    expect(relayed?.replyTo).toBe(m1.seq);

    // Turn 2 ends with no more queued messages -> returns null, transitions to idle, ignores stale AgyStatus(working)
    const done = await host.hook(id, s.hookToken, {
      event: AGY_STOP_EVENT,
      payload: { at: 300, session_id: "c1", termination_reason: "NO_TOOL_CALL", error: "", fully_idle: true, continuation_active: true },
    });
    expect(done).toBeNull();
    expect(host.get(id)?.status).toBe("idle");
    // Stale async status line from t=250 (< 300) cannot flip status back to working
    await host.hook(id, s.hookToken, { event: AGY_STATUS_EVENT, payload: { at: 250, agent_state: "working", session_id: "c1" } });
    expect(host.get(id)?.status).toBe("idle");

    // Trailing AgyStatus(idle) at t=310 flushes any message queued in the brief post-stop gap
    const m3 = store.post(room.id, { from: "you", to: [handle], text: "quick follow-up" });
    await host.hook(id, s.hookToken, { event: AGY_STATUS_EVENT, payload: { at: 310, agent_state: "idle", session_id: "c1" } });
    await until(() => writes.length === 2);
    expect(writes[1]).toContain("quick follow-up");
    expect(store.get(room.id).receipts[m3.seq]?.[handle]).toBe("delivered");

    // ERROR / USER_CANCELED / MAX_INVOCATIONS never continue and mark PTY dirty
    await host.hook(id, s.hookToken, { event: AGY_STATUS_EVENT, payload: { at: 400, agent_state: "working", session_id: "c1" } });
    const m4 = store.post(room.id, { from: "you", to: [handle], text: "wait for clean finish" });
    delivery.look();
    expect(store.get(room.id).receipts[m4.seq]?.[handle]).toBe("queued");

    // Sub-agent or nested `agy` Stop hook (different conversationId) is rejected BEFORE reported/agentCwd/compactFrom (#5735)
    const subAns = await host.hook(id, s.hookToken, {
      event: AGY_STOP_EVENT,
      payload: { at: 420, session_id: "subagent-conv-99", cwd: "/elsewhere/subagent", termination_reason: "NO_TOOL_CALL", last_assistant_message: "subagent output" },
    });
    expect(subAns).toBeNull();
    expect(host.get(id)).toMatchObject({ status: "working", agentSessionId: "c1", workdir: dir });
    expect(store.get(room.id).receipts[m4.seq]?.[handle]).toBe("queued");
    expect(store.messages(room.id).some((m) => m.text.includes("subagent output"))).toBe(false);

    for (const bad of [
      { termination_reason: "ERROR", error: "502 Bad Gateway" },
      { termination_reason: "USER_CANCELED", error: "" },
      { termination_reason: "MAX_INVOCATIONS", error: "" },
    ]) {
      const r = await host.hook(id, s.hookToken, { event: AGY_STOP_EVENT, payload: { at: 450, session_id: "c1", ...bad } });
      expect(r).toBeNull();
      expect(host.get(id)?.status).toBe("working"); // left for AgyStatus to settle error/cancel
      expect(s.ptyInput.dirty).toBe(true);
    }

    // ACP agy terminal rejects AgyStop BEFORE mutating session_id or workdir (#5735)
    s.acp = true;
    expect(await host.hook(id, s.hookToken, { event: AGY_STOP_EVENT, payload: { at: 500, session_id: "hijack-acp", cwd: "/hijack", termination_reason: "NO_TOOL_CALL" } })).toBeNull();
    expect(host.get(id)).toMatchObject({ agentSessionId: "c1", workdir: dir });

    // Non-agy terminal (e.g. grok running nested agy) rejects AgyStop BEFORE mutating session_id/workdir/compactFrom (#5735)
    const grok = await host.spawn({ harness: "grok", cwd: dir, mode: "auto" });
    await until(() => host.get(grok.id)?.title === "fake agent");
    const gs = (host as unknown as { sessions: Map<string, any> }).sessions.get(grok.id)!;
    await host.hook(grok.id, gs.hookToken, { event: "SessionStart", payload: { session_id: "grok-main", cwd: dir } });
    await host.hook(grok.id, gs.hookToken, { event: "PreCompact", payload: { session_id: "grok-main" } });
    expect(gs.compactFrom).not.toBeNull();
    expect(await host.hook(grok.id, gs.hookToken, { event: AGY_STOP_EVENT, payload: { at: 510, session_id: "nested-agy", cwd: "/nested", termination_reason: "NO_TOOL_CALL" } })).toBeNull();
    expect(host.get(grok.id)).toMatchObject({ agentSessionId: "grok-main", workdir: dir });
    expect(gs.compactFrom).not.toBeNull();
  });
});

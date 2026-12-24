/** Terminals that outlive the service (docs/terminal-v0.md §10): the real holder (native/pty-hold.c, compiled here)
 *  and a fake agent. One host lets go of its terminals as a stopping daemon does; another takes them up as the next
 *  daemon does — the same terminal, its screen, its hook token, its input; output made meanwhile not lost; an end
 *  meanwhile seen; a holder that is gone forgotten. No model is called; no systemd scope is made (`scope: false`). */

import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { attachHeld, HoldError, specBytes, startHeld, type Holding } from "../src/terminals/held.js";
import { endLeftHeld, goesOnWith, TerminalHost, type Launcher, type TerminalEvent, type TerminalHostOptions } from "../src/terminals/host.js";
import { HOOK_SCRIPT } from "../src/terminals/launch.js";

const FAKE = resolve(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs");
const compiler = spawnSync("sh", ["-c", "command -v ${CC:-cc}"]).status === 0;
// Short paths: a Unix socket's path is at most about a hundred bytes (macOS's temporary folder is long).
const base = mkdtempSync(join(process.platform === "darwin" ? "/tmp" : tmpdir(), "ash-"));
const binary = join(base, "pty-hold");
let holding: Holding;
let dir = "";
const hosts: TerminalHost[] = [];

beforeAll(() => {
  if (!compiler) return;
  execFileSync("sh", [resolve(import.meta.dirname, "..", "native", "build.sh"), binary]);
  holding = { binary, scope: false, ringBytes: 1 << 20 };
});
afterEach(async () => {
  // Whatever a test left running ends — the programs (their process groups) and so their holders — before the host lets
  // go of the rest (a terminal still running would be let go of, held, and left for the next test).
  for (const h of hosts.splice(0)) {
    h.endHeld();
    const end = Date.now() + 3000;
    while (h.list().some((t) => t.status !== "exited") && Date.now() < end) await new Promise((r) => setTimeout(r, 20));
    h.closeAll();
  }
});
afterAll(() => { rmSync(base, { recursive: true, force: true }); });

const fakeLauncher: Launcher = (req) => ({
  file: process.execPath,
  args: [FAKE],
  env: { ...(process.env as Record<string, string>), FAKE_HOOK_SCRIPT: HOOK_SCRIPT, AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:9", AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken },
  hooks: false,
});
const shLauncher = (script: string): Launcher => () => ({ file: "sh", args: ["-c", script], env: { PATH: process.env.PATH ?? "/usr/bin:/bin", TERM: "xterm-256color" }, hooks: false });

function host(launcher: Launcher = fakeLauncher, hold: Partial<NonNullable<TerminalHostOptions["hold"]>> = {}): TerminalHost {
  const h = new TerminalHost({ launcher, killGraceMs: 300, hold: { holding, dir, ...hold } });
  hosts.push(h);
  return h;
}

async function until<T>(get: () => T | undefined | null | false, ms = 8000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = get();
    if (v) return v;
    if (Date.now() > end) throw new Error("timed out");
    await new Promise((r) => setTimeout(r, 20));
  }
}
const text = (events: TerminalEvent[]): string => events.map((e) => (e.type === "snapshot" || e.type === "output" ? e.data : "")).join("");
const alive = (pid: number): boolean => { try { process.kill(pid, 0); return true; } catch { return false; } };

describe.skipIf(!compiler)("terminals held across a restart", () => {
  beforeEach(() => { dir = mkdtempSync(join(base, "t")); });

  it("a stopping daemon lets go; the next takes it up: the same terminal, screen, hook token and input", async () => {
    const a = host();
    const info = await a.spawn({ harness: "claude-code", cwd: tmpdir(), cols: 80, rows: 20, name: "kept" });
    const seen: TerminalEvent[] = [];
    a.subscribe(info.id, null, (e) => seen.push(e));
    await until(() => text(seen).includes("fake agent ready"));
    a.write(info.id, "first\r");
    await until(() => text(seen).includes("first"));
    const meta = join(dir, info.id, "meta.json");
    expect(statSync(meta).mode & 0o777).toBe(0o600);
    const kept = JSON.parse(readFileSync(meta, "utf8")) as { hookToken: string; hold: { socket: string } };
    expect(statSync(kept.hold.socket).mode & 0o777).toBe(0o600);

    a.closeAll();   // the service stops
    expect(a.list()).toEqual([]);
    expect(alive(info.pid!)).toBe(true);

    const b = host();
    expect(await b.restore()).toBe(1);
    const again = b.get(info.id)!;
    expect(again).toMatchObject({ id: info.id, name: "kept", pid: info.pid, harness: "claude-code" });
    // Its agent's hooks are let in with the token it was started with.
    expect(b.profileOf(info.id, kept.hookToken)).toEqual({ harness: "claude-code", profile: null, baseUrl: null, keyed: false });
    expect(() => b.profileOf(info.id, "wrong")).toThrow(/hook token/);
    const after: TerminalEvent[] = [];
    b.subscribe(info.id, null, (e) => after.push(e));
    await until(() => text(after).includes("fake agent ready") && text(after).includes("first"));
    b.write(info.id, "second\r");
    await until(() => text(after).includes("second"));
    // It ends as any terminal: its exit code, its meta.json and its holder gone.
    b.write(info.id, "exit\r");
    const exit = await until(() => after.find((e) => e.type === "exit"));
    expect(exit).toMatchObject({ code: 3 });
    expect(existsSync(meta)).toBe(false);
    await until(() => !existsSync(kept.hold.socket));
  });

  it("the model it is on, and the one before a fallback, are known to the next daemon as well (review #4591)", async () => {
    const a = host();
    const ids: string[] = [];
    for (const harness of ["codex", "claude-code"] as const) {
      const { id } = await a.spawn({ harness, cwd: tmpdir(), model: "initial" });
      const token = (a as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
      if (harness === "codex") await a.hook(id, token, { event: "UserPromptSubmit", payload: { session_id: "th1", model: "chosen", prompt: "go" } });
      else await a.hook(id, token, { event: "PostModelSwitch", payload: { from_model: "claude-opus-5-5", to_model: "claude-opus-4-8", source: "auto" } });
      ids.push(id);
    }
    a.closeAll();
    const b = host();
    expect(await b.restore()).toBe(2);
    expect(ids.map((id) => goesOnWith(b.get(id)!).model)).toEqual(["chosen", "claude-opus-5-5"]);
    expect(b.get(ids[1]!)!.modelNow).toBe("claude-opus-4-8");
  });

  it("where Claude Code's settings are is known to the next daemon as it was started; not for one kept without it (review #4682)", async () => {
    const launcher: Launcher = (req) => { const plan = fakeLauncher(req); return { ...plan, env: { ...plan.env, HOME: "/Users/someone", CLAUDE_CONFIG_DIR: req.configHome ?? "" } }; };
    const told: (string | null)[] = [];
    const make = () => { const h = new TerminalHost({ launcher, killGraceMs: 300, hold: { holding, dir }, allowAsked: (_id, _p, _cwd, configDir) => { told.push(configDir); return true; } }); hosts.push(h); return h; };
    const tokens: string[] = [];
    const asked = async (h: TerminalHost, id: string, i: number) => h.hook(id, tokens[i]!, { event: "PermissionRequest", payload: { tool_name: "Bash", tool_input: { command: "ls" } } });
    const a = make();
    const ids = [(await a.spawn({ harness: "claude-code", cwd: tmpdir() })).id, (await a.spawn({ harness: "claude-code", cwd: tmpdir(), profile: { id: "work", name: "Work", home: "/profiles/work" } })).id];
    for (const id of ids) tokens.push((JSON.parse(readFileSync(join(dir, id, "meta.json"), "utf8")) as { hookToken: string }).hookToken);
    for (const [i, id] of ids.entries()) await asked(a, id, i);
    expect(told.splice(0)).toEqual(["/Users/someone/.claude", "/profiles/work"]);
    a.closeAll();
    // The second as a version before this one kept it.
    const meta = join(dir, ids[1]!, "meta.json");
    const { configDir: _was, ...old } = JSON.parse(readFileSync(meta, "utf8")) as Record<string, unknown>;
    writeFileSync(meta, JSON.stringify(old));
    const b = make();
    expect(await b.restore()).toBe(2);
    for (const [i, id] of ids.entries()) await asked(b, id, i);
    expect(told).toEqual(["/Users/someone/.claude", null]);
  });

  it("output made while no daemon was there is not lost", async () => {
    const a = host(shLauncher("echo before; sleep 0.6; echo during; read x; echo got:$x"));
    const info = await a.spawn({ harness: "pi", cwd: tmpdir() });
    const seen: TerminalEvent[] = [];
    a.subscribe(info.id, null, (e) => seen.push(e));
    await until(() => text(seen).includes("before"));
    a.closeAll();
    await new Promise((r) => setTimeout(r, 1000));
    const b = host(shLauncher("unused"));
    await b.restore();
    const after: TerminalEvent[] = [];
    b.subscribe(info.id, null, (e) => after.push(e));
    await until(() => text(after).includes("during"));
    b.write(info.id, "yes\r");
    await until(() => text(after).includes("got:yes"));
  });

  it("a program that ended meanwhile is taken up ended, with its code and its last screen", async () => {
    const a = host(shLauncher("echo bye; sleep 0.3; exit 5"));
    const info = await a.spawn({ harness: "pi", cwd: tmpdir() });
    a.closeAll();
    await new Promise((r) => setTimeout(r, 800));
    const b = host(shLauncher("unused"));
    expect(await b.restore()).toBe(1);
    const t = await until(() => (b.get(info.id)?.status === "exited" ? b.get(info.id) : null));
    expect(t.exitCode).toBe(5);
    const after: TerminalEvent[] = [];
    b.subscribe(info.id, null, (e) => after.push(e));
    expect(text(after)).toContain("bye");
    expect(existsSync(join(dir, info.id, "meta.json"))).toBe(false);
  });

  it("a terminal whose holder is gone is forgotten", async () => {
    const a = host();
    const info = await a.spawn({ harness: "claude-code", cwd: tmpdir() });
    const meta = join(dir, info.id, "meta.json");
    const kept = JSON.parse(readFileSync(meta, "utf8")) as { hold: { socket: string } };
    a.closeAll();
    process.kill(-info.pid!, "SIGKILL");
    // The holder sees its program end and stays a day for a daemon: killed here as a holder that died would be.
    // By its exact command line (a pattern would find the shell asking too).
    const holder = spawnSync("ps", ["-eo", "pid=,args="]).stdout.toString().split("\n").map((l) => l.trim()).find((l) => l.endsWith(` ${binary} ${kept.hold.socket}`) || l.split(/\s+/).slice(1).join(" ") === `${binary} ${kept.hold.socket}`);
    if (holder) process.kill(Number(holder.split(/\s+/)[0]), "SIGKILL");
    rmSync(kept.hold.socket, { force: true });
    const b = host();
    expect(await b.restore()).toBe(0);
    expect(b.list()).toEqual([]);
    expect(existsSync(meta)).toBe(false);
  });

  it("deleting a held terminal ends its program and its holder", async () => {
    const a = host();
    const info = await a.spawn({ harness: "claude-code", cwd: tmpdir() });
    const kept = JSON.parse(readFileSync(join(dir, info.id, "meta.json"), "utf8")) as { hold: { socket: string } };
    a.remove(info.id);
    await until(() => !alive(info.pid!));
    await until(() => !existsSync(kept.hold.socket));
    expect(existsSync(join(dir, info.id, "meta.json"))).toBe(false);
  });

  // The Mac's Quit once Keep Terminals Running is off but this daemon holds terminals (POST /terminals/held/end): each
  // program ends and is waited for, so the daemon's own stop after it has nothing left to let go of.
  it("ending the held terminals waits for their programs, and the stop after it leaves nothing held", async () => {
    const a = host();
    const one = await a.spawn({ harness: "claude-code", cwd: tmpdir() });
    const two = await a.spawn({ harness: "claude-code", cwd: tmpdir() });
    const sockets = [one, two].map((t) => (JSON.parse(readFileSync(join(dir, t.id, "meta.json"), "utf8")) as { hold: { socket: string } }).hold.socket);
    expect(await a.endHeldAndWait()).toBe(2);
    expect(alive(one.pid!) || alive(two.pid!)).toBe(false);
    expect(a.list().map((t) => t.status)).toEqual(["exited", "exited"]);
    a.closeAll();
    for (const socket of sockets) await until(() => !existsSync(socket));
    expect(existsSync(join(dir, one.id, "meta.json")) || existsSync(join(dir, two.id, "meta.json"))).toBe(false);
    const b = host();
    expect(await b.restore()).toBe(0);
    expect(await b.endHeldAndWait()).toBe(0);
  });

  // Review #4074: the end asked for while the next daemon is still taking a terminal up waits for that, not missing it.
  it("ending the held terminals while one is being taken up ends that one too", async () => {
    const a = host();
    const x = await a.spawn({ harness: "claude-code", cwd: tmpdir() });
    a.closeAll();
    let entered!: () => void, go!: () => void;
    const inside = new Promise<void>((r) => { entered = r; }), gate = new Promise<void>((r) => { go = r; });
    const b = host(fakeLauncher, { restoring: async () => { entered(); await gate; } });
    const taking = b.restore();
    await inside;
    const counted = b.heldRunning();
    const end = b.endHeldAndWait();
    go();
    expect(await counted).toBe(1);
    expect(await taking).toBe(1);
    expect(await end).toBe(1);
    expect(alive(x.pid!)).toBe(false);
  });

  it("a program that cannot start is refused at once, with the reason", async () => {
    const a = host(() => ({ file: "/nonexistent/agent", args: [], env: { PATH: "/usr/bin:/bin" }, hooks: false }));
    await expect(a.spawn({ harness: "pi", cwd: tmpdir() })).rejects.toThrow(/cannot start \/nonexistent\/agent/);
    expect(a.list()).toEqual([]);
  });

  // CI of 1.5.30 (2026-12-22): the exit was known before the reason was read, and a plain terminal was started instead.
  it("the holder's reason is heard when its exit is known first", async () => {
    // It ends at once; what it said comes from a child of its own a moment later, down the same pipe.
    const slow = join(dir, "slow-holder");
    writeFileSync(slow, "#!/bin/sh\ncat > /dev/null\n(sleep 0.3; echo 'error cannot start /nonexistent/agent: No such file or directory') &\nexit 1\n", { mode: 0o755 });
    const a = host(() => ({ file: "/nonexistent/agent", args: [], env: { PATH: "/usr/bin:/bin" }, hooks: false }), { holding: { ...holding, binary: slow } });
    await expect(a.spawn({ harness: "pi", cwd: tmpdir() })).rejects.toThrow(/cannot start \/nonexistent\/agent/);
    expect(a.list()).toEqual([]);
  });

  // Review of §10 (2026-10-31): a terminal nobody takes up again is not left running on its own — unseen, its hooks
  // unanswered, nobody to end it.
  it("a terminal the next daemon cannot take up is ended, not left running", async () => {
    const a = host();
    const info = await a.spawn({ harness: "claude-code", cwd: tmpdir() });
    const meta = join(dir, info.id, "meta.json");
    a.closeAll();
    expect(alive(info.pid!)).toBe(true);
    const b = host(fakeLauncher, { restoring: () => { throw new Error("its forwarder's port is taken"); } });
    expect(await b.restore()).toBe(0);
    expect(b.list()).toEqual([]);
    await until(() => !alive(info.pid!));
    expect(existsSync(meta)).toBe(false);
  });

  it("a daemon that holds none ends what the last one left to its holders", async () => {
    const a = host();
    const info = await a.spawn({ harness: "claude-code", cwd: tmpdir() });
    const meta = join(dir, info.id, "meta.json");
    const kept = JSON.parse(readFileSync(meta, "utf8")) as { hold: { socket: string } };
    a.closeAll();
    const said: string[] = [];
    expect(await endLeftHeld(dir, (l) => said.push(l))).toBe(1);
    await until(() => !alive(info.pid!));
    await until(() => !existsSync(kept.hold.socket));
    expect(existsSync(meta)).toBe(false);
    expect(said.join("\n")).toContain(`${info.id} was held`);
    expect(await endLeftHeld(dir)).toBe(0);
  });

  it("a daemon still connected when the next takes its terminal up lets go of it: nothing ended, meta.json kept", async () => {
    const a = host();
    const info = await a.spawn({ harness: "claude-code", cwd: tmpdir() });
    const seen: TerminalEvent[] = [];
    a.subscribe(info.id, null, (e) => seen.push(e));
    await until(() => text(seen).includes("fake agent ready"));
    const meta = join(dir, info.id, "meta.json");
    // The next daemon, with the old one still there (a restart where it was slow to go).
    const b = host();
    expect(await b.restore()).toBe(1);
    await until(() => seen.some((e) => e.type === "exit"));
    // Over there it is let go of: shown ended, not as a failed turn; nothing of it ended.
    expect(a.get(info.id)).toMatchObject({ status: "exited" });
    expect(a.lastTurn(info.id)).toBeNull();
    expect(existsSync(meta)).toBe(true);
    expect(alive(info.pid!)).toBe(true);
    const after: TerminalEvent[] = [];
    b.subscribe(info.id, null, (e) => after.push(e));
    b.write(info.id, "still here\r");
    await until(() => text(after).includes("still here"));
  });

  it("a program a signal ended reports code 0 with the signal, as node-pty does", async () => {
    const a = host(shLauncher("kill -TERM $$"));
    const info = await a.spawn({ harness: "pi", cwd: tmpdir() });
    const seen: TerminalEvent[] = [];
    a.subscribe(info.id, null, (e) => seen.push(e));
    const exit = await until(() => seen.find((e) => e.type === "exit"));
    expect(exit).toMatchObject({ code: 0 });
    expect(a.lastTurn(info.id)).toBeNull();
  });

  it("the hook program refuses a tool call while no service answers, only in a held terminal and only for PreToolUse", () => {
    const run = (env: Record<string, string>, event: string) => spawnSync(process.execPath, [HOOK_SCRIPT], { input: JSON.stringify({ hook_event_name: event, tool_name: "Bash", tool_input: { command: "ls" } }),
      env: { ...process.env, AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:9", AGENTSWITCH_TERMINAL_ID: "t1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok", ...env }, timeout: 15_000 });
    const held = run({ AGENTSWITCH_TERMINAL_HELD: "1" }, "PreToolUse");
    expect(held.status).toBe(0);
    expect(JSON.parse(held.stdout.toString())).toMatchObject({ hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny" } });
    expect(run({ AGENTSWITCH_TERMINAL_HELD: "1" }, "Stop").stdout.toString()).toBe("");
    expect(run({}, "PreToolUse").stdout.toString()).toBe("");
  });

  // User #5358: long-running agy terminals outlive daemon updates whose holder ring buffer rolled past startup ?25l.
  it("persists cursorHidden, sgrMouse, and kitty across restarts even after the ring buffer rolls past startup (#5358)", async () => {
    const smallRing = { ...holding, ringBytes: 4096 };
    const script = "printf '\\033[?25l\\033[?1006h\\033[>1u'; i=0; while [ $i -lt 120 ]; do printf 'pad-%03d-0123456789abcdefghijklmnopqrstuvwxyz0123456789\\n' $i; i=$((i+1)); done; echo rolled-ready; read x; printf '\\033[?25h'; echo cursor-shown; read y";
    const a = host(shLauncher(script), { holding: smallRing });
    const info = await a.spawn({ harness: "agy", cwd: tmpdir(), cols: 80, rows: 20 });
    const seen: TerminalEvent[] = [];
    a.subscribe(info.id, null, (e) => seen.push(e));
    await until(() => text(seen).includes("rolled-ready"));
    await until(() => a.keyContext(info.id).sgrMouse && a.keyContext(info.id).kittyKeys);

    a.closeAll();
    const metaPath = join(dir, info.id, "meta.json");
    const saved = JSON.parse(readFileSync(metaPath, "utf8")) as { cursorHidden?: boolean; sgrMouse?: boolean; kitty?: number[] };
    expect(saved).toMatchObject({ cursorHidden: true, sgrMouse: true, kitty: [1] });

    // Restore after ring rollover: snapshot must still hide cursor and restore SGR mouse + kitty flags.
    const b = host(shLauncher("unused"), { holding: smallRing });
    expect(await b.restore()).toBe(1);
    const snapB = () => { const got: TerminalEvent[] = []; b.subscribe(info.id, null, (e) => got.push(e)); return text(got); };
    await until(() => snapB().includes("rolled-ready"));
    expect(snapB()).toContain("\x1b[?25l");
    expect(snapB()).not.toContain("\x1b[?25h");
    expect(snapB()).toContain("\x1b[?1006h");
    expect(snapB()).toContain("\x1b[>1u");
    expect(b.keyContext(info.id)).toMatchObject({ sgrMouse: true, kittyKeys: true });

    // Simulate legacy pre-1.5.38 agy meta.json lacking cursorHidden: defaults hidden until program shows cursor again.
    b.closeAll();
    const { cursorHidden: _drop, ...legacy } = JSON.parse(readFileSync(metaPath, "utf8")) as Record<string, unknown>;
    writeFileSync(metaPath, JSON.stringify(legacy));
    const c = host(shLauncher("unused"), { holding: smallRing });
    expect(await c.restore()).toBe(1);
    const afterC: TerminalEvent[] = [];
    c.subscribe(info.id, null, (e) => afterC.push(e));
    await until(() => text(afterC).includes("rolled-ready"));
    const snapC = () => { const got: TerminalEvent[] = []; c.subscribe(info.id, null, (e) => got.push(e)); return text(got); };
    expect(snapC()).toContain("\x1b[?25l");
    expect(snapC()).not.toContain("\x1b[?25h");

    // Once program explicitly shows cursor again (?25h), persisted cursorHidden: false is honored on subsequent restart.
    c.write(info.id, "go\r");
    await until(() => text(afterC).includes("cursor-shown"));
    c.closeAll();
    const savedShown = JSON.parse(readFileSync(metaPath, "utf8")) as { cursorHidden?: boolean };
    expect(savedShown.cursorHidden).toBe(false);
    const d = host(shLauncher("unused"), { holding: smallRing });
    expect(await d.restore()).toBe(1);
    const snapD = () => { const got: TerminalEvent[] = []; d.subscribe(info.id, null, (e) => got.push(e)); return text(got); };
    await until(() => snapD().includes("cursor-shown"));
    expect(snapD()).toContain("\x1b[?25h");
    expect(snapD()).not.toContain("\x1b[?25l");
  });

  it("does not double-push the kitty keyboard stack when the ring buffer has not rolled over (#5358)", async () => {
    const script = "printf '\\033[>1u'; echo kitty-pushed; read x; printf '\\033[<1u'; echo kitty-popped; read y";
    const a = host(shLauncher(script));
    const info = await a.spawn({ harness: "codex", cwd: tmpdir(), cols: 80, rows: 20 });
    const seen: TerminalEvent[] = [];
    a.subscribe(info.id, null, (e) => seen.push(e));
    await until(() => text(seen).includes("kitty-pushed") && a.keyContext(info.id).kittyKeys);
    a.closeAll();

    const b = host(shLauncher("unused"));
    expect(await b.restore()).toBe(1);
    const after: TerminalEvent[] = [];
    b.subscribe(info.id, null, (e) => after.push(e));
    await until(() => text(after).includes("kitty-pushed") && b.keyContext(info.id).kittyKeys);
    // A single pop must clear kittyKeys (proving replay did not push a duplicate frame on top of persisted kitty).
    b.write(info.id, "pop\r");
    await until(() => text(after).includes("kitty-popped"));
    await until(() => !b.keyContext(info.id).kittyKeys);
    expect(b.keyContext(info.id).kittyKeys).toBe(false);
  });

  // Review #5362: when the ring buffer already rolled past 0 AND an in-ring kitty push/pop or post-shutdown output
  // crosses `modesAt`, restoring via `modesAt` neither double-pushes nor drops changes emitted while the daemon was down.
  it("does not double-push or double-pop kitty when firstOffset > 0 and kitty changes sit inside the ring or after shutdown (#5362)", async () => {
    const smallRing = { ...holding, ringBytes: 4096 };
    // 1) Roll ring past 0 FIRST, THEN push kitty inside the ring buffer (repro of #5362).
    const script1 = "i=0; while [ $i -lt 120 ]; do printf 'pad-%03d-0123456789abcdefghijklmnopqrstuvwxyz0123456789\\n' $i; i=$((i+1)); done; printf '\\033[>1u'; echo in-ring-push; read x; printf '\\033[<1u'; echo in-ring-pop; read y";
    const a1 = host(shLauncher(script1), { holding: smallRing });
    const t1 = await a1.spawn({ harness: "codex", cwd: tmpdir(), cols: 80, rows: 20 });
    const seen1: TerminalEvent[] = [];
    a1.subscribe(t1.id, null, (e) => seen1.push(e));
    await until(() => text(seen1).includes("in-ring-push") && a1.keyContext(t1.id).kittyKeys);
    a1.closeAll();
    const saved1 = JSON.parse(readFileSync(join(dir, t1.id, "meta.json"), "utf8")) as { kitty?: number[]; modesAt?: number };
    expect(saved1.kitty).toEqual([1]);
    expect(typeof saved1.modesAt).toBe("number");
    expect(saved1.modesAt!).toBeGreaterThan(4096);

    const b1 = host(shLauncher("unused"), { holding: smallRing });
    expect(await b1.restore()).toBe(1);
    const after1: TerminalEvent[] = [];
    b1.subscribe(t1.id, null, (e) => after1.push(e));
    await until(() => text(after1).includes("in-ring-push") && b1.keyContext(t1.id).kittyKeys);
    // A single pop MUST clear kittyKeys (not stuck at [1] from [1, 1]).
    b1.write(t1.id, "pop\r");
    await until(() => text(after1).includes("in-ring-pop"));
    await until(() => !b1.keyContext(t1.id).kittyKeys);
    expect(b1.keyContext(t1.id).kittyKeys).toBe(false);
    b1.closeAll();
    const afterPopMeta = JSON.parse(readFileSync(join(dir, t1.id, "meta.json"), "utf8")) as { kitty?: number[] };
    expect(afterPopMeta.kitty).toBeUndefined();
  });

  it("splits cross-modesAt replay chunks cleanly when output arrives while the daemon is stopped (#5362)", async () => {
    const smallRing = { ...holding, ringBytes: 4096 };
    // Two layers pushed before ring roll + one pop inside ring (before shutdown) + final pop emitted WHILE daemon is stopped.
    const script2 = "printf '\\033[>1u\\033[>5u'; i=0; while [ $i -lt 120 ]; do printf 'pad-%03d-0123456789abcdefghijklmnopqrstuvwxyz0123456789\\n' $i; i=$((i+1)); done; printf '\\033[<1u'; echo one-left; sleep 0.5; printf '\\033[<1u'; echo down-pop; read y";
    const a2 = host(shLauncher(script2), { holding: smallRing });
    const t2 = await a2.spawn({ harness: "codex", cwd: tmpdir(), cols: 80, rows: 20 });
    const seen2: TerminalEvent[] = [];
    a2.subscribe(t2.id, null, (e) => seen2.push(e));
    await until(() => text(seen2).includes("one-left") && a2.keyContext(t2.id).kittyKeys);
    a2.closeAll();
    const saved2 = JSON.parse(readFileSync(join(dir, t2.id, "meta.json"), "utf8")) as { kitty?: number[] };
    expect(saved2.kitty).toEqual([1]);
    // Wait until the final pop runs while no daemon is attached (crosses `modesAt` inside the replayed ring!).
    await new Promise((r) => setTimeout(r, 800));
    const b2 = host(shLauncher("unused"), { holding: smallRing });
    expect(await b2.restore()).toBe(1);
    const after2: TerminalEvent[] = [];
    b2.subscribe(t2.id, null, (e) => after2.push(e));
    await until(() => text(after2).includes("down-pop"));
    await until(() => !b2.keyContext(t2.id).kittyKeys);
    expect(b2.keyContext(t2.id).kittyKeys).toBe(false);
  });
});

describe.skipIf(!compiler)("the holder's own door", () => {
  it("refuses a wrong token and speaks the version it has", async () => {
    const d = mkdtempSync(join(base, "d"));
    const place = { socket: join(d, "h.sock"), token: "right-token" };
    const held = await startHeld(holding, place, { file: "sh", args: ["-c", "read x; echo got:$x; read y"], cwd: tmpdir(), env: { PATH: "/usr/bin:/bin" }, cols: 80, rows: 24, ringBytes: 65536 }, "unused");
    expect(held.version).toBe(1);
    let out = "";
    held.onData((d) => { out += d; });
    await expect(attachHeld({ ...place, token: "wrong" })).rejects.toThrow(HoldError);
    await expect(attachHeld({ ...place, token: "wrong" })).rejects.toThrow(/wrong token/);
    // The daemon connected is not cut off by a connection that did not know the token.
    held.write("still\r");
    await until(() => out.includes("got:still"));
    held.kill("SIGKILL");
    await until(() => !existsSync(place.socket));
  });

  it("refuses a spec with a NUL in it and a socket path too long", async () => {
    expect(() => specBytes("t", { file: "a\0b", args: [], cwd: "/", env: {}, cols: 1, rows: 1, ringBytes: 4096 })).toThrow(/NUL/);
    await expect(attachHeld({ socket: `/tmp/${"x".repeat(120)}`, token: "t" })).rejects.toThrow(/too long/);
  });
});

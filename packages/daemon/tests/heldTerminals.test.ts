/** Terminals that outlive the service (docs/terminal-v0.md §10): the real holder (native/pty-hold.c, compiled here)
 *  and a fake agent. One host lets go of its terminals as a stopping daemon does; another takes them up as the next
 *  daemon does — the same terminal, its screen, its hook token, its input; output made meanwhile not lost; an end
 *  meanwhile seen; a holder that is gone forgotten. No model is called; no systemd scope is made (`scope: false`). */

import { execFileSync, spawn, spawnSync, type ChildProcess } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createConnection } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { attachHeld, HoldError, holding as probeHolding, specBytes, startHeld, type Holding } from "../src/terminals/held.js";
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

  const snapOf = (h: TerminalHost, id: string): string => {
    const got: TerminalEvent[] = [];
    const stop = h.subscribe(id, null, (e) => got.push(e));
    stop();
    return text(got);
  };

  // User #5358, #5745: long-running agy terminals outlive daemon updates whose holder ring buffer rolled past startup ?25l / ?2004h.
  it("persists cursorHidden, sgrMouse, bracketedPaste, and kitty across restarts even after the ring buffer rolls past startup (#5358, #5745)", async () => {
    const smallRing = { ...holding, ringBytes: 4096 };
    // Handshake (`read roll`) ensures TerminalHost observes startup escape modes before the 6000-byte write evicts them from the 4096B ring.
    const script = "printf '\\033[?25l\\033[?1006h\\033[?2004h\\033[>1u'; echo startup-ready; read roll; head -c 6000 /dev/zero | tr '\\0' 'x'; printf '\\nrolled-ready\\n'; read x; printf '\\033[?25h\\033[?2004l'; echo modes-reset; read y";
    const a = host(shLauncher(script), { holding: smallRing });
    const info = await a.spawn({ harness: "agy", cwd: tmpdir(), cols: 80, rows: 20 });
    await until(() => snapOf(a, info.id).includes("startup-ready") && a.keyContext(info.id).sgrMouse && a.keyContext(info.id).kittyKeys && a.bracketedPaste(info.id));
    a.write(info.id, "roll\r");
    await until(() => snapOf(a, info.id).includes("rolled-ready") && a.keyContext(info.id).sgrMouse && a.keyContext(info.id).kittyKeys && a.bracketedPaste(info.id));

    a.closeAll();
    const metaPath = join(dir, info.id, "meta.json");
    const saved = JSON.parse(readFileSync(metaPath, "utf8")) as { cursorHidden?: boolean; sgrMouse?: boolean; bracketedPaste?: boolean; kitty?: number[] };
    expect(saved).toMatchObject({ cursorHidden: true, sgrMouse: true, bracketedPaste: true, kitty: [1] });

    // Restore after ring rollover: snapshot must still hide cursor and restore SGR mouse, bracketed paste, and kitty flags.
    const b = host(shLauncher("unused"), { holding: smallRing });
    expect(await b.restore()).toBe(1);
    await until(() => snapOf(b, info.id).includes("rolled-ready"));
    const snapB = snapOf(b, info.id);
    expect(snapB).toContain("\x1b[?25l");
    expect(snapB).not.toContain("\x1b[?25h");
    expect(snapB).toContain("\x1b[?1006h");
    expect(snapB).toContain("\x1b[?2004h");
    expect(snapB).toContain("\x1b[>1u");
    expect(b.bracketedPaste(info.id)).toBe(true);
    expect(b.keyContext(info.id)).toMatchObject({ sgrMouse: true, kittyKeys: true });

    // Simulate legacy pre-1.5.52 agy meta.json lacking cursorHidden & bracketedPaste: defaults both on after ring rollover.
    b.closeAll();
    const { cursorHidden: _dropCursor, bracketedPaste: _dropPaste, ...legacy } = JSON.parse(readFileSync(metaPath, "utf8")) as Record<string, unknown>;
    writeFileSync(metaPath, JSON.stringify(legacy));
    const c = host(shLauncher("unused"), { holding: smallRing });
    expect(await c.restore()).toBe(1);
    await until(() => snapOf(c, info.id).includes("rolled-ready"));
    const snapC = snapOf(c, info.id);
    expect(snapC).toContain("\x1b[?25l");
    expect(snapC).not.toContain("\x1b[?25h");
    expect(snapC).toContain("\x1b[?2004h");
    expect(c.bracketedPaste(info.id)).toBe(true);

    // Once program explicitly shows cursor (?25h) and disables bracketed paste (?2004l), false values persist across restart.
    c.write(info.id, "go\r");
    await until(() => snapOf(c, info.id).includes("modes-reset") && !c.bracketedPaste(info.id));
    c.closeAll();
    const savedShown = JSON.parse(readFileSync(metaPath, "utf8")) as { cursorHidden?: boolean; bracketedPaste?: boolean };
    expect(savedShown).toMatchObject({ cursorHidden: false, bracketedPaste: false });
    const d = host(shLauncher("unused"), { holding: smallRing });
    expect(await d.restore()).toBe(1);
    await until(() => snapOf(d, info.id).includes("modes-reset"));
    const snapD = snapOf(d, info.id);
    expect(snapD).toContain("\x1b[?25h");
    expect(snapD).not.toContain("\x1b[?25l");
    expect(snapD).not.toContain("\x1b[?2004h");
    expect(d.bracketedPaste(info.id)).toBe(false);
  }, 15_000);

  it("keeps bracketedPaste false when a program never enabled ?2004h or resets it via RIS/DECSTR (#5745)", async () => {
    const smallRing = { ...holding, ringBytes: 4096 };
    // Never enables ?2004h, rolls ring past 0, restarts: persisted `bracketedPaste: false` must stay false.
    const scriptOff = "echo plain-ready; read roll; head -c 6000 /dev/zero | tr '\\0' 'x'; printf '\\nplain-rolled\\n'; read x";
    const a = host(shLauncher(scriptOff), { holding: smallRing });
    const plain = await a.spawn({ harness: "agy", cwd: tmpdir(), cols: 80, rows: 20 });
    await until(() => snapOf(a, plain.id).includes("plain-ready"));
    a.write(plain.id, "roll\r");
    await until(() => snapOf(a, plain.id).includes("plain-rolled"));
    expect(a.bracketedPaste(plain.id)).toBe(false);
    a.closeAll();

    const b = host(shLauncher("unused"), { holding: smallRing });
    expect(await b.restore()).toBe(1);
    await until(() => snapOf(b, plain.id).includes("plain-rolled"));
    expect(b.bracketedPaste(plain.id)).toBe(false);
    expect(snapOf(b, plain.id)).not.toContain("\x1b[?2004h");
    b.remove(plain.id);

    // Enables ?2004h then resets via DECSTR (`CSI ! p`) and RIS (`ESC c`): bracketedPaste clears cleanly.
    const scriptReset = "printf '\\033[?2004h'; echo p-on; read a; printf '\\033[!p'; echo p-decstr; read b; printf '\\033[?2004h'; echo p-on2; read c; printf '\\033c'; echo p-ris; read d";
    const r = host(shLauncher(scriptReset), { holding: smallRing });
    const rt = await r.spawn({ harness: "agy", cwd: tmpdir(), cols: 80, rows: 20 });
    await until(() => snapOf(r, rt.id).includes("p-on") && r.bracketedPaste(rt.id));
    r.write(rt.id, "a\r");
    await until(() => snapOf(r, rt.id).includes("p-decstr") && !r.bracketedPaste(rt.id));
    r.write(rt.id, "b\r");
    await until(() => snapOf(r, rt.id).includes("p-on2") && r.bracketedPaste(rt.id));
    r.write(rt.id, "c\r");
    await until(() => snapOf(r, rt.id).includes("p-ris") && !r.bracketedPaste(rt.id));
    expect(r.bracketedPaste(rt.id)).toBe(false);
    r.remove(rt.id);
  }, 15_000);

  it("does not double-push the kitty keyboard stack when the ring buffer has not rolled over (#5358)", async () => {
    const script = "printf '\\033[>1u'; echo kitty-pushed; read x; printf '\\033[<1u'; echo kitty-popped; read y";
    const a = host(shLauncher(script));
    const info = await a.spawn({ harness: "codex", cwd: tmpdir(), cols: 80, rows: 20 });
    await until(() => snapOf(a, info.id).includes("kitty-pushed") && a.keyContext(info.id).kittyKeys);
    a.closeAll();

    const b = host(shLauncher("unused"));
    expect(await b.restore()).toBe(1);
    await until(() => snapOf(b, info.id).includes("kitty-pushed") && b.keyContext(info.id).kittyKeys);
    // A single pop must clear kittyKeys (proving replay did not push a duplicate frame on top of persisted kitty).
    b.write(info.id, "pop\r");
    await until(() => snapOf(b, info.id).includes("kitty-popped") && !b.keyContext(info.id).kittyKeys);
    expect(b.keyContext(info.id).kittyKeys).toBe(false);
  }, 15_000);

  // Review #5362: when the ring buffer already rolled past 0 AND an in-ring kitty push/pop or post-shutdown output
  // crosses `modesAt`, restoring via `modesAt` neither double-pushes nor drops changes emitted while the daemon was down.
  it("does not double-push or double-pop kitty when firstOffset > 0 and kitty changes sit inside the ring or after shutdown (#5362)", async () => {
    const smallRing = { ...holding, ringBytes: 4096 };
    // 1) Roll ring past 0 FIRST, THEN push kitty inside the ring buffer (repro of #5362).
    const script1 = "head -c 6000 /dev/zero | tr '\\0' 'x'; printf '\\n\\033[>1uin-ring-push\\n'; read x; printf '\\033[<1u'; echo in-ring-pop; read y";
    const a1 = host(shLauncher(script1), { holding: smallRing });
    const t1 = await a1.spawn({ harness: "codex", cwd: tmpdir(), cols: 80, rows: 20 });
    await until(() => snapOf(a1, t1.id).includes("in-ring-push") && a1.keyContext(t1.id).kittyKeys);
    a1.closeAll();
    const saved1 = JSON.parse(readFileSync(join(dir, t1.id, "meta.json"), "utf8")) as { kitty?: number[]; modesAt?: number };
    expect(saved1.kitty).toEqual([1]);
    expect(typeof saved1.modesAt).toBe("number");
    expect(saved1.modesAt!).toBeGreaterThan(4096);

    const b1 = host(shLauncher("unused"), { holding: smallRing });
    expect(await b1.restore()).toBe(1);
    await until(() => snapOf(b1, t1.id).includes("in-ring-push") && b1.keyContext(t1.id).kittyKeys);
    // A single pop MUST clear kittyKeys (not stuck at [1] from [1, 1]).
    b1.write(t1.id, "pop\r");
    await until(() => snapOf(b1, t1.id).includes("in-ring-pop") && !b1.keyContext(t1.id).kittyKeys);
    expect(b1.keyContext(t1.id).kittyKeys).toBe(false);
    b1.closeAll();
    const afterPopMeta = JSON.parse(readFileSync(join(dir, t1.id, "meta.json"), "utf8")) as { kitty?: number[] };
    expect(afterPopMeta.kitty).toBeUndefined();
  }, 15_000);

  it("splits cross-modesAt replay chunks cleanly when output arrives while the daemon is stopped (#5362)", async () => {
    const smallRing = { ...holding, ringBytes: 4096 };
    const sig = join(dir, "go-down-pop");
    const done = join(dir, "down-pop-done");
    // Two layers pushed before ring roll (observed via `read roll` handshake before the 6000B rollover) + one pop inside
    // ring (before shutdown) + final pop triggered deterministically AFTER a2.closeAll() so CI load cannot race either step.
    const script2 = `printf '\\033[>1u\\033[>5u'; echo startup-ready; read roll; head -c 6000 /dev/zero | tr '\\0' 'x'; printf '\\n\\033[<1uone-left\\n'; while [ ! -f "${sig}" ]; do sleep 0.02; done; printf '\\033[<1u'; echo down-pop; touch "${done}"; read y`;
    const a2 = host(shLauncher(script2), { holding: smallRing });
    const t2 = await a2.spawn({ harness: "codex", cwd: tmpdir(), cols: 80, rows: 20 });
    await until(() => snapOf(a2, t2.id).includes("startup-ready") && a2.keyContext(t2.id).kittyKeys);
    a2.write(t2.id, "roll\r");
    await until(() => snapOf(a2, t2.id).includes("one-left") && a2.keyContext(t2.id).kittyKeys);
    a2.closeAll();
    const saved2 = JSON.parse(readFileSync(join(dir, t2.id, "meta.json"), "utf8")) as { kitty?: number[] };
    expect(saved2.kitty).toEqual([1]);
    // Trigger the final pop while no daemon is attached (crosses `modesAt` inside the replayed ring!).
    writeFileSync(sig, "");
    await until(() => existsSync(done));
    const b2 = host(shLauncher("unused"), { holding: smallRing });
    expect(await b2.restore()).toBe(1);
    await until(() => snapOf(b2, t2.id).includes("down-pop") && !b2.keyContext(t2.id).kittyKeys);
    expect(b2.keyContext(t2.id).kittyKeys).toBe(false);
  }, 15_000);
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

describe.skipIf(!compiler)("pty-hold --spawner (out-of-coalition holder spawner, #5471)", () => {
  const spawners: ChildProcess[] = [];
  afterEach(async () => {
    for (const sp of spawners.splice(0)) {
      if (sp.exitCode === null && sp.signalCode === null) sp.kill("SIGTERM");
      await new Promise<void>((resolve) => {
        if (sp.exitCode !== null || sp.signalCode !== null) { resolve(); return; }
        sp.once("exit", () => resolve());
        setTimeout(() => { try { sp.kill("SIGKILL"); } catch { /* gone */ } resolve(); }, 2000).unref();
      });
    }
  });

  const waitSocketListening = async (path: string, ms = 8000): Promise<void> => {
    const end = Date.now() + ms;
    for (;;) {
      const ready = await new Promise<boolean>((resolve) => {
        if (!existsSync(path)) { resolve(false); return; }
        const sock = createConnection(path);
        sock.once("connect", () => { sock.end(); resolve(true); });
        sock.once("error", () => { sock.destroy(); resolve(false); });
      });
      if (ready) return;
      if (Date.now() > end) throw new Error(`timed out waiting for ${path}`);
      await new Promise((r) => setTimeout(r, 20));
    }
  };

  it("spawns holders via authenticated spawner socket, survives spawner SIGTERM, rejects wrong tokens, and falls back when unreachable", async () => {
    const d = mkdtempSync(join(base, "sp"));
    const spawnerSock = join(d, "spawner.sock");
    const tokenFile = join(d, "spawner.token");
    writeFileSync(tokenFile, "spawner-secret-token-123456\n", { mode: 0o600 });

    const sp = spawn(binary, ["--spawner", spawnerSock, tokenFile], { stdio: ["ignore", "ignore", "pipe"] });
    spawners.push(sp);
    await waitSocketListening(spawnerSock);
    expect(statSync(spawnerSock).mode & 0o777).toBe(0o600);

    // `holding()` picks up AGENTSWITCH_PTY_SPAWNER & AGENTSWITCH_PTY_SPAWNER_TOKEN_FILE from env.
    const h = probeHolding({ binary, ringBytes: 65536, env: { AGENTSWITCH_PTY_SPAWNER: spawnerSock, AGENTSWITCH_PTY_SPAWNER_TOKEN_FILE: tokenFile } });
    expect(h?.spawner).toEqual({ socket: spawnerSock, tokenFile });

    // Rejects wrong spawner token without falling back.
    const badTokenFile = join(d, "bad.token");
    writeFileSync(badTokenFile, "wrong-token\n", { mode: 0o600 });
    await expect(startHeld({ ...h!, spawner: { socket: spawnerSock, tokenFile: badTokenFile } }, { socket: join(d, "bad.sock"), token: "t" }, {
      file: "sh", args: ["-c", "echo hi"], cwd: tmpdir(), env: { PATH: "/usr/bin:/bin" }, cols: 80, rows: 24, ringBytes: 65536,
    }, "unused")).rejects.toThrow(/bad token/);

    // Spawns a real holder through the spawner; I/O works.
    const place = { socket: join(d, "h1.sock"), token: "holder-token" };
    const held = await startHeld(h!, place, {
      file: "sh", args: ["-c", "echo ready-via-spawner; read line; echo echoed:$line; read end"], cwd: tmpdir(), env: { PATH: "/usr/bin:/bin" }, cols: 80, rows: 24, ringBytes: 65536,
    }, "unused");
    let out = "";
    held.onData((chunk) => { out += chunk; });
    await until(() => out.includes("ready-via-spawner"));
    const childPid = held.pid;
    expect(alive(childPid)).toBe(true);

    // Stop the spawner cleanly with SIGTERM: its socket is unlinked, exit code is 0, and the spawned holder+program survive!
    const exited = new Promise<number | null>((resolve) => sp.once("exit", (code) => resolve(code)));
    sp.kill("SIGTERM");
    expect(await exited).toBe(0);
    expect(existsSync(spawnerSock)).toBe(false);
    expect(alive(childPid)).toBe(true);

    // Re-attaching to the holder still works after the spawner is gone.
    held.detach();
    const again = await attachHeld(place, 0);
    let out2 = "";
    again.onData((chunk) => { out2 += chunk; });
    again.write("ping\r");
    await until(() => out2.includes("echoed:ping"));
    again.kill("SIGKILL");
    await until(() => !existsSync(place.socket));

    // When the spawner socket is unreachable (already stopped), startHeld falls back to direct spawn.
    const fallbackPlace = { socket: join(d, "h2.sock"), token: "fb-token" };
    const fb = await startHeld(h!, fallbackPlace, {
      file: "sh", args: ["-c", "echo fallback-ok; read end"], cwd: tmpdir(), env: { PATH: "/usr/bin:/bin" }, cols: 80, rows: 24, ringBytes: 65536,
    }, "unused");
    let fbOut = "";
    fb.onData((chunk) => { fbOut += chunk; });
    await until(() => fbOut.includes("fallback-ok"));
    fb.kill("SIGKILL");
    await until(() => !existsSync(fallbackPlace.socket));
  }, 15_000);

  it("handles authenticated probe-fda control requests over spawner socket and standalone --probe-fda (#5496)", async () => {
    const d = mkdtempSync(join(base, "sp-fda"));
    const spawnerSock = join(d, "spawner.sock");
    const tokenFile = join(d, "spawner.token");
    const secret = "fda-spawner-token-0123456789abcdef";
    writeFileSync(tokenFile, `${secret}\n`, { mode: 0o600 });

    const sp = spawn(binary, ["--spawner", spawnerSock, tokenFile], { stdio: ["ignore", "ignore", "pipe"] });
    spawners.push(sp);
    await waitSocketListening(spawnerSock);

    const sendRaw = (payload: Buffer) => new Promise<string>((resolve, reject) => {
      const hdr = Buffer.alloc(4);
      hdr.writeUInt32BE(payload.length, 0);
      const sock = createConnection(spawnerSock);
      let out = "";
      sock.on("error", reject);
      sock.on("data", (chunk) => { out += chunk.toString("utf8"); });
      sock.on("end", () => resolve(out));
      sock.end(Buffer.concat([hdr, payload]));
    });

    // Wrong token rejected.
    expect(await sendRaw(Buffer.from("wrong-token\0probe-fda\0"))).toBe("error bad token\n");
    // Trailing bytes rejected.
    expect(await sendRaw(Buffer.from(`${secret}\0probe-fda\0extra`))).toBe("error bad request\n");
    // Valid authenticated probe-fda replies cleanly.
    const reply = await sendRaw(Buffer.from(`${secret}\0probe-fda\0`));
    if (process.platform === "darwin") {
      expect(["fda granted\n", "fda denied\n"]).toContain(reply);
    } else {
      expect(reply).toBe("fda unsupported\n");
    }

    // Spawner stays healthy and serves normal holder spawns right after probe-fda.
    const h = probeHolding({ binary, ringBytes: 65536, env: { AGENTSWITCH_PTY_SPAWNER: spawnerSock, AGENTSWITCH_PTY_SPAWNER_TOKEN_FILE: tokenFile } });
    const place = { socket: join(d, "after-fda.sock"), token: "tok" };
    const held = await startHeld(h!, place, {
      file: "sh", args: ["-c", "echo after-fda-ok; read end"], cwd: tmpdir(), env: { PATH: "/usr/bin:/bin" }, cols: 80, rows: 24, ringBytes: 65536,
    }, "unused");
    let out = "";
    held.onData((chunk) => { out += chunk; });
    await until(() => out.includes("after-fda-ok"));
    held.kill("SIGKILL");
    await until(() => !existsSync(place.socket));

    // Standalone CLI --probe-fda.
    const cli = spawnSync(binary, ["--probe-fda"], { encoding: "utf8" });
    if (process.platform === "darwin") {
      expect(["fda granted\n", "fda denied\n"]).toContain(cli.stdout);
      expect(cli.status).toBe(cli.stdout === "fda granted\n" ? 0 : 1);
    } else {
      expect(cli.stdout).toBe("fda unsupported\n");
      expect(cli.status).toBe(0);
    }
  }, 15_000);

  it("handles authenticated non-blocking probe-folder requests and standalone --probe-folder with strict whitelist (#5546)", async () => {
    const d = mkdtempSync(join(base, "sp-folder"));
    const fakeHome = join(d, "home");
    mkdirSync(join(fakeHome, "Desktop"), { recursive: true });
    mkdirSync(join(fakeHome, "Documents"), { recursive: true });
    chmodSync(join(fakeHome, "Documents"), 0o000);
    // Downloads intentionally omitted -> ENOENT -> denied.

    const spawnerSock = join(d, "spawner.sock");
    const tokenFile = join(d, "spawner.token");
    const secret = "folder-spawner-token-0123456789abcdef";
    writeFileSync(tokenFile, `${secret}\n`, { mode: 0o600 });

    const sp = spawn(binary, ["--spawner", spawnerSock, tokenFile], {
      stdio: ["ignore", "ignore", "pipe"],
      env: { ...process.env, HOME: fakeHome },
    });
    spawners.push(sp);
    try {
      await waitSocketListening(spawnerSock);

      const sendRaw = (payload: Buffer) => new Promise<string>((resolve, reject) => {
        const hdr = Buffer.alloc(4);
        hdr.writeUInt32BE(payload.length, 0);
        const sock = createConnection(spawnerSock);
        let out = "";
        sock.on("error", reject);
        sock.on("data", (chunk) => { out += chunk.toString("utf8"); });
        sock.on("end", () => resolve(out));
        sock.end(Buffer.concat([hdr, payload]));
      });

      // Security checks: wrong token, trailing bytes, arbitrary path/folder rejected.
      expect(await sendRaw(Buffer.from("wrong-token\0probe-folder:desktop\0"))).toBe("error bad token\n");
      expect(await sendRaw(Buffer.from(`${secret}\0probe-folder:desktop\0extra`))).toBe("error bad request\n");
      expect(await sendRaw(Buffer.from(`${secret}\0probe-folder:../etc\0`))).toBe("error bad folder\n");
      expect(await sendRaw(Buffer.from(`${secret}\0probe-folder:library\0`))).toBe("error bad folder\n");

      const desktop = await sendRaw(Buffer.from(`${secret}\0probe-folder:desktop\0`));
      const docs = await sendRaw(Buffer.from(`${secret}\0probe-folder:documents\0`));
      const downloads = await sendRaw(Buffer.from(`${secret}\0probe-folder:downloads\0`));
      if (process.platform === "darwin") {
        expect(desktop).toBe("folder granted\n");
        expect(docs).toBe("folder denied\n");
        expect(downloads).toBe("folder denied\n");
      } else {
        expect(desktop).toBe("folder unsupported\n");
        expect(docs).toBe("folder unsupported\n");
        expect(downloads).toBe("folder unsupported\n");
      }

      // Spawner stays healthy and serves holder spawns right after double-forked folder probes.
      const h = probeHolding({ binary, ringBytes: 65536, env: { AGENTSWITCH_PTY_SPAWNER: spawnerSock, AGENTSWITCH_PTY_SPAWNER_TOKEN_FILE: tokenFile } });
      const place = { socket: join(d, "after-folder.sock"), token: "tok" };
      const held = await startHeld(h!, place, {
        file: "sh", args: ["-c", "echo after-folder-ok; read end"], cwd: tmpdir(), env: { PATH: "/usr/bin:/bin" }, cols: 80, rows: 24, ringBytes: 65536,
      }, "unused");
      let out = "";
      held.onData((chunk) => { out += chunk; });
      await until(() => out.includes("after-folder-ok"));
      held.kill("SIGKILL");
      await until(() => !existsSync(place.socket));

      // Standalone CLI --probe-folder.
      const badCli = spawnSync(binary, ["--probe-folder", "../etc"], { encoding: "utf8", env: { ...process.env, HOME: fakeHome } });
      expect(badCli.status).toBe(2);
      const okCli = spawnSync(binary, ["--probe-folder", "desktop"], { encoding: "utf8", env: { ...process.env, HOME: fakeHome } });
      const deniedCli = spawnSync(binary, ["--probe-folder", "downloads"], { encoding: "utf8", env: { ...process.env, HOME: fakeHome } });
      if (process.platform === "darwin") {
        expect(okCli.stdout).toBe("folder granted\n");
        expect(okCli.status).toBe(0);
        expect(deniedCli.stdout).toBe("folder denied\n");
        expect(deniedCli.status).toBe(1);
      } else {
        expect(okCli.stdout).toBe("folder unsupported\n");
        expect(okCli.status).toBe(0);
        expect(deniedCli.stdout).toBe("folder unsupported\n");
        expect(deniedCli.status).toBe(0);
      }
    } finally {
      try { chmodSync(join(fakeHome, "Documents"), 0o700); } catch { /* cleanup */ }
    }
  }, 15_000);

  it("persists and baselines agyErrorAt across held restore so old Bad Gateway errors never resurrect on update (#5613)", async () => {
    let clock = 1_700_000_000_000;
    let latestErr: { at: number; text: string } | null = null;
    const failedIds: string[] = [];
    const agyLauncher: Launcher = (req) => ({
      file: "sh",
      args: ["-c", "echo ready; read end"],
      env: { PATH: "/usr/bin:/bin", AGENTSWITCH_HOOK_TOKEN: req.hookToken },
      hooks: true,
    });

    const a = new TerminalHost({
      launcher: agyLauncher,
      killGraceMs: 300,
      autoRetry: false,
      agyErrorLookMs: 10,
      now: () => clock,
      agyError: () => latestErr,
      failed: (id) => { failedIds.push(id); },
      hold: { holding, dir },
    });
    hosts.push(a);

    const started = await a.spawn({ harness: "agy", cwd: tmpdir(), mode: "bypass", cols: 80, rows: 20 });
    const metaPath = join(dir, started.id, "meta.json");
    const token = (JSON.parse(readFileSync(metaPath, "utf8")) as { hookToken: string }).hookToken;
    // Bind session id and record an old 502 Bad Gateway error during an earlier turn.
    await a.hook(started.id, token, { event: "AgyStatus", payload: { session_id: "agy-sess-1", agent_state: "working", at: clock } });
    clock += 5_000;
    latestErr = { at: clock, text: "Error: HTTP 502 Bad Gateway" };
    await a.hook(started.id, token, { event: "AgyStatus", payload: { session_id: "agy-sess-1", agent_state: "idle", at: clock } });
    expect(a.lastTurn(started.id)).toMatchObject({ ok: false, line: "Error: HTTP 502 Bad Gateway" });

    // Confirm `agyErrorAt` was persisted to meta.json.
    const savedMeta = JSON.parse(readFileSync(metaPath, "utf8")) as { agyErrorAt?: number };
    expect(savedMeta.agyErrorAt).toBe(latestErr.at);

    // Simulate daemon update/restart: old host releases held terminal, new host restores it.
    a.closeAll();
    clock += 60_000;
    const failedAfter: string[] = [];
    const b = new TerminalHost({
      launcher: agyLauncher,
      killGraceMs: 300,
      autoRetry: false,
      agyErrorLookMs: 10,
      now: () => clock,
      agyError: () => latestErr,
      failed: (id) => { failedAfter.push(id); },
      hold: { holding, dir },
    });
    hosts.push(b);
    expect(await b.restore()).toBe(1);
    // An idle status tick after restore must NOT resurrect the historical 502 error.
    await b.hook(started.id, token, { event: "AgyStatus", payload: { session_id: "agy-sess-1", agent_state: "idle", at: clock } });
    await new Promise((r) => setTimeout(r, 30));
    expect(failedAfter).toEqual([]);
    expect(b.lastTurn(started.id)).toBeNull();

    // Also simulate upgrading from a legacy meta.json that had NO `agyErrorAt` field at all.
    b.closeAll();
    const legacyMeta = JSON.parse(readFileSync(metaPath, "utf8")) as Record<string, unknown>;
    delete legacyMeta.agyErrorAt;
    writeFileSync(metaPath, JSON.stringify(legacyMeta));
    clock += 60_000;
    const failedLegacy: string[] = [];
    const c = new TerminalHost({
      launcher: agyLauncher,
      killGraceMs: 300,
      autoRetry: false,
      agyErrorLookMs: 10,
      now: () => clock,
      agyError: () => latestErr,
      failed: (id) => { failedLegacy.push(id); },
      hold: { holding, dir },
    });
    hosts.push(c);
    expect(await c.restore()).toBe(1);
    await c.hook(started.id, token, { event: "AgyStatus", payload: { session_id: "agy-sess-1", agent_state: "idle", at: clock } });
    await new Promise((r) => setTimeout(r, 30));
    expect(failedLegacy).toEqual([]);
    expect(c.lastTurn(started.id)).toBeNull();

    // A genuinely NEW error after restore IS still detected and reported.
    clock += 5_000;
    await c.hook(started.id, token, { event: "AgyStatus", payload: { session_id: "agy-sess-1", agent_state: "working", at: clock } });
    clock += 5_000;
    latestErr = { at: clock, text: "Error: HTTP 503 Service Unavailable" };
    await c.hook(started.id, token, { event: "AgyStatus", payload: { session_id: "agy-sess-1", agent_state: "idle", at: clock } });
    expect(c.lastTurn(started.id)).toMatchObject({ ok: false, line: "Error: HTTP 503 Service Unavailable" });
    expect(failedIds).toEqual([]);

    c.kill(started.id);
  }, 15_000);
});

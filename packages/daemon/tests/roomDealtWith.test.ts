/** What a member was given is dealt with once its turn is over, whichever way it ended and whether or not its session
 *  has the Kit: the terminal its session goes on in next (Restart on New Version, a resume) is not given it again
 *  (lead #4450). A turn that ended with its terminal, unfinished, is: its message waits for the next one. */

import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it } from "vitest";
import { buildDaemon } from "../src/daemon.js";
import type { Launcher, CompanionLink } from "../src/terminals/host.js";
import { TARGETS_PATH } from "./helpers.js";

const closers: (() => unknown)[] = [];
afterEach(async () => { for (const c of closers.splice(0)) await c(); });

// No echo: what is typed in would stand in its input as the user's unsent words.
const launcher: Launcher = () => ({ file: "/bin/sh", args: ["-c", "stty -echo; printf '❯ '; exec /bin/sleep 60"], env: { PATH: "/usr/bin:/bin" }, hooks: true });

/** A room with one member at rest that was given message #1, and has begun its turn. */
async function given(o: { kit: boolean; oc?: boolean; codex?: boolean; early?: boolean }) {
  const links = new Map<string, CompanionLink>();
  const startFake: Launcher = req => {
    const plan = launcher(req);
    if (!o.oc) return plan;
    return { ...plan, companion: {
      start: async () => plan,
      attach(link) { links.set(req.id, link); link.session?.("sess-a"); },
      // `early`: its server tells of the whole turn before it answers that it took the prompt.
      say: async () => {
        if (o.early && !typed.length) { links.get(req.id)!.status("working"); links.get(req.id)!.status("idle"); await new Promise((r) => setTimeout(r, 30)); }
        return true;
      },
      stop() {},
    }};
  };
  const d = buildDaemon({ home: mkdtempSync(join(tmpdir(), "agentswitch-dealt-")), targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { terminalLauncher: startFake });
  closers.push(() => d.close());
  const host = d.terminals!;
  /** The messages typed into a terminal, by the number their envelope names. */
  const typed: string[] = [];
  const say = host.say.bind(host);
  host.say = async (id, text) => { const ok = await say(id, text); if (ok) typed.push(/^\[Room [^\n]*(#\d+)\]/.exec(text)?.[1] ?? text); return ok; };
  const hook = (id: string, event: string, payload: Record<string, unknown> = {}) => host.hook(id, (host as any).sessions.get(id).hookToken, { event, payload: { session_id: "sess-a", ...payload } });
  const send = async (method: string, path: string, body: unknown) => {
    const res = await d.app.request(path, { method, headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    const got = await res.json() as any;
    expect(res.status, JSON.stringify(got)).toBeLessThan(300);
    return got;
  };
  const start = async () => {
    const { id } = await host.spawn({ harness: o.oc ? "opencode" : o.codex ? "codex" : "claude-code", cwd: tmpdir() });
    await expect.poll(() => host.screenTail(id, 20).join("\n")).toContain("❯");
    if (!o.oc) await hook(id, "SessionStart", { source: "startup" });
    return id;
  };
  const a = await start();
  if (o.kit) (await d.app.request("/terminals/room", { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${(host as any).sessions.get(a).hookToken}`, "x-agentswitch-terminal": a }, body: JSON.stringify({ op: "tools" }) }));
  const room = (await send("POST", "/rooms", { name: "r", terminals: [a] })).room.id as string;
  const view = async () => (await (await d.app.request(`/rooms/${room}`)).json()) as any;
  const handle = (await view()).seats.find((s: any) => s.terminal === a).handle as string;
  await send("POST", `/rooms/${room}/messages`, { text: `@${handle} go` });
  const receipt = async (seq = 1) => (await view()).receipts?.[String(seq)]?.[handle] ?? null;
  await expect.poll(() => typed, { timeout: 4000 }).toEqual(["#1"]);
  if (o.early) await expect.poll(receipt).not.toBe("sent");
  else await expect.poll(receipt, { timeout: 4000 }).toBe("delivered");
  if (o.early) { /* over already */ }
  else if (o.oc) links.get(a)!.status("working"); else await hook(a, "UserPromptSubmit", { prompt: "[Room r · #1]" });
  /** Its session goes on in another terminal: what message #1 is there. */
  const goesOn = async () => {
    const b = await start();
    if (o.oc) links.get(b)!.status("working"); else await hook(b, "UserPromptSubmit", { prompt: "busy" });
    host.remove(a);
    await send("POST", `/rooms/${room}/seats/${handle}/terminal`, { terminal: b });
    const left = await receipt();
    // At rest there: what waits for it is given.
    if (o.oc) links.get(b)!.status("idle"); else await hook(b, "Stop", { last_assistant_message: "ok" });
    return left;
  };
  const another = () => send("POST", `/rooms/${room}/messages`, { text: `@${handle} and this` });
  return { a, hook, receipt, goesOn, another, typed, host, links };
}

for (const kit of [true, false]) {
  it(`${kit ? "with" : "without"} the Kit: a turn that ended well`, async () => {
    const { a, hook, receipt, goesOn } = await given({ kit });
    await hook(a, "Stop", { last_assistant_message: "ok" });
    expect(await receipt()).toBeNull();
    expect(await goesOn()).toBeNull();
  }, 20_000);

  it(`${kit ? "with" : "without"} the Kit: a turn the user stopped`, async () => {
    const { a, hook, receipt, goesOn } = await given({ kit });
    await hook(a, "StopCancelled", { reason: "interrupted" });
    expect(await receipt()).toBeNull();
    expect(await goesOn()).toBeNull();
  }, 20_000);

  // One that waits behind it is not taken for dealt with: it is given, once (review #4460).
  it(`${kit ? "with" : "without"} the Kit: the next message, waiting when the turn is over`, async () => {
    const { a, hook, receipt, goesOn, another, typed } = await given({ kit });
    await another();
    await expect.poll(() => receipt(2)).toBe("queued");
    // (A turn that ended well hands it over at once with the Kit; without, and after a stop, it is typed in at rest.)
    if (kit) await hook(a, "StopCancelled", { reason: "interrupted" });
    else expect(await hook(a, "Stop", { last_assistant_message: "ok" })).toBeNull();
    await expect.poll(() => typed, { timeout: 4000 }).toEqual(["#1", "#2"]);
    await expect.poll(() => receipt(2)).toBe("delivered");
    await hook(a, "UserPromptSubmit", { prompt: "[Room r · #2]" });
    await hook(a, "Stop", { last_assistant_message: "ok" });
    await goesOn();
    await new Promise((r) => setTimeout(r, 2500));
    expect(typed).toEqual(["#1", "#2"]);
  }, 30_000);

  it(`${kit ? "with" : "without"} the Kit: a turn cut off with its terminal waits again`, async () => {
    const { goesOn, typed } = await given({ kit });
    expect(["sent", "queued"]).toContain(await goesOn());
    if (!kit) await expect.poll(() => typed, { timeout: 4000 }).toEqual(["#1", "#1"]);
  }, 20_000);
}

for (const kit of [true, false]) {
  it(`${kit ? "with" : "without"} the Kit: a turn that failed, with no retry to follow (review #4467)`, async () => {
    const { a, hook, receipt, goesOn, host } = await given({ kit });
    await hook(a, "StopFailure", { last_assistant_message: "API Error: 400 invalid request" });
    expect(host.lastTurn(a)?.ok).toBe(false);
    expect(await receipt()).toBeNull();
    expect(await goesOn()).toBeNull();
  }, 20_000);
}

it("OpenCode's turn, told by its own server (review #4467)", async () => {
  const { a, receipt, goesOn, links } = await given({ kit: false, oc: true });
  links.get(a)!.status("idle");
  expect(await receipt()).toBeNull();
  expect(await goesOn()).toBeNull();
}, 20_000);

// Its words drawn before it says so, after, and Esc (review #4471).
for (const drawn of ["before", "after", "esc"] as const) {
  it(`Codex's turn it says is over itself: ${drawn === "esc" ? "stopped" : `an error drawn ${drawn}`}`, async () => {
    const { a, receipt, goesOn, host } = await given({ kit: false, codex: true });
    const draw = (text: string) => (host as any).receive((host as any).sessions.get(a), text);
    const row = "\x1b[2J\x1b[H■ 400 Invalid request\r\n─────────\r\n› ";
    if (drawn === "before") { draw(row); await expect.poll(() => host.screenTail(a, 20).join("\n")).toContain("400"); }
    draw(`\x1b]7501;state=${drawn === "esc" ? "idle" : "error"}:app=codex\x07`);
    await expect.poll(() => host.get(a)?.status).toBe("idle");
    if (drawn === "after") draw(row);
    await expect.poll(receipt, { timeout: 4000 }).toBeNull();
    expect(await goesOn()).toBeNull();
  }, 20_000);
}

it("a program that ends in the middle of a turn leaves its message for the next terminal", async () => {
  const { a, receipt, goesOn, host } = await given({ kit: true });
  process.kill((host as any).sessions.get(a).proc.pid, "SIGKILL");
  await expect.poll(() => host.get(a)?.status).toBe("exited");
  expect(await receipt()).not.toBeNull();
  expect(["sent", "queued"]).toContain(await goesOn());
}, 20_000);

it("OpenCode's turn that was over before its server said it took the message (review #4476)", async () => {
  const { receipt, goesOn } = await given({ kit: false, oc: true, early: true });
  expect(await receipt()).toBeNull();
  expect(await goesOn()).toBeNull();
}, 20_000);

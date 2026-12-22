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
const launcher: Launcher = () => ({ file: "/bin/sh", args: ["-c", "stty -echo; printf '❯ \r\n> '; exec /bin/sleep 60"], env: { PATH: "/usr/bin:/bin" }, hooks: true });

/** A room with one member at rest that was given message #1, and has begun its turn. */
async function given(o: { kit: boolean; oc?: boolean; codex?: boolean; agy?: boolean; behind?: boolean; early?: Promise<void> }) {
  const links = new Map<string, CompanionLink>();
  const startFake: Launcher = req => {
    const plan = launcher(req);
    if (!o.oc) return plan;
    return { ...plan, companion: {
      start: async () => plan,
      attach(link) { links.set(req.id, link); link.session?.("sess-a"); },
      // `early`: its server tells of the whole turn before it answers that it took the prompt.
      say: async () => {
        if (o.early && !typed.length) { links.get(req.id)!.status("working"); links.get(req.id)!.status("idle"); await o.early; }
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
    const { id } = await host.spawn({ harness: o.oc ? "opencode" : o.codex ? "codex" : o.agy ? "agy" : "claude-code", cwd: tmpdir() });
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
  if (o.early) await expect.poll(receipt, { timeout: 4000 }).toBeNull();
  else await expect.poll(receipt, { timeout: 4000 }).toBe("delivered");
  if (o.early) { /* over already */ }
  else if (o.oc) { if (!o.behind) links.get(a)!.began!("sess-a"); links.get(a)!.status("working"); }
  else if (o.agy) await hook(a, "AgyStatus", { at: 1, agent_state: "working" });
  else await hook(a, "UserPromptSubmit", { prompt: "[Room r · #1]" });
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

// Its seat still there when the server answers at last, and gone to another terminal by then.
for (const moves of [false, true]) {
  it(`OpenCode's turn that was over before its server said it took the message${moves ? ", its seat moved meanwhile" : ""} (review #4476, #4493)`, async () => {
    let answers = (): void => {};
    const { receipt, goesOn, typed } = await given({ kit: false, oc: true, early: new Promise<void>((r) => { answers = r; }) });
    if (!moves) { answers(); await expect.poll(() => typed).toEqual(["#1"]); }
    expect(await goesOn()).toBeNull();
    await new Promise((r) => setTimeout(r, 2300));
    answers();
    await expect.poll(() => typed).toEqual(["#1"]);
    expect(await receipt()).toBeNull();
  }, 20_000);
}

// The next message is in front of it, its turn not begun: the last turn's end said again is not its end (review #4492).
for (const end of ["Stop", "StopCancelled", "StopFailure"]) {
  it(`${end} said twice does not deal with the message given in between`, async () => {
    const { a, hook, receipt, goesOn, another } = await given({ kit: false });
    const over = () => hook(a, end, { last_assistant_message: end === "StopFailure" ? "API Error: 400 invalid request" : "ok" });
    await over();
    await another();
    await expect.poll(() => receipt(2), { timeout: 4000 }).toBe("delivered");
    await over();
    expect(await receipt(2)).toBe("delivered");
    await goesOn();
    await expect.poll(() => receipt(2), { timeout: 4000 }).toBe("delivered");
  }, 20_000);
}

it("another session's failure on OpenCode's server is not the end of this one's turn (review #4492)", async () => {
  const { a, receipt, links } = await given({ kit: false, oc: true });
  links.get(a)!.failed!("400 invalid request", "sess-other");
  expect(await receipt()).toBe("delivered");
}, 20_000);

// Over between two looks at its server, which never saw it run (review #4502).
for (const how of ["failed", "ended well"]) {
  it(`OpenCode's quick turn that ${how} is over by its server's own word`, async () => {
    const { a, receipt, goesOn, another, links, typed } = await given({ kit: false, oc: true });
    links.get(a)!.status("idle");
    await another();
    await expect.poll(() => receipt(2), { timeout: 4000 }).toBe("delivered");
    links.get(a)!.began!("sess-a");
    if (how === "failed") links.get(a)!.failed!("400 bad request", "sess-a"); else links.get(a)!.ended!("sess-a");
    expect(await receipt(2)).toBeNull();
    await goesOn();
    await new Promise((r) => setTimeout(r, 2300));
    expect(typed).toEqual(["#1", "#2"]);
  }, 20_000);
}

// Its error is found beside its word that it rests, and a retry is to come: not dealt with yet (review #4502).
for (const state of ["idle", "error"]) {
  it(`Antigravity's failed turn that is to be retried, said as ${state}`, async () => {
    const { a, hook, receipt, host } = await given({ kit: false, agy: true });
    (host as any).opts.agyError = () => ({ at: Date.now() + 10, text: "Error: 500 Internal error encountered" });
    await hook(a, "AgyStatus", { at: 2, agent_state: state });
    expect(host.lastTurn(a)?.retrying).toBe(true);
    expect(await receipt()).toBe("delivered");
  }, 20_000);
}

it("Antigravity's turn that ended well, once no error was found after it", async () => {
  const { a, hook, receipt, host } = await given({ kit: false, agy: true });
  (host as any).opts.agyError = () => null;
  await hook(a, "AgyStatus", { at: 2, agent_state: "idle" });
  await expect.poll(receipt, { timeout: 6000 }).toBeNull();
}, 20_000);

// The end of one turn, heard at once, or only when the message after it is in front of the agent or being worked on.
for (const heard of ["at once", "after the next is given", "when the next runs"]) {
  it(`OpenCode's word that a turn ended counts for that turn alone: ${heard} (review #4509)`, async () => {
    const { a, receipt, another, links, host } = await given({ kit: false, oc: true });
    const link = links.get(a)!;
    if (heard === "at once") {
      link.ended!("sess-a");   // no look has seen it rest yet
      expect(await receipt()).toBeNull();
      return;
    }
    link.status("idle");
    await another();
    await expect.poll(() => receipt(2), { timeout: 4000 }).toBe("delivered");
    if (heard === "when the next runs") { link.status("working"); link.failed!("400 late", "sess-a"); expect(host.get(a)?.status).toBe("working"); }
    else link.ended!("sess-a");
    expect(await receipt(2)).toBe("delivered");
    if (heard !== "when the next runs") link.status("working");
    link.began!("sess-a");
    link.ended!("sess-a");
    expect(await receipt(2)).toBeNull();
  }, 20_000);
}

it("OpenCode's events behind the looks: a turn they saw end is not taken for the next when it is heard to begin (review #4515)", async () => {
  const { a, receipt, another, links } = await given({ kit: false, oc: true, behind: true });
  const link = links.get(a)!;
  link.status("idle");
  expect(await receipt()).toBeNull();
  await another();
  await expect.poll(() => receipt(2), { timeout: 4000 }).toBe("delivered");
  link.began!("sess-a");
  link.ended!("sess-a");
  expect(await receipt(2)).toBe("delivered");
  link.began!("sess-a");
  link.ended!("sess-a");
  expect(await receipt(2)).toBeNull();
}, 20_000);

// Its end is held for a late error; what comes first settles it (review #4515).
for (const first of ["the next turn", "a key of the user's"]) {
  it(`Antigravity's turn that ended well is over when ${first} comes before the look for a late error`, async () => {
    const { a, hook, receipt, host } = await given({ kit: false, agy: true });
    (host as any).opts.agyError = () => null;
    await hook(a, "AgyStatus", { at: 2, agent_state: "idle" });
    expect(await receipt()).toBe("delivered");
    if (first === "the next turn") await hook(a, "AgyStatus", { at: 3, agent_state: "working" });
    else host.write(a, "x");
    expect(await receipt()).toBeNull();
  }, 20_000);
}

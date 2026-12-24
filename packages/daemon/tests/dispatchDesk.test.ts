import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { DESK_HANDOFF, DESK_NAME, DEFAULT_INSTRUCTIONS, DispatchDesk, mountDispatchDesk } from "../src/api/dispatchDesk.js";
import { mountSessions } from "../src/api/sessions.js";
import { markRemote } from "../src/core/caller.js";
import type { Ask } from "../src/api/roomOrg.js";
import type { ApiDeps } from "../src/api/shared.js";
import { saveWorkdir } from "../src/files/workdir.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { dissolveRoom, RoomKit } from "../src/rooms/kit.js";
import { RoomStore } from "../src/rooms/store.js";
import { loadTrustedFolders } from "../src/terminals/trustedFolders.js";

/** A service that starts terminals: each start a new id; what was asked kept. */
function fakeTerminals() {
  const terminals = new Map<string, { status: string; harness: string; session?: string }>();
  const asked: { method: string; path: string; body?: unknown }[] = [];
  let n = 0;
  const ask: Ask = async (method, path, body) => {
    asked.push({ method, path, ...(body === undefined ? {} : { body }) });
    const id = decodeURIComponent(path.split("/")[2] ?? "");
    if (method === "POST" && (path === "/terminals" || path === "/terminals/resume")) {
      const b = body as { harness: string; agentSessionId?: string };
      const t = `t${++n}`;
      terminals.set(t, { status: "idle", harness: b.harness, ...(b.agentSessionId ? { session: b.agentSessionId } : {}) });
      return { status: 201, body: { terminal: { id: t, model: "opus" } } };
    }
    if (method === "GET" && path.startsWith("/terminals/")) {
      const t = terminals.get(id);
      return t ? { status: 200, body: { terminal: { id, status: t.status, model: "opus" } } } : { status: 404, body: { error: "not found" } };
    }
    if (method === "DELETE" && path.startsWith("/terminals/")) { const t = terminals.get(id); if (t) t.status = "exited"; return { status: 200, body: { ok: true } }; }
    if (method === "PATCH") return { status: 200, body: {} };
    return { status: 404, body: { error: "no route" } };
  };
  return { ask, asked, terminals };
}

function made() {
  const home = mkdtempSync(join(tmpdir(), "desk-"));
  const work = mkdtempSync(join(tmpdir(), "desk-work-"));
  saveWorkdir(home, work);
  const rooms = new RoomStore(home);
  const fake = fakeTerminals();
  const desk = new DispatchDesk({ home, rooms, ask: fake.ask });
  return { home, work, rooms, desk, ...fake };
}

describe("the new dispatch: a session at the 调度台 (2026-11-24)", () => {
  it("is off until turned on; on, it gets its folder, its instructions, a trusted folder, the desk room and a seat as admin", async () => {
    const { home, work, rooms, desk, asked } = made();
    expect((await desk.status()).settings).toMatchObject({ on: false, agent: "claude-code", mode: "bypass", maxStarted: 8 });
    const s = await desk.apply({ ...desk.settings(), on: true, agent: "codex", model: "gpt-6-sol" });
    expect(s.folder).toBe(join(work, "Dispatch"));
    expect(readFileSync(join(work, "Dispatch", "AGENTS.md"), "utf8")).toContain("你是 AgentSwitch 的调度");
    expect(readFileSync(join(work, "Dispatch", "CLAUDE.md"), "utf8")).toBe("@AGENTS.md\n");
    expect(loadTrustedFolders(home)).toContain(join(work, "Dispatch"));
    expect(asked.find((a) => a.path === "/terminals")?.body).toEqual({ harness: "codex", cwd: join(work, "Dispatch"), mode: "bypass", model: "gpt-6-sol" });
    const room = rooms.get(s.room!);
    expect(room).toMatchObject({ name: DESK_NAME, desk: true });
    expect(room.seats.find((x) => x.kind === "session")).toMatchObject({ handle: "dispatch", terminal: "t1", canAdd: true });
    expect(s.terminal).toMatchObject({ id: "t1", status: "idle" });
    expect(desk.limitOf("t1")).toBe(8);
    expect(desk.limitOf("t9")).toBeNull();
    // Already running: nothing started again.
    await desk.ensure();
    expect(asked.filter((a) => a.method === "POST").length).toBe(1);
  });

  it("gives what the user says at the desk to the dispatch, named or not", async () => {
    const { rooms, desk } = made();
    const s = await desk.apply({ ...desk.settings(), on: true });
    expect(rooms.post(s.room!, { from: "you", text: "把登录改成新接口" }).to).toEqual(["dispatch"]);
  });

  it("resumes the same conversation when it ended, and is stopped when turned off", async () => {
    const { rooms, desk, asked, terminals } = made();
    const s = await desk.apply({ ...desk.settings(), on: true });
    rooms.note(s.room!, "dispatch", { id: "sess-1", cwd: s.folder });
    terminals.get("t1")!.status = "exited";
    await desk.ensure();
    expect(asked.filter((a) => a.path === "/terminals/resume").at(-1)?.body).toMatchObject({ agentSessionId: "sess-1" });
    expect(rooms.get(s.room!).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t2");
    await desk.apply({ ...desk.settings(), on: false });
    expect(terminals.get("t2")!.status).toBe("exited");
  });

  it("replaced: the old one is asked for its handover at the desk, leaves once it is written, and a new one starts", async () => {
    const { rooms, desk, work, asked, terminals } = made();
    const s = await desk.apply({ ...desk.settings(), on: true });
    const kept = { ...DESK_HANDOFF };
    Object.assign(DESK_HANDOFF, { waitMs: 2000, pollMs: 20 });
    try {
      const going = desk.replace();
      await new Promise((r) => setTimeout(r, 50));
      expect(rooms.last(s.room!)).toMatchObject({ from: "you", to: ["dispatch"] });
      expect(rooms.last(s.room!)!.text).toContain("〔交接〕");
      writeFileSync(join(work, "Dispatch", "handoff.md"), "在管：登录重构");
      await going;
    } finally { Object.assign(DESK_HANDOFF, kept); }
    expect(terminals.get("t1")!.status).toBe("exited");
    expect(asked.filter((a) => a.path === "/terminals").length).toBe(2);
    const seats = rooms.get(s.room!).seats.filter((x) => x.kind === "session");
    expect(seats.find((x) => x.left === undefined)?.terminal).toBe("t2");
    expect(existsSync(join(work, "Dispatch", "handoff.md"))).toBe(true);
  });

  it("is set over the API; the instructions are read and written", async () => {
    const { desk, rooms } = made();
    const app = new Hono();
    mountDispatchDesk(app, { dispatchDesk: desk, rooms } as unknown as ApiDeps);
    const put = await app.request("/dispatch/desk", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ agent: "opencode", maxStarted: 6 }) });
    expect(put.status).toBe(200);
    expect(desk.settings()).toMatchObject({ on: false, agent: "opencode", maxStarted: 6 });
    expect((await app.request("/dispatch/desk", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ mode: "yolo" }) })).status).toBe(400);
    const w = await app.request("/dispatch/desk/instructions", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ text: "# 我的规矩" }) });
    expect((await w.json() as { text: string }).text).toBe("# 我的规矩");
    expect((await app.request("/dispatch/desk/replace", { method: "POST" })).status).toBe(409);
  });

  it("starts a fresh session instead of resuming another agent's session id when the configured agent changed (#4996)", async () => {
    const { rooms, desk, asked, terminals } = made();
    const s = await desk.apply({ ...desk.settings(), on: true, agent: "claude-code" });
    rooms.note(s.room!, "dispatch", { id: "claude-sess-1", cwd: s.folder });
    terminals.get("t1")!.status = "exited";
    // Switch agent without calling replace(), then trigger ensure() via apply().
    const next = await desk.apply({ ...desk.settings(), on: true, agent: "agy", model: null });
    expect(asked.filter((a) => a.path === "/terminals/resume")).toHaveLength(0);
    expect(asked.filter((a) => a.path === "/terminals")).toHaveLength(2);
    expect(asked.filter((a) => a.path === "/terminals").at(-1)?.body).toMatchObject({ harness: "agy" });
    expect(next.terminal).toMatchObject({ id: "t2", status: "idle" });
    const liveSeats = rooms.get(s.room!).seats.filter((x) => x.kind === "session" && x.left === undefined);
    expect(liveSeats).toHaveLength(1);
    expect(liveSeats[0]).toMatchObject({ terminal: "t2", was: { agent: "agy" } });
  });

  it("allows another paired node to read/write instructions and replace, while refusing phones (#5053)", async () => {
    const { desk, rooms } = made();
    const app = new Hono();
    mountDispatchDesk(app, { dispatchDesk: desk, rooms } as unknown as ApiDeps);
    const phone = markRemote({}, { deviceId: "iphone-1", platform: "ios" });
    const mac = markRemote({}, { deviceId: "mac-2", platform: "macos" });

    expect((await app.request("/dispatch/desk/instructions", {}, phone)).status).toBe(403);
    expect((await app.request("/dispatch/desk/instructions", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ text: "no" }) }, phone)).status).toBe(403);
    expect((await app.request("/dispatch/desk/replace", { method: "POST" }, phone)).status).toBe(403);

    expect((await app.request("/dispatch/desk/instructions", {}, mac)).status).toBe(200);
    const w = await app.request("/dispatch/desk/instructions", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ text: "# 远端规矩" }) }, mac);
    expect(w.status).toBe(200);
    expect((await w.json() as { text: string }).text).toBe("# 远端规矩");
    expect((await app.request("/dispatch/desk/replace", { method: "POST" }, mac)).status).toBe(409);
  });

  it("supports default role naming on add, keeps seat on end without consuming active quota, and deletes room-owned sessions on auto-dissolve (#5331)", async () => {
    const { home, rooms } = made();
    expect(DEFAULT_INSTRUCTIONS).toContain("小任务优先开 Topic");
    expect(DEFAULT_INSTRUCTIONS).toContain("默认按职责给成员改名");
    expect(DEFAULT_INSTRUCTIONS).toContain("一并结束并删除会话记录");

    const liveState = new Map<string, { state: "idle" | "exited"; name: string; agent: string }>();
    liveState.set("disp", { state: "idle", name: "Dispatch", agent: "claude-code" });
    const renamed: [string, string][] = [];
    const stopped: [string, boolean][] = [];
    const deletedSessions: [string, string][] = [];
    let seq = 0;

    const kit = new RoomKit({
      store: rooms,
      kitWaitMs: 0,
      seat: (t) => {
        const s = liveState.get(t);
        if (!s) return null;
        return { state: s.state, card: { agent: s.agent, name: s.name, cwd: home, model: "opus", profile: null } } as never;
      },
      delivery: { look: () => undefined, waiterState: () => "none" } as unknown as RoomDelivery,
      org: () => ({
        profiles: async () => [],
        models: async () => ({}),
        sessions: async () => ({ running: [], resumable: [] }),
        check: async () => ({ status: "ok", checkedAt: 0, message: "ok" }),
        start: async (req) => {
          const id = `h${++seq}`;
          liveState.set(id, { state: "idle", name: "Worktop", agent: req.agent });
          return id;
        },
        resume: async (req) => {
          const id = `h${++seq}`;
          liveState.set(id, { state: "idle", name: "Worktop", agent: req.agent });
          return { id };
        },
        rename: async (t, name) => { renamed.push([t, name]); },
        stop: async (t, transcript = false) => {
          stopped.push([t, transcript]);
          const s = liveState.get(t);
          if (!s || s.state === "exited") return false;
          // Simulate resumed terminal returning 409 on ?transcript=1
          if (transcript && t === "h4") return false;
          s.state = "exited";
          return true;
        },
        deleteSession: async (agent, sessionId) => { deletedSessions.push([agent, sessionId]); return true; },
      }),
    });

    const room = rooms.create({ name: "Temp Audit", topic: "Check heat" });
    rooms.seat(room.id, { terminal: "disp", was: { agent: "claude-code", name: "Dispatch", cwd: home, model: "opus", profile: null }, canAdd: true });
    // 1. Add fresh helper with role `name` (including leading @): stripped and renamed in room and terminal.
    const added1 = await kit.call("disp", "room_admin", { action: "add", room: room.id, agent: "claude-code", cwd: home, name: "@heat-audit" });
    expect(added1.isError).toBeUndefined();
    expect(added1.text).toContain("@heat-audit");
    expect(renamed).toContainEqual(["h1", "heat-audit"]);
    rooms.note(room.id, "heat-audit", { id: "sess-fresh-ended", cwd: home });

    // 2. End helper: terminal stops, seat stays in room (left === undefined), and active quota drops back to 0.
    const ended1 = await kit.call("disp", "room_admin", { action: "end", room: room.id, handle: "heat-audit" });
    expect(ended1.isError).toBeUndefined();
    expect(ended1.text).toContain("stays in");
    expect(rooms.get(room.id).seats.find((s) => s.handle === "heat-audit")?.left).toBeUndefined();
    expect(rooms.startedBy("disp", (t) => liveState.get(t)?.state !== "exited")).toBe(0);

    // 3. Add second fresh helper (stays running), third preexisting resumed helper (must NOT have transcript deleted),
    // and fourth fresh helper that was ended then resumed inside the room (simulating 409 on ?transcript=1).
    await kit.call("disp", "room_admin", { action: "add", room: room.id, agent: "codex", cwd: home, name: "live-helper" });
    rooms.note(room.id, "live-helper", { id: "sess-fresh-live", cwd: home });

    await kit.call("disp", "room_admin", { action: "add", room: room.id, agent: "claude-code", cwd: home, resume: "user-old-sess", name: "old-helper" });
    rooms.note(room.id, "old-helper", { id: "user-old-sess", cwd: home });

    await kit.call("disp", "room_admin", { action: "add", room: room.id, agent: "agy", cwd: home, name: "resumed-own" });
    rooms.note(room.id, "resumed-own", { id: "sess-resumed-own", cwd: home });

    // User-owned seat in room must never be stopped or deleted.
    liveState.set("u1", { state: "idle", name: "UserTerm", agent: "claude-code" });
    rooms.seat(room.id, { terminal: "u1", was: { agent: "claude-code", name: "UserTerm", cwd: home, model: "opus", profile: null }, byAgent: false });
    rooms.note(room.id, "userterm", { id: "user-own-sess", cwd: home });

    // 4. SQLite reload preserves `preexisting: true` so resumed user conversations stay protected across restarts (#5345).
    const reloaded = new RoomStore(home);
    const reloadedTargets = reloaded.startedSeatsFor(room.id);
    expect(reloadedTargets.find((t) => t.session?.id === "user-old-sess")?.ownSession).toBe(false);
    expect(reloadedTargets.find((t) => t.session?.id === "sess-fresh-ended")?.ownSession).toBe(true);

    // 5. `room_admin delete` refuses preexisting seats, deletes already-ended fresh seats, and stops+deletes resumed fresh seats (#5345).
    const delPre = await kit.call("disp", "room_admin", { action: "delete", room: room.id, handle: "old-helper" });
    expect(delPre.isError).toBe(true);
    expect(delPre.text).toContain("existing conversation");

    const delEnded = await kit.call("disp", "room_admin", { action: "add", room: room.id, agent: "claude-code", cwd: home, name: "end-then-del" });
    expect(delEnded.isError).toBeUndefined();
    rooms.note(room.id, "end-then-del", { id: "sess-end-del", cwd: home });
    expect((await kit.call("disp", "room_admin", { action: "end", room: room.id, handle: "end-then-del" })).isError).toBeUndefined();
    const afterEndDel = await kit.call("disp", "room_admin", { action: "delete", room: room.id, handle: "end-then-del" });
    expect(afterEndDel.isError).toBeUndefined();
    expect(deletedSessions).toContainEqual(["claude-code", "sess-end-del"]);

    // Fresh helper ended then resumed (new terminal h4-like 409 on ?transcript=1), then `room_admin delete` stops with wait=true and deletes session.
    const stopCalls: [string, boolean, boolean][] = [];
    const kit2 = new RoomKit({
      store: rooms,
      kitWaitMs: 0,
      seat: (t) => {
        const s = liveState.get(t);
        return s ? { state: s.state, card: { agent: s.agent, name: s.name, cwd: home, model: "opus", profile: null } } as never : null;
      },
      delivery: { look: () => undefined, waiterState: () => "none" } as unknown as RoomDelivery,
      org: () => ({
        profiles: async () => [], models: async () => ({}), sessions: async () => ({ running: [], resumable: [] }), check: async () => ({ status: "ok", checkedAt: 0, message: "ok" }),
        start: async (req) => { const id = `h${++seq}`; liveState.set(id, { state: "idle", name: "Worktop", agent: req.agent }); return id; },
        resume: async (req) => { const id = `h${++seq}`; liveState.set(id, { state: "idle", name: "Worktop", agent: req.agent }); return { id }; },
        rename: async () => undefined,
        stop: async (t, transcript = false, wait = false) => {
          stopCalls.push([t, transcript, wait]);
          const s = liveState.get(t);
          if (!s || s.state === "exited") return false;
          if (transcript) return false; // simulate 409 on resumed terminal
          s.state = "exited";
          return true;
        },
        deleteSession: async (agent, id) => { deletedSessions.push([agent, id]); return true; },
      }),
    });
    await kit2.call("disp", "room_admin", { action: "add", room: room.id, agent: "codex", cwd: home, name: "resumed-del" });
    rooms.note(room.id, "resumed-del", { id: "sess-resumed-del", cwd: home });
    const termResumed = rooms.get(room.id).seats.find((s) => s.handle === "resumed-del")!.terminal!;
    const delResumed = await kit2.call("disp", "room_admin", { action: "delete", room: room.id, handle: "resumed-del" });
    expect(delResumed.isError).toBeUndefined();
    expect(stopCalls).toEqual([[termResumed, true, false], [termResumed, false, true]]);
    expect(liveState.get(termResumed)!.state).toBe("exited");
    expect(deletedSessions).toContainEqual(["codex", "sess-resumed-del"]);
    deletedSessions.length = 0;

    // 6. Auto-dissolve (`deleteSessions: true`):
    // - h1 (fresh, already ended): deletes `sess-fresh-ended` via deleteSession
    // - h2 (fresh, live): stopped with transcript=true
    // - h3 (preexisting resumed): stopped with transcript=false, session NOT deleted
    // - h4 (fresh, ?transcript=1 returns false): stopped with transcript=false, wait=true + `sess-resumed-own` deleted
    // - u1 (user seat): untouched
    const dissolveStops: [string, boolean, boolean][] = [];
    await dissolveRoom(
      rooms,
      async (t, transcript = false, wait = false) => {
        dissolveStops.push([t, transcript, wait]);
        const s = liveState.get(t);
        if (!s || s.state === "exited") return false;
        if (transcript && t === "h4") return false;
        s.state = "exited";
        return true;
      },
      room.id,
      { deleteSessions: true, deleteSession: async (agent, id) => { deletedSessions.push([agent, id]); return true; } },
    );

    expect(dissolveStops).toContainEqual(["h2", true, false]);
    expect(dissolveStops).toContainEqual(["h3", false, false]);
    expect(dissolveStops).toContainEqual(["h4", true, false]);
    expect(dissolveStops).toContainEqual(["h4", false, true]);
    expect(dissolveStops.some(([t]) => t === "u1")).toBe(false);
    expect(deletedSessions).toEqual([
      ["claude-code", "sess-fresh-ended"],
      ["agy", "sess-resumed-own"],
    ]);

    // 7. Local `?owned=1` lets recently-active opencode/pi session delete right after terminal removal, while remote ignores `owned=1` (#5345).
    const sessApp = new Hono();
    const removedIds: string[] = [];
    mountSessions(sessApp, {
      sessions: {
        find: (h: string, id: string) => (h === "opencode" && id === "oc-1" ? { id, harness: "opencode", active: true } : null),
        remove: async (_h: string, id: string) => { removedIds.push(id); return { removed: [id], failed: [] }; },
      },
      terminals: { host: { list: () => [] }, elsewhere: async () => null },
    } as unknown as ApiDeps);
    expect((await sessApp.request("/sessions/opencode/oc-1", { method: "DELETE" })).status).toBe(409);
    expect((await sessApp.request("/sessions/opencode/oc-1?owned=1", { method: "DELETE" }, markRemote({}, { deviceId: "n1", role: "node" }))).status).toBe(409);
    expect((await sessApp.request("/sessions/opencode/oc-1?owned=1", { method: "DELETE" })).status).toBe(200);
    expect(removedIds).toEqual(["oc-1"]);
  });

  it("keeps a single @dispatch handle across replace, agent switch, and failed replace without creating dispatch-2 (#5471)", async () => {
    const { home, rooms, desk, work, asked, terminals } = made();
    const s = await desk.apply({ ...desk.settings(), on: true, agent: "claude-code" });
    const roomId = s.room!;
    rooms.note(roomId, "dispatch", { id: "sess-1", cwd: s.folder });
    rooms.noteQuiet(roomId, "dispatch", true);
    rooms.setAvatar("t1", { classic: { kind: "emoji", id: "e1", emoji: "🦊", bg: 0 } });
    const m1 = rooms.post(roomId, { from: "dispatch", text: "第一任调度汇报" });
    expect(m1.from).toBe("dispatch");
    const faceBefore = rooms.get(roomId).seats.find((x) => x.handle === "dispatch")!.face;

    // 1. Replace twice: historical messages keep `from: "dispatch"`, only one dispatch seat exists, avatar stays, old session/quietSeen reset.
    const kept = { ...DESK_HANDOFF };
    Object.assign(DESK_HANDOFF, { waitMs: 40, pollMs: 10 });
    try {
      await desk.replace();
      const after1 = rooms.get(roomId);
      const sessionSeats1 = after1.seats.filter((x) => x.kind === "session");
      expect(sessionSeats1).toHaveLength(1);
      expect(sessionSeats1[0]).toMatchObject({ handle: "dispatch", terminal: "t2", face: faceBefore });
      expect(sessionSeats1[0]!.left).toBeUndefined();
      expect(sessionSeats1[0]!.session).toBeUndefined();
      expect(sessionSeats1[0]!.quietSeen).toBeUndefined();
      expect(rooms.avatarOf(sessionSeats1[0]!)).toMatchObject({ classic: { id: "e1" } });
      expect(rooms.messages(roomId).find((m) => m.seq === m1.seq)?.from).toBe("dispatch");

      // Post from second dispatch, switch agent via settings + replace again.
      rooms.note(roomId, "dispatch", { id: "sess-2", cwd: s.folder });
      const m2 = rooms.post(roomId, { from: "dispatch", text: "第二任调度汇报" });
      await desk.apply({ ...desk.settings(), on: true, agent: "codex" });
      await desk.replace();
      const after2 = rooms.get(roomId);
      const sessionSeats2 = after2.seats.filter((x) => x.kind === "session");
      expect(sessionSeats2).toHaveLength(1);
      expect(sessionSeats2[0]).toMatchObject({ handle: "dispatch", terminal: "t3", was: { agent: "codex" } });
      expect(rooms.messages(roomId).find((m) => m.seq === m1.seq)?.from).toBe("dispatch");
      expect(rooms.messages(roomId).find((m) => m.seq === m2.seq)?.from).toBe("dispatch");
      expect(rooms.get(roomId).seats.some((x) => x.handle.startsWith("dispatch-"))).toBe(false);
    } finally { Object.assign(DESK_HANDOFF, kept); }

    // 2. Agent switch after stop (`!sameAgent` in `ensureOnce`) also keeps one `@dispatch` seat and history.
    rooms.note(roomId, "dispatch", { id: "codex-sess-3", cwd: s.folder });
    terminals.get("t3")!.status = "exited";
    await desk.apply({ ...desk.settings(), on: true, agent: "agy" });
    const afterSwitch = rooms.get(roomId);
    expect(afterSwitch.seats.filter((x) => x.kind === "session")).toHaveLength(1);
    expect(afterSwitch.seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t4");
    expect(rooms.messages(roomId).find((m) => m.seq === m1.seq)?.from).toBe("dispatch");

    // 3. Failed replace clears old session/terminal without unseating; subsequent retry starts fresh (not resuming old session) and never creates dispatch-2.
    let failNextStart = true;
    const baseAsk = made();
    const failingAsk: Ask = async (method, path, body) => {
      if (method === "POST" && path === "/terminals" && failNextStart) {
        failNextStart = false;
        return { status: 500, body: { error: "boom" } };
      }
      return baseAsk.ask(method, path, body);
    };
    const desk2 = new DispatchDesk({ home: baseAsk.home, rooms: baseAsk.rooms, ask: failingAsk });
    const s2 = await desk2.apply({ ...desk2.settings(), on: true });
    // First apply failed on t1; retry succeeds.
    expect(s2.terminal).toBeNull();
    const s2ok = await desk2.apply({ ...desk2.settings(), on: true });
    expect(s2ok.terminal?.id).toBe("t1");
    baseAsk.rooms.note(s2ok.room!, "dispatch", { id: "old-sess-must-not-resume", cwd: s2ok.folder });
    failNextStart = true;
    Object.assign(DESK_HANDOFF, { waitMs: 20, pollMs: 10 });
    try {
      await desk2.replace();
    } finally { Object.assign(DESK_HANDOFF, kept); }
    const midSeat = baseAsk.rooms.get(s2ok.room!).seats.find((x) => x.handle === "dispatch");
    expect(midSeat?.left).toBeUndefined();
    expect(midSeat?.session).toBeUndefined();
    expect(midSeat?.terminal).toBeUndefined();
    await desk2.ensure();
    expect(baseAsk.asked.filter((a) => a.path === "/terminals/resume")).toHaveLength(0);
    expect(baseAsk.rooms.get(s2ok.room!).seats.filter((x) => x.kind === "session")).toHaveLength(1);
    expect(baseAsk.rooms.get(s2ok.room!).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t2");

    // 4. Reload migration merges pre-existing departed `dispatch-2` / `dispatch-3` in a desk room back into `dispatch` without touching normal rooms.
    const migHome = mkdtempSync(join(tmpdir(), "desk-mig-"));
    const migStore = new RoomStore(migHome);
    const deskRoom = migStore.create({ name: DESK_NAME, topic: "t", desk: true });
    migStore.seat(deskRoom.id, { terminal: "old1", was: { agent: "claude-code", name: "dispatch", cwd: work, model: null, profile: null }, canAdd: true });
    const oldMsg1 = migStore.post(deskRoom.id, { from: "dispatch", text: "旧第一任消息" });
    migStore.count(deskRoom.id, "dispatch", { wakes: 2, chars: 10, calls: 1 });
    migStore.unseat(deskRoom.id, "dispatch");
    migStore.seat(deskRoom.id, { terminal: "old2", was: { agent: "codex", name: "dispatch", cwd: work, model: null, profile: null }, canAdd: true });
    const oldMsg2 = migStore.post(deskRoom.id, { from: "dispatch", text: "旧第二任消息" });
    migStore.count(deskRoom.id, "dispatch", { wakes: 3, chars: 20, calls: 2 });
    migStore.unseat(deskRoom.id, "dispatch");
    migStore.seat(deskRoom.id, { terminal: "cur3", was: { agent: "agy", name: "dispatch", cwd: work, model: null, profile: null }, canAdd: true });
    const curMsg = migStore.post(deskRoom.id, { from: "dispatch", text: "现任消息" });
    migStore.count(deskRoom.id, "dispatch", { wakes: 1, chars: 5, calls: 1 });
    // Persist in-memory stats via a save.
    migStore.update(deskRoom.id, { topic: "t2" });
    expect(migStore.get(deskRoom.id).seats.map((x) => x.handle).sort()).toEqual(["dispatch", "dispatch-2", "dispatch-3", "you"]);

    // Non-desk room with departed dispatch-2 must remain untouched (preserves user #409).
    const normalRoom = migStore.create({ name: "Normal", topic: "n" });
    migStore.seat(normalRoom.id, { terminal: "n1", was: { agent: "claude-code", name: "dispatch", cwd: work, model: null, profile: null }, canAdd: true });
    migStore.post(normalRoom.id, { from: "dispatch", text: "普通群旧人" });
    migStore.unseat(normalRoom.id, "dispatch");
    migStore.seat(normalRoom.id, { terminal: "n2", was: { agent: "codex", name: "dispatch", cwd: work, model: null, profile: null }, canAdd: true });
    expect(migStore.get(normalRoom.id).seats.map((x) => x.handle).sort()).toEqual(["dispatch", "dispatch-2", "you"]);

    const healed = new RoomStore(migHome);
    const healedDesk = healed.get(deskRoom.id);
    expect(healedDesk.seats.map((x) => x.handle).sort()).toEqual(["dispatch", "you"]);
    expect(healed.messages(deskRoom.id).find((m) => m.seq === oldMsg1.seq)?.from).toBe("dispatch");
    expect(healed.messages(deskRoom.id).find((m) => m.seq === oldMsg2.seq)?.from).toBe("dispatch");
    expect(healed.messages(deskRoom.id).find((m) => m.seq === curMsg.seq)?.from).toBe("dispatch");
    expect(healedDesk.stats.dispatch).toMatchObject({ wakes: 6, posts: 3, chars: 35, calls: 4 });
    expect(healedDesk.stats["dispatch-2"]).toBeUndefined();
    expect(healedDesk.stats["dispatch-3"]).toBeUndefined();
    // Normal room untouched.
    expect(healed.get(normalRoom.id).seats.map((x) => x.handle).sort()).toEqual(["dispatch", "dispatch-2", "you"]);
    // Reload again from SQLite to confirm persistence.
    const reloaded = new RoomStore(migHome);
    expect(reloaded.get(deskRoom.id).seats.map((x) => x.handle).sort()).toEqual(["dispatch", "you"]);
    expect(reloaded.messages(deskRoom.id).every((m) => m.from === "dispatch" || m.from === "you")).toBe(true);

    // 5. Reviving a previously unseated `@dispatch` seat in a desk room does not create `dispatch-2`.
    reloaded.unseat(deskRoom.id, "dispatch");
    saveWorkdir(migHome, work);
    const migFake = fakeTerminals();
    const migDesk = new DispatchDesk({ home: migHome, rooms: reloaded, ask: migFake.ask });
    await migDesk.apply({ ...migDesk.settings(), on: true });
    expect(reloaded.get(deskRoom.id).seats.map((x) => x.handle).sort()).toEqual(["dispatch", "you"]);
    expect(reloaded.get(deskRoom.id).seats.find((x) => x.handle === "dispatch")?.left).toBeUndefined();
    expect(reloaded.messages(deskRoom.id).every((m) => m.from === "dispatch" || m.from === "you")).toBe(true);

    // 6. Legacy non-desk rooms (`byDesk` with active `dispatch-2` beside ended `dispatch`, and ordinary room where
    // Dispatch left & rejoined) are also healed into a single `@dispatch` on load (#5474).
    const oldHome = mkdtempSync(join(tmpdir(), "desk-old-rooms-"));
    const oldStore = new RoomStore(oldHome);
    const dispatchCwd = join(work, "Dispatch");
    const byDeskRoom = oldStore.create({ name: "Proj", topic: "p", byDesk: true });
    oldStore.seat(byDeskRoom.id, { terminal: "old-d1", was: { agent: "claude-code", name: "dispatch", cwd: dispatchCwd, model: null, profile: null }, canAdd: true });
    const bm1 = oldStore.post(byDeskRoom.id, { from: "dispatch", text: "旧调度建群消息" });
    // Simulate new dispatch joining as `dispatch-2` beside ended `dispatch`
    oldStore.seat(byDeskRoom.id, { terminal: "new-d2", was: { agent: "agy", name: "dispatch", cwd: dispatchCwd, model: null, profile: null }, canAdd: false });
    const bm2 = oldStore.post(byDeskRoom.id, { from: "dispatch-2", text: "新调度补位消息" });
    expect(oldStore.get(byDeskRoom.id).seats.map((x) => x.handle).sort()).toEqual(["dispatch", "dispatch-2", "you"]);

    const joinedRoom = oldStore.create({ name: "Dev", topic: "d" });
    oldStore.seat(joinedRoom.id, { terminal: "old-d1", was: { agent: "claude-code", name: "dispatch", cwd: dispatchCwd, model: null, profile: null }, canAdd: false });
    const jm1 = oldStore.post(joinedRoom.id, { from: "dispatch", text: "旧调度插话" });
    oldStore.unseat(joinedRoom.id, "dispatch");
    oldStore.seat(joinedRoom.id, { terminal: "new-d2", was: { agent: "agy", name: "dispatch", cwd: dispatchCwd, model: null, profile: null }, canAdd: false });
    const jm2 = oldStore.post(joinedRoom.id, { from: "dispatch", text: "新调度插话" });
    expect(oldStore.get(joinedRoom.id).seats.map((x) => x.handle).sort()).toEqual(["dispatch", "dispatch-2", "you"]);

    const healedOld = new RoomStore(oldHome);
    expect(healedOld.get(byDeskRoom.id).seats.map((x) => x.handle).sort()).toEqual(["dispatch", "you"]);
    expect(healedOld.get(byDeskRoom.id).seats.find((x) => x.handle === "dispatch")).toMatchObject({ terminal: "new-d2", canAdd: true });
    expect(healedOld.messages(byDeskRoom.id).find((m) => m.seq === bm1.seq)?.from).toBe("dispatch");
    expect(healedOld.messages(byDeskRoom.id).find((m) => m.seq === bm2.seq)?.from).toBe("dispatch");
    expect(healedOld.get(joinedRoom.id).seats.map((x) => x.handle).sort()).toEqual(["dispatch", "you"]);
    expect(healedOld.get(joinedRoom.id).seats.find((x) => x.handle === "dispatch")).toMatchObject({ terminal: "new-d2", canAdd: false });
    expect(healedOld.messages(joinedRoom.id).find((m) => m.seq === jm1.seq)?.from).toBe("dispatch");
    expect(healedOld.messages(joinedRoom.id).find((m) => m.seq === jm2.seq)?.from).toBe("dispatch");

    // 7. Replacing Dispatch carries `@dispatch` over into `byDesk` rooms, and `room_admin join` reuses departed/ended `@dispatch` in place.
    const prop = made();
    const ps = await prop.desk.apply({ ...prop.desk.settings(), on: true, agent: "claude-code" });
    const propProject = prop.rooms.create({ name: "Sub", topic: "s", byDesk: true });
    prop.rooms.seat(propProject.id, { terminal: "t1", was: { agent: "claude-code", name: "dispatch", cwd: ps.folder, model: null, profile: null }, canAdd: true });
    const pm1 = prop.rooms.post(propProject.id, { from: "dispatch", text: "子群原调度" });
    Object.assign(DESK_HANDOFF, { waitMs: 20, pollMs: 10 });
    try {
      await prop.desk.replace();
    } finally { Object.assign(DESK_HANDOFF, kept); }
    expect(prop.rooms.get(propProject.id).seats.filter((x) => x.kind === "session")).toHaveLength(1);
    expect(prop.rooms.get(propProject.id).seats.find((x) => x.handle === "dispatch")).toMatchObject({ terminal: "t2", canAdd: true });
    expect(prop.rooms.messages(propProject.id).find((m) => m.seq === pm1.seq)?.from).toBe("dispatch");

    // `room_admin leave` then `join` by the replaced dispatch rebinds `@dispatch` in place without creating `dispatch-2`.
    const visitRoom = prop.rooms.create({ name: "Visit", topic: "v" });
    prop.rooms.seat(visitRoom.id, { terminal: "t1", was: { agent: "claude-code", name: "dispatch", cwd: ps.folder, model: null, profile: null }, canAdd: false });
    const vm1 = prop.rooms.post(visitRoom.id, { from: "dispatch", text: "离开前的话" });
    prop.rooms.unseat(visitRoom.id, "dispatch");
    const joinKit = new RoomKit({
      store: prop.rooms,
      kitWaitMs: 0,
      seat: (t) => (t === "t2" ? { state: "idle", card: { agent: "claude-code", name: "dispatch", cwd: ps.folder, model: "opus", profile: null } } as never : null),
      delivery: { look: () => undefined, waiterState: () => "none" } as unknown as RoomDelivery,
      org: () => ({} as never),
    });
    const joinedRes = await joinKit.call("t2", "room_admin", { action: "join", room: visitRoom.id });
    expect(joinedRes.isError).toBeUndefined();
    expect(joinedRes.text).toContain("as @dispatch, a member");
    expect(prop.rooms.get(visitRoom.id).seats.map((x) => x.handle).sort()).toEqual(["dispatch", "you"]);
    expect(prop.rooms.get(visitRoom.id).seats.find((x) => x.handle === "dispatch")).toMatchObject({ terminal: "t2", canAdd: false });
    expect(prop.rooms.messages(visitRoom.id).find((m) => m.seq === vm1.seq)?.from).toBe("dispatch");

    // Security check: `room_admin join` must NOT inherit `canAdd: true` from an unrelated kicked admin named `dispatch`.
    const alienRoom = prop.rooms.create({ name: "Alien", topic: "a" });
    prop.rooms.seat(alienRoom.id, { terminal: "alien1", was: { agent: "claude-code", name: "dispatch", cwd: "/tmp/other-project", model: null, profile: null }, canAdd: true });
    prop.rooms.unseat(alienRoom.id, "dispatch");
    const alienJoin = await joinKit.call("t2", "room_admin", { action: "join", room: alienRoom.id });
    expect(alienJoin.isError).toBeUndefined();
    expect(prop.rooms.get(alienRoom.id).seats.find((x) => x.terminal === "t2")?.canAdd).toBe(false);

    expect(asked.filter((a) => a.path === "/terminals").length).toBeGreaterThanOrEqual(4);
    expect(existsSync(join(home, "rooms.db"))).toBe(true);
  });
});

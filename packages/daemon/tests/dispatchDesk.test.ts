import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { DESK_HANDOFF, DESK_NAME, DEFAULT_INSTRUCTIONS, DispatchDesk, isLegacyDefaultInstructions, mountDispatchDesk } from "../src/api/dispatchDesk.js";
import { mountRooms, seatLive } from "../src/api/rooms.js";
import { mountSessions } from "../src/api/sessions.js";
import { markRemote } from "../src/core/caller.js";
import type { Ask } from "../src/api/roomOrg.js";
import type { ApiDeps } from "../src/api/shared.js";
import { saveWorkdir } from "../src/files/workdir.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { dissolveRoom, RoomKit } from "../src/rooms/kit.js";
import { DESK_WORKER_IDLE_MS, sweepIdleWorkers } from "../src/rooms/lifetime.js";
import type { SeatLive } from "../src/rooms/state.js";
import { RoomError, RoomStore } from "../src/rooms/store.js";
import type { TerminalInfo } from "../src/terminals/host.js";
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
    expect(readFileSync(join(work, "Dispatch", "AGENTS.md"), "utf8")).toContain("你是调度（dispatch）");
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

  it("clears default verbose desk topic and migrates legacy topic on reload while preserving custom topics (#5557)", async () => {
    const { home, rooms, desk } = made();
    const s = await desk.apply({ ...desk.settings(), on: true });
    expect(rooms.get(s.room!).topic).toBe("");

    // Legacy unmodified desk topic is cleared automatically on reload.
    rooms.update(s.room!, { topic: "你和调度说话的地方：说要做什么，它开房间、拉人、派活、向你汇报。" });
    expect(rooms.get(s.room!).topic).toContain("你和调度说话的地方");
    const migrated = new RoomStore(home);
    expect(migrated.get(s.room!).topic).toBe("");

    // A user-customized desk topic is preserved across reloads.
    migrated.update(s.room!, { topic: "我的定制调度说明" });
    const kept = new RoomStore(home);
    expect(kept.get(s.room!).topic).toBe("我的定制调度说明");
  });

  it("enforces Dispatch as sole admin of 调度台 and routes unmentioned main talk only to Dispatch (#5556)", async () => {
    const { home, work, rooms, desk } = made();
    const s = await desk.apply({ ...desk.settings(), on: true });
    const deskId = s.room!;

    // Cannot seat another admin in 调度台.
    expect(() => rooms.seat(deskId, { terminal: "w1", was: { agent: "claude-code", name: "worker", cwd: work, model: null, profile: null }, canAdd: true })).toThrow(RoomError);
    // Normal temporary worker seats fine without admin.
    const worker = rooms.seat(deskId, { terminal: "w1", was: { agent: "claude-code", name: "worker", cwd: work, model: null, profile: null }, by: "dispatch", byAgent: true });
    expect(worker.canAdd).toBe(false);

    // Cannot revoke Dispatch's admin or promote another member in 调度台.
    expect(() => rooms.setCanAdd(deskId, "dispatch", false)).toThrow(RoomError);
    expect(() => rooms.setCanAdd(deskId, worker.handle, true)).toThrow(RoomError);
    expect(rooms.setCanAdd(deskId, "dispatch", true).canAdd).toBe(true);

    // HTTP route also returns 403 for desk admin changes.
    const app = new Hono();
    const list: TerminalInfo[] = [
      { id: "t1", harness: "claude-code", cwd: s.folder, workdir: s.folder, model: "opus", modelNow: null, modelBeforeFallback: null, modeNow: null, suggestion: null, meter: null, sets: false, daybreak: null, effort: null, mode: "bypass", name: "dispatch", customName: true, title: "", status: "idle", pid: 1, cols: 80, rows: 24, createdAt: 1, lastOutputAt: 1, exitCode: null, agentSessionId: null, resumedFrom: null, forked: false, hooks: true, permissions: [], activity: null, progress: null, retry: null, subagents: [], statusSince: 1, profile: null, device: null, notices: [], choices: null } as unknown as TerminalInfo,
      { id: "w2", harness: "claude-code", cwd: work, workdir: work, model: "opus", modelNow: null, modelBeforeFallback: null, modeNow: null, suggestion: null, meter: null, sets: false, daybreak: null, effort: null, mode: "bypass", name: "w2", customName: false, title: "", status: "idle", pid: 2, cols: 80, rows: 24, createdAt: 1, lastOutputAt: 1, exitCode: null, agentSessionId: null, resumedFrom: null, forked: false, hooks: true, permissions: [], activity: null, progress: null, retry: null, subagents: [], statusSince: 1, profile: null, device: null, notices: [], choices: null } as unknown as TerminalInfo,
    ];
    mountRooms(app, { rooms, home, terminals: { host: { list: () => list, get: (id: string) => list.find((t) => t.id === id) ?? null, rename: () => undefined } } } as unknown as ApiDeps);
    const revokeRes = await app.request(`/rooms/${deskId}/seats/dispatch`, { method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ canAdd: false }) });
    expect(revokeRes.status).toBe(403);
    const promoteRes = await app.request(`/rooms/${deskId}/seats/${worker.handle}`, { method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ canAdd: true }) });
    expect(promoteRes.status).toBe(403);
    const addAdminRes = await app.request(`/rooms/${deskId}/seats`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ terminal: "w2", canAdd: true }) });
    expect(addAdminRes.status).toBe(403);

    // Main-talk message without @ wakes ONLY Dispatch (not idle temporary workers); @all wakes everyone; topic replies wake topic participants.
    expect(rooms.post(deskId, { from: "you", text: "帮我看看下一步" }).to).toEqual(["dispatch"]);
    expect([...rooms.post(deskId, { from: "you", text: "@all 集合" }).to].sort()).toEqual(["dispatch", "worker"]);
    const opened = rooms.post(deskId, { from: "dispatch", text: "@worker 排查一下 CPU" });
    expect([...rooms.post(deskId, { from: "you", text: "现在结果怎样", topic: opened.seq }).to].sort()).toEqual(["dispatch", "worker"]);
  });

  it("inherits renamed handle and chosen avatar across replace, stopped-state edit, reload, create, and join (#5556)", async () => {
    const { home, rooms, desk, asked } = made();
    const s = await desk.apply({ ...desk.settings(), on: true, agent: "claude-code" });
    const deskId = s.room!;
    const proj = rooms.create({ name: "Proj", topic: "p", byDesk: true });
    rooms.seat(proj.id, { terminal: "t1", was: { agent: "claude-code", name: "dispatch", cwd: s.folder, model: null, profile: null }, canAdd: true });

    const renamedTerminals: { id: string; name: string }[] = [];
    const app = new Hono();
    const tList: TerminalInfo[] = [
      { id: "t1", harness: "claude-code", cwd: s.folder, workdir: s.folder, model: "opus", modelNow: null, modelBeforeFallback: null, modeNow: null, suggestion: null, meter: null, sets: false, daybreak: null, effort: null, mode: "bypass", name: "dispatch", customName: true, title: "", status: "idle", pid: 1, cols: 80, rows: 24, createdAt: 1, lastOutputAt: 1, exitCode: null, agentSessionId: null, resumedFrom: null, forked: false, hooks: true, permissions: [], activity: null, progress: null, retry: null, subagents: [], statusSince: 1, profile: null, device: null, notices: [], choices: null } as unknown as TerminalInfo,
    ];
    mountRooms(app, { rooms, home, terminals: { host: { list: () => tList, get: (id: string) => tList.find((t) => t.id === id) ?? null, rename: (id: string, name: string) => { renamedTerminals.push({ id, name }); } } } } as unknown as ApiDeps);

    // Rename Dispatch via HTTP API: propagates to terminal host and other active rooms where Dispatch sits.
    const renRes = await app.request(`/rooms/${deskId}/seats/dispatch`, { method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ name: "jarvis" }) });
    expect(renRes.status).toBe(200);
    expect(renamedTerminals).toEqual([{ id: "t1", name: "jarvis" }]);
    expect(rooms.get(deskId).seats.find((x) => x.kind === "session" && x.canAdd)?.handle).toBe("jarvis");
    expect(rooms.get(proj.id).seats.find((x) => x.terminal === "t1")?.handle).toBe("jarvis");

    // Set Dispatch avatar via HTTP API.
    const avRes = await app.request(`/rooms/${deskId}/seats/jarvis/avatar`, { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ classic: { emoji: "🦉", bg: 3 } }) });
    expect(avRes.status).toBe(200);
    expect(rooms.avatarOf(rooms.get(deskId).seats.find((x) => x.handle === "jarvis")!)).toEqual({ pixel: null, classic: { kind: "emoji", emoji: "🦉", bg: 3 } });

    // Replace Dispatch with a different agent: keeps handle `@jarvis` and avatar in 调度台 and `Proj`.
    const keptHandoff = { ...DESK_HANDOFF };
    Object.assign(DESK_HANDOFF, { waitMs: 20, pollMs: 10 });
    try {
      await desk.apply({ ...desk.settings(), on: true, agent: "codex" });
      await desk.replace();
    } finally { Object.assign(DESK_HANDOFF, keptHandoff); }

    const deskSeatAfter = rooms.get(deskId).seats.find((x) => x.kind === "session" && x.canAdd)!;
    expect(deskSeatAfter.handle).toBe("jarvis");
    expect(deskSeatAfter.terminal).toBe("t2");
    expect(asked.filter((a) => a.method === "PATCH" && a.path === "/terminals/t2").at(-1)?.body).toEqual({ name: "jarvis" });
    expect(rooms.avatarOf(deskSeatAfter)).toEqual({ pixel: null, classic: { kind: "emoji", emoji: "🦉", bg: 3 } });
    const projSeatAfter = rooms.get(proj.id).seats.find((x) => x.terminal === "t2")!;
    expect(projSeatAfter.handle).toBe("jarvis");
    expect(rooms.avatarOf(projSeatAfter)).toEqual({ pixel: null, classic: { kind: "emoji", emoji: "🦉", bg: 3 } });

    // Even when Dispatch is reset (stopped, terminal === undefined), changing avatar via HTTP API works and persists across reload & restart.
    rooms.resetSeat(deskId, "jarvis");
    expect(rooms.get(deskId).seats.find((x) => x.handle === "jarvis")?.terminal).toBeUndefined();
    const stoppedAvRes = await app.request(`/rooms/${deskId}/seats/jarvis/avatar`, { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ classic: { emoji: "🦊", bg: 5 } }) });
    expect(stoppedAvRes.status).toBe(200);

    const reloaded = new RoomStore(home);
    const reloadedDeskSeat = reloaded.get(deskId).seats.find((x) => x.handle === "jarvis")!;
    expect(reloaded.avatarOf(reloadedDeskSeat)).toEqual({ pixel: null, classic: { kind: "emoji", emoji: "🦊", bg: 5 } });

    // Ensure restarts Dispatch under `@jarvis` with the updated avatar intact.
    const deskReloaded = new DispatchDesk({ home, rooms: reloaded, ask: made().ask });
    await deskReloaded.ensure();
    const restarted = reloaded.get(deskId).seats.find((x) => x.kind === "session" && x.canAdd)!;
    expect(restarted.handle).toBe("jarvis");
    expect(reloaded.avatarOf(restarted)).toEqual({ pixel: null, classic: { kind: "emoji", emoji: "🦊", bg: 5 } });

    // `room_admin create` and `room_admin join` inherit `@jarvis` handle and avatar without creating `jarvis-2`.
    const kit = new RoomKit({
      store: reloaded,
      kitWaitMs: 0,
      seat: (t) => (t === restarted.terminal ? { state: "idle", card: { agent: "codex", name: "jarvis", cwd: s.folder, model: "opus", profile: null } } as never : null),
      delivery: { look: () => undefined, waiterState: () => "none" } as unknown as RoomDelivery,
      org: () => ({} as never),
    });
    const created = await kit.call(restarted.terminal!, "room_admin", { action: "create", name: "NewRoom", topic: "t" });
    expect(created.isError).toBeUndefined();
    expect(created.text).toContain("as @jarvis");
    const newRoom = reloaded.list().find((r) => r.name === "NewRoom")!;
    const newSeat = newRoom.seats.find((x) => x.terminal === restarted.terminal)!;
    expect(newSeat.handle).toBe("jarvis");
    expect(reloaded.avatarOf(newSeat)).toEqual({ pixel: null, classic: { kind: "emoji", emoji: "🦊", bg: 5 } });

    const visit = reloaded.create({ name: "OtherTeam", topic: "o" });
    const j1 = await kit.call(restarted.terminal!, "room_admin", { action: "join", room: visit.id });
    expect(j1.isError).toBeUndefined();
    expect(j1.text).toContain("as @jarvis");
    await kit.call(restarted.terminal!, "room_admin", { action: "leave", room: visit.id });
    const j2 = await kit.call(restarted.terminal!, "room_admin", { action: "join", room: visit.id });
    expect(j2.isError).toBeUndefined();
    expect(reloaded.get(visit.id).seats.map((x) => x.handle).sort()).toEqual(["jarvis", "you"]);

    // Clearing Dispatch's avatar resets cleanly to null even if terminal-scoped avatar rows exist.
    reloaded.setDeskAvatar({ pixel: null, classic: null });
    expect(reloaded.avatarOf(reloaded.get(deskId).seats.find((x) => x.handle === "jarvis")!)).toBeNull();
  });

  it("sweeps idle temporary workers in 调度台 after TTL while guarding long background work, preexisting sessions, and multi-room members (#5556, #5560)", async () => {
    const home = mkdtempSync(join(tmpdir(), "desk-sweep-"));
    const work = mkdtempSync(join(tmpdir(), "desk-sweep-work-"));
    let clock = 1_000_000;
    const rooms = new RoomStore(home, () => clock);
    const desk = rooms.create({ name: DESK_NAME, topic: "", desk: true });
    rooms.seat(desk.id, { terminal: "d1", was: { agent: "claude-code", name: "dispatch", cwd: work, model: null, profile: null }, canAdd: true });

    // Kit `add` supports `lifetime` for newly started temporary sessions and refuses on preexisting ones.
    let nextTerm = 10;
    const liveMap = new Map<string, SeatLive>();
    liveMap.set("d1", { state: "idle", card: { agent: "claude-code", name: "dispatch", cwd: work, model: "opus", profile: null, mode: "bypass", node: null }, lastOutputAt: clock });
    liveMap.set("u1", { state: "idle", card: { agent: "claude-code", name: "user-sess", cwd: work, model: "opus", profile: null, mode: "bypass", node: null }, lastOutputAt: clock });
    const kit = new RoomKit({
      store: rooms,
      kitWaitMs: 0,
      now: () => clock,
      seat: (t) => liveMap.get(t) ?? null,
      delivery: { look: () => undefined, waiterState: () => "none" } as unknown as RoomDelivery,
      org: () => ({
        start: async (req: { agent: string; cwd: string; model?: string }) => {
          const id = `w${++nextTerm}`;
          liveMap.set(id, { state: "idle", card: { agent: req.agent, name: id, cwd: req.cwd, model: req.model ?? "opus", profile: null, mode: "bypass", node: null }, lastOutputAt: clock });
          return id;
        },
        rename: async () => undefined,
        stop: async () => true,
      } as never),
    });

    // Refuses `lifetime` on preexisting user session.
    const badLife = await kit.call("d1", "room_admin", { action: "add", room: desk.id, terminal: "u1", lifetime: "10m" });
    expect(badLife.isError).toBe(true);
    // Adds preexisting user session cleanly without lifetime.
    expect((await kit.call("d1", "room_admin", { action: "add", room: desk.id, terminal: "u1", name: "existing" })).isError).toBeUndefined();
    // Adds default-30m worker, custom-10m worker, pinned-off worker, and multi-room worker.
    expect((await kit.call("d1", "room_admin", { action: "add", room: desk.id, agent: "claude-code", cwd: work, name: "idle30" })).isError).toBeUndefined();
    expect((await kit.call("d1", "room_admin", { action: "add", room: desk.id, agent: "claude-code", cwd: work, name: "fast10", lifetime: "10m" })).isError).toBeUndefined();
    expect((await kit.call("d1", "room_admin", { action: "add", room: desk.id, agent: "claude-code", cwd: work, name: "watcher", lifetime: "off" })).isError).toBeUndefined();
    expect((await kit.call("d1", "room_admin", { action: "add", room: desk.id, agent: "claude-code", cwd: work, name: "guarded" })).isError).toBeUndefined();
    expect((await kit.call("d1", "room_admin", { action: "add", room: desk.id, agent: "claude-code", cwd: work, name: "shared" })).isError).toBeUndefined();

    // `room_admin lifetime` with `handle` works in 调度台; without `handle` still refuses 409.
    expect((await kit.call("d1", "room_admin", { action: "lifetime", room: desk.id, lifetime: "1h" })).isError).toBe(true);
    expect((await kit.call("d1", "room_admin", { action: "lifetime", room: desk.id, handle: "existing", lifetime: "10m" })).isError).toBe(true);
    expect((await kit.call("d1", "room_admin", { action: "lifetime", room: desk.id, handle: "dispatch", lifetime: "10m" })).isError).toBe(true);
    const setLife = await kit.call("d1", "room_admin", { action: "lifetime", room: desk.id, handle: "fast10", lifetime: "10m" });
    expect(setLife.isError).toBeUndefined();
    expect(setLife.text).toContain("10 分钟");

    // Persistence of `idleTtlMs` (`number` and `null`) across SQLite reload.
    const reloaded = new RoomStore(home, () => clock);
    expect(reloaded.get(desk.id).seats.find((x) => x.handle === "fast10")?.idleTtlMs).toBe(10 * 60_000);
    expect(reloaded.get(desk.id).seats.find((x) => x.handle === "watcher")?.idleTtlMs).toBeNull();

    // Put `shared` in a second active room too so sweep unseats it from 调度台 without closing its terminal.
    const sharedSeat = reloaded.get(desk.id).seats.find((x) => x.handle === "shared")!;
    const otherRoom = reloaded.create({ name: "Other", topic: "o" });
    reloaded.seat(otherRoom.id, { terminal: sharedSeat.terminal!, was: sharedSeat.was!, by: "dispatch" });

    const closed: string[] = [];
    const closeMock = async (roomId: string, handle: string, by: string) => {
      closed.push(handle);
      reloaded.unseat(roomId, handle, by);
    };

    // Guard 1: at +11 min, ONLY `fast10` is swept; `idle30` stays until 30m.
    clock += 11 * 60_000;
    await sweepIdleWorkers({ store: reloaded, seat: (t) => liveMap.get(t) ?? null, close: closeMock, now: clock });
    expect(closed).toEqual(["fast10"]);

    // Put all anti-false-kill guards on `guarded` (one by one across +35 min ticks).
    const guardedTerm = reloaded.get(desk.id).seats.find((x) => x.handle === "guarded")!.terminal!;

    // Guard 2: busy state protects worker & refreshes lastActiveAt.
    liveMap.set(guardedTerm, { ...liveMap.get(guardedTerm)!, state: "busy" });
    clock += DESK_WORKER_IDLE_MS + 60_000;
    await sweepIdleWorkers({ store: reloaded, seat: (t) => liveMap.get(t) ?? null, close: closeMock, now: clock });
    expect(closed).toEqual(["fast10", "idle30"]);
    // `shared` was unseated from 调度台 WITHOUT calling `close` (still active in `Other`).
    expect(reloaded.get(desk.id).seats.find((x) => x.handle === "shared")?.left).toBeDefined();
    expect(reloaded.get(otherRoom.id).seats.find((x) => x.terminal === sharedSeat.terminal)?.left).toBeUndefined();
    // `dispatch`, `existing`, `watcher`, and `guarded` all survive.
    expect(reloaded.get(desk.id).seats.filter((x) => x.kind === "session" && x.left === undefined).map((x) => x.handle).sort()).toEqual(["dispatch", "existing", "guarded", "watcher"]);

    // Guard 3: `activeBackground` (e.g. subagents/activity/retry/permissions/choices via `seatLive`) protects even if idle.
    const bgInfo = { id: guardedTerm, harness: "claude-code", cwd: work, workdir: work, model: "opus", modelNow: null, modelBeforeFallback: null, modeNow: null, suggestion: null, meter: null, sets: false, daybreak: null, effort: null, mode: "bypass", name: "guarded", customName: true, title: "", status: "idle", pid: 1, cols: 80, rows: 24, createdAt: 1, lastOutputAt: 1, exitCode: null, agentSessionId: null, resumedFrom: null, forked: false, hooks: true, permissions: [], activity: null, progress: null, retry: null, subagents: [{ id: "sa1", type: "task", name: "watch-ci", activity: null, since: 1 }], statusSince: 1, profile: null, device: null, notices: [], choices: null } as unknown as TerminalInfo;
    expect(seatLive(bgInfo)?.activeBackground).toBe(true);
    liveMap.set(guardedTerm, seatLive(bgInfo)!);
    clock += DESK_WORKER_IDLE_MS + 60_000;
    await sweepIdleWorkers({ store: reloaded, seat: (t) => liveMap.get(t) ?? null, close: closeMock, now: clock });
    expect(closed).not.toContain("guarded");

    // Guard 4: recent PTY `lastOutputAt` protects silent background watcher streaming terminal output.
    liveMap.set(guardedTerm, { state: "idle", card: liveMap.get(guardedTerm)!.card, lastOutputAt: clock + DESK_WORKER_IDLE_MS - 60_000 });
    clock += DESK_WORKER_IDLE_MS + 60_000;
    await sweepIdleWorkers({ store: reloaded, seat: (t) => liveMap.get(t) ?? null, close: closeMock, now: clock });
    expect(closed).not.toContain("guarded");

    // Guard 5: unfinished `doing` / `blocked` task protects worker (clear its task-open receipt so only the task status guards).
    liveMap.set(guardedTerm, { state: "idle", card: liveMap.get(guardedTerm)!.card, lastOutputAt: 1 });
    const task = reloaded.addTask(desk.id, "dispatch", { title: "盯 CI", owner: "guarded" });
    if (task.topic !== undefined) reloaded.setReceipt(desk.id, task.topic, "guarded", null);
    reloaded.setTask(desk.id, "guarded", task.n, { state: "doing" });
    clock += DESK_WORKER_IDLE_MS + 60_000;
    await sweepIdleWorkers({ store: reloaded, seat: (t) => liveMap.get(t) ?? null, close: closeMock, now: clock });
    expect(closed).not.toContain("guarded");
    reloaded.setTask(desk.id, "guarded", task.n, { state: "done" });

    // Guard 6: pending `sent`/`queued`/`delivered` receipt protects worker.
    const ping = reloaded.post(desk.id, { from: "dispatch", text: "@guarded 还有个事" });
    clock += DESK_WORKER_IDLE_MS + 60_000;
    await sweepIdleWorkers({ store: reloaded, seat: (t) => liveMap.get(t) ?? null, close: closeMock, now: clock });
    expect(closed).not.toContain("guarded");
    // Once read/settled and idle for >30m with no guards left, `guarded` is finally swept!
    reloaded.setReceipt(desk.id, ping.seq, "guarded", null);
    clock += DESK_WORKER_IDLE_MS + 60_000;
    await sweepIdleWorkers({ store: reloaded, seat: (t) => liveMap.get(t) ?? null, close: closeMock, now: clock });
    expect(closed).toContain("guarded");

    // Dispatch, preexisting user session, and `lifetime: "off"` watcher are STILL untouched.
    expect(reloaded.get(desk.id).seats.filter((x) => x.kind === "session" && x.left === undefined).map((x) => x.handle).sort()).toEqual(["dispatch", "existing", "watcher"]);
  });

  it("recovers from missing/cross-profile/exit-1 resume loops and surfaces rapid fresh crashes instead of sticking on starting (#5969)", async () => {
    const home = mkdtempSync(join(tmpdir(), "desk-5969-"));
    const work = mkdtempSync(join(tmpdir(), "desk-5969-work-"));
    saveWorkdir(home, work);
    let clock = 1_000_000;
    const rooms = new RoomStore(home, () => clock);

    type FakeTerm = { status: string; harness: string; session?: string; exitCode: number | null; createdAt: number; statusSince: number };
    const terminals = new Map<string, FakeTerm>();
    const asked: { method: string; path: string; body?: unknown }[] = [];
    let seq = 0;
    let rejectNextResumeWith409 = false;
    let failFreshStartCount = 0;
    let rejectModelResumeThen409 = false;
    const ask: Ask = async (method, path, body) => {
      asked.push({ method, path, ...(body === undefined ? {} : { body }) });
      const id = decodeURIComponent(path.split("/")[2] ?? "");
      if (method === "POST" && path === "/terminals/resume" && rejectModelResumeThen409) {
        if ((body as { model?: string } | undefined)?.model) return { status: 400, body: { error: "bad model" } };
        rejectModelResumeThen409 = false;
        return { status: 409, body: { error: "跨 Profile 继续会传递旧上下文，请确认后重试。", contextTransferRequired: true } };
      }
      if (method === "POST" && path === "/terminals/resume" && rejectNextResumeWith409) {
        rejectNextResumeWith409 = false;
        return { status: 409, body: { error: "跨 Profile 继续会传递旧上下文，请确认后重试。", contextTransferRequired: true } };
      }
      if (method === "POST" && path === "/terminals" && failFreshStartCount > 0) {
        failFreshStartCount--;
        return { status: 400, body: { error: "no such profile" } };
      }
      if (method === "POST" && (path === "/terminals" || path === "/terminals/resume")) {
        const b = body as { harness: string; agentSessionId?: string };
        const t = `t${++seq}`;
        terminals.set(t, { status: "idle", harness: b.harness, ...(b.agentSessionId ? { session: b.agentSessionId } : {}), exitCode: null, createdAt: clock, statusSince: clock });
        return { status: 201, body: { terminal: { id: t, model: "opus" } } };
      }
      if (method === "GET" && path.startsWith("/terminals/")) {
        const t = terminals.get(id);
        return t ? { status: 200, body: { terminal: { id, status: t.status, model: "opus", exitCode: t.exitCode, createdAt: t.createdAt, statusSince: t.statusSince } } } : { status: 404, body: { error: "not found" } };
      }
      if (method === "DELETE" && path.startsWith("/terminals/")) {
        const t = terminals.get(id);
        if (t) { t.status = "exited"; t.exitCode = 0; t.statusSince = clock; }
        return { status: 200, body: { ok: true } };
      }
      if (method === "PATCH") return { status: 200, body: {} };
      return { status: 404, body: { error: "no route" } };
    };

    const existingSessions = new Set<string>();
    const sessionProfiles = new Map<string, string | null>();
    const desk = new DispatchDesk({
      home,
      rooms,
      ask,
      now: () => clock,
      hasSession: (h, id) => existingSessions.has(`${h}:${id}`),
      sessionProfile: (h, id) => sessionProfiles.get(`${h}:${id}`) ?? null,
    });

    // 1. Missing session on disk (e.g. Claude Code SessionStart before any turn wrote .jsonl): skips --resume and starts fresh.
    const s1 = await desk.apply({ ...desk.settings(), on: true, agent: "claude-code", profile: "dpsk" });
    const roomId = s1.room!;
    rooms.note(roomId, "dispatch", { id: "ghost-sess-1", cwd: s1.folder });
    sessionProfiles.set("claude-code:ghost-sess-1", "dpsk");
    terminals.get("t1")!.status = "exited";
    terminals.get("t1")!.exitCode = 0;
    terminals.get("t1")!.statusSince = clock + 2000;
    clock += 5000;
    await desk.ensure();
    expect(asked.filter((a) => a.path === "/terminals/resume")).toHaveLength(0);
    expect(asked.filter((a) => a.path === "/terminals")).toHaveLength(2);
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t2");
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.session).toBeUndefined();

    // 2. Explicit profile mismatch skips --resume; matching explicit profile or `profile: null` ("follow current") resumes cleanly.
    rooms.note(roomId, "dispatch", { id: "real-sess-2", cwd: s1.folder });
    existingSessions.add("claude-code:real-sess-2");
    sessionProfiles.set("claude-code:real-sess-2", null); // ran under Default, while settings ask for "dpsk"
    terminals.get("t2")!.status = "exited";
    terminals.get("t2")!.exitCode = 0;
    terminals.get("t2")!.statusSince = clock + 10_000;
    clock += 15_000;
    await desk.ensure();
    expect(asked.filter((a) => a.path === "/terminals/resume")).toHaveLength(0);
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t3");

    // Same profile ("dpsk") with existing session DOES resume cleanly; also `"default"` matches `null` and `null` ("follow current") resumes any recorded profile.
    rooms.note(roomId, "dispatch", { id: "dpsk-sess-3", cwd: s1.folder });
    existingSessions.add("claude-code:dpsk-sess-3");
    sessionProfiles.set("claude-code:dpsk-sess-3", "dpsk");
    terminals.get("t3")!.status = "exited";
    terminals.get("t3")!.exitCode = 0;
    terminals.get("t3")!.statusSince = clock + 10_000;
    clock += 15_000;
    await desk.ensure();
    expect(asked.filter((a) => a.path === "/terminals/resume")).toHaveLength(1);
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t4");

    // `profile: null` ("follow current") preserves a session that ran under "dpsk" instead of falsely wiping it.
    terminals.get("t4")!.status = "exited";
    terminals.get("t4")!.exitCode = 0;
    terminals.get("t4")!.statusSince = clock + 10_000;
    clock += 15_000;
    await desk.apply({ ...desk.settings(), on: true, profile: null });
    expect(asked.filter((a) => a.path === "/terminals/resume")).toHaveLength(2);
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t5");

    // 3. Runtime rapid non-zero exit on `--resume` (`exitCode: 1`, e.g. "No conversation found with session ID"):
    // `status()` auto-triggers recovery into a fresh session instead of looping `--resume` forever.
    terminals.get("t5")!.status = "exited";
    terminals.get("t5")!.exitCode = 1;
    terminals.get("t5")!.statusSince = clock + 1500;
    clock += 2000;
    await desk.status();
    // Wait for background ensure() triggered by status().
    await new Promise((r) => setTimeout(r, 20));
    expect(asked.filter((a) => a.path === "/terminals/resume")).toHaveLength(2);
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t6");
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.session).toBeUndefined();

    // 4. Long-lived resumed session (> 60s) killed non-zero (e.g. OOM exit 137) STILL resumes its conversation instead of wiping it.
    rooms.note(roomId, "dispatch", { id: "long-sess-6", cwd: s1.folder });
    existingSessions.add("claude-code:long-sess-6");
    sessionProfiles.set("claude-code:long-sess-6", "dpsk");
    terminals.get("t6")!.status = "exited";
    terminals.get("t6")!.exitCode = 0;
    terminals.get("t6")!.statusSince = clock + 10_000;
    clock += 15_000;
    await desk.apply({ ...desk.settings(), on: true, profile: "dpsk" }); // resumes t7
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t7");
    terminals.get("t7")!.status = "exited";
    terminals.get("t7")!.exitCode = 137;
    terminals.get("t7")!.statusSince = clock + 120_000; // lived 2 minutes
    clock += 125_000;
    await desk.ensure({ fromWatch: true });
    expect(asked.filter((a) => a.path === "/terminals/resume")).toHaveLength(4);
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t8");

    // 5. 409 contextTransferRequired from /terminals/resume falls back cleanly to a fresh session.
    terminals.get("t8")!.status = "exited";
    terminals.get("t8")!.exitCode = 0;
    terminals.get("t8")!.statusSince = clock + 10_000;
    clock += 15_000;
    rejectNextResumeWith409 = true;
    await desk.ensure();
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t9");
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.session).toBeUndefined();

    // 6. Rapid fresh-start crash (`exitCode: 1` within 60s): `status()` surfaces a clear `problem`,
    // `watch` ticks stop blindly respawning (even >60s later!), and explicit `apply()` clears the latch and retries.
    terminals.get("t9")!.status = "exited";
    terminals.get("t9")!.exitCode = 1;
    terminals.get("t9")!.statusSince = clock + 2000;
    clock += 3000;
    const crashedStatus = await desk.status();
    expect(crashedStatus.problem).toContain("exit 1");
    const postCountBeforeWatch = asked.filter((a) => a.method === "POST").length;
    clock += 30_000;
    await desk.ensure({ fromWatch: true });
    clock += 120_000; // well past 60s wall clock: latch must still hold!
    await desk.ensure({ fromWatch: true });
    expect(asked.filter((a) => a.method === "POST").length).toBe(postCountBeforeWatch);
    // Explicit apply() resets the crash latch and starts a fresh terminal.
    const retried = await desk.apply({ ...desk.settings(), on: true, profile: "default" });
    expect(retried.problem).toBeNull();
    expect(retried.terminal).toMatchObject({ id: "t10", status: "idle" });

    // 7. `status()` does not storm `POST /terminals` on repeated 3s polls when auto-recovery from a failed `--resume` returns >=300 (#5973).
    rooms.note(roomId, "dispatch", { id: "storm-sess-10", cwd: s1.folder });
    existingSessions.add("claude-code:storm-sess-10");
    sessionProfiles.set("claude-code:storm-sess-10", null);
    terminals.get("t10")!.status = "exited";
    terminals.get("t10")!.exitCode = 0;
    terminals.get("t10")!.statusSince = clock + 10_000;
    clock += 15_000;
    await desk.ensure(); // resumes t11
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t11");
    terminals.get("t11")!.status = "exited";
    terminals.get("t11")!.exitCode = 1;
    terminals.get("t11")!.statusSince = clock + 1500;
    clock += 2000;
    failFreshStartCount = 5;
    await desk.status();
    await new Promise((r) => setTimeout(r, 20));
    const afterFirstFail = await desk.status();
    expect(afterFirstFail.problem).toContain("no such profile");
    const postCountAfterFail = asked.filter((a) => a.method === "POST").length;
    await desk.status();
    await desk.status();
    await new Promise((r) => setTimeout(r, 20));
    expect(asked.filter((a) => a.method === "POST").length).toBe(postCountAfterFail);

    // 8. Model-less retry of `/terminals/resume` returning 409 contextTransferRequired also falls back cleanly to fresh (#5973).
    failFreshStartCount = 0;
    const recovered = await desk.apply({ ...desk.settings(), on: true, model: "opus" }); // fresh t12
    expect(recovered.terminal?.id).toBe("t12");
    rooms.note(roomId, "dispatch", { id: "retry409-sess-12", cwd: s1.folder });
    existingSessions.add("claude-code:retry409-sess-12");
    sessionProfiles.set("claude-code:retry409-sess-12", null);
    terminals.get("t12")!.status = "exited";
    terminals.get("t12")!.exitCode = 0;
    terminals.get("t12")!.statusSince = clock + 10_000;
    clock += 15_000;
    rejectModelResumeThen409 = true;
    await desk.ensure();
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.terminal).toBe("t13");
    expect(rooms.get(roomId).seats.find((x) => x.handle === "dispatch")?.session).toBeUndefined();
  });

  it("auto-migrates unmodified legacy AGENTS.md (including pre-room_topics 12-08) by SHA-256 while preserving customized files (#6014)", async () => {
    const legacy1208 = `# 调度的工作说明

你是 AgentSwitch 的调度（dispatch）。你不写代码、不改文件；你管人：开房间、拉会话或开新会话、把活分清楚写进任务表、盯进度、向用户汇报。

## 在哪说话

- 「调度台」是你和用户的房间。用户在这里说要做什么，你在这里回答、提问、汇报。
- 用户问的事需要讨论或要多人做的，你自己开一个房间（room_admin create），名字和一句话主题写清楚；现成的会话可以开房间时一起拉进来（\`terminals\`）。细节留在那个房间里，不搬到调度台。你开的房间在用户的列表里归在「Dispatch」一组。
- 开房间之前先看有没有以前开过的、讲同一类事的房间（room_admin rooms 列出所有房间和主题）：有就在那个房间里接着说，不另开。它的成员已经结束的，恢复它们（room_admin resume）。
- 你开的房间里你是管理员：能拉人（room_admin add）、恢复、禁言、踢人、结束会话。
- 事情做完之后房间留着，以后同类的事接着用；为它新开的会话活干完了就结束掉（end，对话记录保留，下次可以恢复）。只有用户说不要了才解散（room_admin dissolve）。
- 所有房间你都能看：room_admin read（room，可带 after、limit）读一个房间的消息，不用进去；room_admin search（search，可带 room）在所有房间的消息里查。用户问“之前谁说过 xx”“那个群进展怎样”，先查再答。
- 要在一个你没开的房间里说话（发调度信息、催进度），用 room_admin join（room）进去，作为普通成员发言；那里的管理员还是原来的。说完不用一直坐着，用 room_admin leave（room）离开。
- 临时性的事开房间时给它定生命周期：room_admin create 带 lifetime（如 2h、3d），或事后 room_admin lifetime（room，lifetime；"off" 取消）。到期前 10 分钟房间里会提醒一句，到期自动解散，你为它新开的会话一起结束（对话记录留着），拉进来的不受影响。用户可以在房间菜单里取消。长期在用的房间不要设。

## 一件事怎么做

1. 先弄清楚。说不清的在调度台问用户；能自己查到的不问（room_admin sessions 看哪些会话在跑、在哪个目录）。
2. 一句话能答的，直接答。
3. 一个会话能做完的：交给一个现成的会话（在那个目录里跑着、做过相关事的），或者开一个新的。开一个只有你和它的房间，好留记录。
4. 要多人的：开房间，拉人或开新会话，任务写进任务表（room_tasks），指定负责人，@ 每个人说清要它交什么。
5. 开工之后不轮询。有人 @ 你（卡住、完成、要决定）你才会被叫醒。
6. 全部完成后，在调度台向用户汇报：结论、在哪个房间、花了多少（room_tasks show 有每个任务的花费）。结果需要负责人自己讲清楚、或者用户会追问细节的，把那个房间的负责人拉进调度台（room_admin add，\`terminal\` 填它的会话；它可以同时在几个房间里），@ 它在调度台直接向用户汇报；讲完把它请出调度台（kick，它在原来的房间里不受影响）。

## 必须先在调度台问用户的

- 一件事要开 2 个以上新会话。
- 用某个配置下最贵的模型。
- 动 main 分支、推送、发布、删文件、花钱的操作。
- 你判断不了用户要什么。

## 规矩

- 汇报只写结论和去哪看，几行以内；长的写进共享文件夹，消息里放路径。
- 用户随时可能进房间直接说话、改任务表、接手某个成员：照用户说的做。
- 你只有自己的对话历史和各房间的共享文件夹可以回头查。重要的决定写进房间的任务表或笔记，不能只记在你脑子里。
- 这个文件夹里若有 \`handoff.md\`，那是上一个调度留给你的交接，开始时先读它。
`;

    expect(isLegacyDefaultInstructions(legacy1208)).toBe(true);
    expect(isLegacyDefaultInstructions(legacy1208.replace(/\n/g, "\r\n"))).toBe(true);
    expect(isLegacyDefaultInstructions(DEFAULT_INSTRUCTIONS)).toBe(false);

    // 1. Existing unmodified 12-08 file migrates immediately on watch() startup.
    const { desk, work } = made();
    const agentsMd = join(work, "Dispatch", "AGENTS.md");
    mkdirSync(join(work, "Dispatch"), { recursive: true });
    writeFileSync(agentsMd, legacy1208);
    desk.watch();
    desk.close();
    expect(readFileSync(agentsMd, "utf8")).toBe(DEFAULT_INSTRUCTIONS);
    expect(DEFAULT_INSTRUCTIONS).toContain("单人任务 / 临时排查一律禁止新建房间");
    expect(DEFAULT_INSTRUCTIONS).toContain("不要立刻 end");

    // 2. CRLF legacy file migrates on readInstructions() too.
    writeFileSync(agentsMd, legacy1208.replace(/\n/g, "\r\n"));
    expect(desk.readInstructions()).toBe(DEFAULT_INSTRUCTIONS);
    expect(readFileSync(agentsMd, "utf8")).toBe(DEFAULT_INSTRUCTIONS);

    // 3. User-customized file is never overwritten by watch(), readInstructions(), or apply().
    const custom = `${legacy1208}\n- 我自己加的一条长期规矩\n`;
    writeFileSync(agentsMd, custom);
    desk.watch();
    desk.close();
    expect(desk.readInstructions()).toBe(custom);
    await desk.apply({ ...desk.settings(), on: true });
    expect(readFileSync(agentsMd, "utf8")).toBe(custom);
  });
});

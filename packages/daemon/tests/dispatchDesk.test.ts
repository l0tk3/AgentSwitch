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
});

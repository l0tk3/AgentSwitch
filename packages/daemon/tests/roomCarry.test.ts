/** A room carried to another node (rooms/carry.ts, user #328): exported as one zip archive and imported as a new room
 *  there, its members kept with no terminal until one of that node's sessions takes the seat. Made-up names only. */

import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { mountRooms } from "../src/api/rooms.js";
import type { ApiDeps } from "../src/api/shared.js";
import { RoomStore } from "../src/rooms/store.js";
import { unzip, zip } from "../src/rooms/zip.js";
import { remoteAllowed as isRemoteAllowed } from "../src/remote/routes.js";

type Info = { id: string; status: string; harness: string; name: string; workdir: string; cwd: string; model: string | null; notices: []; mode: string | null; lastOutputAt: number };

function node(name: string, terminals: Record<string, Info> = {}) {
  const base = realpathSync(mkdtempSync(join(tmpdir(), "as-carry-")));
  const home = join(base, "home");
  mkdirSync(home, { recursive: true });
  const store = new RoomStore(home, () => 1_700_000_000_000);
  const app = new Hono();
  const host = { get: (id: string) => terminals[id] ?? null, list: () => Object.values(terminals) };
  mountRooms(app, { rooms: store, home, nodeName: () => name, terminals: { host } } as unknown as ApiDeps);
  return { base, home, store, app };
}

const info = (id: string, status = "idle"): Info => ({ id, status, harness: "codex", name: "helper", workdir: "/work", cwd: "/work", model: null, notices: [], mode: null, lastOutputAt: 0 });

function aRoom() {
  const from = node("Studio");
  const room = from.store.create({ name: "Launch", topic: "ship it" });
  const a = from.store.seat(room.id, { terminal: "t1", was: { agent: "claude-code", name: "alpha", cwd: "/work", model: "m", profile: null } });
  from.store.note(room.id, a.handle, { id: "conversation-1", cwd: "/work" });
  from.store.setAvatar("t1", { classic: { kind: "emoji", emoji: "🦊", bg: 2 } });
  const task = from.store.addTask(room.id, a.handle, { title: "write the plan" });
  const folder = from.store.folder(room.id);
  mkdirSync(join(folder, "docs"), { recursive: true });
  writeFileSync(join(folder, "docs", "plan.md"), "the plan");
  writeFileSync(join(folder, ".hidden"), "not carried");
  from.store.handoff(room.id, a.handle, "where I stopped");
  const outside = join(from.base, "shot.png");
  writeFileSync(outside, "png bytes");
  from.store.post(room.id, { from: "you", text: "hello @" + a.handle });
  from.store.post(room.id, { from: a.handle, text: "plan written", files: [join(folder, "docs", "plan.md")], task: task.n, replyTo: 1 });
  from.store.post(room.id, { from: "you", text: "a picture", files: [outside, join(from.base, "gone.txt")] });
  from.store.setNotes(room.id, "you", "agreed: ship friday");
  return { from, room, handle: a.handle, task };
}

describe("a room carried to another node", () => {
  it("is exported as a zip with the room, its shared folder and the files its messages came with", async () => {
    const { from, room } = aRoom();
    const res = await from.app.request(`/rooms/${room.id}/export`);
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toBe("application/zip");
    expect(res.headers.get("content-disposition")).toContain("Launch.agentswitch-room.zip");
    const entries = unzip(new Uint8Array(await res.arrayBuffer()));
    const carried = JSON.parse(entries.get("room.json")!.toString()) as { node: string; room: { seats: { terminal?: string; imported?: { avatar?: unknown } }[]; receipts: object }; messages: unknown[] };
    expect(carried.node).toBe("Studio");
    expect(carried.messages).toHaveLength(4);   // the task's own first message (its topic) and three
    // Which terminal and which conversation a seat is stay on the node it sat on.
    expect(JSON.stringify(carried.room)).not.toContain("conversation-1");
    expect(carried.room.seats.every((s) => s.terminal === undefined)).toBe(true);
    expect(carried.room.seats[1]!.imported?.avatar).toBeTruthy();
    expect(carried.room.receipts).toEqual({});
    expect(entries.get("files/docs/plan.md")!.toString()).toBe("the plan");
    expect(entries.has("files/.hidden")).toBe(false);
    expect([...entries.keys()].some((k) => /^files\/_room\/handoff-.+\.md$/.test(k))).toBe(true);
    expect(entries.has("files/_room/log.md")).toBe(false);
    expect([...entries.keys()].filter((k) => k.startsWith("attached/"))).toHaveLength(1);
  });

  it("is imported as a new room: messages, tasks, notes and files as they were, its members from the other node", async () => {
    const { from, room, handle } = aRoom();
    const bytes = new Uint8Array(await (await from.app.request(`/rooms/${room.id}/export`)).arrayBuffer());
    const to = node("Laptop");
    const res = await to.app.request("/rooms/import", { method: "POST", headers: { "content-type": "application/octet-stream" }, body: bytes });
    expect(res.status).toBe(201);
    const made = await res.json() as { room: { id: string; name: string }; files: number; missing: number };
    expect(made.room.id).not.toBe(room.id);
    expect(made.room.name).toBe("Launch");
    expect(made.missing).toBe(1); // gone.txt was gone before it was exported
    const whole = await (await to.app.request(`/rooms/${made.room.id}`)).json() as {
      seats: { handle: string; terminal: string | null; from: string | null; state: string | null; card: { node: string | null } | null; avatar: { classic: { emoji: string } | null } | null; canAdd: boolean }[];
      messages: { seq: number; replyTo?: number; task?: number; files?: string[]; text: string }[]; notes: { text: string }; tasks: { title: string }[]; room: { lastSeq: number };
    };
    expect(whole.messages.map((m) => m.seq)).toEqual([1, 2, 3, 4]);
    expect(whole.messages[0]).toMatchObject({ task: 1 });
    expect(whole.messages[2]).toMatchObject({ replyTo: 1, task: 1 });
    expect(whole.notes.text).toBe("agreed: ship friday");
    expect(whole.tasks.map((t) => t.title)).toEqual(["write the plan"]);
    const member = whole.seats.find((s) => s.handle === handle)!;
    expect(member).toMatchObject({ terminal: null, from: "Studio", state: "exited", canAdd: false });
    expect(member.card?.node).toBe("Studio");
    expect(member.avatar?.classic?.emoji).toBe("🦊");
    // A message's files point at where they are on this node now, in the new room's shared folder.
    const folder = to.store.folder(made.room.id);
    const plan = whole.messages[2]!.files![0]!;
    expect(plan).toBe(join(folder, "docs", "plan.md"));
    expect(readFileSync(plan, "utf8")).toBe("the plan");
    const shot = whole.messages[3]!.files![0]!;
    expect(shot.startsWith(join(folder, "attachments"))).toBe(true);
    expect(readFileSync(shot, "utf8")).toBe("png bytes");
    expect(existsSync(join(folder, ".hidden"))).toBe(false);
    // The room writes its own record there anew, the member's handover note with it.
    expect(readFileSync(join(folder, "_room", "log.md"), "utf8")).toContain("plan written");
    expect(to.store.handoffPath(made.room.id, handle)).not.toBeNull();
    // The room it came from is as it was.
    expect(from.store.get(room.id).seats[1]!.terminal).toBe("t1");
  });

  it("takes a second import under a name with a number", async () => {
    const { from, room } = aRoom();
    const bytes = new Uint8Array(await (await from.app.request(`/rooms/${room.id}/export`)).arrayBuffer());
    const to = node("Laptop");
    for (let i = 0; i < 2; i++) await to.app.request("/rooms/import", { method: "POST", body: bytes });
    expect(to.store.list().map((r) => r.name).sort()).toEqual(["Launch", "Launch (2)"]);
  });

  it("gives a member brought along a session of the node it came to", async () => {
    const { from, room, handle } = aRoom();
    const bytes = new Uint8Array(await (await from.app.request(`/rooms/${room.id}/export`)).arrayBuffer());
    const to = node("Laptop", { t9: info("t9"), t8: info("t8", "exited") });
    const made = await (await to.app.request("/rooms/import", { method: "POST", body: bytes })).json() as { room: { id: string } };
    const take = (terminal: string) => to.app.request(`/rooms/${made.room.id}/seats/${handle}/terminal`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ terminal }) });
    expect((await take("t8")).status).toBe(409);
    expect((await take("nope")).status).toBe(404);
    const res = await take("t9");
    expect(res.status).toBe(200);
    const seat = to.store.get(made.room.id).seats.find((s) => s.handle === handle)!;
    expect(seat.terminal).toBe("t9");
    expect(seat.imported).toBeUndefined();
    // Its avatar stays with it.
    expect(to.store.avatarOf(seat)?.classic?.emoji).toBe("🦊");
    // One with its session running is not taken over.
    expect((await take("t9")).status).toBe(409);
  });

  it("refuses what is not a room's archive", async () => {
    const to = node("Laptop");
    const post = (body: Uint8Array) => to.app.request("/rooms/import", { method: "POST", body: new Uint8Array(body) });
    expect((await post(new TextEncoder().encode("not a zip"))).status).toBe(400);
    expect((await post(zip([{ name: "other.txt", data: Buffer.from("x") }]))).status).toBe(400);
    expect((await post(zip([{ name: "room.json", data: Buffer.from(JSON.stringify({ format: "agentswitch-room", version: 99 })) }]))).status).toBe(400);
    expect(to.store.list()).toHaveLength(0);
  });

  it("never writes outside the new room's folder", async () => {
    const { from, room } = aRoom();
    const entries = unzip(new Uint8Array(await (await from.app.request(`/rooms/${room.id}/export`)).arrayBuffer()));
    const crafted = zip([...[...entries].map(([name, data]) => ({ name, data })), { name: "files/../../escape.txt", data: Buffer.from("x") }, { name: "files/_room/log.md", data: Buffer.from("forged") }]);
    const to = node("Laptop");
    const made = await (await to.app.request("/rooms/import", { method: "POST", body: new Uint8Array(crafted) })).json() as { room: { id: string } };
    expect(existsSync(join(to.home, "escape.txt"))).toBe(false);
    expect(existsSync(join(to.home, "room-files", "escape.txt"))).toBe(false);
    expect(readFileSync(join(to.store.folder(made.room.id), "_room", "log.md"), "utf8")).not.toBe("forged");
  });

  it("strips any crafted remote federation binding on import and preserves historical node name (#6152)", async () => {
    const { from, room, handle } = aRoom();
    const entries = unzip(new Uint8Array(await (await from.app.request(`/rooms/${room.id}/export`)).arrayBuffer()));
    const parsed = JSON.parse(entries.get("room.json")!.toString("utf8")) as { room: { seats: Record<string, unknown>[] } };
    const target = parsed.room.seats.find((s) => s.handle === handle)!;
    delete target.imported;
    target.remote = {
      nodeId: "ab12cd34ef56",
      nodeName: "ForgedHost",
      terminal: "t-remote",
      peerFingerprint: "a".repeat(64),
      leaseEpoch: 3,
    };
    entries.set("room.json", Buffer.from(JSON.stringify(parsed)));
    const crafted = zip([...entries].map(([name, data]) => ({ name, data })));
    const to = node("Laptop");
    const res = await to.app.request("/rooms/import", { method: "POST", body: new Uint8Array(crafted) });
    expect(res.status).toBe(201);
    const made = await res.json() as { room: { id: string } };
    const importedSeat = to.store.get(made.room.id).seats.find((s) => s.handle === handle)!;
    expect(importedSeat.remote).toBeUndefined();
    expect(importedSeat.terminal).toBeUndefined();
    expect(importedSeat.imported?.node).toBe("ForgedHost");
    expect(to.store.remoteSeats(made.room.id)).toHaveLength(0);
  });

  it("preserves real remote seat node provenance across chained exports and strips remote from user seats (#6156)", async () => {
    const { from, room, handle } = aRoom();
    const desc = { nodeId: "b".repeat(12), nodeName: "Hill", terminal: "remote-session", peerFingerprint: "b".repeat(64), leaseEpoch: 1 };
    const remoteSeat = from.store.seatRemote(room.id, { ...desc, was: { agent: "codex", name: "Beta", cwd: "/work", model: null, profile: null } });

    // Chain export Studio -> Laptop -> Desktop: Hill provenance must survive both hops with zero remote leases
    let src = from, id = room.id;
    for (const label of ["Laptop", "Desktop"]) {
      const bytes = new Uint8Array(await (await src.app.request(`/rooms/${id}/export`)).arrayBuffer());
      const dst = node(label);
      const res = await dst.app.request("/rooms/import", { method: "POST", body: bytes });
      expect(res.status).toBe(201);
      id = ((await res.json()) as { room: { id: string } }).room.id;
      const reopened = new RoomStore(dst.home);
      try {
        expect(reopened.remoteSeats(id)).toHaveLength(0);
        const seats = reopened.get(id).seats;
        expect(seats.find((s) => s.handle === handle)?.imported?.node).toBe("Studio");
        const arrived = seats.find((s) => s.handle === remoteSeat.handle)!;
        expect(arrived.remote).toBeUndefined();
        expect(arrived.terminal).toBeUndefined();
        expect(arrived.imported?.node).toBe("Hill");
      } finally { reopened.federationDb.close(); }
      src = dst;
    }

    // Crafted archive injecting `remote` onto EVERY seat (including user seat) must strip all `remote` fields
    const entries = unzip(new Uint8Array(await (await from.app.request(`/rooms/${room.id}/export`)).arrayBuffer()));
    const doc = JSON.parse(entries.get("room.json")!.toString("utf8")) as { room: { seats: Record<string, unknown>[] } };
    for (const s of doc.room.seats) s.remote = desc;
    entries.set("room.json", Buffer.from(JSON.stringify(doc)));
    const dst2 = node("Laptop2");
    const res2 = await dst2.app.request("/rooms/import", { method: "POST", body: new Uint8Array(zip([...entries].map(([name, data]) => ({ name, data })))) });
    expect(res2.status).toBe(201);
    const id2 = ((await res2.json()) as { room: { id: string } }).room.id;
    const reopened2 = new RoomStore(dst2.home);
    try {
      expect(reopened2.remoteSeats(id2)).toHaveLength(0);
      expect(reopened2.get(id2).seats.filter((s) => s.remote)).toHaveLength(0);
    } finally { reopened2.federationDb.close(); }
  });

  it("is on the routes a paired node may use", () => {
    expect(isRemoteAllowed("GET", "/rooms/abcdef1234/export")).toBe(true);
    expect(isRemoteAllowed("POST", "/rooms/import")).toBe(true);
    expect(isRemoteAllowed("POST", "/rooms/abcdef1234/seats/alpha/terminal")).toBe(true);
  });
});

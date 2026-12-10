/** A room's stage (rooms/stage.ts, user #366-#368): a member's tab or terminal, or a file of the shared folder, put up
 *  for everyone to look at. Made-up names only. */

import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { mountRooms } from "../src/api/rooms.js";
import type { ApiDeps } from "../src/api/shared.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { RoomKit } from "../src/rooms/kit.js";
import { MAX_STAGE, RoomStore } from "../src/rooms/store.js";
import { stageItemFor, type StageSources } from "../src/rooms/stage.js";

const sources: StageSources = { tabsOf: (t) => (t === "t1" ? { browser: "work", tabs: [{ id: "b7", title: "Orders · Shop Admin", url: "https://admin.example.com/orders" }, { id: "b8", title: "Refund #2041", url: "https://admin.example.com/refunds/2041" }] } : { browser: null, tabs: [] }) };

function made() {
  const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-stage-")));
  const room = store.create({ name: "Release" });
  const a = store.seat(room.id, { terminal: "t1", was: { agent: "codex", name: "alpha", cwd: "/w", model: null, profile: null } });
  const b = store.seat(room.id, { terminal: "t2", was: { agent: "codex", name: "beta", cwd: "/w", model: null, profile: null } });
  return { store, room, a, b };
}

describe("the stage", () => {
  it("takes a member's tab (by words of its title or address, else the one used last), terminal, or a shared file", () => {
    const { store, room, a } = made();
    expect(stageItemFor(store, room.id, { kind: "tab", handle: a.handle }, sources)).toMatchObject({ kind: "tab", browser: "work", tab: "b7", handle: a.handle, title: "Orders · Shop Admin" });
    expect(stageItemFor(store, room.id, { kind: "tab", handle: a.handle, tab: "2041" }, sources)).toMatchObject({ tab: "b8" });
    expect(() => stageItemFor(store, room.id, { kind: "tab", handle: a.handle, tab: "nothing" }, sources)).toThrow(/None of/);
    expect(stageItemFor(store, room.id, { kind: "terminal", handle: a.handle }, sources)).toMatchObject({ kind: "terminal", terminal: "t1" });
    writeFileSync(join(store.folder(room.id), "plan.md"), "# Plan");
    expect(stageItemFor(store, room.id, { kind: "file", path: "plan.md" }, sources)).toMatchObject({ kind: "file", path: "plan.md", title: "plan.md" });
    expect(stageItemFor(store, room.id, { kind: "file", path: join(store.folder(room.id), "plan.md") }, sources)).toMatchObject({ path: "plan.md" });
    expect(() => stageItemFor(store, room.id, { kind: "file", path: "/etc/hosts" }, sources)).toThrow(/shared folder/);
    expect(() => stageItemFor(store, room.id, { kind: "file", path: "../x" }, sources)).toThrow();
  });

  it("puts the same one up once, the latest last, eight at most, and takes a member's down when it leaves", () => {
    const { store, room, a, b } = made();
    const tab = stageItemFor(store, room.id, { kind: "tab", handle: a.handle }, sources);
    store.stagePut(room.id, a.handle, tab);
    store.stagePut(room.id, "you", stageItemFor(store, room.id, { kind: "terminal", handle: b.handle }, sources));
    store.stagePut(room.id, a.handle, tab);
    expect(store.get(room.id).stage!.map((s) => s.kind)).toEqual(["terminal", "tab"]);
    for (let i = 0; i < 10; i++) { writeFileSync(join(store.folder(room.id), `f${i}.md`), "x"); store.stagePut(room.id, "you", stageItemFor(store, room.id, { kind: "file", path: `f${i}.md` }, sources)); }
    expect(store.get(room.id).stage).toHaveLength(MAX_STAGE);
    store.stagePut(room.id, a.handle, tab);
    store.unseat(room.id, a.handle);
    expect(store.get(room.id).stage!.some((s) => s.handle === a.handle)).toBe(false);
  });

  it("is put up and taken down by the user, and a terminal's screen read, through the service", async () => {
    const { store, room, a } = made();
    const app = new Hono();
    const host = { get: (id: string) => (id === "t1" ? { id, status: "working", notices: [], permissions: [], harness: "codex", name: "alpha", workdir: "/w", cwd: "/w", model: null, profile: null, statusSince: 0 } : null), lastTurn: () => null, list: () => [], screen: () => ({ rows: ["$ npm test", "", "ok 12"], cols: 80 }), browserKeyOf: (id: string) => (id === "t1" ? "work" : undefined) };
    mountRooms(app, { rooms: store, terminals: { host }, profileBrowsers: { get: () => ({ host: { list: () => [{ id: "b7", title: "Orders", url: "https://x.example", owner: { kind: "terminal", id: "t1" }, status: "idle", usedAt: 1 }] } }) } } as unknown as ApiDeps);
    const put = async (body: unknown) => app.request(`/rooms/${room.id}/stage`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    const term = await (await put({ kind: "terminal", handle: a.handle })).json() as { item: { id: string } };
    expect((await put({ kind: "tab", handle: a.handle })).status).toBe(201);
    const whole = await (await app.request(`/rooms/${room.id}`)).json() as { stage: { kind: string; by: string; browser?: string }[] };
    expect(whole.stage.map((s) => [s.kind, s.by])).toEqual([["terminal", "you"], ["tab", "you"]]);
    expect(whole.stage[1]!.browser).toBe("work");
    expect(await (await app.request(`/rooms/${room.id}/stage/${term.item.id}/screen`)).json()).toEqual({ rows: ["$ npm test", "", "ok 12"], cols: 80, status: "working" });
    expect((await app.request(`/rooms/${room.id}/stage/${term.item.id}`, { method: "DELETE" })).status).toBe(200);
    expect((await app.request(`/rooms/${room.id}/stage/${term.item.id}`, { method: "DELETE" })).status).toBe(404);
  });

  it("is in every member's Kit: room_update stage, room_info stage", async () => {
    const { store, room, a } = made();
    writeFileSync(join(store.folder(room.id), "report.md"), "# Report");
    const kit = new RoomKit({ store, seat: () => null, delivery: new RoomDelivery({ store, seat: () => null, home: "/Users/x" }), stageSources: sources });
    const put = await kit.call("t1", "room_update", { what: "stage", kind: "file", text: "report.md" });
    expect(put.text).toMatch(/On the stage: report.md/);
    expect((await kit.call("t1", "room_update", { what: "stage", kind: "tab", text: "refund" })).text).toMatch(/Refund #2041/);
    const listed = (await kit.call("t1", "room_info", { show: "stage" })).text;
    expect(listed).toContain(`put up by @${a.handle}`);
    const id = store.get(room.id).stage![0]!.id;
    expect((await kit.call("t1", "room_update", { what: "stage", kind: "off", text: id })).text).toMatch(/Taken off/);
  });
});

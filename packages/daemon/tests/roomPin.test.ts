/** A channel pinned by the user (user #371: 我可以把某个 topic 置顶): listed before the others, the latest pinned first. */

import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { mountRooms } from "../src/api/rooms.js";
import type { ApiDeps } from "../src/api/shared.js";
import { RoomStore } from "../src/rooms/store.js";

describe("pinned channels", () => {
  it("come first, the latest pinned first, and go back to their place when unpinned", async () => {
    let now = 1000;
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-pin-")), () => now);
    const app = new Hono();
    mountRooms(app, { rooms: store, terminals: { host: { get: () => null, list: () => [] } } } as unknown as ApiDeps);
    const a = store.create({ name: "A" }); now += 10;
    const b = store.create({ name: "B" }); now += 10;
    const c = store.create({ name: "C" }); now += 10;
    const names = async () => ((await (await app.request("/rooms")).json()) as { rooms: { name: string; pinnedAt?: number }[] }).rooms.map((r) => r.name);
    expect(await names()).toEqual(["C", "B", "A"]);
    const pin = (id: string, pinned: boolean) => app.request(`/rooms/${id}`, { method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ pinned }) });
    expect((await pin(a.id, true)).status).toBe(200); now += 10;
    await pin(b.id, true);
    expect(await names()).toEqual(["B", "A", "C"]);
    // Pinned again, it keeps its place among the pinned.
    now += 10; await pin(a.id, true);
    expect(await names()).toEqual(["B", "A", "C"]);
    await pin(b.id, false);
    expect(await names()).toEqual(["A", "C", "B"]);
    expect(store.get(b.id).pinnedAt).toBeUndefined();
    void c;
  });
});

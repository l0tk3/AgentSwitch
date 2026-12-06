/** A file under a member's folder, read by the room's screens (docs/chatroom-v0.md §9.3; user #934). */

import { mkdirSync, mkdtempSync, realpathSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { mountRooms } from "../src/api/rooms.js";
import type { ApiDeps } from "../src/api/shared.js";
import { RoomStore } from "../src/rooms/store.js";

function made(o: { withAccess?: boolean } = {}) {
  const base = realpathSync(mkdtempSync(join(tmpdir(), "as-roommf-")));
  const home = join(base, "as-home");
  const work = join(base, "work");
  const other = join(base, "other");
  const creds = join(work, "creds");
  for (const d of [home, work, join(work, "shots"), other, creds]) mkdirSync(d, { recursive: true });
  writeFileSync(join(work, "shots", "a.png"), "png bytes");
  writeFileSync(join(other, "secret.txt"), "not yours");
  writeFileSync(join(creds, "key"), "a key");
  symlinkSync(join(other, "secret.txt"), join(work, "out.txt"));
  writeFileSync(join(home, "token"), "the service's own");
  const store = new RoomStore(home, () => Date.now());
  const room = store.create({ name: "shots" });
  const seat = store.seat(room.id, { terminal: "t1", was: { agent: "claude-code", name: "web", cwd: work, model: null, profile: null } });
  const app = new Hono();
  const fileAccess = { home: base, denied: { roots: [home], exempt: [], readDenied: [creds] }, remote: () => ({ on: true, scopeOf: () => ({ mode: "home" }) }) };
  mountRooms(app, { rooms: store, terminals: { host: { get: () => null, list: () => [] } }, ...(o.withAccess === false ? {} : { fileAccess }) } as unknown as ApiDeps);
  const get = (path: string) => app.request(`/rooms/${room.id}/files/content?path=${encodeURIComponent(path)}`);
  return { base, home, work, other, creds, store, room, seat, get };
}

describe("a member's folder in its room", () => {
  it("gives a file under it, by its whole path", async () => {
    const { work, get } = made();
    const res = await get(join(work, "shots", "a.png"));
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toContain("image/png");
    expect(await res.text()).toBe("png bytes");
  });

  it("gives nothing outside it, through a link out of it, a credential place in it, or AgentSwitch's own home", async () => {
    const { work, other, creds, home, get } = made();
    expect((await get(join(other, "secret.txt"))).status).toBe(404);
    expect((await get(join(work, "out.txt"))).status).toBe(404);
    expect((await get(join(creds, "key"))).status).toBe(403);
    expect((await get(join(home, "token"))).status).toBeGreaterThanOrEqual(400);
    expect((await get(join(work, "shots"))).status).toBe(400);
    expect((await get(join(work, "nope.png"))).status).toBe(404);
    expect((await get(join(work, "shots", "..", "..", "other", "secret.txt"))).status).toBeGreaterThanOrEqual(400);
  });

  it("gives nothing once the member has left", async () => {
    const { work, store, room, seat, get } = made();
    store.unseat(room.id, seat.handle);
    expect((await get(join(work, "shots", "a.png"))).status).toBe(404);
  });

  it("gives nothing when the service does not say where its credentials are", async () => {
    const { work, get } = made({ withAccess: false });
    expect((await get(join(work, "shots", "a.png"))).status).toBe(404);
  });
});

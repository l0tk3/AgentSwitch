/** Settings › Storage (files/storage.ts, api/storage.ts; user #1031, #1034): what is measured and what goes — only the
 *  fixed places and only when each is a folder of its own, links as themselves, what is in use or not yet known left. */

import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, realpathSync, rmSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { afterEach, describe, expect, it, vi } from "vitest";
import { mountRooms } from "../src/api/rooms.js";
import type { ApiDeps } from "../src/api/shared.js";
import { mountStorage } from "../src/api/storage.js";
import { ReleaseUpdater } from "../src/files/releaseUpdate.js";
import { sizeOf, STALE_UPLOAD_MS, storagePlaces, StorageRefusal, type StorageDeps, type StorageKey } from "../src/files/storage.js";
import { AttachmentClaims, storageTerminalRules } from "../src/terminals/stateFiles.js";
import { RoomStore } from "../src/rooms/store.js";
import { KeptPictures } from "../src/sessions/pictures.js";

const roots: string[] = [];
afterEach(() => { for (const r of roots.splice(0)) rmSync(r, { recursive: true, force: true }); vi.unstubAllGlobals(); });

function base(): string {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), "as-storage-")));
  roots.push(dir);
  return dir;
}

function file(path: string, bytes: number): void {
  mkdirSync(join(path, ".."), { recursive: true });
  writeFileSync(path, "x".repeat(bytes));
}

function setUp(o: Partial<StorageDeps> & { readonly noKeeper?: boolean } = {}) {
  const dir = base();
  const home = join(dir, "home"), attachRoot = join(dir, "attach"), outside = join(dir, "outside");
  file(join(outside, "keep.bin"), 500);
  // A downloaded release, and the outcome of the last install.
  file(join(home, "release-update", "AgentSwitch-mac-arm64.zip"), 100);
  file(join(home, "release-update", "unpack", "AgentSwitch.app", "Contents", "x"), 50);
  file(join(home, "release-update", "result.json"), 7);
  // What was sent to terminals: a live one, an ended one, a held one (to be taken up again), something that is not a
  // terminal's, a link out.
  file(join(attachRoot, "aaaaaaaa", "a.png"), 10);
  file(join(attachRoot, "ffffffff", "another-service.png"), 15);
  file(join(attachRoot, "bbbbbbbb", "b.png"), 20);
  file(join(attachRoot, "eeeeeeee", "e.png"), 25);
  file(join(attachRoot, "not-an-id", "c.png"), 30);
  symlinkSync(outside, join(attachRoot, "cccccccc"));
  for (const id of ["aaaaaaaa", "bbbbbbbb", "cccccccc", "eeeeeeee"]) new AttachmentClaims(home).claim(join(attachRoot, id));
  // Uploads: one given up on, one just made, one that is not an upload's.
  file(join(home, "uploads", "0123456789ab", "old.txt"), 40);
  const old = new Date(Date.now() - STALE_UPLOAD_MS - 60_000);
  utimesSync(join(home, "uploads", "0123456789ab"), old, old);
  file(join(home, "uploads", "ba9876543210", "new.txt"), 41);
  file(join(home, "uploads", "README", "x"), 42);
  // Terminals' folders: an ended one, a held one, a live one.
  file(join(home, "terminals", "dddddddd", "settings.json"), 3);
  file(join(home, "terminals", "eeeeeeee", "meta.json"), 4);
  file(join(home, "terminals", "aaaaaaaa", "settings.json"), 5);
  const kept: string[] = [];
  const keepPicturesIn = (folder: string) => { kept.push(folder); return true; };
  const deps: StorageDeps = {
    home, attachRoot,
    terminalRules: storageTerminalRules(home, o.keepPicturesIn ?? keepPicturesIn),
    releaseBusy: () => false,
    terminalIds: () => new Set(["aaaaaaaa"]),
    terminalsSettled: () => true,
    keepPicturesIn,
    ...o,
  };
  const { keepPicturesIn: _keeper, ...noKeeper } = deps;
  const places = storagePlaces(o.noKeeper ? { ...noKeeper, terminalRules: storageTerminalRules(home, undefined) } : deps);
  const place = (key: StorageKey) => places.find((p) => p.key === key)!;
  return { dir, home, attachRoot, outside, kept, places, place };
}

describe("what may go", () => {
  it("measures a downloaded release without the last install's outcome, and leaves it while an update uses it", async () => {
    let busy = true;
    const { home, place } = setUp({ releaseBusy: () => busy });
    expect(await place("release-update").measure()).toEqual({ bytes: 150, items: 2 });
    expect(() => place("release-update").clear()).toThrow(StorageRefusal);
    expect(() => place("release-update").clear()).toThrow(expect.objectContaining({ code: "updating" }));
    expect(existsSync(join(home, "release-update", "AgentSwitch-mac-arm64.zip"))).toBe(true);
    busy = false;
    expect(place("release-update").clear()).toEqual({ bytes: 150, items: 2 });
    expect(readdirSync(join(home, "release-update"))).toEqual(["result.json"]);
  });

  it("removes what was sent to terminals that are gone, keeps a live one's, a held one's and anything else, and a link goes as itself", async () => {
    const { attachRoot, outside, kept, place } = setUp();
    const measured = await place("attachments").measure();
    expect(measured.items).toBe(2);
    expect(measured.bytes).toBeLessThan(500);
    expect(place("attachments").clear().items).toBe(2);
    expect(readdirSync(attachRoot).sort()).toEqual(["aaaaaaaa", "eeeeeeee", "ffffffff", "not-an-id"]);
    expect(existsSync(join(outside, "keep.bin"))).toBe(true);
    expect(kept.map((k) => k.split("/").pop()).sort()).toEqual(["bbbbbbbb", "cccccccc"]);
  });

  it("removes no terminal's things until the terminals the last service left are taken up again", () => {
    let settled = false;
    const { attachRoot, home, place } = setUp({ terminalsSettled: () => settled });
    expect(() => place("attachments").clear()).toThrow(StorageRefusal);
    expect(() => place("terminal-files").clear()).toThrow(StorageRefusal);
    expect(() => place("attachments").clear()).toThrow(expect.objectContaining({ code: "starting" }));
    expect(existsSync(join(attachRoot, "bbbbbbbb"))).toBe(true);
    expect(existsSync(join(home, "terminals", "dddddddd"))).toBe(true);
    settled = true;
    expect(place("terminal-files").clear().items).toBe(1);
  });

  it("leaves what is a terminal's whose hold cannot be told, and says so (review #1165)", () => {
    const { home, attachRoot, place } = setUp();
    file(join(home, "terminals", "bbbbbbbb", "meta.json"), 2);
    chmodSync(join(home, "terminals", "bbbbbbbb"), 0o000);
    try {
      const cleared = place("attachments").clear();
      expect(cleared.left).toContain("读不出");
      expect(cleared.held).toEqual([{ code: "unsure", count: 1 }]);
      expect(existsSync(join(attachRoot, "bbbbbbbb", "b.png"))).toBe(true);
    } finally {
      chmodSync(join(home, "terminals", "bbbbbbbb"), 0o755);
    }
    expect(existsSync(join(home, "terminals", "bbbbbbbb", "meta.json"))).toBe(true);
  });

  it("both reasons to leave some, said apart (review #1850)", () => {
    const { home, place } = setUp({ keepPicturesIn: (folder) => !folder.endsWith("cccccccc") });
    file(join(home, "terminals", "bbbbbbbb", "meta.json"), 2);
    chmodSync(join(home, "terminals", "bbbbbbbb"), 0o000);
    try {
      const cleared = place("attachments").clear();
      expect(cleared.left).toBe("1 个终端的附件里有图片没能留副本，先没删，1 个终端读不出是否还要接回，先没删");
      expect(cleared.held).toEqual([{ code: "pictures", count: 1 }, { code: "unsure", count: 1 }]);
    } finally {
      chmodSync(join(home, "terminals", "bbbbbbbb"), 0o755);
    }
  });

  it("with no copies made here, leaves a folder with pictures and says why; one without goes (review #1188)", () => {
    const { attachRoot, home, outside, place } = setUp({ noKeeper: true });
    file(join(attachRoot, "dddddddd", "notes.txt"), 5);
    new AttachmentClaims(home).claim(join(attachRoot, "dddddddd"));
    const cleared = place("attachments").clear();
    expect(cleared.items).toBe(2);   // dddddddd, and the link (not what it points at)
    expect(existsSync(join(outside, "keep.bin"))).toBe(true);
    expect(cleared.left).toContain("不保存会话图片");
    expect(cleared.held).toEqual([{ code: "no-copies", count: 1 }]);
    expect(existsSync(join(attachRoot, "bbbbbbbb", "b.png"))).toBe(true);
    expect(existsSync(join(attachRoot, "dddddddd"))).toBe(false);
  });

  it("leaves a folder whose pictures could not be kept, and says so", () => {
    const { attachRoot, place } = setUp({ keepPicturesIn: (folder) => !folder.endsWith("bbbbbbbb") });
    const cleared = place("attachments").clear();
    expect(cleared.items).toBe(1);
    expect(cleared.left).toContain("1 个");
    expect(cleared.held).toEqual([{ code: "pictures", count: 1 }]);
    expect(existsSync(join(attachRoot, "bbbbbbbb", "b.png"))).toBe(true);
  });

  it("removes uploads not sent on within a day, and nothing else there", async () => {
    const { home, place } = setUp();
    expect(await place("uploads").measure()).toEqual({ bytes: 40, items: 1 });
    place("uploads").clear();
    expect(readdirSync(join(home, "uploads")).sort()).toEqual(["README", "ba9876543210"]);
  });

  it("removes the folders of ended terminals, not a held one's nor a live one's", async () => {
    const { home, place } = setUp();
    expect(await place("terminal-files").measure()).toEqual({ bytes: 3, items: 1 });
    place("terminal-files").clear();
    expect(readdirSync(join(home, "terminals")).sort()).toEqual(["aaaaaaaa", "eeeeeeee"]);
  });

  it("neither measures nor empties a place that is a link, or under one", async () => {
    const dir = base();
    const home = join(dir, "home"), elsewhere = join(dir, "elsewhere");
    file(join(elsewhere, "0123456789ab", "x"), 40);
    const old = new Date(Date.now() - STALE_UPLOAD_MS - 60_000);
    utimesSync(join(elsewhere, "0123456789ab"), old, old);
    file(join(elsewhere, "AgentSwitch-mac-arm64.zip"), 9);
    file(join(elsewhere, "dddddddd", "settings.json"), 3);
    mkdirSync(home);
    for (const name of ["uploads", "release-update", "terminals"]) symlinkSync(elsewhere, join(home, name));
    const attachParent = join(dir, "tmp");
    mkdirSync(attachParent);
    symlinkSync(elsewhere, join(attachParent, "agentswitch-attach"));
    const places = storagePlaces({ home, terminalRules: storageTerminalRules(home, () => true), attachRoot: join(attachParent, "agentswitch-attach"), releaseBusy: () => false, terminalIds: () => new Set(), terminalsSettled: () => true, keepPicturesIn: () => true });
    for (const p of places) {
      expect(await p.measure()).toEqual({ bytes: 0, items: 0 });
      expect(p.clear()).toEqual({ bytes: 0, items: 0 });
    }
    expect(readdirSync(elsewhere).sort()).toEqual(["0123456789ab", "AgentSwitch-mac-arm64.zip", "dddddddd"]);
  });

  it("empties the kept copies of pictures through their keeper", async () => {
    const dir = base();
    file(join(dir, "pictures", "a.png"), 9);
    let cleared = 0;
    const { place } = setUp({ pictures: { folder: () => join(dir, "pictures"), clear: () => { cleared += 1; return { bytes: 9, items: 1 }; } } });
    expect(await place("kept-pictures").measure()).toEqual({ bytes: 9, items: 1 });
    expect(place("kept-pictures").clear()).toEqual({ bytes: 9, items: 1 });
    expect(cleared).toBe(1);
  });

  it("has the keeper of pictures empty its own folder only, and say what went", () => {
    const dir = base();
    file(join(dir, "pictures", "a.png"), 9);
    file(join(dir, "pictures", "b.jpg"), 6);
    const keeper = new KeptPictures(join(dir, "pictures"));
    expect(keeper.clear()).toEqual({ bytes: 15, items: 2 });
    expect(readdirSync(join(dir, "pictures"))).toEqual([]);
    expect(new KeptPictures(join(dir, "missing")).clear()).toEqual({ bytes: 0, items: 0 });
    file(join(dir, "elsewhere", "c.png"), 4);
    symlinkSync(join(dir, "elsewhere"), join(dir, "linked"));
    expect(new KeptPictures(join(dir, "linked")).clear()).toEqual({ bytes: 0, items: 0 });
    expect(existsSync(join(dir, "elsewhere", "c.png"))).toBe(true);
  });

  it("walks to the copies' folder from the home: a link above it is not followed to measure, clear, keep or show (review #1128)", async () => {
    const dir = base();
    const home = join(dir, "home");
    file(join(dir, "elsewhere", "pictures", "c.png"), 4);
    mkdirSync(home);
    symlinkSync(join(dir, "elsewhere"), join(home, "sessions"));
    const keeper = new KeptPictures(join(home, "sessions", "pictures"), { root: home });
    expect(keeper.folder()).toBeNull();
    expect(keeper.clear()).toEqual({ bytes: 0, items: 0 });
    file(join(dir, "sent", "a.png"), 9);
    expect(keeper.keepIn(join(dir, "sent"))).toEqual({ kept: 0, failed: 1 });
    expect(readdirSync(join(dir, "elsewhere", "pictures"))).toEqual(["c.png"]);
    const { place } = setUp({ pictures: { folder: () => keeper.folder(), clear: () => keeper.clear() } });
    expect(await place("kept-pictures").measure()).toEqual({ bytes: 0, items: 0 });
    // A folder of its own: made under the home as the first copy is kept, and found again.
    const own = join(dir, "own");
    mkdirSync(own);
    const mine = new KeptPictures(join(own, "sessions", "pictures"), { root: own });
    expect(mine.keepIn(join(dir, "sent"))).toEqual({ kept: 1, failed: 0 });
    expect(mine.folder()).toBe(join(realpathSync(own), "sessions", "pictures"));
    expect(mine.clear()).toEqual({ bytes: 9, items: 1 });
  });

  it("a picture there but not to be read now is one not kept; one gone is nothing to keep (review #1129)", () => {
    const dir = base();
    file(join(dir, "sent", "a.png"), 9);
    chmodSync(join(dir, "sent"), 0o444);   // listed, but not looked into
    try {
      expect(new KeptPictures(join(dir, "pictures")).keepIn(join(dir, "sent"))).toEqual({ kept: 0, failed: 1 });
    } finally {
      chmodSync(join(dir, "sent"), 0o755);
    }
    symlinkSync(join(dir, "nowhere.png"), join(dir, "sent", "gone.png"));
    expect(new KeptPictures(join(dir, "pictures")).keepIn(join(dir, "sent"))).toEqual({ kept: 1, failed: 0 });
  });

  it("tells a picture that could not be kept from one that is not to be", () => {
    const dir = base();
    file(join(dir, "sent", "a.png"), 9);
    file(join(dir, "sent", "empty.png"), 0);
    file(join(dir, "sent", "notes.txt"), 9);
    expect(new KeptPictures(join(dir, "pictures")).keepIn(join(dir, "sent"))).toEqual({ kept: 1, failed: 0 });
    // Its folder cannot be made: under a file.
    file(join(dir, "blocked"), 1);
    expect(new KeptPictures(join(dir, "blocked", "pictures")).keepIn(join(dir, "sent"))).toEqual({ kept: 0, failed: 1 });
    expect(new KeptPictures(join(dir, "pictures")).keepIn(join(dir, "missing"))).toEqual({ kept: 0, failed: 0 });
  });

  it("says what of the orphaned shared folders went to the Trash", async () => {
    const dir = base();
    file(join(dir, "room-files", "aaaaaa", "a.txt"), 11);
    file(join(dir, "room-files", "bbbbbb", "b.txt"), 12);
    let orphans = [join(dir, "room-files", "aaaaaa"), join(dir, "room-files", "bbbbbb")];
    const { place } = setUp({
      orphanRoomFolders: () => orphans,
      // One the Trash could not take stays.
      sweepRoomFolders: () => { rmSync(orphans[0]!, { recursive: true }); orphans = [orphans[1]!]; },
    });
    expect(await place("room-folders").measure()).toEqual({ bytes: 23, items: 2 });
    expect(place("room-folders").clear()).toMatchObject({ bytes: 11, items: 1 });
  });

  it("counts a link as itself", async () => {
    const dir = base();
    file(join(dir, "big"), 1000);
    symlinkSync(join(dir, "big"), join(dir, "link"));
    expect((await sizeOf(join(dir, "link"))).bytes).toBeLessThan(1000);
  });
});

describe("a room's shared folder", () => {
  function room() {
    const dir = base();
    const home = join(dir, "home");
    mkdirSync(home);
    const store = new RoomStore(home, () => Date.now());
    const made = store.create({ name: "files" });
    const folder = store.folder(made.id);
    file(join(folder, "a.png"), 10);
    file(join(folder, "shots", "deep", "b.png"), 20);
    file(join(folder, "_room", "README.md"), 5);
    file(join(dir, "outside", "secret.txt"), 30);
    symlinkSync(join(dir, "outside", "secret.txt"), join(folder, "link.txt"));
    symlinkSync(join(dir, "outside"), join(folder, "out"));
    return { dir, home, store, id: made.id, folder };
  }

  it("deletes the files asked for, and folders left empty by it, nothing else", () => {
    const { dir, store, id, folder } = room();
    const results = store.removeFiles(id, ["a.png", "shots/deep/b.png", "_room/README.md", "_ROOM/README.md", "link.txt", "out/secret.txt", "../home", "missing.png"]);
    expect(results.map((r) => r.size ?? r.error)).toEqual([10, 20, "房间自己的记录不能在这里删", "房间自己的记录不能在这里删", "不是文件", "bad path", "bad path", "这个文件不在共享文件夹里了"]);
    // Said by code too, for the apps' own language (review #1773).
    expect(results.map((r) => r.code ?? null)).toEqual([null, null, "record", "record", "not-file", "bad-path", "bad-path", "gone"]);
    expect(existsSync(join(folder, "a.png"))).toBe(false);
    expect(existsSync(join(folder, "shots"))).toBe(false);
    expect(existsSync(join(folder, "_room", "README.md"))).toBe(true);
    expect(existsSync(join(dir, "outside", "secret.txt"))).toBe(true);
  });

  it("lists the newest of all, not of the first come to (review #1787)", () => {
    const { store, id, folder } = room();
    for (let i = 0; i < 505; i++) file(join(folder, "a", `f${String(i).padStart(3, "0")}.txt`), 1);
    const newest = join(folder, "z", "newest.txt");
    file(newest, 1);
    utimesSync(newest, new Date(Date.now() + 60_000), new Date(Date.now() + 60_000));
    const listed = store.files(id);
    expect([listed.files.length, listed.files[0]!.path, listed.more]).toEqual([500, "z/newest.txt", true]);
  });

  it("deletes nothing when the room's folder is a link", () => {
    const { dir, home, store, id, folder } = room();
    rmSync(folder, { recursive: true });
    file(join(dir, "elsewhere", "a.png"), 10);
    symlinkSync(join(dir, "elsewhere"), join(home, "room-files", id));
    expect(store.removeFiles(id, ["a.png"])[0]!.error).toBeDefined();
    expect(existsSync(join(dir, "elsewhere", "a.png"))).toBe(true);
  });

  it("finds no orphaned shared folders under a root that is a link", () => {
    const dir = base();
    const home = join(dir, "home");
    file(join(dir, "elsewhere", "zzzzzz", "x"), 1);
    mkdirSync(home);
    symlinkSync(join(dir, "elsewhere"), join(home, "room-files"));
    const store = new RoomStore(home, () => Date.now(), () => { throw new Error("nothing goes to the Trash"); });
    expect(store.orphanFolders()).toEqual([]);
    store.sweep();
    expect(existsSync(join(dir, "elsewhere", "zzzzzz", "x"))).toBe(true);
  });

  it("is deleted from over the API, and the freed bytes said", async () => {
    const { store, id } = room();
    const app = new Hono();
    mountRooms(app, { rooms: store, terminals: { host: { get: () => null, list: () => [] } } } as unknown as ApiDeps);
    const res = await app.request(`/rooms/${id}/files/remove`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ paths: ["a.png"] }) });
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ freed: 10, results: [{ path: "a.png", size: 10 }] });
  });
});

describe("a release downloaded and waiting", () => {
  /** A Mac's, whatever this machine is (CI runs these on Linux, whose asset is the runtime's). */
  const MAC = { platform: "darwin", arch: "arm64" } as const;
  it("is still waiting after a look again finds the same release, and not once a newer one is out", async () => {
    const home = base();
    const updater = new ReleaseUpdater(home, "0.2.0", "/Applications/AgentSwitch.app", MAC);
    const asset = "AgentSwitch-mac-arm64.zip";
    const release = (version: string) => ({ tag_name: `v${version}`, assets: [{ name: asset, browser_download_url: `https://github.com/l0tk3/AgentSwitch/releases/download/v${version}/${asset}`, digest: `sha256:${"a".repeat(64)}` }] });
    (updater as unknown as { state: Record<string, unknown> }).state = { current: "0.2.0", supported: true, phase: "ready", staged: "0.3.0" };
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify(release("0.3.0")))));
    expect(await updater.check()).toMatchObject({ phase: "ready", staged: "0.3.0" });
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify(release("0.4.0")))));
    const after = await updater.check();
    expect(after).toMatchObject({ phase: "checked", available: "0.4.0" });
    expect(after.staged).toBeUndefined();
  });

  it("a look that comes back after the download began does not take `downloading` away (review #1129)", async () => {
    const home = base();
    const updater = new ReleaseUpdater(home, "0.2.0", "/Applications/AgentSwitch.app", MAC);
    const asset = "AgentSwitch-mac-arm64.zip";
    const release = { tag_name: "v0.3.0", assets: [{ name: asset, browser_download_url: `https://github.com/l0tk3/AgentSwitch/releases/download/v0.3.0/${asset}`, digest: `sha256:${"a".repeat(64)}` }] };
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify(release))));
    await updater.check();
    let answer: (r: Response) => void = () => {};
    vi.stubGlobal("fetch", vi.fn((url: string) => String(url).includes("/releases/latest")
      ? new Promise<Response>((resolve) => { answer = resolve; })
      : new Promise<Response>(() => {})));   // the download: under way, for the length of the test
    const late = updater.check();
    updater.prepare("0.3.0");
    expect(updater.snapshot().phase).toBe("downloading");
    answer(new Response(JSON.stringify(release)));
    expect(await late).toMatchObject({ phase: "downloading" });
    expect(updater.snapshot().phase).toBe("downloading");
  });
});

describe("over the API", () => {
  it("reports each room and each place, and clears what is asked for in a fixed order", async () => {
    const dir = base();
    const home = join(dir, "home");
    mkdirSync(home);
    const store = new RoomStore(home, () => Date.now());
    const made = store.create({ name: "big" });
    file(join(store.folder(made.id), "a.bin"), 64);
    file(join(home, "release-update", "x.zip"), 100);
    const app = new Hono();
    mountStorage(app, { home, rooms: store, terminals: { host: { list: () => [] }, attachDir: join(dir, "attach") } } as unknown as ApiDeps, { releaseBusy: () => false });
    const report = await (await app.request("/storage")).json() as { rooms: { id: string; bytes: number }[]; places: { key: string; bytes: number }[] };
    expect(report.rooms.find((r) => r.id === made.id)?.bytes).toBeGreaterThanOrEqual(64);
    expect(report.places.find((p) => p.key === "release-update")?.bytes).toBe(100);
    const res = await app.request("/storage/clear", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ keys: ["uploads", "release-update"] }) });
    expect(res.status).toBe(200);
    const done = await res.json() as { results: { key: string; bytes: number }[] };
    expect(done.results).toEqual([{ key: "release-update", bytes: 100, items: 1 }, { key: "uploads", bytes: 0, items: 0 }]);
    // Said by code too, for the client's own language (user #1752): a place this node has not.
    const absent = await (await app.request("/storage/clear", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ keys: ["kept-pictures"] }) })).json() as { results: unknown[] };
    expect(absent.results).toEqual([{ key: "kept-pictures", bytes: 0, items: 0, error: "这台节点没有这一项", code: "absent" }]);
    const bad = await app.request("/storage/clear", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ keys: ["vault"] }) });
    expect(bad.status).toBe(400);
  });

  it("does not measure a room's folder that is a link, nor one under a shared-folders root that is (review #1128)", async () => {
    const dir = base();
    const home = join(dir, "home");
    mkdirSync(home);
    const store = new RoomStore(home, () => Date.now());
    const made = store.create({ name: "linked" });
    file(join(dir, "elsewhere", "big.bin"), 500);
    rmSync(store.folderPath(made.id), { recursive: true, force: true });
    mkdirSync(join(home, "room-files"), { recursive: true });
    symlinkSync(join(dir, "elsewhere"), store.folderPath(made.id));
    const app = new Hono();
    mountStorage(app, { home, rooms: store } as unknown as ApiDeps, { releaseBusy: () => false });
    const read = async () => ((await (await app.request("/storage")).json()) as { rooms: { id: string; bytes: number }[] }).rooms.find((r) => r.id === made.id)?.bytes;
    expect(await read()).toBe(0);
    rmSync(store.folderPath(made.id));
    rmSync(join(home, "room-files"), { recursive: true });
    mkdirSync(join(dir, "other", made.id), { recursive: true });
    file(join(dir, "other", made.id, "big.bin"), 500);
    symlinkSync(join(dir, "other"), join(home, "room-files"));
    expect(await read()).toBe(0);
  });
});

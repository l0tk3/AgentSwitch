import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { createHash } from "node:crypto";
import { describe, expect, it } from "vitest";
import { EngineStore } from "../src/browser/engine/store.js";
import { EngineUpdater, type EngineSource, type UpdateDeps } from "../src/browser/engine/update.js";
import { activePlaywright } from "../src/browser/engine/loader.js";
import { camoufoxReleases, camoufoxSupported, firefoxOf, MIN_CAMOUFOX_BUILD, isNewerCamoufox, newestCamoufox, playwrightRelease } from "../src/browser/engine/releases.js";

const root = () => join(realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-engine-"))), "engine");
const sha256 = (text: string) => `sha256:${createHash("sha256").update(text).digest("hex")}`;
const sha512 = (text: string) => `sha512-${createHash("sha512").update(text).digest("base64")}`;

/** An unpacked copy as an update would leave it in `incoming`. */
function unpacked(store: EngineStore, part: "camoufox" | "playwright", marker: string): string {
  const dir = store.incoming(part);
  writeFileSync(join(dir, "marker.txt"), marker);
  return dir;
}

/** What a copy says of itself, made up. */
const note = (version: string, installedAt = 1) => ({ version, digest: "sha256:aa", bytes: 1, installedAt });
const one = (store: EngineStore, part: "camoufox" | "playwright", marker: string, version: string) =>
  store.switchTo([{ part, from: unpacked(store, part, marker), note: note(version) }]);
/** A playwright-core as an update unpacks it: its export says which copy it is. */
function playwrightCopy(store: EngineStore, version: string): string {
  const dir = store.incoming("playwright");
  mkdirSync(join(dir, "node_modules", "playwright-core"), { recursive: true });
  writeFileSync(join(dir, "node_modules", "playwright-core", "package.json"), JSON.stringify({ name: "playwright-core", version, main: "index.js" }));
  writeFileSync(join(dir, "node_modules", "playwright-core", "index.js"), `module.exports = { copy: ${JSON.stringify(version)} };`);
  return dir;
}

describe("the engine's folder (docs/browser-v0.md §7.3; review #1069 §2, §3)", () => {
  it("has nothing installed at first", () => {
    const store = new EngineStore(root());
    expect(store.installed("camoufox")).toBeNull();
    expect(store.installed("playwright")).toBeNull();
    expect(existsSync(store.dir("camoufox"))).toBe(false);
  });

  it("puts a new Camoufox at a folder of its own and deletes the one it replaces: one copy after, and what it says of itself", () => {
    const store = new EngineStore(root());
    one(store, "camoufox", "one", "156.0.1-beta.39");
    const first = store.dir("camoufox");
    expect(readFileSync(join(first, "marker.txt"), "utf8")).toBe("one");
    expect(store.installed("camoufox")).toEqual(note("156.0.1-beta.39"));
    one(store, "camoufox", "two", "156.0.1-beta.36");
    expect(store.dir("camoufox")).not.toBe(first);
    expect(readFileSync(join(store.dir("camoufox"), "marker.txt"), "utf8")).toBe("two");
    expect(store.installed("camoufox")?.version).toBe("156.0.1-beta.36");
    // Nothing but the list and the copy in use: no archive, no copy replaced, no folder of an update.
    expect(readdirSync(store.root).sort()).toEqual(["active.json", "camoufox"]);
    expect(readdirSync(join(store.root, "camoufox"))).toEqual([basename(store.dir("camoufox"))]);
  });

  it("switches the pair in one step: a part that cannot be put in place leaves both as they were (A2)", () => {
    const store = new EngineStore(root());
    store.switchTo([{ part: "camoufox", from: unpacked(store, "camoufox", "old fox"), note: note("156.0.1-beta.36") },
      { part: "playwright", from: unpacked(store, "playwright", "old pw"), note: note("1.65.1") }]);
    const before = { fox: store.dir("camoufox"), pw: store.dir("playwright") };
    const fox = unpacked(store, "camoufox", "new fox");
    const pw = unpacked(store, "playwright", "new pw");
    rmSync(pw, { recursive: true });   // the second part cannot be moved in, after the first was
    expect(() => store.switchTo([{ part: "camoufox", from: fox, note: note("156.0.1-beta.39") }, { part: "playwright", from: pw, note: note("1.66.0") }])).toThrow();
    expect(store.installed("camoufox")?.version).toBe("156.0.1-beta.36");
    expect(store.installed("playwright")?.version).toBe("1.65.1");
    expect(store.dir("camoufox")).toBe(before.fox);
    expect(readFileSync(join(store.dir("camoufox"), "marker.txt"), "utf8")).toBe("old fox");
    expect(readFileSync(join(store.dir("playwright"), "marker.txt"), "utf8")).toBe("old pw");
    // The new Camoufox moved in is gone again, the old one is still there.
    expect(readdirSync(join(store.root, "camoufox"))).toEqual([basename(before.fox)]);
  });

  it("a newer Playwright is loaded from its own files, not from Node's cache of the copy before (A1)", () => {
    const store = new EngineStore(root());
    store.switchTo([{ part: "playwright", from: playwrightCopy(store, "1.65.1"), note: note("1.65.1") }]);
    const first = activePlaywright(store);
    expect(first).toMatchObject({ from: "installed", version: "1.65.1" });
    expect(first.require("playwright-core")).toEqual({ copy: "1.65.1" });
    store.switchTo([{ part: "playwright", from: playwrightCopy(store, "1.66.0"), note: note("1.66.0") }]);
    const second = activePlaywright(store);
    expect(second).toMatchObject({ from: "installed", version: "1.66.0" });
    expect(second.require("playwright-core")).toEqual({ copy: "1.66.0" });
    // The copy before may still be loaded in this process: it stays until the service next starts.
    expect(first.require("playwright-core")).toEqual({ copy: "1.65.1" });
    expect(readdirSync(join(store.root, "playwright"))).toHaveLength(2);
    store.sweep();
    expect(readdirSync(join(store.root, "playwright"))).toEqual([basename(store.dir("playwright"))]);
  });

  it("clears what an interrupted update left behind, and leaves the copies in use alone", () => {
    const store = new EngineStore(root());
    one(store, "playwright", "kept", "1.65.1");
    const half = store.incoming("camoufox");
    writeFileSync(join(half, "camoufox.zip.part"), "half of a download");
    mkdirSync(join(store.root, "playwright", "previous-1a2b"), { recursive: true });
    writeFileSync(join(store.root, "stray.zip"), "an archive");
    writeFileSync(join(store.root, "active.json.1a2b.tmp"), "{");
    const removed = store.sweep();
    expect(removed.length).toBe(4);
    expect(readdirSync(store.root).sort()).toEqual(["active.json", "playwright"]);
    expect(readdirSync(join(store.root, "playwright"))).toEqual([basename(store.dir("playwright"))]);
    expect(readFileSync(join(store.dir("playwright"), "marker.txt"), "utf8")).toBe("kept");
  });

  it("a list that cannot be read: nothing counts as installed, nothing is swept, nothing is switched", () => {
    const store = new EngineStore(root());
    one(store, "camoufox", "one", "156.0.1-beta.39");
    const inUse = store.dir("camoufox");
    writeFileSync(join(store.root, "active.json"), "{not json");
    expect(store.installed("camoufox")).toBeNull();
    expect(store.sweep()).toEqual([]);
    expect(existsSync(inUse)).toBe(true);
    expect(() => one(store, "camoufox", "two", "156.0.1-beta.40")).toThrow("读不出来");
    expect(readdirSync(join(store.root, "camoufox"))).toEqual([basename(inUse)]);
    expect(store.problem()).toContain("active.json");
  });

  it("a list there but not as it is written is not read at all: nothing swept, nothing switched (review #1144)", () => {
    const lists: [string, (root: string) => void][] = [
      ["a folder", (r) => { rmSync(join(r, "active.json")); mkdirSync(join(r, "active.json")); }],
      ["a list at the top", (r) => writeFileSync(join(r, "active.json"), "[]")],
      ["an entry with no version", (r) => writeFileSync(join(r, "active.json"), JSON.stringify({ camoufox: JSON.parse(readFileSync(join(r, "active.json"), "utf8")).camoufox, playwright: { folder: "x", installed: { digest: "d" } } }))],
      ["an entry that is not one", (r) => writeFileSync(join(r, "active.json"), JSON.stringify({ camoufox: JSON.parse(readFileSync(join(r, "active.json"), "utf8")).camoufox, playwright: "x" }))],
    ];
    for (const [what, spoil] of lists) {
      const store = new EngineStore(root());
      one(store, "camoufox", "one", "156.0.1-beta.39");
      const inUse = store.dir("camoufox");
      mkdirSync(join(store.root, "incoming-camoufox-1a2b"));
      spoil(store.root);
      expect(store.installed("camoufox"), what).toBeNull();
      expect(store.sweep(), what).toEqual([]);
      expect(existsSync(inUse), what).toBe(true);
      expect(() => one(store, "camoufox", "two", "156.0.1-beta.40"), what).toThrow("读不出来");
      expect(() => store.remove("playwright"), what).toThrow("读不出来");
    }
  });

  it("a copy from before the list whose note cannot be read is kept, as not in use, until it is replaced (review #1144)", () => {
    const store = new EngineStore(root());
    for (const part of ["camoufox", "playwright"] as const) {
      mkdirSync(join(store.root, part, "current"), { recursive: true });
      writeFileSync(join(store.root, part, "current", "installed.json"), "{half");
    }
    mkdirSync(join(store.root, "playwright", "previous-1a2b"));
    expect(store.installed("camoufox")).toBeNull();
    store.sweep();
    expect(readdirSync(join(store.root, "playwright"))).toEqual(["current"]);
    one(store, "camoufox", "new", "156.0.1-beta.39");
    expect(readdirSync(join(store.root, "camoufox"))).toEqual([basename(store.dir("camoufox"))]);
    store.sweep();
    expect(readdirSync(join(store.root, "playwright"))).toEqual(["current"]);
    expect(store.installed("playwright")).toBeNull();
    store.remove("playwright");
    store.sweep();
    expect(readdirSync(join(store.root, "playwright"))).toEqual([]);
  });

  it("a list with a key it does not know, or naming a copy that is not there, sweeps nothing (review #1179)", () => {
    for (const spoil of [
      (list: Record<string, unknown>) => ({ camoufx: list.camoufox }),
      (list: Record<string, unknown>) => ({ camoufox: { ...(list.camoufox as object), folder: "156.0.1-beta.39-0000000" } }),
    ]) {
      const store = new EngineStore(root());
      one(store, "camoufox", "one", "156.0.1-beta.39");
      const inUse = store.dir("camoufox");
      mkdirSync(join(store.root, "incoming-camoufox-1a2b"));
      writeFileSync(join(store.root, "active.json"), JSON.stringify(spoil(JSON.parse(readFileSync(join(store.root, "active.json"), "utf8")))));
      expect(store.installed("camoufox")).toBeNull();
      expect(store.sweep()).toEqual([]);
      expect(existsSync(inUse)).toBe(true);
    }
    // A copy the list names gone: not installed (so it is fetched anew), nothing swept until it is.
    const store = new EngineStore(root());
    one(store, "camoufox", "one", "156.0.1-beta.39");
    rmSync(store.dir("camoufox"), { recursive: true });
    mkdirSync(join(store.root, "incoming-camoufox-1a2b"));
    expect(store.installed("camoufox")).toBeNull();
    expect(store.listed("camoufox")).toBe(true);
    expect(store.sweep()).toEqual([]);
    one(store, "camoufox", "two", "156.0.1-beta.39");
    expect(store.installed("camoufox")?.version).toBe("156.0.1-beta.39");
    expect(store.sweep()).toHaveLength(1);
  });

  it("a name that is one kept but for its case sweeps nothing: one file on a disk that does not tell case apart (review #1195)", () => {
    const spoils: [string, (store: EngineStore) => void][] = [
      ["the list's folder", (store) => {
        const list = JSON.parse(readFileSync(join(store.root, "active.json"), "utf8"));
        list.camoufox.folder = list.camoufox.folder.replace("beta", "Beta");
        writeFileSync(join(store.root, "active.json"), JSON.stringify(list));
      }],
      ["a copy's folder", (store) => renameSync(store.dir("camoufox"), store.dir("camoufox").replace("beta", "Beta"))],
      ["a part's folder", (store) => renameSync(join(store.root, "camoufox"), join(store.root, "CAMOUFOX"))],
      ["the list", (store) => renameSync(join(store.root, "active.json"), join(store.root, "ACTIVE.JSON"))],
      // A part the list does not name, with only an old copy spelt otherwise (review #1218).
      ["an old copy's folder", (store) => mkdirSync(join(store.root, "playwright", "Current"), { recursive: true })],
    ];
    const all = (dir: string): string[] => readdirSync(dir, { recursive: true }).map(String).sort();
    for (const [what, spoil] of spoils) {
      const store = new EngineStore(root());
      one(store, "camoufox", "one", "156.0.1-beta.39");
      mkdirSync(join(store.root, "incoming-camoufox-1a2b"));
      spoil(store);
      const before = all(store.root);
      expect(store.sweep(), what).toEqual([]);
      expect(all(store.root), what).toEqual(before);
    }
  });

  it("a list naming a folder outside its part is not followed", () => {
    const store = new EngineStore(root());
    mkdirSync(store.root, { recursive: true });
    writeFileSync(join(store.root, "active.json"), JSON.stringify({ camoufox: { folder: "..", installed: note("1") }, playwright: { folder: "../../x", installed: note("1") } }));
    expect(store.installed("camoufox")).toBeNull();
    expect(store.installed("playwright")).toBeNull();
  });

  it("reads a store from before the list, and gives it one at the first switch", () => {
    const store = new EngineStore(root());
    for (const [part, version] of [["camoufox", "156.0.1-beta.36"], ["playwright", "1.65.1"]] as const) {
      mkdirSync(join(store.root, part, "current"), { recursive: true });
      writeFileSync(join(store.root, part, "current", "installed.json"), JSON.stringify(note(version)));
    }
    expect(store.installed("camoufox")?.version).toBe("156.0.1-beta.36");
    expect(store.dir("playwright")).toBe(join(store.root, "playwright", "current"));
    one(store, "camoufox", "new", "156.0.1-beta.39");
    expect(store.installed("camoufox")?.version).toBe("156.0.1-beta.39");
    expect(readdirSync(join(store.root, "camoufox"))).toEqual([basename(store.dir("camoufox"))]);
    expect(store.installed("playwright")?.version).toBe("1.65.1");
    store.sweep();
    expect(readdirSync(join(store.root, "playwright"))).toEqual(["current"]);
  });

  it("a copy that does not say what it is counts as not installed", () => {
    const store = new EngineStore(root());
    mkdirSync(store.dir("camoufox"), { recursive: true });
    expect(store.installed("camoufox")).toBeNull();
    writeFileSync(join(store.dir("camoufox"), "installed.json"), "{not json");
    expect(store.installed("camoufox")).toBeNull();
  });

  it("removes a part (back to the bundled Playwright): no longer in use at once, its files gone at the next start", () => {
    const store = new EngineStore(root());
    one(store, "playwright", "x", "1.65.1");
    const dir = store.dir("playwright");
    store.remove("playwright");
    expect(store.installed("playwright")).toBeNull();
    expect(existsSync(dir)).toBe(true);
    store.sweep();
    expect(existsSync(dir)).toBe(false);
  });
});

/** An updater over real folders with made-up downloads: `content` is what the server sends for a URL. */
function updater(over: Partial<UpdateDeps> = {}, content: Record<string, string> = {}) {
  const store = new EngineStore(root());
  const log: string[] = [];
  const deps: UpdateDeps = {
    store,
    now: () => 1000,
    download: async (source, file, progress) => {
      log.push(`download ${source.part}`);
      const body = content[source.url] ?? "";
      progress(body.length, body.length);
      writeFileSync(file, body);
    },
    unpack: async (part, archive, into) => {
      log.push(`unpack ${part}`);
      writeFileSync(join(into, "marker.txt"), readFileSync(archive, "utf8"));
    },
    selfCheck: async (candidate) => {
      log.push(`check camoufox=${candidate.camoufox ? "new" : "-"} playwright=${candidate.playwright ? "new" : "-"}`);
      return { ok: true };
    },
    ...over,
  };
  return { store, log, updater: new EngineUpdater(deps) };
}

const fox = (body: string, version = "156.0.1-beta.36"): EngineSource => ({ part: "camoufox", version, url: `https://example.test/camoufox-${version}.zip`, bytes: body.length, digest: sha256(body) });
const pw = (body: string, version = "1.65.1"): EngineSource => ({ part: "playwright", version, url: `https://example.test/playwright-core-${version}.tgz`, bytes: body.length, digest: sha512(body) });

describe("updating the engine (docs/browser-v0.md §7.2 第 6 条)", () => {
  it("downloads, checks the digest, unpacks, checks the pair itself, switches over and leaves one copy of each", async () => {
    const a = fox("camoufox 36"), b = pw("playwright 1.65.1");
    const { store, log, updater: u } = updater({}, { [a.url]: "camoufox 36", [b.url]: "playwright 1.65.1" });
    expect(u.start([a, b])).toEqual({ ok: true });
    expect(u.state().running).toBe(true);
    expect(u.start([a])).toEqual({ ok: false, reason: "busy" });
    const end = await u.done();
    expect(end).toMatchObject({ running: false, ok: true, to: { camoufox: "156.0.1-beta.36", playwright: "1.65.1" }, finishedAt: 1000 });
    expect(log).toEqual(["download camoufox", "unpack camoufox", "download playwright", "unpack playwright", "check camoufox=new playwright=new"]);
    expect(store.installed("camoufox")).toEqual({ version: "156.0.1-beta.36", digest: a.digest, bytes: a.bytes, installedAt: 1000 });
    expect(store.installed("playwright")?.version).toBe("1.65.1");
    expect(readdirSync(store.root).sort()).toEqual(["active.json", "camoufox", "playwright"]);
    expect(readdirSync(join(store.root, "camoufox"))).toEqual([basename(store.dir("camoufox"))]);
    // The archive is not kept.
    expect(readdirSync(store.dir("camoufox")).sort()).toEqual(["installed.json", "marker.txt"]);
  });

  it("a download that is not what the release published is thrown away: nothing switches", async () => {
    const a = fox("camoufox 36");
    const { store, log, updater: u } = updater({}, { [a.url]: "something else" });
    u.start([a]);
    const end = await u.done();
    expect(end).toMatchObject({ running: false, ok: false, phase: "verify" });
    expect(end.error).toContain("校验值");
    expect(log).toEqual(["download camoufox"]);
    expect(store.installed("camoufox")).toBeNull();
    expect(existsSync(store.root) ? readdirSync(store.root) : []).toEqual([]);
  });

  it("a pair that fails its own check is not switched to: the copy in use stays, the reason is told, nothing is left over", async () => {
    const first = fox("camoufox 34", "156.0.1-beta.39"), next = fox("camoufox 36");
    const { store, updater: u } = updater({}, { [first.url]: "camoufox 34", [next.url]: "camoufox 36" });
    u.start([first]);
    await u.done();
    const failing = new EngineUpdater({ ...(u as unknown as { deps: UpdateDeps }).deps, selfCheck: async () => ({ ok: false, reason: "改尺寸时协议报错" }) });
    failing.start([next]);
    const end = await failing.done();
    expect(end).toMatchObject({ ok: false, phase: "check", error: "改尺寸时协议报错" });
    expect(store.installed("camoufox")?.version).toBe("156.0.1-beta.39");
    expect(readFileSync(join(store.dir("camoufox"), "marker.txt"), "utf8")).toBe("camoufox 34");
    expect(readdirSync(store.root).sort()).toEqual(["active.json", "camoufox"]);
  });

  it("the check is given the new copies, and the copy in use for the part that is not changing", async () => {
    const b = pw("playwright 1.65.1");
    const seen: unknown[] = [];
    const { store, updater: u } = updater({ selfCheck: async (candidate) => { seen.push({ ...candidate, exists: candidate.playwright ? existsSync(join(candidate.playwright, "marker.txt")) : false }); return { ok: true }; } }, { [b.url]: "playwright 1.65.1" });
    u.start([b]);
    await u.done();
    expect(seen).toEqual([{ camoufox: null, playwright: expect.stringContaining("incoming-playwright-"), exists: true }]);
    expect(store.installed("playwright")?.version).toBe("1.65.1");
  });

  it("can be cancelled: what was downloaded so far is removed", async () => {
    const a = fox("camoufox 36");
    let release: () => void = () => {};
    const { store, updater: u } = updater({
      download: (_source, file, _progress, signal) => new Promise((resolve, reject) => {
        writeFileSync(file, "half");
        release = () => resolve();
        signal.addEventListener("abort", () => reject(new Error("aborted")));
      }),
    });
    u.start([a]);
    await new Promise((r) => setTimeout(r, 10));
    expect(u.state()).toMatchObject({ running: true, phase: "download", part: "camoufox" });
    u.cancel();
    const end = await u.done();
    expect(end).toMatchObject({ running: false, ok: false, cancelled: true });
    expect(existsSync(store.root) ? readdirSync(store.root) : []).toEqual([]);
    release();
  });

  it("says how far a download is", async () => {
    const a = fox("0123456789");
    let stateMid: unknown;
    const { updater: u } = updater({
      download: async (_source, file, progress) => { progress(4, 10); stateMid = { ...u.state() }; writeFileSync(file, "0123456789"); progress(10, 10); },
    });
    u.start([a]);
    await u.done();
    expect(stateMid).toMatchObject({ running: true, phase: "download", part: "camoufox", received: 4, total: 10 });
  });
});

describe("what can be installed (docs/browser-v0.md §7.2 第 6 条)", () => {
  const releases = [
    { tag_name: "v156.0.1-beta.40", prerelease: true, published_at: "2026-10-05T01:00:00Z", assets: [
      { name: "camoufox-156.0.1-beta.40-mac.arm64.zip", size: 1289000000, digest: "sha256:35", browser_download_url: "https://github.test/35-arm.zip" }] },
    { tag_name: "v156.0.1-beta.39", prerelease: false, published_at: "2026-10-03T01:00:00Z", assets: [
      { name: "camoufox-156.0.1-beta.39-mac.arm64.zip", size: 1289764252, digest: "sha256:34", browser_download_url: "https://github.test/34-arm.zip" },
      { name: "camoufox-156.0.1-beta.39-mac.x86_64.zip", size: 1297000000, digest: "sha256:34x", browser_download_url: "https://github.test/34-x86.zip" },
      { name: "camoufox-156.0.1-beta.39-lin.x86_64.zip", size: 900000000, digest: "sha256:34l", browser_download_url: "https://github.test/34-lin.zip" }] },
    { tag_name: "v152.0.4-beta.28", prerelease: false, published_at: "2026-07-19T01:00:00Z", assets: [
      { name: "camoufox-152.0.4-beta.28-mac.arm64.zip", size: 700000000, digest: "sha256:28", browser_download_url: "https://github.test/28-arm.zip" }] },
    { tag_name: "v157.0-beta.1", prerelease: false, published_at: "2026-10-06T01:00:00Z", assets: [
      { name: "camoufox-157.0-beta.1-mac.arm64.zip", size: 1300000000, browser_download_url: "https://github.test/157-arm.zip" }] },
  ];

  it("reads Camoufox's releases for this kind of Mac, newest first, leaving out builds without a published digest", () => {
    const list = camoufoxReleases(releases, { platform: "darwin", arch: "arm64" });
    expect(list.map((r) => r.version)).toEqual(["156.0.1-beta.40", "156.0.1-beta.39", "152.0.4-beta.28"]);
    expect(list[1]).toEqual({ part: "camoufox", version: "156.0.1-beta.39", url: "https://github.test/34-arm.zip", bytes: 1289764252, digest: "sha256:34", prerelease: false, publishedAt: Date.parse("2026-10-03T01:00:00Z") });
    expect(camoufoxReleases(releases, { platform: "darwin", arch: "x64" }).map((r) => r.url)).toEqual(["https://github.test/34-x86.zip"]);
    expect(camoufoxReleases(releases, { platform: "linux", arch: "x64" }).map((r) => r.url)).toEqual(["https://github.test/34-lin.zip"]);
    expect(camoufoxReleases({ message: "rate limited" }, { platform: "darwin", arch: "arm64" })).toEqual([]);
  });

  it("picks the newest build of the Firefox this Playwright drives; pre-releases only when asked", () => {
    const list = camoufoxReleases(releases, { platform: "darwin", arch: "arm64" });
    expect(newestCamoufox(list, { firefox: "156.0" })?.version).toBe("156.0.1-beta.39");
    expect(newestCamoufox(list, { firefox: "156.0", prerelease: true })?.version).toBe("156.0.1-beta.40");
    expect(newestCamoufox(list, { firefox: "140.0" })).toBeNull();
  });

  it("neither offers nor picks a build older than the least it works with; a pre-release where no other is new enough", () => {
    const list = camoufoxReleases(releases, { platform: "darwin", arch: "arm64" });
    expect(MIN_CAMOUFOX_BUILD).toBe(39);
    expect(camoufoxSupported("156.0.1-beta.38")).toBe(false);
    expect(camoufoxSupported("156.0.1-beta.39")).toBe(true);
    expect(camoufoxSupported("158.0-beta.40")).toBe(true);
    // Firefox 152's only build is 28: nothing to install.
    expect(newestCamoufox(list, { firefox: "152.0" })).toBeNull();
    // As GitHub had it on 2026-11-11: 36 the newest not marked a pre-release, 37–39 pre-releases. 39 is what is picked.
    const at = (n: number, pre: boolean) => ({ part: "camoufox" as const, version: `156.0.1-beta.${n}`, url: `https://github.test/${n}.zip`, bytes: 1, digest: `sha256:${n}`, prerelease: pre, publishedAt: n });
    const real = [at(39, true), at(38, true), at(37, true), at(36, false), at(35, true)];
    expect(newestCamoufox(real, { firefox: "156.0" })?.version).toBe("156.0.1-beta.39");
    expect(newestCamoufox(real.slice(1), { firefox: "156.0" })).toBeNull();
  });

  it("offers only a build after the one installed: the newest that is not a pre-release can be an older one", () => {
    const list = camoufoxReleases(releases, { platform: "darwin", arch: "arm64" });
    const stable = newestCamoufox(list, { firefox: "156.0" })!;
    // beta.40 (a pre-release) installed, beta.39 the newest that is not: nothing to update to.
    expect(isNewerCamoufox(stable, "156.0.1-beta.40", list)).toBe(false);
    expect(isNewerCamoufox(stable, "156.0.1-beta.39", list)).toBe(false);
    expect(isNewerCamoufox(stable, "152.0.4-beta.28", list)).toBe(true);
    expect(isNewerCamoufox(stable, null, list)).toBe(true);
    // A name without a build number: by when the two were published; unknown here: any other build is an update.
    expect(isNewerCamoufox({ ...stable, version: "156.0.2", publishedAt: stable.publishedAt + 1 }, "156.0.1-beta.39", list)).toBe(true);
    expect(isNewerCamoufox({ ...stable, version: "156.0.2", publishedAt: stable.publishedAt - 1 }, "156.0.1-beta.39", list)).toBe(false);
    expect(isNewerCamoufox(stable, "nightly", list)).toBe(true);
  });

  it("reads which Firefox a Playwright drives from its own list of browsers", () => {
    expect(firefoxOf({ browsers: [{ name: "chromium", browserVersion: "150.0" }, { name: "firefox", revision: "1549", browserVersion: "156.0" }] })).toBe("156.0");
    expect(firefoxOf({ browsers: [] })).toBeNull();
    expect(firefoxOf(null)).toBeNull();
  });

  it("reads one version of playwright-core from the registry: where it is and what it must hash to", () => {
    const registry = { versions: { "1.65.1": { dist: { tarball: "https://registry.test/playwright-core-1.65.1.tgz", integrity: "sha512-abc", unpackedSize: 13500000 } } }, time: { "1.65.1": "2026-10-20T00:00:00Z" } };
    expect(playwrightRelease(registry, "1.65.1")).toEqual({ part: "playwright", version: "1.65.1", url: "https://registry.test/playwright-core-1.65.1.tgz", bytes: 13500000, digest: "sha512-abc" });
    expect(playwrightRelease(registry, "9.9.9")).toBeNull();
    expect(playwrightRelease({ versions: { "1.0.0": { dist: { tarball: "x" } } } }, "1.0.0")).toBeNull();
  });
});

// ---- the service and its routes ----
import { Hono } from "hono";
import { AUTO_CHECK_EVERY_MS, AUTO_CHECK_RETRY_MS, EngineKit, formatGitHubHttpError, type ReleasesFetchResult } from "../src/browser/engine/kit.js";
import { mountBrowserEngine } from "../src/api/browserEngine.js";
import { bundledPlaywright, firefoxVersion } from "../src/browser/engine/loader.js";
import type { ApiDeps } from "../src/api/shared.js";

const FIREFOX = firefoxVersion(bundledPlaywright())!;
const MAJOR = FIREFOX.split(".")[0];

function kit(over: { selfCheck?: UpdateDeps["selfCheck"]; registry?: unknown; auto?: boolean; offline?: () => boolean; now?: () => number } = {}) {
  const body = (v: string) => `camoufox ${v}`;
  const release = (v: string, prerelease = false, day = 1) => ({ tag_name: `v${v}`, prerelease, published_at: `2026-10-0${day}T00:00:00Z`, assets: [
    { name: `camoufox-${v}-mac.arm64.zip`, size: body(v).length, digest: sha256(body(v)), browser_download_url: `https://github.test/${v}.zip` }] });
  const releases = [release(`${MAJOR}.0.1-beta.40`, true, 5), release(`${MAJOR}.0.1-beta.39`, false, 3), release("100.0-beta.1", false, 1), release("100.0-beta.45", false, 2)];
  const asked: string[] = [];
  const k = new EngineKit({
    root: root(), platform: "darwin", arch: "arm64", now: over.now ?? (() => 5000),
    ...(over.auto ? { auto: true } : {}), sleep: () => new Promise((r) => setImmediate(r)),
    fetchJson: async (url) => { asked.push(url); if (over.offline?.()) throw new Error("offline"); return url.includes("github") ? releases : (over.registry ?? { versions: {} }); },
    download: async (source, file, progress) => { progress(1, 1); writeFileSync(file, source.part === "camoufox" ? body(source.version) : `playwright ${source.version}`); },
    unpack: async (_part, archive, into) => { writeFileSync(join(into, "marker.txt"), readFileSync(archive, "utf8")); },
    selfCheck: over.selfCheck ?? (async () => ({ ok: true })),
  });
  return { kit: k, asked, releases, release };
}

describe("the engine as the service has it (GET /browser/engine, POST /browser/engine/update)", () => {
  it("says what is installed: no Camoufox at first, the bundled Playwright and the Firefox it drives", () => {
    const { kit: k } = kit();
    const s = k.status();
    expect(s.camoufox).toEqual({ installed: null, ready: false });
    expect(s.playwright).toMatchObject({ active: "bundled", installed: null, firefox: FIREFOX });
    expect(s.playwright.bundled).toBe(bundledPlaywright().version);
    expect(s.update).toEqual({ running: false });
    expect(s.available).toBeUndefined();
  });

  it("a check lists the newest build of the Firefox in use; pre-releases only when asked", async () => {
    const { kit: k, asked } = kit();
    expect((await k.check()).available).toEqual({ camoufox: { version: `${MAJOR}.0.1-beta.39`, bytes: `camoufox ${MAJOR}.0.1-beta.39`.length, prerelease: false }, checkedAt: 5000 });
    expect(asked).toEqual(["https://api.github.com/repos/daijro/camoucat/releases?per_page=40"]);
    expect((await k.check({ prerelease: true })).available?.camoufox?.version).toBe(`${MAJOR}.0.1-beta.40`);
  });

  it("a check that cannot reach the releases says so and offers nothing", async () => {
    const k = new EngineKit({ root: root(), platform: "darwin", arch: "arm64", now: () => 1, fetchJson: async () => { throw new Error("offline"); } });
    expect((await k.check()).available).toEqual({ camoufox: null, checkedAt: 1, problem: "无法读取可用的版本：offline" });
  });

  it("installs the newest compatible Camoufox when asked for `latest`, and is then ready", async () => {
    const { kit: k } = kit();
    await k.check();
    expect(await k.update({ camoufox: "latest" })).toEqual({ ok: true });
    await k.settled();
    const s = k.status();
    expect(s.available?.camoufox, "what was offered before is not offered once it is installed").toBeNull();
    expect(s.camoufox.installed?.version).toBe(`${MAJOR}.0.1-beta.39`);
    expect(s.update).toMatchObject({ running: false, ok: true });
    // Nothing to offer once the newest is in use.
    expect((await k.check()).available?.camoufox).toBeNull();
  });

  it("refuses what it cannot install: nothing asked, a version that was not published, a build for another Firefox", async () => {
    const { kit: k } = kit();
    expect(await k.update({})).toMatchObject({ ok: false, status: 400 });
    expect(await k.update({ camoufox: "1.2.3" })).toMatchObject({ ok: false, status: 400, error: expect.stringContaining("1.2.3") });
    expect(await k.update({ camoufox: "100.0-beta.1" })).toMatchObject({ ok: false, status: 400, error: expect.stringContaining("beta.39") });
    expect(await k.update({ camoufox: "100.0-beta.45" })).toMatchObject({ ok: false, status: 400, error: expect.stringContaining(`Firefox ${MAJOR}`) });
    expect(await k.update({ playwright: "9.9.9" })).toMatchObject({ ok: false, status: 400 });
    expect(k.status().update).toEqual({ running: false });
  });

  it("a pair that fails its own check leaves things as they were, with the reason in the state", async () => {
    const { kit: k } = kit({ selfCheck: async () => ({ ok: false, reason: "自检未通过：连续出帧：3 秒内只有 1 帧" }) });
    await k.update({ camoufox: "latest" });
    await k.settled();
    expect(k.status()).toMatchObject({ camoufox: { installed: null }, update: { ok: false, phase: "check", error: "自检未通过：连续出帧：3 秒内只有 1 帧" } });
  });

  it("switches to the new copy around whoever runs a browser on the old one: stopped first, the copy changed in between", async () => {
    const { kit: k } = kit();
    const order: string[] = [];
    k.aroundSwitch(async (apply) => {
      order.push(`stop (installed: ${k.store.installed("camoufox")?.version ?? "none"})`);
      apply();
      order.push(`start (installed: ${k.store.installed("camoufox")?.version})`);
    });
    await k.update({ camoufox: "latest" });
    await k.settled();
    expect(order).toEqual(["stop (installed: none)", `start (installed: ${MAJOR}.0.1-beta.39)`]);
    expect(k.status().update).toMatchObject({ ok: true });
  });

  it("starts of a browser wait while a switch is made, and not past it (review #1145)", async () => {
    const { kit: k } = kit();
    const seen: string[] = [];
    k.aroundSwitch(async (apply) => {
      let waited = false;
      const start = k.switched().then(() => { waited = true; });
      await new Promise((r) => setImmediate(r));
      seen.push(`before: ${waited ? "started" : "waiting"}`);
      apply();
      await start;
      seen.push(`after: ${waited ? "started" : "waiting"}`);
      // The browsers stopped for it start again from here, inside the switch: they do not wait for themselves.
      await k.switched();
      seen.push("again");
    });
    await k.update({ camoufox: "latest" });
    await k.settled();
    expect(seen).toEqual(["before: waiting", "after: started", "again"]);
    await k.switched();
  });

  it("goes back to the bundled Playwright as an update goes: checked, around the browsers; a failing check keeps the pair (review #1145)", async () => {
    const checks: unknown[] = [];
    let pass = false;
    const { kit: k } = kit({ selfCheck: async (candidate) => { checks.push(candidate); return pass ? { ok: true } : { ok: false, reason: "不相容" }; } });
    k.store.switchTo([{ part: "playwright", from: k.store.incoming("playwright"), note: { version: "1.66.0", digest: "sha512-x", bytes: 1, installedAt: 1 } }]);
    let rounds = 0;
    k.aroundSwitch(async (apply) => { rounds += 1; apply(); });
    expect(await k.update({ playwright: "bundled" })).toEqual({ ok: true });
    await k.settled();
    expect(checks).toEqual([{ camoufox: null, playwright: null, bundled: true }]);
    expect(rounds).toBe(0);
    expect(k.store.installed("playwright")?.version).toBe("1.66.0");
    expect(k.status().update).toMatchObject({ ok: false, error: "不相容" });
    pass = true;
    await k.update({ playwright: "bundled" });
    await k.settled();
    expect(rounds).toBe(1);
    expect(k.store.installed("playwright")).toBeNull();
    expect(k.status().update).toMatchObject({ ok: true, to: { playwright: "bundled" } });
    // Already the bundled one: nothing to do.
    expect(await k.update({ playwright: "bundled" })).toEqual({ ok: true });
    expect(rounds).toBe(1);
  });

  it("refuses an update while what is in use cannot be told, before anything is downloaded (review #1144)", async () => {
    const { kit: k, asked } = kit();
    mkdirSync(join(k.store.root, "active.json"), { recursive: true });
    const answer = await k.update({ camoufox: "latest" });
    expect(answer).toMatchObject({ ok: false, status: 409 });
    expect(asked).toEqual([]);
  });

  it("clears an interrupted update's leftovers as it starts", () => {
    const { kit: k } = kit();
    const half = k.store.incoming("camoufox");
    writeFileSync(join(half, "archive"), "half");
    k.start();
    expect(existsSync(half)).toBe(false);
  });

  it("over the API: the state, a check, an update that is accepted, one refused while another runs, a cancel", async () => {
    let hold: (r: { ok: true }) => void = () => {};
    const { kit: k } = kit({ selfCheck: () => new Promise((resolve) => { hold = resolve; }) });
    const app = new Hono();
    mountBrowserEngine(app, { engineKit: k } as unknown as ApiDeps);
    const json = async (r: Response | Promise<Response>) => (await r).json() as Promise<Record<string, any>>;
    expect((await json(app.request("/browser/engine"))).camoufox).toEqual({ installed: null, ready: false });
    expect((await json(app.request("/browser/engine?check=1"))).available.camoufox.version).toBe(`${MAJOR}.0.1-beta.39`);
    const post = (path: string, body: unknown) => app.request(path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
    expect((await post("/browser/engine/update", { camoufox: "nope" })).status).toBe(400);
    expect((await post("/browser/engine/update", { camoufox: 5 })).status).toBe(400);
    const accepted = await post("/browser/engine/update", { camoufox: "latest" });
    expect(accepted.status).toBe(202);
    await new Promise((r) => setTimeout(r, 20));
    expect((await json(app.request("/browser/engine"))).update).toMatchObject({ running: true, phase: "check" });
    expect((await post("/browser/engine/update", { camoufox: "latest" })).status).toBe(409);
    expect((await post("/browser/engine/cancel", {})).status).toBe(200);
    hold({ ok: true });
    await k.settled();
    expect((await json(app.request("/browser/engine"))).update).toMatchObject({ running: false, ok: false, cancelled: true });
  });

  it("without the engine the routes are not there", async () => {
    const app = new Hono();
    mountBrowserEngine(app, {} as unknown as ApiDeps);
    expect((await app.request("/browser/engine")).status).toBe(404);
  });
});

// ---- archives: fetched and unpacked with the system's tools ----
import { execFileSync } from "node:child_process";
import { camoufoxExecutable, downloadArchive, unpackArchive } from "../src/browser/engine/files.js";
import { playwrightIn } from "../src/browser/engine/loader.js";

describe("the engine looks after itself as browsers start (docs/browser-v0.md §7.2 第 6 条, 2026-11-11)", () => {

  it("does nothing unless the service asked for it", async () => {
    const { kit: k, asked } = kit();
    await k.ensure();
    expect(asked).toEqual([]);
    expect(k.executable()).toBeNull();
  });

  it("with no Camoufox, a start waits while the newest that fits is installed — without stopping the browser that waits", async () => {
    const { kit: k } = kit({ auto: true });
    let stopped = 0;
    k.aroundSwitch(async (apply) => { stopped += 1; apply(); });
    await Promise.all([k.ensure(), k.ensure()]);
    expect(k.status().camoufox.installed?.version).toBe(`${MAJOR}.0.1-beta.39`);
    expect(k.status().update).toMatchObject({ running: false, ok: true });
    expect(stopped).toBe(0);
  });

  it("one that cannot be fetched: the start goes on, the reason is told, and it is not tried again at every start", async () => {
    let offline = true, at = 5000;
    const { kit: k, asked } = kit({ auto: true, offline: () => offline, now: () => at });
    await k.ensure();
    expect(k.status().camoufox.installed).toBeNull();
    expect(k.status().available?.problem).toContain("offline");
    await k.ensure();
    expect(asked).toHaveLength(1);
    offline = false;
    at += AUTO_CHECK_RETRY_MS;
    await k.ensure();
    expect(k.status().camoufox.installed?.version).toBe(`${MAJOR}.0.1-beta.39`);
  });

  it("with one installed, a start does not wait: a newer build is fetched beside it and switched to once no tab is open", async () => {
    let at = 5000;
    const { kit: k, asked, releases, release } = kit({ auto: true, now: () => at });
    await k.ensure();
    let open = 1, stopped = 0;
    k.aroundSwitch(async (apply) => { stopped += 1; apply(); });
    k.idleWhen(() => open === 0);
    // Nothing newer: asked once, and not again at the next start.
    const before = asked.length;
    await k.ensure();
    await expect.poll(() => k.status().available?.checkedAt, { timeout: 3000 }).toBe(at);
    await k.ensure();
    expect(asked.length).toBe(before + 1);
    expect(k.status().update.running).toBe(false);
    // A newer build is out by the time it asks again.
    releases.unshift(release(`${MAJOR}.0.1-beta.41`, false, 7));
    at += AUTO_CHECK_EVERY_MS;
    await k.ensure();
    await expect.poll(() => k.notice(), { timeout: 3000 }).toBe("held");
    expect(k.status().update).toMatchObject({ running: true, phase: "switch", held: "tabs" });
    expect(k.status().camoufox.installed?.version).toBe(`${MAJOR}.0.1-beta.39`);
    expect(stopped).toBe(0);
    open = 0;
    expect(await k.settled()).toMatchObject({ ok: true });
    expect(stopped).toBe(1);
    expect(k.status().camoufox.installed?.version).toBe(`${MAJOR}.0.1-beta.41`);
  });

  it("a build waiting for the tabs to close is switched to at once when asked; a newer one nothing fetches is a notice too", async () => {
    let at = 5000;
    const { kit: k, releases, release } = kit({ auto: true, now: () => at });
    expect(k.notice()).toBeNull();
    expect(k.switchNow()).toBe(false);
    await k.ensure();
    let stopped = 0;
    k.aroundSwitch(async (apply) => { stopped += 1; apply(); });
    k.idleWhen(() => false);
    releases.unshift(release(`${MAJOR}.0.1-beta.41`, false, 7));
    // Found by a check nobody acted on: the person's to start.
    await k.check();
    expect(k.notice()).toBe("available");
    at += AUTO_CHECK_EVERY_MS;
    await k.ensure();
    await expect.poll(() => k.notice(), { timeout: 3000 }).toBe("held");
    expect(k.switchNow()).toBe(true);
    expect(await k.settled()).toMatchObject({ ok: true });
    expect(stopped).toBe(1);
    expect(k.status().camoufox.installed?.version).toBe(`${MAJOR}.0.1-beta.41`);
    expect(k.status().update.held).toBeUndefined();
    expect(k.notice()).toBeNull();
  });

  it("a build waiting for the tabs to close can be cancelled: the one in use stays", async () => {
    let at = 5000;
    const { kit: k, releases, release } = kit({ auto: true, now: () => at });
    await k.ensure();
    k.aroundSwitch(async (apply) => { apply(); });
    k.idleWhen(() => false);
    releases.unshift(release(`${MAJOR}.0.1-beta.41`, false, 7));
    at += AUTO_CHECK_EVERY_MS;
    await k.ensure();
    await expect.poll(() => k.notice(), { timeout: 3000 }).toBe("held");
    k.cancel();
    expect(await k.settled()).toMatchObject({ ok: false, cancelled: true });
    expect(k.status().camoufox.installed?.version).toBe(`${MAJOR}.0.1-beta.39`);
  });
});

describe("an update cancelled at the switch (review #1180)", () => {
  it("cancelled while it waited for the tabs, the last one closing before the next look: nothing switches", async () => {
    let at = 5000;
    const { kit: k, releases, release } = kit({ auto: true, now: () => at });
    await k.ensure();
    let open = 1, stopped = 0;
    k.aroundSwitch(async (apply) => { stopped += 1; apply(); });
    k.idleWhen(() => open === 0);
    releases.unshift(release(`${MAJOR}.0.1-beta.41`, false, 7));
    at += AUTO_CHECK_EVERY_MS;
    await k.ensure();
    await expect.poll(() => k.notice(), { timeout: 3000 }).toBe("held");
    k.cancel();
    open = 0;
    expect(await k.settled()).toMatchObject({ ok: false, cancelled: true });
    expect(stopped).toBe(0);
    expect(k.status().camoufox.installed?.version).toBe(`${MAJOR}.0.1-beta.39`);
  });

  it("cancelled while the browsers stopped: nothing switches; after the switch is made, a cancel changes nothing", async () => {
    const { kit: k } = kit();
    k.aroundSwitch(async (apply) => { k.cancel(); apply(); });
    await k.update({ camoufox: "latest" });
    expect(await k.settled()).toMatchObject({ ok: false, cancelled: true });
    expect(k.store.installed("camoufox")).toBeNull();
    k.aroundSwitch(async (apply) => { apply(); k.cancel(); });
    await k.update({ camoufox: "latest" });
    expect(await k.settled()).toMatchObject({ ok: true });
    expect(k.store.installed("camoufox")?.version).toBe(`${MAJOR}.0.1-beta.39`);
  });
});

describe("an engine archive", () => {
  it("is streamed to a file with how far it is; a refusal is told", async () => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-archive-")));
    const seen: number[] = [];
    const fetcher = (async () => new Response("0123456789", { headers: { "content-length": "10" } })) as unknown as typeof fetch;
    await downloadArchive(fox("0123456789"), join(dir, "a"), (received) => seen.push(received), new AbortController().signal, fetcher);
    expect(readFileSync(join(dir, "a"), "utf8")).toBe("0123456789");
    expect(seen.at(-1)).toBe(10);
    const refused = (async () => new Response("no", { status: 404 })) as unknown as typeof fetch;
    await expect(downloadArchive(fox("x"), join(dir, "b"), () => {}, new AbortController().signal, refused)).rejects.toThrow("HTTP 404");
  });

  it("playwright-core's tarball becomes a package Playwright can be loaded from", async () => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-archive-")));
    mkdirSync(join(dir, "src", "package"), { recursive: true });
    writeFileSync(join(dir, "src", "package", "package.json"), JSON.stringify({ name: "playwright-core", version: "9.9.9", main: "index.js" }));
    writeFileSync(join(dir, "src", "package", "index.js"), "module.exports = { made: 'up' };");
    writeFileSync(join(dir, "src", "package", "browsers.json"), JSON.stringify({ browsers: [{ name: "firefox", browserVersion: "200.0" }] }));
    execFileSync("tar", ["-czf", join(dir, "archive"), "-C", join(dir, "src"), "package"]);
    const into = join(dir, "into");
    mkdirSync(into);
    await unpackArchive("playwright", join(dir, "archive"), into, new AbortController().signal);
    const copy = playwrightIn(into)!;
    expect(copy).toMatchObject({ from: "installed", version: "9.9.9" });
    expect(copy.require("playwright-core")).toEqual({ made: "up" });
    expect(firefoxVersion(copy)).toBe("200.0");
    expect(playwrightIn(join(dir, "nowhere"))).toBeNull();
  });

  it("unpacks playwright-core without rewriting third-party source (#1368 step 4, audit #1069 §8)", async () => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-archive-")));
    mkdirSync(join(dir, "src", "package", "lib"), { recursive: true });
    const body = "module.exports = () => ({ behavior: 'cancel', downloadsDir: 'd', legacyInterceptor: !!process.env.PLAYWRIGHT_FIREFOX_LEGACY_DOWNLOADS });";
    writeFileSync(join(dir, "src", "package", "package.json"), JSON.stringify({ name: "playwright-core", version: "1.64.2", main: "lib/coreBundle.js" }));
    writeFileSync(join(dir, "src", "package", "lib", "coreBundle.js"), body);
    execFileSync("tar", ["-czf", join(dir, "archive"), "-C", join(dir, "src"), "package"]);
    const into = join(dir, "into");
    mkdirSync(into);
    await unpackArchive("playwright", join(dir, "archive"), into, new AbortController().signal);
    expect(readFileSync(join(into, "node_modules", "playwright-core", "lib", "coreBundle.js"), "utf8")).toBe(body);
    expect(existsSync(join(into, "node_modules", "playwright-core", "agentswitch-fit.json"))).toBe(false);
  });

  it("Camoufox's zip is unpacked as the app it holds; what is not an archive is refused", async () => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-archive-")));
    const app = join(dir, "src", "Camoufox.app", "Contents", "MacOS");
    mkdirSync(app, { recursive: true });
    writeFileSync(join(app, "camoufox"), "#!/bin/sh\n", { mode: 0o755 });
    execFileSync("/usr/bin/zip", ["-q", "-r", join(dir, "archive"), "Camoufox.app"], { cwd: join(dir, "src") });
    const into = join(dir, "into");
    mkdirSync(into);
    await unpackArchive("camoufox", join(dir, "archive.zip"), into, new AbortController().signal);
    expect(camoufoxExecutable(into, "darwin")).toBe(join(into, "Camoufox.app", "Contents", "MacOS", "camoufox"));
    expect(camoufoxExecutable(into, "linux")).toBeNull();
    writeFileSync(join(dir, "junk"), "not a zip");
    await expect(unpackArchive("camoufox", join(dir, "junk"), into, new AbortController().signal)).rejects.toThrow("解包失败");
  });
});

// ---- the version table (camoufox-versions/brief.md, user #265/#302) ----
import { gzipSync } from "node:zlib";
import { browsersInTarball, stablePlaywrights } from "../src/browser/engine/releases.js";
import { gunzipSync } from "node:zlib";

/** A gzipped tar of these files, as npm packs them (`package/...`). */
function tarball(files: Record<string, string>): Uint8Array {
  const blocks: Buffer[] = [];
  for (const [name, text] of Object.entries(files)) {
    const body = Buffer.from(text, "utf8");
    const head = Buffer.alloc(512);
    head.write(name, 0, 100, "utf8");
    head.write("0000644\0", 100); head.write("0000000\0", 108); head.write("0000000\0", 116);
    head.write(body.length.toString(8).padStart(11, "0") + "\0", 124);
    head.write("00000000000\0", 136);
    head.write("        ", 148);
    head.write("0", 156);
    head.write("ustar\0" + "00", 257);
    let sum = 0; for (const b of head) sum += b;
    head.write(sum.toString(8).padStart(6, "0") + "\0 ", 148);
    blocks.push(head, body, Buffer.alloc((512 - (body.length % 512)) % 512));
  }
  blocks.push(Buffer.alloc(1024));
  return gzipSync(Buffer.concat(blocks));
}
const browsersFor = (firefox: string) => JSON.stringify({ browsers: [{ name: "chromium", browserVersion: "150.0" }, { name: "firefox", revision: "1", browserVersion: firefox }] });

describe("the version table (GET /browser/engine/versions)", () => {
  it("reads browsers.json out of a playwright-core tarball, and nothing else", () => {
    const got = browsersInTarball(tarball({ "package/package.json": "{}", "package/lib/browsers.json": "{\"no\":1}", "package/browsers.json": browsersFor("159.0") }), (d) => gunzipSync(d));
    expect(firefoxOf(got)).toBe("159.0");
    expect(browsersInTarball(tarball({ "package/package.json": "{}" }), (d) => gunzipSync(d))).toBeNull();
  });

  it("looks at the newest released playwright-core only: no alpha, beta or next", () => {
    const registry = { versions: Object.fromEntries(["1.9.0", "1.64.0", "1.65.2", "1.65.10", "1.66.0-alpha-2026-12-01", "1.66.0-beta-1", "1.65.0-next"].map((v) => [v, {}])) };
    expect(stablePlaywrights(registry)).toEqual(["1.65.10", "1.65.2", "1.64.0", "1.9.0"]);
    expect(stablePlaywrights(registry, 2)).toEqual(["1.65.10", "1.65.2"]);
    expect(stablePlaywrights(null)).toEqual([]);
  });

  /** As GitHub and npm had it on 2026-12-08, around the Firefox the bundled Playwright drives (`MAJOR`). */
  function table(over: { offline?: "github" | "npm"; cache?: string } = {}) {
    const M = Number(MAJOR);
    const asset = (v: string, size: number) => ({ name: `camoufox-${v}-mac.arm64.zip`, size, digest: `sha256:${v}`, browser_download_url: `https://github.test/${v}.zip` });
    const releases = [
      { tag_name: "a", prerelease: true, published_at: "2026-12-07T00:00:00Z", assets: [asset(`${M + 3}.0-beta.44`, 1_400_000_000)] },
      { tag_name: "b", prerelease: false, published_at: "2026-12-05T00:00:00Z", assets: [asset(`${M + 3}.0-beta.43`, 1_390_000_000)] },
      { tag_name: "c", prerelease: false, published_at: "2026-11-30T00:00:00Z", assets: [asset(`${M + 2}.0.1-beta.41`, 1_350_000_000)] },
      { tag_name: "d", prerelease: true, published_at: "2026-11-10T00:00:00Z", assets: [asset(`${M}.0.1-beta.39`, 1_289_764_252)] },
      { tag_name: "e", prerelease: false, published_at: "2026-10-01T00:00:00Z", assets: [asset(`${M}.0.1-beta.36`, 1_280_000_000)] },
      { tag_name: "f", prerelease: false, published_at: "2026-12-06T00:00:00Z", assets: [asset(`${M + 9}.0-beta.50`, 1_500_000_000)] },
      // Camoufox's older line, named alpha: not in the table.
      { tag_name: "g", prerelease: false, published_at: "2026-06-01T00:00:00Z", assets: [asset(`${M - 6}.0.2-alpha.25`, 311_000_000)] },
    ];
    // Newest first: 1.66.0 → M+3 (needs Camoufox support, unselectable), 1.64.2 → M+2 (tarball fails once), 1.64.1 → M+2, 1.63.0 → M+1, 1.62.0 → M.
    const drives: Record<string, number> = { "1.66.0": M + 3, "1.64.2": M + 2, "1.64.1": M + 2, "1.63.0": M + 1, "1.62.0": M };
    const registry = { versions: Object.fromEntries([...Object.keys(drives), "1.68.0-alpha-1"].map((v) => [v, { dist: { tarball: `https://registry.test/playwright-core-${v}.tgz`, integrity: `sha512-${v}`, unpackedSize: 10_000_000 + Number(v.split(".")[2]) } }])) };
    const fetched: string[] = [];
    const cache = over.cache ?? join(root(), "..", "playwright-firefox.json");
    let broken = true;
    const k = new EngineKit({
      root: join(cache, "..", "engine"), platform: "darwin", arch: "arm64", now: () => 7, firefoxCache: cache,
      fetchJson: async (url) => {
        if (url.includes("github")) { if (over.offline === "github") throw new Error("HTTP 403"); return releases; }
        if (over.offline === "npm") throw new Error("offline");
        return registry;
      },
      fetchBytes: async (url) => {
        fetched.push(url);
        const v = /playwright-core-(.+)\.tgz$/.exec(url)![1]!;
        if (v === "1.64.2" && broken) { broken = false; throw new Error("HTTP 500"); }
        return tarball({ "package/package.json": "{}", "package/browsers.json": browsersFor(`${drives[v]}.0`) });
      },
      download: async () => {}, unpack: async () => {}, selfCheck: async () => ({ ok: true }),
    });
    return { kit: k, fetched, cache, M };
  }

  it("lists every build this service works with, newest first, marking Playwright >= 1.65 as waiting for Camoufox support (#1368 step 4)", async () => {
    const { kit: k, fetched, M } = table();
    const v = await k.versions();
    expect(v.playwright).toMatchObject({ active: "bundled", firefox: FIREFOX });
    expect(v.rows.map((r) => [r.version, r.firefox, r.prerelease, r.playwright, r.reason ?? null])).toEqual([
      [`${M + 3}.0-beta.44`, M + 3, true, null, "等 Camoufox 支持"],
      [`${M + 9}.0-beta.50`, M + 9, false, null, null],
      [`${M + 3}.0-beta.43`, M + 3, false, null, "等 Camoufox 支持"],
      [`${M + 2}.0.1-beta.41`, M + 2, false, "1.64.1", null],
      [`${M}.0.1-beta.39`, M, true, "current", null],
      // beta.36 is older than the least this service works with, and an alpha of the older line: not listed.
    ]);
    expect(v.rows[3]).toMatchObject({ bytes: 1_350_000_000, installed: false, playwrightBytes: 10_000_001, publishedAt: Date.parse("2026-11-30T00:00:00Z") });
    expect(v.rows[4]!.playwrightBytes).toBeUndefined();
    // The one tarball that could not be read is said, and the next compatible one down stood in for it.
    expect(v.problem).toBe("无法读取 playwright-core 1.64.2：HTTP 500");
    // Stopped once a Playwright drove an older Firefox than any wanted: 1.62.0 never fetched.
    expect(fetched.map((u) => u.split("-core-")[1])).toEqual(["1.66.0.tgz", "1.64.2.tgz", "1.64.1.tgz", "1.63.0.tgz"]);
    // Direct update requests for Playwright >= 1.65 are refused cleanly.
    expect(await k.update({ camoufox: `${M + 3}.0-beta.44`, playwright: "1.66.0" })).toEqual({
      ok: false, status: 400, error: "playwright-core 1.66.0 需要等 Camoufox 支持，暂不能安装。",
    });
  });

  it("keeps which Firefox each version drives: asked once, not again", async () => {
    const first = table();
    await first.kit.versions();
    expect(JSON.parse(readFileSync(first.cache, "utf8"))).toEqual({ "1.66.0": `${first.M + 3}.0`, "1.64.1": `${first.M + 2}.0`, "1.63.0": `${first.M + 1}.0` });
    const again = table({ cache: first.cache });
    const v = await again.kit.versions();
    // Only the one that failed before is fetched again.
    expect(again.fetched.map((u) => u.split("-core-")[1])).toEqual(["1.64.2.tgz"]);
    expect(v.rows[3]!.playwright).toBe("1.64.1");
  });

  it("marks the one installed", async () => {
    const { kit: k, M } = table();
    k.store.switchTo([{ part: "camoufox", from: k.store.incoming("camoufox"), note: { version: `${M}.0.1-beta.39`, digest: "sha256:x", bytes: 1, installedAt: 1 } }]);
    const v = await k.versions();
    expect(v.rows.filter((r) => r.installed).map((r) => r.version)).toEqual([`${M}.0.1-beta.39`]);
  });

  it("GitHub not answering: no rows, the reason; npm not answering: the rows, none of another Firefox installable, the reason", async () => {
    const gh = await table({ offline: "github" }).kit.versions();
    expect(gh.rows).toEqual([]);
    expect(gh.problem).toBe("无法读取可用的版本：HTTP 403");
    const npm = table({ offline: "npm" });
    const v = await npm.kit.versions();
    expect(v.rows.map((r) => r.playwright)).toEqual([null, null, null, null, "current"]);
    expect(v.problem).toBe("无法读取 Playwright 的版本：offline");
    expect(npm.fetched).toEqual([]);
  });

  it("over the API", async () => {
    const { kit: k } = table();
    const app = new Hono();
    mountBrowserEngine(app, { engineKit: k } as unknown as ApiDeps);
    const r = await app.request("/browser/engine/versions");
    expect(r.status).toBe(200);
    const body = await r.json() as { rows: unknown[] };
    expect(body.rows.length).toBe(5);
  });

  it("supports Camoucat assets/binaries, unlocks Playwright 1.65+ for beta.51+ (blocking beta.48..50), persists prerelease toggle, caches fast rollback, prunes unused binaries safely, and restricts remote routes to Mac nodes (#6018, #6027, #6266)", async () => {
    const { markRemote } = await import("../src/core/caller.js");

    // 1. Camoucat zip asset parsing + executable detection on macOS/Linux/Windows.
    const parsed = camoufoxReleases([
      {
        tag_name: "v159.0-beta.54", prerelease: true, published_at: "2026-12-28T03:09:55Z",
        assets: [{ name: "camoucat-159.0-beta.54-mac.arm64.zip", size: 1_310_000_000, digest: "sha256:beta54", browser_download_url: "https://github.test/camoucat-54.zip" }],
      },
      {
        tag_name: "v159.0-beta.51", prerelease: false, published_at: "2026-12-20T14:15:46Z",
        assets: [{ name: "camoucat-159.0-beta.51-mac.arm64.zip", size: 1_305_000_000, digest: "sha256:beta51", browser_download_url: "https://github.test/camoucat-51.zip" }],
      },
    ], { platform: "darwin", arch: "arm64" });
    expect(parsed.map((r) => [r.version, r.prerelease])).toEqual([
      ["159.0-beta.54", true],
      ["159.0-beta.51", false],
    ]);

    const binDir = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-camoucat-bin-")));
    mkdirSync(join(binDir, "Camoucat.app", "Contents", "MacOS"), { recursive: true });
    writeFileSync(join(binDir, "Camoucat.app", "Contents", "MacOS", "camoucat"), "#!/bin/sh\n");
    writeFileSync(join(binDir, "camoucat-bin"), "#!/bin/sh\n");
    writeFileSync(join(binDir, "camoucat.exe"), "mz");
    expect(camoufoxExecutable(binDir, "darwin")).toBe(join(binDir, "Camoucat.app", "Contents", "MacOS", "camoucat"));
    expect(camoufoxExecutable(binDir, "linux")).toBe(join(binDir, "camoucat-bin"));
    expect(camoufoxExecutable(binDir, "win32")).toBe(join(binDir, "camoucat.exe"));

    // 2. End-to-end EngineKit with Camoucat beta.51 (stable) + beta.54 (prerelease) + incompatible beta.48 (stable, pre-51) + Playwright 1.65.2 + sibling profile data.
    const M = Number(MAJOR);
    const home = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-6027-")));
    const engineDir = join(home, "browser", "engine");
    const profileCookie = join(home, "browser", "profiles", "default", "cookies.sqlite");
    mkdirSync(join(home, "browser", "profiles", "default"), { recursive: true });
    writeFileSync(profileCookie, "precious-cookie-data");

    const downloads: string[] = [];
    const foxReleases = [
      { tag_name: "v54", prerelease: true, published_at: "2026-12-28T00:00:00Z", assets: [{ name: `camoucat-${M + 3}.0-beta.54-mac.arm64.zip`, size: 1_310_000_000, digest: sha256("fox54"), browser_download_url: "https://github.test/54.zip" }] },
      { tag_name: "v51", prerelease: false, published_at: "2026-12-20T00:00:00Z", assets: [{ name: `camoucat-${M + 3}.0-beta.51-mac.arm64.zip`, size: 1_305_000_000, digest: sha256("fox51"), browser_download_url: "https://github.test/51.zip" }] },
      { tag_name: "v48", prerelease: false, published_at: "2026-12-14T00:00:00Z", assets: [{ name: `camoucat-${M + 3}.0-beta.48-mac.arm64.zip`, size: 1_300_000_000, digest: sha256("fox48"), browser_download_url: "https://github.test/48.zip" }] },
      { tag_name: "v44", prerelease: true, published_at: "2026-12-04T00:00:00Z", assets: [{ name: `camoufox-${M + 3}.0-beta.44-mac.arm64.zip`, size: 1_295_000_000, digest: sha256("fox44"), browser_download_url: "https://github.test/44.zip" }] },
      { tag_name: "v39", prerelease: true, published_at: "2026-10-15T00:00:00Z", assets: [{ name: `camoufox-${M}.0.1-beta.39-mac.arm64.zip`, size: 1_290_000_000, digest: sha256("fox39"), browser_download_url: "https://github.test/39.zip" }] },
    ];
    const pwBytes: Record<string, string> = { "1.65.2": "pw-1652" };
    const registry = { versions: { "1.65.2": { dist: { tarball: "https://registry.test/playwright-core-1.65.2.tgz", integrity: sha512(pwBytes["1.65.2"]!), unpackedSize: 12_000_000 } } } };

    const k = new EngineKit({
      root: engineDir, platform: "darwin", arch: "arm64", now: () => 100,
      firefoxCache: join(home, "browser", "playwright-firefox.json"),
      fetchJson: async (url) => (url.includes("github") ? foxReleases : registry),
      fetchBytes: async () => tarball({ "package/package.json": "{}", "package/browsers.json": browsersFor(`${M + 3}.0`) }),
      download: async (src, file) => {
        downloads.push(`${src.part}:${src.version}`);
        const content = src.part === "playwright" ? pwBytes[src.version]! : src.version.endsWith(".54") ? "fox54" : src.version.endsWith(".51") ? "fox51" : "fox39";
        writeFileSync(file, content);
      },
      unpack: async (part, _archive, into) => {
        if (part === "camoufox") {
          mkdirSync(join(into, "Camoucat.app", "Contents", "MacOS"), { recursive: true });
          writeFileSync(join(into, "Camoucat.app", "Contents", "MacOS", "camoucat"), "#!/bin/sh\n");
        } else {
          mkdirSync(join(into, "node_modules", "playwright-core"), { recursive: true });
          writeFileSync(join(into, "node_modules", "playwright-core", "package.json"), JSON.stringify({ name: "playwright-core", version: "1.65.2" }));
          writeFileSync(join(into, "node_modules", "playwright-core", "browsers.json"), browsersFor(`${M + 3}.0`));
        }
      },
      selfCheck: async () => ({ ok: true }),
    });

    // Seed old 156.0.1-beta.39 as currently installed.
    const oldIncoming = k.store.incoming("camoufox");
    mkdirSync(join(oldIncoming, "Camoufox.app", "Contents", "MacOS"), { recursive: true });
    writeFileSync(join(oldIncoming, "Camoufox.app", "Contents", "MacOS", "camoufox"), "#!/bin/sh\n");
    k.store.switchTo([{ part: "camoufox", from: oldIncoming, note: { version: `${M}.0.1-beta.39`, digest: sha256("fox39"), bytes: 1_290_000_000, installedAt: 10 } }]);

    // Versions table: beta.54 & beta.51 pair with Playwright 1.65.2; beta.48 (pre-51, lacks legacyInterceptor) & beta.44 stay blocked (#6266)!
    const ver = await k.versions();
    expect(ver.includePrerelease).toBe(false);
    expect(ver.rows.map((r) => [r.version, r.playwright, r.reason ?? null])).toEqual([
      [`${M + 3}.0-beta.54`, "1.65.2", null],
      [`${M + 3}.0-beta.51`, "1.65.2", null],
      [`${M + 3}.0-beta.48`, null, "等 Camoufox 支持"],
      [`${M + 3}.0-beta.44`, null, "等 Camoufox 支持"],
      [`${M}.0.1-beta.39`, "current", null],
    ]);

    // Default check (includePrerelease: false) offers stable beta.51 + Playwright 1.65.2 (skipping incompatible beta.48); enabling prerelease offers beta.54.
    const stableCheck = await k.check();
    expect(stableCheck.available).toMatchObject({
      camoufox: { version: `${M + 3}.0-beta.51`, prerelease: false },
      playwright: { version: "1.65.2" },
    });
    k.setSettings({ includePrerelease: true });
    expect(k.start()).toEqual([]); // sweep preserves settings.json and active engine!
    expect(k.settings()).toEqual({ includePrerelease: true });
    const betaCheck = await k.check();
    expect(betaCheck.available?.camoufox?.version).toBe(`${M + 3}.0-beta.54`);
    k.setSettings({ includePrerelease: false });
    // Toggling includePrerelease clears stale beta offer immediately (#6035).
    expect(k.status().available).toBeUndefined();
    expect(k.notice()).toBeNull();

    // Upgrade via `latest` installs stable beta.51 + Playwright 1.65.2 and keeps old beta.39 cached on disk.
    expect(await k.update({ camoufox: "latest" })).toEqual({ ok: true });
    expect(await k.settled()).toMatchObject({ ok: true });
    expect(k.status().camoufox.installed?.version).toBe(`${M + 3}.0-beta.51`);
    expect(k.status().playwright.version).toBe("1.65.2");
    expect(k.status().cached.unusedCount).toBe(1);
    expect(k.status().cached.unusedBytes).toBe(1_290_000_000);
    expect(downloads).toEqual([`camoufox:${M + 3}.0-beta.51`, "playwright:1.65.2"]);

    // While running on Playwright 1.65.2 (same Firefox major M+3), old beta.48 & beta.44 must STILL stay blocked in versions() and update() (#6035, #6266)!
    const verAfter = await k.versions();
    expect(verAfter.rows.find((r) => r.version === `${M + 3}.0-beta.48`)).toMatchObject({ playwright: null, reason: "等 Camoufox 支持" });
    expect(verAfter.rows.find((r) => r.version === `${M + 3}.0-beta.44`)).toMatchObject({ playwright: null, reason: "等 Camoufox 支持" });
    const dlBeforeBlocked = downloads.length;
    expect(await k.update({ camoufox: `${M + 3}.0-beta.48` })).toEqual({
      ok: false, status: 400, error: "playwright-core 1.65.2 需要等 Camoufox 支持，暂不能安装。",
    });
    expect(await k.update({ camoufox: `${M + 3}.0-beta.44` })).toEqual({
      ok: false, status: 400, error: "playwright-core 1.65.2 需要等 Camoufox 支持，暂不能安装。",
    });
    expect(downloads.length).toBe(dlBeforeBlocked);

    // Versions table marks cached old version and pairs it with "bundled" Playwright for one-click rollback!
    const row39 = verAfter.rows.find((r) => r.version === `${M}.0.1-beta.39`)!;
    expect(row39).toMatchObject({ installed: false, cached: true, playwright: "bundled" });

    // Switch BACK to cached beta.39 + bundled Playwright: 0 new downloads!
    const dlCount = downloads.length;
    expect(await k.update({ camoufox: `${M}.0.1-beta.39`, playwright: "bundled" })).toEqual({ ok: true });
    expect(await k.settled()).toMatchObject({ ok: true });
    expect(downloads.length).toBe(dlCount);
    expect(k.status().camoufox.installed?.version).toBe(`${M}.0.1-beta.39`);
    expect(k.status().playwright.active).toBe("bundled");
    expect(k.status().cached.unusedCount).toBe(2); // beta.51 + playwright 1.65.2 cached

    // Switch forward again to cached beta.51 + cached 1.65.2: still 0 new downloads!
    expect(await k.update({ camoufox: `${M + 3}.0-beta.51`, playwright: "1.65.2" })).toEqual({ ok: true });
    expect(await k.settled()).toMatchObject({ ok: true });
    expect(downloads.length).toBe(dlCount);
    expect(k.status().camoufox.installed?.version).toBe(`${M + 3}.0-beta.51`);
    expect(k.status().playwright.version).toBe("1.65.2");

    // Prune unused removes ONLY old beta.39, keeps active beta.51 + 1.65.2, and never touches browser/profiles cookies!
    const app = new Hono();
    mountBrowserEngine(app, { engineKit: k } as unknown as ApiDeps);
    const phone = markRemote({}, { deviceId: "iphone-1", platform: "ios" });
    const mac = markRemote({}, { deviceId: "mac-2", platform: "macos" });
    expect((await app.request("/browser/engine", {}, phone)).status).toBe(403);
    expect((await app.request("/browser/engine/prune", { method: "POST" }, phone)).status).toBe(403);
    expect((await app.request("/browser/engine", {}, mac)).status).toBe(200);
    const putSet = await app.request("/browser/engine/settings", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ includePrerelease: true }) }, mac);
    expect(putSet.status).toBe(200);
    expect(((await putSet.json()) as { settings: { includePrerelease: boolean } }).settings.includePrerelease).toBe(true);

    const pruned = await app.request("/browser/engine/prune", { method: "POST" }, mac);
    expect(pruned.status).toBe(200);
    const pruneBody = await pruned.json() as { ok: boolean; removed: { part: string; version: string }[]; freedBytes: number; cached: { unusedCount: number } };
    expect(pruneBody.ok).toBe(true);
    expect(pruneBody.removed).toEqual([{ part: "camoufox", version: `${M}.0.1-beta.39`, bytes: 1_290_000_000 }]);
    expect(pruneBody.freedBytes).toBe(1_290_000_000);
    expect(pruneBody.cached.unusedCount).toBe(0);
    expect(readFileSync(profileCookie, "utf8")).toBe("precious-cookie-data");
  });

  it("caches GitHub releases with ETag/304, formats 403 rate-limit reset ETA, and falls back to disk cache or local cached copies (#6489)", async () => {
    // 1. formatGitHubHttpError detects rate limit via headers or message, preserves non-rate-limit HTTP status.
    const hdr = (map: Record<string, string>) => ({ get: (k: string) => map[k.toLowerCase()] ?? null });
    const nowMs = 1_700_000_000_000;
    expect(formatGitHubHttpError(403, hdr({ "x-ratelimit-remaining": "0", "x-ratelimit-reset": String(1_700_000_000 + 600) }), nowMs))
      .toBe("GitHub API 限流（约 10 分钟后恢复，共享代理出口 IP 易触发）");
    expect(formatGitHubHttpError(429, hdr({ "retry-after": "120" }), nowMs))
      .toBe("GitHub API 限流（约 2 分钟后恢复，共享代理出口 IP 易触发）");
    expect(formatGitHubHttpError(403, hdr({}), nowMs, "API rate limit exceeded for 1.2.3.4"))
      .toBe("GitHub API 限流（请稍后重试，共享代理出口 IP 易触发）");
    expect(formatGitHubHttpError(403, hdr({}), nowMs, "Forbidden")).toBe("HTTP 403");
    expect(formatGitHubHttpError(500, hdr({}), nowMs)).toBe("HTTP 500");

    // 2. ETag/304 caching across EngineKit restarts + stale disk cache fallback on 403 rate-limit.
    const M = Number(MAJOR);
    const home = realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-6489-")));
    const engineDir = join(home, "browser", "engine");
    const releasesCache = join(home, "browser", "camoufox-releases.json");
    const firefoxCache = join(home, "browser", "playwright-firefox.json");
    const rawReleases = [
      { tag_name: "v51", prerelease: false, published_at: "2026-12-20T00:00:00Z", assets: [{ name: `camoucat-${M + 3}.0-beta.51-mac.arm64.zip`, size: 1_305_000_000, digest: sha256("fox51"), browser_download_url: "https://github.test/51.zip" }] },
      { tag_name: "v39", prerelease: true, published_at: "2026-10-15T00:00:00Z", assets: [{ name: `camoufox-${M}.0.1-beta.39-mac.arm64.zip`, size: 1_290_000_000, digest: sha256("fox39"), browser_download_url: "https://github.test/39.zip" }] },
    ];
    const registry = { versions: { "1.65.2": { dist: { tarball: "https://registry.test/playwright-core-1.65.2.tgz", integrity: sha512("pw-1652"), unpackedSize: 12_000_000 } } } };

    let mode: "ok" | "304" | "rateLimit" = "ok";
    const seenEtags: (string | undefined)[] = [];
    const downloads: string[] = [];
    const makeKit = () => new EngineKit({
      root: engineDir, platform: "darwin", arch: "arm64", now: () => 5000,
      firefoxCache, releasesCache,
      fetchJson: async () => registry,
      fetchReleases: async (_url, etag): Promise<ReleasesFetchResult> => {
        seenEtags.push(etag);
        if (mode === "304") return { notModified: true };
        if (mode === "rateLimit") throw new Error("GitHub API 限流（约 15 分钟后恢复，共享代理出口 IP 易触发）");
        return { notModified: false, body: rawReleases, etag: "\"etag-v1\"" };
      },
      fetchBytes: async () => tarball({ "package/package.json": "{}", "package/browsers.json": browsersFor(`${M + 3}.0`) }),
      download: async (src, file) => {
        downloads.push(`${src.part}:${src.version}`);
        writeFileSync(file, src.part === "playwright" ? "pw-1652" : "fox51");
      },
      unpack: async (part, _archive, into) => {
        if (part === "camoufox") {
          mkdirSync(join(into, "Camoucat.app", "Contents", "MacOS"), { recursive: true });
          writeFileSync(join(into, "Camoucat.app", "Contents", "MacOS", "camoucat"), "#!/bin/sh\n");
        } else {
          mkdirSync(join(into, "node_modules", "playwright-core"), { recursive: true });
          writeFileSync(join(into, "node_modules", "playwright-core", "package.json"), JSON.stringify({ name: "playwright-core", version: "1.65.2" }));
          writeFileSync(join(into, "node_modules", "playwright-core", "browsers.json"), browsersFor(`${M + 3}.0`));
        }
      },
      selfCheck: async () => ({ ok: true }),
    });

    const k1 = makeKit();
    const v1 = await k1.versions();
    expect(v1.rows.map((r) => r.version)).toEqual([`${M + 3}.0-beta.51`, `${M}.0.1-beta.39`]);
    expect(v1.problem).toBeUndefined();
    expect(existsSync(releasesCache)).toBe(true);

    // Restarted EngineKit sends If-None-Match and serves 304 cleanly without error.
    mode = "304";
    const k2 = makeKit();
    const v2 = await k2.versions();
    expect(seenEtags).toEqual([undefined, "\"etag-v1\""]);
    expect(v2.rows.map((r) => r.version)).toEqual([`${M + 3}.0-beta.51`, `${M}.0.1-beta.39`]);
    expect(v2.problem).toBeUndefined();

    // When GitHub rate-limits (403), versions() keeps showing cached releases + clear notice, check() still surfaces error,
    // and update() can still install from the cached verified SHA-256 release metadata!
    mode = "rateLimit";
    const v3 = await k2.versions();
    expect(v3.rows.map((r) => r.version)).toEqual([`${M + 3}.0-beta.51`, `${M}.0.1-beta.39`]);
    expect(v3.problem).toBe("无法刷新版本列表（GitHub API 限流（约 15 分钟后恢复，共享代理出口 IP 易触发）），当前显示上次缓存");

    const checked = await k2.check();
    expect(checked.available?.camoufox).toBeNull();
    expect(checked.available?.problem).toContain("GitHub API 限流");

    expect(await k2.update({ camoufox: `${M + 3}.0-beta.51`, playwright: "1.65.2" })).toEqual({ ok: true });
    expect(await k2.settled()).toMatchObject({ ok: true });
    expect(downloads).toEqual([`camoufox:${M + 3}.0-beta.51`, "playwright:1.65.2"]);
    expect(k2.status().camoufox.installed?.version).toBe(`${M + 3}.0-beta.51`);

    // 3. No disk release cache (or corrupt/wrong-arch cache) + both GitHub 403 and npm offline:
    //    versions() synthesizes locally installed & cached Camoufox rows paired with bundled/cached Playwright!
    // Seed a cached beta.39 alongside active beta.51, then corrupt camoufox-releases.json.
    const oldFox = k2.store.incoming("camoufox");
    mkdirSync(join(oldFox, "Camoufox.app", "Contents", "MacOS"), { recursive: true });
    writeFileSync(join(oldFox, "Camoufox.app", "Contents", "MacOS", "camoufox"), "#!/bin/sh\n");
    k2.store.switchTo([{ part: "camoufox", from: oldFox, note: { version: `${M}.0.1-beta.39`, digest: sha256("fox39"), bytes: 1_290_000_000, installedAt: 100 } }], { keepPrevious: true });
    // Now beta.39 is active with installed Playwright 1.65.2 (M+3); switch Playwright to bundled so beta.51 + cached 1.65.2 are both unused cached.
    expect(await k2.update({ playwright: "bundled" })).toEqual({ ok: true });
    expect(await k2.settled()).toMatchObject({ ok: true });
    writeFileSync(releasesCache, "{corrupt json");

    const offlineKit = new EngineKit({
      root: engineDir, platform: "darwin", arch: "arm64", now: () => 6000,
      firefoxCache, releasesCache,
      fetchJson: async () => { throw new Error("npm offline"); },
      fetchReleases: async () => { throw new Error("GitHub API 限流（约 20 分钟后恢复，共享代理出口 IP 易触发）"); },
      selfCheck: async () => ({ ok: true }),
    });
    const localOnly = await offlineKit.versions();
    expect(localOnly.problem).toBe("无法读取可用的版本：GitHub API 限流（约 20 分钟后恢复，共享代理出口 IP 易触发）（当前仅显示本机已缓存版本）");
    expect(localOnly.rows.map((r) => [r.version, r.installed, r.cached ?? false, r.playwright])).toEqual([
      [`${M}.0.1-beta.39`, true, false, "current"],
      [`${M + 3}.0-beta.51`, false, true, "1.65.2"],
    ]);
    // Switching back to cached (beta.51, 1.65.2) works 100% offline/rate-limited with zero network calls!
    expect(await offlineKit.update({ camoufox: `${M + 3}.0-beta.51`, playwright: "1.65.2" })).toEqual({ ok: true });
    expect(await offlineKit.settled()).toMatchObject({ ok: true });
    expect(offlineKit.status().camoufox.installed?.version).toBe(`${M + 3}.0-beta.51`);
    expect(offlineKit.status().playwright.version).toBe("1.65.2");
  });
});

/** What can be installed (docs/browser-v0.md §7.2 第 6 条), read from what GitHub and the npm registry answer. Pure:
 *  the fetching is the caller's. A Camoufox build must be of the Firefox the Playwright in use drives (measured
 *  2026-10-05: 152 under a Playwright for 156 fails at the first resize), and only builds whose archive has a published
 *  digest are offered — the download is checked against it. */

import type { EngineSource } from "./update.js";

export type CamoufoxRelease = EngineSource & { readonly part: "camoufox"; readonly prerelease: boolean; readonly publishedAt: number };

/** An asset's name: `camoucat-<version>-<system>.<arch>.zip` or legacy `camoufox-<version>-<system>.<arch>.zip` (#6027). */
const ASSET = /^(?:camoucat|camoufox)-(.+)-(mac|lin|win)\.(arm64|x86_64|i686)\.zip$/;
const SYSTEM: Readonly<Record<string, string>> = { darwin: "mac", linux: "lin", win32: "win" };
const ARCH: Readonly<Record<string, string>> = { arm64: "arm64", x64: "x86_64", ia32: "i686" };

type Json = Record<string, unknown>;
const isObject = (v: unknown): v is Json => typeof v === "object" && v !== null;

/** `GET /repos/daijro/camoufox/releases` → the builds for this system, newest first. */
export function camoufoxReleases(body: unknown, host: { readonly platform: string; readonly arch: string }): CamoufoxRelease[] {
  if (!Array.isArray(body)) return [];
  const system = SYSTEM[host.platform], arch = ARCH[host.arch];
  const found: CamoufoxRelease[] = [];
  for (const release of body) {
    if (!isObject(release) || !Array.isArray(release.assets)) continue;
    for (const asset of release.assets) {
      if (!isObject(asset) || typeof asset.name !== "string") continue;
      const m = ASSET.exec(asset.name);
      if (!m || m[2] !== system || m[3] !== arch) continue;
      if (typeof asset.digest !== "string" || !asset.digest.startsWith("sha256:") || typeof asset.browser_download_url !== "string") continue;
      found.push({ part: "camoufox", version: m[1]!, url: asset.browser_download_url, bytes: Number(asset.size ?? 0), digest: asset.digest,
        prerelease: release.prerelease === true, publishedAt: Date.parse(String(release.published_at ?? "")) || 0 });
    }
  }
  return found.sort((a, b) => b.publishedAt - a.publishedAt);
}

/** The oldest Camoufox build this service works with: older ones are neither offered nor installed, whatever GitHub
 *  marks them as (2026-11-11, user: 必须下载 beta.39 或者大于 beta.39 的 camoufox 浏览器，不然会出问题). */
export const MIN_CAMOUFOX_BUILD = 39;

/** Whether a version is one this service works with: its build number is `MIN_CAMOUFOX_BUILD` or more. A name without
 *  a build number cannot be told to be too old and is let through. */
export function camoufoxSupported(version: string): boolean {
  const n = build(version);
  return n === null || n >= MIN_CAMOUFOX_BUILD;
}

/** The oldest Camoufox/Camoucat build that accepts Playwright 1.65+ `downloadOptions.legacyInterceptor` (daijro/camoucat
 *  commit `5683489` in `browser/additions/juggler/protocol/Protocol.js`, first tagged in `v159.0-beta.51`; `beta.45..50`
 *  including `v159.0-beta.48` did not include it; #6025, #6027, #6266). */
export const MIN_PLAYWRIGHT_165_BUILD = 51;

/** Whether a Camoufox/Camoucat build supports Playwright >= 1.65 (`legacyInterceptor`). Builds without a `beta.N` suffix
 *  (future stable tags) or `beta.51+` are supported; older `beta.39..50` builds are not. */
export function camoufoxSupportsPlaywright165(version: string): boolean {
  const n = build(version);
  return n === null || n >= MIN_PLAYWRIGHT_165_BUILD;
}

/** The newest build of Firefox `firefox` (as Playwright names it: `156.0`) that this service works with. One GitHub
 *  does not mark a pre-release is preferred; where none of those is new enough — 156's newest is beta.36, below the
 *  least — the newest pre-release that is, and with `prerelease` the newest of all. */
export function newestCamoufox(list: readonly CamoufoxRelease[], want: { readonly firefox: string; readonly prerelease?: boolean }): CamoufoxRelease | null {
  const major = want.firefox.split(".")[0];
  const fit = list.filter((r) => r.version.split(".")[0] === major && camoufoxSupported(r.version));
  return (want.prerelease ? undefined : fit.find((r) => !r.prerelease)) ?? fit[0] ?? null;
}

/** Camoufox numbers its builds in order, whatever Firefox they are of: `156.0.1-beta.39` is build 39. */
function build(version: string): number | null { const m = /beta\.(\d+)$/.exec(version); return m ? Number(m[1]) : null; }

/** Whether `candidate` is a build after the one installed. The newest build GitHub does not mark a pre-release can be
 *  older than what is installed — 156.0.1-beta.39 (a pre-release) installed, 156.0.1-beta.36 the newest that is not —
 *  and offering that as an update was offering to go back (2026-11-11, user: 这个升级怎么越升级版本越小). By the
 *  build's number; where a name has none, by when the two were published; unknown either way: any other build is. */
export function isNewerCamoufox(candidate: CamoufoxRelease, installed: string | null | undefined, list: readonly CamoufoxRelease[]): boolean {
  if (!installed) return true;
  if (candidate.version === installed) return false;
  const mine = build(installed), theirs = build(candidate.version);
  if (mine !== null && theirs !== null) return theirs > mine;
  const have = list.find((r) => r.version === installed);
  return have ? candidate.publishedAt > have.publishedAt : true;
}

/** Which Firefox a playwright-core drives, from its `browsers.json`. */
export function firefoxOf(browsers: unknown): string | null {
  if (!isObject(browsers) || !Array.isArray(browsers.browsers)) return null;
  const firefox = browsers.browsers.find((b) => isObject(b) && b.name === "firefox");
  return isObject(firefox) && typeof firefox.browserVersion === "string" ? firefox.browserVersion : null;
}

/** One version of playwright-core from the registry's answer (`GET /playwright-core`). */
export function playwrightRelease(body: unknown, version: string): (EngineSource & { readonly part: "playwright" }) | null {
  if (!isObject(body) || !isObject(body.versions)) return null;
  const entry = body.versions[version];
  if (!isObject(entry) || !isObject(entry.dist)) return null;
  const { tarball, integrity, unpackedSize } = entry.dist;
  if (typeof tarball !== "string" || typeof integrity !== "string" || !integrity.startsWith("sha512-")) return null;
  return { part: "playwright", version, url: tarball, bytes: Number(unpackedSize ?? 0), digest: integrity };
}

/** The newest released versions of playwright-core in the registry's answer, newest first: `1.65.2`, never an alpha,
 *  a beta, a `next` or any other with a tag after its numbers. */
export function stablePlaywrights(body: unknown, limit = 15): string[] {
  if (!isObject(body) || !isObject(body.versions)) return [];
  const parts = (v: string): number[] => v.split(".").map(Number);
  return Object.keys(body.versions)
    .filter((v) => /^\d+\.\d+\.\d+$/.test(v))
    .sort((a, b) => { const x = parts(a), y = parts(b); return (y[0]! - x[0]!) || (y[1]! - x[1]!) || (y[2]! - x[2]!); })
    .slice(0, limit);
}

/** `package/browsers.json` out of a playwright-core tarball (gzipped tar), parsed; null when it is not there. Only that
 *  one entry is read: nothing is unpacked to disk. */
export function browsersInTarball(gzipped: Uint8Array, gunzip: (data: Uint8Array) => Uint8Array): unknown {
  const tar = gunzip(gzipped);
  const text = (from: number, length: number): string => {
    const end = tar.indexOf(0, from);
    return Buffer.from(tar.subarray(from, end >= 0 && end < from + length ? end : from + length)).toString("utf8");
  };
  let at = 0;
  let longName: string | null = null;
  while (at + 512 <= tar.length) {
    const name = text(at, 100);
    if (!name) break;
    const size = parseInt(text(at + 124, 12).trim() || "0", 8) || 0;
    const type = String.fromCharCode(tar[at + 156] ?? 0);
    const prefix = text(at + 345, 155);
    const body = tar.subarray(at + 512, at + 512 + size);
    const full = longName ?? (prefix ? `${prefix}/${name}` : name);
    longName = null;
    if (type === "L") longName = Buffer.from(body).toString("utf8").replace(/\0+$/, "");
    else if ((type === "0" || type === "\0") && full.replace(/^[^/]+\//, "") === "browsers.json" && full.split("/").length === 2) {
      try { return JSON.parse(Buffer.from(body).toString("utf8")); } catch { return null; }
    }
    at += 512 + Math.ceil(size / 512) * 512;
  }
  return null;
}

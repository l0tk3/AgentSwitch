/** The browser engine as the service has it (docs/browser-v0.md §7.2 第 6 条): Camoufox with the Playwright that drives
 *  it — what is installed, what could be, and updating the pair. Called "kit" in code because "engine" already names
 *  the task engine and the agents' MCP engine; people see "Engine". Nothing here starts a browser except the check a
 *  new pair runs on itself. */

import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { gunzipSync } from "node:zlib";
import { camoufoxExecutable, downloadArchive, unpackArchive } from "./files.js";
import { activePlaywright, bundledPlaywright, firefoxVersion, playwrightIn, type PlaywrightCopy } from "./loader.js";
import { browsersInTarball, camoufoxReleases, camoufoxSupported, camoufoxSupportsPlaywright165, firefoxOf, isNewerCamoufox, MIN_CAMOUFOX_BUILD, newestCamoufox, playwrightRelease, stablePlaywrights, type CamoufoxRelease } from "./releases.js";
import { ENGINE_SETTINGS_FILE, EngineStore, type CachedSummary, type EnginePart, type Installed } from "./store.js";
import { EngineUpdater, type CachedActivation, type EngineSource, type UpdateDeps, type UpdateState } from "./update.js";

export const CAMOUFOX_RELEASES_URL = "https://api.github.com/repos/daijro/camoucat/releases?per_page=40";
export const PLAYWRIGHT_REGISTRY_URL = "https://registry.npmjs.org/playwright-core";

export type EngineSettings = {
  /** Whether to include pre-release/beta builds in version checks and the versions list (default: false; #6027). */
  readonly includePrerelease: boolean;
};

export type EngineAvailable = {
  /** The newest compatible build that is not the one installed; null: none, or it is installed already. */
  readonly camoufox: { readonly version: string; readonly bytes: number; readonly prerelease: boolean } | null;
  /** Companion Playwright version required when the available Camoufox/Camoucat build targets a newer Firefox major (#6027). */
  readonly playwright?: { readonly version: string; readonly bytes: number } | null;
  readonly checkedAt: number;
  readonly problem?: string;
};

export type EngineStatus = {
  readonly camoufox: { readonly installed: Installed | null; /** Its program is there to start. */ readonly ready: boolean };
  readonly playwright: { readonly bundled: string; readonly installed: Installed | null; readonly active: "bundled" | "installed"; readonly version: string; readonly firefox: string | null };
  /** `held: "tabs"`: a build fetched by itself is checked and ready, and waits for every tab to be closed before it is
   *  switched to (`switchNow` does not wait). */
  readonly update: UpdateState & { readonly held?: "tabs" };
  /** Since the last check. */
  readonly available?: EngineAvailable;
  /** Engine update preferences (`includePrerelease`; #6027). */
  readonly settings: EngineSettings;
  /** Cached engine binaries on disk (unused copies can be pruned without touching cookies/fingerprints/profiles; #6027). */
  readonly cached: CachedSummary;
};

/** One row of the version table (`GET /browser/engine/versions`): a Camoufox/Camoucat build this service works with,
 *  and the Playwright it goes with. */
export type EngineVersionRow = {
  readonly version: string;
  /** The Firefox it is of: the version's first number (`159`). */
  readonly firefox: number;
  readonly prerelease: boolean;
  readonly publishedAt: number;
  readonly bytes: number;
  /** It is the one installed (currently active). */
  readonly installed: boolean;
  /** Already cached on disk for instant switching without re-downloading (#6027). */
  readonly cached?: boolean;
  /** `current`: the Playwright in use drives its Firefox; `bundled`: the app's bundled Playwright drives it; a version:
   *  the newest released playwright-core that does, installed with it; null: none does (it cannot be installed). */
  readonly playwright: "current" | "bundled" | string | null;
  /** The size of that playwright-core, when one comes with it. */
  readonly playwrightBytes?: number;
  /** Why a row cannot be selected yet (e.g. Playwright >= 1.65 requires Camoucat `beta.51+` `legacyInterceptor` support). */
  readonly reason?: string;
};

/** Playwright 1.65+ sends `legacyInterceptor` in `Browser.setDownloadOptions`, which Camoufox/Camoucat builds older than
 *  `beta.51` (including `beta.48`) reject; `beta.51+` supports it natively without patching playwright-core (#1368, #6027, #6266). */
export const PLAYWRIGHT_WAITING_FOR_CAMOUFOX = "1.65.0";
export const WAITING_FOR_CAMOUFOX_REASON = "等 Camoufox 支持";

export function playwrightNeedsCamoufoxSupport(version: string): boolean {
  const parts = version.match(/^(\d+)\.(\d+)\.(\d+)/)?.slice(1).map(Number);
  if (!parts || parts.length < 3) return false;
  const floor = PLAYWRIGHT_WAITING_FOR_CAMOUFOX.split(".").map(Number);
  for (let i = 0; i < 3; i++) if (parts[i]! !== floor[i]!) return parts[i]! > floor[i]!;
  return true;
}

export type EngineVersions = {
  readonly rows: readonly EngineVersionRow[];
  /** The Playwright in use and the Firefox it drives. */
  readonly playwright: { readonly version: string; readonly active: "bundled" | "installed"; readonly firefox: string | null };
  readonly checkedAt: number;
  /** Current pre-release toggle preference (#6027). */
  readonly includePrerelease: boolean;
  /** What could not be read (GitHub, the registry); said as it is. */
  readonly problem?: string;
};

/** How many of the newest released playwright-core versions are looked at for the Firefox they drive. */
export const PLAYWRIGHTS_LOOKED_AT = 15;

export type EngineUpdateRequest = {
  /** A version (`156.0.1-beta.34`), or `latest`: the newest build for the Firefox in use. */
  readonly camoufox?: string | undefined;
  /** A version of playwright-core, or `bundled`: back to the copy that came with the app. */
  readonly playwright?: string | undefined;
  /** `latest` may be a pre-release. */
  readonly prerelease?: boolean | undefined;
};

export type EngineUpdateAnswer = { readonly ok: true } | { readonly ok: false; readonly status: 400 | 409 | 502; readonly error: string };

export type ReleasesFetchResult =
  | { readonly notModified: true }
  | { readonly notModified: false; readonly body: unknown; readonly etag?: string };

export type EngineKitOptions = {
  /** `$AGENTSWITCH_HOME/browser/engine`. */
  readonly root: string;
  readonly platform?: string;
  readonly arch?: string;
  readonly now?: () => number;
  readonly fetchJson?: (url: string) => Promise<unknown>;
  /** Conditional GitHub releases fetcher supporting `If-None-Match` / `304` and rate-limit error formatting (#6489). */
  readonly fetchReleases?: (url: string, etag?: string) => Promise<ReleasesFetchResult>;
  readonly download?: UpdateDeps["download"];
  readonly unpack?: UpdateDeps["unpack"];
  readonly selfCheck?: UpdateDeps["selfCheck"];
  /** The engine looks after itself as browsers are started (`ensure`): installed when there is none, updated when a
   *  newer build is out. Off unless asked for: the running service asks (engine/setup.ts). */
  readonly auto?: boolean;
  /** How a wait is slept through (tests). */
  readonly sleep?: (ms: number) => Promise<void>;
  /** A playwright-core tarball's bytes, to read its `browsers.json` (tests give a small one). */
  readonly fetchBytes?: (url: string) => Promise<Uint8Array>;
  /** Which Firefox each playwright-core drives, as found: asked once per version. Default: beside the engine's folder
   *  (`<home>/browser/playwright-firefox.json`), where the engine's own sweep does not reach. */
  readonly firefoxCache?: string;
  /** Persistent ETag + releases cache file beside `<home>/browser/` so 304 avoids rate-limit quota and 403/offline
   *  falls back cleanly (#6489). Default: `<home>/browser/camoufox-releases.json`. */
  readonly releasesCache?: string;
};

/** A browser's start asks what is new this often at most… */
export const AUTO_CHECK_EVERY_MS = 6 * 60 * 60 * 1000;
/** …and again this soon after a check that could not be made. */
export const AUTO_CHECK_RETRY_MS = 30 * 60 * 1000;
/** A build fetched by itself is switched to once no tab is open: looked at this often. */
export const AUTO_SWITCH_POLL_MS = 5000;

const unrefSleep = (ms: number): Promise<void> => new Promise((resolve) => { setTimeout(resolve, ms).unref(); });

/** Turns a non-OK GitHub REST API response into a clear user-facing error message, detecting unauthenticated IP rate
 *  limits (`x-ratelimit-remaining: 0`, `retry-after`, or rate-limit JSON message) and showing reset ETA (#6489). */
export function formatGitHubHttpError(
  status: number,
  headers: { get(name: string): string | null },
  nowMs: number,
  bodyMessage?: string,
): string {
  const remaining = headers.get("x-ratelimit-remaining");
  const retryAfter = headers.get("retry-after");
  const isRateLimit = (status === 403 || status === 429)
    && (remaining === "0" || retryAfter !== null || (bodyMessage !== undefined && /rate limit/i.test(bodyMessage)));
  if (!isRateLimit) return `HTTP ${status}`;
  let waitSec = 0;
  if (retryAfter !== null) {
    const parsed = Number(retryAfter);
    if (Number.isFinite(parsed) && parsed > 0) waitSec = Math.ceil(parsed);
  }
  if (waitSec <= 0) {
    const reset = Number(headers.get("x-ratelimit-reset") ?? "");
    if (Number.isFinite(reset) && reset > 0) waitSec = Math.max(0, Math.ceil(reset - nowMs / 1000));
  }
  if (waitSec > 0) {
    const mins = Math.max(1, Math.ceil(waitSec / 60));
    return `GitHub API 限流（约 ${mins} 分钟后恢复，共享代理出口 IP 易触发）`;
  }
  return "GitHub API 限流（请稍后重试，共享代理出口 IP 易触发）";
}

async function fetchBytes(url: string): Promise<Uint8Array> {
  const res = await fetch(url, { headers: { "User-Agent": "AgentSwitch" }, signal: AbortSignal.timeout(30_000) });
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  return new Uint8Array(await res.arrayBuffer());
}

async function fetchJson(url: string): Promise<unknown> {
  const res = await fetch(url, { headers: { Accept: "application/json", "User-Agent": "AgentSwitch" }, signal: AbortSignal.timeout(20_000) });
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  return res.json();
}

async function defaultFetchReleases(url: string, etag: string | undefined, now: () => number): Promise<ReleasesFetchResult> {
  const headers: Record<string, string> = { Accept: "application/vnd.github+json", "User-Agent": "AgentSwitch" };
  if (etag) headers["If-None-Match"] = etag;
  const res = await fetch(url, { headers, signal: AbortSignal.timeout(20_000) });
  if (res.status === 304) return { notModified: true };
  if (!res.ok) {
    let message: string | undefined;
    if (res.status === 403 || res.status === 429) {
      try {
        const body = await res.json() as { message?: unknown };
        if (typeof body?.message === "string") message = body.message;
      } catch { /* non-JSON body */ }
    }
    throw new Error(formatGitHubHttpError(res.status, res.headers, now(), message));
  }
  const nextEtag = res.headers.get("etag") ?? undefined;
  return { notModified: false, body: await res.json(), ...(nextEtag ? { etag: nextEtag } : {}) };
}

type ReleasesCache = {
  readonly url: string;
  readonly platform: string;
  readonly arch: string;
  readonly etag?: string;
  readonly fetchedAt: number;
  readonly releases: readonly CamoufoxRelease[];
};

export class EngineKit {
  readonly store: EngineStore;
  private readonly updater: EngineUpdater;
  private readonly platform: string;
  private readonly arch: string;
  private readonly now: () => number;
  private readonly fetchJson: (url: string) => Promise<unknown>;
  private readonly fetchReleases: (url: string, etag?: string) => Promise<ReleasesFetchResult>;
  private available: EngineAvailable | undefined;
  private switching: ((apply: () => void) => Promise<void>) | undefined;
  private readonly auto: boolean;
  private readonly sleep: (ms: number) => Promise<void>;
  private idle: (() => boolean) | undefined;
  /** Starts of a browser waiting for the first engine to be installed. */
  private waiting = 0;
  /** While a switch is made: from the browsers' stop to the new pair (or the old one kept). A browser that would start
   *  meanwhile — one already stopped for the switch, or one new — waits for it (review #1145), and starts on the pair
   *  then in use. */
  private applying: Promise<void> | null = null;
  /** The update under way was begun by `ensure` over an engine in use: it switches once no tab is open. */
  private quiet = false;
  private abandoned = false;
  private holding = false;
  private autoCheckAfter = 0;
  private readonly fetchBytes: (url: string) => Promise<Uint8Array>;
  private readonly firefoxCache: string;
  private readonly releasesCache: string;

  constructor(opts: EngineKitOptions) {
    this.fetchBytes = opts.fetchBytes ?? fetchBytes;
    this.firefoxCache = opts.firefoxCache ?? join(dirname(opts.root), "playwright-firefox.json");
    this.releasesCache = opts.releasesCache ?? join(dirname(opts.root), "camoufox-releases.json");
    this.auto = opts.auto ?? false;
    this.sleep = opts.sleep ?? unrefSleep;
    this.store = new EngineStore(opts.root);
    this.platform = opts.platform ?? process.platform;
    this.arch = opts.arch ?? process.arch;
    this.now = opts.now ?? Date.now;
    this.fetchJson = opts.fetchJson ?? fetchJson;
    this.fetchReleases = opts.fetchReleases
      ?? (opts.fetchJson
        ? async (url) => ({ notModified: false as const, body: await opts.fetchJson!(url) })
        : (url, etag) => defaultFetchReleases(url, etag, this.now));
    this.updater = new EngineUpdater({
      store: this.store, now: this.now,
      download: opts.download ?? downloadArchive,
      unpack: opts.unpack ?? ((part, archive, into, signal) => unpackArchive(part, archive, into, signal, this.platform)),
      selfCheck: opts.selfCheck ?? (async () => ({ ok: false, reason: "此服务未配置自检，不能更新引擎。" })),
      switching: (apply) => this.switch(apply),
    });
  }

  /** Whoever runs a browser on the engine says how a new copy is switched to around it: stopped before, started again
   *  with its tabs after (the host's `restart`). */
  aroundSwitch(switching: (apply: () => void) => Promise<void>): void {
    this.switching = switching;
  }

  /** Whether any tab is open in a browser on the engine. A build `ensure` fetched over one in use is not switched to
   *  under an open page — a sign-in half done, an agent in the middle of a form: it waits for this. */
  idleWhen(idle: () => boolean): void {
    this.idle = idle;
  }

  private async switch(apply: () => void): Promise<void> {
    // A browser's start is waiting for this very engine: there is no Camoufox to stop, and stopping the browser that
    // waits would wait for its own start.
    if (this.waiting > 0 || !this.switching) { apply(); return; }
    try {
      while (this.quiet && this.idle && !this.idle()) {
        if (this.abandoned) throw new Error("已取消。");
        this.holding = true;
        await this.sleep(AUTO_SWITCH_POLL_MS);
      }
      // Cancelled while it waited for the tabs to close, the last one closing before the next look (review #1180).
      if (this.abandoned) throw new Error("已取消。");
    } finally {
      this.holding = false;
    }
    // Starts wait from before the first browser stops until the switch is made or given up — not past it: the browsers
    // stopped for it come back with their tabs after, and would wait for themselves.
    let open: () => void = () => {};
    this.applying = new Promise<void>((resolve) => { open = resolve; });
    const done = (): void => { this.applying = null; open(); };
    try {
      await this.switching(() => { try { apply(); } finally { done(); } });
    } finally {
      done();
    }
  }

  /** Before a browser starts on the engine: once no switch is being made. */
  async switched(): Promise<void> {
    while (this.applying) await this.applying;
  }

  /** The build that waits for the tabs to be closed is switched to now: the browsers stop and come back with their
   *  tabs, as after a manual update. False: nothing was waiting. */
  switchNow(): boolean {
    if (!this.holding) return false;
    this.quiet = false;
    return true;
  }

  /** What about the engine is the person's to act on, for a mark where the browser is not on screen (the rail's
   *  Browser icon; 2026-11-11, user: 如果浏览器更新需要手动确认或者要等到浏览器手动关闭才能升级版本的话需要在浏览器
   *  图标上显示事件提示): a build that waits for the tabs to be closed, or a newer one that nothing is fetching. */
  notice(): "held" | "available" | null {
    if (this.holding) return "held";
    if (!this.updater.state().running && this.available && this.notInstalled(this.available).camoufox) return "available";
    return null;
  }

  /** Before a browser starts (docs/browser-v0.md §7.2 第 6 条, 2026-11-11; user: profile 需要用到浏览器时或者启动浏览器
   *  时浏览器自动下载更新安装). With no Camoufox installed the newest one that fits is downloaded, checked and
   *  installed, and the start waits for it — what the start then finds is that Camoufox, or, if it could not be
   *  installed, no Camoufox as before (the reason is in `status().update`). With one installed the start does not
   *  wait: now and then it is asked whether a newer build is out (or the installed one is older than the least this
   *  service works with), and that build is fetched and checked beside the one in use and switched to once no tab is
   *  open. Never throws. */
  async ensure(): Promise<void> {
    if (!this.auto) return;
    const missing = (): boolean => this.store.installed("camoufox") === null;
    if (missing()) {
      // An update that brings no Camoufox, or one being switched to now — this start may be a browser coming back
      // from that very switch, which the update waits for: nothing to wait for, the start goes on as it can
      // (review #1178).
      const under = this.updater.state();
      if (under.running && (!under.to?.camoufox || under.phase === "switch")) return;
      // One that could not be fetched is not tried again at every start: a Mac that is offline would wait each time.
      if (!this.updater.state().running && this.now() < this.autoCheckAfter) return;
      this.waiting += 1;
      try {
        if (!this.updater.state().running) {
          const began = await this.update({ camoufox: "latest" });
          if (!began.ok) this.problem(began.error);
        }
        const ended = await this.updater.done();
        if (missing()) {
          this.autoCheckAfter = this.now() + AUTO_CHECK_RETRY_MS;
          if (ended.error && !ended.cancelled) this.problem(ended.error);
        }
      } catch (err) {
        this.problem((err as Error).message || String(err));
      } finally {
        this.waiting -= 1;
      }
      return;
    }
    if (this.updater.state().running || this.now() < this.autoCheckAfter) return;
    this.autoCheckAfter = this.now() + AUTO_CHECK_EVERY_MS;
    void this.check().then(async (status) => {
      if (status.available?.problem) { this.autoCheckAfter = this.now() + AUTO_CHECK_RETRY_MS; return; }
      if (!status.available?.camoufox || this.updater.state().running) return;
      const began = await this.update({ camoufox: "latest" });
      if (began.ok) this.quiet = true;
    }).catch(() => { this.autoCheckAfter = this.now() + AUTO_CHECK_RETRY_MS; });
  }

  /** Why the engine could not be fetched by itself, where a check's problem is told. */
  private problem(reason: string): void {
    this.available = { camoufox: this.available?.camoufox ?? null, checkedAt: this.now(), problem: reason };
  }

  /** As the service starts: broken/interrupted leftovers are cleared while valid cached versions stay for rollback (#6027). */
  start(): string[] {
    return this.store.sweep({ preserveCached: true });
  }

  settings(): EngineSettings {
    const file = join(this.store.root, ENGINE_SETTINGS_FILE);
    if (!existsSync(file)) return { includePrerelease: false };
    try {
      const raw = JSON.parse(readFileSync(file, "utf8")) as { includePrerelease?: unknown };
      return { includePrerelease: raw?.includePrerelease === true };
    } catch { return { includePrerelease: false }; }
  }

  setSettings(next: EngineSettings): EngineSettings {
    const prev = this.settings();
    const clean: EngineSettings = { includePrerelease: next.includePrerelease === true };
    mkdirSync(this.store.root, { recursive: true, mode: 0o700 });
    const file = join(this.store.root, ENGINE_SETTINGS_FILE);
    const part = `${file}.part`;
    writeFileSync(part, JSON.stringify(clean), { mode: 0o600 });
    renameSync(part, file);
    if (prev.includePrerelease !== clean.includePrerelease) this.available = undefined;
    return clean;
  }

  /** Deletes non-active cached engine binaries under `<root>/{camoufox,playwright}` without touching cookies/fingerprints/profiles (#6027). */
  prune(): { readonly ok: true; readonly removed: readonly { readonly part: EnginePart; readonly version: string; readonly bytes: number }[]; readonly freedBytes: number } | { readonly ok: false; readonly status: 409; readonly error: string } {
    if (this.updater.state().running) return { ok: false, status: 409, error: "引擎正在更新中，请稍后再清理旧版本。" };
    const unreadable = this.store.problem();
    if (unreadable) return { ok: false, status: 409, error: unreadable };
    const result = this.store.pruneUnused();
    return { ok: true, ...result };
  }

  /** The Playwright to use now. */
  playwright(): PlaywrightCopy {
    return activePlaywright(this.store);
  }

  /** The installed Camoufox's program, or null when there is none to start. */
  executable(): string | null {
    return this.store.installed("camoufox") ? camoufoxExecutable(this.store.dir("camoufox"), this.platform) : null;
  }

  status(): EngineStatus {
    const active = this.playwright();
    return {
      camoufox: { installed: this.store.installed("camoufox"), ready: this.executable() !== null },
      playwright: { bundled: bundledPlaywright().version, installed: this.store.installed("playwright"), active: active.from, version: active.version, firefox: firefoxVersion(active) },
      update: { ...this.updater.state(), ...(this.holding ? { held: "tabs" as const } : {}) },
      ...(this.available ? { available: this.notInstalled(this.available) } : {}),
      settings: this.settings(),
      cached: this.store.cachedSummary(),
    };
  }

  /** What a check found, without the build that has been installed since. */
  private notInstalled(available: EngineAvailable): EngineAvailable {
    if (available.camoufox && available.camoufox.version === this.store.installed("camoufox")?.version) {
      const { playwright: _pw, ...rest } = available;
      return { ...rest, camoufox: null };
    }
    return available;
  }

  /** Once the update under way (or the last one) is over. */
  settled(): Promise<UpdateState> {
    return this.updater.done();
  }

  cancel(): void {
    this.abandoned = true;
    this.updater.cancel();
  }

  private readReleasesCache(): ReleasesCache | null {
    try {
      const raw = JSON.parse(readFileSync(this.releasesCache, "utf8")) as Record<string, unknown>;
      if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
      if (raw.url !== CAMOUFOX_RELEASES_URL || raw.platform !== this.platform || raw.arch !== this.arch) return null;
      if (!Array.isArray(raw.releases)) return null;
      const valid: CamoufoxRelease[] = [];
      for (const item of raw.releases) {
        if (!item || typeof item !== "object" || Array.isArray(item)) continue;
        const r = item as Record<string, unknown>;
        if (r.part !== "camoufox" || typeof r.version !== "string" || !r.version
          || typeof r.url !== "string" || !r.url
          || typeof r.digest !== "string" || !r.digest.startsWith("sha256:")) continue;
        valid.push({
          part: "camoufox",
          version: r.version,
          url: r.url,
          bytes: Number(r.bytes ?? 0),
          digest: r.digest,
          prerelease: r.prerelease === true,
          publishedAt: Number(r.publishedAt ?? 0),
        });
      }
      return {
        url: CAMOUFOX_RELEASES_URL,
        platform: this.platform,
        arch: this.arch,
        ...(typeof raw.etag === "string" && raw.etag ? { etag: raw.etag } : {}),
        fetchedAt: Number(raw.fetchedAt ?? 0),
        releases: valid,
      };
    } catch {
      return null;
    }
  }

  private writeReleasesCache(cache: ReleasesCache): void {
    try {
      mkdirSync(dirname(this.releasesCache), { recursive: true });
      const part = `${this.releasesCache}.part`;
      writeFileSync(part, JSON.stringify(cache));
      renameSync(part, this.releasesCache);
    } catch {
      // Refetched next time.
    }
  }

  /** Fetches Camoufox/Camoucat releases with `If-None-Match` (`304` uses 0 GitHub quota) and persists verified release
   *  metadata to disk; when `allowStale` is true, falls back to cached releases on transient errors / 403 rate limits (#6489). */
  private async fetchCamoufoxReleases(opts: { readonly allowStale?: boolean } = {}): Promise<{
    readonly list: readonly CamoufoxRelease[];
    readonly staleProblem?: string;
  }> {
    const cached = this.readReleasesCache();
    try {
      const res = await this.fetchReleases(CAMOUFOX_RELEASES_URL, cached?.etag);
      if (res.notModified) {
        if (cached) {
          this.writeReleasesCache({ ...cached, fetchedAt: this.now() });
          return { list: cached.releases };
        }
        throw new Error("HTTP 304");
      }
      const list = camoufoxReleases(res.body, { platform: this.platform, arch: this.arch });
      this.writeReleasesCache({
        url: CAMOUFOX_RELEASES_URL,
        platform: this.platform,
        arch: this.arch,
        ...(res.etag ? { etag: res.etag } : {}),
        fetchedAt: this.now(),
        releases: list,
      });
      return { list };
    } catch (err) {
      if (opts.allowStale && cached && cached.releases.length > 0) {
        return { list: cached.releases, staleProblem: (err as Error).message || String(err) };
      }
      throw err;
    }
  }

  private async releases(allowStale = false): Promise<readonly CamoufoxRelease[]> {
    return (await this.fetchCamoufoxReleases({ allowStale })).list;
  }

  /** Locally cached Playwright copies on disk indexed by Firefox major so offline/rate-limited switching between already
   *  cached `(camoufox, playwright)` pairs works without querying npm (#6489). */
  private cachedPlaywrightPairs(): {
    readonly any: Map<number, { readonly version: string; readonly bytes: number }>;
    readonly legacy: Map<number, { readonly version: string; readonly bytes: number }>;
  } {
    const any = new Map<number, { readonly version: string; readonly bytes: number }>();
    const legacy = new Map<number, { readonly version: string; readonly bytes: number }>();
    const major = (v: string | null | undefined): number => Number((v ?? "").split(".")[0]) || 0;
    for (const c of this.store.cached("playwright")) {
      const copy = playwrightIn(join(this.store.root, "playwright", c.folder));
      if (!copy) continue;
      const m = major(firefoxVersion(copy));
      if (m <= 0) continue;
      const entry = { version: c.installed.version, bytes: c.installed.bytes };
      if (!any.has(m)) any.set(m, entry);
      if (!playwrightNeedsCamoufoxSupport(c.installed.version) && !legacy.has(m)) legacy.set(m, entry);
    }
    return { any, legacy };
  }

  /** Resolves newest compatible Playwright versions from npm for each wanted Firefox major (`any` includes >= 1.65 for
   *  Camoucat `beta.51+`; `legacy` holds `< 1.65` for older `beta.39..50` builds; #6027, #6266). */
  private async resolvePlaywrightPairs(wanted: readonly number[]): Promise<{
    readonly any: Map<number, { readonly version: string; readonly bytes: number }>;
    readonly legacy: Map<number, { readonly version: string; readonly bytes: number }>;
    readonly problem?: string;
  }> {
    const any = new Map<number, { readonly version: string; readonly bytes: number }>();
    const legacy = new Map<number, { readonly version: string; readonly bytes: number }>();
    if (!wanted.length) return { any, legacy };
    let problem: string | undefined;
    const major = (v: string | null | undefined): number => Number((v ?? "").split(".")[0]) || 0;
    try {
      const registry = await this.fetchJson(PLAYWRIGHT_REGISTRY_URL);
      const known = this.readFirefoxCache();
      let learned = false;
      const least = Math.min(...wanted);
      for (const version of stablePlaywrights(registry, PLAYWRIGHTS_LOOKED_AT)) {
        let drives: string | null | undefined = known[version];
        if (drives === undefined) {
          const source = playwrightRelease(registry, version);
          if (!source) continue;
          try {
            drives = firefoxOf(browsersInTarball(await this.fetchBytes(source.url), (d) => gunzipSync(d)));
          } catch (err) {
            problem ??= `无法读取 playwright-core ${version}：${(err as Error).message}`;
            continue;
          }
          if (drives === null) continue;
          known[version] = drives;
          learned = true;
        }
        const m = major(drives);
        if (wanted.includes(m)) {
          const entry = { version, bytes: playwrightRelease(registry, version)?.bytes ?? 0 };
          if (!any.has(m)) any.set(m, entry);
          if (!playwrightNeedsCamoufoxSupport(version) && !legacy.has(m)) legacy.set(m, entry);
        }
        if (m < least || (any.size === wanted.length && legacy.size === wanted.length)) break;
      }
      if (learned) this.writeFirefoxCache(known);
    } catch (err) {
      problem ??= `无法读取 Playwright 的版本：${(err as Error).message}`;
    }
    return { any, legacy, ...(problem ? { problem } : {}) };
  }

  /** Picks the best installable `(camoufox, playwright)` upgrade candidate across current and newer Firefox majors (#6027). */
  private async pickLatest(list: readonly CamoufoxRelease[], includePrerelease: boolean): Promise<{
    readonly camoufox: CamoufoxRelease | null;
    readonly playwright: { readonly version: string; readonly bytes: number } | null;
  }> {
    const firefox = firefoxVersion(this.playwright());
    const major = (v: string | null | undefined): number => Number((v ?? "").split(".")[0]) || 0;
    const mine = major(firefox);
    const usable = list.filter((r) => camoufoxSupported(r.version) && !/-alpha\./.test(r.version));
    const newerMajors = [...new Set(usable.map((r) => major(r.version)).filter((m) => m > mine && (includePrerelease || usable.some((x) => major(x.version) === m && !x.prerelease))))];
    if (newerMajors.length > 0) {
      const resolved = await this.resolvePlaywrightPairs(newerMajors);
      const match = (r: CamoufoxRelease) => {
        const m = major(r.version);
        return camoufoxSupportsPlaywright165(r.version) ? resolved.any.get(m) ?? null : resolved.legacy.get(m) ?? null;
      };
      const eligible = usable.filter((r) => major(r.version) > mine && (includePrerelease || !r.prerelease) && match(r) !== null);
      if (eligible.length > 0) {
        const best = eligible[0]!;
        return { camoufox: best, playwright: match(best) };
      }
    }
    const same = firefox ? newestCamoufox(usable, { firefox, ...(includePrerelease ? { prerelease: true } : {}) }) : null;
    return { camoufox: same, playwright: null };
  }

  /** Asks what could be installed (respecting `settings.includePrerelease` when `opts.prerelease` is omitted; #6027). */
  async check(opts: { readonly prerelease?: boolean | undefined } = {}): Promise<EngineStatus> {
    try {
      const includePre = opts.prerelease ?? this.settings().includePrerelease;
      const list = await this.releases();
      const picked = await this.pickLatest(list, includePre);
      // Only a build after the one installed is an update: the newest that is not a pre-release may be an older one.
      const fresh = picked.camoufox && isNewerCamoufox(picked.camoufox, this.store.installed("camoufox")?.version, list) ? picked.camoufox : null;
      this.available = {
        camoufox: fresh && { version: fresh.version, bytes: fresh.bytes, prerelease: fresh.prerelease },
        ...(fresh && picked.playwright ? { playwright: picked.playwright } : {}),
        checkedAt: this.now(),
      };
    } catch (err) {
      this.available = { camoufox: null, checkedAt: this.now(), problem: `无法读取可用的版本：${(err as Error).message}` };
    }
    return this.status();
  }

  /** Every Camoufox/Camoucat build this service works with (beta.${MIN_CAMOUFOX_BUILD} or later), newest first, each with
   *  the Playwright it goes with. Uses `ETag/304` + persistent disk cache, and falls back to cached release metadata or
   *  locally installed/cached copies when GitHub is rate-limited or unreachable (#6489). */
  async versions(): Promise<EngineVersions> {
    const active = this.playwright();
    const bundledCopy = bundledPlaywright();
    const firefox = firefoxVersion(active);
    const bundledFirefox = firefoxVersion(bundledCopy);
    const includePrerelease = this.settings().includePrerelease;
    const head = { playwright: { version: active.version, active: active.from, firefox }, checkedAt: this.now(), includePrerelease };
    const major = (v: string | null | undefined): number => Number((v ?? "").split(".")[0]) || 0;
    const mine = major(firefox);
    const bundledMajor = major(bundledFirefox);
    const activeNeeds165 = playwrightNeedsCamoufoxSupport(active.version);
    const bundledNeeds165 = playwrightNeedsCamoufoxSupport(bundledCopy.version);
    const installed = this.store.installed("camoufox")?.version;
    const localCopies = this.store.cached("camoufox");
    const cachedVersions = new Set(localCopies.map((c) => c.installed.version));
    const localPw = this.cachedPlaywrightPairs();

    let list: CamoufoxRelease[];
    let githubProblem: string | undefined;
    let localOnly = false;
    try {
      // An `-alpha.N` build is of Camoufox's older line (146–152 on 2026-12-09): its number is not a beta's, so
      // `camoufoxSupported` cannot tell it is too old; the table leaves it out.
      const got = await this.fetchCamoufoxReleases({ allowStale: true });
      list = got.list.filter((r) => camoufoxSupported(r.version) && !/-alpha\./.test(r.version));
      if (got.staleProblem) githubProblem = `无法刷新版本列表（${got.staleProblem}），当前显示上次缓存`;
    } catch (err) {
      const reason = (err as Error).message || String(err);
      // No disk release cache yet: synthesize rows from locally installed/cached executables so switching still works (#6489).
      const seen = new Set<string>();
      const localList: CamoufoxRelease[] = [];
      for (const c of localCopies) {
        const v = c.installed.version;
        if (seen.has(v) || !camoufoxSupported(v) || /-alpha\./.test(v)) continue;
        if (camoufoxExecutable(join(this.store.root, "camoufox", c.folder), this.platform) === null) continue;
        seen.add(v);
        localList.push({
          part: "camoufox",
          version: v,
          url: "",
          bytes: c.installed.bytes,
          digest: c.installed.digest,
          prerelease: /-(?:beta|rc)\./.test(v),
          publishedAt: c.installed.installedAt,
        });
      }
      if (!localList.length) {
        return { ...head, rows: [], problem: `无法读取可用的版本：${reason}` };
      }
      list = localList;
      localOnly = true;
      githubProblem = `无法读取可用的版本：${reason}（当前仅显示本机已缓存版本）`;
    }
    const canUseCurrent = (r: CamoufoxRelease): boolean => major(r.version) === mine && mine > 0 && (!activeNeeds165 || camoufoxSupportsPlaywright165(r.version));
    const canUseBundled = (r: CamoufoxRelease): boolean => !canUseCurrent(r) && active.from === "installed" && major(r.version) === bundledMajor && bundledMajor > 0 && (!bundledNeeds165 || camoufoxSupportsPlaywright165(r.version));
    const localPairFor = (r: CamoufoxRelease) => {
      const m = major(r.version);
      return camoufoxSupportsPlaywright165(r.version) ? localPw.any.get(m) ?? null : localPw.legacy.get(m) ?? null;
    };
    const wanted = [...new Set(
      list
        .filter((r) => !canUseCurrent(r) && !canUseBundled(r) && !(localOnly && localPairFor(r) !== null))
        .map((r) => major(r.version))
        .filter((m) => m > 0),
    )];
    const resolved = await this.resolvePlaywrightPairs(wanted);
    const rows = list.map((r): EngineVersionRow => {
      const m = major(r.version);
      const isCurrent = canUseCurrent(r);
      const isBundled = canUseBundled(r);
      const pair = isCurrent || isBundled
        ? null
        : ((camoufoxSupportsPlaywright165(r.version) ? resolved.any.get(m) ?? null : resolved.legacy.get(m) ?? null) ?? localPairFor(r));
      const blockedBy165 = !isCurrent && !isBundled && !pair && !camoufoxSupportsPlaywright165(r.version)
        && (resolved.any.has(m) || localPw.any.has(m) || (m === mine && activeNeeds165) || (m === bundledMajor && bundledNeeds165));
      const waitReason = blockedBy165 ? WAITING_FOR_CAMOUFOX_REASON : undefined;
      return {
        version: r.version, firefox: m, prerelease: r.prerelease, publishedAt: r.publishedAt, bytes: r.bytes,
        installed: r.version === installed,
        ...(cachedVersions.has(r.version) && r.version !== installed ? { cached: true } : {}),
        playwright: isCurrent ? "current" : isBundled ? "bundled" : pair?.version ?? null,
        ...(pair ? { playwrightBytes: pair.bytes } : {}),
        ...(waitReason ? { reason: waitReason } : {}),
      };
    });
    const problem = [githubProblem, resolved.problem].filter(Boolean).join("；") || undefined;
    return { ...head, rows, ...(problem ? { problem } : {}) };
  }

  private readFirefoxCache(): Record<string, string> {
    try {
      const got = JSON.parse(readFileSync(this.firefoxCache, "utf8")) as unknown;
      if (typeof got !== "object" || got === null || Array.isArray(got)) return {};
      return Object.fromEntries(Object.entries(got).filter((e): e is [string, string] => typeof e[1] === "string"));
    } catch {
      return {};
    }
  }

  private writeFirefoxCache(known: Record<string, string>): void {
    try {
      mkdirSync(dirname(this.firefoxCache), { recursive: true });
      const part = `${this.firefoxCache}.part`;
      writeFileSync(part, JSON.stringify(known));
      renameSync(part, this.firefoxCache);
    } catch {
      // Asked again next time.
    }
  }

  /** Starts an update or cached version switch; the answer says whether it began (its progress is in `status().update`). */
  async update(req: EngineUpdateRequest): Promise<EngineUpdateAnswer> {
    const refuse = (error: string, status: 400 | 409 | 502 = 400): EngineUpdateAnswer => ({ ok: false, status, error });
    if (this.updater.state().running) return refuse("引擎正在更新中。", 409);
    if (!req.camoufox && !req.playwright) return refuse("未指定要更新的内容。");
    const unreadable = this.store.problem();
    if (unreadable) return refuse(unreadable, 409);
    if (req.playwright === "bundled" && !req.camoufox) {
      if (!this.store.listed("playwright")) return { ok: true };
      // As an update goes: the pair checks itself, the browsers stop and come back around the switch (review #1145).
      this.quiet = false;
      this.abandoned = false;
      return this.updater.startBundled({ keepPrevious: true }).ok ? { ok: true } : refuse("引擎正在更新中。", 409);
    }
    const sources: EngineSource[] = [];
    const cached: CachedActivation[] = [];
    let wantBundled = req.playwright === "bundled";
    let targetPlaywright = req.playwright && req.playwright !== "bundled" ? req.playwright : undefined;
    let targetCamoufoxVersion: string | undefined;
    try {
      if (req.camoufox) {
        if (req.camoufox === "latest" && targetPlaywright) return refuse("同时更新 Playwright 时请指定 Camoufox 的版本。");
        if (req.camoufox !== "latest") {
          const cachedFox = this.store.findCached("camoufox", req.camoufox);
          if (cachedFox && camoufoxExecutable(cachedFox.dir, this.platform) !== null) {
            if (!camoufoxSupported(cachedFox.installed.version)) return refuse(`Camoufox ${cachedFox.installed.version} 过旧：需要 beta.${MIN_CAMOUFOX_BUILD} 或更新的构建。`);
            targetCamoufoxVersion = cachedFox.installed.version;
            cached.push({ part: "camoufox", folder: cachedFox.folder, dir: cachedFox.dir, note: cachedFox.installed });
          }
        }
        if (!targetCamoufoxVersion) {
          const list = await this.releases(true);
          const includePre = req.prerelease ?? this.settings().includePrerelease;
          let source: CamoufoxRelease | null = null;
          if (req.camoufox === "latest") {
            const picked = await this.pickLatest(list, includePre);
            source = picked.camoufox;
            if (picked.playwright) targetPlaywright = picked.playwright.version;
          } else {
            source = list.find((r) => r.version === req.camoufox) ?? null;
          }
          if (source && !camoufoxSupported(source.version)) return refuse(`Camoufox ${source.version} 过旧：需要 beta.${MIN_CAMOUFOX_BUILD} 或更新的构建。`);
          // `latest` never goes back: a build named outright may (that is how one returns to an older build).
          if (source && req.camoufox === "latest" && !isNewerCamoufox(source, this.store.installed("camoufox")?.version, list)) {
            return refuse(`已安装的 Camoufox ${this.store.installed("camoufox")?.version ?? ""} 不比可用的 ${source.version} 旧，无需更新。`);
          }
          const firefox = firefoxVersion(this.playwright());
          if (!source) return refuse(req.camoufox === "latest" ? `没有适用于 Firefox ${firefox ?? "?"} 的 Camoufox 构建。` : `未找到 Camoufox ${req.camoufox}（或它没有公布校验值）。`);
          targetCamoufoxVersion = source.version;
          const cachedHit = this.store.findCached("camoufox", source.version);
          if (cachedHit && camoufoxExecutable(cachedHit.dir, this.platform) !== null) {
            cached.push({ part: "camoufox", folder: cachedHit.folder, dir: cachedHit.dir, note: cachedHit.installed });
          } else {
            sources.unshift(source);
          }
        }
        if (!targetPlaywright && !wantBundled) {
          const firefox = firefoxVersion(this.playwright());
          if (firefox && targetCamoufoxVersion.split(".")[0] !== firefox.split(".")[0]) {
            const bundledFx = firefoxVersion(bundledPlaywright());
            if (this.playwright().from === "installed" && bundledFx && targetCamoufoxVersion.split(".")[0] === bundledFx.split(".")[0]) {
              wantBundled = true;
            } else {
              return refuse(`Camoufox ${targetCamoufoxVersion} 与当前的 Playwright 不相容：它驱动的是 Firefox ${firefox.split(".")[0]}。`);
            }
          }
        }
      }
      const effectivePw = wantBundled ? bundledPlaywright().version : (targetPlaywright ?? this.playwright().version);
      const effectiveFox = targetCamoufoxVersion ?? this.store.installed("camoufox")?.version ?? "";
      if (playwrightNeedsCamoufoxSupport(effectivePw) && (!effectiveFox || !camoufoxSupportsPlaywright165(effectiveFox))) {
        return refuse(`playwright-core ${effectivePw} 需要${WAITING_FOR_CAMOUFOX_REASON}，暂不能安装。`);
      }
      if (targetPlaywright) {
        const cachedPw = this.store.findCached("playwright", targetPlaywright);
        if (cachedPw && playwrightIn(cachedPw.dir) !== null) {
          cached.push({ part: "playwright", folder: cachedPw.folder, dir: cachedPw.dir, note: cachedPw.installed });
        } else {
          const source = playwrightRelease(await this.fetchJson(PLAYWRIGHT_REGISTRY_URL), targetPlaywright);
          if (!source) return refuse(`未找到 playwright-core ${targetPlaywright}。`);
          sources.push(source);
        }
      }
    } catch (err) {
      return refuse(`无法读取可用的版本：${(err as Error).message}`, 502);
    }
    this.quiet = false;
    this.abandoned = false;
    const started = this.updater.start(sources, { cached, bundled: wantBundled, keepPrevious: true });
    return started.ok ? { ok: true } : refuse("引擎正在更新中。", 409);
  }
}

/** Where the engine lives under the service's own folder. */
export function engineRoot(home: string): string {
  return join(home, "browser", "engine");
}

import { createHash } from "node:crypto";
import { createReadStream, createWriteStream, existsSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, posix, resolve } from "node:path";
import { Readable, Transform } from "node:stream";
import { pipeline } from "node:stream/promises";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { requestInstall } from "./appUpdate.js";

const exec = promisify(execFile);
const REPO = "l0tk3/AgentSwitch";
export const EXPECTED_MAC_BUNDLE_ID = "com.agentswitch.mac";
export const EXPECTED_MAC_TEAM_ID = "R2MPV5FXRL";

/** Verifies `codesign -dv --verbose=2` stderr output matches expected bundle Identifier and TeamIdentifier (#5237 H-6). */
export function verifyMacSignatureInfo(stderr: string, bundleId: string = EXPECTED_MAC_BUNDLE_ID, teamId: string = EXPECTED_MAC_TEAM_ID): boolean {
  let id: string | null = null, team: string | null = null;
  for (const raw of stderr.split(/\r?\n/)) {
    const line = raw.trim();
    if (line.startsWith("Identifier=")) id = line.slice("Identifier=".length).trim();
    else if (line.startsWith("TeamIdentifier=")) team = line.slice("TeamIdentifier=".length).trim();
  }
  return id === bundleId && team === teamId;
}

/** Validates `tar -tvzf` verbose listing: every symlink (`l`) or hardlink (`h`) must resolve within `runtime/` (#5237 H-6). */
export function validateTarLinks(verboseOutput: string): boolean {
  for (const line of verboseOutput.split(/\r?\n/)) {
    if (!line) continue;
    const type = line[0];
    if (type !== "l" && type !== "h") continue;
    const sep = type === "l" ? " -> " : " link to ";
    const idx = line.lastIndexOf(sep);
    if (idx < 0) return false;
    const target = line.slice(idx + sep.length).trim();
    if (!target || target.startsWith("/")) return false;
    // Entry path sits immediately before ` -> ` / ` link to ` after the metadata columns; locate `runtime/` prefix.
    const before = line.slice(0, idx);
    const start = before.indexOf("runtime/");
    if (start < 0) return false;
    const entry = before.slice(start);
    const resolved = type === "l" ? posix.normalize(posix.join(posix.dirname(entry), target)) : posix.normalize(target);
    if (resolved !== "runtime" && !resolved.startsWith("runtime/")) return false;
  }
  return true;
}
export function releaseAsset(platform: string, arch: string): string | null {
  if (platform === "darwin" && arch === "arm64") return "AgentSwitch-mac-arm64.zip";
  if (platform === "linux" && ["arm64", "x64"].includes(arch)) return `agentswitch-runtime-linux-${arch === "arm64" ? "aarch64" : "x86_64"}.tar.gz`;
  return null;
}
export function newerRelease(next: string, current: string): boolean {
  if (![next, current].every((v) => /^\d+\.\d+\.\d+$/.test(v))) return false;
  const a = next.split(".").map(Number), b = current.split(".").map(Number);
  for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i]! > b[i]!;
  return false;
}
function positiveBytes(value: unknown): number | undefined {
  if (typeof value === "number") return Number.isSafeInteger(value) && value > 0 ? value : undefined;
  if (typeof value === "string" && /^\d+$/.test(value.trim())) {
    const n = Number(value.trim());
    return Number.isSafeInteger(n) && n > 0 ? n : undefined;
  }
  return undefined;
}
export type ReleaseProgress = { stage: "downloading" | "verifying"; downloaded: number; total?: number };
type Offer = { version: string; url: string; digest: string; asset: string; size?: number };
type State = { current: string; supported: boolean; reason?: string; phase: string; available?: string; staged?: string; notes?: string; publishedAt?: string; releaseUrl?: string; progress?: ReleaseProgress; error?: string; last?: unknown };

const MAX_RELEASE_NOTES_CHARS = 8_000;
const LEGACY_BOILERPLATE = /^Packages built and tested from this version tag:[\s\S]*?Downloading or publishing this release does not update an existing installation automatically\.\s*/i;

/** Normalizes GitHub Release body into concise, readable changelog markdown (#5920). */
export function summarizeReleaseNotes(raw: unknown): string | undefined {
  if (typeof raw !== "string") return undefined;
  const cleaned = raw
    .replace(/\r\n?/g, "\n")
    .replace(LEGACY_BOILERPLATE, "")
    .replace(/^\*\*Full Changelog\*\*:.*$/gim, "")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
  if (!cleaned) return undefined;
  return cleaned.length > MAX_RELEASE_NOTES_CHARS ? `${cleaned.slice(0, MAX_RELEASE_NOTES_CHARS - 1).trimEnd()}…` : cleaned;
}

/** All network input comes from this repository's release API. Preparing never restarts anything. */
export class ReleaseUpdater {
  private offer: Offer | undefined;
  private state: State;
  /** Counts what changes the state: a look that comes back after a newer one, or after a download began, is dropped
   *  (review #1129: it took `downloading` away, and Settings › Storage then cleared the package being written). */
  private op = 0;
  private readonly dir: string;
  private readonly runtime: string | undefined;
  private readonly asset: string | null;
  /** `machine`: what this node is (its release asset follows); another only in tests, which run on Macs and Linux alike. */
  constructor(private readonly home: string, private readonly current: string, private readonly app?: string,
    machine: { readonly platform: string; readonly arch: string } = process) {
    this.asset = releaseAsset(machine.platform, machine.arch);
    this.dir = join(home, "release-update");
    const root = resolve(dirname(process.execPath), "../..");
    const link = join(dirname(root), "current");
    if (machine.platform === "linux" && existsSync(join(root, "daemon", "package.json")) && existsSync(link) && realpathSync(link) === realpathSync(root)) this.runtime = root;
    const supported = Boolean(this.asset && (app || this.runtime));
    this.state = { current, supported, phase: "idle", ...(!supported ? { reason: "此节点未使用受支持的安装包运行，请先在节点上安装标准 runtime 或 Mac app" } : {}) };
  }
  snapshot(): State {
    let last: unknown;
    try { last = JSON.parse(readFileSync(join(this.dir, "result.json"), "utf8")); } catch { /* no install yet */ }
    return { ...this.state, ...(this.state.progress ? { progress: { ...this.state.progress } } : {}), ...(last ? { last } : {}) };
  }
  async check(): Promise<State> {
    if (["downloading", "installing"].includes(this.state.phase)) return this.snapshot();
    const op = ++this.op;
    const r = await fetch(`https://api.github.com/repos/${REPO}/releases/latest`, { headers: { Accept: "application/vnd.github+json", "User-Agent": "AgentSwitch" }, signal: AbortSignal.timeout(20_000) });
    if (!r.ok) throw new Error(`检查 GitHub 更新失败（HTTP ${r.status}）`);
    const v = await r.json() as { tag_name?: string; draft?: boolean; prerelease?: boolean; body?: string; published_at?: string; assets?: { name: string; browser_download_url: string; digest?: string; size?: number }[] };
    if (op !== this.op) return this.snapshot();
    const version = v.tag_name?.replace(/^v/, "") ?? "";
    if (v.draft || v.prerelease || !/^v\d+\.\d+\.\d+$/.test(v.tag_name ?? "")) throw new Error("发布版本格式无效");
    const file = v.assets?.find((a) => a.name === this.asset);
    // Downloaded and waiting to be installed: still so while the release offered is the same one (review #1100: a
    // look again took `ready` away, and Settings › Storage then took the package it waits with).
    const staged = this.state.phase === "ready" ? this.state.staged : undefined;
    this.offer = undefined;
    if (newerRelease(version, this.current)) {
      if (!file || !/^sha256:[a-f0-9]{64}$/.test(file.digest ?? "") || file.browser_download_url !== `https://github.com/${REPO}/releases/download/v${version}/${this.asset}`) throw new Error("发布缺少本节点的安装包或 SHA-256 校验信息");
      const size = positiveBytes(file.size);
      this.offer = { version, asset: file.name, url: file.browser_download_url, digest: file.digest!.slice(7), ...(size !== undefined ? { size } : {}) };
    }
    const stillReady = staged !== undefined && this.offer?.version === staged;
    const notes = this.offer ? summarizeReleaseNotes(v.body) : undefined;
    const publishedAt = this.offer && typeof v.published_at === "string" && /^\d{4}-\d{2}-\d{2}T/.test(v.published_at) ? v.published_at : undefined;
    const releaseUrl = this.offer ? `https://github.com/${REPO}/releases/tag/v${version}` : undefined;
    this.state = {
      current: this.current,
      supported: this.state.supported,
      ...(this.state.reason ? { reason: this.state.reason } : {}),
      phase: stillReady ? "ready" : "checked",
      ...(this.offer ? { available: version } : {}),
      ...(stillReady ? { staged } : {}),
      ...(notes ? { notes } : {}),
      ...(publishedAt ? { publishedAt } : {}),
      ...(releaseUrl ? { releaseUrl } : {}),
    };
    return this.snapshot();
  }
  prepare(version: string): State {
    if (!this.state.supported || !this.offer || this.offer.version !== version) throw new Error("请先检查并选择本节点可用的新版本");
    if (["downloading", "installing"].includes(this.state.phase)) throw new Error("更新正在进行");
    const offer = this.offer;
    this.op++;
    const { error: _error, progress: _progress, ...rest } = this.state;
    this.state = { ...rest, phase: "downloading", progress: { stage: "downloading", downloaded: 0, ...(offer.size !== undefined ? { total: offer.size } : {}) } };
    void this.download(offer).catch((e: unknown) => {
      const { progress: _p, ...after } = this.state;
      this.state = { ...after, phase: "failed", error: e instanceof Error ? e.message : "下载失败" };
    });
    return this.snapshot();
  }
  private async download(offer: Offer): Promise<void> {
    mkdirSync(this.dir, { recursive: true, mode: 0o700 });
    const archive = join(this.dir, offer.asset), unpack = join(this.dir, "unpack");
    rmSync(unpack, { recursive: true, force: true });
    mkdirSync(unpack, { recursive: true });
    const r = await fetch(offer.url, { signal: AbortSignal.timeout(15 * 60_000) });
    if (!r.ok || !r.body) throw new Error(`下载安装包失败（HTTP ${r.status}）`);
    const encoding = r.headers.get("content-encoding")?.trim().toLowerCase();
    const headerTotal = !encoding || encoding === "identity" ? positiveBytes(r.headers.get("content-length")) : undefined;
    const total = headerTotal ?? offer.size;
    let downloaded = 0;
    const setProgress = (stage: ReleaseProgress["stage"]) => {
      const knownTotal = total !== undefined && downloaded <= total ? total : undefined;
      const reportedTotal = stage === "verifying" ? (knownTotal ?? (downloaded > 0 ? downloaded : undefined)) : knownTotal;
      this.state = { ...this.state, progress: { stage, downloaded, ...(reportedTotal !== undefined ? { total: reportedTotal } : {}) } };
    };
    setProgress("downloading");
    const meter = new Transform({
      transform(chunk: Buffer | Uint8Array | string, _encoding, callback) {
        downloaded += typeof chunk === "string" ? Buffer.byteLength(chunk) : chunk.byteLength;
        setProgress("downloading");
        callback(null, chunk);
      },
    });
    await pipeline(Readable.fromWeb(r.body as never), meter, createWriteStream(archive, { mode: 0o600 }));
    setProgress("verifying");
    const hash = createHash("sha256");
    for await (const chunk of createReadStream(archive)) hash.update(chunk);
    if (hash.digest("hex") !== offer.digest) throw new Error("安装包 SHA-256 校验失败，未安装");
    if (this.app) {
      const zipEntries = (await exec("/usr/bin/zipinfo", ["-1", archive], { maxBuffer: 32 * 1024 * 1024 })).stdout.split("\n").filter(Boolean);
      if (!zipEntries.length || zipEntries.some((p) => p.startsWith("/") || p.split("/").includes(".."))) throw new Error("Mac 安装包目录无效");
      await exec("/usr/bin/ditto", ["-x", "-k", archive, unpack]);
      const app = join(unpack, "AgentSwitch.app");
      const bundleId = (await exec("/usr/bin/defaults", ["read", join(app, "Contents", "Info"), "CFBundleIdentifier"])).stdout.trim();
      if (bundleId !== EXPECTED_MAC_BUNDLE_ID) throw new Error("Mac 安装包 Bundle ID 不匹配");
      const version = (await exec("/usr/bin/defaults", ["read", join(app, "Contents", "Info"), "CFBundleShortVersionString"])).stdout.trim();
      if (version !== offer.version) throw new Error("Mac 安装包版本不匹配");
      await exec("/usr/bin/codesign", ["--verify", "--deep", "--strict", app]);
      const sig = await exec("/usr/bin/codesign", ["-dv", "--verbose=2", app]);
      if (!verifyMacSignatureInfo(sig.stderr, EXPECTED_MAC_BUNDLE_ID, EXPECTED_MAC_TEAM_ID)) throw new Error("Mac 安装包签名身份不匹配");
    } else {
      const entries = (await exec("tar", ["-tzf", archive], { maxBuffer: 32 * 1024 * 1024 })).stdout.split("\n").filter(Boolean);
      if (!entries.length || entries.some((p) => p.startsWith("/") || p.split("/").includes("..") || !p.startsWith("runtime/"))) throw new Error("安装包目录无效");
      const verbose = (await exec("tar", ["-tvzf", archive], { maxBuffer: 32 * 1024 * 1024 })).stdout;
      if (!validateTarLinks(verbose)) throw new Error("安装包包含越界链接");
      await exec("tar", ["-xzf", archive, "-C", unpack], { maxBuffer: 1024 * 1024 });
      const pkg = JSON.parse(readFileSync(join(unpack, "runtime", "daemon", "package.json"), "utf8")) as { version?: string };
      if (pkg.version !== offer.version || !existsSync(join(unpack, "runtime", "node", "bin", "node"))) throw new Error("Linux 安装包版本或内容无效");
    }
    const { progress: _p, error: _e, ...rest } = this.state;
    this.state = { ...rest, phase: "ready", staged: offer.version };
  }
  async install(version: string): Promise<State> {
    if (this.state.phase !== "ready" || this.state.staged !== version) throw new Error("该版本尚未下载并校验完成");
    this.op++;
    this.state = { ...this.state, phase: "installing" };
    try {
    if (this.app) {
      const next = join(dirname(this.app), "next");
      mkdirSync(next, { recursive: true, mode: 0o700 });
      if (existsSync(join(next, "AgentSwitch.app"))) throw new Error("节点已有待安装的本地构建，请先处理它再安装 Release");
      const partial = join(next, "AgentSwitch.release.partial");
      rmSync(partial, { recursive: true, force: true });
      await exec("/usr/bin/ditto", [join(this.dir, "unpack", "AgentSwitch.app"), partial]);
      renameSync(partial, join(next, "AgentSwitch.app"));
      requestInstall(this.home, "confirmed remote release update", Date.now());
    } else {
      if (!this.runtime) throw new Error("不支持此安装方式");
      await exec("systemctl", ["--user", "is-active", "agentswitch.service"]);
      const destination = join(dirname(this.runtime), `release-${version}-${Date.now()}`);
      // Copy beside current: the downloaded data directory may be on a different filesystem.
      await exec("cp", ["-a", join(this.dir, "unpack", "runtime"), destination]);
      const script = join(this.dir, "install.mjs");
      writeFileSync(script, LINUX_INSTALL_HELPER, { mode: 0o600 });
      await exec("systemd-run", ["--user", "--collect", `--unit=agentswitch-update-${Date.now()}`, process.execPath, script,
        JSON.stringify({ current: join(dirname(this.runtime), "current"), previous: this.runtime, next: destination, version, port: Number(process.env.AGENTSWITCH_PORT ?? 4711), result: join(this.dir, "result.json") })]);
    }
    return this.snapshot();
    } catch (error) {
      this.state = { ...this.state, phase: "ready" };
      throw error;
    }
  }
}

// Runs outside agentswitch.service so its restart cannot kill the rollback watchdog.
export const LINUX_INSTALL_HELPER = `
import { symlinkSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
const o = JSON.parse(process.argv[2]);
const pause = ms => new Promise(r => setTimeout(r, ms));
const swap = path => { rmSync(o.current + '.update', {force:true}); symlinkSync(path, o.current + '.update'); renameSync(o.current + '.update', o.current); };
const restart = () => execFileSync('systemctl', ['--user','restart','agentswitch.service'], {timeout:60000});
const result = value => writeFileSync(o.result, JSON.stringify({...value, version:o.version, at:Date.now()}), {mode:0o600});
await pause(o.delay ?? 2000);
try {
  swap(o.next); restart();
  let healthy = false;
  for (let i=0;i<(o.attempts ?? 90);i++) {
    try { const r=await fetch('http://127.0.0.1:'+o.port+'/healthz',{signal:AbortSignal.timeout(1500)}); const v=await r.json(); if(v.ok && v.version===o.version) {healthy=true;break;} } catch {}
    await pause(o.interval ?? 1000);
  }
  if(!healthy) throw new Error('new version did not become healthy');
  result({ok:true,reverted:false});
} catch(e) {
  try { swap(o.previous); restart(); result({ok:false,reverted:true,error:String(e)}); }
  catch(back) { result({ok:false,reverted:false,error:String(e)+'; rollback: '+String(back)}); }
}
`;

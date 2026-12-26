import { createHash } from "node:crypto";
import { mkdtempSync, rmSync, existsSync, mkdirSync, writeFileSync, symlinkSync, realpathSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { ReleaseUpdater, releaseAsset, newerRelease, summarizeReleaseNotes, LINUX_INSTALL_HELPER } from "../src/files/releaseUpdate.js";

afterEach(() => vi.unstubAllGlobals());
describe("explicit node release updates", () => {
  it.each([true, false])("watchdog switches only to a healthy version, or rolls back (healthy=%s)", async (healthy) => {
    const root = mkdtempSync(join(tmpdir(), "as-update-watchdog-"));
    const server = createServer((_req, res) => res.end(JSON.stringify({ ok: true, version: healthy ? "0.3.0" : "0.2.0" })));
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    try {
      const previous = join(root, "old"), next = join(root, "new"), current = join(root, "current"), bin = join(root, "bin"), result = join(root, "result.json");
      for (const dir of [previous, next, bin]) mkdirSync(dir);
      symlinkSync(previous, current);
      writeFileSync(join(bin, "systemctl"), "#!/bin/sh\nexit 0\n", { mode: 0o700 });
      const script = join(root, "install.mjs");
      writeFileSync(script, LINUX_INSTALL_HELPER);
      const port = (server.address() as import("node:net").AddressInfo).port;
      await promisify(execFile)(process.execPath, [script, JSON.stringify({ current, previous, next, result, version: "0.3.0", port, attempts: 1, delay: 0, interval: 1 })],
        { env: { ...process.env, PATH: `${bin}:/usr/bin:/bin` }, timeout: 10_000 });
      expect(realpathSync(current)).toBe(realpathSync(healthy ? next : previous));
      expect(JSON.parse(readFileSync(result, "utf8"))).toMatchObject({ ok: healthy, reverted: !healthy });
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(root, { recursive: true, force: true });
    }
  });
  it("chooses the platform package and compares versions numerically", () => {
    expect(releaseAsset("linux", "arm64")).toBe("agentswitch-runtime-linux-aarch64.tar.gz");
    expect(releaseAsset("linux", "x64")).toBe("agentswitch-runtime-linux-x86_64.tar.gz");
    expect(releaseAsset("darwin", "arm64")).toBe("AgentSwitch-mac-arm64.zip");
    expect(releaseAsset("win32", "x64")).toBeNull();
    expect(newerRelease("0.10.0", "0.2.0")).toBe(true);
    expect(newerRelease("0.2.0", "0.2.0")).toBe(false);
    expect(newerRelease("0.2.0-beta", "0.1.0")).toBe(false);
  });
  it("checking does not download; bad checksums never reach installation", async () => {
    const home = mkdtempSync(join(tmpdir(), "as-release-"));
    try {
      const asset = releaseAsset(process.platform, process.arch)!;
      const fetcher = vi.fn().mockResolvedValueOnce(new Response(JSON.stringify({ tag_name: "v0.2.0", draft: false, prerelease: false,
        assets: [{ name: asset, browser_download_url: `https://github.com/l0tk3/AgentSwitch/releases/download/v0.2.0/${asset}`, digest: `sha256:${"0".repeat(64)}` }] })))
        .mockResolvedValueOnce(new Response("corrupt package"));
      vi.stubGlobal("fetch", fetcher);
      const updater = new ReleaseUpdater(home, "0.1.0", join(home, "AgentSwitch.app"));
      expect((await updater.check()).available).toBe("0.2.0");
      expect(fetcher).toHaveBeenCalledTimes(1);
      expect(existsSync(join(home, "release-update"))).toBe(false);
      await expect(updater.install("0.2.0")).rejects.toThrow("尚未下载");
      expect(() => updater.prepare("0.3.0")).toThrow("先检查");
      updater.prepare("0.2.0");
      await vi.waitFor(() => expect(updater.snapshot().phase).toBe("failed"));
      expect(updater.snapshot().error).toContain("SHA-256");
      expect(updater.snapshot().progress).toBeUndefined();
      expect(existsSync(join(home, "update-request.json"))).toBe(false);
      await expect(updater.install("0.2.0")).rejects.toThrow("尚未下载");
    } finally { rmSync(home, { recursive: true, force: true }); }
  });

  it("reports streaming download progress from Content-Length and clears it on ready (#5406)", async () => {
    const home = mkdtempSync(join(tmpdir(), "as-release-progress-"));
    try {
      // Build a minimal valid Linux runtime tarball so download reaches verifying + ready cleanly on both macOS and Linux.
      const src = join(home, "src");
      mkdirSync(join(src, "runtime", "daemon"), { recursive: true });
      mkdirSync(join(src, "runtime", "node", "bin"), { recursive: true });
      writeFileSync(join(src, "runtime", "daemon", "package.json"), JSON.stringify({ version: "0.2.0" }));
      writeFileSync(join(src, "runtime", "node", "bin", "node"), "#!/bin/sh\nexit 0\n", { mode: 0o700 });
      const tarPath = join(home, "pkg.tar.gz");
      await promisify(execFile)("tar", ["-czf", tarPath, "-C", src, "runtime"]);
      const bytes = readFileSync(tarPath);
      const digest = createHash("sha256").update(bytes).digest("hex");
      const asset = "agentswitch-runtime-linux-x86_64.tar.gz";
      const split = Math.floor(bytes.length / 2);

      let releaseSecondChunk!: () => void;
      const waitSecondChunk = new Promise<void>((resolve) => { releaseSecondChunk = resolve; });
      const stream = new ReadableStream<Uint8Array>({
        async start(controller) {
          controller.enqueue(new Uint8Array(bytes.subarray(0, split)));
          await waitSecondChunk;
          controller.enqueue(new Uint8Array(bytes.subarray(split)));
          controller.close();
        },
      });
      const fetcher = vi.fn()
        .mockResolvedValueOnce(new Response(JSON.stringify({
          tag_name: "v0.2.0",
          draft: false,
          prerelease: false,
          assets: [{ name: asset, browser_download_url: `https://github.com/l0tk3/AgentSwitch/releases/download/v0.2.0/${asset}`, digest: `sha256:${digest}`, size: bytes.length }],
        })))
        .mockResolvedValueOnce(new Response(stream, { headers: { "Content-Length": String(bytes.length) } }));
      vi.stubGlobal("fetch", fetcher);

      const updater = new ReleaseUpdater(home, "0.1.0", undefined, { platform: "linux", arch: "x64" });
      // Force supported=true without needing a real Linux current symlink in tests.
      (updater as unknown as { state: { supported: boolean } }).state.supported = true;
      await updater.check();

      const started = updater.prepare("0.2.0");
      expect(started.phase).toBe("downloading");
      expect(started.progress).toEqual({ stage: "downloading", downloaded: 0, total: bytes.length });
      // Mutating a snapshot copy must not mutate internal progress state.
      started.progress!.downloaded = 999999;
      expect(updater.snapshot().progress?.downloaded).toBeLessThan(999999);

      await vi.waitFor(() => expect(updater.snapshot().progress).toEqual({ stage: "downloading", downloaded: split, total: bytes.length }));
      releaseSecondChunk();
      await vi.waitFor(() => expect(updater.snapshot().phase).toBe("ready"));
      expect(updater.snapshot().staged).toBe("0.2.0");
      expect(updater.snapshot().progress).toBeUndefined();
    } finally { rmSync(home, { recursive: true, force: true }); }
  });

  it("exposes concise changelog notes, publishedAt, and pinned releaseUrl when a newer release is found (#5920)", async () => {
    expect(summarizeReleaseNotes("Packages built and tested from this version tag:\n- macOS\n\nDownloading or publishing this release does not update an existing installation automatically.\n\n- Added subagent viewer\n- Fixed profile sync\n\n**Full Changelog**: https://github.com/l0tk3/AgentSwitch/compare/v1.5.54...v1.6.0\n")).toBe("- Added subagent viewer\n- Fixed profile sync");
    expect(summarizeReleaseNotes("   \n\n ")).toBeUndefined();
    expect(summarizeReleaseNotes("a".repeat(9000))!.length).toBe(8000);

    const home = mkdtempSync(join(tmpdir(), "as-release-notes-"));
    try {
      const asset = releaseAsset(process.platform, process.arch)!;
      const fetcher = vi.fn().mockResolvedValueOnce(new Response(JSON.stringify({
        tag_name: "v1.6.0",
        draft: false,
        prerelease: false,
        published_at: "2026-12-26T08:00:00Z",
        body: "- Subagent live view & drill-down for all 5 agents\n- Setup wizard progress bars & one-click Antigravity/Grok install\n",
        assets: [{ name: asset, browser_download_url: `https://github.com/l0tk3/AgentSwitch/releases/download/v1.6.0/${asset}`, digest: `sha256:${"a".repeat(64)}` }],
      }))).mockResolvedValueOnce(new Response(JSON.stringify({
        tag_name: "v1.6.0",
        draft: false,
        prerelease: false,
        published_at: "2026-12-26T08:00:00Z",
        body: "- Should not appear when already up to date",
        assets: [{ name: asset, browser_download_url: `https://github.com/l0tk3/AgentSwitch/releases/download/v1.6.0/${asset}`, digest: `sha256:${"a".repeat(64)}` }],
      })));
      vi.stubGlobal("fetch", fetcher);

      const updater = new ReleaseUpdater(home, "1.5.54", join(home, "AgentSwitch.app"));
      const checked = await updater.check();
      expect(checked.available).toBe("1.6.0");
      expect(checked.notes).toBe("- Subagent live view & drill-down for all 5 agents\n- Setup wizard progress bars & one-click Antigravity/Grok install");
      expect(checked.publishedAt).toBe("2026-12-26T08:00:00Z");
      expect(checked.releaseUrl).toBe("https://github.com/l0tk3/AgentSwitch/releases/tag/v1.6.0");

      const currentUpdater = new ReleaseUpdater(home, "1.6.0", join(home, "AgentSwitch.app"));
      const upToDate = await currentUpdater.check();
      expect(upToDate.available).toBeUndefined();
      expect(upToDate.notes).toBeUndefined();
      expect(upToDate.releaseUrl).toBeUndefined();
    } finally { rmSync(home, { recursive: true, force: true }); }
  });

  it("falls back to GitHub asset size without Content-Length and drops misleading smaller totals (#5406)", async () => {
    const home = mkdtempSync(join(tmpdir(), "as-release-fallback-"));
    try {
      const asset = releaseAsset(process.platform, process.arch)!;
      let releaseSecond!: () => void;
      let releaseClose!: () => void;
      const waitSecond = new Promise<void>((resolve) => { releaseSecond = resolve; });
      const waitClose = new Promise<void>((resolve) => { releaseClose = resolve; });
      const stream = new ReadableStream<Uint8Array>({
        async start(controller) {
          controller.enqueue(new Uint8Array(64));
          await waitSecond;
          controller.enqueue(new Uint8Array(64));
          await waitClose;
          controller.close();
        },
      });
      const fetcher = vi.fn()
        .mockResolvedValueOnce(new Response(JSON.stringify({
          tag_name: "v0.2.0",
          draft: false,
          prerelease: false,
          assets: [{ name: asset, browser_download_url: `https://github.com/l0tk3/AgentSwitch/releases/download/v0.2.0/${asset}`, digest: `sha256:${"0".repeat(64)}`, size: 100 }],
        })))
        // Omit Content-Length (fallback to asset size=100), then stream 128 bytes (>100) so total is dropped instead of >100%.
        .mockResolvedValueOnce(new Response(stream, { headers: { "Content-Encoding": "gzip", "Content-Length": "50" } }));
      vi.stubGlobal("fetch", fetcher);

      const updater = new ReleaseUpdater(home, "0.1.0", join(home, "AgentSwitch.app"));
      await updater.check();
      updater.prepare("0.2.0");
      await vi.waitFor(() => expect(updater.snapshot().progress).toEqual({ stage: "downloading", downloaded: 64, total: 100 }));
      releaseSecond();
      await vi.waitFor(() => expect(updater.snapshot().progress).toEqual({ stage: "downloading", downloaded: 128 }));
      releaseClose();
      await vi.waitFor(() => expect(updater.snapshot().phase).toBe("failed"));
      expect(updater.snapshot().progress).toBeUndefined();
    } finally { rmSync(home, { recursive: true, force: true }); }
  });
});

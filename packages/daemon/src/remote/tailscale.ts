/** Tailscale addresses for the pairing payload (app-v0 §2 配对: `tailnet`): `tailscale ip -4` plus the MagicDNS name
 *  from `tailscale status --json`. Not installed, not running or not logged in → []. The command runner is injectable. */

import { execFile } from "node:child_process";
import { existsSync } from "node:fs";
import { isIPv4 } from "node:net";
import { which } from "../util/which.js";

/** The CLI inside the Mac App Store / standalone app, when `tailscale` is not on PATH. */
export const TAILSCALE_APP_BIN = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";
/** One CLI call; the daemon never waits longer than this for an address list. */
const TAILSCALE_TIMEOUT_MS = 3_000;
const MAX_OUTPUT_BYTES = 1024 * 1024;

/** Runs the CLI with args and resolves stdout; rejects on a non-zero exit, a timeout or a missing binary. */
export type CommandRunner = (bin: string, args: readonly string[]) => Promise<string>;

export const execRunner: CommandRunner = (bin, args) => new Promise((resolve, reject) => {
  // Started from Finder there is no TERM, and the app bundle's binary then opens the GUI instead of acting as the CLI.
  execFile(bin, [...args], { timeout: TAILSCALE_TIMEOUT_MS, maxBuffer: MAX_OUTPUT_BYTES, env: { ...process.env, TAILSCALE_BE_CLI: "1" } },
    (err, stdout) => (err ? reject(err) : resolve(String(stdout))));
});

/** The tailscale CLI: `tailscale` on PATH, else the app bundle's binary when it exists, else null. */
export function tailscaleBin(env: NodeJS.ProcessEnv = process.env, appBin: string = TAILSCALE_APP_BIN, exists: (path: string) => boolean = existsSync): string | null {
  return which("tailscale", env.PATH) ?? (exists(appBin) ? appBin : null);
}

/** `Self.DNSName` without its trailing dot, only while the backend is running (logged in). */
export function parseStatus(json: string): { readonly running: boolean; readonly dnsName: string | null } {
  try {
    const status = JSON.parse(json) as { BackendState?: unknown; Self?: { DNSName?: unknown } };
    const running = status.BackendState === "Running";
    const name = typeof status.Self?.DNSName === "string" ? status.Self.DNSName.replace(/\.$/, "") : "";
    return { running, dnsName: running && name ? name : null };
  } catch {
    return { running: false, dnsName: null };
  }
}

/** IPv4 lines of `tailscale ip -4`. */
export function parseIps(stdout: string): string[] {
  return stdout.split(/\s+/).map((s) => s.trim()).filter((s) => isIPv4(s));
}

/** Tailnet IPv4 addresses then the MagicDNS name; [] when there is no CLI or the node is not logged in. */
export async function tailnetAddresses(bin: string | null = tailscaleBin(), run: CommandRunner = execRunner): Promise<string[]> {
  if (!bin) return [];
  const status = await run(bin, ["status", "--json"]).then(parseStatus, () => ({ running: false, dnsName: null }));
  if (!status.running) return [];
  const ips = await run(bin, ["ip", "-4"]).then(parseIps, () => [] as string[]);
  return [...new Set([...ips, ...(status.dnsName ? [status.dnsName] : [])])];
}

/** How the tailnet reaches a peer (docs/mesh-v0.md §5.2 慢网络): `direct` (a path of its own, `CurAddr`), or `relay`
 *  through one of Tailscale's DERP servers (named, `hkg`); unknown while the peer is idle (no traffic, no path yet). */
export type TailnetPath = { readonly via: "direct" | "relay"; readonly relay?: string };

/** Each peer's path, by its tailnet addresses and MagicDNS name. */
export function parsePeerPaths(json: string): Map<string, TailnetPath> {
  const out = new Map<string, TailnetPath>();
  try {
    const status = JSON.parse(json) as { Peer?: Record<string, { TailscaleIPs?: unknown; DNSName?: unknown; CurAddr?: unknown; Relay?: unknown; Active?: unknown }> };
    for (const p of Object.values(status.Peer ?? {})) {
      const direct = typeof p.CurAddr === "string" && p.CurAddr !== "";
      const relay = typeof p.Relay === "string" && p.Relay ? p.Relay : undefined;
      if (!direct && p.Active !== true) continue;
      const path: TailnetPath = direct ? { via: "direct" } : { via: "relay", ...(relay ? { relay } : {}) };
      const names = [...(Array.isArray(p.TailscaleIPs) ? p.TailscaleIPs : []), ...(typeof p.DNSName === "string" ? [p.DNSName.replace(/\.$/, "")] : [])];
      for (const n of names) if (typeof n === "string" && n) out.set(n.toLowerCase(), path);
    }
  } catch { /* not the CLI's JSON */ }
  return out;
}

/** The paths of the tailnet's peers, asked of the CLI at most once in `ttlMs`; empty without one. */
export function tailnetPaths(bin: string | null = tailscaleBin(), run: CommandRunner = execRunner, ttlMs = 30_000, now: () => number = Date.now): () => Promise<Map<string, TailnetPath>> {
  let kept: { at: number; value: Promise<Map<string, TailnetPath>> } | null = null;
  return () => {
    if (!bin) return Promise.resolve(new Map());
    if (kept && now() - kept.at < ttlMs) return kept.value;
    kept = { at: now(), value: run(bin, ["status", "--json"]).then(parsePeerPaths, () => new Map<string, TailnetPath>()) };
    return kept.value;
  };
}

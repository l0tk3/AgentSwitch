/** Final-dialer SSRF protection for Edge network capabilities (§2.3, #6635, A2, A4).
 *
 *  Enforces:
 *  - Structured origin + relative path only; rejects ambiguous IP spellings, userinfo, and path traversal (`..`/`%2e`).
 *  - Full A/AAAA DNS lookup on the execution network; ANY forbidden address rejects the whole request.
 *  - Blocks loopback, all active local interface IPs, unspecified, multicast, link-local, cloud metadata,
 *    IPv6 transition/reserved blocks (NAT64, 6to4, Teredo, IPv4-translated, Discard, Benchmark/Doc),
 *    and dynamically collected AgentSwitch control ports.
 *  - Pinned-IP dialing with pre-write peer address/port verification AND synchronous `tls.checkServerIdentity`
 *    (for BOTH DNS names and IP literals) + `tls_sha256` identity pinning BEFORE deferred credential unseal.
 *  - Forces `Accept-Encoding: identity`, NO automatic redirects (same-origin or cross-origin), NO transparent proxy,
 *    and NO cross-target connection reuse.
 */

import { createHash } from "node:crypto";
import { lookup as dnsLookup } from "node:dns/promises";
import http from "node:http";
import https from "node:https";
import net from "node:net";
import { networkInterfaces } from "node:os";
import tls from "node:tls";
import { EdgeError } from "./types.js";

export type ResolvedAddress = { readonly address: string; readonly family: 4 | 6 };
export type LookupAllFn = (hostname: string) => Promise<readonly ResolvedAddress[]>;

export type ParsedTarget = {
  readonly scheme: "http" | "https";
  readonly hostname: string;
  readonly port: number;
  readonly origin: string;
  readonly relativePath: string;
};

export type SsrfPolicyOptions = {
  /** Dynamically collected local/peer AgentSwitch control ports (always blocked). */
  readonly forbiddenPorts?: () => readonly number[];
  /** Explicit opt-in ONLY when the user explicitly approved a private/LAN destination (A4; default false). */
  readonly allowApprovedPrivate?: boolean;
  /** Allow plain `http://` (only for explicit single-shot no-credential diagnostics). */
  readonly allowHttp?: boolean;
  /** Injectable DNS resolver for deterministic testing. */
  readonly lookupAll?: LookupAllFn;
  /** Injectable local active interface IPs (default: `os.networkInterfaces()`). */
  readonly localInterfaceIps?: () => ReadonlySet<string>;
  /** Tests only: explicitly allow loopback when testing against a local mock target bound to a specific non-control IP/port. */
  readonly testAllowLoopbackHosts?: ReadonlySet<string>;
};

const AMBIGUOUS_NUMERIC_HOST = /^(?:0x[0-9a-f]+|0[0-7]+|\d+)$/i;

/** Detect ambiguous IPv4 spellings like `0177.0.0.1`, `0x7f.0.0.1`, `127.1`, `2130706433`. */
export function hasAmbiguousIpSpelling(rawHost: string): boolean {
  const h = rawHost.trim().toLowerCase();
  if (!h) return true;
  if (h.startsWith("[") && h.endsWith("]")) return false;
  if (AMBIGUOUS_NUMERIC_HOST.test(h)) return true;
  const parts = h.split(".");
  if (parts.length >= 2 && parts.length <= 4 && parts.every((p) => /^(?:0x[0-9a-f]+|\d+)$/i.test(p))) {
    if (parts.length !== 4) return true;
    if (parts.some((p) => /^0x/i.test(p) || (p.length > 1 && p.startsWith("0")))) return true;
  }
  return false;
}

/** Reject path traversal segments (`.`, `..`, `%2e`, `%5c`, backslashes) in URL path portion (A4). */
export function assertSafeRelativePath(relativePath: string): string {
  const rel = relativePath || "/";
  if (!rel.startsWith("/") || rel.startsWith("//") || /[\r\n\0\\]/.test(rel) || /^[a-z][a-z0-9+.-]*:\/\//i.test(rel)) {
    throw new EdgeError(400, "edge_ssrf_blocked", "path must be a relative path starting with single /");
  }
  const qIdx = rel.indexOf("?");
  const hashIdx = rel.indexOf("#");
  if (hashIdx >= 0) {
    throw new EdgeError(400, "edge_ssrf_blocked", "fragment is not allowed in relative path");
  }
  const pathname = qIdx >= 0 ? rel.slice(0, qIdx) : rel;
  if (/%2e|%5c|%00/i.test(pathname)) {
    throw new EdgeError(400, "edge_ssrf_blocked", "encoded traversal or null bytes in path are forbidden");
  }
  const segments = pathname.split("/");
  for (const seg of segments) {
    if (seg === "." || seg === "..") {
      throw new EdgeError(400, "edge_ssrf_blocked", "dot-segment traversal in path is forbidden");
    }
    let decoded: string;
    try { decoded = decodeURIComponent(seg); } catch {
      throw new EdgeError(400, "edge_ssrf_blocked", "malformed percent encoding in path");
    }
    if (decoded === "." || decoded === ".." || decoded.includes("/") || decoded.includes("\\")) {
      throw new EdgeError(400, "edge_ssrf_blocked", "decoded path traversal is forbidden");
    }
  }
  return rel;
}

/** Expand IPv4-mapped IPv6 (`::ffff:127.0.0.1` or `::ffff:7f00:1`) to its normalized IPv4 string, or 8-group IPv6. */
export function normalizeIp(raw: string): { readonly ip: string; readonly family: 4 | 6 } | null {
  const trimmed = raw.trim().replace(/^\[|\]$/g, "").replace(/%.*$/, "").toLowerCase();
  const ver = net.isIP(trimmed);
  if (ver === 4) return { ip: trimmed, family: 4 };
  if (ver !== 6) return null;

  const v4Dotted = /^::ffff:(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})$/.exec(trimmed);
  if (v4Dotted && net.isIPv4(v4Dotted[1]!)) return { ip: v4Dotted[1]!, family: 4 };

  const groups = expandIpv6(trimmed);
  if (!groups) return null;
  if (groups[0] === 0 && groups[1] === 0 && groups[2] === 0 && groups[3] === 0 && groups[4] === 0 && groups[5] === 0xffff) {
    const a = (groups[6]! >> 8) & 0xff;
    const b = groups[6]! & 0xff;
    const c = (groups[7]! >> 8) & 0xff;
    const d = groups[7]! & 0xff;
    return { ip: `${a}.${b}.${c}.${d}`, family: 4 };
  }
  return { ip: groups.map((g) => g.toString(16).padStart(4, "0")).join(":"), family: 6 };
}

function expandIpv6(addr: string): number[] | null {
  let work = addr;
  const lastColon = work.lastIndexOf(":");
  if (lastColon >= 0 && work.slice(lastColon + 1).includes(".")) {
    const v4 = work.slice(lastColon + 1);
    if (!net.isIPv4(v4)) return null;
    const o = v4.split(".").map(Number);
    work = `${work.slice(0, lastColon)}:${((o[0]! << 8) | o[1]!).toString(16)}:${((o[2]! << 8) | o[3]!).toString(16)}`;
  }
  const halves = work.split("::");
  if (halves.length > 2) return null;
  const left = halves[0] ? halves[0].split(":").map((x) => parseInt(x, 16)) : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(":").map((x) => parseInt(x, 16)) : [];
  if (left.some((n) => Number.isNaN(n) || n < 0 || n > 0xffff) || right.some((n) => Number.isNaN(n) || n < 0 || n > 0xffff)) return null;
  if (halves.length === 1) return left.length === 8 ? left : null;
  const missing = 8 - (left.length + right.length);
  if (missing < 1) return null;
  return [...left, ...Array<number>(missing).fill(0), ...right];
}

function ipv4ToInt(ip: string): number {
  const [a, b, c, d] = ip.split(".").map(Number);
  return (((a! << 24) >>> 0) | (b! << 16) | (c! << 8) | d!) >>> 0;
}

function inCidr4(ipInt: number, base: string, bits: number): boolean {
  const mask = bits === 0 ? 0 : (~0 << (32 - bits)) >>> 0;
  return (ipInt & mask) === (ipv4ToInt(base) & mask);
}

export function collectLocalInterfaceIps(): Set<string> {
  const set = new Set<string>();
  const ifaces = networkInterfaces();
  for (const entries of Object.values(ifaces)) {
    for (const entry of entries ?? []) {
      const norm = normalizeIp(entry.address);
      if (norm) set.add(norm.ip);
    }
  }
  return set;
}

export type IpClassification = "forbidden" | "private_lan" | "public";

/** Classify a normalized IP against SSRF safety rules (§2.3, A4). */
export function classifyIp(rawIp: string, localIps: ReadonlySet<string>): IpClassification {
  const norm = normalizeIp(rawIp);
  if (!norm) return "forbidden";
  if (localIps.has(norm.ip)) return "forbidden";

  if (norm.family === 4) {
    const n = ipv4ToInt(norm.ip);
    if (
      inCidr4(n, "0.0.0.0", 8) ||
      inCidr4(n, "127.0.0.0", 8) ||
      inCidr4(n, "169.254.0.0", 16) ||
      norm.ip === "100.100.100.200" ||
      inCidr4(n, "192.0.0.0", 24) ||
      inCidr4(n, "192.0.2.0", 24) ||
      inCidr4(n, "198.18.0.0", 15) ||
      inCidr4(n, "198.51.100.0", 24) ||
      inCidr4(n, "203.0.113.0", 24) ||
      inCidr4(n, "224.0.0.0", 4) ||
      inCidr4(n, "240.0.0.0", 4)
    ) {
      return "forbidden";
    }
    if (
      inCidr4(n, "10.0.0.0", 8) ||
      inCidr4(n, "172.16.0.0", 12) ||
      inCidr4(n, "192.168.0.0", 16) ||
      inCidr4(n, "100.64.0.0", 10)
    ) {
      return "private_lan";
    }
    return "public";
  }

  const g = norm.ip.split(":").map((x) => parseInt(x, 16));
  const isAllZero = g.every((x) => x === 0);
  const isLoopback = g.slice(0, 7).every((x) => x === 0) && g[7] === 1;
  const isMulticast = (g[0]! & 0xff00) === 0xff00;
  const isLinkLocal = (g[0]! & 0xffc0) === 0xfe80;
  const isSiteLocalDeprecated = (g[0]! & 0xffc0) === 0xfec0;
  const isAwsImds6 = g[0] === 0xfd00 && g[1] === 0x0ec2 && g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0 && g[6] === 0 && g[7] === 0x0254;
  const isNat64 = g[0] === 0x0064 && g[1] === 0xff9b && ((g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0) || g[2] === 0x0001);
  const is6to4 = g[0] === 0x2002;
  const isTeredo = g[0] === 0x2001 && g[1] === 0x0000;
  const isIpv4Translated = g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0xffff && g[5] === 0;
  const isIpv4Compat = g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0;
  const isDiscard = g[0] === 0x0100 && g[1] === 0 && g[2] === 0 && g[3] === 0;
  const isDoc6 = g[0] === 0x2001 && g[1] === 0x0db8;

  if (
    isAllZero || isLoopback || isMulticast || isLinkLocal || isSiteLocalDeprecated || isAwsImds6 ||
    isNat64 || is6to4 || isTeredo || isIpv4Translated || isIpv4Compat || isDiscard || isDoc6
  ) {
    return "forbidden";
  }
  if ((g[0]! & 0xfe00) === 0xfc00) return "private_lan";
  return "public";
}

export type ParsedHostPortTarget = {
  readonly hostname: string;
  readonly port: number;
  readonly canonical: string;
  readonly isIp: boolean;
  readonly family: 4 | 6 | null;
};

const STRICT_PORT_RE = /^[1-9]\d{0,4}$/;
const DNS_LABEL_RE = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const NUMERIC_OR_HEX_LABEL_RE = /^(?:\d+|0x[0-9a-f]+)$/i;
const HOST_PORT_FORBIDDEN_CHARS_RE = /[\s\p{Cc}/?#@\\]/u;

/** Parse and strictly validate a canonical `host:port` or `[ipv6]:port` target for L4 primitives (#7846).
 *  Rejects schemes, paths, queries, fragments, userinfo, whitespace/control chars, zone IDs,
 *  ambiguous IPv4 spellings, IPv4-mapped IPv6, and invalid/leading-zero ports. */
export function parseHostPortTarget(raw: string): ParsedHostPortTarget {
  if (typeof raw !== "string" || !raw || raw.length > 265) {
    throw new EdgeError(400, "edge_ssrf_blocked", "invalid host:port target");
  }
  if (HOST_PORT_FORBIDDEN_CHARS_RE.test(raw) || raw.includes("://")) {
    throw new EdgeError(400, "edge_ssrf_blocked", "host:port target must not include scheme, path, userinfo, or whitespace");
  }

  let hostRaw: string;
  let portStr: string;
  let bracketed = false;

  if (raw.startsWith("[")) {
    bracketed = true;
    const closeIdx = raw.indexOf("]");
    if (closeIdx <= 1 || raw[closeIdx + 1] !== ":") {
      throw new EdgeError(400, "edge_ssrf_blocked", "bracketed IPv6 target must be [ipv6]:port");
    }
    hostRaw = raw.slice(1, closeIdx);
    portStr = raw.slice(closeIdx + 2);
    if (hostRaw.includes("%") || hostRaw.includes("[") || hostRaw.includes("]")) {
      throw new EdgeError(400, "edge_ssrf_blocked", "IPv6 zone IDs and nested brackets are forbidden");
    }
  } else {
    const firstColon = raw.indexOf(":");
    const lastColon = raw.lastIndexOf(":");
    if (firstColon <= 0 || firstColon !== lastColon) {
      throw new EdgeError(400, "edge_ssrf_blocked", "target must be host:port (IPv6 literals must be bracketed)");
    }
    hostRaw = raw.slice(0, firstColon);
    portStr = raw.slice(firstColon + 1);
    if (hostRaw.includes("[") || hostRaw.includes("]") || hostRaw.includes("%")) {
      throw new EdgeError(400, "edge_ssrf_blocked", "malformed host in host:port target");
    }
  }

  if (!STRICT_PORT_RE.test(portStr)) {
    throw new EdgeError(400, "edge_ssrf_blocked", "invalid port in host:port target");
  }
  const port = Number(portStr);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new EdgeError(400, "edge_ssrf_blocked", "port out of range 1..65535");
  }

  if (bracketed) {
    if (!net.isIPv6(hostRaw)) {
      throw new EdgeError(400, "edge_ssrf_blocked", "invalid IPv6 literal in host:port target");
    }
    const norm = normalizeIp(hostRaw);
    if (!norm || norm.family !== 6) {
      throw new EdgeError(400, "edge_ssrf_blocked", "IPv4-mapped IPv6 literals must use canonical IPv4 host:port");
    }
    let parsed: URL;
    try {
      parsed = new URL(`http://[${hostRaw}]:${port}`);
    } catch {
      throw new EdgeError(400, "edge_ssrf_blocked", "malformed IPv6 host:port target");
    }
    const bracketedCanon = parsed.hostname.toLowerCase();
    const hostname = bracketedCanon.replace(/^\[|\]$/g, "");
    return { hostname, port, canonical: `${bracketedCanon}:${port}`, isIp: true, family: 6 };
  }

  if (hasAmbiguousIpSpelling(hostRaw)) {
    throw new EdgeError(400, "edge_ssrf_blocked", "ambiguous IP spelling is forbidden");
  }

  if (net.isIPv4(hostRaw)) {
    return { hostname: hostRaw, port, canonical: `${hostRaw}:${port}`, isIp: true, family: 4 };
  }

  const lower = hostRaw.toLowerCase();
  if (lower.length < 1 || lower.length > 253 || lower.startsWith(".") || lower.endsWith(".")) {
    throw new EdgeError(400, "edge_ssrf_blocked", "invalid hostname in host:port target");
  }
  const labels = lower.split(".");
  for (const label of labels) {
    if (!DNS_LABEL_RE.test(label)) {
      throw new EdgeError(400, "edge_ssrf_blocked", "invalid DNS label in host:port target");
    }
  }
  const lastLabel = labels[labels.length - 1]!;
  if (NUMERIC_OR_HEX_LABEL_RE.test(lastLabel)) {
    throw new EdgeError(400, "edge_ssrf_blocked", "numeric or malformed IPv4 hostname is forbidden");
  }
  return { hostname: lower, port, canonical: `${lower}:${port}`, isIp: false, family: null };
}

/** Parse and strictly validate structured `origin` + relative `path` (§2.3, A4). */
export function parseStructuredTarget(origin: string, relativePath = "/", opts: { readonly allowHttp?: boolean } = {}): ParsedTarget {
  const rawOrigin = origin.trim();
  if (!rawOrigin || /[\s\r\n\0]/.test(rawOrigin)) {
    throw new EdgeError(400, "edge_ssrf_blocked", "invalid target origin");
  }
  const schemeMatch = /^(https?):\/\/([^/?#]+)$/.exec(rawOrigin);
  if (!schemeMatch) {
    throw new EdgeError(400, "edge_ssrf_blocked", "origin must be scheme://host[:port] with no path/query/fragment");
  }
  const scheme = schemeMatch[1]! as "http" | "https";
  if (scheme === "http" && !opts.allowHttp) {
    throw new EdgeError(403, "edge_ssrf_blocked", "plaintext http is not allowed for this request");
  }
  const authority = schemeMatch[2]!;
  if (authority.includes("@")) {
    throw new EdgeError(400, "edge_ssrf_blocked", "userinfo in origin is forbidden");
  }
  const hostPart = authority.startsWith("[")
    ? authority.slice(0, authority.indexOf("]") + 1)
    : authority.split(":")[0]!;
  if (hasAmbiguousIpSpelling(hostPart)) {
    throw new EdgeError(400, "edge_ssrf_blocked", "ambiguous IP spelling is forbidden");
  }

  let parsed: URL;
  try {
    parsed = new URL(rawOrigin);
  } catch {
    throw new EdgeError(400, "edge_ssrf_blocked", "malformed origin URL");
  }
  if (parsed.username || parsed.password || parsed.pathname !== "/" || parsed.search || parsed.hash) {
    throw new EdgeError(400, "edge_ssrf_blocked", "origin must not include credentials, path, query, or fragment");
  }
  const port = parsed.port ? Number(parsed.port) : scheme === "https" ? 443 : 80;
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new EdgeError(400, "edge_ssrf_blocked", "invalid port");
  }

  const rel = assertSafeRelativePath(relativePath);
  const hostname = parsed.hostname.replace(/^\[|\]$/g, "").toLowerCase();
  const normOrigin = `${scheme}://${parsed.hostname.toLowerCase()}${parsed.port ? `:${port}` : ""}`;
  return { scheme, hostname, port, origin: normOrigin, relativePath: rel };
}

export type VerifiedDialPlan = {
  readonly target: ParsedTarget;
  readonly pinnedIp: string;
  readonly family: 4 | 6;
  readonly allResolved: readonly ResolvedAddress[];
};

const defaultLookupAll: LookupAllFn = async (hostname) => {
  const rows = await dnsLookup(hostname, { all: true, verbatim: true });
  return rows.map((r) => ({ address: r.address, family: r.family === 6 ? 6 : 4 }));
};

/** Full A/AAAA DNS check on execution network: ANY forbidden address rejects the ENTIRE request (§2.3). */
export async function resolveAndVerifyTarget(
  origin: string,
  relativePath: string,
  opts: SsrfPolicyOptions = {},
): Promise<VerifiedDialPlan> {
  const target = parseStructuredTarget(origin, relativePath, { ...(opts.allowHttp !== undefined ? { allowHttp: opts.allowHttp } : {}) });
  const forbiddenPorts = new Set((opts.forbiddenPorts?.() ?? []).filter((p) => Number.isInteger(p) && p > 0));
  if (forbiddenPorts.has(target.port)) {
    throw new EdgeError(403, "edge_ssrf_blocked", `target port ${target.port} is a protected local/control port`);
  }

  const localIps = opts.localInterfaceIps?.() ?? collectLocalInterfaceIps();
  const literalNorm = normalizeIp(target.hostname);
  const allResolved: readonly ResolvedAddress[] = literalNorm
    ? [{ address: literalNorm.ip, family: literalNorm.family }]
    : await (opts.lookupAll ?? defaultLookupAll)(target.hostname).catch(() => {
        throw new EdgeError(502, "edge_ssrf_blocked", "DNS resolution failed");
      });

  if (!allResolved.length) {
    throw new EdgeError(502, "edge_ssrf_blocked", "DNS returned no addresses");
  }

  const normalizedList: ResolvedAddress[] = [];
  for (const row of allResolved) {
    const norm = normalizeIp(row.address);
    if (!norm) throw new EdgeError(403, "edge_ssrf_blocked", "invalid resolved IP");
    const allowTestLoopback = opts.testAllowLoopbackHosts?.has(`${norm.ip}:${target.port}`) ?? false;
    if (!allowTestLoopback) {
      const cls = classifyIp(norm.ip, localIps);
      if (cls === "forbidden") {
        throw new EdgeError(403, "edge_ssrf_blocked", "resolved address includes a forbidden destination");
      }
      if (cls === "private_lan" && !opts.allowApprovedPrivate) {
        throw new EdgeError(403, "edge_ssrf_blocked", "private LAN destination requires explicit approval");
      }
    }
    normalizedList.push({ address: norm.ip, family: norm.family });
  }

  const chosen = normalizedList[0]!;
  return { target, pinnedIp: chosen.address, family: chosen.family, allResolved: normalizedList };
}

export function certSha256Identity(rawDer: Buffer): string {
  return `tls_sha256:${createHash("sha256").update(rawDer).digest("hex")}`;
}

/** Establish a verified TCP (and for HTTPS, TLS + cert identity + hostname/IP SAN) socket BEFORE sending any app bytes.
 *  Clears handshake timeout listeners after connect and honors AbortSignal throughout handshake (#6647, #6648 ③). */
async function connectVerifiedSocket(
  plan: VerifiedDialPlan,
  opts: {
    readonly timeoutMs: number;
    readonly expectedTlsIdentity?: string | null;
    readonly rejectUnauthorized?: boolean;
    readonly signal?: AbortSignal;
  },
): Promise<{ readonly socket: net.Socket; readonly tcpMs: number; readonly tlsMs: number | null; readonly tlsIdentity: string | null }> {
  if (opts.signal?.aborted) throw new EdgeError(409, "edge_expired", "request aborted before connect");
  const tTcp0 = Date.now();
  const raw = await new Promise<net.Socket>((resolve, reject) => {
    const s = net.connect({ host: plan.pinnedIp, port: plan.target.port, family: plan.family });
    const onTimeout = () => fail(new EdgeError(504, "edge_expired", "tcp_timeout"));
    const onAbort = () => fail(new EdgeError(409, "edge_expired", "tcp_aborted"));
    const cleanup = () => {
      s.setTimeout(0);
      s.off("error", fail);
      s.off("timeout", onTimeout);
      opts.signal?.removeEventListener("abort", onAbort);
    };
    const fail = (err: Error) => { cleanup(); s.destroy(); reject(err); };
    s.setTimeout(opts.timeoutMs);
    s.once("error", fail);
    s.once("timeout", onTimeout);
    opts.signal?.addEventListener("abort", onAbort, { once: true });
    s.once("connect", () => {
      const peerNorm = normalizeIp(s.remoteAddress ?? "");
      if (!peerNorm || peerNorm.ip !== plan.pinnedIp || s.remotePort !== plan.target.port) {
        fail(new EdgeError(403, "edge_ssrf_blocked", "connected peer did not match pinned IP/port"));
        return;
      }
      cleanup();
      resolve(s);
    });
  });
  const tcpMs = Math.max(0, Date.now() - tTcp0);

  if (plan.target.scheme !== "https") {
    return { socket: raw, tcpMs, tlsMs: null, tlsIdentity: null };
  }

  if (opts.signal?.aborted) { raw.destroy(); throw new EdgeError(409, "edge_expired", "request aborted before tls"); }
  const tTls0 = Date.now();
  const isIpHost = net.isIP(plan.target.hostname) !== 0;
  const verifyCa = opts.rejectUnauthorized ?? true;
  let verifiedTlsId: string | null = null;

  const tlsSock = await new Promise<tls.TLSSocket>((resolve, reject) => {
    const s = tls.connect({
      socket: raw,
      ...(isIpHost ? {} : { servername: plan.target.hostname }),
      rejectUnauthorized: verifyCa,
      checkServerIdentity: (_host, cert) => {
        if (verifyCa) {
          const stdErr = tls.checkServerIdentity(plan.target.hostname, cert);
          if (stdErr) return stdErr;
        }
        const der = cert && "raw" in cert && Buffer.isBuffer(cert.raw) ? cert.raw : null;
        if (!der) return new EdgeError(403, "edge_ssrf_blocked", "missing peer certificate");
        verifiedTlsId = certSha256Identity(der);
        if (opts.expectedTlsIdentity && verifiedTlsId !== opts.expectedTlsIdentity) {
          return new EdgeError(403, "edge_ssrf_blocked", "TLS certificate identity mismatch");
        }
        return undefined;
      },
    });
    const onTimeout = () => fail(new EdgeError(504, "edge_expired", "tls_timeout"));
    const onAbort = () => fail(new EdgeError(409, "edge_expired", "tls_aborted"));
    const cleanup = () => {
      s.setTimeout(0);
      s.off("error", fail);
      s.off("timeout", onTimeout);
      opts.signal?.removeEventListener("abort", onAbort);
    };
    const fail = (err: Error) => { cleanup(); s.destroy(); reject(err); };
    s.setTimeout(opts.timeoutMs);
    s.once("error", fail);
    s.once("timeout", onTimeout);
    opts.signal?.addEventListener("abort", onAbort, { once: true });
    s.once("secureConnect", () => {
      if (!verifiedTlsId) {
        const cert = s.getPeerCertificate(false);
        const der = cert && "raw" in cert && Buffer.isBuffer(cert.raw) ? cert.raw : null;
        if (!der) { fail(new EdgeError(403, "edge_ssrf_blocked", "missing peer certificate")); return; }
        verifiedTlsId = certSha256Identity(der);
        if (opts.expectedTlsIdentity && verifiedTlsId !== opts.expectedTlsIdentity) {
          fail(new EdgeError(403, "edge_ssrf_blocked", "TLS certificate identity mismatch"));
          return;
        }
      }
      cleanup();
      resolve(s);
    });
  });

  const tlsMs = Math.max(0, Date.now() - tTls0);
  return { socket: tlsSock, tcpMs, tlsMs, tlsIdentity: verifiedTlsId };
}

export type PinnedDiagResult = {
  readonly origin: string;
  readonly resolvedIps: readonly string[];
  readonly connectedIp: string;
  readonly port: number;
  readonly dnsMs: number;
  readonly tcpMs: number;
  readonly tlsMs: number | null;
  readonly tlsIdentity: string | null;
};

/** Perform §2.3 SSRF-verified DNS + TCP + TLS fingerprint diagnostic with staged timings. */
export async function pinnedNetDiag(
  origin: string,
  opts: SsrfPolicyOptions & {
    readonly timeoutMs?: number;
    readonly deadlineMs?: number;
    readonly now?: () => number;
    readonly signal?: AbortSignal;
    readonly rejectUnauthorized?: boolean;
  } = {},
): Promise<PinnedDiagResult> {
  const clock = opts.now ?? Date.now;
  const reqTimeout = Math.min(Math.max(opts.timeoutMs ?? 10_000, 1), 30_000);
  const deadlineMs = opts.deadlineMs !== undefined ? Math.min(opts.deadlineMs, clock() + reqTimeout) : clock() + reqTimeout;
  if (opts.signal?.aborted || clock() >= deadlineMs) {
    throw new EdgeError(opts.signal?.aborted ? 409 : 504, "edge_expired", "diag_deadline_exceeded");
  }
  const t0 = clock();
  const plan = await resolveAndVerifyTarget(origin, "/", { ...opts, allowHttp: true });
  const dnsMs = Math.max(0, clock() - t0);

  const remaining = deadlineMs - clock();
  if (opts.signal?.aborted || remaining <= 0) {
    throw new EdgeError(opts.signal?.aborted ? 409 : 504, "edge_expired", "diag_deadline_exceeded");
  }

  const conn = await connectVerifiedSocket(plan, {
    timeoutMs: remaining,
    ...(opts.signal ? { signal: opts.signal } : {}),
    ...(opts.rejectUnauthorized !== undefined ? { rejectUnauthorized: opts.rejectUnauthorized } : {}),
  });
  conn.socket.destroy();

  return {
    origin: plan.target.origin,
    resolvedIps: plan.allResolved.map((r) => r.address),
    connectedIp: plan.pinnedIp,
    port: plan.target.port,
    dnsMs,
    tcpMs: conn.tcpMs,
    tlsMs: conn.tlsMs,
    tlsIdentity: conn.tlsIdentity,
  };
}

export type PinnedHttpRequest = {
  readonly origin: string;
  readonly path: string;
  readonly method: "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE";
  readonly headers?: Readonly<Record<string, string>>;
  readonly body?: string;
  readonly timeoutMs?: number;
  /** Absolute lease cutoff epoch ms; never extended by any timeout floor (#6654 ①). */
  readonly deadlineMs?: number;
  readonly now?: () => number;
  readonly maxResponseBytes?: number;
  /** Expected `tls_sha256:<hex>` identity; verified BEFORE deferred credential unseal and BEFORE any app bytes. */
  readonly expectedTlsIdentity?: string | null;
  /** Test-only TLS CA override (never exposed to model params). */
  readonly rejectUnauthorized?: boolean;
  readonly signal?: AbortSignal;
  /** Deferred credential hook invoked ONLY AFTER DNS + peer IP/port + TLS cert verification succeed (#6635 ③). */
  readonly resolveAuthorizationAfterVerify?: () => string | null;
};

export type PinnedHttpResponse = {
  readonly status: number;
  readonly headers: Readonly<Record<string, string | readonly string[] | undefined>>;
  readonly body: Buffer;
  readonly connectedIp: string;
  readonly tlsIdentity: string | null;
  readonly redirectBlocked: boolean;
};

/** Perform a pinned-IP HTTP(S) request with pre-verified socket, forced `Accept-Encoding: identity`,
 *  deferred post-TLS credential injection, NO auto redirects, and NO cross-target reuse (§2.3). */
export async function pinnedHttpRequest(
  req: PinnedHttpRequest,
  opts: SsrfPolicyOptions = {},
): Promise<PinnedHttpResponse> {
  const clock = req.now ?? Date.now;
  const reqTimeout = Math.min(Math.max(req.timeoutMs ?? 15_000, 1), 30_000);
  const maxBytes = Math.min(Math.max(req.maxResponseBytes ?? 512 * 1024, 1024), 4 * 1024 * 1024);
  const deadlineMs = req.deadlineMs !== undefined ? Math.min(req.deadlineMs, clock() + reqTimeout) : clock() + reqTimeout;
  if (req.signal?.aborted || clock() >= deadlineMs) {
    throw new EdgeError(req.signal?.aborted ? 409 : 504, "edge_expired", "request aborted or expired");
  }
  const plan = await resolveAndVerifyTarget(req.origin, req.path, opts);

  if (req.expectedTlsIdentity && plan.target.scheme !== "https") {
    throw new EdgeError(403, "edge_ssrf_blocked", "TLS identity pinning requires https");
  }

  const preConnectRemaining = deadlineMs - clock();
  if (req.signal?.aborted || preConnectRemaining <= 0) {
    throw new EdgeError(req.signal?.aborted ? 409 : 504, "edge_expired", "request aborted or expired before connect");
  }

  const conn = await connectVerifiedSocket(plan, {
    timeoutMs: preConnectRemaining,
    ...(req.expectedTlsIdentity !== undefined ? { expectedTlsIdentity: req.expectedTlsIdentity } : {}),
    ...(req.rejectUnauthorized !== undefined ? { rejectUnauthorized: req.rejectUnauthorized } : {}),
    ...(req.signal ? { signal: req.signal } : {}),
  });

  // Check abort & absolute lease deadline AFTER async TCP/TLS connect and BEFORE unsealing credentials (#6647, #6654 ①)
  const postConnectRemaining = deadlineMs - clock();
  if (req.signal?.aborted || postConnectRemaining <= 0) {
    conn.socket.destroy();
    throw new EdgeError(req.signal?.aborted ? 409 : 504, "edge_expired", "request aborted or expired before credential unseal");
  }

  const outHeaders: Record<string, string> = {};
  for (const [k, v] of Object.entries(req.headers ?? {})) {
    const lk = k.toLowerCase();
    if (lk === "host" || lk === "proxy-authorization" || lk === "cookie" || lk === "accept-encoding") continue;
    outHeaders[k] = v;
  }
  const defaultPort = plan.target.scheme === "https" ? 443 : 80;
  const hostHeader = net.isIPv6(plan.target.hostname)
    ? `[${plan.target.hostname}]${plan.target.port !== defaultPort ? `:${plan.target.port}` : ""}`
    : `${plan.target.hostname}${plan.target.port !== defaultPort ? `:${plan.target.port}` : ""}`;
  outHeaders["Host"] = hostHeader;
  outHeaders["Accept-Encoding"] = "identity";
  outHeaders["Connection"] = "close";

  if (req.resolveAuthorizationAfterVerify) {
    try {
      const authVal = req.resolveAuthorizationAfterVerify();
      if (authVal) outHeaders["Authorization"] = authVal;
    } catch (err) {
      conn.socket.destroy();
      throw err;
    }
  }

  const bodyBuf = req.body !== undefined ? Buffer.from(req.body, "utf8") : undefined;
  if (bodyBuf) outHeaders["Content-Length"] = String(bodyBuf.byteLength);

  return await new Promise<PinnedHttpResponse>((resolve, reject) => {
    let settled = false;
    const done = (fn: () => void) => {
      if (settled) return;
      settled = true;
      fn();
    };

    const isHttps = plan.target.scheme === "https";
    const agent = isHttps
      ? new https.Agent({ keepAlive: false, maxSockets: 1 })
      : new http.Agent({ keepAlive: false, maxSockets: 1 });
    let used = false;
    (agent as unknown as { createConnection: () => net.Socket }).createConnection = () => {
      if (used) throw new EdgeError(403, "edge_ssrf_blocked", "connection reuse forbidden");
      used = true;
      return conn.socket;
    };

    const reqOpts: http.RequestOptions = {
      protocol: `${plan.target.scheme}:`,
      hostname: plan.target.hostname,
      port: plan.target.port,
      path: plan.target.relativePath,
      method: req.method,
      headers: outHeaders,
      agent,
      timeout: Math.max(1, deadlineMs - clock()),
      ...(req.signal ? { signal: req.signal } : {}),
    };

    let gotResponse = false;
    let requestSent = false;
    const clientReq = (isHttps ? https.request : http.request)(reqOpts, (res) => {
      gotResponse = true;
      const status = res.statusCode ?? 0;
      if (status >= 300 && status < 400 && res.headers.location) {
        res.destroy();
        conn.socket.destroy();
        agent.destroy();
        done(() => resolve({
          status,
          headers: res.headers,
          body: Buffer.alloc(0),
          connectedIp: plan.pinnedIp,
          tlsIdentity: conn.tlsIdentity,
          redirectBlocked: true,
        }));
        return;
      }

      const chunks: Buffer[] = [];
      let total = 0;
      res.on("data", (chunk: Buffer) => {
        total += chunk.byteLength;
        if (total > maxBytes) {
          // Settle `edge_withheld` BEFORE `res.destroy()` so synchronous `aborted` cannot overwrite errorCode (#6665)
          done(() => reject(new EdgeError(413, "edge_withheld", "response exceeded maxResponseBytes", { responseReceived: true })));
          res.destroy();
          conn.socket.destroy();
          agent.destroy();
          return;
        }
        chunks.push(chunk);
      });
      res.on("end", () => {
        conn.socket.destroy();
        agent.destroy();
        done(() => resolve({
          status,
          headers: res.headers,
          body: Buffer.concat(chunks),
          connectedIp: plan.pinnedIp,
          tlsIdentity: conn.tlsIdentity,
          redirectBlocked: false,
        }));
      });
      res.on("error", () => {
        conn.socket.destroy();
        agent.destroy();
        done(() => reject(new EdgeError(502, "edge_internal_error", "response stream interrupted", { responseReceived: true })));
      });
      res.on("aborted", () => {
        conn.socket.destroy();
        agent.destroy();
        done(() => reject(new EdgeError(502, "edge_internal_error", "response stream aborted", { responseReceived: true })));
      });
    });

    clientReq.on("timeout", () => {
      clientReq.destroy(new EdgeError(504, "edge_expired", "request timeout", { responseReceived: gotResponse, requestSent }));
    });
    clientReq.on("error", (err) => {
      conn.socket.destroy();
      agent.destroy();
      const wrapped = err instanceof EdgeError
        ? ((gotResponse && !err.responseReceived) || (requestSent && !err.requestSent)
          ? new EdgeError(err.status, err.code, err.localDetail, {
              responseReceived: err.responseReceived || gotResponse,
              requestSent: err.requestSent || requestSent,
            })
          : err)
        : new EdgeError(502, "edge_internal_error", err instanceof Error ? err.message : String(err), { responseReceived: gotResponse, requestSent });
      done(() => reject(wrapped));
    });

    if (req.signal?.aborted) {
      conn.socket.destroy();
      agent.destroy();
      clientReq.destroy();
      done(() => reject(new EdgeError(499, "edge_canceled", "request aborted before send")));
      return;
    }
    requestSent = true;
    if (bodyBuf && bodyBuf.byteLength > 0) clientReq.write(bodyBuf);
    clientReq.end();
  });
}

/** Final-dialer SSRF protection for Edge network capabilities (§2.3).
 *
 *  Enforces:
 *  - Structured origin + relative path only; rejects ambiguous IP spellings and userinfo.
 *  - Full A/AAAA DNS lookup on the execution network; ANY forbidden address rejects the whole request.
 *  - Blocks loopback, all active local interface IPs, unspecified, multicast, link-local, cloud metadata,
 *    and dynamically collected AgentSwitch control ports.
 *  - Pinned-IP dialing with preserved hostname SNI/Host, pre-write peer address/port re-verification,
 *    NO automatic redirects (same-origin or cross-origin), NO transparent proxy, NO cross-target reuse.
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
  /** Explicit allowlist of private LAN IPs/CIDRs approved for this specific request/grant. */
  readonly allowApprovedPrivate?: boolean;
  /** Allow plain `http://` (only for explicit single-shot no-credential diagnostics). */
  readonly allowHttp?: boolean;
  /** Injectable DNS resolver for deterministic testing (default: `dns.promises.lookup(..., { all: true })`). */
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
  if (h.startsWith("[") && h.endsWith("]")) return false; // IPv6 bracket literal handled by net.isIPv6
  if (AMBIGUOUS_NUMERIC_HOST.test(h)) return true;
  const parts = h.split(".");
  if (parts.length >= 2 && parts.length <= 4 && parts.every((p) => /^(?:0x[0-9a-f]+|\d+)$/i.test(p))) {
    if (parts.length !== 4) return true; // shorthand like 127.1 or 10.0.1
    if (parts.some((p) => /^0x/i.test(p) || (p.length > 1 && p.startsWith("0")))) return true; // hex or octal octet
  }
  return false;
}

/** Expand IPv4-mapped IPv6 (`::ffff:127.0.0.1` or `::ffff:7f00:1`) to its normalized IPv4 string, or lowercase IPv6. */
export function normalizeIp(raw: string): { readonly ip: string; readonly family: 4 | 6 } | null {
  const trimmed = raw.trim().replace(/^\[|\]$/g, "").replace(/%.*$/, "").toLowerCase();
  const ver = net.isIP(trimmed);
  if (ver === 4) return { ip: trimmed, family: 4 };
  if (ver !== 6) return null;

  // ::ffff:a.b.c.d
  const v4Dotted = /^::ffff:(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})$/.exec(trimmed);
  if (v4Dotted && net.isIPv4(v4Dotted[1]!)) return { ip: v4Dotted[1]!, family: 4 };

  // Expand full 8 hextets to detect ::ffff:xxxx:yyyy or ::0:ffff:xxxx:yyyy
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
  // Handle embedded dotted IPv4 at tail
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

/** Classify a normalized IP against SSRF safety rules (§2.3). */
export function classifyIp(rawIp: string, localIps: ReadonlySet<string>): IpClassification {
  const norm = normalizeIp(rawIp);
  if (!norm) return "forbidden";
  if (localIps.has(norm.ip)) return "forbidden";

  if (norm.family === 4) {
    const n = ipv4ToInt(norm.ip);
    // Unspecified 0.0.0.0/8, loopback 127.0.0.0/8, link-local & cloud metadata 169.254.0.0/16,
    // Alibaba metadata 100.100.100.200/32, multicast 224.0.0.0/4, reserved 240.0.0.0/4
    if (
      inCidr4(n, "0.0.0.0", 8) ||
      inCidr4(n, "127.0.0.0", 8) ||
      inCidr4(n, "169.254.0.0", 16) ||
      norm.ip === "100.100.100.200" ||
      inCidr4(n, "224.0.0.0", 4) ||
      inCidr4(n, "240.0.0.0", 4)
    ) {
      return "forbidden";
    }
    // RFC 1918 + CGNAT/Tailscale 100.64.0.0/10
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

  // IPv6 (8 padded 4-hex-digit groups)
  const g = norm.ip.split(":").map((x) => parseInt(x, 16));
  const isAllZero = g.every((x) => x === 0);
  const isLoopback = g.slice(0, 7).every((x) => x === 0) && g[7] === 1;
  const isMulticast = (g[0]! & 0xff00) === 0xff00; // ff00::/8
  const isLinkLocal = (g[0]! & 0xffc0) === 0xfe80; // fe80::/10
  // AWS IPv6 IMDS fd00:ec2::254
  const isAwsImds6 = g[0] === 0xfd00 && g[1] === 0x0ec2 && g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0 && g[6] === 0 && g[7] === 0x0254;
  if (isAllZero || isLoopback || isMulticast || isLinkLocal || isAwsImds6) return "forbidden";
  // ULA fc00::/7
  if ((g[0]! & 0xfe00) === 0xfc00) return "private_lan";
  return "public";
}

/** Parse and strictly validate structured `origin` + relative `path` (§2.3). */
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

  const rel = relativePath || "/";
  if (!rel.startsWith("/") || rel.startsWith("//") || /[\r\n\0]/.test(rel) || /^[a-z][a-z0-9+.-]*:\/\//i.test(rel)) {
    throw new EdgeError(400, "edge_ssrf_blocked", "path must be a relative path starting with single /");
  }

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
  opts: SsrfPolicyOptions & { readonly timeoutMs?: number; readonly rejectUnauthorized?: boolean } = {},
): Promise<PinnedDiagResult> {
  const timeoutMs = Math.min(Math.max(opts.timeoutMs ?? 10_000, 500), 30_000);
  const t0 = Date.now();
  const plan = await resolveAndVerifyTarget(origin, "/", { ...opts, allowHttp: true });
  const dnsMs = Math.max(0, Date.now() - t0);

  const tTcp0 = Date.now();
  const sock = await new Promise<net.Socket>((resolve, reject) => {
    const s = net.connect({ host: plan.pinnedIp, port: plan.target.port, family: plan.family });
    s.setTimeout(timeoutMs);
    const fail = (err: Error) => { s.destroy(); reject(err); };
    s.once("error", fail);
    s.once("timeout", () => fail(new Error("tcp_timeout")));
    s.once("connect", () => {
      const peerNorm = normalizeIp(s.remoteAddress ?? "");
      if (!peerNorm || peerNorm.ip !== plan.pinnedIp || s.remotePort !== plan.target.port) {
        fail(new EdgeError(403, "edge_ssrf_blocked", "connected peer did not match pinned IP/port"));
        return;
      }
      s.off("error", fail);
      resolve(s);
    });
  });
  const tcpMs = Math.max(0, Date.now() - tTcp0);

  if (plan.target.scheme !== "https") {
    sock.destroy();
    return {
      origin: plan.target.origin,
      resolvedIps: plan.allResolved.map((r) => r.address),
      connectedIp: plan.pinnedIp,
      port: plan.target.port,
      dnsMs,
      tcpMs,
      tlsMs: null,
      tlsIdentity: null,
    };
  }

  const tTls0 = Date.now();
  const tlsIdentity = await new Promise<string>((resolve, reject) => {
    const isIpHost = net.isIP(plan.target.hostname) !== 0;
    const tlsSock = tls.connect({
      socket: sock,
      ...(isIpHost ? {} : { servername: plan.target.hostname }),
      rejectUnauthorized: opts.rejectUnauthorized ?? true,
    });
    tlsSock.setTimeout(timeoutMs);
    const fail = (err: Error) => { tlsSock.destroy(); reject(err); };
    tlsSock.once("error", fail);
    tlsSock.once("timeout", () => fail(new Error("tls_timeout")));
    tlsSock.once("secureConnect", () => {
      const cert = tlsSock.getPeerCertificate(false);
      const raw = cert && "raw" in cert && Buffer.isBuffer(cert.raw) ? cert.raw : null;
      tlsSock.destroy();
      if (!raw) { reject(new EdgeError(502, "edge_ssrf_blocked", "missing peer certificate")); return; }
      resolve(certSha256Identity(raw));
    });
  });
  const tlsMs = Math.max(0, Date.now() - tTls0);

  return {
    origin: plan.target.origin,
    resolvedIps: plan.allResolved.map((r) => r.address),
    connectedIp: plan.pinnedIp,
    port: plan.target.port,
    dnsMs,
    tcpMs,
    tlsMs,
    tlsIdentity,
  };
}

export type PinnedHttpRequest = {
  readonly origin: string;
  readonly path: string;
  readonly method: "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE";
  readonly headers?: Readonly<Record<string, string>>;
  readonly body?: string;
  readonly timeoutMs?: number;
  readonly maxResponseBytes?: number;
  /** Expected `tls_sha256:<hex>` identity; if set, verified before sending any application bytes. */
  readonly expectedTlsIdentity?: string | null;
  readonly rejectUnauthorized?: boolean;
  readonly signal?: AbortSignal;
};

export type PinnedHttpResponse = {
  readonly status: number;
  readonly headers: Readonly<Record<string, string | readonly string[] | undefined>>;
  readonly body: Buffer;
  readonly connectedIp: string;
  readonly tlsIdentity: string | null;
  readonly redirectBlocked: boolean;
};

/** Perform a pinned-IP HTTP(S) request with NO auto redirects, NO transparent proxy, and NO cross-target reuse (§2.3). */
export async function pinnedHttpRequest(
  req: PinnedHttpRequest,
  opts: SsrfPolicyOptions = {},
): Promise<PinnedHttpResponse> {
  const timeoutMs = Math.min(Math.max(req.timeoutMs ?? 15_000, 500), 30_000);
  const maxBytes = Math.min(Math.max(req.maxResponseBytes ?? 512 * 1024, 1024), 4 * 1024 * 1024);
  const plan = await resolveAndVerifyTarget(req.origin, req.path, opts);

  if (req.expectedTlsIdentity && plan.target.scheme !== "https") {
    throw new EdgeError(403, "edge_ssrf_blocked", "TLS identity pinning requires https");
  }

  // Strip hop-by-hop / override Host headers; pin exact Host from structured target
  const outHeaders: Record<string, string> = {};
  for (const [k, v] of Object.entries(req.headers ?? {})) {
    const lk = k.toLowerCase();
    if (lk === "host" || lk === "proxy-authorization" || lk === "cookie") continue;
    outHeaders[k] = v;
  }
  const defaultPort = plan.target.scheme === "https" ? 443 : 80;
  const hostHeader = net.isIPv6(plan.target.hostname)
    ? `[${plan.target.hostname}]${plan.target.port !== defaultPort ? `:${plan.target.port}` : ""}`
    : `${plan.target.hostname}${plan.target.port !== defaultPort ? `:${plan.target.port}` : ""}`;
  outHeaders["Host"] = hostHeader;
  outHeaders["Connection"] = "close";

  const bodyBuf = req.body !== undefined ? Buffer.from(req.body, "utf8") : undefined;
  if (bodyBuf) outHeaders["Content-Length"] = String(bodyBuf.byteLength);

  // Single-use non-pooled agent with pinned lookup (zero DNS re-resolution, zero connection reuse)
  const pinnedLookup = (_host: string, options: unknown, cb: (err: NodeJS.ErrnoException | null, address: string | { address: string; family: number }[], family?: number) => void): void => {
    const wantAll = typeof options === "object" && options !== null && (options as { all?: boolean }).all === true;
    if (wantAll) {
      cb(null, [{ address: plan.pinnedIp, family: plan.family }]);
    } else {
      cb(null, plan.pinnedIp, plan.family);
    }
  };

  let verifiedTlsId: string | null = null;

  return await new Promise<PinnedHttpResponse>((resolve, reject) => {
    let settled = false;
    const done = (fn: () => void) => {
      if (settled) return;
      settled = true;
      fn();
    };

    const isHttps = plan.target.scheme === "https";
    const isIpHost = net.isIP(plan.target.hostname) !== 0;

    // Pre-connect raw socket so we verify peer IP/port & TLS cert BEFORE writing any HTTP request bytes
    const createConnection = (): net.Socket => {
      const raw = net.connect({ host: plan.pinnedIp, port: plan.target.port, family: plan.family });
      raw.prependOnceListener("connect", () => {
        const peerNorm = normalizeIp(raw.remoteAddress ?? "");
        if (!peerNorm || peerNorm.ip !== plan.pinnedIp || raw.remotePort !== plan.target.port) {
          raw.destroy(new EdgeError(403, "edge_ssrf_blocked", "connected peer mismatch"));
        }
      });
      if (!isHttps) return raw;
      const tlsSock = tls.connect({
        socket: raw,
        ...(isIpHost ? {} : { servername: plan.target.hostname }),
        rejectUnauthorized: req.rejectUnauthorized ?? true,
        checkServerIdentity: (host, cert) => {
          if (!isIpHost && (req.rejectUnauthorized ?? true)) {
            const stdErr = tls.checkServerIdentity(host, cert);
            if (stdErr) return stdErr;
          }
          const der = cert && "raw" in cert && Buffer.isBuffer(cert.raw) ? cert.raw : null;
          if (!der) return new EdgeError(403, "edge_ssrf_blocked", "missing peer certificate");
          verifiedTlsId = certSha256Identity(der);
          if (req.expectedTlsIdentity && verifiedTlsId !== req.expectedTlsIdentity) {
            return new EdgeError(403, "edge_ssrf_blocked", "TLS certificate identity mismatch");
          }
          return undefined;
        },
      });
      tlsSock.prependOnceListener("secureConnect", () => {
        if (!verifiedTlsId) {
          const cert = tlsSock.getPeerCertificate(false);
          const der = cert && "raw" in cert && Buffer.isBuffer(cert.raw) ? cert.raw : null;
          if (!der) {
            tlsSock.destroy(new EdgeError(403, "edge_ssrf_blocked", "missing peer certificate"));
            return;
          }
          verifiedTlsId = certSha256Identity(der);
          if (req.expectedTlsIdentity && verifiedTlsId !== req.expectedTlsIdentity) {
            tlsSock.destroy(new EdgeError(403, "edge_ssrf_blocked", "TLS certificate identity mismatch"));
          }
        }
      });
      return tlsSock;
    };

    const agent = isHttps
      ? new https.Agent({ keepAlive: false, maxSockets: 1 })
      : new http.Agent({ keepAlive: false, maxSockets: 1 });
    (agent as unknown as { createConnection: () => net.Socket }).createConnection = createConnection;

    const reqOpts: http.RequestOptions = {
      protocol: `${plan.target.scheme}:`,
      hostname: plan.target.hostname,
      port: plan.target.port,
      path: plan.target.relativePath,
      method: req.method,
      headers: outHeaders,
      agent,
      lookup: pinnedLookup as never,
      timeout: timeoutMs,
      ...(req.signal ? { signal: req.signal } : {}),
    };

    const clientReq = (isHttps ? https.request : http.request)(reqOpts, (res) => {
      const status = res.statusCode ?? 0;
      // Explicitly forbid ALL automatic redirects (same-origin and cross-origin): destroy immediately and report 0 target requests
      if (status >= 300 && status < 400 && res.headers.location) {
        res.destroy();
        agent.destroy();
        done(() => resolve({
          status,
          headers: res.headers,
          body: Buffer.alloc(0),
          connectedIp: plan.pinnedIp,
          tlsIdentity: verifiedTlsId,
          redirectBlocked: true,
        }));
        return;
      }

      const chunks: Buffer[] = [];
      let total = 0;
      res.on("data", (chunk: Buffer) => {
        total += chunk.byteLength;
        if (total > maxBytes) {
          res.destroy();
          agent.destroy();
          done(() => reject(new EdgeError(413, "edge_withheld", "response exceeded maxResponseBytes")));
          return;
        }
        chunks.push(chunk);
      });
      res.on("end", () => {
        agent.destroy();
        done(() => resolve({
          status,
          headers: res.headers,
          body: Buffer.concat(chunks),
          connectedIp: plan.pinnedIp,
          tlsIdentity: verifiedTlsId,
          redirectBlocked: false,
        }));
      });
      res.on("error", (err) => {
        agent.destroy();
        done(() => reject(err));
      });
    });

    clientReq.on("timeout", () => {
      clientReq.destroy(new EdgeError(504, "edge_expired", "request timeout"));
    });
    clientReq.on("error", (err) => {
      agent.destroy();
      done(() => reject(err));
    });

    if (bodyBuf && bodyBuf.byteLength > 0) clientReq.write(bodyBuf);
    clientReq.end();
  });
}

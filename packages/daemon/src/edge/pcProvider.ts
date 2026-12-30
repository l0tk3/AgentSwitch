/** Built-in PC EdgeProvider (Mac & Linux, Phase 1): `pc.system.info`, `pc.net.diag`, `pc.net.http` (§3.1). */

import { statfsSync } from "node:fs";
import { arch, networkInterfaces, platform, release, uptime } from "node:os";
import type { PasswordBook } from "../vault/passwords.js";
import type { RedactionStore } from "../vault/words.js";
import { EdgeRedactor, type InjectedSecret } from "./redact.js";
import {
  classifyIp,
  collectLocalInterfaceIps,
  pinnedHttpRequest,
  pinnedNetDiag,
  type SsrfPolicyOptions,
} from "./ssrf.js";
import {
  EdgeError,
  MAX_EDGE_RESULT_BYTES,
  sha256Hex,
  type CapabilityManifest,
  type ProviderPlatform,
} from "./types.js";

export const PC_CAPABILITIES: readonly CapabilityManifest[] = [
  {
    id: "pc.system.info",
    version: "1",
    title: "PC System Overview",
    summary: "Return redacted local OS/architecture, network interface subnets, disk free space, and runtime health.",
    riskFloor: "observe",
    modes: ["oneshot"],
    cancelable: false,
    supportsStream: false,
    targetSpec: { required: false, kind: "none" },
    authModes: ["none"],
    limits: { maxTimeoutSec: 10, maxRequestBytes: 4096, maxResponseBytes: 65536 },
    runtimeAvailability: { status: "available" },
    paramsSchema: {
      type: "object",
      properties: {},
      additionalProperties: false,
    },
    resultSchema: {
      type: "object",
      properties: {
        platform: { type: "string" },
        arch: { type: "string" },
        release: { type: "string" },
        uptimeSec: { type: "number" },
        nodeVersion: { type: "string" },
        interfaces: { type: "array" },
        disk: { type: "object" },
      },
    },
    approvalTemplate: {
      action: "Inspect redacted system overview on this PC",
      extraFields: ["impactSummary"],
    },
  },
  {
    id: "pc.net.diag",
    version: "1",
    title: "PC Network Diagnostic",
    summary: "Perform SSRF-guarded DNS, TCP, and TLS certificate SHA-256 diagnostic with staged timings.",
    riskFloor: "scoped_read",
    modes: ["oneshot"],
    cancelable: true,
    supportsStream: false,
    targetSpec: {
      required: true,
      kind: "origin",
      schemes: ["https", "http"],
      identityPinning: ["tls_sha256"],
    },
    authModes: ["none"],
    limits: { maxTimeoutSec: 30, maxRequestBytes: 4096, maxResponseBytes: 65536 },
    runtimeAvailability: { status: "available" },
    paramsSchema: {
      type: "object",
      properties: {
        timeoutSec: { type: "number", minimum: 1, maximum: 30 },
        rejectUnauthorized: { type: "boolean" },
      },
      additionalProperties: false,
    },
    resultSchema: {
      type: "object",
      properties: {
        origin: { type: "string" },
        resolvedIps: { type: "array", items: { type: "string" } },
        connectedIp: { type: "string" },
        port: { type: "number" },
        dnsMs: { type: "number" },
        tcpMs: { type: "number" },
        tlsMs: { type: ["number", "null"] },
        tlsIdentity: { type: ["string", "null"] },
      },
    },
    approvalTemplate: {
      action: "Diagnose DNS/TCP/TLS connectivity to {{target.origin}}",
      extraFields: ["impactSummary"],
    },
  },
  {
    id: "pc.net.http",
    version: "1",
    title: "PC Scoped HTTP(S) Request",
    summary: "Send one SSRF-guarded HTTP(S) request with pinned IP dialing, no automatic redirects, and EdgeRedactor.",
    riskFloor: "scoped_read",
    modes: ["oneshot"],
    cancelable: true,
    supportsStream: false,
    targetSpec: {
      required: true,
      kind: "origin",
      schemes: ["https", "http"],
      identityPinning: ["tls_sha256"],
    },
    authModes: ["none", "vault"],
    limits: { maxTimeoutSec: 30, maxRequestBytes: 65536, maxResponseBytes: MAX_EDGE_RESULT_BYTES },
    runtimeAvailability: { status: "available" },
    paramsSchema: {
      type: "object",
      required: ["method", "path"],
      properties: {
        method: { type: "string", enum: ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"] },
        path: { type: "string", minLength: 1, maxLength: 2048 },
        headers: { type: "object", additionalProperties: { type: "string" } },
        body: { type: "string", maxLength: 65536 },
        expectedTlsIdentity: { type: "string" },
        credentialRef: { type: "string" },
        authScheme: { type: "string", enum: ["bearer", "basic"] },
        rejectUnauthorized: { type: "boolean" },
      },
      additionalProperties: false,
    },
    resultSchema: {
      type: "object",
      properties: {
        status: { type: "number" },
        headers: { type: "object" },
        body: { type: "string" },
        connectedIp: { type: "string" },
        tlsIdentity: { type: ["string", "null"] },
        redirectBlocked: { type: "boolean" },
        redactedCount: { type: "number" },
      },
    },
    approvalTemplate: {
      action: "Send {{method}} request to {{target.origin}}{{path}}",
      extraFields: ["impactSummary"],
    },
  },
];

export type PcProviderDeps = {
  readonly home: string;
  readonly ssrf?: SsrfPolicyOptions;
  readonly passwords?: PasswordBook | null;
  readonly redactionStore?: Pick<RedactionStore, "words"> | null;
};

export function pcPlatform(): ProviderPlatform {
  return process.platform === "darwin" ? "macos" : "linux";
}

/** Resolve single-entry vault credential version without exposing plaintext (for frozen approval snapshots). */
export function resolveVaultCredentialMeta(
  passwords: PasswordBook | null | undefined,
  credentialRef: string,
  targetOrigin: string | null,
  rooms: readonly string[] = [],
): { readonly version: string; readonly revealSecret: () => InjectedSecret & { readonly authHeader: string } } {
  if (credentialRef === "none") {
    return {
      version: "none",
      revealSecret: () => { throw new EdgeError(400, "edge_bad_request", "no credential configured"); },
    };
  }
  if (!credentialRef.startsWith("vault:")) {
    throw new EdgeError(400, "edge_bad_request", "PC provider only supports credentialRef 'none' or 'vault:<id>'");
  }
  if (!passwords) {
    throw new EdgeError(503, "edge_denied", "password book unavailable");
  }
  if (!targetOrigin || !targetOrigin.startsWith("https://")) {
    throw new EdgeError(403, "edge_denied", "vault credentials require an https target origin");
  }
  const entryId = credentialRef.slice("vault:".length).trim();
  const shown = [
    ...passwords.list(undefined),
    ...rooms.flatMap((r) => passwords.list(r)),
  ].find((e) => e.id === entryId);
  if (!shown) {
    throw new EdgeError(404, "edge_not_found", "vault credential entry not found in caller scope");
  }

  // Enforce site binding: entry must explicitly list the target hostname or origin
  const parsed = new URL(targetOrigin);
  const targetHost = parsed.hostname.toLowerCase();
  const targetPort = parsed.port ? Number(parsed.port) : 443;
  const siteMatches = shown.sites.some((s) => {
    const clean = s.trim().toLowerCase();
    if (!clean) return false;
    try {
      const u = new URL(/^[a-z][a-z0-9+.-]*:\/\//.test(clean) ? clean : `https://${clean}`);
      if (u.hostname.toLowerCase() !== targetHost) return false;
      const p = u.port ? Number(u.port) : (u.protocol === "http:" ? 80 : 443);
      return !u.port || p === targetPort;
    } catch {
      return false;
    }
  });
  if (!siteMatches) {
    throw new EdgeError(403, "edge_denied", "vault credential site does not match target origin");
  }

  const revealed = passwords.reveal(entryId);
  const version = `v:${sha256Hex(`${shown.updatedAt}:${shown.account}:${revealed.password}`).slice(0, 16)}`;

  return {
    version,
    revealSecret: () => {
      const fresh = passwords.reveal(entryId);
      const scheme = shown.account ? "basic" : "bearer";
      const authHeader = scheme === "basic"
        ? `Basic ${Buffer.from(`${shown.account}:${fresh.password}`, "utf8").toString("base64")}`
        : `Bearer ${fresh.password}`;
      return {
        label: `vault:${entryId}`,
        value: fresh.password,
        ...(shown.account ? { account: shown.account } : {}),
        authHeader,
      };
    },
  };
}

export class PcProvider {
  constructor(private readonly deps: PcProviderDeps) {}

  async execute(input: {
    readonly capabilityId: string;
    readonly targetOrigin: string | null;
    readonly targetIdentity: string | null;
    readonly params: Record<string, unknown>;
    readonly credentialRef: string;
    readonly expectedCredentialVersion: string;
    readonly rooms?: readonly string[];
    readonly timeoutMs: number;
    readonly signal?: AbortSignal;
  }): Promise<Record<string, unknown>> {
    switch (input.capabilityId) {
      case "pc.system.info":
        return this.runSystemInfo(input.rooms ?? []);
      case "pc.net.diag":
        return this.runNetDiag(input.targetOrigin, input.params, input.timeoutMs);
      case "pc.net.http":
        return this.runNetHttp(input);
      default:
        throw new EdgeError(400, "edge_capability_unavailable", `unsupported PC capability: ${input.capabilityId}`);
    }
  }

  private runSystemInfo(rooms: readonly string[]): Record<string, unknown> {
    const localIps = collectLocalInterfaceIps();
    const rawIfaces = networkInterfaces();
    const interfaces: { name: string; family: string; cidr: string | null; scope: string }[] = [];
    for (const [name, entries] of Object.entries(rawIfaces)) {
      for (const e of entries ?? []) {
        if (e.internal) continue;
        const cls = classifyIp(e.address, new Set());
        interfaces.push({
          name,
          family: String(e.family),
          cidr: e.cidr ?? null,
          scope: cls,
        });
      }
    }

    let disk: { freeBytes: number; totalBytes: number } | null = null;
    try {
      const st = statfsSync(this.deps.home);
      disk = {
        freeBytes: Number(st.bavail) * Number(st.bsize),
        totalBytes: Number(st.blocks) * Number(st.bsize),
      };
    } catch { /* statfs unavailable */ }

    const raw = {
      platform: platform(),
      arch: arch(),
      release: release(),
      uptimeSec: Math.floor(uptime()),
      nodeVersion: process.version,
      activeAddressCount: localIps.size,
      interfaces,
      disk,
    };

    const redactor = new EdgeRedactor({ store: this.deps.redactionStore ?? null, rooms });
    const res = redactor.redactUnknown(raw);
    if (!res.ok) throw new EdgeError(502, res.errorCode);
    return res.value as Record<string, unknown>;
  }

  private async runNetDiag(
    targetOrigin: string | null,
    params: Record<string, unknown>,
    timeoutMs: number,
  ): Promise<Record<string, unknown>> {
    if (!targetOrigin) throw new EdgeError(400, "edge_bad_request", "pc.net.diag requires target origin");
    const reqTimeout = typeof params.timeoutSec === "number" ? Math.min(params.timeoutSec * 1000, timeoutMs) : timeoutMs;
    const rejectUnauthorized = params.rejectUnauthorized !== false;
    const result = await pinnedNetDiag(targetOrigin, {
      ...(this.deps.ssrf ?? {}),
      allowApprovedPrivate: true,
      allowHttp: true,
      timeoutMs: reqTimeout,
      rejectUnauthorized,
    });
    return { ...result };
  }

  private async runNetHttp(input: {
    readonly targetOrigin: string | null;
    readonly targetIdentity: string | null;
    readonly params: Record<string, unknown>;
    readonly credentialRef: string;
    readonly expectedCredentialVersion: string;
    readonly rooms?: readonly string[];
    readonly timeoutMs: number;
    readonly signal?: AbortSignal;
  }): Promise<Record<string, unknown>> {
    if (!input.targetOrigin) throw new EdgeError(400, "edge_bad_request", "pc.net.http requires target origin");
    const method = String(input.params.method ?? "GET").toUpperCase() as "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE";
    if (!["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"].includes(method)) {
      throw new EdgeError(400, "edge_bad_request", "unsupported HTTP method");
    }
    const path = typeof input.params.path === "string" ? input.params.path : "/";
    const body = typeof input.params.body === "string" ? input.params.body : undefined;
    const expectedTlsIdentity = input.targetIdentity ?? (typeof input.params.expectedTlsIdentity === "string" ? input.params.expectedTlsIdentity : null);
    const rejectUnauthorized = input.params.rejectUnauthorized !== false;

    const reqHeaders: Record<string, string> = {};
    if (input.params.headers && typeof input.params.headers === "object" && !Array.isArray(input.params.headers)) {
      for (const [k, v] of Object.entries(input.params.headers as Record<string, unknown>)) {
        const lk = k.toLowerCase();
        // Fixed-slot credential injection only: block caller-supplied Authorization / Cookie / Host overrides (§2.4)
        if (lk === "authorization" || lk === "cookie" || lk === "host" || lk === "proxy-authorization") continue;
        if (typeof v === "string") reqHeaders[k] = v;
      }
    }

    const injectedSecrets: InjectedSecret[] = [];
    if (input.credentialRef !== "none") {
      if (!input.targetOrigin.startsWith("https://")) {
        throw new EdgeError(403, "edge_denied", "plaintext http cannot inject credentials");
      }
      if (!expectedTlsIdentity || !expectedTlsIdentity.startsWith("tls_sha256:")) {
        throw new EdgeError(403, "edge_denied", "credential injection requires tls_sha256 identity pinning");
      }
      const meta = resolveVaultCredentialMeta(this.deps.passwords, input.credentialRef, input.targetOrigin, input.rooms ?? []);
      // Re-verify credential version right before injection (§2.2 #3, #6613)
      if (meta.version !== input.expectedCredentialVersion) {
        throw new EdgeError(409, "edge_stale_epoch", "credential version rotated since approval");
      }
      const secret = meta.revealSecret();
      const authScheme = input.params.authScheme === "bearer" ? "bearer" : input.params.authScheme === "basic" ? "basic" : null;
      reqHeaders["Authorization"] = authScheme === "bearer"
        ? `Bearer ${secret.value}`
        : authScheme === "basic"
          ? `Basic ${Buffer.from(`${secret.account ?? ""}:${secret.value}`, "utf8").toString("base64")}`
          : secret.authHeader;
      injectedSecrets.push({ label: secret.label, value: secret.value, ...(secret.account ? { account: secret.account } : {}) });
    }

    const redactor = new EdgeRedactor({
      secrets: injectedSecrets,
      store: this.deps.redactionStore ?? null,
      rooms: input.rooms ?? [],
      maxBytes: MAX_EDGE_RESULT_BYTES,
    });

    try {
      const resp = await pinnedHttpRequest(
        {
          origin: input.targetOrigin,
          path,
          method,
          headers: reqHeaders,
          ...(body !== undefined ? { body } : {}),
          timeoutMs: input.timeoutMs,
          maxResponseBytes: MAX_EDGE_RESULT_BYTES,
          expectedTlsIdentity,
          rejectUnauthorized,
          ...(input.signal ? { signal: input.signal } : {}),
        },
        {
          ...(this.deps.ssrf ?? {}),
          allowApprovedPrivate: true,
          // Plaintext HTTP allowed only when no credentials are attached (§2.2 #2)
          allowHttp: input.credentialRef === "none",
        },
      );

      const redactedHeaders = redactor.redactHeaders(resp.headers);
      if (!redactedHeaders.ok) throw new EdgeError(502, redactedHeaders.errorCode);

      if (resp.redirectBlocked) {
        // Strip Location header on blocked redirect so no unapproved destination leaks
        delete redactedHeaders.value["location"];
        return {
          status: resp.status,
          headers: redactedHeaders.value,
          body: "",
          connectedIp: resp.connectedIp,
          tlsIdentity: resp.tlsIdentity,
          redirectBlocked: true,
          redactedCount: redactedHeaders.redactedCount,
        };
      }

      const ct = typeof resp.headers["content-type"] === "string"
        ? resp.headers["content-type"]
        : Array.isArray(resp.headers["content-type"]) ? resp.headers["content-type"][0] : undefined;
      const redactedBody = resp.body.byteLength === 0
        ? { ok: true as const, value: "", redactedCount: 0 }
        : redactor.redactBuffer(resp.body, ct);
      if (!redactedBody.ok) throw new EdgeError(502, redactedBody.errorCode);

      return {
        status: resp.status,
        headers: redactedHeaders.value,
        body: redactedBody.value,
        connectedIp: resp.connectedIp,
        tlsIdentity: resp.tlsIdentity,
        redirectBlocked: false,
        redactedCount: redactedHeaders.redactedCount + redactedBody.redactedCount,
      };
    } catch (err) {
      if (err instanceof EdgeError) throw err;
      // Redact any unexpected transport error message so secrets never leak in exceptions (§2.4)
      const msg = err instanceof Error ? err.message : String(err);
      const safe = redactor.redactText(msg);
      throw new EdgeError(502, "edge_internal_error", safe.ok ? safe.value : "edge_withheld");
    }
  }
}

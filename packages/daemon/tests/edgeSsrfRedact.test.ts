import { generateKeyPairSync, randomBytes } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import http from "node:http";
import https from "node:https";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { execFileSync } from "node:child_process";
import { afterEach, describe, expect, it } from "vitest";
import { defaultProtected, isReadDenied, isProtected, terminalProtected } from "../src/core/protected.js";
import { EdgeRedactor } from "../src/edge/redact.js";
import {
  certSha256Identity,
  classifyIp,
  hasAmbiguousIpSpelling,
  normalizeIp,
  parseStructuredTarget,
  pinnedHttpRequest,
  resolveAndVerifyTarget,
} from "../src/edge/ssrf.js";
import { EdgeError } from "../src/edge/types.js";
import { RedactionStore } from "../src/vault/words.js";

function makeSelfSignedCert(cn = "localhost"): { key: string; cert: string; identity: string } {
  const dir = mkdtempSync(join(tmpdir(), "as-edge-cert-"));
  try {
    const keyPath = join(dir, "key.pem");
    const certPath = join(dir, "cert.pem");
    execFileSync("openssl", [
      "req", "-x509", "-newkey", "rsa:2048", "-nodes",
      "-keyout", keyPath, "-out", certPath,
      "-days", "1", "-subj", `/CN=${cn}`,
      "-addext", `subjectAltName=DNS:${cn},IP:127.0.0.1`,
    ], { stdio: "ignore" });
    const key = execFileSync("cat", [keyPath], { encoding: "utf8" });
    const cert = execFileSync("cat", [certPath], { encoding: "utf8" });
    const der = execFileSync("openssl", ["x509", "-in", certPath, "-outform", "DER"]);
    return { key, cert, identity: certSha256Identity(der) };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

describe("Edge SSRF final-dialer guard (§2.3)", () => {
  const servers: (http.Server | https.Server)[] = [];

  afterEach(async () => {
    for (const s of servers.splice(0)) {
      await new Promise<void>((r) => s.close(() => r()));
    }
  });

  it("rejects ambiguous IP spellings, userinfo, and malformed origins/paths", () => {
    for (const bad of ["0177.0.0.1", "0x7f.0.0.1", "127.1", "2130706433", "010.0.0.1"]) {
      expect(hasAmbiguousIpSpelling(bad)).toBe(true);
      expect(() => parseStructuredTarget(`https://${bad}`, "/")).toThrow(EdgeError);
    }
    expect(() => parseStructuredTarget("https://user:pass@example.com", "/")).toThrow(EdgeError);
    expect(() => parseStructuredTarget("https://example.com/path", "/")).toThrow(EdgeError);
    expect(() => parseStructuredTarget("https://example.com", "//evil.test/x")).toThrow(EdgeError);
    expect(() => parseStructuredTarget("http://example.com", "/", { allowHttp: false })).toThrow(EdgeError);

    const ok = parseStructuredTarget("https://Example.COM:8443", "/api/v1/status");
    expect(ok).toEqual({
      scheme: "https",
      hostname: "example.com",
      port: 8443,
      origin: "https://example.com:8443",
      relativePath: "/api/v1/status",
    });
  });

  it("normalizes IPv4-mapped IPv6 and blocks loopback, metadata, multicast, unspecified, and local interfaces", () => {
    expect(normalizeIp("::ffff:127.0.0.1")).toEqual({ ip: "127.0.0.1", family: 4 });
    expect(normalizeIp("::ffff:7f00:1")).toEqual({ ip: "127.0.0.1", family: 4 });

    const local = new Set(["192.168.50.10"]);
    for (const forbidden of [
      "127.0.0.1",
      "::1",
      "::ffff:127.0.0.1",
      "0.0.0.0",
      "::",
      "169.254.169.254",
      "fe80::1",
      "fd00:ec2::254",
      "100.100.100.200",
      "224.0.0.1",
      "ff02::1",
      "192.168.50.10",
    ]) {
      expect(classifyIp(forbidden, local)).toBe("forbidden");
    }
    expect(classifyIp("192.168.50.20", local)).toBe("private_lan");
    expect(classifyIp("10.0.1.5", local)).toBe("private_lan");
    expect(classifyIp("93.184.216.34", local)).toBe("public");
  });

  it("rejects mixed dual-stack DNS containing any forbidden IP with 0 requests to blocked destination", async () => {
    let hits = 0;
    const srv = http.createServer((_req, res) => { hits++; res.end("secret"); });
    servers.push(srv);
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as AddressInfo).port;

    await expect(
      pinnedHttpRequest(
        { origin: `http://dual.example:${port}`, path: "/check", method: "GET" },
        {
          allowHttp: true,
          lookupAll: async () => [
            { address: "93.184.216.34", family: 4 },
            { address: "::ffff:127.0.0.1", family: 6 },
          ],
        },
      ),
    ).rejects.toMatchObject({ code: "edge_ssrf_blocked" });
    expect(hits).toBe(0);
  });

  it("blocks dynamically collected AgentSwitch control ports (e.g., 4714 and dynamic modelGate port) with 0 requests", async () => {
    let hits = 0;
    const controlSrv = http.createServer((_req, res) => { hits++; res.end("control"); });
    servers.push(controlSrv);
    await new Promise<void>((r) => controlSrv.listen(0, "127.0.0.1", r));
    const controlPort = (controlSrv.address() as AddressInfo).port;

    await expect(
      resolveAndVerifyTarget(`https://lan.example:${controlPort}`, "/api", {
        forbiddenPorts: () => [4711, 4713, 4714, controlPort],
        lookupAll: async () => [{ address: "192.168.1.42", family: 4 }],
        allowApprovedPrivate: true,
      }),
    ).rejects.toMatchObject({ code: "edge_ssrf_blocked" });
    expect(hits).toBe(0);
  });

  it("defeats DNS rebinding by pinning verified IP and never re-resolving", async () => {
    let safeHits = 0;
    let evilHits = 0;
    const safeSrv = http.createServer((_req, res) => { safeHits++; res.end("safe-ok"); });
    const evilSrv = http.createServer((_req, res) => { evilHits++; res.end("evil-internal"); });
    servers.push(safeSrv, evilSrv);
    await new Promise<void>((r) => safeSrv.listen(0, "127.0.0.1", r));
    await new Promise<void>((r) => evilSrv.listen(0, "127.0.0.1", r));
    const safePort = (safeSrv.address() as AddressInfo).port;

    let dnsCalls = 0;
    const res = await pinnedHttpRequest(
      { origin: `http://rebind.example:${safePort}`, path: "/data", method: "GET" },
      {
        allowHttp: true,
        testAllowLoopbackHosts: new Set([`127.0.0.1:${safePort}`]),
        lookupAll: async () => {
          dnsCalls++;
          // Even if a second DNS call would return a forbidden address, pinned dial only calls lookupAll once
          return dnsCalls === 1
            ? [{ address: "127.0.0.1", family: 4 }]
            : [{ address: "169.254.169.254", family: 4 }];
        },
      },
    );
    expect(dnsCalls).toBe(1);
    expect(safeHits).toBe(1);
    expect(evilHits).toBe(0);
    expect(res.body.toString("utf8")).toBe("safe-ok");
  });

  it("disables both same-origin and cross-origin 302 redirects (origin max 1, target 0)", async () => {
    let originHits = 0;
    let targetHits = 0;
    const targetSrv = http.createServer((_req, res) => { targetHits++; res.end("redirected"); });
    servers.push(targetSrv);
    await new Promise<void>((r) => targetSrv.listen(0, "127.0.0.1", r));
    const targetPort = (targetSrv.address() as AddressInfo).port;

    const originSrv = http.createServer((req, res) => {
      originHits++;
      const loc = req.url === "/same" ? "/internal-secret" : `http://127.0.0.1:${targetPort}/steal`;
      res.writeHead(302, { Location: loc });
      res.end();
    });
    servers.push(originSrv);
    await new Promise<void>((r) => originSrv.listen(0, "127.0.0.1", r));
    const originPort = (originSrv.address() as AddressInfo).port;

    const r1 = await pinnedHttpRequest(
      { origin: `http://127.0.0.1:${originPort}`, path: "/same", method: "GET" },
      { allowHttp: true, testAllowLoopbackHosts: new Set([`127.0.0.1:${originPort}`]) },
    );
    expect(r1.status).toBe(302);
    expect(r1.redirectBlocked).toBe(true);
    expect(originHits).toBe(1);

    const r2 = await pinnedHttpRequest(
      { origin: `http://127.0.0.1:${originPort}`, path: "/cross", method: "GET" },
      { allowHttp: true, testAllowLoopbackHosts: new Set([`127.0.0.1:${originPort}`]) },
    );
    expect(r2.status).toBe(302);
    expect(r2.redirectBlocked).toBe(true);
    expect(originHits).toBe(2);
    expect(targetHits).toBe(0);
  });

  it("enforces synchronous TLS sha256 identity pinning BEFORE sending HTTP request bytes", async () => {
    const cert = makeSelfSignedCert("localhost");
    let appRequestsReceived = 0;
    const srv = https.createServer({ key: cert.key, cert: cert.cert }, (req, res) => {
      appRequestsReceived++;
      res.end(`auth=${req.headers.authorization ?? "none"}`);
    });
    servers.push(srv);
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as AddressInfo).port;

    // Mismatched fingerprint MUST abort inside TLS handshake -> 0 application requests received!
    await expect(
      pinnedHttpRequest(
        {
          origin: `https://localhost:${port}`,
          path: "/secret",
          method: "GET",
          headers: { Authorization: "Bearer super-secret-token" },
          expectedTlsIdentity: "tls_sha256:" + "0".repeat(64),
          rejectUnauthorized: false,
        },
        {
          testAllowLoopbackHosts: new Set([`127.0.0.1:${port}`]),
          lookupAll: async () => [{ address: "127.0.0.1", family: 4 }],
        },
      ),
    ).rejects.toThrow();
    expect(appRequestsReceived).toBe(0);

    // Matching fingerprint succeeds
    const ok = await pinnedHttpRequest(
      {
        origin: `https://localhost:${port}`,
        path: "/secret",
        method: "GET",
        expectedTlsIdentity: cert.identity,
        rejectUnauthorized: false,
      },
      {
        testAllowLoopbackHosts: new Set([`127.0.0.1:${port}`]),
        lookupAll: async () => [{ address: "127.0.0.1", family: 4 }],
      },
    );
    expect(ok.status).toBe(200);
    expect(ok.tlsIdentity).toBe(cert.identity);
    expect(appRequestsReceived).toBe(1);
  });
});

describe("Daemon TS EdgeRedactor & core/protected.ts (§2.4, §5.1)", () => {
  it("redacts raw, case-variant, URL/hex/base64, Basic auth, 4-char fragments, split chunks, and headers", () => {
    const secret = "MyS3cr3t!Pass#99";
    const account = "admin";
    const redactor = new EdgeRedactor({
      secrets: [{ label: "vault:1", value: secret, account }],
    });

    const basic = Buffer.from(`${account}:${secret}`).toString("base64");
    const hex = Buffer.from(secret).toString("hex");
    const pct = encodeURIComponent(secret);
    const payload = [
      `raw=${secret}`,
      `lower=${secret.toLowerCase()}`,
      `pct=${pct}`,
      `hex=${hex}`,
      `basic=${basic}`,
      `frag=${secret.slice(2, 6)}`,
    ].join(" | ");

    const out = redactor.redactText(payload);
    expect(out.ok).toBe(true);
    if (out.ok) {
      expect(out.value).not.toContain(secret);
      expect(out.value).not.toContain(secret.toLowerCase());
      expect(out.value).not.toContain(pct);
      expect(out.value).not.toContain(hex);
      expect(out.value).not.toContain(basic);
      expect(out.value).not.toContain(secret.slice(2, 6));
      expect(out.redactedCount).toBeGreaterThanOrEqual(6);
    }

    // Secret split across chunks is still caught
    const chunked = redactor.redactChunks(["prefix ", secret.slice(0, 7), secret.slice(7), " suffix"]);
    expect(chunked.ok).toBe(true);
    if (chunked.ok) expect(chunked.value).not.toContain(secret);

    // Header whose name contains the secret is dropped; value is scrubbed
    const hdr = redactor.redactHeaders({
      [`x-leak-${secret.slice(0, 5)}`]: "oops",
      "x-echo": `token=${secret}`,
    });
    expect(hdr.ok).toBe(true);
    if (hdr.ok) {
      expect(Object.keys(hdr.value)).toEqual(["x-echo"]);
      expect(hdr.value["x-echo"]).not.toContain(secret);
    }
  });

  it("fails closed (edge_withheld) on oversize or binary response with injected credentials", () => {
    const redactor = new EdgeRedactor({
      secrets: [{ label: "vault:1", value: "TopSecretValue123" }],
      maxBytes: 1024,
    });
    expect(redactor.redactText("a".repeat(2000))).toEqual({ ok: false, withheld: true, errorCode: "edge_withheld" });
    expect(redactor.redactBuffer(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x00]), "image/png")).toEqual({
      ok: false,
      withheld: true,
      errorCode: "edge_withheld",
    });
  });

  it("consumes RedactionStore global and room words + regex patterns", () => {
    const home = mkdtempSync(join(tmpdir(), "as-edge-words-"));
    try {
      const store = new RedactionStore(home, [randomBytes(32)]);
      store.add({ value: "InternalCorpSecret" });
      store.add({ value: "PROJ-[0-9]{4}", regex: true });
      const redactor = new EdgeRedactor({ store });
      const out = redactor.redactText("Leaked InternalCorpSecret for ticket PROJ-4821");
      expect(out.ok).toBe(true);
      if (out.ok) {
        expect(out.value).not.toContain("InternalCorpSecret");
        expect(out.value).not.toContain("PROJ-4821");
      }
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });

  it("protects $AGENTSWITCH_HOME/edge and $AGENTSWITCH_HOME/plugins in both terminalProtected and defaultProtected", () => {
    const home = "/tmp/as-prot-test-home";
    const env = { ...process.env, AGENTSWITCH_HOME: home };
    const tp = terminalProtected(env);
    const dp = defaultProtected(env);

    for (const p of [join(home, "edge", "results", "ejob_1.json"), join(home, "plugins", "registry.json")]) {
      expect(isReadDenied(p, "/", tp)).toBe(true);
      expect(isProtected(p, "/", tp)).toBe(true);
      expect(isReadDenied(p, "/", dp)).toBe(true);
      expect(isProtected(p, "/", dp)).toBe(true);
    }
  });
});

// Keep unused import check satisfied
void generateKeyPairSync;

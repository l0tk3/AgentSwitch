/** Comprehensive Edge v1b reverse jump-host tunnel audit & lifecycle test suite.
 *  Covers Edge-v1b-Contract-7846.md (Rev 5) §4.4 #1–#7, #7848, #7895, #7896, #7899, #7900, #7907, #7911, #7912, #7919, #7920. */

import { spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { mkdtempSync, readdirSync, readFileSync, rmSync, statSync } from "node:fs";
import http from "node:http";
import https from "node:https";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import type { Duplex } from "node:stream";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it } from "vitest";
import { ensureLocalToken, LocalAuth } from "../src/api/localAuth.js";
import { buildDaemon, defaultConfig, listenLocal, startRemote, type Daemon } from "../src/daemon.js";
import { EDGE_TOOLS } from "../src/edge/tools.js";
import {
  createDefaultTunnelBootClock,
  DEFAULT_LOCAL_HANDSHAKE_TIMEOUT_MS,
  EdgeTunnelManager,
  parseLibuvVersion,
  validatePrivateDnsServer,
  validateTunnelTarget,
  type TunnelBootClock,
} from "../src/edge/tunnels.js";
import {
  decodeMuxFrame,
  encodeMuxFrame,
  encodeWsFrame,
  MUX_TYPE,
  RST_REASON,
  type MuxFrame,
} from "../src/edge/wsMux.js";
import { registerDevice } from "../src/remote/devices.js";
import { remoteRuntime } from "../src/remote/runtime.js";
import type { RemoteListener } from "../src/remote/server.js";
import type { Launcher } from "../src/terminals/host.js";
import { agentLauncher, EDGE_CLI_SCRIPT } from "../src/terminals/launch.js";

function collectAllFiles(dir: string): string[] {
  const out: string[] = [];
  for (const entry of readdirSync(dir)) {
    const full = join(dir, entry);
    try {
      const st = statSync(full);
      if (st.isDirectory()) out.push(...collectAllFiles(full));
      else if (st.isFile()) out.push(full);
    } catch { /* ignore transient files */ }
  }
  return out;
}

const HERE = dirname(fileURLToPath(import.meta.url));
const TARGETS = resolve(HERE, "..", "config", "targets.yaml");
const EDGE_CLI_SRC = resolve(HERE, "..", "src", "terminals", "edgeCli.ts");

function fakeLauncher(): { readonly launcher: Launcher; readonly hookTokens: Map<string, string> } {
  const hookTokens = new Map<string, string>();
  const launcher: Launcher = (req) => {
    hookTokens.set(req.id, req.hookToken);
    return {
      file: process.execPath,
      args: ["-e", "setInterval(() => {}, 1000)"],
      env: {
        PATH: process.env.PATH ?? "",
        AGENTSWITCH_TERMINAL_ID: req.id,
        AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:4711",
        AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken,
      },
      hooks: false,
    };
  };
  return { launcher, hookTokens };
}

/** Client-side RFC 6455 binary WebSocket harness for mock Phone over real TLS `startRemote`. */
class MockPhoneWs {
  private buf = Buffer.alloc(0);
  readonly receivedFrames: MuxFrame[] = [];
  readonly receivedWsClose: Array<{ code: number; reason: string }> = [];
  readonly receivedWsPongs: Buffer[] = [];
  private readonly frameWaiters: Array<(f: MuxFrame) => void> = [];
  private readonly closeWaiters: Array<() => void> = [];
  closed = false;

  constructor(readonly socket: Duplex, head: Buffer) {
    socket.on("data", (chunk: Buffer) => this.ingest(chunk));
    socket.on("close", () => {
      this.closed = true;
      for (const fn of this.closeWaiters.splice(0)) fn();
    });
    socket.on("error", () => {
      this.closed = true;
      for (const fn of this.closeWaiters.splice(0)) fn();
    });
    if (head.length > 0) this.ingest(head);
    socket.resume();
  }

  private ingest(chunk: Buffer): void {
    this.buf = this.buf.length === 0 ? Buffer.from(chunk) : Buffer.concat([this.buf, chunk]);
    while (this.buf.length >= 2) {
      const b0 = this.buf[0]!;
      const b1 = this.buf[1]!;
      const opcode = b0 & 0x0f;
      let len = b1 & 0x7f;
      let off = 2;
      if (len === 126) {
        if (this.buf.length < 4) return;
        len = this.buf.readUInt16BE(2);
        off = 4;
      } else if (len === 127) {
        if (this.buf.length < 10) return;
        len = Number(this.buf.readBigUInt64BE(2));
        off = 10;
      }
      if (this.buf.length < off + len) return;
      const payload = Buffer.from(this.buf.subarray(off, off + len));
      this.buf = this.buf.subarray(off + len);
      if (opcode === 0x08) {
        const code = payload.length >= 2 ? payload.readUInt16BE(0) : 1000;
        const reason = payload.length > 2 ? payload.subarray(2).toString("utf8") : "";
        this.receivedWsClose.push({ code, reason });
      } else if (opcode === 0x0a) {
        this.receivedWsPongs.push(payload);
      } else if (opcode === 0x02) {
        const frame = decodeMuxFrame(payload);
        if (frame) {
          this.receivedFrames.push(frame);
          for (const fn of this.frameWaiters.splice(0)) fn(frame);
        }
      }
    }
  }

  sendRaw(buf: Buffer): void {
    this.socket.write(buf);
  }

  sendMux(type: MuxFrame["type"], streamId: number, payload: Buffer = Buffer.alloc(0)): void {
    const mux = encodeMuxFrame(type, streamId, payload);
    const mask = randomBytes(4);
    this.socket.write(encodeWsFrame(0x02, mux, mask));
  }

  sendJson(type: MuxFrame["type"], streamId: number, body: Record<string, unknown>): void {
    this.sendMux(type, streamId, Buffer.from(JSON.stringify(body), "utf8"));
  }

  sendWindow(streamId: number, delta: number): void {
    const b = Buffer.allocUnsafe(4);
    b.writeUInt32BE(delta >>> 0, 0);
    this.sendMux(MUX_TYPE.WINDOW, streamId, b);
  }

  sendRst(streamId: number, reason: number): void {
    this.sendMux(MUX_TYPE.RST, streamId, Buffer.from([reason]));
  }

  sendWsPing(payload: Buffer): void {
    this.socket.write(encodeWsFrame(0x09, payload, randomBytes(4)));
  }

  waitForFrame(pred: (f: MuxFrame) => boolean, timeoutMs = 4000): Promise<MuxFrame> {
    const existing = this.receivedFrames.find(pred);
    if (existing) return Promise.resolve(existing);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("timed out waiting for mux frame")), timeoutMs);
      const check = () => {
        const found = this.receivedFrames.find(pred);
        if (found) {
          clearTimeout(timer);
          resolve(found);
          return;
        }
        this.frameWaiters.push(check);
      };
      this.frameWaiters.push(check);
    });
  }

  waitForClose(timeoutMs = 4000): Promise<void> {
    if (this.closed) return Promise.resolve();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("timed out waiting for ws close")), timeoutMs);
      this.closeWaiters.push(() => { clearTimeout(timer); resolve(); });
    });
  }

  destroy(): void {
    try { this.socket.destroy(); } catch { /* ignore */ }
  }
}

function connectRemoteWs(
  port: number,
  path: string,
  headers: Record<string, string>,
  earlyClientBytes?: Buffer,
): Promise<{ readonly status: number; readonly ws?: MockPhoneWs; readonly body?: string }> {
  return new Promise((resolve, reject) => {
    const wsKey = randomBytes(16).toString("base64");
    const req = https.request({
      host: "127.0.0.1",
      port,
      path,
      method: "GET",
      rejectUnauthorized: false,
      headers: {
        Connection: "Upgrade",
        Upgrade: "websocket",
        "Sec-WebSocket-Version": "13",
        "Sec-WebSocket-Key": wsKey,
        ...headers,
      },
    });
    req.on("upgrade", (_res, socket, head) => {
      const ws = new MockPhoneWs(socket, head);
      if (earlyClientBytes) ws.sendRaw(earlyClientBytes);
      resolve({ status: 101, ws });
    });
    req.on("response", (res) => {
      const parts: Buffer[] = [];
      res.on("data", (c: Buffer) => parts.push(c));
      res.on("end", () => resolve({ status: res.statusCode ?? 0, body: Buffer.concat(parts).toString("utf8") }));
    });
    req.on("error", reject);
    req.end();
  });
}

function connectLocalStream(
  port: number,
  headers: Record<string, string>,
  path = "/terminals/edge/tunnel-stream",
): Promise<{ readonly status: number; readonly socket?: Duplex; readonly head?: Buffer; readonly resHeaders?: http.IncomingHttpHeaders; readonly body?: string }> {
  return new Promise((resolve, reject) => {
    const req = http.request({
      host: "127.0.0.1",
      port,
      path,
      method: "GET",
      agent: false,
      headers: {
        Connection: "Upgrade",
        Upgrade: "agentswitch-edge-stream",
        ...headers,
      },
    });
    req.on("upgrade", (res, socket, head) => {
      resolve({ status: 101, socket, head, resHeaders: res.headers });
    });
    req.on("response", (res) => {
      const parts: Buffer[] = [];
      res.on("data", (c: Buffer) => parts.push(c));
      res.on("end", () => resolve({ status: res.statusCode ?? 0, resHeaders: res.headers, body: Buffer.concat(parts).toString("utf8") }));
    });
    req.on("error", reject);
    req.end();
  });
}

function remotePost(port: number, path: string, token: string, body: Record<string, unknown>): Promise<{ readonly status: number; readonly body: Record<string, unknown> }> {
  return new Promise((resolve, reject) => {
    const text = JSON.stringify(body);
    const req = https.request({
      host: "127.0.0.1",
      port,
      path,
      method: "POST",
      rejectUnauthorized: false,
      headers: {
        "content-type": "application/json",
        "content-length": String(Buffer.byteLength(text)),
        authorization: `Bearer ${token}`,
      },
    }, (res) => {
      const parts: Buffer[] = [];
      res.on("data", (c: Buffer) => parts.push(c));
      res.on("end", () => {
        const raw = Buffer.concat(parts).toString("utf8");
        resolve({ status: res.statusCode ?? 0, body: raw ? JSON.parse(raw) as Record<string, unknown> : {} });
      });
    });
    req.on("error", reject);
    req.end(text);
  });
}

function localReq(port: number, method: string, path: string, headers: Record<string, string>, body?: Record<string, unknown>): Promise<{ readonly status: number; readonly body: Record<string, unknown>; readonly raw: string }> {
  return new Promise((resolve, reject) => {
    const text = body ? JSON.stringify(body) : "";
    const req = http.request({
      host: "127.0.0.1",
      port,
      path,
      method,
      agent: false,
      headers: {
        ...(body ? { "content-type": "application/json", "content-length": String(Buffer.byteLength(text)) } : {}),
        ...headers,
      },
    }, (res) => {
      const parts: Buffer[] = [];
      res.on("data", (c: Buffer) => parts.push(c));
      res.on("end", () => {
        const raw = Buffer.concat(parts).toString("utf8");
        let parsed: Record<string, unknown> = {};
        try { parsed = raw ? JSON.parse(raw) as Record<string, unknown> : {}; } catch { /* ignore */ }
        resolve({ status: res.statusCode ?? 0, body: parsed, raw });
      });
    });
    req.on("error", reject);
    if (text) req.end(text);
    else req.end();
  });
}

type Harness = {
  readonly home: string;
  readonly daemon: Daemon;
  readonly localServer: ReturnType<typeof listenLocal>;
  readonly localPort: number;
  readonly localToken: string;
  readonly remoteListener: RemoteListener;
  readonly remotePort: number;
  readonly phoneId: string;
  readonly phoneToken: string;
  readonly pairingEpoch: string;
  readonly sseEvents: Array<{ readonly event: string; readonly data: Record<string, unknown> }>;
  readonly termA: { readonly id: string; readonly token: string };
  readonly termB: { readonly id: string; readonly token: string };
  readonly fake: ReturnType<typeof fakeLauncher>;
  readonly clockState: { bootMs: number; wallMs: number; failBoot: boolean };
  readonly close: () => Promise<void>;
};

const activeHarnesses: Harness[] = [];

async function makeHarness(opts?: {
  readonly limits?: NonNullable<Parameters<typeof buildDaemon>[1]>["edgeTunnelLimits"];
  readonly unsupportedClock?: boolean;
}): Promise<Harness> {
  const home = mkdtempSync(join(tmpdir(), "as-edge-v1b-"));
  const fake = fakeLauncher();
  const clockState = { bootMs: 1_000_000, wallMs: 1_770_000_000_000, failBoot: false };
  const clock: TunnelBootClock = {
    supported: !opts?.unsupportedClock,
    bootMonoMs: () => {
      if (clockState.failBoot) throw new Error("clock failed");
      return clockState.bootMs;
    },
    wallMs: () => clockState.wallMs,
  };

  const remote = remoteRuntime({ home, port: 0, name: "TestMac", gate: () => null });
  const cfg = {
    ...defaultConfig({ AGENTSWITCH_HOME: home, AGENTSWITCH_TARGETS: TARGETS, AGENTSWITCH_SESSIONS: "0", AGENTSWITCH_BROWSER_HOST: "0", AGENTSWITCH_LEFTOVERS: "0" }),
    port: 0,
    remote: { port: 0, name: "TestMac" },
    terminals: true,
    watchSessions: false,
    browserHost: false,
    taskFolders: false,
    leftovers: false,
    forgetLogins: false,
    modelOffers: false,
  };
  const daemon = buildDaemon(cfg, {
    remote,
    terminalLauncher: fake.launcher,
    terminalElsewhere: async () => null,
    edgeTunnelClock: clock,
    ...(opts?.limits ? { edgeTunnelLimits: opts.limits } : {}),
  });

  const localToken = ensureLocalToken(home);
  const auth = new LocalAuth(localToken);
  const localServer = listenLocal(daemon, 0, undefined, auth);
  await new Promise<void>((r) => localServer.once("listening", r));
  const localPort = (localServer.address() as AddressInfo).port;
  daemon.setLocalPort(localPort);

  const remoteListener = await startRemote(daemon, remote, "127.0.0.1");
  const remotePort = remoteListener.port;

  // Pair a phone device & attach in-memory SSE listener
  const { device: phone, token: phoneToken } = registerDevice(daemon.devices, { name: "TestPhone", platform: "ios", role: "phone" });
  daemon.edge.registerMobileProvider({
    deviceId: phone.id,
    deviceName: phone.name,
    platform: "ios",
    capabilities: [],
    canAcceptNewJob: true,
    networkEpoch: "net-epoch-1",
  });
  const sseEvents: Array<{ readonly event: string; readonly data: Record<string, unknown> }> = [];
  const attached = daemon.edge.attachDeviceStream({
    deviceId: phone.id,
    afterSeq: 0,
    send: (event, data) => {
      sseEvents.push({ event, data: (data && typeof data === "object" ? data as Record<string, unknown> : {}) });
    },
    close: () => {},
  });

  // Spawn two managed terminals A and B
  const mkTerm = async (name: string) => {
    const res = await localReq(localPort, "POST", "/terminals", { authorization: `Bearer ${localToken}` }, {
      harness: "claude-code",
      cwd: home,
      mode: "manual",
      name,
    });
    expect(res.status).toBe(201);
    const id = (res.body.terminal as { id: string }).id;
    const token = fake.hookTokens.get(id) ?? "";
    expect(token.length).toBeGreaterThan(10);
    return { id, token };
  };
  const termA = await mkTerm("TermA");
  const termB = await mkTerm("TermB");

  const harness: Harness = {
    home,
    daemon,
    localServer,
    localPort,
    localToken,
    remoteListener,
    remotePort,
    phoneId: phone.id,
    phoneToken,
    pairingEpoch: attached.pairingEpoch,
    sseEvents,
    termA,
    termB,
    fake,
    clockState,
    close: async () => {
      attached.detach();
      await new Promise<void>((r) => localServer.close(() => r()));
      await remoteListener.close();
      daemon.close();
      rmSync(home, { recursive: true, force: true });
    },
  };
  activeHarnesses.push(harness);
  return harness;
}

async function openAndActivateTunnel(h: Harness, term: { id: string; token: string }, opts?: { ttlSec?: number; idleTimeoutSec?: number; dnsServer?: string }): Promise<{ readonly tunnelId: string; readonly attachToken: string; readonly ws: MockPhoneWs }> {
  const openRes = await localReq(h.localPort, "POST", "/terminals/edge", {
    authorization: `Bearer ${term.token}`,
    "x-agentswitch-terminal": term.id,
  }, {
    tool: "edge_tunnel",
    args: {
      action: "open",
      providerId: `device:${h.phoneId}`,
      waitSec: 0,
      ...(opts?.ttlSec !== undefined ? { ttlSec: opts.ttlSec } : {}),
      ...(opts?.idleTimeoutSec !== undefined ? { idleTimeoutSec: opts.idleTimeoutSec } : {}),
      ...(opts?.dnsServer !== undefined ? { dnsServer: opts.dnsServer } : {}),
    },
  });
  expect(openRes.status).toBe(200);
  expect(openRes.body.isError).toBeUndefined();
  const info = JSON.parse(openRes.body.text as string) as Record<string, unknown>;
  expect(info.state).toBe("pending_approval");
  const tunnelId = info.tunnelId as string;

  const acc = await remotePost(h.remotePort, `/edge/tunnels/${tunnelId}/accept`, h.phoneToken, {
    decision: "approve",
    pairingEpoch: h.pairingEpoch,
    networkEpoch: "net-epoch-1",
    allowedSubnet: "192.168.31.0/24",
  });
  expect(acc.status).toBe(200);
  const attachToken = acc.body.attachToken as string;
  expect(typeof attachToken).toBe("string");
  expect(attachToken.length).toBeGreaterThan(20);

  const up = await connectRemoteWs(h.remotePort, "/edge/tunnel/ws", {
    authorization: `Bearer ${h.phoneToken}`,
    "x-edge-tunnel-id": tunnelId,
    "x-edge-tunnel-token": attachToken,
    "x-edge-pairing-epoch": h.pairingEpoch,
    "x-edge-network-epoch": "net-epoch-1",
  });
  expect(up.status).toBe(101);
  return { tunnelId, attachToken, ws: up.ws! };
}

afterEach(async () => {
  for (const h of activeHarnesses.splice(0)) {
    await h.close();
  }
});

describe("Edge v1b reverse jump-host tunnel audit suite (Rev 5 §4.4)", () => {
  it("#1 explicit approval gate: default OFF, deny never activates, Stop never auto-reopens, caller abort vs normal waitSec", async () => {
    const h = await makeHarness();

    // 1. Default OFF: open waits/returns pending_approval (never auto-activates)
    const openRes = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, {
      tool: "edge_tunnel",
      args: { action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 },
    });
    expect(openRes.status).toBe(200);
    const info = JSON.parse(openRes.body.text as string) as Record<string, unknown>;
    expect(info.state).toBe("pending_approval");
    const tunnelId = info.tunnelId as string;

    // Phone denies with networkEpoch: null (Wi-Fi lost/unavailable; #7946 D1) -> 200 closed, no attachToken, never activates
    const deny = await remotePost(h.remotePort, `/edge/tunnels/${tunnelId}/accept`, h.phoneToken, {
      decision: "deny",
      errorCode: "edge_wifi_unavailable",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: null,
      allowedSubnet: null,
    });
    expect(deny.status).toBe(200);
    expect(deny.body.state).toBe("closed");
    expect(deny.body.attachToken).toBeUndefined();
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);

    // Non-private allowedSubnet on approve (e.g. 8.8.8.0/24 or 127.0.0.0/8) MUST be rejected with 400 (#7946 D3)
    const openBadSub = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tool: "edge_tunnel", args: { action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 } });
    const badSubId = (JSON.parse(openBadSub.body.text as string) as { tunnelId: string }).tunnelId;
    for (const badCidr of ["8.8.8.0/24", "127.0.0.0/8", "169.254.0.0/16", "198.18.0.0/15"]) {
      const badAcc = await remotePost(h.remotePort, `/edge/tunnels/${badSubId}/accept`, h.phoneToken, {
        decision: "approve",
        pairingEpoch: h.pairingEpoch,
        networkEpoch: "net-epoch-1",
        allowedSubnet: badCidr,
      });
      expect(badAcc.status).toBe(400);
    }
    await remotePost(h.remotePort, `/edge/tunnels/${badSubId}/close`, h.phoneToken, { reason: "cleanup" });

    // Local server enforces 5s request-header handshake guard (#7946 D3)
    expect((h.localServer as unknown as { headersTimeout?: number }).headersTimeout).toBe(DEFAULT_LOCAL_HANDSHAKE_TIMEOUT_MS);

    // Cross-platform idleTimeoutSec <= ttlSec alignment (#7949 / #7952):
    // Explicit idleTimeoutSec > ttlSec rejected (400 edge_bad_request); omitted idleTimeoutSec clamps default to min(180, ttlSec)
    const badIdle = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tool: "edge_tunnel", args: { action: "open", providerId: `device:${h.phoneId}`, ttlSec: 60, idleTimeoutSec: 120, waitSec: 0 } });
    expect(badIdle.body.isError).toBe(true);
    expect(badIdle.body.text).toContain("edge_bad_request");

    const clampedOpen = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tool: "edge_tunnel", args: { action: "open", providerId: `device:${h.phoneId}`, ttlSec: 60, waitSec: 0 } });
    expect(clampedOpen.status).toBe(200);
    expect(clampedOpen.body.isError).toBeUndefined();
    const clampedInfo = JSON.parse(clampedOpen.body.text as string) as { tunnelId: string; idleTimeoutSec: number };
    expect(clampedInfo.idleTimeoutSec).toBe(60);
    await remotePost(h.remotePort, `/edge/tunnels/${clampedInfo.tunnelId}/close`, h.phoneToken, { reason: "cleanup" });

    // 2. Active tunnel -> Phone Stop closes immediately and NEVER auto-reopens
    const { tunnelId: t2, ws } = await openAndActivateTunnel(h, h.termA);
    const stopRes = await remotePost(h.remotePort, `/edge/tunnels/${t2}/close`, h.phoneToken, { reason: "user_stopped" });
    expect(stopRes.status).toBe(200);
    await ws.waitForClose();
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);
    expect(h.daemon.edgeTunnels.activeTimerCount()).toBe(0);

    // 3. True caller abort UNCONDITIONALLY cancels pending_approval; late /accept MUST fail (404/409)
    const ac = new AbortController();
    const pendingPromise = h.daemon.edgeTunnels.openTunnel({
      providerId: `device:${h.phoneId}`,
      ownerTerminalId: h.termA.id,
      ownerSessionEpoch: h.daemon.terminals!.get(h.termA.id)!.agentSessionId ?? `term:${h.termA.id}:${h.daemon.terminals!.get(h.termA.id)!.createdAt}`,
      waitSec: 15,
      signal: ac.signal,
    });
    // Wait until SSE tunnel_open_requested arrives
    await new Promise((r) => setTimeout(r, 20));
    const lastReq = [...h.sseEvents].reverse().find((e) => e.event === "tunnel_open_requested");
    expect(lastReq).toBeDefined();
    const abortedId = lastReq!.data.tunnelId as string;

    ac.abort();
    await expect(pendingPromise).rejects.toMatchObject({ code: "edge_canceled" });
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);

    const lateAccept = await remotePost(h.remotePort, `/edge/tunnels/${abortedId}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      allowedSubnet: "192.168.31.0/24",
    });
    expect([404, 409]).toContain(lateAccept.status);
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);
  });

  it("#2a non-disclosure across all 4 token classes & zero plaintext secret routes / zero SQLite persistence", async () => {
    const h = await makeHarness();
    const { tunnelId, attachToken, ws } = await openAndActivateTunnel(h, h.termA);

    // No /terminals/edge/tunnel-env route exists
    const envRoute = await localReq(h.localPort, "POST", "/terminals/edge/tunnel-env", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tunnelId });
    expect([401, 404]).toContain(envRoute.status);

    // Check product-controlled outputs (status, admin tunnels, providers, grants, pending, SSE, audit) & ALL files under home (incl. WAL/SHM)
    const statusRes = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tool: "edge_tunnel", args: { action: "status", tunnelId } });
    expect(statusRes.status).toBe(200);

    const adminList = await localReq(h.localPort, "GET", "/edge/tunnels", { authorization: `Bearer ${h.localToken}` });
    const providersList = await localReq(h.localPort, "GET", "/edge/providers", { authorization: `Bearer ${h.localToken}` });
    const grantsList = await localReq(h.localPort, "GET", "/edge/grants", { authorization: `Bearer ${h.localToken}` });
    const pendingList = await localReq(h.localPort, "GET", "/edge/admin/pending", { authorization: `Bearer ${h.localToken}` });
    const settingsExport = await localReq(h.localPort, "GET", "/edge/settings", { authorization: `Bearer ${h.localToken}` });
    const devicesExport = await localReq(h.localPort, "GET", "/edge/devices", { authorization: `Bearer ${h.localToken}` });
    const liveExport = await localReq(h.localPort, "GET", "/live", { authorization: `Bearer ${h.localToken}` });
    const remoteInfoExport = await localReq(h.localPort, "GET", "/remote/info", { authorization: `Bearer ${h.localToken}` });
    expect(adminList.status).toBe(200);
    expect(providersList.status).toBe(200);

    const auditRows = h.daemon.edge.store.listAudit(100);
    const allProductOutputs = JSON.stringify({
      status: statusRes.body,
      adminList: adminList.body,
      providersList: providersList.body,
      grantsList: grantsList.body,
      pendingList: pendingList.body,
      settingsExport: settingsExport.body,
      devicesExport: devicesExport.body,
      liveExport: liveExport.body,
      remoteInfoExport: remoteInfoExport.body,
      sseEvents: h.sseEvents,
      auditRows,
    });

    // ALL 4 canary secrets MUST NOT appear in product-controlled outputs or SQLite/WAL/log storage (excludes `local-token` file itself)
    const checkAllDiskFiles = () => {
      for (const filePath of collectAllFiles(h.home)) {
        if (filePath.endsWith("/local-token")) continue;
        const content = readFileSync(filePath).toString("latin1");
        for (const secret of [attachToken, h.phoneToken, h.localToken, h.termA.token]) {
          expect(content, `secret leaked into ${filePath}`).not.toContain(secret);
        }
      }
    };
    for (const secret of [attachToken, h.phoneToken, h.localToken, h.termA.token]) {
      expect(allProductOutputs).not.toContain(secret);
    }
    checkAllDiskFiles();
    // No tunnel_open_requested persisted to edge_events table
    const persistedEvents = h.daemon.edge.store.listEventsAfter(h.phoneId, h.pairingEpoch, 0).events;
    expect(persistedEvents.some((e) => e.eventType.startsWith("tunnel_"))).toBe(false);

    // Single-use attachToken replay MUST fail
    const replay = await connectRemoteWs(h.remotePort, "/edge/tunnel/ws", {
      authorization: `Bearer ${h.phoneToken}`,
      "x-edge-tunnel-id": tunnelId,
      "x-edge-tunnel-token": attachToken,
      "x-edge-pairing-epoch": h.pairingEpoch,
      "x-edge-network-epoch": "net-epoch-1",
    });
    expect(replay.status).toBe(409);

    // Verify ACTUAL `agentLauncher` product launch plan (`plan.args` + `plan.env` checked in parent; ONLY SHA-256 digests passed to child/grandchild probes — NEVER raw tokens in argv; #7941 ①, #7954 ①)
    const prodLauncher = agentLauncher({
      binaries: { "claude-code": process.execPath },
      hookUrl: () => `http://127.0.0.1:${h.localPort}`,
      stateDir: join(h.home, "terminals"),
      roomFiles: join(h.home, "room-files"),
      edgeCliScript: EDGE_CLI_SCRIPT,
    });
    const plan = prodLauncher({
      id: h.termA.id,
      harness: "claude-code",
      cwd: h.home,
      mode: "manual",
      hookToken: h.termA.token,
    });
    expect(plan.env.AGENTSWITCH_EDGE_CLI).toBe(EDGE_CLI_SCRIPT);
    const planArgsText = JSON.stringify(plan.args);
    const planEnvText = JSON.stringify(plan.env);
    for (const highPriv of [attachToken, h.phoneToken, h.localToken]) {
      expect(planArgsText).not.toContain(highPriv);
      expect(planEnvText).not.toContain(highPriv);
    }
    expect(planArgsText).not.toContain(h.termA.token);

    const sha256 = (s: string) => createHash("sha256").update(s, "utf8").digest("hex");
    const secretDigests = [attachToken, h.phoneToken, h.localToken].map(sha256);
    const checkSelfSrc = [
      "const { createHash } = require('node:crypto');",
      "const digests = new Set(JSON.parse(process.argv[1]));",
      "const h = (s) => createHash('sha256').update(s, 'utf8').digest('hex');",
      "const hits = (vals) => vals.some((raw) => {",
      "  if (typeof raw !== 'string' || !raw) return false;",
      "  if (digests.has(h(raw))) return true;",
      "  return raw.split(/[\\s=/:@?,;&'\"`]+/).some((part) => part.length >= 16 && digests.has(h(part)));",
      "});",
      "const leaked = hits([...Object.keys(process.env), ...Object.values(process.env), ...process.argv.slice(2)]);",
    ].join("\n");
    const grandScript = `${checkSelfSrc}\nconsole.log(JSON.stringify({ grandLeaked: leaked }));`;
    const probeScript = [
      checkSelfSrc,
      "const { execFileSync } = require('node:child_process');",
      `const grandOut = execFileSync(process.execPath, ['-e', ${JSON.stringify(grandScript)}, process.argv[1]], { encoding: 'utf8' });`,
      "console.log(JSON.stringify({ childLeaked: leaked, ...JSON.parse(grandOut.trim()) }));",
    ].join("\n");
    const probeChild = await new Promise<{ stdout: string; stderr: string; code: number | null }>((resolveRes) => {
      const child = spawn(process.execPath, ["-e", probeScript, JSON.stringify(secretDigests)], {
        // Strictly isolated synthetic env from real agentLauncher (ZERO host process.env passthrough, ZERO raw tokens in argv)
        env: { PATH: process.env.PATH ?? "", ...plan.env },
      });
      let out = "";
      let err = "";
      child.stdout.on("data", (d: Buffer) => { out += d.toString("utf8"); });
      child.stderr.on("data", (d: Buffer) => { err += d.toString("utf8"); });
      child.on("close", (code) => resolveRes({ stdout: out, stderr: err, code }));
    });
    expect(probeChild.code).toBe(0);
    expect(JSON.parse(probeChild.stdout.trim())).toEqual({ childLeaked: false, grandLeaked: false });
    expect(probeChild.stderr).toBe("");

    ws.destroy();
    await ws.waitForClose();

    // Close daemon and re-scan ALL persisted files BOTH after first close AND after cold-start daemon reopen+close (#7941 ①, #7954 ①)
    await new Promise<void>((r) => h.localServer.close(() => r()));
    await h.remoteListener.close();
    h.daemon.close();
    checkAllDiskFiles();
    const coldDaemon = buildDaemon(
      { ...defaultConfig({ AGENTSWITCH_HOME: h.home, AGENTSWITCH_TARGETS: TARGETS, AGENTSWITCH_SESSIONS: "0", AGENTSWITCH_BROWSER_HOST: "0", AGENTSWITCH_LEFTOVERS: "0" }), port: 0, terminals: false, watchSessions: false, browserHost: false, taskFolders: false, leftovers: false, forgetLogins: false, modelOffers: false },
      { remote: null },
    );
    expect(coldDaemon.edgeTunnels.activeTunnelCount()).toBe(0);
    coldDaemon.close();
    checkAllDiskFiles();
    // Remove harness from afterEach cleanup since we already closed its servers/daemon cleanly
    const idx = activeHarnesses.indexOf(h);
    if (idx >= 0) activeHarnesses.splice(idx, 1);
    rmSync(h.home, { recursive: true, force: true });
  });

  it("#2b & #3 ownership, cross-terminal isolation, live-terminal session-switch & disable->reenable rejection, exited-terminal full-token invalidation, sibling unaffected", async () => {
    const h = await makeHarness();
    // Bind Terminal A to `sess-1` BEFORE opening tA so A -> B -> A genuinely tests same-session-ID return (#7954 ②)
    await h.daemon.terminals!.hook(h.termA.id, h.termA.token, { event: "SessionStart", payload: { session_id: "sess-1" } });
    expect(h.daemon.terminals!.get(h.termA.id)?.agentSessionId).toBe("sess-1");

    const { tunnelId: tA, ws: wsA } = await openAndActivateTunnel(h, h.termA);
    const { tunnelId: tB, ws: wsB } = await openAndActivateTunnel(h, h.termB);

    // Cross-terminal B trying status/close/tunnel-stream on A's tunnel -> 403
    for (const action of ["status", "close"]) {
      const r = await localReq(h.localPort, "POST", "/terminals/edge", {
        authorization: `Bearer ${h.termB.token}`,
        "x-agentswitch-terminal": h.termB.id,
      }, { tool: "edge_tunnel", args: { action, tunnelId: tA } });
      expect(r.status).toBe(200);
      expect(r.body.isError).toBe(true);
      expect(r.body.text).toContain("edge_forbidden");
    }
    const crossStream = await connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termB.id,
      "x-agentswitch-hook-token": h.termB.token,
      "x-edge-tunnel-id": tA,
      "x-edge-target-host": "192.168.31.10",
      "x-edge-target-port": "22",
      "x-edge-target-host-type": "ipv4",
    });
    expect(crossStream.status).toBe(403);

    // Terminal hook token CANNOT reach admin GET/DELETE /edge/tunnels (401)
    const adminAttempt = await localReq(h.localPort, "GET", "/edge/tunnels", {
      authorization: `Bearer ${h.termA.token}`,
    });
    expect(adminAttempt.status).toBe(401);

    // Browser Origin header rejected on local upgrade (403)
    const browserAttempt = await connectLocalStream(h.localPort, {
      origin: "https://evil.example",
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": tA,
      "x-edge-target-host": "192.168.31.10",
      "x-edge-target-port": "22",
      "x-edge-target-host-type": "ipv4",
    });
    expect(browserAttempt.status).toBe(403);

    // Live Terminal A switches session A -> B -> A while an in-flight stream OPEN is pending AND staying alive (#7941 ②):
    // Old tunnel tA & pending stream torn down immediately; surviving caller with hookTokenA + tA gets deterministic 403 (NOT 404); sibling tB stays active!
    const inFlightStream = connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": tA,
      "x-edge-target-host": "192.168.31.10",
      "x-edge-target-port": "22",
      "x-edge-target-host-type": "ipv4",
    }).catch(() => ({ status: 0 }));
    await wsA.waitForFrame((f) => f.type === MUX_TYPE.OPEN);

    await h.daemon.terminals!.hook(h.termA.id, h.termA.token, { event: "SessionStart", payload: { session_id: "sess-2" } });
    expect(h.daemon.terminals!.get(h.termA.id)?.agentSessionId).toBe("sess-2");
    await h.daemon.terminals!.hook(h.termA.id, h.termA.token, { event: "SessionStart", payload: { session_id: "sess-1" } });
    // Explicitly assert Terminal A returned to exact same `sess-1`, yet monotonic switch epoch still rejects old tunnel tA with 403 (#7954 ②)
    expect(h.daemon.terminals!.get(h.termA.id)?.agentSessionId).toBe("sess-1");
    await wsA.waitForClose();
    const inFlightRes = await inFlightStream;
    expect(inFlightRes.status).not.toBe(101);
    expect(wsB.closed).toBe(false);

    // Explicitly asserts deterministic 403 edge_forbidden on status, close, and tunnel-stream (distinct from 404 not-found; #7941 ②, #7954 ②)
    for (const action of ["status", "close"]) {
      const staleRpc = await localReq(h.localPort, "POST", "/terminals/edge", {
        authorization: `Bearer ${h.termA.token}`,
        "x-agentswitch-terminal": h.termA.id,
      }, { tool: "edge_tunnel", args: { action, tunnelId: tA } });
      expect(staleRpc.body.isError).toBe(true);
      expect(staleRpc.body.text).toContain("edge_forbidden");
    }
    const staleStreamA = await connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": tA,
      "x-edge-target-host": "192.168.31.10",
      "x-edge-target-port": "22",
      "x-edge-target-host-type": "ipv4",
    });
    expect(staleStreamA.status).toBe(403);

    // Independent single-device disable -> re-enable control (`setDeviceEnabled(phone, false -> true)`; #7941 ②):
    h.daemon.edge.setDeviceEnabled(h.phoneId, false);
    await wsB.waitForClose();
    h.daemon.edge.setDeviceEnabled(h.phoneId, true);
    const postDevReenableStatus = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termB.token}`,
      "x-agentswitch-terminal": h.termB.id,
    }, { tool: "edge_tunnel", args: { action: "status", tunnelId: tB } });
    expect(postDevReenableStatus.body.isError).toBe(true);
    expect(postDevReenableStatus.body.text).toContain("edge_forbidden");
    const postDevReenableStream = await connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termB.id,
      "x-agentswitch-hook-token": h.termB.token,
      "x-edge-tunnel-id": tB,
      "x-edge-target-host": "192.168.31.10",
      "x-edge-target-port": "22",
      "x-edge-target-host-type": "ipv4",
    });
    expect(postDevReenableStream.status).toBe(403);

    // Re-attach phone SSE after device re-enable, open fresh tunnel tB2, then verify global Edge disable -> re-enable control:
    h.daemon.edge.registerMobileProvider({
      deviceId: h.phoneId,
      deviceName: "TestPhone",
      platform: "ios",
      capabilities: [],
      canAcceptNewJob: true,
      networkEpoch: "net-epoch-1",
    });
    const reattached = h.daemon.edge.attachDeviceStream({
      deviceId: h.phoneId,
      afterSeq: 0,
      send: () => {},
      close: () => {},
    });
    const { tunnelId: tB2, ws: wsB2 } = await openAndActivateTunnel(h, h.termB);
    h.daemon.edge.setEnabled(false);
    await wsB2.waitForClose();
    h.daemon.edge.setEnabled(true);
    reattached.detach();

    const postReenableStatus = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termB.token}`,
      "x-agentswitch-terminal": h.termB.id,
    }, { tool: "edge_tunnel", args: { action: "status", tunnelId: tB2 } });
    expect(postReenableStatus.body.isError).toBe(true);
    expect(postReenableStatus.body.text).toContain("edge_forbidden");

    const postReenableStream = await connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termB.id,
      "x-agentswitch-hook-token": h.termB.token,
      "x-edge-tunnel-id": tB2,
      "x-edge-target-host": "192.168.31.10",
      "x-edge-target-port": "22",
      "x-edge-target-host-type": "ipv4",
    });
    expect(postReenableStream.status).toBe(403);

    // Exited Terminal A: surviving orphan holding hookTokenA gets full rejection on ALL routes (403 on /terminals/edge per v1a, 401 on /terminals/edge/tunnel-stream)
    const killRes = await localReq(h.localPort, "POST", `/terminals/${h.termA.id}/kill`, {
      authorization: `Bearer ${h.localToken}`,
    });
    expect(killRes.status).toBe(200);
    // Wait until TerminalHost registers process exit
    for (let i = 0; i < 40 && h.daemon.terminals!.get(h.termA.id)?.status !== "exited"; i++) {
      await new Promise((r) => setTimeout(r, 25));
    }
    expect(h.daemon.terminals!.get(h.termA.id)?.status).toBe("exited");
    const deadEdgeCall = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tool: "edge_list", args: {} });
    expect(deadEdgeCall.status).toBe(403);
    const deadStream = await connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": tA,
      "x-edge-target-host": "192.168.31.10",
      "x-edge-target-port": "22",
      "x-edge-target-host-type": "ipv4",
    });
    expect(deadStream.status).toBe(401);
  });

  it("#4 WS framing hardening (unmasked MASK=0 -> 1002, >64KB fragmented -> 1009, Ping->Pong, head consumption) & early local disconnect RST", async () => {
    const h = await makeHarness();

    // 1. Unmasked client frame -> WS closes 1002
    const { ws: ws1 } = await openAndActivateTunnel(h, h.termA);
    ws1.sendRaw(encodeWsFrame(0x02, encodeMuxFrame(MUX_TYPE.PING, 0, Buffer.alloc(8)))); // MASK=0!
    await ws1.waitForClose();
    expect(ws1.receivedWsClose.some((c) => c.code === 1002)).toBe(true);
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);

    // 2. Fragmented WS message > 65536 bytes -> WS closes 1009
    const { ws: ws2 } = await openAndActivateTunnel(h, h.termA);
    const mask = randomBytes(4);
    const part1 = Buffer.alloc(40_000, 0x41);
    const part2 = Buffer.alloc(30_000, 0x42);
    // Build fragmented binary frame (FIN=0, opcode=0x02) + continuation (FIN=1, opcode=0x00)
    const f1 = encodeWsFrame(0x02, part1, mask);
    f1[0] = 0x02; // clear FIN bit
    const f2 = encodeWsFrame(0x00, part2, mask);
    ws2.sendRaw(Buffer.concat([f1, f2]));
    await ws2.waitForClose();
    expect(ws2.receivedWsClose.some((c) => c.code === 1009)).toBe(true);
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);

    // 3. RFC 6455 Ping -> Pong + early local disconnect before OPEN_OK sends RST to phone (#7911 ③)
    const { tunnelId, ws: ws3 } = await openAndActivateTunnel(h, h.termA);
    ws3.sendWsPing(Buffer.from("hi-ws"));
    await new Promise((r) => setTimeout(r, 30));
    expect(ws3.receivedWsPongs.some((p) => p.toString("utf8") === "hi-ws")).toBe(true);

    // Open a local stream and destroy it immediately BEFORE phone sends OPEN_OK
    const rawReq = http.request({
      host: "127.0.0.1",
      port: h.localPort,
      path: "/terminals/edge/tunnel-stream",
      method: "GET",
      agent: false,
      headers: {
        Connection: "Upgrade",
        Upgrade: "agentswitch-edge-stream",
        "x-agentswitch-terminal-id": h.termA.id,
        "x-agentswitch-hook-token": h.termA.token,
        "x-edge-tunnel-id": tunnelId,
        "x-edge-target-host": "192.168.31.10",
        "x-edge-target-port": "22",
        "x-edge-target-host-type": "ipv4",
      },
    });
    rawReq.on("error", () => {});
    rawReq.end();
    const openFrame = await ws3.waitForFrame((f) => f.type === MUX_TYPE.OPEN);
    rawReq.destroy();
    const rstFrame = await ws3.waitForFrame((f) => f.type === MUX_TYPE.RST && f.streamId === openFrame.streamId);
    expect(rstFrame.payload[0]).toBe(RST_REASON.EOF);
    expect(h.daemon.edgeTunnels.activeStreamCount()).toBe(0);
    expect(h.daemon.edgeTunnels.pendingUpgradeCount()).toBe(0);

    ws3.destroy();
    await ws3.waitForClose();
  });

  it("#5 protocol: FIN half-close preserves reply, >256KB backpressure transfer, WINDOW>256KB overflow RST, 17th stream limit_exceeded, monotonic StreamId", async () => {
    const h = await makeHarness();
    const { tunnelId, ws } = await openAndActivateTunnel(h, h.termA);

    // 1. Half-close FIN: client sends request + socket.end(), phone replies AFTER receiving FIN, client gets full reply
    const p1 = connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": tunnelId,
      "x-edge-target-host": "192.168.31.10",
      "x-edge-target-port": "8080",
      "x-edge-target-host-type": "ipv4",
    });
    const open1 = await ws.waitForFrame((f) => f.type === MUX_TYPE.OPEN && f.streamId === 1);
    expect(JSON.parse(open1.payload.toString("utf8"))).toEqual({ host: "192.168.31.10", port: 8080, hostType: "ipv4" });
    ws.sendJson(MUX_TYPE.OPEN_OK, 1, { connectedIp: "192.168.31.10", connectedPort: 8080 });

    const conn1 = await p1;
    expect(conn1.status).toBe(101);
    const sock1 = conn1.socket!;
    const received1: Buffer[] = [];
    const sock1Ended = new Promise<void>((r) => sock1.on("end", r));
    sock1.on("data", (c: Buffer) => received1.push(c));
    sock1.end(Buffer.from("REQ-HALF-CLOSE"));

    await ws.waitForFrame((f) => f.type === MUX_TYPE.DATA && f.streamId === 1);
    await ws.waitForFrame((f) => f.type === MUX_TYPE.FIN && f.streamId === 1);
    // Phone replies AFTER client half-closed!
    ws.sendMux(MUX_TYPE.DATA, 1, Buffer.from("RESP-AFTER-FIN"));
    ws.sendMux(MUX_TYPE.FIN, 1);
    await sock1Ended;
    expect(Buffer.concat(received1).toString("utf8")).toBe("RESP-AFTER-FIN");
    sock1.destroy();

    // 2. Backpressure: transfer 280 KiB Phone -> Daemon across 64KB window with >=16KB batched WINDOW credits
    const p2 = connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": tunnelId,
      "x-edge-target-host": "fd00::10",
      "x-edge-target-port": "9000",
      "x-edge-target-host-type": "ipv6",
    });
    const open2 = await ws.waitForFrame((f) => f.type === MUX_TYPE.OPEN && f.streamId === 2);
    expect(open2.streamId).toBe(2); // monotonic, never reuses 1
    ws.sendJson(MUX_TYPE.OPEN_OK, 2, { connectedIp: "fd00::10", connectedPort: 9000 });
    const conn2 = await p2;
    expect(conn2.status).toBe(101);
    const sock2 = conn2.socket!;
    const recv2: Buffer[] = [];
    const sock2Ended = new Promise<void>((r) => sock2.on("end", r));
    sock2.on("data", (c: Buffer) => recv2.push(c));

    const totalSize = 280 * 1024;
    const payloadBig = randomBytes(totalSize);
    let sent = 0;
    let peerWindow = 65_536;
    while (sent < totalSize) {
      while (peerWindow < 16_384 && sent < totalSize) {
        const winFrame = await ws.waitForFrame((f) => f.type === MUX_TYPE.WINDOW && f.streamId === 2);
        // Consume this frame from receivedFrames so next wait gets a fresh one
        const idx = ws.receivedFrames.indexOf(winFrame);
        if (idx >= 0) ws.receivedFrames.splice(idx, 1);
        peerWindow += winFrame.payload.readUInt32BE(0);
      }
      const chunkLen = Math.min(16_384, peerWindow, totalSize - sent);
      ws.sendMux(MUX_TYPE.DATA, 2, payloadBig.subarray(sent, sent + chunkLen));
      sent += chunkLen;
      peerWindow -= chunkLen;
    }
    ws.sendMux(MUX_TYPE.FIN, 2);
    await sock2Ended;
    expect(Buffer.concat(recv2).equals(payloadBig)).toBe(true);
    sock2.end();

    // 3. Tight WINDOW overflow guard (> 262144 bytes -> RST PROTOCOL_ERROR; #7900 ②)
    const p3 = connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": tunnelId,
      "x-edge-target-host": "router.lan",
      "x-edge-target-port": "80",
      "x-edge-target-host-type": "domain",
    });
    await ws.waitForFrame((f) => f.type === MUX_TYPE.OPEN && f.streamId === 3);
    ws.sendJson(MUX_TYPE.OPEN_OK, 3, { connectedIp: "192.168.31.1", connectedPort: 80 });
    const conn3 = await p3;
    expect(conn3.status).toBe(101);
    const closed3 = new Promise<void>((r) => conn3.socket!.on("close", r));
    ws.sendWindow(3, 200_000); // 65536 + 200000 = 265536 > 262144!
    const rst3 = await ws.waitForFrame((f) => f.type === MUX_TYPE.RST && f.streamId === 3);
    expect(rst3.payload[0]).toBe(RST_REASON.PROTOCOL_ERROR);
    await closed3;

    // 4. 17th concurrent stream -> 429 limit_exceeded
    const openSockets: Duplex[] = [];
    for (let i = 0; i < 16; i++) {
      const sid = 4 + i;
      const p = connectLocalStream(h.localPort, {
        "x-agentswitch-terminal-id": h.termA.id,
        "x-agentswitch-hook-token": h.termA.token,
        "x-edge-tunnel-id": tunnelId,
        "x-edge-target-host": "192.168.31.20",
        "x-edge-target-port": String(1000 + i),
        "x-edge-target-host-type": "ipv4",
      });
      await ws.waitForFrame((f) => f.type === MUX_TYPE.OPEN && f.streamId === sid);
      ws.sendJson(MUX_TYPE.OPEN_OK, sid, { connectedIp: "192.168.31.20", connectedPort: 1000 + i });
      const res = await p;
      expect(res.status).toBe(101);
      openSockets.push(res.socket!);
    }
    const seventeenth = await connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": tunnelId,
      "x-edge-target-host": "192.168.31.20",
      "x-edge-target-port": "1099",
      "x-edge-target-host-type": "ipv4",
    });
    expect(seventeenth.status).toBe(429);
    expect(seventeenth.body).toContain("limit_exceeded");

    for (const s of openSockets) s.destroy();
    ws.destroy();
    await ws.waitForClose();
  });

  it("#5b real edgeCli.ts tunnel stdio + tunnel http (ignores ambient proxy env, disables auto-redirect, rejects --no-cancel-on-abort)", async () => {
    const h = await makeHarness();
    const { tunnelId, ws } = await openAndActivateTunnel(h, h.termA);

    // 1. `--no-cancel-on-abort` on `tunnel open` is rejected (#7899 ②)
    const badFlag = await new Promise<{ code: number | null; stderr: string }>((resolve) => {
      const child = spawn(process.execPath, [EDGE_CLI_SRC, "tunnel", "open", `device:${h.phoneId}`, "--no-cancel-on-abort"], {
        env: {
          ...process.env,
          AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${h.localPort}`,
          AGENTSWITCH_TERMINAL_ID: h.termA.id,
          AGENTSWITCH_TERMINAL_HOOK_TOKEN: h.termA.token,
        },
      });
      let stderr = "";
      child.stderr.on("data", (d: Buffer) => { stderr += d.toString("utf8"); });
      child.on("close", (code) => resolve({ code, stderr }));
    });
    expect(badFlag.code).toBe(1);
    expect(badFlag.stderr).toContain("unknown flag");

    // 2. Real `edgeCli tunnel stdio`: half-close echo
    const stdioChild = spawn(process.execPath, [EDGE_CLI_SRC, "tunnel", "stdio", tunnelId, "192.168.31.50", "22"], {
      env: {
        ...process.env,
        AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${h.localPort}`,
        AGENTSWITCH_TERMINAL_ID: h.termA.id,
        AGENTSWITCH_TERMINAL_HOOK_TOKEN: h.termA.token,
      },
    });
    let stdioOut = "";
    stdioChild.stdout.on("data", (d: Buffer) => { stdioOut += d.toString("utf8"); });
    const stdioClosed = new Promise<number | null>((r) => stdioChild.on("close", r));

    const openStdio = await ws.waitForFrame((f) => f.type === MUX_TYPE.OPEN && f.streamId === 1);
    expect(JSON.parse(openStdio.payload.toString("utf8"))).toEqual({ host: "192.168.31.50", port: 22, hostType: "ipv4" });
    ws.sendJson(MUX_TYPE.OPEN_OK, 1, { connectedIp: "192.168.31.50", connectedPort: 22 });
    stdioChild.stdin.end("SSH-2.0-Test\r\n");

    const dataStdio = await ws.waitForFrame((f) => f.type === MUX_TYPE.DATA && f.streamId === 1);
    expect(dataStdio.payload.toString("utf8")).toBe("SSH-2.0-Test\r\n");
    await ws.waitForFrame((f) => f.type === MUX_TYPE.FIN && f.streamId === 1);
    ws.sendMux(MUX_TYPE.DATA, 1, Buffer.from("SSH-2.0-Server\r\n"));
    ws.sendMux(MUX_TYPE.FIN, 1);
    expect(await stdioClosed).toBe(0);
    expect(stdioOut).toBe("SSH-2.0-Server\r\n");

    // 3. Real `edgeCli tunnel http` with poisoned HTTP_PROXY/ALL_PROXY and 302 redirect (MUST ignore proxy & NOT follow redirect; #7911 ③)
    const httpChild = spawn(process.execPath, [EDGE_CLI_SRC, "tunnel", "http", tunnelId, "GET", "http://192.168.31.1/status"], {
      env: {
        ...process.env,
        HTTP_PROXY: "http://127.0.0.1:1",
        HTTPS_PROXY: "http://127.0.0.1:1",
        ALL_PROXY: "http://127.0.0.1:1",
        AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${h.localPort}`,
        AGENTSWITCH_TERMINAL_ID: h.termA.id,
        AGENTSWITCH_TERMINAL_HOOK_TOKEN: h.termA.token,
      },
    });
    let httpOut = "";
    httpChild.stdout.on("data", (d: Buffer) => { httpOut += d.toString("utf8"); });
    const httpClosed = new Promise<number | null>((r) => httpChild.on("close", r));

    const openHttp = await ws.waitForFrame((f) => f.type === MUX_TYPE.OPEN && f.streamId === 2);
    expect(JSON.parse(openHttp.payload.toString("utf8"))).toEqual({ host: "192.168.31.1", port: 80, hostType: "ipv4" });
    ws.sendJson(MUX_TYPE.OPEN_OK, 2, { connectedIp: "192.168.31.1", connectedPort: 80 });

    const reqData = await ws.waitForFrame((f) => f.type === MUX_TYPE.DATA && f.streamId === 2);
    expect(reqData.payload.toString("utf8")).toContain("GET /status HTTP/1.1");
    ws.sendMux(MUX_TYPE.DATA, 2, Buffer.from("HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/latest\r\nContent-Length: 4\r\nConnection: close\r\n\r\nMOVD"));
    ws.sendMux(MUX_TYPE.FIN, 2);

    expect(await httpClosed).toBe(0);
    const parsedHttp = JSON.parse(httpOut) as { status: number; headers: Record<string, string>; body: string };
    expect(parsedHttp.status).toBe(302);
    expect(parsedHttp.headers.location).toBe("http://169.254.169.254/latest");
    expect(parsedHttp.body).toBe("MOVD");
    // Ensure NO second OPEN frame was ever attempted to follow redirect
    expect(ws.receivedFrames.filter((f) => f.type === MUX_TYPE.OPEN).length).toBe(2);

    ws.destroy();
    await ws.waitForClose();
  });

  it("#6 target & dnsServer validation blocks loopback, metadata, Fake-IP, public IP, ::ffff:, numeric TLD", () => {
    expect(validateTunnelTarget("192.168.31.10", "22", "ipv4")).toEqual({ host: "192.168.31.10", port: 22, hostType: "ipv4" });
    expect(validateTunnelTarget("fd00::10", "443", "ipv6")).toEqual({ host: "fd00::10", port: 443, hostType: "ipv6" });
    expect(validateTunnelTarget("nas.local", "80", "domain")).toEqual({ host: "nas.local", port: 80, hostType: "domain" });

    for (const bad of [
      ["127.0.0.1", "22", "ipv4"],
      ["169.254.169.254", "80", "ipv4"],
      ["198.18.0.1", "80", "ipv4"],
      ["8.8.8.8", "53", "ipv4"],
      ["::1", "22", "ipv6"],
      ["::ffff:192.168.1.1", "22", "ipv6"],
      ["localhost", "22", "domain"],
      ["foo.123", "80", "domain"],
      ["192.168.31.10", "0", "ipv4"],
      ["192.168.31.10", "022", "ipv4"],
    ] as const) {
      expect("error" in validateTunnelTarget(bad[0], bad[1], bad[2])).toBe(true);
    }

    expect(validatePrivateDnsServer("192.168.31.1")).toBe("192.168.31.1");
    expect(() => validatePrivateDnsServer("127.0.0.1")).toThrow();
    expect(() => validatePrivateDnsServer("8.8.8.8")).toThrow();
    expect(() => validatePrivateDnsServer("198.18.0.1")).toThrow();
    expect(() => validatePrivateDnsServer("::ffff:192.168.1.1")).toThrow();
  });

  it("#7 sleep-inclusive monotonic clock, exact wall-clock cancellation + pre-timer wake callback (pending_approval & active), idle/PONG/clock_untrusted, audit-throw & cold start", async () => {
    // 1. Unsupported libuv (<1.45 on darwin) & unsupported platform fail closed (`edge_unsupported`)
    expect(parseLibuvVersion("1.53.0")).toEqual([1, 53]);
    expect(createDefaultTunnelBootClock({ platform: "darwin", uvVersion: "1.44.2" }).supported).toBe(false);
    expect(createDefaultTunnelBootClock({ platform: "darwin", uvVersion: "1.45.0" }).supported).toBe(true);
    expect(createDefaultTunnelBootClock({ platform: "win32" }).supported).toBe(false);

    const hUnsupported = await makeHarness({ unsupportedClock: true });
    const unsupRes = await localReq(hUnsupported.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${hUnsupported.termA.token}`,
      "x-agentswitch-terminal": hUnsupported.termA.id,
    }, { tool: "edge_tunnel", args: { action: "open", providerId: `device:${hUnsupported.phoneId}`, waitSec: 0 } });
    expect(unsupRes.body.isError).toBe(true);
    expect(unsupRes.body.text).toContain("edge_unsupported");

    // 2. Exceeded sleep + simultaneous wall-clock exact cancellation (`wallMs` unchanged!) + zero Phone notice + wake callback BEFORE periodic timer
    //    (a) in `pending_approval` state:
    const h = await makeHarness({ limits: { sweepIntervalMs: 60_000, approvalTimeoutMs: 30_000, pongDeadlineMs: 25_000, minTtlSec: 60, minIdleSec: 30 } });
    const openPending = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tool: "edge_tunnel", args: { action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 } });
    const pendingId = (JSON.parse(openPending.body.text as string) as { tunnelId: string }).tunnelId;

    // Simulate 45s sleep with wall clock shifted backwards by -45s (net wallMs unchanged!) and sweep timer hasn't run!
    h.clockState.bootMs += 45_000;
    const staleAccept = await remotePost(h.remotePort, `/edge/tunnels/${pendingId}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      allowedSubnet: "192.168.31.0/24",
    });
    expect(staleAccept.status).toBe(409);
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);

    //    (b) in `active` state: wake callback (`DATA` frame + `tunnel-stream`) arrives BEFORE periodic timer!
    const { tunnelId: activeId, ws: wsActive } = await openAndActivateTunnel(h, h.termA, { ttlSec: 60, idleTimeoutSec: 30 });
    const openLocal = connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": activeId,
      "x-edge-target-host": "192.168.31.10",
      "x-edge-target-port": "80",
      "x-edge-target-host-type": "ipv4",
    });
    await wsActive.waitForFrame((f) => f.type === MUX_TYPE.OPEN && f.streamId === 1);
    wsActive.sendJson(MUX_TYPE.OPEN_OK, 1, { connectedIp: "192.168.31.10", connectedPort: 80 });
    const activeConn = await openLocal;
    expect(activeConn.status).toBe(101);
    let leakedBytes = 0;
    activeConn.socket!.on("data", (c: Buffer) => { leakedBytes += c.length; });

    // Simulate 120s sleep (> 60s TTL) with wall clock unchanged and NO phone close notice; phone sends DATA first!
    h.clockState.bootMs += 120_000;
    wsActive.sendMux(MUX_TYPE.DATA, 1, Buffer.from("MUST-NOT-BE-FORWARDED"));
    await wsActive.waitForClose();
    expect(leakedBytes).toBe(0);
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);
    expect(h.daemon.edgeTunnels.activeStreamCount()).toBe(0);
    expect(h.daemon.edgeTunnels.activeLocalSocketCount()).toBe(0);

    // 3. Idle timeout NOT reset by PING/PONG; dead-man PONG timeout tears down blackholed WS
    const { ws: wsIdle } = await openAndActivateTunnel(h, h.termA, { ttlSec: 300, idleTimeoutSec: 30 });
    // Advance 15s and send PONG (keeps PONG fresh, must NOT reset idle)
    h.clockState.bootMs += 15_000;
    wsIdle.sendMux(MUX_TYPE.PONG, 0, Buffer.alloc(8));
    await new Promise((r) => setTimeout(r, 20));
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(1);
    // Advance another 16s (total idle 31s >= 30s, even though PONG was 16s ago < 25s!)
    h.clockState.bootMs += 16_000;
    wsIdle.sendMux(MUX_TYPE.PONG, 0, Buffer.alloc(8));
    await wsIdle.waitForClose();
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);

    // 4. Dead-man PONG timeout (blackhole PONG >= 25s)
    const { ws: wsDead } = await openAndActivateTunnel(h, h.termA, { ttlSec: 300, idleTimeoutSec: 180 });
    h.clockState.bootMs += 26_000;
    h.daemon.edgeTunnels.sweep();
    await wsDead.waitForClose();
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);

    // 5. Untrusted clock failure (backwards / throw) in BOTH pending_approval and active -> fail-closed `clock_untrusted`
    const openClockFail = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tool: "edge_tunnel", args: { action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 } });
    const clockFailPendingId = (JSON.parse(openClockFail.body.text as string) as { tunnelId: string }).tunnelId;
    h.clockState.failBoot = true;
    const accClockFail = await remotePost(h.remotePort, `/edge/tunnels/${clockFailPendingId}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      allowedSubnet: "192.168.31.0/24",
    });
    expect(accClockFail.status).toBe(409);
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);
    h.clockState.failBoot = false;

    const { ws: wsBadClock } = await openAndActivateTunnel(h, h.termA);
    h.clockState.bootMs -= 5; // backwards monotonic jump!
    wsBadClock.sendMux(MUX_TYPE.PONG, 0, Buffer.alloc(8));
    await wsBadClock.waitForClose();
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);
    h.clockState.bootMs += 500;

    // 5b. Attach timeout (10s in `accepted` without WS attach) & non-terminal cap (1 per terminal, 2 per phone)
    const openAtt = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tool: "edge_tunnel", args: { action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 } });
    const attId = (JSON.parse(openAtt.body.text as string) as { tunnelId: string }).tunnelId;
    // Second open from same terminal while first is pending_approval -> blocked by per-terminal cap (1)
    const dupTermA = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tool: "edge_tunnel", args: { action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 } });
    expect(dupTermA.body.isError).toBe(true);
    expect(dupTermA.body.text).toContain("edge_conflict");

    const accAtt = await remotePost(h.remotePort, `/edge/tunnels/${attId}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      allowedSubnet: "192.168.31.0/24",
    });
    expect(accAtt.status).toBe(200);
    h.clockState.bootMs += 11_000; // exceed 10s attachTimeoutMs
    const lateWs = await connectRemoteWs(h.remotePort, "/edge/tunnel/ws", {
      authorization: `Bearer ${h.phoneToken}`,
      "x-edge-tunnel-id": attId,
      "x-edge-tunnel-token": accAtt.body.attachToken as string,
      "x-edge-pairing-epoch": h.pairingEpoch,
      "x-edge-network-epoch": "net-epoch-1",
    });
    expect(lateWs.status).toBe(409);
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);

    // 5c. Non-phone device (`role: "node"`) and cross-phone device rejected on `/accept`, `/close`, `/edge/tunnel/ws` & `getMobileProviderForTunnel` (#7946 D4)
    const { device: nodeDev, token: nodeToken } = registerDevice(h.daemon.devices, { name: "PeerMac", platform: "macos", role: "node" });
    h.daemon.edge.store.ensureDeviceSetting(nodeDev.id, { role: "node" });
    expect(h.daemon.edge.getMobileProviderForTunnel(nodeDev.id)).toBeNull();
    const { token: phone2Token } = registerDevice(h.daemon.devices, { name: "OtherPhone", platform: "android", role: "phone" });
    const openOther = await localReq(h.localPort, "POST", "/terminals/edge", {
      authorization: `Bearer ${h.termA.token}`,
      "x-agentswitch-terminal": h.termA.id,
    }, { tool: "edge_tunnel", args: { action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 } });
    const otherId = (JSON.parse(openOther.body.text as string) as { tunnelId: string }).tunnelId;

    const nodeAccept = await remotePost(h.remotePort, `/edge/tunnels/${otherId}/accept`, nodeToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      allowedSubnet: "192.168.31.0/24",
    });
    expect(nodeAccept.status).toBe(403);
    const phone2Accept = await remotePost(h.remotePort, `/edge/tunnels/${otherId}/accept`, phone2Token, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      allowedSubnet: "192.168.31.0/24",
    });
    expect(phone2Accept.status).toBe(403);
    const nodeWs = await connectRemoteWs(h.remotePort, "/edge/tunnel/ws", {
      authorization: `Bearer ${nodeToken}`,
      "x-edge-tunnel-id": otherId,
      "x-edge-tunnel-token": "fake",
      "x-edge-pairing-epoch": h.pairingEpoch,
      "x-edge-network-epoch": "net-epoch-1",
    });
    expect(nodeWs.status).toBe(401);

    // Admin DELETE /edge/tunnels/:id kills pending tunnel cleanly
    const delAdmin = await localReq(h.localPort, "DELETE", `/edge/tunnels/${otherId}`, {
      authorization: `Bearer ${h.localToken}`,
    });
    expect(delAdmin.status).toBe(200);
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);

    // 5d. Real `edgeCli.ts tunnel open` SIGINT immediately cancels pending_approval tunnel on Daemon
    const cliOpen = spawn(process.execPath, [EDGE_CLI_SRC, "tunnel", "open", `device:${h.phoneId}`, "--wait", "20"], {
      env: {
        ...process.env,
        AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${h.localPort}`,
        AGENTSWITCH_TERMINAL_ID: h.termA.id,
        AGENTSWITCH_TERMINAL_HOOK_TOKEN: h.termA.token,
      },
    });
    const cliExited = new Promise<number | null>((r) => cliOpen.on("close", r));
    for (let i = 0; i < 40 && h.daemon.edgeTunnels.activeTunnelCount() === 0; i++) {
      await new Promise((r) => setTimeout(r, 25));
    }
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(1);
    const cliTunnelId = h.daemon.edgeTunnels.listAdminTunnels()[0]!.tunnelId;
    cliOpen.kill("SIGINT");
    await cliExited;
    for (let i = 0; i < 40 && h.daemon.edgeTunnels.activeTunnelCount() > 0; i++) {
      await new Promise((r) => setTimeout(r, 25));
    }
    expect(h.daemon.edgeTunnels.activeTunnelCount()).toBe(0);
    const postSigintAccept = await remotePost(h.remotePort, `/edge/tunnels/${cliTunnelId}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      allowedSubnet: "192.168.31.0/24",
    });
    expect([404, 409]).toContain(postSigintAccept.status);

    // 6. Audit write failure NEVER blocks teardown + cold-start zero restored tunnels
    const auditThrowingMgr = new EdgeTunnelManager({
      engine: {
        enabled: true,
        currentEnableEpoch: () => 0,
        deviceDisableEpochOf: () => 0,
        getMobileProvider: () => ({
          providerId: `device:${h.phoneId}`,
          pairingEpoch: h.pairingEpoch,
          networkEpoch: "net-epoch-1",
          online: true,
          edgeEnabled: true,
          revoked: false,
        }),
        sendEphemeralDeviceEvent: () => true,
        recordAudit: () => { throw new Error("SQLITE_FULL"); },
      },
      nodeName: () => "TestMac",
      isTerminalAlive: () => true,
      clock: { supported: true, bootMonoMs: () => 10_000, wallMs: () => Date.now() },
    });
    const tAud = await auditThrowingMgr.openTunnel({
      providerId: `device:${h.phoneId}`,
      ownerTerminalId: h.termA.id,
      ownerSessionEpoch: "se-1",
      waitSec: 0,
    });
    expect(auditThrowingMgr.activeTunnelCount()).toBe(1);
    auditThrowingMgr.closeTunnelForTerminal({
      tunnelId: tAud.tunnelId,
      ownerTerminalId: h.termA.id,
      ownerSessionEpoch: "se-1",
    });
    auditThrowingMgr.stop();
    auditThrowingMgr.stop(); // idempotent repeated stop
    expect(auditThrowingMgr.activeTunnelCount()).toBe(0);
    expect(auditThrowingMgr.activeStreamCount()).toBe(0);
    expect(auditThrowingMgr.activeLocalSocketCount()).toBe(0);
    expect(auditThrowingMgr.activeWaiterCount()).toBe(0);
    expect(auditThrowingMgr.activeTimerCount()).toBe(0);
  });

  it("#8 opt-in egressMode (lan_only backward compat, public_only cellular, lan_and_public Wi-Fi + hard ACLs, #8076)", async () => {
    // 1. Pure target validation matrix across all three egress modes
    expect(validateTunnelTarget("192.168.31.10", "80", "ipv4", "lan_only")).toEqual({ host: "192.168.31.10", port: 80, hostType: "ipv4" });
    expect(validateTunnelTarget("1.1.1.1", "443", "ipv4", "lan_only")).toEqual({ error: "acl_denied" });
    expect(validateTunnelTarget("2606:4700:4700::1111", "443", "ipv6", "lan_only")).toEqual({ error: "acl_denied" });
    expect(validateTunnelTarget("100.64.0.1", "80", "ipv4", "lan_only")).toEqual({ error: "acl_denied" });

    expect(validateTunnelTarget("1.1.1.1", "443", "ipv4", "public_only")).toEqual({ host: "1.1.1.1", port: 443, hostType: "ipv4" });
    expect(validateTunnelTarget("2606:4700:4700::1111", "443", "ipv6", "public_only")).toEqual({ host: "2606:4700:4700::1111", port: 443, hostType: "ipv6" });
    expect(validateTunnelTarget("192.168.31.10", "80", "ipv4", "public_only")).toEqual({ error: "acl_denied" });
    expect(validateTunnelTarget("fd00::10", "80", "ipv6", "public_only")).toEqual({ error: "acl_denied" });

    expect(validateTunnelTarget("192.168.31.10", "80", "ipv4", "lan_and_public")).toEqual({ host: "192.168.31.10", port: 80, hostType: "ipv4" });
    expect(validateTunnelTarget("1.1.1.1", "443", "ipv4", "lan_and_public")).toEqual({ host: "1.1.1.1", port: 443, hostType: "ipv4" });
    expect(validateTunnelTarget("fd00::10", "80", "ipv6", "lan_and_public")).toEqual({ host: "fd00::10", port: 80, hostType: "ipv6" });
    expect(validateTunnelTarget("2606:4700:4700::1111", "443", "ipv6", "lan_and_public")).toEqual({ host: "2606:4700:4700::1111", port: 443, hostType: "ipv6" });

    for (const mode of ["lan_only", "public_only", "lan_and_public"] as const) {
      for (const [host, port, kind] of [
        ["127.0.0.1", "80", "ipv4"],
        ["169.254.169.254", "80", "ipv4"],
        ["100.64.0.1", "80", "ipv4"],
        ["198.18.0.1", "80", "ipv4"],
        ["224.0.0.1", "80", "ipv4"],
        ["0.0.0.1", "80", "ipv4"],
        ["::1", "80", "ipv6"],
        ["fe80::1", "80", "ipv6"],
        ["fd00:ec2::254", "80", "ipv6"],
        ["ff02::1", "80", "ipv6"],
        ["localhost", "80", "domain"],
      ] as const) {
        expect(validateTunnelTarget(host, port, kind, mode), `${mode} ${host}`).toEqual({ error: "acl_denied" });
      }
    }

    const h = await makeHarness();
    const callEdge = (args: Record<string, unknown>) =>
      localReq(h.localPort, "POST", "/terminals/edge", {
        authorization: `Bearer ${h.termA.token}`,
        "x-agentswitch-terminal": h.termA.id,
      }, { tool: "edge_tunnel", args });

    // 2. public_only (cellular): rejects non-null allowedSubnet (400), rejects private dnsServer (400), accepts null allowedSubnet, allows public targets, blocks private/loopback/CGNAT/Fake-IP
    const openDns = await callEdge({ action: "open", providerId: `device:${h.phoneId}`, dnsServer: "192.168.31.1", waitSec: 0 });
    const dnsTid = (JSON.parse(openDns.body.text as string) as { tunnelId: string }).tunnelId;
    const pubWithDns = await remotePost(h.remotePort, `/edge/tunnels/${dnsTid}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      egressMode: "public_only",
      allowedSubnet: null,
    });
    expect(pubWithDns.status).toBe(400);
    await callEdge({ action: "close", tunnelId: dnsTid });

    const openPub = await callEdge({ action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 });
    const pubTid = (JSON.parse(openPub.body.text as string) as { tunnelId: string }).tunnelId;

    // public_only with a non-null allowedSubnet MUST fail closed (400)
    const pubBadSubnet = await remotePost(h.remotePort, `/edge/tunnels/${pubTid}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      egressMode: "public_only",
      allowedSubnet: "192.168.31.0/24",
    });
    expect(pubBadSubnet.status).toBe(400);

    // public_only with allowedSubnet: null succeeds
    const pubOk = await remotePost(h.remotePort, `/edge/tunnels/${pubTid}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      egressMode: "public_only",
      allowedSubnet: null,
    });
    expect(pubOk.status).toBe(200);
    expect(pubOk.body.egressMode).toBe("public_only");
    const wsPubUp = await connectRemoteWs(h.remotePort, "/edge/tunnel/ws", {
      authorization: `Bearer ${h.phoneToken}`,
      "x-edge-tunnel-id": pubTid,
      "x-edge-tunnel-token": pubOk.body.attachToken as string,
      "x-edge-pairing-epoch": h.pairingEpoch,
      "x-edge-network-epoch": "net-epoch-1",
    });
    expect(wsPubUp.status).toBe(101);
    const wsPub = wsPubUp.ws!;

    const stPub = await callEdge({ action: "status", tunnelId: pubTid });
    const stPubInfo = JSON.parse(stPub.body.text as string) as { state: string; egressMode: string; allowedSubnet: string | null };
    expect(stPubInfo.state).toBe("active");
    expect(stPubInfo.egressMode).toBe("public_only");
    expect(stPubInfo.allowedSubnet).toBeNull();

    // Private LAN, loopback, metadata, CGNAT, Fake-IP are ALL rejected (403 acl_denied) on public_only
    for (const [host, kind] of [
      ["192.168.31.1", "ipv4"],
      ["127.0.0.1", "ipv4"],
      ["169.254.169.254", "ipv4"],
      ["100.64.0.1", "ipv4"],
      ["198.18.0.1", "ipv4"],
      ["fd00::10", "ipv6"],
    ] as const) {
      const denied = await connectLocalStream(h.localPort, {
        "x-agentswitch-terminal-id": h.termA.id,
        "x-agentswitch-hook-token": h.termA.token,
        "x-edge-tunnel-id": pubTid,
        "x-edge-target-host": host,
        "x-edge-target-port": "443",
        "x-edge-target-host-type": kind,
      });
      expect(denied.status, `public_only should block ${host}`).toBe(403);
      expect(denied.body).toContain("acl_denied");
    }

    // Public IPv4 target upgrades & relays OPEN frame cleanly
    const pubStreamP = connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": pubTid,
      "x-edge-target-host": "1.1.1.1",
      "x-edge-target-port": "443",
      "x-edge-target-host-type": "ipv4",
    });
    const pubOpenFrame = await wsPub.waitForFrame((f) => f.type === MUX_TYPE.OPEN);
    expect(JSON.parse(pubOpenFrame.payload.toString("utf8"))).toEqual({ host: "1.1.1.1", port: 443, hostType: "ipv4" });
    wsPub.sendJson(MUX_TYPE.OPEN_OK, pubOpenFrame.streamId, { connectedIp: "1.1.1.1", connectedPort: 443 });
    const pubStream = await pubStreamP;
    expect(pubStream.status).toBe(101);
    pubStream.socket?.destroy();
    await callEdge({ action: "close", tunnelId: pubTid });
    wsPub.socket.destroy();

    // 3. lan_and_public (Wi-Fi + opt-in public): rejects null/CGNAT allowedSubnet, allows BOTH LAN and public, blocks loopback/CGNAT/Fake-IP
    const openBoth = await callEdge({ action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 });
    const bothTid = (JSON.parse(openBoth.body.text as string) as { tunnelId: string }).tunnelId;
    for (const bad of [null, "100.64.0.0/10", "8.8.8.0/24"]) {
      const rej = await remotePost(h.remotePort, `/edge/tunnels/${bothTid}/accept`, h.phoneToken, {
        decision: "approve",
        pairingEpoch: h.pairingEpoch,
        networkEpoch: "net-epoch-1",
        egressMode: "lan_and_public",
        allowedSubnet: bad,
      });
      expect(rej.status).toBe(400);
    }
    const bothOk = await remotePost(h.remotePort, `/edge/tunnels/${bothTid}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      egressMode: "lan_and_public",
      allowedSubnet: "192.168.31.0/24",
    });
    expect(bothOk.status).toBe(200);
    expect(bothOk.body.egressMode).toBe("lan_and_public");
    const wsBothUp = await connectRemoteWs(h.remotePort, "/edge/tunnel/ws", {
      authorization: `Bearer ${h.phoneToken}`,
      "x-edge-tunnel-id": bothTid,
      "x-edge-tunnel-token": bothOk.body.attachToken as string,
      "x-edge-pairing-epoch": h.pairingEpoch,
      "x-edge-network-epoch": "net-epoch-1",
    });
    expect(wsBothUp.status).toBe(101);
    const wsBoth = wsBothUp.ws!;

    // Allows LAN target AND public target
    for (const host of ["192.168.31.10", "1.1.1.1"]) {
      const sp = connectLocalStream(h.localPort, {
        "x-agentswitch-terminal-id": h.termA.id,
        "x-agentswitch-hook-token": h.termA.token,
        "x-edge-tunnel-id": bothTid,
        "x-edge-target-host": host,
        "x-edge-target-port": "443",
        "x-edge-target-host-type": "ipv4",
      });
      const frame = await wsBoth.waitForFrame(
        (f) => f.type === MUX_TYPE.OPEN && (JSON.parse(f.payload.toString("utf8")) as { host: string }).host === host,
      );
      expect(JSON.parse(frame.payload.toString("utf8")).host).toBe(host);
      wsBoth.sendJson(MUX_TYPE.OPEN_OK, frame.streamId, { connectedIp: host, connectedPort: 443 });
      const res = await sp;
      expect(res.status).toBe(101);
      res.socket?.destroy();
    }
    // Still rejects loopback / metadata / CGNAT / Fake-IP
    for (const bad of ["127.0.0.1", "169.254.169.254", "100.64.0.1", "198.18.0.1"]) {
      const denied = await connectLocalStream(h.localPort, {
        "x-agentswitch-terminal-id": h.termA.id,
        "x-agentswitch-hook-token": h.termA.token,
        "x-edge-tunnel-id": bothTid,
        "x-edge-target-host": bad,
        "x-edge-target-port": "443",
        "x-edge-target-host-type": "ipv4",
      });
      expect(denied.status, `lan_and_public should block ${bad}`).toBe(403);
      expect(denied.body).toContain("acl_denied");
    }
    const closeBoth = await callEdge({ action: "close", tunnelId: bothTid });
    expect((JSON.parse(closeBoth.body.text as string) as { egressMode: string }).egressMode).toBe("lan_and_public");
    wsBoth.socket.destroy();

    // 4. Backward compatibility: omitting egressMode defaults strictly to lan_only & rejects public targets
    const { tunnelId: legacyTid, ws: wsLegacy } = await openAndActivateTunnel(h, h.termA);
    const legacyStatus = await callEdge({ action: "status", tunnelId: legacyTid });
    expect((JSON.parse(legacyStatus.body.text as string) as { egressMode: string }).egressMode).toBe("lan_only");
    const legacyPubDenied = await connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": legacyTid,
      "x-edge-target-host": "1.1.1.1",
      "x-edge-target-port": "443",
      "x-edge-target-host-type": "ipv4",
    });
    expect(legacyPubDenied.status).toBe(403);
    expect(legacyPubDenied.body).toContain("acl_denied");
    await callEdge({ action: "close", tunnelId: legacyTid });
    wsLegacy.socket.destroy();
  });

  it("#9 personal hotspot LAN CIDRs (iOS 172.20.10.0/28 and Android 192.168.43.0/24) in lan_only and lan_and_public (#8485)", async () => {
    const tunnelTool = EDGE_TOOLS.find((t) => t.name === "edge_tunnel");
    expect(tunnelTool?.description).toContain("Wi-Fi/Hotspot LAN");
    expect(tunnelTool?.description).toContain("cellular/public egress");
    expect(
      ((tunnelTool?.inputSchema.properties as Record<string, { description?: string }>)?.dnsServer?.description) ?? "",
    ).toContain("Personal Hotspot");

    const h = await makeHarness();
    const callEdge = (args: Record<string, unknown>) =>
      localReq(h.localPort, "POST", "/terminals/edge", {
        authorization: `Bearer ${h.termA.token}`,
        "x-agentswitch-terminal": h.termA.id,
      }, { tool: "edge_tunnel", args });

    // 1. iOS Personal Hotspot (172.20.10.0/28) in lan_only: accepts hotspot peer, blocks public & SSRF redlines
    const openIos = await callEdge({ action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 });
    const iosTid = (JSON.parse(openIos.body.text as string) as { tunnelId: string }).tunnelId;
    const iosOk = await remotePost(h.remotePort, `/edge/tunnels/${iosTid}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      egressMode: "lan_only",
      allowedSubnet: "172.20.10.0/28",
    });
    expect(iosOk.status).toBe(200);
    expect(iosOk.body.egressMode).toBe("lan_only");
    const wsIos = (await connectRemoteWs(h.remotePort, "/edge/tunnel/ws", {
      authorization: `Bearer ${h.phoneToken}`,
      "x-edge-tunnel-id": iosTid,
      "x-edge-tunnel-token": iosOk.body.attachToken as string,
      "x-edge-pairing-epoch": h.pairingEpoch,
      "x-edge-network-epoch": "net-epoch-1",
    })).ws!;

    const stIos = await callEdge({ action: "status", tunnelId: iosTid });
    const stIosInfo = JSON.parse(stIos.body.text as string) as { state: string; egressMode: string; allowedSubnet: string };
    expect(stIosInfo.state).toBe("active");
    expect(stIosInfo.egressMode).toBe("lan_only");
    expect(stIosInfo.allowedSubnet).toBe("172.20.10.0/28");

    const iosPeerP = connectLocalStream(h.localPort, {
      "x-agentswitch-terminal-id": h.termA.id,
      "x-agentswitch-hook-token": h.termA.token,
      "x-edge-tunnel-id": iosTid,
      "x-edge-target-host": "172.20.10.2",
      "x-edge-target-port": "22",
      "x-edge-target-host-type": "ipv4",
    });
    const iosFrame = await wsIos.waitForFrame((f) => f.type === MUX_TYPE.OPEN);
    expect(JSON.parse(iosFrame.payload.toString("utf8"))).toEqual({ host: "172.20.10.2", port: 22, hostType: "ipv4" });
    wsIos.sendJson(MUX_TYPE.OPEN_OK, iosFrame.streamId, { connectedIp: "172.20.10.2", connectedPort: 22 });
    const iosPeer = await iosPeerP;
    expect(iosPeer.status).toBe(101);
    iosPeer.socket?.destroy();

    for (const blocked of ["1.1.1.1", "127.0.0.1", "169.254.169.254", "100.64.0.1", "198.18.0.1"]) {
      const denied = await connectLocalStream(h.localPort, {
        "x-agentswitch-terminal-id": h.termA.id,
        "x-agentswitch-hook-token": h.termA.token,
        "x-edge-tunnel-id": iosTid,
        "x-edge-target-host": blocked,
        "x-edge-target-port": "443",
        "x-edge-target-host-type": "ipv4",
      });
      expect(denied.status, `hotspot lan_only should block ${blocked}`).toBe(403);
      expect(denied.body).toContain("acl_denied");
    }
    await callEdge({ action: "close", tunnelId: iosTid });
    wsIos.socket.destroy();

    // 2. Android SoftAP Hotspot (192.168.43.0/24) in lan_and_public: allows hotspot peer + public, keeps SSRF redlines blocked
    const openAnd = await callEdge({ action: "open", providerId: `device:${h.phoneId}`, waitSec: 0 });
    const andTid = (JSON.parse(openAnd.body.text as string) as { tunnelId: string }).tunnelId;
    const andOk = await remotePost(h.remotePort, `/edge/tunnels/${andTid}/accept`, h.phoneToken, {
      decision: "approve",
      pairingEpoch: h.pairingEpoch,
      networkEpoch: "net-epoch-1",
      egressMode: "lan_and_public",
      allowedSubnet: "192.168.43.0/24",
    });
    expect(andOk.status).toBe(200);
    const wsAnd = (await connectRemoteWs(h.remotePort, "/edge/tunnel/ws", {
      authorization: `Bearer ${h.phoneToken}`,
      "x-edge-tunnel-id": andTid,
      "x-edge-tunnel-token": andOk.body.attachToken as string,
      "x-edge-pairing-epoch": h.pairingEpoch,
      "x-edge-network-epoch": "net-epoch-1",
    })).ws!;

    for (const host of ["192.168.43.10", "1.1.1.1"]) {
      const sp = connectLocalStream(h.localPort, {
        "x-agentswitch-terminal-id": h.termA.id,
        "x-agentswitch-hook-token": h.termA.token,
        "x-edge-tunnel-id": andTid,
        "x-edge-target-host": host,
        "x-edge-target-port": "443",
        "x-edge-target-host-type": "ipv4",
      });
      const frame = await wsAnd.waitForFrame(
        (f) => f.type === MUX_TYPE.OPEN && (JSON.parse(f.payload.toString("utf8")) as { host: string }).host === host,
      );
      wsAnd.sendJson(MUX_TYPE.OPEN_OK, frame.streamId, { connectedIp: host, connectedPort: 443 });
      const res = await sp;
      expect(res.status).toBe(101);
      res.socket?.destroy();
    }
    for (const blocked of ["127.0.0.1", "169.254.169.254", "100.64.0.1", "198.18.0.1"]) {
      const denied = await connectLocalStream(h.localPort, {
        "x-agentswitch-terminal-id": h.termA.id,
        "x-agentswitch-hook-token": h.termA.token,
        "x-edge-tunnel-id": andTid,
        "x-edge-target-host": blocked,
        "x-edge-target-port": "443",
        "x-edge-target-host-type": "ipv4",
      });
      expect(denied.status, `hotspot lan_and_public should block ${blocked}`).toBe(403);
      expect(denied.body).toContain("acl_denied");
    }
    await callEdge({ action: "close", tunnelId: andTid });
    wsAnd.socket.destroy();
  });
});

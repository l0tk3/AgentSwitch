import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer, type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { Hono } from "hono";
import { afterEach, describe, expect, it } from "vitest";
import { mountEdge } from "../src/api/edge.js";
import { markRemote } from "../src/core/caller.js";
import { buildDaemon, startRemote } from "../src/daemon.js";
import { EdgeEngine } from "../src/edge/jobs.js";
import { EDGE_TOOLS, EdgeTools } from "../src/edge/tools.js";
import {
  computeManifestHash,
  type CapabilityManifest,
  type EdgeSessionClient,
} from "../src/edge/types.js";
import { NodeBook, NODES_KEY_HEADER } from "../src/nodes/book.js";
import { DeviceStore } from "../src/remote/deviceStore.js";
import { remoteRuntime } from "../src/remote/runtime.js";
import { ensureTls } from "../src/remote/tls.js";
import { TARGETS_PATH } from "./helpers.js";

const MOBILE_PATH_CAP: CapabilityManifest = {
  id: "mobile.net.path",
  version: "1",
  title: "Mobile Network Path",
  summary: "Report already-observed mobile network path without probing.",
  riskFloor: "observe",
  modes: ["oneshot"],
  cancelable: false,
  supportsStream: false,
  targetSpec: { required: false, kind: "none" },
  authModes: ["none"],
  limits: { maxTimeoutSec: 5, maxRequestBytes: 1024, maxResponseBytes: 16384 },
  runtimeAvailability: { status: "available" },
  paramsSchema: { type: "object", properties: {}, additionalProperties: false },
  resultSchema: { type: "object" },
  approvalTemplate: { action: "Inspect observed mobile network path", extraFields: ["impactSummary"] },
};

describe("Edge v1.8.6 Part 2: deviceInfo, offline phones, local node name, accurate copy & sessionClient (#7596 #7603)", () => {
  const dirs: string[] = [];
  const cleanups: (() => void | Promise<void>)[] = [];

  afterEach(async () => {
    for (const fn of cleanups.splice(0)) await fn();
    for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
  });

  it("exposes accurate edge_list description (no nonexistent plugins, explicit non-hardware scope)", () => {
    const listTool = EDGE_TOOLS.find((t) => t.name === "edge_list")!;
    expect(listTool.description.toLowerCase()).not.toContain("plugin");
    expect(listTool.description).toContain("eSIM");
    expect(listTool.description).toContain("sessionClient");
    const kindProp = (listTool.inputSchema.properties as Record<string, { enum?: string[] }>).kind!;
    expect(kindProp.enum).toEqual(["local", "node", "mobile"]);
  });

  it("syncs local provider name dynamically after deferred nodes init and attaches non-PII local deviceInfo", async () => {
    const home = mkdtempSync(join(tmpdir(), "as-edge-meta-local-"));
    dirs.push(home);
    let currentName = "iPhoneXR.local";
    const engine = new EdgeEngine({
      home,
      nodeName: () => currentName,
      localDeviceInfo: () => ({ deviceType: "mac", model: "Mac16,1", osVersion: "macOS 15.4" }),
    });
    engine.start();
    cleanups.push(() => engine.stop());

    // Simulate nodes initializing AFTER edge.start() with real ComputerName
    currentName = "Work MacBook Pro";
    engine.refreshLocalIdentity();

    const tools = new EdgeTools({
      engine,
      scopeOf: () => ({ sessionEpoch: "S1", rooms: [] }),
    });
    const out = JSON.parse((await tools.call("T1", "edge_list", {})).text) as {
      providers: Array<{ providerId: string; name: string; deviceInfo?: { deviceType: string; model?: string; osVersion?: string } }>;
    };
    expect(out.providers).toHaveLength(1);
    expect(out.providers[0]).toMatchObject({
      providerId: "local",
      name: "Work MacBook Pro",
      deviceInfo: { deviceType: "mac", model: "Mac16,1", osVersion: "macOS 15.4" },
    });

    // Dynamic rename is reflected on next edge_list without restart
    currentName = "Studio Mac";
    const renamed = JSON.parse((await tools.call("T1", "edge_list", {})).text) as {
      providers: Array<{ name: string }>;
    };
    expect(renamed.providers[0]?.name).toBe("Studio Mac");
  });

  it("validates, persists across restart, migrates legacy DB, sanitizes deviceInfo, preserves manifestHash, and shows offline paired phones", async () => {
    const home = mkdtempSync(join(tmpdir(), "as-edge-meta-mob-"));
    dirs.push(home);
    const dbPath = join(home, "agentswitch.db");

    // Seed a pre-v1.8.6 edge_device_settings table WITHOUT `device_info_json` column to verify additive migration
    const seedDb = new DatabaseSync(dbPath);
    seedDb.exec(`
      CREATE TABLE edge_device_settings (
        device_id TEXT PRIMARY KEY,
        edge_enabled INTEGER NOT NULL DEFAULT 0,
        explicit INTEGER NOT NULL DEFAULT 0,
        pairing_epoch TEXT NOT NULL,
        event_seq INTEGER NOT NULL DEFAULT 0,
        last_acked_event_seq INTEGER NOT NULL DEFAULT 0,
        trimmed_through_seq INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      );
    `);
    seedDb.close();

    const devices = new DeviceStore({ dbPath });
    const nodeBook = new NodeBook(join(home, "nodes"));
    const iphone = devices.createDevice({ name: "iPhone", platform: "ios", tokenHash: "h-ios", role: "phone" });
    const pausedAndroid = devices.createDevice({ name: "Pixel", platform: "android", tokenHash: "h-and", role: "phone" });
    const revokedPhone = devices.createDevice({ name: "OldPhone", platform: "ios", tokenHash: "h-rev", role: "phone" });
    devices.revokeDevice(revokedPhone.id);

    const engine1 = new EdgeEngine({
      home,
      dbPath,
      pairedPhones: () => devices.listDevices(),
      localDeviceInfo: () => ({ deviceType: "mac", model: "Mac16,1", osVersion: "macOS 15.4" }),
    });
    engine1.start();
    engine1.setDeviceEnabled(iphone.id, true);
    engine1.setDeviceEnabled(pausedAndroid.id, false);

    const app = new Hono();
    mountEdge(app, { engine: engine1, devices, nodeBook });

    const phonePost = async (path: string, body: unknown, devId = iphone.id, platform = "ios") => {
      const res = await app.fetch(
        new Request(`http://local${path}`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify(body),
        }),
        markRemote({}, { deviceId: devId, platform, role: "phone" }),
      );
      return { status: res.status, body: await res.json() as Record<string, unknown> };
    };

    // Platform-mismatched deviceType (iOS claiming mac or android_phone) is rejected 400
    const spoofed = await phonePost("/edge/providers/register", {
      platform: "ios",
      deviceInfo: { deviceType: "mac", model: "Mac16,1" },
      capabilities: [MOBILE_PATH_CAP],
      canAcceptNewJob: true,
    });
    expect(spoofed.status).toBe(400);
    expect(spoofed.body.error).toBe("edge_bad_request");

    // Cross-platform spoofing (paired iOS claiming android + android_phone) is rejected 400 with zero DB/registry write
    const crossPlatformSpoof = await phonePost("/edge/providers/register", {
      platform: "android",
      deviceInfo: { deviceType: "android_phone", model: "Pixel 9" },
      capabilities: [MOBILE_PATH_CAP],
      canAcceptNewJob: true,
    });
    expect(crossPlatformSpoof.status).toBe(400);
    expect(crossPlatformSpoof.body.error).toBe("edge_bad_request");
    expect(engine1.store.getDeviceSetting(iphone.id)?.deviceInfo).toBeNull();
    expect(engine1.registry.get(`device:${iphone.id}`)).toBeNull();

    // Valid deviceInfo registers cleanly, strips C0 & C1 control chars (\u0085/\u009b), and does NOT alter manifestHash
    const expectedHash = computeManifestHash([MOBILE_PATH_CAP]);
    const reg = await phonePost("/edge/providers/register", {
      platform: "ios",
      deviceInfo: { deviceType: "iphone", model: "iPhone17,1\n\u0085\t", osVersion: "iOS\u009b18.4" },
      capabilities: [MOBILE_PATH_CAP],
      canAcceptNewJob: true,
      networkEpoch: "net-1",
    });
    expect(reg.status).toBe(200);
    expect(reg.body.provider).toMatchObject({
      providerId: `device:${iphone.id}`,
      manifestHash: expectedHash,
      deviceInfo: { deviceType: "iphone", model: "iPhone17,1", osVersion: "iOS 18.4" },
    });
    expect(JSON.stringify(engine1.store.getDeviceSetting(iphone.id)?.deviceInfo)).not.toMatch(/\p{Cc}/u);

    // Legacy mixed-case / padded Android & iPadOS platforms normalize cleanly for offline listing
    const legacyAndroid = devices.createDevice({ name: "Tab", platform: " ANDROID ", tokenHash: "h-tab", role: "phone" });
    const legacyIpad = devices.createDevice({ name: "iPad", platform: "ipados", tokenHash: "h-ipad", role: "phone" });
    engine1.setDeviceEnabled(legacyAndroid.id, true);
    engine1.setDeviceEnabled(legacyIpad.id, true);
    engine1.store.setDeviceInfo(legacyAndroid.id, { deviceType: "android_tablet", model: "Galaxy Tab" });
    expect(engine1.listProviders({ kind: "mobile", platform: "android" })).toMatchObject([
      { providerId: `device:${legacyAndroid.id}`, platform: "android", deviceInfo: { deviceType: "android_tablet", model: "Galaxy Tab" } },
    ]);
    expect(engine1.listProviders({ kind: "mobile", platform: "ios" }).find((p) => p.providerId === `device:${legacyIpad.id}`)).toMatchObject({
      providerId: `device:${legacyIpad.id}`,
      platform: "ios",
      deviceInfo: { deviceType: "ipad" },
    });
    // Legacy iPadOS client registering WITHOUT deviceInfo still resolves deviceType="ipad" (#7655)
    const legacyIpadReg = await phonePost("/edge/providers/register", {
      platform: "ios",
      capabilities: [MOBILE_PATH_CAP],
      canAcceptNewJob: true,
    }, legacyIpad.id, "ipados");
    expect(legacyIpadReg.status).toBe(200);
    expect(legacyIpadReg.body.provider).toMatchObject({
      providerId: `device:${legacyIpad.id}`,
      deviceInfo: { deviceType: "ipad" },
    });
    // Clean up extra enabled devices before checking single-iPhone restart assertion below
    engine1.setDeviceEnabled(legacyAndroid.id, false);
    engine1.setDeviceEnabled(legacyIpad.id, false);

    // Stop engine1 and start fresh engine2 (simulating Daemon restart BEFORE phone reconnects)
    engine1.stop();
    const engine2 = new EdgeEngine({
      home,
      dbPath,
      pairedPhones: () => devices.listDevices(),
      localDeviceInfo: () => ({ deviceType: "mac", model: "Mac16,1", osVersion: "macOS 15.4" }),
    });
    engine2.start();
    cleanups.push(() => {
      engine2.stop();
      devices.close();
    });

    const tools2 = new EdgeTools({
      engine: engine2,
      scopeOf: () => ({ sessionEpoch: "S2", rooms: [] }),
    });

    // Offline enabled iPhone IS visible with persisted deviceInfo; paused/revoked phones are omitted
    const mobOnly = JSON.parse((await tools2.call("T1", "edge_list", { kind: "mobile" })).text) as {
      providers: Array<{
        providerId: string;
        name: string;
        platform: string;
        deviceInfo?: { deviceType: string; model?: string; osVersion?: string };
        availability: { backhaulReady: string; canAcceptNewJob: boolean };
        capabilities: unknown[];
      }>;
    };
    expect(mobOnly.providers).toHaveLength(1);
    expect(mobOnly.providers[0]).toMatchObject({
      providerId: `device:${iphone.id}`,
      name: "iPhone",
      platform: "ios",
      deviceInfo: { deviceType: "iphone", model: "iPhone17,1", osVersion: "iOS 18.4" },
      availability: { backhaulReady: "offline", canAcceptNewJob: false },
      capabilities: [],
    });

    // Namespace filter ("pc") does not return offline mobile phones
    const pcNs = JSON.parse((await tools2.call("T1", "edge_list", { namespace: "pc" })).text) as {
      providers: Array<{ providerId: string }>;
    };
    expect(pcNs.providers.map((p) => p.providerId)).toEqual(["local"]);

    // Corrupt device_info_json degrades gracefully to platform fallback without throwing
    const rawDb = new DatabaseSync(dbPath);
    rawDb.prepare("UPDATE edge_device_settings SET device_info_json = '{bad json' WHERE device_id = ?").run(iphone.id);
    rawDb.close();
    const afterCorrupt = JSON.parse((await tools2.call("T1", "edge_list", { kind: "mobile" })).text) as {
      providers: Array<{ deviceInfo?: { deviceType: string } }>;
    };
    expect(afterCorrupt.providers[0]?.deviceInfo).toEqual({ deviceType: "iphone" });

    // Revoking device clears persisted deviceInfo
    engine2.store.setDeviceInfo(iphone.id, { deviceType: "iphone", model: "iPhone17,1" });
    expect(() => engine2.store.setDeviceInfo(iphone.id, { deviceType: "invalid_type" as never }))
      .toThrowError(expect.objectContaining({ status: 400, code: "edge_bad_request" }));
    engine2.onDeviceRevoked(iphone.id);
    expect(engine2.store.getDeviceSetting(iphone.id)?.deviceInfo).toBeNull();
  });

  it("buildDaemon wires deferred nodes.self().name, offline paired phones, and 1-hop peer deviceInfo over real HTTPS", async () => {
    const freePort = (): Promise<number> => new Promise((resolve, reject) => {
      const s = createServer();
      s.once("error", reject);
      s.listen(0, "127.0.0.1", () => { const { port } = s.address() as AddressInfo; s.close(() => resolve(port)); });
    });
    const makeNode = async (name: string) => {
      const home = mkdtempSync(join(tmpdir(), `as-edge-meta-node-${name}-`));
      dirs.push(home);
      const runtime = remoteRuntime({
        home,
        port: await freePort(),
        name,
        gate: () => null,
        tls: ensureTls(join(home, "remote")),
        addresses: async () => ({ lan: ["127.0.0.1"], tailnet: [] }),
        gateKey: async () => ({ publicKey: Buffer.alloc(32, 9).toString("base64url"), keypair: "default" }),
      });
      const d = buildDaemon({ home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { remote: runtime });
      const listener = await startRemote(d, runtime, "127.0.0.1");
      const key = readFileSync(join(home, "nodes", "key"), "utf8").trim();
      cleanups.push(async () => { await listener.close(); d.close(); });
      const local = async (method: string, path: string, json?: unknown) => {
        const res = await d.app.request(path, {
          method,
          headers: { [NODES_KEY_HEADER]: key, ...(json !== undefined ? { "content-type": "application/json" } : {}) },
          ...(json !== undefined ? { body: JSON.stringify(json) } : {}),
        });
        return { status: res.status, body: await res.json().catch(() => ({})) as Record<string, unknown> };
      };
      return { d, local };
    };

    const a = await makeNode("Alpha Studio Mac");
    const b = await makeNode("Beta Mini Mac");

    // Local provider uses nodes.self().name (NOT raw os.hostname()) immediately after buildDaemon
    const localProviders = a.d.edge.listProviders({ kind: "local" });
    expect(localProviders[0]?.name).toBe("Alpha Studio Mac");
    expect(localProviders[0]?.deviceInfo?.deviceType).toBe(process.platform === "darwin" ? "mac" : "linux_pc");

    // Paired offline phone shows up in buildDaemon edge.listProviders immediately without re-registering
    const phone = a.d.devices.createDevice({ name: "My iPhone", platform: "ios", tokenHash: "h-mob", role: "phone" });
    const mob = a.d.edge.listProviders({ kind: "mobile" });
    expect(mob).toHaveLength(1);
    expect(mob[0]).toMatchObject({
      providerId: `device:${phone.id}`,
      name: "My iPhone",
      deviceInfo: { deviceType: "iphone" },
      availability: { backhaulReady: "offline", canAcceptNewJob: false },
    });

    // 1-hop paired peer PC propagates deviceInfo via /edge/mesh/providers
    const shown = await b.local("POST", "/pairing");
    expect((await a.local("POST", "/nodes", { link: shown.body.link })).status).toBe(200);
    const peer = a.d.nodes.book.list()[0]!;
    expect((await b.local("PATCH", `/edge/devices/${peer.deviceId}`, { edgeEnabled: true })).status).toBe(200);
    const peerProviders = await a.d.edge.listPeerProviders();
    expect(peerProviders).toHaveLength(1);
    expect(peerProviders[0]).toMatchObject({
      providerId: `node:${peer.id}`,
      name: "Beta Mini Mac",
      deviceInfo: { deviceType: process.platform === "darwin" ? "mac" : "linux_pc" },
    });
  });

  it("includes active sessionClient in edge_list so normal sessions know which device the user is typing from (#7596)", async () => {
    const home = mkdtempSync(join(tmpdir(), "as-edge-meta-client-"));
    dirs.push(home);
    const engine = new EdgeEngine({
      home,
      nodeName: () => "Desk Mac",
      localDeviceInfo: () => ({ deviceType: "mac", model: "Mac16,1", osVersion: "macOS 15.4" }),
    });
    engine.start();
    cleanups.push(() => engine.stop());

    let activeClient: EdgeSessionClient | null = null;
    const tools = new EdgeTools({
      engine,
      scopeOf: () => ({ sessionEpoch: "S1", rooms: [] }),
      sessionClientOf: () => activeClient,
    });

    // Absent when no client activity recorded yet
    const noneOut = JSON.parse((await tools.call("T1", "edge_list", {})).text) as Record<string, unknown>;
    expect("sessionClient" in noneOut).toBe(false);

    // Switches to mobile client when user interacts from iPhone
    activeClient = {
      providerId: "device:eda07cf8",
      kind: "mobile",
      platform: "ios",
      name: "iPhone",
      deviceInfo: { deviceType: "iphone", model: "iPhone17,1", osVersion: "iOS 18.4" },
      edgeEnabled: true,
      lastActiveAt: 1798690000000,
    };
    const phoneOut = JSON.parse((await tools.call("T1", "edge_list", {})).text) as { sessionClient?: EdgeSessionClient };
    expect(phoneOut.sessionClient).toEqual(activeClient);

    // Switches back to local Mac when user types on Mac
    activeClient = {
      providerId: "local",
      kind: "local",
      platform: "macos",
      name: "Desk Mac",
      deviceInfo: { deviceType: "mac", model: "Mac16,1", osVersion: "macOS 15.4" },
      edgeEnabled: true,
      lastActiveAt: 1798690005000,
    };
    const macOut = JSON.parse((await tools.call("T1", "edge_list", {})).text) as { sessionClient?: EdgeSessionClient };
    expect(macOut.sessionClient?.providerId).toBe("local");
    expect(macOut.sessionClient?.deviceInfo?.deviceType).toBe("mac");
  });
});

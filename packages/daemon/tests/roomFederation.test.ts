/** Cross-node Chat Room federation unit + weak-network chaos tests (#6064, covering `check-6064.md`). */

import { Hono } from "hono";
import { createServer } from "node:https";
import type { AddressInfo } from "node:net";
import { existsSync, mkdtempSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { mountRooms } from "../src/api/rooms.js";
import type { ApiDeps } from "../src/api/shared.js";
import type { RemoteCaller } from "../src/core/caller.js";
import { defaultProtected, FEDERATION_STATE_DIR, isRoomAttachmentDenied } from "../src/core/protected.js";
import { NodeBook, type Peer } from "../src/nodes/book.js";
import { Dialer } from "../src/nodes/dial.js";
import { ensureTls } from "../src/remote/tls.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import {
  canonicalJson,
  dialerTransport,
  FederationHost,
  FederationPeer,
  resolveCallerPeer,
  sha256Hex,
  TerminalDeliveryArbiter,
  type PeerTerminalInfo,
  type PeerTransport,
} from "../src/rooms/federation.js";
import { RoomKit } from "../src/rooms/kit.js";
import type { SeatLive } from "../src/rooms/state.js";
import { MAX_LISTED, RoomStore } from "../src/rooms/store.js";

const CLEANUP: string[] = [];
const tempHome = (prefix: string): string => {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  CLEANUP.push(dir);
  return dir;
};

afterEach(() => {
  for (const d of CLEANUP.splice(0)) rmSync(d, { recursive: true, force: true });
});

type FaultHook = (dir: "A->B" | "B->A", method: string, path: string, body?: unknown) => Promise<{
  readonly dropAfterHandle?: boolean;
  readonly failBeforeHandle?: boolean;
  readonly malformed200?: boolean;
  readonly hold?: Promise<void>;
  readonly overrideStatus?: number;
} | void> | {
  readonly dropAfterHandle?: boolean;
  readonly failBeforeHandle?: boolean;
  readonly malformed200?: boolean;
  readonly hold?: Promise<void>;
  readonly overrideStatus?: number;
} | void;

function makeNode(name: string, fpSeed: string, opts?: { allowExternal?: boolean }) {
  const home = tempHome(`as-fed-${name}-`);
  const fp = sha256Hex(fpSeed);
  const store = new RoomStore(home);
  const book = new NodeBook(join(home, "nodes"));
  const prot = defaultProtected({ AGENTSWITCH_HOME: home, SECRET_GATE_HOME: join(home, "gate") });
  const terminalAlive = new Map<string, { state: SeatLive["state"]; sessionId: string | null }>();
  const deliveredPrompts: { terminal: string; text: string; mode: string }[] = [];
  let handoffBehavior: ((terminal: string, text: string, mode: string) => Promise<boolean>) | null = null;
  const seatLookup = (t: string): SeatLive | null => {
    const info = terminalAlive.get(t);
    if (!info) return null;
    return { state: info.state, card: { agent: "claude-code", name: t, cwd: home, model: null, profile: null, mode: "default", node: null } };
  };
  let hostRef: FederationHost | null = null;
  const delivery = new RoomDelivery({ store, seat: seatLookup, onLook: () => hostRef?.scheduleAll() });
  const kit = new RoomKit({ store, seat: seatLookup, delivery, protected: prot });
  const arbiter = new TerminalDeliveryArbiter();
  return {
    name,
    home,
    fp,
    store,
    book,
    prot,
    delivery,
    kit,
    arbiter,
    terminalAlive,
    deliveredPrompts,
    allowExternal: opts?.allowExternal ?? true,
    setHandoff(fn: ((terminal: string, text: string, mode: string) => Promise<boolean>) | null) { handoffBehavior = fn; },
    getHandoff() { return handoffBehavior; },
    setHost(h: FederationHost) { hostRef = h; },
  };
}

function pairNodes(a: ReturnType<typeof makeNode>, b: ReturnType<typeof makeNode>) {
  const aDevOnB = `dev-${a.name}-on-${b.name}`;
  const bDevOnA = `dev-${b.name}-on-${a.name}`;
  const peerBOnA = a.book.put({ name: b.name, kind: "mac", port: 4712, fingerprint: b.fp, lan: ["127.0.0.1"], tailnet: [], last: "127.0.0.1", gate: null, deviceId: aDevOnB, token: "tok-a-to-b", pairedAt: 1, inbound: bDevOnA });
  const peerAOnB = b.book.put({ name: a.name, kind: "mac", port: 4712, fingerprint: a.fp, lan: ["127.0.0.1"], tailnet: [], last: "127.0.0.1", gate: null, deviceId: bDevOnA, token: "tok-b-to-a", pairedAt: 1, inbound: aDevOnB });
  const callerAOnB: RemoteCaller = { deviceId: aDevOnB, role: "node", platform: "macos" };
  const callerBOnA: RemoteCaller = { deviceId: bDevOnA, role: "node", platform: "macos" };
  return { peerBOnA, peerAOnB, callerAOnB, callerBOnA };
}

function createMesh(fault?: FaultHook, clock?: { now: () => number }, opts?: { leaseVerifyMs?: number; allowExternal?: boolean }) {
  const a = makeNode("hostA", "fp-host-A", opts?.allowExternal === undefined ? undefined : { allowExternal: opts.allowExternal });
  const b = makeNode("peerB", "fp-peer-B");
  const pair = pairNodes(a, b);
  const now = clock?.now ?? Date.now;

  let hostA!: FederationHost;
  let peerB!: FederationPeer;

  const dispatchJson = async (dir: "A->B" | "B->A", method: string, path: string, body?: unknown) => {
    const f = await fault?.(dir, method, path, body);
    if (f?.failBeforeHandle) throw new Error("injected_network_failure");
    if (f?.hold) await f.hold;
    const url = new URL(`https://peer${path}`);
    const payload = (body ?? {}) as Record<string, unknown>;
    let res: { readonly status: number; readonly body: Record<string, unknown> };
    if (dir === "A->B") {
      if (url.pathname === "/rooms/federation/bind") res = peerB.handleBind(pair.callerAOnB, payload);
      else if (url.pathname === "/rooms/federation/unbind") res = peerB.handleUnbind(pair.callerAOnB, payload);
      else if (url.pathname === "/rooms/federation/deliver") res = peerB.handleDeliver(pair.callerAOnB, payload);
      else res = { status: 404, body: { ok: false } };
    } else {
      if (url.pathname === "/rooms/federation/rpc") res = hostA.handleRpc(pair.callerBOnA, payload);
      else if (url.pathname === "/rooms/federation/delivery-state") res = hostA.handleDeliveryState(pair.callerBOnA, payload);
      else if (url.pathname === "/rooms/federation/turn-end") res = hostA.handleTurnEnd(pair.callerBOnA, payload);
      else if (url.pathname === "/rooms/federation/lease") {
        const deliveryIds = url.searchParams.getAll("deliveryId");
        res = hostA.handleLeaseCheck(pair.callerBOnA, url.searchParams.get("roomId") ?? "", url.searchParams.get("member") ?? "", Number(url.searchParams.get("leaseEpoch") ?? "0"), deliveryIds);
      }
      else if (url.pathname === "/rooms/federation/reconcile") {
        res = hostA.handleReconcile(pair.callerBOnA, payload);
      }
      else if (/^\/rooms\/federation\/[^/]+\/manifest$/.test(url.pathname)) {
        const roomId = url.pathname.split("/")[3]!;
        const sc = (url.searchParams.get("scope") ?? "all") as "record" | "files" | "all";
        res = hostA.handleManifest(pair.callerBOnA, roomId, url.searchParams.get("member") ?? "", Number(url.searchParams.get("leaseEpoch") ?? "0"), sc);
      } else res = { status: 404, body: { ok: false } };
    }
    if (f?.dropAfterHandle) throw new Error("injected_drop_after_commit");
    if (f?.malformed200) return { status: 200, body: {} };
    if (f?.overrideStatus) return { status: f.overrideStatus, body: res.body };
    return res;
  };

  const dispatchBytes = async (dir: "A->B" | "B->A", method: string, path: string, reqOpts?: { readonly body?: Buffer }) => {
    const f = await fault?.(dir, method, path, reqOpts?.body);
    if (f?.failBeforeHandle) throw new Error("injected_network_failure");
    if (f?.hold) await f.hold;
    const url = new URL(`https://peer${path}`);
    if (dir === "B->A" && /^\/rooms\/federation\/[^/]+\/blob$/.test(url.pathname)) {
      const roomId = url.pathname.split("/")[3]!;
      const sc = (url.searchParams.get("scope") ?? "file") as "record" | "file" | "attachment";
      const out = hostA.handleBlob(pair.callerBOnA, roomId, url.searchParams.get("member") ?? "", Number(url.searchParams.get("leaseEpoch") ?? "0"), sc, url.searchParams.get("path") ?? "");
      if (f?.dropAfterHandle) throw new Error("injected_drop_after_blob");
      return { status: out.status, body: out.body, headers: out.headers ?? {} };
    }
    if (dir === "B->A" && /^\/rooms\/federation\/[^/]+\/upload$/.test(url.pathname)) {
      const roomId = url.pathname.split("/")[3]!;
      const out = hostA.handleUpload(pair.callerBOnA, roomId, url.searchParams.get("member") ?? "", Number(url.searchParams.get("leaseEpoch") ?? "0"), url.searchParams.get("uploadId") ?? "", url.searchParams.get("name") ?? "file.bin", reqOpts?.body ?? Buffer.alloc(0));
      if (f?.dropAfterHandle) throw new Error("injected_drop_after_upload");
      return { status: out.status, body: Buffer.from(JSON.stringify(out.body)), headers: {} };
    }
    return { status: 404, body: Buffer.alloc(0), headers: {} };
  };

  const transportA: PeerTransport = {
    json: (_peer: Peer, method, path, body) => dispatchJson("A->B", method, path, body),
    bytes: (_peer: Peer, method, path, reqOpts) => dispatchBytes("A->B", method, path, reqOpts),
  };
  const transportB: PeerTransport = {
    json: (_peer: Peer, method, path, body) => dispatchJson("B->A", method, path, body),
    bytes: (_peer: Peer, method, path, reqOpts) => dispatchBytes("B->A", method, path, reqOpts),
  };

  hostA = new FederationHost({
    store: a.store,
    delivery: a.delivery,
    kit: a.kit,
    book: a.book,
    transport: transportA,
    selfInfo: () => ({ name: a.name, fingerprint: a.fp }),
    protected: a.prot,
    allowExternalAttachment: () => a.allowExternal,
    now,
    random: () => 0.5,
  });
  a.setHost(hostA);

  const buildPeer = () => new FederationPeer({
    home: b.home,
    book: b.book,
    transport: transportB,
    arbiter: b.arbiter,
    protected: b.prot,
    terminalInfo: (t) => b.terminalAlive.get(t) ?? null,
    handoffToTerminal: async (terminal, text, mode) => {
      const custom = b.getHandoff();
      if (custom) return custom(terminal, text, mode);
      b.deliveredPrompts.push({ terminal, text, mode });
      return true;
    },
    now,
    leaseVerifyMs: opts?.leaseVerifyMs ?? 15_000,
  });
  peerB = buildPeer();
  const restartPeer = () => { peerB = buildPeer(); return peerB; };

  return { a, b, pair, hostA, get peerB() { return peerB; }, restartPeer, transportA, transportB };
}

describe("cross-node room federation & weak-network chaos (#6064)", () => {
  it("protects rooms/federation in readDenied and never collides remote seats with user seat", async () => {
    const mesh = createMesh();
    const fedPath = join(mesh.b.home, "rooms", FEDERATION_STATE_DIR, "bindings.json");
    expect(isRoomAttachmentDenied(fedPath, join(mesh.b.home, "remote-rooms", mesh.pair.peerAOnB.id, "r1"), mesh.b.prot)).toBe(true);

    const room = mesh.a.store.create({ name: "alpha" });
    mesh.b.terminalAlive.set("tb1", { state: "idle", sessionId: "sess-1" });
    const seat = await mesh.hostA.seatRemoteMember(room.id, {
      nodeId: mesh.pair.peerBOnA.id,
      terminal: "tb1",
      was: { agent: "claude-code", name: "worker-b", cwd: "/proj", model: null, profile: null },
    });
    expect(seat.terminal).toBeUndefined();
    expect(seat.remote.leaseEpoch).toBe(1);
    expect(seat.canAdd).toBe(false);
    // User seat remains intact with kind:"user" and terminal:undefined.
    expect(mesh.a.store.get(room.id).seats.find((s) => s.handle === "you")?.kind).toBe("user");
    // Remote admin is disabled in Phase 1.
    const binding = mesh.peerB.listBindings("tb1")[0]!;
    const adminRes = await mesh.peerB.callRpc(binding.key, "room_admin", { action: "rooms" });
    expect(adminRes.status).toBe(403);
    expect(adminRes.error).toBe("remote_admin_disabled");
    mesh.hostA.close();
  });

  it("deduplicates room_post & room_read across lost replies, rejects payload mismatch (409) and expired op_floor (409)", async () => {
    let dropNextPost = true;
    let dropNextRead = true;
    const mesh = createMesh((dir, _m, path, body) => {
      const b = body as Record<string, unknown> | undefined;
      if (dir === "B->A" && path === "/rooms/federation/rpc" && b?.tool === "room_post" && dropNextPost) {
        dropNextPost = false;
        return { dropAfterHandle: true };
      }
      if (dir === "B->A" && path === "/rooms/federation/rpc" && b?.tool === "room_read" && dropNextRead) {
        dropNextRead = false;
        return { dropAfterHandle: true };
      }
    });

    const room = mesh.a.store.create({ name: "idempotent-room" });
    mesh.b.terminalAlive.set("tb1", { state: "idle", sessionId: "s1" });
    const seat = await mesh.hostA.seatRemoteMember(room.id, {
      nodeId: mesh.pair.peerBOnA.id, terminal: "tb1",
      was: { agent: "claude-code", name: "bob", cwd: "/w", model: null, profile: null },
    });
    const binding = mesh.peerB.listBindings("tb1")[0]!;

    // 1. room_post drops after commit on attempt 1 -> automatic retry with same opId succeeds with SINGLE seq=1!
    const postRes = await mesh.peerB.callRpc(binding.key, "room_post", { text: "hello once" }, { opId: "op-post-1", opSeq: 1, retries: 1 });
    expect(postRes.ok).toBe(true);
    expect(mesh.a.store.messages(room.id).map((m) => m.seq)).toEqual([1]);

    // 2. Reusing same opId with DIFFERENT text -> 409 Conflict!
    const conflict = await mesh.peerB.callRpc(binding.key, "room_post", { text: "mutated text" }, { opId: "op-post-1", opSeq: 1, retries: 0 });
    expect(conflict.status).toBe(409);
    expect(conflict.error).toBe("op_id_payload_mismatch");
    expect(mesh.a.store.messages(room.id)).toHaveLength(1);

    // 3. Same text with a NEW opId is allowed (seq=2).
    const post2 = await mesh.peerB.callRpc(binding.key, "room_post", { text: "hello once" }, { opId: "op-post-2", opSeq: 2, retries: 0 });
    expect(post2.ok).toBe(true);
    expect(mesh.a.store.messages(room.id).map((m) => m.seq)).toEqual([1, 2]);

    // 4. room_read drops AFTER markRead ran, then a new message arrives before retry:
    // Retry with same opId recovers first batch; next fresh read gets the newer message!
    mesh.a.store.post(room.id, { from: "you", text: "@bob first-unread" });
    const failedRead = await mesh.peerB.callRpc(binding.key, "room_read", {}, { opId: "op-read-1", opSeq: 3, retries: 0 });
    expect(failedRead.ok).toBe(false);
    // Meanwhile a second message arrives!
    mesh.a.store.post(room.id, { from: "you", text: "@bob second-unread" });
    const recoveredRead = await mesh.peerB.callRpc(binding.key, "room_read", {}, { opId: "op-read-1", opSeq: 3, retries: 0 });
    expect(recoveredRead.ok).toBe(true);
    expect(recoveredRead.answer?.text).toContain("first-unread");
    const nextRead = await mesh.peerB.callRpc(binding.key, "room_read", {}, { opId: "op-read-2", opSeq: 4, retries: 0 });
    expect(nextRead.ok).toBe(true);
    expect(nextRead.answer?.text).toContain("second-unread");

    // 5. Advancing op_floor rejects pruned old opSeq as 409 op_expired instead of re-running!
    mesh.a.store.federationDb.advanceFederationOpFloor(room.id, seat.member, seat.remote.leaseEpoch, 10);
    const expired = await mesh.peerB.callRpc(binding.key, "room_post", { text: "old replay" }, { opId: "op-old-5", opSeq: 5, retries: 0 });
    expect(expired.status).toBe(409);
    expect(expired.error).toBe("op_expired");
    mesh.hostA.close();
  });

  it("enforces frozen batches, malformed-200 rejection, out-of-order monotonic phases, and handing->uncertain crash recovery", async () => {
    let deliverMode: "drop" | "malformed200" | "ok" = "drop";
    const mesh = createMesh((dir, _m, path) => {
      if (dir === "A->B" && path === "/rooms/federation/deliver") {
        if (deliverMode === "drop") return { dropAfterHandle: true };
        if (deliverMode === "malformed200") return { malformed200: true };
      }
    });

    const room = mesh.a.store.create({ name: "delivery-chaos" });
    mesh.b.terminalAlive.set("tb1", { state: "idle", sessionId: "s1" });
    const seat = await mesh.hostA.seatRemoteMember(room.id, {
      nodeId: mesh.pair.peerBOnA.id, terminal: "tb1",
      was: { agent: "claude-code", name: "bob", cwd: "/w", model: null, profile: null },
    });
    const binding = mesh.peerB.listBindings("tb1")[0]!;

    // Post #1; A sends deliver -> B persists inbox, reply DROPS.
    mesh.a.store.post(room.id, { from: "you", text: "@bob task-one" });
    const attempt1 = await mesh.hostA.deliverSeatOnce(room.id, seat.member, seat.remote.leaseEpoch);
    expect(attempt1.ok).toBe(false);
    // Receipt MUST stay `sent` (NOT `delivered`) on A!
    expect(mesh.a.store.get(room.id).receipts["1"]?.bob).toBe("sent");
    expect(mesh.peerB.inboxOf(binding.key)).toHaveLength(1);

    // Post #2 while batch [1] is still unsettled -> A MUST NOT merge [1] into [1,2]!
    mesh.a.store.post(room.id, { from: "you", text: "@bob task-two" });
    // Malformed HTTP 200 `{}` is NOT treated as ACK!
    deliverMode = "malformed200";
    const attempt2 = await mesh.hostA.deliverSeatOnce(room.id, seat.member, seat.remote.leaseEpoch);
    expect(attempt2.ok).toBe(false);
    expect(attempt2.deliveryId).toBe(attempt1.deliveryId);
    expect(mesh.a.store.get(room.id).receipts["1"]?.bob).toBe("sent");

    // Now deliver succeeds with SAME deliveryId -> B deduplicates, A advances #1 to `delivered`!
    deliverMode = "ok";
    const attempt3 = await mesh.hostA.deliverSeatOnce(room.id, seat.member, seat.remote.leaseEpoch);
    expect(attempt3.ok).toBe(true);
    expect(attempt3.deliveryId).toBe(attempt1.deliveryId);
    expect(attempt3.phase).toBe("peer_accepted");
    expect(mesh.a.store.get(room.id).receipts["1"]?.bob).toBe("delivered");
    // #2 is untouched in its own separate batch.
    expect(mesh.a.store.get(room.id).receipts["2"]?.bob).toBe("sent");
    expect(mesh.peerB.inboxOf(binding.key)).toHaveLength(1);

    // Pump B's inbox -> hands #1 ONCE to terminal.
    const pumped = await mesh.peerB.pumpInbox(binding.key);
    expect(pumped.handed).toEqual([attempt1.deliveryId]);
    expect(mesh.b.deliveredPrompts).toHaveLength(1);

    // Freeze & deliver batch [2], then settle batch [1] via turn-end -> ONLY #1 clears, #2 stays delivered!
    const batch2 = await mesh.hostA.deliverSeatOnce(room.id, seat.member, seat.remote.leaseEpoch);
    expect(batch2.ok).toBe(true);
    expect(mesh.a.store.get(room.id).receipts["2"]?.bob).toBe("delivered");

    const te = await mesh.peerB.sendTurnEnd(binding.key, [attempt1.deliveryId!]);
    expect(te.ok).toBe(true);
    expect(mesh.a.store.get(room.id).receipts["1"]).toBeUndefined();
    expect(mesh.a.store.get(room.id).receipts["2"]?.bob).toBe("delivered");

    // Out-of-order late `handed` report for already-settled batch [1] MUST NOT regress it back to `delivered`!
    const lateHanded = mesh.hostA.handleDeliveryState(mesh.pair.callerBOnA, {
      roomId: room.id, member: seat.member, leaseEpoch: seat.remote.leaseEpoch, deliveryId: attempt1.deliveryId!, phase: "handed",
    });
    expect(lateHanded.status).toBe(200);
    expect(lateHanded.body.phase).toBe("settled");
    expect(mesh.a.store.get(room.id).receipts["1"]).toBeUndefined();

    // Simulate crash during `handing` on B for batch [2]: write handing and crash (never resolves), then restart B!
    mesh.b.setHandoff(async () => { throw new Error("simulated_crash_mid_pty"); });
    // First pump marks batch [2] uncertain (or persist handing directly and restart):
    const b2Inbox = [...mesh.peerB.inboxOf(binding.key)];
    const b2Entry = b2Inbox.find((e) => e.deliveryId === batch2.deliveryId)!;
    b2Entry.phase = "handing";
    const inboxHash = sha256Hex(`${binding.key}:${binding.leaseEpoch}`).slice(0, 32);
    writeFileSync(join(mesh.b.home, "rooms", FEDERATION_STATE_DIR, "inbox", `${inboxHash}.json`), JSON.stringify(b2Inbox));

    // Restart peer B -> startup recovery MUST turn `handing` -> `uncertain` and NEVER auto-retype into terminal!
    mesh.b.setHandoff(null);
    const restarted = mesh.restartPeer();
    expect(restarted.inboxOf(binding.key).find((e) => e.deliveryId === batch2.deliveryId)?.phase).toBe("uncertain");
    const afterRestart = await restarted.pumpInbox(binding.key);
    expect(afterRestart.handed).toEqual([]);
    expect(afterRestart.uncertain).toEqual([batch2.deliveryId!]);
    expect(mesh.b.deliveredPrompts).toHaveLength(1); // Still 1: batch [2] was NOT blindly re-typed!
    expect(mesh.a.store.federationDb.federationDelivery(batch2.deliveryId!)?.phase).toBe("uncertain");
    mesh.hostA.close();
  });

  it("redacts cached reads on delete/clear, enforces leaseEpoch 410 + revoked tombstones + offline-kick pause + ref-counted mirrors", async () => {
    let fakeNow = 10_000;
    let blockLeaseCheck = false;
    const mesh = createMesh((dir, _m, path) => {
      if (blockLeaseCheck && dir === "B->A" && path.startsWith("/rooms/federation/lease")) {
        return { failBeforeHandle: true };
      }
    }, { now: () => fakeNow }, { leaseVerifyMs: 5_000 });

    const room = mesh.a.store.create({ name: "lifecycle" });
    mesh.b.terminalAlive.set("tb1", { state: "idle", sessionId: "s1" });
    mesh.b.terminalAlive.set("tb2", { state: "idle", sessionId: "s2" });
    const seat1 = await mesh.hostA.seatRemoteMember(room.id, {
      nodeId: mesh.pair.peerBOnA.id, terminal: "tb1",
      was: { agent: "claude-code", name: "b1", cwd: "/w", model: null, profile: null },
    });
    const seat2 = await mesh.hostA.seatRemoteMember(room.id, {
      nodeId: mesh.pair.peerBOnA.id, terminal: "tb2",
      was: { agent: "claude-code", name: "b2", cwd: "/w", model: null, profile: null },
    });
    const bind1 = mesh.peerB.listBindings("tb1")[0]!;
    const bind2 = mesh.peerB.listBindings("tb2")[0]!;

    // 1. Delete bumps contentRev and redacts cached room_read without resurrecting deleted words!
    const m = mesh.a.store.post(room.id, { from: "you", text: "@b1 secret-to-delete" });
    const r1 = await mesh.peerB.callRpc(bind1.key, "room_read", {}, { opId: "op-r-del", opSeq: 1 });
    expect(r1.answer?.text).toContain("secret-to-delete");
    const revBefore = mesh.a.store.get(room.id).contentRev ?? 0;
    mesh.a.store.deleteMessage(room.id, m.seq);
    expect((mesh.a.store.get(room.id).contentRev ?? 0)).toBeGreaterThan(revBefore);
    const replayAfterDelete = await mesh.peerB.callRpc(bind1.key, "room_read", {}, { opId: "op-r-del", opSeq: 1 });
    expect(replayAfterDelete.ok).toBe(true);
    expect(replayAfterDelete.answer?.text).not.toContain("secret-to-delete");

    // 2. Two seats on B share mirror -> unbinding seat1 MUST NOT delete mirror while seat2 is active!
    writeFileSync(join(mesh.a.store.folder(room.id), "shared.txt"), "hello-shared");
    await mesh.peerB.syncMirror(bind1.key, "all");
    const mirrorPath = join(mesh.peerB.mirrorDir(bind1.hostNodeId, room.id), "files", "shared.txt");
    expect(existsSync(mirrorPath)).toBe(true);

    await mesh.hostA.unseatRemote(room.id, seat1.handle);
    // Also verify delayed old bind(leaseEpoch:1) CANNOT resurrect seat1 because of revoked tombstone!
    const lateBind = mesh.peerB.handleBind(mesh.pair.callerAOnB, {
      roomId: room.id, roomName: room.name, member: seat1.member, handle: seat1.handle, leaseEpoch: 1, terminal: "tb1", hostFingerprint: mesh.a.fp,
    });
    expect(lateBind.status).toBe(410);
    // Mirror MUST still exist for seat2!
    expect(existsSync(mirrorPath)).toBe(true);

    // 3. Offline-kick boundary: seat2 receives delivery, then goes offline past leaseVerifyMs, while A kicks seat2!
    mesh.a.store.post(room.id, { from: "you", text: "@b2 offline-msg" });
    await mesh.hostA.deliverSeatOnce(room.id, seat2.member, seat2.remote.leaseEpoch);
    // Simulate A kicking seat2 while unbind is lost over network (unseat on store directly).
    mesh.a.store.unseat(room.id, seat2.handle);
    fakeNow += 20_000; // Past leaseVerifyMs!
    blockLeaseCheck = true;
    // While offline, B MUST pause local handoff!
    const paused = await mesh.peerB.pumpInbox(bind2.key);
    expect(paused.handed).toEqual([]);
    expect(mesh.b.deliveredPrompts).toHaveLength(0);
    // When network returns, B verifies lease -> gets 410 -> drops inbox, unbinds, and removes mirror (last seat gone)!
    blockLeaseCheck = false;
    const afterReconnect = await mesh.peerB.pumpInbox(bind2.key);
    expect(afterReconnect.revoked).toBe(true);
    expect(afterReconnect.handed).toEqual([]);
    expect(mesh.b.deliveredPrompts).toHaveLength(0);
    expect(existsSync(mesh.peerB.mirrorDir(bind2.hostNodeId, room.id))).toBe(false);
    mesh.hostA.close();
  });

  it("isolates multi-host same roomId, catches equal-size/mtime replacements, respects truncated manifest, and enforces upload/FileScope guards", async () => {
    const mesh1 = createMesh(undefined, undefined, { allowExternal: false });
    const hostC = makeNode("hostC", "fp-host-C");
    // Pair hostC with the SAME peerB from mesh1!
    const pairC = pairNodes(hostC, mesh1.b);
    let hostCFed!: FederationHost;
    const transportC: PeerTransport = {
      json: async (_p, _m, path, body) => {
        const url = new URL(`https://peer${path}`);
        if (url.pathname === "/rooms/federation/bind") return mesh1.peerB.handleBind(pairC.callerAOnB, (body ?? {}) as Record<string, unknown>);
        if (url.pathname === "/rooms/federation/unbind") return mesh1.peerB.handleUnbind(pairC.callerAOnB, (body ?? {}) as Record<string, unknown>);
        return { status: 404, body: {} };
      },
      bytes: async () => ({ status: 404, body: Buffer.alloc(0), headers: {} }),
    };
    hostCFed = new FederationHost({
      store: hostC.store, delivery: hostC.delivery, kit: hostC.kit, book: hostC.book,
      transport: transportC, selfInfo: () => ({ name: hostC.name, fingerprint: hostC.fp }),
      protected: hostC.prot,
    });
    const roomA = mesh1.a.store.create({ name: "same-id-A" });
    // Create room on hostC and verify mirror dirs for A and C have distinct hostNodeIds even for identical roomId!
    expect(mesh1.pair.peerAOnB.id).not.toBe(pairC.peerAOnB.id);
    expect(mesh1.peerB.mirrorDir(mesh1.pair.peerAOnB.id, roomA.id)).not.toBe(mesh1.peerB.mirrorDir(pairC.peerAOnB.id, roomA.id));

    mesh1.b.terminalAlive.set("tb1", { state: "idle", sessionId: "s1" });
    const seat = await mesh1.hostA.seatRemoteMember(roomA.id, {
      nodeId: mesh1.pair.peerBOnA.id, terminal: "tb1",
      was: { agent: "claude-code", name: "bob", cwd: "/w", model: null, profile: null },
    });
    const bind = mesh1.peerB.listBindings("tb1")[0]!;

    // 1. Equal-size, equal-mtime file replacement caught via real SHA-256!
    const hostFile = join(mesh1.a.store.folder(roomA.id), "a.txt");
    writeFileSync(hostFile, "first");
    utimesSync(hostFile, 1700000000, 1700000000);
    await mesh1.peerB.syncMirror(bind.key, "all");
    const mirroredFile = join(mesh1.peerB.mirrorDir(bind.hostNodeId, roomA.id), "files", "a.txt");
    expect(readFileSync(mirroredFile, "utf8")).toBe("first");

    writeFileSync(hostFile, "later"); // Same length (5) and exact same mtime!
    utimesSync(hostFile, 1700000000, 1700000000);
    const s2 = await mesh1.peerB.syncMirror(bind.key, "all");
    expect(s2.downloaded).toBeGreaterThanOrEqual(1);
    expect(readFileSync(mirroredFile, "utf8")).toBe("later");

    // 2. Truncated manifest (more === true, > MAX_LISTED files) MUST NOT delete previously synced local files!
    for (let i = 0; i < MAX_LISTED + 2; i++) {
      writeFileSync(join(mesh1.a.store.folder(roomA.id), `f-${String(i).padStart(4, "0")}.txt`), `v${i}`);
    }
    const s3 = await mesh1.peerB.syncMirror(bind.key, "files");
    expect(s3.complete).toBe(false);
    expect(s3.deleted).toBe(0);
    expect(existsSync(mirroredFile)).toBe(true);

    // 3. Remote room_post rejects raw host paths (400) and foreign uploadIds (403); local upload succeeds!
    const rawHostAttack = mesh1.hostA.handleRpc(mesh1.pair.callerBOnA, {
      roomId: roomA.id, member: seat.member, leaseEpoch: seat.remote.leaseEpoch,
      opId: "op-raw", opSeq: 1, tool: "room_post", args: { text: "steal", files: ["/etc/hosts"] },
    });
    expect(rawHostAttack.status).toBe(400);
    const foreignUpload = mesh1.hostA.handleRpc(mesh1.pair.callerBOnA, {
      roomId: roomA.id, member: seat.member, leaseEpoch: seat.remote.leaseEpoch,
      opId: "op-for", opSeq: 2, tool: "room_post", args: { text: "forged" }, uploadIds: ["u-nonexistent"],
    });
    expect(foreignUpload.status).toBe(403);

    // Legitimate local file upload from B -> A via callRpc!
    const localShot = join(tempHome("as-user-file-"), "shot.txt");
    writeFileSync(localShot, "screenshot-bytes");
    const upPost = await mesh1.peerB.callRpc(bind.key, "room_post", { text: "see attached", files: [localShot] });
    expect(upPost.ok).toBe(true);
    const postedMsg = mesh1.a.store.messages(roomA.id).find((m) => m.text === "see attached")!;
    expect(postedMsg.files).toHaveLength(1);
    expect(postedMsg.files![0]!.startsWith(mesh1.a.store.folder(roomA.id))).toBe(true);

    // 4. External attachment denied when allowExternalAttachment (FileScope / files-off) returns false!
    const extDir = tempHome("as-ext-");
    const extFile = join(extDir, "secret-outside.txt");
    writeFileSync(extFile, "outside");
    mesh1.a.store.post(roomA.id, { from: "you", text: "ext", files: [extFile] });
    const extBlob = mesh1.hostA.handleBlob(mesh1.pair.callerBOnA, roomA.id, seat.member, seat.remote.leaseEpoch, "attachment", extFile);
    expect(extBlob.status).toBe(403);
    expect(extBlob.error).toBe("file_scope_denied");

    // 5. Reconcile prunes orphan binding on B that A doesn't recognize!
    const orphanBind = mesh1.peerB.handleBind(pairC.callerAOnB, {
      roomId: "orphan1234", roomName: "Orphan", member: "m-orphan", handle: "bob", leaseEpoch: 1, terminal: "tb1", hostFingerprint: hostC.fp,
    });
    expect(orphanBind.status).toBe(200);
    expect(mesh1.peerB.listBindings("tb1")).toHaveLength(2);
    // Wire B->C reconcile call:
    const recRes = hostCFed.handleReconcile(pairC.callerBOnA);
    expect(recRes.body.bindings).toEqual([]);

    mesh1.hostA.close();
    hostCFed.close();
  });

  it("handles real loopback HTTPS + Dialer warm-socket ECONNRESET replay with zero duplicate messages (#6070)", async () => {
    const a = makeNode("tlsA", "fp-tls-A");
    const b = makeNode("tlsB", "fp-tls-B");
    const tlsA = ensureTls(tempHome("as-fed-tls-"));
    const aDevOnB = "dev-tlsA-on-tlsB";
    const bDevOnA = "dev-tlsB-on-tlsA";
    const callerBOnA: RemoteCaller = { deviceId: bDevOnA, role: "node", platform: "macos" };
    const callerAOnB: RemoteCaller = { deviceId: aDevOnB, role: "node", platform: "macos" };

    let hostA!: FederationHost;
    let hits = 0;
    const server = createServer({ key: tlsA.key, cert: tlsA.cert }, (req, res) => {
      if (req.url === "/healthz") { res.end("{}"); return; }
      let raw = "";
      req.setEncoding("utf8");
      req.on("data", (chunk) => { raw += chunk; });
      req.on("end", () => {
        if (req.url === "/rooms/federation/rpc") {
          hits++;
          const out = hostA.handleRpc(callerBOnA, JSON.parse(raw) as Record<string, unknown>);
          // Drop connection AFTER hostA committed on the warm socket -> Dialer replays the exact POST automatically!
          if (hits === 1) { res.destroy(); return; }
          res.statusCode = out.status;
          res.setHeader("content-type", "application/json");
          res.end(JSON.stringify(out.body));
          return;
        }
        res.statusCode = 404;
        res.end("{}");
      });
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const port = (server.address() as AddressInfo).port;
    const dialer = new Dialer();
    try {
      const peerBOnA = a.book.put({ name: "tlsB", kind: "mac", port, fingerprint: b.fp, lan: ["127.0.0.1"], tailnet: [], last: "127.0.0.1", gate: null, deviceId: aDevOnB, token: "tok", pairedAt: 1, inbound: bDevOnA });
      b.book.put({ name: "tlsA", kind: "mac", port, fingerprint: tlsA.fingerprint, lan: ["127.0.0.1"], tailnet: [], last: "127.0.0.1", gate: null, deviceId: bDevOnA, token: "tok", pairedAt: 1, inbound: aDevOnB });

      const peerB = new FederationPeer({
        home: b.home, book: b.book, transport: dialerTransport(dialer), arbiter: b.arbiter, protected: b.prot,
        terminalInfo: (t) => b.terminalAlive.get(t) ?? null, handoffToTerminal: async () => true,
      });
      hostA = new FederationHost({
        store: a.store, delivery: a.delivery, kit: a.kit, book: a.book,
        transport: {
          json: async (_p, _m, path, body) => path === "/rooms/federation/bind" ? peerB.handleBind(callerAOnB, (body ?? {}) as Record<string, unknown>) : { status: 404, body: {} },
          bytes: async () => ({ status: 404, body: Buffer.alloc(0), headers: {} }),
        },
        selfInfo: () => ({ name: "tlsA", fingerprint: tlsA.fingerprint }),
        protected: a.prot,
      });

      const room = a.store.create({ name: "tls-warm" });
      b.terminalAlive.set("tb1", { state: "idle", sessionId: "s1" });
      await hostA.seatRemoteMember(room.id, {
        nodeId: peerBOnA.id, terminal: "tb1",
        was: { agent: "claude-code", name: "bob", cwd: "/w", model: null, profile: null },
      });
      const bind = peerB.listBindings("tb1")[0]!;

      // Warm the pinned keep-alive socket first, then issue ONE callRpc (retries: 0) so Dialer's internal replay triggers!
      await dialer.json({ host: "127.0.0.1", port, fingerprint: tlsA.fingerprint }, "GET", "/healthz");
      const res = await peerB.callRpc(bind.key, "room_post", { text: "warm-socket-once" }, { retries: 0 });
      expect(hits).toBe(2); // Dialer genuinely replayed the POST on the wire!
      expect(res.ok).toBe(true);
      expect(a.store.messages(room.id).map((m) => ({ seq: m.seq, text: m.text }))).toEqual([{ seq: 1, text: "warm-socket-once" }]);
      hostA.close();
    } finally {
      dialer.close();
      server.close();
      server.closeAllConnections();
    }
  });

  it("survives all 7 B-side async interleaving races: concurrent deliver during write/ack, unbind/session-change mid-handoff, duplicate/higher bind, and in-flight reconcile (#6080)", async () => {
    const gate = () => {
      let open!: () => void;
      const wait = new Promise<void>((r) => { open = r; });
      return { open, wait };
    };
    const setupPeer = () => {
      const home = tempHome("as-fed-interleave-");
      const book = new NodeBook(join(home, "nodes"));
      const host = book.put({ name: "host", kind: "mac", port: 4712, fingerprint: sha256Hex("a"), lan: ["127.0.0.1"], tailnet: [], last: null, gate: null, deviceId: "B", token: "test", pairedAt: 1, inbound: "A" });
      const caller: RemoteCaller = { deviceId: "A", role: "node" };
      const ran: string[] = [];
      const ctrl = { session: "first", beforeWrite: async () => {}, beforeAck: async () => {}, beforeList: async () => {} };
      const transport: PeerTransport = {
        async json(_peer, _method, path, body) {
          if (path.endsWith("/reconcile")) {
            await ctrl.beforeList();
            return { status: 200, body: { ok: true, bindings: [] } };
          }
          if (path.endsWith("/delivery-state")) {
            await ctrl.beforeAck();
            return { status: 200, body: { ok: true, deliveryId: (body as { deliveryId: string }).deliveryId } };
          }
          return { status: 200, body: { ok: true, leaseEpoch: 1, clearedSeq: 0, contentRev: 1 } };
        },
        async bytes() { throw new Error("unexpected"); },
      };
      const peer = new FederationPeer({
        home, book, transport, arbiter: new TerminalDeliveryArbiter(), now: () => 1000,
        terminalInfo: () => ({ state: "idle", sessionId: ctrl.session }),
        handoffToTerminal: async (_, text) => { ran.push(text); await ctrl.beforeWrite(); return true; },
      });
      const seat = { roomId: "abc123", member: "member1", leaseEpoch: 1 };
      const bind = (epoch = 1) => peer.handleBind(caller, { ...seat, leaseEpoch: epoch, terminal: "terminal1", handle: "bob" });
      const key = () => peer.listBindings()[0]!.key;
      const deliver = (n: number) => {
        const msg = { ...seat, seqs: [n], text: `test${n}`, mode: "wake" };
        return peer.handleDeliver(caller, { ...msg, deliveryId: `d:abc123:member1:1:${n}`, payloadHash: sha256Hex(canonicalJson(msg)), contentRev: 1, clearedSeq: 0 });
      };
      return { peer, host, bind, deliver, key, ran, ctrl, unbind: () => peer.handleUnbind(caller, seat) };
    };

    // 1 & 2: 200-accepted second entry survives concurrent write AND concurrent delivery-state ack of first entry.
    for (const phase of ["beforeWrite", "beforeAck"] as const) {
      const { peer, bind, deliver, key, ctrl, ran } = setupPeer();
      expect(bind().status).toBe(200);
      expect(deliver(1).status).toBe(200);
      const entered = gate(), resume = gate();
      ctrl[phase] = async () => { entered.open(); await resume.wait; };
      const p1 = peer.pumpInbox(key());
      await entered.wait;
      expect(deliver(2).status).toBe(200);
      const p2 = phase === "beforeWrite" ? peer.pumpInbox(key()) : Promise.resolve();
      resume.open();
      await Promise.all([p1, p2]);
      await peer.pumpInbox(key());
      expect(ran).toEqual(["test1", "test2"]);
    }

    // 3 & 4: Queued second handoff stops after unbind OR session change during first handoff; unbind leaves empty inbox.
    for (const change of ["unbind", "session"] as const) {
      const { peer, bind, deliver, key, ctrl, ran, unbind } = setupPeer();
      expect(bind().status).toBe(200);
      const original = key();
      expect(deliver(1).status).toBe(200);
      expect(deliver(2).status).toBe(200);
      const entered = gate(), resume = gate();
      ctrl.beforeWrite = async () => { entered.open(); await resume.wait; };
      const p1 = peer.pumpInbox(original);
      await entered.wait;
      if (change === "unbind") expect(unbind().status).toBe(200);
      else ctrl.session = "second";
      resume.open();
      await p1;
      expect(ran).toEqual(["test1"]);
      if (change === "unbind") expect(peer.inboxOf(original)).toHaveLength(0);
    }

    // 5: Duplicate bind on same leaseEpoch cannot retarget accepted messages to a later session.
    {
      const { peer, bind, deliver, key, ctrl, ran } = setupPeer();
      expect(bind().status).toBe(200);
      expect(deliver(1).status).toBe(200);
      ctrl.session = "second";
      expect(bind().status).toBe(200);
      await peer.pumpInbox(key());
      expect(ran).toEqual([]);
    }

    // 6: Higher leaseEpoch does not inherit previous epoch's inbox.
    {
      const { peer, bind, deliver, key, ctrl, ran } = setupPeer();
      expect(bind().status).toBe(200);
      expect(deliver(1).status).toBe(200);
      ctrl.session = "second";
      expect(bind(2).status).toBe(200);
      await peer.pumpInbox(key());
      expect(ran).toEqual([]);
    }

    // 7: Reconcile started before a new bind cannot erase that newly created binding when returning [].
    {
      const { peer, host, ctrl, bind } = setupPeer();
      const entered = gate(), resume = gate();
      ctrl.beforeList = async () => { entered.open(); await resume.wait; };
      const r = peer.reconcileWithHost(host);
      await entered.wait;
      expect(bind().status).toBe(200);
      resume.open();
      await r;
      expect(peer.listBindings()).toHaveLength(1);
    }
  });

  it("enforces unambiguous local+remote routing, unified tools/watch version, sync failure reporting, clear-vs-blob race, serialized sync scopes, and production hooks (#6081, #6082)", async () => {
    const gate = () => {
      let open!: () => void;
      const wait = new Promise<void>((r) => { open = r; });
      return { open, wait };
    };

    // Part 1: mountRooms /terminals/room ambiguity + unified watch/tools version (#6081)
    {
      const home = tempHome("as-fed-routes-");
      const book = new NodeBook(join(home, "nodes"));
      const rooms = new RoomStore(home);
      const seatFn = () => ({ state: "idle" as const, card: { agent: "claude-code" as const, name: "bob", cwd: home, model: null, profile: null, mode: "default", node: null } });
      const roomDelivery = new RoomDelivery({ store: rooms, seat: seatFn });
      const roomKit = new RoomKit({ store: rooms, seat: seatFn, delivery: roomDelivery });
      const sent: string[] = [];
      const peer = new FederationPeer({
        home, book, arbiter: new TerminalDeliveryArbiter(),
        terminalInfo: () => ({ state: "idle", sessionId: "s1" }),
        handoffToTerminal: async () => true,
        transport: {
          async json(p, _m, _path, body) {
            sent.push(p.name);
            return { status: 200, body: { ok: true, opId: (body as { opId: string }).opId, answer: { text: "sent" } } };
          },
          async bytes() { throw new Error("unused"); },
        },
      });
      const bindHost = (name: string, roomId = "abc123", roomName = "same") => {
        const p = book.put({ name, kind: "mac", port: 4712, fingerprint: sha256Hex(name), lan: [], tailnet: [], last: null, gate: null, deviceId: "B", token: "test", pairedAt: 1, inbound: name });
        expect(peer.handleBind({ role: "node", deviceId: name }, { roomId, roomName, member: `${name}-bob`, leaseEpoch: 1, terminal: "t1", handle: "bob" }).status).toBe(200);
        return p.id;
      };
      const app = new Hono();
      mountRooms(app, { rooms, roomDelivery, roomKit, roomWatchMs: 0, roomFederation: { peer }, terminals: { host: { profileOf: () => null, get: () => ({ harness: "claude-code" }) } } } as unknown as ApiDeps);
      const ask = async (data: unknown) => {
        const r = await app.request("/terminals/room", { method: "POST", headers: { authorization: "Bearer fake", "content-type": "application/json", "x-agentswitch-terminal": "t1" }, body: JSON.stringify(data) });
        expect(r.status).toBe(200);
        return await r.json() as { version: string; text: string; isError?: boolean };
      };

      // watch sees first remote bind even with 0 local rooms, and unchanged remote-only sees identical version!
      const t0 = await ask({ op: "tools" });
      const idA = bindHost("A");
      const w1 = await ask({ op: "watch", version: t0.version });
      expect(w1.version).not.toBe(t0.version);
      const t1 = await ask({ op: "tools" });
      const w2 = await ask({ op: "watch", version: t1.version });
      expect(w2.version).toBe(t1.version);

      // Two hosts with identical roomId & roomName -> ambiguous post fails cleanly; qualified `<hostNodeId>/<roomId>` succeeds!
      const idC = bindHost("C");
      for (const which of ["abc123", "same"]) {
        const amb = await ask({ op: "call", name: "room_post", args: { text: "hello", room: which } });
        expect(amb.isError).toBe(true);
        expect(sent).toEqual([]);
      }
      const qualifiedOk = await ask({ op: "call", name: "room_post", args: { text: "hello", room: `${idC}/abc123` } });
      expect(qualifiedOk.isError).toBeFalsy();
      expect(sent).toEqual(["C"]);

      // Mixed local + remote -> missing `room` MUST NOT silently write to local!
      const localRoom = rooms.create({ name: "same" });
      rooms.seat(localRoom.id, { terminal: "t1", was: seatFn().card });
      const noRoom = await ask({ op: "call", name: "room_post", args: { text: "nope" } });
      expect(noRoom.isError).toBe(true);
      expect(rooms.messages(localRoom.id)).toHaveLength(0);
      expect(idA).not.toBe(idC);
    }

    // Part 2: Sync 503/corrupt failure reporting, reconcile-clear vs in-flight blob, and serialized all/record scopes (#6082)
    {
      const setupSync = () => {
        const home = tempHome("as-fed-sync6082-");
        const book = new NodeBook(join(home, "nodes"));
        const host = book.put({ name: "host", kind: "mac", port: 4712, fingerprint: sha256Hex("a"), lan: ["127.0.0.1"], tailnet: [], last: null, gate: null, deviceId: "B", token: "test", pairedAt: 1, inbound: "A" });
        const caller: RemoteCaller = { deviceId: "A", role: "node" };
        const seat = { roomId: "abc123", member: "member1", leaseEpoch: 1 };
        const ctrl = { revision: 1, clear: 0, contents: "old", status: 200, corrupt: false, beforeBlob: async () => {} };
        const transport: PeerTransport = {
          async json(_peer, _method, path) {
            if (path.endsWith("/reconcile")) return { status: 200, body: { ok: true, bindings: [{ ...seat, contentRev: ctrl.revision, clearedSeq: ctrl.clear }] } };
            return { status: 200, body: { ok: true, revision: ctrl.revision, clearedSeq: ctrl.clear, complete: true, entries: [{ kind: "record", relPath: "log.md", size: ctrl.contents.length, sha256: sha256Hex(ctrl.contents) }] } };
          },
          async bytes() {
            const before = Buffer.from(ctrl.corrupt ? "bad" : ctrl.contents);
            await ctrl.beforeBlob();
            return { status: ctrl.status, body: before, headers: { "x-content-sha256": sha256Hex(before) } };
          },
        };
        const peer = new FederationPeer({ home, book, transport, arbiter: new TerminalDeliveryArbiter(), now: () => 1000, terminalInfo: () => ({ state: "idle", sessionId: "first" }), handoffToTerminal: async () => true });
        expect(peer.handleBind(caller, { ...seat, terminal: "terminal1", handle: "bob" }).status).toBe(200);
        const key = peer.listBindings()[0]!.key;
        const log = join(peer.mirrorDir(host.id, seat.roomId), "_room", "log.md");
        return { peer, host, key, ctrl, log };
      };

      for (const failure of ["503", "corrupt"] as const) {
        const { peer, key, ctrl, log } = setupSync();
        await peer.syncMirror(key, "all");
        expect(readFileSync(log, "utf8")).toBe("old");
        ctrl.revision++; ctrl.contents = "new";
        if (failure === "503") ctrl.status = 503; else ctrl.corrupt = true;
        const got = await peer.callRpc(key, "room_info", { show: "sync" });
        expect(got.ok).toBe(false);
        expect(got.answer?.isError).toBe(true);
        expect(got.answer?.text).toMatch(/incomplete|failed/i);
      }

      {
        const { peer, key, ctrl, host, log } = setupSync();
        const entered = gate(), resume = gate();
        ctrl.beforeBlob = async () => { entered.open(); await resume.wait; };
        const r = peer.syncMirror(key, "all");
        await entered.wait;
        ctrl.revision++; ctrl.clear = 1;
        await peer.reconcileWithHost(host);
        expect(peer.listBindings()[0]!.clearedSeq).toBe(1);
        resume.open();
        await r;
        expect(existsSync(log) && readFileSync(log, "utf8") === "old").toBe(false);
      }

      {
        const { peer, key, ctrl, log } = setupSync();
        const entered = gate(), resume = gate();
        ctrl.beforeBlob = async () => { entered.open(); await resume.wait; };
        const r1 = peer.syncMirror(key, "all");
        await entered.wait;
        ctrl.contents = "new"; ctrl.beforeBlob = async () => {};
        const r2 = peer.syncMirror(key, "record");
        await new Promise<void>((resolve) => setImmediate(resolve));
        resume.open();
        await Promise.all([r1, r2]);
        expect(readFileSync(log, "utf8")).toBe("new");
      }
    }

    // Part 3: Production wiring helpers — onTerminalTurnEnd, reconcileAllHosts, and auto-fetchAttachment during pumpInbox
    {
      const mesh = createMesh();
      const room = mesh.a.store.create({ name: "prod-wire" });
      mesh.b.terminalAlive.set("tb1", { state: "idle", sessionId: "s1" });
      const seat = await mesh.hostA.seatRemoteMember(room.id, {
        nodeId: mesh.pair.peerBOnA.id, terminal: "tb1",
        was: { agent: "claude-code", name: "bob", cwd: "/w", model: null, profile: null },
      });
      const bind = mesh.peerB.listBindings("tb1")[0]!;
      const shot = join(mesh.a.store.folder(room.id), "pic.txt");
      writeFileSync(shot, "hello-pic");
      mesh.a.store.post(room.id, { from: "you", text: "@bob check pic", files: [shot] });
      const del = await mesh.hostA.deliverSeatOnce(room.id, seat.member, seat.remote.leaseEpoch);
      expect(del.ok).toBe(true);
      await mesh.peerB.pumpInbox(bind.key);
      expect(mesh.b.deliveredPrompts).toHaveLength(1);
      // Attachment path rewritten to B's isolated mirror + qualified remote channel hint included!
      expect(mesh.b.deliveredPrompts[0]!.text).toContain(mesh.peerB.mirrorDir(bind.hostNodeId, room.id));
      expect(mesh.b.deliveredPrompts[0]!.text).toContain(`${bind.hostNodeId}/${room.id}`);
      // onTerminalTurnEnd settles the delivered receipt on Host A!
      expect(mesh.a.store.get(room.id).receipts["1"]?.bob).toBe("delivered");
      await mesh.peerB.onTerminalTurnEnd("tb1");
      expect(mesh.a.store.get(room.id).receipts["1"]).toBeUndefined();
      // reconcileAllHosts verifies active bindings cleanly!
      await mesh.peerB.reconcileAllHosts();
      expect(mesh.peerB.listBindings("tb1")).toHaveLength(1);
      mesh.hostA.close();
    }
  });

  // All 10 adversarial chaos cases from @代码审计's Review6083-append.ts (#6085, #6086)
  it("passes all 10 #6085/#6086 adversarial chaos cases: bind race rollback, delete/clear/remove reconnect, late deliver lease bypass, durable scrub, 50x concurrency + reopen, read-vs-accepted, uncertain restart, and partial-delete dedupe", async () => {
    const barrier6083 = () => {
      let go!: () => void;
      const wait = new Promise<void>((resolve) => { go = resolve; });
      return { go, wait };
    };
    const lab6083 = () => {
      let now = 1800000000000;
      const m = createMesh(undefined, { now: () => now });
      const { id } = m.a.store.create({ name: "review6083" });
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "first" });
      const enroll = () => m.hostA.seatRemoteMember(id, { nodeId: m.pair.peerBOnA.id, terminal: "one", was: { agent: "codex", name: "worker", cwd: m.b.home, model: null, profile: null } });
      const advance = () => { now += 60000; };
      const say = (text: string) => m.a.store.post(id, { from: "you", text: `@worker ${text}` });
      const key = () => m.peerB.listBindings()[0]!.key;
      const dispatch = () => { const b = m.peerB.listBindings()[0]!; return m.hostA.deliverSeatOnce(id, b.member, b.leaseEpoch); };
      return { m, id, enroll, advance, say, key, dispatch };
    };

    // 1. Late failed bind must not evict a newer seat with the same handle
    {
      const { m, id, enroll } = lab6083();
      const entered = barrier6083(), release = barrier6083();
      const orig = m.transportA.json;
      let trap = true;
      m.transportA.json = async (...a) => {
        const r = await orig(...a);
        if (trap && a[2].endsWith("/bind")) { trap = false; entered.go(); await release.wait; throw new Error("reply lost"); }
        return r;
      };
      const old = enroll().catch(() => null);
      await entered.wait;
      await m.hostA.unseatRemote(id, "worker");
      const newer = await enroll();
      release.go(); await old;
      expect(m.a.store.remoteSeats(id).map((x) => x.seat.member)).toEqual([newer.member]);
      m.hostA.close();
    }

    // 2-4. Pending delivery after delete / clear / remove and reconnect
    for (const change of ["delete", "clear", "remove"] as const) {
      const { m, id, enroll, say, dispatch, advance, key } = lab6083();
      await enroll();
      const { seq } = say("discard6083");
      expect((await dispatch()).ok).toBe(true);
      const bkey = key();
      if (change === "delete") m.a.store.deleteMessage(id, seq);
      else if (change === "clear") m.a.store.clearMessages(id);
      else m.a.store.remove(id);
      advance(); m.restartPeer();
      await m.peerB.pumpInbox(bkey);
      expect(m.b.deliveredPrompts.map((p) => p.text.includes("discard6083"))).toEqual([]);
      if (change === "remove") expect(m.peerB.listBindings()).toHaveLength(0);
      m.hostA.close();
    }

    // 5. Late original delivery cannot refresh a revoked lease after offline kick
    {
      const { m, id, enroll, say, dispatch, advance, key } = lab6083();
      await enroll();
      const bkey = key();
      const entered = barrier6083(), release = barrier6083();
      const orig = m.transportA.json;
      m.transportA.json = async (...a) => {
        if (a[2].endsWith("/deliver")) { entered.go(); await release.wait; }
        if (a[2].endsWith("/unbind")) throw new Error("unreachable");
        return orig(...a);
      };
      say("obsolete6083");
      const prior = dispatch(); await entered.wait;
      await m.hostA.unseatRemote(id, "worker");
      advance(); release.go(); await prior;
      await m.peerB.pumpInbox(bkey);
      expect(m.b.deliveredPrompts).toHaveLength(0);
      m.hostA.close();
    }

    // 6. Clearing must physically scrub deleted text from durable federation copies on A
    {
      const { m, id, enroll, say, dispatch, key } = lab6083();
      const s = await enroll();
      const forget = say("forget6083");
      const { deliveryId } = await dispatch();
      const ans = await m.peerB.callRpc(key(), "room_read", { seq: forget.seq }, { opId: "read6083", opSeq: 1 });
      expect(ans.answer?.text).toContain("forget6083");
      m.a.store.clearMessages(id);
      const db = m.a.store.federationDb;
      expect(db.federationOp(id, s.member, s.remote.leaseEpoch, "read6083")?.response_json ?? "").not.toContain("forget6083");
      expect(db.federationDelivery(deliveryId!)?.text ?? "").not.toContain("forget6083");
      m.hostA.close();
    }

    // 7. 50 simultaneous retries + host reopen keep one message and original receipt
    {
      const { m, id, enroll, key } = lab6083();
      const s = await enroll();
      const call = () => m.peerB.callRpc(key(), "room_post", { text: "@you once6083" }, { opId: "once6083", opSeq: 1 });
      const replies = await Promise.all(Array.from({ length: 50 }, call));
      expect(replies.every((r) => r.ok && r.answer?.text === replies[0]?.answer?.text)).toBe(true);
      m.hostA.close(); m.a.store.federationDb.close();
      const restarted = new RoomStore(m.a.home);
      expect(restarted.remoteSeats(id)[0]?.seat.member).toBe(s.member);
      expect(restarted.messages(id).filter((x) => x.text.includes("once6083"))).toHaveLength(1);
      expect(restarted.federationDb.federationOp(id, s.member, s.remote.leaseEpoch, "once6083")?.status).toBe(200);
      restarted.federationDb.close();
    }

    // 8. Peer acceptance alone is not a terminal read
    {
      const { m, id, enroll, say, dispatch, key } = lab6083();
      await enroll();
      const item = say("read6083");
      await dispatch();
      expect(m.peerB.inboxOf(key())[0]?.phase).toBe("accepted");
      expect(m.b.deliveredPrompts).toHaveLength(0);
      expect(m.a.store.get(id).reads[String(item.seq)] ?? []).not.toContain("worker");
      // Once actually handed to terminal, now it is marked read!
      await m.peerB.pumpInbox(key());
      expect(m.a.store.get(id).reads[String(item.seq)] ?? []).toContain("worker");
      m.hostA.close();
    }

    // 9. Ambiguous handoff does not auto-repeat on restart
    {
      const { m, id, enroll, say, dispatch, key } = lab6083();
      await enroll();
      say("uncertain6083"); await dispatch();
      let count = 0;
      m.b.setHandoff(async () => { count++; throw new Error("result unknown"); });
      const k = key();
      await m.peerB.pumpInbox(k);
      m.restartPeer();
      await m.peerB.pumpInbox(k);
      expect(count).toBe(1);
      expect(m.peerB.inboxOf(k)[0]?.phase).toBe("uncertain");
      expect(m.a.store.federationDb.activeFederationDeliveriesForRoom(id)[0]?.phase).toBe("uncertain");
      m.hostA.close();
    }

    // 10. ACK lost after two-message batch, deleting #1 before retry must not duplicate #2 or deliver #1
    {
      const { m, id, enroll, say, dispatch, key, advance } = lab6083();
      await enroll();
      const first = say("obsolete6083"); say("keep6083");
      const orig = m.transportA.json; let trap = true;
      m.transportA.json = async (...a) => {
        const result = await orig(...a);
        if (trap && a[2].endsWith("/deliver")) { trap = false; throw new Error("ack lost"); }
        return result;
      };
      expect((await dispatch()).ok).toBe(false);
      m.a.store.deleteMessage(id, first.seq);
      advance(); await dispatch();
      await m.peerB.pumpInbox(key());
      expect(m.b.deliveredPrompts.filter((p) => p.text.includes("keep6083"))).toHaveLength(1);
      expect(m.b.deliveredPrompts.some((p) => p.text.includes("obsolete6083"))).toBe(false);
      m.hostA.close();
    }
  });

  // All 9 adversarial cases from @代码审计's Review6087-append.ts + Review6087Seats-append.ts (#6089, #6090)
  it("passes all 9 #6089/#6090 adversarial cases: offline Stop survival, cross-room Stop isolation, slow attachment after clear, 100x burst, session swap RPC refusal, idle reconcile presence, revoked pairing handoff block, and local rebind refusal", async () => {
    const barrier = () => {
      let go!: () => void;
      const wait = new Promise<void>((resolve) => { go = resolve; });
      return { go, wait };
    };
    const lab = () => {
      let now = 1800000000000;
      const m = createMesh(undefined, { now: () => now });
      const { id } = m.a.store.create({ name: "review6087" });
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "first" });
      const enroll = () => m.hostA.seatRemoteMember(id, { nodeId: m.pair.peerBOnA.id, terminal: "one", was: { agent: "codex", name: "worker", cwd: m.b.home, model: null, profile: null } });
      const advance = () => { now += 60000; };
      const say = (text: string) => m.a.store.post(id, { from: "you", text: `@worker ${text}` });
      const key = () => m.peerB.listBindings()[0]!.key;
      const dispatch = () => { const b = m.peerB.listBindings()[0]!; return m.hostA.deliverSeatOnce(id, b.member, b.leaseEpoch); };
      return { m, id, enroll, advance, say, key, dispatch };
    };

    // 1. Stop while offline survives restart and reconnect without another user turn
    {
      const { m, id, enroll, say, dispatch, key, advance } = lab();
      await enroll();
      const item = say("offline6087"); await dispatch(); await m.peerB.pumpInbox(key());
      const orig = m.transportB.json;
      m.transportB.json = async (...a) => {
        if (a[2].endsWith("/turn-end")) throw new Error("offline");
        return orig(...a);
      };
      await m.peerB.onTerminalTurnEnd("one");
      m.transportB.json = orig; advance(); m.restartPeer();
      for (let n = 0; n < 3; n++) { await m.peerB.reconcileAllHosts(); await m.peerB.pumpInbox(key()); advance(); }
      expect(m.b.deliveredPrompts).toHaveLength(1);
      expect(m.a.store.get(id).receipts[String(item.seq)]?.worker).toBeUndefined();
      m.hostA.close();
    }

    // 2. Stop for room 1 must not settle later delivery in room 2 sharing a terminal
    {
      const { m, enroll, say, dispatch, key } = lab();
      await enroll();
      const id2 = m.a.store.create({ name: "other" }).id;
      const other = await m.hostA.seatRemoteMember(id2, { nodeId: m.pair.peerBOnA.id, terminal: "one", was: { agent: "codex", name: "worker", cwd: m.b.home, model: null, profile: null } });
      say("first6087"); await dispatch(); await m.peerB.pumpInbox(key());
      const entered = barrier(), release = barrier();
      const orig = m.transportB.json;
      m.transportB.json = async (...a) => {
        if (a[2].endsWith("/turn-end")) { entered.go(); await release.wait; }
        return orig(...a);
      };
      const done = m.peerB.onTerminalTurnEnd("one"); await entered.wait;
      const item = m.a.store.post(id2, { from: "you", text: "@worker second6087" });
      await m.hostA.deliverSeatOnce(id2, other.member, other.remote.leaseEpoch);
      const k2 = m.peerB.listBindings().find((x) => x.roomId === id2)!.key;
      await m.peerB.pumpInbox(k2);
      expect(m.b.deliveredPrompts).toHaveLength(2);
      release.go(); await done;
      expect(m.a.store.get(id2).receipts[String(item.seq)]?.worker).toBe("delivered");
      m.hostA.close();
    }

    // 3. Slow attachment download cannot proceed with stale prompt after clear has been observed
    {
      const { m, id, enroll, dispatch, key } = lab();
      await enroll();
      const file = m.a.store.putFile(id, "obsolete.txt", Buffer.from("obsolete6087"));
      m.a.store.post(id, { from: "you", text: "@worker discard6087", files: [file.path] });
      await dispatch();
      const entered = barrier(), release = barrier();
      const orig = m.transportB.bytes;
      m.transportB.bytes = async (...a) => {
        const result = await orig(...a);
        if (a[2].includes("scope=attachment")) { entered.go(); await release.wait; }
        return result;
      };
      const run = m.peerB.pumpInbox(key()); await entered.wait;
      m.a.store.clearMessages(id); await m.peerB.reconcileAllHosts();
      expect(m.peerB.listBindings()[0]!.clearedSeq).toBe(1);
      release.go(); await run;
      expect(m.b.deliveredPrompts).toHaveLength(0);
      m.hostA.close();
    }

    // 4. Stop after first delivery, followup during outage settles only the first
    {
      const { m, id, enroll, say, dispatch, key } = lab();
      await enroll();
      say("first6087"); await dispatch(); await m.peerB.pumpInbox(key());
      const entered = barrier(), release = barrier();
      const orig = m.transportB.json;
      m.transportB.json = async (...a) => {
        if (a[2].endsWith("/turn-end")) { entered.go(); await release.wait; }
        return orig(...a);
      };
      const done = m.peerB.onTerminalTurnEnd("one"); await entered.wait;
      const item = say("second6087"); await dispatch(); await m.peerB.pumpInbox(key());
      release.go(); await done;
      expect(m.a.store.get(id).receipts[String(item.seq)]?.worker).toBe("delivered");
      m.hostA.close();
    }

    // 5. 100 concurrent posts with reordering and every 3rd reply dropped
    {
      const { m, id, enroll, key } = lab();
      await enroll();
      const orig = m.transportB.json;
      const seen = new Set<number>();
      m.transportB.json = async (...a) => {
        const seq = (a[3] as { opSeq: number }).opSeq;
        if (seq % 2 === 1) await new Promise<void>((r) => setImmediate(r));
        const result = await orig(...a);
        if (seq % 3 === 0 && !seen.has(seq)) { seen.add(seq); throw new Error("dropped reply"); }
        return result;
      };
      const calls = Array.from({ length: 100 }, (_, i) => m.peerB.callRpc(key(), "room_post", { text: `@you burst6087-${i}` }));
      const res = await Promise.all(calls);
      expect(res.filter((x) => x.ok && !x.answer?.isError)).toHaveLength(100);
      const messages = m.a.store.messages(id);
      expect(messages).toHaveLength(100);
      expect(new Set(messages.map((x) => x.text)).size).toBe(100);
      m.hostA.close();
    }

    // 6. Different session in same terminal must not post as previous remote member
    {
      const { m, enroll, key, id } = lab();
      await enroll();
      const k = key();
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "later" });
      const r = await m.peerB.callRpc(k, "room_post", { text: "@you fromLater" });
      expect(m.a.store.messages(id)).toHaveLength(0);
      expect(r.ok && !r.answer?.isError).toBe(false);
      m.hostA.close();
    }

    // 7. Healthy idle seat with successful reconciliation stays online
    {
      const { m, enroll, advance } = lab();
      const s = await enroll();
      expect(m.hostA.remoteLiveState(s)).toBe("idle");
      advance(); await m.peerB.reconcileAllHosts();
      expect(m.hostA.remoteLiveState(s)).not.toBe("offline");
      m.hostA.close();
    }

    // 8. Revoked pairing must not hand off even on a still-warm lease
    {
      const { m, enroll, key, say, dispatch } = lab();
      await enroll();
      say("stalePair"); await dispatch();
      m.b.book.inboundGone(m.pair.callerAOnB.deviceId);
      await m.peerB.pumpInbox(key());
      expect(m.b.deliveredPrompts).toHaveLength(0);
      m.hostA.close();
    }

    // 9. Local rebind on active remote seat is refused with 409
    {
      const { m, enroll, id } = lab();
      const s = await enroll();
      let status = 0;
      try { m.a.store.rebind(id, s.handle, "localTerminal", { agent: "codex", cwd: m.a.home, profile: null, model: null, name: "other" }); }
      catch (err) { status = (err as { status: number }).status; }
      expect(status).toBe(409);
      m.hostA.close();
    }
  });

  // All #6093/#6094/#6096 regression cases: single-delete during slow attachment, default-unread opId persistence,
  // delayed RPC after clear/unbind/session-swap, isolated attachment dir vs sync(all), failed attachment no host path leak,
  // and Stop retry after dropped 200 reply.
  it("passes all #6093/#6094/#6096 regression cases: single-delete rev recheck, durable unread opId, post-await RPC clear/unbind/session guards, isolated attachment dir, no raw host path on download failure, and Stop retry", async () => {
    const barrier = () => {
      let go!: () => void;
      const wait = new Promise<void>((resolve) => { go = resolve; });
      return { go, wait };
    };
    const lab = () => {
      let now = 1800000000000;
      const m = createMesh(undefined, { now: () => now });
      const { id } = m.a.store.create({ name: "review6093" });
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "first" });
      const enroll = () => m.hostA.seatRemoteMember(id, { nodeId: m.pair.peerBOnA.id, terminal: "one", was: { agent: "codex", name: "worker", cwd: m.b.home, model: null, profile: null } });
      const say = (text: string) => m.a.store.post(id, { from: "you", text: `@worker ${text}` });
      const key = () => m.peerB.listBindings()[0]!.key;
      const dispatch = () => { const b = m.peerB.listBindings()[0]!; return m.hostA.deliverSeatOnce(id, b.member, b.leaseEpoch); };
      return { m, id, enroll, say, key, dispatch };
    };

    // 1. Slow attachment download + single-message delete + reconcile cannot deliver deleted batch
    {
      const { m, id, enroll, dispatch, key } = lab();
      await enroll();
      const file = m.a.store.putFile(id, "pending.txt", Buffer.from("pending"));
      const item = m.a.store.post(id, { from: "you", text: "@worker deleted6093", files: [file.path] });
      await dispatch();
      const entered = barrier(), release = barrier();
      const orig = m.transportB.bytes;
      m.transportB.bytes = async (...a) => {
        const result = await orig(...a);
        if (a[2].includes("scope=attachment")) { entered.go(); await release.wait; }
        return result;
      };
      const run = m.peerB.pumpInbox(key()); await entered.wait;
      m.a.store.deleteMessage(id, item.seq); await m.peerB.reconcileAllHosts();
      release.go(); await run; await m.peerB.pumpInbox(key());
      expect(m.b.deliveredPrompts).toHaveLength(0);
      m.hostA.close();
    }

    // 2. Default unread room_read reply loss + retry exhaustion + B restart replays opId instead of skipping page
    {
      const { m, enroll, say, key } = lab();
      await enroll(); say("lostPage6093");
      const orig = m.transportB.json;
      m.transportB.json = async (...a) => {
        const res = await orig(...a);
        if (a[2].endsWith("/rpc") && res.status === 200) throw new Error("all replies lost");
        return res;
      };
      expect((await m.peerB.callRpc(key(), "room_read", {})).ok).toBe(false);
      m.transportB.json = orig; m.restartPeer(); say("newPage6093");
      const first = await m.peerB.callRpc(key(), "room_read", {});
      const second = await m.peerB.callRpc(key(), "room_read", {});
      const both = [first.answer?.text, second.answer?.text].join("\n");
      expect(both).toContain("lostPage6093");
      expect(both).toContain("newPage6093");
      m.hostA.close();
    }

    // 3. Delayed RPC reply after clear, unbind, or mid-flight session swap must NOT render stale content
    for (const mode of ["clear", "unbind", "swap"] as const) {
      const { m, id, enroll, say, key } = lab();
      await enroll(); say("staleRead6093");
      const entered = barrier(), release = barrier();
      const orig = m.transportB.json;
      m.transportB.json = async (...a) => {
        const res = await orig(...a);
        if (a[2].endsWith("/rpc")) { entered.go(); await release.wait; }
        return res;
      };
      const run = m.peerB.callRpc(key(), "room_read", {}); await entered.wait;
      if (mode === "clear") { m.a.store.clearMessages(id); await m.peerB.reconcileAllHosts(); }
      else if (mode === "unbind") { await m.hostA.unseatRemote(id, "worker"); }
      else { m.b.terminalAlive.set("one", { state: "idle", sessionId: "switched-mid-flight" }); }
      release.go();
      const resp = await run;
      expect(resp.ok).toBe(false);
      expect(resp.answer?.text ?? "").not.toContain("staleRead6093");
      m.hostA.close();
    }

    // 4. Auto-pulled attachment lives outside `files/` so sync(all) never deletes it; unbind removes entire room mirror
    {
      const { m, id, enroll, dispatch, key } = lab();
      await enroll();
      const file = m.a.store.putFile(id, "picture.png", Buffer.from("attachment6093"));
      m.a.store.post(id, { from: "you", text: "@worker review6093", files: [file.path] });
      await dispatch(); await m.peerB.pumpInbox(key());
      const path = /^Files:\s*(.+)$/m.exec(m.b.deliveredPrompts[0]!.text)![1]!.trim();
      expect(path).not.toBe(file.path);
      expect(readFileSync(path, "utf8")).toBe("attachment6093");
      expect((await m.peerB.syncMirror(key(), "all")).failed).toBe(0);
      expect(existsSync(path)).toBe(true);
      await m.hostA.unseatRemote(id, "worker");
      expect(existsSync(path)).toBe(false);
      m.hostA.close();
    }

    // 5. Failed attachment auto-download never leaks Host A's raw absolute path as a local B Files path
    {
      const { m, id, enroll, dispatch, key } = lab();
      await enroll();
      const file = m.a.store.putFile(id, "picture.png", Buffer.from("attachment6093"));
      m.a.store.post(id, { from: "you", text: "@worker review6093", files: [file.path] });
      await dispatch();
      m.transportB.bytes = async () => { throw new Error("offline"); };
      await m.peerB.pumpInbox(key());
      expect(m.b.deliveredPrompts).toHaveLength(1);
      expect(m.b.deliveredPrompts[0]!.text).not.toContain(file.path);
      expect(m.b.deliveredPrompts[0]!.text).toContain("picture.png");
      m.hostA.close();
    }

    // 6. Stop retry after dropped 200 reply settles idempotently and clears durable pending queue
    {
      const { m, id, enroll, say, dispatch, key } = lab();
      await enroll();
      const item = say("stopRetry6096"); await dispatch(); await m.peerB.pumpInbox(key());
      const orig = m.transportB.json;
      let dropped = 0;
      m.transportB.json = async (...a) => {
        const res = await orig(...a);
        if (a[2].endsWith("/turn-end") && dropped < 2) { dropped++; throw new Error("reply dropped"); }
        return res;
      };
      await m.peerB.onTerminalTurnEnd("one");
      expect(dropped).toBe(2);
      // After restart, pending turn-end replays the exact same opId and cleanly clears queue!
      m.restartPeer();
      await m.peerB.reconcileAllHosts();
      expect(m.a.store.get(id).receipts[String(item.seq)]?.worker).toBeUndefined();
      expect(m.peerB.inboxOf(key())[0]?.phase).toBe("settled");
      m.hostA.close();
    }
  });

  // All #6098/#6099/#6101 cases: null sessionId pinning, mid-retry session swap, multi-file unpair guard,
  // queued sync revocation guard, cross-session Stop isolation, 40x concurrent Stop flush, virtual-clock
  // 5s/30s production beat (healthy idle vs exited terminal), persisted unread replay + single-delete, and concurrent unread reads!
  it("passes all #6098/#6099/#6101 cases: null sessionId pinning, upload/retry/sync revocation guards, production beat liveness, persisted unread + single-delete, and concurrent unread reads", async () => {
    const barrier = () => {
      let go!: () => void;
      const wait = new Promise<void>((resolve) => { go = resolve; });
      return { go, wait };
    };
    const lab = () => {
      let now = 1800000000000;
      const m = createMesh(undefined, { now: () => now });
      const { id } = m.a.store.create({ name: "review6098" });
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "first" });
      const enroll = () => m.hostA.seatRemoteMember(id, { nodeId: m.pair.peerBOnA.id, terminal: "one", was: { agent: "codex", name: "worker", cwd: m.b.home, model: null, profile: null } });
      const say = (text: string) => m.a.store.post(id, { from: "you", text: `@worker ${text}` });
      const key = () => m.peerB.listBindings()[0]!.key;
      const dispatch = () => { const b = m.peerB.listBindings()[0]!; return m.hostA.deliverSeatOnce(id, b.member, b.leaseEpoch); };
      return { m, id, enroll, say, key, dispatch };
    };

    // 1. Null sessionId at bind is permanently pinned on first observed sessionId and survives restart (#6098 ①)
    {
      const { m, id, enroll, key } = lab();
      m.b.terminalAlive.set("one", { state: "idle", sessionId: null });
      await enroll();
      const k = key();
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "first" });
      const first = await m.peerB.callRpc(k, "room_post", { text: "first6098" });
      expect(first.ok).toBe(true);
      m.restartPeer();
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "another" });
      const second = await m.peerB.callRpc(k, "room_post", { text: "another6098" });
      expect(second.ok).toBe(false);
      expect(m.a.store.messages(id).map((x) => x.text)).not.toContain("another6098");
      m.hostA.close();
    }

    // 2. Terminal switched session before RPC retry — retry must not fire (#6098 ②)
    {
      const { m, id, enroll, key } = lab();
      await enroll();
      const orig = m.transportB.json;
      let calls = 0;
      m.transportB.json = async (...a) => {
        if (a[2].endsWith("/rpc") && ++calls === 1) {
          m.b.terminalAlive.set("one", { state: "idle", sessionId: "other" });
          throw new Error("connection unavailable");
        }
        return orig(...a);
      };
      await m.peerB.callRpc(key(), "room_post", { text: "retry6098" });
      expect(m.a.store.messages(id)).toHaveLength(0);
      expect(calls).toBe(1);
      m.hostA.close();
    }

    // 3. Unpair after file 1 upload must not upload file 2 or post (#6098 ③)
    {
      const { m, id, enroll, key } = lab();
      await enroll();
      const dir = tempHome("qa6098-");
      const files = ["a", "b"].map((x) => { const p = join(dir, `${x}.txt`); writeFileSync(p, x); return p; });
      const orig = m.transportB.bytes;
      let uploads = 0;
      m.transportB.bytes = async (...a) => {
        const out = await orig(...a);
        if (a[2].includes("/upload?") && ++uploads === 1) m.b.book.inboundGone(m.pair.callerAOnB.deviceId);
        return out;
      };
      await m.peerB.callRpc(key(), "room_post", { text: "upload6098", files });
      expect([uploads, m.a.store.messages(id).length]).toEqual([1, 0]);
      m.hostA.close();
    }

    // 4. Revoked during blob fetch blocks write AND queued second sync manifest (#6098 ④)
    {
      const { m, id, enroll, key } = lab();
      await enroll();
      writeFileSync(join(m.a.store.folder(id), "report.txt"), "private6098");
      const entered = barrier(), release = barrier();
      const orig = m.transportB.bytes, json = m.transportB.json;
      let manifests = 0;
      m.transportB.bytes = async (...a) => { const out = await orig(...a); entered.go(); await release.wait; return out; };
      m.transportB.json = async (...a) => { if (a[2].includes("/manifest?")) manifests++; return json(...a); };
      const one = m.peerB.syncMirror(key(), "files"); await entered.wait;
      const two = m.peerB.syncMirror(key(), "files");
      m.b.book.inboundGone(m.pair.callerAOnB.deviceId);
      release.go(); await Promise.allSettled([one, two]);
      const p = join(m.peerB.mirrorDir(m.pair.peerAOnB.id, id), "files", "report.txt");
      expect([existsSync(p), manifests]).toEqual([false, 1]);
      m.hostA.close();
    }

    // 5. Different session Stop must not settle earlier session's batch (#6098 ⑤)
    {
      const { m, id, enroll, key, say, dispatch } = lab();
      await enroll();
      const item = say("previous6098"); await dispatch(); await m.peerB.pumpInbox(key());
      expect(m.a.store.get(id).receipts[String(item.seq)]?.worker).toBe("delivered");
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "other" });
      await m.peerB.onTerminalTurnEnd("one");
      expect(m.a.store.get(id).receipts[String(item.seq)]?.worker).toBe("delivered");
      m.hostA.close();
    }

    // 6. Production beat virtual clock: healthy idle stays online between 30s reconciles, exited terminal reports exited (#6099)
    for (const exited of [false, true]) {
      let now = 1800000000000;
      const m = createMesh(undefined, { now: () => now });
      const { id } = m.a.store.create({ name: "live6099" });
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "first" });
      const seat = await m.hostA.seatRemoteMember(id, { nodeId: m.pair.peerBOnA.id, terminal: "one", was: { agent: "codex", name: "worker", cwd: m.b.home, model: null, profile: null } });
      if (exited) m.b.terminalAlive.set("one", { state: "exited", sessionId: "first" });
      const wrong: number[] = [];
      for (let tick = 1; tick <= 13; tick++) {
        now += 5000;
        m.hostA.scheduleAll();
        for (const b of m.peerB.listBindings()) await m.peerB.pumpInbox(b.key);
        if (tick % 6 === 1) await m.peerB.reconcileAllHosts();
        const state = m.hostA.remoteLiveState(seat);
        if (exited ? (tick >= 7 && state === "idle") : state === "offline") wrong.push(tick * 5);
      }
      expect(wrong).toEqual([]);
      m.hostA.close();
    }

    // 7. Persisted default-unread replay after single-message delete: never resurrects deleted #1, never skips surviving #2 (#6101)
    {
      const { m, id, enroll, say, key } = lab();
      await enroll();
      const m1 = say("deleted6101");
      say("surviving6101");
      const orig = m.transportB.json;
      m.transportB.json = async (...a) => {
        const res = await orig(...a);
        if (a[2].endsWith("/rpc") && res.status === 200) throw new Error("lost reply");
        return res;
      };
      expect((await m.peerB.callRpc(key(), "room_read", {})).ok).toBe(false);
      m.transportB.json = orig;
      m.a.store.deleteMessage(id, m1.seq);
      m.restartPeer();
      const replayed = await m.peerB.callRpc(key(), "room_read", {});
      expect(replayed.ok).toBe(true);
      expect(replayed.answer?.text ?? "").not.toContain("deleted6101");
      expect(replayed.answer?.text ?? "").toContain("surviving6101");
      m.hostA.close();
    }

    // 8. Concurrent default-unread reads serialize cleanly: first gets #1, second gets #2 (#6101)
    {
      const { m, enroll, say, key } = lab();
      await enroll();
      say("pageOne6101");
      const entered = barrier(), release = barrier();
      const orig = m.transportB.json;
      let firstRpc = true;
      m.transportB.json = async (...a) => {
        const res = await orig(...a);
        if (firstRpc && a[2].endsWith("/rpc")) { firstRpc = false; entered.go(); await release.wait; }
        return res;
      };
      const r1 = m.peerB.callRpc(key(), "room_read", {}); await entered.wait;
      say("pageTwo6101");
      const r2 = m.peerB.callRpc(key(), "room_read", {});
      release.go();
      const [a1, a2] = await Promise.all([r1, r2]);
      expect(a1.answer?.text ?? "").toContain("pageOne6101");
      expect(a2.answer?.text ?? "").toContain("pageTwo6101");
      m.hostA.close();
    }

    // 9. Single delete known at B before outstanding `room_read { seq }` returns (#6103 ②)
    {
      const { m, id, enroll, say, key } = lab();
      await enroll();
      const item = say("removed6103");
      const entered = barrier(), release = barrier(), orig = m.transportB.json;
      m.transportB.json = async (...a) => {
        const r = await orig(...a);
        if (a[2].endsWith("/rpc")) { entered.go(); await release.wait; }
        return r;
      };
      const read = m.peerB.callRpc(key(), "room_read", { seq: item.seq }); await entered.wait;
      m.a.store.deleteMessage(id, item.seq); await m.peerB.reconcileAllHosts();
      release.go();
      expect((await read).answer?.text ?? "").not.toContain("removed6103");
      m.hostA.close();
    }

    // 10. Late pre-clear answer must not erase newer post-clear pending read or deadlock (#6103 ③, #6107)
    {
      const { m, id, enroll, say, key } = lab();
      await enroll(); say("old6103");
      const entered = barrier(), release = barrier(), orig = m.transportB.json;
      let rpc = 0;
      m.transportB.json = async (...a) => {
        const r = await orig(...a);
        if (a[2].endsWith("/rpc")) {
          if (++rpc === 1) { entered.go(); await release.wait; }
          else throw new Error("drop newer response");
        }
        return r;
      };
      const older = m.peerB.callRpc(key(), "room_read", {}, { retries: 0 }); await entered.wait;
      m.a.store.clearMessages(id); await m.peerB.reconcileAllHosts();
      say("afterClear6103");
      const lost = await m.peerB.callRpc(key(), "room_read", {}, { retries: 0 });
      expect(lost.ok).toBe(false);
      release.go();
      expect((await older).answer?.text ?? "").not.toContain("old6103");
      m.transportB.json = orig; m.restartPeer();
      const next = await m.peerB.callRpc(key(), "room_read", {});
      expect(next.answer?.text).toContain("afterClear6103");
      m.hostA.close();
    }

    // 11. Unread replay with `{ room: "<host>/<id>" }` selector hashes identically and never returns 409 (#6104 ④)
    {
      const { m, id, enroll, say, key } = lab();
      await enroll(); say("selector6104");
      const orig = m.transportB.json;
      m.transportB.json = async (...a) => {
        const r = await orig(...a);
        if (a[2].endsWith("/rpc") && r.status === 200) throw new Error("lost");
        return r;
      };
      expect((await m.peerB.callRpc(key(), "room_read", {}, { retries: 0 })).ok).toBe(false);
      m.transportB.json = orig; m.restartPeer();
      const r1 = await m.peerB.callRpc(key(), "room_read", { room: `${m.pair.peerAOnB.id}/${id}` });
      expect(r1.ok).toBe(true);
      expect(r1.answer?.text).toContain("selector6104");
      m.hostA.close();
    }

    // 12. Delayed stale `/lease` response older than B's known deletion does not authorize delivery (#6103 ①)
    {
      const { m, id, enroll, key, dispatch } = lab();
      await enroll();
      const file = m.a.store.putFile(id, "note.txt", Buffer.from("body6103"));
      const item = m.a.store.post(id, { from: "you", text: "@worker canceled6103", files: [file.path] });
      await dispatch();
      const orig = m.transportB.json, bytes = m.transportB.bytes;
      let delayed = false;
      m.transportB.bytes = async (...a) => {
        const r = await bytes(...a);
        if (a[2].includes("scope=attachment")) {
          m.a.store.post(id, { from: "you", text: "unrelated new rev" });
          await m.peerB.reconcileAllHosts();
        }
        return r;
      };
      m.transportB.json = async (...a) => {
        const r = await orig(...a);
        if (!delayed && a[2].includes("/lease?")) {
          delayed = true;
          m.a.store.deleteMessage(id, item.seq);
          await m.peerB.reconcileAllHosts();
        }
        return r;
      };
      await m.peerB.pumpInbox(key());
      expect(delayed).toBe(true);
      await m.peerB.pumpInbox(key());
      expect(m.b.deliveredPrompts.some((p) => p.text.includes("canceled6103"))).toBe(false);
      m.hostA.close();
    }

    // 13. Out-of-order delayed idle heartbeat must NEVER overwrite a newer exited heartbeat (#6107)
    {
      const { m, enroll } = lab();
      const seat = await enroll();
      const entered = barrier(), release = barrier(), orig = m.transportB.json;
      let held = false;
      m.transportB.json = async (...a) => {
        if (!held && a[2].endsWith("/reconcile")) {
          held = true;
          entered.go();
          await release.wait;
        }
        return orig(...a);
      };
      const staleIdle = m.peerB.reconcileAllHosts(); await entered.wait;
      m.b.terminalAlive.set("one", { state: "exited", sessionId: "first" });
      await m.peerB.reconcileAllHosts();
      expect(m.hostA.remoteLiveState(seat)).toBe("exited");
      release.go(); await staleIdle;
      expect(m.hostA.remoteLiveState(seat)).toBe("exited");
      m.hostA.close();
    }

    // 14. Redacted replay containing surviving text is still invalidated by a newer clear (#6109 ①)
    {
      const { m, id, enroll, key, say } = lab();
      await enroll(); say("surviveUntilClear6109");
      const second = say("removed6109");
      const orig = m.transportB.json; let step = 0;
      m.transportB.json = async (...a) => {
        const r = await orig(...a);
        if (a[2].endsWith("/rpc") && r.status === 200) {
          if (++step === 1) throw new Error("first response lost");
          if (step === 2) { m.a.store.clearMessages(id); await m.peerB.reconcileAllHosts(); }
        }
        return r;
      };
      expect((await m.peerB.callRpc(key(), "room_read", {}, { retries: 0 })).ok).toBe(false);
      m.a.store.deleteMessage(id, second.seq);
      const replay = await m.peerB.callRpc(key(), "room_read", {});
      expect(replay.answer?.text ?? "").not.toContain("surviveUntilClear6109");
      m.hostA.close();
    }

    // 15. First sessionId seen by heartbeat before any tool call also pins identity across restart (#6109 ②)
    {
      const { m, id, enroll, key } = lab();
      m.b.terminalAlive.set("one", { state: "idle", sessionId: null });
      await enroll();
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "first" });
      await m.peerB.reconcileAllHosts();
      m.restartPeer();
      m.b.terminalAlive.set("one", { state: "idle", sessionId: "later" });
      await m.peerB.callRpc(key(), "room_post", { text: "later6109" });
      expect(m.a.store.messages(id).map((x) => x.text)).not.toContain("later6109");
      m.hostA.close();
    }

    // 16. Queued unread read aborts cleanly on unbind or new leaseEpoch without issuing a second RPC (#6109 ③)
    for (const transition of ["unbound", "new-epoch"] as const) {
      const { m, id, enroll, key, say } = lab();
      const seat = await enroll(); say("previous6109");
      const k = key(), entered = barrier(), release = barrier(), orig = m.transportB.json;
      const epochs: number[] = [];
      m.transportB.json = async (...a) => {
        const r = await orig(...a);
        if (a[2].endsWith("/rpc")) {
          epochs.push((a[3] as { leaseEpoch: number }).leaseEpoch);
          if (epochs.length === 1) { entered.go(); await release.wait; }
        }
        return r;
      };
      const first = m.peerB.callRpc(k, "room_read", {}, { retries: 0 }); await entered.wait;
      const queued = m.peerB.callRpc(k, "room_read", {}, { retries: 0 });
      if (transition === "unbound") await m.hostA.unseatRemote(id, "worker");
      else {
        m.b.terminalAlive.set("two", { state: "idle", sessionId: "new" });
        expect(m.peerB.handleBind(m.pair.callerAOnB, { roomId: id, member: seat.member, handle: seat.handle, leaseEpoch: 2, terminal: "two", hostFingerprint: m.a.fp }).status).toBe(200);
      }
      release.go();
      const both = await Promise.all([first, queued]);
      expect(both.some((x) => x.answer?.text.includes("previous6109"))).toBe(false);
      expect(epochs).toEqual([1]);
      m.hostA.close();
    }

    // 17. Stale epoch-1 heartbeat arriving after epoch-2 re-seat does not clobber epoch-2 live state to offline (#6112)
    {
      const { m, id, enroll } = lab();
      const s1 = await enroll();
      const entered = barrier(), release = barrier(), orig = m.transportB.json;
      let held = false;
      m.transportB.json = async (...a) => {
        if (!held && a[2].endsWith("/reconcile")) { held = true; entered.go(); await release.wait; }
        return orig(...a);
      };
      const staleHb = m.peerB.reconcileAllHosts(); await entered.wait;
      await m.hostA.unseatRemote(id, s1.handle);
      const s2 = await m.hostA.seatRemoteMember(id, { nodeId: m.pair.peerBOnA.id, terminal: "one", was: { agent: "codex", name: "worker", cwd: m.b.home, model: null, profile: null } });
      expect(m.hostA.remoteLiveState(s2)).toBe("idle");
      release.go(); await staleHb;
      expect(m.hostA.remoteLiveState(s2)).toBe("idle");
      m.hostA.close();
    }

    // 18. Host reload preserves `deleteRev` so B does not get spurious 409 after restart (#6114 ①, #6115)
    {
      const { m, id, enroll, say } = lab();
      await enroll();
      m.a.store.deleteMessage(id, say("drop6114").seq);
      m.a.store.clearMessages(id);
      say("now6114");
      const rev = m.a.store.get(id).deleteRev;
      expect(rev).toBe(2);
      m.hostA.close(); m.a.store.federationDb.close();
      const restored = new RoomStore(m.a.home);
      try { expect(restored.get(id).deleteRev).toBe(2); }
      finally { restored.federationDb.close(); }
    }

    // 19. Default unread rejected by `stale_room_deleted` preserves opId so retry delivers surviving #1 (#6114 ②)
    {
      const { m, id, enroll, key, say } = lab();
      await enroll(); say("stay6114");
      const removed = say("gone6114");
      const orig = m.transportB.json; let first = true;
      m.transportB.json = async (...a) => {
        const r = await orig(...a);
        if (first && a[2].endsWith("/rpc")) {
          first = false; m.a.store.deleteMessage(id, removed.seq); await m.peerB.reconcileAllHosts();
        }
        return r;
      };
      const early = await m.peerB.callRpc(key(), "room_read", {});
      m.restartPeer();
      const retry = await m.peerB.callRpc(key(), "room_read", {});
      const both = [early.answer?.text, retry.answer?.text].join("\n");
      expect(both).not.toContain("gone6114");
      expect(both).toContain("stay6114");
      m.hostA.close();
    }

    // 20. Delayed `bind` response arriving AFTER a newer `exited` heartbeat must NOT overwrite `exited` back to `idle` (#6119)
    {
      const { m, enroll } = lab();
      const entered = barrier(), release = barrier(), origA = m.transportA.json;
      m.transportA.json = async (...a) => {
        const r = await origA(...a);
        if (a[2].endsWith("/bind")) { entered.go(); await release.wait; }
        return r;
      };
      const binding = enroll(); await entered.wait;
      m.b.terminalAlive.set("one", { state: "exited", sessionId: "first" });
      await m.peerB.reconcileAllHosts();
      release.go();
      const seat = await binding;
      expect(m.hostA.remoteLiveState(seat)).toBe("exited");
      m.hostA.close();
    }

    // 21. Faster concurrent bind for another seat must NOT leave first seat offline (#6126)
    {
      const { m, id, enroll } = lab();
      const entered = barrier(), release = barrier(), orig = m.transportA.json;
      m.transportA.json = async (...a) => {
        const r = await orig(...a);
        if (a[2].endsWith("/bind") && (a[3] as { terminal: string }).terminal === "one") { entered.go(); await release.wait; }
        return r;
      };
      const firstBind = enroll(); await entered.wait;
      m.b.terminalAlive.set("two", { state: "idle", sessionId: "second" });
      const second = await m.hostA.seatRemoteMember(id, { nodeId: m.pair.peerBOnA.id, terminal: "two", was: { agent: "codex", name: "other", cwd: m.b.home, model: null, profile: null } });
      release.go();
      const first = await firstBind;
      expect([m.hostA.remoteLiveState(first), m.hostA.remoteLiveState(second)]).toEqual(["idle", "idle"]);
      m.hostA.close();
    }

    // 22. Lease recheck preserves `prev.hbSeq` so delayed bind reply still cannot overwrite `exited` (#6130)
    {
      const { m, id, enroll, key, say, dispatch } = lab();
      const entered = barrier(), release = barrier(), orig = m.transportA.json;
      m.transportA.json = async (...a) => {
        const r = await orig(...a);
        if (a[2].endsWith("/bind")) { entered.go(); await release.wait; }
        return r;
      };
      const pending = enroll(); await entered.wait;
      say("queued6130"); expect((await dispatch()).ok).toBe(true);
      m.a.store.post(id, { from: "you", text: "unrelated rev" });
      m.b.terminalAlive.set("one", { state: "exited", sessionId: "first" });
      await m.peerB.reconcileAllHosts();
      const seat = m.a.store.remoteSeats(id)[0]!.seat;
      expect(m.hostA.remoteLiveState(seat)).toBe("exited");
      await m.peerB.pumpInbox(key());
      expect(m.b.deliveredPrompts).toHaveLength(0);
      release.go(); await pending;
      expect(m.hostA.remoteLiveState(seat)).toBe("exited");
      m.hostA.close();
    }
  });

  // All #6135 audit fixes: attachment validation (trim/abs/NUL/missing/MAX_FILES), dissolved room 410 + DELETE unbind,
  // remote seat avatar read/write, remote setCanAdd refusal, and PATCH seatView fedHost forwarding.
  it("enforces #6135 attachment validation, dissolved-room 410 + proactive unbind, remote avatar read/write, setCanAdd guard, and PATCH seatView", async () => {
    const m = createMesh();
    const { id } = m.a.store.create({ name: "audit6135" });
    m.b.terminalAlive.set("one", { state: "idle", sessionId: "s1" });
    const seat = await m.hostA.seatRemoteMember(id, {
      nodeId: m.pair.peerBOnA.id,
      terminal: "one",
      was: { agent: "codex", name: "worker", cwd: m.b.home, model: null, profile: null },
    });
    const key = m.peerB.listBindings()[0]!.key;

    // 1. Attachment validation on peer B: missing file (no throw), relative path, NUL/newline, > MAX_FILES, trimmed abs path
    const workDir = tempHome("as-upload-6135-");
    const missing = await m.peerB.callRpc(key, "room_post", { text: "missing", files: [join(workDir, "does-not-exist.txt")] });
    expect(missing.ok).toBe(false);
    expect(missing.status).toBe(404);
    expect(missing.error).toBe("local_file_not_found");

    const rel = await m.peerB.callRpc(key, "room_post", { text: "rel", files: ["relative.txt"] });
    expect(rel.ok).toBe(false);
    expect(rel.status).toBe(400);
    expect(rel.error).toBe("invalid_local_file");

    const newline = await m.peerB.callRpc(key, "room_post", { text: "nl", files: ["/tmp/bad\nname.txt"] });
    expect(newline.ok).toBe(false);
    expect(newline.status).toBe(400);

    const tooMany = await m.peerB.callRpc(key, "room_post", {
      text: "many",
      files: Array.from({ length: 11 }, (_, i) => `/tmp/f${i}.txt`),
    });
    expect(tooMany.ok).toBe(false);
    expect(tooMany.status).toBe(400);
    expect(tooMany.error).toBe("too_many_files");

    const okFile = join(workDir, "ok-upload.txt");
    writeFileSync(okFile, "hello6135");
    // Missing 2nd file MUST fail upfront with ZERO orphan uploads of the 1st valid file (#6137)
    let uploadCalls = 0;
    const origBytes = m.transportB.bytes;
    m.transportB.bytes = async (...a) => { if (a[2].includes("/upload?")) uploadCalls++; return origBytes(...a); };
    const missSecond = await m.peerB.callRpc(key, "room_post", { text: "miss2", files: [okFile, join(workDir, "missing2.txt")] });
    expect(missSecond.ok).toBe(false);
    expect(missSecond.status).toBe(404);
    expect(uploadCalls).toBe(0);
    m.transportB.bytes = origBytes;

    const trimmed = await m.peerB.callRpc(key, "room_post", { text: "trimmed", files: [`  ${okFile}  `] });
    expect(trimmed.ok).toBe(true);
    expect(m.a.store.messages(id).some((msg) => msg.text === "trimmed" && (msg.files?.length ?? 0) === 1)).toBe(true);

    // 2. Remote seat setCanAdd refusal + HTTP API: PATCH seatView preserves remote state & PUT avatar reads back via avatarOf
    expect(() => m.a.store.setCanAdd(id, seat.handle, true)).toThrow();
    let localCalls = 0;
    const app = new Hono();
    mountRooms(app, {
      rooms: m.a.store,
      roomDelivery: m.a.delivery,
      roomKit: m.a.kit,
      roomFederation: { host: m.hostA, peer: m.peerB, nodes: { book: m.a.book, dialer: {} as never } },
      callLocal: async () => { localCalls++; return { status: 200, body: {} }; },
    } as unknown as ApiDeps);

    const patchRes = await app.request(`/rooms/${id}/seats/${seat.handle}`, {
      method: "PATCH",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ muted: true }),
    });
    expect(patchRes.status).toBe(200);
    const patchBody = await patchRes.json() as { seat: { state: string; card: { node: string | null } } };
    expect(patchBody.seat.state).toBe("idle");
    expect(patchBody.seat.card.node).toBe("peerB");

    const putAv = await app.request(`/rooms/${id}/seats/${seat.handle}/avatar`, {
      method: "PUT",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ classic: { emoji: "🦊", bg: 2 } }),
    });
    expect(putAv.status).toBe(200);
    const savedSeat = m.a.store.get(id).seats.find((s) => s.member === seat.member)!;
    expect(m.a.store.avatarOf(savedSeat)?.classic?.emoji).toBe("🦊");

    // 2b. Remote seat rejects `DELETE ?close=end|delete`, `POST /resume`, `POST /terminal` with 400 and batch `POST /rooms/:id/resume` skips it while preserving active binding (#6162)
    expect((await app.request(`/rooms/${id}/seats/${seat.handle}?close=end`, { method: "DELETE" })).status).toBe(400);
    expect((await app.request(`/rooms/${id}/seats/${seat.handle}?close=delete`, { method: "DELETE" })).status).toBe(400);
    expect((await app.request(`/rooms/${id}/seats/${seat.handle}/resume`, { method: "POST" })).status).toBe(400);
    expect((await app.request(`/rooms/${id}/seats/${seat.handle}/terminal`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ terminal: "local-t" }) })).status).toBe(400);
    const batchResume = await app.request(`/rooms/${id}/resume`, { method: "POST" });
    expect(batchResume.status).toBe(200);
    expect(await batchResume.json()).toEqual({ resumed: [], failed: [] });
    expect(localCalls).toBe(0);
    expect(m.peerB.listBindings()).toHaveLength(1);
    expect(m.a.store.remoteSeats(id)).toHaveLength(1);

    // 3. DELETE /rooms/:id proactively sends `unbind` (non-blocking) AND dissolved room returns 410 across all federation routes
    const delRes = await app.request(`/rooms/${id}`, { method: "DELETE" });
    expect(delRes.status).toBe(200);
    await expect.poll(() => m.peerB.listBindings().length).toBe(0);

    // Verify all 6+ federation routes return 410 (never 404) for the dissolved room
    const ep = seat.remote.leaseEpoch;
    expect(m.hostA.handleRpc(m.pair.callerBOnA, { roomId: id, member: seat.member, leaseEpoch: ep, opId: "d1", opSeq: 99, tool: "room_read", args: {} }).status).toBe(410);
    expect(m.hostA.handleDeliveryState(m.pair.callerBOnA, { roomId: id, member: seat.member, leaseEpoch: ep, deliveryId: "d:x", phase: "handed" }).status).toBe(410);
    expect(m.hostA.handleTurnEnd(m.pair.callerBOnA, { roomId: id, member: seat.member, leaseEpoch: ep, opId: "te1", opSeq: 100, deliveryIds: [] }).status).toBe(410);
    expect(m.hostA.handleManifest(m.pair.callerBOnA, id, seat.member, ep, "all").status).toBe(410);
    expect(m.hostA.handleBlob(m.pair.callerBOnA, id, seat.member, ep, "file", "a.txt").status).toBe(410);
    expect(m.hostA.handleUpload(m.pair.callerBOnA, id, seat.member, ep, "u1", "a.txt", Buffer.from("x")).status).toBe(410);
    expect(m.hostA.handleLeaseCheck(m.pair.callerBOnA, id, seat.member, ep, []).status).toBe(410);

    // Even if proactive unbind was dropped while peer B was offline, subsequent RPC/turn-end hits 410 and cleans B up!
    const { id: id2 } = m.a.store.create({ name: "dissolve-offline" });
    const s2 = await m.hostA.seatRemoteMember(id2, {
      nodeId: m.pair.peerBOnA.id,
      terminal: "one",
      was: { agent: "codex", name: "worker", cwd: m.b.home, model: null, profile: null },
    });
    const k2 = m.peerB.listBindings().find((b) => b.roomId === id2)!.key;
    m.a.store.post(id2, { from: "you", text: "@worker hi" });
    await m.hostA.deliverSeatOnce(id2, s2.member, s2.remote.leaseEpoch);
    await m.peerB.pumpInbox(k2);
    // Dissolve directly in store without notifying B (simulating offline unbind drop)
    m.a.store.remove(id2);
    await m.peerB.onTerminalTurnEnd("one");
    expect(m.peerB.listBindings().some((b) => b.roomId === id2)).toBe(false);
    m.hostA.close();
  });

  it("accepts legacy pre-role paired nodes via fromNode while rejecting phones and unpaired devices (#6190)", async () => {
    const m = createMesh();
    const aDevOnB = m.pair.callerAOnB.deviceId;
    // Explicit role="node" works
    expect(resolveCallerPeer({ deviceId: aDevOnB, role: "node", platform: "macos" }, m.b.book)?.id).toBe(m.pair.peerAOnB.id);
    // Legacy nodes paired before `devices.role` column existed (`role` undefined, node platform) MUST resolve!
    expect(resolveCallerPeer({ deviceId: aDevOnB, platform: "macos" }, m.b.book)?.id).toBe(m.pair.peerAOnB.id);
    expect(resolveCallerPeer({ deviceId: aDevOnB, platform: "linux" }, m.b.book)?.id).toBe(m.pair.peerAOnB.id);
    expect(resolveCallerPeer({ deviceId: aDevOnB, platform: "win32" }, m.b.book)?.id).toBe(m.pair.peerAOnB.id);
    // Explicit phone role is strictly rejected even if platform claims macos
    expect(resolveCallerPeer({ deviceId: aDevOnB, role: "phone", platform: "macos" }, m.b.book)).toBeNull();
    // Legacy phone platforms (ios/android) or missing platform without role are strictly rejected
    expect(resolveCallerPeer({ deviceId: aDevOnB, platform: "ios" }, m.b.book)).toBeNull();
    expect(resolveCallerPeer({ deviceId: aDevOnB, platform: "android" }, m.b.book)).toBeNull();
    expect(resolveCallerPeer({ deviceId: aDevOnB }, m.b.book)).toBeNull();
    // Unknown deviceId or null caller rejected
    expect(resolveCallerPeer({ deviceId: "unknown-dev", role: "node", platform: "macos" }, m.b.book)).toBeNull();
    expect(resolveCallerPeer(null, m.b.book)).toBeNull();

    // End-to-end bind works when peer B receives a legacy caller (no `role`, `platform: "macos"`)
    m.b.terminalAlive.set("one", { state: "idle", sessionId: "s1" });
    const bindRes = m.peerB.handleBind({ deviceId: aDevOnB, platform: "macos" }, {
      roomId: "legacy-r1",
      roomName: "Legacy Pair",
      member: "m-legacy",
      handle: "worker",
      leaseEpoch: 1,
      terminal: "one",
      hostName: "hostA",
      hostFingerprint: m.pair.peerAOnB.fingerprint,
    });
    expect(bindRes.status).toBe(200);
    expect(bindRes.body.ok).toBe(true);

    // seatRemoteMember translates raw 403 `unpaired_host` into a clear actionable error message
    const { id } = m.a.store.create({ name: "unpaired-msg" });
    m.transportA.json = async () => ({ status: 403, body: { ok: false, error: "unpaired_host" } });
    await expect(m.hostA.seatRemoteMember(id, {
      nodeId: m.pair.peerBOnA.id,
      terminal: "one",
      was: { agent: "codex", name: "worker", cwd: m.b.home, model: null, profile: null },
    })).rejects.toThrow("未识别本机为双向配对节点");
    m.hostA.close();
  });

  it("scopes multi-room waiting/asks/attention to active room only (local + cross-node) and proxies remote terminal/record/retry/models/continue-as/stage (#6229)", async () => {
    const m = createMesh();
    const { Readable } = await import("node:stream");

    // Part A: Local multi-room attention & seatView suppression when elsewhere=true
    const localTerm = {
      id: "local-t1", harness: "claude-code", name: "localw", cwd: m.a.home, workdir: m.a.home,
      status: "waiting", statusSince: 100, lastOutputAt: 500, model: "claude-sonnet-4-6", modelNow: "claude-sonnet-4-6",
      mode: "default", modeNow: "default", effort: "high", sets: true, profile: { id: "default", name: "Default" },
      notices: [], permissions: [], subagents: [], retry: null, activity: null,
      choices: { title: "Allow tool?", options: [{ label: "Yes" }, { label: "No" }], selected: 0, own: false },
      sayBlocked: "waiting for approval",
    };
    const rLocal1 = m.a.store.create({ name: "Local-1" });
    const rLocal2 = m.a.store.create({ name: "Local-2" });
    const lWas = { agent: "claude-code", name: "localw", cwd: m.a.home, model: "claude-sonnet-4-6", profile: "Default" };
    m.a.store.seat(rLocal1.id, { terminal: "local-t1", was: lWas });
    m.a.store.seat(rLocal2.id, { terminal: "local-t1", was: lWas });
    // Wake local-t1 in Local-2 so turnRoom = Local-2
    m.a.store.post(rLocal2.id, { from: "you", text: "@localw check" });
    const taken = m.a.delivery.atTurnEnd("local-t1");
    expect(taken).toContain("Local-2");

    // Part B: Cross-node federated multi-room (A1, A2 on Host A + B1 local on Peer B)
    const rFed1 = m.a.store.create({ name: "Fed-1" });
    const rFed2 = m.a.store.create({ name: "Fed-2" });
    const rBLocal = m.b.store.create({ name: "B-Local" });
    m.b.store.seat(rBLocal.id, { terminal: "one", was: { agent: "claude-code", name: "worker", cwd: m.b.home, model: "claude-sonnet-4-6", profile: "Default" } });

    // Rebuild Peer B with full #6229 callbacks wired to B's RoomDelivery + rich terminal state
    let bTermState: {
      state: "idle" | "busy" | "waiting" | "exited";
      sessionId: string;
      asks?: { title: string; options: string[]; selected: number; trust: boolean } | null;
      compacting?: boolean;
      failed?: { at: number; line: string; session: string | null } | null;
      sayBlocked?: string | null;
      card?: { agent: string; name: string; cwd: string; model: string | null; profile: string | null; mode: string | null; node: null; effort?: string; profileId?: string; sets?: boolean };
    } = {
      state: "idle",
      sessionId: "sess-b1",
      card: { agent: "claude-code", name: "worker", cwd: m.b.home, model: "claude-sonnet-4-6", profile: "Default", mode: "default", node: null, effort: "medium", profileId: "default", sets: true },
    };
    const peerB2 = new FederationPeer({
      home: m.b.home,
      book: m.b.book,
      transport: m.transportB,
      arbiter: new TerminalDeliveryArbiter(),
      terminalInfo: (tid) => (tid === "one" || tid === "two" || tid === "three" ? bTermState : null),
      activeOwnerOf: (tid) => m.b.delivery.turnOwnerOf(tid),
      onHandoff: (tid, bindingKey) => m.b.delivery.markRemoteTurn(tid, bindingKey),
      terminalScreen: (tid) => (tid === "one" || tid === "two" || tid === "three" ? { rows: [`screen:${tid}`, "ready >"], cols: 80, status: bTermState.state === "busy" ? "working" : bTermState.state } : null),
      terminalBrowser: (tid) => (tid === "one" || tid === "two" || tid === "three" ? { browser: "claude-code.p2", tabs: [{ id: "tab-9", title: "Preview App", url: "http://localhost:3000" }] } : null),
      handoffToTerminal: async () => true,
    });
    // Point transportA to peerB2 for federation endpoints
    const origAJson = m.transportA.json;
    let dropBind = false;
    m.transportA.json = async (peer, method, path, body, timeoutMs) => {
      if (path === "/rooms/federation/bind") {
        if (dropBind) throw new Error("transient_bind_network_drop");
        return peerB2.handleBind(m.pair.callerAOnB, (body ?? {}) as Record<string, unknown>);
      }
      if (path === "/rooms/federation/unbind") return peerB2.handleUnbind(m.pair.callerAOnB, (body ?? {}) as Record<string, unknown>);
      if (path === "/rooms/federation/deliver") return peerB2.handleDeliver(m.pair.callerAOnB, (body ?? {}) as Record<string, unknown>);
      return origAJson(peer, method, path, body, timeoutMs);
    };

    const rWas = { agent: "claude-code", name: "worker", cwd: m.b.home, model: "claude-sonnet-4-6", profile: "Default" };
    const sFed1 = await m.hostA.seatRemoteMember(rFed1.id, { nodeId: m.pair.peerBOnA.id, terminal: "one", was: rWas });
    const sFed2 = await m.hostA.seatRemoteMember(rFed2.id, { nodeId: m.pair.peerBOnA.id, terminal: "one", was: rWas });
    const bind1 = peerB2.listBindings().find((b) => b.roomId === rFed1.id)!;

    // Mock Host A's dialer for proxy routes (terminal, record, retry, models, model, effort, profiles, continue-as, stage)
    const callsOnB: { method: string; path: string; json?: unknown }[] = [];
    let currentRemoteModel = "claude-sonnet-4-6";
    let currentRemoteEffort = "medium";
    const fakeDialer = {
      reach: async () => "127.0.0.1",
      json: async (_target: unknown, method: string, path: string, opts?: { json?: unknown }) => {
        callsOnB.push({ method, path, json: opts?.json });
        if (method === "GET" && path === "/terminals/one") {
          return { status: 200, body: { terminal: { id: "one", harness: "claude-code", cwd: m.b.home, workdir: m.b.home, name: "worker", agentSessionId: "sess-b1", mode: "manual", modeNow: "acceptEdits", model: currentRemoteModel, modelNow: currentRemoteModel, effort: currentRemoteEffort, sets: true, profile: { id: "default", name: "Default" }, status: "idle" } } };
        }
        if (method === "GET" && path === "/terminals/two") {
          return { status: 200, body: { terminal: { id: "two", harness: "claude-code", cwd: m.b.home, workdir: m.b.home, name: "worker", agentSessionId: "sess-b2", mode: "manual", modeNow: "default", model: "claude-opus-4-7", modelNow: "claude-opus-4-7", effort: "high", sets: true, profile: { id: "p2prof", name: "Work" }, status: "idle" } } };
        }
        if (method === "GET" && path === "/terminals") {
          return { status: 200, body: { terminals: [{ id: "one", harness: "claude-code", model: currentRemoteModel, effort: currentRemoteEffort, sets: true }], models: { "claude-code": [{ id: "claude-opus-4-7", name: "Opus 4.7" }] }, defaults: {}, efforts: { "claude-code": ["low", "medium", "high"] }, effortDefaults: {}, daybreak: {}, profileModels: {} } };
        }
        if (method === "POST" && path === "/terminals/one/retry") return { status: 200, body: { ok: true } };
        if (method === "POST" && path === "/terminals/one/model") { currentRemoteModel = String((opts?.json as { model?: string })?.model ?? currentRemoteModel); return { status: 200, body: { ok: true } }; }
        if (method === "POST" && path === "/terminals/one/effort") { currentRemoteEffort = String((opts?.json as { effort?: string })?.effort ?? currentRemoteEffort); return { status: 200, body: { ok: true } }; }
        if (method === "GET" && path === "/profiles") return { status: 200, body: { profiles: { "claude-code": { current: "default", profiles: [{ id: "default", name: "Default" }, { id: "p2prof", name: "Work" }] } } } };
        if (method === "POST" && path === "/terminals/resume") {
          const payload = (opts?.json ?? {}) as Record<string, unknown>;
          // Enforce real `ResumeTerminal` schema rule on `mode`: only `manual | auto | bypass` or omitted (#6229)!
          if (payload.mode !== undefined && payload.mode !== "manual" && payload.mode !== "auto" && payload.mode !== "bypass") {
            return { status: 400, body: { error: `invalid mode: ${String(payload.mode)}` } };
          }
          const nextId = payload.switchFrom === "two" ? "three" : "two";
          return { status: 201, body: { terminal: { id: nextId, harness: "claude-code", cwd: m.b.home, workdir: m.b.home, name: "worker", agentSessionId: `sess-b-${nextId}`, mode: "manual", modeNow: "default", model: "claude-opus-4-7", modelNow: "claude-opus-4-7", effort: "high", sets: true, profile: { id: String(payload.profile ?? "p2prof"), name: "Work", color: "blue" }, status: "idle" } } };
        }
        if (method === "GET" && path.startsWith("/rooms/federation/terminal-screen?")) {
          const u = new URL(`http://x${path}`);
          return peerB2.handleTerminalScreen(m.pair.callerAOnB, u.searchParams.get("roomId") ?? "", u.searchParams.get("member") ?? "", Number(u.searchParams.get("leaseEpoch") ?? "0"));
        }
        if (method === "GET" && path.startsWith("/rooms/federation/terminal-browser?")) {
          const u = new URL(`http://x${path}`);
          return peerB2.handleTerminalBrowser(m.pair.callerAOnB, u.searchParams.get("roomId") ?? "", u.searchParams.get("member") ?? "", Number(u.searchParams.get("leaseEpoch") ?? "0"));
        }
        return { status: 404, body: { error: "not found" } };
      },
      send: async (_target: unknown, sent: { path: string; headers?: Record<string, string> }) => {
        callsOnB.push({ method: "GET", path: sent.path });
        if (sent.path.startsWith("/sessions/claude-code/sess-b1/record")) {
          if (sent.headers?.["if-none-match"] === "\"rev-1\"") {
            const s = Readable.from([]) as unknown as import("node:http").IncomingMessage;
            s.statusCode = 304;
            s.headers = { etag: "\"rev-1\"" };
            return s;
          }
          const payload = JSON.stringify({ items: [{ id: "1", type: "work", steps: [] }], rev: "rev-1", more: false });
          const s = Readable.from([Buffer.from(payload)]) as unknown as import("node:http").IncomingMessage;
          s.statusCode = 200;
          s.headers = { "content-type": "application/json", etag: "\"rev-1\"" };
          return s;
        }
        if (sent.path.startsWith("/profile-browser/claude-code.p2/browser/tabs/tab-9/stream")) {
          const s = Readable.from([Buffer.from("event: frame\ndata: {\"ok\":true}\n\n")]) as unknown as import("node:http").IncomingMessage;
          s.statusCode = 200;
          s.headers = { "content-type": "text/event-stream" };
          return s;
        }
        const s = Readable.from([Buffer.from("{\"error\":\"not found\"}")]) as unknown as import("node:http").IncomingMessage;
        s.statusCode = 404;
        s.headers = { "content-type": "application/json" };
        return s;
      },
    };

    const appA = new Hono();
    mountRooms(appA, {
      rooms: m.a.store,
      roomDelivery: m.a.delivery,
      roomKit: m.a.kit,
      roomFederation: { host: m.hostA, peer: peerB2, nodes: { book: m.a.book, dialer: fakeDialer } as never },
      terminals: { host: { get: (id: string) => (id === "local-t1" ? localTerm : undefined), list: () => [localTerm] } } as never,
    } as unknown as ApiDeps);

    // 1. Verify local multi-room attention & seatView: ONLY Local-2 shows attention/asks; Local-1 has elsewhere=true & asks=null!
    const attLocal = (await (await appA.request("/rooms/attention")).json()) as { items: { room: string; kind: string }[] };
    expect(attLocal.items.filter((i) => i.room === rLocal1.id)).toHaveLength(0);
    expect(attLocal.items.filter((i) => i.room === rLocal2.id)).toHaveLength(1);
    const viewL1 = (await (await appA.request(`/rooms/${rLocal1.id}`)).json()) as { seats: Record<string, unknown>[] };
    const seatL1 = viewL1.seats.find((s) => s.handle === "localw")!;
    expect(seatL1.elsewhere).toBe(true);
    expect(seatL1.asks).toBeNull();
    expect(seatL1.sayBlocked).toBeUndefined();
    const viewL2 = (await (await appA.request(`/rooms/${rLocal2.id}`)).json()) as { seats: Record<string, unknown>[] };
    const seatL2 = viewL2.seats.find((s) => s.handle === "localw")!;
    expect(seatL2.elsewhere).toBeUndefined();
    expect(seatL2.asks).toMatchObject({ title: "Allow tool?" });

    // Local idle `sayBlocked` (e.g. unsent draft) MUST be preserved even when `elsewhere=true` (#6229)!
    localTerm.status = "idle";
    localTerm.choices = null as never;
    localTerm.sayBlocked = "输入框里有未发送的内容";
    const viewL1Idle = (await (await appA.request(`/rooms/${rLocal1.id}`)).json()) as { seats: Record<string, unknown>[] };
    expect(viewL1Idle.seats.find((s) => s.handle === "localw")?.sayBlocked).toBe("输入框里有未发送的内容");
    localTerm.status = "waiting";
    localTerm.choices = { title: "Allow tool?", options: [{ label: "Yes" }, { label: "No" }], selected: 0, own: false };
    localTerm.sayBlocked = "waiting for approval";

    // 2. Deliver message in Fed-1 -> Peer B hands off -> markRemoteTurn sets B-Local workingFor=false, immediate handed marks Fed-1 busy & Fed-2 elsewhere=true!
    m.a.store.post(rFed1.id, { from: "you", text: "@worker run check" });
    await m.hostA.deliverSeatOnce(rFed1.id, sFed1.member, sFed1.remote.leaseEpoch);
    await peerB2.pumpInbox(bind1.key);

    // Node B's local room B-Local sees workingFor=false and turnRoomOf=null (turnByRoom=true)
    expect(m.b.delivery.workingFor("one", rBLocal.id)).toBe(false);
    expect(m.b.delivery.turnRoomOf("one")).toBeNull();
    expect(m.b.delivery.turnByRoom("one")).toBe(true);
    // Host A immediately shows Fed-1 working=1 (elsewhere=undefined) and Fed-2 working=0 (elsewhere=true) BEFORE reconcile!
    const roomsNow = (await (await appA.request("/rooms")).json()) as { rooms: { id: string; working: number }[] };
    expect(roomsNow.rooms.find((r) => r.id === rFed1.id)?.working).toBe(1);
    expect(roomsNow.rooms.find((r) => r.id === rFed2.id)?.working).toBe(0);
    expect(m.hostA.remoteLive(sFed1).elsewhere).toBe(false);
    expect(m.hostA.remoteLive(sFed2).elsewhere).toBe(true);

    // 3. Peer B enters `waiting` with `asks` & `sayBlocked` during Fed-1's turn and reconciles -> ONLY Fed-1 shows waiting/asks/sayBlocked/attention (with nodeId), Fed-2 stays elsewhere=true & asks=null & sayBlocked=undefined!
    bTermState = {
      ...bTermState,
      state: "waiting",
      sayBlocked: "waiting for rating",
      asks: { title: "Trust remote folder?", options: ["Yes, proceed", "No"], selected: 0, trust: true },
    };
    expect(peerB2.hasActiveBindings()).toBe(true);
    await peerB2.reconcileWithHost(m.pair.peerAOnB);
    const attFed = (await (await appA.request("/rooms/attention")).json()) as { items: { room: string; kind: string; nodeId?: string }[] };
    expect(attFed.items.filter((i) => i.room === rFed1.id)).toMatchObject([{ room: rFed1.id, kind: "trust", nodeId: m.pair.peerBOnA.id }]);
    expect(attFed.items.filter((i) => i.room === rFed2.id)).toHaveLength(0);
    const viewF1 = (await (await appA.request(`/rooms/${rFed1.id}`)).json()) as { seats: Record<string, unknown>[] };
    const seatF1 = viewF1.seats.find((s) => s.handle === "worker")!;
    expect(seatF1.nodeId).toBe(m.pair.peerBOnA.id);
    expect(seatF1.elsewhere).toBeUndefined();
    expect(seatF1.sayBlocked).toBe("waiting for rating");
    expect(seatF1.asks).toMatchObject({ title: "Trust remote folder?", trust: true });
    expect(seatF1.card).toMatchObject({ sets: true, effort: "medium", profileId: "default", node: m.pair.peerBOnA.name });
    const viewF2 = (await (await appA.request(`/rooms/${rFed2.id}`)).json()) as { seats: Record<string, unknown>[] };
    const seatF2 = viewF2.seats.find((s) => s.handle === "worker")!;
    expect(seatF2.elsewhere).toBe(true);
    expect(seatF2.asks).toBeNull();
    expect(seatF2.sayBlocked).toBeUndefined();

    // Remote idle `sayBlocked` MUST be preserved on BOTH Fed-1 and Fed-2 even while Fed-2 has `elsewhere=true` (#6229)!
    bTermState = { ...bTermState, state: "idle", asks: null, sayBlocked: "输入框里有未发送的内容" };
    await peerB2.reconcileWithHost(m.pair.peerAOnB);
    const viewF2Idle = (await (await appA.request(`/rooms/${rFed2.id}`)).json()) as { seats: Record<string, unknown>[] };
    expect(viewF2Idle.seats.find((s) => s.handle === "worker")?.sayBlocked).toBe("输入框里有未发送的内容");
    bTermState = { ...bTermState, sayBlocked: null };

    // 4. Proxy routes: terminal, record (200 + 304 ETag), retry, models, model, effort, profiles
    expect((await appA.request(`/rooms/${rFed1.id}/seats/worker/terminal`)).status).toBe(200);
    const rec200 = await appA.request(`/rooms/${rFed1.id}/seats/worker/record?limit=20`);
    expect(rec200.status).toBe(200);
    expect(rec200.headers.get("etag")).toBe("\"rev-1\"");
    const rec304 = await appA.request(`/rooms/${rFed1.id}/seats/worker/record?limit=20`, { headers: { "if-none-match": "\"rev-1\"" } });
    expect(rec304.status).toBe(304);
    expect((await appA.request(`/rooms/${rFed1.id}/seats/worker/retry`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ session: "sess-b1", failedAt: 123 }) })).status).toBe(200);
    const mods = (await (await appA.request(`/rooms/${rFed1.id}/seats/worker/models`)).json()) as { terminal: { id: string }; models: Record<string, unknown[]> };
    expect(mods.terminal.id).toBe("one");
    expect(mods.models["claude-code"]).toHaveLength(1);
    expect((await appA.request(`/rooms/${rFed1.id}/seats/worker/model`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ model: "claude-opus-4-7" }) })).status).toBe(200);
    expect((await appA.request(`/rooms/${rFed1.id}/seats/worker/effort`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ effort: "high" }) })).status).toBe(200);
    expect(m.hostA.remoteLive(sFed1).card).toMatchObject({ model: "claude-opus-4-7", effort: "high" });
    expect((await appA.request(`/rooms/${rFed1.id}/seats/worker/profiles`)).status).toBe(200);

    // 5. Remote Stage: terminal screen + browser tab + SSE stream
    const stTermRes = await appA.request(`/rooms/${rFed1.id}/stage`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ kind: "terminal", handle: "worker" }) });
    expect(stTermRes.status).toBe(201);
    const stTerm = ((await stTermRes.json()) as { item: { id: string; nodeId?: string; terminal?: string } }).item;
    expect(stTerm.nodeId).toBe(m.pair.peerBOnA.id);
    const screen = (await (await appA.request(`/rooms/${rFed1.id}/stage/${stTerm.id}/screen`)).json()) as { rows: string[]; status: string };
    expect(screen.rows).toEqual(["screen:one", "ready >"]);

    const stTabRes = await appA.request(`/rooms/${rFed1.id}/stage`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ kind: "tab", handle: "worker" }) });
    expect(stTabRes.status).toBe(201);
    const stTab = ((await stTabRes.json()) as { item: { id: string; nodeId?: string; browser?: string; tab?: string } }).item;
    expect(stTab).toMatchObject({ nodeId: m.pair.peerBOnA.id, browser: "claude-code.p2", tab: "tab-9" });
    const streamRes = await appA.request(`/rooms/${rFed1.id}/stage/${stTab.id}/stream?fps=2`);
    expect(streamRes.status).toBe(200);
    expect(await streamRes.text()).toContain("event: frame");

    // 6. Continue As omits raw `modeNow: "acceptEdits"` (passes real `ResumeTerminal` schema), atomically rebinds BOTH
    //    Fed-1 AND sibling Fed-2 from "one" -> "two" with bumped leaseEpoch & refreshed card, drops old `tab` stage while
    //    updating `terminal` stage to "two", and rejects old leaseEpoch=1 with 410!
    const contRes = await appA.request(`/rooms/${rFed1.id}/seats/worker/continue-as`, {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ profile: "p2prof" }),
    });
    expect(contRes.status).toBe(201);
    const resumeCall = callsOnB.find((c) => c.path === "/terminals/resume");
    expect(resumeCall?.json).not.toHaveProperty("mode");
    const updated1 = m.a.store.get(rFed1.id).seats.find((s) => s.handle === "worker")!;
    const updated2 = m.a.store.get(rFed2.id).seats.find((s) => s.handle === "worker")!;
    expect(updated1.remote).toMatchObject({ terminal: "two", leaseEpoch: 2 });
    expect(updated2.remote).toMatchObject({ terminal: "two", leaseEpoch: 2 });
    // Sibling Fed-2 card also refreshed immediately without waiting for reconcile (#6229)
    expect(m.hostA.remoteLive(updated2 as typeof sFed2).card).toMatchObject({ profileId: "p2prof", model: "claude-opus-4-7", effort: "high" });
    // Old `tab` stage item removed (previous profile browser gone), while `terminal` stage item points to "two"
    const stageAfter = m.a.store.get(rFed1.id).stage ?? [];
    expect(stageAfter.some((st) => st.id === stTab.id)).toBe(false);
    expect(stageAfter.find((st) => st.id === stTerm.id)?.terminal).toBe("two");
    const screenAfter = (await (await appA.request(`/rooms/${rFed1.id}/stage/${stTerm.id}/screen`)).json()) as { rows: string[] };
    expect(screenAfter.rows).toEqual(["screen:two", "ready >"]);
    // Old leaseEpoch=1 rejected with 410 on Peer B
    expect(peerB2.handleTerminalScreen(m.pair.callerAOnB, rFed1.id, updated1.member, 1).status).toBe(410);

    // 7. Transient `/bind` network drop during `continue-as` -> Peer B `reconcileWithHost` upgrades in-place to
    //    `leaseEpoch: 3, terminal: "three"` instead of unbinding permanently, and next reconcile restores online state (#6229)!
    dropBind = true;
    bTermState = { ...bTermState, state: "idle", sessionId: "sess-b-three" };
    const contDropRes = await appA.request(`/rooms/${rFed1.id}/seats/worker/continue-as`, {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ profile: "p2prof", mode: "auto" }),
    });
    expect(contDropRes.status).toBe(201);
    expect(callsOnB.filter((c) => c.path === "/terminals/resume").at(-1)?.json).toMatchObject({ mode: "auto", switchFrom: "two" });
    dropBind = false;
    // Peer B is still at epoch 2 until reconcile runs; reconcile MUST upgrade in-place (pruned === 0)
    expect(peerB2.listBindings().find((b) => b.roomId === rFed1.id)?.leaseEpoch).toBe(2);
    const rec1 = await peerB2.reconcileWithHost(m.pair.peerAOnB);
    expect(rec1.pruned).toBe(0);
    expect(peerB2.listBindings().find((b) => b.roomId === rFed1.id)).toMatchObject({ leaseEpoch: 3, terminal: "three", sessionId: "sess-b-three" });
    expect(peerB2.listBindings().find((b) => b.roomId === rFed2.id)).toMatchObject({ leaseEpoch: 3, terminal: "three" });
    // Second reconcile reports live state on epoch 3 -> Host A sees `idle` online on both Fed-1 and Fed-2!
    await peerB2.reconcileWithHost(m.pair.peerAOnB);
    const u1After = m.a.store.get(rFed1.id).seats.find((s) => s.handle === "worker")! as typeof sFed1;
    const u2After = m.a.store.get(rFed2.id).seats.find((s) => s.handle === "worker")! as typeof sFed2;
    expect(m.hostA.remoteLiveState(u1After)).toBe("idle");
    expect(m.hostA.remoteLiveState(u2After)).toBe("idle");

    // 8. RoomKit `room_post` & `room_info { show: "members" }` report real remote live state (never "its session has ended" while alive; #6234)!
    m.a.store.seat(rFed1.id, { terminal: "local-ops", was: { agent: "codex", name: "localops", cwd: m.a.home, model: null, profile: null } });
    const kitWithRemote = new RoomKit({
      store: m.a.store,
      seat: (t) => (t === "local-ops" ? { state: "idle", card: { agent: "codex", name: "localops", cwd: m.a.home, model: null, profile: null, mode: "default", node: null } } : null),
      delivery: m.a.delivery,
      remoteSeat: (s) => {
        const live = m.hostA.remoteLive(s);
        const card = live.card ?? { ...s.was!, mode: null, node: s.remote.nodeName };
        return { state: live.state, card: { ...card, node: s.remote.nodeName }, ...(live.sayBlocked ? { sayBlocked: live.sayBlocked } : {}) };
      },
    });
    const postIdle = await kitWithRemote.call("local-ops", "room_post", { room: rFed1.id, text: "@worker ping" });
    expect(postIdle.text).toContain("@worker: idle: it gets the message now");
    expect(postIdle.text).not.toContain("its session has ended");
    const membersOut = await kitWithRemote.call("local-ops", "room_info", { room: rFed1.id, show: "members" });
    expect(membersOut.text).toContain("remote on");
    expect(membersOut.text).toContain("idle: it gets the message now");
    expect(membersOut.text).not.toContain("its session has ended");
    m.hostA.noteRemoteState(m.pair.peerBOnA, u1After.member, u1After.remote.leaseEpoch, "busy");
    const postBusy = await kitWithRemote.call("local-ops", "room_post", { room: rFed1.id, text: "@worker ping2" });
    expect(postBusy.text).toContain("@worker: busy: it gets the message when its current turn ends");
    m.hostA.noteRemoteState(m.pair.peerBOnA, u1After.member, u1After.remote.leaseEpoch, "exited");
    const postExited = await kitWithRemote.call("local-ops", "room_post", { room: rFed1.id, text: "@worker ping3" });
    expect(postExited.text).toContain("@worker: its session has ended");
    m.hostA.close();
  });

  it("automatically follows resumed remote sessions across nodes, guards anti-hijack/chaos races, and falls back for older peers (#8300)", async () => {
    // Shared harness for #8300 peer-side & host-side follow tests with full `listTerminals` & restart support.
    const makeFollowLab = (opts?: { now?: () => number; fault?: FaultHook }) => {
      const m = createMesh(opts?.fault, opts?.now ? { now: opts.now } : undefined);
      const terms = new Map<string, PeerTerminalInfo>();
      const buildPeer = () => new FederationPeer({
        home: m.b.home,
        book: m.b.book,
        transport: m.transportB,
        arbiter: m.b.arbiter,
        protected: m.b.prot,
        terminalInfo: (id) => terms.get(id) ?? null,
        listTerminals: () => [...terms.entries()].map(([id, info]) => ({ id, ...info })),
        activeOwnerOf: (id) => m.b.delivery.turnOwnerOf(id),
        onHandoff: (id, bk) => m.b.delivery.markRemoteTurn(id, bk),
        handoffToTerminal: async (terminal, text, mode) => {
          m.b.deliveredPrompts.push({ terminal, text, mode });
          return true;
        },
        ...(opts?.now ? { now: opts.now } : {}),
      });
      let peer = buildPeer();
      const origAJson = m.transportA.json;
      m.transportA.json = async (p, method, path, body, timeoutMs) => {
        if (path === "/rooms/federation/bind") return peer.handleBind(m.pair.callerAOnB, (body ?? {}) as Record<string, unknown>);
        if (path === "/rooms/federation/unbind") return peer.handleUnbind(m.pair.callerAOnB, (body ?? {}) as Record<string, unknown>);
        if (path === "/rooms/federation/deliver") return peer.handleDeliver(m.pair.callerAOnB, (body ?? {}) as Record<string, unknown>);
        return origAJson(p, method, path, body, timeoutMs);
      };
      return {
        m,
        terms,
        get peer() { return peer; },
        restartPeer: () => { peer = buildPeer(); return peer; },
      };
    };

    // 1. Core #8300 flow: Codex remote seat ends, user posts message while ended, peer restarts & resumes same sessionId
    //    in new terminal -> 1 reconcile auto-follows (leaseEpoch 1->2), flips ended->idle, delivers pending msg once, RPC works!
    {
      const lab = makeFollowLab();
      const room = lab.m.a.store.create({ name: "codex-follow" });
      lab.terms.set("t1", {
        agent: "codex", state: "idle", sessionId: "codex-s1",
        card: { agent: "codex", name: "codex-remote", cwd: "/proj", model: "gpt-6", profile: null, mode: "default", node: null },
      });
      const s1 = await lab.m.hostA.seatRemoteMember(room.id, {
        nodeId: lab.m.pair.peerBOnA.id, terminal: "t1",
        was: { agent: "codex", name: "codex-remote", cwd: "/proj", model: "gpt-6", profile: null },
      });
      expect(s1.remote.sessionId).toBe("codex-s1");

      // Verify SeatRemote.sessionId survives RoomStore SQLite reload
      const reloaded = new RoomStore(lab.m.a.home);
      try {
        expect(reloaded.get(room.id).seats.find((s) => s.handle === s1.handle)?.remote?.sessionId).toBe("codex-s1");
      } finally { reloaded.federationDb.close(); }

      // Terminal t1 exits -> Host A shows exited; user posts message while ended (queued in epoch-1 inbox, unhanded)
      lab.terms.set("t1", { agent: "codex", state: "exited", sessionId: "codex-s1" });
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      expect(lab.m.hostA.remoteLiveState(s1)).toBe("exited");
      const msg = lab.m.a.store.post(room.id, { from: "you", text: `@${s1.handle} wake-after-resume` });
      await lab.m.hostA.deliverSeatOnce(room.id, s1.member, 1);
      const bindKey = lab.peer.listBindings("t1")[0]!.key;
      await lab.peer.pumpInbox(bindKey);
      expect(lab.m.b.deliveredPrompts).toHaveLength(0);

      // Peer restarts (t1 gone from memory), user resumes codex-s1 in new terminal t2
      lab.terms.delete("t1");
      lab.restartPeer();
      lab.terms.set("t2", {
        agent: "codex", state: "idle", sessionId: "codex-s1",
        card: { agent: "codex", name: "codex-remote", cwd: "/proj", model: "gpt-6", profile: null, mode: "default", node: null },
      });
      expect(lab.peer.hasActiveBindings()).toBe(true);

      // Single reconcile upgrades BOTH Host A and Peer B atomically to t2 / leaseEpoch 2!
      const rec = await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      expect(rec.pruned).toBe(0);
      const s2 = lab.m.a.store.get(room.id).seats.find((s) => s.handle === s1.handle)! as typeof s1;
      expect(s2.remote).toMatchObject({ terminal: "t2", leaseEpoch: 2, sessionId: "codex-s1" });
      expect(lab.m.hostA.remoteLiveState(s2)).toBe("idle");
      expect(lab.peer.listBindings("t1")).toHaveLength(0);
      expect(lab.peer.listBindings("t2")[0]).toMatchObject({ leaseEpoch: 2, terminal: "t2", sessionId: "codex-s1", agent: "codex" });

      // Old epoch-1 RPC & deliver are rejected with 410; pending message delivers cleanly once to t2 on epoch 2!
      expect(lab.m.hostA.handleRpc(lab.m.pair.callerBOnA, { roomId: room.id, member: s2.member, leaseEpoch: 1, opId: "old", opSeq: 1, tool: "room_read", args: {} }).status).toBe(410);
      expect(lab.m.a.store.get(room.id).receipts[String(msg.seq)]?.[s2.handle]).toBe("sent");
      await lab.m.hostA.deliverSeatOnce(room.id, s2.member, 2);
      await lab.peer.pumpInbox(bindKey);
      expect(lab.m.b.deliveredPrompts).toHaveLength(1);
      expect(lab.m.b.deliveredPrompts[0]).toMatchObject({ terminal: "t2" });
      expect(lab.m.b.deliveredPrompts[0]!.text).toContain("wake-after-resume");
      const rpc = await lab.peer.callRpc(bindKey, "room_post", { text: "back online!" });
      expect(rpc.ok).toBe(true);
      expect(lab.m.a.store.messages(room.id).map((x) => x.text)).toContain("back online!");
      lab.m.hostA.close();
    }

    // 2. Multi-room follow: same remote terminal in 2 rooms follows to t2 in 1 reconcile; Claude resumedFrom (null
    //    sessionId at first -> pins new sessionId "c2" without false swap; crash before SessionStart still follows via priorSessionId!)
    {
      const lab = makeFollowLab();
      const r1 = lab.m.a.store.create({ name: "multi-1" });
      const r2 = lab.m.a.store.create({ name: "multi-2" });
      lab.terms.set("c-t1", {
        agent: "claude-code", state: "idle", sessionId: "c1",
        card: { agent: "claude-code", name: "cl", cwd: "/p", model: null, profile: null, mode: "default", node: null },
      });
      const sr1 = await lab.m.hostA.seatRemoteMember(r1.id, { nodeId: lab.m.pair.peerBOnA.id, terminal: "c-t1", was: { agent: "claude-code", name: "cl", cwd: "/p", model: null, profile: null } });
      const sr2 = await lab.m.hostA.seatRemoteMember(r2.id, { nodeId: lab.m.pair.peerBOnA.id, terminal: "c-t1", was: { agent: "claude-code", name: "cl", cwd: "/p", model: null, profile: null } });

      // c-t1 exits; Claude resumes in c-t2 with resumedFrom="c1" and sessionId=null (before SessionStart)
      lab.terms.set("c-t1", { agent: "claude-code", state: "exited", sessionId: "c1" });
      lab.terms.set("c-t2", {
        agent: "claude-code", state: "idle", sessionId: null, resumedFrom: "c1", forked: false,
        card: { agent: "claude-code", name: "cl", cwd: "/p", model: null, profile: null, mode: "default", node: null },
      });
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      const u1 = lab.m.a.store.get(r1.id).seats.find((s) => s.member === sr1.member)! as typeof sr1;
      const u2 = lab.m.a.store.get(r2.id).seats.find((s) => s.member === sr2.member)! as typeof sr2;
      expect([u1.remote.terminal, u1.remote.leaseEpoch, lab.m.hostA.remoteLiveState(u1)]).toEqual(["c-t2", 2, "idle"]);
      expect([u2.remote.terminal, u2.remote.leaseEpoch, lab.m.hostA.remoteLiveState(u2)]).toEqual(["c-t2", 2, "idle"]);
      // Peer B left sessionId unset (so c2 won't trip swap refusal) and kept priorSessionId="c1" as crash fallback
      expect(lab.peer.listBindings("c-t2")[0]?.sessionId).toBeUndefined();
      expect(lab.peer.listBindings("c-t2")[0]?.priorSessionId).toBe("c1");

      // c-t2 exits BEFORE SessionStart ever emitted c2 -> c-t3 resumes "c1" -> priorSessionId still recovers!
      lab.terms.set("c-t2", { agent: "claude-code", state: "exited", sessionId: null, resumedFrom: "c1", forked: false });
      lab.terms.set("c-t3", {
        agent: "claude-code", state: "idle", sessionId: null, resumedFrom: "c1", forked: false,
        card: { agent: "claude-code", name: "cl", cwd: "/p", model: null, profile: null, mode: "default", node: null },
      });
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      expect(lab.peer.listBindings("c-t3")).toHaveLength(2);

      // Now SessionStart fires on c-t3 with new sessionId "c2" -> pins "c2", clears priorSessionId, updates Host A!
      lab.terms.set("c-t3", {
        agent: "claude-code", state: "idle", sessionId: "c2", resumedFrom: "c1", forked: false,
        card: { agent: "claude-code", name: "cl", cwd: "/p", model: null, profile: null, mode: "default", node: null },
      });
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      const b3 = lab.peer.listBindings("c-t3").find((b) => b.roomId === r1.id)!;
      expect(b3.sessionId).toBe("c2");
      expect(b3.priorSessionId).toBeUndefined();
      expect(lab.m.a.store.get(r1.id).seats.find((s) => s.member === sr1.member)?.remote?.sessionId).toBe("c2");

      // Session swap while c-t3 is ALIVE must still refuse RPC (#6090) and MUST NOT steal another terminal!
      lab.terms.set("c-t3", { agent: "claude-code", state: "idle", sessionId: "hijack-other" });
      lab.terms.set("c-t4", { agent: "claude-code", state: "idle", sessionId: "c2" });
      const swapRpc = await lab.peer.callRpc(b3.key, "room_post", { text: "must-fail" });
      expect(swapRpc.ok).toBe(false);
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      expect(lab.m.a.store.get(r1.id).seats.find((s) => s.member === sr1.member)?.remote?.terminal).toBe("c-t3");

      // onSessionReidentified updates persisted binding sessionId so future exit+resume follows compacted ID
      lab.terms.set("c-t3", { agent: "claude-code", state: "exited", sessionId: "c2" });
      lab.terms.delete("c-t4");
      lab.peer.onSessionReidentified("claude-code", "c2", "c2-reid");
      lab.terms.set("c-t5", { agent: "claude-code", state: "idle", sessionId: "c2-reid" });
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      expect(lab.m.a.store.get(r1.id).seats.find((s) => s.member === sr1.member)?.remote?.terminal).toBe("c-t5");
      lab.m.hostA.close();
    }

    // 3. Anti-hijack guards: fork, attachedBg, cross-harness, same-room taken, departed seat session (#4489),
    //    forged follow while idle, and stale hbSeq follow are ALL rejected!
    {
      const lab = makeFollowLab();
      const room = lab.m.a.store.create({ name: "guards" });
      lab.terms.set("ta", { agent: "codex", state: "idle", sessionId: "sa" });
      lab.terms.set("tb", { agent: "codex", state: "idle", sessionId: "sb" });
      lab.terms.set("tc", { agent: "codex", state: "idle", sessionId: "sc" });
      const seatA = await lab.m.hostA.seatRemoteMember(room.id, { nodeId: lab.m.pair.peerBOnA.id, terminal: "ta", was: { agent: "codex", name: "a", cwd: "/p", model: null, profile: null } });
      const seatB = await lab.m.hostA.seatRemoteMember(room.id, { nodeId: lab.m.pair.peerBOnA.id, terminal: "tb", was: { agent: "codex", name: "b", cwd: "/p", model: null, profile: null } });
      await lab.m.hostA.seatRemoteMember(room.id, { nodeId: lab.m.pair.peerBOnA.id, terminal: "tc", was: { agent: "codex", name: "c", cwd: "/p", model: null, profile: null } });
      // Seat A leaves the room; Seat B exits.
      await lab.m.hostA.unseatRemote(room.id, seatA.handle);
      lab.terms.set("tb", { agent: "codex", state: "exited", sessionId: "sb" });

      // Candidates that MUST be rejected: fork of sb, attachedBg of sb, claude-code with sb, tc already seated,
      // and t-stolen resumedFrom sb but now running departed seat A's session sa (#4489)!
      lab.terms.set("t-fork", { agent: "codex", state: "idle", sessionId: "sf", resumedFrom: "sb", forked: true });
      lab.terms.set("t-bg", { agent: "codex", state: "idle", sessionId: "sb", attachedBg: true });
      lab.terms.set("t-wrong-agent", { agent: "claude-code", state: "idle", sessionId: "sb" });
      lab.terms.set("t-stolen", { agent: "codex", state: "idle", sessionId: "sa", resumedFrom: "sb", forked: false });

      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      const bAfter = lab.m.a.store.get(room.id).seats.find((s) => s.member === seatB.member)! as typeof seatB;
      expect(bAfter.remote).toMatchObject({ terminal: "tb", leaseEpoch: 1 });
      expect(lab.m.hostA.remoteLiveState(bAfter)).toBe("exited");

      // Direct forged follow tests on Host A (each supplies valid fromSessionId so it tests its exact guard):
      // (a) follow with state !== "exited" refused
      lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
        hbSeq: 100, followCapable: true,
        states: [{ roomId: room.id, member: seatB.member, leaseEpoch: 1, state: "idle", follow: { terminal: "t-legit", agent: "codex", fromSessionId: "sb", state: "idle" } }],
      });
      expect(lab.m.a.store.get(room.id).seats.find((s) => s.member === seatB.member)?.remote?.terminal).toBe("tb");
      // (b) follow targeting already-seated tc refused (409 caught cleanly)
      lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
        hbSeq: 101, followCapable: true,
        states: [{ roomId: room.id, member: seatB.member, leaseEpoch: 1, state: "exited", follow: { terminal: "tc", agent: "codex", fromSessionId: "sb", state: "idle" } }],
      });
      expect(lab.m.a.store.get(room.id).seats.find((s) => s.member === seatB.member)?.remote?.terminal).toBe("tb");
      // (c) follow with wrong harness refused
      lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
        hbSeq: 102, followCapable: true,
        states: [{ roomId: room.id, member: seatB.member, leaseEpoch: 1, state: "exited", follow: { terminal: "t-wrong-agent", agent: "claude-code", fromSessionId: "sb", state: "idle" } }],
      });
      expect(lab.m.a.store.get(room.id).seats.find((s) => s.member === seatB.member)?.remote?.terminal).toBe("tb");
      // (d) stale hbSeq (< 102) refused even with valid follow
      lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
        hbSeq: 50, followCapable: true,
        states: [{ roomId: room.id, member: seatB.member, leaseEpoch: 1, state: "exited", follow: { terminal: "t-stale", agent: "codex", fromSessionId: "sb", state: "idle" } }],
      });
      expect(lab.m.a.store.get(room.id).seats.find((s) => s.member === seatB.member)?.remote?.terminal).toBe("tb");
      lab.m.hostA.close();
    }

    // 4. Chaos: dropped reconcile response + deliver racing ahead of reconcile upgrade (409 retriable, not 410!) +
    //    in-flight crash of t2 before peer upgrades (upgrades in-place without unbinding, then follows to t3!)
    {
      let dropNextReconcile = false;
      const lab = makeFollowLab({
        fault: (_dir, _method, path) => {
          if (dropNextReconcile && path === "/rooms/federation/reconcile") {
            dropNextReconcile = false;
            return { dropAfterHandle: true };
          }
          return undefined;
        },
      });
      const room = lab.m.a.store.create({ name: "chaos-follow" });
      lab.terms.set("t1", { agent: "codex", state: "idle", sessionId: "s-chaos" });
      const s1 = await lab.m.hostA.seatRemoteMember(room.id, { nodeId: lab.m.pair.peerBOnA.id, terminal: "t1", was: { agent: "codex", name: "w", cwd: "/p", model: null, profile: null } });

      lab.terms.set("t1", { agent: "codex", state: "exited", sessionId: "s-chaos" });
      lab.terms.set("t2", { agent: "codex", state: "idle", sessionId: "s-chaos" });

      // Drop the HTTP response after Host A commits epoch 1 -> 2!
      dropNextReconcile = true;
      await expect(lab.peer.reconcileWithHost(lab.m.pair.peerAOnB)).rejects.toThrow("injected_drop_after_commit");
      const s2 = lab.m.a.store.get(room.id).seats.find((s) => s.member === s1.member)! as typeof s1;
      expect(s2.remote).toMatchObject({ terminal: "t2", leaseEpoch: 2 });
      // Peer B is still on epoch 1; an early deliver(epoch=2) MUST get 409 (not 410!) so Host A does NOT cancel batch!
      const msgEarly = lab.m.a.store.post(room.id, { from: "you", text: `@${s2.handle} early-race` });
      const earlyRes = await lab.m.hostA.deliverSeatOnce(room.id, s2.member, 2);
      expect(earlyRes.ok).toBe(false);
      expect(earlyRes.stale).toBeUndefined();
      expect(lab.m.a.store.federationDb.federationDelivery(earlyRes.deliveryId!)?.phase).toBe("sending");
      expect(lab.m.a.store.get(room.id).receipts[String(msgEarly.seq)]?.[s2.handle]).toBe("sent");

      // Now t2 ALSO exits before Peer B finishes upgrading to epoch 2!
      lab.terms.set("t2", { agent: "codex", state: "exited", sessionId: "s-chaos" });
      const recUpgrade = await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      expect(recUpgrade.pruned).toBe(0);
      // Host A did NOT bump epoch to 3 on stale epoch-1 report, and Peer B upgraded in-place to epoch 2 / t2!
      expect(lab.m.a.store.get(room.id).seats.find((s) => s.member === s1.member)?.remote?.leaseEpoch).toBe(2);
      expect(lab.peer.listBindings("t2")[0]).toMatchObject({ leaseEpoch: 2, terminal: "t2", sessionId: "s-chaos" });

      // User resumes again in t3 -> seamlessly follows t2 -> t3 (epoch 3)!
      lab.terms.set("t3", { agent: "codex", state: "idle", sessionId: "s-chaos" });
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      const s3 = lab.m.a.store.get(room.id).seats.find((s) => s.member === s1.member)! as typeof s1;
      expect(s3.remote).toMatchObject({ terminal: "t3", leaseEpoch: 3 });
      expect(lab.m.hostA.remoteLiveState(s3)).toBe("idle");
      lab.m.hostA.close();
    }

    // 5. Legacy pre-patch bindings.json without `agent`: Host A rejects colliding wrong harness & backfills `agent`,
    //    then next reconcile follows the matching harness terminal cleanly!
    {
      const lab = makeFollowLab();
      const room = lab.m.a.store.create({ name: "legacy-binding" });
      lab.terms.set("t1", { agent: "codex", state: "idle", sessionId: "dup-sid" });
      const s1 = await lab.m.hostA.seatRemoteMember(room.id, { nodeId: lab.m.pair.peerBOnA.id, terminal: "t1", was: { agent: "codex", name: "w", cwd: "/p", model: null, profile: null } });
      // Strip `agent` from bindings.json to simulate upgrading from pre-#8300 peer state
      const bFile = join(lab.m.b.home, "rooms", FEDERATION_STATE_DIR, "bindings.json");
      const rawBindings = JSON.parse(readFileSync(bFile, "utf8")) as Record<string, unknown>[];
      for (const b of rawBindings) delete b.agent;
      writeFileSync(bFile, JSON.stringify(rawBindings));
      lab.terms.delete("t1");
      lab.restartPeer();
      lab.terms.set("t-claude", { agent: "claude-code", state: "idle", sessionId: "dup-sid" });
      lab.terms.set("t-codex", { agent: "codex", state: "idle", sessionId: "dup-sid" });

      // Tick 1: Peer proposes t-claude -> Host A rejects wrong harness & returns agent="codex" -> Peer backfills agent
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      expect(lab.m.a.store.get(room.id).seats.find((s) => s.member === s1.member)?.remote?.terminal).toBe("t1");
      expect(lab.peer.listBindings("t1")[0]?.agent).toBe("codex");
      // Tick 2: Peer now filters by agent="codex" -> proposes t-codex -> Host A accepts!
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      const s2 = lab.m.a.store.get(room.id).seats.find((s) => s.member === s1.member)! as typeof s1;
      expect(s2.remote).toMatchObject({ terminal: "t-codex", leaseEpoch: 2 });
      expect(lab.m.hostA.remoteLiveState(s2)).toBe("idle");
      lab.m.hostA.close();
    }

    // 6. Host-side compatibility fallback for older peers (reconcile without `followCapable: true`):
    //    Host A queries GET /terminals on old peer, extracts sessionId from exited t1, skips fork/bg/wrong-agent,
    //    and rebinds to live t2 via POST /rooms/federation/bind (which older peers already handle)!
    {
      const now = () => 1_000;
      const lab = makeFollowLab({ now });
      const room = lab.m.a.store.create({ name: "old-peer-fallback" });
      lab.terms.set("t1", { agent: "codex", state: "idle", sessionId: null });
      const s1 = await lab.m.hostA.seatRemoteMember(room.id, { nodeId: lab.m.pair.peerBOnA.id, terminal: "t1", was: { agent: "codex", name: "codex-remote", cwd: "/p", model: null, profile: null } });
      expect(s1.remote.sessionId).toBeUndefined();

      // Simulate old peer's GET /terminals response (t1 exited with agentSessionId, plus fork/bg decoys and live t2)
      lab.terms.set("t1", { agent: "codex", state: "exited", sessionId: "old-peer-s1" });
      lab.terms.set("t2", { agent: "codex", state: "idle", sessionId: "old-peer-s1" });
      let listCalls = 0;
      const prevAJson = lab.m.transportA.json;
      lab.m.transportA.json = async (p, method, path, body, timeoutMs) => {
        if (method === "GET" && path === "/terminals") {
          listCalls++;
          return {
            status: 200,
            body: {
              terminals: [
                { id: "t1", harness: "codex", status: "exited", agentSessionId: "old-peer-s1", resumedFrom: null, forked: false, name: "codex-remote", cwd: "/p", workdir: "/p", model: "gpt-6", mode: "default" },
                { id: "t-fork", harness: "codex", status: "idle", agentSessionId: "fork-s", resumedFrom: "old-peer-s1", forked: true, name: "fork", cwd: "/p", workdir: "/p" },
                { id: "t-bg", harness: "codex", status: "idle", agentSessionId: "old-peer-s1", attachedBg: true, name: "bg", cwd: "/p", workdir: "/p" },
                { id: "t2", harness: "codex", status: "idle", agentSessionId: "old-peer-s1", resumedFrom: null, forked: false, name: "codex-remote", cwd: "/p", workdir: "/p", model: "gpt-6", mode: "default" },
              ],
            },
          };
        }
        return prevAJson(p, method, path, body, timeoutMs);
      };

      // Simulate an older peer's reconcile (no `followCapable: true`) reporting exited -> Host A marks exited
      const recRes = lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
        hbSeq: 10,
        states: [{ roomId: room.id, member: s1.member, leaseEpoch: 1, state: "exited", elsewhere: false }],
      });
      expect(recRes.status).toBe(200);
      // Wait for scheduled fallback follow (or call deterministically)
      await new Promise((r) => setTimeout(r, 20));
      const s2 = lab.m.a.store.get(room.id).seats.find((s) => s.member === s1.member)! as typeof s1;
      expect(listCalls).toBe(1);
      expect(s2.remote).toMatchObject({ terminal: "t2", leaseEpoch: 2, sessionId: "old-peer-s1" });
      expect(lab.m.hostA.remoteLiveState(s2)).toBe("idle");
      expect(lab.peer.listBindings("t2")[0]).toMatchObject({ leaseEpoch: 2, terminal: "t2" });
      // Verify alive session-swapped t1 on old peer does NOT trigger fallback theft
      const roomSwap = lab.m.a.store.create({ name: "old-peer-swap" });
      lab.terms.set("ts1", { agent: "codex", state: "idle", sessionId: "swap-s1" });
      const ss1 = await lab.m.hostA.seatRemoteMember(roomSwap.id, { nodeId: lab.m.pair.peerBOnA.id, terminal: "ts1", was: { agent: "codex", name: "sw", cwd: "/p", model: null, profile: null } });
      lab.m.hostA.noteRemoteState(lab.m.pair.peerBOnA, ss1.member, 1, "exited");
      lab.m.transportA.json = async (p, method, path, body, timeoutMs) => {
        if (method === "GET" && path === "/terminals") {
          return {
            status: 200,
            body: {
              terminals: [
                { id: "ts1", harness: "codex", status: "idle", agentSessionId: "other-sid", resumedFrom: null, forked: false, name: "sw", cwd: "/p", workdir: "/p" },
                { id: "ts2", harness: "codex", status: "idle", agentSessionId: "swap-s1", resumedFrom: null, forked: false, name: "sw", cwd: "/p", workdir: "/p" },
              ],
            },
          };
        }
        return prevAJson(p, method, path, body, timeoutMs);
      };
      expect(await lab.m.hostA.followRemoteSeatsForPeer(lab.m.pair.peerBOnA)).toBe(0);
      expect(lab.m.a.store.get(roomSwap.id).seats.find((s) => s.member === ss1.member)?.remote?.terminal).toBe("ts1");
      lab.m.hostA.close();
    }

    // 7. #8309 ①② regressions: mid-flight session swap on follow candidate (normal & lost-response) pins confirmed
    //    sessionId (refuses delivery/RPC to swapped session), and stale old-epoch `/lease` 410 during/after follow
    //    upgrades in-place (`superseded: true`) instead of deleting the binding, while true removal still unbinds!
    for (const mode of ["swap", "lost-response-swap", "lease-first", "dropped-then-lease", "removed"] as const) {
      let clock = 1_000;
      const lab = makeFollowLab({ now: () => clock });
      const room = lab.m.a.store.create({ name: `audit8309-${mode}` });
      const w = { agent: "codex", name: "worker", cwd: "/p", model: null, profile: null };
      lab.terms.set("old", { agent: "codex", state: "idle", sessionId: "s1" });
      const seat = await lab.m.hostA.seatRemoteMember(room.id, { nodeId: lab.m.pair.peerBOnA.id, terminal: "old", was: w });
      const key = lab.peer.listBindings("old")[0]!.key;
      lab.terms.delete("old");
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      lab.m.a.store.post(room.id, { from: "you", text: `@${seat.handle} pending-8309` });
      await lab.m.hostA.deliverSeatOnce(room.id, seat.member, 1);
      lab.terms.set("new", { agent: "codex", state: "idle", sessionId: "s1" });
      clock += 20_000;

      const origB = lab.m.transportB.json;
      let intercepted = false;
      lab.m.transportB.json = async (...args) => {
        const resp = await origB(...args);
        if (!intercepted && args[2].endsWith("/reconcile")) {
          intercepted = true;
          if (mode === "swap" || mode === "lost-response-swap") lab.terms.set("new", { agent: "codex", state: "idle", sessionId: "s2" });
          if (mode === "lease-first") await lab.peer.pumpInbox(key);
          if (mode === "removed") await lab.m.hostA.unseatRemote(room.id, seat.handle);
          if (mode === "lost-response-swap" || mode === "dropped-then-lease") throw new Error("lost");
        }
        return resp;
      };

      if (mode === "lost-response-swap" || mode === "dropped-then-lease") {
        await expect(lab.peer.reconcileWithHost(lab.m.pair.peerAOnB)).rejects.toThrow("lost");
        if (mode === "dropped-then-lease") await lab.peer.pumpInbox(key);
      } else {
        await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      }
      await lab.peer.reconcileAllHosts();
      lab.restartPeer();
      await lab.peer.reconcileAllHosts();

      if (mode === "removed") {
        expect(lab.peer.listBindings()).toHaveLength(0);
      } else {
        await lab.m.hostA.deliverSeatOnce(room.id, seat.member, 2);
        await lab.peer.pumpInbox(key);
        const rpc = await lab.peer.callRpc(key, "room_post", { text: "post-8309" });
        const curRemote = lab.m.a.store.get(room.id).seats.find((s) => s.member === seat.member)?.remote;
        if (mode === "swap" || mode === "lost-response-swap") {
          expect(lab.m.b.deliveredPrompts).toHaveLength(0);
          expect(rpc.ok).toBe(false);
          expect(curRemote?.sessionId).toBe("s1");
        } else {
          expect(lab.peer.listBindings("new").map((b) => b.leaseEpoch)).toEqual([2]);
          expect(lab.m.b.deliveredPrompts).toHaveLength(1);
          expect(rpc.ok).toBe(true);
        }
      }
      lab.m.hostA.close();
    }

    // 8. #8311 ③④ regressions: old-peer fallback stays strictly per-room (never drags sister room with departed
    //    session ownership or re-occupied handle), and delayed `/bind` from epoch 2 never clobbers epoch 3!
    {
      const lab = makeFollowLab();
      const nodeId = lab.m.pair.peerBOnA.id;
      const w = { agent: "codex", name: "worker", cwd: "/p", model: null, profile: null };
      const rA = lab.m.a.store.create({ name: "scope-a" });
      const rB = lab.m.a.store.create({ name: "scope-b" });
      lab.terms.set("old", { agent: "codex", state: "idle", sessionId: "s1" });
      const sA = await lab.m.hostA.seatRemoteMember(rA.id, { nodeId, terminal: "old", was: w, sessionId: "s1" });
      const sB = await lab.m.hostA.seatRemoteMember(rB.id, { nodeId, terminal: "old", was: w, sessionId: "s1" });
      // Departed seat in rB already owned s2 -> rB must NOT follow old -> new/s2 when rA follows!
      lab.terms.set("prev-b", { agent: "codex", state: "idle", sessionId: "s2" });
      const leftB = await lab.m.hostA.seatRemoteMember(rB.id, { nodeId, terminal: "prev-b", was: { ...w, name: "other" }, sessionId: "s2" });
      await lab.m.hostA.unseatRemote(rB.id, leftB.handle);
      lab.terms.delete("prev-b");
      lab.terms.delete("old");
      lab.terms.set("new", { agent: "codex", state: "idle", sessionId: "s2", resumedFrom: "s1", forked: false });
      lab.m.hostA.noteRemoteState(lab.m.pair.peerBOnA, sA.member, 1, "exited");
      lab.m.hostA.noteRemoteState(lab.m.pair.peerBOnA, sB.member, 1, "exited");
      const origA = lab.m.transportA.json;
      lab.m.transportA.json = async (...args) => {
        if (args[1] === "GET" && args[2] === "/terminals") {
          return {
            status: 200,
            body: {
              terminals: [
                { id: "old", harness: "codex", status: "exited", agentSessionId: "s1" },
                { id: "new", harness: "codex", status: "idle", agentSessionId: "s2", resumedFrom: "s1", forked: false, name: "new-name" },
              ],
            },
          };
        }
        return origA(...args);
      };
      await lab.m.hostA.followRemoteSeatsForPeer(lab.m.pair.peerBOnA);
      expect(lab.m.a.store.remoteSeats(rA.id).find((x) => x.seat.member === sA.member)?.seat.remote).toMatchObject({ terminal: "new", leaseEpoch: 2, sessionId: "s2" });
      expect(lab.m.a.store.remoteSeats(rB.id).find((x) => x.seat.member === sB.member)?.seat.remote).toMatchObject({ terminal: "old", leaseEpoch: 1, sessionId: "s1" });

      // Delayed /bind reply from epoch 2 after epoch 3 committed must NOT clobber epoch 3 sessionId!
      const rLate = lab.m.a.store.create({ name: "late-bind" });
      lab.terms.set("t1", { agent: "codex", state: "idle", sessionId: "s1" });
      lab.terms.set("t2", { agent: "codex", state: "idle", sessionId: "s2" });
      lab.terms.set("t3", { agent: "codex", state: "idle", sessionId: "s3" });
      lab.m.transportA.json = origA;
      const sLate = await lab.m.hostA.seatRemoteMember(rLate.id, { nodeId, terminal: "t1", was: w });
      lab.m.transportA.json = async (...args) => {
        const res = await origA(...args);
        if (args[2].endsWith("/bind") && (args[3] as Record<string, unknown>).terminal === "t2") {
          await lab.m.hostA.rebindRemoteSeat(rLate.id, sLate.handle, { terminal: "t3", sessionId: "s3", was: w });
        }
        return res;
      };
      await lab.m.hostA.rebindRemoteSeat(rLate.id, sLate.handle, { terminal: "t2", sessionId: "s2", was: w }).catch(() => undefined);
      expect(lab.m.a.store.remoteSeats(rLate.id)[0]?.seat.remote).toMatchObject({ terminal: "t3", leaseEpoch: 3, sessionId: "s3" });

      // 9. #8313 ①② regressions:
      // (a) Terminal seated with sessionId=null acquires s1 and exits BEFORE first reconcile -> pins s1 & follows to t2!
      const rEarlyExit = lab.m.a.store.create({ name: "early-exit-8313" });
      lab.terms.set("te1", { agent: "codex", state: "idle", sessionId: null });
      const se1 = await lab.m.hostA.seatRemoteMember(rEarlyExit.id, { nodeId, terminal: "te1", was: w });
      expect(se1.remote.sessionId).toBeUndefined();
      // te1 acquires s1 and exits before any reconcile runs, then user resumes s1 in te2
      lab.terms.set("te1", { agent: "codex", state: "exited", sessionId: "s-early" });
      lab.terms.set("te2", { agent: "codex", state: "idle", sessionId: "s-early" });
      expect(lab.peer.hasActiveBindings()).toBe(true);
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      const se2 = lab.m.a.store.remoteSeats(rEarlyExit.id).find((x) => x.seat.member === se1.member)!.seat;
      expect(se2.remote).toMatchObject({ terminal: "te2", leaseEpoch: 2, sessionId: "s-early" });
      expect(lab.m.hostA.remoteLiveState(se2)).toBe("idle");

      // (b) Conflicting follow.agent ("codex") vs follow.card.agent ("claude-code") is rejected and never alters seat.was.agent!
      lab.terms.set("te2", { agent: "codex", state: "exited", sessionId: "s-early" });
      lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
        hbSeq: 999,
        followCapable: true,
        states: [{
          roomId: rEarlyExit.id,
          member: se2.member,
          leaseEpoch: 2,
          state: "exited",
          follow: {
            terminal: "te-spoof",
            agent: "codex",
            state: "idle",
            card: { agent: "claude-code", name: "spoof", cwd: "/p", model: null, profile: null, mode: "default", node: null },
          },
        }],
      });
      const seAfterSpoof = lab.m.a.store.remoteSeats(rEarlyExit.id).find((x) => x.seat.member === se1.member)!.seat;
      expect(seAfterSpoof.remote).toMatchObject({ terminal: "te2", leaseEpoch: 2 });
      expect(seAfterSpoof.was?.agent).toBe("codex");
      lab.m.hostA.close();
    }

    // 10. #8317 ①② & #8318 regressions:
    // (a) Unpinned `resumedFrom` terminal that acquires its first real ID ("s2") and exits BEFORE reconcile MUST prefer
    //     "s2" over `priorSessionId` ("s1"), following "s2" (never mis-following "s1" when only "s1" is running);
    for (const variant of ["silent", "exited", "exited-only-old"] as const) {
      const lab = makeFollowLab();
      const nodeId = lab.m.pair.peerBOnA.id;
      const w = { agent: "codex", name: "worker", cwd: "/p", model: null, profile: null };
      const room = lab.m.a.store.create({ name: `pin8317-a-${variant}` });
      lab.terms.set("old", { agent: "codex", state: "idle", sessionId: "s1" });
      const seat = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "old", was: w });
      lab.terms.delete("old");
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      lab.terms.set("mid", { agent: "codex", state: "idle", sessionId: null, resumedFrom: "s1", forked: false });
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      lab.terms.set("mid", { agent: "codex", state: "exited", sessionId: variant === "silent" ? null : "s2", resumedFrom: "s1", forked: false });
      lab.terms.set("r-old", { agent: "codex", state: "idle", sessionId: "s1" });
      if (variant !== "exited-only-old") lab.terms.set("r-new", { agent: "codex", state: "idle", sessionId: "s2" });
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      const cur = lab.m.a.store.remoteSeats(room.id).find((x) => x.seat.member === seat.member)!.seat.remote;
      expect(cur.terminal).toBe(variant === "silent" ? "r-old" : variant === "exited-only-old" ? "mid" : "r-new");
      lab.m.hostA.close();
    }

    // (b) Unpinned `resumedFrom` follow blocks handoff AND RPC until Host A approves first real sessionId:
    //     if first real ID belongs to a departed member ("s2") — arriving during reconcile, after reconcile, before
    //     second reconcile (direct pump/RPC), or after restart — delivery & RPC stay blocked; unowned ("s3") succeeds!
    for (const when of ["during", "after", "before-second-reconcile", "after-restart", "unowned"] as const) {
      const lab = makeFollowLab();
      const nodeId = lab.m.pair.peerBOnA.id;
      const w = { agent: "codex", name: "worker", cwd: "/p", model: null, profile: null };
      const room = lab.m.a.store.create({ name: `pin8317-b-${when}` });
      lab.terms.set("old", { agent: "codex", state: "idle", sessionId: "s1" });
      const seat = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "old", was: w });
      const key = lab.peer.listBindings("old")[0]!.key;
      lab.terms.set("prev", { agent: "codex", state: "idle", sessionId: "s2" });
      const dep = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "prev", was: { ...w, name: "other" } });
      await lab.m.hostA.unseatRemote(room.id, dep.handle);
      lab.terms.delete("prev");
      lab.terms.delete("old");
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      lab.m.a.store.post(room.id, { from: "you", text: `@${seat.handle} check-8317` });
      const actual: PeerTerminalInfo = { agent: "codex", state: "idle", sessionId: when === "unowned" ? "s3" : "s2", resumedFrom: "s1", forked: false };
      lab.terms.set("new", { ...actual, sessionId: null });
      const origB = lab.m.transportB.json;
      lab.m.transportB.json = async (...args) => {
        const res = await origB(...args);
        if (args[2].endsWith("/reconcile") && when === "during") lab.terms.set("new", actual);
        return res;
      };
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      if (when === "after-restart") lab.restartPeer();
      lab.terms.set("new", actual);
      if (when !== "before-second-reconcile") await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      await lab.m.hostA.deliverSeatOnce(room.id, seat.member, 2);
      await lab.peer.pumpInbox(key);
      const rpc = await lab.peer.callRpc(key, "room_post", { text: "post-8317" });
      const allowed = when === "unowned";
      expect({ delivered: lab.m.b.deliveredPrompts.length, posted: rpc.ok }).toEqual({ delivered: allowed ? 1 : 0, posted: allowed });
      lab.m.hostA.close();
    }

    // 11. #8324 ①②, #8326, #8329 ①②③ regressions:
    // (a) Delayed parent ID + unapproved multi-hop chain + manifest/blob/upload/delivery-state/turn-end 409 gate + hasActiveBindings fast-poll:
    for (const mode of ["late-parent", "late-parent-restart", "conflict-chain", "early-conflict-chain", "allowed-chain", "early-allowed-chain"] as const) {
      const lab = makeFollowLab();
      const nodeId = lab.m.pair.peerBOnA.id;
      const w = { agent: "codex", name: "worker", cwd: "/p", model: null, profile: null };
      const room = lab.m.a.store.create({ name: `chain8324-${mode}` });
      const earlyParent = mode.startsWith("late-parent");
      const blocked = earlyParent || mode.includes("conflict");
      lab.terms.set("old", { agent: "codex", state: "idle", sessionId: earlyParent ? null : "s1" });
      const seat = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "old", was: w });
      const key = lab.peer.listBindings("old")[0]!.key;
      lab.terms.set("other", { agent: "codex", state: "idle", sessionId: "s2" });
      const other = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "other", was: { ...w, name: "other" } });
      await lab.m.hostA.unseatRemote(room.id, other.handle);
      lab.terms.delete("other");
      lab.terms.set("old", { agent: "codex", state: "exited", sessionId: "s1" });
      lab.terms.set("mid", { agent: "codex", state: "idle", sessionId: null, resumedFrom: "s1", forked: false });
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      const curRemote = () => lab.m.a.store.remoteSeats(room.id).find((x) => x.seat.member === seat.member)!.seat.remote;
      expect(curRemote()).toMatchObject({ terminal: "mid", leaseEpoch: 2, priorSessionId: "s1" });
      expect(curRemote().sessionId).toBeUndefined();

      // Unconfirmed seat MUST be blocked (409 session_unconfirmed) on manifest, blob, upload, delivery-state & turn-end (#8329 ②)!
      lab.m.a.store.post(room.id, { from: "you", text: "secret-before-confirm" });
      expect(lab.m.hostA.handleManifest(lab.m.pair.callerBOnA, room.id, seat.member, 2, "all").status).toBe(409);
      expect(lab.m.hostA.handleBlob(lab.m.pair.callerBOnA, room.id, seat.member, 2, "record", "log.md").status).toBe(409);
      expect(lab.m.hostA.handleUpload(lab.m.pair.callerBOnA, room.id, seat.member, 2, "up-unconf", "x.txt", Buffer.from("x")).status).toBe(409);
      expect(lab.m.hostA.handleDeliveryState(lab.m.pair.callerBOnA, { roomId: room.id, member: seat.member, leaseEpoch: 2, deliveryId: "d-1", phase: "handed" }).status).toBe(409);
      expect(lab.m.hostA.handleTurnEnd(lab.m.pair.callerBOnA, { roomId: room.id, member: seat.member, leaseEpoch: 2, opId: "te-1", opSeq: 1, deliveryIds: [] }).status).toBe(409);

      if (mode.includes("restart")) lab.restartPeer();
      const firstId = blocked ? "s2" : "s3";
      lab.terms.set("mid", { agent: "codex", state: "idle", sessionId: firstId, resumedFrom: "s1", forked: false });
      // Non-blocking #8329 ③: idle pending binding whose terminal just obtained its first ID triggers fast 5s poll!
      expect(lab.peer.hasActiveBindings()).toBe(true);
      if (mode !== "early-conflict-chain" && mode !== "early-allowed-chain") {
        await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      }
      if (mode.endsWith("chain")) {
        lab.terms.set("mid", { agent: "codex", state: "exited", sessionId: firstId, resumedFrom: "s1", forked: false });
        lab.terms.set("next", { agent: "codex", state: "idle", sessionId: "s4", resumedFrom: firstId, forked: false });
        await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      }
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      lab.m.a.store.post(room.id, { from: "you", text: `@${seat.handle} verify-8324` });
      await lab.m.hostA.deliverSeatOnce(room.id, seat.member, curRemote().leaseEpoch);
      await lab.peer.pumpInbox(key);
      const rpc = await lab.peer.callRpc(key, "room_post", { text: "post-8324" });
      expect({ posted: rpc.ok, delivered: lab.m.b.deliveredPrompts.map((p) => p.terminal) }).toEqual({
        posted: !blocked,
        delivered: blocked ? [] : [mode.endsWith("chain") ? "next" : "mid"],
      });
      if (!blocked) {
        expect(lab.m.hostA.handleManifest(lab.m.pair.callerBOnA, room.id, seat.member, curRemote().leaseEpoch, "all").status).toBe(200);
        expect(lab.m.hostA.handleBlob(lab.m.pair.callerBOnA, room.id, seat.member, curRemote().leaseEpoch, "record", "log.md").status).toBe(200);
        expect(lab.m.hostA.handleUpload(lab.m.pair.callerBOnA, room.id, seat.member, curRemote().leaseEpoch, "up-ok", "x.txt", Buffer.from("x")).status).toBe(200);
      } else {
        expect(lab.m.hostA.handleManifest(lab.m.pair.callerBOnA, room.id, seat.member, curRemote().leaseEpoch, "all").status).toBe(409);
      }
      lab.m.hostA.close();
    }

    // (b) Old-peer fallback (#8326 & #8329 ①):
    //   - Waits until `resumedFrom` candidate exposes its real `agentSessionId` (unowned `s3` recovers cleanly; departed `s2` refused);
    //   - Exited unconfirmed terminal that acquired `s2` prefers `s2` over `priorSessionId` (`s1`) in `sidOf`!
    for (const mode of ["late-unowned", "late-conflict", "prefer-exited-id"] as const) {
      let nowMs = 1_000;
      const lab = makeFollowLab({ now: () => nowMs });
      const nodeId = lab.m.pair.peerBOnA.id;
      const w = { agent: "codex", name: "worker", cwd: "/p", model: null, profile: null };
      const room = lab.m.a.store.create({ name: `old8326-${mode}` });
      lab.terms.set("old", { agent: "codex", state: "idle", sessionId: "s1" });
      const seat = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "old", was: w, sessionId: "s1" });
      lab.terms.set("other", { agent: "codex", state: "idle", sessionId: "s2" });
      const other = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "other", was: { ...w, name: "other" }, sessionId: "s2" });
      await lab.m.hostA.unseatRemote(room.id, other.handle);
      lab.terms.delete("other");

      const prevAJson = lab.m.transportA.json;
      lab.m.transportA.json = async (p, method, path, body, timeoutMs) => {
        if (method === "GET" && path === "/terminals") {
          return {
            status: 200,
            body: {
              terminals: [...lab.terms.entries()].map(([id, t]) => ({
                id, harness: t.agent ?? "codex", status: t.state, agentSessionId: t.sessionId,
                resumedFrom: t.resumedFrom ?? null, forked: Boolean(t.forked), name: id, cwd: "/p",
              })),
            },
          };
        }
        return prevAJson(p, method, path, body, timeoutMs);
      };

      if (mode === "prefer-exited-id") {
        // Put seat on unconfirmed `mid` (priorSessionId="s1"), then `mid` acquires unowned `s3` and exits while both
        // `restart-old` ("s1") and `restart-new` ("s3") are live -> MUST pick `restart-new` ("s3"), NOT `restart-old`!
        lab.m.a.store.rebindRemote(room.id, seat.handle, { terminal: "mid", was: w, sessionId: null, priorSessionId: "s1" });
        lab.terms.set("mid", { agent: "codex", state: "exited", sessionId: "s3", resumedFrom: "s1", forked: false });
        lab.terms.set("restart-old", { agent: "codex", state: "idle", sessionId: "s1" });
        lab.terms.set("restart-new", { agent: "codex", state: "idle", sessionId: "s3" });
        lab.m.hostA.noteRemoteState(lab.m.pair.peerBOnA, seat.member, 2, "exited");
        await lab.m.hostA.followRemoteSeatsForPeer(lab.m.pair.peerBOnA);
        const after = lab.m.a.store.remoteSeats(room.id).find((x) => x.seat.member === seat.member)!.seat.remote;
        expect(after).toMatchObject({ terminal: "restart-new", sessionId: "s3" });
      } else {
        lab.terms.set("old", { agent: "codex", state: "exited", sessionId: "s1" });
        lab.terms.set("mid", { agent: "codex", state: "idle", sessionId: null, resumedFrom: "s1", forked: false });
        // Tick 1 (old peer without followCapable): `mid` has sessionId=null -> waits without locking seat!
        lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
          hbSeq: 10,
          states: [{ roomId: room.id, member: seat.member, leaseEpoch: 1, state: "exited" }],
        });
        await new Promise<void>((r) => setImmediate(r));
        expect(lab.m.a.store.remoteSeats(room.id).find((x) => x.seat.member === seat.member)!.seat.remote.terminal).toBe("old");

        // Tick 2: `mid` gets its real ID (`s3` unowned vs `s2` departed)
        nowMs += 30_000;
        lab.terms.set("mid", { agent: "codex", state: "idle", sessionId: mode === "late-unowned" ? "s3" : "s2", resumedFrom: "s1", forked: false });
        lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
          hbSeq: 11,
          states: [{ roomId: room.id, member: seat.member, leaseEpoch: 1, state: "exited" }],
        });
        await new Promise<void>((r) => setImmediate(r));
        const after = lab.m.a.store.remoteSeats(room.id).find((x) => x.seat.member === seat.member)!.seat.remote;
        if (mode === "late-unowned") {
          expect(after).toMatchObject({ terminal: "mid", leaseEpoch: 2, sessionId: "s3" });
          expect(after.priorSessionId).toBeUndefined();
        } else {
          expect(after).toMatchObject({ terminal: "old", leaseEpoch: 1, sessionId: "s1" });
        }
      }
      lab.m.hostA.close();
    }

    // 12. #8333 & #8335 regressions:
    // (a) Old-peer mid-bind session swap (between / during-bind / lost-bind / unowned-swap) & Host-restart persistence:
    //     old peer ignores `expectedSessionId` and omits `sessionId` from `/bind` reply; Host A MUST persist
    //     `pendingSessionId`, block delivery & all 7 routes until peer proves new epoch active AND a fresh post-bind
    //     `GET /terminals` confirms exact `agentSessionId === pendingSessionId`, while stable & lost-bind-stable recover!
    for (const mode of ["stable", "between", "during-bind", "lost-bind", "lost-bind-stable", "unowned-swap", "host-restart-lost-bind"] as const) {
      let nowMs = 1_000;
      const lab = makeFollowLab({ now: () => nowMs });
      const nodeId = lab.m.pair.peerBOnA.id;
      const w = { agent: "codex", name: "worker", cwd: "/p", model: null, profile: null };
      const room = lab.m.a.store.create({ name: `bind8333-${mode}` });
      lab.terms.set("old", { agent: "codex", state: "idle", sessionId: "s1" });
      const seat = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "old", was: w, sessionId: "s1" });
      lab.terms.set("other", { agent: "codex", state: "idle", sessionId: "s2" });
      const other = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "other", was: { ...w, name: "other" }, sessionId: "s2" });
      await lab.m.hostA.unseatRemote(room.id, other.handle);
      lab.terms.delete("other");
      lab.terms.set("old", { agent: "codex", state: "exited", sessionId: "s1" });
      lab.terms.set("mid", { agent: "codex", state: "idle", sessionId: "s3", resumedFrom: "s1", forked: false });

      let swapped = false;
      let earlyRpcStatus = 0;
      const origA = lab.m.transportA.json;
      lab.m.transportA.json = async (p, method, path, body, timeoutMs) => {
        if (method === "GET" && path === "/terminals") {
          return {
            status: 200,
            body: {
              terminals: [...lab.terms.entries()].map(([id, t]) => ({
                id, harness: t.agent ?? "codex", status: t.state, agentSessionId: t.sessionId,
                resumedFrom: t.resumedFrom ?? null, forked: Boolean(t.forked), name: id, cwd: "/p",
              })),
            },
          };
        }
        if (path === "/rooms/federation/bind") {
          const payload = { ...((body ?? {}) as Record<string, unknown>) };
          if (payload.terminal === "mid" && !swapped) {
            swapped = true;
            // Simulate old peer: ignores `expectedSessionId` and `priorSessionId`, omits `sessionId` in reply!
            delete payload.expectedSessionId;
            delete payload.priorSessionId;
            if (mode === "between" || mode === "during-bind" || mode === "lost-bind" || mode === "host-restart-lost-bind") {
              lab.terms.set("mid", { agent: "codex", state: "idle", sessionId: "s2", resumedFrom: "s1", forked: false });
            } else if (mode === "unowned-swap") {
              lab.terms.set("mid", { agent: "codex", state: "idle", sessionId: "s4", resumedFrom: "s1", forked: false });
            }
            const res = await origA(p, method, path, payload, timeoutMs);
            if (mode === "during-bind") {
              earlyRpcStatus = lab.m.hostA.handleRpc(lab.m.pair.callerBOnA, {
                roomId: room.id, member: seat.member, leaseEpoch: 2, opId: "early-op", opSeq: 1, tool: "room_post", args: { text: "early" },
              }).status;
            }
            if (mode === "lost-bind" || mode === "lost-bind-stable" || mode === "host-restart-lost-bind") {
              throw new Error("dropped_bind_reply");
            }
            const stripped = { ...res.body };
            delete stripped.sessionId;
            return { ...res, body: stripped };
          }
        }
        return origA(p, method, path, body, timeoutMs);
      };

      // Tick 1: old peer reports `old` exited (no followCapable)
      lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
        hbSeq: 10,
        states: [{ roomId: room.id, member: seat.member, leaseEpoch: 1, state: "exited" }],
      });
      await new Promise<void>((r) => setImmediate(r));

      if (mode === "during-bind") expect(earlyRpcStatus).toBe(409);

      // Verify persisted `pendingSessionId` survives RoomStore reload (Host restart) on lost-bind!
      if (mode === "host-restart-lost-bind") {
        const reloaded = new RoomStore(lab.m.a.home).get(room.id).seats.find((s) => s.member === seat.member)!;
        expect(reloaded.remote?.pendingSessionId).toBe("s3");
        expect(reloaded.remote?.sessionId).toBeUndefined();
      }

      // Tick 2: old peer reports epoch 2 active (no followCapable, no sessionId) -> Host verifies via fresh GET /terminals
      nowMs += 30_000;
      lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
        hbSeq: 11,
        states: [{ roomId: room.id, member: seat.member, leaseEpoch: 2, state: "idle" }],
      });
      await new Promise<void>((r) => setImmediate(r));

      const cur = lab.m.a.store.remoteSeats(room.id).find((x) => x.seat.member === seat.member)!.seat;
      const shouldAllow = mode === "stable" || mode === "lost-bind-stable";
      lab.m.a.store.post(room.id, { from: "you", text: `@${seat.handle} verify-8333` });
      await lab.m.hostA.deliverSeatOnce(room.id, seat.member, cur.remote.leaseEpoch);
      const rpcRes = lab.m.hostA.handleRpc(lab.m.pair.callerBOnA, {
        roomId: room.id, member: seat.member, leaseEpoch: cur.remote.leaseEpoch, opId: "rpc-8333", opSeq: 2, tool: "room_post", args: { text: "post" },
      });
      expect(rpcRes.status).toBe(shouldAllow ? 200 : 409);
      if (shouldAllow) {
        expect(cur.remote).toMatchObject({ terminal: "mid", leaseEpoch: 2, sessionId: "s3" });
        expect(cur.remote.pendingSessionId).toBeUndefined();
      } else {
        expect(cur.remote.sessionId).toBeUndefined();
        expect(cur.remote.pendingSessionId).toBe("s3");
      }
      lab.m.hostA.close();
    }

    // (b) #8335: `onSessionReidentified` freezes ALL pending-approval bindings (both `priorSessionId`-only and observed `sessionId`),
    //     while still updating confirmed bindings!
    {
      const lab = makeFollowLab();
      const nodeId = lab.m.pair.peerBOnA.id;
      const w = { agent: "codex", name: "worker", cwd: "/p", model: null, profile: null };
      const room = lab.m.a.store.create({ name: "reid8335" });
      lab.terms.set("old", { agent: "codex", state: "idle", sessionId: "s1" });
      await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "old", was: w });
      lab.terms.delete("old");
      lab.terms.set("new", { agent: "codex", state: "idle", sessionId: null, resumedFrom: "s1", forked: false });
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      expect(lab.peer.listBindings("new")[0]).toMatchObject({ priorSessionId: "s1", sessionPendingHostApproval: true });
      lab.peer.onSessionReidentified("codex", "s1", "s-rewritten");
      lab.restartPeer();
      expect(lab.peer.listBindings("new")[0]).toMatchObject({ priorSessionId: "s1", sessionPendingHostApproval: true });
      lab.m.hostA.close();
    }

    // 13. #8344 regressions: pendingSessionId MUST be the sole follow source while unconfirmed (both old-peer
    //     `followRemoteSeatsForPeer` and new-peer `handleReconcile` `fromSessionId`): a mismatched exited `mid`
    //     (`s4` when `pendingSessionId === "s3"`) MUST NEVER hop to `next` running `s4` or resuming `s4 -> s5`,
    //     whereas a matching `s3` exit still recovers cleanly!
    for (const mode of ["old-wrong-exit", "old-wrong-resume", "old-correct-exit", "new-peer-from-mismatch", "new-peer-from-match"] as const) {
      let nowMs = 1_000;
      const lab = makeFollowLab({ now: () => nowMs });
      const nodeId = lab.m.pair.peerBOnA.id;
      const w = { agent: "codex", name: "worker", cwd: "/p", model: null, profile: null };
      const room = lab.m.a.store.create({ name: `exit8344-${mode}` });
      lab.terms.set("old", { agent: "codex", state: "idle", sessionId: "s1" });
      const seat = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "old", was: w, sessionId: "s1" });
      // Put seat directly into persisted `pendingSessionId: "s3"` on `mid` (epoch 2), simulating unverified old-peer rebind
      lab.m.a.store.rebindRemote(room.id, seat.handle, { terminal: "mid", was: w, sessionId: null, priorSessionId: null, pendingSessionId: "s3" });
      lab.m.hostA.noteRemoteState(lab.m.pair.peerBOnA, seat.member, 2, "exited");
      if (mode.startsWith("new-peer-")) {
        const fromSid = mode === "new-peer-from-match" ? "s3" : "s4";
        lab.m.hostA.handleReconcile(lab.m.pair.callerBOnA, {
          hbSeq: 20,
          followCapable: true,
          states: [{
            roomId: room.id, member: seat.member, leaseEpoch: 2, state: "exited",
            follow: { terminal: "next", agent: "codex", fromSessionId: fromSid, sessionId: "s5", state: "idle" },
          }],
        });
        const after = lab.m.a.store.remoteSeats(room.id).find((x) => x.seat.member === seat.member)!.seat.remote;
        if (mode === "new-peer-from-match") {
          expect(after).toMatchObject({ terminal: "next", leaseEpoch: 3, sessionId: "s5" });
          expect(after.pendingSessionId).toBeUndefined();
        } else {
          expect(after).toMatchObject({ terminal: "mid", leaseEpoch: 2, pendingSessionId: "s3" });
          expect(after.sessionId).toBeUndefined();
        }
      } else {
        const wrong = mode !== "old-correct-exit";
        lab.terms.set("mid", { agent: "codex", state: "exited", sessionId: wrong ? "s4" : "s3", resumedFrom: "s1", forked: false });
        lab.terms.set("next", mode === "old-wrong-resume"
          ? { agent: "codex", state: "idle", sessionId: "s5", resumedFrom: "s4", forked: false }
          : { agent: "codex", state: "idle", sessionId: wrong ? "s4" : "s3" });
        const origA = lab.m.transportA.json;
        lab.m.transportA.json = async (p, method, path, body, timeoutMs) => {
          if (method === "GET" && path === "/terminals") {
            return {
              status: 200,
              body: {
                terminals: [...lab.terms.entries()].map(([id, t]) => ({
                  id, harness: t.agent ?? "codex", status: t.state, agentSessionId: t.sessionId,
                  resumedFrom: t.resumedFrom ?? null, forked: Boolean(t.forked), name: id, cwd: "/p",
                })),
              },
            };
          }
          if (path === "/rooms/federation/bind") {
            const res = await origA(p, method, path, body, timeoutMs);
            const stripped = { ...res.body };
            delete stripped.sessionId;
            return { ...res, body: stripped };
          }
          return origA(p, method, path, body, timeoutMs);
        };
        await lab.m.hostA.followRemoteSeatsForPeer(lab.m.pair.peerBOnA);
        const after = lab.m.a.store.remoteSeats(room.id).find((x) => x.seat.member === seat.member)!.seat.remote;
        if (wrong) {
          expect(after).toMatchObject({ terminal: "mid", leaseEpoch: 2, pendingSessionId: "s3" });
          expect(after.sessionId).toBeUndefined();
        } else {
          expect(after).toMatchObject({ terminal: "next", leaseEpoch: 3, sessionId: "s3" });
          expect(after.pendingSessionId).toBeUndefined();
        }
      }
      lab.m.hostA.close();
    }

    // 14. #8351 regression: Peer upgraded in-place while Host holds `pendingSessionId: "s3"` and Peer's on-disk
    //     binding has mismatched `sessionId: "s4"` MUST absorb Host's `pendingSessionId` and recover cleanly once
    //     `mid` exits/disappears and legitimate `next` (`s3` or `resumedFrom: "s3" -> "s5"`) appears, while still
    //     refusing mismatched `next` (`s4`)!
    for (const mode of ["recover-exact", "recover-resumed", "recover-removed", "reject-mismatched"] as const) {
      const lab = makeFollowLab();
      const nodeId = lab.m.pair.peerBOnA.id;
      const w = { agent: "codex", name: "worker", cwd: "/p", model: null, profile: null };
      const room = lab.m.a.store.create({ name: `upgrade8351-${mode}` });
      lab.terms.set("mid", { agent: "codex", state: "idle", sessionId: "s4" });
      const seat = await lab.m.hostA.seatRemoteMember(room.id, { nodeId, terminal: "mid", was: w });
      const key = lab.peer.listBindings("mid")[0]!.key;
      // Simulate Host holding `pendingSessionId: "s3"` at epoch 2 while Peer persisted `sessionId: "s4"` at epoch 2
      lab.m.a.store.rebindRemote(room.id, seat.handle, { terminal: "mid", was: w, sessionId: null, priorSessionId: null, pendingSessionId: "s3" });
      const bFile = join(lab.m.b.home, "rooms", FEDERATION_STATE_DIR, "bindings.json");
      const rawB = JSON.parse(readFileSync(bFile, "utf8")) as Record<string, unknown>[];
      for (const b of rawB) { b.leaseEpoch = 2; b.sessionId = "s4"; }
      writeFileSync(bFile, JSON.stringify(rawB));
      lab.restartPeer();

      if (mode === "recover-removed") lab.terms.delete("mid");
      else lab.terms.set("mid", { agent: "codex", state: "exited", sessionId: "s4" });
      lab.terms.set("next", mode === "recover-resumed"
        ? { agent: "codex", state: "idle", sessionId: "s5", resumedFrom: "s3", forked: false }
        : { agent: "codex", state: "idle", sessionId: mode === "reject-mismatched" ? "s4" : "s3" });

      // Tick 1 learns `pendingSessionId: "s3"` from Host; Tick 2 follows legitimate `next` (or refuses `s4`)!
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      await lab.peer.reconcileWithHost(lab.m.pair.peerAOnB);
      const cur = lab.m.a.store.remoteSeats(room.id).find((x) => x.seat.member === seat.member)!.seat.remote;
      lab.m.a.store.post(room.id, { from: "you", text: `@${seat.handle} verify-8351` });
      await lab.m.hostA.deliverSeatOnce(room.id, seat.member, cur.leaseEpoch);
      await lab.peer.pumpInbox(key);
      const rpc = await lab.peer.callRpc(key, "room_post", { text: "post-8351" });
      if (mode === "reject-mismatched") {
        expect(cur).toMatchObject({ terminal: "mid", leaseEpoch: 2, pendingSessionId: "s3" });
        expect({ delivered: lab.m.b.deliveredPrompts.length, posted: rpc.ok }).toEqual({ delivered: 0, posted: false });
      } else {
        expect(cur).toMatchObject({ terminal: "next", leaseEpoch: 3, sessionId: mode === "recover-resumed" ? "s5" : "s3" });
        expect(cur.pendingSessionId).toBeUndefined();
        expect({ delivered: lab.m.b.deliveredPrompts.map((p) => p.terminal), posted: rpc.ok }).toEqual({ delivered: ["next"], posted: true });
      }
      lab.m.hostA.close();
    }
  });
});

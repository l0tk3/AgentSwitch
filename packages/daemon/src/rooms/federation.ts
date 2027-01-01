/** Cross-node Chat Room federation (#6064): host-owned single source of truth (`FederationHost`) + remote seat
 *  bridge, durable inbox, shared per-terminal arbiter, and per-host/per-room on-demand mirror (`FederationPeer`).
 *
 *  Design invariants verified against weak-network chaos (`check-6064.md`):
 *  - Strict peer authentication via reverse-pairing `NodeBook.byInbound(caller.deviceId)` + full 64-char TLS cert
 *    fingerprint (`NodeBook.byFingerprint` / `getById`); mutable node names are never used for identity.
 *  - Every remote seat carries `(roomId, member, leaseEpoch)` with `seat.terminal === undefined` on the host; kick /
 *    re-add / rebind bumps `leaseEpoch` and rejects late stale RPCs/acks with `410 Gone`.
 *  - Two-phase delivery: host freezes immutable batches (`federation_deliveries`) before dialing, never merges new
 *    seqs into an unsettled batch, and marks `receipts = "delivered"` ONLY after peer durably persists `inbox` and
 *    returns a validated `200 { ok: true, deliveryId }`. Batch phase transitions are strictly monotonic
 *    (`sending < peer_accepted < handed/uncertain < settled`), immune to out-of-order responses.
 *  - Crash window on peer: transitions `accepted -> handing` on disk BEFORE writing to a non-idempotent terminal;
 *    restarting with an entry stuck in `handing` marks it `uncertain` (never blindly re-types) and reports to host.
 *  - All remote tool RPCs execute synchronously inside a single `store.txRoom` transaction with `federation_ops`
 *    dedupe + payload-hash conflict check (`409`) + monotonic `op_floor` (`409 op_expired`) + delete/clear redaction.
 *  - Remote file/record mirrors live under `<home>/remote-rooms/<hostNodeId>/<roomId>/{_room,files}/`, reference-
 *    counted across seats on the same peer, synced incrementally by SHA-256 with atomic temp+rename, revision guards,
 *    and truncation safety (`complete: false` never deletes local cached files).
 */

import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { chmodSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import type { IncomingMessage } from "node:http";
import { basename, join, relative, sep } from "node:path";
import { fromNode, type RemoteCaller } from "../core/caller.js";
import { FEDERATION_STATE_DIR, isRoomAttachmentDenied, type ProtectedPaths } from "../core/protected.js";
import type { FederationDeliveryPhase, FederationDeliveryRow } from "./db.js";
import type { RoomDelivery } from "./delivery.js";
import type { KitAnswer, RoomKit } from "./kit.js";
import type { SeatCard, SeatLive } from "./state.js";
import { MAX_FILES, MAX_PUT, RECORD_DIR, RoomError, type Room, type RoomStore, type Seat, type SeatRemote, type SeatWas } from "./store.js";

/** Narrow structural view of a paired peer (`nodes/book.ts` `Peer`), keeping `rooms/` a clean leaf layer (`tests/layers.test.ts`). */
export type FederationPeerInfo = {
  readonly id: string;
  readonly name: string;
  readonly port: number;
  readonly fingerprint: string;
  readonly lan: readonly string[];
  readonly tailnet: readonly string[];
  readonly last: string | null;
  readonly token: string;
  readonly inbound: string | null;
};

/** Narrow structural view of `nodes/book.ts` `NodeBook`. */
export type FederationPeerBook = {
  getById(id: string): FederationPeerInfo | undefined;
  byFingerprint(fingerprint: string): FederationPeerInfo | undefined;
  byInbound(deviceId: string): FederationPeerInfo | undefined;
};

/** Narrow structural view of `nodes/dial.ts` `Dialer`. */
export type FederationDialer = {
  reach(node: { readonly fingerprint: string; readonly port: number; readonly last: string | null; readonly lan: readonly string[]; readonly tailnet: readonly string[] }, fresh?: boolean): Promise<string | null>;
  json(target: { readonly host: string; readonly port: number; readonly fingerprint: string }, method: string, path: string, opts?: { readonly token?: string; readonly json?: unknown; readonly timeoutMs?: number }): Promise<{ readonly status: number; readonly body: Record<string, unknown> }>;
  send(target: { readonly host: string; readonly port: number; readonly fingerprint: string }, sent: { readonly method: string; readonly path: string; readonly headers?: Record<string, string>; readonly body?: Buffer; readonly headTimeoutMs?: number }): Promise<IncomingMessage>;
};

type Peer = FederationPeerInfo;
type NodeBook = FederationPeerBook;
type Dialer = FederationDialer;

export class FederationError extends Error {
  constructor(readonly status: number, message: string) { super(message); }
}

function errorStatus(err: unknown): number {
  if (err instanceof FederationError) return err.status;
  if (err instanceof RoomError) return err.status;
  return 500;
}

const SAFE_ID = /^[a-zA-Z0-9_-]{1,64}$/;
const SAFE_TERMINAL_ID = /^[a-zA-Z0-9._:-]{1,100}$/;
const BACKOFF_BASE_MS = 1_000;
const BACKOFF_MAX_MS = 15_000;
const LEASE_VERIFY_MS = 15_000;
const HOST_FOLLOW_COOLDOWN_MS = 15_000;
const AUTO_SYNC_MAX_BYTES = 5 * 1024 * 1024;
/** Live presence TTL (> 30s production reconcile cadence so healthy idle seats stay online between ticks; #6099). */
const REMOTE_STATE_TTL_MS = 45_000;
const VALID_SEAT_STATES: ReadonlySet<SeatLive["state"]> = new Set([
  "busy", "waiting", "idle", "exited", "reconnecting", "limited", "signed_out", "blocked", "error", "offline",
]);
const LIVE_FOLLOW_STATES: ReadonlySet<SeatLive["state"]> = new Set([
  "busy", "waiting", "idle", "reconnecting", "limited", "blocked", "error",
]);

const PHASE_RANK: Readonly<Record<FederationDeliveryPhase, number>> = {
  sending: 0,
  peer_accepted: 1,
  handed: 2,
  uncertain: 2,
  settled: 3,
  cancelled: 4,
};

/** Canonical JSON (sorted object keys) for deterministic SHA-256 payload hashing across retries. */
export function canonicalJson(value: unknown): string {
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(",")}]`;
  const obj = value as Record<string, unknown>;
  const keys = Object.keys(obj).sort();
  return `{${keys.filter((k) => obj[k] !== undefined).map((k) => `${JSON.stringify(k)}:${canonicalJson(obj[k])}`).join(",")}}`;
}

export function sha256Hex(data: string | Buffer): string {
  return createHash("sha256").update(data).digest("hex");
}

function safeEqual(a: string, b: string): boolean {
  const x = Buffer.from(a), y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x, y);
}

function atomicWriteJson(file: string, value: unknown): void {
  mkdirSync(join(file, ".."), { recursive: true, mode: 0o700 });
  const tmp = `${file}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(tmp, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600 });
  renameSync(tmp, file);
}

function readJsonOr<T>(file: string, fallback: T): T {
  if (!existsSync(file)) return fallback;
  try { return JSON.parse(readFileSync(file, "utf8")) as T; } catch { return fallback; }
}

/** Transport abstraction over `Dialer` so unit & chaos tests can inject drops, reorders, and partitions cleanly. */
export type PeerTransport = {
  json(peer: Peer, method: string, path: string, body?: unknown, timeoutMs?: number): Promise<{ readonly status: number; readonly body: Record<string, unknown> }>;
  bytes(peer: Peer, method: string, path: string, opts?: { readonly body?: Buffer; readonly headers?: Record<string, string>; readonly timeoutMs?: number }): Promise<{ readonly status: number; readonly body: Buffer; readonly headers: Record<string, string> }>;
};

export function dialerTransport(dialer: Dialer): PeerTransport {
  const reach = async (peer: Peer): Promise<{ host: string; port: number; fingerprint: string }> => {
    const host = await dialer.reach({ fingerprint: peer.fingerprint, port: peer.port, last: peer.last, lan: peer.lan, tailnet: peer.tailnet });
    if (!host) throw new Error(`peer ${peer.id} unreachable`);
    return { host, port: peer.port, fingerprint: peer.fingerprint };
  };
  return {
    async json(peer, method, path, body, timeoutMs = 10_000) {
      const target = await reach(peer);
      return dialer.json(target, method, path, { ...(body === undefined ? {} : { json: body }), token: peer.token, timeoutMs });
    },
    async bytes(peer, method, path, opts = {}) {
      const target = await reach(peer);
      const res = await dialer.send(target, {
        method,
        path,
        headers: { authorization: `Bearer ${peer.token}`, ...(opts.headers ?? {}) },
        ...(opts.body ? { body: opts.body } : {}),
        headTimeoutMs: opts.timeoutMs ?? 20_000,
      });
      const chunks: Buffer[] = [];
      let total = 0;
      await new Promise<void>((resolve, reject) => {
        res.on("data", (chunk: Buffer) => {
          total += chunk.length;
          if (total > MAX_PUT + 65_536) { res.destroy(new Error("response too large")); return; }
          chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
        });
        res.once("end", resolve);
        res.once("error", reject);
      });
      const headers: Record<string, string> = {};
      for (const [k, v] of Object.entries(res.headers)) {
        if (typeof v === "string") headers[k.toLowerCase()] = v;
        else if (Array.isArray(v) && typeof v[0] === "string") headers[k.toLowerCase()] = v[0];
      }
      return { status: res.statusCode ?? 0, body: Buffer.concat(chunks), headers };
    },
  };
}

/** Resolves the authenticated paired peer from an inbound remote caller. Never trusts caller-supplied IDs.
 *  Uses `fromNode(caller)` so nodes paired before `devices.role` existed (`role === undefined`, `platform` in
 *  `macos`/`linux`/`win32`) remain valid while phones (`role === "phone"` or phone platforms) are rejected (#6190). */
export function resolveCallerPeer(caller: RemoteCaller | null, book: NodeBook): Peer | null {
  if (!caller || !fromNode(caller)) return null;
  return book.byInbound(caller.deviceId) ?? null;
}

export type ManifestEntry = {
  readonly relPath: string;
  readonly kind: "record" | "file" | "attachment";
  readonly size: number;
  readonly sha256: string;
};

export type ManifestResponse = {
  readonly ok: true;
  readonly revision: number;
  readonly clearedSeq: number;
  readonly complete: boolean;
  readonly entries: readonly ManifestEntry[];
};

export type RemoteSeatAsk = {
  readonly title: string;
  readonly options: readonly string[];
  readonly selected: number;
  readonly trust: boolean;
};

export type RemoteSeatFailed = {
  readonly at: number;
  readonly line: string;
  readonly session: string | null;
};

export type RemoteSeatRetrying = {
  readonly text: string;
  readonly retryAt: number | null;
  readonly attempt: string | null;
};

export type RemoteSeatLiveDetail = {
  readonly state: SeatLive["state"];
  readonly elsewhere?: boolean;
  readonly compacting?: boolean;
  readonly failed?: RemoteSeatFailed | null;
  readonly retrying?: RemoteSeatRetrying | null;
  readonly asks?: RemoteSeatAsk | null;
  readonly sayBlocked?: string | null;
  readonly card?: SeatCard | null;
};

/** Peer-reported follow candidate sent inside `POST /rooms/federation/reconcile` when a bound terminal has ended and
 *  the same agent session resumed in another live terminal on the same peer (#8300). */
export type RemoteSeatFollowReport = RemoteSeatLiveDetail & {
  readonly terminal: string;
  readonly agent?: string;
  readonly sessionId?: string;
  readonly fromSessionId?: string;
};

type ParsedReportedSeat = RemoteSeatLiveDetail & {
  readonly sessionId?: string;
  readonly follow?: RemoteSeatFollowReport;
};

export type RemoteSeatLiveCacheEntry = RemoteSeatLiveDetail & {
  readonly updatedAt: number;
  readonly uncertainDeliveryId?: string;
  readonly hbSeq?: number;
};

function parseRemoteAsk(v: unknown): RemoteSeatAsk | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  if (typeof o.title !== "string" || !Array.isArray(o.options)) return null;
  const options = o.options.filter((x): x is string => typeof x === "string").slice(0, 60).map((x) => x.slice(0, 300));
  const selected = typeof o.selected === "number" && Number.isInteger(o.selected) && o.selected >= 0 ? o.selected : 0;
  return { title: o.title.slice(0, 300), options, selected, trust: o.trust === true };
}

function parseRemoteFailed(v: unknown): RemoteSeatFailed | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  if (typeof o.at !== "number" || !Number.isFinite(o.at) || typeof o.line !== "string") return null;
  return { at: o.at, line: o.line.slice(0, 300), session: typeof o.session === "string" ? o.session.slice(0, 200) : null };
}

function parseRemoteRetrying(v: unknown): RemoteSeatRetrying | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  if (typeof o.text !== "string") return null;
  return {
    text: o.text.slice(0, 300),
    retryAt: typeof o.retryAt === "number" && Number.isFinite(o.retryAt) ? o.retryAt : null,
    attempt: typeof o.attempt === "string" ? o.attempt.slice(0, 60) : null,
  };
}

function parseRemoteCard(v: unknown, nodeName: string): SeatCard | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  if (typeof o.agent !== "string" || typeof o.name !== "string" || typeof o.cwd !== "string") return null;
  return {
    agent: o.agent.slice(0, 40),
    name: o.name.slice(0, 200),
    cwd: o.cwd.slice(0, 4096),
    model: typeof o.model === "string" ? o.model.slice(0, 200) : null,
    profile: typeof o.profile === "string" ? o.profile.slice(0, 120) : null,
    ...(typeof o.color === "string" ? { color: o.color.slice(0, 40) } : {}),
    mode: typeof o.mode === "string" ? o.mode.slice(0, 60) : null,
    node: nodeName,
    ...(typeof o.effort === "string" ? { effort: o.effort.slice(0, 40) } : o.effort === null ? { effort: null } : {}),
    ...(typeof o.profileId === "string" ? { profileId: o.profileId.slice(0, 64) } : o.profileId === null ? { profileId: null } : {}),
    ...(o.sets === true ? { sets: true } : {}),
  };
}

function parseRemoteFollow(v: unknown, nodeName: string): RemoteSeatFollowReport | undefined {
  if (!v || typeof v !== "object") return undefined;
  const o = v as Record<string, unknown>;
  const terminal = typeof o.terminal === "string" ? o.terminal : "";
  const st = typeof o.state === "string" ? o.state : "";
  if (!SAFE_TERMINAL_ID.test(terminal) || !LIVE_FOLLOW_STATES.has(st as SeatLive["state"])) return undefined;
  const card = o.card !== undefined ? parseRemoteCard(o.card, nodeName) : undefined;
  const rawAgent = typeof o.agent === "string" && o.agent ? o.agent.slice(0, 40) : undefined;
  // Security (#8313 ②): reject conflicting `follow.agent` vs `follow.card.agent` so a crafted payload cannot pass
  // harness checks with `follow.agent` and overwrite `seat.was.agent` via `card.agent`!
  if (rawAgent && card && rawAgent !== card.agent) return undefined;
  const agent = rawAgent ?? card?.agent;
  const sessionId = typeof o.sessionId === "string" && o.sessionId ? o.sessionId.slice(0, 200) : undefined;
  const fromSessionId = typeof o.fromSessionId === "string" && o.fromSessionId ? o.fromSessionId.slice(0, 200) : undefined;
  return {
    terminal,
    state: st as SeatLive["state"],
    ...(agent ? { agent } : {}),
    ...(sessionId ? { sessionId } : {}),
    ...(fromSessionId ? { fromSessionId } : {}),
    ...(typeof o.elsewhere === "boolean" ? { elsewhere: o.elsewhere } : {}),
    ...(typeof o.compacting === "boolean" ? { compacting: o.compacting } : {}),
    ...(o.failed !== undefined ? { failed: parseRemoteFailed(o.failed) } : {}),
    ...(o.retrying !== undefined ? { retrying: parseRemoteRetrying(o.retrying) } : {}),
    ...(o.asks !== undefined ? { asks: parseRemoteAsk(o.asks) } : {}),
    ...(typeof o.sayBlocked === "string" ? { sayBlocked: o.sayBlocked.slice(0, 200) } : o.sayBlocked === null ? { sayBlocked: null } : {}),
    ...(card !== undefined ? { card } : {}),
  };
}

// ============================================================================
// HOST NODE (A): owns room truth, frozen batches, atomic RPCs, manifest/blobs
// ============================================================================

export type FederationHostOptions = {
  readonly store: RoomStore;
  readonly delivery: RoomDelivery;
  readonly kit: RoomKit;
  readonly book: NodeBook;
  readonly transport: PeerTransport;
  readonly selfInfo: () => { readonly name: string; readonly fingerprint: string | null };
  readonly protected?: ProtectedPaths;
  /** External attachment scope check aligned with `api/rooms.ts` `FileScope` / `files-off` (#6064). */
  readonly allowExternalAttachment?: (filePath: string, caller: RemoteCaller) => boolean;
  readonly changed?: (roomId: string) => void;
  readonly now?: () => number;
  readonly random?: () => number;
};

type PeerBackoff = { failures: number; nextAt: number; timer: NodeJS.Timeout | null };

export class FederationHost {
  private readonly now: () => number;
  private readonly rand: () => number;
  private readonly inFlightSeat = new Set<string>();
  private readonly inFlightHostFollow = new Set<string>();
  private readonly lastHostFollowAt = new Map<string, number>();
  private readonly backoff = new Map<string, PeerBackoff>();
  private readonly liveCache = new Map<string, RemoteSeatLiveCacheEntry>();
  /** Epochs proven active on the peer (`POST /bind` 200 or `/reconcile` exact-epoch heartbeat), gating post-bind
   *  `pendingSessionId` verification for old-peer fallback follows (#8333). */
  private readonly peerObservedEpochs = new Set<string>();
  /** Highest `hbSeq` applied per peer fingerprint so out-of-order stale heartbeats never overwrite newer states (#6107). */
  private readonly lastHbSeq = new Map<string, number>();
  private closed = false;

  constructor(private readonly o: FederationHostOptions) {
    this.now = o.now ?? Date.now;
    this.rand = o.random ?? Math.random;
  }

  close(): void {
    this.closed = true;
    for (const b of this.backoff.values()) if (b.timer) clearTimeout(b.timer);
    this.backoff.clear();
    this.inFlightHostFollow.clear();
    this.lastHostFollowAt.clear();
    this.peerObservedEpochs.clear();
  }

  private seatKey(roomId: string, member: string, leaseEpoch: number): string {
    return `${roomId}:${member}:${leaseEpoch}`;
  }

  /** True when a remote seat is waiting for Host A to verify its real `sessionId` before allowing delivery, RPC, or
   *  sync/upload (`resumedFrom` follow before first ID, or old-peer fallback awaiting post-bind verification; #8317, #8333). */
  private isSeatUnconfirmed(seat: Seat & { readonly remote: SeatRemote }): boolean {
    return !seat.remote.sessionId && Boolean(seat.remote.priorSessionId || seat.remote.pendingSessionId);
  }

  private activeRemoteSeat(roomId: string, member: string, leaseEpoch: number, peer: Peer): { room: Room; seat: Seat & { readonly remote: SeatRemote } } {
    let room: Room;
    try {
      room = this.o.store.get(roomId);
    } catch (err) {
      // Dissolved/deleted room is an authoritative lease revocation (`410 Gone`) across ALL federation routes (#6135)!
      if (err instanceof RoomError && err.status === 404) throw new FederationError(410, "room_deleted");
      throw err;
    }
    const seat = room.seats.find((s) => s.member === member);
    if (!seat || seat.kind !== "session" || !seat.remote) throw new FederationError(410, "stale_seat_lease");
    if (!safeEqual(seat.remote.peerFingerprint, peer.fingerprint)) throw new FederationError(403, "wrong_peer");
    if (seat.left !== undefined || seat.remote.leaseEpoch !== leaseEpoch) throw new FederationError(410, "stale_seat_lease");
    return { room, seat: seat as Seat & { readonly remote: SeatRemote } };
  }

  /** Returns full cached live detail for a remote seat (100% synchronous for RoomView / UI; #6229). */
  remoteLive(seat: Seat & { readonly remote: SeatRemote }): RemoteSeatLiveCacheEntry {
    const key = this.seatKey("", seat.member, seat.remote.leaseEpoch);
    const entry = this.liveCache.get(key);
    if (!entry || this.now() - entry.updatedAt > REMOTE_STATE_TTL_MS) return { state: "offline", updatedAt: 0 };
    return entry;
  }

  /** Returns cached live state for a remote seat (100% synchronous for RoomView / UI). */
  remoteLiveState(seat: Seat & { readonly remote: SeatRemote }): SeatLive["state"] {
    return this.remoteLive(seat).state;
  }

  /** When a peer presents a stale `leaseEpoch` for the EXACT SAME active `(roomId, member, peerFingerprint)` whose
   *  lease was authoritatively bumped on Host A (via `Continue As` or remote session follow), attach `superseded: true`
   *  and the authoritative upgrade metadata to the `410` response so the peer rejects the old-epoch operation while
   *  upgrading its binding in-place instead of deleting it (#8309 ②). */
  private supersededUpgradeBody(roomId: string, member: string, leaseEpoch: number, peer: Peer): Record<string, unknown> | null {
    let room: Room;
    try { room = this.o.store.get(roomId); } catch { return null; }
    const seat = room.seats.find((s) =>
      s.member === member
      && s.kind === "session"
      && s.left === undefined
      && s.remote
      && safeEqual(s.remote.peerFingerprint, peer.fingerprint),
    ) as (Seat & { readonly remote: SeatRemote }) | undefined;
    if (!seat || seat.remote.leaseEpoch <= leaseEpoch) return null;
    return {
      ok: false,
      error: "stale_seat_lease",
      superseded: true,
      roomId: room.id,
      roomName: room.name,
      member: seat.member,
      handle: seat.handle,
      nextLeaseEpoch: seat.remote.leaseEpoch,
      nextTerminal: seat.remote.terminal,
      ...(seat.was?.agent ? { nextAgent: seat.was.agent } : {}),
      ...(seat.remote.sessionId ? { nextSessionId: seat.remote.sessionId } : {}),
      ...(!seat.remote.sessionId && (seat.remote.priorSessionId || seat.remote.pendingSessionId) ? { nextPriorSessionId: seat.remote.priorSessionId ?? seat.remote.pendingSessionId } : {}),
      ...(!seat.remote.sessionId && seat.remote.pendingSessionId ? { nextPendingSessionId: seat.remote.pendingSessionId } : {}),
      contentRev: room.contentRev ?? 0,
      deleteRev: room.deleteRev ?? 0,
      clearedSeq: room.cleared?.seq ?? 0,
    };
  }

  private staleOrErrorResponse(code: number, errorMsg: string, roomId: string, member: string, leaseEpoch: number, peer: Peer): { readonly status: number; readonly body: Record<string, unknown> } {
    if (code === 410) {
      const upgraded = this.supersededUpgradeBody(roomId, member, leaseEpoch, peer);
      if (upgraded) return { status: 410, body: upgraded };
    }
    return { status: code, body: { ok: false, error: errorMsg } };
  }

  /** Immediately updates cached card metadata (e.g. after remote model/effort switch) and persists `was` changes (#6229, #8311). */
  patchRemoteCard(roomId: string, seat: Seat & { readonly remote: SeatRemote }, patch: Partial<SeatCard>): void {
    try {
      const liveSeat = this.o.store.get(roomId).seats.find(
        (s) => s.member === seat.member && s.left === undefined && s.remote?.leaseEpoch === seat.remote.leaseEpoch,
      );
      if (!liveSeat) return;
    } catch { return; }
    const key = this.seatKey("", seat.member, seat.remote.leaseEpoch);
    const prev = this.liveCache.get(key);
    const baseCard: SeatCard | null = prev?.card ?? (seat.was ? { ...seat.was, mode: null, node: seat.remote.nodeName } : null);
    const nextCard: SeatCard | null = baseCard ? { ...baseCard, ...patch, node: seat.remote.nodeName } : null;
    if (prev && nextCard) {
      this.liveCache.set(key, { ...prev, card: nextCard, updatedAt: this.now() });
    }
    const wasPatch: Partial<SeatWas> = {};
    if (patch.model !== undefined) (wasPatch as { model?: string | null }).model = patch.model;
    if (patch.name !== undefined) (wasPatch as { name?: string }).name = patch.name;
    if (patch.profile !== undefined) (wasPatch as { profile?: string | null }).profile = patch.profile;
    if (patch.color !== undefined) (wasPatch as { color?: string }).color = patch.color;
    if (Object.keys(wasPatch).length > 0) {
      this.o.store.rememberRemote(roomId, seat.handle, wasPatch, undefined, { member: seat.member, leaseEpoch: seat.remote.leaseEpoch });
    }
  }

  /** Resolves an active remote seat and its mutually-paired peer for Host A room-scoped proxy routes (#6229). */
  peerForRemoteSeat(roomId: string, handle: string): { readonly room: Room; readonly seat: Seat & { readonly remote: SeatRemote }; readonly peer: Peer } {
    const room = this.o.store.get(roomId);
    const cleanHandle = handle.replace(/^@/, "").toLowerCase();
    const seat = room.seats.find((s) => s.handle === cleanHandle && s.left === undefined);
    if (!seat || seat.kind !== "session") throw new RoomError(404, `房间里没有 @${cleanHandle}`);
    if (!seat.remote) throw new RoomError(400, `@${cleanHandle} 不是远端节点成员`);
    const peer = this.o.book.byFingerprint(seat.remote.peerFingerprint);
    if (!peer || !peer.inbound) throw new RoomError(503, `节点「${seat.remote.nodeName}」当前未双向配对`);
    return { room, seat: seat as Seat & { readonly remote: SeatRemote }, peer };
  }

  /** Rebinds an active remote seat (and, when `siblings !== false`, any sibling remote seats on Host A sharing the
   *  same peer+terminal) to a new terminal after `Continue As` switches profiles on the peer or fallback remote session
   *  following detects a resumed terminal, bumping `leaseEpoch`, re-binding on Peer B, and refreshing live `card`
   *  metadata only after re-verifying exact `(member, peer, leaseEpoch)` ownership (#6229, #8300, #8311). */
  async rebindRemoteSeat(
    roomId: string,
    handle: string,
    o: { readonly terminal: string; readonly was: SeatWas; readonly cardPatch?: Partial<SeatCard>; readonly sessionId?: string | null; readonly priorSessionId?: string | null; readonly pendingSessionId?: string | null; readonly expectedSessionId?: string; readonly state?: SeatLive["state"]; readonly siblings?: boolean },
  ): Promise<Seat & { readonly remote: SeatRemote }> {
    const { seat: orig, peer } = this.peerForRemoteSeat(roomId, handle);
    const prevTerminal = orig.remote.terminal;
    type RebindTarget = { readonly roomId: string; readonly handle: string; readonly member: string; readonly leaseEpoch: number; readonly terminal: string };
    const targets: RebindTarget[] = [{
      roomId,
      handle: orig.handle,
      member: orig.member,
      leaseEpoch: orig.remote.leaseEpoch,
      terminal: orig.remote.terminal,
    }];
    if (o.siblings !== false) {
      for (const { room: other, seat: s } of this.o.store.remoteSeats()) {
        if (other.id === roomId && s.member === orig.member) continue;
        if (safeEqual(s.remote.peerFingerprint, orig.remote.peerFingerprint) && s.remote.terminal === prevTerminal) {
          targets.push({
            roomId: other.id,
            handle: s.handle,
            member: s.member,
            leaseEpoch: s.remote.leaseEpoch,
            terminal: s.remote.terminal,
          });
        }
      }
    }
    const self = this.o.selfInfo();
    const nextState: SeatLive["state"] = o.state && LIVE_FOLLOW_STATES.has(o.state) ? o.state : "idle";
    let primary: (Seat & { readonly remote: SeatRemote }) | null = null;
    for (const target of targets) {
      const isPrimary = target.roomId === roomId && target.member === orig.member;
      // Re-verify exact `(member, peerFingerprint, terminal, leaseEpoch)` BEFORE rebinding so a concurrent kick or
      // handle re-occupation while an earlier room's `/bind` was awaited never rebinds an unrelated seat (#8311 ③)!
      let currentTarget: (Seat & { readonly remote: SeatRemote }) | undefined;
      try {
        currentTarget = this.o.store.get(target.roomId).seats.find((s) =>
          s.member === target.member
          && s.left === undefined
          && s.remote
          && safeEqual(s.remote.peerFingerprint, peer.fingerprint)
          && s.remote.terminal === target.terminal
          && s.remote.leaseEpoch === target.leaseEpoch,
        ) as (Seat & { readonly remote: SeatRemote }) | undefined;
      } catch { currentTarget = undefined; }
      if (!currentTarget) {
        if (isPrimary) throw new RoomError(409, "远端席位状态已变更，请重试");
        continue;
      }
      let bound: ReturnType<RoomStore["rebindRemote"]>;
      try {
        bound = this.o.store.rebindRemote(target.roomId, currentTarget.handle, {
          terminal: o.terminal,
          was: o.was,
          ...(o.sessionId !== undefined ? { sessionId: o.sessionId } : {}),
          ...(o.priorSessionId !== undefined ? { priorSessionId: o.priorSessionId } : {}),
          ...(o.pendingSessionId !== undefined ? { pendingSessionId: o.pendingSessionId } : {}),
        });
      } catch (err) {
        if (isPrimary) throw err;
        continue;
      }
      this.liveCache.delete(this.seatKey("", bound.seat.member, bound.prevLeaseEpoch));
      this.peerObservedEpochs.delete(this.seatKey(target.roomId, bound.seat.member, bound.prevLeaseEpoch));
      if (isPrimary) primary = bound.seat;
      const room = this.o.store.get(target.roomId);
      const bindPayload = {
        roomId: room.id,
        roomName: room.name,
        member: bound.seat.member,
        handle: bound.seat.handle,
        leaseEpoch: bound.seat.remote.leaseEpoch,
        terminal: bound.seat.remote.terminal,
        agent: o.was.agent,
        ...(o.expectedSessionId ? { expectedSessionId: o.expectedSessionId } : {}),
        ...(!bound.seat.remote.sessionId && bound.seat.remote.priorSessionId ? { priorSessionId: bound.seat.remote.priorSessionId } : {}),
        hostName: self.name,
        hostFingerprint: self.fingerprint,
        contentRev: room.contentRev ?? 0,
      };
      const exactAfter = (): (Seat & { readonly remote: SeatRemote }) | undefined => {
        try {
          return this.o.store.get(target.roomId).seats.find((s) =>
            s.member === bound.seat.member
            && s.left === undefined
            && s.remote
            && safeEqual(s.remote.peerFingerprint, peer.fingerprint)
            && s.remote.leaseEpoch === bound.seat.remote.leaseEpoch,
          ) as (Seat & { readonly remote: SeatRemote }) | undefined;
        } catch { return undefined; }
      };
      try {
        const res = await this.o.transport.json(peer, "POST", "/rooms/federation/bind", bindPayload, 10_000);
        // Post-await ownership re-check (#8311 ④): a delayed `/bind` reply MUST NEVER overwrite a newer epoch's
        // `sessionId`, `card`, or `was` or mutate a newly-seated member that took the same handle!
        const still = exactAfter();
        if (!still) continue;
        if (res.status === 200 && res.body.ok === true && res.body.leaseEpoch === bound.seat.remote.leaseEpoch) {
          const observedKey = this.seatKey(target.roomId, still.member, still.remote.leaseEpoch);
          if (!still.remote.sessionId && still.remote.pendingSessionId) {
            this.peerObservedEpochs.add(observedKey);
          }
          const bindHbSeq = typeof res.body.hbSeq === "number" && Number.isSafeInteger(res.body.hbSeq) && res.body.hbSeq > 0 ? res.body.hbSeq : 0;
          const prevHb = this.lastHbSeq.get(peer.fingerprint) ?? 0;
          if (bindHbSeq > prevHb) this.lastHbSeq.set(peer.fingerprint, bindHbSeq);
          if (!still.remote.sessionId && typeof res.body.sessionId === "string" && res.body.sessionId) {
            const freshRoom = this.o.store.get(target.roomId);
            const matchesPending = !still.remote.pendingSessionId || res.body.sessionId === still.remote.pendingSessionId;
            if (matchesPending && !this.sessionOwnedByOtherSeat(freshRoom, still, peer.fingerprint, res.body.sessionId, o.was.agent)) {
              this.o.store.rememberRemote(target.roomId, still.handle, {}, res.body.sessionId, { member: still.member, leaseEpoch: still.remote.leaseEpoch });
              this.peerObservedEpochs.delete(observedKey);
              if (isPrimary) primary = exactAfter() ?? primary;
            } else if (still.remote.pendingSessionId) {
              this.noteRemoteState(peer, still.member, still.remote.leaseEpoch, "exited", undefined, bindHbSeq || undefined);
            }
          }
          const afterBind = exactAfter();
          if (afterBind && !this.isSeatUnconfirmed(afterBind)) {
            const prevEntry = this.liveCache.get(this.seatKey("", afterBind.member, afterBind.remote.leaseEpoch));
            if (bindHbSeq === 0 || (prevEntry?.hbSeq ?? 0) <= bindHbSeq) {
              this.noteRemoteState(peer, afterBind.member, afterBind.remote.leaseEpoch, nextState, undefined, bindHbSeq || undefined);
            }
          }
        }
      } catch {
        // Peer B `reconcileWithHost` upgrades in-place when `hit.leaseEpoch > b.leaseEpoch` (#6229).
      }
      const stillForCard = exactAfter();
      if (!stillForCard) continue;
      if (o.cardPatch) this.patchRemoteCard(target.roomId, stillForCard, o.cardPatch);
      this.o.changed?.(target.roomId);
    }
    return primary!;
  }

  /** Records live state reported by peer B (e.g. via heartbeat or RPC piggyback) and wakes delivery if idle. */
  noteRemoteState(peer: Peer, member: string, leaseEpoch: number, state: SeatLive["state"], uncertainDeliveryId?: string, hbSeq?: number, extra?: Partial<RemoteSeatLiveDetail>): void {
    this.resetBackoff(peer.fingerprint);
    const key = this.seatKey("", member, leaseEpoch);
    const prev = this.liveCache.get(key);
    const nextHb = hbSeq !== undefined && hbSeq > 0 ? Math.max(prev?.hbSeq ?? 0, hbSeq) : prev?.hbSeq;
    this.liveCache.set(key, {
      ...(prev ? {
        ...(prev.elsewhere !== undefined ? { elsewhere: prev.elsewhere } : {}),
        ...(prev.compacting !== undefined ? { compacting: prev.compacting } : {}),
        ...(prev.failed !== undefined ? { failed: prev.failed } : {}),
        ...(prev.retrying !== undefined ? { retrying: prev.retrying } : {}),
        ...(prev.asks !== undefined ? { asks: prev.asks } : {}),
        ...(prev.sayBlocked !== undefined ? { sayBlocked: prev.sayBlocked } : {}),
        ...(prev.card !== undefined ? { card: prev.card } : {}),
      } : {}),
      ...(extra ?? {}),
      state,
      updatedAt: this.now(),
      ...(uncertainDeliveryId ? { uncertainDeliveryId } : {}),
      ...(nextHb !== undefined ? { hbSeq: nextHb } : {}),
    });
    if (state === "idle") this.scheduleAll();
  }

  private resetBackoff(fp: string): void {
    const b = this.backoff.get(fp);
    if (!b) return;
    if (b.timer) clearTimeout(b.timer);
    this.backoff.delete(fp);
  }

  private scheduleRetry(fp: string): void {
    if (this.closed) return;
    const prev = this.backoff.get(fp);
    const failures = (prev?.failures ?? 0) + 1;
    const raw = Math.min(BACKOFF_MAX_MS, BACKOFF_BASE_MS * Math.pow(2, failures - 1));
    const jitter = Math.round(raw * (0.75 + this.rand() * 0.5));
    const nextAt = this.now() + jitter;
    if (prev?.timer) clearTimeout(prev.timer);
    const timer = setTimeout(() => {
      const cur = this.backoff.get(fp);
      if (cur) { cur.timer = null; cur.nextAt = 0; }
      this.scheduleAll();
    }, jitter);
    timer.unref?.();
    this.backoff.set(fp, { failures, nextAt, timer });
  }

  /** Seats a remote terminal from mutually-paired peer `nodeId` into `roomId`. */
  async seatRemoteMember(roomId: string, o: { readonly nodeId: string; readonly terminal: string; readonly was: SeatWas; readonly sessionId?: string; readonly by?: string }): Promise<Seat & { readonly remote: SeatRemote }> {
    const peer = this.o.book.getById(o.nodeId);
    if (!peer) throw new RoomError(404, `未找到配对节点 ${o.nodeId}`);
    if (!peer.inbound) throw new RoomError(409, `节点「${peer.name}」尚未完成双向配对，请先双向配对后再拉入群聊`);
    const room = this.o.store.get(roomId);
    const seat = this.o.store.seatRemote(roomId, {
      nodeId: peer.id,
      nodeName: peer.name,
      peerFingerprint: peer.fingerprint,
      terminal: o.terminal,
      was: o.was,
      ...(o.sessionId ? { sessionId: o.sessionId } : {}),
      ...(o.by ? { by: o.by } : {}),
    });
    const self = this.o.selfInfo();
    try {
      const res = await this.o.transport.json(peer, "POST", "/rooms/federation/bind", {
        roomId: room.id,
        roomName: room.name,
        member: seat.member,
        handle: seat.handle,
        leaseEpoch: seat.remote.leaseEpoch,
        terminal: seat.remote.terminal,
        agent: o.was.agent,
        hostName: self.name,
        hostFingerprint: self.fingerprint,
        contentRev: this.o.store.get(roomId).contentRev ?? 0,
      });
      if (res.status !== 200 || res.body.ok !== true || res.body.member !== seat.member || res.body.leaseEpoch !== seat.remote.leaseEpoch) {
        const raw = typeof res.body.error === "string" ? res.body.error : "";
        const msg = raw === "unpaired_host"
          ? `节点「${peer.name}」未识别本机为双向配对节点，请确认双方已更新或重新双向配对`
          : (raw || `远端节点绑定失败 (${res.status})`);
        const st: 400 | 403 | 404 | 409 | 503 = res.status === 400 || res.status === 403 || res.status === 404 || res.status === 409 ? res.status : 503;
        throw new RoomError(st, msg);
      }
      // Re-verify this exact (member, leaseEpoch) is still active after await (#6085)!
      const still = this.o.store.get(roomId).seats.find((s) => s.member === seat.member && s.left === undefined && s.remote?.leaseEpoch === seat.remote.leaseEpoch);
      if (!still) {
        void this.sendUnbind(peer, roomId, seat.member, seat.remote.leaseEpoch);
        throw new RoomError(409, "远端席位已在绑定期间被移出");
      }
      let outSeat: Seat & { readonly remote: SeatRemote } = seat;
      if (typeof res.body.sessionId === "string" && res.body.sessionId) {
        this.o.store.rememberRemote(roomId, seat.handle, {}, res.body.sessionId);
        outSeat = this.o.store.get(roomId).seats.find((s) => s.member === seat.member && s.left === undefined && s.remote) as (Seat & { readonly remote: SeatRemote }) | undefined ?? seat;
      }
      const prevHb = this.lastHbSeq.get(peer.fingerprint) ?? 0;
      const bindHbSeq = typeof res.body.hbSeq === "number" && Number.isSafeInteger(res.body.hbSeq) && res.body.hbSeq > 0 ? res.body.hbSeq : 0;
      if (bindHbSeq > prevHb) this.lastHbSeq.set(peer.fingerprint, bindHbSeq);
      // Only skip initializing `"idle"` when THIS EXACT `(member, leaseEpoch)` already has a strictly newer heartbeat
      // (`prevEntry.hbSeq > bindHbSeq`), so a faster concurrent bind for ANOTHER seat never leaves this seat `offline` (#6119, #6126)!
      const prevEntry = this.liveCache.get(this.seatKey("", seat.member, seat.remote.leaseEpoch));
      if (bindHbSeq === 0 || (prevEntry?.hbSeq ?? 0) <= bindHbSeq) {
        this.noteRemoteState(peer, seat.member, seat.remote.leaseEpoch, "idle", undefined, bindHbSeq || undefined);
      }
      this.o.changed?.(roomId);
      return outSeat;
    } catch (err) {
      // Roll back ONLY if this exact (member, leaseEpoch) is still active — NEVER evict a newer seat with the same handle (#6085)!
      try {
        const cur = this.o.store.get(roomId).seats.find((s) => s.member === seat.member && s.left === undefined && s.remote?.leaseEpoch === seat.remote.leaseEpoch);
        if (cur) this.o.store.unseat(roomId, cur.handle);
      } catch { /* already gone */ }
      void this.sendUnbind(peer, roomId, seat.member, seat.remote.leaseEpoch);
      throw err;
    }
  }

  /** Notifies peer B that a remote seat has been removed; B also converges via `410` and `reconcile`. */
  async sendUnbind(peer: Peer, roomId: string, member: string, leaseEpoch: number): Promise<boolean> {
    try {
      const res = await this.o.transport.json(peer, "POST", "/rooms/federation/unbind", {
        roomId,
        member,
        leaseEpoch,
      }, 8_000);
      return res.status === 200 && res.body.ok === true && res.body.member === member && res.body.leaseEpoch === leaseEpoch;
    } catch {
      return false;
    }
  }

  /** Proactively notifies peer nodes to unbind all remote seats belonging to a just-dissolved room (#6135). */
  async notifyRoomDissolved(seats: readonly { readonly room: Room; readonly seat: Seat & { readonly remote: SeatRemote } }[]): Promise<void> {
    await Promise.allSettled(seats.map(({ room, seat }) => {
      const peer = this.o.book.byFingerprint(seat.remote.peerFingerprint);
      if (!peer) return Promise.resolve(false);
      return this.sendUnbind(peer, room.id, seat.member, seat.remote.leaseEpoch);
    }));
  }

  /** Unseats a remote member on A and notifies Peer B. */
  async unseatRemote(roomId: string, handle: string, by?: string): Promise<boolean> {
    const room = this.o.store.get(roomId);
    const seat = room.seats.find((s) => s.handle === handle.replace(/^@/, "").toLowerCase());
    this.o.store.unseat(roomId, handle, by);
    let notified = true;
    if (seat?.remote) {
      this.peerObservedEpochs.delete(this.seatKey(roomId, seat.member, seat.remote.leaseEpoch));
      const peer = this.o.book.byFingerprint(seat.remote.peerFingerprint);
      if (peer) notified = await this.sendUnbind(peer, roomId, seat.member, seat.remote.leaseEpoch);
    }
    this.o.changed?.(roomId);
    return notified;
  }

  /** Kicks async per-seat delivery workers for all remote seats with pending receipts or frozen batches. */
  scheduleAll(): void {
    if (this.closed) return;
    const now = this.now();
    for (const { room, seat } of this.o.store.remoteSeats()) {
      if (room.paused || seat.muted) continue;
      const b = this.backoff.get(seat.remote.peerFingerprint);
      if (b && b.nextAt > now) continue;
      const key = this.seatKey(room.id, seat.member, seat.remote.leaseEpoch);
      if (this.inFlightSeat.has(key)) continue;
      if (this.hasWorkForSeat(room, seat)) {
        void this.deliverSeatOnce(room.id, seat.member, seat.remote.leaseEpoch, "wake");
      }
    }
  }

  private hasWorkForSeat(room: Room, seat: Seat & { readonly remote: SeatRemote }): boolean {
    const db = this.o.store.federationDb;
    const frozen = db.activeFederationDeliveriesForSeat(room.id, seat.member, seat.remote.leaseEpoch);
    if (frozen.some((d) => d.phase === "sending")) return true;
    // Check if there are `sent` or `queued` receipts not already covered by an active batch.
    const covered = new Set<number>();
    for (const d of frozen) {
      try { for (const s of JSON.parse(d.seqs_json) as number[]) covered.add(s); } catch { /* ignore */ }
    }
    for (const [seqStr, of] of Object.entries(room.receipts)) {
      const r = of[seat.handle];
      if ((r === "sent" || r === "queued") && !covered.has(Number(seqStr))) return true;
    }
    return false;
  }

  /** Freezes or picks the oldest unsettled batch for one remote seat and dispatches it once. Never merges new seqs
   *  into an existing unsettled batch (even across restarts). Exposed for deterministic chaos testing. */
  async deliverSeatOnce(roomId: string, member: string, leaseEpoch: number, mode: "wake" | "poke" = "wake"): Promise<{ readonly ok: boolean; readonly deliveryId?: string; readonly phase?: FederationDeliveryPhase; readonly stale?: boolean }> {
    const key = this.seatKey(roomId, member, leaseEpoch);
    if (this.inFlightSeat.has(key)) return { ok: false };
    this.inFlightSeat.add(key);
    try {
      const room = this.o.store.get(roomId);
      const seat = room.seats.find((s) => s.member === member && s.left === undefined && s.remote?.leaseEpoch === leaseEpoch) as (Seat & { readonly remote: SeatRemote }) | undefined;
      if (!seat || room.paused || seat.muted) return { ok: false };
      // Hold delivery to an unconfirmed follow seat until Host A verifies its real sessionId (#8317 ②, #8333).
      if (this.isSeatUnconfirmed(seat)) return { ok: false };
      const peer = this.o.book.byFingerprint(seat.remote.peerFingerprint);
      if (!peer || !peer.inbound) return { ok: false };

      const db = this.o.store.federationDb;
      let batch = db.activeFederationDeliveriesForSeat(roomId, member, leaseEpoch).find((d) => d.phase === "sending") ?? null;
      if (!batch) {
        batch = this.freezeNextBatch(room, seat, mode);
        if (!batch) return { ok: true };
      }

      const seqs = JSON.parse(batch.seqs_json) as number[];
      let res: { readonly status: number; readonly body: Record<string, unknown> };
      try {
        res = await this.o.transport.json(peer, "POST", "/rooms/federation/deliver", {
          roomId,
          member,
          leaseEpoch,
          deliveryId: batch.delivery_id,
          seqs,
          payloadHash: batch.payload_hash,
          text: batch.text,
          mode: batch.mode,
          contentRev: batch.content_rev,
          clearedSeq: room.cleared?.seq ?? 0,
        }, 10_000);
      } catch {
        this.scheduleRetry(peer.fingerprint);
        return { ok: false, deliveryId: batch.delivery_id };
      }

      if (res.status === 410) {
        // Peer rejected stale lease — cancel any active deliveries for this lease.
        db.cancelFederationDeliveriesForSeat(roomId, member, leaseEpoch, this.now());
        return { ok: false, deliveryId: batch.delivery_id, stale: true };
      }

      // Strict response validation (#6070): HTTP 200 with `{}` or mismatched deliveryId is NEVER treated as ACK!
      const validAck = res.status === 200
        && res.body.ok === true
        && res.body.deliveryId === batch.delivery_id
        && (res.body.phase === "accepted" || res.body.phase === "handing" || res.body.phase === "handed" || res.body.phase === "uncertain" || res.body.phase === "settled");
      if (!validAck) {
        this.scheduleRetry(peer.fingerprint);
        return { ok: false, deliveryId: batch.delivery_id };
      }

      this.resetBackoff(peer.fingerprint);
      const targetPhase: FederationDeliveryPhase =
        res.body.phase === "settled" ? "settled"
          : res.body.phase === "handed" ? "handed"
            : res.body.phase === "uncertain" ? "uncertain"
              : "peer_accepted";

      // Re-verify active seat lease + monotonic phase before applying delayed response (#6072)!
      const applied = this.applyMonotonicDeliveryPhase(roomId, member, leaseEpoch, batch.delivery_id, targetPhase);
      return { ok: true, deliveryId: batch.delivery_id, phase: applied };
    } finally {
      this.inFlightSeat.delete(key);
    }
  }

  private freezeNextBatch(room: Room, seat: Seat & { readonly remote: SeatRemote }, mode: "wake" | "poke"): FederationDeliveryRow | null {
    const db = this.o.store.federationDb;
    const active = db.activeFederationDeliveriesForSeat(room.id, seat.member, seat.remote.leaseEpoch);
    const covered = new Set<number>();
    for (const d of active) {
      try { for (const s of JSON.parse(d.seqs_json) as number[]) covered.add(s); } catch { /* ignore */ }
    }
    const seqs: number[] = [];
    for (const [seqStr, of] of Object.entries(room.receipts)) {
      const r = of[seat.handle];
      const n = Number(seqStr);
      if ((r === "sent" || r === "queued") && !covered.has(n)) seqs.push(n);
    }
    if (!seqs.length) return null;
    seqs.sort((a, b) => a - b);
    const msgs = this.o.store.messages(room.id, { after: seqs[0]! - 1 }).filter((m) => seqs.includes(m.seq) && !m.deleted);
    if (!msgs.length) return null;
    const finalSeqs = msgs.map((m) => m.seq);
    const text = this.o.delivery.renderRemoteBatch(room, seat, msgs, { firstTime: (room.stats[seat.handle]?.wakes ?? 0) === 0 });
    const deliveryId = `d:${room.id}:${seat.member}:${seat.remote.leaseEpoch}:${finalSeqs.join("-")}`;
    const existing = db.federationDelivery(deliveryId);
    if (existing) return existing.phase === "sending" ? existing : null;
    const payloadHash = sha256Hex(canonicalJson({ roomId: room.id, member: seat.member, leaseEpoch: seat.remote.leaseEpoch, seqs: finalSeqs, text, mode }));
    const now = this.now();
    const row: FederationDeliveryRow = {
      delivery_id: deliveryId,
      room_id: room.id,
      member: seat.member,
      lease_epoch: seat.remote.leaseEpoch,
      handle: seat.handle,
      node_id: seat.remote.nodeId,
      peer_fingerprint: seat.remote.peerFingerprint,
      seqs_json: JSON.stringify(finalSeqs),
      payload_hash: payloadHash,
      text,
      mode,
      phase: "sending",
      content_rev: room.contentRev ?? 0,
      created_at: now,
      updated_at: now,
    };
    db.putFederationDelivery(row);
    return row;
  }

  /** Strictly monotonic phase transition for one frozen batch; never regresses `settled` back to `delivered`! */
  private applyMonotonicDeliveryPhase(roomId: string, member: string, leaseEpoch: number, deliveryId: string, nextPhase: FederationDeliveryPhase): FederationDeliveryPhase {
    return this.o.store.txRoom(roomId, () => {
      const db = this.o.store.federationDb;
      const row = db.federationDelivery(deliveryId);
      if (!row || row.room_id !== roomId || row.member !== member || row.lease_epoch !== leaseEpoch) {
        return "cancelled";
      }
      if (row.phase === "cancelled" || row.phase === "settled") return row.phase;
      // Re-check seat lease is still active before mutating receipts.
      const room = this.o.store.get(roomId);
      const seat = room.seats.find((s) => s.member === member && s.left === undefined && s.remote?.leaseEpoch === leaseEpoch);
      if (!seat) {
        db.setFederationDeliveryPhase(deliveryId, "cancelled", this.now());
        return "cancelled";
      }
      const curRank = PHASE_RANK[row.phase];
      const nextRank = PHASE_RANK[nextPhase];
      const effective: FederationDeliveryPhase = nextRank > curRank ? nextPhase : row.phase;
      if (effective !== row.phase) {
        db.setFederationDeliveryPhase(deliveryId, effective, this.now());
      }
      const seqs = JSON.parse(row.seqs_json) as number[];
      if (effective === "peer_accepted" || effective === "handed" || effective === "uncertain") {
        // Only mark `delivered` if not already settled/cleared (monotonic receipt!).
        for (const seq of seqs) {
          const cur = this.o.store.get(roomId).receipts[String(seq)]?.[seat.handle];
          if (cur === "sent" || cur === "queued") this.o.store.setReceipt(roomId, seq, seat.handle, "delivered");
        }
        // Only count wake + markRead once the prompt was actually handed to the terminal (NOT on peer_accepted alone; #6086)!
        if (effective === "handed" && curRank < 2) {
          this.o.store.noteQuiet(roomId, seat.handle, this.o.delivery.isQuiet(room));
          this.o.store.count(roomId, seat.handle, { wakes: 1, chars: row.text.length });
          this.o.store.markRead(roomId, seat.handle, [seqs[seqs.length - 1]!]);
        }
      } else if (effective === "settled") {
        if (curRank < 2) {
          this.o.store.noteQuiet(roomId, seat.handle, this.o.delivery.isQuiet(room));
          this.o.store.count(roomId, seat.handle, { wakes: 1, chars: row.text.length });
          this.o.store.markRead(roomId, seat.handle, [seqs[seqs.length - 1]!]);
        }
        for (const seq of seqs) {
          const cur = this.o.store.get(roomId).receipts[String(seq)]?.[seat.handle];
          if (cur === "sent" || cur === "queued" || cur === "delivered") {
            this.o.store.setReceipt(roomId, seq, seat.handle, null);
          }
        }
      }
      return effective;
    });
  }

  /** Inbound peer report `POST /rooms/federation/delivery-state` (`handed` / `uncertain`). */
  handleDeliveryState(caller: RemoteCaller | null, body: Record<string, unknown>): { readonly status: number; readonly body: Record<string, unknown> } {
    const peer = resolveCallerPeer(caller, this.o.book);
    if (!peer) return { status: 403, body: { ok: false, error: "unpaired_peer" } };
    const roomId = typeof body.roomId === "string" ? body.roomId : "";
    const member = typeof body.member === "string" ? body.member : "";
    const leaseEpoch = typeof body.leaseEpoch === "number" ? body.leaseEpoch : 0;
    const deliveryId = typeof body.deliveryId === "string" ? body.deliveryId : "";
    const phase = body.phase === "handed" || body.phase === "uncertain" ? body.phase : null;
    if (!roomId || !member || leaseEpoch < 1 || !deliveryId || !phase) return { status: 400, body: { ok: false, error: "invalid_delivery_state" } };
    let activeSeat: Seat & { readonly remote: SeatRemote };
    try {
      ({ seat: activeSeat } = this.activeRemoteSeat(roomId, member, leaseEpoch, peer));
      if (this.isSeatUnconfirmed(activeSeat)) {
        throw new FederationError(409, "session_unconfirmed");
      }
    } catch (err) {
      return this.staleOrErrorResponse(errorStatus(err), (err as Error).message, roomId, member, leaseEpoch, peer);
    }
    const effective = this.applyMonotonicDeliveryPhase(roomId, member, leaseEpoch, deliveryId, phase);
    if (phase === "uncertain") {
      this.noteRemoteState(peer, member, leaseEpoch, "idle", deliveryId);
    } else {
      // Immediately reflect busy in THIS room (`elsewhere: false`) and mark sibling rooms sharing the same remote
      // terminal as `elsewhere: true` so multi-room UI never lags 30s waiting for reconcile (#6229)!
      this.noteRemoteState(peer, member, leaseEpoch, "busy", undefined, undefined, { elsewhere: false, failed: null });
      const siblingRooms = new Set<string>();
      for (const { room: other, seat: sibling } of this.o.store.remoteSeats()) {
        if (other.id === roomId && sibling.member === member) continue;
        if (safeEqual(sibling.remote.peerFingerprint, activeSeat.remote.peerFingerprint) && sibling.remote.terminal === activeSeat.remote.terminal) {
          const sibKey = this.seatKey("", sibling.member, sibling.remote.leaseEpoch);
          const sibPrev = this.liveCache.get(sibKey);
          this.liveCache.set(sibKey, {
            ...(sibPrev ?? { state: "busy" }),
            state: sibPrev?.state && sibPrev.state !== "offline" ? sibPrev.state : "busy",
            elsewhere: true,
            asks: null,
            sayBlocked: null,
            compacting: false,
            updatedAt: this.now(),
          });
          siblingRooms.add(other.id);
        }
      }
      for (const otherId of siblingRooms) this.o.changed?.(otherId);
    }
    this.o.changed?.(roomId);
    return { status: 200, body: { ok: true, deliveryId, phase: effective } };
  }

  /** Inbound `POST /rooms/federation/turn-end`: settles ONLY the exact `deliveryIds` of that turn (never wipes all
   *  receipts like `dealtWith`). Atomic with `federation_ops` idempotency. */
  handleTurnEnd(caller: RemoteCaller | null, body: Record<string, unknown>): { readonly status: number; readonly body: Record<string, unknown> } {
    const peer = resolveCallerPeer(caller, this.o.book);
    if (!peer) return { status: 403, body: { ok: false, error: "unpaired_peer" } };
    const roomId = typeof body.roomId === "string" ? body.roomId : "";
    const member = typeof body.member === "string" ? body.member : "";
    const leaseEpoch = typeof body.leaseEpoch === "number" ? body.leaseEpoch : 0;
    const opId = typeof body.opId === "string" ? body.opId : "";
    const opSeq = typeof body.opSeq === "number" && Number.isSafeInteger(body.opSeq) ? body.opSeq : 0;
    const deliveryIds = Array.isArray(body.deliveryIds) ? body.deliveryIds.filter((v): v is string => typeof v === "string") : [];
    if (!roomId || !member || leaseEpoch < 1 || !opId || opSeq < 1) return { status: 400, body: { ok: false, error: "invalid_turn_end" } };

    const reqHash = sha256Hex(canonicalJson({ kind: "turn_end", deliveryIds }));
    let endedTerminal: { readonly fp: string; readonly terminal: string } | null = null;
    let result: { readonly status: number; readonly body: Record<string, unknown> };
    try {
      result = this.o.store.txRoom(roomId, () => {
        const { room, seat } = this.activeRemoteSeat(roomId, member, leaseEpoch, peer);
        if (this.isSeatUnconfirmed(seat)) {
          throw new FederationError(409, "session_unconfirmed");
        }
        endedTerminal = { fp: seat.remote.peerFingerprint, terminal: seat.remote.terminal };
        const db = this.o.store.federationDb;
        const floor = db.federationOpFloor(roomId, member, leaseEpoch);
        const existing = db.federationOp(roomId, member, leaseEpoch, opId);
        if (existing) {
          if (existing.req_hash !== reqHash) return { status: 409, body: { ok: false, error: "op_id_payload_mismatch", opId } };
          return { status: existing.status, body: JSON.parse(existing.response_json) as Record<string, unknown> };
        }
        if (opSeq < floor) return { status: 409, body: { ok: false, error: "op_expired", opId } };

        const settled: string[] = [];
        for (const dId of deliveryIds) {
          const row = db.federationDelivery(dId);
          if (!row || row.room_id !== roomId || row.member !== member || row.lease_epoch !== leaseEpoch) continue;
          const phase = this.applyMonotonicDeliveryPhase(roomId, member, leaseEpoch, dId, "settled");
          if (phase === "settled") settled.push(dId);
        }
        const responseBody: Record<string, unknown> = { ok: true, opId, settled };
        db.putFederationOp({
          room_id: roomId, member, lease_epoch: leaseEpoch, op_id: opId, op_seq: opSeq,
          req_hash: reqHash, status: 200, response_json: JSON.stringify(responseBody),
          tool: "turn_end", content_rev: room.contentRev ?? 0, redacted: 0, created_at: this.now(),
        });
        return { status: 200, body: responseBody };
      });
    } catch (err) {
      return this.staleOrErrorResponse(errorStatus(err), (err as Error).message, roomId, member, leaseEpoch, peer);
    }
    this.noteRemoteState(peer, member, leaseEpoch, "idle", undefined, undefined, { elsewhere: false, compacting: false, asks: null });
    if (endedTerminal) {
      const et = endedTerminal as { readonly fp: string; readonly terminal: string };
      for (const { room: other, seat: sibling } of this.o.store.remoteSeats()) {
        if (other.id === roomId && sibling.member === member) continue;
        if (safeEqual(sibling.remote.peerFingerprint, et.fp) && sibling.remote.terminal === et.terminal) {
          const sibKey = this.seatKey("", sibling.member, sibling.remote.leaseEpoch);
          const sibPrev = this.liveCache.get(sibKey);
          if (sibPrev && sibPrev.state === "busy") {
            this.liveCache.set(sibKey, { ...sibPrev, state: "idle", updatedAt: this.now() });
            this.o.changed?.(other.id);
          }
        }
      }
    }
    if (result.status === 200) {
      this.o.changed?.(roomId);
      this.o.delivery.look();
    }
    return result;
  }

  /** Inbound `POST /rooms/federation/rpc`: executes a remote seat's tool call atomically inside ONE synchronous
   *  `store.txRoom` transaction with `federation_ops` dedupe, payload-hash verification, `op_floor`, and delete/clear
   *  redaction (#6068, #6072, #6075). */
  handleRpc(caller: RemoteCaller | null, body: Record<string, unknown>): { readonly status: number; readonly body: Record<string, unknown> } {
    const peer = resolveCallerPeer(caller, this.o.book);
    if (!peer) return { status: 403, body: { ok: false, error: "unpaired_peer" } };
    const roomId = typeof body.roomId === "string" ? body.roomId : "";
    const member = typeof body.member === "string" ? body.member : "";
    const leaseEpoch = typeof body.leaseEpoch === "number" ? body.leaseEpoch : 0;
    const opId = typeof body.opId === "string" ? body.opId : "";
    const opSeq = typeof body.opSeq === "number" && Number.isSafeInteger(body.opSeq) ? body.opSeq : 0;
    const tool = typeof body.tool === "string" ? body.tool : "";
    const rawArgs = body.args && typeof body.args === "object" && !Array.isArray(body.args) ? (body.args as Record<string, unknown>) : {};
    // Strip routing-only `room` selector before hashing/executing so `{}` and `{ room: "<host>/<id>" }` hash identically (#6104)!
    const args: Record<string, unknown> = { ...rawArgs };
    delete args.room;
    const uploadIds = Array.isArray(body.uploadIds) ? body.uploadIds.filter((v): v is string => typeof v === "string") : [];
    const mirrorRecordDir = typeof body.mirrorRecordDir === "string" ? body.mirrorRecordDir : undefined;
    const mirrorFilesDir = typeof body.mirrorFilesDir === "string" ? body.mirrorFilesDir : undefined;

    if (!roomId || !member || leaseEpoch < 1 || !opId || opSeq < 1 || !tool) {
      return { status: 400, body: { ok: false, error: "invalid_rpc" } };
    }
    if (tool === "room_admin") {
      return { status: 403, body: { ok: false, error: "remote_admin_disabled" } };
    }
    // Security (#6075, #6135): reject raw host absolute paths passed in `args.files` and cap `uploadIds` at MAX_FILES.
    if (tool === "room_post" && Array.isArray(args.files) && args.files.length > 0) {
      return { status: 400, body: { ok: false, error: "remote_post_requires_upload_ids" } };
    }
    if (tool === "room_post" && uploadIds.length > MAX_FILES) {
      return { status: 400, body: { ok: false, error: "too_many_files" } };
    }

    const reqHash = sha256Hex(canonicalJson({ tool, args, uploadIds }));
    let notifyChanged = false;
    let out: { readonly status: number; readonly body: Record<string, unknown> };
    try {
      out = this.o.store.txRoom(roomId, () => {
        const { room, seat } = this.activeRemoteSeat(roomId, member, leaseEpoch, peer);
        // Reject RPC from an unconfirmed follow seat until Host A verifies its real sessionId (#8317 ②, #8333).
        if (this.isSeatUnconfirmed(seat)) {
          throw new FederationError(409, "session_unconfirmed");
        }
        const db = this.o.store.federationDb;
        const floor = db.federationOpFloor(roomId, member, leaseEpoch);
        const existing = db.federationOp(roomId, member, leaseEpoch, opId);
        if (existing) {
          if (existing.req_hash !== reqHash) {
            return { status: 409, body: { ok: false, error: "op_id_payload_mismatch", opId } };
          }
          // Delete/clear occurred after this `room_read` was cached (#6075, #6101): NEVER resurrect deleted text,
          // while preserving any still-live messages from a default-unread page so single-delete doesn't skip them!
          if (existing.redacted === 1 && existing.tool === "room_read") {
            const latest = this.o.store.get(roomId);
            const clearedSeq = latest.cleared?.seq ?? 0;
            let survivingText: string | null = null;
            if (existing.read_seqs_json) {
              try {
                const readSeqs = (JSON.parse(existing.read_seqs_json) as unknown[])
                  .filter((n): n is number => typeof n === "number" && Number.isInteger(n) && n > clearedSeq);
                if (readSeqs.length > 0) {
                  const want = new Set(readSeqs);
                  const minSeq = Math.min(...readSeqs);
                  const liveMsgs = this.o.store.messages(roomId, { after: minSeq - 1 }).filter((m) => want.has(m.seq) && !m.deleted);
                  if (liveMsgs.length > 0) {
                    survivingText = [
                      `Room "${latest.name}" — surviving unread messages (some earlier messages were deleted):`,
                      ...liveMsgs.map((m) => `#${m.seq} @${m.from}${m.to.length ? ` → ${m.to.map((h) => `@${h}`).join(" ")}` : ""}\n${m.text}${m.files?.length ? `\nFiles: ${m.files.join(", ")}` : ""}`),
                    ].join("\n\n");
                  }
                }
              } catch { /* fall back to redacted notice */ }
            }
            const liveAnswer: KitAnswer = {
              text: survivingText ?? `Messages in "${latest.name}" were deleted or cleared after this read; call room_read again for current messages.`,
            };
            return { status: 200, body: { ok: true, opId, answer: liveAnswer, redacted: true, contentRev: latest.contentRev ?? 0, deleteRev: latest.deleteRev ?? 0, clearedSeq } };
          }
          return { status: existing.status, body: JSON.parse(existing.response_json) as Record<string, unknown> };
        }
        if (opSeq < floor) {
          return { status: 409, body: { ok: false, error: "op_expired", opId } };
        }

        // Resolve lease-bound uploaded files for `room_post`.
        const resolvedFiles: string[] = [];
        if (tool === "room_post" && uploadIds.length > 0) {
          for (const uid of uploadIds) {
            const up = db.federationUpload(roomId, member, leaseEpoch, uid);
            if (!up) throw new RoomError(403, `unknown_or_foreign_upload:${uid}`);
            resolvedFiles.push(up.abs_path);
          }
        }

        const trackUnread = isDefaultUnreadRead(tool, args);
        const beforeUnread = trackUnread ? this.o.store.unreadOf(roomId, seat.handle).map((m) => m.seq) : [];
        const ran = this.o.kit.callForRemoteSeat(room, seat, tool, args, {
          resolvedFiles,
          ...(mirrorRecordDir ? { mirrorRecordDir } : {}),
          ...(mirrorFilesDir ? { mirrorFilesDir } : {}),
        });
        notifyChanged = ran.notifyChanged;
        let readSeqsJson = "";
        if (trackUnread && beforeUnread.length > 0) {
          const afterUnread = new Set(this.o.store.unreadOf(roomId, seat.handle).map((m) => m.seq));
          const newlyRead = beforeUnread.filter((s) => !afterUnread.has(s));
          if (newlyRead.length > 0) readSeqsJson = JSON.stringify(newlyRead);
        }
        const latestRoom = this.o.store.get(roomId);
        const responseBody: Record<string, unknown> = {
          ok: true,
          opId,
          answer: ran.answer,
          contentRev: latestRoom.contentRev ?? 0,
          deleteRev: latestRoom.deleteRev ?? 0,
          clearedSeq: latestRoom.cleared?.seq ?? 0,
        };
        db.putFederationOp({
          room_id: roomId, member, lease_epoch: leaseEpoch, op_id: opId, op_seq: opSeq,
          req_hash: reqHash, status: 200, response_json: JSON.stringify(responseBody),
          tool, content_rev: latestRoom.contentRev ?? 0, redacted: 0, created_at: this.now(),
          read_seqs_json: readSeqsJson,
        });
        return { status: 200, body: responseBody };
      });
    } catch (err) {
      return this.staleOrErrorResponse(errorStatus(err), (err as Error).message, roomId, member, leaseEpoch, peer);
    }

    this.resetBackoff(peer.fingerprint);
    if (notifyChanged) {
      this.o.changed?.(roomId);
      this.o.delivery.look();
    }
    return out;
  }

  /** Authoritative lease & batch validity check `GET /rooms/federation/lease` (#6085, #6086):
   *  Returns `410 Gone` both when the seat lease is stale AND when the room itself was dissolved/deleted, and
   *  explicitly reports `cancelledDeliveryIds` for any requested batches cancelled by single-message delete or clear! */
  handleLeaseCheck(caller: RemoteCaller | null, roomId: string, member: string, leaseEpoch: number, deliveryIds: readonly string[] = []): { readonly status: number; readonly body: Record<string, unknown> } {
    const peer = resolveCallerPeer(caller, this.o.book);
    if (!peer) return { status: 403, body: { ok: false, error: "unpaired_peer" } };
    try {
      const { room } = this.activeRemoteSeat(roomId, member, leaseEpoch, peer);
      this.resetBackoff(peer.fingerprint);
      // Refresh live presence cache on successful lease verification (#6090), preserving rich state & hbSeq (#6130, #6229).
      const prev = this.liveCache.get(this.seatKey("", member, leaseEpoch));
      this.liveCache.set(this.seatKey("", member, leaseEpoch), {
        ...(prev ?? {}),
        state: prev && prev.state !== "offline" ? prev.state : "idle",
        updatedAt: this.now(),
      });
      const db = this.o.store.federationDb;
      const cancelledDeliveryIds: string[] = [];
      for (const dId of deliveryIds) {
        if (!dId) continue;
        const row = db.federationDelivery(dId);
        if (!row || row.room_id !== roomId || row.member !== member || row.lease_epoch !== leaseEpoch || row.phase === "cancelled" || row.phase === "settled") {
          cancelledDeliveryIds.push(dId);
        }
      }
      return {
        status: 200,
        body: { ok: true, roomId, member, leaseEpoch, contentRev: room.contentRev ?? 0, deleteRev: room.deleteRev ?? 0, clearedSeq: room.cleared?.seq ?? 0, cancelledDeliveryIds },
      };
    } catch (err) {
      // Room deleted/dissolved (`RoomError(404)`) is an authoritative revocation (`410`) for remote bindings (#6086)!
      const raw = errorStatus(err);
      const code = raw === 404 ? 410 : raw;
      return this.staleOrErrorResponse(code, raw === 404 ? "room_deleted" : (err as Error).message, roomId, member, leaseEpoch, peer);
    }
  }

  private sessionOwnedByOtherSeat(room: Room, seat: Seat & { readonly remote: SeatRemote }, peerFingerprint: string, sessionId: string, agent?: string): boolean {
    if (!sessionId || sessionId === seat.remote.sessionId || sessionId === seat.remote.priorSessionId) return false;
    const matchAgent = agent ?? seat.was?.agent;
    return room.seats.some((s) =>
      s.member !== seat.member
      && s.kind === "session"
      && s.remote
      && safeEqual(s.remote.peerFingerprint, peerFingerprint)
      && (!s.was?.agent || !matchAgent || s.was.agent === matchAgent)
      && (s.remote.sessionId === sessionId || s.remote.priorSessionId === sessionId || s.remote.pendingSessionId === sessionId),
    );
  }

  /** Authoritative active-bindings snapshot `POST /rooms/federation/reconcile` (or legacy `GET`) for peer B to prune
   *  orphans, report real per-seat terminal liveness (#6090, #6099), and atomically follow resumed sessions (#8300). */
  handleReconcile(
    caller: RemoteCaller | null,
    reportedInput?: readonly string[] | Record<string, unknown>,
  ): { readonly status: number; readonly body: Record<string, unknown> } {
    const peer = resolveCallerPeer(caller, this.o.book);
    if (!peer) return { status: 403, body: { ok: false, error: "unpaired_peer" } };
    this.resetBackoff(peer.fingerprint);
    const now = this.now();
    const reported = new Map<string, ParsedReportedSeat>();
    const reportedMaxEpoch = new Map<string, number>();
    let hasReported = false;
    let followCapable = false;
    let applyHeartbeat = true;
    let incomingHbSeq = 0;
    if (Array.isArray(reportedInput)) {
      hasReported = true;
      for (const raw of reportedInput) {
        if (typeof raw !== "string") continue;
        const parts = raw.split(":");
        if (parts.length !== 4) continue;
        const [rId, mem, epStr, st] = parts as [string, string, string, string];
        const ep = Number(epStr);
        if (!rId || !mem || !Number.isSafeInteger(ep) || !VALID_SEAT_STATES.has(st as SeatLive["state"])) continue;
        reported.set(`${rId}:${mem}:${ep}`, { state: st as SeatLive["state"] });
        reportedMaxEpoch.set(`${rId}:${mem}`, Math.max(reportedMaxEpoch.get(`${rId}:${mem}`) ?? 0, ep));
      }
    } else if (reportedInput && typeof reportedInput === "object" && Array.isArray((reportedInput as Record<string, unknown>).states)) {
      hasReported = true;
      const recObj = reportedInput as Record<string, unknown>;
      followCapable = recObj.followCapable === true;
      const hbSeq = recObj.hbSeq;
      if (typeof hbSeq === "number" && Number.isSafeInteger(hbSeq) && hbSeq > 0) {
        incomingHbSeq = hbSeq;
        const prevHb = this.lastHbSeq.get(peer.fingerprint) ?? 0;
        if (hbSeq < prevHb) applyHeartbeat = false;
        else this.lastHbSeq.set(peer.fingerprint, hbSeq);
      }
      for (const item of recObj.states as Record<string, unknown>[]) {
        const rId = typeof item?.roomId === "string" ? item.roomId : "";
        const mem = typeof item?.member === "string" ? item.member : "";
        const ep = typeof item?.leaseEpoch === "number" ? item.leaseEpoch : 0;
        const st = typeof item?.state === "string" ? item.state : "";
        if (!rId || !mem || !Number.isSafeInteger(ep) || !VALID_SEAT_STATES.has(st as SeatLive["state"])) continue;
        const follow = parseRemoteFollow(item.follow, peer.name);
        const detail: ParsedReportedSeat = {
          state: st as SeatLive["state"],
          ...(typeof item.elsewhere === "boolean" ? { elsewhere: item.elsewhere } : {}),
          ...(typeof item.compacting === "boolean" ? { compacting: item.compacting } : {}),
          ...(item.failed !== undefined ? { failed: parseRemoteFailed(item.failed) } : {}),
          ...(item.retrying !== undefined ? { retrying: parseRemoteRetrying(item.retrying) } : {}),
          ...(item.asks !== undefined ? { asks: parseRemoteAsk(item.asks) } : {}),
          ...(typeof item.sayBlocked === "string" ? { sayBlocked: item.sayBlocked.slice(0, 200) } : item.sayBlocked === null ? { sayBlocked: null } : {}),
          ...(item.card !== undefined ? { card: parseRemoteCard(item.card, peer.name) } : {}),
          ...(typeof item.sessionId === "string" && item.sessionId ? { sessionId: item.sessionId.slice(0, 200) } : {}),
          ...(follow ? { follow } : {}),
        };
        reported.set(`${rId}:${mem}:${ep}`, detail);
        reportedMaxEpoch.set(`${rId}:${mem}`, Math.max(reportedMaxEpoch.get(`${rId}:${mem}`) ?? 0, ep));
      }
    }
    const changedRooms = new Set<string>();
    let hasUnfollowedExited = false;
    let hasUnconfirmed = false;
    const bindings = this.o.store.remoteSeats()
      .filter(({ seat }) => safeEqual(seat.remote.peerFingerprint, peer.fingerprint))
      .map(({ room, seat }) => {
        let curRoom = room;
        let curSeat = seat;
        if (applyHeartbeat) {
          const cacheKey = this.seatKey("", seat.member, seat.remote.leaseEpoch);
          const prev = this.liveCache.get(cacheKey);
          const exact = reported.get(`${room.id}:${seat.member}:${seat.remote.leaseEpoch}`);
          const seenEpoch = reportedMaxEpoch.get(`${room.id}:${seat.member}`) ?? 0;
          // If this heartbeat reported an OLDER leaseEpoch for the same seat, it was sent before the epoch bump:
          // never clobber the newer leaseEpoch's fresh live state with `"offline"` (#6112)!
          const staleForEpoch = hasReported && exact === undefined && seenEpoch > 0 && seenEpoch < seat.remote.leaseEpoch;
          if (!staleForEpoch) {
            let followed = false;
            if (exact?.state === "exited" && exact.follow && exact.follow.terminal !== seat.remote.terminal) {
              const f = exact.follow;
              const followAgent = f.agent ?? f.card?.agent;
              const cardAgentOk = !f.card || ((!followAgent || f.card.agent === followAgent) && (!seat.was?.agent || f.card.agent === seat.was.agent));
              const agentOk = cardAgentOk && (!seat.was?.agent || (Boolean(followAgent) && followAgent === seat.was.agent));
              const freshRoom = this.o.store.get(room.id);
              const fromSessionOk = Boolean(
                f.fromSessionId
                && (!seat.remote.pendingSessionId || seat.remote.sessionId || f.fromSessionId === seat.remote.pendingSessionId)
                && !this.sessionOwnedByOtherSeat(freshRoom, seat, peer.fingerprint, f.fromSessionId, followAgent),
              );
              const sessionOwnedByOther = Boolean(
                f.sessionId && this.sessionOwnedByOtherSeat(freshRoom, seat, peer.fingerprint, f.sessionId, followAgent),
              );
              if (agentOk && fromSessionOk && !sessionOwnedByOther) {
                const nextWas: SeatWas = f.card
                  ? {
                    agent: f.card.agent,
                    name: f.card.name,
                    cwd: f.card.cwd,
                    model: f.card.model,
                    profile: f.card.profile,
                    ...(f.card.color ? { color: f.card.color } : {}),
                  }
                  : (seat.was ?? { agent: followAgent ?? "claude-code", name: seat.handle, cwd: "", model: null, profile: null });
                try {
                  // Pin `sessionId` ONLY when the proposed follow candidate already had a confirmed `f.sessionId`;
                  // for first-time `resumedFrom` before SessionStart, leave `sessionId` unpinned and store `priorSessionId`
                  // (including Peer-reported `f.fromSessionId` when parent exited before Host A saw its ID; #8309 ①, #8324 ①)!
                  const bound = this.o.store.rebindRemote(room.id, seat.handle, {
                    terminal: f.terminal,
                    was: nextWas,
                    ...(f.sessionId
                      ? { sessionId: f.sessionId, priorSessionId: null, pendingSessionId: null }
                      : { sessionId: null, priorSessionId: f.fromSessionId ?? seat.remote.sessionId ?? seat.remote.priorSessionId ?? null, pendingSessionId: null }),
                  });
                  curSeat = bound.seat;
                  curRoom = this.o.store.get(room.id);
                  this.liveCache.delete(this.seatKey("", bound.seat.member, bound.prevLeaseEpoch));
                  this.peerObservedEpochs.delete(this.seatKey(room.id, bound.seat.member, bound.prevLeaseEpoch));
                  const nextHb = incomingHbSeq > 0 ? incomingHbSeq : prev?.hbSeq;
                  this.liveCache.set(this.seatKey("", curSeat.member, curSeat.remote.leaseEpoch), {
                    state: f.state,
                    updatedAt: now,
                    ...(f.elsewhere !== undefined ? { elsewhere: f.elsewhere } : {}),
                    ...(f.compacting !== undefined ? { compacting: f.compacting } : {}),
                    ...(f.failed !== undefined ? { failed: f.failed } : {}),
                    ...(f.retrying !== undefined ? { retrying: f.retrying } : {}),
                    ...(f.asks !== undefined ? { asks: f.asks } : {}),
                    ...(f.sayBlocked !== undefined ? { sayBlocked: f.sayBlocked } : {}),
                    ...(f.card !== undefined ? { card: f.card } : {}),
                    ...(nextHb !== undefined ? { hbSeq: nextHb } : {}),
                  });
                  changedRooms.add(room.id);
                  followed = true;
                } catch {
                  // Conflict (e.g. target terminal already seated in this room): keep current seat exited.
                }
              }
            }
            if (!followed) {
              const observedKey = this.seatKey(room.id, seat.member, seat.remote.leaseEpoch);
              if (!seat.remote.sessionId && seat.remote.pendingSessionId && exact && exact.state !== "exited" && exact.state !== "signed_out" && exact.state !== "offline") {
                this.peerObservedEpochs.add(observedKey);
              }
              const unconfirmed = this.isSeatUnconfirmed(seat);
              const liveSid = exact && exact.state !== "exited" && exact.state !== "signed_out" ? exact.sessionId : undefined;
              const freshRoom = unconfirmed && liveSid ? this.o.store.get(room.id) : room;
              const conflictingFirstSid = Boolean(
                unconfirmed && liveSid && (
                  (seat.remote.pendingSessionId && liveSid !== seat.remote.pendingSessionId)
                  || this.sessionOwnedByOtherSeat(freshRoom, seat, peer.fingerprint, liveSid, exact?.card?.agent)
                ),
              );
              const awaitingPendingCheck = Boolean(!seat.remote.sessionId && seat.remote.pendingSessionId && !liveSid);
              let nextState: SeatLive["state"];
              if (conflictingFirstSid || awaitingPendingCheck) {
                nextState = "exited";
              } else if (hasReported) {
                nextState = exact?.state ?? "offline";
              } else {
                nextState = prev && prev.state !== "offline" ? prev.state : "idle";
              }
              const nextHb = incomingHbSeq > 0 ? Math.max(prev?.hbSeq ?? 0, incomingHbSeq) : prev?.hbSeq;
              const blockLive = conflictingFirstSid || awaitingPendingCheck;
              const nextEntry: RemoteSeatLiveCacheEntry = {
                state: nextState,
                updatedAt: now,
                ...(exact?.elsewhere !== undefined && !blockLive ? { elsewhere: exact.elsewhere } : !hasReported && prev?.elsewhere !== undefined ? { elsewhere: prev.elsewhere } : {}),
                ...(exact?.compacting !== undefined && !blockLive ? { compacting: exact.compacting } : !hasReported && prev?.compacting !== undefined ? { compacting: prev.compacting } : {}),
                ...(exact?.failed !== undefined && !blockLive ? { failed: exact.failed } : !hasReported && prev?.failed !== undefined ? { failed: prev.failed } : {}),
                ...(exact?.retrying !== undefined && !blockLive ? { retrying: exact.retrying } : !hasReported && prev?.retrying !== undefined ? { retrying: prev.retrying } : {}),
                ...(exact?.asks !== undefined && !blockLive ? { asks: exact.asks } : !hasReported && prev?.asks !== undefined ? { asks: prev.asks } : {}),
                ...(exact?.sayBlocked !== undefined && !blockLive ? { sayBlocked: exact.sayBlocked } : !hasReported && prev?.sayBlocked !== undefined ? { sayBlocked: prev.sayBlocked } : {}),
                ...(exact?.card !== undefined && !blockLive ? { card: exact.card } : prev?.card !== undefined ? { card: prev.card } : {}),
                ...(prev?.uncertainDeliveryId ? { uncertainDeliveryId: prev.uncertainDeliveryId } : {}),
                ...(nextHb !== undefined ? { hbSeq: nextHb } : {}),
              };
              const prevSig = prev ? JSON.stringify({ s: prev.state, e: prev.elsewhere, c: prev.compacting, f: prev.failed, r: prev.retrying, a: prev.asks, b: prev.sayBlocked, k: prev.card }) : "";
              const nextSig = JSON.stringify({ s: nextEntry.state, e: nextEntry.elsewhere, c: nextEntry.compacting, f: nextEntry.failed, r: nextEntry.retrying, a: nextEntry.asks, b: nextEntry.sayBlocked, k: nextEntry.card });
              this.liveCache.set(cacheKey, nextEntry);
              if (!blockLive && (exact?.card || liveSid)) {
                const wasPatch: Partial<SeatWas> = exact?.card
                  ? (({ mode: _m, node: _n, effort: _ef, profileId: _pid, sets: _sets, ...was }) => was)(exact.card)
                  : {};
                this.o.store.rememberRemote(room.id, seat.handle, wasPatch, liveSid, { member: seat.member, leaseEpoch: seat.remote.leaseEpoch });
                if (liveSid) this.peerObservedEpochs.delete(observedKey);
                curRoom = this.o.store.get(room.id);
                curSeat = curRoom.seats.find((s) => s.member === seat.member && s.left === undefined && s.remote) as (Seat & { readonly remote: SeatRemote }) | undefined ?? curSeat;
              }
              if (prevSig !== nextSig || (unconfirmed && liveSid && !conflictingFirstSid)) changedRooms.add(room.id);
              if (nextState === "exited" && !blockLive) hasUnfollowedExited = true;
            }
          }
        }
        if (this.isSeatUnconfirmed(curSeat)) hasUnconfirmed = true;
        return {
          roomId: curRoom.id,
          roomName: curRoom.name,
          member: curSeat.member,
          handle: curSeat.handle,
          leaseEpoch: curSeat.remote.leaseEpoch,
          terminal: curSeat.remote.terminal,
          ...(curSeat.was?.agent ? { agent: curSeat.was.agent } : {}),
          ...(curSeat.remote.sessionId ? { sessionId: curSeat.remote.sessionId } : {}),
          ...(!curSeat.remote.sessionId && (curSeat.remote.priorSessionId || curSeat.remote.pendingSessionId) ? { priorSessionId: curSeat.remote.priorSessionId ?? curSeat.remote.pendingSessionId } : {}),
          ...(!curSeat.remote.sessionId && curSeat.remote.pendingSessionId ? { pendingSessionId: curSeat.remote.pendingSessionId } : {}),
          contentRev: curRoom.contentRev ?? 0,
          deleteRev: curRoom.deleteRev ?? 0,
          clearedSeq: curRoom.cleared?.seq ?? 0,
        };
      });
    for (const rId of changedRooms) this.o.changed?.(rId);
    // Compatibility fallback for older peers that do not report `followCapable: true`: bounded `GET /terminals` lookup (#8300, #8326).
    if (applyHeartbeat && hasReported && !followCapable && (hasUnfollowedExited || hasUnconfirmed) && !this.closed) {
      this.scheduleHostFallbackFollow(peer);
    }
    return { status: 200, body: { ok: true, bindings } };
  }

  private scheduleHostFallbackFollow(peer: Peer): void {
    if (this.closed || this.inFlightHostFollow.has(peer.fingerprint)) return;
    const now = this.now();
    const last = this.lastHostFollowAt.get(peer.fingerprint);
    if (last !== undefined && now - last < HOST_FOLLOW_COOLDOWN_MS) return;
    this.lastHostFollowAt.set(peer.fingerprint, now);
    void this.followRemoteSeatsForPeer(peer).catch(() => undefined);
  }

  private async fetchPeerTerminals(peer: Peer): Promise<readonly {
    readonly id: string;
    readonly harness: string;
    readonly status: string;
    readonly agentSessionId: string | null;
    readonly resumedFrom: string | null;
    readonly forked: boolean;
    readonly attachedBg: boolean;
    readonly name: string;
    readonly cwd: string;
    readonly model: string | null;
    readonly mode: string | null;
    readonly effort: string | null;
    readonly sets: boolean;
    readonly profile: { readonly id: string; readonly name: string; readonly color?: string } | null;
  }[] | null> {
    const res = await this.o.transport.json(peer, "GET", "/terminals", undefined, 8_000);
    if (this.closed || res.status !== 200 || !Array.isArray(res.body.terminals)) return null;
    const out: {
      readonly id: string;
      readonly harness: string;
      readonly status: string;
      readonly agentSessionId: string | null;
      readonly resumedFrom: string | null;
      readonly forked: boolean;
      readonly attachedBg: boolean;
      readonly name: string;
      readonly cwd: string;
      readonly model: string | null;
      readonly mode: string | null;
      readonly effort: string | null;
      readonly sets: boolean;
      readonly profile: { readonly id: string; readonly name: string; readonly color?: string } | null;
    }[] = [];
    for (const raw of res.body.terminals as Record<string, unknown>[]) {
      if (!raw || typeof raw !== "object") continue;
      const id = typeof raw.id === "string" ? raw.id : "";
      const harness = typeof raw.harness === "string" ? raw.harness : "";
      const status = typeof raw.status === "string" ? raw.status : "";
      if (!SAFE_TERMINAL_ID.test(id) || !harness || !status) continue;
      const prof = raw.profile && typeof raw.profile === "object" ? (raw.profile as Record<string, unknown>) : null;
      out.push({
        id,
        harness,
        status,
        agentSessionId: typeof raw.agentSessionId === "string" && raw.agentSessionId ? raw.agentSessionId : null,
        resumedFrom: typeof raw.resumedFrom === "string" && raw.resumedFrom ? raw.resumedFrom : null,
        forked: raw.forked === true,
        attachedBg: raw.attachedBg === true || raw.startingRecover === true,
        name: typeof raw.name === "string" && raw.name ? raw.name : id,
        cwd: typeof raw.workdir === "string" ? raw.workdir : (typeof raw.cwd === "string" ? raw.cwd : ""),
        model: typeof raw.modelNow === "string" ? raw.modelNow : (typeof raw.model === "string" ? raw.model : null),
        mode: typeof raw.modeNow === "string" ? raw.modeNow : (typeof raw.mode === "string" ? raw.mode : null),
        effort: typeof raw.effort === "string" ? raw.effort : null,
        sets: raw.sets === true,
        profile: prof && typeof prof.id === "string" && typeof prof.name === "string"
          ? { id: prof.id, name: prof.name, ...(typeof prof.color === "string" ? { color: prof.color } : {}) }
          : null,
      });
    }
    return out;
  }

  /** Host-side compatibility fallback (#8300, #8326, #8333): queries `GET /terminals` on an older peer whose reconcile
   *  reported `exited` (or unconfirmed pending rebind) without `followCapable`, matches resumed terminals by exact
   *  session ID / non-forked `resumedFrom`, rebinds into a `pendingSessionId` state, and verifies with a fresh
   *  post-bind `GET /terminals` strictly AFTER the peer accepts the new `leaseEpoch` before opening delivery or RPC. */
  async followRemoteSeatsForPeer(peer: Peer): Promise<number> {
    if (this.closed || !peer.inbound || this.inFlightHostFollow.has(peer.fingerprint)) return 0;
    this.inFlightHostFollow.add(peer.fingerprint);
    try {
      const terms = await this.fetchPeerTerminals(peer);
      if (!terms) return 0;
      type PeerListTerm = (typeof terms)[number];
      const byId = new Map(terms.map((t) => [t.id, t]));
      const alive = terms.filter((t) => t.status !== "exited" && !t.attachedBg);
      const stateOf = (status: string): SeatLive["state"] =>
        status === "working" ? "busy" : status === "waiting" ? "waiting" : "idle";

      const verifyUnconfirmedSeat = (
        roomId: string,
        seat: Seat & { readonly remote: SeatRemote },
        lookup: ReadonlyMap<string, PeerListTerm>,
      ): boolean => {
        if (!this.isSeatUnconfirmed(seat)) return false;
        const epochKey = this.seatKey(roomId, seat.member, seat.remote.leaseEpoch);
        // For `pendingSessionId` (old-peer auto-rebind), NEVER confirm until the peer has proven it applied this exact
        // `leaseEpoch` (via `/bind` 200 or `/reconcile` reporting `leaseEpoch`; #8333)!
        if (seat.remote.pendingSessionId && !this.peerObservedEpochs.has(epochKey)) return false;
        const curT = lookup.get(seat.remote.terminal);
        if (!curT || curT.status === "exited" || !curT.agentSessionId) {
          if (seat.remote.pendingSessionId) {
            this.noteRemoteState(peer, seat.member, seat.remote.leaseEpoch, "exited");
            this.o.changed?.(roomId);
          }
          return false;
        }
        let freshRoom: Room;
        try { freshRoom = this.o.store.get(roomId); } catch { return false; }
        const matchesExpected = !seat.remote.pendingSessionId || curT.agentSessionId === seat.remote.pendingSessionId;
        const agentMismatch = Boolean(seat.was?.agent && curT.harness !== seat.was.agent);
        if (agentMismatch || !matchesExpected || this.sessionOwnedByOtherSeat(freshRoom, seat, peer.fingerprint, curT.agentSessionId, curT.harness)) {
          this.noteRemoteState(peer, seat.member, seat.remote.leaseEpoch, "exited");
          this.o.changed?.(roomId);
          return false;
        }
        this.o.store.rememberRemote(roomId, seat.handle, {}, curT.agentSessionId, { member: seat.member, leaseEpoch: seat.remote.leaseEpoch });
        this.peerObservedEpochs.delete(epochKey);
        this.noteRemoteState(peer, seat.member, seat.remote.leaseEpoch, stateOf(curT.status));
        this.o.changed?.(roomId);
        return true;
      };

      const roomIds = [...new Set(
        this.o.store.remoteSeats()
          .filter(({ seat }) => safeEqual(seat.remote.peerFingerprint, peer.fingerprint))
          .map(({ room }) => room.id),
      )];
      let moved = 0;
      const needsPostBindConfirm: { readonly roomId: string; readonly member: string; readonly leaseEpoch: number }[] = [];
      for (const roomId of roomIds) {
        if (this.closed) break;
        let room: Room;
        try { room = this.o.store.get(roomId); } catch { continue; }
        const allPeerSeats = room.seats.filter((s): s is Seat & { readonly remote: SeatRemote } =>
          s.kind === "session" && Boolean(s.remote) && safeEqual(s.remote!.peerFingerprint, peer.fingerprint),
        );
        const activeSeats = allPeerSeats.filter((s) => s.left === undefined);
        // Confirm any already-unconfirmed seat whose leaseEpoch is proven active on the peer (#8326, #8333).
        for (const s of activeSeats) {
          if (this.isSeatUnconfirmed(s)) verifyUnconfirmedSeat(roomId, s, byId);
        }
        if (!alive.length) continue;
        try { room = this.o.store.get(roomId); } catch { continue; }
        const freshPeerSeats = room.seats.filter((s): s is Seat & { readonly remote: SeatRemote } =>
          s.kind === "session" && Boolean(s.remote) && safeEqual(s.remote!.peerFingerprint, peer.fingerprint),
        );
        const freshActiveSeats = freshPeerSeats.filter((s) => s.left === undefined);
        const taken = new Set(freshActiveSeats.map((s) => s.remote.terminal));
        const knownSessions = new Map(freshPeerSeats.map((s) => [
          s,
          (s.remote.pendingSessionId && !s.remote.sessionId
            ? [s.remote.pendingSessionId]
            : [s.remote.sessionId, s.remote.priorSessionId, byId.get(s.remote.terminal)?.agentSessionId]
          ).filter((x): x is string => Boolean(x)),
        ]));
        const waiting = new Set(freshActiveSeats.filter((s) => {
          if (this.remoteLiveState(s) !== "exited") return false;
          const oldT = byId.get(s.remote.terminal);
          // Never steal a seat whose original terminal is still alive (e.g. session swap #6090).
          return !oldT || oldT.status === "exited";
        }));
        // When `pendingSessionId` is set (old-peer auto-rebind awaiting confirmation), ONLY `pendingSessionId` may be
        // used as the follow source — NEVER adopt an unverified mismatched exited terminal's `agentSessionId` (#8344)!
        // Otherwise preserve `#8329 ①` order: `sessionId → exited.agentSessionId → priorSessionId`.
        const sidOf = (s: Seat & { readonly remote: SeatRemote }): string | null => {
          if (s.remote.pendingSessionId && !s.remote.sessionId) return s.remote.pendingSessionId;
          return s.remote.sessionId ?? byId.get(s.remote.terminal)?.agentSessionId ?? s.remote.priorSessionId ?? null;
        };
        const sidAllowed = (s: Seat & { readonly remote: SeatRemote }, sid: string | null): sid is string =>
          Boolean(sid) && !this.sessionOwnedByOtherSeat(room, s, peer.fingerprint, sid!, s.was?.agent);
        const free = (s: Seat & { readonly remote: SeatRemote }): PeerListTerm[] =>
          alive.filter((t) => !taken.has(t.id) && t.id !== s.remote.terminal && (!s.was?.agent || t.harness === s.was.agent));
        const others = (seat: Seat & { readonly remote: SeatRemote }, t: PeerListTerm, sid: string | null): boolean =>
          Boolean(sid) && sid !== seat.remote.sessionId && sid !== seat.remote.priorSessionId && freshPeerSeats.some((s) => s !== seat && (!s.was?.agent || s.was.agent === t.harness) && (knownSessions.get(s)?.includes(sid!) ?? false));
        const plan: { readonly seat: Seat & { readonly remote: SeatRemote }; readonly to: PeerListTerm; readonly wantedSid: string }[] = [];
        const pick = (seat: Seat & { readonly remote: SeatRemote }, to: PeerListTerm | undefined, wantedSid: string): void => {
          if (!to) return;
          waiting.delete(seat);
          taken.add(to.id);
          if (to.agentSessionId) knownSessions.get(seat)!.push(to.agentSessionId);
          plan.push({ seat, to, wantedSid });
        };
        for (const s of [...waiting]) {
          const sid = sidOf(s);
          if (sidAllowed(s, sid)) pick(s, free(s).find((t) => t.agentSessionId === sid && !others(s, t, t.agentSessionId)), sid);
        }
        for (const s of [...waiting]) {
          const sid = sidOf(s);
          if (sidAllowed(s, sid)) {
            // Old peers do not report `sessionId` in `/reconcile`, so wait until a `resumedFrom` candidate exposes its
            // real `agentSessionId` before rebinding — avoiding both permanent `session_unconfirmed` lock and departed-seat hijack (#8326).
            pick(s, free(s).find((t) => t.resumedFrom === sid && !t.forked && Boolean(t.agentSessionId) && !others(s, t, t.agentSessionId)), sid);
          }
        }
        for (const { seat, to } of plan) {
          if (this.closed || !to.agentSessionId) break;
          let freshSeat: (Seat & { readonly remote: SeatRemote }) | undefined;
          try {
            freshSeat = this.o.store.get(roomId).seats.find((s) => s.member === seat.member && s.left === undefined && s.remote?.leaseEpoch === seat.remote.leaseEpoch) as (Seat & { readonly remote: SeatRemote }) | undefined;
          } catch { continue; }
          if (!freshSeat || this.remoteLiveState(freshSeat) !== "exited") continue;
          const was: SeatWas = {
            agent: to.harness,
            name: to.name,
            cwd: to.cwd || seat.was?.cwd || "",
            model: to.model,
            profile: to.profile?.name ?? null,
            ...(to.profile?.color ? { color: to.profile.color } : {}),
          };
          const cardPatch: Partial<SeatCard> = {
            ...was,
            mode: to.mode,
            ...(to.effort ? { effort: to.effort } : {}),
            ...(to.profile ? { profileId: to.profile.id } : {}),
            ...(to.sets ? { sets: true } : {}),
          };
          const nextState = stateOf(to.status);
          try {
            // Scoped strictly to `roomId` (`siblings: false`) and initialized with `pendingSessionId` (unconfirmed) so
            // an old peer that ignores `expectedSessionId` and omits `sessionId` from `/bind` cannot receive deliveries
            // or execute RPCs until a fresh post-bind `GET /terminals` verifies the terminal still holds the exact
            // expected session ID (#8311 ③, #8333)!
            const rebound = await this.rebindRemoteSeat(roomId, freshSeat.handle, {
              terminal: to.id,
              was,
              cardPatch,
              sessionId: null,
              priorSessionId: null,
              pendingSessionId: to.agentSessionId,
              expectedSessionId: to.agentSessionId,
              state: nextState,
              siblings: false,
            });
            moved++;
            if (rebound.remote.pendingSessionId && !rebound.remote.sessionId && this.peerObservedEpochs.has(this.seatKey(roomId, rebound.member, rebound.remote.leaseEpoch))) {
              needsPostBindConfirm.push({ roomId, member: rebound.member, leaseEpoch: rebound.remote.leaseEpoch });
            }
          } catch { /* conflict or peer unavailable */ }
        }
      }
      // Fresh post-bind `GET /terminals` confirmation for any old-peer rebinds whose `/bind` returned 200 without `sessionId` (#8333).
      if (needsPostBindConfirm.length > 0 && !this.closed) {
        const confirmTerms = await this.fetchPeerTerminals(peer).catch(() => null);
        if (confirmTerms) {
          const confirmById = new Map(confirmTerms.map((t) => [t.id, t]));
          for (const item of needsPostBindConfirm) {
            if (this.closed) break;
            let liveSeat: (Seat & { readonly remote: SeatRemote }) | undefined;
            try {
              liveSeat = this.o.store.get(item.roomId).seats.find((s) =>
                s.member === item.member
                && s.left === undefined
                && s.remote
                && safeEqual(s.remote.peerFingerprint, peer.fingerprint)
                && s.remote.leaseEpoch === item.leaseEpoch,
              ) as (Seat & { readonly remote: SeatRemote }) | undefined;
            } catch { liveSeat = undefined; }
            if (liveSeat && liveSeat.remote.pendingSessionId && !liveSeat.remote.sessionId) {
              verifyUnconfirmedSeat(item.roomId, liveSeat, confirmById);
            }
          }
        }
      }
      return moved;
    } finally {
      this.inFlightHostFollow.delete(peer.fingerprint);
    }
  }

  /** On-demand sync manifest `GET /rooms/federation/:roomId/manifest` with real SHA-256 + `revision` + `complete`. */
  handleManifest(caller: RemoteCaller | null, roomId: string, member: string, leaseEpoch: number, scope: "record" | "files" | "all"): { readonly status: number; readonly body: Record<string, unknown> } {
    const peer = resolveCallerPeer(caller, this.o.book);
    if (!peer || !caller) return { status: 403, body: { ok: false, error: "unpaired_peer" } };
    let room: Room;
    try {
      const active = this.activeRemoteSeat(roomId, member, leaseEpoch, peer);
      if (this.isSeatUnconfirmed(active.seat)) {
        throw new FederationError(409, "session_unconfirmed");
      }
      room = active.room;
    } catch (err) {
      return this.staleOrErrorResponse(errorStatus(err), (err as Error).message, roomId, member, leaseEpoch, peer);
    }

    const entries: ManifestEntry[] = [];
    let complete = true;

    if (scope === "record" || scope === "all") {
      const recDir = this.o.store.recordDir(roomId);
      if (existsSync(recDir)) {
        for (const name of readdirSync(recDir).sort()) {
          if (name.startsWith(".")) continue;
          const full = join(recDir, name);
          try {
            const st = lstatSync(full);
            if (!st.isFile() || st.isSymbolicLink() || st.size > MAX_PUT) continue;
            entries.push({ relPath: name, kind: "record", size: st.size, sha256: sha256Hex(readFileSync(full)) });
          } catch { /* unreadable */ }
        }
      }
    }

    if (scope === "files" || scope === "all") {
      const listed = this.o.store.files(roomId);
      if (listed.more) complete = false;
      const folder = this.o.store.folderPath(roomId);
      for (const f of listed.files) {
        try {
          const hit = this.o.store.fileAt(roomId, f.path);
          if (this.o.protected && isRoomAttachmentDenied(hit.real, folder, this.o.protected)) continue;
          if (hit.size > MAX_PUT) continue;
          entries.push({ relPath: f.path, kind: "file", size: hit.size, sha256: sha256Hex(readFileSync(hit.real)) });
        } catch { /* disappeared or unsafe */ }
      }
    }

    const body: ManifestResponse = {
      ok: true,
      revision: room.contentRev ?? 0,
      clearedSeq: room.cleared?.seq ?? 0,
      complete,
      entries,
    };
    return { status: 200, body: body as unknown as Record<string, unknown> };
  }

  /** On-demand single-file download `GET /rooms/federation/:roomId/blob` enforcing FileScope + isRoomAttachmentDenied. */
  handleBlob(caller: RemoteCaller | null, roomId: string, member: string, leaseEpoch: number, scope: "record" | "file" | "attachment", reqPath: string): { readonly status: number; readonly body: Buffer; readonly headers?: Record<string, string>; readonly error?: string; readonly errorBody?: Record<string, unknown> } {
    const peer = resolveCallerPeer(caller, this.o.book);
    if (!peer || !caller) return { status: 403, body: Buffer.alloc(0), error: "unpaired_peer" };
    let room: Room;
    try {
      const active = this.activeRemoteSeat(roomId, member, leaseEpoch, peer);
      if (this.isSeatUnconfirmed(active.seat)) {
        throw new FederationError(409, "session_unconfirmed");
      }
      room = active.room;
    } catch (err) {
      const code = errorStatus(err);
      const upgraded = code === 410 ? this.supersededUpgradeBody(roomId, member, leaseEpoch, peer) : null;
      return {
        status: code,
        body: upgraded ? Buffer.from(JSON.stringify(upgraded)) : Buffer.alloc(0),
        error: (err as Error).message,
        ...(upgraded ? { errorBody: upgraded } : {}),
      };
    }

    const folder = this.o.store.folderPath(roomId);
    let realPath: string;
    try {
      if (scope === "record") {
        if (!reqPath || reqPath.includes("/") || reqPath.includes("\\") || reqPath.startsWith(".") || reqPath === "..") {
          return { status: 400, body: Buffer.alloc(0), error: "invalid_record_path" };
        }
        const recDir = this.o.store.recordDir(roomId);
        const candidate = join(recDir, reqPath);
        const st = lstatSync(candidate);
        if (!st.isFile() || st.isSymbolicLink()) return { status: 404, body: Buffer.alloc(0), error: "not_found" };
        const realDir = realpathSync(recDir);
        const realFile = realpathSync(candidate);
        if (!realFile.startsWith(realDir + sep)) return { status: 403, body: Buffer.alloc(0), error: "forbidden" };
        realPath = realFile;
      } else if (scope === "file") {
        const hit = this.o.store.fileAt(roomId, reqPath);
        if (this.o.protected && isRoomAttachmentDenied(hit.real, folder, this.o.protected)) {
          return { status: 403, body: Buffer.alloc(0), error: "protected_path" };
        }
        realPath = hit.real;
      } else {
        // External attachment referenced in a message: enforce isRoomAttachmentDenied + FileScope/files-off!
        if (this.o.protected && isRoomAttachmentDenied(reqPath, folder, this.o.protected)) {
          return { status: 403, body: Buffer.alloc(0), error: "protected_path" };
        }
        const hit = this.o.store.attachedAt(roomId, reqPath);
        if (!hit) return { status: 404, body: Buffer.alloc(0), error: "not_attached" };
        const insideShared = realpathSync(hit.real).startsWith(realpathSync(this.o.store.folder(roomId)) + sep);
        if (!insideShared && this.o.allowExternalAttachment && !this.o.allowExternalAttachment(hit.real, caller)) {
          return { status: 403, body: Buffer.alloc(0), error: "file_scope_denied" };
        }
        realPath = hit.real;
      }
    } catch {
      return { status: 404, body: Buffer.alloc(0), error: "not_found" };
    }

    const st = statSync(realPath);
    if (st.size > MAX_PUT) return { status: 413, body: Buffer.alloc(0), error: "too_large" };
    const data = readFileSync(realPath);
    return {
      status: 200,
      body: data,
      headers: {
        "x-content-sha256": sha256Hex(data),
        "x-room-revision": String(room.contentRev ?? 0),
        "content-type": "application/octet-stream",
      },
    };
  }

  /** Lease-scoped attachment upload `PUT /rooms/federation/:roomId/upload` from peer B into host shared folder. */
  handleUpload(caller: RemoteCaller | null, roomId: string, member: string, leaseEpoch: number, uploadId: string, filename: string, bytes: Buffer): { readonly status: number; readonly body: Record<string, unknown> } {
    const peer = resolveCallerPeer(caller, this.o.book);
    if (!peer) return { status: 403, body: { ok: false, error: "unpaired_peer" } };
    if (!SAFE_ID.test(uploadId)) return { status: 400, body: { ok: false, error: "invalid_upload_id" } };
    if (bytes.length > MAX_PUT) return { status: 413, body: { ok: false, error: "too_large" } };
    try {
      return this.o.store.txRoom(roomId, () => {
        const { seat } = this.activeRemoteSeat(roomId, member, leaseEpoch, peer);
        if (this.isSeatUnconfirmed(seat)) {
          throw new FederationError(409, "session_unconfirmed");
        }
        const db = this.o.store.federationDb;
        const sha = sha256Hex(bytes);
        const existing = db.federationUpload(roomId, member, leaseEpoch, uploadId);
        if (existing) {
          if (existing.sha256 !== sha) return { status: 409, body: { ok: false, error: "upload_id_payload_mismatch", uploadId } };
          return { status: 200, body: { ok: true, uploadId, relPath: existing.rel_path, sha256: existing.sha256, size: existing.size } };
        }
        const safeName = basename(filename || "upload.bin").replace(/[^a-zA-Z0-9._-]/g, "_") || "upload.bin";
        const put = this.o.store.putFile(roomId, safeName, bytes);
        db.putFederationUpload({
          room_id: roomId, member, lease_epoch: leaseEpoch, upload_id: uploadId,
          rel_path: put.name, abs_path: put.path, sha256: sha, size: bytes.length, created_at: this.now(),
        });
        return { status: 200, body: { ok: true, uploadId, relPath: put.name, sha256: sha, size: bytes.length } };
      });
    } catch (err) {
      return this.staleOrErrorResponse(errorStatus(err), (err as Error).message, roomId, member, leaseEpoch, peer);
    }
  }
}

// ============================================================================
// PEER NODE (B): durable inbox, shared terminal arbiter, isolated room mirror
// ============================================================================

export type RemoteBinding = {
  readonly key: string;              // `${hostFingerprint}:${roomId}:${member}`
  readonly hostNodeId: string;       // Peer.id on B (cert-derived lowercase hex)
  readonly hostFingerprint: string;  // Full 64-char SHA-256 fingerprint of Host A
  readonly hostName: string;
  readonly roomId: string;
  readonly roomName: string;
  readonly member: string;
  readonly handle: string;
  readonly leaseEpoch: number;
  readonly terminal: string;
  agent?: string;                    // Captured agent harness so remote session follow never crosses harnesses (#8300)
  sessionId?: string;                // Captured terminal session ID so arbiter verifies target identity (pinned on first observation if null at bind; #6098)
  priorSessionId?: string;           // Temporary follow-only fallback when upgraded onto a resumed terminal before its own sessionId arrives (cleared once sessionId pins; NEVER used by verifyTerminalIdentity; #8300)
  pendingSessionId?: string;         // Host-expected session ID from an unconfirmed old-peer fallback rebind; sole follow source once old terminal exits (#8351)
  sessionPendingHostApproval?: true; // Set on unpinned `resumedFrom` follow until Host A verifies the first observed sessionId does not belong to another/departed member (#8317 ②)
  readonly boundAt: number;
  lastLeaseVerifiedAt: number;
  contentRev: number;
  deleteRev?: number;
  clearedSeq: number;
};

export type PeerInboxPhase = "accepted" | "handing" | "handed" | "uncertain" | "settled";

export type PeerInboxEntry = {
  readonly deliveryId: string;
  readonly payloadHash: string;
  readonly seqs: readonly number[];
  readonly text: string;
  readonly mode: string;
  contentRev: number;
  readonly receivedAt: number;
  phase: PeerInboxPhase;
  ackSent: boolean;
};

export type PendingUnreadRead = {
  readonly key: string;              // `${bindingKey}:${leaseEpoch}`
  readonly bindingKey: string;
  readonly leaseEpoch: number;
  readonly opId: string;
  readonly opSeq: number;
  readonly clearedSeqAtStart: number;
};

function isDefaultUnreadRead(tool: string, args: Record<string, unknown>): boolean {
  if (tool !== "room_read") return false;
  if (args.all === true) return false;
  for (const k of ["seq", "search", "task", "before", "after", "from", "since", "until", "replies", "topic"]) {
    const v = args[k];
    if (v !== undefined && v !== null && v !== "") return false;
  }
  return true;
}

/** Shared per-terminal delivery arbiter (#6074): serializes local + remote deliveries for one terminal and verifies
 *  that the target terminal (and optional sessionId) is still alive and matching before handing off. */
export class TerminalDeliveryArbiter {
  private readonly locks = new Map<string, Promise<void>>();

  async run<T>(terminal: string, fn: () => Promise<T>): Promise<T> {
    const prev = this.locks.get(terminal) ?? Promise.resolve();
    let release!: () => void;
    const next = new Promise<void>((r) => { release = r; });
    const tail = prev.then(() => next);
    this.locks.set(terminal, tail);
    await prev;
    try {
      return await fn();
    } finally {
      release();
      if (this.locks.get(terminal) === tail) this.locks.delete(terminal);
    }
  }
}

export type PendingTurnEnd = {
  readonly bindingKey: string;
  readonly hostFingerprint: string;
  readonly hostNodeId: string;
  readonly roomId: string;
  readonly member: string;
  readonly leaseEpoch: number;
  readonly opId: string;
  readonly opSeq: number;
  readonly deliveryIds: readonly string[];
};

export type PeerTerminalInfo = {
  readonly agent?: string;
  readonly state: SeatLive["state"];
  readonly sessionId?: string | null;
  readonly resumedFrom?: string | null;
  readonly forked?: boolean;
  readonly attachedBg?: boolean;
  readonly compacting?: boolean;
  readonly failed?: RemoteSeatFailed | null;
  readonly retrying?: RemoteSeatRetrying | null;
  readonly asks?: RemoteSeatAsk | null;
  readonly sayBlocked?: string | null;
  readonly card?: SeatCard | null;
};

export type PeerTerminalSnapshot = PeerTerminalInfo & { readonly id: string };

export type FederationPeerOptions = {
  readonly home: string;
  readonly book: NodeBook;
  readonly transport: PeerTransport;
  readonly arbiter: TerminalDeliveryArbiter;
  readonly protected?: ProtectedPaths;
  /** Checks whether local terminal `terminal` is alive and returns its live state + optional sessionId & rich card/status. */
  readonly terminalInfo: (terminal: string) => PeerTerminalInfo | null;
  /** Lists all local terminals on this peer so ended remote bindings can automatically follow resumed sessions (#8300). */
  readonly listTerminals?: () => readonly PeerTerminalSnapshot[];
  /** Hands a delivery prompt to the local terminal (`true` = handed to waiter/hook/PTY, `false` = busy/refused). */
  readonly handoffToTerminal: (terminal: string, text: string, mode: string) => Promise<boolean>;
  /** Raw turn owner of a local terminal (`"remote:<bindingKey>"`, local `roomId`, `null` for user, or `undefined`; #6229). */
  readonly activeOwnerOf?: (terminal: string) => string | null | undefined;
  /** Invoked when a remote delivery is handed off to `terminal`, attributing the turn to `bindingKey` (#6229). */
  readonly onHandoff?: (terminal: string, bindingKey: string) => void;
  /** Reads a local terminal's screen for remote room stage (`GET /rooms/federation/terminal-screen`; #6229). */
  readonly terminalScreen?: (terminal: string) => { readonly rows: readonly string[]; readonly cols: number; readonly status: string } | null;
  /** Lists a local terminal's browser tabs for remote room stage (`GET /rooms/federation/terminal-browser`; #6229). */
  readonly terminalBrowser?: (terminal: string) => { readonly browser: string | null; readonly tabs: readonly { readonly id: string; readonly title: string; readonly url: string }[] } | null;
  readonly now?: () => number;
  readonly leaseVerifyMs?: number;
};

export class FederationPeer {
  private readonly stateDir: string;
  private readonly inboxDir: string;
  private readonly mirrorRoot: string;
  private readonly now: () => number;
  private readonly leaseVerifyMs: number;
  private bindings = new Map<string, RemoteBinding>();
  /** Monotonic revoked epochs keyed by `${hostFingerprint}:${roomId}:${terminal}` and `${hostFingerprint}:${roomId}:${member}`. */
  private revoked = new Map<string, number>();
  /** Monotonic per-binding `opSeq` counter persisted in `opseq.json`. */
  private opSeqs = new Map<string, number>();
  /** Durable pending turn-end queue persisted in `turn-ends.json` so offline Stops survive restart & reconnect (#6089). */
  private pendingTurnEnds: PendingTurnEnd[] = [];
  private readonly inFlightTurnEnds = new Set<string>();
  /** Durable unconfirmed default-unread `room_read` opIds persisted in `pending-reads.json` (#6093, #6103). */
  private pendingReads: PendingUnreadRead[] = [];
  /** In-flight unread `opId`s so concurrent default reads never collide (#6103). */
  private readonly inFlightUnreadOps = new Set<string>();
  /** Per-(binding, leaseEpoch, clearedSeq) mutex serializing concurrent default-unread reads without deadlocking across clears (#6109). */
  private readonly unreadReadLocks = new Map<string, Promise<void>>();
  /** Per-room mirror generation & revision guards to reject stale downloads / prevent resurrecting cleaned mirrors. */
  private readonly mirrorGen = new Map<string, number>();
  private readonly mirrorRev = new Map<string, number>();
  /** Per-room sync mutex (#6082): serializes all mirror sync scopes (`all`, `record`, `files`) on the same
   *  `(hostFingerprint, roomId)` so overlapping syncs at the same `contentRev` never overwrite a newer file! */
  private readonly mirrorLocks = new Map<string, Promise<void>>();

  constructor(private readonly o: FederationPeerOptions) {
    this.now = o.now ?? Date.now;
    this.leaseVerifyMs = o.leaseVerifyMs ?? LEASE_VERIFY_MS;
    this.stateDir = join(o.home, "rooms", FEDERATION_STATE_DIR);
    this.inboxDir = join(this.stateDir, "inbox");
    this.mirrorRoot = join(o.home, "remote-rooms");
    mkdirSync(this.inboxDir, { recursive: true, mode: 0o700 });
    chmodSync(this.stateDir, 0o700);
    this.loadState();
    this.recoverInboxOnStartup();
  }

  private bindingsFile(): string { return join(this.stateDir, "bindings.json"); }
  private revokedFile(): string { return join(this.stateDir, "revoked.json"); }
  private opSeqFile(): string { return join(this.stateDir, "opseq.json"); }
  private turnEndsFile(): string { return join(this.stateDir, "turn-ends.json"); }
  private pendingReadsFile(): string { return join(this.stateDir, "pending-reads.json"); }
  /** Epoch-scoped inbox file (#6080): a higher leaseEpoch NEVER inherits a previous epoch's queued deliveries. */
  private inboxFile(bindingKey: string, leaseEpoch: number): string {
    return join(this.inboxDir, `${sha256Hex(`${bindingKey}:${leaseEpoch}`).slice(0, 32)}.json`);
  }

  private roomMirrorKey(hostFingerprint: string, roomId: string): string {
    return `${hostFingerprint}:${roomId}`;
  }

  /** Isolated per-host, per-room mirror root: `<home>/remote-rooms/<hostNodeId>/<roomId>`. */
  mirrorDir(hostNodeId: string, roomId: string): string {
    if (!SAFE_ID.test(hostNodeId) || !SAFE_ID.test(roomId)) throw new RoomError(400, "invalid_mirror_id");
    return join(this.mirrorRoot, hostNodeId, roomId);
  }

  private loadState(): void {
    const rawBindings = readJsonOr<RemoteBinding[]>(this.bindingsFile(), []);
    this.bindings = new Map(rawBindings.filter((b) => b && typeof b.key === "string").map((b) => [b.key, b]));
    const rawRevoked = readJsonOr<Record<string, number>>(this.revokedFile(), {});
    this.revoked = new Map(Object.entries(rawRevoked).filter(([, v]) => typeof v === "number"));
    const rawSeqs = readJsonOr<Record<string, number>>(this.opSeqFile(), {});
    this.opSeqs = new Map(Object.entries(rawSeqs).filter(([, v]) => typeof v === "number"));
    const rawTe = readJsonOr<PendingTurnEnd[]>(this.turnEndsFile(), []);
    this.pendingTurnEnds = Array.isArray(rawTe) ? rawTe.filter((x) => x && typeof x.opId === "string" && Array.isArray(x.deliveryIds)) : [];
    const rawPr = readJsonOr<PendingUnreadRead[]>(this.pendingReadsFile(), []);
    this.pendingReads = (Array.isArray(rawPr) ? rawPr : [])
      .filter((x) => x && typeof x.key === "string" && typeof x.opId === "string");
  }

  private saveBindings(): void { atomicWriteJson(this.bindingsFile(), [...this.bindings.values()]); }
  private saveRevoked(): void { atomicWriteJson(this.revokedFile(), Object.fromEntries(this.revoked)); }
  private saveOpSeqs(): void { atomicWriteJson(this.opSeqFile(), Object.fromEntries(this.opSeqs)); }
  private saveTurnEnds(): void { atomicWriteJson(this.turnEndsFile(), this.pendingTurnEnds); }
  private savePendingReads(): void { atomicWriteJson(this.pendingReadsFile(), this.pendingReads); }

  private pendingReadKey(bindingKey: string, leaseEpoch: number): string {
    return `${bindingKey}:${leaseEpoch}`;
  }

  private clearPendingRead(slotKey: string, expectedOpId: string): void {
    const before = this.pendingReads.length;
    this.pendingReads = this.pendingReads.filter((p) => !(p.key === slotKey && p.opId === expectedOpId));
    if (this.pendingReads.length !== before) this.savePendingReads();
  }

  /** Advances a binding's known `clearedSeq`, scrubbing cleared inbox entries, pending unread ops, and stale attachment copies. */
  private advanceClearedSeq(binding: RemoteBinding, newClearedSeq: number): void {
    if (newClearedSeq <= binding.clearedSeq) return;
    binding.clearedSeq = newClearedSeq;
    const curInbox = this.loadInbox(binding.key, binding.leaseEpoch);
    const kept = curInbox.filter((e) => !e.seqs.every((s) => s <= newClearedSeq));
    if (kept.length !== curInbox.length) this.saveInbox(binding.key, binding.leaseEpoch, kept);
    const slotKey = this.pendingReadKey(binding.key, binding.leaseEpoch);
    const beforePr = this.pendingReads.length;
    this.pendingReads = this.pendingReads.filter((p) => !(p.key === slotKey && newClearedSeq > p.clearedSeqAtStart));
    if (this.pendingReads.length !== beforePr) this.savePendingReads();
    if (SAFE_ID.test(binding.hostNodeId) && SAFE_ID.test(binding.roomId)) {
      try { rmSync(join(this.mirrorDir(binding.hostNodeId, binding.roomId), "attachments"), { recursive: true, force: true }); } catch { /* absent */ }
    }
  }

  /** Verifies that the local terminal behind `binding` is alive AND still running the same captured sessionId (#6090).
   *  If `sessionId` was null at bind time, permanently pins & persists the first observed non-empty `sessionId` (#6098).
   *  While `sessionPendingHostApproval` is set on an unpinned `resumedFrom` follow, refuses handoff/RPC until Host A
   *  confirms the first observed `sessionId` does not belong to another/departed seat (#8317 ②). */
  private verifyTerminalIdentity(binding: RemoteBinding): boolean {
    const info = this.o.terminalInfo(binding.terminal);
    if (!info || info.state === "exited" || info.state === "signed_out") return false;
    let dirty = false;
    const observedAgent = info.agent ?? info.card?.agent;
    if (!binding.agent && observedAgent) {
      binding.agent = observedAgent;
      dirty = true;
    }
    if (binding.sessionId) {
      if (dirty) this.saveBindings();
      if (binding.sessionPendingHostApproval) return false;
      return info.sessionId === binding.sessionId;
    }
    if (info.sessionId) {
      binding.sessionId = info.sessionId;
      delete binding.priorSessionId;
      dirty = true;
    }
    if (dirty) this.saveBindings();
    if (binding.sessionPendingHostApproval) return false;
    return true;
  }

  private liveDetailOf(binding: RemoteBinding, terminalId: string, info: PeerTerminalInfo): RemoteSeatLiveDetail {
    const owner = this.o.activeOwnerOf?.(terminalId);
    const elsewhere = owner !== undefined && owner !== `remote:${binding.key}`;
    return {
      state: info.state,
      elsewhere,
      ...(info.compacting !== undefined ? { compacting: elsewhere ? false : info.compacting } : {}),
      ...(info.failed !== undefined ? { failed: elsewhere ? null : info.failed } : {}),
      ...(info.retrying !== undefined ? { retrying: elsewhere ? null : info.retrying } : {}),
      ...(info.asks !== undefined ? { asks: elsewhere ? null : info.asks } : {}),
      // While idle, `sayBlocked` (e.g. unsent draft or `/model` picker) blocks delivery from every room; only suppress
      // waiting-state `sayBlocked` (e.g. agyRating) when `elsewhere === true` (#6229).
      ...(info.sayBlocked !== undefined ? { sayBlocked: elsewhere && info.state !== "idle" ? null : info.sayBlocked } : {}),
      ...(info.card !== undefined ? { card: info.card } : {}),
    };
  }

  /** Computes the real local terminal state + rich live metadata + `elsewhere` to report during reconcile heartbeats (#6099, #6229),
   *  pinning first observed non-empty `sessionId` even if no tool call has fired yet (#6109). */
  private reportedSeatDetail(binding: RemoteBinding): RemoteSeatLiveDetail {
    const info = this.o.terminalInfo(binding.terminal);
    if (!info) return { state: "exited", elsewhere: false };
    let dirty = false;
    const observedAgent = info.agent ?? info.card?.agent;
    if (!binding.agent && observedAgent) {
      binding.agent = observedAgent;
      dirty = true;
    }
    if (info.state === "exited" || info.state === "signed_out") {
      // Pin first observed `sessionId` even if the terminal acquired its session and exited before the first reconcile
      // so the seat can still follow when resumed (#8313 ①); never overwrite an already-pinned `binding.sessionId`!
      if (info.state === "exited" && !binding.sessionId && info.sessionId) {
        binding.sessionId = info.sessionId;
        delete binding.priorSessionId;
        dirty = true;
      }
      if (dirty) this.saveBindings();
      return { state: info.state, elsewhere: false };
    }
    if (binding.sessionId) {
      if (dirty) this.saveBindings();
      if (info.sessionId !== binding.sessionId) return { state: "exited", elsewhere: false };
    } else if (info.sessionId) {
      binding.sessionId = info.sessionId;
      delete binding.priorSessionId;
      dirty = true;
    }
    if (dirty) this.saveBindings();
    return this.liveDetailOf(binding, binding.terminal, info);
  }

  /** Updates persisted session IDs on active bindings when a local session is re-identified (e.g. compact/transfer; #8300). */
  onSessionReidentified(agent: string, from: string, to: string): void {
    if (!from || !to || from === to) return;
    let dirty = false;
    for (const b of this.bindings.values()) {
      if (b.agent && b.agent !== agent) continue;
      if (b.sessionPendingHostApproval) continue;
      if (b.sessionId === from) {
        b.sessionId = to;
        delete b.priorSessionId;
        dirty = true;
      } else if (b.priorSessionId === from) {
        b.priorSessionId = to;
        dirty = true;
      }
    }
    if (dirty) this.saveBindings();
  }

  /** Finds live local terminal follow candidates for ended bindings of `hostFingerprint`, scoped per room and strictly
   *  matching local `rooms/follow.ts` rules: exact `sessionId` first, then non-forked `resumedFrom` not owned by any
   *  sibling binding, never stealing an alive terminal or `attachedBg` terminal (#8300). */
  private findFollowCandidatesForHost(hostFingerprint: string): Map<string, { readonly terminal: PeerTerminalSnapshot; readonly fromSessionId: string }> {
    const out = new Map<string, { readonly terminal: PeerTerminalSnapshot; readonly fromSessionId: string }>();
    if (!this.o.listTerminals) return out;
    const allTerms = this.o.listTerminals();
    const alive = allTerms.filter((t) => LIVE_FOLLOW_STATES.has(t.state) && !t.attachedBg);
    if (!alive.length) return out;

    const byRoom = new Map<string, RemoteBinding[]>();
    for (const b of this.bindings.values()) {
      if (!safeEqual(b.hostFingerprint, hostFingerprint)) continue;
      const list = byRoom.get(b.roomId) ?? [];
      list.push(b);
      byRoom.set(b.roomId, list);
    }

    const agentOf = (t: PeerTerminalInfo): string | null => t.agent ?? t.card?.agent ?? null;
    for (const roomBindings of byRoom.values()) {
      const taken = new Set<string>(roomBindings.map((b) => b.terminal));
      const knownSessions = new Map<RemoteBinding, string[]>(roomBindings.map((b) => [
        b,
        (b.pendingSessionId
          ? [b.pendingSessionId]
          : [b.sessionId, b.priorSessionId, this.o.terminalInfo(b.terminal)?.sessionId]
        ).filter((x): x is string => Boolean(x)),
      ]));
      const waiting = new Map<RemoteBinding, string>();
      for (const b of roomBindings) {
        const cur = this.o.terminalInfo(b.terminal);
        // Only follow once the previously bound terminal is gone or exited (never steal an alive session-swapped terminal; #6090).
        if (cur && cur.state !== "exited") continue;
        // When Host A holds an unconfirmed `pendingSessionId` (e.g. peer upgraded in-place after an old-peer mid-bind
        // swap), ONLY follow `b.pendingSessionId` once the old terminal is gone/exited (#8351); otherwise prefer
        // already-pinned `b.sessionId`, then exited terminal's `cur.sessionId`, then `b.priorSessionId` (#8313 ①, #8317 ①)!
        const sid = b.pendingSessionId
          ? b.pendingSessionId
          : (b.sessionId ?? cur?.sessionId ?? b.priorSessionId ?? (cur?.resumedFrom && !cur.forked ? cur.resumedFrom : undefined));
        if (!sid) continue;
        waiting.set(b, sid);
      }
      if (!waiting.size) continue;

      const matchesAgent = (b: RemoteBinding, t: PeerTerminalSnapshot): boolean => {
        if (!b.agent) return true;
        return agentOf(t) === b.agent;
      };
      const others = (b: RemoteBinding, t: PeerTerminalSnapshot, sid: string | null): boolean =>
        Boolean(sid) && roomBindings.some((s) => {
          if (s === b) return false;
          const ta = agentOf(t);
          if (s.agent && ta && s.agent !== ta) return false;
          return knownSessions.get(s)!.includes(sid!);
        });
      const free = (b: RemoteBinding): PeerTerminalSnapshot[] =>
        alive.filter((t) =>
          !taken.has(t.id)
          && matchesAgent(b, t)
          && !this.isRevoked(b.hostFingerprint, b.roomId, b.member, t.id, b.leaseEpoch + 1),
        );
      const claim = (b: RemoteBinding, to: PeerTerminalSnapshot | undefined, fromSessionId: string): void => {
        if (!to) return;
        waiting.delete(b);
        taken.add(to.id);
        if (to.sessionId) knownSessions.get(b)!.push(to.sessionId);
        out.set(b.key, { terminal: to, fromSessionId });
      };
      for (const [b, sid] of [...waiting]) {
        claim(b, free(b).find((t) => t.sessionId === sid), sid);
      }
      for (const [b, sid] of [...waiting]) {
        claim(b, free(b).find((t) => t.resumedFrom === sid && !t.forked && !others(b, t, t.sessionId ?? null)), sid);
      }
    }
    return out;
  }

  /** True when any active remote binding has a working/waiting/reconnecting terminal, pending inbox/turn-end work, or
   *  an ended binding with a live resumed follow candidate, allowing `daemon.ts` to reconcile every 5s (#6229, #8300). */
  hasActiveBindings(): boolean {
    if (this.pendingTurnEnds.length > 0) return true;
    const hostFps = new Set<string>();
    for (const b of this.bindings.values()) {
      hostFps.add(b.hostFingerprint);
      const info = this.o.terminalInfo(b.terminal);
      if (b.sessionPendingHostApproval && (b.sessionId || info?.sessionId)) return true;
      if (info && (info.state === "busy" || info.state === "waiting" || info.state === "reconnecting" || Boolean(info.asks) || Boolean(info.retrying))) {
        return true;
      }
      if (this.loadInbox(b.key, b.leaseEpoch).some((e) => e.phase !== "settled")) return true;
    }
    for (const fp of hostFps) {
      if (this.findFollowCandidatesForHost(fp).size > 0) return true;
    }
    return false;
  }

  /** Inbound `GET /rooms/federation/terminal-screen`: returns local terminal screen text for an active remote stage item (#6229). */
  handleTerminalScreen(caller: RemoteCaller | null, roomId: string, member: string, leaseEpoch: number): { readonly status: number; readonly body: Record<string, unknown> } {
    const hostPeer = resolveCallerPeer(caller, this.o.book);
    if (!hostPeer) return { status: 403, body: { ok: false, error: "unpaired_host" } };
    if (!roomId || !member || !Number.isSafeInteger(leaseEpoch) || leaseEpoch < 1) return { status: 400, body: { ok: false, error: "invalid_params" } };
    const binding = this.bindings.get(this.bindingKey(hostPeer.fingerprint, roomId, member));
    if (!binding || binding.leaseEpoch !== leaseEpoch) return { status: 410, body: { ok: false, error: "stale_seat_lease" } };
    if (!this.verifyTerminalIdentity(binding)) return { status: 200, body: { ok: true, rows: [], cols: 80, status: "exited" } };
    const screen = this.o.terminalScreen?.(binding.terminal);
    if (!screen) return { status: 200, body: { ok: true, rows: [], cols: 80, status: "exited" } };
    return { status: 200, body: { ok: true, rows: screen.rows, cols: screen.cols, status: screen.status } };
  }

  /** Inbound `GET /rooms/federation/terminal-browser`: returns local terminal's browser tabs for remote stage (#6229). */
  handleTerminalBrowser(caller: RemoteCaller | null, roomId: string, member: string, leaseEpoch: number): { readonly status: number; readonly body: Record<string, unknown> } {
    const hostPeer = resolveCallerPeer(caller, this.o.book);
    if (!hostPeer) return { status: 403, body: { ok: false, error: "unpaired_host" } };
    if (!roomId || !member || !Number.isSafeInteger(leaseEpoch) || leaseEpoch < 1) return { status: 400, body: { ok: false, error: "invalid_params" } };
    const binding = this.bindings.get(this.bindingKey(hostPeer.fingerprint, roomId, member));
    if (!binding || binding.leaseEpoch !== leaseEpoch) return { status: 410, body: { ok: false, error: "stale_seat_lease" } };
    if (!this.verifyTerminalIdentity(binding)) return { status: 200, body: { ok: true, browser: null, tabs: [] } };
    const found = this.o.terminalBrowser?.(binding.terminal) ?? null;
    return { status: 200, body: { ok: true, browser: found?.browser ?? null, tabs: found?.tabs ?? [] } };
  }

  /** Returns the mutually-paired host peer for `binding`, or null if unpaired or inbound pairing was revoked (#6090). */
  private activeHostPeer(binding: RemoteBinding): Peer | null {
    const peer = this.o.book.byFingerprint(binding.hostFingerprint);
    if (!peer || !peer.inbound) return null;
    return peer;
  }

  private loadInbox(bindingKey: string, leaseEpoch: number): PeerInboxEntry[] {
    return readJsonOr<PeerInboxEntry[]>(this.inboxFile(bindingKey, leaseEpoch), []);
  }

  private saveInbox(bindingKey: string, leaseEpoch: number, entries: readonly PeerInboxEntry[]): void {
    atomicWriteJson(this.inboxFile(bindingKey, leaseEpoch), entries);
  }

  /** Re-reads the active lease's inbox fresh from disk and updates ONLY `deliveryId` (#6080).
   *  Never clobbers entries appended concurrently across `await`, and never recreates an unbound inbox! */
  private mutateInboxEntry(bindingKey: string, expectedEpoch: number, deliveryId: string, mutate: (entry: PeerInboxEntry) => void): boolean {
    const live = this.bindings.get(bindingKey);
    if (!live || live.leaseEpoch !== expectedEpoch) return false;
    const entries = this.loadInbox(bindingKey, expectedEpoch);
    const target = entries.find((e) => e.deliveryId === deliveryId);
    if (!target) return false;
    mutate(target);
    this.saveInbox(bindingKey, expectedEpoch, entries);
    return true;
  }

  /** On daemon startup (#6069, #6072): scan ALL inbox entries — any entry interrupted in `handing` becomes
   *  `uncertain` (NEVER auto-retyped into a non-idempotent PTY!), `handed`/`uncertain` with `!ackSent` are queued for
   *  re-report to Host A, and `accepted` entries remain ready for guarded handoff. */
  private recoverInboxOnStartup(): void {
    for (const binding of this.bindings.values()) {
      const entries = this.loadInbox(binding.key, binding.leaseEpoch);
      let dirty = false;
      for (const e of entries) {
        if (e.phase === "handing") {
          e.phase = "uncertain";
          e.ackSent = false;
          dirty = true;
        }
      }
      if (dirty) this.saveInbox(binding.key, binding.leaseEpoch, entries);
    }
  }

  listBindings(terminal?: string): RemoteBinding[] {
    const all = [...this.bindings.values()];
    return terminal ? all.filter((b) => b.terminal === terminal) : all;
  }

  inboxOf(bindingKey: string): readonly PeerInboxEntry[] {
    const binding = this.bindings.get(bindingKey);
    if (!binding) return [];
    return this.loadInbox(bindingKey, binding.leaseEpoch);
  }

  private bindingKey(hostFingerprint: string, roomId: string, member: string): string {
    return `${hostFingerprint}:${roomId}:${member}`;
  }

  private revokedKeys(hostFingerprint: string, roomId: string, member: string, terminal: string): [string, string] {
    return [`${hostFingerprint}:${roomId}:m:${member}`, `${hostFingerprint}:${roomId}:t:${terminal}`];
  }

  private isRevoked(hostFingerprint: string, roomId: string, member: string, terminal: string, leaseEpoch: number): boolean {
    const [mk, tk] = this.revokedKeys(hostFingerprint, roomId, member, terminal);
    return (this.revoked.get(mk) ?? 0) >= leaseEpoch || (this.revoked.get(tk) ?? 0) >= leaseEpoch;
  }

  private recordRevoked(hostFingerprint: string, roomId: string, member: string, terminal: string | undefined, leaseEpoch: number): void {
    const mk = `${hostFingerprint}:${roomId}:m:${member}`;
    this.revoked.set(mk, Math.max(this.revoked.get(mk) ?? 0, leaseEpoch));
    if (terminal) {
      const tk = `${hostFingerprint}:${roomId}:t:${terminal}`;
      this.revoked.set(tk, Math.max(this.revoked.get(tk) ?? 0, leaseEpoch));
    }
    this.saveRevoked();
  }

  /** Inbound `POST /rooms/federation/bind` from Host A. Rejects stale/revoked epochs so delayed binds never resurrect. */
  handleBind(caller: RemoteCaller | null, body: Record<string, unknown>): { readonly status: number; readonly body: Record<string, unknown> } {
    const hostPeer = resolveCallerPeer(caller, this.o.book);
    if (!hostPeer) return { status: 403, body: { ok: false, error: "unpaired_host" } };
    const roomId = typeof body.roomId === "string" ? body.roomId : "";
    const roomName = typeof body.roomName === "string" ? body.roomName : roomId;
    const member = typeof body.member === "string" ? body.member : "";
    const handle = typeof body.handle === "string" ? body.handle : "";
    const leaseEpoch = typeof body.leaseEpoch === "number" && Number.isSafeInteger(body.leaseEpoch) ? body.leaseEpoch : 0;
    const terminal = typeof body.terminal === "string" ? body.terminal : "";
    const bodyAgent = typeof body.agent === "string" && body.agent ? body.agent.slice(0, 40) : undefined;
    const hostFingerprint = typeof body.hostFingerprint === "string" ? body.hostFingerprint : "";
    const contentRev = typeof body.contentRev === "number" ? body.contentRev : 0;

    if (!SAFE_ID.test(roomId) || !SAFE_ID.test(hostPeer.id) || !member || !handle || leaseEpoch < 1 || !terminal) {
      return { status: 400, body: { ok: false, error: "invalid_bind" } };
    }
    if (hostFingerprint && !safeEqual(hostFingerprint, hostPeer.fingerprint)) {
      return { status: 403, body: { ok: false, error: "fingerprint_mismatch" } };
    }
    if (this.isRevoked(hostPeer.fingerprint, roomId, member, terminal, leaseEpoch)) {
      return { status: 410, body: { ok: false, error: "revoked_lease_epoch" } };
    }
    const info = this.o.terminalInfo(terminal);
    if (!info || info.state === "exited" || info.state === "signed_out") {
      return { status: 409, body: { ok: false, error: "terminal_not_running" } };
    }
    const expectedSessionId = typeof body.expectedSessionId === "string" && body.expectedSessionId ? body.expectedSessionId : undefined;
    if (expectedSessionId && info.sessionId && info.sessionId !== expectedSessionId) {
      return { status: 409, body: { ok: false, error: "terminal_session_mismatch" } };
    }
    const resolvedAgent = info.agent ?? info.card?.agent ?? bodyAgent;

    const key = this.bindingKey(hostPeer.fingerprint, roomId, member);
    const existing = this.bindings.get(key);
    if (existing && existing.leaseEpoch > leaseEpoch) {
      return { status: 410, body: { ok: false, error: "stale_lease_epoch" } };
    }
    const now = this.now();
    // Same-lease duplicate bind (#6080): NEVER re-capture `sessionId` onto a later session!
    if (existing && existing.leaseEpoch === leaseEpoch) {
      if (existing.terminal !== terminal) {
        return { status: 409, body: { ok: false, error: "terminal_mismatch_for_lease" } };
      }
      existing.lastLeaseVerifiedAt = now;
      if (!existing.agent && resolvedAgent) existing.agent = resolvedAgent;
      if (contentRev > existing.contentRev) existing.contentRev = contentRev;
      this.saveBindings();
      const hbSeq = this.nextOpSeq(`__hb:${hostPeer.fingerprint}`);
      return { status: 200, body: { ok: true, member, leaseEpoch, terminal, hbSeq, ...(existing.sessionId ? { sessionId: existing.sessionId } : {}) } };
    }
    // Higher leaseEpoch supersedes previous epoch: remove old epoch's inbox, pending turn-ends & pending reads!
    if (existing && existing.leaseEpoch < leaseEpoch) {
      this.recordRevoked(hostPeer.fingerprint, roomId, member, existing.terminal, existing.leaseEpoch);
      try { rmSync(this.inboxFile(key, existing.leaseEpoch), { force: true }); } catch { /* absent */ }
      const beforeTe = this.pendingTurnEnds.length;
      this.pendingTurnEnds = this.pendingTurnEnds.filter((t) => !(t.bindingKey === key && t.leaseEpoch <= existing.leaseEpoch));
      if (this.pendingTurnEnds.length !== beforeTe) this.saveTurnEnds();
      const beforePr = this.pendingReads.length;
      this.pendingReads = this.pendingReads.filter((pr) => !(pr.bindingKey === key && pr.leaseEpoch <= existing.leaseEpoch));
      if (this.pendingReads.length !== beforePr) this.savePendingReads();
    }

    const bodyPriorSessionId = typeof body.priorSessionId === "string" && body.priorSessionId ? body.priorSessionId.slice(0, 200) : undefined;
    const pendingBindApproval = Boolean(bodyPriorSessionId && !expectedSessionId);
    const binding: RemoteBinding = {
      key,
      hostNodeId: hostPeer.id,
      hostFingerprint: hostPeer.fingerprint,
      hostName: hostPeer.name,
      roomId,
      roomName,
      member,
      handle,
      leaseEpoch,
      terminal,
      ...(resolvedAgent ? { agent: resolvedAgent } : {}),
      ...(info.sessionId ? { sessionId: info.sessionId } : (bodyPriorSessionId || (info.resumedFrom && !info.forked ? info.resumedFrom : undefined)) ? { priorSessionId: bodyPriorSessionId ?? info.resumedFrom! } : {}),
      ...(pendingBindApproval ? { sessionPendingHostApproval: true as const } : {}),
      boundAt: now,
      lastLeaseVerifiedAt: now,
      contentRev,
      clearedSeq: 0,
    };
    this.bindings.set(key, binding);
    this.saveBindings();
    const hbSeq = this.nextOpSeq(`__hb:${hostPeer.fingerprint}`);
    return { status: 200, body: { ok: true, member, leaseEpoch, terminal, hbSeq, ...(binding.sessionId ? { sessionId: binding.sessionId } : {}) } };
  }

  /** Inbound `POST /rooms/federation/unbind`: records revoked tombstone, clears ONLY this lease's inbox, and removes
   *  the shared mirror dir ONLY when the last binding on B for `(hostFingerprint, roomId)` leaves (#6074). */
  handleUnbind(caller: RemoteCaller | null, body: Record<string, unknown>): { readonly status: number; readonly body: Record<string, unknown> } {
    const hostPeer = resolveCallerPeer(caller, this.o.book);
    if (!hostPeer) return { status: 403, body: { ok: false, error: "unpaired_host" } };
    const roomId = typeof body.roomId === "string" ? body.roomId : "";
    const member = typeof body.member === "string" ? body.member : "";
    const leaseEpoch = typeof body.leaseEpoch === "number" && Number.isSafeInteger(body.leaseEpoch) ? body.leaseEpoch : 0;
    if (!SAFE_ID.test(roomId) || !member || leaseEpoch < 1) return { status: 400, body: { ok: false, error: "invalid_unbind" } };

    this.unbindLocal(hostPeer.fingerprint, hostPeer.id, roomId, member, leaseEpoch);
    return { status: 200, body: { ok: true, member, leaseEpoch } };
  }

  /** Authoritatively upgrades an active binding in-place to a strictly higher `leaseEpoch` confirmed by Host A,
   *  revoking & scrubbing the old epoch while pinning Host A's confirmed `sessionId` (never overwritten by a
   *  mid-flight session swap on `target.terminal`; #8309 ①②). */
  private upgradeBindingInPlace(
    b: RemoteBinding,
    target: {
      readonly leaseEpoch: number;
      readonly terminal: string;
      readonly roomName?: string;
      readonly handle?: string;
      readonly agent?: string;
      readonly sessionId?: string;
      readonly priorSessionId?: string;
      readonly pendingSessionId?: string;
      readonly contentRev?: number;
      readonly deleteRev?: number;
      readonly clearedSeq?: number;
    },
    opts: { readonly persist?: boolean } = {},
  ): RemoteBinding | null {
    if (target.leaseEpoch <= b.leaseEpoch || !SAFE_TERMINAL_ID.test(target.terminal)) return null;
    if (this.isRevoked(b.hostFingerprint, b.roomId, b.member, target.terminal, target.leaseEpoch)) return null;
    this.recordRevoked(b.hostFingerprint, b.roomId, b.member, b.terminal, b.leaseEpoch);
    try { rmSync(this.inboxFile(b.key, b.leaseEpoch), { force: true }); } catch { /* absent */ }
    const beforeTe = this.pendingTurnEnds.length;
    this.pendingTurnEnds = this.pendingTurnEnds.filter((t) => !(t.bindingKey === b.key && t.leaseEpoch <= b.leaseEpoch));
    if (this.pendingTurnEnds.length !== beforeTe) this.saveTurnEnds();
    const beforePr = this.pendingReads.length;
    this.pendingReads = this.pendingReads.filter((pr) => !(pr.bindingKey === b.key && pr.leaseEpoch <= b.leaseEpoch));
    if (this.pendingReads.length !== beforePr) this.savePendingReads();

    const tInfo = this.o.terminalInfo(target.terminal);
    const tAlive = Boolean(tInfo && tInfo.state !== "exited" && tInfo.state !== "signed_out");
    const { sessionId: _oldSid, priorSessionId: _oldPrior, pendingSessionId: _oldPending, sessionPendingHostApproval: _oldPend, ...baseB } = b;
    const nextAgent = target.agent || tInfo?.agent || tInfo?.card?.agent || b.agent;
    // Security (#8309 ①): if Host A confirmed a pinned `target.sessionId` for this epoch, ALWAYS pin it instead of
    // adopting a mid-flight swapped `tInfo.sessionId`! Only accept `tInfo.sessionId` when Host A left `sessionId`
    // unpinned (first-time `resumedFrom` before SessionStart or unpinned `Continue As`).
    const nextSessionId = target.sessionId
      || (tAlive ? (tInfo!.sessionId || undefined) : (tInfo?.sessionId || (target.terminal === b.terminal ? b.sessionId : undefined)));
    const nextPendingSessionId = !target.sessionId && target.pendingSessionId ? target.pendingSessionId : undefined;
    const nextPriorSessionId = !nextSessionId
      ? (target.priorSessionId || (tInfo?.resumedFrom && !tInfo.forked ? tInfo.resumedFrom : undefined) || undefined)
      : undefined;
    // Security (#8317 ②, #8351): when Host A accepted an unpinned follow (`!target.sessionId && (priorSessionId || pendingSessionId)`),
    // block local handoff & RPC until Host A approves the terminal's observed `sessionId`!
    const pendingHostApproval = Boolean(!target.sessionId && (target.priorSessionId || target.pendingSessionId));
    const upgraded: RemoteBinding = {
      ...baseB,
      roomName: target.roomName || b.roomName,
      handle: target.handle || b.handle,
      leaseEpoch: target.leaseEpoch,
      terminal: target.terminal,
      ...(nextAgent ? { agent: nextAgent } : {}),
      ...(nextSessionId ? { sessionId: nextSessionId } : {}),
      ...(nextPriorSessionId ? { priorSessionId: nextPriorSessionId } : {}),
      ...(nextPendingSessionId ? { pendingSessionId: nextPendingSessionId } : {}),
      ...(pendingHostApproval ? { sessionPendingHostApproval: true as const } : {}),
      lastLeaseVerifiedAt: this.now(),
      contentRev: Math.max(b.contentRev, target.contentRev ?? 0),
      deleteRev: Math.max(b.deleteRev ?? 0, target.deleteRev ?? 0),
    };
    this.bindings.set(b.key, upgraded);
    if (typeof target.clearedSeq === "number" && target.clearedSeq > upgraded.clearedSeq) {
      this.advanceClearedSeq(upgraded, target.clearedSeq);
    }
    if (opts.persist !== false) this.saveBindings();
    return upgraded;
  }

  /** Handles an authoritative `410` (or `404`) from Host A for `expectedEpoch`: always revokes & drops old-epoch state,
   *  and when Host A reports `superseded: true` for the exact same active member at a higher epoch, upgrades in-place
   *  instead of deleting the binding (#8309 ②)! */
  private handleStaleLeaseResponse(binding: RemoteBinding, expectedEpoch: number, body?: Record<string, unknown> | null): void {
    const live = this.bindings.get(binding.key);
    if (
      live
      && live.leaseEpoch === expectedEpoch
      && body?.superseded === true
      && typeof body.nextLeaseEpoch === "number"
      && Number.isSafeInteger(body.nextLeaseEpoch)
      && body.nextLeaseEpoch > expectedEpoch
      && typeof body.nextTerminal === "string"
      && SAFE_TERMINAL_ID.test(body.nextTerminal)
    ) {
      const upgraded = this.upgradeBindingInPlace(live, {
        leaseEpoch: body.nextLeaseEpoch,
        terminal: body.nextTerminal,
        ...(typeof body.roomName === "string" && body.roomName ? { roomName: body.roomName } : {}),
        ...(typeof body.handle === "string" && body.handle ? { handle: body.handle } : {}),
        ...(typeof body.nextAgent === "string" && body.nextAgent ? { agent: body.nextAgent } : {}),
        ...(typeof body.nextSessionId === "string" && body.nextSessionId ? { sessionId: body.nextSessionId } : {}),
        ...(typeof body.nextPriorSessionId === "string" && body.nextPriorSessionId ? { priorSessionId: body.nextPriorSessionId } : {}),
        ...(typeof body.nextPendingSessionId === "string" && body.nextPendingSessionId ? { pendingSessionId: body.nextPendingSessionId } : {}),
        ...(typeof body.contentRev === "number" ? { contentRev: body.contentRev } : {}),
        ...(typeof body.deleteRev === "number" ? { deleteRev: body.deleteRev } : {}),
        ...(typeof body.clearedSeq === "number" ? { clearedSeq: body.clearedSeq } : {}),
      });
      if (upgraded) return;
    }
    this.unbindLocal(binding.hostFingerprint, binding.hostNodeId, binding.roomId, binding.member, expectedEpoch);
  }

  private parseJsonBody(bytes: Buffer): Record<string, unknown> | null {
    if (!bytes.length) return null;
    try {
      const parsed = JSON.parse(bytes.toString("utf8"));
      return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : null;
    } catch { return null; }
  }

  /** Cleans up one exact lease `(hostFingerprint, roomId, member, leaseEpoch)`. Never touches a newer lease, and only
   *  removes `<home>/remote-rooms/<hostNodeId>/<roomId>/` when zero active bindings remain for that room (#6074). */
  unbindLocal(hostFingerprint: string, hostNodeId: string, roomId: string, member: string, leaseEpoch: number): void {
    const key = this.bindingKey(hostFingerprint, roomId, member);
    const existing = this.bindings.get(key);
    this.recordRevoked(hostFingerprint, roomId, member, existing?.terminal, leaseEpoch);
    // Late unbind/410 for an older epoch must NOT remove a newer active binding!
    try { rmSync(this.inboxFile(key, leaseEpoch), { force: true }); } catch { /* absent */ }
    const beforeTe = this.pendingTurnEnds.length;
    this.pendingTurnEnds = this.pendingTurnEnds.filter((t) => !(t.bindingKey === key && t.leaseEpoch <= leaseEpoch));
    if (this.pendingTurnEnds.length !== beforeTe) this.saveTurnEnds();
    const beforePr = this.pendingReads.length;
    this.pendingReads = this.pendingReads.filter((pr) => !(pr.bindingKey === key && pr.leaseEpoch <= leaseEpoch));
    if (this.pendingReads.length !== beforePr) this.savePendingReads();
    if (existing && existing.leaseEpoch > leaseEpoch) return;
    if (existing) {
      this.bindings.delete(key);
      this.saveBindings();
    }
    // Reference-counted mirror cleanup: keep mirror if another member on B still sits in this exact host room!
    const remainingForRoom = [...this.bindings.values()].some((b) => safeEqual(b.hostFingerprint, hostFingerprint) && b.roomId === roomId);
    if (!remainingForRoom) {
      const mKey = this.roomMirrorKey(hostFingerprint, roomId);
      this.mirrorGen.set(mKey, (this.mirrorGen.get(mKey) ?? 0) + 1);
      this.mirrorRev.delete(mKey);
      if (SAFE_ID.test(hostNodeId) && SAFE_ID.test(roomId)) {
        try { rmSync(this.mirrorDir(hostNodeId, roomId), { recursive: true, force: true }); } catch { /* absent */ }
      }
    }
  }

  /** Inbound `POST /rooms/federation/deliver` from Host A:
   *  1) Verifies caller peer + active binding + exact leaseEpoch.
   *  2) Deduplicates by `deliveryId` (rejects same `deliveryId` with different `payloadHash` as `409`).
   *  3) Atomically writes `accepted` into durable `inbox` BEFORE returning `200`! */
  handleDeliver(caller: RemoteCaller | null, body: Record<string, unknown>): { readonly status: number; readonly body: Record<string, unknown> } {
    const hostPeer = resolveCallerPeer(caller, this.o.book);
    if (!hostPeer) return { status: 403, body: { ok: false, error: "unpaired_host" } };
    const roomId = typeof body.roomId === "string" ? body.roomId : "";
    const member = typeof body.member === "string" ? body.member : "";
    const leaseEpoch = typeof body.leaseEpoch === "number" ? body.leaseEpoch : 0;
    const deliveryId = typeof body.deliveryId === "string" ? body.deliveryId : "";
    const payloadHash = typeof body.payloadHash === "string" ? body.payloadHash : "";
    const text = typeof body.text === "string" ? body.text : "";
    const mode = typeof body.mode === "string" ? body.mode : "wake";
    const seqs = Array.isArray(body.seqs) ? body.seqs.filter((n): n is number => typeof n === "number" && Number.isInteger(n)) : [];
    const contentRev = typeof body.contentRev === "number" ? body.contentRev : 0;
    const clearedSeq = typeof body.clearedSeq === "number" ? body.clearedSeq : 0;

    if (!roomId || !member || leaseEpoch < 1 || !deliveryId || !payloadHash || !seqs.length) {
      return { status: 400, body: { ok: false, error: "invalid_deliver" } };
    }
    const key = this.bindingKey(hostPeer.fingerprint, roomId, member);
    const binding = this.bindings.get(key);
    if (!binding || this.isRevoked(hostPeer.fingerprint, roomId, member, binding.terminal, leaseEpoch) || binding.leaseEpoch > leaseEpoch) {
      return { status: 410, body: { ok: false, error: "stale_seat_lease" } };
    }
    if (binding.leaseEpoch < leaseEpoch) {
      // Host A already bumped leaseEpoch (e.g. follow rebind inside `/reconcile`) and its response has not upgraded
      // this peer yet: return retriable 409 instead of 410 so Host A does not cancel the delivery batch (#8300).
      return { status: 409, body: { ok: false, error: "binding_upgrade_pending" } };
    }
    // Security (#6085): a delayed inbound `deliver` MUST NEVER refresh `lastLeaseVerifiedAt` — it cannot self-attest
    // that the lease is still active! Only a synchronous B->A round-trip (`bind`, `/lease`, `/reconcile`, `/rpc`) does.
    if (contentRev > binding.contentRev) binding.contentRev = contentRev;
    if (clearedSeq > binding.clearedSeq) this.advanceClearedSeq(binding, clearedSeq);

    const entries = this.loadInbox(key, leaseEpoch);
    const dup = entries.find((e) => e.deliveryId === deliveryId);
    if (dup) {
      if (dup.payloadHash !== payloadHash) {
        return { status: 409, body: { ok: false, error: "delivery_payload_mismatch", deliveryId } };
      }
      return { status: 200, body: { ok: true, deliveryId, phase: dup.phase, duplicate: true } };
    }

    const entry: PeerInboxEntry = {
      deliveryId,
      payloadHash,
      seqs,
      text,
      mode,
      contentRev,
      receivedAt: this.now(),
      phase: "accepted",
      ackSent: false,
    };
    entries.push(entry);
    this.saveInbox(key, leaseEpoch, entries);
    return { status: 200, body: { ok: true, deliveryId, phase: "accepted", duplicate: false } };
  }

  /** Runs local handoff for one binding through the shared `TerminalDeliveryArbiter`:
   *  - Enforces offline-kick boundary (`now - lastLeaseVerifiedAt > leaseVerifyMs` → re-verify lease on A first!).
   *  - Re-checks active binding, leaseEpoch, terminal state, and `sessionId` BEFORE EVERY SINGLE ENTRY (#6080).
   *  - Re-reads inbox fresh after every `await` so concurrent `handleDeliver` entries are NEVER lost (#6080).
   *  - Never auto-retypes `uncertain` entries! */
  async pumpInbox(bindingKey: string): Promise<{ readonly handed: string[]; readonly uncertain: string[]; readonly revoked?: boolean }> {
    const initial = this.bindings.get(bindingKey);
    if (!initial) return { handed: [], uncertain: [] };
    const expectedEpoch = initial.leaseEpoch;
    // Security (#6090): require mutual pairing (`inbound !== null`) even on a warm lease before handing off!
    const hostPeer = this.activeHostPeer(initial);
    if (!hostPeer) return { handed: [], uncertain: [] };

    // 1. Flush any unacknowledged `handed`/`uncertain` delivery-state reports AND durable pending turn-ends (#6089)!
    await this.flushDeliveryStates(initial, hostPeer);
    await this.flushPendingTurnEnds(bindingKey);

    const afterFlush = this.bindings.get(bindingKey);
    if (!afterFlush || afterFlush.leaseEpoch !== expectedEpoch) return { handed: [], uncertain: [] };
    const initialEntries = this.loadInbox(bindingKey, expectedEpoch);
    const acceptedEntries = initialEntries.filter((e) => e.phase === "accepted");
    if (!acceptedEntries.length) {
      return { handed: [], uncertain: initialEntries.filter((e) => e.phase === "uncertain").map((e) => e.deliveryId) };
    }

    // Check if any accepted entry overlaps seqs with another accepted/handed entry (e.g. [1,2] cancelled after #1
    // deleted, followed by fresh [2]) OR if leaseVerifyMs elapsed OR contentRev advanced (#6085, #6086).
    const seenSeqs = new Set<number>();
    let hasSeqOverlap = false;
    for (const e of initialEntries) {
      if (e.phase === "settled") continue;
      for (const s of e.seqs) {
        if (seenSeqs.has(s)) { hasSeqOverlap = true; break; }
        seenSeqs.add(s);
      }
      if (hasSeqOverlap) break;
    }
    const needsVerify = this.now() - afterFlush.lastLeaseVerifiedAt > this.leaseVerifyMs
      || hasSeqOverlap
      || acceptedEntries.some((e) => e.contentRev < afterFlush.contentRev);

    // 2. Offline-kick & batch-validity guard (#6074, #6085, #6086): verify lease AND exact deliveryIds against Host A
    //    BEFORE waking terminal! Authoritative 410 OR 404 (room deleted) unbinds and drops queued messages cleanly.
    if (needsVerify) {
      const qs = new URLSearchParams({
        roomId: afterFlush.roomId,
        member: afterFlush.member,
        leaseEpoch: String(expectedEpoch),
      });
      for (const e of acceptedEntries) qs.append("deliveryId", e.deliveryId);
      try {
        const res = await this.o.transport.json(hostPeer, "GET", `/rooms/federation/lease?${qs.toString()}`, undefined, 8_000);
        if (res.status === 410 || res.status === 404) {
          this.handleStaleLeaseResponse(afterFlush, expectedEpoch, res.status === 410 ? res.body : null);
          return { handed: [], uncertain: [], revoked: true };
        }
        if (res.status !== 200 || res.body.ok !== true || res.body.leaseEpoch !== expectedEpoch) {
          return { handed: [], uncertain: [] };
        }
        const curB = this.bindings.get(bindingKey);
        if (!curB || curB.leaseEpoch !== expectedEpoch) return { handed: [], uncertain: [] };
        curB.lastLeaseVerifiedAt = this.now();
        const verifiedRev = typeof res.body.contentRev === "number" ? res.body.contentRev : -1;
        const verifiedDeleteRev = typeof res.body.deleteRev === "number" ? res.body.deleteRev : -1;
        if (verifiedRev > curB.contentRev) curB.contentRev = verifiedRev;
        if (verifiedDeleteRev > (curB.deleteRev ?? 0)) curB.deleteRev = verifiedDeleteRev;
        if (typeof res.body.clearedSeq === "number" && res.body.clearedSeq > curB.clearedSeq) {
          this.advanceClearedSeq(curB, res.body.clearedSeq);
        }
        this.saveBindings();
        // Scrub & drop any batches cancelled on A (single-message delete or room clear; #6085, #6086)!
        // Only stamp verified `contentRev` up to what `/lease` ACTUALLY certified (`verifiedRev`), NEVER a newer `curB.contentRev` (#6103)!
        const cancelledSet = new Set(Array.isArray(res.body.cancelledDeliveryIds) ? (res.body.cancelledDeliveryIds as string[]) : []);
        const verifiedIds = new Set(acceptedEntries.map((e) => e.deliveryId));
        const freshInbox = this.loadInbox(bindingKey, expectedEpoch);
        let inboxChanged = false;
        const kept = freshInbox.filter((e) => {
          if (cancelledSet.has(e.deliveryId)) { inboxChanged = true; return false; }
          if (e.phase === "accepted" && curB.clearedSeq > 0 && e.seqs.every((s) => s <= curB.clearedSeq)) { inboxChanged = true; return false; }
          if (verifiedIds.has(e.deliveryId) && verifiedRev > e.contentRev) {
            e.contentRev = verifiedRev;
            inboxChanged = true;
          }
          return true;
        });
        if (inboxChanged) this.saveInbox(bindingKey, expectedEpoch, kept);
      } catch {
        // Still offline: pause local delivery until Host A confirms seat & batches are still valid!
        return { handed: [], uncertain: [] };
      }
    }

    // 3. Hand off accepted entries one-by-one under the shared terminal arbiter, re-checking binding + session + fresh
    //    disk inbox + revision validity before AND after every single await (#6080, #6089, #6090, #6093)!
    const handed: string[] = [];
    await this.o.arbiter.run(afterFlush.terminal, async () => {
      while (true) {
        const liveBinding = this.bindings.get(bindingKey);
        if (!liveBinding || liveBinding.leaseEpoch !== expectedEpoch) return;
        if (!this.activeHostPeer(liveBinding) || !this.verifyTerminalIdentity(liveBinding)) return;

        const nextItem = this.loadInbox(bindingKey, expectedEpoch).find((e) => e.phase === "accepted");
        if (!nextItem) return;

        if (liveBinding.clearedSeq > 0 && nextItem.seqs.every((s) => s <= liveBinding.clearedSeq)) {
          // Physically remove cleared entry from B's inbox instead of leaving deleted text on disk (#6086).
          const curInbox = this.loadInbox(bindingKey, expectedEpoch).filter((e) => e.deliveryId !== nextItem.deliveryId);
          this.saveInbox(bindingKey, expectedEpoch, curInbox);
          continue;
        }
        if (liveBinding.contentRev > nextItem.contentRev) {
          const check = await this.verifyBatchBeforeHandoff(bindingKey, expectedEpoch, nextItem.deliveryId, nextItem.seqs);
          if (check === "revoked" || check === "defer") return;
          if (check === "dropped") continue;
        }

        // Opportunistically pull small attachments referenced in `Files:` lines into B's isolated `<mirror>/attachments/`
        // (#6081, #6094) before handing to the local session; NEVER leak Host A's raw absolute path as a local B path!
        let deliverText = nextItem.text;
        const lines = deliverText.split("\n");
        let rewroteFiles = false;
        for (let i = 0; i < lines.length; i++) {
          const fm = /^Files:\s*(.+)$/.exec(lines[i]!);
          if (!fm?.[1]) continue;
          rewroteFiles = true;
          const rawPaths = fm[1].split(",").map((s) => s.trim()).filter(Boolean);
          const localPaths: string[] = [];
          const unavailable: string[] = [];
          for (const hp of rawPaths) {
            const local = await this.fetchAttachment(bindingKey, hp).catch(() => null);
            if (local) localPaths.push(local);
            else unavailable.push(basename(hp) || "attachment");
          }
          if (localPaths.length > 0 && unavailable.length === 0) {
            lines[i] = `Files: ${localPaths.join(", ")}`;
          } else if (localPaths.length > 0) {
            lines[i] = `Files: ${localPaths.join(", ")}\nAttachments not fetched locally (run room_info { show: "sync" }): ${unavailable.join(", ")}`;
          } else {
            lines[i] = `Attachments not fetched locally (run room_info { show: "sync" }): ${unavailable.join(", ")}`;
          }
        }
        if (rewroteFiles) deliverText = lines.join("\n");

        // Re-verify binding + lease + mutual pairing + terminal identity + inbox entry + clearedSeq + contentRev
        // AFTER any attachment fetch await (#6089, #6090, #6093)!
        let rechecked = this.bindings.get(bindingKey);
        if (!rechecked || rechecked.leaseEpoch !== expectedEpoch) return;
        if (!this.activeHostPeer(rechecked) || !this.verifyTerminalIdentity(rechecked)) return;
        let stillInInbox = this.loadInbox(bindingKey, expectedEpoch).find((e) => e.deliveryId === nextItem.deliveryId && e.phase === "accepted");
        if (!stillInInbox) continue;
        if (rechecked.clearedSeq > 0 && stillInInbox.seqs.every((s) => s <= rechecked!.clearedSeq)) {
          const pruned = this.loadInbox(bindingKey, expectedEpoch).filter((e) => e.deliveryId !== nextItem.deliveryId);
          this.saveInbox(bindingKey, expectedEpoch, pruned);
          continue;
        }
        if (rechecked.contentRev > stillInInbox.contentRev) {
          const check = await this.verifyBatchBeforeHandoff(bindingKey, expectedEpoch, stillInInbox.deliveryId, stillInInbox.seqs);
          if (check === "revoked" || check === "defer") return;
          if (check === "dropped") continue;
          rechecked = this.bindings.get(bindingKey);
          if (!rechecked || rechecked.leaseEpoch !== expectedEpoch) return;
          if (!this.activeHostPeer(rechecked) || !this.verifyTerminalIdentity(rechecked)) return;
          stillInInbox = this.loadInbox(bindingKey, expectedEpoch).find((e) => e.deliveryId === nextItem.deliveryId && e.phase === "accepted");
          if (!stillInInbox) continue;
          if (rechecked.clearedSeq > 0 && stillInInbox.seqs.every((s) => s <= rechecked!.clearedSeq)) {
            const pruned = this.loadInbox(bindingKey, expectedEpoch).filter((e) => e.deliveryId !== nextItem.deliveryId);
            this.saveInbox(bindingKey, expectedEpoch, pruned);
            continue;
          }
        }

        // Include unambiguous node-qualified room identifier on room envelopes (#6081).
        const qualifiedHint = `\n[Remote channel id: ${rechecked.hostNodeId}/${rechecked.roomId} · host "${rechecked.hostName}"]`;
        const finalText = deliverText.startsWith("[Room ") && !deliverText.includes(`${rechecked.hostNodeId}/${rechecked.roomId}`)
          ? `${deliverText}${qualifiedHint}`
          : deliverText;

        // Persist `handing` BEFORE writing to terminal so a crash mid-write turns into `uncertain` on restart!
        if (!this.mutateInboxEntry(bindingKey, expectedEpoch, nextItem.deliveryId, (e) => { e.phase = "handing"; })) {
          return;
        }

        let ok = false;
        try {
          ok = await this.o.handoffToTerminal(rechecked.terminal, finalText, nextItem.mode);
        } catch {
          this.mutateInboxEntry(bindingKey, expectedEpoch, nextItem.deliveryId, (e) => {
            e.phase = "uncertain";
            e.ackSent = false;
          });
          continue;
        }

        if (ok) {
          // Attribute this terminal's turn to this exact remote binding so local rooms on B & sibling remote rooms on A
          // accurately show `elsewhere: true` while this turn runs (#6229)!
          this.o.onHandoff?.(rechecked.terminal, bindingKey);
          // Re-read fresh inbox & update ONLY this deliveryId (and abort without recreating if unbound during await!).
          if (this.mutateInboxEntry(bindingKey, expectedEpoch, nextItem.deliveryId, (e) => {
            e.phase = "handed";
            e.ackSent = false;
          })) {
            handed.push(nextItem.deliveryId);
          }
        } else {
          // Cleanly refused before writing (e.g. terminal busy): revert ONLY this entry to `accepted` and stop.
          this.mutateInboxEntry(bindingKey, expectedEpoch, nextItem.deliveryId, (e) => {
            e.phase = "accepted";
          });
          return;
        }
      }
    });

    const latestBinding = this.bindings.get(bindingKey);
    if (!latestBinding || latestBinding.leaseEpoch !== expectedEpoch) return { handed, uncertain: [] };
    await this.flushDeliveryStates(latestBinding, hostPeer);
    const finalBinding = this.bindings.get(bindingKey);
    if (!finalBinding || finalBinding.leaseEpoch !== expectedEpoch) return { handed, uncertain: [] };
    const finalEntries = this.loadInbox(bindingKey, expectedEpoch);
    return { handed, uncertain: finalEntries.filter((e) => e.phase === "uncertain").map((e) => e.deliveryId) };
  }

  /** Re-verifies one exact batch against Host A whenever `binding.contentRev` advanced after the batch was received
   *  (e.g. a single message was deleted while attachment download was in flight; #6093). */
  private async verifyBatchBeforeHandoff(
    bindingKey: string,
    expectedEpoch: number,
    deliveryId: string,
    batchSeqs: readonly number[],
  ): Promise<"valid" | "dropped" | "revoked" | "defer"> {
    const live = this.bindings.get(bindingKey);
    if (!live || live.leaseEpoch !== expectedEpoch) return "revoked";
    const hostPeer = this.activeHostPeer(live);
    if (!hostPeer) return "defer";
    const qs = new URLSearchParams({
      roomId: live.roomId,
      member: live.member,
      leaseEpoch: String(expectedEpoch),
    });
    qs.append("deliveryId", deliveryId);
    try {
      const res = await this.o.transport.json(hostPeer, "GET", `/rooms/federation/lease?${qs.toString()}`, undefined, 8_000);
      if (res.status === 410 || res.status === 404) {
        this.handleStaleLeaseResponse(live, expectedEpoch, res.status === 410 ? res.body : null);
        return "revoked";
      }
      if (res.status !== 200 || res.body.ok !== true || res.body.leaseEpoch !== expectedEpoch) return "defer";
      const after = this.bindings.get(bindingKey);
      if (!after || after.leaseEpoch !== expectedEpoch) return "revoked";
      after.lastLeaseVerifiedAt = this.now();
      const verifiedRev = typeof res.body.contentRev === "number" ? res.body.contentRev : -1;
      const verifiedDeleteRev = typeof res.body.deleteRev === "number" ? res.body.deleteRev : -1;
      if (verifiedRev > after.contentRev) after.contentRev = verifiedRev;
      if (verifiedDeleteRev > (after.deleteRev ?? 0)) after.deleteRev = verifiedDeleteRev;
      if (typeof res.body.clearedSeq === "number" && res.body.clearedSeq > after.clearedSeq) {
        this.advanceClearedSeq(after, res.body.clearedSeq);
      }
      this.saveBindings();
      const cancelled = Array.isArray(res.body.cancelledDeliveryIds) && (res.body.cancelledDeliveryIds as string[]).includes(deliveryId);
      const cleared = after.clearedSeq > 0 && batchSeqs.every((s) => s <= after.clearedSeq);
      if (cancelled || cleared) {
        const pruned = this.loadInbox(bindingKey, expectedEpoch).filter((e) => e.deliveryId !== deliveryId);
        this.saveInbox(bindingKey, expectedEpoch, pruned);
        return "dropped";
      }
      // Security (#6103): if `/lease` returned an OLDER revision/deleteRev than B already knows (e.g. delayed reply
      // after a single-message delete arrived via reconcile), NEVER certify the batch at `after.contentRev` — defer!
      if (verifiedRev >= 0 && verifiedRev < after.contentRev) {
        this.mutateInboxEntry(bindingKey, expectedEpoch, deliveryId, (e) => {
          if (verifiedRev > e.contentRev) e.contentRev = verifiedRev;
        });
        return "defer";
      }
      if (verifiedDeleteRev >= 0 && verifiedDeleteRev < (after.deleteRev ?? 0)) {
        return "defer";
      }
      this.mutateInboxEntry(bindingKey, expectedEpoch, deliveryId, (e) => {
        if (verifiedRev >= 0) e.contentRev = Math.max(e.contentRev, verifiedRev);
      });
      return "valid";
    } catch {
      return "defer";
    }
  }

  async flushDeliveryStates(binding: RemoteBinding, hostPeer: Peer): Promise<void> {
    const expectedEpoch = binding.leaseEpoch;
    const toSend = this.loadInbox(binding.key, expectedEpoch)
      .filter((e) => (e.phase === "handed" || e.phase === "uncertain") && !e.ackSent)
      .map((e) => ({ deliveryId: e.deliveryId, phase: e.phase }));
    for (const item of toSend) {
      const live = this.bindings.get(binding.key);
      if (!live || live.leaseEpoch !== expectedEpoch) return;
      try {
        const res = await this.o.transport.json(hostPeer, "POST", "/rooms/federation/delivery-state", {
          roomId: live.roomId,
          member: live.member,
          leaseEpoch: expectedEpoch,
          deliveryId: item.deliveryId,
          phase: item.phase,
        }, 8_000);
        if (res.status === 410) {
          this.handleStaleLeaseResponse(live, expectedEpoch, res.body);
          return;
        }
        if (res.status === 200 && res.body.ok === true && res.body.deliveryId === item.deliveryId) {
          // Re-read fresh inbox & mark ONLY this deliveryId ackSent (never clobbers entries appended during await!).
          this.mutateInboxEntry(binding.key, expectedEpoch, item.deliveryId, (e) => {
            e.ackSent = true;
          });
        }
      } catch {
        break;
      }
    }
  }

  /** Reconciles bindings for a host peer against Host A's authoritative list (#6074, #6080, #8300):
   *  Snapshots `(key -> leaseEpoch)` BEFORE the network call so a new/upgraded `bind` arriving while `/reconcile` is
   *  in flight is NEVER erased by an older empty snapshot! When an ended binding's session resumed in another live
   *  terminal on this peer, reports `follow` and upgrades in-place upon receiving Host A's bumped `leaseEpoch`. */
  async reconcileWithHost(hostPeer: Peer): Promise<{ readonly pruned: number; readonly active: number }> {
    const snapshot = new Map<string, number>();
    // First absorb each binding's live/exited detail (pinning first observed `sessionId` and clearing `priorSessionId`
    // before choosing follow candidates; #8317 ①)!
    const details = new Map<string, RemoteSeatLiveDetail>();
    const hostBindings: RemoteBinding[] = [];
    for (const b of this.bindings.values()) {
      if (safeEqual(b.hostFingerprint, hostPeer.fingerprint)) {
        hostBindings.push(b);
        snapshot.set(b.key, b.leaseEpoch);
        details.set(b.key, this.reportedSeatDetail(b));
      }
    }
    const follows = this.findFollowCandidatesForHost(hostPeer.fingerprint);
    const states: (RemoteSeatLiveDetail & { readonly roomId: string; readonly member: string; readonly leaseEpoch: number; readonly sessionId?: string; readonly follow?: RemoteSeatFollowReport })[] = [];
    for (const b of hostBindings) {
      const detail = details.get(b.key)!;
      const liveSid = detail.state !== "exited" && detail.state !== "signed_out" && b.sessionId ? b.sessionId : undefined;
      const followPick = detail.state === "exited" ? follows.get(b.key) : undefined;
      const followTerm = followPick?.terminal;
      const followAgent = followTerm ? (followTerm.agent ?? followTerm.card?.agent) : undefined;
      const follow: RemoteSeatFollowReport | undefined = followTerm && followPick
        ? {
          terminal: followTerm.id,
          fromSessionId: followPick.fromSessionId,
          ...(followAgent ? { agent: followAgent } : {}),
          ...(followTerm.sessionId ? { sessionId: followTerm.sessionId } : {}),
          ...this.liveDetailOf(b, followTerm.id, followTerm),
        }
        : undefined;
      states.push({
        roomId: b.roomId,
        member: b.member,
        leaseEpoch: b.leaseEpoch,
        ...detail,
        ...(liveSid ? { sessionId: liveSid } : {}),
        ...(follow ? { follow } : {}),
      });
    }
    const hbSeq = this.nextOpSeq(`__hb:${hostPeer.fingerprint}`);
    const res = await this.o.transport.json(hostPeer, "POST", "/rooms/federation/reconcile", { hbSeq, followCapable: true, states }, 8_000);
    if (res.status !== 200 || res.body.ok !== true || !Array.isArray(res.body.bindings)) {
      throw new Error(`reconcile failed (${res.status})`);
    }
    const auth = new Map<string, { leaseEpoch: number; terminal: string; handle: string; roomName: string; agent: string; sessionId: string; priorSessionId: string; pendingSessionId: string; contentRev: number; deleteRev: number; clearedSeq: number }>();
    for (const raw of res.body.bindings as Record<string, unknown>[]) {
      if (typeof raw?.roomId === "string" && typeof raw?.member === "string" && typeof raw?.leaseEpoch === "number") {
        auth.set(this.bindingKey(hostPeer.fingerprint, raw.roomId, raw.member), {
          leaseEpoch: raw.leaseEpoch,
          terminal: typeof raw.terminal === "string" ? raw.terminal : "",
          handle: typeof raw.handle === "string" ? raw.handle : "",
          roomName: typeof raw.roomName === "string" ? raw.roomName : "",
          agent: typeof raw.agent === "string" ? raw.agent : "",
          sessionId: typeof raw.sessionId === "string" ? raw.sessionId : "",
          priorSessionId: typeof raw.priorSessionId === "string" ? raw.priorSessionId : "",
          pendingSessionId: typeof raw.pendingSessionId === "string" ? raw.pendingSessionId : "",
          contentRev: typeof raw.contentRev === "number" ? raw.contentRev : 0,
          deleteRev: typeof raw.deleteRev === "number" ? raw.deleteRev : 0,
          clearedSeq: typeof raw.clearedSeq === "number" ? raw.clearedSeq : 0,
        });
      }
    }
    let pruned = 0;
    const now = this.now();
    for (const [bKey, seenEpoch] of snapshot) {
      const b = this.bindings.get(bKey);
      // Skip bindings created or upgraded to a newer epoch while `/reconcile` was in flight (#6080)!
      if (!b || b.leaseEpoch !== seenEpoch) continue;
      const hit = auth.get(b.key);
      if (hit && hit.leaseEpoch > b.leaseEpoch && hit.terminal) {
        const upgraded = this.upgradeBindingInPlace(b, {
          leaseEpoch: hit.leaseEpoch,
          terminal: hit.terminal,
          roomName: hit.roomName,
          handle: hit.handle,
          agent: hit.agent,
          sessionId: hit.sessionId,
          priorSessionId: hit.priorSessionId,
          pendingSessionId: hit.pendingSessionId,
          contentRev: hit.contentRev,
          deleteRev: hit.deleteRev,
          clearedSeq: hit.clearedSeq,
        }, { persist: false });
        if (upgraded) continue;
      }
      if (!hit || hit.leaseEpoch !== b.leaseEpoch) {
        this.unbindLocal(b.hostFingerprint, b.hostNodeId, b.roomId, b.member, b.leaseEpoch);
        pruned++;
      } else {
        b.lastLeaseVerifiedAt = now;
        if (!b.agent && hit.agent) b.agent = hit.agent;
        if (hit.pendingSessionId && !hit.sessionId) {
          b.pendingSessionId = hit.pendingSessionId;
          b.sessionPendingHostApproval = true;
        } else {
          if (b.pendingSessionId) delete b.pendingSessionId;
          if (b.sessionPendingHostApproval && hit.sessionId && b.sessionId === hit.sessionId) {
            delete b.sessionPendingHostApproval;
          }
        }
        if (!b.sessionId && !b.priorSessionId && (hit.sessionId || hit.priorSessionId)) {
          const cur = this.o.terminalInfo(b.terminal);
          if (!cur || cur.state === "exited") b.priorSessionId = hit.sessionId || hit.priorSessionId;
        }
        if (hit.contentRev > b.contentRev) b.contentRev = hit.contentRev;
        if (hit.deleteRev > (b.deleteRev ?? 0)) b.deleteRev = hit.deleteRev;
        if (hit.clearedSeq > b.clearedSeq) {
          this.advanceClearedSeq(b, hit.clearedSeq);
        }
      }
    }
    this.saveBindings();
    return { pruned, active: auth.size };
  }

  /** Reconciles all hosts that currently have remote bindings on this peer AND flushes durable pending turn-ends (#6081, #6089). */
  async reconcileAllHosts(): Promise<void> {
    const fps = new Set([...this.bindings.values()].map((b) => b.hostFingerprint));
    for (const fp of fps) {
      const peer = this.o.book.byFingerprint(fp);
      if (!peer || !peer.inbound) continue;
      await this.reconcileWithHost(peer).catch(() => undefined);
    }
    await this.flushPendingTurnEnds();
  }

  /** Called from real daemon turn-end / Stop hooks (#6081, #6089):
   *  1) Synchronously BEFORE the first `await`, freezes ALL bindings' currently `"handed"` deliveryIds on `terminal`
   *     into durable `turn-ends.json` (so a hung Stop for room 1 NEVER settles a later delivery in room 2!).
   *  2) Flushes pending turn-ends asynchronously; any offline failure survives daemon restart and replays with the
   *     EXACT same `opId` on reconnect! */
  async onTerminalTurnEnd(terminal: string): Promise<void> {
    const bindings = this.listBindings(terminal);
    const alreadyQueued = new Set<string>();
    for (const t of this.pendingTurnEnds) {
      for (const d of t.deliveryIds) alreadyQueued.add(`${t.bindingKey}@${t.leaseEpoch}:${d}`);
    }
    const frozenKeys: string[] = [];
    const terminalBindingKeys = new Set<string>();
    let added = false;
    for (const b of bindings) {
      const info = this.o.terminalInfo(b.terminal);
      if (b.sessionId && info?.sessionId && info.sessionId !== b.sessionId) continue;
      terminalBindingKeys.add(b.key);
      const handedIds = this.loadInbox(b.key, b.leaseEpoch)
        .filter((e) => e.phase === "handed" && !alreadyQueued.has(`${b.key}@${b.leaseEpoch}:${e.deliveryId}`))
        .map((e) => e.deliveryId);
      if (handedIds.length > 0) {
        const entry: PendingTurnEnd = {
          bindingKey: b.key,
          hostFingerprint: b.hostFingerprint,
          hostNodeId: b.hostNodeId,
          roomId: b.roomId,
          member: b.member,
          leaseEpoch: b.leaseEpoch,
          opId: `te-${randomBytes(8).toString("hex")}`,
          opSeq: this.nextOpSeq(b.key),
          deliveryIds: handedIds,
        };
        this.pendingTurnEnds.push(entry);
        frozenKeys.push(entry.opId);
        added = true;
      }
    }
    if (added) this.saveTurnEnds();
    // Flush frozen batch(es) from this turn PLUS any earlier pending turn-ends on these bindings so offline Stops retry promptly!
    const toFlush = new Set<string>(frozenKeys);
    for (const t of this.pendingTurnEnds) {
      if (terminalBindingKeys.has(t.bindingKey)) toFlush.add(t.opId);
    }
    for (const opId of toFlush) {
      await this.flushOnePendingTurnEnd(opId);
    }
  }

  /** Flushes all durable pending turn-ends (optionally scoped to one `bindingKey`), surviving restarts (#6089). */
  async flushPendingTurnEnds(bindingKey?: string): Promise<void> {
    const targets = this.pendingTurnEnds
      .filter((t) => !bindingKey || t.bindingKey === bindingKey)
      .map((t) => t.opId);
    for (const opId of targets) {
      await this.flushOnePendingTurnEnd(opId);
    }
  }

  private async flushOnePendingTurnEnd(opId: string): Promise<void> {
    if (this.inFlightTurnEnds.has(opId)) return;
    const item = this.pendingTurnEnds.find((t) => t.opId === opId);
    if (!item) return;
    const live = this.bindings.get(item.bindingKey);
    if (!live || live.leaseEpoch !== item.leaseEpoch) {
      this.pendingTurnEnds = this.pendingTurnEnds.filter((t) => t.opId !== opId);
      this.saveTurnEnds();
      return;
    }
    this.inFlightTurnEnds.add(opId);
    try {
      const out = await this.sendTurnEnd(item.bindingKey, item.deliveryIds, { opId: item.opId, opSeq: item.opSeq, retries: 1 });
      if (out.ok || out.status === 410 || out.status === 409) {
        this.pendingTurnEnds = this.pendingTurnEnds.filter((t) => t.opId !== opId);
        this.saveTurnEnds();
      }
    } finally {
      this.inFlightTurnEnds.delete(opId);
    }
  }

  private nextOpSeq(bindingKey: string): number {
    const next = (this.opSeqs.get(bindingKey) ?? 0) + 1;
    this.opSeqs.set(bindingKey, next);
    this.saveOpSeqs();
    return next;
  }

  /** Calls a tool on Host A for a remote binding with pre-Dialer `opId` + monotonic `opSeq` + bounded retry.
   *  For `room_post` with local `files`, uploads them via lease-scoped `/upload` first (enforcing B's protected guard). */
  async callRpc(
    bindingKey: string,
    tool: string,
    args: Record<string, unknown>,
    opts: { readonly opId?: string; readonly opSeq?: number; readonly retries?: number } = {},
  ): Promise<{ readonly status: number; readonly ok: boolean; readonly opId: string; readonly answer?: KitAnswer; readonly error?: string }> {
    const initial = this.bindings.get(bindingKey);
    if (!initial) return { status: 410, ok: false, opId: opts.opId ?? "", error: "no_binding" };
    const initialEpoch = initial.leaseEpoch;
    const normalizedForCheck: Record<string, unknown> = { ...args };
    delete normalizedForCheck.room;
    if (!opts.opId && isDefaultUnreadRead(tool, normalizedForCheck)) {
      // Key lock by `(bindingKey, leaseEpoch, clearedSeq)` so same-epoch/same-generation reads serialize cleanly
      // without deadlocking across a room clear, and re-verify `leaseEpoch` on dequeue (#6108, #6109)!
      const lockKey = `${initial.key}:${initialEpoch}:${initial.clearedSeq}`;
      const prev = this.unreadReadLocks.get(lockKey) ?? Promise.resolve();
      let release!: () => void;
      const gate = new Promise<void>((r) => { release = r; });
      const tail = prev.then(() => gate);
      this.unreadReadLocks.set(lockKey, tail);
      await prev;
      try {
        const cur = this.bindings.get(bindingKey);
        if (!cur || cur.leaseEpoch !== initialEpoch) {
          return { status: 410, ok: false, opId: opts.opId ?? "", error: "stale_seat_lease" };
        }
        return await this.doCallRpc(bindingKey, initialEpoch, tool, args, opts);
      } finally {
        release();
        if (this.unreadReadLocks.get(lockKey) === tail) this.unreadReadLocks.delete(lockKey);
      }
    }
    return this.doCallRpc(bindingKey, initialEpoch, tool, args, opts);
  }

  private async doCallRpc(
    bindingKey: string,
    expectedEpoch: number,
    tool: string,
    args: Record<string, unknown>,
    opts: { readonly opId?: string; readonly opSeq?: number; readonly retries?: number } = {},
  ): Promise<{ readonly status: number; readonly ok: boolean; readonly opId: string; readonly answer?: KitAnswer; readonly error?: string }> {
    const binding = this.bindings.get(bindingKey);
    if (!binding || binding.leaseEpoch !== expectedEpoch) return { status: 410, ok: false, opId: opts.opId ?? "", error: "no_binding" };
    // Security (#6090): reject RPC/upload/sync if terminal switched to a different sessionId OR pairing was revoked!
    if (!this.verifyTerminalIdentity(binding)) {
      return { status: 403, ok: false, opId: opts.opId ?? "", error: "terminal_session_changed" };
    }
    const hostPeer = this.activeHostPeer(binding);
    if (!hostPeer) return { status: 403, ok: false, opId: opts.opId ?? "", error: "host_peer_unpaired" };

    // Handle `room_info { show: "sync" }` locally by pulling incremental manifest/blobs into B's isolated mirror!
    if (tool === "room_info" && args.show === "sync") {
      try {
        const synced = await this.syncMirror(bindingKey, "all");
        const liveAfterSync = this.bindings.get(bindingKey);
        if (!liveAfterSync || liveAfterSync.leaseEpoch !== expectedEpoch) {
          return { status: 410, ok: false, opId: opts.opId ?? "", error: "stale_seat_lease" };
        }
        if (!this.verifyTerminalIdentity(liveAfterSync)) {
          return { status: 403, ok: false, opId: opts.opId ?? "", error: "terminal_session_changed" };
        }
        if (!this.activeHostPeer(liveAfterSync)) {
          return { status: 403, ok: false, opId: opts.opId ?? "", error: "host_peer_unpaired" };
        }
        if (synced.failed > 0 || synced.staleIgnored) {
          const why = synced.failed > 0
            ? `${synced.failed} file(s) failed (${synced.failedPaths.join(", ")})`
            : "superseded by newer room state";
          return {
            status: 502,
            ok: false,
            opId: opts.opId ?? `sync-${randomBytes(6).toString("hex")}`,
            answer: {
              text: `Sync incomplete/failed for remote room "${liveAfterSync.roomName}": ${why}. Local mirror may be stale; retry room_info { show: "sync" }.`,
              isError: true,
            },
            error: "sync_incomplete",
          };
        }
        return {
          status: 200,
          ok: true,
          opId: opts.opId ?? `sync-${randomBytes(6).toString("hex")}`,
          answer: { text: `Synced remote room "${liveAfterSync.roomName}" into ${this.mirrorDir(liveAfterSync.hostNodeId, liveAfterSync.roomId)} (rev ${synced.revision}: ${synced.downloaded} updated, ${synced.skipped} unchanged${synced.complete ? "" : ", partial list — skipped deletion"}).` },
        };
      } catch (err) {
        return { status: errorStatus(err), ok: false, opId: opts.opId ?? "", error: (err as Error).message };
      }
    }

    // Strip routing-only `room` selector once binding is selected so `{}` and `{ room: "<host>/<id>" }` hash
    // identically on Host A and never trigger `409 op_id_payload_mismatch` on replay (#6104)!
    const safeArgs: Record<string, unknown> = { ...args };
    delete safeArgs.room;

    // For default unread `room_read` without caller-supplied `opId`, persist unconfirmed `opId`s in a lock-free FIFO
    // queue (`pending-reads.json`) with `inFlightUnreadOps` tracking (#6093, #6103, #6107):
    // - Replies lost + restart: next default read replays the exact idle `opId` (no skipped pages).
    // - Concurrent reads or reads across a room clear: never deadlock and a late pre-clear reply NEVER erases a
    //   newer post-clear pending read (always filtered by exact `opId`)!
    let pendingReadSlot: string | null = null;
    let trackedUnreadOpId: string | null = null;
    let opId = opts.opId;
    let opSeq = opts.opSeq;
    let startCleared = binding.clearedSeq;
    const startDeleteRev = binding.deleteRev ?? 0;
    if (!opId && isDefaultUnreadRead(tool, safeArgs)) {
      pendingReadSlot = this.pendingReadKey(binding.key, expectedEpoch);
      // Drop any pending reads predating an already-observed room clear.
      const beforePr = this.pendingReads.length;
      this.pendingReads = this.pendingReads.filter((p) => !(p.key === pendingReadSlot && binding.clearedSeq > p.clearedSeqAtStart));
      if (this.pendingReads.length !== beforePr) this.savePendingReads();
      const idleExisting = this.pendingReads.find((p) => p.key === pendingReadSlot && !this.inFlightUnreadOps.has(p.opId));
      if (idleExisting) {
        opId = idleExisting.opId;
        opSeq = idleExisting.opSeq;
        startCleared = idleExisting.clearedSeqAtStart;
      } else {
        opId = `op-${randomBytes(8).toString("hex")}`;
        opSeq = this.nextOpSeq(binding.key);
        this.pendingReads.push({
          key: pendingReadSlot,
          bindingKey: binding.key,
          leaseEpoch: expectedEpoch,
          opId,
          opSeq,
          clearedSeqAtStart: binding.clearedSeq,
        });
        this.savePendingReads();
      }
      trackedUnreadOpId = opId;
      this.inFlightUnreadOps.add(opId);
    } else {
      opId = opId ?? `op-${randomBytes(8).toString("hex")}`;
      opSeq = opSeq ?? this.nextOpSeq(binding.key);
    }
    const maxAttempts = Math.max(1, (opts.retries ?? 2) + 1);

    try {
      // If `room_post` attaches local files on B, validate & read ALL files upfront (Pass 1) BEFORE uploading ANY
      // file (Pass 2) so a missing/invalid 2nd file never leaves an orphan uploaded blob on Host A (#6135, #6137)!
      const uploadIds: string[] = [];
      if (tool === "room_post" && Array.isArray(args.files) && args.files.length > 0) {
        const localFiles = args.files
          .filter((v): v is string => typeof v === "string")
          .map((s) => s.trim())
          .filter((s) => s.length > 0);
        delete safeArgs.files;
        if (localFiles.length > MAX_FILES) {
          return { status: 400, ok: false, opId, error: "too_many_files", answer: { text: `Too many files attached (max ${MAX_FILES}).`, isError: true } };
        }
        const roomMirror = this.mirrorDir(binding.hostNodeId, binding.roomId);
        const prepared: { readonly name: string; readonly bytes: Buffer }[] = [];
        for (const localPath of localFiles) {
          // Security (#6135): require clean absolute paths (never read relative to daemon CWD or accept NUL/CR/LF).
          if (!localPath.startsWith("/") || /[\0\r\n]/.test(localPath)) {
            return { status: 400, ok: false, opId, error: "invalid_local_file", answer: { text: "Attached file path must be an absolute path.", isError: true } };
          }
          if (this.o.protected && isRoomAttachmentDenied(localPath, roomMirror, this.o.protected)) {
            return { status: 403, ok: false, opId, error: "protected_local_file", answer: { text: "That path holds protected application data or credentials and cannot be attached.", isError: true } };
          }
          let st;
          try {
            st = lstatSync(localPath);
          } catch {
            return { status: 404, ok: false, opId, error: "local_file_not_found", answer: { text: `Attached file not found: ${basename(localPath) || localPath}`, isError: true } };
          }
          if (!st.isFile() || st.isSymbolicLink()) {
            return { status: 400, ok: false, opId, error: "invalid_local_file", answer: { text: "Only regular non-symlink files can be attached.", isError: true } };
          }
          if (st.size > MAX_PUT) {
            return { status: 413, ok: false, opId, error: "file_too_large", answer: { text: `Attached file exceeds the ${Math.round(MAX_PUT / (1024 * 1024))} MB limit.`, isError: true } };
          }
          let bytes: Buffer;
          try {
            bytes = readFileSync(localPath);
          } catch {
            return { status: 400, ok: false, opId, error: "local_file_unreadable", answer: { text: `Cannot read attached file: ${basename(localPath) || localPath}`, isError: true } };
          }
          prepared.push({ name: basename(localPath), bytes });
        }
        for (let i = 0; i < prepared.length; i++) {
          // Re-verify binding, session identity, and mutual pairing before EVERY file upload (#6098)!
          if (i > 0) {
            const liveUp = this.bindings.get(bindingKey);
            if (!liveUp || liveUp.leaseEpoch !== expectedEpoch) return { status: 410, ok: false, opId, error: "stale_seat_lease" };
            if (!this.verifyTerminalIdentity(liveUp)) return { status: 403, ok: false, opId, error: "terminal_session_changed" };
            if (!this.activeHostPeer(liveUp)) return { status: 403, ok: false, opId, error: "host_peer_unpaired" };
          }
          const item = prepared[i]!;
          const uploadId = `u-${sha256Hex(`${opId}:${i}:${sha256Hex(item.bytes)}`).slice(0, 20)}`;
          const upRes = await this.uploadWithRetry(hostPeer, binding, uploadId, item.name, item.bytes, maxAttempts);
          if (!upRes.ok) return { status: upRes.status, ok: false, opId, error: upRes.error ?? "upload_failed" };
          uploadIds.push(uploadId);
        }
        // Re-verify binding, session identity, and mutual pairing after upload awaits (#6090, #6096)!
        const liveAfterUp = this.bindings.get(bindingKey);
        if (!liveAfterUp || liveAfterUp.leaseEpoch !== expectedEpoch) return { status: 410, ok: false, opId, error: "stale_seat_lease" };
        if (!this.verifyTerminalIdentity(liveAfterUp)) return { status: 403, ok: false, opId, error: "terminal_session_changed" };
        if (!this.activeHostPeer(liveAfterUp)) return { status: 403, ok: false, opId, error: "host_peer_unpaired" };
      }

      const dir = this.mirrorDir(binding.hostNodeId, binding.roomId);
      let lastError = "unreachable";
      let lastStatus = 502;
      for (let attempt = 0; attempt < maxAttempts; attempt++) {
        if (attempt > 0) {
          const preRetry = this.bindings.get(bindingKey);
          if (!preRetry || preRetry.leaseEpoch !== expectedEpoch) return { status: 410, ok: false, opId, error: "stale_seat_lease" };
          if (!this.verifyTerminalIdentity(preRetry)) return { status: 403, ok: false, opId, error: "terminal_session_changed" };
          if (!this.activeHostPeer(preRetry)) return { status: 403, ok: false, opId, error: "host_peer_unpaired" };
        }
        try {
          const res = await this.o.transport.json(hostPeer, "POST", "/rooms/federation/rpc", {
            roomId: binding.roomId,
            member: binding.member,
            leaseEpoch: expectedEpoch,
            opId,
            opSeq,
            tool,
            args: safeArgs,
            uploadIds,
            mirrorRecordDir: join(dir, RECORD_DIR),
            mirrorFilesDir: join(dir, "files"),
          }, 12_000);
          lastStatus = res.status;
          if (res.status === 410) {
            this.handleStaleLeaseResponse(binding, expectedEpoch, res.body);
            return { status: 410, ok: false, opId, error: "stale_seat_lease" };
          }
          // Re-verify binding + lease + terminal session + pairing AFTER network await before handing back ANY reply (#6093, #6096)!
          const live = this.bindings.get(bindingKey);
          if (!live || live.leaseEpoch !== expectedEpoch) {
            return { status: 410, ok: false, opId, error: "stale_seat_lease" };
          }
          if (!this.verifyTerminalIdentity(live)) {
            return { status: 403, ok: false, opId, error: "terminal_session_changed" };
          }
          if (!this.activeHostPeer(live)) {
            return { status: 403, ok: false, opId, error: "host_peer_unpaired" };
          }
          if (res.status === 409 || res.status === 403 || res.status === 400) {
            if (pendingReadSlot && (res.status === 409 || res.status === 400)) this.clearPendingRead(pendingReadSlot, opId);
            return { status: res.status, ok: false, opId, error: typeof res.body.error === "string" ? res.body.error : `rpc_error_${res.status}` };
          }
          if (res.status === 200 && res.body.ok === true && res.body.opId === opId && res.body.answer && typeof (res.body.answer as KitAnswer).text === "string") {
            const respCleared = typeof res.body.clearedSeq === "number" ? res.body.clearedSeq : startCleared;
            const respDeleteRev = typeof res.body.deleteRev === "number" ? res.body.deleteRev : startDeleteRev;
            // Even a `redacted: true` reply can carry surviving unread messages, so NEVER exempt it from a newer clear or delete (#6109)!
            if (live.clearedSeq > respCleared) {
              if (pendingReadSlot) this.clearPendingRead(pendingReadSlot, opId);
              return { status: 409, ok: false, opId, error: "stale_room_cleared" };
            }
            // Keep `pendingReadSlot` intact on `stale_room_deleted` so a subsequent retry replays the exact `opId` and
            // receives surviving unread messages rebuilt by Host A without skipping them (#6114 ②)!
            if (tool === "room_read" && (live.deleteRev ?? 0) > respDeleteRev) {
              return { status: 409, ok: false, opId, error: "stale_room_deleted" };
            }
            live.lastLeaseVerifiedAt = this.now();
            if (typeof res.body.contentRev === "number" && res.body.contentRev > live.contentRev) {
              live.contentRev = res.body.contentRev;
            }
            if (respDeleteRev > (live.deleteRev ?? 0)) {
              live.deleteRev = respDeleteRev;
            }
            if (respCleared > live.clearedSeq) {
              this.advanceClearedSeq(live, respCleared);
            }
            this.saveBindings();
            if (pendingReadSlot) this.clearPendingRead(pendingReadSlot, opId);
            return { status: 200, ok: true, opId, answer: res.body.answer as KitAnswer };
          }
          lastError = "invalid_rpc_response";
        } catch (err) {
          lastError = (err as Error).message || "network_error";
        }
      }
      return { status: lastStatus, ok: false, opId, error: lastError };
    } finally {
      if (trackedUnreadOpId) this.inFlightUnreadOps.delete(trackedUnreadOpId);
    }
  }

  private async uploadWithRetry(peer: Peer, binding: RemoteBinding, uploadId: string, name: string, bytes: Buffer, maxAttempts: number): Promise<{ readonly ok: boolean; readonly status: number; readonly error?: string }> {
    const query = `member=${encodeURIComponent(binding.member)}&leaseEpoch=${binding.leaseEpoch}&uploadId=${encodeURIComponent(uploadId)}&name=${encodeURIComponent(name)}`;
    let lastStatus = 502;
    const expectedEpoch = binding.leaseEpoch;
    for (let attempt = 0; attempt < maxAttempts; attempt++) {
      if (attempt > 0) {
        const liveUp = this.bindings.get(binding.key);
        if (!liveUp || liveUp.leaseEpoch !== expectedEpoch) return { ok: false, status: 410, error: "stale_seat_lease" };
        if (!this.verifyTerminalIdentity(liveUp)) return { ok: false, status: 403, error: "terminal_session_changed" };
        if (!this.activeHostPeer(liveUp)) return { ok: false, status: 403, error: "host_peer_unpaired" };
      }
      try {
        const res = await this.o.transport.bytes(peer, "PUT", `/rooms/federation/${encodeURIComponent(binding.roomId)}/upload?${query}`, {
          body: bytes,
          headers: { "content-type": "application/octet-stream" },
          timeoutMs: 30_000,
        });
        lastStatus = res.status;
        if (res.status === 410) {
          this.handleStaleLeaseResponse(binding, expectedEpoch, this.parseJsonBody(res.body));
          return { ok: false, status: 410, error: "stale_seat_lease" };
        }
        if (res.status === 200) {
          try {
            const parsed = JSON.parse(res.body.toString("utf8")) as Record<string, unknown>;
            if (parsed.ok === true && parsed.uploadId === uploadId) return { ok: true, status: 200 };
          } catch { /* malformed JSON: retry */ }
        } else if (res.status >= 400 && res.status < 500) {
          return { ok: false, status: res.status, error: `upload_error_${res.status}` };
        }
      } catch { /* retry */ }
    }
    return { ok: false, status: lastStatus, error: "upload_failed" };
  }

  /** Reports turn-end to Host A for the exact `deliveryIds` handed to this turn (idempotent via `opId`). */
  async sendTurnEnd(bindingKey: string, deliveryIds: readonly string[], opts: { readonly opId?: string; readonly opSeq?: number; readonly retries?: number } = {}): Promise<{ readonly ok: boolean; readonly status: number; readonly settled?: readonly string[] }> {
    const binding = this.bindings.get(bindingKey);
    if (!binding) return { ok: false, status: 410 };
    const expectedEpoch = binding.leaseEpoch;
    const hostPeer = this.activeHostPeer(binding);
    if (!hostPeer) return { ok: false, status: 403 };
    const opId = opts.opId ?? `te-${randomBytes(8).toString("hex")}`;
    const opSeq = opts.opSeq ?? this.nextOpSeq(binding.key);
    const maxAttempts = Math.max(1, (opts.retries ?? 2) + 1);

    for (let attempt = 0; attempt < maxAttempts; attempt++) {
      if (attempt > 0) {
        const liveTe = this.bindings.get(bindingKey);
        if (!liveTe || liveTe.leaseEpoch !== expectedEpoch) return { ok: false, status: 410 };
        if (!this.activeHostPeer(liveTe)) return { ok: false, status: 403 };
      }
      try {
        const res = await this.o.transport.json(hostPeer, "POST", "/rooms/federation/turn-end", {
          roomId: binding.roomId,
          member: binding.member,
          leaseEpoch: expectedEpoch,
          opId,
          opSeq,
          deliveryIds,
        }, 10_000);
        if (res.status === 410) {
          this.handleStaleLeaseResponse(binding, expectedEpoch, res.body);
          return { ok: false, status: 410 };
        }
        if (res.status === 200 && res.body.ok === true && res.body.opId === opId && Array.isArray(res.body.settled)) {
          for (const settledId of res.body.settled as string[]) {
            this.mutateInboxEntry(bindingKey, expectedEpoch, settledId, (e) => {
              e.phase = "settled";
              e.ackSent = true;
            });
          }
          return { ok: true, status: 200, settled: res.body.settled as string[] };
        }
        if (res.status >= 400 && res.status < 500) return { ok: false, status: res.status };
      } catch { /* retry */ }
    }
    return { ok: false, status: 502 };
  }

  /** On-demand incremental sync into `<home>/remote-rooms/<hostNodeId>/<roomId>/{_room,files}/`:
   *  - Serialized per `(hostFingerprint, roomId)` across ALL scopes (`all`, `record`, `files`) so overlapping syncs
   *    at the same `contentRev` can never overwrite a newer file with an older blob (#6082).
   *  - Compares real SHA-256 (never trusts equal size+mtime).
   *  - Reports failed/corrupt blob downloads explicitly and does NOT advance `mirrorRev` on partial failure (#6082).
   *  - Re-checks active binding, mirror generation, `mirrorRev`, AND latest binding `contentRev`/`clearedSeq` right
   *    before every atomic `renameSync` and prune (#6075, #6082). */
  async syncMirror(bindingKey: string, scope: "record" | "files" | "all", opts: { readonly maxBytes?: number } = {}): Promise<SyncResult> {
    const binding = this.bindings.get(bindingKey);
    if (!binding) throw new FederationError(410, "stale_seat_lease");
    if (!this.verifyTerminalIdentity(binding)) throw new FederationError(403, "terminal_session_changed");
    if (!this.activeHostPeer(binding)) throw new FederationError(403, "host_peer_unpaired");
    const mKey = this.roomMirrorKey(binding.hostFingerprint, binding.roomId);
    const prev = this.mirrorLocks.get(mKey) ?? Promise.resolve();
    let release!: () => void;
    const gate = new Promise<void>((r) => { release = r; });
    const tail = prev.then(() => gate);
    this.mirrorLocks.set(mKey, tail);
    await prev;
    try {
      const live = this.bindings.get(bindingKey);
      if (!live) throw new FederationError(410, "stale_seat_lease");
      return await this.doSyncMirror(live, scope, opts.maxBytes ?? MAX_PUT);
    } finally {
      release();
      if (this.mirrorLocks.get(mKey) === tail) this.mirrorLocks.delete(mKey);
    }
  }

  private roomKnownBounds(hostFingerprint: string, roomId: string): { readonly contentRev: number; readonly clearedSeq: number } {
    let contentRev = -1;
    let clearedSeq = 0;
    for (const b of this.bindings.values()) {
      if (!safeEqual(b.hostFingerprint, hostFingerprint) || b.roomId !== roomId) continue;
      if (b.contentRev > contentRev) contentRev = b.contentRev;
      if (b.clearedSeq > clearedSeq) clearedSeq = b.clearedSeq;
    }
    return { contentRev, clearedSeq };
  }

  private async doSyncMirror(binding: RemoteBinding, scope: "record" | "files" | "all", maxBytes: number): Promise<SyncResult> {
    const expectedEpoch = binding.leaseEpoch;
    const hostPeer = this.activeHostPeer(binding);
    if (!hostPeer) throw new FederationError(403, "host_peer_unpaired");
    if (!this.verifyTerminalIdentity(binding)) throw new FederationError(403, "terminal_session_changed");
    const mKey = this.roomMirrorKey(binding.hostFingerprint, binding.roomId);
    const startGen = this.mirrorGen.get(mKey) ?? 0;

    const mRes = await this.o.transport.json(
      hostPeer,
      "GET",
      `/rooms/federation/${encodeURIComponent(binding.roomId)}/manifest?scope=${scope}&member=${encodeURIComponent(binding.member)}&leaseEpoch=${binding.leaseEpoch}`,
      undefined,
      15_000,
    );
    if (mRes.status === 410) {
      this.handleStaleLeaseResponse(binding, expectedEpoch, mRes.body);
      throw new FederationError(410, "stale_seat_lease");
    }
    if (mRes.status !== 200 || mRes.body.ok !== true || !Array.isArray(mRes.body.entries) || typeof mRes.body.revision !== "number") {
      throw new FederationError(502, "invalid_manifest");
    }
    const manifest = mRes.body as unknown as ManifestResponse;
    const manifestCleared = typeof manifest.clearedSeq === "number" ? manifest.clearedSeq : 0;
    // Reject out-of-order stale manifest with lower revision or lower clearedSeq than already known!
    const prevRev = this.mirrorRev.get(mKey) ?? -1;
    const knownBefore = this.roomKnownBounds(binding.hostFingerprint, binding.roomId);
    if (manifest.revision < prevRev || manifest.revision < knownBefore.contentRev || manifestCleared < knownBefore.clearedSeq) {
      return { revision: Math.max(prevRev, knownBefore.contentRev), complete: manifest.complete, downloaded: 0, skipped: 0, deleted: 0, failed: 0, failedPaths: [], staleIgnored: true };
    }

    const baseDir = this.mirrorDir(binding.hostNodeId, binding.roomId);
    const recDir = join(baseDir, RECORD_DIR);
    const filesDir = join(baseDir, "files");

    let downloaded = 0, skipped = 0, deleted = 0;
    const failedPaths: string[] = [];
    const expectedRecord = new Set<string>();
    const expectedFiles = new Set<string>();

    for (const entry of manifest.entries) {
      if (entry.size > maxBytes) { skipped++; continue; }
      if (!entry.relPath || entry.relPath.startsWith("/") || entry.relPath.includes("..") || entry.relPath.includes("\\") || entry.relPath.includes("\0")) continue;
      const targetRoot = entry.kind === "record" ? recDir : filesDir;
      const targetPath = join(targetRoot, entry.relPath);
      if (entry.kind === "record") expectedRecord.add(entry.relPath);
      else expectedFiles.add(entry.relPath);

      // Compare actual local SHA-256 (catches equal-size / equal-mtime replacements!).
      if (existsSync(targetPath)) {
        try {
          const st = lstatSync(targetPath);
          if (st.isFile() && !st.isSymbolicLink() && sha256Hex(readFileSync(targetPath)) === entry.sha256) {
            skipped++;
            continue;
          }
        } catch { /* re-download */ }
      }

      let bRes: { readonly status: number; readonly body: Buffer; readonly headers: Record<string, string> };
      try {
        bRes = await this.o.transport.bytes(
          hostPeer,
          "GET",
          `/rooms/federation/${encodeURIComponent(binding.roomId)}/blob?scope=${entry.kind === "record" ? "record" : "file"}&path=${encodeURIComponent(entry.relPath)}&member=${encodeURIComponent(binding.member)}&leaseEpoch=${binding.leaseEpoch}`,
          { timeoutMs: 20_000 },
        );
      } catch {
        failedPaths.push(entry.relPath);
        continue;
      }
      if (bRes.status === 410) {
        this.handleStaleLeaseResponse(binding, expectedEpoch, this.parseJsonBody(bRes.body));
        throw new FederationError(410, "stale_seat_lease");
      }
      if (bRes.status !== 200) {
        failedPaths.push(entry.relPath);
        continue;
      }
      const actualSha = sha256Hex(bRes.body);
      const headerSha = bRes.headers["x-content-sha256"];
      if (actualSha !== entry.sha256 || (headerSha && headerSha !== actualSha)) {
        // Corrupted or mid-update mismatch — record failure, do NOT write partial/corrupt file!
        failedPaths.push(entry.relPath);
        continue;
      }

      // Re-check active binding, session identity, pairing, mirror generation, mirrorRev, AND latest binding
      // contentRev/clearedSeq RIGHT BEFORE atomic write (#6075, #6082, #6096)!
      const liveNow = this.bindings.get(binding.key);
      if (liveNow && liveNow.leaseEpoch === expectedEpoch && (!this.verifyTerminalIdentity(liveNow) || !this.activeHostPeer(liveNow))) {
        throw new FederationError(403, "binding_or_session_changed");
      }
      const knownNow = this.roomKnownBounds(binding.hostFingerprint, binding.roomId);
      if (
        (this.mirrorGen.get(mKey) ?? 0) !== startGen
        || !this.isRoomStillActive(binding.hostFingerprint, binding.roomId)
        || manifest.revision < (this.mirrorRev.get(mKey) ?? -1)
        || manifest.revision < knownNow.contentRev
        || manifestCleared < knownNow.clearedSeq
      ) {
        return { revision: Math.max(manifest.revision, knownNow.contentRev), complete: manifest.complete, downloaded, skipped, deleted, failed: failedPaths.length, failedPaths, staleIgnored: true };
      }

      mkdirSync(join(targetPath, ".."), { recursive: true, mode: 0o700 });
      const realRoot = realpathSync(targetRoot);
      const realParent = realpathSync(join(targetPath, ".."));
      if (realParent !== realRoot && !realParent.startsWith(realRoot + sep)) continue;
      const tmp = `${targetPath}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
      try {
        writeFileSync(tmp, bRes.body, { mode: 0o600 });
        renameSync(tmp, targetPath);
        downloaded++;
      } catch {
        try { rmSync(tmp, { force: true }); } catch { /* ignore */ }
        failedPaths.push(entry.relPath);
      }
    }

    // Re-check before pruning removed entries & advancing mirror revision!
    // Never advance `mirrorRev` or prune if any blob download failed (#6082)!
    const liveEnd = this.bindings.get(binding.key);
    if (liveEnd && liveEnd.leaseEpoch === expectedEpoch && (!this.verifyTerminalIdentity(liveEnd) || !this.activeHostPeer(liveEnd))) {
      throw new FederationError(403, "binding_or_session_changed");
    }
    const knownEnd = this.roomKnownBounds(binding.hostFingerprint, binding.roomId);
    if (
      (this.mirrorGen.get(mKey) ?? 0) !== startGen
      || !this.isRoomStillActive(binding.hostFingerprint, binding.roomId)
      || manifest.revision < knownEnd.contentRev
      || manifestCleared < knownEnd.clearedSeq
    ) {
      return { revision: Math.max(manifest.revision, knownEnd.contentRev), complete: manifest.complete, downloaded, skipped, deleted, failed: failedPaths.length, failedPaths, staleIgnored: true };
    }
    if (failedPaths.length === 0 && manifest.revision >= (this.mirrorRev.get(mKey) ?? -1)) {
      this.mirrorRev.set(mKey, manifest.revision);
      if ((scope === "record" || scope === "all") && existsSync(recDir)) {
        deleted += this.pruneExtraFiles(recDir, expectedRecord);
      }
      // Only prune local shared-folder mirror when manifest is COMPLETE (`more === false`)!
      if ((scope === "files" || scope === "all") && manifest.complete && existsSync(filesDir)) {
        deleted += this.pruneExtraFiles(filesDir, expectedFiles);
      }
    }

    return { revision: manifest.revision, complete: manifest.complete, downloaded, skipped, deleted, failed: failedPaths.length, failedPaths };
  }

  private isRoomStillActive(hostFingerprint: string, roomId: string): boolean {
    return [...this.bindings.values()].some((b) => safeEqual(b.hostFingerprint, hostFingerprint) && b.roomId === roomId);
  }

  private pruneExtraFiles(rootDir: string, expected: ReadonlySet<string>): number {
    let removed = 0;
    const walk = (dir: string): void => {
      for (const name of readdirSync(dir)) {
        if (name.startsWith(".") || name.endsWith(".tmp")) continue;
        const full = join(dir, name);
        let st;
        try { st = lstatSync(full); } catch { continue; }
        if (st.isSymbolicLink()) continue;
        if (st.isDirectory()) { walk(full); continue; }
        const rel = relative(rootDir, full).split(sep).join("/");
        if (!expected.has(rel)) {
          try { rmSync(full, { force: true }); removed++; } catch { /* ignore */ }
        }
      }
    };
    walk(rootDir);
    return removed;
  }

  /** Pulls one explicit message attachment on demand (`scope=attachment`) into `<mirror>/attachments/` (outside
   *  `files/` so `syncMirror("all")` shared-folder pruning NEVER deletes attachments already handed to a session; #6094). */
  async fetchAttachment(bindingKey: string, hostFilePath: string, maxBytes = AUTO_SYNC_MAX_BYTES): Promise<string | null> {
    const binding = this.bindings.get(bindingKey);
    if (!binding) return null;
    const expectedEpoch = binding.leaseEpoch;
    const startCleared = binding.clearedSeq;
    const hostPeer = this.activeHostPeer(binding);
    if (!hostPeer || !this.verifyTerminalIdentity(binding)) return null;
    const mKey = this.roomMirrorKey(binding.hostFingerprint, binding.roomId);
    const startGen = this.mirrorGen.get(mKey) ?? 0;

    const bRes = await this.o.transport.bytes(
      hostPeer,
      "GET",
      `/rooms/federation/${encodeURIComponent(binding.roomId)}/blob?scope=attachment&path=${encodeURIComponent(hostFilePath)}&member=${encodeURIComponent(binding.member)}&leaseEpoch=${expectedEpoch}`,
      { timeoutMs: 15_000 },
    );
    if (bRes.status === 410) {
      this.handleStaleLeaseResponse(binding, expectedEpoch, this.parseJsonBody(bRes.body));
      return null;
    }
    if (bRes.status !== 200 || bRes.body.length > maxBytes) return null;
    const sha = sha256Hex(bRes.body);
    const headerSha = bRes.headers["x-content-sha256"];
    if (headerSha && headerSha !== sha) return null;
    const liveAfter = this.bindings.get(bindingKey);
    if (
      !liveAfter
      || liveAfter.leaseEpoch !== expectedEpoch
      || liveAfter.clearedSeq > startCleared
      || !this.activeHostPeer(liveAfter)
      || !this.verifyTerminalIdentity(liveAfter)
      || (this.mirrorGen.get(mKey) ?? 0) !== startGen
      || !this.isRoomStillActive(liveAfter.hostFingerprint, liveAfter.roomId)
    ) return null;

    const attachDir = join(this.mirrorDir(liveAfter.hostNodeId, liveAfter.roomId), "attachments");
    mkdirSync(attachDir, { recursive: true, mode: 0o700 });
    const safeName = `${sha.slice(0, 12)}-${basename(hostFilePath).replace(/[^a-zA-Z0-9._-]/g, "_")}`;
    const dest = join(attachDir, safeName);
    const tmp = `${dest}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
    writeFileSync(tmp, bRes.body, { mode: 0o600 });
    renameSync(tmp, dest);
    return dest;
  }
}

export type SyncResult = {
  readonly revision: number;
  readonly complete: boolean;
  readonly downloaded: number;
  readonly skipped: number;
  readonly deleted: number;
  readonly failed: number;
  readonly failedPaths: readonly string[];
  readonly staleIgnored?: boolean;
};

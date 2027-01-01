/** Chat Room for the screens (docs/chatroom-v0.md §2, §10): the rooms, a room with its seats and what was said, the
 *  user making rooms, seating sessions that run on this node, and speaking. Who a seat is now — its agent, model,
 *  profile, folder, and its state in the room's words (§6.1) — is read from its terminal each time; a seat whose
 *  terminal is gone shows as it was when it sat down, `exited`.
 *
 *  The screens ask again and again: every list is under a version of its content (`versionedJson`), so an unchanged
 *  room costs nothing. */

import { closeSync, existsSync, fstatSync, openSync, readSync, realpathSync } from "node:fs";
import { basename } from "node:path";
import { Readable } from "node:stream";
import type { Context, Hono } from "hono";
import { z } from "zod";
import { EFFORT } from "../harness/efforts.js";
import { PERMISSION_MODES } from "../terminals/host.js";
import { remoteCaller } from "../core/caller.js";
import { canonicalPath, isWithin, lineage } from "../core/paths.js";
import { isRoomAttachmentDenied } from "../core/protected.js";
import { contentType } from "../files/names.js";
import { readable } from "../files/browse.js";
import { MAX_NAME, MAX_PUT, MAX_TEXT, MAX_TOPIC, RoomError, type Message, type Room, type Seat, type SeatRemote, type SeatSession, type SeatStats, type SeatWas } from "../rooms/store.js";
import type { FederationHost } from "../rooms/federation.js";
import type { Running } from "../rooms/follow.js";
import { resumeEnded, resumeSeat } from "../rooms/kit.js";
import { YOU } from "../rooms/names.js";
import { SAFEGUARD_REWIND } from "../rooms/settings.js";
import { when } from "../rooms/when.js";
import { classicFrom, defaultBg, EMOJI, FACES, pixelFrom, type ClassicAvatar, type PixelAvatar } from "../rooms/avatars.js";
import { PIXEL_ART } from "../rooms/avatarArt.js";
import { WAITER_RECONNECTING, type SeatCard, type SeatLive, type SeatState, type WaiterState } from "../rooms/state.js";

export type { SeatCard, SeatState } from "../rooms/state.js";
import { goesOnWith, isTypingOnlySayBlock, SAY_BLOCK_REASONS, type TerminalHost, type TerminalInfo } from "../terminals/host.js";
import { asksTrust } from "../terminals/screenChoices.js";
import { KIT_BROWSER_HARNESSES } from "../terminals/launch.js";
import { profileModelLists } from "./profileModels.js";
import { rangeOf, viewerFor } from "./browse.js";
import { LIFETIME_MAX_MS, LIFETIME_MIN_MS } from "../rooms/lifetime.js";
import { roomOrg } from "./roomOrg.js";
import { closeSeat, dissolveRoom, owesHandoff } from "../rooms/kit.js";
import { parseBody, sessionLocks, versionedJson, type ApiDeps } from "./shared.js";
import { hostname } from "node:os";
import { exportRoom, importRoom } from "../rooms/carry.js";
import { recalledLine } from "./roomRewind.js";
import { stageItemFor, type StageSources } from "../rooms/stage.js";
import { terminalBrowserTabs } from "./browser.js";
import { MAX_ZIP } from "../rooms/zip.js";

export type SeatView = {
  /** Tells it from every other member, also one that has its name later (store.ts `Seat.member`). */
  readonly member: string;
  readonly handle: string; readonly kind: "user" | "session"; readonly terminal: string | null;
  readonly face: Seat["face"]; readonly joinedAt: number; readonly addedBy: string;
  readonly canAdd: boolean; readonly byAgent: boolean; readonly left: number | null;
  /** Muted by an admin or the user (§6.2): it reads and works but may not post or write the notes. */
  readonly muted: boolean; readonly mutedBy: string | null;
  /** Its conversation was taken back last (撤回, a safeguard's refusal): `marked` until the user has seen it. */
  readonly rewound: { readonly at: number; readonly why: "recall" | "safeguard"; readonly seq: number; readonly marked: boolean } | null;
  readonly state: SeatState | null; readonly card: SeatCard | null;
  /** How many of the room's messages it has not read yet (said since it sat down, by others); null for the user. */
  readonly unread: number | null;
  /** What its own screen asks now, when it shows a list to choose from (Claude Code's "trust this folder?" at its
   *  start): the question and the rows. Answered with `POST /terminals/:id/choices`, or for all at once with
   *  `POST /rooms/:id/trust`. Null: nothing. */
  readonly asks: { readonly title: string; readonly options: readonly string[]; readonly selected: number; readonly trust: boolean } | null;
  /** What the seat has cost so far as the room counts it (store.ts `SeatStats`); null for the user. */
  readonly stats: SeatStats | null;
  /** Its session has the Chatroom Kit (§6): it can speak in the room and be woken. False for one started before
   *  there was a Kit, until it is resumed; null for the user. */
  readonly kit: boolean | null;
  /** Brought with its room from another node (rooms/carry.ts): that node's name. It has no terminal here until a
   *  session of this node takes the seat (`POST /rooms/:id/seats/:handle/terminal`). Null: it sat down here. */
  readonly from: string | null;
  /** Its agent is compacting its context now (user #344: 这个 session 实际上在 compact，这时候要显示 compacting). */
  readonly compacting: boolean;
  /** Its last turn ended in an error (the service out of reach, a limit) and it has not worked since (user #350:
   *  网络失败的时候点一下重试): when, and the error's line. Null: it did not, or it has gone on. */
  readonly failed: { readonly at: number; readonly line: string; /** The session it failed in: a Retry names it. */ readonly session: string | null } | null;
  /** It waits to try its service again, as its own screen counts it: what, when, which try. */
  readonly retrying: { readonly text: string; readonly retryAt: number | null; readonly attempt: string | null } | null;
  /** Paired peer node id for cross-node federated seats (#6229); absent on local seats. */
  readonly nodeId?: string;
  /** True when the session's active turn belongs to another room or direct terminal input (#636, #6229). */
  readonly elsewhere?: boolean;
  /** When `state === "idle"` yet `host.say` cannot deliver right now: why (never contains terminal input text). */
  readonly sayBlocked?: string;
};

/** One thing that waits on the user's hand (`GET /rooms/attention`). */
export type AttentionItem = {
  readonly room: string; readonly roomName: string;
  readonly kind: "trust" | "asks" | "permission" | "blocked" | "question" | "rounds";
  readonly handle?: string | null; readonly terminal?: string; readonly nodeId?: string; readonly task?: number; readonly seq?: number;
  readonly text: string; readonly at: number;
};

const TROUBLE_NOTICE = "trouble";
/** Agents that list their tools once, at their start. */
const LISTS_ONCE: ReadonlySet<string> = new Set(["codex", "opencode", "grok", "agy"]);

/** A terminal's state in the room's words. What its screen says of reaching its service again comes first: it is at
 *  work or resting all the same, and can not answer. */
export function seatState(info: TerminalInfo | null): SeatState {
  if (!info || info.status === "exited") return "exited";
  if (info.notices.some((n) => n.id === TROUBLE_NOTICE)) return "reconnecting";
  // Its own screen asks something (a list to choose from: "trust this folder?" at its start): it needs the user — not a
  // list the person at its screen opened (`/model`, user #2547).
  if (info.choices && !info.choices.own && info.status !== "working") return "waiting";
  return info.status === "working" ? "busy" : info.status;
}

export function wasOf(info: TerminalInfo): SeatWas {
  return { agent: info.harness, name: info.name, cwd: info.workdir, model: info.modelNow ?? info.model, profile: info.profile?.name ?? null, ...(info.profile?.color ? { color: info.profile.color } : {}) };
}

/** The row that says yes to "do you trust this folder?", when that is what a terminal's screen asks; null: it asks
 *  something else, or nothing. Only this one question is ever answered for several sessions at once. */
export function trustYes(info: TerminalInfo): { readonly pick: number; readonly label: string } | null {
  const asked = info.choices;
  if (!asked || !asksTrust(asked)) return null;
  const pick = asked.options.findIndex((o) => /^yes\b/i.test(o.label.trim()));
  return pick < 0 ? null : { pick, label: asked.options[pick]!.label };
}

/** The agent's session behind a terminal, as a seat keeps it (§6.2); null until the agent has said its id. */
export function sessionOf(info: TerminalInfo): SeatSession | null {
  if (!info.agentSessionId) return null;
  // As it goes on (user #2273): the model chosen, not one Claude Code fell back to; how it asks now.
  const { model, mode } = goesOnWith(info);
  return { id: info.agentSessionId, cwd: info.cwd, mode, ...(model ? { model } : {}), ...(info.effort ? { effort: info.effort } : {}), ...(info.profile?.id ? { profile: info.profile.id } : {}) };
}

/** A terminal as the rooms follow it (rooms/follow.ts). */
export function runningOf(info: TerminalInfo): Running {
  const session = sessionOf(info);
  return { id: info.id, exited: info.status === "exited", session: info.agentSessionId, resumedFrom: info.resumedFrom, forked: info.forked, ...(info.attachedBg || info.startingRecover ? { attachedBg: true } : {}), cwd: info.cwd, was: wasOf(info), ...(session?.mode ? { mode: session.mode } : {}), ...(session?.model ? { model: session.model } : {}), ...(session?.effort ? { effort: session.effort } : {}), ...(session?.profile ? { profile: session.profile } : {}) };
}

/** Why an idle terminal cannot take a room message right now; null when it can (or is not idle). Never contains
 *  terminal input text (lead #2895, review #2902). When `waiter === "live"`, a listening hook program delivers
 *  directly without typing; when `waiter === "grace"`, delivery holds during `GONE_MS` for the program to reconnect. */
export function seatSayBlocked(info: TerminalInfo | null, waiter: WaiterState = "none"): string | null {
  if (!info) return null;
  const state = seatState(info);
  if (state === "waiting" && info.sayBlocked === SAY_BLOCK_REASONS.agyRating) return info.sayBlocked;
  if (state !== "idle") return null;
  const reason = info.sayBlocked !== undefined
    ? info.sayBlocked
    : (info.permissions?.length ? SAY_BLOCK_REASONS.waiting : info.choices?.own ? SAY_BLOCK_REASONS.choices : null);
  if (reason && !isTypingOnlySayBlock(reason)) return reason;
  if (waiter === "live") return null;
  if (waiter === "grace" || info.acp) return WAITER_RECONNECTING;
  return reason;
}

/** A terminal as a seat is now, for the rooms' own work (delivery, the Kit). */
export function seatLive(info: TerminalInfo | null, waiter: WaiterState = "none"): SeatLive | null {
  if (!info) return null;
  const state = seatState(info);
  const sayBlocked = state === "idle" || state === "waiting" ? seatSayBlocked(info, waiter) : null;
  return {
    state,
    card: { ...wasOf(info), mode: info.modeNow ?? info.mode, node: null, ...(info.effort ? { effort: info.effort } : {}), ...(info.profile?.id ? { profileId: info.profile.id } : {}), ...(info.sets ? { sets: true } : {}) },
    ...(sayBlocked ? { sayBlocked } : {}),
    ...(sayBlocked && (sayBlocked === WAITER_RECONNECTING || isTypingOnlySayBlock(sayBlocked)) ? { sayBlockedTypingOnly: true } : {}),
    ...(info.attachedBg ? { attachedBg: true as const } : {}),
    ...(info.lastOutputAt ? { lastOutputAt: info.lastOutputAt } : {}),
    ...((info.activity || info.progress || info.subagents?.length || info.retry || info.permissions?.length || info.choices || info.restartPending || info.startingRecover) ? { activeBackground: true as const } : {}),
    ...(info.acp ? { acp: true as const } : {}),
  };
}

export function seatView(seat: Seat, host: TerminalHost | undefined, kit?: (terminal: string) => boolean, stats?: SeatStats, unread = 0, waiter: WaiterState = "none", fedHost?: FederationHost): SeatView {
  const info = seat.terminal ? host?.get(seat.terminal) ?? null : null;
  const base = { member: seat.member, handle: seat.handle, kind: seat.kind, terminal: seat.terminal ?? seat.remote?.terminal ?? null, face: seat.face, joinedAt: seat.joinedAt, addedBy: seat.addedBy, canAdd: seat.canAdd, byAgent: seat.byAgent, left: seat.left ?? null, muted: seat.muted !== undefined, mutedBy: seat.muted?.by ?? null,
    rewound: seat.rewound ? { at: seat.rewound.at, why: seat.rewound.why, seq: seat.rewound.seq, marked: seat.rewound.marked } : null };
  if (seat.kind === "user") return { ...base, state: null, card: null, kit: null, stats: null, asks: null, unread: null, from: null, compacting: false, failed: null, retrying: null };
  if (seat.remote) {
    const remoteSeat = seat as Seat & { readonly remote: SeatRemote };
    const was = seat.was ?? null;
    const live = seat.left !== undefined ? null : fedHost?.remoteLive(remoteSeat) ?? null;
    const state: SeatState = seat.left !== undefined ? "exited" : (live?.state ?? "offline");
    const elsewhere = seat.left === undefined && live?.elsewhere === true;
    const card: SeatCard | null = live?.card
      ? { ...live.card, node: seat.remote.nodeName }
      : (was ? { ...was, mode: null, node: seat.remote.nodeName } : null);
    const asks = !elsewhere && state !== "exited" && state !== "offline" ? (live?.asks ?? null) : null;
    // While idle, `sayBlocked` (unsent draft, `/model` picker, waiter reconnecting) blocks every room; only suppress
    // waiting-state `sayBlocked` when `elsewhere === true` (#6229).
    const sayBlocked = state === "idle" ? (live?.sayBlocked ?? null) : (!elsewhere && state === "waiting" ? (live?.sayBlocked ?? null) : null);
    const compacting = !elsewhere && state === "busy" && live?.compacting === true;
    const failed = !elsewhere && state !== "busy" && state !== "exited" && state !== "offline" ? (live?.failed ?? null) : null;
    const retrying = !elsewhere && state !== "exited" && state !== "offline" ? (live?.retrying ?? null) : null;
    return {
      ...base,
      nodeId: seat.remote.nodeId,
      from: seat.remote.nodeName,
      compacting,
      failed,
      retrying,
      state,
      ...(sayBlocked ? { sayBlocked } : {}),
      ...(elsewhere ? { elsewhere: true } : {}),
      card,
      kit: true,
      stats: stats ?? { wakes: 0, chars: 0, posts: 0, calls: 0 },
      unread,
      asks,
    };
  }
  const was = info ? wasOf(info) : seat.was ?? null;
  const from = seat.imported?.node || null;
  const turn = info && seat.terminal ? host?.lastTurn?.(seat.terminal) ?? null : null;
  const failed = info && info.status !== "working" && info.status !== "exited" && turn && !turn.ok && !turn.retrying && turn.at >= info.statusSince - 5_000 ? { at: turn.at, line: turn.line.slice(0, 300), session: turn.session ?? null } : null;
  const sayBlocked = seatSayBlocked(info, waiter);
  const cardEffort = info ? info.effort : seat.session?.effort ?? null;
  const cardProfileId = info ? info.profile?.id ?? null : seat.session?.profile ?? null;
  return { ...base, from, compacting: info?.status === "working" && info.activity?.tool === "Compact", failed, retrying: info?.retry ?? null, state: seatState(info), ...(sayBlocked ? { sayBlocked } : {}), card: was ? { ...was, mode: info ? info.modeNow ?? info.mode : null, node: info ? null : from, ...(cardEffort ? { effort: cardEffort } : {}), ...(cardProfileId ? { profileId: cardProfileId } : {}), ...(info?.sets ? { sets: true } : {}) } : null, kit: seat.terminal && info && kit ? kit(seat.terminal) : false, stats: stats ?? { wakes: 0, chars: 0, posts: 0, calls: 0 }, unread,
    asks: info?.choices && info.status !== "exited" ? { title: info.choices.title, options: info.choices.options.map((o) => o.label), selected: info.choices.selected, trust: trustYes(info) !== null } : null };
}

const Create = z.object({ name: z.string().max(MAX_NAME * 4), topic: z.string().max(MAX_TOPIC * 4).optional(), terminals: z.array(z.string().min(1).max(100)).max(16).optional() }).strict();
// `endsAt`: the room's lifetime (rooms/lifetime.ts, user #252) — null takes it off; a time sets it (5 minutes to 30 days on).
const Update = z.object({ name: z.string().max(MAX_NAME * 4).optional(), topic: z.string().max(MAX_TOPIC * 4).optional(), paused: z.boolean().optional(), quiet: z.boolean().nullable().optional(), roundsLimit: z.number().int().min(2).max(100).optional(), endsAt: z.number().int().nullable().optional(), pinned: z.boolean().optional() }).strict();
const ClearRoom = z.object({ after: z.number().int().min(0).optional() }).strict();
const AddSeat = z.object({ terminal: z.string().min(1).max(100), nodeId: z.string().min(1).max(64).optional(), canAdd: z.boolean().optional() }).strict();
const SetSeat = z.object({ canAdd: z.boolean().optional(), muted: z.boolean().optional(), name: z.string().min(1).max(100).optional(), rewindSeen: z.literal(true).optional() }).strict()
  .refine((o) => o.canAdd !== undefined || o.muted !== undefined || o.name !== undefined || o.rewindSeen !== undefined, "nothing to change");
const Say = z.object({ text: z.string().max(MAX_TEXT * 2), replyTo: z.number().int().positive().optional(), files: z.array(z.string().min(1).max(4096)).max(10).optional(), expects: z.enum(["none", "answer"]).optional(), task: z.number().int().positive().optional(), topic: z.number().int().positive().optional(), alsoRoom: z.boolean().optional() }).strict();
/** An app's own number for a message it sends (lead #2490). */
const CID = /^[A-Za-z0-9_-]{8,64}$/;
/** A topic closed (`closed`: what it came to; null: open again), followed or not, read this far (user #568). */
const TopicMark = z.object({ closed: z.string().max(1000).nullable().optional(), follow: z.boolean().optional(), seen: z.number().int().nonnegative().optional() }).strict();
const WriteNotes = z.object({ text: z.string().max(100_000) }).strict();
/** The most deleted in one go, and the most numbers `messages/numbers` gives (all of a member's, user #4742); with
 *  `rewind` fewer: each is looked for in the members' records. */
const DELETE_MOST = 5000, REWIND_MOST = 200;
/** Several messages deleted at once (user #4561): as one is, by `tell` or `rewind`. */
const DeleteMany = z.object({ seqs: z.array(z.number().int().positive()).min(1).max(DELETE_MOST), tell: z.boolean().optional(), rewind: z.boolean().optional() }).strict()
  .refine((b) => !b.rewind || new Set(b.seqs).size <= REWIND_MOST, { message: `一次最多撤回 ${REWIND_MOST} 条，再多只能删除` });
const Read = z.object({ seq: z.number().int().nonnegative() }).strict();
const TakeSeat = z.object({ terminal: z.string().min(1).max(100) }).strict();
const RemoteModelId = z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._:/[\]-]{0,199}$/, "not a model id");
const RemoteSessionId = z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._-]{0,199}$/, "not a session id");
const RemoteEffort = z.string().regex(EFFORT, "not a level");
const RemoteRetryBody = z.object({ session: RemoteSessionId.nullable(), failedAt: z.number() }).strict();
const RemoteContinueAsBody = z.object({
  profile: z.string().regex(/^[a-z0-9]{6,16}$|^default$/),
  model: RemoteModelId.optional(),
  effort: RemoteEffort.optional(),
  mode: z.enum(PERMISSION_MODES).optional(),
  allowContextTransfer: z.boolean().optional(),
}).strict();
const StagePut = z.object({ kind: z.enum(["tab", "terminal", "file"]), handle: z.string().min(1).max(100).optional(), tab: z.string().max(500).optional(), path: z.string().max(4096).optional() }).strict();
/** What a terminal's own programs ask (the Kit's tool server, the agent's waiting program). */
const Asked = z.discriminatedUnion("op", [
  z.object({ op: z.literal("tools") }),
  z.object({ op: z.literal("watch"), version: z.string().max(2000) }),
  z.object({ op: z.literal("call"), name: z.string().min(1).max(100), args: z.record(z.string(), z.unknown()).optional() }),
  z.object({ op: z.literal("wait"), handoffs: z.array(z.string().max(100)).max(100).optional() }),
  z.object({ op: z.literal("browser") }),
]);
/** How long a `watch` is held, and how often it looks. */
const WATCH_MS = 3 * 60_000, WATCH_STEP_MS = 1500;

/** How many messages a room is read with when no `after` is given. */
const PAGE = 200;

export function mountRooms(app: Hono, deps: ApiDeps): void {
  const rooms = deps.rooms;
  if (!rooms) return;
  const host = (): TerminalHost | undefined => deps.terminals?.host;
  const hasKit = (terminal: string): boolean => deps.roomKit?.has(terminal) ?? false;

  const refused = (c: { json: (body: unknown, status: 400 | 403 | 404 | 409 | 503) => Response }, err: unknown): Response => {
    if (err instanceof RoomError) return c.json({ error: err.message }, err.status);
    throw err;
  };

  const waiterOf = (terminal: string | undefined): WaiterState => (terminal ? deps.roomDelivery?.waiterState(terminal) ?? "none" : "none");
  const seatsOf = (room: Room): SeatView[] => { const unread = rooms.unreadCounts(room.id); return room.seats.map((seat) => {
    const raw = seatView(seat, host(), hasKit, room.stats[seat.handle], seat.kind === "session" && seat.left === undefined ? unread.get(seat.handle) ?? 0 : 0, waiterOf(seat.terminal), deps.roomFederation?.host);
    // Working, for another room's message or the user's word in its terminal (user #636, #6229): not typing/asking here.
    const localElsewhere = seat.kind === "session" && !!seat.terminal && !!deps.roomDelivery && !deps.roomDelivery.workingFor(seat.terminal, room.id);
    const cleaned = localElsewhere
      ? (() => {
        // Keep `sayBlocked` while `idle` (unsent draft / `/model` picker blocks every room); only suppress while `waiting` (#6229).
        if (raw.state === "idle") {
          return { ...raw, asks: null, compacting: false, failed: null, retrying: null, elsewhere: true as const };
        }
        const { sayBlocked: _sb, ...rest } = raw;
        return { ...rest, asks: null, compacting: false, failed: null, retrying: null, elsewhere: true as const };
      })()
      : raw;
    const view = { ...cleaned, avatar: rooms.avatarOf(seat), ...(seat.kind === "user" ? { name: rooms.userName() } : {}) };
    // What it is called now is kept for the day its terminal is gone.
    if (seat.terminal && view.card && seat.left === undefined && host()?.get(seat.terminal)) {
      const { mode: _mode, node: _node, ...was } = view.card;
      rooms.remember(room.id, seat.handle, was);
    }
    return view;
  }); };

  // The rounds between sessions are no longer told (user #575, 2026-11-26: 这个提示完全没必要): always null, so no screen
  // shows the notice, the list's mark or the attention row; the field stays for the screens that read it.
  const roundsOf = (_room: Room): number | null => null;

  // 等你处理 (2026-11-24): what in a room waits on the user's hand — a member's screen asking (trust this folder,
  // or a list to choose from), a member waiting on a permission, a task stuck, a question put to the user and not
  // answered yet, sessions that talked long with no word from the user. Newest first.
  const attentionOf = (room: Room): AttentionItem[] => {
    const items: AttentionItem[] = [];
    const base = { room: room.id, roomName: room.name };
    for (const seat of room.seats) {
      if (seat.kind !== "session" || seat.left !== undefined) continue;
      if (seat.remote) {
        const live = deps.roomFederation?.host.remoteLive(seat as Seat & { readonly remote: SeatRemote });
        if (!live || live.elsewhere || live.state === "exited" || live.state === "offline") continue;
        if (live.asks) items.push({ ...base, kind: live.asks.trust ? "trust" : "asks", handle: seat.handle, terminal: seat.remote.terminal, nodeId: seat.remote.nodeId, text: live.asks.title, at: live.updatedAt });
        else if (live.state === "waiting") items.push({ ...base, kind: "permission", handle: seat.handle, terminal: seat.remote.terminal, nodeId: seat.remote.nodeId, text: "", at: live.updatedAt });
        continue;
      }
      if (!seat.terminal) continue;
      // Only attribute waiting/asks/permission to the room whose turn it is (#6229).
      if (deps.roomDelivery && !deps.roomDelivery.workingFor(seat.terminal, room.id)) continue;
      const info = host()?.get(seat.terminal) ?? null;
      if (!info || info.status === "exited") continue;
      // A list the person at its screen opened (`/model`) waits on nobody else (user #2547).
      if (info.choices && !info.choices.own) items.push({ ...base, kind: trustYes(info) ? "trust" : "asks", handle: seat.handle, terminal: seat.terminal, text: info.choices.title, at: info.lastOutputAt });
      else if (info.status === "waiting") items.push({ ...base, kind: "permission", handle: seat.handle, terminal: seat.terminal, text: "", at: info.lastOutputAt });
    }
    for (const t of room.tasks) if (t.state === "blocked") items.push({ ...base, kind: "blocked", task: t.n, ...(t.topic === undefined ? {} : { topic: t.topic }), handle: t.owner ?? null, text: `${t.title}${t.note ? `：${t.note}` : ""}`, at: t.updatedAt });
    for (const m of rooms.questionsForYou(room.id)) items.push({ ...base, kind: "question", seq: m.seq, handle: m.from, ...(m.task === undefined ? {} : { task: m.task }), text: m.text.slice(0, 200), at: m.at });
    const rounds = roundsOf(room);
    if (rounds !== null) items.push({ ...base, kind: "rounds", text: String(rounds), at: rooms.last(room.id)?.at ?? room.createdAt });
    return items;
  };

  /** Up to which message the user cleared the room, for the screens and what they keep: all up to it is gone. */
  const clearedOf = (room: Room) => (room.cleared ? { cleared: { at: room.cleared.at, seq: room.cleared.seq } } : {});
  const summary = (room: Room) => {
    const last = rooms.last(room.id);
    const unread = rooms.unread(room.id);
    const seats = room.seats.filter((s) => s.left === undefined);
    return {
      ...clearedOf(room), id: room.id, name: room.name, topic: room.topic, paused: room.paused, ...(room.quiet === undefined ? {} : { quiet: room.quiet }), createdAt: room.createdAt,
      ...(room.desk ? { desk: true } : {}),
      ...(room.byDesk ? { byDesk: true } : {}),
      ...(room.endsAt === undefined ? {} : { endsAt: room.endsAt }),
      ...(room.pinnedAt === undefined ? {} : { pinnedAt: room.pinnedAt }),
      members: seats.length,
      // The sessions seated here: a screen that offers sessions to seat says which rooms each already sits in
      // (it may sit in several).
      terminals: seats.flatMap((s) => (s.terminal ? [s.terminal] : [])),
      // The room's picture is made of its first members' (user #412: 根据群成员头像生成一个群头像): four at most, in
      // the order they sat down, each with the avatar its session chose.
      faces: seats.filter((s) => s.kind === "session").slice(0, 4).map((s) => ({ handle: s.handle, kind: s.kind, face: s.face, avatar: rooms.avatarOf(s) })),
      last: last ? { seq: last.seq, from: last.from, text: last.deleted ? "（已删除）" : last.text.slice(0, 200), at: last.at } : null,
      unread: unread.count, forYou: unread.forYou,
      // Its sessions at work right now: the list marks the room (user #269).
      // At work for this room (user #636, #6229): local & cross-node remote seats woken by another room are excluded.
      working: seats.filter((s) => {
        if (s.kind !== "session") return false;
        if (s.remote) {
          const live = deps.roomFederation?.host.remoteLive(s as Seat & { readonly remote: SeatRemote });
          return live?.state === "busy" && !live.elsewhere;
        }
        return !!s.terminal && host()?.get(s.terminal)?.status === "working" && (deps.roomDelivery?.workingFor(s.terminal, room.id) ?? true);
      }).length,
      // Sessions have been talking among themselves for this many messages with no word from the user (§7); null
      // under the room's limit.
      rounds: roundsOf(room),
      // §9: how the room's work stands.
      attention: attentionOf(room).length,
      tasks: { todo: room.tasks.filter((t) => t.state === "todo").length, doing: room.tasks.filter((t) => t.state === "doing").length, done: room.tasks.filter((t) => t.state === "done").length },
    };
  };

  const whole = (room: Room, messages: readonly Message[]) => ({
    room: { id: room.id, name: room.name, topic: room.topic, paused: room.paused, ...(room.quiet === undefined ? {} : { quiet: room.quiet }), ...(room.desk ? { desk: true } : {}), ...(room.endsAt === undefined ? {} : { endsAt: room.endsAt }), createdAt: room.createdAt, createdBy: room.createdBy, lastSeq: room.lastSeq, readSeq: room.readSeq, ...clearedOf(room), rounds: roundsOf(room), roundsLimit: room.roundsLimit },
    seats: seatsOf(room), messages, topics: rooms.topicsOf(room.id), threads: rooms.threadsOf(room.id), receipts: room.receipts, stage: room.stage ?? [], notes: room.notes, folder: rooms.folder(room.id), tasks: room.tasks, taskStats: room.taskStats, claims: rooms.claims(room.id), reads: room.reads,
  });

  const seat = (roomId: string, terminal: string, canAdd: boolean | undefined): Seat => {
    const info = host()?.get(terminal);
    if (!info) throw new RoomError(404, "这个节点上没有这个会话");
    if (info.status === "exited") throw new RoomError(409, "这个会话已经结束，恢复之后再拉进来");
    if (info.attachedBg) throw new RoomError(409, "Claude 后台查看终端不能加入群聊");
    if (info.harness === "agy") {
      const agyId = info.agentSessionId ?? info.resumedFrom ?? null;
      if (agyId && sessionLocks(deps).has(`agy:${agyId}`)) {
        throw new RoomError(409, "这个 Antigravity 会话正在退回中，请稍后再拉入群聊");
      }
    }
    const seated = rooms.seat(roomId, { terminal, was: wasOf(info), ...(canAdd === undefined ? {} : { canAdd }) });
    // Persist verified agy session on creation so a terminal removed before `follow()` never leaves an un-noted seat (#7715).
    const verifiedSession = info.harness === "agy" ? sessionOf(info) : null;
    if (verifiedSession) {
      try {
        rooms.note(roomId, seated.handle, verifiedSession);
      } catch { /* best effort */ }
      return rooms.get(roomId).seats.find((s) => s.handle === seated.handle) ?? seated;
    }
    return seated;
  };

  // The dispatch desk first (调度台), then the newest talked-in.
  app.get("/rooms", (c) => versionedJson(c, { rooms: [...rooms.list()].sort((a, b) => Number(b.desk === true) - Number(a.desk === true)).map(summary) }));

  // The avatar library (avatars.ts), for the screens' pickers.
  app.get("/rooms/avatars", (c) => c.json({ faces: FACES, art: PIXEL_ART, emoji: EMOJI.map((emoji, i) => ({ id: `e${i + 1}`, emoji })) }));

  // Everything in every room that waits on the user (等你处理), newest first.
  // The topics the user follows, in every room (user #782: 左边栏加「话题」一组). Each with the faces of who wrote its
  // last replies and of its owner, the user's with the name they go by (user #2355: with no room's seats at hand, the
  // phones drew the user as the default YOU, named You, and everyone else by their initials).
  app.get("/rooms/topics", (c) => {
    const byId = new Map(rooms.list().map((r) => [r.id, r] as const));
    const name = rooms.userName();
    return versionedJson(c, { topics: rooms.followedTopics().map((t) => {
      const handles = new Set([...t.recent.map((r) => r.from), t.last.from, ...(t.task?.owner ? [t.task.owner] : [])]);
      // A handle's seat here now, else the one that left under it.
      const seats = new Map<string, Seat>();
      for (const s of byId.get(t.room)?.seats ?? []) if (handles.has(s.handle) && (!seats.has(s.handle) || s.left === undefined)) seats.set(s.handle, s);
      const faces = [...seats.values()].map((s) => ({ handle: s.handle, kind: s.kind, face: s.face, avatar: rooms.avatarOf(s), ...(s.kind === "user" ? { name } : {}) }));
      return { ...t, faces };
    }) });
  });
  app.get("/rooms/attention", (c) => c.json({ items: rooms.list().flatMap(attentionOf).sort((a, b) => b.at - a.at) }));

  // Which models a session may start a session on, per profile (rooms/policy.ts): every agent's models and profiles,
  // and for each profile the models the user has turned off. Before `/rooms/:id`: "models" is not a room.
  app.get("/rooms/models", async (c) => {
    if (!deps.callLocal || !deps.roomPolicy) return c.json({ error: "not available" }, 503);
    const [terminals, profiles] = await Promise.all([deps.callLocal("GET", "/terminals"), deps.callLocal("GET", "/profiles")]);
    const all = await profileModelLists.all(deps.callLocal, terminals.body, profiles.body);
    return c.json({ agents: Object.fromEntries(Object.entries(all).map(([agent, of]) => [agent, {
      models: of.profiles.find((p) => p.source === "agent")?.models ?? [],
      current: of.current,
      profiles: of.profiles.map((p) => ({ ...p, off: deps.roomPolicy!.offFor(agent, p.id) })),
    }])) });
  });

  app.put("/rooms/models/:agent/:profile", async (c) => {
    if (!deps.roomPolicy) return c.json({ error: "not available" }, 503);
    const body = await parseBody(c, z.object({ off: z.array(z.string().min(1).max(200)).max(200) }).strict());
    if (!body.ok) return c.json({ error: body.error }, 400);
    return c.json({ off: deps.roomPolicy.set(c.req.param("agent"), c.req.param("profile"), body.data.off) });
  });

  // The rooms' own settings (rooms/settings.ts): when a member Claude's safeguard flagged is taken back (user #2286),
  // whether unsent text in a member's input holds a message (user #4150). A change names only what it changes.
  // Before `/rooms/:id`: "settings" is not a room.
  app.get("/rooms/settings", (c) => (deps.roomSettings ? c.json(deps.roomSettings.get()) : c.json({ error: "not available" }, 503)));
  app.put("/rooms/settings", async (c) => {
    if (!deps.roomSettings) return c.json({ error: "not available" }, 503);
    const body = await parseBody(c, z.object({ safeguardRewind: z.enum(SAFEGUARD_REWIND).optional(), holdForDraft: z.boolean().optional(), quietMentions: z.boolean().optional() }).strict()
      .refine((b) => b.safeguardRewind !== undefined || b.holdForDraft !== undefined || b.quietMentions !== undefined, "nothing to change"));
    if (!body.ok) return c.json({ error: body.error }, 400);
    return c.json(deps.roomSettings.set({ ...(body.data.safeguardRewind === undefined ? {} : { safeguardRewind: body.data.safeguardRewind }),
      ...(body.data.holdForDraft === undefined ? {} : { holdForDraft: body.data.holdForDraft }),
      ...(body.data.quietMentions === undefined ? {} : { quietMentions: body.data.quietMentions }) }));
  });

  // Cross-node room sessions & federation routes (#6064), mounted before `/rooms/:id`.
  app.get("/rooms/peers", async (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ peers: [] });
    const mutual = fed.nodes.book.list().filter((p) => p.inbound !== null);
    const results = await Promise.all(mutual.map(async (peer) => {
      try {
        const reach = await fed.nodes.dialer.reach({ fingerprint: peer.fingerprint, port: peer.port, last: peer.last, lan: peer.lan, tailnet: peer.tailnet });
        if (!reach) return { id: peer.id, name: peer.name, kind: peer.kind, online: false, terminals: [] as unknown[] };
        const res = await fed.nodes.dialer.json({ host: reach, port: peer.port, fingerprint: peer.fingerprint }, "GET", "/terminals", { token: peer.token, timeoutMs: 4_000 });
        if (res.status !== 200 || !Array.isArray(res.body.terminals)) {
          return { id: peer.id, name: peer.name, kind: peer.kind, online: false, terminals: [] as unknown[] };
        }
        const running = (res.body.terminals as Record<string, unknown>[])
          .filter((t) => t && typeof t.id === "string" && t.status !== "exited" && t.attachedBg !== true)
          .map((t) => ({
            id: t.id,
            name: typeof t.name === "string" ? t.name : t.id,
            harness: typeof t.harness === "string" ? t.harness : "claude-code",
            workdir: typeof t.workdir === "string" ? t.workdir : "",
            status: typeof t.status === "string" ? t.status : "idle",
            model: typeof t.modelNow === "string" ? t.modelNow : (typeof t.model === "string" ? t.model : null),
          }));
        return { id: peer.id, name: peer.name, kind: peer.kind, online: true, terminals: running };
      } catch {
        return { id: peer.id, name: peer.name, kind: peer.kind, online: false, terminals: [] as unknown[] };
      }
    }));
    return c.json({ peers: results });
  });

  app.post("/rooms/federation/bind", async (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const body = (await c.req.json().catch(() => ({}))) as Record<string, unknown>;
    const out = fed.peer.handleBind(remoteCaller(c.env), body);
    return c.json(out.body, out.status as 200);
  });

  app.post("/rooms/federation/unbind", async (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const body = (await c.req.json().catch(() => ({}))) as Record<string, unknown>;
    const out = fed.peer.handleUnbind(remoteCaller(c.env), body);
    return c.json(out.body, out.status as 200);
  });

  app.post("/rooms/federation/deliver", async (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const body = (await c.req.json().catch(() => ({}))) as Record<string, unknown>;
    const out = fed.peer.handleDeliver(remoteCaller(c.env), body);
    if (out.status === 200) {
      for (const b of fed.peer.listBindings()) {
        if (b.roomId === body.roomId && b.member === body.member) void fed.peer.pumpInbox(b.key);
      }
    }
    return c.json(out.body, out.status as 200);
  });

  app.post("/rooms/federation/delivery-state", async (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const body = (await c.req.json().catch(() => ({}))) as Record<string, unknown>;
    const out = fed.host.handleDeliveryState(remoteCaller(c.env), body);
    return c.json(out.body, out.status as 200);
  });

  app.post("/rooms/federation/turn-end", async (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const body = (await c.req.json().catch(() => ({}))) as Record<string, unknown>;
    const out = fed.host.handleTurnEnd(remoteCaller(c.env), body);
    return c.json(out.body, out.status as 200);
  });

  app.post("/rooms/federation/rpc", async (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const body = (await c.req.json().catch(() => ({}))) as Record<string, unknown>;
    const out = fed.host.handleRpc(remoteCaller(c.env), body);
    return c.json(out.body, out.status as 200);
  });

  app.get("/rooms/federation/lease", (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const deliveryIds = c.req.queries("deliveryId") ?? [];
    const out = fed.host.handleLeaseCheck(
      remoteCaller(c.env),
      c.req.query("roomId") ?? "",
      c.req.query("member") ?? "",
      Number(c.req.query("leaseEpoch") ?? "0"),
      deliveryIds,
    );
    return c.json(out.body, out.status as 200);
  });

  app.get("/rooms/federation/reconcile", (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const states = c.req.query("reported") === "1" ? (c.req.queries("state") ?? []) : undefined;
    const out = fed.host.handleReconcile(remoteCaller(c.env), states);
    return c.json(out.body, out.status as 200);
  });

  app.post("/rooms/federation/reconcile", async (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const body = await c.req.json().catch(() => ({})) as Record<string, unknown>;
    const out = fed.host.handleReconcile(remoteCaller(c.env), body);
    return c.json(out.body, out.status as 200);
  });

  app.get("/rooms/federation/:roomId/manifest", (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const rawScope = c.req.query("scope");
    const scope = rawScope === "record" || rawScope === "files" || rawScope === "all" ? rawScope : "all";
    const out = fed.host.handleManifest(
      remoteCaller(c.env),
      c.req.param("roomId"),
      c.req.query("member") ?? "",
      Number(c.req.query("leaseEpoch") ?? "0"),
      scope,
    );
    return c.json(out.body, out.status as 200);
  });

  app.get("/rooms/federation/:roomId/blob", (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const rawScope = c.req.query("scope");
    const scope = rawScope === "record" || rawScope === "file" || rawScope === "attachment" ? rawScope : "file";
    const out = fed.host.handleBlob(
      remoteCaller(c.env),
      c.req.param("roomId"),
      c.req.query("member") ?? "",
      Number(c.req.query("leaseEpoch") ?? "0"),
      scope,
      c.req.query("path") ?? "",
    );
    if (out.status !== 200) return c.json(out.errorBody ?? { ok: false, error: out.error ?? "blob_error" }, out.status as 400);
    return new Response(new Uint8Array(out.body), {
      status: 200,
      headers: { "cache-control": "no-store", "x-content-type-options": "nosniff", ...(out.headers ?? {}) },
    });
  });

  app.put("/rooms/federation/:roomId/upload", async (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const len = Number(c.req.header("content-length") ?? "0");
    if (len > MAX_PUT) return c.json({ ok: false, error: "too_large" }, 413);
    let bytes: Buffer;
    try { bytes = Buffer.from(await c.req.arrayBuffer()); } catch { return c.json({ ok: false, error: "missing_body" }, 400); }
    const out = fed.host.handleUpload(
      remoteCaller(c.env),
      c.req.param("roomId"),
      c.req.query("member") ?? "",
      Number(c.req.query("leaseEpoch") ?? "0"),
      c.req.query("uploadId") ?? "",
      c.req.query("name") ?? "upload.bin",
      bytes,
    );
    return c.json(out.body, out.status as 200);
  });

  app.get("/rooms/federation/terminal-screen", (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const out = fed.peer.handleTerminalScreen(
      remoteCaller(c.env),
      c.req.query("roomId") ?? "",
      c.req.query("member") ?? "",
      Number(c.req.query("leaseEpoch") ?? "0"),
    );
    return c.json(out.body, out.status as 200);
  });

  app.get("/rooms/federation/terminal-browser", (c) => {
    const fed = deps.roomFederation;
    if (!fed) return c.json({ ok: false, error: "federation_unavailable" }, 503);
    const out = fed.peer.handleTerminalBrowser(
      remoteCaller(c.env),
      c.req.query("roomId") ?? "",
      c.req.query("member") ?? "",
      Number(c.req.query("leaseEpoch") ?? "0"),
    );
    return c.json(out.body, out.status as 200);
  });

  app.post("/rooms", async (c) => {
    const body = await parseBody(c, Create);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const room = rooms.create({ name: body.data.name, ...(body.data.topic === undefined ? {} : { topic: body.data.topic }) });
      const problems: string[] = [];
      for (const terminal of body.data.terminals ?? []) {
        try { seat(room.id, terminal, undefined); } catch (err) { if (err instanceof RoomError) problems.push(err.message); else throw err; }
      }
      return c.json({ ...whole(rooms.get(room.id), []), problems }, 201);
    } catch (err) { return refused(c, err); }
  });

  // A room carried to another node (rooms/carry.ts, user #328): the whole of it as one zip archive, and an archive
  // made a new room here. Moving a room is the one then the other, by whichever screen asks; the room it came from
  // stays as it is (user #330).
  app.get("/rooms/:id/export", (c) => {
    try {
      const id = c.req.param("id");
      const folder = rooms.folderPath(id);
      const access = deps.fileAccess;
      const caller = remoteCaller(c.env);
      const remoteViewer = caller && access ? viewerFor(access, c.env) : null;
      const allowAttached = (file: string): boolean => {
        if (access && isRoomAttachmentDenied(file, folder, access.denied)) return false;
        if (caller && access) {
          if (remoteViewer === "files-off" || !remoteViewer) return false;
          return readable(file, remoteViewer).ok;
        }
        return true;
      };
      const made = exportRoom(rooms, id, deps.nodeName?.() ?? hostname(), Date.now(), allowAttached);
      const ascii = made.name.replace(/[^\x20-\x7e]/g, "_").replace(/["\\]/g, "_");
      return new Response(new Uint8Array(made.bytes), { status: 200, headers: {
        "content-type": "application/zip", "content-length": String(made.bytes.length), "cache-control": "no-store",
        "content-disposition": `attachment; filename="${ascii}"; filename*=UTF-8''${encodeURIComponent(made.name)}`,
      } });
    } catch (err) { return refused(c, err); }
  });

  app.post("/rooms/import", async (c) => {
    const length = Number(c.req.header("content-length") ?? "0");
    if (length > MAX_ZIP) return c.json({ error: `太大了（最多 ${MAX_ZIP / 1024 / 1024} MB）` }, 413);
    let bytes: Uint8Array;
    try { bytes = new Uint8Array(await c.req.arrayBuffer()); } catch { return c.json({ error: "没有收到文件" }, 400); }
    if (!bytes.length) return c.json({ error: "没有收到文件" }, 400);
    if (bytes.length > MAX_ZIP) return c.json({ error: `太大了（最多 ${MAX_ZIP / 1024 / 1024} MB）` }, 413);
    try {
      const made = importRoom(rooms, bytes);
      deps.roomsChanged?.(made.room.id);
      return c.json({ room: summary(made.room), files: made.files, missing: made.missing }, 201);
    } catch (err) { return refused(c, err); }
  });

  app.get("/rooms/:id", (c) => {
    try {
      const room = rooms.get(c.req.param("id"));
      const after = Number(c.req.query("after"));
      // `main`: the room's own talk, the topics' replies left to their topics (user #568); screens of before get all.
      const main = c.req.query("main") === "1";
      const messages = main
        ? rooms.findMessages(room.id, { main: true, ...(Number.isInteger(after) && after >= 0 ? { afterSeq: after } : {}) }, Number.isInteger(after) && after >= 0 ? PAGE * 5 : PAGE)
        : Number.isInteger(after) && after >= 0 ? rooms.messages(room.id, { after, limit: PAGE * 5 }) : rooms.messages(room.id, { limit: PAGE });
      return versionedJson(c, whole(room, messages));
    } catch (err) { return refused(c, err); }
  });

  /** One member's messages are asked for as those of the one the screen shows (`member`, as the room gives it): its
   *  name may be another's by now (review #4763: 全选 of @web, who had left, chose what a new @web had said). */
  const stillThatMember = (room: Room, from: string | undefined, member: string | undefined): void => {
    if (member === undefined) return;
    if (from === undefined || !member) throw new RoomError(400, "member: with from, as the room gives it");
    if (!room.seats.some((s) => s.handle === from && s.member === member)) throw new RoomError(409, `@${from} 已经不是刚才那位成员，请重新打开`);
  };

  // Some of what was said (2026-11-24): the page above `before`, one task's (`task`), or those whose words contain
  // `q` (newest first). Each with how many there are about each task since `since`, for the task list's counts.
  app.get("/rooms/:id/messages", (c) => {
    try {
      const room = rooms.get(c.req.param("id"));
      const int = (name: string): number | undefined => { const v = Number(c.req.query(name)); return Number.isInteger(v) && v >= 0 ? v : undefined; };
      const limit = Math.min(Math.max(int("limit") ?? PAGE, 1), 200);
      const q = (c.req.query("q") ?? "").trim().slice(0, 200), task = int("task"), before = int("before");
      // Narrowed further (user #554): one member's (`from`), within a time (`after`/`until`, ms or as room_read takes
      // them), those answering one message (`replies`). Any of them together, newest first like a search.
      const from = c.req.query("from")?.trim().replace(/^@/, "").toLowerCase() || undefined, replies = int("replies");
      stillThatMember(room, from, c.req.query("member"));
      const after = c.req.query("after"), until = c.req.query("until");
      const since = after === undefined ? undefined : when(after), till = until === undefined ? undefined : when(until, Date.now(), true);
      if ((after !== undefined && since === undefined) || (until !== undefined && till === undefined)) throw new RoomError(400, "时间写法不对");
      const narrowed = from !== undefined || replies !== undefined || since !== undefined || till !== undefined;
      // One topic, its first message before its replies (user #568); `main`: the room's own talk, page by page.
      const topic = int("topic"), main = c.req.query("main") === "1";
      // `live`: one member's without the deleted ones, a page of those that stand (user #4907).
      const live = c.req.query("live");
      if (live !== undefined && (live !== "1" || from === undefined || topic !== undefined)) throw new RoomError(400, "live: 1, with from, not in a topic");
      // A long conversation page by page (review #1614): opened from one of its messages, that one among them; the page
      // before `before`, or after `afterSeq`; `more` says whether there is. `root`: the first message it is, whose topic
      // is closed, followed and posted in (review #1812: the screens took it from the message they opened); none where
      // there is no such message (review #1836).
      if (topic !== undefined) {
        const page = rooms.topicPage(room.id, topic, { before, after: int("afterSeq") });
        const known = page.messages.length > 0 || page.more.before || page.more.after;
        return c.json({ ...(known ? { root: page.root } : {}), messages: page.messages, more: page.more, byTask: Object.fromEntries(rooms.countByTask(room.id, int("since") ?? 0)) });
      }
      const messages = main && !q && !narrowed && task === undefined ? rooms.find(room.id, { main: true, beforeSeq: before }, limit).messages
        : narrowed ? rooms.find(room.id, { words: q || undefined, from, since, until: till, task, replyTo: replies, beforeSeq: before, main, live: live === "1" }, limit).messages.reverse()
        : q ? rooms.search(room.id, q, limit).filter((m) => task === undefined || m.task === task)
        : task !== undefined ? rooms.messagesOfTask(room.id, task, limit)
        : before !== undefined ? rooms.messagesBefore(room.id, before, limit)
        : rooms.messages(room.id, { limit });
      return c.json({ messages, byTask: Object.fromEntries(rooms.countByTask(room.id, int("since") ?? 0)) });
    } catch (err) { return refused(c, err); }
  });

  // The numbers alone, to select what is not loaded (user #4742): one member's (`from`), the room's own talk (`main`) or
  // what a topic's page shows after its first message (`topic`, any message of it), between `after` and `before`
  // (numbers, neither among them). Not the deleted ones. What is asked for is deleted next: an empty name, or a word
  // not known here, is refused, never read as everybody's (review #4748).
  // `total` more than there are `seqs`: the newest are given, the rest is for another time.
  app.get("/rooms/:id/messages/numbers", (c) => {
    try {
      const int = (name: string): number | undefined => {
        const v = c.req.query(name);
        if (v === undefined) return undefined;
        if (!/^\d{1,15}$/.test(v)) throw new RoomError(400, `${name}: a message number`);
        return Number(v);
      };
      for (const [k, v] of Object.entries(c.req.queries())) {
        if (!["from", "member", "main", "topic", "after", "before"].includes(k) || v.length !== 1) throw new RoomError(400, `${k}: not known here, or given twice`);
      }
      const from = c.req.query("from")?.trim().replace(/^@/, "").toLowerCase(), main = c.req.query("main"), topic = int("topic");
      if (from === "") throw new RoomError(400, "from: a member's name");
      // By the name alone it could be another's by now, and the app would not know (review #4785).
      if (from !== undefined && c.req.query("member") === undefined) throw new RoomError(400, "from: with member, as the room gives it");
      if (main !== undefined && main !== "1") throw new RoomError(400, "main: 1, or left out");
      const room = rooms.get(c.req.param("id")), { id } = room;
      stillThatMember(room, from, c.req.query("member"));
      return c.json(rooms.numbers(id, { from, main: main === "1", conversation: topic === undefined ? undefined : rooms.rootOf(id, topic), afterSeq: int("after"), beforeSeq: int("before") }, DELETE_MOST));
    } catch (err) { return refused(c, err); }
  });

  // §9: what is in the room's shared folder.
  app.get("/rooms/:id/files", (c) => {
    try { return c.json(rooms.files(c.req.param("id"))); } catch (err) { return refused(c, err); }
  });

  /** The folders the room's members work in now (user #934: 我把某个 session 开在一个目录里，就是信任那个目录): each
   *  seated session's — where it was started, and where its agent is now. Not `/`: a session started there does not
   *  give the whole disk. */
  const memberFolders = (id: string): string[] => {
    const running = new Map((host()?.list() ?? []).map((t) => [t.id, t.workdir] as const));
    const out = new Set<string>();
    for (const s of rooms.get(id).seats) {
      if (s.kind !== "session" || s.left !== undefined) continue;
      for (const f of [s.session?.cwd, s.was?.cwd, s.terminal ? running.get(s.terminal) : undefined]) if (f && f.startsWith("/") && f !== "/") out.add(f);
    }
    return [...out];
  };

  /** True when `path` resolves genuinely inside the room's own shared folder (not via a symlink escaping out). */
  const inRoomFolder = (id: string, path: string): boolean => {
    let real: string;
    try { real = canonicalPath(realpathSync.native(path)); } catch { real = canonicalPath(path); }
    return isWithin(real, canonicalPath(rooms.folderPath(id)), lineage(real));
  };

  /** Enforces `ProtectedPaths` on all external room file accesses and `FileScope`/`files-off` on remote callers (#5237 C-1). */
  const checkExternalRoomFile = (id: string, path: string, env: unknown): void => {
    if (inRoomFolder(id, path)) return;
    const access = deps.fileAccess;
    if (!access) return;
    if (isRoomAttachmentDenied(path, rooms.folderPath(id), access.denied)) {
      throw new RoomError(403, "这里存放 AgentSwitch 的凭据，不能打开");
    }
    if (remoteCaller(env)) {
      const viewer = viewerFor(access, env);
      if (viewer === "files-off") throw new RoomError(403, "当前节点未开启远程文件访问");
      const got = readable(path, viewer);
      if (!got.ok) {
        if (got.error === "not-found") throw new RoomError(404, "这个文件已经不在了");
        if (got.error === "folder") throw new RoomError(400, "不是文件");
        throw new RoomError(403, got.error === "locked" ? "这里存放 AgentSwitch 的凭据，不能打开" : "没有权限访问这个文件");
      }
    }
  };

  /** A file by its whole path: one a message came with, or one under a member's folder (docs/chatroom-v0.md §9.3) —
   *  as it really is (a link out of the folder is not followed out), and never one of AgentSwitch's credential places
   *  (the Files column's rule, files-v0 §7.3). */
  const attachedOrMembers = (id: string, path: string, env: unknown): { readonly real: string; readonly size: number; readonly name: string } => {
    const access = deps.fileAccess;
    if (access && isRoomAttachmentDenied(path, rooms.folderPath(id), access.denied)) {
      throw new RoomError(403, "这里存放 AgentSwitch 的凭据，不能打开");
    }
    try {
      const got = rooms.attachedAt(id, path);
      checkExternalRoomFile(id, got.real, env);
      let real = got.real;
      try { real = canonicalPath(realpathSync.native(got.real)); } catch { /* lstat succeeded */ }
      return { ...got, real };
    } catch (err) { if (!(err instanceof RoomError) || err.status !== 404) throw err; }
    const folders = access ? memberFolders(id) : [];
    if (!access || !folders.length) throw new RoomError(404, "房间里没有发过这个文件，它也不在成员的工作目录里");
    checkExternalRoomFile(id, path, env);
    // AgentSwitch's own places are closed here whole (its home, the gate's, its config: `roots`), not only the
    // credentials the Files column locks: a member working in one does not open them to the room.
    const denied = { ...access.denied, readDenied: [...(access.denied.readDenied ?? []), ...access.denied.roots] };
    const got = readable(path, { denied, home: access.home, scope: { mode: "folders", folders } });
    if (got.ok) return { real: got.value.real, size: got.value.size, name: basename(got.value.real) };
    if (got.error === "not-found") throw new RoomError(404, "这个文件已经不在了");
    if (got.error === "locked") throw new RoomError(403, "这里存放 AgentSwitch 的凭据，不能打开");
    if (got.error === "folder") throw new RoomError(400, "不是文件");
    throw new RoomError(404, "房间里没有发过这个文件，它也不在成员的工作目录里");
  };

  // A file of the shared folder itself, for a screen that is not on this Mac (a phone shows a picture a member put
  // there): the room's own folder, a file a message came with, or one under a member's folder (`attachedOrMembers`),
  // whatever the phone may see of the Mac's other files.
  app.get("/rooms/:id/files/content", (c) => {
    try {
      // A path from the folder; or, whole, one a message came with (wherever on the disk the sender had it).
      const path = c.req.query("path") ?? "";
      const id = c.req.param("id");
      const file = path.startsWith("/") ? attachedOrMembers(id, path, c.env) : rooms.fileAt(id, path);
      // A part of it, as /files/content gives one (helper #1868: a Markdown file's preview reads up to its limit) — of
      // the file as it is once opened, and only as much of it as is there when read (review #1875: one cut short
      // meanwhile was given as "bytes 4-3/8").
      const fd = openSync(file.real, "r");
      try {
        const size = fstatSync(fd).size;
        const range = rangeOf(c.req.header("range"), size);
        if (range === "bad") return c.body(null, 416, { "content-range": `bytes */${size}` });
        const length = range ? range.end - range.start + 1 : size;
        if (length > MAX_PUT) return c.json({ error: "too-large", size, limit: MAX_PUT }, 413);
        const bytes = readPart(fd, range?.start ?? 0, length);
        if (range && bytes.length < length) return c.body(null, 416, { "content-range": `bytes */${fstatSync(fd).size}` });
        return c.body(new Uint8Array(bytes), range ? 206 : 200, {
          "content-type": contentType(file.name), "content-length": String(bytes.length), "accept-ranges": "bytes", "cache-control": "private, no-cache", "x-content-type-options": "nosniff", "content-security-policy": "default-src 'none'; sandbox",
          ...(range ? { "content-range": `bytes ${range.start}-${range.end}/${size}` } : {}),
        });
      } finally { closeSync(fd); }
    } catch (err) { return refused(c, err); }
  });

  // A file put into the shared folder from such a screen (a picture picked on a phone), as its bytes; where it is
  // now is what a message then comes with.
  app.put("/rooms/:id/files/content", async (c) => {
    try {
      const id = c.req.param("id");
      rooms.get(id);
      const said = Number(c.req.header("content-length") ?? NaN);
      if (Number.isFinite(said) && said > MAX_PUT) return c.json({ error: "too-large", limit: MAX_PUT }, 413);
      const bytes = new Uint8Array(await c.req.arrayBuffer());
      if (bytes.length > MAX_PUT) return c.json({ error: "too-large", limit: MAX_PUT }, 413);
      if (!bytes.length) return c.json({ error: "empty file" }, 400);
      return c.json(rooms.putFile(id, c.req.query("name") ?? "", bytes), 201);
    } catch (err) { return refused(c, err); }
  });

  // Files of the shared folder deleted (Settings › Storage, user #1031), by their paths under it as GET …/files lists
  // them; each one's outcome.
  app.post("/rooms/:id/files/remove", async (c) => {
    const body = await parseBody(c, z.object({ paths: z.array(z.string().min(1).max(1024)).min(1).max(500) }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const results = rooms.removeFiles(c.req.param("id"), body.data.paths);
      return c.json({ results, freed: results.reduce((n, r) => n + (r.size ?? 0), 0) });
    } catch (err) { return refused(c, err); }
  });

  app.patch("/rooms/:id", async (c) => {
    const body = await parseBody(c, Update);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const o = body.data;
      if (typeof o.endsAt === "number") {
        const left = o.endsAt - Date.now();
        if (left < LIFETIME_MIN_MS - 60_000 || left > LIFETIME_MAX_MS + 60_000) return c.json({ error: "自动解散的时间要在 5 分钟到 30 天之后。" }, 400);
      }
      const room = rooms.update(c.req.param("id"), { ...(o.name === undefined ? {} : { name: o.name }), ...(o.topic === undefined ? {} : { topic: o.topic }), ...(o.paused === undefined ? {} : { paused: o.paused }), ...(o.quiet === undefined ? {} : { quiet: o.quiet }), ...(o.roundsLimit === undefined ? {} : { roundsLimit: o.roundsLimit }), ...(o.endsAt === undefined ? {} : { endsAt: o.endsAt }), ...(o.pinned === undefined ? {} : { pinned: o.pinned }) });
      deps.roomsChanged?.(room.id);
      return c.json({ room: summary(room) });
    } catch (err) { return refused(c, err); }
  });

  // Everything said goes, the room stays (user #4555). The user's alone: no tool of a member's does it.
  // `after`: the number it was cleared to when the user was asked. Cleared since (from another device, or by
  // this same request before), what was said after that is not what they agreed to lose: refused, with where it is now.
  // A clearing that found nothing to clear moves no number, so the same request again is not told apart: apps never
  // send one again by themselves.
  app.post("/rooms/:id/clear", async (c) => {
    const text = await c.req.text();
    let raw: unknown = {};
    try { if (text.trim()) raw = JSON.parse(text); } catch { return c.json({ error: "invalid JSON" }, 400); }
    const body = ClearRoom.safeParse(raw);
    if (!body.success) return c.json({ error: "after: a message number, 0 when never cleared" }, 400);
    try {
      const id = c.req.param("id");
      const was = rooms.get(id).cleared;
      if (body.data.after !== undefined && body.data.after !== (was?.seq ?? 0)) {
        return c.json({ error: "这个群刚刚已经清空过，没有再清", ...(was ? { cleared: { at: was.at, seq: was.seq } } : {}) }, 409);
      }
      if (deps.seatRewind?.busy(id)) throw new RoomError(409, "正在退回，等它完成再试");
      const { cleared } = rooms.clearMessages(id);
      deps.roomsChanged?.(id);
      return c.json({ ok: true, ...(cleared ? { cleared: { at: cleared.at, seq: cleared.seq } } : {}) });
    } catch (err) { return refused(c, err); }
  });

  // Dissolved (解散): the room with its messages; the sessions started for it are ended, their conversations kept.
  app.delete("/rooms/:id", async (c) => {
    try {
      const id = c.req.param("id");
      const org = deps.callLocal ? roomOrg(deps.callLocal) : null;
      const deleteSessions = !remoteCaller(c.env) && c.req.query("deleteSessions") === "1";
      // Snapshot active remote seats before dissolving so peers receive immediate `unbind` notifications (#6135).
      let remoteSeats: readonly { readonly room: Room; readonly seat: Seat & { readonly remote: SeatRemote } }[] = [];
      try { remoteSeats = rooms.remoteSeats(id); } catch { /* room missing — dissolveRoom will return 404 */ }
      const ended = await dissolveRoom(
        rooms,
        (t, transcript, wait) => (org ? org.stop(t, transcript, wait) : Promise.resolve(false)),
        id,
        { deleteSessions, ...(org?.deleteSession ? { deleteSession: (a, s) => org.deleteSession!(a, s) } : {}) },
      );
      if (remoteSeats.length > 0 && deps.roomFederation) {
        // Fire-and-forget so a slow/offline peer never blocks local room dissolution (#6137); peers also converge via 410/reconcile!
        void deps.roomFederation.host.notifyRoomDissolved(remoteSeats);
      }
      // Its own password book goes with it (user #416).
      deps.passwords?.dropRoom(id);
      deps.roomsChanged?.(id);
      return c.json({ ok: true, ended: ended.length });
    } catch (err) { return refused(c, err); }
  });

  app.post("/rooms/:id/seats", async (c) => {
    const body = await parseBody(c, AddSeat);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const id = c.req.param("id");
      if (body.data.nodeId) {
        const fed = deps.roomFederation;
        if (!fed) throw new RoomError(503, "这个服务不支持跨节点拉人");
        const peer = fed.nodes.book.getById(body.data.nodeId);
        if (!peer) throw new RoomError(404, `未找到配对节点 ${body.data.nodeId}`);
        if (!peer.inbound) throw new RoomError(409, `节点「${peer.name}」尚未完成双向配对`);
        const reach = await fed.nodes.dialer.reach({ fingerprint: peer.fingerprint, port: peer.port, last: peer.last, lan: peer.lan, tailnet: peer.tailnet });
        if (!reach) throw new RoomError(503, `节点「${peer.name}」当前离线`);
        const res = await fed.nodes.dialer.json({ host: reach, port: peer.port, fingerprint: peer.fingerprint }, "GET", "/terminals", { token: peer.token, timeoutMs: 6_000 });
        if (res.status !== 200 || !Array.isArray(res.body.terminals)) throw new RoomError(503, `无法读取节点「${peer.name}」的会话列表`);
        const info = (res.body.terminals as Record<string, unknown>[]).find((t) => t?.id === body.data.terminal);
        if (!info) throw new RoomError(404, "目标节点上没有这个会话");
        if (info.status === "exited") throw new RoomError(409, "这个远端会话已经结束，恢复之后再拉进来");
        if (info.attachedBg === true) throw new RoomError(409, "Claude 后台查看终端不能加入群聊");
        const prof = info.profile as Record<string, unknown> | null | undefined;
        const was: SeatWas = {
          agent: typeof info.harness === "string" ? info.harness : "claude-code",
          name: typeof info.name === "string" ? info.name : body.data.terminal,
          cwd: typeof info.workdir === "string" ? info.workdir : "",
          model: typeof info.modelNow === "string" ? info.modelNow : (typeof info.model === "string" ? info.model : null),
          profile: prof && typeof prof.name === "string" ? prof.name : null,
          ...(prof && typeof prof.color === "string" ? { color: prof.color } : {}),
        };
        const sessionId = typeof info.agentSessionId === "string" && info.agentSessionId ? info.agentSessionId : undefined;
        const made = await fed.host.seatRemoteMember(id, { nodeId: peer.id, terminal: body.data.terminal, was, ...(sessionId ? { sessionId } : {}) });
        return c.json({ seat: seatView(made, host(), hasKit, undefined, 0, "none", fed.host) }, 201);
      }
      const made = seat(id, body.data.terminal, body.data.canAdd);
      deps.roomsChanged?.(id);
      return c.json({ seat: seatView(made, host(), hasKit, undefined, 0, waiterOf(made.terminal), deps.roomFederation?.host) }, 201);
    } catch (err) { return refused(c, err); }
  });

  app.patch("/rooms/:id/seats/:handle", async (c) => {
    const body = await parseBody(c, SetSeat);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const id = c.req.param("id"), handle = c.req.param("handle").replace(/^@/, "").toLowerCase();
      if (body.data.canAdd !== undefined) rooms.setCanAdd(id, handle, body.data.canAdd);
      if (body.data.muted !== undefined) rooms.setMuted(id, YOU, handle, body.data.muted);
      if (body.data.rewindSeen) rooms.rewindSeen(id, handle);
      // The user's own name (user #591): one for every room, the handle staying `you`.
      if (handle === YOU && body.data.name !== undefined) {
        const name = rooms.setUserName(body.data.name);
        for (const r of rooms.list()) deps.roomsChanged?.(r.id);
        return c.json({ seat: { ...seatView(rooms.get(id).seats.find((s) => s.handle === YOU)!, host(), hasKit), name } });
      }
      const named = body.data.name === undefined ? handle : rooms.rename(id, YOU, handle, body.data.name).handle;
      const room = rooms.get(id);
      const seat = room.seats.find((s) => s.handle === named);
      if (!seat) throw new RoomError(404, `房间里没有 @${handle}`);
      if (body.data.name !== undefined && room.desk && seat.canAdd && named !== handle) {
        if (seat.terminal) {
          try { host()?.rename(seat.terminal, named); } catch { /* gone */ }
          // Keep Dispatch's custom handle synced across other rooms where this dispatch actively sits (#5556).
          for (const other of rooms.list()) {
            if (other.id === id) continue;
            const sitting = other.seats.find((s) => s.kind === "session" && s.left === undefined && s.terminal === seat.terminal && s.handle === handle);
            if (!sitting) continue;
            try { rooms.rename(other.id, YOU, sitting.handle, named); deps.roomsChanged?.(other.id); } catch { /* collision: keep as is */ }
          }
        }
        deps.roomsChanged?.(id);
      }
      return c.json({ seat: seatView(seat, host(), hasKit, undefined, 0, waiterOf(seat.terminal), deps.roomFederation?.host) });
    } catch (err) { return refused(c, err); }
  });

  // A member's avatar set by the user (2026-11-24): its session's, in every room. null: back to the seat's own.
  const AvatarBody = z.object({
    pixel: z.union([z.null(), z.object({ id: z.string().max(10) }).strict(), z.object({ rows: z.array(z.string()).length(5), color: z.number().int().min(0).max(9) }).strict()]).optional(),
    classic: z.union([z.null(), z.object({ id: z.string().max(10), bg: z.number().int().min(0).max(9).optional() }).strict(), z.object({ emoji: z.string().max(40), bg: z.number().int().min(0).max(9).optional() }).strict()]).optional(),
  }).strict();
  app.put("/rooms/:id/seats/:handle/avatar", async (c) => {
    const body = await parseBody(c, AvatarBody);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const id = c.req.param("id"), handle = c.req.param("handle").replace(/^@/, "").toLowerCase();
      const room = rooms.get(id);
      const seat = room.seats.find((s) => s.handle === handle && s.left === undefined);
      const own = seat?.kind === "user";
      const deskAdmin = Boolean(seat && room.desk && seat.kind === "session" && seat.canAdd);
      const remoteSeat = seat?.kind === "session" && seat.remote ? (seat as Seat & { readonly remote: SeatRemote }) : null;
      if (!own && !deskAdmin && !remoteSeat && (!seat?.terminal || seat.kind !== "session")) throw new RoomError(404, `房间里没有 @${handle} 这个会话`);
      const change: { pixel?: PixelAvatar | null; classic?: ClassicAvatar | null } = {};
      if (body.data.pixel !== undefined) {
        const p = body.data.pixel === null ? null : pixelFrom(body.data.pixel);
        if (typeof p === "string") throw new RoomError(400, p);
        change.pixel = p;
      }
      if (body.data.classic !== undefined) {
        const k = body.data.classic === null ? null : classicFrom(body.data.classic, defaultBg(handle));
        if (typeof k === "string") throw new RoomError(400, k);
        change.classic = k;
      }
      const avatar = own
        ? rooms.setUserAvatar(change)
        : deskAdmin
          ? rooms.setDeskAvatar(change)
          : remoteSeat
            ? rooms.setRemoteAvatar(remoteSeat, change)
            : rooms.setAvatar(seat!.terminal!, change);
      if (deskAdmin || (seat?.terminal && rooms.isDeskSeat(seat, room))) {
        for (const r of rooms.list()) {
          if (r.id === id || (seat?.terminal && r.seats.some((s) => s.left === undefined && s.terminal === seat.terminal))) deps.roomsChanged?.(r.id);
        }
      } else {
        deps.roomsChanged?.(id);
      }
      return c.json({ avatar });
    } catch (err) { return refused(c, err); }
  });

  // Helper to resolve and dial the mutually-paired peer behind an active cross-node remote seat (#6229).
  const reachRemoteSeat = async (roomId: string, handle: string) => {
    const fed = deps.roomFederation;
    if (!fed) throw new RoomError(503, "这个服务不支持跨节点席位操作");
    const resolved = fed.host.peerForRemoteSeat(roomId, handle);
    const reach = await fed.nodes.dialer.reach({
      fingerprint: resolved.peer.fingerprint,
      port: resolved.peer.port,
      last: resolved.peer.last,
      lan: resolved.peer.lan,
      tailnet: resolved.peer.tailnet,
    });
    if (!reach) throw new RoomError(503, `节点「${resolved.peer.name}」当前离线`);
    return { ...resolved, fed, target: { host: reach, port: resolved.peer.port, fingerprint: resolved.peer.fingerprint } };
  };

  const dialJson = async (
    fed: NonNullable<ApiDeps["roomFederation"]>,
    target: { readonly host: string; readonly port: number; readonly fingerprint: string },
    peerName: string,
    method: string,
    path: string,
    opts: { readonly token: string; readonly json?: unknown; readonly timeoutMs?: number },
  ) => {
    try {
      return await fed.nodes.dialer.json(target, method, path, opts);
    } catch {
      throw new RoomError(503, `节点「${peerName}」暂时不可达`);
    }
  };

  // Cross-node remote seat proxy routes on Host A (#6229): allow Mac (local & remote-viewed), iOS, and Android to
  // inspect Thinking/Record, Retry, switch Model/Effort, and run Continue As with atomic federation rebind.
  app.get("/rooms/:id/seats/:handle/terminal", async (c) => {
    try {
      const { seat, peer, fed, target } = await reachRemoteSeat(c.req.param("id"), c.req.param("handle"));
      const res = await dialJson(fed, target, peer.name, "GET", `/terminals/${encodeURIComponent(seat.remote.terminal)}`, { token: peer.token, timeoutMs: 8_000 });
      return c.json(res.body, res.status as 200);
    } catch (err) { return refused(c, err); }
  });

  app.get("/rooms/:id/seats/:handle/record", async (c) => {
    try {
      const limitRaw = c.req.query("limit");
      if (limitRaw !== undefined && !/^\d{1,4}$/.test(limitRaw)) return c.json({ error: "limit: a positive number" }, 400);
      const beforeRaw = c.req.query("before");
      if (beforeRaw !== undefined && !/^\d{1,15}$/.test(beforeRaw)) return c.json({ error: "before: a page's cursor" }, 400);
      const { seat, peer, fed, target } = await reachRemoteSeat(c.req.param("id"), c.req.param("handle"));
      const tRes = await dialJson(fed, target, peer.name, "GET", `/terminals/${encodeURIComponent(seat.remote.terminal)}`, { token: peer.token, timeoutMs: 8_000 });
      if (tRes.status !== 200) return c.json(tRes.body, tRes.status as 404);
      const term = tRes.body.terminal as Record<string, unknown> | undefined;
      const harness = typeof term?.harness === "string" ? term.harness : "";
      const sessionId = typeof term?.agentSessionId === "string" ? term.agentSessionId : "";
      if (!harness || !sessionId) return c.json({ error: "no such session" }, 404);
      const qs = new URLSearchParams();
      if (limitRaw !== undefined) qs.set("limit", limitRaw);
      if (beforeRaw !== undefined) qs.set("before", beforeRaw);
      const recPath = `/sessions/${encodeURIComponent(harness)}/${encodeURIComponent(sessionId)}/record${qs.size ? `?${qs.toString()}` : ""}`;
      const headers: Record<string, string> = { authorization: `Bearer ${peer.token}` };
      const inm = c.req.header("if-none-match");
      if (inm) headers["if-none-match"] = inm;
      let upstream: import("node:http").IncomingMessage;
      try {
        upstream = await fed.nodes.dialer.send(target, { method: "GET", path: recPath, headers, signal: c.req.raw.signal, headTimeoutMs: 12_000 });
      } catch {
        throw new RoomError(503, `节点「${peer.name}」暂时不可达`);
      }
      const status = upstream.statusCode ?? 502;
      const outHeaders = new Headers();
      for (const h of ["content-type", "etag", "cache-control"]) {
        const v = upstream.headers[h];
        if (typeof v === "string") outHeaders.set(h, v);
      }
      if (status === 304) {
        upstream.resume();
        return new Response(null, { status: 304, headers: outHeaders });
      }
      return new Response(Readable.toWeb(upstream) as unknown as ReadableStream<Uint8Array>, { status, headers: outHeaders });
    } catch (err) { return refused(c, err); }
  });

  app.post("/rooms/:id/seats/:handle/retry", async (c) => {
    const body = await parseBody(c, RemoteRetryBody);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const { seat, peer, fed, target } = await reachRemoteSeat(c.req.param("id"), c.req.param("handle"));
      const res = await dialJson(fed, target, peer.name, "POST", `/terminals/${encodeURIComponent(seat.remote.terminal)}/retry`, { token: peer.token, json: body.data, timeoutMs: 15_000 });
      return c.json(res.body, res.status as 200);
    } catch (err) { return refused(c, err); }
  });

  app.get("/rooms/:id/seats/:handle/models", async (c) => {
    try {
      const { seat, peer, fed, target } = await reachRemoteSeat(c.req.param("id"), c.req.param("handle"));
      const res = await dialJson(fed, target, peer.name, "GET", "/terminals", { token: peer.token, timeoutMs: 8_000 });
      if (res.status !== 200) return c.json(res.body, res.status as 502);
      const list = Array.isArray(res.body.terminals) ? (res.body.terminals as Record<string, unknown>[]) : [];
      const terminal = list.find((t) => t?.id === seat.remote.terminal) ?? null;
      return c.json({
        terminal,
        models: res.body.models ?? {},
        defaults: res.body.defaults ?? {},
        efforts: res.body.efforts ?? {},
        effortDefaults: res.body.effortDefaults ?? {},
        daybreak: res.body.daybreak ?? {},
        profileModels: res.body.profileModels ?? {},
      });
    } catch (err) { return refused(c, err); }
  });

  app.post("/rooms/:id/seats/:handle/model", async (c) => {
    const body = await parseBody(c, z.object({ model: RemoteModelId }).strict());
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const id = c.req.param("id");
      const { seat, peer, fed, target } = await reachRemoteSeat(id, c.req.param("handle"));
      const res = await dialJson(fed, target, peer.name, "POST", `/terminals/${encodeURIComponent(seat.remote.terminal)}/model`, { token: peer.token, json: { model: body.data.model }, timeoutMs: 20_000 });
      if (res.status === 200) {
        fed.host.patchRemoteCard(id, seat, { model: body.data.model });
        deps.roomsChanged?.(id);
      }
      return c.json(res.body, res.status as 200);
    } catch (err) { return refused(c, err); }
  });

  app.post("/rooms/:id/seats/:handle/effort", async (c) => {
    const body = await parseBody(c, z.object({ effort: RemoteEffort }).strict());
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const id = c.req.param("id");
      const { seat, peer, fed, target } = await reachRemoteSeat(id, c.req.param("handle"));
      const res = await dialJson(fed, target, peer.name, "POST", `/terminals/${encodeURIComponent(seat.remote.terminal)}/effort`, { token: peer.token, json: { effort: body.data.effort }, timeoutMs: 20_000 });
      if (res.status === 200) {
        fed.host.patchRemoteCard(id, seat, { effort: body.data.effort });
        deps.roomsChanged?.(id);
      }
      return c.json(res.body, res.status as 200);
    } catch (err) { return refused(c, err); }
  });

  app.get("/rooms/:id/seats/:handle/profiles", async (c) => {
    try {
      const { peer, fed, target } = await reachRemoteSeat(c.req.param("id"), c.req.param("handle"));
      const res = await dialJson(fed, target, peer.name, "GET", "/profiles", { token: peer.token, timeoutMs: 8_000 });
      return c.json(res.body, res.status as 200);
    } catch (err) { return refused(c, err); }
  });

  app.post("/rooms/:id/seats/:handle/continue-as", async (c) => {
    const body = await parseBody(c, RemoteContinueAsBody);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const id = c.req.param("id");
      const { seat, peer, fed, target } = await reachRemoteSeat(id, c.req.param("handle"));
      const tRes = await dialJson(fed, target, peer.name, "GET", `/terminals/${encodeURIComponent(seat.remote.terminal)}`, { token: peer.token, timeoutMs: 8_000 });
      if (tRes.status !== 200) return c.json(tRes.body, tRes.status as 404);
      const info = tRes.body.terminal as Record<string, unknown> | undefined;
      const harness = typeof info?.harness === "string" ? info.harness : "";
      const cwd = typeof info?.cwd === "string" ? info.cwd : "";
      const agentSessionId = typeof info?.agentSessionId === "string" ? info.agentSessionId : "";
      if (!harness || !cwd || !agentSessionId) throw new RoomError(409, "这个远端会话还没有记录对话 ID，暂时无法切换配置");
      const title = typeof info?.name === "string" ? info.name : undefined;
      // Omit `mode` unless explicitly provided so `/terminals/resume` inherits via `goesOnWith(switchFrom)` instead of
      // rejecting raw agent-specific `modeNow` strings like `"default"`/`"acceptEdits"` against `PERMISSION_MODES` (#6229).
      const payload: Record<string, unknown> = {
        harness,
        cwd,
        agentSessionId,
        profile: body.data.profile,
        switchFrom: seat.remote.terminal,
        allowContextTransfer: body.data.allowContextTransfer ?? true,
        ...(title ? { title } : {}),
        ...(body.data.mode ? { mode: body.data.mode } : {}),
        ...(body.data.model ? { model: body.data.model } : {}),
        ...(body.data.effort ? { effort: body.data.effort } : {}),
      };
      const rRes = await dialJson(fed, target, peer.name, "POST", "/terminals/resume", { token: peer.token, json: payload, timeoutMs: 30_000 });
      if (rRes.status !== 200 && rRes.status !== 201) return c.json(rRes.body, rRes.status as 409);
      const newTerm = rRes.body.terminal as Record<string, unknown> | undefined;
      const newId = typeof newTerm?.id === "string" ? newTerm.id : "";
      if (!newId) return c.json(rRes.body, rRes.status as 200);
      const prof = newTerm?.profile as Record<string, unknown> | null | undefined;
      const newWas: SeatWas = {
        agent: typeof newTerm?.harness === "string" ? newTerm.harness : harness,
        name: typeof newTerm?.name === "string" ? newTerm.name : (seat.was?.name ?? newId),
        cwd: typeof newTerm?.workdir === "string" ? newTerm.workdir : (typeof newTerm?.cwd === "string" ? newTerm.cwd : cwd),
        model: typeof newTerm?.modelNow === "string" ? newTerm.modelNow : (typeof newTerm?.model === "string" ? newTerm.model : null),
        profile: prof && typeof prof.name === "string" ? prof.name : null,
        ...(prof && typeof prof.color === "string" ? { color: prof.color } : {}),
      };
      const cardPatch: Partial<SeatCard> = {
        ...newWas,
        mode: typeof newTerm?.modeNow === "string" ? newTerm.modeNow : (typeof newTerm?.mode === "string" ? newTerm.mode : null),
        ...(typeof newTerm?.effort === "string" ? { effort: newTerm.effort } : {}),
        ...(prof && typeof prof.id === "string" ? { profileId: prof.id } : {}),
        ...(newTerm?.sets === true ? { sets: true } : {}),
      };
      const nextSessionId = typeof newTerm?.agentSessionId === "string" && newTerm.agentSessionId ? newTerm.agentSessionId : null;
      const updated = newId !== seat.remote.terminal
        ? await fed.host.rebindRemoteSeat(id, seat.handle, { terminal: newId, was: newWas, cardPatch, sessionId: nextSessionId })
        : (fed.host.patchRemoteCard(id, seat, cardPatch), seat);
      return c.json({ seat: seatView(updated, host(), hasKit, undefined, 0, "none", fed.host), terminal: newTerm }, rRes.status as 201);
    } catch (err) { return refused(c, err); }
  });

  // The room's stage (rooms/stage.ts, user #368): the user puts a member's tab or terminal, or a file of the shared
  // folder, up for everyone to look at; takes one off; reads a terminal's screen as it stands.
  const sources: StageSources = { tabsOf: (terminal) => terminalBrowserTabs(deps, terminal) };
  app.post("/rooms/:id/stage", async (c) => {
    const body = await parseBody(c, StagePut);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const id = c.req.param("id");
      let remoteTabs: { readonly browser: string | null; readonly tabs: readonly { readonly id: string; readonly title: string; readonly url: string }[] } | null | undefined;
      if (body.data.kind === "tab" && body.data.handle) {
        const room = rooms.get(id);
        const h = body.data.handle.replace(/^@/, "").toLowerCase();
        const targetSeat = room.seats.find((s) => s.handle === h && s.left === undefined);
        if (targetSeat?.remote) {
          const { seat: rs, peer, fed, target } = await reachRemoteSeat(id, h);
          const qs = new URLSearchParams({ roomId: id, member: rs.member, leaseEpoch: String(rs.remote.leaseEpoch) });
          const res = await dialJson(fed, target, peer.name, "GET", `/rooms/federation/terminal-browser?${qs.toString()}`, { token: peer.token, timeoutMs: 8_000 });
          if (res.status !== 200 || res.body.ok !== true) throw new RoomError(503, `无法读取节点「${peer.name}」的浏览器标签页`);
          const tabs = (Array.isArray(res.body.tabs) ? res.body.tabs : [])
            .filter((t): t is Record<string, unknown> => Boolean(t) && typeof t === "object" && typeof (t as Record<string, unknown>).id === "string")
            .map((t) => ({ id: t.id as string, title: typeof t.title === "string" ? t.title : "", url: typeof t.url === "string" ? t.url : "" }));
          remoteTabs = { browser: typeof res.body.browser === "string" ? res.body.browser : null, tabs };
        }
      }
      const item = rooms.stagePut(id, YOU, stageItemFor(rooms, id, body.data, sources, undefined, remoteTabs));
      deps.roomsChanged?.(id);
      return c.json({ item }, 201);
    } catch (err) { return refused(c, err); }
  });
  app.delete("/rooms/:id/stage/:sid", (c) => {
    try {
      const id = c.req.param("id");
      if (!rooms.stageRemove(id, c.req.param("sid"))) throw new RoomError(404, "台上没有这一项");
      deps.roomsChanged?.(id);
      return c.json({ ok: true });
    } catch (err) { return refused(c, err); }
  });
  app.get("/rooms/:id/stage/:sid/screen", async (c) => {
    try {
      const id = c.req.param("id");
      const room = rooms.get(id);
      const item = (room.stage ?? []).find((s) => s.id === c.req.param("sid"));
      if (!item?.terminal || item.kind !== "terminal") throw new RoomError(404, "台上没有这个终端");
      if (item.nodeId) {
        const fed = deps.roomFederation;
        const remoteSeat = room.seats.find((s) => s.left === undefined && s.remote?.nodeId === item.nodeId && s.remote?.terminal === item.terminal) as (Seat & { readonly remote: SeatRemote }) | undefined;
        if (!fed || !remoteSeat) return c.json({ rows: [], cols: 80, status: "exited" });
        const peer = fed.nodes.book.byFingerprint(remoteSeat.remote.peerFingerprint);
        if (!peer || !peer.inbound) return c.json({ rows: [], cols: 80, status: "offline" });
        const reach = await fed.nodes.dialer.reach({ fingerprint: peer.fingerprint, port: peer.port, last: peer.last, lan: peer.lan, tailnet: peer.tailnet });
        if (!reach) return c.json({ rows: [], cols: 80, status: "offline" });
        const qs = new URLSearchParams({ roomId: id, member: remoteSeat.member, leaseEpoch: String(remoteSeat.remote.leaseEpoch) });
        let res: { readonly status: number; readonly body: Record<string, unknown> };
        try {
          res = await fed.nodes.dialer.json({ host: reach, port: peer.port, fingerprint: peer.fingerprint }, "GET", `/rooms/federation/terminal-screen?${qs.toString()}`, { token: peer.token, timeoutMs: 8_000 });
        } catch {
          return c.json({ rows: [], cols: 80, status: "offline" });
        }
        if (res.status !== 200 || res.body.ok !== true) return c.json({ rows: [], cols: 80, status: "offline" });
        return c.json({ rows: Array.isArray(res.body.rows) ? res.body.rows : [], cols: typeof res.body.cols === "number" ? res.body.cols : 80, status: typeof res.body.status === "string" ? res.body.status : "idle" });
      }
      const info = host()?.get(item.terminal);
      if (!info) return c.json({ rows: [], cols: 80, status: "exited" });
      return c.json({ ...host()!.screen(item.terminal), status: info.status });
    } catch (err) { return refused(c, err); }
  });
  app.get("/rooms/:id/stage/:sid/stream", async (c) => {
    try {
      const id = c.req.param("id");
      const room = rooms.get(id);
      const item = (room.stage ?? []).find((s) => s.id === c.req.param("sid"));
      if (!item?.tab || item.kind !== "tab") throw new RoomError(404, "台上没有这个标签页");
      if (!item.nodeId) throw new RoomError(400, "本机标签页请直接连接浏览器流");
      const fed = deps.roomFederation;
      const remoteSeat = room.seats.find((s) => s.left === undefined && s.remote?.nodeId === item.nodeId && (!item.terminal || s.remote?.terminal === item.terminal)) as (Seat & { readonly remote: SeatRemote }) | undefined;
      if (!fed || !remoteSeat) throw new RoomError(404, "远端成员已离开房间");
      const peer = fed.nodes.book.byFingerprint(remoteSeat.remote.peerFingerprint);
      if (!peer || !peer.inbound) throw new RoomError(503, `节点「${remoteSeat.remote.nodeName}」当前未双向配对`);
      const reach = await fed.nodes.dialer.reach({ fingerprint: peer.fingerprint, port: peer.port, last: peer.last, lan: peer.lan, tailnet: peer.tailnet });
      if (!reach) throw new RoomError(503, `节点「${peer.name}」当前离线`);
      const qs = new URLSearchParams();
      for (const k of ["quality", "fps", "maxWidth", "maxHeight", "scale"]) {
        const v = c.req.query(k);
        if (v !== undefined && /^\d+(\.\d+)?$/.test(v)) qs.set(k, v);
      }
      const basePath = item.browser
        ? `/profile-browser/${encodeURIComponent(item.browser)}/browser/tabs/${encodeURIComponent(item.tab)}/stream`
        : `/browser/tabs/${encodeURIComponent(item.tab)}/stream`;
      const path = `${basePath}${qs.size ? `?${qs.toString()}` : ""}`;
      let upstream: import("node:http").IncomingMessage;
      try {
        upstream = await fed.nodes.dialer.send(
          { host: reach, port: peer.port, fingerprint: peer.fingerprint },
          { method: "GET", path, headers: { authorization: `Bearer ${peer.token}`, accept: "text/event-stream" }, signal: c.req.raw.signal, headTimeoutMs: 15_000 },
        );
      } catch {
        throw new RoomError(503, `节点「${peer.name}」暂时不可达`);
      }
      const outHeaders = new Headers();
      for (const h of ["content-type", "cache-control", "x-accel-buffering"]) {
        const v = upstream.headers[h];
        if (typeof v === "string") outHeaders.set(h, v);
      }
      return new Response(Readable.toWeb(upstream) as unknown as ReadableStream<Uint8Array>, { status: upstream.statusCode ?? 200, headers: outHeaders });
    } catch (err) { return refused(c, err); }
  });

  // A session of this node takes a seat that has none running (one brought from another node, or one whose session
  // ended): the seat's name, face and what it said stay, the session is the one given (user #328: 给原成员换成新会话).
  app.post("/rooms/:id/seats/:handle/terminal", async (c) => {
    const body = await parseBody(c, TakeSeat);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const id = c.req.param("id"), handle = c.req.param("handle").replace(/^@/, "").toLowerCase();
      const room = rooms.get(id);
      const seat = room.seats.find((s) => s.handle === handle);
      if (!seat) throw new RoomError(404, `房间里没有 @${handle}`);
      if (seat.kind === "user") throw new RoomError(400, "用户没有会话");
      if (seat.remote) throw new RoomError(400, "远端节点成员不支持直接替换本机终端，请先移出群聊");
      const now = seat.terminal ? host()?.get(seat.terminal) ?? null : null;
      if (now && now.status !== "exited") throw new RoomError(409, "这个席位的会话还在运行。");
      const info = host()?.get(body.data.terminal);
      if (!info) throw new RoomError(404, "这个节点上没有这个会话");
      if (info.status === "exited") throw new RoomError(409, "这个会话已经结束，恢复之后再拉进来");
      if (info.attachedBg) throw new RoomError(409, "Claude 后台查看终端不能接手群席位");
      const taken = rooms.rebind(id, handle, info.id, wasOf(info));
      deps.roomsChanged?.(id);
      return c.json({ seat: seatView(taken, host(), hasKit, undefined, 0, waiterOf(taken.terminal)) });
    } catch (err) { return refused(c, err); }
  });

  // Resume the session behind an ended seat (§6.2): the same conversation goes on in a new terminal, and the seat keeps
  // its name, face and admin switch. Only the user's screens and admins bring one back; an admin does it with room_manage.
  app.post("/rooms/:id/seats/:handle/resume", async (c) => {
    try {
      const id = c.req.param("id"), handle = c.req.param("handle").replace(/^@/, "").toLowerCase();
      const room = rooms.get(id);
      const seat = room.seats.find((s) => s.handle === handle);
      if (!seat) throw new RoomError(404, `房间里没有 @${handle}`);
      if (seat.kind === "user") throw new RoomError(400, "用户没有会话");
      if (seat.remote) throw new RoomError(400, "远端节点成员不支持从本机恢复会话");
      if (seat.left !== undefined) throw new RoomError(403, "这个席位已经离开房间");
      const info = seat.terminal ? host()?.get(seat.terminal) ?? null : null;
      if (info && info.status !== "exited") throw new RoomError(409, "这个会话还在运行。");
      if (!deps.callLocal) throw new RoomError(503, "这个服务不能恢复会话。");
      // What its terminal says while its record is still here, else what the seat kept: the record is gone once the
      // service has started again, and a seat must be resumable all the same.
      const kept = info?.agentSessionId ? { ...seat, session: sessionOf(info)! } : seat;
      if (!kept.session) throw new RoomError(409, "这个席位是在记下会话 id 之前入座的，找不回它的对话。把它移出房间，再从 Add 把会话重新拉进来。");
      const done = await resumeSeat(rooms, roomOrg(deps.callLocal), id, kept, (terminal) => { const now = host()?.get(terminal); return now ? wasOf(now) : null; });
      const after = host()?.get(done.terminal) ?? null;
      deps.roomsChanged?.(id);
      return c.json({ seat: seatView(done.seat, host(), hasKit, undefined, 0, waiterOf(done.seat.terminal)), terminal: after ? { id: after.id, status: after.status } : { id: done.terminal } }, 201);
    } catch (err) { return refused(c, err); }
  });

  // Its files as they were before its last rewind (user #290: 要退代码时我再单独点一下): what that would do, then do it.
  // Only what its own edits did; one changed since by anyone else is left unless `force`. `?member=`: whose files were
  // shown; the name another's by now, nothing is shown or put back (review #4816). `?rewound=`: which rewind's, as given
  // with the files; taken back again since, others would be put back (review #4817). In the address: an older service
  // passes over them there, and refuses a body with a word it does not know.
  const filesOfWhom = (c: Context): { readonly id: string; readonly handle: string } => {
    const id = c.req.param("id")!, handle = c.req.param("handle")!.replace(/^@/, "").toLowerCase();
    const room = rooms.get(id), rewound = c.req.query("rewound");
    stillThatMember(room, handle, c.req.query("member"));
    if (rewound !== undefined && !/^\d{1,15}$/.test(rewound)) throw new RoomError(400, "rewound: as given with the files");
    if (rewound !== undefined && room.seats.find((s) => s.handle === handle)?.rewound?.at !== Number(rewound)) throw new RoomError(409, `@${handle} 又退回过一次，请重新预览`);
    return { id, handle };
  };
  app.get("/rooms/:id/seats/:handle/rewind/files", (c) => {
    try {
      if (!deps.seatRewind) throw new RoomError(503, "这个服务不能退回会话。");
      const { id, handle } = filesOfWhom(c);
      const files = deps.seatRewind.filesOf(id, handle);
      return c.json({ files, rewound: rooms.get(id).seats.find((s) => s.handle === handle)?.rewound?.at ?? null });
    } catch (err) { return refused(c, err); }
  });
  app.post("/rooms/:id/seats/:handle/rewind/files", async (c) => {
    const body = await parseBody(c, z.object({ force: z.boolean().optional() }).strict());
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      if (!deps.seatRewind) throw new RoomError(503, "这个服务不能退回会话。");
      const { id, handle } = filesOfWhom(c);
      return c.json({ restored: deps.seatRewind.putBack(id, handle, body.data.force === true) });
    } catch (err) { return refused(c, err); }
  });

  // A terminal taken back from its own page (user #395, #397): where it can go back to, then going back there. Whatever
  // rooms it sits in see nothing change.
  app.get("/terminals/:id/rewind", async (c) => {
    try {
      if (!deps.seatRewind) throw new RoomError(503, "这个服务不能退回会话。");
      return c.json(await deps.seatRewind.pointsOf(c.req.param("id")));
    } catch (err) { return refused(c, err); }
  });
  app.post("/terminals/:id/rewind", async (c) => {
    const body = await parseBody(c, z.object({ point: z.string().min(1).max(200), files: z.boolean().optional() }).strict());
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      if (!deps.seatRewind) throw new RoomError(503, "这个服务不能退回会话。");
      return c.json(await deps.seatRewind.rewindTerminal(c.req.param("id"), body.data.point, body.data.files === true));
    } catch (err) { return refused(c, err); }
  });

  // A seat leaves. `?close=end`: its terminal is closed too (its conversation kept); `?close=delete`: and its
  // conversation's record deleted (§6.2 结束、删除). The user may do this to any seat.
  app.delete("/rooms/:id/seats/:handle", async (c) => {
    try {
      const id = c.req.param("id"), handle = c.req.param("handle").replace(/^@/, "").toLowerCase(), close = c.req.query("close");
      if (close !== undefined && close !== "end" && close !== "delete") return c.json({ error: "close is end or delete" }, 400);
      const room = rooms.get(id), seat = room.seats.find((s) => s.handle === handle);
      // Remote seats cannot be ended/deleted from host A; check `seat.remote` BEFORE `closeSeat` so `?close=end|delete`
      // never falls into local `closeSeat` or claims to have terminated the remote terminal (#6162)!
      if (seat?.remote) {
        if (close) throw new RoomError(400, "远端节点成员不支持直接结束或删除会话，请仅移出群聊");
        if (seat.left === undefined) {
          if (deps.roomFederation) await deps.roomFederation.host.unseatRemote(id, handle);
          else rooms.unseat(id, handle);
          deps.roomsChanged?.(id);
        }
        return c.json({ ok: true, closed: false });
      }
      // Ended with work unfinished: it writes its handover note first, unless the user says now (`now=1`).
      if (close && seat?.terminal && deps.callLocal) {
        const live = host()?.get(seat.terminal);
        const handoff = c.req.query("now") !== "1" && seat.left === undefined && owesHandoff(room, seat, !!live && live.status !== "exited");
        const org = roomOrg(deps.callLocal);
        const how = await closeSeat({ store: rooms, stop: (t, transcript, wait) => org.stop(t, transcript, wait), changed: (r) => deps.roomsChanged?.(r) }, id, handle, YOU, close === "delete", handoff);
        return c.json({ ok: true, closed: how === "closed", handingOver: how === "handing over" });
      }
      if (seat?.left === undefined) rooms.unseat(id, handle);
      deps.roomsChanged?.(id);
      return c.json({ ok: true, closed: false });
    } catch (err) { return refused(c, err); }
  });

  // Every member whose session has ended is brought back (§6.2 批量恢复); each says how it went.
  app.post("/rooms/:id/resume", async (c) => {
    try {
      const id = c.req.param("id");
      rooms.get(id);
      if (!deps.callLocal) throw new RoomError(503, "这个服务不能恢复会话。");
      // What a terminal's record says of its session while it is still here is kept first: the seat resumes from that.
      for (const seat of rooms.get(id).seats) {
        if (seat.remote) continue;
        const info = seat.terminal && seat.left === undefined ? host()?.get(seat.terminal) ?? null : null;
        const session = info ? sessionOf(info) : null;
        if (session) rooms.note(id, seat.handle, session);
      }
      const done = await resumeEnded(rooms, roomOrg(deps.callLocal), id, (t) => { const info = host()?.get(t); return info ? info.status : null; }, (t) => { const now = host()?.get(t); return now ? wasOf(now) : null; });
      deps.roomsChanged?.(id);
      return c.json({ resumed: done.filter((d) => !d.error).map((d) => d.handle), failed: done.filter((d) => d.error) });
    } catch (err) { return refused(c, err); }
  });

  // "Do you trust this folder?" answered yes for every member whose screen asks exactly that (§6.2): a session just
  // started in a folder its agent was never in stops there, and a room may hold several. Nothing else a screen asks
  // is answered here.
  app.post("/rooms/:id/trust", (c) => {
    try {
      const id = c.req.param("id");
      const terminals = host();
      const trusted: string[] = [];
      for (const seat of rooms.get(id).seats) {
        if (seat.kind !== "session" || seat.left !== undefined || seat.remote || !seat.terminal || !terminals) continue;
        const info = terminals.get(seat.terminal);
        const yes = info ? trustYes(info) : null;
        if (!yes) continue;
        try { terminals.choose(seat.terminal, yes.pick, yes.label); trusted.push(seat.handle); } catch { /* its screen moved on */ }
      }
      deps.roomsChanged?.(id);
      return c.json({ trusted });
    } catch (err) { return refused(c, err); }
  });

  // The user speaks. Only the user's words come in here: a session speaks through its own channel (Chatroom Kit).
  app.post("/rooms/:id/messages", async (c) => {
    const body = await parseBody(c, Say);
    if (!body.ok) return c.json({ error: body.error }, 400);
    // The app's own number for it (lead #2490), in a header a service of before lets by: sent again after an answer
    // that never came, it is the message already said — not a second one, nor anyone woken again.
    const cid = c.req.header("idempotency-key");
    if (cid !== undefined && !CID.test(cid)) return c.json({ error: "Idempotency-Key: 8 to 64 letters, digits, - or _" }, 400);
    try {
      const id = c.req.param("id");
      const said = cid === undefined ? null : rooms.sentAs(id, cid);
      if (said) return c.json({ message: said, receipts: rooms.get(id).receipts[said.seq] ?? {}, repeated: true }, 200);
      // Reject protected and out-of-scope paths before checking existence so remote callers get no existence oracle (#5237 C-1).
      for (const f of body.data.files ?? []) {
        if (deps.fileAccess && isRoomAttachmentDenied(f, rooms.folderPath(id), deps.fileAccess.denied)) {
          return c.json({ error: "这里存放 AgentSwitch 的凭据，不能作为附件发送" }, 403);
        }
        checkExternalRoomFile(id, f, c.env);
        if (!existsSync(f)) return c.json({ error: `文件不存在：${f}` }, 400);
      }
      const message = rooms.post(id, { from: YOU, text: body.data.text, ...(body.data.files ? { files: body.data.files } : {}), ...(body.data.replyTo === undefined ? {} : { replyTo: body.data.replyTo }), ...(body.data.expects ? { expects: body.data.expects } : {}), ...(body.data.task === undefined ? {} : { task: body.data.task }), ...(body.data.topic === undefined ? {} : { topic: body.data.topic, alsoRoom: body.data.alsoRoom === true }), ...(cid === undefined ? {} : { cid }) });
      deps.roomsChanged?.(id);
      // A member at work is asked beside its turn through its own /btw, and says that answer here (§13). The message
      // keeps its place in the queue: what it is told reaches it when the turn ends.
      void deps.roomDelivery?.quickAnswer(id, message.seq).catch(() => undefined);
      return c.json({ message, receipts: rooms.get(id).receipts[message.seq] ?? {} }, 201);
    } catch (err) { return refused(c, err); }
  });

  // 删除消息 (user #278): the user's, any message. `tell`: those who had it already are told in a line to leave it aside
  // (what a session has read can not be taken back from it).
  app.delete("/rooms/:id/messages/:seq", async (c) => {
    try {
      const id = c.req.param("id");
      const seq = Number(c.req.param("seq"));
      if (!Number.isInteger(seq) || seq < 1) return c.json({ error: "消息编号不对" }, 400);
      // 撤回 (user #288): its sender and those it reached are taken back to before it, where they can be.
      if (c.req.query("rewind") === "1") {
        if (!deps.seatRewind) throw new RoomError(503, "这个服务不能退回会话。");
        const done = await deps.seatRewind.recall(id, seq);
        deps.roomsChanged?.(id);
        return c.json({ ok: true, ...done });
      }
      const done = rooms.deleteMessage(id, seq);
      let told: number | undefined;
      if (c.req.query("tell") === "1" && done.reached.length) {
        told = rooms.post(id, { from: YOU, text: `〔撤回〕#${seq} 已被删除，请忽略它说的内容。`, to: done.reached, expects: "none" }).seq;
      }
      deps.roomsChanged?.(id);
      return c.json({ ok: true, ...done, ...(told === undefined ? {} : { told }) });
    } catch (err) { return refused(c, err); }
  });

  app.post("/rooms/:id/messages/delete", async (c) => {
    const body = await parseBody(c, DeleteMany);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const id = c.req.param("id"), { seqs, tell, rewind } = body.data;
      if (rewind) {
        if (!deps.seatRewind) throw new RoomError(503, "这个服务不能退回会话。");
        return c.json({ ok: true, ...await deps.seatRewind.recallAll(id, seqs) });
      }
      if (deps.seatRewind?.busy(id)) throw new RoomError(409, "正在退回，等它完成再试");
      const { reached, withdrawn, each } = rooms.deleteMessages(id, seqs);
      const about = Object.entries(each).filter(([, e]) => e.reached.length).map(([seq]) => Number(seq));
      const told = tell && reached.length ? rooms.post(id, { from: YOU, text: recalledLine(about), to: reached, expects: "none" }).seq : undefined;
      deps.roomsChanged?.(id);
      return c.json({ ok: true, reached, withdrawn, ...(told === undefined ? {} : { told }) });
    } catch (err) { return refused(c, err); }
  });

  // A terminal's own programs: the Kit's tool server (terminals/roomKitClient.ts) and the agent's waiting program
  // (hookClient.ts `wait`). Not on the remote allowlist; let through the local token check like the hook, and proven
  // the same way: by the terminal's own hook token. Which session asks is that terminal's — it never says so itself.
  app.post("/terminals/room", async (c) => {
    const kit = deps.roomKit, delivery = deps.roomDelivery, terminals = host();
    const id = c.req.header("x-agentswitch-terminal") ?? "";
    const token = /^Bearer\s+(\S+)\s*$/.exec(c.req.header("authorization") ?? "")?.[1];
    const body = await parseBody(c, Asked);
    if (!token || !body.ok || !kit || !delivery || !terminals) return c.json({ error: "bad room call" }, 400);
    try { terminals.profileOf(id, token); } catch { return c.json({ error: "unknown terminal or hook token" }, 403); }
    const asked = body.data;
    if (asked.op === "wait") return c.json(await delivery.wait(id, c.req.raw.signal, asked.handoffs));
    // The Kit's server of an agent that takes no MCP server for one start (agy, Grok): the browser session its
    // terminal was given, which it then carries beside the room's tools. None for the others: theirs is their own.
    if (asked.op === "browser") {
      const given = KIT_BROWSER_HARNESSES.has(terminals.get(id)?.harness ?? "codex") ? terminals.browserGiven(id) : null;
      return c.json({ browser: given });
    }
    kit.met(id);
    // Codex and OpenCode list an MCP server's tools when they start and do not list them again when told they
    // changed (2026-11-23: a Codex session seated after it started had no room tools at all): theirs are always there.
    const always = LISTS_ONCE.has(terminals.get(id)?.harness ?? "");
    const roomToolVersion = (): string => {
      const rbs = deps.roomFederation?.peer.listBindings(id) ?? [];
      const hasRem = rbs.length > 0;
      return `${kit.version(id, always || hasRem)}${hasRem ? `:r${rbs.map((b) => `${b.key}@${b.leaseEpoch}`).sort().join(",")}` : ""}`;
    };
    if (asked.op === "tools") {
      const hasRemote = (deps.roomFederation?.peer.listBindings(id).length ?? 0) > 0;
      return c.json({ tools: kit.tools(id, always || hasRemote), version: roomToolVersion() });
    }
    if (asked.op === "call") {
      const callArgs = asked.args ?? {};
      const localSits = rooms.roomsOf(id);
      const remoteBindings = deps.roomFederation?.peer.listBindings(id) ?? [];
      const hasRemote = remoteBindings.length > 0;
      const askedRoom = typeof callArgs.room === "string" ? callArgs.room.trim() : "";

      // Only `room_*` tools belong to cross-node room federation forwarding; extra tools (e.g., `edge_*`, `passwords`)
      // always run locally in RoomKit (docs/edge-tools-v0.md §1.4).
      if (hasRemote && asked.name.startsWith("room_")) {
        if (asked.name === "room_info" && callArgs.show === "rooms") {
          const localLines = localSits.map((x) => `"${x.room.name}" (local:${x.room.id}) — you are @${x.seat.handle}${x.seat.canAdd ? ", admin" : ""}`);
          const remoteLines = remoteBindings.map((b) => `"${b.roomName}" (${b.hostNodeId}/${b.roomId}) — you are @${b.handle} [remote on ${b.hostName}]`);
          return c.json({ text: [...localLines, ...remoteLines].join("\n") });
        }
        if (asked.name !== "room_admin") {
          type Candidate =
            | { readonly kind: "local"; readonly id: string; readonly qualifiedId: string; readonly name: string }
            | { readonly kind: "remote"; readonly id: string; readonly qualifiedId: string; readonly name: string; readonly binding: (typeof remoteBindings)[number] };
          const allCandidates: Candidate[] = [
            ...localSits.map((x) => ({ kind: "local" as const, id: x.room.id, qualifiedId: `local:${x.room.id}`, name: x.room.name })),
            ...remoteBindings.map((b) => ({ kind: "remote" as const, id: b.roomId, qualifiedId: `${b.hostNodeId}/${b.roomId}`, name: b.roomName, binding: b })),
          ];
          const choices = allCandidates.map((x) => `"${x.name}" (${x.qualifiedId})`).join(", ");
          if (!askedRoom) {
            if (allCandidates.length > 1) {
              return c.json({ text: `You sit in multiple rooms; specify \`room\` with one of: ${choices}`, isError: true });
            }
            const sole = allCandidates[0];
            if (sole?.kind === "remote") {
              const out = await deps.roomFederation!.peer.callRpc(sole.binding.key, asked.name, callArgs);
              if (out.ok && out.answer) return c.json(out.answer);
              return c.json(out.answer ?? { text: `Remote room call failed (${out.error ?? out.status}).`, isError: true });
            }
          } else {
            const lower = askedRoom.toLowerCase();
            const exactQualified = allCandidates.filter((x) => x.qualifiedId.toLowerCase() === lower);
            const matches = exactQualified.length > 0
              ? exactQualified
              : allCandidates.filter((x) => x.id === askedRoom || x.name.toLowerCase() === lower);
            if (matches.length > 1) {
              return c.json({ text: `Ambiguous room "${askedRoom}"; specify an exact room id: ${matches.map((x) => x.qualifiedId).join(", ")}`, isError: true });
            }
            if (matches.length === 1) {
              const hit = matches[0]!;
              if (hit.kind === "remote") {
                const out = await deps.roomFederation!.peer.callRpc(hit.binding.key, asked.name, callArgs);
                if (out.ok && out.answer) return c.json(out.answer);
                return c.json(out.answer ?? { text: `Remote room call failed (${out.error ?? out.status}).`, isError: true });
              }
              const answer = await kit.call(id, asked.name, { ...callArgs, room: hit.id });
              return c.json(answer);
            }
            return c.json({ text: `You are not in room "${askedRoom}". Active rooms: ${choices}`, isError: true });
          }
        }
      }
      const answer = await kit.call(id, asked.name, callArgs);
      return c.json(answer);
    }
    // Held until the tools this terminal has are others than the ones it knows of, or a while has passed.
    const until = Date.now() + (deps.roomWatchMs ?? WATCH_MS);
    while (roomToolVersion() === asked.version && Date.now() < until && !c.req.raw.signal.aborted) await new Promise((r) => setTimeout(r, Math.min(WATCH_STEP_MS, deps.roomWatchMs ?? WATCH_STEP_MS)));
    return c.json({ version: roomToolVersion() });
  });

  // The topics' statuses (user #837; the task list of §9 before): the user gives, changes and takes them away, as a
  // session does with its tool. `topic`: a topic already there given one; else a new topic begun with the title.
  app.post("/rooms/:id/tasks", async (c) => {
    const body = await parseBody(c, z.object({ title: z.string().optional(), detail: z.string().optional(), owner: z.string().optional(), after: z.array(z.number().int()).optional(), topic: z.number().int().optional() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const o = body.data, id = c.req.param("id");
      const task = rooms.addTask(id, YOU, { title: o.title ?? "", ...(o.detail === undefined ? {} : { detail: o.detail }), ...(o.owner === undefined ? {} : { owner: o.owner }), ...(o.after === undefined ? {} : { after: o.after }), ...(o.topic === undefined ? {} : { topic: o.topic }) });
      deps.roomsChanged?.(id);
      return c.json({ task }, 201);
    } catch (err) { return refused(c, err); }
  });

  app.patch("/rooms/:id/tasks/:n", async (c) => {
    const body = await parseBody(c, z.object({ state: z.enum(["todo", "doing", "blocked", "done"]).optional(), owner: z.string().nullable().optional(), title: z.string().optional(), detail: z.string().optional(), note: z.string().optional() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const o = body.data, id = c.req.param("id");
      const task = rooms.setTask(id, YOU, Number(c.req.param("n")), { ...(o.state === undefined ? {} : { state: o.state }), ...(o.owner === undefined ? {} : { owner: o.owner }), ...(o.title === undefined ? {} : { title: o.title }), ...(o.detail === undefined ? {} : { detail: o.detail }), ...(o.note === undefined ? {} : { note: o.note }) });
      deps.roomsChanged?.(id);
      return c.json({ task });
    } catch (err) { return refused(c, err); }
  });

  app.delete("/rooms/:id/tasks/:n", (c) => {
    try { const id = c.req.param("id"); rooms.removeTask(id, YOU, Number(c.req.param("n"))); deps.roomsChanged?.(id); return c.json({ ok: true }); } catch (err) { return refused(c, err); }
  });

  // The pinned notes (§9): the user writes the whole text, as a session does with its tool.
  app.put("/rooms/:id/notes", async (c) => {
    const body = await parseBody(c, WriteNotes);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { const room = rooms.setNotes(c.req.param("id"), YOU, body.data.text); deps.roomsChanged?.(room.id); return c.json({ notes: room.notes }); } catch (err) { return refused(c, err); }
  });

  // The user has seen the sessions' rounds go by (`OK`): counted from here again. Nothing was stopped.
  app.post("/rooms/:id/rounds/ok", (c) => {
    try { rooms.roundsSeen(c.req.param("id")); return c.json({ ok: true }); } catch (err) { return refused(c, err); }
  });

  // 戳一下 (user #236): what waits for these members (all, without `handle`) is given to them now, what they are doing
  // interrupted.
  app.post("/rooms/:id/poke", async (c) => {
    const delivery = deps.roomDelivery;
    if (!delivery) return c.json({ error: "rooms are not delivered here" }, 503);
    const body = (await c.req.json().catch(() => ({}))) as { handle?: unknown };
    try {
      const room = rooms.get(c.req.param("id"));
      const wanted = typeof body.handle === "string" ? [body.handle.replace(/^@/, "").toLowerCase()] : null;
      const open = new Set(Object.values(room.receipts).flatMap((of) => Object.entries(of).filter(([, r]) => r === "sent" || r === "queued").map(([h]) => h)));
      const handles = (wanted ?? [...open]).filter((h) => h !== YOU);
      const results = [];
      for (const handle of handles) {
        const targetSeat = room.seats.find((s) => s.handle === handle && s.left === undefined);
        if (targetSeat?.remote && deps.roomFederation) {
          const r = await deps.roomFederation.host.deliverSeatOnce(room.id, targetSeat.member, targetSeat.remote.leaseEpoch, "poke");
          results.push({ handle, given: r.ok, ...(r.ok ? {} : { why: r.stale ? "远端席位已失效" : "远端节点暂时不可达" }) });
        } else {
          results.push({ handle, ...(await delivery.poke(room.id, handle)) });
        }
      }
      deps.roomsChanged?.(room.id);
      return c.json({ results });
    } catch (err) { return refused(c, err); }
  });

  // A topic (user #568): closed with what it came to or open again, followed or not, read this far.
  app.post("/rooms/:id/topics/:n", async (c) => {
    const body = await parseBody(c, TopicMark);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const id = c.req.param("id"), n = Number(c.req.param("n"));
      if (!Number.isInteger(n) || n < 1) throw new RoomError(400, "话题编号不对");
      if (body.data.closed !== undefined) rooms.closeTopic(id, n, YOU, body.data.closed);
      if (body.data.follow !== undefined || body.data.seen !== undefined) rooms.topicMark(id, n, { ...(body.data.follow === undefined ? {} : { follow: body.data.follow }), ...(body.data.seen === undefined ? {} : { seen: body.data.seen }) });
      deps.roomsChanged?.(id);
      return c.json({ topics: rooms.topicsOf(id) });
    } catch (err) { return refused(c, err); }
  });

  app.post("/rooms/:id/read", async (c) => {
    const body = await parseBody(c, Read);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { const room = rooms.read(c.req.param("id"), body.data.seq); return c.json({ readSeq: room.readSeq }); } catch (err) { return refused(c, err); }
  });
}

/** `length` bytes of an open file from `start`, or as many as there are now. */
function readPart(fd: number, start: number, length: number): Buffer {
  const out = Buffer.alloc(length);
  let got = 0;
  while (got < length) { const n = readSync(fd, out, got, length - got, start + got); if (!n) break; got += n; }
  return out.subarray(0, got);
}

/** A room's lifetime (user #252, 2026-12-08: dispatch 拉的群聊可以设置生命周期，当生命周期到期之后群聊自动解散，如果
 *  里面的 session 是 dispatch 新建的，也自动解散). The dispatch gives a room it makes, or one it is the admin of, a
 *  time to end (`endsAt`); a while before it the room is told once, and at it the room is dissolved as the user's
 *  Dissolve would: its messages and folder gone, the sessions started for it (and in no other room) ended with their
 *  conversations kept, the ones brought in left running. The user takes the end off (PATCH /rooms/:id {endsAt:null}).
 *  The time is kept with the room, so a service started again ends it all the same. */

import { YOU } from "./names.js";
import type { SeatLookup } from "./state.js";
import type { RoomStore } from "./store.js";

/** The shortest and the longest a lifetime may be. */
export const LIFETIME_MIN_MS = 5 * 60_000;
export const LIFETIME_MAX_MS = 30 * 24 * 3600_000;
/** How long before its end a room is told. */
export const ENDS_TOLD_MS = 10 * 60_000;
/** Default idle timeout before Dispatch-started temporary workers in 调度台 are cleaned out (#5556). */
export const DESK_WORKER_IDLE_MS = 30 * 60_000;

const UNITS: Readonly<Record<string, number>> = { m: 60_000, min: 60_000, h: 3600_000, d: 24 * 3600_000 };

/** A lifetime as an agent writes it (`90m`, `2h`, `3d`, `1d12h`), in milliseconds; `off` / `none` → null (no end);
 *  a string that is not one → a sentence saying how. */
export function lifetimeOf(said: string): number | null | string {
  const t = said.trim().toLowerCase().replace(/\s+/g, "");
  if (t === "off" || t === "none" || t === "never") return null;
  const parts = [...t.matchAll(/(\d+(?:\.\d+)?)(min|m|h|d)/g)];
  if (!parts.length || parts.map((p) => p[0]).join("") !== t) return `A lifetime is written like 90m, 2h, 3d or 1d12h (or "off" for none); "${said}" is not one.`;
  const ms = Math.round(parts.reduce((sum, p) => sum + Number(p[1]) * UNITS[p[2]!]!, 0));
  if (ms < LIFETIME_MIN_MS) return "A lifetime is 5 minutes at least.";
  if (ms > LIFETIME_MAX_MS) return "A lifetime is 30 days at most.";
  return ms;
}

/** How long is left, in the words a room is told (`10 分钟`, `5 小时`, `3 天`). */
export function leftIn(ms: number): string {
  const min = Math.max(1, Math.round(ms / 60_000));
  if (min < 60) return `${min} 分钟`;
  const h = Math.round(min / 60);
  return h < 24 ? `${h} 小时` : `${Math.round(h / 24)} 天`;
}

/** What a tick does to a room whose time has come: dissolve it (the same steps as DELETE /rooms/:id). */
export type EndRoom = (id: string) => Promise<void>;

/** Looked at every little while: the rooms near their end told, the ones past it dissolved. Returns the rooms
 *  dissolved this time. */
export async function endRooms(store: RoomStore, end: EndRoom, now: number, changed?: (id: string) => void): Promise<string[]> {
  const ended: string[] = [];
  for (const room of store.list()) {
    if (room.endsAt === undefined || room.desk) continue;
    if (now >= room.endsAt) {
      try { await end(room.id); ended.push(room.id); } catch (err) { console.error(`rooms: ending ${room.id}`, err); }
      continue;
    }
    if (!room.endsTold && room.endsAt - now <= ENDS_TOLD_MS) {
      store.post(room.id, { from: YOU, text: `〔自动解散〕这个房间 ${leftIn(room.endsAt - now)}后解散：为它新开的会话会一起结束并删除会话记录，被拉进来的会话不受影响。要留着它，在房间的 ⋯ 菜单里取消自动解散。`, expects: "none" });
      store.toldEnds(room.id);
      changed?.(room.id);
    }
  }
  return ended;
}

/** Sweeps idle agent-started temporary workers in 调度台 (default 30 min idle) and any temporary worker elsewhere with an
 *  explicit per-seat `idleTtlMs` (#5556, #5560). Never reaps:
 *  - preexisting user sessions or admin seats (`!byAgent || preexisting || canAdd`)
 *  - seats pinned with `idleTtlMs === null` (`"off"`)
 *  - terminals currently busy/waiting/reconnecting/etc., or running background subagents / bg sessions
 *  - seats owning an unfinished (`doing`/`blocked`) task or holding pending/undelivered receipts
 *  - terminals with recent PTY output (`lastOutputAt`) within the idle window */
export async function sweepIdleWorkers(o: {
  readonly store: RoomStore;
  readonly seat: SeatLookup;
  readonly close: (roomId: string, handle: string, by: string) => Promise<void>;
  readonly changed?: (roomId: string) => void;
  readonly now: number;
  readonly defaultDeskIdleMs?: number;
}): Promise<readonly { readonly room: string; readonly handle: string }[]> {
  const swept: { room: string; handle: string }[] = [];
  const deskDefault = o.defaultDeskIdleMs ?? DESK_WORKER_IDLE_MS;
  for (const room of o.store.list()) {
    const actor = room.seats.find((s) => s.kind === "session" && s.left === undefined && s.canAdd)?.handle ?? YOU;
    for (const seat of room.seats) {
      if (seat.kind !== "session" || seat.left !== undefined) continue;
      if (!seat.byAgent || seat.preexisting || seat.canAdd) continue;
      if (seat.idleTtlMs === null) continue;
      const ttl = typeof seat.idleTtlMs === "number" ? seat.idleTtlMs : (room.desk === true ? deskDefault : null);
      if (ttl === null) continue;

      const live = seat.terminal ? o.seat(seat.terminal) : null;
      const activeTask = room.tasks.some((t) => t.owner === seat.handle && (t.state === "doing" || t.state === "blocked"));
      const pendingReceipt = Object.values(room.receipts).some((of) => {
        const r = of[seat.handle];
        return r === "sent" || r === "queued" || r === "delivered";
      });
      const activelyWorking = (live !== null && live.state !== "idle" && live.state !== "exited") || Boolean(live?.activeBackground);
      if (activelyWorking || activeTask || pendingReceipt) {
        o.store.touchSeat(room.id, seat.handle, o.now);
        continue;
      }

      const activeAt = Math.max(seat.joinedAt, seat.lastActiveAt ?? 0, live?.lastOutputAt ?? 0);
      if (o.now - activeAt < ttl) {
        if (live?.lastOutputAt && live.lastOutputAt > (seat.lastActiveAt ?? 0)) {
          o.store.touchSeat(room.id, seat.handle, live.lastOutputAt);
        }
        continue;
      }

      const inOtherRoom = o.store.list().some((other) => other.id !== room.id && other.seats.some((s) =>
        s.kind === "session" && s.left === undefined && (
          (seat.terminal && s.terminal === seat.terminal) ||
          (seat.was?.agent && seat.session?.id && s.was?.agent === seat.was.agent && s.session?.id === seat.session.id)
        )));
      try {
        if (inOtherRoom) {
          // Still actively seated in another room: unseat from this room only without stopping or deleting its session.
          o.store.unseat(room.id, seat.handle, actor);
          o.changed?.(room.id);
        } else {
          await o.close(room.id, seat.handle, actor);
        }
        swept.push({ room: room.id, handle: seat.handle });
      } catch (err) {
        console.error(`rooms: sweeping idle worker ${room.id}/@${seat.handle}`, err);
      }
    }
  }
  return swept;
}

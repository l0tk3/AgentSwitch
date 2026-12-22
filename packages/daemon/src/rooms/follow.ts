/** Seats follow their sessions (docs/chatroom-v0.md §6.2). A seat names a terminal, and a terminal does not last: the
 *  service starts again, or the user closes it and resumes the session in another. The conversation is the same one;
 *  so the seat keeps the agent's own session id while its terminal lives, and when that terminal is gone and the same
 *  session runs in another, the seat goes there by itself — nobody has to bring it back. */

import type { RoomStore, Seat, SeatSession, SeatWas } from "./store.js";

/** A terminal as the rooms need to know it. */
export type Running = {
  readonly id: string;
  readonly exited: boolean;
  /** The agent's own session id, once it has said it. */
  readonly session: string | null;
  /** The session it was continued from; with `forked` it is a new session, not that one. */
  readonly resumedFrom: string | null;
  readonly forked: boolean;
  /** Opened via `claude attach <bgId>`: never follows or takes a room seat (lead #2939, review #2940). */
  readonly attachedBg?: boolean;
  /** The folder it was started in. */
  readonly cwd: string;
  readonly mode?: string;
  readonly model?: string;
  readonly effort?: string;
  readonly profile?: string;
  readonly was: SeatWas;
};

const sessionOf = (t: Running): SeatSession | null =>
  t.session ? { id: t.session, cwd: t.cwd, ...(t.mode ? { mode: t.mode } : {}), ...(t.model ? { model: t.model } : {}), ...(t.effort ? { effort: t.effort } : {}), ...(t.profile ? { profile: t.profile } : {}) } : null;

/** Looks at every seat once: one whose terminal lives has its session noted; one whose terminal is gone or has ended
 *  is moved to the terminal its session runs in now, if there is one. The rooms whose seats moved. */
export function follow(store: RoomStore, running: readonly Running[]): string[] {
  const byId = new Map(running.map((t) => [t.id, t]));
  const alive = running.filter((t) => !t.exited && !t.attachedBg);
  const moved: string[] = [];
  for (const room of store.list()) {
    const taken = new Set(room.seats.flatMap((s) => (s.left === undefined && s.terminal ? [s.terminal] : [])));
    const idOf = (s: Seat): string | null => s.session?.id ?? (s.terminal ? byId.get(s.terminal)?.session : null) ?? null;
    const sits = room.seats.filter((s) => s.kind === "session" && s.left === undefined && s.terminal);
    // Those known by their session first, whatever their place in the room: one known only by its name took the
    // terminal of another's session, and that one's messages with it (review #4480).
    const nameless = sits.filter((s) => !idOf(s));
    const known = room.seats.filter((s) => s.kind === "session" && idOf(s));   // also of who left: still not another's
    for (const seat of [...sits.filter((s) => idOf(s)), ...nameless]) {
      if (!seat.terminal) continue;
      const now = byId.get(seat.terminal);
      if (now && !now.exited) {
        const session = sessionOf(now);
        if (session) store.note(room.id, seat.handle, session);
        continue;
      }
      const free = alive.filter((t) => !taken.has(t.id) && t.was.agent === seat.was?.agent);
      // The same session, by its id: running again, or continued (not forked) in another terminal.
      const id = idOf(seat);
      let next = id ? free.find((t) => t.session === id || (t.resumedFrom === id && !t.forked)) : undefined;
      // A seat whose session was never said (kept before session ids were, or ended before it began) has only its agent
      // and its name: moved when exactly one terminal fits it, no session of another seat's (nor a fork of one), and it
      // is the only seat that terminal fits.
      if (!next && !id) {
        const alike = (s: Seat): boolean => s !== seat && byId.get(s.terminal!)?.exited !== false && s.was?.agent === seat.was?.agent && s.was?.name === seat.was?.name;
        const others = (t: Running): boolean => known.some((s) => s.was?.agent === t.was.agent && (idOf(s) === t.session || idOf(s) === t.resumedFrom));
        const same = free.filter((t) => t.was.name === seat.was?.name && !others(t));
        if (same.length === 1 && !nameless.some(alike)) next = same[0];
      }
      if (!next) continue;
      try {
        store.rebind(room.id, seat.handle, next.id, next.was);
        const session = sessionOf(next);
        if (session) store.note(room.id, seat.handle, session);
        taken.add(next.id);
        moved.push(room.id);
      } catch { /* taken meanwhile: it stays ended */ }
    }
  }
  return [...new Set(moved)];
}

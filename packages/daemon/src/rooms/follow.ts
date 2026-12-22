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
 *  is moved to the terminal its session runs in now, if there is one. The rooms whose seats moved.
 *
 *  A seat on the wrong terminal gets another session's messages (lead #4480), so each room is gone through by how sure
 *  a match is, not by the order of its seats: the session a terminal runs, then the one it was resumed from, then the
 *  name. What is another seat's, also of a member who left, is up for nobody (review #4482, #4489). */
export function follow(store: RoomStore, running: readonly Running[]): string[] {
  const byId = new Map(running.map((t) => [t.id, t]));
  const alive = running.filter((t) => !t.exited && !t.attachedBg);
  const moved = new Set<string>();
  for (const room of store.list()) {
    const all = room.seats.filter((s) => s.kind === "session");
    // The sessions that are each seat's: the one kept, and the one its terminal says it is in (another since a /resume).
    const ids = new Map(all.map((s) => [s, [s.session?.id, s.terminal ? byId.get(s.terminal)?.session : null].filter((x) => !!x) as string[]]));
    const taken = new Set<string>();
    const waiting = new Set<Seat>();
    for (const seat of all) {
      if (seat.left !== undefined || !seat.terminal) continue;
      taken.add(seat.terminal);
      const now = byId.get(seat.terminal);
      if (!now || now.exited) { waiting.add(seat); continue; }
      const session = sessionOf(now);
      if (session) store.note(room.id, seat.handle, session);
    }
    const free = (seat: Seat): Running[] => alive.filter((t) => !taken.has(t.id) && t.was.agent === seat.was?.agent);
    const others = (seat: Seat, t: Running, id: string | null): boolean => id !== null && all.some((s) => s !== seat && s.was?.agent === t.was.agent && ids.get(s)!.includes(id));
    const move = (seat: Seat, to: Running | undefined): void => {
      if (!to) return;
      waiting.delete(seat);
      try {
        store.rebind(room.id, seat.handle, to.id, to.was);
        const session = sessionOf(to);
        if (session) store.note(room.id, seat.handle, session);
        taken.add(to.id);
        moved.add(room.id);
        if (to.session) ids.get(seat)!.push(to.session);   // its own from here on, in this look too (review #4496)
      } catch { /* taken meanwhile: it stays ended */ }
    };
    const idOf = (seat: Seat): string | null => ids.get(seat)![0] ?? null;
    // The same session, by its id: running again.
    for (const seat of [...waiting]) { const id = idOf(seat); if (id) move(seat, free(seat).find((t) => t.session === id)); }
    // Continued (not forked) in another terminal, which is in no other seat's session by now.
    for (const seat of [...waiting]) { const id = idOf(seat); if (id) move(seat, free(seat).find((t) => t.resumedFrom === id && !t.forked && !others(seat, t, t.session))); }
    // A seat whose session was never said (it ended before it began, or was taken before ids were kept) has only its
    // agent and its name: moved when just one terminal fits it, and it is the only such seat.
    const nameless = [...waiting].filter((s) => !idOf(s));
    const left = new Set(all.flatMap((s) => (s.left !== undefined && s.terminal ? [s.terminal] : [])));
    const fits = nameless.map((seat) => ({
      seat,
      alone: !nameless.some((s) => s !== seat && s.was?.agent === seat.was?.agent && s.was?.name === seat.was?.name),
      to: free(seat).filter((t) => t.was.name === seat.was?.name && !left.has(t.id) && !others(seat, t, t.session) && !others(seat, t, t.resumedFrom)),
    }));
    for (const { seat, alone, to } of fits) if (alone && to.length === 1) move(seat, to[0]);
  }
  return [...moved];
}

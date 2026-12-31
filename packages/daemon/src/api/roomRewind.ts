/** A member taken back to before a room's message (rooms/rewind.ts; user #288, #290, #293): its record is cut as a new
 *  session, its terminal is closed and the new session goes on in another, where its seat sits — name, face, switches
 *  and all. What it was handed in the stretch taken back is on its way to it again; what it said there is marked
 *  「已退回」. Only Claude Code's (its record is known); only its conversation — its files go back only when the user
 *  asks (`filesOf`, `putBack`).
 *
 *  - recalling a message (撤回): its sender goes back to before it sent it, each member that had it to before it was
 *    handed it;
 *  - Claude's safeguard refused a member's reply to a room's message: it goes back to before that message, which is
 *    not given to it again, and its face carries a mark until the user has seen it. When the user chose so (rooms
 *    settings, user #2286) it goes back as soon as Claude Code falls back to another model on such a flag, without
 *    waiting for the safeguard to stop it. */

import { AsyncLocalStorage } from "node:async_hooks";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, rmSync, statSync } from "node:fs";
import { dirname, join } from "node:path";
import type { Ask } from "./roomOrg.js";
import { roomOrg } from "./roomOrg.js";
import { resumeSeat } from "../rooms/kit.js";
import { agyCutAtPoint, agyCutBeforeHanded, agyCutBeforeRead, agyCutBeforeSent, agyPoints, appendPiBranch, claudePoints, codexCutAtPoint, codexPoints, cutAtPoint, opencodePoints, piCutAtPoint, piPoints, codexCutBeforeHanded, cutFrom, codexCutBeforeSent, cutBeforeHanded, cutBeforeRead, cutBeforeRefused, cutBeforeSent, envelope, filesBack, piCutBeforeHanded, piCutBeforeSent, putFilesBack, readRecord, refusedLast, seqsOf, writeCodexCut, writeCut, type Cut, type FileBack, type RewindPoint } from "../rooms/rewind.js";
import { RoomError, type RoomStore, type Seat, type SeatSession, type SeatWas } from "../rooms/store.js";
import { YOU } from "../rooms/names.js";
import { AgySubagentForkUnsupportedError } from "../sessions/agyFork.js";
import { AgyRevertPostCommitError } from "../terminals/agyRevert.js";
import type { TerminalHost, TerminalInfo } from "../terminals/host.js";
import { headLines, tailLines } from "../sessions/jsonl.js";
import { writeLines } from "../util/lines.js";
import { sleep } from "../util/sleep.js";

export type RewindDeps = {
  readonly rooms: RoomStore;
  readonly host: () => TerminalHost | undefined;
  readonly callLocal?: Ask;
  /** Where a session's record is, by its agent and id. */
  readonly locate: (agent: string, session: string) => string | null;
  /** The new session runs under the profile the old one did. */
  readonly noteProfile: (session: string, profile: string | null, agent?: string) => void;
  readonly sessionOf: (info: TerminalInfo) => SeatSession | null;
  readonly wasOf: (info: TerminalInfo) => SeatWas;
  readonly changed?: (roomId: string) => void;
  /** Where what Rewind Files… needs of a record taken back from is kept, once that record is deleted (user #921:
   *  `$AGENTSWITCH_HOME/rooms/rewound`). Without it the record taken back from stays. */
  readonly keep?: string;
  /** Session `from` of `agent` is gone, `to` goes on from it: AgentSwitch's own notes of it (its title, the name the
   *  user gave it, its profile) go with it. */
  readonly reidentified?: (agent: string, from: string, to: string) => void;
  /** The other records of `agent` a record taken back from could be beside session `id`'s (the one-time clean-up):
   *  Claude Code's in its folder, Codex's of the same folder. */
  readonly siblings?: (agent: string, id: string) => readonly { readonly id: string; readonly path: string }[];
  /** Between asks to delete a record still held (its terminal closing). */
  readonly retryMs?: number;
  /** Forks an Antigravity (`agy`) conversation via official ACP `session/fork` strictly before `beforeStepIndex`. */
  readonly forkAgy?: (opts: {
    readonly sessionId: string;
    readonly cwd: string;
    readonly beforeStepIndex: number;
    readonly prevTurnStepIndex: number;
    readonly sourceTranscriptPath: string;
  }) => Promise<{ readonly id: string }>;
  /** Rewinds an Antigravity (`agy`) conversation in place (conversation-only, files untouched) when `session/fork`
   *  rejects a conversation that invoked subagents. */
  readonly revertAgy?: (opts: {
    readonly sessionId: string;
    readonly cwd: string;
    readonly beforeStepIndex: number;
    readonly expectedPromptText: string;
    readonly sourceTranscriptPath: string;
    readonly profile?: string | null;
  }) => Promise<{ readonly id: string }>;
};

export type Recalled = { readonly reached: string[]; readonly withdrawn: string[]; readonly rewound: Rewound[]; readonly told?: number };

/** How many runs of numbers that line names. */
const RECALLED_RUNS = 60;

/** What a member that has deleted messages in its conversation is told. */
export const recalledLine = (seqs: readonly number[]): string => {
  // Three and more in a row as one (`#3–#9`); of very many only the latest are named, or the line fills a context.
  const runs: [number, number][] = [];
  for (const n of [...seqs].sort((a, b) => a - b)) { const last = runs.at(-1); if (last && n === last[1] + 1) last[1] = n; else runs.push([n, n]); }
  const said = runs.slice(-RECALLED_RUNS), left = runs.slice(0, -RECALLED_RUNS).reduce((sum, [a, b]) => sum + b - a + 1, 0);
  const names = said.flatMap(([a, b]) => (b - a >= 2 ? [`#${a}–#${b}`] : a === b ? [`#${a}`] : [`#${a}`, `#${b}`])).join("、");
  return `〔撤回〕${names}${left ? `，还有更早的 ${left} 条，` : " "}已被删除，请忽略${seqs.length > 1 ? "它们" : "它"}说的内容。`;
};

export type Rewound = { readonly handle: string; readonly ok: true; readonly terminal: string; readonly again: readonly number[] } | { readonly handle: string; readonly ok: false; readonly error: string };

/** How a member came by a message: it was handed it, sent it, or read it itself with room_read, not named in it (user
 *  #390). */
type Point = { readonly kind: "handed" | "sent" | "read"; readonly seq: number };
/** `recall`: to before the earliest of `points` as its own record has them — not by their numbers: what waited for a
 *  member may reach it after what was said later (user #4561). `fellBack`: not refused yet, but Claude Code fell back
 *  to another model on a flag in the turn going on (user #2286). */
type How = { readonly kind: "recall"; readonly points: readonly Point[] } | { readonly kind: "refused"; readonly fellBack?: true };

/** The earliest cut the points give, by the line it begins at, and the messages the record does not have. */
function earliest<C extends Cut>(points: readonly Point[], cutOf: (p: Point) => C | null): { readonly cut: C | null; readonly seq: number; readonly missed: readonly number[] } {
  let cut: C | null = null, seq = 0;
  const missed: number[] = [];
  for (const p of points) {
    const c = cutOf(p);
    if (!c) missed.push(p.seq);
    else if (!cut || c.line < cut.line) { cut = c; seq = p.seq; }
  }
  return { cut, seq, missed };
}

/** Rooms whose messages are being recalled: one recall at a time (it goes member by member), and no clearing meanwhile. */
const RECALLING = new Set<string>();

const BUSY = new Set<string>();

export class SeatRewind {
  /** Refused replies already dealt with, by their line's id. */
  private readonly refusals = new Set<string>();
  /** Terminals being taken back because Claude Code fell back to another model (`fellBack`). */
  private readonly falling = new Set<string>();
  /** Terminals a fallback took back to, until a turn of theirs ends on the model chosen: one that falls back again
   *  there (a flag on what every request carries — its folder, its instructions) goes on with the other model rather
   *  than going back before message after message (review #2289). */
  private readonly cameBack = new Set<string>();
  /** Shared with `api/shared.ts` `sessionLocks(deps)` so in-place rewinds serialize cleanly with concurrent
   *  session deletion, batch deletion, and `/terminals/resume` through recovery and rebind (#7689/#7690). */
  readonly sessionLocks = new Set<string>();
  private readonly internalResume = new AsyncLocalStorage<{ key: string; used: boolean }>();
  constructor(private readonly d: RewindDeps) {}

  /** Grants a single in-process `POST /terminals/resume` belonging to the active in-place rewind owner without
   *  releasing `sessionLocks` or exposing any external HTTP parameter (#7690/#7691). */
  takeResume(key: string): boolean {
    const permit = this.internalResume.getStore();
    if (!permit || permit.used || permit.key !== key || !this.sessionLocks.has(key)) return false;
    permit.used = true;
    return true;
  }

  private agyLease() {
    let key: string | undefined;
    const wrap = (ask: Ask): Ask => async (method, path, body) => {
      if (!key || method !== "POST" || path !== "/terminals/resume") return ask(method, path, body);
      const permit = { key, used: false };
      try { return await this.internalResume.run(permit, () => ask(method, path, body)); }
      finally { permit.used = true; }
    };
    return {
      wrap,
      claim: (id: string): boolean => {
        const lock = `agy:${id}`;
        if (this.sessionLocks.has(lock)) return false;
        this.sessionLocks.add(lock);
        key = lock;
        return true;
      },
      release: (): void => {
        if (key) this.sessionLocks.delete(key);
        key = undefined;
      },
    };
  }

  private recordOf(seat: Seat, agent: string): { readonly path: string; readonly session: SeatSession; readonly info: TerminalInfo | null } {
    const info = seat.terminal ? this.d.host()?.get(seat.terminal) ?? null : null;
    const session = (info ? this.d.sessionOf(info) : null) ?? seat.session ?? null;
    if (!session) throw new RoomError(409, `@${seat.handle} 没有记下会话，找不到它的对话记录。`);
    const hooked = agent === "claude-code" && info && seat.terminal ? this.d.host()?.recordFileOf(seat.terminal) : null;
    const path = hooked ?? this.d.locate(agent, session.id);
    if (!path || !existsSync(path)) throw new RoomError(409, `找不到 @${seat.handle} 的对话记录。`);
    return { path, session, info };
  }

  /** Whether seat `handle` in `roomId` still points to the same member instance, terminal, and source session
   *  (guards against concurrent `fresh` rebind or `unseat`+`seat` replacement while async fork/resume was in flight). */
  private seatStillMatches(
    roomId: string,
    handle: string,
    expectedTerminal: string | undefined,
    expectedSessionId: string,
    expectedMember: string | undefined,
    resumedTerminal?: string,
  ): boolean {
    try {
      const cur = this.d.rooms.get(roomId).seats.find((s) => s.handle === handle);
      if (!cur || cur.kind !== "session" || cur.left !== undefined) return false;
      // During a same-ID in-place resume, the daemon's periodic `follow()` may have already moved this exact local
      // member onto `resumedTerminal`; allow ONLY that exact live resumed terminal without relaxing real replacements.
      if (cur.terminal !== expectedTerminal) {
        if (!resumedTerminal || !expectedMember || cur.remote || cur.terminal !== resumedTerminal || cur.session?.id !== expectedSessionId) return false;
        const resumed = this.d.host()?.get(resumedTerminal);
        if (!resumed || resumed.status === "exited" || resumed.harness !== "agy" || this.d.sessionOf(resumed)?.id !== expectedSessionId) return false;
      }
      if (expectedMember !== undefined && cur.member !== expectedMember) return false;
      if (cur.session && cur.session.id !== expectedSessionId) return false;
      const curInfo = cur.terminal ? this.d.host()?.get(cur.terminal) ?? null : null;
      const curSession = (curInfo ? this.d.sessionOf(curInfo) : null) ?? cur.session ?? null;
      return curSession?.id === expectedSessionId;
    } catch {
      return false;
    }
  }

  /** Ensure a verified local seat has `session` persisted on RoomStore before `org.stop` removes its live terminal
   *  from `TerminalHost` (#6909: `host.remove` drops `host.get(oldTerminal)` before post-stop `seatStillMatches`). */
  private ensureSeatNoted(
    roomId: string,
    handle: string,
    expectedTerminal: string | undefined,
    session: SeatSession,
    expectedMember: string | undefined,
  ): boolean {
    if (!this.seatStillMatches(roomId, handle, expectedTerminal, session.id, expectedMember)) return false;
    const cur = this.d.rooms.get(roomId).seats.find((s) => s.handle === handle);
    if (!cur || cur.remote) return false;
    if (!cur.session) this.d.rooms.note(roomId, handle, session);
    return this.seatStillMatches(roomId, handle, expectedTerminal, session.id, expectedMember);
  }

  /** Immediately before stopping `oldTerminal`, scan every live local room seat currently bound to `oldTerminal`
   *  (including seats added mid-fork outside the initial snapshot) and persist `session` onto any un-noted seat so
   *  `follow()` cannot misbind it after `host.remove` and `sourceStillReferenced` preserves `session.id` (#6909, #6926). */
  private persistAllSeatsOnTerminal(oldTerminal: string, session: SeatSession): boolean {
    if (!this.terminalStillMatches(oldTerminal, session.id)) return false;
    for (const r of this.d.rooms.list()) {
      for (const s of this.d.rooms.get(r.id).seats) {
        if (s.kind !== "session" || s.left !== undefined || s.remote) continue;
        if (s.terminal !== oldTerminal) continue;
        if (!this.ensureSeatNoted(r.id, s.handle, oldTerminal, s.session ?? session, s.member)) return false;
      }
    }
    return true;
  }

  /** Whether any active room seat or live terminal still references `sessionId` or `oldTerminal`. */
  private sourceStillReferenced(sessionId: string, oldTerminal: string | undefined): boolean {
    for (const r of this.d.rooms.list()) {
      for (const s of this.d.rooms.get(r.id).seats) {
        if (s.kind !== "session" || s.left !== undefined) continue;
        if (s.session?.id === sessionId) return true;
        if (oldTerminal && s.terminal === oldTerminal) return true;
      }
    }
    for (const t of this.d.host()?.list?.() ?? []) {
      if (t.status !== "exited" && t.id !== oldTerminal && this.d.sessionOf(t)?.id === sessionId) return true;
    }
    return false;
  }

  /** Whether `terminalId` still runs `expectedSessionId` (never stop or drop a terminal that moved to another session). */
  private terminalStillMatches(terminalId: string, expectedSessionId: string): boolean {
    const curInfo = this.d.host()?.get(terminalId);
    if (!curInfo) return false;
    return this.d.sessionOf(curInfo)?.id === expectedSessionId;
  }

  /** Whether any OTHER live terminal (besides `ignoreTerminal`) is currently running `sessionId`. Used before an
   *  in-place `agy` revert so we never mutate a DB while another terminal holds the same conversation open. */
  private otherLiveTerminalHoldingSession(sessionId: string, ignoreTerminal: string | undefined): boolean {
    for (const t of this.d.host()?.list?.() ?? []) {
      if (t.status !== "exited" && t.id !== ignoreTerminal && this.d.sessionOf(t)?.id === sessionId) return true;
    }
    return false;
  }

  /** Best-effort cleanup of an unused forked session when a rewind aborts after `forkAgy` already created `id`. */
  private async cleanupOrphanFork(agent: string, id: string): Promise<void> {
    if (!this.d.callLocal) return;
    if (agent === "agy" && this.sourceStillReferenced(id, undefined)) return;
    try {
      await this.d.callLocal("DELETE", `/sessions/${agent}/${encodeURIComponent(id)}`, agent === "agy" ? { auto: true } : undefined);
    } catch { /* best effort */ }
  }

  /** Takes one seat back. `skip`: messages not given to it again. Claude Code and Codex: the record cut as a new
   *  session, gone on with in a new terminal; pi: a branch of its own session (its /tree), gone on with in a new
   *  terminal; OpenCode: its own server reverts the session in place (user #296). */
  async rewind(roomId: string, handle: string, how: How, why: "recall" | "safeguard", skip: readonly number[] = []): Promise<Rewound & { readonly cut?: Cut; readonly missed?: readonly number[] }> {
    const key = `${roomId}:${handle}`;
    if (BUSY.has(key)) return { handle, ok: false, error: "正在退回" };
    const heldLocks = [key];
    const lease = this.agyLease();
    BUSY.add(key);
    const acquireLock = (lock: string): boolean => {
      if (BUSY.has(lock)) return false;
      BUSY.add(lock);
      heldLocks.push(lock);
      return true;
    };
    try {
      const room = this.d.rooms.get(roomId);
      const seat = room.seats.find((s) => s.handle === handle);
      if (!seat || seat.kind !== "session" || seat.left !== undefined) return { handle, ok: false, error: "不在房间里" };
      if (seat.remote) return { handle, ok: false, error: "远端节点成员暂不支持退回" };
      const agent = this.d.host()?.get(seat.terminal ?? "")?.harness ?? seat.was?.agent ?? "";
      if (how.kind === "refused" && agent !== "claude-code") return { handle, ok: false, error: "只有 Claude Code 有 safeguard 退回" };
      const points = how.kind === "recall" ? how.points : [];
      // The message it goes back to before, and those its record does not have.
      let to = 0, missed: readonly number[] = [];
      const pick = <C extends Cut>(cutOf: (p: Point) => C | null): C | null => { const e = earliest(points, cutOf); to = e.seq; missed = e.missed; return e.cut; };
      const finish = (cut: Cut, terminal: string, record: string, line = cut.line): Rewound & { readonly cut: Cut; readonly missed: readonly number[] } => {
        const left = new Set([...skip, ...(how.kind === "refused" ? cut.first : points.map((p) => p.seq))]);
        const again = cut.handed.filter((s) => !left.has(s));
        this.d.rooms.rewind(roomId, handle, cut.at, again, { at: Date.now(), why, seq: how.kind === "refused" ? cut.first[0] ?? 0 : to, record, line, marked: why === "safeguard", agent }, [...left]);
        this.d.changed?.(roomId);
        return { handle, ok: true, terminal, again, cut, missed };
      };
      const missing = how.kind === "refused" ? "它被拒的回复不是在回群里的消息" : "它的对话记录里没有这条消息";
      if (points.length && points.every((p) => p.kind === "read") && agent !== "claude-code" && agent !== "agy") return { handle, ok: false, error: "只有 Claude Code 和 Antigravity 能退回到它自己读群之前" };

      if (agent === "opencode") {
        if (how.kind === "refused" || !seat.terminal) return { handle, ok: false, error: missing };
        const text = (m: Record<string, unknown>) => (typeof m.text === "string" ? m.text : "");
        const at = (ms: readonly Record<string, unknown>[], p: Point): number => {
          if (p.kind === "read") return -1;
          const mark = p.kind === "handed" ? envelope(room.name, p.seq) : `#${p.seq} sent in "${room.name}"`;
          const raw = JSON.stringify(mark).slice(1, -1);
          return ms.findIndex((m) => p.kind === "handed" ? m.type === "user" && text(m).includes(mark) : m.type === "assistant" && JSON.stringify(m).includes(raw));
        };
        const done = await this.d.host()?.revertTo(seat.terminal, (ms) => pick((p) => { const line = at(ms, p); return line < 0 ? null : { line, handed: [], at: null, first: [] }; })?.line ?? -1);
        if (done === undefined) return { handle, ok: false, error: "它的终端已经结束（OpenCode 要在它运行时才能退回）" };
        if (!done) return { handle, ok: false, error: missing };
        const texts = done.removed.filter((m) => m.type === "user").map(text);
        const first = texts.find((t) => t.includes("[Room ")) ?? "";
        const created = Number((done.removed[0]?.time as Record<string, unknown> | undefined)?.created);
        return finish({ line: 0, handed: seqsOf(texts, room.name), at: Number.isFinite(created) ? created : null, first: seqsOf([first], room.name) }, seat.terminal, "");
      }

      if (agent !== "claude-code" && agent !== "codex" && agent !== "pi" && agent !== "agy") return { handle, ok: false, error: `${agent || "这个 agent"} 还不能退回` };
      if (!this.d.callLocal) return { handle, ok: false, error: "这个服务不能重开会话" };
      const { path, session, info } = this.recordOf(seat, agent);
      const org = roomOrg(lease.wrap(this.d.callLocal));
      const stop = async () => { if (seat.terminal && info && info.status !== "exited") await org.stop(seat.terminal); };
      // Where else it sits, by its terminal or its session (user #392: after a rewind its other rooms knew only the
      // terminal that was closed): those seats go on in the new terminal too.
      const elsewhere = this.d.rooms.list().flatMap((r) => r.id === roomId ? [] : r.seats
        .filter((s) => s.kind === "session" && s.left === undefined && ((seat.terminal && s.terminal === seat.terminal) || s.session?.id === session.id))
        .map((s) => ({ room: r.id, roomName: r.name, handle: s.handle, member: s.member, terminal: s.terminal, session: s.session ?? session })));
      const goOn = async (id: string) => {
        const next = { ...seat, session: { ...session, id } };
        const done = await resumeSeat(this.d.rooms, org, roomId, next, (t) => { const now = this.d.host()?.get(t); return now ? this.d.wasOf(now) : null; });
        this.d.rooms.note(roomId, handle, next.session);
        for (const o of elsewhere) {
          try {
            this.d.rooms.rebind(o.room, o.handle, done.terminal, done.seat.was!);
            this.d.rooms.note(o.room, o.handle, { ...o.session, id });
            this.d.changed?.(o.room);
          } catch { /* it left, or sits there another way now */ }
        }
        return done.terminal;
      };

      if (agent === "pi") {
        // It writes its session as it goes: stopped first, then read, so the branch hangs where it is now.
        const piCut = (lines: readonly string[]) => pick((p) => p.kind === "handed" ? piCutBeforeHanded(lines, room.name, p.seq) : p.kind === "sent" ? piCutBeforeSent(lines, room.name, p.seq) : null);
        if (!piCut(readRecord(path))) return { handle, ok: false, error: missing };
        await stop();
        const cut = piCut(readRecord(path));
        if (!cut) return { handle, ok: false, error: missing };
        appendPiBranch(path, cut);
        return finish(cut, await goOn(session.id), path);
      }

      if (agent === "agy") {
        if (!this.d.forkAgy && !this.d.revertAgy) return { handle, ok: false, error: "当前服务不支持退回 Antigravity 会话" };
        if ((seat.terminal && !acquireLock(`terminal:${seat.terminal}`)) || !acquireLock(`session:agy:${session.id}`)) {
          return { handle, ok: false, error: "正在退回" };
        }
        let lines = readRecord(path);
        const cut = pick((p) =>
          p.kind === "handed" ? agyCutBeforeHanded(lines, room.name, p.seq) ?? agyCutBeforeRead(lines, room.name, p.seq, room.id)
          : p.kind === "read" ? agyCutBeforeRead(lines, room.name, p.seq, room.id)
          : agyCutBeforeSent(lines, room.name, p.seq));
        if (!cut) return { handle, ok: false, error: missing };
        if (cut.line === 0 || cut.prevTurnStep === null) return { handle, ok: false, error: "退回去对话就空了" };

        const resumeOpts = (id: string) => ({
          agent: "agy" as const,
          cwd: session.cwd,
          session: id,
          ...(session.profile ? { profile: session.profile } : {}),
          ...(session.model ? { model: session.model } : {}),
          ...(session.effort ? { effort: session.effort } : {}),
          ...(session.mode ? { mode: session.mode } : {}),
        });
        const hadLiveTerminal = Boolean(seat.terminal && info && info.status !== "exited");
        let made: { readonly id: string } | null = null;
        let useInPlaceRevert = !this.d.forkAgy;
        if (this.d.forkAgy) {
          try {
            made = await this.d.forkAgy({
              sessionId: session.id,
              cwd: session.cwd,
              beforeStepIndex: cut.beforeStep,
              prevTurnStepIndex: cut.prevTurnStep,
              sourceTranscriptPath: path,
            });
          } catch (err) {
            if (err instanceof AgySubagentForkUnsupportedError && this.d.revertAgy) {
              useInPlaceRevert = true;
            } else {
              throw err;
            }
          }
        }

        const cleanupFork = async () => {
          if (made && made.id !== session.id) await this.cleanupOrphanFork("agy", made.id);
        };

        // Re-verify seat and terminal ownership before stopping or mutating anything.
        if (!this.seatStillMatches(roomId, handle, seat.terminal, session.id, seat.member)) {
          await cleanupFork();
          return { handle, ok: false, error: "成员会话已变更，已取消退回" };
        }
        if (hadLiveTerminal && !this.terminalStillMatches(seat.terminal!, session.id)) {
          await cleanupFork();
          return { handle, ok: false, error: "终端会话已变更，已取消退回" };
        }
        if (useInPlaceRevert) {
          if (this.otherLiveTerminalHoldingSession(session.id, seat.terminal)) {
            return { handle, ok: false, error: "另一个终端正在使用该 Antigravity 会话，请先关闭后再退回" };
          }
          if (!lease.claim(session.id)) {
            return { handle, ok: false, error: "该 Antigravity 会话正在被恢复、切换或删除，请稍后再试" };
          }
        }

        // Persist verified session onto ALL live local seats on `seat.terminal` (including mid-fork joins) before
        // `org.stop` removes the terminal from `host` (#6909, #6926).
        try {
          if (!this.ensureSeatNoted(roomId, handle, seat.terminal, session, seat.member)) {
            await cleanupFork();
            return { handle, ok: false, error: "成员会话已变更，已取消退回" };
          }
          if (hadLiveTerminal && !this.persistAllSeatsOnTerminal(seat.terminal!, session)) {
            await cleanupFork();
            return { handle, ok: false, error: "成员会话已变更，已取消退回" };
          }
          for (const o of elsewhere) {
            if (!this.seatStillMatches(o.room, o.handle, o.terminal, session.id, o.member)) continue;
            this.ensureSeatNoted(o.room, o.handle, o.terminal, o.session, o.member);
          }
        } catch {
          await cleanupFork();
          return { handle, ok: false, error: "写入成员会话失败，已取消退回" };
        }

        const was = seat.rewound?.record;
        if (hadLiveTerminal) {
          // For in-place revert, wait until the old `agy` process actually exits and releases its lock before touching DB.
          const stopped = await org.stop(seat.terminal!, false, useInPlaceRevert);
          const afterStop = this.d.host()?.get(seat.terminal!);
          if (!stopped && (useInPlaceRevert || afterStop?.status !== "exited")) {
            await cleanupFork();
            return { handle, ok: false, error: "原终端未能停止，已取消退回" };
          }
        }
        if (!this.seatStillMatches(roomId, handle, seat.terminal, session.id, seat.member)) {
          await cleanupFork();
          return { handle, ok: false, error: "成员会话已变更，已取消退回" };
        }
        if (useInPlaceRevert && this.otherLiveTerminalHoldingSession(session.id, undefined)) {
          return { handle, ok: false, error: "另一个终端正在使用该 Antigravity 会话，请先关闭后再退回" };
        }

        if (useInPlaceRevert) {
          // Collect any local seat that joined the same stopped terminal or session while `fork`/`stop` awaited (#7705),
          // without replacing any already-tracked `(room, handle)` entry (preserving original `member` checks from #6870).
          const seenElsewhere = new Set(elsewhere.map((o) => `${o.room}:${o.handle}`));
          seenElsewhere.add(`${roomId}:${handle}`);
          for (const r of this.d.rooms.list()) {
            for (const s of r.seats) {
              if (s.kind !== "session" || s.left !== undefined || s.remote) continue;
              const k = `${r.id}:${s.handle}`;
              if (seenElsewhere.has(k)) continue;
              const matchesTerminal = Boolean(seat.terminal && s.terminal === seat.terminal);
              const matchesSession = s.session?.id === session.id && (!s.terminal || s.terminal === seat.terminal);
              if (!matchesTerminal && !matchesSession) continue;
              if (matchesTerminal && s.session && s.session.id !== session.id) continue;
              seenElsewhere.add(k);
              const tracked = { room: r.id, roomName: r.name, handle: s.handle, member: s.member, terminal: s.terminal, session: s.session ?? session };
              elsewhere.push(tracked);
              try {
                this.ensureSeatNoted(tracked.room, tracked.handle, tracked.terminal, tracked.session, tracked.member);
              } catch { /* best effort */ }
            }
          }
          try {
            // Re-read the drained transcript after `org.stop(..., true)` settles so any delivery arriving during
            // `fork`/`stop` is verified against the target step and included in redelivery (#7692).
            lines = readRecord(path);
            const drained = agyCutAtPoint(lines, cut.beforeStep, room.name);
            if (!drained || drained.prevTurnStep !== cut.prevTurnStep || drained.promptText !== cut.promptText) {
              throw new RoomError(409, "退回点已变更，已取消退回");
            }
            made = await this.d.revertAgy!({
              sessionId: session.id,
              cwd: session.cwd,
              beforeStepIndex: cut.beforeStep,
              expectedPromptText: cut.promptText,
              sourceTranscriptPath: path,
              ...(session.profile !== undefined ? { profile: session.profile } : {}),
            });
          } catch (err) {
            // Only restore the stopped terminal when DB was NOT mutated yet (pre-commit failure). If `revertAgy`
            // threw `AgyRevertPostCommitError`, the DB is already truncated, so surface the error without silently
            // reviving a mutated DB behind a failed-rewind response (#7688).
            if (
              !(err instanceof AgyRevertPostCommitError) &&
              hadLiveTerminal &&
              this.seatStillMatches(roomId, handle, seat.terminal, session.id, seat.member) &&
              !this.otherLiveTerminalHoldingSession(session.id, undefined)
            ) {
              try {
                const recovered = await org.resume(resumeOpts(session.id));
                if (!this.seatStillMatches(roomId, handle, seat.terminal, session.id, seat.member, recovered.id)) {
                  try { await org.stop(recovered.id); } catch { /* best effort */ }
                } else {
                  const recNow = this.d.host()?.get(recovered.id);
                  const recWas = (recNow ? this.d.wasOf(recNow) : null) ?? seat.was!;
                  this.d.rooms.rebind(roomId, handle, recovered.id, recWas);
                  this.d.rooms.note(roomId, handle, session);
                  for (const o of elsewhere) {
                    if (!this.seatStillMatches(o.room, o.handle, o.terminal, session.id, o.member, recovered.id)) continue;
                    try {
                      this.d.rooms.rebind(o.room, o.handle, recovered.id, recWas);
                      this.d.rooms.note(o.room, o.handle, o.session);
                      this.d.changed?.(o.room);
                    } catch { /* best effort */ }
                  }
                  this.d.changed?.(roomId);
                }
              } catch { /* best effort */ }
            }
            throw err;
          }
        }

        const targetId = made!.id;
        const inPlace = targetId === session.id;
        this.d.noteProfile(targetId, session.profile ?? null, "agy");

        // For in-place revert, the DB and transcripts are ALREADY truncated before `org.resume` runs. Sync every
        // still-matching sibling seat independently FIRST (even if the primary seat left or was replaced during
        // `revertAgy`, #7712), then sync the primary seat if it still matches, BEFORE `org.resume` (#7705).
        let allRebound = true;
        let inPlaceDone: (Rewound & { readonly cut: Cut; readonly missed: readonly number[] }) | null = null;
        if (inPlace) {
          for (const o of elsewhere) {
            if (!this.seatStillMatches(o.room, o.handle, o.terminal, session.id, o.member)) continue;
            try {
              const siblingHanded = agyCutAtPoint(lines, cut.beforeStep, o.roomName)?.handed ?? [];
              if (siblingHanded.length) {
                this.d.rooms.redeliver(o.room, o.handle, siblingHanded, []);
                this.d.changed?.(o.room);
              }
            } catch {
              allRebound = false;
            }
          }
          if (!this.seatStillMatches(roomId, handle, seat.terminal, session.id, seat.member)) {
            return { handle, ok: false, error: "对话已退回，但成员会话已变更，已保留当前席位" };
          }
          const drainedHanded = agyCutAtPoint(lines, cut.beforeStep, room.name)!.handed;
          inPlaceDone = finish({ ...cut, handed: drainedHanded }, "", path, cut.line);
          if (this.otherLiveTerminalHoldingSession(session.id, undefined)) {
            return { handle, ok: false, error: "对话已退回，但另一个终端正在使用该 Antigravity 会话，请先关闭后再恢复" };
          }
        }

        let started: { readonly id: string };
        try {
          started = await org.resume(resumeOpts(targetId));
        } catch (err) {
          if (inPlace) {
            return { handle, ok: false, error: `对话已退回，但重开终端失败：${err instanceof Error ? err.message : String(err)}` };
          }
          throw err;
        }
        // Re-verify primary seat after async resume so a concurrent `fresh` or `unseat`+`seat` replacement cannot be overwritten.
        if (!this.seatStillMatches(roomId, handle, seat.terminal, session.id, seat.member, inPlace ? started.id : undefined)) {
          try { await org.stop(started.id); } catch { /* best effort */ }
          await cleanupFork();
          return { handle, ok: false, error: inPlace ? "对话已退回，但成员会话已变更，已保留当前席位" : "成员会话已变更，已取消退回" };
        }
        const now = this.d.host()?.get(started.id);
        const resumedWas = (now ? this.d.wasOf(now) : null) ?? seat.was!;
        this.d.rooms.rebind(roomId, handle, started.id, resumedWas);
        this.d.rooms.note(roomId, handle, { ...session, id: targetId });
        for (const o of elsewhere) {
          if (!this.seatStillMatches(o.room, o.handle, o.terminal, session.id, o.member, inPlace ? started.id : undefined)) continue;
          try {
            this.d.rooms.rebind(o.room, o.handle, started.id, resumedWas);
            this.d.rooms.note(o.room, o.handle, { ...o.session, id: targetId });
            if (!inPlace) {
              const siblingHanded = agyCutAtPoint(lines, cut.beforeStep, o.roomName)?.handed ?? [];
              if (siblingHanded.length) this.d.rooms.redeliver(o.room, o.handle, siblingHanded, []);
            }
            this.d.changed?.(o.room);
          } catch {
            allRebound = false;
          }
        }
        const done = inPlace ? { ...inPlaceDone!, terminal: started.id } : finish(cut, started.id, path, cut.line);
        if (was) this.dropKept(was);
        const canDropSource = !inPlace && allRebound && !this.sourceStillReferenced(session.id, seat.terminal);
        if (canDropSource) {
          if (this.d.keep) this.dropping = this.dropRecord("agy", session.id, targetId, seat.terminal);
          else this.d.reidentified?.("agy", session.id, targetId);
        }
        if (!allRebound) return { ...done, ok: false, error: inPlace ? "部分跨群席位同步失败" : "部分跨群席位同步失败，已保留原会话记录" };
        return done;
      }

      const lines = readRecord(path);
      const cut = how.kind === "recall"
        ? pick((p) => agent === "codex"
          ? (p.kind === "handed" ? codexCutBeforeHanded(lines, room.name, p.seq) : p.kind === "sent" ? codexCutBeforeSent(lines, room.name, p.seq) : null)
          // Handed, or read by itself before it came (a message it was named in it may read first).
          : p.kind === "handed" ? cutBeforeHanded(lines, room.name, p.seq) ?? cutBeforeRead(lines, room.name, p.seq, room.id)
          : p.kind === "read" ? cutBeforeRead(lines, room.name, p.seq, room.id)
          : cutBeforeSent(lines, room.name, p.seq))
        : (() => { const r = how.kind === "refused" && how.fellBack ? { line: lines.length } : refusedLast(lines); return r ? cutBeforeRefused(lines, room.name, r.line, room.id) : null; })();
      if (!cut) return { handle, ok: false, error: missing };
      if (cut.line === 0) return { handle, ok: false, error: "退回去对话就空了" };
      const made = agent === "codex" ? writeCodexCut(path, lines, cut.line) : writeCut(path, lines, cut.line);
      if (agent === "claude-code") this.d.noteProfile(made.id, session.profile ?? null);
      else this.d.noteProfile(made.id, session.profile ?? null, agent);
      // What Rewind Files… reads of the old record is kept first: it is deleted once the new one goes on (user #921).
      const kept = agent === "claude-code" ? this.keepFiles(roomId, made.id, lines, cut.line) : null;
      const was = seat.rewound?.record;
      await stop();
      const done = finish(cut, await goOn(made.id), kept ?? path, kept ? 0 : cut.line);
      if (was && was !== kept) this.dropKept(was);
      if (this.d.keep) this.dropping = this.dropRecord(agent, session.id, made.id);
      return done;
    } catch (err) {
      return { handle, ok: false, error: err instanceof Error ? err.message : String(err) };
    } finally {
      lease.release();
      for (const lock of heldLocks) BUSY.delete(lock);
    }
  }

  /** Whether messages of the room are being recalled, or a member of it is being taken back, now. */
  busy(roomId: string): boolean { return RECALLING.has(roomId) || [...BUSY].some((k) => k.startsWith(`${roomId}:`)); }

  /** 撤回 (user #288): the message is deleted, its sender goes back to before it sent it, each member it reached to
   *  before it was handed it. One that can not be taken back (another agent, it read it only with room_read) is told
   *  in a line to leave it aside. */
  recall(roomId: string, seq: number): Promise<Recalled> { return this.recallAll(roomId, [seq]); }

  /** Several at once (user #4561). All are deleted before anyone goes back, so that none of them is given again to a
   *  member taken back; then each member goes back once, to before the first of them it came by, one after another; one
   *  that can not is told, and the others go on. */
  async recallAll(roomId: string, seqs: readonly number[]): Promise<Recalled> {
    if (this.busy(roomId)) throw new RoomError(409, "正在退回，等它完成再试");
    RECALLING.add(roomId);
    try {
      const wanted = [...new Set(seqs)].sort((a, b) => a - b);
      const messages = this.d.rooms.messagesAt(roomId, wanted);
      // Who read each without being named in it (room_read; user #390): taken back too, to before it read it.
      const { reads } = this.d.rooms.get(roomId);
      const done = this.d.rooms.deleteMessages(roomId, wanted);
      this.d.changed?.(roomId);
      const room = this.d.rooms.get(roomId);
      const isSession = (h: string) => room.seats.some((s) => s.handle === h && s.kind === "session" && s.left === undefined);
      const points = new Map<string, Point[]>();
      const add = (h: string, p: Point) => { if (isSession(h)) points.set(h, [...(points.get(h) ?? []), p]); };
      // One deleted before is not recalled again: whom it was for is still on it, what they made of it is long said.
      const fresh = messages.filter((m) => !m.deleted);
      for (const m of fresh) if (m.from !== YOU) add(m.from, { kind: "sent", seq: m.seq });
      for (const m of fresh) for (const h of done.each[m.seq]?.reached ?? []) if (h !== m.from) add(h, { kind: "handed", seq: m.seq });
      for (const m of fresh) for (const h of reads[String(m.seq)] ?? []) if (h !== m.from && !done.each[m.seq]?.reached.includes(h)) add(h, { kind: "read", seq: m.seq });
      const rewound: Rewound[] = [];
      const tell = new Set<string>(), about = new Set<number>();
      for (const [h, of] of points) {
        const r = await this.rewind(roomId, h, { kind: "recall", points: of }, "recall", wanted);
        rewound.push(strip(r));
        // What it did not come by in a place it went back to before; its own words it need not be told of.
        const left = of.filter((p) => p.kind !== "sent" && (!r.ok || r.missed?.includes(p.seq)));
        if (left.length) { tell.add(h); for (const p of left) about.add(p.seq); }
      }
      let told: number | undefined;
      if (tell.size) told = this.d.rooms.post(roomId, { from: YOU, text: recalledLine([...about]), to: [...tell], expects: "none" }).seq;
      this.d.changed?.(roomId);
      return { reached: done.reached, withdrawn: done.withdrawn, rewound, ...(told === undefined ? {} : { told }) };
    } finally { RECALLING.delete(roomId); }
  }

  /** A turn of `terminal`'s ended: if Claude's safeguard refused its last reply, and that reply answered a room's
   *  message, it goes back to before that message (once per refusal). True when it was refused (nothing is to be
   *  handed it now). */
  refused(terminal: string, ok = false): boolean {
    if (this.falling.has(terminal)) return true;
    const path = this.d.host()?.recordFileOf(terminal);
    if (!path || !existsSync(path)) return false;
    let tail: string[];
    try { tail = tailLines(path, 256 * 1024).map((l) => JSON.stringify(l)); } catch { return false; }
    const r = refusedLast(tail);
    // `ok`: the turn ended well (its Stop, not an error's). Back from a fallback, one that ended so on the model chosen
    // lets a fallback take it back again (review #2298: not one that failed, say overloaded).
    if (!r && ok && this.cameBack.has(terminal) && !this.d.host()?.get(terminal)?.modelBeforeFallback) this.cameBack.delete(terminal);
    if (!r || this.refusals.has(r.uuid)) return false;
    this.refusals.add(r.uuid);
    if (!this.d.rooms.roomsOf(terminal).length) return false;
    void (async () => {
      const to = this.answering(terminal, false);
      if (!to) return;
      const done = await this.rewind(to.room, to.handle, { kind: "refused" }, "safeguard");
      // Nothing is said in the room (user #405: 这个东西可以去掉): the mark on its face tells the user.
      if (done.ok) this.d.changed?.(to.room);
    })();
    return true;
  }

  /** Which room's message `terminal`'s turn answers, up to its refused reply (`fellBack`: up to now), among the rooms
   *  it sits in (review #2296): the one whose message was handed it last; else the one it read itself last (taken back
   *  to before its first read of it there; review #2307); null when none is — then it stays as it is. */
  private answering(terminal: string, fellBack: boolean): { readonly room: string; readonly handle: string } | null {
    const path = this.d.host()?.recordFileOf(terminal);
    if (!path || !existsSync(path)) return null;
    let lines: string[];
    try { lines = readRecord(path); } catch { return null; }
    const at = fellBack ? lines.length : refusedLast(lines)?.line;
    if (at === undefined) return null;
    let best: { room: string; handle: string; line: number; read: boolean } | null = null;
    for (const { room, seat } of this.d.rooms.roomsOf(terminal)) {
      const cut = cutBeforeRefused(lines, room.name, at, room.id);
      if (!cut) continue;
      const read = cut.read === true;
      const line = read ? cut.lastRead ?? cut.line : cut.line;
      if (!best || (best.read && !read) || (best.read === read && line > best.line)) best = { room: room.id, handle: seat.handle, line, read };
    }
    return best;
  }

  /** Claude Code switched `terminal`'s model on its own, its safeguard having flagged a request, and runs it again on
   *  the other model now (user #2286: the user chose not to wait for the safeguard to stop it): if that turn answers a
   *  room's message, it is stopped and goes back to before that message as for a refusal, on with the model it was on
   *  before (user #2273). Nothing is handed it meanwhile (`refused`). */
  fellBack(terminal: string): void {
    if (!this.d.rooms.roomsOf(terminal).length || this.falling.has(terminal) || this.cameBack.has(terminal)) return;
    this.falling.add(terminal);
    void (async () => {
      try {
        const to = this.answering(terminal, true);
        if (!to) return;
        const done = await this.rewind(to.room, to.handle, { kind: "refused", fellBack: true }, "safeguard");
        if (done.ok) this.cameBack.add(done.terminal);
      } finally { this.falling.delete(terminal); }
    })();
  }

  /** The record a terminal's agent writes its session to, and that session. */
  private terminalRecord(info: TerminalInfo): { readonly path: string; readonly session: SeatSession } {
    const session = this.d.sessionOf(info);
    if (!session) throw new RoomError(409, "它的会话还没开始，没有可以退回的地方。");
    const path = this.d.host()?.recordFileOf(info.id) ?? this.d.locate(info.harness, session.id);
    if (!path || !existsSync(path)) throw new RoomError(409, "找不到它的对话记录。");
    return { path, session };
  }

  /** Where terminal `terminal`'s conversation can be taken back to (user #395): before each thing it was given — what
   *  the user typed, each room's message — oldest first. */
  async pointsOf(terminal: string): Promise<{ readonly agent: string; readonly points: readonly RewindPoint[]; readonly files: boolean }> {
    const info = this.d.host()?.get(terminal);
    if (!info) throw new RoomError(404, "没有这个终端");
    const agent = info.harness;
    if (agent === "opencode") {
      let got: readonly Record<string, unknown>[] = [];
      const r = await this.d.host()?.revertTo(terminal, (ms) => { got = ms; return -1; });
      if (r === undefined) throw new RoomError(409, "OpenCode 要在它运行时才能退回。");
      return { agent, points: opencodePoints(got), files: false };
    }
    if (agent !== "claude-code" && agent !== "codex" && agent !== "pi" && agent !== "agy") throw new RoomError(409, `${agent || "这个 agent"} 还不能退回。`);
    const rec = this.terminalRecord(info);
    const lines = readRecord(rec.path);
    const points = agent === "codex"
      ? codexPoints(lines)
      : agent === "pi"
        ? piPoints(lines)
        : agent === "agy"
          ? agyPoints(lines).map((p) => ({ ...p, id: `${rec.session.id}:${p.id}` }))
          : claudePoints(lines);
    return { agent, points, files: agent === "claude-code" };
  }

  /** Terminal `terminal` taken back to before point `point` (user #395, #397): its conversation goes on from there —
   *  Claude Code's and Codex's as a new session in a new terminal, pi's as a branch of its own in a new terminal,
   *  OpenCode's reverted in place. Every room it sits in sees nothing change: the same seat, name and avatar, in the
   *  new terminal; what a room handed it in the stretch taken back is on its way to it again, but for the message it
   *  went back to before. `files`: Claude Code's own edits since are put back too (one changed since by another is
   *  left). */
  async rewindTerminal(terminal: string, point: string, files = false): Promise<{ readonly terminal: string; readonly restored: readonly string[] }> {
    const key = `terminal:${terminal}`;
    if (BUSY.has(key)) throw new RoomError(409, "正在退回");
    const heldLocks = [key];
    const lease = this.agyLease();
    BUSY.add(key);
    const acquireLock = (lock: string): boolean => {
      if (BUSY.has(lock)) return false;
      BUSY.add(lock);
      heldLocks.push(lock);
      return true;
    };
    try {
      const info = this.d.host()?.get(terminal);
      if (!info) throw new RoomError(404, "没有这个终端");
      const agent = info.harness;
      if (agent === "agy") {
        const curSess = this.d.sessionOf(info);
        if (curSess && !acquireLock(`session:agy:${curSess.id}`)) throw new RoomError(409, "正在退回");
      }
      const at = (await this.pointsOf(terminal)).points.find((p) => p.id === point);
      if (!at) throw new RoomError(404, "这个回退点已经不在了，重新打开 Rewind 看看。");
      const sits = this.d.rooms.roomsOf(terminal);
      const settle = (handedOf: (room: string) => readonly number[]) => {
        for (const { room, seat } of sits) {
          const left = at.kind === "room" && at.room === room.name ? at.seqs ?? [] : [];
          this.d.rooms.redeliver(room.id, seat.handle, handedOf(room.name).filter((n) => !left.includes(n)), left);
          this.d.changed?.(room.id);
        }
      };

      if (agent === "opencode") {
        const done = await this.d.host()?.revertTo(terminal, (ms) => ms.findIndex((m) => String(m.id ?? "") === point));
        if (!done) throw new RoomError(409, "OpenCode 没有退回（它的终端可能刚结束）。");
        const texts = done.removed.filter((m) => m.type === "user").map((m) => (typeof m.text === "string" ? m.text : ""));
        settle((room) => seqsOf(texts, room));
        return { terminal, restored: [] };
      }

      if (!this.d.callLocal) throw new RoomError(503, "这个服务不能重开会话");
      const { path, session } = this.terminalRecord(info);
      const org = roomOrg(lease.wrap(this.d.callLocal));
      const goOn = async (id: string, stopped = false): Promise<string> => {
        if (!stopped && info.status !== "exited") await org.stop(terminal);
        const started = await org.resume({ agent, cwd: session.cwd, session: id, ...(session.profile ? { profile: session.profile } : {}), ...(session.model ? { model: session.model } : {}), ...(session.effort ? { effort: session.effort } : {}), ...(session.mode ? { mode: session.mode } : {}) });
        const now = this.d.host()?.get(started.id);
        for (const { room, seat } of sits) {
          try {
            this.d.rooms.rebind(room.id, seat.handle, started.id, now ? this.d.wasOf(now) : seat.was!);
            this.d.rooms.note(room.id, seat.handle, { ...(seat.session ?? session), id });
          } catch { /* it left meanwhile */ }
        }
        return started.id;
      };

      if (agent === "pi") {
        // It writes its session as it goes: stopped first, then read, so the branch hangs where it is now.
        if (info.status !== "exited") await org.stop(terminal);
        const lines = readRecord(path);
        const cut = piCutAtPoint(lines, point, "");
        if (!cut) throw new RoomError(404, "这个回退点已经不在它的分支上了。");
        appendPiBranch(path, cut);
        const next = await goOn(session.id, true);
        settle((room) => piCutAtPoint(lines, point, room)?.handed ?? []);
        return { terminal: next, restored: [] };
      }

      if (agent === "agy") {
        if (!this.d.forkAgy && !this.d.revertAgy) throw new RoomError(503, "当前服务不支持退回 Antigravity 会话");
        const sessLock = `session:agy:${session.id}`;
        if (!heldLocks.includes(sessLock) && !acquireLock(sessLock)) throw new RoomError(409, "正在退回");
        const sep = point.lastIndexOf(":");
        if (sep <= 0 || point.slice(0, sep) !== session.id) throw new RoomError(404, "这个回退点已经不在了。");
        const step = Number(point.slice(sep + 1));
        let lines = readRecord(path);
        const cut = Number.isInteger(step) && step > 0 ? agyCutAtPoint(lines, step, "") : null;
        if (!cut || cut.prevTurnStep === null) throw new RoomError(404, "这个回退点已经不在了。");

        const resumeOpts = (id: string) => ({
          agent,
          cwd: session.cwd,
          session: id,
          ...(session.profile ? { profile: session.profile } : {}),
          ...(session.model ? { model: session.model } : {}),
          ...(session.effort ? { effort: session.effort } : {}),
          ...(session.mode ? { mode: session.mode } : {}),
        });
        const hadLiveTerminal = info.status !== "exited";
        let made: { readonly id: string } | null = null;
        let useInPlaceRevert = !this.d.forkAgy;
        if (this.d.forkAgy) {
          try {
            made = await this.d.forkAgy({
              sessionId: session.id,
              cwd: session.cwd,
              beforeStepIndex: cut.beforeStep,
              prevTurnStepIndex: cut.prevTurnStep,
              sourceTranscriptPath: path,
            });
          } catch (err) {
            if (err instanceof AgySubagentForkUnsupportedError && this.d.revertAgy) {
              useInPlaceRevert = true;
            } else {
              throw err instanceof RoomError ? err : new RoomError(409, err instanceof Error ? err.message : String(err));
            }
          }
        }

        const cleanupFork = async () => {
          if (made && made.id !== session.id) await this.cleanupOrphanFork("agy", made.id);
        };

        // Re-verify terminal still owns the target session before stopping or rebinding anything.
        if (!this.terminalStillMatches(terminal, session.id)) {
          await cleanupFork();
          throw new RoomError(409, "终端会话已变更，已取消退回");
        }
        if (useInPlaceRevert) {
          if (this.otherLiveTerminalHoldingSession(session.id, terminal)) {
            throw new RoomError(409, "另一个终端正在使用该 Antigravity 会话，请先关闭后再退回");
          }
          if (!lease.claim(session.id)) {
            throw new RoomError(409, "该 Antigravity 会话正在被恢复、切换或删除，请稍后再试");
          }
        }
        // Persist verified session onto ALL live local seats on `terminal` (including mid-fork joins) before
        // `org.stop` removes `terminal` from `host` (#6909, #6926).
        try {
          if (!this.persistAllSeatsOnTerminal(terminal, session)) {
            throw new RoomError(409, "成员会话已变更，已取消退回");
          }
        } catch (err) {
          await cleanupFork();
          throw err instanceof RoomError ? err : new RoomError(409, "写入成员会话失败，已取消退回");
        }

        if (hadLiveTerminal) {
          // For in-place revert, wait until the old `agy` process actually exits and releases its lock before touching DB.
          const stopped = await org.stop(terminal, false, useInPlaceRevert);
          const afterStop = this.d.host()?.get(terminal);
          if (!stopped && (useInPlaceRevert || afterStop?.status !== "exited")) {
            await cleanupFork();
            throw new RoomError(409, "原终端未能停止，已取消退回");
          }
        }
        if (useInPlaceRevert) {
          if (this.otherLiveTerminalHoldingSession(session.id, undefined)) {
            throw new RoomError(409, "另一个终端正在使用该 Antigravity 会话，请先关闭后再退回");
          }
          if (sits.length > 0 && !sits.some(({ room, seat }) => this.seatStillMatches(room.id, seat.handle, terminal, session.id, seat.member))) {
            throw new RoomError(409, "成员会话已变更，已取消退回");
          }
        }

        if (useInPlaceRevert) {
          // Collect any local seat that joined the same stopped terminal or session while `fork`/`stop` awaited (#7705),
          // without replacing any already-tracked `(room, handle)` entry (preserving original `member` checks from #6870).
          const seenSits = new Set(sits.map(({ room, seat }) => `${room.id}:${seat.handle}`));
          for (const r of this.d.rooms.list()) {
            for (const s of r.seats) {
              if (s.kind !== "session" || s.left !== undefined || s.remote) continue;
              const k = `${r.id}:${s.handle}`;
              if (seenSits.has(k)) continue;
              const matchesTerminal = s.terminal === terminal;
              const matchesSession = s.session?.id === session.id && (!s.terminal || s.terminal === terminal);
              if (!matchesTerminal && !matchesSession) continue;
              if (matchesTerminal && s.session && s.session.id !== session.id) continue;
              seenSits.add(k);
              sits.push({ room: r, seat: s });
              try {
                this.ensureSeatNoted(r.id, s.handle, s.terminal, s.session ?? session, s.member);
              } catch { /* best effort */ }
            }
          }
          try {
            // Re-read the drained transcript after `org.stop(..., true)` settles so any delivery arriving during
            // `fork`/`stop` is verified against the target step and included in redelivery (#7692).
            lines = readRecord(path);
            const drained = agyCutAtPoint(lines, cut.beforeStep, "");
            if (!drained || drained.prevTurnStep !== cut.prevTurnStep || drained.promptText !== cut.promptText) {
              throw new RoomError(409, "退回点已变更，已取消退回");
            }
            made = await this.d.revertAgy!({
              sessionId: session.id,
              cwd: session.cwd,
              beforeStepIndex: cut.beforeStep,
              expectedPromptText: cut.promptText,
              sourceTranscriptPath: path,
              ...(session.profile !== undefined ? { profile: session.profile } : {}),
            });
          } catch (err) {
            const shouldRestore =
              !(err instanceof AgyRevertPostCommitError) &&
              hadLiveTerminal &&
              !this.otherLiveTerminalHoldingSession(session.id, undefined) &&
              (sits.length === 0 || sits.some(({ room, seat }) => this.seatStillMatches(room.id, seat.handle, terminal, session.id, seat.member)));
            if (shouldRestore) {
              try {
                const recovered = await org.resume(resumeOpts(session.id));
                const recNow = this.d.host()?.get(recovered.id);
                let anyRebound = sits.length === 0;
                for (const { room, seat } of sits) {
                  if (!this.seatStillMatches(room.id, seat.handle, terminal, session.id, seat.member, recovered.id)) continue;
                  try {
                    this.d.rooms.rebind(room.id, seat.handle, recovered.id, recNow ? this.d.wasOf(recNow) : seat.was!);
                    this.d.rooms.note(room.id, seat.handle, { ...(seat.session ?? session), id: session.id });
                    this.d.changed?.(room.id);
                    anyRebound = true;
                  } catch { /* best effort */ }
                }
                if (!anyRebound) try { await org.stop(recovered.id); } catch { /* best effort */ }
              } catch { /* best effort */ }
            }
            throw err instanceof RoomError ? err : new RoomError(409, err instanceof Error ? err.message : String(err));
          }
        }

        const targetId = made!.id;
        const inPlace = targetId === session.id;
        this.d.noteProfile(targetId, session.profile ?? null, "agy");

        let allRebound = true;
        if (inPlace) {
          // Sync redelivery receipts for every still-matching seat BEFORE checking seat/holder exits or calling
          // `org.resume`, so a post-commit leave, conflicting holder, or resume 503 never drops redelivery (#7705, #7712).
          for (const { room, seat } of sits) {
            if (!this.seatStillMatches(room.id, seat.handle, terminal, session.id, seat.member)) continue;
            try {
              const left = at.kind === "room" && at.room === room.name ? at.seqs ?? [] : [];
              const handed = agyCutAtPoint(lines, step, room.name)?.handed ?? [];
              this.d.rooms.redeliver(room.id, seat.handle, handed.filter((n) => !left.includes(n)), left);
              this.d.changed?.(room.id);
            } catch {
              allRebound = false;
            }
          }
          if (sits.length > 0 && !sits.some(({ room, seat }) => this.seatStillMatches(room.id, seat.handle, terminal, session.id, seat.member))) {
            throw new RoomError(409, "对话已退回，但成员会话已变更，已保留当前席位");
          }
          if (this.otherLiveTerminalHoldingSession(session.id, undefined)) {
            throw new RoomError(409, "对话已退回，但另一个终端正在使用该 Antigravity 会话，请先关闭后再恢复");
          }
        }

        let started: { readonly id: string };
        try {
          started = await org.resume(resumeOpts(targetId));
        } catch (err) {
          if (inPlace) {
            throw new RoomError(503, `对话已退回，但重开终端失败：${err instanceof Error ? err.message : String(err)}`);
          }
          throw err;
        }
        const now = this.d.host()?.get(started.id);
        for (const { room, seat } of sits) {
          if (!this.seatStillMatches(room.id, seat.handle, terminal, session.id, seat.member, inPlace ? started.id : undefined)) continue;
          try {
            this.d.rooms.rebind(room.id, seat.handle, started.id, now ? this.d.wasOf(now) : seat.was!);
            this.d.rooms.note(room.id, seat.handle, { ...(seat.session ?? session), id: targetId });
            if (!inPlace) {
              const left = at.kind === "room" && at.room === room.name ? at.seqs ?? [] : [];
              const handed = agyCutAtPoint(lines, step, room.name)?.handed ?? [];
              this.d.rooms.redeliver(room.id, seat.handle, handed.filter((n) => !left.includes(n)), left);
            }
            this.d.changed?.(room.id);
          } catch {
            allRebound = false;
          }
        }
        const canDropSource = !inPlace && allRebound && !this.sourceStillReferenced(session.id, terminal);
        if (canDropSource) {
          if (this.d.keep) this.dropping = this.dropRecord("agy", session.id, targetId, terminal);
          else this.d.reidentified?.("agy", session.id, targetId);
        }
        if (!allRebound) throw new RoomError(409, inPlace ? "部分群席位同步失败" : "部分群席位同步失败，已保留原会话记录");
        return { terminal: started.id, restored: [] };
      }

      const line = Number(point);
      const lines = readRecord(path);
      if (!Number.isInteger(line) || line <= 0 || line >= lines.length) throw new RoomError(404, "这个回退点已经不在了。");
      const restored = files && agent === "claude-code" ? putFilesBack(lines, line, false) : [];
      const made = agent === "codex" ? writeCodexCut(path, lines, line) : writeCut(path, lines, line);
      if (agent === "claude-code") this.d.noteProfile(made.id, session.profile ?? null);
      else this.d.noteProfile(made.id, session.profile ?? null, agent);
      const next = await goOn(made.id);
      settle((room) => (agent === "codex" ? codexCutAtPoint(lines, line, room) : cutAtPoint(lines, line, room)).handed);
      if (this.d.keep) this.dropping = this.dropRecord(agent, session.id, made.id);
      else this.d.reidentified?.(agent, session.id, made.id);
      return { terminal: next, restored };
    } finally {
      lease.release();
      for (const lock of heldLocks) BUSY.delete(lock);
    }
  }

  /** What putting a seat's files back to before its last rewind would do. */
  filesOf(roomId: string, handle: string): FileBack[] {
    this.claudeOnly(roomId, handle);
    const r = this.rewoundOf(roomId, handle);
    return filesBack(readRecord(r.record), r.line);
  }

  /** Puts them back; `force`: also those changed since. */
  putBack(roomId: string, handle: string, force: boolean): string[] {
    this.claudeOnly(roomId, handle);
    const r = this.rewoundOf(roomId, handle);
    return putFilesBack(readRecord(r.record), r.line, force);
  }

  /** Files are put back from Claude Code's record only: it keeps each file as it was before an edit. */
  private claudeOnly(roomId: string, handle: string): void {
    const r = this.d.rooms.get(roomId).seats.find((s) => s.handle === handle)?.rewound;
    if (r?.agent && r.agent !== "claude-code") throw new RoomError(409, "只有 Claude Code 能退代码：别的 agent 的记录里没有改之前的文件内容。");
  }

  /** The last deletion of a record taken back from (tests wait for it). */
  dropping: Promise<boolean> = Promise.resolve(true);

  /** The lines of `lines` after `cut` that say what its edits did to files: all Rewind Files… reads. Null when there is
   *  nowhere to keep them. */
  private keepFiles(roomId: string, id: string, lines: readonly string[], cut: number): string | null {
    if (!this.d.keep) return null;
    const dir = join(this.d.keep, roomId);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    const path = join(dir, `${id}.jsonl`);
    writeLines(path, lines.slice(cut).filter((l) => l.includes("\"filePath\"")), { mode: 0o600 });
    return path;
  }

  /** A file kept for an earlier rewind, replaced by a later one's. */
  private dropKept(path: string): void {
    if (this.d.keep && dirname(dirname(path)) === this.d.keep) rmSync(path, { force: true });
  }

  /** Deletes a record taken back from as the user deleting it would (api/sessions.ts: not while a terminal or another
   *  program holds it, and audited), asking again while the terminal it ran in is still closing. */
  private async dropRecord(agent: string, id: string, to: string, oldTerminal?: string): Promise<boolean> {
    if (agent === "agy" && this.sourceStillReferenced(id, oldTerminal)) return false;
    this.d.reidentified?.(agent, id, to);
    for (let i = 0; i < 20; i++) {
      if (agent === "agy" && this.sourceStillReferenced(id, oldTerminal)) return false;
      const r = await this.d.callLocal!("DELETE", `/sessions/${agent}/${encodeURIComponent(id)}`, agent === "agy" ? { auto: true } : undefined);
      if (r.status === 200 || r.status === 404) return true;
      if (r.status !== 409) return false;
      await sleep(this.d.retryMs ?? 3000);
    }
    return false;
  }

  /** The records members were taken back from before they were deleted (user #921), found by what a cut does
   *  (rooms/rewind.ts cutFrom) beside each member's current session: never one a member or a terminal is on. `dry`:
   *  only found. What Rewind Files… needs of one is kept first. */
  async leftovers(dry = false): Promise<{ readonly found: readonly { readonly agent: string; readonly id: string }[]; readonly deleted: number }> {
    const rooms = this.d.rooms.list();
    const held = new Set<string>();
    for (const room of rooms) for (const seat of this.d.rooms.get(room.id).seats) if (seat.session) held.add(seat.session.id);
    for (const t of this.d.host()?.list() ?? []) if (t.agentSessionId) held.add(t.agentSessionId);
    const found = new Map<string, { agent: string; id: string; path: string; to: string }>();
    for (const r of rooms) {
      const room = this.d.rooms.get(r.id);
      for (const seat of room.seats) {
        const agent = seat.was?.agent;
        if (seat.kind !== "session" || !seat.session || (agent !== "claude-code" && agent !== "codex")) continue;
        const now = this.d.locate(agent, seat.session.id);
        if (!now || !existsSync(now)) continue;
        const start = firstKey(now, agent, seat.session.id);
        // One taken back from was last written when its terminal closed, as the one going on was made (a while for
        // its last line): a copy made since is not one.
        const made = bornAt(now);
        let lines: string[] | null = null;
        for (const other of this.d.siblings?.(agent, seat.session.id) ?? []) {
          if (held.has(other.id) || found.has(`${agent}:${other.id}`) || !start || firstKey(other.path, agent, other.id) !== start) continue;
          if (made === null || mtimeOf(other.path) > made + WRITTEN_AFTER_MS) continue;
          lines ??= readRecord(now);
          if (cutFrom(readRecord(other.path), lines, agent, other.id, seat.session.id, rooms.map((x) => x.name))) found.set(`${agent}:${other.id}`, { agent, id: other.id, path: other.path, to: seat.session.id });
        }
      }
    }
    if (dry) return { found: [...found.values()].map(({ agent, id }) => ({ agent, id })), deleted: 0 };
    // A seat's Rewind Files… still reading one of them: what it needs is kept first.
    for (const r of rooms) {
      for (const seat of this.d.rooms.get(r.id).seats) {
        const at = seat.rewound;
        if (!at || !this.d.keep || dirname(dirname(at.record)) === this.d.keep || ![...found.values()].some((f) => f.path === at.record) || !existsSync(at.record)) continue;
        const kept = this.keepFiles(r.id, `${seat.session?.id ?? "seat"}-${createHash("sha256").update(seat.handle).digest("hex").slice(0, 8)}`, readRecord(at.record), at.line);
        if (kept) this.d.rooms.keepRewound(r.id, seat.handle, kept, 0);
      }
    }
    let deleted = 0;
    for (const f of found.values()) if (await this.dropRecord(f.agent, f.id, f.to)) deleted++;
    return { found: [...found.values()].map(({ agent, id }) => ({ agent, id })), deleted };
  }

  private rewoundOf(roomId: string, handle: string): NonNullable<Seat["rewound"]> {
    const seat = this.d.rooms.get(roomId).seats.find((s) => s.handle === handle);
    if (!seat?.rewound) throw new RoomError(404, `@${handle} 没有退回过`);
    if (!existsSync(seat.rewound.record)) throw new RoomError(409, "它原来的对话记录已经不在了");
    return seat.rewound;
  }
}

const strip = (r: Rewound & { readonly cut?: Cut; readonly missed?: readonly number[] }): Rewound => { const { cut: _c, missed: _m, ...rest } = r as Rewound & { cut?: Cut; missed?: readonly number[] }; return rest as Rewound; };

/** How long after the record going on was made the one taken back from may still have been written (its terminal
 *  closing writes a last line). */
const WRITTEN_AFTER_MS = 2 * 60_000;

/** When a file was made (its last change where the disk does not say). */
function bornAt(path: string): number | null {
  try { const st = statSync(path); return st.birthtimeMs > 0 ? st.birthtimeMs : st.mtimeMs; } catch { return null; }
}

function mtimeOf(path: string): number {
  try { return statSync(path).mtimeMs; } catch { return Infinity; }
}

/** What a record begins with, so two can be told apart without reading them whole: Claude Code's first line's id,
 *  Codex's first line with its own id taken out. */
function firstKey(path: string, agent: string, id: string): string | null {
  let head: unknown[];
  try { head = headLines(path, 1024 * 1024); } catch { return null; }
  for (const e of head) {
    const o = e as Record<string, unknown> | null;
    if (!o || typeof o !== "object") continue;
    if (agent === "codex") return JSON.stringify(o).split(id).join("");
    if (typeof o.uuid === "string" && o.type !== "last-prompt") return o.uuid;
  }
  return null;
}

/** Claude Code's records beside one (its folder), Codex's in the same folder as it (`sessions` lists them). */
export function recordSiblings(path: string | null): { readonly id: string; readonly path: string }[] {
  if (!path) return [];
  try { return readdirSync(dirname(path)).filter((n) => n.endsWith(".jsonl")).map((n) => ({ id: n.slice(0, -".jsonl".length), path: join(dirname(path), n) })); } catch { return []; }
}

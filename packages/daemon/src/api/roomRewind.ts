/** A member taken back to before a room's message (rooms/rewind.ts; user #288, #290, #293): its record is cut as a new
 *  session, its terminal is closed and the new session goes on in another, where its seat sits — name, face, switches
 *  and all. What it was handed in the stretch taken back is on its way to it again; what it said there is marked
 *  「已退回」. Only Claude Code's (its record is known); only its conversation — its files go back only when the user
 *  asks (`filesOf`, `putBack`).
 *
 *  - recalling a message (撤回): its sender goes back to before it sent it, each member that had it to before it was
 *    handed it;
 *  - Claude's safeguard refused a member's reply to a room's message: it goes back to before that message, which is
 *    not given to it again, and its face carries a mark until the user has seen it. */

import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, rmSync, statSync } from "node:fs";
import { dirname, join } from "node:path";
import type { Ask } from "./roomOrg.js";
import { roomOrg } from "./roomOrg.js";
import { resumeSeat } from "../rooms/kit.js";
import { appendPiBranch, claudePoints, codexCutAtPoint, codexPoints, cutAtPoint, opencodePoints, piCutAtPoint, piPoints, codexCutBeforeHanded, cutFrom, codexCutBeforeSent, cutBeforeHanded, cutBeforeRead, cutBeforeRefused, cutBeforeSent, envelope, filesBack, piCutBeforeHanded, piCutBeforeSent, putFilesBack, readRecord, refusedLast, seqsOf, writeCodexCut, writeCut, type Cut, type FileBack, type RewindPoint } from "../rooms/rewind.js";
import { RoomError, type RoomStore, type Seat, type SeatSession, type SeatWas } from "../rooms/store.js";
import { YOU } from "../rooms/names.js";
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
};

export type Rewound = { readonly handle: string; readonly ok: true; readonly terminal: string; readonly again: readonly number[] } | { readonly handle: string; readonly ok: false; readonly error: string };

/** `read`: it read the message itself with room_read, not named in it (user #390). */
type How = { readonly kind: "handed" | "sent" | "read"; readonly seq: number } | { readonly kind: "refused" };

const BUSY = new Set<string>();

export class SeatRewind {
  /** Refused replies already dealt with, by their line's id. */
  private readonly refusals = new Set<string>();
  constructor(private readonly d: RewindDeps) {}

  private recordOf(seat: Seat, agent: string): { readonly path: string; readonly session: SeatSession; readonly info: TerminalInfo | null } {
    const info = seat.terminal ? this.d.host()?.get(seat.terminal) ?? null : null;
    const session = (info ? this.d.sessionOf(info) : null) ?? seat.session ?? null;
    if (!session) throw new RoomError(409, `@${seat.handle} 没有记下会话，找不到它的对话记录。`);
    const hooked = agent === "claude-code" && info && seat.terminal ? this.d.host()?.recordFileOf(seat.terminal) : null;
    const path = hooked ?? this.d.locate(agent, session.id);
    if (!path || !existsSync(path)) throw new RoomError(409, `找不到 @${seat.handle} 的对话记录。`);
    return { path, session, info };
  }

  /** Takes one seat back. `skip`: messages not given to it again. Claude Code and Codex: the record cut as a new
   *  session, gone on with in a new terminal; pi: a branch of its own session (its /tree), gone on with in a new
   *  terminal; OpenCode: its own server reverts the session in place (user #296). */
  async rewind(roomId: string, handle: string, how: How, why: "recall" | "safeguard", skip: readonly number[] = []): Promise<Rewound & { readonly cut?: Cut }> {
    const key = `${roomId}:${handle}`;
    if (BUSY.has(key)) return { handle, ok: false, error: "正在退回" };
    BUSY.add(key);
    try {
      const room = this.d.rooms.get(roomId);
      const seat = room.seats.find((s) => s.handle === handle);
      if (!seat || seat.kind !== "session" || seat.left !== undefined) return { handle, ok: false, error: "不在房间里" };
      const agent = this.d.host()?.get(seat.terminal ?? "")?.harness ?? seat.was?.agent ?? "";
      if (how.kind === "refused" && agent !== "claude-code") return { handle, ok: false, error: "只有 Claude Code 有 safeguard 退回" };
      const finish = (cut: Cut, terminal: string, record: string, line = cut.line): Rewound & { readonly cut: Cut } => {
        const left = new Set([...skip, ...(how.kind === "refused" ? cut.first : [how.seq])]);
        const again = cut.handed.filter((s) => !left.has(s));
        this.d.rooms.rewind(roomId, handle, cut.at, again, { at: Date.now(), why, seq: how.kind === "refused" ? cut.first[0] ?? 0 : how.seq, record, line, marked: why === "safeguard", agent }, [...left]);
        this.d.changed?.(roomId);
        return { handle, ok: true, terminal, again, cut };
      };
      const missing = how.kind === "refused" ? "它被拒的回复不是在回群里的消息" : "它的对话记录里没有这条消息";
      if (how.kind === "read" && agent !== "claude-code") return { handle, ok: false, error: "只有 Claude Code 能退回到它自己读群之前" };

      if (agent === "opencode") {
        if (how.kind === "refused" || !seat.terminal) return { handle, ok: false, error: missing };
        const mark = how.kind === "handed" ? envelope(room.name, how.seq) : `#${how.seq} sent in "${room.name}"`;
        const raw = JSON.stringify(mark).slice(1, -1);
        const text = (m: Record<string, unknown>) => (typeof m.text === "string" ? m.text : "");
        const done = await this.d.host()?.revertTo(seat.terminal, (ms) => ms.findIndex((m) => how.kind === "handed" ? m.type === "user" && text(m).includes(mark) : m.type === "assistant" && JSON.stringify(m).includes(raw)));
        if (done === undefined) return { handle, ok: false, error: "它的终端已经结束（OpenCode 要在它运行时才能退回）" };
        if (!done) return { handle, ok: false, error: missing };
        const texts = done.removed.filter((m) => m.type === "user").map(text);
        const first = texts.find((t) => t.includes("[Room ")) ?? "";
        const created = Number((done.removed[0]?.time as Record<string, unknown> | undefined)?.created);
        return finish({ line: 0, handed: seqsOf(texts, room.name), at: Number.isFinite(created) ? created : null, first: seqsOf([first], room.name) }, seat.terminal, "");
      }

      if (agent !== "claude-code" && agent !== "codex" && agent !== "pi") return { handle, ok: false, error: `${agent || "这个 agent"} 还不能退回` };
      if (!this.d.callLocal) return { handle, ok: false, error: "这个服务不能重开会话" };
      const { path, session, info } = this.recordOf(seat, agent);
      const org = roomOrg(this.d.callLocal);
      const stop = async () => { if (seat.terminal && info && info.status !== "exited") await org.stop(seat.terminal); };
      // Where else it sits, by its terminal or its session (user #392: after a rewind its other rooms knew only the
      // terminal that was closed): those seats go on in the new terminal too.
      const elsewhere = this.d.rooms.list().flatMap((r) => r.id === roomId ? [] : r.seats
        .filter((s) => s.kind === "session" && s.left === undefined && ((seat.terminal && s.terminal === seat.terminal) || s.session?.id === session.id))
        .map((s) => ({ room: r.id, handle: s.handle, session: s.session ?? session })));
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
        const before = readRecord(path);
        if (!(how.kind === "handed" ? piCutBeforeHanded(before, room.name, how.seq) : piCutBeforeSent(before, room.name, (how as { seq: number }).seq))) return { handle, ok: false, error: missing };
        await stop();
        const lines = readRecord(path);
        const cut = how.kind === "handed" ? piCutBeforeHanded(lines, room.name, how.seq) : piCutBeforeSent(lines, room.name, (how as { seq: number }).seq);
        if (!cut) return { handle, ok: false, error: missing };
        appendPiBranch(path, cut);
        return finish(cut, await goOn(session.id), path);
      }

      const lines = readRecord(path);
      const cut = agent === "codex"
        ? (how.kind === "handed" ? codexCutBeforeHanded(lines, room.name, how.seq) : how.kind === "sent" ? codexCutBeforeSent(lines, room.name, how.seq) : null)
        // Handed, or read by itself before it came (a message it was named in it may read first).
        : how.kind === "handed" ? cutBeforeHanded(lines, room.name, how.seq) ?? cutBeforeRead(lines, room.name, how.seq)
        : how.kind === "read" ? cutBeforeRead(lines, room.name, how.seq)
        : how.kind === "sent" ? cutBeforeSent(lines, room.name, how.seq)
        : (() => { const r = refusedLast(lines); return r ? cutBeforeRefused(lines, room.name, r.line) : null; })();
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
    } finally { BUSY.delete(key); }
  }

  /** 撤回 (user #288): the message is deleted, its sender goes back to before it sent it, each member it reached to
   *  before it was handed it. One that can not be taken back (another agent, it read it only with room_read) is told
   *  in a line to leave it aside. */
  async recall(roomId: string, seq: number): Promise<{ readonly reached: string[]; readonly withdrawn: string[]; readonly rewound: Rewound[]; readonly told?: number }> {
    const message = this.d.rooms.messages(roomId, { after: seq - 1, limit: 1 })[0];
    if (!message || message.seq !== seq) throw new RoomError(404, `没有 #${seq} 这条消息`);
    // Who read it without being named in it (room_read; user #390): taken back too, to before it read it.
    const readBy = this.d.rooms.get(roomId).reads[String(seq)] ?? [];
    const done = this.d.rooms.deleteMessage(roomId, seq);
    const rewound: Rewound[] = [];
    const room = this.d.rooms.get(roomId);
    const isSession = (h: string) => room.seats.some((s) => s.handle === h && s.kind === "session" && s.left === undefined);
    if (message.from !== YOU && isSession(message.from)) rewound.push(strip(await this.rewind(roomId, message.from, { kind: "sent", seq }, "recall")));
    for (const h of done.reached) if (h !== message.from && isSession(h)) rewound.push(strip(await this.rewind(roomId, h, { kind: "handed", seq }, "recall")));
    for (const h of readBy) if (h !== message.from && !done.reached.includes(h) && isSession(h)) rewound.push(strip(await this.rewind(roomId, h, { kind: "read", seq }, "recall")));
    const tell = rewound.filter((r) => !r.ok && r.handle !== message.from).map((r) => r.handle);
    let told: number | undefined;
    if (tell.length) told = this.d.rooms.post(roomId, { from: YOU, text: `〔撤回〕#${seq} 已被删除，请忽略它说的内容。`, to: tell, expects: "none" }).seq;
    this.d.changed?.(roomId);
    return { ...done, rewound, ...(told === undefined ? {} : { told }) };
  }

  /** A turn of `terminal`'s ended: if Claude's safeguard refused its last reply, and that reply answered a room's
   *  message, it goes back to before that message (once per refusal). True when it was refused (nothing is to be
   *  handed it now). */
  refused(terminal: string): boolean {
    const path = this.d.host()?.recordFileOf(terminal);
    if (!path || !existsSync(path)) return false;
    let tail: string[];
    try { tail = tailLines(path, 256 * 1024).map((l) => JSON.stringify(l)); } catch { return false; }
    const r = refusedLast(tail);
    if (!r || this.refusals.has(r.uuid)) return false;
    this.refusals.add(r.uuid);
    const sits = this.d.rooms.roomsOf(terminal);
    if (!sits.length) return false;
    void (async () => {
      for (const { room, seat } of sits) {
        const done = await this.rewind(room.id, seat.handle, { kind: "refused" }, "safeguard");
        if (!done.ok) continue;
        const first = done.cut?.first ?? [];
        const what = first.length ? `${first.slice(0, 6).map((n) => `#${n}`).join("、")}${first.length > 6 ? ` 等 ${first.length} 条` : ""}` : "群里的消息";
        const text = done.cut?.read
          ? `〔退回〕我读群里 ${what} 后触发了 Claude 的 safeguard，已自动退回到读它之前。`
          : `〔退回〕我回复 ${what} 时触发了 Claude 的 safeguard，已自动退回到收到它之前，它不会再送给我。`;
        try { this.d.rooms.post(room.id, { from: seat.handle, text, expects: "none" }); } catch { /* muted: the mark on its face still says it */ }
        this.d.changed?.(room.id);
        return;
      }
    })();
    return true;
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
    if (agent !== "claude-code" && agent !== "codex" && agent !== "pi") throw new RoomError(409, `${agent || "这个 agent"} 还不能退回。`);
    const lines = readRecord(this.terminalRecord(info).path);
    return { agent, points: agent === "codex" ? codexPoints(lines) : agent === "pi" ? piPoints(lines) : claudePoints(lines), files: agent === "claude-code" };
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
    BUSY.add(key);
    try {
      const info = this.d.host()?.get(terminal);
      if (!info) throw new RoomError(404, "没有这个终端");
      const agent = info.harness;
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
      const org = roomOrg(this.d.callLocal);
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
    } finally { BUSY.delete(key); }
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
  private async dropRecord(agent: string, id: string, to: string): Promise<boolean> {
    this.d.reidentified?.(agent, id, to);
    for (let i = 0; i < 20; i++) {
      const r = await this.d.callLocal!("DELETE", `/sessions/${agent}/${encodeURIComponent(id)}`);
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

const strip = (r: Rewound & { readonly cut?: Cut }): Rewound => { const { cut: _c, ...rest } = r as Rewound & { cut?: Cut }; return rest as Rewound; };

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

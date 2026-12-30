/** Giving a room's messages to the sessions they are for (docs/chatroom-v0.md §3 信封, §5 投递, §12).
 *
 *  A person reads a room whenever they like; an agent reads only what is put in front of it. So a message addressed to
 *  a seat is put in front of its session at the two moments an agent can take it without anything being typed for it:
 *
 *  - **its turn ends** (`atTurnEnd`): what waits for it is handed back as the answer to the agent's own end-of-turn
 *    hook, and it goes on with that instead of stopping;
 *  - **it rests** (`wait`): a program the agent left waiting when its turn ended is answered, and the agent wakes up
 *    with the message. An agent that has no such program gets it through `push` when the composition root has a way
 *    (its own server, its extension); else the message stays `sent`.
 *
 *  A session that waits for the user's answer is given nothing: a colleague's message must not take the place of what
 *  it asked the user. A paused room gives nothing. What goes in carries its envelope — room, number, from whom, to
 *  whom — and is never the user's words. */

import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { agentName, type SeatLive, type SeatLookup, type SeatState, type WaiterState } from "./state.js";
import { isProgramTurn, pastProgramWords } from "../util/programWords.js";
import { YOU } from "./names.js";
import { MAX_SESSION_TEXT, type Message, type Room, type RoomStore, type Seat } from "./store.js";

export type DeliveryOptions = {
  readonly store: RoomStore;
  readonly seat: SeatLookup;
  /** Another way to put a text in front of a resting session (OpenCode's server, pi's extension); resolves false when
   *  this terminal has none. */
  readonly push?: (terminal: string, text: string) => Promise<boolean>;
  /** 戳一下: a text put in front of a session now, what it is doing interrupted (TerminalHost.poke). */
  readonly poke?: (terminal: string, text: string) => Promise<{ readonly given: boolean; readonly why?: string }>;
  /** 旁答: a question put to a session at work through its own `/btw`, its answer read back (TerminalHost.aside); null
   *  when nothing was read. Claude Code only (§13). */
  readonly aside?: (terminal: string, question: string) => Promise<{ readonly ok: boolean; readonly answer?: string }>;
  readonly home?: string;
  readonly now?: () => number;
  /** A seat said to be at work whose session's own screen has been at rest a while (terminals/host.ts
   *  `restingOnScreen`): its state is put right, and true — the message is given now (user #878). */
  readonly settle?: (terminal: string) => boolean;
  /** Global default for reducing @you interruptions in channels (rooms/settings.ts `quietMentions`, user #5424). */
  readonly quietMentions?: () => boolean;
  /** Optional hook invoked after `look()` so cross-node `FederationHost` can kick its async delivery workers (#6064). */
  readonly onLook?: () => void;
};

/** What the program an agent left waiting is told: a text to wake up with; `again`: nothing yet, ask again; `stop`:
 *  another one waits for this terminal now, or the terminal is gone. */
export type Waited = { readonly text: string; readonly poke?: true; readonly handoff?: string } | { readonly again: true } | { readonly stop: true };

/** How long one wait is held before the program is told to ask again (well under any proxy's or client's patience). */
const WAIT_MS = 3 * 60_000;
/** How long a terminal whose waiting program has gone is given to ask again before its message goes the other way.
 *  The program asks again at once when its wait was only held its time; one that does not come back was ended by its
 *  agent (2026-11-23: Claude Code ends a hook's program after ten minutes — a session at rest longer than that was
 *  never woken, and what the user wrote to it stayed `Sent`). */
const GONE_MS = 15_000;
/** Earlier messages are named in a line each, this many at most; the rest are counted. */
const NAMED = 8;
/** The room is told at most this often that the user is talking to a member in its terminal. */
const TYPED_NOTE_MS = 10 * 60_000;
const firstLine = (text: string): string => text.split("\n", 1)[0]!;
const hm = (at: number): string => { const t = new Date(at); return `${String(t.getHours()).padStart(2, "0")}:${String(t.getMinutes()).padStart(2, "0")}`; };

/** How much of a too-long answer relayed from a terminal is the message (the rest is in its file). */
const RELAY_HEAD = 600;

/** States in which a message waits for the seat (it will take it later by itself). */
const LATER: ReadonlySet<SeatState> = new Set(["busy", "waiting", "reconnecting", "limited", "error", "offline", "blocked"]);

/** How many things a member has said in a room before it is told, once, that its picture and name are its own. */
export const AVATAR_TIP_AFTER = 10;
/** How the tip begins: a text that has it said it (counted once). */
export const TIP = " Tip (once):";
/** The tip for what of a member is still as it came (user #581: 没改昵称和头像的改个). */
export function tipFor(name: boolean, avatar: boolean): string {
  if (name && avatar) return `${TIP} your @name and avatar here are still the defaults; pick your own: room_update what=rename (this room), what=avatar (every room; room_info show=avatars).`;
  if (name) return `${TIP} your @name here is still the default; pick your own: room_update what=rename.`;
  return `${TIP} your avatar is still the default; pick your own: room_update what=avatar (room_info show=avatars).`;
}

export class RoomDelivery {
  private readonly waiters = new Map<string, (answer: Waited) => void>();
  /** Terminals whose agent has a program that waits: they can be woken. */
  private readonly wakes = new Set<string>();
  private readonly pushing = new Set<string>();
  /** What is being put in front of each terminal now, until its agent says it took it. `over`: the turn on it is over
   *  already; an agent's server can say so first (OpenCode; review #4476). */
  private readonly onItsWay = new Map<string, { readonly waiting: readonly { room: Room; seat: Seat; message: Message }[]; over: boolean }>();
  /** Terminals that were told once what stays out of the room. */
  private readonly told = new Set<string>();
  /** When a terminal's waiting program was last there. */
  private readonly seen = new Map<string, number>();
  /** When the room was last told that the user typed into a member's terminal, by room and seat. */
  private readonly typedAt = new Map<string, number>();
  /** The first line of the room's words last typed into each terminal, until they come back as its prompt. */
  private readonly typedIn = new Map<string, string>();
  /** Who started each terminal's turn last: the room (a message given to it) or the user (typing in its terminal). The
   *  island tells a turn the room started by the room's reply, not by the terminal's end (user #340). */
  private readonly startedBy = new Map<string, "room" | "user">();
  /** What each terminal was last given, while its turn runs: the message it answers, and how far each of its rooms
   *  had gone then — what it posts after that is its answer (user #586: 默认全在群里回复). */
  private readonly lastGiven = new Map<string, { readonly room: string; readonly seat: string; readonly member: string; readonly message: Message; readonly upTo: ReadonlyMap<string, number> }>();
  /** ACP room handoffs staged to `acpDriver` but not yet confirmed by `AcpTurnStart` (#7069, #7070). */
  private nextHandoff = 0;
  private readonly pendingHandoffs = new Map<string, { readonly terminal: string; readonly waiting: readonly { room: Room; seat: Seat; message: Message }[]; readonly text: string }>();
  /** Currently active ACP room handoff per terminal (set on `AcpTurnStart`, re-verified on idempotent retry, matched/cleared on `AcpTurnEnd`). */
  private readonly activeHandoff = new Map<string, { readonly id: string; readonly waiting: readonly { room: Room; seat: Seat; message: Message }[] }>();
  /** The room whose message started each terminal's turn; null: the user's word in its terminal; `remote:<bindingKey>`:
   *  a cross-node federated room turn (#6229). A room shows a member at work only for the work it gave it (user #636:
   *  不同成员在好几个群里…把对应的群标记成工作中). */
  private readonly turnRoom = new Map<string, string | null>();
  /** Terminals whose own `aside` is being asked now: one at a time (§13). */
  private readonly asides = new Set<string>();
  private now(): number { return (this.o.now ?? Date.now)(); }

  constructor(private readonly o: DeliveryOptions) {}

  /** A session's turn is over, whichever way (also stopped by the user, also one without the Kit): what it was given is
   *  dealt with. Left as given, it would be given again to the terminal the session goes on in next (store.rebind;
   *  lead #4450: a restart on a new version sent every member its last message once more). */
  dealtWith(terminal: string): void {
    // Settled now, not when the agent says it took it: its seat may be in another terminal by then (review #4493).
    const batch = this.onItsWay.get(terminal);
    if (batch && !batch.over) {
      batch.over = true;
      for (const w of batch.waiting) this.o.store.setReceipt(w.room.id, w.message.seq, w.seat.handle, null);
    }
    for (const { room, seat } of this.o.store.roomsOf(terminal)) {
      for (const [seq, of] of Object.entries(room.receipts)) if (of[seat.handle] === "delivered") this.o.store.setReceipt(room.id, Number(seq), seat.handle, null);
    }
  }

  /** A session's turn ended. What it was given before is dealt with; what waits for it now is the text to go on with
   *  (null: nothing, it stops). */
  atTurnEnd(terminal: string, takes = true): string | null {
    this.dealtWith(terminal);
    // An agent that takes nothing at this moment is given what waits the other way, now that it rests.
    if (!takes) { queueMicrotask(() => this.look()); return null; }
    return this.take(terminal);
  }

  /** A session in the middle of a turn, between two of its tool calls: what the user wrote to it is given now, not
   *  when the turn ends — a turn runs a quarter of an hour, and the user's word is the one that may change what it
   *  is doing (2026-11-23: two requests of the user's were read by the session's own room_read long before they
   *  were given). What other sessions wrote waits for the turn's end as before: a colleague does not interrupt. */
  duringTurn(terminal: string): string | null {
    const waiting = this.waitingFor(terminal).filter((w) => w.message.from === YOU);
    if (!waiting.length) return null;
    for (const w of waiting) this.o.store.setReceipt(w.room.id, w.message.seq, w.seat.handle, "delivered");
    return this.given(terminal, waiting);
  }

  /** The user typed into a member's terminal directly (2026-11-24): the room would not know, and whoever plans by it
   *  (an admin, the dispatcher) would go on as if nothing changed. The room is told in a line (said by the member, to
   *  nobody: it wakes nobody), at most once in ten minutes; the session is reminded, with that prompt, to say in the
   *  room what changes. A room's own delivery typed in (`[Room …`) is not the user. */
  userTyped(terminal: string, prompt: string): string | null {
    // Not the user: the room's own envelope, and what the agent's own program hands it as a turn — a background
    // task's notification, a system note, a message from another session (2026-11-24: a finished helper's report
    // was said in the room as the user speaking in the terminal).
    // 戳一下 types the envelope in after an Esc: the agent may put its own words before it ("[Request interrupted by
    // user]", a paste's wrapper), and the room was told the user spoke (user #268: 戳一下会显示这个？).
    // What was typed in for a room last, come back as the prompt, is known whatever the program put before it.
    const typed = this.typedIn.get(terminal);
    if (typed && prompt.includes(typed)) { this.typedIn.delete(terminal); return null; }
    if (pastProgramWords(prompt).startsWith("[Room ") || isProgramTurn(prompt)) return null;
    this.startedBy.set(terminal, "user");
    this.lastGiven.delete(terminal);
    this.activeHandoff.delete(terminal);
    this.turnRoom.set(terminal, null);
    const sits = this.o.store.roomsOf(terminal);
    if (!sits.length) return null;
    const now = this.now();
    for (const { room, seat } of sits) {
      const key = `${room.id}:${seat.handle}`;
      if (now - (this.typedAt.get(key) ?? 0) < TYPED_NOTE_MS) continue;
      this.typedAt.set(key, now);
      try { this.o.store.post(room.id, { from: seat.handle, text: "〔终端〕用户刚在我的终端里直接跟我说了话。", expects: "none" }); } catch { /* muted: the reminder still goes */ }
    }
    return `You are in channel${sits.length > 1 ? "s" : ""} ${sits.map((x) => `"${x.room.name}" (@${x.seat.handle})`).join(", ")}. The user just spoke to you directly in your terminal. If this changes channel work, post a 1-line update (room_post, expects: "none"); else carry on.`;
  }

  /** 戳一下 (user #236): what waits for a seat of this room is given to its session now — interrupted if it is at
   *  work — instead of at its next rest. A program it left waiting takes it at once; else it is typed in. */
  async poke(roomId: string, handle: string): Promise<{ readonly given: boolean; readonly why?: string }> {
    const room = this.o.store.get(roomId);
    const seat = room.seats.find((s) => s.handle === handle && s.left === undefined);
    if (!seat?.terminal) return { given: false, why: "不在房间里" };
    const terminal = seat.terminal;
    const waiting = this.waitingFor(terminal).filter((w) => w.room.id === roomId);
    if (!waiting.length) return { given: false, why: "没有要送给它的消息" };
    const live = this.o.seat(terminal);
    if (live?.state === "waiting") return { given: false, why: "它在等你回答或批准，先处理那个" };
    const waiter = this.waiters.get(terminal);
    if (waiter) {
      if (live?.acp) {
        const text = this.given(terminal, waiting, false);
        const handoff = this.stageHandoff(terminal, waiting, text);
        waiter({ text, ...(live.state === "busy" ? { poke: true as const } : {}), handoff });
        return { given: true };
      }
      for (const w of waiting) this.o.store.setReceipt(w.room.id, w.message.seq, w.seat.handle, "delivered");
      waiter({ text: this.given(terminal, waiting), ...(live?.state === "busy" ? { poke: true as const } : {}) });
      return { given: true };
    }
    if (live?.acp) return { given: false, why: "它的投递通道暂时断开，请稍后再试" };
    if (!this.o.poke) return { given: false, why: "这台机器上不能戳" };
    if (this.pushing.has(terminal)) return { given: false, why: "正在送" };
    this.pushing.add(terminal);
    try {
      const text = this.given(terminal, waiting, false);
      this.typedIn.set(terminal, firstLine(text));
      const done = await this.o.poke(terminal, text).catch((err: unknown) => { this.typedIn.delete(terminal); throw err; });
      if (!done.given) { this.typedIn.delete(terminal); return done; }
      this.counted(terminal, waiting, text);
      for (const w of waiting) this.o.store.setReceipt(w.room.id, w.message.seq, w.seat.handle, "delivered");
      return done;
    } finally { this.pushing.delete(terminal); }
  }

  /** Delivers a pre-formatted message directly to a terminal's live room waiter (used by cross-node
   *  federation handoff for ACP terminals so remote pokes never fall back to PTY stdin; #7058).
   *  Returns `false` when no live waiter is attached or when the terminal is unavailable/waiting. */
  pokeWaiter(terminal: string, text: string): boolean {
    const live = this.o.seat(terminal);
    if (!live || live.state === "waiting" || live.state === "exited" || live.state === "signed_out") return false;
    const waiter = this.waiters.get(terminal);
    if (!waiter) return false;
    waiter({ text, ...(live.state === "busy" ? { poke: true as const } : {}) });
    return true;
  }

  /** Delivers a pre-formatted message to an idle terminal's live room waiter without interrupting busy turns
   *  (used by cross-node federation wake handoff for ACP terminals so remote wakes never fall back to PTY; #7067). */
  wakeWaiter(terminal: string, text: string): boolean {
    const live = this.o.seat(terminal);
    if (!live || live.state !== "idle") return false;
    if (live.sayBlocked && !live.sayBlockedTypingOnly) return false;
    const waiter = this.waiters.get(terminal);
    if (!waiter) return false;
    waiter({ text });
    return true;
  }

  /** Confirms an ACP room handoff when its `AcpTurnStart` arrives, switching turn attribution and marking receipts
   *  `"delivered"` only once the new turn actually begins so any older turn's late `AcpTurnEnd` cannot leak or clear
   *  this delivery (#7069, #7070). Idempotent on retry (`#7078`), and verifies EVERY seat & message in the batch is
   *  still active, unmuted, unpaused, undeleted, and uncleared (including on idempotent retry after lost ACK; #7084, #7086). */
  beginHandoff(terminal: string, handoff: string): { readonly handoff: string; readonly accepted: boolean; readonly settled?: true } {
    const validEntry = (w: { room: Room; seat: Seat; message: Message }, requirePendingReceipt: boolean, allowHeld = false): boolean => {
      try {
        const room = this.o.store.get(w.room.id);
        if (!allowHeld && room.paused) return false;
        if (w.message.seq <= (room.cleared?.seq ?? 0)) return false;
        const seat = room.seats.find((s) => s.member === w.seat.member && s.handle === w.seat.handle && s.left === undefined && s.terminal === terminal);
        if (!seat || (!allowHeld && seat.muted)) return false;
        const msg = this.o.store.messages(w.room.id, { after: w.message.seq - 1, limit: 1 })[0];
        if (!msg || msg.seq !== w.message.seq || msg.deleted) return false;
        const receipt = room.receipts[w.message.seq]?.[w.seat.handle];
        return requirePendingReceipt ? (receipt === "sent" || receipt === "queued") : receipt === "delivered";
      } catch {
        return false;
      }
    };
    const active = this.activeHandoff.get(terminal);
    if (active?.id === handoff) {
      if (active.waiting.length > 0 && active.waiting.every((w) => validEntry(w, false))) return { handoff, accepted: true };
      this.activeHandoff.delete(terminal);
      this.lastGiven.delete(terminal);
      for (const w of active.waiting) {
        if (validEntry(w, false, true)) {
          const room = this.o.store.get(w.room.id);
          const seat = room.seats.find((s) => s.member === w.seat.member && s.handle === w.seat.handle && s.left === undefined && s.terminal === terminal);
          this.o.store.setReceipt(w.room.id, w.message.seq, w.seat.handle, room.paused || seat?.muted ? "queued" : "sent");
        }
      }
      queueMicrotask(() => this.look());
      return { handoff, accepted: false, settled: true };
    }
    const staged = this.pendingHandoffs.get(handoff);
    if (!staged || staged.terminal !== terminal) return { handoff, accepted: false };
    this.pendingHandoffs.delete(handoff);
    const allValid = staged.waiting.length > 0 && staged.waiting.every((w) => validEntry(w, true));
    if (!allValid) {
      queueMicrotask(() => this.look());
      return { handoff, accepted: false };
    }
    this.activeHandoff.set(terminal, { id: handoff, waiting: staged.waiting });
    for (const w of staged.waiting) this.o.store.setReceipt(w.room.id, w.message.seq, w.seat.handle, "delivered");
    this.counted(terminal, staged.waiting, staged.text);
    return { handoff, accepted: true };
  }

  /** True when an ACP `AcpTurnEnd` carries a handoff ID that does not match the terminal's currently active handoff
   *  (e.g., a replayed or out-of-order end callback), so `TerminalHost` ignores it without disturbing the live turn (#7092). */
  isStaleHandoffEnd(terminal: string, handoff: string): boolean {
    return this.activeHandoff.get(terminal)?.id !== handoff;
  }

  /** Drops staged ACP handoffs discarded by user Esc (`stopTurn`), making those messages eligible again (#7069). */
  dropHandoffs(terminal: string, ids: readonly string[]): void {
    for (const id of ids) {
      const staged = this.pendingHandoffs.get(id);
      if (staged?.terminal === terminal) this.pendingHandoffs.delete(id);
    }
  }

  /** Clears all staged and active ACP handoffs when a terminal exits (#7069). */
  clearHandoffs(terminal: string): void {
    this.activeHandoff.delete(terminal);
    for (const [id, staged] of this.pendingHandoffs) if (staged.terminal === terminal) this.pendingHandoffs.delete(id);
  }

  /** Finishes a matching active ACP handoff when a turn ends without relaying text (cancelled/error/empty; #7069). */
  finishHandoff(terminal: string, handoff?: string): void {
    if (!handoff) return;
    if (this.activeHandoff.get(terminal)?.id === handoff) {
      this.activeHandoff.delete(terminal);
      this.lastGiven.delete(terminal);
    }
  }

  private stageHandoff(terminal: string, waiting: readonly { room: Room; seat: Seat; message: Message }[], text: string): string {
    const id = `h-${++this.nextHandoff}`;
    this.pendingHandoffs.set(id, { terminal, waiting, text });
    return id;
  }

  /** 旁答 (user #529, #538; §13): the user's message names a member that is at work, and waits for an answer. Besides
   *  its place in the queue — unchanged: what it is told reaches it at the turn's end — the member is asked through
   *  its own `/btw`, which answers beside the turn; that answer is said in the room as the member, marked `aside`.
   *  Claude Code only for now. Quiet when anything is off: the queue still has the message. */
  async quickAnswer(roomId: string, seq: number): Promise<void> {
    if (!this.o.aside) return;
    const room = this.o.store.get(roomId);
    const message = this.o.store.messages(roomId, { after: seq - 1, limit: 1 })[0];
    if (!message || message.seq !== seq) return;
    // The user's own question, asked of a member and waiting for an answer; a colleague's message is not this.
    if (message.from !== YOU || message.expects !== "answer") return;
    const asked: Promise<void>[] = [];
    for (const handle of message.to) {
      if (handle === YOU) continue;
      const seat = room.seats.find((s) => s.handle === handle && s.left === undefined);
      if (!seat?.terminal || seat.muted || this.asides.has(seat.terminal)) continue;
      const live = this.o.seat(seat.terminal);
      if (!live || live.state !== "busy" || live.card.agent !== "claude-code") continue;
      this.asides.add(seat.terminal);
      asked.push(this.asideTo(room, seat, message).catch(() => undefined).finally(() => this.asides.delete(seat.terminal!)));
    }
    await Promise.all(asked);
  }

  private async asideTo(room: Room, seat: Seat, message: Message): Promise<void> {
    const asked = await this.o.aside!(seat.terminal!, this.asideQuestion(room, message));
    const answer = asked.ok ? (asked.answer ?? "").trim() : "";
    if (!answer) return;
    // Cleared while it was asked: there is nothing to quote, and nothing waits for it (review #4588).
    const gone = message.seq <= (this.o.store.get(room.id).cleared?.seq ?? 0);
    const tail = gone ? "" : `\n\n原消息 #${message.seq} 已排队：这一轮结束后主线会看到。`;
    const head = "〔快速回答 · /btw〕";
    const space = MAX_SESSION_TEXT - [...tail].length - [...head].length - 1;
    const body = [...answer];
    const text = head + body.slice(0, space).join("") + (body.length > space ? "…" : "") + tail;
    const quietRoom = this.isQuiet(room);
    this.o.store.post(room.id, {
      from: seat.handle, to: quietRoom ? [] : [YOU], ...(quietRoom ? { noAutoYou: true as const } : {}), ...(gone ? {} : { replyTo: message.seq }), expects: "none", aside: true, text,
      ...(message.task === undefined ? {} : { task: message.task }),
    });
  }

  /** What the member is asked beside its turn: who is asking, in what room, the user's words, and what is wanted —
   *  progress, not action, since nothing said here reaches its main conversation. */
  private asideQuestion(room: Room, message: Message): string {
    const words = [...message.text.replace(/\s+/g, " ").trim()];
    const said = words.slice(0, 600).join("") + (words.length > 600 ? "…" : "");
    return `Do not stop current work. The user asked in channel "${room.name}" (queued for your main turn). Reply beside the turn in 2–3 sentences with progress and what remains. Do not act or call tools. User: "${said}"`;
  }

  /** The agent's waiting program asks. One per terminal: a later one takes the place of the one before.
   *  When `heldHandoffs` is provided by `acpDriver`, any staged handoff not held by the driver (e.g. a dropped wait
   *  response) is definitively released before `look()` runs so the message is redelivered cleanly (#7078). */
  wait(terminal: string, signal?: AbortSignal, heldHandoffs?: readonly string[]): Promise<Waited> {
    if (heldHandoffs !== undefined) {
      const held = new Set(heldHandoffs);
      for (const [id, staged] of this.pendingHandoffs) {
        if (staged.terminal === terminal && !held.has(id)) this.pendingHandoffs.delete(id);
      }
    }
    this.waiters.get(terminal)?.({ stop: true });
    this.wakes.add(terminal);
    return new Promise<Waited>((resolve) => {
      let timer: NodeJS.Timeout | null = null;
      const done = (answer: Waited): void => {
        if (this.waiters.get(terminal) === done) this.waiters.delete(terminal);
        this.seen.set(terminal, this.now());
        if (timer) clearTimeout(timer);
        resolve(answer);
      };
      timer = setTimeout(() => done({ again: true }), WAIT_MS);
      timer.unref?.();
      signal?.addEventListener("abort", () => done({ stop: true }), { once: true });
      this.waiters.set(terminal, done);
      this.seen.set(terminal, this.now());
      this.look();
    });
  }

  /** Whether this terminal's agent can be woken while it rests. */
  canWake(terminal: string): boolean { return this.wakes.has(terminal); }

  /** How this terminal's waiting hook program stands right now (`"live"` listening, `"grace"` disconnected within
   *  `GONE_MS` while delivery holds off, `"none"` falling back to `host.say`). */
  waiterState(terminal: string): WaiterState {
    if (this.waiters.has(terminal)) return "live";
    if (this.wakes.has(terminal) && this.now() - (this.seen.get(terminal) ?? 0) < GONE_MS) return "grace";
    return "none";
  }

  /** Everything that has not arrived is looked at again: after a message, a seat, a pause, and every little while (a
   *  session's state changes without the rooms being told). */
  look(): void {
    const idle = new Map<string, SeatLive>();
    for (const room of this.o.store.list()) {
      for (const [seq, of] of Object.entries(room.receipts)) {
        for (const [handle, receipt] of Object.entries(of)) {
          if (receipt !== "sent" && receipt !== "queued") continue;
          const seat = room.seats.find((s) => s.handle === handle && s.left === undefined);
          // Cross-node remote seats (#6064) have host `terminal === undefined` and are delivered asynchronously by FederationHost.
          if (seat?.remote) continue;
          const live = seat?.terminal ? this.o.seat(seat.terminal) : null;
          if (!seat?.terminal || !live || live.state === "exited" || live.state === "signed_out") { this.o.store.setReceipt(room.id, Number(seq), handle, "ended"); continue; }
          if (room.paused) continue;
          // A muted seat is not woken to say nothing (§6.2): what is for it waits until it is unmuted.
          if (seat.muted) { this.o.store.setReceipt(room.id, Number(seq), handle, "queued"); continue; }
          // At work by its state, at rest on its own screen (the turn's end was lost): its state is put right first.
          if (LATER.has(live.state) && !(live.state === "busy" && this.o.settle?.(seat.terminal))) { this.o.store.setReceipt(room.id, Number(seq), handle, "queued"); continue; }
          idle.set(seat.terminal, live);
        }
      }
    }
    for (const [terminal, live] of idle) this.give(terminal, live);
    this.o.onLook?.();
  }

  /** A resting session is given what waits for it, by whichever way it has. */
  private give(terminal: string, live?: SeatLive): void {
    const waiter = this.waiters.get(terminal);
    if (waiter) {
      if (live?.sayBlocked && !live.sayBlockedTypingOnly) return;
      if (live?.acp) {
        const waiting = this.waitingFor(terminal);
        if (!waiting.length) return;
        const text = this.given(terminal, waiting, false);
        const handoff = this.stageHandoff(terminal, waiting, text);
        waiter({ text, handoff });
        return;
      }
      const text = this.take(terminal);
      if (text) waiter({ text });
      return;
    }
    // ACP sessions are driven exclusively by their room waiter; never fall back to PTY `host.say`
    // when the waiter is disconnected, or an unseen in-driver `typed` draft would be merged into the room prompt (#7067).
    if (live?.acp) return;
    if (!this.o.push || this.pushing.has(terminal)) return;
    // One that can be woken by its own program is left to it — while that program is there, or has only just gone.
    // (Every ask of the program's is given what waits at once: one counted as there and given nothing does not happen.)
    if (this.wakes.has(terminal) && this.now() - (this.seen.get(terminal) ?? 0) < GONE_MS) return;
    const waiting = this.waitingFor(terminal);
    if (!waiting.length) return;
    this.pushing.add(terminal);
    const batch = { waiting, over: false };
    this.onItsWay.set(terminal, batch);
    const refused = (): void => {
      this.typedIn.delete(terminal);
      // It was another turn that ended meanwhile: this waits as before, for the seat if it is still here.
      if (batch.over) for (const w of waiting) if (this.o.store.roomsOf(terminal).some((x) => x.room.id === w.room.id && x.seat.handle === w.seat.handle)) this.o.store.setReceipt(w.room.id, w.message.seq, w.seat.handle, "sent");
    };
    const text = this.given(terminal, waiting, false);
    this.typedIn.set(terminal, firstLine(text));
    void this.o.push(terminal, text).then((given) => {
      if (!given) { refused(); return; }
      this.counted(terminal, waiting, text);
      if (!batch.over) for (const w of waiting) this.o.store.setReceipt(w.room.id, w.message.seq, w.seat.handle, "delivered");
    }, refused).finally(() => { this.pushing.delete(terminal); this.onItsWay.delete(terminal); });
  }

  /** What waits for a terminal becomes delivered, and is the text it gets; null: nothing. */
  private take(terminal: string): string | null {
    const waiting = this.waitingFor(terminal);
    if (!waiting.length) return null;
    for (const w of waiting) this.o.store.setReceipt(w.room.id, w.message.seq, w.seat.handle, "delivered");
    return this.given(terminal, waiting);
  }

  /** Whether terminal's work now is room `room`'s: its turn was started by a message of that room. Not known (none
   *  given since the service started): as before, every room it sits in. */
  workingFor(terminal: string, room: string): boolean {
    return this.turnRoom.has(terminal) ? this.turnRoom.get(terminal) === room : true;
  }

  /** Attributes terminal's current turn to a cross-node federated room binding (`remote:<bindingKey>`) so local rooms
   *  on this node show `elsewhere: true` and Live Activity knows a room started the turn (#6229). */
  markRemoteTurn(terminal: string, bindingKey: string): void {
    this.startedBy.set(terminal, "room");
    this.lastGiven.delete(terminal);
    this.turnRoom.set(terminal, `remote:${bindingKey}`);
  }

  /** Raw turn owner for cross-node attribution (`"remote:<bindingKey>"`, local `roomId`, `null` for user, or
   *  `undefined` when unknown since startup; #6229). */
  turnOwnerOf(terminal: string): string | null | undefined {
    return this.turnRoom.get(terminal);
  }

  /** The local room whose message started the terminal's turn (the last one, once it is idle); null — the user's word
   *  in its terminal, a remote federated room, or not known (none given since the service started). The island lists a
   *  terminal by itself only for the user's own work: a room's is the room's line (user #2235). */
  turnRoomOf(terminal: string): string | null {
    const owner = this.turnRoom.get(terminal);
    return !owner || owner.startsWith("remote:") ? null : owner;
  }

  /** The text a session is given, counted for its seat (§9 花费: how often a seat was woken and with how much), and
   *  with what stays out of the room said the first time it is given anything. */
  /** The terminal's last turn was started by the room (a message given to it), not by the user in its terminal. */
  turnByRoom(terminal: string): boolean { return this.startedBy.get(terminal) === "room"; }

  /** A turn the room started ended with what the agent said last in its terminal (Claude Code's and Codex's end of
   *  turn say it), and it posted nothing: the room would not see the answer (user #586: 模型有的时候一直闷声做任务
   *  也不在群里回复进度…它自己在终端里回复了). What it said is posted for it, to whoever woke it, in the topic it was
   *  woken in, marked as relayed from its terminal; what is too long for a message goes into the shared folder and
   *  the message is its beginning and the file. Only an answer: a colleague's message that asked none is not. */
  turnSaid(terminal: string, said: unknown, handoff?: string): Message | null {
    const active = this.activeHandoff.get(terminal)?.id;
    if (active !== undefined || handoff !== undefined) {
      if (!handoff || active !== handoff) return null;
      this.activeHandoff.delete(terminal);
    }
    const given = this.lastGiven.get(terminal);
    this.lastGiven.delete(terminal);
    const text = typeof said === "string" ? said.replace(/\r\n?/g, "\n").trim() : "";
    if (!given || !text || this.startedBy.get(terminal) !== "room") return null;
    const m = given.message;
    if (m.expects === "none" || (m.from !== YOU && m.expects !== "answer")) return null;
    for (const { room, seat } of this.o.store.roomsOf(terminal)) {
      const from = given.upTo.get(room.id) ?? room.lastSeq;
      if (room.lastSeq > from && this.o.store.messages(room.id, { after: from }).some((x) => x.from === seat.handle)) return null;
    }
    try {
      const room = this.o.store.get(given.room);
      const seat = room.seats.find((s) => s.member === given.member && s.handle === given.seat && s.left === undefined && s.terminal === terminal);
      if (!seat || seat.muted) return null;
      // The user cleared the messages while it was at work: what it answers is gone, the answer is not (user #4555).
      const gone = m.seq <= (room.cleared?.seq ?? 0);
      const chars = [...text];
      let body = text;
      const files: string[] = [];
      if (chars.length > MAX_SESSION_TEXT) {
        const file = join(this.o.store.folder(room.id), `${given.seat}-${m.seq}-${this.now()}.md`);
        writeFileSync(file, `${text}\n`, { mode: 0o600 });
        files.push(file);
        body = `${chars.slice(0, RELAY_HEAD).join("").trimEnd()}…`;
      }
      const quietRoom = this.isQuiet(room);
      return this.o.store.post(room.id, { from: given.seat, text: body, to: quietRoom && m.from === YOU ? [] : [m.from], ...(quietRoom ? { noAutoYou: true as const } : {}), ...(gone ? {} : { replyTo: m.seq, ...(m.topic === undefined ? {} : { topic: m.topic }) }), ...(files.length ? { files } : {}), relayed: true });
    } catch {
      return null;
    }
  }

  /** Whether quiet mode (Reduce Interruptions) is currently active for `room`. */
  isQuiet(room: Room): boolean {
    return room.quiet ?? this.o.quietMentions?.() ?? false;
  }

  private given(terminal: string, waiting: readonly { room: Room; seat: Seat; message: Message }[], taken = true): string {
    let text = this.textOf(terminal, waiting);
    if (!this.told.has(terminal)) {
      text += ` Record: ${this.o.store.recordDir(waiting[waiting.length - 1]!.room.id)}/README.md. Share only task-relevant info (no credentials, accounts, or private data). Delegate heavy reading/parallel checks to subagents; post conclusions and brief progress on long work.`;
    }
    // A member that has said ten things here with its name or picture still as it came is told once that they are its
    // own to choose (user #417: 每个人交流10回合左右没换过头像的就发送一次tips; #581: 没改昵称和头像的改个).
    const last = waiting[waiting.length - 1]!;
    const stats = last.room.stats[last.seat.handle];
    const chosen = this.o.store.avatarOf(last.seat);
    const plainAvatar = !chosen?.pixel && !chosen?.classic;
    const plainName = !Object.values(last.room.renames).includes(last.seat.handle);
    if (stats && stats.posts >= AVATAR_TIP_AFTER && !stats.tips && (plainAvatar || plainName)) text += tipFor(plainName, plainAvatar);
    if (taken) this.counted(terminal, waiting, text);
    return text;
  }

  /** A text was really given: turn attribution updated, counted, and the once-only sentence is said. (A text that could
   *  not be put in front of its session is tried again every little while: counted then, a seat nobody reached read
   *  "woken 67 times", and a failed push/poke must not overwrite the previous room turn's attribution — review #2802.) */
  private counted(terminal: string, waiting: readonly { room: Room; seat: Seat; message: Message }[], text: string): void {
    this.startedBy.set(terminal, "room");
    const last = waiting[waiting.length - 1]!;
    this.turnRoom.set(terminal, last.room.id);
    this.lastGiven.set(terminal, { room: last.room.id, seat: last.seat.handle, member: last.seat.member, message: last.message, upTo: new Map(this.o.store.roomsOf(terminal).map(({ room }) => [room.id, room.lastSeq])) });
    this.told.add(terminal);
    this.o.store.noteQuiet(last.room.id, last.seat.handle, this.isQuiet(last.room));
    this.o.store.count(last.room.id, last.seat.handle, { wakes: 1, chars: text.length, ...(text.includes(TIP) ? { tips: 1 } : {}) }, last.message.task);
    // Read: the one it was given whole. The earlier ones it saw a line of are read when it reads the room.
    this.o.store.markRead(last.room.id, last.seat.handle, [last.message.seq]);
  }

  private waitingFor(terminal: string): { room: Room; seat: Seat; message: Message }[] {
    const stagedKeys = new Set<string>();
    for (const staged of this.pendingHandoffs.values()) {
      if (staged.terminal !== terminal) continue;
      for (const w of staged.waiting) stagedKeys.add(`${w.room.id}:${w.message.seq}:${w.seat.handle}`);
    }
    const found: { room: Room; seat: Seat; message: Message }[] = [];
    for (const { room, seat } of this.o.store.roomsOf(terminal)) {
      if (room.paused || seat.muted) continue;
      const seqs = Object.entries(room.receipts)
        .filter(([seq, of]) => (of[seat.handle] === "sent" || of[seat.handle] === "queued") && !stagedKeys.has(`${room.id}:${seq}:${seat.handle}`))
        .map(([seq]) => Number(seq));
      if (!seqs.length) continue;
      const first = Math.min(...seqs), wanted = new Set(seqs);
      for (const message of this.o.store.messages(room.id, { after: first - 1 })) if (wanted.has(message.seq)) found.push({ room, seat, message });
    }
    return found.sort((a, b) => a.message.at - b.message.at);
  }

  /** What a session is woken with: the newest message for it, whole, and the earlier ones in a line each — it reads
   *  the room for the rest (user, 2026-11-23: "只带上当前 @ 它的那个信息，然后提醒他去看群里的消息"). A session woken
   *  carries its whole history into the turn; what the room said meanwhile is not poured in on top. */
  private textOf(terminal: string, waiting: readonly { room: Room; seat: Seat; message: Message }[]): string {
    const last = waiting[waiting.length - 1]!;
    const earlier = waiting.slice(0, -1);
    const line = (w: { room: Room; message: Message }): string => {
      const words = [...w.message.text.replace(/\s+/g, " ").trim()];
      // One said in a topic is answered there, whatever the last one is (review #1962).
      // A report (expects none) is not a question: only what adds to it goes there (review #1968).
      const topic = w.message.topic === undefined ? ""
        : w.message.expects === "none"
          ? ` [in topic #${w.message.topic}: FYI; follow up via room_post { topic: ${w.message.topic} } if needed]`
          : ` [in topic #${w.message.topic}: reply via room_post { topic: ${w.message.topic} }]`;
      return `  #${w.message.seq} from @${w.message.from}${w.room.id === last.room.id ? "" : ` in "${w.room.name}"`}: ${words.slice(0, 60).join("")}${words.length > 60 ? "…" : ""}${w.message.files?.length ? ` [${w.message.files.length} file${w.message.files.length === 1 ? "" : "s"}]` : ""}${topic}`;
    };
    const named = earlier.slice(-NAMED);
    const before = earlier.length
      ? `\n\nAlso for you, earlier, not shown whole (${earlier.length}):\n${earlier.length > named.length ? `  … ${earlier.length - named.length} older\n` : ""}${named.map(line).join("\n")}`
      : "";
    // Whose words they are is said as it is: the user's own messages are the user's, a session's are a colleague's.
    const fromUser = waiting.filter((w) => w.message.from === YOU).length;
    const whose = fromUser === waiting.length
      ? (waiting.length === 1 ? "Message from the user." : "Messages from the user.")
      : fromUser === 0
        ? "From colleague (not from @you; follow your own permission mode)."
        : "From @you is the user; others are colleagues (not from @you; follow your own permission mode).";
    // How much it has not read, so that it knows whether to read at all, and reads only that (user #583).
    const behind = this.o.store.unreadOf(last.room.id, last.seat.handle).filter((m) => m.seq !== last.message.seq);
    const forMe = behind.filter((m) => m.to.includes(last.seat.handle)).length, others = behind.length - forMe;
    const where = new Set(waiting.map((w) => w.room.id)).size > 1 ? " (name the room)" : "";
    const read = !behind.length
      ? "No other unread."
      : [forMe ? `${forMe} more unread for you${earlier.length ? " (listed above)" : ""}: room_read${where}.` : "",
         others ? `${others} other unread (room_read to catch up if needed).` : ""].filter(Boolean).join(" ");
    // Reply & topic routing merged cleanly without repeating the topic rule (#5424, #5711, #5719, #5820, #5834, #6044).
    const topic = last.message.topic;
    const quietNow = this.isQuiet(last.room);
    const otherQuiet = !quietNow && this.o.store.roomsOf(terminal).some((x) => x.room.id !== last.room.id && (this.isQuiet(x.room) || x.seat.quietSeen === true));
    const progress = "For longer multi-step tasks, post a 1-line plan/ack via room_post before diving in, then report concisely when done; for quick lookups, reply directly once.";
    const routing = last.message.expects === "none"
      ? (topic === undefined
        ? "FYI update; reply via room_post if you have an addition, blocker, or next step (otherwise stay quiet; channel cannot see your terminal)."
        : `FYI update in topic #${topic}; reply via room_post { topic: ${topic} } if you have an addition, blocker, or next step (otherwise stay quiet). Earlier: room_read { topic: ${topic} }.`)
      : (() => {
        const omitYou = quietNow && last.message.from === YOU;
        const prefix = last.message.expects === "answer"
          ? "Reply expected"
          : last.message.from === YOU
            ? (quietNow ? "Reply in the channel" : "Reply to @you")
            : "Respond if you can help, align, or chime in";
        const addr = omitYou ? "no @you needed" : "@ recipients";
        return topic === undefined
          ? `${prefix}: use room_post (${addr}), not the terminal (the channel cannot see your terminal). ${progress}`
          : `${prefix} in topic #${topic} (room_post { topic: ${topic} }, ${addr}), not main channel or terminal; keep follow-ups there. ${progress} Earlier: room_read { topic: ${topic} }.`;
      })();
    // Channel-scoped quiet mode (#5424, #5820, #6044): always names the channel, and emits an explicit OFF reset if
    // this seat saw quiet ON here previously or sits in another quiet channel so models never confuse rules across
    // channels. Omit @you even in direct replies to @you; reserve @you for key decisions or blockers.
    const quiet = quietNow
      ? ` Channel "${last.room.name}" quiet mode ON: still post normal replies and updates via room_post (the user can read them anytime), just omit @you (even in direct replies) except for key decisions or blockers.`
      : (last.seat.quietSeen === true || otherQuiet)
        ? ` Channel "${last.room.name}" quiet mode OFF: @you normally when replying or reporting to the user.`
        : "";
    // A task given to it (user #568).
    const task = last.message.task === undefined ? undefined : last.room.tasks.find((t) => t.n === last.message.task);
    const given = task && task.topic !== undefined && (task.topic === last.message.seq || (last.message.topic === task.topic && last.message.text.includes("给你"))) && task.owner === last.seat.handle && task.state !== "done"
      ? ` Task #${task.topic} is yours: split independent steps to subagents in parallel, post result (room_post { topic: ${task.topic} }), then room_topics { action: "done", n: ${task.topic}, note }.`
      : "";
    const how = `${whose} ${read} ${routing}${quiet}${given}`;
    return `${this.envelope(last.room, last.message, last.seat)}${before}\n\n---\n\n${how}`;
  }

  /** Renders a cross-node delivery payload for a remote seat using the exact same envelope, quiet-mode, and topic
   *  rules as local seats (#6064). Does NOT mutate receipts or `quietSeen`; caller commits state after peer ACK. */
  renderRemoteBatch(room: Room, seat: Seat, messages: readonly Message[], opts?: { readonly firstTime?: boolean; readonly recordReadme?: string }): string {
    const waiting = messages.map((message) => ({ room, seat, message }));
    const terminalKey = seat.remote ? `remote:${seat.remote.peerFingerprint}:${seat.remote.terminal}` : `remote:${seat.member}`;
    let text = this.textOf(terminalKey, waiting);
    if (opts?.firstTime) {
      const rec = opts.recordReadme ?? `${this.o.store.recordDir(room.id)}/README.md`;
      text += ` Record: ${rec}. Share only task-relevant info (no credentials, accounts, or private data). Delegate heavy reading/parallel checks to subagents; post conclusions and brief progress on long work.`;
    }
    return text;
  }

  /** One message as its addressee gets it (§3). */
  envelope(room: Room, message: Message, to: Seat): string {
    const who = (handle: string): string => {
      if (handle === YOU) { const name = this.o.store.userName(); return name ? `@you (the user, ${name})` : "@you (the user)"; }
      const seat = room.seats.find((s) => s.handle === handle);
      const live = seat?.terminal ? this.o.seat(seat.terminal) : null;
      const card = live?.card ?? seat?.was;
      if (!card) return `@${handle}`;
      const folder = this.o.home && (card.cwd === this.o.home || card.cwd.startsWith(`${this.o.home}/`)) ? `~${card.cwd.slice(this.o.home.length)}` : card.cwd;
      // Not its profile: a profile is often called by its account's address, and an account is nobody's business in
      // the room but the user's (§8).
      return `@${handle} (${[agentName(card.agent), card.model, folder].filter(Boolean).join(" · ")})`;
    };
    const lines = [
      `[Room ${room.name} · #${message.seq}]`,
      `From: ${who(message.from)}`,
      `To: ${message.to.map((h) => (h === to.handle ? `@${h} (you)` : `@${h}`)).join(", ")}`,
      ...(message.replyTo === undefined ? [] : [`Reply to: #${message.replyTo}`]),
      // Said in a topic (user #568): answered there, read there.
      ...(message.topic === undefined ? [] : [`Topic: #${message.topic}${message.alsoRoom ? " (sent to the room as well)" : ""}`]),
      // The work it is about (user #837: a topic with a status), when that is not the topic it is said in.
      ...((t) => (!t || t.topic === message.topic || t.topic === message.seq ? [] : [`About: #${t.topic ?? `T${t.n}`} ${t.title} [${t.state}${t.owner ? ` · @${t.owner}` : ""}]`]))(message.task === undefined ? undefined : room.tasks.find((t) => t.n === message.task)),
      hm(message.at),
      ...(message.files?.length ? [`Files: ${message.files.join(", ")}`] : []),
      ...(message.expects === "none" ? ["Reply: optional (FYI)"] : message.expects === "answer" ? ["Reply: expected"] : []),
      "",
      message.text,
    ];
    return lines.join("\n");
  }
}

/** Chatroom Kit (docs/chatroom-v0.md §6): what a session in a room can do there, as tools. A session has the Kit while
 *  it sits in a room: speaking, reading, and seeing who is there. Which session calls is settled before it gets here
 *  (its terminal's own channel says so); a session never names itself.
 *
 *  Every answer is plain text for an agent to read. A refusal says why, and is an answer too: the agent goes on. */

import { statSync } from "node:fs";
import { isProtected, isReadDenied, isRoomAttachmentDenied, type ProtectedPaths } from "../core/protected.js";
import type { RoomDelivery } from "./delivery.js";
import { leftIn, lifetimeOf } from "./lifetime.js";
import { YOU } from "./names.js";
import { agentName, cardWas, seatMeets, STATE_MEETS, WAITER_RECONNECTING, type SeatLive, type SeatLookup } from "./state.js";
import { classicFrom, defaultBg, LIBRARY_SAYS, pixelFrom, type ClassicAvatar, type PixelAvatar } from "./avatars.js";
import { stageItemFor, type StageSources } from "./stage.js";
import { when } from "./when.js";
import { MAX_SESSION_TEXT, RoomError, handleIn, type Claim, type Message, type Room, type RoomStore, type Seat, type SeatRemote, type SeatWas, type Task, type TopicSummary } from "./store.js";

/** What bringing sessions in needs of the rest of AgentSwitch (§6 开了“拉会话”才有的): the lists, a check, and
 *  starting a session. Given by the composition root; nothing here carries a credential or an account. */
export type KitOrg = {
  profiles(): Promise<readonly { readonly agent: string; readonly id: string; readonly name: string; readonly kind: string; readonly health: { readonly status: string; readonly checkedAt: number; readonly message: string } | null }[]>;
  models(): Promise<Readonly<Record<string, readonly { readonly id: string; readonly name: string; readonly description?: string }[]>>>;
  sessions(limit: number): Promise<{
    readonly running: readonly { readonly terminal: string; readonly agent: string; readonly name: string; readonly cwd: string; readonly state: string; readonly profile: string | null }[];
    readonly resumable: readonly { readonly agent: string; readonly id: string; readonly title: string; readonly cwd: string; readonly updatedAt: number; readonly profile: string | null }[];
  }>;
  check(agent: string, profile: string): Promise<{ readonly status: string; readonly checkedAt: number; readonly message: string }>;
  /** Starts a session in a terminal (`resume`: an existing one goes on); the terminal's id. Throws a RoomError that
   *  says why not. */
  start(req: { readonly agent: string; readonly cwd: string; readonly profile?: string; readonly model?: string; readonly mode?: string; readonly resume?: string }): Promise<string>;
  /** The session behind an ended terminal goes on in a new one (§6.2). Throws a RoomError that says why not. */
  /** The user's own name for a session, as the screens show it (the terminal list, the session's title): the same
   *  renaming the user does there. Throws a RoomError that says why not. */
  rename(terminal: string, name: string): Promise<void>;
  /** Ends a terminal; `transcript`: its conversation's record goes with it; `wait`: await process exit before returning. */
  stop(terminal: string, transcript?: boolean, wait?: boolean): Promise<boolean>;
  /** Deletes a persisted session record (used when an expired temporary room cleans up already-ended sessions). */
  deleteSession?(agent: string, sessionId: string): Promise<boolean>;
  resume(req: { readonly agent: string; readonly cwd: string; readonly session: string; readonly profile?: string; readonly model?: string; readonly effort?: string; readonly mode?: string }): Promise<{ readonly id: string }>;
};

export type KitTool = { readonly name: string; readonly description: string; readonly inputSchema: Record<string, unknown> };
export type KitAnswer = { readonly text: string; readonly isError?: true };

const ROOM_ARG = { type: "string", description: "Room name or id; only if you sit in several." };

/** The Kit, small (2026-11-24, user: 不让模型上下文瞬间填满又能检索到需要的数据): five tools, and one more for an
 *  admin. What they answer is bounded — an index first, a whole message when it is asked for by its number — so a
 *  session that reads the room does not fill its context with it. The tools of before are still answered by their
 *  old names (an agent lists its tools once and keeps calling them), see ALIASES. */
const TOOLS: readonly KitTool[] = [
  {
    name: "room_post",
    description: `Post in a channel (user sees all posts, even without @you). @name or \`to\` wakes that agent; no @ wakes no agent. Max ${MAX_SESSION_TEXT} chars (longer → shared folder via room_info files). \`topic\` n: topic #n (\`also_room\`: main channel too). No credentials or private data.`,
    inputSchema: {
      type: "object",
      properties: {
        text: { type: "string", description: "@name addresses a member; @you is the user." },
        to: { type: "array", items: { type: "string" }, description: "Members to address besides @names." },
        files: { type: "array", items: { type: "string" }, description: "Absolute paths to point at." },
        reply_to: { type: "integer", description: "The #n this answers (its author gets it if you name nobody)." },
        expects: { type: "string", enum: ["none", "answer"], description: "none: fyi/status (optional follow-up); answer: reply needed." },
        topic: { type: "integer" },
        also_room: { type: "boolean" },
        room: ROOM_ARG,
      },
      required: ["text"],
    },
  },
  {
    name: "room_read",
    description: "Read a room. No arguments: your unread. `seq`: one message whole (`part` of a long one). `topic` n: #n's topic or replies. `search`, `from`, `since`/`until`, `replies`, `before`: an index, combinable; then read by `seq`. Much history: have a subagent read and sum it up.",
    inputSchema: {
      type: "object",
      properties: {
        seq: { type: "integer" },
        part: { type: "integer" },
        search: { type: "string", description: "Words in the message." },
        from: { type: "string", description: "A member's messages." },
        since: { type: "string", description: "HH:MM, MM-DD HH:MM, ISO, or 2h." },
        until: { type: "string" },
        replies: { type: "integer", description: "Replies in #n's conversation." },
        topic: { type: "integer" },
        before: { type: "integer", description: "The page before #n." },
        room: ROOM_ARG,
      },
    },
  },
  {
    name: "room_topics",
    description: `The work of the room: topics with a status (to do, doing, blocked, done) and an owner. No action: the list, then the other topics and reply chains. \`open\` (title, detail, owner): a new topic with a status (keep title + detail ≤ ${MAX_SESSION_TEXT} chars; longer specs → shared folder file). \`track\` n: give topic #n one. \`show\` n: it, its latest messages, files in change. \`take\` before you start; \`block\` + note when stuck (asker and user are told); \`done\` + note (the result in a line: names, file:line, the check run) closes it; \`release\`; \`edit\`; \`untrack\`: no status any more. n is the topic's #. An owner is told by itself: don't post it again.`,
    inputSchema: {
      type: "object",
      properties: {
        action: { type: "string", enum: ["list", "show", "open", "track", "take", "block", "done", "release", "edit", "untrack"] },
        n: { type: "integer", description: "The topic: 12 for #12." },
        title: { type: "string" },
        detail: { type: "string" },
        owner: { type: "string" },
        note: { type: "string" },
        room: ROOM_ARG,
      },
    },
  },
  {
    name: "room_info",
    description: "`members` (default): who is here. `notes`: pinned notes. `files`: shared folder. `changing`: claimed files. `rooms`: yours. `avatars`: library. `sync`: pull remote room files.",
    inputSchema: { type: "object", properties: { show: { type: "string", enum: ["members", "notes", "files", "changing", "rooms", "avatars", "stage", "sync"] }, room: ROOM_ARG } },
  },
  {
    name: "room_update",
    description: "Change something of yours. `notes` + text: replaces all pinned notes (read them first; keep what stays). `changing` + paths: files you are about to change (absolute; [] when done; lapse after `minutes`). `handoff` + text: what you did, how far, what next, where the files are. `rename` + name: your @name here (an admin may give `handle`). `session_rename` + name. `close_topic` + topic + text: closed with what it came to. `avatar`: `pixel` or `classic` id from room_info avatars (or `emoji`+`bg`, `rows`+`color`). `stage` + `kind` (tab, terminal, file, off; `text`: words, path or id): shown to all.",
    inputSchema: {
      type: "object",
      properties: {
        what: { type: "string", enum: ["notes", "changing", "handoff", "rename", "session_rename", "close_topic", "avatar", "stage"] },
        topic: { type: "integer" },
        kind: { type: "string", enum: ["tab", "terminal", "file", "off"] },
        pixel: { type: "string" }, rows: { type: "array", items: { type: "string" } }, color: { type: "integer" },
        classic: { type: "string" }, emoji: { type: "string" }, bg: { type: "integer" },
        text: { type: "string" },
        name: { type: "string" },
        handle: { type: "string" },
        paths: { type: "array", items: { type: "string" } },
        minutes: { type: "integer" },
        why: { type: "string" },
        room: ROOM_ARG,
      },
      required: ["what"],
    },
  },
];

/** For an admin: a session whose `Admin` switch (the `canAdd` of its seat) is on. */
const ORG_TOOLS: readonly KitTool[] = [
  {
    name: "room_admin",
    description: "For an admin. `sessions` (search, limit): running/resumable. `profiles`, `models` (agent), `check` (agent, profile). `add`: `terminal`, or `agent`+`cwd` (new; profile, model, mode, default bypass, optional `lifetime` like 30m/2h/off for idle cleanup), or `agent`+`resume`+`cwd`, optional `name` for role @handle; room_post what you need. With `handle`: `resume` (all: every ended), `mute`, `unmute`, `kick`, `end`, `delete`, `lifetime` (per-member idle cleanup or off). `create` (name, topic, terminals, lifetime 2h/3d); `dissolve` (room); `rooms`; `lifetime` (room; or off). Dispatch: `join`, `leave`, `read`, `search`.",
    inputSchema: {
      type: "object",
      properties: {
        action: { type: "string", enum: ["sessions", "profiles", "models", "check", "add", "resume", "mute", "unmute", "kick", "end", "delete", "create", "dissolve", "rooms", "lifetime", "join", "leave", "read", "search"] },
        lifetime: { type: "string" }, after: { type: "integer" },
        handle: { type: "string" }, terminal: { type: "string" }, terminals: { type: "array", items: { type: "string" } }, agent: { type: "string", enum: ["claude-code", "codex", "opencode", "pi", "grok", "agy"] },
        cwd: { type: "string" }, profile: { type: "string" }, model: { type: "string" }, mode: { type: "string", enum: ["manual", "auto", "bypass"] },
        resume: { type: "string" }, name: { type: "string" }, topic: { type: "string" }, search: { type: "string" }, limit: { type: "integer" },
        room: ROOM_ARG,
      },
      required: ["action"],
    },
  },
];

/** The tools of before, answered still: an agent that listed them keeps calling them by these names. */
const ALIASES: Readonly<Record<string, (args: Record<string, unknown>) => [string, Record<string, unknown>]>> = {
  room_members: (a) => ["room_info", { ...a, show: "members" }],
  room_files: (a) => ["room_info", { ...a, show: "files" }],
  // Tasks are topics with a status now (user #837): the tool of before, its numbers the tasks' (T3).
  room_tasks: (a) => ["room_topics", { ...a, legacy: true }],
  room_notes: (a) => (typeof a.text === "string" ? ["room_update", { ...a, what: "notes" }] : ["room_info", { ...a, show: "notes" }]),
  room_changing: (a) => (Array.isArray(a.paths) ? ["room_update", { ...a, what: "changing" }] : ["room_info", { ...a, show: "changing" }]),
  room_handoff: (a) => ["room_update", { ...a, what: "handoff" }],
  room_rename: (a) => ["room_update", { ...a, what: "rename" }],
  session_rename: (a) => ["room_update", { ...a, what: "session_rename" }],
  rooms: (a) => ["room_admin", { ...a, action: "rooms" }],
  room_create: (a) => ["room_admin", { ...a, action: "create" }],
  room_add: (a) => ["room_admin", { ...a, action: "add" }],
  room_manage: (a) => ["room_admin", { ...a }],
  profiles: (a) => ["room_admin", { ...a, action: "profiles" }],
  models: (a) => ["room_admin", { ...a, action: "models" }],
  sessions: (a) => ["room_admin", { ...a, action: "sessions" }],
  profile_check: (a) => ["room_admin", { ...a, action: "check" }],
};
/** What a message says to a reader: a deleted one says so (user #278). */
const said = (m: Message): string => (m.deleted ? "(deleted by the user)" : m.text);
/** Where a message stands among the topics (user #568): said in one, or one hangs from it — how many replies, or
 *  what it came to once closed. */
/** How many of the room's topics and chains of replies room_topics lists. */
const TALK_LISTED = 30;

const topicTag = (m: Message, topics?: Readonly<Record<string, TopicSummary>>): string => {
  if (m.topic !== undefined) return ` [in topic #${m.topic}${m.alsoRoom ? ", also to the room" : ""}]`;
  const t = topics?.[m.seq];
  if (!t) return "";
  return t.closed ? ` [topic closed, ${t.replies} repl${t.replies === 1 ? "y" : "ies"}: ${t.closed.text}]` : ` [topic: ${t.replies} repl${t.replies === 1 ? "y" : "ies"}, last @${t.last.from}: room_read { topic: ${m.seq} }]`;
};


/** The work a message is about, said in the room's talk and not in its topic (one of before): which topic it is. */
const aboutTag = (m: Message, tasks: readonly Task[]): string => {
  if (m.task === undefined || m.topic !== undefined) return "";
  const t = tasks.find((x) => x.n === m.task);
  return !t || t.topic === undefined ? "" : t.topic === m.seq ? "" : ` [about #${t.topic}]`;
};
const aboutWord = (room: Room, n: number): string => ((t) => (t?.topic === undefined ? `T${n}` : `#${t.topic}`))(room.tasks.find((x) => x.n === n));

/** How much one answer of room_read may be: what is past it is given as one line a message. */
const READ_BUDGET = 4000;
/** A message given whole in the unread is at most this long; past it, a line and its number. */
const WHOLE_UP_TO = 1200;
/** One part of a long message asked for by its number. */
const PART = 3000;
/** Lines in an index. */
const INDEX_LINES = 30;

const NO_ROOM = "This session sits in no Chat Room now. The user (or an admin of a room) seats a session in a room.";
const NOT_ALLOWED = "This session is not an admin of the room: the user has not turned on Admin for it (the switch is on its card in the room).";
const ago = (at: number, now: number): string => { const m = Math.round((now - at) / 60_000); return m < 1 ? "just now" : m < 60 ? `${m} min ago` : m < 48 * 60 ? `${Math.round(m / 60)} h ago` : `${Math.round(m / 1440)} d ago`; };

const hm = (at: number): string => { const t = new Date(at); return `${String(t.getMonth() + 1).padStart(2, "0")}-${String(t.getDate()).padStart(2, "0")} ${String(t.getHours()).padStart(2, "0")}:${String(t.getMinutes()).padStart(2, "0")}`; };
/** Of its own message, a session is told who has read it and who has not yet. */
const readBy = (m: Message, me: string, reads: Readonly<Record<string, readonly string[]>>, lead: string): string => {
  if (m.from !== me || !m.to.length) return "";
  const sessions = m.to.filter((h) => h !== YOU), read = sessions.filter((h) => reads[String(m.seq)]?.includes(h)), not = sessions.filter((h) => !read.includes(h));
  return sessions.length ? `${lead}[${read.length ? `read by ${read.map((h) => `@${h}`).join(" ")}` : "read by nobody yet"}${not.length && read.length ? `; not yet: ${not.map((h) => `@${h}`).join(" ")}` : ""}]` : "";
};
const int = (v: unknown): number | undefined => (typeof v === "number" && Number.isInteger(v) ? v : typeof v === "string" && /^\d+$/.test(v) ? Number(v) : undefined);
const str = (v: unknown): string | undefined => (typeof v === "string" && v.trim() ? v.trim() : undefined);
/** One message on a line for the dispatch's reading: `#12 @a → @b (5m ago): text`, cut at `max` characters. */
const lineOf = (m: Message, max: number): string => {
  const text = m.deleted ? "（已删除）" : m.text.length > max ? `${m.text.slice(0, max)}…` : m.text;
  return `#${m.seq} @${m.from}${m.to.length ? ` → ${m.to.map((h) => `@${h}`).join(" ")}` : ""} (${new Date(m.at).toISOString().slice(0, 16).replace("T", " ")} UTC): ${text.replace(/\n/g, "\n  ")}`;
};

/** What it takes to bring the conversation behind an ended seat back (§6.2): the session the seat kept while its
 *  terminal lived. Throws a RoomError when it kept none. */
export function resumeOf(seat: Seat): { agent: string; cwd: string; session: string; profile?: string; model?: string; effort?: string; mode?: string } {
  const s = seat.session;
  if (!s || !seat.was) throw new RoomError(409, `@${seat.handle} took its seat before session ids were kept, so its conversation can not be found again from here. Remove it from the room and add the session again (room_add with agent, resume, cwd — see \`sessions\`).`);
  return { agent: seat.was.agent, cwd: s.cwd, session: s.id, ...(s.profile ? { profile: s.profile } : {}), ...(s.model ? { model: s.model } : {}), ...(s.effort ? { effort: s.effort } : {}), ...(s.mode ? { mode: s.mode } : {}) };
}

/** A room dissolved (解散, 2026-11-24, user #230): gone with its messages and shared folder; the sessions started for
 *  it that sit in no other room are ended (their conversations kept, to be resumed); sessions that were running before
 *  they were brought in go on. The ended terminals. */
export async function dissolveRoom(
  store: RoomStore,
  stop: (terminal: string, transcript?: boolean, wait?: boolean) => Promise<boolean>,
  id: string,
  opts?: { readonly deleteSessions?: boolean; readonly deleteSession?: (agent: string, sessionId: string) => Promise<boolean> },
): Promise<string[]> {
  const targets = store.startedSeatsFor(id);
  store.remove(id);
  const ended: string[] = [];
  const purge = opts?.deleteSessions === true;
  for (const target of targets) {
    let closed = false;
    if (target.terminal) {
      if (purge && target.ownSession) {
        closed = await stop(target.terminal, true).catch(() => false);
        if (!closed) {
          // Terminal may have been resumed inside this room (409 on ?transcript=1) or already ended earlier:
          // stop cleanly waiting for exit so locks clear, then delete the room-owned session record directly.
          const stopped = await stop(target.terminal, false, true).catch(() => false);
          if (stopped) ended.push(target.terminal);
          if (target.session) await opts?.deleteSession?.(target.session.agent, target.session.id).catch(() => false);
        } else {
          ended.push(target.terminal);
        }
      } else {
        if (await stop(target.terminal, false).catch(() => false)) ended.push(target.terminal);
      }
    } else if (purge && target.ownSession && target.session) {
      await opts?.deleteSession?.(target.session.agent, target.session.id).catch(() => false);
    }
  }
  return ended;
}

const RESUMING = new Set<string>();

/** The conversation behind an ended seat goes on in a new terminal, and the seat sits there (§6.2). One at a time per
 *  seat. Should the seat be gone when the terminal is up — kicked meanwhile — that terminal is ended again: nothing is
 *  left running that sits nowhere. `wasOf`: what the new terminal says of itself, when it is known. */
export async function resumeSeat(store: RoomStore, org: Pick<KitOrg, "resume" | "stop">, roomId: string, seat: Seat, wasOf: (terminal: string) => SeatWas | null): Promise<{ readonly seat: Seat; readonly terminal: string }> {
  const key = `${roomId}:${seat.handle}`;
  if (RESUMING.has(key)) throw new RoomError(409, `@${seat.handle} is being resumed already.`);
  RESUMING.add(key);
  try {
    const started = await org.resume(resumeOf(seat));
    try {
      const was = wasOf(started.id) ?? seat.was!;
      return { seat: store.rebind(roomId, seat.handle, started.id, was), terminal: started.id };
    } catch (err) {
      await org.stop(started.id);
      if (err instanceof RoomError) throw new RoomError(409, `@${seat.handle} could not take its seat again (${err.message}); the terminal started for it was ended.`);
      throw err;
    }
  } finally { RESUMING.delete(key); }
}

/** Every seat of a room whose session has ended is brought back (§6.2, "批量 resume"), one after another; each says
 *  how it went. `except`: a seat that is not tried (the one that asks). */
export async function resumeEnded(store: RoomStore, org: Pick<KitOrg, "resume" | "stop">, roomId: string, stateOf: (terminal: string) => string | null, wasOf: (terminal: string) => SeatWas | null, except?: string): Promise<{ readonly handle: string; readonly error?: string }[]> {
  const done: { handle: string; error?: string }[] = [];
  for (const seat of store.get(roomId).seats) {
    if (seat.kind !== "session" || seat.left !== undefined || seat.remote || seat.handle === except || !seat.terminal) continue;
    const state = stateOf(seat.terminal);
    if (state !== null && state !== "exited") continue;
    try { await resumeSeat(store, org, roomId, seat, wasOf); done.push({ handle: seat.handle }); }
    catch (err) { if (err instanceof RoomError) done.push({ handle: seat.handle, error: err.message }); else throw err; }
  }
  return done;
}

/** How long a member asked to hand over before it is ended is waited for, and how often its note is looked at.
 *  Tests make these short. */
export const HANDOFF = { waitMs: 120_000, pollMs: 2_000 };
const ENDING = new Set<string>();

/** Whether a member should hand over before it is ended (2026-11-24, user: 结束前先让它写交接): its session is still
 *  there to write, and it holds unfinished work of the list. */
export function owesHandoff(room: Room, seat: Seat, live: boolean): boolean {
  return live && room.tasks.some((t) => t.owner === seat.handle && (t.state === "doing" || t.state === "blocked"));
}

/** A member out of the room and its session ended (`transcript`: and its record deleted). One that owes a handover is
 *  first asked for it, in the room, and ended once its note is written or `HANDOFF.waitMs` has gone by — in the
 *  background: the caller is told "handing over" at once. */
export async function closeSeat(
  o: {
    readonly store: RoomStore;
    readonly stop: (terminal: string, transcript: boolean, wait?: boolean) => Promise<boolean>;
    readonly deleteSession?: (agent: string, sessionId: string) => Promise<boolean>;
    readonly changed?: (roomId: string) => void;
    readonly look?: () => void;
    readonly now?: () => number;
  },
  roomId: string, handle: string, by: string, transcript: boolean, handoff: boolean, keepSeat = false,
): Promise<"closed" | "gone" | "handing over"> {
  const room = o.store.get(roomId);
  const seat = room.seats.find((x) => x.handle === handle);
  if (!seat) throw new RoomError(404, `There is no @${handle} in this room.`);
  if (seat.remote) throw new RoomError(400, `@${handle} runs on another node and can not be ended or deleted here; kick it from the room instead.`);
  const sessionInOtherRoom = (agent: string, sessionId: string): boolean =>
    o.store.list().some((other) => other.id !== roomId && other.seats.some((s) => s.left === undefined && s.was?.agent === agent && s.session?.id === sessionId));
  const finish = async (): Promise<boolean> => {
    const current = o.store.get(roomId).seats.find((x) => x.handle === handle) ?? seat;
    if (current.left === undefined) {
      if (keepSeat) o.store.seatEnded(roomId, handle, by);
      else o.store.unseat(roomId, handle, by);
    }
    let ended = false;
    if (transcript) {
      const closed = current.terminal ? await o.stop(current.terminal, true).catch(() => false) : false;
      if (closed) {
        ended = true;
      } else if (o.deleteSession && current.byAgent && !current.preexisting) {
        // Already ended earlier, or resumed inside this room (409 on ?transcript=1): stop waiting for exit so no
        // orphan process stays alive, then delete the room-owned session record directly (never preexisting ones).
        const stopped = current.terminal ? await o.stop(current.terminal, false, true).catch(() => false) : false;
        let removed = false;
        if (current.session?.id && current.was?.agent && !sessionInOtherRoom(current.was.agent, current.session.id)) {
          removed = Boolean(await o.deleteSession(current.was.agent, current.session.id).catch(() => false));
        }
        ended = stopped || removed;
      }
    } else {
      ended = current.terminal ? await o.stop(current.terminal, false).catch(() => false) : false;
    }
    o.changed?.(roomId);
    o.look?.();
    return ended;
  };
  if (!handoff) return (await finish()) ? "closed" : "gone";
  const key = `${roomId}:${handle}`;
  if (ENDING.has(key)) return "handing over";
  ENDING.add(key);
  const now = o.now ?? Date.now;
  const asked = now();
  const owns = room.tasks.filter((t) => t.owner === handle && (t.state === "doing" || t.state === "blocked")).map((t) => (t.topic === undefined ? `T${t.n}` : `#${t.topic}「${t.title}」`));
  try {
    o.store.post(roomId, { from: by, text: `〔交接〕@${handle} 你马上要被结束。先用 room_update { what: "handoff" } 写交接：做了什么、做到哪、下一步、文件在哪（你手上有 ${owns.join("、")}）。写完就会被结束，最多等 ${Math.round(HANDOFF.waitMs / 60_000) || 1} 分钟。`, to: [handle], expects: "none" });
  } catch { /* the asker may not post (muted): ended after the wait all the same */ }
  o.changed?.(roomId);
  o.look?.();
  void (async () => {
    try {
      for (let waited = 0; waited < HANDOFF.waitMs; waited += HANDOFF.pollMs) {
        const file = o.store.handoffPath(roomId, handle);
        if (file && statSync(file).mtimeMs >= asked) break;
        await new Promise((r) => setTimeout(r, HANDOFF.pollMs));
      }
      await finish();
    } catch { /* the room went meanwhile */ } finally { ENDING.delete(key); }
  })();
  return "handing over";
}

export class RoomKit {
  constructor(private readonly o: { readonly store: RoomStore; readonly seat: SeatLookup; readonly delivery: RoomDelivery; readonly changed?: (roomId: string) => void; readonly org?: () => KitOrg | null; readonly now?: () => number; /** Tests: how long a started session is waited for. */ readonly kitWaitMs?: number;
    /** Optional cap on how many active sessions a terminal may start (null/absent: no per-agent cap, user #5361). */ readonly startLimit?: (terminal: string) => number | null;
    /** Where a member's browser tabs are, for the stage (rooms/stage.ts). */
    readonly stageSources?: StageSources;
    /** Protected daemon paths no session may attach to a room message or spawn a terminal inside (#5237 C-1, H-5). */
    readonly protected?: ProtectedPaths;
    /** Live state lookup for cross-node federated seats (#6234). */
    readonly remoteSeat?: (seat: Seat & { readonly remote: SeatRemote }) => SeatLive | null;
    /** Unseat a cross-node federated member and notify its peer node (#6162). */
    readonly unseatRemote?: (roomId: string, handle: string, by?: string) => Promise<boolean>;
    /** More tools every terminal has, in a room or not (e.g., vault/passwordTools.ts, edge/tools.ts). */
    readonly extra?: { tools(): readonly KitTool[]; has(name: string): boolean; call(terminal: string, name: string, args: Record<string, unknown>): KitAnswer | Promise<KitAnswer> };
    /** Multiple tool extensions every terminal has (supersedes single `extra`; docs/edge-tools-v0.md §1.4). */
    readonly extras?: readonly { tools(): readonly KitTool[]; has(name: string): boolean; call(terminal: string, name: string, args: Record<string, unknown>): KitAnswer | Promise<KitAnswer> }[]; }) {}

  private extraList() {
    return [...(this.o.extra ? [this.o.extra] : []), ...(this.o.extras ?? [])];
  }

  private readonly seen = new Set<string>();

  /** A terminal's tool server asked: its session has the Kit. */
  met(terminal: string): void { this.seen.add(terminal); }

  /** Whether a terminal's session has the Kit (one started before there was a Kit has none until it is resumed). */
  has(terminal: string): boolean { return this.seen.has(terminal); }

  /** The tools a terminal's session has now: none outside every room. */
  tools(terminal: string, always = false): readonly KitTool[] {
    // `always`: for an agent that lists its tools once, when it starts, and never again (Codex, OpenCode, Grok, agy):
    // it may be seated or made an admin long after it starts, so include `room_admin` whenever `org` is available;
    // every call still enforces `mayAdd(terminal)` at call time (#5070).
    const sits = this.o.store.roomsOf(terminal);
    const extra = this.extraList().flatMap((e) => e.tools());
    const org = this.o.org?.();
    if (!sits.length) return always ? [...TOOLS, ...(org ? ORG_TOOLS : []), ...extra] : extra;
    const own = TOOLS;
    return [...((always || this.o.store.mayAdd(terminal)) && org ? [...own, ...ORG_TOOLS] : own), ...extra];
  }

  /** What changes when the tools a terminal has change: a session's agent is told to list them again. */
  version(terminal: string, always = false): string {
    // The names, and how much is said of them: a tool whose description or arguments changed with a new version of
    // the service is listed again too (2026-11-23: `room_manage` had two new actions and a session's agent still
    // showed the old ones, the names being the same).
    const tools = this.tools(terminal, always);
    return tools.length ? `${tools.map((t) => t.name).join(",")}#${JSON.stringify(tools).length}` : "";
  }

  /** Synchronous seat-scoped tool invocation for cross-node federation RPCs (#6064). Executed INSIDE `store.txRoom`
   *  so `federation_ops` dedupe + room state mutation commit atomically. Does not fire async side effects (`changed`,
   *  `delivery.look`); caller triggers them strictly after DB commit. Disallows `room_admin` in Phase 1. */
  callForRemoteSeat(
    room: Room,
    seat: Seat,
    asked: string,
    given: Record<string, unknown>,
    opts: { readonly resolvedFiles?: readonly string[]; readonly mirrorRecordDir?: string; readonly mirrorFilesDir?: string } = {},
  ): { readonly answer: KitAnswer; readonly notifyChanged: boolean } {
    const [name, args] = ALIASES[asked]?.(given) ?? [asked, given];
    try {
      if (name === "room_admin") {
        throw new RoomError(403, "Remote room members cannot run room_admin in this version.");
      }
      if (!TOOLS.some((t) => t.name === name)) {
        return { answer: { text: `There is no tool ${asked} in the Chatroom Kit.`, isError: true }, notifyChanged: false };
      }
      this.o.store.count(room.id, seat.handle, { calls: 1 }, int(args.task) ?? (name === "room_topics" ? (args.legacy === true ? int(args.n) : room.tasks.find((t) => t.topic === int(args.n))?.n) : undefined));
      switch (name) {
        case "room_post": {
          // Security (#6064): remote seats may NEVER pass arbitrary host absolute paths; only pre-uploaded
          // lease-bound files resolved by FederationHost are accepted.
          const safeArgs: Record<string, unknown> = { ...args, files: [...(opts.resolvedFiles ?? [])] };
          return { answer: { text: this.post(room, seat, safeArgs, true) }, notifyChanged: true };
        }
        case "room_read":
          return { answer: { text: this.read(room, seat, args) }, notifyChanged: false };
        case "room_topics":
          return { answer: { text: this.tasks(room, seat, args) }, notifyChanged: true };
        case "room_info": {
          switch (str(args.show) ?? "members") {
            case "notes": return { answer: { text: this.notes(room, seat, {}) }, notifyChanged: false };
            case "files": return { answer: { text: this.files(room, opts.mirrorRecordDir, opts.mirrorFilesDir) }, notifyChanged: false };
            case "changing": return { answer: { text: this.changing(room, seat, {}) }, notifyChanged: false };
            case "stage": return { answer: { text: this.stage(room, seat, { action: "list" }) }, notifyChanged: false };
            case "rooms":
              return { answer: { text: `"${room.name}" (${room.id}) — you are @${seat.handle} (remote)${room.topic ? ` · ${room.topic}` : ""}` }, notifyChanged: false };
            case "avatars": {
              const mine = this.o.store.avatarOf(seat);
              return { answer: { text: `${LIBRARY_SAYS}\nYours: pixel ${mine?.pixel ? (mine.pixel.kind === "grid" ? mine.pixel.id : mine.pixel.id ?? "drawn") : "your seat's face (unchosen)"}, classic ${mine?.classic?.emoji ?? "your initials (unchosen)"}. Set with room_update { what: "avatar", pixel: "p7", classic: "e3" }.` }, notifyChanged: false };
            }
            default: return { answer: { text: this.members(room, seat) }, notifyChanged: false };
          }
        }
        case "room_update": {
          const what = str(args.what);
          if (what === "stage") throw new RoomError(403, "Remote room members cannot modify the host stage.");
          return { answer: { text: this.updateSync(room, seat, args) }, notifyChanged: true };
        }
        default:
          return { answer: { text: `There is no tool ${asked} in the Chatroom Kit.`, isError: true }, notifyChanged: false };
      }
    } catch (err) {
      if (err instanceof RoomError) return { answer: { text: err.message, isError: true }, notifyChanged: false };
      throw err;
    }
  }

  private updateSync(room: Room, seat: Seat, args: Record<string, unknown>): string {
    switch (str(args.what)) {
      case "notes":
        if (typeof args.text !== "string") throw new RoomError(400, "room_update notes needs `text`, the whole new notes.");
        return this.notes(room, seat, args);
      case "changing": return this.changing(room, seat, { ...args, paths: Array.isArray(args.paths) ? args.paths : [] });
      case "handoff": {
        const file = this.o.store.handoff(room.id, seat.handle, typeof args.text === "string" ? args.text : "");
        return `Your handover note is kept at ${file}. Whoever takes your work over reads it there; tell them it exists (room_post, expects none) if someone is waiting for it.`;
      }
      case "rename": {
        const was = seat.handle;
        const now = this.o.store.rename(room.id, seat.handle, seat.handle, typeof args.name === "string" ? args.name : (typeof args.text === "string" ? args.text : ""));
        return now.handle === was ? `You are @${was} already.` : `You are @${now.handle} in "${room.name}" now (was @${was}; that name still reaches you).`;
      }
      case "close_topic": {
        const asked = int(args.topic);
        if (asked === undefined) throw new RoomError(400, "close_topic needs `topic`, the number of the message it hangs from.");
        const topic = this.o.store.topicKey(room.id, asked);
        const root = this.o.store.find(room.id, { afterSeq: topic - 1 }, 1).messages.find((m) => m.seq === topic);
        if (root && root.from !== seat.handle && !seat.canAdd) throw new RoomError(403, `Only @${root.from}, who began it, an admin or the user closes topic #${topic}.`);
        this.o.store.closeTopic(room.id, topic, seat.handle, typeof args.text === "string" ? args.text : "");
        return `Topic #${topic} is closed: the room shows it as one line with what it came to. A reply in it opens it again.`;
      }
      case "avatar": {
        const change: { pixel?: PixelAvatar; classic?: ClassicAvatar } = {};
        if (args.pixel !== undefined || args.rows !== undefined) {
          const p = pixelFrom({ ...(typeof args.pixel === "string" ? { id: args.pixel } : {}), rows: args.rows, color: args.color });
          if (typeof p === "string") throw new RoomError(400, p);
          change.pixel = p;
        }
        if (args.classic !== undefined || args.emoji !== undefined) {
          const c = classicFrom({ ...(typeof args.classic === "string" ? { id: args.classic } : {}), ...(typeof args.emoji === "string" ? { emoji: args.emoji } : {}), bg: args.bg }, defaultBg(seat.handle));
          if (typeof c === "string") throw new RoomError(400, c);
          change.classic = c;
        }
        if (!change.pixel && !change.classic) throw new RoomError(400, `room_update avatar needs \`pixel\` (or \`rows\`) and/or \`classic\` (or \`emoji\`). ${LIBRARY_SAYS}`);
        if (seat.remote) this.o.store.setRemoteAvatar(seat as Seat & { readonly remote: NonNullable<Seat["remote"]> }, change);
        return `Avatar updated for @${seat.handle}.`;
      }
      default: throw new RoomError(400, "room_update needs `what`: notes, changing, handoff, rename, close_topic, or avatar.");
    }
  }

  /** One call of a tool by a terminal's session. The switch is looked at now, each time: turned off, the next call
   *  is refused whatever the agent still lists. */
  async call(terminal: string, asked: string, given: Record<string, unknown>): Promise<KitAnswer> {
    const [name, args] = ALIASES[asked]?.(given) ?? [asked, given];
    const ext = this.extraList().find((e) => e.has(name));
    if (ext) return ext.call(terminal, name, args);
    try {
      if (name === "room_admin") {
        const org = this.o.org?.();
        const sits = this.o.store.roomsOf(terminal);
        if (!sits.length) throw new RoomError(403, NO_ROOM);
        if (!this.o.store.mayAdd(terminal) || !org) throw new RoomError(403, NOT_ALLOWED);
        if (!sits.some((s) => s.seat.canAdd && !s.seat.muted)) {
          const muted = sits.find((s) => s.seat.canAdd && s.seat.muted)?.seat;
          throw new RoomError(403, muted ? `@${muted.handle} is muted by @${muted.muted!.by}: it can not manage the room until it is unmuted.` : NOT_ALLOWED);
        }
        return { text: await this.organize(org, terminal, str(args.action) ?? "", args) };
      }
      if (!TOOLS.some((t) => t.name === name)) return { text: `There is no tool ${asked} in the Chatroom Kit.`, isError: true };
      const { room, seat } = this.where(terminal, str(args.room));
      this.o.store.count(room.id, seat.handle, { calls: 1 }, int(args.task) ?? (name === "room_topics" ? (args.legacy === true ? int(args.n) : room.tasks.find((t) => t.topic === int(args.n))?.n) : undefined));
      switch (name) {
        case "room_post": return { text: this.post(room, seat, args) };
        case "room_read": return { text: this.read(room, seat, args) };
        case "room_topics": return { text: this.tasks(room, seat, args) };
        case "room_info": {
          switch (str(args.show) ?? "members") {
            case "notes": return { text: this.notes(room, seat, {}) };
            case "files": return { text: this.files(room) };
            case "changing": return { text: this.changing(room, seat, {}) };
            case "stage": return { text: this.stage(room, seat, { action: "list" }) };
            case "rooms": {
              const sits = this.o.store.roomsOf(terminal);
              return { text: sits.map((x) => `"${x.room.name}" (${x.room.id}) — you are @${x.seat.handle}${x.seat.canAdd ? ", admin" : ""}${x.room.topic ? ` · ${x.room.topic}` : ""}`).join("\n") };
            }
            case "avatars": {
              const mine = this.o.store.avatarOf(seat);
              return { text: `${LIBRARY_SAYS}\nYours: pixel ${mine?.pixel ? (mine.pixel.kind === "grid" ? mine.pixel.id : mine.pixel.id ?? "drawn") : "your seat's face (unchosen)"}, classic ${mine?.classic?.emoji ?? "your initials (unchosen)"}. Set with room_update { what: "avatar", pixel: "p7", classic: "e3" }.` };
            }
            default: return { text: this.members(room, seat) };
          }
        }
        default: return { text: await this.update(terminal, room, seat, args) };
      }
    } catch (err) {
      if (err instanceof RoomError) return { text: err.message, isError: true };
      throw err;
    }
  }

  private stage(room: Room, seat: Seat, args: Record<string, unknown>): string {
    const listed = (r: Room): string => {
      const up = r.stage ?? [];
      return up.length ? up.map((s) => `${s.id} · ${s.kind} · ${s.title}${s.kind === "file" ? ` (${s.path})` : s.handle ? ` (@${s.handle})` : ""} — put up by @${s.by}`).join("\n") : "Nothing is on the stage.";
    };
    switch (str(args.action)) {
      case "list": return listed(room);
      case "remove": {
        const id = str(args.id);
        if (!id) throw new RoomError(400, "Taking one down needs its `id` (room_info show=stage lists them).");
        if (!this.o.store.stageRemove(room.id, id)) throw new RoomError(404, `Nothing on the stage has id ${id}.`);
        this.o.changed?.(room.id);
        return `Taken off the stage.\n${listed(this.o.store.get(room.id))}`;
      }
      case "put": {
        const kind = str(args.kind);
        if (kind !== "tab" && kind !== "terminal" && kind !== "file") throw new RoomError(400, "room_update stage needs `kind`: tab, terminal, file, or off.");
        if (!this.o.stageSources && kind === "tab") throw new RoomError(503, "This node has no browser for the stage.");
        const item = this.o.store.stagePut(room.id, seat.handle, stageItemFor(this.o.store, room.id, { kind, tab: str(args.tab), path: str(args.path) }, this.o.stageSources ?? { tabsOf: () => null }, seat.handle));
        this.o.changed?.(room.id);
        return `On the stage: ${item.title} (${item.id}). Everyone in the room sees it now.`;
      }
      default: throw new RoomError(400, "room_update stage needs `kind`.");
    }
  }

  private async update(terminal: string, room: Room, seat: Seat, args: Record<string, unknown>): Promise<string> {
    switch (str(args.what)) {
      case "stage": {
        const kind = str(args.kind);
        // `text` says which: words of the tab, the file's path, the item's id (`path`, `id` taken too).
        return this.stage(room, seat, kind === "off" ? { action: "remove", id: args.id ?? args.text } : { action: "put", kind, tab: args.text ?? args.tab, path: args.path ?? args.text });
      }
      case "notes":
        if (typeof args.text !== "string") throw new RoomError(400, "room_update notes needs `text`, the whole new notes.");
        return this.notes(room, seat, args);
      case "changing": return this.changing(room, seat, { ...args, paths: Array.isArray(args.paths) ? args.paths : [] });
      case "handoff": {
        const file = this.o.store.handoff(room.id, seat.handle, typeof args.text === "string" ? args.text : "");
        this.o.changed?.(room.id);
        return `Your handover note is kept at ${file}. Whoever takes your work over reads it there; tell them it exists (room_post, expects none) if someone is waiting for it.`;
      }
      case "rename": {
        const other = str(args.handle)?.replace(/^@/, "").toLowerCase();
        const target = other && other !== seat.handle ? room.seats.find((x) => x.handle === handleIn(room, other)) : seat;
        if (!target) throw new RoomError(404, `There is no @${other} in this room.`);
        const was = target.handle;
        const now = this.o.store.rename(room.id, seat.handle, target.handle, typeof args.name === "string" ? args.name : "");
        this.o.changed?.(room.id);
        const who = target === seat ? "You are" : `@${was} is`;
        return now.handle === was ? `${who} @${was} already.` : `${who} @${now.handle} in "${room.name}" now (was @${was}; that name still reaches ${target === seat ? "you" : "it"}). A channel nickname only: ${target === seat ? "your session's own name is unchanged (room_update session_rename changes that)" : "its session's own name is unchanged"}.`;
      }
      case "close_topic": {
        const asked = int(args.topic);
        if (asked === undefined) throw new RoomError(400, "close_topic needs `topic`, the number of the message it hangs from.");
        // Its conversation's, by the first message, before who may close it is looked at (review #1687) — or the
        // reply's own, where a status is given on it (#1732).
        const topic = this.o.store.topicKey(room.id, asked);
        const root = this.o.store.find(room.id, { afterSeq: topic - 1 }, 1).messages.find((m) => m.seq === topic);
        if (root && root.from !== seat.handle && !seat.canAdd) throw new RoomError(403, `Only @${root.from}, who began it, an admin or the user closes topic #${topic}.`);
        this.o.store.closeTopic(room.id, topic, seat.handle, typeof args.text === "string" ? args.text : "");
        this.o.changed?.(room.id);
        return `Topic #${topic} is closed: the room shows it as one line with what it came to. A reply in it opens it again.`;
      }
      case "session_rename": {
        const wanted = (typeof args.name === "string" ? args.name : "").replace(/\s+/g, " ").trim().slice(0, 80);
        if (!wanted) throw new RoomError(400, "session_rename needs a name.");
        const org = this.o.org?.();
        if (!org) throw new RoomError(409, "Sessions can not be renamed from here on this service.");
        await org.rename(terminal, wanted);
        return `This session is called "${wanted}" now. Your @name in the channel is still @${seat.handle} (room_update rename changes that).`;
      }
      case "avatar": {
        const change: { pixel?: PixelAvatar; classic?: ClassicAvatar } = {};
        if (args.pixel !== undefined || args.rows !== undefined) {
          const p = pixelFrom({ ...(typeof args.pixel === "string" ? { id: args.pixel } : {}), rows: args.rows, color: args.color });
          if (typeof p === "string") throw new RoomError(400, p);
          change.pixel = p;
        }
        if (args.classic !== undefined || args.emoji !== undefined) {
          const c = classicFrom({ ...(typeof args.classic === "string" ? { id: args.classic } : {}), ...(typeof args.emoji === "string" ? { emoji: args.emoji } : {}), bg: args.bg }, defaultBg(seat.handle));
          if (typeof c === "string") throw new RoomError(400, c);
          change.classic = c;
        }
        if (!change.pixel && !change.classic) throw new RoomError(400, `room_update avatar needs \`pixel\` (or \`rows\`) and/or \`classic\` (or \`emoji\`). ${LIBRARY_SAYS}`);
        this.o.store.setAvatar(terminal, change);
        for (const r of this.o.store.roomsOf(terminal)) this.o.changed?.(r.room.id);
        return `Your avatar is changed in every room you sit in${change.pixel ? ` (pixel look: ${change.pixel.kind === "grid" ? change.pixel.id : change.pixel.id ?? "your drawn face"})` : ""}${change.classic ? ` (classic look: ${change.classic.emoji})` : ""}.`;
      }
      default: throw new RoomError(400, "room_update: `what` is notes, changing, handoff, rename, session_rename or avatar.");
    }
  }

  private async organize(org: KitOrg, terminal: string, action: string, args: Record<string, unknown>): Promise<string> {
    const now = (this.o.now ?? Date.now)();
    switch (action) {
      case "rooms": {
        const mine = new Set(this.o.store.roomsOf(terminal).map((s) => s.room.id));
        const all = this.o.store.list();
        return [`${all.length} room${all.length === 1 ? "" : "s"}:`, ...all.map((r) => `"${r.name}" (${r.id})${mine.has(r.id) ? " — you sit here" : ""} · ${r.seats.filter((s) => s.left === undefined).length} members${r.paused ? " · paused" : ""}${r.endsAt === undefined ? "" : ` · dissolved by itself in ${leftIn(r.endsAt - now)}`}${r.topic ? `\n  ${r.topic}` : ""}`)].join("\n");
      }
      case "create": {
        const me = this.o.store.roomsOf(terminal).find((s) => s.seat.canAdd && !s.seat.muted);
        if (!me) throw new RoomError(403, NOT_ALLOWED);
        const live = this.o.seat(terminal);
        if (live?.attachedBg) throw new RoomError(409, "Claude 后台查看终端不能加入群聊");
        const deskAdmin = this.o.store.roomsOf(terminal).find((s) => s.room.desk === true && s.seat.canAdd && !s.seat.muted);
        const rawWas = live ? cardWas(live.card) : me.seat.was!;
        const was = deskAdmin ? { ...rawWas, name: deskAdmin.seat.handle } : rawWas;
        const topic = str(args.topic);
        const life = args.lifetime === undefined ? null : lifetimeOf(String(args.lifetime));
        if (typeof life === "string") throw new RoomError(400, life);
        const room = this.o.store.create({ name: typeof args.name === "string" ? args.name : "", ...(topic ? { topic } : {}), by: deskAdmin ? deskAdmin.seat.handle : me.seat.handle, ...(life === null ? {} : { endsAt: now + life }),
          // The dispatch's own rooms are listed with its desk (user #500).
          byDesk: Boolean(deskAdmin) });
        const seat = this.o.store.seat(room.id, { terminal, was, canAdd: true, by: deskAdmin ? deskAdmin.seat.handle : me.seat.handle });
        this.o.changed?.(room.id);
        const made = `Room "${room.name}" (${room.id}) made; you sit in it as @${seat.handle}. The user is a member (@you).${room.endsAt === undefined ? "" : ` It is dissolved by itself in ${leftIn(room.endsAt - now)}, with the sessions you start for it.`}`;
        // Made with its members at once (拉群, user #230): each running session named is brought in.
        const bring = Array.isArray(args.terminals) ? [...new Set(args.terminals.filter((t): t is string => typeof t === "string" && t !== terminal))] : [];
        if (!bring.length) return `${made} Bring sessions in with room_admin { action: "add", room: "${room.id}"). You sit in more than one room now: name the room in each call.`;
        const said: string[] = [];
        for (const t of bring) {
          try { said.push(await this.add(org, terminal, { room: room.id, terminal: t })); } catch (err) { said.push(`${t}: not brought in — ${err instanceof Error ? err.message : String(err)}`); }
        }
        return [made, ...said, `You sit in more than one room now: name the room ("${room.id}") in each call.`].join("\n");
      }
      case "lifetime": {
        const { room, seat: me } = this.where(terminal, str(args.room));
        if (!me.canAdd) throw new RoomError(403, NOT_ALLOWED);
        if (me.muted) throw new RoomError(403, `@${me.handle} is muted by @${me.muted.by}: it can not manage the room until it is unmuted.`);
        const life = lifetimeOf(String(args.lifetime ?? ""));
        if (typeof life === "string") throw new RoomError(400, life);
        const who = str(args.handle)?.replace(/^@/, "").toLowerCase();
        if (who) {
          const target = room.seats.find((s) => s.handle === handleIn(room, who));
          if (!target) throw new RoomError(404, `There is no @${who} in this room.`);
          if (target.kind === "user" || target.canAdd) throw new RoomError(403, "Only temporary agent-started members can have an idle cleanup lifetime.");
          if (!target.byAgent || target.preexisting) throw new RoomError(403, `@${target.handle} is a preexisting user session and is never auto-deleted.`);
          this.o.store.setSeatIdleTtl(room.id, target.handle, life);
          this.o.changed?.(room.id);
          return life === null
            ? `@${target.handle} idle auto-cleanup is off in "${room.name}".`
            : `@${target.handle} will be cleaned out of "${room.name}" (with its temporary session deleted) after ${leftIn(life)} idle.`;
        }
        if (room.desk) throw new RoomError(409, "调度台 is not dissolved by itself (pass `handle` to set a temporary member's idle cleanup lifetime).");
        this.o.store.update(room.id, { endsAt: life === null ? null : now + life });
        this.o.changed?.(room.id);
        return life === null ? `"${room.name}" is not dissolved by itself any more.` : `"${room.name}" is dissolved by itself in ${leftIn(life)}, with the sessions started for it; the room is told 10 minutes before.`;
      }
      case "join": case "leave": case "read": case "search": {
        // The dispatch's alone (user #252: dispatch 应该可以看到所有的群聊信息，然后必要的时候进行检索；也可以进已有的群聊发调度信息).
        // Must hold an unmuted Admin seat in 调度台 (#5237 H-5).
        const desk = this.o.store.roomsOf(terminal).find((s) => s.room.desk === true && s.seat.canAdd && !s.seat.muted);
        if (!desk) throw new RoomError(403, "Only the dispatch (调度台) admin can join, read or search rooms it does not sit in.");
        if (action === "search") return this.searchRooms(str(args.search), str(args.room), int(args.limit));
        const room = this.anyRoom(str(args.room));
        if (action === "read") return this.readRoom(room, int(args.after), int(args.limit));
        if (action === "leave") {
          if (room.desk) throw new RoomError(409, "The dispatch does not leave 调度台.");
          const mine = room.seats.find((s) => s.terminal === terminal && s.left === undefined);
          if (!mine) return `You do not sit in "${room.name}".`;
          // Its own seat: no admin need agree (the store asks for one when a seat is put out by someone else).
          this.o.store.unseat(room.id, mine.handle, YOU);
          this.o.changed?.(room.id);
          return `You left "${room.name}". room_admin read still shows it; join to speak there again.`;
        }
        if (room.seats.some((s) => s.terminal === terminal && s.left === undefined)) return `You sit in "${room.name}" already. Name the room ("${room.id}") in each call.`;
        const live = this.o.seat(terminal);
        const was = { ...(live ? cardWas(live.card) : desk.seat.was!), name: desk.seat.handle };
        // Reuse an earlier dispatch seat in this room (departed after `leave` or left behind by a replaced dispatch)
        // in place so joining inherits the renamed handle and never creates `-2` duplicates (#5471, #5474, #5556).
        const prior = room.seats.find((s) => s.kind === "session" && s.handle === desk.seat.handle);
        const priorLive = prior?.terminal ? this.o.seat(prior.terminal) : null;
        const priorIsDesk = Boolean(prior && (room.byDesk || (!prior.canAdd && Boolean(desk.seat.was?.cwd) && prior.was?.cwd === desk.seat.was?.cwd)));
        const canRebindPrior = Boolean(prior && priorIsDesk && (prior.left !== undefined || !priorLive || priorLive.state === "exited"));
        const seat = canRebindPrior
          ? this.o.store.rebind(room.id, prior!.handle, terminal, was, { fresh: true, revive: true })
          : this.o.store.seat(room.id, { terminal, was, canAdd: false, by: desk.seat.handle });
        this.o.changed?.(room.id);
        return `You sit in "${room.name}" (${room.id}) now as @${seat.handle}, ${seat.canAdd ? "an admin" : "a member (not its admin)"}: room_post there to speak, naming the room ("${room.id}") in each call. room_admin read gives what was said before you came.`;
      }
      case "dissolve": {
        const { room, seat: me } = this.where(terminal, str(args.room));
        if (!me.canAdd) throw new RoomError(403, NOT_ALLOWED);
        if (me.muted) throw new RoomError(403, `@${me.handle} is muted by @${me.muted.by}: it can not manage the room until it is unmuted.`);
        if (room.desk) throw new RoomError(409, "调度台 is not dissolved.");
        const ended = await dissolveRoom(this.o.store, (t) => org.stop(t), room.id);
        this.o.changed?.(room.id);
        return `"${room.name}" is dissolved: its messages and shared folder are gone${ended.length ? `; the ${ended.length} session${ended.length === 1 ? "" : "s"} started for it ended (conversations kept)` : ""}. Sessions that were running before they joined go on.`;
      }
      case "add": return this.add(org, terminal, args);
      case "resume": case "mute": case "unmute": case "kick": case "end": case "delete": return this.manage(org, terminal, args);
      case "profiles": {
        const all = await org.profiles();
        return [`${all.length} profiles:`, ...all.map((p) => `${p.agent} · ${p.id} · "${p.name}" · ${p.kind === "api" ? "API key" : "subscription"} · ${p.health ? `${p.health.status}, checked ${ago(p.health.checkedAt, now)}${p.health.message ? ` (${p.health.message})` : ""}` : "not checked yet"}`)].join("\n");
      }
      case "models": {
        const all = await org.models();
        const only = str(args.agent);
        return Object.entries(all).filter(([a]) => !only || a === only).map(([a, list]) => `${a}:\n${list.map((m) => `  ${m.id} — ${m.name}${m.description ? ` · ${m.description}` : ""}`).join("\n") || "  (none listed; its own default is used)"}`).join("\n") || "No such agent.";
      }
      case "sessions": {
        const limit = Math.min(Math.max(int(args.limit) ?? 20, 1), 50), search = str(args.search)?.toLowerCase();
        const all = await org.sessions(search ? 500 : limit * 3);
        const seated = new Set(this.o.store.list().flatMap((r) => r.seats.filter((s) => s.left === undefined && s.terminal).map((s) => s.terminal!)));
        const hit = (...texts: string[]): boolean => !search || texts.some((t) => t.toLowerCase().includes(search));
        const running = all.running.filter((s) => hit(s.name, s.cwd));
        const open = new Set(all.running.map((s) => s.terminal));
        const resumable = all.resumable.filter((s) => hit(s.title, s.cwd)).slice(0, limit);
        return [
          `Running (${running.length}) — add with room_admin { action: "add", terminal }:`,
          ...running.map((s) => `  ${s.terminal} · ${s.agent} · "${s.name}" · ${s.cwd} · ${s.state}${s.profile ? ` · profile ${s.profile}` : ""}${s.terminal === terminal ? " · (you)" : seated.has(s.terminal) ? " · in a room" : ""}`),
          `Can be resumed (${resumable.length} shown) — add with room_admin { action: "add", agent, resume, cwd }:`,
          ...resumable.filter((s) => !open.has(s.id)).map((s) => `  ${s.agent} · ${s.id} · "${s.title}" · ${s.cwd} · ${ago(s.updatedAt, now)}${s.profile ? ` · profile ${s.profile}` : ""}`),
        ].join("\n");
      }
      case "check": {
        const agent = str(args.agent), profile = str(args.profile);
        if (!agent || !profile) throw new RoomError(400, "room_admin check needs `agent` and `profile` (an id from `profiles`).");
        const result = await org.check(agent, profile);
        return `${agent} · ${profile}: ${result.status}${result.message ? ` — ${result.message}` : ""} (checked just now)`;
      }
      default: throw new RoomError(400, "room_admin: `action` is sessions, profiles, models, check, add, resume, mute, unmute, kick, end, delete, create, dissolve or rooms.");
    }
  }

  private async add(org: KitOrg, terminal: string, args: Record<string, unknown>): Promise<string> {
    const { room, seat: me } = this.where(terminal, str(args.room));
    if (!me.canAdd) throw new RoomError(403, NOT_ALLOWED);
    if (me.muted) throw new RoomError(403, `@${me.handle} is muted by @${me.muted.by}: it can not manage the room until it is unmuted.`);
    const running = str(args.terminal), agent = str(args.agent), cwd = str(args.cwd), resume = str(args.resume), wantedName = str(args.name)?.replace(/^@+/, "").trim();
    let idleTtlMs: number | null | undefined;
    if (args.lifetime !== undefined) {
      if (running || resume) throw new RoomError(400, "lifetime only applies to newly started temporary sessions, not preexisting user sessions.");
      const parsedLife = lifetimeOf(String(args.lifetime));
      if (typeof parsedLife === "string") throw new RoomError(400, parsedLife);
      idleTtlMs = parsedLife;
    }
    const sit = async (target: string, started: boolean, preexisting = false): Promise<string> => {
      const live = this.liveOf(target);
      if (!live) throw new RoomError(404, `There is no running session with terminal id ${target}. See \`sessions\`.`);
      if (live.state === "exited") throw new RoomError(409, "That session has ended; resume it instead (room_admin add with `agent`, `resume`, `cwd`).");
      if (live.attachedBg) throw new RoomError(409, "Claude 后台查看终端不能加入群聊");
      const was = cardWas(live.card);
      let seat = this.o.store.seat(room.id, { terminal: target, was, by: me.handle, ...(started ? { byAgent: true, starter: terminal, ...(preexisting ? { preexisting: true } : {}), ...(idleTtlMs !== undefined ? { idleTtlMs } : {}) } : {}) });
      if (wantedName) {
        try {
          seat = this.o.store.rename(room.id, me.handle, seat.handle, wantedName);
          if (started) await org.rename(target, wantedName).catch(() => undefined);
        } catch { /* keep auto-assigned handle if wantedName is invalid or collides */ }
      }
      this.o.changed?.(room.id);
      const lifeNote = started && !preexisting
        ? (idleTtlMs === null ? " Idle auto-cleanup: off." : typeof idleTtlMs === "number" ? ` Auto-cleans after ${leftIn(idleTtlMs)} idle.` : room.desk ? " Auto-cleans after 30m idle (or use room_admin lifetime/delete)." : "")
        : "";
      return `@${seat.handle} now sits in "${room.name}" (${[agentName(was.agent), was.model, was.cwd].filter(Boolean).join(" · ")}; ${seatMeets(live)}).${lifeNote} It knows nothing of your task yet: room_post an @${seat.handle} message that says what you need.`;
    };
    if (running) {
      if (running === terminal) throw new RoomError(400, "That is you; you already sit here.");
      return await sit(running, false);
    }
    if (!agent || !cwd) throw new RoomError(400, "room_admin add needs `terminal` (a running session), or `agent` and `cwd` (a new session; with `resume` an existing one).");
    if (this.o.protected && (isProtected(cwd, cwd, this.o.protected) || isReadDenied(cwd, cwd, this.o.protected))) {
      throw new RoomError(403, "That folder holds protected application data or credentials: a session can not be started there.");
    }
    const limit = this.o.startLimit?.(terminal) ?? null;
    if (limit !== null) {
      const isLive = (t: string) => { const s = this.o.seat(t); return !!s && s.state !== "exited"; };
      if (this.o.store.startedBy(terminal, isLive) >= limit) throw new RoomError(409, `You have started ${limit} active sessions that still sit in rooms; that is the most you may. Work with them, end the ones done, or ask the user.`);
    }
    // A session started for a room runs in bypass unless the caller says otherwise (2026-11-24, user).
    const requestedMode = str(args.mode);
    if (requestedMode && requestedMode !== "manual" && requestedMode !== "auto" && requestedMode !== "bypass") {
      throw new RoomError(400, "mode must be manual, auto, or bypass.");
    }
    const mode = requestedMode || "bypass";
    const profile = str(args.profile), model = str(args.model);
    const started = await org.start({ agent, cwd, ...(profile ? { profile } : {}), ...(model ? { model } : {}), ...(mode ? { mode } : {}), ...(resume ? { resume } : {}) });
    const said = await sit(started, true, Boolean(resume));
    // A session that has started is in the room once its Kit has asked for its tools. One that does not within a
    // little while is most often stopped at a question of its agent's own that only the user can answer (Claude
    // Code's "do you trust this folder", in a folder it was never in): said as it is, not "idle, gets the message
    // now" (2026-11-23: three helpers sat there for minutes, their task undelivered, and nobody was told).
    for (let waited = 0; !this.seen.has(started) && waited < (this.o.kitWaitMs ?? 10_000); waited += 250) await new Promise((r) => setTimeout(r, 250));
    if (this.seen.has(started)) return said;
    return `${said}\n\nBut it has not connected to the room yet, so no message reaches it: it is probably stopped at a question of its own at start (in a folder it has not worked in, Claude Code asks whether the folder is trusted) that only the user can answer. Tell the user (@you) to look at its terminal; what you post to it is given once it connects. A folder under one already trusted needs no such answer.`;
  }

  /** An admin's work on one member (§6.2): resume an ended session, mute or unmute it, or kick it out. */
  private async manage(org: KitOrg, terminal: string, args: Record<string, unknown>): Promise<string> {
    const { room, seat: me } = this.where(terminal, str(args.room));
    if (!me.canAdd) throw new RoomError(403, NOT_ALLOWED);
    if (me.muted) throw new RoomError(403, `@${me.handle} is muted by @${me.muted.by}: it can not manage the room until it is unmuted.`);
    const action = str(args.action), name = str(args.handle)?.replace(/^@/, "").toLowerCase();
    if (!action || !name) throw new RoomError(400, "room_admin needs `action` and `handle`.");
    if (action === "resume" && name === "all") {
      const done = await resumeEnded(this.o.store, org, room.id, (t) => this.o.seat(t)?.state ?? null, (id) => {
        const card = this.o.seat(id)?.card;
        return card ? { agent: card.agent, name: card.name, cwd: card.cwd, model: card.model, profile: card.profile, ...(card.color ? { color: card.color } : {}) } : null;
      }, me.handle);
      this.o.changed?.(room.id);
      this.o.delivery.look();
      if (!done.length) return `Nobody in "${room.name}" has ended: there is nothing to resume.`;
      return done.map((d) => (d.error ? `@${d.handle}: not resumed — ${d.error}` : `@${d.handle}: back`)).join("\n");
    }
    const target = room.seats.find((s) => s.handle === handleIn(room, name));
    if (!target) throw new RoomError(404, `There is no @${name} in this room.`);
    if (target.kind === "user") throw new RoomError(403, "You can not manage the user.");
    if (target.handle === me.handle) throw new RoomError(403, "You can not manage yourself; ask the user or another admin.");
    switch (action) {
      case "mute":
      case "unmute": {
        const seat = this.o.store.setMuted(room.id, me.handle, target.handle, action === "mute");
        this.o.changed?.(room.id);
        return action === "mute"
          ? `@${target.handle} is muted by you (@${me.handle}). It still reads, is woken and works, but can not post or write the notes until you or the user unmute it.`
          : `@${target.handle} can speak again${seat.muted ? " (it is still muted by someone else)" : ""}.`;
      }
      case "end":
      case "delete": {
        if (target.remote) throw new RoomError(400, `@${target.handle} runs on another node and can not be ended or deleted here; kick it from the room instead.`);
        // Only what a session brought up: the user's own sessions are the user's to close.
        if (!target.byAgent) throw new RoomError(403, `@${target.handle} was started by the user, not by a session: only the user closes it. You can kick it out of the room.`);
        if (target.canAdd) throw new RoomError(403, "Only the user may end or delete an admin.");
        if (action === "delete" && target.preexisting) throw new RoomError(403, `@${target.handle} resumed an existing conversation: only the user may delete its record. Use end or kick instead.`);
        if (!target.terminal && !(action === "delete" && target.session?.id && target.was?.agent)) throw new RoomError(409, `@${target.handle} has no terminal.`);
        const live = target.terminal ? this.o.seat(target.terminal) : null;
        const keepSeat = action === "end";
        const how = await closeSeat({
          store: this.o.store,
          stop: (t, transcript, wait) => org.stop(t, transcript, wait),
          ...(org.deleteSession ? { deleteSession: (a, s) => org.deleteSession!(a, s) } : {}),
          changed: (r) => this.o.changed?.(r),
          look: () => this.o.delivery.look(),
          ...(this.o.now ? { now: this.o.now } : {}),
        },
          room.id, target.handle, me.handle, action === "delete", target.left === undefined && owesHandoff(room, target, !!live && live.state !== "exited"), keepSeat);
        if (how === "handing over") return `@${target.handle} holds unfinished tasks: it was asked to write its handover note first, and is ${action === "delete" ? "deleted" : "ended"} once it has (at most ${Math.round(HANDOFF.waitMs / 60_000) || 1} min). Nothing more to do.`;
        const ended = how === "closed";
        if (keepSeat) {
          const where = target.left === undefined ? `stays in "${room.name}"` : `is out of "${room.name}"`;
          return ended
            ? `@${target.handle} is ended: its terminal closed while it ${where}; its conversation is kept and can be resumed.`
            : `@${target.handle} ${where}; its terminal was not there to close any more (already closed, or the service started again since).`;
        }
        return ended
          ? `@${target.handle} is deleted: out of "${room.name}", its terminal closed and its conversation's record deleted.`
          : `@${target.handle} is out of "${room.name}"; its terminal was not there to close any more (already closed, or the service started again since).`;
      }
      case "kick": {
        if (target.remote && this.o.unseatRemote) await this.o.unseatRemote(room.id, target.handle, me.handle);
        else this.o.store.unseat(room.id, target.handle, me.handle);
        this.o.changed?.(room.id);
        this.o.delivery.look();
        return `@${target.handle} is out of "${room.name}". Its session keeps running outside the room; the user or an admin can bring it back with room_admin add.`;
      }
      case "resume": {
        if (target.remote) throw new RoomError(400, `@${target.handle} runs on another node and can not be resumed from here.`);
        if (target.left !== undefined) throw new RoomError(403, `@${target.handle} has left the room.`);
        const live = target.terminal ? this.o.seat(target.terminal) : null;
        if (live && live.state !== "exited") throw new RoomError(409, `@${target.handle} has not ended (${live.state}).`);
        const { seat: back } = await resumeSeat(this.o.store, org, room.id, target, (id) => {
          const card = this.o.seat(id)?.card;
          return card ? { agent: card.agent, name: card.name, cwd: card.cwd, model: card.model, profile: card.profile, ...(card.color ? { color: card.color } : {}) } : null;
        });
        const was = back.was!;
        this.o.changed?.(room.id);
        this.o.delivery.look();
        return `@${back.handle} is back in "${room.name}" with the same conversation (${[agentName(was.agent), was.model, was.cwd].filter(Boolean).join(" · ")}). It knows nothing new of your task: room_post an @${back.handle} message if it should go on.`;
      }
      default: throw new RoomError(400, "room_admin: action is resume, mute, unmute, kick, end or delete.");
    }
  }

  /** Any room on this service, by its id or its name. */
  private anyRoom(named: string | undefined): Room {
    if (!named) throw new RoomError(400, "Say which room with `room` (its id or name; room_admin rooms lists them).");
    const wanted = named.toLowerCase();
    const found = this.o.store.list().filter((r) => r.id === wanted || r.name.toLowerCase() === wanted);
    if (found.length === 1) return found[0]!;
    throw new RoomError(found.length ? 400 : 404, found.length ? `${found.length} rooms are called "${named}": say its id.` : `There is no room "${named}" (room_admin rooms lists them).`);
  }

  /** A room's messages as the dispatch reads them: the last `limit`, or `limit` after message `after`. */
  private readRoom(room: Room, after: number | undefined, limit: number | undefined): string {
    const n = Math.min(Math.max(limit ?? 30, 1), 100);
    const list = after === undefined ? this.o.store.messages(room.id, { limit: n }) : this.o.store.messages(room.id, { after, limit: n });
    const head = `"${room.name}" (${room.id}) · ${room.seats.filter((s) => s.left === undefined).map((s) => `@${s.handle}`).join(" ")} · ${room.lastSeq} messages${room.topic ? `\n${room.topic}` : ""}`;
    if (!list.length) return `${head}\n(no messages${after === undefined ? "" : ` after #${after}`})`;
    const more = list[list.length - 1]!.seq < room.lastSeq ? `\n(more: after ${list[list.length - 1]!.seq})` : "";
    return [head, ...list.map((m) => lineOf(m, 2000))].join("\n") + more;
  }

  /** Messages of every room (or one) that hold `text`, newest first. */
  private searchRooms(text: string | undefined, named: string | undefined, limit: number | undefined): string {
    if (!text) throw new RoomError(400, "room_admin search needs `search`: the words to look for.");
    const n = Math.min(Math.max(limit ?? 20, 1), 50);
    const rooms = named ? [this.anyRoom(named)] : this.o.store.list();
    const hits = rooms.flatMap((r) => this.o.store.search(r.id, text, n).map((m) => ({ r, m }))).sort((a, b) => b.m.at - a.m.at).slice(0, n);
    if (!hits.length) return `Nothing said holds "${text}"${named ? ` in "${rooms[0]!.name}"` : " in any room"}.`;
    return [`${hits.length} message${hits.length === 1 ? "" : "s"} hold "${text}" (room_admin read with the room and after = seq − 1 gives one in its place):`,
      ...hits.map(({ r, m }) => `"${r.name}" (${r.id}) ${lineOf(m, 300)}`)].join("\n");
  }

  private where(terminal: string, named: string | undefined): { room: Room; seat: Seat } {
    const sits = this.o.store.roomsOf(terminal);
    if (!sits.length) throw new RoomError(403, NO_ROOM);
    if (named) {
      const wanted = named.toLowerCase();
      const found = sits.filter((s) => s.room.id === wanted || s.room.name.toLowerCase() === wanted);
      if (found.length === 1) return found[0]!;
      throw new RoomError(404, `You sit in no room called "${named}". Yours: ${sits.map((s) => `"${s.room.name}" (${s.room.id})`).join(", ")}.`);
    }
    if (sits.length > 1) throw new RoomError(400, `You sit in ${sits.length} rooms; say which with \`room\`: ${sits.map((s) => `"${s.room.name}" (${s.room.id})`).join(", ")}.`);
    return sits[0]!;
  }

  /** room_topics (user #837: 任务取消，话题完全接替): the topics with a status, by their topic's number. Called by
   *  its old name room_tasks (`legacy`), its numbers are the tasks' of before (T3). */
  private tasks(room: Room, seat: Seat, args: Record<string, unknown>): string {
    const legacy = args.legacy === true;
    const action = ((a) => (legacy ? ({ add: "open", remove: "untrack" } as Record<string, string>)[a] ?? a : a))(str(args.action) ?? "list"), n = int(args.n);
    const store = this.o.store;
    const name = (t: Task): string => (t.topic === undefined ? `T${t.n}` : `#${t.topic}`);
    /** The store's number of the status asked for. */
    const need = (): number => {
      if (n === undefined) throw new RoomError(400, `room_topics ${action} needs \`n\`, the topic's number (12 for #12).`);
      if (legacy) return n;
      // The one listed as #n where there is one (review #1732), else its chain's.
      const task = store.statusOf(room.id, n);
      if (!task) throw new RoomError(404, `#${n} has no status. Give it one: room_topics { action: "track", n: ${n} }.`);
      return task.n;
    };
    const line = (t: Task, all: readonly Task[]): string => {
      const waits = (t.after ?? []).filter((a) => all.some((o) => o.n === a && o.state !== "done"));
      const named = (a: number): string => ((o) => (o ? name(o) : `T${a}`))(all.find((o) => o.n === a));
      return `${name(t)} [${t.state === "todo" ? "to do" : t.state === "blocked" ? "BLOCKED" : t.state}${t.owner ? ` · @${t.owner}${t.owner === seat.handle ? " (you)" : ""}` : ""}] ${t.title}${waits.length ? ` — waits for ${waits.map(named).join(", ")}` : ""}${t.detail ? `\n    ${t.detail.replace(/\n/g, "\n    ")}` : ""}${t.note ? `\n    → ${t.note.replace(/\n/g, "\n    ")}` : ""}`;
    };
    const told = (text: string): string => { this.o.changed?.(room.id); return text; };
    switch (action) {
      case "open": case "track": {
        const owner = str(args.owner), detail = str(args.detail), title = typeof args.title === "string" ? args.title : "";
        if (action === "track" && n === undefined) throw new RoomError(400, "room_topics track needs `n`, the topic's number (12 for #12).");
        const task = store.addTask(room.id, seat.handle, { title, ...(detail ? { detail } : {}), ...(owner ? { owner } : {}), ...(action === "track" && n !== undefined ? { topic: n } : {}) });
        const toldOwner = task.owner && task.owner !== seat.handle
          ? (task.topic !== undefined ? `\n@${task.owner} was told in it.` : `\nNote: topic message was not posted (e.g. you are muted), so @${task.owner} was NOT woken automatically.`)
          : "";
        return told(`${action === "track" ? "Tracked" : "Opened"}: ${line(task, store.get(room.id).tasks)}${toldOwner}${task.topic === undefined ? "" : `\nTalk in it: room_post { topic: ${task.topic} }. Its changes are noted there; done, it closes with your note.`}`);
      }
      case "take": {
        const before = store.get(room.id).tasks;
        const task = store.setTask(room.id, seat.handle, need(), { state: "doing" });
        const waits = (task.after ?? []).filter((a) => before.some((o) => o.n === a && o.state !== "done"));
        return told(`${name(task)} is yours now: ${task.title}${waits.length ? `\nNote: it waits for ${waits.map((a) => ((o) => (o ? name(o) : `T${a}`))(before.find((o) => o.n === a))).join(", ")}, not done yet.` : ""}`);
      }
      case "done": {
        const note = str(args.note);
        const task = store.setTask(room.id, seat.handle, need(), { state: "done", ...(note ? { note } : {}) });
        const all = store.get(room.id).tasks;
        const freed = all.filter((t) => t.state === "todo" && t.after?.includes(task.n) && t.after.every((a) => all.find((o) => o.n === a)?.state !== "todo" && all.find((o) => o.n === a)?.state !== "doing"));
        return told(`${name(task)} is done and closed.${note ? "" : " (No note given: say the result in one line with action edit, or post it.)"}${freed.length ? `\nNow free to start: ${freed.map((t) => `${name(t)}${t.owner ? ` (@${t.owner}, told)` : ""}`).join(", ")}.` : ""}`);
      }
      case "release": { const task = store.setTask(room.id, seat.handle, need(), { state: "todo" }); return told(`${name(task)} is to do again, nobody's.`); }
      case "block": {
        const note = str(args.note);
        const task = store.setTask(room.id, seat.handle, need(), { state: "blocked", ...(note ? { note } : {}) });
        return told(`${name(task)} is blocked: ${task.note}. The one who asked for it and the user were told; take it again (take) when you can go on.`);
      }
      case "show": {
        // Enough to take it over: the status, what it waits for, who changes what for it, and its latest messages.
        const all = room.tasks, task = all.find((t) => t.n === need());
        if (!task) throw new RoomError(404, `There is no ${legacy ? `T${n}` : `#${n}`} with a status.`);
        const said = store.messagesOfTask(room.id, task.n, 10);
        const claims = store.claims(room.id).filter((c) => c.handle === task.owner || (c.why ?? "").includes(name(task)));
        const handoff = task.owner ? store.handoffPath(room.id, task.owner) : null;
        return [
          line(task, all),
          ...(claims.length ? [`Being changed for it: ${claims.map((c) => `@${c.handle}: ${c.paths.join(", ")}`).join("; ")}`] : []),
          ...(handoff ? [`@${task.owner}'s handover note: ${handoff}`] : []),
          ...((c) => (c ? [`Cost so far (what the room counts; tokens are the agents' own): ${c.wakes} wakes with ${c.chars} characters, ${c.posts} messages, ${c.calls} tool calls`] : []))(store.get(room.id).taskStats[String(task.n)]),
          said.length ? `Its latest ${said.length} message${said.length === 1 ? "" : "s"} (whole: room_read { seq }; all of them: room_read { topic: ${task.topic ?? ""} }):` : "No messages in it yet.",
          ...said.map((m) => this.line(m, undefined, undefined, undefined, all)),
        ].join("\n");
      }
      case "edit": {
        const title = str(args.title), owner = str(args.owner);
        const task = store.setTask(room.id, seat.handle, need(), { ...(title ? { title } : {}), ...(typeof args.detail === "string" ? { detail: args.detail } : {}), ...(typeof args.note === "string" ? { note: args.note } : {}), ...(owner ? { owner } : {}) });
        return told(`Now: ${line(task, store.get(room.id).tasks)}`);
      }
      case "untrack": { store.removeTask(room.id, seat.handle, need()); return told(`${legacy ? `T${n}` : `#${n}`} has no status any more: a topic as any other.`); }
      default: {
        const all = room.tasks;
        const count = (s: string): number => all.filter((t) => t.state === s).length;
        const done = all.filter((t) => t.state === "done").sort((a, b) => b.updatedAt - a.updatedAt);
        const work = all.length ? [
          `Work of "${room.name}" (topics with a status): ${count("doing")} doing · ${count("blocked")} blocked · ${count("todo")} to do · ${count("done")} done`,
          ...all.filter((t) => t.state === "blocked").map((t) => line(t, all)),
          ...all.filter((t) => t.state === "doing").map((t) => line(t, all)),
          ...all.filter((t) => t.state === "todo").map((t) => line(t, all)),
          ...done.slice(0, 10).map((t) => line(t, all)),
          ...(done.length > 10 ? [`(${done.length - 10} older done ones not shown)`] : []),
        ] : [`"${room.name}" has no topics with a status yet. Open one with action open, or give a topic one with track.`];
        // The rest of the room's talk on the side, for any member to read (user #1512: 不在群里发的其他模型也可以翻看): the
        // topics without a status, and the chains of replies said in the room (user #1508: 有回复的消息就算一个话题).
        const statused = new Set(all.map((t) => t.topic).filter((t) => t !== undefined));
        const talk = [...Object.entries(store.topicsOf(room.id)).filter(([n]) => !statused.has(Number(n))).map(([n, t]) => ({ n: Number(n), title: t.title, replies: t.replies + t.answers, last: t.last, where: t.closed ? "topic, closed" : "topic" })),
          ...Object.entries(store.threadsOf(room.id)).map(([n, t]) => ({ n: Number(n), title: t.title, replies: t.replies, last: t.last, where: "replies in the room" }))]
          .sort((a, b) => b.last.seq - a.last.seq);
        const shownTalk = talk.slice(0, TALK_LISTED);
        return [...work, ...(talk.length ? [
          `\nTopics and chains of replies, latest first — read one whole: room_read { topic: n }:`,
          ...shownTalk.map((t) => `#${t.n} ${t.title} — ${t.replies} repl${t.replies === 1 ? "y" : "ies"} (${t.where}), last @${t.last.from} ${hm(t.last.at)}`),
          ...(talk.length > shownTalk.length ? [`(${talk.length - shownTalk.length} older not shown)`] : []),
        ] : [])].join("\n");
      }
    }
  }

  private changing(room: Room, seat: Seat, args: Record<string, unknown>): string {
    const until = (at: number): string => { const t = new Date(at); return `${String(t.getHours()).padStart(2, "0")}:${String(t.getMinutes()).padStart(2, "0")}`; };
    const said = (c: Claim): string => `@${c.handle}${c.handle === seat.handle ? " (you)" : ""} until ${until(c.until)}${c.why ? ` — ${c.why}` : ""}:\n${c.paths.map((p) => `    ${p}`).join("\n")}`;
    if (!Array.isArray(args.paths)) {
      const all = this.o.store.claims(room.id);
      return all.length ? [`Being changed in "${room.name}" now:`, ...all.map(said)].join("\n") : `Nobody in "${room.name}" has said it is changing files now.`;
    }
    const minutes = int(args.minutes), why = str(args.why);
    const { claim, overlaps } = this.o.store.claim(room.id, seat.handle, { paths: args.paths.filter((v): v is string => typeof v === "string"), ...(minutes === undefined ? {} : { minutes }), ...(why ? { why } : {}) });
    this.o.changed?.(room.id);
    if (!claim) return "Noted: you are changing no files now.";
    const mine = `Noted until ${until(claim.until)}: the others see you are changing ${claim.paths.length} path${claim.paths.length === 1 ? "" : "s"}.`;
    return overlaps.length ? `${mine}\n\nCareful — said before you about the same files:\n${overlaps.map(said).join("\n")}\nTalk to ${overlaps.map((c) => `@${c.handle}`).join(", ")} in the room (room_post) before you change them.` : mine;
  }

  private files(room: Room, mirrorRecordDir?: string, mirrorFilesDir?: string): string {
    const { folder, files, more } = this.o.store.files(room.id);
    const now = (this.o.now ?? Date.now)();
    const size = (n: number): string => (n < 1024 ? `${n} B` : n < 1024 * 1024 ? `${(n / 1024).toFixed(1)} KB` : `${(n / 1024 / 1024).toFixed(1)} MB`);
    const recordDir = mirrorRecordDir ?? this.o.store.recordDir(room.id);
    const shownFolder = mirrorFilesDir ?? folder;
    const record = `The room's own record is in ${recordDir} (log.md: everything said; tasks.md; notes.md; members.md; members' handover notes) — read README.md there first if you are new or take work over.`;
    if (!files.length) return `The shared folder of "${room.name}" is ${shownFolder}\nIt is empty. Write files there with your own file tools; room_post their path.\n${record}`;
    return [record, `The shared folder of "${room.name}" is ${shownFolder}`, `${files.length} file${files.length === 1 ? "" : "s"}${more ? " (more are not listed)" : ""}, newest first:`, ...files.map((f) => `  ${f.path} · ${size(f.size)} · ${ago(f.modifiedAt, now)}`)].join("\n");
  }

  private post(room: Room, seat: Seat, args: Record<string, unknown>, deferNotify = false): string {
    const text = typeof args.text === "string" ? args.text : "";
    const to = Array.isArray(args.to) ? args.to.filter((v): v is string => typeof v === "string") : [];
    const replyTo = int(args.reply_to);
    const files = Array.isArray(args.files) ? args.files.filter((v): v is string => typeof v === "string") : [];
    if (this.o.protected) {
      const folder = this.o.store.folderPath(room.id);
      for (const f of files) {
        if (isRoomAttachmentDenied(f, folder, this.o.protected)) {
          throw new RoomError(403, "That path holds protected application data or credentials and cannot be attached.");
        }
      }
    }
    const expects = args.expects === "none" || args.expects === "answer" ? args.expects : undefined;
    const task = int(args.task), topic = int(args.topic);
    const quiet = this.o.delivery.isQuiet(room);
    const message = this.o.store.post(room.id, { from: seat.handle, text, to, files, ...(quiet ? { noAutoYou: true as const } : {}), ...(replyTo === undefined ? {} : { replyTo }), ...(expects ? { expects } : {}), ...(task === undefined ? {} : { task }), ...(topic === undefined ? {} : { topic, alsoRoom: args.also_room === true }) });
    if (!deferNotify) {
      this.o.changed?.(room.id);
      this.o.delivery.look();
    }
    const now = this.o.store.get(room.id);
    const where = message.topic === undefined ? `"${room.name}"` : `topic #${message.topic} of "${room.name}"${message.alsoRoom ? " (and the room)" : ""}`;
    if (!message.to.length) {
      return quiet
        ? `#${message.seq} posted in ${where} (quiet mode: user sees it in the room without @you; @name an agent if you need to wake one).`
        : `#${message.seq} written into ${where}. It is addressed to nobody, so nobody is woken; @name a member to send it to them.`;
    }
    const lines = message.to.map((handle) => {
      if (handle === YOU) return "@you: the user sees it in the room";
      const target = now.seats.find((s) => s.handle === handle);
      const delivered = now.receipts[String(message.seq)]?.[handle] === "delivered";
      const live = this.liveOfSeat(target);
      return `@${handle}: ${delivered ? STATE_MEETS.idle : seatMeets(live)}${target?.muted ? ` (muted by @${target.muted.by}: it can read, but can not answer until unmuted)` : ""}`;
    });
    return [`#${message.seq} sent in ${where}${now.paused ? " (the user has paused this room: nothing is given until they resume it)" : ""}.`, ...lines, "Do not wait for a reply: one arrives as a room message when it is written."].join("\n");
  }

  private notes(room: Room, seat: Seat, args: Record<string, unknown>): string {
    if (typeof args.text === "string") {
      const now = this.o.store.setNotes(room.id, seat.handle, args.text);
      this.o.changed?.(room.id);
      return now.notes ? `The pinned notes of "${room.name}" are now your text (${now.notes.text.length} characters).` : `The pinned notes of "${room.name}" are now empty.`;
    }
    return room.notes ? `Pinned notes of "${room.name}" (last written by @${room.notes.by}, ${hm(room.notes.at)}):\n\n${room.notes.text}` : `"${room.name}" has no pinned notes yet.`;
  }

  private read(room: Room, seat: Seat, args: Record<string, unknown>): string {
    const seq = int(args.seq);
    if (seq !== undefined) return this.one(room, seat, seq, int(args.part) ?? 1);
    const search = str(args.search), task = int(args.task), before = int(args.before), after = int(args.after), replies = int(args.replies);
    // Asked for any message of a conversation, all of it: its topic and its chain of replies said in the room (user #1512);
    // from the first the screens open it at (review #1812).
    const topic = ((n) => (n === undefined ? undefined : this.o.store.rootOf(room.id, n)))(int(args.topic));
    const from = str(args.from)?.replace(/^@/, "").toLowerCase();
    const now = Date.now();
    const since = args.since === undefined ? undefined : when(args.since, now), until = args.until === undefined ? undefined : when(args.until, now, true);
    if (args.since !== undefined && since === undefined) throw new RoomError(400, `"since": ${JSON.stringify(args.since)} is not a time. Write HH:MM, MM-DD HH:MM, 2026-12-13, an ISO time, or 30m / 2h / 3d back from now.`);
    if (args.until !== undefined && until === undefined) throw new RoomError(400, `"until": ${JSON.stringify(args.until)} is not a time. Write it as since.`);
    if (!search && task === undefined && before === undefined && after === undefined && !from && since === undefined && until === undefined && replies === undefined && topic === undefined && args.all !== true) return this.unread(room, seat);
    // An index: one line a message, newest last; the ones it needs it asks for by number.
    const store = this.o.store;
    const limit = Math.min(Math.max(int(args.limit) ?? INDEX_LINES, 1), 100);
    // The room's pages are its own talk; the topics' replies are read in their topics (user #568), or found by words,
    // member, time.
    const main = topic === undefined && !search && !from && since === undefined && until === undefined && replies === undefined && task === undefined;
    const { messages: shown, total } = store.find(room.id, { words: search, from, since, until, task, replyTo: replies, beforeSeq: before, afterSeq: after, conversation: topic, main }, limit);
    const topics = store.topicsOf(room.id);
    const root = topic === undefined ? undefined : store.find(room.id, { afterSeq: topic - 1 }, 1).messages.find((m) => m.seq === topic && m.topic === undefined);
    if (topic !== undefined && !root) throw new RoomError(404, `#${topic} is not where a topic hangs from.`);
    // A chain of replies is one conversation (user #1497): asked for any message of it, it is read from its first.
    const opener = replies === undefined ? undefined : store.threadOf(room.id, replies);
    const span = since !== undefined || until !== undefined ? `${since === undefined ? "" : `from ${hm(since)}`}${since !== undefined && until !== undefined ? " " : ""}${until === undefined ? "" : `until ${hm(until)}`}` : "";
    const what = [topic === undefined ? "" : `in topic #${topic}`, search ? `containing "${search}"` : "", task === undefined ? "" : `about ${aboutWord(room, task)}`, from ? `from @${from}` : "", span, opener === undefined ? "" : opener === replies ? `answering #${replies}` : `in #${opener}'s conversation`, before === undefined ? "" : `before #${before}`, after === undefined ? "" : `after #${after}`].filter(Boolean).join(", ");
    if (!total && !root) return `No messages in "${room.name}"${what ? ` ${what}` : ""}.`;
    const more = total > shown.length ? ` (${total - shown.length} more${after !== undefined ? ` after #${shown.at(-1)!.seq}: after: ${shown.at(-1)!.seq}` : `: before: ${shown[0]!.seq}`})` : "";
    const reads = store.get(room.id).reads;
    const answered = store.replyCounts(room.id, shown.map((m) => m.seq));
    const quoted = opener === undefined ? [] : store.find(room.id, { afterSeq: opener - 1 }, 1).messages.filter((m) => m.seq === opener);
    const head = `"${room.name}": ${shown.length} of ${total} message${total === 1 ? "" : "s"}${what ? ` ${what}` : ""}${more}. Whole: room_read { seq }.`;
    // Past a few pages, reading it all here fills the context (user #554): narrow it, or let a small model summarize.
    const big = total > 3 * limit ? `\n${total} is a lot to read here: narrow it (from, since/until, search, task), or have a small, cheap subagent read them with these filters and summarize.` : "";
    const closed = topic === undefined ? undefined : topics[topic]?.closed;
    const first = root ? [`Topic #${topic}${closed ? ` (closed by @${closed.by}: ${closed.text})` : ""}, from: ${this.line(root, undefined, undefined, undefined, room.tasks)}`, `Reply in it: room_post { topic: ${topic} }.`] : [];
    return [head + big, ...first, ...quoted.map((m) => `Answered: ${this.line(m, undefined, undefined, undefined, room.tasks)}`), ...shown.map((m) => `${this.line(m, search, answered.get(m.seq), topics, room.tasks)}${readBy(m, seat.handle, reads, " ")}`)].join("\n");
  }

  /** One message as a line of an index: who, when, which task, the start of it (or the words around `hit`). */
  private line(m: Message, hit?: string, answers?: number, topics?: Readonly<Record<string, TopicSummary>>, tasks: readonly Task[] = []): string {
    const words = said(m).replace(/\s+/g, " ").trim();
    let shown = [...words].slice(0, 80).join("");
    if (hit) {
      const at = words.toLowerCase().indexOf(hit.toLowerCase());
      if (at > 40) shown = `…${[...words.slice(at - 30)].slice(0, 80).join("")}`;
    }
    const long = [...words].length > [...shown.replace(/^…/, "")].length;
    return `#${m.seq} ${hm(m.at)}${aboutTag(m, tasks)} @${m.from}${m.to.length ? ` → ${m.to.map((h) => `@${h}`).join(" ")}` : ""}${m.replyTo === undefined ? "" : ` (re #${m.replyTo})`}: ${shown}${long ? "…" : ""}${long ? ` (${[...words].length} chars)` : ""}${m.files?.length ? ` [${m.files.length} file${m.files.length === 1 ? "" : "s"}]` : ""}${answers ? ` [${answers} repl${answers === 1 ? "y" : "ies"}: room_read { replies: ${m.seq} }]` : ""}${topicTag(m, topics)}`;
  }

  /** What it has not read: the short ones whole while they fit, the rest a line each (read them by number). */
  private unread(room: Room, seat: Seat): string {
    const store = this.o.store;
    const fresh = store.unreadOf(room.id, seat.handle);
    if (!fresh.length) return `Nothing new in "${room.name}" since you last read. (An index of the latest: room_read { before: ${room.lastSeq + 1} }; one task's: { task }; words: { search }.)`;
    const byTask = new Map<number, number>();
    for (const m of fresh) { const t = m.topic ?? (m.task === undefined ? undefined : room.tasks.find((x) => x.n === m.task)?.topic); if (t !== undefined) byTask.set(t, (byTask.get(t) ?? 0) + 1); }
    const forMe = fresh.filter((m) => m.to.includes(seat.handle)).length;
    const head = `Room "${room.name}"${room.topic ? ` — ${room.topic}` : ""}. Unread by you: ${fresh.length}${forMe ? ` (${forMe} for you)` : ""}${byTask.size ? ` — ${[...byTask].map(([t, n]) => `#${t}: ${n}`).join(", ")}` : ""}.`;
    const reads = store.get(room.id).reads;
    const topics = store.topicsOf(room.id);
    let used = head.length;
    const blocks: string[] = [], lines: string[] = [], read: number[] = [];
    let later = 0, mine = 0;
    for (const m of fresh) {
      const whole = `#${m.seq} ${hm(m.at)}${aboutTag(m, room.tasks)} @${m.from}${m.to.length ? ` → ${m.to.map((h) => `@${h}`).join(" ")}` : ""}${m.replyTo === undefined ? "" : ` (re #${m.replyTo})`}${topicTag(m, topics)}\n${said(m)}${m.files?.length ? `\nFiles: ${m.files.join(", ")}` : ""}${readBy(m, seat.handle, reads, "\n")}`;
      if ([...m.text].length <= WHOLE_UP_TO && used + whole.length <= READ_BUDGET) { blocks.push(whole); used += whole.length + 2; read.push(m.seq); continue; }
      // Too long to give whole: a line now. One for it stays unread until it reads it by its number — its sender is
      // not told "read" of what it saw a line of (user #583: 已读策略是否合理); the room's other talk counts as read.
      // Past what fits: a line, and it stays unread for the next read.
      if ([...m.text].length > WHOLE_UP_TO) { lines.push(this.line(m, undefined, undefined, topics, room.tasks)); if (m.to.includes(seat.handle)) mine++; else read.push(m.seq); } else { lines.push(this.line(m, undefined, undefined, topics, room.tasks)); later++; }
      if (lines.length >= INDEX_LINES) break;
    }
    store.markRead(room.id, seat.handle, read.filter((n) => fresh.find((m) => m.seq === n)!.from !== seat.handle));
    // What it was given whole it has: a message that still waited for it is not given to it a second time.
    for (const n of read) {
      const waits = room.receipts[String(n)]?.[seat.handle];
      if (waits === "sent" || waits === "queued") store.setReceipt(room.id, n, seat.handle, null);
    }
    const left = fresh.length - blocks.length - lines.length;
    const stay = [later ? `${later} stay unread for your next room_read` : "", mine ? `${mine} long for you stay unread until read by seq` : ""].filter(Boolean).join("; ");
    const tail = lines.length ? [`${lines.length} more as one line each${stay ? ` (${stay})` : ""}${left > 0 ? `, and ${left} after them` : ""} — whole: room_read { seq }:`, ...lines] : [];
    return [head, ...blocks, ...(tail.length ? [tail.join("\n")] : [])].join("\n\n");
  }

  /** One message whole, by its number; a long one in parts. */
  private one(room: Room, seat: Seat, seq: number, part: number): string {
    const m = this.o.store.messages(room.id, { after: seq - 1, limit: 1 })[0];
    if (!m || m.seq !== seq) throw new RoomError(404, `There is no #${seq} in "${room.name}".`);
    const chars = [...said(m)];
    const parts = Math.max(1, Math.ceil(chars.length / PART));
    const p = Math.min(Math.max(part, 1), parts);
    const text = chars.slice((p - 1) * PART, p * PART).join("");
    if (m.from !== seat.handle) this.o.store.markRead(room.id, seat.handle, [m.seq]);
    const waits = room.receipts[String(m.seq)]?.[seat.handle];
    if (waits === "sent" || waits === "queued") this.o.store.setReceipt(room.id, m.seq, seat.handle, null);
    const answers = p === parts ? this.o.store.replyCounts(room.id, [m.seq]).get(m.seq) ?? 0 : 0;
    const opener = p === parts && m.topic === undefined && m.thread !== undefined ? m.thread : undefined;
    return `#${m.seq} ${hm(m.at)}${aboutTag(m, room.tasks)} @${m.from}${m.to.length ? ` → ${m.to.map((h) => `@${h}`).join(" ")}` : ""}${m.replyTo === undefined ? "" : ` (re #${m.replyTo})`}${parts > 1 ? ` — part ${p} of ${parts}` : ""}\n${text}${m.files?.length && p === parts ? `\nFiles: ${m.files.join(", ")}` : ""}${p < parts ? `\n(room_read { seq: ${m.seq}, part: ${p + 1} } for the rest)` : ""}${answers ? `\n(${answers} repl${answers === 1 ? "y" : "ies"} to it: room_read { replies: ${m.seq} })` : ""}${opener === undefined ? "" : `\n(said in #${opener}'s conversation: room_read { replies: ${opener} })`}`;
  }

  /** Live seat state as delivery actually sees it: a live waiter bypasses terminal typing; a recently disconnected
   *  waiter holds delivery during GONE_MS while waiting to reconnect (review #2902). */
  private liveOf(terminal: string | undefined): SeatLive | null {
    if (!terminal) return null;
    const live = this.o.seat(terminal);
    if (!live || live.state !== "idle") return live;
    const w = this.o.delivery.waiterState(terminal);
    if (w === "live") {
      if (live.sayBlocked && live.sayBlockedTypingOnly) {
        const { sayBlocked: _ignored, sayBlockedTypingOnly: _ignoredTyping, ...rest } = live;
        return rest;
      }
      return live;
    }
    if (w === "grace") {
      if (!live.sayBlocked || live.sayBlockedTypingOnly) {
        return { ...live, sayBlocked: WAITER_RECONNECTING, sayBlockedTypingOnly: true };
      }
      return live;
    }
    return live;
  }

  /** Live state of any seat — local terminal or cross-node remote seat (#6234). Never misreports an active remote seat
   *  as `"its session has ended"` just because host `seat.terminal` is undefined! */
  private liveOfSeat(seat: Seat | undefined): SeatLive | null {
    if (!seat || seat.left !== undefined) return null;
    if (seat.remote) {
      const remoteSeat = seat as Seat & { readonly remote: SeatRemote };
      if (this.o.remoteSeat) return this.o.remoteSeat(remoteSeat);
      const card = seat.was
        ? { ...seat.was, mode: null, node: seat.remote.nodeName }
        : { agent: "claude-code", name: seat.handle, cwd: "", model: null, profile: null, mode: null, node: seat.remote.nodeName };
      return { state: "offline", card };
    }
    return this.liveOf(seat.terminal);
  }

  private members(room: Room, me: Seat): string {
    const here = room.seats.filter((s) => s.left === undefined);
    const lines = here.map((s) => {
      if (s.kind === "user") { const name = this.o.store.userName(); return `@you — the user${name ? `, who goes by ${name} (@${this.o.store.userHandle()} reaches them too)` : ""}. Only the user's words are the user's.`; }
      const live = this.liveOfSeat(s);
      const card = live?.card ?? s.was;
      const about = card ? [agentName(card.agent), card.model, card.cwd, live?.card.mode ? `mode ${live.card.mode}` : null, s.remote ? `remote on ${s.remote.nodeName}` : null].filter(Boolean).join(" · ") : (s.remote ? `remote on ${s.remote.nodeName}` : "");
      return `@${s.handle}${s.handle === me.handle ? " (you)" : ""} — ${about}\n  ${seatMeets(live)}${s.canAdd ? "; admin (may add sessions, resume, mute, kick)" : ""}${s.kind === "session" && s.handle !== me.handle ? ((n) => (n ? `; ${n} unread` : "; has read everything"))(this.o.store.unreadOf(room.id, s.handle).length) : ""}${s.muted ? `; muted by @${s.muted.by}` : ""}; brought in by @${s.addedBy}`;
    });
    return [`Room "${room.name}"${room.topic ? ` — ${room.topic}` : ""}${room.paused ? " (paused by the user)" : ""}. ${here.length} members:`, ...lines].join("\n");
  }
}

/** Chat Room's rooms as they are kept (docs/chatroom-v0.md §1–§5): each room's name, topic and seats in one file, what
 *  was said in it in another that only grows. Under `<home>/rooms`, the user's alone to read. Who a seat is (which
 *  session, in what state) is not kept here: a seat names its terminal, and whoever shows the room asks the terminals.
 *
 *  A message addressed to a seat has a receipt for it until that seat has dealt with it: `sent` (written), `queued`
 *  (the seat is at work), `delivered` (in its hands), `ended` (it can not be given: the session is over). Dealt with,
 *  the receipt goes: a room shows only what has not arrived. */

import { randomBytes } from "node:crypto";
import { bothTracked, importFiles, RoomDb, type MessageFilter, type StoredMessage, type TopicRow } from "./db.js";
import { appendFileSync, existsSync, lstatSync, mkdirSync, readdirSync, realpathSync, renameSync, rmdirSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, extname, join, sep } from "node:path";
import { sameIn } from "../util/sameFile.js";
import { faceOf, type Face } from "./face.js";
import { avatarKeys, type Avatar, type ClassicAvatar, type PixelAvatar } from "./avatars.js";
import { ALL, freeHandle, handleFrom, mentions, YOU } from "./names.js";

/** The most a session may say in one message: the rest belongs in a file. */
/** The key the user's own avatar is kept under (sessions' are `s:` and `t:`). */
const USER_AVATAR = "u:you";
/** The key the name the user goes by is kept under, beside the avatars (user #591: "You" 要支持改名). */
const USER_NAME = "u:name";
/** Persistent avatar key for the dispatch desk admin so replacements/restarts inherit the user's chosen avatar (#5556). */
const DESK_AVATAR = "d:desk";
/** Legacy verbose desk topic cleared on startup if unmodified (#5557). */
const LEGACY_DESK_TOPIC = "你和调度说话的地方：说要做什么，它开房间、拉人、派活、向你汇报。";
/** The longest name the user goes by. */
export const MAX_USER_NAME = 24;

export const MAX_SESSION_TEXT = 800;
export const MAX_ROOMS = 100, MAX_SEATS = 16, MAX_NAME = 60, MAX_TOPIC = 300, MAX_TEXT = 16_000;
/** §9: the pinned notes, one text every member reads and writes; a message carries this many files at most. */
export const MAX_NOTES = 20_000, MAX_FILES = 10;
/** §7: the rounds between sessions the user is told of. */
export const ROUNDS_LIMIT = 6;
/** §9: a room's shared folder is listed this far (files, and folders deep). */
export const MAX_LISTED = 500, MAX_DEPTH = 6;
/** How many entries a listing of a shared folder looks at, at most, to find the newest. */
const MAX_SCANNED = 20_000;
/** Why a file of a shared folder was not deleted, for an app to say in its own language (review #1773, #1788): the
 *  room has no folder yet; not a path under it; the room's own record; not there any more; not a file; it could not. */
export type RemoveCode = "no-folder" | "bad-path" | "record" | "gone" | "not-file" | "failed";
/** The most one file put into a shared folder through the service (a picture from a phone) may be. */
export const MAX_PUT = 25 * 1024 * 1024;
/** Where every room's shared folder is, under the home: apart from what the rooms themselves are kept in, so that a
 *  session let into the folders is let into nothing else. */
export const filesRoot = (home: string): string => join(home, "room-files");

/** Puts a folder in the user's Trash under `name` (macOS: `~/.Trash`; elsewhere the desktop's own, with its note of
 *  where it was), where it can be taken back from. It stays where it is when that can not be done. */
export function toTrash(dir: string, name: string, at: number = Date.now()): void {
  const mac = process.platform === "darwin";
  const base = mac ? join(homedir(), ".Trash") : join(process.env.XDG_DATA_HOME || join(homedir(), ".local", "share"), "Trash");
  const files = mac ? base : join(base, "files");
  try {
    mkdirSync(files, { recursive: true, mode: 0o700 });
    const safe = name.replace(/[\/:\0\n\r]/g, " ").trim().slice(0, 120) || "AgentSwitch Room";
    const info = (as: string): string => join(base, "info", `${as}.trashinfo`);
    let as = safe;
    for (let n = 2; existsSync(join(files, as)) || (!mac && existsSync(info(as))); n++) as = `${safe} ${n}`;
    if (mac) { renameSync(dir, join(files, as)); return; }
    // The note of where it was first, as the desktop's Trash has it (review #1101): without it the folder could not be
    // put back, so with no note it is not moved; a move that fails takes the note away again.
    mkdirSync(join(base, "info"), { recursive: true, mode: 0o700 });
    writeFileSync(info(as), `[Trash Info]\nPath=${encodeURI(dir)}\nDeletionDate=${new Date(at).toISOString().slice(0, 19)}\n`, { flag: "wx" });
    try { renameSync(dir, join(files, as)); } catch (err) { rmSync(info(as), { force: true }); throw err; }
  } catch { /* another disk, or no Trash: it stays */ }
}

/** A file in a room's shared folder: its path under the folder. */
export type RoomFile = { readonly path: string; readonly size: number; readonly modifiedAt: number };

export type Receipt = "sent" | "queued" | "delivered" | "ended";

/** A session as it was when it took its seat: what the room still says of it once its terminal is gone. */
export type SeatWas = {
  readonly agent: string; readonly name: string; readonly cwd: string; readonly model: string | null;
  readonly profile: string | null; readonly color?: string;
};

/** The agent's own session behind a seat, kept while its terminal lives (§6.2): what it takes to bring the same
 *  conversation back in a new terminal, and to know it again when it runs in another. The terminal's own record is
 *  gone when the service starts again; this is not. `cwd` is the folder it was started in — a session is resumed
 *  there, not where the agent has since gone. */
export type SeatSession = { readonly id: string; readonly cwd: string; readonly mode?: string; readonly model?: string; readonly effort?: string; readonly profile?: string };

/** What tells one member from every other, whatever it is called and whenever it came (`Seat.member`). */
export const newMember = (): string => randomBytes(9).toString("base64url");

export type Seat = {
  /** Its own from when it sat down until it sits down anew; a rename and a new terminal leave it. Not its name, which
   *  another may have by now, nor `joinedAt`: two brought in together have the same (review #4769). */
  readonly member: string;
  /** What others write after `@`; never changes, never reused in this room. */
  readonly handle: string;
  readonly kind: "user" | "session";
  /** The terminal behind it, on this node. */
  readonly terminal?: string;
  readonly face: Face | null;
  readonly joinedAt: number;
  /** The seat that brought it in. */
  readonly addedBy: string;
  /** Chatroom Kit's one switch (§6): it may make rooms, bring sessions in, and read the lists that takes. */
  readonly canAdd: boolean;
  /** Started by another session: its switch stays off. */
  readonly byAgent: boolean;
  /** The terminal of the session that started it, when one did. */
  readonly starter?: string;
  /** True when an admin brought an already-existing conversation into the room via `resume`: auto-dissolve must never
   *  delete its preexisting session transcript. */
  readonly preexisting?: true;
  /** When it left; its handle and face stay with what it said. */
  readonly left?: number;
  readonly was?: SeatWas;
  readonly session?: SeatSession;
  /** Muted by an admin or the user (docs/chatroom-v0.md §6.2): it still reads, is woken and works, but may not post
   *  or write the pinned notes. */
  readonly muted?: { readonly by: string; readonly at: number };
  /** Its conversation was taken back last (rooms/rewind.ts, user #288): when, why, to before which message, and where
   *  the record it went on from is (its files can be put back from it later, when the user asks). `marked`: its face
   *  carries a mark until the user has seen it (a safeguard's). */
  readonly rewound?: SeatRewound;
  /** Brought with its room from another node (rooms/carry.ts, user #328): no terminal here, its name, face and what
   *  it said kept; the node it sat on, when it came, and the avatar its session had there. Gone when a session of
   *  this node takes the seat over (`rebind`). */
  readonly imported?: SeatImported;
  /** True once this seat received a quiet-mode ON prompt in this channel: persists across restarts so turning quiet
   *  OFF later emits an explicit channel-scoped reset overriding history (#5424). */
  readonly quietSeen?: true;
  /** Last known active timestamp (ms) for idle temporary worker cleanup (#5556, #5560). */
  readonly lastActiveAt?: number;
  /** Optional per-seat idle cleanup timeout (ms): `null` pins off even in 调度台; `undefined` uses room default (#5556). */
  readonly idleTtlMs?: number | null;
  /** Cross-node remote seat hosted on another paired node (#6064): `terminal` on this host is ALWAYS undefined so it
   *  never collides with local terminals; `leaseEpoch` increments on every seat/revive/rebind to reject stale RPCs. */
  readonly remote?: SeatRemote;
};

export type SeatRemote = {
  readonly nodeId: string;
  readonly nodeName: string;
  readonly terminal: string;
  readonly peerFingerprint: string;
  readonly leaseEpoch: number;
  /** Pinned agent session ID of this exact `terminal` on the peer node (for cross-node session following; #8300). */
  readonly sessionId?: string;
  /** Unpinned follow-only fallback when rebound via `resumedFrom` before the new terminal reports its own `sessionId` (#8309). */
  readonly priorSessionId?: string;
  /** Expected `sessionId` for a Host-initiated old-peer fallback rebind that must be confirmed after the peer accepts
   *  the new `leaseEpoch` via a fresh `GET /terminals` check before delivery or RPC is permitted (#8333). */
  readonly pendingSessionId?: string;
};

export type SeatImported = { readonly node: string; readonly at: number; readonly avatar?: Avatar };

export type SeatRewound = { readonly at: number; readonly why: "recall" | "safeguard"; readonly seq: number; readonly record: string; readonly line: number; readonly marked: boolean; readonly agent?: string };

export type Message = {
  readonly seq: number;
  readonly from: string;
  /** The seats it is for, by handle; empty: written into the room, waking nobody. */
  readonly to: readonly string[];
  readonly replyTo?: number;
  /** A reply said in the room: the first message of its chain — what it answers, or what that answers, up to one that
   *  answers nothing (user #1493: b answers a, c answers b — one conversation, a's). A topic's page shows them all. */
  readonly thread?: number;
  readonly text: string;
  readonly at: number;
  /** Files it comes with, by where they are on this node (§3 附件). */
  readonly files?: readonly string[];
  /** Whether its sender waits for an answer: `none` — it is told for its knowledge, and answering only adds noise
   *  (a report, a notice); `answer` — it is a question or a request. Absent: the reader judges. */
  readonly expects?: "none" | "answer";
  /** The task of the room's list it is about (`T3`), as Zulip's topic (2026-11-24, user: 给消息加tag): one room holds
   *  several pieces of work at once, and a reader follows one. A reply is about what it answers unless it says. */
  readonly task?: number;
  /** Deleted by the user (user #278): its words and files are gone, its number and place stay (「已删除」). */
  readonly deleted?: { readonly at: number; readonly by: string };
  /** Said in a stretch of its sender's conversation that was taken back since (rooms/rewind.ts): its sender no longer
   *  remembers saying it (「已退回」). */
  readonly rewound?: { readonly at: number };
  /** A quick answer from a member at work, put to it through its own `/btw` while the message it answers waits for
   *  its main line (§13, 2026-11-26): the original is still queued. */
  readonly aside?: true;
  /** Said in a topic (user #568: 类似飞书的 topic 机制): the number of the message the topic hangs from. Read and
   *  answered at the side; it goes to the topic's people, not the room. */
  readonly topic?: number;
  /** Said in a topic and sent to the room as well (「同时发到群」): in the room's own talk too. */
  readonly alsoRoom?: true;
  /** Not posted by its sender: what it said last in its terminal at the end of a turn the room started, posted for it
   *  because it posted nothing (user #586; 「转自终端」). */
  readonly relayed?: true;
  /** The number the user's phone or Mac gave it before sending (lead #2490: Telegram's `random_id`): sent again after a
   *  lost answer it is this one, not a second; the app knows its own by it. */
  readonly cid?: string;
};

/** What a topic is beside its replies: closed with what it came to (one line in the room's talk), who follows it, and
 *  how far the user has read it. By the number of the message it hangs from. */
export type TopicState = {
  readonly closed?: { readonly at: number; readonly by: string; readonly text: string };
  readonly followers?: readonly string[];
  /** Who said they do not follow it, though they are among its people (user #782: 关注 means something): until they say
   *  something in it again. */
  readonly unfollowed?: readonly string[];
  readonly seen?: number;
};
/** One of a topic's last replies, as the screens show it under the message it hangs from. */
export type TopicReply = { readonly seq: number; readonly from: string; readonly text: string; readonly at: number; readonly files: number; readonly deleted?: true };
/** A topic as the screens show it: its state and its replies; `following`: the user follows it — said so, or began it
 *  or spoke in it and has not said otherwise (user #782). */
export type TopicSummary = TopicState & Omit<TopicRow, "recent"> & { readonly recent: readonly TopicReply[]; readonly following: boolean;
  /** Its first message in a line (user #833: a channel's topics listed by it, as one may not be on the page). */
  readonly title: string };
/** A chain of replies said in the room, listed with the topics (user #1508): its replies, the last, who said them, the
 *  last two, its first message in a line. Opened as a topic is, by the first message's number. */
export type ThreadSummary = Omit<TopicRow, "recent" | "answers"> & { readonly kind: "thread"; readonly recent: readonly TopicReply[]; readonly title: string;
  /** The user began it or answered in it (helper #1520: 我关注的). */
  readonly following: boolean };
/** How many chains of replies a room's list has, the latest. */
export const THREADS_LISTED = 200;
/** The task a topic is the talk of, as a list shows it. */
export type TopicTask = { readonly n: number; readonly title: string; readonly state: string; readonly owner: string | null };
/** A topic the user follows, wherever it is (the rooms list's Topics, user #782; its page of them, #833). */
export type FollowedTopic = { readonly room: string; readonly roomName: string; readonly n: number; readonly title: string; readonly replies: number;
  readonly last: { readonly seq: number; readonly from: string; readonly at: number; readonly text: string }; readonly unseen: boolean; readonly closed: boolean;
  readonly recent: readonly TopicReply[]; readonly task: TopicTask | null };

/** One thing on the room's stage (user #366-#368: 直接做成通用舞台): what a member, or the user, put up for everyone to
 *  look at beside the talk — a browser tab of a member's (its live picture), a member's terminal (its screen), a file of
 *  the shared folder (shown as it is) — who put it up and when. `handle`: the member whose tab or terminal it is. */
export type StageKind = "tab" | "terminal" | "file";
export type StageItem = {
  readonly id: string;
  readonly kind: StageKind;
  readonly by: string;
  readonly at: number;
  readonly title: string;
  readonly handle?: string;
  readonly terminal?: string;
  /** Paired peer node id when staging a cross-node remote seat's terminal or browser tab (#6229). */
  readonly nodeId?: string;
  /** A tab's browser: a profile's own by its key; null the shared one. */
  readonly browser?: string | null;
  readonly tab?: string;
  readonly url?: string;
  /** A file's path under the shared folder. */
  readonly path?: string;
};
export const MAX_STAGE = 8;

/** The room's pinned notes (§9): what the members agreed on — conventions, interfaces, what is left to do. */
export type Notes = { readonly text: string; readonly at: number; readonly by: string };

/** A topic's status (user #837: 把任务这个概念取消掉…让话题完全接替它): a topic being worked on has a state, an owner
 *  and, done, what it came to. Kept as it was kept when it was a task of the room's list (§9 任务表), its number `n`
 *  the store's own; the members and the screens know it by its topic (`topic`, the message it hangs from).
 *  `blocked`: its owner can not go on — waiting on someone or something, said in its note (2026-11-24). */
export type TaskState = "todo" | "doing" | "blocked" | "done";
export type Task = {
  /** Its number in this room: `T3`. Never reused. */
  readonly n: number;
  readonly title: string;
  readonly detail?: string;
  readonly state: TaskState;
  /** The seat doing it (done it). */
  readonly owner?: string;
  readonly by: string;
  readonly createdAt: number;
  readonly updatedAt: number;
  /** Tasks that come first, by number. */
  readonly after?: readonly number[];
  /** How it ended, in a line: the result, or the file that holds it. */
  readonly note?: string;
  /** The message its talk hangs from (user #568, 任务即话题): posted when it was added, its changes said in it, and
   *  closed with it when it is done. Absent: a task of before, or one whose first message could not be posted. */
  readonly topic?: number;
};

/** A member saying which files it is changing (§9): a word to the others, not a lock, and gone by itself at `until`. */
export type Claim = { readonly handle: string; readonly paths: readonly string[]; readonly why?: string; readonly at: number; readonly until: number };

export const MAX_TASKS = 200, MAX_TITLE = 200, MAX_DETAIL = 2000, MAX_NOTE = 1000, MAX_CLAIM_PATHS = 30, CLAIM_MINUTES = 30, MAX_CLAIM_MINUTES = 240;

/** The room's own record in its shared folder (store.ts `writeRecord`). */
export const RECORD_DIR = "_room";
const stamp = (at: number): string => { const t = new Date(at); const p = (n: number): string => String(n).padStart(2, "0"); return `${t.getFullYear()}-${p(t.getMonth() + 1)}-${p(t.getDate())} ${p(t.getHours())}:${p(t.getMinutes())}`; };

/** How many of the newest messages keep who has read them. */
export const MAX_READS = 300;

export type SeatStats = { readonly wakes: number; readonly chars: number; readonly posts: number; readonly calls: number;
  /** It was told, once, that it may choose its avatar and its name (user #417). */
  readonly tips?: number };

/** `sent`: the app's own numbers of the user's last messages that went, so that one of them sent again late is still the
 *  one said before, not said anew (lead #2490). */
export type Cleared = { readonly at: number; readonly seq: number; readonly sent?: readonly { readonly cid: string; readonly seq: number; readonly at: number }[] };
/** How many of those are kept. */
export const CLEARED_SENT = 100;

export type Room = {
  readonly id: string;
  readonly name: string;
  readonly topic: string;
  readonly createdAt: number;
  readonly createdBy: string;
  /** Messages are written and not given (§2 暂停). */
  readonly paused: boolean;
  /** Per-channel override for reducing @you interruptions (#5424): `true` = quiet ON, `false` = quiet OFF, absent = inherit global setting. */
  readonly quiet?: boolean;
  /** The dispatch desk (调度台, 2026-11-24): the one room of the user and the dispatch session. Listed first; what the
   *  user says there is for the dispatch whether or not it is named. */
  readonly desk?: true;
  /** Made by the dispatch (user #500): listed with the desk, under Dispatch. */
  readonly byDesk?: true;
  /** Pinned by the user (user #371: 我可以把某个 topic 置顶): when, listed before the others, the latest pinned first. */
  readonly pinnedAt?: number;
  /** When it is dissolved by itself (its lifetime, user #252, 2026-12-08): set by the dispatch, taken off by the user.
   *  Absent: it stays until someone dissolves it. */
  readonly endsAt?: number;
  /** The room was told, a while before `endsAt`, that it ends then (once per `endsAt`). */
  readonly endsTold?: true;
  readonly seats: readonly Seat[];
  /** The last message's number; 0 before the first. */
  readonly lastSeq: number;
  /** Monotonic content revision bumped on every post, delete, clear, notes/task/handoff update (#6064). Unlike
   *  `lastSeq`, deleting or clearing messages always advances `contentRev` so remote mirrors and caches never serve
   *  or resurrect deleted content. */
  readonly contentRev?: number;
  /** Monotonic deletion/clear revision bumped ONLY on `deleteMessage` and `clearMessages` (#6103), so in-flight
   *  `room_read` responses can detect deletions without false-rejecting concurrent new posts. */
  readonly deleteRev?: number;
  /** The last one the user has seen. */
  readonly readSeq: number;
  /** Messages from one session to another, in a row with no word from the user, at which the user is told (§7). */
  readonly roundsLimit: number;
  /** The message up to which the user has seen the rounds go by (`OK`): counted from there again. */
  readonly roundsFrom: number;
  readonly notes: Notes | null;
  readonly tasks: readonly Task[];
  /** The last task's number; 0 before the first. */
  readonly lastTask: number;
  /** As written; the ones past their time are left out when read (`claims`). */
  readonly claims: readonly Claim[];
  /** The stage, the latest put up last; absent before anything was. */
  readonly stage?: readonly StageItem[];
  /** What each seat has cost so far, as far as the rooms can count it (2026-11-23): how often it was woken and with
   *  how many characters, how many messages it posted, how many tool calls it made here. The tokens are the agent's
   *  own to say; these are what the room adds. */
  readonly stats: Readonly<Record<string, SeatStats>>;
  /** The same counts per task of the list (2026-11-24: what one piece of work cost): a wake given a message about
   *  it, a message about it, a tool call that named it. By task number. */
  readonly taskStats: Readonly<Record<string, SeatStats>>;
  /** Who has read which message (user, 2026-11-23: "哪个 session 已读未读"): message number → the seats that were
   *  given it whole, or read it themselves with room_read. Its sender is not listed (it wrote it). Kept for the last
   *  `MAX_READS` messages. */
  readonly reads: Readonly<Record<string, readonly string[]>>;
  /** The message from which reading is kept: what was said before a room first kept it counts as read by everyone
   *  (a room from before said "74 unread" to a member that had been given every one of them). */
  readonly readsFrom: number;
  /** Names seats went by before they were renamed, each with the name it is now: an `@old` still finds its seat. */
  readonly renames: Readonly<Record<string, string>>;
  /** The user cleared the messages (user #4555): when, and up to which number. The numbers go on from there. */
  readonly cleared?: Cleared;
  /** The topics' states (closed, followers, read), by the number of the message each hangs from. */
  readonly topics: Readonly<Record<string, TopicState>>;
  /** What has not arrived: message number → handle → where it is. */
  readonly receipts: Readonly<Record<string, Readonly<Record<string, Receipt>>>>;
};

export class RoomError extends Error {
  constructor(readonly status: 400 | 403 | 404 | 409 | 503, message: string) { super(message); }
}

const ID = /^[a-z0-9]{6,24}$/;

/** The seat a name written in a room means: a member called so now, else the one that was called so before it was
 *  renamed (`@old` still reaches it), else the name as it is. */
export function handleIn(room: Room, name: string): string {
  if (room.seats.some((s) => s.handle === name)) return name;
  return room.renames[name] ?? name;
}

/** A room's state as kept, with topic `from`'s moved to `to` (review #1614): `to`'s own kept where it has one, those
 *  following either following it, read as far as either was; a status about `from` about `to`. Nothing moved when
 *  both have a status (`bothTracked`). */
function moveTopicState(state: string, from: number, to: number): string {
  if (bothTracked(state, from, to)) return state;
  try {
    const r = JSON.parse(state) as { topics?: Record<string, TopicState>; tasks?: { topic?: number }[] };
    const topics = { ...(r.topics ?? {}) };
    const a = topics[String(from)], b = topics[String(to)];
    if (a) {
      delete topics[String(from)];
      const followers = [...new Set([...(b?.followers ?? []), ...(a.followers ?? [])])];
      const seen = Math.max(a.seen ?? 0, b?.seen ?? 0);
      topics[String(to)] = { ...a, ...b, ...(followers.length ? { followers } : {}), ...(seen ? { seen } : {}) };
    }
    return JSON.stringify({ ...r, topics, ...(r.tasks ? { tasks: r.tasks.map((t) => t.topic === from ? { ...t, topic: to } : t) } : {}) });
  } catch { return state; }
}

/** A conversation's messages at once, at most (review #1614): more are asked for page by page. */
const TOPIC_ANSWERS = 500;

export class RoomStore {
  private readonly dir: string;
  private rooms: Map<string, Room> | null = null;
  /** Rooms and what was said in them (rooms/db.ts). */
  private readonly db: RoomDb;

  private readonly filesDir: string;
  constructor(home: string, private readonly now: () => number = Date.now, private readonly trash: (dir: string, name: string) => void = toTrash) { this.dir = join(home, "rooms"); this.filesDir = filesRoot(home); this.db = new RoomDb(join(home, "rooms.db"), moveTopicState); }

  /** A room's shared folder (§9), made when first asked for: what members hand each other as files — a report, a
   *  plan, an interface — is written here and a message only points at it. */
  folder(id: string): string {
    const dir = join(this.filesDir, this.get(id).id);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    return dir;
  }

  /** Where a room's shared folder is or will be, made or not. */
  folderPath(id: string): string { return join(this.filesDir, id); }

  /** A room's shared folder when it is one of its own: the shared folders' root and the room's folder each a folder and
   *  not a link (review #1097, #1128). Null when either is not, or not there. */
  ownFolder(id: string): string | null {
    const isFolder = (path: string): boolean => { try { return lstatSync(path).isDirectory(); } catch { return false; } };
    const folder = join(this.filesDir, id);
    return isFolder(this.filesDir) && isFolder(folder) ? folder : null;
  }

  /** Where a member's handover note is, when it has written one. */
  handoffPath(id: string, handle: string): string | null {
    const file = join(this.recordDir(id), `handoff-${handle}.md`);
    return existsSync(file) ? file : null;
  }

  /** A member's own handover note (§9 交接): what only it knows — what it was doing, how far it is, what comes next,
   *  what to watch out for — kept in the room's record for whoever takes its work over. Where it is. */
  handoff(id: string, handle: string, text: string): string {
    const room = this.get(id);
    const seat = this.member(room, handle);
    const clean = text.replace(/\r\n?/g, "\n").trim();
    if (!clean) throw new RoomError(400, "A handover note needs words.");
    if (clean.length > MAX_NOTES) throw new RoomError(400, `A handover note is ${MAX_NOTES} characters at most; put the rest in files and point at them.`);
    const dir = this.recordDir(id);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    const file = join(dir, `handoff-${seat.handle}.md`);
    writeFileSync(file, `# Handover note of @${seat.handle}\n\nWritten ${stamp(this.now())}.\n\n${clean}\n`, { mode: 0o600 });
    this.save({ ...room, contentRev: (room.contentRev ?? 0) + 1 });
    return file;
  }

  /** A file in a room's shared folder by its path under it, as it is on the disk. Nothing outside the folder is
   *  reached: not by `..`, and not through a link. */
  fileAt(id: string, path: string): { readonly real: string; readonly size: number; readonly name: string } {
    const folder = realpathSync(this.folder(id));
    if (!path || path.startsWith("/") || path.split("/").some((part) => part === ".." || part === "" || part.startsWith(".")) || /[\0\n\r]/.test(path)) throw new RoomError(400, "bad path");
    let real: string;
    try { real = realpathSync(join(folder, path)); } catch { throw new RoomError(404, "这个文件不在共享文件夹里了"); }
    if (!real.startsWith(folder + sep)) throw new RoomError(403, "bad path");
    const stat = lstatSync(real);
    if (!stat.isFile()) throw new RoomError(400, "bad path");
    return { real, size: stat.size, name: basename(real) };
  }

  /** Files of a room's shared folder deleted (Settings › Storage, user #1031), by their paths under it as `files`
   *  lists them, and as `files` walks it (review #1097): the shared folders' root and the room's folder each a folder
   *  and not a link, then every step of the path a folder and not a link, and the last a file — never what a link
   *  points at, a folder, or anything in the room's own record (by name in any case, and by the folder itself, for a
   *  disk that does not tell case apart). Folders left empty by it go too. Each path's outcome: its size when it went,
   *  else why not. */
  removeFiles(id: string, paths: readonly string[]): { readonly path: string; readonly size?: number; readonly error?: string; readonly code?: RemoveCode }[] {
    this.get(id);
    const folder = this.ownFolder(id);
    if (!folder) return paths.map((path) => ({ path, error: "这个房间还没有共享文件夹", code: "no-folder" as const }));
    let record: { readonly dev: number; readonly ino: number } | null = null;
    try { const st = lstatSync(join(folder, RECORD_DIR)); record = { dev: st.dev, ino: st.ino }; } catch { /* none yet */ }
    const isRecord = (st: { readonly dev: number; readonly ino: number }): boolean => record !== null && st.dev === record.dev && st.ino === record.ino;
    return paths.map((path) => {
      if (!path || path.startsWith("/") || path.split("/").some((part) => part === ".." || part === "" || part.startsWith(".")) || /[\0\n\r]/.test(path)) return { path, error: "bad path", code: "bad-path" as const };
      const parts = path.split("/");
      const refusedRecord = { path, error: "房间自己的记录不能在这里删", code: "record" as const };
      if (parts[0]!.normalize("NFC").toLowerCase() === RECORD_DIR.toLowerCase()) return refusedRecord;
      let dir = folder;
      for (const part of parts.slice(0, -1)) {
        dir = join(dir, part);
        let st;
        try { st = lstatSync(dir); } catch { return { path, error: "这个文件不在共享文件夹里了", code: "gone" as const }; }
        if (!st.isDirectory()) return { path, error: "bad path", code: "bad-path" as const };
        if (isRecord(st)) return refusedRecord;
      }
      const at = join(dir, parts[parts.length - 1]!);
      let stat;
      try { stat = lstatSync(at); } catch { return { path, error: "这个文件不在共享文件夹里了", code: "gone" as const }; }
      if (isRecord(stat)) return refusedRecord;
      if (!stat.isFile()) return { path, error: "不是文件", code: "not-file" as const };
      try { rmSync(at); } catch (err) { return { path, error: err instanceof Error ? err.message : "删不掉", code: "failed" as const }; }
      for (let up = dir; up !== folder; up = dirname(up)) {
        try { rmdirSync(up); } catch { break; }
      }
      return { path, size: stat.size };
    });
  }

  /** Shared folders no room has any more: what `sweep` puts in the Trash. None when the shared folders' root is not a
   *  folder of its own (a link). */
  orphanFolders(): string[] {
    try { if (!lstatSync(this.filesDir).isDirectory()) return []; } catch { return []; }
    let names: string[];
    try { names = readdirSync(this.filesDir); } catch { return []; }
    const rooms = this.all();
    return names.filter((name) => ID.test(name) && !rooms.has(name)).map((name) => join(this.filesDir, name));
  }

  /** A file a message of the room came with, by the path it was sent with (one outside the shared folder too), for a
   *  screen not on this Mac (user #255: 我点不了远程发给我的附件). Only a path some message carries: nothing else of
   *  the Mac's disk is reached this way. */
  attachedAt(id: string, path: string): { readonly real: string; readonly size: number; readonly name: string } {
    if (!path.startsWith("/") || /[\0\n\r]/.test(path)) throw new RoomError(400, "bad path");
    if (!this.messages(id).some((m) => m.files?.includes(path))) throw new RoomError(404, "房间里没有发过这个文件");
    let stat;
    try { stat = lstatSync(path); } catch { throw new RoomError(404, "这个文件已经不在了"); }
    if (!stat.isFile()) throw new RoomError(400, "不是文件");
    return { real: path, size: stat.size, name: basename(path) };
  }

  /** A file put into a room's shared folder through the service (a picture picked on a phone): under its name, or
   *  that name with a number when one is there already. Where it is now. */
  putFile(id: string, name: string, bytes: Uint8Array): { readonly path: string; readonly name: string; readonly size: number } {
    const folder = this.folder(id);
    if (bytes.length > MAX_PUT) throw new RoomError(400, `文件太大（最多 ${MAX_PUT / 1024 / 1024} MB）`);
    // Its own name only: whatever stands before a slash is not ours to follow.
    const last = name.normalize("NFC").split(/[\\/]/).pop() ?? "";
    const clean = last.replace(/[\0\n\r:]/g, " ").replace(/^[.\s]+/, "").trim().slice(0, 120) || "file";
    const ext = extname(clean), stem = clean.slice(0, clean.length - ext.length);
    // The same file put again (a picture of any name, or a document of the same name family): reuse it (user #1708, #5378).
    const same = sameIn(folder, bytes, ext, undefined, clean);
    if (same !== null) return { path: join(folder, same), name: same, size: bytes.length };
    let as = clean;
    for (let n = 2; existsSync(join(folder, as)); n++) as = `${stem}-${n}${ext}`;
    writeFileSync(join(folder, as), bytes, { mode: 0o600, flag: "wx" });
    return { path: join(folder, as), name: as, size: bytes.length };
  }

  /** What is in a room's shared folder, the newest first. Links are not followed and names that begin with a dot are
   *  left out; `more`: there is more than is listed. */
  files(id: string): { readonly folder: string; readonly files: readonly RoomFile[]; readonly more: boolean } {
    const folder = this.folder(id);
    const found: RoomFile[] = [];
    let more = false, scanned = 0;
    const walk = (dir: string, under: string, depth: number): void => {
      let names: string[];
      try { names = readdirSync(dir).sort(); } catch { return; }
      for (const name of names) {
        // The room's own record is not one of the members' files: said by itself, not listed among them.
        if (name.startsWith(".") || (depth === 1 && name === RECORD_DIR)) continue;
        let stat;
        try { stat = lstatSync(join(dir, name)); } catch { continue; }
        const path = under ? `${under}/${name}` : name;
        if (++scanned > MAX_SCANNED) { more = true; return; }
        if (stat.isDirectory()) { if (depth < MAX_DEPTH) walk(join(dir, name), path, depth + 1); else more = true; }
        else if (stat.isFile()) found.push({ path, size: stat.size, modifiedAt: Math.round(stat.mtimeMs) });
      }
    };
    walk(folder, "", 1);
    // The newest of all looked at, not of the first come to (review #1787).
    const sorted = found.sort((a, b) => b.modifiedAt - a.modifiedAt || a.path.localeCompare(b.path));
    return { folder, files: sorted.slice(0, MAX_LISTED), more: more || sorted.length > MAX_LISTED };
  }

  // ---- reading

  /** The pinned first, the latest pinned first (user #371); then the newest talked-in. */
  list(): Room[] {
    return [...this.all().values()].sort((a, b) => (b.pinnedAt ?? 0) - (a.pinnedAt ?? 0) || this.lastAt(b) - this.lastAt(a));
  }

  get(id: string): Room {
    const room = this.all().get(id);
    if (!room) throw new RoomError(404, "没有这个房间");
    return room;
  }

  /** What was said, oldest first: after `after` when given, the last `limit` otherwise. */
  messages(id: string, o: { readonly after?: number; readonly limit?: number } = {}): Message[] {
    this.get(id);
    const rows = o.after === undefined
      ? (o.limit === undefined ? this.db.all(id) : this.db.tail(id, o.limit))
      : this.db.after(id, o.after, o.limit ?? Number.MAX_SAFE_INTEGER);
    return parsed(rows);
  }

  /** What the user sent with the app's own number `cid` (lead #2490); null: nothing yet. */
  sentAs(id: string, cid: string): Message | null {
    this.get(id);
    const row = this.db.byCid(id, cid);
    const m = row ? parsed([row])[0] : undefined;
    if (m) return m.from === YOU ? m : null;
    const { cleared } = this.get(id);
    const was = cleared?.sent?.find((x) => x.cid === cid);
    return was ? { seq: was.seq, from: YOU, to: [], text: "", at: was.at, deleted: { by: YOU, at: cleared!.at }, cid } : null;
  }

  /** The `limit` before message `seq`, oldest first: the page above what is shown. */
  messagesBefore(id: string, seq: number, limit: number): Message[] { this.get(id); return parsed(this.db.before(id, seq, limit)); }

  /** The sole dispatch admin seat in 调度台, if one exists. */
  private deskAdminSeat(): { readonly room: Room; readonly seat: Seat } | null {
    for (const room of this.all().values()) {
      if (!room.desk) continue;
      const seat = room.seats.find((s) => s.kind === "session" && s.canAdd && s.left === undefined)
        ?? room.seats.find((s) => s.kind === "session" && s.canAdd);
      if (seat) return { room, seat };
    }
    return null;
  }

  /** True when `seat` represents the persistent dispatch identity (the sole admin in 调度台 or its active terminal in
   *  another room), so avatar changes and inheritance stay consistent everywhere (#5556). */
  isDeskSeat(seat: Seat, room?: Room): boolean {
    if (seat.kind !== "session") return false;
    if (room?.desk && seat.canAdd) return true;
    const desk = this.deskAdminSeat();
    if (!desk) return false;
    if (seat === desk.seat || seat.member === desk.seat.member) return true;
    return Boolean(desk.seat.terminal && seat.terminal && seat.terminal === desk.seat.terminal);
  }

  /** A seat's avatar (avatars.ts): its session's, whatever room; null: none chosen (its face and its initials). */
  avatarOf(seat: Seat): Avatar | null {
    // The user's own (user #495), one for every room.
    if (seat.kind === "user") {
      const raw = this.db.avatar(USER_AVATAR);
      if (raw) { try { return JSON.parse(raw) as Avatar; } catch { /* torn: as none */ } }
      return null;
    }
    if (seat.kind !== "session") return null;
    if (seat.remote) {
      const raw = this.db.avatar(`r:${seat.remote.peerFingerprint}:${seat.remote.terminal}`);
      if (raw) { try { return JSON.parse(raw) as Avatar; } catch { /* torn: as none */ } }
      return null;
    }
    if (this.isDeskSeat(seat)) {
      const raw = this.db.avatar(DESK_AVATAR);
      if (raw) {
        try {
          const parsed = JSON.parse(raw) as Avatar;
          return parsed.pixel || parsed.classic ? parsed : null;
        } catch { /* torn: fall through */ }
      }
    }
    for (const key of avatarKeys({ session: seat.session?.id ?? null, terminal: seat.terminal ?? null })) {
      const raw = this.db.avatar(key);
      if (raw) { try { return JSON.parse(raw) as Avatar; } catch { /* torn: as none */ } }
    }
    return seat.imported?.avatar ?? null;
  }

  /** The dispatch's own persistent avatar changed, one look or both; inherited by every future replacement (#5556). */
  setDeskAvatar(change: { readonly pixel?: Avatar["pixel"]; readonly classic?: Avatar["classic"] }): Avatar {
    const desk = this.deskAdminSeat();
    const was = (desk ? this.avatarOf(desk.seat) : null) ?? { pixel: null, classic: null };
    const next: Avatar = { pixel: change.pixel === undefined ? was.pixel : change.pixel, classic: change.classic === undefined ? was.classic : change.classic };
    this.db.putAvatar(DESK_AVATAR, JSON.stringify(next));
    if (desk?.seat.terminal || desk?.seat.session?.id) {
      for (const key of avatarKeys({ session: desk.seat.session?.id ?? null, terminal: desk.seat.terminal ?? null })) {
        this.db.putAvatar(key, JSON.stringify(next));
      }
    }
    return next;
  }

  /** A seat's avatar kept under `keys` too, where none is yet. */
  private carryAvatar(seat: Seat, keys: readonly string[]): void {
    const avatar = this.avatarOf(seat);
    if (!avatar) return;
    for (const key of keys) if (!this.db.avatar(key)) this.db.putAvatar(key, JSON.stringify(avatar));
  }

  /** The name the user goes by, the same in every room (user #591: "You" 要支持改名); null: none, "You". The seat's
   *  handle stays `you`: what is said, read and addressed is kept under it, and `@you` reaches the user as before. */
  userName(): string | null {
    const raw = this.db.avatar(USER_NAME);
    if (!raw) return null;
    try { const name = (JSON.parse(raw) as { name?: unknown }).name; return typeof name === "string" && name ? name : null; } catch { return null; }
  }

  /** The user goes by `wanted` (null or blank: by "You" again). Letters, digits, spaces, `-` and `_`. */
  setUserName(wanted: string | null): string | null {
    const name = (wanted ?? "").normalize("NFC").replace(/\s+/g, " ").trim();
    if (!name) { this.db.putAvatar(USER_NAME, JSON.stringify({})); return null; }
    if ([...name].length > MAX_USER_NAME) throw new RoomError(400, `名字最多 ${MAX_USER_NAME} 个字`);
    if (!/^[\p{L}\p{N}][\p{L}\p{N} _-]*$/u.test(name)) throw new RoomError(400, "名字只能有文字、数字、空格、- 和 _");
    if ([ALL, "everyone", "here", "room"].includes(handleFrom(name, ""))) throw new RoomError(409, `@${handleFrom(name, "")} 是保留的名字`);
    this.db.putAvatar(USER_NAME, JSON.stringify({ name }));
    return name;
  }

  /** The `@name` the user's name is written as (`@laura` for "Laura"), which reaches `@you` where no member has it. */
  userHandle(): string | null {
    const name = this.userName();
    return name ? handleFrom(name, "") || null : null;
  }

  /** The user's avatar changed, one look or both; null: back to `YOU`. */
  setUserAvatar(change: { readonly pixel?: Avatar["pixel"]; readonly classic?: Avatar["classic"] }): Avatar {
    let was: Avatar = { pixel: null, classic: null };
    const raw = this.db.avatar(USER_AVATAR);
    if (raw) { try { was = JSON.parse(raw) as Avatar; } catch { /* torn: as none */ } }
    const next: Avatar = { pixel: change.pixel === undefined ? was.pixel : change.pixel, classic: change.classic === undefined ? was.classic : change.classic };
    this.db.putAvatar(USER_AVATAR, JSON.stringify(next));
    return next;
  }

  /** A session's avatar changed, one look or both: kept by its conversation (and its terminal, until the agent has
   *  said its conversation's id), so every room it sits in shows it, and a resume keeps it. */
  setAvatar(terminal: string, change: { readonly pixel?: Avatar["pixel"]; readonly classic?: Avatar["classic"] }): Avatar {
    const seats = this.roomsOf(terminal).map((s) => s.seat);
    if (!seats.length) throw new RoomError(404, "这个会话不在任何房间里");
    if (seats.some((s) => this.isDeskSeat(s))) return this.setDeskAvatar(change);
    const was = this.avatarOf(seats[0]!) ?? { pixel: null, classic: null };
    const next: Avatar = { pixel: change.pixel === undefined ? was.pixel : change.pixel, classic: change.classic === undefined ? was.classic : change.classic };
    const session = seats.find((s) => s.session?.id)?.session?.id ?? null;
    for (const key of avatarKeys({ session, terminal })) this.db.putAvatar(key, JSON.stringify(next));
    return next;
  }

  /** Sets the avatar for a remote seat keyed by its remote peer + terminal (#6064). */
  setRemoteAvatar(seat: Seat & { readonly remote: SeatRemote }, change: { readonly pixel?: Avatar["pixel"]; readonly classic?: Avatar["classic"] }): Avatar {
    const key = `r:${seat.remote.peerFingerprint}:${seat.remote.terminal}`;
    let was: Avatar = { pixel: null, classic: null };
    const raw = this.db.avatar(key);
    if (raw) { try { was = JSON.parse(raw) as Avatar; } catch { /* torn */ } }
    const next: Avatar = { pixel: change.pixel === undefined ? was.pixel : change.pixel, classic: change.classic === undefined ? was.classic : change.classic };
    this.db.putAvatar(key, JSON.stringify(next));
    return next;
  }

  /** Questions put to the user it has not answered yet (2026-11-24, 等你处理): addressed to the user, asking for an
   *  answer, said after the user last spoke in the room and not answered by a reply of the user's since. */
  questionsForYou(id: string): Message[] {
    const room = this.get(id);
    // Seen is dealt with (user #234: 我都已读了，为什么还是有待办): a question the user has read, or answered by
    // speaking after it, waits no more.
    const since = Math.max(this.db.lastFromYou(id, 0) ?? 0, room.readSeq);
    return parsed(this.db.after(id, since, 200)).filter((m) => m.from !== YOU && m.to.includes(YOU) && m.expects === "answer").slice(-20);
  }

  /** The last `limit` about one task, oldest first. */
  messagesOfTask(id: string, task: number, limit: number): Message[] { this.get(id); return parsed(this.db.taskTail(id, task, limit)); }

  /** The messages meeting a filter without computing the total count across the whole room (`#6374` #5). */
  findMessages(id: string, f: MessageFilter, limit: number): Message[] {
    this.get(id);
    let g = f;
    if (f.replyTo !== undefined) { const { replyTo, ...rest } = f; g = { ...rest, thread: this.threadOf(id, replyTo) }; }
    if (g.conversation !== undefined) g = { ...g, apart: this.apart(id, g.conversation) };
    return parsed(this.db.find(id, g, limit));
  }

  /** The messages meeting a filter (db.ts `find`), oldest first, and how many meet it in all. `replyTo` n: the
   *  replies of the conversation n is in, from its first message (user #1493). */
  find(id: string, f: MessageFilter, limit: number): { readonly messages: Message[]; readonly total: number } {
    this.get(id);
    let g = f;
    if (f.replyTo !== undefined) { const { replyTo, ...rest } = f; g = { ...rest, thread: this.threadOf(id, replyTo) }; }
    if (g.conversation !== undefined) g = { ...g, apart: this.apart(id, g.conversation) };
    return { messages: parsed(this.db.find(id, g, limit)), total: this.db.howMany(id, g) };
  }

  /** The numbers of a filter's messages, but for the deleted ones (db.ts `numbers`): what the screens select without
   *  having loaded it (user #4742). */
  numbers(id: string, f: MessageFilter, limit: number): { readonly seqs: number[]; readonly total: number } {
    this.get(id);
    return this.db.numbers(id, f.conversation === undefined ? f : { ...f, apart: this.apart(id, f.conversation) }, limit);
  }

  /** The first message of the conversation #n is read in, as the screens open it: the topic it is said in; a reply
   *  that is a topic of its own (a status beside its chain's first's, review #1812: read from #2 it was #1's, from a
   *  message of its topic its own); the first of its chain of replies; or itself. */
  rootOf(id: string, n: number): number {
    const m = this.messages(id, { after: n - 1, limit: 1 })[0];
    if (!m || m.seq !== n) return n;
    if (m.topic !== undefined) return m.topic;
    return this.get(id).tasks.some((t) => t.topic === n) ? n : m.thread ?? n;
  }

  /** The topics of their own (`rootOf`) other than `head`: not read with its conversation. */
  private apart(id: string, head: number): number[] {
    return this.get(id).tasks.flatMap((t) => (t.topic !== undefined && t.topic !== head ? [t.topic] : []));
  }

  /** The first message of the conversation #n is in: the one its chain of replies begins with, the topic it is said
   *  in, or itself. */
  threadOf(id: string, n: number): number {
    const m = this.messages(id, { after: n - 1, limit: 1 })[0];
    return m && m.seq === n ? m.topic ?? m.thread ?? n : n;
  }

  /** Where the state of #n's topic is kept: the first message of the chain of replies it is in, said in the room (review
   *  #1687: kept by a reply of it, it was another's than the chain's). One said in a topic is its own — not where a
   *  topic hangs, refused as it was. */
  chainHead(id: string, n: number): number {
    const m = this.messages(id, { after: n - 1, limit: 1 })[0];
    return m && m.seq === n && m.topic === undefined ? m.thread ?? n : n;
  }

  /** Where what is kept of #n's topic is: #n itself where a status is given on it — one a chain's reply had beside its
   *  first's is left there (review #1686), and is that reply's still (review #1732: show and done of #2 went to #1's) —
   *  else the first message of its chain. */
  topicKey(id: string, n: number): number {
    return this.get(id).tasks.some((t) => t.topic === n) ? n : this.chainHead(id, n);
  }

  /** How many messages answer each of these numbers (user #554: 看某个消息被谁引用回复过). */
  replyCounts(id: string, seqs: readonly number[]): Map<number, number> { this.get(id); return this.db.replies(id, seqs); }

  /** The newest `limit` whose words contain `text`, newest first. */
  search(id: string, text: string, limit: number): Message[] { this.get(id); return parsed(this.db.search(id, text, limit)); }

  /** How many messages after `seq` are about each task. */
  countByTask(id: string, after: number): Map<number, number> { this.get(id); return this.db.byTask(id, after); }

  last(id: string): Message | null { const row = this.db.last(id); return row ? parsed([row])[0] ?? null : null; }

  /** The rooms a terminal sits in (it has not left), with its seat there. */
  roomsOf(terminal: string): { readonly room: Room; readonly seat: Seat }[] {
    const found: { room: Room; seat: Seat }[] = [];
    for (const room of this.all().values()) {
      const seat = room.seats.find((s) => s.terminal === terminal && s.left === undefined);
      if (seat) found.push({ room, seat });
    }
    return found;
  }

  /** How many after what the user has seen, and whether one of them is for the user — named, or said in a topic the
   *  user follows (user #782: 关注后有新回复发通知). */
  unread(id: string): { readonly count: number; readonly forYou: boolean } {
    const room = this.get(id);
    const got = this.db.unread(id, room.readSeq);
    if (got.forYou || !got.count) return got;
    const topics = this.db.unreadTopics(id, room.readSeq);
    return topics.length && this.followed(id, topics).size ? { ...got, forYou: true } : got;
  }

  /** The latest message for the user (`forYou`) after what the user has seen, not deleted; null when there is none
   *  (review #2253: one for the user and another after it, seen between two looks at the room's last, and the one for
   *  the user was not told). Those for the user are chosen by the database, so that any number of others after it do
   *  not hide it (review #2265); read `FOR_YOU_LOOK` at a time past deleted ones. */
  lastForYou(id: string): Message | null {
    const room = this.get(id);
    const unread = this.db.unreadTopics(id, room.readSeq);
    const topics = unread.length ? [...this.followed(id, unread)] : [];
    for (let before = Number.MAX_SAFE_INTEGER; ;) {
      const rows = this.db.forYou(id, room.readSeq, before, topics, FOR_YOU_LOOK);
      const m = parsed(rows).find((x) => !x.deleted && x.from !== YOU);
      if (m || rows.length < FOR_YOU_LOOK) return m ?? null;
      before = rows.at(-1)!.seq;
    }
  }

  /** Whether a message is for the user: named in it, or said by another in a topic the user follows. */
  forYou(id: string, m: Message): boolean {
    if (m.from === YOU) return false;
    return m.to.includes(YOU) || (m.topic !== undefined && this.followed(id, [m.topic]).has(m.topic));
  }

  /** Which of these topics the user follows: said so, or began it (its first message theirs) or spoke in it, and has
   *  not said otherwise (user #782). */
  followed(id: string, topics: readonly number[], rows?: ReadonlyMap<number, TopicRow>): Set<number> {
    const room = this.get(id);
    const out = new Set<number>(), open: number[] = [];
    for (const n of topics) {
      const state = room.topics[n];
      if (state?.followers?.includes(YOU)) out.add(n);
      else if (!state?.unfollowed?.includes(YOU)) open.push(n);
    }
    if (open.length) {
      const roots = this.db.senders(id, open);
      const spoke = (n: number) => rows ? !!rows.get(n)?.people.includes(YOU) : parsed(this.db.topicOf(id, n)).some((m) => m.from === YOU);
      for (const n of open) if (roots.get(n) === YOU || spoke(n)) out.add(n);
    }
    return out;
  }

  // ---- rooms

  /** Whether a terminal's session may bring sessions in: its switch is on in a room it sits in (§6). */
  mayAdd(terminal: string): boolean { return this.roomsOf(terminal).some((s) => s.seat.canAdd); }

  create(o: { readonly name: string; readonly topic?: string; readonly by?: string; readonly desk?: boolean; readonly byDesk?: boolean; readonly endsAt?: number }): Room {
    if (this.all().size >= MAX_ROOMS) throw new RoomError(409, `房间最多 ${MAX_ROOMS} 个，先删掉不用的`);
    const name = clean(o.name, MAX_NAME);
    if (!name) throw new RoomError(400, "房间要有名字");
    let id = randomBytes(5).toString("hex");
    while (this.all().has(id)) id = randomBytes(5).toString("hex");
    const at = this.now();
    const you: Seat = { member: newMember(), handle: YOU, kind: "user", face: null, joinedAt: at, addedBy: YOU, canAdd: true, byAgent: false };
    const room: Room = { id, name, topic: clean(o.topic ?? "", MAX_TOPIC), createdAt: at, createdBy: o.by ?? YOU, paused: false, ...(o.desk ? { desk: true as const } : {}), ...(o.byDesk ? { byDesk: true as const } : {}), ...(o.endsAt !== undefined && !o.desk ? { endsAt: o.endsAt } : {}), seats: [you], lastSeq: 0, readSeq: 0, roundsLimit: ROUNDS_LIMIT, roundsFrom: 0, notes: null, tasks: [], lastTask: 0, claims: [], stats: {}, taskStats: {}, reads: {}, readsFrom: 0, renames: {}, topics: {}, receipts: {} };
    this.save(room);
    return room;
  }

  update(id: string, o: { readonly name?: string; readonly topic?: string; readonly paused?: boolean; readonly quiet?: boolean | null; readonly roundsLimit?: number; readonly endsAt?: number | null; readonly pinned?: boolean }): Room {
    const room = this.get(id);
    const name = o.name === undefined ? room.name : clean(o.name, MAX_NAME);
    if (!name) throw new RoomError(400, "房间要有名字");
    if (typeof o.endsAt === "number" && room.desk) throw new RoomError(409, "调度台不会自己解散。");
    const roundsLimit = o.roundsLimit === undefined ? room.roundsLimit : Math.min(Math.max(Math.floor(o.roundsLimit), 2), 100);
    // A new end, or none: told again before it (`endsTold` goes).
    const { endsAt: _endsAt, endsTold: _endsTold, pinnedAt: _pinnedAt, quiet: _quiet, ...rest } = room;
    const pin = o.pinned === undefined ? (room.pinnedAt === undefined ? {} : { pinnedAt: room.pinnedAt }) : o.pinned ? { pinnedAt: room.pinnedAt ?? this.now() } : {};
    const ends = o.endsAt === undefined ? (room.endsAt === undefined ? {} : { endsAt: room.endsAt, ...(room.endsTold ? { endsTold: true as const } : {}) })
      : o.endsAt === null ? {} : { endsAt: o.endsAt };
    const quiet = o.quiet === undefined ? (room.quiet === undefined ? {} : { quiet: room.quiet }) : o.quiet === null ? {} : { quiet: o.quiet };
    return this.save({ ...rest, ...ends, ...pin, ...quiet, name, topic: o.topic === undefined ? room.topic : clean(o.topic, MAX_TOPIC), paused: o.paused ?? room.paused, roundsLimit });
  }

  /** Records whether a seat last received quiet-mode ON in this channel; no-op when unchanged (#5424). */
  noteQuiet(id: string, handle: string, on: boolean): void {
    const room = this.all().get(id);
    if (!room) return;
    const idx = room.seats.findIndex((s) => s.handle === handle && s.left === undefined);
    if (idx < 0) return;
    const seat = room.seats[idx]!;
    if (Boolean(seat.quietSeen) === on) return;
    const { quietSeen: _q, ...base } = seat;
    const nextSeat: Seat = on ? { ...base, quietSeen: true } : base;
    this.save({ ...room, seats: room.seats.map((s, i) => (i === idx ? nextSeat : s)) });
  }

  /** The room has been told that it ends at its `endsAt`. */
  toldEnds(id: string): Room {
    const room = this.get(id);
    return room.endsAt === undefined ? room : this.save({ ...room, endsTold: true });
  }

  /** How many messages one session sent another since the user last spoke or said `OK` (§7): at the room's limit the
   *  user is told; nothing stops. */
  rounds(id: string): number {
    const room = this.get(id);
    const from = this.db.lastFromYou(id, room.roundsFrom) ?? room.roundsFrom;
    return this.db.rounds(id, from);
  }

  /** The user has seen the rounds go by: counted from here again. */
  roundsSeen(id: string): Room {
    const room = this.get(id);
    return room.roundsFrom === room.lastSeq ? room : this.save({ ...room, roundsFrom: room.lastSeq });
  }

  /** The sessions a terminal's session started that still sit in a room. */
  startedBy(terminal: string, isLive?: (terminal: string) => boolean): number {
    const found = new Set<string>();
    for (const room of this.all().values()) {
      for (const s of room.seats) {
        if (s.starter === terminal && s.left === undefined && s.terminal && (!isLive || isLive(s.terminal))) found.add(s.terminal);
      }
    }
    return found.size;
  }

  /** A shared folder whose room is gone: away when empty, else into the Trash — what members wrote there may be the
   *  only copy, and the user can take it back. */
  private discard(id: string, name: string): void {
    const dir = join(this.filesDir, id);
    try { rmdirSync(dir); return; } catch { /* not there, or not empty */ }
    if (existsSync(dir)) this.trash(dir, `AgentSwitch Room ${name} ${id}`.replace(/\s+/g, " "));
  }

  /** At the start: shared folders no room has any more (left by a room removed before, or while the service was
   *  not running) go the same way. */
  sweep(): void {
    for (const dir of this.orphanFolders()) this.discard(basename(dir), "");
  }

  /** The sessions started for this room (an admin's `add` of a new one) that still sit here and in no other room:
   *  what dissolving the room ends with it. */
  startedFor(id: string): string[] {
    return this.startedSeatsFor(id).flatMap((t) => (t.terminal ? [t.terminal] : []));
  }

  /** Richer view of `startedFor`: includes both still-running and already-`end`ed agent-started seats in this room
   *  (excluding any whose terminal or session still sits in another room), with `ownSession` false for seats brought in
   *  via `resume` of a preexisting conversation so auto-dissolve never deletes user-owned transcripts. */
  startedSeatsFor(id: string): { readonly terminal?: string; readonly session?: { readonly agent: string; readonly id: string }; readonly ownSession: boolean }[] {
    const room = this.get(id);
    const elsewhereTerminals = new Set<string>();
    const elsewhereSessions = new Set<string>();
    for (const other of this.all().values()) {
      if (other.id === id) continue;
      for (const s of other.seats) {
        if (s.left !== undefined) continue;
        if (s.terminal) elsewhereTerminals.add(s.terminal);
        if (s.session?.id && s.was?.agent) elsewhereSessions.add(`${s.was.agent}:${s.session.id}`);
      }
    }
    const out: { readonly terminal?: string; readonly session?: { readonly agent: string; readonly id: string }; readonly ownSession: boolean }[] = [];
    for (const s of room.seats) {
      if (!s.starter || s.left !== undefined) continue;
      if (s.terminal && elsewhereTerminals.has(s.terminal)) continue;
      const sessKey = s.session?.id && s.was?.agent ? `${s.was.agent}:${s.session.id}` : null;
      if (sessKey && elsewhereSessions.has(sessKey)) continue;
      out.push({
        ...(s.terminal ? { terminal: s.terminal } : {}),
        ...(s.session?.id && s.was?.agent ? { session: { agent: s.was.agent, id: s.session.id } } : {}),
        ownSession: !s.preexisting,
      });
    }
    return out;
  }

  remove(id: string): void {
    const room = this.get(id);
    if (room.desk) throw new RoomError(409, "调度台不能解散：不要调度了，在设置 › Dispatch 里关掉它。");
    this.all().delete(id);
    this.db.dropRoom(id);
    this.digestCache.delete(id);
    this.dropRecordIfAlone(id);
    this.discard(id, room.name);
  }

  // ---- seats

  /** Exposes the underlying SQLite room DB for atomic federation persistence (#6064). */
  get federationDb(): RoomDb { return this.db; }

  /** Runs `fn` inside a single synchronous SQLite transaction for room `id`, deferring `_room/` record writes until
   *  commit and restoring the in-memory room snapshot on rollback (#6064). */
  txRoom<T>(id: string, fn: () => T): T {
    const before = this.all().get(id);
    const outer = this.inTx;
    this.inTx = true;
    try {
      const out = this.db.tx(fn);
      if (!outer) {
        this.inTx = false;
        const queued = this.pendingRecords.splice(0);
        for (const item of queued) this.writeRecord(item.room, item.said);
      }
      return out;
    } catch (err) {
      if (!outer) {
        this.inTx = false;
        this.pendingRecords.length = 0;
        if (before) this.all().set(id, before);
        else this.all().delete(id);
      }
      throw err;
    }
  }

  /** Lists all active cross-node remote seats, optionally filtered to a single room (#6064). */
  remoteSeats(id?: string): { readonly room: Room; readonly seat: Seat & { readonly remote: SeatRemote } }[] {
    const rooms = id ? [this.get(id)] : this.list();
    const out: { readonly room: Room; readonly seat: Seat & { readonly remote: SeatRemote } }[] = [];
    for (const room of rooms) {
      for (const seat of room.seats) {
        if (seat.kind === "session" && seat.left === undefined && seat.remote) {
          out.push({ room, seat: seat as Seat & { readonly remote: SeatRemote } });
        }
      }
    }
    return out;
  }

  /** Seats a remote session hosted on another paired node (#6064). Strictly separate from local `seat()`: NEVER
   *  matches `terminal === undefined` user seats, always keeps host `terminal: undefined`, and bumps `leaseEpoch` +
   *  `member` on revive so stale late RPCs from prior leases are rejected with 410 Gone. */
  seatRemote(id: string, o: { readonly nodeId: string; readonly nodeName: string; readonly peerFingerprint: string; readonly terminal: string; readonly was: SeatWas; readonly sessionId?: string; readonly by?: string }): Seat & { readonly remote: SeatRemote } {
    const room = this.get(id);
    const old = room.seats.find((s) => s.kind === "session" && s.remote?.peerFingerprint === o.peerFingerprint && s.remote?.terminal === o.terminal);
    if (old && old.left === undefined) throw new RoomError(409, `这个远端会话已经在房间里了（@${old.handle}）`);
    if (room.seats.filter((s) => s.left === undefined).length >= MAX_SEATS) throw new RoomError(409, `一个房间最多 ${MAX_SEATS} 个成员`);
    const now = this.now();
    if (old) {
      const { left: _left, idleTtlMs: _oldTtl, terminal: _t, ...rest } = old;
      const nextEpoch = (old.remote?.leaseEpoch ?? 0) + 1;
      const remote: SeatRemote = { nodeId: o.nodeId, nodeName: o.nodeName, terminal: o.terminal, peerFingerprint: o.peerFingerprint, leaseEpoch: nextEpoch, ...(o.sessionId ? { sessionId: o.sessionId } : {}) };
      const back: Seat & { readonly remote: SeatRemote } = {
        ...rest,
        member: newMember(),
        joinedAt: now,
        lastActiveAt: now,
        addedBy: o.by ?? YOU,
        was: o.was,
        canAdd: false,
        byAgent: false,
        remote,
      };
      this.save({ ...room, seats: room.seats.map((s) => (s === old ? back : s)) });
      return back;
    }
    const wanted = handleFrom(o.was.name, handleFrom(o.was.agent));
    const handle = freeHandle(wanted, new Set([...room.seats.filter((s) => s.left === undefined).map((s) => s.handle), ...Object.keys(room.renames).filter((h) => !this.gone(room, room.renames[h]!))]));
    this.freeName(id, handle);
    const fresh = this.get(id);
    const face = faceOf(handle, fresh.seats.flatMap((s) => (s.face && s.left === undefined ? [s.face] : [])));
    const remote: SeatRemote = { nodeId: o.nodeId, nodeName: o.nodeName, terminal: o.terminal, peerFingerprint: o.peerFingerprint, leaseEpoch: 1, ...(o.sessionId ? { sessionId: o.sessionId } : {}) };
    const seat: Seat & { readonly remote: SeatRemote } = {
      member: newMember(),
      handle,
      kind: "session",
      face,
      joinedAt: now,
      lastActiveAt: now,
      addedBy: o.by ?? YOU,
      canAdd: false,
      byAgent: false,
      was: o.was,
      remote,
    };
    this.save({ ...fresh, seats: [...fresh.seats, seat] });
    return seat;
  }

  /** A session takes a seat. One that sat here before takes its old seat again, name and face as they were. */
  seat(id: string, o: { readonly terminal: string; readonly was: SeatWas; readonly by?: string; readonly canAdd?: boolean; readonly byAgent?: boolean; readonly starter?: string; readonly preexisting?: boolean; readonly idleTtlMs?: number | null }): Seat {
    const room = this.get(id);
    const old = room.seats.find((s) => s.kind === "session" && !s.remote && s.terminal === o.terminal);
    if (old && old.left === undefined) throw new RoomError(409, `这个会话已经在房间里了（@${old.handle}）`);
    if (room.seats.filter((s) => s.left === undefined).length >= MAX_SEATS) throw new RoomError(409, `一个房间最多 ${MAX_SEATS} 个成员`);
    const existingDeskAdmin = room.desk ? room.seats.find((s) => s.kind === "session" && s.canAdd && s.left === undefined && s.terminal !== o.terminal) : undefined;
    if (existingDeskAdmin && o.canAdd === true) throw new RoomError(403, "调度台只有调度可以是管理员");
    const byAgent = o.byAgent ?? old?.byAgent ?? false;
    const now = this.now();
    if (old) {
      const { left: _left, idleTtlMs: _oldTtl, ...rest } = old;
      const canAdd = existingDeskAdmin ? false : (byAgent && o.by !== undefined && o.by !== YOU ? false : (o.canAdd ?? old.canAdd));
      const back: Seat = { ...rest, member: newMember(), joinedAt: now, lastActiveAt: now, addedBy: o.by ?? YOU, was: o.was, byAgent, canAdd, ...(o.starter ? { starter: o.starter } : {}), ...(o.preexisting ? { preexisting: true as const } : {}), ...(o.idleTtlMs !== undefined ? { idleTtlMs: o.idleTtlMs } : {}) };
      this.save({ ...room, seats: room.seats.map((s) => (s === old ? back : s)) });
      return back;
    }
    // A name a seat had before it was renamed still reaches that seat: not given to a newcomer (2026-11-24: a new
    // session took the old name of one that had left, and what was written to it went to the old seat).
    // One that left holds no name (user #409): a name it had is given to the newcomer, and it is moved aside.
    const wanted = handleFrom(o.was.name, handleFrom(o.was.agent));
    const handle = freeHandle(wanted, new Set([...room.seats.filter((s) => s.left === undefined).map((s) => s.handle), ...Object.keys(room.renames).filter((h) => !this.gone(room, room.renames[h]!))]));
    this.freeName(id, handle);
    return this.seatNew(id, o, handle, byAgent);
  }

  private seatNew(id: string, o: { readonly terminal: string; readonly was: SeatWas; readonly by?: string; readonly canAdd?: boolean; readonly starter?: string; readonly preexisting?: boolean; readonly idleTtlMs?: number | null }, handle: string, byAgent: boolean): Seat {
    const room = this.get(id);
    const face = faceOf(handle, room.seats.flatMap((s) => (s.face && s.left === undefined ? [s.face] : [])));
    const now = this.now();
    const seat: Seat = { member: newMember(), handle, kind: "session", terminal: o.terminal, face, joinedAt: now, lastActiveAt: now, addedBy: o.by ?? YOU, canAdd: byAgent ? false : (o.canAdd ?? false), byAgent, was: o.was, ...(o.starter ? { starter: o.starter } : {}), ...(o.preexisting ? { preexisting: true as const } : {}), ...(o.idleTtlMs !== undefined ? { idleTtlMs: o.idleTtlMs } : {}) };
    this.save({ ...room, seats: [...room.seats, seat] });
    return seat;
  }

  /** Records recent activity for a seat so idle cleanup counts from its last active moment (#5556, #5560). */
  touchSeat(id: string, handle: string, at: number = this.now()): void {
    const room = this.all().get(id);
    const seat = room?.seats.find((s) => s.handle === handle && s.left === undefined);
    if (!room || !seat) return;
    const prev = seat.lastActiveAt ?? seat.joinedAt;
    if (at <= prev) return;
    const updated: Room = { ...room, seats: room.seats.map((s) => (s === seat ? { ...s, lastActiveAt: at } : s)) };
    if (at - prev >= 60_000) this.save(updated);
    else this.all().set(id, updated);
  }

  /** Sets or clears (`null` = pin off) a seat's idle cleanup timeout (#5556, #5560). */
  setSeatIdleTtl(id: string, handle: string, ttlMs: number | null): Seat {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    if (seat.kind === "user") throw new RoomError(400, "你自己的席位不设自动清理");
    if (seat.left !== undefined) throw new RoomError(403, "这个席位已经离开房间");
    if (seat.canAdd) throw new RoomError(403, "管理员席位不设自动清理");
    if (!seat.byAgent || seat.preexisting) throw new RoomError(403, "只有由管理员新建的临时会话可以设置自动清理时间");
    const next: Seat = { ...seat, idleTtlMs: ttlMs, lastActiveAt: this.now() };
    this.save({ ...room, seats: room.seats.map((s) => (s === seat ? next : s)) });
    return next;
  }

  /** Releases in-progress tasks, file claims, stage items and pending receipts for a seat whose terminal was ended
   *  while keeping the seat present in the room (so it stays visible as Ended and can be resumed; #5331). */
  seatEnded(id: string, handle: string, by: string = YOU): void {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    if (seat.kind === "user") throw new RoomError(400, "你自己的席位不能结束");
    this.manager(room, by, seat);
    const tasks = room.tasks.map((t) => (t.owner === seat.handle && t.state === "doing" ? (({ owner: _owner, ...rest }) => ({ ...rest, state: "todo" as const, updatedAt: this.now() }))(t) : t));
    this.save({
      ...room,
      receipts: without(room.receipts, seat.handle),
      tasks,
      claims: room.claims.filter((c) => c.handle !== seat.handle),
      ...(room.stage ? { stage: room.stage.filter((s) => s.handle !== seat.handle) } : {}),
    });
  }

  /** A seat leaves (the user, or an admin kicking it). What was on its way to it is dropped: nobody is there to take
   *  it. Muting goes with it: one brought back into the room afresh is not still muted. */
  unseat(id: string, handle: string, by: string = YOU): void {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    if (seat.kind === "user") throw new RoomError(400, "你自己的席位不能移出");
    this.manager(room, by, seat);
    // What it was doing is free again, and it changes no files any more.
    const tasks = room.tasks.map((t) => (t.owner === seat.handle && t.state === "doing" ? (({ owner: _owner, ...rest }) => ({ ...rest, state: "todo" as const, updatedAt: this.now() }))(t) : t));
    const now = this.now();
    this.txRoom(id, () => {
      if (seat.remote) this.db.cancelFederationDeliveriesForSeat(id, seat.member, seat.remote.leaseEpoch, now);
      this.save({ ...room, seats: room.seats.map((s) => {
        if (s !== seat) return s;
        const { muted: _was, ...rest } = s;
        return { ...rest, left: now };
      }), receipts: without(room.receipts, seat.handle), tasks, claims: room.claims.filter((c) => c.handle !== seat.handle),
      // Its tab and its terminal leave the stage with it: they are not the room's to look at any more.
      ...(room.stage ? { stage: room.stage.filter((s) => s.handle !== seat.handle) } : {}) });
    });
  }

  /** Muted or unmuted by the user or an admin (`by`): it reads and works all the same, but may not post or write the
   *  notes (§6.2). The user cannot be muted; a session cannot mute itself; only the user mutes or unmutes an admin. */
  setMuted(id: string, by: string, handle: string, muted: boolean): Seat {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    if (seat.kind === "user") throw new RoomError(400, "用户不能被禁言");
    if (seat.left !== undefined) throw new RoomError(403, "这个席位已经离开房间");
    this.manager(room, by, seat);
    if (muted) {
      const next = { ...seat, muted: { by: this.seatOf(room, by).handle, at: this.now() } };
      this.save({ ...room, seats: room.seats.map((s) => (s === seat ? next : s)) });
      return next;
    }
    const { muted: _was, ...rest } = seat;
    this.save({ ...room, seats: room.seats.map((s) => (s === seat ? rest : s)) });
    return rest;
  }

  /** What a seat has not read yet (§9 已读未读): said since it sat down, by another, and neither given to it whole
   *  nor read by it. Oldest first. Read once is the point: a session that reads the room is given these and not, each
   *  time, the latest twenty again. */
  unreadOf(id: string, handle: string): Message[] {
    const room = this.get(id);
    const seat = room.seats.find((s) => s.handle === handle);
    if (!seat) return [];
    const floor = room.lastSeq - MAX_READS;
    const mine = this.inTopics(id);
    return this.messages(id, { after: Math.max(floor, room.readsFrom, 0) }).filter((m) => m.seq > floor && m.seq > room.readsFrom && m.at >= seat.joinedAt && m.from !== handle && !(room.reads[String(m.seq)]?.includes(handle)) && mine(m, handle));
  }

  /** Whether a message is a member's to read: the room's own talk is everyone's; what is said in a topic, its
   *  people's (user #568: a topic one has no part in is not one's unread). */
  private inTopics(id: string): (m: Message, handle: string) => boolean {
    const people = new Map<number, Set<string>>();
    return (m, handle) => {
      if (m.topic === undefined || m.alsoRoom || m.to.includes(handle)) return true;
      let p = people.get(m.topic);
      if (!p) { p = this.topicPeople(id, m.topic); people.set(m.topic, p); }
      return p.has(handle);
    };
  }

  /** How many each seat has not read (`unreadOf`'s count for every seat at once): the messages are read from the
   *  database and parsed once, not once a seat (user #604: a room's page asked this for each of its members on every
   *  call). */
  unreadCounts(id: string): Map<string, number> {
    const room = this.get(id);
    const floor = room.lastSeq - MAX_READS;
    const recent = this.messages(id, { after: Math.max(floor, room.readsFrom, 0) }).filter((m) => m.seq > floor && m.seq > room.readsFrom);
    const out = new Map<string, number>();
    const mine = this.inTopics(id);
    for (const seat of room.seats) {
      out.set(seat.handle, recent.reduce((n, m) => n + (m.at >= seat.joinedAt && m.from !== seat.handle && !(room.reads[String(m.seq)]?.includes(seat.handle)) && mine(m, seat.handle) ? 1 : 0), 0));
    }
    return out;
  }

  /** A seat has read these messages: given them whole, or read them itself. Kept in memory and written with the
   *  room's next change, like the counts. */
  markRead(id: string, handle: string, seqs: readonly number[]): void {
    const room = this.all().get(id);
    if (!room || !seqs.length) return;
    const reads: Record<string, readonly string[]> = { ...room.reads };
    let changed = false;
    for (const seq of seqs) {
      const had = reads[String(seq)] ?? [];
      if (had.includes(handle) || seq <= (room.cleared?.seq ?? 0)) continue;
      reads[String(seq)] = [...had, handle];
      changed = true;
    }
    if (!changed) return;
    const floor = room.lastSeq - MAX_READS;
    for (const seq of Object.keys(reads)) if (Number(seq) <= floor) delete reads[seq];
    this.all().set(id, { ...room, reads });
  }

  /** Adds to what a seat has cost. Kept in memory and written with the room's next change: a count is not worth a
   *  write of its own, and one lost over a crash is no loss. */
  count(id: string, handle: string, add: Partial<SeatStats>, task?: number): void {
    const room = this.all().get(id);
    if (!room) return;
    const plus = (was: SeatStats | undefined): SeatStats => {
      const w = was ?? { wakes: 0, chars: 0, posts: 0, calls: 0 };
      const tips = (w.tips ?? 0) + (add.tips ?? 0);
      return { wakes: w.wakes + (add.wakes ?? 0), chars: w.chars + (add.chars ?? 0), posts: w.posts + (add.posts ?? 0), calls: w.calls + (add.calls ?? 0), ...(tips ? { tips } : {}) };
    };
    const onTask = task !== undefined && room.tasks.some((t) => t.n === task);
    this.all().set(id, { ...room, stats: { ...room.stats, [handle]: plus(room.stats[handle]) }, ...(onTask ? { taskStats: { ...room.taskStats, [String(task)]: plus(room.taskStats[String(task)]) } } : {}) });
  }

  /** The agent's session behind a seat, as its terminal says it now: kept for when the terminal is gone. */
  note(id: string, handle: string, session: SeatSession): void {
    const room = this.all().get(id);
    const seat = room?.seats.find((s) => s.handle === handle);
    if (!room || !seat || JSON.stringify(seat.session) === JSON.stringify(session)) return;
    // Its avatar goes with it to a new conversation (a rewind's cut, user #397: the room sees no change).
    if (seat.session?.id !== session.id) this.carryAvatar(seat, avatarKeys({ session: session.id }));
    this.save({ ...room, seats: room.seats.map((s) => (s === seat ? { ...s, session } : s)) });
  }

  /** An agent's session goes on under another id (Continue As moves a Claude Code session to another profile under a
   *  new one): every seat that was that session is this one now, so it follows it to the terminal it goes on in
   *  (rooms/follow.ts; user #498: continue as之后在房间里也应该是同一个人). The rooms changed. */
  reidentified(agent: string, from: string, to: string): string[] {
    const changed: string[] = [];
    for (const room of this.list()) {
      for (const seat of room.seats) {
        if (seat.kind !== "session" || seat.left !== undefined || seat.session?.id !== from || (seat.was && seat.was.agent !== agent)) continue;
        this.note(room.id, seat.handle, { ...seat.session, id: to });
        changed.push(room.id);
      }
    }
    return changed;
  }

  /** A seat's terminal goes on under a new one (a resume, §6.2): its name, face, admin switch and mute stay.
   *  With `fresh: true` (replacing the dispatch in place, #5471): keeps the same handle and face without leaving a
   *  departed `dispatch-2` seat or rewriting history, while resetting conversation-bound state (`session`, `member`,
   *  `joinedAt`, `rewound`, `quietSeen`, `muted`, pending receipts, claims and stage). */
  rebind(id: string, handle: string, terminal: string, was: SeatWas, opts?: { readonly fresh?: boolean; readonly revive?: boolean }): Seat {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    if (seat.kind === "user") throw new RoomError(400, "用户没有会话");
    if (seat.remote) throw new RoomError(409, "远端席位不能直接由本机终端接手，请先移出再拉入本机终端");
    if (seat.left !== undefined && !opts?.revive) throw new RoomError(403, "这个席位已经离开房间");
    if (room.seats.some((s) => s !== seat && s.left === undefined && s.terminal === terminal)) throw new RoomError(409, "这个会话已经在房间里了");
    // A seat brought from another node is this session's now; the avatar it came with stays its own until it chooses.
    // Any seat's avatar goes with it to its new terminal (user #397: a rewind or a resume changes nothing the room sees).
    if (this.isDeskSeat(seat, room) && !this.db.avatar(DESK_AVATAR)) {
      const legacy = this.avatarOf(seat);
      if (legacy) this.db.putAvatar(DESK_AVATAR, JSON.stringify(legacy));
    }
    this.carryAvatar(seat, avatarKeys({ terminal }));
    const now = this.now();
    if (opts?.fresh) {
      const { left: _left, imported: _imported, session: _session, rewound: _rewound, quietSeen: _quietSeen, muted: _muted, ...kept } = seat;
      const next: Seat = { ...kept, member: newMember(), joinedAt: now, lastActiveAt: now, terminal, was };
      this.save({
        ...room,
        seats: room.seats.map((s) => (s === seat ? next : s)),
        receipts: without(room.receipts, seat.handle),
        claims: room.claims.filter((c) => c.handle !== seat.handle),
        ...(room.stage ? { stage: room.stage.filter((s) => s.handle !== seat.handle) } : {}),
      });
      return next;
    }
    const { imported: _imported, ...kept } = seat;
    const next: Seat = { ...kept, terminal, was, lastActiveAt: now };
    // What its old terminal was given and never dealt with (it ended in the middle of a turn), and what came for it
    // while nobody was there, waits for it again: the same seat is back to take it.
    const receipts: Record<string, Record<string, Receipt>> = {};
    for (const [seq, of] of Object.entries(room.receipts)) receipts[seq] = of[seat.handle] === "delivered" || of[seat.handle] === "ended" ? { ...of, [seat.handle]: "sent" } : of;
    this.save({ ...room, seats: room.seats.map((s) => (s === seat ? next : s)), receipts });
    return next;
  }

  /** Clears a seat's terminal and conversation state while keeping the seat in the room under the same handle (#5471):
   *  used when replacing the dispatch fails before the new terminal starts so a later retry starts fresh without
   *  resuming the old conversation or renaming history to `dispatch-2`. */
  resetSeat(id: string, handle: string): Seat {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    if (seat.kind === "user") throw new RoomError(400, "用户没有会话");
    if (seat.left !== undefined) throw new RoomError(403, "这个席位已经离开房间");
    if (this.isDeskSeat(seat, room) && !this.db.avatar(DESK_AVATAR)) {
      const legacy = this.avatarOf(seat);
      if (legacy) this.db.putAvatar(DESK_AVATAR, JSON.stringify(legacy));
    }
    const { terminal: _terminal, session: _session, rewound: _rewound, quietSeen: _quietSeen, muted: _muted, imported: _imported, ...kept } = seat;
    const now = this.now();
    const next: Seat = { ...kept, member: newMember(), joinedAt: now, lastActiveAt: now };
    this.save({
      ...room,
      seats: room.seats.map((s) => (s === seat ? next : s)),
      receipts: without(room.receipts, seat.handle),
      claims: room.claims.filter((c) => c.handle !== seat.handle),
      ...(room.stage ? { stage: room.stage.filter((s) => s.handle !== seat.handle) } : {}),
    });
    return next;
  }

  /** Atomically rebinds an active remote seat to a new terminal on the SAME paired peer (e.g. after `Continue As`
   *  switches profiles on the peer or remote session following detects a resumed terminal; #6229, #8300): bumps
   *  `leaseEpoch`, cancels prior-lease pending deliveries, carries custom avatar & terminal stage entries, and resets
   *  in-flight `delivered`/`ended` receipts to `sent`. */
  rebindRemote(id: string, handle: string, o: { readonly terminal: string; readonly was: SeatWas; readonly sessionId?: string | null; readonly priorSessionId?: string | null; readonly pendingSessionId?: string | null }): { readonly seat: Seat & { readonly remote: SeatRemote }; readonly prevTerminal: string; readonly prevLeaseEpoch: number } {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    if (seat.kind === "user" || !seat.remote) throw new RoomError(400, "不是远端节点成员");
    if (seat.left !== undefined) throw new RoomError(403, "这个席位已经离开房间");
    if (room.seats.some((s) => s !== seat && s.left === undefined && s.remote?.peerFingerprint === seat.remote!.peerFingerprint && s.remote?.terminal === o.terminal)) {
      throw new RoomError(409, "这个远端会话已经在房间里了");
    }
    const prevTerminal = seat.remote.terminal;
    const prevLeaseEpoch = seat.remote.leaseEpoch;
    const nextSid = o.sessionId === undefined ? seat.remote.sessionId : (o.sessionId || undefined);
    const nextPrior = nextSid ? undefined : (o.priorSessionId === undefined ? seat.remote.priorSessionId : (o.priorSessionId || undefined));
    const nextPending = nextSid ? undefined : (o.pendingSessionId === undefined ? seat.remote.pendingSessionId : (o.pendingSessionId || undefined));
    const { sessionId: _prevSid, priorSessionId: _prevPrior, pendingSessionId: _prevPending, ...baseRemote } = seat.remote;
    const nextRemote: SeatRemote = {
      ...baseRemote,
      terminal: o.terminal,
      leaseEpoch: prevLeaseEpoch + 1,
      ...(nextSid ? { sessionId: nextSid } : {}),
      ...(nextPrior ? { priorSessionId: nextPrior } : {}),
      ...(nextPending ? { pendingSessionId: nextPending } : {}),
    };
    if (prevTerminal !== o.terminal) {
      const oldAvatar = this.db.avatar(`r:${seat.remote.peerFingerprint}:${prevTerminal}`);
      if (oldAvatar && !this.db.avatar(`r:${seat.remote.peerFingerprint}:${o.terminal}`)) {
        this.db.putAvatar(`r:${seat.remote.peerFingerprint}:${o.terminal}`, oldAvatar);
      }
    }
    const now = this.now();
    const nextSeat: Seat & { readonly remote: SeatRemote } = { ...seat, remote: nextRemote, was: o.was, lastActiveAt: now };
    const receipts: Record<string, Record<string, Receipt>> = {};
    for (const [seq, of] of Object.entries(room.receipts)) {
      receipts[seq] = of[seat.handle] === "delivered" || of[seat.handle] === "ended" ? { ...of, [seat.handle]: "sent" } : of;
    }
    // Update terminal stage items to the new terminal; drop old browser tab stage items since switching profiles
    // closes the previous profile's browser context (#6229).
    const nextStage = room.stage
      ?.filter((st) => !(st.kind === "tab" && st.handle === seat.handle && st.terminal === prevTerminal))
      .map((st) => (st.kind === "terminal" && st.handle === seat.handle && st.terminal === prevTerminal ? { ...st, terminal: o.terminal } : st));
    this.txRoom(id, () => {
      this.db.cancelFederationDeliveriesForSeat(id, seat.member, prevLeaseEpoch, now);
      this.save({
        ...room,
        seats: room.seats.map((s) => (s === seat ? nextSeat : s)),
        receipts,
        ...(nextStage ? { stage: nextStage } : {}),
      });
    });
    return { seat: nextSeat, prevTerminal, prevLeaseEpoch };
  }

  /** Updates persisted `was` metadata and/or observed peer `sessionId` on an active remote seat (#6229, #8300, #8311). */
  rememberRemote(id: string, handle: string, patch: Partial<SeatWas>, sessionId?: string, expected?: { readonly member: string; readonly leaseEpoch: number }): void {
    const room = this.all().get(id);
    const seat = room?.seats.find((s) => s.handle === handle && s.left === undefined && s.remote);
    if (!room || !seat || !seat.remote) return;
    if (expected && (seat.member !== expected.member || seat.remote.leaseEpoch !== expected.leaseEpoch)) return;
    const nextWas: SeatWas | undefined = seat.was ? { ...seat.was, ...patch } : undefined;
    const wasChanged = Boolean(nextWas && JSON.stringify(seat.was) !== JSON.stringify(nextWas));
    const sidChanged = Boolean(sessionId && (seat.remote.sessionId !== sessionId || seat.remote.priorSessionId !== undefined || seat.remote.pendingSessionId !== undefined));
    if (!wasChanged && !sidChanged) return;
    const { priorSessionId: _oldPrior, pendingSessionId: _oldPending, ...baseRemote } = seat.remote;
    const nextSeat: Seat = {
      ...seat,
      ...(wasChanged && nextWas ? { was: nextWas } : {}),
      ...(sidChanged && sessionId ? { remote: { ...baseRemote, sessionId } } : {}),
    };
    this.save({ ...room, seats: room.seats.map((s) => (s === seat ? nextSeat : s)) });
  }

  /** Something put up on the stage (user #368): one already there (the same tab, terminal or file) is replaced and
   *  comes last; the oldest goes when there are more than `MAX_STAGE`. `by`: the user, or a member of the room. */
  stagePut(id: string, by: string, item: Omit<StageItem, "id" | "by" | "at">): StageItem {
    const room = this.get(id);
    if (by !== YOU) this.member(room, by);
    const same = (s: StageItem): boolean => s.kind === item.kind && (
      item.kind === "tab" ? s.tab === item.tab && s.browser === item.browser && (s.nodeId ?? null) === (item.nodeId ?? null)
        : item.kind === "terminal" ? s.terminal === item.terminal && (s.nodeId ?? null) === (item.nodeId ?? null)
        : s.path === item.path
    );
    const put: StageItem = { ...item, id: randomBytes(4).toString("hex"), by, at: this.now(), title: clean(item.title, MAX_TITLE) || item.kind };
    const kept = (room.stage ?? []).filter((s) => !same(s));
    this.save({ ...room, stage: [...kept, put].slice(-MAX_STAGE) });
    return put;
  }

  /** Taken off the stage; whether it was there. */
  stageRemove(id: string, sid: string): boolean {
    const room = this.get(id);
    const stage = room.stage ?? [];
    if (!stage.some((s) => s.id === sid)) return false;
    this.save({ ...room, stage: stage.filter((s) => s.id !== sid) });
    return true;
  }

  /** A room brought from another node (rooms/carry.ts), put in whole: its state as given (a new id, no terminal on
   *  any seat), every message with it, its record written anew in its shared folder. */
  adopt(room: Room, messages: readonly Message[]): Room {
    if (this.all().size >= MAX_ROOMS) throw new RoomError(409, `房间最多 ${MAX_ROOMS} 个，先删掉不用的`);
    if (!ID.test(room.id) || this.all().has(room.id)) throw new RoomError(409, "这个房间已经有了");
    this.db.tx(() => { for (const m of messages) this.db.add(room.id, m, JSON.stringify(m)); this.db.putRoom(room.id, JSON.stringify(room)); });
    this.db.threads(room.id);
    // From a node of before: its topics on a reply of a chain go to the chain's first (review #1614).
    const moved = this.db.hoist(room.id).reduce((r, m) => JSON.parse(moveTopicState(JSON.stringify(r), m.from, m.to)) as Room, room);
    return this.save(moved);
  }

  /** A room id no room has, here or among the shared folders. */
  freshId(): string {
    let id = randomBytes(5).toString("hex");
    while (this.all().has(id) || existsSync(join(this.filesDir, id))) id = randomBytes(5).toString("hex");
    return id;
  }

  /** Who may manage `target` (mute, unmute, kick) — the user, or an admin: a seated session with Can Add Sessions
   *  that is not itself muted. A session may not manage itself, nor another admin; only the user may. */
  private manager(room: Room, by: string, target: Seat): Seat {
    const actor = this.seatOf(room, by);
    if (actor.left !== undefined) throw new RoomError(403, "这个席位已经离开房间");
    if (actor.kind === "user") return actor;
    if (!actor.canAdd) throw new RoomError(403, "Only the user or an admin (Can Add Sessions) may do that.");
    if (actor.muted) throw new RoomError(403, `@${actor.handle} is muted: it can not manage the room until the user or an admin unmutes it.`);
    if (actor.handle === target.handle) throw new RoomError(403, "A session can not manage itself; ask the user or another admin.");
    if (target.canAdd) throw new RoomError(403, "Only the user may mute, unmute or kick an admin.");
    return actor;
  }

  // ---- tasks

  private member(room: Room, handle: string): Seat {
    const seat = this.seatOf(room, handle);
    if (seat.left !== undefined) throw new RoomError(403, "这个席位已经离开房间");
    return seat;
  }

  private taskOf(room: Room, n: number): Task {
    const task = room.tasks.find((t) => t.n === n);
    if (!task) throw new RoomError(404, `There is no task T${n} in this room.`);
    return task;
  }

  /** The status of the topic hanging from #`topic`, if it has one. */
  statusOf(id: string, topic: number): Task | undefined {
    // Of the chain it is in: by its first message (review #1687), unless it has one of its own (#1732).
    const key = this.topicKey(id, topic);
    return this.get(id).tasks.find((t) => t.topic === key);
  }

  /** A member gives a topic a status (user #837): a new topic, begun with its title, or (`topic`) one already there.
   *  `owner`: whose it is from the start (it stays to do until that seat takes it). */
  addTask(id: string, by: string, o: { readonly title: string; readonly detail?: string; readonly after?: readonly number[]; readonly owner?: string; readonly topic?: number }): Task {
    if (o.topic !== undefined) return this.trackTopic(id, by, this.topicKey(id, o.topic), o);
    const room = this.get(id);
    const seat = this.member(room, by);
    const title = clean(o.title, MAX_TITLE);
    if (!title) throw new RoomError(400, "要有标题");
    if (room.tasks.length >= MAX_TASKS) throw new RoomError(409, `一个房间最多 ${MAX_TASKS} 个带状态的话题，先把做完的去掉状态`);
    const detail = (o.detail ?? "").replace(/\r\n?/g, "\n").trim().slice(0, MAX_DETAIL);
    const after = [...new Set(o.after ?? [])].filter((n) => room.tasks.some((t) => t.n === n));
    const owner = o.owner === undefined ? undefined : this.member(room, o.owner.replace(/^@/, "").toLowerCase()).handle;
    const whom = owner && owner !== seat.handle ? [owner] : [];
    const opening = `${whom.map((h) => `@${h} `).join("")}${title}${detail ? `\n\n${detail}` : ""}`.trim();
    // Reject over-long session topic openings BEFORE saving so agents see the limit immediately instead of silently
    // creating an orphan topicless task that startup backfill would later misattribute (#5605, #5607, #5611).
    if (seat.kind === "session" && [...opening].length > MAX_SESSION_TEXT) {
      throw new RoomError(400, `Too long for a topic opening message (${[...opening].length} characters; at most ${MAX_SESSION_TEXT}). Write the full spec into a file in the room's shared folder (${this.folder(id)}), then open the topic with a concise \`title\`/\`detail\` referencing that file path.`);
    }
    const made: Task = { n: room.lastTask + 1, title, ...(detail ? { detail } : {}), state: "todo", ...(owner ? { owner } : {}), by: seat.handle, createdAt: this.now(), updatedAt: this.now(), ...(after.length ? { after } : {}) };
    this.save({ ...room, tasks: [...room.tasks, made], lastTask: made.n });
    // Its first message, which its talk hangs from (user #568, 任务即话题): what it is, and to whom it is given.
    let root: Message | null = null;
    try {
      root = this.post(id, { from: seat.handle, text: opening, to: whom, expects: "none", task: made.n, quiet: true });
    } catch { /* muted: the list itself says it */ }
    if (!root) return made;
    const task: Task = { ...made, topic: root.seq };
    const now = this.get(id);
    this.save({ ...now, tasks: now.tasks.map((t) => (t.n === task.n ? task : t)) });
    return task;
  }

  /** A status given to a topic already there (user #837: 任何话题都能设状态): its title its first message's unless
   *  one is given; to do. One that has a status already keeps it. */
  private trackTopic(id: string, by: string, n: number, o: { readonly title?: string; readonly detail?: string; readonly owner?: string }): Task {
    const room = this.get(id);
    const seat = this.member(room, by);
    const had = room.tasks.find((t) => t.topic === n);
    if (had) return had;
    const root = Number.isInteger(n) && n >= 1 && n <= room.lastSeq ? this.messages(id, { after: n - 1, limit: 1 })[0] : undefined;
    if (!root || root.seq !== n) throw new RoomError(404, `There is no #${n}.`);
    if (root.deleted) throw new RoomError(400, `#${n} was deleted.`);
    if (root.topic !== undefined) throw new RoomError(400, `#${n} is a reply in topic #${root.topic}: give that one the status.`);
    if (room.tasks.length >= MAX_TASKS) throw new RoomError(409, `一个房间最多 ${MAX_TASKS} 个带状态的话题，先把做完的去掉状态`);
    const title = clean(o.title ?? "", MAX_TITLE) || oneLine(root.text, MAX_TITLE) || `#${n}`;
    const detail = (o.detail ?? "").replace(/\r\n?/g, "\n").trim().slice(0, MAX_DETAIL);
    const owner = o.owner === undefined ? undefined : this.member(room, o.owner.replace(/^@/, "").toLowerCase()).handle;
    const made: Task = { n: room.lastTask + 1, title, ...(detail ? { detail } : {}), state: "todo", ...(owner ? { owner } : {}), by: seat.handle, createdAt: this.now(), updatedAt: this.now(), topic: n };
    this.save({ ...room, tasks: [...room.tasks, made], lastTask: made.n });
    if (owner && owner !== seat.handle) this.tell(id, seat.handle, [owner], `交给你：${title}`, made.n);
    else this.noteInTopic(id, seat.handle, made, `→ 待办${owner ? ` · ${owner}` : ""}`);
    return made;
  }

  /** Tasks from before topics took them over (user #837), each without a topic of its own: given one, its title its
   *  first message, said by whoever added it (the user when that one has left) and waking nobody; a done one's closed
   *  with what it came to. Once, at the start. */
  giveTopics(): number {
    return this.list().reduce((n, room) => n + this.topicsFor(room.id), 0);
  }

  /** Historical tasks backfilled by pre-#5605 `giveTopics()` when an agent's topic opening exceeded 800 chars, or when
   *  its creator was muted or had left, were written with `from: "you"` even though `task.by` still records the real
   *  agent seat (#5892, #5898). Repair those legacy root messages in-place without touching genuine user messages
   *  (including user messages an agent later attached a task to via `trackTopic`). */
  healMisattributedTaskTopics(): number {
    return this.list().reduce((n, room) => n + this.healTaskTopicsFor(room.id), 0);
  }

  private healTaskTopicsFor(id: string): number {
    const room = this.get(id);
    const candidates = room.tasks.filter((t) => t.topic !== undefined && t.by !== YOU);
    if (!candidates.length) return 0;
    const rows = new Map(this.db.bodies(id, candidates.map((t) => t.topic!)).map((r) => [r.seq, r.body]));
    let healed = 0;
    let nextTopics: Room["topics"] | null = null;
    let savedRoom: Room | null = null;
    this.db.tx(() => {
      for (const task of candidates) {
        const seq = task.topic!;
        const raw = rows.get(seq);
        if (!raw) continue;
        let msg: Message | null = null;
        try { msg = messageFrom(JSON.parse(raw)); } catch { continue; }
        // Strict legacy `giveTopics()` signature:
        // - root message (`topic === undefined`), not deleted, never client-sent (`cid === undefined`)
        // - attributed to `from: "you"` with `task === task.n`, `expects: "none"`, `to: []`
        //   (`trackTopic` on a user's own message never sets `msg.task` or `expects: "none"`).
        if (!msg || msg.deleted || msg.from !== YOU || msg.task !== task.n || msg.topic !== undefined || msg.cid !== undefined || msg.expects !== "none" || msg.to.length !== 0) continue;
        const resolvedBy = handleIn(room, task.by);
        const authorSeat = room.seats.find((s) => s.handle === resolvedBy && s.kind === "session");
        if (!authorSeat) continue;
        if (!this.db.setSender(id, seq, authorSeat.handle)) continue;
        healed++;
        // Legacy `giveTopics()` also called `closeTopic(room.id, root.seq, YOU, ...)` immediately for done tasks.
        const state = (nextTopics ?? room.topics)[seq];
        if (state?.closed && state.closed.by === YOU && Math.abs(state.closed.at - msg.at) <= 5_000) {
          nextTopics = { ...(nextTopics ?? room.topics), [seq]: { ...state, closed: { ...state.closed, by: authorSeat.handle } } };
        }
      }
      if (nextTopics) {
        savedRoom = this.merged({ ...room, topics: nextTopics });
        this.db.putRoom(id, JSON.stringify(savedRoom));
      }
    });
    if (savedRoom) this.all().set(id, savedRoom);
    if (healed > 0) this.rewriteLog(this.get(id));
    return healed;
  }

  private topicsFor(id: string): number {
    let given = 0;
    {
      const room = this.get(id);
      // Done before the user cleared the messages: its topic went with them, and is not to come back.
      for (const task of room.tasks.filter((t) => t.topic === undefined && !(t.state === "done" && t.createdAt <= (room.cleared?.at ?? -1)))) {
        const rawText = `${task.title}${task.detail ? `\n\n${task.detail}` : ""}`;
        // Preserve the creator's seat handle (resolving renames, including departed or muted seats) so startup backfill
        // never impersonates `You` when a legacy task had an over-long detail or its creator left (#5605, #5607).
        const resolvedBy = handleIn(room, task.by);
        const authorSeat = room.seats.find((s) => s.handle === resolvedBy);
        const by = authorSeat ? authorSeat.handle : YOU;
        try {
          let text = rawText;
          const files: string[] = [];
          if (authorSeat?.kind === "session" && [...rawText].length > MAX_SESSION_TEXT) {
            const saved = this.putFile(room.id, `task-T${task.n}.md`, Buffer.from(`${rawText}\n`, "utf8"));
            files.push(saved.path);
            const suffix = "…（全文见附件）";
            const head = [...rawText].slice(0, MAX_SESSION_TEXT - [...suffix].length).join("").trimEnd();
            text = `${head}${suffix}`;
          }
          const root = this.postMessage(room.id, { from: by, text, ...(files.length ? { files } : {}), expects: "none", task: task.n, quiet: true, nobody: true }, { allowInactive: Boolean(authorSeat) });
          const now = this.get(room.id);
          this.save({ ...now, tasks: now.tasks.map((t) => (t.n === task.n ? { ...t, topic: root.seq } : t)) });
          if (task.state === "done") this.closeTopic(room.id, root.seq, by, task.note ?? "完成");
          given++;
        } catch { /* the room will not take it (full, or gone): it stays on the board as it was */ }
      }
    }
    return given;
  }

  /** The task list speaks for itself (2026-11-23): whoever is given a task, and whoever waits for one that is now
   *  done, is told in the room by the one that did it — no second message has to be written. A muted member's act
   *  tells nobody (it may not post). */
  private tell(id: string, from: string, to: readonly string[], text: string, task?: number): void {
    const here = new Set(this.get(id).seats.filter((s) => s.left === undefined && s.kind === "session").map((s) => s.handle));
    const whom = [...new Set(to)].filter((h) => h !== from && here.has(h));
    if (!whom.length) return;
    const topic = task === undefined ? undefined : this.get(id).tasks.find((t) => t.n === task)?.topic;
    try { this.post(id, { from, text: `〔状态〕${whom.map((h) => `@${h}`).join(" ")} ${text}`, to: whom, expects: "none", ...(task === undefined ? {} : { task }), ...(topic === undefined ? {} : { topic }) }); } catch { /* muted, or the room is full of words: the list itself still says it */ }
  }

  /** A change of a task said in its topic, in a line that wakes nobody (user #568: 改状态、换负责人…都以一行记在话题里):
   *  a name in it is written without its `@`, which would call it. */
  private noteInTopic(id: string, from: string, task: Task, text: string): void {
    if (task.topic === undefined) return;
    try { this.post(id, { from, text: `〔状态〕${text}`, expects: "none", task: task.n, topic: task.topic, quiet: true }); } catch { /* muted: the list itself says it */ }
  }

  /** A member changes a task. Taking it (`state: "doing"`) makes it that member's; one another member is doing is not
   *  taken from it by a session — the user may. `owner: null` gives it up. */
  setTask(id: string, by: string, n: number, o: { readonly state?: TaskState; readonly owner?: string | null; readonly title?: string; readonly detail?: string; readonly note?: string }): Task {
    const room = this.get(id);
    const seat = this.member(room, by);
    const task = this.taskOf(room, n);
    const held = (task.state === "doing" || task.state === "blocked") && task.owner !== undefined && task.owner !== seat.handle;
    if (held && seat.kind !== "user" && (o.state !== undefined || o.owner !== undefined)) throw new RoomError(409, `${task.topic === undefined ? `T${n}` : `#${task.topic}`} is being done by @${task.owner}. Take another, or ask @${task.owner} in the room.`);
    let owner: string | undefined = task.owner;
    if (o.owner === null) owner = undefined;
    else if (o.owner !== undefined) owner = this.member(room, o.owner.replace(/^@/, "").toLowerCase()).handle;
    let state = o.state ?? task.state;
    // A session that takes a task, or ends one nobody had, is its owner; one that puts it back gives it up. The
    // user changes the state and leaves whose it is alone.
    if (o.owner === undefined && seat.kind !== "user") {
      if (o.state === "doing" || o.state === "blocked" || (o.state === "done" && !owner)) owner = seat.handle;
      if (o.state === "todo") owner = undefined;
    }
    if (o.owner === null && state === "doing") state = "todo";
    const title = o.title === undefined ? task.title : clean(o.title, MAX_TITLE);
    if (!title) throw new RoomError(400, "要有标题");
    const detail = o.detail === undefined ? task.detail : o.detail.replace(/\r\n?/g, "\n").trim().slice(0, MAX_DETAIL) || undefined;
    const note = o.note === undefined ? task.note : o.note.replace(/\r\n?/g, "\n").trim().slice(0, MAX_NOTE) || undefined;
    if (state === "blocked" && task.state !== "blocked" && !note) throw new RoomError(400, `Say why ${task.topic === undefined ? `T${n}` : `#${task.topic}`} is blocked: give a note (what it waits for).`);
    let next: Task = { n: task.n, title, ...(detail ? { detail } : {}), state, ...(owner ? { owner } : {}), by: task.by, createdAt: task.createdAt, updatedAt: this.now(), ...(task.after ? { after: task.after } : {}), ...(note ? { note } : {}), ...(task.topic === undefined ? {} : { topic: task.topic }) };
    const tasks = room.tasks.map((t) => (t === task ? next : t));
    this.save({ ...room, tasks });
    // Done as the messages were cleared, and work again: it has a topic to go on in now, not once the service restarts.
    if (next.topic === undefined && next.state !== "done" && room.cleared) { this.topicsFor(id); next = this.taskOf(this.get(id), n); }
    const given = next.owner !== undefined && next.owner !== task.owner && next.owner !== seat.handle;
    if (next.owner && next.owner !== task.owner) this.tell(id, seat.handle, [next.owner], `交给你：${next.title}`, next.n);
    // What else changed, in its topic: who took it or gave it up, its state (blocked and done say more below).
    const STATE: Record<TaskState, string> = { todo: "待办", doing: "进行中", blocked: "卡住", done: "完成" };
    const toldDone = next.state === "done" && next.by !== seat.handle && next.by !== YOU;
    if (next.state !== task.state && next.state !== "blocked" && !given && !toldDone) this.noteInTopic(id, seat.handle, next, `→ ${STATE[next.state]}${next.owner ? ` · ${next.owner}` : ""}${next.state === "done" && next.note ? `：${next.note}` : ""}`);
    else if (next.owner !== task.owner && !next.owner) this.noteInTopic(id, seat.handle, next, "没人负责了");
    // Stuck: the one that asked for it hears why, and so does the user (in the room) — someone has to unblock it.
    if (next.state === "blocked" && task.state !== "blocked") {
      const here = new Set(this.get(id).seats.filter((x) => x.left === undefined && x.kind === "session").map((x) => x.handle));
      const whom = [...new Set([next.by, YOU])].filter((h) => h !== seat.handle && (h === YOU || here.has(h)));
      try { this.post(id, { from: seat.handle, text: `〔状态〕${whom.map((h) => `@${h}`).join(" ")} 「${next.title}」卡住了：${next.note}`, to: whom, expects: "none", task: next.n, ...(next.topic === undefined ? {} : { topic: next.topic }), quiet: true }); } catch { /* muted: the list itself says it */ }
    }
    if (next.state === "done" && task.state !== "done") {
      // Those whose task waited for this one and waits for nothing now, and the member that asked for it.
      const freed = tasks.filter((t) => t.state !== "done" && t.owner && t.after?.includes(next.n) && t.after.every((a) => tasks.find((o) => o.n === a)?.state === "done"));
      const result = next.note ? `（${next.note}）` : "";
      for (const t of freed) this.tell(id, seat.handle, [t.owner!], `「${next.title}」做完了${result}，「${t.title}」可以开始了`, t.n);
      if (!freed.some((t) => t.owner === next.by)) this.tell(id, seat.handle, [next.by], `「${next.title}」做完了${result}`, next.n);
    }
    // Done, its topic is closed with what it came to; done no more, open again.
    if (next.topic !== undefined && next.state !== task.state && (next.state === "done" || task.state === "done")) {
      try { this.closeTopic(id, next.topic, seat.handle, next.state === "done" ? (next.note ?? "完成") : null); } catch { /* its first message is gone */ }
    }
    return next;
  }

  /** The user, or the member that gave it, takes a topic's status away: a topic as any other again. */
  removeTask(id: string, by: string, n: number): void {
    const room = this.get(id);
    const seat = this.member(room, by);
    const task = this.taskOf(room, n);
    if (seat.kind !== "user" && task.by !== seat.handle) throw new RoomError(403, `Only the user or @${task.by}, who gave it, takes the status of ${task.topic === undefined ? `T${n}` : `#${task.topic}`} away. Mark it done instead.`);
    this.save({ ...room, tasks: room.tasks.filter((t) => t !== task) });
    // A reply that was a topic of its own only by its status is its chain's again, all of it (review #1812) — that one
    // only: another reply with a status of its own stays its own, the first's status gone or not (review #1828).
    const moved = task.topic === undefined ? [] : this.db.hoist(id, task.topic);
    if (moved.length) this.save(moved.reduce((r, m) => JSON.parse(moveTopicState(JSON.stringify(r), m.from, m.to)) as Room, this.get(id)));
  }

  // ---- who is changing which files

  /** The words that still stand: not past their time. */
  claims(id: string): readonly Claim[] {
    const now = this.now();
    return this.get(id).claims.filter((c) => c.until > now);
  }

  /** A member says which files (or folders) it is changing for the next while, in place of what it said before; no
   *  paths: it changes none any more. `overlaps`: what others said about the same files — it is told, not stopped. */
  claim(id: string, by: string, o: { readonly paths: readonly string[]; readonly minutes?: number; readonly why?: string }): { readonly claim: Claim | null; readonly overlaps: readonly Claim[] } {
    const room = this.get(id);
    const seat = this.member(room, by);
    const now = this.now();
    const paths = [...new Set(o.paths.map((p) => p.trim().replace(/(.)\/+$/, "$1")).filter(Boolean))];
    if (paths.length > MAX_CLAIM_PATHS) throw new RoomError(400, `At most ${MAX_CLAIM_PATHS} paths; name a folder instead of its files.`);
    if (paths.some((p) => !p.startsWith("/") || p.length > 4096 || /[\n\r\0]/.test(p))) throw new RoomError(400, "Give absolute paths.");
    const others = room.claims.filter((c) => c.handle !== seat.handle && c.until > now);
    if (!paths.length) { this.save({ ...room, claims: others }); return { claim: null, overlaps: [] }; }
    const minutes = Math.min(Math.max(Math.round(o.minutes ?? CLAIM_MINUTES), 1), MAX_CLAIM_MINUTES);
    const why = o.why ? clean(o.why, MAX_TITLE) : "";
    const claim: Claim = { handle: seat.handle, paths, ...(why ? { why } : {}), at: now, until: now + minutes * 60_000 };
    this.save({ ...room, claims: [...others, claim] });
    const meets = (a: string, b: string): boolean => a === b || a.startsWith(`${b}/`) || b.startsWith(`${a}/`);
    return { claim, overlaps: others.map((c) => ({ ...c, paths: c.paths.filter((p) => paths.some((q) => meets(p, q))) })).filter((c) => c.paths.length) };
  }

  /** A seat takes another name (user, 2026-11-23: a session whose name says nothing of what it does renames itself).
   *  A seat's first name comes from what its session was called when it sat down — "你好", "agentswitch-浏览器连接失败"
   *  — and says nothing to whoever must pick the right member to address. The session itself or the user may change
   *  it. Everything the room keeps is carried over to the new name — what it said, what waits for it, its tasks,
   *  what it is changing, its counts — so the room reads as if it had always been called so; the old name is kept
   *  only to find it by (`@old` still reaches it). */
  rename(id: string, by: string, handle: string, wanted: string): Seat {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    const actor = this.seatOf(room, by);
    if (seat.kind === "user") throw new RoomError(400, "用户的名字不能改");
    if (seat.left !== undefined) throw new RoomError(403, "这个席位已经离开房间");
    // Its name in the room is its own to change, the user's, and an admin's (as an admin mutes or kicks: not itself
    // through another, not another admin).
    if (actor.kind !== "user" && actor.handle !== seat.handle) this.manager(room, by, seat);
    const name = handleFrom(wanted, "");
    if (!name) throw new RoomError(400, "A name needs letters or digits.");
    if (name === seat.handle) return seat;
    const taken = new Set([...room.seats.filter((s) => s.left === undefined).map((s) => s.handle), ...Object.keys(room.renames).filter((old) => room.renames[old] !== seat.handle && !this.gone(room, room.renames[old]!))]);
    if (name === YOU || name === ALL || taken.has(name) || freeHandle(name, new Set()) !== name) throw new RoomError(409, `The name @${name} is taken or reserved in this room; choose another.`);
    this.freeName(id, name);
    return this.moveHandle(id, this.seatOf(this.get(id), seat.handle), name, true);
  }

  /** A seat that left the room does not keep a name somebody here wants (user #409, 2026-12-11: 把人提出房间之后，它的
   *  名字依然会占位): it is moved aside to the next free one, what it said with it, and a name it had before that is
   *  given up — `@name` is the one here now. */
  private gone(room: Room, handle: string): boolean {
    const s = room.seats.find((x) => x.handle === handle);
    return s !== undefined && s.left !== undefined;
  }

  private freeName(id: string, name: string): void {
    const room = this.get(id);
    const was = room.renames[name];
    if (was !== undefined && this.gone(room, was)) {
      const { [name]: _given, ...renames } = room.renames;
      this.save({ ...room, renames });
    }
    const away = this.get(id).seats.find((s) => s.handle === name && s.left !== undefined);
    if (!away) return;
    const now = this.get(id);
    const aside = freeHandle(name, new Set([...now.seats.map((s) => s.handle), ...Object.keys(now.renames)]));
    this.moveHandle(id, away, aside, false);
  }

  /** `seat` goes by `name` from now on: what was said, read, owned and counted under its old name is written anew under
   *  the new one. `alias`: the old name still reaches it. */
  private moveHandle(id: string, seat: Seat, name: string, alias: boolean): Seat {
    const room = this.get(id);
    const old = seat.handle;
    const to = (h: string): string => (h === old ? name : h);
    const key = <T>(record: Readonly<Record<string, T>>): Record<string, T> => Object.fromEntries(Object.entries(record).map(([h, v]) => [to(h), v]));
    // What was said: the record on the disk is written anew, under the new name.
    const said = this.messages(id).map((m): Message => ({ ...m, from: to(m.from), to: m.to.map(to) }));
    this.db.tx(() => { for (const m of said) this.db.add(id, m, JSON.stringify(m)); });
    const next: Seat = { ...seat, handle: name };
    const stats = key(room.stats);
    this.all().set(id, { ...room, stats });
    this.save({
      ...room,
      seats: room.seats.map((s) => (s === seat ? next : { ...s, addedBy: to(s.addedBy), ...(s.muted ? { muted: { ...s.muted, by: to(s.muted.by) } } : {}) })),
      receipts: Object.fromEntries(Object.entries(room.receipts).map(([seq, of]) => [seq, key(of)])),
      tasks: room.tasks.map((t) => ({ ...t, by: to(t.by), ...(t.owner ? { owner: to(t.owner) } : {}) })),
      claims: room.claims.map((c) => ({ ...c, handle: to(c.handle) })),
      notes: room.notes ? { ...room.notes, by: to(room.notes.by) } : null,
      createdBy: to(room.createdBy),
      renames: { ...Object.fromEntries(Object.entries(room.renames).map(([was, now]) => [was, to(now)])), ...(alias ? { [old]: name } : {}) },
      stats,
    });
    const after = this.all().get(id)!;
    this.all().set(id, { ...after, reads: Object.fromEntries(Object.entries(after.reads).map(([seq, who]) => [seq, who.map(to)])) });
    this.rewriteLog(this.get(id));
    return next;
  }

  setCanAdd(id: string, handle: string, on: boolean): Seat {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    if (seat.kind === "user") throw new RoomError(400, "你自己一直可以");
    if (seat.remote && on) throw new RoomError(403, "远端节点成员暂不支持设为群管理员");
    if (room.desk) {
      if (seat.canAdd && !on) throw new RoomError(403, "调度台的调度管理员身份不能取消");
      if (!seat.canAdd && on) throw new RoomError(403, "调度台只有调度可以是管理员");
    }
    const next = { ...seat, canAdd: on };
    this.save({ ...room, seats: room.seats.map((s) => (s === seat ? next : s)) });
    return next;
  }

  /** What a seat is called by its session now is kept for when the terminal is gone. */
  remember(id: string, handle: string, was: SeatWas): void {
    const room = this.all().get(id);
    const seat = room?.seats.find((s) => s.handle === handle);
    if (!room || !seat || JSON.stringify(seat.was) === JSON.stringify(was)) return;
    this.save({ ...room, seats: room.seats.map((s) => (s === seat ? { ...s, was } : s)) });
  }

  // ---- messages

  /** A seat says something. Who it is for: the `@names` in the text and those in `to`, each a seat of this room that
   *  has not left; the sender itself and names nobody has are left out. `@all` is the user's alone (§4). */
  /** A member writes the pinned notes: the whole text, in place of what was there. */
  setNotes(id: string, by: string, text: string): Room {
    const room = this.get(id);
    const seat = this.seatOf(room, by);
    if (seat.left !== undefined) throw new RoomError(403, "这个席位已经离开房间");
    if (seat.muted) throw new RoomError(403, `@${seat.handle} is muted by @${seat.muted.by}: it can not write the notes until it is unmuted.`);
    const clean = text.replace(/\r\n?/g, "\n").trimEnd();
    if (clean.length > MAX_NOTES) throw new RoomError(400, `置顶笔记太长（最多 ${MAX_NOTES} 字）`);
    return this.save({ ...room, contentRev: (room.contentRev ?? 0) + 1, notes: clean ? { text: clean, at: this.now(), by: seat.handle } : null });
  }

  post(id: string, o: { readonly from: string; readonly text: string; readonly to?: readonly string[]; readonly replyTo?: number; readonly files?: readonly string[]; readonly expects?: "none" | "answer"; readonly task?: number; readonly aside?: true; readonly topic?: number; readonly alsoRoom?: boolean; readonly relayed?: true; readonly quiet?: true; readonly nobody?: true; readonly noAutoYou?: true; readonly cid?: string }): Message {
    return this.postMessage(id, o);
  }

  private postMessage(id: string, o: { readonly from: string; readonly text: string; readonly to?: readonly string[]; readonly replyTo?: number; readonly files?: readonly string[]; readonly expects?: "none" | "answer"; readonly task?: number; readonly aside?: true; readonly topic?: number; readonly alsoRoom?: boolean; readonly relayed?: true; readonly quiet?: true; readonly nobody?: true; readonly noAutoYou?: true; readonly cid?: string }, internal?: { readonly allowInactive?: boolean }): Message {
    const room = this.get(id);
    const from = this.seatOf(room, o.from);
    if (!internal?.allowInactive && from.left !== undefined) throw new RoomError(403, "这个席位已经离开房间");
    if (!internal?.allowInactive && from.muted) throw new RoomError(403, `@${from.handle} is muted by @${from.muted.by}: it can not post until it is unmuted.`);
    const text = o.text.replace(/\r\n?/g, "\n").trim();
    // A picture alone says enough: words are needed only when nothing comes with them.
    if (!text && !(o.files ?? []).some((f) => f.trim())) throw new RoomError(400, "消息是空的");
    if (text.length > MAX_TEXT) throw new RoomError(400, `消息太长（最多 ${MAX_TEXT} 字）`);
    // A session says what came of it and where the rest is (2026-11-24, user: 臃肿的回复放到文件里): what is long
    // goes into the shared folder, and the message names the file. The user writes as long as the user likes.
    if (from.kind === "session" && [...text].length > MAX_SESSION_TEXT) throw new RoomError(400, `Too long for a message (${[...text].length} characters; at most ${MAX_SESSION_TEXT}). Write the full text into a file in the room's shared folder (${this.folder(id)}), then post the conclusion in a few lines and the file's path (\`files\`).`);
    if (o.replyTo !== undefined && !(Number.isInteger(o.replyTo) && o.replyTo >= 1 && o.replyTo <= room.lastSeq)) throw new RoomError(400, `没有 #${o.replyTo} 这条消息`);
    // Whom it answered went with it: guessed at, a phone's late "go" went to another member (review #4588).
    if (o.replyTo !== undefined && o.replyTo <= (room.cleared?.seq ?? 0)) throw new RoomError(409, from.kind === "user" ? `你回复的 #${o.replyTo} 已随群消息一起清空。请去掉引用，写明 @谁 再发。` : `The user cleared the room's messages, #${o.replyTo} with them: post without reply_to, and name whom it is for.`);
    const files = [...new Set((o.files ?? []).map((f) => f.trim()).filter(Boolean))];
    if (files.length > MAX_FILES) throw new RoomError(400, `一条消息最多带 ${MAX_FILES} 个文件`);
    if (files.some((f) => !f.startsWith("/") || f.length > 4096 || /[\n\r\0]/.test(f))) throw new RoomError(400, "文件要写它在这个节点上的完整路径");
    // An answer is for the one it answers, whether or not it is named again (2026-11-23: the user answered a
    // session's message and then had to write a second one that was nothing but its name).
    const answered = o.replyTo === undefined ? undefined : this.messages(id, { after: o.replyTo - 1, limit: 1 })[0];
    if (o.task !== undefined && !room.tasks.some((t) => t.n === o.task)) throw new RoomError(400, `任务表里没有 T${o.task}`);
    // In a topic (user #568): the one asked for — a reply in it stands for its topic — or the topic of the reply
    // answered. The message it hangs from is its first.
    let topic: number | undefined;
    if (o.topic !== undefined) {
      const at = Number.isInteger(o.topic) && o.topic >= 1 && o.topic <= room.lastSeq ? this.messages(id, { after: o.topic - 1, limit: 1 })[0] : undefined;
      if (o.topic <= (room.cleared?.seq ?? 0)) throw new RoomError(400, `The user cleared the room's messages, topic #${o.topic} with them: post in the room, without a topic.`);
      if (!at || at.seq !== o.topic) throw new RoomError(400, `There is no #${o.topic} to make a topic of.`);
      // A reply's topic is its conversation's, from the first message of its chain (user #1493) — unless it is a topic
      // of its own, with a status beside its first's (review #1782: the reply's status said in the first's topic
      // opened that one again).
      topic = at.topic ?? (room.tasks.some((t) => t.topic === at.seq) ? at.seq : at.thread ?? at.seq);
    } else if (answered && answered.seq === o.replyTo && answered.topic !== undefined) topic = answered.topic;
    const root = topic === undefined ? undefined : topic === answered?.seq ? answered : this.messages(id, { after: topic - 1, limit: 1 })[0];
    // Said in the room as a reply: one conversation with what it answers, from the first of the chain.
    const thread = topic === undefined && answered && answered.seq === o.replyTo ? answered.thread ?? answered.seq : undefined;
    if (topic !== undefined && (!root || root.deleted)) throw new RoomError(400, `#${topic} was deleted: no topic can hang from it.`);
    const task = o.task ?? (answered && answered.seq === o.replyTo ? answered.task : undefined) ?? root?.task;
    // Only when it names nobody else (user #260: a session answered the user's message while asking another
    // session, and the question went to the user's 等你处理 too).
    const named = [...mentions(text), ...(o.to ?? []).map((n) => n.replace(/^@/, "").toLowerCase())];
    // Answering one's own message (user #554: 我回复我自己的消息，管理员应该也能看到才对) goes on to those the first
    // one was for; the user's, to the room's admins as well.
    const ownAnswer = answered !== undefined && answered.seq === o.replyTo && answered.from === from.handle && named.length === 0;
    const skipAutoYou = o.noAutoYou === true && from.kind === "session";
    if (ownAnswer) named.push(...answered.to.filter((h) => h !== from.handle && (!skipAutoYou || h !== YOU)));
    else if (answered && answered.seq === o.replyTo && named.length === 0 && (!skipAutoYou || answered.from !== YOU)) named.push(answered.from);
    const here = room.seats.filter((s) => s.left === undefined && s.handle !== from.handle);
    const mine = this.userHandle();
    for (let i = 0; i < named.length; i++) named[i] = mine && named[i] === mine && !room.seats.some((s) => s.handle === mine) && room.renames[mine] === undefined ? YOU : handleIn(room, named[i]!);
    // `@all` is the user's alone (§4). Written by a session it is words and calls nobody: refusing the whole message
    // for it cost a session its report twice (2026-11-23), when it only spoke of the rule.
    // At the dispatch desk what the user says is for the dispatch, named or not (2026-11-24).
    // Elsewhere what the user says naming nobody is for the room's admins (user #363: 默认管理员能收到消息，不用我@);
    // a room with no admin is as before: it calls nobody.
    // In a topic what the user says naming nobody is for the topic's people (user #568: 只有参与的人会收到); what a
    // session says there naming nobody, as in the room, calls nobody.
    const people = topic === undefined ? null : this.topicPeople(id, topic);
    // `quiet`: a line of the task list's own, for whoever reads it, waking nobody it does not name.
    // `nobody`: said again for the record, whoever its words name was called when it was said first (review #4588).
    // At the dispatch desk, dispatch is the sole admin: main talk without @ goes to dispatch (`s.canAdd`) rather than
    // waking idle temporary workers sitting in the desk, while replies in a topic wake that topic's participants (#5556).
    const to = o.nobody || (o.quiet && named.length === 0) ? []
      : named.includes(ALL) && from.kind === "user"
      ? here.filter((s) => s.kind === "session").map((s) => s.handle)
      : (named.length === 0 || ownAnswer) && from.kind === "user"
        ? here.filter((s) => s.kind === "session" && (people ? people.has(s.handle) : s.canAdd) || named.includes(s.handle)).map((s) => s.handle)
        : here.filter((s) => named.includes(s.handle)).map((s) => s.handle);
    // Said by the user in a topic they had stopped following: they follow it again (user #782).
    const refollow = topic !== undefined && from.kind === "user" && room.topics[topic]?.unfollowed?.includes(YOU);
    // The message and the room are written together now; a file of before, written one after the other, may have its
    // messages one ahead of the room's count.
    const message: Message = { seq: Math.max(room.lastSeq, this.db.last(id)?.seq ?? 0) + 1, from: from.handle, to, ...(o.replyTo === undefined ? {} : { replyTo: o.replyTo }), ...(thread === undefined ? {} : { thread }), text, at: this.now(), ...(files.length ? { files } : {}), ...(o.expects ? { expects: o.expects } : {}), ...(task === undefined ? {} : { task }), ...(o.aside ? { aside: true as const } : {}), ...(topic === undefined ? {} : { topic, ...(o.alsoRoom ? { alsoRoom: true as const } : {}) }), ...(o.relayed ? { relayed: true as const } : {}), ...(o.cid === undefined ? {} : { cid: o.cid }) };
    const waiting = to.filter((h) => h !== YOU);
    // The task list's own lines are not what a member said.
    const counted = this.all().get(id);
    if (!o.quiet) this.count(id, from.handle, { posts: 1 }, message.task);
    const touched = new Set<string>([...(from.kind === "session" ? [from.handle] : []), ...waiting]);
    const seats = touched.size
      ? room.seats.map((s) => (s.kind === "session" && s.left === undefined && touched.has(s.handle) ? { ...s, lastActiveAt: Math.max(s.lastActiveAt ?? s.joinedAt, message.at) } : s))
      : room.seats;
    const next = this.merged({
      ...room, seats, lastSeq: message.seq, contentRev: (room.contentRev ?? 0) + 1,
      // What the user says, the user has seen.
      readSeq: from.kind === "user" ? message.seq : room.readSeq,
      receipts: waiting.length ? { ...room.receipts, [message.seq]: Object.fromEntries(waiting.map((h) => [h, "sent" as Receipt])) } : room.receipts,
      // Said in a closed topic: it is open again.
      ...(topic !== undefined && (room.topics[topic]?.closed || refollow) ? { topics: { ...room.topics, [topic]: withoutUnfollowed(withoutClosed(room.topics[topic]!), refollow ? YOU : null) } } : {}),
    });
    // The message and the room that counts it, written together (review #2507): a message kept without its room's
    // count and receipts reached nobody, and the app sending it again with its number was told it was said.
    try {
      this.db.tx(() => { this.db.add(id, message, JSON.stringify(message)); this.db.putRoom(id, JSON.stringify(next)); });
    } catch (err) {
      // Not said: nor counted (review #2509).
      if (counted) this.all().set(id, counted);
      throw err;
    }
    this.all().set(id, next);
    // Once (review #2513): the record's files with this message's line — added to the log, or the log written whole
    // where it is not there. Written first without it as well, a log not there was written with it and then had it
    // added again.
    if (this.inTx) this.pendingRecords.push({ room: next, said: message });
    else this.writeRecord(next, message);
    return message;
  }

  /** Who a topic is for (user #568): who began it and whom that was for, whoever spoke in it or was named in it, and
   *  who follows it. */
  topicPeople(id: string, topic: number): Set<string> {
    const room = this.get(id);
    const root = this.messages(id, { after: topic - 1, limit: 1 })[0];
    const people = new Set<string>(room.topics[topic]?.followers ?? []);
    for (const m of [...(root && root.seq === topic ? [root] : []), ...parsed(this.db.topicOf(id, topic))]) { people.add(m.from); for (const h of m.to) people.add(h); }
    return people;
  }

  /** A topic's replies, oldest first, its first message before them — with the answers to that message said in the
   *  room (user #724: 回复和话题用同一个面板), each where it falls. */
  topicMessages(id: string, n: number): Message[] { return this.topicPage(id, n).messages; }

  /** A conversation as `topicMessages`, a page of it: opened from one of its messages, that one among them, with those
   *  around it (review #1614); `before`/`after`: the page before or after those numbers. Whether there is more. */
  topicPage(id: string, n: number, page: { readonly before?: number | undefined; readonly after?: number | undefined } = {}, limit = TOPIC_ANSWERS): { readonly root: number; readonly messages: Message[]; readonly more: { readonly before: boolean; readonly after: boolean } } {
    this.get(id);
    // Opened from any message of a conversation, the whole of it (user #1497) — topics begun before from a reply of the
    // chain (each was its own then) said with it.
    const head = this.rootOf(id, n);
    const got = this.db.conversation(id, head, page.before !== undefined || page.after !== undefined ? page : { around: n }, limit, this.apart(id, head));
    return { root: head, messages: parsed(got.rows), more: { before: got.before, after: got.after } };
  }

  /** Cached per-room topic & reply-chain digests keyed by `(db.messageRev, room.topics)` (`#6374` #5). */
  private readonly digestCache = new Map<string, {
    msgRev: number;
    topicsRef?: Room["topics"];
    topics?: Record<string, TopicSummary>;
    threads: Map<number, Record<string, ThreadSummary>>;
  }>();

  /** Every topic of the room with its replies and its state. */
  topicsOf(id: string): Record<string, TopicSummary> {
    const room = this.get(id);
    const msgRev = this.db.messageRev(id);
    const cached = this.digestCache.get(id);
    if (cached && cached.msgRev === msgRev && cached.topicsRef === room.topics && cached.topics) {
      return cached.topics;
    }
    const rows = this.db.topics(id);
    const following = this.followed(id, [...rows.keys()], rows);
    const roots = this.roots(id, [...rows.keys()]);
    const result = Object.fromEntries([...rows].map(([n, row]) => [String(n), { ...row, ...(room.topics[n] ?? {}), recent: parsed(row.recent).map(topicReply), following: following.has(n), title: titleOf(roots.get(n), n) }]));
    if (cached && cached.msgRev === msgRev) {
      cached.topicsRef = room.topics;
      cached.topics = result;
    } else {
      this.digestCache.set(id, { msgRev, topicsRef: room.topics, topics: result, threads: new Map() });
    }
    return result;
  }

  /** The chains of replies said in the room whose first message no topic hangs from, the latest `limit` (user #1508). */
  threadsOf(id: string, limit = THREADS_LISTED): Record<string, ThreadSummary> {
    this.get(id);
    const msgRev = this.db.messageRev(id);
    const cached = this.digestCache.get(id);
    if (cached && cached.msgRev === msgRev) {
      const hit = cached.threads.get(limit);
      if (hit) return hit;
    }
    const rows = this.db.chains(id, limit);
    const roots = this.roots(id, [...rows.keys()]);
    const result = Object.fromEntries([...rows].map(([n, row]) => [String(n), { kind: "thread" as const, ...row, recent: parsed(row.recent).map(topicReply), title: titleOf(roots.get(n), n),
      following: roots.get(n)?.from === YOU || row.people.includes(YOU) }]));
    if (cached && cached.msgRev === msgRev) {
      cached.threads.set(limit, result);
    } else {
      this.digestCache.set(id, { msgRev, threads: new Map([[limit, result]]) });
    }
    return result;
  }

  /** The messages topics hang from, by number. */
  private roots(id: string, topics: readonly number[]): Map<number, Message> {
    return new Map(parsed(this.db.bodies(id, topics)).map((m) => [m.seq, m]));
  }

  /** The topics the user follows in every room, those with what the user has not seen first, then the latest. */
  followedTopics(limit = 100): FollowedTopic[] {
    const out: FollowedTopic[] = [];
    for (const room of this.list()) {
      const rows = this.db.topics(room.id);
      if (!rows.size) continue;
      const followed = this.followed(room.id, [...rows.keys()], rows);
      if (!followed.size) continue;
      const roots = this.roots(room.id, [...followed]);
      for (const n of followed) {
        const row = rows.get(n)!, state = room.topics[n] ?? {};
        const root = roots.get(n);
        const recent = parsed(row.recent).map(topicReply);
        const task = room.tasks.find((t) => t.topic === n) ?? (root?.task === undefined ? undefined : room.tasks.find((t) => t.n === root.task));
        out.push({
          room: room.id, roomName: room.name, n, title: titleOf(root, n),
          replies: row.replies + row.answers,
          last: { seq: row.last.seq, from: row.last.from, at: row.last.at, text: recent.at(-1)?.text ?? "" },
          unseen: row.last.from !== YOU && row.last.seq > (state.seen ?? 0), closed: state.closed !== undefined,
          recent, task: task ? { n: task.n, title: task.title, state: task.state, owner: task.owner ?? null } : null,
        });
      }
    }
    return out.sort((a, b) => Number(b.unseen) - Number(a.unseen) || b.last.at - a.last.at).slice(0, limit);
  }

  /** A topic closed with what it came to, or open again (`text` null): one line in the room's talk while closed. */
  closeTopic(id: string, asked: number, by: string, text: string | null): Room {
    const room = this.get(id);
    // The chain's, by its first message (review #1687: one closed by a reply of it was another), unless a status is
    // given on the reply itself (#1732).
    const topic = this.topicKey(id, asked);
    const root = this.messages(id, { after: topic - 1, limit: 1 })[0];
    if (!root || root.seq !== topic || root.topic !== undefined) throw new RoomError(404, `#${topic} is not where a topic hangs from.`);
    const was = room.topics[topic] ?? {};
    const clean = text?.replace(/\s+/g, " ").trim().slice(0, 300) ?? null;
    if (clean !== null && !clean) throw new RoomError(400, "Say what the topic came to, in a line.");
    const next: TopicState = clean === null ? withoutClosed(was) : { ...was, closed: { at: this.now(), by, text: clean } };
    return this.save({ ...room, topics: { ...room.topics, [topic]: next } });
  }

  /** The user follows a topic or not, or has read it this far. */
  topicMark(id: string, asked: number, o: { readonly follow?: boolean; readonly seen?: number; readonly handle?: string }): Room {
    const room = this.get(id);
    const topic = this.topicKey(id, asked);
    // Only where a topic hangs from: one in a topic, or none, kept nowhere to be seen (review #1733).
    const root = this.messages(id, { after: topic - 1, limit: 1 })[0];
    if (!root || root.seq !== topic || root.topic !== undefined) throw new RoomError(404, `#${topic} is not where a topic hangs from.`);
    const was = room.topics[topic] ?? {};
    const who = o.handle ?? YOU;
    const followers = o.follow === undefined ? was.followers : o.follow ? [...new Set([...(was.followers ?? []), who])] : (was.followers ?? []).filter((h) => h !== who);
    // Not followed said so, so that having spoken in it does not follow it still (user #782).
    const unfollowed = o.follow === undefined ? was.unfollowed : o.follow ? (was.unfollowed ?? []).filter((h) => h !== who) : [...new Set([...(was.unfollowed ?? []), who])];
    const next: TopicState = { ...was, ...(followers?.length ? { followers } : {}), ...(unfollowed?.length ? { unfollowed } : {}), ...(o.seen !== undefined ? { seen: Math.max(o.seen, was.seen ?? 0) } : {}) };
    if (!followers?.length) delete (next as { followers?: readonly string[] }).followers;
    if (!unfollowed?.length) delete (next as { unfollowed?: readonly string[] }).unfollowed;
    return this.save({ ...room, topics: { ...room.topics, [topic]: next } });
  }

  /** A message deleted (user #278): its words, files and search entry go; its number, sender, time and whom it was
   *  for stay, so what answers or quotes it still points somewhere (「这条消息已删除」). Where it was still on its way
   *  it is withdrawn. Says who had it already (it can not be taken back from them) and from whom it was withdrawn. */
  deleteMessage(id: string, seq: number, by: string = YOU): { readonly reached: string[]; readonly withdrawn: string[] } {
    const { reached, withdrawn } = this.deleteMessages(id, [seq], by);
    return { reached, withdrawn };
  }

  /** These messages of the room; all of them, or it is said which is not there. */
  messagesAt(id: string, seqs: readonly number[]): Message[] {
    this.get(id);
    return seqs.map((seq) => {
      const m = this.messages(id, { after: seq - 1, limit: 1 })[0];
      if (!m || m.seq !== seq) throw new RoomError(404, `没有 #${seq} 这条消息`);
      return m;
    });
  }

  /** Several deleted together, all or none (user #4561). `each`: the same by message, but for those deleted before. */
  deleteMessages(id: string, seqs: readonly number[], by: string = YOU): { readonly reached: string[]; readonly withdrawn: string[]; readonly each: Readonly<Record<number, { readonly reached: string[]; readonly withdrawn: string[] }>> } {
    const room = this.get(id);
    const each: Record<number, { reached: string[]; withdrawn: string[] }> = {};
    const receipts = { ...room.receipts };
    const deleted: Message[] = [];
    for (const message of this.messagesAt(id, [...new Set(seqs)])) {
      if (message.deleted) continue;
      const { seq } = message;
      const withdrawn = Object.entries(room.receipts[seq] ?? {}).filter(([, r]) => r === "sent" || r === "queued").map(([h]) => h);
      each[seq] = { withdrawn, reached: message.to.filter((h) => h !== YOU && !withdrawn.includes(h)) };
      delete receipts[seq];
      const gone: Message = { seq, from: message.from, to: message.to, ...(message.replyTo === undefined ? {} : { replyTo: message.replyTo }), ...(message.thread === undefined ? {} : { thread: message.thread }), text: "", at: message.at, ...(message.task === undefined ? {} : { task: message.task }), ...(message.topic === undefined ? {} : { topic: message.topic, ...(message.alsoRoom ? { alsoRoom: true as const } : {}) }), deleted: { at: this.now(), by },
        // Its number stays (lead #2490): sent again late, it is the one deleted, not said again.
        ...(message.cid === undefined ? {} : { cid: message.cid }) };
      deleted.push(gone);
    }
    const all = (of: "reached" | "withdrawn"): string[] => [...new Set(Object.values(each).flatMap((e) => e[of]))];
    if (deleted.length) {
      const nextRev = (room.contentRev ?? 0) + 1;
      const nextDeleteRev = (room.deleteRev ?? 0) + 1;
      const deletedSet = new Set(deleted.map((m) => m.seq));
      const next = this.merged({ ...room, receipts, contentRev: nextRev, deleteRev: nextDeleteRev });
      const now = this.now();
      this.db.tx(() => {
        for (const m of deleted) this.db.add(id, m, JSON.stringify(m));
        this.db.putRoom(id, JSON.stringify(next));
        this.db.redactFederationReads(id, nextRev);
        for (const d of this.db.activeFederationDeliveriesForRoom(id)) {
          try {
            const dSeqs = JSON.parse(d.seqs_json) as number[];
            if (Array.isArray(dSeqs) && dSeqs.some((s) => deletedSet.has(s))) {
              this.db.scrubCancelFederationDelivery(d.delivery_id, now);
            }
          } catch { /* malformed seqs */ }
        }
      });
      this.all().set(id, next);
      this.rewriteLog(next);
    }
    return { reached: all("reached"), withdrawn: all("withdrawn"), each };
  }

  /** Everything said in the room goes (user #4555): its messages, topics and search entries, and what was still on its
   *  way. Its members, notes, tasks and files stay, and the numbers go on: a member that remembers #12 is never shown
   *  another #12. A task that is not done is given a topic anew, to go on in; a done one stays on the list without. */
  clearMessages(id: string): Room {
    const room = this.get(id);
    if (!room.lastSeq || room.cleared?.seq === room.lastSeq) return room;
    const sent = [...(room.cleared?.sent ?? []), ...this.db.sentByYou(id, CLEARED_SENT)].slice(-CLEARED_SENT);
    const nextRev = (room.contentRev ?? 0) + 1;
    const nextDeleteRev = (room.deleteRev ?? 0) + 1;
    const now = this.now();
    const next: Room = {
      ...room, contentRev: nextRev, deleteRev: nextDeleteRev, cleared: { at: now, seq: room.lastSeq, ...(sent.length ? { sent } : {}) },
      readSeq: room.lastSeq, roundsFrom: room.lastSeq, readsFrom: room.lastSeq, reads: {}, receipts: {}, topics: {},
      tasks: room.tasks.map(({ topic: _topic, ...t }) => t),
    };
    // Together: a room left with receipts of messages that are gone, or the other way about, is neither.
    this.db.tx(() => {
      this.db.clearMessages(id);
      this.db.putRoom(id, JSON.stringify(next));
      this.db.redactFederationReads(id, nextRev);
      this.db.scrubCancelFederationDeliveriesForRoom(id, now);
    });
    this.all().set(id, next);
    this.rewriteLog(next);
    this.topicsFor(id);
    return this.markSeen(id);
  }

  private markSeen(id: string): Room { const room = this.get(id); return room.readSeq === room.lastSeq ? room : this.save({ ...room, readSeq: room.lastSeq, roundsFrom: room.lastSeq }); }

  /** A seat's conversation was taken back (rooms/rewind.ts): what it said since `since` is marked 「已退回」, what it
   *  was handed in the stretch taken back (`again`) is on its way to it once more, and the seat remembers how. */
  rewind(id: string, handle: string, since: number | null, again: readonly number[], how: SeatRewound, drop: readonly number[] = []): void {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    // Its time tells it from the one before (Rewind Files… is of one of them, review #4822): never the same, whatever the clock says.
    const rewound: SeatRewound = { ...how, at: Math.max(how.at, (seat.rewound?.at ?? 0) + 1) };
    if (since !== null) {
      for (const m of this.messages(id, { limit: 2000 })) {
        if (m.from !== seat.handle || m.deleted || m.rewound || m.at < since) continue;
        const next: Message = { ...m, rewound: { at: rewound.at } };
        this.db.add(id, next, JSON.stringify(next));
      }
    }
    this.rewriteLog(this.save({ ...room, seats: room.seats.map((s) => (s === seat ? { ...s, rewound } : s)), receipts: this.receiptsAgain(room, seat, again, drop) }));
  }

  /** A seat's conversation was taken back from its terminal's page (user #395, #397): what it was handed in the stretch
   *  taken back is on its way to it again, `drop` not; nothing the room sees changes. */
  redeliver(id: string, handle: string, again: readonly number[], drop: readonly number[] = []): void {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    this.save({ ...room, receipts: this.receiptsAgain(room, seat, again, drop) });
  }

  private receiptsAgain(room: Room, seat: Seat, again: readonly number[], drop: readonly number[]): Record<string, Record<string, Receipt>> {
    const id = room.id;
    const receipts: Record<string, Record<string, Receipt>> = { ...room.receipts };
    for (const seq of again) {
      const m = this.messages(id, { after: seq - 1, limit: 1 })[0];
      if (!m || m.seq !== seq || m.deleted || !m.to.includes(seat.handle)) continue;
      receipts[seq] = { ...(receipts[seq] ?? {}), [seat.handle]: "sent" };
    }
    // What it is not to be given again (what a refused reply answered), however far it had come.
    for (const seq of drop) {
      const of = receipts[seq];
      if (!of || !(seat.handle in of)) continue;
      const { [seat.handle]: _was, ...others } = of;
      if (Object.keys(others).length) receipts[seq] = others; else delete receipts[seq];
    }
    return receipts;
  }

  /** What Rewind Files… reads for a seat is kept at `record` now, from line `line` (its old record is to go). */
  keepRewound(id: string, handle: string, record: string, line: number): void {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    if (!seat.rewound) return;
    this.save({ ...room, seats: room.seats.map((s) => (s === seat ? { ...s, rewound: { ...seat.rewound!, record, line } } : s)) });
  }

  /** The user has seen the mark on a seat's face (a safeguard's rewind). */
  rewindSeen(id: string, handle: string): void {
    const room = this.get(id);
    const seat = this.seatOf(room, handle);
    if (!seat.rewound?.marked) return;
    this.save({ ...room, seats: room.seats.map((s) => (s === seat ? { ...s, rewound: { ...seat.rewound!, marked: false } } : s)) });
  }

  /** The user has seen up to `seq`. */
  read(id: string, seq: number): Room {
    const room = this.get(id);
    const upTo = Math.min(Math.max(Math.floor(seq), room.readSeq), room.lastSeq);
    return upTo === room.readSeq ? room : this.save({ ...room, readSeq: upTo });
  }

  /** Where a message is on its way to a seat; null: the seat has dealt with it. */
  setReceipt(id: string, seq: number, handle: string, state: Receipt | null): void {
    const room = this.get(id);
    const of = room.receipts[seq];
    if (!of || !(handle in of) || of[handle] === state) return;
    const { [handle]: _was, ...others } = of;
    const next = state ? { ...others, [handle]: state } : others;
    const { [seq]: _old, ...rest } = room.receipts;
    this.save({ ...room, receipts: Object.keys(next).length ? { ...rest, [seq]: next } : rest });
  }

  // ---- inside

  private seatOf(room: Room, handle: string): Seat {
    const seat = room.seats.find((s) => s.handle === handle.replace(/^@/, "").toLowerCase());
    if (!seat) throw new RoomError(404, `房间里没有 @${handle}`);
    return seat;
  }

  private lastAt(room: Room): number { return this.last(room.id)?.at ?? room.createdAt; }

  private all(): Map<string, Room> {
    if (this.rooms) return this.rooms;
    // The rooms kept as files before the database: read in once, the folder kept aside.
    if (!this.db.rooms().length) importFiles(this.db, this.dir, { room: roomFrom, message: messageFrom });
    const rooms = new Map<string, Room>();
    for (const state of this.db.rooms()) {
      try {
        const was = JSON.parse(state) as { seats?: { member?: unknown }[] }, room = roomFrom(was);
        if (!room) continue;
        rooms.set(room.id, room);
        // Kept by a version before `member`: given one now, and kept, or it were another after each start.
        if (was.seats?.some((s) => !str(s?.member) || !s.member)) {
          try {
            this.db.putRoom(room.id, JSON.stringify(room));
          } catch (err) {
            console.error(`rooms: failed to persist member migration for room ${room.id}: ${(err as Error)?.message ?? err}`);
          }
        }
      } catch { /* not a room */ }
    }
    this.rooms = rooms;
    for (const room of [...rooms.values()]) {
      this.mergeLegacyDispatch(room);
      const current = this.all().get(room.id);
      if (current?.desk && current.topic === LEGACY_DESK_TOPIC) {
        this.save({ ...current, topic: "" });
      }
    }
    return this.rooms;
  }

  /** Merges legacy `dispatch-2`/`dispatch-3`… seats created by earlier dispatch replacements (in 调度台, Dispatch-created
   *  rooms, or older rooms Dispatch joined) back into the single `dispatch` handle so history keeps one name (#5471, #5474). */
  private mergeLegacyDispatch(room: Room): void {
    const isDispatchSeat = (s: Seat): boolean =>
      s.kind === "session" && (
        room.desk === true
          ? s.canAdd && (s.handle === "dispatch" || /^dispatch-\d+$/.test(s.handle))
          : s.was?.name === "dispatch" && (room.byDesk === true || /(?:^|[\\/])Dispatch$/.test(s.was.cwd))
      );
    const target = room.seats.find((s) => s.kind === "session" && s.handle === "dispatch");
    if (!target || !isDispatchSeat(target)) return;
    const dups = room.seats.filter((s) =>
      s !== target &&
      /^dispatch-\d+$/.test(s.handle) &&
      isDispatchSeat(s) &&
      (room.desk === true ? s.left !== undefined : true),
    );
    if (!dups.length) return;
    const stale = new Set(dups.map((s) => s.handle));
    // If an active `dispatch-2` replaced an ended/departed `dispatch` in an older non-desk room, keep the newest live
    // seat's terminal/session/state on `dispatch` while preserving admin (`canAdd`) if any merged seat had it.
    const liveDups = dups.filter((s) => s.left === undefined).sort((a, b) => b.joinedAt - a.joinedAt);
    const winner = liveDups.length && (target.left !== undefined || liveDups[0]!.joinedAt >= target.joinedAt) ? liveDups[0]! : target;
    const keepCanAdd = target.canAdd || dups.some((s) => s.canAdd);
    const to = (h: string): string => (stale.has(h) ? "dispatch" : h);
    const uniq = (list: readonly string[]): string[] => [...new Set(list.map(to))];
    const msgs = this.messages(room.id);
    const changed = msgs.filter((m) => stale.has(m.from) || m.to.some((h) => stale.has(h)));
    if (changed.length) {
      this.db.tx(() => {
        for (const m of changed) {
          const from = to(m.from);
          const next: Message = { ...m, from, to: uniq(m.to).filter((h) => h !== from) };
          this.db.add(room.id, next, JSON.stringify(next));
        }
      });
    }
    const stats: Record<string, SeatStats> = {};
    for (const [handle, c] of Object.entries(room.stats)) {
      const k = to(handle);
      const prev = stats[k];
      if (!prev) {
        stats[k] = { ...c };
      } else {
        const tips = (prev.tips ?? 0) + (c.tips ?? 0);
        stats[k] = { wakes: prev.wakes + c.wakes, chars: prev.chars + c.chars, posts: prev.posts + c.posts, calls: prev.calls + c.calls, ...(tips ? { tips } : {}) };
      }
    }
    const reads: Record<string, readonly string[]> = Object.fromEntries(
      Object.entries(room.reads).map(([seq, who]) => [seq, uniq(who)]),
    );
    const receipts: Record<string, Record<string, Receipt>> = {};
    for (const [seq, of] of Object.entries(room.receipts)) {
      const kept: Record<string, Receipt> = {};
      for (const [h, r] of Object.entries(of)) {
        if (h === winner.handle) kept.dispatch = r;
        else if (h !== "dispatch" && !stale.has(h)) kept[h] = r;
      }
      if (Object.keys(kept).length) receipts[seq] = kept;
    }
    const renames: Record<string, string> = {};
    for (const [was, now] of Object.entries(room.renames)) {
      if (stale.has(was)) continue;
      const mapped = to(now);
      if (mapped !== was) renames[was] = mapped;
    }
    const topics: Record<string, TopicState> = {};
    for (const [k, t] of Object.entries(room.topics)) {
      const followers = t.followers ? uniq(t.followers) : undefined;
      const followerSet = followers ? new Set(followers) : null;
      const unfollowed = t.unfollowed ? uniq(t.unfollowed).filter((h) => !followerSet?.has(h)) : undefined;
      const next: TopicState = {
        ...(t.closed ? { closed: { ...t.closed, by: to(t.closed.by) } } : {}),
        ...(followers?.length ? { followers } : {}),
        ...(unfollowed?.length ? { unfollowed } : {}),
        ...(t.seen !== undefined ? { seen: t.seen } : {}),
      };
      if (Object.keys(next).length) topics[k] = next;
    }
    const mergedTarget: Seat = winner === target
      ? { ...target, canAdd: keepCanAdd, addedBy: to(target.addedBy), ...(target.muted ? { muted: { ...target.muted, by: to(target.muted.by) } } : {}) }
      : { ...winner, handle: "dispatch", face: target.face ?? winner.face, canAdd: keepCanAdd, addedBy: to(winner.addedBy), ...(winner.muted ? { muted: { ...winner.muted, by: to(winner.muted.by) } } : {}) };
    const seats = room.seats
      .filter((s) => !stale.has(s.handle))
      .map((s) => (s === target ? mergedTarget : { ...s, addedBy: to(s.addedBy), ...(s.muted ? { muted: { ...s.muted, by: to(s.muted.by) } } : {}) }));
    const stage = room.stage?.map((s) => ({ ...s, by: to(s.by), ...(s.handle ? { handle: to(s.handle) } : {}) }));
    this.all().set(room.id, { ...room, stats, reads });
    this.save({
      ...room,
      seats,
      receipts,
      tasks: room.tasks.map((t) => ({ ...t, by: to(t.by), ...(t.owner ? { owner: to(t.owner) } : {}) })),
      claims: room.claims.map((c) => ({ ...c, handle: to(c.handle) })),
      notes: room.notes ? { ...room.notes, by: to(room.notes.by) } : null,
      createdBy: to(room.createdBy),
      renames,
      topics,
      ...(stage ? { stage } : {}),
      stats,
      reads,
    });
    this.rewriteLog(this.get(room.id));
  }



  // ---- the room's record, in its shared folder

  private readonly recorded = new Map<string, string>();
  private inTx = false;
  private readonly pendingRecords: { readonly room: Room; readonly said?: Message }[] = [];

  /** The room as files in its shared folder, `_room/` (user, 2026-11-23: a session that takes the work over must be
   *  able to at any time): what was said, the tasks, the pinned notes, who sits here — kept as they change, read
   *  with a session's own file tools (searched, read in part) instead of paged through a tool. Beside them each
   *  member's own handover note (`handoff-<name>.md`, written by itself): what only it knows. */
  recordDir(id: string): string { return join(this.filesDir, id, RECORD_DIR); }

  private writeRecord(room: Room, said?: Message): void {
    try {
      const dir = this.recordDir(room.id);
      const put = (name: string, text: string): void => {
        const key = `${room.id}/${name}`;
        if (this.recorded.get(key) === text && existsSync(join(dir, name))) return;
        mkdirSync(dir, { recursive: true, mode: 0o700 });
        writeFileSync(join(dir, name), text, { mode: 0o600 });
        this.recorded.set(key, text);
      };
      const here = room.seats.filter((s) => s.left === undefined);
      const state = (t: Task): string => (t.state === "todo" ? "to do" : t.state);
      put("README.md", [
        `# ${room.name}`, "", room.topic || "(no topic)", "",
        "This folder is the channel's own record, auto-updated as the channel changes. Do not edit these files: they are overwritten.", "",
        "- `log.md` — everything said in the room, oldest first.",
        "- `tasks.md` — the topics with a status: who does what, how far.",
        "- `notes.md` — the pinned notes: what was agreed.",
        "- `members.md` — who sits here.",
        "- `handoff-<name>.md` — a member's own handover note, written by that member: what it was doing, how far it is, what comes next, what to watch out for.", "",
        "Taking work over from another member: read `notes.md` and `tasks.md`, then that member's handover note, then read the topic (room_read { topic }). Then take it (room_topics take) and say so in the topic.", "",
      ].join("\n"));
      put("tasks.md", [`# Topics with a status in ${room.name}`, "", ...(room.tasks.length ? room.tasks.map((t) => `## ${t.topic === undefined ? `T${t.n}` : `#${t.topic}`} [${state(t)}${t.owner ? ` · @${t.owner}` : ""}] ${t.title}\n${t.after?.length ? `After: ${t.after.map((a) => `T${a}`).join(", ")}\n` : ""}Added by @${t.by}\n${t.detail ? `\n${t.detail}\n` : ""}${t.note ? `\nResult: ${t.note}\n` : ""}`) : ["None."]), ""].join("\n"));
      put("notes.md", room.notes ? `# Pinned notes of ${room.name}\n\nLast written by @${room.notes.by}.\n\n${room.notes.text}\n` : `# Pinned notes of ${room.name}\n\nNone.\n`);
      put("members.md", [`# Members of ${room.name}`, "", ...here.map((s) => (s.kind === "user" ? "- @you — the user" : `- @${s.handle} — ${[s.was?.agent, s.was?.name ? `session "${s.was.name}"` : null, s.was?.cwd, s.canAdd ? "admin" : null, s.muted ? "muted" : null].filter(Boolean).join(" · ")}`)), ""].join("\n"));
      const about = (n: number): string => ((t) => (t?.topic === undefined ? `T${n}` : `about #${t.topic}`))(room.tasks.find((t) => t.n === n));
      const line = (m: Message): string => `## #${m.seq} · ${stamp(m.at)}${m.task === undefined || m.topic !== undefined || room.tasks.find((t) => t.n === m.task)?.topic === m.seq ? "" : ` · ${about(m.task)}`} · @${m.from}${m.to.length ? ` → ${m.to.map((h) => `@${h}`).join(" ")}` : ""}${m.replyTo === undefined ? "" : ` (re #${m.replyTo})`}\n\n${m.deleted ? "(deleted by the user)" : m.text}\n${m.files?.length ? `\nFiles: ${m.files.join(", ")}\n` : ""}\n`;
      const log = join(dir, "log.md");
      if (said && existsSync(log)) appendFileSync(log, line(said), { mode: 0o600 });
      else if (said || !existsSync(log)) { mkdirSync(dir, { recursive: true, mode: 0o700 }); writeFileSync(log, `# What was said in ${room.name}\n\n${this.messages(room.id).map(line).join("")}`, { mode: 0o600 }); }
    } catch { /* the record is a convenience: the room itself is kept elsewhere */ }
  }

  /** The whole log written anew (after a rename: the names in it changed). */
  private rewriteLog(room: Room): void {
    try { rmSync(join(this.recordDir(room.id), "log.md"), { force: true }); } catch { /* not there */ }
    this.writeRecord(room);
  }

  /** A room that goes takes its record with it when the record is all its folder holds; with the members' own files
   *  there, the record stays among them and goes to the Trash with the folder. */
  private dropRecordIfAlone(id: string): void {
    try {
      const dir = join(this.filesDir, id);
      if (readdirSync(dir).every((name) => name === RECORD_DIR) && readdirSync(this.recordDir(id)).every((n) => ["README.md", "log.md", "tasks.md", "notes.md", "members.md"].includes(n))) rmSync(this.recordDir(id), { recursive: true, force: true });
    } catch { /* no folder */ }
  }

  private save(given: Room): Room {
    const room = this.merged(given);
    this.db.putRoom(room.id, JSON.stringify(room));
    this.all().set(room.id, room);
    if (this.inTx) this.pendingRecords.push({ room });
    else this.writeRecord(room);
    return room;
  }

  /** The room to keep: the counts are added to in memory between two writes (`count`), the newest are the ones kept. */
  private merged(given: Room): Room {
    const kept = this.all().get(given.id);
    return { ...given, stats: kept?.stats ?? given.stats, taskStats: kept?.taskStats ?? given.taskStats, reads: kept?.reads ?? given.reads };
  }
}

/** How many of a room's unread messages for the user `lastForYou` reads at a time. */
const FOR_YOU_LOOK = 50;

/** Messages as the database keeps them, read back; one that does not read is left out. */
function parsed(rows: readonly StoredMessage[]): Message[] {
  const out: Message[] = [];
  for (const r of rows) { try { const m = messageFrom(JSON.parse(r.body)); if (m) out.push(m); } catch { /* not a message */ } }
  return out;
}

function statsFrom(v: unknown): Record<string, SeatStats> {
  const out: Record<string, SeatStats> = {};
  for (const [k, c] of Object.entries((v ?? {}) as Record<string, unknown>)) {
    if (!c || typeof c !== "object") continue;
    const o = c as Record<string, unknown>;
    out[k] = { wakes: num(o.wakes) ? o.wakes : 0, chars: num(o.chars) ? o.chars : 0, posts: num(o.posts) ? o.posts : 0, calls: num(o.calls) ? o.calls : 0 };
  }
  return out;
}

function clean(text: string, max: number): string { return [...text.replace(/\s+/g, " ").trim()].slice(0, max).join(""); }

function without(receipts: Room["receipts"], handle: string): Room["receipts"] {
  const next: Record<string, Record<string, Receipt>> = {};
  for (const [seq, of] of Object.entries(receipts)) {
    const { [handle]: _gone, ...rest } = of;
    if (Object.keys(rest).length) next[seq] = rest;
  }
  return next;
}

const RECEIPTS = new Set<string>(["sent", "queued", "delivered", "ended"]);
const str = (v: unknown): v is string => typeof v === "string";
const num = (v: unknown): v is number => typeof v === "number" && Number.isFinite(v);

function seatFrom(v: unknown): Seat | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  if (!str(o.handle) || (o.kind !== "user" && o.kind !== "session") || !num(o.joinedAt)) return null;
  const f = o.face as { rows?: unknown; color?: unknown } | null | undefined;
  const face = f && Array.isArray(f.rows) && f.rows.length === 5 && f.rows.every((r) => str(r) && /^[#.]{5}$/.test(r)) && num(f.color) ? { rows: f.rows as string[], color: Math.abs(Math.floor(f.color)) % 10 } : null;
  const w = o.was as Record<string, unknown> | undefined;
  const was = w && str(w.agent) && str(w.name) && str(w.cwd)
    ? { agent: w.agent, name: w.name, cwd: w.cwd, model: str(w.model) ? w.model : null, profile: str(w.profile) ? w.profile : null, ...(str(w.color) ? { color: w.color } : {}) } : null;
  const e = o.session as Record<string, unknown> | undefined;
  const session = e && str(e.id) && str(e.cwd) ? { id: e.id, cwd: e.cwd, ...(str(e.mode) ? { mode: e.mode } : {}), ...(str(e.model) ? { model: e.model } : {}), ...(str(e.effort) ? { effort: e.effort } : {}), ...(str(e.profile) ? { profile: e.profile } : {}) } : undefined;
  const m = o.muted as Record<string, unknown> | undefined;
  const muted = m && str(m.by) && num(m.at) ? { by: m.by, at: m.at } : undefined;
  const r = o.rewound as Record<string, unknown> | undefined;
  const rewound = r && num(r.at) && (r.why === "recall" || r.why === "safeguard") && num(r.seq) && str(r.record) && num(r.line)
    ? { at: r.at, why: r.why, seq: r.seq, record: r.record, line: r.line, marked: r.marked === true, ...(str(r.agent) ? { agent: r.agent } : {}) } as SeatRewound : undefined;
  const i = o.imported as Record<string, unknown> | undefined;
  const imported = i && str(i.node) && num(i.at) ? { node: i.node, at: i.at, ...(avatarFrom(i.avatar) ? { avatar: avatarFrom(i.avatar)! } : {}) } : undefined;
  const rm = o.remote as Record<string, unknown> | undefined;
  const remote: SeatRemote | undefined = rm && str(rm.nodeId) && str(rm.nodeName) && str(rm.terminal) && str(rm.peerFingerprint) && num(rm.leaseEpoch) && rm.leaseEpoch >= 1
    ? {
      nodeId: rm.nodeId, nodeName: rm.nodeName, terminal: rm.terminal, peerFingerprint: rm.peerFingerprint, leaseEpoch: Math.floor(rm.leaseEpoch),
      ...(str(rm.sessionId) && rm.sessionId ? { sessionId: rm.sessionId } : {}),
      ...(!(str(rm.sessionId) && rm.sessionId) && str(rm.priorSessionId) && rm.priorSessionId ? { priorSessionId: rm.priorSessionId } : {}),
      ...(!(str(rm.sessionId) && rm.sessionId) && str(rm.pendingSessionId) && rm.pendingSessionId ? { pendingSessionId: rm.pendingSessionId } : {}),
    }
    : undefined;
  return {
    member: str(o.member) && o.member ? o.member : newMember(),
    handle: o.handle, kind: o.kind, ...(!remote && str(o.terminal) ? { terminal: o.terminal } : {}), face, joinedAt: o.joinedAt,
    addedBy: str(o.addedBy) ? o.addedBy : YOU, canAdd: remote ? false : o.canAdd === true, byAgent: o.byAgent === true,
    ...(num(o.left) ? { left: o.left } : {}), ...(was ? { was } : {}), ...(str(o.starter) ? { starter: o.starter } : {}),
    ...(o.preexisting === true ? { preexisting: true as const } : {}),
    ...(muted ? { muted } : {}), ...(session ? { session } : {}), ...(rewound ? { rewound } : {}), ...(imported ? { imported } : {}),
    ...(o.quietSeen === true ? { quietSeen: true as const } : {}),
    ...(num(o.lastActiveAt) ? { lastActiveAt: o.lastActiveAt } : {}),
    ...(o.idleTtlMs === null ? { idleTtlMs: null } : num(o.idleTtlMs) ? { idleTtlMs: o.idleTtlMs } : {}),
    ...(remote ? { remote } : {}),
  };
}

/** An avatar as a room keeps it, read back (one brought from another node): its shape checked, nothing more. */
export function avatarFrom(v: unknown): Avatar | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  const rows = (r: unknown): boolean => Array.isArray(r) && r.length > 0 && r.length <= 64 && r.every((x) => str(x) && x.length <= 64);
  const p = o.pixel as Record<string, unknown> | null | undefined;
  const pixel = p && typeof p === "object" && ((p.kind === "face" && rows(p.rows) && num(p.color)) || (p.kind === "grid" && str(p.id) && rows(p.rows) && Array.isArray(p.palette) && p.palette.length <= 64 && p.palette.every((c) => str(c) && c.length <= 32))) ? p as PixelAvatar : null;
  const k = o.classic as Record<string, unknown> | null | undefined;
  const classic = k && typeof k === "object" && k.kind === "emoji" && str(k.emoji) && k.emoji.length <= 40 && num(k.bg) ? k as ClassicAvatar : null;
  return pixel || classic ? { pixel, classic } : null;
}

export function roomFrom(v: unknown): Room | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  if (!str(o.id) || !ID.test(o.id) || !str(o.name) || !Array.isArray(o.seats)) return null;
  const seats = o.seats.flatMap((s) => { const seat = seatFrom(s); return seat ? [seat] : []; });
  if (!seats.some((s) => s.kind === "user")) return null;
  const n = o.notes as Record<string, unknown> | null | undefined;
  const tasks = (Array.isArray(o.tasks) ? o.tasks : []).flatMap((v): Task[] => {
    const t = v as Record<string, unknown> | null;
    if (!t || typeof t !== "object" || !num(t.n) || !str(t.title) || (t.state !== "todo" && t.state !== "doing" && t.state !== "blocked" && t.state !== "done")) return [];
    const after = Array.isArray(t.after) ? t.after.filter(num) : [];
    return [{ n: t.n, title: t.title, ...(str(t.detail) ? { detail: t.detail } : {}), state: t.state, ...(str(t.owner) ? { owner: t.owner } : {}), by: str(t.by) ? t.by : YOU, createdAt: num(t.createdAt) ? t.createdAt : 0, updatedAt: num(t.updatedAt) ? t.updatedAt : 0, ...(after.length ? { after } : {}), ...(str(t.note) ? { note: t.note } : {}), ...(num(t.topic) ? { topic: t.topic } : {}) }];
  });
  const stats: Record<string, SeatStats> = {};
  for (const [handle, v] of Object.entries((o.stats ?? {}) as Record<string, unknown>)) {
    const c = v as Record<string, unknown> | null;
    if (c && typeof c === "object") stats[handle] = { wakes: num(c.wakes) ? c.wakes : 0, chars: num(c.chars) ? c.chars : 0, posts: num(c.posts) ? c.posts : 0, calls: num(c.calls) ? c.calls : 0 };
  }
  const claims = (Array.isArray(o.claims) ? o.claims : []).flatMap((v): Claim[] => {
    const c = v as Record<string, unknown> | null;
    if (!c || typeof c !== "object" || !str(c.handle) || !Array.isArray(c.paths) || !num(c.until)) return [];
    return [{ handle: c.handle, paths: c.paths.filter(str), ...(str(c.why) ? { why: c.why } : {}), at: num(c.at) ? c.at : 0, until: c.until }];
  });
  const receipts: Record<string, Record<string, Receipt>> = {};
  for (const [seq, of] of Object.entries((o.receipts ?? {}) as Record<string, unknown>)) {
    if (!/^\d+$/.test(seq) || !of || typeof of !== "object") continue;
    const kept = Object.fromEntries(Object.entries(of as Record<string, unknown>).filter(([, r]) => str(r) && RECEIPTS.has(r))) as Record<string, Receipt>;
    if (Object.keys(kept).length) receipts[seq] = kept;
  }
  const c = o.cleared as Record<string, unknown> | null | undefined;
  const sent = (c && Array.isArray(c.sent) ? c.sent : []).flatMap((v) => { const x = v as Record<string, unknown> | null; return x && str(x.cid) && num(x.seq) && num(x.at) ? [{ cid: x.cid, seq: x.seq, at: x.at }] : []; });
  const cleared: Cleared | undefined = c && num(c.at) && num(c.seq) ? { at: c.at, seq: c.seq, ...(sent.length ? { sent } : {}) } : undefined;
  const stage = (Array.isArray(o.stage) ? o.stage : []).flatMap((v): StageItem[] => {
    const s = v as Record<string, unknown> | null;
    if (!s || typeof s !== "object" || !str(s.id) || (s.kind !== "tab" && s.kind !== "terminal" && s.kind !== "file") || !str(s.by) || !num(s.at)) return [];
    return [{ id: s.id, kind: s.kind, by: s.by, at: s.at, title: str(s.title) ? s.title : "", ...(str(s.handle) ? { handle: s.handle } : {}), ...(str(s.terminal) ? { terminal: s.terminal } : {}), ...(str(s.nodeId) ? { nodeId: s.nodeId } : {}),
      ...(s.browser === null || str(s.browser) ? { browser: s.browser as string | null } : {}), ...(str(s.tab) ? { tab: s.tab } : {}), ...(str(s.url) ? { url: s.url } : {}), ...(str(s.path) ? { path: s.path } : {}) }];
  });
  return {
    ...(stage.length ? { stage } : {}),
    id: o.id, name: o.name, topic: str(o.topic) ? o.topic : "", createdAt: num(o.createdAt) ? o.createdAt : 0, createdBy: str(o.createdBy) ? o.createdBy : YOU,
    paused: o.paused === true, ...(typeof o.quiet === "boolean" ? { quiet: o.quiet } : {}), ...(o.desk === true ? { desk: true as const } : {}), ...(o.byDesk === true ? { byDesk: true as const } : {}), ...(num(o.pinnedAt) ? { pinnedAt: o.pinnedAt } : {}), ...(num(o.endsAt) && o.desk !== true ? { endsAt: o.endsAt, ...(o.endsTold === true ? { endsTold: true as const } : {}) } : {}), seats, lastSeq: num(o.lastSeq) ? o.lastSeq : 0, ...(num(o.contentRev) ? { contentRev: o.contentRev } : {}), ...(num(o.deleteRev) ? { deleteRev: o.deleteRev } : {}), readSeq: num(o.readSeq) ? o.readSeq : 0,
    roundsLimit: num(o.roundsLimit) ? o.roundsLimit : ROUNDS_LIMIT, roundsFrom: num(o.roundsFrom) ? o.roundsFrom : 0, receipts,
    notes: n && str(n.text) && num(n.at) ? { text: n.text, at: n.at, by: str(n.by) ? n.by : YOU } : null,
    tasks, lastTask: Math.max(num(o.lastTask) ? o.lastTask : 0, ...tasks.map((t) => t.n)), claims, stats, taskStats: statsFrom(o.taskStats), readsFrom: num(o.readsFrom) ? o.readsFrom : (num(o.lastSeq) ? o.lastSeq : 0), reads: Object.fromEntries(Object.entries((o.reads ?? {}) as Record<string, unknown>).filter(([seq, v]) => /^\d+$/.test(seq) && Array.isArray(v)).map(([seq, v]) => [seq, (v as unknown[]).filter(str)])), renames: Object.fromEntries(Object.entries((o.renames ?? {}) as Record<string, unknown>).filter((e): e is [string, string] => str(e[1]))),
    topics: topicsFrom(o.topics), ...(cleared ? { cleared } : {}),
  };
}

function withoutClosed(t: TopicState): TopicState { const { closed: _closed, ...rest } = t; return rest; }

function withoutUnfollowed(t: TopicState, who: string | null): TopicState {
  if (who === null || !t.unfollowed) return t;
  const { unfollowed, ...rest } = t;
  const left = unfollowed.filter((h) => h !== who);
  return left.length ? { ...rest, unfollowed: left } : rest;
}

/** A topic's title: its first message in a line. */
function titleOf(root: Message | undefined, n: number): string {
  if (!root) return `#${n}`;
  if (root.deleted) return "（已删除）";
  return oneLine(root.text, 80) || (root.files?.length ? "[文件]" : `#${n}`);
}

/** A message in one line, at most `n` characters. */
function oneLine(text: string, n: number): string {
  const one = text.replace(/\s+/g, " ").trim();
  return one.length > n ? `${one.slice(0, n - 1)}…` : one;
}

/** One of a topic's last replies as the screens show it: its words in a line or two. */
function topicReply(m: Message): TopicReply {
  return { seq: m.seq, from: m.from, text: m.deleted ? "" : oneLine(m.text, 160), at: m.at, files: m.files?.length ?? 0, ...(m.deleted ? { deleted: true as const } : {}) };
}

function topicsFrom(v: unknown): Record<string, TopicState> {
  if (!v || typeof v !== "object") return {};
  const out: Record<string, TopicState> = {};
  for (const [k, raw] of Object.entries(v as Record<string, unknown>)) {
    if (!/^\d+$/.test(k) || !raw || typeof raw !== "object") continue;
    const t = raw as Record<string, unknown>, c = t.closed as Record<string, unknown> | undefined;
    const state: TopicState = {
      ...(c && typeof c === "object" && num(c.at) && str(c.by) && typeof c.text === "string" ? { closed: { at: c.at, by: c.by, text: c.text } } : {}),
      ...(Array.isArray(t.followers) && t.followers.some(str) ? { followers: t.followers.filter(str) } : {}),
      ...(Array.isArray(t.unfollowed) && t.unfollowed.some(str) ? { unfollowed: t.unfollowed.filter(str) } : {}),
      ...(num(t.seen) ? { seen: t.seen } : {}),
    };
    if (Object.keys(state).length) out[k] = state;
  }
  return out;
}

export function messageFrom(v: unknown): Message | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  // A message of files alone has no words: it is kept all the same.
  if (!num(o.seq) || !str(o.from) || typeof o.text !== "string" || !num(o.at)) return null;
  return { seq: o.seq, from: o.from, to: Array.isArray(o.to) ? o.to.filter(str) : [], ...(num(o.replyTo) ? { replyTo: o.replyTo } : {}), ...(num(o.thread) ? { thread: o.thread } : {}), text: o.text, at: o.at, ...(Array.isArray(o.files) && o.files.some(str) ? { files: o.files.filter(str) } : {}), ...(o.expects === "none" || o.expects === "answer" ? { expects: o.expects } : {}), ...(num(o.task) ? { task: o.task } : {}), ...(o.deleted && typeof o.deleted === "object" && num((o.deleted as Record<string, unknown>).at) ? { deleted: { at: (o.deleted as { at: number }).at, by: str((o.deleted as Record<string, unknown>).by) ? (o.deleted as { by: string }).by : YOU } } : {}), ...(o.rewound && typeof o.rewound === "object" && num((o.rewound as Record<string, unknown>).at) ? { rewound: { at: (o.rewound as { at: number }).at } } : {}), ...(o.aside === true ? { aside: true as const } : {}), ...(num(o.topic) ? { topic: o.topic, ...(o.alsoRoom === true ? { alsoRoom: true as const } : {}) } : {}), ...(o.relayed === true ? { relayed: true as const } : {}), ...(str(o.cid) ? { cid: o.cid } : {}) };
}

/** `GET /live`: what the Mac's menu bar Live Activity shows (docs/design/implemented/mac-live.html) — the terminals at
 *  work or waiting for you, the waiting ones first, then the newest, each with what it waits for in a form the card
 *  can answer (allow / deny), and the turns that ended in the last minute. The phone's Live Activity follows the same
 *  rules (AgentSwitchKit LiveSummary): titles, steps and conclusions read the same on both. Built from the terminal
 *  host on each call; nothing is kept. The Mac app asks every second while the service is up. A paired device may read
 *  it too (the remote list has it since the mesh: another node's screens count what waits here); this node's own
 *  screens get, beside it, what waits on the nodes it uses (`withNodes`).
 *
 *  The rows and results were the old Dispatch's tasks' too until it was removed (2026-11-25): the shape is as it was
 *  (`kind: "task"`, `approval`, an answerable `question`, `taskId`), since the apps decode it and a node of an older
 *  version still sends them; this node makes terminal rows only. */

import type { Hono } from "hono";
import { homedir } from "node:os";
import { permissionTarget, type TerminalHost, type TerminalInfo } from "../terminals/host.js";
import { speakable } from "../util/speakable.js";
import type { ApiDeps } from "./shared.js";
import { remoteCaller } from "../core/caller.js";
import type { Message, RoomStore, Seat } from "../rooms/store.js";
import { avatarFrom } from "../rooms/store.js";
import type { Face } from "../rooms/face.js";
import type { Avatar } from "../rooms/avatars.js";
import { plain } from "../util/plainText.js";

export { plain };

/** A thing to answer on the card. A terminal's permission request: allow or deny. A terminal's question
 *  (AskUserQuestion, terminal-v0 §3 "选择题"): never answerable here, so the card opens the terminal, whose question
 *  card answers it. (`approval` and an answerable question were a task's.) */
export type LiveAsk =
  | { readonly kind: "permission" | "approval"; readonly id: string; readonly tool: string; readonly target: string; readonly where: string }
  | { readonly kind: "question"; readonly id: string; readonly questionId: string; readonly text: string; readonly options: readonly string[]; readonly answerable: boolean };

/** Another node a row or a result is of (docs/mesh-v0.md §5.2 跨节点的提醒); absent: this node's own. */
export type LiveNode = { readonly id: string; readonly name: string };

export type LiveRow = {
  readonly node?: LiveNode;
  readonly id: string;
  readonly kind: "task" | "terminal";
  /** A terminal's name. */
  readonly title: string;
  /** What it waits for, else what it is doing in plain words, else its state. */
  readonly step: string;
  /** The same in one word, for the menu bar's capsule (2026-10-03, user: 电脑上这个实时活动的设计还是老的计时器设计，改成
   *  和手机上一样; the phone's compact island since 2026-10-01): `Run`, `Edit`, `Reply`, `Allow?` — the phone's
   *  LiveSummary.doing and ToolDisplay.word, word for word. */
  readonly doing: string;
  /** A terminal's agent, as people say it. */
  readonly model: string | null;
  /** A terminal's agent id (its pixel mark). */
  readonly agent: string | null;
  /** For the clock: when this turn began, when the terminal asked. */
  readonly startedAt: number;
  readonly needsYou: boolean;
  readonly ask: LiveAsk | null;
  /** The room the terminal sits in, as a member (user #338: 群聊完全没体现): the room, its name there and its avatar. */
  readonly seat?: LiveSeat;
  /** The room whose message started this turn: its work is the room's (the room's line says 工作中), not listed by
   *  itself on the island unless it waits for the user (user #2235). Absent: the user's own word, or not known. */
  readonly forRoom?: string;
};

/** A terminal as a member of a room. */
export type LiveSeat = { readonly room: string; readonly roomName: string; readonly handle: string; readonly face: Face | null; readonly avatar: Avatar | null };

/** A room with something going on (user #338): what came last and from whom, how much the user has not read, how many
 *  of its members are at work, how many questions wait for the user's answer, and the faces of its members. */
/** A room's message as the island shows it. */
export type RoomLine = { readonly seq: number; readonly from: string; readonly text: string; readonly at: number; readonly toYou: boolean; readonly face: Face | null; readonly avatar: Avatar | null };

export type LiveRoom = {
  readonly node?: LiveNode;
  readonly id: string;
  readonly name: string;
  readonly unread: number;
  /** One of the unread is addressed to the user. */
  readonly forYou: boolean;
  readonly questions: number;
  readonly working: number;
  /** `toYou`: addressed to the user (an answer to what the user said, or naming the user). */
  readonly last: RoomLine | null;
  /** The latest unread message for the user (named, or in a topic the user follows), when it is not `last` (review
   *  #2253: one for the user, then another, between two looks — what to alert for is this one). */
  readonly mention?: RoomLine;
  /** Up to four members, those at work first. */
  readonly faces: readonly { readonly handle: string; readonly face: Face | null; readonly avatar: Avatar | null; readonly working: boolean }[];
};

/** A result: a terminal's turn that ended. (`taskId` was a task's.) */
export type LiveEnd = {
  readonly node?: LiveNode;
  readonly kind: "task" | "terminal"; readonly id: string; readonly taskId?: string;
  readonly title: string; readonly line: string; readonly ok: boolean; readonly at: number;
  /** A turn a room's message started (one gone wrong: one gone well is not among the ended): shown, not alerted for —
   *  the island alerts for the user's own terminals' answers (user #2235). */
  readonly byRoom?: true;
};

export type LiveSnapshot = {
  /** All of them, ordered; the card shows the first three. */
  readonly rows: readonly LiveRow[];
  /** Terminals at work and not waiting. */
  readonly running: number;
  /** Terminals waiting for you. */
  readonly waiting: number;
  /** Terminal turns that ended in the last ENDED_MS, the latest first. */
  readonly ended: readonly LiveEnd[];
  /** Terminals not exited, idle or not: the Mac stays awake while one is open (app-v0 §4). */
  readonly open: number;
  readonly now: number;
  /** Rooms with something going on, the ones waiting on the user first; absent where there are no rooms. */
  readonly rooms?: readonly LiveRoom[];
};

export function mountLive(app: Hono, deps: ApiDeps): void {
  app.get("/live", (c) => {
    const remoteBusy = (_roomId: string, s: Seat): boolean => {
      if (!s.remote || !deps.roomFederation) return false;
      const live = deps.roomFederation.host.remoteLive(s as Seat & { readonly remote: NonNullable<Seat["remote"]> });
      return live.state === "busy" && !live.elsewhere;
    };
    const own = liveSnapshot(deps.terminals?.host, Date.now(), deps.rooms, (t) => deps.roomDelivery?.turnByRoom(t) ?? false,
      (t, room) => deps.roomDelivery?.workingFor(t, room) ?? true, (t) => deps.roomDelivery?.turnRoomOf(t) ?? null, remoteBusy);
    // For this node's own screens: what waits on the nodes it uses, and what ended there, beside its own (user,
    // 2026-10-11: 我用其他mac的时候没有实时通知). A paired device gets this node's own alone: no node passes another's on.
    const snapshot = remoteCaller(c.env) ? own : withNodes(own, deps.liveElsewhere?.() ?? []);
    // For the Mac's own app: the page a terminal last had opened in its own browser for a person to act on, so the
    // app can bring that window forward (docs/profiles-v0.md §5.3). Not a phone's to know.
    const shown = remoteCaller(c.env) ? null : deps.profileBrowsers?.shown ?? null;
    return c.json(shown ? { ...snapshot, shown } : snapshot);
  });
}

/** From one node: this many rows that wait, this many results. */
const NODE_ROWS = 20;
const NODE_ENDS = 10;

const text = (v: unknown, max: number): string => (typeof v === "string" ? (v.length > max ? v.slice(0, max) : v) : "");

/** `own` with what the nodes this one uses said of themselves (`others`: each node's answer to its own `GET /live`):
 *  their rows that wait for the user and their results, each marked with its node, the waiting count with them. What
 *  merely runs there is not listed (the card is for what needs you and what came of it). Their clocks are their own:
 *  each time is moved by how far that node's clock stands from this one's (`ahead`, measured when the answer was
 *  heard and held steady — not by this read's `now`: one answer is read many times, and a result whose time moved
 *  with each read was a new result to the Mac every second; user, 2026-10-12: 远程的mac任务完成之后会在我这里无限提示).
 *  Without `ahead` (a caller that kept none) the answer is taken as just heard. Another machine's JSON: read field by field,
 *  nothing taken on trust, a row a node passed on from a third never taken. */
export function withNodes(own: LiveSnapshot, others: readonly { readonly id: string; readonly name: string; readonly body: Record<string, unknown>; readonly ahead?: number }[]): LiveSnapshot {
  if (!others.length) return own;
  const rows: LiveRow[] = [];
  const ends: LiveEnd[] = [];
  for (const other of others) {
    const node: LiveNode = { id: other.id, name: other.name };
    const shift = other.ahead ?? (typeof other.body.now === "number" && Number.isFinite(other.body.now) ? own.now - other.body.now : 0);
    const time = (v: unknown): number => (typeof v === "number" && Number.isFinite(v) ? v + shift : own.now);
    const kind = (v: unknown): "task" | "terminal" => (v === "terminal" ? "terminal" : "task");
    for (const raw of (Array.isArray(other.body.rows) ? other.body.rows : []) as Record<string, unknown>[]) {
      if (!raw || typeof raw !== "object" || raw.node !== undefined || raw.needsYou !== true || typeof raw.id !== "string" || !raw.id) continue;
      if (rows.filter((r) => r.node?.id === node.id).length >= NODE_ROWS) break;
      const seat = seatFrom(raw.seat);
      const forRoom = typeof raw.forRoom === "string" && raw.forRoom ? text(raw.forRoom, 40) : undefined;
      rows.push({ node, id: raw.id, kind: kind(raw.kind), title: text(raw.title, TITLE_CHARS * 4), step: text(raw.step, STEP_CHARS * 4), doing: text(raw.doing, 24),
        model: typeof raw.model === "string" ? text(raw.model, 80) : null, agent: typeof raw.agent === "string" ? text(raw.agent, 40) : null,
        startedAt: time(raw.startedAt), needsYou: true, ask: askFrom(raw.ask), ...(seat ? { seat } : {}), ...(forRoom ? { forRoom } : {}) });
    }
    for (const raw of (Array.isArray(other.body.ended) ? other.body.ended : []) as Record<string, unknown>[]) {
      if (!raw || typeof raw !== "object" || raw.node !== undefined || typeof raw.ok !== "boolean") continue;
      const id = typeof raw.id === "string" && raw.id ? raw.id : typeof raw.taskId === "string" ? raw.taskId : "";
      if (!id) continue;
      if (ends.filter((e) => e.node?.id === node.id).length >= NODE_ENDS) break;
      // A room's turn gone wrong there is shown without an alert here too (review #2252): kept when it says so exactly.
      ends.push({ node, kind: kind(raw.kind), id, title: text(raw.title, TITLE_CHARS * 4), line: text(raw.line, ENDED_CHARS * 4), ok: raw.ok, at: time(raw.at), ...(raw.byRoom === true ? { byRoom: true as const } : {}) });
    }
  }
  const theirRooms: LiveRoom[] = [];
  for (const other of others) {
    const node: LiveNode = { id: other.id, name: other.name };
    for (const raw of (Array.isArray(other.body.rooms) ? other.body.rooms : []) as Record<string, unknown>[]) {
      const room = roomFrom(raw, node);
      if (room && theirRooms.filter((r) => r.node?.id === node.id).length < LIVE_ROOMS) theirRooms.push(room);
    }
  }
  const withRooms = (s: LiveSnapshot): LiveSnapshot => (theirRooms.length ? { ...s, rooms: [...(s.rooms ?? []), ...theirRooms].sort((a, b) => b.questions - a.questions || Number(b.forYou) - Number(a.forYou) || (b.last?.at ?? 0) - (a.last?.at ?? 0)).slice(0, LIVE_ROOMS) } : s);
  if (!rows.length && !ends.length) return withRooms(own);
  const all = [...own.rows, ...rows].sort((a, b) => Number(b.needsYou) - Number(a.needsYou) || b.startedAt - a.startedAt);
  return withRooms({ ...own, rows: all, waiting: own.waiting + rows.length, ended: [...own.ended, ...ends].sort((a, b) => b.at - a.at).slice(0, 10) });
}

/** A seat as another node sent it on a waiting `LiveRow`, read field by field (#6229). */
function seatFrom(v: unknown): LiveSeat | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  if (typeof o.room !== "string" || !o.room || typeof o.handle !== "string" || !o.handle) return null;
  const n = (x: unknown): number => (typeof x === "number" && Number.isFinite(x) && x >= 0 ? Math.floor(x) : 0);
  const f = o.face as { rows?: unknown; color?: unknown } | null | undefined;
  const face: Face | null = f && Array.isArray(f.rows) && f.rows.length === 5 && f.rows.every((r) => typeof r === "string" && /^[#.]{5}$/.test(r)) && typeof f.color === "number"
    ? { rows: f.rows as string[], color: n(f.color) % 10 } : null;
  return { room: text(o.room, 40), roomName: text(o.roomName, TITLE_CHARS * 4), handle: text(o.handle, 60), face, avatar: avatarFrom(o.avatar) };
}

/** A room as another node sent it, read field by field; null when it is not one, or was passed on from a third. */
function roomFrom(raw: Record<string, unknown>, node: LiveNode): LiveRoom | null {
  if (!raw || typeof raw !== "object" || raw.node !== undefined || typeof raw.id !== "string" || !raw.id) return null;
  const n = (v: unknown): number => (typeof v === "number" && Number.isFinite(v) && v >= 0 ? Math.floor(v) : 0);
  const face = (v: unknown): Face | null => {
    const f = v as { rows?: unknown; color?: unknown } | null;
    return f && Array.isArray(f.rows) && f.rows.length === 5 && f.rows.every((r) => typeof r === "string" && /^[#.]{5}$/.test(r)) && typeof f.color === "number" ? { rows: f.rows as string[], color: n(f.color) % 10 } : null;
  };
  const line = (v: unknown): RoomLine | null => {
    const l = v as Record<string, unknown> | null | undefined;
    return l && typeof l === "object" ? { seq: n(l.seq), from: text(l.from, 60), text: text(l.text, ROOM_LINE_CHARS * 4), at: n(l.at), toYou: l.toYou === true, face: face(l.face), avatar: avatarFrom(l.avatar) } : null;
  };
  const last = line(raw.last), mention = line(raw.mention);
  const faces = (Array.isArray(raw.faces) ? raw.faces : []).slice(0, 4).flatMap((v) => {
    const o = v as Record<string, unknown> | null;
    return o && typeof o === "object" && typeof o.handle === "string" ? [{ handle: text(o.handle, 60), face: face(o.face), avatar: avatarFrom(o.avatar), working: o.working === true }] : [];
  });
  return { node, id: text(raw.id, 40), name: text(raw.name, TITLE_CHARS * 4), unread: n(raw.unread), forYou: raw.forYou === true, questions: n(raw.questions), working: n(raw.working), last, faces,
    ...(mention?.toYou && mention.seq !== last?.seq ? { mention } : {}) };
}

/** A request as another node sent it, in the card's form; null for anything else. */
function askFrom(v: unknown): LiveAsk | null {
  if (!v || typeof v !== "object") return null;
  const a = v as Record<string, unknown>;
  if (typeof a.id !== "string" || !a.id) return null;
  if (a.kind === "permission" || a.kind === "approval") return { kind: a.kind, id: a.id, tool: text(a.tool, 80), target: text(a.target, TARGET_CHARS * 4), where: text(a.where, 400) };
  if (a.kind !== "question") return null;
  const options = (Array.isArray(a.options) ? a.options : []).filter((o): o is string => typeof o === "string").slice(0, 8).map((o) => text(o, 200));
  return { kind: "question", id: a.id, questionId: text(a.questionId, 80), text: text(a.text, 600), options, answerable: a.answerable === true };
}

export const ENDED_MS = 60_000;
const TITLE_CHARS = 28;
const STEP_CHARS = 60;
const TARGET_CHARS = 120;
const ENDED_CHARS = 90;
const ROOM_LINE_CHARS = 80;
const TOKEN = /enc:(?:v1|ref):[A-Za-z0-9_=-]{8,}/g;
const HARNESS: Readonly<Record<string, string>> = { "claude-code": "Claude Code", codex: "Codex", opencode: "OpenCode", pi: "pi", grok: "Grok", agy: "Antigravity", echo: "Echo" };

/** A turn a room's message started is told by the room's reply, not as a result of its own (user #340, #2070); a
 *  failure is told all the same. By what the turn's end kept (`TurnEnd.byRoom`, review #2074); `byRoom` — the
 *  terminal's last turn now — only for a host that keeps none. */
export function liveSnapshot(terminals: TerminalHost | undefined, now: number, rooms?: RoomStore, byRoom: (terminal: string) => boolean = () => false,
  workingFor: (terminal: string, room: string) => boolean = () => true, roomOf: (terminal: string) => string | null = () => null,
  remoteBusy: (roomId: string, seat: Seat) => boolean = () => false): LiveSnapshot {
  // A terminal at work is a row; an idle or ended one is not. Each says the room its turn is for (`forRoom`).
  const all = terminals?.list() ?? [];
  const rows = all.filter((t) => waitsForYou(t) || t.status === "working").map(terminalRow).map((r) => {
    const room = roomOf(r.id);
    const withSeat = seated(r, rooms, room, byRoom(r.id));
    return room ? { ...withSeat, forRoom: room } : withSeat;
  }).sort((a, b) => Number(b.needsYou) - Number(a.needsYou) || b.startedAt - a.startedAt);
  const waiting = rows.filter((r) => r.needsYou).length;
  const ends = terminalEnds(terminals, now, byRoom).sort((a, b) => b.at - a.at).slice(0, 10);
  const open = all.filter((t) => t.status !== "exited").length;
  return { rows, running: rows.length - waiting, waiting, ended: ends, open, now, ...(rooms ? { rooms: liveRooms(rooms, terminals, workingFor, remoteBusy) } : {}) };
}

/** The most rooms the island lists. */
export const LIVE_ROOMS = 6;

/** A row with the room its terminal sits in, when it sits in one: prefers the room whose turn it is (`turnRoom`),
 *  and avoids misattributing a federated remote-room turn (`byRoom && !turnRoom`) to an unrelated local room (#6229). */
function seated(row: LiveRow, rooms: RoomStore | undefined, turnRoom: string | null, byRoom = false): LiveRow {
  if (!rooms) return row;
  const sits = rooms.roomsOf(row.id);
  if (!sits.length) return row;
  if (byRoom && !turnRoom) return row;
  const at = (turnRoom ? sits.find((x) => x.room.id === turnRoom) : undefined) ?? sits[0];
  if (!at) return row;
  return { ...row, seat: { room: at.room.id, roomName: clip(at.room.name, TITLE_CHARS), handle: at.seat.handle, face: at.seat.face, avatar: rooms.avatarOf(at.seat) } };
}

/** The rooms with something going on: a question for the user, a message for the user, members at work, or unread. */
/** `workingFor`: a member at work is the room's whose message started its turn (user #636). */
export function liveRooms(rooms: RoomStore, terminals: TerminalHost | undefined, workingFor: (terminal: string, room: string) => boolean = () => true,
  remoteBusy: (roomId: string, seat: Seat) => boolean = () => false): LiveRoom[] {
  const out: LiveRoom[] = [];
  for (const room of rooms.list()) {
    const here = room.seats.filter((s) => s.left === undefined);
    const busy = (s: Seat): boolean => s.kind === "session" && (
      (!!s.terminal && terminals?.get(s.terminal)?.status === "working" && workingFor(s.terminal, room.id))
      || (!!s.remote && remoteBusy(room.id, s))
    );
    const working = here.filter(busy).length;
    const unread = rooms.unread(room.id);
    const questions = rooms.questionsForYou(room.id).length;
    if (!unread.count && !working && !questions) continue;
    const m = rooms.last(room.id);
    const mention = unread.forYou ? rooms.lastForYou(room.id) : null;
    const said = (x: Message): RoomLine => {
      const from = room.seats.find((s) => s.handle === x.from);
      return { seq: x.seq, from: x.from, text: x.deleted ? "（已删除）" : clip(readable(plain(x.text)), ROOM_LINE_CHARS) || (x.files?.length ? "[文件]" : ""), at: x.at, toYou: rooms.forYou(room.id, x), face: from?.face ?? null, avatar: from ? rooms.avatarOf(from) : null };
    };
    const faces = [...here.filter((s) => s.kind === "session" && busy(s)), ...here.filter((s) => s.kind === "session" && !busy(s))].slice(0, 4)
      .map((s) => ({ handle: s.handle, face: s.face, avatar: rooms.avatarOf(s), working: busy(s) }));
    out.push({
      id: room.id, name: clip(room.name, TITLE_CHARS), unread: unread.count, forYou: unread.forYou, questions, working, faces,
      last: m ? said(m) : null,
      ...(mention && mention.seq !== m?.seq ? { mention: said(mention) } : {}),
    });
  }
  return out.sort((a, b) => b.questions - a.questions || Number(b.forYou) - Number(a.forYou) || (b.last?.at ?? 0) - (a.last?.at ?? 0)).slice(0, LIVE_ROOMS);
}

/** What a terminal's sub-agent is doing, as the Live Activity says a step (`运行 git diff`); its kind before its first
 *  tool call. */
export function subagentDoing(activity: { readonly tool: string; readonly target: string } | null, cwd: string): string {
  if (!activity) return "";
  // A file in the terminal's folder by its path from there: the row is short.
  const target = activity.target.startsWith(`${cwd}/`) ? activity.target.slice(cwd.length + 1) : activity.target;
  return clip(readable(toolPhrase(activity.tool, tilde(target))), STEP_CHARS);
}

export function waitsForYou(t: TerminalInfo): boolean {
  // A list it put up on its own screen (trust this folder, a choice of its own) waits for the user as a permission does,
  // once it is not at work — as the terminal host and a room's 等你处理 say it; the Mac pushes it as such (push v2). One
  // the person at its screen opened (`/model`) waits on nobody else (user #2547: 我正在切换模型，这时候告诉我这个终端需要
  // 我接手来选择模型，就非常的不合理).
  return t.status !== "exited" && (t.status === "waiting" || t.permissions.length > 0 || (!!t.choices && !t.choices.own && t.status !== "working"));
}

function terminalRow(t: TerminalInfo): LiveRow {
  const agent = HARNESS[t.harness] ?? t.harness;
  if (!waitsForYou(t)) {
    // At work: the tool it reported last, said as people say it; the clock from when this turn began.
    const doing = t.activity ? clip(readable(toolPhrase(t.activity.tool, t.activity.target)), STEP_CHARS) : "进行中";
    return { id: t.id, kind: "terminal", title: clip(t.name || agent, TITLE_CHARS), step: doing, doing: t.activity ? toolWord(t.activity.tool) : "Think",
      model: agent, agent: t.harness, startedAt: t.statusSince || t.lastOutputAt, needsYou: false, ask: null };
  }
  const ask = t.permissions[0];
  const target = ask ? clip(readable(permissionTarget(ask.tool, ask.input)), TARGET_CHARS) : "";
  const asked = ask?.questions?.[0];
  return {
    id: t.id, kind: "terminal", title: clip(t.name || agent, TITLE_CHARS),
    step: ask ? clip(readable(ask.summary), STEP_CHARS) : t.choices?.title ? clip(readable(t.choices.title), STEP_CHARS) : "等你处理", doing: ask?.tool === "AskUserQuestion" ? "Answer" : "Allow?", model: agent, agent: t.harness,
    startedAt: ask && ask.at > 0 ? ask.at : t.statusSince || t.lastOutputAt, needsYou: true,
    ask: !ask ? null
      : asked ? { kind: "question", id: ask.id, questionId: "", text: clip(readable(asked.question), STEP_CHARS * 2), options: asked.options.map((o) => o.label), answerable: false }
      : { kind: "permission", id: ask.id, tool: ask.tool, target, where: tilde(t.cwd) },
  };
}

// ---- a tool call said as people say it (the phone's ToolDisplay) ----

const VERBS: Readonly<Record<string, string>> = {
  Bash: "运行", bash: "运行", shell: "运行", commandExecution: "运行",
  Read: "读取", read: "读取", Write: "写入", write: "写入",
  Edit: "修改", MultiEdit: "修改", edit: "修改", fileChange: "修改", apply_patch: "修改", patch: "修改",
  NotebookEdit: "修改笔记本", Grep: "搜索", grep: "搜索", Glob: "查找文件", glob: "查找文件", list: "列出目录",
  WebFetch: "打开网页", webfetch: "打开网页", WebSearch: "网页搜索", webSearch: "网页搜索", websearch: "网页搜索",
  Task: "子任务", Agent: "子任务", task: "子任务", subagent: "子任务",
  TodoWrite: "更新计划", todowrite: "更新计划", update_plan: "更新计划", Skill: "使用技能", skill: "使用技能",
  // Not a tool: what a terminal is doing while its agent compacts its context (terminals/host.ts, COMPACT_TOOL).
  Compact: "压缩上下文", compact: "压缩上下文",
};
const BROWSER: Readonly<Record<string, string>> = {
  navigate: "打开", navigate_back: "后退", click: "点击", type: "输入", fill_form: "填写表单", press_key: "按键",
  select_option: "选择", hover: "悬停", snapshot: "读取页面", take_screenshot: "截图", wait_for: "等待",
  evaluate: "执行脚本", tabs: "标签页", close: "关闭", file_upload: "上传文件", drop: "拖入", handle_dialog: "处理弹窗",
};
const SECRET: Readonly<Record<string, string>> = { secret_fill: "填入密文", secret_type: "填入密文", secret_repair: "修复密文", credential_repair: "修复密文" };

const WORDS: Readonly<Record<string, string>> = {
  bash: "Run", shell: "Run", commandexecution: "Run", exec_command: "Run", local_shell: "Run",
  read: "Read", view: "Read", notebookread: "Read",
  write: "Edit", edit: "Edit", multiedit: "Edit", filechange: "Edit", apply_patch: "Edit", patch: "Edit", notebookedit: "Edit",
  grep: "Search", glob: "Search", list: "Search", ls: "Search",
  webfetch: "Web", websearch: "Web", web_search: "Web",
  task: "Agents", agent: "Agents", subagent: "Agents",
  todowrite: "Plan", update_plan: "Plan", skill: "Skill", askuserquestion: "Answer", compact: "Compact",
};

/** The tool in one short word (the phone's ToolDisplay.word): title case as ui-v0 §7.2.7. */
export function toolWord(tool: string): string {
  const word = WORDS[tool] ?? WORDS[tool.toLowerCase()];
  if (word) return word;
  const [server, name] = splitTool(tool);
  if (server === "playwright" || name.startsWith("browser_")) return "Web";
  if (server?.includes("secret")) return "Sealed";
  return "Tool";
}

/** A tool and what it works on, as people say it: `运行 npm test`, `修改 /w/a.ts`, `浏览器 · 点击 发布`. */
export function toolPhrase(tool: string, target: string): string {
  const label = toolLabel(tool);
  const what = tool === "Bash" || /^(zsh|bash|sh) /.test(target) ? unwrapShell(target) : target;
  return what ? `${label} ${firstLine(what)}` : label;
}

function toolLabel(tool: string): string {
  const verb = VERBS[tool] ?? VERBS[tool.toLowerCase()];
  if (verb) return verb;
  const [server, name] = splitTool(tool);
  if (!server) return tool;
  if (server === "playwright" || name.startsWith("browser_")) {
    const action = name.startsWith("browser_") ? name.slice(8) : name;
    return `浏览器 · ${BROWSER[action] ?? action}`;
  }
  if (server.includes("secret")) return SECRET[name] ?? `密文 · ${name}`;
  return `${server} · ${name}`;
}

/** `mcp__server__name`, `server.name`, `server_name` (a known server only: `apply_patch` is not one). */
function splitTool(tool: string): [string | null, string] {
  if (tool.startsWith("mcp__")) {
    const parts = tool.slice(5).split("__");
    if (parts.length >= 2) return [parts[0]!, parts.slice(1).join("__")];
  }
  const dot = tool.indexOf(".");
  if (dot >= 0) return [tool.slice(0, dot), tool.slice(dot + 1)];
  for (const server of ["playwright", "secret-gate", "secret_gate"]) if (tool.startsWith(`${server}_`)) return [server, tool.slice(server.length + 1)];
  if (tool.startsWith("browser_")) return ["playwright", tool];
  return [null, tool];
}

/** Codex's `zsh -lc '…'` wrapper off a command. */
export function unwrapShell(command: string): string {
  const m = /^(?:\/bin\/|\/usr\/bin\/)?(?:zsh|bash|sh) -l?c (['"])([\s\S]*)\1$/.exec(command);
  return m?.[2] ? m[2] : command;
}

/** Terminals whose turn ended in the last ENDED_MS: the agent's last answer, or what went wrong. */
function terminalEnds(terminals: TerminalHost | undefined, now: number, byRoom: (terminal: string) => boolean): LiveEnd[] {
  const out: LiveEnd[] = [];
  for (const t of terminals?.list() ?? []) {
    const turn = terminals?.lastTurn(t.id);
    if (!turn || turn.at < now - ENDED_MS || turn.retrying) continue;
    const roomTurn = turn.byRoom ?? byRoom(t.id);
    if (turn.ok && roomTurn) continue;
    const said = turn.line ? (turn.ok ? speakable(readable(turn.line)) : readable(turn.line)) : "";
    const title = clip(t.name || (HARNESS[t.harness] ?? t.harness), TITLE_CHARS);
    out.push({ kind: "terminal", id: t.id, title, line: clip(said || (turn.ok ? "这一轮已完成" : "这一轮出错结束"), ENDED_CHARS), ok: turn.ok, at: turn.at, ...(roomTurn ? { byRoom: true as const } : {}) });
  }
  return out;
}

// ---- text ----

/** Text as a person reads it: each ciphertext a lock. */
function readable(text: string): string {
  return text.replace(TOKEN, "🔒");
}

function clip(text: string, n: number): string {
  const one = text.replace(/\s+/g, " ").trim();
  return one.length > n ? `${one.slice(0, n - 1)}…` : one;
}

function firstLine(text: string): string {
  const line = text.split("\n").find((l) => l.trim()) ?? text;
  return line.length > 160 ? `${line.slice(0, 159)}…` : line;
}

function tilde(path: string): string {
  const home = homedir();
  return path === home ? "~" : path.startsWith(`${home}/`) ? `~${path.slice(home.length)}` : path;
}

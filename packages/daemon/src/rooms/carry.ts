/** A room carried to another node (user #328: 导出channel，在另一个节点可以导入; #330: 都做，搬过去之后原节点不用管).
 *
 *  Exported, a room is one zip archive (`<name>.agentswitch-room.zip`):
 *  - `room.json` — what the room is (`Carried`): its name, topic, members, tasks, pinned notes, counts and every
 *    message;
 *  - `files/<path>` — its shared folder as it is (names starting with a dot and links left out), the members' own
 *    handover notes with it;
 *  - `attached/<n>/<name>` — a file a message came with from outside the shared folder, as it is now.
 *
 *  What only means something on the node it came from stays there: which terminal and which agent conversation a seat
 *  is (the conversation is the agent's own record, on that node), what is still on its way and who has read what,
 *  who is changing which files, where a rewind's record is, the room's own passwords and replaced words. The room
 *  it came from is left as it is.
 *
 *  Imported, it is a new room: a new id, its name with a number when one is called so already, every message under
 *  its own number (replies and task tags as they were), a message's files pointing at where they are now. Its
 *  sessions sit with no terminal — the node they came from said beside them, name, face and avatar as they were —
 *  until the user gives one of them a session of this node (`POST /rooms/:id/seats/:handle/terminal`). */

import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { basename, dirname, join, sep } from "node:path";
import { avatarFrom, messageFrom, MAX_NAME, MAX_ROOMS, newMember, RECORD_DIR, roomFrom, RoomError, type Message, type Room, type RoomStore, type Seat } from "./store.js";
import { YOU } from "./names.js";
import { MAX_ZIP, safeName, unzip, zip, ZipError, type ZipEntry } from "./zip.js";

export const FORMAT = "agentswitch-room";
export const FORMAT_VERSION = 1;
/** The most a room's archive may be: its folder and its attachments together. */
export const MAX_CARRIED = 512 * 1024 * 1024;

/** `room.json`. */
export type Carried = {
  readonly format: typeof FORMAT;
  readonly version: number;
  readonly exportedAt: number;
  /** The node it was exported from, by its name. */
  readonly node: string;
  /** Its shared folder there: a message's file under it is under `files/`. */
  readonly folder: string;
  readonly room: Room;
  readonly messages: readonly Message[];
  /** A message's file from outside the shared folder: its path there → its name in the archive. */
  readonly attached: Readonly<Record<string, string>>;
};

/** What the screens are told an archive is called. */
export function archiveName(room: Room): string {
  const clean = room.name.replace(/[\/\\:*?"<>|\0-\x1f]/g, " ").replace(/\s+/g, " ").trim().slice(0, 80) || "room";
  return `${clean}.agentswitch-room.zip`;
}

/** The room as it goes: only what means something elsewhere. */
function portable(room: Room, avatarOf: (seat: Seat) => ReturnType<RoomStore["avatarOf"]>): Room {
  const seats = room.seats.map((s): Seat => {
    const avatar = s.kind === "session" ? avatarOf(s) : null;
    return {
      member: s.member, handle: s.handle, kind: s.kind, face: s.face, joinedAt: s.joinedAt, addedBy: s.addedBy, canAdd: s.canAdd, byAgent: s.byAgent,
      ...(s.left === undefined ? {} : { left: s.left }), ...(s.was ? { was: s.was } : {}), ...(s.muted ? { muted: s.muted } : {}),
      // Carried again: the node it first sat on (including a remote seat's origin node; #6156) is still the one it came from.
      ...(s.kind === "session" ? { imported: { node: s.imported?.node || s.remote?.nodeName || "", at: s.imported?.at ?? 0, ...(avatar ? { avatar } : {}) } } : {}),
    };
  });
  const { desk: _desk, byDesk: _byDesk, endsAt: _endsAt, endsTold: _endsTold, pinnedAt: _pinnedAt, stage: _stage, ...rest } = room;
  return { ...rest, seats, claims: [], reads: {}, receipts: {} };
}

/** The room `id` as an archive. Refused when its folder and files together are more than `MAX_CARRIED`.
 *  `allowAttached`: optional predicate gating files referenced outside the room's own shared folder (#5237 C-1). */
export function exportRoom(store: RoomStore, id: string, node: string, now: number = Date.now(), allowAttached?: (file: string) => boolean): { readonly name: string; readonly bytes: Buffer } {
  const room = store.get(id);
  const folder = store.folder(id);
  const messages = store.messages(id);
  const entries: ZipEntry[] = [];
  let total = 0;
  const add = (name: string, data: Buffer, modifiedAt: number): void => {
    total += data.length;
    if (total > MAX_CARRIED) throw new RoomError(409, `这个房间的文件太多（超过 ${MAX_CARRIED / 1024 / 1024} MB），导不出来`);
    entries.push({ name, data, modifiedAt });
  };
  // The shared folder as it is: the record the room writes of itself is written anew where it goes, the members'
  // handover notes are theirs and go with it.
  const walk = (dir: string, under: string): void => {
    let names: string[];
    try { names = readdirSync(dir).sort(); } catch { return; }
    for (const name of names) {
      if (name.startsWith(".")) continue;
      const path = under ? `${under}/${name}` : name;
      if (under === RECORD_DIR && !/^handoff-.+\.md$/.test(name)) continue;
      let stat;
      try { stat = lstatSync(join(dir, name)); } catch { continue; }
      if (stat.isDirectory()) walk(join(dir, name), path);
      else if (stat.isFile() && safeName(path)) { try { add(`files/${path}`, readFileSync(join(dir, name)), stat.mtimeMs); } catch { /* gone, or not ours to read */ } }
    }
  };
  walk(folder, "");
  const attached: Record<string, string> = {};
  for (const m of messages) for (const file of m.files ?? []) {
    if (file.startsWith(folder + sep) || file in attached) continue;
    if (allowAttached && !allowAttached(file)) continue;
    let stat;
    try { stat = lstatSync(file); } catch { continue; }
    if (!stat.isFile()) continue;
    const as = `attached/${Object.keys(attached).length + 1}/${basename(file).replace(/[\\\0-\x1f]/g, " ") || "file"}`;
    try { add(as, readFileSync(file), stat.mtimeMs); attached[file] = as; } catch { /* not ours to read */ }
  }
  const carried: Carried = { format: FORMAT, version: FORMAT_VERSION, exportedAt: now, node, folder, room: portable(room, (s) => store.avatarOf(s)), messages, attached };
  entries.unshift({ name: "room.json", data: Buffer.from(JSON.stringify(carried)), modifiedAt: now });
  return { name: archiveName(room), bytes: zip(entries) };
}

/** A name no room here has: `name`, else `name (2)`, `name (3)`… */
function freeName(store: RoomStore, name: string): string {
  const taken = new Set(store.list().map((r) => r.name));
  if (!taken.has(name)) return name;
  for (let n = 2; ; n++) {
    const suffix = ` (${n})`;
    const as = `${[...name].slice(0, MAX_NAME - suffix.length).join("")}${suffix}`;
    if (!taken.has(as)) return as;
  }
}

/** An archive made a room of this node: the room, how many files came with it, and how many of its messages' files
 *  did not (gone before it was exported, or not readable there). */
export function importRoom(store: RoomStore, archive: Uint8Array, now: number = Date.now()): { readonly room: Room; readonly files: number; readonly missing: number } {
  let entries: Map<string, Buffer>;
  try { entries = unzip(archive, MAX_ZIP); } catch (err) { throw new RoomError(400, err instanceof ZipError ? `这不是一个能导入的房间：${err.message}` : "这不是一个能导入的房间"); }
  const head = entries.get("room.json");
  if (!head) throw new RoomError(400, "这不是一个能导入的房间：里面没有 room.json");
  let raw: Record<string, unknown>;
  try { raw = JSON.parse(head.toString("utf8")) as Record<string, unknown>; } catch { throw new RoomError(400, "这不是一个能导入的房间：room.json 读不出来"); }
  if (raw.format !== FORMAT) throw new RoomError(400, "这不是一个能导入的房间");
  if (typeof raw.version !== "number" || raw.version > FORMAT_VERSION) throw new RoomError(400, "这个房间是更新版本的 AgentSwitch 导出的，先更新这台的 AgentSwitch");
  const was = roomFrom(raw.room);
  if (!was) throw new RoomError(400, "这不是一个能导入的房间：房间读不出来");
  const node = typeof raw.node === "string" && raw.node.trim() ? raw.node.trim().slice(0, 100) : "另一个节点";
  const oldFolder = typeof raw.folder === "string" ? raw.folder : "";
  const attached = (raw.attached && typeof raw.attached === "object" ? raw.attached : {}) as Record<string, unknown>;
  const messages = (Array.isArray(raw.messages) ? raw.messages : []).flatMap((m) => { const read = messageFrom(m); return read ? [read] : []; });
  const seqs = new Set<number>();
  const kept = messages.filter((m) => m.seq >= 1 && !seqs.has(m.seq) && (seqs.add(m.seq), true)).sort((a, b) => a.seq - b.seq);

  if (store.list().length >= MAX_ROOMS) throw new RoomError(409, `房间最多 ${MAX_ROOMS} 个，先删掉不用的`);
  // Its folder's paths as that node writes them (a Windows node's have backslashes).
  const oldSep = oldFolder.includes("\\") && !oldFolder.includes("/") ? "\\" : "/";
  const id = store.freshId();
  const folder = store.folderPath(id);
  // The shared folder first: a message's file is pointed at where it is now.
  let files = 0;
  const put = (path: string, data: Buffer): string => {
    const to = join(folder, ...path.split("/"));
    mkdirSync(dirname(to), { recursive: true, mode: 0o700 });
    writeFileSync(to, data, { mode: 0o600 });
    files++;
    return to;
  };
  const where = new Map<string, string>();
  const attachedAs = new Map(Object.entries(attached).flatMap(([path, as]) => (typeof as === "string" ? [[as, path] as const] : [])));
  for (const [name, data] of entries) {
    if (name.startsWith("files/")) {
      const path = name.slice("files/".length);
      if (!safeName(path) || path.split("/").some((p) => p.startsWith("."))) continue;
      if (path.startsWith(`${RECORD_DIR}/`) && !/^_room\/handoff-[^/]+\.md$/.test(path)) continue;
      const to = put(path, data);
      if (oldFolder) where.set(`${oldFolder}${oldSep}${path.split("/").join(oldSep)}`, to);
    } else if (name.startsWith("attached/")) {
      const from = attachedAs.get(name);
      if (!from) continue;
      // Into the shared folder, under its own name (a number before it when that is taken).
      const base = basename(name).replace(/^\.+/, "") || "file";
      let as = `attachments/${base}`;
      for (let n = 2; existsSync(join(folder, ...as.split("/"))); n++) as = `attachments/${n}-${base}`;
      where.set(from, put(as, data));
    }
  }
  let missing = 0;
  const moved = kept.map((m): Message => {
    if (!m.files?.length) return m;
    // Never retain unmapped host paths from an untrusted archive: doing so would let a crafted zip register arbitrary
    // local files as room attachments for later download or re-export (#5237 C-1).
    const mapped = m.files.flatMap((f) => { const next = where.get(f); if (!next) { missing++; return []; } return [next]; });
    const { files: _old, ...rest } = m;
    return mapped.length ? { ...rest, files: mapped } : rest;
  });

  const lastSeq = Math.max(0, ...moved.map((m) => m.seq));
  const handles = new Set(was.seats.map((s) => s.handle));
  const seats = was.seats.map((s): Seat => {
    if (s.kind === "user") {
      const { remote: _uRem, ...uRest } = s;
      return { ...uRest, member: newMember() };
    }
    const { terminal: _t, starter: _s, session: _e, rewound: _r, remote, imported, ...rest } = s;
    // Strip any live federation `remote` binding on import (#6152) so imported archives keep only historical provenance
    // and can never smuggle an active remote lease into the destination node.
    return { ...rest, member: newMember(), canAdd: false, imported: { node: imported?.node || remote?.nodeName || node, at: now, ...(avatarFrom(imported?.avatar) ? { avatar: avatarFrom(imported?.avatar)! } : {}) } };
  });
  if (!seats.some((s) => s.kind === "user")) seats.unshift({ member: newMember(), handle: YOU, kind: "user", face: null, joinedAt: now, addedBy: YOU, canAdd: true, byAgent: false });
  const room: Room = {
    ...was, id, name: freeName(store, was.name), seats, paused: was.paused,
    lastSeq, readSeq: lastSeq, roundsFrom: lastSeq, readsFrom: lastSeq, reads: {}, receipts: {}, claims: [],
    // A task is done by whoever does it here: one taken by a member that has not come along is free again.
    tasks: was.tasks.map((t) => (t.owner && !handles.has(t.owner) ? (({ owner: _o, ...r }) => r)(t) : t)),
  };
  try {
    return { room: store.adopt(room, moved), files, missing };
  } catch (err) {
    // Nothing of it stays: the folder was this room's alone.
    rmSync(folder, { recursive: true, force: true });
    throw err;
  }
}

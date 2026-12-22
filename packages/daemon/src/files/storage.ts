/** Settings › Storage (user #1031: 群里的文件和缓存应该有个清理入口; #1034: 历史上的孤儿缓存也要支持删): how much each
 *  room's shared folder holds, and what else this node keeps that may go — caches it can make again or do without, and
 *  what is left over from things that are no more (orphans). Only these fixed places are measured or emptied: nothing
 *  of the vault, the gate, the agents' profiles and records, the browser's sessions or anyone's own folders.
 *
 *  Each place is found from a trusted root (resolved once) step by step, every step a folder and not a link: a place
 *  that is a link, or under one, is neither measured nor emptied (review #1097). Inside it links are never followed —
 *  a link is counted and removed as itself. Clearing is synchronous from its last look to its last removal, so nothing
 *  else of the service (an update starting, a terminal coming back) runs in between (review #1100). */

import { lstatSync, readdirSync, realpathSync, rmSync } from "node:fs";
import { lstat, readdir } from "node:fs/promises";
import { basename, dirname, join } from "node:path";

export type StorageKey = "release-update" | "kept-pictures" | "attachments" | "uploads" | "room-folders" | "terminal-files";
/** Also the order they are cleared in, whatever order they are asked in: the attachments' pictures are copied before
 *  the copies go (review #1100). */
export const STORAGE_KEYS: readonly StorageKey[] = ["release-update", "attachments", "uploads", "terminal-files", "room-folders", "kept-pictures"];

/** `cache`: made again when wanted, or only a convenience; `orphan`: left by something that is gone. */
export type StorageGroup = "cache" | "orphan";

export type Measured = { readonly bytes: number; readonly items: number };
/** Why some of a clearing stayed, for a client to say in its own language (user #1752): `pictures` — a terminal's
 *  attachments hold pictures no copy could be kept of; `no-copies` — the same where this node keeps no copies;
 *  `unsure` — a terminal not known to be done with; `trash` — not taken by the Trash. */
export type HeldCode = "pictures" | "no-copies" | "unsure" | "trash";
/** What a clearing did; `left`: why some of it stayed (in Chinese; `held` says it by code and count). */
export type Cleared = Measured & { readonly left?: string; readonly held?: readonly { readonly code: HeldCode; readonly count: number }[] };

export type StoragePlace = {
  readonly key: StorageKey;
  readonly group: StorageGroup;
  readonly label: string;
  /** What going costs, in a line. */
  readonly note: string;
  /** What is there now, by the files in it (`items`: the things the list would name: folders, packages, files). */
  measure(): Promise<Measured>;
  /** Removed, synchronously; what went. Throws a StorageRefusal when it may not go now. */
  clear(): Cleared;
};

/** Why a place may not be cleared now: `starting` — the service still taking its terminals up again; `updating` — an
 *  update downloading or waiting to be installed. */
export class StorageRefusal extends Error {
  constructor(message: string, readonly code: "starting" | "updating") { super(message); }
}

/** How many entries one measure walks at most: a folder past it is counted so far. */
const MAX_ENTRIES = 200_000;

/** `steps` under `root` as a folder that is really there: `root` resolved (it is trusted), then each step a folder and
 *  not a link. Null when any is not. */
export function realFolder(root: string, ...steps: string[]): string | null {
  let at: string;
  try { at = realpathSync(root); } catch { return null; }
  for (const step of steps) {
    at = join(at, step);
    try { if (!lstatSync(at).isDirectory()) return null; } catch { return null; }
  }
  return at;
}

/** Bytes and files under `path` (itself when it is a file or a link), links not followed. */
export async function sizeOf(path: string, budget = { left: MAX_ENTRIES }): Promise<{ bytes: number; files: number }> {
  let st;
  try { st = await lstat(path); } catch { return { bytes: 0, files: 0 }; }
  if (!st.isDirectory()) return { bytes: st.size, files: 1 };
  let names: string[];
  try { names = await readdir(path); } catch { return { bytes: 0, files: 0 }; }
  let bytes = 0, files = 0;
  for (const name of names) {
    if (--budget.left < 0) break;
    const got = await sizeOf(join(path, name), budget);
    bytes += got.bytes; files += got.files;
  }
  return { bytes, files };
}

/** `sizeOf`, at once: for what is about to be removed. */
export function sizeOfNow(path: string, budget = { left: MAX_ENTRIES }): number {
  let st;
  try { st = lstatSync(path); } catch { return 0; }
  if (!st.isDirectory()) return st.size;
  let names: string[];
  try { names = readdirSync(path); } catch { return 0; }
  let bytes = 0;
  for (const name of names) {
    if (--budget.left < 0) break;
    bytes += sizeOfNow(join(path, name), budget);
  }
  return bytes;
}

/** The entries directly in `dir` (null: not a real folder, nothing) whose names `wanted` says go, as paths. */
function entries(dir: string | null, wanted: (name: string) => boolean): string[] {
  if (!dir) return [];
  let names: string[];
  try { names = readdirSync(dir); } catch { return []; }
  return names.filter(wanted).map((name) => join(dir, name));
}

async function measureAll(paths: readonly string[]): Promise<Measured> {
  let bytes = 0;
  for (const p of paths) bytes += (await sizeOf(p)).bytes;
  return { bytes, items: paths.length };
}

/** Each removed whole, a link as itself; what went (one that could not be is not counted). `still`: asked of each right
 *  before it goes, after the time measuring took. */
function removeAll(paths: readonly string[], still: (path: string) => boolean = () => true): Measured {
  let bytes = 0, items = 0;
  for (const p of paths) {
    const size = sizeOfNow(p);
    if (!still(p)) continue;
    try { rmSync(p, { recursive: true, force: true }); bytes += size; items += 1; } catch { /* left */ }
  }
  return { bytes, items };
}

/** What is a terminal's, as the terminals tell it (terminals/stateFiles.ts `storageTerminalRules`; handed down by the
 *  API, files being below the terminals): a name that is a terminal's id; whether one the last service left is held
 *  (to be taken up again), free, or cannot be told; whether a terminal's attachment folder may go. */
export type StorageTerminalRules = {
  isId(name: string): boolean;
  hold(id: string): "held" | "free" | "unknown";
  attachmentsMayGo(folder: string): boolean;
  /** Whether an attachments folder is this service's: the folder they are in is every service's of the user. */
  ownsAttachments(folder: string): boolean;
};

export type StorageDeps = {
  readonly home: string;
  readonly terminalRules: StorageTerminalRules;
  /** Whether a release is being downloaded, waits to be installed or is being installed (its files are in use). */
  readonly releaseBusy: () => boolean;
  /** The terminals this service has (any state): what was sent to them and their folders stay. */
  readonly terminalIds: () => ReadonlySet<string>;
  /** Whether the terminals the last service left have all been taken up again (or ended): until then one of them is
   *  in no list yet, and what is theirs may not be told from an orphan's. */
  readonly terminalsSettled: () => boolean;
  /** `$TMPDIR/agentswitch-attach` (api/terminals.ts `attachDir`). */
  readonly attachRoot: string;
  /** Given each attachment folder before it goes (Codex's record names a picture by its place there): false when a
   *  picture there that should have been kept could not be — the folder then stays. */
  readonly keepPicturesIn?: (folder: string) => boolean;
  /** The copies of the pictures records name (sessions/pictures.ts), when kept: their folder as it really is, walked
   *  from the home (null when it is not one of its own), and all of them gone. */
  readonly pictures?: { folder(): string | null; clear(): Measured };
  /** Shared folders no room has any more, and putting them in the Trash (rooms/store.ts `sweep`). */
  readonly orphanRoomFolders?: () => string[];
  readonly sweepRoomFolders?: () => void;
  readonly now?: () => number;
};

/** An upload not sent on within a day was given up on. */
export const STALE_UPLOAD_MS = 24 * 3600_000;
const UPLOAD_ID = /^[0-9a-f-]{12}$/;

export function storagePlaces(d: StorageDeps): StoragePlace[] {
  const now = d.now ?? Date.now;
  // The outcome of the last install is said from here: it stays.
  const releaseFiles = (): string[] => entries(realFolder(d.home, "release-update"), (name) => name !== "result.json");
  const terminalsDir = (): string | null => realFolder(d.home, "terminals");
  /** Whether a terminal the last service left is to be taken up again (stateFiles.ts: its folder has meta.json); one
   *  where that cannot be told is not taken for an orphan (review #1165). */
  const hold = (id: string) => d.terminalRules.hold(id);
  /** A terminal's things under `dir` no terminal here has: those that may go, and how many may not be told. */
  const orphansIn = (dir: string | null, ours: (id: string) => boolean = () => true): { going: string[]; unsure: number } => {
    const live = d.terminalIds();
    let unsure = 0;
    const going = entries(dir, (name) => {
      if (!d.terminalRules.isId(name) || live.has(name) || !ours(name)) return false;
      const h = hold(name);
      if (h === "unknown") unsure += 1;
      return h === "free";
    });
    return { going, unsure };
  };
  const attachments = () => orphansIn(realFolder(dirname(d.attachRoot), basename(d.attachRoot)), (id) => d.terminalRules.ownsAttachments(join(d.attachRoot, id)));
  const terminalFiles = () => orphansIn(terminalsDir());
  const unsureLeft = (n: number): string => `${n} 个终端读不出是否还要接回，先没删`;
  const staleUploads = (): string[] => {
    const dir = realFolder(d.home, "uploads");
    return entries(dir, (name) => {
      if (!UPLOAD_ID.test(name)) return false;
      try { return now() - lstatSync(join(dir!, name)).mtimeMs > STALE_UPLOAD_MS; } catch { return false; }
    });
  };
  const settled = (): void => { if (!d.terminalsSettled()) throw new StorageRefusal("服务刚启动，终端还在接回，稍后再清理", "starting"); };

  const places: StoragePlace[] = [
    {
      key: "release-update", group: "cache", label: "已下载的更新", note: "安装完成后不再需要，下次更新时重新下载",
      measure: async () => measureAll(releaseFiles()),
      clear: () => {
        if (d.releaseBusy()) throw new StorageRefusal("更新正在下载或等待安装，装好后再清理", "updating");
        return removeAll(releaseFiles());
      },
    },
    {
      key: "attachments", group: "orphan", label: "已关闭终端的附件", note: "终端已关闭，发给它的图片和文件不再使用",
      measure: async () => measureAll(attachments().going),
      clear: () => {
        settled();
        const found = attachments();
        const going: string[] = [];
        let unkept = 0;
        for (const folder of found.going) {
          if (d.terminalRules.attachmentsMayGo(folder)) going.push(folder); else unkept += 1;
        }
        // Its pictures copied first, which takes a while: another folder may stand there by now (review #4371).
        const done = removeAll(going, (folder) => d.terminalRules.ownsAttachments(folder));
        const why = d.keepPicturesIn
          ? `${unkept} 个终端的附件里有图片没能留副本，先没删`
          : `${unkept} 个终端的附件里有图片，这台节点不保存会话图片的副本，删了旧会话里就看不到这些图片，先没删`;
        const left = [...(unkept ? [why] : []), ...(found.unsure ? [unsureLeft(found.unsure)] : [])];
        const held = [...(unkept ? [{ code: d.keepPicturesIn ? "pictures" as const : "no-copies" as const, count: unkept }] : []), ...(found.unsure ? [{ code: "unsure" as const, count: found.unsure }] : [])];
        return left.length ? { ...done, left: left.join("，"), held } : done;
      },
    },
    {
      key: "uploads", group: "orphan", label: "未发送的上传", note: "选择后一天内未发送的文件",
      measure: async () => measureAll(staleUploads()),
      clear: () => removeAll(staleUploads()),
    },
    {
      key: "terminal-files", group: "orphan", label: "已关闭终端的配置文件", note: "终端已关闭",
      measure: async () => measureAll(terminalFiles().going),
      clear: () => {
        settled();
        const found = terminalFiles();
        const done = removeAll(found.going);
        return found.unsure ? { ...done, left: unsureLeft(found.unsure), held: [{ code: "unsure", count: found.unsure }] } : done;
      },
    },
  ];
  if (d.orphanRoomFolders && d.sweepRoomFolders) {
    const orphans = d.orphanRoomFolders, sweep = d.sweepRoomFolders;
    places.push({
      key: "room-folders", group: "orphan", label: "已删除群的共享文件夹", note: "移到废纸篓，可从废纸篓恢复",
      measure: async () => measureAll(orphans()),
      clear: () => {
        const before = orphans();
        const sizes = new Map(before.map((p) => [p, sizeOfNow(p)] as const));
        sweep();
        // What went is what is no longer there (one the Trash could not take stays).
        const left = new Set(orphans());
        const gone = before.filter((p) => !left.has(p));
        return { bytes: gone.reduce((n, p) => n + (sizes.get(p) ?? 0), 0), items: gone.length, ...(left.size ? { left: `${left.size} 个没能移到废纸篓，留在原处`, held: [{ code: "trash", count: left.size }] } : {}) };
      },
    });
  }
  if (d.pictures) {
    const pictures = d.pictures;
    places.push({
      key: "kept-pictures", group: "cache", label: "会话图片副本", note: "清除后，原图已删除的旧会话中的图片将无法显示",
      measure: async () => {
        const dir = pictures.folder();
        if (!dir) return { bytes: 0, items: 0 };
        const got = await sizeOf(dir);
        return { bytes: got.bytes, items: got.files };
      },
      clear: () => pictures.clear(),
    });
  }
  return places;
}

/** The places in the order they are cleared (STORAGE_KEYS). */
export function inClearingOrder(places: readonly StoragePlace[], keys: Iterable<StorageKey>): StoragePlace[] {
  const asked = new Set(keys);
  return STORAGE_KEYS.flatMap((key) => (asked.has(key) ? places.filter((p) => p.key === key) : []));
}

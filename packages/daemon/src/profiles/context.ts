import { randomUUID } from "node:crypto";
import { cpSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmdirSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import { GROK_RECORD, grokChildren } from "../util/grok.js";
import { eachLine, LineWriter } from "../util/lines.js";

/** A Claude Code session going on under another profile: its record goes to that profile and is given a new id there,
 *  with what Claude Code keeps beside it by that id — the folder of its subagents' records, its file history, its
 *  environment, its todos. One conversation stays one record: whoever goes on with it next finds everything said so
 *  far, and the list shows it once. And no two profiles ever send the same session id: an id seen under one account
 *  and then under another says the two are one person's (2026-11-22, user: 用其他profile继续的话应该换一个新的会话 id).
 *
 *  Until then it was copied under a new id where a profile kept its own sessions, the first left where it was — two
 *  rows for one conversation, each missing what was said in the other, a third at the next tap — and went on under the
 *  same id between profiles that share their sessions.
 *
 *  `source`: the record, `<config>/projects/<folder>/<id>.jsonl`. `projects`: the target's `projects` folder (the same
 *  folder for profiles that share their sessions: the record is then renamed where it is). The record keeps the folder
 *  name it had — Claude Code finds a session by its id wherever it runs it next — and every line as it was but for
 *  the id. Returns the new id. Throws when the record cannot be written there: nothing is changed then. What stands
 *  beside it follows as far as it goes: a piece left behind is no reason to undo the record's move. */
export function moveClaudeSession(source: string, projects: string, id: string = randomUUID()): string {
  const file = basename(source), old = file.replace(/\.jsonl$/, "");
  if (!SESSION_ID.test(old) || file === old || !SESSION_ID.test(id) || id === old) throw new Error("not a session record");
  const fromFolder = dirname(source), toFolder = join(projects, basename(fromFolder));
  const fromConfig = dirname(dirname(fromFolder)), toConfig = dirname(projects);
  const to = join(toFolder, `${id}.jsonl`);
  if (existsSync(to)) throw new Error("the target already has this session");
  mkdirSync(toFolder, { recursive: true, mode: 0o700 });
  // The record whole under its new id first, then the old one removed: at no moment is there none.
  const part = `${to}.part`;
  try {
    rewritten(source, part, old, id);
    renameSync(part, to);
  } catch (err) { rmSync(part, { force: true }); throw err; }
  rmSync(source, { force: true });
  const beside: [string, string][] = [[join(fromFolder, old), join(toFolder, id)], ...["file-history", "session-env"].map((kind): [string, string] => [join(fromConfig, kind, old), join(toConfig, kind, id)])];
  try { for (const name of readdirSync(join(fromConfig, "todos"))) if (name.startsWith(old)) beside.push([join(fromConfig, "todos", name), join(toConfig, "todos", name.split(old).join(id))]); } catch { /* it keeps none */ }
  for (const [from, there] of beside) {
    try {
      if (!existsSync(from) || existsSync(there)) continue;
      mkdirSync(dirname(there), { recursive: true, mode: 0o700 });
      move(from, there);
    } catch { /* left where it was */ }
  }
  // Its subagents' records name the session they belong to as well.
  try {
    const agents = join(toFolder, id, "subagents");
    for (const name of readdirSync(agents)) if (name.endsWith(".jsonl")) { const at = join(agents, name); rewritten(at, `${at}.part`, old, id); renameSync(`${at}.part`, at); }
  } catch { /* it has none */ }
  return id;
}

/** A Codex thread going on under a profile that keeps its own sessions, or coming from one: its record's files (a
 *  thread may be in several) go to that profile's `sessions`, each under the dated folders it was in. As they are and
 *  under the id they have — Codex's id is in the file's name, in its first line and in Codex's own database, and a
 *  record under another would be another thread to it. `file`: one of them, `<sessions>/<y>/<m>/<d>/<name>`; `mine`:
 *  whether a file's name is this thread's. Throws, with nothing moved, when the target has one of them already. */
export function moveCodexSession(file: string, sessions: string, mine: (name: string) => boolean): void {
  const from = dirname(dirname(dirname(dirname(file))));
  if (same(from, sessions)) return;
  const found: string[] = [];
  const walk = (dir: string, left: number, under: string) => {
    let names: string[];
    try { names = readdirSync(dir); } catch { return; }
    for (const name of names) {
      if (left > 0) walk(join(dir, name), left - 1, join(under, name));
      else if (mine(name)) found.push(join(under, name));
    }
  };
  walk(from, 3, "");
  if (!found.length) throw new Error("the thread has no record");
  if (found.some((rel) => existsSync(join(sessions, rel)))) throw new Error("the target already has this thread");
  for (const rel of found) {
    mkdirSync(dirname(join(sessions, rel)), { recursive: true, mode: 0o700 });
    move(join(from, rel), join(sessions, rel));
  }
}

function same(a: string, b: string): boolean {
  const real = (path: string) => { try { return realpathSync(path); } catch { return path; } };
  return real(a) === real(b);
}

const SESSION_ID = /^[A-Za-z0-9-]{8,80}$/;
const GROK_SESSION_ID = /^[A-Za-z0-9_-]{1,80}$/;
const MAX_GROK_MOVE_DEPTH = 16;
const MAX_GROK_MOVE_DIRS = 500;

function entryPresent(path: string): boolean {
  try { lstatSync(path); return true; } catch { return false; }
}

function isRealDirectory(path: string): boolean {
  try { const st = lstatSync(path); return st.isDirectory() && !st.isSymbolicLink(); } catch { return false; }
}

function isRealFile(path: string): boolean {
  try { const st = lstatSync(path); return st.isFile() && !st.isSymbolicLink(); } catch { return false; }
}

/** Rejects any symlink anywhere inside `dir` (recursively) before moving a session directory across profiles. */
function assertNoSymlinksInside(dir: string, depth = 0): void {
  if (depth > 32) throw new Error("session directory too deep");
  const st = lstatSync(dir);
  if (st.isSymbolicLink()) throw new Error("refusing to move symlink");
  if (!st.isDirectory()) return;
  for (const name of readdirSync(dir)) {
    const child = join(dir, name);
    const cst = lstatSync(child);
    if (cst.isSymbolicLink()) throw new Error("refusing to move symlink inside session");
    if (cst.isDirectory()) assertNoSymlinksInside(child, depth + 1);
  }
}

/** Finds a Grok session's `updates.jsonl` strictly inside `sessionsRoot` (one profile's `<GROK_HOME>/sessions`),
 *  ignoring symlinks (including `sessionsRoot` itself) and never crossing into any other profile's `GROK_HOME`. */
export function findGrokSessionInRoot(sessionsRoot: string, id: string): string | null {
  if (!GROK_SESSION_ID.test(id) || !isRealDirectory(sessionsRoot)) return null;
  let groups: string[];
  try { groups = readdirSync(sessionsRoot); } catch { return null; }
  for (const group of groups) {
    if (!group || group === "." || group === "..") continue;
    const groupDir = join(sessionsRoot, group);
    if (!isRealDirectory(groupDir)) continue;
    const sessionDir = join(groupDir, id);
    const record = join(sessionDir, GROK_RECORD);
    if (isRealDirectory(sessionDir) && isRealFile(record)) return record;
  }
  return null;
}

export type MovedGrokSession = {
  readonly items: readonly { readonly from: string; readonly to: string }[];
  readonly copiedCwd: readonly string[];
  readonly createdGroups: readonly string[];
};

/** A Grok session going on under another profile (`GROK_HOME`): moves `<fromSessions>/<group>/<id>/` and every
 *  descendant sub-agent session referenced through `subagents/` inside the same `fromSessions` root to `targetSessions`,
 *  keeping each group's `.cwd` file when present. Fails closed before moving anything if any symlink, path traversal,
 *  depth/count limit overflow, conflicting `.cwd`, or pre-existing destination (in any target group) is detected, and
 *  rolls back partial moves on I/O error. */
export function moveGrokSession(sourceUpdatesPath: string, targetSessions: string): MovedGrokSession {
  if (basename(sourceUpdatesPath) !== GROK_RECORD) throw new Error("not a grok session record");
  const sessionDir = dirname(sourceUpdatesPath);
  const id = basename(sessionDir);
  const fromGroupDir = dirname(sessionDir);
  const fromGroupName = basename(fromGroupDir);
  const fromSessions = dirname(fromGroupDir);
  if (!GROK_SESSION_ID.test(id) || !fromGroupName || fromGroupName === "." || fromGroupName === "..") {
    throw new Error("not a grok session record");
  }
  if (!isRealDirectory(fromSessions) || !isRealDirectory(fromGroupDir) || !isRealDirectory(sessionDir) || !isRealFile(sourceUpdatesPath)) {
    throw new Error("grok session source invalid or symlink");
  }
  if (same(fromSessions, targetSessions)) return { items: [], copiedCwd: [], createdGroups: [] };

  // Locate child subagent sessions strictly within `fromSessions` (parent's group first, then other real group dirs).
  const locateChild = (groupDir: string, childId: string): { groupName: string; dir: string } | null => {
    const sameGroupDir = join(groupDir, childId);
    if (isRealDirectory(sameGroupDir) && isRealFile(join(sameGroupDir, GROK_RECORD))) {
      return { groupName: basename(groupDir), dir: sameGroupDir };
    }
    let groups: string[];
    try { groups = readdirSync(fromSessions); } catch { return null; }
    for (const group of groups) {
      if (!group || group === "." || group === "..") continue;
      const gDir = join(fromSessions, group);
      if (!isRealDirectory(gDir)) continue;
      const cDir = join(gDir, childId);
      if (isRealDirectory(cDir) && isRealFile(join(cDir, GROK_RECORD))) return { groupName: group, dir: cDir };
    }
    return null;
  };

  // BFS collect parent + all nested descendant subagent dirs before mutating anything; refuse to split deep/oversized trees (#8242).
  // Track every referenced subagent ID (even if missing on source) so target pre-check prevents attaching an unrelated target session (#8250).
  const planned: { id: string; fromGroupDir: string; groupName: string; from: string; to: string }[] = [];
  const seen = new Set<string>([id]);
  const referencedIds = new Set<string>([id]);
  let frontier: { groupName: string; groupDir: string; dir: string }[] = [{ groupName: fromGroupName, groupDir: fromGroupDir, dir: sessionDir }];
  planned.push({ id, fromGroupDir, groupName: fromGroupName, from: sessionDir, to: join(targetSessions, fromGroupName, id) });

  for (let depth = 0; depth < MAX_GROK_MOVE_DEPTH && frontier.length; depth++) {
    const next: { groupName: string; groupDir: string; dir: string }[] = [];
    for (const item of frontier) {
      const subDir = join(item.dir, "subagents");
      if (entryPresent(subDir) && !isRealDirectory(subDir)) throw new Error("refusing to traverse non-directory subagents");
      const children = grokChildren(item.dir, (d) => {
        try { return readdirSync(d); } catch { return []; }
      });
      for (const cid of children) {
        if (!GROK_SESSION_ID.test(cid)) continue;
        referencedIds.add(cid);
        if (seen.has(cid)) continue;
        const found = locateChild(item.groupDir, cid);
        if (!found) continue;
        if (planned.length >= MAX_GROK_MOVE_DIRS) throw new Error("grok session subagent tree exceeds directory limit");
        seen.add(cid);
        const foundGroupDir = join(fromSessions, found.groupName);
        planned.push({ id: cid, fromGroupDir: foundGroupDir, groupName: found.groupName, from: found.dir, to: join(targetSessions, found.groupName, cid) });
        next.push({ groupName: found.groupName, groupDir: foundGroupDir, dir: found.dir });
      }
    }
    frontier = next;
  }
  // If nodes remain at MAX_GROK_MOVE_DEPTH and still reference unvisited child sessions, refuse rather than splitting the chain (#8242).
  for (const item of frontier) {
    const subDir = join(item.dir, "subagents");
    if (entryPresent(subDir) && !isRealDirectory(subDir)) throw new Error("refusing to traverse non-directory subagents");
    const children = grokChildren(item.dir, (d) => {
      try { return readdirSync(d); } catch { return []; }
    });
    for (const cid of children) {
      if (!GROK_SESSION_ID.test(cid)) continue;
      referencedIds.add(cid);
      if (seen.has(cid)) continue;
      if (locateChild(item.groupDir, cid)) throw new Error("grok session subagent tree exceeds depth limit");
    }
  }

  // Fail-closed pre-checks: verify zero symlinks in sources, zero cross-group collisions (incl. dangling refs) or .cwd conflicts at target.
  if (entryPresent(targetSessions) && !isRealDirectory(targetSessions)) throw new Error("target sessions path is not a directory");
  if (isRealDirectory(targetSessions)) {
    for (const existingGroup of readdirSync(targetSessions)) {
      if (!existingGroup || existingGroup === "." || existingGroup === "..") continue;
      const gDir = join(targetSessions, existingGroup);
      if (!isRealDirectory(gDir)) continue;
      for (const rid of referencedIds) {
        if (entryPresent(join(gDir, rid))) throw new Error("the target already has this session");
      }
    }
  }
  const distinctGroups = new Map<string, string>();
  for (const p of planned) {
    assertNoSymlinksInside(p.from);
    const toGroupDir = join(targetSessions, p.groupName);
    if (entryPresent(toGroupDir) && !isRealDirectory(toGroupDir)) throw new Error("target group path is not a directory");
    if (entryPresent(p.to)) throw new Error("the target already has this session");
    distinctGroups.set(p.groupName, p.fromGroupDir);
  }
  for (const [groupName, srcGroupDir] of distinctGroups) {
    const srcCwd = join(srcGroupDir, ".cwd");
    if (entryPresent(srcCwd) && !isRealFile(srcCwd)) throw new Error("refusing to copy non-regular .cwd");
    const dstCwd = join(targetSessions, groupName, ".cwd");
    if (entryPresent(dstCwd) && !isRealFile(dstCwd)) throw new Error("target .cwd is not a regular file");
    if (isRealFile(srcCwd) && isRealFile(dstCwd)) {
      if (readFileSync(srcCwd, "utf8").trim() !== readFileSync(dstCwd, "utf8").trim()) {
        throw new Error("target group .cwd conflicts with source");
      }
    }
  }

  // Execute moves, tracking every mutation so partial errors roll back cleanly.
  const movedItems: { from: string; to: string }[] = [];
  const copiedCwd: string[] = [];
  const createdGroups: string[] = [];
  try {
    mkdirSync(targetSessions, { recursive: true, mode: 0o700 });
    for (const [groupName, srcGroupDir] of distinctGroups) {
      const toGroupDir = join(targetSessions, groupName);
      if (!entryPresent(toGroupDir)) {
        mkdirSync(toGroupDir, { recursive: true, mode: 0o700 });
        createdGroups.push(toGroupDir);
      }
      const srcCwd = join(srcGroupDir, ".cwd");
      const dstCwd = join(toGroupDir, ".cwd");
      if (isRealFile(srcCwd) && !entryPresent(dstCwd)) {
        writeFileSync(dstCwd, readFileSync(srcCwd), { mode: 0o600, flag: "wx" });
        copiedCwd.push(dstCwd);
      }
    }
    for (const p of planned) {
      move(p.from, p.to);
      movedItems.push({ from: p.from, to: p.to });
    }
    return { items: movedItems, copiedCwd, createdGroups };
  } catch (err) {
    try { rollbackGrokMove({ items: movedItems, copiedCwd, createdGroups }); } catch { /* best-effort rollback on mid-move failure */ }
    throw err;
  }
}

/** Puts a moved Grok session (and its moved sub-agents / newly created `.cwd` & empty group folders) back where it came from. */
export function rollbackGrokMove(moved: MovedGrokSession): void {
  let firstErr: unknown = null;
  for (let i = moved.items.length - 1; i >= 0; i--) {
    const item = moved.items[i]!;
    if (!entryPresent(item.to)) {
      if (!entryPresent(item.from) && !firstErr) firstErr = new Error(`moved grok session missing during rollback: ${item.to}`);
      continue;
    }
    try {
      mkdirSync(dirname(item.from), { recursive: true, mode: 0o700 });
      move(item.to, item.from);
    } catch (err) {
      if (!firstErr) firstErr = err;
    }
  }
  if (firstErr) throw firstErr;
  for (const cwdFile of moved.copiedCwd) {
    try {
      const groupDir = dirname(cwdFile);
      const entries = readdirSync(groupDir);
      // Only remove our newly copied `.cwd` when no other sessions live in that group dir.
      if (entries.length === 1 && entries[0] === ".cwd") rmSync(cwdFile, { force: true });
    } catch { /* best-effort cleanup */ }
  }
  for (let i = moved.createdGroups.length - 1; i >= 0; i--) {
    try { rmdirSync(moved.createdGroups[i]!); } catch { /* non-empty or already removed */ }
  }
}

/** `from` written to `to` with the session's id replaced wherever a line names it as its own (`"sessionId":"…"`):
 *  nothing else of a line is touched, and the file keeps its times (the list sorts by them). */
function rewritten(from: string, to: string, old: string, id: string): void {
  const names = new RegExp(`("sessionId"\\s*:\\s*")${old}(")`, "g");
  const st = statSync(from);
  // A line at a time: a record can be larger than one string can be (user #903).
  const out = new LineWriter(to, { mode: 0o600, flag: "wx" });
  let first = true;
  try { eachLine(from, (line) => { if (!first) out.write("\n"); first = false; out.write(line.replace(names, `$1${id}$2`)); }); out.close(); }
  catch (err) { try { out.close(); } catch { /* closed */ } rmSync(to, { force: true }); throw err; }
  try { utimesSync(to, st.atime, st.mtime); } catch { /* now, then */ }
}

/** A rename, or — across disks — a copy that is removed where it came from once it is whole. */
function move(from: string, to: string): void {
  try { renameSync(from, to); return; } catch (err) { if ((err as NodeJS.ErrnoException).code !== "EXDEV") throw err; }
  try { cpSync(from, to, { recursive: true, errorOnExist: true, force: false, preserveTimestamps: true }); }
  catch (err) { rmSync(to, { recursive: true, force: true }); throw err; }
  rmSync(from, { recursive: true, force: true });
}

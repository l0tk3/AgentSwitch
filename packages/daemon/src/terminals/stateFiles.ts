/** A terminal's own folder (`$AGENTSWITCH_HOME/terminals/<id>`: the settings, mcp.json, `open` shim and sockets the
 *  launcher and the holder make for it) is of use only while its program runs. It is removed when the program has
 *  ended, and what earlier daemons left (terminals that ended with a daemon, or before this was done: 241 folders on
 *  one Mac in five weeks) is swept once at start. A held terminal waiting to be taken up (`meta.json`) is never touched. */

import { lstatSync, mkdirSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { StorageTerminalRules } from "../files/storage.js";
import { pictureType } from "../sessions/record.js";

export const TERMINAL_ID = /^[0-9a-f]{8}$/;

/** The folder of a terminal whose program has ended. */
export function forgetTerminalFiles(dir: string, id: string): void {
  if (!TERMINAL_ID.test(id)) return;
  try { rmSync(join(dir, id), { recursive: true, force: true }); } catch { /* swept at the next start */ }
}

/** Folders of terminals that are neither live here (`live`) nor held for a daemon to take up. Returns how many went. */
export function sweepTerminalFiles(dir: string, live: ReadonlySet<string>): number {
  let names: string[];
  try { names = readdirSync(dir, { withFileTypes: true }).filter((d) => d.isDirectory() && TERMINAL_ID.test(d.name)).map((d) => d.name); } catch { return 0; }
  let removed = 0;
  for (const id of names) {
    if (live.has(id) || heldTerminal(dir, id)) continue;
    try { rmSync(join(dir, id), { recursive: true, force: true }); removed += 1; } catch { /* left for the next start */ }
  }
  return removed;
}

/** Whether terminal `id` is held for a daemon to take up: `held` (its folder under `terminals` has `meta.json`),
 *  `free` (it has none, or there is no such folder), `unknown` (that cannot be told: a folder not to be looked into,
 *  a `meta.json` that is not a file). */
export function terminalHold(terminals: string, id: string): "held" | "free" | "unknown" {
  try { return lstatSync(join(terminals, id, "meta.json")).isFile() ? "held" : "unknown"; } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    return code === "ENOENT" || code === "ENOTDIR" ? "free" : "unknown";
  }
}

/** Held, or not known not to be (review #1165): what is a terminal's stays then. */
export function heldTerminal(terminals: string, id: string): boolean {
  return terminalHold(terminals, id) !== "free";
}

/** Whether a folder holds a picture by its name (what `keepPicturesIn` would copy), or may: one that cannot be read
 *  is taken to. Gone: none. */
export function holdsPictures(folder: string): boolean {
  let names: string[];
  try { names = readdirSync(folder); } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    return !(code === "ENOENT" || code === "ENOTDIR");
  }
  return names.some((name) => pictureType(join(folder, name)) !== null);
}

/** Whether a terminal's attachments folder may go now. Codex's record names a picture sent to it by its place there,
 *  so `keep` (session monitor's `keepPicturesIn`) copies them first; false from it, or a throw, keeps the folder for
 *  another time. No `keep` (the service reads no sessions: no copies are made): a folder with pictures stays — no
 *  copy of them can be told to be there, whatever was tried before (review #1188) — and one without goes. The one
 *  rule for a terminal deleted, the sweep at start and Settings › Storage (review #1129). */
export function attachmentsMayGo(folder: string, keep: ((folder: string) => boolean) | undefined): boolean {
  if (keep) {
    try { return keep(folder); } catch { return false; }
  }
  return !holdsPictures(folder);
}

/** Which terminals' attachments are this service's own to delete: an empty file by the terminal's id under its home,
 *  written before the first file is put there. The folder itself is under the user's `$TMPDIR`, which every service of
 *  theirs shares: one started for a test took the running one's terminals for ended and deleted what the user had sent
 *  them (#4319, 2026-12-22). A folder with no such file is left to the system, which clears its temporary folder. */
export class AttachmentClaims {
  private readonly dir: string;
  constructor(home: string) { this.dir = join(home, "attachments"); }
  /** Throws when it cannot be written down: a folder nobody owns would stay unseen in Settings › Storage. */
  claim(id: string): void {
    if (!TERMINAL_ID.test(id)) return;
    mkdirSync(this.dir, { recursive: true, mode: 0o700 });
    writeFileSync(join(this.dir, id), "", { mode: 0o600 });
  }
  /** Taken back: no folder was made after all. */
  release(id: string): void {
    if (TERMINAL_ID.test(id)) rmSync(join(this.dir, id), { force: true });
  }
  owns(id: string): boolean {
    if (!TERMINAL_ID.test(id)) return false;
    try { return lstatSync(join(this.dir, id)).isFile(); } catch { return false; }
  }
  /** Those whose folder is gone under `root` (deleted, or cleared by the system) are forgotten, but for the terminals
   *  still here. */
  prune(root: string, live: ReadonlySet<string>): void {
    let ids: string[];
    try { ids = readdirSync(this.dir).filter((n) => TERMINAL_ID.test(n)); } catch { return; }
    for (const id of ids) {
      if (live.has(id)) continue;
      try { lstatSync(join(root, id)); } catch (err) {
        if ((err as NodeJS.ErrnoException).code === "ENOENT") rmSync(join(this.dir, id), { force: true });
      }
    }
  }
}

/** What was sent to terminals that are no more (`$TMPDIR/agentswitch-attach/<id>`: pictures and files of a reply). The
 *  folder goes when its terminal is deleted; one whose terminal ended with a daemon stayed. Not one whose terminal is
 *  live or held for a daemon to take up (`held`), nor one `attachmentsMayGo` keeps, nor one not this service's
 *  (`owns`, `AttachmentClaims`). */
export function sweepAttachments(dir: string, live: ReadonlySet<string>, o: { readonly owns: (id: string) => boolean; readonly held?: (id: string) => boolean; readonly keep?: (folder: string) => boolean }): number {
  let names: string[];
  try { names = readdirSync(dir, { withFileTypes: true }).filter((d) => d.isDirectory() && TERMINAL_ID.test(d.name)).map((d) => d.name); } catch { return 0; }
  let removed = 0;
  for (const id of names) {
    if (!o.owns(id) || live.has(id) || o.held?.(id)) continue;
    // A picture there that should have been kept and could not be: the folder stays for the next time.
    if (!attachmentsMayGo(join(dir, id), o.keep)) continue;
    try { rmSync(join(dir, id), { recursive: true, force: true }); removed += 1; } catch { /* left for the next start */ }
  }
  return removed;
}

/** Settings › Storage's rules for what is a terminal's (files/storage.ts `StorageTerminalRules`), for the home's
 *  terminals and with the keeper of pictures the attachments are given to first (none: a folder holding pictures stays). */
export function storageTerminalRules(home: string, keep: ((folder: string) => boolean) | undefined): StorageTerminalRules {
  const terminals = join(home, "terminals");
  const claims = new AttachmentClaims(home);
  return {
    ownsAttachments: (id) => claims.owns(id),
    isId: (name) => TERMINAL_ID.test(name),
    hold: (id) => terminalHold(terminals, id),
    attachmentsMayGo: (folder) => attachmentsMayGo(folder, keep),
  };
}

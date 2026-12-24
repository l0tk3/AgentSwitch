/** Upload staging: each upload gets its own directory under $AGENTSWITCH_HOME/uploads/<id>/<name>,
 *  then `moveInto` relocates the chosen ones into a task's <cwd>/in/. Stale staging dirs are swept. */

import { constants, copyFileSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createHash, randomUUID, timingSafeEqual } from "node:crypto";
import { extname, join } from "node:path";
import { sameIn } from "../util/sameFile.js";
import { contentType, MAX_FILE_BYTES, MAX_NAME_LENGTH, safeName } from "./names.js";

export type Attachment = {
  readonly name: string;
  /** Relative to the task's working directory, e.g. "in/shot.png". */
  readonly path: string;
  readonly size: number;
  readonly type: string;
};

export type StagedUpload = { readonly id: string; readonly name: string; readonly size: number; readonly type: string };

/** "shot.png" → "shot-2.png" until the name is free in `dir`. */
function freeName(dir: string, name: string): string {
  if (!existsSync(join(dir, name))) return name;
  const ext = extname(name);
  const stem = name.slice(0, name.length - ext.length);
  for (let n = 2; ; n++) {
    const candidate = `${stem}-${n}${ext}`;
    if (!existsSync(join(dir, candidate))) return candidate;
  }
}

export class Uploads {
  constructor(readonly dir: string) {}

  stage(rawName: string, bytes: Buffer, type: string): StagedUpload {
    const id = randomUUID().slice(0, 12);
    const name = safeName(rawName);
    mkdirSync(join(this.dir, id), { recursive: true });
    writeFileSync(join(this.dir, id, name), bytes, { mode: 0o600 });
    return { id, name, size: bytes.length, type: type || "application/octet-stream" };
  }

  private staged(id: string): { name: string; size: number } {
    const dir = join(this.dir, id);
    if (!/^[0-9a-f-]{12}$/.test(id) || !existsSync(dir)) throw new Error(`unknown upload ${id}`);
    const name = readdirSync(dir).find((n) => statSync(join(dir, n)).isFile());
    if (!name) throw new Error(`unknown upload ${id}`);
    return { name, size: statSync(join(dir, name)).size };
  }

  /** Move staged uploads into `dir` under names without spaces (a path typed into a terminal stays one word); every
   *  id must exist (checked before anything moves). The paths returned are absolute. */
  moveToDir(ids: readonly string[], dir: string, dashes = true): Attachment[] {
    const found = ids.map((id) => ({ id, ...this.staged(id) }));
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    return found.map(({ id, name, size }) => {
      const wanted = dashes ? name.replace(/\s+/g, "-") : name;
      // The same file sent again (a picture of any name, or a document of the same name family): reuse the one already
      // there — of a name this would give, one word when the names are (user #1708, #5378; review #1731).
      const same = sameIn(dir, readFileSync(join(this.dir, id, name)), extname(wanted), dashes ? (n) => !/\s/.test(n) : undefined, wanted);
      if (same !== null) {
        rmSync(join(this.dir, id), { recursive: true, force: true });
        return { name: same, path: join(dir, same), size, type: contentType(same) };
      }
      const target = freeName(dir, wanted);
      moveFile(join(this.dir, id, name), join(dir, target));
      rmSync(join(this.dir, id), { recursive: true, force: true });
      return { name: target, path: join(dir, target), size, type: contentType(target) };
    });
  }

}

const SHA256_HEX = /^[0-9a-f]{64}$/;

/** An attachment already placed in `dir` matching exact filename `name` and `sha256`. Never follows symlinks or
 *  escapes `dir`. Returns its Attachment record, or null when missing, changed, or invalid (#5378). */
export function reuseIn(dir: string, name: string, sha256: string, dashes = true): Attachment | null {
  if (!name || name.length > MAX_NAME_LENGTH || name.startsWith(".") || name === "." || name === ".." || /[/\\\x00-\x1f\x7f]/.test(name)) {
    return null;
  }
  if (dashes && /\s/.test(name)) return null;
  if (!SHA256_HEX.test(sha256)) return null;
  try { if (!lstatSync(dir).isDirectory()) return null; } catch { return null; }
  const at = join(dir, name);
  let st;
  try { st = lstatSync(at); } catch { return null; }
  if (!st.isFile() || st.size > MAX_FILE_BYTES) return null;
  let actual: Buffer;
  try { actual = createHash("sha256").update(readFileSync(at)).digest(); } catch { return null; }
  const expected = Buffer.from(sha256, "hex");
  if (actual.length !== expected.length || !timingSafeEqual(actual, expected)) return null;
  return { name, path: at, size: st.size, type: contentType(name) };
}

/** A file moved, also to another file system: a terminal's attachments go to the system's temporary folder, which on
 *  Linux is often its own (tmpfs), where a rename from the uploads folder fails with EXDEV (2026-10-15, user: 文件未能
 *  粘贴：EXDEV: cross-device link not permitted). There it is copied (never over a file already there) and the staged one
 *  removed. */
export function moveFile(from: string, to: string, rename: (a: string, b: string) => void = renameSync): void {
  try {
    rename(from, to);
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== "EXDEV") throw err;
    copyFileSync(from, to, constants.COPYFILE_EXCL);
    rmSync(from, { force: true });
  }
}

/** The same file again (user #1708, #5378): in a terminal's attachments and in the rooms' shared folders. */

import { lstatSync, readdirSync, readFileSync } from "node:fs";
import { extname, join } from "node:path";

/** Pictures match across generated names (e.g. timestamped clipboard pastes `pasted-20261224-100102.png`). Other
 *  files match only within the same filename family (`wanted` or its `-2`/`-3`… copies), so two differently named
 *  documents of the same bytes (`a.md` and `b.md`) remain two distinct files (review #1731). */
const PICTURES = new Set([".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".heif", ".tif", ".tiff", ".bmp", ".avif"]);
/** A folder with more entries than this is not scanned in full: only the exact wanted name is checked in O(1). */
const MAX_ENTRIES = 2_000;

/** Whether `existing` is `wanted` itself or a numbered copy `${stem}-${n}${ext}` (`n >= 2`) produced by `freeName`. */
export function sameNameFamily(existing: string, wanted: string): boolean {
  const a = existing.normalize("NFC");
  const b = wanted.normalize("NFC");
  if (a === b) return true;
  const ext = extname(b);
  const stem = b.slice(0, b.length - ext.length);
  if (!stem) return false;
  if (!a.startsWith(`${stem}-`) || !a.endsWith(ext)) return false;
  const suffix = a.slice(stem.length + 1, ext ? a.length - ext.length : undefined);
  return /^[1-9]\d*$/.test(suffix) && Number(suffix) >= 2;
}

function sameBytes(at: string, bytes: Uint8Array): boolean {
  try {
    const st = lstatSync(at);
    return st.isFile() && st.size === bytes.length && readFileSync(at).equals(bytes);
  } catch { /* gone meanwhile */ }
  return false;
}

/** A file in `dir` with these very bytes: for pictures, any file of the same extension; for other files, `wanted`
 *  or one of its `-2`/`-3`… copies (user #1708, #5378; review #1731). Only regular files of the same size are read,
 *  and only names `fits` takes (a terminal's: one word). Returns the matched filename, or null. */
export function sameIn(
  dir: string,
  bytes: Uint8Array,
  ext: string,
  fits: (name: string) => boolean = () => true,
  wanted?: string,
): string | null {
  const want = ext.toLowerCase();
  const picture = PICTURES.has(want);
  const safeWanted = wanted && !wanted.startsWith(".") && !/[/\\\x00-\x1f\x7f]/.test(wanted) && wanted !== "." && wanted !== ".." ? wanted : undefined;
  if (!picture && !safeWanted) return null;
  let names: string[];
  try { names = readdirSync(dir); } catch { return null; }
  if (names.length > MAX_ENTRIES) {
    return safeWanted && fits(safeWanted) && sameBytes(join(dir, safeWanted), bytes) ? safeWanted : null;
  }
  // Prefer the exact wanted filename first when present and identical.
  if (safeWanted && fits(safeWanted) && names.includes(safeWanted) && sameBytes(join(dir, safeWanted), bytes)) {
    return safeWanted;
  }
  for (const name of names.sort()) {
    if (name === safeWanted || name.startsWith(".") || !fits(name)) continue;
    if (picture) {
      if (extname(name).toLowerCase() !== want) continue;
    } else if (!sameNameFamily(name, safeWanted!)) {
      continue;
    }
    if (sameBytes(join(dir, name), bytes)) return name;
  }
  return null;
}

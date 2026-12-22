import { realpathSync, statSync } from "node:fs";

/** Which build of an agent's program a path stands for now: the file it leads to (a link followed — `claude update`
 *  and Codex's own installer move `~/.local/bin/<name>` to the new version's folder), its size and when it was
 *  written (an install over the same file). Null when there is no such file. A terminal keeps the one it started
 *  with; another one now is a newer (or another) version it is not running (user #4059). */
export function programPrint(file: string): string | null {
  try {
    const real = realpathSync(file);
    const st = statSync(real);
    return `${real}\n${st.size}\n${Math.floor(st.mtimeMs)}`;
  } catch { return null; }
}

/** `programPrint`, asked again for a path at most once every `ttlMs` (`get`: the terminals' list is read often);
 *  `fresh`: asked now, and kept for the next `get` — a program being started is the one on disk this moment, not one
 *  seen a moment ago (review #4071 ④). */
export function cachedPrints(ttlMs = 3000, now: () => number = Date.now, print: (file: string) => string | null = programPrint): { get(file: string): string | null; fresh(file: string): string | null } {
  const seen = new Map<string, { at: number; print: string | null }>();
  const fresh = (file: string): string | null => {
    const got = print(file);
    seen.set(file, { at: now(), print: got });
    return got;
  };
  return {
    get: (file) => {
      const hit = seen.get(file);
      return hit && now() - hit.at < ttlMs ? hit.print : fresh(file);
    },
    fresh,
  };
}

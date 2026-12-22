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

/** `programPrint`, asked again for a path at most once every `ttlMs`: the terminals' list is read often. */
export function cachedPrints(ttlMs = 3000, now: () => number = Date.now, print: (file: string) => string | null = programPrint): (file: string) => string | null {
  const seen = new Map<string, { at: number; print: string | null }>();
  return (file) => {
    const hit = seen.get(file);
    if (hit && now() - hit.at < ttlMs) return hit.print;
    const fresh = print(file);
    seen.set(file, { at: now(), print: fresh });
    return fresh;
  };
}

/** What Claude Code still asks about in bypass mode, answered for the user when the command deletes nothing (user
 *  #4572, #4673: 「命令里没有删除的自动允许，有删除的还是问」).
 *
 *  In `bypassPermissions` it asks about a command whose `rm` may reach a critical path, and about one with no `rm` at
 *  all that "the shell may read differently than it was parsed". Its hook says neither which nor why, so the command's
 *  own words are read here. They are not parsed: whatever reads as deleting, or hides what runs, anywhere in the text
 *  (a string, a comment, a search for the word too) is left to the user, as it was before. Taking a harmless command
 *  for a deletion costs a click; the other way about costs files.
 *
 *  A script or a program that is run by its name is not looked into: Claude Code does not ask about those either.
 *
 *  Two more things ask in bypass because the user set them so: an `ask` rule and
 *  `blockReadsOutsideWorkingDirectories`. With either in a settings file, nothing is answered here. (Not seen: a
 *  hook of the user's own that returns `ask`, settings a company sends from its server.) */

import { mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, join } from "node:path";

/** Longer than this is not read through. */
const MAX = 20_000;

/** A word by itself: `rm`, `/bin/rm`, `git rm`, `--rm`; not `form`. */
const word = (w: string): RegExp => new RegExp(`(?<![A-Za-z])(?:${w})(?![A-Za-z])`, "i");

const DELETES: readonly RegExp[] = [
  word("rm|rmdir|rmtree|rmSync|rmdirSync|rimraf|srm|del|erase|rd|shred|dd|mkfs|newfs|fdisk|parted|wipefs|diskutil|hdiutil|gc|expire"),
  // Whatever it is a part of: unlinkSync, removeItem, --delete, -delete, DELETE FROM, moveToTrash, cleanup, git clean.
  /delet|remov|unlink|trash|truncat|purge|prune|wipe|destroy|clean|uninstall|flush(?:all|db)|(?<![a-z])drop/i,
  // Git: work not committed, or what others have, is gone as surely.
  /\bgit\b[^\n;|&]*\b(?:reset|restore|checkout|stash|switch|filter-branch|filter-repo|update-ref)\b/i,
  /\bgit\b[^\n;|&]*\bbranch\b[^\n;|&]*\s-\w*d/i,
  /\bgit\b[^\n;|&]*\b(?:push|tag)\b[^\n;|&]*(?:\s-\w*[fd]|\s--(?:force|mirror)|\s\+|\s:\S)/i,
  /\b(?:down|compose)\b[^\n;|&]*\s(?:-v\b|--volumes)/i,
  /\bcrontab\b[^\n;|&]*\s-r\b/,
  /\b(?:rsync|robocopy)\b[^\n;|&]*(?:--del|\/mir)/i,
  // A file emptied: `> f`, `: > f`, `true > f`, or written over from /dev/null; and one moved there.
  /(?:^|[;&|\n({])\s*(?::|true)?\s*>(?![>&(])/,
  /(?:cat|cp|mv|install|ln|tee)\b[^\n;|&]*\/dev\/null\s*(?:>|\S)/i, /\bmv\b[^\n;|&]*\/dev\/null/,
];

const HIDES: readonly RegExp[] = [
  word("eval|xxd|uudecode|unxz|openssl"), /\bbase64\b[^\n;|&]*\s(?:-[a-z]*d|--d)/i, /fromCharCode|b64decode|atob|fromhex|\bexec\s*\(/i,
  // Letters written as numbers: $'\x72', printf '\162'.
  /\\(?:x[0-9a-f]|u[0-9a-f]|[0-7]{2,3})/i,
  // What is run comes from elsewhere: `curl … | sh`, `sh <(…)`, `. <(…)`, `sh -c "$X"`.
  /\|&?\s*(?:\S*\/)?(?:sudo\s+|env\s+|command\s+|exec\s+)*(?:\S*\/)?(?:ba|z|da|k|c|tc|fi)?sh\b/i,
  /\|&?\s*(?:\S*\/)?(?:python[\d.]*|node|perl|ruby|php|osascript)\s*(?:-\s*)?(?:$|[\n;|&)])/i,
  /(?:^|[\s;&|(])(?:\S*\/)?(?:(?:ba|z|da|k)?sh|source|\.)\s+[^\n;|&]*<\(/, /<<<\s*["']?\$/,
  /\b(?:ba|z|da|k)?sh\b[^\n;|&]*\s-\w*c\s+["']?\s*[$`]/,
  // An expansion that takes letters out or puts them in: ${x:0:1}, ${x//a/b}, ${!x}, ${(P)x}.
  /\$\{(?:!|\(|[^}]*(?::\s*-?\d|\/|@[A-Za-z]))/,
  /[\u0000-\u0008\u000b-\u001f\u007f-\u009f\u00a0\u2000-\u200f\u2028-\u202f\u2060\u3000\ufeff]/,
];

/** What goes before the name of what is run and is not it. */
const BEFORE = new Set(["then", "do", "else", "elif", "if", "while", "until", "!", "{", "sudo", "env", "command", "exec", "nohup", "time", "xargs", "builtin", "noglob", "nice", "setsid", "caffeinate"]);

/** Whether the name of something that is run is not in the text itself: `$X -rf`, `r$@m`, `"$(…)"`, `/bin/r?`. A
 *  folder in a variable is (`$DIR/tool`). Each place a command can begin is looked at, in strings too. */
function namesHidden(command: string): boolean {
  for (const part of command.split(/[;&|\n()`]|\$\(|(?<!\$)\{/)) {
    const words = part.trim().split(/\s+/).filter(Boolean);
    let i = 0;
    while (i < words.length && (BEFORE.has(words[i]!) || /^[A-Za-z_]\w*\+?=/.test(words[i]!) || (i > 0 && words[i]!.startsWith("-")))) i += 1;
    const name = (words[i] ?? "").replace(/["']/g, "");
    const last = name.slice(name.lastIndexOf("/") + 1);
    if (/[$*?[]/.test(last) && !/^\[{1,2}$/.test(last)) return true;
  }
  return false;
}

/** Whether nothing in a shell command reads as deleting, nor hides what it runs. */
export function deletesNothing(command: string): boolean {
  if (!command.trim() || command.length > MAX) return false;
  // As the shell joins it: a line continued, and quotes or backslashes inside a word (`r\m`, `r''m`).
  const joined = command.replace(/\\\r?\n/g, "").replace(/["'\\]/g, "");
  for (const text of [command, joined]) if (DELETES.some((r) => r.test(text))) return false;
  if (HIDES.some((r) => r.test(command))) return false;
  return !namesHidden(command.replace(/\\\r?\n/g, ""));
}

/** Where a company's settings are put on this system. */
const managed = (): string => (process.platform === "darwin" ? "/Library/Application Support/ClaudeCode" : "/etc/claude-code");

/** `read`, or null for what is not there; what is there and can not be read throws. */
function present<T>(read: () => T): T | null {
  try { return read(); } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (code === "ENOENT" || code === "ENOTDIR") return null;
    throw err;
  }
}

const isObject = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);

/** Whether one settings file has Claude Code ask about commands on purpose. One that is not as settings are may: true. */
function asksIn(text: string): boolean {
  const settings: unknown = JSON.parse(text);
  if (!isObject(settings)) return true;
  const permissions = settings.permissions;
  if (permissions === undefined) return false;
  if (!isObject(permissions)) return true;
  const { ask, blockReadsOutsideWorkingDirectories: block } = permissions;
  if (block !== undefined && block !== false) return true;
  if (ask === undefined) return false;
  return !Array.isArray(ask) || ask.some((rule) => typeof rule !== "string" || /^\s*Bash|^[^(]*\*/.test(rule));
}

/** Whether the user (their settings in `configDir`, the project's), or their company, has Claude Code ask on purpose,
 *  whatever the mode. What can not be read, or not understood, may say so: it does. */
export function asksOnPurpose(cwds: readonly string[], configDirs: readonly string[], managedDir: string = managed()): boolean {
  const files = new Set<string>();
  for (const dir of configDirs) files.add(join(dir, "settings.json"));
  for (const cwd of cwds) {
    for (let dir = cwd; ; dir = dirname(dir)) {
      files.add(join(dir, ".claude", "settings.json")).add(join(dir, ".claude", "settings.local.json"));
      if (dir === dirname(dir)) break;
    }
  }
  try {
    files.add(join(managedDir, "managed-settings.json"));
    const more = join(managedDir, "managed-settings.d");
    for (const f of present(() => readdirSync(more)) ?? []) if (f.endsWith(".json")) files.add(join(more, f));
    for (const file of files) {
      const text = present(() => readFileSync(file, "utf8"));
      if (text !== null && asksIn(text)) return true;
    }
    return false;
  } catch { return true; }
}

/** Whether a PermissionRequest of Claude Code's is answered with allow: `payload` as its hook sent it, in a terminal
 *  started in `cwd` with its settings in `configDir` (null: not known, as for one an earlier version started). */
export function allowInBypass(payload: Record<string, unknown>, cwd: string, configDir: string | null, managedDir?: string): boolean {
  // The mode this very call is made in, a sub-agent's its own.
  if (payload.permission_mode !== "bypassPermissions" || payload.tool_name !== "Bash") return false;
  if (!configDir || !isAbsolute(configDir) || !isAbsolute(cwd)) return false;
  const input = payload.tool_input;
  const command = isObject(input) ? input.command : null;
  if (typeof command !== "string" || !deletesNothing(command)) return false;
  return !asksOnPurpose([cwd, ...(typeof payload.cwd === "string" && isAbsolute(payload.cwd) ? [payload.cwd] : [])], [configDir], managedDir);
}

/** The terminals' own settings (`terminal-settings.json`). `bypassAllow`: the above, off until switched on. */
export type TerminalSettingsView = { readonly bypassAllow: boolean };

export class TerminalSettings {
  private readonly file: string;
  private held: TerminalSettingsView | null = null;

  constructor(private readonly home: string) { this.file = join(home, "terminal-settings.json"); }

  get(): TerminalSettingsView {
    if (this.held) return this.held;
    let on = false;
    try { on = (JSON.parse(readFileSync(this.file, "utf8")) as { bypassAllow?: unknown } | null)?.bypassAllow === true; } catch { /* none set yet */ }
    return (this.held = { bypassAllow: on });
  }

  set(change: Partial<TerminalSettingsView>): TerminalSettingsView {
    const next = { ...this.get(), ...change };
    mkdirSync(this.home, { recursive: true, mode: 0o700 });
    const tmp = `${this.file}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(next, null, 2), { mode: 0o600 });
    renameSync(tmp, this.file);
    return (this.held = next);
  }
}

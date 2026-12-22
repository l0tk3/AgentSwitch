/** What Claude Code still asks about in bypass mode, answered for the user when the command deletes nothing (user
 *  #4572, #4673: 「命令里没有删除的自动允许，有删除的还是问」).
 *
 *  In `bypassPermissions` it asks about a command whose `rm` may reach a critical path, and about one with no `rm` at
 *  all that "the shell may read differently than it was parsed" (zsh's `${(f)x}`, say). Its hook says neither which nor
 *  why, so the command is read here, and there are three answers to it:
 *
 *  - it says something that deletes, anywhere (a string or a search for the word too): the user's to answer;
 *  - it is read whole (shellRead.ts), and all it runs is on the list below, used as the list says: allowed;
 *  - anything else — not read, a program not on the list, an option not known when it is read: the user's to answer.
 *
 *  It looks at the command alone, and promises no more: it is no guard against someone out to deceive it (bypass mode
 *  is none either), a build or a test on the list runs the project's own code, which may delete, and `>` writes over a file, as both do in bypass mode without being asked about.
 *
 *  Two more things ask in bypass because the user set them so: an `ask` rule and
 *  `blockReadsOutsideWorkingDirectories`. With either in a settings file, nothing is answered here. (Not seen: a
 *  hook of the user's own that returns `ask`, settings a company sends from its server.) */

import { mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, join } from "node:path";
import { readShell, type Read, type Word } from "./shellRead.js";

/** Longer than this is not read through. */
const MAX = 20_000;

/** A word by itself: `rm`, `/bin/rm`, `git rm`, `--rm`; not `form`. */
const word = (w: string): RegExp => new RegExp(`(?<![A-Za-z])(?:${w})(?![A-Za-z])`, "i");

const DELETES: readonly RegExp[] = [
  word("rm|rmdir|rmtree|rmSync|rmdirSync|rimraf|srm|del|erase|shred|mkfs|wipefs|diskutil"),
  /delet|remov|unlink|trash|truncat|purge|prune|wipe|destroy|uninstall|(?<![a-z])(?:drop|clean)/i,
  // A file emptied: `> f`, `: > f`, `true > f`, or written over from /dev/null.
  /(?:^|[;&|\n({])\s*(?::|true|echo\s+-n|printf\s+(?:""|''))?\s*\d?>(?![>&(])/, /\bcat\b[^\n;|&]*\/dev\/null\s*>/,
];

type Args = readonly Word[];
/** An argument known as it stands; and one that can not turn out to be an option, whatever is in it: it begins as none,
 *  and stays one word. */
const settled = (w: Word): boolean => !w.text.includes("\0") && !(w.glob && /^[-*?[{]/.test(w.text));
const operand = (w: Word): boolean => !w.splits && /^[^-\0*?[{]/.test(w.text);
const none = (args: Args, bad: RegExp): boolean => args.every((w) => (settled(w) || operand(w)) && !bad.test(w.text));

/** Programs that only read or say something, whatever they are given. */
const READS = new Set("ls cat head tail wc echo pwd cd true false test [ sleep uptime uname whoami id basename dirname realpath readlink stat du df grep egrep fgrep cut tr nl paste comm cmp diff shasum md5 md5sum sha256sum cksum ps pgrep sw_vers which wait seq rev fold exit break continue mkdir touch jq printf".split(" "));

const GIT = new Set("status log show diff ls-files ls-tree rev-parse grep blame describe cat-file rev-list merge-base shortlog for-each-ref add commit".split(" "));

/** The others, each with what it may be given. (Not `npm test`, `make`: what they run is a command of the project's own,
 *  written where it is not seen here, and may delete; review #4685.) */
const ONLY: Readonly<Record<string, (args: Args) => boolean>> = {
  sort: (a) => none(a, /^-\w*o|^--(?:o|c)/),
  uniq: (a) => a.every((w) => settled(w) && w.text.startsWith("-")),
  date: (a) => a.every((w) => settled(w) && /^(?:\+|-u$)/.test(w.text)),
  find: (a) => none(a, /^-(?:exec|ok|fprint|fls|delete)/),
  rg: (a) => none(a, /^--(?:pre|hostname-bin|search-zip)|^-\w*z/),
  // `sed -n 1,20p f`, `sed 's/a/b/g'`: nothing written in place, no `w`, no `e`.
  sed: (a) => {
    const [opts, rest] = [a.filter((w) => w.text.startsWith("-")), a.filter((w) => !w.text.startsWith("-"))];
    const script = rest[0];
    return a.every((w) => settled(w) || operand(w)) && opts.every((w) => /^-[nEr]+$/.test(w.text)) && script !== undefined && settled(script)
      && /^(?:(?:\d+|\$)(?:,(?:\d+|\$))?[pdq]?;?\s*)+$|^s([/|#,])(?:(?!\1)[^\\\n]|\\.)*\1(?:(?!\1)[^\\\n]|\\.)*\1[gpI\d]*$/.test(script.text);
  },
  git: (a) => {
    let i = 0;
    for (;;) {
      if (a[i]?.text === "-C" && a[i + 1] && operand(a[i + 1]!)) i += 2; else if (a[i]?.text === "--no-pager") i += 1; else break;
    }
    const sub = a[i];
    if (sub?.text === "ls-remote") return none(a.slice(i + 1), /^--(?:u|e)|::/);
    return !!sub && settled(sub) && GIT.has(sub.text) && none(a.slice(i + 1), sub.text === "grep" ? /^--(?:o|ext|textconv)|^-\w*O/ : /^--(?:o(?!neline)|ext|textconv)/);
  },
  gh: (a) => !!a[0] && !!a[1] && settled(a[0]) && settled(a[1]) && ["run", "pr", "issue", "release"].includes(a[0].text) && ["view", "list", "status", "checks", "diff"].includes(a[1].text),
  npx: (a) => !!a[0] && settled(a[0]) && ["tsc", "vitest", "eslint"].includes(a[0].text),
  swift: (a) => !!a[0] && settled(a[0]) && ["build", "test"].includes(a[0].text),
  cargo: (a) => !!a[0] && settled(a[0]) && ["build", "test", "check", "clippy"].includes(a[0].text),
  go: (a) => !!a[0] && settled(a[0]) && ["build", "test", "vet"].includes(a[0].text) && none(a, /^--?(?:exec|toolexec|vettool)/),
};

/** Variables set for one program that do not say what it runs. */
const SETS = /^(?:HOME|TMPDIR|LANG|LC_\w+|TZ|CI|NO_COLOR|FORCE_COLOR|COLUMNS|LINES|TERM|NODE_ENV)$/;
/** Names whose value may (PATH, zsh's `path`, IFS, GIT_…, NODE_OPTIONS …): not set here, in any way. */
const MEANS = /path|home|pager|editor|visual|opt|command|cmd|preload|env|^ifs$|shell|(?:^|_|sh)rc$|startup|^git|^dyld|^ld|^node|^python|^perl|^ruby|^java|^npm|config|prompt|^ps\d|browser|^less|alias|function|widget|hook|module/i;

const runs = (words: Args): boolean => {
  const [first, ...args] = words;
  if (!first || (first.text !== "[" && (first.glob || !settled(first)))) return false;
  const name = first.text.replace(/^\/(?:usr\/)?bin\//, "");
  // In front of another program: that one counts.
  if (name === "command" || name === "nohup") return !!args[0] && !args[0].text.startsWith("-") && runs(args);
  if (name === "timeout") return !!args[0] && settled(args[0]) && /^\d+[smh]?$/.test(args[0].text) && runs(args.slice(1));
  // (macOS has no `timeout`: this is how it is said there.)
  if (name === "perl") return args.length > 2 && args[0]!.text === "-e" && /^alarm \d+; exec @ARGV;?$/.test(args[1]!.text) && runs(args.slice(2));
  if (READS.has(name)) return !(name === "printf" && args[0] && !(settled(args[0]) && !args[0].text.startsWith("-")));
  return Object.hasOwn(ONLY, name) && ONLY[name]!(args);
};

/** The words with what this same command gives a variable put in its place, where it was given one before, whatever
 *  happened, and only plain values throughout (`S=/tmp/x`, `for n in 1 2`): the value itself, so that an option in one is
 *  seen. A plain value has no space in it and begins with no dash. */
function resolved(read: Read): Read {
  const given = new Map<string, Word[]>();
  for (const { name, values } of [...read.commands.flatMap((c) => c.assigns), ...read.loops]) given.set(name, [...(given.get(name) ?? []), ...values]);
  const plain = new Set([...given].filter(([, values]) => values.length > 0 && values.every((v) => v.fixed && !v.glob && !v.names.length && /^[\w./~:@%+=,][\w./~:@%+=,-]*$/.test(v.text))).map(([name]) => name));
  const put = (w: Word): Word => {
    if (!w.names.length || !w.fixed || !w.set || !w.names.every((n) => plain.has(n))) return w;
    // (Of several values, not which: no option is made of one.)
    if (w.text.startsWith("-") && w.names.some((n) => given.get(n)!.length > 1)) return w;
    let k = 0;
    return { ...w, splits: false, text: w.text.replace(/\0/g, () => { const values = given.get(w.names[k++]!)!; return values.length === 1 ? values[0]!.text : "x"; }) };
  };
  return { loops: read.loops, commands: read.commands.map((c) => ({ assigns: c.assigns, words: c.words.map(put) })) };
}

export type Reading = "deletes" | "harmless" | "unsure";

/** What a shell command is, as far as reading it tells. */
export function readCommand(command: string): Reading {
  if (!command.trim() || command.length > MAX) return "unsure";
  // As the shell joins it, too: a line continued, and quotes or backslashes inside a word (`r\m`, `r''m`).
  const joined = command.replace(/\\\r?\n/g, "").replace(/["'\\]/g, "");
  for (const text of [command, joined]) if (DELETES.some((r) => r.test(text))) return "deletes";
  const seen = readShell(command), read = seen && resolved(seen);
  if (!read) return "unsure";
  for (const { name } of read.loops) if (MEANS.test(name)) return "unsure";
  for (const { assigns, words } of read.commands) {
    if (!assigns.every(({ name }) => (words.length ? SETS.test(name) : !MEANS.test(name)))) return "unsure";
    if (words.length && !runs(words)) return "unsure";
  }
  return "harmless";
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
  if (typeof command !== "string" || readCommand(command) !== "harmless") return false;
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

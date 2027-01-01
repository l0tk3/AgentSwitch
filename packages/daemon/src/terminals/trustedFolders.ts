/** Folders trusted once in AgentSwitch (2026-11-24, user): an agent AgentSwitch starts in one of them, or below one,
 *  does not stop at its own "Do you trust this folder?" — before the start, the folder is marked trusted in that
 *  agent's own configuration, in the profile's own config folder, as the agent would mark it when the user says yes.
 *
 *  - Claude Code (2.1.330, read from its bundle): `<CLAUDE_CONFIG_DIR or HOME>/.claude.json` (a config folder's legacy
 *    `.config.json` when that is the one in use), `projects[<folder>].hasTrustDialogAccepted = true`. It looks the
 *    session's folder up and then each folder above it up to the repository's root, so the folder (as given and as the
 *    system resolves it) is marked, and the repository's root too when that is inside the trusted folder.
 *  - Codex (0.171.0): `<CODEX_HOME or ~/.codex>/config.toml`, `[projects."<folder>"] trust_level = "trusted"`.
 *  - Antigravity CLI (1.5.17): `<~/.gemini>/antigravity-cli/settings.json`, the folder's path in `trustedWorkspaces`
 *    (where its own "Yes, I trust this folder" puts it: seen).
 *  - pi (1.10) asks for a folder with settings of its own (`.pi/`): our extension answers it (piExtension.ts).
 *  - OpenCode asks no such question: nothing.
 *
 *  Each file is read, changed and replaced whole (a temporary file renamed over it); everything else in it is kept
 *  as it was. When the file changed while it was being changed (the agent writing it), it is done again from what is
 *  there now; a file that does not parse, or a folder the user marked untrusted in Codex, is left alone. A failure
 *  never stops the start: the agent then asks, as before. */

import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, isAbsolute, join, resolve, sep } from "node:path";
import type { TerminalHarness } from "./host.js";
import { agyHome } from "../sessions/agy.js";

export const TRUSTED_FOLDERS_FILE = "trusted-folders.json";

/** Tries at a file that keeps changing under us before it is left alone. */
const ATTEMPTS = 3;

/** Why a folder may not be on the list; null: it may. `path` must already be absolute. */
export function trustRefusal(path: string, home: string = homedir()): string | null {
  if (!isAbsolute(path)) return "a trusted folder must be an absolute path";
  const p = resolve(path);
  const roots = [resolve(home), ...(existsSync(home) ? [safeReal(home)] : [])];
  if (p === sep || p === resolve("/")) return "the root folder can not be trusted as a whole";
  // The home folder, or a folder above it, would trust every project of the user's at once.
  for (const h of roots) if (h === p || within(h, p)) return "the home folder (or one above it) can not be trusted as a whole";
  return null;
}

/** `child` is `parent` or below it. */
function within(child: string, parent: string): boolean {
  return child === parent || child.startsWith(parent.endsWith(sep) ? parent : parent + sep);
}

function safeReal(path: string): string {
  try { return realpathSync(path); } catch { return resolve(path); }
}

/** What is trusted: `folders` with everything below them, `only` each by itself (2026-11-26, user #463: asked at a
 *  new session — no, this folder, or this folder and all below it). */
export type TrustList = {
  readonly folders: readonly string[]; readonly only: readonly string[];
  /** Where else the agent keeps its folder records — the Mac's own and each profile's (user #500: a profile asked
   *  again about a folder the user had said yes to in another): a folder trusted in one of them is trusted wherever
   *  the agent starts. Per agent, the files: Claude Code's `.claude.json`, Codex's `config.toml`, Grok's
   *  `trusted_folders.toml`, Antigravity's `settings.json`. */
  readonly shared?: () => Readonly<Partial<Record<"claude-code" | "codex" | "grok" | "agy", readonly string[]>>>;
  /** Every folder an agent is started in from AgentSwitch is trusted, by itself (user #501: 只要我在agentswitch里打开
   *  过的文件夹都默认信任) — but the home folder, one above it and `/`, which stay the agent's to ask about. */
  readonly opened?: boolean;
};

const paths = (raw: unknown): string[] =>
  Array.isArray(raw) ? raw.filter((f): f is string => typeof f === "string" && isAbsolute(f)).map((f) => resolve(f)) : [];

/** Both lists, normalized; a missing or broken file is two empty lists. */
export function loadTrustList(home: string): { folders: string[]; only: string[] } {
  try {
    const raw = JSON.parse(readFileSync(join(home, TRUSTED_FOLDERS_FILE), "utf8")) as { folders?: unknown; only?: unknown };
    return { folders: paths(raw.folders), only: paths(raw.only) };
  } catch { return { folders: [], only: [] }; }
}

/** The folders trusted with everything below them. */
export function loadTrustedFolders(home: string): string[] {
  return loadTrustList(home).folders;
}

/** Saves the lists (0600, replaced whole); `only` left out is kept as it was. A folder trusted by itself that one of
 *  `folders` covers is dropped. Throws with the reason when a folder may not be on a list. */
export function saveTrustList(home: string, folders: readonly string[], only?: readonly string[], userHome: string = homedir()): { folders: string[]; only: string[] } {
  const clean = (list: readonly string[]): string[] => {
    const out: string[] = [];
    for (const f of list) {
      const why = trustRefusal(f, userHome);
      if (why) throw new Error(`${f}: ${why}`);
      const p = resolve(f);
      if (!out.includes(p)) out.push(p);
    }
    return out;
  };
  const whole = clean(folders);
  const single = clean(only ?? loadTrustList(home).only).filter((f) => !whole.some((w) => within(f, w)));
  mkdirSync(home, { recursive: true });
  replaceFile(join(home, TRUSTED_FOLDERS_FILE), `${JSON.stringify({ folders: whole, only: single }, null, 2)}\n`);
  return { folders: whole, only: single };
}

export function saveTrustedFolders(home: string, folders: readonly string[], userHome: string = homedir()): string[] {
  return saveTrustList(home, folders, undefined, userHome).folders;
}

const formsOf = (path: string): string[] => [...new Set([resolve(path), safeReal(path)])];

/** The trusted folder `cwd` is in (itself or one above it), as given or as the system resolves it; null: none. */
export function trustedRootOf(cwd: string, folders: readonly string[]): string | null {
  if (!isAbsolute(cwd)) return null;
  const forms = formsOf(cwd);
  for (const root of folders) {
    const roots = formsOf(root);
    if (forms.some((f) => roots.some((r) => within(f, r)))) return root;
  }
  return null;
}

/** `cwd` is one of the folders trusted by themselves. */
export function trustedAlone(cwd: string, only: readonly string[]): boolean {
  if (!isAbsolute(cwd)) return false;
  const forms = formsOf(cwd);
  return only.some((o) => formsOf(o).some((r) => forms.includes(r)));
}

/** Whether an agent started in `cwd` finds it trusted, and whether it may be put on a list at all. */
export function trustState(cwd: string, list: TrustList, userHome: string = homedir()): { trusted: boolean; allowed: boolean } {
  const allowed = trustRefusal(cwd, userHome) === null;
  return { trusted: trustedRootOf(cwd, list.folders) !== null || trustedAlone(cwd, list.only) || (Boolean(list.opened) && allowed), allowed };
}

/** Whether an agent that keeps no list for us to write (pi) is told `cwd` is trusted. */
export function trustsFolder(cwd: string, trusted: readonly string[] | TrustList): boolean {
  return isAbsolute(cwd) && trustState(cwd, "folders" in trusted ? trusted : { folders: trusted, only: [] }).trusted;
}

/** `cwd` is trusted by the user's word, not only by being opened here: on a list, or in a record of `harness`'s where it
 *  was said before. Then a start asks nothing, its box ticked or not (user #4186). */
export function trustListed(cwd: string, list: TrustList, harness?: string): boolean {
  if (trustedRootOf(cwd, list.folders) !== null || trustedAlone(cwd, list.only)) return true;
  return (harness === "claude-code" || harness === "codex" || harness === "grok" || harness === "agy") && trustedElsewhere(harness, cwd, list.shared?.()[harness] ?? []).length > 0;
}

/** The names the folder goes by in an agent's own list: as given and resolved (macOS: /tmp is /private/tmp), and its
 *  repository's root when that is inside the trusted folder too. NFC, as Claude Code keys them. */
export function trustKeys(cwd: string, root: string): string[] {
  const forms = [resolve(cwd), safeReal(cwd)];
  const repo = repositoryRoot(safeReal(cwd));
  const roots = [resolve(root), safeReal(root)];
  if (repo && roots.some((r) => within(repo, r))) forms.push(repo);
  return [...new Set(forms.map((f) => f.normalize("NFC")))];
}

function repositoryRoot(dir: string): string | null {
  let d = dir;
  for (;;) {
    if (existsSync(join(d, ".git"))) return d;
    const up = dirname(d);
    if (up === d) return null;
    d = up;
  }
}

export type TrustOutcome = "written" | "already" | "skipped";

/** The workspace paths to mark trusted for Antigravity CLI in `cwd` under `trusted`, or empty when `cwd` is not
 *  trusted (used by `acp.ts` to populate `trustedWorkspaces` in the per-terminal settings copy without touching the
 *  user's original `settings.json`, review #4288). */
export function agyTrustKeys(cwd: string, trusted: readonly string[] | TrustList): string[] {
  const list: TrustList = "folders" in trusted ? trusted : { folders: trusted, only: [] };
  const root = trustedRootOf(cwd, list.folders) ?? (trustedAlone(cwd, list.only) || (list.opened && isAbsolute(cwd) && trustRefusal(cwd) === null) ? cwd : null);
  return root ? [...new Set([safeReal(cwd), resolve(cwd)])] : [];
}

/** Before an agent starts in `cwd` with `env` (its config folder variables set): marks it trusted where the folder
 *  is on the list. Never throws. */
export function pretrust(harness: TerminalHarness, cwd: string, env: Readonly<Record<string, string | undefined>>, trusted: readonly string[] | TrustList, log: (line: string) => void = (l) => console.error(l)): TrustOutcome | null {
  try {
    if (harness !== "claude-code" && harness !== "codex" && harness !== "grok" && harness !== "agy") return null;
    const list: TrustList = "folders" in trusted ? trusted : { folders: trusted, only: [] };
    // A folder trusted by itself is its own root: nothing above it (its repository's root) is marked with it.
    const root = trustedRootOf(cwd, list.folders) ?? (trustedAlone(cwd, list.only) || (list.opened && isAbsolute(cwd) && trustRefusal(cwd) === null) ? cwd : null);
    if (!root) {
      if (harness !== "claude-code" && harness !== "codex" && harness !== "grok" && harness !== "agy") return null;
      const own = harness === "claude-code" ? claudeConfigFile(env) : harness === "agy" ? agySettingsFile(env) : harness === "grok" ? grokTrustFile(env) : codexConfigFile(env);
      // Its own record already trusts it, or a folder above it as the agent looks: nothing to write.
      if (trustedElsewhere(harness, cwd, [own]).length) return "already";
      const keys = trustedElsewhere(harness, cwd, (list.shared?.()[harness] ?? []).filter((f) => target(f) !== target(own)));
      if (!keys.length) return null;
      if (harness === "grok") {
        const out = trustInGrokFile(own, keys);
        if (out.note) log(`trusted folders: ${harness}: ${out.note}`);
        return out.outcome;
      }
      const out = harness === "claude-code" ? trustInClaude(own, keys) : harness === "agy" ? trustInAgy(own, keys) : trustInCodex(own, keys);
      if (out.note) log(`trusted folders: ${harness}: ${out.note}`);
      return out.outcome;
    }
    const keys = trustKeys(cwd, root);
    // Grok (1.0.92): `<GROK_HOME or ~/.grok>/trusted_folders.toml`.
    if (harness === "grok") {
      const out = trustInGrokFile(grokTrustFile(env), keys);
      if (out.note) log(`trusted folders: ${harness}: ${out.note}`);
      return out.outcome;
    }
    const out = harness === "claude-code" ? trustInClaude(claudeConfigFile(env), keys)
      // Antigravity lists the folder it is started in, as the system resolves it; the repository's root is not asked about.
      : harness === "agy" ? trustInAgy(agySettingsFile(env), [...new Set([safeReal(cwd), resolve(cwd)])])
      : trustInCodex(codexConfigFile(env), keys);
    if (out.note) log(`trusted folders: ${harness}: ${out.note}`);
    return out.outcome;
  } catch (err) {
    log(`trusted folders: ${harness}: ${(err as Error).message}`);
    return "skipped";
  }
}

/** Every folder record of Claude Code's, Codex's, Grok's and Antigravity's on this Mac: the Mac's own, then each
 *  profile's under the service's home `home` (`profiles/<agent>/<id>/home`). */
export function sharedTrust(home: string, userHome: string = homedir()): Record<"claude-code" | "codex" | "grok" | "agy", string[]> {
  const profiles = (agent: string, file: string): string[] => {
    try { return readdirSync(join(home, "profiles", agent)).map((id) => join(home, "profiles", agent, id, "home", file)).filter((f) => existsSync(f)); } catch { return []; }
  };
  return {
    "claude-code": [claudeConfigFile({ HOME: userHome }), ...profiles("claude-code", ".claude.json")],
    codex: [codexConfigFile({ HOME: userHome }), ...profiles("codex", "config.toml")],
    grok: [grokTrustFile({ HOME: userHome }), ...profiles("grok", "trusted_folders.toml")],
    agy: [agySettingsFile({ HOME: userHome })],
  };
}

/** The folders the agent looks `cwd` up as — itself, as given and resolved, then each folder above it up to its
 *  repository's root (Claude Code, Codex and Grok; Antigravity checks the folder itself) — that one of `files` says
 *  the user trusted; what to mark, the folder itself included. None: trusted in none of them. */
export function trustedElsewhere(harness: "claude-code" | "codex" | "grok" | "agy", cwd: string, files: readonly string[]): string[] {
  if (!isAbsolute(cwd) || !files.length) return [];
  const own = [resolve(cwd), safeReal(cwd)].map((f) => f.normalize("NFC"));
  const repo = harness === "agy" ? null : repositoryRoot(safeReal(cwd));
  const looked: string[] = [...own];
  if (repo) for (let d = dirname(safeReal(cwd)); within(d, repo) && !looked.includes(d); d = dirname(d)) { looked.push(d.normalize("NFC")); if (d === repo) break; }
  for (const file of files) {
    let text: string | null;
    try { text = readOrNull(file); } catch { continue; }
    if (!text) continue;
    const found = harness === "claude-code" ? claudeTrusted(text, looked)
      : harness === "agy" ? agyTrusted(text, own)
      : harness === "grok" ? looked.filter((k) => grokTrusted(text!, k))
      : looked.filter((k) => codexTrusted(text!, k));
    if (found.length) return [...new Set([...own, ...found])];
  }
  return [];
}

function agyTrusted(text: string, keys: readonly string[]): string[] {
  try {
    const list = (JSON.parse(text) as { trustedWorkspaces?: unknown }).trustedWorkspaces;
    if (!Array.isArray(list)) return [];
    const set = new Set(list.filter((v): v is string => typeof v === "string").map((v) => v.normalize("NFC")));
    return keys.filter((k) => set.has(k));
  } catch { return []; }
}

function claudeTrusted(text: string, keys: readonly string[]): string[] {
  try {
    const projects = (JSON.parse(text) as { projects?: Record<string, { hasTrustDialogAccepted?: unknown } | null> }).projects ?? {};
    return keys.filter((k) => projects[k]?.hasTrustDialogAccepted === true);
  } catch { return []; }
}

function codexTrusted(text: string, key: string): boolean {
  const lines = text.split("\n");
  const read = projectsIn(lines);
  return read !== null && levelOf(read, key)?.trusted === true;
}

function grokLevelOf(read: readonly ProjectsLine[], key: string): { readonly trusted: boolean } | null {
  const at = read.find((e) => !e.header && e.path.length === 3 && e.path[1] === key && e.path[2] === "trusted");
  return at ? { trusted: /^true[ \t]*(?:#.*)?$/s.test(at.value ?? "") } : null;
}

function grokTrusted(text: string, key: string): boolean {
  const lines = text.split("\n");
  const read = tableLinesIn(lines, "folders");
  return read !== null && grokLevelOf(read, key)?.trusted === true;
}

/** Grok's own trusted folders file for this environment (`<GROK_HOME or ~/.grok>/trusted_folders.toml`). */
export function grokTrustFile(env: Readonly<Record<string, string | undefined>>): string {
  return join(env.GROK_HOME?.trim() || join(env.HOME || homedir(), ".grok"), "trusted_folders.toml");
}

/** Claude Code's own file of settings and per-folder records for this environment (its `getGlobalClaudeFile`). */
export function claudeConfigFile(env: Readonly<Record<string, string | undefined>>): string {
  const home = env.HOME || homedir();
  const configDir = env.CLAUDE_CONFIG_DIR || join(home, ".claude");
  const file = join(env.CLAUDE_CONFIG_DIR || home, ".claude.json");
  // Before `.claude.json` there was `<config dir>/.config.json`: still the one read where it is all there is.
  const legacy = join(configDir, ".config.json");
  if (!existsSync(file)) { try { if (statSync(legacy).size > 0) return legacy; } catch { /* none */ } }
  return file;
}

export function codexConfigFile(env: Readonly<Record<string, string | undefined>>): string {
  return join(env.CODEX_HOME || join(env.HOME || homedir(), ".codex"), "config.toml");
}

/** Antigravity CLI's own settings for this environment. */
export function agySettingsFile(env: Readonly<Record<string, string | undefined>>): string {
  return join(agyHome(env), "settings.json");
}

type Change = { readonly outcome: TrustOutcome; readonly note?: string };

/** The file `path` points at (a profile's file may be a link to the user's own): replaced there, the link kept. */
function target(path: string): string {
  try { return lstatSync(path).isSymbolicLink() ? realpathSync(path) : path; } catch { return path; }
}

function readOrNull(path: string): string | null {
  try { return readFileSync(path, "utf8"); } catch (err) { if ((err as NodeJS.ErrnoException).code === "ENOENT") return null; throw err; }
}

/** Read, change, and replace `path` whole, unless it changed meanwhile (then again, a few times at most). `edit`
 *  answers the new text, or a Change saying why not. */
function rewrite(path: string, edit: (text: string | null) => string | Change): Change {
  const file = target(path);
  for (let i = 0; i < ATTEMPTS; i++) {
    const before = readOrNull(file);
    const next = edit(before);
    if (typeof next !== "string") return next;
    // Read once more right before the replace: the agent may be writing it now.
    if (readOrNull(file) !== before) continue;
    let mode = 0o600;
    try { mode = statSync(file).mode & 0o777; } catch { /* a new file */ }
    mkdirSync(dirname(file), { recursive: true });
    replaceFile(file, next, mode);
    return { outcome: "written" };
  }
  return { outcome: "skipped", note: `${file} kept changing; left alone` };
}

function replaceFile(file: string, text: string, mode = 0o600): void {
  const part = `${file}.agentswitch-${process.pid}-${Date.now()}.part`;
  writeFileSync(part, text, { mode });
  renameSync(part, file);
}

/** What Claude Code writes for a folder it has never seen (its own defaults), with the question answered. */
const CLAUDE_PROJECT = {
  allowedTools: [], mcpContextUris: [], mcpServers: {}, enabledMcpjsonServers: [], disabledMcpjsonServers: [],
  hasTrustDialogAccepted: false, hasClaudeMdExternalIncludesApproved: false, hasClaudeMdExternalIncludesWarningShown: false,
};

export function trustInClaude(path: string, keys: readonly string[]): Change {
  return rewrite(path, (text) => {
    let config: Record<string, unknown> = {};
    if (text !== null && text.trim() !== "") {
      try { config = JSON.parse(text) as Record<string, unknown>; } catch { return { outcome: "skipped", note: `${path} does not parse; left alone` }; }
      if (!config || typeof config !== "object" || Array.isArray(config)) return { outcome: "skipped", note: `${path} is not an object; left alone` };
    }
    const had = config.projects;
    const projects: Record<string, unknown> = had && typeof had === "object" && !Array.isArray(had) ? { ...(had as Record<string, unknown>) } : {};
    let changed = false;
    for (const key of keys) {
      const now = projects[key];
      const entry = now && typeof now === "object" && !Array.isArray(now) ? now as Record<string, unknown> : null;
      if (entry?.hasTrustDialogAccepted === true) continue;
      projects[key] = { ...(entry ?? CLAUDE_PROJECT), hasTrustDialogAccepted: true };
      changed = true;
    }
    if (!changed) return { outcome: "already" };
    return `${JSON.stringify({ ...config, projects }, null, 2)}\n`;
  });
}

/** `trustedWorkspaces` in Antigravity's settings.json: the folders it does not ask about, as absolute paths. A list
 *  that is something else, or a file that does not parse, is left alone. */
export function trustInAgy(path: string, keys: readonly string[]): Change {
  return rewrite(path, (text) => {
    let settings: Record<string, unknown> = {};
    if (text !== null && text.trim() !== "") {
      try { settings = JSON.parse(text) as Record<string, unknown>; } catch { return { outcome: "skipped", note: `${path} does not parse; left alone` }; }
      if (!settings || typeof settings !== "object" || Array.isArray(settings)) return { outcome: "skipped", note: `${path} is not an object; left alone` };
    }
    const had = settings.trustedWorkspaces;
    if (had !== undefined && !Array.isArray(had)) return { outcome: "skipped", note: `${path} keeps trustedWorkspaces some other way; left alone` };
    const list: unknown[] = [...(had ?? [])];
    // Each spelling of the folder: it looks its working folder up as it was given it (a link's own path where it
    // was started through one: seen), which is not always how the system resolves it.
    const missing = keys.filter((k) => !list.includes(k));
    if (!missing.length) return { outcome: "already" };
    list.push(...missing);
    return `${JSON.stringify({ ...settings, trustedWorkspaces: list }, null, 2)}\n`;
  });
}

/** TOML's basic string for a key (JSON's escapes are TOML's). */
const tomlKey = (s: string) => JSON.stringify(s);

const TOML_ESCAPES: Readonly<Record<string, string>> = { b: "\b", t: "\t", n: "\n", f: "\f", r: "\r", e: "\x1b", '"': '"', "\\": "\\" };

/** A dotted key at `at` in `text` (`projects."/a b".'c'`, bare parts too), each part as TOML reads it — escapes
 *  included, so `"\u9879"` is the same key as `"项"` — and where it ends; null where there is none. */
function tomlKeyAt(text: string, at: number): { readonly parts: string[]; readonly end: number } | null {
  const parts: string[] = [];
  let i = at;
  const blanks = () => { while (text[i] === " " || text[i] === "\t") i++; };
  blanks();
  for (;;) {
    if (text[i] === '"') {
      let out = "";
      for (i++; i < text.length && text[i] !== '"'; i++) {
        if (text[i] !== "\\") { out += text[i]; continue; }
        const e = text[++i] ?? "";
        const digits = e === "u" ? 4 : e === "U" ? 8 : e === "x" ? 2 : 0;
        if (digits) {
          const hex = text.slice(i + 1, i + 1 + digits);
          if (hex.length !== digits || !/^[0-9a-fA-F]+$/.test(hex)) return null;
          const point = parseInt(hex, 16);
          if (point > 0x10ffff) return null;
          out += String.fromCodePoint(point);
          i += digits;
        } else if (e in TOML_ESCAPES) out += TOML_ESCAPES[e];
        else return null;
      }
      if (i >= text.length) return null;
      parts.push(out);
      i++;
    } else if (text[i] === "'") {
      const close = text.indexOf("'", i + 1);
      if (close < 0) return null;
      parts.push(text.slice(i + 1, close));
      i = close + 1;
    } else {
      const bare = /^[A-Za-z0-9_-]+/.exec(text.slice(i));
      if (!bare) return null;
      parts.push(bare[0]);
      i += bare[0].length;
    }
    blanks();
    if (text[i] !== ".") return { parts, end: i };
    i++;
    blanks();
  }
}

/** What config.toml says under `projects`, line by line: each `[projects…]` header, and each key whose full path
 *  starts with `projects` (dotted at the top, or under a `[projects…]` header), with the table it was written in.
 *  null: something about `projects` this cannot read (a header it cannot take apart, `[[projects]]`), so it is left
 *  alone. Lines inside a multi-line string are passed over. (User #3444, 2026-12-16: a folder Codex already had in a
 *  form the old line match missed got a second `[projects."…"]`, and Codex — and ChatGPT's app — would not start.) */
type ProjectsLine = { readonly line: number; readonly path: readonly string[]; readonly table: readonly string[]; readonly header: boolean; readonly value?: string };

/** For each line, whether it starts inside a value rather than at a key or a header: in a multi-line string
 *  (`"""…"""`, `\'\'\'…\'\'\'`) or in an array or inline table spread over lines (Codex takes both; review #3485). Strings on
 *  one line, escapes and comments are taken into account (a `"""` or a `{` in a comment opens nothing; a header's own
 *  brackets are not counted). null: something is still open at the end of the file, which is then not read at all. */
function insideValues(lines: readonly string[]): boolean[] | null {
  const inside: boolean[] = [];
  let open: '"""' | "\'\'\'" | null = null;
  let depth = 0;
  for (const line of lines) {
    inside.push(open !== null || depth > 0);
    // A header: its brackets are not a value's.
    let i: number = open === null && depth === 0 && /^[ \t]*\[/.test(line) ? line.length : 0;
    while (i < line.length) {
      if (open) {
        if (open === '"""' && line[i] === "\\") { i += 2; continue; }
        if (line.startsWith(open, i)) {
          // Up to two more quotes right before the end are the string's own.
          let q = 3;
          while (q < 5 && line[i + q] === open[0]) q++;
          i += q;
          open = null;
          continue;
        }
        i++;
        continue;
      }
      const c = line[i]!;
      if (c === "#") break;
      if (line.startsWith('"""', i) || line.startsWith("\'\'\'", i)) { open = line.startsWith('"""', i) ? '"""' : "\'\'\'"; i += 3; continue; }
      if (c === '"' || c === "'") {
        let j = i + 1;
        while (j < line.length && line[j] !== c) j += c === '"' && line[j] === "\\" ? 2 : 1;
        i = j + 1;
        continue;
      }
      if (c === "{" || c === "[") depth++;
      else if (c === "}" || c === "]") { if (--depth < 0) return null; }
      i++;
    }
  }
  return open || depth ? null : inside;
}

function projectsIn(lines: readonly string[]): ProjectsLine[] | null {
  return tableLinesIn(lines, "projects");
}

function tableLinesIn(lines: readonly string[], rootTable: string): ProjectsLine[] | null {
  const inside = insideValues(lines);
  if (!inside) return null;
  const found: ProjectsLine[] = [];
  let table: readonly string[] = [];
  for (let n = 0; n < lines.length; n++) {
    if (inside[n]) continue;
    // A byte-order mark before the first line is not part of its key (the file is written back as it was).
    const raw = lines[n]!.replace(/\r$/, "");
    const text = n === 0 ? raw.replace(/^\uFEFF/, "") : raw;
    const head = /^[ \t]*\[/.exec(text);
    if (head) {
      const many = text[head[0].length] === "[";
      const key = tomlKeyAt(text, head[0].length + (many ? 1 : 0));
      const close = key ? text.slice(key.end).match(many ? /^\]\][ \t]*(?:#.*)?$/s : /^\][ \t]*(?:#.*)?$/s) : null;
      if (!key || !close) {
        if (text.includes(rootTable)) return null;
        table = ["\0unread"];
        continue;
      }
      if (key.parts[0] === rootTable && many) return null;
      table = many ? ["\0array", ...key.parts] : key.parts;
      if (key.parts[0] === rootTable) found.push({ line: n, path: key.parts, table, header: true });
      continue;
    }
    const key = tomlKeyAt(text, 0);
    const value = key ? /^[ \t]*=[ \t]*(.*)$/s.exec(text.slice(key.end)) : null;
    if (!key || !value) continue;
    const path = [...table, ...key.parts];
    if (path[0] === rootTable) found.push({ line: n, path, table, header: false, value: value[1]! });
  }
  return found;
}

/** The folder's `trust_level` in what `projectsIn` read, however its key was written: whether it says trusted; null: none. */
function levelOf(read: readonly ProjectsLine[], key: string): { readonly trusted: boolean } | null {
  const at = read.find((e) => !e.header && e.path.length === 3 && e.path[1] === key && e.path[2] === "trust_level");
  // The value itself, right after its `=`: a `= "trusted"` in a comment behind another value is not it (review #3469).
  return at ? { trusted: /^(["'])trusted\1[ \t]*(?:#.*)?$/s.test(at.value ?? "") } : null;
}

export function trustInCodex(path: string, keys: readonly string[]): Change {
  return rewrite(path, (text) => {
    const source = text ?? "";
    const lines = source.split("\n");
    // A file with Windows line ends keeps them in what is added.
    const end = /\r\n/.test(source) ? "\r" : "";
    let changed = false;
    for (const key of keys) {
      // Read again for each folder: what an earlier one added is in it.
      const read = projectsIn(lines);
      if (!read) return { outcome: "skipped", note: `${path} has a projects table this cannot read; left alone` };
      // Projects kept some other way (`projects = { … }`): a second definition of the same table would make the whole
      // file unreadable to Codex.
      if (read.some((e) => !e.header && e.path.length === 1)) return { outcome: "skipped", note: `${path} keeps projects inline; left alone` };
      const level = levelOf(read, key);
      if (level) {
        if (level.trusted) continue;
        // The user said no to this very folder in Codex: that stays.
        return { outcome: "skipped", note: `${key} is marked otherwise in ${path}; left as the user set it` };
      }
      // The folder's table made some other way than by its own header (`projects."<key>".x = …` at the top, or
      // `"<key>" = { … }` under `[projects]`): a header for it now would be its second definition.
      if (read.some((e) => !e.header && e.path[1] === key && e.table.length < 2)) {
        return { outcome: "skipped", note: `${path} keeps ${key} some other way; left alone` };
      }
      const header = read.find((e) => e.header && e.path.length === 2 && e.path[1] === key);
      if (header) {
        lines.splice(header.line + 1, 0, `trust_level = "trusted"${end}`);
        changed = true;
        continue;
      }
      // Appended after whatever is there, which is left as it is (only the file's last line break is reused).
      if (lines[lines.length - 1] === "") lines.pop();
      lines.push(...(lines.length ? [end] : []), `[projects.${tomlKey(key)}]${end}`, `trust_level = "trusted"${end}`, "");
      changed = true;
    }
    if (!changed) return { outcome: "already" };
    const out = lines.join("\n");
    return out.endsWith("\n") ? out : `${out}${end}\n`;
  });
}

/** Folders trusted once in AgentSwitch, for Grok (`<GROK_HOME or ~/.grok>/trusted_folders.toml`): uses the shared TOML
 *  table parser (`tableLinesIn(..., "folders")`) so headers with comments/spaces, quoted keys, and dotted keys with
 *  `trusted = false` are never bypassed or duplicated (#8244). */
export function trustInGrokFile(path: string, keys: readonly string[], now: number = Date.now()): Change {
  if (!existsSync(dirname(path))) return { outcome: "skipped" };
  return rewrite(path, (text) => {
    const source = text ?? "";
    const lines = source.split("\n");
    const end = /\r\n/.test(source) ? "\r" : "";
    const decidedAt = Math.floor(now / 1000);
    let changed = false;
    for (const key of keys) {
      const read = tableLinesIn(lines, "folders");
      if (!read) return { outcome: "skipped", note: `${path} has a folders table this cannot read; left alone` };
      if (read.some((e) => !e.header && e.path.length === 1)) return { outcome: "skipped", note: `${path} keeps folders inline; left alone` };
      const level = grokLevelOf(read, key);
      if (level) {
        if (level.trusted) continue;
        return { outcome: "skipped", note: `${key} is marked otherwise in ${path}; left as the user set it` };
      }
      if (read.some((e) => !e.header && e.path[1] === key && e.table.length < 2)) {
        return { outcome: "skipped", note: `${path} keeps ${key} some other way; left alone` };
      }
      const header = read.find((e) => e.header && e.path.length === 2 && e.path[1] === key);
      if (header) {
        const hasDecidedAt = read.some((e) => !e.header && e.path.length === 3 && e.path[1] === key && e.path[2] === "decided_at");
        lines.splice(header.line + 1, 0, `trusted = true${end}`, ...(hasDecidedAt ? [] : [`decided_at = ${decidedAt}${end}`]));
        changed = true;
        continue;
      }
      if (lines[lines.length - 1] === "") lines.pop();
      lines.push(...(lines.length ? [end] : []), `[folders.${tomlKey(key)}]${end}`, `trusted = true${end}`, `decided_at = ${decidedAt}${end}`, "");
      changed = true;
    }
    if (!changed) return { outcome: "already" };
    const out = lines.join("\n");
    return out.endsWith("\n") ? out : `${out}${end}\n`;
  });
}

/** Convenience wrapper used by `grokHooks.ts` and tests. */
export function trustInGrok(home: string, keys: readonly string[], now: number = Date.now()): TrustOutcome {
  try { return trustInGrokFile(join(home, "trusted_folders.toml"), keys, now).outcome; } catch { return "skipped"; }
}

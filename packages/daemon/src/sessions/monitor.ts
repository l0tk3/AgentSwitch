/** Watching the Mac's coding sessions (docs/control-v0.md §3): newest first across Claude Code, Codex, OpenCode, pi,
 *  Grok and Antigravity, each file parsed again only when it changed. Sessions that ran in a temporary folder or in AgentSwitch's own data
 *  directory are left out (probes, tests, AgentSwitch's executors). Read-only, except `remove`: the user deleting a
 *  session's record (docs/terminal-v0.md §5). */

import { canonicalFolder, folderNames, type ShownFolders } from "./shownFolders.js";
import { keptDiskSpelling } from "../core/paths.js";
import { RATE_LIMIT_PROBE_PROMPT } from "../core/probes.js";
import { existsSync, readdirSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { claudeFacts, claudeMessages } from "./claude.js";
import { codexFacts, codexMessages, codexProviderOf, codexThreadName, codexThreadNames } from "./codex.js";
import { GROK_RECORD, grokChildren, grokFacts, grokHome, grokMessages } from "./grok.js";
import { agyDelete, agyFacts, agyHome, agyMessagesIn, agyReadableTranscript, agySessions, agyTranscript } from "./agy.js";
import { openCodeFacts, openCodeMessages, openCodeRevision, openCodeSessions, type OpenCodeDelete } from "./opencode.js";
import { piFacts, piMessages } from "./pi.js";
import type { KeptPictures } from "./pictures.js";
import { MAX_RECORD_LIMIT, readChanges, readImage, readRecord, readStep, readStepImage, recordFromMessages, type FileDiff, type RecordImage, type SessionRecord, type StepDetail } from "./record.js";
import { agySubagents, claudeSubagents, CODEX_ACTIVE_SCAN_MS, codexSubagents, grokSubagents, openCodeSubagents, SUBAGENT_ID, type ResolvedSubagent, type SubagentActivity, type SubagentSummary } from "./subagents.js";
import { ACTIVE_MS, MESSAGE_CHARS, oneLine, TITLE_CHARS, type SessionHarness, type SessionMessage, type SessionMode, type SessionSummary } from "./types.js";

export type SessionSources = {
  readonly claudeProfileProjects?: () => readonly string[];
  readonly claudeProjects: string;   // ~/.claude/projects
  readonly codexSessions: string;    // ~/.codex/sessions
  /** The `sessions` folders of the Codex profiles that keep their own (docs/profiles-v0.md, isolated ones). */
  readonly codexProfileSessions?: () => readonly string[];
  readonly opencodeDb: string;       // ~/.local/share/opencode/opencode.db
  /** ~/.pi/agent/sessions; absent: pi's sessions are not read. */
  readonly piSessions?: string;
  /** ~/.grok/sessions; absent: Grok's sessions are not read. */
  readonly grokSessions?: string;
  /** The `sessions` folders of the Grok profiles that keep their own (docs/profiles-v0.md §6.3). */
  readonly grokProfileSessions?: () => readonly string[];
  /** ~/.gemini/antigravity-cli; absent: Antigravity's conversations are not read. */
  readonly agyHome?: string;
  /** Deleting an OpenCode session (its own command); absent: OpenCode's sessions cannot be deleted here. */
  readonly openCodeDelete?: OpenCodeDelete;
  /** Folders whose sessions are not the user's own (prefix match). */
  readonly excluded: readonly string[];
  /** Newest files looked at per harness, after our own and temporary folders are left out (tests set it low). */
  readonly scanFiles?: number;
  /** Session ids AgentSwitch's executors created (they may share the user's store, as OpenCode does). */
  readonly ownIds?: () => ReadonlySet<string>;
  /** Folders decided at run time whose sessions are AgentSwitch's (the default work folder). */
  readonly ownFolders?: () => readonly string[];
  /** The title a session's agent gave it while it ran in a terminal here (sessions/titles.ts); null: none known. */
  readonly agentTitle?: (harness: SessionHarness, id: string) => string | null;
  readonly customTitle?: (harness: SessionHarness, id: string) => string | null;
  /** The session ran in a terminal the user started here: it is listed whatever its folder — a temporary one too.
   *  Sessions in `/tmp` and the like are left out as probes' and executors'; one the user began there in AgentSwitch
   *  was on the list only while its terminal ran, and gone after a restart (2026-11-11, user: 我在agentswitch里在/tmp
   *  开的session为什么重新启动agentswitch之后就没了). */
  readonly ranHere?: (harness: SessionHarness, id: string) => boolean;
  /** The folders the user says are shown, and the ones they say are hidden (sessions/shownFolders.ts): what they say
   *  comes before what is left out by itself. */
  readonly folders?: () => ShownFolders;
  /** Copies of the pictures a Codex record names only by their file's place (sessions/pictures.ts); absent: a
   *  picture is shown while its file is there, and no longer. */
  readonly pictures?: KeptPictures;
};

export function defaultSessionSources(dataHome: string, env: NodeJS.ProcessEnv = process.env): SessionSources {
  const home = env.HOME ?? ".";
  return {
    claudeProjects: join(home, ".claude", "projects"),
    codexSessions: join(home, ".codex", "sessions"),
    opencodeDb: join(env.XDG_DATA_HOME ?? join(home, ".local", "share"), "opencode", "opencode.db"),
    piSessions: join(piAgentDir(env), "sessions"),
    grokSessions: join(grokHome(env) ?? join(home, ".grok"), "sessions"),
    agyHome: agyHome(env),
    excluded: [tmpdir(), "/tmp/", "/private/tmp/", "/private/var/folders/", "/var/folders/", dataHome],
  };
}

/** Files the list looks at: the newest by modification time, at most this many per harness. */
const SCAN_FILES = 400;
const MAX_AGE_MS = 90 * 24 * 3600_000;

/** `born`: when the file was made (the session began). */
type FileRef = { readonly path: string; readonly mtime: number; readonly size: number; readonly born: number };
type Cached = { readonly mtime: number; readonly size: number; readonly summary: SessionSummary | null };

export class SessionMonitor {
  private readonly cache = new Map<string, Cached>();
  /** Where each listed Claude / Codex session lives, for opening one. */
  private readonly files = new Map<string, string>();

  private readonly spelled = new Map<string, string>();

  constructor(private readonly sources: SessionSources, private readonly now: () => number = Date.now) {}

  /** The Mac's sessions, newest first: each agent's newest `SCAN_FILES` records of the last 90 days, less those left
   *  out (scratch folders, our own executors', untitled, probes); `limit` keeps the first so many. */
  list(limit = Infinity): SessionSummary[] {
    const now = this.now();
    const said = this.sources.folders?.() ?? { shown: [], hidden: [] };
    const within = (cwd: string, roots: readonly string[]): boolean => {
      if (!roots.length || !cwd) return false;
      const at = this.canon(cwd);
      return roots.some((root) => at === root || at.startsWith(root === "/" ? "/" : `${root}/`));
    };
    const shown = said.shown.map((f) => this.canon(f)), hidden = said.hidden.map((f) => this.canon(f));
    const excluded = this.excludedRoots();
    const excludedKeys = excluded.map(claudeKey);
    const isExcluded = (cwd: string): boolean => !cwd || excluded.some((root) => cwd === root || cwd.startsWith(`${root}/`));
    const isExcludedKey = (dir: string): boolean => excludedKeys.some((key) => dir === key || dir.startsWith(`${key}-`));
    // Claude Code keeps a folder's records under the folder's name: a folder the user shows is read whole, beside the
    // newest of everything else — an old session in it is not crowded out by the rest.
    const shownKeys = said.shown.flatMap(folderNames).map(claudeKey);
    const shownDir = (dir: string): boolean => shownKeys.some((key) => dir === key || dir.startsWith(`${key}-`));
    const claude = [this.sources.claudeProjects, ...(this.sources.claudeProfileProjects?.() ?? [])].flatMap((root) => jsonlFiles(root, 1, now, this.scanFiles, (dir) => root === this.sources.claudeProjects && isExcludedKey(dir) && !shownDir(dir), (id) => this.sources.ranHere?.("claude-code", id) ?? false));
    const forced = shownKeys.length ? jsonlFiles(this.sources.claudeProjects, 1, now, SHOWN_FILES, (dir) => !shownDir(dir)) : [];
    const have = new Set(claude.map((r) => r.path));
    const codexRoots = this.codexRoots();
    const fromFiles = [
      ...this.scan([...claude, ...forced.filter((r) => !have.has(r.path))], "claude-code", now),
      ...this.codexThreads(codexRoots.flatMap((root) => jsonlFiles(root, 3, now, this.scanFiles)), now),
      ...(this.sources.piSessions ? this.scan(jsonlFiles(this.sources.piSessions, 1, now, this.scanFiles), "pi", now) : []),
      // Grok: a folder a session, two below its sessions folder; the conversation in it stands for the session. The
      // Mac's own folder, and those of the profiles that keep their own (§6.3).
      ...this.grokRoots().flatMap((root) => this.scan(jsonlFiles(root, 2, now, this.scanFiles, () => false, () => false, GROK_RECORD), "grok", now)),
    ];
    // OpenCode's title is its own, kept in its own store: nothing of ours stands in for it.
    const opencode = openCodeSessions(this.sources.opencodeDb, this.scanFiles).map((s) => this.summary("opencode", { ...s, named: true }, now));
    // Antigravity's conversations are listed in its own index, each with the title it gave it; what was said is in a
    // transcript of its own, which stands for the conversation where a file is asked for.
    const agy = this.sources.agyHome ? agySessions(this.sources.agyHome, this.scanFiles).map((s) => {
      this.files.set(`agy:${s.id}`, agyReadableTranscript(agyTranscript(this.sources.agyHome!, s.id)));
      return this.summary("agy", { ...s, named: true }, now);
    }) : [];
    const own = this.sources.ownIds?.() ?? new Set<string>();
    const kept = [...fromFiles, ...opencode, ...agy]
      .filter((s): s is SessionSummary => s !== null && !within(s.cwd, hidden) && (!isExcluded(s.cwd) || within(s.cwd, shown) || (this.sources.ranHere?.(s.harness, s.id) ?? false)) && !own.has(s.id) && !!(s.title || s.lastText) && s.title !== RATE_LIMIT_PROBE_PROMPT)
      .sort((a, b) => b.updatedAt - a.updatedAt)
      .slice(0, limit);
    // Load each Codex root's title map at most once per list() call instead of re-reading profiles.json & statSync per row (#6374 #1).
    let codexTitleMaps: readonly ReadonlyMap<string, string>[] | null = null;
    const titleMaps = (): readonly ReadonlyMap<string, string>[] => {
      if (!codexTitleMaps) codexTitleMaps = codexRoots.map((root) => codexThreadNames(dirname(root)));
      return codexTitleMaps;
    };
    return kept.map((s) => this.titled(s, s.harness === "codex" && !s.named ? titleMaps() : undefined));
  }

  /** `s` by the title its agent gave it, where the user gave it no name in the agent and one is known. Read each time
   *  the list is: the title changes while the record's file does not. */
  private titled(s: SessionSummary, codexTitleMaps?: readonly ReadonlyMap<string, string>[]): SessionSummary {
    const custom = this.sources.customTitle?.(s.harness, s.id);
    if (custom) return { ...s, title: oneLine(custom, TITLE_CHARS) };
    if (s.named) return s;
    // Codex's own name for the thread, kept beside its sessions and not in the record.
    // Codex's own name for the thread, kept in the home its record is in (a profile's own, or the Mac's).
    let named: string | null = null;
    if (s.harness === "codex") {
      if (codexTitleMaps) {
        for (const m of codexTitleMaps) { const hit = m.get(s.id); if (hit) { named = hit; break; } }
      } else {
        named = this.codexRoots().map((root) => codexThreadName(dirname(root), s.id)).find((name) => name) ?? null;
      }
    }
    if (named) return { ...s, title: oneLine(named, TITLE_CHARS), named: true };
    const given = this.sources.agentTitle?.(s.harness, s.id);
    return given ? { ...s, title: oneLine(given, TITLE_CHARS) } : s;
  }

  /** Codex's threads, one each. A long thread is kept in pages (Codex 0.162: `rollout-…-<thread>_<page>.jsonl`, each
   *  from where the one before ended, the same thread's id in each), which read as so many sessions of the same id —
   *  four of one thread in the list, the record and its deletion on its first page alone (2026-10-24). It is listed
   *  once: what was asked first from its earliest page, all the rest from its newest, which is the file read. */
  private codexThreads(refs: FileRef[], now: number): (SessionSummary | null)[] {
    const summaries = this.scan(refs, "codex", now);
    const by = new Map<string, { newest: SessionSummary; newestPath: string; first: SessionSummary }>();
    summaries.forEach((summary, i) => {
      if (!summary) return;
      const path = refs[i]!.path;
      const had = by.get(summary.id);
      if (!had) { by.set(summary.id, { newest: summary, newestPath: path, first: summary }); return; }
      if (summary.updatedAt > had.newest.updatedAt) { had.newest = summary; had.newestPath = path; }
      if (summary.startedAt < had.first.startedAt) had.first = summary;
    });
    return [...by.values()].map(({ newest, newestPath, first }) => {
      this.files.set(`codex:${newest.id}`, newestPath);
      return first === newest ? newest : { ...newest, title: first.title || newest.title, startedAt: first.startedAt };
    });
  }

  /** The model provider a Codex thread went on with last (its newest page's `thread_settings_applied`, else what it
   *  began with); null when it is not found or says none. A thread that ran under a profile that pays by a key says
   *  AgentSwitch's own (`agentswitch`), which only a terminal of that kind defines (terminals/launch.ts). */
  codexProvider(id: string): string | null {
    const path = this.locate("codex", id);
    if (!path) return null;
    try { return codexProviderOf(path); } catch { return null; }
  }

  /** Where a listed session is kept: its file (Claude Code, Codex, pi; Grok's conversation in its folder) or OpenCode's
   *  database; null for one not listed. */
  source(harness: SessionHarness, id: string): string | null {
    return harness === "opencode" ? this.sources.opencodeDb : this.files.get(`${harness}:${id}`) ?? null;
  }

  /** True when Codex session `id` lives under the Mac's default Codex sessions folder (not an isolated profile's). */
  isDefaultCodexSession(id: string): boolean {
    const path = this.files.get(`codex:${id}`) ?? this.locate("codex", id);
    if (!path) return false;
    const at = this.canon(path);
    const root = this.canon(this.sources.codexSessions);
    return at === root || at.startsWith(root === "/" ? "/" : `${root}/`);
  }

  /** The Mac's default Codex home (`dirname(codexSessions)`), pinned for ChatGPT handoff (#7312, #7313). */
  defaultCodexHome(): string {
    return dirname(this.sources.codexSessions);
  }

  /** A listed session by its agent and id, wherever it falls in the list; null for one not listed. */
  find(harness: SessionHarness, id: string): SessionSummary | null {
    return this.list().find((s) => s.harness === harness && s.id === id) ?? null;
  }

  /** `chars`: how much of a message is kept (`MESSAGE_CHARS`, with a note of its length); Infinity keeps it whole. */
  read(harness: SessionHarness, id: string, limit = 80, chars = MESSAGE_CHARS): { session: SessionSummary; messages: SessionMessage[] } | null {
    const session = this.find(harness, id);
    if (!session) return null;
    // A record's notes (how a turn ended) are the record's: the messages are what was said, as before.
    const said = (messages: SessionMessage[]) => messages.filter((m) => m.role !== "note");
    if (harness === "opencode") { const messages = openCodeMessages(this.sources.opencodeDb, id, limit, chars); return messages && { session, messages: said(messages) }; }
    const path = this.files.get(`${harness}:${id}`);
    if (!path) return null;
    return { session, messages: said(messagesOf(harness, path, limit, chars)) };
  }

  /** A session's record for the simple view (docs/simple-view-v0.md §2): Claude Code's and Codex's from their files,
   *  step by step; the others' (and an older Codex rollout's) from the coarse messages, one line per tool. */
  record(harness: SessionHarness, id: string, o: { limit?: number; before?: number } = {}, ours = false): { session: SessionSummary; record: SessionRecord } | null {
    const found = this.open(harness, id, ours);
    if (!found) return null;
    const { session, path } = found;
    if (path && (harness === "claude-code" || harness === "codex" || ((harness === "agy" || harness === "grok") && existsSync(path)))) {
      const record = readRecord(harness, path, { ...o, cwd: session.cwd });
      if (record) return { session, record };
    }
    // Whole: the record keeps TEXT_CHARS of each, as the step-by-step reader does. Clipped at MESSAGE_CHARS, an
    // answer of OpenCode's or pi's ended in "…（共 2822 字）" with no way to read the rest (2026-10-14, user: what is this).
    // From the file that was opened, which a terminal of ours has though the list leaves its session out (a scratch
    // folder, nothing said yet): read through the list alone, such a terminal's simple view had no record (pi's and
    // Grok's; found with scripts/grok_terminal_probe.ts, 2026-11-11). OpenCode's are all in its one database.
    const messages = harness === "opencode" ? openCodeMessages(this.sources.opencodeDb, id, MAX_RECORD_LIMIT, Infinity) : path ? messagesOf(harness, path, MAX_RECORD_LIMIT, Infinity) : null;
    const rev = harness === "opencode" ? (openCodeRevision(this.sources.opencodeDb, id) ?? `u${session.updatedAt.toString(36)}`) : `u${session.updatedAt.toString(36)}`;
    return messages ? { session, record: recordFromMessages(messages, rev) } : null;
  }

  /** Lightweight indexed revision string for one OpenCode session (`watchRecord` SSE polling, `#6398`). */
  openCodeRev(id: string): string | null {
    return SESSION_ID.test(id) ? openCodeRevision(this.sources.opencodeDb, id) : null;
  }

  /** One step of a run of work, whole: its command as written and all it printed. */
  step(harness: SessionHarness, id: string, work: string, n: number, ours = false): StepDetail | null {
    const found = this.open(harness, id, ours);
    if (!found?.path || (harness !== "claude-code" && harness !== "codex" && harness !== "agy" && harness !== "grok")) return null;
    try { return readStep(harness, found.path, { work, n, cwd: found.session.cwd }); } catch { return null; }
  }

  /** A picture a step brought back: the `k`-th of the `n`-th step of the run of work `work`. */
  stepImage(harness: SessionHarness, id: string, work: string, n: number, k: number, ours = false): RecordImage | null {
    const found = this.open(harness, id, ours);
    if (!found?.path || (harness !== "claude-code" && harness !== "codex" && harness !== "agy" && harness !== "grok")) return null;
    try { return readStepImage(harness, found.path, { work, n, k, cwd: found.session.cwd }, this.sources.pictures?.seen); } catch { return null; }
  }

  /** A picture the user sent with a message of the session: the `n`-th of the record's item `item`. */
  image(harness: SessionHarness, id: string, item: string, n: number, ours = false): RecordImage | null {
    const found = this.open(harness, id, ours);
    if (!found?.path || (harness !== "claude-code" && harness !== "codex" && harness !== "grok")) return null;
    try { return readImage(harness, found.path, item, n, this.sources.pictures?.sent); } catch { return null; }
  }

  /** All sub-agents (direct and nested descendants) of session `(:harness, :id)` found on disk (#5887). Null when the
   *  parent session itself does not exist or is not accessible. */
  subagents(harness: SessionHarness, id: string, ours = false, parentBusy = false): SubagentSummary[] | null {
    const resolved = this.resolveSubagents(harness, id, ours, parentBusy);
    return resolved ? resolved.map((r) => r.info) : null;
  }

  /** Currently running sub-agents inferred from disk for harnesses without push subagent hooks (Codex, Antigravity),
   *  fed into `TerminalHost` so the sidebar tree and bottom live bar show them while busy (#5887). */
  activeSubagents(harness: SessionHarness, id: string): readonly { readonly id: string; readonly type: string; readonly name: string; readonly activity: SubagentActivity | null; readonly since: number }[] {
    if (harness !== "codex" && harness !== "agy") return [];
    const resolved = this.resolveSubagents(harness, id, true, true, CODEX_ACTIVE_SCAN_MS, 1_000);
    if (!resolved) return [];
    return resolved
      .filter((r) => r.info.status === "running")
      .map((r) => ({ id: r.info.id, type: r.info.type, name: r.info.name, activity: r.info.activity ?? null, since: r.info.startedAt }));
  }

  /** One sub-agent's full Simple View record (`SessionRecord`), strictly scoped to verified descendants of `parentId`. */
  subagentRecord(harness: SessionHarness, id: string, subId: string, o: { limit?: number; before?: number } = {}, ours = false, parentBusy = false): { subagent: SubagentSummary; record: SessionRecord } | null {
    const hit = this.findSubagent(harness, id, subId, ours, parentBusy);
    if (!hit) return null;
    const { info, path, cwd } = hit;
    if (path && (harness === "claude-code" || harness === "codex" || ((harness === "agy" || harness === "grok") && existsSync(path)))) {
      const record = readRecord(harness, path, { ...o, cwd, includeSidechain: harness === "claude-code" });
      if (record) return { subagent: info, record };
    }
    const messages = harness === "opencode" ? openCodeMessages(this.sources.opencodeDb, subId, MAX_RECORD_LIMIT, Infinity) : path ? messagesOf(harness, path, MAX_RECORD_LIMIT, Infinity) : null;
    if (!messages) return { subagent: info, record: { items: [], more: false, cursor: 0, rev: `u${info.updatedAt.toString(36)}`, plan: [], usage: null, mode: null } };
    return { subagent: info, record: recordFromMessages(messages, `u${info.updatedAt.toString(36)}`) };
  }

  /** One expanded step of a sub-agent's record, strictly scoped to verified descendants of `parentId`. */
  subagentStep(harness: SessionHarness, id: string, subId: string, work: string, n: number, ours = false): StepDetail | null {
    const hit = this.findSubagent(harness, id, subId, ours, false);
    if (!hit?.path || (harness !== "claude-code" && harness !== "codex" && harness !== "agy" && harness !== "grok")) return null;
    try { return readStep(harness, hit.path, { work, n, cwd: hit.cwd, includeSidechain: harness === "claude-code" }); } catch { return null; }
  }

  /** File diffs changed by a sub-agent, strictly scoped to verified descendants of `parentId`. */
  subagentChanges(harness: SessionHarness, id: string, subId: string, work?: string, ours = false): FileDiff[] | null {
    const hit = this.findSubagent(harness, id, subId, ours, false);
    if (!hit?.path || (harness !== "claude-code" && harness !== "codex" && harness !== "grok")) return null;
    try { return readChanges(harness, hit.path, { ...(work !== undefined ? { work } : {}), cwd: hit.cwd, includeSidechain: harness === "claude-code" }); } catch { return null; }
  }

  private findSubagent(harness: SessionHarness, id: string, subId: string, ours: boolean, parentBusy: boolean): ResolvedSubagent | null {
    if (!SUBAGENT_ID.test(subId)) return null;
    const all = this.resolveSubagents(harness, id, ours, parentBusy);
    return all?.find((r) => r.info.id === subId) ?? null;
  }

  private resolveSubagents(harness: SessionHarness, id: string, ours: boolean, parentBusy: boolean, codexMaxAgeMs?: number, codexShareTtlMs = 0): ResolvedSubagent[] | null {
    if (!SESSION_ID.test(id)) return null;
    const found = this.open(harness, id, ours, true);
    if (!found) return null;
    const { session, path } = found;
    const now = this.now();
    if (harness === "claude-code") return path ? claudeSubagents(path, id, session.cwd) : [];
    if (harness === "codex") return codexSubagents(this.codexRoots(), id, session.cwd, now, parentBusy, codexMaxAgeMs, codexShareTtlMs);
    if (harness === "agy") return this.sources.agyHome ? agySubagents(this.sources.agyHome, id, session.cwd, now, parentBusy) : [];
    if (harness === "opencode") return openCodeSubagents(this.sources.opencodeDb, id, session.cwd, now, parentBusy);
    if (harness === "grok") return path ? grokSubagents(path, this.grokRoots(), id, session.cwd, now, parentBusy) : [];
    return [];
  }

  /** A session and where it is kept. `ours`: it is the session of a terminal of ours, read wherever it runs — the list
   *  leaves out scratch folders (a terminal started under /tmp) and sessions with nothing said yet, and such a
   *  terminal's simple view had no record to show (found with a live probe, 2026-10-07). Anyone else's unlisted session
   *  stays unreadable by its id. When `fast` is true (active subagent discovery, which only needs cwd/path and not full
   *  multi-page Codex summary merging), locate the owned session directly without scanning every harness via `list()`
   *  (`#6374` #1, `#6436`). */
  private open(harness: SessionHarness, id: string, ours: boolean, fast = false): { session: SessionSummary; path: string | undefined } | null {
    if (fast && ours) {
      const direct = this.openOwned(harness, id, false);
      if (direct) return direct;
    }
    const listed = this.find(harness, id);
    if (listed) return { session: listed, path: this.files.get(`${harness}:${id}`) };
    if (!ours) return null;
    return this.openOwned(harness, id, !fast);
  }

  private openOwned(harness: SessionHarness, id: string, withTitle: boolean): { session: SessionSummary; path: string | undefined } | null {
    if (!SESSION_ID.test(id)) return null;
    if (harness === "opencode") {
      const facts = openCodeFacts(this.sources.opencodeDb, id);
      if (!facts) return null;
      const summary = this.summary("opencode", { ...facts, named: true }, this.now());
      return { session: withTitle ? this.titled(summary) : summary, path: undefined };
    }
    const path = this.locate(harness, id);
    if (!path) return null;
    try {
      const st = statSync(path);
      if (harness === "codex") this.sources.pictures?.noticed(path, st.size, st.mtimeMs);
      if (harness === "agy") {
        const facts = this.sources.agyHome ? agyFacts(this.sources.agyHome, id) : null;
        if (!facts) return null;
        const summary = this.summary(harness, { startedAt: st.birthtimeMs || st.ctimeMs, ...facts, named: true }, this.now());
        return { session: withTitle ? this.titled(summary) : summary, path };
      }
      const hit = this.cache.get(path);
      if (hit && hit.mtime === st.mtimeMs && hit.size === st.size && hit.summary) {
        const fresh = { ...hit.summary, active: this.now() - hit.summary.updatedAt < ACTIVE_MS };
        return { session: withTitle ? this.titled(fresh) : fresh, path };
      }
      const facts = factsOf(harness, path, st.mtimeMs);
      if (!facts) return null;
      const summary = this.summary(harness, { startedAt: st.birthtimeMs || st.ctimeMs, ...facts }, this.now());
      this.cache.set(path, { mtime: st.mtimeMs, size: st.size, summary });
      return { session: withTitle ? this.titled(summary) : summary, path };
    } catch { return null; }
  }

  /** Where the session of a terminal of ours is kept, listed or not: its file as the list knows it, else looked for by
   *  its id (Claude Code's `<project>/<id>.jsonl`, Codex's `rollout-…-<id>.jsonl`, pi's `<time>_<id>.jsonl`, Grok's
   *  `<folder>/<id>/updates.jsonl`). Null for OpenCode (one database for all) and for a session with no file yet. */
  /** Where Codex's records are: the Mac's own `sessions`, and those of the profiles that keep their own. */
  private codexRoots(): string[] {
    return [this.sources.codexSessions, ...(this.sources.codexProfileSessions?.() ?? [])];
  }

  /** Where Grok's records are: the Mac's own `sessions` (when read), and those of the profiles that keep their own. */
  private grokRoots(): string[] {
    return [...(this.sources.grokSessions ? [this.sources.grokSessions] : []), ...(this.sources.grokProfileSessions?.() ?? [])];
  }

  locate(harness: SessionHarness, id: string): string | null {
    if (harness === "opencode" || !SESSION_ID.test(id)) return null;
    const key = `${harness}:${id}`;
    const known = this.files.get(key);
    if (known && existsSync(known)) {
      if (harness === "agy") {
        const upgraded = agyReadableTranscript(known);
        if (upgraded !== known) this.files.set(key, upgraded);
        return upgraded;
      }
      return known;
    }
    let found: string | null = null;
    // A Codex thread in pages: the newest page.
    let foundAt = -1;
    if (harness === "claude-code") {
      for (const root of [this.sources.claudeProjects, ...(this.sources.claudeProfileProjects?.() ?? [])]) for (const dir of safeDirs(root)) {
        const file = join(root, dir, `${id}.jsonl`);
        if (existsSync(file)) { found = file; break; }
      }
    } else if (harness === "codex") {
      const walk = (dir: string, left: number) => {
        for (const name of safeDirs(dir, true)) {
          const path = join(dir, name);
          if (left > 0) walk(path, left - 1);
          else if (codexFileOf(name, id)) {
            const at = (() => { try { return statSync(path).mtimeMs; } catch { return -1; } })();
            if (at > foundAt) { found = path; foundAt = at; }
          }
        }
      };
      for (const root of this.codexRoots()) walk(root, 3);
    } else if (harness === "grok") {
      for (const root of this.grokRoots()) for (const dir of safeDirs(root)) {
        const file = join(root, dir, id, GROK_RECORD);
        if (existsSync(file)) { found = file; break; }
      }
    } else if (harness === "agy") {
      // Its transcript, preferring the untruncated companion file once written (#6290).
      const file = this.sources.agyHome ? agyReadableTranscript(agyTranscript(this.sources.agyHome, id)) : "";
      if (file && existsSync(file)) found = file;
    } else if (harness === "pi" && this.sources.piSessions) {
      for (const dir of safeDirs(this.sources.piSessions)) {
        const name = safeDirs(join(this.sources.piSessions, dir), true).find((n) => n.endsWith(`_${id}.jsonl`));
        if (name) { found = join(this.sources.piSessions, dir, name); break; }
      }
    }
    if (found) this.files.set(key, found);
    return found;
  }

  /** Every Codex record looked at for the picture files it names, and the copies tidied: what the list does as it is
   *  read, for the hours no screen reads it (a pasted picture's file lasts about three days). */
  keepPictures(): void {
    const pictures = this.sources.pictures;
    if (!pictures) return;
    for (const root of this.codexRoots()) for (const ref of jsonlFiles(root, 3, this.now(), this.scanFiles)) pictures.noticed(ref.path, ref.size, ref.mtime);
    pictures.tidy();
  }

  /** The picture files in `dir` are kept now: the folder is about to go (a terminal's attached files, which Codex's
   *  record names by their place). */
  /** False when a picture there that should have been kept could not be (the folder had better stay). */
  keepPicturesIn(dir: string): boolean {
    return (this.sources.pictures?.keepIn(dir).failed ?? 0) === 0;
  }

  /** The copies of those pictures, if any are kept (Settings › Storage): their folder as it really is (null when it is
   *  not one of its own), and all of them gone. */
  get keptPictures(): { folder(): string | null; clear(): { bytes: number; items: number } } | undefined {
    const pictures = this.sources.pictures;
    return pictures ? { folder: () => pictures.folder(), clear: () => pictures.clear() } : undefined;
  }

  /** What a session changed, file by file: in one run of work, else in its last turn. Null when it is not listed, the
   *  run is not there, or the agent's record carries no changes (OpenCode, pi). */
  changes(harness: SessionHarness, id: string, work?: string, ours = false): FileDiff[] | null {
    const found = this.open(harness, id, ours);
    if (!found?.path || (harness !== "claude-code" && harness !== "codex" && harness !== "grok")) return null;
    return readChanges(harness, found.path, { ...(work !== undefined ? { work } : {}), cwd: found.session.cwd });
  }

  private scan(refs: FileRef[], harness: "claude-code" | "codex" | "pi" | "grok", now: number): (SessionSummary | null)[] {
    return refs.map((ref) => {
      // Codex names a picture by its file's place: what the record grew by is read for them while they are there.
      if (harness === "codex") this.sources.pictures?.noticed(ref.path, ref.size, ref.mtime);
      const hit = this.cache.get(ref.path);
      if (hit && hit.mtime === ref.mtime && hit.size === ref.size) return hit.summary && { ...hit.summary, active: now - hit.summary.updatedAt < ACTIVE_MS };
      let summary: SessionSummary | null = null;
      try {
        const facts = factsOf(harness, ref.path, ref.mtime);
        // When it began: what the record says (pi, Grok), else when its file was made.
        summary = facts ? this.summary(harness, { startedAt: ref.born, ...facts }, now) : null;
      } catch { summary = null; }
      this.cache.set(ref.path, { mtime: ref.mtime, size: ref.size, summary });
      if (summary) this.files.set(`${harness}:${summary.id}`, ref.path);
      return summary;
    });
  }

  private summary(harness: SessionHarness, f: { id: string; cwd: string; title: string; named?: true; lastText: string; updatedAt: number; startedAt?: number; origin?: string; branch?: string; model?: string; mode?: SessionMode; forkedFrom?: string }, now: number): SessionSummary {
    return {
      // The folder as the disk spells it: a session recorded in `~/x/pi` is with the ones in `~/x/Pi`.
      harness, id: f.id, cwd: keptDiskSpelling(f.cwd, now), title: oneLine(f.title, TITLE_CHARS), ...(f.named ? { named: true as const } : {}), lastText: oneLine(f.lastText, TITLE_CHARS),
      // Whole milliseconds: a file's mtime has a fraction, which a client reading an integer may refuse.
      updatedAt: Math.round(f.updatedAt),
      startedAt: Math.round(Math.min(f.startedAt || f.updatedAt, f.updatedAt)),
      active: now - f.updatedAt < ACTIVE_MS, ...(f.origin ? { origin: f.origin } : {}), ...(f.branch ? { branch: f.branch } : {}), ...(f.model ? { model: f.model } : {}),
      ...(f.mode ? { mode: f.mode } : {}), ...(f.forkedFrom ? { forkedFrom: f.forkedFrom } : {}),
    };
  }

  private get scanFiles(): number { return this.sources.scanFiles ?? SCAN_FILES; }

  /** Deletes the agent's own record of a session (docs/terminal-v0.md §5, the user's own management): Claude Code's
   *  `<project>/<id>.jsonl`, Codex's `rollout-…-<id>.jsonl`, pi's `<time>_<id>.jsonl`; Grok's folder for the session
   *  (`<folder>/<id>/`, which holds that session and nothing else) and those of the sub-agents it sent off; OpenCode's
   *  through its own command (its database, the session's children with it). Nothing else is touched. The file the list read comes
   *  first (it may sit where the id alone does not say); one that cannot be removed is reported, not thrown, so what did
   *  go is still known. */
  async remove(harness: SessionHarness, id: string): Promise<{ removed: string[]; failed: string[] }> {
    const removed: string[] = [], failed: string[] = [];
    if (!SESSION_ID.test(id)) return { removed, failed };
    if (harness === "opencode") {
      const record = `${this.sources.opencodeDb}#${id}`;
      if (!this.sources.openCodeDelete) return { removed, failed: [record] };
      try { if (await this.sources.openCodeDelete(id)) removed.push(record); } catch { failed.push(record); }
      return { removed, failed };
    }
    if (harness === "agy") {
      // The conversation's own file, its folder of artefacts and transcript (sessions/agy.ts); its row in the
      // program's index stays, and the list passes over it.
      const home = this.sources.agyHome;
      const record = home ? join(home, "conversations", `${id}.db`) : `agy#${id}`;
      try { if (home && agyDelete(home, id)) removed.push(record); } catch { failed.push(record); }
      if (removed.length) this.files.delete(`${harness}:${id}`);
      return { removed, failed };
    }
    const drop = (file: string) => {
      if (removed.includes(file) || failed.includes(file) || !existsSync(file)) return;
      try { rmSync(file); removed.push(file); } catch { failed.push(file); }
    };
    if (harness === "grok") {
      // A folder a session: gone whole. Only one named for the session, under a sessions folder of the Mac's own or of
      // a profile that keeps its own.
      const roots = this.grokRoots();
      const gone = (dir: string) => {
        if (removed.includes(dir) || failed.includes(dir) || !existsSync(join(dir, GROK_RECORD))) return;
        try { rmSync(dir, { recursive: true }); removed.push(dir); } catch { failed.push(dir); }
      };
      const folders = (session: string): string[] => roots.flatMap((root) => safeDirs(root).map((group) => join(root, group, session))).filter((dir) => existsSync(dir));
      for (const dir of folders(id)) {
        for (const child of grokChildren(dir, (d) => safeDirs(d))) for (const sub of folders(child)) gone(sub);
        gone(dir);
      }
      if (removed.length) this.files.delete(`${harness}:${id}`);
      return { removed, failed };
    }
    const listed = this.files.get(`${harness}:${id}`);
    if (listed) drop(listed);
    if (harness === "claude-code") {
      for (const root of [this.sources.claudeProjects, ...(this.sources.claudeProfileProjects?.() ?? [])]) for (const dir of safeDirs(root)) {
        const file = join(root, dir, `${id}.jsonl`);
        if (existsSync(file)) drop(file);
      }
    } else if (harness === "codex") {
      const walk = (dir: string, left: number) => {
        for (const name of safeDirs(dir, true)) {
          const path = join(dir, name);
          if (left > 0) walk(path, left - 1);
          else if (codexFileOf(name, id)) drop(path);
        }
      };
      for (const root of this.codexRoots()) walk(root, 3);
    } else if (harness === "pi" && this.sources.piSessions) {
      for (const dir of safeDirs(this.sources.piSessions)) {
        for (const name of safeDirs(join(this.sources.piSessions, dir), true)) {
          if (name.endsWith(`_${id}.jsonl`)) drop(join(this.sources.piSessions, dir, name));
        }
      }
    }
    if (removed.length) this.files.delete(`${harness}:${id}`);
    return { removed, failed };
  }

  /** A folder's one spelling (`/tmp/x` is `/private/tmp/x`), remembered: the disk is asked once for each. */
  private canon(cwd: string): string {
    const known = this.spelled.get(cwd);
    if (known !== undefined) return known;
    if (this.spelled.size > 5000) this.spelled.clear();
    const at = canonicalFolder(cwd);
    this.spelled.set(cwd, at);
    return at;
  }

  private excludedRoots(): string[] {
    return [...this.sources.excluded, ...(this.sources.ownFolders?.() ?? [])].map((p) => p.replace(/\/+$/, "")).filter(Boolean);
  }
}

/** Session ids as the agents write them (uuids, short ids, OpenCode's `ses_…`): never a path. */
const SESSION_ID = /^[A-Za-z0-9_-]{1,80}$/;

/** pi's agent directory: `PI_CODING_AGENT_DIR` (a leading `~` is the home), else `~/.pi/agent`. */
function piAgentDir(env: NodeJS.ProcessEnv): string {
  const home = env.HOME ?? ".";
  const set = env.PI_CODING_AGENT_DIR?.trim();
  return set ? set.replace(/^~(?=$|\/)/, home) : join(home, ".pi", "agent");
}

/** Entry names in `dir` (directories only unless `all`); none when it cannot be read. */
function safeDirs(dir: string, all = false): string[] {
  try {
    return readdirSync(dir, { withFileTypes: true }).filter((e) => all || e.isDirectory()).map((e) => e.name);
  } catch {
    return [];
  }
}

/** Records read in the folders the user shows, beside the newest of the rest. */
const SHOWN_FILES = 2000;

function claudeKey(path: string): string {
  return path.replace(/[^A-Za-z0-9]/g, "-");
}

/** A file of Codex thread `id`: its record (`rollout-<time>-<id>.jsonl`) or one of its pages (`…-<id>_<page>.jsonl`). */
export function codexFileOf(name: string, id: string): boolean {
  if (!name.startsWith("rollout-") || !name.endsWith(".jsonl")) return false;
  const stem = name.slice(0, -".jsonl".length);
  if (stem.endsWith(`-${id}`)) return true;
  const at = stem.lastIndexOf(`-${id}_`);
  return at > 0 && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(stem.slice(at + id.length + 2));
}

/** A session's messages from the file it is kept in, by its agent's own reader. */
function messagesOf(harness: SessionHarness, path: string, limit: number, chars: number): SessionMessage[] {
  return harness === "claude-code" ? claudeMessages(path, limit, chars) : harness === "pi" ? piMessages(path, limit, chars) : harness === "grok" ? grokMessages(path, limit, chars)
    : harness === "agy" ? agyMessagesIn(path, limit, chars) : codexMessages(path, limit, chars);
}

/** What the list shows of a session kept in a file, by its agent's own reader. */
function factsOf(harness: SessionHarness, path: string, mtime: number) {
  // (Antigravity's are read from its index, not from a file: never asked here.)
  return harness === "claude-code" ? claudeFacts(path, mtime) : harness === "pi" ? piFacts(path, mtime) : harness === "grok" ? grokFacts(path, mtime) : harness === "agy" ? null : codexFacts(path, mtime);
}

/** `*.jsonl` files `depth` directories below `root`, the newest `limit` modified within `MAX_AGE_MS`; top-level
 *  directories `skip` names are not entered. */
/** `skip`: a folder right under `root` that is passed over — but for the records in it that `keep` names (by their
 *  file's name without `.jsonl`). `named`: only files of that name are taken (Grok keeps every session in a file of
 *  the same name, in a folder of its own). */
function jsonlFiles(root: string, depth: number, now: number, limit: number, skip: (dir: string) => boolean = () => false, keep: (id: string) => boolean = () => false, named?: string): FileRef[] {
  const found: FileRef[] = [];
  const walk = (dir: string, left: number, only: boolean) => {
    let names: string[];
    try { names = readdirSync(dir); } catch { return; }
    for (const name of names) {
      const path = join(dir, name);
      if (left > 0) { walk(path, left - 1, only || (dir === root && skip(name))); continue; }
      if (!name.endsWith(".jsonl") || (named !== undefined && name !== named) || (only && !keep(name.slice(0, -6)))) continue;
      try {
        const st = statSync(path);
        if (st.isFile() && now - st.mtimeMs < MAX_AGE_MS) found.push({ path, mtime: st.mtimeMs, size: st.size, born: st.birthtimeMs || st.ctimeMs });
      } catch { /* gone meanwhile */ }
    }
  };
  walk(root, depth, false);
  return found.sort((a, b) => b.mtime - a.mtime).slice(0, limit);
}

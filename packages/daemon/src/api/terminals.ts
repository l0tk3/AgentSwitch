/** AgentSwitch's own terminals, the manual entry (docs/terminal-v0.md §4): list, start, resume, stream, reply, keys,
 *  resize, answer a permission request, end, delete. Same routes for this Mac and a paired phone, except the hook route,
 *  which only the agents' hook command calls (with its terminal's hook token, not the local token). */

import type { Context, Hono } from "hono";
import { streamSSE } from "hono/streaming";
import { execFile } from "node:child_process";
import { existsSync, rmSync, statSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import { promisify } from "node:util";
import { diskSpelling, keptDiskSpelling } from "../core/paths.js";
import { z } from "zod";
import { remoteCaller } from "../core/caller.js";
import { SSE_HEARTBEAT_MS } from "../core/limits.js";
import type { TerminalAudit } from "../terminals/audit.js";
import { attachable } from "../files/browse.js";
import { reuseIn, type Attachment } from "../files/uploads.js";
import { viewerFor } from "./browse.js";
import type { ElsewhereCheck } from "../terminals/elsewhere.js";
import { BG_RUNNING_ACTIONS, BG_RUNNING_NOTICE, BG_STOPPED_ACTIONS, checkPicks, CLAUDE_BG_ID, goesOnWith, MAX_OTHER, PERMISSION_MODES, RETRY_TEXT, TERMINAL_HARNESSES, TerminalError, type QuestionPick, type TerminalEvent, type TerminalHarness, type TerminalHost, CLAUDE_MODES, isAgentCommand } from "../terminals/host.js";
import { sessionOf as seatSessionOf, wasOf as seatWasOf } from "./rooms.js";
import type { TerminalStyle } from "../terminals/style.js";
import { LEFTOVER_GRACE_MS, type Leftovers } from "../terminals/leftovers.js";
import type { ModelOffer, Offers } from "../models/modelOffers.js";
import { AGY_EFFORTS, CLAUDE_EFFORTS, EFFORT, effortsFor, GROK_EFFORTS, PI_THINKING, type EffortOffers } from "../harness/efforts.js";
import { slashCommands, withCommand } from "../terminals/commands.js";
import { BrowserError, YOU } from "../browser/types.js";
import { findGrokSessionInRoot, moveClaudeSession, moveCodexSession, moveGrokSession, rollbackGrokMove, type MovedGrokSession } from "../profiles/context.js";
import { codexFileOf } from "../sessions/monitor.js";
import { DEFAULT_PROFILE, type ProfileAgent } from "../profiles/store.js";
import type { Wire } from "../core/wire.js";
import { browserExitProblem, exitFor } from "./profiles.js";
import { folderFiles, matchFiles } from "../terminals/files.js";
import { CLICK, droppedPath, KEY_NAMES, type KeyName, keySequence, replyBytes } from "../terminals/keys.js";
import { deleteTranscript } from "../terminals/transcripts.js";
import { GitStatus } from "../terminals/gitStatus.js";
import { CODEX_KEY_PROVIDER } from "../terminals/launch.js";
import { bareModel } from "../terminals/keyedProviders.js";
import type { SentReply, TerminalInfo } from "../terminals/host.js";
import { subagentDoing } from "./live.js";
import { selectableModels } from "../models/targets.js";
import { modelName } from "../util/modelName.js";
import { checkTerminalCwd } from "./cwdPolicy.js";
import { parseBody, sessionLocks, type ApiDeps } from "./shared.js";
import { whereNow } from "../sessions/moved.js";
import type { SessionMonitor } from "../sessions/monitor.js";
import { recordRev, type RecordItem } from "../sessions/record.js";
import { AttachmentClaims, attachmentsMayGo } from "../terminals/stateFiles.js";

export type Terminals = {
  readonly host: TerminalHost;
  readonly audit: TerminalAudit;
  /** The agents this Mac can start (the others show as not installed). */
  readonly agents: readonly TerminalHarness[];
  /** How the screens draw a terminal: AgentSwitch's own colors on black (terminals/style.ts). */
  readonly style: () => TerminalStyle;
  /** Whether a session is open in another program (it is continued in place, so only one may write it). */
  readonly elsewhere: ElsewhereCheck;
  /** A session was given a new id (it went on under another profile): what is kept by its id is kept by the new one. */
  readonly reidentified?: (harness: TerminalHarness, from: string, to: string) => void;
  /** What each agent offers today for the model menu (its own list); the catalog stands in for an agent not asked. */
  readonly offers?: () => Offers;
  /** OpenCode's variants per model (`provider/id`), as its server lists them. */
  readonly variants?: () => Readonly<Record<string, readonly string[]>>;
  /** Codex's Daybreak switch was turned from a screen: its own default went with it (the offers say how new sessions
   *  start). */
  readonly daybreakTurned?: (on: boolean) => void;
  /** Where a terminal's attached files go (`<dir>/<id>/`); default the system's temporary folder (no spaces). */
  readonly attachDir?: string;
  /** What the terminals left running (leftovers.ts, docs/terminal-v0.md §11); absent when not cleaned. */
  readonly leftovers?: Leftovers;
  /** Before an agent starts (Codex: its hooks trusted, codexHooks.ts); whatever happens, the start goes on. */
  readonly prepare?: (harness: TerminalHarness, home?: string) => Promise<unknown>;
  /** The tree's git status (default: `git status` itself, gitStatus.ts). */
  readonly git?: GitStatus;
  /** Whether `harness` is signed in, in the folder a profile gives it (signIn.ts); null or absent: not known. */
  readonly signedIn?: (harness: TerminalHarness, configHome: string, isolated?: boolean) => Promise<boolean | null>;
  /** Stops a Claude Code background session (`claude stop <bgId>`) via argv array (never shell, lead #2939). */
  readonly stopClaudeBg?: (bgId: string, opts: { readonly cwd: string; readonly configHome?: string }) => Promise<{ readonly ok: boolean; readonly error?: string }>;
  /** How long `POST /terminals/:id/notice-action` waits for an explicit startup readiness signal (default 5000ms). */
  readonly recoverWaitMs?: number;
  /** How often terminals waiting to be restarted are looked at (`POST /terminals/restart`); a test's shorter. */
  readonly restartLookMs?: number;
};

const execFileAsync = promisify(execFile);
const BG_STOP_TIMEOUT_MS = 10_000;

async function defaultStopClaudeBg(binary: string, bgId: string, opts: { readonly cwd: string; readonly configHome?: string }): Promise<{ readonly ok: boolean; readonly error?: string }> {
  if (!CLAUDE_BG_ID.test(bgId)) return { ok: false, error: "invalid background session id" };
  try {
    const env: NodeJS.ProcessEnv = { ...process.env, ...(opts.configHome ? { CLAUDE_CONFIG_DIR: opts.configHome } : {}) };
    await execFileAsync(binary, ["stop", bgId], { cwd: opts.cwd, env, timeout: BG_STOP_TIMEOUT_MS });
    return { ok: true };
  } catch (err) {
    return { ok: false, error: (err as Error).message };
  }
}

/** A terminal as the screens list it: each sub-agent with what it is doing in words (`doing`, as the Live Activity). */
/** A terminal as the list gives it: its folders spelled as the disk spells them (one opened as `~/x/pi` is in the same
 *  folder as the sessions recorded in `~/x/Pi`, and listed with them). */
/** `forRoom`: the room whose message started its turn (the last, once idle) — its work is the room's; absent: the
 *  user's own word, or not known (the island lists the user's own alone, user #2235). */
function shown(t: TerminalInfo, forRoom: string | null = null) {
  const cwd = keptDiskSpelling(t.cwd), workdir = keptDiskSpelling(t.workdir);
  return { ...t, cwd, workdir, subagents: t.subagents.map((a) => ({ ...a, doing: subagentDoing(a.activity, t.cwd) })), ...(forRoom ? { forRoom } : {}) };
}

const MAX_INPUT = 20_000;
/** Sessions' folders whose git is shown: the most recently used ones, at most this many (the terminals' always). */
const GIT_FOLDERS = 60;
const ReusedAttachment = z.object({
  name: z.string().min(1).max(120).regex(/^[^./\\\x00-\x1f\x7f\s][^/\\\x00-\x1f\x7f\s]*$/, "a one-word filename"),
  sha256: z.string().regex(/^[0-9a-f]{64}$/, "a sha256 hex digest"),
});
const AttachItem = z.object({
  upload: z.string().min(1).max(64).optional(),
  reused: ReusedAttachment.optional(),
}).refine((a) => (a.upload !== undefined) !== (a.reused !== undefined), "one of upload, reused");
const Attach = z.object({
  uploads: z.array(z.string().min(1).max(64)).min(1).max(10).optional(),
  items: z.array(AttachItem).min(1).max(10).optional(),
}).refine((a) => (a.uploads !== undefined) !== (a.items !== undefined), "one of uploads, items");
const Size = { cols: z.number().int().min(20).max(500), rows: z.number().int().min(5).max(300) };
/** A model id goes to the agent as `--model <id>`: never one that could read as a flag. */
const ModelId = z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._:/[\]-]{0,199}$/, "not a model id");
/** A session id goes after `--resume` / `resume` / `--session`: likewise never one that could read as a flag. */
const SessionId = z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._-]{0,199}$/, "not a session id");
const Effort = z.string().regex(EFFORT, "not a level");
const NewTerminal = z.object({ harness: z.enum(TERMINAL_HARNESSES), cwd: z.string().min(1).max(4096), profile: z.string().regex(/^[a-z0-9]{6,16}$|^default$/).optional(), model: ModelId.optional(), effort: Effort.optional(), mode: z.enum(PERMISSION_MODES).optional(), cols: Size.cols.optional(), rows: Size.rows.optional(),
  /** False: the folder is not trusted by being opened here (user #501, #4186: the box unticked); the agent asks. */ trust: z.boolean().optional() });
const ResumeTerminal = NewTerminal.extend({ agentSessionId: SessionId, title: z.string().max(300).optional(), fork: z.boolean().optional(), allowContextTransfer: z.boolean().optional(), switchFrom: z.string().min(1).max(80).optional() });
/** `attachments`: a reply's files, each where its placeholder stands in `text` (terminal-v0 §4): one staged with
 *  POST /uploads (`upload`, a phone's, or a picture pasted on the Mac with no file behind it), or one already on this
 *  Mac by where it is (`path`, the Mac app's: a file dragged into its reply box is not copied, its path is typed as a
 *  terminal would type it). */
const Input = z.object({
  text: z.string().min(1).max(MAX_INPUT), submit: z.boolean().default(true),
  attachments: z.array(z.object({
    token: z.string().regex(/^\[(Image|File) #\d{1,3}\]$/),
    upload: z.string().min(1).max(64).optional(),
    // No control character: nothing in it could end the paste or enter a line.
    path: z.string().min(2).max(4096).regex(/^\/[^\x00-\x1f\x7f]*$/, "an absolute path").optional(),
    // Already placed in this terminal's attachment folder on an earlier turn (verified by name + sha256, #5378).
    reused: ReusedAttachment.optional(),
  }).refine((a) => [a.upload, a.path, a.reused].filter((x) => x !== undefined).length === 1, "one of upload, path, reused")).max(10).default([]),
});
/** Retry of a failed turn: the session and the failure the screen showed. */
const RetryFailed = z.object({ session: SessionId.nullable(), failedAt: z.number() }).strict();
/** Between the pastes of one reply: the agent takes each (Claude Code reads an image's path) before the next. */
const PASTE_GAP_MS = 150;
/** A paired node typing into a terminal is one line in the audit this often, not one a keystroke. */
const REMOTE_TYPING_AUDIT_MS = 60_000;
const SUBMIT_AFTER_FILES_MS = 400;
const Keys = z.object({ keys: z.array(z.union([z.enum(KEY_NAMES), z.string().regex(CLICK).transform((k) => k as KeyName)])).min(1).max(20) });
/** `screen`: the asking screen's own id, which then owns the size (terminal-v0 §1). */
const SCREEN_ID = /^[\w-]{1,64}$/;
const Resize = z.object({ ...Size, screen: z.string().regex(SCREEN_ID).optional() });
/** `answers`: a question's (AskUserQuestion, terminal-v0 §3 "选择题"), by its text: the options picked, Other's words.
 *  Other's words are typed as written. */
const Decide = z.object({
  decision: z.enum(["allow", "deny"]),
  answers: z.record(z.string().max(2000), z.object({ labels: z.array(z.string().max(2000)).max(16).optional(), other: z.string().max(MAX_OTHER).optional() })).optional(),
});
const Rename = z.object({ name: z.string().max(200).nullable() });
const HookBody = z.object({ event: z.string().min(1).max(64), payload: z.record(z.string(), z.unknown()) });
/** Which leftovers to end now: one terminal's, the pids named, or (neither) all of them. */
const EndLeftovers = z.object({ terminal: z.string().regex(/^[\w-]{1,64}$/).optional(), pids: z.array(z.number().int().positive()).max(1000).optional() });
const Raw = z.object({ data: z.string().min(1).max(MAX_INPUT) });

const STATUS: Record<TerminalError["code"], 400 | 403 | 404 | 409> = { not_found: 404, exited: 409, unavailable: 400, forbidden: 403, invalid: 400, busy: 409 };
/** Agents that can go on with a session, and those that can fork one (docs/terminal-v0.md §5). */
const RESUMES: ReadonlySet<TerminalHarness> = new Set(["claude-code", "codex", "opencode", "pi", "grok", "agy"]);
export const FORKS: ReadonlySet<TerminalHarness> = new Set(["claude-code", "codex", "pi", "grok"]);
/** Events a stalled screen may fall behind by before its stream is ended (it reconnects to a fresh snapshot). */
const MAX_QUEUED = 5_000;

/** `~` and `~/x` as the user's home; everything else must be absolute. */
function expandCwd(cwd: string): string {
  if (cwd === "~") return homedir();
  if (cwd.startsWith("~/")) return join(homedir(), cwd.slice(2));
  return cwd;
}

/** Consecutive output events as one (a busy agent writes in many small pieces). */
/** How often a record's stream looks at the session's file, and how often it looks for the file while there is none
 *  yet (a terminal just started has no session until the agent says which; a new session has no file until its first
 *  message). The file the agent's hooks named is looked at on each look. */
const RECORD_WATCH_MS = 300;
const RECORD_FIND_MS = 1000;

/** A record's user entry stands for a reply sent at `at` when it is no older than that (a moment's slack for the two
 *  clocks' rounding) and says the same — its first words, since a long one is cut short in the record; one that went
 *  with files reads otherwise there (a placeholder where a path was typed), so the time alone decides. */
const SENT_SLACK_MS = 3_000;
const SENT_SAME_CHARS = 24;
const words = (text: string): string => text.replace(/\s+/g, " ").trim().slice(0, SENT_SAME_CHARS);
export function holdsReply(items: readonly RecordItem[], reply: SentReply): boolean {
  return items.some((item) => item.type === "user" && item.ts >= reply.at - SENT_SLACK_MS && (reply.files > 0 || words(item.text) === words(reply.text)));
}

/** The terminal's record changed: the replies sent to it that the record now holds are no longer shown beside it. */
function confirmSent(host: TerminalHost, sessions: SessionMonitor, id: string): void {
  const t = host.get(id);
  if (!t?.sent.length || !t.agentSessionId) return;
  try {
    const items = sessions.record(t.harness, t.agentSessionId, { limit: 40 }, true)?.record.items ?? [];
    const held = t.sent.filter((reply) => holdsReply(items, reply)).map((reply) => reply.id);
    if (held.length) host.confirmSent(id, held);
  } catch { /* unreadable just now: the next change looks again */ }
}

/** Calls `changed` with the version of the terminal's session file (or OpenCode's indexed session revision, `#6398`)
 *  and the session it is of, now and each time it changes; a session the terminal goes to (a `/clear`, another one
 *  resumed) is told at once, with no version while it has no file/row yet — a screen need not wait for the terminals'
 *  list to know it. Returns the stop. */
export function watchRecord(host: TerminalHost, sessions: SessionMonitor, id: string, changed: (rev: string, session: string) => void, everyMs = RECORD_WATCH_MS): () => void {
  let path: string | null = null, of: string | null = null, last: string | null = null, looked = 0, told = false, named: string | null = null;
  const look = () => {
    const t = host.get(id);
    const session = t?.agentSessionId;
    if (!t || !session) return;
    if (of !== session) { of = session; path = null; last = null; looked = 0; told = false; named = null; }
    if (t.harness === "opencode") {
      const rev = sessions.openCodeRev(session);
      if (!rev) {
        if (!told) { told = true; changed("", session); }
        return;
      }
      if (rev !== last) { last = rev; told = true; changed(rev, session); }
      return;
    }
    if (!path) {
      // Where its hooks said it writes: there now, it is looked for at once (once for each file named).
      const file = host.recordFileOf(id);
      const there = file !== null && file !== named && existsSync(file);
      if (!there && Date.now() - looked < RECORD_FIND_MS) return;
      if (there) named = file;
      looked = Date.now();
      // Its own session, wherever it runs (the list leaves scratch folders out).
      path = sessions.locate(t.harness, session);
      if (!path) {
        if (!told) { told = true; changed("", session); }
        return;
      }
    } else if (t.harness === "agy") {
      // Upgrade cached compact `transcript.jsonl` to `transcript_full.jsonl` once written so SSE rev matches `readRecord` (#6290).
      const upgraded = sessions.locate(t.harness, session);
      if (upgraded && upgraded !== path) { path = upgraded; last = null; }
    }
    try { const { rev } = recordRev(t.harness, path); if (rev !== last) { last = rev; told = true; changed(rev, session); } } catch { path = null; }
  };
  look();
  const timer = setInterval(look, everyMs);
  timer.unref?.();
  return () => clearInterval(timer);
}

function coalesce(events: TerminalEvent[]): TerminalEvent[] {
  const out: TerminalEvent[] = [];
  for (const ev of events) {
    const last = out[out.length - 1];
    if (ev.type === "output" && last?.type === "output") out[out.length - 1] = { type: "output", seq: ev.seq, data: last.data + ev.data };
    else out.push(ev);
  }
  return out;
}

export function mountTerminals(app: Hono, deps: ApiDeps): void {
  const t = deps.terminals;
  if (!t) return;
  const { host, audit, agents } = t;
  const via = (c: Context): string => remoteCaller(c.env)?.deviceId ?? "local";
  const attachDir = (id: string): string => join(t.attachDir ?? join(tmpdir(), "agentswitch-attach"), id);
  const claims = deps.home ? new AttachmentClaims(deps.home) : null;
  /** The uploads moved into terminal `id`'s folder. One made for them is this service's; one already there and not known
   *  to be is used and stays nobody's (review #4339): what else is in it is not known. */
  const attachTo = (id: string, uploads: string[]): ReturnType<typeof deps.uploads.moveToDir> => {
    const dir = attachDir(id);
    const made = claims?.make(dir) ?? false;
    try { return deps.uploads.moveToDir(uploads, dir); }
    catch (err) { if (made) claims?.unmake(dir); throw err; }
  };
  const failed = (c: Context, err: unknown) => {
    if (err instanceof TerminalError) return c.json({ error: err.message }, STATUS[err.code]);
    throw err;
  };

  // Git at a glance for the tree's folders (docs/terminal-v0.md §5): the folders of the terminals and of the sessions
  // the tree lists, never a path a caller names. Folders not in a repository are left out.
  const git = t.git ?? new GitStatus();
  host.onWorkDone((cwd) => git.invalidate(cwd));
  app.get("/folders/git", async (c) => {
    // The terminals' folders, where their agents work now (the window's title), the sessions' folders.
    const recent = [...new Set((deps.sessions?.list() ?? []).map((x) => x.cwd))].slice(0, GIT_FOLDERS);
    const folders = [...host.list().flatMap((x) => [x.cwd, x.workdir]), ...recent];
    return c.json({ folders: await git.summaries(folders.filter((f) => isAbsolute(f))) });
  });

  // The agents' hook command (terminals/hookClient.ts). Not on the remote allowlist; the local token check lets it
  // through (api/localAuth.ts) because the terminal's own hook token is checked here.
  app.post("/terminals/hook", async (c) => {
    const id = c.req.header("x-agentswitch-terminal") ?? "";
    const token = /^Bearer\s+(\S+)\s*$/.exec(c.req.header("authorization") ?? "")?.[1];
    const body = await parseBody(c, HookBody);
    if (!token || !body.ok) return c.json({ error: "bad hook call" }, 400);
    try {
      return c.json({ output: await host.hook(id, token, body.data, c.req.raw.signal) });
    } catch (err) { return failed(c, err); }
  });

  // The key a terminal's profile pays by, for its agent to send (hookClient.ts `key`; docs/profiles-v0.md §3.6). Let
  // through the local token check like the hook, and proven the same way; not on the remote allowlist. Why none was
  // given is written down here — the agent shows little of what the program says.
  app.post("/terminals/key", async (c) => {
    const id = c.req.header("x-agentswitch-terminal") ?? "";
    const token = /^Bearer\s+(\S+)\s*$/.exec(c.req.header("authorization") ?? "")?.[1];
    const refuse = (status: 400 | 409 | 502, error: string) => { console.error(`terminals: terminal ${id.slice(0, 16) || "?"} asked for its profile's key and was given none (${status}: ${error})`); return c.json({ error }, status); };
    if (!token) return refuse(400, "bad key call");
    try {
      const of = host.profileOf(id, token);
      // `Default` started on the Mac's own sign-in has no key to ask for, whatever it was given since (review of #4715).
      if (!of.profile || !deps.apiKeys || (of.profile === DEFAULT_PROFILE && !of.keyed)) return refuse(409, "this terminal's profile pays by no key");
      try { return c.json({ key: await deps.apiKeys.plain(of.harness, of.profile, of.baseUrl ?? undefined) }); }
      catch (err) { return refuse(502, (err as Error).message); }
    } catch (err) { return failed(c, err); }
  });

  // A web address the agent in a terminal asked the system to open (launch.ts `openInProfileBrowser`): opened in its
  // profile's own browser. Let through the local token check like the hook, and proven the same way. Refused when the
  // terminal has no browser of its own, or that browser shows nothing on this Mac (nobody could sign in there).
  app.post("/terminals/open", async (c) => {
    const id = c.req.header("x-agentswitch-terminal") ?? "";
    const token = /^Bearer\s+(\S+)\s*$/.exec(c.req.header("authorization") ?? "")?.[1];
    // JSON, as everything the local listener takes (api/localGuard.ts): the opener sends it so.
    const said = (await c.req.json().catch(() => null)) as { url?: unknown } | null;
    const url = typeof said?.url === "string" ? said.url : "";
    // Why a page was not opened is written down here: the opener's own words go to the agent, which shows none of
    // them. Never the address — a sign-in's carries what is good for one use.
    const refuse = (status: 400 | 409 | 502, error: string) => { console.error(`terminals: a page terminal ${id.slice(0, 16) || "?"} asked to have opened in its own browser was not opened (${status}: ${error})`); return c.json({ error }, status); };
    if (!token || !/^https?:\/\/\S{1,4000}$/.test(url)) return refuse(400, "bad open call");
    try {
      const key = host.browserOf(id, token);
      const browser = key ? deps.profileBrowsers?.of(key) ?? null : null;
      if (!browser) return refuse(409, "this terminal has no browser of its own");
      if (!browser.visible()) return refuse(409, "this terminal's browser shows no window on this Mac");
      if (!browser.host.running) {
        const problem = await browserExitProblem(deps, key!);
        if (problem) return refuse(502, problem);
      }
      // Said before the browser is started (a few seconds for one that was not running): the Mac's app is to know
      // that this browser's window was asked for by the time it comes up, not after.
      const at = Date.now();
      deps.profileBrowsers?.noteShown(key!, "", at);
      const tab = await browser.host.open(YOU, url);
      deps.profileBrowsers?.noteShown(key!, tab.id, at);
      browser.audit.record({ tab: tab.id, action: "open", via: `terminal ${id}`, detail: { url: new URL(url).origin } });
      void browser.host.show(tab.id).catch(() => undefined);
      return c.json({ tab: tab.id });
    } catch (err) {
      // Nothing was opened after all: no window is to be waited for.
      if (deps.profileBrowsers?.shown?.tab === "") deps.profileBrowsers.shown = null;
      if (err instanceof BrowserError) return refuse(502, err.message);
      console.error(`terminals: a page terminal ${id.slice(0, 16) || "?"} asked to have opened in its own browser was not opened (${(err as Error).message})`);
      return failed(c, err);
    }
  });

  // The agents this Mac can start, and each one's models for the new terminal's model menu: what the agent offers
  // today, in its order and names, the superseded ones marked `older` (else the catalog, targets.yaml after discovery);
  // none chosen = the agent's own default, named in `defaults` when the agent says what it is.
  // With each model, how hard it can be asked to think (`efforts`, lowest first; none: it takes no level) and what it
  // uses unless told (`defaultEffort`), in the agent's own words (harness/efforts.ts). `efforts[agent]`: the levels
  // when no model is chosen (the agent's default model; pi's one list); absent: none without a model (OpenCode).
  const listing = () => {
    const offers = t.offers?.() ?? {};
    const variants = t.variants?.() ?? {};
    const models = Object.fromEntries(agents.map((a) => [a, (offers[a as keyof Offers]?.models
      ?? selectableModels(deps.targets, a).map((id): ModelOffer => ({ id, name: modelName(id), ...(a === "opencode" && variants[id] ? { efforts: variants[id] } : {}) }))) as readonly ModelOffer[]]));
    const defaults = Object.fromEntries(Object.entries(offers).flatMap(([a, o]) => (o?.defaultName ? [[a, o.defaultName]] : [])));
    const efforts = Object.fromEntries(agents.flatMap((a): [string, readonly string[]][] => {
      const own = a === "pi" ? PI_THINKING : offers[a as keyof Offers]?.efforts;
      return own?.length ? [[a, own]] : [];
    }));
    const effortDefaults = Object.fromEntries(Object.entries(offers).flatMap(([a, o]) => (o?.defaultEffort ? [[a, o.defaultEffort]] : [])));
    // Codex's Daybreak switch, where it has one: how its new sessions start (a new terminal's models are listed by it,
    // docs/simple-view-v0.md §5.8). An agent without the switch is not named.
    const daybreak = Object.fromEntries(Object.entries(offers).flatMap(([a, o]) => (o?.daybreak !== undefined ? [[a, o.daybreak]] : [])));
    // A profile that pays by a key (user #839): the models its address listed for the key, the one it names first — a
    // new terminal under it chooses among those, not among the agent's own (a relay serves others).
    const profileModels: Record<string, Record<string, { models: readonly ModelOffer[]; default?: string }>> = {};
    const all = deps.profiles?.all();
    for (const a of agents) for (const p of (all as Record<string, { profiles: readonly { id: string; kind: string }[] }> | undefined)?.[a]?.profiles ?? []) {
      if (p.kind !== "api") continue;
      const api = deps.profiles?.apiOf(a as ProfileAgent, p.id);
      if (!api?.models?.length) continue;
      const names = [...new Set([...(api.model ? [api.model] : []), ...api.models])];
      (profileModels[a] ??= {})[p.id] = { models: names.map((id) => ({ id, name: id })), ...(api.model ? { default: api.model } : {}) };
    }
    return { models, defaults, efforts, effortDefaults, daybreak, profileModels };
  };
  /** What a new terminal may be started at, from the same lists the screens were given. */
  const effortOffers = (): EffortOffers => {
    const { models, efforts } = listing();
    return {
      any: efforts,
      models: Object.fromEntries(Object.entries(models).map(([a, list]) => [a, Object.fromEntries(list.flatMap((m) => (m.efforts ? [[m.id, m.efforts]] : [])))])),
    };
  };
  const roomOf = (id: string): string | null => deps.roomDelivery?.turnRoomOf(id) ?? null;
  app.get("/terminals", (c) => c.json({ terminals: host.list().map((x) => shown(x, roomOf(x.id))), agents, ...listing() }));
  app.get("/terminals/style", (c) => c.json(t.style()));

  // What the terminals left running (docs/terminal-v0.md §11): seen and ended from this machine only — a process list
  // is this machine's business, and a paired phone has no terminal of its own here to have left anything.
  app.get("/terminals/leftovers", async (c) => {
    if (remoteCaller(c.env)) return c.json({ error: "leftovers are seen on the machine itself" }, 403);
    if (!t.leftovers) return c.json({ on: false, leftovers: [] });
    return c.json({ on: true, graceMs: LEFTOVER_GRACE_MS, leftovers: await t.leftovers.list() });
  });
  app.post("/terminals/leftovers/end", async (c) => {
    if (remoteCaller(c.env)) return c.json({ error: "leftovers are ended on the machine itself" }, 403);
    const body = await parseBody(c, EndLeftovers);
    if (!body.ok) return c.json({ error: body.error }, 400);
    if (!t.leftovers) return c.json({ ended: [] });
    const ended = await t.leftovers.sweep(body.data.terminal ?? body.data.pids);
    if (ended.length) audit.record({ terminal: body.data.terminal ?? "*", action: "leftovers", via: via(c), detail: { pids: ended.map((p) => p.pid) } });
    return c.json({ ended: ended.map((p) => p.pid) });
  });
  // The held terminals' programs ended, waited for (docs/terminal-v0.md §10): the Mac's Quit when Keep Terminals
  // Running was turned off after this daemon started holding them. From this machine only, as quitting is.
  // How many held terminals run, answered once the ones being taken up are listed (the Mac asks before a new Local
  // port, review #4098). From this machine only.
  app.get("/terminals/held", async (c) => {
    if (remoteCaller(c.env)) return c.json({ error: "held terminals are seen on the machine itself" }, 403);
    return c.json({ running: await host.heldRunning() });
  });
  app.post("/terminals/held/end", async (c) => {
    if (remoteCaller(c.env)) return c.json({ error: "held terminals are ended on the machine itself" }, 403);
    const ended = await host.endHeldAndWait();
    if (ended) audit.record({ terminal: "*", action: "end-held", via: via(c), detail: { ended } });
    return c.json({ ended });
  });

  /** Waits for a just-started terminal's explicit readiness (`isRecoverReady`: main SessionStart/AcpSession, its
   *  input box, a choice or set-up screen): "failed" once it exits or is removed, "timeout" after `waitMs`. */
  const waitReady = (id: string, waitMs: number) => new Promise<"ready" | "failed" | "timeout">((resolve) => {
    if (host.isRecoverReady(id)) { resolve("ready"); return; }
    const now = host.get(id);
    if (!now || now.status === "exited") { resolve("failed"); return; }
    let done = false;
    let unsub: (() => void) | null = null;
    let poll: NodeJS.Timeout | null = null;
    let timer: NodeJS.Timeout | null = null;
    const finish = (res: "ready" | "failed" | "timeout") => {
      if (done) return;
      done = true;
      if (poll) clearInterval(poll);
      if (timer) clearTimeout(timer);
      unsub?.();
      resolve(res);
    };
    const check = () => {
      if (host.isRecoverReady(id)) { finish("ready"); return; }
      const cur = host.get(id);
      if (!cur || cur.status === "exited") finish("failed");
    };
    unsub = host.subscribe(id, null, (ev) => {
      if (ev.type === "exit" || ev.type === "removed") finish("failed");
      else check();
    });
    check();
    if (done) return;
    poll = setInterval(check, 25);
    poll.unref();
    timer = setTimeout(() => finish(host.isRecoverReady(id) ? "ready" : "timeout"), waitMs);
    timer.unref();
  });
  /** Why a terminal is left as it is by a batch Continue As; null: it moves. */
  const staysPut = (x: TerminalInfo): string | null => {
    if (x.status === "exited") return "已退出";
    if (!x.agentSessionId) return "还没有会话";
    if (x.attachedBg) return "后台会话的查看窗口";
    if (x.startingRecover) return "正在启动";
    if (x.status === "working") return "正在干活";
    if (x.status === "waiting") return "在等你回答";
    return null;
  };
  /** Terminals a batch Continue As is moving now, by id: the profile they must still be under (review #3711). Their
   *  state is looked at again right before they are stopped, and the old one goes only once the new one is ready. */
  const batchMoving = new Map<string, string>();
  /** Terminals the service itself is restarting now (`POST /terminals/restart`), by id: only these go on through
   *  `/terminals/resume` as a restart (review #4071 ②). */
  const restartAsked = new Set<string>();

  const startUnlocked = async (c: Context, resume: boolean) => {
    const body = resume ? await parseBody(c, ResumeTerminal) : await parseBody(c, NewTerminal);
    if (!body.ok) return c.json({ error: body.error }, 400);
    const typed = expandCwd(body.data.cwd);
    if (!isAbsolute(typed)) return c.json({ error: "cwd must be an absolute path" }, 400);
    // A level the agent does not list for this model would fail its launch (or, OpenCode, its first turn): refused here.
    if (body.data.effort) {
      const takes = effortsFor(effortOffers(), body.data.harness, body.data.model);
      if (!takes?.includes(body.data.effort)) {
        return c.json({ error: takes ? `effort: one of ${takes.join(", ")}` : "effort: this model takes no level (OpenCode: choose a model first)" }, 400);
      }
    }
    // `~/proj/` and `~/proj` are one folder; so are `~/proj` and `~/Proj` on a Mac's disk, which the agent then records
    // and the list shows by the disk's own spelling.
    const cwd = diskSpelling(resolve(typed));

    const resumed = resume ? (body.data as z.infer<typeof ResumeTerminal>) : null;
    let agentSessionId = resumed?.agentSessionId;
    const fork = Boolean(resumed?.fork);
    const provider = resumed?.harness === "codex" ? deps.sessions?.codexProvider(resumed.agentSessionId) ?? null : null;
    const noted = resumed ? deps.profiles?.sessionProfile(resumed.harness, resumed.agentSessionId) ?? null : null;
    const keyed = provider === CODEX_KEY_PROVIDER && !noted ? (deps.profiles?.all().codex.profiles ?? []).filter((p) => p.kind === "api") : [];
    const recorded = resumed ? noted ?? (keyed.length === 1 ? keyed[0]!.id : DEFAULT_PROFILE) : null;
    // A restart (asked by the service itself, `restartOne`: never by a request's word) goes on under the profile the
    // terminal ran under, whatever else is noted (user #4059; review #4071 ②).
    const isRestart = Boolean(resumed?.switchFrom && restartAsked.has(resumed.switchFrom));
    const restartOf = isRestart ? host.get(resumed!.switchFrom!) : undefined;
    const wanted = restartOf ? restartOf.profile?.id ?? DEFAULT_PROFILE : body.data.profile ?? recorded ?? deps.profiles?.current(body.data.harness) ?? DEFAULT_PROFILE;
    const profileHome = deps.profiles?.homeOf(body.data.harness, wanted) ?? null;
    const target = deps.profiles?.all()[body.data.harness].profiles.find((p) => p.id === wanted);
    if (wanted !== DEFAULT_PROFILE && !target) return c.json({ error: "no such profile" }, resumed?.switchFrom ? 404 : 400);
    const previousProfile = resumed?.switchFrom ? host.get(resumed.switchFrom)?.profile?.id ?? DEFAULT_PROFILE : recorded;
    const crossing = Boolean(resumed && previousProfile !== wanted);
    if (crossing && !resumed?.allowContextTransfer) return c.json({ error: "跨 Profile 继续会传递旧上下文，请确认后重试。", contextTransferRequired: true }, 409);
    // A Claude Code session going on under another profile takes its record along and a new id (profiles/context.ts).
    const transfer = crossing && body.data.harness === "claude-code";
    // A Codex thread's record goes along where one of the two profiles keeps its own sessions; its id stays.
    const sourceProfile = deps.profiles?.all()[body.data.harness].profiles.find((p) => p.id === previousProfile);
    const threadMove = crossing && body.data.harness === "codex" && Boolean(target?.isolated || sourceProfile?.isolated);
    // A Grok session's folder goes from the previous profile's own GROK_HOME to the target's (never global `locate`, #8208).
    // When resuming without `switchFrom` and with no noted profile, if the session already lives in `wanted`'s GROK_HOME
    // there is nothing to move across homes.
    let grokMove = crossing && body.data.harness === "grok";
    if (grokMove && !resumed?.switchFrom && !noted && agentSessionId && deps.profiles) {
      try {
        if (findGrokSessionInRoot(deps.profiles.grokSessionsOf(wanted), agentSessionId)) grokMove = false;
      } catch { /* target checked above */ }
    }
    let sourceGrokSessions: string | null = null;
    if (grokMove && deps.profiles) {
      try { sourceGrokSessions = deps.profiles.grokSessionsOf(previousProfile ?? DEFAULT_PROFILE); } catch { sourceGrokSessions = null; }
    }
    const transcript = (transfer || threadMove) && agentSessionId
      ? deps.sessions?.locate(transfer ? "claude-code" : "codex", agentSessionId)
      : grokMove && agentSessionId && sourceGrokSessions
        ? findGrokSessionInRoot(sourceGrokSessions, agentSessionId)
        : null;
    // No record to be found: where one of the two keeps its own sessions the agent could not go on with it there, so
    // nothing is started; between profiles that share their sessions it goes on as it is (a session that has written
    // nothing yet has nothing to take along).
    if ((threadMove || grokMove || (transfer && (target?.isolated || sourceProfile?.isolated))) && !transcript) return c.json({ error: "找不到要传递的会话记录；旧终端保持运行。" }, 409);
    // Continue As: the session goes on with the model chosen and how it asks now, whatever a screen sent (user #2273).
    let carried: ReturnType<typeof goesOnWith> | null = null;
    /** The profile, as the terminal gone on from was started with it. */
    let carriedFrom: TerminalInfo["profile"] | null = null;
    if (resumed?.switchFrom) {
      const previous = host.get(resumed.switchFrom);
      if (!previous || previous.harness !== resumed.harness || previous.agentSessionId !== agentSessionId || fork || (!resumed.profile && !isRestart))
        return c.json({ error: "the terminal and session must match, with a target profile and no fork" }, 409);
      if (!isRestart) {
        if (previous.harness !== "claude-code" && previous.harness !== "codex" && previous.harness !== "agy" && previous.harness !== "grok") return c.json({ error: "this agent cannot switch profiles" }, 400);
        if (!deps.profiles?.all()[previous.harness].profiles.some((p) => p.id === resumed.profile)) return c.json({ error: "no such profile" }, 404);
        if ((previous.profile?.id ?? DEFAULT_PROFILE) === resumed.profile) return c.json({ terminal: previous, existing: true });
      } else if (!RESUMES.has(previous.harness)) return c.json({ error: `${previous.harness} cannot continue a session` }, 400);
      carried = goesOnWith(previous);
      carriedFrom = previous.profile ?? null;
      const problem = checkTerminalCwd(cwd);
      if (problem) return c.json({ error: problem }, 400);
      // Validate the target's exit before interrupting the old process (a restart's: the profile it runs under).
      const goesTo = isRestart ? previous.profile?.id : resumed.profile;
      if (goesTo && deps.profiles) {
        const way = await exitFor(deps, previous.harness, goesTo, deps.profiles.nameOf(previous.harness, goesTo) ?? goesTo);
        if ("refused" in way) return c.json({ error: way.refused }, way.status);
      }
      // A batch's: looked at again with no await before the stop — while its exit was checked it may have begun a
      // turn, asked something or moved (review #3711 ②).
      const mustBeUnder = batchMoving.get(previous.id);
      if (mustBeUnder !== undefined) {
        const now = host.get(previous.id);
        const why = !now || now.harness !== previous.harness || now.agentSessionId !== agentSessionId || (now.profile?.id ?? DEFAULT_PROFILE) !== mustBeUnder
          ? "已不在这个配置下" : staysPut(now);
        if (why) return c.json({ error: why, skipped: true }, 409);
      }
      await host.stopped(previous.id);
      if (host.get(previous.id)?.status !== "exited") return c.json({ error: "旧进程尚未退出，请稍后重试。" }, 409);
    }
    if (resumed && !RESUMES.has(resumed.harness)) return c.json({ error: `${resumed.harness} cannot continue a session` }, 400);
    if (fork && !FORKS.has(body.data.harness)) return c.json({ error: `${body.data.harness} cannot fork a session` }, 400);
    const openHere = () => host.list().find((x) => x.status !== "exited" && x.harness === body.data.harness && x.agentSessionId === agentSessionId);
    // One session, one writer (docs/terminal-v0.md §5): already open here → that terminal, wherever its folder is now.
    const already = agentSessionId && !fork ? openHere() : undefined;
    if (already) return c.json({ terminal: already, existing: true });

    // Any folder, as in any terminal (docs/terminal-v0.md §2, 2026-09-30); tasks keep control-v0 §2's rules.
    const problem = checkTerminalCwd(cwd);
    if (problem && !resume) return c.json({ error: problem }, 400);
    // A session whose folder is gone (moved, renamed, deleted) goes on in a folder the user picks (docs/terminal-v0.md
    // §5, 2026-10-03, user: 如果会话没了选择新目录继续): said apart from other refusals, with where it may be now.
    if (problem) {
      const known = [...host.list().map((x) => x.cwd), ...(deps.sessions?.list() ?? []).map((x) => x.cwd)];
      return c.json({ error: `会话所在的文件夹 ${cwd} 已不存在。`, folderGone: cwd, ...whereNow(cwd, known) }, 422);
    }
    // Continued somewhere other than where it is listed (the folder it ran in is gone; the user picked this one): said
    // in the audit.
    const listedAt = resumed ? deps.sessions?.find(resumed.harness, resumed.agentSessionId)?.cwd : undefined;
    const movedFrom = listedAt && listedAt !== cwd ? listedAt : undefined;
    // pi goes on with a session only in the folder it began in (it keeps it under that folder and does not move it);
    // started anywhere else it asks, in the terminal, whether to fork it there. In another folder the service asks for
    // the fork itself: a new session there with the whole history, the first one left where it is (§5, 2026-10-11).
    const forks = fork || (body.data.harness === "pi" && movedFrom !== undefined);
    // The profile it starts under (docs/profiles-v0.md §3.3): the one named. Not named — a conversation goes on under
    // the one it last ran under (the Mac's own when none is known, or that one is gone); a new terminal starts under
    // the one last chosen for a new terminal. `Default` is the Mac's own: nothing is set for it.
    // A Codex thread says which model provider it went on with last (sessions/codex.ts): AgentSwitch's own one is a
    // profile's that pays by a key (§3.6). With nothing noted of which (the note was lost, 2026-10-24), it goes on under
    // the only such profile there is; and should it go on under one that pays by no key, Codex is told the user's own
    // provider — else it will not start, the thread's naming one only that kind of terminal defines.
    // What of the Mac's own set-up came since the profile was made is linked into its folder (Codex's, §6.2).
    if (profileHome) deps.profiles?.keepLinked(body.data.harness, wanted);
    // The agent made ready (Codex: its hooks trusted in the folder it runs in, a few seconds at most); the start goes
    // on whatever happens.
    await t.prepare?.(body.data.harness, profileHome ?? undefined).catch(() => undefined);
    // Open in another program → say where, and the client may fork instead.
    if (agentSessionId && !forks) {
      const open = openHere();
      if (open) return c.json({ terminal: open, existing: true });
      const ours = host.list().flatMap((x) => (x.pid && x.status !== "exited" ? [x.pid] : []));
      const other = await t.elsewhere(body.data.harness, agentSessionId, ours).catch(() => null);
      // Always include `elsewhere` and `forkable` so clients can open read-only live view and gate Fork accurately (#6312).
      if (other) {
        const forkable = FORKS.has(body.data.harness);
        return c.json({
          error: forkable ? `会话正在${other.app ?? "其他程序"}中运行` : `会话正在${other.app ?? "其他程序"}中运行，请先在那里退出。`,
          elsewhere: other,
          forkable,
        }, 409);
      }
      // Checked again with nothing awaited before the spawn: two screens resuming at once get one terminal.
      const raced = openHere();
      if (raced) return c.json({ terminal: raced, existing: true });
    }
    // One that pays by a key (§3.6): the agent is told where to send it and asks for the key itself. Codex's has no
    // folder of its own.
    const paid = deps.profiles?.apiOf(body.data.harness, wanted) ?? null;
    const payment = paid ? { api: { ...(paid.baseUrl ? { baseUrl: paid.baseUrl } : {}), ...(paid.model ? { model: paid.model } : {}), ...(paid.models?.length ? { models: paid.models } : {}), ...(paid.wire ? { wire: paid.wire } : {}) } } : {};
    if (wanted !== DEFAULT_PROFILE && !profileHome && !paid) return c.json({ error: "no such profile" }, 400);
    const color = wanted !== DEFAULT_PROFILE ? deps.profiles!.colorOf(body.data.harness, wanted) : null;
    const quiet = wanted !== DEFAULT_PROFILE && deps.profiles!.telemetryOff(body.data.harness, wanted);
    let profile: { id: string; name: string; home?: string; isolated?: true; proxy?: string; exit?: { ip: string; place: string | null }; browserKey?: string; color?: string; api?: { baseUrl?: string; model?: string; models?: readonly string[]; wire?: Wire }; telemetryOff?: true } | null =
      wanted !== DEFAULT_PROFILE ? { id: wanted, name: deps.profiles!.nameOf(body.data.harness, wanted) ?? wanted, ...(target?.isolated ? { isolated: true as const } : {}), ...(profileHome ? { home: profileHome } : {}), ...(color ? { color } : {}), ...(quiet ? { telemetryOff: true as const } : {}),
        ...payment } : null;
    // A profile with a proxy of its own: before anything is started under it, the proxy is asked where it lets
    // `Default` with settings of its own. One with a key alone goes on in the shared browser, as without it.
    const ownDefault = Boolean(profileHome || deps.profiles?.proxyOf(body.data.harness, wanted) || deps.profiles?.sessionKeyOf(body.data.harness, wanted));
    if (!profile && (ownDefault || paid)) profile = { id: wanted, name: "Default", ...(profileHome ? { home: profileHome } : {}), ...payment };
    // traffic out. One that does not answer starts nothing — the agent is not let out another way (§4).
    if (profile) {
      const way = await exitFor(deps, body.data.harness, wanted, profile.name);
      if ("refused" in way) return c.json({ error: way.refused }, way.status);
      profile = { ...profile, ...way };
      // A browser of its own goes with a folder of its own or a proxy of its own: without either, the shared browser,
      // and the system's for a page the agent asks to have opened.
      if (wanted === DEFAULT_PROFILE ? !ownDefault : !profile.home && !profile.proxy) delete profile.browserKey;
    }
    // A profile nobody is signed in to starts at its sign-in (docs/profiles-v0.md §3.1), not at a prompt that cannot
    // answer. Asked of the agent itself; when it does not say, nothing is assumed.
    // Only one that signs in with an account: one that pays by a key has nobody to sign in.
    const account = profile && deps.profiles!.kindOf(body.data.harness, wanted) === "subscription";
    const signIn = Boolean(profile?.home && account && (await t.signedIn?.(body.data.harness, profile.home, profile.isolated).catch(() => null)) === false);
    // The record goes to the profile it goes on under, under a new id (profiles/context.ts). Only now — nobody writes it any more (the terminal it ran in has
    // ended, no other program has it open) and everything that may still refuse the start has been asked (the
    // profile's proxy, its sign-in): a start that is refused leaves the record where it was.
    /** Puts a moved Claude Code record back where it was, under its old id, with what follows the id: for a start
     *  that failed, so that the old terminal kept can be continued again (review #3712). */
    let undoMove: (() => string) | null = null;
    const putBack = (): string => { const undo = undoMove; undoMove = null; return undo ? undo() : ""; };
    if (transfer && transcript) {
      const was = agentSessionId!;
      const wasUnder = deps.profiles!.sessionProfile("claude-code", was);
      let now: string;
      try { now = moveClaudeSession(transcript, deps.profiles!.claudeProjectsOf(wanted)); }
      catch { return c.json({ error: "无法移动会话记录；原记录未改动。" }, 409); }
      agentSessionId = now;
      let renamed = false;
      // Known the moment the file has moved, whatever fails after (review #3717 ②). The file first, by itself: where
      // it is decides what is said; who it is noted under and its name and seats each go back as far as they can.
      undoMove = () => {
        try { moveClaudeSession(join(deps.profiles!.claudeProjectsOf(wanted), basename(dirname(transcript)), `${now}.jsonl`), deps.profiles!.claudeProjectsOf(previousProfile ?? DEFAULT_PROFILE), was); }
        catch { return `会话记录留在新配置下（会话 ${now}），可从历史会话恢复`; }
        try { deps.profiles!.noteSession("claude-code", was, wasUnder); deps.profiles!.noteSession("claude-code", now, null); } catch { /* noted again when it next runs */ }
        if (renamed) { try { t.reidentified?.("claude-code", now, was); } catch { /* the name is asked for again */ } }
        return "";
      };
      try { deps.profiles!.noteSession("claude-code", now, wanted); }
      catch { const left = putBack(); return c.json({ error: left || "无法登记会话记录；原记录已还原。" }, 409); }
      // What is kept here by the session's id (the user's own name for it) follows it.
      try { t.reidentified?.("claude-code", was, now); renamed = true; } catch { /* the name is asked for again */ }
    }
    if (threadMove && transcript) {
      try {
        moveCodexSession(transcript, deps.profiles!.codexSessionsOf(wanted), (name) => codexFileOf(name, agentSessionId!));
        deps.profiles!.noteSession("codex", agentSessionId!, wanted);
      } catch { return c.json({ error: "无法移动会话记录；原记录未改动。" }, 409); }
    }
    if (grokMove && transcript) {
      const id = agentSessionId!;
      const wasUnder = deps.profiles!.sessionProfile("grok", id);
      let moved: MovedGrokSession;
      try { moved = moveGrokSession(transcript, deps.profiles!.grokSessionsOf(wanted)); }
      catch { return c.json({ error: "无法移动会话记录；原记录未改动。" }, 409); }
      undoMove = () => {
        try { rollbackGrokMove(moved); }
        catch { return `会话记录留在新配置下（会话 ${id}），可从历史会话恢复`; }
        try { deps.profiles!.noteSession("grok", id, wasUnder); } catch { /* noted again when it next runs */ }
        return "";
      };
      try { deps.profiles!.noteSession("grok", id, wanted); }
      catch { const left = putBack(); return c.json({ error: left || "无法登记会话记录；原记录已还原。" }, 409); }
    }
    // Its model only between profiles that offer the same (none that pays by a key: that one's are its address's).
    const byKey = (id: string | null | undefined) => deps.profiles?.kindOf(body.data.harness, id ?? DEFAULT_PROFILE) === "api";
    // Continue As: the one the service finds, whatever a screen sent (review #2287); a resume, the one asked for.
    // A restart stays under the same profile: its model goes on whatever kind it is (review #4071 ③).
    // `Default` may have been given a key, or had it taken away, since the terminal gone on from was started: its model
    // is then the other's.
    const wasKeyed = carriedFrom?.keyed === true;
    const same = isRestart ? wanted !== DEFAULT_PROFILE || wasKeyed === Boolean(paid) : !byKey(previousProfile) && !byKey(wanted) && !wasKeyed;
    const asked = carried ? (same ? carried.model : undefined) : body.data.model;
    // The same of a conversation gone on with by a model somebody remembered (a room's seat, a screen's list).
    const foreign = resume && !carried && wanted === DEFAULT_PROFILE && asked
      && (paid ? Boolean(paid.models?.length) && ![paid.model, ...paid.models!].includes(bareModel(asked)) : asked !== bareModel(asked));
    const model = foreign ? undefined : asked;
    const mode = carried?.mode ?? body.data.mode;
    const inBatch = Boolean(resumed?.switchFrom && batchMoving.has(resumed.switchFrom));
    try {
      const info = await host.spawn({ harness: body.data.harness, cwd, ...(body.data.trust === false ? { trust: false as const } : {}), ...(profile ? { profile } : {}), ...(signIn ? { signIn: true as const } : {}), ...(model ? { model } : {}), ...(body.data.effort ? { effort: body.data.effort } : {}), ...(agentSessionId ? { resume: agentSessionId, ...(forks ? { fork: forks } : {}) } : {}),
        ...(resumed?.title ? { name: resumed.title } : {}), ...(mode ? { mode } : {}),
        ...(provider === CODEX_KEY_PROVIDER && !paid ? { ownProvider: true as const } : {}),
        allowBypass: true,
        // A batch's is not followed by room seats until it has started (review #3715 ①).
        ...(inBatch ? { startingRecover: true } : {}),
        ...(body.data.cols ? { cols: body.data.cols } : {}), ...(body.data.rows ? { rows: body.data.rows } : {}) });
      // Its process runs on the moved record: only a batch's start found to fail later puts it back, never an
      // error after this one (review #3720).
      if (!inBatch) undoMove = null;
      // What a new terminal was started under is what the next one is offered first.
      if (!resume && body.data.profile) { try { deps.profiles?.setCurrent(body.data.harness, body.data.profile); } catch { /* it started all the same */ } }
      audit.record({ terminal: info.id, action: resume ? "resume" : "create", via: via(c), detail: { harness: info.harness, cwd, model: info.model, effort: info.effort, mode: info.mode, ...(resume ? { fork: forks } : {}), ...(movedFrom ? { movedFrom } : {}) } });
      deps.onTerminalClientActivity?.(info.id, remoteCaller(c.env));
      // A batch's: the old terminal goes only once the new one has really started; one that exits or never gets
      // ready is ended and taken away, the old (stopped) one stays to be continued again (review #3711 ①).
      if (inBatch) {
        const outcome = await waitReady(info.id, t.recoverWaitMs ?? 15_000);
        if (outcome !== "ready") {
          if (host.get(info.id) && host.get(info.id)?.status !== "exited") await host.stopped(info.id).catch(() => undefined);
          if (host.get(info.id)) { try { host.remove(info.id); } catch { /* already gone */ } }
          const left = putBack();
          const said = outcome === "timeout" ? "新终端启动超时，旧终端已保留（已结束），可再续接" : "新终端启动失败，旧终端已保留（已结束），可再续接";
          return c.json({ error: left ? `${said}；${left}` : said }, outcome === "timeout" ? 504 : 502);
        }
        // Started: the record stays where it went, whatever happens next (review #3717 ①).
        undoMove = null;
        host.confirmRecover(info.id);
        // The old one may have been taken away by the user meanwhile: the move went through all the same (review #3715 ②).
        if (host.get(resumed!.switchFrom!)) { try { host.remove(resumed!.switchFrom!); } catch { /* already gone */ } }
        return c.json({ terminal: host.get(info.id) ?? info }, 201);
      }
      // The old one may have been taken away by the user meanwhile (review #3720).
      if (resumed?.switchFrom && host.get(resumed.switchFrom)) { try { host.remove(resumed.switchFrom); } catch { /* already gone */ } }
      return c.json({ terminal: info }, 201);
    } catch (err) {
      // Not started (refused before its process ran): the record goes back to where it was.
      const left = putBack();
      if (left && err instanceof TerminalError) return c.json({ error: `${err.message}；${left}` }, STATUS[err.code]);
      return failed(c, err);
    }
  };
  // Serialize starts of a given session, including the stop/continue interval of Continue As and ChatGPT handoff (#7310).
  const starting = sessionLocks(deps);
  const start = async (c: Context, resume: boolean) => {
    const request = (await c.req.raw.clone().json().catch(() => ({})) ?? {}) as { harness?: string; agentSessionId?: string };
    const key = resume ? `${request.harness}:${request.agentSessionId}` : null;
    // In-process restore belonging to the active in-place agy rewind passes through under the outer lock (#7690/#7691).
    if (key && starting.has(key) && deps.seatRewind?.takeResume?.(key)) return await startUnlocked(c, resume);
    if (key && starting.has(key)) return c.json({ error: "此会话正在恢复、退回或切换配置，请稍后重试。" }, 409);
    if (key) starting.add(key);
    try { return await startUnlocked(c, resume); }
    finally { if (key) starting.delete(key); }
  };
  app.post("/terminals", (c) => start(c, false));
  app.post("/terminals/resume", (c) => start(c, true));

  // Continue As for every terminal of one profile at once (user #3702/#3704: 相当于批量continue as). Without
  // `confirmed`: what would move and what is left as it is, and why. With it and the `ids` that list showed: each
  // one still fit to move goes on under `to` through `/terminals/resume`, one after the other (the next is stopped
  // only once the one before has started again); each says how it went, a failed one keeps its old terminal.
  const BatchContinueAs = z.object({
    harness: z.enum(["claude-code", "codex", "agy", "grok"]),
    from: z.string().regex(/^[a-z0-9]{6,16}$|^default$/),
    to: z.string().regex(/^[a-z0-9]{6,16}$|^default$/),
    confirmed: z.boolean().optional(),
    ids: z.array(z.string().min(1).max(80)).max(200).optional(),
    cols: Size.cols.optional(),
    rows: Size.rows.optional(),
  }).strict();
  const BATCH_CONFIRM = "这些终端会结束当前进程，带着旧上下文在新配置下接着同一段对话；正在干活或等你回答的不会动";
  let batching = false;
  app.post("/terminals/continue-as", async (c) => {
    const body = await parseBody(c, BatchContinueAs);
    if (!body.ok) return c.json({ error: body.error }, 400);
    const { harness, from, to } = body.data;
    if (from === to) return c.json({ error: "from and to are the same profile" }, 400);
    const known = deps.profiles?.all()[harness].profiles ?? [];
    if (to !== DEFAULT_PROFILE && !known.some((p) => p.id === to)) return c.json({ error: "no such profile" }, 404);
    const ofFrom = () => host.list().filter((x) => x.harness === harness && (x.profile?.id ?? DEFAULT_PROFILE) === from);
    const plan = () => {
      const moves: { id: string; name: string }[] = [], skipped: { id: string; name: string; reason: string }[] = [];
      for (const x of ofFrom()) {
        const why = staysPut(x);
        if (why) { if (x.status !== "exited") skipped.push({ id: x.id, name: x.name, reason: why }); }
        else moves.push({ id: x.id, name: x.name });
      }
      return { moves, skipped };
    };
    if (!body.data.confirmed) return c.json({ ...plan(), confirm: BATCH_CONFIRM });
    if (!body.data.ids) return c.json({ error: "ids: the terminals the list showed" }, 400);
    if (batching || restarting) return c.json({ error: "上一批还在切换，请稍后重试。" }, 409);
    batching = true;
    try {
      const results: ({ id: string; name: string; ok: true; terminal: string } | { id: string; name: string; ok: false; error: string })[] = [];
      for (const id of new Set(body.data.ids)) {
        // Looked at again just before: it may have begun a turn, asked something, ended or moved since the list.
        const x = host.get(id);
        const why = !x ? "已不在" : x.harness !== harness || (x.profile?.id ?? DEFAULT_PROFILE) !== from ? "已不在这个配置下" : staysPut(x);
        if (!x || why) { results.push({ id, name: x?.name ?? id, ok: false, error: why ?? "已不在" }); continue; }
        const resume = { harness, cwd: x.cwd, agentSessionId: x.agentSessionId!, title: x.name, profile: to, switchFrom: x.id, allowContextTransfer: true,
          ...(body.data.cols ? { cols: body.data.cols } : {}), ...(body.data.rows ? { rows: body.data.rows } : {}) };
        batchMoving.set(x.id, from);
        let answer: Response;
        try { answer = await app.request("/terminals/resume", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(resume) }, c.env); }
        finally { batchMoving.delete(x.id); }
        const said = (await answer.json().catch(() => ({}))) as { terminal?: { id?: string }; error?: string };
        if (answer.ok && said.terminal?.id) results.push({ id, name: x.name, ok: true, terminal: said.terminal.id });
        else results.push({ id, name: x.name, ok: false, error: said.error ?? `HTTP ${answer.status}` });
      }
      audit.record({ terminal: "*", action: "continue-as", via: via(c), detail: { harness, from, to, moved: results.filter((r) => r.ok).length, failed: results.filter((r) => !r.ok).length } });
      return c.json({ results });
    } finally { batching = false; }
  });

  // Restarted on the agent's version there is now (user #4059: an agent updated while terminals still run the old
  // one). Without `confirmed`: the terminals that run an older build (`outdated`), or those in `ids`, and which are
  // left as they are and why. With it and `ids`: each one at rest is ended and goes on with the same session under the
  // same profile, mode and model, one after the other; a busy one (working, asking) is restarted as soon as it rests
  // (`restartPending`), unless `now` — then it is not touched and said so. Each says how it went; a failed one keeps
  // its old (ended) terminal, to be continued again.
  const RestartBody = z.object({
    ids: z.array(z.string().min(1).max(80)).max(200).optional(),
    confirmed: z.boolean().optional(),
    now: z.boolean().optional(),
    cols: Size.cols.optional(),
    rows: Size.rows.optional(),
  }).strict();
  /** Why a terminal is not restarted at all (a busy one waits instead): an English code and words. */
  const cannotRestart = (x: TerminalInfo): { code: string; reason: string } | null => {
    if (x.status === "exited") return { code: "exited", reason: "Ended" };
    if (!x.agentSessionId) return { code: "no-session", reason: "No session yet" };
    if (x.attachedBg) return { code: "viewer", reason: "A background session's viewer" };
    if (x.startingRecover) return { code: "starting", reason: "Starting" };
    if (x.acp) return { code: "acp", reason: "Driven over ACP" };
    if (!RESUMES.has(x.harness)) return { code: "no-resume", reason: "This agent cannot continue a session" };
    return null;
  };
  const busy = (x: TerminalInfo): { code: string; reason: string } | null =>
    x.status === "working" ? { code: "working", reason: "Working" } : x.status === "waiting" ? { code: "waiting", reason: "Waiting for you" } : null;
  /** Terminals to restart once they rest, by id; looked at every `RESTART_LOOK_MS`. */
  const restartWhenIdle = new Set<string>();
  /** Terminals whose restart was given up (`…/restart/cancel`) while a batch was under way: the batch leaves them as
   *  they are when it comes to them (review #4116 ①). Emptied when the batch ends. */
  const givenUp = new Set<string>();
  let restarting = false;
  type RestartResult = { id: string; name: string; ok: true; terminal: string } | { id: string; name: string; ok: false; code: string; error: string } | { id: string; name: string; ok: false; pending: true; code: string; error: string };
  const restartOne = async (id: string, size: { cols?: number; rows?: number }, env: unknown): Promise<RestartResult> => {
    const x = host.get(id);
    if (!x) return { id, name: id, ok: false, code: "gone", error: "No longer there" };
    const why = cannotRestart(x) ?? busy(x);
    if (why) return { id, name: x.name, ok: false, ...why, error: why.reason };
    const own = x.profile?.id ?? DEFAULT_PROFILE;
    const resume = { harness: x.harness, cwd: x.cwd, agentSessionId: x.agentSessionId!, title: x.name, switchFrom: x.id,
      ...(size.cols ? { cols: size.cols } : {}), ...(size.rows ? { rows: size.rows } : {}) };
    batchMoving.set(x.id, own);
    restartAsked.add(x.id);
    let answer: Response;
    try { answer = await app.request("/terminals/resume", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(resume) }, env as never); }
    finally { batchMoving.delete(x.id); restartAsked.delete(x.id); }
    const said = (await answer.json().catch(() => ({}))) as { terminal?: { id?: string }; error?: string; skipped?: boolean };
    if (answer.ok && said.terminal?.id && said.terminal.id !== x.id) return { id, name: x.name, ok: true, terminal: said.terminal.id };
    return { id, name: x.name, ok: false, code: said.skipped ? "busy" : "failed", error: said.error ?? `HTTP ${answer.status}` };
  };
  /** A restart refused because its terminal began a turn or asked something again while its profile's exit was
   *  checked: the old one is kept, and it waits for its next rest — only the same terminal on the same session and
   *  profile, still fit to be restarted and busy now; one that changed session or failed to start is not queued again
   *  (review #4078, #4080). */
  const waitAgain = (before: TerminalInfo, done: RestartResult): RestartResult => {
    if (done.ok || "pending" in done || !["busy", "working", "waiting"].includes(done.code)) return done;
    const x = host.get(before.id);
    if (!x || x.harness !== before.harness || x.agentSessionId !== before.agentSessionId || (x.profile?.id ?? DEFAULT_PROFILE) !== (before.profile?.id ?? DEFAULT_PROFILE) || cannotRestart(x)) return done;
    const now = busy(x);
    if (!now) return done;
    restartWhenIdle.add(x.id);
    host.markRestart(x.id, true);
    return { id: x.id, name: x.name, ok: false, pending: true, ...now, error: "Restarted once it rests" };
  };
  const RESTART_LOOK_MS = t.restartLookMs ?? 2000;
  const lookRestarts = async () => {
    if (restarting || batching || restartWhenIdle.size === 0) return;
    restarting = true;
    try {
      for (const id of [...restartWhenIdle]) {
        // Given up meanwhile (while the one before restarted): not done (review #4071 ①).
        if (!restartWhenIdle.has(id)) continue;
        const x = host.get(id);
        if (!x || cannotRestart(x)) { restartWhenIdle.delete(id); host.markRestart(id, false); continue; }
        if (busy(x)) continue;
        restartWhenIdle.delete(id);
        host.markRestart(id, false);
        const done = waitAgain(x, await restartOne(id, {}, undefined));
        if ("pending" in done) continue;
        audit.record({ terminal: done.ok ? done.terminal : id, action: "restart", via: "service", detail: { from: id, ok: done.ok, ...(done.ok ? {} : { error: done.error }), waited: true } });
      }
    } finally { restarting = false; givenUp.clear(); }
  };
  const restartTimer = setInterval(() => { void lookRestarts(); }, RESTART_LOOK_MS);
  restartTimer.unref();
  app.post("/terminals/restart", async (c) => {
    const body = await parseBody(c, RestartBody);
    if (!body.ok) return c.json({ error: body.error }, 400);
    const chosen = body.data.ids ? [...new Set(body.data.ids)].map((id) => host.get(id)).filter((x): x is TerminalInfo => Boolean(x)) : host.list().filter((x) => x.outdated);
    if (!body.data.confirmed) {
      const restarts: { id: string; name: string; outdated: boolean }[] = [], waits: { id: string; name: string; code: string; reason: string }[] = [], skipped: { id: string; name: string; code: string; reason: string }[] = [];
      for (const x of chosen) {
        const no = cannotRestart(x);
        if (no) { if (x.status !== "exited") skipped.push({ id: x.id, name: x.name, ...no }); continue; }
        const later = busy(x);
        if (later) waits.push({ id: x.id, name: x.name, ...later });
        else restarts.push({ id: x.id, name: x.name, outdated: Boolean(x.outdated) });
      }
      return c.json({ restarts, waits, skipped, confirm: "Each one is ended and goes on with the same conversation on the version installed now; busy ones are restarted once they rest" });
    }
    if (!body.data.ids) return c.json({ error: "ids: the terminals the list showed" }, 400);
    if (batching || restarting) return c.json({ error: "Another batch is under way, try again in a moment" }, 409);
    restarting = true;
    try {
      const results: RestartResult[] = [];
      for (const id of new Set(body.data.ids)) {
        const x = host.get(id);
        if (givenUp.has(id)) { results.push({ id, name: x?.name ?? id, ok: false, code: "cancelled", error: "Cancelled" }); continue; }
        const later = x && !cannotRestart(x) ? busy(x) : null;
        if (x && later && !body.data.now) {
          restartWhenIdle.add(id);
          host.markRestart(id, true);
          results.push({ id, name: x.name, ok: false, pending: true, ...later, error: "Restarted once it rests" });
          continue;
        }
        const done = await restartOne(id, { ...(body.data.cols ? { cols: body.data.cols } : {}), ...(body.data.rows ? { rows: body.data.rows } : {}) }, c.env);
        results.push(x && !body.data.now ? waitAgain(x, done) : done);
      }
      audit.record({ terminal: "*", action: "restart", via: via(c), detail: { restarted: results.filter((r) => r.ok).length, pending: results.filter((r) => "pending" in r).length, failed: results.filter((r) => !r.ok && !("pending" in r)).length } });
      return c.json({ results });
    } finally { restarting = false; givenUp.clear(); }
  });
  // A wait for rest given up (the user changed their mind).
  app.post("/terminals/:id/restart/cancel", (c) => {
    const id = c.req.param("id");
    if (!host.get(id)) return c.json({ error: "not found" }, 404);
    // Already being restarted: past giving up.
    if (restartAsked.has(id)) return c.json({ error: "Already restarting" }, 409);
    restartWhenIdle.delete(id);
    if (restarting) givenUp.add(id);
    host.markRestart(id, false);
    return c.json({ ok: true });
  });

  // Execute an actionable ScreenNotice button (e.g. Claude Code background-running recovery: attach / stop-resume / fork, #2939).
  const NoticeActionBody = z.object({
    noticeId: z.string().min(1).max(64),
    action: z.string().min(1).max(64),
    confirmed: z.boolean().optional(),
    cols: Size.cols.optional(),
    rows: Size.rows.optional(),
  }).strict();
  const BG_STOP_CONFIRM = "会停掉它手上正在干的活，对话保留";
  const acting = new Set<string>();
  app.post("/terminals/:id/notice-action", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, NoticeActionBody);
    if (!body.ok) return c.json({ error: body.error }, 400);
    const old = host.get(id);
    if (!old) return c.json({ error: "not found" }, 404);
    const { noticeId, action, confirmed } = body.data;
    if (noticeId !== BG_RUNNING_NOTICE || (action !== "attach" && action !== "stop-resume" && action !== "fork")) {
      return c.json({ error: "不支持的提示操作" }, 400);
    }
    const bg = host.bgRunningOf(id);
    if (!bg || !CLAUDE_BG_ID.test(bg.bgId)) return c.json({ error: "该终端当前没有可恢复的后台会话提示" }, 409);
    if (action === "attach" && bg.stopped) return c.json({ error: "后台会话已停，请直接点恢复对话或复制一份" }, 409);
    if (action === "stop-resume" && !bg.stopped && confirmed !== true) {
      return c.json({ error: BG_STOP_CONFIRM, confirmRequired: true }, 400);
    }
    if (acting.has(id)) return c.json({ error: "操作正在进行中，请稍后重试" }, 409);
    const sessionKey = action !== "attach" ? `claude-code:${bg.sessionId}` : null;
    if (sessionKey && starting.has(sessionKey)) return c.json({ error: "此会话正在恢复或切换配置，请稍后重试" }, 409);
    acting.add(id);
    if (sessionKey) starting.add(sessionKey);
    let stoppedNow = bg.stopped;
    const noteFail = (msg: string) => {
      host.setNotice(id, { id: BG_RUNNING_NOTICE, text: msg, at: Date.now(), actions: stoppedNow ? BG_STOPPED_ACTIONS : BG_RUNNING_ACTIONS });
    };
    try {
      const wanted = old.profile?.id ?? DEFAULT_PROFILE;
      const profileHome = deps.profiles?.homeOf("claude-code", wanted) ?? null;
      const target = deps.profiles?.all()["claude-code"].profiles.find((p) => p.id === wanted);
      if (wanted !== DEFAULT_PROFILE && !target) {
        noteFail("原配置已不存在，旧终端已保留");
        return c.json({ error: "no such profile" }, 400);
      }
      const paid = deps.profiles?.apiOf("claude-code", wanted) ?? null;
      const payment = paid ? { api: { ...(paid.baseUrl ? { baseUrl: paid.baseUrl } : {}), ...(paid.model ? { model: paid.model } : {}), ...(paid.models?.length ? { models: paid.models } : {}), ...(paid.wire ? { wire: paid.wire } : {}) } } : {};
      if (wanted !== DEFAULT_PROFILE && !profileHome && !paid) {
        noteFail("原配置已不存在，旧终端已保留");
        return c.json({ error: "no such profile" }, 400);
      }
      const color = wanted !== DEFAULT_PROFILE ? deps.profiles!.colorOf("claude-code", wanted) : null;
      const quiet = wanted !== DEFAULT_PROFILE && deps.profiles!.telemetryOff("claude-code", wanted);
      let profile: { id: string; name: string; home?: string; isolated?: true; proxy?: string; exit?: { ip: string; place: string | null }; browserKey?: string; color?: string; api?: { baseUrl?: string; model?: string; models?: readonly string[]; wire?: Wire }; telemetryOff?: true } | null =
        wanted !== DEFAULT_PROFILE ? { id: wanted, name: deps.profiles!.nameOf("claude-code", wanted) ?? wanted, ...(target?.isolated ? { isolated: true as const } : {}), ...(profileHome ? { home: profileHome } : {}), ...(color ? { color } : {}), ...(quiet ? { telemetryOff: true as const } : {}),
          ...payment } : null;
      const ownDefault = Boolean(profileHome || deps.profiles?.proxyOf("claude-code", wanted) || deps.profiles?.sessionKeyOf("claude-code", wanted));
      if (!profile && (ownDefault || paid)) {
        profile = { id: wanted, name: "Default", ...(profileHome ? { home: profileHome } : {}), ...payment };
      }
      if (profile) {
        const way = await exitFor(deps, "claude-code", wanted, profile.name);
        if ("refused" in way) {
          noteFail("原配置的代理出口不可用，旧终端已保留，可重试或改选其他方式");
          return c.json({ error: way.refused }, way.status);
        }
        profile = { ...profile, ...way };
        if (wanted === DEFAULT_PROFILE ? !ownDefault : !profile.home && !profile.proxy) delete profile.browserKey;
      }
      if (action === "stop-resume") {
        const already = host.list().find((x) => x.status !== "exited" && x.harness === "claude-code" && x.agentSessionId === bg.sessionId);
        if (already) return c.json({ terminal: already, existing: true });
        if (!stoppedNow) {
          const stopFn = t.stopClaudeBg ?? ((bgId: string, opts: { readonly cwd: string; readonly configHome?: string }) => defaultStopClaudeBg("claude", bgId, opts));
          const stopped = await stopFn(bg.bgId, { cwd: old.cwd, ...(profileHome ? { configHome: profileHome } : {}) });
          if (!stopped.ok) {
            noteFail("停掉后台会话失败，旧终端已保留，可重试或改选其他方式");
            return c.json({ error: "停掉后台会话失败，旧终端已保留，可重试或改选其他方式" }, 502);
          }
          stoppedNow = true;
          host.markBgStopped(id);
        }
      }
      const cols = body.data.cols ?? old.cols;
      const rows = body.data.rows ?? old.rows;
      let info: TerminalInfo;
      try {
        info = action === "attach"
          ? await host.spawn({ harness: "claude-code", cwd: old.cwd, ...(profile ? { profile } : {}), attachedBg: bg.bgId, startingRecover: true, ...(old.customName ? { name: old.name } : {}), cols, rows })
          : await host.spawn({
              harness: "claude-code",
              cwd: old.cwd,
              ...(profile ? { profile } : {}),
              ...(old.model ? { model: old.model } : {}),
              ...(old.effort ? { effort: old.effort } : {}),
              resume: bg.sessionId,
              ...(action === "fork" ? { fork: true } : {}),
              startingRecover: true,
              ...(old.customName ? { name: old.name } : {}),
              mode: old.mode,
              allowBypass: true,
              cols,
              rows,
            });
      } catch (err) {
        noteFail(stoppedNow ? "后台已停、对话保留，新终端启动失败，可再点恢复" : "操作失败，旧终端已保留，可重试或改选其他方式");
        return failed(c, err);
      }
      // Wait for an explicit startup readiness signal (main SessionStart/AcpSession or interactive prompt/TUI) before
      // deleting the old exited terminal or rebinding room seats (lead #3687, review #3688, #3692, #3696). On exit,
      // removal, or timeout, clean up idempotently and keep the original terminal, its notice, and its seats intact.
      const outcome = await waitReady(info.id, t.recoverWaitMs ?? 5000);
      const safeRemove = (tid: string) => {
        if (!host.get(tid)) return;
        try { host.remove(tid); } catch { /* already removed concurrently */ }
      };
      if (outcome !== "ready") {
        // Wait for the failed/hung process to actually exit (SIGKILL if it ignores SIGHUP) before returning and
        // releasing locks (lead #3691 ②, review #3693).
        if (host.get(info.id) && host.get(info.id)?.status !== "exited") {
          await host.stopped(info.id).catch(() => undefined);
        }
        safeRemove(info.id);
        const msg = stoppedNow
          ? (outcome === "timeout" ? "后台已停、对话保留，新终端启动超时，可再点恢复" : "后台已停、对话保留，新终端启动失败，可再点恢复")
          : (outcome === "timeout" ? "启动超时，旧终端已保留，可重试或改选其他方式" : "启动失败，旧终端已保留，可重试或改选其他方式");
        noteFail(msg);
        return c.json({ error: msg }, outcome === "timeout" ? 504 : 502);
      }
      host.confirmRecover(info.id);
      const confirmed = host.get(info.id) ?? info;
      // Explicitly rebind every active room seat of the exited terminal for `stop-resume` and `fork` (never `attach`,
      // and without relaxing normal `follow.ts` exclusion of forked terminals; lead #2939, review #2940).
      if (action !== "attach" && deps.rooms) {
        const was = seatWasOf(confirmed);
        const ses = seatSessionOf(confirmed);
        for (const { room, seat } of deps.rooms.roomsOf(old.id)) {
          try {
            deps.rooms.rebind(room.id, seat.handle, confirmed.id, was);
            if (ses) deps.rooms.note(room.id, seat.handle, ses);
            deps.roomsChanged?.(room.id);
          } catch { /* taken meanwhile */ }
        }
      }
      audit.record({ terminal: confirmed.id, action: action === "attach" ? "attach" : "resume", via: via(c), detail: { from: old.id, noticeId, noticeAction: action } });
      safeRemove(old.id);
      return c.json({ terminal: confirmed, ...(action === "attach" ? { openTerminalView: true } : {}) }, 201);
    } finally {
      acting.delete(id);
      if (sessionKey) starting.delete(sessionKey);
    }
  });

  app.get("/terminals/:id", (c) => {
    const info = host.get(c.req.param("id"));
    return info ? c.json({ terminal: shown(info, roomOf(info.id)) }) : c.json({ error: "not found" }, 404);
  });

  // The user's own name for a terminal; null or "" goes back to the derived one.
  app.patch("/terminals/:id", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, Rename);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const info = host.rename(id, body.data.name);
      audit.record({ terminal: id, action: "rename", via: via(c) });
      return c.json({ terminal: info });
    } catch (err) { return failed(c, err); }
  });

  // Snapshot (or the missed output, with ?after=<seq>), then output, status, permission requests as they come.
  app.get("/terminals/:id/stream", (c) => {
    const id = c.req.param("id");
    if (!host.get(id)) return c.json({ error: "not found" }, 404);
    const raw = c.req.query("after");
    const after = raw !== undefined && /^\d+$/.test(raw) ? Number(raw) : null;
    // The drawing screen's id (terminal-v0 §1 "尺寸有主"); the page beside a native screen follows without one.
    const screen = c.req.query("screen");
    const by = screen && SCREEN_ID.test(screen) ? screen : null;
    // `view=record`: a screen that shows the session's record instead of the terminal (docs/simple-view-v0.md §4). It
    // gets no screen content, and is told what the agent is doing now and when its record changed. It draws no
    // terminal, so it owns no size.
    const record = c.req.query("view") === "record";
    return streamSSE(c, async (stream) => {
      const queue: TerminalEvent[] = [];
      let wake: (() => void) | null = null;
      let open = true;
      const unsubscribe = host.subscribe(id, record ? null : after, (ev) => {
        if (record ? ev.type === "snapshot" || ev.type === "output" : ev.type === "activity" || ev.type === "progress" || ev.type === "retry" || ev.type === "sent" || ev.type === "choices" || ev.type === "notices" || ev.type === "writing" || ev.type === "meter") return;
        queue.push(ev);
        if (queue.length > MAX_QUEUED) open = false;
        wake?.();
      }, by);
      stream.onAbort(() => { open = false; wake?.(); });
      const heartbeat = setInterval(() => { void stream.write(": ping\n\n").catch(() => undefined); }, deps.sseHeartbeatMs ?? SSE_HEARTBEAT_MS);
      const watch = record && deps.sessions ? watchRecord(host, deps.sessions, id, (rev, session) => { queue.push({ type: "record", rev, session }); wake?.(); if (rev) confirmSent(host, deps.sessions!, id); }, deps.recordWatchMs ?? RECORD_WATCH_MS) : null;
      if (record) {
        const now = host.get(id);
        if (now) {
          queue.push({ type: "activity", activity: now.activity, subagents: now.subagents });
          if (now.progress) queue.push({ type: "progress", progress: now.progress });
          if (now.retry) queue.push({ type: "retry", retry: now.retry });
          if (now.sent.length) queue.push({ type: "sent", replies: now.sent });
          if (now.choices) queue.push({ type: "choices", choices: now.choices });
          if (now.notices.length) queue.push({ type: "notices", notices: now.notices });
          if (now.meter) queue.push({ type: "meter", meter: now.meter });
          const writing = host.writingOf(id);
          if (writing) queue.push({ type: "writing", writing });
        }
      }
      try {
        while (open) {
          for (const ev of coalesce(queue.splice(0))) {
            // Sub-agents as the list gives them: each with what it is doing in words.
            const said = ev.type === "activity" ? { ...ev, subagents: ev.subagents.map((a) => ({ ...a, doing: subagentDoing(a.activity, host.get(id)?.cwd ?? "") })) }
              // What it is writing: `{text, thinking?}`, or `{done: true}` once it is not (as a task's stream says it).
              : ev.type === "writing" ? (ev.writing ?? { done: true })
              : ev;
            await stream.writeSSE({ event: ev.type, data: JSON.stringify(said), ...("seq" in ev ? { id: String(ev.seq) } : {}) });
            if (ev.type === "removed") open = false;
          }
          if (!open) break;
          await new Promise<void>((resolve) => { wake = resolve; if (queue.length || !open) resolve(); });
          wake = null;
        }
      } finally {
        clearInterval(heartbeat);
        watch?.();
        unsubscribe();
      }
    });
  });

  // Another model for the agent (docs/simple-view-v0.md §5.4): its own command typed for the screen, Claude Code only.
  // 409 while it works or waits for an answer; 400 for an agent that chooses in a picker of its own.
  app.post("/terminals/:id/model", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, z.object({ model: ModelId }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { await host.askModel(id, body.data.model); } catch (err) { return failed(c, err); }
    audit.record({ terminal: id, action: "model", via: via(c), detail: { model: body.data.model } });
    return c.json({ ok: true });
  });

  // Another way of asking for the agent (docs/simple-view-v0.md §5.4 “换模式”): Claude Code only, while it rests; the
  // service presses its ⇧Tab and reads its screen until it is there. 409 while it works or waits, or when its screen
  // did not take the key; 400 for a mode this session does not offer (the answer says the one it is in).
  app.post("/terminals/:id/mode", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, z.object({ mode: z.enum(CLAUDE_MODES) }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    // Skipping every permission is chosen on this Mac, where the terminal is started (terminal-v0 §7): not from a phone.
    if (body.data.mode === "bypassPermissions" && remoteCaller(c.env)) return c.json({ error: "bypass is chosen on the Mac" }, 403);
    let mode: string;
    try { mode = await host.askMode(id, body.data.mode); } catch (err) { return failed(c, err); }
    audit.record({ terminal: id, action: "mode", via: via(c), detail: { mode } });
    return c.json({ ok: true, mode });
  });

  // Another thinking level for the agent (terminal-v0 §1 思考强度): Claude Code's own command typed for the screen. One of
  // the levels its current model takes when that is known (the model it reported, else the one it was started with).
  app.post("/terminals/:id/effort", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, z.object({ effort: Effort }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    const info = host.get(id);
    if (!info) return c.json({ error: "not found" }, 404);
    // Each agent's own levels: Claude Code's, pi's thinking levels, Grok's reasoning efforts, Antigravity's. OpenCode's are its model's
    // variants and Codex's its model's reasoning efforts, which their own servers know: checked there.
    const levels: readonly string[] | null = info.harness === "opencode" || info.harness === "codex" ? null : info.harness === "pi" ? PI_THINKING : info.harness === "grok" ? GROK_EFFORTS : info.harness === "agy" ? AGY_EFFORTS : CLAUDE_EFFORTS;
    if (levels && !levels.includes(body.data.effort)) return c.json({ error: `effort: one of ${levels.join(", ")}` }, 400);
    try { await host.askEffort(id, body.data.effort); } catch (err) { return failed(c, err); }
    audit.record({ terminal: id, action: "effort", via: via(c), detail: { effort: body.data.effort } });
    return c.json({ ok: true });
  });

  // Codex's Daybreak switch turned from a screen (docs/simple-view-v0.md §5.8): its own `/daybreak` typed when it
  // stands otherwise, then its server asked until it says so. 400 for a terminal without the switch; 409 while
  // something waits for an answer, or when Codex did not turn it. Codex keeps the choice as its default as well.
  app.post("/terminals/:id/daybreak", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, z.object({ on: z.boolean() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    let on: boolean;
    try { on = await host.askDaybreak(id, body.data.on); } catch (err) { return failed(c, err); }
    t.daybreakTurned?.(on);
    audit.record({ terminal: id, action: "daybreak", via: via(c), detail: { on } });
    return c.json({ ok: true, on });
  });

  // A reply is typed as it is, as a keyboard on the Mac would type it. Until 2026-10-08 it could go through the sealer
  // first (`seal`, the default): a terminal is not behind the credential gate now (docs/profiles-v0.md §8), and a
  // `seal` an older screen still sends is not read.
  app.post("/terminals/:id/input", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, Input);
    if (!body.ok) return c.json({ error: body.error }, 400);
    const info = host.get(id);
    if (!info) return c.json({ error: "not found" }, 404);
    if (info.status === "exited") return c.json({ error: `terminal ${id} has ended` }, 409);
    // An agent that has not begun a session shows a question of its own first — whether to trust the folder. A reply
    // typed into that list answers it: enter takes whichever row the mark is on, which for Codex is "Trust and
    // continue" (docs/simple-view-v0.md §5.17). A row is taken with `/choices`, or on its own screen.
    if (!info.agentSessionId && info.choices) return c.json({ error: "终端正在等你选择，请先在列表中选一项。", code: "choices" }, 409);
    const text = body.data.text;
    // The placeholders in the text that have a file, in order: the text is pasted between them, each file's path on its
    // own (as a file dragged into a Mac terminal), then Enter.
    const byToken = new Map(body.data.attachments.map((a) => [a.token, a]));
    const pieces = byToken.size ? text.split(/(\[(?:Image|File) #\d{1,3}\])/) : [text];
    const used = [...new Set(pieces.filter((p) => byToken.has(p)))];
    // A file by its place here has to be there (a file, or a folder: a terminal types a dragged folder's path too). This
    // node's own screens may name any but AgentSwitch's own credential places; a paired device one its Files column
    // could give it (docs/files-v0.md §7.1: the switch, its scope), and none without the Files column.
    const local = used.filter((t) => byToken.get(t)!.path !== undefined);
    if (local.length && remoteCaller(c.env) && !deps.fileAccess) return c.json({ error: "attachments: a path is this Mac's own to give" }, 403);
    const missing = local.find((t) => !existsSync(byToken.get(t)!.path!));
    if (missing) return c.json({ error: `文件不存在：${byToken.get(missing)!.path}` }, 400);
    if (local.length && deps.fileAccess) {
      const viewer = viewerFor(deps.fileAccess, c.env);
      if (viewer === "files-off") return c.json({ error: "此节点不允许配对的设备读取文件。", code: "files-off" }, 403);
      for (const t of local) {
        const p = byToken.get(t)!.path!;
        const why = attachable(p, viewer);
        if (why === "locked") return c.json({ error: `此处存放 AgentSwitch 的凭据，无法交给 agent：${p}`, code: why }, 403);
        if (why === "scope") return c.json({ error: `不在这台设备的授权范围内：${p}`, code: why }, 403);
        if (why === "permission") return c.json({ error: `AgentSwitch 无权访问：${p}`, code: why }, 403);
        if (why) return c.json({ error: `文件不存在：${p}` }, 400);
      }
    }
    const reusedTokens = used.filter((t) => byToken.get(t)!.reused !== undefined);
    const reusedFiles: Attachment[] = [];
    if (reusedTokens.length) {
      const dir = attachDir(id);
      const missingReused: string[] = [];
      for (const t of reusedTokens) {
        const ref = byToken.get(t)!.reused!;
        const found = reuseIn(dir, ref.name, ref.sha256, true);
        if (found) reusedFiles.push(found);
        else missingReused.push(t);
      }
      if (missingReused.length) {
        return c.json({ error: "附件已不在缓存中，请重新上传", code: "attachment-missing", tokens: missingReused }, 409);
      }
    }
    const staged = used.filter((t) => byToken.get(t)!.upload !== undefined);
    let moved: { name: string; path: string; size: number }[] = [];
    if (staged.length) {
      try { moved = attachTo(id, staged.map((t) => byToken.get(t)!.upload!)); }
      catch (err) { return c.json({ error: (err as Error).message }, 400); }
    }
    const sized = (p: string): number => { try { const st = statSync(p); return st.isFile() ? st.size : 0; } catch { return 0; } };
    const files = [...moved, ...reusedFiles, ...local.map((t) => ({ name: byToken.get(t)!.path!.split("/").pop() ?? "", path: byToken.get(t)!.path!, size: sized(byToken.get(t)!.path!) }))];
    // Typed as a terminal types a dropped file: one word, whatever is in its name.
    const path = new Map([
      ...staged.map((t, i): [string, string] => [t, moved[i]!.path]),
      ...reusedTokens.map((t, i): [string, string] => [t, reusedFiles[i]!.path]),
      ...local.map((t): [string, string] => [t, droppedPath(byToken.get(t)!.path!)]),
    ]);
    const placed = [
      ...staged.map((t, i) => ({ token: t, name: moved[i]!.name, path: moved[i]!.path, size: moved[i]!.size })),
      ...reusedTokens.map((t, i) => ({ token: t, name: reusedFiles[i]!.name, path: reusedFiles[i]!.path, size: reusedFiles[i]!.size })),
    ];
    // A pi just started puts what is entered back into its box and sends nothing ("Startup is still in progress"):
    // it is written once pi takes it (host.ts `takesInput`; docs/terminal-v0.md §3).
    await host.takesInput(id);
    if (host.get(id)?.status === "exited") return c.json({ error: `terminal ${id} has ended` }, 409);
    try {
      // One of the agent's own commands sent: a list its screen puts up next is the person's (`host.byPerson`, user #2547).
      // Words sent: one it puts up next is its own, whatever command came before (review #2630).
      // Unsent text/files (`submit: false`): mark the PTY input dirty so screen draft detection holds back room delivery.
      if (body.data.submit) host.byPerson(id, isAgentCommand(text) ? { command: true } : { plain: true });
      else if (text.length > 0 || files.length > 0) host.byPerson(id, { draft: true });
      // One of the agent's own commands: what its screen says to it is told to the record's screens (it is in no record).
      if (body.data.submit && isAgentCommand(text)) host.commanded(id);
      const bracketed = host.bracketedPaste(id);
      if (!files.length) {
        // (A command of the agent's own, entered: Antigravity's wants a moment before its Enter, `host.command`.)
        if (body.data.submit && isAgentCommand(text) && !text.trim().includes("\n")) await host.command(id, text);
        else host.write(id, replyBytes(text, bracketed, body.data.submit));
      } else {
        for (const piece of pieces) {
          if (!piece) continue;
          host.write(id, replyBytes(path.get(piece) ?? piece, bracketed, false));
          await new Promise((r) => setTimeout(r, PASTE_GAP_MS));
        }
        if (body.data.submit) {
          await new Promise((r) => setTimeout(r, SUBMIT_AFTER_FILES_MS));
          host.write(id, "\r");
        }
      }
    } catch (err) { return failed(c, err); }
    // What was typed and entered shows on the record's screens until the record itself holds it.
    if (body.data.submit) host.replied(id, text, files.length);
    deps.onTerminalClientActivity?.(id, remoteCaller(c.env));
    audit.record({ terminal: id, action: "input", via: via(c), detail: { length: body.data.text.length, files: files.length, bytes: files.reduce((n, f) => n + f.size, 0) } });
    // `sealed`: always none now; older screens read the field. `files`: placed/reused uploads for client cache (#5378).
    return c.json({ ok: true, sealed: 0, attached: files.length, ...(placed.length ? { files: placed } : {}) });
  });

  // Retry of a failed turn, a route of its own and not a field of `/input` (review #4301): a service that does not know
  // it answers 404 and types nothing, where an unknown field would be passed over and the words typed all the same.
  app.post("/terminals/:id/retry", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, RetryFailed);
    if (!body.ok) return c.json({ error: body.error }, 400);
    if (!host.get(id)) return c.json({ error: "not found", code: "gone" }, 404);   // told from a service that has no such route
    let not: Awaited<ReturnType<TerminalHost["retryFailed"]>>;
    try { not = await host.retryFailed(id, body.data); } catch (err) { return failed(c, err); }
    // 409: nothing was sent. 504: it went out and nobody said it was taken.
    if (not?.code === "unknown") audit.record({ terminal: id, action: "input", via: via(c), detail: { retry: "unknown" } });
    if (not) return c.json({ error: not.why, code: not.code }, not.code === "unknown" ? 504 : 409);
    host.replied(id, RETRY_TEXT);
    deps.onTerminalClientActivity?.(id, remoteCaller(c.env));
    audit.record({ terminal: id, action: "input", via: via(c), detail: { retry: true } });
    return c.json({ ok: true });
  });

  // Files for the agent (docs/terminal-v0.md §4; the phone's picture button): staged with POST /uploads, moved out of the
  // project into a folder of this terminal's own, their paths pasted into the agent's prompt as a file dragged into a
  // Mac terminal is (Claude Code turns an image's into [Image #n]). Nothing is sent: the user writes on and sends.
  app.post("/terminals/:id/attach", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, Attach);
    if (!body.ok) return c.json({ error: body.error }, 400);
    const info = host.get(id);
    if (!info) return c.json({ error: "not found" }, 404);
    if (info.status === "exited") return c.json({ error: `terminal ${id} has ended` }, 409);
    let files: Attachment[];
    if (body.data.items) {
      const dir = attachDir(id);
      const reusedByIdx = new Map<number, Attachment>();
      const missingIndices: number[] = [];
      const uploadIndices: number[] = [];
      const uploadIds: string[] = [];
      for (const [i, item] of body.data.items.entries()) {
        if (item.reused) {
          const found = reuseIn(dir, item.reused.name, item.reused.sha256, true);
          if (found) reusedByIdx.set(i, found);
          else missingIndices.push(i);
        } else if (item.upload) {
          uploadIndices.push(i);
          uploadIds.push(item.upload);
        }
      }
      if (missingIndices.length) {
        return c.json({ error: "附件已不在缓存中，请重新上传", code: "attachment-missing", indices: missingIndices }, 409);
      }
      let moved: Attachment[] = [];
      if (uploadIds.length) {
        try { moved = attachTo(id, uploadIds); }
        catch (err) { return c.json({ error: (err as Error).message }, 400); }
      }
      const movedByIdx = new Map(uploadIndices.map((idx, k) => [idx, moved[k]!]));
      files = body.data.items.map((_, i) => reusedByIdx.get(i) ?? movedByIdx.get(i)!);
    } else {
      try { files = attachTo(id, body.data.uploads!); }
      catch (err) { return c.json({ error: (err as Error).message }, 400); }
    }
    try {
      host.byPerson(id, { draft: true });
      host.write(id, replyBytes(`${files.map((f) => f.path).join(" ")} `, host.bracketedPaste(id), false));
    } catch (err) { return failed(c, err); }
    audit.record({ terminal: id, action: "attach", via: via(c), detail: { count: files.length, bytes: files.reduce((n, f) => n + f.size, 0) } });
    return c.json({ files, reusable: true });
  });

  // What `/` offers on the phone: the agent's slash commands in the terminal's folder (read afresh: a command file
  // written a moment ago is there).
  app.get("/terminals/:id/commands", (c) => {
    const info = host.get(c.req.param("id"));
    if (!info) return c.json({ error: "not found" }, 404);
    // Codex's `/daybreak` is a command only where its feature is on: this terminal has the switch, or this Codex and
    // this account offer it (the feature is then enabled at each Codex terminal's start, launch.ts).
    // The agent's own list where a terminal running this program has been read; reading starts now if not (it takes
    // a few seconds and types into the terminal only while it rests with an empty input).
    const live = host.commandsOf(info.id);
    if (!live && (info.harness === "codex" || info.harness === "claude-code")) void host.learnCommands(info.id).catch(() => undefined);
    const commands = slashCommands(info.harness, info.cwd, undefined, live);
    const daybreak = info.harness === "codex" && (info.daybreak !== null || t.offers?.().codex?.daybreak !== undefined);
    return c.json({ commands: daybreak ? withCommand(commands, { name: "daybreak", description: "turn Daybreak on or off" }) : commands });
  });

  // What `@` offers in a reply (docs/simple-view-v0.md §5.5): the files of the folder the agent works in, by name.
  // The folder is the terminal's own, never the caller's; `q` is what was typed after the `@`.
  app.get("/terminals/:id/files", async (c) => {
    const info = host.get(c.req.param("id"));
    if (!info) return c.json({ error: "not found" }, 404);
    const q = (c.req.query("q") ?? "").slice(0, 200);
    if (/[\x00-\x1f]/.test(q)) return c.json({ error: "q: not a name" }, 400);
    return c.json({ files: matchFiles(await folderFiles(info.workdir ?? info.cwd), q) });
  });

  // One row of the list the agent's own screen shows, taken from a screen that shows the record: by its place and its
  // words as that screen had them (409 when the terminal's screen has moved on).
  app.post("/terminals/:id/choices", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, z.object({ pick: z.number().int().min(0).max(60), label: z.string().min(1).max(200) }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { host.byPerson(id, { took: true }); host.choose(id, body.data.pick, body.data.label); } catch (err) { return failed(c, err); }
    deps.onTerminalClientActivity?.(id, remoteCaller(c.env));
    audit.record({ terminal: id, action: "keys", via: via(c), detail: { choice: body.data.pick } });
    return c.json({ ok: true });
  });

  app.post("/terminals/:id/keys", async (c) => {
    const id = c.req.param("id");
    const body = await parseBody(c, Keys);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const ctx = host.keyContext(id);
      // A click outside the screen is a phone that has not heard the size yet: nothing of it is sent.
      const outside = body.data.keys.some((k) => { const m = CLICK.exec(k); return !!m && (Number(m[1]) >= ctx.cols || Number(m[2]) >= ctx.rows); });
      if (outside) return c.json({ error: "click outside the screen" }, 400);
      const bytes = body.data.keys.map((k) => keySequence(k, ctx)).join("");
      // Enter on a list the person opened: the next list of it is theirs too. On anything else it ends what a command
      // of theirs opened (review #2630). Non-viewport keys also mark PTY input dirty for draft safety (#5730).
      host.byPerson(id, { keys: body.data.keys, ...(body.data.keys.includes("enter") ? { took: true } : {}) });
      if (bytes) host.write(id, bytes);
    } catch (err) { return failed(c, err); }
    // Scrolling is not an action worth a line each notch.
    if (!body.data.keys.every((k) => k.startsWith("wheel-"))) {
      deps.onTerminalClientActivity?.(id, remoteCaller(c.env));
      audit.record({ terminal: id, action: "keys", via: via(c), detail: { keys: body.data.keys } });
    }
    return c.json({ ok: true });
  });

  // Keystrokes as they are, from a full keyboard: this Mac's own screens (the web page, the Mac app's window), and
  // another node's when this node lets paired nodes type (docs/mesh-v0.md §10; a phone replies through /input and
  // /keys). A keystroke is not a line in the audit each; a paired node's typing into a terminal is said once a minute.
  const typed = new Map<string, number>();
  app.post("/terminals/:id/write", async (c) => {
    const id = c.req.param("id");
    const remote = remoteCaller(c.env);
    if (remote && !(deps.remoteKeyboard?.() ?? false)) return c.json({ error: "this node does not take keystrokes from paired nodes" }, 403);
    const body = await parseBody(c, Raw);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      host.byPerson(id, { data: body.data.data });
      host.write(id, body.data.data);
    } catch (err) { return failed(c, err); }
    deps.onTerminalClientActivity?.(id, remote);
    if (remote) {
      const key = `${id} ${remote.deviceId}`;
      const now = Date.now();
      if (now - (typed.get(key) ?? 0) >= REMOTE_TYPING_AUDIT_MS) {
        for (const [k, at] of typed) if (now - at >= REMOTE_TYPING_AUDIT_MS) typed.delete(k);
        typed.set(key, now);
        audit.record({ terminal: id, action: "write", via: remote.deviceId, detail: { keyboard: true } });
      }
    }
    return c.json({ ok: true });
  });

  // A screen that just attached asks for a fresh drawing (what a snapshot cannot carry, like links).
  app.post("/terminals/:id/redraw", (c) => {
    try {
      host.redraw(c.req.param("id"));
    } catch (err) { return failed(c, err); }
    return c.json({ ok: true });
  });

  app.post("/terminals/:id/resize", async (c) => {
    const body = await parseBody(c, Resize);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      host.resize(c.req.param("id"), body.data.cols, body.data.rows, body.data.screen ?? null);
    } catch (err) { return failed(c, err); }
    return c.json({ ok: true });
  });

  // Allow or deny; a question is answered instead (terminal-v0 §3 "选择题"): checked against the request, Other's words
  // as they were written (as a reply's are). The audit says the decision and the tool, never answers.
  app.post("/terminals/:id/permissions/:pid", async (c) => {
    const id = c.req.param("id");
    const pid = c.req.param("pid");
    const body = await parseBody(c, Decide);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const request = host.get(id)?.permissions.find((p) => p.id === pid);
      const picks: Record<string, QuestionPick> | undefined = body.data.answers;
      if (picks && request?.questions && body.data.decision === "allow") {
        const wrong = checkPicks(request.questions, picks);
        if (wrong) return c.json({ error: wrong }, 400);
      }
      if (!host.decide(id, pid, body.data.decision, picks)) return c.json({ error: "no such request (answered already?)" }, 404);
      deps.onTerminalClientActivity?.(id, remoteCaller(c.env));
      audit.record({ terminal: id, action: "permission", via: via(c), detail: { decision: body.data.decision, tool: request?.tool ?? null } });
      return c.json(picks ? { ok: true, sealed: 0 } : { ok: true });
    } catch (err) { return failed(c, err); }
  });

  // End the program; the terminal stays listed with its last screen until deleted.
  app.post("/terminals/:id/kill", (c) => {
    const id = c.req.param("id");
    try {
      host.kill(id);
    } catch (err) { return failed(c, err); }
    audit.record({ terminal: id, action: "kill", via: via(c) });
    return c.json({ ok: true });
  });

  // End it if it runs and forget it; ?transcript=1 also deletes the agent's own record of the session (irreversible) —
  // only a record this terminal started (a new session, a fork), never the one it went on writing or one `/resume`d
  // inside it, and only once the agent has exited (else its last writes would make the file again).
  app.delete("/terminals/:id", async (c) => {
    const id = c.req.param("id");
    const transcript = c.req.query("transcript") === "1";
    const wait = c.req.query("wait") === "1";
    const rawExpectedSessionId = c.req.query("expectedSessionId");
    const expectedSessionId = rawExpectedSessionId !== undefined ? rawExpectedSessionId.trim() : null;
    if (rawExpectedSessionId !== undefined && !expectedSessionId) {
      return c.json({ error: "无效的 expectedSessionId 参数。", code: "invalid_expected_session_id" }, 400);
    }
    const before = host.get(id);
    if (expectedSessionId && before && before.agentSessionId !== expectedSessionId) {
      return c.json({ error: "终端已切换到其他会话，已取消关闭。", code: "terminal_session_changed" }, 409);
    }
    if (transcript && before?.resumedFrom && !before.forked) return c.json({ error: "此终端写入的是原会话，关闭时不删除记录。如需删除，请在会话列表中操作。" }, 409);
    try {
      const own = transcript && before ? host.ownSession(id) : null;
      if (own || (wait && before)) await host.stopped(id);
      // For in-place agy rewind (`wait=1` while holding `agy:<id>`), verify the stopped PTY actually exited on the
      // expected session and note any un-noted local seat (including direct `rooms/kit.ts` additions) BEFORE
      // `host.remove(id)` drops `host.get(id)` (#7715, #7717).
      if (wait && before?.harness === "agy" && before.agentSessionId && starting.has(`agy:${before.agentSessionId}`)) {
        const stopped = host.get(id);
        if (!stopped || stopped.status !== "exited" || stopped.agentSessionId !== before.agentSessionId) {
          return c.json({ error: "原终端仍在运行或会话已变更，已取消退回" }, 409);
        }
        const session = seatSessionOf(stopped);
        if (session && deps.rooms) {
          for (const { room, seat } of deps.rooms.roomsOf(id)) {
            if (seat.kind === "session" && !seat.remote && !seat.session) deps.rooms.note(room.id, seat.handle, session);
          }
        }
      }
      const info = host.remove(id);
      // Codex's record names a picture sent to it by its place in this folder: a copy outlives the folder
      // (docs/simple-view-v0.md §4). Claude Code keeps the picture in its own record. A picture that could not be
      // kept: the folder stays, for the sweep at the next start or Settings › Storage to try again (review #1129).
      const sessions = deps.sessions;
      const folder = attachDir(id), ours = () => claims?.owns(folder) ?? false;
      const mayGo = ours() && (info.harness !== "codex" || attachmentsMayGo(folder, sessions ? (f) => sessions.keepPicturesIn(f) : undefined));
      if (mayGo && ours()) rmSync(folder, { recursive: true, force: true });   // asked again: copying took a while (review #4371)
      const removed = own ? deleteTranscript(info.harness, own) : [];
      deps.onTerminalRemoved?.(id);
      audit.record({ terminal: id, action: "delete", via: via(c), detail: { transcript: removed.length } });
      return c.json({ ok: true, transcriptFiles: removed.length });
    } catch (err) { return failed(c, err); }
  });
}

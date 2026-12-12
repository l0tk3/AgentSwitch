/** Terminal sessions the service holds (docs/terminal-v0.md): each one an agent CLI in a pseudo-terminal of its own,
 *  mirrored into a headless terminal so a screen that connects gets the current picture first, then the output as it
 *  comes. Status comes from the agent's hooks where it has them (Claude Code, Codex, Grok, pi's extension), from its
 *  status line (Antigravity) or from a companion beside it (OpenCode's own server), else from output activity. Permission requests from a hook wait here until a screen answers (or the wait runs out and the agent asks
 *  in the terminal). */

import { worthShowing } from "../sessions/titles.js";
import { errorNote } from "../sessions/types.js";
import type { Writing } from "../core/writing.js";
import { randomBytes, randomUUID, timingSafeEqual } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { basename, dirname, isAbsolute, join } from "node:path";
import headless from "@xterm/headless";
import serialize from "@xterm/addon-serialize";
import * as pty from "node-pty";
import { grokCall, grokTitle } from "./grokHooks.js";
import { AGY_STATUS_EVENT, agyInputEmpty, agyStatus } from "./agy.js";
import { attachHeld, endHeld, HoldError, startHeld, type HoldPlace, type Holding } from "./held.js";
import { keySequence, replyBytes, type KeyContext } from "./keys.js";
import { choicesOnScreen, type ScreenChoices } from "./screenChoices.js";
import { retryOnScreen, type ScreenRetry } from "./screenTrouble.js";
import { setupOnScreen } from "./screenSetup.js";
import { screenView } from "./screenView.js";
import { agyMeter, CLAUDE_METER_EVENT, claudeMeter, type TerminalMeter } from "./meter.js";

export const TERMINAL_HARNESSES = ["claude-code", "codex", "opencode", "pi", "grok", "agy"] as const;
export type TerminalHarness = (typeof TERMINAL_HARNESSES)[number];
/** How the agent asks before acting: every time, its own automatic mode, or not at all (bypass). The protected paths
 *  stay closed in every mode (the PreToolUse floor). */
export const PERMISSION_MODES = ["manual", "auto", "bypass"] as const;
export type PermissionMode = (typeof PERMISSION_MODES)[number];
export type TerminalStatus = "working" | "waiting" | "idle" | "exited";
export type PermissionDecision = "allow" | "deny";

/** One question of a Claude Code `AskUserQuestion` call, as the screens draw it (docs/terminal-v0.md §3 "选择题"): its
 *  chip, the question, its options; one to pick or several. A question without options takes only words. */
export type AskQuestion = {
  readonly question: string; readonly header: string; readonly multiSelect: boolean;
  readonly options: readonly { readonly label: string; readonly description: string }[];
};
/** What a screen picked for one question: options by their label, and the words written in Other. */
export type QuestionPick = { readonly labels?: readonly string[] | undefined; readonly other?: string | undefined };

/** A permission request as the screens show it: the tool, one line to read, and the input as the agent gave it.
 *  `questions`: the request is the agent asking (AskUserQuestion), answered with picks instead of allow / deny. */
export type PermissionAsk = {
  readonly id: string; readonly tool: string; readonly summary: string; readonly input: unknown; readonly at: number;
  readonly questions?: readonly AskQuestion[];
};
/** A screen's answer to a request: allow or deny, and a question's answers as Claude Code takes them (question text →
 *  the answer), which go with allow. */
export type PermissionReply = { readonly decision: PermissionDecision; readonly answers?: Readonly<Record<string, string>> };

export type TerminalInfo = {
  readonly id: string;
  readonly harness: TerminalHarness;
  readonly cwd: string;
  /** Where the agent works now: the `cwd` its hook calls carry (it changes as the agent `cd`s), else `cwd`. */
  readonly workdir: string;
  readonly model: string | null;
  /** The model the agent says it is on now (Claude Code, each time it changes: a `/model` in the terminal, one a
   *  screen asked for, a fallback of its own); null until it has said. `model` is what the terminal was started with. */
  readonly modelNow: string | null;
  /** How it asks now, in its own word (`acceptEdits`, `plan` …), once anything says: a hook call's `permission_mode`,
   *  or its screen read after a change asked for here. Null before; `mode` is what it was started with. */
  readonly modeNow: string | null;
  /** What Claude Code offers as your next message (its prompt suggestion: dim words in its empty input), while it
   *  rests and shows one; null otherwise. It is on its screen and nowhere else (docs/simple-view-v0.md §5.6). */
  readonly suggestion: string | null;
  /** How full its context is and how much of the account's 5-hour and 7-day allowances is used, as its status line
   *  said last (Claude Code, meter.ts); null where it has not said. Codex's are in its record. */
  readonly meter: TerminalMeter | null;
  /** A screen can set its model and its level (`POST …/model`, `…/effort`): its agent takes a command for them, or a
   *  companion of this terminal sets them on the agent's own server. False for one that can only say what it is on (a
   *  Codex or an OpenCode started without its server). */
  readonly sets: boolean;
  /** Codex's Daybreak switch for the session it is on (docs/simple-view-v0.md §5.8): on, off; null where there is no
   *  such switch (another agent, a Codex without it, one that runs without its own server) or it has not been read. */
  readonly daybreak: boolean | null;
  /** The thinking level it was started at, in the agent's own word; null: the agent's default. What it is at now is
   *  in its session's record (Claude Code and Codex write it with every turn). */
  readonly effort: string | null;
  readonly mode: PermissionMode;
  /** What the screens call it: the user's own name for it, else a meaningful title the agent set (its current task),
   *  else the folder's name. */
  readonly name: string;
  /** The name is the user's own (a rename), not derived. */
  readonly customName: boolean;
  /** The terminal title the agent set, status glyphs removed ("" when none). */
  readonly title: string;
  readonly status: TerminalStatus;
  readonly pid: number | null;
  readonly cols: number;
  readonly rows: number;
  readonly createdAt: number;
  readonly lastOutputAt: number;
  readonly exitCode: number | null;
  /** The agent's own session id (Claude Code tells it through SessionStart), for resuming and deleting its transcript. */
  readonly agentSessionId: string | null;
  /** The session this terminal was continued from, if any: the same session goes on, unless `forked`. */
  readonly resumedFrom: string | null;
  /** Continued as a fork: a new session with the history of `resumedFrom`. */
  readonly forked: boolean;
  /** Status and permissions come from the agent's hooks or its companion (else status is guessed from output). */
  readonly hooks: boolean;
  /** The agent is spoken to over ACP by AgentSwitch's driver: the terminal shows the conversation as plain text, not
   *  the agent's own screen (docs/acp-v0.md). */
  readonly acp?: boolean;
  readonly permissions: readonly PermissionAsk[];
  /** The tool it is using now (the last one it reported before use, PreToolUse / pi's tool_call) and what on, until
   *  it is idle again; null when it has reported none (the Live Activity's step, assistant-v0 §4). */
  readonly activity: { readonly tool: string; readonly target: string; readonly note?: string } | null;
  /** The turn so far, as the agent's own screen counts it (`workingOnScreen`); null when it says nothing. */
  readonly progress: TurnProgress | null;
  /** What it waits for before it tries its service again, off its own screen (`retryOnScreen`, docs/simple-view-v0.md
   *  §5.26): the simple views say it on the working row with the countdown; null when its screen says nothing of it. */
  readonly retry: TerminalRetry | null;
  /** Its sub-agents at work (Claude Code's SubagentStart … SubagentStop), in the order they started: the tree shows
   *  them under the terminal (docs/terminal-v0.md §1). */
  readonly subagents: readonly Subagent[];
  /** When the status last changed (the Live Activity's clock: working since, waiting since). */
  readonly statusSince: number;
  /** The profile it runs under (docs/profiles-v0.md): its id and its name as it was at the start; null: the
   *  Mac's own (`Default`). */
  readonly profile: { readonly id: string; readonly name: string; /** Where its own proxy let traffic out when this terminal was about to start (§4); absent: it has none, this Mac's way out. */ readonly exit?: { readonly ip: string; readonly place: string | null };
    /** The profile's colour, by its name in the palette (§3.2): the dot the screens mark this terminal with. */ readonly color?: string } | null;
  /** The device the agent says it is (Claude Code's own id for the folder it runs with, docs/profiles-v0.md §3.5);
   *  null: not known (it has not run there yet), or an agent that is not asked. */
  readonly device: string | null;
  /** What the agent's own screen said to commands sent from a screen (`commanded`), the latest last. */
  readonly notices: readonly ScreenNotice[];
  /** A list to choose from that the agent's own screen shows now (`choicesOnScreen`); null when it shows none. */
  readonly choices: ScreenChoices | null;
  /** Replies a screen sent that the agent's record does not hold yet (`replied`): shown at once, as said. */
  readonly sent: readonly SentReply[];
  readonly seq: number;
};

/** What the agent waits for before it tries again: a few words, when (ms since the epoch; null: the line does not
 *  count down), and which try (`3/10`). */
export type TerminalRetry = { readonly text: string; readonly retryAt: number | null; readonly attempt: string | null };

export type Subagent = {
  readonly id: string;
  /** Its kind: Claude Code's `subagent_type` (Explore, code-reviewer, general-purpose…). */
  readonly type: string;
  /** What it was sent to do (the Agent tool's `description`), else its kind. */
  readonly name: string;
  /** The tool it uses now and what on, as the terminal's own `activity`; null before its first. */
  readonly activity: { readonly tool: string; readonly target: string; readonly note?: string } | null;
  readonly since: number;
};

export type TerminalEvent =
  | { readonly type: "snapshot"; readonly seq: number; readonly cols: number; readonly rows: number; readonly data: string }
  | { readonly type: "output"; readonly seq: number; readonly data: string }
  | { readonly type: "status"; readonly status: TerminalStatus }
  | { readonly type: "name"; readonly name: string }
  /** `by`: the screen that owns the size now (docs/terminal-v0.md §1 "尺寸有主"); null when none said who it is. */
  | { readonly type: "resize"; readonly cols: number; readonly rows: number; readonly by: string | null }
  | { readonly type: "permission"; readonly request: PermissionAsk }
  | { readonly type: "permission_resolved"; readonly id: string; readonly decision: PermissionDecision | null }
  /** Every request waiting now, sent on each (re)connect: a screen replaces what it holds (one answered elsewhere
   *  while it was away goes). */
  | { readonly type: "permissions"; readonly requests: readonly PermissionAsk[] }
  | { readonly type: "exit"; readonly code: number | null }
  /** The terminal was deleted: screens close. */
  | { readonly type: "removed" }
  /** The agent is on another model now (Claude Code's PostModelSwitch). */
  | { readonly type: "model"; readonly model: string }
  /** Codex's Daybreak switch stands otherwise now. */
  | { readonly type: "daybreak"; readonly on: boolean }
  /** It asks in another way now (its permission mode). */
  | { readonly type: "mode"; readonly mode: string }
  | { readonly type: "suggestion"; readonly text: string | null }
  /** Its status line said how full the context and the allowances are (meter.ts). */
  | { readonly type: "meter"; readonly meter: TerminalMeter }
  /** What it is doing now changed (the tool, its sub-agents): for a screen that shows the record, not the terminal
   *  (docs/simple-view-v0.md §4). */
  | { readonly type: "activity"; readonly activity: TerminalInfo["activity"]; readonly subagents: readonly Subagent[] }
  /** Its screen answered a command sent from a screen: all that it has said to such commands, the latest last. */
  | { readonly type: "notices"; readonly notices: readonly ScreenNotice[] }
  /** The list its own screen shows to choose from changed (null: it shows none now). */
  | { readonly type: "choices"; readonly choices: ScreenChoices | null }
  /** The replies sent and not yet in the agent's record changed (one sent, one found there, one given up). */
  | { readonly type: "sent"; readonly replies: readonly SentReply[] }
  /** How far the turn has come changed (the count on the agent's own screen), or there is none now: for a screen that
   *  shows the record, beside what it is doing. */
  | { readonly type: "progress"; readonly progress: TurnProgress | null }
  /** What it waits for before it tries its service again changed, or it waits no more (null). */
  | { readonly type: "retry"; readonly retry: TerminalRetry | null }
  /** Its session's record changed (the stream's own, not the host's: it watches the agent's file). */
  /** The record of `session` changed (`rev`, its file's version), or the terminal went to `session`, which has no
   *  file yet (`rev` empty). Only to a record view (api/terminals.ts `watchRecord`). */
  | { readonly type: "record"; readonly rev: string; readonly session: string }
  /** What it is writing now (docs/simple-view-v0.md §5.14): the part of its answer being written, its text so far;
   *  null once it is not (the part is in its record, the turn ended). For a screen that shows the record. */
  | { readonly type: "writing"; readonly writing: Writing | null };

/** What a launcher gets: the new terminal's id and hook token go into the agent's env. */
export type LaunchRequest = {
  readonly id: string; readonly harness: TerminalHarness; readonly cwd: string; readonly model?: string; readonly resume?: string;
  /** How hard it thinks, in the agent's own word for the level (harness/efforts.ts); absent: the agent's default. */
  readonly effort?: string;
  /** Continue `resume` as a new session with its history, instead of the same session. */
  readonly fork?: boolean;
  readonly mode: PermissionMode;
  /** Bypass may be switched on later from inside the terminal (Claude Code's ⇧Tab): started from the Mac only. */
  readonly allowBypass?: boolean;
  /** The folder the agent keeps its sign-in in, for a profile other than the Mac's own (docs/profiles-v0.md §2);
   *  absent: the agent's default. */
  readonly configHome?: string;
  readonly isolated?: true;
  /** The proxy what the agent sends is to leave through: a forwarder of this service on this Mac (docs/profiles-v0.md
   *  §4), as an address with its name and password; absent: this Mac's own way out. */
  readonly proxy?: string;
  /** Through the model traffic gateway (vault/modelGate.ts): its proxy (the scope in it), its CA, the roots with it. */
  readonly gate?: { readonly proxy: string; readonly ca: string; readonly bundle: string };
  /** The profile's own browser, by its key, for the agent's browser tool and for the pages it asks the system to
   *  open (docs/profiles-v0.md §5.1); absent: the shared browser, and the system's own for those pages. */
  readonly browserKey?: string;
  /** Nobody is signed in to its profile (docs/profiles-v0.md §3.1): the agent starts at its sign-in — Claude Code at
   *  `/login`, Codex at its device-code sign-in in front of it (§6.2); absent: it starts at its prompt. */
  readonly signIn?: true;
  /** Its profile pays by a key (docs/profiles-v0.md §3.6): the agent asks this service for the key when it needs it
   *  (hookClient.ts `key`), and is told here where to send it and the model to start on when none is chosen. */
  readonly api?: { readonly name: string; readonly baseUrl?: string; readonly model?: string; /** What the address listed for the key (Codex's catalog, codexCatalog.ts). */ readonly models?: readonly string[] };
  /** Its profile has Claude Code's telemetry off (docs/profiles-v0.md §3.7): `DISABLE_TELEMETRY=1`. */
  readonly telemetryOff?: true;
  /** Codex: the thread it goes on with last ran under a profile that pays by a key (its model provider is
   *  AgentSwitch's own), and this terminal pays by none — it runs under the user's own provider, which Codex is told:
   *  else it refuses to start (`Model provider \`agentswitch\` not found`, 2026-10-24). */
  readonly ownProvider?: true;
  readonly hookToken: string;
};
export type LaunchPlan = { readonly file: string; readonly args: readonly string[]; readonly env: Record<string, string>; readonly hooks: boolean; readonly companion?: Companion;
  /** The program is AgentSwitch's own ACP driver (acpDriver.ts), which speaks to the agent for this terminal: nothing
   *  is read off its screen, and what it is told goes to it as it is (docs/acp-v0.md). */
  readonly acp?: true;
  /** The browser session the agent's bridge was given (kept by a held terminal for the next daemon). */
  readonly browser?: { readonly session: string; readonly token: string; readonly key?: string } };
export type Launcher = (req: LaunchRequest) => LaunchPlan;

/** Runs beside the program and reports for it, for an agent whose status and permission requests live in a server of
 *  its own (OpenCode, opencodeTerminal.ts). Started before the program; it may change how the program starts. */
export type Companion = {
  /** The command line and env to start the program with instead of the plan's, or null to start as planned (then
   *  nothing comes from the companion and the status is guessed). */
  start(): Promise<{ readonly args: readonly string[]; readonly env: Record<string, string> } | null>;
  /** The program runs: report through `link` until stopped. */
  attach(link: CompanionLink): void;
  /** The program has ended or the terminal is gone (called once or more). */
  stop(): void;
  /** The service stops and the terminal is held (docs/terminal-v0.md §10): stop reporting, leave the server running. */
  detach?(): void;
  /** What the next daemon needs to reach the server again (its `meta.json`); null: it cannot (the terminal is taken up
   *  without its companion). */
  keep?(): Record<string, unknown> | null;
  /** False: the companion reports no status (Codex's hooks do, as when it runs on its own), so whether the terminal
   *  has hooks stays as its plan said. Absent: it reports (OpenCode's server). */
  readonly reportsStatus?: boolean;
  /** Another model, or another level, for the session the program is on, where the companion can set them (OpenCode's
   *  server). What it is on afterwards; throws with a sentence a screen can show. */
  setModel?(want: { model?: string | null; variant?: string | null; session?: string | null }): Promise<{ model: string; variant: string | null }>;
  /** A text for the session the program is on, as a message to it, where the companion's server takes one
   *  (OpenCode's `prompt`: it starts a turn, or is taken after the one at work). False: it has no session yet. */
  say?(text: string): Promise<boolean>;
  /** How a switch of the agent's own stands for the session the program is on, where the terminal has it (Codex's
   *  Daybreak, read from its server). The switch itself is turned in the program, by its own command. */
  daybreak?(session?: string | null): Promise<boolean>;
  /** The session the program is on taken back to before the message `pick` chooses, where the companion's server
   *  can (OpenCode's revert; api/roomRewind.ts): what went, or null when none was chosen. */
  revertTo?(pick: (messages: readonly Record<string, unknown>[]) => number): Promise<{ readonly removed: readonly Record<string, unknown>[] } | null>;
};
export type CompanionLink = {
  status(status: Exclude<TerminalStatus, "exited">): void;
  /** A permission request for the screens: the answer, or null when none came or `signal` withdrew it (it was
   *  answered in the terminal). */
  ask(tool: string, input: unknown, signal: AbortSignal): Promise<PermissionDecision | null>;
  /** The session the program is on, where the companion can tell (OpenCode's server; 2026-10-11): the terminal holds
   *  it from then on as one a hook reported is held, so the list shows it once and going on with it comes to this
   *  terminal. Said when first known and when it changes. */
  session?(id: string): void;
  /** Its sub-agents at work now, all of them each time (OpenCode's sub-agent sessions that run), by their sessions'
   *  ids: `type` is the agent's kind, `name` what it was sent to do. */
  subagents?(list: readonly { readonly id: string; readonly type: string; readonly name: string }[]): void;
  /** What it is writing now, where the companion hears it (Codex's server, OpenCode's): null once it is not. */
  writing?(writing: Writing | null): void;
  /** Its turn ended on an error, where the companion hears it (OpenCode's `session.execution.failed`): what went wrong
   *  (`Error: …`). The turn ends as a failed one. */
  failed?(said: string): void;
};

/** pi's built-in tools under the names and fields the protected-path floor reads (Claude Code's); anything else, an
 *  extension's own tool, goes as it is and the floor leaves it to the agent. */
const PI_TOOLS: Readonly<Record<string, string>> = { bash: "Bash", read: "Read", edit: "Edit", write: "Write", grep: "Grep", find: "Glob", ls: "LS" };
export function piTool(name: string, input: unknown): { tool: string; input: Record<string, unknown> } {
  const args = input && typeof input === "object" ? { ...(input as Record<string, unknown>) } : {};
  const tool = PI_TOOLS[name] ?? name;
  if ((tool === "Edit" || tool === "Write") && typeof args.path === "string") args.file_path = args.path;
  return { tool, input: args };
}

/** A hook call from the agent (hookClient.ts): the event name and the payload the agent passed to its hook. */
export type HookCall = { readonly event: string; readonly payload: Record<string, unknown> };
/** What the hook prints back to the agent (JSON), or null for nothing. */
export type HookAnswer = Record<string, unknown> | null;

export type TerminalHostOptions = {
  readonly launcher: Launcher;
  /** Output kept per terminal for reconnecting screens (default 2 MB); older output is only in the snapshot. */
  readonly bufferBytes?: number;
  /** Lines of scrollback in the headless terminal (default 5000) and in a snapshot (default 1000). */
  readonly scrollback?: number;
  readonly snapshotScrollback?: number;
  /** Without hooks: silence after output that counts as idle (default 3 s). */
  readonly idleAfterMs?: number;
  /** Claude Code's screen is read for its compacting line this long after it drew (default 400 ms;
   *  docs/simple-view-v0.md §5.7). */
  readonly compactLookMs?: number;
  /** How often at most a working Claude Code's screen is read for its token count. */
  readonly progressLookMs?: number;
  /** How long after its screen drew it is read for a list to choose from. */
  readonly choiceLookMs?: number;
  /** How long a reply its record never took is still shown once the terminal is at rest. */
  readonly sentRestMs?: number;
  /** How long Codex is given to turn its Daybreak switch after its command was typed (default 5 s). */
  readonly daybreakWaitMs?: number;
  /** How long a permission request waits for a screen before the agent asks in the terminal itself (default 30 min). */
  readonly permissionTimeoutMs?: number;
  /** After SIGHUP, how long before SIGKILL (default 3 s). */
  readonly killGraceMs?: number;
  /** How long the size stays with a screen whose stream ended, for it to come back (a reconnect; default 3 s). */
  readonly sizeReleaseMs?: number;
  /** The protected-path floor for a tool call (PreToolUse): the reason to refuse it, or null to let the agent's own
   *  permission mode decide. */
  readonly floor?: (tool: string, input: Record<string, unknown>, cwd: string) => string | null;
  /** A terminal's turn ended: what waits for its session in a Chat Room (docs/chatroom-v0.md §5). `takes`: its agent
   *  goes on with a text given at this moment (the answer to its end-of-turn hook) — the text, or null for none. For
   *  an agent that does not, it is only told. */
  readonly mail?: (id: string, takes: boolean) => string | null;
  /** What a session in the middle of a turn is given at once, between two of its tool calls; null: nothing. */
  readonly mailNow?: (id: string) => string | null;
  /** The user typed a prompt into the terminal itself (not a room's delivery): a word to give the session with it,
   *  or null (docs/chatroom-v0.md: a member the user talks to directly is reminded to tell its room). */
  readonly prompted?: (id: string, prompt: string) => string | null;
  /** The program ended (or never started): what was made for this terminal's agent ends too (its browser session). */
  readonly onExit?: (id: string) => void;
  /** A terminal's agent writes this conversation now — one it was started on, or one it says it is in: under which
   *  profile (null: the Mac's own). Kept so the conversation goes on under the same one (docs/profiles-v0.md §3.3). */
  /** A turn of Claude Code's ended on an API error (StopFailure): a refusal among them (api/roomRewind.ts). */
  readonly failed?: (id: string) => void;
  /** Antigravity: the latest error step of a conversation (sessions/agy.ts `agyErrors`), or null — how a turn that
   *  ended on an error is known, its status line saying `idle` all along. */
  readonly agyError?: (conversation: string) => { readonly at: number; readonly text: string } | null;
  /** The model traffic gateway (vault/modelGate.ts): a terminal about to start gets its way through it, or null. */
  readonly modelGate?: { open(scope: { terminal: string; /** The agent: a profile is one agent's. */ harness?: string; profile: string; upstream: string | null; baseUrl?: string }): Promise<{ proxy: string; ca: string; bundle: string } | null>; close(terminal: string): void };
  readonly onSession?: (harness: TerminalHarness, sessionId: string, profile: string | null) => void;
  /** The agent of a terminal gave the session it writes a title worth showing (sessions/titles.ts). */
  readonly onTitle?: (harness: TerminalHarness, sessionId: string, title: string) => void;
  /** An agent that names its model as its picker shows it (Antigravity's status line: `Gemini 4 Hydrogen (High)`):
   *  the model as the menus list it, and the level; null: not one of the listed. */
  readonly modelNamed?: (harness: TerminalHarness, name: string) => { readonly model: string; readonly effort: string | null } | null;
  readonly customTitle?: (harness: TerminalHarness, sessionId: string) => string | null;
  /** What the list of sessions calls this one (its first message, cut short); null while it has none. */
  readonly saidTitle?: (harness: TerminalHarness, sessionId: string) => string | null;
  readonly onRename?: (harness: TerminalHarness, sessionId: string, title: string | null) => void;
  /** The device the agent says it is under a profile (null: the Mac's own), as its own files have it (§3.5). */
  readonly deviceOf?: (harness: TerminalHarness, profile: string | null) => string | null;
  /** The terminal is forgotten (deleted, or its start failed): what it left goes too (its browser tabs). */
  readonly onRemove?: (id: string) => void;
  /** The terminal's program is gone (it exited, or the terminal was deleted): what it may have left running is this
   *  callback's to end after a grace (leftovers.ts, docs/terminal-v0.md §11). Not told for a terminal let go of to
   *  another daemon, whose program runs on. */
  readonly onLeft?: (id: string) => void;
  /** Terminals that outlive the service (docs/terminal-v0.md §10): each program on a pty its own holder holds
   *  (held.ts), described in `<dir>/<id>/meta.json`, taken up again by the next daemon (`restore`). Absent: node-pty in
   *  this process, the terminals end with it. */
  readonly hold?: {
    readonly holding: Holding;
    /** The terminals' state folder (the launcher's: each terminal's settings and mcp.json are in `<dir>/<id>`). */
    readonly dir: string;
    /** Before a terminal is taken up again: what the service made for it, made again (its profile's forwarder on the
     *  port its program was given, its browser session's token). */
    readonly restoring?: (kept: KeptTerminal) => Promise<void> | void;
    /** Its companion again, connected to the server that kept running (`Companion.keep`). */
    readonly companion?: (harness: TerminalHarness, kept: Record<string, unknown>, terminal: KeptTerminal) => Companion | null;
  };
  readonly now?: () => number;
};

/** A program's pty as the host uses it: node-pty's, or a holder's (held.ts), which can also be let go of. */
type Pty = {
  readonly pid: number;
  write(data: string): void;
  resize(cols: number, rows: number): void;
  kill(signal?: string): void;
  onData(cb: (data: string) => void): unknown;
  onExit(cb: (e: { exitCode: number }) => void): unknown;
  detach?(): void;
  /** A holder's: its connection ended without the program's end (held.ts `onLost`). */
  onLost?(cb: (replaced: boolean) => void): void;
};

/** A kept terminal's program and its companion's server ended through their holders (`endHeld`). */
async function endKept(kept: KeptTerminal): Promise<void> {
  await endHeld(kept.hold).catch(() => undefined);
  const companion = kept.companion?.place as HoldPlace | undefined;
  if (companion?.socket && companion.token) await endHeld(companion).catch(() => undefined);
}

/** The terminals a daemon before this one left to their holders in `dir`, ended: this daemon holds none (holding
 *  turned off, or no holder in this runtime), and a terminal nobody takes up is not left running on its own. Returns
 *  how many were ended. */
export async function endLeftHeld(dir: string, log: (line: string) => void = (line) => console.error(line)): Promise<number> {
  let ids: string[];
  try { ids = readdirSync(dir).filter((d) => existsSync(join(dir, d, "meta.json"))); } catch { return 0; }
  let ended = 0;
  for (const id of ids) {
    const file = join(dir, id, "meta.json");
    try {
      const kept = JSON.parse(readFileSync(file, "utf8")) as KeptTerminal;
      if (kept.v === 1 && kept.hold?.socket) { log(`terminals: ${id} was held for a daemon that would take it up; this one holds none, so its program is ended`); await endKept(kept); ended += 1; }
    } catch { /* not a terminal of ours to take up: forgotten below */ }
    rmSync(file, { force: true });
  }
  return ended;
}

/** A held terminal as `meta.json` keeps it: enough to list it again, to let its agent's hooks in, and to reach its
 *  holder. Its screen is not kept: the holder sends its output again. */
export type KeptTerminal = {
  readonly v: 1;
  readonly id: string;
  readonly harness: TerminalHarness;
  readonly cwd: string;
  readonly model: string | null;
  readonly mode: PermissionMode;
  readonly hookToken: string;
  readonly createdAt: number;
  readonly cols: number;
  readonly rows: number;
  readonly hooks: boolean;
  readonly acp?: boolean;
  readonly program: string;
  readonly effort: string | null;
  readonly customName: string | null;
  readonly givenName: string | null;
  readonly resumedFrom: string | null;
  readonly forked: boolean;
  readonly agentSessionId: string | null;
  readonly ownSessionId: string | null;
  readonly sessionByHook: boolean;
  readonly profile: Session["profile"];
  readonly browserKey: string | null;
  /** What the service gave the program: its profile's forwarder (in `proxy`), its browser session. */
  readonly given: { readonly proxy?: string; readonly browser?: { readonly session: string; readonly token: string; readonly key?: string } };
  readonly hold: HoldPlace;
  readonly companion: Record<string, unknown> | null;
};

export class TerminalError extends Error {
  constructor(readonly code: "not_found" | "exited" | "unavailable" | "forbidden" | "invalid" | "busy", message: string) { super(message); }
}

type Listener = (ev: TerminalEvent) => void;
/** How a terminal's turn ended: `line` is the agent's last answer (its start), the error, or the exit. */
export type TurnEnd = { readonly at: number; readonly ok: boolean; readonly line: string };
/** `call`: the agent's own id of the tool call the request is for, where its hooks gave one (`Session.calls`). */
type Pending = { readonly ask: PermissionAsk; readonly resolve: (r: PermissionReply | null) => void; readonly timer: NodeJS.Timeout; readonly call?: string };
type Chunk = { readonly seq: number; readonly data: string };

const DEFAULT_BUFFER_BYTES = 2 * 1024 * 1024;
/** How long output counts as the program answering what was just sent (echo, a mouse move, a resize), not work. */
const ECHO_MS = 600;
/** The agents whose own prompt takes a command that sets the model or the level at once — Claude Code's `/model <id>`
 *  and `/effort <level>`, pi's `/model <provider/id>` and `/thinking <level>`, Grok's `/model <id>` and
 *  `/effort <level>`, Antigravity's `/model <id>` and `/effort <level>` — so a screen can change them. Codex and
 *  OpenCode choose in pickers of their own (docs/simple-view-v0.md §5.4). */
const DIRECT: ReadonlySet<string> = new Set(["claude-code", "pi", "grok", "agy"]);   // OpenCode: through its companion's server (`Companion.setModel`)
/** The screen is read for a suggestion once nothing has been drawn for this long. */
const SUGGEST_MS = 200;
/** What a terminal is doing while its agent compacts its context: the tool its `activity` names. */
const COMPACT_TOOL = "Compact";
/** Antigravity: the second look for a turn's error step, this long after its status line said `idle` (host.agyFailed). */
const AGY_ERROR_LOOK_MS = 1_000;
/** The OSC Codex writes how its turn stands with (`state=working:app=codex`, TerminalHost.codexState). */
const CODEX_STATE_OSC = 7501;
/** Codex's server is asked how its Daybreak switch stands this long after its screen named it, and after the
 *  command that turns it was typed: this often, for this long. */
const DAYBREAK_LOOK_MS = 400;
/** A terminal's start waits this long at most for the first answer, and asks again after these. */
const DAYBREAK_FIRST_MS = 2000;
const DAYBREAK_AGAIN_MS = [2000, 6000];
const DAYBREAK_POLL_MS = 250;
const DAYBREAK_WAIT_MS = 5000;
/** After a hook said a compaction is over, a compacting line still on the screen is not believed for this long. */
const COMPACT_GRACE_MS = 1500;
/** How long Claude Code's screen must look at rest, and its state have said "working", before the state is put right
 *  (`restingOnScreen`): longer than any pause between its working lines. */
const RESTING_MS = 20_000;
const DEFAULTS = { scrollback: 5000, snapshotScrollback: 1000, idleAfterMs: 3000, compactLookMs: 400, progressLookMs: 1000, choiceLookMs: 250, sentRestMs: 5000, permissionTimeoutMs: 30 * 60_000, killGraceMs: 3000, sizeReleaseMs: 3000 };
const MAX_TITLE = 200;
/** A split escape sequence is held this long at most, and never more than this much of it. */
const HOLD_MS = 50;
/** Between the two size changes of a redraw: long enough for the program to notice the first. */
const REDRAW_MS = 60;
/** After a held terminal is taken up again: its replayed output has had time to come in before its program redraws. */
const RESTORE_REDRAW_MS = 500;
/** How long a message entered waits at most for a pi that is still starting (`takesInput`): pi fetches fd and rg on
 *  its first run, which may take a while; one that never says it is through is written to after this all the same. */
export const PI_START_MS = 20_000;
const HOLD_LIMIT = 4096;
const MAX_NAME = 80;
/** What the agent says a step is for: a sentence. */
const MAX_NOTE = 200;
/** An Agent tool call starts its sub-agent at once; one not started by then was refused. */
const LAUNCH_MS = 60_000;
const MAX_LAUNCHES = 8;
/** Agents put status glyphs in front of the title (Claude Code: ✳ idle, ✶ ✻ ✽ ✢ · while working; braille spinners). */
const TITLE_GLYPHS = /^[\s✳✶✷✸✹✺✻✼✽✢✣✤✥*·•●○◐◑◒◓⏺⏵▶►⠀-⣿]+/u;
/** Codex puts this in front of its title while something waits for you (`!` and `.` alternating): left out of the name,
 *  which would otherwise blink. Status comes from its notifications instead (OSC 9, launch.ts CODEX_ATTENTION). */
const ACTION_REQUIRED = /^\[ [!.] \] Action Required(?:\s*\|\s*)?/;
const AGENT_LABELS: Record<TerminalHarness, string> = { "claude-code": "Claude Code", codex: "Codex", opencode: "OpenCode", pi: "pi", grok: "Grok", agy: "Antigravity" };

/** The title without the agent's status glyphs and markers. */
export function cleanTitle(raw: string): string {
  return raw.trim().replace(ACTION_REQUIRED, "").replace(TITLE_GLYPHS, "").replace(/\s+/g, " ").trim().slice(0, MAX_TITLE);
}


/** A title worth showing: not the agent's own name, a bare program name or a shell's `user@host: dir`. */
export function meaningfulTitle(title: string, harness: TerminalHarness): string | null {
  return worthShowing(cleanTitle(title), harness);
}

/** The name the screens show (see TerminalInfo.name); `given` is the title of the session a terminal continues. */
/** `said`: what the list of sessions calls the one it writes (its first message), for an agent that gives its window
 *  no title (Codex): without it two terminals in one folder were both the folder's name (2026-11-17, user: 这几个会话
 *  名字怎么一样？). */
export function terminalName(custom: string | null, title: string, harness: TerminalHarness, cwd: string, given: string | null = null, said: string | null = null): string {
  return custom ?? meaningfulTitle(title, harness) ?? given ?? said ?? (basename(cwd) || AGENT_LABELS[harness]);
}
/** What is being written is cut at this many characters (an answer is seldom longer; a screen shows its end). */
const MAX_WRITING = 60_000;
const MAX_SUMMARY = 400;
/** How long after a screen asked for a model its change goes through without Claude Code's own question. */
const MODEL_ASK_MS = 20_000;

/** node-pty ships its macOS spawn helper without the execute bit when npm skips install scripts (npm ≥ 11 does by
 *  default); without it every spawn fails with "posix_spawnp failed". Set it once, before the first spawn. */
export function ensureSpawnHelper(): void {
  const require = createRequire(import.meta.url);
  const root = dirname(require.resolve("node-pty/package.json"));
  for (const dir of [join(root, "prebuilds", `${process.platform}-${process.arch}`), join(root, "build", "Release")]) {
    const helper = join(dir, "spawn-helper");
    if (!existsSync(helper)) continue;
    if ((statSync(helper).mode & 0o111) === 0) chmodSync(helper, 0o755);
  }
}

/** Where `data` can be cut so that no escape sequence is split: the length of the part to send now. A program's output
 *  arrives in pieces that may end inside a sequence; a screen that starts from a snapshot taken at such a cut would
 *  print the sequence's tail as text ("27;2H"). The rest waits for the next piece. */
export function safeCut(data: string): number {
  let from = 0;
  for (;;) {
    const esc = data.indexOf("\x1b", from);
    if (esc < 0) return data.length;
    const end = sequenceEnd(data, esc);
    if (end < 0) return esc;
    from = end;
  }
}

/** Index just past the escape sequence at `at`, or -1 when `data` ends inside it. */
function sequenceEnd(data: string, at: number): number {
  const kind = data[at + 1];
  if (kind === undefined) return -1;
  if (kind === "[") {                                   // CSI: parameter and intermediate bytes, then a final byte
    for (let j = at + 2; j < data.length; j++) {
      const c = data.charCodeAt(j);
      if (c >= 0x40 && c <= 0x7e) return j + 1;
      if (c < 0x20 || c > 0x3f) return j;               // malformed: the terminal gives up here too
    }
    return -1;
  }
  if ("]P_^X".includes(kind)) {                         // OSC, DCS, APC, PM, SOS: up to BEL or ESC \
    for (let j = at + 2; j < data.length; j++) {
      if (data[j] === "\x07") return j + 1;
      if (data[j] === "\x1b") return j + 1 >= data.length ? -1 : data[j + 1] === "\\" ? j + 2 : j;
    }
    return -1;
  }
  if ("()*+#%-./ ".includes(kind)) return at + 2 < data.length ? at + 3 : -1;   // charset and similar: one more byte
  return at + 2;                                        // two-byte sequences (ESC =, ESC 7, …)
}

/** The one thing a request works on: the command, else the file, page, pattern or path, else the input as JSON. */
/** What the agent says a tool call is for, in its own words (Claude Code's `description` of a command), on one line:
 *  the screens say that where they say what it is doing, as its own app does, with the command under it. */
function said(input: unknown): { note?: string } {
  const description = input && typeof input === "object" ? (input as Record<string, unknown>).description : undefined;
  const note = typeof description === "string" ? description.replace(/\s+/g, " ").trim().slice(0, MAX_NOTE) : "";
  return note ? { note } : {};
}

/** Claude Code's permission modes, in its own words, and the one the line under its input names (2.1.292 says
 *  `accept edits on`, `plan mode on`, `auto mode on`, `bypass permissions on`; none of them: it asks each time). Read
 *  from the screen's last lines, the newest first: an older line that scrolled up does not count over a newer one. */
export const CLAUDE_MODES = ["default", "acceptEdits", "plan", "auto", "bypassPermissions"] as const;
export type ClaudeMode = (typeof CLAUDE_MODES)[number];
export function modeOnScreen(lines: readonly string[]): ClaudeMode {
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i]!.toLowerCase();
    if (line.includes("bypass permissions on")) return "bypassPermissions";
    if (line.includes("accept edits on")) return "acceptEdits";
    if (line.includes("plan mode on")) return "plan";
    if (line.includes("auto mode on")) return "auto";
    // Asking each time: "manual mode on" where its footer names the mode (seen on 2.1.292 with a status line set),
    // its hint for the shortcuts where it names none.
    if (line.includes("manual mode on") || line.includes("? for shortcuts")) return "default";
  }
  return "default";
}

/** One row of a screen for `suggestionOnScreen`: its text, and for each character whether it is drawn dim. */
export type ScreenRow = { readonly text: string; readonly dim: readonly boolean[] };

/** Claude Code's own line while it compacts its context, as its screen draws it: at the row's start one of the
 *  glyphs its spinner turns through, the words, and soon a clock — `✻ Compacting conversation… (1m 5s · ↓ 3.3k tokens)`
 *  (seen on 2.1.292, scripts/claude_compact_probe.ts; the glyphs are its program's). The words anywhere else are not
 *  it: an answer's lines begin with its bullet or are indented, as what you typed begins with `❯` — a terminal whose
 *  record quotes this line must not look as if it compacted for as long as the quote is on its screen. */
export function compactingOnScreen(lines: readonly string[]): boolean {
  return lines.some((line) => /^[·✢✳✶✻✽*]\s+Compacting conversation(?:…|\.{3})?(?:\s+\([^)]*\)?)?\s*$/u.test(line));
}

/** Codex's line while it compacts: its working line with other words, `• Compacting context (12s • esc to interrupt)`
 *  over `└ Making room to continue.` (its own snapshots, 0.169). At the row's start, as Claude Code's: an answer that
 *  quotes it is indented under its bullet or has words before it. Nothing said so, and a screen that shows the record
 *  showed nothing at all for as long as it took (2026-11-21, user: 如果compacting啥的的话简略模式啥都没有 看上去像
 *  是卡了). */
export function codexCompactingOnScreen(lines: readonly string[]): boolean {
  return lines.some((line) => /^[•◦·⠀-⣿]\s+Compacting context(?:\s+\(.*)?\s*$/u.test(line));
}

/** One of an agent's own commands, as its own list of them names and describes it. */
export type ListedCommand = { readonly name: string; readonly description: string };

/** The rows of the list an agent pops up when `/` is typed into its empty input: `/model   choose what model…`, the
 *  selected one with its mark (Codex) or not (Claude Code). The input's own row (`› /`) has no words after the name. */
export function commandRows(lines: readonly string[]): ListedCommand[] {
  const out: ListedCommand[] = [];
  for (const line of lines) {
    const m = /^\s*(?:[│|]\s*)?(?:[›❯>]\s+)?\/([A-Za-z0-9][\w:.-]{0,60})\s{2,}(\S.*?)\s*(?:[│|]\s*)?$/u.exec(line);
    if (m) out.push({ name: m[1]!, description: m[2]!.replace(/\s+/g, " ").slice(0, 300) });
  }
  return out;
}

/** The agent's input line is on the screen and holds nothing typed: its mark, then nothing or only its dim words (a
 *  placeholder, what it suggests). Rows from `screenRows`. */
export function inputEmpty(rows: readonly ScreenRow[]): boolean {
  for (let i = rows.length - 1; i >= 0; i--) {
    const row = rows[i]!;
    const m = /^\s*(?:[│|]\s*)?[›❯](?:\s|$)/u.exec(row.text);
    if (!m) continue;
    for (let x = m[0].length; x < row.text.length; x++) if (row.text[x]!.trim() && !row.dim[x] && !/[│|]/.test(row.text[x]!)) return false;
    return true;
  }
  return false;
}
const COMMAND_STEP_MS = 90;
const COMMAND_STEPS = 60;
const COMMAND_STILL = 5;

/** What an agent's screen said to one of its own commands (`/daybreak` → `Daybreak off. Applies to new turns.`,
 *  `/model` → `Model changed to gpt-6-sol high`). The agent writes such lines on its screen and not into its record,
 *  so a screen that shows the record had nothing to show for the command (2026-10-08, user: 我输入/daybreak都没反应
 *  然后cli有回应 简略界面没反应). */
export type ScreenNotice = { readonly id: string; readonly text: string; readonly at: number };
const MAX_NOTICES = 8;
/** The one notice that says the agent is trying to reach its service again (`troubleLooks`). */
const TROUBLE_NOTICE = "trouble";
/** The one notice that says Claude Code is setting itself up on its screen (`setupLooks`). */
const SETUP_NOTICE = "setup";
const NOTICE_LOOKS_MS = [500, 1500];

/** The lines `after` has that `before` had not, above the agent's input line: what a command printed. Each without
 *  its bullet; rules, the echo of what was typed and blank lines left out. */
/** Claude Code's own rows while it works or just after: its spinner line (`· Waddling…`, `✻ Crunched for 12s · done
 *  11:30 PM`) and the tip under it. They change on their own; none of them is what a command said (2026-10-14). */
const SPINNER_ROW = /^[·✢✳✶✻✽*]\s+\S/u;
const TIP_ROW = /^\s*(?:⎿\s*)?Tip:\s/u;
/** pi's own rows (read off pi 1.6.1, 2026-12-07, user #940): its input box's top border with what it is doing in it
 *  (`──⋮ Working`, `Compacting context... (escape to cancel)`), its footer (`5.7%/115k (auto)  <model> • thinking off`,
 *  `↑50M ↓105k …`), the row of its extensions' words with `↓ Jump to latest message`, and its model list's hint, wrapped
 *  over rows. None of them is what a command said. */
const BORDER_ROW = /^\s*[─━—]{2,}/u;
const PI_FOOTER_ROW = /(?:^|\s)(?:\?|\d+(?:\.\d+)?%)\/\d+(?:\.\d+)?[kM]?(?:\s|$)|^\s*[↑↓]\d/u;
const PI_JUMP_ROW = /Jump to latest message/u;
const PI_HINTS = ["Only showing models from configured providers. Use /login to add providers."];
const piHint = (row: string): boolean => { const t = row.trim(); return t.length >= 6 && PI_HINTS.some((h) => h.includes(t)); };
const chrome = (row: string): boolean => SPINNER_ROW.test(row) || TIP_ROW.test(row) || BORDER_ROW.test(row) || PI_FOOTER_ROW.test(row) || PI_JUMP_ROW.test(row) || piHint(row);

/** What a screen sends that is one of the agent's own commands (`/model`, `/compact x`): a slash and a name — not a
 *  path it begins with (`/Users/…`, user #940). */
export const isAgentCommand = (text: string): boolean => /^\s*\/[A-Za-z][\w:.-]*(?:\s|$)/u.test(text);

export function printedSince(before: readonly string[], after: readonly string[]): string {
  const had = new Set(before.map((l) => l.trim()));
  let end = after.length;
  for (let i = after.length - 1; i >= 0; i--) if (/^\s*(?:[│|]\s*)?[›❯>](?:\s|$)/u.test(after[i]!)) { end = i; break; }
  return after.slice(0, end)
    .filter((l) => l.trim() && !had.has(l.trim()) && !/^[\s─━╭╮╰╯│|]+$/u.test(l) && !/^\s*[›❯>]\s/u.test(l) && !chrome(l))
    .map((l) => l.replace(/^\s*(?:[•⏺●]|⎿)\s*/u, "").trim())
    .filter(Boolean).slice(-6).join("\n").slice(0, 600);
}

export { choicesOnScreen, type ScreenChoices } from "./screenChoices.js";

/** A `/btw` side question's answer as Claude Code draws it: over the bottom of its screen while it works — a rule of
 *  `▔`, the question as it was asked (`  /btw …`), the answer indented under it, and, once it is all there, a line
 *  naming the keys (`c to copy · f to fork · Esc to close`). `complete`: that line was seen; without it the answer may
 *  still be arriving. Read off Claude Code 2.1.332 (2026-11-26). */
export type AsideAnswer = { readonly answer: string; readonly complete: boolean; readonly working: boolean };

const ASIDE_RULE = /^\s*▔{10,}\s*$/u;
const ASIDE_ASK = /^\s{0,4}\/btw\b/u;
const ASIDE_KEYS = /\bEsc to close\b|\bc to copy\b/u;
const ASIDE_INDENT = /^\s*/u;
/** The panel's own line while the answer is still coming: a spinner and a word (`✽ Answering…`), not the answer. */
const ASIDE_WORKING = /^\s*[✳✶✷✸✹✺✻✼✽✢✣✤✥·*•]\s+\S.*…\s*$/u;
/** A character that ends a word by itself (Chinese sets no spaces): wrapped rows of a paragraph join without one. */
const CJK = /[⺀-鿿豈-﫿　-〿＀-￯]/u;

/** The side question's panel on the screen, if it shows one: its answer lines, dedented, a paragraph a line. */
export function asideOnScreen(lines: readonly string[]): AsideAnswer | null {
  let rule = -1;
  for (let i = lines.length - 1; i >= 0; i--) if (ASIDE_RULE.test(lines[i]!)) { rule = i; break; }
  if (rule < 0) return null;
  let ask = -1;
  for (let i = rule + 1; i < Math.min(lines.length, rule + 4); i++) if (ASIDE_ASK.test(lines[i]!)) { ask = i; break; }
  if (ask < 0) return null;
  // The question itself may take several rows: the answer begins after the blank row under it.
  let from = ask + 1;
  while (from < lines.length && lines[from]!.trim()) from += 1;
  const text: string[] = [];
  let complete = false, working = false;
  for (let i = from; i < lines.length; i++) {
    const line = lines[i]!;
    if (!line.trim()) { text.push(""); continue; }
    if (ASIDE_INDENT.exec(line)![0].length >= 4) {
      // Its spinner says an answer is on the way; it is not part of the answer.
      if (ASIDE_WORKING.test(line)) { working = true; continue; }
      text.push(line);
      continue;
    }
    if (ASIDE_KEYS.test(line)) complete = true;
    // Anything else at the margin is the screen again, not the panel.
    break;
  }
  while (text.length && !text[text.length - 1]!.trim()) text.pop();
  const rows = text.filter((l) => l.trim());
  if (!rows.length) return working ? { answer: "", complete, working } : null;
  const indent = Math.min(...rows.map((l) => ASIDE_INDENT.exec(l)![0].length));
  const paragraphs: string[][] = [[]];
  for (const line of text) {
    if (!line.trim()) { if (paragraphs[paragraphs.length - 1]!.length) paragraphs.push([]); continue; }
    paragraphs[paragraphs.length - 1]!.push(line.slice(indent).trimEnd());
  }
  const answer = paragraphs.filter((p) => p.length)
    .map((p) => p.reduce((out, row) => (!out ? row : out + (CJK.test(out.slice(-1)) || CJK.test(row[0] ?? "") ? "" : " ") + row), ""))
    .join("\n\n").trim();
  return answer || working ? { answer, complete, working } : null;
}

/** A reply a screen sent, kept until the agent's own record holds it. The record is what the screens show, and a
 *  message reaches it late: the agent writes it down only as its turn begins — seconds after, for a session's first —
 *  and one sent while it works is not written down until it is taken (Codex). Meanwhile it is at work with nothing
 *  on the screens of what it was told (2026-10-08, user: 有的时候简略视图我发送一个消息对方开始working了我的消息还没渲染出来).
 *  `files`: how many files went with it (their places in its text read otherwise in the record). */
export type SentReply = { readonly id: string; readonly text: string; readonly at: number; readonly files: number };
/** Kept at most this many, each for at most this long, and not past this long at rest: what never became a message
 *  (an answer typed into a question on the agent's own screen) leaves with the turn. */
const MAX_SENT = 6;
/** Tool calls remembered as begun, at most (each turn's end forgets them all). */
const MAX_OPEN_CALLS = 200;
const SENT_KEEP_MS = 15 * 60_000;
const MAX_SENT_CHARS = 4_000;

/** How far a turn has come, as the agent's own screen counts it: the tokens that have come from the model (`down`) or
 *  gone to it (`up`). The screens show it beside "Working": a number that moves says it is not stuck (2026-10-08, user:
 *  working 建议加上token数量，不然都不知道是不是卡死了). */
export type TurnProgress = { readonly tokens: number; readonly way: "down" | "up" };

/** Claude Code's line while it works, as its screen draws it: one of its spinner's glyphs at the row's start, a word
 *  of its own, and in brackets how long and how many tokens — `✻ Pondering… (1m 5s · ↓ 3.3k tokens · esc to interrupt)`
 *  (seen on 2.1.292, scripts/claude_working_probe.ts). Read for the tokens alone: the count and its arrow. Null when
 *  no such line is on screen or it names no tokens yet (the first seconds of a turn). As with `compactingOnScreen`,
 *  only a row that begins with the glyph: an answer that quotes such a line is indented or begins with its bullet. */
export function workingOnScreen(lines: readonly string[]): TurnProgress | null {
  for (let i = lines.length - 1; i >= 0; i--) {
    const row = /^[·✢✳✶✻✽*]\s+\S[^()]*\((.*)\)\s*$/u.exec(lines[i]!);
    if (!row) continue;
    const said = /(?:^|[\s·])([↑↓])\s*(\d+(?:\.\d+)?)\s*([kKmM])?\s+tokens?\b/u.exec(row[1]!);
    if (!said) return null;
    const scale = said[3] ? (said[3].toLowerCase() === "k" ? 1_000 : 1_000_000) : 1;
    return { tokens: Math.round(Number(said[2]) * scale), way: said[1] === "↑" ? "up" : "down" };
  }
  return null;
}

/** Claude Code's prompt suggestion, read off the last rows of its screen (docs/simple-view-v0.md §5.6). Its input is
 *  the line that begins `❯ `; empty, it shows what it offers as your next message in dim letters (seen on 2.1.292,
 *  scripts/claude_suggestion_probe.ts: `❯ ⟦add both⟧`). What you typed there is not dim, so it is never taken for one;
 *  nor are the examples it shows before the first message (`Try "…"`). Null: no input line in these rows, an empty
 *  one, or one with typing in it. */
export function suggestionOnScreen(rows: readonly ScreenRow[]): string | null {
  for (let i = rows.length - 1; i >= 0; i--) {
    const row = rows[i]!;
    if (!/^❯[ \u00a0]/.test(row.text)) continue;
    const said = row.text.slice(2);
    if (!said.trim()) return null;
    for (let x = 2; x < row.text.length; x++) if (row.text[x]!.trim() && !row.dim[x]) return null;
    const text = said.trim().replace(/\s+/g, " ");
    return /^Try "|^Press /.test(text) || text.length > 300 ? null : text;
  }
  return null;
}

/** The last `count` rows of a screen with anything on them, each with which of its characters are dim. */
export function screenRows(term: { readonly rows: number; readonly cols: number; readonly buffer: { readonly active: import("@xterm/headless").IBuffer } }, count = 10): ScreenRow[] {
  const buffer = term.buffer.active;
  const out: ScreenRow[] = [];
  for (let y = buffer.baseY + term.rows - 1; y >= buffer.baseY && out.length < count; y--) {
    const line = buffer.getLine(y);
    if (!line) continue;
    let text = "";
    const dim: boolean[] = [];
    for (let x = 0; x < term.cols; x++) {
      const cell = line.getCell(x);
      if (!cell) break;
      const chars = cell.getChars();
      if (!chars && cell.getWidth() === 0) continue;   // the second half of a wide character
      for (const ch of chars || " ") { text += ch; dim.push(!!cell.isDim()); }
    }
    if (text.trim()) out.unshift({ text: text.replace(/\s+$/, ""), dim });
  }
  return out;
}

export function permissionTarget(tool: string, input: unknown): string {
  const i = (input && typeof input === "object" ? input : {}) as Record<string, unknown>;
  const pick = (k: string) => (typeof i[k] === "string" ? (i[k] as string) : null);
  if (tool === "Bash") return pick("command") ?? "";
  return pick("file_path") ?? pick("notebook_path") ?? pick("url") ?? pick("pattern") ?? pick("path") ?? JSON.stringify(input ?? {});
}

/** One line a person can read for a permission request; for a question, the question itself (several joined by " · "). */
export function permissionSummary(tool: string, input: unknown): string {
  const questions = askQuestions(tool, input);
  const said = questions ? questions.map((q) => q.question).join(" · ") : `${tool}: ${permissionTarget(tool, input)}`;
  const line = said.replace(/\s+/g, " ").trim();
  return line.length > MAX_SUMMARY ? `${line.slice(0, MAX_SUMMARY - 1)}…` : line;
}

/** The tool by which Claude Code asks the user: its own dialog in the terminal, and a PermissionRequest (2.1.286). */
export const ASK_TOOL = "AskUserQuestion";
const MAX_QUESTIONS = 8;
const MAX_OPTIONS = 16;
/** Other's words, at most (Claude Code takes 8192 characters an answer). */
export const MAX_OTHER = 8000;

/** The questions of an AskUserQuestion call, or null when `tool` is another or its input is not one we can draw (then
 *  it is shown as any permission request). Each needs its text, unique in the call, and options with unique labels. */
export function askQuestions(tool: string, input: unknown): AskQuestion[] | null {
  if (tool !== ASK_TOOL || !input || typeof input !== "object") return null;
  const raw = (input as Record<string, unknown>).questions;
  if (!Array.isArray(raw) || raw.length === 0 || raw.length > MAX_QUESTIONS) return null;
  const questions: AskQuestion[] = [];
  for (const q of raw) {
    if (!q || typeof q !== "object") return null;
    const { question, header, multiSelect, options = [] } = q as Record<string, unknown>;
    if (typeof question !== "string" || !question.trim() || !Array.isArray(options) || options.length > MAX_OPTIONS) return null;
    const opts: { label: string; description: string }[] = [];
    for (const o of options) {
      const { label, description } = (o && typeof o === "object" ? o : {}) as Record<string, unknown>;
      if (typeof label !== "string" || !label) return null;
      opts.push({ label, description: typeof description === "string" ? description : "" });
    }
    if (new Set(opts.map((o) => o.label)).size !== opts.length) return null;
    questions.push({ question, header: typeof header === "string" ? header : "", multiSelect: multiSelect === true, options: opts });
  }
  return new Set(questions.map((q) => q.question)).size === questions.length ? questions : null;
}

/** What is wrong with `picks` as answers to `questions`, or null: each must be one of the questions; its labels among
 *  its options, each once; one answer (an option or Other's words) when it takes one, at least one when several; a
 *  question without options takes words only. Questions left out go unanswered, as in Claude Code's own dialog. */
export function checkPicks(questions: readonly AskQuestion[], picks: Readonly<Record<string, QuestionPick>>): string | null {
  const keys = Object.keys(picks);
  if (!keys.length) return "no answers";
  for (const key of keys) {
    const q = questions.find((x) => x.question === key);
    const short = key.slice(0, 80);
    if (!q) return `not a question of this request: ${short}`;
    const labels = picks[key]!.labels ?? [];
    const other = picks[key]!.other?.trim() ?? "";
    if (new Set(labels).size !== labels.length) return `an option picked twice for "${short}"`;
    const unknown = labels.find((l) => !q.options.some((o) => o.label === l));
    if (unknown !== undefined) return `not an option of "${short}": ${unknown.slice(0, 80)}`;
    const count = labels.length + (other ? 1 : 0);
    if (count === 0) return `no answer for "${short}"`;
    if (!q.multiSelect && count > 1) return `one answer only for "${short}"`;
    if (other.length > MAX_OTHER) return `the answer to "${short}" is too long`;
  }
  return null;
}

/** An answer as Claude Code's own dialog gives it (2.1.286): the option's label; several joined by ", ", a label that
 *  holds ", " or a quote written as a JSON string (its `Brt`); Other's words as they are, after the options picked. */
export function answerText(pick: QuestionPick): string {
  const other = pick.other?.trim() ?? "";
  const parts = [...(pick.labels ?? []), ...(other ? [other] : [])];
  if (parts.length === 1) return parts[0]!;
  return parts.map((p) => (p.includes(", ") || p.includes('"') ? JSON.stringify(p) : p)).join(", ");
}

/** The ACP driver's own words for a turn (acpDriver.ts), in the ones this host already reads from pi's extension:
 *  a turn begun, ended (with its error), and what is being written. */
function acpCall(said: HookCall): HookCall {
  const event = said.event === "AcpTurnStart" ? "PiAgentStart" : said.event === "AcpTurnEnd" ? "PiAgentEnd" : said.event === "AcpWriting" ? "PiWriting" : said.event === "AcpSession" ? "PiSession" : said.event;
  return event === said.event ? said : { event, payload: said.payload };
}

class Session {
  readonly term: InstanceType<typeof headless.Terminal>;
  readonly ser: InstanceType<typeof serialize.SerializeAddon>;
  readonly listeners = new Set<Listener>();
  readonly pending = new Map<string, Pending>();
  /** Tool calls begun and not yet done, by the agent's own id for each (Claude Code's `tool_use_id`, in PreToolUse
   *  and PostToolUse but not in PermissionRequest — seen on 2.1.293, scripts/claude_working_probe.ts): which call a
   *  request is for, so that another call of the same tool ending does not answer it. */
  readonly calls = new Map<string, { tool: string; input: string }>();
  chunks: Chunk[] = [];
  bytes = 0;
  seq = 0;
  /** Output up to here is in the headless terminal (its writes are asynchronous). */
  parsedSeq = 0;
  proc: Pty | null = null;
  /** Its holder's place (held.ts) when a holder holds it; null: node-pty in this process. */
  hold: HoldPlace | null = null;
  given: KeptTerminal["given"] = {};
  status: TerminalStatus = "idle";
  statusSince: number;
  /** Since when its screen has looked at rest while its state says it works (`restingOnScreen`); null: not so. */
  quietSince: number | null = null;
  activity: { tool: string; target: string; note?: string } | null = null;
  /** What it is writing now (docs/simple-view-v0.md §5.14): never stored, gone when it rests. */
  writing: Writing | null = null;
  /** The folder the agent last said it works in (a hook call's `cwd`); null before it says. */
  agentCwd: string | null = null;
  /** The model the agent says it is on now (PostModelSwitch); and one a screen asked for a moment ago. */
  modelNow: string | null = null;
  modeNow: string | null = null;
  suggestion: string | null = null;
  suggestTimer: NodeJS.Timeout | null = null;
  /** The level it was started at; null: the agent's own default. */
  effort: string | null = null;
  modelAsked: { readonly model: string; readonly at: number } | null = null;
  /** Antigravity: when its status line was last read (`at`), and the model's name it gave then. */
  agyAt = 0;
  /** Antigravity: when the last error step it was told of was written (ms); one before the terminal began is not its.
   *  And the second look for one (`agyFailed`). */
  agyErrorAt = 0;
  agyLook: NodeJS.Timeout | null = null;
  meter: TerminalMeter | null = null;
  agyModel = "";
  /** Sub-agents at work, by their id; and the Agent tool calls not yet started as one (what each was sent to do). */
  readonly subagents = new Map<string, { id: string; type: string; name: string; activity: { tool: string; target: string; note?: string } | null; since: number }>();
  launches: { type: string; name: string; at: number }[] = [];
  /** How the last turn ended (assistant-v0 §4 "结果要提示"): the agent said it ended, or it failed (an API error the
   *  agent reported, the program exiting with an error). `line`: what to read — kept in memory only. */
  lastTurn: TurnEnd | null = null;
  /** The screen whose size the terminal has (the last one a user acted on); null: none said, or it left. */
  sizedBy: string | null = null;
  /** Screens following the stream, by their id: the size goes back when its owner's last stream ends. */
  readonly screens = new Map<string, number>();
  title: string;
  lastOutputAt: number;
  /** The user's own name for it; null = derived. */
  customName: string | null = null;
  resumedFrom: string | null = null;
  forked = false;
  /** The continued session's title, the name until the agent sets a title of its own. */
  givenName: string | null = null;
  /** The title of the session it writes as the list has it (`saidTitle`), once there is one. */
  saidName: string | null = null;
  exitCode: number | null = null;
  agentSessionId: string | null = null;
  /** Where its hooks said the session is written (`transcript_path`); null when they did not, or for another session. */
  recordFile: string | null = null;
  /** A hook call of the agent's has named its session (Codex's turn-end notice names a thread, which may be a helper's). */
  sessionByHook = false;
  /** A pi just started (2026-11-28, docs/terminal-v0.md §3): until its submit handler is set, a message entered is put
   *  back into its input box with "Startup is still in progress" and never sent. Its extension's first call says it
   *  is through (`started`); null: it takes what is entered. */
  starting: { readonly through: Promise<void>; readonly done: () => void } | null = null;
  /** The session this terminal started (a new one, or a fork's): the only record closing it may delete. */
  ownSessionId: string | null = null;
  hooks = false;
  /** Its program is the ACP driver (LaunchPlan.acp). */
  acp = false;
  companion: Companion | null = null;
  /** The agent said something on its screen waits for you (Codex's notification: an approval, an app's form, a
   *  question); until it goes on (a hook event) or, without hooks, until you type. */
  attention = false;
  idleTimer: NodeJS.Timeout | null = null;
  /** It compacts its context (its screen says so): what it was before — at rest (you asked for it) or at work (its
   *  context filled up in the middle of a turn) — and goes back to after; null when it does not. */
  compactFrom: "idle" | "working" | null = null;
  /** When a hook last said a compaction was over. */
  compactEndedAt = 0;
  compactTimer: NodeJS.Timeout | null = null;
  profile: { id: string; name: string; exit?: { ip: string; place: string | null }; color?: string } | null = null;
  /** Its profile's own browser, by its key (docs/profiles-v0.md §5.1); null: the shared one. */
  browserKey: string | null = null;
  device: string | null = null;
  /** What its screen said to commands sent from a screen (`commanded`). */
  notices: ScreenNotice[] = [];
  /** The program it runs (the launcher's), for what is learned of that program (`learnCommands`). */
  program = "";
  learning = false;
  /** The list its screen shows to choose from (`choiceLooks`). */
  choices: ScreenChoices | null = null;
  /** What its screen says of trying to reach its service again (`troubleOnScreen`); "" when it says nothing. */
  trouble = "";
  /** The same line read for what it waits for (`retryOnScreen`); null when its screen says nothing of it. */
  retry: TerminalRetry | null = null;
  choiceTimer: NodeJS.Timeout | null = null;
  /** Replies sent and not yet in its record (`replied`), the oldest first; the timer that gives them up at rest. */
  sent: SentReply[] = [];
  sentTimer: NodeJS.Timeout | null = null;
  /** The turn so far, off its screen (`progressLooks`). */
  progress: TurnProgress | null = null;
  progressTimer: NodeJS.Timeout | null = null;
  /** Codex's Daybreak switch as last read from its server; null: no switch, or not read yet. */
  daybreak: boolean | null = null;
  daybreakTimer: NodeJS.Timeout | null = null;
  /** Output until then answers what was just sent (an agent without hooks is not busy for it). */
  quietUntil = 0;
  killTimer: NodeJS.Timeout | null = null;
  /** The start of an escape sequence the last piece of output ended in, sent with the next piece. */
  held = "";
  /** The program asked for mouse reports in SGR form. */
  sgrMouse = false;
  /** The kitty keyboard protocol's flags, the current ones last. */
  kitty: number[] = [];
  heldTimer: NodeJS.Timeout | null = null;

  constructor(readonly id: string, readonly harness: TerminalHarness, readonly cwd: string, readonly model: string | null, readonly mode: PermissionMode, readonly hookToken: string,
    readonly createdAt: number, public cols: number, public rows: number, scrollback: number) {
    this.term = new headless.Terminal({ cols, rows, scrollback, allowProposedApi: true });
    this.ser = new serialize.SerializeAddon();
    // It reads the screen as shown: lines cut at the screen's width (screenView.ts: a narrowed screen keeps wider lines).
    this.ser.activate(screenView(this.term) as unknown as Parameters<typeof this.ser.activate>[0]);
    // xterm's modes do not say how mouse reports are encoded: watch the program set and reset SGR form (1006).
    const sgr = (on: boolean) => (params: (number | number[])[]) => {
      if (params.some((p) => p === 1006 || (Array.isArray(p) && p.includes(1006)))) this.sgrMouse = on;
      return false;   // the terminal still handles the sequence itself
    };
    this.term.parser.registerCsiHandler({ prefix: "?", final: "h" }, sgr(true));
    this.term.parser.registerCsiHandler({ prefix: "?", final: "l" }, sgr(false));
    // The kitty keyboard protocol's flags, a stack the program pushes (`CSI > f u`), pops (`CSI < n u`) and sets
    // (`CSI = f ; m u`). Its query (`CSI ? u`) goes unanswered: xterm encodes no other key that way, so Claude Code,
    // which asks first, keeps the legacy keys.
    const num = (p: number | number[] | undefined, d: number): number => (typeof p === "number" ? p : d);
    this.term.parser.registerCsiHandler({ prefix: ">", final: "u" }, (params) => { this.kitty.push(num(params[0], 0)); return true; });
    this.term.parser.registerCsiHandler({ prefix: "<", final: "u" }, (params) => { this.kitty.splice(-Math.max(1, num(params[0], 1))); return true; });
    this.term.parser.registerCsiHandler({ prefix: "=", final: "u" }, (params) => {
      const flags = num(params[0], 0), mode = num(params[1], 1), top = this.kitty.pop() ?? 0;
      this.kitty.push(mode === 1 ? flags : mode === 2 ? top | flags : top & ~flags);
      return true;
    });
    this.title = "";
    this.lastOutputAt = createdAt;
    this.statusSince = createdAt;
  }

  emit(ev: TerminalEvent): void {
    for (const l of this.listeners) {
      try { l(ev); } catch { /* a broken screen never stops the others */ }
    }
  }
}

export class TerminalHost {
  private readonly sessions = new Map<string, Session>();
  private readonly workListeners = new Set<(cwd: string) => void>();
  /** Each program's own commands, by its kind and path, as read off a terminal running it. */
  private readonly learned = new Map<string, readonly ListedCommand[]>();
  private readonly o: Required<Omit<TerminalHostOptions, "launcher" | "now" | "floor" | "mail" | "mailNow" | "prompted" | "onExit" | "onRemove" | "onLeft" | "onSession" | "onTitle" | "modelNamed" | "onRename" | "customTitle" | "saidTitle" | "deviceOf" | "hold" | "failed" | "agyError" | "modelGate">> & { now: () => number };
  private helperChecked = false;

  constructor(private readonly opts: TerminalHostOptions) {
    this.o = {
      bufferBytes: opts.bufferBytes ?? DEFAULT_BUFFER_BYTES,
      scrollback: opts.scrollback ?? DEFAULTS.scrollback,
      snapshotScrollback: opts.snapshotScrollback ?? DEFAULTS.snapshotScrollback,
      idleAfterMs: opts.idleAfterMs ?? DEFAULTS.idleAfterMs,
      compactLookMs: opts.compactLookMs ?? DEFAULTS.compactLookMs,
      progressLookMs: opts.progressLookMs ?? DEFAULTS.progressLookMs,
      sentRestMs: opts.sentRestMs ?? DEFAULTS.sentRestMs,
      choiceLookMs: opts.choiceLookMs ?? DEFAULTS.choiceLookMs,
      daybreakWaitMs: opts.daybreakWaitMs ?? DAYBREAK_WAIT_MS,
      permissionTimeoutMs: opts.permissionTimeoutMs ?? DEFAULTS.permissionTimeoutMs,
      sizeReleaseMs: opts.sizeReleaseMs ?? DEFAULTS.sizeReleaseMs,
      killGraceMs: opts.killGraceMs ?? DEFAULTS.killGraceMs,
      now: opts.now ?? Date.now,
    };
  }

  /** Starts an agent. The terminal is listed from the moment it is made (a second resume of the same session finds it),
   *  while a companion starts; the program follows. */
  async spawn(req: { harness: TerminalHarness; cwd: string; model?: string; effort?: string; resume?: string; fork?: boolean; name?: string; mode?: PermissionMode; allowBypass?: boolean; cols?: number; rows?: number; profile?: { id: string; name: string; /** Absent: it runs in the Mac's own folder. */ home?: string; isolated?: true; proxy?: string; exit?: { ip: string; place: string | null }; browserKey?: string; color?: string; api?: { baseUrl?: string; model?: string }; telemetryOff?: true }; signIn?: true;
    /** Codex: the thread it goes on with last ran under a profile that pays by a key, and this one pays by none. */ ownProvider?: true }): Promise<TerminalInfo> {
    if (!this.helperChecked) { ensureSpawnHelper(); this.helperChecked = true; }
    const id = randomUUID().slice(0, 8);
    const hookToken = randomBytes(24).toString("base64url");
    // The model traffic gateway: the way out the terminal would have had (its profile's, or this service's own)
    // is the gateway's way on.
    const envProxy = process.env.https_proxy || process.env.HTTPS_PROXY || process.env.all_proxy || process.env.ALL_PROXY || null;
    const gate = await this.opts.modelGate?.open({ terminal: id, harness: req.harness, profile: req.profile?.id ?? "", upstream: req.profile?.proxy ?? (envProxy && /^https?:/.test(envProxy) ? envProxy : null), ...(req.profile?.api?.baseUrl ? { baseUrl: req.profile.api.baseUrl } : {}) })
      // Words to replace and no gateway to replace them (vault/modelGate.ts `GateDown`): nothing is started.
      .catch((err: Error) => { if (err?.name === "GateDown") throw new TerminalError("unavailable", err.message); return null; }) ?? null;
    let plan: LaunchPlan;
    try {
      plan = this.opts.launcher({ id, harness: req.harness, cwd: req.cwd, hookToken, mode: req.mode ?? "manual", ...(gate ? { gate } : {}), ...(req.profile ? { ...(req.profile.isolated ? { isolated: true as const } : {}), ...(req.profile.home ? { configHome: req.profile.home } : {}), ...(req.profile.proxy ? { proxy: req.profile.proxy } : {}), ...(req.profile.browserKey ? { browserKey: req.profile.browserKey } : {}), ...(req.profile.api ? { api: { name: req.profile.name, ...req.profile.api } } : {}), ...(req.profile.telemetryOff ? { telemetryOff: true as const } : {}) } : {}), ...(req.signIn ? { signIn: true as const } : {}), ...(req.ownProvider ? { ownProvider: true as const } : {}), ...(req.allowBypass ? { allowBypass: true } : {}), ...(req.model ? { model: req.model } : {}), ...(req.effort ? { effort: req.effort } : {}), ...(req.resume ? { resume: req.resume, ...(req.fork ? { fork: true } : {}) } : {}) });
    } catch (err) {
      this.ended(id, true);
      throw new TerminalError("unavailable", (err as Error).message);
    }
    const s = new Session(id, req.harness, req.cwd, req.model ?? null, req.mode ?? "manual", hookToken, this.o.now(), req.cols ?? 120, req.rows ?? 36, this.o.scrollback);
    s.hooks = plan.hooks;
    s.acp = plan.acp === true;
    // (Only a pi whose extension is loaded can say it is through: one without is not waited for.)
    if (req.harness === "pi" && plan.hooks) { let done = () => {}; const through = new Promise<void>((r) => { done = r; }); s.starting = { through, done }; }
    s.profile = req.profile ? { id: req.profile.id, name: req.profile.name, ...(req.profile.exit ? { exit: req.profile.exit } : {}), ...(req.profile.color ? { color: req.profile.color } : {}) } : null;
    s.browserKey = req.profile?.browserKey ?? null;
    s.device = this.device(s);
    s.effort = req.effort ?? null;
    s.resumedFrom = req.resume ?? null;
    s.forked = Boolean(req.resume && req.fork && req.harness !== "opencode");
    // Continued in place, the agent writes the session it was given (its hooks say the same once they run).
    if (req.resume && !s.forked) { s.agentSessionId = req.resume; this.opts.onSession?.(s.harness, req.resume, s.profile?.id ?? null); }
    if (s.agentSessionId) s.customName = this.opts.customTitle?.(s.harness, s.agentSessionId) ?? null;
    s.givenName = req.name?.replace(/\s+/g, " ").trim().slice(0, MAX_NAME) || null;
    // Codex's notifications (OSC 9) are only those for what waits for you (launch.ts CODEX_ATTENTION).
    if (req.harness === "codex" && !s.acp) {
      s.term.parser.registerOscHandler(9, () => { s.attention = true; this.setStatus(s, "waiting"); return true; });
      s.term.parser.registerOscHandler(CODEX_STATE_OSC, (data) => this.codexState(s, data));
    }
    s.term.onTitleChange((t) => this.titleSet(s, t));
    this.sessions.set(id, s);
    let { args, env } = plan;
    if (plan.companion) {
      const started = await plan.companion.start().catch(() => null);
      if (this.sessions.get(id) !== s) {   // deleted while it started
        plan.companion.stop();
        this.ended(id, true);
        throw new TerminalError("not_found", `terminal ${id} was deleted while it started`);
      }
      if (started) { ({ args, env } = started); if (plan.companion.reportsStatus !== false) s.hooks = true; s.companion = plan.companion; }
      else plan.companion.stop();
    }
    let proc: Pty;
    s.program = plan.file;
    s.given = { ...(req.profile?.proxy ? { proxy: req.profile.proxy } : {}), ...(plan.browser ? { browser: plan.browser } : {}) };
    try {
      proc = await this.startProgram(s, plan.file, args, env);
    } catch (err) {
      this.sessions.delete(id);
      s.companion?.stop();
      s.term.dispose();
      this.ended(id, true);
      throw new TerminalError("unavailable", `could not start ${req.harness}: ${(err as Error).message}`);
    }
    if (this.sessions.get(id) !== s) {   // deleted while it started
      proc.kill("SIGHUP");
      s.companion?.stop();
      throw new TerminalError("not_found", `terminal ${id} was deleted while it started`);
    }
    this.wire(s, proc);
    this.persist(s);
    const daybreak = s.companion?.daybreak?.bind(s.companion);
    if (daybreak) {
      // How its switch stands as it starts: how its new sessions start, until its TUI has made its thread or loaded
      // the one it goes on with — asked again once that has had time (a session resumed keeps its own choice, and
      // says nothing on its screen when that is off).
      s.daybreak = await Promise.race([daybreak(null).catch(() => null), new Promise<null>((r) => { setTimeout(() => r(null), DAYBREAK_FIRST_MS).unref(); })]);
      for (const ms of DAYBREAK_AGAIN_MS) setTimeout(() => this.daybreakLooks(s, 0), ms).unref();
    }
    return this.info(s);
  }

  /** The program on a pty: a holder's when terminals are held (falling back to node-pty when the holder will not
   *  start, with a line in the log), else node-pty's in this process. */
  private async startProgram(s: Session, file: string, args: readonly string[], env: Record<string, string>): Promise<Pty> {
    const hold = this.opts.hold;
    if (hold) {
      const place: HoldPlace = { socket: join(hold.dir, s.id, "hold.sock"), token: randomBytes(24).toString("base64url") };
      try {
        mkdirSync(join(hold.dir, s.id), { recursive: true, mode: 0o700 });
        // Told it is held: its hook program refuses a tool call while no service answers (hookClient.ts).
        const held = await startHeld(hold.holding, place, { file, args, cwd: s.cwd, env: { ...env, AGENTSWITCH_TERMINAL_HELD: "1" }, cols: s.cols, rows: s.rows, ringBytes: hold.holding.ringBytes }, `agentswitch-term-${s.id}`);
        s.hold = place;
        return held;
      } catch (err) {
        if (!(err instanceof HoldError)) throw err;
        // The program itself would not start: node-pty would fail the same way, and say so less well.
        if (/^cannot start /.test(err.message)) throw err;
        console.error(`terminals: ${s.id} is not held, it ends with the service (${err.message})`);
      }
    }
    return pty.spawn(file, [...args], { name: "xterm-256color", cols: s.cols, rows: s.rows, cwd: s.cwd, env });
  }

  /** The program's output and end go to the terminal; its companion reports. */
  private wire(s: Session, proc: Pty): void {
    s.proc = proc;
    proc.onData((data) => this.receive(s, data));
    proc.onExit(({ exitCode }) => this.exited(s, exitCode));
    proc.onLost?.((replaced) => this.lost(s, replaced));
    s.companion?.attach({
      status: (status) => { if (status === "idle") this.turnEnded(s, true, null); this.setStatus(s, status); },
      ask: async (tool, input, signal) => (await this.ask(s, tool, input, signal))?.decision ?? null,
      session: (id) => { if (id && id !== s.agentSessionId) this.reported(s, id); },
      subagents: (list) => this.subagentsAre(s, list),
      writing: (w) => this.writes(s, w),
      failed: (said) => { this.settleAll(s, "idle"); this.noSubagents(s); this.turnEnded(s, false, said, true); this.setStatus(s, "idle"); },
    });
  }

  /** A held terminal's `meta.json`, written again (0600: its hook token is in it). Nothing for one that is not held. */
  private persist(s: Session): void {
    const hold = this.opts.hold;
    if (!hold || !s.hold) return;
    const kept: KeptTerminal = {
      v: 1, id: s.id, harness: s.harness, cwd: s.cwd, model: s.model, mode: s.mode, hookToken: s.hookToken, createdAt: s.createdAt,
      cols: s.cols, rows: s.rows, hooks: s.hooks, ...(s.acp ? { acp: true } : {}), program: s.program, effort: s.effort, customName: s.customName, givenName: s.givenName,
      resumedFrom: s.resumedFrom, forked: s.forked, agentSessionId: s.agentSessionId, ownSessionId: s.ownSessionId, sessionByHook: s.sessionByHook,
      profile: s.profile, browserKey: s.browserKey, given: s.given, hold: s.hold, companion: s.companion?.keep?.() ?? null,
    };
    const file = join(hold.dir, s.id, "meta.json");
    try {
      writeFileSync(`${file}.part`, JSON.stringify(kept), { mode: 0o600 });
      renameSync(`${file}.part`, file);
    } catch (err) { console.error(`terminals: ${s.id}'s meta.json was not written: ${(err as Error).message}`); }
  }

  /** A held terminal is no longer to be taken up again (it ended, or was deleted). */
  private unpersist(s: Session): void {
    if (this.opts.hold && s.hold) rmSync(join(this.opts.hold.dir, s.id, "meta.json"), { force: true });
  }

  /** The terminals a daemon before this one left to their holders, taken up again (docs/terminal-v0.md §10): listed
   *  as they were, their output sent again from the holder's buffer, their screens redrawn. One whose holder is gone
   *  is forgotten. Returns how many were taken up. */
  /** Whether this host holds its terminals (and so takes up the last daemon's). */
  get holds(): boolean { return this.opts.hold !== undefined; }

  async restore(): Promise<number> {
    const hold = this.opts.hold;
    if (!hold) return 0;
    let ids: string[];
    try { ids = readdirSync(hold.dir).filter((d) => existsSync(join(hold.dir, d, "meta.json"))); } catch { return 0; }
    let taken = 0;
    for (const id of ids) {
      if (this.sessions.has(id)) continue;
      const file = join(hold.dir, id, "meta.json");
      let kept: KeptTerminal;
      try { kept = JSON.parse(readFileSync(file, "utf8")) as KeptTerminal; } catch { rmSync(file, { force: true }); continue; }
      if (kept.v !== 1 || kept.id !== id || !kept.hold?.socket) { rmSync(file, { force: true }); continue; }
      try {
        await this.takeUp(kept);
        taken += 1;
      } catch (err) {
        // Not left running on its own: nobody would see it, answer its hooks or end it (its hook program refuses
        // every tool call meanwhile, hookClient.ts).
        console.error(`terminals: ${id} was not taken up again (${(err as Error).message}); its program is ended`);
        await endKept(kept);
        rmSync(file, { force: true });
      }
    }
    return taken;
  }

  private async takeUp(kept: KeptTerminal): Promise<void> {
    const hold = this.opts.hold!;
    // What the service made for it first: its hooks and its browser must find this service as they found the last.
    await hold.restoring?.(kept);
    const held = await attachHeld(kept.hold, 0);
    const s = new Session(kept.id, kept.harness, kept.cwd, kept.model, kept.mode, kept.hookToken, kept.createdAt, kept.cols, kept.rows, this.o.scrollback);
    s.hooks = kept.hooks; s.acp = kept.acp === true; s.program = kept.program; s.effort = kept.effort; s.customName = kept.customName; s.givenName = kept.givenName;
    s.resumedFrom = kept.resumedFrom; s.forked = kept.forked; s.ownSessionId = kept.ownSessionId; s.sessionByHook = kept.sessionByHook;
    s.profile = kept.profile; s.browserKey = kept.browserKey; s.given = kept.given; s.hold = kept.hold;
    s.device = this.device(s);
    if (kept.harness === "codex") {
      s.term.parser.registerOscHandler(9, () => { s.attention = true; this.setStatus(s, "waiting"); return true; });
      s.term.parser.registerOscHandler(CODEX_STATE_OSC, (data) => this.codexState(s, data));
    }
    s.term.onTitleChange((t) => this.titleSet(s, t));
    if (kept.agentSessionId) { s.agentSessionId = kept.agentSessionId; this.opts.onSession?.(s.harness, kept.agentSessionId, s.profile?.id ?? null); }
    if (s.agentSessionId && s.customName) this.opts.onRename?.(s.harness, s.agentSessionId, s.customName);
    this.said(s);
    if (kept.companion && hold.companion) s.companion = hold.companion(kept.harness, kept.companion, kept);
    this.sessions.set(kept.id, s);
    this.wire(s, held);
    // The holder sends what it kept; once that is in, the program draws its screen whole again.
    if (!held.ended) setTimeout(() => { if (s.proc && s.status !== "exited") try { this.redraw(s.id); } catch { /* ended meanwhile */ } }, RESTORE_REDRAW_MS).unref();
  }

  list(): TerminalInfo[] {
    return [...this.sessions.values()].sort((a, b) => b.createdAt - a.createdAt).map((s) => this.info(s));
  }

  get(id: string): TerminalInfo | null {
    const s = this.sessions.get(id);
    return s ? this.info(s) : null;
  }

  /** The user's own name for the terminal; empty or null goes back to the derived one. */
  /** A profile's colour was changed: the terminals open under it carry the new one (docs/profiles-v0.md §3.2). */
  recolor(harness: TerminalHarness, profile: string, color: string): void {
    for (const s of this.sessions.values()) if (s.harness === harness && s.profile?.id === profile) { s.profile = { ...s.profile, color }; this.persist(s); }
  }

  rename(id: string, name: string | null): TerminalInfo {
    const s = this.need(id);
    const cleaned = name?.replace(/\s+/g, " ").trim().slice(0, MAX_NAME) || null;
    s.customName = cleaned;
    if (s.agentSessionId) this.opts.onRename?.(s.harness, s.agentSessionId, cleaned);
    s.emit({ type: "name", name: this.nameOf(s) });
    this.persist(s);
    return this.info(s);
  }

  /** The program set its window's title: the name the screens show follows it. Grok's also says what it is doing — a
   *  spinner and the step in front of the session's own title, which alone is the name — and, for as long as
   *  something on its screen waits for an answer, `⚠ Action Required`: that is the terminal waiting for you, and its
   *  going is the answer given there, which no hook says (grokHooks.ts). */
  private titleSet(s: Session, raw: string): void {
    const grok = s.harness === "grok" ? grokTitle(raw) : null;
    const title = grok ? grok.title.slice(0, MAX_TITLE) : cleanTitle(raw);
    if (title !== s.title) {
      const before = this.nameOf(s);
      s.title = title;
      const after = this.nameOf(s);
      if (after !== before) s.emit({ type: "name", name: after });
      this.titled(s);
    }
    if (!grok || s.status === "exited" || grok.attention === s.attention) return;
    s.attention = grok.attention;
    if (grok.attention) this.setStatus(s, "waiting");
    // Answered on its own screen: it goes on with the turn, or (refused, cancelled) the turn is over.
    else if (s.status === "waiting" && !s.pending.size) { if (grok.working) this.busy(s); else this.setStatus(s, "idle"); }
  }

  /** Bytes typed into the terminal, as they are. */
  write(id: string, data: string): void {
    const s = this.live(id);
    s.quietUntil = this.o.now() + ECHO_MS;
    // Without hooks nothing else says the answer came: typing is taken for it.
    if (s.attention && !s.hooks) { s.attention = false; this.busy(s); }
    s.proc!.write(data);
  }

  /** Whether the program in the terminal asked for bracketed paste (then a reply is pasted as one block). */
  bracketedPaste(id: string): boolean {
    return this.need(id).term.modes.bracketedPasteMode;
  }

  applicationCursor(id: string): boolean {
    return this.need(id).term.modes.applicationCursorKeysMode;
  }

  /** What the program asked for that named keys follow (keys.ts). */
  keyContext(id: string): KeyContext {
    const s = this.need(id);
    return { applicationCursor: s.term.modes.applicationCursorKeysMode, mouse: s.term.modes.mouseTrackingMode, sgrMouse: s.sgrMouse,
      alternate: s.term.buffer.active.type === "alternate", cols: s.cols, rows: s.rows, kittyKeys: (s.kitty.at(-1) ?? 0) > 0 };
  }

  /** `by`: the screen asking, which owns the size from now on (a claim at the same size still changes the owner). */
  resize(id: string, cols: number, rows: number, by: string | null = null): void {
    const s = this.live(id);
    const same = cols === s.cols && rows === s.rows;
    if (same && by === s.sizedBy) return;
    s.sizedBy = by;
    if (!same) {
      s.cols = cols;
      s.rows = rows;
      s.quietUntil = this.o.now() + ECHO_MS;
      s.proc!.resize(cols, rows);
      s.term.resize(cols, rows);
    }
    s.emit({ type: "resize", cols, rows, by });
  }

  /** Has the program draw its screen again: a size change it notices (one row less, then back), as tmux does when a
   *  client attaches. A snapshot keeps the text but not what the serializer drops (OSC 8 links in an agent's status
   *  line); the redraw brings them back. The headless mirror keeps its size, so nothing else moves. */
  redraw(id: string): void {
    const s = this.live(id);
    if (s.rows < 2) return;
    s.quietUntil = this.o.now() + REDRAW_MS + ECHO_MS;
    s.proc!.resize(s.cols, s.rows - 1);
    setTimeout(() => { if (s.proc && s.status !== "exited") try { s.proc.resize(s.cols, s.rows); } catch { /* ended meanwhile */ } }, REDRAW_MS).unref();
  }

  /** Every event from `after` on: the output a screen missed when the buffer still has it, else a snapshot first.
   *  `screen`: the drawing screen's id; when the owner of the size stops following (the phone went to the background,
   *  the window closed), nobody owns it and the screens still there take it back (terminal-v0 §1 "离开就交还"). */
  subscribe(id: string, after: number | null, listener: Listener, screen: string | null = null): () => void {
    const s = this.need(id);
    const first = s.chunks[0]?.seq ?? s.seq + 1;
    if (after !== null && after >= first - 1 && after <= s.seq) {
      for (const c of s.chunks) if (c.seq > after) listener({ type: "output", seq: c.seq, data: c.data });
    } else {
      listener(this.snapshot(s));
      for (const c of s.chunks) if (c.seq > s.parsedSeq) listener({ type: "output", seq: c.seq, data: c.data });
    }
    listener({ type: "resize", cols: s.cols, rows: s.rows, by: s.sizedBy });
    listener({ type: "status", status: s.status });
    for (const p of s.pending.values()) listener({ type: "permission", request: p.ask });
    listener({ type: "permissions", requests: [...s.pending.values()].map((p) => p.ask) });
    if (s.status === "exited") listener({ type: "exit", code: s.exitCode });
    s.listeners.add(listener);
    if (screen) s.screens.set(screen, (s.screens.get(screen) ?? 0) + 1);
    return () => {
      s.listeners.delete(listener);
      if (!screen) return;
      const left = (s.screens.get(screen) ?? 1) - 1;
      if (left > 0) { s.screens.set(screen, left); return; }
      s.screens.delete(screen);
      // A little while first: the same screen reconnecting (a network blip, the phone fetching a fresh screen) keeps it.
      const release = () => {
        if (s.screens.has(screen) || s.sizedBy !== screen || s.status === "exited") return;
        s.sizedBy = null;
        s.emit({ type: "resize", cols: s.cols, rows: s.rows, by: null });
      };
      if (this.o.sizeReleaseMs > 0) setTimeout(release, this.o.sizeReleaseMs).unref();
      else release();
    };
  }

  /** A screen asks the agent in terminal `id` to change its model: typed as the agent's own command (`/model <id>`,
   *  which Claude Code takes without opening its picker). Claude Code alone: the other agents choose a model in a
   *  picker of their own. Not while it works (the command would wait in its queue as a message), nor while something
   *  waits for an answer. Claude Code keeps the choice as its default for new sessions, as its picker's Enter does. */
  async askModel(id: string, model: string): Promise<void> {
    const s = this.need(id);
    if (s.companion?.setModel) { await this.switched(s, { model }); return; }
    if (s.acp) { this.acpControl(s, { model }); return; }
    if (!DIRECT.has(s.harness)) throw new TerminalError("invalid", "this agent chooses its model in its own picker");
    if (s.status === "exited") throw new TerminalError("exited", `terminal ${id} has ended`);
    if (s.status !== "idle" || s.pending.size) throw new TerminalError("busy", "the agent is at work or waits for an answer");
    if (s.harness === "claude-code") s.modelAsked = { model, at: this.o.now() };
    await this.command(id, `/model ${model}`);
    // pi says nothing of its model to the service: the one asked for is taken as the one it is on (its own line
    // says "Model: …"; an id it does not know leaves it where it was, and the screens list only its own ids).
    // Nor does Grok (it has no hook for a change of model): the same. Grok keeps the choice as what its later sessions
    // start on, as Claude Code does; so its `/effort`.
    // (Antigravity's status line says which model it is on afterwards: `AgyStatus`. It keeps the choice as its default too.)
    if ((s.harness === "pi" || s.harness === "grok") && s.modelNow !== model) { s.modelNow = model; s.emit({ type: "model", model }); }
  }

  /** How long after one of Antigravity's commands is typed its Enter follows: while a command with something after it
   *  is typed it offers what completes it, and an Enter in the same breath is lost on that (seen with 1.5.17: `/model
   *  <id>` and Enter at once left its list standing; a moment apart the model was set). */
  static readonly AGY_COMMAND_MS = 400;

  /** One of the agent's own commands typed into terminal `id` and entered. */
  async command(id: string, text: string): Promise<void> {
    const s = this.need(id);
    const wait = s.harness === "agy" && !s.acp && /^\s*\/\S+\s+\S/.test(text) ? TerminalHost.AGY_COMMAND_MS : 0;
    if (!wait) { this.write(id, replyBytes(text, this.bracketedPaste(id), true)); return; }
    this.write(id, replyBytes(text, this.bracketedPaste(id), false));
    await new Promise((r) => setTimeout(r, wait));
    if (this.sessions.get(id) === s && s.status !== "exited") this.write(id, "\r");
  }

  /** A screen asks the agent in terminal `id` to think at another level: Claude Code's own command (`/effort <level>`),
   *  which it also takes while it works (the next request of the turn runs at it). Claude Code alone: Codex chooses in
   *  its `/model` picker, OpenCode in `/variants`, pi by a key. Not while something waits for an answer (the keys
   *  would go to that prompt). Claude Code keeps the level as that model's default for later sessions, `max` excepted. */
  async askEffort(id: string, effort: string): Promise<void> {
    const s = this.need(id);
    if (s.companion?.setModel) { await this.switched(s, { variant: effort }); return; }
    if (s.acp) { this.acpControl(s, { effort }); s.effort = effort; return; }
    if (!DIRECT.has(s.harness)) throw new TerminalError("invalid", "this agent chooses its level in its own picker");
    if (s.status === "exited") throw new TerminalError("exited", `terminal ${id} has ended`);
    if (s.status === "waiting" || s.pending.size) throw new TerminalError("busy", "the agent waits for an answer");
    if (s.harness === "pi") {
      // pi's command is `/thinking <level>` (seen on 0.87.1: "Thinking level: xhigh"); typed while it works it would
      // be a message to it, so only while it rests. The level it is at now is what a screen reads as its level.
      if (s.status !== "idle") throw new TerminalError("busy", "the agent is at work");
      this.write(id, replyBytes(`/thinking ${effort}`, this.bracketedPaste(id), true));
      s.effort = effort;
      return;
    }
    if (s.harness === "grok" || s.harness === "agy") {
      // Grok's `/effort <level>` sets it for the model it is on. While it works, what is typed waits in its queue as
      // the next message would: only while it rests. It says nothing of its level to the service either.
      // Antigravity's `/effort <level>` moves it to the model's variant of that level (its status line then says so).
      if (s.status !== "idle") throw new TerminalError("busy", "the agent is at work");
      await this.command(id, `/effort ${effort}`);
      s.effort = effort;
      return;
    }
    this.write(id, replyBytes(`/effort ${effort}`, this.bracketedPaste(id), true));
  }

  /** A screen turns Codex's Daybreak switch (docs/simple-view-v0.md §5.8). Its TUI holds the switch — a change made
   *  on its server alone it does not follow — so its own command is typed, `/daybreak`, which only flips: typed when
   *  the switch stands otherwise than asked, and then its server is asked until it says so. Codex takes the command
   *  while it works too (it holds from the next turn); not while something waits for an answer, where the keys
   *  would go. Codex itself keeps the choice as how its new sessions start. Returns how it stands. */
  async askDaybreak(id: string, on: boolean): Promise<boolean> {
    const s = this.need(id);
    const read = s.companion?.daybreak?.bind(s.companion);
    if (!read) throw new TerminalError("invalid", "this terminal has no Daybreak switch");
    if (s.status === "exited") throw new TerminalError("exited", `terminal ${id} has ended`);
    if (s.status === "waiting" || s.pending.size) throw new TerminalError("busy", "the agent waits for an answer");
    const ask = async (): Promise<boolean> => { try { return await read(s.agentSessionId); } catch (err) { throw new TerminalError("invalid", (err as Error).message); } };
    let now = await ask();
    if (now !== on) {
      this.write(id, replyBytes("/daybreak", this.bracketedPaste(id), true));
      for (const end = this.o.now() + this.o.daybreakWaitMs; now !== on && this.o.now() < end; ) {
        await new Promise((r) => setTimeout(r, DAYBREAK_POLL_MS));
        if (!this.sessions.has(id) || (s.status as TerminalStatus) === "exited") throw new TerminalError("exited", `terminal ${id} has ended`);
        now = await ask();
      }
    }
    this.daybreakIs(s, now);
    if (now !== on) throw new TerminalError("busy", "Codex did not turn it: its screen says why");
    return now;
  }

  private daybreakIs(s: Session, on: boolean): void {
    if (s.daybreak === on) return;
    s.daybreak = on;
    s.emit({ type: "daybreak", on });
  }

  /** Asks the terminal's companion how the switch stands, a moment from now (once, however often it is asked for):
   *  when the terminal starts, when its screen names the switch (it was turned there, or says how it begins), when a
   *  turn ends. What cannot be read leaves what was read before. */
  private daybreakLooks(s: Session, inMs = DAYBREAK_LOOK_MS): void {
    const read = s.companion?.daybreak?.bind(s.companion);
    if (!read || s.daybreakTimer || s.status === "exited") return;
    s.daybreakTimer = setTimeout(() => {
      s.daybreakTimer = null;
      if (!this.sessions.has(s.id) || s.status === "exited") return;
      read(s.agentSessionId).then((on) => { if (this.sessions.has(s.id)) this.daybreakIs(s, on); }, () => undefined);
    }, inMs);
    s.daybreakTimer.unref();
  }

  /** A model or a level set through the terminal's companion (OpenCode: on its own server, which its TUI follows):
   *  while it rests, as the others; what it is on afterwards is what the screens are told. */
  private async switched(s: Session, want: { model?: string; variant?: string }): Promise<void> {
    if (s.status === "exited") throw new TerminalError("exited", `terminal ${s.id} has ended`);
    if (s.status !== "idle" || s.pending.size) throw new TerminalError("busy", "the agent is at work or waits for an answer");
    let now: { model: string; variant: string | null };
    try { now = await s.companion!.setModel!({ ...want, session: s.agentSessionId }); } catch (err) { throw new TerminalError("invalid", (err as Error).message); }
    if (now.model !== s.modelNow) { s.modelNow = now.model; s.emit({ type: "model", model: now.model }); }
    s.effort = now.variant;
  }

  /** What Claude Code offers as the next message, looked for once its screen has been still a moment: only while
   *  it rests (at work its input shows other things), and gone the moment it works again. */
  private suggests(s: Session): void {
    if (s.harness !== "claude-code") return;
    if (s.status !== "idle") { this.suggestionIs(s, null); return; }
    if (s.suggestTimer) clearTimeout(s.suggestTimer);
    s.suggestTimer = setTimeout(() => {
      s.suggestTimer = null;
      if (s.status === "idle" && this.sessions.has(s.id)) this.suggestionIs(s, suggestionOnScreen(screenRows(s.term)));
    }, SUGGEST_MS);
    s.suggestTimer.unref();
  }

  /** How full its context and allowances are, as its status line said (meter.ts); an earlier reading that arrives
   *  later says nothing new, and screens are told only of a change. */
  private meterIs(s: Session, now: TerminalMeter): void {
    if (s.meter && now.at < s.meter.at) return;
    const before = s.meter;
    s.meter = now;
    if (!before || JSON.stringify({ ...before, at: 0 }) !== JSON.stringify({ ...now, at: 0 })) s.emit({ type: "meter", meter: now });
  }

  private suggestionIs(s: Session, text: string | null): void {
    if (s.suggestTimer && text === null) { clearTimeout(s.suggestTimer); s.suggestTimer = null; }
    if (text === s.suggestion) return;
    s.suggestion = text;
    s.emit({ type: "suggestion", text });
  }

  private modeIs(s: Session, mode: string): void {
    if (mode === s.modeNow) return;
    s.modeNow = mode;
    s.emit({ type: "mode", mode });
  }

  /** The last `rows` lines of the terminal's screen that have anything on them, as text (top to bottom). */
  screenTail(id: string, rows = 10): string[] {
    const s = this.need(id);
    const buffer = s.term.buffer.active;
    const out: string[] = [];
    for (let y = buffer.baseY + s.term.rows - 1; y >= buffer.baseY && out.length < rows; y--) {
      const text = buffer.getLine(y)?.translateToString(true).trimEnd() ?? "";
      if (text.trim()) out.unshift(text);
    }
    return out;
  }

  /** The terminal's screen as it stands, as text: its rows (blank ones too, none after the last) and its width — a
   *  room's stage shows it (user #368). */
  screen(id: string): { readonly rows: string[]; readonly cols: number } {
    const s = this.need(id);
    return { rows: this.screenAll(s), cols: s.term.cols };
  }

  /** The rows of the terminal's screen as they stand, blank ones too, without the blank ones after the last: a list
   *  on it is read by where its rows are (`choicesOnScreen`). */
  private screenAll(s: Session): string[] {
    const buffer = s.term.buffer.active;
    const out: string[] = [];
    for (let y = buffer.baseY; y < buffer.baseY + s.term.rows; y++) out.push(buffer.getLine(y)?.translateToString(true).trimEnd() ?? "");
    while (out.length && !out[out.length - 1]) out.pop();
    return out;
  }

  /** The list its screen shows now to choose from, if any. */
  private choicesNow(s: Session): ScreenChoices | null {
    return s.status === "exited" || s.acp ? null : choicesOnScreen(this.screenAll(s), s.term.cols, s.harness);
  }

  /** A screen asks the Claude Code in terminal `id` to ask in another way (docs/simple-view-v0.md §5.4 “换模式”). It
   *  has no command for a mode: ⇧Tab steps through the ones this session offers, and the line under its input names
   *  the one it is in. So the key is pressed and that line read, until it names `mode` — or it is back where it began
   *  (the session does not offer that mode: one started without skipping permissions never reaches it). While it
   *  rests only: the key would go to whatever else has the screen. Resolves to the mode it is in afterwards. */
  async askMode(id: string, mode: ClaudeMode, o: { stepMs?: number; waitMs?: number } = {}): Promise<ClaudeMode> {
    const s = this.need(id);
    if (s.harness !== "claude-code" || s.acp) throw new TerminalError("invalid", "this agent chooses how it asks on its own screen");
    if (s.status === "exited") throw new TerminalError("exited", `terminal ${id} has ended`);
    if (s.status !== "idle" || s.pending.size) throw new TerminalError("busy", "the agent is at work or waits for an answer");
    const step = o.stepMs ?? 80, wait = o.waitMs ?? 1500;
    const read = (): ClaudeMode => modeOnScreen(this.screenTail(id));
    const began = read();
    let now = began;
    for (let press = 0; now !== mode && press < CLAUDE_MODES.length + 1; press++) {
      this.write(id, "\x1b[Z");
      const was = now;
      for (let waited = 0; waited < wait && now === was; waited += step) {
        await new Promise((r) => setTimeout(r, step));
        if (!this.sessions.has(id) || (s.status as TerminalStatus) === "exited") throw new TerminalError("exited", `terminal ${id} has ended`);
        now = read();
      }
      // The key did nothing its screen shows: something else has the keyboard there.
      if (now === was) throw new TerminalError("busy", "its screen did not take the key");
      if (now === began) break;
    }
    this.modeIs(s, now);
    if (now !== mode) throw new TerminalError("invalid", `this session does not offer ${mode}`);
    return now;
  }

  /** The browser of its own that terminal `id` runs with (its key), for a call proven by the terminal's hook token;
   *  null: it has none. Throws for a terminal or a token that is not there. */
  /** The profile terminal `id` runs under, for its agent asking for the key it pays by (proven by its hook token);
   *  null: the Mac's own. */
  profileOf(id: string, token: string): { readonly harness: TerminalHarness; readonly profile: string | null } {
    const s = this.sessions.get(id);
    if (!s || !same(token, s.hookToken)) throw new TerminalError("forbidden", "unknown terminal or hook token");
    return { harness: s.harness, profile: s.profile?.id ?? null };
  }

  /** Which browser terminal `id`'s agent uses, for the screens: a profile's own by its key, null the shared one;
   *  undefined when there is no such terminal. */
  browserKeyOf(id: string): string | null | undefined {
    const s = this.sessions.get(id);
    return s ? s.browserKey : undefined;
  }

  browserOf(id: string, token: string): string | null {
    const s = this.sessions.get(id);
    if (!s || !same(token, s.hookToken)) throw new TerminalError("forbidden", "unknown terminal or hook token");
    return s.browserKey;
  }

  /** A hook call from the agent in terminal `id`, proven by its hook token. Permission requests wait for a screen, or
   *  until `signal` aborts: the hook command went away, which happens when the request was answered in the terminal. */
  async hook(id: string, token: string, said: HookCall, signal?: AbortSignal): Promise<HookAnswer> {
    const s = this.sessions.get(id);
    if (!s || !same(token, s.hookToken)) throw new TerminalError("forbidden", "unknown terminal or hook token");
    // pi's extension calls only once pi has bound it, which it does after it sets its submit handler: through.
    if (s.starting) this.started(s);
    // Grok's hooks are Claude Code's, in its own words for its tools and with its sub-agents as sessions of their
    // own: read here in the terms the rest of this reads (grokHooks.ts). Some of what it says the terminal does not follow.
    const call = s.harness === "grok" && !s.acp ? grokCall(said) : s.acp ? acpCall(said) : said;
    if (!call) return null;
    const p = call.payload;
    if (typeof p.session_id === "string" && p.session_id) {
      this.reported(s, p.session_id);
      s.sessionByHook = true;
      // The file it writes the session to, which a new session has only once its first message is in: the record's
      // watch looks at it often. Only a file named for that session (it is a hint; the watch finds it by its id).
      const file = p.transcript_path;
      // (Grok keeps a session in a folder named for it: `<id>/updates.jsonl`.)
      if (typeof file === "string" && isAbsolute(file) && file.length < 4096 && (basename(file).includes(p.session_id) || basename(dirname(file)) === p.session_id)) s.recordFile = file;
    }
    // How it asks now: Claude Code says it with every call.
    if (typeof p.permission_mode === "string" && /^[A-Za-z]{2,40}$/.test(p.permission_mode)) this.modeIs(s, p.permission_mode);
    // Where it works now (the window's title says it): Claude Code and Codex send it with every call.
    if (typeof p.cwd === "string" && p.cwd.startsWith("/") && p.cwd.length < 4096) s.agentCwd = p.cwd;
    // Claude Code says in every hook call made inside a sub-agent which one it is.
    const agentId = typeof p.agent_id === "string" && p.agent_id ? p.agent_id : null;
    // A change of model is not the agent going on: it says nothing of what waits on its screen.
    if (call.event === "PreModelSwitch") {
      const asked = s.modelAsked;
      s.modelAsked = null;
      // One a screen of ours asked for a moment ago: the user chose it there, so Claude Code does not ask again. Any
      // other (typed in the terminal) is Claude Code's to ask about or not.
      return asked && this.o.now() - asked.at < MODEL_ASK_MS ? { hookSpecificOutput: { hookEventName: "PreModelSwitch", permissionDecision: "allow" } } : null;
    }
    if (call.event === "PostModelSwitch") {
      const to = typeof p.to_model === "string" ? p.to_model.trim() : "";
      if (to && to.length <= 200 && to !== s.modelNow) { s.modelNow = to; s.emit({ type: "model", model: to }); }
      return null;
    }
    // It was compacting its context (docs/simple-view-v0.md §5.7): anything the main agent says means that is over —
    // the SessionStart that follows a compaction, or it going on with its turn. (Sub-agents stop meanwhile: not that.)
    if (s.compactFrom && !agentId) { this.compacts(s, false); s.compactEndedAt = this.o.now(); }
    // The agent goes on: what waited for you on its screen was answered. (Not Grok's: its title says for how long
    // its screen waits, `titled` — a sub-agent of its goes on working beside a question that still stands.)
    // (Nor Antigravity's: each reading of its status line says whether it still waits.)
    if (call.event !== "SessionStart" && s.attention && s.harness !== "grok" && s.harness !== "agy") { s.attention = false; if (s.status === "waiting" && !s.pending.size) this.setStatus(s, "working"); }
    switch (call.event) {
      // A request answered in the terminal itself leaves its hook waiting here (Claude Code does not end it): what the
      // agent does next tells us — the tool ran (PostToolUse), the turn ended (Stop), or the user typed on (UserPromptSubmit).
      case "SessionStart":
        // The one after a compaction is the same session going on: in the middle of a turn it is still at work, and
        // its sub-agents with it.
        if (p.source === "compact") return null;
        this.noSubagents(s); this.setStatus(s, "idle"); return null;
      case "UserPromptSubmit": {
        this.settleAll(s, "working"); s.calls.clear(); this.progressed(s, null); this.setStatus(s, "working");
        const extra = agentId ? null : this.opts.prompted?.(s.id, typeof p.prompt === "string" ? p.prompt : "") ?? null;
        return extra ? { hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext: extra } } : null;
      }
      case "Stop": {
        this.settleAll(s, "idle"); s.calls.clear(); this.noSubagents(s); this.turnEnded(s, true, p.last_assistant_message); this.setStatus(s, "idle"); this.daybreakLooks(s);
        // A room's messages that waited for this turn to end (docs/chatroom-v0.md §5, §12): it goes on with them
        // instead of stopping. Claude Code takes them as added context (no "stop hook" notice on its screen); Codex as
        // the reason it may not stop yet.
        const mail = this.opts.mail?.(s.id, true) ?? null;
        if (!mail) return null;
        this.setStatus(s, "working");
        // Grok's Stop takes the same answer as Codex's (its docs: `{"decision":"block","reason"}`).
        return s.harness === "codex" || s.harness === "grok" ? { decision: "block", reason: mail } : { hookSpecificOutput: { hookEventName: "Stop", additionalContext: mail } };
      }
      case "SubagentStart": if (agentId) this.subagentStarted(s, agentId, String(p.agent_type ?? "")); return null;
      case "SubagentStop": if (agentId && s.subagents.delete(agentId)) this.doing(s); return null;
      // Claude Code: the turn ended on an API error (a rate limit, overload, authentication…), which Stop does not say.
      case "StopFailure": {
        // What it showed of it (`last_assistant_message`: `API Error: 400 …`, Claude Code 2.1.332) says more than the
        // error's kind, which is `unknown` for a 400: as the record's note says it (record.ts).
        const shown = typeof p.last_assistant_message === "string" ? p.last_assistant_message.trim().replace(/^API Error:\s*/i, "") : "";
        const error = shown ? errorNote(shown) : [p.error, p.error_details].filter((x) => typeof x === "string" && x.trim()).join(": ");
        this.settleAll(s, "idle");
        this.noSubagents(s);
        this.turnEnded(s, false, error || "这一轮出错结束", true);
        this.setStatus(s, "idle");
        if (!agentId) this.opts.failed?.(s.id);
        return null;
      }
      case "PreToolUse": {
        const input = (p.tool_input && typeof p.tool_input === "object" ? p.tool_input : {}) as Record<string, unknown>;
        if (typeof p.tool_use_id === "string" && p.tool_use_id) {
          if (s.calls.size >= MAX_OPEN_CALLS) s.calls.clear();
          s.calls.set(p.tool_use_id, { tool: String(p.tool_name ?? ""), input: JSON.stringify(p.tool_input ?? null) });
        }
        this.using(s, String(p.tool_name ?? ""), input);
        this.subagentUsing(s, agentId, String(p.agent_type ?? ""), String(p.tool_name ?? ""), input);
        // A sub-agent going on beside a request that waits for you leaves the terminal waiting for you.
        if (!(agentId && s.pending.size)) this.setStatus(s, "working");
        const refused = this.opts.floor?.(String(p.tool_name ?? ""), input, s.cwd) ?? null;
        return refused ? { hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: refused } } : null;
      }
      case "PostToolUse": {
        this.workDone(s);
        const tool = String(p.tool_name ?? "");
        const input = JSON.stringify(p.tool_input ?? null);
        const call = typeof p.tool_use_id === "string" ? p.tool_use_id : "";
        if (call) s.calls.delete(call);
        const same = [...s.pending.values()].filter((x) => x.ask.tool === tool);
        // The call that ended says which it was: only the request for that call was answered. Several calls of one
        // tool run at once (two commands, a sub-agent's beside the main agent's), and one of them ending is not the
        // answer to another's request — its card stayed on the agent's own screen and left ours (2026-10-08). A
        // request tied to no call is known by what it was for; without ids at all, as before: by that, else by being
        // the only one of its tool.
        const exact = call
          ? same.find((x) => x.call === call) ?? same.find((x) => !x.call && JSON.stringify(x.ask.input) === input)
          : same.find((x) => JSON.stringify(x.ask.input) === input) ?? (same.length === 1 ? same[0] : undefined);
        if (exact) this.settle(s, exact.ask.id, null, "working");
        // Between two tool calls of Claude Code's own turn (not a sub-agent's), what must not wait for the turn's end
        // is put in front of it (docs/chatroom-v0.md §5): the user's words in a room.
        if (s.harness === "claude-code" && !agentId) {
          const now = this.opts.mailNow?.(s.id) ?? null;
          if (now) return { hookSpecificOutput: { hookEventName: "PostToolUse", additionalContext: now } };
        }
        // Grok asks on its own screen only: the tool it asked about has run, so that was answered (where its title
        // does not say so, grokHooks.ts) and the turn goes on.
        if (s.harness === "grok" && !agentId && s.status === "waiting" && !s.pending.size && !s.attention) this.setStatus(s, "working");
        return null;
      }
      // Grok: a tool call was refused — by its rules, or by you on its screen. Nothing of it waits any more; whether
      // the turn goes on (it tries another way) or ends, its next word says.
      case "PermissionDenied": {
        if (typeof p.tool_use_id === "string") s.calls.delete(p.tool_use_id);
        if (!agentId && s.status === "waiting" && !s.pending.size && !s.attention) this.setStatus(s, "working");
        return null;
      }
      // Grok: the turn ended without an answer — you stopped it, refused what it asked, or it gave up (`reason`).
      // It rests; that is no result to tell of.
      case "StopCancelled": this.settleAll(s, "idle"); s.calls.clear(); this.noSubagents(s); this.workDone(s); this.setStatus(s, "idle"); return null;
      // Grok says when it compacts its context and when that is over (Claude Code's is read off its screen).
      case "PreCompact": if (!agentId) this.compacts(s, true); return null;
      case "PostCompact": return null;   // over: said above, as anything the main agent says after one
      case "Notification": {
        const kind = String(p.notification_type ?? "");
        if (kind === "permission_prompt" || s.pending.size) this.setStatus(s, "waiting");
        else if (kind === "idle_prompt") this.setStatus(s, "idle");
        return null;
      }
      // pi's extension (piExtension.ts): every tool call is checked here first; a refusal blocks it.
      case "PiToolCall": {
        const call = piTool(String(p.tool ?? ""), p.input);
        this.using(s, call.tool, call.input);
        this.setStatus(s, "working");
        const refused = this.opts.floor?.(call.tool, call.input, s.cwd) ?? null;
        return refused ? { block: true, reason: refused } : null;
      }
      // pi says which session it writes (read above from `session_id`, as from any call): nothing else changes.
      case "PiSession": return null;
      case "PiAgentStart": this.setStatus(s, "working"); return null;
      // A run that ended on the API's error says what pi wrote of it (piExtension.ts `runError`): a failed turn.
      case "PiAgentEnd": {
        const error = typeof p.error === "string" && p.error.trim() ? errorNote(p.error) : null;
        this.turnEnded(s, !error, error);
        this.setStatus(s, "idle");
        this.opts.mail?.(s.id, false);
        return null;
      }
      // What it is writing: its extension's pieces of the part being written, the text so far; `done` once its
      // message ends (docs/simple-view-v0.md §5.14).
      case "PiWriting":
        this.writes(s, p.done === true || typeof p.text !== "string" ? null : { text: p.text.slice(0, MAX_WRITING), ...(p.thinking === true ? { thinking: true } : {}) });
        return null;
      // pi blocks on a question of its own (a confirm or a choice in its screen): the terminal waits for you.
      case "PiWaiting": this.setStatus(s, "waiting"); return null;
      // Antigravity's status line (agy.ts): what it is doing, whether it waits for an answer on its screen, how it
      // asks, the conversation's title and the model it is on. (Which conversation it writes: read above.)
      // Claude Code's status line (meter.ts): how full the context and the allowances are. Several runs may leave the
      // program at once: an earlier reading that arrives later says nothing new.
      case CLAUDE_METER_EVENT: {
        if (s.harness !== "claude-code") return null;
        this.meterIs(s, claudeMeter(p));
        return null;
      }
      case AGY_STATUS_EVENT: {
        if (s.harness !== "agy") return null;
        const now = agyStatus(p, s.mode);
        // Several readings leave the program within a moment, each a process of its own: an earlier one that arrives
        // after a later one says nothing new.
        if (now.at && now.at < s.agyAt) return null;
        if (now.at) s.agyAt = now.at;
        if (p.context || p.quota) this.meterIs(s, agyMeter(p, now.model || s.agyModel));
        if (now.mode) this.modeIs(s, now.mode);
        if (now.title && now.title.slice(0, MAX_TITLE) !== s.title) {
          const before = this.nameOf(s);
          s.title = now.title.slice(0, MAX_TITLE);
          const after = this.nameOf(s);
          if (after !== before) s.emit({ type: "name", name: after });
          this.titled(s);
        }
        if (now.model && now.model !== s.agyModel) {
          s.agyModel = now.model;
          const named = this.opts.modelNamed?.(s.harness, now.model) ?? null;
          const model = named?.model ?? now.model;
          if (named) s.effort = named.effort;
          if (model !== s.modelNow) { s.modelNow = model; s.emit({ type: "model", model }); }
        }
        if (now.state === "waiting") { s.attention = true; this.setStatus(s, "waiting"); }
        else if (now.state === "working") { s.attention = false; this.setStatus(s, "working"); }
        else if (now.state === "idle" || now.state === "error") {
          s.attention = false;
          if (s.status === "working" || s.status === "waiting") {
            this.turnEnded(s, now.state === "idle", now.state === "idle" ? null : "这一轮出错结束");
            this.setStatus(s, "idle");
            if (now.state === "error") this.opts.failed?.(s.id);
            // It leaves no program waiting: what a room has for it is typed in now that it rests (`say`).
            this.opts.mail?.(s.id, false);
          } else this.setStatus(s, "idle");
          // A turn that ended on an error: the status line said `idle` (a 400 comes back before it says `working`).
          this.agyFailed(s, true);
        }
        return null;
      }
      case "CodexNotify": {
        const thread = typeof p["thread-id"] === "string" ? p["thread-id"] : "";
        // Codex starts helper threads of its own beside the one its TUI shows (seen 2026-10-07 on 0.162 with a real
        // login: an ephemeral thread with no record), and each says when its turn ends. Where the hooks have named
        // the terminal's session, a notice of another thread is not this terminal's: taken for it, the terminal would
        // follow a session that has no record and be at rest while it works. Without the hooks the notice is all
        // there is, and it is followed as before.
        if (s.hooks && s.sessionByHook && thread && thread !== s.agentSessionId) return null;
        if (thread) this.reported(s, thread);
        if (p.type === "agent-turn-complete") { this.turnEnded(s, true, p["last-assistant-message"]); this.setStatus(s, "idle"); if (!s.hooks) this.opts.mail?.(s.id, false); }
        return null;
      }
      // The ACP driver (acpDriver.ts). A tool the agent begins: what the terminal is doing. One it asks leave for
      // (`session/request_permission`): refused at once where it touches a protected path, else a card, and the
      // driver picks the agent's own option by the answer; nobody answering is a refusal — the driver has no screen
      // of the agent's to ask on.
      case "AcpTool": this.using(s, String(p.tool_name ?? ""), p.tool_input ?? null); this.setStatus(s, "working"); return null;
      case "AcpToolEnd": return null;
      case "AcpEffort": if (typeof p.effort === "string" && p.effort) { s.effort = p.effort.slice(0, 40); this.persist(s); } return null;
      case "AcpPermission": {
        const tool = String(p.tool_name ?? "tool");
        const input = p.tool_input ?? null;
        const refused = this.opts.floor?.(tool, (input ?? {}) as Record<string, unknown>, s.cwd) ?? null;
        if (refused) return { decision: "deny", reason: refused };
        const reply = await this.ask(s, tool, input, signal);
        if (reply && this.sessions.get(s.id) === s && s.status === "waiting" && !s.pending.size) this.setStatus(s, "working");
        return { decision: reply?.decision === "allow" ? "allow" : "deny" };
      }
      case "PermissionRequest": {
        const tool = String(p.tool_name ?? "tool");
        const input = p.tool_input ?? null;
        // The call it is for: the latest begun with this tool and this input that no request is tied to yet.
        const tied = new Set([...s.pending.values()].map((x) => x.call));
        const wanted = JSON.stringify(input);
        const call = [...s.calls].reverse().find(([id, c]) => c.tool === tool && c.input === wanted && !tied.has(id))?.[0];
        const reply = await this.ask(s, tool, input, signal, call);
        if (!reply) return null;   // nobody answered: the agent asks in the terminal
        if (reply.decision === "deny") return { hookSpecificOutput: { hookEventName: "PermissionRequest", decision: { behavior: "deny", message: "在 AgentSwitch 上被拒绝。" } } };
        // A question's answers go back in the call's own input, as Claude Code's dialog puts them: an allow without
        // `updatedInput` it drops for a tool that asks the user itself, and its dialog would wait on (terminal-v0 §3).
        const updatedInput = reply.answers ? { ...(input as Record<string, unknown>), answers: reply.answers } : undefined;
        return { hookSpecificOutput: { hookEventName: "PermissionRequest", decision: updatedInput ? { behavior: "allow", updatedInput } : { behavior: "allow" } } };
      }
      default: return null;
    }
  }

  /** The agent says which session it writes. A new terminal's or a fork's first one is its own; a later one (`/resume`
   *  typed inside it) is followed, never owned, so closing the terminal cannot delete a record it did not start. */
  private reported(s: Session, sessionId: string): void {
    // A profile that had never run had no device of its own when the terminal started; it has one by now.
    s.device ??= this.device(s);
    if (s.agentSessionId !== sessionId) {
      if (!s.agentSessionId && s.customName) this.opts.onRename?.(s.harness, sessionId, s.customName);
      else s.customName = this.opts.customTitle?.(s.harness, sessionId) ?? null;
      this.opts.onSession?.(s.harness, sessionId, s.profile?.id ?? null);
      s.recordFile = null;
      // What its screen said to commands belongs with the record it was said beside, not a new one (`/clear`).
      if (s.agentSessionId && s.notices.length) { s.notices = []; s.emit({ type: "notices", notices: [] }); }
    }
    s.agentSessionId = sessionId;
    if (!s.ownSessionId && (!s.resumedFrom || s.forked) && sessionId !== s.resumedFrom) s.ownSessionId = sessionId;
    this.persist(s);
  }

  /** A text put in front of a resting agent from outside its own screens (a Chat Room message, docs/chatroom-v0.md
   *  §12), for the agents that leave no program waiting: through its companion's server where that takes one
   *  (OpenCode), else typed into its terminal and entered (Codex, Antigravity; OpenCode before it has a session). Only at rest,
   *  with nothing asked of the user, no list on its screen and nothing in its input: it never answers a question in
   *  the user's place and never mixes with what the user is typing. False: not given now. */
  async say(id: string, text: string): Promise<boolean> {
    const s = this.sessions.get(id);
    if (!s || s.status !== "idle" || s.pending.size || s.attention) return false;
    if (s.companion?.say && await s.companion.say(text).catch(() => false)) return true;
    if (s.acp) { this.write(id, replyBytes(text, true, true)); return true; }
    // Claude Code is woken by the program its turn's end left waiting (hookClient `wait`); typed in only when that
    // program is gone — ended by Claude Code, or lost while the service restarted (user #847: a member at rest across
    // an update was never woken, its messages said `idle: it gets the message now` and stayed `sent`).
    if (s.harness !== "codex" && s.harness !== "opencode" && s.harness !== "grok" && s.harness !== "agy" && s.harness !== "claude-code") return false;
    if (this.sessions.get(id) !== s || s.status !== "idle" || this.choicesNow(s) || !this.inputClear(s)) return false;
    this.write(id, replyBytes(text, this.bracketedPaste(id), true));
    return true;
  }

  /** Claude Code at work by its state, at rest on its own screen — its turn's end was lost (user #878: a member at
   *  rest was never given what the room wrote it, the room saying it would get it when its turn ended): no working line
   *  (`workingOnScreen`), nothing in its input, nothing asked of the user, no list, for `RESTING_MS` running, its state
   *  having said "working" for longer than that. Then its state is put right (idle) and true. Asked every little while
   *  by the rooms' delivery; each look that does not see it at rest starts the count again. */
  restingOnScreen(id: string): boolean {
    const s = this.sessions.get(id);
    if (!s || s.harness !== "claude-code" || s.acp || s.status !== "working") { if (s) s.quietSince = null; return false; }
    const now = this.o.now();
    const quiet = now - s.statusSince >= RESTING_MS && !s.pending.size && !s.attention && !this.choicesNow(s) && this.inputClear(s)
      && !workingOnScreen(this.screenTail(s.id, s.rows));
    if (!quiet) { s.quietSince = null; return false; }
    s.quietSince ??= now;
    if (now - s.quietSince < RESTING_MS) return false;
    s.quietSince = null;
    this.setStatus(s, "idle");
    return true;
  }

  /** Its input line is there with nothing typed in it (Antigravity marks its own with `>`). */
  /** A control of the service's for the ACP driver, written into its terminal as an OSC of AgentSwitch's own
   *  (acpDriver.ts `CONTROL`): another model, another level. The driver says what the agent is on afterwards. */
  private acpControl(s: Session, control: Record<string, string>): void {
    if (s.status === "exited") throw new TerminalError("exited", `terminal ${s.id} has ended`);
    s.proc?.write(`\x1b]7502;${JSON.stringify(control).replace(/[\x00-\x1f\x7f]/g, "")}\x07`);
  }

  private inputClear(s: Session): boolean {
    if (s.acp) return true;   // the driver takes a message whenever: one sent during a turn waits for its end
    const rows = screenRows(s.term, s.rows);
    return s.harness === "agy" ? agyInputEmpty(rows) : inputEmpty(rows);
  }

  /** 戳一下 (user #236): a text put in front of the agent now, not when it next rests — what it is doing is interrupted
   *  (Esc, as the user would), then the text is typed in and entered. Never while it asks the user something (a
   *  permission, a list on its screen: Esc would answer it in the user's place) nor over what is in its input. False:
   *  not given; `why` says. */
  async poke(id: string, text: string, o: { stepMs?: number; waitMs?: number } = {}): Promise<{ readonly given: boolean; readonly why?: string }> {
    const s = this.sessions.get(id);
    if (!s || s.status === "exited") return { given: false, why: "它的终端已经结束" };
    const asking = (): boolean => s.status === "waiting" || s.pending.size > 0 || s.attention || !!this.choicesNow(s);
    if (asking()) return { given: false, why: "它在等你回答或批准，先处理那个" };
    if (!this.inputClear(s)) return { given: false, why: "它的输入框里有没发出的字" };
    if (s.status !== "idle") {
      s.proc!.write("\x1b");
      const step = o.stepMs ?? 200, until = this.o.now() + (o.waitMs ?? 5000);
      const now = (): string => s.status;
      while (this.sessions.get(id) === s && now() !== "idle" && now() !== "exited" && this.o.now() < until) await new Promise((r) => setTimeout(r, step));
      // Interrupted, it may still be drawing: a moment for its input to come back.
      await new Promise((r) => setTimeout(r, step));
    }
    if (this.sessions.get(id) !== s || (s.status as string) === "exited") return { given: false, why: "它的终端已经结束" };
    if (asking()) return { given: false, why: "它在等你回答或批准，先处理那个" };
    this.write(id, replyBytes(text, this.bracketedPaste(id), true));
    return { given: true };
  }

  /** A side question put to a Claude Code at work through its own `/btw` (docs/chatroom-v0.md §13): it is answered
   *  beside the turn, without the turn being interrupted; the answer is read off the panel and the panel closed with
   *  Esc, which the panel takes before the turn sees it. Only while it works, with nothing typed and nothing asked of
   *  the user. `answer`: "" or null — nothing was read; the panel is closed all the same. */
  async aside(id: string, question: string, o: { stepMs?: number; waitMs?: number; stillMs?: number } = {}): Promise<{ readonly ok: boolean; readonly answer?: string; readonly why?: string }> {
    const s = this.sessions.get(id);
    if (!s || s.status === "exited") return { ok: false, why: "它的终端已经结束" };
    if (s.harness !== "claude-code" || s.acp) return { ok: false, why: "这个 agent 的旁路提问还没有接" };
    if (s.status !== "working") return { ok: false, why: "它此刻不在干活" };
    if (s.pending.size || s.attention || this.choicesNow(s)) return { ok: false, why: "它在等你回答或批准" };
    if (!this.inputClear(s)) return { ok: false, why: "它的输入框里有没发出的字" };
    this.write(id, replyBytes(`/btw ${question}`, this.bracketedPaste(id), true));
    const step = o.stepMs ?? 250, still = o.stillMs ?? 4000, until = this.o.now() + (o.waitMs ?? 60_000);
    const read = (): AsideAnswer | null => (this.sessions.get(id) === s && s.status !== "exited" ? asideOnScreen(this.screenAll(s)) : null);
    let seen: AsideAnswer | null = null, changed = this.o.now();
    while (this.o.now() < until) {
      await new Promise((r) => setTimeout(r, step));
      const now = read();
      if (!now) continue;
      if (now.answer !== seen?.answer) { seen = now; changed = this.o.now(); }
      // Its keys' line may be drawn before the answer is: done is that line, an answer, and no spinner; or an answer
      // that has stood still a good while without one (some answers are drawn without the line).
      if (now.complete && now.answer && !now.working) break;
      if (seen && now.answer && !now.working && this.o.now() - changed >= still) break;
    }
    // Esc closes the panel: while it is up it takes the key, so the turn goes on undisturbed.
    const ctx = this.keyContext(id);
    for (let i = 0; i < 2 && read(); i++) { this.write(id, keySequence("esc", ctx)); await new Promise((r) => setTimeout(r, step)); }
    return seen ? { ok: true, answer: seen.answer } : { ok: false, why: "它没有打开旁路的面板" };
  }

  /** 撤回 in the agent's own server (OpenCode: Companion.revertTo); undefined when its terminal has none. */
  async revertTo(id: string, pick: (messages: readonly Record<string, unknown>[]) => number): Promise<{ readonly removed: readonly Record<string, unknown>[] } | null | undefined> {
    const s = this.sessions.get(id);
    if (!s?.companion?.revertTo || s.status === "exited") return undefined;
    return s.companion.revertTo(pick);
  }

  /** The file its agent's hooks said its session is written to (Claude Code's and Codex's `transcript_path`), if any. */
  recordFileOf(id: string): string | null {
    return this.sessions.get(id)?.recordFile ?? null;
  }

  /** The session terminal `id` started itself, if its agent has reported one. */
  ownSession(id: string): string | null {
    return this.need(id).ownSessionId;
  }

  /** A screen's answer to a permission request; false when there is no such request (answered already). A question
   *  (AskUserQuestion) is allowed only with `picks`, its answers (checkPicks), and only a question takes them: else
   *  TerminalError "invalid". Deny stays open to a question, as esc in the terminal. */
  decide(id: string, permissionId: string, decision: PermissionDecision, picks?: Readonly<Record<string, QuestionPick>>): boolean {
    const s = this.need(id);
    const p = s.pending.get(permissionId);
    if (!p) return false;
    const { questions } = p.ask;
    if (picks && (decision !== "allow" || !questions)) throw new TerminalError("invalid", questions ? "answers go with allow" : "this request is not a question");
    if (!questions || decision === "deny") { this.settle(s, permissionId, { decision }); return true; }
    // An allow alone answers nothing (Claude Code drops it, its dialog waits): an older screen's [ allow ] says so.
    if (!picks) throw new TerminalError("invalid", "这个请求是 agent 的提问，需要选好答案再提交；请在终端里作答，或更新 AgentSwitch 应用。");
    const wrong = checkPicks(questions, picks);
    if (wrong) throw new TerminalError("invalid", wrong);
    const answers = Object.fromEntries(Object.entries(picks).map(([q, pick]) => [q, answerText(pick)]));
    this.settle(s, permissionId, { decision, answers });
    return true;
  }

  /** Ends the program (SIGHUP, then SIGKILL after a grace period); the terminal stays listed with its last screen. The
   *  pty made the agent a process group leader, so the signal reaches what it started too. */
  kill(id: string): void {
    const s = this.need(id);
    if (!s.proc || s.status === "exited") return;
    const signal = (proc: Pty, sig: NodeJS.Signals) => {
      try { process.kill(-proc.pid, sig); } catch { try { proc.kill(sig); } catch { /* gone already */ } }
    };
    signal(s.proc, "SIGHUP");
    s.killTimer = setTimeout(() => { if (s.proc) signal(s.proc, "SIGKILL"); }, this.o.killGraceMs);
    s.killTimer.unref();
  }

  /** Ends the program and resolves once it has exited (at once if it had), or after the kill grace and a moment more. */
  stopped(id: string): Promise<void> {
    const s = this.need(id);
    if (!s.proc || s.status === "exited") return Promise.resolve();
    return new Promise((resolve) => {
      const done = () => { clearTimeout(timer); s.listeners.delete(listener); resolve(); };
      const listener: Listener = (ev) => { if (ev.type === "exit") done(); };
      const timer = setTimeout(done, this.o.killGraceMs + 1000);
      s.listeners.add(listener);
      this.kill(id);
    });
  }

  /** Ends the program if it still runs and forgets the terminal. */
  remove(id: string): TerminalInfo {
    const s = this.need(id);
    const info = this.info(s);
    this.kill(id);
    s.companion?.stop();
    for (const pid of [...s.pending.keys()]) this.settle(s, pid, null);
    s.emit({ type: "removed" });
    s.listeners.clear();
    this.sessions.delete(id);
    if (s.idleTimer) clearTimeout(s.idleTimer);
    s.term.dispose();
    this.unpersist(s);
    this.ended(id, true);
    return info;
  }

  /** Tells the owner of what was made for terminal `id` that its program ended, or (`removed`) that it is gone too. */
  private ended(id: string, removed: boolean, left = true): void {
    try {
      if (removed) this.opts.modelGate?.close(id);
      this.opts.onExit?.(id);
      if (removed) this.opts.onRemove?.(id);
      if (left) this.opts.onLeft?.(id);
    } catch (err) { console.error(`terminals: ending ${id}: ${(err as Error).message}`); }
  }

  /** The service stops. A held terminal is let go of — its program and its holder stay for the next daemon
   *  (`restore`), its companion's server too; every other terminal ends. */
  closeAll(): void {
    for (const [id, s] of [...this.sessions]) {
      if (s.proc?.detach && s.status !== "exited") {
        this.persist(s);
        s.companion?.detach?.();
        for (const pid of [...s.pending.keys()]) this.settle(s, pid, null);
        for (const t of [s.idleTimer, s.killTimer, s.heldTimer, s.suggestTimer, s.compactTimer, s.choiceTimer, s.sentTimer, s.progressTimer, s.daybreakTimer]) if (t) clearTimeout(t);
        s.proc.detach();
        s.listeners.clear();
        this.sessions.delete(id);
        s.term.dispose();
        continue;
      }
      this.remove(id);
    }
  }

  /** Every held terminal ends: its program, its holder, what it kept (Linux `service stop`, the Mac's `Quit`). */
  endHeld(): void {
    for (const [id, s] of [...this.sessions]) if (s.hold && s.status !== "exited") this.kill(id);
  }

  /** Output from the program, cut only between escape sequences (safeCut); a held tail goes out with the next piece,
   *  or after a moment when none comes. */
  private receive(s: Session, data: string): void {
    const all = s.held + data;
    if (s.heldTimer) { clearTimeout(s.heldTimer); s.heldTimer = null; }
    const cut = all.length > HOLD_LIMIT ? all.length : safeCut(all);
    s.held = all.slice(cut);
    if (cut > 0) this.output(s, all.slice(0, cut));
    if (s.held) {
      s.heldTimer = setTimeout(() => { s.heldTimer = null; const rest = s.held; s.held = ""; if (rest) this.output(s, rest); }, HOLD_MS);
      s.heldTimer.unref();
    }
  }

  private output(s: Session, data: string): void {
    s.seq += 1;
    const seq = s.seq;
    s.chunks.push({ seq, data });
    s.bytes += data.length;
    while (s.bytes > this.o.bufferBytes && s.chunks.length > 1) s.bytes -= s.chunks.shift()!.data.length;
    // (The ACP driver's screen is AgentSwitch's own plain text: nothing is read off it.)
    s.term.write(data, () => { if (seq > s.parsedSeq) s.parsedSeq = seq; if (s.acp) return; this.suggests(s); this.compactLooks(s); this.progressLooks(s); this.choiceLooks(s); });
    // Codex names its Daybreak switch on its screen when it is turned there and when a session begins with it on:
    // the word is only the cue, its server says how it stands.
    if (s.companion?.daybreak && data.includes("Daybreak")) this.daybreakLooks(s);
    s.lastOutputAt = this.o.now();
    s.emit({ type: "output", seq, data });
    // Waiting for you, it waits whatever it draws.
    if (!s.hooks && s.status !== "exited" && !s.attention) {
      // A full-screen agent redraws while it waits — for the typing it echoes, a mouse move over the screen, a focus
      // change, a resize or a redraw asked for — and none of that is work: output answering what was just sent does not
      // make an idle terminal busy (a busy one stays busy while anything comes).
      if (s.status !== "working" && this.o.now() < s.quietUntil) return;
      this.busy(s);
    }
  }

  /** Working; without hooks, until the output stops for a while. */
  private busy(s: Session): void {
    this.setStatus(s, "working");
    if (s.hooks) return;
    if (s.idleTimer) clearTimeout(s.idleTimer);
    s.idleTimer = setTimeout(() => { if (s.status === "working") this.setStatus(s, "idle"); }, this.o.idleAfterMs);
    s.idleTimer.unref();
  }

  /** A held terminal's connection to its holder ended without its program's end: a newer daemon took the terminal up
   *  (`replaced` — a restart where this daemon was still going), or the holder itself was killed. Either way the
   *  terminal is not this daemon's to end: its `meta.json` stays (the other daemon's now, or the next one finds the
   *  holder gone and forgets it), its companion's server is let go of, not stopped, and no failed turn is noted. */
  private lost(s: Session, replaced: boolean): void {
    console.error(`terminals: ${s.id} ${replaced ? "was taken up by a newer daemon" : "lost its holder"}; let go of here`);
    for (const t of [s.idleTimer, s.killTimer, s.heldTimer, s.suggestTimer, s.compactTimer, s.choiceTimer, s.sentTimer, s.progressTimer, s.daybreakTimer]) if (t) clearTimeout(t);
    if (s.held) { const rest = s.held; s.held = ""; this.output(s, rest); }
    s.exitCode = 129;
    s.companion?.detach?.();
    for (const pid of [...s.pending.keys()]) this.settle(s, pid, null);
    this.noSubagents(s);
    this.setStatus(s, "exited");
    this.started(s);   // a message waiting for it is not written now: the route sees it ended
    s.emit({ type: "exit", code: 129 });
    this.ended(s.id, false, false);
  }

  private exited(s: Session, code: number): void {
    if (s.heldTimer) { clearTimeout(s.heldTimer); s.heldTimer = null; }
    if (s.held) { const rest = s.held; s.held = ""; this.output(s, rest); }
    if (s.killTimer) clearTimeout(s.killTimer);
    if (s.idleTimer) clearTimeout(s.idleTimer);
    s.exitCode = code;
    // Ending on an error by itself is a failed turn; one the service ended (close, quit) is not.
    if (code !== 0 && !s.killTimer) this.turnEnded(s, false, `进程退出（代码 ${code}）`, true);
    s.companion?.stop();
    for (const pid of [...s.pending.keys()]) this.settle(s, pid, null);
    this.noSubagents(s);
    this.setStatus(s, "exited");
    this.started(s);   // a message waiting for it is not written now: the route sees it ended
    s.emit({ type: "exit", code });
    this.unpersist(s);
    this.ended(s.id, false);
  }

  /** Codex's own word on its turn, which it writes to the terminal (OSC 7501 `state=<state>:app=codex`; seen on 0.171,
   *  docs/terminal-v0.md §3): `working`; `done` just after its Stop hook; `error` when the turn ended on an error — an
   *  API's 400, say — and `idle` when it was interrupted (Esc). On those two neither its Stop hook nor its turn-end
   *  `notify` comes, and the terminal stayed `working` until the next message (2026-11-27, user #55). They end the turn
   *  here; `working` and `done` are left to the hooks (a Stop a room's message holds back goes on working, and `done`
   *  only comes once it has really stopped). */
  private codexState(s: Session, data: string): boolean {
    const state = /^state=([a-z]+)/.exec(data)?.[1];
    // A terminal at work; or one that waits on a permission of its hook's: the user answered it in Codex's own screen
    // with Esc, Codex kills the hook, and the hook's closed request would set `working` again with nothing left to end
    // it (review #83). A wait with no request of ours (OSC 9 alone) stays.
    if ((state !== "error" && state !== "idle") || !(s.status === "working" || (s.status === "waiting" && s.pending.size > 0))) return true;
    this.settleAll(s, "idle");
    s.calls.clear();
    this.noSubagents(s);
    // An error is a turn that ended badly (as Claude Code's StopFailure; its words are in the record, record.ts); an
    // interruption is no result to tell of (as Grok's StopCancelled).
    if (state === "error") this.turnEnded(s, false, "这一轮出错结束", true);
    else this.workDone(s);
    this.setStatus(s, "idle");
    return true;
  }

  /** Antigravity at rest: did its last turn end on an error? Its conversation's file has an error step written since
   *  the last one told of (and since the terminal began): the turn ends as a failed one, with the error's words. The
   *  step is written within a moment of the error, about when the status line says `idle` (seen: in time for the
   *  reading after it, which does not always come): looked at now and once more a moment later (`again`). */
  private agyFailed(s: Session, again: boolean): void {
    const id = s.agentSessionId;
    if (!id || !this.opts.agyError) return;
    const e = this.opts.agyError(id);
    if (e && e.at > Math.max(s.createdAt, s.agyErrorAt)) {
      s.agyErrorAt = e.at;
      if (s.status === "working" || s.status === "waiting") return;   // a newer turn already runs: that one is not over
      this.turnEnded(s, false, e.text, true);
      return;
    }
    if (!again || s.agyLook) return;
    s.agyLook = setTimeout(() => { s.agyLook = null; if (s.exitCode === null) this.agyFailed(s, false); }, AGY_ERROR_LOOK_MS);
    s.agyLook.unref();
  }

  /** A turn ended: from work (a repeated Stop, a start-up idle is none), or `always` (the program exited on an error). */
  private turnEnded(s: Session, ok: boolean, said: unknown, always = false): void {
    this.workDone(s);
    if (!always && s.status !== "working" && s.status !== "waiting") return;
    const text = typeof said === "string" ? said.replace(/\s+/g, " ").trim() : "";
    s.lastTurn = { at: this.o.now(), ok, line: text.slice(0, 400) };
  }

  /** `listener` hears a terminal's folder when its agent finished a tool call or a turn there: something in it may have
   *  changed (the tree's git status looks again). Returns the way to stop listening. */
  onWorkDone(listener: (cwd: string) => void): () => void {
    this.workListeners.add(listener);
    return () => this.workListeners.delete(listener);
  }

  private workDone(s: Session): void {
    for (const listener of this.workListeners) listener(s.cwd);
  }

  /** How terminal `id`'s last turn ended (local only: the Mac's Live Activity). */
  lastTurn(id: string): TurnEnd | null {
    return this.sessions.get(id)?.lastTurn ?? null;
  }

  private ask(s: Session, tool: string, input: unknown, signal?: AbortSignal, call?: string): Promise<PermissionReply | null> {
    if (s.status === "exited" || signal?.aborted) return Promise.resolve(null);
    const id = randomUUID().slice(0, 8);
    const questions = askQuestions(tool, input);
    const ask: PermissionAsk = { id, tool, summary: permissionSummary(tool, input), input, at: this.o.now(), ...(questions ? { questions } : {}) };
    return new Promise((resolve) => {
      const timer = setTimeout(() => this.settle(s, id, null), this.o.permissionTimeoutMs);
      timer.unref();
      const gone = () => { if (s.pending.has(id)) this.settle(s, id, null, "working"); };
      signal?.addEventListener("abort", gone, { once: true });
      s.pending.set(id, { ask, resolve: (d) => { signal?.removeEventListener("abort", gone); resolve(d); }, timer, ...(call ? { call } : {}) });
      this.setStatus(s, "waiting");
      s.emit({ type: "permission", request: ask });
    });
  }

  /** `after`: the status once no request is left (default: working after an answer, waiting when none came, since
   *  the agent then asks in the terminal). */
  private settle(s: Session, id: string, reply: PermissionReply | null, after?: TerminalStatus): void {
    const p = s.pending.get(id);
    if (!p) return;
    s.pending.delete(id);
    clearTimeout(p.timer);
    p.resolve(reply);
    const decision = reply?.decision ?? null;
    s.emit({ type: "permission_resolved", id, decision });
    if (decision) s.attention = false;   // answered from a screen: the agent's own prompt for it is gone too
    if (s.status === "waiting" && !s.pending.size && !s.attention) this.setStatus(s, after ?? (decision ? "working" : "waiting"));
  }

  private settleAll(s: Session, after: TerminalStatus): void {
    for (const id of [...s.pending.keys()]) this.settle(s, id, null, after);
  }

  /** It begins compacting its context, or that is over. While it lasts the terminal is at work on `Compact`; after,
   *  it is what it was before. Not a turn: no result is kept. */
  private compacts(s: Session, on: boolean): void {
    if (on) {
      if (s.status === "exited" || s.status === "waiting") return;
      s.compactFrom ??= s.status === "working" ? "working" : "idle";
      s.activity = { tool: COMPACT_TOOL, target: "" };
      if (s.status === "working") this.doing(s); else this.setStatus(s, "working");
      return;
    }
    const from = s.compactFrom;
    s.compactFrom = null;
    if (!from) return;
    const doing = s.activity?.tool === COMPACT_TOOL;
    if (doing) s.activity = null;
    if (from === "idle" && s.status === "working") this.setStatus(s, "idle");
    else if (doing) this.doing(s);
  }

  /** Claude Code's screen drew: a moment later it is read for its compacting line. No hook says a compaction began
   *  without Claude Code printing the hook's command into the terminal afterwards, and none says one was cancelled
   *  or failed; the line on its screen says both (docs/simple-view-v0.md §5.7). */
  private compactLooks(s: Session): void {
    if ((s.harness !== "claude-code" && s.harness !== "codex") || !s.hooks || s.compactTimer || s.status === "exited") return;
    s.compactTimer = setTimeout(() => {
      s.compactTimer = null;
      if (!this.sessions.has(s.id) || s.status === "exited") return;
      const rows = this.screenTail(s.id, s.rows);
      const on = s.harness === "codex" ? codexCompactingOnScreen(rows) : compactingOnScreen(rows);
      if (on === (s.compactFrom !== null)) return;
      // A hook has just said it is over: the line may stay a moment longer.
      if (on && this.o.now() - s.compactEndedAt < COMPACT_GRACE_MS) return;
      this.compacts(s, on);
    }, this.o.compactLookMs);
    s.compactTimer.unref();
  }

  /** Claude Code's screen drew while it works: at most once a second it is read for how far the turn has come (the
   *  tokens on its working line), and the screens are told when the count moved. Its spinner redraws many times a
   *  second; the count is what says the model is still answering. */
  private progressLooks(s: Session): void {
    if (s.harness !== "claude-code" || s.progressTimer || s.status !== "working") return;
    s.progressTimer = setTimeout(() => {
      s.progressTimer = null;
      if (!this.sessions.has(s.id) || s.status !== "working") return;
      const now = workingOnScreen(this.screenTail(s.id, s.rows));
      // A row without a count (a turn's first seconds, a tool running) leaves the last one standing: it only grows.
      if (!now || (now.tokens === s.progress?.tokens && now.way === s.progress?.way)) return;
      this.progressed(s, now);
    }, this.o.progressLookMs);
    s.progressTimer.unref();
  }

  /** A screen sent `text` to terminal `id` as a message (typed and entered): it is shown on the record's screens at
   *  once, until the record holds it (`confirmSent`) or it turns out not to have been a message. A command of the
   *  agent's own (`/…`, `!…`) is not one. */
  replied(id: string, text: string, files = 0): void {
    const s = this.need(id);
    const said = text.trim();
    if (!said || /^[/!]/.test(said) || s.status === "exited") return;
    const now = this.o.now();
    s.sent = [...s.sent.filter((r) => now - r.at < SENT_KEEP_MS), { id: randomUUID().slice(0, 8), text: said.slice(0, MAX_SENT_CHARS), at: now, files }].slice(-MAX_SENT);
    s.emit({ type: "sent", replies: [...s.sent] });
    this.sentRests(s);
  }

  /** The agent's record holds these now. */
  confirmSent(id: string, replies: readonly string[]): void {
    const s = this.sessions.get(id);
    if (!s) return;
    const left = s.sent.filter((r) => !replies.includes(r.id));
    if (left.length === s.sent.length) return;
    s.sent = left;
    s.emit({ type: "sent", replies: [...s.sent] });
  }

  /** At rest for a while with replies its record never took: they were not messages (or it ended first). A turn that
   *  begins meanwhile keeps them — one sent while it worked is taken as the next turn starts. */
  private sentRests(s: Session): void {
    if (s.sentTimer) { clearTimeout(s.sentTimer); s.sentTimer = null; }
    if (!s.sent.length || s.status === "working" || s.status === "waiting") return;
    s.sentTimer = setTimeout(() => {
      s.sentTimer = null;
      if (!this.sessions.has(s.id) || s.status === "working" || s.status === "waiting") return;
      const now = this.o.now();
      const left = s.status === "exited" ? [] : s.sent.filter((r) => now - r.at < this.o.sentRestMs);
      if (left.length !== s.sent.length) { s.sent = left; s.emit({ type: "sent", replies: [...left] }); }
      if (left.length) this.sentRests(s);
    }, this.o.sentRestMs);
    s.sentTimer.unref();
  }

  /** Resolves once terminal `id` takes a message entered: at once, but for a pi still starting (`Session.starting`),
   *  whose extension's first call is waited for, `ms` at most — after which it is not waited for again. */
  async takesInput(id: string, ms = PI_START_MS): Promise<void> {
    const s = this.sessions.get(id);
    const gate = s?.starting;
    if (!s || !gate) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    await Promise.race([gate.through, new Promise<void>((r) => { timer = setTimeout(r, ms); timer.unref?.(); })]);
    clearTimeout(timer);
    if (s.starting === gate) this.started(s);
  }

  private started(s: Session): void {
    const gate = s.starting;
    s.starting = null;
    gate?.done();
  }

  /** The agent's own commands as its own list gives them, learned from a terminal running the same program
   *  (`learnCommands`); null when not learned yet. */
  commandsOf(id: string): readonly ListedCommand[] | null {
    const s = this.sessions.get(id);
    return (s && this.learned.get(`${s.harness}\n${s.program}`)) ?? null;
  }

  /** Reads the agent's own list of commands off terminal `id`, once per program: while it rests with an empty input
   *  and nothing to choose on its screen, `/` is typed into it, the list it pops up is read row by row as the selection
   *  is walked down it, and the `/` is taken out again. A list of names kept by hand goes stale with every release
   *  (2026-10-08, user: 命令列表改成动态维护的不就行了，看当前运行的对应的agent是哪个，直接去里面取). Nothing is typed
   *  when its input is not positively empty; whatever goes wrong, the input is left as it was found. */
  async learnCommands(id: string): Promise<void> {
    const s = this.sessions.get(id);
    if (!s || s.acp || s.learning || !s.program || this.learned.has(`${s.harness}\n${s.program}`)) return;
    const ready = () => s.status === "idle" && !s.pending.size && !s.attention && !this.choicesNow(s) && inputEmpty(screenRows(s.term, s.rows));
    if (!ready()) return;
    s.learning = true;
    const pause = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));
    const found = new Map<string, string>();
    const read = () => { let fresh = 0; for (const c of commandRows(this.screenTail(id, s.rows))) if (!found.has(c.name)) { found.set(c.name, c.description); fresh += 1; } return fresh; };
    try {
      this.write(id, "/");
      await pause(350);
      if (!read()) return;
      const down = keySequence("down", this.keyContext(id)).repeat(3);
      for (let step = 0, still = 0; step < COMMAND_STEPS && still < COMMAND_STILL; step++) {
        if (s.status !== "idle") return;
        this.write(id, down);
        await pause(COMMAND_STEP_MS);
        still = read() ? 0 : still + 1;
      }
      if (found.size >= 5) this.learned.set(`${s.harness}\n${s.program}`, [...found].map(([name, description]) => ({ name, description })));
    } catch { /* the terminal went away */ } finally {
      // The `/` out again; once more if its list is still up.
      try {
        for (let i = 0; i < 2 && this.sessions.has(id) && s.status !== "exited"; i++) {
          if (i > 0 && inputEmpty(screenRows(s.term, s.rows))) break;
          this.write(id, "\x7f");
          await pause(200);
        }
      } catch { /* gone */ }
      s.learning = false;
    }
  }

  /** A screen is about to send terminal `id` one of the agent's own commands: what its screen says to it in the next
   *  moments is told to the record's screens as a notice. Call before the command is typed. */
  commanded(id: string): void {
    const s = this.need(id);
    // At work its screen keeps changing — the answer it writes, its spinner, what you queued — and a command typed then
    // waits for the turn's end: what is new on it is not the command's answer (2026-10-14, user: a `/clear` sent while
    // Claude Code worked left the end of its last answer and its spinner in the record).
    if (s.status === "exited" || s.status === "working" || s.acp) return;
    const before = this.screenTail(id, s.rows), record = s.agentSessionId;
    let told = "";
    for (const ms of NOTICE_LOOKS_MS) {
      setTimeout(() => {
        if (!this.sessions.has(id) || s.status === "exited" || s.agentSessionId !== record) return;
        const after = this.screenTail(id, s.rows);
        // A list it opened is offered as one (`choices`), not said as a notice.
        const text = this.choicesNow(s) ? "" : printedSince(before, after);
        if (!text || text === told) return;
        const again = told !== "";
        told = text;
        const notice = { id: randomUUID().slice(0, 8), text, at: this.o.now() };
        s.notices = [...(again ? s.notices.slice(0, -1) : s.notices), notice].slice(-MAX_NOTICES);
        s.emit({ type: "notices", notices: [...s.notices] });
      }, ms).unref();
    }
  }

  /** Its screen drew: a moment later it is read for a list to choose from, and the screens are told when that changed. */
  private choiceLooks(s: Session): void {
    if (s.choiceTimer || s.status === "exited") return;
    s.choiceTimer = setTimeout(() => {
      s.choiceTimer = null;
      if (!this.sessions.has(s.id)) return;
      this.troubleLooks(s);
      this.setupLooks(s);
      const now = this.choicesNow(s);
      if (JSON.stringify(now) === JSON.stringify(s.choices)) return;
      s.choices = now;
      s.emit({ type: "choices", choices: now });
    }, this.o.choiceLookMs);
    s.choiceTimer.unref();
  }

  /** Its agent set a title: told on, with the session it writes, when it is one worth showing. Only when the title
   *  changes — the one standing when a terminal begins another session (`/clear`) was the session's before. */
  private titled(s: Session): void {
    const title = meaningfulTitle(s.title, s.harness);
    if (title && s.agentSessionId) this.opts.onTitle?.(s.harness, s.agentSessionId, title);
  }

  /** Its screen is read for the line that says it is trying to reach its service again (`troubleOnScreen`): a notice
   *  of its own for as long as the line stands, replaced as its count changes, gone with it. */
  private troubleLooks(s: Session): void {
    const read = s.status === "exited" ? null : retryOnScreen(this.screenAll(s), this.o.now());
    this.retries(s, read);
    const text = read?.said ?? "";
    if (text === s.trouble) return;
    s.trouble = text;
    const rest = s.notices.filter((n) => n.id !== TROUBLE_NOTICE);
    s.notices = (text ? [...rest, { id: TROUBLE_NOTICE, text, at: this.o.now() }] : rest).slice(-MAX_NOTICES);
    s.emit({ type: "notices", notices: [...s.notices] });
  }

  /** Its screen is read for Claude Code's first-run setup (`setupOnScreen`): a notice of its own while it stands. */
  private setupLooks(s: Session): void {
    const text = s.status === "exited" ? null : setupOnScreen(this.screenAll(s), s.harness);
    const had = s.notices.find((n) => n.id === SETUP_NOTICE);
    if ((had?.text ?? null) === text) return;
    const rest = s.notices.filter((n) => n.id !== SETUP_NOTICE);
    s.notices = (text ? [...rest, { id: SETUP_NOTICE, text, at: this.o.now() }] : rest).slice(-MAX_NOTICES);
    s.emit({ type: "notices", notices: [...s.notices] });
  }

  /** A screen takes row `pick` (from 0) of the list on the agent's screen, which must still read `label` there: the
   *  selection is moved to it with the arrow keys and entered — or, in a list taken by keys, its key is pressed.
   *  TerminalError "busy" when the list is gone or changed. */
  choose(id: string, pick: number, label: string): void {
    const s = this.need(id);
    const now = this.choicesNow(s);
    if (!now || now.options[pick]?.label !== label) throw new TerminalError("busy", "its screen no longer shows that choice");
    const key = now.options[pick]!.key;
    if (key) { this.write(id, key); return; }
    const ctx = this.keyContext(id);
    const step = keySequence(pick > now.selected ? "down" : "up", ctx);
    this.write(id, step.repeat(Math.abs(pick - now.selected)) + "\r");
  }

  /** What it waits for, told when it changed: other words, another try, or a countdown that moved by more than the
   *  second its line rounds to (a line read again as it counts down says the same moment). */
  private retries(s: Session, now: ScreenRetry | null): void {
    const was = s.retry;
    if (!now && !was) return;
    if (now && was && now.text === was.text && now.attempt === was.attempt
      && (now.retryAt === null) === (was.retryAt === null) && Math.abs((now.retryAt ?? 0) - (was.retryAt ?? 0)) < 1_500) return;
    s.retry = now && { text: now.text, retryAt: now.retryAt, attempt: now.attempt };
    s.emit({ type: "retry", retry: s.retry });
  }

  private progressed(s: Session, now: TurnProgress | null): void {
    if (now?.tokens === s.progress?.tokens && now?.way === s.progress?.way) return;
    s.progress = now;
    s.emit({ type: "progress", progress: now });
  }

  private setStatus(s: Session, status: TerminalStatus): void {
    if (s.status === status || s.status === "exited") return;
    s.status = status;
    s.statusSince = this.o.now();
    if (status === "idle" || status === "exited") { s.activity = null; s.compactFrom = null; this.progressed(s, null); this.writes(s, null); }
    // A program that ended asks nothing: the list its screen still shows (the folder question, answered "No") is gone.
    if (status === "exited" && s.choices) { s.choices = null; s.emit({ type: "choices", choices: null }); }
    if (status === "exited" && s.notices.some((n) => n.id === SETUP_NOTICE)) {
      s.notices = s.notices.filter((n) => n.id !== SETUP_NOTICE);
      s.emit({ type: "notices", notices: [...s.notices] });
    }
    // At rest or ended it tries nothing again: the line may still stand on its screen, the notice does not.
    if (status === "idle" || status === "exited") this.retries(s, null);
    if ((status === "idle" || status === "exited") && s.trouble) {
      s.trouble = "";
      s.notices = s.notices.filter((n) => n.id !== TROUBLE_NOTICE);
      s.emit({ type: "notices", notices: [...s.notices] });
    }
    s.emit({ type: "status", status });
    if (status === "idle" || status === "working") this.said(s);
    this.sentRests(s);
    this.suggests(s);
    this.doing(s);
  }

  /** What it is writing now, for the screens that show its record. */
  private writes(s: Session, writing: Writing | null): void {
    if (!writing && !s.writing) return;
    if (writing && s.writing && writing.text === s.writing.text && !!writing.thinking === !!s.writing.thinking) return;
    s.writing = writing;
    s.emit({ type: "writing", writing });
  }

  /** What terminal `id` is writing now (a screen that has just come). */
  writingOf(id: string): Writing | null { return this.sessions.get(id)?.writing ?? null; }

  /** Tells the screens what it is doing now. */
  private doing(s: Session): void {
    s.emit({ type: "activity", activity: s.activity, subagents: [...s.subagents.values()] });
  }

  /** The tool the agent reports it is about to use, and what on (a command, a file, a page). */
  private using(s: Session, tool: string, input: unknown): void {
    if (!tool) return;
    const target = permissionTarget(tool, input).replace(/\s+/g, " ").trim();
    s.activity = { tool, target: target.length > MAX_SUMMARY ? `${target.slice(0, MAX_SUMMARY - 1)}…` : target, ...said(input) };
    this.doing(s);
  }

  /** A sub-agent at work: named by what the Agent tool call that started it was sent to do (the oldest waiting one of
   *  its kind, else the oldest), else by its kind. */
  private subagentStarted(s: Session, id: string, type: string): void {
    const now = this.o.now();
    s.launches = s.launches.filter((l) => now - l.at < LAUNCH_MS);
    const i = Math.max(s.launches.findIndex((l) => l.type === type), s.launches.length ? 0 : -1);
    const [launch] = i >= 0 ? s.launches.splice(i, 1) : [];
    s.subagents.set(id, { id, type: type || launch?.type || "agent", name: launch?.name || type || "agent", activity: null, since: now });
    this.doing(s);
  }

  /** A tool call: a sub-agent's own (what it is doing now; one not seen starting is taken in by its kind), or the
   *  agent sending one off (what it is to do, for its name). */
  private subagentUsing(s: Session, agentId: string | null, agentType: string, tool: string, input: Record<string, unknown>): void {
    if (agentId) {
      if (!s.subagents.has(agentId)) this.subagentStarted(s, agentId, agentType);
      const target = permissionTarget(tool, input).replace(/\s+/g, " ").trim();
      s.subagents.get(agentId)!.activity = { tool, target: target.length > MAX_SUMMARY ? `${target.slice(0, MAX_SUMMARY - 1)}…` : target, ...said(input) };
      this.doing(s);
      return;
    }
    if (tool !== "Agent" && tool !== "Task") return;
    const name = typeof input.description === "string" ? input.description.replace(/\s+/g, " ").trim().slice(0, MAX_NAME) : "";
    const type = typeof input.subagent_type === "string" && input.subagent_type ? input.subagent_type : "general-purpose";
    s.launches = [...s.launches, { type, name, at: this.o.now() }].slice(-MAX_LAUNCHES);
  }

  /** The sub-agents at work as a companion lists them (OpenCode has no hooks to say one started or stopped): those no
   *  longer listed go, new ones are added in the order given. What each is doing is not known. */
  private subagentsAre(s: Session, list: readonly { readonly id: string; readonly type: string; readonly name: string }[]): void {
    const now = this.o.now();
    const listed = new Set(list.map((a) => a.id));
    let changed = false;
    for (const id of [...s.subagents.keys()]) if (!listed.has(id)) { s.subagents.delete(id); changed = true; }
    for (const a of list) {
      if (!a.id || s.subagents.has(a.id)) continue;
      const name = a.name.replace(/\s+/g, " ").trim().slice(0, MAX_NAME);
      s.subagents.set(a.id, { id: a.id, type: a.type || "agent", name: name || a.type || "agent", activity: null, since: now });
      changed = true;
    }
    if (changed) this.doing(s);
  }

  /** The turn ended (or a new session began): its sub-agents with it. One still at work in the background comes back
   *  with its next tool call. */
  private noSubagents(s: Session): void {
    s.subagents.clear();
    s.launches = [];
  }

  /** The screen as a newly attached one needs it. The serializer restores mouse tracking but not how it reports:
   *  SGR (1006, which Claude Code turns on) is added back, or a desktop screen would send the wheel and clicks in the
   *  old byte form, which the page does not forward and the program does not read. */
  private snapshot(s: Session): TerminalEvent {
    // With the kitty keyboard protocol's flags too (a native screen encodes its keys by them; others ignore it).
    const kitty = s.kitty.at(-1) ?? 0;
    const data = s.ser.serialize({ scrollback: this.o.snapshotScrollback }) + (s.sgrMouse ? "\x1b[?1006h" : "") + (kitty ? `\x1b[>${kitty}u` : "");
    return { type: "snapshot", seq: s.parsedSeq, cols: s.cols, rows: s.rows, data };
  }

  private need(id: string): Session {
    const s = this.sessions.get(id);
    if (!s) throw new TerminalError("not_found", `no terminal ${id}`);
    return s;
  }

  private live(id: string): Session {
    const s = this.need(id);
    if (!s.proc || s.status === "exited") throw new TerminalError("exited", `terminal ${id} has ended`);
    return s;
  }

  private nameOf(s: Session): string {
    return terminalName(s.customName, s.title, s.harness, s.cwd, s.givenName, s.saidName);
  }

  /** The session it writes has a title in the list now (its first message was written down): asked when it starts
   *  and stops working until there is one — a first message does not change. */
  private said(s: Session): void {
    if (!s.agentSessionId || !this.opts.saidTitle) return;
    let title: string | null = null;
    try { title = this.opts.saidTitle(s.harness, s.agentSessionId)?.replace(/\s+/g, " ").trim().slice(0, MAX_NAME) || null; } catch { return; }
    // Asked again each time: the agent names its session after the first message was written down, and again later.
    if (!title || title === s.saidName) return;
    const before = this.nameOf(s);
    s.saidName = title;
    const after = this.nameOf(s);
    if (after !== before) s.emit({ type: "name", name: after });
  }

  private device(s: Session): string | null {
    try { return this.opts.deviceOf?.(s.harness, s.profile?.id ?? null) ?? null; } catch { return null; }
  }

  private info(s: Session): TerminalInfo {
    return {
      id: s.id, harness: s.harness, cwd: s.cwd, workdir: s.agentCwd ?? s.cwd, model: s.model, modelNow: s.modelNow, modeNow: s.modeNow, suggestion: s.suggestion, meter: s.meter, sets: s.acp || DIRECT.has(s.harness) || !!s.companion?.setModel, daybreak: s.daybreak, effort: s.effort, mode: s.mode, name: this.nameOf(s), customName: s.customName !== null, title: s.title,
      status: s.status, pid: s.proc?.pid ?? null,
      cols: s.cols, rows: s.rows, createdAt: s.createdAt, lastOutputAt: s.lastOutputAt, exitCode: s.exitCode,
      agentSessionId: s.agentSessionId, resumedFrom: s.resumedFrom, forked: s.forked, hooks: s.hooks, ...(s.acp ? { acp: true } : {}), permissions: [...s.pending.values()].map((p) => p.ask),
      activity: s.activity, progress: s.progress, retry: s.retry, subagents: [...s.subagents.values()].map((a) => ({ ...a })), statusSince: s.statusSince, device: s.device, sent: [...s.sent], choices: s.choices, notices: [...s.notices], profile: s.profile, seq: s.seq,
    };
  }
}

function same(a: string, b: string): boolean {
  const x = Buffer.from(a);
  const y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x, y);
}

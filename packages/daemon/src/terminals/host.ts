/** Terminal sessions the service holds (docs/terminal-v0.md): each one an agent CLI in a pseudo-terminal of its own,
 *  mirrored into a headless terminal so a screen that connects gets the current picture first, then the output as it
 *  comes. Status comes from the agent's hooks where it has them (Claude Code, Codex, Grok, pi's extension), from its
 *  status line (Antigravity) or from a companion beside it (OpenCode's own server), else from output activity. Permission requests from a hook wait here until a screen answers (or the wait runs out and the agent asks
 *  in the terminal). */

import type { Wire } from "../core/wire.js";
import { worthShowing } from "../sessions/titles.js";
import { errorNote } from "../sessions/types.js";
import { claudeMode } from "../sessions/claude.js";
import type { Writing } from "../core/writing.js";
import { randomBytes, randomUUID, timingSafeEqual } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import headless from "@xterm/headless";
import serialize from "@xterm/addon-serialize";
import * as pty from "node-pty";
import { grokCall, grokTitle } from "./grokHooks.js";
import { AGY_RATING_TITLE, AGY_STATUS_EVENT, agyFirstTyped, agyInputState, agyRatingOnScreen, agyStatus, type InputState } from "./agy.js";
import { attachHeld, endHeld, HoldError, startHeld, type HoldPlace, type Holding } from "./held.js";
import { keySequence, replyBytes, type KeyContext } from "./keys.js";
import { asksAgyRating, asksYesOrNo, choicesOnScreen, type ScreenChoices } from "./screenChoices.js";
import { agyLoadingOnScreen, agyRelayNotice, retryOnScreen, type ScreenRetry } from "./screenTrouble.js";
import { inputMarkEnd } from "./inputLine.js";
import { AUTO_RETRY_DELAY_MS, AUTO_RETRY_HARNESSES, AUTO_RETRY_NOTICE_ID, AUTO_RETRY_NOTICE_TEXT, AUTO_RETRY_TEXT, codexErrorOnScreen, isExplicitNonTransientTurnError, isTransientTurnError, isUserTyping } from "./autoRetry.js";
import { setupOnScreen } from "./screenSetup.js";
import { screenView } from "./screenView.js";
import { cachedPrints } from "./programPrint.js";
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
  /** The model it was on before the agent switched on its own (Claude Code's automatic fallback, `source: "auto"`:
   *  its safeguard flagged a request, one after another; `fellBack`), until a model is chosen again (a `/model`, a
   *  picker, one a screen asked for); null when it has not so switched. A session continued or rewound goes on with
   *  it, not with the one fallen back to (user #2273). */
  readonly modelBeforeFallback: string | null;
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
  /** Opened via `claude attach <bgId>` to view a Claude Code background session: no hooks, never joins room seats (#2939). */
  readonly attachedBg?: true;
  /** Waiting for initial startup confirmation in `POST /terminals/:id/notice-action`: excluded from `follow()` until confirmed (#3682). */
  readonly startingRecover?: true;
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
  /** The agent's program has been updated (or another version chosen) since this terminal started it: it runs the
   *  older one until it is restarted (`POST /terminals/restart`, user #4059). Absent: it runs the one there is now, or
   *  that is not known (a program other than the agent's own, as the sign-in's shell or the ACP driver). */
  readonly outdated?: true;
  /** It is to be restarted on the agent's version there is now as soon as it rests (asked while it was busy). */
  readonly restartPending?: true;
  /** The profile it runs under (docs/profiles-v0.md): its id and its name as it was at the start; null: the
   *  Mac's own (`Default`). */
  readonly profile: { readonly id: string; readonly name: string; /** Where its own proxy let traffic out when this terminal was about to start (§4); absent: it has none, this Mac's way out. */ readonly exit?: { readonly ip: string; readonly place: string | null };
    /** The profile's colour, by its name in the palette (§3.2): the dot the screens mark this terminal with. */ readonly color?: string; /** It pays by a key (§3.6): for `Default`, as it was when this terminal was started. */ readonly keyed?: true } | null;
  /** The device the agent says it is (Claude Code's own id for the folder it runs with, docs/profiles-v0.md §3.5);
   *  null: not known (it has not run there yet), or an agent that is not asked. */
  readonly device: string | null;
  /** What the agent's own screen said to commands sent from a screen (`commanded`), the latest last. */
  readonly notices: readonly ScreenNotice[];
  /** A list to choose from that the agent's own screen shows now (`choicesOnScreen`); null when it shows none. */
  readonly choices: ScreenChoices | null;
  /** Replies a screen sent that the agent's record does not hold yet (`replied`): shown at once, as said. */
  readonly sent: readonly SentReply[];
  /** When idle yet `host.say` would refuse right now: why (never contains terminal input text). Null when idle and
   *  ready (or not idle); absent only on synthetic test fixtures. */
  readonly sayBlocked?: string | null;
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
  /** Claude Code: open an already-running background session via `claude attach <bgId>` (no hooks, no --settings). */
  readonly attachedBg?: string;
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
  readonly api?: { readonly name: string; readonly baseUrl?: string; readonly model?: string; /** What the address listed for the key (Codex's catalog, codexCatalog.ts). */ readonly models?: readonly string[]; /** The API it speaks (keyedProviders.ts). */ readonly wire?: Wire };
  /** Its profile has Claude Code's telemetry off (docs/profiles-v0.md §3.7): `DISABLE_TELEMETRY=1`. */
  readonly telemetryOff?: true;
  /** Codex: the thread it goes on with last ran under a profile that pays by a key (its model provider is
   *  AgentSwitch's own), and this terminal pays by none — it runs under the user's own provider, which Codex is told:
   *  else it refuses to start (`Model provider \`agentswitch\` not found`, 2026-10-24). */
  readonly ownProvider?: true;
  /** Its folder is not trusted by being opened here (user #4186); one on the user's list, or trusted before, is. */
  readonly trust?: false;
  readonly hookToken: string;
};
export type LaunchPlan = { readonly file: string; /** The agent's own program, where `file` is a shell that asks for its key first. */ readonly program?: string; readonly args: readonly string[]; readonly env: Record<string, string>; readonly hooks: boolean; readonly companion?: Companion;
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
  /** How `companion.say` stands right now: `"ready"` (known session, no failed delivery pending), `"sending"` (HTTP
   *  request in flight), `"failed"` (last `say` attempt failed), or `"none"` (stopped or no session yet). */
  sayState?(): "ready" | "sending" | "failed" | "none";
  /** A text for the session the program is on, as a message to it, where the companion's server takes one
   *  (OpenCode's `prompt`: it starts a turn, or is taken after the one at work). False: it has no session yet. */
  say?(text: string): Promise<boolean>;
  /** The same for `session` only: not sent when the program is on another ("refused"); "unknown" when it was sent and
   *  nothing says whether it was taken. */
  sayTo?(text: string, session: string): Promise<"given" | "refused" | "unknown">;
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
  /** The session the terminal is on, as its hooks said last: null before any did. */
  current?(): string | null;
  /** The model and the level the program is on, where the companion hears them change (Codex's server: `/model` typed
   *  in the terminal). */
  model?(model: string, effort: string | null): void;
  /** Its turn ended on an error, where the companion hears it (OpenCode's `session.execution.failed`): what went wrong
   *  (`Error: …`). The turn ends as a failed one. */
  failed?(said: string, session?: string): void;
  /** Its turn in `session` began, and ended well or stopped, where the companion hears it (`session.execution.*`), in
   *  the order they happened: one over between two looks was never seen at work, and an end can come long after a look
   *  saw it. */
  began?(session: string): void;
  ended?(session: string): void;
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
  /** How soon after a person entered one of its commands a list that comes up is theirs (`ScreenChoices.own`; default
   *  3 s). */
  readonly ownListMs?: number;
  /** How long a reply its record never took is still shown once the terminal is at rest. */
  readonly sentRestMs?: number;
  /** How long Claude Code's title must say rest before a turn no hook ended is taken as stopped (`titleRestLooks`). */
  readonly titleRestMs?: number;
  /** How long Codex is given to turn its Daybreak switch after its command was typed (default 5 s). */
  readonly daybreakWaitMs?: number;
  /** How long an Antigravity API-key terminal may stand on `Loading...` before its relay is probed (default 20 s). */
  readonly relayWaitMs?: number;
  /** Timeout for one relay probe (default 8 s). */
  readonly relayTimeoutMs?: number;
  /** Automatically type `继续` once when a turn ends on a transient API drop (default true; user #2753). */
  readonly autoRetry?: boolean;
  /** How long to wait after a transient failure before typing `继续` (default 3 s). */
  readonly autoRetryDelayMs?: number;
  /** How long after typing `继续` to hold off room delivery (`say`) and keep the one-shot prompt claim while waiting
   *  for the agent's working hook (default 5 s; review #2802). */
  readonly autoRetryStartMs?: number;
  /** Antigravity: how long after `idle`/`error` to look a second time for an error step (default 1 s). */
  readonly agyErrorLookMs?: number;
  /** Codex: how long after `state=error` to look once more on screen if the error row has not drawn yet (default 200 ms). */
  readonly codexErrorLookMs?: number;
  /** Probes a terminal's API-key relay address when Antigravity stays on `Loading...` with no retry row; false means
   *  the address did not answer at all (user #2575). */
  readonly relayProbe?: (ask: { readonly harness: TerminalHarness; readonly profileId: string; readonly baseUrl: string; readonly signal: AbortSignal; readonly timeoutMs: number }) => Promise<boolean>;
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
   *  an agent that does not, it is only told. `ok`: true when the main turn ended cleanly on `Stop` (separate from
   *  `takes` so safeguard fallback protection still clears when a sub-agent wait holds back `takes`, review #2888). */
  readonly mail?: (id: string, takes: boolean, ok?: boolean) => string | null;
  /** A terminal's main turn is over, however it ended: well, on an error no retry follows, or stopped (Esc, a refusal
   *  the agent gave up on). What it was given is dealt with. Nothing is given here (`mail` does), and it is told before
   *  something new can be. Not told when the program ended in the middle of a turn. */
  readonly turnOver?: (id: string) => void;
  /** A terminal's turn ended with these words of its agent's last (Claude Code's and Codex's end of turn say them):
   *  told before `mail`, which may give it more (a room posts them for it when it posted nothing; user #586). */
  readonly turnSaid?: (id: string, said: unknown) => void;
  /** Whether a room's message started the terminal's turn now ending: kept with the turn's end (`TurnEnd.byRoom`). */
  readonly turnByRoom?: (id: string) => boolean;
  /** What a session in the middle of a turn is given at once, between two of its tool calls; null: nothing. */
  readonly mailNow?: (id: string) => string | null;
  /** The user typed a prompt into the terminal itself (not a room's delivery): a word to give the session with it,
   *  or null (docs/chatroom-v0.md: a member the user talks to directly is reminded to tell its room). */
  readonly prompted?: (id: string, prompt: string) => string | null;
  /** Whether text not sent in an agent's input holds back what a room types in (rooms/settings.ts `holdForDraft`, user
   *  #4150). Absent: it does. */
  readonly holdForDraft?: () => boolean;
  /** Whether what Claude Code asks in terminal `id` (its PermissionRequest hook's `payload`) is answered with allow at
   *  once, no card shown (terminals/bypassAsk.ts, user #4673). `configDir`: where its settings are; null: not known.
   *  Absent: never. */
  readonly allowAsked?: (id: string, payload: Record<string, unknown>, cwd: string, configDir: string | null) => boolean;
  /** The program a new terminal of `harness` starts now (the service's own lookup): a terminal that started another
   *  build of it is `outdated`. Absent: never said. */
  readonly currentProgram?: (harness: TerminalHarness) => string | undefined;
  /** Which build a program's path stands for (`programPrint`); a test's own. */
  readonly programPrint?: (file: string) => string | null;
  /** The program ended (or never started): what was made for this terminal's agent ends too (its browser session). */
  readonly onExit?: (id: string) => void;
  /** A terminal's agent writes this conversation now — one it was started on, or one it says it is in: under which
   *  profile (null: the Mac's own). Kept so the conversation goes on under the same one (docs/profiles-v0.md §3.3). */
  /** A turn of Claude Code's ended on an API error (StopFailure): a refusal among them (api/roomRewind.ts). */
  readonly failed?: (id: string) => void;
  /** Claude Code switched the main conversation to another model on its own, its safeguard having flagged a request
   *  (`fellBack`): the request is being run again there now (api/roomRewind.ts, user #2286). */
  readonly fellBack?: (id: string) => void;
  /** Auto-skip Antigravity's proactive rating prompt by sending `0` (default true, user #5036/#5079). */
  readonly autoSkipAgyRating?: boolean;
  /** Cooldown between auto-skip attempts for Antigravity's rating prompt before falling back to manual waiting (ms). */
  readonly agyRatingRetryMs?: number;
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
  /** A holder's: delivers each decoded chunk with its exact holder byte range `[start, end)`. */
  onDataRange?(cb: (data: string, start: number, end: number) => void): void;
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
  /** `programPrint` of the program when it started (absent in a meta.json written before 1.5.30). */
  readonly programPrint?: string | null;
  readonly effort: string | null;
  /** The model it is on, and the one before a fallback, as its agent said last: said again only with its next turn, or
   *  not at all (absent in a meta.json written before 1.5.30; review #4591). */
  readonly modelNow?: string | null;
  readonly modelBefore?: string | null;
  readonly configDir?: string | null;
  readonly customName: string | null;
  readonly givenName: string | null;
  readonly resumedFrom: string | null;
  readonly forked: boolean;
  readonly attachedBg?: boolean;
  readonly agentSessionId: string | null;
  readonly ownSessionId: string | null;
  readonly sessionByHook: boolean;
  readonly profile: Session["profile"];
  readonly browserKey: string | null;
  /** What the service gave the program: its profile's forwarder (in `proxy`), its browser session, its API relay. */
  readonly given: { readonly proxy?: string; readonly apiBaseUrl?: string; readonly browser?: { readonly session: string; readonly token: string; readonly key?: string } };
  readonly hold: HoldPlace;
  readonly companion: Record<string, unknown> | null;
  /** Emulator modes outside xterm's serializer (DECTCEM 25, SGR mouse 1006, kitty keyboard stack): persisted so a
   *  long-running held terminal whose ring buffer rolled past startup restores them cleanly (user #5358). `modesAt` is
   *  the holder byte offset up to which `s.term` had parsed these modes, so restore skips replaying them `< modesAt`. */
  readonly cursorHidden?: boolean;
  readonly sgrMouse?: boolean;
  readonly kitty?: readonly number[];
  readonly modesAt?: number;
  /** Latest Antigravity error step timestamp already observed/consumed before shutdown, so reattaching a held `agy`
   *  terminal across a daemon restart/update never resurrects an ancient historical error + Retry banner (#5613). */
  readonly agyErrorAt?: number;
};

export class TerminalError extends Error {
  constructor(readonly code: "not_found" | "exited" | "unavailable" | "forbidden" | "invalid" | "busy", message: string) { super(message); }
}

type Listener = (ev: TerminalEvent) => void;
/** How a terminal's turn ended: `line` is the agent's last answer (its start), the error, or the exit. */
/** `byRoom`: a room's message started the turn, as it was when the turn ended (review #2074: asked later, the user's
 *  next prompt or the next message given had changed it). */
export type TurnEnd = { readonly at: number; readonly ok: boolean; readonly line: string; readonly byRoom?: boolean; /** The session it was a turn of, and its number (`Session.turnSeq`): a Retry is of that one only (review #4318). */ readonly session?: string | null; readonly turn?: number; /** True while AgentSwitch is waiting to auto-retry or running its one automatic retry (user #2753). */ readonly retrying?: true };
/** One in-flight automatic retry attempt ("重试票", lead #2826): created when an attributable transient failure is
 *  eligible for auto-retry; every exit (cancel, send-failed, start-timeout, abort, 2nd failure, success, drop) settles
 *  through `settleRetryTicket` so `retrying` is stripped and deferred `opts.failed` fires at most once. */
type RetryTicket = {
  readonly gen: number;
  readonly turnSeq: number;
  readonly startedAt: number | null;
  readonly inputSeq: number;
  phase: "pending" | "sending" | "awaiting-start" | "running";
  pendingFailed: boolean;
  claimPrompt: boolean;
  delayTimer: NodeJS.Timeout | null;
  startTimer: NodeJS.Timeout | null;
};

/** `call`: the agent's own id of the tool call the request is for, where its hooks gave one (`Session.calls`). */
type Pending = { readonly ask: PermissionAsk; readonly resolve: (r: PermissionReply | null) => void; readonly timer: NodeJS.Timeout; readonly call?: string; readonly agentId?: string };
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
/** Codex: second look for its screen error block after `OSC 7501 state=error` in case the row draws right after the OSC. */
const CODEX_ERROR_LOOK_MS = 200;
/** How long after auto-retry submits `继续` to wait for the retried turn to start before releasing the `say` guard. */
const AUTO_RETRY_START_MS = 5_000;
/** How far behind the looks at OpenCode's server its stream of events may be, for a beginning heard late to be taken
 *  for the turn they saw end. */
const HEARD_LATE_MS = 5_000;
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
/** Claude Code's window title while it works (`◐ …` and `◑ …` in turn; braille before that) and at rest (`✳ …`). */
const CLAUDE_SPINS = /^\s*[◐◑◒◓⠀-⣿]/u;
const CLAUDE_RESTS = /^\s*✳/u;
const DEFAULTS = { scrollback: 5000, snapshotScrollback: 1000, idleAfterMs: 3000, compactLookMs: 400, progressLookMs: 1000, choiceLookMs: 250, sentRestMs: 5000, titleRestMs: 1500, relayWaitMs: 20_000, relayTimeoutMs: 8_000, autoRetry: true, autoRetryDelayMs: AUTO_RETRY_DELAY_MS, autoRetryStartMs: AUTO_RETRY_START_MS, agyErrorLookMs: AGY_ERROR_LOOK_MS, codexErrorLookMs: CODEX_ERROR_LOOK_MS, permissionTimeoutMs: 30 * 60_000, killGraceMs: 3000, sizeReleaseMs: 3000 };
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
/** Claude Code's own switch from model `from` to `to` (PostModelSwitch `source: "auto"`) is its fallback after its
 *  safeguard flagged a request, not plan mode's (`opusplan`: Opus while planning, Sonnet otherwise; a Haiku session
 *  planning on Sonnet): a fallback stays in its family (Opus 5.5 → Opus 5 or Opus 4.8, Sonnet 5.5 → Sonnet 5) or goes
 *  from a Fable model to an Opus one. A model whose family its id does not say (a gateway's own) is taken as one. */
export function fellBack(from: string, to: string): boolean {
  const family = (id: string) => /fable|opus|sonnet|haiku/i.exec(id)?.[0].toLowerCase();
  const a = family(from), b = family(to);
  return !a || !b || a === b || a === "fable";
}

/** What a terminal's session goes on with when it is continued under another profile (Continue As), rewound, or
 *  resumed for its seat (user #2273): the model chosen — the one before Claude Code fell back on its own, else the one
 *  it says it is on, else the one it started with — and how it asks now: Claude Code's own word in the terminals'
 *  three, never more than it allowed (a narrower one asks each time); another agent's, bypass when it has gone there;
 *  else the one it started in. */
export function goesOnWith(info: TerminalInfo): { readonly model: string | null; readonly mode: PermissionMode } {
  const said = info.modeNow ? (info.harness === "claude-code" || info.harness === "agy" ? claudeMode(info.modeNow) : /bypass/i.test(info.modeNow) ? "bypass" : undefined) : undefined;
  return { model: info.modelBeforeFallback ?? info.modelNow ?? info.model, mode: said ?? info.mode };
}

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
export type ScreenRow = { readonly text: string; readonly dim: readonly boolean[];
  /** Which of its characters are drawn in a grey (a palette grey, or an RGB one): an agent's hint in its empty input
   *  may be grey without being dim (Antigravity 1.5.31, user #4120). Absent: not read. */
  readonly grey?: readonly boolean[] };

/** Muted grey or low-chroma theme placeholder colour: neither near-black light-theme ink (`max < 55`) nor near-white
 *  dark-theme ink (`max > 210` / `min > 190`), allowing tinted Antigravity themes (Winter, Tokyo Night, Solarized) whose
 *  placeholder RGB has a blue/green cast (user #5710). */
function mutedRgb(r: number, g: number, b: number): boolean {
  const max = Math.max(r, g, b), min = Math.min(r, g, b), diff = max - min;
  if (max < 55 || max > 210 || min > 190) return false;
  return diff <= 24 || (diff <= 80 && diff * 2 <= max);
}

/** A cell drawn in a faint/muted colour: bright black, mid-tone palette grey (236–250), or a 256-colour cube / RGB
 *  colour passing `mutedRgb`. */
function greyCell(cell: import("@xterm/headless").IBufferCell): boolean {
  if (cell.isFgPalette()) {
    const c = cell.getFgColor();
    if (c === 8 || (c >= 236 && c <= 250)) return true;
    if (c >= 16 && c <= 231) {
      const idx = c - 16, steps = [0, 95, 135, 175, 215, 255];
      return mutedRgb(steps[Math.floor(idx / 36)]!, steps[Math.floor(idx / 6) % 6]!, steps[idx % 6]!);
    }
    return false;
  }
  if (cell.isFgRGB()) {
    const c = cell.getFgColor();
    return mutedRgb((c >> 16) & 255, (c >> 8) & 255, c & 255);
  }
  return false;
}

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

/** Harnesses whose terminal accepts typed room messages via `host.say`. */
const SAY_HARNESSES: ReadonlySet<TerminalHarness> = new Set(["codex", "opencode", "grok", "agy", "claude-code"]);

/** Reasons `TerminalHost.say` refuses delivery (no trailing Chinese full stop, never contains terminal input text). */
export const SAY_BLOCK_REASONS = {
  exited: "终端已结束",
  notReady: "终端未就绪",
  working: "正在工作",
  waiting: "正在等权限或回答",
  agyRating: AGY_RATING_TITLE,
  autoRetry: "正在自动重试",
  confirming: "正在确认上一轮结果",
  sending: "正在尝试投递",
  companionFailed: "上次通过伴随服务投递失败",
  unsupported: "该终端不支持直接输入投递",
  learning: "正在读取命令列表",
  setup: "正在做首次设置",
  choices: "屏幕上有选项列表",
  draft: "输入框里有字",
  draftCommand: "输入框里有命令",
  noInput: "屏幕上没看到输入框",
} as const;

/** What a failed turn is tried again with, when the user presses Retry. */
export const RETRY_TEXT = "continue";
/** A second Retry of one failure within this long is the same press come twice (the Mac's and a phone's): the agent
 *  has not said yet that it began. */
const RETRY_AGAIN_MS = 10_000;
/** Sent, with no word on whether it was taken. */
const RETRY_UNKNOWN = "没有收到回应，可能已经重试了，请先看终端";
/** How long the ACP driver has to say whether it took a Retry; one from before 2026-12-22 never says. */
const ACP_RETRY_MS = 4_000;

const TYPING_ONLY_SAY_BLOCKS: ReadonlySet<string> = new Set([
  SAY_BLOCK_REASONS.unsupported,
  SAY_BLOCK_REASONS.learning,
  SAY_BLOCK_REASONS.setup,
  SAY_BLOCK_REASONS.choices,
  SAY_BLOCK_REASONS.draft,
  SAY_BLOCK_REASONS.draftCommand,
  SAY_BLOCK_REASONS.noInput,
]);

/** True when `reason` only prevents terminal-typing delivery (`host.say`) and a live waiting hook program
 *  (`RoomDelivery.waitingNow`) still delivers directly without typing. */
export function isTypingOnlySayBlock(reason: string): boolean {
  return TYPING_ONLY_SAY_BLOCKS.has(reason);
}

/** Whether the agent's input line (`›` / `❯` / `»`, `inputMarkEnd`) is on screen and empty, has non-dim text typed in
 *  it, or is not visible. Codex's earlier messages above it, with their dim `›`, are not taken for it. */
/** The shell's input in place of the agent's (Codex's and Claude Code's `!`): what is typed there is run as a command.
 *  Only at the row's start, or right after a box's `│`, where the input's first line begins: a line the input continues
 *  on is indented, and an `!` there is text typed (`› example` then `  ! example`, review #3929). */
const SHELL_MARK = /^(?:\s*[│|]\s*)?(!)(?=\s|$)/u;
/** The rule over the input's box, from the row's start: a line of `─` typed or pasted into the input is indented. */
const INPUT_RULE = /^[─━]{8,}\s*$/u;

/** Whether the input's line `row` (its mark's line) is drawn in a box with sides: it begins with `│` / `|`. */
function boxSides(row: ScreenRow): boolean {
  return /^\s*[│|]/u.test(row.text);
}

/** The first character typed in `row`, from column `from`; null: none. Typed: not dim, not space, and not a side of the box the input
 *  is drawn in — `boxed` read off the mark's line, not this row's: with no sides, a `|` typed on a continued line is text
 *  (review #3975, #3982). */
function firstTyped(row: ScreenRow, from: number, boxed: boolean): string | null {
  for (let x = from; x < row.text.length; x++) {
    const c = row.text[x]!;
    if (c.trim() && !row.dim[x] && !(boxed && /[│|]/u.test(c))) return c;
  }
  return null;
}

export function inputState(rows: readonly ScreenRow[]): InputState {
  return readInput(rows).state;
}

/** The input's state and, for a draft, the first character typed in it — of the whole box, from its first row, when it
 *  is drawn between two rules: a `/` there is a command of the agent's, on the mark's row or under it (review #4161). */
export function readInput(rows: readonly ScreenRow[]): { readonly state: InputState; readonly first: string | null } {
  const missing = { state: "missing", first: null } as const;
  for (let i = rows.length - 1; i >= 0; i--) {
    const row = rows[i]!;
    // Its shell's input below anything that looks like the agent's (an answer quoting `› 示例`): there is no input of
    // the agent's to type into (review #3907) — a message would be run as a command there.
    const shell = SHELL_MARK.exec(row.text);
    if (shell && !row.dim[shell[0].length - 1]) return missing;
    const from = inputMarkEnd(row.text, row.dim);
    if (from < 0) continue;
    // A line of its shell's input above it in the same box (to the rule over the box): what looked like the agent's
    // input is a line of a command being typed (`! ls` then `  › other`, review #3916).
    let top = -1;
    for (let j = i - 1; j >= 0; j--) {
      const above = rows[j]!;
      if (INPUT_RULE.test(above.text)) { top = j; break; }
      const sh = SHELL_MARK.exec(above.text);
      if (sh && !above.dim[sh[0].length - 1]) return missing;
    }
    const boxed = boxSides(row);
    // In a box (a rule over it and one under it), any line of it typed in is a draft too: a continued line (`› first`
    // then `  ›`), or the line under an empty first one (review #3975). Without both rules nothing else is read as
    // the input — an answer above it or hints below are not.
    let bottom = -1;
    for (let j = i + 1; j < rows.length; j++) if (INPUT_RULE.test(rows[j]!.text)) { bottom = j; break; }
    const first = firstTyped(row, from, boxed);
    if (top >= 0 && bottom >= 0) {
      // The box's first row begins with its mark; the lowest one (`i`) may be a line of the draft's. Where that row has
      // none, what is between the rules may be more than the input: the mark's own row says what is typed first.
      const head = inputMarkEnd(rows[top + 1]!.text, rows[top + 1]!.dim);
      if (head < 0 && first !== null) return { state: "draft", first };
      for (let j = top + 1; j < bottom; j++) {
        const c = j === i ? first : firstTyped(rows[j]!, j === top + 1 ? Math.max(0, head) : 0, boxed);
        if (c !== null) return { state: "draft", first: c };
      }
    }
    if (first !== null) return { state: "draft", first };
    return { state: "empty", first: null };
  }
  return missing;
}

/** The agent's input line is on the screen and holds nothing typed: its mark, then nothing or only its dim words (a
 *  placeholder, what it suggests). Rows from `screenRows`. */
export function inputEmpty(rows: readonly ScreenRow[]): boolean {
  return inputState(rows) === "empty";
}
const COMMAND_STEP_MS = 90;
const COMMAND_STEPS = 60;
const COMMAND_STILL = 5;

/** What an agent's screen said to one of its own commands (`/daybreak` → `Daybreak off. Applies to new turns.`,
 *  `/model` → `Model changed to gpt-6-sol high`). The agent writes such lines on its screen and not into its record,
 *  so a screen that shows the record had nothing to show for the command (2026-10-08, user: 我输入/daybreak都没反应
 *  然后cli有回应 简略界面没反应). */
export type NoticeAction = {
  readonly id: string;
  readonly label: string;
  readonly tone?: "primary" | "danger";
  /** Optional confirmation copy shown by the client before running this action. */
  readonly confirm?: string;
};
export type ScreenNotice = {
  readonly id: string;
  readonly text: string;
  readonly at: number;
  readonly actions?: readonly NoticeAction[];
};
const MAX_NOTICES = 8;
/** The one notice that says the agent is trying to reach its service again (`troubleLooks`). */
const TROUBLE_NOTICE = "trouble";
/** The one notice that says an Antigravity API-key profile's relay did not answer (`relayLooks`). */
const RELAY_NOTICE = "relay";
/** The one notice that says the agent is setting itself up on its screen — Claude Code, Antigravity, Codex (`setupLooks`). */
const SETUP_NOTICE = "setup";
/** Claude Code `--resume` exited because the session is running in Claude's own background (`claude --bg`, #2939). */
export const BG_RUNNING_NOTICE = "bg-running";
/** Notice shown in simple view for a `claude attach <bgId>` terminal (#2939). */
export const BG_ATTACH_NOTICE = "bg-attach";
export const BG_ATTACH_TEXT = "这是 Claude 后台会话的画面";
export const BG_RUNNING_TEXT = "这个对话还在 Claude 后台运行，同一会话不能同时打开两份";
export const BG_RUNNING_ACTIONS: readonly NoticeAction[] = [
  { id: "attach", label: "打开它", tone: "primary" },
  { id: "stop-resume", label: "停掉再恢复", tone: "danger", confirm: "会停掉它手上正在干的活，对话保留" },
  { id: "fork", label: "复制一份" },
];
/** Actions offered after `claude stop <bgId>` already succeeded but launching the resumed terminal failed/timed out (#3693). */
export const BG_STOPPED_ACTIONS: readonly NoticeAction[] = [
  { id: "stop-resume", label: "恢复对话", tone: "primary" },
  { id: "fork", label: "复制一份" },
];
/** Strict shape for a Claude Code background session id passed to `claude attach` / `claude stop`: hex or UUID only. */
export const CLAUDE_BG_ID = /^(?:[0-9a-f]{8,64}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/i;

/** Detects Claude Code's "That session is running in the background (<id>). Run `claude attach <id>` ... `claude stop
 *  <id>` ... --fork-session" exit message and returns the strictly validated `<id>`, or null. */
export function claudeBgRunningId(raw: string): string | null {
  const plain = raw.slice(-16_384).replace(/\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[\s\S])/gu, "");
  // Capture complete argument tokens in all three places before validating hex/UUID (review #3683).
  const bg = /running in the background\s*\(([^)\s]+)\)/i.exec(plain)?.[1];
  const attach = /claude\s+attach\s+([^\s`'".,;)]+)/i.exec(plain)?.[1];
  const stop = /claude\s+stop\s+([^\s`'".,;)]+)/i.exec(plain)?.[1];
  if (!bg || !attach || !stop || !/--fork-session/i.test(plain)) return null;
  if (!CLAUDE_BG_ID.test(bg) || !CLAUDE_BG_ID.test(attach) || !CLAUDE_BG_ID.test(stop)) return null;
  if (bg.toLowerCase() !== attach.toLowerCase() || bg.toLowerCase() !== stop.toLowerCase()) return null;
  return bg;
}
const NOTICE_LOOKS_MS = [500, 1500];
/** A list that comes up this soon after a person entered one of the agent's commands is one they opened
 *  (`ScreenChoices.own`). */
const OWN_LIST_MS = 3000;
/** How much of a person's input line is kept to tell a command (`byPerson`). */
const MAX_TYPED_LINE = 200;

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

/** An input line (`inputMarkEnd`, with the row's dim when known), or one marked `>` as some agents mark theirs. */
const promptRow = (row: string, dim?: readonly boolean[]): boolean => inputMarkEnd(row, dim) >= 0 || /^\s*(?:[│|]\s*)?>(?:\s|$)/u.test(row);

/** What is new on `after` above its input line. With `after` as `screenRows` reads it, an old message's dim `›` is
 *  not where that ends (one may stand below the input, or be all there is while the input is not drawn yet); and an
 *  old message, dim or not, is never itself what was printed. */
export function printedSince(before: readonly string[], afterRows: readonly (string | ScreenRow)[]): string {
  const had = new Set(before.map((l) => l.trim()));
  const after = afterRows.map((r) => (typeof r === "string" ? r : r.text));
  let end = after.length;
  for (let i = after.length - 1; i >= 0; i--) {
    const r = afterRows[i]!;
    if (promptRow(after[i]!, typeof r === "string" ? undefined : r.dim)) { end = i; break; }
  }
  return after.slice(0, end)
    .filter((l) => l.trim() && !had.has(l.trim()) && !/^[\s─━╭╮╰╯│|]+$/u.test(l) && !promptRow(l) && !chrome(l))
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
    const row = lineRow(line, term.cols);
    if (row.text) out.unshift(row);
  }
  return out;
}

/** The screen as it stands, blank rows too (none after the last): what `codexErrorOnScreen` reads, row for row as
 *  the screen's text, with each row's dim characters, so an old message's dim `›` is not taken for the input. */
export function screenAllRows(term: Parameters<typeof screenRows>[0]): ScreenRow[] {
  const buffer = term.buffer.active;
  const out: ScreenRow[] = [];
  for (let y = buffer.baseY; y < buffer.baseY + term.rows; y++) {
    const line = buffer.getLine(y);
    out.push(line ? lineRow(line, term.cols) : { text: "", dim: [] });
  }
  while (out.length && !out[out.length - 1]!.text) out.pop();
  return out;
}

/** One row's text, its trailing blanks cut, and which of its characters are dim. */
function lineRow(line: import("@xterm/headless").IBufferLine, cols: number): ScreenRow {
  let text = "";
  const dim: boolean[] = [], grey: boolean[] = [];
  for (let x = 0; x < cols; x++) {
    const cell = line.getCell(x);
    if (!cell) break;
    const chars = cell.getChars();
    if (!chars && cell.getWidth() === 0) continue;   // the second half of a wide character
    for (const ch of chars || " ") { text += ch; dim.push(!!cell.isDim()); grey.push(greyCell(cell)); }
  }
  text = text.replace(/\s+$/, "");
  return { text: text.trim() ? text : "", dim: dim.slice(0, text.length), grey: grey.slice(0, text.length) };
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
   *  request is for, scoped by owner (`agentId`, null = main) so main and sub-agent calls never cross-match (#2871). */
  readonly calls = new Map<string, { tool: string; input: string; agentId: string | null }>();
  chunks: Chunk[] = [];
  bytes = 0;
  seq = 0;
  /** Output up to here is in the headless terminal (its writes are asynchronous). */
  parsedSeq = 0;
  proc: Pty | null = null;
  /** Its holder's place (held.ts) when a holder holds it; null: node-pty in this process. */
  hold: HoldPlace | null = null;
  given: KeptTerminal["given"] = {};
  /** Main session's own turn state — changed ONLY by main session events, never by sub-agent hooks (lead #2878). */
  mainStatus: "idle" | "working" | "exited" = "idle";
  /** Displayed terminal status (`exited`, `waiting` whenever any main or sub-agent prompt waits, else `mainStatus`). */
  status: TerminalStatus = "idle";
  statusSince: number;
  /** Since when its screen has looked at rest while its state says it works (`restingOnScreen`); null: not so. */
  quietSince: number | null = null;
  /** Claude Code's title in the turn at work: whether it has been seen to say its work (one that stands still says
   *  nothing), and says rest now. Forgotten with the turn (`titleForgets`). */
  titleSpins = false;
  titleRests = false;
  titleRestTimer: NodeJS.Timeout | null = null;
  activity: { tool: string; target: string; note?: string } | null = null;
  /** What it is writing now (docs/simple-view-v0.md §5.14): never stored, gone when it rests. */
  writing: Writing | null = null;
  /** The folder the agent last said it works in (a hook call's `cwd`); null before it says. */
  agentCwd: string | null = null;
  /** The model the agent says it is on now (PostModelSwitch); and one a screen asked for a moment ago. */
  modelNow: string | null = null;
  /** `TerminalInfo.modelBeforeFallback`. */
  modelBefore: string | null = null;
  /** Claude Code's config folder as it was started (`CLAUDE_CONFIG_DIR`, else `~/.claude`): its settings are there. */
  configDir: string | null = null;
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
  /** Antigravity: when the current/latest `working` turn started (`null` if no turn has started yet), and whether a
   *  real turn just finished and is still eligible for error attribution (#2823). */
  agyTurnStartAt: number | null = null;
  agyTurnActive = false;
  /** User input sequence frozen at the turn's FIRST finish (`idle`/`error`); duplicate status lines must never reset it (#2803). */
  agyTurnEndInputSeq: number | null = null;
  agyPendingOk = false;
  agyPendingFailed = false;
  agyPendingMail = false;
  agyHolding = false;
  /** Codex: brief second look for its screen error block after `state=error`, and the stale error standing at turn start (#2806). */
  codexLook: NodeJS.Timeout | null = null;
  codexLookInputSeq = 0;
  codexTurnStartError: string | null = null;
  /** Automatic one-shot retry after a transient API drop (`autoRetry.ts`, user #2753, lead #2826). */
  retryTicket: RetryTicket | null = null;
  retryBudget: "ready" | "spent" = "ready";
  retryGen = 0;
  /** Monotonic turn counter incremented whenever the terminal enters `working`. */
  turnSeq = 0;
  /** Turn sequence already settled (cancelled/aborted/failed/timed out/succeeded): duplicate failures for the same
   *  turn cannot resurrect a cancelled retry ticket (review #2831). */
  retrySettledTurnSeq = -1;
  /** Turn sequence whose `opts.failed` notification has already been emitted (at most once per turn). */
  retryFailedTurnSeq = -1;
  /** Turn sequence whose end `opts.turnOver` was told of (at most once per turn). */
  overTurnSeq = -1;
  /** The turn its agent's server last said began (`CompanionLink.began`), until it says that one ended: its sequence,
   *  or `unseen` while no look has seen it at work. */
  run: number | "unseen" | null = null;
  /** The last turn it said the beginning of. */
  heardTurnSeq = -1;
  /** A turn the looks saw end before its beginning was heard: the next beginning is that one's, if it comes soon. */
  owed: { readonly turn: number; readonly until: number } | null = null;
  /** Monotonic count of real user typing/input events (ignoring focus/mouse noise). */
  userInputSeq = 0;
  meter: TerminalMeter | null = null;
  agyModel = "";
  /** Sub-agents at work, by their id; and the Agent tool calls not yet started as one (what each was sent to do). */
  readonly subagents = new Map<string, { id: string; type: string; name: string; activity: { tool: string; target: string; note?: string } | null; since: number }>();
  /** Sub-agent ids currently waiting on a terminal permission prompt (from `Notification(permission_prompt)` or a
   *  timed-out sub-agent `PermissionRequest`); cleared individually on that sub-agent's next tool end or stop (#2869). */
  readonly subagentWaits = new Set<string>();
  /** Main session is waiting on a terminal permission prompt (main `Notification(permission_prompt)`, timed-out main
   *  `PermissionRequest`, `PiWaiting`, or companion `waiting`). */
  mainPromptWait = false;
  /** Antigravity CLI's bottom proactive rating prompt is currently on screen (`agyRatingOnScreen`). */
  agyRatingSeen = false;
  /** True only when the rating prompt should surface `waiting` + manual Skip to the user (auto-skip off or exhausted, #5403). */
  agyRatingWait = false;
  agyRatingSkipTries = 0;
  agyRatingSkipAt = 0;
  agyRatingTimer: NodeJS.Timeout | null = null;
  launches: { type: string; name: string; at: number }[] = [];
  /** How the last turn ended (assistant-v0 §4 "结果要提示"): the agent said it ended, or it failed (an API error the
   *  agent reported, the program exiting with an error). `line`: what to read — kept in memory only. */
  lastTurn: TurnEnd | null = null;
  /** The failure last tried again by the user (`retryFailed`): its turn's end, and when. */
  retried: { readonly end: number; readonly at: number } | null = null;
  /** A Retry on its way to the agent's own server or driver: no second one before that is answered, however long. */
  retrySending = false;
  /** The Retry the ACP driver was asked for and has not answered: its number, and who waits. */
  acpRetry: { readonly ask: string; readonly answer: (why: string | null) => void } | null = null;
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
  attachedBg = false;
  startingRecover = false;
  /** True once a recovery-spawned terminal received an explicit main SessionStart or AcpSession (#3696). */
  recoverReady = false;
  /** Validated Claude background session id when a resumed Claude Code exited with "running in the background". */
  bgRunningId: string | null = null;
  /** True once `claude stop <bgId>` already succeeded on this exited terminal so retries never call stop twice (#3693). */
  bgStopped = false;
  /** The continued session's title, the name until the agent sets a title of its own. */
  givenName: string | null = null;
  /** The title of the session it writes as the list has it (`saidTitle`), once there is one. */
  saidName: string | null = null;
  exitCode: number | null = null;
  agentSessionId: string | null = null;
  /** Counts real session switches (`A` → `B`, not the first `null` → `A`), so an in-flight model change started before
   *  the first hook never stamps the old session's model onto a later one (review #4601, #4602). */
  sessionSwitch = 0;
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
  profile: { id: string; name: string; exit?: { ip: string; place: string | null }; color?: string; keyed?: true } | null = null;
  /** Its profile's own browser, by its key (docs/profiles-v0.md §5.1); null: the shared one. */
  browserKey: string | null = null;
  device: string | null = null;
  /** What its screen said to commands sent from a screen (`commanded`). */
  notices: ScreenNotice[] = [];
  /** The program it runs (the launcher's), for what is learned of that program (`learnCommands`). */
  program = "";
  /** `programPrint` of the agent's own program when it started; null: not the agent's own (or not found). */
  programPrint: string | null = null;
  /** To be restarted as soon as it rests (`TerminalHost.restartWhenIdle`). */
  restartPending = false;
  learning = false;
  /** While its commands are learned: the `/` typed into its input may still be there (`learnCut`). */
  learnSlash = false;
  /** While its commands are learned: something else was typed in meanwhile — the learning stops and keeps nothing. */
  learnCut = false;
  /** The list its screen shows to choose from (`choiceLooks`). */
  choices: ScreenChoices | null = null;
  /** When a person last entered one of its commands from a screen, or took a row of a list they opened (`byPerson`):
   *  a list that comes up right after is theirs. 0 once anything else was sent it. */
  commandAt = 0;
  /** What a person has typed on its input line so far, from a full keyboard (`byPerson`). */
  typedLine = "";
  /** What its screen says of trying to reach its service again (`troubleOnScreen`); "" when it says nothing. */
  trouble = "";
  /** The same line read for what it waits for (`retryOnScreen`); null when its screen says nothing of it. */
  retry: TerminalRetry | null = null;
  /** The API-key profile's relay address this terminal was started with (`req.profile.api.baseUrl`); null if none. */
  apiBaseUrl: string | null = null;
  relayTimer: NodeJS.Timeout | null = null;
  relayAbort: AbortController | null = null;
  /** True once this turn has already probed `apiBaseUrl` (at most once per turn). */
  relayProbed = false;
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
  heldEnd: number | undefined = undefined;
  /** The program asked for mouse reports in SGR form. */
  sgrMouse = false;
  /** The program hid the terminal's cursor (`CSI ? 25 l`) and has not shown it again. */
  cursorHidden = false;
  /** The kitty keyboard protocol's flags, the current ones last. */
  kitty: number[] = [];
  /** Holder byte offset up to which `term` has finished parsing (`cursorHidden`/`sgrMouse`/`kitty` reflect `< modesAt`). */
  modesAt = 0;
  /** True while replaying already-accounted bytes `< modesPauseUntil` after a rolled-ring restore (`#5362`). */
  modesPaused = false;
  modesPauseUntil: number | null = null;
  modesBarrier = false;
  modesResumeQueue: Array<{ data: string; start: number | undefined; end: number | undefined }> = [];
  modePersistTimer: NodeJS.Timeout | null = null;
  onModeChange: (() => void) | null = null;
  heldTimer: NodeJS.Timeout | null = null;

  constructor(readonly id: string, readonly harness: TerminalHarness, readonly cwd: string, readonly model: string | null, readonly mode: PermissionMode, readonly hookToken: string,
    readonly createdAt: number, public cols: number, public rows: number, scrollback: number) {
    this.term = new headless.Terminal({ cols, rows, scrollback, allowProposedApi: true });
    this.ser = new serialize.SerializeAddon();
    // It reads the screen as shown: lines cut at the screen's width (screenView.ts: a narrowed screen keeps wider lines).
    this.ser.activate(screenView(this.term) as unknown as Parameters<typeof this.ser.activate>[0]);
    // xterm's modes do not say how mouse reports are encoded: watch the program set and reset SGR form (1006).
    // Nor whether the cursor is hidden (DECTCEM, 25): watched too, so that a screen attaching later does not show and
    // blink a cursor the program hid (agy hides it from its start and draws its own; user #3763).
    const sgr = (on: boolean) => (params: (number | number[])[]) => {
      if (this.modesPaused) return false;
      const has = (n: number) => params.some((p) => p === n || (Array.isArray(p) && p.includes(n)));
      let changed = false;
      if (has(1006) && this.sgrMouse !== on) { this.sgrMouse = on; changed = true; }
      if (has(25) && this.cursorHidden !== !on) { this.cursorHidden = !on; changed = true; }
      if (changed) this.onModeChange?.();
      return false;   // the terminal still handles the sequence itself
    };
    this.term.parser.registerCsiHandler({ prefix: "?", final: "h" }, sgr(true));
    this.term.parser.registerCsiHandler({ prefix: "?", final: "l" }, sgr(false));
    // A full reset (RIS, `ESC c`) or a soft one (DECSTR, `CSI ! p`) shows the cursor again.
    const shown = () => { if (!this.modesPaused && this.cursorHidden) { this.cursorHidden = false; this.onModeChange?.(); } return false; };
    this.term.parser.registerEscHandler({ final: "c" }, shown);
    this.term.parser.registerCsiHandler({ intermediates: "!", final: "p" }, shown);
    // The kitty keyboard protocol's flags, a stack the program pushes (`CSI > f u`), pops (`CSI < n u`) and sets
    // (`CSI = f ; m u`). Its query (`CSI ? u`) goes unanswered: xterm encodes no other key that way, so Claude Code,
    // which asks first, keeps the legacy keys.
    const num = (p: number | number[] | undefined, d: number): number => (typeof p === "number" ? p : d);
    this.term.parser.registerCsiHandler({ prefix: ">", final: "u" }, (params) => { if (this.modesPaused) return true; this.kitty.push(num(params[0], 0)); this.onModeChange?.(); return true; });
    this.term.parser.registerCsiHandler({ prefix: "<", final: "u" }, (params) => {
      if (this.modesPaused) return true;
      const before = this.kitty.length;
      this.kitty.splice(-Math.max(1, num(params[0], 1)));
      if (this.kitty.length !== before) this.onModeChange?.();
      return true;
    });
    this.term.parser.registerCsiHandler({ prefix: "=", final: "u" }, (params) => {
      if (this.modesPaused) return true;
      const prev = this.kitty.join(",");
      const flags = num(params[0], 0), mode = num(params[1], 1), top = this.kitty.pop() ?? 0;
      this.kitty.push(mode === 1 ? flags : mode === 2 ? top | flags : top & ~flags);
      if (this.kitty.join(",") !== prev) this.onModeChange?.();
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
  private readonly o: Required<Omit<TerminalHostOptions, "launcher" | "now" | "floor" | "mail" | "turnOver" | "turnSaid" | "turnByRoom" | "mailNow" | "prompted" | "onExit" | "onRemove" | "onLeft" | "onSession" | "onTitle" | "modelNamed" | "onRename" | "customTitle" | "saidTitle" | "deviceOf" | "hold" | "failed" | "fellBack" | "agyError" | "modelGate" | "relayProbe" | "currentProgram" | "programPrint" | "holdForDraft" | "allowAsked">> & { now: () => number };
  private helperChecked = false;
  /** Which build a program's path stands for, asked again at most every few seconds. */
  private readonly print: { get(file: string): string | null; fresh(file: string): string | null };

  constructor(private readonly opts: TerminalHostOptions) {
    this.print = opts.programPrint ? { get: opts.programPrint, fresh: opts.programPrint } : cachedPrints();
    this.o = {
      bufferBytes: opts.bufferBytes ?? DEFAULT_BUFFER_BYTES,
      scrollback: opts.scrollback ?? DEFAULTS.scrollback,
      snapshotScrollback: opts.snapshotScrollback ?? DEFAULTS.snapshotScrollback,
      idleAfterMs: opts.idleAfterMs ?? DEFAULTS.idleAfterMs,
      compactLookMs: opts.compactLookMs ?? DEFAULTS.compactLookMs,
      progressLookMs: opts.progressLookMs ?? DEFAULTS.progressLookMs,
      sentRestMs: opts.sentRestMs ?? DEFAULTS.sentRestMs,
      titleRestMs: opts.titleRestMs ?? DEFAULTS.titleRestMs,
      choiceLookMs: opts.choiceLookMs ?? DEFAULTS.choiceLookMs,
      ownListMs: opts.ownListMs ?? OWN_LIST_MS,
      daybreakWaitMs: opts.daybreakWaitMs ?? DAYBREAK_WAIT_MS,
      relayWaitMs: opts.relayWaitMs ?? DEFAULTS.relayWaitMs,
      relayTimeoutMs: opts.relayTimeoutMs ?? DEFAULTS.relayTimeoutMs,
      autoRetry: opts.autoRetry ?? DEFAULTS.autoRetry,
      autoSkipAgyRating: opts.autoSkipAgyRating ?? true,
      agyRatingRetryMs: opts.agyRatingRetryMs ?? 2_000,
      autoRetryDelayMs: opts.autoRetryDelayMs ?? DEFAULTS.autoRetryDelayMs,
      autoRetryStartMs: opts.autoRetryStartMs ?? DEFAULTS.autoRetryStartMs,
      agyErrorLookMs: opts.agyErrorLookMs ?? DEFAULTS.agyErrorLookMs,
      codexErrorLookMs: opts.codexErrorLookMs ?? DEFAULTS.codexErrorLookMs,
      permissionTimeoutMs: opts.permissionTimeoutMs ?? DEFAULTS.permissionTimeoutMs,
      sizeReleaseMs: opts.sizeReleaseMs ?? DEFAULTS.sizeReleaseMs,
      killGraceMs: opts.killGraceMs ?? DEFAULTS.killGraceMs,
      now: opts.now ?? Date.now,
    };
  }

  /** Starts an agent. The terminal is listed from the moment it is made (a second resume of the same session finds it),
   *  while a companion starts; the program follows. */
  async spawn(req: { harness: TerminalHarness; cwd: string; model?: string; effort?: string; resume?: string; fork?: boolean; attachedBg?: string; startingRecover?: boolean; name?: string; mode?: PermissionMode; allowBypass?: boolean; cols?: number; rows?: number; profile?: { id: string; name: string; /** Absent: it runs in the Mac's own folder. */ home?: string; isolated?: true; proxy?: string; exit?: { ip: string; place: string | null }; browserKey?: string; color?: string; api?: { baseUrl?: string; model?: string }; telemetryOff?: true }; signIn?: true;
    /** Codex: the thread it goes on with last ran under a profile that pays by a key, and this one pays by none. */ ownProvider?: true; trust?: false }): Promise<TerminalInfo> {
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
      plan = this.opts.launcher({ id, harness: req.harness, cwd: req.cwd, hookToken, mode: req.mode ?? "manual", ...(gate ? { gate } : {}), ...(req.profile ? { ...(req.profile.isolated ? { isolated: true as const } : {}), ...(req.profile.home ? { configHome: req.profile.home } : {}), ...(req.profile.proxy ? { proxy: req.profile.proxy } : {}), ...(req.profile.browserKey ? { browserKey: req.profile.browserKey } : {}), ...(req.profile.api ? { api: { name: req.profile.name, ...req.profile.api } } : {}), ...(req.profile.telemetryOff ? { telemetryOff: true as const } : {}) } : {}), ...(req.signIn ? { signIn: true as const } : {}), ...(req.ownProvider ? { ownProvider: true as const } : {}), ...(req.trust === false ? { trust: false as const } : {}), ...(req.allowBypass ? { allowBypass: true } : {}), ...(req.model ? { model: req.model } : {}), ...(req.effort ? { effort: req.effort } : {}), ...(req.attachedBg ? { attachedBg: req.attachedBg } : {}), ...(req.resume ? { resume: req.resume, ...(req.fork ? { fork: true } : {}) } : {}) });
    } catch (err) {
      this.ended(id, true);
      throw new TerminalError("unavailable", (err as Error).message);
    }
    const s = new Session(id, req.harness, req.cwd, req.model ?? null, req.mode ?? "manual", hookToken, this.o.now(), req.cols ?? 120, req.rows ?? 36, this.o.scrollback);
    s.hooks = plan.hooks;
    s.acp = plan.acp === true;
    // (Only a pi whose extension is loaded can say it is through: one without is not waited for.)
    if (req.harness === "pi" && plan.hooks) { let done = () => {}; const through = new Promise<void>((r) => { done = r; }); s.starting = { through, done }; }
    s.profile = req.profile ? { id: req.profile.id, name: req.profile.name, ...(req.profile.exit ? { exit: req.profile.exit } : {}), ...(req.profile.color ? { color: req.profile.color } : {}), ...(req.profile.api ? { keyed: true as const } : {}) } : null;
    s.apiBaseUrl = req.profile?.api?.baseUrl?.trim() || null;
    s.browserKey = req.profile?.browserKey ?? null;
    s.device = this.device(s);
    s.effort = req.effort ?? null;
    s.resumedFrom = req.resume ?? null;
    s.forked = Boolean(req.resume && req.fork && req.harness !== "opencode");
    s.attachedBg = Boolean(req.attachedBg);
    s.startingRecover = Boolean(req.startingRecover);
    if (s.attachedBg) {
      s.notices = [{ id: BG_ATTACH_NOTICE, text: BG_ATTACH_TEXT, at: this.o.now() }];
    }
    // Continued in place, the agent writes the session it was given (its hooks say the same once they run).
    if (req.resume && !s.forked) { s.agentSessionId = req.resume; this.opts.onSession?.(s.harness, req.resume, s.profile?.id ?? null); }
    if (s.agentSessionId) s.customName = this.opts.customTitle?.(s.harness, s.agentSessionId) ?? null;
    s.givenName = req.name?.replace(/\s+/g, " ").trim().slice(0, MAX_NAME) || null;
    // Codex's notifications (OSC 9) are only those for what waits for you (launch.ts CODEX_ATTENTION).
    if (req.harness === "codex" && !s.acp) {
      s.term.parser.registerOscHandler(9, () => { s.attention = true; this.mainWaitingStarted(s); return true; });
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
    const program = plan.program ?? plan.file;
    s.program = program;
    if (req.harness === "claude-code") s.configDir = env.CLAUDE_CONFIG_DIR ? resolve(req.cwd, env.CLAUDE_CONFIG_DIR) : join(env.HOME || homedir(), ".claude");
    s.programPrint = this.opts.currentProgram?.(req.harness) === program ? this.print.fresh(program) : null;
    s.given = { ...(req.profile?.proxy ? { proxy: req.profile.proxy } : {}), ...(s.apiBaseUrl ? { apiBaseUrl: s.apiBaseUrl } : {}), ...(plan.browser ? { browser: plan.browser } : {}) };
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
    s.onModeChange = () => this.scheduleModePersist(s);
    if (proc.onDataRange) proc.onDataRange((data, start, end) => this.receive(s, data, start, end));
    else proc.onData((data) => this.receive(s, data));
    proc.onExit(({ exitCode }) => this.exited(s, exitCode));
    proc.onLost?.((replaced) => this.lost(s, replaced));
    s.companion?.attach({
      status: (status) => {
        if (status === "waiting") { s.mainPromptWait = true; this.mainWaitingStarted(s); return; }
        if (status === "idle" && s.mainStatus === "working" && s.heardTurnSeq !== s.turnSeq) s.owed = { turn: s.turnSeq, until: this.o.now() + HEARD_LATE_MS };
        if (status === "idle") this.turnEnded(s, true, null);
        this.setMainStatus(s, status);
      },
      ask: async (tool, input, signal) => (await this.ask(s, tool, input, signal))?.decision ?? null,
      session: (id) => { if (id && id !== s.agentSessionId) this.reported(s, id); },
      subagents: (list) => this.subagentsAre(s, list),
      writing: (w) => this.writes(s, w),
      current: () => s.agentSessionId,
      model: (model, effort) => { s.effort = effort; this.onModel(s, model); this.persist(s); },
      began: (session) => {
        if (s.agentSessionId && session !== s.agentSessionId) return;
        // The stream is behind the looks: this is the turn they saw end, not the next (review #4515).
        const owed = s.owed;
        s.owed = null;
        if (owed && this.o.now() < owed.until) { s.run = owed.turn; return; }
        if (s.mainStatus !== "working") { s.run = "unseen"; return; }
        // The one before ended by its server's word, and no look has seen it rest since: this is the next.
        if (s.overTurnSeq === s.turnSeq) s.turnSeq += 1;
        s.run = s.heardTurnSeq = s.turnSeq;
      },
      ended: (session) => { if ((!s.agentSessionId || session === s.agentSessionId) && this.runEnds(s)) this.over(s); },
      failed: (said, session) => {
        if (session && session === s.agentSessionId) {
          if (s.run === null && s.mainStatus === "idle") s.run = "unseen";   // its beginning was not heard
          if (s.run !== null && !this.runEnds(s)) return;   // a later turn runs already
        }
        this.settleAll(s); this.noSubagents(s); this.turnEnded(s, false, said, true, false, session); this.setMainStatus(s, "idle"); this.handleFailure(s, said, false);
      },
    });
  }

  /** Debounces meta.json writes when terminal modes (`?25l`/`?1006h`/kitty) flip, avoiding disk churn during TUI redraws. */
  private scheduleModePersist(s: Session): void {
    if (!this.opts.hold || !s.hold || s.modePersistTimer || s.status === "exited") return;
    s.modePersistTimer = setTimeout(() => {
      s.modePersistTimer = null;
      if (this.sessions.get(s.id) === s && s.status !== "exited") this.persist(s);
    }, 2000).unref();
  }

  /** A held terminal's `meta.json`, written again (0600: its hook token is in it). Nothing for one that is not held. */
  private persist(s: Session): void {
    const hold = this.opts.hold;
    if (!hold || !s.hold) return;
    if (s.modePersistTimer) { clearTimeout(s.modePersistTimer); s.modePersistTimer = null; }
    const kept: KeptTerminal = {
      v: 1, id: s.id, harness: s.harness, cwd: s.cwd, model: s.model, mode: s.mode, hookToken: s.hookToken, createdAt: s.createdAt,
      cols: s.cols, rows: s.rows, hooks: s.hooks, ...(s.acp ? { acp: true } : {}), program: s.program, programPrint: s.programPrint, effort: s.effort, modelNow: s.modelNow, modelBefore: s.modelBefore, configDir: s.configDir, customName: s.customName, givenName: s.givenName,
      resumedFrom: s.resumedFrom, forked: s.forked, ...(s.attachedBg ? { attachedBg: true } : {}), agentSessionId: s.agentSessionId, ownSessionId: s.ownSessionId, sessionByHook: s.sessionByHook,
      profile: s.profile, browserKey: s.browserKey, given: s.given, hold: s.hold, companion: s.companion?.keep?.() ?? null,
      cursorHidden: s.cursorHidden,
      ...(s.sgrMouse ? { sgrMouse: true } : {}),
      ...(s.kitty.length ? { kitty: s.kitty.slice(-32) } : {}),
      ...(s.modesAt > 0 ? { modesAt: s.modesAt } : {}),
      ...(s.agyErrorAt > 0 ? { agyErrorAt: s.agyErrorAt } : {}),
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

  /** The taking up under way, if one is: what ends the held terminals waits for it (review #4074). */
  private restoring: Promise<void> | null = null;

  restore(): Promise<number> {
    const going = this.takeUpAll();
    const done: Promise<void> = going.then(() => undefined, () => undefined).then(() => { if (this.restoring === done) this.restoring = null; });
    this.restoring = done;
    return going;
  }

  private async takeUpAll(): Promise<number> {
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
    s.hooks = kept.hooks; s.acp = kept.acp === true; s.program = kept.program; s.programPrint = kept.programPrint ?? null; s.effort = kept.effort; s.modelNow = kept.modelNow ?? null; s.modelBefore = kept.modelBefore ?? null; s.configDir = kept.configDir ?? null; s.customName = kept.customName; s.givenName = kept.givenName;
    s.resumedFrom = kept.resumedFrom; s.forked = kept.forked; s.attachedBg = Boolean(kept.attachedBg); s.ownSessionId = kept.ownSessionId; s.sessionByHook = kept.sessionByHook;
    if (s.attachedBg) s.notices = [{ id: BG_ATTACH_NOTICE, text: BG_ATTACH_TEXT, at: this.o.now() }];
    s.profile = kept.profile; s.apiBaseUrl = kept.given.apiBaseUrl?.trim() || null; s.browserKey = kept.browserKey; s.given = kept.given; s.hold = kept.hold;
    s.device = this.device(s);
    if (kept.harness === "codex") {
      s.term.parser.registerOscHandler(9, () => { s.attention = true; this.mainWaitingStarted(s); return true; });
      s.term.parser.registerOscHandler(CODEX_STATE_OSC, (data) => this.codexState(s, data));
    }
    s.term.onTitleChange((t) => this.titleSet(s, t));
    if (kept.agentSessionId) { s.agentSessionId = kept.agentSessionId; this.opts.onSession?.(s.harness, kept.agentSessionId, s.profile?.id ?? null); }
    if (s.agentSessionId && s.customName) this.opts.onRename?.(s.harness, s.agentSessionId, s.customName);
    // Baseline `agyErrorAt` on restore so historical error steps from before the daemon restart never resurface as a
    // fresh failed turn + Retry banner (#5613), including upgrades from older meta.json files without `agyErrorAt`.
    let seededAgyErrorAt = false;
    if (kept.harness === "agy") {
      const persisted = typeof kept.agyErrorAt === "number" && Number.isFinite(kept.agyErrorAt) && kept.agyErrorAt > 0 ? kept.agyErrorAt : 0;
      const existing = s.agentSessionId && this.opts.agyError ? this.opts.agyError(s.agentSessionId)?.at ?? 0 : 0;
      const baseline = Math.max(persisted, existing, this.o.now());
      s.agyErrorAt = baseline;
      seededAgyErrorAt = baseline !== persisted;
    }
    this.said(s);
    if (kept.companion && hold.companion) s.companion = hold.companion(kept.harness, kept.companion, kept);
    // Restore emulator modes tracked outside xterm's serializer before replaying the holder's ring buffer (#5358, #5362):
    // - When `held.firstOffset === 0`, byte 0..caughtUpAt replays intact so kitty stays empty (pure replay), while
    //   idempotent `cursorHidden`/`sgrMouse` are preloaded for any subscriber attaching before replay finishes.
    // - When `held.firstOffset > 0`, startup bytes rolled out: preload `cursorHidden`/`sgrMouse`/`kitty`, and if
    //   `kept.modesAt` lies inside `(firstOffset, caughtUpAt]`, split replay at `modesAt` and pause mode handlers for
    //   already-accounted bytes `< modesAt` so in-ring kitty pushes/pops are never re-applied on top of `kept.kitty`.
    s.cursorHidden = kept.cursorHidden !== undefined ? Boolean(kept.cursorHidden) : kept.harness === "agy";
    s.sgrMouse = kept.sgrMouse === true;
    if (held.firstOffset > 0) {
      if (Array.isArray(kept.kitty)) {
        s.kitty = kept.kitty.filter((n): n is number => typeof n === "number" && Number.isFinite(n)).slice(-32);
      }
      const modesAt = typeof kept.modesAt === "number" && Number.isFinite(kept.modesAt) && kept.modesAt <= held.caughtUpAt ? kept.modesAt : null;
      if (modesAt !== null) {
        s.modesAt = modesAt;
        if (modesAt > held.firstOffset) {
          s.modesPaused = true;
          s.modesPauseUntil = modesAt;
          held.splitAt = modesAt;
        }
      }
    }
    this.sessions.set(kept.id, s);
    if (seededAgyErrorAt) this.persist(s);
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
    if (s.harness === "claude-code") {
      if (CLAUDE_SPINS.test(raw)) { s.titleSpins = true; s.titleRests = false; }
      // A turn over by its hook: the last of its title says nothing of the next one.
      else if (s.mainStatus !== "working") this.titleForgets(s);
      else s.titleRests = CLAUDE_RESTS.test(raw);
      this.titleRestLooks(s);
    }
    if (!grok || s.mainStatus === "exited" || grok.attention === s.attention) return;
    s.attention = grok.attention;
    if (grok.attention) this.mainWaitingStarted(s);
    // Answered on its own screen: it goes on with the turn, or (refused, cancelled) the turn is over.
    else if (s.status === "waiting" && !this.stillWaiting(s)) { if (grok.working) this.busy(s); else this.setMainStatus(s, "idle"); }
  }

  /** Claude Code interrupted (Esc) runs no hook: its Stop does not come, and the terminal stayed "working" until the next
   *  message (user #4189; seen on 2.1.354, scripts/cli_compat_probe.ts). Its title says it: `◐`/`◑` at work, `✳` from the
   *  key on. So a state of work under a title at rest, for a moment (`titleRestMs`: a hook on its way goes first) and with
   *  nothing asked of the user, is a turn that was stopped: no result to tell of, as Codex's `idle` and Grok's
   *  StopCancelled. A title never seen at work (switched off, or kept still) says nothing. */
  private titleRestLooks(s: Session): void {
    const stopped = () => s.titleRests && s.titleSpins && !s.acp && s.status === "working" && s.mainStatus === "working" && s.compactFrom === null;
    if (!stopped()) { if (s.titleRestTimer) { clearTimeout(s.titleRestTimer); s.titleRestTimer = null; } return; }
    if (s.titleRestTimer) return;
    s.titleRestTimer = setTimeout(() => {
      s.titleRestTimer = null;
      if (this.sessions.get(s.id) !== s || !stopped() || this.choicesNow(s) || workingOnScreen(this.screenTail(s.id, s.rows))) return;
      this.settleMain(s); this.clearMainCalls(s); this.clearIdleSubagents(s);
      this.abortAutoRetry(s);
      this.over(s);
      this.workDone(s); this.setMainStatus(s, "idle");
    }, this.o.titleRestMs);
    s.titleRestTimer.unref();
  }

  /** What its title said belongs to the turn before (review #4237, #4238): a turn is stopped by its own title alone. */
  private titleForgets(s: Session): void {
    s.titleSpins = false; s.titleRests = false;
    if (s.titleRestTimer) { clearTimeout(s.titleRestTimer); s.titleRestTimer = null; }
  }

  /** Bytes typed into the terminal, as they are. */
  write(id: string, data: string): void {
    const s = this.live(id);
    this.learnCut(s);
    if (isUserTyping(data)) this.userActed(s, /[\r\n]/.test(data));
    this.typed(s, data);
  }

  private typed(s: Session, data: string): void {
    s.quietUntil = this.o.now() + ECHO_MS;
    // Without hooks nothing else says the answer came: typing is taken for it.
    if (s.attention && !s.hooks) { s.attention = false; this.busy(s); }
    s.proc!.write(data);
  }

  /** Something is typed into a terminal whose commands are being learned (`learnCommands`): the learning stops there
   *  and keeps nothing, and the `/` it typed is taken out first. Else what is typed lands after it — a `/model` sent
   *  then was entered as `//model`, a message to the agent, and the list cut short was kept (user #2542). (Taken out
   *  once more when it may already be gone: a backspace in its empty input does nothing.) */
  private learnCut(s: Session): void {
    if (!s.learning || s.learnCut) return;
    s.learnCut = true;
    if (s.learnSlash) { s.learnSlash = false; s.proc!.write("\x7f"); }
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
    if (s.harness === "pi" || s.harness === "grok") this.onModel(s, model);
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
    if (s.acp) { this.acpControl(s, { effort }); s.effort = effort; this.persist(s); return; }
    if (!DIRECT.has(s.harness)) throw new TerminalError("invalid", "this agent chooses its level in its own picker");
    if (s.status === "exited") throw new TerminalError("exited", `terminal ${id} has ended`);
    if (s.status === "waiting" || s.pending.size) throw new TerminalError("busy", "the agent waits for an answer");
    if (s.harness === "pi") {
      // pi's command is `/thinking <level>` (seen on 0.87.1: "Thinking level: xhigh"); typed while it works it would
      // be a message to it, so only while it rests. The level it is at now is what a screen reads as its level.
      if (s.status !== "idle") throw new TerminalError("busy", "the agent is at work");
      this.write(id, replyBytes(`/thinking ${effort}`, this.bracketedPaste(id), true));
      s.effort = effort;
      this.persist(s);
      return;
    }
    if (s.harness === "grok" || s.harness === "agy") {
      // Grok's `/effort <level>` sets it for the model it is on. While it works, what is typed waits in its queue as
      // the next message would: only while it rests. It says nothing of its level to the service either.
      // Antigravity's `/effort <level>` moves it to the model's variant of that level (its status line then says so).
      if (s.status !== "idle") throw new TerminalError("busy", "the agent is at work");
      await this.command(id, `/effort ${effort}`);
      s.effort = effort;
      this.persist(s);
      return;
    }
    this.write(id, replyBytes(`/effort ${effort}`, this.bracketedPaste(id), true));
    s.effort = effort;
    this.persist(s);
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
    const session = s.agentSessionId, switchedAt = s.sessionSwitch;
    try { now = await s.companion!.setModel!({ ...want, session }); } catch (err) { throw new TerminalError("invalid", (err as Error).message); }
    // The terminal went to another session meanwhile: this is the one before's (review #4600, #4602).
    if ((session && s.agentSessionId !== session) || s.sessionSwitch !== switchedAt) return;
    s.effort = now.variant;
    this.onModel(s, now.model);
    this.persist(s);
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

  /** The model the conversation is on, as its program says it. */
  private onModel(s: Session, model: string): void {
    if (!model || model.length > 200 || model === s.modelNow) return;
    s.modelNow = model;
    s.emit({ type: "model", model });
    this.persist(s);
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
    return s.status === "exited" || s.acp ? null : choicesOnScreen(this.screenAll(s), s.term.cols, s.harness, s.agyModel);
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
  profileOf(id: string, token: string): { readonly harness: TerminalHarness; readonly profile: string | null; /** Its address when it was started; null: the vendor's own. */ readonly baseUrl: string | null; /** It was started to pay by a key. */ readonly keyed: boolean } {
    const s = this.sessions.get(id);
    if (!s || !same(token, s.hookToken)) throw new TerminalError("forbidden", "unknown terminal or hook token");
    return { harness: s.harness, profile: s.profile?.id ?? null, baseUrl: s.apiBaseUrl, keyed: s.profile?.keyed === true };
  }

  /** The browser session terminal `id`'s agent was given as it started (its token too), or null. */
  browserGiven(id: string): { readonly session: string; readonly token: string; readonly key?: string } | null {
    return this.sessions.get(id)?.given.browser ?? null;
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
    // Claude Code says in every hook call made inside a sub-agent which one it is.
    const agentId = typeof p.agent_id === "string" && p.agent_id ? p.agent_id : null;
    // How it asks now: Claude Code says it with every call — the conversation's own, not a sub-agent's (Explore runs in
    // plan mode; review #2287).
    if (!agentId && typeof p.permission_mode === "string" && /^[A-Za-z]{2,40}$/.test(p.permission_mode)) this.modeIs(s, p.permission_mode);
    // Codex names its model in every call and has no event for a change of it: as it starts, and with each prompt (within
    // a turn it is the turn's, not one chosen since). Not known, its seat was resumed on Codex's default, or on the
    // model it had been started with (user #4576).
    if (s.harness === "codex" && !agentId && typeof p.model === "string" && (call.event === "SessionStart" || call.event === "UserPromptSubmit")) this.onModel(s, p.model.trim());
    // Where it works now (the window's title says it): Claude Code and Codex send it with every call.
    if (typeof p.cwd === "string" && p.cwd.startsWith("/") && p.cwd.length < 4096) s.agentCwd = p.cwd;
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
      // A sub-agent's model is not the conversation's.
      if (!to || to.length > 200 || agentId) return null;
      // Claude Code's own switch (`source: "auto"`) after its safeguard flagged a request: the model before the first
      // of a run of them is kept; any other (`command`, `picker`, `sdk`, `resume`) is the model chosen (user #2273).
      // Its other own switches (plan mode's) change neither.
      // (Without its `from_model`: the one it said it was on, else the one it started with; review #2289.)
      const from = (typeof p.from_model === "string" ? p.from_model.trim() : "") || s.modelNow || s.model || "";
      // (Back by itself to the one before is no fallback: review #2295.)
      const fell = p.source === "auto" && !!from && from.length <= 200 && from !== to && to !== s.modelBefore && fellBack(from, to);
      if (p.source !== "auto") s.modelBefore = null;
      else if (s.modelBefore === null && fell) s.modelBefore = from;
      if (to === s.modelBefore) s.modelBefore = null;
      this.onModel(s, to);
      this.persist(s);   // the model before a fallback, too
      if (fell) this.opts.fellBack?.(s.id);
      return null;
    }
    // It was compacting its context (docs/simple-view-v0.md §5.7): anything the main agent says means that is over —
    // the SessionStart that follows a compaction, or it going on with its turn. (Sub-agents stop meanwhile: not that.)
    if (s.compactFrom && !agentId) { this.compacts(s, false); s.compactEndedAt = this.o.now(); }
    // The agent goes on: what waited for you on its screen was answered. (Not Grok's: its title says for how long
    // its screen waits, `titled` — a sub-agent of its goes on working beside a question that still stands.)
    // (Nor Antigravity's: each reading of its status line says whether it still waits.)
    if (!agentId && call.event !== "SessionStart" && s.attention && s.harness !== "grok" && s.harness !== "agy") {
      s.attention = false;
      if (s.status === "waiting" && !this.stillWaiting(s) && call.event !== "Stop" && call.event !== "StopFailure" && call.event !== "StopCancelled") this.setMainStatus(s, "working");
      else this.syncStatus(s);
    }
    switch (call.event) {
      // A request answered in the terminal itself leaves its hook waiting here (Claude Code does not end it): what the
      // agent does next tells us — the tool ran (PostToolUse), the turn ended (Stop), or the user typed on (UserPromptSubmit).
      case "SessionStart":
        // The one after a compaction is the same session going on: in the middle of a turn it is still at work, and
        // its sub-agents with it. A sub-agent's own start is not the terminal's.
        if (agentId || p.source === "compact") return null;
        s.recoverReady = true;
        this.settleMain(s); this.clearMainCalls(s); this.clearIdleSubagents(s); this.setMainStatus(s, "idle"); return null;
      case "UserPromptSubmit": {
        if (agentId) return null;
        // Main turn start settles only main's own pending requests and calls; any waiting background sub-agent keeps
        // its card/prompt until answered or stopped (review #2882).
        // Entered right after an Esc: the title at rest is the stopped turn's. (One at work already is this turn's.)
        if (s.titleRests) this.titleForgets(s);
        this.settleMain(s); this.clearMainCalls(s); this.progressed(s, null); this.setMainStatus(s, "working");
        const prompt = typeof p.prompt === "string" ? p.prompt : "";
        // Claim our own one-shot auto-retry submission so `opts.prompted` keeps the room turn attribution and
        // `lastGiven` intact, without globally ignoring a hand-typed `继续` from the user (review #2802, user #2070).
        const claimed = !!s.retryTicket?.claimPrompt && (prompt.trim() === "" || prompt.trim() === AUTO_RETRY_TEXT);
        if (s.retryTicket) s.retryTicket.claimPrompt = false;
        const extra = claimed ? null : this.opts.prompted?.(s.id, prompt) ?? null;
        return extra ? { hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext: extra } } : null;
      }
      case "Stop": {
        if (agentId) { this.clearSubagent(s, agentId); return null; }
        // Main turn end clears only main's own pending requests/calls and non-waiting sub-agents; any sub-agent still
        // waiting on a permission card or prompt stays intact and keeps `takes = false` on `opts.mail` so receipts
        // still settle without taking new room mail (review #2883).
        this.settleMain(s); this.clearMainCalls(s); this.clearIdleSubagents(s); this.turnEnded(s, true, p.last_assistant_message); this.setMainStatus(s, "idle"); this.daybreakLooks(s);
        this.opts.turnSaid?.(s.id, p.last_assistant_message);
        // A room's messages that waited for this turn to end (docs/chatroom-v0.md §5, §12): it goes on with them
        // instead of stopping. Claude Code takes them as added context (no "stop hook" notice on its screen); Codex as
        // the reason it may not stop yet.
        const takes = !this.stillWaiting(s);
        const mail = this.opts.mail?.(s.id, takes, true) ?? null;
        if (!takes || !mail) return null;
        this.setMainStatus(s, "working");
        // Grok's Stop takes the same answer as Codex's (its docs: `{"decision":"block","reason"}`).
        return s.harness === "codex" || s.harness === "grok" ? { decision: "block", reason: mail } : { hookSpecificOutput: { hookEventName: "Stop", additionalContext: mail } };
      }
      case "SubagentStart": if (agentId) this.subagentStarted(s, agentId, String(p.agent_type ?? "")); return null;
      case "SubagentStop": if (agentId) this.clearSubagent(s, agentId); return null;
      // Claude Code: the turn ended on an API error (a rate limit, overload, authentication…), which Stop does not say.
      case "StopFailure": {
        // A sub-agent failure must not end or overwrite the main session's turn or retry ticket (review #2832).
        if (agentId) { this.clearSubagent(s, agentId); return null; }
        // What it showed of it (`last_assistant_message`: `API Error: 400 …`, Claude Code 2.1.332) says more than the
        // error's kind, which is `unknown` for a 400: as the record's note says it (record.ts).
        const shown = typeof p.last_assistant_message === "string" ? p.last_assistant_message.trim().replace(/^API Error:\s*/i, "") : "";
        const extra = [p.error, p.error_details].filter((x) => typeof x === "string" && x.trim()).join(": ");
        const error = shown ? errorNote(shown) : extra;
        const line = error || "这一轮出错结束";
        // Classify on the raw text before `errorNote` strips JSON fields or truncates.
        const classify = [shown, extra].filter(Boolean).join(" ");
        // Unified rule for duplicate StopFailure at rest (lead #2839, #2878, review #2837, #2838, #2848, #2877):
        // Check `s.mainStatus === "idle"` (main's own state, independent of display `waiting` from a sub-agent).
        const wasMainIdle = s.mainStatus === "idle";
        if (wasMainIdle) {
          if (s.turnSeq === s.retrySettledTurnSeq) return null;
          if (s.retryTicket !== null && s.retryTicket.turnSeq === s.turnSeq && s.retryTicket.phase !== "running" && !isExplicitNonTransientTurnError(classify)) {
            return null;
          }
        }
        if (!wasMainIdle) { this.settleMain(s); this.clearMainCalls(s); this.clearIdleSubagents(s); }
        this.turnEnded(s, false, line, true);
        if (!wasMainIdle) this.setMainStatus(s, "idle");
        this.handleFailure(s, classify, true);
        return null;
      }
      case "PreToolUse": {
        const input = (p.tool_input && typeof p.tool_input === "object" ? p.tool_input : {}) as Record<string, unknown>;
        if (typeof p.tool_use_id === "string" && p.tool_use_id) {
          if (s.calls.size >= MAX_OPEN_CALLS) s.calls.clear();
          s.calls.set(p.tool_use_id, { tool: String(p.tool_name ?? ""), input: JSON.stringify(p.tool_input ?? null), agentId });
        }
        if (agentId) {
          // A sub-agent's tool call belongs to that sub-agent alone: never overwrite main activity or `mainStatus`
          // (review #2842, lead #2843, review #2844).
          this.subagentUsing(s, agentId, String(p.agent_type ?? ""), String(p.tool_name ?? ""), input);
        } else {
          this.using(s, String(p.tool_name ?? ""), input);
          this.subagentUsing(s, null, "", String(p.tool_name ?? ""), input);
          this.setMainStatus(s, "working");
        }
        const refused = this.opts.floor?.(String(p.tool_name ?? ""), input, s.cwd) ?? null;
        return refused ? { hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: refused } } : null;
      }
      case "PostToolUse": {
        this.workDone(s);
        const tool = String(p.tool_name ?? "");
        const input = JSON.stringify(p.tool_input ?? null);
        const call = typeof p.tool_use_id === "string" ? p.tool_use_id : "";
        if (call) s.calls.delete(call);
        const same = [...s.pending.values()].filter((x) => (x.agentId ?? null) === agentId && x.ask.tool === tool);
        // The call that ended says which it was: only the request for that call was answered. Several calls of one
        // tool run at once (two commands, a sub-agent's beside the main agent's), and one of them ending is not the
        // answer to another's request — its card stayed on the agent's own screen and left ours (2026-10-08). A
        // request tied to no call is known by what it was for; without ids at all, as before: by that, else by being
        // the only one of its tool.
        const exact = call
          ? same.find((x) => x.call === call) ?? same.find((x) => !x.call && JSON.stringify(x.ask.input) === input)
          : same.find((x) => JSON.stringify(x.ask.input) === input) ?? (same.length === 1 ? same[0] : undefined);
        if (exact) this.settle(s, exact.ask.id, null, true);
        if (agentId) {
          if (s.subagentWaits.delete(agentId)) this.syncStatus(s);
        } else if (s.mainPromptWait) {
          s.mainPromptWait = false;
          this.syncStatus(s);
        }
        // Between two tool calls of Claude Code's own turn (not a sub-agent's), what must not wait for the turn's end
        // is put in front of it (docs/chatroom-v0.md §5): the user's words in a room. Intentionally stays enabled even
        // while a background sub-agent has a pending permission card — this returns hook `additionalContext` without
        // typing into the terminal or displacing the sub-agent's prompt (review #2884, lead #2885).
        if (s.harness === "claude-code" && !agentId) {
          const now = this.opts.mailNow?.(s.id) ?? null;
          if (now) return { hookSpecificOutput: { hookEventName: "PostToolUse", additionalContext: now } };
        }
        // Grok asks on its own screen only: the tool it asked about has run, so that was answered (where its title
        // does not say so, grokHooks.ts) and the turn goes on.
        if (s.harness === "grok" && !agentId && !this.stillWaiting(s) && s.status === "waiting") this.setMainStatus(s, "working");
        return null;
      }
      // Grok: a tool call was refused — by its rules, or by you on its screen. Nothing of it waits any more; whether
      // the turn goes on (it tries another way) or ends, its next word says.
      case "PermissionDenied": {
        if (typeof p.tool_use_id === "string") s.calls.delete(p.tool_use_id);
        if (agentId) {
          if (s.subagentWaits.delete(agentId)) this.syncStatus(s);
        } else {
          s.mainPromptWait = false;
          this.syncStatus(s);
        }
        return null;
      }
      // Grok: the turn ended without an answer — you stopped it, refused what it asked, or it gave up (`reason`).
      // It rests; that is no result to tell of.
      case "StopCancelled": {
        if (agentId) { this.clearSubagent(s, agentId); return null; }
        this.settleMain(s); this.clearMainCalls(s); this.clearIdleSubagents(s);
        this.abortAutoRetry(s);
        this.over(s);
        this.workDone(s); this.setMainStatus(s, "idle");
        return null;
      }
      // Grok says when it compacts its context and when that is over (Claude Code's is read off its screen).
      case "PreCompact": if (!agentId) this.compacts(s, true); return null;
      case "PostCompact": return null;   // over: said above, as anything the main agent says after one
      case "Notification": {
        const kind = String(p.notification_type ?? "");
        if (kind === "permission_prompt") {
          if (agentId) {
            s.subagentWaits.add(agentId);
            this.syncStatus(s);
          } else {
            s.mainPromptWait = true;
            this.mainWaitingStarted(s);
            if (s.mainStatus === "idle") { s.turnSeq += 1; s.mainStatus = "working"; }
          }
        } else if (!agentId && kind === "idle_prompt") {
          // Only updates main's own state: preserves any sub-agent wait and never claims main's retry ticket (#2876, #2879).
          if (s.mainStatus === "working") this.over(s);
          this.setMainStatus(s, "idle");
        } else {
          this.syncStatus(s);
        }
        return null;
      }
      // pi's extension (piExtension.ts): every tool call is checked here first; a refusal blocks it.
      case "PiToolCall": {
        const call = piTool(String(p.tool ?? ""), p.input);
        this.using(s, call.tool, call.input);
        this.setMainStatus(s, "working");
        const refused = this.opts.floor?.(call.tool, call.input, s.cwd) ?? null;
        return refused ? { block: true, reason: refused } : null;
      }
      // pi says which session it writes (read above from `session_id`, as from any call): nothing else changes.
      case "PiSession":
        if (s.acp && said.event === "AcpSession" && typeof p.session_id === "string" && p.session_id) s.recoverReady = true;
        return null;
      case "PiAgentStart": {
        this.setMainStatus(s, "working");
        if (s.acp) {
          const prompt = typeof p.prompt === "string" ? p.prompt : "";
          const claimed = !!s.retryTicket?.claimPrompt && (prompt.trim() === "" || prompt.trim() === AUTO_RETRY_TEXT);
          if (s.retryTicket) s.retryTicket.claimPrompt = false;
          if (!claimed && prompt.trim()) this.opts.prompted?.(s.id, prompt);
        }
        return null;
      }
      // A run that ended on the API's error says what pi wrote of it (piExtension.ts `runError`): a failed turn.
      case "PiAgentEnd": {
        const raw = typeof p.error === "string" ? p.error.trim() : "";
        const error = raw ? errorNote(raw) : null;
        const wasBusy = s.mainStatus === "working" || this.hasMainWait(s);
        this.turnEnded(s, !error, error);
        if (s.acp && !error && typeof p.text === "string" && p.text.trim()) this.opts.turnSaid?.(s.id, p.text);
        this.setMainStatus(s, "idle");
        // For ACP terminals, require explicit `inputClear: true` from `acpDriver` so a typed draft or queued user
        // message is never concatenated or bypassed by auto-retry (review #2805).
        if (error && wasBusy && p.start !== true && p.cancelled !== true && (!s.acp || p.inputClear === true)) {
          this.handleFailure(s, raw, false);
        } else if (error) {
          this.settleRetryTicket(s, "failed", false);
        } else if (!error && wasBusy && p.cancelled === true) {
          this.abortAutoRetry(s);
        }
        if (s.retryTicket?.phase !== "pending" && s.mainStatus === "idle" && !this.stillWaiting(s)) this.opts.mail?.(s.id, false);
        return null;
      }
      // ACP driver declined our `autoRetry` control because a draft or queued user message appeared in the meantime (#2805).
      case "AcpAutoRetrySkipped": {
        this.setAutoRetryNotice(s, null);
        this.settleRetryTicket(s, "send-failed", false);
        return null;
      }
      // ACP driver's answer to a Retry of the user's (`askAcpRetry`).
      case "AcpRetry": {
        if (s.acpRetry && p.ask === s.acpRetry.ask) s.acpRetry.answer(p.ok === true ? null : p.why === "draft" ? SAY_BLOCK_REASONS.draft : SAY_BLOCK_REASONS.working);
        return null;
      }
      // What it is writing: its extension's pieces of the part being written, the text so far; `done` once its
      // message ends (docs/simple-view-v0.md §5.14).
      case "PiWriting":
        this.writes(s, p.done === true || typeof p.text !== "string" ? null : { text: p.text.slice(0, MAX_WRITING), ...(p.thinking === true ? { thinking: true } : {}) });
        return null;
      // pi blocks on a question of its own (a confirm or a choice in its screen): the terminal waits for you.
      case "PiWaiting": s.mainPromptWait = true; this.mainWaitingStarted(s); return null;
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
        if (now.state === "idle" || now.state === "waiting" || now.state === "working") s.recoverReady = true;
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
          this.onModel(s, model);
        }
        if (now.state === "waiting") { s.attention = true; this.mainWaitingStarted(s); }
        else if (now.state === "working") { s.attention = false; this.setMainStatus(s, "working"); }
        else if (now.state === "idle" || now.state === "error") {
          s.attention = false;
          const wasBusy = s.mainStatus === "working" || this.hasMainWait(s);
          const isErr = now.state === "error";
          const hasAgyErr = Boolean(s.agentSessionId && this.opts.agyError);
          // On `idle` when `agyError` will look again for a late error step, wait until that look confirms no error
          // before resetting `autoRetryState` (otherwise a 2nd failure whose error step lands late would retry again).
          const deferReset = wasBusy && !isErr && hasAgyErr;
          if (wasBusy) {
            // Freeze the user input sequence at this turn's FIRST finish; duplicate status lines must not reset it (#2803).
            s.agyTurnEndInputSeq = s.userInputSeq;
            s.agyTurnActive = true;
            this.turnEnded(s, !isErr, isErr ? "这一轮出错结束" : null, false, deferReset);
            this.setMainStatus(s, "idle");
          } else this.setMainStatus(s, "idle");
          // Hold `lastTurn.retrying` and `mail` across the second-look window when auto-retry might act on a late
          // error step, then reveal the normal completion or original failure once confirmed (#2803).
          const wantHold = wasBusy && hasAgyErr && this.o.autoRetry && (s.retryBudget === "ready" || s.retryTicket !== null);
          const handled = this.agyFailed(s, true, isErr && wasBusy, deferReset, wantHold);
          if (isErr && wasBusy && !handled) this.settleRetryTicket(s, "failed", true);
          if (deferReset && !s.agyHolding && s.retryTicket === null) this.over(s);   // no retry can come
          // It leaves no program waiting: what a room has for it is typed in now that it rests (`say`), unless waiting
          // to auto-retry or holding for a late agy error step.
          if (wasBusy && !this.retryBusy(s) && !s.agyHolding && s.mainStatus === "idle" && !this.stillWaiting(s)) this.opts.mail?.(s.id, false);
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
        if (p.type === "agent-turn-complete") { this.turnEnded(s, true, p["last-assistant-message"]); this.opts.turnSaid?.(s.id, p["last-assistant-message"]); this.setMainStatus(s, "idle"); if (!s.hooks && !this.stillWaiting(s)) this.opts.mail?.(s.id, false); }
        return null;
      }
      // The ACP driver (acpDriver.ts). A tool the agent begins: what the terminal is doing. One it asks leave for
      // (`session/request_permission`): refused at once where it touches a protected path, else a card, and the
      // driver picks the agent's own option by the answer; nobody answering is a refusal — the driver has no screen
      // of the agent's to ask on.
      case "AcpTool": this.using(s, String(p.tool_name ?? ""), p.tool_input ?? null); this.setMainStatus(s, "working"); return null;
      case "AcpToolEnd": return null;
      case "AcpEffort": if (typeof p.effort === "string" && p.effort) { s.effort = p.effort.slice(0, 40); this.persist(s); } return null;
      case "AcpPermission": {
        const tool = String(p.tool_name ?? "tool");
        const input = p.tool_input ?? null;
        const refused = this.opts.floor?.(tool, (input ?? {}) as Record<string, unknown>, s.cwd) ?? null;
        if (refused) return { decision: "deny", reason: refused };
        const reply = await this.ask(s, tool, input, signal);
        if (reply && this.sessions.get(s.id) === s) this.syncStatus(s);
        return { decision: reply?.decision === "allow" ? "allow" : "deny" };
      }
      case "PermissionRequest": {
        const tool = String(p.tool_name ?? "tool");
        const input = p.tool_input ?? null;
        if (s.harness === "claude-code" && !s.acp && this.opts.allowAsked?.(s.id, p, s.cwd, s.configDir)) return { hookSpecificOutput: { hookEventName: "PermissionRequest", decision: { behavior: "allow" } } };
        // The call it is for: the latest begun with this tool and this input that no request is tied to yet.
        const tied = new Set([...s.pending.values()].map((x) => x.call));
        const wanted = JSON.stringify(input);
        const call = [...s.calls].reverse().find(([id, c]) => c.agentId === agentId && c.tool === tool && c.input === wanted && !tied.has(id))?.[0];
        const reply = await this.ask(s, tool, input, signal, call, agentId ?? undefined);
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
      if (s.agentSessionId) {
        s.sessionSwitch += 1;
        // Codex's hooks name the new one's model, never its level: the one before's is not it (review #4600).
        if (s.harness === "codex") s.effort = null;
        this.stopRelay(s, true);
        this.stopAutoRetry(s, true);
        if (s.notices.length) { s.notices = []; s.emit({ type: "notices", notices: [] }); }
      }
    }
    s.agentSessionId = sessionId;
    if (!s.ownSessionId && (!s.resumedFrom || s.forked) && sessionId !== s.resumedFrom) s.ownSessionId = sessionId;
    this.persist(s);
  }

  /** Why `say` would refuse to deliver to terminal `id` right now; null when `say` can deliver. Never contains any text
   *  typed into the terminal's input box (lead #2895). */
  sayBlocked(id: string): string | null {
    const s = this.sessions.get(id);
    return s ? this.sayBlockReason(s) : SAY_BLOCK_REASONS.exited;
  }

  /** Why nothing may be given to it now, whichever way it goes in: its state alone, its screen not read but for
   *  Antigravity's rating prompt. `say` and `sayBlocked` both ask here, so what is said never drifts from what is done. */
  private stateBlockReason(s: Session): string | null {
    if (s.mainStatus === "exited" || s.status === "exited") return SAY_BLOCK_REASONS.exited;
    if (!s.proc) return SAY_BLOCK_REASONS.notReady;
    if (s.harness === "agy" && !s.acp && (s.agyRatingWait || agyRatingOnScreen(this.screenAll(s), s.agyModel))) return SAY_BLOCK_REASONS.agyRating;
    if (this.stillWaiting(s)) return SAY_BLOCK_REASONS.waiting;
    if (s.mainStatus !== "idle") return SAY_BLOCK_REASONS.working;
    if (this.retryBusy(s)) return SAY_BLOCK_REASONS.autoRetry;
    if (s.agyHolding || s.codexLook !== null) return SAY_BLOCK_REASONS.confirming;
    return null;
  }

  /** Why words may not be typed into its screen as it stands: a list, a first-run screen, no input, or what is in the
   *  input. `say` and `poke` both ask here. `learned`: what is in the input may be what learning its commands left
   *  there, which holds back whatever the setting says. */
  private screenBlockReason(s: Session, learned = false): string | null {
    const setup = !!setupOnScreen(this.screenAll(s), s.harness);
    if (this.choicesNow(s)) return s.learning ? SAY_BLOCK_REASONS.learning : setup ? SAY_BLOCK_REASONS.setup : SAY_BLOCK_REASONS.choices;
    // A first-run screen, its input empty or not (`Paste code here if prompted` over an empty `❯`): what is typed
    // there is chosen or pasted, not said (review #3916).
    if (setup) return SAY_BLOCK_REASONS.setup;
    const input = this.inputStatus(s);
    if (input === "empty") return null;
    if (s.learning && !learned) return SAY_BLOCK_REASONS.learning;
    // What is typed in its input holds a message back again (user #3972, after #3903 took it out): the message would be
    // entered with the user's unsent words. No input on its screen too — Codex's `!` shell would run it as a command.
    if (input === "missing") return SAY_BLOCK_REASONS.noInput;
    return learned ? SAY_BLOCK_REASONS.draft : this.draftHolds(s);
  }

  private sayBlockReason(s: Session, afterCompanion = false): string | null {
    const state = this.stateBlockReason(s);
    if (state) return state;
    if (!afterCompanion && s.companion?.say) {
      const ready = s.companion.sayState ? s.companion.sayState() : "ready";
      if (ready === "ready") return null;
      if (ready === "sending") return SAY_BLOCK_REASONS.sending;
      if (ready === "failed") return this.sayBlockReason(s, true) !== null ? SAY_BLOCK_REASONS.companionFailed : null;
    }
    if (s.acp) return null;
    if (!SAY_HARNESSES.has(s.harness)) return SAY_BLOCK_REASONS.unsupported;
    return this.screenBlockReason(s);
  }

  /** A text put in front of a resting agent from outside its own screens (a Chat Room message, docs/chatroom-v0.md
   *  §12), for the agents that leave no program waiting: through its companion's server where that takes one
   *  (OpenCode), else typed into its terminal and entered (Codex, Antigravity; OpenCode before it has a session). Only at rest,
   *  with nothing asked of the user, no list on its screen and its input on the screen: it never answers a question in
   *  the user's place, and nothing typed in its input (user #3972): never mixed with what the user is typing. False: not given now. */
  async say(id: string, text: string): Promise<boolean> {
    const s = this.sessions.get(id);
    if (!s || this.stateBlockReason(s)) return false;
    // Given: a list its screen puts up next is its own, not one a command of the person's opened (`byPerson`).
    if (s.companion?.say && await s.companion.say(text).catch(() => false)) { this.ownEnds(s); return true; }
    // Claude Code is woken by the program its turn's end left waiting (hookClient `wait`); typed in only when that
    // program is gone — ended by Claude Code, or lost while the service restarted (user #847: a member at rest across
    // an update was never woken, its messages said `idle: it gets the message now` and stayed `sent`).
    if (this.sessions.get(id) !== s || this.sayBlockReason(s, true) !== null) return false;
    this.ownEnds(s);
    this.write(id, replyBytes(text, s.acp ? true : this.bracketedPaste(id), true));
    return true;
  }

  /** The user's Retry of a failed turn (review #4301): `RETRY_TEXT` given to the agent only if what the user saw still
   *  stands — the session it failed in, no turn begun since the one that ended at `failedAt` — and nothing is in the way:
   *  looked at here, right before it is written, since a screen's copy is always a little old. Unlike a room's message,
   *  text in the input holds it back whatever the setting says: Enter would send the user's unsent words. Null: given;
   *  `unknown`: it went out and nothing came back, so it may have been (review #4328); else nothing was sent, and why. */
  async retryFailed(id: string, seen: { readonly session: string | null; readonly failedAt: number }): Promise<{ readonly code: "changed" | "blocked" | "unknown"; readonly why: string } | null> {
    const s = this.sessions.get(id);
    if (!s) return { code: "blocked", why: SAY_BLOCK_REASONS.exited };
    const state = this.stateBlockReason(s);
    if (state) return { code: "blocked", why: state };
    const turn = s.lastTurn;
    const same = turn && !turn.ok && turn.at === seen.failedAt && turn.turn === s.turnSeq && turn.session === seen.session && (s.agentSessionId ?? null) === seen.session;
    if (!same) return { code: "changed", why: "这次失败已经过去了" };
    if (s.retrySending || (s.retried?.end === turn.at && this.o.now() - s.retried.at < RETRY_AGAIN_MS)) return { code: "changed", why: "已经重试过了" };
    const take = (): void => { s.retried = { end: seen.failedAt, at: this.o.now() }; this.byPerson(id, { plain: true }); };
    // By its own server, to the session the user saw and no other. Not typed in when that fails: a server that took it
    // and was slow to say so would have it twice.
    if (s.companion?.sayTo) {
      if (this.choicesNow(s)) return { code: "blocked", why: SAY_BLOCK_REASONS.choices };
      if (!seen.session) return { code: "blocked", why: SAY_BLOCK_REASONS.notReady };
      take();
      s.retrySending = true;
      const got = await s.companion.sayTo(RETRY_TEXT, seen.session).catch(() => "unknown" as const).finally(() => { s.retrySending = false; });
      if (got === "refused") s.retried = null;
      return got === "given" ? null : got === "unknown" ? { code: "unknown", why: RETRY_UNKNOWN } : { code: "blocked", why: SAY_BLOCK_REASONS.companionFailed };
    }
    // The driver holds what is typed itself, on no screen read here (review #4315): it is asked, and looks right before
    // it starts the turn. Never typed in: Enter there sends the draft with it.
    if (s.acp) {
      take();
      s.retrySending = true;
      const why = await this.askAcpRetry(s).finally(() => { s.retrySending = false; });
      // Only its answer to this very asking says it was taken: a turn begun meanwhile may be the user's own (review #4338).
      if (why === RETRY_UNKNOWN) return { code: "unknown", why };
      return why ? { code: "blocked", why } : null;
    }
    const why = !SAY_HARNESSES.has(s.harness) ? SAY_BLOCK_REASONS.unsupported
      : this.screenBlockReason(s) ?? (this.inputStatus(s) === "empty" ? null : SAY_BLOCK_REASONS.draft);
    if (why) return { code: "blocked", why };
    take();
    this.write(id, replyBytes(RETRY_TEXT, this.bracketedPaste(id), true));
    return null;
  }

  /** The ACP driver asked to try the failed turn again; null once it says it has, else why not. A refusal of its own
   *  is not a try: the next press may ask again at once. */
  private async askAcpRetry(s: Session): Promise<string | null> {
    const ask = randomUUID().slice(0, 8);
    let timer: ReturnType<typeof setTimeout> | undefined;
    const why = await new Promise<string | null>((answer) => {
      s.acpRetry = { ask, answer };
      timer = setTimeout(() => answer(RETRY_UNKNOWN), ACP_RETRY_MS);
      timer.unref?.();
      this.acpControl(s, { retry: RETRY_TEXT, ask });
    });
    clearTimeout(timer);
    if (s.acpRetry?.ask === ask) s.acpRetry = null;
    if (why === SAY_BLOCK_REASONS.draft || why === SAY_BLOCK_REASONS.working) s.retried = null;
    return why;
  }

  /** Claude Code at work by its state, at rest on its own screen — its turn's end was lost (user #878: a member at
   *  rest was never given what the room wrote it, the room saying it would get it when its turn ended): no working line
   *  (`workingOnScreen`), nothing in its input, nothing asked of the user, no list, for `RESTING_MS` running, its state
   *  having said "working" for longer than that. Then its state is put right (idle) and true. The last resort: a turn
   *  stopped with Esc is known by its title (`titleRestLooks`), any other by its Stop hook; this is for a hook lost while
   *  the service started again, and a title switched off. Asked every little while
   *  by the rooms' delivery; each look that does not see it at rest starts the count again. */
  restingOnScreen(id: string): boolean {
    const s = this.sessions.get(id);
    if (!s || s.harness !== "claude-code" || s.acp || s.status !== "working") { if (s) s.quietSince = null; return false; }
    const now = this.o.now();
    const quiet = now - s.statusSince >= RESTING_MS && !this.stillWaiting(s) && !this.choicesNow(s) && this.inputClear(s)
      && !workingOnScreen(this.screenTail(s.id, s.rows));
    if (!quiet) { s.quietSince = null; return false; }
    s.quietSince ??= now;
    if (now - s.quietSince < RESTING_MS) return false;
    s.quietSince = null;
    this.over(s);
    this.setMainStatus(s, "idle");
    return true;
  }

  /** A control of the service's for the ACP driver, written into its terminal as an OSC of AgentSwitch's own
   *  (acpDriver.ts `CONTROL`): another model, another level. The driver says what the agent is on afterwards. */
  private acpControl(s: Session, control: Record<string, string>): void {
    if (s.status === "exited") throw new TerminalError("exited", `terminal ${s.id} has ended`);
    s.proc?.write(`\x1b]7502;${JSON.stringify(control).replace(/[\x00-\x1f\x7f]/g, "")}\x07`);
  }

  /** What stands in its input line (Antigravity marks its own with `>`). */
  private inputStatus(s: Session): InputState {
    if (s.acp) return "empty";   // the driver takes a message whenever: one sent during a turn waits for its end
    const rows = screenRows(s.term, s.rows);
    return s.harness === "agy" ? agyInputState(rows, s.agyModel) : inputState(rows);
  }

  /** Why the text in its input holds back what a room types in; null: it does not (the setting is off, user #4150) and
   *  the message goes after it. A command there (`/clear`) holds it back all the same: entered with the message it would
   *  be run. */
  private draftHolds(s: Session): string | null {
    if (this.opts.holdForDraft?.() ?? true) return SAY_BLOCK_REASONS.draft;
    const rows = screenRows(s.term, s.rows);
    return (s.harness === "agy" ? agyFirstTyped(rows) : readInput(rows).first) === "/" ? SAY_BLOCK_REASONS.draftCommand : null;
  }

  private inputClear(s: Session): boolean {
    return this.inputStatus(s) === "empty";
  }

  /** 戳一下 (user #236): a text put in front of the agent now, not when it next rests — what it is doing is interrupted
   *  (Esc, as the user would), then the text is typed in and entered. Never while it asks the user something (a
   *  permission, a list on its screen: Esc would answer it in the user's place), nor over what is in its input, nor with no input on its screen. False:
   *  not given; `why` says. */
  async poke(id: string, text: string, o: { stepMs?: number; waitMs?: number } = {}): Promise<{ readonly given: boolean; readonly why?: string }> {
    const s = this.sessions.get(id);
    if (!s || s.status === "exited") return { given: false, why: "它的终端已经结束" };
    // Its commands being learned: the `/` in its input, and the list it opened, are the service's, not something the
    // user left there. The learning stops and takes the `/` out; its input is looked at once it is drawn again
    // (review #2640).
    const learned = !!s.learning;
    // Why it may not be typed in, in the words of 戳一下; a list or a question first, whatever else is on the screen.
    const held = (): string | null => {
      if (s.status === "waiting" || this.stillWaiting(s) || this.choicesNow(s)) return "它在等你回答或批准，先处理那个";
      switch (this.screenBlockReason(s, learned)) {
        case null: return null;
        case SAY_BLOCK_REASONS.setup: return "它正在做首次设置";
        case SAY_BLOCK_REASONS.noInput: return "屏幕上没看到它的输入框";
        case SAY_BLOCK_REASONS.draftCommand: return "它的输入框里有没发出的命令";
        default: return "它的输入框里有没发出的字";
      }
    };
    if (s.learning && !s.learnCut) {
      this.learnCut(s);
      const until = this.o.now() + 1000;
      do await new Promise((r) => setTimeout(r, o.stepMs ?? 100));
      while (this.sessions.get(id) === s && (s.status as string) !== "exited" && !this.inputClear(s) && this.o.now() < until);
    }
    // Not over what the user has typed in its input (user #3972, after #3903 took it out), not where there is no input
    // to type in, nor on a first-run screen — looked at before the Esc too, which such a screen would take (review #3916).
    const before = held();
    if (before) return { given: false, why: before };
    if (s.status !== "idle") {
      this.learnCut(s);
      s.proc!.write("\x1b");
      const step = o.stepMs ?? 200, until = this.o.now() + (o.waitMs ?? 5000);
      const now = (): string => s.status;
      while (this.sessions.get(id) === s && now() !== "idle" && now() !== "exited" && this.o.now() < until) await new Promise((r) => setTimeout(r, step));
      // Interrupted, it may still be drawing: a moment for its input to come back.
      await new Promise((r) => setTimeout(r, step));
    }
    if (this.sessions.get(id) !== s || (s.status as string) === "exited") return { given: false, why: "它的终端已经结束" };
    // Looked at again after the Esc: interrupted, it may have gone to its shell (`!`) or a first-run screen, where the
    // words would be run or chosen (review #3907); and what is in its input then was typed by the user meanwhile, or
    // put back by the agent (review #3975). Then only the Esc was sent.
    const after = held();
    if (after) return { given: false, why: after };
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
    if (s.status !== "working") return { ok: false, why: "它此刻没在工作" };
    if (this.stillWaiting(s) || this.choicesNow(s)) return { ok: false, why: "它在等你回答或批准" };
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
    if (s.modePersistTimer) { clearTimeout(s.modePersistTimer); s.modePersistTimer = null; }
    this.clearAgyRatingTimer(s);
    s.modesResumeQueue.length = 0;
    this.stopRelay(s, true);
    this.stopAutoRetry(s, true);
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
        for (const t of [s.idleTimer, s.killTimer, s.heldTimer, s.suggestTimer, s.compactTimer, s.choiceTimer, s.sentTimer, s.progressTimer, s.daybreakTimer, s.modePersistTimer, s.agyRatingTimer]) if (t) clearTimeout(t);
        s.modePersistTimer = null;
        s.agyRatingTimer = null;
        s.modesResumeQueue.length = 0;
        this.stopRelay(s, true);
        this.stopAutoRetry(s, true);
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

  /** `endHeld`, waited for: resolves with how many there were once each program has exited (or after the kill grace
   *  and a moment more). The Mac's Quit with Keep Terminals Running turned off since this daemon started holding. */
  /** How many held terminals run, once any taking up under way is done (review #4098: the list is partial meanwhile). */
  async heldRunning(): Promise<number> {
    await this.restoring;
    return [...this.sessions.values()].filter((s) => s.hold && s.proc && s.status !== "exited").length;
  }

  async endHeldAndWait(): Promise<number> {
    // Those still being taken up are held too: listed once that is done (a failed one is ended there).
    await this.restoring;
    const ids = [...this.sessions].filter(([, s]) => s.hold && s.proc && s.status !== "exited").map(([id]) => id);
    await Promise.all(ids.map((id) => this.stopped(id)));
    return ids.length;
  }

  /** Output from the program, cut only between escape sequences (safeCut); a held tail goes out with the next piece,
   *  or after a moment when none comes. */
  private receive(s: Session, data: string, start?: number, end?: number): void {
    if (s.modesBarrier) {
      s.modesResumeQueue.push({ data, start, end });
      return;
    }
    if (s.modesPauseUntil !== null && start !== undefined && start >= s.modesPauseUntil) {
      s.modesPauseUntil = null;
      s.modesPaused = false;
    }
    const all = s.held + data;
    if (s.heldTimer) { clearTimeout(s.heldTimer); s.heldTimer = null; }
    const cut = all.length > HOLD_LIMIT ? all.length : safeCut(all);
    s.held = all.slice(cut);
    s.heldEnd = end;
    const chunkEnd = end !== undefined ? end - Buffer.byteLength(s.held, "utf8") : undefined;
    if (cut > 0) this.output(s, all.slice(0, cut), chunkEnd);
    if (s.modesPauseUntil !== null && end !== undefined && end >= s.modesPauseUntil) {
      if (s.held) { const rest = s.held; s.held = ""; this.output(s, rest, end); }
      s.modesPauseUntil = null;
      s.modesBarrier = true;
      s.term.write("", () => {
        if (this.sessions.get(s.id) !== s) return;
        s.modesPaused = false;
        s.modesBarrier = false;
        const queued = s.modesResumeQueue.splice(0);
        for (const item of queued) this.receive(s, item.data, item.start, item.end);
      });
      return;
    }
    if (s.held) {
      s.heldTimer = setTimeout(() => { s.heldTimer = null; const rest = s.held; const restEnd = s.heldEnd; s.held = ""; if (rest) this.output(s, rest, restEnd); }, HOLD_MS);
      s.heldTimer.unref();
    }
  }

  private output(s: Session, data: string, endOffset?: number): void {
    s.seq += 1;
    const seq = s.seq;
    s.chunks.push({ seq, data });
    s.bytes += data.length;
    while (s.bytes > this.o.bufferBytes && s.chunks.length > 1) s.bytes -= s.chunks.shift()!.data.length;
    // (The ACP driver's screen is AgentSwitch's own plain text: nothing is read off it.)
    s.term.write(data, () => {
      if (seq > s.parsedSeq) s.parsedSeq = seq;
      if (endOffset !== undefined && endOffset > s.modesAt) s.modesAt = endOffset;
      if (s.acp) return;
      this.suggests(s); this.compactLooks(s); this.progressLooks(s); this.choiceLooks(s);
    });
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
    this.setMainStatus(s, "working");
    if (s.hooks) return;
    if (s.idleTimer) clearTimeout(s.idleTimer);
    s.idleTimer = setTimeout(() => { if (s.mainStatus === "working") this.setMainStatus(s, "idle"); }, this.o.idleAfterMs);
    s.idleTimer.unref();
  }

  /** A held terminal's connection to its holder ended without its program's end: a newer daemon took the terminal up
   *  (`replaced` — a restart where this daemon was still going), or the holder itself was killed. Either way the
   *  terminal is not this daemon's to end: its `meta.json` stays (the other daemon's now, or the next one finds the
   *  holder gone and forgets it), its companion's server is let go of, not stopped, and no failed turn is noted. */
  private lost(s: Session, replaced: boolean): void {
    console.error(`terminals: ${s.id} ${replaced ? "was taken up by a newer daemon" : "lost its holder"}; let go of here`);
    for (const t of [s.idleTimer, s.killTimer, s.heldTimer, s.suggestTimer, s.compactTimer, s.choiceTimer, s.sentTimer, s.progressTimer, s.daybreakTimer, s.modePersistTimer, s.agyRatingTimer]) if (t) clearTimeout(t);
    s.modePersistTimer = null;
    s.agyRatingTimer = null;
    s.modesResumeQueue.length = 0;
    this.stopRelay(s, true);
    this.stopAutoRetry(s, true);
    if (s.held) { const rest = s.held; s.held = ""; this.output(s, rest); }
    s.exitCode = 129;
    s.companion?.detach?.();
    for (const pid of [...s.pending.keys()]) this.settle(s, pid, null);
    this.noSubagents(s);
    this.setMainStatus(s, "exited");
    this.started(s);   // a message waiting for it is not written now: the route sees it ended
    s.emit({ type: "exit", code: 129 });
    this.ended(s.id, false, false);
  }

  private exited(s: Session, code: number): void {
    if (s.heldTimer) { clearTimeout(s.heldTimer); s.heldTimer = null; }
    if (s.held) { const rest = s.held; s.held = ""; this.output(s, rest); }
    if (s.killTimer) clearTimeout(s.killTimer);
    if (s.idleTimer) clearTimeout(s.idleTimer);
    if (s.modePersistTimer) { clearTimeout(s.modePersistTimer); s.modePersistTimer = null; }
    this.clearAgyRatingTimer(s);
    s.exitCode = code;
    // Ending on an error by itself is a failed turn; one the service ended (close, quit) is not.
    if (code !== 0 && !s.killTimer) {
      // Only detect Claude's background-running error during resume startup (before SessionStart or any turn, #3683).
      const bgId = s.harness === "claude-code" && !s.acp && s.resumedFrom && !s.forked && !s.attachedBg && !s.sessionByHook && s.turnSeq === 0
        ? claudeBgRunningId(s.chunks.map((c) => c.data).join(""))
        : null;
      if (bgId) {
        s.bgRunningId = bgId;
        this.putNotice(s, { id: BG_RUNNING_NOTICE, text: BG_RUNNING_TEXT, at: this.o.now(), actions: BG_RUNNING_ACTIONS });
        this.turnEnded(s, false, "这个对话还在 Claude 后台运行", true);
      } else {
        this.turnEnded(s, false, `进程退出（代码 ${code}）`, true);
      }
    }
    s.companion?.stop();
    for (const pid of [...s.pending.keys()]) this.settle(s, pid, null);
    this.noSubagents(s);
    this.setMainStatus(s, "exited");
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
    if ((state !== "error" && state !== "idle") || !(s.mainStatus === "working" || (s.status === "waiting" && s.pending.size > 0))) return true;
    this.settleAll(s);
    s.calls.clear();
    this.noSubagents(s);
    // An error is a turn that ended badly (as Claude Code's StopFailure; its words are in the record, record.ts); an
    // interruption is no result to tell of (as Grok's StopCancelled).
    if (state === "error") {
      const rawErr = codexErrorOnScreen(screenAllRows(s.term));
      // Ignore a stale error that was already sitting on screen when this turn started (review #2806): wait for the
      // delayed look to read this turn's actual error block instead.
      const screenErr = rawErr && rawErr !== s.codexTurnStartError ? rawErr : null;
      const line = screenErr ? errorNote(screenErr) : "这一轮出错结束";
      this.turnEnded(s, false, line, true);
      this.setMainStatus(s, "idle");
      if (screenErr) this.handleFailure(s, screenErr, false);
      else if (s.retryTicket?.phase === "pending") this.cancelAutoRetry(s, true);
      else if (s.retryTicket) this.settleRetryTicket(s, "failed", false);
      else if (this.o.autoRetry && s.retryBudget === "ready" && !this.stillWaiting(s) && !this.choicesNow(s)) {
        // Hold `lastTurn.retrying` across the brief delayed look so `liveSnapshot.ended` does not prematurely alert
        // before the screen error draws (#2803); stripped if no fresh transient error appears.
        if (s.lastTurn) s.lastTurn = { ...s.lastTurn, retrying: true };
        this.codexErrorLook(s);
      } else this.over(s);
      return true;
    }
    this.abortAutoRetry(s);
    this.over(s);
    this.workDone(s);
    this.setMainStatus(s, "idle");
    return true;
  }

  /** Brief second look for Codex's error block when `OSC 7501 state=error` arrived right before the row drew. */
  private codexErrorLook(s: Session): void {
    if (!this.o.autoRetry || s.retryBudget !== "ready" || s.retryTicket) return;
    if (s.codexLook) clearTimeout(s.codexLook);
    const inputSeq = s.userInputSeq;
    s.codexLookInputSeq = inputSeq;
    s.codexLook = setTimeout(() => {
      s.codexLook = null;
      if (this.sessions.get(s.id) !== s) return;
      if (s.mainStatus !== "idle" || s.userInputSeq !== inputSeq) {
        if (s.mainStatus === "idle") this.stripRetrying(s);
        return;
      }
      const raw = codexErrorOnScreen(screenAllRows(s.term));
      const screenErr = raw && raw !== s.codexTurnStartError ? raw : null;
      if (!screenErr) {
        this.stripRetrying(s);
        this.over(s);
        if (!this.stillWaiting(s)) this.opts.mail?.(s.id, false);
        return;
      }
      if (s.lastTurn && !s.lastTurn.ok) s.lastTurn = { ...s.lastTurn, line: errorNote(screenErr).slice(0, 400) };
      this.stripRetrying(s);
      this.handleFailure(s, screenErr, false);
      if (s.retryTicket?.phase !== "pending" && !this.stillWaiting(s)) this.opts.mail?.(s.id, false);
    }, this.o.codexErrorLookMs);
    s.codexLook.unref();
  }

  /** Antigravity at rest: did its last turn end on an error? Its conversation's file has an error step written since
   *  the last one told of (and since the terminal began): the turn ends as a failed one, with the error's words. The
   *  step is written within a moment of the error, about when the status line says `idle` (seen: in time for the
   *  reading after it, which does not always come): looked at now and once more a moment later (`again`). Returns true
   *  when handled immediately or a second look is scheduled. */
  private agyFailed(s: Session, again: boolean, callFailed = false, deferReset = false, wantHold = false): boolean {
    const id = s.agentSessionId;
    if (!id || !this.opts.agyError) return false;
    if (again && s.agyTurnEndInputSeq === null) s.agyTurnEndInputSeq = s.userInputSeq;
    const e = this.opts.agyError(id);
    if (e && e.at > Math.max(s.createdAt, s.agyErrorAt)) {
      // An error step written before the current/latest turn started belongs to an earlier turn (review #2823):
      // consume it so it cannot turn the newer turn from ok to failed or trigger a false auto-retry.
      if (s.agyTurnStartAt !== null && e.at < s.agyTurnStartAt) {
        s.agyErrorAt = e.at;
        this.persist(s);
      } else {
        s.agyErrorAt = e.at;
        this.persist(s);
        const pendingFailed = callFailed || s.agyPendingFailed;
        const pendingMail = s.agyPendingMail;
        // Only auto-retry an error step that clearly belongs to a turn that ran in this terminal (#2823).
        const canRetryTurn = s.agyTurnActive && s.agyTurnStartAt !== null && e.at >= s.agyTurnStartAt;
        s.agyTurnActive = false;
        s.agyPendingFailed = false;
        s.agyPendingOk = false;
        s.agyPendingMail = false;
        s.agyHolding = false;
        if (s.agyLook) { clearTimeout(s.agyLook); s.agyLook = null; }
        if (s.mainStatus === "working" || this.hasMainWait(s)) return true;   // a newer turn already runs: that one is not over
        // Check against the frozen input sequence from this turn's FIRST finish on BOTH immediate and delayed paths (#2803, #2808).
        const userIntervened = s.agyTurnEndInputSeq !== null && s.userInputSeq !== s.agyTurnEndInputSeq;
        this.turnEnded(s, false, e.text, true);
        if (userIntervened || !canRetryTurn) this.settleRetryTicket(s, "failed", pendingFailed);
        else this.handleFailure(s, e.text, pendingFailed);
        if (pendingMail && s.retryTicket?.phase !== "pending" && s.mainStatus === "idle" && !this.stillWaiting(s)) this.opts.mail?.(s.id, false);
        this.retryAgyRatingSkip(s);
        return true;
      }
    }
    if (!again) {
      const pendingOk = s.agyPendingOk;
      const pendingFailed = s.agyPendingFailed;
      const pendingMail = s.agyPendingMail;
      const wasHolding = s.agyHolding;
      s.agyTurnActive = false;
      s.agyPendingOk = false;
      s.agyPendingFailed = false;
      s.agyPendingMail = false;
      s.agyHolding = false;
      if (wasHolding && s.retryTicket?.phase !== "pending") this.stripRetrying(s);
      if (pendingOk && s.retryTicket?.phase !== "pending") { this.settleRetryTicket(s, "succeeded"); if (s.mainStatus === "idle") this.over(s); }
      if (pendingFailed) this.settleRetryTicket(s, "failed", s.mainStatus === "idle");
      if (pendingMail && s.retryTicket?.phase !== "pending" && s.mainStatus === "idle" && !this.stillWaiting(s)) this.opts.mail?.(s.id, false);
      this.retryAgyRatingSkip(s);
      return true;
    }
    if (callFailed) s.agyPendingFailed = true;
    if (deferReset) s.agyPendingOk = true;
    if (wantHold && s.userInputSeq === s.agyTurnEndInputSeq) {
      s.agyHolding = true;
      s.agyPendingMail = true;
      if (s.lastTurn) s.lastTurn = { ...s.lastTurn, retrying: true };
    }
    if (!s.agyLook) {
      s.agyLook = setTimeout(() => { s.agyLook = null; if (this.sessions.get(s.id) === s && s.exitCode === null) this.agyFailed(s, false); }, this.o.agyErrorLookMs);
      s.agyLook.unref();
    }
    return true;
  }

  /** A turn ended: from work (a repeated Stop, a start-up idle is none), or `always` (the program exited on an error). */
  private turnEnded(s: Session, ok: boolean, said: unknown, always = false, deferReset = false, session: string | null = s.agentSessionId ?? null): void {
    this.workDone(s);
    if (!always && s.mainStatus !== "working" && !this.hasMainWait(s)) return;
    if (s.retryTicket) {
      if (s.retryTicket.startTimer) { clearTimeout(s.retryTicket.startTimer); s.retryTicket.startTimer = null; }
      s.retryTicket.claimPrompt = false;
    }
    const text = typeof said === "string" ? said.replace(/\s+/g, " ").trim() : "";
    s.lastTurn = { at: this.o.now(), ok, line: text.slice(0, 400), byRoom: this.opts.turnByRoom?.(s.id) ?? false, session, turn: s.turnSeq };
    if (ok && !deferReset) this.settleRetryTicket(s, "succeeded");
    // (Deferred: Antigravity's, whose error may come a moment after, and a retry with it.)
    if (ok && !deferReset) this.over(s);
  }

  /** The turn its server said began has ended: whether that is the one the terminal is on, or last was. One no look saw
   *  at work is a turn of its own, not the end of the one before said again (review #4502); an end that comes when a
   *  later turn runs is neither's (review #4509). */
  private runEnds(s: Session): boolean {
    const run = s.run;
    s.run = null;
    if (run === "unseen") s.overTurnSeq = -1;
    return run === "unseen" || run === s.turnSeq;
  }

  /** The main turn is over (`opts.turnOver`): told once of each turn. What is put in front of the agent after that is
   *  the next one's, though it has not begun: the same end said twice is not its end (review #4492). Nor is the failure
   *  of another session than the terminal's (OpenCode's server has several). */
  private over(s: Session): void {
    const last = s.lastTurn;
    if (last && !last.ok && last.turn === s.turnSeq && last.session && s.agentSessionId && last.session !== s.agentSessionId) return;
    if (s.overTurnSeq === s.turnSeq) return;
    s.overTurnSeq = s.turnSeq;
    this.opts.turnOver?.(s.id);
  }

  /** True while a retry ticket is waiting to send, sending, or awaiting the agent's working hook (`say` / `learnCommands` hold off). */
  private retryBusy(s: Session): boolean {
    return s.retryTicket !== null && s.retryTicket.phase !== "running";
  }

  /** Handles a failed turn: opens a single `RetryTicket` on a transient API drop when allowed, holding back
   *  `opts.failed` and marking `lastTurn.retrying` until the ticket settles; otherwise settles immediately. */
  private handleFailure(s: Session, errorText: string, callFailed: boolean): void {
    const transient = isTransientTurnError(errorText);
    let carriedFailed = callFailed;
    if (s.retryTicket?.phase === "pending") {
      if (transient) {
        s.retryTicket.pendingFailed = s.retryTicket.pendingFailed || callFailed;
        if (s.lastTurn && !s.lastTurn.ok) s.lastTurn = { ...s.lastTurn, retrying: true };
        return;
      }
      carriedFailed = carriedFailed || s.retryTicket.pendingFailed;
      this.cancelAutoRetry(s, false);
    }
    const canRetry = this.o.autoRetry
      && s.retryBudget === "ready"
      && s.retryTicket === null
      && s.turnSeq > 0 && s.turnSeq !== s.retrySettledTurnSeq
      && s.mainStatus === "idle"
      && (s.acp || AUTO_RETRY_HARNESSES.has(s.harness))
      && !this.stillWaiting(s)
      && transient
      && (s.acp || (!this.choicesNow(s) && !retryOnScreen(this.screenAll(s), this.o.now())));
    if (!canRetry) {
      this.settleRetryTicket(s, "failed", carriedFailed);
      return;
    }
    const gen = ++s.retryGen;
    const ticket: RetryTicket = {
      gen,
      turnSeq: s.turnSeq,
      startedAt: s.agyTurnStartAt,
      inputSeq: s.userInputSeq,
      phase: "pending",
      pendingFailed: callFailed,
      claimPrompt: false,
      delayTimer: null,
      startTimer: null,
    };
    s.retryTicket = ticket;
    if (s.lastTurn && !s.lastTurn.ok) s.lastTurn = { ...s.lastTurn, retrying: true };
    ticket.delayTimer = setTimeout(() => {
      ticket.delayTimer = null;
      if (s.retryTicket === ticket) void this.executeAutoRetry(s, ticket);
    }, this.o.autoRetryDelayMs);
    ticket.delayTimer.unref();
  }

  /** Sends `AUTO_RETRY_TEXT` once after the settle delay, only if the ticket is still pending and the terminal is
   *  resting, clear of choices, empty-input, and not retrying on its own; otherwise settles the ticket as cancelled. */
  private async executeAutoRetry(s: Session, ticket: RetryTicket): Promise<void> {
    if (this.sessions.get(s.id) !== s || s.retryTicket !== ticket || ticket.phase !== "pending") return;
    if (ticket.turnSeq !== s.turnSeq || ticket.inputSeq !== s.userInputSeq) { this.settleRetryTicket(s, "cancel"); return; }
    if (!this.o.autoRetry || s.mainStatus !== "idle" || this.stillWaiting(s)) { this.settleRetryTicket(s, "cancel"); return; }
    if (!s.acp && retryOnScreen(this.screenAll(s), this.o.now())) { this.settleRetryTicket(s, "cancel"); return; }
    if (s.companion?.say) {
      if (this.choicesNow(s)) { this.settleRetryTicket(s, "cancel"); return; }
      s.retryBudget = "spent";
      ticket.phase = "sending";
      const ok = await s.companion.say(AUTO_RETRY_TEXT).catch(() => false);
      if (s.retryTicket !== ticket || this.sessions.get(s.id) !== s || (s.mainStatus as string) === "exited") return;
      if (!ok) { this.settleRetryTicket(s, "send-failed"); return; }
      this.ownEnds(s);
      if ((s.mainStatus as string) === "idle") this.armTicketStart(s, ticket);
      else ticket.phase = "running";
      this.setAutoRetryNotice(s, AUTO_RETRY_NOTICE_TEXT);
      return;
    }
    if (!s.proc || (!s.acp && (this.choicesNow(s) || !this.inputClear(s)))) { this.settleRetryTicket(s, "cancel"); return; }
    // Codex: re-verify the latest trailing screen error right before sending so a late 4xx or stale error from a prior
    // turn never gets retried (review #2806).
    if (s.harness === "codex" && !s.acp) {
      const latest = codexErrorOnScreen(screenAllRows(s.term));
      const fresh = latest && latest !== s.codexTurnStartError ? latest : null;
      if (!fresh || !isTransientTurnError(fresh)) {
        if (fresh && s.lastTurn && !s.lastTurn.ok) s.lastTurn = { ...s.lastTurn, line: errorNote(fresh).slice(0, 400) };
        this.settleRetryTicket(s, "cancel");
        return;
      }
    }
    s.retryBudget = "spent";
    this.ownEnds(s);
    this.learnCut(s);
    this.armTicketStart(s, ticket);
    if (s.acp) this.acpControl(s, { autoRetry: AUTO_RETRY_TEXT });
    else this.typed(s, replyBytes(AUTO_RETRY_TEXT, this.bracketedPaste(s.id), true));
    this.setAutoRetryNotice(s, AUTO_RETRY_NOTICE_TEXT);
  }

  /** Transitions a submitted ticket into `awaiting-start` (blocking `say` and arming one-shot prompt claim); if the
   *  agent never starts within `autoRetryStartMs`, settles the ticket once and reveals the original failure (#2825). */
  private armTicketStart(s: Session, ticket: RetryTicket): void {
    ticket.phase = "awaiting-start";
    ticket.claimPrompt = true;
    if (ticket.startTimer) clearTimeout(ticket.startTimer);
    ticket.startTimer = setTimeout(() => {
      ticket.startTimer = null;
      if (this.sessions.get(s.id) !== s || s.retryTicket !== ticket) return;
      this.settleRetryTicket(s, "start-timeout");
      if (s.mainStatus === "idle" && !this.stillWaiting(s)) this.opts.mail?.(s.id, false);
    }, this.o.autoRetryStartMs);
    ticket.startTimer.unref();
  }

  /** Single settlement point for every `RetryTicket` exit (lead #2826): clears timers, detaches the ticket before
   *  notifying, strips `lastTurn.retrying`, updates `retryBudget`, and fires deferred `opts.failed` at most once. */
  private settleRetryTicket(s: Session, outcome: "cancel" | "send-failed" | "start-timeout" | "abort" | "failed" | "succeeded" | "drop", extraFailed = false): void {
    const ticket = s.retryTicket;
    if (ticket) {
      if (ticket.delayTimer) { clearTimeout(ticket.delayTimer); ticket.delayTimer = null; }
      if (ticket.startTimer) { clearTimeout(ticket.startTimer); ticket.startTimer = null; }
      s.retryTicket = null;
    }
    const hadFailed = Boolean(ticket?.pendingFailed) || extraFailed;
    // Always record the turn that actually just settled (`s.turnSeq`, which advanced if the retried turn started),
    // not the earlier `ticket.turnSeq` from before retry (review #2837).
    const settledTurn = s.turnSeq;
    const emitFailedOnce = (): void => {
      if (!hadFailed || s.retryFailedTurnSeq === settledTurn) return;
      s.retryFailedTurnSeq = settledTurn;
      this.opts.failed?.(s.id);
    };
    if (outcome === "succeeded") {
      s.retrySettledTurnSeq = settledTurn;
      s.retryBudget = "ready";
      return;
    }
    if (outcome === "drop") {
      this.stripRetrying(s);
      return;
    }
    s.retrySettledTurnSeq = settledTurn;
    // The failed turn stands: no retry goes on with what it was given.
    if (s.mainStatus === "idle") this.over(s);
    if (outcome === "send-failed") {
      s.retryBudget = "ready";
      this.stripRetrying(s);
      if (s.mainStatus === "idle") emitFailedOnce();
      return;
    }
    if (outcome === "cancel") {
      this.stripRetrying(s);
      emitFailedOnce();
      return;
    }
    if (outcome === "start-timeout" || (outcome === "failed" && ticket)) s.retryBudget = "spent";
    this.stripRetrying(s);
    if (outcome !== "start-timeout" || s.mainStatus === "idle") emitFailedOnce();
  }

  private setAutoRetryNotice(s: Session, text: string | null): void {
    const rest = s.notices.filter((n) => n.id !== AUTO_RETRY_NOTICE_ID);
    if (!text && rest.length === s.notices.length) return;
    s.notices = (text ? [...rest, { id: AUTO_RETRY_NOTICE_ID, text, at: this.o.now() }] : rest).slice(-MAX_NOTICES);
    s.emit({ type: "notices", notices: [...s.notices] });
  }

  private stripRetrying(s: Session): void {
    if (!s.lastTurn?.retrying) return;
    const { retrying: _, ...rest } = s.lastTurn;
    s.lastTurn = rest;
  }

  /** Cancels a pending retry ticket (during the settle delay) and any delayed look; when `notifyFailed`, restores
   *  normal failure reporting and calls the deferred `opts.failed` hook once. */
  private cancelAutoRetry(s: Session, notifyFailed: boolean): void {
    const hadCodexLook = s.codexLook !== null;
    if (s.codexLook) { clearTimeout(s.codexLook); s.codexLook = null; }
    if (hadCodexLook && s.retryTicket?.phase !== "pending") {
      if (notifyFailed) s.retrySettledTurnSeq = s.turnSeq;
      this.stripRetrying(s);
      if (notifyFailed && s.mainStatus === "idle" && !this.stillWaiting(s)) this.opts.mail?.(s.id, false);
    }
    this.releaseAgyHold(s, notifyFailed);
    if (s.retryTicket?.phase !== "pending") return;
    this.settleRetryTicket(s, notifyFailed ? "cancel" : "drop");
  }

  /** Settles an explicit cancellation (`StopCancelled` / `state=idle` / ACP `cancelled`) during pending OR active
   *  auto-retry: stops any timer, strips `retrying`, and fires any deferred `opts.failed` once (review #2808). */
  private abortAutoRetry(s: Session): void {
    if (s.codexLook !== null || s.retryTicket?.phase === "pending") {
      this.cancelAutoRetry(s, true);
      return;
    }
    this.settleRetryTicket(s, "abort");
  }

  /** Releases a post-turn Antigravity confirmation hold early (e.g. user pressed Esc/arrow keys), restoring normal
   *  reporting and firing deferred `opts.failed` / `opts.mail` at most once (#2803, #2808). */
  private releaseAgyHold(s: Session, notify: boolean): void {
    if (!s.agyHolding && !s.agyPendingFailed && !s.agyPendingMail) return;
    const pendingFailed = s.agyPendingFailed;
    const pendingMail = s.agyPendingMail;
    if (s.agyHolding && s.mainStatus === "idle") this.over(s);
    s.agyHolding = false;
    s.agyPendingFailed = false;
    s.agyPendingMail = false;
    if (s.retryTicket?.phase !== "pending") this.stripRetrying(s);
    if (notify && pendingFailed && s.mainStatus === "idle") this.settleRetryTicket(s, "failed", true);
    if (notify && pendingMail && s.mainStatus === "idle" && !this.stillWaiting(s)) this.opts.mail?.(s.id, false);
    this.retryAgyRatingSkip(s);
  }

  /** Re-triggers a screen look once `agyHolding` / `working` clears so an Antigravity rating box that appeared during
   *  the post-turn error-confirmation hold is auto-skipped rather than stranding the terminal in `waiting` (#5101). */
  private retryAgyRatingSkip(s: Session): void {
    if (s.agyRatingSeen && this.o.autoSkipAgyRating && s.mainStatus !== "working" && !s.agyHolding && !this.retryBusy(s)) {
      this.choiceLooks(s);
    }
  }

  private clearAgyRatingTimer(s: Session): void {
    if (s.agyRatingTimer) { clearTimeout(s.agyRatingTimer); s.agyRatingTimer = null; }
  }

  private scheduleAgyRatingCheck(s: Session): void {
    if (s.agyRatingTimer || s.status === "exited") return;
    const remain = Math.max(10, this.o.agyRatingRetryMs - (this.o.now() - s.agyRatingSkipAt));
    s.agyRatingTimer = setTimeout(() => {
      s.agyRatingTimer = null;
      if (!this.sessions.has(s.id) || s.status === "exited") return;
      this.choiceLooks(s);
    }, remain + 10);
    s.agyRatingTimer.unref();
  }

  /** Hard cleanup on exit/remove/detach/session switch: cancels timers and in-flight companion retry without calling
   *  `opts.failed`. */
  private stopAutoRetry(s: Session, resetState: boolean): void {
    if (s.codexLook) { clearTimeout(s.codexLook); s.codexLook = null; }
    if (s.agyLook) { clearTimeout(s.agyLook); s.agyLook = null; }
    s.agyTurnStartAt = null;
    s.agyTurnActive = false;
    s.agyTurnEndInputSeq = null;
    s.agyPendingOk = false;
    s.agyPendingFailed = false;
    s.agyPendingMail = false;
    s.agyHolding = false;
    s.codexTurnStartError = null;
    this.settleRetryTicket(s, "drop");
    if (resetState) {
      s.retryBudget = "ready";
      s.retrySettledTurnSeq = -1;
      s.retryFailedTurnSeq = -1;
    }
  }

  /** User typed or acted on the terminal: before auto-retry sends, any key cancels pending retry and delayed looks;
   *  after auto-retry has already submitted `继续`, navigation/arrow keys must not release `awaiting-start` or drop
   *  the one-shot prompt claim — only an explicit submission clears the claim (review #2824). */
  private userActed(s: Session, submitted = false): void {
    s.userInputSeq += 1;
    if (submitted && s.retryTicket) s.retryTicket.claimPrompt = false;
    this.cancelAutoRetry(s, true);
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

  /** Main-session in-turn waits (permission prompts / attention). Excludes `agyRatingWait`, which appears after a turn
   *  ends and must not be mistaken for an active turn when settling errors or duplicate idle hooks (review #3635). */
  private hasMainWait(s: Session): boolean {
    return s.attention || s.mainPromptWait || [...s.pending.values()].some((x) => !x.agentId);
  }

  private stillWaiting(s: Session): boolean {
    return s.pending.size > 0 || s.attention || s.mainPromptWait || s.agyRatingWait || s.subagentWaits.size > 0;
  }

  private clearSubagent(s: Session, agentId: string): void {
    if (s.subagents.delete(agentId)) this.doing(s);
    for (const [cid, c] of [...s.calls.entries()]) {
      if (c.agentId === agentId) s.calls.delete(cid);
    }
    for (const [pid, p] of [...s.pending.entries()]) {
      if (p.agentId === agentId) this.settle(s, pid, null, true);
    }
    if (s.subagentWaits.delete(agentId)) this.syncStatus(s);
  }

  private ask(s: Session, tool: string, input: unknown, signal?: AbortSignal, call?: string, agentId?: string): Promise<PermissionReply | null> {
    if (s.mainStatus === "exited" || signal?.aborted) return Promise.resolve(null);
    const id = randomUUID().slice(0, 8);
    const questions = askQuestions(tool, input);
    const ask: PermissionAsk = { id, tool, summary: permissionSummary(tool, input), input, at: this.o.now(), ...(questions ? { questions } : {}) };
    return new Promise((resolve) => {
      const timer = setTimeout(() => this.settle(s, id, null), this.o.permissionTimeoutMs);
      timer.unref();
      const gone = () => { if (s.pending.has(id)) this.settle(s, id, null, true); };
      signal?.addEventListener("abort", gone, { once: true });
      s.pending.set(id, { ask, resolve: (d) => { signal?.removeEventListener("abort", gone); resolve(d); }, timer, ...(call ? { call } : {}), ...(agentId ? { agentId } : {}) });
      if (agentId) {
        this.syncStatus(s);
      } else {
        this.mainWaitingStarted(s);
        if (s.mainStatus === "idle") { s.turnSeq += 1; s.mainStatus = "working"; }
      }
      s.emit({ type: "permission", request: ask });
    });
  }

  /** `cleared`: true when settled by `PostToolUse`, hook abort, or turn/sub-agent end (not timeout); `sync`: false when
   *  called inside `settleAll` right before `setMainStatus`. */
  private settle(s: Session, id: string, reply: PermissionReply | null, cleared = false, sync = true): void {
    const p = s.pending.get(id);
    if (!p) return;
    s.pending.delete(id);
    clearTimeout(p.timer);
    p.resolve(reply);
    const decision = reply?.decision ?? null;
    s.emit({ type: "permission_resolved", id, decision });
    if (decision || cleared) {
      if (p.agentId) {
        if (![...s.pending.values()].some((x) => x.agentId === p.agentId)) s.subagentWaits.delete(p.agentId);
      } else {
        if (decision) s.attention = false;   // answered from a screen: the agent's own prompt for it is gone too
        if (![...s.pending.values()].some((x) => !x.agentId)) s.mainPromptWait = false;
      }
    } else {
      // Request timed out and fell back to the terminal's own prompt: remember its owner so the right PostToolUse or
      // stop clears only that wait (review #2869).
      if (p.agentId) s.subagentWaits.add(p.agentId);
      else s.mainPromptWait = true;
    }
    if (sync) this.syncStatus(s);
  }

  private settleAll(s: Session): void {
    s.mainPromptWait = false;
    s.subagentWaits.clear();
    for (const id of [...s.pending.keys()]) this.settle(s, id, null, true, false);
  }

  /** Settles only the main session's pending permission requests and prompt wait, leaving active sub-agent waits
   *  intact across main turn boundaries (review #2882, #2883). */
  private settleMain(s: Session): void {
    s.mainPromptWait = false;
    for (const [id, p] of [...s.pending.entries()]) {
      if (!p.agentId) this.settle(s, id, null, true, false);
    }
  }

  /** Clears only main-session open tool calls, preserving background sub-agent calls for binding/PostToolUse. */
  private clearMainCalls(s: Session): void {
    for (const [cid, c] of [...s.calls.entries()]) {
      if (c.agentId === null) s.calls.delete(cid);
    }
  }

  /** It begins compacting its context, or that is over. While it lasts the terminal is at work on `Compact`; after,
   *  it is what it was before. Not a turn: no result is kept. */
  private compacts(s: Session, on: boolean): void {
    if (on) {
      if (s.mainStatus === "exited" || this.stillWaiting(s)) return;
      s.compactFrom ??= s.mainStatus === "working" ? "working" : "idle";
      s.activity = { tool: COMPACT_TOOL, target: "" };
      if (s.mainStatus === "working") this.doing(s); else this.setMainStatus(s, "working");
      return;
    }
    const from = s.compactFrom;
    s.compactFrom = null;
    if (!from) return;
    const doing = s.activity?.tool === COMPACT_TOOL;
    if (doing) s.activity = null;
    if (from === "idle" && s.mainStatus === "working") this.setMainStatus(s, "idle");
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
   *  when its input is not positively empty; whatever goes wrong, the input is left as it was found. Anything else
   *  typed in meanwhile (a reply, a room's message) stops it: the `/` taken out before that is typed, nothing kept,
   *  learned another time (`learnCut`). */
  async learnCommands(id: string): Promise<void> {
    const s = this.sessions.get(id);
    if (!s || s.acp || s.learning || !s.program || this.learned.has(`${s.harness}\n${s.program}`)) return;
    const ready = () => s.status === "idle" && !this.retryBusy(s) && !s.agyHolding && s.codexLook === null && !this.stillWaiting(s) && !this.choicesNow(s) && this.inputClear(s);
    if (!ready()) return;
    s.learning = true;
    s.learnCut = false;
    const pause = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));
    const found = new Map<string, string>();
    const read = () => { let fresh = 0; for (const c of commandRows(this.screenTail(id, s.rows))) if (!found.has(c.name)) { found.set(c.name, c.description); fresh += 1; } return fresh; };
    try {
      this.typed(this.live(id), "/");
      s.learnSlash = true;
      await pause(350);
      if (s.learnCut || !read()) return;
      const down = keySequence("down", this.keyContext(id)).repeat(3);
      for (let step = 0, still = 0; step < COMMAND_STEPS && still < COMMAND_STILL; step++) {
        if (s.status !== "idle" || s.learnCut) return;
        this.typed(this.live(id), down);
        await pause(COMMAND_STEP_MS);
        if (s.learnCut) return;
        still = read() ? 0 : still + 1;
      }
      if (found.size >= 5) this.learned.set(`${s.harness}\n${s.program}`, [...found].map(([name, description]) => ({ name, description })));
    } catch { /* the terminal went away */ } finally {
      // The `/` out again; once more if its list is still up. Not over what was typed in meanwhile (`learnCut` took it out).
      try {
        for (let i = 0; i < 2 && !s.learnCut && this.sessions.has(id) && s.status !== "exited"; i++) {
          if (i > 0 && this.inputClear(s)) break;
          this.typed(this.live(id), "\x7f");
          await pause(200);
        }
      } catch { /* gone */ }
      s.learning = false;
      s.learnSlash = false;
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
        const after = screenRows(s.term, s.rows);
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
      this.relayLooks(s);
      this.setupLooks(s);
      // Codex: if a prior turn's trailing error disappeared while a new turn works, clear the stale-error marker.
      if (s.harness === "codex" && !s.acp && s.status === "working" && s.codexTurnStartError !== null && codexErrorOnScreen(screenAllRows(s.term)) !== s.codexTurnStartError) {
        s.codexTurnStartError = null;
      }
      const rating = s.harness === "agy" && !s.acp && s.mainStatus !== "exited" && agyRatingOnScreen(this.screenAll(s), s.agyModel);
      // While auto-skip is enabled and still handling the rating box (either waiting on agyHolding/retryBusy/working
      // or within the 2 auto-skip attempts + cooldown), suppress `waiting` / `choices` so the user is not notified
      // for a prompt the daemon clears automatically (#5403). Only fall back to manual `waiting` if auto-skip is
      // disabled or both attempts fail after cooldown.
      let notifyRating = false;
      if (rating) {
        if (this.o.autoSkipAgyRating) {
          const canTry = s.mainStatus !== "working" && !s.agyHolding && !this.retryBusy(s);
          const elapsed = this.o.now() - s.agyRatingSkipAt;
          if (canTry && s.agyRatingSkipTries < 2 && elapsed >= this.o.agyRatingRetryMs) {
            s.agyRatingSkipTries += 1;
            s.agyRatingSkipAt = this.o.now();
            try { this.typed(s, "0"); } catch { /* exited */ }
            this.scheduleAgyRatingCheck(s);
          } else if (canTry && s.agyRatingSkipTries >= 2 && elapsed >= this.o.agyRatingRetryMs) {
            notifyRating = true;
          } else if (canTry) {
            this.scheduleAgyRatingCheck(s);
          }
        } else {
          notifyRating = true;
        }
      } else {
        s.agyRatingSkipTries = 0;
        s.agyRatingSkipAt = 0;
        this.clearAgyRatingTimer(s);
      }
      const wasSeen = s.agyRatingSeen;
      s.agyRatingSeen = rating;
      if (notifyRating !== s.agyRatingWait) {
        s.agyRatingWait = notifyRating;
        this.syncStatus(s);
      }
      if (wasSeen && !rating && s.mainStatus === "idle" && !this.stillWaiting(s)) this.opts.mail?.(s.id, false);
      const rawRead = this.choicesNow(s);
      const read = rating && !notifyRating && rawRead && asksAgyRating(rawRead) ? null : rawRead;
      // Opened by the person at its screen: where none stood, it came up right after they entered one of its commands
      // (`/model`) while it was not at work, or took a row of one they opened (Codex's models, then how hard the one
      // taken thinks), and nothing else was sent it since. One that stands keeps whose it is as its selection moves or
      // it changes into the next. What asks yes or no — a tool, a folder — or agy's proactive rating prompt is never
      // theirs (review #2604, #2606, #2630, #2956).
      const own = !!read && !asksYesOrNo(read) && !asksAgyRating(read)
        && (s.choices ? !!s.choices.own : s.status !== "working" && this.o.now() - s.commandAt <= this.o.ownListMs);
      const now: ScreenChoices | null = read && own ? { ...read, own: true } : read;
      if (now && !asksAgyRating(now)) this.cancelAutoRetry(s, true);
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
    if (read) this.cancelAutoRetry(s, true);
    this.retries(s, read);
    const text = read?.said ?? "";
    if (text === s.trouble) return;
    s.trouble = text;
    const rest = s.notices.filter((n) => n.id !== TROUBLE_NOTICE);
    s.notices = (text ? [...rest, { id: TROUBLE_NOTICE, text, at: this.o.now() }] : rest).slice(-MAX_NOTICES);
    s.emit({ type: "notices", notices: [...s.notices] });
  }

  /** Its screen is read for the agent's first-run setup (`setupOnScreen`): a notice of its own while it stands. */
  private setupLooks(s: Session): void {
    const text = s.status === "exited" ? null : setupOnScreen(this.screenAll(s), s.harness);
    const had = s.notices.find((n) => n.id === SETUP_NOTICE);
    if ((had?.text ?? null) === text) return;
    const rest = s.notices.filter((n) => n.id !== SETUP_NOTICE);
    s.notices = (text ? [...rest, { id: SETUP_NOTICE, text, at: this.o.now() }] : rest).slice(-MAX_NOTICES);
    s.emit({ type: "notices", notices: [...s.notices] });
  }

  /** Antigravity under an API-key profile with a relay address (`api.baseUrl`): when a turn stands on `Loading...`
   *  with no retry line for `relayWaitMs`, probes that address once for this turn; if it does not answer, puts up a
   *  `relay` notice until the screen shows an answer or a retry line, the turn ends, or the terminal exits. */
  private relayLooks(s: Session): void {
    if (s.harness !== "agy" || s.acp || !s.apiBaseUrl || !this.opts.relayProbe) return;
    if (s.status !== "working") { this.clearRelay(s, s.status === "idle" || s.status === "exited"); return; }
    const lines = this.screenAll(s);
    const stuck = !retryOnScreen(lines, this.o.now()) && agyLoadingOnScreen(lines);
    if (!stuck) { this.clearRelay(s, false); return; }
    if (s.relayProbed || s.relayTimer) return;
    s.relayTimer = setTimeout(() => { s.relayTimer = null; void this.probeRelay(s); }, this.o.relayWaitMs);
    s.relayTimer.unref();
  }

  private async probeRelay(s: Session): Promise<void> {
    if (this.sessions.get(s.id) !== s || s.status !== "working" || s.relayProbed || !s.apiBaseUrl || !this.opts.relayProbe) return;
    const before = this.screenAll(s);
    if (retryOnScreen(before, this.o.now()) || !agyLoadingOnScreen(before)) return;
    s.relayProbed = true;
    const ac = new AbortController();
    s.relayAbort = ac;
    const baseUrl = s.apiBaseUrl;
    let reachable = true;
    try {
      reachable = await this.opts.relayProbe({ harness: s.harness, profileId: s.profile?.id ?? "", baseUrl, signal: ac.signal, timeoutMs: this.o.relayTimeoutMs });
    } catch { reachable = true; }
    if (ac.signal.aborted || s.relayAbort !== ac) return;
    s.relayAbort = null;
    if (reachable || this.sessions.get(s.id) !== s || s.status !== "working") return;
    const after = this.screenAll(s);
    if (retryOnScreen(after, this.o.now()) || !agyLoadingOnScreen(after)) return;
    this.setRelayNotice(s, agyRelayNotice(baseUrl, s.profile?.name ?? null));
  }

  private setRelayNotice(s: Session, text: string | null): void {
    const had = s.notices.find((n) => n.id === RELAY_NOTICE);
    if ((had?.text ?? null) === text) return;
    const rest = s.notices.filter((n) => n.id !== RELAY_NOTICE);
    s.notices = (text ? [...rest, { id: RELAY_NOTICE, text, at: this.o.now() }] : rest).slice(-MAX_NOTICES);
    s.emit({ type: "notices", notices: [...s.notices] });
  }

  private stopRelay(s: Session, resetTurn: boolean): void {
    if (s.relayTimer) { clearTimeout(s.relayTimer); s.relayTimer = null; }
    if (s.relayAbort) { s.relayAbort.abort(); s.relayAbort = null; }
    if (resetTurn) s.relayProbed = false;
  }

  private clearRelay(s: Session, resetTurn: boolean): void {
    this.stopRelay(s, resetTurn);
    this.setRelayNotice(s, null);
  }

  /** A person typed into terminal `id` from a screen (the API's input routes): `command`, a reply that is one of the
   *  agent's own commands; `took`, a row taken or Enter pressed; `data`, keystrokes from a full keyboard, read for a
   *  command entered (`/model` then Enter) and for Enter. A list its screen puts up right after a command, or after a
   *  row of a list the person opened is taken, is theirs (`ScreenChoices.own`). The mouse, the arrow keys and the
   *  service's own typing (a level asked for) open none; `plain`, words sent, Enter on anything else and a room's
   *  message (`say`) end what a command opened: a list after them is the agent's (review #2630). */
  byPerson(id: string, input: { readonly command?: boolean; readonly plain?: boolean; readonly took?: boolean; readonly data?: string }): void {
    const s = this.sessions.get(id);
    if (!s) return;
    const now = this.o.now();
    const submitted = Boolean(input.command || input.plain || input.took || (input.data !== undefined && /[\r\n]/.test(input.data)));
    if (submitted || (input.data !== undefined && isUserTyping(input.data))) this.userActed(s, submitted);
    if (input.command) s.commandAt = now;
    if (input.plain) this.ownEnds(s);
    if (input.took) { if (this.ownStands(s)) s.commandAt = now; else this.ownEnds(s); }
    if (input.data === undefined) return;
    // Its words, without what a key sends that is no character (the arrows, a paste's brackets, the mouse's reports).
    const text = input.data.replace(/\x1b(?:\[[0-?]*[ -/]*[@-~]|O.|[\s\S])/gu, "");
    for (const ch of text) {
      if (ch === "\r" || ch === "\n") {
        if (isAgentCommand(s.typedLine) || this.ownStands(s)) s.commandAt = now;
        else this.ownEnds(s);
        s.typedLine = "";
      } else if (ch === "\x7f" || ch === "\b") s.typedLine = s.typedLine.slice(0, -1);
      else if (ch === "\x15" || ch === "\x03") s.typedLine = "";
      else if (ch >= " ") s.typedLine = (s.typedLine + ch).slice(-MAX_TYPED_LINE);
    }
  }

  /** A list the person opened stands on its screen now — not only as last read: Enter there takes a row of it. Not
   *  when what its screen shows now asks yes or no: their list was left for that question (review #2677). */
  private ownStands(s: Session): boolean {
    if (!s.choices?.own) return false;
    const now = this.choicesNow(s);
    return !!now && !asksYesOrNo(now) && !asksAgyRating(now);
  }

  /** Something else than a row of the person's list was sent — words, Enter on another line, a room's message: no
   *  list that comes up next is theirs. One they opened that its screen no longer shows, though not yet read as gone
   *  (a look is due a moment after a draw), is gone now: else the next list would be read as that one changing into
   *  the next and stay theirs (review #2630, #2658); so is one left for a question that asks yes or no, which is read
   *  as it stands (review #2677). One still on its screen stays theirs: the words went into it. */
  private ownEnds(s: Session): void {
    s.commandAt = 0;
    if (!s.choices?.own) return;
    const now = this.choicesNow(s);
    if (now && !asksYesOrNo(now) && !asksAgyRating(now)) return;
    s.choices = now;
    s.emit({ type: "choices", choices: now });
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

  /** Updates the main session's own turn state (`idle` / `working` / `exited`) and recomputes displayed `s.status`.
   *  NEVER called by sub-agent events (lead #2878). */
  private setMainStatus(s: Session, next: "idle" | "working" | "exited"): void {
    if (s.mainStatus === "exited") return;
    const prev = s.mainStatus;
    s.mainStatus = next;
    if (prev === "working" && next !== "working") this.titleForgets(s);
    if (next === "exited") {
      s.mainPromptWait = false;
      s.agyRatingSeen = false;
      s.agyRatingWait = false;
      s.agyRatingSkipTries = 0;
      s.agyRatingSkipAt = 0;
      this.clearAgyRatingTimer(s);
      s.subagentWaits.clear();
      s.activity = null; s.compactFrom = null; this.progressed(s, null); this.writes(s, null);
      this.retries(s, null);
      if (s.trouble) { s.trouble = ""; s.notices = s.notices.filter((n) => n.id !== TROUBLE_NOTICE); s.emit({ type: "notices", notices: [...s.notices] }); }
      this.stopAutoRetry(s, true);
    } else if (next === "idle") {
      s.mainPromptWait = false;
      if (prev !== "idle") {
        s.activity = null; s.compactFrom = null; this.progressed(s, null); this.writes(s, null);
        this.retries(s, null);
        if (s.trouble) { s.trouble = ""; s.notices = s.notices.filter((n) => n.id !== TROUBLE_NOTICE); s.emit({ type: "notices", notices: [...s.notices] }); }
      }
      this.retryAgyRatingSkip(s);
    } else if (next === "working") {
      s.mainPromptWait = false;
      s.agyRatingSeen = false;
      s.agyRatingWait = false;
      s.agyRatingSkipTries = 0;
      s.agyRatingSkipAt = 0;
      this.clearAgyRatingTimer(s);
      if (prev !== "working") {
        // If a previous agy turn ended cleanly and was waiting on its second error look, settle that look BEFORE
        // incrementing `s.turnSeq` (and before `cancelAutoRetry` releases `agyHolding`), so settling records the
        // previous turn's seq (not the new turn's), starts with a fresh retry budget, and clears stale `agyLook`.
        if (s.agyLook) { clearTimeout(s.agyLook); s.agyLook = null; }
        if ((s.agyPendingOk || s.agyPendingFailed || s.agyHolding) && s.agentSessionId && this.opts.agyError) {
          const e = this.opts.agyError(s.agentSessionId);
          const hadOk = s.agyPendingOk;
          s.agyPendingOk = false;
          s.agyPendingFailed = false;
          s.agyPendingMail = false;
          // Held since its end, given nothing meanwhile, and no retry of it comes now (review #4515).
          if (s.agyHolding) this.over(s);
          s.agyHolding = false;
          if (e && e.at > Math.max(s.createdAt, s.agyErrorAt)) {
            s.agyErrorAt = e.at;
            this.persist(s);
            if (s.agyTurnStartAt !== null && e.at < s.agyTurnStartAt && hadOk && s.retryTicket?.phase !== "pending") this.settleRetryTicket(s, "succeeded");
            else if (s.retryTicket?.phase === "running") this.settleRetryTicket(s, "drop");
          } else if (hadOk && s.retryTicket?.phase !== "pending") {
            this.settleRetryTicket(s, "succeeded");
          }
        } else {
          s.agyPendingOk = false;
          s.agyPendingFailed = false;
          s.agyPendingMail = false;
          s.agyHolding = false;
        }
        s.turnSeq += 1;
        if (s.run === "unseen") s.run = s.heardTurnSeq = s.turnSeq;
        if (s.retryTicket?.phase === "awaiting-start") {
          if (s.retryTicket.startTimer) { clearTimeout(s.retryTicket.startTimer); s.retryTicket.startTimer = null; }
          s.retryTicket.phase = "running";
        }
        this.cancelAutoRetry(s, false);
        s.codexTurnStartError = s.harness === "codex" && !s.acp ? codexErrorOnScreen(screenAllRows(s.term)) : null;
        s.agyTurnEndInputSeq = null;
        s.agyTurnActive = false;
        if (s.harness === "agy") s.agyTurnStartAt = this.o.now();
      }
    }
    this.syncStatus(s);
  }

  /** Main session itself began waiting on a prompt/card: claims an `awaiting-start` retry ticket, cancels a pending
   *  retry, and recomputes displayed `s.status`. NEVER called for sub-agent waits (review #2870, lead #2878). */
  private mainWaitingStarted(s: Session): void {
    if (s.mainStatus === "exited") return;
    if (s.retryTicket?.phase === "awaiting-start") {
      if (s.retryTicket.startTimer) { clearTimeout(s.retryTicket.startTimer); s.retryTicket.startTimer = null; }
      s.retryTicket.claimPrompt = false;
      s.retryTicket.phase = "running";
    }
    this.cancelAutoRetry(s, true);
    this.syncStatus(s);
  }

  /** Recomputes displayed `s.status` from `s.mainStatus` + `stillWaiting(s)` and emits status/side-effects on change. */
  private syncStatus(s: Session): void {
    const next: TerminalStatus = s.mainStatus === "exited" ? "exited" : this.stillWaiting(s) ? "waiting" : s.mainStatus;
    if (s.status === next) return;
    s.status = next;
    s.statusSince = this.o.now();
    // A program that ended asks nothing: the list its screen still shows (the folder question, answered "No") is gone.
    if (next === "exited" && s.choices) { s.choices = null; s.emit({ type: "choices", choices: null }); }
    if (next === "exited" && s.notices.some((n) => n.id === SETUP_NOTICE)) {
      s.notices = s.notices.filter((n) => n.id !== SETUP_NOTICE);
      s.emit({ type: "notices", notices: [...s.notices] });
    }
    if (next === "idle" || next === "exited") this.clearRelay(s, true);
    else if (next === "waiting") this.clearRelay(s, false);
    else if (next === "working") this.relayLooks(s);
    s.emit({ type: "status", status: next });
    if (next === "idle" || next === "working") this.said(s);
    this.sentRests(s);
    this.suggests(s);
    this.doing(s);
    this.titleRestLooks(s);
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

  /** Clears sub-agents that are not currently waiting on a permission card or prompt; waiting background sub-agents
   *  stay listed until answered or stopped (review #2883). */
  private clearIdleSubagents(s: Session): void {
    const waiting = new Set<string>(s.subagentWaits);
    for (const p of s.pending.values()) if (p.agentId) waiting.add(p.agentId);
    for (const id of [...s.subagents.keys()]) {
      if (!waiting.has(id)) s.subagents.delete(id);
    }
    s.launches = [];
  }

  /** Terminal ended (or non-hook harness reset): drop all sub-agents and waits. */
  private noSubagents(s: Session): void {
    s.subagents.clear();
    s.subagentWaits.clear();
    s.launches = [];
  }

  /** The screen as a newly attached one needs it. The serializer restores mouse tracking but not how it reports, nor
   *  whether the cursor is hidden (both added back; the cursor said either way — a screen reused for another terminal
   *  keeps it hidden through its own reset, review #3771):
   *  SGR (1006, which Claude Code turns on) is added back, or a desktop screen would send the wheel and clicks in the
   *  old byte form, which the page does not forward and the program does not read. */
  private snapshot(s: Session): TerminalEvent {
    // With the kitty keyboard protocol's flags too (a native screen encodes its keys by them; others ignore it).
    const kitty = s.kitty.at(-1) ?? 0;
    const data = s.ser.serialize({ scrollback: this.o.snapshotScrollback }) + (s.sgrMouse ? "\x1b[?1006h" : "") + (s.cursorHidden ? "\x1b[?25l" : "\x1b[?25h") + (kitty ? `\x1b[>${kitty}u` : "");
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

  /** Validated background-running recovery target for an exited Claude Code resume terminal, or null. */
  bgRunningOf(id: string): { readonly bgId: string; readonly sessionId: string; readonly stopped: boolean } | null {
    const s = this.sessions.get(id);
    if (!s || s.status !== "exited" || !s.bgRunningId || !s.resumedFrom) return null;
    if (!s.notices.some((n) => n.id === BG_RUNNING_NOTICE)) return null;
    return { bgId: s.bgRunningId, sessionId: s.resumedFrom, stopped: s.bgStopped };
  }

  /** Marks that `claude stop <bgId>` already succeeded for exited terminal `id` (#3693). */
  markBgStopped(id: string): void {
    const s = this.sessions.get(id);
    if (s) s.bgStopped = true;
  }

  /** True once a recovery-spawned terminal has emitted an explicit session/UI readiness signal (main non-compact
   *  SessionStart or AcpSession via `recoverReady`, interactive input prompt `❯`/`›`, or a choice/setup prompt),
   *  never terminal init sequences, other hooks carrying `session_id`, or `turnSeq` changes (review #3692, #3696). */
  isRecoverReady(id: string): boolean {
    const s = this.sessions.get(id);
    if (!s || s.status === "exited") return false;
    if (!s.attachedBg && s.recoverReady) return true;
    if (s.acp) return false;
    if (this.inputStatus(s) !== "missing") return true;
    const all = this.screenAll(s);
    return choicesOnScreen(all, s.term.cols, s.harness, s.agyModel) !== null || setupOnScreen(all, s.harness) !== null;
  }

  /** Marks a recovery-spawned terminal as confirmed alive so room `follow()` can observe it (#3682). */
  confirmRecover(id: string): void {
    const s = this.sessions.get(id);
    if (s) s.startingRecover = false;
  }

  /** Replaces or appends a notice by id on terminal `id` and emits the updated notices list. */
  setNotice(id: string, notice: ScreenNotice): void {
    const s = this.sessions.get(id);
    if (!s) return;
    this.putNotice(s, notice);
  }

  private putNotice(s: Session, notice: ScreenNotice): void {
    const rest = s.notices.filter((n) => n.id !== notice.id);
    s.notices = [...rest, notice].slice(-MAX_NOTICES);
    s.emit({ type: "notices", notices: [...s.notices] });
  }

  /** Its agent's program is another build now than the one it started (`TerminalInfo.outdated`). */
  private outdated(s: Session): boolean {
    if (!s.programPrint || s.status === "exited") return false;
    const now = this.opts.currentProgram?.(s.harness);
    if (!now) return false;
    const print = this.print.get(now);
    return print !== null && print !== s.programPrint;
  }

  /** Marks (or unmarks) terminal `id` to be restarted once it rests; the service does the restart. */
  markRestart(id: string, on: boolean): void {
    const s = this.sessions.get(id);
    if (!s || s.restartPending === on) return;
    s.restartPending = on;
  }

  private info(s: Session): TerminalInfo {
    return {
      id: s.id, harness: s.harness, cwd: s.cwd, workdir: s.agentCwd ?? s.cwd, model: s.model, modelNow: s.modelNow, modelBeforeFallback: s.modelBefore, modeNow: s.modeNow, suggestion: s.suggestion, meter: s.meter, sets: s.acp || DIRECT.has(s.harness) || !!s.companion?.setModel, daybreak: s.daybreak, effort: s.effort, mode: s.mode, name: this.nameOf(s), customName: s.customName !== null, title: s.title,
      status: s.status, pid: s.proc?.pid ?? null,
      cols: s.cols, rows: s.rows, createdAt: s.createdAt, lastOutputAt: s.lastOutputAt, exitCode: s.exitCode,
      agentSessionId: s.agentSessionId, resumedFrom: s.resumedFrom, forked: s.forked, ...(s.attachedBg ? { attachedBg: true as const } : {}), ...(s.startingRecover ? { startingRecover: true as const } : {}), hooks: s.hooks, ...(s.acp ? { acp: true } : {}), permissions: [...s.pending.values()].map((p) => p.ask),
      activity: s.activity, progress: s.progress, retry: s.retry, subagents: [...s.subagents.values()].map((a) => ({ ...a })), statusSince: s.statusSince, ...(this.outdated(s) ? { outdated: true as const } : {}), ...(s.restartPending && s.status !== "exited" ? { restartPending: true as const } : {}), device: s.device, sent: [...s.sent], choices: s.choices, notices: [...s.notices], profile: s.profile, sayBlocked: s.status === "idle" || s.agyRatingWait ? this.sayBlockReason(s) : null, seq: s.seq,
    };
  }
}

function same(a: string, b: string): boolean {
  const x = Buffer.from(a);
  const y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x, y);
}

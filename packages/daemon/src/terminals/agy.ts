/** Antigravity CLI in AgentSwitch's terminals (docs/terminal-v0.md §3 Antigravity; 2026-11-26, user #508).
 *
 *  Google's `agy` (1.5.17) has hooks of its own shape, in files only, and no per-process MCP configuration. What it
 *  does have per process is `--settings <JSON>`: settings.json keys "for this session only, never saved". So:
 *
 *  - **Status comes through its status line.** `statusLine: { type: "command", command, enabled }` runs a command
 *    with the session's state as one JSON object on stdin whenever that state changes, and shows what the command
 *    prints under the input. A terminal of ours names the hook program there (`hookClient.js agy`), which hands the
 *    service what it follows — `agent_state` (`idle | working | tool_use | reviewing | authenticating | initializing |
 *    error`), `tool_confirmation_pending`, the conversation's id and title, the model's name and level, how it asks
 *    (`cycle_mode`) — and prints the model's name, as the line it replaces did. The rest of the object (the account's
 *    e-mail address, its plan, its quota) never leaves the hook program. Nothing is written into the user's files.
 *    Measured 2026-11-26 in a pty: it runs at the start (`authenticating`, `initializing`, `idle`), at each change
 *    during a turn (`working` → `tool_use` with `tool_confirmation_pending: true` while it asks → `working` → `idle`),
 *    several times within a second at some of them, and not at all while nothing changes. An unknown key in
 *    `--settings` ends the program at once, so only keys it documents are sent.
 *  - **How it asks.** Since 1.5.7 it starts in `auto`. Asking each time is its `default` mode, which has no `--mode`
 *    word: `agentMode: ""` with `toolPermission: "request-review"` in the same `--settings` (seen: it then asks before
 *    a command, a numbered list the simple view reads as it is). Not asking at all is `--dangerously-skip-permissions`,
 *    under which it still calls its mode `auto`. Since 1.5.31 the status line has no `cycle_mode` at all in the mode
 *    it was started in, whichever that is (seen 2026-12-16: Shift+Tab goes from there to `accept-edits`, to `plan`,
 *    and back to none), so none is the mode it was started in.
 *  - **The folder question** is a plain list (`> Yes, I trust this folder` / `No, exit`); a yes adds the folder to
 *    `trustedWorkspaces` in its settings.json, which is where AgentSwitch's trusted folders are written before a start
 *    (trustedFolders.ts).
 *  - **The Chat Room's tools.** MCP servers are files only (`~/.gemini/config/mcp_config.json`, shared with the
 *    Antigravity app). AgentSwitch adds one entry of its own there, `agentswitch`, as Grok's table is one of ours in
 *    its config.toml: the Chatroom Kit's server under the service's node, with `--quiet-outside` (roomKitClient.ts) —
 *    in a terminal of ours it speaks for that terminal (agy hands its own environment to the servers it starts:
 *    seen), and anywhere else it is a server with no tools.
 *    `AGENTSWITCH_AGY_MCP=0` keeps AgentSwitch from writing it. */

import { existsSync, mkdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { rootSpellings, type ProtectedPaths } from "../core/protected.js";
import type { PermissionMode } from "./host.js";
import type { InputState, ScreenRow } from "./screenDetect.js";

export { AGY_HOME_VAR, agyGeminiDir, agyHome } from "../sessions/agy.js";
export type { InputState };

/** The event the hook program hands the service for each run of the status line. */
export const AGY_STATUS_EVENT = "AgyStatus";
/** The event the hook program hands the service when Antigravity's native `Stop` hook runs (`hooks.json`). */
export const AGY_STOP_EVENT = "AgyStop";
/** Top-level hook entry name written into `<geminiDir>/config/hooks.json`. */
export const AGY_HOOK_NAME = "agentswitch";
/** Terminal env vars naming the hook runner (shared with `grokHooks.ts`, never hardcoded into `hooks.json`). */
export const AGY_HOOK_NODE = "AGENTSWITCH_TERMINAL_NODE";
export const AGY_HOOK_SCRIPT = "AGENTSWITCH_TERMINAL_HOOK_SCRIPT";

/** The Stop hook command: in an AgentSwitch terminal it runs `hookClient.js agy-stop`; anywhere else (Antigravity
 *  desktop app, IDE, standalone `agy` CLI, or ACP terminals where `AGY_HOOK_NODE`/`AGY_HOOK_SCRIPT` are unset) it
 *  drains stdin and prints `{}` in pure `/bin/sh` without spawning Node. */
export const AGY_HOOK_COMMAND =
  `if [ -n "\${AGENTSWITCH_TERMINAL_ID-}" ] && [ -x "\${${AGY_HOOK_NODE}-}" ] && [ -f "\${${AGY_HOOK_SCRIPT}-}" ]; ` +
  `then exec "$${AGY_HOOK_NODE}" "$${AGY_HOOK_SCRIPT}" agy-stop; else cat >/dev/null 2>&1 || :; printf '{}'; fi`;

/** The `agentswitch` hook entry in Antigravity's `hooks.json` (`Stop` is a flat list of handler objects). */
export const agyHookEntry = (timeoutS: number): { readonly Stop: readonly { readonly type: "command"; readonly command: string; readonly timeout: number }[] } => ({
  Stop: [{ type: "command", command: AGY_HOOK_COMMAND, timeout: timeoutS }],
});

/** `--settings` for one terminal: the status line that reports to the service (`statusCommand`; none: its status is
 *  guessed from its output), asking each time where that is how the terminal was started, and (`deny`) the protected
 *  paths refused by its own rules. */
export function agySettings(mode: PermissionMode, statusCommand: string | null, deny: readonly string[] = []): Record<string, unknown> {
  return {
    ...(mode === "manual" ? { agentMode: "", toolPermission: "request-review" } : {}),
    ...(statusCommand ? { statusLine: { type: "command", command: statusCommand, enabled: true } } : {}),
    ...(deny.length ? { permissions: { deny } } : {}),
  };
}

/** How many words deep a command is looked through for a protected path (a floor: `sudo -u x sh -c "cat …"` is five). */
const AGY_COMMAND_WORDS = 10;

/** The protected paths as Antigravity's own `permissions.deny` rules (docs/terminal-v0.md §3 Antigravity): no reading
 *  the read-denied ones, no writing the protected ones, and no command one of whose words names one.
 *
 *  Its file rules take a directory and cover everything under it. Its command rules are a word-by-word prefix; with
 *  `regex:` each word is an anchored regular expression, and the rule is one `regex:` for the whole argument — so a path
 *  found in the n-th word is `command(regex:.* … .*<path>.*)` with n-1 `.*` before it (measured 2026-11-26: a path in
 *  the second word is refused by `command(regex:.* .*<path>.*)`). `AGY_COMMAND_WORDS` such rules are made for each path.
 *  A word is matched as it is found in a command: under the home from the home on (`.agentswitch/vault`, in the absolute
 *  word, the `~`/`$HOME` ones and the data volume's alike), and a path with a space by the word after its last space. */
export function agyDenyRules(prot: ProtectedPaths | undefined, home: string = ""): string[] {
  if (!prot) return [];
  const rules = new Set<string>();
  const roots = [...new Set([...prot.roots, ...(prot.readDenied ?? [])])];
  for (const root of roots) {
    for (const p of rootSpellings(root)) rules.add(`read_file(${p})`);
    const needle = regexEscape(commandNeedle(root, home));
    for (let words = 1; words <= AGY_COMMAND_WORDS; words++) {
      rules.add(`command(regex:${[...Array(words - 1).fill(".*"), `.*${needle}.*`].join(" ")})`);
    }
  }
  for (const p of prot.roots.flatMap(rootSpellings)) rules.add(`write_file(${p})`);
  return [...rules];
}

/** The word of a command that names `root`: under the home from the home on, else the part after its last space. */
function commandNeedle(root: string, home: string): string {
  const under = home && (root === home || root.startsWith(`${home}/`)) ? root.slice(home.length + 1) : root;
  const at = under.lastIndexOf(" ");
  return at >= 0 ? under.slice(at + 1) : under;
}

const regexEscape = (s: string): string => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

export type AgyState = "working" | "waiting" | "idle" | "error";

/** What a run of the status line says, as the terminals follow it. */
export type AgyStatus = {
  /** Null: nothing the terminal follows (it is signing in, starting). */
  readonly state: AgyState | null;
  /** How it asks, in the words the screens know (Claude Code's); null when it does not say. */
  readonly mode: string | null;
  readonly title: string;
  /** The model's name as its picker shows it (`Gemini 4 Hydrogen (High)`); "" before it has one. */
  readonly model: string;
  /** When the hook program read it: a later reading counts over an earlier one that arrives after it. */
  readonly at: number;
};

const text = (v: unknown): string => (typeof v === "string" ? v : "");

/** `started`: how the terminal was started — under "bypass" its `auto` is asking nothing at all, and no `cycle_mode`
 *  (1.5.31) is the mode it was started in. */
export function agyStatus(p: Readonly<Record<string, unknown>>, started: PermissionMode): AgyStatus {
  const said = text(p.agent_state);
  const asks = p.tool_confirmation_pending === true || said === "reviewing";
  const state: AgyState | null = asks ? "waiting" : said === "working" || said === "tool_use" ? "working" : said === "idle" ? "idle" : said === "error" ? "error" : null;
  const cycle = "cycle_mode" in p ? text(p.cycle_mode) : null;
  const mode = cycle === null ? (state ? (started === "bypass" ? "bypassPermissions" : started === "auto" ? "auto" : "default") : null)
    : cycle === "auto" ? (started === "bypass" ? "bypassPermissions" : "auto")
    : cycle === "plan" ? "plan" : /^accept[-_]?edits$/i.test(cycle) ? "acceptEdits" : cycle === "" || cycle === "default" ? "default" : null;
  return { state, mode, title: text(p.conversation_title).replace(/\s+/g, " ").trim(), model: text(p.model).trim(), at: typeof p.at === "number" ? p.at : 0 };
}

/** Antigravity CLI proactive feedback survey (`ProactiveFeedbackModel.View` in 1.5.31): replaces the bottom `>` input
 *  box until `0` or Esc skips it (lead #2956/#2962/#3631). */
export const AGY_RATING_TITLE = "agy 在请你打分";
export const AGY_RATING_SKIP_LABEL = "跳过";
const AGY_RATING_PROMPT = "How's the CLI experience so far? Help us improve:";
const AGY_RATING_OPTIONS = /^\s*\[1\]\s+Good\s+\[2\]\s+Fine\s+\[3\]\s+Bad\s+\[0\]\s+Skip\s*$/;
/** Maximum non-empty footer/status rows allowed under the rating options row (e.g. `└ Tip:`, `? for shortcuts`, model badge). */
const AGY_RATING_UNDER = 3;
/** An active input box or rule below the matched row means the match is conversation text, not the bottom survey. */
const AGY_INPUT_BELOW = /^\s*(?:[─━═]{3,}|>(?:\s|$))/u;
/** Compact Antigravity model + effort badge printed by `agy` or `hookClient.ts agy` (e.g. `Gemini 3.1 Pro · low`,
 *  `Gemini 4 Neon (Medium)`, `Orchestrator (Neon)`): whole-line anchored, requires a known family + version + effort
 *  suffix (or `Orchestrator (<model>)`) so ordinary prose such as `Gemini 3.1 Pro is affected.` never matches (review #3643, #3659). */
const AGY_MODEL_EFFORT = /^(?:(?:Gemini|Claude|GPT)\s+\d+(?:\.\d+)?(?:\s+[A-Za-z][A-Za-z0-9-]*){0,2}(?:\s+·\s*(?:none|low|medium|high|xhigh|max)|\s+\((?:None|Low|Medium|High|XHigh|Max)\))|Orchestrator\s+\([A-Za-z][A-Za-z0-9-]*\))$/i;
const AGY_SHORTCUTS_ROW = /^\?\s+for\s+shortcuts(?:\s{2,}(.+))?$/i;
const AGY_TIP_ROW = /^└\s+Tip:\s+\S/u;

function isAgyRatingFooterRow(trimmed: string, statusLine?: string): boolean {
  const known = statusLine?.trim() || "";
  if (known && trimmed === known) return true;
  if (AGY_TIP_ROW.test(trimmed)) return true;
  const m = AGY_SHORTCUTS_ROW.exec(trimmed);
  if (m) {
    if (!m[1]) return true;
    const right = m[1].trim();
    return (known !== "" && right === known) || AGY_MODEL_EFFORT.test(right);
  }
  return AGY_MODEL_EFFORT.test(trimmed);
}

/** True when Antigravity's bottom proactive rating prompt is currently replacing its input box. Requires BOTH the
 *  exact prompt sentence (allowing a 2-line wrap on narrow screens) AND the exact `[1] Good  [2] Fine  [3] Bad  [0] Skip`
 *  row at the bottom of the screen, with only known footer/status rows (if any) below it. */
export function agyRatingOnScreen(lines: readonly string[], statusLine?: string): boolean {
  let under = 0;
  for (let i = lines.length - 1; i >= 0 && under <= AGY_RATING_UNDER; i--) {
    const trimmed = lines[i]!.trim();
    if (!trimmed) continue;
    if (AGY_INPUT_BELOW.test(lines[i]!)) return false;
    if (AGY_RATING_OPTIONS.test(lines[i]!)) {
      const above: string[] = [];
      for (let j = i - 1; j >= 0 && above.length < 2; j--) {
        const t = lines[j]!.trim();
        if (!t) break;
        above.unshift(t);
        if (above.join(" ").replace(/\s+/g, " ") === AGY_RATING_PROMPT) return true;
      }
      return false;
    }
    if (!isAgyRatingFooterRow(trimmed, statusLine)) return false;
    under += 1;
  }
  return false;
}

/** What Antigravity shows in its empty input for the permission mode it is in, word for word (all there are in 1.5.31),
 *  drawn faint: dim, or a muted colour that is not the terminal's dim (user #4120, #5710: a seat held back as 输入框里有字
 *  with nothing typed). Spaces are left out: on a narrow screen the words are wrapped or truncated with `...` by
 *  `PromptModel.View` → `truncateToWidth`. */
const AGY_MODE_HINT_LIST: readonly string[] = [
  "Accept-edits mode: file edits auto-approved (shift+tab to cycle)",
  "Auto mode: edits & safe commands auto-approved (shift+tab to cycle)",
  "Best-of-N mode: parallel arms, /model to pick models (shift+tab to cycle)",
  "Plan mode: research & plan only (shift+tab to cycle)",
].map((hint) => hint.replace(/\s+/gu, ""));
const AGY_MODE_HINTS: ReadonlySet<string> = new Set(AGY_MODE_HINT_LIST);
/** Minimum non-space prefix length before `...`/`…` for a narrow-screen truncated mode hint (covers down to ~14 cols). */
const AGY_TRUNCATED_HINT_MIN = 8;

function isAgyModeHint(compact: string): boolean {
  if (AGY_MODE_HINTS.has(compact)) return true;
  const cut = compact.endsWith("...") ? compact.slice(0, -3) : compact.endsWith("…") ? compact.slice(0, -1) : null;
  return cut !== null && cut.length >= AGY_TRUNCATED_HINT_MIN && AGY_MODE_HINT_LIST.some((h) => h.startsWith(cut) && cut.length < h.length);
}

const AGY_MARK = /^(\s*)>(?:\s|$)/u;
/** Antigravity's bash (`!`) or code-search (`:`) prompt replacing `>` at column 0 under the box's top rule (`PromptModel.promptChevron`). */
const AGY_ALT_MARK = /^[!:](?:\s|$)/u;

/** The rule over or under the input box whose mark stands `indent` columns in: plain `─━`, or Antigravity's post-turn
 *  bottom divider with its context usage badge (`──── 12% ctx ──`, `renderContextDivider`). What is typed stands further
 *  in than the box's edge, so a line of dashes in a draft is not one. */
const AGY_CTX_RULE = /^(\s*)[─━]{3,}\s*\d{1,3}%(?:\s*ctx)?\s*[─━]{1,}\s*$/u;
const agyBoxRule = (text: string, indent: number): boolean => {
  const m = /^(\s*)(?:[─━]{4,}|[─━]{3,}\s*\d{1,3}%(?:\s*ctx)?\s*[─━]{1,})\s*$/u.exec(text);
  return !!m && m[1]!.length <= indent;
};
const isAgyCtxRule = (text: string, indent: number): boolean => {
  const m = AGY_CTX_RULE.exec(text);
  return !!m && m[1]!.length <= indent;
};

/** Full-replacement modals/surveys/cards that take over Antigravity's bottom input area (never shown below an active
 *  `PromptModel` box, #5710). Excludes bare `esc to dismiss`, which also appears on dismissible banners below an active
 *  empty prompt (#5743). */
const AGY_MODAL_FOOTER = /^\s*(?:How's the CLI experience so far\?|\[1\]\s+Good\s+\[2\]\s+Fine\b)|(?:\bPress Enter\/Esc to dismiss\b|\by\/enter confirm\b|↑\/↓ navigate\s*·\s*1-3 select)/iu;

/** Assistant response bullets/results (`● …` / `⏺ …` / `⎿ …`) that follow a historical sent `> user message` when the
 *  bottom input box is absent. Below a closed active input box, `ActiveItemsModel` (background tasks, timers/crons,
 *  subagents, swarms) and `PromptModel` (`⎿ Sending to agent...`) also draw `●`/`⎿` rows (#5743). */
const AGY_HISTORY_REPLY = /^\s*(?:[●⏺]\s+\S|⎿\s+\S)/u;

/** Rows rendered legitimately by `ActiveItemsModel` / `PromptModel` / quota notifications directly below an active
 *  input box's closing rule (#5743). */
const AGY_ACTIVE_TRAY_ROW = /^\s*(?:●\s+(?:\[\d{2}:\d{2}:\d{2}\]|Swarm\(|Connected\b|\S.*\brefilled to 100%|\S.*\b(?:running|completed|failed|cancelled)\b(?:\s*\(exit\s+\d+\))?)|⎿\s+(?:Sending to agent\.\.\.|Sends once\b)|[↑↓]\s+\d+\s+more\b)/iu;

function isEmptyAgyLetters(letters: readonly { ch: string; dim: boolean; faint: boolean }[]): boolean {
  if (letters.every((l) => l.dim)) return true;
  // Its mode's hint (full or narrow-truncated `...`), faint but for at most its first letter (where the cursor stands,
  // drawn reversed): nothing typed. The same words typed in (not faint) are a draft.
  return isAgyModeHint(letters.map((l) => l.ch).join("")) && letters.slice(1).every((l) => l.faint);
}

/** The input box's letters (no spaces), each with whether it is dim and whether it is faint (dim or muted); null when
 *  its mark is not on the screen (or replaced by `!` / `:` mode or a post-turn overlay above which only history `>` exists).
 *  The lowest row that begins with `>` is in the box, but may be a line of the draft: the box begins at the first row
 *  under the rule over it, when that is a mark too. */
function agyInputLetters(rows: readonly ScreenRow[], statusLine?: string): { ch: string; dim: boolean; faint: boolean }[] | null {
  let head = rows.length - 1;
  while (head >= 0 && !AGY_MARK.test(rows[head]!.text)) {
    // Only treat col-0 `!` / `:` under a rule as bash/search mode when that rule is not already the closing divider of
    // an active `>` input box directly above it.
    if (
      AGY_ALT_MARK.test(rows[head]!.text) &&
      head > 0 &&
      agyBoxRule(rows[head - 1]!.text, 0) &&
      !isAgyCtxRule(rows[head - 1]!.text, 0) &&
      !rows[head]!.dim[0] &&
      !(head >= 2 && AGY_MARK.test(rows[head - 2]!.text))
    ) {
      return null;
    }
    head -= 1;
  }
  if (head < 0) return null;
  for (let i = head - 1; i >= 0; i--) {
    const m = AGY_MARK.exec(rows[i]!.text);
    if (m && i > 0 && agyBoxRule(rows[i - 1]!.text, m[1]!.length)) {
      // Closed before the lowest mark: another box (a message sent before), not this one.
      if (!rows.slice(i + 1, head).some((r) => agyBoxRule(r.text, m[1]!.length))) head = i;
      break;
    }
  }
  const mark = AGY_MARK.exec(rows[head]!.text)!;
  const close = rows.findIndex((r, i) => i > head && agyBoxRule(r.text, mark[1]!.length));
  const below = rows.slice(close < 0 ? head + 1 : close + 1);
  if (below.some((r) => AGY_MODAL_FOOTER.test(r.text))) return null;
  const letters: { ch: string; dim: boolean; faint: boolean }[] = [];
  for (let i = head; i < (close < 0 ? head + 1 : close); i++) {
    const row = rows[i]!;
    for (let x = i === head ? mark[0].length : 0; x < row.text.length; x++) {
      if (row.text[x]!.trim()) letters.push({ ch: row.text[x]!, dim: Boolean(row.dim[x]), faint: Boolean(row.dim[x] || row.grey?.[x]) });
    }
  }
  if (below.some((r) => AGY_HISTORY_REPLY.test(r.text))) {
    // Unclosed `>` above assistant bullets/results is a historical sent prompt (agy draws no bottom rule on history).
    if (close < 0) return null;
    // A closed box that is empty or shows a faint mode hint can never be a historical sent prompt: any `●`/`⎿` below
    // its closing rule belongs to Antigravity's active-items tray (tasks, timers, subagents, swarms) or send notice
    // (#5743). For a closed box with non-empty text, keep it as a draft when active bottom chrome is present (ctx
    // divider, status-line footer, or recognized tray row); otherwise treat it as a historical boxed prompt above reply.
    const activeChrome =
      isEmptyAgyLetters(letters) ||
      isAgyCtxRule(rows[close]!.text, mark[1]!.length) ||
      below.some((r) => isAgyRatingFooterRow(r.text.trim(), statusLine) || AGY_ACTIVE_TRAY_ROW.test(r.text));
    if (!activeChrome) return null;
  }
  return letters;
}

/** Whether Antigravity's input (`>`) is on screen and empty, has non-dim text typed in it, or is not visible. */
export function agyInputState(rows: readonly ScreenRow[], statusLine?: string): InputState {
  // When the bottom rating prompt replaces the input box, do not scan up into prior `> user message` history as draft.
  if (agyRatingOnScreen(rows.map((r) => r.text), statusLine)) return "missing";
  const letters = agyInputLetters(rows, statusLine);
  if (!letters) return "missing";
  return isEmptyAgyLetters(letters) ? "empty" : "draft";
}

/** The first character typed in its input; null: none. A `/` there is a command, on the mark's row or under it. */
export function agyFirstTyped(rows: readonly ScreenRow[], statusLine?: string): string | null {
  return agyInputLetters(rows, statusLine)?.find((l) => !l.dim)?.ch ?? null;
}

/** Its input line is on the screen and holds nothing typed: the last row that begins with its mark (`>`), with
 *  nothing after it but dim words (in `auto` it names the mode there). */
export function agyInputEmpty(rows: readonly ScreenRow[]): boolean {
  return agyInputState(rows) === "empty";
}

// ── The Chat Room's tools ────────────────────────────────────────────────────────────────────────────────────────────

/** The entry's name in `mcp_config.json`. */
export const AGY_MCP_SERVER = "agentswitch";

/** The entry: the kit's server, which has no tools where it is started outside an AgentSwitch terminal — an `agy`
 *  started in iTerm, the Antigravity app (`--quiet-outside`, as Grok's table: grokHooks.ts `grokKitTable`). The
 *  terminal's three variables are in no file: the server has them from the environment agy hands it. */
export const agyMcpEntry = (node: string, script: string): { command: string; args: string[] } => ({ command: node, args: [script, "--quiet-outside"] });

/** AgentSwitch's entry is in `<gemini dir>/config/mcp_config.json`, written now when it was missing or read otherwise
 *  (`node`, `script`: the service's node and the kit's script, as `ensureGrokKit` takes them);
 *  everything else in the file is kept as it was (read, changed and replaced whole). False when it is not there and
 *  could not be written — no such folder (the program has never run here: this service does not make one for it), a
 *  file that does not parse (left alone), one that cannot be written — or the user turned it off
 *  (`AGENTSWITCH_AGY_MCP=0`): the terminal then starts without the room's tools. Never throws. */
export function ensureAgyMcp(geminiDir: string | null, node: string, script: string, env: NodeJS.ProcessEnv = process.env): boolean {
  if (!geminiDir || env.AGENTSWITCH_AGY_MCP === "0") return false;
  const dir = join(geminiDir, "config"), file = join(dir, "mcp_config.json");
  try {
    if (!existsSync(geminiDir)) return false;
    const before = existsSync(file) ? readFileSync(file, "utf8") : null;
    let config: Record<string, unknown> = {};
    // The program itself leaves an empty file there.
    if (before !== null && before.trim() !== "") {
      const parsed: unknown = JSON.parse(before);
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return false;
      config = parsed as Record<string, unknown>;
    }
    const had = config.mcpServers;
    if (had !== undefined && (!had || typeof had !== "object" || Array.isArray(had))) return false;
    const servers = { ...(had as Record<string, unknown> | undefined) };
    const want = agyMcpEntry(node, script);
    const now = servers[AGY_MCP_SERVER] as { command?: unknown; args?: unknown; disabled?: unknown } | undefined;
    if (now && now.command === want.command && JSON.stringify(now.args) === JSON.stringify(want.args)) return now.disabled !== true;
    // What the user set beside the command (it switched off with `agy mcp disable`) stays.
    servers[AGY_MCP_SERVER] = { ...(now && typeof now === "object" ? now : {}), ...want };
    mkdirSync(dir, { recursive: true });
    let mode = 0o600;
    try { mode = statSync(file).mode & 0o777; } catch { /* a new file */ }
    const part = `${file}.agentswitch-${process.pid}-${Date.now()}.part`;
    writeFileSync(part, `${JSON.stringify({ ...config, mcpServers: servers }, null, 2)}\n`, { mode });
    renameSync(part, file);
    return (now as { disabled?: unknown } | undefined)?.disabled !== true;
  } catch {
    return false;
  }
}

/** AgentSwitch's `Stop` hook entry is in `<gemini dir>/config/hooks.json`, written now when missing or outdated while
 *  preserving every other named hook and any user-set `enabled: false` on `agentswitch`. False when unavailable,
 *  unparseable, disabled by user, or turned off via `AGENTSWITCH_AGY_HOOKS=0`. Never throws. */
export function ensureAgyHooks(geminiDir: string | null, timeoutS: number, env: NodeJS.ProcessEnv = process.env): boolean {
  if (!geminiDir || env.AGENTSWITCH_AGY_HOOKS === "0") return false;
  const dir = join(geminiDir, "config"), file = join(dir, "hooks.json");
  try {
    if (!existsSync(geminiDir)) return false;
    const before = existsSync(file) ? readFileSync(file, "utf8") : null;
    let config: Record<string, unknown> = {};
    if (before !== null && before.trim() !== "") {
      const parsed: unknown = JSON.parse(before);
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return false;
      config = parsed as Record<string, unknown>;
    }
    const now = config[AGY_HOOK_NAME];
    if (now !== undefined && (!now || typeof now !== "object" || Array.isArray(now))) return false;
    const existing = now as { Stop?: unknown; enabled?: unknown } | undefined;
    const want = agyHookEntry(timeoutS);
    if (existing && JSON.stringify(existing.Stop) === JSON.stringify(want.Stop)) return existing.enabled !== false;
    const nextEntry = { ...(existing ?? {}), ...want };
    mkdirSync(dir, { recursive: true });
    let mode = 0o600;
    try { mode = statSync(file).mode & 0o777; } catch { /* a new file */ }
    const part = `${file}.agentswitch-${process.pid}-${Date.now()}.part`;
    writeFileSync(part, `${JSON.stringify({ ...config, [AGY_HOOK_NAME]: nextEntry }, null, 2)}\n`, { mode });
    renameSync(part, file);
    return existing?.enabled !== false;
  } catch {
    return false;
  }
}

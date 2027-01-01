/** Unified CLI screen-buffer reading & screen-state detection for AgentSwitch's terminals.
 *
 *  Consolidates every headless-xterm screen reader and CLI detector in one place so per-CLI rules (Claude Code, Codex,
 *  Antigravity, Grok, pi) are maintained together rather than scattered across `host.ts`:
 *  - Screen cell extraction (`screenRows`, `screenAllRows`, `mutedRgb`, `greyCell`)
 *  - Input-box inspection (`readInput`, `inputState`, `inputEmpty`, `readHarnessInput`)
 *  - CLI status/chrome detectors (`modeOnScreen`, `compactingOnScreen`, `codexCompactingOnScreen`, `commandRows`,
 *    `isAgentCommand`, `printedSince`, `asideOnScreen`, `workingOnScreen`, `suggestionOnScreen`, `claudeBgRunningId`)
 *  - Re-exports of specialized screen detectors (`inputLine`, `screenChoices`, `screenSetup`, `screenTrouble`, `agy`). */

import type { IBuffer, IBufferCell, IBufferLine } from "@xterm/headless";
import { AGY_RATING_SKIP_LABEL, AGY_RATING_TITLE, agyFirstTyped, agyInputEmpty, agyInputState, agyRatingOnScreen } from "./agy.js";
import type { TerminalHarness } from "./host.js";
import { inputMarkEnd } from "./inputLine.js";
import type { TerminalMeter } from "./meter.js";
import { pct } from "../sessions/usageLimits.js";
import { asksAgyRating, asksYesOrNo, choicesOnScreen, type ScreenChoices } from "./screenChoices.js";
import { setupOnScreen } from "./screenSetup.js";
import { agyLoadingOnScreen, agyRelayNotice, retryOnScreen, type ScreenRetry } from "./screenTrouble.js";

export {
  AGY_RATING_SKIP_LABEL,
  AGY_RATING_TITLE,
  agyFirstTyped,
  agyInputEmpty,
  agyInputState,
  agyLoadingOnScreen,
  agyRatingOnScreen,
  agyRelayNotice,
  asksAgyRating,
  asksYesOrNo,
  choicesOnScreen,
  inputMarkEnd,
  retryOnScreen,
  setupOnScreen,
  type ScreenChoices,
  type ScreenRetry,
};

/** Input-line state read off a terminal screen without capturing or returning any typed text. */
export type InputState = "empty" | "draft" | "missing";

/** Minimal xterm-like surface needed to read screen rows. */
export type ScreenBufferSource = {
  readonly rows: number;
  readonly cols: number;
  readonly buffer: { readonly active: IBuffer };
};

/** One row of a screen for input/suggestion reading: its text, and per-character dim / muted-grey attributes. */
export type ScreenRow = {
  readonly text: string;
  readonly dim: readonly boolean[];
  /** Which of its characters are drawn in a faint/muted colour (palette grey, 256-colour cube, or RGB): an agent's
   *  hint in its empty input may be muted without being SGR dim (Antigravity 1.5.31, user #4120, #5710). */
  readonly grey?: readonly boolean[];
};

/** Muted grey or low-chroma theme placeholder colour: neither near-black light-theme ink (`max < 55`) nor near-white
 *  dark-theme ink (`max > 210` / `min > 190`), allowing tinted Antigravity themes (Winter, Tokyo Night, Solarized) whose
 *  placeholder RGB has a blue/green cast (user #5710). */
export function mutedRgb(r: number, g: number, b: number): boolean {
  const max = Math.max(r, g, b), min = Math.min(r, g, b), diff = max - min;
  if (max < 55 || max > 210 || min > 190) return false;
  return diff <= 24 || (diff <= 80 && diff * 2 <= max);
}

/** A cell drawn in a faint/muted colour: bright black, mid-tone palette grey (236–250), or a 256-colour cube / RGB
 *  colour passing `mutedRgb`. */
export function greyCell(cell: IBufferCell): boolean {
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

/** One row's text, its trailing blanks cut, and per-character dim/grey flags. */
function lineRow(line: IBufferLine, cols: number): ScreenRow {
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

/** The last `count` non-empty rows of a screen, each with which of its characters are dim/grey. */
export function screenRows(term: ScreenBufferSource, count = 10): ScreenRow[] {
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

/** The physical top `count` visible rows of the screen (non-empty lines only; never scans past row `count`, so
 *  body text below a blank top region can never spoof Grok's top header context bar, #8246). */
export function screenTopRows(term: ScreenBufferSource, count = 4): string[] {
  const buffer = term.buffer.active;
  const out: string[] = [];
  const end = Math.min(buffer.baseY + term.rows, buffer.baseY + Math.max(0, count));
  for (let y = buffer.baseY; y < end; y++) {
    const line = buffer.getLine(y);
    if (!line) continue;
    const text = lineRow(line, term.cols).text;
    if (text) out.push(text);
  }
  return out;
}

/** The screen as it stands, blank rows included (none after the last): what `codexErrorOnScreen` reads, row for row
 *  as the screen's text, with each row's dim characters, so an old message's dim `›` is not taken for the input. */
export function screenAllRows(term: ScreenBufferSource): ScreenRow[] {
  const buffer = term.buffer.active;
  const out: ScreenRow[] = [];
  for (let y = buffer.baseY; y < buffer.baseY + term.rows; y++) {
    const line = buffer.getLine(y);
    out.push(line ? lineRow(line, term.cols) : { text: "", dim: [] });
  }
  while (out.length && !out[out.length - 1]!.text) out.pop();
  return out;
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

/** Claude Code's own line while it compacts its context, as its screen draws it: at the row's start one of the
 *  glyphs its spinner turns through, the words, and soon a clock — `✻ Compacting conversation… (1m 5s · ↓ 3.3k tokens)`
 *  (seen on 2.1.292, scripts/claude_compact_probe.ts). */
export function compactingOnScreen(lines: readonly string[]): boolean {
  return lines.some((line) => /^[·✢✳✶✻✽*]\s+Compacting conversation(?:…|\.{3})?(?:\s+\([^)]*\)?)?\s*$/u.test(line));
}

/** Codex's line while it compacts: its working line with other words, `• Compacting context (12s • esc to interrupt)`
 *  over `└ Making room to continue.` (0.169). */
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

/** The first character typed in `row`, from column `from`; null: none. Typed: not dim, not space, and not a side of
 *  the box the input is drawn in — `boxed` read off the mark's line, not this row's: with no sides, a `|` typed on a
 *  continued line is text (review #3975, #3982). */
function firstTyped(row: ScreenRow, from: number, boxed: boolean): string | null {
  for (let x = from; x < row.text.length; x++) {
    const c = row.text[x]!;
    if (c.trim() && !row.dim[x] && !(boxed && /[│|]/u.test(c))) return c;
  }
  return null;
}

/** Whether an active non-dim `!` shell input mark is visible on screen (so even while working, poke must not send Esc). */
export function shellOnScreen(rows: readonly ScreenRow[]): boolean {
  for (let i = rows.length - 1; i >= 0; i--) {
    const row = rows[i]!;
    const shell = SHELL_MARK.exec(row.text);
    if (shell && !row.dim[shell[0].length - 1]) return true;
    const from = inputMarkEnd(row.text, row.dim);
    if (from < 0) continue;
    for (let j = i - 1; j >= 0; j--) {
      const above = rows[j]!;
      if (INPUT_RULE.test(above.text)) break;
      const sh = SHELL_MARK.exec(above.text);
      if (sh && !above.dim[sh[0].length - 1]) return true;
    }
    return false;
  }
  return false;
}

/** Whether the agent's input line (`›` / `❯` / `»`, `inputMarkEnd`) is on screen and empty, has non-dim text typed in
 *  it, or is not visible. Codex's earlier messages above it, with their dim `›`, are not taken for it. */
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

/** Harness-dispatched input-box inspection (single entry point for `TerminalHost` and tests). */
export function readHarnessInput(harness: TerminalHarness, rows: readonly ScreenRow[], statusLine?: string): { readonly state: InputState; readonly first: string | null } {
  if (harness === "agy") {
    const state = agyInputState(rows, statusLine);
    return { state, first: state === "draft" ? agyFirstTyped(rows, statusLine) : null };
  }
  return readInput(rows);
}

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

/** Claude Code's own rows while it works or just after: its spinner line and the tip under it. */
const SPINNER_ROW = /^[·✢✳✶✻✽*]\s+\S/u;
const TIP_ROW = /^\s*(?:⎿\s*)?Tip:\s/u;
/** pi's own rows (read off pi 1.6.1, 2026-12-07, user #940). */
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

/** A `/btw` side question's answer as Claude Code draws it: over the bottom of its screen while it works — a rule of
 *  `▔`, the question as it was asked (`  /btw …`), the answer indented under it, and, once it is all there, a line
 *  naming the keys (`c to copy · f to fork · Esc to close`). */
export type AsideAnswer = { readonly answer: string; readonly complete: boolean; readonly working: boolean };

const ASIDE_RULE = /^\s*▔{10,}\s*$/u;
const ASIDE_ASK = /^\s{0,4}\/btw\b/u;
const ASIDE_KEYS = /\bEsc to close\b|\bc to copy\b/u;
const ASIDE_INDENT = /^\s*/u;
const ASIDE_WORKING = /^\s*[✳✶✷✸✹✺✻✼✽✢✣✤✥·*•]\s+\S.*…\s*$/u;
const CJK = /[⺀-鿿豈-﫿　-〿＀-￯]/u;

/** The side question's panel on the screen, if it shows one: its answer lines, dedented, a paragraph a line. */
export function asideOnScreen(lines: readonly string[]): AsideAnswer | null {
  let rule = -1;
  for (let i = lines.length - 1; i >= 0; i--) if (ASIDE_RULE.test(lines[i]!)) { rule = i; break; }
  if (rule < 0) return null;
  let ask = -1;
  for (let i = rule + 1; i < Math.min(lines.length, rule + 4); i++) if (ASIDE_ASK.test(lines[i]!)) { ask = i; break; }
  if (ask < 0) return null;
  let from = ask + 1;
  while (from < lines.length && lines[from]!.trim()) from += 1;
  const text: string[] = [];
  let complete = false, working = false;
  for (let i = from; i < lines.length; i++) {
    const line = lines[i]!;
    if (!line.trim()) { text.push(""); continue; }
    if (ASIDE_INDENT.exec(line)![0].length >= 4) {
      if (ASIDE_WORKING.test(line)) { working = true; continue; }
      text.push(line);
      continue;
    }
    if (ASIDE_KEYS.test(line)) complete = true;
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

/** How far a turn has come, as the agent's own screen counts it: the tokens that have come from the model (`down`) or
 *  gone to it (`up`). */
export type TurnProgress = { readonly tokens: number; readonly way: "down" | "up" };

/** Claude Code's line while it works, as its screen draws it (`✻ Pondering… (1m 5s · ↓ 3.3k tokens · esc to interrupt)`). */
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

/** Grok's working status row (1.0.77/1.0.92: `◆ Remove probe-file.txt… 1.5s   10s ⇣24.0k [↓][stop]`;
 *  1.0.122: braille spinner or `◆`, elapsed time and a single `[stop]`, `#8265`/`#8268`). */
export function grokWorkingOnScreen(lines: readonly string[]): TurnProgress | null {
  for (let i = lines.length - 1; i >= 0; i--) {
    const row = lines[i]!;
    const m = /^\s*◆\s+\S.*?\s([↑↓⇡⇣])\s*(\d+(?:\.\d+)?)\s*([kKmM])?\s+\[↓\]\[stop\]\s*$/u.exec(row)
      ?? /^\s*[◆⠁-⣿]\s+\S.*?\s\d+(?:\.\d+)?s\s+([↑↓⇡⇣])\s*(\d+(?:\.\d+)?)\s*([kKmM])?\s+\[stop\]\s*$/u.exec(row);
    if (!m) continue;
    const scale = m[3] ? (m[3].toLowerCase() === "k" ? 1_000 : 1_000_000) : 1;
    const tokens = Math.round(Number(m[2]) * scale);
    if (!Number.isFinite(tokens) || tokens <= 0) continue;
    return { tokens, way: m[1] === "↑" || m[1] === "⇡" ? "up" : "down" };
  }
  return null;
}

/** Grok's top header context meter (measured on Grok Build 1.0.77: `<cwd>   24K / 256K │ [Dashboard]`). Only inspects
 *  the top few rows passed in (`screenTopRows`) so chat body text never triggers false readings. */
export function grokMeterOnScreen(lines: readonly string[], at: number = Date.now()): TerminalMeter | null {
  const limit = Math.min(lines.length, 4);
  const parseQty = (raw: string, unit?: string): number => {
    const n = Number(raw);
    if (!Number.isFinite(n) || n < 0) return -1;
    if (!unit) return n;
    return unit.toLowerCase() === "m" ? n * 1_000_000 : n * 1_000;
  };
  for (let i = 0; i < limit; i++) {
    const m = /(?:^|\s)(\d+(?:\.\d+)?)\s*([kKmM])?\s*\/\s*(\d+(?:\.\d+)?)\s*([kKmM])?\s*[│|]\s*\[Dashboard\]\s*$/u.exec(lines[i]!);
    if (!m) continue;
    const used = parseQty(m[1]!, m[2]);
    const window = parseQty(m[3]!, m[4]);
    if (used < 0 || window <= 0) continue;
    const percent = pct((used / window) * 100);
    return { context: { percent, used: Math.round(used), window: Math.round(window) }, limits: [], at };
  }
  return null;
}

/** Claude Code's prompt suggestion, read off the last rows of its screen (`❯ ⟦add both⟧`, dim letters only). */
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

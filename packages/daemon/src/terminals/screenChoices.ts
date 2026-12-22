/** A list the agent draws on its own screen and waits on — Codex's `/model` (its models, then how hard each thinks),
 *  Claude Code's or Codex's question whether to trust a folder, any menu of theirs: rows, one of them marked as where
 *  the selection stands. A screen that shows the record offers the same rows; taking one moves the selection there with
 *  the arrow keys and enters it, as in the terminal (docs/simple-view-v0.md §5.11; 2026-10-08, user: /model直接在简略
 *  视图里出一个列表让我可以点就行了，逻辑和和在cli一致).
 *
 *  Two shapes are read. Numbered rows (`› 1. Trust and continue` / `  2. Quit`), as before. And rows without numbers
 *  (`❯ No, exit` / `  Yes, I trust this folder`), which is how Claude Code 2.1.299 asks about a folder: these are a
 *  list only with the line under them that says how to take one (`Enter to confirm · Esc to cancel`), since a mark and
 *  a few words is also what a prompt with something typed after it looks like (2026-11-10, user: 第一次进入某个文件夹
 *  的需要选是否信任文件夹，这个时候简略模式无法正常显示; seen with scripts/trust_prompt_probe.ts).
 *
 *  Grok draws two more (2026-11-11, seen with Grok 1.0.77 in a pty; read only off a Grok terminal's screen). What it
 *  asks before it uses a tool: rows with a number and a round mark, the filled one where the selection stands
 *  (`3 (●) Yes, proceed`), in a block with a bar down its left side; the arrow keys move it and Enter takes it, as in
 *  the other lists. And its question whether to trust a folder: two rows with the key that takes each at their end
 *  (`Yes, proceed    y` / `No, quit    n`), nothing marked — Enter takes the first. Such a row carries its `key`.
 *  Since 1.0.92 the first list changed (2026-11-26, seen in a pty): the always-approve row stands last and has no
 *  number (`    (○) Yes, and don't ask again for anything (always-approve mode)`), and the numbered rows keep their
 *  numbers around it, so the numbers skip one (`1 (○) Always allow: …`, then `3 (●) Yes, proceed`, 4, 5).
 *
 *  Antigravity CLI's lists are the two common shapes (2026-11-26, seen with agy 1.5.17 in a pty): what it asks before a
 *  tool is numbered rows with `>` before the selected one (`> 1. Yes, run command`), its folder question two plain
 *  rows (`> Yes, I trust this folder` / `  No, exit`). Only the line under them is its own: `↑/↓ Navigate · …`, which
 *  for the first names no Enter at all (`↑/↓ Navigate · tab Amend · ctrl+g edit/expand command`) — taken as the hint on
 *  an Antigravity terminal's screen. The same line stands under what it completes while a command is typed (`> /model
 *  …`, `  /mcp …`): rows that all begin with `/` are that, and no question. And its status line stands under that
 *  line, at the screen's very end (in a terminal of ours the model's name, terminals/agy.ts): passed over. Its `/model`
 *  (1.5.31, 2026-12-16, user #2548: 打个/model过去之后啥反应都没有) is plain rows of models, `> Gemini 3.1 Pro
 *  (current · 512K)` where the selection stands, and between them and the hint how hard the selected one thinks — an
 *  `Effort ◂ ◉──○ ▸` slider moved with ←/→, its levels under it, a line about the level: no row to take, left out.
 *  Its rows say more after a wide gap (`(current · 512K)`): that is a row's detail, as in a numbered list.
 *
 *  `title` is what is asked: the paragraph above the rows that asks something, else the nearest. `text` is everything
 *  the screen says above the rows, when that is more than the title — a folder's question is several paragraphs, and
 *  the last line of one of them (`decision will be saved.`) said nothing. */
import { AGY_RATING_SKIP_LABEL, AGY_RATING_TITLE, agyRatingOnScreen } from "./agy.js";

export type ScreenChoices = {
  readonly title: string;
  /** `key`: the key that takes this row at once, in a list taken by keys instead of a selection (Grok's folder question). */
  readonly options: readonly { readonly label: string; readonly detail?: string; readonly key?: string }[];
  /** Where the selection stands: the row Enter takes. */
  readonly selected: number;
  /** All that stands above the rows, a paragraph a line; absent when the title is all of it. */
  readonly text?: string;
  /** Opened by the person at its screen (`/model` typed, the list came up right after): it waits on nobody else, so it
   *  is no call for the user's hand — not 等你处理, no Live Activity, no push (user #2547). Set by the terminal host. */
  readonly own?: true;
};

/** The list asks whether to trust a folder (Claude Code's, Codex's, Antigravity's, Grok's question at a folder's start):
 *  the agent's own question, never one the person opened. */
export function asksTrust(asked: ScreenChoices): boolean {
  return /\btrust\b/i.test(`${asked.title} ${asked.text ?? ""}`);
}

/** The list asks yes or no: whether to use a tool (Claude Code's `Yes` / `No, and tell Claude what to do differently`,
 *  Codex's, Grok's `Yes, proceed` / `No, reject`, Antigravity's `Yes, run command` / `No, cancel`) or whether to trust
 *  a folder. The agent's own question, never one the person opened, however soon after a command of theirs it comes
 *  up (review #2604, #2630). */
export function asksYesOrNo(asked: ScreenChoices): boolean {
  return asksTrust(asked) || (asked.options.some((o) => /^yes\b/i.test(o.label)) && asked.options.some((o) => /^no\b/i.test(o.label)));
}

/** True when `asked` is Antigravity CLI's proactive rating prompt (single Skip action via key `0`): never `own`. */
export function asksAgyRating(asked: ScreenChoices): boolean {
  return asked.title === AGY_RATING_TITLE && asked.options.length === 1 && asked.options[0]?.label === AGY_RATING_SKIP_LABEL && asked.options[0]?.key === "0";
}

const CHOICE_ROW = /^\s*(?:[│|]\s*)?(?:([›❯>▶])\s+)?(\d{1,2})[.)]\s+(\S.*?)\s*(?:[│|]\s*)?$/u;
/** A row of a list without numbers: its mark, or the room of one, then its words. */
const PLAIN_ROW = /^(\s*(?:[│|]\s*)?)(?:([›❯>▶])(\s+)|(\s+))(\S.*?)\s*(?:[│|]\s*)?$/u;
/** The line under a list that says how to take a row of it. */
const TAKE_HINT = /\benter\b.*\b(select|confirm|continue|choose|submit)|\besc\b.*\b(back|cancel|quit|exit)/i;
/** The same line as Antigravity CLI writes it, whatever keys it goes on to name. */
const AGY_HINT = /↑\/↓\s*Navigate\b/iu;
/** A rule, or an edge of a box: nothing but line-drawing. */
const RULE_ROW = /^[\s─━═╭╮╰╯┌┐└┘├┤│|]*[─━═]{3,}[\s─━═╭╮╰╯┌┐└┘├┤│|]*$/u;
/** A row of the conversation, not of the question: an agent's bullet, a prompt mark, a spinner. */
const TALK_ROW = /^\s*(?:[│|]\s*)?[•⏺●›❯>⎿└·✢✳✶✻✽]\s/u;
/** Something the agent said or did: its bullet. Between a list's rows and a hint, the rows were a message. */
const SAID_ROW = /^\s*(?:[│|]\s*)?[•⏺●]\s/u;
/** How many rows under a list its hint is looked for in: the rest of a wrapped row, a field for notes. */
const MAX_UNDER = 10;
const MAX_CHOICES = 40;
const MAX_TITLE = 300;
const MAX_TEXT = 1500;
/** How far above the rows the question is looked for: rows between the two, then rows of it. */
const MAX_GAP = 3;
const MAX_ABOVE = 16;
/** A line ends this near the screen's edge when the next word did not fit (agents leave a margin). */
const WRAP_SLACK = 6;

const edges = (l: string): string => l.replace(/^[\s│|╭╰─]+|[\s│|╮╯─]+$/gu, "").trim();

/** The list on the screen's last rows, if it shows one. `lines` are the screen's rows top to bottom, blank ones
 *  included or not; `cols` its width, for telling a wrapped line from one that ends (else the widest row's);
 *  `harness` the agent whose screen it is, for the shapes only one of them draws (Grok's) and the hint only one of
 *  them writes (Antigravity's). */
export function choicesOnScreen(all: readonly string[], cols?: number, harness?: string, statusLine?: string): ScreenChoices | null {
  if (harness === "agy" && agyRatingOnScreen(all, statusLine)) {
    return { title: AGY_RATING_TITLE, options: [{ label: AGY_RATING_SKIP_LABEL, key: "0" }], selected: 0 };
  }
  const picker = harness === "agy" ? withoutEffort(aboveStatusLine(all)) : null;
  const lines = picker ? picker.lines : all;
  const width = cols ?? Math.max(0, ...lines.map((l) => l.trimEnd().length));
  const own = harness === "grok" ? radio(lines) ?? keyed(lines, width) : harness === "pi" ? piList(lines, width) : null;
  const hint = harness === "agy" ? AGY_HINT : TAKE_HINT;
  // Antigravity's `/model` narrowed by its search to one model is a list still (review #2607).
  const found = own ?? numbered(lines, hint) ?? plain(lines, hint, picker?.models ? 1 : 2);
  if (!found) return null;
  // What Antigravity completes under its input while a command is typed is no question.
  if (harness === "agy" && found.options.every((o) => o.label.startsWith("/"))) return null;
  const { title, text } = found.asked ?? asked(lines, found.first, width);
  const options = harness === "agy" ? found.options.map(detailed) : found.options;
  return { title, options, selected: found.selected, ...(text && text !== title ? { text } : {}) };
}

/** A row's words up to a wide gap, and what follows it as its detail (`Gemini 3.1 Pro    (current · 512K)`). */
function detailed(o: ScreenChoices["options"][number]): ScreenChoices["options"][number] {
  if (o.detail !== undefined || o.key !== undefined) return o;
  const [label, ...rest] = o.label.split(/\s{2,}/);
  const detail = rest.join(" ").trim();
  return detail ? { label: label!.trim(), detail: detail.slice(0, 300) } : o;
}

/** The slider of Antigravity's `/model`: how hard the selected model thinks. */
const AGY_EFFORT = /^\s*Effort\s+◂/u;
/** How many rows the slider and what it says may take above the hint: on a narrow screen its levels and the line about
 *  the level are broken over several (review #2607). */
const AGY_EFFORT_ROWS = 12;

/** The field over the models of Antigravity's `/model` that narrows them as you type: it asks nothing. */
const AGY_SEARCH = /^\s*Search:(?:\s|$)/u;
/** The heading of Antigravity's `/model`, a row or two over its search field. */
const AGY_MODELS = /^\s*Switch\s+Model\s*$/u;
/** How far over the hint its search field may stand: its models and the rows of a narrow screen. */
const AGY_PICKER_ROWS = 80;

/** An Antigravity screen without the slider between a list and its hint (its `/model`), so that the rows stand right
 *  above the hint as in its other lists, and without the search field over them, so that what is asked is its heading
 *  (`Switch Model`). `models`: it was its `/model` — known by the slider, or, should a model with no levels draw none,
 *  by its heading over its search field (review #2633). */
function withoutEffort(lines: readonly string[]): { readonly lines: readonly string[]; readonly models: boolean } {
  let hint = lines.length - 1;
  while (hint >= 0 && !lines[hint]!.trim()) hint -= 1;
  if (hint < 0 || !AGY_HINT.test(lines[hint]!)) return { lines, models: false };
  for (let i = hint - 1; i >= 0 && hint - i <= AGY_EFFORT_ROWS; i--) {
    if (AGY_EFFORT.test(lines[i]!)) return { lines: [...lines.slice(0, i), ...lines.slice(hint)].filter((l) => !AGY_SEARCH.test(l)), models: true };
  }
  // The search field nearest over the hint, under its own heading: not one of a list left higher up (review #2678).
  for (let i = hint - 1; i >= 0 && hint - i <= AGY_PICKER_ROWS && !AGY_HINT.test(lines[i]!); i--) {
    if (!AGY_SEARCH.test(lines[i]!)) continue;
    if (!lines.slice(Math.max(0, i - 3), i).some((h) => AGY_MODELS.test(h))) break;
    return { lines: lines.filter((_, j) => j !== i), models: true };
  }
  return { lines, models: false };
}

/** How many rows Antigravity's status line may take under a list's hint. */
const AGY_STATUS_ROWS = 2;

/** An Antigravity screen without its status line, where a list's hint stands right above it. */
function aboveStatusLine(lines: readonly string[]): readonly string[] {
  let under = 0;
  for (let i = lines.length - 1; i >= 0 && under <= AGY_STATUS_ROWS; i--) {
    if (!lines[i]!.trim()) continue;
    if (AGY_HINT.test(lines[i]!)) return under ? lines.slice(0, i + 1) : lines;
    under += 1;
  }
  return lines;
}

/** `asked`: what stands above the rows, where the shape reads it itself. */
type Found = { readonly first: number; readonly options: ScreenChoices["options"]; readonly selected: number; readonly asked?: { readonly title: string; readonly text: string } };

/** A row of what Grok asks before a tool: the bar of its block, a number (not every row has one since 1.0.92), a round
 *  mark, the words. */
const RADIO_ROW = /^\s*(?:[┃│|]\s*)?(?:(\d{1,2})\s+)?\(([○●◯◉])\)\s+(\S.*?)\s*$/u;
/** A row of the block above them. */
const BLOCK_ROW = /^\s*┃/u;
/** How far up from the screen's end such a list is looked for: it is what the screen waits on, with the line that
 *  names its keys under it. */
const RADIO_FROM_END = 6;

/** Grok's question before a tool: rows each with a round mark, exactly one filled, the numbered ones in growing order
 *  (1.0.92 leaves a number out where the always-approve row would be, rather than renumbering, and that row has no
 *  number at all — it is always the last). Above them in the same block, what it is about to do and on what (and a
 *  line naming a key, which says nothing of it). */
function radio(all: readonly string[]): Found | null {
  let end = all.length - 1, below = 0;
  while (end >= 0 && !RADIO_ROW.test(all[end]!)) { if (all[end]!.trim()) below += 1; end -= 1; }
  if (end < 0 || below > RADIO_FROM_END) return null;
  const rows: { n: number | null; on: boolean; text: string }[] = [];
  let first = end;
  for (let i = end; i >= 0 && rows.length <= MAX_CHOICES; i--) {
    const m = RADIO_ROW.exec(all[i]!);
    if (!m) break;
    rows.unshift({ n: m[1] === undefined ? null : Number(m[1]), on: m[2] === "●" || m[2] === "◉", text: m[3]! });
    first = i;
  }
  if (rows.length < 2 || rows.length > MAX_CHOICES || rows.filter((r) => r.on).length !== 1) return null;
  // The row without a number only as the last of them; the numbered rows in growing order, gaps allowed, at least two
  // of them (a mark and a few words without them is some other card).
  const last = rows.length - 1;
  if (rows.some((r, i) => r.n === null && i !== last)) return null;
  const numbers = rows.flatMap((r) => (r.n === null ? [] : [r.n]));
  if (numbers.length < 2 || numbers.some((n, i) => i > 0 && n <= numbers[i - 1]!)) return null;
  const above: string[] = [];
  for (let i = first - 1; i >= 0 && first - i <= MAX_ABOVE && BLOCK_ROW.test(all[i]!); i--) {
    const said = all[i]!.replace(/^\s*┃\s*/u, "").replace(/^[›❯>│|]\s*/u, "").trim();
    if (said && !/^←/u.test(said)) above.unshift(said);
  }
  return {
    first, options: rows.map((r) => ({ label: r.text.trim().slice(0, 200) })), selected: rows.findIndex((r) => r.on),
    asked: { title: (above[0] ?? "").slice(0, MAX_TITLE), text: above.join("\n").slice(0, MAX_TEXT) },
  };
}

/** A row taken by a key: its words, room, then the key alone at its end. */
const KEYED_ROW = /^\s*(\S(?:.*?\S)?)\s{4,}([a-z])\s*$/u;
/** Rows that say something: a logo drawn in dots and blocks says nothing. */
const WORDS = /[\p{L}\p{N}]/u;
/** What may stand under such a list: the program's name in a corner. */
const KEYED_BELOW = 2;

/** Grok's question whether to trust a folder: two rows or more, one under the other, each ending in the key that takes
 *  it — the first letter of its own words (`Yes, proceed    y`, `No, quit    n`) — under a paragraph that asks. Nothing
 *  is marked; Enter takes the first. */
function keyed(all: readonly string[], width: number): Found | null {
  const lines = all.map((l) => (WORDS.test(l) ? l : ""));
  let end = lines.length - 1, below = 0;
  const row = (i: number) => {
    const m = KEYED_ROW.exec(lines[i] ?? "");
    return m && m[1]![0]!.toLowerCase() === m[2] ? { label: m[1]!, key: m[2]! } : null;
  };
  while (end >= 0 && !row(end)) { if (lines[end]!.trim()) below += 1; end -= 1; }
  if (end < 0 || below > KEYED_BELOW) return null;
  const rows: { label: string; key: string }[] = [];
  let first = end;
  for (let i = end; i >= 0 && rows.length <= MAX_CHOICES; i--) {
    const r = row(i);
    if (!r) break;
    rows.unshift(r);
    first = i;
  }
  if (rows.length < 2 || rows.length > MAX_CHOICES || new Set(rows.map((r) => r.key)).size !== rows.length) return null;
  const said = asked(lines, first, width);
  if (!/[?？]/u.test(said.title)) return null;
  return { first, options: rows.map((r) => ({ label: r.label.trim().slice(0, 200), key: r.key })), selected: 0, asked: said };
}

/** pi's selected row (1.10): its arrow; the model in use has a tick before its name. */
const PI_MARK = /^(\s*)→\s/u;
const PI_IN_USE = /^✓\s+/u;
/** How many there are, when not all are shown. */
const PI_COUNT_ROW = /^\s*\(\d+\/\d+\)\s*$/u;
/** The field over its models that narrows them: it asks nothing. */
const PI_SEARCH = /^>(?:\s|$)/u;
/** pi's footer, all that stands under an open list: the folder it is in, then its counts and what extensions say. */
const PI_FOOTER = /^\s*[~/]/u;
const PI_FOOTER_ROWS = 4;
/** The rows its line of keys takes on a narrow screen. */
const PI_HINT_ROWS = 6;

/** How many columns `text` takes: a wide letter (CJK, full-width) two. */
const WIDE = /[\u1100-\u115f\u2e80-\ua4cf\uac00-\ud7a3\uf900-\ufaff\ufe30-\ufe6f\uff00-\uff60\uffe0-\uffe6]/gu;
const cells = (text: string): number => text.length + (text.match(WIDE)?.length ?? 0);

/** A list of pi's: a question of its own or an extension's, its models. At the end of the screen a rule closes it, with
 *  nothing but the footer under that; over the rule its keys, on a narrow screen in several rows; over those, after what
 *  it may say of the selected row, the rows, one with the arrow. A row too long for the screen goes on at the arrow's
 *  column, left of the others' words (review #4258). */
function piList(lines: readonly string[], width: number): Found | null {
  const rule = lines.findLastIndex((l) => RULE_ROW.test(l));
  if (rule < 0) return null;
  const under = lines.slice(rule + 1).filter((l) => l.trim());
  if (under.length > PI_FOOTER_ROWS || (under.length && !PI_FOOTER.test(under[0]!)) || under.some((l) => PI_SEARCH.test(l.trimStart()))) return null;
  let i = rule - 1;
  while (i >= 0 && !lines[i]!.trim()) i -= 1;
  const keys = i;
  while (i >= 0 && lines[i]!.trim() && !RULE_ROW.test(lines[i]!)) i -= 1;
  if (keys - i > PI_HINT_ROWS || !TAKE_HINT.test(lines.slice(i + 1, keys + 1).map((l) => l.trim()).join(" "))) return null;
  const mark = lines.slice(0, i + 1).findLastIndex((l) => PI_MARK.test(l));
  if (mark < 0 || lines.slice(mark, i + 1).some((l) => RULE_ROW.test(l))) return null;
  const at = PI_MARK.exec(lines[mark]!)![1]!.length;
  // Where the words of its rows begin; the models' leave room for the tick.
  const words = lines[mark]!.slice(at + 1).search(/[^\s✓]/u) + at + 1;
  const begins = (l: string): boolean => PI_MARK.test(l) || l.replace("✓", " ").search(/\S/u) === words;
  const goesOn = (l: string): boolean => l.search(/\S/u) === at && !PI_MARK.test(l);
  const own = (l: string | undefined): boolean => !!l?.trim() && !RULE_ROW.test(l) && !PI_COUNT_ROW.test(l) && (begins(l) || goesOn(l));
  // A row broken over several may have an empty one in it (23 columns, review #4273): the list goes on past it.
  const past = (from: number, step: 1 | -1): number => { let n = from; while (n > 0 && n < i && !lines[n]!.trim()) n += step; return n; };
  let first = mark, last = mark;
  for (;;) {
    while (first > 0 && own(lines[first - 1])) first -= 1;
    let top = past(first - 1, -1), row = false;
    if (top < 0 || top === first - 1) break;
    const from = top;
    for (; top >= 0 && own(lines[top]); top -= 1) row ||= begins(lines[top]!);
    if (!row) break;
    first = from;
  }
  for (;;) {
    while (last < i && own(lines[last + 1])) last += 1;
    const next = past(last + 1, 1);
    if (next > i || next === last + 1 || !own(lines[next])) break;
    last = next;
  }
  const rows: { marked: boolean; text: string; room: number }[] = [];
  for (const line of lines.slice(first, last + 1)) {
    if (!line.trim()) { if (rows.length) rows[rows.length - 1]!.room = width; continue; }   // broken between words
    const marked = PI_MARK.test(line), text = line.slice(at).replace(/^→/u, "").trim(), room = width - 1 - cells(line.trimEnd());
    if (begins(line)) rows.push({ marked, text: text.replace(PI_IN_USE, ""), room });
    else if (!rows.length) return null;   // begins in the middle of a row: its top is off the screen
    else {
      // Broken inside a word only where the row was full (or had no room for the wide letter that came next) and the word
      // is one no row would hold, or between wide letters; a word that would fit was carried over whole.
      const row = rows[rows.length - 1]!, word = /\S*$/u.exec(row.text)![0] + /^\S*/u.exec(text)![0];
      const inside = row.room < cells(text[0]!) && (cells(word) > width - 2 || cells(row.text.at(-1)!) > 1 || cells(text[0]!) > 1);
      row.text += `${inside ? "" : " "}${text}`;
      row.room = room;
    }
  }
  if (rows.length > MAX_CHOICES || rows.filter((r) => r.marked).length !== 1) return null;
  const above = lines.slice(0, first).filter((l, n) => first - n > MAX_GAP || !PI_SEARCH.test(l));
  return { first, options: rows.map((r) => ({ label: r.text.slice(0, 200) })), selected: rows.findIndex((r) => r.marked), asked: asked([...above, ...lines.slice(first)], above.length, width) };
}

/** Rows numbered in order (a row between two of them that has no number continues the one above), exactly one with
 *  the selection's mark before its number, and under them the line that says how to take one. Blank rows are not
 *  counted: a list may be drawn with room between its rows.
 *
 *  The line under them is what tells a list from what you sent: a message of yours that begins `1. …` stands in the
 *  record after your own prompt mark, `› 1. …` / `  2. …`, row for row what a list looks like, and was offered as one
 *  (2026-11-21, user: 如果我发送1. 2. 3.这样的东西 简略模式会把我发送的当作选择表单). After a message comes the
 *  conversation, after a list its hint.
 *
 *  The rows need not begin at 1: a list longer than its room shows the rows around the selection (Codex's question
 *  with five options draws `2.` `3.` `› 4.` over `option 4/5 | …`), and was read as no list at all (same day: 当前
 *  codex的选项并不会在简略模式蹦出来). A row is taken by moving the selection, so the rows not shown are not needed. */
function numbered(all: readonly string[], takeHint: RegExp = TAKE_HINT): Found | null {
  const at = all.map((_, i) => i).filter((i) => all[i]!.trim());
  const lines = at.map((i) => all[i]!);
  let end = -1;
  for (let i = lines.length - 1; i >= 0 && end < 0; i--) if (CHOICE_ROW.test(lines[i]!)) end = i;
  if (end < 0) return null;
  const rows: { at: number; n: number; marked: boolean; text: string }[] = [];
  for (let i = end; i >= 0 && end - i < 4 * MAX_CHOICES; i--) {
    const m = CHOICE_ROW.exec(lines[i]!);
    if (!m) continue;
    const n = Number(m[2]);
    if (rows.length && n !== rows[0]!.n - 1) break;
    rows.unshift({ at: i, n, marked: !!m[1], text: m[3]! });
    if (n === 1) break;
  }
  if (!rows.length || rows.length > MAX_CHOICES || rows.filter((r) => r.marked).length !== 1) return null;
  const under = lines.slice(end + 1, end + 1 + MAX_UNDER);
  const hint = under.findIndex((l) => takeHint.test(l));
  if (hint >= 0) {
    if (under.slice(0, hint).some((l) => SAID_ROW.test(l))) return null;
  } else {
    // No hint (a question in a box of its own): a list only when it is whole and the last thing on the screen —
    // under it nothing but the rest of its last row, which stands further in than the numbers, and the box's edge.
    // Under a message come the conversation or the input's own footer, at the margin.
    const numbers = lines[end]!.search(/\d{1,2}[.)]\s/);
    if (rows[0]!.n !== 1 || rows.length < 2) return null;
    if (lines.slice(end + 1).some((l) => !RULE_ROW.test(l) && l.search(/[^\s│|]/u) <= numbers)) return null;
  }
  const options = rows.map((r) => {
    const [label, ...rest] = r.text.split(/\s{2,}/);
    const detail = rest.join(" ").trim();
    return { label: label!.trim().slice(0, 200), ...(detail ? { detail: detail.slice(0, 300) } : {}) };
  });
  return { first: at[rows[0]!.at]!, options, selected: rows.findIndex((r) => r.marked) };
}

/** Rows without numbers: the last thing on the screen is the line that says how to take one, and right above it two
 *  rows or more, their words beginning in one column, exactly one with the mark before them. */
function plain(lines: readonly string[], takeHint: RegExp = TAKE_HINT, least = 2): Found | null {
  let hint = lines.length - 1;
  while (hint >= 0 && !lines[hint]!.trim()) hint -= 1;
  if (hint < 1 || !takeHint.test(lines[hint]!)) return null;
  let end = hint - 1;
  while (end >= 0 && hint - end <= MAX_GAP && !lines[end]!.trim()) end -= 1;
  if (end < 0 || !lines[end]!.trim()) return null;
  const rows: { marked: boolean; column: number; text: string }[] = [];
  let first = end;
  for (let i = end; i >= 0 && rows.length <= MAX_CHOICES; i--) {
    const line = lines[i]!;
    if (!line.trim() || RULE_ROW.test(line)) break;
    const m = PLAIN_ROW.exec(line);
    if (!m) break;
    const marked = !!m[2];
    rows.unshift({ marked, column: m[1]!.length + (marked ? 1 + m[3]!.length : m[4]!.length), text: m[5]! });
    first = i;
  }
  const at = rows.findIndex((r) => r.marked);
  if (rows.length < least || rows.length > MAX_CHOICES || at < 0 || rows.filter((r) => r.marked).length !== 1) return null;
  if (rows.some((r) => r.column !== rows[at]!.column)) return null;
  return { first, options: rows.map((r) => ({ label: r.text.trim().slice(0, 200) })), selected: at };
}

/** What stands above the rows that begin at `first`: its paragraphs, down to the one nearest the rows. It ends at a
 *  rule or a box's edge, at a row of the conversation, at two blank rows, or `MAX_ABOVE` rows up. Lines of a paragraph
 *  that the screen's width broke are joined again; ones that end by themselves (a heading, a path) stay lines. */
function asked(lines: readonly string[], first: number, width: number): { title: string; text: string } {
  let i = first - 1, gap = 0;
  while (i >= 0 && gap < MAX_GAP && !edges(lines[i]!)) { i -= 1; gap += 1; }
  const paragraphs: string[][] = [];
  let current: string[] = [];
  for (let taken = 0; i >= 0 && taken < MAX_ABOVE; i--) {
    const raw = lines[i]!;
    if (RULE_ROW.test(raw)) break;
    // The conversation begins here: the rows taken since the last blank one were the rest of what it says.
    if (TALK_ROW.test(raw)) { current = []; break; }
    if (!edges(raw)) {
      if (!current.length) break;
      paragraphs.unshift(current);
      current = [];
      continue;
    }
    current.unshift(raw);
    taken += 1;
  }
  if (current.length) paragraphs.unshift(current);
  const said = paragraphs.map((p) => unwrapped(p, width));
  // What is asked: the paragraph that asks, whole; else the nearest one's first line (a heading over a line about it).
  const asks = [...said].reverse().find((p) => /[?？]/u.test(p))?.replace(/\s*\n\s*/g, " ") ?? said[said.length - 1]?.split("\n")[0] ?? "";
  return { title: asks.slice(0, MAX_TITLE), text: said.join("\n").slice(0, MAX_TEXT) };
}

/** A paragraph's rows as text: a row the next one's first word would not have fitted after runs on into it. */
function unwrapped(rows: readonly string[], width: number): string {
  let out = "";
  rows.forEach((raw, i) => {
    const text = edges(raw);
    if (i === 0) { out = text; return; }
    const before = rows[i - 1]!.replace(/[\s│|]+$/u, "");
    const word = /^\S+/.exec(text)?.[0] ?? "";
    out += (before.length + 1 + word.length > width - WRAP_SLACK ? " " : "\n") + text;
  });
  return out;
}

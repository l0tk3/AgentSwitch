/** An agent that cannot reach its service says so on its own screen and tries again — Claude Code's
 *  `⎿ API Error (Connection error.) · Retrying in 5 seconds… (attempt 4/10)`, Codex's `■ stream disconnected before
 *  completion…; retrying 2/5 in 400ms`, `Reconnecting... 2/5`. Its record holds nothing of it until the turn ends one
 *  way or the other, so a screen that shows the record showed a turn at work and nothing else (docs/simple-view-v0.md
 *  §5.19; 2026-11-11, user: 有的时候网络不好agent连不上，显示重连的时候 简略模式没有信息). The line is read off the
 *  screen's last rows and told to the record's screens as a notice for as long as it stands there.
 *
 *  Only a line that says it is trying again, with when or which attempt: an answer that merely has the word in it is
 *  not one, and neither is a line further up the screen (what was said before). */

const RETRY = [
  /\bwill retry in \d/i,
  /\bnext try in \d/i,
  /\bretrying in \d+(?:\.\d+)?\s*(?:ms|s|sec|secs|seconds?)\b/i,
  /\b(?:retrying|reconnecting)\b.{0,40}?\d+\s*\/\s*\d+/i,
  /\battempt \d+\s*(?:\/|of)\s*\d+/i,
];
/** How many of the screen's last rows that say something are looked at: the agent's status sits just above its input. */
const ROWS = 12;
const MAX = 200;

/** The line on the screen's last rows that says the agent is trying to reach its service again; null when none does.
 *  `lines`: the screen's rows top to bottom. */
export function troubleOnScreen(lines: readonly string[]): string | null {
  return retryOnScreen(lines, 0)?.said ?? null;
}

/** What the agent waits for before it tries its service again, read off its line (docs/simple-view-v0.md §5.26; user
 *  #943: `✻ Waiting for API response · will retry in 2m 7s · check your network` showed on the simple view as a turn
 *  at work and nothing else). `text`: what it is, in a few English words (`Waiting for API`, `Rate Limited`…);
 *  `retryAt`: when it tries again, when the line counts down to it (ms since the epoch), else null; `attempt`: which
 *  try this is, as the line says it (`3/10`, `2`), else null; `said`: the line as it stands, without its marks. */
export type ScreenRetry = { readonly text: string; readonly retryAt: number | null; readonly attempt: string | null; readonly said: string };

/** The agent's line that says it waits to try its service again, on the screen's last rows; null when none does.
 *  `now`: the clock its countdown is counted from. Each agent's own words first (Claude Code 2.1.332: `Waiting for API
 *  response · will retry in 2m 7s`, `<error> · retrying in 12s · attempt 3/10`, `No response from the API after 30s ·
 *  retrying, waiting up to 1m · attempt 2/10`, `… · next try in 5s · attempt 1/3`; Codex 0.172: `Reconnecting... 2/5`,
 *  `Reconnecting... waiting for network`, `…; retrying 2/5 in 400ms`; pi 1.6.1: `Retrying (1/3) in 4s...`; OpenCode:
 *  `⚠ Retrying in 12s · attempt 2 · <error>`), then any line that says when or which try. */
export function retryOnScreen(lines: readonly string[], now: number): ScreenRetry | null {
  const said = lines.map((l) => l.trim()).filter(Boolean).slice(-ROWS);
  for (let i = said.length - 1; i >= 0; i--) {
    const text = said[i]!.replace(/^[\s⎿└•■●⏺✻✢✳✶✽·│|>›❯*⚠─━⋮\u2800-\u28ff-]+/u, "").replace(/[\s│|]+$/u, "").replace(/\s+/g, " ");
    const read = readRetry(text, now);
    if (read) return { ...read, said: text.slice(0, MAX) };
  }
  return null;
}

/** A span as the agents write one: `2m 7s`, `45s`, `5 seconds`, `400ms`, `1h 3m`. */
const SPAN = String.raw`((?:\d+(?:\.\d+)?\s*(?:ms|milliseconds?|seconds?|secs?|minutes?|mins?|hours?|[dhms])(?![a-z])\s*)+)`;
const UNIT: Record<string, number> = { ms: 1, d: 86_400_000, h: 3_600_000, m: 60_000, s: 1_000 };

/** A span's length in ms; null when it says none. */
export function spanMs(span: string): number | null {
  let ms = 0, any = false;
  for (const m of span.matchAll(/(\d+(?:\.\d+)?)\s*(ms|milliseconds?|seconds?|secs?|minutes?|mins?|hours?|[dhms])(?![a-z])/gu)) {
    const u = m[2]!.startsWith("milli") || m[2] === "ms" ? "ms" : m[2]![0]!;
    ms += Number(m[1]) * UNIT[u]!; any = true;
  }
  return any ? Math.round(ms) : null;
}

const at = (now: number, span: string | undefined): number | null => {
  const ms = span ? spanMs(span) : null;
  return ms ? now + ms : null;
};

/** What an error the agent tries again after is, in a few words. */
function kind(error: string): string {
  if (/auto mode check/i.test(error)) return "Auto Mode Check";
  if (/rate.?limit|usage limit|limit reached|too many requests|\b429\b|quota/i.test(error)) return "Rate Limited";
  if (/overload|\b529\b|\b503\b|capacity|unavailable/i.test(error)) return "API Overloaded";
  if (/connect|network|econn|etimedout|enotfound|socket|fetch failed|timed? ?out|disconnected|offline|dns/i.test(error)) return "Connection Error";
  return "API Error";
}

const patterns: readonly { readonly re: RegExp; readonly read: (m: RegExpExecArray, now: number) => Omit<ScreenRetry, "said"> }[] = [
  // Claude Code, the API silent: `Waiting for API response · will retry in 2m 7s · check your network`.
  { re: new RegExp(String.raw`^Waiting for API response\b.*?\bwill retry in ${SPAN}`, "i"), read: (m, now) => ({ text: "Waiting for API", retryAt: at(now, m[1]), attempt: null }) },
  // Claude Code, no first byte: `No response from the API after 30s · retrying, waiting up to 1m · attempt 2/10`.
  { re: /^No response from the API\b.*?\bretrying\b.*?(?:\battempt (\d+\/\d+))?$/i, read: (m) => ({ text: "No Response", retryAt: null, attempt: m[1] ?? null }) },
  // Claude Code, waiting its turn: `<banner> · next try in 5s · attempt 1/3 · esc to interrupt`.
  { re: new RegExp(String.raw`^(.+?) · next try in ${SPAN}(?:· attempt (\d+(?:\/\d+)?))?`, "i"), read: (m, now) => ({ text: /auto mode check/i.test(m[1]!) ? "Auto Mode Check" : "Waiting to Retry", retryAt: at(now, m[2]), attempt: m[3] ?? null }) },
  // Claude Code, an error: `<error> · retrying in 12s (resets 3pm) · attempt 3/10`, `<error> · retrying… · attempt 3/10`.
  { re: new RegExp(String.raw`^(.+?) · retrying(?: in ${SPAN}(?:\([^)]*\)\s*)?|…|\.\.\.)\s*· attempt (\d+\/\d+)`, "i"), read: (m, now) => ({ text: kind(m[1]!), retryAt: at(now, m[2]), attempt: m[3]! }) },
  // Claude Code before: `API Error (Connection error.) · Retrying in 5 seconds… (attempt 4/10)`.
  { re: new RegExp(String.raw`^(.+?)\s*·\s*Retrying in ${SPAN}.*?\(attempt (\d+\/\d+)\)`, "i"), read: (m, now) => ({ text: kind(m[1]!), retryAt: at(now, m[2]), attempt: m[3]! }) },
  // pi: `Retrying (1/3) in 4s... (escape to cancel)`.
  { re: /^Retrying \((\d+\/\d+)\) in (\d+)s\b/i, read: (m, now) => ({ text: "Retrying", retryAt: at(now, `${m[2]}s`), attempt: m[1]! }) },
  // OpenCode: `⚠ Retrying in 12s · attempt 2 · <error>`, `⚠ Retry due · attempt 2 · <error>`.
  { re: /^(?:Retrying in (\d+)s|Retry due) · attempt (\d+)(?: · (.*))?$/i, read: (m, now) => ({ text: m[3] ? kind(m[3]) : "Retrying", retryAt: m[1] ? at(now, `${m[1]}s`) : null, attempt: m[2]! }) },
  // Codex: `Reconnecting... waiting for network`, `Reconnecting... 2/5`.
  { re: /^Reconnecting\.{3}\s*(waiting for network)?(?:\s*(\d+\/\d+))?/i, read: (m) => ({ text: m[1] ? "Waiting for Network" : "Reconnecting", retryAt: null, attempt: m[2] ?? null }) },
  // Codex: `stream disconnected - retrying sampling request (1/5 in 210ms)…`, `<error>; retrying 2/5 in 400ms…`.
  { re: new RegExp(String.raw`^(.*?)[;,-]?\s*retrying(?: sampling request)? \(?(\d+\/\d+) in ${SPAN}`, "i"), read: (m, now) => ({ text: kind(m[1] || "disconnected"), retryAt: at(now, m[3]), attempt: m[2]! }) },
];

function readRetry(text: string, now: number): Omit<ScreenRetry, "said"> | null {
  for (const p of patterns) {
    const m = p.re.exec(text);
    if (m) return p.read(m, now);
  }
  if (!RETRY.some((r) => r.test(text))) return null;
  // Another agent's words, or another way of saying it: when, and which try, as far as the line says.
  const when = new RegExp(String.raw`\bretry(?:ing)? in ${SPAN}`, "i").exec(text);
  const attempt = /(\d+)\s*(?:\/|of)\s*(\d+)/.exec(text);
  return { text: "Retrying", retryAt: at(now, when?.[1]), attempt: attempt ? `${attempt[1]}/${attempt[2]}` : null };
}

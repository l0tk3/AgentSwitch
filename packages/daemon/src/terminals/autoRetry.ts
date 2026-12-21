/** Automatic one-shot retry when a turn ends on a transient API connection/server drop (user #2753):
 *  classifies transient vs non-transient error text in one place, reads Codex's trailing screen error block,
 *  and distinguishes actual user typing from terminal focus/mouse reports. */

import type { TerminalHarness } from "./host.js";
import { inputMarkEnd } from "./inputLine.js";

/** What AgentSwitch types into a resting terminal to continue an interrupted turn (no leading `/`, never re-sends the
 *  user's previous prompt). */
export const AUTO_RETRY_TEXT = "继续";
/** Notice id and wording shown in the simple view once the automatic retry is sent (no Chinese full stop, user #1793). */
export const AUTO_RETRY_NOTICE_ID = "auto-retry";
export const AUTO_RETRY_NOTICE_TEXT = "连接断了，已自动重试一次";
/** How long to wait after a transient failure before typing `AUTO_RETRY_TEXT`, so a quick blip can settle or the user
 *  can step in. */
export const AUTO_RETRY_DELAY_MS = 3_000;
/** Harnesses supported via `say` / TUI typing (native `pi` is skipped for now; ACP terminals work for any harness). */
export const AUTO_RETRY_HARNESSES: ReadonlySet<TerminalHarness> = new Set(["claude-code", "codex", "agy", "opencode", "grok"]);

/** Non-transient errors that must NEVER be auto-retried, even if their message also mentions words like "timeout" or
 *  "connection": 4xx client/auth/permission/refusal errors, quota/rate limits, context-too-long, user interrupts. */
const NON_TRANSIENT: readonly RegExp[] = [
  // All HTTP 4xx status codes (400-499, including 408, 429, 451, 499; ignore durations like `400ms`, floats like `400.5`, or identifier suffixes like `id_400`).
  /(?<![a-zA-Z0-9_]|\d\.)4\d\d(?![a-zA-Z0-9_]|\.\d|\s*ms\b)/,
  // Auth, credentials, bad request, billing, permissions, policy/safeguard refusal.
  /\b(?:unauthori[sz]ed|authentication(?:[_\s-]?(?:error|failed))?|invalid[_\s-]?api[_\s-]?key|missing[_\s-]?api[_\s-]?key|expired[_\s-]?api[_\s-]?key|api[_\s-]?key\s+(?:is\s+)?(?:invalid|expired|missing|not\s+valid|not\s+found|revoked|required|disabled)|forbidden|permission[_\s-]?denied|access[_\s-]?denied|not[_\s-]?allowed|refused\s+permission|invalid[_\s-]?request(?:[_\s-]?error)?|invalid[_\s-]?argument|bad[_\s-]?request|billing(?:[_\s-]?error)?|payment[_\s-]?required|insufficient[_\s-]?credits?|credit\s+balance|content[_\s-]?filter|safeguard|policy[_\s-]?violation|the\s+model\s+refused|request\s+refused|unavailable\s+for\s+legal\s+reasons)\b/i,
  /被拒绝|权限|未授权|余额不足|无权|限流|配额|额度不足|上下文(?:过长|太长|超限)/,
  // Quota / rate limits (especially ones naming a reset window or Gemini RESOURCE_EXHAUSTED).
  /\b(?:rate[_\s-]?limit(?:ed|[_\s-]?(?:error|exceeded))?|usage[_\s-]?limit|quota[_\s-]?exceeded|insufficient[_\s-]?quota|resource[_\s-]?exhausted|hit\s+your\s+limit|limit\s+reached|too\s+many\s+requests|resets?\s+(?:at|in))\b/i,
  // Context length / token / payload limits.
  /\b(?:context[_\s-]?(?:length(?:[_\s-]?exceeded)?|window(?:[_\s-]?exceeded)?|limit(?:[_\s-]?exceeded)?|too\s+long)|prompt\s+is\s+too\s+long|maximum\s+context|too\s+many\s+tokens?|token[_\s-]?limit(?:[_\s-]?exceeded)?|max[_\s-]?output[_\s-]?tokens?|request\s+too\s+large|payload\s+too\s+large|input\s+is\s+too\s+long)\b/i,
  // User interrupts / cancellations (Esc, Ctrl-C, aborted turn): explicit `by (the) user` always wins even when paired
  // with `connection/socket/stream aborted` (review #2825); bare `aborted`/`cancelled` exclude network/socket/stream aborts.
  /\b(?:(?:aborted|cancel(?:led|ed)|stopped|interrupted)\s+by\s+(?:the\s+)?user|interrupted|(?<!\b(?:connection|socket|stream)\s+)(?:aborted|cancel(?:led|ed))|context\s+cancel(?:led|ed)|user[_\s-]cancel(?:led|ed)|operation\s+(?:was\s+)?cancel(?:led|ed)|step\s+interrupted|turn[_\s-]?aborted|client\s+closed\s+request)\b/i,
];

/** Transient API connection/network/server-overload failures eligible for a single automatic retry. */
const TRANSIENT: readonly RegExp[] = [
  // Connection drops, resets, sockets, streams, DNS/TLS/network errors.
  /\b(?:connection\s+(?:error|reset|refused|closed|dropped|lost|aborted|terminated|failed)|api\s+connection\s+error|econnreset|econnrefused|econnaborted|epipe|ehostunreach|enetunreach|enotfound|etimedout|err_socket|socket\s+(?:hang\s+up|closed|aborted)|unexpected\s+eof|premature\s+close|stream\s+(?:disconnected|closed|ended\s+unexpectedly|error|reset|aborted)|fetch\s+failed|network\s+(?:error|timeout|unreachable|changed|disconnected|failure)|client\s+network\s+socket\s+disconnected|tls\s+(?:handshake|socket)\s+(?:timeout|disconnected|error)|broken\s+pipe|disconnected\s+before\s+completion)\b/i,
  // Timeouts / deadlines.
  /\b(?:timed?\s*out|request\s+timeout|gateway\s+timeout|read\s+timeout|connect\s+timeout|context\s+deadline\s+exceeded|deadline\s+exceeded|upstream\s+timeout)\b/i,
  // HTTP 5xx & 529 (and Cloudflare 520/522/524) server/gateway/overload status codes.
  /(?<![a-zA-Z0-9_]|\d\.)(?:500|502|503|504|520|522|524|529)(?![a-zA-Z0-9_]|\.\d|\s*ms\b)/,
  // Server error, overload, unavailable phrases (including agy's `Internal error encountered`, user #2616).
  /\b(?:internal\s+error\s+encountered|internal\s+server\s+error|bad\s+gateway|service\s+unavailable|server[_\s-]?error|server\s+had\s+an\s+error|api\s+overloaded|overloaded(?:_error)?|temporarily\s+unavailable|model\s+unavailable|model\s+unreachable|upstream\s+(?:error|connect\s+error|unavailable)|status:\s*(?:internal|unavailable|deadline_exceeded))\b/i,
];

/** True when `raw` explicitly names a non-transient error (4xx, auth, quota/rate-limit, context length, user interrupt,
 *  refused permission); empty or bare `unknown` errors return false (review #2848). */
export function isExplicitNonTransientTurnError(raw: string): boolean {
  const text = raw.trim();
  if (!text) return false;
  return NON_TRANSIENT.some((re) => re.test(text));
}

/** True only when `raw` clearly names a transient API connection/network/5xx/overload failure, and matches none of the
 *  non-transient exclusions (4xx, auth, quota/rate-limit, context length, user interrupt, refused permission). */
export function isTransientTurnError(raw: string): boolean {
  const text = raw.trim();
  if (!text) return false;
  if (isExplicitNonTransientTurnError(text)) return false;
  return TRANSIENT.some((re) => re.test(text));
}

const CODEX_RULE = /^[─━]{4,}$/u;
const CODEX_FOOTER = /^(?:[─━]{4,}|.*\b(?:for\s+shortcuts|context\s+left|shift\+tab|esc\s+to\s+interrupt)\b.*)$/iu;
const CODEX_ERROR = /^(?:■|ERROR:|Error:)\s*(\S.*)$/u;
const CODEX_ERROR_WRAP = /^\s{2,}(?![>›❯●•◦⏺■◆✻✢✳✶✽*·⚠─━└⎿\u2800-\u28ff])\S/u;
const CODEX_ROWS = 24;

/** Reads Codex's trailing error block (`■ ...` or `Error: ...`, with contiguous indented wrapped lines) immediately
 *  above its bottom input prompt; returns null when no error block stands at the end (preferring false negatives over
 *  retrying an unknown or older error). */
export function codexErrorOnScreen(lines: readonly (string | { readonly text: string; readonly dim: readonly boolean[] })[]): string | null {
  const rows = lines.map((line, index) => (typeof line === "string" ? { text: line, dim: undefined, index } : { text: line.text, dim: line.dim, index }))
    .filter((r) => r.text.trim()).slice(-CODEX_ROWS);
  if (!rows.length) return null;
  let end = rows.length;
  for (let i = rows.length - 1; i >= Math.max(0, rows.length - 4); i--) {
    const trimmed = rows[i]!.text.trim();
    if (CODEX_ERROR.test(trimmed)) break;
    // With each row's dim (`screenAllRows`), an old message's dim `›` is not the input (review #3883).
    const from = inputMarkEnd(rows[i]!.text, rows[i]!.dim);
    if (from < 0) continue;
    const below = rows.slice(i + 1);
    const hasRule = (i > 0 && CODEX_RULE.test(rows[i - 1]!.text.trim())) || (i + 1 < rows.length && CODEX_RULE.test(rows[i + 1]!.text.trim()));
    const onlyFooterBelow = below.length > 0 && below.every((r) => CODEX_FOOTER.test(r.text.trim()));
    if (!rows[i]!.text.slice(from).trim() || hasRule || onlyFooterBelow) {
      end = i;
      if (end > 0 && CODEX_RULE.test(rows[end - 1]!.text.trim())) end -= 1;
      break;
    }
  }
  const content = rows.slice(0, end);
  if (!content.length) return null;
  let head = content.length - 1;
  while (head > 0 && content.length - 1 - head < 4 && !CODEX_ERROR.test(content[head]!.text.trim())) {
    if (content[head]!.index - content[head - 1]!.index !== 1 || !CODEX_ERROR_WRAP.test(content[head]!.text)) return null;
    // A message's row (`  » …`, `  │ › …`), dim or not, is never the error's wrapped tail: no dim asked here (review #3892).
    if (inputMarkEnd(content[head]!.text) >= 0) return null;
    head -= 1;
  }
  const m = CODEX_ERROR.exec(content[head]!.text.trim());
  if (!m) return null;
  const parts = [m[1]!.trim(), ...content.slice(head + 1).map((r) => r.text.trim())];
  return parts.join(" ").replace(/\s+/g, " ").trim() || null;
}

/** True when bytes sent to a terminal contain real keyboard/text input rather than focus (`CSI I`/`O`) or mouse
 *  tracking reports (`CSI < ... M/m` or `CSI M ...`). */
export function isUserTyping(data: string): boolean {
  const withoutNoise = data.replace(/\x1b\[(?:[IO]|<[\d;]+[Mm]|M[\s\S]{3})/g, "");
  return withoutNoise.length > 0;
}

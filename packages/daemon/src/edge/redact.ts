/** Daemon TS EdgeRedactor (§2.4): consumes RedactionStore words/regex plus rules derived ONLY from the current job's
 *  injected credential value inside the trusted boundary (never unsealing whole PasswordBook).
 *
 *  Hardening (#6638, A2, A3):
 *  - Single-pass span collection + overlap merge on the original string (zero placeholder self-corruption).
 *  - Structured recursive `redactUnknown` (never corrupts JSON quotes or key structure).
 *  - Rejects non-identity `Content-Encoding` and invalid UTF-8 bytes fail-closed (`edge_withheld`).
 */

import type { RedactionStore } from "../vault/words.js";
import { HARD_EDGE_REDACT_CAP_BYTES, type EdgeErrorCode } from "./types.js";

export type InjectedSecret = {
  readonly label: string;
  readonly value: string;
  /** Optional account associated with `value` so `Basic base64(account:password)` is also matched. */
  readonly account?: string;
};

export type RedactOutcome<T> =
  | { readonly ok: true; readonly value: T; readonly redactedCount: number }
  | { readonly ok: false; readonly withheld: true; readonly errorCode: EdgeErrorCode };

type LiteralRule = { readonly needleLower: string; readonly replacement: string };
type RegexRule = { readonly regex: RegExp; readonly replacement: string };
type Span = { readonly start: number; readonly end: number; readonly replacement: string };

const BASE64_TOKEN = /[A-Za-z0-9+/_-]{8,}={0,2}/g;
const MIN_FRAGMENT_LEN = 4;
const STRICT_UTF8 = new TextDecoder("utf-8", { fatal: true });

/** Unified code-point case folding used for BOTH needles and input text so contextual lowercase (e.g. Greek final
 *  sigma `ΚΟΣΜΟΣ` → `κοσμοσ`) and multi-unit expansions (`İ` → `i\u0307`) stay 100% consistent with exact original offsets (#6653 ②, #6660 ②). */
function foldCodePointUnit(ch: string): string {
  return ch.toLowerCase().replace(/ς/g, "σ");
}

function foldForMatch(s: string): { readonly folded: string; readonly mapStart: readonly number[]; readonly mapEnd: readonly number[] } {
  let folded = "";
  const mapStart: number[] = [];
  const mapEnd: number[] = [];
  for (let i = 0; i < s.length; ) {
    const cp = s.codePointAt(i)!;
    const unitLen = cp > 0xffff ? 2 : 1;
    const lo = foldCodePointUnit(s.slice(i, i + unitLen));
    for (let k = 0; k < lo.length; k++) {
      mapStart.push(i);
      mapEnd.push(i + unitLen);
    }
    folded += lo;
    i += unitLen;
  }
  return { folded, mapStart, mapEnd };
}

function foldNeedle(s: string): string {
  return foldForMatch(s).folded;
}

function buildSecretRules(secrets: readonly InjectedSecret[]): {
  readonly wholeLiterals: readonly LiteralRule[];
  readonly fragmentLiterals: readonly LiteralRule[];
  readonly rawLowerSecrets: readonly { readonly lower: string; readonly replacement: string }[];
} {
  const wholeSeen = new Map<string, string>();
  const fragSeen = new Map<string, string>();
  const rawLowerSecrets: { readonly lower: string; readonly replacement: string }[] = [];

  const addWhole = (needle: string, replacement: string): void => {
    if (!needle) return;
    const lower = foldNeedle(needle);
    if (!wholeSeen.has(lower)) wholeSeen.set(lower, replacement);
  };

  for (const s of secrets) {
    if (!s.value) continue;
    const tag = `[REDACTED:${s.label}]`;
    rawLowerSecrets.push({ lower: foldNeedle(s.value), replacement: tag });
    addWhole(s.value, tag);

    const pct = encodeURIComponent(s.value);
    if (pct !== s.value) addWhole(pct, tag);
    const form = pct.replace(/%20/g, "+");
    if (form !== pct && form !== s.value) addWhole(form, tag);

    const hex = Buffer.from(s.value, "utf8").toString("hex");
    if (hex.length >= 6) addWhole(hex, tag);

    const b64Inputs = s.account ? [s.value, `${s.account}:${s.value}`] : [s.value];
    for (const raw of b64Inputs) {
      const std = Buffer.from(raw, "utf8").toString("base64");
      const url = std.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
      addWhole(std, tag);
      addWhole(std.replace(/=+$/, ""), tag);
      addWhole(url, tag);
      if (raw.length >= 6) {
        for (const prefix of ["A", "AA"]) {
          const shifted = Buffer.from(prefix + raw, "utf8").toString("base64");
          const core = shifted.slice(4, shifted.length - 4);
          if (core.length >= 6) {
            addWhole(core, tag);
            addWhole(core.replace(/\+/g, "-").replace(/\//g, "_"), tag);
          }
        }
      }
    }

    if (s.value.length >= 6) {
      const lowerVal = foldNeedle(s.value);
      for (let i = 0; i <= lowerVal.length - MIN_FRAGMENT_LEN; i++) {
        const frag = lowerVal.slice(i, i + MIN_FRAGMENT_LEN);
        if (!wholeSeen.has(frag) && !fragSeen.has(frag)) fragSeen.set(frag, tag);
      }
    }
  }

  const wholeLiterals = [...wholeSeen.entries()]
    .sort((a, b) => b[0].length - a[0].length)
    .map(([needleLower, replacement]) => ({ needleLower, replacement }));
  const fragmentLiterals = [...fragSeen.entries()]
    .sort((a, b) => b[0].length - a[0].length)
    .map(([needleLower, replacement]) => ({ needleLower, replacement }));

  return { wholeLiterals, fragmentLiterals, rawLowerSecrets };
}

function tryDecodeBase64(token: string): string | null {
  const norm = token.replace(/-/g, "+").replace(/_/g, "/");
  const pad = norm.length % 4 === 0 ? "" : "=".repeat(4 - (norm.length % 4));
  try {
    const buf = Buffer.from(norm + pad, "base64");
    if (!buf.length) return null;
    return buf.toString("utf8");
  } catch {
    return null;
  }
}

export class EdgeRedactor {
  private readonly literals: readonly LiteralRule[];
  /** Whole-value & encoded literals + user words (NO 4-char fragments), used to scrub JSON object keys (#6648 ①). */
  private readonly keyLiterals: readonly LiteralRule[];
  private readonly regexes: readonly RegexRule[];
  private readonly rawLowerSecrets: readonly { readonly lower: string; readonly replacement: string }[];
  private readonly maxBytes: number;
  readonly hasInjectedSecrets: boolean;

  constructor(opts: {
    readonly secrets?: readonly InjectedSecret[];
    readonly store?: Pick<RedactionStore, "words"> | null;
    readonly rooms?: readonly string[];
    readonly maxBytes?: number;
  } = {}) {
    const secrets = opts.secrets ?? [];
    this.hasInjectedSecrets = secrets.some((s) => s.value.length > 0);
    this.maxBytes = Math.min(opts.maxBytes ?? HARD_EDGE_REDACT_CAP_BYTES, HARD_EDGE_REDACT_CAP_BYTES);

    const built = buildSecretRules(secrets);
    this.rawLowerSecrets = built.rawLowerSecrets;

    const wholeMap = new Map<string, string>();
    for (const r of built.wholeLiterals) wholeMap.set(r.needleLower, r.replacement);

    const allMap = new Map<string, string>(wholeMap);
    for (const r of built.fragmentLiterals) if (!allMap.has(r.needleLower)) allMap.set(r.needleLower, r.replacement);

    const regexes: RegexRule[] = [];
    if (opts.store) {
      const words = [
        ...opts.store.words(undefined),
        ...(opts.rooms ?? []).flatMap((r) => opts.store!.words(r)),
      ];
      for (const w of words) {
        if (!w.value) continue;
        const replacement = w.replace ?? "[REDACTED:word]";
        if (w.regex) {
          try {
            regexes.push({ regex: new RegExp(w.value, "gu"), replacement });
          } catch { /* skip malformed */ }
        } else {
          const lower = foldNeedle(w.value);
          if (!wholeMap.has(lower)) wholeMap.set(lower, replacement);
          if (!allMap.has(lower)) allMap.set(lower, replacement);
        }
      }
    }

    this.keyLiterals = [...wholeMap.entries()]
      .sort((a, b) => b[0].length - a[0].length)
      .map(([needleLower, replacement]) => ({ needleLower, replacement }));
    this.literals = [...allMap.entries()]
      .sort((a, b) => b[0].length - a[0].length)
      .map(([needleLower, replacement]) => ({ needleLower, replacement }));
    this.regexes = regexes;
  }

  /** Single-pass span-based redaction on original `input`: never re-scans generated `[REDACTED:...]` placeholders (A3). */
  redactText(input: string): RedactOutcome<string> {
    return this.redactWithRules(input, this.literals);
  }

  /** Scrub JSON object keys using non-fragment rules (Base64 decode + regex + whole secrets/words; #6648 ①). */
  private redactKey(key: string): RedactOutcome<string> {
    return this.redactWithRules(key, this.keyLiterals);
  }

  private redactWithRules(input: string, literals: readonly LiteralRule[]): RedactOutcome<string> {
    try {
      if (Buffer.byteLength(input, "utf8") > this.maxBytes) {
        return { ok: false, withheld: true, errorCode: "edge_withheld" };
      }
      if (!input) return { ok: true, value: "", redactedCount: 0 };

      const spans: Span[] = [];

      if (this.rawLowerSecrets.length > 0) {
        BASE64_TOKEN.lastIndex = 0;
        let m: RegExpExecArray | null;
        while ((m = BASE64_TOKEN.exec(input)) !== null) {
          const decoded = tryDecodeBase64(m[0]);
          if (!decoded) continue;
          const decodedLower = foldNeedle(decoded);
          for (const sec of this.rawLowerSecrets) {
            if (decodedLower.includes(sec.lower)) {
              spans.push({ start: m.index, end: m.index + m[0].length, replacement: sec.replacement });
              break;
            }
          }
        }
      }

      for (const r of this.regexes) {
        r.regex.lastIndex = 0;
        let m: RegExpExecArray | null;
        while ((m = r.regex.exec(input)) !== null) {
          if (m[0].length === 0) { r.regex.lastIndex++; continue; }
          spans.push({ start: m.index, end: m.index + m[0].length, replacement: r.replacement });
        }
      }

      if (literals.length > 0) {
        const { folded, mapStart, mapEnd } = foldForMatch(input);
        for (const rule of literals) {
          const needle = rule.needleLower;
          if (!needle) continue;
          let pos = folded.indexOf(needle);
          while (pos >= 0) {
            const origStart = mapStart[pos];
            const origEnd = mapEnd[pos + needle.length - 1];
            if (origStart === undefined || origEnd === undefined || origEnd < origStart || origEnd > input.length) {
              return { ok: false, withheld: true, errorCode: "edge_withheld" };
            }
            spans.push({ start: origStart, end: origEnd, replacement: rule.replacement });
            pos = folded.indexOf(needle, pos + 1);
          }
        }
      }

      if (spans.length === 0) return { ok: true, value: input, redactedCount: 0 };

      spans.sort((a, b) => a.start - b.start || (b.end - b.start) - (a.end - a.start));
      const merged: Span[] = [];
      for (const sp of spans) {
        const prev = merged[merged.length - 1];
        if (!prev || sp.start >= prev.end) {
          merged.push(sp);
        } else if (sp.end > prev.end) {
          merged[merged.length - 1] = { start: prev.start, end: sp.end, replacement: prev.replacement };
        }
      }

      let out = "";
      let cursor = 0;
      for (const sp of merged) {
        out += input.slice(cursor, sp.start) + sp.replacement;
        cursor = sp.end;
      }
      out += input.slice(cursor);
      return { ok: true, value: out, redactedCount: merged.length };
    } catch {
      return { ok: false, withheld: true, errorCode: "edge_withheld" };
    }
  }

  /** Redact chunks while preserving cross-chunk boundary detection (secrets split across chunks). */
  redactChunks(chunks: readonly string[]): RedactOutcome<string> {
    let totalBytes = 0;
    for (const c of chunks) {
      totalBytes += Buffer.byteLength(c, "utf8");
      if (totalBytes > this.maxBytes) {
        return { ok: false, withheld: true, errorCode: "edge_withheld" };
      }
    }
    return this.redactText(chunks.join(""));
  }

  /** Inspect and redact raw HTTP response buffer (A2, #6638 ③):
   *  - Any non-identity `Content-Encoding` fails closed (`edge_withheld`).
   *  - Non-text `Content-Type`, null bytes, or invalid UTF-8 bytes fail closed (`edge_withheld`). */
  redactBuffer(buf: Buffer, contentType: string | undefined, contentEncoding?: string | undefined): RedactOutcome<string> {
    if (buf.byteLength > this.maxBytes) {
      return { ok: false, withheld: true, errorCode: "edge_withheld" };
    }
    const enc = (contentEncoding ?? "").trim().toLowerCase();
    if (enc && enc !== "identity") {
      return { ok: false, withheld: true, errorCode: "edge_withheld" };
    }
    const ct = (contentType ?? "").toLowerCase();
    const isInspectableText =
      ct === "" ||
      ct.startsWith("text/") ||
      ct.includes("json") ||
      ct.includes("xml") ||
      ct.includes("yaml") ||
      ct.includes("javascript") ||
      ct.includes("x-www-form-urlencoded");
    if (!isInspectableText || buf.includes(0)) {
      return { ok: false, withheld: true, errorCode: "edge_withheld" };
    }
    let decoded: string;
    try {
      decoded = STRICT_UTF8.decode(buf);
    } catch {
      return { ok: false, withheld: true, errorCode: "edge_withheld" };
    }
    return this.redactText(decoded);
  }

  /** Redact response headers; drops any header whose name itself matches a secret. */
  redactHeaders(headers: Readonly<Record<string, string | readonly string[] | undefined>>): RedactOutcome<Record<string, string>> {
    try {
      const out: Record<string, string> = {};
      let count = 0;
      for (const [k, v] of Object.entries(headers)) {
        if (v === undefined) continue;
        const keyCheck = this.redactText(k);
        if (!keyCheck.ok) return keyCheck;
        if (keyCheck.redactedCount > 0) {
          count += keyCheck.redactedCount;
          continue;
        }
        const joined = Array.isArray(v) ? v.join(", ") : String(v);
        const valCheck = this.redactText(joined);
        if (!valCheck.ok) return valCheck;
        count += valCheck.redactedCount;
        out[k.toLowerCase()] = valCheck.value;
      }
      return { ok: true, value: out, redactedCount: count };
    } catch {
      return { ok: false, withheld: true, errorCode: "edge_withheld" };
    }
  }

  /** Structurally redact JSON-compatible values without breaking JSON syntax or corrupting unrelated object keys (A3). */
  redactUnknown(value: unknown): RedactOutcome<unknown> {
    try {
      const rawJson = JSON.stringify(value);
      if (rawJson === undefined) return { ok: true, value: null, redactedCount: 0 };
      if (Buffer.byteLength(rawJson, "utf8") > this.maxBytes) {
        return { ok: false, withheld: true, errorCode: "edge_withheld" };
      }

      let count = 0;
      const walk = (node: unknown, depth: number): unknown => {
        if (depth > 64) throw new Error("max_depth");
        if (node === null || node === undefined || typeof node === "number" || typeof node === "boolean") return node;
        if (typeof node === "string") {
          const r = this.redactText(node);
          if (!r.ok) throw new Error("withheld");
          count += r.redactedCount;
          return r.value;
        }
        if (Array.isArray(node)) {
          return node.map((item) => walk(item, depth + 1));
        }
        if (typeof node === "object") {
          const out: Record<string, unknown> = {};
          for (const [k, v] of Object.entries(node as Record<string, unknown>)) {
            if (v === undefined) continue;
            const rk = this.redactKey(k);
            if (!rk.ok) throw new Error("withheld");
            // Never silently overwrite colliding dynamic keys after redaction (#6649 ①, #6653 ②, #6655 ②)
            if (Object.hasOwn(out, rk.value)) throw new Error("withheld");
            count += rk.redactedCount;
            Object.defineProperty(out, rk.value, {
              value: walk(v, depth + 1),
              enumerable: true,
              writable: true,
              configurable: true,
            });
          }
          return out;
        }
        return String(node);
      };

      const scrubbed = walk(value, 0);
      return { ok: true, value: scrubbed, redactedCount: count };
    } catch {
      return { ok: false, withheld: true, errorCode: "edge_withheld" };
    }
  }
}

/** Daemon TS EdgeRedactor (§2.4): consumes RedactionStore words/regex plus rules derived ONLY from the current job's
 *  injected credential value inside the trusted boundary (never unsealing whole PasswordBook). Fail-closed on oversize,
 *  uninspectable binary with credentials, or internal redaction error. */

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

const BASE64_TOKEN = /[A-Za-z0-9+/_-]{8,}={0,2}/g;
const MIN_FRAGMENT_LEN = 4;

/** Derive all encoded/fragment variants from a single injected secret value inside the trusted boundary. */
function buildSecretRules(secrets: readonly InjectedSecret[]): {
  readonly literals: readonly LiteralRule[];
  readonly rawLowerSecrets: readonly { readonly lower: string; readonly replacement: string }[];
} {
  const seen = new Map<string, string>();
  const rawLowerSecrets: { readonly lower: string; readonly replacement: string }[] = [];

  const add = (needle: string, replacement: string): void => {
    if (!needle) return;
    const lower = needle.toLowerCase();
    if (!seen.has(lower)) seen.set(lower, replacement);
  };

  for (const s of secrets) {
    if (!s.value) continue;
    const tag = `[REDACTED:${s.label}]`;
    rawLowerSecrets.push({ lower: s.value.toLowerCase(), replacement: tag });
    add(s.value, tag);

    // URL / form encodings
    const pct = encodeURIComponent(s.value);
    if (pct !== s.value) add(pct, tag);
    const form = pct.replace(/%20/g, "+");
    if (form !== pct && form !== s.value) add(form, tag);

    // Hex encoding
    const hex = Buffer.from(s.value, "utf8").toString("hex");
    if (hex.length >= 6) add(hex, tag);

    // Base64 (standard, URL-safe, unpadded) for raw value and optional `account:value`
    const b64Inputs = s.account ? [s.value, `${s.account}:${s.value}`] : [s.value];
    for (const raw of b64Inputs) {
      const std = Buffer.from(raw, "utf8").toString("base64");
      const url = std.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
      add(std, tag);
      add(std.replace(/=+$/, ""), tag);
      add(url, tag);
      // Alignment-independent inner base64 core (bytes 0, 1, 2 prefix shifts) when long enough
      if (raw.length >= 6) {
        for (const prefix of ["A", "AA"]) {
          const shifted = Buffer.from(prefix + raw, "utf8").toString("base64");
          const core = shifted.slice(4, shifted.length - 4);
          if (core.length >= 6) {
            add(core, tag);
            add(core.replace(/\+/g, "-").replace(/\//g, "_"), tag);
          }
        }
      }
    }

    // Sliding 4-char fragments (case-insensitive) so partial echoes leave at most 3 chars
    if (s.value.length >= 6) {
      const lowerVal = s.value.toLowerCase();
      for (let i = 0; i <= lowerVal.length - MIN_FRAGMENT_LEN; i++) {
        add(lowerVal.slice(i, i + MIN_FRAGMENT_LEN), tag);
      }
    }
  }

  // Longest needles first so whole values match before fragments
  const literals = [...seen.entries()]
    .sort((a, b) => b[0].length - a[0].length)
    .map(([needleLower, replacement]) => ({ needleLower, replacement }));

  return { literals, rawLowerSecrets };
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

    const literalMap = new Map<string, string>();
    for (const r of built.literals) literalMap.set(r.needleLower, r.replacement);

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
          } catch {
            // Skip invalid user regex defensively; fail-closed only on runtime error below
          }
        } else {
          const lower = w.value.toLowerCase();
          if (!literalMap.has(lower)) literalMap.set(lower, replacement);
        }
      }
    }

    this.literals = [...literalMap.entries()]
      .sort((a, b) => b[0].length - a[0].length)
      .map(([needleLower, replacement]) => ({ needleLower, replacement }));
    this.regexes = regexes;
  }

  /** Redact a single text payload; fail-closed (`edge_withheld`) on oversize or error. */
  redactText(input: string): RedactOutcome<string> {
    try {
      if (Buffer.byteLength(input, "utf8") > this.maxBytes) {
        return { ok: false, withheld: true, errorCode: "edge_withheld" };
      }
      let out = input;
      let count = 0;

      // 1) Base64 token decode check (catches arbitrary-alignment base64 containing injected secret)
      if (this.rawLowerSecrets.length > 0) {
        out = out.replace(BASE64_TOKEN, (match) => {
          const decoded = tryDecodeBase64(match);
          if (!decoded) return match;
          const decodedLower = decoded.toLowerCase();
          for (const sec of this.rawLowerSecrets) {
            if (decodedLower.includes(sec.lower)) {
              count++;
              return sec.replacement;
            }
          }
          return match;
        });
      }

      // 2) User regex rules
      for (const r of this.regexes) {
        r.regex.lastIndex = 0;
        const next = out.replace(r.regex, () => {
          count++;
          return r.replacement;
        });
        out = next;
      }

      // 3) Case-insensitive literal rules (longest-first, single pass per rule)
      for (const rule of this.literals) {
        if (!out) break;
        const needle = rule.needleLower;
        let lower = out.toLowerCase();
        let idx = lower.indexOf(needle);
        if (idx < 0) continue;
        let rebuilt = "";
        let pos = 0;
        while (idx >= 0) {
          rebuilt += out.slice(pos, idx) + rule.replacement;
          pos = idx + needle.length;
          count++;
          idx = lower.indexOf(needle, pos);
        }
        rebuilt += out.slice(pos);
        out = rebuilt;
        lower = "";
      }

      return { ok: true, value: out, redactedCount: count };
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

  /** Inspect and redact raw response buffer; uninspectable binary with credentials is withheld fail-closed (§2.4). */
  redactBuffer(buf: Buffer, contentType: string | undefined): RedactOutcome<string> {
    if (buf.byteLength > this.maxBytes) {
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
    const hasNullByte = buf.includes(0);
    if ((!isInspectableText || hasNullByte) && this.hasInjectedSecrets) {
      return { ok: false, withheld: true, errorCode: "edge_withheld" };
    }
    if (!isInspectableText || hasNullByte) {
      return { ok: false, withheld: true, errorCode: "edge_withheld" };
    }
    return this.redactText(buf.toString("utf8"));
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
          continue; // drop header whose name contained a secret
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

  /** Deeply redact JSON-serializable values. */
  redactUnknown(value: unknown): RedactOutcome<unknown> {
    try {
      const json = JSON.stringify(value);
      if (json === undefined) return { ok: true, value: null, redactedCount: 0 };
      const res = this.redactText(json);
      if (!res.ok) return res;
      return { ok: true, value: JSON.parse(res.value), redactedCount: res.redactedCount };
    } catch {
      return { ok: false, withheld: true, errorCode: "edge_withheld" };
    }
  }
}

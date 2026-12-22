/** Where the tables of a TOML text begin, for a file that is the user's or another program's (Grok's config.toml): what
 *  looks like a header inside a string, an array or a comment is none. Only as much of TOML as that takes; a text it
 *  cannot follow to its end is said to be so (null), and is then nobody's to change here. */

export type TomlTable = {
  /** The header's name in parts (`[a."b.c"]`: `a`, `b.c`); empty for what stands before the first header. */
  readonly path: readonly string[];
  readonly array: boolean;
  /** From the header's line to the next header's. */
  readonly text: string;
  /** What is set in it: each key in parts, its value as written, and where in `text` the whole of it stands (all its
   *  lines, the last one's end with them). */
  readonly entries: readonly { readonly path: readonly string[]; readonly value: string; readonly from: number; readonly to: number }[];
};

const BARE = /^[A-Za-z0-9_-]+/;

/** A key (`a . "b" . 'c'`) from `at`: its parts and where it ends; null when it is not one. */
function keyAt(text: string, at: number): { parts: string[]; end: number } | null {
  const parts: string[] = [];
  let i = at;
  const blank = () => { while (text[i] === " " || text[i] === "\t") i++; };
  for (;;) {
    blank();
    if (text[i] === '"') {
      const m = /^"(?:[^"\\\n]|\\.)*"/.exec(text.slice(i));
      if (!m) return null;
      try { parts.push(JSON.parse(m[0].replace(/\\U([0-9a-fA-F]{8})/g, (_a, h: string) => String.fromCodePoint(parseInt(h, 16)))) as string); } catch { return null; }
      i += m[0].length;
    } else if (text[i] === "'") {
      const end = text.indexOf("'", i + 1);
      if (end < 0 || text.slice(i, end).includes("\n")) return null;
      parts.push(text.slice(i + 1, end)); i = end + 1;
    } else {
      const m = BARE.exec(text.slice(i, i + 400));
      if (!m) return null;
      parts.push(m[0]); i += m[0].length;
    }
    blank();
    if (text[i] !== ".") return { parts, end: i };
    i++;
  }
}

/** The end of the value from `at` (its line's end, outside every string and bracket); null: it does not end. */
function valueEnd(text: string, at: number): number | null {
  let depth = 0;
  for (let i = at; i <= text.length; i++) {
    const ch = text[i];
    if (ch === undefined) return depth ? null : i;
    if (ch === "\n") { if (!depth) return i; continue; }
    if (ch === "#") { while (i + 1 < text.length && text[i + 1] !== "\n") i++; continue; }
    if (ch === "[" || ch === "{") { depth++; continue; }
    if (ch === "]" || ch === "}") { if (--depth < 0) return null; continue; }
    if (ch !== '"' && ch !== "'") continue;
    const triple = ch.repeat(3), long = text.startsWith(triple, i);
    let j = i + (long ? 3 : 1);
    for (;; j++) {
      const c = text[j];
      if (c === undefined || (!long && c === "\n")) return null;
      if (ch === '"' && c === "\\") { j++; continue; }
      if (long ? text.startsWith(triple, j) : c === ch) break;
    }
    // Up to two quotes more may stand before a long string's end.
    if (long) { j += 2; for (let more = 0; more < 2 && text[j + 1] === ch; more++) j++; }
    i = j;
  }
  return null;
}

/** The text a value is, when it is a string on one line; null: something else, or not to be read here. */
export function tomlString(value: string): string | null {
  if (value.startsWith('"""') || value.startsWith("'''")) return null;
  const literal = /^'([^'\n]*)'\s*(?:#.*)?$/.exec(value);
  if (literal) return literal[1]!;
  const basic = /^("(?:[^"\\\n]|\\.)*")\s*(?:#.*)?$/.exec(value);
  if (!basic) return null;
  try { return JSON.parse(basic[1]!.replace(/\\U([0-9a-fA-F]{8})/g, (_a, h: string) => String.fromCodePoint(parseInt(h, 16)))) as string; } catch { return null; }
}

export function tomlTables(text: string): TomlTable[] | null {
  const out: { path: string[]; array: boolean; from: number; entries: { path: string[]; value: string; from: number; to: number }[] }[] = [{ path: [], array: false, from: 0, entries: [] }];
  let i = 0;
  while (i < text.length) {
    const line = i;
    while (text[i] === " " || text[i] === "\t" || text[i] === "\r") i++;
    if (text[i] === "\n") { i++; continue; }
    if (i >= text.length) break;
    if (text[i] === "#") { const nl = text.indexOf("\n", i); if (nl < 0) break; i = nl + 1; continue; }
    if (text[i] === "[") {
      const array = text[i + 1] === "[", key = keyAt(text, i + (array ? 2 : 1)), close = array ? "]]" : "]";
      if (!key || !text.startsWith(close, key.end)) return null;
      const nl = text.indexOf("\n", key.end), rest = text.slice(key.end + close.length, nl < 0 ? undefined : nl);
      if (!/^\s*(#.*)?$/.test(rest)) return null;
      out.push({ path: key.parts, array, from: line, entries: [] });
      if (nl < 0) break;
      i = nl + 1;
      continue;
    }
    const key = keyAt(text, i);
    if (!key || text[key.end] !== "=") return null;
    const end = valueEnd(text, key.end + 1);
    if (end === null) return null;
    const table = out[out.length - 1]!;
    i = Math.min(end + 1, text.length);
    table.entries.push({ path: key.parts, value: text.slice(key.end + 1, end).trim(), from: line - table.from, to: i - table.from });
  }
  return out.map((t, n) => ({ path: t.path, array: t.array, entries: t.entries, text: text.slice(t.from, out[n + 1]?.from) }));
}

/** Where the tables of a TOML text begin, for a file that is the user's or another program's (Grok's config.toml): what
 *  looks like a header inside a string, an array or a comment is none. Only as much of TOML as that takes; a text it
 *  cannot follow to its end is said to be so (null), and is then nobody's to change here. */

export type TomlTable = {
  /** The header's name in parts (`[a."b.c"]`: `a`, `b.c`); empty for what stands before the first header. */
  readonly path: readonly string[];
  readonly array: boolean;
  /** The comment on the header's line, whole (`# …`); empty: none. */
  readonly comment: string;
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

/** The text a value is, when it is a string on one line, and the comment after it; null: something else, or not to be
 *  read here. */
export function tomlString(value: string): { readonly text: string; readonly comment: string } | null {
  if (value.startsWith('"""') || value.startsWith("'''")) return null;
  const literal = /^'([^'\n]*)'\s*(#.*)?$/.exec(value);
  if (literal) return { text: literal[1]!, comment: literal[2] ?? "" };
  const basic = /^("(?:[^"\\\n]|\\.)*")\s*(#.*)?$/.exec(value);
  if (!basic) return null;
  try { return { comment: basic[2] ?? "", text: JSON.parse(basic[1]!.replace(/\\U([0-9a-fA-F]{8})/g, (_a, h: string) => String.fromCodePoint(parseInt(h, 16)))) as string }; } catch { return null; }
}

export function tomlTables(text: string): TomlTable[] | null {
  const out: { path: string[]; array: boolean; comment: string; from: number; entries: { path: string[]; value: string; from: number; to: number }[] }[] = [{ path: [], array: false, comment: "", from: 0, entries: [] }];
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
      out.push({ path: key.parts, array, comment: rest.trim(), from: line, entries: [] });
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
  return out.map((t, n) => ({ path: t.path, array: t.array, comment: t.comment, entries: t.entries, text: text.slice(t.from, out[n + 1]?.from) }));
}

/** Whether `tables` say something twice: a table or a key named again, or a value where a table stands (`a.b = 1`
 *  beside `[a.b]` or `[a.b.c]`), by their whole names. */
export function tomlClash(tables: readonly TomlTable[]): boolean {
  const q = (path: readonly string[]) => JSON.stringify(path);
  /** Tables by header; values; and tables a dotted key makes on its way, which no header may name. */
  const heads = new Set<string>(), values = new Set<string>(), dotted = new Set<string>(), inner = new Set<string>();
  // An entry of an array of tables is a place of its own: what is under it is under its number.
  const nth = new Map<string, number>();
  const placed = (path: readonly string[], last: boolean): string[] => {
    const out: string[] = [];
    path.forEach((part, i) => { out.push(part); const n = nth.get(q(out)); if (n !== undefined && (last || i < path.length - 1)) out.push(`#${n}`); });
    return out;
  };
  for (const t of tables) {
    let at: string[];
    if (t.array) {
      const before = placed(t.path, false);
      // Named by a header before, itself or on the way to one under it: it is a table, and no array any more.
      if (heads.has(q(before)) || (!nth.has(q(before)) && inner.has(q(before)))) return true;
      nth.set(q(before), (nth.get(q(before)) ?? -1) + 1);
      at = placed(t.path, true);
    } else {
      if (t.path.length && nth.has(q(placed(t.path, false)))) return true;
      at = placed(t.path, false);
      if (t.path.length && heads.has(q(at))) return true;
      heads.add(q(at));
    }
    for (let n = 1; n <= at.length; n++) inner.add(q(at.slice(0, n)));
    for (const e of t.entries) {
      const path = [...at, ...e.path];
      if (values.has(q(path))) return true;
      values.add(q(path));
      for (let n = at.length + 1; n < path.length; n++) dotted.add(q(path.slice(0, n)));
    }
  }
  for (const v of values) if (inner.has(v) || dotted.has(v)) return true;
  // A header may name what is under such a table (`a.b = 1`, `[a.c]`), not the table.
  for (const d of dotted) if (heads.has(d) || nth.has(d)) return true;
  return false;
}

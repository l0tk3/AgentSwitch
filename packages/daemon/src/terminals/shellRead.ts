/** Reads a shell command into the simple commands it is made of (terminals/bypassAsk.ts), or not at all: only the plain
 *  part of the language that bash and zsh read alike, and a few of zsh's own ways to split a variable. Anything else —
 *  a function, `case`, a backtick, `$'…'`, an expansion that changes letters — is null, never guessed at. */

/** One word. `text`: what it says, its quotes taken off, an expansion in it as `\0`; `fixed`: its expansions are only
 *  names (`$x`, `${x}`), which are `names`; `set`: each of those was given its value in this same command, before and
 *  whatever happens; `splits`: bash may make several words of it. */
export type Word = { text: string; fixed: boolean; names: string[]; set: boolean; splits: boolean; glob: boolean };
export type Simple = { assigns: { name: string; values: Word[] }[]; words: Word[] };
export type Read = { commands: Simple[]; loops: { name: string; values: Word[] }[] };

const NAME = /^[A-Za-z_]\w*/;
/** What the shell's own words need before them (the block they are in), and the block it is after them; "": over. */
const BLOCK: Readonly<Record<string, readonly [from: string | null, to: string]>> = {
  if: [null, "if"], then: ["if", "then"], elif: ["then", "if"], else: ["then", "else"], while: [null, "while"], until: [null, "while"], do: ["while", "do"], "{": [null, "{"],
  fi: ["then|else", ""], done: ["do", ""], "}": ["{", ""],
};
/** In zsh's `${(…)x}`: split in lines, sorted, once each, keys, values. Not `e`, `P`, `%`: those run or rename. */
const FLAGS = /^\([fuokvOn@]+\)/;

class Unread extends Error {}

export function readShell(source: string): Read | null {
  // What a terminal or an editor shows otherwise than the shell reads it.
  if (/[\u0000-\u0008\u000b-\u001f\u007f-\u00a0\u1680\u2000-\u200f\u2028-\u202f\u205f-\u206f\u3000\ufeff]/.test(source)) return null;
  const r = new Reader(source);
  try { r.list(""); return { commands: r.commands, loops: r.loops }; } catch (err) { if (err instanceof Unread) return null; throw err; }
}

/** What is so at a place, whatever happened before it: the names given a value, and that the shell is zsh (it got past a
 *  `${(f)x}`, at which bash gives up the whole command). */
type Known = { readonly set: ReadonlySet<string>; readonly zsh: boolean };

class Reader {
  readonly commands: Simple[] = [];
  readonly loops: Read["loops"] = [];
  private i = 0;
  private heredocs: { end: string; raw: boolean }[] = [];
  /** How many `$(…)` this is in. */
  private inside = 0;
  private known: Known = { set: new Set(), zsh: false };

  constructor(private readonly s: string) {}

  private no(): never { throw new Unread(); }
  private at(t: string): boolean { return this.s.startsWith(t, this.i); }

  /** Commands up to `end` (`)`, or the text's end), which is taken. */
  list(end: "" | ")"): void {
    let cmd: { assigns: { name: string; values: Word[]; plain: boolean }[]; words: Word[] } = { assigns: [], words: [] };
    const blocks: { kind: string; before: Known }[] = [];
    // `filled`: a command stands here; `pending`: one has to come (after `&&`, `|`, `then` …); `same`: on this very line.
    let filled = false, pending = false, same = false, any = false;
    // What was known where this line of `&&`, `||` and `|` began, and whether what comes in it may not happen.
    // `either`: after `||`, where a command may have been passed over and the next one not; and after `|`, whose last
    // side is a shell of its own in bash and not in zsh (review #4698).
    let from = this.known, maybe = false, either = false;
    const over = () => {
      if (cmd.assigns.length && !cmd.words.length) this.known = { ...this.known, set: new Set([...this.known.set, ...cmd.assigns.filter((a) => a.plain).map((a) => a.name)]) };
      if (cmd.words.length || cmd.assigns.length) this.commands.push({ assigns: cmd.assigns.map(({ name, values }) => ({ name, values })), words: cmd.words });
      if (either) this.known = from;
      cmd = { assigns: [], words: [] }; filled = false;
    };
    /** The line is over: what only may have happened in it is not known after it. */
    const ended = (behind = false) => { over(); if (maybe || behind) this.known = from; from = this.known; maybe = either = false; pending = same = false; };
    for (;;) {
      this.blank();
      const c = this.s[this.i];
      if (c === undefined || c === ")") {
        if ((c === ")") !== (end === ")") || this.heredocs.length || pending || blocks.length || !(any || filled)) this.no();
        if (c) this.i += 1;
        over(); return;
      }
      if (c === "\n") {
        this.i += 1;
        if (filled) ended(); else if (same) this.no();
        this.bodies(); continue;
      }
      if (c === "#") { this.comment(); continue; }
      if (this.at("&>")) { this.i += this.at("&>>") ? 3 : 2; this.target(); filled = any = true; continue; }
      if (c === ";" || c === "&" || c === "|") {
        if (!filled || this.at(";;") || this.at(";&") || this.at(";|") || this.at("&|") || this.at("&!") || this.at("|&")) this.no();   // (`|&`: not in bash 3)
        if (this.at("&&") || this.at("||")) {
          if (this.at("||")) either = true;
          this.i += 2; over(); maybe = true; pending = true; continue;
        }
        if (c === "|") {
          // Each side of it is a shell of its own.
          this.i += 1; over(); this.known = from; maybe = either = true; pending = true; continue;
        }
        if (c === "&" && cmd.assigns.length && !cmd.words.length) this.no();   // an error in zsh
        this.i += 1; ended(c === "&"); continue;
      }
      // After `for … in …;` comes `do`.
      const top = blocks.at(-1);
      if (top?.kind === "for" && !/^do(?=\s)/.test(this.s.slice(this.i, this.i + 3))) this.no();
      if (c === "(") {
        // A subshell, where a command begins; `((`, a function's `()`, zsh's qualifiers: not read.
        if (filled || this.at("((")) this.no();
        const before = this.known;
        this.i += 1; this.list(")"); this.known = before; this.after(); filled = any = true; pending = same = false; continue;
      }
      if (this.redirect()) { filled = any = true; continue; }
      const start = this.i;
      if (!cmd.words.length) {
        const m = /^([A-Za-z_]\w*)(\+?)=/.exec(this.s.slice(this.i, this.i + 200));
        if (m) {
          this.i += m[0].length;
          let values: Word[];
          if (this.at("(")) { this.i += 1; values = this.array(); } else values = [this.word(true)];
          cmd.assigns.push({ name: m[1]!, values, plain: !m[2] });
          filled = any = true; pending = same = false;
          continue;
        }
      }
      const w = this.word();
      const bare = this.s.slice(start, this.i);   // a word of the shell's is one only without quotes
      if (!filled) {
        const block = Object.hasOwn(BLOCK, bare) ? BLOCK[bare]! : null;
        if (block) {
          const [needs, to] = block;
          if (needs === null) { blocks.push({ kind: to, before: this.known }); if (maybe) blocks.at(-1)!.before = from; pending = any = true; same = false; from = this.known; maybe = either = false; continue; }
          // (Something has to stand in the block it ends.)
          const now = blocks.at(-1);
          if (!now || pending || !(needs.split("|").includes(now.kind) || (bare === "do" && now.kind === "for"))) this.no();
          if (to) { now.kind = to; from = this.known; maybe = either = false; pending = true; if (bare !== "do" && bare !== "then") this.known = from = now.before; continue; }
          blocks.pop(); this.known = from = now.before; maybe = either = false;
          this.after(); filled = true; continue;
        }
        if (bare === "for") {
          const before = this.known;
          this.loop(); blocks.push({ kind: "for", before: maybe ? from : before }); from = this.known; maybe = either = false;
          filled = any = true; pending = same = false; continue;
        }
        if (bare === "[[") { this.test(); this.after(); filled = any = true; pending = same = false; continue; }
        if (bare === "!" || bare === "time") { if (same) this.no(); pending = same = true; continue; }
        if (["case", "select", "function", "coproc", "repeat", "foreach", "esac"].includes(bare)) this.no();
      }
      if (bare === "}" || bare === "{") this.no();   // an error in zsh, a word in bash
      cmd.words.push(w); filled = any = true; pending = same = false;
    }
  }

  /** After `)`, `}`, `done`, `fi`, `]]` only a redirection, a separator or an end may come. */
  private after(): void {
    for (;;) {
      this.blank();
      if (this.redirect()) continue;
      const c = this.s[this.i];
      if (c === undefined || /[;&|\n)]/.test(c)) return;
      this.no();
    }
  }

  private blank(): void { for (;;) { if (this.s[this.i] === " " || this.s[this.i] === "\t") this.i += 1; else if (this.at("\\\n")) this.i += 2; else return; } }

  /** (Whether `#` begins one is a setting in zsh: one that would say nothing as words either is passed over.) */
  private comment(): void {
    const end = this.s.indexOf("\n", this.i);
    const text = this.s.slice(this.i, end < 0 ? undefined : end);
    if (/[;&|`$()<>]/.test(text)) this.no();
    this.i += text.length;
  }

  private loop(): void {
    this.blank();
    const name = NAME.exec(this.s.slice(this.i, this.i + 200))?.[0] ?? this.no();
    this.i += name.length; this.blank();
    if (!/^in[ \t]/.test(this.s.slice(this.i, this.i + 3))) this.no();
    this.i += 2;
    const values: Word[] = [];
    for (;;) {
      this.blank();
      const c = this.s[this.i];
      if (c === ";" || c === "\n") break;
      if (c === undefined || /[&|()<>#]/.test(c)) this.no();
      values.push(this.word());
    }
    this.loops.push({ name, values });
    this.known = { ...this.known, set: new Set([...this.known.set, name]) };
  }

  /** `[[ … ]]`: compares, runs nothing but what its words do. */
  private test(): void {
    for (;;) {
      this.blank();
      if (this.i >= this.s.length || this.s[this.i] === "\n") this.no();
      const op = /^(?:&&|\|\||[<>](?!\()|!(?=\s)|=~)/.exec(this.s.slice(this.i, this.i + 3))?.[0];
      if (op === "=~") this.no();
      if (op) { this.i += op.length; continue; }
      const from = this.i;
      this.word();
      if (this.s.slice(from, this.i) === "]]") return;
    }
  }

  private array(): Word[] {
    const values: Word[] = [];
    for (;;) {
      while (/[ \t\n]/.test(this.s[this.i] ?? "")) this.i += 1;
      const c = this.s[this.i];
      if (c === ")") { this.i += 1; return values; }
      if (c === undefined || /[;&|(<>#[]/.test(c)) this.no();
      values.push(this.word());
    }
  }

  private redirect(): boolean {
    const m = /^\d?(?:<<<|<<-?|>>|>\||>&|<&|>|<)/.exec(this.s.slice(this.i, this.i + 5))?.[0];
    if (!m) return false;
    this.i += m.length;
    if (this.at("(") || this.at("!")) this.no();   // `<(…)`, `>(…)`
    if (/<<-?$/.test(m) && !m.endsWith("<<<")) {
      this.blank();
      const h = /^(?:'(\w+)'|"(\w+)"|(\w+))(?=[\s;&|)]|$)/.exec(this.s.slice(this.i, this.i + 100)) ?? this.no();
      if (m.endsWith("-")) this.no();
      this.i += h[0].length;
      this.heredocs.push({ end: (h[1] ?? h[2] ?? h[3])!, raw: h[3] === undefined });
      return true;
    }
    this.target();
    return true;
  }

  private target(): void { this.blank(); if (!this.word().text) this.no(); }

  private bodies(): void {
    for (const { end, raw } of this.heredocs.splice(0)) {
      const from = this.i;
      for (;;) {
        if (this.i >= this.s.length) this.no();
        const stop = this.s.indexOf("\n", this.i), line = this.s.slice(this.i, stop < 0 ? undefined : stop);
        const body = this.s.slice(from, this.i);
        this.i = stop < 0 ? this.s.length : stop + 1;
        if (line !== end) { if (stop < 0) this.no(); continue; }
        // (bash 3 looks for quotes and brackets in it when it is in a `$(…)`, and may end that elsewhere.)
        if (this.inside && /["'()\\`]/.test(body)) this.no();
        // Its own expansions run as well.
        if (!raw && /[`\\]|\$[^A-Za-z_\s]/.test(body)) this.no();
        break;
      }
    }
  }

  private word(empty = false): Word {
    const w: Word = { text: "", fixed: true, names: [], set: true, splits: false, glob: false };
    const from = this.i;
    for (;;) {
      const c = this.s[this.i];
      if (c === undefined || /[\s;&|)<>]/.test(c)) break;
      if (c === "(" || c === "`") this.no();   // a function, a glob's qualifiers, an older substitution
      if (c === "'") {
        const end = this.s.indexOf("'", this.i + 1);
        if (end < 0) this.no();
        w.text += this.s.slice(this.i + 1, end); this.i = end + 1; continue;
      }
      if (c === "\"") { this.i += 1; this.quoted(w); continue; }
      if (c === "\\") { const n = this.s[this.i + 1]; if (n === undefined) this.no(); if (n !== "\n") w.text += n; this.i += 2; continue; }
      if (c === "$") { this.expand(w); continue; }
      if (/[*?[\]{}]/.test(c)) w.glob = true;
      w.text += c; this.i += 1;
    }
    if (this.i === from && !empty) this.no();
    // `=ls` is a program's path in zsh (a line of `====` is only an error there).
    if (!empty && /^=[^=]/.test(this.s.slice(from, this.i))) this.no();
    return w;
  }

  private quoted(w: Word): void {
    for (;;) {
      const c = this.s[this.i];
      if (c === undefined || c === "`") this.no();
      if (c === "\"") { this.i += 1; return; }
      if (c === "\\") { const n = this.s[this.i + 1]; if (n === undefined) this.no(); if (n !== "\n") w.text += /["$`\\]/.test(n!) ? n : `\\${n}`; this.i += 2; continue; }
      if (c === "$") { this.expand(w, true); continue; }
      w.text += c; this.i += 1;
    }
  }

  private expand(w: Word, inQuotes = false): void {
    const rest = this.s.slice(this.i + 1, this.i + 400);
    if (!inQuotes && !this.known.zsh) w.splits = true;
    const taken = (name: string) => { w.names.push(name); w.text += "\0"; if (!this.known.set.has(name)) w.set = false; };
    const name = NAME.exec(rest)?.[0];
    if (name) {
      this.i += 1 + name.length;
      // (`$x[…]` is an element in zsh, two things in bash.)
      if (this.at("[")) this.no();
      taken(name); return;
    }
    if (/^[?#$!\d]/.test(rest)) { this.i += 2; w.fixed = false; w.text += "\0"; return; }
    if (rest.startsWith("((")) {
      // Sums: names and numbers only.
      const m = /^\(\(([\w\s+\-*/%<>=(),$#{}]*?)\)\)/.exec(rest) ?? this.no();
      if (/\$\(/.test(m[1]!)) this.no();
      this.i += 1 + m[0].length; w.fixed = false; w.text += "\0"; return;
    }
    if (rest.startsWith("(")) { this.i += 2; const kept = this.heredocs.splice(0), before = this.known; this.inside += 1; this.list(")"); this.inside -= 1; this.heredocs = kept; this.known = before; w.fixed = false; w.text += "\0"; return; }
    if (rest.startsWith("{")) {
      let inside = rest.slice(1);
      const flags = FLAGS.exec(inside)?.[0] ?? "";
      inside = inside.slice(flags.length);
      const m = /^(#?)([A-Za-z_]\w*)(?:\[(?:[@*]|-?\d+|\$\w+|\$\(\(\w+[+-]\d+\)\))(?:,(?:-?\d+|\$\w+))?\])?(?::[-?][\w./ -]*)?\}/.exec(inside) ?? this.no();
      this.i += 2 + flags.length + m[0].length;
      if (flags) this.known = { ...this.known, zsh: true };
      if (flags || m[0] !== `${m[2]}}`) { w.fixed = false; w.text += "\0"; } else taken(m[2]!);
      return;
    }
    // `$` by itself, as at a pattern's end. (`$'…'` and `$"…"`: in quotes there is no such thing.)
    if (!inQuotes && /^["']/.test(rest)) this.no();
    if (rest === "" || /^[\s"'/|).,;:]/.test(rest)) { w.text += "$"; w.splits = w.splits && w.text.includes("\0"); this.i += 1; return; }
    this.no();
  }
}

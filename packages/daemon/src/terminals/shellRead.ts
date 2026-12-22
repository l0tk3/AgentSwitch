/** Reads a shell command into the simple commands it is made of (terminals/bypassAsk.ts), or not at all: only the plain
 *  part of the language that bash and zsh read alike, and a few of zsh's own ways to split a variable. Anything else —
 *  a function, `case`, a backtick, `$'…'`, an expansion that changes letters — is null, never guessed at. */

/** One word. `text`: what it says, its quotes taken off, an expansion in it as `\0`; `plain`: nothing in it is only
 *  known when it runs, or only names given in this same command with a plain value; `names`: the variables it takes. */
export type Word = { text: string; fixed: boolean; names: string[]; glob: boolean };
export type Simple = { assigns: { name: string; values: Word[] }[]; words: Word[] };
export type Read = { commands: Simple[]; loops: { name: string; values: Word[] }[] };

const NAME = /^[A-Za-z_]\w*/;
/** Words of the shell's own that a command may come after. */
const OPENS = new Set(["then", "do", "else", "elif", "if", "while", "until", "!", "{", "time"]);
const CLOSES = new Set(["done", "fi", "}"]);
/** In zsh's `${(…)x}`: split in lines, sorted, once each, keys, values. Not `e`, `P`, `%`: those run or rename. */
const FLAGS = /^\([fuokvOn@]+\)/;

class Unread extends Error {}

export function readShell(source: string): Read | null {
  // What a terminal or an editor shows otherwise than the shell reads it.
  if (/[\u0000-\u0008\u000b-\u001f\u007f-\u00a0\u1680\u2000-\u200f\u2028-\u202f\u205f-\u206f\u3000\ufeff]/.test(source)) return null;
  const r = new Reader(source.replace(/\\\n/g, ""));
  try { r.list(""); return { commands: r.commands, loops: r.loops }; } catch (err) { if (err instanceof Unread) return null; throw err; }
}

class Reader {
  readonly commands: Simple[] = [];
  readonly loops: Read["loops"] = [];
  private i = 0;
  private heredocs: { end: string; raw: boolean }[] = [];

  constructor(private readonly s: string) {}

  private no(): never { throw new Unread(); }
  private at(t: string): boolean { return this.s.startsWith(t, this.i); }

  /** Commands up to `end` (`)`, or the text's end), which is taken. */
  list(end: "" | ")"): void {
    let cmd: Simple = { assigns: [], words: [] };
    const over = () => { if (cmd.words.length || cmd.assigns.length) this.commands.push(cmd); cmd = { assigns: [], words: [] }; };
    for (;;) {
      this.blank();
      const c = this.s[this.i];
      if (c === undefined) { if (end || this.heredocs.length) this.no(); over(); return; }
      if (c === ")") { if (!end || this.heredocs.length) this.no(); this.i += 1; over(); return; }
      if (c === "\n") { this.i += 1; over(); this.bodies(); continue; }
      if (c === "#") { this.comment(); continue; }
      if (this.at("&>")) { this.i += this.at("&>>") ? 3 : 2; this.target(); continue; }
      if (c === ";" || c === "&" || c === "|") {
        if (this.at(";;") || this.at(";&") || this.at(";|")) this.no();
        this.i += this.at("&&") || this.at("||") || this.at("|&") ? 2 : 1;
        over(); continue;
      }
      if (c === "(") {
        // A subshell, where a command begins; `((`, a function's `()`, zsh's qualifiers: not read.
        if (cmd.words.length || cmd.assigns.length || this.at("((") ) this.no();
        this.i += 1; this.list(")"); this.after(); continue;
      }
      if (this.redirect()) continue;
      const start = this.i;
      if (!cmd.words.length) {
        const m = /^([A-Za-z_]\w*)\+?=/.exec(this.s.slice(this.i, this.i + 200));
        if (m) {
          this.i += m[0].length;
          let values: Word[];
          if (this.at("(")) { this.i += 1; values = this.array(); } else values = [this.word(true)];
          cmd.assigns.push({ name: m[1]!, values });
          continue;
        }
      }
      const w = this.word();
      const bare = this.s.slice(start, this.i);   // a word of the shell's is one only without quotes
      if (!cmd.words.length && !cmd.assigns.length) {
        if (OPENS.has(bare)) continue;
        if (CLOSES.has(bare)) { this.after(); continue; }
        if (bare === "for") { this.loop(); continue; }
        if (bare === "[[") { this.test(); this.after(); continue; }
        if (["case", "select", "function", "coproc", "repeat", "foreach", "esac"].includes(bare)) this.no();
      }
      cmd.words.push(w);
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

  private blank(): void { while (this.s[this.i] === " " || this.s[this.i] === "\t") this.i += 1; }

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
        // Its own expansions run as well.
        if (!raw && /[`\\]|\$[^A-Za-z_\s]/.test(body)) this.no();
        break;
      }
    }
  }

  private word(empty = false): Word {
    const w: Word = { text: "", fixed: true, names: [], glob: false };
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
      if (c === "\\") { const n = this.s[this.i + 1]; if (n === undefined || n === "\n") this.no(); w.text += n; this.i += 2; continue; }
      if (c === "$") { this.expand(w); continue; }
      if (/[*?[\]{}]/.test(c)) w.glob = true;
      w.text += c; this.i += 1;
    }
    if (this.i === from && !empty) this.no();
    return w;
  }

  private quoted(w: Word): void {
    for (;;) {
      const c = this.s[this.i];
      if (c === undefined || c === "`") this.no();
      if (c === "\"") { this.i += 1; return; }
      if (c === "\\") { const n = this.s[this.i + 1]; if (n === undefined) this.no(); w.text += /["$`\\]/.test(n!) ? n : `\\${n}`; this.i += 2; continue; }
      if (c === "$") { this.expand(w, true); continue; }
      w.text += c; this.i += 1;
    }
  }

  private expand(w: Word, inQuotes = false): void {
    const rest = this.s.slice(this.i + 1, this.i + 400);
    const taken = (name: string) => { w.names.push(name); w.text += "\0"; };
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
    if (rest.startsWith("(")) { this.i += 2; const kept = this.heredocs.splice(0); this.list(")"); this.heredocs = kept; w.fixed = false; w.text += "\0"; return; }
    if (rest.startsWith("{")) {
      let inside = rest.slice(1);
      const flags = FLAGS.exec(inside)?.[0] ?? "";
      inside = inside.slice(flags.length);
      const m = /^(#?)([A-Za-z_]\w*)(?:\[(?:[@*]|-?\d+|\$\w+|\$\(\(\w+[+-]\d+\)\))(?:,(?:-?\d+|\$\w+))?\])?(?::[-?][\w./ -]*)?\}/.exec(inside) ?? this.no();
      this.i += 2 + flags.length + m[0].length;
      if (flags || m[0] !== `${m[2]}}`) { w.fixed = false; w.text += "\0"; } else taken(m[2]!);
      return;
    }
    // `$` by itself, as at a pattern's end. (`$'…'` and `$"…"`: in quotes there is no such thing.)
    if (!inQuotes && /^["']/.test(rest)) this.no();
    if (rest === "" || /^[\s"'/|).,;:]/.test(rest)) { w.text += "$"; this.i += 1; return; }
    this.no();
  }
}

/** A file read and written a line at a time, never as one string (user #903): Node can not make a string longer than
 *  about 512 MB (`0x1fffffe8` characters), and a conversation's record can be larger than that. Each line is still a
 *  string of its own; only a single line that long can not be read. */

import { closeSync, openSync, readSync, statSync, writeSync } from "node:fs";

/** Bytes read at a time. */
const CHUNK = 4 << 20;
/** Characters gathered before they are written. */
const BATCH = 8 << 20;

/** Each piece of `path` between newlines, as `text.split("\n")` would give them: the empty ones too, and the one after
 *  the last newline (empty when the file ends with one). `chunk`: bytes read at a time (tests make it small). */
export function eachLine(path: string, fn: (line: string) => void, chunk = CHUNK): void {
  const fd = openSync(path, "r");
  try {
    const buf = Buffer.allocUnsafe(chunk);
    let pending: Buffer[] = [];
    const take = (tail: Buffer) => {
      const bytes = pending.length ? Buffer.concat([...pending, tail]) : tail;
      pending = [];
      let line: string;
      try { line = bytes.toString("utf8"); } catch { throw new Error(`${path} has a line of ${bytes.length} bytes, too long to read`); }
      fn(line);
    };
    for (;;) {
      const n = readSync(fd, buf, 0, chunk, null);
      if (n === 0) break;
      const view = buf.subarray(0, n);
      let from = 0;
      for (let nl = view.indexOf(10, from); nl !== -1; nl = view.indexOf(10, from)) {
        take(view.subarray(from, nl));
        from = nl + 1;
      }
      if (from < n) pending.push(Buffer.from(view.subarray(from)));
    }
    take(Buffer.alloc(0));
  } finally {
    closeSync(fd);
  }
}

/** The lines of `path` with something in them. */
export function readLines(path: string, chunk = CHUNK): string[] {
  const out: string[] = [];
  eachLine(path, (line) => { if (/\S/.test(line)) out.push(line); }, chunk);
  return out;
}

/** Writes to a file in batches, so what is written is never joined into one string. */
export class LineWriter {
  private readonly fd: number;
  private parts: string[] = [];
  private size = 0;

  constructor(path: string, options: { readonly flag?: string; readonly mode?: number } = {}) {
    this.fd = openSync(path, options.flag ?? "w", options.mode ?? 0o666);
  }

  write(text: string): void {
    if (text.length >= BATCH) { this.flush(); writeSync(this.fd, text); return; }
    this.parts.push(text);
    this.size += text.length;
    if (this.size >= BATCH) this.flush();
  }

  close(): void {
    try { this.flush(); } finally { closeSync(this.fd); }
  }

  private flush(): void {
    if (!this.parts.length) return;
    writeSync(this.fd, this.parts.join(""));
    this.parts = [];
    this.size = 0;
  }
}

/** `lines`, each followed by a newline, written to `path`. */
export function writeLines(path: string, lines: Iterable<string>, options: { readonly flag?: string; readonly mode?: number } = {}): void {
  const out = new LineWriter(path, options);
  try { for (const line of lines) { out.write(line); out.write("\n"); } } finally { out.close(); }
}

/** `line` added at the end of `path`, after a newline if its last line has none. */
export function appendLine(path: string, line: string): void {
  let size = 0;
  try { size = statSync(path).size; } catch { /* not there: made */ }
  const fd = openSync(path, "a+");
  try {
    let lead = "";
    if (size > 0) {
      const last = Buffer.alloc(1);
      readSync(fd, last, 0, 1, size - 1);
      if (last[0] !== 10) lead = "\n";
    }
    writeSync(fd, `${lead}${line}\n`);
  } finally {
    closeSync(fd);
  }
}

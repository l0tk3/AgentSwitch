/** A file read and written a line at a time (util/lines.ts; user #903: a record larger than Node's longest string). */

import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, statSync, writeFileSync, writeSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { appendPiBranch, cutBeforeHanded, readRecord, writeCut, type PiCut } from "../src/rooms/rewind.js";
import { appendLine, eachLine, readLines, writeLines } from "../src/util/lines.js";

const dir = () => mkdtempSync(join(tmpdir(), "as-lines-"));

describe("a file a line at a time", () => {
  const texts = ["", "\n", "a", "a\n", "a\nb", "a\n\nb\n", "\n\n", "汉字\n√ ünï\r\nlast", `${"x".repeat(50)}\n${"字".repeat(40)}\n`];

  it("gives the pieces split would, whatever the chunk (a line, or a character, cut between reads)", () => {
    const d = dir();
    for (const [i, text] of texts.entries()) {
      const file = join(d, `${i}.txt`);
      writeFileSync(file, text);
      for (const chunk of [1, 2, 3, 7, 64, 1 << 20]) {
        const got: string[] = [];
        eachLine(file, (l) => got.push(l), chunk);
        expect(got, `${JSON.stringify(text)} by ${chunk}`).toEqual(text.split("\n"));
        expect(readLines(file, chunk)).toEqual(text.split("\n").filter((l) => l.trim()));
      }
    }
  });

  it("writes lines in batches and adds a line after a newline only where one is missing", () => {
    const d = dir();
    const file = join(d, "out.jsonl");
    writeLines(file, ["one", "二", "x".repeat(9 << 20)], { mode: 0o600 });
    expect(readFileSync(file, "utf8")).toBe(`one\n二\n${"x".repeat(9 << 20)}\n`);
    expect(statSync(file).mode & 0o777).toBe(0o600);
    appendLine(file, "next");
    expect(readFileSync(file, "utf8").endsWith(`x\nnext\n`)).toBe(true);
    const bare = join(d, "bare.jsonl");
    writeFileSync(bare, "{\"a\":1}");
    appendLine(bare, "{\"b\":2}");
    expect(readFileSync(bare, "utf8")).toBe("{\"a\":1}\n{\"b\":2}\n");
    const none = join(d, "none.jsonl");
    appendLine(none, "first");
    expect(readFileSync(none, "utf8")).toBe("first\n");
  });

  it("a record read in small pieces is cut as one read whole", () => {
    const d = dir();
    const file = join(d, "rec.jsonl");
    const line = (o: object) => JSON.stringify(o);
    const big = "字".repeat(5000);
    writeFileSync(file, [
      line({ type: "user", uuid: "u1", sessionId: "s", timestamp: new Date(0).toISOString(), message: { role: "user", content: `start ${big}` } }),
      line({ type: "user", uuid: "u2", sessionId: "s", timestamp: new Date(1000).toISOString(), message: { role: "user", content: "[Room r · #3]\nFrom: @you\n\nhi" } }),
      line({ type: "assistant", uuid: "a2", sessionId: "s", timestamp: new Date(2000).toISOString(), message: { id: "m", role: "assistant", content: [{ type: "text", text: "ok" }] } }),
    ].join("\n"));
    const lines = readRecord(file, 17);
    expect(lines).toEqual(readFileSync(file, "utf8").split("\n"));
    const cut = cutBeforeHanded(lines, "r", 3)!;
    expect(cut.line).toBe(1);
    const made = writeCut(file, lines, cut.line);
    const kept = readRecord(made.path);
    expect(kept).toHaveLength(1);
    expect(JSON.parse(kept[0]!).sessionId).toBe(made.id);
    expect(JSON.parse(kept[0]!).message.content).toBe(`start ${big}`);
  });

  // Over Node's longest string (0x1fffffe8 characters): only with AGENTSWITCH_BIG_TESTS=1, it writes ~560 MB.
  it.runIf(process.env.AGENTSWITCH_BIG_TESTS === "1")("a record larger than one string can be is read, cut and added to", () => {
    const d = dir();
    try { huge(d); } finally { rmSync(d, { recursive: true, force: true }); }
  }, 300_000);
});

function huge(d: string): void {
  const file = join(d, "huge.jsonl");
  const fd = openSync(file, "w");
  const filler = JSON.stringify({ type: "user", sessionId: "s", toolUseResult: { stdout: "y".repeat(4 << 20) }, message: { role: "user", content: [{ type: "tool_result", content: "z" }] } });
  try {
    writeSync(fd, `${JSON.stringify({ type: "user", uuid: "u1", sessionId: "s", timestamp: new Date(0).toISOString(), message: { role: "user", content: "start" } })}\n`);
    for (let i = 0; i < 134; i++) writeSync(fd, `${filler}\n`);
    writeSync(fd, `${JSON.stringify({ type: "user", uuid: "u2", sessionId: "s", timestamp: new Date(1000).toISOString(), message: { role: "user", content: "[Room r · #3]\nhi" } })}\n`);
    writeSync(fd, `${JSON.stringify({ type: "assistant", uuid: "a2", sessionId: "s", message: { id: "m", role: "assistant", content: [{ type: "text", text: "ok" }] } })}`);
  } finally { closeSync(fd); }
  expect(statSync(file).size).toBeGreaterThan(0x1fffffe8);
  expect(() => readFileSync(file, "utf8")).toThrow(/string longer than/);
  const lines = readRecord(file);
  expect(lines).toHaveLength(137);
  const cut = cutBeforeHanded(lines, "r", 3)!;
  expect(cut.line).toBe(135);
  const made = writeCut(file, lines, cut.line);
  expect(statSync(made.path).size).toBeGreaterThan(0x1fffffe8);
  appendPiBranch(file, { line: 0, handed: [], at: null, first: [], parent: "p", leaf: "l" } satisfies PiCut);
  const last: string[] = [];
  eachLine(file, (l) => { if (l) last[0] = l; });
  expect(JSON.parse(last[0]!)).toMatchObject({ type: "branch_summary", parentId: "p", fromId: "l" });
}

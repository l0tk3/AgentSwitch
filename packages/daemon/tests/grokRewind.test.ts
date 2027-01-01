/** Grok 1.0.122: byte ranges and caches across /rewind (#8285). No CLI or model required. */
import { appendFileSync, mkdirSync, mkdtempSync, renameSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it } from "vitest";
import { grokLiveRanges } from "../src/sessions/grok.js";
import { SessionMonitor } from "../src/sessions/monitor.js";
import { readRecord, readStep } from "../src/sessions/record.js";
import { SessionSearch } from "../src/sessions/search.js";

const roots: string[] = [];
afterEach(() => { for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true }); });
function session(body: string) {
  const root = mkdtempSync(join(tmpdir(), "grok-rw-"));
  roots.push(root);
  const grokSessions = join(root, "sessions");
  const dir = join(grokSessions, encodeURIComponent("/work/test"), "grok-rewind");
  mkdirSync(dir, { recursive: true });
  const path = join(dir, "updates.jsonl");
  writeFileSync(path, body);
  const monitor = new SessionMonitor({
    claudeProjects: join(root, "claude"), codexSessions: join(root, "codex"),
    opencodeDb: join(root, "missing.db"), grokSessions, excluded: [],
  });
  return { path, monitor };
}

const line = (sessionUpdate: string, fields: object) => JSON.stringify({ params: { update: { sessionUpdate, ...fields } } }) + "\n";
const user = (promptIndex: number, text: string) => line("user_message_chunk", { content: { type: "text", text }, _meta: { promptIndex } });
const turn = (i: number, text: string) => user(i, text) + line("agent_message_chunk", { content: { type: "text", text: "ok-" + text } }) + line("turn_completed", {});
const rewind = (index: number) => line("rewind_marker", { target_prompt_index: index });

it("retains split UTF-8 and exact offsets across multiple 256 KiB chunks, including an unterminated marker", () => {
  const prefix = turn(0, "保留");
  const split = turn(1, "撤销".repeat(150_000));
  const suffix = turn(1, "重写");
  const { path } = session(prefix + split + rewind(1).trimEnd());
  const end = Buffer.byteLength(prefix);
  expect(grokLiveRanges(path).ranges).toEqual([{ start: 0, end }]);
  const start = statSync(path).size + 1;
  appendFileSync(path, "\n" + suffix);
  expect(grokLiveRanges(path).ranges).toEqual([{ start: 0, end }, { start, end: start + Buffer.byteLength(suffix) }]);
  expect(readRecord("grok", path)?.items.filter(x => x.type === "user").map(x => x.text)).toEqual(["保留", "重写"]);
});

it.each(["replace", "rewrite"])("invalidates equal-size Grok search hits and excerpts after %s", async (how) => {
  const body = turn(0, "keep") + turn(1, "drop");
  const after = body + rewind(1);
  const { path, monitor } = session(body + " ".repeat(rewind(1).length - 1) + "\n");
  const search = new SessionSearch(monitor);
  const size = statSync(path).size;
  expect(await search.search("drop")).toHaveLength(1);
  if (how === "replace") {
    writeFileSync(path + ".new", after);
    renameSync(path + ".new", path);
  } else {
    writeFileSync(path, after);
    utimesSync(path, new Date(), new Date(Date.now() - 5000));
  }
  expect(statSync(path).size).toBe(size);
  expect(await search.search("drop")).toEqual([]);
  expect((await search.search("keep"))[0]?.excerpt).toBe("keep ok-keep");
  appendFileSync(path, turn(1, "new"));
  expect((await search.search("new"))[0]?.excerpt).toBe("keep ok-keep new ok-new");
});

it("completes a partial line once, but never appends to words from a replaced file", async () => {
  const partial = user(1, "finish");
  const { path, monitor } = session(turn(0, "first") + partial.slice(0, -2));
  const search = new SessionSearch(monitor);
  expect(await search.search("finish")).toEqual([]);
  appendFileSync(path, partial.slice(-2));
  expect((await search.search("first"))[0]?.excerpt).toBe("first ok-first finish");
  writeFileSync(path + ".new", turn(0, "replacement") + turn(1, "longer"));
  renameSync(path + ".new", path);
  expect(await search.search("first")).toEqual([]);
  expect(await search.search("replacement")).toHaveLength(1);
});

it.each([false, true])("pages back past a tool output larger than 32 MiB (rewound: %s)", (rewound) => {
  const history = turn(0, "first") + (rewound ? turn(1, "drop") + rewind(1) : "") + turn(1, "kept");
  const { path } = session(history + '{"params":{"update":{"sessionUpdate":"tool_call_update","rawOutput":"');
  const block = Buffer.alloc(1024 * 1024, 97);
  for (let i = 0; i < 33; i++) appendFileSync(path, block);
  appendFileSync(path, '"}}}\n' + turn(2, "last"));
  const text: string[] = [];
  let before = statSync(path).size;
  for (let i = 0; i < 6; i++) {
    const page = readRecord("grok", path, { before, limit: 2 })!;
    expect(page.cursor).toBeLessThan(before);
    expect(page.items).toHaveLength(2);
    text.unshift(...page.items.map(x => x.type === "work" ? "work" : x.text));
    before = page.cursor;
    if (!page.more) break;
  }
  expect(before).toBe(0);
  expect(text).toEqual(["first", "ok-first", "kept", "ok-kept", "last", "ok-last"]);
});

it("isolates orphan updates that reuse a call ID across a rewind, even with no intervening visible prompt", () => {
  const call = line("tool_call", { toolCallId: "same", title: "shell", rawInput: { command: "pwd" }, _meta: { "x.ai/tool": { name: "run_terminal_command" } } });
  const result = (rawOutput: string) => line("tool_call_update", { toolCallId: "same", status: "completed", rawOutput });
  const { path } = session(user(0, "first") + call + result("original") + turn(1, "drop") + rewind(1) + result("replacement"));
  const works = readRecord("grok", path)!.items.filter(x => x.type === "work");
  expect(works.map(work => work.steps.length)).toEqual([1, 1]);
  expect(works.map(work => readStep("grok", path, { work: work.id, n: 0 })?.out)).toEqual(["original", "replacement"]);
});

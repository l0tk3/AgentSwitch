/** Whether the installed Claude Code and Codex still fit what the service knows of them (user #4189): the real programs,
 *  started by the service as it starts them, in a home folder of their own, against a stand-in for their model on this
 *  Mac that answers with a scripted turn. No model is called, no sign-in, setting or session of yours is read.
 *
 *    env -i HOME=<empty folder> PATH=/usr/bin:/bin:<node's> CLAUDE_BIN=… CODEX_BIN=… node --import tsx scripts/cli_compat_probe.ts
 *
 *  Run it after an agent's update (`PROBE_AGENTS=codex` for one; `PROBE_SCREEN=1` prints the screens). One line for each
 *  thing the service depends on: its start, its hooks, its input read empty and with a draft, a room's message given at
 *  rest and at work, the working state, a turn's end, an interrupted turn. It refuses to run in a home that has either
 *  agent's own folder, so it never starts one with your settings. */
import { existsSync, mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { createServer, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import headless from "@xterm/headless";
import { ensureLocalToken, LocalAuth } from "../src/api/localAuth.js";
import { buildDaemon, listenLocal, type DaemonConfig } from "../src/daemon.js";

const HOME = realpathSync(process.env.HOME ?? "/nowhere");
if (existsSync(join(HOME, ".claude.json")) || existsSync(join(HOME, ".codex")) || existsSync(join(HOME, ".claude"))) { console.error(`${HOME} holds an agent's own folder: give an empty HOME`); process.exit(2); }
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
let bad = 0;
const check = (ok: boolean, what: string, more: unknown = "") => { if (!ok) bad += 1; console.log(`${ok ? "ok  " : "FAIL"} ${what}${more === "" ? "" : `  ${typeof more === "string" ? more : JSON.stringify(more)}`}`); };
const until = async (test: () => unknown, ms = 20_000): Promise<boolean> => { const end = Date.now() + ms; while (Date.now() < end) { if (await test()) return true; await sleep(100); } return Boolean(await test()); };

// ── The stand-in for the model ──────────────────────────────────────────────────────────────────────────────────────
/** Each request's words, newest last; what the next ones are answered with. */
const asked: { path: string; text: string; tools: number }[] = [];
let script: ("tool" | "slow" | "text")[] = [];
let made = 0;
const COMMAND = "echo probe > probe.txt; sleep 3";
const sse = (res: ServerResponse, type: string, data: object) => res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
async function claudeAnswers(res: ServerResponse, how: string) {
  res.writeHead(200, { "content-type": "text/event-stream" });
  sse(res, "message_start", { message: { id: `msg_${++made}`, type: "message", role: "assistant", model: "claude-opus-5-5", content: [], stop_reason: null, usage: { input_tokens: 10, output_tokens: 1 } } });
  if (how === "tool") {
    sse(res, "content_block_start", { index: 0, content_block: { type: "tool_use", id: `toolu_${made}`, name: "Bash", input: {} } });
    sse(res, "content_block_delta", { index: 0, delta: { type: "input_json_delta", partial_json: JSON.stringify({ command: COMMAND, description: "Probe" }) } });
  } else {
    sse(res, "content_block_start", { index: 0, content_block: { type: "text", text: "" } });
    for (let i = 0; i < (how === "slow" ? 60 : 1) && !res.destroyed; i++) { sse(res, "content_block_delta", { index: 0, delta: { type: "text_delta", text: `Answer ${i}. ` } }); if (how === "slow") await sleep(250); }
  }
  sse(res, "content_block_stop", { index: 0 });
  sse(res, "message_delta", { delta: { stop_reason: how === "tool" ? "tool_use" : "end_turn", stop_sequence: null }, usage: { output_tokens: 20 } });
  sse(res, "message_stop", {});
  res.end();
}
async function codexAnswers(res: ServerResponse, how: string, body: any) {
  res.writeHead(200, { "content-type": "text/event-stream" });
  const id = `resp_${++made}`;
  sse(res, "response.created", { response: { id, status: "in_progress", output: [] } });
  let item: Record<string, unknown>;
  if (how === "tool") {
    const shell = (body.tools ?? []).map((t: any) => t.name).find((n: string) => /exec_command|shell/.test(n ?? "")) ?? "exec_command";
    item = { type: "function_call", id: `fc_${made}`, call_id: `call_${made}`, name: shell, arguments: JSON.stringify(shell === "exec_command" ? { cmd: COMMAND } : { command: ["sh", "-c", COMMAND] }), status: "completed" };
    sse(res, "response.output_item.added", { output_index: 0, item: { ...item, status: "in_progress" } });
  } else {
    item = { type: "message", id: `m_${made}`, role: "assistant", status: "completed", content: [{ type: "output_text", text: "Answer.", annotations: [] }] };
    sse(res, "response.output_item.added", { output_index: 0, item: { ...item, status: "in_progress", content: [] } });
    for (let i = 0; i < (how === "slow" ? 60 : 1) && !res.destroyed; i++) { sse(res, "response.output_text.delta", { item_id: item.id, output_index: 0, content_index: 0, delta: `Answer ${i}. ` }); if (how === "slow") await sleep(250); }
  }
  sse(res, "response.output_item.done", { output_index: 0, item });
  sse(res, "response.completed", { response: { id, status: "completed", output: [item], usage: { input_tokens: 10, output_tokens: 20, total_tokens: 30, input_tokens_details: { cached_tokens: 0 }, output_tokens_details: { reasoning_tokens: 0 } } } });
  res.end();
}
const model = createServer((req, res) => {
  const parts: Buffer[] = [];
  req.on("data", (c: Buffer) => parts.push(c));
  req.on("end", () => {
    const path = (req.url ?? "").split("?")[0]!, raw = Buffer.concat(parts).toString("utf8");
    if (path.endsWith("/messages") || path.endsWith("/responses")) {
      let body: any = {}; try { body = JSON.parse(raw); } catch { /* compressed or empty */ }
      const tools = (body.tools ?? []).length;
      asked.push({ path, text: raw, tools });
      // A small call beside the turn (a title, a check): no tools with it, or an answer in a form. Answered at once, out of the script.
      const how = tools && body.text?.format?.type !== "json_schema" ? script.shift() ?? "text" : "text";
      return void (path.endsWith("/messages") ? claudeAnswers(res, how) : codexAnswers(res, how, body)).catch(() => res.end());
    }
    if (path.endsWith("/count_tokens")) { res.writeHead(200, { "content-type": "application/json" }); return res.end('{"input_tokens":10}'); }
    res.writeHead(404, { "content-type": "application/json" }); res.end("{}");
  });
});
await new Promise<void>((r) => model.listen(0, "127.0.0.1", r));
const modelUrl = `http://127.0.0.1:${(model.address() as AddressInfo).port}`;

// ── The home folder ─────────────────────────────────────────────────────────────────────────────────────────────────
const KEY = "sk-ant-probe-made-up-key-000000000001";
const work = join(HOME, "work");
for (const d of ["work", ".claude", ".codex"]) mkdirSync(join(HOME, d), { recursive: true });
// A folder named to Claude Code: its sign-in is then looked for under a name of that folder's, never under yours.
process.env.CLAUDE_CONFIG_DIR = join(HOME, ".claude");
writeFileSync(join(HOME, ".claude", ".claude.json"), JSON.stringify({ hasCompletedOnboarding: true, lastOnboardingVersion: "99.0.0", theme: "dark", numStartups: 5, customApiKeyResponses: { approved: [KEY.slice(-20)], rejected: [] } }));
writeFileSync(join(HOME, ".claude", "settings.json"), JSON.stringify({ skipDangerousModePermissionPrompt: true }));
writeFileSync(join(HOME, ".codex", "config.toml"), `model = "gpt-5.5"\nmodel_provider = "probe"\n\n[model_providers.probe]\nname = "Probe"\nbase_url = "${modelUrl}/v1"\nwire_api = "responses"\nenv_key = "PROBE_KEY"\n`);
Object.assign(process.env, { ANTHROPIC_BASE_URL: modelUrl, ANTHROPIC_API_KEY: KEY, PROBE_KEY: "made-up", CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1", TERM: "xterm-256color" });

const home = join(HOME, "as");
mkdirSync(home);
const here = dirname(fileURLToPath(import.meta.url));
const daemon = buildDaemon({ home, targetsPath: resolve(here, "..", "config", "targets.yaml"), port: 0, opencodeBinary: "", terminals: true } as unknown as DaemonConfig);
const token = ensureLocalToken(home);
let port = 0;
const server = await new Promise<{ close(): void }>((done) => { const s = listenLocal(daemon, 0, (i: AddressInfo) => { port = i.port; done(s); }, new LocalAuth(token)); });
daemon.setLocalPort(port);
const call = async (method: string, path: string, body?: unknown) => {
  const res = await fetch(`http://127.0.0.1:${port}${path}`, { method, headers: { authorization: `Bearer ${token}`, ...(body ? { "content-type": "application/json" } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
  return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
};
/** What the terminal's screen shows, as a screen of ours draws it. */
function follow(id: string) {
  const term = new headless.Terminal({ cols: 120, rows: 40, allowProposedApi: true, scrollback: 500 });
  const ctl = new AbortController();
  void (async () => {
    const res = await fetch(`http://127.0.0.1:${port}/terminals/${id}/stream`, { headers: { authorization: `Bearer ${token}` }, signal: ctl.signal });
    let buf = "";
    for await (const chunk of res.body as unknown as AsyncIterable<Uint8Array>) {
      buf += Buffer.from(chunk).toString("utf8");
      for (let cut: number; (cut = buf.indexOf("\n\n")) >= 0;) {
        const frame = buf.slice(0, cut); buf = buf.slice(cut + 2);
        if (!/^event: (snapshot|output)$/m.test(frame)) continue;
        const data = JSON.parse(frame.split("\n").filter((l) => l.startsWith("data: ")).map((l) => l.slice(6)).join("\n")) as { data?: string };
        if (typeof data.data === "string") term.write(data.data);
      }
    }
  })().catch(() => undefined);
  const lines = () => { const b = term.buffer.active; return Array.from({ length: term.rows }, (_, y) => b.getLine(b.baseY + y)?.translateToString(true) ?? ""); };
  return { text: () => lines().join("\n"), stop: () => ctl.abort() };
}

// No gateway between the agents and the stand-in: nothing here is secret.
await call("PATCH", "/redaction/settings", { enabled: false });

for (const harness of (process.env.PROBE_AGENTS ?? "claude-code,codex").split(",")) {
  console.log(`\n== ${harness}`);
  let id = "", screen: ReturnType<typeof follow> | null = null;
  const text = () => screen?.text() ?? "";
  const type = (keys: string) => call("POST", `/terminals/${id}/write`, { data: keys });
  const info = async () => (await call("GET", `/terminals/${id}`)).json.terminal as Record<string, any>;
  const show = async (why: string) => { if (process.env.PROBE_SCREEN) console.log(`-- ${why}\n${text().split("\n").filter((l) => l.trim()).slice(-22).map((l) => `   │${l.slice(0, 150)}`).join("\n")}`); };
  // A question of its own at the start (a new model, say) is a list the service reads; the second answer leaves things as they are.
  const opening = async (tell: boolean) => {
    if ((await info()).sayBlocked !== "屏幕上有选项列表") return;
    if (tell) { await show("a question at the start"); check(Boolean((await info()).choices), "its question at the start is read as choices", (await info()).choices); }
    await type("\x1b[B"); await sleep(400); await type("\r"); await sleep(2500);
  };
  try {
    const t = await call("POST", "/terminals", { harness, cwd: work, mode: "bypass", cols: 120, rows: 40 });
    if (t.status !== 201) { check(false, "starts", { status: t.status, ...t.json }); continue; }
    id = t.json.terminal.id;
    screen = follow(id);
    check(await until(async () => (await info()).status === "idle" && !(await info()).choices), "starts and comes to rest, asking nothing", { choices: (await info()).choices ?? null });
    await sleep(2500);
    await opening(true);
    await show("at rest");
    check((await info()).hooks === true, "has its hooks");
    check((await info()).sayBlocked == null, "its input is read as empty", { sayBlocked: (await info()).sayBlocked ?? null });

    await type("half a thought");
    await sleep(800);
    await show("with a draft");
    check((await info()).sayBlocked === "输入框里有字", "its input is read as holding a draft", { sayBlocked: (await info()).sayBlocked ?? null });
    for (let i = 0; i < 14; i++) await type("\x7f");
    await sleep(800);
    check((await info()).sayBlocked == null, "emptied, it is read as empty again", { sayBlocked: (await info()).sayBlocked ?? null });

    // A room's message at rest wakes it; a tool runs; the turn ends.
    const room = await call("POST", "/rooms", { name: `Probe ${harness}`, terminals: [id] });
    const rid = room.json.room?.id ?? room.json.id;
    const seat = (await call("GET", `/rooms/${rid}`)).json.seats?.find((s: any) => s.terminal === id)?.handle;
    check(Boolean(rid && seat), "sits in a room", { seat });
    script = ["tool", "slow", "text"];
    const from = asked.length;
    await call("POST", `/rooms/${rid}/messages`, { text: `@${seat} PROBE-ONE please` });
    check(await until(() => asked.slice(from).some((a) => a.text.includes("PROBE-ONE")), 25_000), "a room's message at rest reaches its model");
    check(await until(async () => (await info()).status === "working", 5_000), "is working");
    check(await until(async () => (await info()).activity?.tool, 5_000), "says which tool it uses", (await info()).activity);
    // At work: the next message goes in at its next step or when the turn ends.
    await call("POST", `/rooms/${rid}/messages`, { text: `@${seat} PROBE-TWO too` });
    check(await until(async () => text().includes("Answer 3"), 15_000), "goes on after the tool");
    await show("at work");
    check((await info()).status === "working", "still working while it answers", { progress: (await info()).progress });
    check(await until(() => asked.some((a) => a.text.includes("PROBE-TWO")), 40_000), "a message at work reaches its model", { atItsNextStep: asked.findIndex((a) => a.text.includes("PROBE-TWO")) - from });
    check(await until(async () => (await info()).status === "idle", 40_000), "comes to rest when its turn ends");
    await sleep(1500);
    const rows = (await call("GET", `/rooms/${rid}`)).json;
    check(true, "receipts", rows.receipts);

    // A turn interrupted.
    script = ["slow"];
    await type("go on"); await sleep(300); await type("\r");
    check(await until(async () => (await info()).status === "working", 8_000), "a prompt typed starts a turn");
    await until(async () => text().includes("Answer 2"), 8_000);
    await type("\x1b");
    const pressed = Date.now();
    check(await until(async () => (await info()).status === "idle", 8_000), "Esc interrupts it and it is at rest");
    if ((await info()).status !== "idle") { await until(async () => (await info()).status === "idle", 100_000); console.log(`     at rest after ${Math.round((Date.now() - pressed) / 1000)} s: ${(await info()).status}`); }
    await sleep(1200);
    await show("interrupted");
    check(true, "after the Esc", { sayBlocked: (await info()).sayBlocked ?? null });

    // Words typed while it works: they wait for the turn, or go in at its next step; the turn is not cut short.
    const typedFrom = asked.length;
    script = ["tool", "slow", "text"];
    await type("go on again"); await sleep(300); await type("\r");
    await until(async () => text().includes("Answer 1"), 5_000);
    await type("TYPED-AT-WORK"); await sleep(300); await type("\r");
    await sleep(700);
    await show("typed at work");
    check(await until(() => asked.slice(typedFrom).some((a) => a.text.includes("TYPED-AT-WORK")), 40_000), "words typed at work reach its model", { at: asked.slice(typedFrom).findIndex((a) => a.text.includes("TYPED-AT-WORK")) });
    await until(async () => (await info()).status === "idle", 40_000);
    await show("after the words typed at work");

    // Refused with Esc on its own screen, while the service waits for the answer: the turn is over.
    await call("DELETE", `/terminals/${id}`); screen.stop();
    script = ["tool", "text"];
    const asks = await call("POST", "/terminals", { harness, cwd: work, mode: "manual", cols: 120, rows: 40 });
    id = asks.json.terminal.id; screen = follow(id);
    await until(async () => (await info()).status === "idle", 10_000);
    await sleep(2500);
    await opening(false);
    await type("make a file"); await sleep(300); await type("\r");
    const asksYou = await until(async () => (await info()).status === "waiting", 10_000);
    await show("asked for a permission");
    // Codex runs a harmless command without asking.
    if (harness !== "codex" || asksYou) {
      check(asksYou, "a permission it asks for is the terminal waiting for you", { status: (await info()).status });
      await type("\x1b");
      check(await until(async () => (await info()).status === "idle", 8_000), "refused with Esc, it is at rest", { status: (await info()).status });
      await show("refused with Esc");
    }
  } catch (err) { check(false, "the probe", (err as Error).stack); }
  finally { screen?.stop(); if (id) await call("DELETE", `/terminals/${id}`).catch(() => undefined); }
}
await sleep(500);
server.close(); daemon.close(); model.close();
console.log(bad ? `\n${bad} did not hold` : "\nall hold");
process.exit(bad ? 1 : 0);

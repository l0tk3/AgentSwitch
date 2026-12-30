/** Antigravity CLI as a terminal agent (docs/terminal-v0.md §3 Antigravity; 2026-11-26, user #508): how a terminal
 *  starts it, what the service makes of its status line, its folder trust, its lists, its conversations among the
 *  others, its models and its Chat Room entry. Shapes as `agy` 1.5.17 wrote them on this Mac (a real turn that asked
 *  before a command; scripts/agy_terminal_probe.ts runs the real program). Nothing here starts it or reads `~/.gemini`. */

import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, statSync, writeFileSync } from "node:fs";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { afterEach, describe, expect, it } from "vitest";
import { MODEL_HOSTS } from "../src/vault/modelGate.js";
import { ensureLocalToken, LocalAuth } from "../src/api/localAuth.js";
import { buildDaemon, listenLocal, terminalBinaries, type DaemonConfig } from "../src/daemon.js";
import { AGY_EFFORTS, effortArgs, effortsFor } from "../src/harness/efforts.js";
import { agyFamilies, agyNamed, agyOwnModel, parseAgyModels } from "../src/models/agyModels.js";
import { agyOffer, ModelOffers } from "../src/models/modelOffers.js";
import { agyGeminiDir, agyHome, agyMessages, agyToolCalls, agyTranscript } from "../src/sessions/agy.js";
import { SessionMonitor, type SessionSources } from "../src/sessions/monitor.js";
import { SessionSearch } from "../src/sessions/search.js";
import { Terminal } from "@xterm/headless";
import { AGY_MCP_SERVER, agyDenyRules, agyFirstTyped, agyInputEmpty, agyInputState, agyMcpEntry, agySettings, agyStatus, ensureAgyMcp } from "../src/terminals/agy.js";
import { slashCommands } from "../src/terminals/commands.js";
import { elsewhereCheck, type Proc } from "../src/terminals/elsewhere.js";
import { readRecord, readStep, readStepImage } from "../src/sessions/record.js";
import { probeModels } from "../src/profiles/apiKeys.js";
import { choicesOnScreen, goesOnWith, screenRows, TerminalHost, type Launcher, type TerminalInfo } from "../src/terminals/host.js";
import { AGY_KEYED, agentLauncher, HOOK_SCRIPT } from "../src/terminals/launch.js";
import { agySettingsFile, pretrust, trustInAgy } from "../src/terminals/trustedFolders.js";
import { TARGETS_PATH } from "./helpers.js";

const FAKE = resolve(import.meta.dirname, "fixtures", "fakeTerminalAgent.mjs");
const closers: (() => void)[] = [];
afterEach(() => { for (const c of closers.splice(0)) c(); });

const fakeLauncher = (url: () => string): Launcher => (req) => ({
  file: process.execPath,
  args: [FAKE],
  env: { ...(process.env as Record<string, string>), FAKE_HOOK_SCRIPT: HOOK_SCRIPT, AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: url(), AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken },
  hooks: true,
});

async function until<T>(get: () => T | undefined | null | false, ms = 8000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = get();
    if (v) return v;
    if (Date.now() > end) throw new Error("timed out");
    await new Promise((r) => setTimeout(r, 20));
  }
}

const tmp = (name: string): string => realpathSync(mkdtempSync(join(tmpdir(), `agentswitch-agy-${name}-`)));
const A = "a351c1cc-b89b-4864-b864-b3cdb46bafa8", B = "b351c1cc-b89b-4864-b864-b3cdb46bafa8";

/** What `agy models` printed for this account. */
const MODELS = `Fetching available models...
gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)
gemini-4-hydrogen-xhigh\tGemini 4 Hydrogen (XHigh)
gemini-4-hydrogen-medium\tGemini 4 Hydrogen (Medium)
gemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)
gemini-3.8-flash-high\tGemini 3.8 Flash (High)
gemini-3.8-flash-medium\tGemini 3.8 Flash (Medium)
gemini-3.8-flash-low\tGemini 3.8 Flash (Low)
claude-sonnet-4-6\tClaude Sonnet 4.6 (Thinking)
claude-opus-4-6-thinking\tClaude Opus 4.6 (Thinking)
gpt-oss-120b-medium\tGPT-OSS 120B (Medium)
`;

describe("an Antigravity terminal", () => {
  it("starts with its status line and how it asks as settings of that one start; the model's level is its id's ending", () => {
    const stateDir = tmp("launch");
    let looked = 0;
    const launch = agentLauncher({ binaries: { agy: "/bin/agy" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/h/hook.js", roomKitScript: "/k/kit.js", env: { PATH: "/usr/bin", HOME: "/nowhere" }, agyMcp: () => { looked++; return true; } });
    const plain = launch({ id: "a1", harness: "agy", cwd: "/tmp", mode: "manual", hookToken: "tok" });
    // Asking each time is stated (it starts in `auto` unless told), and its status line is the hook program.
    expect(plain.args[0]).toBe("--settings");
    expect(JSON.parse(plain.args[1]!)).toEqual({ agentMode: "", toolPermission: "request-review", modelProvider: "", statusLine: { type: "command", command: '"/n/node" "/h/hook.js" agy', enabled: true } });
    expect(plain.args.slice(2)).toEqual([]);
    expect(plain.hooks).toBe(true);
    // No look for a new version; the entry in its MCP configuration is looked for at the start, and the kit's
    // server has the terminal from the environment agy hands it.
    expect(looked).toBe(1);
    expect(plain.env).toMatchObject({ AGENTSWITCH_TERMINAL_ID: "a1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok", AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:4711", AGY_CLI_DISABLE_AUTO_UPDATE: "true" });
    // Through the model traffic gateway: this Go program is given the gateway's CA by the name it reads, beside the
    // proxy the rest of the gate's environment brings (docs/model-gate-v0.md).
    expect(plain.env.AGY_CA_CERT).toBeUndefined();
    const gated = launch({ id: "a8", harness: "agy", cwd: "/tmp", mode: "manual", hookToken: "tok", gate: { proxy: "http://s:t@127.0.0.1:9", ca: "/gate/ca.pem", bundle: "/gate/trust.pem" } });
    expect(gated.env).toMatchObject({ AGY_CA_CERT: "/gate/ca.pem", HTTPS_PROXY: "http://s:t@127.0.0.1:9", https_proxy: "http://s:t@127.0.0.1:9" });
    // The level goes into the model's id: named beside `--effort`, the program takes neither.
    const chosen = launch({ id: "a2", harness: "agy", cwd: "/tmp", model: "gemini-4-hydrogen-high", effort: "low", mode: "auto", hookToken: "tok" });
    expect(JSON.parse(chosen.args[1]!)).toEqual({ modelProvider: "", statusLine: { type: "command", command: '"/n/node" "/h/hook.js" agy', enabled: true } });
    expect(chosen.args.slice(2)).toEqual(["--model", "gemini-4-hydrogen-low", "--mode", "auto"]);
    expect(launch({ id: "a3", harness: "agy", cwd: "/tmp", effort: "xhigh", mode: "bypass", hookToken: "tok" }).args.slice(2)).toEqual(["--effort", "xhigh", "--dangerously-skip-permissions"]);
    expect(launch({ id: "a4", harness: "agy", cwd: "/tmp", model: "claude-sonnet-4-6", mode: "manual", hookToken: "tok" }).args.slice(2)).toEqual(["--model", "claude-sonnet-4-6"]);
    // "Continue" goes on in the same conversation; it has no flag for a fork.
    expect(launch({ id: "a5", harness: "agy", cwd: "/tmp", resume: A, fork: true, mode: "manual", hookToken: "tok" }).args.slice(2)).toEqual(["--conversation", A]);
    // A home of AgentSwitch's own naming is the program's own flag for one.
    const moved = agentLauncher({ binaries: { agy: "/bin/agy" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, env: { PATH: "/usr/bin", AGENTSWITCH_AGY_HOME: "/x/gem" } })({ id: "a6", harness: "agy", cwd: "/tmp", mode: "manual", hookToken: "tok" });
    expect(moved.args[0]).toBe("--gemini_dir=/x/gem");
    expect(() => agentLauncher({ binaries: {}, hookUrl: () => "http://127.0.0.1:4711", stateDir, env: {} })({ id: "a7", harness: "agy", cwd: "/tmp", mode: "manual", hookToken: "tok" })).toThrow(/not installed/);
    // Under a profile that pays by a key: Gemini's API for this start, the address when it is another's, the profile's
    // model unless one is chosen, and the key asked of the service as the program starts — in no argument, and not in
    // the environment the plan carries.
    const keyed = launch({ id: "a9", harness: "agy", cwd: "/tmp", mode: "auto", hookToken: "tok", api: { name: "Gemini key", baseUrl: "https://relay.example/gemini", model: "gemini-4-neon-high" } });
    expect(keyed.file).toBe("/bin/sh");
    expect(keyed.args.slice(0, 6)).toEqual(["-c", AGY_KEYED, "sh", "/n/node", "/h/hook.js", "/bin/agy"]);
    expect(JSON.parse(keyed.args[7]!)).toMatchObject({ modelProvider: "gemini", statusLine: { enabled: true } });
    expect(keyed.args.slice(8)).toEqual(["--model", "gemini-4-neon-high", "--mode", "auto"]);
    expect(keyed.env.GOOGLE_GEMINI_BASE_URL).toBe("https://relay.example/gemini");
    expect(keyed.env.GEMINI_API_KEY).toBeUndefined();
    const ownAddress = launch({ id: "a10", harness: "agy", cwd: "/tmp", model: "gemini-4-carbon-low", mode: "manual", hookToken: "tok", api: { name: "Gemini key", model: "gemini-4-neon-high" } });
    expect(ownAddress.env.GOOGLE_GEMINI_BASE_URL).toBeUndefined();
    expect(ownAddress.args.slice(8)).toEqual(["--model", "gemini-4-carbon-low"]);
    // Default (non-API-key) profile explicitly overrides modelProvider to "" so a stale "gemini" in ~/.gemini/antigravity-cli/settings.json cannot break Google OAuth (#6812).
    expect(JSON.parse(plain.args[1]!).modelProvider).toBe("");
    // The wrapper itself: the key goes into the program's environment; without one (or empty key) nothing is started.
    const say = (helper: string) => { try { return execFileSync("/bin/sh", ["-c", AGY_KEYED, "sh", "/bin/sh", helper, "/bin/sh", "-c", 'printf "%s|%s" "$GEMINI_API_KEY" "$1"', "x", "arg"], { env: { PATH: "/usr/bin:/bin" }, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }); } catch (err) { return `exit ${(err as { status: number }).status}`; } };
    const helpers = tmp("helpers");
    writeFileSync(join(helpers, "ok.sh"), 'echo "made-up-key"\n');
    writeFileSync(join(helpers, "no.sh"), "exit 1\n");
    writeFileSync(join(helpers, "empty.sh"), 'printf ""\n');
    expect(say(join(helpers, "ok.sh"))).toBe("made-up-key|arg");
    expect(say(join(helpers, "no.sh"))).toBe("exit 1");
    expect(say(join(helpers, "empty.sh"))).toBe("exit 1");
    expect(agySettings("auto", null)).toEqual({});
    // Its levels, and how one is named at a start.
    expect(effortArgs("agy", "high", undefined)).toEqual({ args: ["--effort", "high"], model: undefined });
    expect(effortArgs("agy", "max", "gemini-3.8-flash-low")).toEqual({ args: [], model: "gemini-3.8-flash-max" });
    expect(effortArgs("agy", "high", "claude-opus-4-6-thinking")).toEqual({ args: [], model: "claude-opus-4-6-thinking" });
    expect(effortArgs("agy", "minimal", "gemini-3.8-flash-low")).toEqual({ args: [], model: "gemini-3.8-flash-low" });
    expect(effortsFor({ any: {}, models: {} }, "agy", undefined)).toEqual(AGY_EFFORTS);
    expect(effortsFor({ any: {}, models: { agy: { "claude-sonnet-4-6": [] } } }, "agy", "claude-sonnet-4-6")).toBeNull();
  });

  it("refuses the protected paths by its own rules: no reading, no writing, no command naming them", () => {
    const stateDir = tmp("deny");
    const prot = { roots: ["/Users/u/.agentswitch/vault", "/Library/Application Support/AgentSwitch/gate-public/gate.sock"], exempt: [], readDenied: ["/Users/u/.secret-gate"] };
    const launch = agentLauncher({ binaries: { agy: "/bin/agy" }, hookUrl: () => "http://127.0.0.1:4711", stateDir, node: "/n/node", hookScript: "/h/hook.js", env: { PATH: "/usr/bin", HOME: "/Users/u" }, protected: prot });
    const deny: string[] = JSON.parse(launch({ id: "d1", harness: "agy", cwd: "/tmp", mode: "manual", hookToken: "tok" }).args[1]!).permissions.deny;
    expect(deny).toContain("read_file(/Users/u/.agentswitch/vault)");
    expect(deny).toContain("write_file(/Users/u/.agentswitch/vault)");
    // Read-denied but not protected: no reading; write is refused with the read (its own rule says so).
    expect(deny).toContain("read_file(/Users/u/.secret-gate)");
    // A command that names it: its own word, at any of the first ten (`regex:` words are tried position by position;
    // `.agentswitch/vault` is also in the ~, $HOME and data-volume spellings of the word).
    expect(deny).toContain("command(regex:.*\\.agentswitch/vault.*)");
    expect(deny).toContain("command(regex:.* .*\\.agentswitch/vault.*)");
    // A path with a space: the file rule as written, and the word after its last space for a command.
    expect(deny).toContain("read_file(/Library/Application Support/AgentSwitch/gate-public/gate.sock)");
    expect(deny).toContain("command(regex:.* .*Support/AgentSwitch/gate-public/gate\\.sock.*)");
    // Nothing to refuse, nothing sent.
    expect(agyDenyRules(undefined)).toEqual([]);
    expect(agySettings("auto", null)).toEqual({});
  });

  it("goes through the model traffic gateway when it is on, like every other terminal", async () => {
    const scopes: { terminal: string; harness?: string }[] = [];
    let gate: unknown;
    const host = new TerminalHost({
      launcher: (req) => { gate = req.gate; return { file: process.execPath, args: [FAKE], env: { ...(process.env as Record<string, string>), FAKE_HOOK_SCRIPT: HOOK_SCRIPT, AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:9", AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken }, hooks: true }; },
      modelGate: { open: async (scope) => { scopes.push(scope); return { proxy: "http://s:agy@127.0.0.1:9", ca: "/gate/ca.pem", bundle: "/gate/trust.pem" }; }, close: () => undefined },
    });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "agy", cwd: tmpdir(), mode: "manual" });
    expect(scopes[0]).toMatchObject({ terminal: info.id, harness: "agy" });
    expect(gate).toEqual({ proxy: "http://s:agy@127.0.0.1:9", ca: "/gate/ca.pem", bundle: "/gate/trust.pem" });
  });

  it("its status line is read: what it does, whether it waits, how it asks, its title and model", () => {
    expect(agyStatus({ agent_state: "initializing" }, "manual")).toMatchObject({ state: null, mode: null });
    expect(agyStatus({ agent_state: "idle", model: "Gemini 4 Hydrogen (High)", at: 5 }, "manual")).toEqual({ state: "idle", mode: "default", title: "", model: "Gemini 4 Hydrogen (High)", at: 5 });
    expect(agyStatus({ agent_state: "working" }, "manual").state).toBe("working");
    expect(agyStatus({ agent_state: "tool_use", tool_confirmation_pending: true }, "manual").state).toBe("waiting");
    expect(agyStatus({ agent_state: "tool_use", tool_confirmation_pending: false }, "manual").state).toBe("working");
    expect(agyStatus({ agent_state: "reviewing" }, "manual").state).toBe("waiting");
    expect(agyStatus({ agent_state: "error" }, "manual").state).toBe("error");
    expect(agyStatus({ agent_state: "idle", cycle_mode: "auto", conversation_title: " Run  Shell Command Rm " }, "auto")).toMatchObject({ mode: "auto", title: "Run Shell Command Rm" });
    // Started asking nothing at all, it still calls its mode `auto`.
    expect(agyStatus({ agent_state: "idle", cycle_mode: "auto" }, "bypass").mode).toBe("bypassPermissions");
    expect(agyStatus({ agent_state: "idle", cycle_mode: "plan" }, "manual").mode).toBe("plan");
    expect(agyStatus({ agent_state: "idle", cycle_mode: "accept-edits" }, "manual").mode).toBe("acceptEdits");
    // 1.5.31 says no `cycle_mode` in the mode it was started in (user #2753: a bypass terminal was shown as "default").
    expect(agyStatus({ agent_state: "idle" }, "bypass").mode).toBe("bypassPermissions");
    expect(agyStatus({ agent_state: "working" }, "auto").mode).toBe("auto");
    expect(agyStatus({ agent_state: "idle" }, "manual").mode).toBe("default");
    expect(agyStatus({ agent_state: "initializing" }, "bypass").mode).toBeNull();
    // Shift+Tab away from it and back again.
    expect(agyStatus({ agent_state: "idle", cycle_mode: "plan" }, "bypass").mode).toBe("plan");
  });

  it("the hook program hands on what the service follows of its status line, never the account, and prints the model's name", async () => {
    // A stand-in for the service: one request, kept.
    const { createServer } = await import("node:http");
    const got: { event?: string; payload?: Record<string, unknown> }[] = [];
    const server = createServer((req, res) => {
      const parts: Buffer[] = [];
      req.on("data", (c: Buffer) => parts.push(c));
      req.on("end", () => { got.push(JSON.parse(Buffer.concat(parts).toString("utf8")) as never); res.setHeader("content-type", "application/json"); res.end("{}"); });
    });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
    closers.push(() => server.close());
    const said = {
      cwd: "/w", session_id: A, conversation_id: A, conversation_title: "Run Shell Command Rm", transcript_path: "/x/transcript.jsonl",
      model: { id: "Gemini 4 Hydrogen (High)", display_name: "Gemini 4 Hydrogen (High)", effort: "high" }, workspace: { current_dir: "/w/sub", project_dir: "/w" }, version: "1.5.17",
      agent_state: "tool_use", tool_confirmation_pending: true, cycle_mode: "auto", email: "someone@example.com", plan_tier: "Starter",
      quota: { "gemini-weekly": { remaining_fraction: 0.75, reset_time: "2026-12-03T09:40:25Z", reset_in_seconds: 604799 }, "3p-5h": { remaining_fraction: 1, reset_time: "1970-01-01T00:00:00Z" } },
      context_window: { total_input_tokens: 31_457, context_window_size: 1_048_576, used_percentage: 3, remaining_percentage: 97, current_usage: null },
    };
    const run = (env: Record<string, string>) => new Promise<string>((done, fail) => {
      // Not spawnSync: the stand-in server answers on this process's own loop.
      void import("node:child_process").then(({ spawn }) => {
        const child = spawn(process.execPath, [HOOK_SCRIPT, "agy"], { env: { PATH: process.env.PATH ?? "", ...env }, stdio: ["pipe", "pipe", "inherit"] });
        let out = "";
        child.stdout.on("data", (c: Buffer) => { out += c.toString("utf8"); });
        child.on("error", fail);
        child.on("close", () => done(out));
        child.stdin.end(JSON.stringify(said));
      });
    });
    const port = (server.address() as AddressInfo).port;
    expect(await run({ AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${port}`, AGENTSWITCH_TERMINAL_ID: "t1", AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok" })).toBe("Gemini 4 Hydrogen (High)");
    expect(got).toHaveLength(1);
    expect(got[0]!.event).toBe("AgyStatus");
    const { at, ...payload } = got[0]!.payload as { at: number };
    expect(typeof at).toBe("number");
    expect(payload).toEqual({ agent_state: "tool_use", tool_confirmation_pending: true, session_id: A, conversation_title: "Run Shell Command Rm", cwd: "/w/sub", model: "Gemini 4 Hydrogen (High)", cycle_mode: "auto",
      // How full the context and the allowances are: the numbers only (meter.ts).
      context: { used_percentage: 3, size: 1_048_576, used: 31_457 },
      quota: { "gemini-weekly": { remaining_fraction: 0.75, reset_time: "2026-12-03T09:40:25Z" }, "3p-5h": { remaining_fraction: 1, reset_time: "1970-01-01T00:00:00Z" } } });
    expect(JSON.stringify(got[0])).not.toMatch(/example\.com|Starter/);
    // Outside a terminal of ours it only prints the line.
    expect(await run({})).toBe("Gemini 4 Hydrogen (High)");
    expect(got).toHaveLength(1);
  });

  it("follows it through its status line: at rest, at work, waiting for an answer on its screen, the conversation it writes, its title, its model", async () => {
    const mails: [string, boolean][] = [];
    const host = new TerminalHost({ launcher: fakeLauncher(() => "http://127.0.0.1:9"), mail: (id, takes) => { mails.push([id, takes]); return null; },
      modelNamed: (harness, name) => (harness === "agy" ? agyNamed(agyFamilies(parseAgyModels(MODELS)), name) : null) });
    closers.push(() => host.closeAll());
    const info = await host.spawn({ harness: "agy", cwd: tmpdir(), mode: "manual" });
    const token = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(info.id)!.hookToken;
    let at = 100;
    const says = (payload: Record<string, unknown>, when = ++at) => host.hook(info.id, token, { event: "AgyStatus", payload: { at: when, ...payload } });
    const now = () => host.get(info.id)!;
    const events: string[] = [];
    host.subscribe(info.id, null, (e) => { if (e.type === "status") events.push(e.status); });
    // As it starts: signing in, then at rest with a model and no conversation yet.
    await says({ agent_state: "authenticating", session_id: "", model: "" });
    await says({ agent_state: "idle", session_id: "", model: "Gemini 4 Hydrogen (High)", cwd: "/w" });
    expect(now()).toMatchObject({ status: "idle", agentSessionId: null, modeNow: "default", modelNow: "gemini-4-hydrogen-high", effort: "high", workdir: "/w", hooks: true });
    // A turn: the conversation it writes is named with its first word of work.
    await says({ agent_state: "working", session_id: A, model: "Gemini 4 Hydrogen (High)" });
    expect(now()).toMatchObject({ status: "working", agentSessionId: A });
    await says({ agent_state: "tool_use", tool_confirmation_pending: true, session_id: A });
    await says({ agent_state: "tool_use", tool_confirmation_pending: true, session_id: A });
    expect(now().status).toBe("waiting");
    // A reading that left the program earlier and arrives later says nothing new.
    await says({ agent_state: "working", session_id: A }, 50);
    expect(now().status).toBe("waiting");
    await says({ agent_state: "working", tool_confirmation_pending: false, session_id: A });
    expect(now().status).toBe("working");
    expect(mails).toEqual([]);
    await says({ agent_state: "idle", session_id: A, conversation_title: "Run Shell Command Rm" });
    expect(now()).toMatchObject({ status: "idle", name: "Run Shell Command Rm" });
    expect(host.lastTurn(info.id)).toMatchObject({ ok: true });
    // At rest again: what a room has for it is looked for (it leaves no program waiting).
    expect(mails).toEqual([[info.id, false]]);
    // Each change once: two readings that say the same are one.
    expect(events.slice(-4)).toEqual(["working", "waiting", "working", "idle"]);
    expect(events.length).toBeLessThanOrEqual(5);
    // Its model and level changed on its own screen; how it asks.
    await says({ agent_state: "idle", session_id: A, model: "Gemini 3.8 Flash (Low)", cycle_mode: "plan" });
    expect(now()).toMatchObject({ modelNow: "gemini-3.8-flash-high", effort: "low", modeNow: "plan" });
    // A model the list does not have goes by the name it gave.
    await says({ agent_state: "idle", session_id: A, model: "Something New" });
    expect(now().modelNow).toBe("Something New");
    // How full its context and the allowances of its model's family are (meter.ts): Gemini's week, not the others'.
    await says({ agent_state: "idle", session_id: A, model: "Gemini 4 Hydrogen (High)", context: { used_percentage: 3, size: 1_048_576, used: 31_457 },
      quota: { "gemini-weekly": { remaining_fraction: 0.75, reset_time: "2026-12-03T09:40:25Z" }, "3p-5h": { remaining_fraction: 0.5, reset_time: "2026-11-26T20:00:00Z" } } });
    expect(now().meter).toMatchObject({ context: { percent: 3, used: 31_457, window: 1_048_576 }, limits: [{ label: "7d", percent: 25, resetsAt: Date.parse("2026-12-03T09:40:25Z") }] });
    // `/clear`: another conversation, followed.
    await says({ agent_state: "working", session_id: B });
    expect(now().agentSessionId).toBe(B);
    await says({ agent_state: "error", session_id: B });
    expect(now().status).toBe("idle");
    expect(host.lastTurn(info.id)).toMatchObject({ ok: false });
  });

  it("its input line is read by its own mark: empty, or with only its dim words", () => {
    const row = (text: string, dimFrom = Infinity) => ({ text, dim: [...text].map((_, i) => i >= dimFrom) });
    expect(agyInputEmpty([row("  done"), row("──────"), row(">"), row("──────")])).toBe(true);
    expect(agyInputEmpty([row("> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)", 2)])).toBe(true);
    expect(agyInputEmpty([row("> half a thought")])).toBe(false);
    // Its permission mode's words in a grey that is not dim, the cursor (reversed, not grey) over their first letter
    // (user #4120, Antigravity 1.5.31); on a narrow screen they go on in the next row.
    const H = "> Accept-edits mode: file edits auto-approved (shift+tab to cycle)";
    const grey = (text: string, from: number, to = Infinity) => ({ text, dim: [...text].map(() => false), grey: [...text].map((_, i) => i >= from && i < to) });
    expect(agyInputEmpty([row("────"), grey(H, 3), row("────")])).toBe(true);
    expect(agyInputEmpty([grey(H, 2)])).toBe(true);
    expect(agyInputEmpty([grey("> Plan mode: research & plan only (shift+tab to cycle)", 3)])).toBe(true);
    expect(agyInputEmpty([row("────"), grey("> Accept-edits mode: file edits", 3), grey("auto-approved (shift+tab to cycle)", 0), row("────")])).toBe(true);
    // Words typed are a draft all the same: one letter (the cursor's place is no reason to pass it), the mode's own
    // words typed in bright, the hint with something typed after it or before it, and typed words that mention the mode.
    expect(agyInputEmpty([row("> A")])).toBe(false);
    expect(agyInputEmpty([grey("> A", 3)])).toBe(false);
    expect(agyInputEmpty([row(H)])).toBe(false);
    expect(agyInputEmpty([grey(H, 3, H.length - 1)])).toBe(false);
    expect(agyInputEmpty([grey(H + " x", 3, H.length)])).toBe(false);
    expect(agyInputEmpty([row("────"), grey("> Accept-edits mode: file edits", 3), row("auto-approved (shift+tab to cycle)"), row("────")])).toBe(false);
    expect(agyInputEmpty([grey("> ab " + H.slice(2), 5)])).toBe(false);
    expect(agyInputEmpty([row("> switch to Accept-edits mode please")])).toBe(false);
    // A line typed under a dim hint, or under an empty first line, is in the box too; what is under the box is not.
    expect(agyInputEmpty([row("────"), row(H, 2), row("  my draft"), row("────")])).toBe(false);
    expect(agyInputEmpty([row("────"), row(">"), row("  my draft"), row("────")])).toBe(false);
    expect(agyInputEmpty([row("────"), row(H, 2), row("────"), row("Orchestrator (Neon)")])).toBe(true);
    expect(agyInputEmpty([row("> Custom mode: my draft (shift+tab to cycle)")])).toBe(false);
    expect(agyInputEmpty([row("> xyz", 3)])).toBe(false);
    // Only its own words, whole (review #4149): a letter typed before them or in place of their first, or another mode's.
    expect(agyInputEmpty([grey("> A" + H.slice(2), 3)])).toBe(false);
    expect(agyInputEmpty([grey("> Q" + H.slice(3), 3)])).toBe(false);
    expect(agyInputEmpty([grey("> Custom mode: my draft (shift+tab to cycle)", 2)])).toBe(false);
    // The box is read from its first row: a draft whose last line is a mark, or that has a line of dashes in it.
    expect(agyInputEmpty([row("────"), row("> my draft"), row("  > "), row("────")])).toBe(false);
    expect(agyInputEmpty([row("────"), row("> my draft"), row("  ────"), row("  > "), row("────")])).toBe(false);
    expect(agyInputEmpty([row("────"), row(">"), row("  ────"), row("  my draft"), row("────")])).toBe(false);
    // A message sent before, in rules of its own, is not the box.
    expect(agyInputEmpty([row("────"), row("> sent before"), row("────"), row("  done"), row("────"), row(">"), row("────")])).toBe(true);
    // Broken over rows anywhere, in the middle of a word too.
    for (let w = 8; w < 70; w++) {
      const parts = H.slice(2).match(new RegExp(`.{1,${w}}`, "gu"))!;
      expect(agyInputEmpty([row("────"), ...parts.map((t, i) => grey((i ? "  " : "> ") + t, i ? 0 : 3)), row("────")])).toBe(true);
    }
    expect(agyInputEmpty([row("Requesting permission for:"), row("   rm x")])).toBe(false);

    // Narrow terminals: agy 1.5.31 truncates its mode hint with `...` via `truncateToWidth` instead of wrapping (#5710).
    expect(agyInputEmpty([row("────"), grey("> Auto mode: edits & safe commands auto-ap...", 3), row("────")])).toBe(true);
    expect(agyInputEmpty([row("────"), grey("> Accept-edits mode: file edits...", 3), row("────")])).toBe(true);
    expect(agyInputEmpty([row("────"), grey("> Plan mode: research…", 3), row("────")])).toBe(true);
    expect(agyInputEmpty([row("────"), grey("> Best-of-N mode: parallel arms...", 3), row("────")])).toBe(true);
    // Truncated hint guards: bright typed text, too-short prefixes, custom text, or extra suffixes stay draft.
    expect(agyInputEmpty([row("────"), row("> Auto mode: edits & safe commands auto-ap..."), row("────")])).toBe(false);
    expect(agyInputEmpty([row("────"), grey("> Auto...", 3), row("────")])).toBe(false);
    expect(agyInputEmpty([row("────"), grey("> Custom mode: my draft...", 3), row("────")])).toBe(false);
    expect(agyInputEmpty([row("────"), grey("> Auto mode: edits & safe commands... x", 3), row("────")])).toBe(false);
    expect(agyInputEmpty([row("────"), grey("> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)...", 3), row("────")])).toBe(false);

    // Post-turn bottom rule with context usage badge (`──── 3% ctx ──`, `renderContextDivider`, #5710).
    expect(agyInputEmpty([row("────"), grey("> Accept-edits mode: file edits", 3), grey("auto-approved (shift+tab to cycle)", 0), row("────────────── 3% ctx ──")])).toBe(true);
    expect(agyInputEmpty([row("────"), row("> "), row("────────────── 12% ctx ──"), row("────")])).toBe(true);
    expect(agyInputEmpty([row("────"), row(">"), row("  my draft"), row("────────────── 100% ctx ──")])).toBe(false);
    expect(agyInputEmpty([row("────"), row(">"), row("  ──── 3% ctx ──"), row("  my draft"), row("────")])).toBe(false);

    // Historical `> user message` above an assistant reply or post-turn card when the bottom input box is absent (#5710):
    // must report `missing` rather than falsely claiming the user has a draft in the input box.
    expect(agyInputState([row("────"), row("> [Room Dev · #10]"), row("────"), row("● 好的，已完成")])).toBe("missing");
    expect(agyInputState([row("────"), row("> check quota"), row("  ok"), row("Confirm banked quota reset?"), row("y/enter confirm · n/esc cancel")])).toBe("missing");
    expect(agyInputState([row("────"), row("> /btw hi"), row("────"), row("Press Enter/Esc to dismiss")])).toBe("missing");
    // Bash (`!`) or code-search (`:`) mode replacing `>` under the box top rule: `missing`, not prior `>` draft.
    const bashMode = [row("────"), row("> /clear"), row("────"), row("  done"), row("────"), row("! ls"), row("────")];
    expect(agyInputState(bashMode)).toBe("missing");
    expect(agyFirstTyped(bashMode)).toBeNull();
    // Real drafts inside an active box (including bullets, indented rules + `!`, or `└ Tip:` below) remain `draft`.
    expect(agyInputState([row("────"), row("> my draft"), row("● pasted bullet"), row("────")])).toBe("draft");
    expect(agyInputState([row("────"), row("> my draft"), row("  ! echo hi"), row("────")])).toBe("draft");
    expect(agyInputState([row("────"), row("> my draft"), row("  ────"), row("  ! echo hi"), row("────")])).toBe("draft");
    expect(agyInputState([row("────"), row("> my draft"), row("──────────── 3% ctx ──"), row("└ Tip: Press shift+tab")])).toBe("draft");
    expect(agyInputState([row("────"), row("> "), row("──────────── 3% ctx ──"), row("└ Tip: Press shift+tab")])).toBe("empty");
    expect(agyInputState([row("────"), row("> prev"), row("────"), row("● answer"), row("────"), row("> new draft"), row("────")])).toBe("draft");

    // Active input box with Antigravity's ActiveItemsModel tray (background tasks, timers, subagents, swarms), send
    // notices, or dismissible banners below the closing rule must NOT be misclassified as `missing` (#5743).
    expect(agyInputState([row("────"), row("> "), row("────"), row("  ● [23:20:00] watch-mi running"), row("Gemini 4 Neon (XHigh)")], "Gemini 4 Neon (XHigh)")).toBe("empty");
    expect(agyInputState([row("────"), grey(H, 3), row("────"), row("  ● mi-watch · watching every 5m")])).toBe("empty");
    expect(agyInputState([row("────"), grey("> Auto mode: edits & safe commands...", 3), row("──────────── 12% ctx ──"), row("  ● Swarm(dev) · 3 posts"), row("  ? for shortcuts")])).toBe("empty");
    expect(agyInputState([row("────"), row("> "), row("────"), row("  ⎿  Sending to agent...")])).toBe("empty");
    expect(agyInputState([row("────"), row("> "), row("────"), row("  [Auth Needed] esc to dismiss")])).toBe("empty");
    // Active box WITH a real user draft plus active-items tray / ctx divider / status footer stays `draft` (and reports first char).
    const draftWithTray = [row("────"), row("> /status"), row("────"), row("  ● [23:20:00] watch-mi running"), row("Gemini 4 Neon (XHigh)")];
    expect(agyInputState(draftWithTray, "Gemini 4 Neon (XHigh)")).toBe("draft");
    expect(agyFirstTyped(draftWithTray, "Gemini 4 Neon (XHigh)")).toBe("/");
    expect(agyInputState([row("────"), row("> check this"), row("──────────── 8% ctx ──"), row("  ● Subagent · Researching")])).toBe("draft");
    // Unclosed historical `> prompt` followed by assistant bullets/results (real agy 1.5.31 layout) stays `missing`.
    expect(agyInputState([row("────"), row("> [Room Dev · #5743]"), row("○ Thought for 10s"), row("● Called 2 MCP tools"), row("● 好的，已完成")])).toBe("missing");
    // Modal overlay below even an empty closed box still reports `missing`.
    expect(agyInputState([row("────"), row("> "), row("────"), row("Press Enter/Esc to dismiss")])).toBe("missing");
    // A col-0 `!` / `:` line under an active `>` box's closing rule must not trip bash/search mode.
    expect(agyInputState([row("────"), row("> "), row("──────────── 5% ctx ──"), row("! notice")])).toBe("empty");
  });

  it("recognizes tinted Winter/Tokyo-Night/Solarized placeholder RGB & 256-color cells without misclassifying typed text (#5710)", async () => {
    const render = async (ansi: string, cols = 80, rows = 8) => {
      const term = new Terminal({ cols, rows, allowProposedApi: true });
      await new Promise<void>((done) => term.write(ansi, done));
      const out = screenRows(term, rows);
      term.dispose();
      return out;
    };
    const hint = "Auto mode: edits & safe commands auto-approved (shift+tab to cycle)";
    // Reversed cursor on `A`, then tinted muted RGB/256-color placeholder text (Winter Ice Crystal, Winter Pine, Tokyo Night, Solarized, xterm-256 steel blue).
    for (const fg of [
      "38;2;90;114;160",   // winter ice-crystal dark #5a72a0
      "38;2;83;101;138",   // winter ice-crystal light #53658a
      "38;2;139;177;143",  // winter pine #8bb18f
      "38;2;86;95;137",    // tokyo-night #565f89
      "38;2;88;110;117",   // solarized #586e75
      "38;5;67",           // xterm-256 cube steel-blue downgrade of #5a72a0
    ]) {
      const wide = await render(`────\r\n> \x1b[7m${hint[0]}\x1b[27m\x1b[${fg}m${hint.slice(1)}\x1b[0m\r\n──────────── 4% ctx ──`);
      expect(agyInputState(wide)).toBe("empty");
      const narrow = await render(`────\r\n> \x1b[7mA\x1b[27m\x1b[${fg}muto mode: edits & safe commands...\x1b[0m\r\n──────────── 4% ctx ──`, 44, 8);
      expect(agyInputState(narrow)).toBe("empty");
    }
    // Primary dark-theme ink, near-black light-theme ink, bright accents, and default fg typing the exact hint text stay `draft`.
    for (const fg of [
      "0",                 // default terminal fg
      "38;2;232;234;237",  // default-dark primary #e8eaed
      "38;2;250;241;223",  // winter-pine primary #faf1df
      "38;2;192;202;245",  // tokyo-night primary #c0caf5
      "38;2;32;33;36",     // default-light primary #202124
      "38;2;25;39;32",     // winter-snow primary #192720
      "38;2;11;18;48",     // ice-crystal light primary #0b1230
      "38;2;66;133;244",   // bright blue accent #4285f4
    ]) {
      const typed = await render(`────\r\n> \x1b[${fg}m${hint}\x1b[0m\r\n────`);
      expect(agyInputState(typed)).toBe("draft");
    }
  });
});

describe("Antigravity over HTTP", () => {
  it("is one of the agents a terminal starts, resumable and not forkable; a screen changes its model and its level by its own commands, while it rests", async () => {
    const home = mkdtempSync(join(tmpdir(), "agentswitch-agy-home-"));
    const cwd = mkdtempSync(join(tmpdir(), "agentswitch-agy-cwd-"));
    let base = "";
    const cfg: DaemonConfig = { home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const daemon = buildDaemon(cfg, { terminalLauncher: fakeLauncher(() => base) });
    const token = ensureLocalToken(home);
    const port = await new Promise<number>((done) => {
      const server = listenLocal(daemon, 0, (info: AddressInfo) => done(info.port), new LocalAuth(token));
      closers.push(() => { server.close(); daemon.close(); });
    });
    daemon.setLocalPort(port);
    base = `http://127.0.0.1:${port}`;
    const call = async (method: string, path: string, body?: unknown) => {
      const res = await fetch(base + path, { method, headers: { authorization: `Bearer ${token}`, ...(body ? { "content-type": "application/json" } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
      return { status: res.status, json: (await res.json().catch(() => ({}))) as Record<string, any> };
    };
    expect((await call("GET", "/terminals")).json.agents).toContain("agy");
    // A level that is not one of its own is refused before anything starts.
    expect((await call("POST", "/terminals", { harness: "agy", cwd, effort: "minimal" })).status).toBe(400);
    const started = await call("POST", "/terminals", { harness: "agy", cwd, model: "gemini-4-hydrogen-high", effort: "max", mode: "auto" });
    expect(started.status).toBe(201);
    expect(started.json.terminal).toMatchObject({ harness: "agy", model: "gemini-4-hydrogen-high", effort: "max", mode: "auto", sets: true });
    const id = started.json.terminal.id as string;
    const host = daemon.terminals!;
    const screen = () => host.screenTail(id, 30).join("\n");
    await until(() => screen().includes("fake agent ready"));
    const hookToken = (host as unknown as { sessions: Map<string, { hookToken: string }> }).sessions.get(id)!.hookToken;
    await host.hook(id, hookToken, { event: "AgyStatus", payload: { at: 1, agent_state: "idle", session_id: A } });
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "xhigh" })).json).toEqual({ ok: true });
    await until(() => screen().includes("got: /effort xhigh"));
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "minimal" })).status).toBe(400);
    expect((await call("POST", `/terminals/${id}/model`, { model: "gemini-3.8-flash-high" })).json).toEqual({ ok: true });
    await until(() => screen().includes("gemini-3.8-flash-high"));
    // While it works, what is typed would be a message to it: not then.
    await host.hook(id, hookToken, { event: "AgyStatus", payload: { at: 2, agent_state: "working", session_id: A } });
    expect((await call("POST", `/terminals/${id}/effort`, { effort: "low" })).status).toBe(409);
    expect((await call("POST", `/terminals/${id}/model`, { model: "claude-sonnet-4-6" })).status).toBe(409);
    const commands = (await call("GET", `/terminals/${id}/commands`)).json.commands as { name: string }[];
    expect(commands.map((c) => c.name)).toEqual(expect.arrayContaining(["model", "effort", "clear", "resume", "mcp"]));
    // It goes on with a conversation, and cannot fork one.
    expect((await call("POST", "/terminals/resume", { harness: "agy", cwd, agentSessionId: B, fork: true })).status).toBe(400);
  });
});

describe("a folder trusted in AgentSwitch", () => {
  it("is in Antigravity's own list before it starts there: its settings kept as they were, a broken file left alone", () => {
    const gem = tmp("trust"), cwd = tmp("trusted-cwd");
    const env = { AGENTSWITCH_AGY_HOME: gem };
    const file = agySettingsFile(env);
    expect(file).toBe(join(gem, "antigravity-cli", "settings.json"));
    const lines: string[] = [];
    // Not on the list: nothing is written.
    expect(pretrust("agy", cwd, env, [], (l) => lines.push(l))).toBeNull();
    expect(existsSync(file)).toBe(false);
    // On it (the folder above is trusted whole): written where there was no file.
    expect(pretrust("agy", cwd, env, { folders: [resolve(cwd, "..")], only: [] }, (l) => lines.push(l))).toBe("written");
    expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ trustedWorkspaces: [cwd] });
    expect(pretrust("agy", cwd, env, { folders: [], only: [cwd] }, (l) => lines.push(l))).toBe("already");
    // Everything else in the file stays; the folder is added after what is there.
    writeFileSync(file, JSON.stringify({ model: "Gemini 3.8 Flash (High)", trustedWorkspaces: ["/Users/u"], statusLine: { enabled: false } }, null, 2));
    chmodSync(file, 0o640);
    expect(trustInAgy(file, [cwd]).outcome).toBe("written");
    expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ model: "Gemini 3.8 Flash (High)", trustedWorkspaces: ["/Users/u", cwd], statusLine: { enabled: false } });
    expect(statSync(file).mode & 0o777).toBe(0o640);
    // A file that does not parse, or a list kept some other way, is left alone: the program then asks, as before.
    writeFileSync(file, "{ not json");
    expect(pretrust("agy", cwd, env, [cwd], (l) => lines.push(l))).toBe("skipped");
    expect(readFileSync(file, "utf8")).toBe("{ not json");
    writeFileSync(file, JSON.stringify({ trustedWorkspaces: "all" }));
    expect(trustInAgy(file, [cwd]).outcome).toBe("skipped");
    expect(lines.some((l) => l.includes("does not parse"))).toBe(true);
    // A terminal started there writes it on its way.
    writeFileSync(file, "{}");
    agentLauncher({ binaries: { agy: "/bin/agy" }, hookUrl: () => "http://127.0.0.1:1", stateDir: tmp("state"), env: { PATH: "/usr/bin", ...env }, trustedFolders: () => [cwd] })({ id: "t1", harness: "agy", cwd, mode: "manual", hookToken: "tok" });
    expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ trustedWorkspaces: [cwd] });
  });
});

describe("the lists Antigravity draws on its screen", () => {
  const TRUST = ["Accessing workspace:", "", "/private/tmp/w1", "", "Do you trust the contents of this project?", "", "Antigravity CLI requires permission to read, edit, and execute files here.", "",
    "> Yes, I trust this folder", "  No, exit", "", "  ↑/↓ Navigate · enter Confirm"];
  const ASK = ["> Run the shell command: rm probe-file.txt  Then reply with the single word done.", "", "● Ran (rm probe-file.txt) (ctrl+o to expand)", "", "Command",
    "────────────────────────────────────────────────────────────", "", "Requesting permission for:", "   rm probe-file.txt", "", "Run this command?",
    "> 1. Yes, run command", "  2. Yes, and always allow in this conversation for commands that start with 'rm probe-file.txt'",
    "  3. Yes, and always allow for commands that start with 'rm probe-file.txt' (Persist to settings.json)", "  4. No, cancel", "", "  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command"];

  it("its folder question and what it asks before a command are read as lists; what it completes while a command is typed is not", () => {
    expect(choicesOnScreen(TRUST, 120, "agy")).toMatchObject({ title: "Do you trust the contents of this project?", options: [{ label: "Yes, I trust this folder" }, { label: "No, exit" }], selected: 0 });
    const ask = choicesOnScreen(ASK, 120, "agy")!;
    expect(ask.title).toBe("Run this command?");
    expect(ask.text).toContain("rm probe-file.txt");
    expect(ask.options.map((o) => o.label)).toEqual(["Yes, run command", "Yes, and always allow in this conversation for commands that start with 'rm probe-file.txt'",
      "Yes, and always allow for commands that start with 'rm probe-file.txt' (Persist to settings.json)", "No, cancel"]);
    expect(ask.selected).toBe(0);
    // In a terminal of ours its status line (the model's name) stands under the hint: passed over.
    expect(choicesOnScreen([...TRUST, "Gemini 3.8 Flash (High)"], 120, "agy")?.options).toHaveLength(2);
    expect(choicesOnScreen([...ASK, "Gemini 3.8 Flash (High)"], 120, "agy")?.options).toHaveLength(4);
    // Its hint names no Enter: only on its own screen is that line a list's.
    expect(choicesOnScreen(ASK, 120, "codex")).toBeNull();
    const typing = ["────────────────────────", "> /m", "────────────────────────", "> /mcp                 Manage MCP servers", "  /model               Switch models", "", "  ↑/↓ Navigate · enter Select · tab Complete"];
    expect(choicesOnScreen(typing, 120, "agy")).toBeNull();
    // At rest there is none.
    expect(choicesOnScreen(["  done", "", "────────────", "> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)", "────────────", "Gemini 4 Hydrogen (High)"], 120, "agy")).toBeNull();
  });

  it("its /model is read as a list of its models — the slider of how hard one thinks and the search field are not rows (user #2548)", () => {
    // Read off Antigravity CLI 1.5.31 in a pty, 2026-12-16: `/model` typed as a screen types it, at its prompt.
    const MODEL = ["  Antigravity CLI 1.5.31", "  Gemini API key", "  Gemini 3.1 Pro (Low)", "  ~/project", "─".repeat(100), ">", "─".repeat(100), "Switch Model", "", "  Search:  ", "          ────────────────────", "",
      "  Gemini 4 Neon", "  Gemini 4 Carbon", "  Gemini 4 Hydrogen", "  Gemini 4 Argon", "  Gemini 3.8 Flash", "  Gemini 3.7 Flash", "  Gemini 3.6 Flash", "> Gemini 3.1 Pro    (current · 512K)", "",
      "  Effort  ◂            ◉──────────────────────○            ▸", "                      low                   high          ", "            Faster responses, lighter reasoning — great for simpler tasks", "",
      "Keyboard: ↑/↓ Navigate  ←/→ Effort  enter Select  esc Go Back", "", "Gemini 3.1 Pro · low"];
    expect(choicesOnScreen(MODEL, 100, "agy")).toEqual({
      title: "Switch Model", selected: 7,
      options: [{ label: "Gemini 4 Neon" }, { label: "Gemini 4 Carbon" }, { label: "Gemini 4 Hydrogen" }, { label: "Gemini 4 Argon" }, { label: "Gemini 3.8 Flash" }, { label: "Gemini 3.7 Flash" },
        { label: "Gemini 3.6 Flash" }, { label: "Gemini 3.1 Pro", detail: "(current · 512K)" }],
    });
    // Narrowed by what was typed in its field: the same.
    const narrowed = MODEL.map((l) => (l === "  Search:  " ? "  Search: flash" : l));
    expect(choicesOnScreen(narrowed, 100, "agy")?.title).toBe("Switch Model");
    // Another agent's screen with such a slider is not read so.
    expect(choicesOnScreen(MODEL, 100, "codex")).toBeNull();
    // On a narrow screen (44 columns) the slider, its levels, the line about the level and the hint are broken over rows
    // (review #2607).
    const narrow = MODEL.flatMap((l) => (l.length <= 44 ? [l] : l.match(/[\s\S]{1,44}/gu)!.map((part, i) => (i ? part.trimStart() : part))));
    expect(narrow.length).toBeGreaterThan(MODEL.length + 3);
    expect(choicesOnScreen(narrow, 44, "agy")).toMatchObject({ title: "Switch Model", selected: 7 });
    expect(choicesOnScreen(narrow, 44, "agy")?.options).toHaveLength(8);
    // Its search narrowed to one model: a list of one (review #2607).
    const one = [...MODEL.slice(0, 9), "  Search: pro", "          ────────────────────", "", "> Gemini 3.1 Pro    (current · 512K)", ...MODEL.slice(20)];
    expect(choicesOnScreen(one, 100, "agy")).toEqual({ title: "Switch Model", selected: 0, options: [{ label: "Gemini 3.1 Pro", detail: "(current · 512K)" }] });
    // Without the slider (should a model with no levels draw none): its heading over its search field says what it is,
    // many models or one (review #2633).
    const bare = (screen: readonly string[]) => screen.filter((_, i, all) => { const effort = all.findIndex((x) => /^\s*Effort\s+◂/u.test(x)); return i < effort || i > effort + 3; });
    expect(bare(MODEL)).toHaveLength(MODEL.length - 4);
    expect(choicesOnScreen(bare(MODEL), 100, "agy")).toMatchObject({ title: "Switch Model", selected: 7 });
    expect(choicesOnScreen(bare(MODEL), 100, "agy")?.options).toHaveLength(8);
    expect(choicesOnScreen(bare(one), 100, "agy")).toEqual({ title: "Switch Model", selected: 0, options: [{ label: "Gemini 3.1 Pro", detail: "(current · 512K)" }] });
    // A search field under no such heading is left as it stands.
    expect(choicesOnScreen(bare(MODEL).map((l) => (l === "Switch Model" ? "Pick one" : l)), 100, "agy")?.title).not.toBe("Switch Model");
    // The search field nearest over the hint is the one read, not one of a list left higher up (review #2678).
    const left = bare(MODEL).map((l) => (l === "  Search:  " ? "  Search: old" : l));
    expect(choicesOnScreen([...left, ...bare(one)], 100, "agy")).toEqual({ title: "Switch Model", selected: 0, options: [{ label: "Gemini 3.1 Pro", detail: "(current · 512K)" }] });
    const other = ["Pick one", "", "  Search: pro", "          ────────────────────", "", "> hello", "", "Keyboard: ↑/↓ Navigate  enter Select  esc Go Back", "", "Gemini 3.1 Pro · low"];
    expect(choicesOnScreen([...left, ...other], 100, "agy")).toBeNull();
    // A list of one elsewhere is still no list: a prompt with something typed after its mark reads the same.
    expect(choicesOnScreen(["────", "> hello", "────", "  ↑/↓ Navigate · enter Select"], 100, "agy")).toBeNull();
  });
});

describe("Antigravity's conversations", () => {
  /** A home as the program leaves it, with one conversation that used a tool (as a real turn wrote it). */
  function fixture() {
    const root = tmp("sessions");
    const home = join(root, "gem", "antigravity-cli");
    mkdirSync(join(home, "conversations"), { recursive: true });
    const db = new DatabaseSync(join(home, "conversation_summaries.db"));
    db.exec("CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT '', preview text NOT NULL DEFAULT '', step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, workspace_uris text NOT NULL, parent_conversation_id text NOT NULL DEFAULT '', killed numeric NOT NULL DEFAULT false)");
    const at = new Date(Date.now() - 5000).toISOString().replace("T", " ").replace("Z", "+00:00");
    db.prepare("INSERT INTO conversation_summaries (conversation_id, title, last_modified_time, workspace_uris) VALUES (?, ?, ?, ?)").run(A, "Run Shell Command Rm", at, JSON.stringify(["file:///Users/u/code/fan"]));
    db.close();
    writeFileSync(join(home, "conversations", `${A}.db`), "");
    const transcript = agyTranscript(home, A);
    mkdirSync(join(transcript, ".."), { recursive: true });
    const lines = [
      { step_index: 0, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: "2026-11-26T04:31:53Z", content: "<USER_REQUEST>\nRun the shell command: rm probe-file.txt  Then reply with the single word done.\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-11-26T12:31:53+08:00.\n</ADDITIONAL_METADATA>" },
      { step_index: 1, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: "2026-11-26T04:31:53Z", model: "gemini-4-hydrogen-high", input_tokens: 10724, output_tokens: 67, tool_calls: [{ name: "run_command", args: { CommandLine: "\"rm probe-file.txt\"", WaitMsBeforeAsync: "5000", toolSummary: "\"Remove probe-file.txt\"" } }] },
      { step_index: 2, source: "MODEL", type: "GENERIC", status: "DONE", created_at: "2026-11-26T04:31:56Z", content: "Command exited with code 0.\n\nNo output from the command." },
      { step_index: 3, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: "2026-11-26T04:32:32Z", model: "gemini-4-hydrogen-high", content: "done" },
    ];
    writeFileSync(transcript, lines.map((l) => JSON.stringify(l)).join("\n") + "\n");
    const sources: SessionSources = { claudeProjects: join(root, "claude"), codexSessions: join(root, "codex"), opencodeDb: join(root, "none.db"), agyHome: home, excluded: ["/tmp/"] };
    return { home, sources, transcript };
  }

  it("a tool is read from the reply that called it: its name and what it is about; what it answered is not a line", () => {
    const { home } = fixture();
    expect(agyToolCalls({ tool_calls: [{ name: "view_file", args: { AbsolutePath: "\"/w/a.txt\"" } }, { name: "odd", args: { n: "3" } }, { args: {} }] })).toEqual([{ tool: "view_file", text: "/w/a.txt" }, { tool: "odd", text: "n: 3" }]);
    expect(agyMessages(home, A, 10)).toEqual([
      { role: "user", text: "Run the shell command: rm probe-file.txt  Then reply with the single word done.", ts: Date.parse("2026-11-26T04:31:53Z"), at: 0 },
      { role: "tool", tool: "run_command", text: "rm probe-file.txt", ts: Date.parse("2026-11-26T04:31:53Z"), at: 1 },
      { role: "assistant", text: "done", ts: Date.parse("2026-11-26T04:32:32Z"), at: 3 }]);
  });

  it("are listed with the others, read, found by what was said, and deleted", async () => {
    const { home, sources, transcript } = fixture();
    const monitor = new SessionMonitor(sources);
    const list = monitor.list();
    expect(list).toHaveLength(1);
    expect(list[0]).toMatchObject({ harness: "agy", id: A, cwd: "/Users/u/code/fan", title: "Run Shell Command Rm", named: true, lastText: "done", model: "gemini-4-hydrogen-high" });
    expect(monitor.source("agy", A)).toBe(transcript);
    expect(monitor.locate("agy", A)).toBe(transcript);
    expect(monitor.locate("agy", B)).toBeNull();
    expect(monitor.read("agy", A)!.messages.map((m) => m.role)).toEqual(["user", "tool", "assistant"]);
    const record = monitor.record("agy", A)!;
    expect(record.record.items.some((i) => i.type === "user")).toBe(true);
    const found = await new SessionSearch(monitor).search("probe-file");
    expect(found.map((s) => s.id)).toEqual([A]);
    expect((await new SessionSearch(monitor).search("WaitMsBeforeAsync"))).toEqual([]);
    expect(await monitor.remove("agy", A)).toEqual({ removed: [join(home, "conversations", `${A}.db`)], failed: [] });
    expect(existsSync(transcript)).toBe(false);
    expect(new SessionMonitor(sources).list()).toEqual([]);
    expect(await monitor.remove("agy", A)).toEqual({ removed: [], failed: [] });
  });

  it("one open in another program is found by who holds its mark; the mark alone, left after it quit, says nothing", async () => {
    const home = tmp("elsewhere");
    mkdirSync(join(home, "presence"));
    writeFileSync(join(home, "presence", `${A}.lock`), "");
    writeFileSync(join(home, "presence", `${B}.lock`), "");
    const table = new Map<number, Proc>([
      [100, { ppid: 90, comm: "/Users/u/.local/bin/agy" }], [90, { ppid: 80, comm: "-zsh" }], [80, { ppid: 1, comm: "/Applications/iTerm.app/Contents/MacOS/iTerm2" }],
      [200, { ppid: 210, comm: "agy" }], [210, { ppid: 1, comm: "node" }],
    ]);
    const held: Record<string, number[]> = { [A]: [100], [B]: [] };
    const check = elsewhereCheck({ home: tmp("user"), agyHome: home, holders: async (file) => held[/([0-9a-f-]{36})\.lock$/.exec(file)![1]!] ?? [], processes: async () => table, appName: async () => "iTerm2" });
    expect(await check("agy", A, [210])).toEqual({ pid: 100, app: "iTerm2" });
    expect(await check("agy", B, [210])).toBeNull();
    held[A] = [200];
    expect(await check("agy", A, [210])).toBeNull();   // one of our own terminals
    expect(await check("agy", "c351c1cc-b89b-4864-b864-b3cdb46bafa8", [])).toBeNull();
  });

  it("its home is `~/.gemini`, or what AgentSwitch's own variable names", () => {
    expect(agyGeminiDir({ HOME: "/Users/u" })).toBe("/Users/u/.gemini");
    expect(agyHome({ HOME: "/Users/u" })).toBe("/Users/u/.gemini/antigravity-cli");
    expect(agyHome({ HOME: "/Users/u", AGENTSWITCH_AGY_HOME: "/x/gem" })).toBe("/x/gem/antigravity-cli");
    // Every test runs with it named (tests/setup.ts): none reaches the user's own.
    expect(agyGeminiDir()).toBe(process.env.AGENTSWITCH_AGY_HOME);
    expect(agyGeminiDir()).not.toContain(".gemini");
  });
});

describe("Antigravity's models and commands", () => {
  it("`agy models` is read; a model is offered once, with its variants as its levels", () => {
    const list = parseAgyModels(MODELS);
    expect(list).toHaveLength(10);
    expect(list[0]).toEqual({ id: "gemini-4-hydrogen-high", label: "Gemini 4 Hydrogen (High)" });
    expect(parseAgyModels("Please sign in with `agy` first.\n")).toEqual([]);
    const families = agyFamilies(list);
    expect(families.map((f) => [f.id, f.name, f.efforts, f.defaultEffort])).toEqual([
      ["gemini-4-hydrogen-high", "Gemini 4 Hydrogen", ["high", "xhigh", "medium", "low"], "high"],
      ["gemini-3.8-flash-high", "Gemini 3.8 Flash", ["high", "medium", "low"], "high"],
      ["claude-sonnet-4-6", "Claude Sonnet 4.6 (Thinking)", [], undefined],
      ["claude-opus-4-6-thinking", "Claude Opus 4.6 (Thinking)", [], undefined],
      ["gpt-oss-120b-medium", "GPT-OSS 120B", ["medium"], "medium"],
    ]);
    expect(agyNamed(families, "Gemini 3.8 Flash (Low)")).toEqual({ model: "gemini-3.8-flash-high", effort: "low" });
    expect(agyNamed(families, "gemini-4-hydrogen-xhigh")).toEqual({ model: "gemini-4-hydrogen-high", effort: "xhigh" });
    expect(agyNamed(families, "Claude Sonnet 4.6 (Thinking)")).toEqual({ model: "claude-sonnet-4-6", effort: null });
    expect(agyNamed(families, "Nothing")).toBeNull();
  });

  it("are offered for a new terminal's menus as the others are; the default follows the user's own settings", async () => {
    const list = parseAgyModels(MODELS);
    const plain = agyOffer(list);
    expect(plain).toMatchObject({ defaultName: "Gemini 4 Hydrogen", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high" });
    expect(plain.models.map((m) => m.id)).toEqual(["gemini-4-hydrogen-high", "gemini-3.8-flash-high", "claude-sonnet-4-6", "claude-opus-4-6-thinking", "gpt-oss-120b-medium"]);
    expect(plain.models[0]).toMatchObject({ name: "Gemini 4 Hydrogen", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high" });
    expect(plain.models[2]).toMatchObject({ name: "Claude Sonnet 4.6 (Thinking)", efforts: [] });
    expect(agyOffer(list, "Gemini 3.8 Flash (Low)")).toMatchObject({ defaultName: "Gemini 3.8 Flash", efforts: ["low", "medium", "high"], defaultEffort: "low" });
    expect(agyOffer(list, "Claude Opus 4.6 (Thinking)")).toMatchObject({ defaultName: "Claude Opus 4.6 (Thinking)" });
    expect(agyOffer(list, "Claude Opus 4.6 (Thinking)").efforts).toBeUndefined();
    // Its settings name the model new sessions start on; the offer follows the file.
    const home = tmp("models");
    expect(agyOwnModel(home)).toBeNull();
    writeFileSync(join(home, "settings.json"), JSON.stringify({ trustedWorkspaces: [] }));
    const offers = new ModelOffers({ agyBinary: "/bin/agy", agyHome: home, listClaude: async () => [], listAgy: async () => list, log: () => undefined });
    await offers.refresh();
    expect(offers.current().agy).toMatchObject({ defaultName: "Gemini 4 Hydrogen", defaultEffort: "high" });
    writeFileSync(join(home, "settings.json"), JSON.stringify({ model: "Gemini 3.8 Flash (Medium)", trustedWorkspaces: [] }, null, 2));
    expect(agyOwnModel(home)).toBe("Gemini 3.8 Flash (Medium)");
    expect(offers.current().agy).toMatchObject({ defaultName: "Gemini 3.8 Flash", defaultEffort: "medium" });
    expect(offers.agyNamed("Gemini 4 Hydrogen (Low)")).toEqual({ model: "gemini-4-hydrogen-high", effort: "low" });
    expect(new ModelOffers({ listClaude: async () => [] }).agyNamed("Gemini 4 Hydrogen (Low)")).toBeNull();
  });

  it("its commands for a completion's list: its own, and the skills it would load for the folder", () => {
    const root = tmp("commands");
    const home = join(root, "home"), cwd = join(root, "home", "work", "site");
    const skill = (dir: string, name: string, front: string) => { mkdirSync(join(dir, name), { recursive: true }); writeFileSync(join(dir, name, "SKILL.md"), `---\n${front}\n---\nbody\n`); };
    mkdirSync(join(cwd, ".git"), { recursive: true });
    skill(join(cwd, ".agents", "skills"), "ship", "name: ship-it\ndescription: Ship the site");
    skill(join(home, ".gemini", "config", "skills"), "notes", "description: Keep notes");
    skill(join(home, ".gemini", "antigravity-cli", "skills"), "tidy", "description: Tidy up");
    const names = slashCommands("agy", cwd, home).map((c) => `${c.source}:${c.name}`);
    expect(names).toEqual(expect.arrayContaining(["project:ship-it", "user:notes", "user:tidy", "builtin:model", "builtin:effort", "builtin:mcp", "builtin:rewind"]));
    expect(names).not.toContain("builtin:new");
  });

  it("the program a terminal starts: the one chosen (AGY_BIN), else where it is found, else where its installer puts it", () => {
    const root = tmp("bins");
    const userHome = join(root, "home");
    const program = (dir: string): string => { mkdirSync(dir, { recursive: true }); const path = join(dir, "agy"); writeFileSync(path, "#!/bin/sh\n"); chmodSync(path, 0o755); return path; };
    const targets = { harnesses: {} } as unknown as Parameters<typeof terminalBinaries>[0];
    const env = (extra: Record<string, string> = {}): NodeJS.ProcessEnv => ({ HOME: userHome, PATH: join(root, "bin"), ...extra });
    expect(terminalBinaries(targets, "", env()).agy).toBeUndefined();
    const installed = program(join(userHome, ".local", "bin"));
    expect(terminalBinaries(targets, "", env()).agy).toBe(installed);
    const onPath = program(join(root, "bin"));
    expect(terminalBinaries(targets, "", env()).agy).toBe(onPath);
    const chosen = program(join(root, "chosen"));
    expect(terminalBinaries(targets, "", env({ AGY_BIN: chosen })).agy).toBe(chosen);
  });
});

describe("the Chat Room's tools for Antigravity", () => {
  it("are one entry of ours in its MCP configuration, everything else there kept; written once and again when it is gone", () => {
    const gem = tmp("mcp");
    const NODE = "/n/node", KIT = "/s/kit.js";
    const file = join(gem, "config", "mcp_config.json");
    // The program has never run here (no folder of its own): nothing is made for it.
    expect(ensureAgyMcp(join(gem, "nowhere"), NODE, KIT, {})).toBe(false);
    expect(ensureAgyMcp(null, NODE, KIT, {})).toBe(false);
    // Turned off: not written.
    expect(ensureAgyMcp(gem, NODE, KIT, { AGENTSWITCH_AGY_MCP: "0" })).toBe(false);
    expect(existsSync(file)).toBe(false);
    // The program itself leaves an empty file there.
    mkdirSync(join(gem, "config"));
    writeFileSync(file, "");
    expect(ensureAgyMcp(gem, NODE, KIT, {})).toBe(true);
    expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ mcpServers: { [AGY_MCP_SERVER]: agyMcpEntry(NODE, KIT) } });
    const written = readFileSync(file, "utf8");
    expect(ensureAgyMcp(gem, NODE, KIT, {})).toBe(true);
    expect(readFileSync(file, "utf8")).toBe(written);
    // The user's own servers and other keys stay; ours is added, and put right when it reads otherwise.
    writeFileSync(file, JSON.stringify({ theme: "x", mcpServers: { mine: { command: "node", args: ["s.js"], env: { K: "v" } }, [AGY_MCP_SERVER]: { command: "/old", args: [] } } }));
    expect(ensureAgyMcp(gem, NODE, KIT, {})).toBe(true);
    expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ theme: "x", mcpServers: { mine: { command: "node", args: ["s.js"], env: { K: "v" } }, [AGY_MCP_SERVER]: agyMcpEntry(NODE, KIT) } });
    // Switched off there by the user (`agy mcp disable agentswitch`): left off, and the terminal goes without.
    writeFileSync(file, JSON.stringify({ mcpServers: { [AGY_MCP_SERVER]: { ...agyMcpEntry(NODE, KIT), disabled: true } } }));
    expect(ensureAgyMcp(gem, NODE, KIT, {})).toBe(false);
    expect(JSON.parse(readFileSync(file, "utf8")).mcpServers[AGY_MCP_SERVER].disabled).toBe(true);
    // A file that does not parse is left alone.
    writeFileSync(file, "{ nope");
    expect(ensureAgyMcp(gem, NODE, KIT, {})).toBe(false);
    expect(readFileSync(file, "utf8")).toBe("{ nope");
  });

  it("the entry is the kit's server under the service's node, with no tools outside an AgentSwitch terminal (as Grok's table)", () => {
    expect(agyMcpEntry("/n/node", "/s/kit.js")).toEqual({ command: "/n/node", args: ["/s/kit.js", "--quiet-outside"] });
    // Another node or script (the service moved): the entry is written again, what the user set beside it kept.
    const gem = tmp("mcp-moved");
    const file = join(gem, "config", "mcp_config.json");
    mkdirSync(join(gem, "config"));
    writeFileSync(file, JSON.stringify({ mcpServers: { [AGY_MCP_SERVER]: { ...agyMcpEntry("/old/node", "/s/kit.js"), timeout: 5 } } }));
    expect(ensureAgyMcp(gem, "/new/node", "/s/kit.js", {})).toBe(true);
    expect(JSON.parse(readFileSync(file, "utf8")).mcpServers[AGY_MCP_SERVER]).toEqual({ command: "/new/node", args: ["/s/kit.js", "--quiet-outside"], timeout: 5 });
  });

  it("includes enterprise AI Code and Vertex AI hosts in MODEL_HOSTS for agy redaction (#5070)", () => {
    for (const h of ["cloudcode-pa.googleapis.com", "aicode.googleapis.com", "businessaicode.googleapis.com", "aiplatform.googleapis.com", "*.aiplatform.googleapis.com"]) {
      expect(MODEL_HOSTS).toContain(h);
    }
  });

  it("preserves agy's live modeNow in goesOnWith (#5070)", () => {
    const info = (modeNow: string | null, mode: "manual" | "auto" | "bypass" = "manual") =>
      ({ harness: "agy", mode, modeNow, model: "gemini-4-neon-high", modelNow: null, modelBeforeFallback: null }) as unknown as TerminalInfo;
    expect(goesOnWith(info("auto", "manual")).mode).toBe("auto");
    expect(goesOnWith(info("bypassPermissions", "manual")).mode).toBe("bypass");
    expect(goesOnWith(info("plan", "auto")).mode).toBe("manual");
    expect(goesOnWith(info("acceptEdits", "auto")).mode).toBe("manual");
    expect(goesOnWith(info("default", "auto")).mode).toBe("manual");
    expect(goesOnWith(info(null, "auto")).mode).toBe("auto");
  });

  it("does not double /v1beta when probing an agy relay whose baseUrl already ends with /v1beta (#5070)", async () => {
    const seen: string[] = [];
    const res = await probeModels("agy", "https://relay.example.com/v1beta/", "test-key", async (input) => {
      seen.push(String(input));
      return new Response(JSON.stringify({ models: [{ name: "models/gemini-2.5-pro" }] }), { headers: { "content-type": "application/json" } });
    });
    expect(seen).toEqual(["https://relay.example.com/v1beta/models?pageSize=1000"]);
    expect(res).toEqual({ models: ["gemini-2.5-pro"] });
  });

  it("reads full agy Simple View record with thinking, tool outputs, step expansion, images, pagination, and DB errors (#5070)", () => {
    const gem = tmp("agy-full-record");
    const home = join(gem, "antigravity-cli");
    const id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
    const cwd = "/work/proj";
    const imgFile = join(gem, "shot.png");
    // Minimal valid 1x1 PNG header bytes.
    writeFileSync(imgFile, Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]));

    const transcript = agyTranscript(home, id);
    mkdirSync(join(home, "brain", id, ".system_generated", "logs"), { recursive: true });
    mkdirSync(join(home, "conversations"), { recursive: true });
    const lines = [
      { step_index: 0, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: "2026-12-24T01:00:00Z", content: "<USER_REQUEST>\nFirst turn\n</USER_REQUEST>" },
      { step_index: 1, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: "2026-12-24T01:00:02Z", model: "gemini-4-neon-high", input_tokens: 1200, cache_read_tokens: 800, thinking: "Let me check the files.", tool_calls: [
        { name: "run_command", args: { CommandLine: JSON.stringify("echo hi\nexit 1"), toolSummary: JSON.stringify("Run check") } },
        { name: "read_file", args: { Path: JSON.stringify("/work/proj/src/a.ts") } },
      ] },
      { step_index: 2, source: "MODEL", type: "GENERIC", status: "DONE", exit_code: 1, created_at: "2026-12-24T01:00:03Z", content: "hi\nboom failed" },
      { step_index: 3, source: "MODEL", type: "GENERIC", status: "DONE", created_at: "2026-12-24T01:00:04Z", content: "Showing image", media: [{ mime_type: "image/png", uri: `file://${imgFile}` }] },
      { step_index: 4, source: "MODEL", type: "PLANNER_RESPONSE", status: "DONE", created_at: "2026-12-24T01:00:05Z", model: "gemini-4-neon-high", input_tokens: 1500, cache_read_tokens: 500, content: "Done checking." },
      { step_index: 5, source: "SYSTEM", type: "CHECKPOINT", status: "DONE", created_at: "2026-12-24T01:00:06Z", content: "compacted" },
      { step_index: 6, source: "USER_EXPLICIT", type: "USER_INPUT", status: "DONE", created_at: "2026-12-24T01:00:10Z", content: "<USER_REQUEST>\nSecond turn\n</USER_REQUEST>" },
      { step_index: 7, source: "SYSTEM", type: "ERROR_MESSAGE", status: "DONE", created_at: "2026-12-24T01:00:11Z", error: "429 quota exceeded" },
    ];
    writeFileSync(transcript, lines.map((l) => JSON.stringify(l)).join("\n") + "\n");

    const rec = readRecord("agy", transcript, { cwd });
    expect(rec).not.toBeNull();
    expect(rec!.usage).toEqual({ model: "gemini-4-neon-high", used: 2000 });
    expect(rec!.items.map((i) => i.type)).toEqual(["user", "answer", "work", "answer", "note", "user", "note"]);
    expect(rec!.items[1]).toMatchObject({ type: "answer", thinking: true, text: "Let me check the files." });
    const work = rec!.items[2] as Extract<NonNullable<typeof rec>["items"][number], { type: "work" }>;
    expect(work.steps).toHaveLength(2);
    expect(work.steps[0]).toMatchObject({ kind: "run", note: "Run check", failed: true, out: "hi\nboom failed" });
    expect(work.steps[1]).toMatchObject({ kind: "read", text: "src/a.ts", images: 1 });
    expect(rec!.items[4]).toMatchObject({ type: "note", text: "Compacted" });
    expect(rec!.items[6]).toMatchObject({ type: "note", text: "Error: 429 quota exceeded" });

    // Step expansion & image serving work by work.id.
    const detail = readStep("agy", transcript, { work: work.id, n: 0, cwd });
    expect(detail).toMatchObject({ kind: "run", text: "echo hi\nexit 1", out: "hi\nboom failed", failed: true });
    const img = readStepImage("agy", transcript, { work: work.id, n: 1, k: 0, cwd });
    expect(img?.type).toBe("image/png");
    expect(img?.data.length).toBe(8);

    // Pagination via limit + before cursor.
    const page1 = readRecord("agy", transcript, { cwd, limit: 3 });
    expect(page1!.more).toBe(true);
    expect(page1!.items).toHaveLength(3);
    const page2 = readRecord("agy", transcript, { cwd, limit: 10, before: page1!.cursor });
    expect(page2!.more).toBe(false);
    expect(page2!.items.map((i) => i.type)).toEqual(["user", "answer", "work", "answer"]);
  });
});

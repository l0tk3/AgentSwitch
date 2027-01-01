/** How each agent starts in an AgentSwitch terminal (docs/terminal-v0.md §2–3): the service builds the command line
 *  (clients only name the agent, folder, model and a session to resume), the env carries the gate like the managed
 *  executors', and the hooks go into this terminal's own settings — the user's global agent configuration is never
 *  touched, so agents they start in iTerm are unaffected. */

import { acpPlan } from "./acp.js";
import { profileEnvironment } from "./profileEnvironment.js";
import { EFFORT, effortArgs } from "../harness/efforts.js";
import { codexHookArgs } from "./codexHooks.js";
import { GROK_HOOK_NODE, GROK_HOOK_SCRIPT } from "./grokHooks.js";
import { claudeStatusLine, ownStatusLine } from "./meter.js";
import { AGY_HOME_VAR, AGY_HOOK_NODE, AGY_HOOK_SCRIPT, agyDenyRules, agySettings } from "./agy.js";
import { CodexCompanion } from "./codexTerminal.js";
import { writeCodexCatalog } from "./codexCatalog.js";
import { homedir } from "node:os";
import { codexLayerArgs, codexNamesOwnProfile, codexTakesLayer } from "./codexLayer.js";
import { CODEX_DAYBREAK_FEATURE } from "../harness/codexFeatures.js";
import { OpenCodeCompanion } from "./opencodeTerminal.js";
import { agyTrustKeys, pretrust, trustsFolder, type TrustList } from "./trustedFolders.js";
import { mkdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { which } from "../util/which.js";
import { fileURLToPath } from "node:url";
import { CODEX_FILE_STORE } from "./signIn.js";
import { protectedDeny } from "../core/opencodeDeny.js";
import { KEYED_PROVIDER, keyedModel, OPENCODE_KEY_VAR, opencodeKeyed, opencodeProviders, PI_PROVIDER_VAR, piProvider, writeGrokProvider } from "./keyedProviders.js";
import { rootSpellings, type ProtectedPaths } from "../core/protected.js";
import { CLAUDE_BG_ID, type Companion, type LaunchPlan, type LaunchRequest, type Launcher, type TerminalHarness } from "./host.js";
import type { Holding } from "./held.js";

/** The hook command's script next to this module: hookClient.js in dist/, hookClient.ts under tsx (node strips its types). */
const EXT = import.meta.url.endsWith(".ts") ? "ts" : "js";
/** The Chatroom Kit's tool server (roomKitClient.ts). */
export const ROOM_KIT_SCRIPT = fileURLToPath(new URL(`./roomKitClient.${EXT}`, import.meta.url));
/** The local Edge CLI script injected into managed terminals as `AGENTSWITCH_EDGE_CLI` (#7846). */
export const EDGE_CLI_SCRIPT = fileURLToPath(new URL(`./edgeCli.${EXT}`, import.meta.url));
/** Its name in each agent's configuration: its tools show as `room_post`, … under it. */
export const ROOM_SERVER = "chatroom";
export const HOOK_SCRIPT = fileURLToPath(new URL(`./hookClient.${EXT}`, import.meta.url));
/** pi's extension (piExtension.ts; pi loads TypeScript itself). */
export const PI_EXTENSION = fileURLToPath(new URL(`./piExtension.${EXT}`, import.meta.url));
/** The program of a terminal whose agent is spoken to over ACP (acpDriver.ts, docs/acp-v0.md). */
export const ACP_DRIVER = fileURLToPath(new URL(`./acpDriver.${EXT}`, import.meta.url));

/** Seconds Claude Code waits for the permission hook: a screen has this long to answer before the terminal asks. */
export const PERMISSION_HOOK_TIMEOUT_S = 30 * 60;
export const QUICK_HOOK_TIMEOUT_S = 10;
/** How long the program a resting Claude Code leaves waiting for a room message may wait. */
export const REST_HOOK_TIMEOUT_S = 12 * 3600;

export type LauncherOptions = {
  /** Agent executables; a missing one cannot be started. */
  readonly binaries: Partial<Record<TerminalHarness, string>>;
  /** The service's local URL the hook command calls (http://127.0.0.1:<port>). */
  readonly hookUrl: () => string;
  /** Per-terminal files (settings, MCP config) go under here: `<dir>/<id>/`. The managed executors may not read it. */
  readonly stateDir: string;
  readonly node?: string;
  readonly hookScript?: string;
  readonly piExtension?: string;
  /** The ACP program of an agent whose new terminals run over ACP now (acp.ts `AcpAgents.command`), or null: its own
   *  screen. Asked at each start. */
  readonly acp?: (harness: TerminalHarness) => readonly string[] | null;
  readonly acpDriver?: string;
  readonly env?: NodeJS.ProcessEnv;
  /** The protected paths (terminals: only the credentials at rest, `terminalProtected`): each agent gets them refused its
   *  own way (docs/terminal-v0.md §3). */
  readonly protected?: ProtectedPaths;
  /** Codex gets AgentSwitch's hooks (status, permission requests, the protected-path check), once the user's Codex
   *  trusts them (codexHooks.ts) — in the folder it runs in: a profile's (`home`) or the Mac's own; until then it goes
   *  without and its status is guessed. */
  readonly codexHooks?: (home?: string) => boolean;
  /** Grok gets AgentSwitch's hooks (status, the protected-path check, its sub-agents) where AgentSwitch's hook file
   *  is in the folder Grok keeps its own in (grokHooks.ts `ensureGrokHooks`) — the terminal's `GROK_HOME` (`home`): a
   *  profile's own, or the Mac's; else it goes without and its status is read from its window title and its output. */
  readonly grokHooks?: (home?: string) => boolean;
  /** The Chatroom Kit's server is in Grok's config.toml (grokHooks.ts `ensureGrokKit`), looked for at each start in the
   *  terminal's `GROK_HOME` (`home`); absent or false: a Grok session has no room tools. */
  readonly grokKit?: (home?: string) => boolean;
  /** Antigravity gets the Chat Room's tools where AgentSwitch's entry is in its MCP configuration (agy.ts
   *  `ensureAgyMcp`), looked for as each of its terminals starts; else it goes without them. */
  readonly agyMcp?: () => boolean;
  /** Antigravity gets AgentSwitch's native `Stop` hook (`hooks.json`, `ensureAgyHooks`) for queued room delivery at
   *  turn end; absent or false: queued messages still fall back to `host.say` on idle. */
  readonly agyHooks?: () => boolean;
  /** OpenCode's TUI attaches to a private server the service starts and watches (status, permission requests;
   *  opencodeTerminal.ts); without it, or when that server does not start, it runs `--standalone` and its status is
   *  guessed. */
  readonly opencodeServer?: boolean;
  /** Codex's TUI attaches to a private app-server the service starts (codexTerminal.ts), so a screen can set its
   *  model and reasoning effort. Without it, or when that server does not start, Codex runs on its own as before. */
  readonly codexServer?: boolean;
  /** Codex has its Daybreak switch here (its program knows the feature, the account has the program;
   *  models/modelOffers.ts): a terminal is started with the feature enabled, for that terminal alone
   *  (docs/simple-view-v0.md §5.8). */
  readonly codexDaybreak?: () => boolean;
  /** Codex's MCP servers switched off under the profile whose folder this is (absent: the Mac's own), by name
   *  (profiles/addons.ts): the terminal starts with each `enabled = false`. */
  readonly codexMcpOff?: (configHome: string | undefined) => readonly string[];
  /** This Codex takes a configuration layer of AgentSwitch's own (codexLayer.ts); default: asked of the program. */
  readonly codexLayer?: (binary: string) => boolean;
  /** The shared browser for the agent (docs/browser-v0.md §2 给 agent, terminal-v0 §3): the agent bridge's command for
   *  terminal `id`, made when it starts (a session of its own). It is the `browser` MCP server as it is: a terminal is
   *  not behind the credential gate (docs/profiles-v0.md §8, 2026-10-08), so its agent sees a page as the page is.
   *  Codex, Claude Code and OpenCode; absent or null: no browser tool. */
  /** Tests: the Chatroom Kit's tool server (default ROOM_KIT_SCRIPT). */
  readonly roomKitScript?: string;
  /** The local Edge CLI script exposed via `AGENTSWITCH_EDGE_CLI` (default EDGE_CLI_SCRIPT). */
  readonly edgeCliScript?: string;
  /** Where the rooms' shared folders are (docs/chatroom-v0.md §9): Claude Code (by a permission rule) and Codex (as
   *  one more writable folder) are let read and write there from the start — a session is seated in a room long after
   *  it started. Absent: not. */
  readonly roomFiles?: string;
  readonly browser?: (req: { readonly id: string; readonly harness: TerminalHarness; readonly cwd: string; /** The profile's own browser rather than the shared one (docs/profiles-v0.md §5.1). */ readonly browserKey?: string }) => BridgeCommand | null;
  /** Terminals that outlive the service (docs/terminal-v0.md §10): companions' servers run on held ptys too. */
  readonly holding?: Holding | null;
  /** The folders trusted in AgentSwitch (trustedFolders.ts): an agent started in one, or below one, finds it already
   *  trusted in its own configuration (its profile's), and does not ask. Absent: none. */
  readonly trustedFolders?: () => readonly string[] | TrustList;
};

/** The bridge's command line; with the session it was made for, which a held terminal keeps for the next daemon. */
export type BridgeCommand = readonly string[] & { readonly minted?: { readonly session: string; readonly token: string; readonly key?: string } };

/** The agents given the browser tool: a session of the shared browser minted for each of their terminals. */
export const BROWSER_HARNESSES: ReadonlySet<TerminalHarness> = new Set(["claude-code", "codex", "opencode", "agy", "grok"]);
/** Those of them that take MCP servers from their own configuration files only, none for one start (user #712: agy
 *  could not use AgentSwitch's browser): the Chatroom Kit's server, the one entry of ours there, carries the browser
 *  tools too — in a terminal of ours it is given that terminal's session by the service (`/terminals/room`, op
 *  `browser`) and lists the browser's tools beside the room's (roomKitClient.ts). */
export const KIT_BROWSER_HARNESSES: ReadonlySet<TerminalHarness> = new Set(["agy", "grok"]);
/** The MCP server's name in each agent's configuration: its tools show as `browser_navigate`, … under it. */
export const BROWSER_SERVER = "browser";
/** What a terminal's agent is told about the `browser` tools it has (docs/browser-v0.md §6 告诉 agent 用哪个, 2026-10-03,
 *  user: 怎么着么费劲呢，codex调用浏览器，我看他默认还是加载chrome): its own browser tools are there too — Chrome DevTools,
 *  computer use, Playwright —, and without a word it picks any, starting a browser of its own. Theirs stay usable by name. */
export const BROWSER_GUIDANCE =
  "This terminal runs in AgentSwitch. To open, look at, check or operate anything in a web browser (a site, a local dev " +
  "server, a page or picture you made), use the tools of the `browser` MCP server: browser_navigate, browser_snapshot, " +
  "browser_take_screenshot, browser_click, browser_type and the rest (some agents list them as mcp__browser__browser_navigate " +
  "and so on). They drive AgentSwitch's shared browser, which the user watches and can take over from the Mac and the " +
  "iPhone, signed in as the user. It opens http(s) pages only: serve a local file from a local server (python3 -m " +
  "http.server on 127.0.0.1) and open that. Do not use any other browser (Chrome DevTools, Safari or another app through " +
  "computer use, an in-app browser, Playwright scripts) unless the user asks for that one by name.";

/** The user's own `developer_instructions` at the top of Codex's config.toml: the terminal's `-c` would replace them, so
 *  then it sets none (the browser tools keep their own descriptions). */
export function codexHasOwnInstructions(env: NodeJS.ProcessEnv): boolean {
  const home = env.CODEX_HOME || (env.HOME ? join(env.HOME, ".codex") : "");
  if (!home) return false;
  let text: string;
  try { text = readFileSync(join(home, "config.toml"), "utf8"); } catch { return false; }
  for (const line of text.split("\n")) {
    if (/^\s*\[/.test(line)) return false;   // the first table: the top level is over
    if (/^\s*developer_instructions\s*=/.test(line)) return true;
  }
  return false;
}

/** Codex gives an MCP tool call 60 s by default: a call waits up to two minutes while a person holds its tab. */
const BROWSER_TOOL_TIMEOUT_S = 300;

/** The browser tool as an MCP server: the agent bridge itself (browser/agents.ts), which carries MCP to the service.
 *  Until 2026-10-08 the gate stood in front (`secret-gate browser -- <the bridge>`). */
export type BrowserServer = { readonly command: string; readonly args: readonly string[]; readonly env: Record<string, string> };

export function browserServer(bridge: readonly string[]): BrowserServer | null {
  const [command, ...args] = bridge;
  return command ? { command, args, env: {} } : null;
}

/** Codex with what it reports of itself switched off (config keys of 0.171: `analytics.enabled`, `feedback.enabled`,
 *  `check_for_update_on_startup`). */
export const CODEX_NO_UPDATE_CHECK: readonly string[] = ["-c", "check_for_update_on_startup=false"];
export const CODEX_QUIET: readonly string[] = ["-c", "analytics.enabled=false", "-c", "feedback.enabled=false", ...CODEX_NO_UPDATE_CHECK];

/** Codex's `-c` overrides for the browser server (its session config, never the user's config.toml). */
export function codexBrowserArgs(server: BrowserServer): string[] {
  const key = `mcp_servers.${BROWSER_SERVER}`;
  return [
    "-c", `${key}.command=${JSON.stringify(server.command)}`,
    "-c", `${key}.args=${JSON.stringify(server.args)}`,
    "-c", `${key}.env=${tomlInline(server.env)}`,
    "-c", `${key}.tool_timeout_sec=${BROWSER_TOOL_TIMEOUT_S}`,
  ];
}

/** The variables a terminal's own programs know it by. */
const TERMINAL_VARS = ["AGENTSWITCH_TERMINAL_ID", "AGENTSWITCH_TERMINAL_URL", "AGENTSWITCH_TERMINAL_HOOK_TOKEN"] as const;

/** Codex's `-c` overrides for the Chatroom Kit's server (docs/chatroom-v0.md §6). Codex starts a tool server with a
 *  bare environment; the terminal's three variables are passed on by name (`env_vars`), so the hook token is on no
 *  command line. */
export function codexRoomArgs(node: string, script: string): string[] {
  const key = `mcp_servers.${ROOM_SERVER}`;
  return ["-c", `${key}.command=${JSON.stringify(node)}`, "-c", `${key}.args=${JSON.stringify([script])}`, "-c", `${key}.env_vars=${JSON.stringify(TERMINAL_VARS)}`];
}

/** The hook command a terminal's agent runs (the service's node and hook client). */
export const hookCommandOf = (opts: Pick<LauncherOptions, "node" | "hookScript">): string =>
  `${shq(opts.node ?? process.execPath)} ${shq(opts.hookScript ?? HOOK_SCRIPT)}`;

/** OpenAI's own address, where a key goes when the profile names no other (profiles/store.ts `API_HOME`). */
const OPENAI_API = "https://api.openai.com/v1";
/** Codex's own name for the provider a profile that pays by a key is: in its configuration for this terminal alone. */
export const CODEX_KEY_PROVIDER = "agentswitch";

/** Codex started on a profile that pays by a key (docs/profiles-v0.md §3.6): a provider of this terminal's own — the
 *  address, and a command Codex runs for the key (the hook program's `key`, which asks this service) — chosen over
 *  whatever the folder it runs in is signed in to. Seen on Codex 0.163 (scripts/api_key_probe.ts). */
/** The model provider the user's own Codex runs under: `model_provider` at the top of their `config.toml`
 *  (`$CODEX_HOME`, else `~/.codex`), else OpenAI's — never AgentSwitch's own, which only a key profile's terminal
 *  defines. */
export function codexOwnProvider(env: NodeJS.ProcessEnv): string {
  const file = join(env.CODEX_HOME || join(env.HOME ?? "", ".codex"), "config.toml");
  let text = "";
  try { text = readFileSync(file, "utf8"); } catch { return "openai"; }
  for (const line of text.split("\n")) {
    if (/^\s*\[/.test(line)) break;
    const named = /^\s*model_provider\s*=\s*"([^"]+)"/.exec(line)?.[1];
    if (named) return named === CODEX_KEY_PROVIDER ? "openai" : named;
  }
  return "openai";
}

export function codexKeyProviderArgs(node: string, script: string, api: { readonly name: string; readonly baseUrl?: string }): string[] {
  const provider = `{ name = ${JSON.stringify(api.name)}, base_url = ${JSON.stringify(api.baseUrl ?? OPENAI_API)}, wire_api = "responses", auth = { command = ${JSON.stringify(node)}, args = ${JSON.stringify([script, "key"])} } }`;
  return ["-c", `model_provider=${JSON.stringify(CODEX_KEY_PROVIDER)}`, "-c", `model_providers.${CODEX_KEY_PROVIDER}=${provider}`];
}

/** Markers of the Claude Code session the service itself was started from (a developer running it from Claude Code):
 *  inherited, they make the new agent think it is a child session (no transcript) and hand it that session's messaging
 *  token. The user's own settings (ANTHROPIC_*, CLAUDE_CONFIG_DIR, …) stay. */
const PARENT_SESSION = /^(CLAUDECODE|CLAUDE_PID|CLAUDE_EFFORT|CLAUDE_CODE_(CHILD_SESSION|ENTRYPOINT|EXECPATH|SSE_PORT|SESSION_[A-Z_]+|MESSAGING_[A-Z_]+))$/;

export function withoutParentSession(env: NodeJS.ProcessEnv): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(env)) if (v !== undefined && !PARENT_SESSION.test(k)) out[k] = v;
  return out;
}

/** A double-quoted shell word (the hook command is run by a shell). */
const shq = (s: string): string => `"${s.replace(/(["\\$`])/g, "\\$1")}"`;

/** Claude Code's hooks for one terminal: status events and the permission request, all through the hook command. With
 *  the protected paths, also its own deny rules for them (`//` = from the filesystem root): they hold for the built-in
 *  file tools even when the service does not answer the hook (which then lets the call through). */
/** `open` and `BROWSER` for a terminal whose profile has a browser of its own: a small program put first on the PATH
 *  under the name `open` (what Claude Code calls to show a page on macOS; `xdg-open` elsewhere) and named as `BROWSER`
 *  (what other tools call). Given a web address and nothing else to do with it, it asks this service to open the address
 *  in the profile's browser; anything else it hands to the system's own opener. If the service does not take the
 *  address it fails, saying so — it does not fall back to the user's browser. */
export function openInProfileBrowser(dir: string, path: string, platform: NodeJS.Platform = process.platform): Record<string, string> {
  const bin = join(dir, "bin"), file = join(bin, "open");
  mkdirSync(bin, { recursive: true, mode: 0o700 });
  // The system's own opener, found before this folder joins the PATH (the shim would otherwise call itself).
  const system = platform === "darwin" ? "/usr/bin/open" : which("xdg-open", path);
  const other = system ? `exec ${shq(system)} "$@"` : `echo "AgentSwitch: no program here opens $*." >&2; exit 1`;
  writeFileSync(file, `#!/bin/sh
# AgentSwitch: a web address is opened in this terminal's profile's own browser (docs/profiles-v0.md §5.1).
url=""
for a in "$@"; do
  case "$a" in
    http://*|https://*) url="$a" ;;
    -*) ;;
    *) ${other} ;;
  esac
done
[ -n "$url" ] || { ${other} ; }
# As JSON: the service's local listener takes no other body (api/localGuard.ts). Asked of this machine itself, whatever
# proxy this terminal has.
esc=$(printf '%s' "$url" | /usr/bin/sed -e 's/\\\\/\\\\\\\\/g' -e 's/"/\\\\"/g')
code=$(/usr/bin/curl -s -m 40 --noproxy '*' -o /dev/null -w '%{http_code}' -X POST "$AGENTSWITCH_TERMINAL_URL/terminals/open" \\
  -H "content-type: application/json" -H "x-agentswitch-terminal: $AGENTSWITCH_TERMINAL_ID" -H "authorization: Bearer $AGENTSWITCH_TERMINAL_HOOK_TOKEN" \\
  --data-binary "{\\"url\\":\\"$esc\\"}")
[ "$code" = "200" ] && exit 0
echo "AgentSwitch: this address was not opened in the profile's browser ($code). Open it yourself in a browser that leaves this machine the same way." >&2
exit 1
`, { mode: 0o755 });
  if (platform !== "darwin") { rmSync(join(bin, "xdg-open"), { force: true }); symlinkSync("open", join(bin, "xdg-open")); }
  return { PATH: `${bin}:${path}`, BROWSER: file };
}

/** The folders trusted for this start: opened with its box unticked (`trust: false`, user #4186), what is trusted only
 *  by being opened here is not. */
function trustFor(req: LaunchRequest, list: readonly string[] | TrustList): readonly string[] | TrustList {
  return req.trust === false && "folders" in list ? { ...list, opened: false } : list;
}

/** A profile that pays by a key at another vendor's address (user 2026-11-23, `dpsk` at DeepSeek): Claude Code's own
 *  names — Opus, Fable, Sonnet, Haiku, and the small model it uses on its own — are sent there as `claude-…`, which the
 *  address does not serve and quietly answers with its own default. Each is pointed at the profile's model, under that
 *  name in Claude Code's `/model` menu. Nothing without a model, or at Anthropic's own address. */
const originOf = (url: string): string => { try { return new URL(url).origin; } catch { return url; } };
export function vendorAliases(api: LaunchRequest["api"]): Record<string, string> {
  const model = api?.model?.trim();
  if (!model || !api?.baseUrl || originOf(api.baseUrl) === "https://api.anthropic.com") return {};
  const out: Record<string, string> = { ANTHROPIC_SMALL_FAST_MODEL: model };
  for (const family of ["OPUS", "FABLE", "SONNET", "HAIKU"]) { out[`ANTHROPIC_DEFAULT_${family}_MODEL`] = model; out[`ANTHROPIC_DEFAULT_${family}_MODEL_NAME`] = model; }
  return out;
}

/** The environment that sends a process's traffic through `proxy`, in both spellings tools read; what is on this
 *  Mac goes straight. */
export function proxyEnv(proxy: string): Record<string, string> {
  const local = "127.0.0.1,localhost,::1";
  return { HTTPS_PROXY: proxy, HTTP_PROXY: proxy, ALL_PROXY: proxy, https_proxy: proxy, http_proxy: proxy, all_proxy: proxy, NO_PROXY: local, no_proxy: local };
}

export function claudeHookSettings(command: string, prot?: ProtectedPaths, roomFiles?: string): Record<string, unknown> {
  const hook = (timeout: number) => [{ matcher: "*", hooks: [{ type: "command", command, timeout }] }];
  // Beside the hook itself, a program left waiting when the session comes to rest (docs/chatroom-v0.md §12): a Chat
  // Room message for this session ends it, and Claude Code wakes up with what it said (`asyncRewake`). In the
  // background; it costs nothing while no message comes. Its time is said: left unsaid, Claude Code ended it after ten
  // minutes, and a session at rest longer than that was never woken (2026-11-23).
  const resting = (timeout: number) => [{ matcher: "*", hooks: [{ type: "command", command, timeout }, { type: "command", command: `${command} wait`, asyncRewake: true, timeout: REST_HOOK_TIMEOUT_S }] }];
  const rule = (tool: string, path: string) => [`${tool}(/${path})`, `${tool}(/${path}/**)`];
  const deny = prot ? [...new Set([...(prot.readDenied ?? []).flatMap(rootSpellings).flatMap((p) => rule("Read", p)), ...prot.roots.flatMap(rootSpellings).flatMap((p) => rule("Edit", p))])] : [];
  // The rooms' shared folders (docs/chatroom-v0.md §9) are read and written without asking, by a rule and not as
  // one more working folder: `--add-dir` made Claude Code ask at every start whether the folder is trusted.
  const allow = roomFiles ? [`Read(/${roomFiles}/**)`, `Edit(/${roomFiles}/**)`] : [];
  return {
    ...(deny.length || allow.length ? { permissions: { ...(allow.length ? { allow } : {}), ...(deny.length ? { deny } : {}) } } : {}),
    hooks: {
      SessionStart: resting(QUICK_HOOK_TIMEOUT_S),
      UserPromptSubmit: hook(QUICK_HOOK_TIMEOUT_S),
      Notification: hook(QUICK_HOOK_TIMEOUT_S),
      Stop: resting(QUICK_HOOK_TIMEOUT_S),
      // The turn ended on an API error: the Mac's Live Activity says so (assistant-v0 §4).
      StopFailure: hook(QUICK_HOOK_TIMEOUT_S),
      // The protected-path floor, in every permission mode (bypass included): the service answers deny or nothing.
      PreToolUse: hook(QUICK_HOOK_TIMEOUT_S),
      // Tells the service a permission request was answered in the terminal (the tool ran).
      PostToolUse: hook(QUICK_HOOK_TIMEOUT_S),
      // Sub-agents at work, for the tree (docs/terminal-v0.md §1).
      SubagentStart: hook(QUICK_HOOK_TIMEOUT_S),
      SubagentStop: hook(QUICK_HOOK_TIMEOUT_S),
      // A change of model (docs/simple-view-v0.md §5.4): one a screen of ours asked for goes through without Claude
      // Code's own question, and the model it is on afterwards is what the screens show.
      PreModelSwitch: hook(QUICK_HOOK_TIMEOUT_S),
      PostModelSwitch: hook(QUICK_HOOK_TIMEOUT_S),
      PermissionRequest: hook(PERMISSION_HOOK_TIMEOUT_S),
    },
  };
}

/** Antigravity under a profile that pays by a key: `sh -c <this> sh <node> <hook script> <agy> <its arguments>`. The
 *  key is asked of the service; without one nothing is started (the hook program has said why on the terminal). */
export const AGY_KEYED = 'k="$("$1" "$2" key)" || exit 1; [ -n "$k" ] || { printf "AgentSwitch: missing API key\\n" >&2; exit 1; }; shift 2; export GEMINI_API_KEY="$k"; exec "$@"';

export function agentLauncher(opts: LauncherOptions): Launcher {
  const node = opts.node ?? process.execPath;
  const script = opts.hookScript ?? HOOK_SCRIPT;
  const hookCommand = hookCommandOf(opts);
  // A held terminal's companion server is held too, next to the terminal's own holder (docs/terminal-v0.md §10).
  const heldServer = (dir: string, id: string) => (opts.holding ? { held: { holding: opts.holding, socket: join(dir, "serve.sock"), unit: `agentswitch-term-${id}-serve` } } : {});
  // The browser session made for the plan being made (a launch is synchronous).
  let minted: BridgeCommand["minted"] | null = null;
  const plans = (req: LaunchRequest, overAcp: boolean): LaunchPlan => {
    const file = opts.binaries[req.harness];
    if (!file) throw new Error(`${req.harness} is not installed on this Mac`);
    const dir = join(opts.stateDir, req.id);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    // A terminal is a terminal: the agent and what it runs have the service's own environment and this terminal's
    // three variables — no proxy and no certificate of the credential gate, none of its tools (docs/profiles-v0.md §8,
    // 2026-10-08). What stays closed is the credentials at rest (`protected`).
    const env: Record<string, string> = {
      ...profileEnvironment(withoutParentSession(opts.env ?? process.env), req),
      TERM: "xterm-256color",
      COLORTERM: "truecolor",
      AGENTSWITCH_TERMINAL_ID: req.id,
      AGENTSWITCH_TERMINAL_URL: opts.hookUrl(),
      AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken,
      AGENTSWITCH_EDGE_CLI: opts.edgeCliScript ?? EDGE_CLI_SCRIPT,
    };
    // What another terminal of ours was given for its key or hook runner is not this one's (the service itself started from one).
    delete env[OPENCODE_KEY_VAR];
    delete env[PI_PROVIDER_VAR];
    delete env[AGY_HOOK_NODE];
    delete env[AGY_HOOK_SCRIPT];
    delete env[GROK_HOOK_NODE];
    delete env[GROK_HOOK_SCRIPT];
    // A profile with a proxy of its own (docs/profiles-v0.md §4): what the agent and the commands it runs send
    // leaves through it. What stays on this Mac — the hook, the browser bridge, a local server — does not.
    const proxied = req.gate ? proxyEnv(req.gate.proxy) : req.proxy ? proxyEnv(req.proxy) : null;
    if (proxied) Object.assign(env, proxied);
    // Through the model traffic gateway (vault/modelGate.ts; user #320-#332): the proxy above is it, the profile's
    // own being its way on; its CA is trusted besides the usual roots (Node's extra CA; the roots with it for
    // OpenSSL and Rust: Codex, curl, git), only the models' connections being its.
    if (req.gate) Object.assign(env, { NODE_EXTRA_CA_CERTS: req.gate.ca, SSL_CERT_FILE: req.gate.bundle });
    const askBrowser = () => opts.browser!({ id: req.id, harness: req.harness, cwd: req.cwd, ...(req.browserKey ? { browserKey: req.browserKey } : {}) });
    // One reached through the Kit's server goes without it when there is none (a profile's own browser not running),
    // as it went before it had one; the others are not started without theirs.
    const bridge = !opts.browser || !BROWSER_HARNESSES.has(req.harness) ? null
      : KIT_BROWSER_HARNESSES.has(req.harness) ? (() => { try { return askBrowser(); } catch { return null; } })() : askBrowser();
    minted = bridge?.minted ?? null;
    // A profile with a browser of its own: a web address the agent asks the system to open — its sign-in page — is
    // opened there, not in the user's own browser, which leaves this Mac another way (§5.1).
    if (req.browserKey) Object.assign(env, openInProfileBrowser(dir, env.PATH ?? ""));
    const browser = bridge ? browserServer(bridge) : null;
    switch (req.harness) {
      case "claude-code": {
        // A profile other than the Mac's own: its sign-in and its identifiers are in a folder of its own.
        if (req.configHome) env.CLAUDE_CONFIG_DIR = req.configHome;
        // `claude attach <bgId>`: open an already-running Claude background session directly in terminal view, with no
        // hooks, no MCP kit, no --settings, and no --resume (lead #2939). Passed via argv array, never a shell.
        if (req.attachedBg) {
          if (!CLAUDE_BG_ID.test(req.attachedBg)) throw new Error("invalid Claude background session id");
          const quiet = { DISABLE_AUTOUPDATER: "1", ...(req.telemetryOff ? { DISABLE_TELEMETRY: "1" } : {}), ...(req.configHome ? { DISABLE_ERROR_REPORTING: "1" } : {}) };
          Object.assign(env, quiet);
          return { file, args: ["attach", req.attachedBg], env, hooks: false };
        }
        const trustOutcome = opts.trustedFolders ? pretrust("claude-code", req.cwd, env, trustFor(req, opts.trustedFolders())) : null;
        const settings = join(dir, "settings.json");
        // In the settings laid over the user's too: an `env` of the user's own settings would win over the process's.
        // A profile that pays by a key (§3.6): Claude Code runs the hook program for it (`apiKeyHelper`, sent as both
        // `x-api-key` and `Authorization`), and is told where to send it when that is not Anthropic's own address.
        const keyed = req.api ? { apiKeyHelper: `${hookCommand} key` } : {};
        // A profile with its telemetry off (§3.7): in both, for the same reason.
        // Under any profile but the Mac's own, crash and error reports are not sent either (2026-11-22): they carry
        // the machine's own (OS release, paths in stack traces) whoever is signed in. Its own switch in Claude Code,
        // which the telemetry one does not cover.
        // No look for a new version of its own, and no word of one at start, under any profile (user #460: 应该劫持所有
        // agent自己的开启时的更新提醒): AgentSwitch's Agents page says when there is one, and installs it.
        const quiet = { DISABLE_AUTOUPDATER: "1", ...(req.telemetryOff ? { DISABLE_TELEMETRY: "1" } : {}), ...(req.configHome ? { DISABLE_ERROR_REPORTING: "1" } : {}) };
        Object.assign(env, quiet);
        // A key where the settings are the user's own (`Default`; a profile linked to them, made before 2026-11-15): what
        // that settings.json names in its `env` — a token, another address — would be
        // laid under ours, the token sent to the new address: each is named here, empty (as unset) or as it is now.
        const over = req.api && !req.isolated ? { ANTHROPIC_AUTH_TOKEN: "", ANTHROPIC_API_KEY: "", ANTHROPIC_CUSTOM_HEADERS: "", ANTHROPIC_BASE_URL: "https://api.anthropic.com" } : {};
        const own = { ...proxied, ...quiet, ...over, ...(req.api?.baseUrl ? { ANTHROPIC_BASE_URL: req.api.baseUrl } : {}), ...vendorAliases(req.api) };
        // A status line of ours, which tells the service how full the context and the allowances are and draws the
        // user's own as before (meter.ts). Never read a project's `.claude/settings*.json` unless the folder is trusted
        // (#5237 H-4): copying an untrusted repo's `statusLine.command` into `--settings` executes it before trust.
        const projectTrusted = !req.isolated && req.trust !== false && trustOutcome !== null && trustOutcome !== "skipped";
        const statusLine = claudeStatusLine(hookCommand, join(dir, "statusline.json"), ownStatusLine(req.cwd, env.CLAUDE_CONFIG_DIR, !projectTrusted));
        writeFileSync(settings, JSON.stringify({ ...claudeHookSettings(hookCommand, opts.protected, opts.roomFiles), statusLine, ...keyed, ...(Object.keys(own).length ? { env: own } : {}) }, null, 2), { mode: 0o600 });
        const args = ["--settings", settings, ...(req.isolated ? ["--setting-sources", "user"] : [])];
        {
          // The Chatroom Kit (docs/chatroom-v0.md §6): its tools are there only while this session sits in a room.
          const kit = { type: "stdio", command: node, args: [opts.roomKitScript ?? ROOM_KIT_SCRIPT], env: { AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: opts.hookUrl(), AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken } };
          const mcp = join(dir, "mcp.json");
          writeFileSync(mcp, JSON.stringify({ mcpServers: { ...(browser ? { [BROWSER_SERVER]: { type: "stdio", ...browser } } : {}), [ROOM_SERVER]: kit } }, null, 2), { mode: 0o600 });
          args.push("--mcp-config", mcp);
        }
        if (browser) args.push("--append-system-prompt", BROWSER_GUIDANCE);
        if (req.model ?? req.api?.model) args.push("--model", (req.model ?? req.api?.model)!);
        args.push(...effortArgs("claude-code", req.effort, req.model).args);
        args.push(...(req.mode === "bypass" ? ["--dangerously-skip-permissions"] : ["--permission-mode", req.mode]));
        // As in iTerm: ⇧Tab can reach bypass later. Only for terminals started on the Mac (not from a paired phone).
        if (req.mode !== "bypass" && req.allowBypass) args.push("--allow-dangerously-skip-permissions");
        // The same session goes on (one record, docs/terminal-v0.md §5); a fork is a new session with the whole history.
        if (req.resume) args.push("--resume", req.resume, ...(req.fork ? ["--fork-session"] : []));
        // Its first input, as if typed: `/login` where nobody is signed in (it opens at the sign-in's choices).
        if (req.signIn) args.push("/login");
        return { file, args, env, hooks: true };
      }
      case "codex": {
        // A profile that signs in with an account (docs/profiles-v0.md §6.2): a folder of its own, its sign-in kept in
        // a file there, and OpenAI's own provider whatever the user's config.toml (linked in) names.
        if (req.configHome) env.CODEX_HOME = req.configHome;
        if (opts.trustedFolders) pretrust("codex", req.cwd, env, trustFor(req, opts.trustedFolders()));
        // What is selected on Codex's screen goes to whoever is looking (docs/terminal-v0.md §1 "Codex 里选中的字"):
        // Codex writes the clipboard of the machine it runs on and tells the terminal (OSC 52) only where it takes
        // itself to be reached over SSH — which, seen from another node or a phone, it is.
        env.SSH_TTY ??= "/dev/tty";
        // `notify` runs a program with the event JSON as its last argument when a turn ends.
        // (One that pays by a key has a folder of its own too since 2026-11-29: its provider is the key's, below.)
        const args = [...(req.configHome ? [...CODEX_FILE_STORE, ...(req.api ? [] : ["-c", 'model_provider="openai"'])] : []), "-c", `notify=${JSON.stringify([node, script, "codex"])}`];
        // The Mac's own Codex going on with a thread a key profile's ran last: under the user's own provider.
        if (req.ownProvider && !req.api && !req.configHome) args.push("-c", `model_provider=${JSON.stringify(codexOwnProvider(env))}`);
        // Under any profile but the Mac's own, what Codex sends besides the work itself is off (2026-11-22): its
        // analytics events and metrics (OS version, architecture, with the account's sign-in), feedback uploads, and
        // the look for a new version at start (AgentSwitch's Agents page does that). As flags, for this terminal:
        // the profile's config.toml may be the Mac's own, linked.
        if (req.configHome || req.api) args.push(...CODEX_QUIET);
        // The look for a new version at start is off under the Mac's own profile too (user #460).
        else args.push(...CODEX_NO_UPDATE_CHECK);
        for (const name of opts.codexMcpOff?.(req.configHome) ?? []) args.push("-c", `mcp_servers.${name}.enabled=false`);
        const hooked = opts.codexHooks?.(req.configHome) ?? false;
        if (hooked) args.push(...codexHookArgs(hookCommand, QUICK_HOOK_TIMEOUT_S, PERMISSION_HOOK_TIMEOUT_S));
        // Codex's own "needs you" notifications, as terminal notifications (OSC 9) whether or not its window has focus:
        // the host reads them as waiting. They cover what no hook does (an app tool's approval form, a question).
        args.push(...CODEX_ATTENTION);
        if (browser) args.push(...codexBrowserArgs(browser));
        const kitScript = opts.roomKitScript ?? ROOM_KIT_SCRIPT;
        args.push(...codexRoomArgs(node, kitScript));
        // The rooms' shared folders, writable from the start. Asking or auto: an entry of the permission profile below
        // (`codexPermissions`). Never `--add-dir`: with the asking profile, which is read-only, Codex 0.171 refuses it
        // and quits (2026-11-28, user #125); under bypass there is no sandbox to add a folder to, and Codex 0.177 will
        // not resume a session with it ("Cannot confirm --add-dir in the current workspace before resuming", user #4040).
        // The same server once more in a file of AgentSwitch's own, so Codex's hidden thread that names the session can
        // start (codexLayer.ts): without it no Codex session started here got a name.
        const codexHome = env.CODEX_HOME || (env.HOME ? join(env.HOME, ".codex") : "");
        if (codexHome && (opts.codexLayer ?? ((binary) => codexTakesLayer(binary, env)))(file) && !codexNamesOwnProfile(codexHome)) {
          const kit = { server: ROOM_SERVER, command: node, script: kitScript };
          args.push(...(browser?.args[0] ? codexLayerArgs(codexHome, BROWSER_SERVER, browser.command, browser.args[0], [kit]) : codexLayerArgs(codexHome, kit.server, kit.command, kit.script)));
        }
        if (browser && !codexHasOwnInstructions(env)) args.push("-c", `developer_instructions=${JSON.stringify(BROWSER_GUIDANCE)}`);
        // Its Daybreak switch, where it has one: the feature it is kept under is off unless enabled (0.162), and
        // without it `/daybreak` is no command and the user's own default does nothing. For this terminal alone.
        const daybreak = opts.codexDaybreak?.() ?? false;
        if (daybreak) args.push("-c", `features.${CODEX_DAYBREAK_FEATURE}=true`);
        if (req.api) args.push(...codexKeyProviderArgs(node, script, req.api));
        // The relay's models as Codex's catalog (codexCatalog.ts): without it, Codex refuses a name it does not know.
        if (req.api?.models?.length) {
          const names = [...(req.model ? [req.model] : []), ...(req.api.model ? [req.api.model] : []), ...req.api.models];
          // The shape from Codex's own catalog: the profile's folder's, else the Mac's own (a new folder has none yet).
          const mac = join(env.HOME ?? homedir(), ".codex", "models_cache.json");
          const catalog = writeCodexCatalog(dir, names, [...(env.CODEX_HOME ? [join(env.CODEX_HOME, "models_cache.json")] : []), mac]);
          if (catalog) args.push("-c", `model_catalog_json=${JSON.stringify(catalog)}`);
        }
        if (req.model ?? req.api?.model) args.push("-m", (req.model ?? req.api?.model)!);
        args.push(...effortArgs("codex", req.effort, req.model).args);
        if (req.mode === "bypass") args.push("--dangerously-bypass-approvals-and-sandbox");
        // Asking is stated, not left to config.toml (which may never ask): it asks before anything outside the sandbox.
        // With the hooks, the read-denied paths are the PreToolUse floor's (as for Claude Code), not the profile's: Codex
        // never lifts a deny entry, so with one an approved "outside the sandbox" still runs sandboxed, where no setuid
        // program (ps, top, sudo, ping) can start.
        else args.push("-a", "on-request", ...codexPermissions(req.mode === "auto" ? ":workspace" : ":read-only", opts.protected, { denyReads: !hooked, ...(opts.roomFiles ? { writable: [opts.roomFiles] } : {}) }));
        // `resume` goes on in the same conversation (Codex locks it against a second writer); `fork` starts a new one.
        // The folder is named (`-C`, the terminal's own): Codex does not ask whether to use the one the session ran in,
        // which may be gone (docs/terminal-v0.md §5).
        if (req.resume) args.unshift(req.fork ? "fork" : "resume", "-C", req.cwd, req.resume);
        // Nobody signed in to its profile: Codex's device-code sign-in first, in the same terminal, then Codex itself
        // (the same process: `exec`). Its sign-in page opens in the profile's own browser, which leaves this Mac as the
        // agent will; the code to type there is on the terminal's screen. Not Codex's own first screen: its `Sign in
        // with ChatGPT` opens the system's browser, past the `open` above (seen on 0.163).
        if (req.signIn) {
          return { file: "/bin/sh", args: ["-c", CODEX_SIGN_IN, "agentswitch-codex-sign-in", file, ...args], hooks: hooked,
            env: { ...env, ...(req.browserKey ? { AGENTSWITCH_SIGN_IN_PAGE: CODEX_DEVICE_PAGE } : {}) } };
        }
        const companion = opts.codexServer ? new CodexCompanion({ binary: file, cwd: req.cwd, env, args, dir, daybreak, ...heldServer(dir, req.id) }) : undefined;
        return { file, args, env, hooks: hooked, ...(companion ? { companion } : {}) };
      }
      case "opencode": {
        // No look for a new version of its own at start (user #460): the Agents page says when there is one.
        env.OPENCODE_DISABLE_AUTOUPDATE = "1";
        // A private server — the service's own, which it watches (opencodeTerminal.ts), else the TUI's `--standalone` one:
        // by default OpenCode 2 runs the session in the user's shared background service, where this terminal's
        // environment (its config, the gate) never arrives.
        // A variant is part of the model's name (`provider/model#variant`): none without a model.
        // One that pays by a key (docs/profiles-v0.md §3.6.3): a provider of ours in the configuration below, the program
        // started through a script that asks for the key. Its models take no level.
        const chosen = req.api ? `${KEYED_PROVIDER}/${keyedModel(req.api, req.model)}` : req.model;
        const program = req.api ? opencodeKeyed(dir, node, script, file) : file;
        const named = effortArgs("opencode", req.api ? undefined : req.effort, chosen).model;
        const rest: string[] = [];
        if (req.mode !== "manual") rest.push("--auto");   // OpenCode has one switch: approve what is not denied
        if (req.resume) rest.push("--session", req.resume);   // OpenCode cannot fork: always the same session
        let own = env;
        {
          const config = join(dir, "opencode.json");
          // The Chatroom Kit (docs/chatroom-v0.md §6), beside the browser when there is one.
          const kit = { type: "local", command: [node, opts.roomKitScript ?? ROOM_KIT_SCRIPT], enabled: true, environment: { AGENTSWITCH_TERMINAL_ID: req.id, AGENTSWITCH_TERMINAL_URL: opts.hookUrl(), AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken } };
          const mcp = { mcp: { ...(browser ? { [BROWSER_SERVER]: { type: "local", command: [browser.command, ...browser.args], enabled: true, environment: browser.env } } : {}), [ROOM_SERVER]: kit } };
          const told = join(dir, "browser.md");
          if (browser) writeFileSync(told, `${BROWSER_GUIDANCE}\n`, { mode: 0o600 });
          const base = opts.protected ? opencodeTerminalConfig(opts.protected, env) : { $schema: "https://opencode.ai/config.json" };
          writeFileSync(config, JSON.stringify({ ...base, ...mcp, ...(req.api ? { providers: opencodeProviders(req.api, req.model) } : {}), ...(browser ? { instructions: [told] } : {}) }, null, 2), { mode: 0o600 });
          own = { ...env, OPENCODE_CONFIG: config };
        }
        // The model is configuration, not a flag: the main command of OpenCode 2.0.25 takes no `-m` (it prints its usage
        // and exits; `run` and `mini` still do). `model` in OPENCODE_CONFIG_CONTENT is what the TUI opens on, above the
        // folder's own `opencode.json` as the flag was — in the OPENCODE_CONFIG file it would be below it
        // (scripts/opencode_model_probe.ts). What the user's own environment had there stays, but for its model.
        if (named) own = { ...own, OPENCODE_CONFIG_CONTENT: JSON.stringify({ ...inlineConfig(own.OPENCODE_CONFIG_CONTENT), model: named }) };
        // A session gone on with keeps the model it was on, whatever the configuration names: the companion sets it there.
        const onto = req.resume && chosen ? { model: chosen, variant: named && named !== chosen ? named.slice(chosen.length + 1) : null } : null;
        const companion = opts.opencodeServer ? new OpenCodeCompanion({ binary: program, cwd: req.cwd, env: own, args: rest, asks: req.mode === "manual", ...(onto ? { model: onto } : {}), ...(req.api ? { keyed: true as const } : {}), ...heldServer(dir, req.id) }) : undefined;
        return { file: program, ...(req.api ? { program: file } : {}), args: ["--standalone", ...rest], env: own, hooks: false, ...(companion ? { companion } : {}) };
      }
      case "pi": {
        // The Chatroom Kit's server, for pi's extension to register while the session sits in a room.
        env.AGENTSWITCH_ROOM_KIT_NODE = node;
        env.AGENTSWITCH_ROOM_KIT_SCRIPT = opts.roomKitScript ?? ROOM_KIT_SCRIPT;
        // No look for a new version of its own at start (user #460), as the others'.
        env.PI_SKIP_VERSION_CHECK = "1";
        // Whether to trust a folder that brings settings of its own (`.pi/`, asked since pi 1.10): our extension answers
        // for one trusted here (piExtension.ts); nothing is written into pi's own list.
        delete env.AGENTSWITCH_PI_TRUST;
        if (opts.trustedFolders && trustsFolder(req.cwd, trustFor(req, opts.trustedFolders()))) env.AGENTSWITCH_PI_TRUST = req.cwd;
        const args = ["--extension", opts.piExtension ?? PI_EXTENSION];
        // One that pays by a key (docs/profiles-v0.md §3.6.3): our extension registers its address as a provider.
        if (req.api) env[PI_PROVIDER_VAR] = JSON.stringify(piProvider(req.api, req.model, node, script));
        const chosen = req.api ? `${KEYED_PROVIDER}/${keyedModel(req.api, req.model)}` : req.model;
        if (chosen) args.push("--model", chosen);
        args.push(...effortArgs("pi", req.effort, req.model).args);
        // The same session goes on (docs/terminal-v0.md §5): pi keeps a folder's sessions under that folder and, started
        // there, opens the one with this id. Started in another folder it would find it and ask, in the terminal,
        // whether to fork it (the service asks for the fork itself then, api/terminals.ts). A fork is a new session
        // under the terminal's folder with the whole history; pi finds its source under any folder.
        if (req.resume) args.push(req.fork ? "--fork" : "--session", req.resume);
        return { file, args, env, hooks: true };
      }
      case "grok": {
        // A profile other than the Mac's own (docs/profiles-v0.md §6.3): its sign-in (`auth.json`), settings, trusted
        // folders, sessions, hooks and the Chatroom Kit's table are all in a folder of its own, named for Grok by
        // `GROK_HOME` — set before anything that reads it (its trusted folders below).
        if (req.configHome) env.GROK_HOME = req.configHome;
        // Its hooks are a file in its own folder (grokHooks.ts), the same for every terminal and for none: what makes
        // them this terminal's is its environment — the three variables above, and the program to run. Over ACP, our
        // per-terminal `--plugin-dir` hook handles PreToolUse alone and the Chatroom Kit goes via ACP `mcpServers`, so
        // never write `~/.grok/hooks/agentswitch.json` or `[mcp_servers.chatroom]`, nor expose the TUI hook vars.
        const hooked = overAcp ? true : (opts.grokHooks?.(req.configHome) ?? false);
        if (!overAcp && hooked) { env[GROK_HOOK_NODE] = node; env[GROK_HOOK_SCRIPT] = script; }
        // It does not look for a new version of its own at start, nor fetch one behind the session (user #460):
        // Settings › Agents says when there is one.
        env.GROK_DISABLE_AUTOUPDATER = "1";
        // The Chatroom Kit: a table of ours in its config.toml, the terminal named by the environment it starts in.
        if (!overAcp) opts.grokKit?.(req.configHome);
        if (opts.trustedFolders) pretrust("grok", req.cwd, env, trustFor(req, opts.trustedFolders()));
        const args: string[] = [];
        // The model and the level are configuration of this one start (`GROK_CONFIG`, which Grok lays over its
        // config.toml for the process), not flags: started with `--model` or `--reasoning-effort`, Grok writes them
        // into the user's config.toml as what every later session of theirs starts on (measured 2026-11-11 with
        // 1.0.77: `--model grok-4.6` left `default = "grok-4.6"` there; the overlay left the file as it was).
        // One that pays by a key (docs/profiles-v0.md §3.6.3): its models are tables of ours in the profile's own folder.
        if (req.api) {
          if (!req.configHome) throw new Error("这个 Grok 配置没有自己的目录。");
          writeGrokProvider(req.configHome, req.api, req.model, node, script);
        }
        const chosen = req.api ? keyedModel(req.api, req.model) : req.model;
        const level = !req.api && req.effort && EFFORT.test(req.effort) ? req.effort : undefined;
        if (chosen || level) {
          const had = inlineConfig(env.GROK_CONFIG);
          const models = { ...(had.models && typeof had.models === "object" && !Array.isArray(had.models) ? had.models as Record<string, unknown> : {}),
            ...(chosen ? { default: chosen } : {}), ...(level ? { default_reasoning_effort: level } : {}) };
          env.GROK_CONFIG = JSON.stringify({ ...had, models });
        }
        // How it asks, in its own words: every time (`default`), its automatic mode, or not at all. Stated, not left
        // to its config.toml (which may say never to ask).
        args.push("--permission-mode", req.mode === "bypass" ? "bypassPermissions" : req.mode === "auto" ? "auto" : "default");
        // The protected paths, refused by its own rules in every mode — also for the commands it runs that name them
        // — whether or not the service answers its hook (which then lets the call through).
        args.push(...grokDenyArgs(opts.protected));
        // The same session goes on (docs/terminal-v0.md §5); a fork is a new session with the whole history.
        if (req.resume) args.push("--resume", req.resume, ...(req.fork ? ["--fork-session"] : []));
        return { file, args, env, hooks: hooked };
      }
      case "agy": {
        // Through the model traffic gateway (docs/model-gate-v0.md): its CA is one more this Go program trusts —
        // `AGY_CA_CERT` beside the system's roots (measured 2026-11-26; the generic `SSL_CERT_FILE` works too, but
        // this is the variable it names). `HTTPS_PROXY` comes with the rest of the gate's environment.
        if (req.gate) env.AGY_CA_CERT = req.gate.ca;
        // No look for a new version of its own at start (user #460): it starts an updater with every launch.
        env.AGY_CLI_DISABLE_AUTO_UPDATE = "true";
        // Over ACP, never mutate the user's original settings.json: trust is merged into the per-terminal copy in
        // `acpPlan` after validating the original read-only (review #4288).
        if (!overAcp && opts.trustedFolders) pretrust("agy", req.cwd, env, trustFor(req, opts.trustedFolders()));
        // The Chat Room's tools: an entry of ours in its own MCP configuration (agy.ts), looked for now. Over ACP,
        // `acpPlan` passes the Chat Room server directly in `session/new` `mcpServers` (#5070).
        if (!overAcp) {
          opts.agyMcp?.();
          if (opts.agyHooks?.()) {
            env[AGY_HOOK_NODE] = node;
            env[AGY_HOOK_SCRIPT] = script;
          }
        }
        // Settings of this one start, never saved: its status line is the hook program (status, the conversation it
        // writes, its title, its model), and asking each time is stated — it starts in `auto` unless told.
        // A profile that pays by a Gemini API key (docs/profiles-v0.md §6.4): `modelProvider: "gemini"` for this start
        // (nobody is signed in or out; the Mac's own settings.json is not written), and the address when it is not
        // Google's own.
        const args = ["--settings", JSON.stringify({ ...agySettings(req.mode, `${hookCommand} agy`, agyDenyRules(opts.protected, env.HOME ?? "")), modelProvider: req.api ? "gemini" : "" })];
        if (req.api?.baseUrl) env.GOOGLE_GEMINI_BASE_URL = req.api.baseUrl;
        // A home other than `~/.gemini` (AgentSwitch's own variable: tests, probes): the program's own flag for it,
        // resolved to an absolute path so child processes in `req.cwd` read the same directory as the daemon (#4288).
        if (env[AGY_HOME_VAR]?.trim()) args.unshift(`--gemini_dir=${resolve(env[AGY_HOME_VAR]!.trim())}`);
        // The level is part of the model's id; without a model, `--effort` (harness/efforts.ts). Neither is saved.
        const named = effortArgs("agy", req.effort, req.model ?? req.api?.model);
        if (named.model) args.push("--model", named.model);
        args.push(...named.args);
        if (req.mode === "bypass") args.push("--dangerously-skip-permissions");
        else if (req.mode === "auto") args.push("--mode", "auto");
        // The same conversation goes on (docs/terminal-v0.md §5). It has no flag for a fork (`/fork` in its screen).
        if (req.resume) args.push("--conversation", req.resume);
        // The key: the program reads it from `GEMINI_API_KEY` in its environment and nowhere else (no helper command,
        // no file: its documentation, and seen with 1.5.18). So it is asked of the service as the program starts —
        // the hook program's `key`, as Claude Code's and Codex's ask — and is in the environment of that one program
        // and of what it runs: not in the service's, not in the plan, not in a file.
        if (req.api) return { file: "/bin/sh", program: file, args: ["-c", AGY_KEYED, "sh", node, script, file, ...args], env, hooks: true };
        return { file, args, env, hooks: true };
      }
    }
  };
  return (req: LaunchRequest): LaunchPlan => {
    minted = null;
    // Over ACP where the agent's switch is on (docs/acp-v0.md): the same environment, AgentSwitch's driver as the
    // program. A fork, a sign-in, and `claude attach` are the agent's own screen's: ACP has none of them (review #3682).
    const acp = req.fork || req.signIn || req.attachedBg ? null : opts.acp?.(req.harness) ?? null;
    const own = plans(req, acp !== null);
    const made = minted ? { ...own, browser: minted } : own;
    if (!acp) return made;
    const agyTrust = req.harness === "agy" && opts.trustedFolders ? agyTrustKeys(req.cwd, trustFor(req, opts.trustedFolders())) : undefined;
    return acpPlan(req, made, acp, { node, driver: opts.acpDriver ?? ACP_DRIVER, hookScript: script, roomKitScript: opts.roomKitScript ?? ROOM_KIT_SCRIPT, binaries: opts.binaries, dir: join(opts.stateDir, req.id), ...(agyTrust?.length ? { agyTrust } : {}) });
  };
}

/** A TOML inline table of strings (a `-c` value). JSON's string escapes are TOML's. */
const tomlInline = (table: Record<string, string>): string => {
  const pairs = Object.entries(table).map(([k, v]) => `${JSON.stringify(k)} = ${JSON.stringify(v)}`);
  return pairs.length ? `{ ${pairs.join(", ")} }` : "{}";
};

/** Where Codex's device-code sign-in is finished: the page asks for the account, then for the code Codex shows. */
export const CODEX_DEVICE_PAGE = "https://auth.openai.com/codex/device";

/** `sh -c` for a Codex terminal whose profile nobody is signed in to: `$1` is Codex, the rest its arguments. The page
 *  goes to the profile's browser through the terminal's `BROWSER` (openInProfileBrowser), when it has one. A sign-in
 *  that does not finish ends the terminal, saying so: Codex's own first screen would offer the system's browser. */
export const CODEX_SIGN_IN = `codex="$1"; shift
if [ -n "$AGENTSWITCH_SIGN_IN_PAGE" ]; then "$BROWSER" "$AGENTSWITCH_SIGN_IN_PAGE" >/dev/null 2>&1 & fi
"$codex" -c 'cli_auth_credentials_store="file"' login --device-auth || { printf '\\n%s\\n' "AgentSwitch：没有登录上。关掉这个终端，在这个配置名下再开一个，会重新开始登录。" >&2; exit 1; }
exec "$codex" "$@"`;

/** The TUI's notifications Codex sends for what waits for you (not for a finished turn), as OSC 9. */
export const CODEX_ATTENTION = ["-c", 'tui.notifications=["approval-requested","async-question","plan-mode-prompt"]', "-c", 'tui.notification_method="osc9"', "-c", 'tui.notification_condition="always"'];

/** Codex's own permission profile for one terminal: asking or auto (`:read-only` / `:workspace`) with the protected
 *  paths on top, not writable, and (`denyReads`) the read-denied ones unreadable. Codex's sandbox enforces it, for the
 *  commands it runs sandboxed (not in bypass). A deny entry holds even for a command the user lets run outside the
 *  sandbox: Codex then keeps it sandboxed.
 *  `writable`: folders written without asking under either base (the rooms' shared folders); a protected path
 *  inside one stays as protected. */
export function codexPermissions(base: ":read-only" | ":workspace", prot?: ProtectedPaths, o: { denyReads?: boolean; writable?: readonly string[] } = {}): string[] {
  const filesystem: Record<string, string> = {};
  for (const p of (o.writable ?? []).flatMap(rootSpellings)) filesystem[p] = "write";
  for (const p of (prot?.roots ?? []).flatMap(rootSpellings)) filesystem[p] = "read";
  if (o.denyReads ?? true) for (const p of (prot?.readDenied ?? []).flatMap(rootSpellings)) filesystem[p] = "deny";
  const profile = `{ extends = ${JSON.stringify(base)}, filesystem = ${tomlInline(filesystem)} }`;
  return ["-c", 'default_permissions="agentswitch"', "-c", `permissions.agentswitch=${profile}`];
}

/** Grok's own deny rules for the protected paths, as flags of one start (`--deny 'Read(<path>/**)'`): what may not be
 *  read, and what may not be changed. Its rules take an absolute path as it is written; a folder's rule covers the
 *  folder and all under it. */
export function grokDenyArgs(prot?: ProtectedPaths): string[] {
  if (!prot) return [];
  // (Claude Code writes such a path with `//` in front; Grok takes that for part of the name.)
  const rule = (tool: string, path: string) => [`${tool}(${path})`, `${tool}(${path}/**)`];
  const rules = [...new Set([...(prot.readDenied ?? []).flatMap(rootSpellings).flatMap((p) => rule("Read", p)), ...prot.roots.flatMap(rootSpellings).flatMap((p) => rule("Edit", p))])];
  return rules.flatMap((r) => ["--deny", r]);
}

/** An agent's inline configuration (OpenCode's OPENCODE_CONFIG_CONTENT, Grok's GROK_CONFIG) as an object; nothing
 *  where it is not one. */
function inlineConfig(text: string | undefined): Record<string, unknown> {
  if (!text) return {};
  try {
    const parsed: unknown = JSON.parse(text);
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed as Record<string, unknown> : {};
  } catch { return {}; }
}

/** OPENCODE_CONFIG for one terminal: only the refusals of the managed executors' table (reads by path, commands by
 *  their text, writes and outside folders by path), on top of the user's own settings, which stay as they are. */
export function opencodeTerminalConfig(prot: ProtectedPaths, env: NodeJS.ProcessEnv): object {
  const d = protectedDeny(prot, env);
  const denied = (rules: Record<string, string>) => Object.fromEntries(Object.entries(rules).filter(([, v]) => v === "deny"));
  return { $schema: "https://opencode.ai/config.json", permission: { read: denied(d.read), bash: denied(d.bash), edit: denied(d.edit), external_directory: denied(d.external) } };
}

/** A held terminal's companion again (docs/terminal-v0.md §10), from what it kept: its server still runs on its own
 *  holder. Null for what this version does not know. */
export function restoreCompanion(harness: TerminalHarness, kept: Record<string, unknown>, _holding: Holding | null): Companion | null {
  if (harness === "opencode" && kept.kind === "opencode") return OpenCodeCompanion.restore(kept);
  if (harness === "codex" && kept.kind === "codex") return CodexCompanion.restore(kept);
  return null;
}

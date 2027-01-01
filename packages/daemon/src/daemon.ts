/** Composition root: config → terminals, rooms, browser, profiles, vault, API. `serve()` listens on 127.0.0.1 and, with
 *  AGENTSWITCH_REMOTE=1, on the remote HTTPS port for paired phones (app-v0 §2). */

import { terminalBrowserTabs } from "./api/browser.js";
import { endRooms, sweepIdleWorkers } from "./rooms/lifetime.js";
import type { ApiDeps } from "./api/shared.js";
import { cloneRoot, CloneSweeper } from "./core/chromeClones.js";
import { serve as listen, type ServerType } from "@hono/node-server";
import { Hono } from "hono";
import { existsSync, mkdirSync, realpathSync, writeFileSync } from "node:fs";
import type { AddressInfo } from "node:net";
import { homedir, tmpdir } from "node:os";
import { dirname, isAbsolute, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createApp } from "./api/app.js";
import { DEFAULT_PROFILE, PROFILE_AGENTS, ProfileStore } from "./profiles/store.js";
import { Addons, codexMcpOff } from "./profiles/addons.js";
import { ProfileHealthChecks } from "./profiles/health.js";
import { subscriptionHealth } from "./profileHealthProviders.js";
import { SessionKeys } from "./browser/sessionKey.js";
import { ApiKeys } from "./profiles/apiKeys.js";
import { proxyPlace } from "./browser/identity.js";
import { ClashIntegration } from "./clash/integration.js";
import { ClashSources } from "./clash/sources.js";
import { ClashStore } from "./clash/store.js";
import { filesRoot, RoomStore } from "./rooms/store.js";
import { RoomDelivery } from "./rooms/delivery.js";
import { closeSeat, RoomKit } from "./rooms/kit.js";
import type { SeatLookup } from "./rooms/state.js";
import { runningOf, seatLive, sessionOf as seatSessionOf, trustYes, wasOf as seatWasOf } from "./api/rooms.js";
import { recordSiblings, SeatRewind } from "./api/roomRewind.js";
import { follow } from "./rooms/follow.js";
import { RoomPolicy } from "./rooms/policy.js";
import { RoomSettings } from "./rooms/settings.js";
import { roomOrg, type Ask } from "./api/roomOrg.js";
import { DispatchDesk } from "./api/dispatchDesk.js";

/** How often what has not arrived in the rooms is looked at again. */
const ROOM_LOOK_MS = 2000;
const ROOM_ENDS_MS = 15_000;
import { SessionTitles } from "./sessions/titles.js";
import { ShownFoldersStore } from "./sessions/shownFolders.js";
import { defaultCwdRules } from "./api/cwdPolicy.js";
import { guardLocal } from "./api/localGuard.js";
import { ensureLocalToken, LocalAuth } from "./api/localAuth.js";
import { canonical, decideTool } from "./core/toolGuard.js";
import { defaultGate, gateBin } from "./core/gateBin.js";
import { defaultProtected, terminalProtected } from "./core/protected.js";
import { sweepDir } from "./files/artifacts.js";
import { resolveCommand } from "./util/which.js";
import { ARTIFACT_TTL_MS, UPLOAD_TTL_MS } from "./files/names.js";
import { Uploads } from "./files/uploads.js";
import { loadTargets, type Targets } from "./models/targets.js";
import { mountRemoteAdmin } from "./remote/admin.js";
import { mountNodes } from "./api/nodes.js";
import { NodeBook, NODES_DIR } from "./nodes/book.js";
import { Dialer } from "./nodes/dial.js";
import { tailnetPaths } from "./remote/tailscale.js";
import { Nodes } from "./nodes/nodes.js";
import { loadMesh, scopeOf, setScope } from "./nodes/settings.js";
import { FileAudit, viewerFor, type FileAccess } from "./api/browse.js";
import { DEFAULT_SCOPE, readable } from "./files/browse.js";
import { markRemote, type RemoteCaller } from "./core/caller.js";
import { dialerTransport, FederationHost, FederationPeer, TerminalDeliveryArbiter } from "./rooms/federation.js";
import { Thumbnails } from "./files/thumbnails.js";
import { vergeDir } from "./clash/verge.js";
import { createRemoteApp } from "./remote/app.js";
import { DEFAULT_REMOTE_PORT, discoverAddresses, macName, remoteRuntime, type RemoteRuntime } from "./remote/runtime.js";
import { DEFAULT_PHONE_PORT, listenPhone, PHONE_PATH, type PhoneListener } from "./clash/phoneListener.js";
import type { PhoneReach } from "./clash/integration.js";
import { forgetClaudeLogin } from "./profiles/claudeLogin.js";
import { isAllowedSource } from "./remote/address.js";
import { authenticate } from "./remote/devices.js";
import { listenRemote, type RemoteListener } from "./remote/server.js";
import { mergeLogged } from "./models/discovery.js";
import { CodexHookTrust, codexHookArgs } from "./terminals/codexHooks.js";
import { prepareCodexChatGPTHandoff } from "./terminals/codexHandoff.js";
import { ensureGrokHooks, ensureGrokKit, grokHome } from "./terminals/grokHooks.js";
import { AGY_HOME_VAR, agyGeminiDir, agyHome, ensureAgyHooks, ensureAgyMcp } from "./terminals/agy.js";
import { agyErrors } from "./sessions/agy.js";
import { forkAgySession } from "./sessions/agyFork.js";
import { revertAgySession } from "./terminals/agyRevert.js";
import { listAgyKeyModels } from "./models/agyModels.js";
import { ModelOffers } from "./models/modelOffers.js";
import { readOpenCodeVariants } from "./models/opencodeVariants.js";
import { backfillLegacyDeviceRoles, DeviceStore } from "./remote/deviceStore.js";
import { PushTargets } from "./push/targets.js";
import { PushSettings } from "./push/settings.js";
import { Pusher } from "./push/pusher.js";
import { liveSnapshot } from "./api/live.js";
import { DatabaseSync } from "node:sqlite";
import { loadWorkdir } from "./files/workdir.js";
import { defaultSessionSources, SessionMonitor, type SessionSources } from "./sessions/monitor.js";
import type { SessionHarness } from "./sessions/types.js";
import { KeptPictures } from "./sessions/pictures.js";
import { openCodeDeleter, type OpenCodeDelete } from "./sessions/opencode.js";
import { TerminalAudit } from "./terminals/audit.js";
import { allowInBypass, TerminalSettings } from "./terminals/bypassAsk.js";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { CLAUDE_BG_ID, TerminalHost, type KeptTerminal, type Launcher, type TerminalHarness } from "./terminals/host.js";
import { AcpAgents } from "./terminals/acp.js";
import { ACP_DRIVER, agentLauncher, EDGE_CLI_SCRIPT, hookCommandOf, HOOK_SCRIPT, PERMISSION_HOOK_TIMEOUT_S, QUICK_HOOK_TIMEOUT_S, restoreCompanion, ROOM_KIT_SCRIPT } from "./terminals/launch.js";
import { loadTrustList, sharedTrust } from "./terminals/trustedFolders.js";
import { holding } from "./terminals/held.js";
import { elsewhereCheck, type ElsewhereCheck } from "./terminals/elsewhere.js";
import { DEFAULT_STYLE } from "./terminals/style.js";
import { endLeftHeld, TERMINAL_HARNESSES } from "./terminals/host.js";
import { Leftovers } from "./terminals/leftovers.js";
import { forgetTerminalFiles, heldTerminal, AttachmentClaims, sweepAttachments, sweepTerminalFiles } from "./terminals/stateFiles.js";
import { BRIDGE_SCRIPT, bridgeCommand, terminalOwner, type AgentEngine } from "./browser/agents.js";
import type { BrowserDriver } from "./browser/driver.js";
import { gateFill } from "./browser/fill.js";
import { fileKey, vaultKey } from "./vault/key.js";
import { openValue, sealValue, vaultOpener, type Opener } from "./vault/seal.js";
import { moveSealed } from "./sealedMove.js";
import { RedactionStore, saltKey } from "./vault/words.js";
import { PasswordTools } from "./vault/passwordTools.js";
import { ModelGate } from "./vault/modelGate.js";
import { PasswordBook } from "./vault/passwords.js";
import { EdgeEngine } from "./edge/jobs.js";
import { pcPlatform } from "./edge/pcProvider.js";
import { EdgeTools } from "./edge/tools.js";
import { DEFAULT_LOCAL_HANDSHAKE_TIMEOUT_MS, EdgeTunnelManager, type EdgeTunnelManagerDeps, type TunnelBootClock } from "./edge/tunnels.js";
import {
  defaultDeviceInfoForPlatform,
  defaultDeviceInfoForRawMobilePlatform,
  normalizeMobilePlatform,
  type EdgeSessionClient,
  type ProviderPlatform,
} from "./edge/types.js";
import { exitLookup } from "./browser/exit.js";
import { ExitPool } from "./browser/exits.js";
import { claudeSignedIn, codexSignedIn } from "./terminals/signIn.js";
import { ProfileBrowsers } from "./browser/fleet.js";
import { exitKey, profileBrowserSpec, profileOfKey } from "./api/profiles.js";
import { DEFAULT_DIRECT } from "./util/directRules.js";
import type { BrowserHost } from "./browser/host.js";
import { removeOwnBrowserFiles, sharedBrowser, sweepOwnBrowserFiles } from "./browser/setup.js";
import { newEngineKit } from "./browser/engine/setup.js";
import { stdioServePorts } from "./harness/opencodeStdio.js";

export const VERSION = "1.8.10";
export const DEFAULT_PORT = 4711;
/** How often Clash Integration looks whether its subscription is due to be fetched again. */
/** This Mac's addresses are looked up again this often for the phones' Clash address (§12). */
const PHONE_ADDRESSES_MS = 60_000;
const CLASH_TICK_MS = 60_000;
/** How often the Codex records are looked at for the picture files they name when no screen reads the list (a pasted
 *  picture's file lasts about three days), and how soon after the service starts (docs/simple-view-v0.md §4). */
const PICTURES_EVERY_MS = 30 * 60_000;
const PICTURES_FIRST_MS = 20_000;
const HERE = fileURLToPath(new URL(".", import.meta.url));
const MAX_PORT = 65_535;

export type DaemonConfig = {
  readonly home: string;                 // ~/.agentswitch
  readonly targetsPath: string;
  readonly port: number;
  /** The user's `opencode` (OPENCODE_BIN), for OpenCode terminals and what its models offer. */
  readonly opencodeBinary: string;
  /** app-v0 §2: HTTPS for paired phones on all interfaces (AGENTSWITCH_REMOTE=1, AGENTSWITCH_REMOTE_PORT, default 4713;
   *  AGENTSWITCH_REMOTE_NAME overrides the Mac name in the pairing payload). Absent = off. */
  readonly remote?: { readonly port: number; readonly name?: string };
  /** docs/clash-v0.md §12: the port phones' Clash and Stash take the subscription on, plain HTTP on all interfaces
   *  (AGENTSWITCH_CLASH_PHONE_PORT, default 4714, with AGENTSWITCH_REMOTE on; 0 or `off`: none). Absent = off. */
  readonly clashPhonePort?: number;
  /** The AgentSwitch.app this daemon runs from (AGENTSWITCH_APP_BUNDLE, set by the Mac app): staged updates sit next to it. */
  readonly appBundle?: string;
  /** The old Dispatch's tasks worked in dated subfolders of the user's default work folder (docs/control-v0.md §2;
   *  `workdir.json`, default ~/AgentSwitch): the sessions they left there stay off the list of sessions. On unless
   *  AGENTSWITCH_TASK_FOLDERS=0; tests build configs without it. */
  readonly taskFolders?: boolean;
  /** A deleted Claude profile's sign-in, and Default's when its identity is reset, is taken out of the keychain
   *  (profiles/claudeLogin.ts). On when the configuration is read from the environment; tests build configs without
   *  it and never reach this Mac's keychain. */
  readonly forgetLogins?: boolean;
  /** Watch the Mac's own Claude Code / Codex / OpenCode sessions (docs/control-v0.md §3). On unless
   *  AGENTSWITCH_SESSIONS=0; tests build configs without it. */
  readonly watchSessions?: boolean;
  /** AgentSwitch's own terminals (docs/terminal-v0.md). On unless AGENTSWITCH_TERMINALS=0; tests build configs without
   *  it. */
  readonly terminals?: boolean;
  /** Ask this machine's agents what they offer, for the terminals' model menus (models/modelOffers.ts): it starts the
   *  user's own Claude Code, Codex and OpenCode. On with the terminals unless AGENTSWITCH_EXECUTORS=echo — what the Mac
   *  app's throw-away services and a node's `"executors": "echo"` say, from when the same word also chose the old
   *  Dispatch's executors; tests build configs without it. */
  readonly modelOffers?: boolean;
  /** The shared browser (docs/browser-v0.md): one Chrome the daemon holds, for the screens and later the agents. On
   *  unless AGENTSWITCH_BROWSER_HOST=0; tests build configs without it. */
  readonly browserHost?: boolean;
  /** Camoufox with windows of its own (docs/browser-v0.md §7.2); off: headless. */
  readonly browserWindow?: boolean;
  /** Terminals outlive the service on holders of their own (docs/terminal-v0.md §10). */
  readonly holdTerminals?: boolean;
  /** What a terminal leaves running after it ended is ended after a grace (docs/terminal-v0.md §11); on unless
   *  AGENTSWITCH_LEFTOVERS=0. Tests build with it off: a sweep reads the machine's process table. */
  readonly leftovers?: boolean;
};

/** AGENTSWITCH_CLASH_PHONE_PORT as a TCP port; unset or empty → the default; 0, `off` or not a port → none. */
function clashPhonePort(raw: string | undefined): number {
  if (raw === undefined || !raw.trim()) return DEFAULT_PHONE_PORT;
  const n = Number(raw);
  return Number.isInteger(n) && n > 0 && n <= MAX_PORT ? n : 0;
}

/** AGENTSWITCH_REMOTE_PORT as a TCP port (0 = any free one); unset, empty or not a port → the default. */
export function remotePort(value: string | undefined): number {
  const n = value?.trim() ? Number(value) : NaN;
  return Number.isInteger(n) && n >= 0 && n <= MAX_PORT ? n : DEFAULT_REMOTE_PORT;
}

/** A held terminal's output its holder keeps for the next daemon: as much as a terminal's buffer (terminal-v0 §2). */
const TERMINAL_RING_BYTES = 2 * 1024 * 1024;

/** A path in this runtime spelled through its `current` link (`AGENTSWITCH_RUNTIME_LINK`, the Linux node's keeper sets
 *  it), so that a command written into a terminal's settings still works after an update removes this runtime. */
function stable(path: string, link: string | undefined = process.env.AGENTSWITCH_RUNTIME_LINK): string {
  if (!link) return path;
  try {
    const root = realpathSync(link);
    return path.startsWith(`${root}/`) ? join(link, path.slice(root.length + 1)) : path;
  } catch { return path; }
}

export function defaultConfig(env: NodeJS.ProcessEnv = process.env): DaemonConfig {
  const home = env.AGENTSWITCH_HOME ?? join(env.HOME ?? ".", ".agentswitch");
  return {
    home,
    targetsPath: env.AGENTSWITCH_TARGETS ?? resolve(HERE, "..", "config", "targets.yaml"),
    port: Number(env.AGENTSWITCH_PORT ?? DEFAULT_PORT),
    opencodeBinary: env.OPENCODE_BIN ?? join(env.HOME ?? "", ".opencode", "bin", "opencode"),
    ...(env.AGENTSWITCH_REMOTE === "1" || env.AGENTSWITCH_REMOTE === "true"
      ? { remote: { port: remotePort(env.AGENTSWITCH_REMOTE_PORT), ...(env.AGENTSWITCH_REMOTE_NAME?.trim() ? { name: env.AGENTSWITCH_REMOTE_NAME.trim() } : {}) } }
      : {}),
    ...((env.AGENTSWITCH_REMOTE === "1" || env.AGENTSWITCH_REMOTE === "true") && clashPhonePort(env.AGENTSWITCH_CLASH_PHONE_PORT) ? { clashPhonePort: clashPhonePort(env.AGENTSWITCH_CLASH_PHONE_PORT) } : {}),
    ...(env.AGENTSWITCH_APP_BUNDLE?.trim() ? { appBundle: env.AGENTSWITCH_APP_BUNDLE.trim() } : {}),
    taskFolders: env.AGENTSWITCH_TASK_FOLDERS !== "0",
    // Never under a test runner, whatever a test builds its configuration from.
    forgetLogins: !env.VITEST && env.NODE_ENV !== "test",
    watchSessions: env.AGENTSWITCH_SESSIONS !== "0",
    terminals: env.AGENTSWITCH_TERMINALS !== "0",
    modelOffers: env.AGENTSWITCH_TERMINALS !== "0" && env.AGENTSWITCH_EXECUTORS !== "echo",
    // docs/terminal-v0.md §10: each terminal's program on a pty its own holder holds, so that it outlives the service
    // (the Linux node's keeper turns it on; node.json `"holdTerminals": false` turns it off).
    holdTerminals: env.AGENTSWITCH_HOLD_TERMINALS === "1",
    leftovers: env.AGENTSWITCH_LEFTOVERS !== "0",
    browserHost: env.AGENTSWITCH_BROWSER_HOST !== "0",
    // docs/browser-v0.md §7.2: Camoufox's tabs have windows of their own on a Mac; `AGENTSWITCH_BROWSER_WINDOW=0`
    // (throw-away services, a Mac nobody sits at) and every other system keep it without one.
    browserWindow: process.platform === "darwin" && env.AGENTSWITCH_BROWSER_WINDOW !== "0",
  };
}

export type Daemon = {
  /** What the 127.0.0.1 listener serves: the API plus the local-only remote management routes. */
  readonly app: ReturnType<typeof createApp>;
  /** The API alone; the remote listener forwards its allowlisted routes here. */
  readonly api: ReturnType<typeof createApp>;
  /** Remote access state when AGENTSWITCH_REMOTE is on (certificate generated on first build), else null. */
  readonly remote: RemoteRuntime | null;
  /** The other nodes this one uses, and what it says of itself to them (docs/mesh-v0.md). */
  readonly nodes: Nodes;
  /** The devices paired with this node (remote/deviceStore.ts). */
  readonly devices: DeviceStore;
  readonly targets: Targets;
  /** AgentSwitch's own terminals (docs/terminal-v0.md), or null when off. */
  readonly terminals: TerminalHost | null;
  /** Set once the terminals the last daemon left are taken up again or ended (`serve`). */
  readonly terminalsTaken: { done: boolean };
  /** The model traffic gateway (vault/modelGate.ts), or null with no real terminals. */
  readonly modelGate: ModelGate | null;
  /** Edge Capability Layer engine (docs/edge-tools-v0.md). */
  readonly edge: EdgeEngine;
  /** Edge v1b reverse jump-host tunnel manager (strictly in-memory, zero extra Mac listening ports). */
  readonly edgeTunnels: EdgeTunnelManager;
  /** What the terminals leave running after they ended (docs/terminal-v0.md §11), or null when not cleaned. */
  readonly leftovers: Leftovers | null;
  /** The Mac's own sessions as they are watched (docs/control-v0.md §3), or null when off. */
  readonly sessions: SessionMonitor | null;
  /** The shared browser (docs/browser-v0.md), or null when off. */
  readonly browser: BrowserHost | null;
  /** Closes the shared browser's Chrome (a few seconds at most); `close()` does not wait for it. */
  stopBrowser(): Promise<void>;
  /** The port the 127.0.0.1 listener got: the terminals' hook command calls it. */
  setLocalPort(port: number): void;
  /** A paired device removed itself: what was kept to push to it goes. */
  deviceGone(deviceId: string): void;
  readonly clash: ClashIntegration;
  /** Where phones reach this Mac for the Clash subscription (§12), and what to do when that is switched on or off:
   *  both set by whoever listens. */
  readonly clashPhone: { reach: PhoneReach; changed: ((on: boolean) => Promise<void>) | null };
  close(): void;
};

export type BuildOverrides = {
  /** Catalog after discovery (serve() passes it); default: the yaml as is. */
  readonly targets?: Targets;
  /** What the agents offer today, kept fresh (serve() passes it with real terminals): the terminals' model menus. */
  readonly modelOffers?: ModelOffers;
  /** Tests: remote state without openssl or the network (null = off whatever cfg.remote says). */
  readonly remote?: RemoteRuntime | null;
  /** Tests: a short SSE heartbeat period. */
  readonly sseHeartbeatMs?: number;
  /** Tests: injectable boot-monotonic clock and limits for Edge v1b tunnels. */
  readonly edgeTunnelClock?: TunnelBootClock;
  readonly edgeTunnelLimits?: EdgeTunnelManagerDeps["limits"];
  /** Tests: how terminals start (a fake agent); also turns terminals on whatever cfg.terminals says. */
  readonly terminalLauncher?: Launcher;
  /** Tests: whether a session is open in another program (default: this Mac's agents; none with a fake launcher). */
  readonly terminalElsewhere?: ElsewhereCheck;
  /** Tests: where the agents' own sessions are read (default: the user's, under their home). */
  readonly sessionSources?: SessionSources;
  /** Tests: how an OpenCode session is deleted (default: the user's opencode; none with a fake launcher). */
  readonly openCodeDelete?: OpenCodeDelete;
  /** Tests: a fake browser for the shared browser; also turns it on whatever cfg.browserHost says. */
  readonly browserDriver?: BrowserDriver;
  /** Tests: the agents' MCP engine in the shared browser (default: Playwright MCP in this process). */
  readonly browserEngine?: AgentEngine;
};

/** The agent CLIs a terminal can start, as absolute paths; a missing one is left out (docs/terminal-v0.md §2). The user's
 *  own `claude` (CLAUDE_BIN, else PATH, else the installer's place), not the Agent SDK's bundled copy. */
export function terminalBinaries(targets: Pick<Targets, "harnesses">, opencodeBinary: string, env: NodeJS.ProcessEnv = process.env): Partial<Record<TerminalHarness, string>> {
  const home = env.HOME ?? "";
  const real = (p: string | undefined): string | undefined => (p && isAbsolute(p) && existsSync(p) ? p : undefined);
  const first = (...paths: (string | undefined)[]): string | undefined => paths.map(real).find(Boolean);
  const out: Partial<Record<TerminalHarness, string>> = {};
  const claude = first(env.CLAUDE_BIN ? resolveCommand(env.CLAUDE_BIN, "claude", env.PATH) : undefined, resolveCommand(undefined, "claude", env.PATH), join(home, ".local", "bin", "claude"));
  const codex = first(codexBinary(targets, env));
  const opencode = first(resolveCommand(opencodeBinary || undefined, "opencode", env.PATH), join(home, ".opencode", "bin", "opencode"));
  // pi as chosen in the Mac app's 设置 › Agents (`PI_BIN`, docs/agents-v0.md §3), else where it is found, else where its installer puts it.
  const pi = first(env.PI_BIN, resolveCommand(undefined, "pi", env.PATH), join(home, ".local", "bin", "pi"), join(home, ".pi", "agent", "bin", "pi"));
  if (claude) out["claude-code"] = claude;
  if (codex) out.codex = codex;
  if (opencode) out.opencode = opencode;
  // Grok as chosen there (`GROK_BIN`), else where it is found, else where its installer puts it.
  const grok = first(env.GROK_BIN, resolveCommand(undefined, "grok", env.PATH), join(home, ".local", "bin", "grok"), join(home, ".grok", "bin", "grok"));
  // Antigravity CLI as chosen there (`AGY_BIN`), else where it is found, else where its installer puts it.
  const agy = first(env.AGY_BIN, resolveCommand(undefined, "agy", env.PATH), join(home, ".local", "bin", "agy"));
  if (pi) out.pi = pi;
  if (grok) out.grok = grok;
  if (agy) out.agy = agy;
  return out;
}

/** The user's own Claude Code CLI (`CLAUDE_BIN`, set by the Mac app) instead of the copy bundled with the Agent SDK:
 *  it already has the user's Keychain grant for its login, where the bundled copy (another code signature) would make
 *  macOS ask again and stall model discovery. Unset → the SDK's bundled CLI, as before. */
export function claudeBinary(env: NodeJS.ProcessEnv = process.env): string | undefined {
  return env.CLAUDE_BIN ? resolveCommand(env.CLAUDE_BIN, "claude", env.PATH) : undefined;
}

const withClaude = (bin: string | undefined): { claudeExecutable?: string } => (bin ? { claudeExecutable: bin } : {});

/** The codex CLI of this Mac: the one chosen in the Mac app's 设置 › Agents when it is there (`CODEX_BIN`,
 *  docs/agents-v0.md §3: the vendor's own install, a beta, a pinned version, or ChatGPT.app's copy), else the catalog's
 *  path when it exists, else `codex` on PATH (see resolveCommand). */
export function codexBinary(targets: Pick<Targets, "harnesses">, env: NodeJS.ProcessEnv = process.env): string {
  const chosen = env.CODEX_BIN;
  if (chosen && isAbsolute(chosen) && existsSync(chosen)) return chosen;
  return resolveCommand(targets.harnesses.codex?.binary, "codex", env.PATH);
}

export function buildDaemon(cfg: DaemonConfig, overrides: BuildOverrides = {}): Daemon {
  const targets = overrides.targets ?? loadTargets(cfg.targetsPath);
  const devices = new DeviceStore({ dbPath: join(cfg.home, "agentswitch.db") });
  const prot = defaultProtected({ ...process.env, AGENTSWITCH_HOME: cfg.home });
  const uploads = new Uploads(join(cfg.home, "uploads"));
  // The files the old Dispatch's tasks kept still go when their time is up; nothing new is written there.
  const artifactsDir = join(cfg.home, "artifacts");
  sweepDir(uploads.dir, UPLOAD_TTL_MS);
  sweepDir(artifactsDir, ARTIFACT_TTL_MS);
  // And every few hours while the service runs (2026-11-11, user: 然后定期清理缓存): it may stay up for weeks.
  setInterval(() => { try { sweepDir(uploads.dir, UPLOAD_TTL_MS); sweepDir(artifactsDir, ARTIFACT_TTL_MS); } catch { /* the next round */ } }, 6 * 3600_000).unref();
  // The agents and the browser as they really are; a test gives a fake launcher or a fake driver instead.
  const realTerminals = Boolean(cfg.terminals) && !overrides.terminalLauncher;
  const realBrowser = Boolean(cfg.browserHost) && !overrides.browserDriver;
  // The gate, while this machine has one: it opens the ciphertexts kept from before (sealedMove.ts, vault/seal.ts).
  const gate = realTerminals || realBrowser ? defaultGate() : null;
  // The shared browser's Chrome is the user's own, so the clones macOS leaves of it are swept.
  const cloneDir = realBrowser ? cloneRoot() : null;
  const clones = cloneDir ? new CloneSweeper({ root: cloneDir }) : undefined;
  clones?.schedule();   // what earlier runs left behind
  const taskFolderRoot = cfg.taskFolders ? () => loadWorkdir(cfg.home) : undefined;
  // docs/terminal-v0.md: the terminals.
  let localPort = cfg.port;
  const agentBinaries = realTerminals ? terminalBinaries(targets, cfg.opencodeBinary) : {};
  // Which agents' new terminals run over ACP (docs/acp-v0.md): off for each until switched on.
  const acpAgents = new AcpAgents({ home: cfg.home, binaries: agentBinaries, node: process.execPath, log: (line) => console.error(line) });
  // Codex terminals get AgentSwitch's hooks once the user's Codex trusts them (docs/terminal-v0.md §3): checked now and
  // again before a Codex terminal starts. In each folder Codex runs in: the Mac's own, and an account profile's
  // (docs/profiles-v0.md §6.2), where the trust is the Mac's own while its config.toml is linked in.
  const codexTrusts = new Map<string, CodexHookTrust>();
  const codexTrust = (home?: string): CodexHookTrust | undefined => {
    if (!agentBinaries.codex) return undefined;
    let trust = codexTrusts.get(home ?? "");
    if (!trust) {
      trust = new CodexHookTrust({ binary: agentBinaries.codex, args: codexHookArgs(hookCommandOf({}), QUICK_HOOK_TIMEOUT_S, PERMISSION_HOOK_TIMEOUT_S), ...(home ? { env: { ...process.env, CODEX_HOME: home } } : {}) });
      codexTrusts.set(home ?? "", trust);
    }
    return trust;
  };
  void codexTrust()?.ensure();
  // docs/browser-v0.md: the shared browser; AgentSwitch's own ports are never opened in it nor listed as local servers.
  const vaultKeys = realTerminals ? ((): Buffer[] => {
    const k = vaultKey(cfg.home);
    const old = k.where === "keychain" ? fileKey(cfg.home) : null;
    return old ? [k.key, old] : [k.key];
  })() : null;
  // What a profile and the browser keep sealed (API key, proxy password, session key) is opened by the vault's own
  // key; a gate's ciphertext from before by the gate while there is one (vault/seal.ts; user #369).
  const opener: Opener | null = vaultKeys ? vaultOpener(vaultKeys, gate ? gateFill(gate) : null) : gate ? gateFill(gate) : null;
  // The gate's proxy, where one still runs (the keeper's on a Linux node), is AgentSwitch's own port too.
  const gateProxyPort = portOf(process.env.SECRET_GATE_PROXY ?? "http://127.0.0.1:8080");
  // With every OpenCode server the daemon runs now: the terminals' companions (port 0).
  const ownPorts = (): number[] => [localPort, cfg.port, cfg.remote?.port, gateProxyPort, ...stdioServePorts()].filter((p): p is number => typeof p === "number" && p > 0);
  // docs/browser-v0.md §7: Camoufox and its Playwright on disk, and their updates. What an update that never finished
  // left is cleared now; nothing is downloaded until asked.
  const engineKit = cfg.browserHost ? newEngineKit(cfg.home) : undefined;
  engineKit?.start();
  const browserOptions = { home: cfg.home, userHome: process.env.HOME ?? homedir(), protected: prot, ownPorts, ...(engineKit ? { kit: engineKit } : {}), headless: !cfg.browserWindow, ...(gate ? { gateHome: gate.home } : {}), ...(overrides.browserDriver ? { driver: overrides.browserDriver } : {}),
      ...(overrides.browserEngine ? { engine: overrides.browserEngine } : {}), ...(opener ? { fill: opener } : {}),
      ...(clones ? { afterExit: () => clones.schedule() } : {}) };
  const browser = cfg.browserHost || overrides.browserDriver ? sharedBrowser(browserOptions) : undefined;
  // Profiles' own proxies (docs/profiles-v0.md §4): a forwarder each, checked before anything starts under one. And
  // their own browsers (§5.1, §5.5): one for each profile but the Mac's own, made when first needed — through that
  // forwarder when the profile has a proxy, straight out when it has none.
  const profiles = new ProfileStore({ home: cfg.home });
  { const old = profiles.removeOldSystemHomes(); if (old) console.error(`profiles: removed ${old} private home folders isolated profiles no longer use`); }
  const exits = new ExitPool({ ownPorts, ...(opener ? { resolve: opener } : {}), lookup: exitLookup(), log: (line) => console.error(line),
    direct: (key) => { const p = profileOfKey(key); return p ? profiles.directOf(p.agent, p.id) : DEFAULT_DIRECT; } });
  const profileBrowsers = browser
    ? new ProfileBrowsers((key, forwarder) => sharedBrowser({ ...browserOptions, own: { name: key, forwarder,
          zone: () => { const p = profileOfKey(key); return p ? profiles.all()[p.agent].profiles.find((x) => x.id === p.id)?.exit?.timezone ?? null : null; },
          // Its sign-in to claude.ai, when the profile keeps a session key (docs/profiles-v0.md §3.4).
          launched: async () => { const p = profileOfKey(key); if (p) await sessionKeys.launched(p.agent, p.id); } } }), exits,
        (key) => profileBrowserSpec(profiles, key),
        (key) => removeOwnBrowserFiles(cfg.home, key))
    : undefined;
  // Browser folders of profiles removed before a removal took them along (setup.ts): any profile still listed keeps its.
  if (profileBrowsers) {
    const swept = sweepOwnBrowserFiles(cfg.home, (key) => { const p = profileOfKey(key); return !!p && (p.id === DEFAULT_PROFILE || profiles.all()[p.agent].profiles.some((x) => x.id === p.id)); });
    if (swept.length) console.error(`browser: removed the folders of ${swept.length} profiles that are no more: ${swept.join(", ")}`);
  }
  // An address asked for its models with a profile's key is asked the way the profile's agent would send it: through
  // the forwarder of its proxy when it has one (docs/profiles-v0.md §4), straight out when it has none.
  const apiKeys = new ApiKeys({ store: profiles, ...(opener ? { resolve: opener } : {}),
    through: async (agent, id) => { const proxy = profiles.proxyOf(agent, id); return proxy ? exits.address(exitKey(agent, id), proxy) : null; },
    // Antigravity takes its own names for the models, not the address's (models/agyModels.ts).
    own: async (agent) => (agent === "agy" && agentBinaries.agy ? (await listAgyKeyModels(agentBinaries.agy, process.env[AGY_HOME_VAR]?.trim() || null)).map((m) => m.id) : null) });
  const sessionKeys: SessionKeys = new SessionKeys({ store: profiles, ...(opener ? { resolve: opener } : {}),
    browser: (agent, id) => profileBrowsers?.get(`${agent}.${id}`)?.host ?? null });
  // The gate's ciphertexts kept from before are sealed anew under the vault's key, the gate opening each one last time.
  if (vaultKeys && gate) void moveSealed({ key: vaultKeys[0]!, gate: gateFill(gate), profiles, identity: browser?.identity, log: (line) => console.error(line) }).catch((err: Error) => console.error(`vault: moving kept secrets: ${err.message}`));
  const profileHealth = new ProfileHealthChecks(profiles, apiKeys, subscriptionHealth(profiles, exits, agentBinaries));
  // A new engine is switched to with the browser stopped, which then comes back with its tabs (docs/browser-v0.md §7.2 第 6 条).
  // The profiles' own browsers run on the same copy: stopped with it, back with their tabs after.
  if (browser && engineKit) {
    const browsers = () => [browser, ...(profileBrowsers?.keys() ?? []).flatMap((key) => { const b = profileBrowsers?.get(key); return b ? [b] : []; })];
    engineKit.aroundSwitch((apply) => {
      const list = browsers();
      return list.reduceRight<() => Promise<void>>((inner, b) => () => b.host.restart(inner), async () => {
        await Promise.all(list.map((b) => b.recycle?.()));
        apply();
      })();
    });
    engineKit.idleWhen(() => browsers().every((b) => b.host.list().length === 0));
  }
  // The terminals' agents use it through the agent bridge (docs/terminal-v0.md §3; with no gate in front since
  // 2026-10-08, docs/profiles-v0.md §8): a session of their own per terminal, ended with the program; the terminal's
  // tabs close when the terminal is deleted.
  const agents = browser?.agents;
  const terminalBrowser = agents
    ? (req: { id: string; harness: string; cwd: string; browserKey?: string }) => {
        // Under a profile with a browser of its own, the agent's browser tool is that browser's (§5.1).
        const own = req.browserKey ? profileBrowsers?.of(req.browserKey) ?? null : null, base = `http://127.0.0.1:${localPort}`;
        if (req.browserKey && !own) throw new Error("profile browser is unavailable; refusing to use the shared browser");
        const minted = (own?.agents ?? agents).mint(terminalOwner(req.id, req.harness, req.cwd));
        const command = bridgeCommand(minted, own ? `${base}/profile-browser/${req.browserKey}` : base, stable(process.execPath), stable(BRIDGE_SCRIPT));
        // A held terminal keeps the session for the next daemon, which takes it up again with the same token.
        return Object.assign(command, { minted: { session: minted.id, token: minted.token, ...(own ? { key: req.browserKey! } : {}) } });
      }
    : undefined;
  // Terminals are used like any terminal: only the credentials at rest stay closed there (docs/terminal-v0.md §3).
  const termProt = terminalProtected({ ...process.env, AGENTSWITCH_HOME: cfg.home });
  // The titles agents give their sessions while they run in a terminal here, kept for the list of sessions.
  const sessionTitles = new SessionTitles(cfg.home);
  let saidTitle: (harness: string, sessionId: string) => string | null = () => null;
  const sessionFolders = new ShownFoldersStore(cfg.home);
  // Terminals that outlive the service (docs/terminal-v0.md §10): each program on a holder of its own.
  const held = cfg.holdTerminals && (cfg.terminals || overrides.terminalLauncher) ? holding({ ringBytes: TERMINAL_RING_BYTES }) : null;
  if (cfg.holdTerminals && !held) console.error("terminals: no holder (native/build/pty-hold) — terminals end with the service");
  let leftovers: Leftovers | null = null;
  // Chat Room (docs/chatroom-v0.md): the rooms as kept, how their messages reach the sessions they are for, and what
  // a session in a room can do there. Who a seat is now is asked of the terminals, once there are any.
  const rooms = new RoomStore(cfg.home);
  // The model traffic gateway and the words it replaces (vault/; user #320-#332): with real terminals only.
  const vault = vaultKeys ? new RedactionStore(cfg.home, vaultKeys) : null;
  const passwords = vaultKeys ? new PasswordBook(cfg.home, vaultKeys) : null;
  // Pushing to the paired iPhones (docs/push-v0.md): how (push.json), and what each phone told, beside the devices —
  // its key and handles sealed like the passwords, or kept in memory only without the vault.
  const pushSettings = new PushSettings(cfg.home);
  const pushTargets = new PushTargets({ dbPath: join(cfg.home, "agentswitch.db"), sealer: vaultKeys ? { seal: (text) => sealValue(vaultKeys[0]!, text, "push-target"), open: (token) => openValue(vaultKeys, token, "push-target") } : null });
  pushSettings.watch((now, was) => { if (now.relay !== was.relay) pushTargets.relayIs(now.relay); });
  // The password book for the agents (vault/passwordTools.ts, user #865): its placeholders are the gateway's own, a
  // 2FA code asked for a replacement word for a while.
  let passwordTools: PasswordTools | null = null;
  const modelGate = vault ? new ModelGate({ home: cfg.home, bin: gateBin(), store: vault, roomsOf: (t) => rooms.roomsOf(t).map((x) => x.room.id), more: (r) => [...(passwords?.words(r) ?? []), ...(passwordTools?.codes(r) ?? [])], log: (line) => console.error(line) }) : null;
  passwordTools = modelGate && passwords ? new PasswordTools({ book: () => passwords, covers: (t) => modelGate.covers(t), placeholder: (t, v) => modelGate.placeholderOf(t, v),
    roomsOf: (t) => rooms.roomsOf(t).map((x) => x.room.id), changed: () => modelGate.changed() }) : null;
  const roomPolicy = new RoomPolicy(cfg.home);
  const roomSettings = new RoomSettings(cfg.home);
  const terminalSettings = new TerminalSettings(cfg.home);
  const terminalAudit = new TerminalAudit(join(cfg.home, "terminals", "audit.jsonl"));
  const roomFilesDir = filesRoot(cfg.home);
  mkdirSync(roomFilesDir, { recursive: true, mode: 0o700 });
  rooms.sweep();
  // The tasks of before, each a topic now (user #837).
  try { const given = rooms.giveTopics(); if (given) console.error(`rooms: ${given} task(s) given a topic of their own`); } catch (err) { console.error(`rooms: tasks not given topics: ${String(err)}`); }
  // Historical task topics misattributed to `you` by pre-#5605 `giveTopics()` (#5892, #5898).
  try { const healed = rooms.healMisattributedTaskTopics(); if (healed) console.error(`rooms: ${healed} misattributed task topic(s) restored to original author`); } catch (err) { console.error(`rooms: task topic heal failed: ${String(err)}`); }
  let roomSeat: SeatLookup = () => null;
  let roomSay: (terminal: string, text: string) => Promise<boolean> = async () => false;
  let roomSettle: (terminal: string) => boolean = () => false;
  let roomPoke: (terminal: string, text: string) => Promise<{ readonly given: boolean; readonly why?: string }> = async () => ({ given: false, why: "没有终端" });
  let roomAside: (terminal: string, question: string) => Promise<{ readonly ok: boolean; readonly answer?: string; readonly why?: string }> = async () => ({ ok: false, why: "没有终端" });
  // Only a session that has the Kit is given anything: one that could not answer in the room is not spoken to.
  // Every terminal's agent is started with the Kit: what waits for it is typed in when its own program does not take
  // it — not only once its Kit has spoken since this service started (user #878: across an update the Kit's server of
  // a resting session had stopped asking, and it was never woken again).
  let federationHost: FederationHost | null = null;
  let federationPeer: FederationPeer | null = null;
  const fedArbiter = new TerminalDeliveryArbiter();
  const roomDelivery: RoomDelivery = new RoomDelivery({ store: rooms, seat: (terminal) => roomSeat(terminal), home: homedir(), push: (terminal, text) => roomSay(terminal, text), poke: (terminal, text) => roomPoke(terminal, text), aside: (terminal, question) => roomAside(terminal, question),
    settle: (terminal) => roomSettle(terminal), quietMentions: () => roomSettings.get().quietMentions, onLook: () => federationHost?.scheduleAll() });
  let roomAsk: Ask | null = null;
  // The new dispatch (api/dispatchDesk.ts): a session at the 调度台 room; it may start more sessions than an admin.
  let deskHasSession: ((harness: string, sessionId: string) => boolean) | null = null;
  const dispatchDesk = new DispatchDesk({
    home: cfg.home,
    rooms,
    ask: (method, path, body) => (roomAsk ? roomAsk(method, path, body) : Promise.resolve({ status: 503, body: { error: "the service is not ready" } })),
    changed: () => roomDelivery.look(),
    hasSession: (harness, sessionId) => (deskHasSession ? deskHasSession(harness, sessionId) : true),
    sessionProfile: (harness, sessionId) => (PROFILE_AGENTS.includes(harness as never) ? profiles.sessionProfile(harness as never, sessionId) : null),
  });
  // Edge Capability Layer (docs/edge-tools-v0.md): unified PC/mobile/mesh provider engine.
  let edgeNodesRef: Nodes | null = null;
  let edgeClashPhonePort: () => number | null = () => null;
  let edgeTerminalsRef: TerminalHost | null = null;
  const edge = new EdgeEngine({
    home: cfg.home,
    nodeName: () => edgeNodesRef?.self().name ?? macName(),
    pairedPhones: () => devices.listDevices(),
    peerMesh: () => edgeNodesRef,
    passwords: passwords ?? null,
    redactionStore: vault ?? null,
    ssrf: {
      forbiddenPorts: () => [
        ...ownPorts(),
        DEFAULT_PHONE_PORT,
        edgeClashPhonePort(),
        modelGate?.listeningPort(),
        ...(edgeNodesRef?.book.list().map((p) => p.port) ?? []),
      ].filter((p): p is number => typeof p === "number" && p > 0),
    },
  });
  // Startup recovery CAS runs BEFORE any HTTP/remote listener accepts traffic (#6621).
  edge.start();
  // Stable per-terminal session epoch tracker (A5 #4, #7856): does NOT drift when a new terminal backfills its first
  // `agentSessionId`, and rotates monotonically (never reusing prior epochs even on A -> B -> A switch-back)
  // immediately upon `onSessionSwitch` so prior jobs and grants are revoked without waiting for another Edge call.
  const edgeTerminalEpochs = new Map<string, { epoch: string; lastAgentSessionId: string | null; switchSeq: number }>();
  // Latest client device (local Mac vs paired phone vs peer node) that interacted with each terminal (#7596).
  const terminalClients = new Map<string, { readonly caller: RemoteCaller | null; readonly at: number }>();
  const noteTerminalClientActivity = (terminalId: string, caller: RemoteCaller | null): void => {
    terminalClients.set(terminalId, {
      caller: caller
        ? {
            deviceId: caller.deviceId,
            ...(caller.platform !== undefined ? { platform: caller.platform } : {}),
            ...(caller.role ? { role: caller.role } : {}),
          }
        : null,
      at: Date.now(),
    });
    if (terminalClients.size > 512 && edgeTerminalsRef) {
      for (const id of terminalClients.keys()) {
        const info = edgeTerminalsRef.get(id);
        if (!info || info.status === "exited") terminalClients.delete(id);
      }
    }
  };
  const sessionClientOf = (terminalId: string): EdgeSessionClient | null => {
    if (edgeTerminalsRef) {
      const info = edgeTerminalsRef.get(terminalId);
      if (!info || info.status === "exited") {
        terminalClients.delete(terminalId);
        return null;
      }
    }
    const rec = terminalClients.get(terminalId);
    if (!rec) return null;
    if (!rec.caller) {
      return {
        providerId: "local",
        kind: "local",
        platform: pcPlatform(),
        name: edgeNodesRef?.self().name ?? macName(),
        deviceInfo: edge.localDeviceInfo(),
        edgeEnabled: true,
        lastActiveAt: rec.at,
      };
    }
    const dev = devices.getDevice(rec.caller.deviceId);
    if (!dev || dev.revokedAt !== null) return null;
    if (dev.role === "node" || rec.caller.role === "node") {
      const peer = edgeNodesRef?.book.byInbound(dev.id);
      if (!peer) return null;
      const setting = edge.store.getDeviceSetting(dev.id);
      const peerPlatform: ProviderPlatform = dev.platform.trim().toLowerCase() === "linux" ? "linux" : "macos";
      return {
        providerId: `node:${peer.id}`,
        kind: "node",
        platform: peerPlatform,
        name: peer.name,
        deviceInfo: defaultDeviceInfoForPlatform(peerPlatform),
        edgeEnabled: setting?.edgeEnabled === true,
        lastActiveAt: rec.at,
      };
    }
    if (dev.role !== "phone") return null;
    const phonePlatform = normalizeMobilePlatform(dev.platform);
    if (!phonePlatform) return null;
    const liveProvider = edge.registry.get(`device:${dev.id}`);
    const setting = edge.store.getDeviceSetting(dev.id);
    const edgeEnabled = setting ? (setting.edgeEnabled || !setting.explicit) : true;
    const storedValid = setting?.deviceInfo && (
      phonePlatform === "ios"
        ? (setting.deviceInfo.deviceType === "iphone" || setting.deviceInfo.deviceType === "ipad")
        : (setting.deviceInfo.deviceType === "android_phone" || setting.deviceInfo.deviceType === "android_tablet")
    ) ? setting.deviceInfo : null;
    const deviceInfo = liveProvider?.deviceInfo ?? storedValid ?? defaultDeviceInfoForRawMobilePlatform(dev.platform);
    return {
      providerId: `device:${dev.id}`,
      kind: "mobile",
      platform: phonePlatform,
      name: dev.name,
      ...(deviceInfo ? { deviceInfo } : {}),
      edgeEnabled,
      lastActiveAt: rec.at,
    };
  };
  const rotateTerminalSessionEpoch = (terminalId: string, nextSessionId: string): string => {
    const prev = edgeTerminalEpochs.get(terminalId);
    const nextSeq = (prev?.switchSeq ?? 0) + 1;
    const nextEpoch = `${nextSessionId}#sw${nextSeq}`;
    edgeTerminalEpochs.set(terminalId, { epoch: nextEpoch, lastAgentSessionId: nextSessionId, switchSeq: nextSeq });
    edge.cancelJobsForTerminal(terminalId, { exceptSessionEpoch: nextEpoch });
    return nextEpoch;
  };
  const resolveTerminalSessionEpoch = (terminalId: string): string => {
    const info = edgeTerminalsRef?.get(terminalId);
    const curSid = info?.agentSessionId ?? null;
    let tracked = edgeTerminalEpochs.get(terminalId);
    if (!tracked) {
      tracked = { epoch: curSid ?? `term:${terminalId}:${info?.createdAt ?? 0}`, lastAgentSessionId: curSid, switchSeq: 0 };
      edgeTerminalEpochs.set(terminalId, tracked);
    } else if (curSid !== null) {
      if (tracked.lastAgentSessionId === null) {
        // First backfill of agentSessionId on the same live terminal: record without drifting epoch
        tracked.lastAgentSessionId = curSid;
      } else if (tracked.lastAgentSessionId !== curSid) {
        // Fallback rotation if agentSessionId changed outside onSessionSwitch
        return rotateTerminalSessionEpoch(terminalId, curSid);
      }
    }
    return tracked.epoch;
  };
  const edgeTunnels = new EdgeTunnelManager({
    engine: {
      get enabled() { return edge.enabled; },
      currentEnableEpoch: () => edge.currentEnableEpoch(),
      deviceDisableEpochOf: (deviceId) => edge.deviceDisableEpochOf(deviceId),
      getMobileProvider: (deviceId) => edge.getMobileProviderForTunnel(deviceId),
      sendEphemeralDeviceEvent: (deviceId, pairingEpoch, eventType, payload) =>
        edge.sendEphemeralDeviceEvent(deviceId, pairingEpoch, eventType, payload),
      recordAudit: (entry) => {
        edge.store.audit({
          ts: entry.ts,
          jobId: entry.tunnelId,
          actor: entry.actor,
          event: entry.event,
          providerId: entry.providerId,
          capabilityId: "mobile.net.tunnel",
          targetOrigin: entry.allowedSubnet,
          errorCode: entry.reason,
        });
      },
    },
    nodeName: () => edgeNodesRef?.self().name ?? macName(),
    isTerminalAlive: (terminalId, expectedSessionEpoch) => {
      if (!edgeTerminalsRef) return true;
      const info = edgeTerminalsRef.get(terminalId);
      if (!info || info.status === "exited") return false;
      return resolveTerminalSessionEpoch(terminalId) === expectedSessionEpoch;
    },
    verifyTerminalHook: (id, token) => {
      if (!edgeTerminalsRef) return null;
      try {
        edgeTerminalsRef.profileOf(id, token);
        const info = edgeTerminalsRef.get(id);
        if (info === null || info.status === "exited") return null;
        const sessionEpoch = resolveTerminalSessionEpoch(id);
        return { terminalId: id, sessionEpoch, generation: `${sessionEpoch}:${info.createdAt}` };
      } catch {
        return null;
      }
    },
    authenticateRemotePhone: (authHeader) => {
      const dev = authenticate(devices, authHeader);
      if (!dev || dev.revokedAt !== null || dev.role !== "phone") return null;
      return { deviceId: dev.id, role: "phone" };
    },
    ...(overrides.edgeTunnelClock ? { clock: overrides.edgeTunnelClock } : {}),
    ...(overrides.edgeTunnelLimits ? { limits: overrides.edgeTunnelLimits } : {}),
  });
  edgeTunnels.start();
  edge.attachTunnelHooks({
    onDisableAll: (reason) => { edgeTunnels.closeAll(reason); },
    onDisableDevice: (deviceId, reason) => { edgeTunnels.closeTunnelsForDevice(deviceId, reason); },
    onRevokeDevice: (deviceId) => { edgeTunnels.closeTunnelsForDevice(deviceId, "device_revoked"); },
    onCancelTerminal: (terminalId, exceptSessionEpoch) => {
      edgeTunnels.closeTunnelsForTerminal(terminalId, {
        ...(exceptSessionEpoch !== undefined ? { exceptSessionEpoch } : {}),
        reason: exceptSessionEpoch !== undefined ? "session_switched" : "terminal_exited",
      });
    },
    onStop: () => { edgeTunnels.stop(); },
  });
  const edgeTools = new EdgeTools({
    engine: edge,
    tunnels: edgeTunnels,
    terminalLabelOf: (terminalId) => edgeTerminalsRef?.get(terminalId)?.name ?? terminalId,
    sessionClientOf,
    isAlive: (terminalId, expectedSessionEpoch) => {
      if (!edgeTerminalsRef) return true;
      const info = edgeTerminalsRef.get(terminalId);
      if (!info || info.status === "exited") return false;
      return resolveTerminalSessionEpoch(terminalId) === expectedSessionEpoch;
    },
    scopeOf: (terminalId) => {
      const sessionEpoch = resolveTerminalSessionEpoch(terminalId);
      const localRooms = rooms.roomsOf(terminalId).map((x) => ({
        host: "local",
        roomId: x.room.id,
        member: x.seat.member,
        handle: x.seat.handle,
        leaseEpoch: `seat:${x.seat.joinedAt}`,
      }));
      const remoteRooms = (federationPeer?.listBindings(terminalId) ?? []).map((b) => ({
        host: b.hostNodeId,
        roomId: b.roomId,
        member: b.member,
        handle: b.handle,
        leaseEpoch: String(b.leaseEpoch),
      }));
      return { sessionEpoch, rooms: [...localRooms, ...remoteRooms] };
    },
  });
  const roomKit: RoomKit = new RoomKit({ store: rooms, seat: (terminal) => roomSeat(terminal), delivery: roomDelivery, org: () => (roomAsk ? roomOrg(roomAsk, roomPolicy) : null), startLimit: (terminal) => dispatchDesk.limitOf(terminal),
    protected: prot,
    remoteSeat: (seat) => {
      if (!federationHost) return null;
      const live = federationHost.remoteLive(seat);
      const card = live.card ?? (seat.was ? { ...seat.was, mode: null, node: seat.remote.nodeName } : { agent: "claude-code", name: seat.handle, cwd: "", model: null, profile: null, mode: null, node: seat.remote.nodeName });
      return {
        state: live.state,
        card: { ...card, node: seat.remote.nodeName },
        ...(live.sayBlocked && (live.state === "idle" || (live.state === "waiting" && !live.elsewhere)) ? { sayBlocked: live.sayBlocked } : {}),
      };
    },
    unseatRemote: (roomId, handle, by) => (federationHost ? federationHost.unseatRemote(roomId, handle, by) : Promise.resolve(false)),
    stageSources: { tabsOf: (t) => terminalBrowserTabs({ ...(terminals ? { terminals } : {}), ...(profileBrowsers ? { profileBrowsers } : {}), ...(browser ? { browser } : {}) }, t) },
    extras: [...(passwordTools ? [passwordTools] : []), edgeTools] });
  let seatRewind: SeatRewind | null = null;
  let activeSubagentsOf: ((harness: TerminalHarness, sessionId: string) => readonly { readonly id: string; readonly type: string; readonly name: string; readonly activity: { readonly tool: string; readonly target: string; readonly note?: string } | null; readonly since: number }[]) | null = null;
  const terminalHost = cfg.terminals || overrides.terminalLauncher
    ? new TerminalHost({
      holdForDraft: () => roomSettings.get().holdForDraft,
      allowAsked: (id, payload, cwd, configDir) => {
        if (!terminalSettings.get().bypassAllow || !allowInBypass(payload, cwd, configDir)) return false;
        terminalAudit.record({ terminal: id, action: "permission", via: "service", detail: { decision: "allow", tool: "Bash", bypass: true } });
        return true;
      },
      // A profile's placeholders are its account's (vault/words.ts saltKey; user #421).
      ...(modelGate ? { modelGate: {
        open: ({ harness, ...scope }) => { const agent = PROFILE_AGENTS.find((x) => x === harness); return modelGate.open({ ...scope, profile: saltKey(harness ?? "", scope.profile, agent ? profiles.accountOf(agent, scope.profile || DEFAULT_PROFILE) : null) }); },
        close: (terminal: string) => modelGate.close(terminal),
      } } : {}),
      // Which profile each conversation runs under is kept, so it goes on under the same one (docs/profiles-v0.md §3.3).
      deviceOf: (harness, profile) => { const agent = PROFILE_AGENTS.find((a) => a === harness); return agent ? profiles.deviceOf(agent, profile ?? DEFAULT_PROFILE) : null; },
      onSession: (harness, sessionId, profile) => { sessionTitles.seen(harness, sessionId); const agent = PROFILE_AGENTS.find((a) => a === harness); if (agent) profiles.noteSession(agent, sessionId, profile); },
      onSessionSwitch: (terminalId, _previousSessionId, nextSessionId) => { rotateTerminalSessionEpoch(terminalId, nextSessionId); },
      onTitle: (harness, sessionId, title) => sessionTitles.note(harness, sessionId, title),
      // Antigravity names its model as its picker shows it: the menus' entry for it, and its level.
      modelNamed: (harness, name) => (harness === "agy" ? overrides.modelOffers?.agyNamed(name) ?? null : null),
      customTitle: (harness, sessionId) => sessionTitles.custom(harness, sessionId),
      // The list of sessions is made after the terminals: asked through it once it is there.
      saidTitle: (harness, sessionId) => saidTitle(harness, sessionId),
      onRename: (harness, sessionId, title) => sessionTitles.rename(harness, sessionId, title),
      // A terminal that started another build of its agent than there is now is said to be outdated (user #4059).
      ...(overrides.terminalLauncher ? {} : { currentProgram: (harness: TerminalHarness) => agentBinaries[harness] }),
      launcher: overrides.terminalLauncher ?? agentLauncher({ binaries: agentBinaries, hookUrl: () => `http://127.0.0.1:${localPort}`, stateDir: join(cfg.home, "terminals"), roomFiles: roomFilesDir, protected: termProt,
        // Through `current` where the runtime has one: a terminal that outlives this runtime runs the next one's hooks.
        node: stable(process.execPath), hookScript: stable(HOOK_SCRIPT), edgeCliScript: stable(EDGE_CLI_SCRIPT), holding: held,
        acp: (harness) => acpAgents.command(harness), acpDriver: stable(ACP_DRIVER),
        codexHooks: (home) => codexTrust(home)?.trusted ?? false, opencodeServer: true,
        // Folders trusted once in AgentSwitch: read at each start, so a change on the Mac counts from the next one.
        // And a folder trusted in the agent's own records — the Mac's or another profile's — wherever it starts (user #500).
        // Every folder it is started in from here, by itself (user #501).
        trustedFolders: () => ({ ...loadTrustList(cfg.home), shared: () => sharedTrust(cfg.home), opened: true }),
        // Grok's hooks are a file of ours in its own folder (terminals/grokHooks.ts), looked for — and written again
        // where it is gone — as each Grok terminal starts: a profile's folder, or the Mac's own for `Default`.
        grokHooks: (home) => ensureGrokHooks(home ?? grokHome(), QUICK_HOOK_TIMEOUT_S),
        // The Chatroom Kit's server in Grok's config.toml, under this service's node.
        grokKit: (home) => ensureGrokKit(home ?? grokHome(), stable(process.execPath), stable(ROOM_KIT_SCRIPT)),
        // Antigravity's Chat Room tools are an entry of ours in its own MCP configuration (terminals/agy.ts), looked
        // for — and written again where it is gone — as each of its terminals starts: the kit under this service's node.
        agyMcp: () => ensureAgyMcp(agyGeminiDir(), stable(process.execPath), stable(ROOM_KIT_SCRIPT)),
        // Antigravity's native Stop hook (`~/.gemini/config/hooks.json`, terminals/agy.ts): continues queued room
        // messages directly at turn end without PTY typing, and is a fast `{}` no-op outside AgentSwitch terminals.
        agyHooks: () => ensureAgyHooks(agyGeminiDir(), QUICK_HOOK_TIMEOUT_S),
        // Codex on its own, as its command line starts it (2026-10-08, user: 你直接改回命令行吧). Through an app-server of
        // the terminal's own a screen could set its model and effort (codexTerminal.ts), but a session made that way is
        // marked as an app's, not the command line's (`codex app-server` says so itself, with no option), and Codex's
        // desktop app no longer lists it under its project. `AGENTSWITCH_CODEX_TERMINAL=server` starts it that way.
        codexServer: process.env.AGENTSWITCH_CODEX_TERMINAL === "server",
        // Its Daybreak switch, where this Codex and this account have one (models/modelOffers.ts; simple-view-v0 §5.8).
        // Codex's MCP servers switched off under a profile, by the folder it runs in (profiles/addons.ts).
        codexMcpOff: (configHome) => {
          const dir = configHome ? dirname(configHome) : join(cfg.home, "profiles", "codex", DEFAULT_PROFILE);
          return codexMcpOff(join(dir, "addons.json"), join(configHome ?? join(homedir(), ".codex"), "config.toml"));
        },
        codexDaybreak: () => overrides.modelOffers?.current().codex?.daybreak !== undefined,
        ...(terminalBrowser ? { browser: terminalBrowser } : {}) }),
      // Whatever the permission mode.
      // A reply refused by Claude's safeguard takes the member back to before the room's message it answered
      // (api/roomRewind.ts, user #288): nothing is handed it meanwhile.
      mail: (id, takes, ok = takes) => {
        void federationPeer?.onTerminalTurnEnd(id);
        return !roomKit.has(id) ? null : seatRewind?.refused(id, ok) ? null : roomDelivery.atTurnEnd(id, takes);
      },
      turnOver: (id) => {
        roomDelivery.dealtWith(id);
        void federationPeer?.onTerminalTurnEnd(id);
      },
      failed: (id) => { if (roomKit.has(id)) setTimeout(() => seatRewind?.refused(id), 800).unref(); },
      // Or, when the user chose so, as soon as Claude Code falls back to another model on its safeguard's flag (user #2286).
      fellBack: (id) => { if (roomKit.has(id) && roomSettings.get().safeguardRewind === "fallback") seatRewind?.fellBack(id); },
      // Antigravity's turn that ended on an error: in its conversation's own file alone (sessions/agy.ts).
      // The latest error step, unless it is a turn you stopped (an `Interrupted` note of the record, not a failure).
      agyError: (conversation) => agyErrors(agyHome(), conversation, 1).find((e) => !e.cancelled) ?? null,
      // Disk-inferred live sub-agents for harnesses without push subagent hooks (Codex, Antigravity; #5887).
      activeSubagents: (harness, sessionId) => (activeSubagentsOf ? activeSubagentsOf(harness, sessionId) : []),
      // Antigravity under an API-key profile stuck on `Loading...` (user #2575): probe its relay once per turn.
      relayProbe: async ({ harness, profileId, baseUrl, signal, timeoutMs }) => {
        const agent = PROFILE_AGENTS.find((a) => a === harness);
        if (!agent) return true;
        const said = await apiKeys.reach(agent, { ...(profileId ? { profile: profileId } : {}), baseUrl }, { signal, timeoutMs });
        return !("reachable" in said && !said.reachable);
      },
      mailNow: (id) => (roomKit.has(id) ? roomDelivery.duringTurn(id) : null),
      prompted: (id, prompt) => roomDelivery.userTyped(id, prompt),
      confirmHandoff: (id, handoff) => roomDelivery.beginHandoff(id, handoff),
      isStaleHandoffEnd: (id, handoff) => roomDelivery.isStaleHandoffEnd(id, handoff),
      turnSaid: (id, said, handoff) => { if (roomKit.has(id)) roomDelivery.turnSaid(id, said, handoff); },
      finishHandoff: (id, handoff) => roomDelivery.finishHandoff(id, handoff),
      droppedHandoffs: (id, ids) => roomDelivery.dropHandoffs(id, ids),
      turnByRoom: (id) => roomDelivery.turnByRoom(id),
      floor: (tool, input, cwd) => { const d = decideTool(tool, input, canonical(cwd), new Set(), termProt); return d.kind === "deny" ? d.reason : null; },
      ...(agents ? {
        onExit: (id: string) => {
          terminalClients.delete(id);
          edge.cancelJobsForTerminal(id);
          roomDelivery.clearHandoffs(id);
          agents.end({ kind: "terminal", id });
          for (const key of profileBrowsers?.keys() ?? []) profileBrowsers?.get(key)?.agents.end({ kind: "terminal", id });
        },
        onRemove: (id: string) => {
          terminalClients.delete(id);
          edgeTerminalEpochs.delete(id);
          edge.cancelJobsForTerminal(id);
          roomDelivery.clearHandoffs(id);
          agents.end({ kind: "terminal", id }, true);
          for (const key of profileBrowsers?.keys() ?? []) profileBrowsers?.get(key)?.agents.end({ kind: "terminal", id }, true);
        },
      } : {
        onExit: (id: string) => { terminalClients.delete(id); edge.cancelJobsForTerminal(id); roomDelivery.clearHandoffs(id); },
        onRemove: (id: string) => { terminalClients.delete(id); edgeTerminalEpochs.delete(id); edge.cancelJobsForTerminal(id); roomDelivery.clearHandoffs(id); },
      }),
      // What its program leaves running is ended after a grace (docs/terminal-v0.md §11).
      // Its own folder too (stateFiles.ts): nothing reads it once the program is gone.
      onLeft: (id: string) => { leftovers?.ended(id); forgetTerminalFiles(join(cfg.home, "terminals"), id); },
      ...(held ? { hold: {
        holding: held,
        dir: join(cfg.home, "terminals"),
        // What this service made for a terminal before, made again as its program knows it: its profile's forwarder on
        // the same port with the same password, its browser session with the same token.
        restoring: async (kept: KeptTerminal) => {
          const agent = PROFILE_AGENTS.find((a) => a === kept.harness);
          if (agent && kept.profile && kept.given.proxy) {
            const at = new URL(kept.given.proxy), key = exitKey(agent, kept.profile.id);
            const proxy = profiles.proxyOf(agent, kept.profile.id);
            // The profile's proxy was taken away while the terminal ran: its forwarder was dropped then, and nothing
            // listens on its port now either — the terminal stays shut, not let out as this machine (§4).
            if (!proxy) console.error(`terminals: ${kept.id}'s profile has no proxy any more; its forwarder on ${at.port} is not made again`);
            else await exits.address(key, proxy, { port: Number(at.port), password: decodeURIComponent(at.password) })
              .catch((err: Error) => console.error(`terminals: ${kept.id}'s proxy forwarder did not come back on ${at.port}: ${err.message}`));
          }
          const b = kept.given.browser;
          if (b) (b.key ? profileBrowsers?.of(b.key)?.agents : agents)?.adopt(b.session, b.token, terminalOwner(kept.id, kept.harness, kept.cwd));
        },
        companion: (harness: TerminalHarness, kept: Record<string, unknown>) => restoreCompanion(harness, kept, held),
      } } : {}),
    })
    : null;
  // The processes a terminal left running (docs/terminal-v0.md §11): this service's are the ones tagged with its
  // address; a terminal's are left once its program is not running.
  if (terminalHost && cfg.leftovers) {
    leftovers = new Leftovers({ url: () => `http://127.0.0.1:${localPort}`, live: () => new Set(terminalHost.list().filter((t) => t.status !== "exited").map((t) => t.id)), log: (line) => console.error(line) });
  }
  if (terminalHost) {
    edgeTerminalsRef = terminalHost;
    roomSettle = (terminal) => terminalHost.restingOnScreen(terminal);
    roomSeat = (terminal) => seatLive(terminalHost.get(terminal), roomDelivery.waiterState(terminal));
    roomSay = (terminal, text) => fedArbiter.run(terminal, () => terminalHost.say(terminal, text));
    roomPoke = (terminal, text) => fedArbiter.run(terminal, () => terminalHost.poke(terminal, text));
    roomAside = (terminal, question) => terminalHost.aside(terminal, question);
  }
  // A session's state changes without the rooms being told (it comes to rest, it ends): what has not arrived is
  // looked at again every little while.
  // Each time, seats first follow their sessions (rooms/follow.ts): a session that runs in another terminal now — the
  // service started again, or it was resumed elsewhere — has its seat there.
  const roomFollows = (): void => { if (terminalHost) { try { follow(rooms, terminalHost.list().map(runningOf)); } catch (err) { console.error("rooms: follow", err); } } };
  roomFollows();
  const roomLooks = setInterval(() => { roomFollows(); roomDelivery.look(); }, ROOM_LOOK_MS);
  roomLooks.unref();
  // Rooms with a lifetime (rooms/lifetime.ts, user #252) and idle temporary workers in 调度台 (#5556, #5560).
  let roomEnding = false;
  const roomEnds = setInterval(() => {
    if (roomEnding || !roomAsk) return;
    roomEnding = true;
    const ask = roomAsk;
    const org = roomOrg(ask, roomPolicy);
    const now = Date.now();
    void (async () => {
      await endRooms(rooms, async (id) => {
        const res = await ask("DELETE", `/rooms/${id}?deleteSessions=1`);
        if (res.status >= 300) throw new Error(`dissolving refused (${res.status})`);
      }, now, () => roomDelivery.look());
      await sweepIdleWorkers({
        store: rooms,
        seat: (terminal) => roomSeat(terminal),
        changed: () => { roomDelivery.look(); modelGate?.changed(); },
        close: async (roomId, handle, by) => {
          await closeSeat({
            store: rooms,
            stop: (t, transcript, wait) => org.stop(t, transcript, wait),
            ...(org.deleteSession ? { deleteSession: (a, s) => org.deleteSession!(a, s) } : {}),
            changed: () => { roomDelivery.look(); modelGate?.changed(); },
            look: () => roomDelivery.look(),
          }, roomId, handle, by, true, false, false);
        },
        now,
      });
    })().catch((err) => { console.error("rooms: lifetime tick", err); }).finally(() => { roomEnding = false; });
  }, ROOM_ENDS_MS);
  roomEnds.unref();
  const terminals = terminalHost ? {
    host: terminalHost,
    ...(leftovers ? { leftovers } : {}),
    audit: terminalAudit,
    agents: overrides.terminalLauncher ? [...TERMINAL_HARNESSES] : TERMINAL_HARNESSES.filter((h) => agentBinaries[h]),
    // Claude Code and Codex say themselves whether they are signed in, in a profile's folder (terminals/signIn.ts).
    signedIn: (harness: TerminalHarness, home: string, isolated?: boolean) => (harness === "claude-code" && agentBinaries["claude-code"] ? claudeSignedIn(agentBinaries["claude-code"], home, isolated)
      : harness === "codex" && agentBinaries.codex ? codexSignedIn(agentBinaries.codex, home) : Promise.resolve(null)),
    style: () => DEFAULT_STYLE,
    elsewhere: overrides.terminalElsewhere ?? (overrides.terminalLauncher ? async () => null : elsewhereCheck()),
    // Its seats in the rooms go with it (user #498, #8300).
    reidentified: (harness: string, from: string, to: string) => { sessionTitles.reidentified(harness, from, to); rooms.reidentified(harness, from, to); federationPeer?.onSessionReidentified(harness, from, to); },
    ...(agentBinaries["claude-code"] ? { stopClaudeBg: async (bgId: string, opts: { readonly cwd: string; readonly configHome?: string }) => {
      if (!CLAUDE_BG_ID.test(bgId)) return { ok: false, error: "invalid background session id" };
      try {
        await promisify(execFile)(agentBinaries["claude-code"]!, ["stop", bgId], { cwd: opts.cwd, env: { ...process.env, ...(opts.configHome ? { CLAUDE_CONFIG_DIR: opts.configHome } : {}) }, timeout: 10_000 });
        return { ok: true };
      } catch (err) {
        return { ok: false, error: (err as Error).message };
      }
    } } : {}),
    ...(agentBinaries.codex ? { prepare: async (harness: string, home?: string) => { if (harness === "codex") await withTimeout(codexTrust(home)!.ensure({ fresh: true }), 8000); } } : {}),
    ...(overrides.modelOffers ? { offers: () => overrides.modelOffers!.current(), variants: () => overrides.modelOffers!.variants(), daybreakTurned: (on: boolean) => overrides.modelOffers!.noteCodexDaybreak(on) } : {}),
  } : undefined;
  // Deleting an OpenCode session from the session list goes through the user's own opencode (docs/terminal-v0.md §5).
  // None with a fake launcher, nor when no opencode is configured (tests): a test never reaches the user's OpenCode.
  const sessionSources = overrides.sessionSources ?? defaultSessionSources(cfg.home);
  const opencodeBin = overrides.terminalLauncher || !cfg.opencodeBinary ? undefined : agentBinaries.opencode ?? terminalBinaries(targets, cfg.opencodeBinary).opencode;
  const openCodeDelete = overrides.openCodeDelete ?? (opencodeBin ? openCodeDeleter(opencodeBin, sessionSources.opencodeDb) : undefined);
  // The sessions the old Dispatch's executors made in the user's own stores stay off the list, as they always were.
  const oldSessions = cfg.watchSessions ? oldDispatchSessionIds(join(cfg.home, "agentswitch.db")) : new Set<string>();
  const sessions = cfg.watchSessions ? new SessionMonitor({
    ...sessionSources, claudeProfileProjects: () => profiles.claudeProjectRoots(), codexProfileSessions: () => profiles.codexSessionRoots(), grokProfileSessions: () => profiles.grokSessionRoots(), ...(openCodeDelete ? { openCodeDelete } : {}),
    ownIds: () => oldSessions, ownFolders: () => (taskFolderRoot ? [taskFolderRoot()] : []),
    agentTitle: (harness, id) => sessionTitles.get(harness, id), customTitle: (harness, id) => sessionTitles.custom(harness, id), ranHere: (harness, id) => sessionTitles.ran(harness, id) || profiles.sessionProfile(harness, id) !== null, folders: () => sessionFolders.get(),
  }) : undefined;
  if (sessions) {
    saidTitle = (harness, id) => sessions.find(harness as SessionHarness, id)?.title || null;
    activeSubagentsOf = (harness, id) => (harness === "codex" || harness === "agy" ? sessions.activeSubagents(harness, id) : []);
    deskHasSession = (harness, id) => {
      if (harness === "opencode") return sessions.find("opencode", id) !== null;
      if (harness === "agy") return sessions.locate("agy", id) !== null || sessions.find("agy", id) !== null;
      return sessions.locate(harness as SessionHarness, id) !== null;
    };
  }
  const clashStore = new ClashStore(cfg.home);
  const clashPhone: Daemon["clashPhone"] = { reach: { port: null, lan: [], tailnet: [], problem: null }, changed: null };
  edgeClashPhonePort = () => clashPhone.reach.port;
  const clash = new ClashIntegration({ store: clashStore, reach: () => clashPhone.reach, phoneChanged: (on) => clashPhone.changed?.(on), source: new ClashSources(cfg.home, undefined, undefined, undefined, () => clashStore.settings().autoUpdateHours), base: () => `http://127.0.0.1:${localPort}`,
    // A profile's proxy server is tried on its own port by the routing check (docs/clash-v0.md §7.9).
    proxyPorts: () => new Map(Object.values(profiles.all()).flatMap((a) => a.profiles).flatMap((p) => { const place = p.proxy ? proxyPlace(p.proxy.server) : null; return place ? [[place.host.toLowerCase(), place.port] as const] : []; })) });
  // The nodes are made after the API (they need the remote listener): what they heard is asked through this.
  let nodesMade: Nodes | null = null;
  // The Files column (docs/files-v0.md §7): what of this node's disk its screens and its paired devices may read.
  const thumbnails = new Thumbnails();
  const fileAccess: FileAccess = {
    home: process.env.HOME ?? homedir(), denied: prot, roomFiles: roomFilesDir, thumbnails, audit: new FileAudit(join(cfg.home, "files", "audit.jsonl")),
    remote: () => { const m = loadMesh(cfg.home); return { on: m.files, changes: m.changes, scopeOf: (id: string) => m.scopes[id] ?? DEFAULT_SCOPE, platformOf: (id: string) => devices.getDevice(id)?.platform }; },
    // A folder a terminal runs in is asked about before it is renamed or moved (docs/files-v0.md §12.2).
    running: () => (terminalHost?.list() ?? []).filter((t) => t.status !== "exited").map((t) => ({ id: t.id, name: t.name, workdir: t.workdir })),
  };
  seatRewind = new SeatRewind({
    rooms, host: () => terminalHost ?? undefined, callLocal: (method, path, body) => (roomAsk ? roomAsk(method, path, body) : Promise.resolve({ status: 503, body: { error: "the service is not ready" } })),
    locate: (agent, session) => (agent === "claude-code" || agent === "codex" || agent === "pi" || agent === "agy" ? sessions?.locate(agent, session) ?? null : null),
    ...(agentBinaries.agy ? {
      forkAgy: (opts) => forkAgySession({ ...opts, agyBinary: agentBinaries.agy!, geminiDir: agyGeminiDir() }),
      revertAgy: (opts) => revertAgySession({
        ...opts,
        agyBinary: agentBinaries.agy!,
        geminiDir: agyGeminiDir(),
        apiKeyProfile: Boolean(profiles.apiOf("agy", opts.profile ?? DEFAULT_PROFILE)),
      }),
    } : {}),
    noteProfile: (session, profile, agent = "claude-code") => { const a = PROFILE_AGENTS.find((x) => x === agent); if (a) profiles.noteSession(a, session, profile); },
    sessionOf: seatSessionOf, wasOf: seatWasOf, changed: () => roomDelivery.look(),
    // The record taken back from is deleted once the member goes on (user #921): what Rewind Files… needs is kept here.
    keep: join(cfg.home, "rooms", "rewound"),
    reidentified: (agent, from, to) => { sessionTitles.reidentified(agent, from, to); federationPeer?.onSessionReidentified(agent, from, to); const a = PROFILE_AGENTS.find((x) => x === agent); if (a) profiles.noteSession(a, from, null); },
    siblings: (agent, id) => {
      if (agent === "claude-code") return recordSiblings(sessions?.locate("claude-code", id) ?? null);
      if (agent !== "codex" || !sessions) return [];
      const cwd = sessions.find("codex", id)?.cwd;
      return cwd ? sessions.list().filter((s) => s.harness === "codex" && s.cwd === cwd && s.id !== id).flatMap((s) => { const path = sessions!.locate("codex", s.id); return path ? [{ id: s.id, path }] : []; }) : [];
    },
  });
  // Those left before (user #921): cleared once, a while after the service is up (its terminals known by then).
  const cleanedMark = join(cfg.home, "rooms", "rewound", "cleared-1");
  if (terminalHost && sessions && !existsSync(cleanedMark)) {
    setTimeout(() => {
      void seatRewind!.leftovers().then((r) => {
        mkdirSync(dirname(cleanedMark), { recursive: true, mode: 0o700 });
        writeFileSync(cleanedMark, JSON.stringify({ at: Date.now(), found: r.found.length, deleted: r.deleted }), { mode: 0o600 });
      }).catch(() => { /* again next time */ });
    }, 60_000).unref();
  }
  const terminalsTaken = { done: !terminals };
  const remote = overrides.remote !== undefined ? overrides.remote : cfg.remote ? remoteRuntime({ home: cfg.home, port: cfg.remote.port, ...(cfg.remote.name ? { name: cfg.remote.name } : {}), gate: () => defaultGate() }) : null;
  // docs/mesh-v0.md: this node among the others. What it has is what its screens would show of it.
  const nodes = new Nodes({
    book: new NodeBook(join(cfg.home, NODES_DIR)), dialer: new Dialer(), store: devices, remote,
    onInboundRemoved: (id, { revoked }) => { if (revoked) pushTargets.forget(id); edge.onDeviceRevoked(id); },
    // Direct or through a relay, as the tailnet says (not in the tests, which make their own listeners).
    ...(overrides.remote === undefined ? { tailnetPaths: tailnetPaths() } : {}),
    info: () => ({
      name: remote?.name ?? macName(), kind: process.platform === "darwin" ? "mac" : "linux", version: VERSION, home: process.env.HOME ?? homedir(),
      // `dispatch`: the dispatch desk (api/dispatchDesk.ts), a session in a terminal here.
      has: [...(terminalHost ? ["dispatch", "terminals", "profiles"] : []), ...(browser ? ["browser"] : []), ...(process.platform === "darwin" && existsSync(vergeDir()) ? ["clash"] : []),
        ...(cfg.appBundle ? ["update"] : []), ...(loadMesh(cfg.home).keyboard ? ["keyboard"] : []), "files"],
    }),
  });
  nodesMade = nodes;
  edgeNodesRef = nodes;
  edge.refreshLocalIdentity();
  // Backfill explicit roles for legacy pre-v1.8 paired phones & peer nodes so users never need to re-pair (#7397).
  backfillLegacyDeviceRoles(devices, (id) => Boolean(nodes.book.byInbound(id)));
  const fedTransport = dialerTransport(nodes.dialer);
  const fedHost = new FederationHost({
    store: rooms,
    delivery: roomDelivery,
    kit: roomKit,
    book: nodes.book,
    transport: fedTransport,
    selfInfo: () => ({ name: nodes.self().name, fingerprint: nodes.self().fingerprint }),
    protected: prot,
    allowExternalAttachment: (filePath, caller) => {
      const viewer = viewerFor(fileAccess, markRemote(undefined, caller));
      if (viewer === "files-off") return false;
      return readable(filePath, viewer).ok;
    },
    changed: () => { roomDelivery.look(); modelGate?.changed(); },
  });
  federationHost = fedHost;
  let apiDepsRef: ApiDeps | null = null;
  const peerTerminalInfo = (t: import("./terminals/host.js").TerminalInfo): import("./rooms/federation.js").PeerTerminalInfo => {
    const live = seatLive(t, roomDelivery.waiterState(t.id));
    const turn = terminalHost?.lastTurn?.(t.id) ?? null;
    const failed = t.status !== "working" && t.status !== "exited" && turn && !turn.ok && !turn.retrying && turn.at >= t.statusSince - 5_000
      ? { at: turn.at, line: turn.line.slice(0, 300), session: turn.session ?? null }
      : null;
    const asks = t.choices && !t.choices.own && t.status !== "exited"
      ? { title: t.choices.title, options: t.choices.options.map((o) => o.label), selected: t.choices.selected, trust: trustYes(t) !== null }
      : null;
    return {
      agent: t.harness,
      state: live?.state ?? "exited",
      sessionId: t.agentSessionId ?? null,
      resumedFrom: t.resumedFrom ?? null,
      forked: t.forked,
      ...(t.attachedBg || t.startingRecover ? { attachedBg: true } : {}),
      compacting: t.status === "working" && t.activity?.tool === "Compact",
      failed,
      retrying: t.retry ?? null,
      asks,
      sayBlocked: live?.sayBlocked ?? null,
      card: live?.card ?? null,
    };
  };
  const fedPeer = new FederationPeer({
    home: cfg.home,
    book: nodes.book,
    transport: fedTransport,
    arbiter: fedArbiter,
    protected: prot,
    terminalInfo: (id) => {
      const t = terminalHost?.get(id);
      return t ? peerTerminalInfo(t) : null;
    },
    listTerminals: () => (terminalHost?.list() ?? []).map((t) => ({ id: t.id, ...peerTerminalInfo(t) })),
    activeOwnerOf: (id) => roomDelivery.turnOwnerOf(id),
    onHandoff: (id, bindingKey) => roomDelivery.markRemoteTurn(id, bindingKey),
    terminalScreen: (id) => {
      const t = terminalHost?.get(id);
      if (!t || !terminalHost) return null;
      return { ...terminalHost.screen(id), status: t.status };
    },
    terminalBrowser: (id) => (apiDepsRef ? terminalBrowserTabs(apiDepsRef, id) : null),
    handoffToTerminal: async (id, text, mode) => {
      if (!terminalHost) return false;
      if (terminalHost.get(id)?.acp) {
        return mode === "poke" ? roomDelivery.pokeWaiter(id, text) : roomDelivery.wakeWaiter(id, text);
      }
      if (mode === "poke") return (await terminalHost.poke(id, text)).given;
      return terminalHost.say(id, text);
    },
  });
  federationPeer = fedPeer;
  let fedTicks = 0;
  const roomFedTick = setInterval(() => {
    fedTicks++;
    fedHost.scheduleAll();
    for (const b of fedPeer.listBindings()) void fedPeer.pumpInbox(b.key);
    if (fedPeer.hasActiveBindings() || fedTicks % 6 === 1) void fedPeer.reconcileAllHosts();
  }, 5_000);
  roomFedTick.unref();
  const apiDeps: ApiDeps = { terminalsTaken, acp: acpAgents, seatRewind, rooms, roomKit, dispatchDesk, roomDelivery, roomPolicy, roomSettings, terminalSettings, roomFederation: { host: fedHost, peer: fedPeer, nodes }, edge: { engine: edge, tunnels: edgeTunnels, devices, nodeBook: nodes.book, terminalEdge: { tools: edgeTools, verifyTerminal: (id, token) => { if (!terminalHost) return null; try { terminalHost.profileOf(id, token); const info = terminalHost.get(id); if (info === null || info.status === "exited") return null; return `${resolveTerminalSessionEpoch(id)}:${info.createdAt}`; } catch { return null; } } }, ...(overrides.sseHeartbeatMs ? { sseHeartbeatMs: overrides.sseHeartbeatMs } : {}) }, onTerminalClientActivity: noteTerminalClientActivity, onTerminalRemoved: (id) => { terminalClients.delete(id); edgeTerminalEpochs.delete(id); edge.cancelJobsForTerminal(id); }, roomsChanged: () => { roomDelivery.look(); modelGate?.changed(); }, ...(vault && modelGate ? { redaction: { store: vault, gate: modelGate } } : {}), ...(passwords ? { passwords } : {}), push: { settings: pushSettings, targets: pushTargets, deviceName: (id: string) => { const d = devices.getDevice(id); return d && d.revokedAt === null ? d.name : null; } }, ...(vaultKeys ? { seal: (value: string, use?: string) => sealValue(vaultKeys[0]!, value, use), unseal: (token: string, use: string) => openValue(vaultKeys, token, use) } : {}), callLocal: (method, path, body) => roomAsk ? roomAsk(method, path, body) : Promise.resolve({ status: 503, body: { error: "the service is not ready" } }), ...(cfg.forgetLogins ? { forgetClaudeLogin: (dir: string | null) => forgetClaudeLogin(dir, join(process.env.HOME ?? homedir(), ".claude")) } : {}), addons: new Addons({ binaries: agentBinaries }), profileHealth, sessionFolders, liveElsewhere: () => nodesMade?.lives() ?? [], nodeName: () => nodesMade?.self().name ?? macName(), remoteKeyboard: () => loadMesh(cfg.home).keyboard, fileAccess, exits, profiles, sessionKeys, apiKeys, ...(profileBrowsers ? { profileBrowsers } : {}), clash, ...(browser ? { browser } : {}), ...(engineKit ? { engineKit } : {}), ...(sessions ? { sessions } : {}), ...(terminals ? { terminals } : {}), ...(agentBinaries.codex ? { codexHandoff: (req: { readonly threadId: string; readonly cwd: string; readonly codexHome: string }) => prepareCodexChatGPTHandoff({ binary: agentBinaries.codex!, threadId: req.threadId, cwd: req.cwd, codexHome: req.codexHome || dirname(sessionSources.codexSessions) }) } : {}), targets, cwdRules: defaultCwdRules(process.env, cfg.home), home: cfg.home, ...(cfg.appBundle ? { appBundle: cfg.appBundle } : {}), uploads, version: VERSION, ...(overrides.sseHeartbeatMs ? { sseHeartbeatMs: overrides.sseHeartbeatMs } : {}) };
  apiDepsRef = apiDeps;
  const api = createApp(apiDeps);
  // What is pushed: this node's own card and notifications, as a paired phone's GET /live has them.
  const pusher = new Pusher({
    settings: pushSettings, targets: pushTargets, rooms, mac: () => nodesMade?.self().fingerprint ?? null,
    snapshot: () => liveSnapshot(
      terminalHost ?? undefined,
      Date.now(),
      rooms,
      (t) => roomDelivery.turnByRoom(t),
      (t, room) => roomDelivery.workingFor(t, room),
      (t) => roomDelivery.turnRoomOf(t),
      (_roomId, s) => {
        if (!s.remote) return false;
        const live = fedHost.remoteLive(s as import("./rooms/store.js").Seat & { readonly remote: NonNullable<import("./rooms/store.js").Seat["remote"]> });
        return live.state === "busy" && !live.elsewhere;
      },
    ),
  });
  pusher.start();
  // The Kit's organizing tools ask this API itself, as this Mac's own screens would.
  roomAsk = async (method, path, body) => {
    const res = await api.request(path, { method, ...(body === undefined ? {} : { headers: { "content-type": "application/json" }, body: JSON.stringify(body) }) });
    return { status: res.status, body: await res.json().catch(() => null) };
  };
  // The dispatch, while it is on, is kept running (resumed when it ended).
  if (terminalHost) dispatchDesk.watch();
  const fileScopes = { get: (id: string) => scopeOf(cfg.home, id), set: (id: string, scope: Parameters<typeof setScope>[2]) => setScope(cfg.home, id, scope) };
  const app = mountNodes(mountRemoteAdmin(new Hono().route("/", api), { store: devices, remote, onRevoke: (id) => { nodes.inboundGone(id); pushTargets.forget(id); edge.onDeviceRevoked(id); }, fileScopes }), { nodes, home: cfg.home });
  return { app, api, remote, nodes, devices, targets, clash, clashPhone, terminals: terminalHost, terminalsTaken, modelGate, edge, edgeTunnels, leftovers, sessions: sessions ?? null, browser: browser?.host ?? null, setLocalPort: (port) => { localPort = port; }, deviceGone: (id) => { pushTargets.forget(id); edge.onDeviceRevoked(id); },
    stopBrowser: async () => { await Promise.all([profileBrowsers?.stop(), browser?.shutdown()]); },
    close: () => { clearInterval(roomLooks); clearInterval(roomEnds); clearInterval(roomFedTick); fedHost.close(); edgeTunnels.stop(); edge.stop(); modelGate?.stop(); dispatchDesk.close(); sessionTitles.flush(); nodes.close(); thumbnails.close(); leftovers?.stop(); terminalHost?.closeAll(); void profileBrowsers?.stop(); void exits.stop(); void browser?.shutdown(); pusher.stop(); devices.close(); pushTargets.close(); } };
}

/** The port a proxy's address names, or undefined. */
function portOf(address: string): number | undefined {
  try { const url = new URL(address); return url.port ? Number(url.port) : url.protocol === "https:" ? 443 : 80; } catch { return undefined; }
}

/** The sessions the old Dispatch's executors made (its `thread_events`, kept in `agentswitch.db` since before it was
 *  removed on 2026-11-25): OpenCode's are in the user's own store, and are not the user's. None where it never ran. */
export function oldDispatchSessionIds(dbPath: string): Set<string> {
  const ids = new Set<string>();
  try {
    const db = new DatabaseSync(dbPath, { readOnly: true });
    try {
      for (const row of db.prepare("SELECT payload FROM thread_events WHERE type = 'session'").all() as { payload: string }[]) {
        try { const id = (JSON.parse(row.payload) as { sessionId?: unknown }).sessionId; if (typeof id === "string" && id) ids.add(id); } catch { /* not a session's */ }
      }
    } finally { db.close(); }
  } catch { /* no such table: the old Dispatch never ran here */ }
  return ids;
}

/** A promise's result, or undefined once `ms` passed. */
function withTimeout<T>(p: Promise<T>, ms: number): Promise<T | undefined> {
  return Promise.race([p, new Promise<undefined>((r) => { setTimeout(() => r(undefined), ms).unref(); })]);
}

/** Start-up: ask what the agents offer where that is on (the catalog takes new ids, the terminals' model menus
 *  what each agent offers, kept fresh from then on), then listen. */
export async function serve(cfg: DaemonConfig): Promise<{ daemon: Daemon; close: () => void; stop: () => Promise<void> }> {
  const yaml = loadTargets(cfg.targetsPath);
  const grokBinary = cfg.terminals ? terminalBinaries(yaml, cfg.opencodeBinary).grok : undefined;
  const agyBinary = cfg.terminals ? terminalBinaries(yaml, cfg.opencodeBinary).agy : undefined;
  if (agyBinary) ensureAgyHooks(agyGeminiDir(), QUICK_HOOK_TIMEOUT_S);
  const modelOffers = cfg.modelOffers ? new ModelOffers({ codexBinary: codexBinary(yaml), ...withClaude(claudeBinary()), ...(grokBinary ? { grokBinary, grokHome: grokHome() } : {}),
    ...(agyBinary ? { agyBinary, agyHome: agyHome(), agyGeminiDir: process.env[AGY_HOME_VAR]?.trim() || null } : {}) }) : undefined;
  const targets = modelOffers ? mergeLogged(yaml, await modelOffers.refresh()) : yaml;
  const stopOffers = modelOffers?.start();
  // OpenCode's variants (its models' thinking levels) for the terminals' menus, asked of a server of its own each time.
  const opencode = modelOffers ? terminalBinaries(yaml, cfg.opencodeBinary).opencode : undefined;
  if (modelOffers && opencode) modelOffers.watchOpenCode(() => readOpenCodeVariants({ binary: opencode, home: join(cfg.home, "opencode-exec") }));
  // Codex names a picture by where its file was: the running service keeps copies, which outlive the file
  // (docs/simple-view-v0.md §4). Under the home; nothing from a folder no agent may read. Here and not in buildDaemon:
  // a daemon built by a test copies no one's pictures.
  const pictures = cfg.watchSessions
    ? new KeptPictures(join(cfg.home, "sessions", "pictures"), { root: cfg.home, closed: defaultProtected({ ...process.env, AGENTSWITCH_HOME: cfg.home }).readDenied ?? [] })
    : undefined;
  const daemon = buildDaemon(cfg, { targets, ...(modelOffers ? { modelOffers } : {}),
    ...(pictures ? { sessionSources: { ...defaultSessionSources(cfg.home), pictures } } : {}) });
  const remote: RemoteListener | undefined = daemon.remote
    ? await startRemote(daemon, daemon.remote).catch((err: Error) => { daemon.close(); throw err; })
    : undefined;
  // docs/clash-v0.md §12: phones' Clash and Stash take the subscription here. A port that is taken is said on the
  // page, not a reason not to start.
  let phone: PhoneListener | null = null;
  const phonePort = cfg.clashPhonePort;
  const addresses = async () => {
    const found = await (daemon.remote?.addresses ?? discoverAddresses)().catch(() => ({ lan: [] as string[], tailnet: [] as string[] }));
    daemon.clashPhone.reach = { ...daemon.clashPhone.reach, lan: found.lan, tailnet: found.tailnet };
  };
  const phoneListen = async (on: boolean) => {
    if (!phonePort) return;
    if (!on) { await phone?.close(); phone = null; daemon.clashPhone.reach = { ...daemon.clashPhone.reach, port: null, problem: null }; return; }
    if (phone) return;
    try {
      phone = await listenPhone(daemon.clash, phonePort, { allowSource: isAllowedSource });
      daemon.clashPhone.reach = { ...daemon.clashPhone.reach, port: phone.port, problem: null };
      console.error(`agentswitchd clash subscription for phones on http://*:${phone.port}${PHONE_PATH}`);
    } catch (err) {
      const code = (err as NodeJS.ErrnoException).code;
      daemon.clashPhone.reach = { ...daemon.clashPhone.reach, port: null, problem: code === "EADDRINUSE" ? `端口 ${phonePort} 已被占用` : (err as Error).message };
      console.error(`clash subscription for phones on port ${phonePort}: ${(err as Error).message}`);
    }
  };
  daemon.clashPhone.changed = phoneListen;
  if (phonePort) { await addresses(); await phoneListen(daemon.clash.phoneOn()); }
  const addressTimer = phonePort ? setInterval(() => { void addresses(); }, PHONE_ADDRESSES_MS) : null;
  addressTimer?.unref();
  // Every local caller shows the token (api/localAuth.ts); made on first start, read by the Mac app and the CLI.
  const auth = new LocalAuth(ensureLocalToken(cfg.home));
  const server = listenLocal(daemon, cfg.port, (info) => {
    daemon.setLocalPort(info.port);
    // Terminals the last daemon left to their holders (docs/terminal-v0.md §10): their hooks reach this port. A daemon
    // that holds none ends them: a terminal nobody takes up is not left running on its own.
    const taken: Promise<unknown> = daemon.terminals && !daemon.terminals.holds
      ? endLeftHeld(join(cfg.home, "terminals")).then((n: number) => { if (n) console.error(`terminals: ${n} left held by the last daemon, ended`); })
      : daemon.terminals?.restore().then((n) => { if (n) console.error(`terminals: ${n} taken up again from their holders`); }, (err: Error) => console.error(`terminals: restore: ${err.message}`)) ?? Promise.resolve();
    // What the last daemon's terminals left running is looked for once this daemon's own terminals are all known
    // (docs/terminal-v0.md §11): a held terminal taken up again has left nothing.
    void taken.finally(() => {
      daemon.terminalsTaken.done = true;
      if (daemon.terminals) daemon.modelGate?.keepOnly(new Set(daemon.terminals.list().map((t) => t.id)));
      daemon.leftovers?.start();
      // Folders of terminals no daemon has any more (stateFiles.ts), once this daemon's own are all known.
      if (daemon.terminals) {
        const live = new Set(daemon.terminals.list().map((t) => t.id));
        const swept = sweepTerminalFiles(join(cfg.home, "terminals"), live);
        if (swept) console.error(`terminals: removed ${swept} folders of terminals that ended`);
        const sessions = daemon.sessions;
        const claims = new AttachmentClaims(cfg.home), attached = join(tmpdir(), "agentswitch-attach");
        sweepAttachments(attached, live, {
          owns: (folder) => claims.owns(folder),
          held: (id) => heldTerminal(join(cfg.home, "terminals"), id),
          ...(sessions ? { keep: (folder: string) => sessions.keepPicturesIn(folder) } : {}),
        });
        claims.prune(attached);
      }
    });
    console.error(`agentswitchd ${VERSION} listening on http://127.0.0.1:${info.port}  home=${cfg.home}`);
  }, auth);
  // Clash Integration's subscription, fetched again when its interval has passed (docs/clash-v0.md §7.1).
  const clashTimer = setInterval(() => { void daemon.clash.tick(); }, CLASH_TICK_MS);
  clashTimer.unref();
  // The pictures Codex's records name, copied while their files are there, whether or not a screen reads the list.
  const keepPictures = () => { try { daemon.sessions?.keepPictures(); } catch { /* the next round */ } };
  const picturesFirst = setTimeout(keepPictures, PICTURES_FIRST_MS);
  picturesFirst.unref();
  const picturesTimer = setInterval(keepPictures, PICTURES_EVERY_MS);
  picturesTimer.unref();
  const close = () => { if (addressTimer) clearInterval(addressTimer); void phone?.close(); clearInterval(clashTimer); clearTimeout(picturesFirst); clearInterval(picturesTimer); stopOffers?.(); server.close(); void remote?.close(); daemon.close(); };
  // A signal: Chrome is let quit on its own first (a killed one leaves its code-sign clone behind), then the rest.
  return { daemon, close, stop: async () => { await daemon.stopBrowser().catch(() => undefined); close(); } };
}

/** The 127.0.0.1 listener (web UI, CLI, Mac app): the local app behind the browser guard (api/localGuard.ts: Host,
 *  Origin, JSON bodies) and, when given, the local token (api/localAuth.ts). The remote listener forwards into
 *  `daemon.api` in process and never passes either. */
export function listenLocal(daemon: Pick<Daemon, "app"> & Partial<Pick<Daemon, "edgeTunnels">>, port: number, onListening?: (info: AddressInfo) => void, auth?: LocalAuth): ServerType {
  const server = listen({ fetch: guardLocal((request, env) => auth?.check(request) ?? daemon.app.fetch(request, env)), hostname: "127.0.0.1", port }, onListening);
  // Enforce 5s HTTP request-header guard on loopback listener (Edge v1b §1.4 #6, #7946 D3)
  if ("headersTimeout" in server) {
    (server as { headersTimeout: number }).headersTimeout = DEFAULT_LOCAL_HANDSHAKE_TIMEOUT_MS;
  }
  // Zero-port Edge v1b local stream upgrade (`/terminals/edge/tunnel-stream`): runs on the existing 127.0.0.1 server
  // with explicit loopback, Origin rejection, and live terminal hook-token ownership verification.
  server.on("upgrade", (req, socket, head) => {
    if (daemon.edgeTunnels) {
      daemon.edgeTunnels.handleLocalStreamUpgrade(req, socket, head);
      return;
    }
    try { socket.end("HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"); } catch { /* ignore */ }
    try { socket.destroy(); } catch { /* ignore */ }
  });
  return server;
}

/** app-v0 §2: the HTTPS listener for paired phones, before the local one, so a taken port fails start-up cleanly. */
export async function startRemote(daemon: Pick<Daemon, "api" | "devices"> & Partial<Pick<Daemon, "deviceGone" | "edgeTunnels">> & { readonly nodes?: Nodes }, remote: RemoteRuntime, host?: string): Promise<RemoteListener> {
  const app = createRemoteApp({ store: daemon.devices, pairing: remote.pairing, presence: remote.presence, gateKey: remote.gateKey, addresses: remote.addresses, local: daemon.api, ...(daemon.nodes ? { nodes: daemon.nodes } : {}), ...(daemon.deviceGone ? { onGone: (id: string) => daemon.deviceGone!(id) } : {}) });
  try {
    const listener = await listenRemote({
      fetch: app.fetch,
      tls: remote.tls,
      port: remote.port,
      ...(host ? { host } : {}),
      ...(daemon.edgeTunnels ? { onUpgrade: (req, socket, head) => daemon.edgeTunnels!.handleRemoteWsUpgrade(req, socket, head) } : {}),
    });
    console.error(`agentswitchd remote listening on https://*:${listener.port}  fingerprint=${remote.tls.fingerprint} name="${remote.name}"`);
    return listener;
  } catch (err) {
    throw new Error(`remote listener on port ${remote.port}: ${(err as Error).message}`);
  }
}

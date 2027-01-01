/** Profiles (docs/profiles-v0.md): several sign-ins per agent, each a home folder of its own that the agent is started
 *  with (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`), so the Mac's own `~/.claude` and `~/.codex` are never rewritten and the
 *  agents' own apps and other terminals are untouched. Every agent has `Default` — the Mac's own, with no folder here —
 *  and a current profile that new terminals start under. Claude Code first (step 2); Codex has the ones that pay by a
 *  key (§3.6) and, since 2026-10-20, the ones that sign in with a ChatGPT account (§6.2); Grok's sign in with an xAI
 *  account, each in a folder of its own (`GROK_HOME`, §6.3); OpenCode and pi have `Default` alone for now;
 *  Antigravity has one sign-in, in the keychain, whatever its folder: its `Default`, and besides it only profiles that
 *  pay by a Gemini API key (§6.4, 2026-11-27), which run in the Mac's own folder (docs/profiles-v0.md).
 *
 *  New Claude profiles created through the API use private configuration and history; project folders remain user-selected. Skills are
 *  explicit read-only copies. Existing profiles retain their legacy links; Codex still uses its existing sharing
 *  rules. No account identity is copied into a new profile. See docs/profiles-v0.md for the isolation boundary. */

import type { AddonPlace } from "./addons.js";
import type { Wire } from "../core/wire.js";
import { moveCodexSession } from "./context.js";
import { DEFAULT_DIRECT, directRule } from "../util/directRules.js";
import { changeClaudeCopies, claudeCopyOptions, claudeCopyState, prepareClaudeCopies, type ClaudeCopies, type ClaudeCopyList } from "./claudeCopies.js";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { chmodSync, cpSync, existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, renameSync, rmdirSync, rmSync, statSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

export const PROFILE_AGENTS = ["claude-code", "codex", "opencode", "pi", "grok", "agy"] as const;
export type ProfileAgent = (typeof PROFILE_AGENTS)[number];
export type ProfileKind = "subscription" | "api";
export const DEFAULT_PROFILE = "default";
/** A profile's own proxy (§4): where what runs under it leaves this Mac. The password is a ciphertext of the gate's. */
export type ProfileProxy = { readonly server: string; readonly username?: string | undefined; readonly password?: string | undefined };
/** How a profile that pays by a key reaches its model (§3.6): the key, a ciphertext of the gate's sealed for the
 *  address it is sent to; that address when it is not the vendor's own; the model it starts on when none is chosen. */
/** `models`: what the address listed for the key when it was last asked (user #839) — the new terminal's model menu
 *  under this profile, and the model catalog its Codex is started with (terminals/codexCatalog.ts). Names only. */
export type ProfileApi = { readonly key: string; readonly baseUrl?: string | undefined; readonly model?: string | undefined; readonly models?: readonly string[] | undefined; readonly wire?: Wire | undefined };
/** The agents that can speak any of them (§3.6.3): their key profiles say which, `chat` when they do not. The others
 *  speak one alone (Claude Code Messages, Codex Responses, Antigravity Gemini's). They also have no model of their own
 *  at another address, so theirs name one. */
export const WIRE_AGENTS: ReadonlySet<ProfileAgent> = new Set(["opencode", "pi", "grok"]);
/** The vendor's own address for each agent that can pay by a key: where a key goes when the profile names no other. */
export const API_HOME: Partial<Record<ProfileAgent, string>> = { "claude-code": "https://api.anthropic.com", codex: "https://api.openai.com/v1", agy: "https://generativelanguage.googleapis.com", grok: "https://api.x.ai/v1" };
/** The ways a profile of each agent can sign in (absent: `Default` alone). A Codex account profile has a home folder of
 *  its own (§6.2); one that pays by a key needs none. A Grok profile has a folder of its own either way (§6.3). OpenCode
 *  and pi pay by a key and run in the Mac's own folder (§3.6.3). An Antigravity profile pays by a key and nothing else: a second Google
 *  account cannot be signed in beside the first (§6.4). */
export const PROFILE_KINDS: Partial<Record<ProfileAgent, readonly ProfileKind[]>> = { "claude-code": ["subscription", "api"], codex: ["subscription", "api"], grok: ["subscription", "api"], agy: ["api"], opencode: ["api"], pi: ["api"] };
/** The agents whose `Default` can be given an address and a key too (§3.6.4), for the terminals AgentSwitch starts.
 *  Not Grok: it takes an address from its own folder's files alone, and `Default`'s is the user's. */
export const DEFAULT_KEY_AGENTS: ReadonlySet<ProfileAgent> = new Set(["claude-code", "codex", "opencode", "pi", "agy"]);
const API_MODEL = /^[\w.:/@[\]-]{1,120}$/;

/** An address a key is sent to, as kept: http(s), no account in it, no query, no trailing slash. Null: not one. */
export function apiAddress(said: string): string | null {
  let url: URL;
  try { url = new URL(said.trim()); } catch { return null; }
  if ((url.protocol !== "https:" && url.protocol !== "http:") || url.username || url.password || url.search || url.hash || said.length > 300) return null;
  return `${url.origin}${url.pathname.replace(/\/+$/, "")}`;
}

/** The site a profile's key is sealed for: the origin of where it is sent. */
export function apiSite(agent: ProfileAgent, baseUrl: string | undefined): string {
  return `${new URL(baseUrl ?? API_HOME[agent] ?? "https://invalid.invalid").origin}/`;
}

/** Where a profile's proxy let traffic out when it was last checked. */
export type ProfileExit = { readonly ip: string; readonly place: string | null; readonly timezone: string | null; readonly checkedAt: number };
/** The colours a profile can have (§3.2), by name; the screens know what each looks like. None of them is a colour
 *  the screens use for a state (waiting, working, failed, done, the signal). */
export const PROFILE_COLORS = ["violet", "sand", "mint", "orchid", "olive", "slate"] as const;
export type ProfileColor = (typeof PROFILE_COLORS)[number];
export type Profile = { readonly id: string; readonly name: string; readonly kind: ProfileKind; readonly createdAt: number;
  readonly isolated?: true;
  readonly workspace?: string;
  /** Its colour: the dot its terminals are marked with. `Default` has none. */
  readonly color?: ProfileColor;
  /** Who is signed in, as the agent's own files say (absent: nobody yet, or the agent does not say). */
  readonly account?: string;
  /** Its proxy as the screens are told of it (`sealed`: it has a password, never shown); absent: this Mac's own way out. */
  readonly proxy?: { readonly server: string; readonly username?: string; readonly sealed: boolean };
  readonly exit?: ProfileExit;
  /** One that pays by a key (§3.6): where the key is sent when not the vendor's own, the model it starts on. The key
   *  itself is never told. */
  readonly api?: { readonly baseUrl?: string; readonly model?: string; readonly wire?: Wire };
  /** It has a claude.ai session key kept for its own browser (§3.4); the key itself is never told. */
  readonly sessionKey?: true;
  /** The device Claude Code says it is under this profile (§3.5): the `userID` of its own file; absent till it has run. */
  readonly device?: string;
  /** Claude Code's telemetry is off under it (§3.7: `DISABLE_TELEMETRY`); absent: on, as Claude Code has it. */
  readonly telemetry?: false;
  /** What its browser and terminals reach straight, past its proxy (§4.3): its own rules, else `DEFAULT_DIRECT`. */
  readonly direct?: readonly string[] };
export type AgentProfiles = { readonly current: string; readonly profiles: readonly Profile[]; /** More than `Default` can be made for this agent. */ readonly creatable: boolean;
  /** The ways a new profile of this agent can sign in; empty where none can be made. */ readonly kinds: readonly ProfileKind[];
  /** `Default` can be given an address and a key (`PUT /profiles/:agent/default/api`); absent: it cannot. */ readonly defaultKey?: true };

type Stored = { current?: string; profiles?: { id: string; name: string; kind: ProfileKind; createdAt: number; color?: ProfileColor; proxy?: ProfileProxy; exit?: ProfileExit; api?: ProfileApi;
  isolated?: true;
  /** A claude.ai session key, a ciphertext of the gate's (§3.4), and whether the browser has yet to be given it. */
  sessionKey?: string; sessionKeyDue?: boolean;
  /** `false`: Claude Code's telemetry is off under it (§3.7). */
  telemetry?: false;
  /** Its `Direct` rules (§4.3) as set; absent: `DEFAULT_DIRECT`. */
  direct?: string[] }[] };
type File = { agents?: Partial<Record<ProfileAgent, Stored>> };

export class ProfileError extends Error {
  constructor(readonly code: "invalid" | "not_found" | "conflict", message: string) { super(message); }
}

/** What of the Mac's own Claude Code folder a profile shares by a link: the user's own set-up, and the sessions with
 *  what goes with them (docs/profiles-v0.md §2). The session folders are made in the Mac's own when missing. */
const CLAUDE_LINKED = ["CLAUDE.md", "skills", "commands", "agents", "plugins", "keybindings.json", "output-styles", "settings.json"] as const;
const CLAUDE_SESSIONS = ["projects", "file-history", "todos", "plans"] as const;
/** What of the Mac's `.claude.json` names no account or device: carried into a new profile once. */
const CLAUDE_CARRIED = ["theme", "editorMode", "hasCompletedOnboarding", "lastOnboardingVersion", "autoUpdates", "verbose", "preferredNotifChannel", "mcpServers"] as const;
const CLAUDE_PROJECT_CARRIED = ["hasTrustDialogAccepted", "hasCompletedProjectOnboarding", "allowedTools", "mcpServers", "enabledMcpjsonServers", "disabledMcpjsonServers"] as const;
/** The same for Codex (docs/profiles-v0.md §6.1–6.2): the user's own set-up — `config.toml` too, which holds no account
 *  (Codex writes through the link: the hooks' trust, a trusted folder, a model chosen land in the Mac's own) — and the
 *  sessions, which Codex finds under a linked `sessions/` both ways. What stays the profile's own: `auth.json`,
 *  `installation_id`, the databases, the caches — and, linked like the sessions, the threads' writer locks (below). */
const CODEX_LINKED = ["config.toml", "AGENTS.md", "AGENTS.override.md", "skills", "rules", "prompts", "plugins"] as const;
const CODEX_SESSIONS = ["sessions", "archived_sessions"] as const;
/** Codex's lock on a thread being written (`thread-writer-locks/<thread>.lock`, 0.169 on: a second Codex that opens the
 *  thread only reads it, "Close it there and press R to continue here"). It holds only within one Codex home, so a
 *  profile linked to the Mac's sessions shares the Mac's folder of locks too: a thread open in the Mac's own Codex, or
 *  in ChatGPT's app, is not written from a profile at the same time, which would mix the two into one record (user
 *  #3465, 2026-12-16). An isolated profile keeps its own, with its own sessions. */
const CODEX_LOCKS = "thread-writer-locks";
/** What a Codex profile with a folder all its own (isolated, 2026-11-22) may be given a copy of when it is made: the
 *  Mac's own settings, instructions and what was added to it. Never its sign-in, its sessions or its state. */
export const CODEX_COPYABLE = ["config.toml", "AGENTS.md", "skills", "rules", "prompts", "plugins"] as const;
export type CodexCopy = (typeof CODEX_COPYABLE)[number];
const MAX_PROFILES = 24;
const DEVICE = /^[0-9a-f]{16,128}$/;
/** How many conversations' profiles are remembered for one agent (§3.3); the oldest go first. */
const MAX_SESSIONS = 4000;
type SessionNotes = Record<string, Record<string, { p: string; at: number }>>;

export type ProfileStoreOptions = {
  /** `$AGENTSWITCH_HOME`. */ readonly home: string; readonly userHome?: string; readonly now?: () => number;
  /** Tests: the pids that have any of these files open (lsof); null when that could not be told. */
  readonly holders?: (files: readonly string[]) => number[] | null;
};

/** The pids that have any of `files` open, by lsof (which exits 1 when some are not open, printing the ones that are);
 *  null when it could not be asked. */
function lsofHolders(files: readonly string[]): number[] | null {
  if (!files.length) return [];
  const pids = (out: unknown) => String(out ?? "").split("\n").map(Number).filter((n) => Number.isInteger(n) && n > 0);
  try {
    return pids(execFileSync("lsof", ["-t", "--", ...files], { encoding: "utf8", timeout: 3000, stdio: ["ignore", "pipe", "ignore"] }));
  } catch (err) {
    const e = err as { status?: number | null; stdout?: unknown };
    return e.status === 1 ? pids(e.stdout) : null;
  }
}

export class ProfileStore {
  private readonly dir: string;
  private readonly file: string;
  /** Which profile each conversation last ran under (§3.3): `profiles/sessions.json`, AgentSwitch's own note — nothing
   *  is written into the agent's own files (a conversation stays what its own CLI made). */
  private readonly sessionsFile: string;
  private sessions: SessionNotes | null = null;
  private readonly holders: (files: readonly string[]) => number[] | null;
  private readonly userHome: string;
  private readonly now: () => number;

  constructor(o: ProfileStoreOptions) {
    this.dir = join(o.home, "profiles");
    this.file = join(this.dir, "profiles.json");
    this.sessionsFile = join(this.dir, "sessions.json");
    this.userHome = o.userHome ?? homedir();
    this.now = o.now ?? Date.now;
    this.holders = o.holders ?? lsofHolders;
  }

  /** Every agent's profiles, `Default` first. */
  all(): Record<ProfileAgent, AgentProfiles> {
    const file = this.read();
    return Object.fromEntries(PROFILE_AGENTS.map((agent) => [agent, this.of(agent, file)])) as Record<ProfileAgent, AgentProfiles>;
  }

  /** A conversation of `agent` runs under `profile` now (null or `Default`: the Mac's own). Only what is not the
   *  Mac's own is written down; one that went back to the Mac's own is forgotten. */
  noteSession(agent: ProfileAgent, sessionId: string, profile: string | null): void {
    if (!sessionId || sessionId.length > 200) return;
    const notes = this.sessionNotes(), mine = (notes[agent] ??= {});
    const id = profile && profile !== DEFAULT_PROFILE ? profile : null;
    if ((mine[sessionId]?.p ?? null) === id) return;
    if (id) mine[sessionId] = { p: id, at: this.now() }; else delete mine[sessionId];
    const kept = Object.entries(mine);
    if (kept.length > MAX_SESSIONS) notes[agent] = Object.fromEntries(kept.sort((a, b) => b[1].at - a[1].at).slice(0, MAX_SESSIONS));
    mkdirSync(this.dir, { recursive: true, mode: 0o700 });
    const tmp = `${this.sessionsFile}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(notes), { mode: 0o600 });
    renameSync(tmp, this.sessionsFile);
  }

  /** The profile a conversation of `agent` last ran under, when it is one that is still there; null: the Mac's own
   *  (it ran there, was started outside AgentSwitch, or its profile has since been removed). */
  sessionProfile(agent: ProfileAgent, sessionId: string): string | null {
    return this.sessionProfiles(agent).get(sessionId) ?? null;
  }

  /** The same for every conversation of `agent` that has one (the conversations' list). */
  sessionProfiles(agent: ProfileAgent): ReadonlyMap<string, string> {
    const mine = this.sessionNotes()[agent];
    if (!mine) return new Map();
    const there = new Set((this.read().agents?.[agent]?.profiles ?? []).map((p) => p.id));
    return new Map(Object.entries(mine).flatMap(([id, note]) => (there.has(note.p) ? [[id, note.p] as const] : [])));
  }

  private sessionNotes(): SessionNotes {
    if (this.sessions) return this.sessions;
    try { const parsed = JSON.parse(readFileSync(this.sessionsFile, "utf8")) as SessionNotes; this.sessions = parsed && typeof parsed === "object" ? parsed : {}; } catch { this.sessions = {}; }
    return this.sessions;
  }

  /** The profile last chosen for a new terminal of `agent`: what the next new terminal is offered first (§3.3). */
  current(agent: ProfileAgent): string { return this.of(agent, this.read()).current; }

  /** `id` is a profile of `agent` other than `Default`. */
  has(agent: ProfileAgent, id: string): boolean {
    return id !== DEFAULT_PROFILE && (this.read().agents?.[agent]?.profiles?.some((p) => p.id === id) ?? false);
  }

  /** How `id` reaches its model, whole (the key a ciphertext); null: it signs in with an account, or is not there. */
  apiOf(agent: ProfileAgent, id: string): ProfileApi | null {
    return this.read().agents?.[agent]?.profiles?.find((p) => p.id === id)?.api ?? null;
  }

  /** `id`'s key, address and model from now on. Only a profile that pays by a key has them. */
  setApi(agent: ProfileAgent, id: string, api: ProfileApi, seen?: number): void {
    const checked = checkedApi(agent, api);
    if (seen !== undefined && seen !== this.apiRev(agent, id)) throw new ProfileError("conflict", "这个配置的 key 或地址刚刚被改过，这次没有保存，请重新打开再改。");
    this.takesKey(agent, id);
    if (id === DEFAULT_PROFILE) this.keepDefault(agent);
    this.change(agent, id, (p) => ({ ...p, kind: "api", api: checked }));
    this.bumpApi(agent, id);
  }

  /** Throws where `id` cannot be given a key: asked before one is opened or sent anywhere (review #4724). */
  takesKey(agent: ProfileAgent, id: string): void {
    if (id === DEFAULT_PROFILE) { if (!DEFAULT_KEY_AGENTS.has(agent)) throw new ProfileError("invalid", "Grok 的 Default 不能用 API key，请新建一个配置。"); return; }
    const kind = this.kindOf(agent, id);
    if (!kind) throw new ProfileError("not_found", "no such profile");
    if (kind !== "api") throw new ProfileError("invalid", "this profile signs in with an account");
  }

  /** The models its address listed, kept with it; the address where the list came from. Not a change of how it pays:
   *  one being saved meanwhile stands. */
  noteModels(agent: ProfileAgent, id: string, baseUrl: string | undefined, models: readonly string[], seen: number): void {
    const kept = this.apiOf(agent, id);
    if (!kept || seen !== this.apiRev(agent, id)) return;
    const checked = checkedApi(agent, { ...kept, baseUrl, models });
    this.change(agent, id, (p) => ({ ...p, api: checked }));
  }

  /** Counts each change of how `id` pays (its key, address, model; taken away): one begun before another is known by
   *  it, and is not written over it (review #4722). Of this run of the service, as the requests are. */
  private readonly apiRevs = new Map<string, number>();
  apiRev(agent: ProfileAgent, id: string): number { return this.apiRevs.get(`${agent}/${id}`) ?? 0; }
  private bumpApi(agent: ProfileAgent, id: string): void { this.apiRevs.set(`${agent}/${id}`, this.apiRev(agent, id) + 1); }

  /** `Default` back to the Mac's own sign-in: its key, address and model forgotten. */
  clearDefaultApi(agent: ProfileAgent): void {
    // Also where there is none yet: one being saved is given up with it.
    this.bumpApi(agent, DEFAULT_PROFILE);
    if (!this.apiOf(agent, DEFAULT_PROFILE)) return;
    this.change(agent, DEFAULT_PROFILE, ({ api: _was, ...p }) => ({ ...p, kind: "subscription" }));
  }

  /** The folder the agent is started with for `id`; null for `Default` (the Mac's own), for one that has none (Codex's
   *  that pay by a key, which run in the Mac's own) and for one that is not there. */
  homeOf(agent: ProfileAgent, id: string): string | null {
    if (agent === "codex" && id === DEFAULT_PROFILE && existsSync(join(this.dir, "codex", "default", "auth-file"))) return join(this.userHome, ".codex");
    if (id === DEFAULT_PROFILE || !/^[a-z0-9]{6,16}$/.test(id)) return null;
    const home = join(this.dir, agent, id, "home");
    return this.read().agents?.[agent]?.profiles?.some((p) => p.id === id) && existsSync(home) ? home : null;
  }

  /** Before an agent starts under `id`: what of the Mac's own has come since the profile was made (an `AGENTS.md`, a
   *  `config.toml`) is linked in too, unless the profile has one of its own by now. Codex's alone. */
  keepLinked(agent: ProfileAgent, id: string): void {
    if (id === DEFAULT_PROFILE) return;
    const home = this.homeOf(agent, id);
    // One with a folder all its own takes nothing of the Mac's own after it was made.
    if (home && agent === "codex" && !this.all().codex.profiles.find((p) => p.id === id)?.isolated) this.codexHome(home);
  }

  /** Who is signed in under `id` (the agent's own files say; null: nobody, or an agent that does not say). */
  accountOf(agent: ProfileAgent, id: string): string | null {
    return this.of(agent, this.read()).profiles.find((p) => p.id === id)?.account ?? null;
  }

  /** The name the screens show for `id` (null: no such profile). */
  nameOf(agent: ProfileAgent, id: string): string | null {
    return this.of(agent, this.read()).profiles.find((p) => p.id === id)?.name ?? null;
  }

  /** How `id` signs in; null for `Default` and for one that is not there. */
  kindOf(agent: ProfileAgent, id: string): ProfileKind | null {
    return this.read().agents?.[agent]?.profiles?.find((p) => p.id === id)?.kind ?? null;
  }

  /** `id`'s colour; null for `Default` and for one that is not there. */
  colorOf(agent: ProfileAgent, id: string): ProfileColor | null {
    return this.read().agents?.[agent]?.profiles?.find((p) => p.id === id)?.color ?? null;
  }

  /** Claude Code's telemetry is off under `id` (§3.7); false for `Default` and for one that is not there. */
  telemetryOff(agent: ProfileAgent, id: string): boolean {
    return this.read().agents?.[agent]?.profiles?.find((p) => p.id === id)?.telemetry === false;
  }

  /** Claude Code's telemetry under `id` from the next terminal on: on (as Claude Code has it) or off. */
  setTelemetry(agent: ProfileAgent, id: string, on: boolean): void {
    if (id === DEFAULT_PROFILE) throw new ProfileError("not_found", "no such profile");
    if (agent !== "claude-code") throw new ProfileError("invalid", "only Claude Code's telemetry can be turned off");
    this.change(agent, id, ({ telemetry: _was, ...p }) => (on ? p : { ...p, telemetry: false }));
  }

  /** `id`'s name from now on (the name a new one is held to: 1 to 40 characters, not another's). `Default` keeps its. */
  rename(agent: ProfileAgent, id: string, name: string): void {
    if (id === DEFAULT_PROFILE) throw new ProfileError("not_found", "no such profile");
    const said = name.trim().replace(/\s+/g, " ");
    if (!said || said.length > 40) throw new ProfileError("invalid", "a profile needs a name of 1 to 40 characters");
    const known = this.of(agent, this.read()).profiles;
    if (!known.some((p) => p.id === id)) throw new ProfileError("not_found", "no such profile");
    if (known.some((p) => p.id !== id && p.name.toLowerCase() === said.toLowerCase())) throw new ProfileError("conflict", `there is a profile named ${said} already`);
    this.change(agent, id, (p) => ({ ...p, name: said }));
  }

  setColor(agent: ProfileAgent, id: string, color: ProfileColor): void {
    if (id === DEFAULT_PROFILE) throw new ProfileError("not_found", "no such profile");
    if (!PROFILE_COLORS.includes(color)) throw new ProfileError("invalid", "no such colour");
    this.change(agent, id, (p) => ({ ...p, color }));
  }

  /** The proxy `id` has of its own, whole (for the forwarder); null: none, or no such profile. */
  proxyOf(agent: ProfileAgent, id: string): ProfileProxy | null {
    return this.read().agents?.[agent]?.profiles?.find((p) => p.id === id)?.proxy ?? null;
  }

  /** `id`'s proxy from now on (null: none); what was known of the old one's exit goes with it. */
  setProxy(agent: ProfileAgent, id: string, proxy: ProfileProxy | null): void {
    this.ensureDefault(agent, id);
    this.change(agent, id, (p) => { const { proxy: _old, exit: _was, ...rest } = p; return proxy ? { ...rest, proxy } : rest; });
  }

  /** What `id` reaches straight, past its proxy (§4.3): its own rules, else the default (NetBird). */
  directOf(agent: ProfileAgent, id: string): readonly string[] {
    return this.read().agents?.[agent]?.profiles?.find((p) => p.id === id)?.direct ?? DEFAULT_DIRECT;
  }

  /** `id`'s `Direct` rules from now on (null: back to the default); each one checked, the same one kept once. */
  setDirect(agent: ProfileAgent, id: string, rules: readonly string[] | null): readonly string[] {
    const kept: string[] = [];
    for (const said of rules ?? []) {
      const rule = directRule(said);
      if (!rule) throw new ProfileError("invalid", `不是可用的直连规则：${said.trim() || "（空）"}`);
      if (!kept.includes(rule)) kept.push(rule);
    }
    if (kept.length > 100) throw new ProfileError("invalid", "直连规则最多 100 条。");
    this.ensureDefault(agent, id);
    this.change(agent, id, (p) => { const { direct: _was, ...rest } = p; return rules ? { ...rest, direct: kept } : rest; });
    return this.directOf(agent, id);
  }

  /** `id`'s claude.ai session key, a ciphertext (§3.4), and whether its browser is still to be given it whatever it
   *  has; null: none kept, or no such profile. */
  sessionKeyOf(agent: ProfileAgent, id: string): { readonly sealed: string; readonly due: boolean } | null {
    const p = this.read().agents?.[agent]?.profiles?.find((x) => x.id === id);
    return p?.sessionKey ? { sealed: p.sessionKey, due: p.sessionKeyDue === true } : null;
  }

  /** `id`'s session key from now on (null: forgotten). A new one is due to its browser. */
  setSessionKey(agent: ProfileAgent, id: string, sealed: string | null): void {
    this.ensureDefault(agent, id);
    this.change(agent, id, (p) => { const { sessionKey: _old, sessionKeyDue: _was, ...rest } = p; return sealed ? { ...rest, sessionKey: sealed, sessionKeyDue: true } : rest; });
  }

  /** `id`'s browser has been given its session key. */
  sessionKeyGiven(agent: ProfileAgent, id: string): void {
    this.change(agent, id, (p) => { const { sessionKeyDue: _was, ...rest } = p; return rest; });
  }

  /** The device Claude Code says it is under `id` (§3.5); null: it has not run there yet, or another agent. */
  deviceOf(agent: ProfileAgent, id: string): string | null {
    return agent === "claude-code" ? this.account(agent, id === DEFAULT_PROFILE ? null : join(this.dir, agent, id, "home")).device ?? null : null;
  }

  /** Where `id`'s proxy let traffic out, as just checked (null: it did not). */
  setExit(agent: ProfileAgent, id: string, exit: ProfileExit | null): void {
    this.change(agent, id, (p) => { const { exit: _was, ...rest } = p; return exit ? { ...rest, exit } : rest; });
  }

  /** What `id` keeps sealed is sealed anew (vault/seal.ts: moved off the gate's ciphertexts, 2026-11-25); nothing
   *  else of it changes — a session key due to its browser stays due. */
  moveSealed(agent: ProfileAgent, id: string, now: { readonly apiKey?: string; readonly proxyPassword?: string; readonly sessionKey?: string }): void {
    this.change(agent, id, (p) => ({
      ...p,
      ...(now.apiKey && p.api ? { api: { ...p.api, key: now.apiKey } } : {}),
      ...(now.proxyPassword && p.proxy ? { proxy: { ...p.proxy, password: now.proxyPassword } } : {}),
      ...(now.sessionKey && p.sessionKey ? { sessionKey: now.sessionKey } : {}),
    }));
  }

  /** Every profile kept, by agent: their ids (Default among them where it keeps anything). */
  kept(): { agent: ProfileAgent; id: string }[] {
    const file = this.read();
    return PROFILE_AGENTS.flatMap((agent) => (file.agents?.[agent]?.profiles ?? []).map((p) => ({ agent, id: p.id })));
  }

  private change(agent: ProfileAgent, id: string, edit: (p: NonNullable<Stored["profiles"]>[number]) => NonNullable<Stored["profiles"]>[number]): void {
    const file = this.read();
    const stored = file.agents?.[agent];
    if (!stored?.profiles?.some((p) => p.id === id)) throw new ProfileError("not_found", "no such profile");
    this.write({ ...file, agents: { ...file.agents, [agent]: { ...stored, profiles: stored.profiles.map((p) => (p.id === id ? edit(p) : p)) } } });
  }

  setCurrent(agent: ProfileAgent, id: string): void {
    const file = this.read();
    if (!this.of(agent, file).profiles.some((p) => p.id === id)) throw new ProfileError("not_found", "no such profile");
    this.write({ ...file, agents: { ...file.agents, [agent]: { ...file.agents?.[agent], current: id } } });
  }

  private ensureDefault(agent: ProfileAgent, id: string): void {
    if (id !== DEFAULT_PROFILE) return;
    if (agent !== "claude-code" && agent !== "codex") throw new ProfileError("invalid", "this Default profile does not support this setting");
    this.keepDefault(agent);
  }

  /** An entry for `Default`, which has none until something is kept with it. */
  private keepDefault(agent: ProfileAgent): void {
    const id = DEFAULT_PROFILE;
    const file = this.read(), stored = file.agents?.[agent] ?? {};
    if (stored.profiles?.some((p) => p.id === id)) return;
    this.write({ ...file, agents: { ...file.agents, [agent]: { ...stored, profiles: [
      ...(stored.profiles ?? []), { id, name: "Default", kind: "subscription", createdAt: 0 },
    ] } } });
  }

  setCodexAuth(id: string, source: string): void {
    if (!this.nameOf("codex", id)) throw new ProfileError("not_found", "no such profile");
    const problem = codexAuthProblem(source);
    if (problem) throw new ProfileError("invalid", problem);
    const auth = JSON.parse(source) as unknown;
    const home = id === DEFAULT_PROFILE ? join(this.userHome, ".codex") : join(this.dir, "codex", id, "home");
    if (id === DEFAULT_PROFILE || this.all().codex.profiles.find((p) => p.id === id)?.isolated) mkdirSync(home, { recursive: true, mode: 0o700 }); else this.codexHome(home);
    const path = join(home, "auth.json"), tmp = `${path}.${randomBytes(8).toString("hex")}.tmp`;
    try {
      writeFileSync(tmp, JSON.stringify(auth, null, 2) + "\n", { mode: 0o600, flag: "wx" });
      renameSync(tmp, path);
    } finally { rmSync(tmp, { force: true }); }
    this.ensureDefault("codex", id);
    this.change("codex", id, (p) => { const { api: _api, ...rest } = p; return { ...rest, kind: "subscription" }; });
    this.bumpApi("codex", id);
    if (id === DEFAULT_PROFILE) {
      const dir = join(this.dir, "codex", "default");
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "auth-file"), "1\n", { mode: 0o600 });
    }
  }

  resetDefaultIdentity(): void {
    const path = join(this.userHome, ".claude.json");
    if (!existsSync(path)) return;
    const value = JSON.parse(readFileSync(path, "utf8"));
    if (!value || typeof value !== "object" || Array.isArray(value)) throw new ProfileError("invalid", "Claude config must be an object");
    delete value.userID;
    delete value.machineID;
    delete value.oauthAccount;
    const tmp = `${path}.${randomBytes(8).toString("hex")}.tmp`;
    try {
      writeFileSync(tmp, JSON.stringify(value, null, 2) + "\n", { mode: 0o600, flag: "wx" });
      renameSync(tmp, path);
    } finally { rmSync(tmp, { force: true }); }
  }

  /** A new profile. One that pays by a key is made with the key (a ciphertext the caller has had the gate open once). */
  /** `codexCopies` (a Codex profile that signs in with an account): made with a folder all its own — nothing of the
   *  Mac's own Codex is linked into it, its sessions are its own — and a copy of what is named here. Left out: the
   *  kind made until 2026-11-22, whose settings and sessions are the Mac's own, linked. */
  create(agent: ProfileAgent, name: string, kind: ProfileKind, api?: ProfileApi, isolation?: ClaudeCopies, codexCopies?: readonly CodexCopy[]): Profile {
    if (isolation && agent !== "claude-code") throw new ProfileError("invalid", "these copies are Claude Code's");
    if (codexCopies && agent !== "codex") throw new ProfileError("invalid", "these copies are Codex's");
    if (codexCopies?.some((name) => !CODEX_COPYABLE.includes(name))) throw new ProfileError("invalid", "not something a Codex profile can be given a copy of");
    const copyConfiguration = isolation ? prepareClaudeCopies(this.userHome, isolation) : null;
    if (!PROFILE_KINDS[agent]?.includes(kind)) throw new ProfileError("invalid", PROFILE_KINDS[agent] ? `a ${agent} profile cannot sign in that way yet` : "this agent has `Default` alone so far");
    if ((kind === "api") !== Boolean(api)) throw new ProfileError("invalid", kind === "api" ? "a profile that pays by a key needs the key" : "only a profile that pays by a key has one");
    const checked = api ? checkedApi(agent, api) : null;
    const said = name.trim().replace(/\s+/g, " ");
    if (!said || said.length > 40) throw new ProfileError("invalid", "a profile needs a name of 1 to 40 characters");
    const file = this.read();
    const known = this.of(agent, file).profiles;
    if (known.some((p) => p.name.toLowerCase() === said.toLowerCase())) throw new ProfileError("conflict", `there is a profile named ${said} already`);
    if (known.length >= MAX_PROFILES) throw new ProfileError("conflict", "too many profiles");
    // A colour no other profile of this agent has, while there is one left; then they come round again.
    const taken = new Set((file.agents?.[agent]?.profiles ?? []).map((p) => p.color));
    const color = PROFILE_COLORS.find((c) => !taken.has(c)) ?? PROFILE_COLORS[known.length % PROFILE_COLORS.length]!;
    const profile = { id: randomBytes(5).toString("hex"), name: said, kind, createdAt: this.now(), color, ...(isolation || codexCopies ? { isolated: true as const } : {}) };
    // Claude Code's and Codex's sign-in and identifiers are a folder's; Codex paying by a key runs in the Mac's own
    // folder, the key and the address given when it starts (§3.6).
    if (agent === "claude-code") {
      const root = join(this.dir, agent, profile.id);
      try {
        if (isolation) {
          for (const dir of ["home", ...[...CLAUDE_SESSIONS, "skills", "plugins", "agents", "commands"].map((s) => `home/${s}`)]) mkdirSync(join(root, dir), { recursive: true, mode: 0o700 });
          for (const file of [".claude.json", "settings.json"]) writeFileSync(join(root, "home", file), "{}\n", { mode: 0o600 });
          copyConfiguration?.(join(root, "home"));
        } else this.claudeHome(join(root, "home"));
      } catch (error) { writableDirectories(root); rmSync(root, { recursive: true, force: true }); throw error; }
    }
    // A Codex profile that pays by a key has a folder of its own too since 2026-11-29 (user #858): its sessions, its
    // AGENTS.md, skills and the rest — the key and the address still given when it starts (§3.6). One made without
    // copies asked for (an older screen) runs in the Mac's own folder as before.
    if (agent === "codex" && (kind === "subscription" || codexCopies)) {
      const root = join(this.dir, agent, profile.id), home = join(root, "home");
      if (!codexCopies) this.codexHome(home);
      else {
        try {
          for (const dir of ["", ...CODEX_SESSIONS]) mkdirSync(join(home, dir), { recursive: true, mode: 0o700 });
          for (const name of new Set(codexCopies)) copyOwn(join(this.userHome, ".codex", name), join(home, name));
        } catch (error) { writableDirectories(root); rmSync(root, { recursive: true, force: true }); throw error; }
      }
    }
    // Grok's sign-in and its sessions are a folder's too (§6.3). The folder is made empty: Grok fills it on its first
    // run there, and nobody is copied in from the Mac's own (the account is the user's to sign in to where it starts).
    if (agent === "grok") {
      const root = join(this.dir, agent, profile.id);
      try { mkdirSync(join(root, "home"), { recursive: true, mode: 0o700 }); }
      catch (error) { rmSync(root, { recursive: true, force: true }); throw error; }
    }
    const stored = file.agents?.[agent] ?? {};
    this.write({ ...file, agents: { ...file.agents, [agent]: { ...stored, profiles: [...(stored.profiles ?? []), { ...profile, ...(checked ? { api: checked } : {}) }] } } });
    return this.of(agent, this.read()).profiles.find((p) => p.id === profile.id)!;
  }

  copyOptions() { return claudeCopyOptions(this.userHome); }

  /** Where `id` keeps what the Add-Ons page shows and changes (profiles/addons.ts); null: no such profile. A Codex
   *  profile that pays by a key runs in the Mac's own folder. OpenCode, pi and agy have `Default` alone: the Mac's own
   *  folders (`$XDG_CONFIG_HOME/opencode`, `PI_CODING_AGENT_DIR`, `<gemini dir>/config`); a Grok profile its `GROK_HOME`. */
  addonPlace(agent: ProfileAgent, id: string): AddonPlace | null {
    if (id !== DEFAULT_PROFILE && !this.all()[agent].profiles.some((p) => p.id === id)) return null;
    const kept = join(this.dir, agent, id, "addons.json");
    if (agent === "opencode") {
      if (id !== DEFAULT_PROFILE) return null;
      const config = join(process.env.XDG_CONFIG_HOME?.trim() || join(this.userHome, ".config"), "opencode");
      const json = ["opencode.json", "opencode.jsonc", "config.json"].map((n) => join(config, n)).find((f) => existsSync(f)) ?? join(config, "opencode.json");
      return { agent, id, config, json, kept, own: false };
    }
    if (agent === "pi") return id === DEFAULT_PROFILE ? { agent, id, config: process.env.PI_CODING_AGENT_DIR?.trim() || join(this.userHome, ".pi", "agent"), kept, own: false } : null;
    if (agent === "agy") {
      if (id !== DEFAULT_PROFILE) return null;
      // AgentSwitch's own variable for another folder (sessions/agy.ts `AGY_HOME_VAR`; profiles may not import
      // sessions): the program is told it by `--gemini_dir`.
      const named = process.env.AGENTSWITCH_AGY_HOME?.trim(), config = join(named || join(this.userHome, ".gemini"), "config");
      return { agent, id, config, json: join(config, "mcp_config.json"), kept, own: false, ...(named ? { args: [`--gemini_dir=${named}`] } : {}) };
    }
    if (agent === "grok") {
      const home = id === DEFAULT_PROFILE ? this.grokOwnFolder() : this.homeOf(agent, id);
      return home ? { agent, id, config: home, kept, own: id !== DEFAULT_PROFILE } : null;
    }
    const home = id === DEFAULT_PROFILE ? null : this.homeOf(agent, id);
    if (agent === "codex") return { agent, id, config: home ?? join(this.userHome, ".codex"), kept: home ? kept : join(this.dir, agent, DEFAULT_PROFILE, "addons.json"), own: home !== null };
    return home ? { agent, id, config: home, json: join(home, ".claude.json"), kept, own: true }
      : id === DEFAULT_PROFILE ? { agent, id, config: join(this.userHome, ".claude"), json: join(this.userHome, ".claude.json"), kept, own: false } : null;
  }

  /** What of the Mac's own Codex there is to copy into a new profile: names only. */
  codexCopyOptions(): CodexCopy[] {
    return CODEX_COPYABLE.filter((name) => { try { const st = lstatSync(join(this.userHome, ".codex", name)); return st.isFile() || st.isDirectory(); } catch { return false; } });
  }

  /** The `sessions` folders of the Codex profiles that keep their own (the list of sessions reads them too). */
  codexSessionRoots(): string[] {
    return this.all().codex.profiles.filter((p) => p.isolated).map((p) => join(this.dir, "codex", p.id, "home", "sessions"));
  }

  /** Where Codex keeps the sessions that run under `id`: the profile's own folder, else the Mac's. */
  codexSessionsOf(id: string): string {
    return this.all().codex.profiles.find((p) => p.id === id)?.isolated ? join(this.dir, "codex", id, "home", "sessions") : join(this.userHome, ".codex", "sessions");
  }

  /** The `sessions` folders of the Grok profiles that keep their own (the list of sessions reads them too); `Default`'s
   *  is the Mac's own, read as before. */
  grokSessionRoots(): string[] {
    return this.all().grok.profiles.flatMap((p) => {
      const home = this.homeOf("grok", p.id);
      return home ? [join(home, "sessions")] : [];
    });
  }

  /** Where Grok keeps the sessions that run under `id`: the profile's own `GROK_HOME/sessions`, else the Mac's own. */
  grokSessionsOf(id: string): string {
    if (id === DEFAULT_PROFILE) return join(this.grokOwnFolder(), "sessions");
    const home = this.homeOf("grok", id);
    if (!home) throw new ProfileError("not_found", "no such profile");
    return join(home, "sessions");
  }

  /** The folder of a Claude Code profile that has its own configuration (not one linked to `Default`'s). */
  private ownClaudeHome(id: string): string {
    const home = this.homeOf("claude-code", id);
    if (!home) throw new ProfileError("not_found", "no such profile");
    if (!this.all()["claude-code"].profiles.find((p) => p.id === id)?.isolated) throw new ProfileError("invalid", "this profile shares Default's configuration; there is nothing of its own to change");
    return home;
  }

  /** What `Default` offers and what the profile holds (§3.8). */
  copiesOf(id: string): { options: ClaudeCopyList; held: ClaudeCopyList } {
    const home = this.ownClaudeHome(id);
    return { options: claudeCopyOptions(this.userHome), held: claudeCopyState(this.userHome, home) };
  }

  /** More taken from `Default`, and what is named given up; for the terminals started under it from now on. */
  changeCopies(id: string, change: { add?: ClaudeCopies | undefined; remove?: ClaudeCopies | undefined }): { options: ClaudeCopyList; held: ClaudeCopyList } {
    const home = this.ownClaudeHome(id);
    try { changeClaudeCopies(this.userHome, home, change); } catch (error) { throw error instanceof ProfileError ? error : new ProfileError("invalid", (error as Error).message); }
    return this.copiesOf(id);
  }

  claudeProjectsOf(id: string): string {
    return join(this.homeOf("claude-code", id) ?? join(this.userHome, ".claude"), "projects");
  }

  /** The private `HOME` isolated profiles had until 2026-11-15 (`<profile>/system-home`: a second Claude Code install,
   *  tool caches) is of no use any more; what is left of it is removed at start. Returns how many went. */
  removeOldSystemHomes(): number {
    let removed = 0;
    for (const p of this.all()["claude-code"].profiles) {
      const old = join(this.dir, "claude-code", p.id, "system-home");
      if (!existsSync(old)) continue;
      try { writableDirectories(old); rmSync(old, { recursive: true, force: true }); removed += 1; } catch { /* at the next start */ }
    }
    return removed;
  }

  claudeProjectRoots(): string[] {
    return this.all()["claude-code"].profiles.filter((p) => p.isolated).map((p) => join(this.dir, "claude-code", p.id, "home", "projects"));
  }

  /** Removes a profile and its folder (the sessions, linked, stay where they are). `Default` cannot go; the current one
   *  going makes `Default` current. The agent's own sign-out (its keychain entry) is the caller's to do first. */
  remove(agent: ProfileAgent, id: string): void {
    const file = this.read();
    const stored = file.agents?.[agent];
    if (id === DEFAULT_PROFILE || !stored?.profiles?.some((p) => p.id === id)) throw new ProfileError("not_found", "no such profile");
    this.write({ ...file, agents: { ...file.agents, [agent]: { current: stored.current === id ? DEFAULT_PROFILE : stored.current, profiles: stored.profiles.filter((p) => p.id !== id) } } });
    const root = join(this.dir, agent, id);
    if (stored.profiles.find((p) => p.id === id)?.isolated) writableDirectories(root);
    rmSync(root, { recursive: true, force: true });
  }

  /** Every profile folder of `agent` except `keep`'s: what a terminal under one profile is not to read. */
  othersOf(agent: ProfileAgent, keep: string): string[] {
    return (this.read().agents?.[agent]?.profiles ?? []).filter((p) => p.id !== keep).map((p) => join(this.dir, agent, p.id));
  }

  // ---- inside

  private of(agent: ProfileAgent, file: File): AgentProfiles {
    const stored = file.agents?.[agent] ?? {};
    // A proxy's password, a ciphertext, is not for the screens: they are told only that it has one.
    // Nor is a session key: only that there is one. Nor the key a profile pays by: only where it is sent.
    const own: Profile[] = (stored.profiles ?? []).map(({ proxy, sessionKey, sessionKeyDue: _due, api, direct, ...p }) => ({ ...p,
      direct: direct ?? DEFAULT_DIRECT,
      ...(api ? { api: told(api) } : {}),
      ...(sessionKey ? { sessionKey: true as const } : {}),
      ...(proxy ? { proxy: { server: proxy.server, ...(proxy.username ? { username: proxy.username } : {}), sealed: Boolean(proxy.password) } } : {}),
      ...this.account(agent, p.id === DEFAULT_PROFILE ? null : join(this.dir, agent, p.id, "home")) }));
    const profiles: Profile[] = [own.find((p) => p.id === DEFAULT_PROFILE) ?? { id: DEFAULT_PROFILE, name: "Default", kind: "subscription", createdAt: 0, direct: DEFAULT_DIRECT, ...this.account(agent, null) }, ...own.filter((p) => p.id !== DEFAULT_PROFILE)];
    return { current: profiles.some((p) => p.id === stored.current) ? stored.current! : DEFAULT_PROFILE, profiles, creatable: Boolean(PROFILE_KINDS[agent]), kinds: PROFILE_KINDS[agent] ?? [], ...(DEFAULT_KEY_AGENTS.has(agent) ? { defaultKey: true as const } : {}) };
  }

  /** Grok's own folder where `Default` signs in: `GROK_HOME`, else the Mac's `~/.grok` (sessions/grok.ts reads the
   *  same two for a terminal's `GROK_HOME`). */
  private grokOwnFolder(): string {
    return process.env.GROK_HOME?.trim() || join(this.userHome, ".grok");
  }

  /** Who the agent's own files in `home` (null: the Mac's own) say is signed in: Claude Code's address as it shows it
   *  itself, Codex's from the ChatGPT sign-in it keeps (the address in its identity token), Grok's `email` in its
   *  `auth.json` (nothing else of it is read). */
  private account(agent: ProfileAgent, home: string | null): { account?: string; device?: string } {
    // Read again only when the file changed: `.claude.json` runs to megabytes (every project's history) and the
    // profiles are listed on most of the screens' calls (user #604: 性能; a profile of the service put a tenth of its
    // busy time in parsing it).
    const file = agent === "codex" ? join(home ?? join(this.userHome, ".codex"), "auth.json")
      : agent === "grok" ? join(home ?? this.grokOwnFolder(), "auth.json")
      : agent === "claude-code" ? (home ? join(home, ".claude.json") : join(this.userHome, ".claude.json")) : null;
    if (!file) return {};
    let mark = "";
    try { const st = statSync(file); mark = `${st.mtimeMs}:${st.size}`; } catch { /* none: read as before */ }
    const kept = this.accounts.get(file);
    if (mark && kept?.mark === mark) return kept.value;
    const value = this.readAccount(agent, home);
    if (mark) this.accounts.set(file, { mark, value });
    return value;
  }

  private readonly accounts = new Map<string, { mark: string; value: { account?: string; device?: string } }>();

  private readAccount(agent: ProfileAgent, home: string | null): { account?: string; device?: string } {
    if (agent === "codex") return codexAccount(join(home ?? join(this.userHome, ".codex"), "auth.json"));
    if (agent === "grok") return grokAccount(join(home ?? this.grokOwnFolder(), "auth.json"));
    if (agent !== "claude-code") return {};
    try {
      const file = JSON.parse(readFileSync(home ? join(home, ".claude.json") : join(this.userHome, ".claude.json"), "utf8")) as { oauthAccount?: { emailAddress?: unknown }; userID?: unknown };
      const o = file.oauthAccount;
      return { ...(typeof o?.emailAddress === "string" && o.emailAddress ? { account: o.emailAddress.slice(0, 120) } : {}),
        // The device it reports itself as: made by Claude Code on its first run, a folder's own.
        ...(typeof file.userID === "string" && DEVICE.test(file.userID) ? { device: file.userID } : {}) };
    } catch { return {}; }
  }

  /** A Claude Code home for a new profile: the links, and a `.claude.json` with nothing that names an account. */
  private claudeHome(home: string): void {
    const own = join(this.userHome, ".claude");
    mkdirSync(home, { recursive: true, mode: 0o700 });
    for (const name of CLAUDE_SESSIONS) mkdirSync(join(own, name), { recursive: true });
    for (const name of [...CLAUDE_LINKED, ...CLAUDE_SESSIONS]) {
      const target = join(own, name);
      if (!existsSync(target) || present(join(home, name))) continue;
      symlinkSync(target, join(home, name));
    }
    let seed: Record<string, unknown> = {};
    try {
      const mine = JSON.parse(readFileSync(join(this.userHome, ".claude.json"), "utf8")) as Record<string, unknown>;
      for (const key of CLAUDE_CARRIED) if (key in mine) seed[key] = mine[key];
      const projects = mine.projects && typeof mine.projects === "object" ? mine.projects as Record<string, Record<string, unknown>> : {};
      seed.projects = Object.fromEntries(Object.entries(projects).map(([path, p]) => [path, Object.fromEntries(CLAUDE_PROJECT_CARRIED.filter((k) => p && k in p).map((k) => [k, p[k]]))]));
    } catch { seed = {}; }
    writeFileSync(join(home, ".claude.json"), JSON.stringify(seed, null, 2), { mode: 0o600 });
  }

  /** A Codex profile made before profiles had folders of their own — linked to the Mac's own `~/.codex`, or one that
   *  pays by a key and runs in it — given one now (user #858), when the user asks: each link replaced by a copy of what
   *  it points to (`carry`: which; the rest left empty), and the threads this profile ran moved from the Mac's own
   *  `sessions` into its own, under the ids they have (`moveCodexSession`). A thread nothing says is this profile's
   *  stays where it is. Nothing of the Mac's own is changed but for those threads, moved. Says how many were moved. */
  isolateCodex(id: string, carry: readonly CodexCopy[]): { moved: number } {
    if (carry.some((name) => !CODEX_COPYABLE.includes(name))) throw new ProfileError("invalid", "not something a Codex profile can be given a copy of");
    const profile = this.all().codex.profiles.find((p) => p.id === id);
    if (!profile || id === DEFAULT_PROFILE) throw new ProfileError("not_found", "no such profile");
    if (profile.isolated) return { moved: 0 };
    const own = join(this.userHome, ".codex"), home = join(this.dir, "codex", id, "home");
    mkdirSync(home, { recursive: true, mode: 0o700 });
    // The links go, each replaced by a copy where one is asked for; what the profile has of its own stays.
    for (const name of [...CODEX_LINKED, ...CODEX_SESSIONS, CODEX_LOCKS]) {
      const at = join(home, name);
      let link = false;
      try { link = lstatSync(at).isSymbolicLink(); } catch { /* not there */ }
      // The link alone goes (never what it points to).
      if (link) unlinkSync(at);
      if (present(at)) continue;
      if ((CODEX_SESSIONS as readonly string[]).includes(name)) mkdirSync(at, { recursive: true, mode: 0o700 });
      else if ((carry as readonly string[]).includes(name)) copyOwn(join(own, name), at);
    }
    // The threads it ran, by what the service noted when they started under it.
    let moved = 0;
    const threads = [...this.sessionProfiles("codex")].filter(([, p]) => p === id).map(([thread]) => thread);
    for (const thread of threads) {
      const file = findCodexRollout(join(own, "sessions"), thread);
      if (!file) continue;
      const mine = (name: string) => name.startsWith("rollout-") && name.endsWith(".jsonl") && (name.endsWith(`-${thread}.jsonl`) || name.includes(`-${thread}_`));
      try { moveCodexSession(file, join(home, "sessions"), mine); moved += 1; } catch { /* already there, or gone: left as it is */ }
    }
    this.change("codex", id, (p) => ({ ...p, isolated: true }));
    return { moved };
  }

  /** A Codex home for an account profile (made or kept): the links, nothing else — Codex makes the rest on its first
   *  run there. Where the Mac's own has no such file the profile's own stands; a profile's own file is never replaced. */
  private codexHome(home: string): void {
    const own = join(this.userHome, ".codex");
    mkdirSync(home, { recursive: true, mode: 0o700 });
    for (const name of CODEX_SESSIONS) mkdirSync(join(own, name), { recursive: true });
    for (const name of [...CODEX_LINKED, ...CODEX_SESSIONS]) {
      const target = join(own, name);
      if (!existsSync(target) || present(join(home, name))) continue;
      symlinkSync(target, join(home, name));
    }
    // The locks: the Mac's folder, made if Codex has not yet. A profile's own folder from before goes, and the link takes
    // its place, only when all it holds is Codex's empty lock files that no process has open — a Codex of this profile
    // still running holds its thread's (review #3499), and the profile keeps its own until then, so its next start writes
    // under the same locks as that one: each one looked at, removed one by one, then the folder, which is removed only
    // if empty — anything else in it (a lock file with something in it, a folder, a link) and it is left as it is,
    // unlinked (review #3498); one come meanwhile keeps the folder too, though empty locks already removed stay gone
    // (Codex makes a thread's lock again when it opens it).
    const locks = join(home, CODEX_LOCKS);
    mkdirSync(join(own, CODEX_LOCKS), { recursive: true, mode: 0o700 });
    try {
      if (lstatSync(locks).isDirectory()) {
        const names = readdirSync(locks);
        const empty = (name: string) => { try { const st = lstatSync(join(locks, name)); return name.endsWith(".lock") && st.isFile() && st.size === 0; } catch { return false; } };
        if (names.every(empty) && this.holders(names.map((name) => join(locks, name)))?.length === 0) {
          for (const name of names) unlinkSync(join(locks, name));
          rmdirSync(locks);
        }
      }
    } catch { /* not there, or something came meanwhile: left as it is */ }
    if (!present(locks)) symlinkSync(join(own, CODEX_LOCKS), locks);
  }

  private read(): File {
    let file: File;
    try { const parsed = JSON.parse(readFileSync(this.file, "utf8")) as File; file = parsed && typeof parsed === "object" ? parsed : {}; } catch { return {}; }
    // A profile made before profiles had colours is given one now, and keeps it.
    let coloured = false;
    for (const stored of Object.values(file.agents ?? {})) {
      const taken = new Set((stored?.profiles ?? []).map((p) => p.color));
      for (const [i, p] of (stored?.profiles ?? []).entries()) {
        if (p.color && PROFILE_COLORS.includes(p.color)) continue;
        p.color = PROFILE_COLORS.find((c) => !taken.has(c)) ?? PROFILE_COLORS[i % PROFILE_COLORS.length]!;
        taken.add(p.color);
        coloured = true;
      }
    }
    if (coloured) this.write(file);
    return file;
  }

  private write(file: File): void {
    mkdirSync(this.dir, { recursive: true, mode: 0o700 });
    const tmp = `${this.file}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(file, null, 2), { mode: 0o600 });
    renameSync(tmp, this.file);
  }
}

/** One of a Codex thread's records under `sessions/<y>/<m>/<d>/`; null when it has none there. */
function findCodexRollout(sessions: string, thread: string): string | null {
  const list = (dir: string): string[] => { try { return readdirSync(dir); } catch { return []; } };
  for (const y of list(sessions)) for (const m of list(join(sessions, y))) for (const d of list(join(sessions, y, m))) {
    const name = list(join(sessions, y, m, d)).find((n) => n.startsWith("rollout-") && (n.endsWith(`-${thread}.jsonl`) || n.includes(`-${thread}_`)));
    if (name) return join(sessions, y, m, d, name);
  }
  return null;
}

/** A file or a folder of the user's own copied as it is; a link, or anything else, is not followed and not copied. */
function copyOwn(from: string, to: string): void {
  let st;
  try { st = lstatSync(from); } catch { return; }
  if (!st.isFile() && !st.isDirectory()) return;
  cpSync(from, to, { recursive: true, errorOnExist: true, force: false, filter: (source) => { const s = lstatSync(source); return s.isFile() || s.isDirectory(); } });
}

function writableDirectories(path: string): void {
  if (!existsSync(path) || lstatSync(path).isSymbolicLink() || !lstatSync(path).isDirectory()) return;
  chmodSync(path, 0o700);
  for (const name of readdirSync(path)) writableDirectories(join(path, name));
}

/** Why `source` is no auth.json Codex could sign in with; null when it is one. */
export function codexAuthProblem(source: string): string | null {
  let auth: any;
  try { auth = JSON.parse(source); } catch { return "auth.json 不是有效的 JSON。"; }
  const token = (v: unknown) => typeof v === "string" && v.trim().length > 0;
  if (!auth || typeof auth !== "object" || Array.isArray(auth) || !(token(auth.OPENAI_API_KEY) ||
    (token(auth.tokens?.access_token) && token(auth.tokens?.refresh_token) && token(auth.tokens?.id_token))))
    return "auth.json 需要 OPENAI_API_KEY 或完整的登录 tokens。";
  return null;
}

/** What the screens are told of how a profile reaches its model: never the key. */
const told = (api: ProfileApi): { baseUrl?: string; model?: string; wire?: Wire } => ({ ...(api.baseUrl ? { baseUrl: api.baseUrl } : {}), ...(api.model ? { model: api.model } : {}), ...(api.wire ? { wire: api.wire } : {}) });

/** A key, address and model as kept; refused when one of them is not what it should be. */
function checkedApi(agent: ProfileAgent, api: ProfileApi): ProfileApi {
  if (!PROFILE_KINDS[agent]?.includes("api")) throw new ProfileError("invalid", "this agent cannot pay by a key here");
  if (!api.key || api.key.length > 4000 || /\s/.test(api.key)) throw new ProfileError("invalid", "a profile that pays by a key needs the key");
  const baseUrl = api.baseUrl?.trim() ? apiAddress(api.baseUrl) : undefined;
  if (baseUrl === null) throw new ProfileError("invalid", "the address is not an http(s) address");
  const model = api.model?.trim() || undefined;
  if (model && !API_MODEL.test(model)) throw new ProfileError("invalid", "the model's name is not one");
  if (!baseUrl && !API_HOME[agent]) throw new ProfileError("invalid", "请填写地址。");
  if (api.wire && !WIRE_AGENTS.has(agent)) throw new ProfileError("invalid", "this agent speaks one API alone");
  if (WIRE_AGENTS.has(agent) && !model) throw new ProfileError("invalid", "请选一个模型。");
  const models = [...new Set((api.models ?? []).filter((m) => API_MODEL.test(m)))].slice(0, 500);
  return { key: api.key, ...(baseUrl ? { baseUrl } : {}), ...(model ? { model } : {}), ...(models.length ? { models } : {}), ...(WIRE_AGENTS.has(agent) ? { wire: api.wire ?? "chat" } : {}) };
}

const present = (path: string): boolean => { try { lstatSync(path); return true; } catch { return false; } };

/** Who Codex's `auth.json` says is signed in with ChatGPT: the address in its identity token (a JWT, only its middle
 *  part read). Nothing for a key, a file that is not there, or anything else. */
export function codexAccount(file: string): { account?: string } {
  try {
    const token = (JSON.parse(readFileSync(file, "utf8")) as { tokens?: { id_token?: unknown } }).tokens?.id_token;
    if (typeof token !== "string") return {};
    const claims = JSON.parse(Buffer.from(token.split(".")[1] ?? "", "base64url").toString("utf8")) as { email?: unknown };
    return typeof claims.email === "string" && claims.email ? { account: claims.email.slice(0, 120) } : {};
  } catch { return {}; }
}

/** Who Grok's `auth.json` says is signed in: the `email` of its one entry (the file is a map of accounts). Only that
 *  field is read — never a token, never anything else. Nothing for no file, unreadable JSON, or no address. */
export function grokAccount(file: string): { account?: string } {
  try {
    const auth = JSON.parse(readFileSync(file, "utf8")) as unknown;
    if (!auth || typeof auth !== "object" || Array.isArray(auth)) return {};
    for (const who of Object.values(auth as Record<string, unknown>)) {
      const email = who && typeof who === "object" ? (who as { email?: unknown }).email : undefined;
      if (typeof email === "string" && email.trim()) return { account: email.trim().slice(0, 120) };
    }
    return {};
  } catch { return {}; }
}

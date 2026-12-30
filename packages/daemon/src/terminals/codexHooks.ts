/** Codex's hooks for AgentSwitch's terminals (docs/terminal-v0.md §3): the same events and answers as Claude Code's
 *  (SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, PermissionRequest, Stop), passed per terminal as `-c`
 *  flags. Codex runs a hook only once it is trusted, and trust cannot come from flags: it is its hash under
 *  `hooks.state."<key>".trusted_hash` in the user's ~/.codex/config.toml. With the user's say-so (2026-09-29, the one
 *  change AgentSwitch makes to that file) the service asks Codex itself — a disposable `codex app-server` with the same
 *  flags, no model call — which of these hooks are not trusted yet and has Codex write their hashes (`config/batchWrite`,
 *  which keeps the rest of the file as it is). A hash covers the exact definition: another command is not trusted by
 *  it. Until trust is confirmed, Codex terminals go without the hooks (no review screen) and their status is guessed. */

import { spawn } from "node:child_process";
import { tmpdir } from "node:os";
import { AppServerClient, type Json } from "../harness/appserver.js";

export const CODEX_HOOK_EVENTS = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop"] as const;
/** Events about a tool take a matcher (every tool). */
const TOOL_EVENTS = new Set<string>(["PreToolUse", "PostToolUse", "PermissionRequest"]);

/** The `-c` flags that give a Codex session the hook command for every event (the permission hook waits for an
 *  answer up to `permissionTimeoutS`, the others `quickTimeoutS`). The same flags must go to the trust check and to the
 *  terminal: the hash Codex trusts is of this text. */
export function codexHookArgs(command: string, quickTimeoutS: number, permissionTimeoutS: number): string[] {
  return CODEX_HOOK_EVENTS.flatMap((event) => {
    const timeout = event === "PermissionRequest" ? permissionTimeoutS : quickTimeoutS;
    const matcher = TOOL_EVENTS.has(event) ? 'matcher="*",' : "";
    return ["-c", `hooks.${event}=[{${matcher}hooks=[{type="command",command=${JSON.stringify(command)},timeout=${timeout}}]}]`];
  });
}

export type CodexHookTrustOptions = {
  readonly binary: string;
  /** codexHookArgs(…) as the terminals get them. */
  readonly args: readonly string[];
  readonly env?: NodeJS.ProcessEnv;
  readonly timeoutMs?: number;
  readonly log?: (line: string) => void;
};

export type CodexConfigEdit = { readonly keyPath: string; readonly value: unknown; readonly mergeStrategy: "replace" };

const isRecord = (v: unknown): v is Json => Boolean(v && typeof v === "object" && !Array.isArray(v));

/** Computes the minimal `config/batchWrite` edits needed in `$CODEX_HOME/config.toml` so external apps
 *  (e.g. ChatGPT / Codex Desktop App) can resume sessions created by AgentSwitch (`default_permissions="agentswitch"`)
 *  without failing with `Could not load saved permission profile 'agentswitch'` (#7057).
 *  Only emits `[permissions.agentswitch]` when `default_permissions` is already explicitly configured and no
 *  `agentswitch` profile exists — never writes or alters `default_permissions`, so Codex's native `trust_level`,
 *  `sandbox_mode`, and `[sandbox_workspace_write]` defaults stay untouched (#7102). */
export function codexPermissionFallbackEdits(config: Json): CodexConfigEdit[] {
  const perms = isRecord(config.permissions) ? config.permissions : null;
  if (perms && perms.agentswitch !== undefined && perms.agentswitch !== null) return [];
  const existingDefault = typeof config.default_permissions === "string" && config.default_permissions.trim() ? config.default_permissions.trim() : null;
  if (!existingDefault) return [];
  return [{ keyPath: "permissions.agentswitch", value: { extends: ":read-only" }, mergeStrategy: "replace" }];
}

/** Extracts the CAS-guarded fallback write plan from `config/read({ includeLayers: true })`. Requires both the
 *  merged config and the user `config.toml` layer to have explicit top-level `default_permissions` with no existing
 *  `permissions.agentswitch`, plus a non-empty user layer `version` for `expectedVersion` (#7102, #7103). */
export function codexPermissionFallbackPlan(read: Json): { readonly edits: CodexConfigEdit[]; readonly expectedVersion: string } | null {
  const cfg = isRecord(read.config) ? read.config : null;
  if (!cfg || !Array.isArray(read.layers)) return null;
  const userLayer = read.layers.find((l): l is Json => isRecord(l) && isRecord(l.name) && l.name.type === "user" && !l.name.profile);
  if (!userLayer) return null;
  const expectedVersion = typeof userLayer.version === "string" && userLayer.version.trim() ? userLayer.version : null;
  const userCfg = isRecord(userLayer.config) ? userLayer.config : null;
  if (!expectedVersion || !userCfg) return null;
  if (!codexPermissionFallbackEdits(cfg).length) return null;
  const edits = codexPermissionFallbackEdits(userCfg);
  return edits.length ? { edits, expectedVersion } : null;
}

/** Whether the service's own Codex hooks are trusted, making them so once. */
export class CodexHookTrust {
  private state: "unknown" | "trusted" | "failed" = "unknown";
  private running: Promise<boolean> | null = null;
  private checkedAt = 0;
  /** A check stands this long for the launcher's `trusted`; a Codex terminal about to start always checks again
   *  (`fresh`): another AgentSwitch — a developer's copy — writes its own hashes under the same keys, and the user may
   *  edit the file, and a terminal started with hooks Codex does not trust stops at Codex's "Hooks need review". */
  static readonly FRESH_MS = 10 * 60_000;

  constructor(private readonly o: CodexHookTrustOptions) {}

  /** Trusted as far as this service knows (a failed or pending check is not). */
  get trusted(): boolean { return this.state === "trusted"; }

  /** Checks, and writes what is missing; a second call while one runs waits for it; a recent check stands unless
   *  `fresh`. True when all are trusted. */
  ensure(o: { fresh?: boolean; now?: number } = {}): Promise<boolean> {
    if (!o.fresh && this.state === "trusted" && (o.now ?? Date.now()) - this.checkedAt < CodexHookTrust.FRESH_MS) return Promise.resolve(true);
    // Not known again until this check ends: a terminal that cannot wait for it starts without the hooks, not with
    // hooks Codex may stop at.
    if (!this.running && o.fresh) this.state = "unknown";
    this.running ??= this.check().then(
      (ok) => { this.state = ok ? "trusted" : "failed"; this.checkedAt = Date.now(); return ok; },
      (err: Error) => { this.state = "failed"; (this.o.log ?? console.error)(`codex hooks: ${err.message}`); return false; },
    ).finally(() => { this.running = null; });
    return this.running;
  }

  private async check(): Promise<boolean> {
    const log = this.o.log ?? ((l: string) => console.error(l));
    const child = spawn(this.o.binary, [...this.o.args, "app-server"], { env: this.o.env ?? process.env, stdio: ["pipe", "pipe", "pipe"], cwd: tmpdir() });
    const client = new AppServerClient(child.stdin, child.stdout, async () => ({ decision: "decline" }), () => undefined);
    const timeout = this.o.timeoutMs ?? 20_000;
    try {
      await client.request("initialize", { clientInfo: { name: "agentswitch", version: "1" } }, timeout);
      client.notify("initialized");
      const listed = await client.request("hooks/list", { cwds: [tmpdir()] }, timeout);
      const hooks = ((listed.data as Json[] | undefined)?.[0]?.hooks as Json[] | undefined ?? []).filter((h) => h.source === "sessionFlags");
      if (hooks.length !== CODEX_HOOK_EVENTS.length) throw new Error(`Codex lists ${hooks.length} of the ${CODEX_HOOK_EVENTS.length} hooks (too old for hooks?)`);
      const untrusted = hooks.filter((h) => h.trustStatus !== "trusted");
      if (untrusted.length) {
        await client.request("config/batchWrite", {
          edits: untrusted.map((h) => ({ keyPath: `hooks.state.${JSON.stringify(String(h.key))}.trusted_hash`, value: String(h.currentHash), mergeStrategy: "replace" })),
        }, timeout);
        const again = await client.request("hooks/list", { cwds: [tmpdir()] }, timeout);
        const still = ((again.data as Json[] | undefined)?.[0]?.hooks as Json[] | undefined ?? []).filter((h) => h.source === "sessionFlags" && h.trustStatus !== "trusted");
        if (still.length) throw new Error(`${still.length} hooks still not trusted after writing their hashes`);
        log(`codex hooks: trusted ${untrusted.length} in the user's Codex config`);
      }
      await this.ensurePermissionFallback(client, timeout, log);
      return true;
    } finally {
      client.fail(new Error("done"));
      child.kill("SIGKILL");
    }
  }

  /** Ensures `[permissions.agentswitch]` exists in `$CODEX_HOME/config.toml` as a least-privilege fallback when
   *  the user's config already opts into explicit `default_permissions`, so sessions started by AgentSwitch can be
   *  resumed later in ChatGPT / Codex Desktop App (#7057). Guards the write with the user layer's `expectedVersion`
   *  so concurrent edits are never overwritten (#7103), and never writes `default_permissions` (#7102). Best-effort:
   *  never fails hook trust on older Codex versions or concurrent conflicts. */
  private async ensurePermissionFallback(client: AppServerClient, timeout: number, log: (line: string) => void): Promise<void> {
    try {
      const read = await client.request("config/read", { includeLayers: true }, timeout);
      const plan = codexPermissionFallbackPlan(read);
      if (!plan) return;
      await client.request("config/batchWrite", { edits: plan.edits, expectedVersion: plan.expectedVersion }, timeout);
      log("codex permissions: added fallback permissions.agentswitch for external app resume");
    } catch (err) {
      log(`codex permissions: skipped fallback (${err instanceof Error ? err.message : String(err)})`);
    }
  }
}

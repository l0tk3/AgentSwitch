/** Profiles over HTTP (docs/profiles-v0.md §3): every agent's list with its current one; a new one, one removed, a
 *  profile's colour — on this Mac only; which one is current, a profile's own proxy (§4.2: its password a ciphertext,
 *  as from the Mac) and that proxy's exit checked — from a paired device too. */

import type { Hono } from "hono";
import { CODEX_COPYABLE, codexAuthProblem, DEFAULT_PROFILE } from "../profiles/store.js";
import { z } from "zod";
import { checkedProxy, ExitError, ExitPool } from "../browser/exits.js";
import { remoteCaller } from "../core/caller.js";
import { apiAddress, PROFILE_AGENTS, PROFILE_COLORS, ProfileError, WIRE_AGENTS, type ProfileAgent, type ProfileProxy, type ProfileStore } from "../profiles/store.js";
import { SessionKeyError } from "../browser/sessionKey.js";
import { WIRES } from "../core/wire.js";
import { ApiKeyError } from "../profiles/apiKeys.js";
import { parseBody, type ApiDeps } from "./shared.js";

const Agent = z.enum(PROFILE_AGENTS);
const CopyNames = z.array(z.string().min(1).max(200)).max(200);
const Copies = z.object({ skills: CopyNames.optional(), mcpServers: CopyNames.optional(), commands: CopyNames.optional(), agents: CopyNames.optional(), plugins: CopyNames.optional(), instructions: z.boolean().optional(), preferences: z.boolean().optional(), statusLine: z.boolean().optional() });
/** How a profile that pays by a key reaches its model: the key (a ciphertext), another address, a model's name. */
const Api = z.object({ key: z.string().max(4000).optional(), baseUrl: z.string().max(300).nullable().optional(), model: z.string().max(120).nullable().optional(),
  /** The API the address speaks, for the agents that can speak several (OpenCode, pi, Grok); absent: Chat Completions, or the one it has. */
  wire: z.enum(WIRES).optional(),
  /** Keep a model the address does not list (a relay that serves more than it lists). */
  force: z.boolean().optional() });
const wireFor = (agent: ProfileAgent, wire: (typeof WIRES)[number] | undefined) => (WIRE_AGENTS.has(agent) ? { wire: wire ?? "chat" as const } : {});
const failed = (err: unknown): { status: 400 | 404 | 409; error: string } =>
  err instanceof ProfileError ? { status: err.code === "not_found" ? 404 : err.code === "conflict" ? 409 : 400, error: err.message } : { status: 400, error: (err as Error).message };

export function mountProfiles(app: Hono<any>, deps: ApiDeps): void {
  const store = deps.profiles;
  if (!store) return;

  app.get("/profiles/claude-code/copy-options", (c) => c.json(store.copyOptions()));
  app.get("/profiles/codex/copy-options", (c) => c.json({ items: store.codexCopyOptions() }));
  // What a profile of its own holds beside what `Default` offers, and changing it after it was made (§3.8).
  app.get("/profiles/claude-code/:id/copies", (c) => {
    try { return c.json(store.copiesOf(c.req.param("id"))); } catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
  });
  app.put("/profiles/claude-code/:id/copies", async (c) => {
    const body = await parseBody(c, z.object({ add: Copies.optional(), remove: Copies.optional() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { return c.json(store.changeCopies(c.req.param("id"), body.data)); } catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
  });
  app.get("/profiles", (c) => c.json({ agents: store.all() }));
  app.put("/profiles/codex/:id/auth", async (c) => {
    const body = await parseBody(c, z.object({ content: z.string().min(2).max(131072), endTerminals: z.boolean().optional() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    const id = c.req.param("id");
    if (!store.nameOf("codex", id)) return c.json({ error: "no such profile" }, 404);
    // A Codex that runs keeps the sign-in it started with and writes it back when it renews it: the file is replaced
    // only with none running under the profile. `endTerminals` (the sheet's `End Terminals and Save`, 2026-11-22):
    // they are ended first — their conversations stay in the list to go on with — and the file is written then.
    const host = deps.terminals?.host;
    const using = () => host?.list().filter((t) => t.harness === "codex" && (t.profile?.id ?? DEFAULT_PROFILE) === id && t.status !== "exited") ?? [];
    if (using().length && body.data.endTerminals) {
      // The text is looked at before anything is ended: a file that would be refused ends nothing.
      const problem = codexAuthProblem(body.data.content);
      if (problem) return c.json({ error: problem }, 400);
      await Promise.all(using().map((t) => host!.stopped(t.id).catch(() => undefined)));
      if (using().length) return c.json({ error: "终端尚未退出，请稍后重试。", terminalsInUse: using().length }, 409);
    }
    if (using().length) return c.json({ error: "请先结束使用这个 Profile 的 Codex 终端，再替换登录信息。", terminalsInUse: using().length }, 409);
    try { store.setCodexAuth(id, body.data.content); return c.json({ agents: store.all() }); }
    catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
  });
  // A Codex profile made before profiles had folders of their own, given one now (user #858): only when the user asks,
  // and with no terminal running under it — its thread is being written where it is. `carry`: what of the Mac's own
  // Codex it takes a copy of; `endTerminals` as above.
  app.post("/profiles/codex/:id/isolate", async (c) => {
    const body = await parseBody(c, z.object({ carry: z.array(z.enum(CODEX_COPYABLE)).max(CODEX_COPYABLE.length).default([]), endTerminals: z.boolean().optional() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    const id = c.req.param("id");
    if (!store.nameOf("codex", id)) return c.json({ error: "no such profile" }, 404);
    const host = deps.terminals?.host;
    const using = () => host?.list().filter((t) => t.harness === "codex" && (t.profile?.id ?? DEFAULT_PROFILE) === id && t.status !== "exited") ?? [];
    if (using().length && body.data.endTerminals) {
      await Promise.all(using().map((t) => host!.stopped(t.id).catch(() => undefined)));
      if (using().length) return c.json({ error: "终端尚未退出，请稍后重试。", terminalsInUse: using().length }, 409);
    }
    if (using().length) return c.json({ error: "请先结束使用这个 Profile 的 Codex 终端，再改成独立目录。", terminalsInUse: using().length }, 409);
    try { const { moved } = store.isolateCodex(id, body.data.carry); return c.json({ moved, agents: store.all() }); }
    catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
  });
  app.get("/profiles/health", (c) => c.json({ health: deps.profileHealth?.current() ?? {} }));
  app.post("/profiles/:agent/:id/health", async (c) => {
    const agent = Agent.safeParse(c.req.param("agent"));
    if (!agent.success) return c.json({ error: "no such agent" }, 404);
    if (!deps.profileHealth) return c.json({ error: "health checks unavailable" }, 503);
    try { return c.json(await deps.profileHealth.check(agent.data, c.req.param("id"))); }
    catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
  });

  app.post("/profiles/claude-code/default/reset-identity", async (c) => {
    if (remoteCaller(c.env)) return c.json({ error: "identity is reset on the Mac" }, 403);
    if (deps.terminals?.host.list().some((t) => t.harness === "claude-code" && (!t.profile || t.profile.id === "default") && t.status !== "exited"))
      return c.json({ error: "请先结束使用 Default 的 Claude 终端，再重置身份信息。" }, 409);
    try { store.resetDefaultIdentity(); }
    catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
    // The sign-in goes with the identity (user, 2026-11-22): on a Mac it is in the keychain, not in the file above.
    await deps.forgetClaudeLogin?.(null);
    return c.json({ agents: store.all() });
  });

  app.post("/profiles/current", async (c) => {
    const body = await parseBody(c, z.object({ agent: Agent, id: z.string().min(1).max(40) }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { store.setCurrent(body.data.agent, body.data.id); } catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
    return c.json({ agents: store.all() });
  });

  app.post("/profiles", async (c) => {
    const body = await parseBody(c, z.object({ agent: Agent, name: z.string().min(1).max(80), kind: z.enum(["subscription", "api"]).default("subscription"), api: Api.optional(),
      /** true: Claude Code's telemetry on under it from the start; else it is off (§3.7). */ telemetry: z.boolean().optional(), sharedSkills: z.array(z.string().min(1).max(100)).max(100).default([]), copyFromDefault: Copies.optional(),
      /** A Codex account profile: what of the Mac's own Codex it is given a copy of (it has a folder all its own). */ copyCodex: z.array(z.enum(CODEX_COPYABLE)).max(CODEX_COPYABLE.length).optional() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    if (body.data.telemetry === false && body.data.agent !== "claude-code") return c.json({ error: "only Claude Code's telemetry can be turned off" }, 400);
    const isolation = body.data.agent === "claude-code" ? { ...body.data.copyFromDefault, skills: body.data.copyFromDefault?.skills ?? body.data.sharedSkills } : undefined;
    // As made, with its telemetry as asked.
    const made = (id: string) => {
      // Claude Code's telemetry is off under a new profile unless it is asked for (2026-11-22; it was on unless
      // refused): usage statistics, Datadog logs and the feature-flag service all carry what the machine is.
      if (body.data.agent === "claude-code" && body.data.telemetry !== true) store.setTelemetry(body.data.agent, id, false);
      return { profile: store.all()[body.data.agent].profiles.find((p) => p.id === id), agents: store.all() };
    };
    try {
      // One that pays by a key (§3.6) is made with it: the gate opens the ciphertext once first, for where it is sent.
      if (body.data.kind === "api") {
        if (!body.data.api?.key) return c.json({ error: "a profile that pays by a key needs the key" }, 400);
        if (!deps.apiKeys) return c.json({ error: "this service cannot keep an API key" }, 503);
        // Codex's has a folder of its own too (user #858), given the copies asked for (none unless asked).
        const profile = await deps.apiKeys.create(body.data.agent, body.data.name, { key: body.data.api.key.trim(), baseUrl: body.data.api.baseUrl?.trim() || undefined, model: body.data.api.model?.trim() || undefined, ...(wireFor(body.data.agent, body.data.api.wire)) }, body.data.api.force === true, isolation, body.data.agent === "codex" ? body.data.copyCodex ?? [] : undefined);
        return c.json(made(profile.id), 201);
      }
      // A Codex profile that signs in with an account is made with a folder all its own (2026-11-22), as Claude Code's are.
      const profile = store.create(body.data.agent, body.data.name, body.data.kind, undefined, isolation, body.data.agent === "codex" ? body.data.copyCodex ?? [] : undefined);
      return c.json(made(profile.id), 201);
    } catch (err) {
      if (err instanceof ApiKeyError) return c.json({ error: err.message }, 400);
      const f = failed(err); return c.json({ error: f.error }, f.status);
    }
  });

  // The models an address offers for a key, or what it said instead (docs/tui-v0.md §3): the settings screen's model
  // list and its connection test. The key is a ciphertext just sealed for the address, or the one a profile keeps;
  // nothing is kept. On this node only, as making and changing a profile is.
  app.post("/profiles/models", async (c) => {
    const body = await parseBody(c, z.object({ agent: Agent, baseUrl: z.string().max(300).nullable().optional(), key: z.string().max(4000).optional(), profile: z.string().min(1).max(40).optional(), wire: z.enum(WIRES).optional() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    if (!deps.apiKeys) return c.json({ error: "this service cannot keep an API key" }, 503);
    const typed = body.data.baseUrl?.trim();
    const baseUrl = typed ? apiAddress(typed) : undefined;
    if (baseUrl === null) return c.json({ error: "地址不是一个 http(s) 地址。" }, 400);
    try { return c.json(await deps.apiKeys.models(body.data.agent, { key: body.data.key?.trim() || undefined, profile: body.data.profile, baseUrl, ...(WIRE_AGENTS.has(body.data.agent) && body.data.wire ? { wire: body.data.wire } : {}) })); }
    catch (err) {
      if (err instanceof ApiKeyError) return c.json({ error: err.message }, 400);
      const f = failed(err); return c.json({ error: f.error }, f.status);
    }
  });

  // The key a profile pays by, where it is sent and the model it starts on (§3.6). `key` is a ciphertext sealed for
  // the address; null keeps the one it has. Terminals already open keep what they started with, but for the key:
  // they ask for it each time they need it.
  app.put("/profiles/:agent/:id/api", async (c) => {
    const agent = Agent.safeParse(c.req.param("agent"));
    if (!agent.success) return c.json({ error: "no such agent" }, 404);
    const body = await parseBody(c, Api.extend({ key: z.string().max(4000).nullable().default(null),
      /** `Default` alone: back to the Mac's own sign-in, the key forgotten. */ off: z.boolean().optional() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    if (body.data.off) {
      if (c.req.param("id") !== DEFAULT_PROFILE) return c.json({ error: "only Default goes back to the Mac's own sign-in" }, 400);
      try { store.clearDefaultApi(agent.data); } catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
      return c.json({ agents: store.all() });
    }
    if (!deps.apiKeys) return c.json({ error: "this service cannot keep an API key" }, 503);
    try { await deps.apiKeys.set(agent.data, c.req.param("id"), { key: body.data.key?.trim() || null, baseUrl: body.data.baseUrl?.trim() || undefined, model: body.data.model?.trim() || undefined, ...(WIRE_AGENTS.has(agent.data) && body.data.wire ? { wire: body.data.wire } : {}) }, body.data.force === true); }
    catch (err) {
      if (err instanceof ApiKeyError) return c.json({ error: err.message }, 400);
      const f = failed(err); return c.json({ error: f.error }, f.status);
    }
    return c.json({ agents: store.all() });
  });

  // A profile's own proxy (§4): set, changed or taken away. It is checked at once — where it lets traffic out is
  // kept with the profile, or that it does not is said; the proxy is kept either way (it may be down for now).
  app.put("/profiles/:agent/:id/proxy", async (c) => {
    const agent = Agent.safeParse(c.req.param("agent"));
    if (!agent.success) return c.json({ error: "no such agent" }, 404);
    const id = c.req.param("id"), key = exitKey(agent.data, id);
    const body = await parseBody(c, z.object({ server: z.string().max(300).nullable(), username: z.string().max(200).optional(), password: z.string().max(4000).optional(), keepPassword: z.boolean().optional() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    if (!deps.exits) return c.json({ error: "this service cannot give a profile a proxy" }, 503);
    try {
      if (body.data.server === null || !body.data.server.trim()) {
        store.setProxy(agent.data, id, null);
        await deps.profileBrowsers?.drop(key);
        await deps.exits.drop(key);
        return c.json({ agents: store.all() });
      }
      // No password typed and the same user as before: the ciphertext kept stays (it is never sent back to the screens).
      const before = store.proxyOf(agent.data, id);
      const password = body.data.password?.trim() || (body.data.keepPassword && before?.username === body.data.username?.trim() ? before?.password : undefined);
      const proxy = checkedProxy({ server: body.data.server, username: body.data.username, password });
      store.setProxy(agent.data, id, proxy);   // refuses one that is not there before anything listens for it
      const problem = await checked(store, deps.exits, agent.data, id, proxy);
      return c.json({ agents: store.all(), ...(problem ? { problem } : {}) });
    } catch (err) {
      if (err instanceof ExitError) return c.json({ error: err.message }, 400);
      const f = failed(err); return c.json({ error: f.error }, f.status);
    }
  });

  // What a profile's browser and terminals reach straight, past its proxy (§4.3): its rules from now on, `null` the
  // default (NetBird). Counts at the next request; nothing has to start again.
  app.put("/profiles/:agent/:id/direct", async (c) => {
    const agent = Agent.safeParse(c.req.param("agent"));
    if (!agent.success) return c.json({ error: "no such agent" }, 404);
    const body = await parseBody(c, z.object({ rules: z.array(z.string().max(300)).max(200).nullable() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    const id = c.req.param("id");
    try { store.setDirect(agent.data, id, body.data.rules); }
    catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
    deps.exits?.directChanged(exitKey(agent.data, id));
    return c.json({ agents: store.all() });
  });

  // A profile's claude.ai session key (§3.4): a ciphertext sealed for claude.ai, put into the profile's own browser as
  // that site's sign-in cookie; null forgets it. It is asked of the gate at once, and one that is not a session key
  // is refused.
  app.put("/profiles/:agent/:id/session-key", async (c) => {
    const agent = Agent.safeParse(c.req.param("agent"));
    if (!agent.success) return c.json({ error: "no such agent" }, 404);
    const body = await parseBody(c, z.object({ key: z.string().max(4000).nullable() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    if (!deps.sessionKeys) return c.json({ error: "this service cannot keep a session key" }, 503);
    try { await deps.sessionKeys.set(agent.data, c.req.param("id"), body.data.key?.trim() || null); }
    catch (err) {
      if (err instanceof SessionKeyError) return c.json({ error: err.message }, 400);
      const f = failed(err); return c.json({ error: f.error }, f.status);
    }
    return c.json({ agents: store.all() });
  });

  // Claude Code's telemetry under a profile (§3.7): on or off for the terminals started under it from now on.
  app.put("/profiles/:agent/:id/telemetry", async (c) => {
    const agent = Agent.safeParse(c.req.param("agent"));
    if (!agent.success) return c.json({ error: "no such agent" }, 404);
    const body = await parseBody(c, z.object({ on: z.boolean() }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { store.setTelemetry(agent.data, c.req.param("id"), body.data.on); } catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
    return c.json({ agents: store.all() });
  });

  // A profile's name (§3.3), changed on the Mac as making one is; the same rules hold it.
  app.put("/profiles/:agent/:id/name", async (c) => {
    const agent = Agent.safeParse(c.req.param("agent"));
    if (!agent.success) return c.json({ error: "no such agent" }, 404);
    const body = await parseBody(c, z.object({ name: z.string().min(1).max(80) }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { store.rename(agent.data, c.req.param("id"), body.data.name); } catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
    return c.json({ agents: store.all() });
  });

  // A profile's colour (§3.2): the dot its terminals are marked with on every screen.
  app.put("/profiles/:agent/:id/color", async (c) => {
    const agent = Agent.safeParse(c.req.param("agent"));
    if (!agent.success) return c.json({ error: "no such agent" }, 404);
    const body = await parseBody(c, z.object({ color: z.enum(PROFILE_COLORS) }));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { store.setColor(agent.data, c.req.param("id"), body.data.color); } catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
    // The terminals already open under it change their dot with it.
    deps.terminals?.host.recolor(agent.data, c.req.param("id"), body.data.color);
    return c.json({ agents: store.all() });
  });

  // Where a profile's proxy lets traffic out, asked now.
  app.post("/profiles/:agent/:id/check", async (c) => {
    const agent = Agent.safeParse(c.req.param("agent"));
    if (!agent.success) return c.json({ error: "no such agent" }, 404);
    const id = c.req.param("id"), proxy = store.proxyOf(agent.data, id);
    if (!proxy || !deps.exits) return c.json({ error: "这个配置没有自己的代理。" }, 404);
    const problem = await checked(store, deps.exits, agent.data, id, proxy);
    return c.json({ agents: store.all(), ...(problem ? { problem } : {}) });
  });

  app.delete("/profiles/:agent/:id", async (c) => {
    const agent = Agent.safeParse(c.req.param("agent"));
    if (!agent.success) return c.json({ error: "no such agent" }, 404);
    const id = c.req.param("id");
    // A terminal still running under it keeps its folder in use.
    if (deps.terminals?.host.list().some((t) => t.harness === agent.data && t.profile?.id === id && t.status !== "exited")) return c.json({ error: "有终端还在用这个配置：先结束它们。" }, 409);
    // Its sign-in is not in its folder on a Mac but in the keychain, named after the folder: asked for before the
    // folder goes, put away once it has.
    const claudeHome = agent.data === "claude-code" && id !== "default" ? store.homeOf("claude-code", id) : null;
    try { store.remove(agent.data, id); } catch (err) { const f = failed(err); return c.json({ error: f.error }, f.status); }
    // Its browser goes with it, the folders too: the sign-ins in them were that profile's.
    void deps.profileBrowsers?.remove(exitKey(agent.data, id));
    void deps.exits?.drop(exitKey(agent.data, id));
    if (claudeHome) await deps.forgetClaudeLogin?.(claudeHome);
    return c.json({ agents: store.all() });
  });
}

/** A profile's proxy asked where it lets traffic out, and the answer kept with the profile. What to say when it is
 *  not known: that nothing got out, or that it did but no lookup would name the address; null when it is known. */
async function checked(store: NonNullable<ApiDeps["profiles"]>, exits: ExitPool, agent: ProfileAgent, id: string, proxy: ProfileProxy): Promise<string | null> {
  try {
    const exit = await exits.check(exitKey(agent, id), proxy);
    store.setExit(agent, id, exit.ip ? { ...exit, checkedAt: Date.now() } : null);
    return exit.ip ? null : "代理是通的，但几个出口查询都没有给出地址，所以不知道从哪里出去。";
  } catch (err) {
    store.setExit(agent, id, null);
    return err instanceof ExitError ? err.message : "没有查到出口。";
  }
}

/** A profile's exit in the pool. */
export function exitKey(agent: string, id: string): string { return `${agent}.${id}`; }

/** Before profile `key`'s own browser is started: its proxy asked where it lets traffic out, as before a terminal is
 *  (docs/profiles-v0.md §5.3). Null when it does (or the key has no proxy to ask); else why nothing was opened. */
export async function browserExitProblem(deps: Pick<ApiDeps, "profiles" | "exits">, key: string, now: () => number = Date.now): Promise<string | null> {
  const p = profileOfKey(key);
  const proxy = p ? deps.profiles?.proxyOf(p.agent, p.id) ?? null : null;
  if (!p || !proxy || !deps.exits) return null;
  try {
    const exit = await deps.exits.check(key, proxy);
    deps.profiles!.setExit(p.agent, p.id, exit.ip ? { ...exit, checkedAt: now() } : null);
    return null;
  } catch (err) {
    deps.profiles!.setExit(p.agent, p.id, null);
    return `配置 ${deps.profiles!.nameOf(p.agent, p.id) ?? p.id} 的代理没有通，浏览器没有开：${err instanceof ExitError ? err.message : (err as Error).message}`;
  }
}

/** The profile a key stands for; null for what is not a key. */
export function profileOfKey(key: string): { agent: ProfileAgent; id: string } | null {
  const at = key.lastIndexOf(".");
  const agent = PROFILE_AGENTS.find((a) => a === key.slice(0, at));
  return agent && at > 0 ? { agent, id: key.slice(at + 1) } : null;
}

/** Whether `key` resolves to a profile that owns a browser of its own (docs/profiles-v0.md §5.5): every non-Default
 *  profile (including API-only ones like agy/opencode/pi that keep no separate agent home folder), Default for Claude
 *  Code / Codex, or any profile with its own proxy. */
export function profileBrowserSpec(
  profiles: Pick<ProfileStore, "homeOf" | "proxyOf" | "kindOf">,
  key: string,
): { readonly proxy: ProfileProxy | null } | null {
  const p = profileOfKey(key);
  if (!p) return null;
  const hasOwn =
    (["claude-code", "codex"].includes(p.agent) && p.id === DEFAULT_PROFILE)
    || (p.id !== DEFAULT_PROFILE && profiles.kindOf(p.agent, p.id) !== null)
    || profiles.homeOf(p.agent, p.id) !== null
    || profiles.proxyOf(p.agent, p.id) !== null;
  return hasOwn ? { proxy: profiles.proxyOf(p.agent, p.id) } : null;
}

/** What something about to start under profile `id` is given of its way out: for a profile without a proxy of its
 *  own, its own browser and nothing else; else — once the proxy has just said where it lets traffic out — the forwarder to send everything
 *  through and that place. A proxy that does not answer starts nothing: `refused` says why (docs/profiles-v0.md §4). */
export async function exitFor(deps: Pick<ApiDeps, "profiles" | "exits" | "profileBrowsers">, agent: ProfileAgent, id: string, name: string,
                              now: () => number = Date.now): Promise<{ proxy?: string; exit?: { ip: string; place: string | null }; browserKey?: string } | { refused: string; status: 502 | 503 }> {
  const proxy = deps.profiles?.proxyOf(agent, id) ?? null;
  const key = exitKey(agent, id);
  const isolated = deps.profiles?.all()[agent].profiles.find((p) => p.id === id)?.isolated;
  if (isolated && !deps.profileBrowsers?.of(key)) return { refused: `配置 ${name} 需要独立浏览器，但当前节点未启用浏览器服务。`, status: 503 };
  // No proxy of its own: it leaves as this Mac does. It has a browser of its own all the same (§5.5) — its sign-in
  // is not to land in a browser where somebody else is signed in — where that browser shows a window on this Mac
  // (one nobody can see is no place to sign in: then things stay as they were, the system's browser).
  if (!proxy) return isolated || deps.profileBrowsers?.of(key)?.visible() ? { browserKey: key } : {};
  if (!deps.exits) return { refused: `配置 ${name} 有自己的代理，这个服务用不了它。`, status: 503 };
  try {
    const exit = await deps.exits.check(key, proxy);
    // The proxy lets traffic out; where, when a lookup would say (none saying does not keep the terminal shut).
    deps.profiles!.setExit(agent, id, exit.ip ? { ...exit, checkedAt: now() } : null);
    // With a proxy of its own it has a browser of its own too, through the same forwarder (§5.1).
    return { proxy: ExitPool.url(await deps.exits.address(key, proxy)), ...(exit.ip ? { exit: { ip: exit.ip, place: exit.place } } : {}), browserKey: key };
  } catch (err) {
    deps.profiles!.setExit(agent, id, null);
    return { refused: `配置 ${name} 的代理没有通，终端没有开：${err instanceof ExitError ? err.message : (err as Error).message}`, status: 502 };
  }
}

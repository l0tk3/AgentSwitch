import type { ClaudeCopies } from "./claudeCopies.js";
/** The key a profile pays by (docs/profiles-v0.md §3.6): kept as a ciphertext of the gate's, sealed for the address it
 *  is sent to, and handed to the agent of a terminal under that profile when it asks — Claude Code through its
 *  `apiKeyHelper`, Codex through its provider's `auth` command (terminals/launch.ts, terminals/hookClient.ts `key`). It
 *  is in no file and in no environment: the plaintext is in this process for the moment the gate hands it over, and in
 *  the agent that sends it. Antigravity is the exception (§6.4): it reads its key from `GEMINI_API_KEY` and nowhere
 *  else, so the key asked for at its start is in that one program's environment, and in what it runs.
 *
 *  A terminal is not behind the credential gate (§8): the agent holds this key as it would one typed into its own
 *  settings. What the gate adds is that the key at rest is a ciphertext, and that it opens for one address only. */

import { fetchVia, requestVia, type ProxyWay } from "../util/viaProxy.js";
import { anthropicRoot, type Wire } from "../core/wire.js";
import { API_HOME, apiSite, type CodexCopy, type Profile, type ProfileAgent, type ProfileApi, type ProfileKind } from "./store.js";

/** The gate's answer for a ciphertext it may open for one of `sites` (browser/fill.ts `FillResolver`, as the service
 *  wires it). */
export type KeyResolver = (token: string, sites: readonly string[]) => Promise<{ readonly value: string }>;
/** A ciphertext of the gate's, as it is written. */
const CIPHERTEXT = /^(?:asv:1:|enc:v1:)[A-Za-z0-9_=-]{16,}$/;

/** The part of the profile store this needs. */
export type ApiKeyStore = {
  apiOf(agent: ProfileAgent, id: string): ProfileApi | null;
  setApi(agent: ProfileAgent, id: string, api: ProfileApi, seen?: number): void;
  noteModels(agent: ProfileAgent, id: string, baseUrl: string | undefined, models: readonly string[], seen: number): void;
  apiRev(agent: ProfileAgent, id: string): number;
  takesKey(agent: ProfileAgent, id: string): void;
  create(agent: ProfileAgent, name: string, kind: ProfileKind, api?: ProfileApi, isolation?: ClaudeCopies, codexCopies?: readonly CodexCopy[]): Profile;
};

export class ApiKeyError extends Error {}

/** What a key looks like at the least: one word, not a handful of characters. Vendors' and relays' keys differ. */
const KEY = /^\S{8,400}$/;

export type ProbeOptions = { /** The API it speaks, where the agent can speak several (store.ts `WIRE_AGENTS`). */ readonly wire?: Wire | undefined; readonly timeoutMs?: number | undefined; readonly signal?: AbortSignal | undefined };

export type ApiKeysOptions = {
  readonly store: ApiKeyStore;
  /** The gate's answer for a ciphertext; absent without the gate: no key can be kept or handed over. */
  readonly resolve?: KeyResolver | undefined;
  /** The models the address offers for this key (`listModels` by default); null when it would not say. */
  readonly models?: (agent: ProfileAgent, baseUrl: string | undefined, key: string, via?: ProxyWay | null) => Promise<readonly string[] | null>;
  /** What the address says when asked for its models (`probeModels` by default). */
  readonly probe?: (agent: ProfileAgent, baseUrl: string | undefined, key: string, via?: ProxyWay | null, opts?: ProbeOptions) => Promise<ModelProbe>;
  /** The way out of profile `id`'s own traffic (docs/profiles-v0.md §4): the forwarder of its proxy, through which its
   *  address is asked for the models — as the agent under it sends the key; null for one with no proxy (asked straight
   *  from here). Absent: always straight. A profile not made yet has no proxy yet: asked straight, once. */
  readonly through?: (agent: ProfileAgent, id: string) => Promise<ProxyWay | null>;
  /** The models the agent's own program names under a key, where those are not the address's names (Antigravity:
   *  models/agyModels.ts `listAgyKeyModels`); null: the address's list stands. */
  readonly own?: (agent: ProfileAgent) => Promise<readonly string[] | null>;
};

const MODELS_TIMEOUT_MS = 8_000;
/** The fetch an address is asked with: straight, or through a profile's forwarder. */
const fetching = (via: ProxyWay | null | undefined, timeoutMs = MODELS_TIMEOUT_MS): typeof fetch =>
  (via ? (fetchVia(via, timeoutMs) as unknown as typeof fetch) : fetch);

/** What an address said when asked for its models with a key: the models; that it refused the key (401, 403); that it
 *  has no list (404, or an answer without one); another status; or that it could not be reached at all. */
export type ModelProbe =
  | { readonly models: readonly string[]; /** With the program's own names (Antigravity): the address itself listed none. */ readonly unlisted?: true;
      /** The address the list came from when it is not the one given: the given one with `/v1` after it (user #836). */ readonly baseUrl?: string }
  | { readonly refused: number }
  | { readonly unlisted: true }
  | { readonly status: number }
  | { readonly unreachable: string }
  /** It answered with a web page, not the API (a relay's site answers every path it does not know with its page). */
  | { readonly page: true };

/** Two ways of writing the same address: with a slash at its end or without. */
const sameUrl = (a: string | undefined, b: string | undefined): boolean => (a ?? "").replace(/\/+$/, "") === (b ?? "").replace(/\/+$/, "");

/** Said of an address that answers with a web page. */
export const PAGE_NOT_API = "这个地址返回的是网页，不是 API。请检查地址（OpenAI 风格的地址通常以 /v1 结尾）。";

/** The models an address lists for a key — Anthropic's `GET /v1/models` (`x-api-key` and a bearer, as Claude Code sends
 *  the key), OpenAI's `GET <base>/models` — or what it said instead (the settings screen's model list and its
 *  connection test, `POST /profiles/models`). */
export async function probeModels(agent: ProfileAgent, baseUrl: string | undefined, key: string, via: ProxyWay | null | typeof fetch = null, opts?: ProbeOptions): Promise<ModelProbe> {
  const timeoutMs = opts?.timeoutMs ?? MODELS_TIMEOUT_MS;
  const fetchImpl = typeof via === "function" ? via : fetching(via, timeoutMs);
  const base = (baseUrl ?? API_HOME[agent] ?? "").replace(/\/+$/, "");
  if (!base) return { unlisted: true };
  const said = await probeAt(agent, base, key, fetchImpl, opts);
  // An OpenAI-style address written without its `/v1` (user #836: `https://relay.example/`): Codex adds `/responses` to
  // what it is given, which such a relay answers with its web page. Where the address gave no list and its path names
  // no version, the same with `/v1` is asked; a list there is the address to use.
  if (agent !== "claude-code" && agent !== "agy" && opts?.wire !== "messages" && ("page" in said || "unlisted" in said || ("status" in said && said.status === 405)) && !/\/v\d+[a-z0-9]*$/i.test(new URL(base).pathname)) {
    const again = await probeAt(agent, `${base}/v1`, key, fetchImpl, opts);
    if ("models" in again) return { ...again, baseUrl: `${base}/v1` };
  }
  return said;
}

/** Result of a relay reachability check (`ApiKeys.reach`):
 *  - `reachable: true`: the endpoint returned an HTTP status (headers arrived; body is not read).
 *  - `reachable: false`: the network request to the endpoint timed out or failed to connect.
 *  - `indeterminate`: cancelled, or local preparation (proxy setup / key decryption) failed or timed out before a
 *    request could be sent — never blames the relay address or bypasses the profile's proxy. */
export type RelayReach =
  | { readonly reachable: true; readonly status: number }
  | { readonly reachable: false; readonly reason: string }
  | { readonly indeterminate: string };

/** Races `p` against `signal` so preparation steps cannot outlive the caller's deadline or abort. */
function raceSignal<T>(p: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) { p.catch(() => undefined); return Promise.reject(signal.reason ?? new Error("aborted")); }
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => reject(signal.reason ?? new Error("aborted"));
    signal.addEventListener("abort", onAbort, { once: true });
    p.then(
      (v) => { signal.removeEventListener("abort", onAbort); resolve(v); },
      (e) => { signal.removeEventListener("abort", onAbort); reject(e); },
    );
  });
}

function endpointOf(agent: ProfileAgent, base: string, key: string, wire?: Wire): { readonly url: string; readonly headers: Record<string, string> } {
  // Gemini's: `GET <base>/v1beta/models`, the key in `x-goog-api-key` as Antigravity sends it; `{ models: [{ name: "models/<id>" }] }`.
  const anthropic = agent === "claude-code" || wire === "messages";
  const url = anthropic ? `${agent === "claude-code" ? base : anthropicRoot(base)}/v1/models?limit=1000` : agent === "agy" ? `${base.replace(/\/v1beta$/i, "")}/v1beta/models?pageSize=1000` : `${base}/models`;
  const headers: Record<string, string> = !key ? {}
    : anthropic ? { "x-api-key": key, authorization: `Bearer ${key}`, "anthropic-version": "2023-06-01" }
    : agent === "agy" ? { "x-goog-api-key": key } : { authorization: `Bearer ${key}` };
  return { url, headers };
}

/** Checks whether `baseUrl` answers with any HTTP status at all (terminals/host.ts stuck `Loading...`). Resolves as
 *  soon as response headers arrive on both direct and proxied paths — never waiting for the full body or parsing a
 *  model list — and follows no redirects. */
export async function probeReach(agent: ProfileAgent, baseUrl: string | undefined, key: string, via: ProxyWay | null | typeof fetch = null, opts?: ProbeOptions): Promise<{ readonly status: number } | { readonly unreachable: string }> {
  const base = (baseUrl ?? API_HOME[agent] ?? "").replace(/\/+$/, "");
  if (!base) return { unreachable: "no base url" };
  const { url, headers } = endpointOf(agent, base, key, opts?.wire);
  const timeoutMs = opts?.timeoutMs ?? MODELS_TIMEOUT_MS;
  const timeout = AbortSignal.timeout(timeoutMs);
  const signal = opts?.signal ? AbortSignal.any([timeout, opts.signal]) : timeout;
  if (via && typeof via !== "function") {
    try {
      const { status } = await requestVia(new URL(url), via, { headers, timeoutMs, signal, headersOnly: true });
      return { status };
    } catch (err) {
      return { unreachable: (err as Error).message };
    }
  }
  const fetchImpl = typeof via === "function" ? via : fetch;
  let res: Response;
  try { res = await fetchImpl(url, { headers, redirect: "manual", signal }); }
  catch (err) { return { unreachable: (err as Error).message }; }
  void res.body?.cancel().catch(() => undefined);
  return { status: res.status };
}

async function probeAt(agent: ProfileAgent, base: string, key: string, fetchImpl: typeof fetch, opts?: ProbeOptions): Promise<ModelProbe> {
  const { url, headers } = endpointOf(agent, base, key, opts?.wire);
  const timeout = AbortSignal.timeout(opts?.timeoutMs ?? MODELS_TIMEOUT_MS);
  const signal = opts?.signal ? AbortSignal.any([timeout, opts.signal]) : timeout;
  let res: Response;
  // No redirect is followed: node's fetch keeps `x-api-key` across one to another host (Authorization it drops), and
  // the key was sealed for this address alone. A 3xx is reported as the status it is.
  try { res = await fetchImpl(url, { headers, redirect: "manual", signal }); }
  catch (err) { return { unreachable: (err as Error).message }; }
  if (res.status === 401 || res.status === 403) { void res.body?.cancel().catch(() => undefined); return { refused: res.status }; }
  if (res.status === 404) { void res.body?.cancel().catch(() => undefined); return { unlisted: true }; }
  if (!res.ok) { void res.body?.cancel().catch(() => undefined); return { status: res.status }; }
  let text: string;
  try { text = await res.text(); } catch { return { unlisted: true }; }
  // A page, not the API: by what it says it is, or by what it starts with.
  if (/text\/html/i.test(res.headers.get("content-type") ?? "") || /^\s*</.test(text)) return { page: true };
  try {
    const body = JSON.parse(text) as { data?: unknown; models?: unknown };
    const data = agent === "agy" ? body.models : body.data;
    if (!Array.isArray(data)) return { unlisted: true };
    const ids = data.map((m) => (m && typeof m === "object" ? (agent === "agy" ? (m as { name?: unknown }).name : (m as { id?: unknown }).id) : null))
      .filter((id): id is string => typeof id === "string").map((id) => (agent === "agy" ? id.replace(/^models\//, "") : id)).filter(Boolean);
    return ids.length ? { models: ids } : { unlisted: true };
  } catch { return { unlisted: true }; }
}

/** The models an address lists for a key, or null when it lists none (a relay without the route, an address that is
 *  down): then a model is not checked. */
export async function listModels(agent: ProfileAgent, baseUrl: string | undefined, key: string, via: ProxyWay | null | typeof fetch = null): Promise<readonly string[] | null> {
  const said = await probeModels(agent, baseUrl, key, via);
  return "models" in said ? said.models : null;
}

/** The model `offered` lists that `model` was likely meant to be — another spelling of it (`.` for `-`, a case), or
 *  one a few characters off — or null when it is nothing like any of them (an alias such as `opus`, a dated name, one
 *  a relay serves without listing). */
export function nearModel(model: string, offered: readonly string[]): string | null {
  const norm = (m: string) => m.toLowerCase().replace(/[._\s]/g, "-");
  return offered.find((m) => norm(m) === norm(model))
    ?? [...offered].sort((a, b) => distance(norm(a), norm(model)) - distance(norm(b), norm(model))).find((m) => distance(norm(m), norm(model)) <= 3)
    ?? null;
}

/** What to say of `model` when `offered` does not list it: the one it was likely meant to be, and some others. */
export function unknownModel(model: string, offered: readonly string[]): string {
  const near = nearModel(model, offered);
  const some = offered.slice(0, 8).join("、");
  return `这个地址没有模型 ${model}${near ? `，是不是 ${near}` : ""}？它列出的有：${some}${offered.length > 8 ? " 等" : ""}。`;
}

function distance(a: string, b: string): number {
  const row = Array.from({ length: b.length + 1 }, (_, i) => i);
  for (let i = 1; i <= a.length; i++) {
    let prev = row[0]!;
    row[0] = i;
    for (let j = 1; j <= b.length; j++) {
      const was = row[j]!;
      row[j] = Math.min(row[j]! + 1, row[j - 1]! + 1, prev + (a[i - 1] === b[j - 1] ? 0 : 1));
      prev = was;
    }
  }
  return row[b.length]!;
}

export class ApiKeys {
  constructor(private readonly o: ApiKeysOptions) {}

  /** A new profile that pays by `api.key`, a ciphertext sealed for where the key is sent. Refused before anything is
   *  made when the gate will not open it for that address. */
  async create(agent: ProfileAgent, name: string, api: ProfileApi, force = false, isolation?: ClaudeCopies, codexCopies?: readonly CodexCopy[]): Promise<Profile> {
    const key = await this.open(agent, api.key, api.baseUrl);
    if (force) return this.o.store.create(agent, name, "api", api, isolation, codexCopies);
    const at = await this.address(agent, api.baseUrl, key, null, api.wire);
    await this.offered(agent, at.models, api.model);
    return this.o.store.create(agent, name, "api", { ...api, baseUrl: at.baseUrl, ...(at.models ? { models: at.models } : {}) }, isolation, codexCopies);
  }

  /** What the address says before it is kept: refused when it answers with a web page; the address with `/v1` added
   *  when that is where the API is (`probeModels`); and the models it lists, when it lists them. An address that could
   *  not be asked (down, a status) is kept as it was given, as before. */
  private async address(agent: ProfileAgent, baseUrl: string | undefined, key: string, via: ProxyWay | null, wire?: Wire): Promise<{ baseUrl: string | undefined; models: readonly string[] | undefined }> {
    if (this.o.models && !this.o.probe) return { baseUrl, models: (await this.o.models(agent, baseUrl, key, via)) ?? undefined };
    const said = await (this.o.probe ?? probeModels)(agent, baseUrl, key, via, ...(wire ? [{ wire }] : []));
    if ("page" in said) throw new ApiKeyError(PAGE_NOT_API);
    if (!("models" in said)) return { baseUrl, models: undefined };
    return { baseUrl: said.baseUrl ?? baseUrl, models: said.unlisted ? undefined : said.models };
  }

  /** A model the address does not list is refused when it is plainly another spelling of one it lists, or a few
   *  characters off one (`nearModel`), saying which; one nothing like any of them is kept — an alias (`opus`), a dated
   *  name, one a relay serves without listing: the Mac's and the iPhone's screens send no `force`, and a check that
   *  refuses what works is no help. `force`: kept whatever the list. Not checked when the address lists none. */
  private async offered(agent: ProfileAgent, listed: readonly string[] | undefined, model: string | undefined): Promise<void> {
    if (!model) return;
    const list = (await this.o.own?.(agent).catch(() => null)) ?? listed ?? null;
    if (list && !list.includes(model) && nearModel(model, list)) throw new ApiKeyError(unknownModel(model, list));
  }

  /** `id`'s address and model from now on, and its key when one is given (`key` null: the one it has — which opens
   *  only while the address is on the site it was sealed for). The model is checked against the address when it
   *  changes, through the profile's own way out. */
  async set(agent: ProfileAgent, id: string, next: { readonly key: string | null; readonly baseUrl?: string | undefined; readonly model?: string | undefined; /** Absent: the one it has. */ readonly wire?: Wire | undefined }, force = false): Promise<void> {
    this.o.store.takesKey(agent, id);
    const kept = this.o.store.apiOf(agent, id), seen = this.o.store.apiRev(agent, id);
    const key = next.key ?? kept?.key;
    if (!key) throw new ApiKeyError("这个配置还没有 API key。");
    if (!next.key && apiSite(agent, next.baseUrl) !== apiSite(agent, kept?.baseUrl)) throw new ApiKeyError("地址换到了另一个站点，原来的 API key 是为原站点加密的，请一并填入新的。");
    const wire = next.wire ?? kept?.wire, spoken = wire ? { wire } : {};
    const plain = await this.open(agent, key, next.baseUrl);
    if (force) { const same = sameUrl(kept?.baseUrl, next.baseUrl) && wire === kept?.wire; this.o.store.setApi(agent, id, { key, baseUrl: next.baseUrl, model: next.model, ...spoken, ...(same && kept?.models ? { models: kept.models } : {}) }, seen); return; }
    // The address asked when the model or the address changes, or no list of it is kept yet (a key rotated alone is
    // not): corrected to `/v1` where that is the API, its list kept.
    const sameAddress = sameUrl(kept?.baseUrl, next.baseUrl) && wire === kept?.wire;
    const modelChanged = !!next.model && next.model !== kept?.model;
    const ask = modelChanged || !sameAddress || !kept?.models?.length;
    const at = ask ? await this.address(agent, next.baseUrl, plain, await this.way(agent, id), wire) : { baseUrl: next.baseUrl, models: undefined };
    if (next.model && (modelChanged || apiSite(agent, next.baseUrl) !== apiSite(agent, kept?.baseUrl))) await this.offered(agent, at.models, next.model);
    const models = at.models ?? (sameAddress ? kept?.models : undefined);
    this.o.store.setApi(agent, id, { key, baseUrl: at.baseUrl, model: next.model, ...spoken, ...(models ? { models } : {}) }, seen);
  }

  private async way(agent: ProfileAgent, id: string): Promise<ProxyWay | null> {
    return (await this.o.through?.(agent, id)) ?? null;
  }

  /** What the address says when asked for its models with a key: `key` a ciphertext just sealed for it (a profile not
   *  made yet), else the key profile `profile` keeps — which opens only while the address is on the site it was sealed
   *  for. Nothing is kept. */
  async models(agent: ProfileAgent, ask: { readonly key?: string | undefined; readonly profile?: string | undefined; readonly baseUrl?: string | undefined; readonly wire?: Wire | undefined }): Promise<ModelProbe> {
    let sealed = ask.key;
    /** How the profile pays as this is asked: the list is kept only while that stands. */
    const asKept = ask.profile ? this.o.store.apiOf(agent, ask.profile)?.key : undefined, seen = ask.profile ? this.o.store.apiRev(agent, ask.profile) : 0;
    if (!sealed && ask.profile) {
      const kept = this.o.store.apiOf(agent, ask.profile);
      if (!kept) throw new ApiKeyError("这个配置没有 API key。");
      if (apiSite(agent, ask.baseUrl) !== apiSite(agent, kept.baseUrl)) throw new ApiKeyError("地址换到了另一个站点，原来的 API key 是为原站点加密的，请一并填入新的。");
      sealed = kept.key;
    }
    const wire = ask.wire ?? (ask.profile ? this.o.store.apiOf(agent, ask.profile)?.wire : undefined);
    if (!sealed) throw new ApiKeyError("没有 API key。");
    const plain = await this.open(agent, sealed, ask.baseUrl);
    const said = await (this.o.probe ?? probeModels)(agent, ask.baseUrl, plain, ask.profile ? await this.way(agent, ask.profile) : null, ...(wire ? [{ wire }] : []));
    // A profile asked at the address it keeps: its list kept for its terminals, and the address corrected to `/v1`
    // where the list came from there (a profile saved before this check, user #836).
    if (ask.profile && "models" in said && !said.unlisted) {
      const kept = this.o.store.apiOf(agent, ask.profile);
      if (kept && sealed === asKept && sameUrl(kept.baseUrl, ask.baseUrl) && wire === kept.wire) this.o.store.noteModels(agent, ask.profile, said.baseUrl ?? kept.baseUrl, said.models, seen);
    }
    // The address answered (its list, or none): the models to choose from are the program's own names where it has them.
    if ("models" in said || "unlisted" in said) { const own = await this.o.own?.(agent).catch(() => null); if (own?.length) return { models: own, ...("unlisted" in said ? { unlisted: true as const } : {}) }; }
    return said;
  }

  /** Checks whether `baseUrl` answers with any HTTP status for `agent` (terminals/host.ts stuck `Loading...`): shares
   *  one total deadline and `signal` across local preparation (`through`, `resolve`) and the HTTP probe, resolving as
   *  soon as response headers arrive (never waiting for the full body, never running `own` or writing the store). If
   *  local preparation fails or times out, returns `indeterminate` without bypassing the profile's proxy or blaming
   *  the relay address; if the profile moved to another site, falls back to a keyless probe of `baseUrl`. */
  async reach(agent: ProfileAgent, ask: { readonly profile?: string | undefined; readonly baseUrl?: string | undefined }, opts?: ProbeOptions): Promise<RelayReach> {
    if (opts?.signal?.aborted) return { indeterminate: "aborted" };
    const totalMs = opts?.timeoutMs ?? MODELS_TIMEOUT_MS;
    if (totalMs <= 0) return { indeterminate: "timed out" };
    const deadline = Date.now() + totalMs;
    const ac = new AbortController();
    const timer = setTimeout(() => ac.abort(new Error("timed out")), totalMs);
    timer.unref?.();
    const onAbort = () => ac.abort(opts?.signal?.reason ?? new Error("aborted"));
    opts?.signal?.addEventListener("abort", onAbort, { once: true });
    try {
      let via: ProxyWay | null = null;
      if (ask.profile) {
        try { via = await raceSignal(this.way(agent, ask.profile), ac.signal); }
        catch (err) { return { indeterminate: err instanceof Error ? err.message : String(err) }; }
      }
      if (ac.signal.aborted) return { indeterminate: opts?.signal?.aborted ? "aborted" : "timed out" };
      let plain = "";
      if (ask.profile) {
        const kept = this.o.store.apiOf(agent, ask.profile);
        if (kept) {
          try {
            if (apiSite(agent, ask.baseUrl) === apiSite(agent, kept.baseUrl)) {
              plain = await raceSignal(this.open(agent, kept.key, ask.baseUrl), ac.signal);
            }
          } catch {
            if (ac.signal.aborted) return { indeterminate: opts?.signal?.aborted ? "aborted" : "timed out" };
            /* fall back to a keyless reachability probe for this terminal's address */
          }
        }
      }
      const remainingMs = deadline - Date.now();
      if (ac.signal.aborted || remainingMs <= 0) return { indeterminate: opts?.signal?.aborted ? "aborted" : "timed out" };
      if (this.o.probe) {
        try {
          const said = await raceSignal(this.o.probe(agent, ask.baseUrl, plain, via, { timeoutMs: remainingMs, signal: ac.signal }), ac.signal);
          if (opts?.signal?.aborted) return { indeterminate: "aborted" };
          if ("unreachable" in said) return { reachable: false, reason: said.unreachable };
          return { reachable: true, status: "status" in said ? said.status : "refused" in said ? said.refused : 200 };
        } catch (err) {
          if (opts?.signal?.aborted) return { indeterminate: "aborted" };
          return { reachable: false, reason: err instanceof Error ? err.message : String(err) };
        }
      }
      const said = await probeReach(agent, ask.baseUrl, plain, via, { timeoutMs: remainingMs, signal: ac.signal });
      if (opts?.signal?.aborted) return { indeterminate: "aborted" };
      if ("unreachable" in said) return { reachable: false, reason: said.unreachable };
      return { reachable: true, status: said.status };
    } finally {
      clearTimeout(timer);
      opts?.signal?.removeEventListener("abort", onAbort);
    }
  }

  /** The key itself, for the agent of a terminal under `id` to send. `sentTo`: the address that terminal was started
   *  with, which it goes on sending to: a profile moved to another site since has a key that is not for there
   *  (review #4712). A new key for the same site is given as it is. */
  async plain(agent: ProfileAgent, id: string, sentTo: string | undefined): Promise<string> {
    const kept = this.o.store.apiOf(agent, id);
    if (!kept) throw new ApiKeyError("这个配置没有 API key。");
    if (apiSite(agent, sentTo) !== apiSite(agent, kept.baseUrl)) throw new ApiKeyError("这个配置的地址换到了另一个站点，请重开这个终端。");
    return this.open(agent, kept.key, kept.baseUrl);
  }

  private async open(agent: ProfileAgent, sealed: string, baseUrl: string | undefined): Promise<string> {
    if (!CIPHERTEXT.test(sealed)) throw new ApiKeyError("API key 请以密文提供。");
    if (!this.o.resolve) throw new ApiKeyError("无法打开 API key（加密存储不可用）。");
    if (!baseUrl?.trim() && !API_HOME[agent]) throw new ApiKeyError("请填写地址。");
    let site: string;
    try { site = apiSite(agent, baseUrl?.trim() || undefined); } catch { throw new ApiKeyError("地址不是一个 http(s) 地址。"); }
    let value: string;
    try { value = (await this.o.resolve(sealed, [site])).value.trim(); }
    catch { throw new ApiKeyError(`这个 API key 打不开（它是为 ${new URL(site).host} 保存的），请重新填写。`); }
    if (!KEY.test(value)) throw new ApiKeyError("这不像一个 API key。");
    return value;
  }
}

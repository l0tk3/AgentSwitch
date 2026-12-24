/** mihomo's controller over its unix socket or loopback HTTP API (docs/clash-v0.md §1, §7.3): what is running — its
 *  mode, whether TUN is on, its groups, its node sets and rule sets — and what needs no reload: which member a group
 *  uses, toggling TUN, one node set or one rule set read again, how long a node takes to answer. */

import { request, type RequestOptions } from "node:http";

export type ClashEndpoint =
  | { readonly kind: "unix"; readonly socket: string; readonly secret?: string | undefined; readonly client?: string | undefined }
  | { readonly kind: "http"; readonly host: string; readonly port: number; readonly secret?: string | undefined; readonly client?: string | undefined };

export type ClashGroup = { readonly name: string; readonly type: string; readonly now: string | null; readonly members: readonly string[] };
export type ClashStatus = {
  readonly version: string; readonly mode: string; readonly tun: boolean;
  readonly groups: readonly ClashGroup[];
  /** Every node (not a group, not a built-in like DIRECT), by name: the subscription's own list, then its node sets'. */
  readonly nodes: readonly string[];
  /** Its node sets, each with its nodes in their order. A node of a set is reached through the set, not by
   *  `/proxies/<name>` (seen 2026-10-08: `Resource not found`). */
  readonly nodeSets: Readonly<Record<string, readonly string[]>>;
  /** The rule sets it has, each with how many rules it holds. */
  readonly ruleSets: Readonly<Record<string, number>>;
  /** Its proxy port on this Mac (`mixed-port`, else `port`); null: it listens on none. */
  readonly proxyPort: number | null;
};
/** A connection the core has open: where to, the rule it matched, and the way out it took — the node first, then
 *  each group above it. */
export type ClashConnection = { readonly host: string; readonly port: number; /** The port it came from on this Mac. */ readonly sourcePort: number;
  readonly rule: string; readonly payload: string; readonly chains: readonly string[]; readonly started: number };

const BUILT_IN = new Set(["Direct", "Reject", "RejectDrop", "Pass", "PassRule", "Compatible", "Dns"]);
const TIMEOUT_MS = 5_000, LOAD_TIMEOUT_MS = 20_000;
const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "::1"]);
const CONTROL_CHARS = /[\x00-\x1f\x7f]/;

/** Validates a Mihomo controller secret: printable non-empty string up to 256 chars with no CR/LF or control chars. */
export function isValidControllerSecret(raw: string): boolean {
  return raw.length > 0 && raw.length <= 256 && !CONTROL_CHARS.test(raw);
}

/** Strict parser for user-supplied custom controller addresses: loopback HTTP only (`http://127.0.0.1:9090`,
 *  `http://localhost:9090`, `http://[::1]:9090`, or `host:port` shorthand). Refuses non-loopback hosts, non-HTTP
 *  schemes, credentials in URL, paths, queries, fragments, and unix sockets to prevent SSRF. */
export function parseLoopbackController(raw: string): { readonly host: string; readonly port: number; readonly normalized: string } | null {
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > 256) return null;
  const candidate = /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(trimmed) ? trimmed : `http://${trimmed}`;
  let u: URL;
  try { u = new URL(candidate); } catch { return null; }
  if (u.protocol !== "http:" || u.username || u.password || (u.pathname && u.pathname !== "/") || u.search || u.hash) return null;
  const bareHost = u.hostname.replace(/^\[|\]$/g, "").toLowerCase();
  if (!LOOPBACK_HOSTS.has(bareHost)) return null;
  if (!u.port || !/^\d{1,5}$/.test(u.port)) return null;
  const port = Number(u.port);
  if (!Number.isInteger(port) || port < 1 || port > 65_535) return null;
  const shownHost = bareHost === "::1" ? "[::1]" : bareHost;
  return { host: bareHost, port, normalized: `http://${shownHost}:${port}` };
}

/** Parser for `external-controller` read from a local Clash/Mihomo client's config file: also maps wildcard binds
 *  (`:9090`, `0.0.0.0:9090`, `[::]:9090`) to `127.0.0.1:<port>`, while refusing any non-local remote host. */
export function parseConfigController(raw: string): { readonly host: string; readonly port: number; readonly normalized: string } | null {
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > 256) return null;
  if (/^:\d{1,5}$/.test(trimmed)) return parseLoopbackController(`127.0.0.1${trimmed}`);
  const wildcard = /^(?:http:\/\/)?(?:0\.0\.0\.0|\[::\]|::):(\d{1,5})\/?$/i.exec(trimmed);
  if (wildcard) return parseLoopbackController(`127.0.0.1:${wildcard[1]}`);
  return parseLoopbackController(trimmed);
}

/** Safe display label for a controller endpoint (never includes a secret). */
export function endpointAddress(endpoint: ClashEndpoint): string {
  if (endpoint.kind === "unix") return endpoint.socket;
  return `http://${endpoint.host === "::1" ? "[::1]" : endpoint.host}:${endpoint.port}`;
}

export class ClashController {
  private readonly target: ClashEndpoint;

  constructor(target: string | ClashEndpoint) {
    this.target = typeof target === "string" ? { kind: "unix", socket: target } : target;
  }

  async status(): Promise<ClashStatus> {
    const [version, configs, proxies, sets, sources] = await Promise.all([this.get("/version"), this.get("/configs"), this.get("/proxies"), this.get("/providers/rules").catch(() => ({})), this.get("/providers/proxies").catch(() => ({}))]);
    const ver = obj(version).version;
    const rawProxies = obj(proxies).proxies;
    if (typeof ver !== "string" || !ver.trim() || !isRecord(rawProxies)) {
      throw new Error("clash: endpoint is not a mihomo controller");
    }
    const all = rawProxies;
    const groups: ClashGroup[] = [], nodes: string[] = [];
    for (const [name, value] of Object.entries(all)) {
      const p = obj(value);
      if (Array.isArray(p.all)) groups.push({ name, type: String(p.type ?? ""), now: typeof p.now === "string" && p.now ? p.now : null, members: p.all.filter((m): m is string => typeof m === "string") });
      else if (!BUILT_IN.has(String(p.type ?? ""))) nodes.push(name);
    }
    // A node that comes from a node set of the subscription is listed there, not among the proxies (seen on
    // 2026-10-08: 42 nodes, none of them in /proxies). `Compatible` sets are the groups over again.
    const seen = new Set(nodes);
    const nodeSets: Record<string, string[]> = {};
    for (const [set, provider] of Object.entries(obj(obj(sources).providers))) {
      const p = obj(provider);
      if (p.vehicleType === "Compatible" || !Array.isArray(p.proxies)) continue;
      const members: string[] = nodeSets[set] = [];
      for (const node of p.proxies) {
        const n = obj(node);
        if (typeof n.name !== "string" || Array.isArray(n.all) || BUILT_IN.has(String(n.type ?? ""))) continue;
        members.push(n.name);
        if (!seen.has(n.name)) { seen.add(n.name); nodes.push(n.name); }
      }
    }
    const ruleSets = Object.fromEntries(Object.entries(obj(obj(sets).providers)).map(([name, v]) => [name, Number(obj(v).ruleCount) || 0]));
    const port = Number(obj(configs)["mixed-port"]) || Number(obj(configs).port) || 0;
    return { version: String(obj(version).version ?? ""), mode: String(obj(configs).mode ?? ""), tun: obj(obj(configs).tun).enable === true, groups, nodes, nodeSets, ruleSets, proxyPort: port > 0 ? port : null };
  }

  /** What the core has open now. */
  async connections(): Promise<ClashConnection[]> {
    const list = obj(await this.get("/connections")).connections;
    return (Array.isArray(list) ? list : []).map((c) => {
      const o = obj(c), m = obj(o.metadata);
      return { host: String(m.host || m.destinationIP || ""), port: Number(m.destinationPort) || 0, sourcePort: Number(m.sourcePort) || 0, rule: String(o.rule ?? ""), payload: String(o.rulePayload ?? ""),
        chains: Array.isArray(o.chains) ? o.chains.filter((x): x is string => typeof x === "string") : [], started: Date.parse(String(o.start ?? "")) || 0 };
    });
  }

  /** `group` uses `node` from now on (a group one chooses in by hand). */
  async select(group: string, node: string): Promise<void> {
    await this.send("PUT", `/proxies/${encodeURIComponent(group)}`, { name: node });
  }

  /** Toggle TUN mode live in the running core (`PATCH /configs {"tun":{"enable":bool}}`). */
  async setTun(enable: boolean): Promise<void> {
    await this.send("PATCH", "/configs", { tun: { enable } });
  }

  /** One rule set read again from where it comes from; nothing else is reloaded and no connection is closed. */
  async refreshRuleSet(name: string): Promise<void> {
    await this.send("PUT", `/providers/rules/${encodeURIComponent(name)}`);
  }

  /** One node set read again from where it comes from: the groups that use it have its nodes, in its order, at once. */
  async refreshNodeSet(name: string): Promise<void> {
    await this.send("PUT", `/providers/proxies/${encodeURIComponent(name)}`);
  }

  /** The core runs this configuration from now on (`PUT /configs` with the text itself, not forced: what did not
   *  change — its ports, TUN — is left as it is, open connections stay). One it cannot read is refused and what runs
   *  is untouched (seen 2026-11-11 on a core of its own: `400 … proxy [Nope] not found`, the groups as before); the
   *  error says what it said. */
  async load(text: string): Promise<void> {
    await this.send("PUT", "/configs?force=false", { path: "", payload: text }, LOAD_TIMEOUT_MS);
  }

  /** How long `node` of the node set `set` takes to answer `url` through it, in ms; null: it did not in `timeoutMs`. */
  async delay(set: string, node: string, url: string, timeoutMs: number): Promise<number | null> {
    try {
      const got = obj(await this.send("GET", `/providers/proxies/${encodeURIComponent(set)}/${encodeURIComponent(node)}/healthcheck?url=${encodeURIComponent(url)}&timeout=${timeoutMs}`, undefined, timeoutMs + 2_000));
      return typeof got.delay === "number" && got.delay > 0 ? got.delay : null;
    } catch { return null; }
  }

  private get(path: string): Promise<unknown> { return this.send("GET", path); }

  private send(method: string, path: string, body?: unknown, timeout: number = TIMEOUT_MS): Promise<unknown> {
    return new Promise((resolve, reject) => {
      const data = body === undefined ? null : JSON.stringify(body);
      const headers: Record<string, string> = {};
      if (data) {
        headers["content-type"] = "application/json";
        headers["content-length"] = String(Buffer.byteLength(data));
      }
      if (this.target.secret && isValidControllerSecret(this.target.secret)) headers.authorization = `Bearer ${this.target.secret}`;
      const base: RequestOptions = this.target.kind === "unix"
        ? { socketPath: this.target.socket }
        : { hostname: this.target.host, port: this.target.port };
      const req = request({ ...base, method, path, headers, timeout }, (res) => {
        const parts: Buffer[] = [];
        res.on("data", (c: Buffer) => parts.push(c));
        res.on("end", () => {
          const text = Buffer.concat(parts).toString("utf8");
          if ((res.statusCode ?? 0) >= 300) { reject(new Error(`clash: ${method} ${path} → ${res.statusCode} ${text.slice(0, 200)}`)); return; }
          try { resolve(text ? JSON.parse(text) : null); } catch { resolve(null); }
        });
        res.on("error", reject);
      });
      req.on("timeout", () => req.destroy(new Error("clash: no answer")));
      req.on("error", reject);
      req.end(data ?? undefined);
    });
  }
}

const isRecord = (v: unknown): v is Record<string, unknown> => Boolean(v && typeof v === "object" && !Array.isArray(v));
const obj = (v: unknown): Record<string, unknown> => (isRecord(v) ? v : {});

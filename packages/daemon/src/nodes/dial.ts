/** Connections to another node's remote listener (docs/mesh-v0.md §5.2): HTTPS held to the certificate the node was
 *  paired with. Its certificate is self-signed, so no authority is asked; the socket is handed to HTTP only after its
 *  certificate's SHA-256 has been compared with the pin — a request, and the token in it, never leaves on any other
 *  connection. Sockets are kept open between requests: a key typed into another node's terminal is one request.
 *
 *  Slow links (2026-11-29, user #801: 连接远程节点一直超时，tailscale 延迟可能有点大): over Tailscale's relays (DERP) a
 *  round trip can take a second or more, and a new connection is three of them (TCP, TLS, HTTP). So:
 *  - every wait grows with the node's measured round trip (`waitFor`: the larger of its base and a few round trips,
 *    up to a minute) — the bases themselves are 10 s to connect and 8 s for a probe;
 *  - an address that just failed is kept until it has failed `MISSES_TO_DROP` times running; a success clears that;
 *  - a node in use keeps a connection warm: `GET /healthz` every `WARM_EVERY_MS` on the socket kept open, so the next
 *    request does not pay for a new connection, and the round trip stays measured. */

import { createHash, timingSafeEqual } from "node:crypto";
import type { ClientRequestArgs, IncomingMessage } from "node:http";
import { Agent, request } from "node:https";
import { isIP } from "node:net";
import type { Duplex, Readable } from "node:stream";
import { connect } from "node:tls";
import { isAllowedSource } from "../remote/address.js";

/** Until a connection is up and its certificate checked (more on a slow link: `waitFor`). */
export const CONNECT_TIMEOUT_MS = 10_000;
/** One address's `GET /healthz` when looking for where a node answers (more on a slow link). */
export const PROBE_TIMEOUT_MS = 8_000;
/** A wait is at least this many of the node's round trips… */
const RTT_FACTOR = 6;
/** …and never more than this. */
const WAIT_CAP_MS = 60_000;
/** How many failures running before the address that last answered is let go. */
export const MISSES_TO_DROP = 3;
/** A node in use is sent a heartbeat this often, while it was used within `WARM_FOR_MS`. */
export const WARM_EVERY_MS = 15_000;
const WARM_FOR_MS = 5 * 60_000;
/** A round trip this long or longer is a slow link. */
export const SLOW_RTT_MS = 1_000;
/** An address that answered this recently is used without asking again. */
const REACH_TTL_MS = 30_000;
const MAX_JSON_BYTES = 4 * 1024 * 1024;
/** Tailscale's names for a node (`mac.tail1234.ts.net`): the one kind of host name a payload may carry. */
const TAILNET_NAME = /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\.ts\.net$/i;

/** True for an address this node may dial as another node: an IP in the networks the remote listener itself accepts
 *  (private, link-local, Tailscale, loopback), or a Tailscale name. A payload cannot send this node anywhere else. */
export function dialable(address: string): boolean {
  return isIP(address) ? isAllowedSource(address) : TAILNET_NAME.test(address);
}

export class PinMismatch extends Error {
  constructor(readonly host: string) { super(`the certificate at ${host} is not the one this node was paired with`); }
}

const fingerprintOf = (der: Buffer): Buffer => createHash("sha256").update(der).digest();

type Created = (err: Error | null, stream: Duplex) => void;

/** An https agent whose every socket has shown the pinned certificate before HTTP gets it. */
class PinnedAgent extends Agent {
  private readonly pin: Buffer;

  constructor(fingerprint: string, private readonly connectTimeout: () => number) {
    super({ keepAlive: true, maxSockets: 32 });
    this.pin = Buffer.from(fingerprint, "hex");
  }

  override createConnection(options: ClientRequestArgs, callback?: Created): Duplex | null | undefined {
    const host = String(options.host ?? "");
    const socket = connect({ host, port: Number(options.port), rejectUnauthorized: false, ALPNProtocols: ["http/1.1"], ...(isIP(host) ? {} : { servername: host }) });
    let settled = false;
    const settle = (err: Error | null): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      // Node reads only the error when there is one; the socket named beside it is already destroyed.
      if (err) { socket.destroy(); callback?.(err, socket); } else callback?.(null, socket);
    };
    const wait = this.connectTimeout();
    const timer = setTimeout(() => settle(new Error(`no answer from ${host} within ${wait} ms`)), wait);
    socket.once("secureConnect", () => {
      const cert = socket.getPeerX509Certificate();
      const shown = cert ? fingerprintOf(cert.raw) : Buffer.alloc(0);
      settle(shown.length === this.pin.length && timingSafeEqual(shown, this.pin) ? null : new PinMismatch(host));
    });
    socket.once("error", (err) => settle(err));
    return undefined;
  }
}

/** Where a node listens and what it must show. */
export type Target = { readonly host: string; readonly port: number; readonly fingerprint: string };

export type Sent = {
  readonly method: string;
  readonly path: string;
  readonly headers?: Readonly<Record<string, string>>;
  readonly body?: Buffer | Readable | null;
  /** Aborting it drops the request, and the response if one has begun. */
  readonly signal?: AbortSignal;
  /** Until the response's head; a body (an event stream) may go on as long as it likes. */
  readonly headTimeoutMs?: number;
  /** For a body sent as a stream: the longest it may stand still while it is sent — nothing more of it taken by the
   *  connection. A link that went quiet without closing (the other Mac asleep, a Wi-Fi left) takes what the system
   *  will buffer and then nothing. */
  readonly stallTimeoutMs?: number;
  /** For a body sent as a stream: once all of it is sent, how long the response's head may take, in place of what is
   *  left of `headTimeoutMs` (a file's answer follows its last byte). */
  readonly answerTimeoutMs?: number;
};

export type Reachable = { readonly fingerprint: string; readonly port: number; readonly last: string | null; readonly lan: readonly string[]; readonly tailnet: readonly string[] };

export type DialerOptions = {
  readonly connectTimeoutMs?: number;
  readonly now?: () => number;
  /** Tests: which addresses may be dialed (default `dialable`). */
  readonly allow?: (address: string) => boolean;
  /** Tests: the heartbeat's interval (0: none). */
  readonly warmEveryMs?: number;
};

export class Dialer {
  private readonly agents = new Map<string, PinnedAgent>();
  private readonly good = new Map<string, { readonly host: string; readonly at: number }>();
  /** Each node's round trip (ms), smoothed over the answers it gave. */
  private readonly rtts = new Map<string, number>();
  /** Failures running per node, since its last success. */
  private readonly misses = new Map<string, number>();
  /** The nodes in use: where they answer, and when they were last used. */
  private readonly warm = new Map<string, { target: Target; used: number; heard: number }>();
  private warmer: NodeJS.Timeout | null = null;
  private readonly now: () => number;
  private readonly allow: (address: string) => boolean;

  constructor(private readonly opts: DialerOptions = {}) {
    this.now = opts.now ?? Date.now;
    this.allow = opts.allow ?? dialable;
  }

  /** How long to wait on a node: `base`, or more on a link whose round trip is long. */
  waitFor(fingerprint: string, base: number): number {
    const rtt = this.rtts.get(fingerprint);
    return rtt === undefined ? base : Math.max(base, Math.min(WAIT_CAP_MS, Math.round(rtt * RTT_FACTOR)));
  }

  /** The address a node answered at last, while it is kept. */
  reachedAt(fingerprint: string): string | undefined { return this.good.get(fingerprint)?.host; }

  /** A node's round trip as last measured (ms); undefined until it answered. */
  rttOf(fingerprint: string): number | undefined { return this.rtts.get(fingerprint); }

  /** How many times running a node failed (0 since it last answered). */
  missesOf(fingerprint: string): number { return this.misses.get(fingerprint) ?? 0; }

  private heard(fingerprint: string, ms: number): void {
    const had = this.rtts.get(fingerprint);
    this.rtts.set(fingerprint, had === undefined ? ms : Math.round(had * 0.7 + ms * 0.3));
    this.misses.delete(fingerprint);
    const w = this.warm.get(fingerprint);
    if (w) w.heard = this.now();
  }

  /** A node used now (a request forwarded to it): kept warm for a while. */
  using(target: Target): void {
    const w = this.warm.get(target.fingerprint);
    this.warm.set(target.fingerprint, { target, used: this.now(), heard: w?.heard ?? 0 });
    if (this.warmer || (this.opts.warmEveryMs ?? WARM_EVERY_MS) <= 0) return;
    this.warmer = setInterval(() => this.heartbeat(), this.opts.warmEveryMs ?? WARM_EVERY_MS);
    this.warmer.unref();
  }

  /** One light request to each node in use that nothing else asked lately: the socket stays open, the round trip
   *  measured. A node unused for `WARM_FOR_MS` is let go. */
  heartbeat(): Promise<void> {
    const every = this.opts.warmEveryMs ?? WARM_EVERY_MS;
    const now = this.now();
    const beats: Promise<unknown>[] = [];
    for (const [fp, w] of this.warm) {
      if (now - w.used > WARM_FOR_MS) { this.warm.delete(fp); continue; }
      if (now - w.heard < every) continue;
      beats.push(this.json(w.target, "GET", "/healthz", { timeoutMs: PROBE_TIMEOUT_MS }).catch(() => this.forget(fp)));
    }
    if (!this.warm.size && this.warmer) { clearInterval(this.warmer); this.warmer = null; }
    return Promise.all(beats).then(() => undefined);
  }

  private agent(fingerprint: string): PinnedAgent {
    const have = this.agents.get(fingerprint);
    if (have) return have;
    const made = new PinnedAgent(fingerprint, () => this.waitFor(fingerprint, this.opts.connectTimeoutMs ?? CONNECT_TIMEOUT_MS));
    this.agents.set(fingerprint, made);
    return made;
  }

  /** One request to one address. Resolves with the response's head; its body is the caller's to read or destroy.
   *  A request that had nothing of its own to send and died on a socket kept from an earlier one — the other node
   *  closed it as this one was written — is made once more on a new socket. */
  async send(target: Target, sent: Sent): Promise<IncomingMessage> {
    if (!this.allow(target.host)) throw new Error(`${target.host} is not an address a node can be at`);
    try {
      return await this.once(target, sent);
    } catch (err) {
      const stale = (err as { reused?: boolean }).reused === true && ["ECONNRESET", "EPIPE"].includes((err as NodeJS.ErrnoException).code ?? "");
      if (!stale || (sent.body && !Buffer.isBuffer(sent.body)) || sent.signal?.aborted) throw err;
      return this.once(target, sent);
    }
  }

  private once(target: Target, sent: Sent): Promise<IncomingMessage> {
    return new Promise((resolve, reject) => {
      const req = request({ host: target.host, port: target.port, method: sent.method, path: sent.path, headers: { ...sent.headers }, agent: this.agent(target.fingerprint) });
      let timer = sent.headTimeoutMs ? setTimeout(() => req.destroy(new Error(`no answer from ${target.host} within ${sent.headTimeoutMs} ms`)), sent.headTimeoutMs) : undefined;
      let stall: NodeJS.Timeout | undefined;
      const clear = (): void => { clearTimeout(timer); clearTimeout(stall); };
      const aborted = (): void => { req.destroy(new Error("aborted")); };
      sent.signal?.addEventListener("abort", aborted, { once: true });
      req.once("response", (res) => {
        clear();
        sent.signal?.removeEventListener("abort", aborted);
        const drop = (): void => { res.destroy(); };
        sent.signal?.addEventListener("abort", drop, { once: true });
        res.once("close", () => sent.signal?.removeEventListener("abort", drop));
        resolve(res);
      });
      req.once("error", (err) => { clear(); sent.signal?.removeEventListener("abort", aborted); reject(Object.assign(err, { reused: req.reusedSocket })); });
      if (sent.signal?.aborted) { aborted(); return; }
      const body = sent.body;
      if (!body) req.end();
      else if (Buffer.isBuffer(body)) req.end(body);
      else {
        body.once("error", (err) => req.destroy(err));
        // The pipe below stops reading the body while the connection takes no more: no `data`, nothing moving.
        const moved = (): void => {
          clearTimeout(stall);
          stall = setTimeout(() => req.destroy(new Error(`${target.host} took nothing more of what was sent for ${sent.stallTimeoutMs} ms`)), sent.stallTimeoutMs);
        };
        if (sent.stallTimeoutMs) { moved(); body.on("data", moved); }
        req.once("finish", () => {
          clearTimeout(stall);
          body.off("data", moved);
          if (!sent.answerTimeoutMs) return;
          clearTimeout(timer);
          timer = setTimeout(() => req.destroy(new Error(`no answer from ${target.host} within ${sent.answerTimeoutMs} ms of the last of what was sent`)), sent.answerTimeoutMs);
        });
        body.pipe(req);
      }
    });
  }

  /** A whole exchange in JSON. A body that is not JSON reads as `{}`. */
  async json(target: Target, method: string, path: string, opts: { readonly token?: string; readonly json?: unknown; readonly timeoutMs?: number } = {}): Promise<{ readonly status: number; readonly body: Record<string, unknown> }> {
    const body = opts.json !== undefined ? Buffer.from(JSON.stringify(opts.json)) : null;
    const timeoutMs = this.waitFor(target.fingerprint, opts.timeoutMs ?? 10_000);
    const abort = new AbortController();
    const timer = setTimeout(() => abort.abort(new Error(`no answer from ${target.host} within ${timeoutMs} ms`)), timeoutMs);
    const started = this.now();
    try {
      const res = await this.send(target, {
        method, path, body, signal: abort.signal,
        headers: { accept: "application/json", ...(opts.token ? { authorization: `Bearer ${opts.token}` } : {}), ...(body ? { "content-type": "application/json", "content-length": String(body.length) } : {}) },
      });
      // The time to the answer's head: a round trip, and a connection's making when none was open (an upper bound).
      this.heard(target.fingerprint, Math.max(1, this.now() - started));
      const chunks: Buffer[] = [];
      let size = 0;
      for await (const chunk of res as AsyncIterable<Buffer>) {
        size += chunk.length;
        if (size > MAX_JSON_BYTES) { res.destroy(); throw new Error("the answer is too large"); }
        chunks.push(chunk);
      }
      let parsed: unknown = {};
      try { parsed = JSON.parse(Buffer.concat(chunks).toString("utf8")); } catch { /* not JSON */ }
      return { status: res.statusCode ?? 0, body: parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : {} };
    } finally {
      clearTimeout(timer);
    }
  }

  /** The address a node answers at now: the one that last did when that is recent, else whichever of its addresses
   *  answers `GET /healthz` first, all asked together. Null when none does. */
  async reach(node: Reachable, fresh = false): Promise<string | null> {
    const cached = this.good.get(node.fingerprint);
    if (!fresh && cached && this.now() - cached.at < REACH_TTL_MS) return cached.host;
    const candidates = [...new Set([...(cached ? [cached.host] : []), ...(node.last ? [node.last] : []), ...node.lan, ...node.tailnet])].filter((a) => this.allow(a));
    if (!candidates.length) return null;
    const probes = candidates.map(async (host) => {
      const r = await this.json({ host, port: node.port, fingerprint: node.fingerprint }, "GET", "/healthz", { timeoutMs: PROBE_TIMEOUT_MS });
      if (r.status !== 200) throw new Error(`HTTP ${r.status}`);
      return host;
    });
    const host = await Promise.any(probes).catch(() => null);
    if (host) this.good.set(node.fingerprint, { host, at: this.now() });
    else this.forget(node.fingerprint);
    return host;
  }

  /** Why none of a node's addresses answered, in a line: a certificate that is not the pinned one is said as such. */
  async whyNot(node: Reachable): Promise<string> {
    const candidates = [...new Set([...(node.last ? [node.last] : []), ...node.lan, ...node.tailnet])].filter((a) => this.allow(a));
    if (!candidates.length) return "it has no address this node may dial";
    const results = await Promise.all(candidates.map((host) => this.json({ host, port: node.port, fingerprint: node.fingerprint }, "GET", "/healthz", { timeoutMs: PROBE_TIMEOUT_MS }).then(() => null, (err: Error) => err)));
    const mismatch = results.find((e) => e instanceof PinMismatch);
    return mismatch ? mismatch.message : `no answer at ${candidates.join(", ")}`;
  }

  /** A request to the node failed: one more miss. The address that answered last is let go only after
   *  `MISSES_TO_DROP` of them running (one slow answer on a relayed link is no reason to look elsewhere); until then
   *  the next request tries it again. */
  forget(fingerprint: string): void {
    const n = (this.misses.get(fingerprint) ?? 0) + 1;
    this.misses.set(fingerprint, n);
    if (n >= MISSES_TO_DROP) this.good.delete(fingerprint);
  }

  /** A node is gone: its open sockets with it. */
  drop(fingerprint: string): void {
    this.good.delete(fingerprint);
    this.rtts.delete(fingerprint);
    this.misses.delete(fingerprint);
    this.warm.delete(fingerprint);
    this.agents.get(fingerprint)?.destroy();
    this.agents.delete(fingerprint);
  }

  close(): void {
    if (this.warmer) { clearInterval(this.warmer); this.warmer = null; }
    this.warm.clear();
    for (const agent of this.agents.values()) agent.destroy();
    this.agents.clear();
    this.good.clear();
  }
}

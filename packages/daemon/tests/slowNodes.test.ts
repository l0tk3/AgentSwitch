/** Another node on a slow link (docs/mesh-v0.md §5.2 慢网络, user #801): over Tailscale's relays a round trip can take
 *  a second or more, and an answer is lost now and then. A real HTTPS listener with the node's own certificate stands
 *  for the node here, answering after a delay this test sets, or not at all. */

import { existsSync, mkdtempSync } from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";
import { createServer, type Server } from "node:https";
import type { AddressInfo, Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { NodeBook } from "../src/nodes/book.js";
import { Dialer, MISSES_TO_DROP, PROBE_TIMEOUT_MS } from "../src/nodes/dial.js";
import { Nodes } from "../src/nodes/nodes.js";
import { parsePeerPaths, tailnetPaths } from "../src/remote/tailscale.js";
import { ensureTls, SYSTEM_OPENSSL } from "../src/remote/tls.js";

type Link = { delay: number; dead: boolean; connections: number; requests: number };
const opened: { server: Server; sockets: Set<Socket>; nodes?: Nodes }[] = [];

/** A node's listener: every answer after `link.delay` ms; while `link.dead`, none at all. */
async function slowNode(link: Link): Promise<{ port: number; fingerprint: string }> {
  const tls = ensureTls(join(mkdtempSync(join(tmpdir(), "agentswitch-slow-")), "remote"));
  const sockets = new Set<Socket>();
  const server = createServer({ key: tls.key, cert: tls.cert }, (req: IncomingMessage, res: ServerResponse) => {
    link.requests += 1;
    if (link.dead) return;   // the request is taken and never answered: a link gone quiet
    setTimeout(() => {
      res.setHeader("content-type", "application/json");
      res.end(JSON.stringify(req.url === "/live" ? { waiting: 2, now: Date.now() } : { ok: true }));
    }, link.delay);
  });
  server.keepAliveTimeout = 65_000;
  server.on("secureConnection", (s: Socket) => { link.connections += 1; sockets.add(s); s.on("close", () => sockets.delete(s)); });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", () => r()));
  opened.push({ server, sockets });
  return { port: (server.address() as AddressInfo).port, fingerprint: tls.fingerprint };
}

afterEach(async () => {
  for (const o of opened.splice(0)) {
    o.nodes?.close();
    for (const s of o.sockets) s.destroy();
    await new Promise<void>((r) => o.server.close(() => r()));
  }
});

const allowAll = { allow: () => true };

describe.runIf(existsSync(SYSTEM_OPENSSL))("a node on a slow link", () => {
  it("waits longer once the round trip is known: an answer slower than the old 2.5 s probe still finds the node", async () => {
    const link: Link = { delay: 900, dead: false, connections: 0, requests: 0 };
    const { port, fingerprint } = await slowNode(link);
    const dialer = new Dialer({ ...allowAll, warmEveryMs: 0 });
    const where = { fingerprint, port, last: null, lan: ["127.0.0.1"], tailnet: [] };
    expect(await dialer.reach(where)).toBe("127.0.0.1");
    expect(dialer.rttOf(fingerprint)).toBeGreaterThanOrEqual(850);
    // Six round trips of ~0.9 s: more than the base, under the cap.
    expect(dialer.waitFor(fingerprint, 4_000)).toBeGreaterThan(4_000);
    // Now 3 s an answer — over the old probe's 2.5 s, under the new base — and still found.
    link.delay = 3_000;
    expect(await dialer.reach(where, true)).toBe("127.0.0.1");
    dialer.close();
  }, 20_000);

  it("is not said offline for a look or two that fail: slow first, offline after three running, online again when it answers", async () => {
    const link: Link = { delay: 50, dead: false, connections: 0, requests: 0 };
    const { port, fingerprint } = await slowNode(link);
    const book = new NodeBook(mkdtempSync(join(tmpdir(), "agentswitch-slow-book-")));
    const peer = book.put({ name: "studio", kind: "mac", port, fingerprint, lan: ["127.0.0.1"], tailnet: [], last: null, gate: null, deviceId: "d1", token: "t", inbound: null } as never);
    let now = 1_000_000;
    // A short wait stands for a lost answer (the base is what a test can wait for; the rules are the same).
    const dialer = new Dialer({ ...allowAll, warmEveryMs: 0, connectTimeoutMs: 1_000 });
    const nodes = new Nodes({ book, dialer, store: {} as never, remote: null, info: () => ({ name: "me", kind: "mac", version: "0", home: "/", has: [] }), now: () => now, log: () => undefined });
    opened[opened.length - 1]!.nodes = nodes;
    const look = async () => { now += 10_000; return (await nodes.statuses()).find((n) => n.id === peer.id)!; };
    expect(await look()).toMatchObject({ state: "online", address: "127.0.0.1", waiting: 2 });
    link.dead = true;
    const seen: string[] = [];
    for (let i = 0; i < MISSES_TO_DROP + 1; i++) { const s = await look(); seen.push(s.state === "online" && s.slow ? "slow" : s.state); }
    // Each failed look counts once or twice (the probe, the look): slow until the misses reach three, then offline.
    expect(seen[0]).toBe("slow");
    expect(seen.at(-1)).toBe("offline");
    link.dead = false;
    expect(await look()).toMatchObject({ state: "online", address: "127.0.0.1" });
    expect(dialer.missesOf(fingerprint)).toBe(0);
  }, 120_000);

  it("keeps one connection open for a node in use: a heartbeat on it, not a new TLS handshake each time", async () => {
    const link: Link = { delay: 10, dead: false, connections: 0, requests: 0 };
    const { port, fingerprint } = await slowNode(link);
    const dialer = new Dialer({ ...allowAll, warmEveryMs: 0 });
    const target = { host: "127.0.0.1", port, fingerprint };
    await dialer.json(target, "GET", "/healthz");
    dialer.using(target);
    for (let i = 0; i < 3; i++) await dialer.heartbeat().then(() => dialer.json(target, "GET", "/healthz"));
    expect(link.connections).toBe(1);
    expect(link.requests).toBeGreaterThanOrEqual(4);
    dialer.close();
  }, 20_000);

  it("a probe's base wait is 8 s, the connection's 10 s (were 2.5 s and 4 s)", () => {
    expect(PROBE_TIMEOUT_MS).toBe(8_000);
    expect(new Dialer().waitFor("unknown", 10_000)).toBe(10_000);
  });
});

describe("how the tailnet reaches a node", () => {
  it("is direct with a path of its own, through a named relay while active without one, unknown while idle", async () => {
    const json = JSON.stringify({ Peer: {
      a: { TailscaleIPs: ["100.64.0.2"], DNSName: "studio.tail1.ts.net.", CurAddr: "203.0.113.5:41641", Relay: "hkg", Active: true },
      b: { TailscaleIPs: ["100.64.0.3"], DNSName: "mini.tail1.ts.net.", CurAddr: "", Relay: "hkg", Active: true },
      c: { TailscaleIPs: ["100.64.0.4"], DNSName: "idle.tail1.ts.net.", CurAddr: "", Relay: "sfo", Active: false },
    } });
    const paths = parsePeerPaths(json);
    expect(paths.get("100.64.0.2")).toEqual({ via: "direct" });
    expect(paths.get("studio.tail1.ts.net")).toEqual({ via: "direct" });
    expect(paths.get("mini.tail1.ts.net")).toEqual({ via: "relay", relay: "hkg" });
    expect(paths.has("100.64.0.4")).toBe(false);
    expect(parsePeerPaths("not json").size).toBe(0);
    // The CLI is asked once per 30 s, however often a node is looked at.
    let asked = 0, now = 0;
    const read = tailnetPaths("/bin/tailscale", async () => { asked += 1; return json; }, 30_000, () => now);
    await read(); await read(); now = 31_000; await read();
    expect(asked).toBe(2);
    expect((await tailnetPaths(null)()).size).toBe(0);
  });
});

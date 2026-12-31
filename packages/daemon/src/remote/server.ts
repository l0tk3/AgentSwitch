/** The remote HTTPS listener (app-v0 §2): node:https with the pinned self-signed certificate, on all interfaces
 *  (`::`, dual-stack; `0.0.0.0` where IPv6 is unavailable), sockets from outside the allowed networks destroyed at
 *  connection time before any TLS. Requests go to the remote app through @hono/node-server's request listener. */

import { getRequestListener, type HttpBindings } from "@hono/node-server";
import type { IncomingMessage } from "node:http";
import { createServer, type Server } from "node:https";
import type { AddressInfo, Socket } from "node:net";
import type { Duplex } from "node:stream";
import { guardConnection, isAllowedSource } from "./address.js";
import type { TlsMaterial } from "./tls.js";

export type RemoteListener = { readonly server: Server; readonly port: number; close(): Promise<void> };

export type ListenOptions = {
  readonly fetch: (request: Request, env: HttpBindings) => Response | Promise<Response>;
  readonly tls: Pick<TlsMaterial, "cert" | "key">;
  readonly port: number;
  /** Default `::` (falls back to 0.0.0.0); tests bind 127.0.0.1. */
  readonly host?: string;
  readonly allowSource?: (address: string | undefined) => boolean;
  readonly log?: (message: string) => void;
  /** Optional authenticated WebSocket upgrade handler (e.g. Edge v1b `/edge/tunnel/ws`). Runs ONLY after source IP guard. */
  readonly onUpgrade?: (req: IncomingMessage, socket: Duplex, head: Buffer) => void;
};

function bind(server: Server, port: number, host: string): Promise<void> {
  return new Promise((resolve, reject) => {
    const failed = (err: Error) => { server.off("listening", ok); reject(err); };
    const ok = () => { server.off("error", failed); resolve(); };
    server.once("error", failed);
    server.once("listening", ok);
    server.listen(port, host);
  });
}

/** How often one address's handshake failures are logged. */
const TLS_ERROR_LOG_MS = 10_000;

export async function listenRemote(opts: ListenOptions): Promise<RemoteListener> {
  const allow = opts.allowSource ?? isAllowedSource;
  const log = opts.log ?? console.error;
  const listener = getRequestListener(opts.fetch as Parameters<typeof getRequestListener>[0], {
    errorHandler: (err) => { log(`remote listener: ${(err as Error).message}`); return new Response(JSON.stringify({ error: "internal error" }), { status: 500, headers: { "content-type": "application/json" } }); },
  });
  const server = createServer({ key: opts.tls.key, cert: opts.tls.cert, minVersion: "TLSv1.2" }, listener);
  // A connection left open between requests stays open a minute (Node's own default is 5 s): a node on a slow link
  // (docs/mesh-v0.md §5.2, user #801) and its heartbeat every 15 s keep one connection instead of making a new TCP and
  // TLS one — three round trips — for each request.
  server.keepAliveTimeout = 65_000;
  server.headersTimeout = 70_000;
  // Ahead of the TLS server's own listener: a refused socket never starts a handshake.
  server.prependListener("connection", (socket: Socket) => { guardConnection(socket, allow); });
  // HTTP Upgrade bypasses Hono; enforce source guard explicitly and reject unrecognized upgrades cleanly (#7896 ④).
  server.on("upgrade", (req: IncomingMessage, socket: Duplex, head: Buffer) => {
    const remoteAddr = (socket as unknown as { remoteAddress?: string }).remoteAddress;
    if (!allow(remoteAddr)) {
      try { socket.end("HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"); } catch { /* ignore */ }
      try { socket.destroy(); } catch { /* ignore */ }
      return;
    }
    if (opts.onUpgrade) {
      opts.onUpgrade(req, socket, head);
      return;
    }
    try { socket.end("HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"); } catch { /* ignore */ }
    try { socket.destroy(); } catch { /* ignore */ }
  });
  // Handshake failures (a refused socket, a scanner, a phone that does not pin this certificate) are not our errors, but
  // one from an allowed network is said once per address and 10 s (2026-09-26: over Tailscale the app's handshakes
  // died unseen while Safari's went through).
  const told = new Map<string, number>();
  server.on("tlsClientError", (err, socket) => {
    const from = socket.remoteAddress;
    const now = Date.now();
    if (from && allow(from) && now - (told.get(from) ?? 0) > TLS_ERROR_LOG_MS) {
      told.set(from, now);
      log(`remote TLS handshake failed from ${from}: ${(err as NodeJS.ErrnoException).code ?? ""} ${err.message}`.replace(/\s+/g, " "));
    }
    socket.destroy();
  });
  const host = opts.host ?? "::";
  try {
    await bind(server, opts.port, host);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (opts.host !== undefined || (code !== "EAFNOSUPPORT" && code !== "EADDRNOTAVAIL")) throw err;
    await bind(server, opts.port, "0.0.0.0");
  }
  const port = (server.address() as AddressInfo).port;
  return {
    server,
    port,
    close: () => new Promise<void>((resolve) => {
      server.close(() => resolve());
      server.closeAllConnections();   // open event streams would otherwise hold the close forever
    }),
  };
}

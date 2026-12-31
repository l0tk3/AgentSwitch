/** Local scriptable Edge CLI for managed AgentSwitch terminals (Edge v1a + v1b #7846).
 *
 *  Calls ONLY local Daemon endpoints authenticated with this terminal's own hook token
 *  (`POST /terminals/edge` and `GET /terminals/edge/tunnel-stream` Upgrade).
 *  Never touches admin endpoints (`/edge/admin/*`, `/edge/devices`, `/edge/grants`, `/edge/tunnels`) or `local-token`.
 *  Zero extra listening ports on Mac, zero SOCKS5 passwords, zero secrets in CLI argv/stdout/stderr.
 *  Runs as a plain script under the service's own node (no imports beyond `node:*`, erasable types only),
 *  so the same file works from `dist/` and from `src/` under node's type stripping.
 *
 *  Usage:
 *    node "$AGENTSWITCH_EDGE_CLI" list [--kind local|node|mobile] [--platform macos|linux|ios|android] [--namespace pc|mobile]
 *    node "$AGENTSWITCH_EDGE_CLI" describe <providerId> <capabilityId>
 *    node "$AGENTSWITCH_EDGE_CLI" invoke <providerId> <capabilityId> [--target <t>] [--params-json <json>|--params-stdin]
 *                                        [--timeout <sec>] [--wait <sec>] [--key <idempotencyKey>] [--room <roomId>]
 *                                        [--no-cancel-on-abort]
 *    node "$AGENTSWITCH_EDGE_CLI" job <status|result|cancel> <jobId> [--cursor <n>] [--max-bytes <n>] [--room <roomId>]
 *    node "$AGENTSWITCH_EDGE_CLI" tunnel open <providerId> [--ttl <sec>] [--idle <sec>] [--dns-server <ip>] [--wait <sec>]
 *    node "$AGENTSWITCH_EDGE_CLI" tunnel status <tunnelId>
 *    node "$AGENTSWITCH_EDGE_CLI" tunnel close <tunnelId>
 *    node "$AGENTSWITCH_EDGE_CLI" tunnel stdio <tunnelId> <host> <port>
 *    node "$AGENTSWITCH_EDGE_CLI" tunnel http <tunnelId> <METHOD> <url> [-H "K: V"] [--data <text>|--data-stdin] [--insecure] [--raw]
 */

import { randomBytes } from "node:crypto";
import { Agent as HttpAgent, request, type ClientRequest } from "node:http";
import { Agent as HttpsAgent, request as httpsRequest } from "node:https";
import net from "node:net";
import type { Duplex } from "node:stream";
import tls from "node:tls";

const rawUrl = (process.env.AGENTSWITCH_TERMINAL_URL ?? "").trim();
const terminalId = (process.env.AGENTSWITCH_TERMINAL_ID ?? "").trim();
const hookToken = (process.env.AGENTSWITCH_TERMINAL_HOOK_TOKEN ?? "").trim();

const CALL_WAIT_MS = 60_000;
const TUNNEL_DIAL_TIMEOUT_MS = 15_000;
const TUNNEL_HTTP_MAX_RESPONSE_BYTES = 4 * 1024 * 1024;

class CliError extends Error {
  readonly code: string;
  readonly detail: string | undefined;
  readonly exitCode: number;
  constructor(code: string, detail?: string, exitCode = 1) {
    super(detail ?? code);
    this.code = code;
    this.detail = detail;
    this.exitCode = exitCode;
  }
}

function scrubHookToken(text: string): string {
  if (!hookToken || !text.includes(hookToken)) return text;
  return text.split(hookToken).join("[REDACTED]");
}

function validateLoopbackBase(urlStr: string): string {
  let parsed: URL;
  try {
    parsed = new URL(urlStr);
  } catch {
    throw new CliError("edge_bad_request", "AGENTSWITCH_TERMINAL_URL is missing or malformed");
  }
  if (parsed.protocol !== "http:") {
    throw new CliError("edge_bad_request", "AGENTSWITCH_TERMINAL_URL must use local http:// loopback");
  }
  if (parsed.username || parsed.password || parsed.search || parsed.hash || (parsed.pathname !== "/" && parsed.pathname !== "")) {
    throw new CliError("edge_bad_request", "AGENTSWITCH_TERMINAL_URL must be a bare loopback origin");
  }
  const host = parsed.hostname.toLowerCase();
  if (host !== "127.0.0.1" && host !== "localhost" && host !== "::1" && host !== "[::1]") {
    throw new CliError("edge_bad_request", "AGENTSWITCH_TERMINAL_URL must point to loopback (127.0.0.1/localhost/::1)");
  }
  return parsed.origin;
}

function classifyHostType(rawHost: string): { readonly host: string; readonly hostType: "ipv4" | "ipv6" | "domain" } {
  const trimmed = rawHost.trim();
  const unbracketed = trimmed.startsWith("[") && trimmed.endsWith("]") ? trimmed.slice(1, -1) : trimmed;
  if (!unbracketed) throw new CliError("edge_bad_request", "target host is empty");
  if (net.isIPv4(unbracketed)) return { host: unbracketed, hostType: "ipv4" };
  if (net.isIPv6(unbracketed)) return { host: unbracketed, hostType: "ipv6" };
  return { host: unbracketed, hostType: "domain" };
}

let activeReq: ClientRequest | null = null;
let activeStreamSocket: Duplex | null = null;
let shuttingDown = false;

function postEdge(
  baseUrl: string,
  payload: Record<string, unknown>,
  waitMs: number,
  trackActive: boolean,
): Promise<{ readonly status: number; readonly body: Record<string, unknown> }> {
  return new Promise((resolve, reject) => {
    const text = JSON.stringify(payload);
    const req = request(
      `${baseUrl}/terminals/edge`,
      {
        method: "POST",
        agent: false,
        headers: {
          "content-type": "application/json",
          "content-length": String(Buffer.byteLength(text)),
          authorization: `Bearer ${hookToken}`,
          "x-agentswitch-terminal": terminalId,
        },
      },
      (res) => {
        const parts: Buffer[] = [];
        res.on("data", (chunk: Buffer) => parts.push(chunk));
        res.on("end", () => {
          const rawText = Buffer.concat(parts).toString("utf8");
          try {
            const parsed = rawText ? (JSON.parse(rawText) as Record<string, unknown>) : {};
            resolve({ status: res.statusCode ?? 0, body: parsed });
          } catch {
            resolve({ status: res.statusCode ?? 0, body: { error: "edge_internal_error", raw: scrubHookToken(rawText.slice(0, 200)) } });
          }
        });
        res.on("error", reject);
      },
    );
    if (trackActive) activeReq = req;
    const timer = setTimeout(() => req.destroy(new Error("request timed out")), waitMs);
    req.on("close", () => {
      clearTimeout(timer);
      if (trackActive && activeReq === req) activeReq = null;
    });
    req.on("error", reject);
    req.end(text);
  });
}

function dialTunnelStream(
  baseUrl: string,
  tunnelId: string,
  rawHost: string,
  port: number,
): Promise<{ readonly socket: Duplex; readonly head: Buffer; readonly connectedIp: string; readonly connectedPort: number }> {
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    return Promise.reject(new CliError("edge_bad_request", "port must be an integer in 1..65535"));
  }
  const { host, hostType } = classifyHostType(rawHost);
  return new Promise((resolve, reject) => {
    let settled = false;
    const req = request(`${baseUrl}/terminals/edge/tunnel-stream`, {
      method: "GET",
      agent: false,
      headers: {
        connection: "Upgrade",
        upgrade: "agentswitch-edge-stream",
        "x-agentswitch-terminal-id": terminalId,
        "x-agentswitch-hook-token": hookToken,
        "x-edge-tunnel-id": tunnelId,
        "x-edge-target-host": host,
        "x-edge-target-port": String(port),
        "x-edge-target-host-type": hostType,
      },
    });
    activeReq = req;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      req.destroy();
      reject(new CliError("edge_expired", "tunnel stream open timed out"));
    }, TUNNEL_DIAL_TIMEOUT_MS);

    const cleanupReq = () => {
      clearTimeout(timer);
      if (activeReq === req) activeReq = null;
    };

    req.on("upgrade", (res, socket, head) => {
      if (settled) {
        try { socket.destroy(); } catch { /* ignore */ }
        return;
      }
      settled = true;
      cleanupReq();
      activeStreamSocket = socket;
      const connectedIp = typeof res.headers["x-edge-connected-ip"] === "string" ? res.headers["x-edge-connected-ip"] : "";
      const connectedPort = Number(res.headers["x-edge-connected-port"] ?? port);
      resolve({ socket, head, connectedIp, connectedPort });
    });

    req.on("response", (res) => {
      const parts: Buffer[] = [];
      res.on("data", (chunk: Buffer) => parts.push(chunk));
      res.on("end", () => {
        if (settled) return;
        settled = true;
        cleanupReq();
        const rawText = Buffer.concat(parts).toString("utf8");
        let code = `http_${res.statusCode ?? 0}`;
        let detail: string | undefined;
        try {
          const parsed = JSON.parse(rawText) as Record<string, unknown>;
          if (typeof parsed.error === "string") code = parsed.error;
          if (typeof parsed.detail === "string") detail = scrubHookToken(parsed.detail);
        } catch { /* ignore */ }
        reject(new CliError(code, detail));
      });
    });

    req.on("error", (err) => {
      if (settled) return;
      settled = true;
      cleanupReq();
      reject(new CliError("edge_internal_error", scrubHookToken(err.message)));
    });

    req.end();
  });
}

async function runTunnelStdio(baseUrl: string, tunnelId: string, host: string, port: number): Promise<number> {
  const { socket, head } = await dialTunnelStream(baseUrl, tunnelId, host, port);
  return await new Promise<number>((resolve, reject) => {
    let finished = false;
    const done = (code: number, err?: Error) => {
      if (finished) return;
      finished = true;
      if (activeStreamSocket === socket) activeStreamSocket = null;
      process.stdin.off("data", onStdinData);
      process.stdin.off("end", onStdinEnd);
      process.stdin.pause();
      if (err) reject(err);
      else resolve(code);
    };

    if (head.length > 0) {
      process.stdout.write(head);
    }

    const onStdinData = (chunk: Buffer | string) => {
      if (socket.destroyed) return;
      const buf = typeof chunk === "string" ? Buffer.from(chunk, "utf8") : chunk;
      if (!socket.write(buf)) {
        process.stdin.pause();
        socket.once("drain", () => {
          if (!finished && !socket.destroyed) process.stdin.resume();
        });
      }
    };
    const onStdinEnd = () => {
      // Half-close write side (`FIN` over mux) while keeping reverse read half open (#7896 ③)
      if (!socket.destroyed && socket.writable) socket.end();
    };

    socket.on("data", (chunk: Buffer) => {
      if (!process.stdout.write(chunk)) {
        socket.pause();
        process.stdout.once("drain", () => {
          if (!finished && !socket.destroyed) socket.resume();
        });
      }
    });
    socket.on("end", () => {
      // Remote sent FIN; if stdin already ended or is closed, finish cleanly
      if (process.stdin.readableEnded || socket.writableEnded) {
        done(0);
      } else {
        process.stdin.destroy();
        done(0);
      }
    });
    socket.on("close", () => {
      done(shuttingDown ? 130 : 0);
    });
    socket.on("error", (err) => {
      done(1, new CliError("edge_internal_error", scrubHookToken(err.message)));
    });

    process.stdin.on("data", onStdinData);
    process.stdin.on("end", onStdinEnd);
    process.stdin.resume();
  });
}

async function runTunnelHttp(
  baseUrl: string,
  tunnelId: string,
  method: string,
  urlStr: string,
  headersList: readonly string[],
  bodyText: string | undefined,
  insecure: boolean,
  rawOutput: boolean,
): Promise<number> {
  let parsed: URL;
  try {
    parsed = new URL(urlStr);
  } catch {
    throw new CliError("edge_bad_request", "invalid target URL");
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    throw new CliError("edge_bad_request", "tunnel http supports only http:// and https:// URLs");
  }
  const isHttps = parsed.protocol === "https:";
  const hostname = parsed.hostname.replace(/^\[|\]$/g, "");
  const port = parsed.port ? Number(parsed.port) : (isHttps ? 443 : 80);

  const reqHeaders: Record<string, string> = {};
  for (const h of headersList) {
    const idx = h.indexOf(":");
    if (idx <= 0) throw new CliError("edge_bad_request", `invalid header format: ${h}`);
    const k = h.slice(0, idx).trim();
    const v = h.slice(idx + 1).trim();
    if (!k || /[\r\n]/.test(k) || /[\r\n]/.test(v)) {
      throw new CliError("edge_bad_request", "header contains invalid characters");
    }
    reqHeaders[k] = v;
  }
  if (bodyText !== undefined && !Object.keys(reqHeaders).some((k) => k.toLowerCase() === "content-length")) {
    reqHeaders["Content-Length"] = String(Buffer.byteLength(bodyText, "utf8"));
  }

  const { socket, head } = await dialTunnelStream(baseUrl, tunnelId, hostname, port);
  if (head.length > 0) {
    // Push any early server bytes back onto the stream before HTTP/TLS parser reads
    socket.unshift(head);
  }

  // Custom single-use Agent explicitly bypassing ambient HTTP_PROXY/HTTPS_PROXY/ALL_PROXY and disabling redirects (#7911 ③)
  const makeConnection = (): Duplex => {
    if (!isHttps) return socket;
    const tlsSock = tls.connect({
      socket: socket as unknown as net.Socket,
      ...(net.isIP(hostname) === 0 ? { servername: hostname } : {}),
      rejectUnauthorized: !insecure,
    });
    activeStreamSocket = tlsSock;
    return tlsSock;
  };

  return await new Promise<number>((resolve, reject) => {
    let settled = false;
    const finish = (code: number, err?: Error) => {
      if (settled) return;
      settled = true;
      if (activeStreamSocket) {
        try { if (!activeStreamSocket.destroyed) activeStreamSocket.destroy(); } catch { /* ignore */ }
        activeStreamSocket = null;
      }
      if (err) reject(err);
      else resolve(code);
    };

    const agent = isHttps
      ? new HttpsAgent({ keepAlive: false, maxSockets: 1 })
      : new HttpAgent({ keepAlive: false, maxSockets: 1 });
    // Override createConnection on this one-shot agent so ambient proxy env vars are completely ignored
    (agent as unknown as { createConnection: () => Duplex }).createConnection = makeConnection;

    const reqFn = isHttps ? httpsRequest : request;
    const httpReq = reqFn(
      {
        protocol: parsed.protocol,
        hostname,
        port,
        path: `${parsed.pathname}${parsed.search}`,
        method: method.toUpperCase(),
        headers: reqHeaders,
        agent,
      },
      (res) => {
        const parts: Buffer[] = [];
        let total = 0;
        res.on("data", (chunk: Buffer) => {
          total += chunk.length;
          if (total > TUNNEL_HTTP_MAX_RESPONSE_BYTES) {
            httpReq.destroy();
            finish(1, new CliError("edge_bad_request", "response exceeded 4 MiB cap"));
            return;
          }
          parts.push(chunk);
        });
        res.on("end", () => {
          const bodyBuf = Buffer.concat(parts);
          if (rawOutput) {
            process.stdout.write(bodyBuf);
          } else {
            process.stdout.write(
              JSON.stringify(
                {
                  status: res.statusCode ?? 0,
                  statusText: res.statusMessage ?? "",
                  headers: res.headers,
                  body: bodyBuf.toString("utf8"),
                },
                null,
                2,
              ) + "\n",
            );
          }
          finish(0);
        });
        res.on("error", (err) => {
          finish(1, new CliError("edge_internal_error", scrubHookToken(err.message)));
        });
      },
    );

    activeReq = httpReq;
    httpReq.on("error", (err) => {
      finish(1, new CliError("edge_internal_error", scrubHookToken(err.message)));
    });
    if (bodyText !== undefined) {
      httpReq.end(bodyText, "utf8");
    } else {
      httpReq.end();
    }
  });
}

async function readStdinAll(): Promise<string> {
  const parts: Buffer[] = [];
  for await (const chunk of process.stdin) {
    parts.push(typeof chunk === "string" ? Buffer.from(chunk, "utf8") : (chunk as Buffer));
  }
  return Buffer.concat(parts).toString("utf8");
}

function printUsage(): void {
  process.stdout.write(
    [
      "Usage:",
      "  edgeCli list [--kind local|node|mobile] [--platform macos|linux|ios|android] [--namespace pc|mobile]",
      "  edgeCli describe <providerId> <capabilityId>",
      "  edgeCli invoke <providerId> <capabilityId> [--target <t>] [--params-json <json> | --params-stdin]",
      "                 [--timeout <sec>] [--wait <sec>] [--key <idempotencyKey>] [--room <roomId>] [--no-cancel-on-abort]",
      "  edgeCli job <status|result|cancel> <jobId> [--cursor <n>] [--max-bytes <n>] [--room <roomId>]",
      "  edgeCli tunnel open <providerId> [--ttl <sec>] [--idle <sec>] [--dns-server <ip>] [--wait <sec>]",
      "  edgeCli tunnel status <tunnelId>",
      "  edgeCli tunnel close <tunnelId>",
      "  edgeCli tunnel stdio <tunnelId> <host> <port>",
      "  edgeCli tunnel http <tunnelId> <METHOD> <url> [-H \"K: V\"] [--data <text> | --data-stdin] [--insecure] [--raw]",
    ].join("\n") + "\n",
  );
}

function requireFlagValue(argv: readonly string[], idx: number, flag: string): string {
  const val = argv[idx + 1];
  if (val === undefined) throw new CliError("edge_bad_request", `missing value for ${flag}`);
  return val;
}

function parseNumberFlag(raw: string, flag: string): number {
  const n = Number(raw);
  if (!Number.isFinite(n)) throw new CliError("edge_bad_request", `invalid number for ${flag}`);
  return n;
}

function installSignalHandlers(): () => void {
  const onSigInt = () => onSignal("SIGINT");
  const onSigTerm = () => onSignal("SIGTERM");
  const onSignal = (sig: NodeJS.Signals) => {
    if (shuttingDown) return;
    shuttingDown = true;
    const code = sig === "SIGINT" ? 130 : 143;
    if (activeReq) {
      try { activeReq.destroy(); } catch { /* ignore */ }
      activeReq = null;
    }
    if (activeStreamSocket) {
      try { activeStreamSocket.destroy(); } catch { /* ignore */ }
      activeStreamSocket = null;
    }
    // For `invoke` and `tunnel open` (cancelOnAbort: true), closing the socket triggers Daemon-side cancellation immediately;
    // read-only `job status` / `job result` / `tunnel status` MUST NEVER cancel the inspected resource on Ctrl-C (#7861 R3).
    process.exit(code);
  };
  process.once("SIGINT", onSigInt);
  process.once("SIGTERM", onSigTerm);
  return () => {
    process.off("SIGINT", onSigInt);
    process.off("SIGTERM", onSigTerm);
  };
}

async function run(): Promise<number> {
  const argv = process.argv.slice(2);
  if (argv.length === 0 || argv[0] === "-h" || argv[0] === "--help") {
    printUsage();
    return 0;
  }
  if (!rawUrl || !terminalId || !hookToken) {
    throw new CliError("edge_unauthorized", "Edge CLI must run inside an AgentSwitch managed terminal");
  }
  const baseUrl = validateLoopbackBase(rawUrl);
  const detachSignals = installSignalHandlers();

  try {
    const sub = argv[0];

    if (sub === "tunnel") {
      const action = argv[1];
      if (action === "stdio") {
        const tunnelId = argv[2];
        const host = argv[3];
        const portRaw = argv[4];
        if (!tunnelId || !host || !portRaw || argv.length > 5) {
          throw new CliError("edge_bad_request", "usage: tunnel stdio <tunnelId> <host> <port>");
        }
        return await runTunnelStdio(baseUrl, tunnelId, host, parseNumberFlag(portRaw, "port"));
      }
      if (action === "http") {
        const tunnelId = argv[2];
        const method = argv[3];
        const urlStr = argv[4];
        if (!tunnelId || !method || !urlStr) {
          throw new CliError("edge_bad_request", "usage: tunnel http <tunnelId> <METHOD> <url> [-H \"K: V\"] [--data <text>|--data-stdin] [--insecure] [--raw]");
        }
        const headers: string[] = [];
        let dataText: string | undefined;
        let dataStdin = false;
        let insecure = false;
        let rawOutput = false;
        for (let i = 5; i < argv.length; i++) {
          const f = argv[i]!;
          if (f === "-H" || f === "--header") { headers.push(requireFlagValue(argv, i, f)); i++; }
          else if (f === "--data" || f === "-d") { dataText = requireFlagValue(argv, i, f); i++; }
          else if (f === "--data-stdin") { dataStdin = true; }
          else if (f === "--insecure" || f === "-k") { insecure = true; }
          else if (f === "--raw") { rawOutput = true; }
          else throw new CliError("edge_bad_request", `unknown flag: ${f}`);
        }
        if (dataText !== undefined && dataStdin) {
          throw new CliError("edge_bad_request", "specify either --data or --data-stdin, not both");
        }
        const body = dataStdin ? await readStdinAll() : dataText;
        return await runTunnelHttp(baseUrl, tunnelId, method, urlStr, headers, body, insecure, rawOutput);
      }

      let args: Record<string, unknown>;
      let cancelOnAbort = false;
      if (action === "open") {
        const providerId = argv[2];
        if (!providerId) throw new CliError("edge_bad_request", "usage: tunnel open <providerId> [--ttl N] [--idle N] [--dns-server IP] [--wait N]");
        let ttlSec: number | undefined;
        let idleTimeoutSec: number | undefined;
        let dnsServer: string | undefined;
        let waitSec: number | undefined;
        // Caller abort during `tunnel open` is UNCONDITIONALLY canceled (NO `--no-cancel-on-abort` flag; #7899 ②)
        cancelOnAbort = true;
        for (let i = 3; i < argv.length; i++) {
          const f = argv[i]!;
          if (f === "--ttl") { ttlSec = parseNumberFlag(requireFlagValue(argv, i, f), f); i++; }
          else if (f === "--idle") { idleTimeoutSec = parseNumberFlag(requireFlagValue(argv, i, f), f); i++; }
          else if (f === "--dns-server") { dnsServer = requireFlagValue(argv, i, f); i++; }
          else if (f === "--wait") { waitSec = parseNumberFlag(requireFlagValue(argv, i, f), f); i++; }
          else throw new CliError("edge_bad_request", `unknown flag: ${f}`);
        }
        args = {
          action: "open",
          providerId,
          ...(ttlSec !== undefined ? { ttlSec } : {}),
          ...(idleTimeoutSec !== undefined ? { idleTimeoutSec } : {}),
          ...(dnsServer !== undefined ? { dnsServer } : {}),
          ...(waitSec !== undefined ? { waitSec } : {}),
        };
      } else if (action === "status" || action === "close") {
        const tunnelId = argv[2];
        if (!tunnelId || argv.length > 3) {
          throw new CliError("edge_bad_request", `usage: tunnel ${action} <tunnelId>`);
        }
        args = { action, tunnelId };
      } else {
        throw new CliError("edge_bad_request", "usage: tunnel <open|status|close|stdio|http> ...");
      }

      let res: { readonly status: number; readonly body: Record<string, unknown> };
      try {
        res = await postEdge(baseUrl, { tool: "edge_tunnel", args, ...(cancelOnAbort ? { cancelOnAbort: true } : {}) }, CALL_WAIT_MS, true);
      } catch (err) {
        if (shuttingDown) return 130;
        throw new CliError("edge_internal_error", scrubHookToken(err instanceof Error ? err.message : String(err)));
      }
      if (shuttingDown) return 130;
      if (res.status !== 200) {
        const code = typeof res.body.error === "string" ? res.body.error : `http_${res.status}`;
        const detail = typeof res.body.detail === "string" ? scrubHookToken(res.body.detail) : undefined;
        throw new CliError(code, detail);
      }
      const text = scrubHookToken(typeof res.body.text === "string" ? res.body.text : JSON.stringify(res.body));
      if (res.body.isError === true) {
        process.stderr.write(`${text}\n`);
        return 1;
      }
      process.stdout.write(`${text}\n`);
      return 0;
    }

    let tool: "edge_list" | "edge_describe" | "edge_invoke" | "edge_job";
    let args: Record<string, unknown> = {};
    let cancelOnAbort = false;

    if (sub === "list") {
      tool = "edge_list";
      for (let i = 1; i < argv.length; i++) {
        const f = argv[i]!;
        if (f === "--kind") { args.kind = requireFlagValue(argv, i, f); i++; }
        else if (f === "--platform") { args.platform = requireFlagValue(argv, i, f); i++; }
        else if (f === "--namespace") { args.namespace = requireFlagValue(argv, i, f); i++; }
        else throw new CliError("edge_bad_request", `unknown flag: ${f}`);
      }
    } else if (sub === "describe") {
      tool = "edge_describe";
      const providerId = argv[1];
      const capabilityId = argv[2];
      if (!providerId || !capabilityId || argv.length > 3) {
        throw new CliError("edge_bad_request", "usage: describe <providerId> <capabilityId>");
      }
      args = { providerId, capabilityId };
    } else if (sub === "invoke") {
      tool = "edge_invoke";
      const providerId = argv[1];
      const capabilityId = argv[2];
      if (!providerId || !capabilityId) {
        throw new CliError("edge_bad_request", "usage: invoke <providerId> <capabilityId> [options]");
      }
      let target: string | undefined;
      let paramsJson: string | undefined;
      let paramsStdin = false;
      let timeoutSec: number | undefined;
      let waitSec: number | undefined;
      let idempotencyKey: string | undefined;
      let room: string | undefined;
      cancelOnAbort = true;

      for (let i = 3; i < argv.length; i++) {
        const f = argv[i]!;
        if (f === "--target") { target = requireFlagValue(argv, i, f); i++; }
        else if (f === "--params-json") { paramsJson = requireFlagValue(argv, i, f); i++; }
        else if (f === "--params-stdin") { paramsStdin = true; }
        else if (f === "--timeout") { timeoutSec = parseNumberFlag(requireFlagValue(argv, i, f), f); i++; }
        else if (f === "--wait") { waitSec = parseNumberFlag(requireFlagValue(argv, i, f), f); i++; }
        else if (f === "--key") { idempotencyKey = requireFlagValue(argv, i, f); i++; }
        else if (f === "--room") { room = requireFlagValue(argv, i, f); i++; }
        else if (f === "--no-cancel-on-abort") { cancelOnAbort = false; }
        else throw new CliError("edge_bad_request", `unknown flag: ${f}`);
      }
      if (paramsJson !== undefined && paramsStdin) {
        throw new CliError("edge_bad_request", "specify either --params-json or --params-stdin, not both");
      }
      let params: Record<string, unknown> = {};
      const rawParams = paramsStdin ? await readStdinAll() : paramsJson;
      if (rawParams !== undefined && rawParams.trim().length > 0) {
        let parsed: unknown;
        try { parsed = JSON.parse(rawParams); } catch { throw new CliError("edge_bad_request", "params must be valid JSON object"); }
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
          throw new CliError("edge_bad_request", "params must be a JSON object");
        }
        params = parsed as Record<string, unknown>;
      }
      args = {
        providerId,
        capabilityId,
        params,
        idempotencyKey: idempotencyKey && idempotencyKey.trim() ? idempotencyKey.trim() : `cli_${randomBytes(8).toString("hex")}`,
        ...(target !== undefined ? { target } : {}),
        ...(timeoutSec !== undefined ? { timeoutSec } : {}),
        ...(waitSec !== undefined ? { waitSec } : {}),
        ...(room !== undefined ? { room } : {}),
      };
    } else if (sub === "job") {
      tool = "edge_job";
      const action = argv[1];
      const jobId = argv[2];
      if (!action || !jobId || (action !== "status" && action !== "result" && action !== "cancel")) {
        throw new CliError("edge_bad_request", "usage: job <status|result|cancel> <jobId> [--cursor N] [--max-bytes N] [--room R]");
      }
      let cursor: number | undefined;
      let maxBytes: number | undefined;
      let room: string | undefined;
      for (let i = 3; i < argv.length; i++) {
        const f = argv[i]!;
        if (f === "--cursor") { cursor = parseNumberFlag(requireFlagValue(argv, i, f), f); i++; }
        else if (f === "--max-bytes") { maxBytes = parseNumberFlag(requireFlagValue(argv, i, f), f); i++; }
        else if (f === "--room") { room = requireFlagValue(argv, i, f); i++; }
        else throw new CliError("edge_bad_request", `unknown flag: ${f}`);
      }
      args = {
        jobId,
        action,
        ...(cursor !== undefined ? { cursor } : {}),
        ...(maxBytes !== undefined ? { maxBytes } : {}),
        ...(room !== undefined ? { room } : {}),
      };
    } else {
      throw new CliError("edge_bad_request", `unknown subcommand: ${sub}`);
    }

    let res: { readonly status: number; readonly body: Record<string, unknown> };
    try {
      res = await postEdge(baseUrl, { tool, args, ...(cancelOnAbort ? { cancelOnAbort: true } : {}) }, CALL_WAIT_MS, true);
    } catch (err) {
      if (shuttingDown) return 130;
      throw new CliError("edge_internal_error", scrubHookToken(err instanceof Error ? err.message : String(err)));
    }
    if (shuttingDown) return 130;

    if (res.status !== 200) {
      const code = typeof res.body.error === "string" ? res.body.error : `http_${res.status}`;
      const detail = typeof res.body.detail === "string" ? scrubHookToken(res.body.detail) : undefined;
      throw new CliError(code, detail);
    }

    const text = scrubHookToken(typeof res.body.text === "string" ? res.body.text : JSON.stringify(res.body));
    const isError = res.body.isError === true;
    if (isError) {
      process.stderr.write(`${text}\n`);
      return 1;
    }
    process.stdout.write(`${text}\n`);
    return 0;
  } finally {
    detachSignals();
  }
}

run().then(
  (code) => { if (!shuttingDown) process.exitCode = code; },
  (err) => {
    if (shuttingDown) return;
    if (err instanceof CliError) {
      process.stderr.write(`${JSON.stringify({ error: err.code, ...(err.detail ? { detail: scrubHookToken(err.detail) } : {}) })}\n`);
      process.exitCode = err.exitCode;
    } else {
      process.stderr.write(`${JSON.stringify({ error: "edge_internal_error", detail: scrubHookToken(err instanceof Error ? err.message : String(err)) })}\n`);
      process.exitCode = 1;
    }
  },
);

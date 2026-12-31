/** Local scriptable Edge CLI for managed AgentSwitch terminals (Edge v1a #7846).
 *
 *  Calls ONLY `POST ${AGENTSWITCH_TERMINAL_URL}/terminals/edge` with this terminal's own hook token
 *  (`x-agentswitch-terminal` + `Authorization: Bearer $AGENTSWITCH_TERMINAL_HOOK_TOKEN`).
 *  Never touches admin endpoints (`/edge/admin/*`, `/edge/devices`, `/edge/grants`) or `local-token`.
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
 */

import { randomBytes } from "node:crypto";
import { request, type ClientRequest } from "node:http";

const rawUrl = (process.env.AGENTSWITCH_TERMINAL_URL ?? "").trim();
const terminalId = (process.env.AGENTSWITCH_TERMINAL_ID ?? "").trim();
const hookToken = (process.env.AGENTSWITCH_TERMINAL_HOOK_TOKEN ?? "").trim();

const CALL_WAIT_MS = 60_000;
const CANCEL_WAIT_MS = 2_000;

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

let activeReq: ClientRequest | null = null;
let activeJobId: string | null = null;
let activeRoom: string | undefined;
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
            resolve({ status: res.statusCode ?? 0, body: { error: "edge_internal_error", raw: rawText.slice(0, 200) } });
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

function installSignalHandlers(baseUrl: string): () => void {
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
    const jobToCancel = activeJobId;
    if (!jobToCancel) {
      process.exit(code);
    }
    const cancelArgs: Record<string, unknown> = {
      jobId: jobToCancel,
      action: "cancel",
      ...(activeRoom ? { room: activeRoom } : {}),
    };
    void postEdge(baseUrl, { tool: "edge_job", args: cancelArgs }, CANCEL_WAIT_MS, false)
      .catch(() => undefined)
      .finally(() => process.exit(code));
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
  const detachSignals = installSignalHandlers(baseUrl);

  try {
    const sub = argv[0];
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
      activeRoom = room;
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
      activeJobId = action === "cancel" ? null : jobId;
      activeRoom = room;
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
      throw new CliError("edge_internal_error", err instanceof Error ? err.message : String(err));
    }
    if (shuttingDown) return 130;

    if (res.status !== 200) {
      const code = typeof res.body.error === "string" ? res.body.error : `http_${res.status}`;
      const detail = typeof res.body.detail === "string" ? res.body.detail : undefined;
      throw new CliError(code, detail);
    }

    const text = typeof res.body.text === "string" ? res.body.text : JSON.stringify(res.body);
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
      process.stderr.write(`${JSON.stringify({ error: err.code, ...(err.detail ? { detail: err.detail } : {}) })}\n`);
      process.exitCode = err.exitCode;
    } else {
      process.stderr.write(`${JSON.stringify({ error: "edge_internal_error", detail: err instanceof Error ? err.message : String(err) })}\n`);
      process.exitCode = 1;
    }
  },
);

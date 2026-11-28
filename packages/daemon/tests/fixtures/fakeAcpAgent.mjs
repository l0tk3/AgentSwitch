// A stand-in for an agent's ACP program (tests/acp*.test.ts): JSON-RPC on stdin and stdout, a line a message.
//   "hello …"   two pieces of an answer, then end_turn
//   "tool …"    a tool call that asks permission; allowed it completes, else it fails; then an answer saying which
//   "fail"      the prompt answers with a JSON-RPC error
//   "softfail"  an answer that is an error's text, end_turn (as agy does)
//   "empty"     end_turn with nothing (as pi does)
//   "slow"      a piece every 50 ms until cancelled
import { createInterface } from "node:readline";
const send = (m) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...m }) + "\n");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let next = 1000, cancelled = false;
const asks = new Map();
const ask = (method, params) => new Promise((resolve) => { const id = next++; asks.set(id, resolve); send({ id, method, params }); });
const options = [{ id: "model", category: "model", currentValue: "m1", options: [{ value: "m1" }, { value: "m2" }] }, { id: "reasoning_effort", category: "thought_level", currentValue: "low", options: [{ value: "low" }, { value: "high" }] }];
const SESSION = process.env.FAKE_ACP_SESSION || "acp-session-1";
const update = (u) => send({ method: "session/update", params: { sessionId: SESSION, update: u } });
const say = (text) => update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } });
async function prompt(text) {
  cancelled = false;
  if (text.startsWith("fail")) throw { code: -32000, message: "Internal error", data: { message: "400 request refused (E400)" } };
  if (text.startsWith("softfail")) { say("⚠ agent executor error: Error 400 refused"); return "end_turn"; }
  if (text.startsWith("empty")) return "end_turn";
  if (text.startsWith("slow")) { for (let i = 0; i < 200 && !cancelled; i++) { say(`piece${i} `); await sleep(50); } return cancelled ? "cancelled" : "end_turn"; }
  if (text.startsWith("tool")) {
    const call = { toolCallId: "t1", title: "Run `touch /tmp/x`", kind: "execute", status: "pending", rawInput: { command: "touch /tmp/x" } };
    update({ sessionUpdate: "tool_call", ...call });
    const r = await ask("session/request_permission", { sessionId: SESSION, toolCall: call, options: [{ optionId: "yes", name: "Allow", kind: "allow_once" }, { optionId: "no", name: "Deny", kind: "reject_once" }] });
    const picked = r?.outcome?.outcome === "selected" ? r.outcome.optionId : "cancelled";
    update({ sessionUpdate: "tool_call_update", toolCallId: "t1", status: picked === "yes" ? "completed" : "failed" });
    if (picked === "cancelled") return "cancelled";
    say(picked === "yes" ? "ran it" : "was not allowed");
    return "end_turn";
  }
  update({ sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "thinking…" } });
  say("Hel"); await sleep(20); say(`lo: ${text}`);
  return "end_turn";
}
createInterface({ input: process.stdin }).on("line", async (line) => {
  let m; try { m = JSON.parse(line); } catch { return; }
  if (m.method === undefined) { asks.get(m.id)?.(m.result ?? null); asks.delete(m.id); return; }
  const p = m.params ?? {};
  try {
    switch (m.method) {
      case "initialize": return send({ id: m.id, result: { protocolVersion: 1, agentCapabilities: { loadSession: true }, authMethods: [{ id: "key", name: "Key" }] } });
      case "authenticate": return send({ id: m.id, result: {} });
      case "session/new": return send({ id: m.id, result: { sessionId: SESSION, configOptions: options, modes: { currentModeId: "ask", availableModes: [{ id: "ask", name: "Ask" }, { id: "auto", name: "Auto" }] } } });
      case "session/load": say("an old answer, replayed"); return send({ id: m.id, result: { configOptions: options } });
      case "session/set_config_option": { const o = options.find((x) => x.id === p.configId); if (!o) throw { code: -32602, message: "no such option" }; o.currentValue = p.value; update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: `[${p.configId}=${p.value}]` } }); return send({ id: m.id, result: { configOptions: options } }); }
      case "session/set_mode": return send({ id: m.id, result: {} });
      case "session/cancel": cancelled = true; for (const [id, r] of asks) { r({ outcome: { outcome: "cancelled" } }); asks.delete(id); } return;
      case "session/prompt": return send({ id: m.id, result: { stopReason: await prompt(String(p.prompt?.[0]?.text ?? "")) } });
      default: return send({ id: m.id, error: { code: -32601, message: "Method not found" } });
    }
  } catch (e) { send({ id: m.id, error: e && e.code ? e : { code: -32603, message: String(e) } }); }
});
process.stdin.on("end", () => process.exit(0));

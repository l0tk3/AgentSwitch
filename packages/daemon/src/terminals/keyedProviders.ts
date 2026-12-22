/** OpenCode, pi and Grok under a profile that pays by a key (docs/profiles-v0.md §3.6.3): each is told of one provider
 *  of AgentSwitch's own — the address, the API it speaks, the models — in the way that agent takes one, for the
 *  terminals of that profile alone. The user's own configuration of the agent is not written.
 *
 *  - pi: our extension registers it (`pi.registerProvider`, piExtension.ts) from this terminal's environment. The key
 *    is a command (`!…`) pi runs when it sends.
 *  - Grok: tables of ours in the `config.toml` of the profile's own `GROK_HOME`. The key is a command too
 *    (`[auth_provider]`). `GROK_CONFIG` does not take such tables (measured, 1.0.116).
 *  - OpenCode: in the terminal's own `opencode.json`. It takes a key from its environment (no command): the program is
 *    started by a small script that asks for the key first, so what OpenCode runs can read it, as with Antigravity.
 *
 *  All three measured against a stand-in on this machine with each of the three APIs (pi 1.10.0, OpenCode 2.3.2, Grok
 *  1.0.116). */

import { existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { anthropicRoot, type Wire } from "../core/wire.js";

export const KEYED_PROVIDER = "agentswitch";
/** The variable OpenCode reads the key from. */
export const OPENCODE_KEY_VAR = "AGENTSWITCH_API_KEY";
/** What pi's extension reads the provider from: JSON, no key in it. */
export const PI_PROVIDER_VAR = "AGENTSWITCH_PI_PROVIDER";

export type KeyedApi = { readonly name: string; readonly baseUrl?: string | undefined; readonly model?: string | undefined; readonly models?: readonly string[] | undefined; readonly wire?: Wire | undefined };

/** A model as the address names it, without our provider's name before it (how OpenCode and pi say what they are on). */
export const bareModel = (model: string): string => (model.startsWith(`${KEYED_PROVIDER}/`) ? model.slice(KEYED_PROVIDER.length + 1) : model);

/** The model such a terminal starts on: the one chosen, else the profile's. */
export function keyedModel(api: KeyedApi, chosen: string | undefined): string {
  const model = chosen ? bareModel(chosen) : api.model ?? api.models?.[0];
  if (!model) throw new Error("这个配置还没有选模型。");
  return model;
}

/** Every model it is told of, the one it starts on first. */
const modelsOf = (api: KeyedApi, chosen: string | undefined): string[] =>
  [...new Set([keyedModel(api, chosen), ...(api.model ? [api.model] : []), ...(api.models ?? [])])];

/** Anthropic's own SDK (pi) adds the `/v1` itself; OpenCode and Grok do not. */
const versioned = (base: string, wire: Wire): string => (wire === "messages" ? `${anthropicRoot(base)}/v1` : base.replace(/\/+$/, ""));
const addressOf = (api: KeyedApi): string => { if (!api.baseUrl) throw new Error("这个配置还没有地址。"); return api.baseUrl; };

const shWord = (s: string): string => `'${s.replace(/'/g, "'\\''")}'`;
/** The command that prints this terminal's key (hookClient.ts `key`). */
const keyCommand = (node: string, script: string): string => `${shWord(node)} ${shWord(script)} key`;

const PI_API: Record<Wire, string> = { chat: "openai-completions", responses: "openai-responses", messages: "anthropic-messages" };
/** What pi's extension registers. An address says nothing of a model's size or whether it thinks: a common size is
 *  given, and no level of thinking is sent. */
export function piProvider(api: KeyedApi, chosen: string | undefined, node: string, script: string): Record<string, unknown> {
  const wire = api.wire ?? "chat", base = addressOf(api);
  return { name: api.name, baseUrl: wire === "messages" ? anthropicRoot(base) : versioned(base, wire), apiKey: `!${keyCommand(node, script)}`, api: PI_API[wire],
    models: modelsOf(api, chosen).map((id) => ({ id, name: id, reasoning: false, input: ["text", "image"], cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 128_000, maxTokens: 8_192 })) };
}

const OPENCODE_PACKAGE: Record<Wire, string> = { chat: "@opencode/ai/providers/openai-compatible", responses: "@opencode/ai/providers/openai", messages: "@opencode/ai/providers/anthropic" };
/** The `providers` of the terminal's own `opencode.json`. */
export function opencodeProviders(api: KeyedApi, chosen: string | undefined): Record<string, unknown> {
  const wire = api.wire ?? "chat";
  return { [KEYED_PROVIDER]: { name: api.name, env: [OPENCODE_KEY_VAR], package: OPENCODE_PACKAGE[wire],
    settings: { baseURL: versioned(addressOf(api), wire), apiKey: `{env:${OPENCODE_KEY_VAR}}` },
    models: Object.fromEntries(modelsOf(api, chosen).map((id) => [id, { name: id }])) } };
}

/** A program of this terminal's that asks for the key and then is OpenCode (`exec`); without a key nothing starts. */
export function opencodeKeyed(dir: string, node: string, script: string, opencode: string): string {
  const file = join(dir, "opencode-keyed");
  writeFileSync(file, `#!/bin/sh\nk="$(${keyCommand(node, script)})" || exit 1\n${OPENCODE_KEY_VAR}="$k" exec ${shWord(opencode)} "$@"\n`, { mode: 0o700 });
  return file;
}

const GROK_API: Record<Wire, string> = { chat: "chat_completions", responses: "responses", messages: "messages" };
/** Our own tables of a config.toml: the key's command, and the models that name it. */
const OURS = `auth_provider = "${KEYED_PROVIDER}"`;

/** `text` (a config.toml) with our tables at its end, in place of the ones there before. They are known one by one, not
 *  as a block: Grok writes the file anew itself, and puts tables of its own between ours (seen, 1.0.116). A model the
 *  file has a table of its own for keeps that one. */
export function withGrokProvider(text: string, api: KeyedApi, chosen: string | undefined, node: string, script: string): string {
  const tables: string[][] = [[]];
  for (const line of text.split("\n")) { if (/^\s*\[/.test(line)) tables.push([]); tables[tables.length - 1]!.push(line); }
  const head = (t: readonly string[]) => t[0]?.trim() ?? "";
  const rest = tables.filter((t) => !(head(t) === `[auth_provider.${KEYED_PROVIDER}]` || (/^\[model\./.test(head(t)) && t.some((l) => l.trim() === OURS))));
  const own = new Set(rest.map(head)), kept = rest.map((t) => t.join("\n")).join("\n").trimEnd();
  const wire = api.wire ?? "chat", base = versioned(addressOf(api), wire), q = JSON.stringify;
  const models = modelsOf(api, chosen).filter((id) => !own.has(`[model.${q(id)}]`) && !own.has(`[model.${id}]`))
    .map((id) => `[model.${q(id)}]\nmodel = ${q(id)}\nname = ${q(id)}\nbase_url = ${q(base)}\napi_backend = ${q(GROK_API[wire])}\n${OURS}\n`);
  return `${kept ? `${kept}\n\n` : ""}${[`[auth_provider.${KEYED_PROVIDER}]\ncommand = ${q(keyCommand(node, script))}\n`, ...models].join("\n")}`;
}

/** The same, in the profile's own folder. Throws when it cannot be written: Grok would start signed in to nobody. */
export function writeGrokProvider(home: string, api: KeyedApi, chosen: string | undefined, node: string, script: string): void {
  const file = join(home, "config.toml");
  const had = existsSync(file) ? readFileSync(file, "utf8") : "";
  const next = withGrokProvider(had, api, chosen, node, script);
  if (next === had) return;
  const part = `${file}.agentswitch-${process.pid}.part`;
  writeFileSync(part, next, { mode: 0o600 });
  renameSync(part, file);
}

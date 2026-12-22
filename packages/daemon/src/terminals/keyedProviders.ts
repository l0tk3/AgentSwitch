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
import { tomlTables } from "./tomlTables.js";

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
/** Said on the header's line of each table of ours: Grok writes the file anew itself and keeps it (seen, 1.0.116). */
const MARK = "# AgentSwitch";
const XAI_API = "https://api.x.ai/v1";
/** A line of a model's table that is ours to write; what else stands in the table is the user's. */
const MODEL_LINE = /^\s*(?:model|name|base_url|api_backend|auth_provider)\s*=/;
const conflict = (what: string): Error => new Error(`这个配置目录里的 config.toml ${what}，没有改它，Grok 也没有启动。`);
const siteOf = (url: string): string | null => { try { return new URL(url).origin; } catch { return null; } };

/** `text` (a config.toml) with our tables, in place of those there before: a table is ours by its mark, and what the
 *  user added to one stays. A model the user has a table of their own for keeps that one. Throws, the file to be left
 *  as it is, when the text cannot be followed or says something of its own where ours must stand. */
export function withGrokProvider(text: string, api: KeyedApi, chosen: string | undefined, node: string, script: string): string {
  const tables = tomlTables(text);
  if (!tables) throw conflict("读不懂");
  const wire = api.wire ?? "chat", base = versioned(api.baseUrl ?? XAI_API, wire), q = JSON.stringify;
  const lines = (id: string) => [`model = ${q(id)}`, `name = ${q(id)}`, `base_url = ${q(base)}`, `api_backend = ${q(GROK_API[wire])}`, `auth_provider = ${q(KEYED_PROVIDER)}`];
  const helper = [`[auth_provider.${KEYED_PROVIDER}] ${MARK}`, `command = ${q(keyCommand(node, script))}`];
  const wanted = modelsOf(api, chosen), kept: string[] = [], own = new Set<string>();
  for (const t of tables) {
    const [kind, id] = t.path, header = t.text.split("\n", 1)[0]!.trim();
    if (!t.path.length && t.keys.some((k) => k === "model" || k === "auth_provider")) throw conflict("在开头写了 model 或 auth_provider");
    if (t.path.length === 1 && (kind === "model" || kind === "auth_provider") && (t.array || t.keys.length)) throw conflict(`有一张自己的 [${kind}]`);
    const ours = t.path.length === 2 && !t.array && header.endsWith(MARK);
    if (kind === "auth_provider" && id === KEYED_PROVIDER) {
      if (!ours) throw conflict(`有一张自己的 [auth_provider.${KEYED_PROVIDER}]`);
      kept.push(t.text.split("\n").slice(1).filter((l) => !/^command\s*=/.test(l)).join("\n"));
    } else if (kind === "model" && ours && id !== undefined) {
      const theirs = t.text.split("\n").slice(1).filter((l) => !MODEL_LINE.test(l));
      // Something of the user's in it: it stays a table, at the address of now.
      if (theirs.some((l) => l.trim() && !l.trim().startsWith("#"))) { own.add(id); kept.push([`[model.${q(id)}] ${MARK}`, ...lines(id), ...theirs].join("\n")); }
      else kept.push(theirs.join("\n"));
    } else {
      if (kind === "model" && id !== undefined) {
        own.add(id);
        // Theirs, with our key: only to the site the key is for.
        const said = /^\s*base_url\s*=\s*(?:"([^"]*)"|'([^']*)')/m.exec(t.text), at = said?.[1] ?? said?.[2];
        if (/^\s*auth_provider\s*=\s*["']agentswitch["']/m.test(t.text) && at !== undefined && siteOf(at) !== siteOf(base)) throw conflict(`的 [model.${q(id)}] 把这个配置的 key 用在别的地址`);
      }
      kept.push(t.text);
    }
  }
  const rest = kept.join("").trimEnd();
  const added = [helper, ...wanted.filter((id) => !own.has(id)).map((id) => [`[model.${q(id)}] ${MARK}`, ...lines(id)])].map((t) => `${t.join("\n")}\n`).join("\n");
  const next = `${rest ? `${rest}\n\n` : ""}${added}`;
  // Looked at once more before it is anybody's file: followed to its end, no table twice.
  const names = tomlTables(next)?.filter((t) => t.path.length && !t.array).map((t) => q(t.path));
  if (!names || new Set(names).size !== names.length) throw conflict("和要写的内容对不上");
  return next;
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

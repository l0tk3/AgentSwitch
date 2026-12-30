#!/usr/bin/env node
// A stand-in for `codex -c <hooks…> app-server` (codexHooks.test.ts): answers initialize, hooks/list and
// config/batchWrite over JSON lines. The hooks are the -c flags it was given; their trust lives in FAKE_CODEX_STATE (a
// JSON file of key → trusted hash). FAKE_CODEX_MODE=old lists no hooks (a Codex without them).
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { createInterface } from "node:readline";

const flags = [];
for (let i = 2; i < process.argv.length; i++) if (process.argv[i] === "-c") flags.push(process.argv[++i]);
const statePath = process.env.FAKE_CODEX_STATE;
const configPath = process.env.FAKE_CODEX_CONFIG;
const state = () => (statePath && existsSync(statePath) ? JSON.parse(readFileSync(statePath, "utf8")) : {});
const configRaw = () => (configPath && existsSync(configPath) ? readFileSync(configPath, "utf8") : "{}");
const config = () => JSON.parse(configRaw());
const configVersion = () => "sha256:" + createHash("sha256").update(configRaw()).digest("hex");
const snake = (e) => e.replace(/[A-Z]/g, (c, i) => (i ? "_" : "") + c.toLowerCase());
const hooks = () => (process.env.FAKE_CODEX_MODE === "old" ? [] : flags.filter((f) => f.startsWith("hooks.")).map((f) => {
  const event = f.slice("hooks.".length, f.indexOf("="));
  const key = `/<session-flags>/config.toml:${snake(event)}:0:0`;
  const currentHash = "sha256:" + createHash("sha256").update(f).digest("hex");
  const trusted = state()[key];
  return { key, eventName: event, source: "sessionFlags", currentHash, trustStatus: trusted === currentHash ? "trusted" : trusted ? "modified" : "untrusted" };
}));
const send = (m) => process.stdout.write(JSON.stringify(m) + "\n");
createInterface({ input: process.stdin }).on("line", (line) => {
  const m = JSON.parse(line);
  if (m.method === "initialize") send({ id: m.id, result: {} });
  else if (m.method === "hooks/list") send({ id: m.id, result: { data: [{ cwd: m.params.cwds[0], hooks: hooks(), warnings: [], errors: [] }] } });
  else if (m.method === "config/read") {
    if (process.env.FAKE_CODEX_NO_CONFIG_READ === "1") {
      send({ id: m.id, error: { code: -32601, message: "config/read not supported" } });
    } else if (!configPath) {
      // Legacy hook-only tests without FAKE_CODEX_CONFIG: report empty config so no extra write/log occurs.
      send({ id: m.id, result: { config: {}, ...(m.params?.includeLayers ? { layers: [{ name: { type: "user", file: "/fake/config.toml", profile: null }, version: "sha256:empty", config: {} }] } : {}) } });
    } else {
      const c = config();
      const version = process.env.FAKE_CODEX_NO_LAYER_VERSION === "1" ? null : configVersion();
      if (process.env.FAKE_CODEX_RACE_AFTER_READ) {
        writeFileSync(configPath, process.env.FAKE_CODEX_RACE_AFTER_READ);
      }
      send({
        id: m.id,
        result: {
          config: c,
          ...(m.params?.includeLayers ? { layers: [{ name: { type: "user", file: configPath, profile: null }, version, config: c }] } : {}),
        },
      });
    }
  } else if (m.method === "config/batchWrite") {
    const s = state();
    let hookWrote = false;
    const isPermEdit = m.params.edits.some((e) => e.keyPath === "default_permissions" || e.keyPath === "permissions.agentswitch");
    if (isPermEdit && configPath && m.params.expectedVersion !== undefined && m.params.expectedVersion !== configVersion()) {
      send({ id: m.id, error: { code: -32600, message: "configVersionConflict" } });
      return;
    }
    const c = config();
    let cfgWrote = false;
    for (const e of m.params.edits) {
      const key = /^hooks\.state\.("[^"]+")\.trusted_hash$/.exec(e.keyPath)?.[1];
      if (key) { s[JSON.parse(key)] = e.value; hookWrote = true; }
      else if (e.keyPath === "default_permissions") { c.default_permissions = e.value; cfgWrote = true; }
      else if (e.keyPath === "permissions.agentswitch") { c.permissions = { ...(c.permissions ?? {}), agentswitch: e.value }; cfgWrote = true; }
    }
    if (hookWrote && statePath) writeFileSync(statePath, JSON.stringify(s));
    if (cfgWrote && configPath) writeFileSync(configPath, JSON.stringify(c));
    send({ id: m.id, result: { status: "ok" } });
  } else if (m.id !== undefined) {
    send({ id: m.id, error: { code: -32601, message: `unknown method ${m.method}` } });
  }
});

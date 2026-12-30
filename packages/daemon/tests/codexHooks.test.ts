import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { describe, expect, it } from "vitest";
import { CODEX_HOOK_EVENTS, CodexHookTrust, codexHookArgs, codexPermissionFallbackEdits, codexPermissionFallbackPlan } from "../src/terminals/codexHooks.js";
import { agentLauncher } from "../src/terminals/launch.js";

const FAKE = resolve(import.meta.dirname, "fixtures", "fakeCodexAppServer.mjs");

describe("Codex hooks in AgentSwitch's terminals", () => {
  it("gives every event the hook command, the permission one a long wait, tool events a matcher", () => {
    const args = codexHookArgs('"/n" "/h.js"', 10, 1800);
    expect(args.filter((a) => a === "-c")).toHaveLength(CODEX_HOOK_EVENTS.length);
    expect(args).toContain('hooks.PermissionRequest=[{matcher="*",hooks=[{type="command",command="\\"/n\\" \\"/h.js\\"",timeout=1800}]}]');
    expect(args).toContain('hooks.Stop=[{hooks=[{type="command",command="\\"/n\\" \\"/h.js\\"",timeout=10}]}]');
  });

  it("has the user's Codex trust them once, through Codex; a changed hook is trusted again; an old Codex is not", async () => {
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-codex-trust-"));
    const state = join(dir, "state.json");
    const env = { ...process.env, FAKE_CODEX_STATE: state };
    const args = codexHookArgs('"/n" "/h.js"', 10, 1800);
    const lines: string[] = [];
    const trust = new CodexHookTrust({ binary: FAKE, args, env, log: (l) => lines.push(l) });
    expect(trust.trusted).toBe(false);
    expect(await trust.ensure()).toBe(true);
    expect(trust.trusted).toBe(true);
    expect(Object.keys(JSON.parse(readFileSync(state, "utf8")))).toHaveLength(CODEX_HOOK_EVENTS.length);
    expect(lines.join("\n")).toContain("trusted 6");
    // trusted already: nothing written
    writeFileSync(state, readFileSync(state));
    const again = new CodexHookTrust({ binary: FAKE, args, env, log: (l) => lines.push(l) });
    lines.length = 0;
    expect(await again.ensure()).toBe(true);
    expect(lines).toEqual([]);
    // the hook command changed (the app moved): its hashes are trusted afresh
    const moved = new CodexHookTrust({ binary: FAKE, args: codexHookArgs('"/n" "/elsewhere/h.js"', 10, 1800), env, log: () => undefined });
    expect(await moved.ensure()).toBe(true);
    // another copy wrote its hashes under the same keys: a recent check stands, a terminal about to start checks again
    lines.length = 0;
    expect(await trust.ensure()).toBe(true);
    expect(lines).toEqual([]);
    const checking = trust.ensure({ fresh: true });
    expect(trust.trusted).toBe(false);   // not known while it checks: a terminal that cannot wait goes without the hooks
    expect(await checking).toBe(true);
    expect(lines.join("\n")).toContain("trusted 6");
    // a Codex without hooks: not trusted, and said why
    const old = new CodexHookTrust({ binary: FAKE, args, env: { ...env, FAKE_CODEX_MODE: "old" }, log: (l) => lines.push(l) });
    expect(await old.ensure()).toBe(false);
    expect(old.trusted).toBe(false);
    expect(lines.join("\n")).toContain("too old for hooks");
  });

  it("a Codex terminal gets the hooks, and its status from them, only once they are trusted", () => {
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-codex-launch-"));
    let trusted = false;
    const launch = agentLauncher({ binaries: { codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:1", stateDir: dir, node: "/n", hookScript: "/h.js", env: {}, codexHooks: () => trusted });
    const req = { id: "t1", harness: "codex" as const, cwd: dir, hookToken: "tok", mode: "manual" as const, cols: 80, rows: 24 };
    const before = launch(req);
    expect(before.hooks).toBe(false);
    expect(before.args.some((a) => a.startsWith("hooks."))).toBe(false);
    trusted = true;
    const after = launch(req);
    expect(after.hooks).toBe(true);
    expect(after.args.filter((a) => a.startsWith("hooks."))).toEqual(codexHookArgs('"/n" "/h.js"', 10, 1800).filter((a) => a !== "-c"));
  });

  it("writes fallback permissions.agentswitch only when default_permissions is explicit, guarded by user-layer expectedVersion (#7057, #7102, #7103)", async () => {
    // Pure edit checks: never inject default_permissions into configs that do not already set it
    expect(codexPermissionFallbackEdits({})).toEqual([]);
    expect(codexPermissionFallbackEdits({ sandbox_mode: "read-only" })).toEqual([]);
    expect(codexPermissionFallbackEdits({ sandbox_mode: "workspace-write" })).toEqual([]);
    expect(codexPermissionFallbackEdits({ sandbox_mode: "danger-full-access" })).toEqual([]);
    expect(codexPermissionFallbackEdits({ default_permissions: "   " })).toEqual([]);
    expect(codexPermissionFallbackEdits({ default_permissions: ":workspace" })).toEqual([
      { keyPath: "permissions.agentswitch", value: { extends: ":read-only" }, mergeStrategy: "replace" },
    ]);
    expect(codexPermissionFallbackEdits({ default_permissions: ":workspace", permissions: { agentswitch: { extends: ":workspace" } } })).toEqual([]);

    // Plan checks: requires user layer version + explicit user-layer default_permissions + no existing agentswitch in either layer
    const baseUserLayer = { name: { type: "user", file: "/u/config.toml", profile: null }, version: "sha256:v1", config: { default_permissions: ":workspace" } };
    expect(codexPermissionFallbackPlan({ config: { default_permissions: ":workspace" }, layers: [baseUserLayer] })).toEqual({
      edits: [{ keyPath: "permissions.agentswitch", value: { extends: ":read-only" }, mergeStrategy: "replace" }],
      expectedVersion: "sha256:v1",
    });
    // Missing user layer version -> refuse blind write
    expect(codexPermissionFallbackPlan({ config: { default_permissions: ":workspace" }, layers: [{ ...baseUserLayer, version: null }] })).toBeNull();
    // default_permissions only from sessionFlags/system/profile, not user config.toml -> skip
    expect(codexPermissionFallbackPlan({
      config: { default_permissions: ":workspace" },
      layers: [
        { name: { type: "sessionFlags" }, version: "sha256:sf", config: { default_permissions: ":workspace" } },
        { ...baseUserLayer, config: {} },
      ],
    })).toBeNull();
    // System layer already provides permissions.agentswitch -> skip
    expect(codexPermissionFallbackPlan({
      config: { default_permissions: ":workspace", permissions: { agentswitch: { extends: ":workspace" } } },
      layers: [baseUserLayer],
    })).toBeNull();

    // End-to-end through CodexHookTrust + fakeCodexAppServer
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-codex-perm-"));
    const state = join(dir, "state.json");
    const args = codexHookArgs('"/n" "/h.js"', 10, 1800);

    // 1) Legacy sandbox_mode config without default_permissions: untouched!
    const legacyCfg = join(dir, "legacy.json");
    writeFileSync(legacyCfg, JSON.stringify({ sandbox_mode: "workspace-write" }));
    const legacyTrust = new CodexHookTrust({ binary: FAKE, args, env: { ...process.env, FAKE_CODEX_STATE: state, FAKE_CODEX_CONFIG: legacyCfg }, log: () => undefined });
    expect(await legacyTrust.ensure()).toBe(true);
    expect(JSON.parse(readFileSync(legacyCfg, "utf8"))).toEqual({ sandbox_mode: "workspace-write" });

    // 2) Explicit default_permissions without agentswitch: adds least-privilege fallback with expectedVersion
    const cfg = join(dir, "explicit.json");
    writeFileSync(cfg, JSON.stringify({ default_permissions: ":workspace" }));
    const env = { ...process.env, FAKE_CODEX_STATE: state, FAKE_CODEX_CONFIG: cfg };
    const lines: string[] = [];
    const trust = new CodexHookTrust({ binary: FAKE, args, env, log: (l) => lines.push(l) });
    expect(await trust.ensure()).toBe(true);
    expect(JSON.parse(readFileSync(cfg, "utf8"))).toEqual({
      default_permissions: ":workspace",
      permissions: { agentswitch: { extends: ":read-only" } },
    });
    expect(lines.join("\n")).toContain("added fallback permissions.agentswitch");

    // 3) Second run is a complete no-op
    lines.length = 0;
    const again = new CodexHookTrust({ binary: FAKE, args, env, log: (l) => lines.push(l) });
    expect(await again.ensure()).toBe(true);
    expect(lines).toEqual([]);

    // 4) Concurrent save between config/read and config/batchWrite hits expectedVersion conflict and preserves user edit (#7103)
    const raceCfg = join(dir, "race.json");
    const concurrentSave = JSON.stringify({ default_permissions: ":workspace", permissions: { agentswitch: { extends: ":workspace" } } });
    writeFileSync(raceCfg, JSON.stringify({ default_permissions: ":workspace" }));
    const raceLines: string[] = [];
    const raceTrust = new CodexHookTrust({
      binary: FAKE,
      args,
      env: { ...process.env, FAKE_CODEX_STATE: state, FAKE_CODEX_CONFIG: raceCfg, FAKE_CODEX_RACE_AFTER_READ: concurrentSave },
      log: (l) => raceLines.push(l),
    });
    expect(await raceTrust.ensure()).toBe(true);
    expect(readFileSync(raceCfg, "utf8")).toBe(concurrentSave);
    expect(raceLines.join("\n")).toContain("configVersionConflict");

    // 5) Missing user layer version refuses blind write
    const noVerCfg = join(dir, "nover.json");
    writeFileSync(noVerCfg, JSON.stringify({ default_permissions: ":workspace" }));
    const noVerTrust = new CodexHookTrust({
      binary: FAKE,
      args,
      env: { ...process.env, FAKE_CODEX_STATE: state, FAKE_CODEX_CONFIG: noVerCfg, FAKE_CODEX_NO_LAYER_VERSION: "1" },
      log: () => undefined,
    });
    expect(await noVerTrust.ensure()).toBe(true);
    expect(JSON.parse(readFileSync(noVerCfg, "utf8"))).toEqual({ default_permissions: ":workspace" });

    // 6) Older Codex without config/read never breaks hook trust
    const noRead = new CodexHookTrust({ binary: FAKE, args, env: { ...env, FAKE_CODEX_NO_CONFIG_READ: "1" }, log: () => undefined });
    expect(await noRead.ensure()).toBe(true);
  });
});

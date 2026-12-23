import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { parseAgyUsageWindows, subscriptionHealth } from "../src/profileHealthProviders.js";
import type { ExitPool } from "../src/browser/exits.js";
import { ProfileHealthChecks } from "../src/profiles/health.js";
import type { ProfileStore } from "../src/profiles/store.js";
import type { ApiKeys, ModelProbe } from "../src/profiles/apiKeys.js";
import { Hono } from "hono";
import { mountProfiles } from "../src/api/profiles.js";
import type { ApiDeps } from "../src/api/shared.js";
import { markRemote } from "../src/core/caller.js";

function setup(result: ModelProbe = { models: ["model-a"] }) {
  const seen: unknown[] = [], paid = { rev: 0 };
  const store = {
    all: () => ({ "claude-code": { profiles: [{ id: "default" }, { id: "api123" }, { id: "sub123" }] } }),
    apiOf: (_a: string, id: string) => id === "api123" ? { key: "encrypted", baseUrl: "https://relay.example" } : null,
    apiRev: () => paid.rev,
  } as unknown as ProfileStore;
  const keys = { models: async (agent: string, args: unknown) => { seen.push([agent, args]); return result; } } as unknown as ApiKeys;
  const health = new ProfileHealthChecks(store, keys, async (agent, id) => {
    seen.push([agent, id]);
    return { status: "healthy", message: "usage read", windows: [{ label: "5h", usedPercent: 23, resetsAt: 1000 }] };
  });
  return { health, store, seen, paid };
}

describe("per-profile health", () => {
  it("uses an API profile's own address and stored key, and keeps the result separately", async () => {
    const { health, seen } = setup();
    expect((await health.check("claude-code", "api123")).status).toBe("healthy");
    expect(seen).toEqual([["claude-code", { profile: "api123", baseUrl: "https://relay.example" }]]);
    expect(Object.keys(health.current())).toEqual(["claude-code.api123"]);
  });
  it.each([
    [{ refused: 401 }, "unhealthy"], [{ unlisted: true }, "unknown"], [{ status: 429 }, "unhealthy"],
    [{ unreachable: "secret proxy password" }, "unhealthy"],
  ] as const)("distinguishes API failures without exposing response secrets: %j", async (result, status) => {
    const { health } = setup(result);
    const reading = await health.check("claude-code", "api123");
    expect(reading.status).toBe(status);
    expect(JSON.stringify(reading)).not.toContain("secret proxy password");
  });
  it("tells no result of a key or address changed since, nor lets a new one wait on the old one's check", async () => {
    const { health, seen, paid } = setup();
    const before = health.check("claude-code", "api123");
    paid.rev++;
    const after = health.check("claude-code", "api123");
    await Promise.all([before, after]);
    expect(seen).toHaveLength(2);
    expect(Object.keys(health.current())).toEqual(["claude-code.api123"]);
    paid.rev++;
    expect(health.current()).toEqual({});
  });
  it("uses the requested subscription and coalesces simultaneous checks", async () => {
    const { health, seen } = setup();
    const [a, b] = await Promise.all([health.check("claude-code", "sub123"), health.check("claude-code", "sub123")]);
    expect(a).toEqual(b);
    expect(a.windows[0]?.usedPercent).toBe(23);
    expect(seen).toEqual([["claude-code", "sub123"]]);
    expect(() => health.check("claude-code", "missing")).toThrow("no such profile");
  });
  it("checks locally and for authenticated paired devices", async () => {
    const { health, store } = setup();
    const app = new Hono();
    mountProfiles(app, { profiles: store, profileHealth: health } as ApiDeps);
    expect((await app.request("/profiles/claude-code/sub123/health", { method: "POST" }, markRemote({}, { deviceId: "phone" }))).status).toBe(200);
    const response = await app.request("/profiles/claude-code/sub123/health", { method: "POST" });
    expect(response.status).toBe(200);
    expect((await response.json()).windows).toHaveLength(1);
    expect((await app.request("/profiles/claude-code/missing/health", { method: "POST" })).status).toBe(404);
  });

  it("parses agy usage --json windows and checks agy Default subscription health (#5070)", async () => {
    const sample = JSON.stringify({
      status: "SUCCESS",
      command: {
        name: "usage",
        data: {
          groups: [
            {
              name: "Gemini Models",
              buckets: [
                { id: "gemini-weekly", window: "weekly", remaining_fraction: 0.9313, reset_time: "2026-12-30T12:17:48Z" },
                { id: "gemini-5h", window: "5h", remaining_fraction: 0.8984, reset_time: "2026-12-23T22:17:48Z" },
              ],
            },
            {
              name: "Claude and GPT models",
              buckets: [
                { id: "3p-weekly", window: "weekly", remaining_fraction: 1 },
                { id: "3p-5h", window: "5h", remaining_fraction: 0.5 },
              ],
            },
          ],
        },
      },
    });
    expect(parseAgyUsageWindows(sample)).toEqual([
      { label: "5h", usedPercent: 10, resetsAt: Math.floor(Date.parse("2026-12-23T22:17:48Z") / 1000) },
      { label: "7d", usedPercent: 7, resetsAt: Math.floor(Date.parse("2026-12-30T12:17:48Z") / 1000) },
      { label: "5h 3P", usedPercent: 50, resetsAt: null },
      { label: "7d 3P", usedPercent: 0, resetsAt: null },
    ]);
    expect(parseAgyUsageWindows("not json")).toBeNull();
    expect(parseAgyUsageWindows(JSON.stringify({ status: "ERROR" }))).toBeNull();

    const dir = mkdtempSync(join(tmpdir(), "agentswitch-agy-health-"));
    try {
      const bin = join(dir, "fake-agy");
      const modeFile = join(dir, "mode");
      writeFileSync(bin, `#!/bin/sh
mode=$(cat "${modeFile}")
if [ "$mode" = "ok" ]; then
  printf '%s' '${sample.replace(/'/g, "'\\''")}'
elif [ "$mode" = "exhausted" ]; then
  printf '%s' '{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0}]}]}}}'
else
  echo "not authenticated" >&2
  exit 1
fi
`);
      chmodSync(bin, 0o755);
      const fakeStore = { homeOf: () => null, proxyOf: () => null } as unknown as ProfileStore;
      const check = subscriptionHealth(fakeStore, {} as ExitPool, { agy: bin });

      writeFileSync(modeFile, "ok");
      const ok = await check("agy", "default", new AbortController().signal);
      expect(ok.status).toBe("healthy");
      expect(ok.windows).toHaveLength(4);

      writeFileSync(modeFile, "exhausted");
      const warn = await check("agy", "default", new AbortController().signal);
      expect(warn.status).toBe("warning");
      expect(warn.windows).toEqual([{ label: "5h", usedPercent: 100, resetsAt: null }]);

      writeFileSync(modeFile, "fail");
      const bad = await check("agy", "default", new AbortController().signal);
      expect(bad.status).toBe("unhealthy");
      expect(bad.windows).toEqual([]);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

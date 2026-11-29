/** A Codex profile that pays by a key through a relay (docs/profiles-v0.md §3.6, users #836 and #839): an address
 *  written without its `/v1` is corrected, a web page is said to be one, and the relay's models become Codex's own
 *  catalog for the terminal. Everything here is a made-up relay: no network, no real key. */

import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { ApiKeys, PAGE_NOT_API, probeModels } from "../src/profiles/apiKeys.js";
import { ProfileStore } from "../src/profiles/store.js";
import { codexCatalog, writeCodexCatalog } from "../src/terminals/codexCatalog.js";
import { agentLauncher } from "../src/terminals/launch.js";

const PAGE = "<!doctype html><html><body>New API</body></html>";
const LIST = JSON.stringify({ object: "list", data: [{ id: "gpt-6-sol" }, { id: "gpt-daybreak-blue-latest" }] });

/** A relay: `routes` by path; anything else its web page with 200, as such sites answer what they do not know. */
function relay(routes: Record<string, string>, seen: string[] = []): typeof fetch {
  return (async (url: string | URL) => {
    const path = new URL(String(url)).pathname;
    seen.push(path);
    const body = routes[path];
    return body !== undefined ? new Response(body, { status: 200, headers: { "content-type": "application/json" } })
      : new Response(PAGE, { status: 200, headers: { "content-type": "text/html; charset=utf-8" } });
  }) as unknown as typeof fetch;
}

describe("asking a relay for its models", () => {
  it("adds the /v1 an OpenAI-style address was written without, when that is where the list is", async () => {
    const seen: string[] = [];
    expect(await probeModels("codex", "https://relay.example/", "k", relay({ "/v1/models": LIST }, seen)))
      .toEqual({ models: ["gpt-6-sol", "gpt-daybreak-blue-latest"], baseUrl: "https://relay.example/v1" });
    expect(seen).toEqual(["/models", "/v1/models"]);
  });

  it("asks once where the address already names its version", async () => {
    const seen: string[] = [];
    expect(await probeModels("codex", "https://relay.example/v1", "k", relay({ "/v1/models": LIST }, seen))).toEqual({ models: ["gpt-6-sol", "gpt-daybreak-blue-latest"] });
    expect(seen).toEqual(["/v1/models"]);
  });

  it("says a web page is one, not a list it did not give; one that has no list at all (404) is as before", async () => {
    expect(await probeModels("codex", "https://relay.example", "k", relay({}))).toEqual({ page: true });
    expect(await probeModels("claude-code", "https://relay.example", "k", relay({}))).toEqual({ page: true });
    expect(await probeModels("agy", "https://relay.example", "k", relay({}))).toEqual({ page: true });
    const none = (async () => new Response("not found", { status: 404 })) as unknown as typeof fetch;
    expect(await probeModels("codex", "https://relay.example", "k", none)).toEqual({ unlisted: true });
    // A page without the type said, by what it starts with.
    const bare = (async () => new Response("  <html>", { status: 200 })) as unknown as typeof fetch;
    expect(await probeModels("codex", "https://relay.example/v1", "k", bare)).toEqual({ page: true });
  });
});

describe("a key profile through a relay", () => {
  const SEALED = "enc:v1:" + "C".repeat(40);
  const gate = async (token: string, sites: readonly string[]) => {
    if (token !== SEALED || !sites.includes("https://relay.example/")) throw new Error("not for this site");
    return { value: "sk-relay-made-up" };
  };
  const store = () => new ProfileStore({ home: mkdtempSync(join(tmpdir(), "agentswitch-relay-")), userHome: mkdtempSync(join(tmpdir(), "agentswitch-relay-u-")), now: () => 1 });

  it("is kept at the corrected address with the models it lists; one that answers with a page is refused", async () => {
    const s = store();
    const keys = new ApiKeys({ store: s, resolve: gate, probe: (agent, baseUrl, key) => probeModels(agent, baseUrl, key, relay({ "/v1/models": LIST })) });
    const made = await keys.create("codex", "Relay", { key: SEALED, baseUrl: "https://relay.example/", model: "gpt-daybreak-blue-latest" });
    expect(s.apiOf("codex", made.id)).toMatchObject({ baseUrl: "https://relay.example/v1", model: "gpt-daybreak-blue-latest", models: ["gpt-6-sol", "gpt-daybreak-blue-latest"] });
    const pages = new ApiKeys({ store: s, resolve: gate, probe: (agent, baseUrl, key) => probeModels(agent, baseUrl, key, relay({})) });
    await expect(pages.create("codex", "Page", { key: SEALED, baseUrl: "https://relay.example/" })).rejects.toThrow(PAGE_NOT_API);
    expect(s.all().codex.profiles.map((p) => p.name)).toEqual(["Default", "Relay"]);
  });

  it("saved before the check, is corrected the next time its models are listed", async () => {
    const s = store();
    const made = s.create("codex", "Old", "api", { key: SEALED, baseUrl: "https://relay.example/" });
    const keys = new ApiKeys({ store: s, resolve: gate, probe: (agent, baseUrl, key) => probeModels(agent, baseUrl, key, relay({ "/v1/models": LIST })) });
    expect(await keys.models("codex", { profile: made.id, baseUrl: "https://relay.example/" })).toMatchObject({ baseUrl: "https://relay.example/v1" });
    expect(s.apiOf("codex", made.id)).toMatchObject({ baseUrl: "https://relay.example/v1", models: ["gpt-6-sol", "gpt-daybreak-blue-latest"] });
  });
});

describe("Codex's catalog for a key profile", () => {
  const own = [
    { slug: "gpt-6-sol", display_name: "GPT-6-Sol", description: "x", visibility: "list", supported_in_api: true, priority: 3, upgrade: { model: "gpt-6.1-sol" }, supported_reasoning_levels: [{ effort: "low" }] },
    { slug: "codex-auto-review", display_name: "Review", visibility: "hide", supported_in_api: true, priority: 9 },
  ];

  it("keeps Codex's own entry for a name it knows, and copies one under any other name", () => {
    const c = codexCatalog(["gpt-daybreak-blue-latest", "gpt-6-sol"], own)!;
    expect(c.models.map((m) => m.slug)).toEqual(["gpt-daybreak-blue-latest", "gpt-6-sol"]);
    expect(c.models[0]).toMatchObject({ display_name: "gpt-daybreak-blue-latest", description: null, upgrade: null, visibility: "list", supported_reasoning_levels: [{ effort: "low" }] });
    expect(c.models[1]).toMatchObject({ display_name: "GPT-6-Sol", upgrade: { model: "gpt-6.1-sol" } });
    expect(codexCatalog([], own)).toBeNull();
    expect(codexCatalog(["x"], [])).toBeNull();
  });

  it("is what a Codex terminal under such a profile starts with; none without Codex's own catalog to take the shape from", () => {
    const root = mkdtempSync(join(tmpdir(), "agentswitch-catalog-"));
    mkdirSync(join(root, ".codex"), { recursive: true });
    writeFileSync(join(root, ".codex", "models_cache.json"), JSON.stringify({ fetched_at: "x", models: own }));
    const launch = agentLauncher({ binaries: { codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:1", stateDir: join(root, "state"), env: { PATH: "/usr/bin", HOME: root } });
    const args = launch({ id: "t1", harness: "codex", cwd: root, mode: "manual", hookToken: "t", api: { name: "Relay", baseUrl: "https://relay.example/v1", model: "gpt-daybreak-blue-latest", models: ["gpt-6-sol", "gpt-daybreak-blue-latest"] } }).args;
    const flag = args.find((a) => a.startsWith("model_catalog_json="));
    expect(args[args.indexOf(flag!) - 1]).toBe("-c");
    const file = JSON.parse(flag!.slice("model_catalog_json=".length)) as string;
    expect((JSON.parse(readFileSync(file, "utf8")) as { models: { slug: string }[] }).models.map((m) => m.slug)).toEqual(["gpt-daybreak-blue-latest", "gpt-6-sol"]);
    expect(args.slice(args.indexOf("-m"), args.indexOf("-m") + 2)).toEqual(["-m", "gpt-daybreak-blue-latest"]);
    // No cache: no catalog flag, the terminal starts as before.
    expect(writeCodexCatalog(join(root, "state"), ["a-model"], [join(root, "nowhere.json")])).toBeNull();
    const bare = agentLauncher({ binaries: { codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:1", stateDir: join(root, "state2"), env: { PATH: "/usr/bin", HOME: join(root, "empty") } });
    expect(bare({ id: "t2", harness: "codex", cwd: root, mode: "manual", hookToken: "t", api: { name: "Relay", models: ["m"] } }).args.some((a) => a.startsWith("model_catalog_json="))).toBe(false);
  });
});

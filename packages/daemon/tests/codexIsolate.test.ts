/** Codex profiles with folders of their own, as Claude Code's (docs/profiles-v0.md, user #858): one that pays by a key
 *  is made with one, and an older one — linked to the Mac's own `~/.codex`, or a key profile running in it — is given
 *  one when the user asks, its threads moved under the ids they have. Temporary folders only. */

import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { mountProfiles } from "../src/api/profiles.js";
import type { ApiDeps } from "../src/api/shared.js";
import { ProfileStore } from "../src/profiles/store.js";
import { agentLauncher } from "../src/terminals/launch.js";

const KEY = "enc:v1:" + "K".repeat(40);
const THREAD = "0199aaaa-bbbb-7ccc-8ddd-eeeeeeeeeeee", OTHER = "0199ffff-bbbb-7ccc-8ddd-eeeeeeeeeeee";

function world() {
  const root = mkdtempSync(join(tmpdir(), "agentswitch-codex-iso-"));
  const userHome = join(root, "user"), codex = join(userHome, ".codex");
  mkdirSync(join(codex, "skills", "pdf"), { recursive: true });
  writeFileSync(join(codex, "skills", "pdf", "SKILL.md"), "pdf\n");
  writeFileSync(join(codex, "AGENTS.md"), "be brief\n");
  writeFileSync(join(codex, "config.toml"), 'model = "gpt-6-sol"\n');
  const day = join(codex, "sessions", "2026", "11", "29");
  mkdirSync(day, { recursive: true });
  writeFileSync(join(day, `rollout-2026-11-29T10-00-00-${THREAD}.jsonl`), '{"type":"session_meta"}\n');
  writeFileSync(join(day, `rollout-2026-11-29T11-00-00-${OTHER}.jsonl`), '{"type":"session_meta"}\n');
  return { root, userHome, codex, day, store: new ProfileStore({ home: join(root, "as"), userHome, now: () => 1 }) };
}

const link = (p: string) => { try { return lstatSync(p).isSymbolicLink(); } catch { return false; } };

describe("a Codex profile that pays by a key", () => {
  it("is made with a folder of its own: its sessions, nothing linked, only the copies asked for", () => {
    const { store } = world();
    const p = store.create("codex", "Relay", "api", { key: KEY, baseUrl: "https://relay.example/v1" }, undefined, ["AGENTS.md"]);
    expect(p.isolated).toBe(true);
    const home = store.homeOf("codex", p.id)!;
    expect(readFileSync(join(home, "AGENTS.md"), "utf8")).toBe("be brief\n");
    expect(link(join(home, "AGENTS.md"))).toBe(false);
    expect(existsSync(join(home, "skills"))).toBe(false);
    expect(existsSync(join(home, "sessions"))).toBe(true);
    expect(store.codexSessionsOf(p.id)).toBe(join(home, "sessions"));
    // One made by an older screen (no copies named) runs in the Mac's own folder, as before.
    const old = store.create("codex", "Old", "api", { key: KEY });
    expect(store.homeOf("codex", old.id)).toBeNull();
  });

  it("starts Codex in its folder under the key's provider, with the relay's catalog shaped from the Mac's own Codex", () => {
    const { root, userHome, codex, store } = world();
    writeFileSync(join(codex, "models_cache.json"), JSON.stringify({ models: [{ slug: "gpt-6-sol", display_name: "GPT-6-Sol", visibility: "list", supported_in_api: true }] }));
    const p = store.create("codex", "Relay", "api", { key: KEY, baseUrl: "https://relay.example/v1" }, undefined, []);
    const home = store.homeOf("codex", p.id)!;
    const launch = agentLauncher({ binaries: { codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:1", stateDir: join(root, "state"), env: { PATH: "/usr/bin", HOME: userHome } });
    const plan = launch({ id: "t1", harness: "codex", cwd: root, mode: "manual", hookToken: "t", configHome: home, isolated: true, api: { name: "Relay", baseUrl: "https://relay.example/v1", models: ["relay-only"] } });
    expect(plan.env.CODEX_HOME).toBe(home);
    const providers = plan.args.filter((a) => a.startsWith("model_provider="));
    expect(providers).toEqual(['model_provider="agentswitch"']);
    expect(plan.args.some((a) => a.startsWith("model_catalog_json="))).toBe(true);
  });
});

describe("an older Codex profile made independent", () => {
  it("has each link replaced by a copy where asked, its own threads moved under their ids, and the Mac's own left as it was", () => {
    const { codex, day, store } = world();
    const p = store.create("codex", "Work", "subscription");   // the older kind: linked
    const home = store.homeOf("codex", p.id)!;
    expect(link(join(home, "AGENTS.md"))).toBe(true);
    store.noteSession("codex", THREAD, p.id);
    const { moved } = store.isolateCodex(p.id, ["AGENTS.md", "skills"]);
    expect(moved).toBe(1);
    for (const name of ["AGENTS.md", "skills", "config.toml", "sessions"]) expect(link(join(home, name)), name).toBe(false);
    expect(readFileSync(join(home, "AGENTS.md"), "utf8")).toBe("be brief\n");
    expect(existsSync(join(home, "skills", "pdf", "SKILL.md"))).toBe(true);
    expect(existsSync(join(home, "config.toml"))).toBe(false);   // not asked for
    expect(existsSync(join(home, "sessions", "2026", "11", "29", `rollout-2026-11-29T10-00-00-${THREAD}.jsonl`))).toBe(true);
    // The Mac's own: its files as they were; only the profile's thread left it.
    expect(readFileSync(join(codex, "AGENTS.md"), "utf8")).toBe("be brief\n");
    expect(existsSync(join(codex, "skills", "pdf", "SKILL.md"))).toBe(true);
    expect(existsSync(join(day, `rollout-2026-11-29T10-00-00-${THREAD}.jsonl`))).toBe(false);
    expect(existsSync(join(day, `rollout-2026-11-29T11-00-00-${OTHER}.jsonl`))).toBe(true);
    expect(store.all().codex.profiles.find((x) => x.id === p.id)?.isolated).toBe(true);
    // Once is enough: asked again, nothing happens.
    expect(store.isolateCodex(p.id, [])).toEqual({ moved: 0 });
  });

  it("a key profile that ran in the Mac's own folder is given one; the route refuses an unknown profile", async () => {
    const { store } = world();
    const old = store.create("codex", "Relay", "api", { key: KEY });
    store.noteSession("codex", THREAD, old.id);
    const app = new Hono<{ Bindings: Record<string, unknown> }>();
    mountProfiles(app, { profiles: store } as unknown as ApiDeps);
    const post = (id: string, body: unknown) => app.request(`/profiles/codex/${id}/isolate`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    const res = await post(old.id, { carry: ["AGENTS.md"] });
    expect(res.status).toBe(200);
    expect(((await res.json()) as { moved: number }).moved).toBe(1);
    const home = store.homeOf("codex", old.id)!;
    expect(readFileSync(join(home, "AGENTS.md"), "utf8")).toBe("be brief\n");
    expect(store.codexSessionsOf(old.id)).toBe(join(home, "sessions"));
    expect((await post("nobody0000", {})).status).toBe(404);
    expect((await post(old.id, { carry: ["auth.json"] })).status).toBe(400);
  });
});

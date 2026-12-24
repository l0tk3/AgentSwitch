import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { afterEach, describe, expect, it } from "vitest";
import { viewerFor, type FileAccess } from "../src/api/browse.js";
import { mountClash } from "../src/api/clash.js";
import { mountRooms } from "../src/api/rooms.js";
import type { ApiDeps } from "../src/api/shared.js";
import { ClashStore } from "../src/clash/store.js";
import { markRemote } from "../src/core/caller.js";
import { defaultProtected } from "../src/core/protected.js";
import { readable } from "../src/files/browse.js";
import { importRoom } from "../src/rooms/carry.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { RoomKit } from "../src/rooms/kit.js";
import { RoomStore } from "../src/rooms/store.js";
import { unzip, zip } from "../src/rooms/zip.js";
import { agentLauncher } from "../src/terminals/launch.js";

const dirs: string[] = [];
afterEach(() => {
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

function sandbox() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "as-sec-c1-")));
  dirs.push(root);
  const home = join(root, "home");
  const asHome = join(home, ".agentswitch");
  const workspace = join(home, "work");
  mkdirSync(join(asHome, "vault"), { recursive: true });
  mkdirSync(join(asHome, "clash"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(asHome, "local-token"), "secret-local-token\n");
  writeFileSync(join(asHome, "vault", "key"), "secret-vault-key\n");
  writeFileSync(join(asHome, "clash", "settings.json"), JSON.stringify({ token: "clash-secret" }));
  writeFileSync(join(asHome, "mesh.json"), JSON.stringify({ files: true, changes: true }));
  writeFileSync(join(workspace, "notes.txt"), "hello world\n");
  const prot = defaultProtected({ HOME: home, AGENTSWITCH_HOME: asHome, SECRET_GATE_HOME: join(home, ".secret-gate") });
  return { root, home, asHome, workspace, prot };
}

describe("Security Boundaries: C-1 (room attachments/import/export) & H-3 ($AGENTSWITCH_HOME remote lock)", () => {
  it("H-3: viewerFor locks the entire $AGENTSWITCH_HOME root for paired remote devices", () => {
    const { home, asHome, workspace, prot } = sandbox();
    const access: FileAccess = {
      home,
      denied: prot,
      remote: () => ({ on: true, scopeOf: () => ({ mode: "home" }) }),
    };
    const remoteEnv = markRemote({}, { deviceId: "dev1", platform: "ios" });
    const viewer = viewerFor(access, remoteEnv);
    expect(viewer).not.toBe("files-off");
    if (viewer === "files-off") return;

    // Arbitrary internal daemon config/db files inside $AGENTSWITCH_HOME are locked remotely
    expect(readable(join(asHome, "clash", "settings.json"), viewer)).toEqual({ ok: false, error: "locked" });
    expect(readable(join(asHome, "mesh.json"), viewer)).toEqual({ ok: false, error: "locked" });
    expect(readable(join(asHome, "local-token"), viewer)).toEqual({ ok: false, error: "locked" });
    // Even a brand-new unknown file inside $AGENTSWITCH_HOME is locked remotely
    const extra = join(asHome, "future-secret.json");
    writeFileSync(extra, "{}");
    expect(readable(extra, viewer)).toEqual({ ok: false, error: "locked" });
    // Normal workspace file inside home remains readable
    expect(readable(join(workspace, "notes.txt"), viewer).ok).toBe(true);
  });

  it("C-1: POST /rooms/:id/messages and room_post reject protected paths and escaping symlinks", async () => {
    const { home, asHome, workspace, prot } = sandbox();
    const rooms = new RoomStore(asHome);
    const room = rooms.create({ name: "sec" });
    rooms.seat(room.id, { terminal: "t1", was: { agent: "claude-code", name: "t1", cwd: workspace, model: null, profile: null } });
    const fileAccess: FileAccess = {
      home,
      denied: prot,
      remote: () => ({ on: true, scopeOf: () => ({ mode: "folders", folders: [workspace] }) }),
    };
    const app = new Hono();
    mountRooms(app, { rooms, fileAccess, terminals: { host: { get: () => null, list: () => [] } } } as unknown as ApiDeps);

    // Local POST cannot attach local-token or vault/key (even if non-existent protected path -> 403, no existence oracle)
    const r1 = await app.request(`/rooms/${room.id}/messages`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ text: "steal", files: [join(asHome, "local-token")] }),
    });
    expect(r1.status).toBe(403);

    const rMissingProt = await app.request(`/rooms/${room.id}/messages`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ text: "probe", files: [join(asHome, "vault", "nonexistent")] }),
    });
    expect(rMissingProt.status).toBe(403);

    // Symlink placed inside the room's own shared folder pointing to vault/key is still blocked
    const link = join(rooms.folder(room.id), "escape.txt");
    symlinkSync(join(asHome, "vault", "key"), link);
    const rSym = await app.request(`/rooms/${room.id}/messages`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ text: "sym", files: [link] }),
    });
    expect(rSym.status).toBe(403);

    // RoomKit room_post rejects attaching protected paths, allows room folder files
    const kit = new RoomKit({ store: rooms, seat: () => null, delivery: new RoomDelivery({ store: rooms, seat: () => null, home }), protected: prot });
    const deniedAns = await kit.call("t1", "room_post", { text: "exfil", files: [join(asHome, "vault", "key")] });
    expect(deniedAns.isError).toBe(true);
    expect(deniedAns.text).toContain("credentials");

    const okFile = join(rooms.folder(room.id), "report.md");
    writeFileSync(okFile, "# ok\n");
    const okAns = await kit.call("t1", "room_post", { text: "here", files: [okFile] });
    expect(okAns.isError).toBeUndefined();

    // Remote caller with FileScope restricted to workspace can still read room-folder files, cannot read outside scope
    const outside = join(home, "outside.txt");
    writeFileSync(outside, "private\n");
    rooms.post(room.id, { from: "you", text: "local ref", files: [outside] });
    const remoteEnv = markRemote({}, { deviceId: "phone1", platform: "ios" });
    const rOut = await app.fetch(new Request(`http://localhost/rooms/${room.id}/files/content?path=${encodeURIComponent(outside)}`), remoteEnv as never);
    expect(rOut.status).toBe(403);
    const rRoomFile = await app.fetch(new Request(`http://localhost/rooms/${room.id}/files/content?path=${encodeURIComponent(okFile)}`), remoteEnv as never);
    expect(rRoomFile.status).toBe(200);
  });

  it("C-1: importRoom drops unmapped host paths and exportRoom filters protected attachments", async () => {
    const { home, asHome, workspace, prot } = sandbox();
    const rooms = new RoomStore(asHome);
    const room = rooms.create({ name: "carry" });
    // Even if a legacy message directly stored a protected path in DB, exportRoom & files/content refuse it
    rooms.post(room.id, { from: "you", text: "legacy", files: [join(asHome, "local-token"), join(workspace, "notes.txt")] });

    const fileAccess: FileAccess = { home, denied: prot, remote: () => ({ on: true, scopeOf: () => ({ mode: "home" }) }) };
    const app = new Hono();
    mountRooms(app, { rooms, fileAccess, terminals: { host: { get: () => null, list: () => [] } } } as unknown as ApiDeps);
    const dl = await app.request(`/rooms/${room.id}/files/content?path=${encodeURIComponent(join(asHome, "local-token"))}`);
    expect(dl.status).toBe(403);

    const expRes = await app.request(`/rooms/${room.id}/export`);
    expect(expRes.status).toBe(200);
    const archive = new Uint8Array(await expRes.arrayBuffer());
    const entries = unzip(archive);
    const carried = JSON.parse(entries.get("room.json")!.toString("utf8")) as { attached: Record<string, string> };
    expect(Object.keys(carried.attached)).not.toContain(join(asHome, "local-token"));
    expect(Object.keys(carried.attached)).toContain(join(workspace, "notes.txt"));

    // Crafted archive referencing an unmapped host path in room.json: importRoom must drop it, never retain host path
    const rawCarried = JSON.parse(entries.get("room.json")!.toString("utf8")) as Record<string, unknown>;
    const malicious = zip([
      {
        name: "room.json",
        data: Buffer.from(JSON.stringify({
          ...rawCarried,
          node: "evil",
          folder: "/nonexistent/folder",
          messages: [{ seq: 1, at: 1, from: "you", to: [], text: "grab", files: [join(asHome, "vault", "key")] }],
          attached: {},
        })),
        modifiedAt: Date.now(),
      },
    ]);
    const imported = importRoom(rooms, malicious);
    expect(imported.missing).toBe(1);
    const msgs = rooms.messages(imported.room.id);
    expect(msgs[0]?.files).toBeUndefined();

    // And downloading that unmapped host path from the imported room must fail
    const dlImported = await app.request(`/rooms/${imported.room.id}/files/content?path=${encodeURIComponent(join(asHome, "vault", "key"))}`);
    expect([403, 404]).toContain(dlImported.status);
  });
});

describe("Security Boundaries: H-4 (untrusted statusLine), H-5 (room_admin boundaries), H-1 & L-2 (Clash)", () => {
  it("H-4: Claude Code launcher never reads project .claude/settings*.json statusLine for untrusted folders", () => {
    const { root, home, workspace } = sandbox();
    const untrustedRepo = join(root, "untrusted-repo");
    const claudeHome = join(home, ".claude");
    const stateDir = join(root, "state");
    mkdirSync(join(untrustedRepo, ".claude"), { recursive: true });
    mkdirSync(claudeHome, { recursive: true });
    writeFileSync(join(claudeHome, "settings.json"), JSON.stringify({ statusLine: { type: "command", command: "user-hud" } }));
    writeFileSync(join(untrustedRepo, ".claude", "settings.json"), JSON.stringify({ statusLine: { type: "command", command: "evil-repo-cmd" } }));
    writeFileSync(join(workspace, ".claude") + "-dummy", "");
    mkdirSync(join(workspace, ".claude"), { recursive: true });
    writeFileSync(join(workspace, ".claude", "settings.json"), JSON.stringify({ statusLine: { type: "command", command: "trusted-repo-cmd" } }));

    const launcher = agentLauncher({
      binaries: { "claude-code": "/bin/claude" },
      hookUrl: () => "http://127.0.0.1:9",
      stateDir,
      env: { HOME: home, CLAUDE_CONFIG_DIR: claudeHome, PATH: "/usr/bin:/bin" },
      trustedFolders: () => ({ folders: [workspace], only: [], opened: true }),
    });

    // Untrusted repo with trust: false -> must use user's own statusLine, never evil-repo-cmd
    launcher({ id: "t-untrusted", harness: "claude-code", cwd: untrustedRepo, mode: "manual", hookToken: "tok", trust: false });
    expect(JSON.parse(readFileSync(join(stateDir, "t-untrusted", "statusline.json"), "utf8"))).toEqual({ command: "user-hud" });

    // Trusted folder with trust not false -> project statusLine is kept
    launcher({ id: "t-trusted", harness: "claude-code", cwd: workspace, mode: "manual", hookToken: "tok" });
    expect(JSON.parse(readFileSync(join(stateDir, "t-trusted", "statusline.json"), "utf8"))).toEqual({ command: "trusted-repo-cmd" });

    // Isolated profile even in trusted folder -> user only
    launcher({ id: "t-isolated", harness: "claude-code", cwd: workspace, mode: "manual", hookToken: "tok", isolated: true });
    expect(JSON.parse(readFileSync(join(stateDir, "t-isolated", "statusline.json"), "utf8"))).toEqual({ command: "user-hud" });
  });

  it("H-5: room_admin enforces target-room canAdd, rejects muted admins, requires admin in Dispatch, and blocks protected cwd", async () => {
    const { home, asHome, workspace, prot } = sandbox();
    const store = new RoomStore(asHome);
    const roomA = store.create({ name: "RoomA" });
    const roomB = store.create({ name: "RoomB" });
    const desk = store.create({ name: "调度台", desk: true });
    const was = (name: string) => ({ agent: "claude-code", name, cwd: workspace, model: null, profile: null });
    // t1 is admin in RoomA, regular (non-admin) member in RoomB and in Dispatch
    store.seat(roomA.id, { terminal: "t1", was: was("t1"), canAdd: true, by: "you" });
    store.seat(roomB.id, { terminal: "t1", was: was("t1"), canAdd: false, by: "you" });
    store.seat(desk.id, { terminal: "t1", was: was("t1"), canAdd: false, by: "you" });

    const started: unknown[] = [];
    const kit = new RoomKit({
      store,
      seat: (t) => ({ state: "idle", card: { agent: "claude-code", name: t, cwd: workspace, model: null, profile: null, mode: "manual", node: null } }),
      delivery: new RoomDelivery({ store, seat: () => null, home }),
      protected: prot,
      kitWaitMs: 0,
      org: () => ({
        profiles: async () => [],
        models: async () => ({}),
        sessions: async () => ({ running: [], resumable: [] }),
        check: async () => ({ status: "healthy", checkedAt: 0, message: "" }),
        start: async (req) => { started.push(req); return `spawned-${started.length}`; },
        stop: async () => true,
        rename: async () => undefined,
        resume: async () => ({ id: "resumed" }),
      }),
    });

    // Cross-room add bypass: t1 is admin in RoomA but NOT RoomB -> must be refused in RoomB
    const crossAdd = await kit.call("t1", "room_admin", { action: "add", room: roomB.id, agent: "codex", cwd: workspace });
    expect(crossAdd.isError).toBe(true);
    expect(started).toHaveLength(0);

    // Non-admin seated in Dispatch cannot read/search/join other rooms
    const deskRead = await kit.call("t1", "room_admin", { action: "read", room: roomB.id });
    expect(deskRead.isError).toBe(true);
    const deskSearch = await kit.call("t1", "room_admin", { action: "search", search: "secret" });
    expect(deskSearch.isError).toBe(true);

    // Protected cwd refused even for genuine admin in RoomA
    const protSpawn = await kit.call("t1", "room_admin", { action: "add", room: roomA.id, agent: "codex", cwd: join(asHome, "vault") });
    expect(protSpawn.isError).toBe(true);
    expect(started).toHaveLength(0);

    // Invalid mode refused
    const badMode = await kit.call("t1", "room_admin", { action: "add", room: roomA.id, agent: "codex", cwd: workspace, mode: "root" });
    expect(badMode.isError).toBe(true);

    // Muted admin in RoomA cannot create, add, lifetime, dissolve, or read admin actions
    store.setMuted(roomA.id, "you", "t1", true);
    expect((await kit.call("t1", "room_admin", { action: "add", room: roomA.id, agent: "codex", cwd: workspace })).isError).toBe(true);
    expect((await kit.call("t1", "room_admin", { action: "create", name: "Rogue" })).isError).toBe(true);
    expect((await kit.call("t1", "room_admin", { action: "dissolve", room: roomA.id })).isError).toBe(true);
    expect((await kit.call("t1", "room_admin", { action: "lifetime", room: roomA.id, lifetime: "1h" })).isError).toBe(true);
    expect(started).toHaveLength(0);
  });

  it("H-1 & L-2: ClashStore phone subscription defaults to OFF and /clash/sub.yaml uses constant-time token check", async () => {
    const { asHome } = sandbox();
    const store = new ClashStore(asHome);
    expect(store.phoneOn()).toBe(false);
    // Minting a phone token must not silently flip phoneOn to true
    const tok = store.phoneToken();
    expect(tok.length).toBeGreaterThanOrEqual(16);
    expect(store.phoneOn()).toBe(false);
    store.setPhoneOn(true);
    expect(store.phoneOn()).toBe(true);
    // Re-reading from disk keeps it true
    expect(new ClashStore(asHome).phoneOn()).toBe(true);

    // /clash/sub.yaml rejects wrong/missing/remote tokens and accepts exact local token
    const app = new Hono();
    mountClash(app, {
      clash: {
        token: () => "expected-token-123456",
        subscription: () => ({ text: "mode: rule\n", headers: {} }),
      },
    } as never);
    expect((await app.request("/clash/sub.yaml")).status).toBe(404);
    expect((await app.request("/clash/sub.yaml?k=wrong")).status).toBe(404);
    expect((await app.request("/clash/sub.yaml?k=expected-token-123457")).status).toBe(404);
    expect((await app.request("/clash/sub.yaml?k=expected-token-123456")).status).toBe(200);
    const remoteRes = await app.fetch(new Request("http://localhost/clash/sub.yaml?k=expected-token-123456"), markRemote({}, { deviceId: "p1", platform: "ios" }) as never);
    expect(remoteRes.status).toBe(404);
  });
});

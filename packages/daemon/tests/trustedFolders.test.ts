import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";
import { markRemote } from "../src/core/caller.js";
import { buildDaemon, type DaemonConfig } from "../src/daemon.js";
import { agentLauncher } from "../src/terminals/launch.js";
import { Hono } from "hono";
import type { ApiDeps } from "../src/api/shared.js";
import { mountTerminals } from "../src/api/terminals.js";
import { TerminalHost, type LaunchRequest } from "../src/terminals/host.js";
import { agySettingsFile, claudeConfigFile, loadTrustedFolders, pretrust, sharedTrust, trustState, saveTrustedFolders, trustedElsewhere, trustedRootOf, trustListed, trustInAgy, trustInClaude, trustInCodex, trustRefusal, type TrustList } from "../src/terminals/trustedFolders.js";
import { TARGETS_PATH } from "./helpers.js";

const temp = () => realpathSync(mkdtempSync(join(tmpdir(), "agentswitch-trust-")));

describe("trusted folders", () => {
  it("refuses the home folder, a folder above it, / and a relative path", () => {
    const home = join(temp(), "me");
    mkdirSync(home);
    for (const bad of [home, `${home}/`, "/", join(home, ".."), "relative/x"]) expect(trustRefusal(bad, home), bad).not.toBeNull();
    expect(trustRefusal(join(home, "code"), home)).toBeNull();
    const as = temp();
    expect(() => saveTrustedFolders(as, [join(home, "code"), "/"], home)).toThrow(/root folder/);
    expect(() => saveTrustedFolders(as, [home], home)).toThrow(/home folder/);
    expect(loadTrustedFolders(as)).toEqual([]);
    expect(saveTrustedFolders(as, [join(home, "code"), join(home, "code/")], home)).toEqual([join(home, "code")]);
    expect(loadTrustedFolders(as)).toEqual([join(home, "code")]);
    expect(statSync(join(as, "trusted-folders.json")).mode & 0o777).toBe(0o600);
  });

  it("a folder the user said yes to in the Mac's own agent or another profile's is trusted in the profile started (user #500)", () => {
    const root = temp();
    const user = join(root, "user"), as = join(root, "as"), repo = join(root, "work/app");
    mkdirSync(join(repo, ".git"), { recursive: true });
    mkdirSync(join(repo, "src"), { recursive: true });
    mkdirSync(join(user, ".codex"), { recursive: true });
    const mine = join(as, "profiles/claude-code/p1/home"), theirs = join(as, "profiles/claude-code/p2/home");
    mkdirSync(mine, { recursive: true }); mkdirSync(theirs, { recursive: true });
    writeFileSync(join(user, ".claude.json"), JSON.stringify({ projects: { [repo]: { hasTrustDialogAccepted: true }, [join(root, "other")]: { hasTrustDialogAccepted: false } } }));
    writeFileSync(join(mine, ".claude.json"), "{}");
    writeFileSync(join(theirs, ".claude.json"), "{}");
    const list = { folders: [], only: [], shared: () => sharedTrust(as, user) };
    const quiet = () => {};
    // Its repository's root trusted in the Mac's own: the folder below it is trusted in the profile, with the root.
    expect(pretrust("claude-code", join(repo, "src"), { HOME: user, CLAUDE_CONFIG_DIR: mine }, list, quiet)).toBe("written");
    const projects = JSON.parse(readFileSync(join(mine, ".claude.json"), "utf8")).projects;
    expect(projects[join(repo, "src")].hasTrustDialogAccepted).toBe(true);
    expect(projects[repo].hasTrustDialogAccepted).toBe(true);
    // Said no, or never asked, anywhere: nothing.
    mkdirSync(join(root, "other"));
    expect(pretrust("claude-code", join(root, "other"), { HOME: user, CLAUDE_CONFIG_DIR: theirs }, list, quiet)).toBeNull();
    // The Mac's own, whose record trusts the repository's root already: nothing is written to it.
    const before = readFileSync(join(user, ".claude.json"), "utf8");
    expect(pretrust("claude-code", join(repo, "src"), { HOME: user }, list, quiet)).toBe("already");
    expect(readFileSync(join(user, ".claude.json"), "utf8")).toBe(before);
    // Codex: the same from another profile's config.toml.
    const codexHome = join(as, "profiles/codex/c1/home");
    mkdirSync(codexHome, { recursive: true });
    writeFileSync(join(codexHome, "config.toml"), `model = "x"\n\n[projects.${JSON.stringify(repo)}]\ntrust_level = "trusted"\n`);
    expect(pretrust("codex", repo, { HOME: user }, list, quiet)).toBe("written");
    expect(readFileSync(join(user, ".codex/config.toml"), "utf8")).toContain(`[projects.${JSON.stringify(repo)}]`);
  });

  it("with every opened folder trusted, the one an agent starts in is marked by itself; the home folder is still asked about (user #501)", () => {
    const root = temp();
    const user = join(root, "user"), cfg = join(root, "cfg"), dir = join(user, "code/new");
    mkdirSync(dir, { recursive: true }); mkdirSync(cfg);
    const list = { folders: [], only: [], opened: true };
    expect(pretrust("claude-code", dir, { HOME: user, CLAUDE_CONFIG_DIR: cfg }, list, () => {})).toBe("written");
    expect(JSON.parse(readFileSync(join(cfg, ".claude.json"), "utf8")).projects[dir].hasTrustDialogAccepted).toBe(true);
    expect(trustState(dir, list, user)).toEqual({ trusted: true, allowed: true });
    expect(trustState(user, list, user)).toEqual({ trusted: false, allowed: false });
    expect(trustState(dir, { folders: [], only: [] }, user)).toEqual({ trusted: false, allowed: true });
  });

  it("a folder below a trusted one inherits it; a sibling does not", () => {
    const root = temp();
    mkdirSync(join(root, "work/app/src"), { recursive: true });
    mkdirSync(join(root, "workshop"));
    expect(trustedRootOf(join(root, "work/app/src"), [join(root, "work")])).toBe(join(root, "work"));
    expect(trustedRootOf(join(root, "work"), [join(root, "work")])).toBe(join(root, "work"));
    expect(trustedRootOf(join(root, "workshop"), [join(root, "work")])).toBeNull();
    // A link into a trusted folder counts by where it leads.
    symlinkSync(join(root, "work/app"), join(root, "link"));
    expect(trustedRootOf(join(root, "link"), [join(root, "work")])).toBe(join(root, "work"));
  });

  it("Claude Code: marks the folder in the profile's .claude.json and keeps everything else", () => {
    const root = temp(), config = join(root, "profile");
    mkdirSync(config);
    const cwd = join(root, "work/app");
    mkdirSync(cwd, { recursive: true });
    const file = join(config, ".claude.json");
    const before = { numStartups: 7, theme: "dark", oauthAccount: { x: 1 }, projects: { "/other": { allowedTools: ["Bash"], hasTrustDialogAccepted: false }, [cwd]: { allowedTools: ["Read"], mcpServers: { a: {} } } } };
    writeFileSync(file, JSON.stringify(before), { mode: 0o600 });
    expect(pretrust("claude-code", cwd, { HOME: join(root, "home"), CLAUDE_CONFIG_DIR: config }, [join(root, "work")], () => undefined)).toBe("written");
    const after = JSON.parse(readFileSync(file, "utf8"));
    expect(after).toMatchObject({ numStartups: 7, theme: "dark", oauthAccount: { x: 1 } });
    expect(after.projects["/other"]).toEqual({ allowedTools: ["Bash"], hasTrustDialogAccepted: false });
    expect(after.projects[cwd]).toEqual({ allowedTools: ["Read"], mcpServers: { a: {} }, hasTrustDialogAccepted: true });
    expect(statSync(file).mode & 0o777).toBe(0o600);
    expect(pretrust("claude-code", cwd, { CLAUDE_CONFIG_DIR: config }, [join(root, "work")], () => undefined)).toBe("already");
    // Not on the list: nothing.
    expect(pretrust("claude-code", join(root, "elsewhere"), { CLAUDE_CONFIG_DIR: config }, [join(root, "work")])).toBeNull();
    // A new folder gets Claude Code's own defaults with the question answered; a file that does not parse is left alone.
    const fresh = join(root, "work/new");
    mkdirSync(fresh);
    trustInClaude(file, [fresh]);
    expect(JSON.parse(readFileSync(file, "utf8")).projects[fresh]).toMatchObject({ allowedTools: [], hasTrustDialogAccepted: true });
    writeFileSync(file, "{ broken");
    const logs: string[] = [];
    expect(pretrust("claude-code", fresh, { CLAUDE_CONFIG_DIR: config }, [join(root, "work")], (l) => logs.push(l))).toBe("skipped");
    expect(readFileSync(file, "utf8")).toBe("{ broken");
    expect(logs.join()).toContain("does not parse");
  });

  it("Claude Code: the Mac's own is ~/.claude.json; the repository's root inside the trusted folder is marked too", () => {
    const root = temp(), home = join(root, "home");
    mkdirSync(join(root, "work/repo/.git"), { recursive: true });
    mkdirSync(join(root, "work/repo/pkg"));
    mkdirSync(home);
    expect(claudeConfigFile({ HOME: home })).toBe(join(home, ".claude.json"));
    pretrust("claude-code", join(root, "work/repo/pkg"), { HOME: home }, [join(root, "work")]);
    const projects = JSON.parse(readFileSync(join(home, ".claude.json"), "utf8")).projects;
    expect(Object.keys(projects).sort()).toEqual([join(root, "work/repo"), join(root, "work/repo/pkg")]);
    // A repository whose root is above the trusted folder: only the folder itself.
    pretrust("claude-code", join(root, "work/repo/pkg"), { HOME: join(root, "h2") }, [join(root, "work/repo/pkg")]);
    expect(Object.keys(JSON.parse(readFileSync(join(root, "h2/.claude.json"), "utf8")).projects)).toEqual([join(root, "work/repo/pkg")]);
  });

  it("Codex: appends the table once, leaves the rest of config.toml as it was, and keeps the user's own no", () => {
    const root = temp(), home = join(root, "codex");
    mkdirSync(home);
    const cwd = join(root, "work/app");
    mkdirSync(cwd, { recursive: true });
    const file = join(home, "config.toml");
    const before = `model = "gpt-5"   # mine\n\n[mcp_servers.x]\ncommand = "y"\n\n[projects."/somewhere"]\ntrust_level = "trusted"\n`;
    writeFileSync(file, before);
    expect(pretrust("codex", cwd, { CODEX_HOME: home }, [join(root, "work")])).toBe("written");
    const once = readFileSync(file, "utf8");
    expect(once).toBe(`${before}\n[projects.${JSON.stringify(cwd)}]\ntrust_level = "trusted"\n`);
    expect(pretrust("codex", cwd, { CODEX_HOME: home }, [join(root, "work")])).toBe("already");
    expect(readFileSync(file, "utf8")).toBe(once);
    // A table there without a level gets the line under its header.
    const other = join(root, "work/b");
    writeFileSync(file, `[projects.${JSON.stringify(other)}]\n\n[x]\ny = 1\n`);
    trustInCodex(file, [other]);
    expect(readFileSync(file, "utf8")).toBe(`[projects.${JSON.stringify(other)}]\ntrust_level = "trusted"\n\n[x]\ny = 1\n`);
    // The user marked it untrusted in Codex: left so.
    writeFileSync(file, `[projects.${JSON.stringify(other)}]\ntrust_level = "untrusted"\n`);
    expect(trustInCodex(file, [other]).outcome).toBe("skipped");
    // Projects kept inline: not touched (a second definition would break the file).
    writeFileSync(file, `projects = { "/a" = { trust_level = "trusted" } }\n`);
    expect(trustInCodex(file, [other]).outcome).toBe("skipped");
    // No file yet: made with just the table.
    const empty = join(root, "codex2");
    expect(pretrust("codex", cwd, { CODEX_HOME: empty }, [join(root, "work")])).toBe("written");
    expect(readFileSync(join(empty, "config.toml"), "utf8")).toBe(`[projects.${JSON.stringify(cwd)}]\ntrust_level = "trusted"\n`);
  });

  it("Codex: a folder it already has, written another way, gets no second table (user #3444: Codex and ChatGPT's app would not start)", () => {
    const root = temp(), file = join(root, "config.toml");
    const key = "/Users/someone/CodexProjects";
    const same = (text: string, outcome: string) => {
      writeFileSync(file, text);
      expect(trustInCodex(file, [key]).outcome).toBe(outcome);
      expect(readFileSync(file, "utf8")).toBe(text);
    };
    // As ChatGPT's app writes it: the table's own name quoted too (the user's config.toml, 2026-12-16).
    same(`["projects"."${key}"]\ntrust_level = "trusted"\n`, "already");
    same(`[ "projects" . '${key}' ]   # mine\ntrust_level = 'trusted'\n`, "already");
    // Escaped, the same key to TOML.
    same(`[projects."/Users/someone/\\u0043odexProjects"]\ntrust_level = "trusted"\n`, "already");
    // Dotted at the top, or under [projects]; made that way with no level, it is not added to.
    same(`model = "x"\nprojects."${key}".trust_level = "trusted"\n`, "already");
    same(`[projects]\n"${key}".trust_level = "trusted"\n`, "already");
    same(`model = "x"\nprojects."${key}".other = 1\n`, "skipped");
    same(`[projects]\n"${key}" = { trust_level = "trusted" }\n`, "skipped");
    same(`["projects"."${key}"]\ntrust_level = "untrusted"\n`, "skipped");
    // Windows line ends: found, and what is added keeps them.
    same(`model = "x"\r\n\r\n[projects."${key}"]\r\ntrust_level = "trusted"\r\n`, "already");
    writeFileSync(file, `model = "x"\r\n`);
    trustInCodex(file, [key]);
    expect(readFileSync(file, "utf8")).toBe(`model = "x"\r\n\r\n[projects.${JSON.stringify(key)}]\r\ntrust_level = "trusted"\r\n`);
    // A header inside a multi-line string is not one; an array of projects tables is not added to.
    writeFileSync(file, `note = """\n[projects."${key}"]\n"""\n`);
    trustInCodex(file, [key]);
    expect(readFileSync(file, "utf8")).toBe(`note = """\n[projects."${key}"]\n"""\n\n[projects.${JSON.stringify(key)}]\ntrust_level = "trusted"\n`);
    same(`[[projects]]\nx = 1\n`, "skipped");
    // A byte-order mark before the first header (review #3467); a `"""` in a comment opens no string, one in a string on
    // one line neither, and a file whose string never closes is not touched.
    same(`\uFEFF["projects"."${key}"]\ntrust_level = "trusted"\n`, "already");
    same(`\uFEFFprojects."${key}".trust_level = "trusted"\n`, "already");
    same(`developer_instructions = """ok""" # """\n["projects"."${key}"]\ntrust_level = "trusted"\n`, "already");
    same(`a = "say \\"\\"\\" here" # '\'\'\nb = 'x"""'\n["projects"."${key}"]\ntrust_level = "trusted"\n`, "already");
    same(`a = """\nfirst\\"""\n"""\n["projects"."${key}"]\ntrust_level = "trusted"\n`, "already");
    same(`a = """\n[projects."${key}"]\n`, "skipped");
    same(`a = [\n[projects."${key}"]\n`, "skipped");
    // A trusted one whose comment goes on past U+2028 is found as trusted.
    same(`["projects"."${key}"]\ntrust_level = "trusted" # text \u2028 line\n`, "already");
    // Neither taken for the folder's trust nor added to: a `= "trusted"` in a comment, a table in a string of an array
    // (review #3469, #3471). What another agent's trust is read from is not believed either.
    const notTrust = [
      `["projects"."${key}"]\ntrust_level = "untrusted" # old = "trusted"\n`,
      // Keys inside an inline table spread over lines are its own (review #3485); a comment going on past U+2028 is
      // still the comment (#3486).
      `["projects"."${key}"]\nextra = {\n  trust_level = "trusted"\n}\ntrust_level = "untrusted"\n`,
      `unrelated = {\nprojects."${key}".trust_level = "trusted"\n}\n`,
      `["projects"."${key}"]\ntrust_level = "untrusted" # text \u2028 line\n`,
      `projects."${key}".trust_level = "untrusted" # text \u2029 line\n`,
      `project_doc_fallback_filenames = ["""\n["projects"."${key}"]\ntrust_level = "trusted"\n"""]\n`,
      `x = ['\'\'\n[projects."${key}"]\n\'\'\']\n`,
    ];
    for (const text of notTrust) {
      writeFileSync(file, text);
      const outcome = trustInCodex(file, [key]).outcome;
      if (outcome !== "skipped") expect(readFileSync(file, "utf8")).toBe(`${text}\n[projects.${JSON.stringify(key)}]\ntrust_level = "trusted"\n`);
      else expect(readFileSync(file, "utf8")).toBe(text);
    }
    // Read the same way when another agent's trust is looked up.
    const work = join(root, "work");
    mkdirSync(work);
    writeFileSync(file, `["projects".${JSON.stringify(work)}]\ntrust_level = "trusted"\n`);
    expect(trustedElsewhere("codex", work, [file])).toContain(work);
    for (const text of [
      `["projects".${JSON.stringify(work)}]\ntrust_level = "untrusted" # old = "trusted"\n`,
      `some_strings = ["""\n["projects".${JSON.stringify(work)}]\ntrust_level = "trusted"\n"""]\n`,
      `["projects".${JSON.stringify(work)}]\nextra = {\n  trust_level = "trusted"\n}\ntrust_level = "untrusted"\n`,
      `unrelated = {\nprojects.${JSON.stringify(work)}.trust_level = "trusted"\n}\n`,
    ]) {
      writeFileSync(file, text);
      expect(trustedElsewhere("codex", work, [file])).toEqual([]);
      // Shared from that file alone, nothing is written into a fresh config.
      const fresh = join(root, `fresh-${text.length}`);
      expect(pretrust("codex", work, { CODEX_HOME: fresh }, { folders: [], only: [], shared: () => ({ codex: [file] }) }, () => undefined)).toBeNull();
      expect(existsSync(join(fresh, "config.toml"))).toBe(false);
    }
  });

  it("Codex: a profile's config.toml linked to the user's own is changed there, the link kept", () => {
    const root = temp();
    mkdirSync(join(root, "own"));
    mkdirSync(join(root, "profile"));
    mkdirSync(join(root, "work"));
    writeFileSync(join(root, "own/config.toml"), "model = \"x\"\n");
    symlinkSync(join(root, "own/config.toml"), join(root, "profile/config.toml"));
    pretrust("codex", join(root, "work"), { CODEX_HOME: join(root, "profile") }, [join(root, "work")]);
    expect(readFileSync(join(root, "own/config.toml"), "utf8")).toContain("trust_level = \"trusted\"");
    expect(realpathSync(join(root, "profile/config.toml"))).toBe(join(root, "own/config.toml"));
  });

  it("the launcher marks the folder in the profile's own config folder before Claude Code and Codex start", () => {
    const root = temp();
    mkdirSync(join(root, "work/app"), { recursive: true });
    mkdirSync(join(root, "claude-profile"));
    mkdirSync(join(root, "codex-profile"));
    const launch = agentLauncher({ binaries: { "claude-code": "/bin/claude", codex: "/bin/codex" }, hookUrl: () => "http://127.0.0.1:1", stateDir: join(root, "state"),
      env: { PATH: "/usr/bin:/bin", HOME: join(root, "home") }, codexLayer: () => false, trustedFolders: () => [join(root, "work")] });
    launch({ id: "c1", harness: "claude-code", hookToken: "t", mode: "manual", cwd: join(root, "work/app"), configHome: join(root, "claude-profile") });
    expect(JSON.parse(readFileSync(join(root, "claude-profile/.claude.json"), "utf8")).projects[join(root, "work/app")].hasTrustDialogAccepted).toBe(true);
    launch({ id: "x1", harness: "codex", hookToken: "t", mode: "manual", cwd: join(root, "work/app"), configHome: join(root, "codex-profile") });
    expect(readFileSync(join(root, "codex-profile/config.toml"), "utf8")).toContain(`[projects.${JSON.stringify(join(root, "work/app"))}]\ntrust_level = "trusted"`);
  });

  it("a start with its box unticked leaves a folder trusted only by being opened here to be asked about; one the user trusted stays trusted (user #4186)", () => {
    const root = temp();
    for (const d of ["work/app", "new", "said", "p"]) mkdirSync(join(root, d), { recursive: true });
    const other = join(root, "other.json");
    writeFileSync(other, JSON.stringify({ projects: { [join(root, "said")]: { hasTrustDialogAccepted: true } } }));
    const list = { folders: [join(root, "work")], only: [], opened: true, shared: () => ({ "claude-code": [other] }) };
    const launch = agentLauncher({ binaries: { "claude-code": "/bin/claude", codex: "/bin/codex", agy: "/bin/agy" }, hookUrl: () => "http://127.0.0.1:1", stateDir: join(root, "state"),
      env: { PATH: "/usr/bin:/bin", HOME: join(root, "home") }, codexLayer: () => false, trustedFolders: () => list });
    const start = (cwd: string, trust?: false) => launch({ id: "c1", harness: "claude-code", hookToken: "t", mode: "manual", cwd: join(root, cwd), configHome: join(root, "p"), ...(trust === false ? { trust } : {}) });
    const marked = () => { try { return Object.keys(JSON.parse(readFileSync(join(root, "p/.claude.json"), "utf8")).projects); } catch { return []; } };
    start("new", false);
    expect(marked()).toEqual([]);
    start("work/app", false);
    start("said", false);
    expect(marked()).toEqual([join(root, "work/app"), join(root, "said")]);
    start("new");
    expect(marked()).toContain(join(root, "new"));
    launch({ id: "x1", harness: "codex", hookToken: "t", mode: "manual", cwd: join(root, "new"), configHome: join(root, "p"), trust: false });
    expect(existsSync(join(root, "p/config.toml")) ? readFileSync(join(root, "p/config.toml"), "utf8") : "").not.toContain(join(root, "new"));
    // What the box is told: trusted by the user's word, on the list or in that agent's record.
    expect([trustListed(join(root, "new"), list, "claude-code"), trustListed(join(root, "work/app"), list), trustListed(join(root, "said"), list, "claude-code"), trustListed(join(root, "said"), list, "codex")]).toEqual([false, true, true, false]);
  });

  it("POST /terminals {trust: false} reaches the launcher; anything else is as before", async () => {
    const asked: LaunchRequest[] = [];
    const host = new TerminalHost({ launcher: (req) => { asked.push(req); return { file: "/bin/sh", args: ["-c", "/bin/sleep 30"], env: { PATH: "/usr/bin:/bin" }, hooks: false }; } });
    try {
      const app = new Hono();
      mountTerminals(app, { terminals: { host, audit: { record() { /* not looked at */ } }, agents: ["claude-code"], style: () => ({}), elsewhere: async () => null } } as unknown as ApiDeps);
      const post = (more: object) => app.request("/terminals", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ harness: "claude-code", cwd: temp(), ...more }) });
      expect([(await post({ trust: false })).status, (await post({ trust: true })).status, (await post({})).status]).toEqual([201, 201, 201]);
      expect(asked.map((r) => r.trust)).toEqual([false, undefined, undefined]);
    } finally { host.closeAll(); }
  });

  it("GET/PUT /settings/trusted-folders on the Mac only", async () => {
    const base = temp();
    const cfg: DaemonConfig = { home: join(base, "as"), targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" };
    const d = buildDaemon(cfg);
    const call = async (method: string, path: string, body?: unknown, remote = false) => {
      const res = await d.app.request(path, { method, headers: { "content-type": "application/json" }, ...(body === undefined ? {} : { body: JSON.stringify(body) }) }, remote ? markRemote({}, { deviceId: "phone" }) : undefined);
      return { status: res.status, body: await res.json().catch(() => ({})) as Record<string, any> };
    };
    expect((await call("GET", "/settings/trusted-folders")).body).toEqual({ folders: [], only: [] });
    const work = join(base, "work");
    expect(await call("PUT", "/settings/trusted-folders", { folders: [work] })).toMatchObject({ status: 200, body: { folders: [work] } });
    for (const bad of ["/", process.env.HOME!, "relative"]) expect((await call("PUT", "/settings/trusted-folders", { folders: [work, bad] })).status, bad).toBe(400);
    expect((await call("GET", "/settings/trusted-folders")).body).toEqual({ folders: [work], only: [] });
    // A folder trusted by itself: it is trusted, what is below it is not; a PUT without `only` keeps it; one that
    // `folders` covers is dropped.
    const lone = join(base, "lone");
    expect((await call("PUT", "/settings/trusted-folders", { folders: [work], only: [lone, join(work, "x")] })).body).toEqual({ folders: [work], only: [lone] });
    expect((await call("PUT", "/settings/trusted-folders", { folders: [work] })).body).toEqual({ folders: [work], only: [lone] });
    const check = async (cwd: string) => (await call("GET", `/settings/trusted-folders/check?cwd=${encodeURIComponent(cwd)}`)).body;
    expect(await check(lone)).toEqual({ trusted: true, allowed: true, listed: true });
    // Every folder opened here is trusted (user #501): one on no list too.
    expect(await check(join(lone, "sub"))).toEqual({ trusted: true, allowed: true, listed: false });
    expect(await check(join(work, "sub"))).toEqual({ trusted: true, allowed: true, listed: true });
    expect(await check(process.env.HOME!)).toEqual({ trusted: false, allowed: false, listed: false });
    expect((await call("GET", "/settings/trusted-folders/check")).status).toBe(400);
  });

  it("a folder trusted by itself is marked for the agent; one below it is not", () => {
    const root = temp(), config = join(root, "profile");
    mkdirSync(join(root, "lone/sub"), { recursive: true });
    mkdirSync(config);
    const list = { folders: [], only: [join(root, "lone")] };
    expect(pretrust("claude-code", join(root, "lone/sub"), { CLAUDE_CONFIG_DIR: config }, list, () => undefined)).toBeNull();
    expect(pretrust("claude-code", join(root, "lone"), { CLAUDE_CONFIG_DIR: config }, list, () => undefined)).toBe("written");
    expect(Object.keys(JSON.parse(readFileSync(join(config, ".claude.json"), "utf8")).projects)).toEqual([join(root, "lone")]);
  });

  it("recognizes folders already trusted in Antigravity's settings.json via sharedTrust / trustListed / pretrust (#5070)", () => {
    const root = temp(), userHome = join(root, "home"), asHome = join(root, "as");
    const repo = join(root, "repo"), sub = join(repo, "sub");
    mkdirSync(join(repo, ".git"), { recursive: true });
    mkdirSync(sub, { recursive: true });
    const own = agySettingsFile({ HOME: userHome });
    expect(trustInAgy(own, [repo]).outcome).toBe("written");
    const shared = sharedTrust(asHome, userHome);
    expect(shared.agy).toEqual([own]);
    const list: TrustList = { folders: [], only: [], shared: () => shared };
    expect(trustListed(repo, list, "agy")).toBe(true);
    // Antigravity checks the workspace itself, not ancestor repo roots.
    expect(trustListed(sub, list, "agy")).toBe(false);
    expect(trustedElsewhere("agy", repo, shared.agy)).toContain(repo);
    expect(pretrust("agy", repo, { HOME: userHome }, list, () => undefined)).toBe("already");
    // Another agy home without the folder gets it synced from shared trust.
    const otherGem = join(root, "other-gem");
    expect(pretrust("agy", repo, { HOME: userHome, AGENTSWITCH_AGY_HOME: otherGem }, list, () => undefined)).toBe("written");
    expect(JSON.parse(readFileSync(join(otherGem, "antigravity-cli", "settings.json"), "utf8")).trustedWorkspaces).toContain(repo);
  });
});

/** pi 1.10 asks whether to trust a folder with settings of its own; our extension answers for it (user #4189). */
describe("pi's folder question", () => {
  const stateDir = temp();
  const start = (cwd: string, more: Record<string, unknown> = {}, list: TrustList = { folders: [], only: [], opened: true }) =>
    agentLauncher({ binaries: { pi: "/bin/pi" }, hookUrl: () => "http://127.0.0.1:1", stateDir, node: "/n/node", hookScript: "/h/hook.js", env: { PATH: "/usr/bin", HOME: "/Users/u", AGENTSWITCH_PI_TRUST: "/left/over" }, trustedFolders: () => list })({ id: "0a1b2c3d", harness: "pi", cwd, hookToken: "t", mode: "manual", ...more } as never).env;

  it("is answered for a folder trusted here, not for one started without trusting it", () => {
    const cwd = temp();
    expect(start(cwd)).toMatchObject({ AGENTSWITCH_PI_TRUST: cwd, PI_SKIP_VERSION_CHECK: "1" });
    expect(start(cwd, { trust: false }).AGENTSWITCH_PI_TRUST).toBeUndefined();
    expect(start(cwd, { trust: false }, { folders: [cwd], only: [], opened: true }).AGENTSWITCH_PI_TRUST).toBe(cwd);
  });

  it("is left to pi for any other folder", async () => {
    const cwd = temp(), handlers = new Map<string, (event: Record<string, unknown>) => unknown>();
    const { default: extension } = await import("../src/terminals/piExtension.js");
    extension({ on: (event: string, handler: (event: Record<string, unknown>) => unknown) => void handlers.set(event, handler) } as never);
    const asked = (at: string) => handlers.get("project_trust")!({ type: "project_trust", cwd: at });
    vi.stubEnv("AGENTSWITCH_PI_TRUST", cwd);
    expect(asked(cwd)).toEqual({ trusted: "yes" });
    expect(asked(realpathSync(cwd))).toEqual({ trusted: "yes" });
    expect(asked(join(cwd, "other"))).toEqual({ trusted: "undecided" });
    vi.stubEnv("AGENTSWITCH_PI_TRUST", "");
    expect(asked(cwd)).toEqual({ trusted: "undecided" });
    vi.unstubAllEnvs();
  });
});

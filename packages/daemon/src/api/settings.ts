/** Whether the service is up, and the settings every screen shares: the default work folder and the folders trusted
 *  once in AgentSwitch. */

import type { Context, Hono } from "hono";
import { existsSync, mkdirSync, rmdirSync } from "node:fs";
import { z } from "zod";
import { checkCwd } from "./cwdPolicy.js";
import { issues, parseBody, type ApiDeps } from "./shared.js";
import { fromNode, remoteCaller } from "../core/caller.js";
import { defaultWorkdir, expandWorkdir, loadWorkdir, saveWorkdir } from "../files/workdir.js";
import { loadTrustList, saveTrustList, sharedTrust, trustListed, trustState } from "../terminals/trustedFolders.js";

const WorkdirBody = z.object({ path: z.string().min(1).max(1024) });
const TrustedFoldersBody = z.object({ folders: z.array(z.string().min(1).max(4096)).max(500), only: z.array(z.string().min(1).max(4096)).max(500).optional() });

export function mountSettings(app: Hono, deps: ApiDeps): void {
  // Which agents' new terminals run over ACP (docs/acp-v0.md): a switch per agent, and its adapter's install. Another
  // paired node's Settings › Agents sets them too (remote/routes.ts).
  if (deps.acp) {
    const acp = deps.acp;
    const said = (c: Context, err: unknown) => c.json({ error: err instanceof Error ? err.message : "failed" }, 409);
    // Read from anywhere; changed on the Mac or from another node, not from a phone (an install runs npm here).
    app.use("/settings/acp/*", async (c, next) => { const caller = remoteCaller(c.env); return caller && !fromNode(caller) ? c.json({ error: "ACP 的开关在 Mac 上改，手机上不能改。" }, 403) : next(); });
    app.use("/settings/acp", async (c, next) => { const caller = remoteCaller(c.env); return c.req.method !== "GET" && caller && !fromNode(caller) ? c.json({ error: "ACP 的开关在 Mac 上改，手机上不能改。" }, 403) : next(); });
    app.get("/settings/acp", (c) => c.json(acp.state()));
    app.put("/settings/acp", async (c) => {
      const body = await parseBody(c, z.object({ agent: z.string().min(1).max(40), on: z.boolean() }).strict());
      if (!body.ok) return c.json({ error: body.error }, 400);
      try { return c.json(acp.set(body.data.agent, body.data.on)); } catch (err) { return said(c, err); }
    });
    app.post("/settings/acp/install", async (c) => {
      const body = await parseBody(c, z.object({ agent: z.string().min(1).max(40) }).strict());
      if (!body.ok) return c.json({ error: body.error }, 400);
      try { return c.json(acp.install(body.data.agent)); } catch (err) { return said(c, err); }
    });
  }

  // The terminals' own settings (terminals/bypassAsk.ts). Read from anywhere; changed on the Mac or from another node,
  // not from a phone: what an agent runs unasked is decided on the Mac, as bypass itself is.
  if (deps.terminalSettings) {
    const settings = deps.terminalSettings;
    app.get("/settings/terminals", (c) => c.json(settings.get()));
    app.put("/settings/terminals", async (c) => {
      const caller = remoteCaller(c.env);
      if (caller && !fromNode(caller)) return c.json({ error: "this is set on the Mac" }, 403);
      const body = await parseBody(c, z.object({ bypassAllow: z.boolean() }).strict());
      if (!body.ok) return c.json({ error: body.error }, 400);
      return c.json(settings.set(body.data));
    });
  }

  // `pendingApprovals`: the old Dispatch's count, always 0 since it was removed (2026-11-25), for the apps that read it.
  app.get("/healthz", (c) => c.json({ ok: true, version: deps.version, pendingApprovals: 0 }));

  // The default work folder (docs/control-v0.md §2): read from anywhere, set on the Mac only (not in the remote list).
  if (deps.home) {
    const home = deps.home;
    const problemOf = (path: string) => { const p = checkCwd(path, deps.cwdRules); return p ? workdirProblem(p) : null; };
    const view = (path: string) => ({ path, default: defaultWorkdir(), problem: existsSync(path) ? problemOf(path) : null });
    app.get("/settings/workdir", (c) => c.json(view(loadWorkdir(home))));
    app.put("/settings/workdir", async (c) => {
      const body = WorkdirBody.safeParse(await c.req.json().catch(() => ({})));
      if (!body.success) return c.json({ error: issues(body.error) }, 400);
      const path = expandWorkdir(body.data.path.trim());
      if (!path) return c.json({ error: workdirProblem("cwd must be an absolute path") }, 400);
      const early = checkCwd(path, deps.cwdRules);
      if (early && !/is not an existing directory$/.test(early)) return c.json({ error: workdirProblem(early) }, 400);
      const created = !existsSync(path);
      try { mkdirSync(path, { recursive: true }); } catch (err) { return c.json({ error: `无法创建该文件夹：${(err as Error).message}` }, 400); }
      const problem = problemOf(path);
      if (problem) {
        if (created) try { rmdirSync(path); } catch { /* keep whatever was made */ }
        return c.json({ error: problem }, 400);
      }
      saveWorkdir(home, path);
      return c.json(view(path));
    });

    // Folders trusted once in AgentSwitch (terminals/trustedFolders.ts): an agent started in one, or below one, does
    // not ask whether to trust it. Read and set on the Mac only (not in the remote list): a phone's say over which
    // folders an agent runs in unasked stays a step it takes on the Mac. The whole list is sent; `~/x` is the home's.
    // `only`: folders trusted by themselves, not what is below them; left out of a PUT, they stay as they are.
    app.get("/settings/trusted-folders", (c) => c.json(loadTrustList(home)));
    app.put("/settings/trusted-folders", async (c) => {
      const body = TrustedFoldersBody.safeParse(await c.req.json().catch(() => ({})));
      if (!body.success) return c.json({ error: issues(body.error) }, 400);
      const expand = (list: readonly string[]): string[] | string => {
        const out: string[] = [];
        for (const raw of list) {
          const path = expandWorkdir(raw.trim());
          if (!path) return `${raw}: a trusted folder must be an absolute path`;
          out.push(path);
        }
        return out;
      };
      const folders = expand(body.data.folders);
      if (typeof folders === "string") return c.json({ error: folders }, 400);
      const only = body.data.only ? expand(body.data.only) : undefined;
      if (typeof only === "string") return c.json({ error: only }, 400);
      try { return c.json(saveTrustList(home, folders, only)); }
      catch (err) { return c.json({ error: (err as Error).message }, 400); }
    });
    // Before a new session (the Mac and the phones ask once per folder): is `cwd` trusted already, and may it be trusted at all
    // (not the home folder, one above it, or /). `listed`: trusted by the user's word already, whatever the box says —
    // with `harness`, in that agent's own records too (user #4186).
    app.get("/settings/trusted-folders/check", (c) => {
      const path = expandWorkdir((c.req.query("cwd") ?? "").trim());
      if (!path) return c.json({ error: "cwd must be an absolute path" }, 400);
      // Every folder opened here is trusted (user #501): the Mac asks about none it may trust.
      const list = { ...loadTrustList(home), opened: true, shared: () => sharedTrust(home) };
      return c.json({ ...trustState(path, list), listed: trustListed(path, list, c.req.query("harness")) });
    });
  }
}

/** The folder rules' reasons (api/cwdPolicy.ts, English for the API and the models) as the Mac and the phone show
 *  them for the default work folder (docs/ui-v0.md §4.1). */
export function workdirProblem(problem: string): string {
  const protectedRoot = /(?:is under|contains) (.+), which holds credentials/.exec(problem)?.[1];
  if (/must be an absolute path/.test(problem)) return "请使用绝对路径。";
  if (/special system path/.test(problem)) return "系统目录无法用作工作目录。请选择其他文件夹。";
  if (/too broad/.test(problem)) return "范围过大，无法用作工作目录。请选择其中的子文件夹。";
  if (/ is under /.test(problem)) return `该文件夹位于受保护的目录 ${protectedRoot} 中，其中存放凭据或 AgentSwitch 的数据。请选择其他文件夹。`;
  if (/ contains /.test(problem)) return `该文件夹包含受保护的目录 ${protectedRoot}，其中存放凭据或 AgentSwitch 的数据。请选择其他文件夹。`;
  if (/is not an existing directory/.test(problem)) return "文件夹不存在。";
  return problem;
}

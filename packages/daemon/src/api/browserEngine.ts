/** The browser engine's routes (docs/browser-v0.md §7.2 第 6 条), for the Mac app (local & paired Mac nodes; #6018)
 *  and the command line; refused to paired phones. Absent when the service has no engine kit. */

import type { Hono } from "hono";
import { z } from "zod";
import { fromNode, remoteCaller } from "../core/caller.js";
import { parseBody, type ApiDeps } from "./shared.js";

const Update = z.object({
  camoufox: z.string().min(1).max(64).optional(),
  playwright: z.string().min(1).max(64).optional(),
  prerelease: z.boolean().optional(),
});

const Settings = z.object({
  includePrerelease: z.boolean(),
}).strict();

export function mountBrowserEngine(app: Hono, deps: ApiDeps): void {
  const kit = deps.engineKit;
  if (!kit) return;
  const macOnly = (env: unknown): boolean => { const caller = remoteCaller(env); return !!caller && !fromNode(caller); };
  const phoneRefused = { error: "浏览器引擎管理仅支持 Mac 端操作。" };
  // `?check=1` asks GitHub what could be installed first; without it, what is known.
  app.get("/browser/engine", async (c) => {
    if (macOnly(c.env)) return c.json(phoneRefused, 403);
    const pre = c.req.query("prerelease");
    return c.json(c.req.query("check") ? await kit.check({ ...(pre !== undefined ? { prerelease: pre === "1" } : {}) }) : kit.status());
  });
  // The version table: every build this service works with and the Playwright each goes with (asks GitHub and npm).
  app.get("/browser/engine/versions", async (c) => {
    if (macOnly(c.env)) return c.json(phoneRefused, 403);
    return c.json(await kit.versions());
  });
  app.put("/browser/engine/settings", async (c) => {
    if (macOnly(c.env)) return c.json(phoneRefused, 403);
    const body = await parseBody(c, Settings);
    if (!body.ok) return c.json({ error: body.error }, 400);
    kit.setSettings(body.data);
    return c.json(kit.status());
  });
  app.post("/browser/engine/update", async (c) => {
    if (macOnly(c.env)) return c.json(phoneRefused, 403);
    const body = await parseBody(c, Update);
    if (!body.ok) return c.json({ error: body.error }, 400);
    const answer = await kit.update(body.data);
    return answer.ok ? c.json({ ok: true, ...kit.status() }, 202) : c.json({ error: answer.error }, answer.status);
  });
  // The build that waits for the tabs to be closed, switched to now.
  app.post("/browser/engine/switch", (c) => {
    if (macOnly(c.env)) return c.json(phoneRefused, 403);
    return kit.switchNow() ? c.json({ ok: true, ...kit.status() }) : c.json({ error: "没有正在等待切换的引擎。" }, 409);
  });
  app.post("/browser/engine/cancel", (c) => {
    if (macOnly(c.env)) return c.json(phoneRefused, 403);
    kit.cancel();
    return c.json({ ok: true });
  });
  // Deletes only unused cached engine binaries; never touches cookies, fingerprints, or profile data (#6027).
  app.post("/browser/engine/prune", (c) => {
    if (macOnly(c.env)) return c.json(phoneRefused, 403);
    const result = kit.prune();
    return result.ok ? c.json({ ...result, ...kit.status() }) : c.json({ error: result.error }, result.status);
  });
}

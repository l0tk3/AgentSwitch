/** Clash Integration over HTTP (docs/clash-v0.md §7). For the screens — this Mac's and a paired phone's (§9): what
 *  was found and what runs, the subscription to work from, the settings, a node picked, delays, an update. A phone
 *  is not told the address Clash Verge takes the subscription by: it works on this Mac alone and carries its token.
 *  For Clash Verge and its core, by the token their addresses carry and nothing else, on this Mac's loopback: the
 *  subscription AgentSwitch makes, its rule sets and node sets, and its copy of the node sets the subscription names. */

import { timingSafeEqual } from "node:crypto";
import type { Context, Hono } from "hono";
import { z } from "zod";
import { remoteCaller } from "../core/caller.js";
import { CLASH_SERVICES, CLASH_TEMPLATES, UPDATE_HOURS } from "../clash/build.js";
import { MAX_RULES } from "../clash/rules.js";
import { ClashRefused, ClashSourceError, type ClashIntegration, type ClashView } from "../clash/integration.js";
import { isValidControllerSecret } from "../clash/controller.js";
import { parseBody, type ApiDeps } from "./shared.js";

/** The addresses Clash Verge and its core fetch: open to whoever has the token, on this Mac's loopback alone. */
export const CLASH_FETCHED = /^\/clash\/(?:sub\.yaml|(?:rules|nodes|providers)\/[\w-]{1,200}\.yaml)$/;

const Service = z.object({ nodes: z.array(z.string().min(1).max(200)).max(32) });
/** A template: on or off, and its rules if they are the user's own (lines as written; which of them is not a rule
 *  is said by the service). */
const Template = z.object({ on: z.boolean(), rules: z.array(z.string().max(1000)).max(MAX_RULES * 2).nullable() });
// `grok`, `agy`: optional — an app from before them sends settings without, and is taken to leave them as they are.
const Settings = z.object({ claude: Service, openai: Service, grok: Service.optional(), agy: Service.optional(), direct: z.array(z.string().min(1).max(200)).max(64),
  autoUpdateHours: z.number().refine((n) => (UPDATE_HOURS as readonly number[]).includes(n)),
  templates: z.object({ domestic: Template, block: Template }), renameDefault: z.boolean(),
  dns: z.object({ on: z.boolean(), text: z.string().max(64 * 1024).nullable() }),
  // Optional: an app from before §7.11 sends settings without it, and is taken to leave it as it is.
  ownRules: z.boolean().optional(),
  // The same for an app from before §7.12.
  applyNow: z.boolean().optional() });
const Source = z.union([
  z.object({ link: z.string().min(8).max(4000) }).strict(),
  z.object({ yaml: z.string().min(1).max(8_000_000), name: z.string().max(200) }).strict(),
  z.object({ verge: z.string().regex(/^[A-Za-z0-9]{6,32}$/) }).strict(),
]);
/** One more subscription (§10): as `Source`, a link with the name to call it by if one is given. */
const Subscription = z.union([
  z.object({ link: z.string().min(8).max(4000), name: z.string().max(80).optional() }).strict(),
  z.object({ yaml: z.string().min(1).max(8_000_000), name: z.string().max(200) }).strict(),
  z.object({ verge: z.string().regex(/^[A-Za-z0-9]{6,32}$/) }).strict(),
]);
const SubscriptionEdit = z.object({ name: z.string().min(1).max(80).optional(), hours: z.number().refine((n) => (UPDATE_HOURS as readonly number[]).includes(n)).optional() }).strict();
const NodeOff = z.object({ name: z.string().min(1).max(400), off: z.boolean() }).strict();
const SUBSCRIPTION_ID = /^[0-9a-f]{1,16}$/;
const Select = z.object({ service: z.enum(CLASH_SERVICES), node: z.string().min(1).max(200).nullable() });
const Phone = z.object({ on: z.boolean().optional(), renew: z.boolean().optional() }).strict();
const Tun = z.object({ on: z.boolean() }).strict();
const Controller = z.object({
  address: z.string().max(256).nullable(),
  secret: z.string().max(256).refine((s) => s === "" || isValidControllerSecret(s), "Controller Secret 不能包含换行或控制字符").nullable().optional(),
}).strict();
const Delays = z.object({ service: z.enum([...CLASH_SERVICES, "any"]), scope: z.enum(["chosen", "all"]) });
/** A YAML answer's headers, made anew each time: the listener writes into the object it is given (a length), and a
 *  shared one answered the second request with `v is not iterable` (seen with the real listener, 2026-10-08). */
const yaml = (more: Record<string, string> = {}): Record<string, string> => ({ "content-type": "text/yaml; charset=utf-8", ...more });

export function mountClash(app: Hono<any>, deps: ApiDeps): void {
  const clash: ClashIntegration | undefined = deps.clash;
  if (!clash) return;
  /** The page as its caller may have it: a phone without the address Clash fetches by or local unix socket paths. */
  const shown = (c: Context, view: ClashView): ClashView => {
    const caller = remoteCaller(c.env);
    if (!caller) return view;
    const hideSocket = caller.role !== "node" && !view.controller.custom && view.controller.address?.startsWith("/");
    return { ...view, install: "", ...(hideSocket ? { controller: { ...view.controller, address: null } } : {}) };
  };
  /** What the subscription service or Clash said no to is the answer; anything else is this service's fault. */
  const said = async <T extends object>(c: Context, work: () => Promise<T>): Promise<Response> => {
    try { return c.json(await work()); }
    catch (err) { if (err instanceof ClashRefused || err instanceof ClashSourceError) return c.json({ error: err.message }, 400); throw err; }
  };
  const page = (c: Context, work: () => Promise<ClashView>): Promise<Response> => said(c, async () => shown(c, await work()));

  app.get("/clash", async (c) => c.json(shown(c, await clash.view())));

  app.put("/clash/settings", async (c) => {
    const body = await parseBody(c, Settings);
    return body.ok ? page(c, () => clash.saveSettings(body.data)) : c.json({ error: body.error }, 400);
  });

  // A template's rules as they are in use, to edit them.
  app.get("/clash/templates/:name", (c) => {
    const name = CLASH_TEMPLATES.find((t) => t === c.req.param("name"));
    return name ? c.json(clash.template(name)) : c.notFound();
  });

  // The routing check: a connection of each kind through the core, and what the core did with it.
  app.post("/clash/check", (c) => said(c, () => clash.check()));

  // The DNS template's text as it is in use, to edit it.
  app.get("/clash/dns", (c) => c.json(clash.dns()));

  app.post("/clash/source", async (c) => {
    const body = await parseBody(c, Source);
    return body.ok ? page(c, () => clash.setSource(body.data)) : c.json({ error: body.error }, 400);
  });

  app.delete("/clash/source", (c) => page(c, () => clash.removeSource()));

  app.post("/clash/update", (c) => page(c, () => clash.update()));

  // ---- several subscriptions (§10)

  app.post("/clash/subscriptions", async (c) => {
    const body = await parseBody(c, Subscription);
    return body.ok ? page(c, () => clash.addSubscription(body.data)) : c.json({ error: body.error }, 400);
  });

  app.patch("/clash/subscriptions/:id", async (c) => {
    const id = c.req.param("id"), body = await parseBody(c, SubscriptionEdit);
    if (!SUBSCRIPTION_ID.test(id)) return c.notFound();
    return body.ok ? page(c, () => clash.editSubscription(id, { ...(body.data.name !== undefined ? { name: body.data.name } : {}), ...(body.data.hours !== undefined ? { hours: body.data.hours } : {}) })) : c.json({ error: body.error }, 400);
  });

  app.delete("/clash/subscriptions/:id", (c) => {
    const id = c.req.param("id");
    return SUBSCRIPTION_ID.test(id) ? page(c, () => clash.removeSubscription(id)) : Promise.resolve(c.notFound());
  });

  app.post("/clash/subscriptions/:id/update", (c) => {
    const id = c.req.param("id");
    return SUBSCRIPTION_ID.test(id) ? page(c, () => clash.update(id)) : Promise.resolve(c.notFound());
  });

  // A node left out of everything, or back.
  app.post("/clash/node", async (c) => {
    const body = await parseBody(c, NodeOff);
    return body.ok ? page(c, () => clash.setNodeOff(body.data.name, body.data.off)) : c.json({ error: body.error }, 400);
  });

  app.post("/clash/select", async (c) => {
    const body = await parseBody(c, Select);
    return body.ok ? page(c, () => clash.select(body.data.service, body.data.node)) : c.json({ error: body.error }, 400);
  });

  // A node of AgentSwitch's own `Manual` group (only its rules; user #300); null: `自动选择`.
  app.post("/clash/manual", async (c) => {
    const body = await parseBody(c, z.object({ node: z.string().min(1).max(200).nullable() }).strict());
    return body.ok ? page(c, () => clash.selectManual(body.data.node)) : c.json({ error: body.error }, 400);
  });

  // Any live `Selector` group in Clash (subscription-defined groups & Manual when `ownRules` is off; #5045).
  app.post("/clash/group", async (c) => {
    const body = await parseBody(c, z.object({ group: z.string().min(1).max(200), choice: z.string().min(1).max(200) }).strict());
    return body.ok ? page(c, () => clash.selectGroup(body.data.group, body.data.choice)) : c.json({ error: body.error }, 400);
  });

  app.post("/clash/delays", async (c) => {
    const body = await parseBody(c, Delays);
    return body.ok ? said(c, async () => ({ delays: await clash.delays(body.data.service, body.data.scope) })) : c.json({ error: body.error }, 400);
  });

  // The address phones take the subscription by (§12): switched on or off, or made anew.
  app.post("/clash/phone", async (c) => {
    const body = await parseBody(c, Phone);
    return body.ok ? page(c, () => clash.setPhone(body.data)) : c.json({ error: body.error }, 400);
  });

  // Live TUN mode toggle in the running Mihomo core (#5280 / #5304).
  app.post("/clash/tun", async (c) => {
    const body = await parseBody(c, Tun);
    return body.ok ? page(c, () => clash.setTun(body.data.on)) : c.json({ error: body.error }, 400);
  });

  // Custom loopback HTTP Mihomo controller override (local Mac or paired node only, never paired phone).
  app.put("/clash/controller", async (c) => {
    const caller = remoteCaller(c.env);
    if (caller && caller.role !== "node") return c.json({ error: "only local or paired node can change controller" }, 403);
    const body = await parseBody(c, Controller);
    return body.ok ? page(c, () => clash.setController(body.data)) : c.json({ error: body.error }, 400);
  });

  // ---- what Clash Verge and its core fetch

  const sameToken = (given: string | undefined, expected: string): boolean => {
    if (!given) return false;
    const a = Buffer.from(given, "utf8"), b = Buffer.from(expected, "utf8");
    return a.length === b.length && timingSafeEqual(a, b);
  };
  const held = (c: Context): boolean => !remoteCaller(c.env) && sameToken(c.req.query("k"), clash.token());
  const name = (c: Context): string => (c.req.param("file") ?? "").replace(/\.yaml$/, "");

  app.get("/clash/sub.yaml", (c) => {
    if (!held(c)) return c.notFound();
    const made = clash.subscription();
    return made ? c.body(made.text, 200, yaml(made.headers)) : c.text("# AgentSwitch: no subscription to work from yet (Clash, in the AgentSwitch window)\n", 503);
  });

  app.get("/clash/rules/:file", (c) => {
    if (!held(c)) return c.notFound();
    const text = clash.ruleSet(name(c));
    return text === null ? c.notFound() : c.body(text, 200, yaml());
  });

  // No node chosen: nothing to hand over. The core keeps the set it had (it takes no empty one).
  app.get("/clash/nodes/:file", (c) => {
    if (!held(c)) return c.notFound();
    const text = clash.nodeSet(name(c));
    return text === null ? c.text("# AgentSwitch: no node chosen\n", 503) : c.body(text, 200, yaml());
  });

  app.get("/clash/providers/:file", (c) => {
    if (!held(c)) return c.notFound();
    const kept = clash.provider(name(c));
    return kept ? c.body(kept.text, 200, yaml(kept.userinfo ? { "subscription-userinfo": kept.userinfo } : {})) : c.notFound();
  });
}

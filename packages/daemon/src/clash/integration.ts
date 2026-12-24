/** Clash Integration as one thing (docs/clash-v0.md §7): the subscription AgentSwitch works from, what it is set to
 *  add, the Clash Verge found on this Mac and the core it runs. What the user changes here reaches the core at once
 *  through its controller — a node set or a rule set read again, a group's member picked — and nothing of Clash
 *  Verge's is written; only when a group appears or goes does Clash Verge have to fetch the subscription again. */

import { createHash } from "node:crypto";
import { stringify } from "yaml";
import { appliedConfig, AUTO_GROUP, buildConfig, chosen, CLASH_SERVICES, CLASH_TEMPLATES, DEFAULT_GROUP, defaultGroup, DIRECT_SET, directGroup, dnsSection, dnsText, groupNames, groupsIn, nodeSet, RULE_SETS, ruleSet, templateOn, running, SERVICE, templateRules, VERGE_UPDATE_HOURS, type ClashService, type ClashSettings, type ClashTemplate } from "./build.js";
import { phoneApp, phoneConfig, type PhoneApp } from "./phone.js";
import { rulesFrom } from "./rules.js";
import { observe, type CheckDeps, type Observed } from "./check.js";
import { anyClashClientFound, discoverClashClients, type ClashClientTarget } from "./clients.js";
import { ClashController, endpointAddress, isValidControllerSecret, parseLoopbackController, type ClashStatus } from "./controller.js";
import { ClashSourceError, type SourceInfo } from "./source.js";
import { type ClashSources, type NodeRow, type SourceFrom, type Subscription } from "./sources.js";
import { cleanSettings, type ClashStore } from "./store.js";
import { vergeOwnDns, vergeProfileLink, vergeProfileText, vergeProfiles, vergeRuntime, type VergeProfile } from "./verge.js";

export type ClashServiceView = {
  /** Its two groups by the names they have in Clash. */
  readonly group: string; readonly auto: string;
  /** The core has this service's groups from AgentSwitch (so they can be picked in from here). */
  readonly live: boolean;
  /** What its group uses now — a node, or the automatic group (`auto`'s name) — and what the automatic one uses. */
  readonly now: string | null; readonly autoNow: string | null;
  /** Chosen nodes the subscription no longer has. */
  readonly missing: readonly string[];
};
export type ClashView = {
  /** A Clash/Mihomo client is found on this Mac; its core answers. */
  readonly found: boolean; readonly running: boolean;
  /** Detected/connected Clash client name (e.g. "Clash Verge", "Mihomo Party", "FlClash", "Custom"), null if not running. */
  readonly client: string | null;
  /** Controller connection summary (never exposes any secret). */
  readonly controller: { readonly custom: boolean; readonly address: string | null; readonly hasSecret: boolean };
  readonly version?: string; readonly mode?: string; readonly tun?: boolean;
  /** The subscription worked from; null: none given yet. */
  readonly source: (SourceInfo & { readonly traffic?: { readonly used: number; readonly total: number; readonly expire: number | null } }) | null;
  /** Every node of it, by name. */
  readonly nodes: readonly string[];
  /** Each subscription worked from, in their order (§10); `source` is them as one, for an app that knows of one. */
  readonly subscriptions: readonly (Subscription & { readonly traffic?: { readonly used: number; readonly total: number; readonly expire: number | null } })[];
  /** Every node of every subscription, the ones switched off too, each with the subscription it is of. */
  readonly table: readonly NodeRow[];
  /** There are several subscriptions: the groups and rules are AgentSwitch's whatever `ownRules` says. */
  readonly together: boolean;
  /** Clash Verge's own subscriptions, to import one (AgentSwitch's own left out). */
  readonly profiles: readonly VergeProfile[];
  readonly settings: ClashSettings;
  readonly services: Readonly<Record<ClashService, ClashServiceView>>;
  /** Each rule template: on or off, whether its rules are the user's own, how many are in use. */
  readonly templates: Readonly<Record<ClashTemplate, { readonly on: boolean; readonly custom: boolean; readonly count: number }>>;
  /** The subscription's default group, which can be called `Manual` (null: it has none such, or has a `Manual`). */
  readonly defaultGroup: string | null;
  /** With only AgentSwitch's rules, its `Manual` group — where everything else goes — to pick a node of from here
   *  (user #300, 2026-12-09): what it uses now (a node, or `自动选择`), what `自动选择` uses, and what it can use, in
   *  its order. `live`: the core has it. Null while the subscription's own groups are used. */
  readonly manual: { readonly live: boolean; readonly now: string | null; readonly autoNow: string | null; readonly auto: string; readonly members: readonly string[] } | null;
  /** Live `Selector` proxy groups from the running core outside AgentSwitch's own per-service groups and `Manual`
   *  (when `manual` is shown): lets Mac and mobile switch subscription-defined selector groups too (#5045). */
  readonly groups: readonly { readonly name: string; readonly now: string | null; readonly members: readonly string[] }[];
  /** The DNS template: on or off, whether its text is the user's own; and whether Clash Verge has its own DNS
   *  settings on, which the core then takes instead. */
  readonly dns: { readonly on: boolean; readonly custom: boolean; readonly overridden: boolean };
  /** The core runs the subscription AgentSwitch makes; it is the one made now (else Clash Verge fetches it again). */
  readonly active: boolean; readonly upToDate: boolean;
  /** The link Clash Verge takes the subscription by. */
  readonly install: string;
  /** When Clash Verge last fetched it; null: never. */
  readonly fetchedAt: number | null;
  /** With `applyNow` on: why the core did not take the subscription made now, in its own words; null: it did, or
   *  there was nothing to load. */
  readonly applyProblem: string | null;
  /** What a phone's Clash or Stash takes the subscription by (§12): switched on, being listened for, the address at
   *  each of this Mac's addresses a phone can reach, and why it is not listened for (the port is taken). */
  readonly phone: { readonly on: boolean; readonly listening: boolean; readonly links: readonly { readonly kind: "lan" | "tailnet"; readonly url: string }[]; readonly problem: string | null };
};
/** Where phones reach this Mac: the port listened on for them (null: not listening), its addresses, what went wrong. */
export type PhoneReach = { readonly port: number | null; readonly lan: readonly string[]; readonly tailnet: readonly string[]; readonly problem: string | null };

/** One line of the routing check (§7.9): a kind of traffic, the name tried for it, what it should do and what the
 *  core did with it. `expect` null: nothing is asked of it here (a template that is off), it is shown for what it is;
 *  `ok` null likewise. */
/** Where a subscription comes from: a link, a file's text, or one of Clash Verge's (copied in). */
export type ClashFrom = { readonly link: string; readonly name?: string | undefined } | { readonly yaml: string; readonly name: string } | { readonly verge: string };

export type ClashCheckRow = {
  readonly id: string; readonly title: string; readonly host: string;
  readonly expect: { readonly kind: "group"; readonly group: string } | { readonly kind: "direct" } | { readonly kind: "reject" } | null;
  readonly observed: Observed;
  readonly ok: boolean | null;
};

export class ClashRefused extends Error {}

export type ClashOptions = {
  readonly store: ClashStore;
  readonly source: ClashSources;
  /** Where this service listens on this Mac (`http://127.0.0.1:<port>`). */
  readonly base: () => string;
  /** Clash Verge's folder, home dir for multi-client discovery, and socket/clients overrides (tests give their own). */
  readonly dir?: string;
  readonly home?: string;
  readonly socket?: () => string | null;
  readonly clients?: () => readonly ClashClientTarget[];
  readonly now?: () => number;
  /** The routing check's ways of looking (tests give their own). */
  readonly check?: Partial<CheckDeps>;
  /** The port a proxy server listens on, by its host in lower case (the profiles' proxies): a `Go Direct` address is
   *  tried on the port it is used on, where one is known. */
  readonly proxyPorts?: () => ReadonlyMap<string, number>;
  /** Where phones reach this Mac (§12); absent: nowhere. */
  readonly reach?: () => PhoneReach;
  /** The phones' address was switched on or off: listen for it, or stop. */
  readonly phoneChanged?: (on: boolean) => void | Promise<void>;
};

const DELAY_MS = 5_000, HTTPS = 443;
/** How often a phone's app is asked to fetch the subscription again, in hours. */
const PHONE_UPDATE_HOURS = 12;
/** What a node is tried against when no service is meant: as `自动选择` tries them. */
const ANY_PROBE = "https://www.gstatic.com/generate_204";
/** A text the core was given is not given again sooner than this (Clash Verge may have put its own copy back). */
const APPLY_AGAIN_MS = 10 * 60_000;

export class ClashIntegration {
  private updating: Promise<void> | null = null;
  /** What would be handed over now, kept until something it is made of changes. */
  private applying: Promise<void> | null = null;
  /** The text the core refused, and what it said: not offered again until the text is another. */
  private refused: { readonly hash: string; readonly text: string } | null = null;
  private made: { readonly key: string; readonly config: Record<string, unknown>; readonly text: string; readonly hash: string } | null = null;

  constructor(private readonly o: ClashOptions) {}

  // ---- for the screens

  async view(): Promise<ClashView> {
    const live = await this.activeController();
    return this.shown(live?.status ?? null, live?.target ?? null);
  }

  /** The nodes, the direct addresses, the update interval: kept, and what lives in sets is the core's at once. */
  async saveSettings(next: unknown): Promise<ClashView> {
    // A template's own rules are rules or nothing is kept: the line that is not one is said.
    const given = (next && typeof next === "object" ? (next as { templates?: unknown }).templates : null) as Record<string, { rules?: unknown } | undefined> | null;
    for (const template of CLASH_TEMPLATES) {
      const lines = given?.[template]?.rules;
      const read = Array.isArray(lines) ? rulesFrom(lines.map(String)) : null;
      if (read && "error" in read) throw new ClashRefused(read.error);
    }
    const dns = (next && typeof next === "object" ? (next as { dns?: { text?: unknown } }).dns?.text : null);
    if (typeof dns === "string" && dns.trim()) {
      const read = dnsSection(dns);
      if ("error" in read) throw new ClashRefused(read.error);
    }
    // An app from before §7.11 says nothing of `ownRules`: it stays as it was.
    // An app from before §7.11 says nothing of `ownRules`, one from before §7.12 nothing of `applyNow`: as they were.
    const was = this.o.store.settings(), said = next && typeof next === "object" ? next as object : {};
    // One from before Grok's and Antigravity's rules says nothing of their nodes: as they were.
    const keep = { ...("ownRules" in said ? {} : { ownRules: was.ownRules }), ...("applyNow" in said ? {} : { applyNow: was.applyNow }),
      ...("grok" in said ? {} : { grok: was.grok }), ...("agy" in said ? {} : { agy: was.agy }) };
    const saved = this.o.store.save(cleanSettings({ ...said, ...keep }));
    // The one interval an app from before §10 sets is every subscription's.
    if (saved.autoUpdateHours !== was.autoUpdateHours) this.o.source.setAllHours(saved.autoUpdateHours);
    const live = await this.activeController();
    await this.push(live, false);
    await this.apply();
    const after = await this.activeController();
    return this.shown(after?.status ?? null, after?.target ?? null);
  }

  /** A template's rules as they are in use, for editing: the user's own if it was edited, else the built-in ones. */
  template(template: ClashTemplate): { readonly rules: readonly string[]; readonly custom: boolean } {
    const settings = this.settings();
    return { rules: templateRules(template, settings), custom: settings.templates[template].rules !== null };
  }

  /** The DNS template's text as it is in use, for editing. */
  dns(): { readonly text: string; readonly custom: boolean } {
    const settings = this.o.store.settings();
    return { text: dnsText(settings), custom: settings.dns.text !== null };
  }

  /** Work from this and nothing else from now on (an app from before §10, which knows of one subscription): it
   *  takes the place of the only one there is. With several there, it says no. */
  async setSource(from: ClashFrom): Promise<ClashView> {
    const before = this.o.source.list();
    if (before.length > 1) throw new ClashRefused("现在有多份订阅，请在新版应用里添加或移除");
    await this.o.source.add(this.resolved(from));
    for (const old of before) this.o.source.remove(old.id);
    this.forgetNodes();
    return this.changed();
  }

  async removeSource(): Promise<ClashView> {
    const before = this.o.source.list();
    if (before.length > 1) throw new ClashRefused("现在有多份订阅，请在新版应用里添加或移除");
    for (const old of before) this.o.source.remove(old.id);
    this.forgetNodes();
    return this.view();
  }

  /** One more subscription to work from (§10). */
  async addSubscription(from: ClashFrom): Promise<ClashView> {
    await this.o.source.add(this.resolved(from));
    return this.changed();
  }

  /** A subscription is gone; what was chosen among its nodes is forgotten with it. */
  async removeSubscription(id: string): Promise<ClashView> {
    const gone = new Set(this.o.source.remove(id));
    const settings = this.o.store.settings(), left = (names: readonly string[]) => names.filter((n) => !gone.has(n));
    if (gone.size) this.o.store.save({ ...settings, ...Object.fromEntries(CLASH_SERVICES.map((s) => [s, { nodes: left(settings[s].nodes) }])) } as ClashSettings);
    return this.changed();
  }

  /** A subscription's name, how often it is fetched again. */
  async editSubscription(id: string, change: { readonly name?: string; readonly hours?: number }): Promise<ClashView> {
    if (!this.o.source.list().some((s) => s.id === id)) throw new ClashRefused("没有这份订阅");
    if (change.name !== undefined) {
      // A node told apart by its subscription's name is called by the new one: what was chosen follows it.
      const before = this.o.source.rows();
      this.o.source.rename(id, change.name);
      const now = new Map(this.o.source.rows().flatMap((row, i) => (before[i] && before[i]!.name !== row.name ? [[before[i]!.name, row.name] as const] : [])));
      const settings = this.o.store.settings(), follow = (names: readonly string[]) => names.map((n) => now.get(n) ?? n);
      if (now.size) this.o.store.save({ ...settings, ...Object.fromEntries(CLASH_SERVICES.map((s) => [s, { nodes: follow(settings[s].nodes) }])) } as ClashSettings);
    }
    if (change.hours !== undefined) this.o.source.setHours(id, change.hours);
    return this.changed();
  }

  /** A node is left out of everything from now on, or is back (§10). The subscription's own groups cannot leave one
   *  out: with one subscription this takes `Only My Rules`. */
  async setNodeOff(name: string, off: boolean): Promise<ClashView> {
    if (off && !this.settings().ownRules) throw new ClashRefused("停用节点需要先打开 Only My Rules：订阅自带的分组里去不掉单个节点");
    if (!this.o.source.setOff(name, off)) throw new ClashRefused("没有这个节点");
    return this.changed();
  }

  private resolved(from: ClashFrom): SourceFrom {
    if (!("verge" in from)) return from;
    const profile = vergeProfiles(this.o.dir)?.profiles.find((p) => p.uid === from.verge);
    const link = vergeProfileLink(from.verge, this.o.dir), text = vergeProfileText(from.verge, this.o.dir);
    if (!profile || (link === null && text === null)) throw new ClashRefused("Clash Verge 里没有这个订阅");
    return link !== null ? { link, name: profile.name } : { yaml: text!, name: profile.name };
  }

  /** What the subscriptions are changed: the core takes what it can at once. */
  private async changed(): Promise<ClashView> {
    await this.push(await this.activeController(), true);
    await this.apply();
    const after = await this.activeController();
    return this.shown(after?.status ?? null, after?.target ?? null);
  }

  /** The settings as they count: with several subscriptions the groups and rules are AgentSwitch's (§10). */
  private settings(): ClashSettings {
    const settings = this.o.store.settings();
    return this.o.source.several() && !settings.ownRules ? { ...settings, ownRules: true } : settings;
  }

  private nodes() { return this.o.source.nodes(this.settings().ownRules); }
  private document(): Record<string, unknown> | null { return this.o.source.document(this.settings().ownRules); }

  /** The nodes chosen were chosen in the subscription that was there: with another in its place, or none, they are
   *  forgotten — a node of the same name in another subscription is not the same node (user, 2026-10-08: 还是别记住
   *  节点了，不然会一直堆积，而且其他订阅链接里如果有重名的不就弄错了). One that goes missing from the same
   *  subscription when it is fetched again stays, marked. */
  private forgetNodes(): void {
    const settings = this.o.store.settings();
    if (CLASH_SERVICES.some((s) => settings[s].nodes.length)) this.o.store.save({ ...settings, ...Object.fromEntries(CLASH_SERVICES.map((s) => [s, { nodes: [] }])) } as ClashSettings);
  }

  /** The routing check: a connection of each kind sent through the core, and what the core did with it. */
  async check(): Promise<{ readonly rows: readonly ClashCheckRow[] }> {
    const live = await this.activeController();
    if (!live) throw new ClashRefused("Clash 客户端没有在运行");
    const { controller, status } = live;
    const port = this.o.check?.port ?? status.proxyPort;
    if (!port) throw new ClashRefused("Clash 没有开代理端口，没法从这里发连接去试");
    const settings = this.settings(), enabled = this.enabled(), document = this.document() ?? {};
    const deps: CheckDeps = { port, connections: () => controller.connections(), ...this.o.check };
    const has = (template: ClashTemplate, rule: string): boolean => templateOn(template, settings) && templateRules(template, settings).includes(rule);
    const service = (s: ClashService) => ({ id: s, title: SERVICE[s].title, host: SERVICE[s].host, far: true,
      expect: enabled[s] ? { kind: "group" as const, group: groupNames(document, s, settings).group } : null });
    const ports = this.o.proxyPorts?.() ?? new Map<string, number>();
    const wanted: { id: string; title: string; host: string; port?: number; far?: boolean; expect: ClashCheckRow["expect"] }[] = [
      ...CLASH_SERVICES.map((s) => service(s)),
      { id: "domestic", title: "Domestic", host: "www.baidu.com", expect: has("domestic", "DOMAIN-KEYWORD,baidu") ? { kind: "direct" } : null },
      { id: "china", title: "China by Address", host: "www.163.com", expect: has("domestic", "GEOIP,CN") ? { kind: "direct" } : null },
      { id: "block", title: "Ads", host: "ad.doubleclick.net", expect: has("block", "DOMAIN-SUFFIX,doubleclick.net") ? { kind: "reject" } : null },
      ...settings.direct.slice(0, 8).map((address) => ({ id: `direct:${address}`, title: address, host: address, port: ports.get(address.toLowerCase()) ?? HTTPS, expect: { kind: "direct" as const } })),
      // With only AgentSwitch's rules the rest goes by its `Manual`; otherwise as the subscription says.
      { id: "other", title: "Everything Else", host: "www.google.com", expect: settings.ownRules ? { kind: "group", group: DEFAULT_GROUP } : null },
    ];
    const via = directGroup(document, settings);
    const rows = await Promise.all(wanted.map(async ({ far, port: at, ...row }): Promise<ClashCheckRow> => {
      const observed = await observe(deps, row.host, at ?? HTTPS, far === true);
      // A `Go Direct` address need not answer on the port tried (a proxy server has its own): nothing seen says nothing.
      const ok = row.expect === null || (at !== undefined && observed.outcome === "unknown") ? null
        : row.expect.kind === "group" ? observed.outcome === "proxied" && observed.path[0] === row.expect.group
        // The domestic template goes by the subscription's own group for what goes direct, where it has one: through
        // that group is as its rules say, whatever the group is set to. A `Go Direct` address goes direct itself.
        : row.expect.kind === "direct" ? observed.outcome === "direct" || (via !== null && !row.id.startsWith("direct:") && observed.path[0] === via)
        : observed.outcome === "rejected";
      return { ...row, observed, ok };
    }));
    return { rows };
  }

  /** The subscription fetched again now, and the core told to take what came. */
  async update(id?: string): Promise<ClashView> {
    if (id !== undefined && !this.o.source.list().some((s) => s.id === id)) throw new ClashRefused("没有这份订阅");
    await this.refresh(id);
    return this.view();
  }

  /** Toggle TUN mode live in the running core (`PATCH /configs {"tun":{"enable":on}}`). */
  async setTun(on: boolean): Promise<ClashView> {
    const live = await this.activeController();
    if (!live) throw new ClashRefused("Clash 客户端没有在运行");
    try {
      await live.controller.setTun(on);
    } catch (err) {
      throw new ClashRefused(`无法切换 TUN 模式：${coreSaid(err)}`);
    }
    const after = await live.controller.status().catch(() => null);
    if (!after || after.tun !== on) {
      throw new ClashRefused(on ? "无法开启 TUN 模式：请先在 Clash 客户端启用系统权限 / Service Mode" : "无法关闭 TUN 模式：请检查 Clash 客户端权限或状态");
    }
    return this.shown(after, live.target);
  }

  /** Set or clear a custom loopback HTTP Mihomo controller override (never allows non-loopback hosts or unix paths). */
  async setController(input: { readonly address: string | null; readonly secret?: string | null | undefined }): Promise<ClashView> {
    const raw = input.address?.trim() ?? "";
    if (!raw) {
      this.o.store.setController(null);
      return this.view();
    }
    const parsed = parseLoopbackController(raw);
    if (!parsed) throw new ClashRefused("Controller 地址仅支持本机回环 HTTP（如 http://127.0.0.1:9090）");
    const prev = this.o.store.controller();
    let secret: string | undefined;
    if (input.secret === undefined) {
      secret = prev?.secret;
    } else if (input.secret === null || input.secret === "") {
      secret = undefined;
    } else {
      if (!isValidControllerSecret(input.secret)) throw new ClashRefused("Controller Secret 不能包含换行或控制字符");
      secret = input.secret;
    }
    this.o.store.setController({ address: parsed.normalized, ...(secret ? { secret } : {}) });
    return this.view();
  }

  /** A node of `Manual` picked (null: `自动选择`), as the Clash client's own list would: at once, no file changed. */
  async selectManual(node: string | null): Promise<ClashView> {
    const live = await this.activeController();
    const view = this.shown(live?.status ?? null, live?.target ?? null).manual;
    if (!live || !view?.live) throw new ClashRefused("Clash 客户端还没有用上 AgentSwitch 的 Manual 分组");
    const pick = node ?? AUTO_GROUP;
    if (!view.members.includes(pick)) throw new ClashRefused("Manual 分组里没有这个节点");
    await live.controller.select(DEFAULT_GROUP, pick).catch(() => { throw new ClashRefused("Manual 分组里没有这个节点"); });
    return this.view();
  }

  /** Picks a member of any live `Selector` group in the running core (#5045). */
  async selectGroup(group: string, choice: string): Promise<ClashView> {
    const live = await this.activeController();
    const found = live?.status.groups.find((g) => g.name === group && g.type === "Selector");
    if (!live || !found) throw new ClashRefused("Clash 客户端中没有可切换的这个分组");
    if (!found.members.includes(choice)) throw new ClashRefused("这个分组里没有这个节点");
    await live.controller.select(group, choice).catch(() => { throw new ClashRefused("这个分组里没有这个节点"); });
    return this.view();
  }

  async select(service: ClashService, node: string | null): Promise<ClashView> {
    const live = await this.activeController();
    const view = this.shown(live?.status ?? null, live?.target ?? null).services[service];
    if (!live || !view.live) throw new ClashRefused("Clash 客户端还没有用上 AgentSwitch 的这一组");
    await live.controller.select(view.group, node ?? view.auto).catch(() => { throw new ClashRefused("这一组里没有这个节点"); });
    return this.view();
  }

  /** How long each node takes to reach a service, in ms (null: no answer): the chosen ones, or every node of the
   *  subscription. Asked of the running core, through whichever of its node sets has the node. */
  async delays(service: ClashService | "any", scope: "chosen" | "all"): Promise<Record<string, number | null>> {
    if (service === "any") return this.delaysOf(this.nodes().map((n) => n.name), null, ANY_PROBE);
    const names = scope === "all" ? this.nodes().map((n) => n.name) : chosen(service, this.settings(), this.nodes()).map((n) => n.name);
    return this.delaysOf(names, SERVICE[service].set, SERVICE[service].probe);
  }

  private async delaysOf(names: readonly string[], own: string | null, probe: string): Promise<Record<string, number | null>> {
    const live = await this.activeController();
    if (!live) throw new ClashRefused("Clash 客户端没有在运行");
    const { controller, status } = live;
    const setOf = (node: string): string | null => (own && status.nodeSets[own]?.includes(node) ? own : Object.keys(status.nodeSets).find((set) => status.nodeSets[set]!.includes(node)) ?? null);
    const out: Record<string, number | null> = {};
    await Promise.all(names.map(async (node) => {
      const set = setOf(node);
      out[node] = set ? await controller.delay(set, node, probe, DELAY_MS) : null;
    }));
    return out;
  }

  /** Once a minute: the subscription fetched again when its interval has passed. */
  async tick(): Promise<void> {
    if (await this.due().catch(() => false)) return;
    // Clash Verge may have put the copy it holds back (it reloads on its own): the one made now is loaded again.
    await this.apply();
  }

  // ---- what Clash Verge and its core fetch

  token(): string { return this.o.store.token(); }

  /** The subscription, fetched: what was handed over is remembered by its fingerprint, to tell later whether Clash
   *  Verge has the one made now. */
  subscription(): { readonly text: string; readonly headers: Record<string, string> } | null {
    const made = this.build();
    if (!made) return null;
    this.o.store.setServed(made.hash, (this.o.now ?? Date.now)());
    const info = this.o.source.info();
    return { text: made.text, headers: { "profile-update-interval": String(VERGE_UPDATE_HOURS), ...(info?.userinfo ? { "subscription-userinfo": info.userinfo } : {}) } };
  }

  ruleSet(name: string): string | null { return ruleSet(name, this.settings(), this.nodes()); }

  nodeSet(name: string): string | null {
    const service = CLASH_SERVICES.find((s) => SERVICE[s].set === name);
    return service ? nodeSet(service, this.settings(), this.nodes()) : null;
  }

  provider(slug: string): { readonly text: string; readonly userinfo?: string } | null { return this.o.source.provider(slug); }

  // ---- what a phone's Clash or Stash fetches (§12)

  phoneOn(): boolean { return this.o.store.phoneOn(); }
  phoneToken(): string { return this.o.store.phoneToken(); }

  /** The subscription whole in one text, as the app that asks takes it; null without one to work from. */
  phone(userAgent: string | undefined, asked?: string): { readonly text: string; readonly app: PhoneApp; readonly headers: Record<string, string> } | null {
    const made = this.build();
    if (!made) return null;
    const app = phoneApp(userAgent, asked), base = `${this.o.base()}/clash`;
    const config = phoneConfig(made.config, { base, ruleSet: (name) => this.ruleSet(name), nodeSet: (name) => this.nodeSet(name), provider: (slug) => this.provider(slug)?.text ?? null }, app);
    const info = this.o.source.info();
    return { app, text: stringify(config, { lineWidth: 0 }), headers: { "profile-update-interval": String(PHONE_UPDATE_HOURS),
      "content-disposition": "attachment; filename=AgentSwitch.yaml", ...(info?.userinfo ? { "subscription-userinfo": info.userinfo } : {}) } };
  }

  /** Switched on or off; `renew`: the address handed out before answers no more. */
  async setPhone(change: { readonly on?: boolean | undefined; readonly renew?: boolean | undefined }): Promise<ClashView> {
    if (change.renew) this.o.store.phoneToken(true);
    if (change.on !== undefined && change.on !== this.o.store.phoneOn()) {
      this.o.store.setPhoneOn(change.on);
      await this.o.phoneChanged?.(change.on);
    }
    return this.view();
  }

  // ---- inside

  /** What would be handed over now; null without a subscription to work from. */
  private build(): { readonly config: Record<string, unknown>; readonly text: string; readonly hash: string } | null {
    const info = this.o.source.info(), settings = this.settings(), base = `${this.o.base()}/clash`, token = this.token();
    if (!info) return null;
    const key = JSON.stringify([this.o.source.stamp(), info.updatedAt, info.providers.map((p) => p.updatedAt), info.nodes, settings, base, token]);
    if (this.made?.key !== key) {
      const config = buildConfig(this.document()!, this.nodes(), this.o.source.held(settings.ownRules), settings, base, token);
      const text = stringify(config, { lineWidth: 0 });
      this.made = { key, config, text, hash: createHash("sha256").update(text).digest("hex").slice(0, 16) };
    }
    return this.made;
  }

  private candidates(): ClashClientTarget[] {
    const custom = this.o.store.controller();
    if (custom) {
      const parsed = parseLoopbackController(custom.address);
      const secret = custom.secret && isValidControllerSecret(custom.secret) ? custom.secret : undefined;
      return parsed
        ? [{ client: "Custom", endpoint: { kind: "http", host: parsed.host, port: parsed.port, ...(secret ? { secret } : {}), client: "Custom" } }]
        : [];
    }
    if (this.o.clients) return [...this.o.clients()];
    if (this.o.socket) {
      const sock = this.o.socket();
      return sock
        ? [{ client: "Clash Verge", endpoint: { kind: "unix", socket: sock, client: "Clash Verge" }, runtime: () => vergeRuntime(this.o.dir), ownDns: () => vergeOwnDns(this.o.dir) }]
        : [];
    }
    return discoverClashClients({ home: this.o.home, vergeDir: this.o.dir, custom: null });
  }

  private async activeController(): Promise<{ readonly target: ClashClientTarget; readonly controller: ClashController; readonly status: ClashStatus } | null> {
    for (const target of this.candidates()) {
      const controller = new ClashController(target.endpoint);
      try {
        const status = await controller.status();
        return { target, controller, status };
      } catch { /* try next candidate */ }
    }
    return null;
  }

  private enabled(): Record<ClashService, boolean> {
    const settings = this.settings(), nodes = this.nodes();
    return Object.fromEntries(CLASH_SERVICES.map((s) => [s, chosen(s, settings, nodes).length > 0])) as Record<ClashService, boolean>;
  }

  /** The subscriptions whose interval has passed fetched again, and the core told; whether any was. */
  private async due(): Promise<boolean> {
    if (this.updating) return false;
    let any = false;
    this.updating = (async () => {
      try {
        any = await this.o.source.refreshDue();
        if (any) { await this.push(await this.activeController(), true); await this.apply(); }
      } finally { this.updating = null; }
    })();
    await this.updating;
    return any;
  }

  private async refresh(id?: string): Promise<void> {
    // One fetch at a time: the timer and the button may ask together.
    this.updating ??= (async () => {
      try {
        await this.o.source.refresh(id);
        await this.push(await this.activeController(), true);
        await this.apply();
      } finally { this.updating = null; }
    })();
    await this.updating;
  }

  /** The core takes what is its to take without a reload: the rule sets and AgentSwitch's node sets, and — when the
   *  subscription itself was fetched again — the node sets it gets from AgentSwitch's copy. Only a core that runs
   *  AgentSwitch's subscription has them; one that does not is left alone. */
  private async push(live: { readonly controller: ClashController; readonly status: ClashStatus } | null, fetched: boolean): Promise<void> {
    if (!live || !(DIRECT_SET in live.status.ruleSets)) return;
    const { controller, status } = live;
    const quiet = (p: Promise<void>): Promise<void> => p.catch(() => undefined);
    await Promise.all([
      ...RULE_SETS.filter((name) => name in status.ruleSets).map((name) => quiet(controller.refreshRuleSet(name))),
      // A service with no node left has nothing to hand over: the core keeps the set it had until its groups go.
      ...CLASH_SERVICES.filter((s) => SERVICE[s].set in status.nodeSets && this.nodeSet(SERVICE[s].set) !== null).map((s) => quiet(controller.refreshNodeSet(SERVICE[s].set))),
      ...(fetched ? this.o.source.held(this.settings().ownRules).filter((name) => name in status.nodeSets).map((name) => quiet(controller.refreshNodeSet(name))) : []),
    ]);
  }

  /** With `applyNow` on (§7.12): a core that runs AgentSwitch's subscription, but not the one made now, is given the
   *  one made now — the configuration the Clash client made for it with this routing in place of its own. The client is
   *  not told and none of its files is written: it fetches the same text within the hour and they agree again. A
   *  core that does not run AgentSwitch's subscription is left alone; a text the core refuses is not offered twice. */
  private async apply(): Promise<void> {
    if (!this.o.store.settings().applyNow) { this.refused = null; return; }
    this.applying ??= this.applyOnce().catch(() => undefined).finally(() => { this.applying = null; });
    await this.applying;
  }

  private async applyOnce(): Promise<void> {
    const live = await this.activeController(), made = this.build();
    if (!live || !made) return;
    const { controller, status, target } = live;
    const seen = running({ enabled: this.enabled(), groups: groupsIn(made.config) }, status);
    if (!seen.active) return;
    const now = (this.o.now ?? Date.now)(), served = this.o.store.served(), applied = this.o.store.applied();
    if (seen.current && (!served || served.hash === made.hash || applied?.hash === made.hash)) return;
    if (this.refused?.hash === made.hash || (applied?.hash === made.hash && now - applied.at < APPLY_AGAIN_MS)) return;
    const runtime = target.runtime?.() ?? null;
    if (!runtime) return;
    try {
      await controller.load(stringify(appliedConfig(runtime, made.config, target.ownDns?.() ?? false), { lineWidth: 0 }));
      this.o.store.setApplied(made.hash, now);
      this.refused = null;
    } catch (err) {
      this.refused = { hash: made.hash, text: coreSaid(err) };
    }
  }

  private shown(status: ClashStatus | null, target: ClashClientTarget | null = null): ClashView {
    const profiles = vergeProfiles(this.o.dir);
    const custom = this.o.store.controller();
    const found = this.o.socket || this.o.clients
      ? profiles !== null || custom !== null || status !== null
      : anyClashClientFound({ home: this.o.home, vergeDir: this.o.dir, custom }) || status !== null;
    const settings = this.settings(), nodes = this.nodes(), info = this.o.source.info();
    const document = this.document() ?? {};
    const enabled = this.enabled();
    const base = this.o.base();
    // The groups of what would be handed over now: the core has to have each by its name. And what Clash Verge
    // last fetched has to be that very text — a part the core does not show (DNS) is told only so.
    const made = this.build(), served = this.o.store.served(), applied = settings.applyNow ? this.o.store.applied() : null;
    const seen = status ? running({ enabled, groups: made ? groupsIn(made.config) : [] }, status) : { active: false, current: false };
    const state = { active: seen.active, current: seen.current && (!made || !served || served.hash === made.hash || applied?.hash === made.hash) };
    const service = (s: ClashService): ClashServiceView => {
      const names = groupNames(document, s, settings);
      const live = !!status && state.active && SERVICE[s].set in status.nodeSets;
      const now = (group: string): string | null => (live ? status!.groups.find((g) => g.name === group)?.now ?? null : null);
      const have = new Set(nodes.map((n) => n.name));
      return { ...names, live, now: now(names.group), autoNow: now(names.auto), missing: info ? settings[s].nodes.filter((n) => !have.has(n)) : [] };
    };
    const install = `clash://install-config?url=${encodeURIComponent(`${base}/clash/sub.yaml?k=${this.token()}`)}&name=${encodeURIComponent("AgentSwitch")}`;
    const traffic = info?.userinfo ? parseTraffic(info.userinfo) : null;
    const reach = this.o.reach?.() ?? { port: null, lan: [], tailnet: [], problem: null }, phoneOn = this.o.store.phoneOn();
    const link = (address: string): string => `http://${address.includes(":") ? `[${address}]` : address}:${reach.port}/clash/phone.yaml?k=${this.o.store.phoneToken()}`;
    const phone: ClashView["phone"] = { on: phoneOn, listening: phoneOn && reach.port !== null, problem: phoneOn ? reach.problem : null,
      links: phoneOn && reach.port !== null ? [...reach.lan.map((a) => ({ kind: "lan" as const, url: link(a) })), ...reach.tailnet.map((a) => ({ kind: "tailnet" as const, url: link(a) }))] : [] };
    const services = Object.fromEntries(CLASH_SERVICES.map((s) => [s, service(s)])) as Record<ClashService, ClashServiceView>;
    const manual = settings.ownRules ? manualOf(status, state.active) : null;
    const managed = new Set<string>(["GLOBAL", ...CLASH_SERVICES.map((s) => services[s].group), ...(manual ? [DEFAULT_GROUP] : [])]);
    const groups = status ? status.groups.filter((g) => g.type === "Selector" && g.members.length > 0 && !managed.has(g.name)).map((g) => ({ name: g.name, now: g.now, members: g.members })) : [];
    return {
      phone,
      found, running: status !== null,
      client: status ? (target?.client ?? "Mihomo") : null,
      controller: { custom: custom !== null, address: custom?.address ?? (target ? endpointAddress(target.endpoint) : null), hasSecret: Boolean(custom?.secret) },
      ...(status ? { version: status.version, mode: status.mode, tun: status.tun } : {}),
      source: info ? { ...info, ...(traffic ? { traffic } : {}) } : null,
      nodes: nodes.map((n) => n.name),
      subscriptions: this.o.source.list().map((s) => { const used = s.userinfo ? parseTraffic(s.userinfo) : null; return { ...s, ...(used ? { traffic: used } : {}) }; }),
      table: this.o.source.rows(), together: this.o.source.several(),
      profiles: (profiles?.profiles ?? []).filter((p) => p.from !== base),
      // As kept: with several subscriptions `together` says the rules are AgentSwitch's, whatever `ownRules` is.
      settings: this.o.store.settings(), services,
      templates: Object.fromEntries(CLASH_TEMPLATES.map((t) => [t, { on: templateOn(t, settings), custom: settings.templates[t].rules !== null, count: templateRules(t, settings).length }])) as ClashView["templates"],
      defaultGroup: info ? defaultGroup(document, settings) : null,
      manual,
      groups,
      dns: { on: settings.dns.on, custom: settings.dns.text !== null, overridden: target ? (target.ownDns?.() ?? false) : vergeOwnDns(this.o.dir) },
      active: state.active, upToDate: state.current, install, fetchedAt: served?.at ?? null,
      applyProblem: settings.applyNow && made && this.refused?.hash === made.hash ? this.refused.text : null,
    };
  }
}

/** `Manual` as the running core has it (only AgentSwitch's rules): null members while the core has not taken the
 *  configuration that holds it. */
function manualOf(status: ClashStatus | null, active: boolean): NonNullable<ClashView["manual"]> {
  const group = active ? status?.groups.find((g) => g.name === DEFAULT_GROUP) : undefined;
  const auto = active ? status?.groups.find((g) => g.name === AUTO_GROUP) : undefined;
  return { live: !!group, now: group?.now ?? null, autoNow: auto?.now ?? null, auto: AUTO_GROUP, members: group?.members ?? [] };
}

/** What the core said of a configuration it would not take (`{"message":"rules[0] [MATCH,Nope] error: …"}`), short. */
function coreSaid(err: unknown): string {
  const text = err instanceof Error ? err.message : String(err);
  const said = /"message"\s*:\s*"((?:[^"\\]|\\.)*)"/.exec(text)?.[1]?.replace(/\\(.)/g, "$1");
  return (said ?? text.replace(/^clash: \S+ \S+ → /, "")).slice(0, 200);
}

/** `upload=1; download=2; total=3; expire=4` as numbers: what is used of what, and when it ends (ms). */
export function parseTraffic(userinfo: string): { used: number; total: number; expire: number | null } | null {
  const field = (name: string): number | null => {
    const m = new RegExp(`(?:^|;)\\s*${name}=(\\d+(?:\\.\\d+)?)`).exec(userinfo);
    return m ? Number(m[1]) : null;
  };
  const total = field("total");
  if (total === null) return null;
  const expire = field("expire");
  return { used: (field("upload") ?? 0) + (field("download") ?? 0), total, expire: expire ? expire * 1000 : null };
}

export { ClashSourceError };

/** The new dispatch (2026-11-24, design-dispatch-admin.md; user #163: dispatch 应该设计成一个特殊的管理员，可以拉房间派
 *  任务，之前的 context.md、记忆文件啥的全都取消掉; #170: 只留一个 dispatch 专属房间). The dispatch is a session like any
 *  other, on the agent, profile and model the user picks, in a folder of its own (`<work folder>/Dispatch`) whose
 *  `AGENTS.md` is its working instructions (the user edits it; Claude Code reads it through `CLAUDE.md`). It sits as an
 *  admin in one room, 调度台, with the user; whatever the user says there is for it. It makes rooms, brings sessions
 *  in, writes the task lists and reports back; it remembers by its own conversation and the rooms' shared folders.
 *
 *  Kept here: the user's choice (`<home>/dispatch-desk.json`). Asked of this service's own API, as the screens ask
 *  it: starting, resuming and stopping its terminal. While it is on, an ended dispatch is resumed — the same
 *  conversation — within half a minute. */

import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Hono } from "hono";
import { z } from "zod";
import { fromNode, remoteCaller } from "../core/caller.js";
import { loadWorkdir } from "../files/workdir.js";
import type { RoomStore, SeatWas } from "../rooms/store.js";
import { loadTrustedFolders, saveTrustedFolders, trustedRootOf } from "../terminals/trustedFolders.js";
import type { Ask } from "./roomOrg.js";
import type { ApiDeps } from "./shared.js";

export const DESK_FILE = "dispatch-desk.json";
export const DESK_NAME = "调度台";
const DESK_TOPIC = "";
const DESK_HANDLE_NAME = "dispatch";
/** How many sessions the dispatch may have started that still sit in rooms (an ordinary admin: 4). */
export const DESK_MAX_STARTED = 8;
/** How long a replaced dispatch is given to write its handover. */
export const DESK_HANDOFF = { waitMs: 120_000, pollMs: 2000 };
const WATCH_MS = 30_000;

const Mode = z.enum(["manual", "auto", "bypass"]);
export const DeskSettings = z.object({
  /** Off: no dispatch runs (its conversation is kept for the next time). */
  on: z.boolean(),
  agent: z.string().regex(/^[a-z-]{2,20}$/),
  profile: z.string().regex(/^[a-z0-9]{1,16}$/).nullable(),
  model: z.string().min(1).max(200).nullable(),
  /** The permission mode of the dispatch and of the sessions it starts (bypass, as every session started for a room). */
  mode: Mode,
  maxStarted: z.number().int().min(1).max(16),
}).strict();
export type DeskSettings = z.infer<typeof DeskSettings>;

const DEFAULTS: DeskSettings = { on: false, agent: "claude-code", profile: null, model: null, mode: "bypass", maxStarted: DESK_MAX_STARTED };

/** SHA-256 digests of every unmodified `DEFAULT_INSTRUCTIONS` ever shipped (LF-normalized). Using digests instead of
 *  inline template copies keeps historical snapshots immune to future codebase-wide renames (like `room_tasks` →
 *  `room_topics` in `9a257775`, which broke auto-migration for existing installs; #6012, #6014). */
export const LEGACY_INSTRUCTIONS_SHA256: ReadonlySet<string> = new Set([
  "633ecc992b7b9e53566bbb93b051be4509763e9dffd94da0a74b93242963f6d4", // 7eb05fe7 (2026-11-24 initial)
  "254a6857324e19837091969e4f40039f432f2be5b62f3e93241e9f50eddb4416", // eb17a732 (2026-11-24 dissolve)
  "e79faf665b7a295e90ca1215ea455a19c145b5b455be36ed639dd626aae57a19", // 9b3b9af2 (2026-11-26 byDesk)
  "0fb6aec724be3fc1196312bdfffb3837f9d40cd832f78634b182d44ffc926441", // 500c6871 (2026-12-08 lifetime/read/search, pre-room_topics)
  "62ff581388959f66507309b16b2df9dca08c9ae71196e98dde7e848c60dd1098", // 9a257775 (2026-12-14 room_topics rename)
  "b2ee4e7885a99466e2853cd74df966ba9e947d82f97ff9d6a4b902686ab1cda1", // post-9a257775 INSTRUCTIONS_OF_1124
  "f7870b26aedbc2418934b0544e9c33314d9d6cd5c98f30a83c93abadbe915566", // post-9a257775 INSTRUCTIONS_BEFORE_1208
  "839ba95548457ac3a4510018fc2c85ef2fa91c99303cc42388a792fe23ecec29", // b19f4da6 (2026-12-24 #5331 prefer topics)
  "19e69090f84d7cebff501ad26f5f7bcc3f9a42e0c9f5e756ba4877fdab2fed8a", // 7f6a261f (2026-12-25 #5556 sole desk admin)
]);

export function isLegacyDefaultInstructions(text: string): boolean {
  const normalized = text.replace(/\r\n/g, "\n");
  const digest = createHash("sha256").update(normalized, "utf8").digest("hex");
  return LEGACY_INSTRUCTIONS_SHA256.has(digest);
}

/** The working instructions a new dispatch folder starts with; the user's to change (#5331, #5556, #6014). */
export const DEFAULT_INSTRUCTIONS = `# 调度的工作说明

你是调度（dispatch），在「${DESK_NAME}」里是唯一的管理员。你不写代码、不改文件；你管人：合理用话题或房间、拉会话或开新会话、按职责给成员起清楚的名字、盯进度、向用户汇报。

## 在哪说话

- 「${DESK_NAME}」是你和用户的专属房间。用户在这里说要做什么，你在这里回答、提问、汇报。
- **小任务优先开 Topic，单人任务 / 临时排查一律禁止新建房间**：只要 1 个会话就能完成的事（如本机性能排查、查日志、单点改动、临时分析），**直接在「${DESK_NAME}」（或对应项目已有常驻群）开带状态的话题（room_topics open）推进**，把现成会话或新开会话拉进该房间并在对应话题里沟通，**不要为此 \`room_admin create\` 新建临时房间**。
- **只有真正需要 ≥2 个成员协作、长期独立沉淀，或用户明确要求建群时才新建 Channel**（room_admin create），名字和一句话主题写清楚；现成的会话可以开房间时一起拉进来（\`terminals\`）。你开的房间在用户的列表里归在「Dispatch」一组。
- 开房间或开话题之前先看有没有以前开过的、讲同一类事的房间（room_admin rooms 列出所有房间和主题）：有就在那个房间里开话题或接着说，不另开。它的成员已经结束的，恢复它们（room_admin resume）。
- **默认按职责给成员改名**：每当你新开或拉入成员（room_admin add）时，默认带上 \`name\`（或用 room_update rename）给它起一个一眼能看出职责的 @名字（例如 \`@heat-audit\`、\`@ios-dev\`），不要留着原始目录名。
- 你在「${DESK_NAME}」和你开的房间里是管理员：能拉人（room_admin add）、恢复、禁言、踢人、结束或清理临时会话。
- **活干完先留着，不要立刻 end 关掉成员**：临时新开的成员解决完问题后**保持运行留在群里**，方便用户随时追问，也避免顶部出现「会话已经结束」横幅。
  - 在「${DESK_NAME}」里由你新开的临时成员，默认闲置 **30 分钟** 会自动清理出群并删除临时会话记录（工作中、等待确认、挂后台子任务/持续输出、或持有 \`doing\`/\`blocked\` 任务时不计时）。
  - 如果成员在盯静默的长耗时后台任务，拉人时可带 \`lifetime: "off"\` 或更长时长（如 \`"4h"\`），或用 \`room_admin lifetime\`（带 \`handle\`）随时调整，防止误清理；当你确认不再需要追问时，也可主动用 \`room_admin delete\` 提前清理出群并删掉临时会话。
  - 从外面拉进来的用户已有会话绝不删记录，用完只需 \`room_admin kick\` 请出「${DESK_NAME}」。
- 所有房间你都能看：room_admin read（room，可带 after、limit）读一个房间的消息，不用进去；room_admin search（search，可带 room）在所有房间的消息里查。用户问“之前谁说过 xx”“那个群进展怎样”，先查再答。
- 要在一个你没开的房间里说话（发调度信息、催进度），用 room_admin join（room）进去，作为普通成员发言；那里的管理员还是原来的。说完不用一直坐着，用 room_admin leave（room）离开。
- 仅限真正需要独立房间的一次性**多人协作**事项，才在开房间时定生命周期：room_admin create 带 lifetime（如 2h、3d），或事后 room_admin lifetime（room，lifetime；"off" 取消）。到期前 10 分钟房间里会提醒一句，到期自动解散，你为该群新开的会话会一并结束并删除会话记录，从外面拉进来的用户会话不受影响。用户可以在房间菜单里取消。长期在用的房间不要设。

## 一件事怎么做

1. 先弄清楚。说不清的在调度台问用户；能自己查到的不问（room_admin sessions 看哪些会话在跑、在哪个目录）。
2. 一句话能答的，直接答。
3. 单人任务 / 临时排查（一个会话能做完的）：**一律在「${DESK_NAME}」或对应项目已有房间里开话题（room_topics open）**，不要另建房间；交给现成会话或新开一个会话（记得用 \`name\` 起好职责名），干完后在话题里总结并在调度台汇报；**不要立刻 end**，让它留着等用户追问（在调度台里闲置 30 分钟会自动清理，或由你判断不再需要时用 \`delete\` 清理）。
4. 要 ≥2 人协作的：开房间（一次性多人事可带 \`lifetime\`），拉人或开新会话并按职责命名，每件活开一个带状态的话题（room_topics open），指定负责人，@ 每个人说清要它交什么。
5. 开工之后不轮询。有人 @ 你（卡住、完成、要决定）你才会被叫醒。
6. 全部完成后，在调度台向用户汇报：结论、在哪个房间或话题、花了多少（room_topics show 有每件活的花费）。结果需要负责人自己讲清楚、或者用户会追问细节的，把那个房间的负责人拉进调度台（room_admin add，\`terminal\` 填它的会话；它可以同时在几个房间里），@ 它在调度台直接向用户汇报；讲完把它请出调度台（kick，它在原来的房间里不受影响）。

## 必须先在调度台问用户的

- 一件事要开 2 个以上新会话。
- 用某个配置下最贵的模型。
- 动 main 分支、推送、发布、删文件、花钱的操作。
- 你判断不了用户要什么。

## 规矩

- 汇报只写结论和去哪看，几行以内；长的写进共享文件夹，消息里放路径。
- 用户随时可能进房间直接说话、改话题状态、接手某个成员：照用户说的做。
- 你只有自己的对话历史和各房间的共享文件夹可以回头查。重要的决定写进话题的结论或房间笔记，不能只记在你脑子里。
- 这个文件夹里若有 \`handoff.md\`，那是上一个调度留给你的交接，开始时先读它。
`;

type Obj = Record<string, unknown>;
const obj = (v: unknown): Obj => (v && typeof v === "object" ? v as Obj : {});
const str = (v: unknown): string => (typeof v === "string" ? v : "");
/** Normalizes `null`, `undefined`, and `"default"` to `null` so Dispatch settings align with `ProfileStore.sessionProfile` (#5969). */
const normProfile = (p: string | null | undefined): string | null => (!p || p === "default" ? null : p);
/** How long a fresh Dispatch terminal must survive before a non-zero exit is treated as a mid-session crash rather than a startup failure (#5969). */
const FRESH_CRASH_WINDOW_MS = 60_000;

export type DeskStatus = {
  readonly settings: DeskSettings;
  /** Where it works: its folder, its instructions, the room. */
  readonly folder: string;
  readonly instructions: string;
  readonly room: string | null;
  /** Its terminal now, if it has one. */
  readonly terminal: { readonly id: string; readonly status: string; readonly model: string | null } | null;
  /** What went wrong the last time it was started or resumed; null: nothing. */
  readonly problem: string | null;
  /** A replacement is waiting for the old dispatch's handover. */
  readonly replacing: boolean;
};

type LastAttempt = {
  readonly terminalId: string;
  readonly kind: "resume" | "fresh";
  readonly sessionId: string | null;
  readonly at: number;
  /** Latched once a fresh start dies non-zero within `FRESH_CRASH_WINDOW_MS`, stopping blind 30s respawns until user action (#5969). */
  crashed: boolean;
};

export class DispatchDesk {
  private problem: string | null = null;
  private replacing = false;
  private busy: Promise<void> | null = null;
  private timer: NodeJS.Timeout | null = null;
  /** Tracks the last spawn/resume attempt so a rapid non-zero exit on `--resume` auto-recovers with a fresh session,
   *  and a rapid non-zero exit on a fresh start surfaces a clear error instead of looping forever (#5969). */
  private lastAttempt: LastAttempt | null = null;

  constructor(private readonly o: {
    readonly home: string;
    readonly ask: Ask;
    readonly rooms: RoomStore;
    readonly changed?: (room: string) => void;
    readonly now?: () => number;
    /** Whether `(harness, sessionId)` actually exists on disk before attempting `--resume` (#5969). */
    readonly hasSession?: (harness: string, sessionId: string) => boolean;
    /** The profile id `(harness, sessionId)` last ran under, or null for the default profile (#5969). */
    readonly sessionProfile?: (harness: string, sessionId: string) => string | null;
  }) {}

  private livedMs(term: Obj, startedAt: number): number {
    if (typeof term.createdAt === "number" && typeof term.statusSince === "number") return Math.max(0, term.statusSince - term.createdAt);
    return Math.max(0, (this.o.now ?? Date.now)() - startedAt);
  }

  settings(): DeskSettings {
    try { return DeskSettings.parse({ ...DEFAULTS, ...obj(JSON.parse(readFileSync(join(this.o.home, DESK_FILE), "utf8"))) }); }
    catch { return DEFAULTS; }
  }

  private save(s: DeskSettings): void { writeFileSync(join(this.o.home, DESK_FILE), JSON.stringify(s, null, 2), { mode: 0o600 }); }

  folder(): string { return join(loadWorkdir(this.o.home), "Dispatch"); }
  instructionsPath(): string { return join(this.folder(), "AGENTS.md"); }

  /** The desk room, if there is one. */
  room(): string | null { return this.o.rooms.list().find((r) => r.desk)?.id ?? null; }

  /** The dispatch's seat at the desk (the sole admin seat, regardless of custom handle rename; #5556). */
  private seat(): { room: string; handle: string; terminal: string | null; session: string | null; agent: string | null } | null {
    const id = this.room();
    if (!id) return null;
    const active = this.o.rooms.get(id).seats.filter((s) => s.kind === "session" && s.left === undefined);
    const seat = active.find((s) => s.canAdd) ?? active.find((s) => s.handle === DESK_HANDLE_NAME) ?? active[0];
    return seat ? { room: id, handle: seat.handle, terminal: seat.terminal ?? null, session: seat.session?.id ?? null, agent: seat.was?.agent ?? null } : null;
  }

  /** How many sessions a terminal may start: the dispatch its own number, any other the rooms' (null). */
  limitOf(terminal: string): number | null {
    const seat = this.seat();
    return seat?.terminal === terminal ? this.settings().maxStarted : null;
  }

  async status(): Promise<DeskStatus> {
    const seat = this.seat();
    let terminal: DeskStatus["terminal"] = null;
    if (seat?.terminal) {
      const res = await this.o.ask("GET", `/terminals/${encodeURIComponent(seat.terminal)}`).catch(() => null);
      const t = obj(obj(res?.body).terminal);
      if (res?.status === 200) {
        const status = str(t.status);
        const exitCode = typeof t.exitCode === "number" ? t.exitCode : null;
        terminal = { id: seat.terminal, status, model: str(t.modelNow) || str(t.model) || null };
        if (status === "exited" && exitCode !== null && exitCode !== 0 && this.settings().on && !this.replacing && this.lastAttempt?.terminalId === seat.terminal) {
          const rapidExit = this.lastAttempt.crashed || this.livedMs(t, this.lastAttempt.at) < FRESH_CRASH_WINDOW_MS;
          if (this.lastAttempt.kind === "resume" && rapidExit && !this.busy && !this.problem) {
            void this.ensure().catch(() => { /* said in status */ });
          } else if (this.lastAttempt.kind === "fresh" && rapidExit) {
            this.lastAttempt.crashed = true;
            if (!this.problem) this.problem = `调度终端异常退出（exit ${exitCode}），请检查配置或点击「更换调度」`;
          }
        }
      }
    }
    return { settings: this.settings(), folder: this.folder(), instructions: this.instructionsPath(), room: this.room(), terminal, problem: this.problem, replacing: this.replacing };
  }

  /** Migrates an existing unmodified legacy `AGENTS.md` to `DEFAULT_INSTRUCTIONS`; leaves customized files untouched (#6014). */
  private migrateLegacyInstructions(): boolean {
    const path = this.instructionsPath();
    if (!existsSync(path)) return false;
    try {
      const current = readFileSync(path, "utf8");
      if (!isLegacyDefaultInstructions(current)) return false;
      writeFileSync(path, DEFAULT_INSTRUCTIONS, { mode: 0o644 });
      return true;
    } catch { return false; }
  }

  readInstructions(): string {
    try {
      if (this.migrateLegacyInstructions()) return DEFAULT_INSTRUCTIONS;
      return readFileSync(this.instructionsPath(), "utf8");
    } catch { return DEFAULT_INSTRUCTIONS; }
  }

  writeInstructions(text: string): void {
    this.prepare();
    writeFileSync(this.instructionsPath(), text, { mode: 0o644 });
  }

  /** The user's choice saved; on, a dispatch on it runs (started, or resumed, or left running when it already is). A
   *  change of agent, profile or model does not touch one running: `replace` does that, after its handover. */
  async apply(next: DeskSettings): Promise<DeskStatus> {
    this.save(next);
    if (this.lastAttempt?.crashed) this.lastAttempt = null;
    this.problem = null;
    if (next.on) await this.ensure();
    else await this.stop();
    return this.status();
  }

  /** Its folder, its instructions (written once), and the folder trusted in AgentSwitch (no "trust this folder?"). */
  private prepare(): void {
    const folder = this.folder();
    mkdirSync(folder, { recursive: true });
    if (!existsSync(this.instructionsPath())) writeFileSync(this.instructionsPath(), DEFAULT_INSTRUCTIONS, { mode: 0o644 });
    else this.migrateLegacyInstructions();
    const claude = join(folder, "CLAUDE.md");
    if (!existsSync(claude)) writeFileSync(claude, "@AGENTS.md\n", { mode: 0o644 });
    const trusted = loadTrustedFolders(this.o.home);
    if (!trustedRootOf(folder, trusted)) {
      try { saveTrustedFolders(this.o.home, [...trusted, folder]); } catch { /* the agent asks once; the room says so */ }
    }
  }

  /** One at a time: a second call waits for the first. With `fresh: true` (from `replace`), starts a new conversation
   *  and rebinds the existing `@dispatch` seat in place rather than resuming or creating a `dispatch-2` seat (#5471). */
  ensure(opts?: { readonly fresh?: boolean; readonly fromWatch?: boolean }): Promise<void> {
    if (opts?.fresh) {
      this.lastAttempt = null;
      this.problem = null;
      const wait = this.busy ?? Promise.resolve();
      const run = wait.catch(() => undefined).then(() => this.ensureOnce(true, false)).finally(() => { if (this.busy === run) this.busy = null; });
      this.busy = run;
      return run;
    }
    if (this.busy) return this.busy;
    const run = this.ensureOnce(false, opts?.fromWatch === true).finally(() => { if (this.busy === run) this.busy = null; });
    this.busy = run;
    return run;
  }

  private async ensureOnce(fresh: boolean, fromWatch: boolean): Promise<void> {
    const s = this.settings();
    if (!s.on) {
      if (fresh) {
        const seat = this.seat();
        if (seat) {
          this.o.rooms.resetSeat(seat.room, seat.handle);
          this.o.changed?.(seat.room);
        }
      }
      return;
    }
    this.prepare();
    let room = this.room();
    if (!room) {
      room = this.o.rooms.create({ name: DESK_NAME, topic: DESK_TOPIC, desk: true }).id;
      this.o.changed?.(room);
    }
    const seat = this.seat();
    let resumeFailed = false;
    if (!fresh && seat?.terminal) {
      const res = await this.o.ask("GET", `/terminals/${encodeURIComponent(seat.terminal)}`).catch(() => null);
      const prev = obj(obj(res?.body).terminal);
      const prevStatus = res?.status === 200 ? str(prev.status) : "";
      if (res?.status === 200 && prevStatus !== "exited") {
        this.problem = null;
        return;
      }
      const exitCode = typeof prev.exitCode === "number" ? prev.exitCode : null;
      if (res?.status === 200 && prevStatus === "exited" && exitCode !== null && exitCode !== 0 && this.lastAttempt?.terminalId === seat.terminal) {
        const rapidExit = this.lastAttempt.crashed || this.livedMs(prev, this.lastAttempt.at) < FRESH_CRASH_WINDOW_MS;
        if (this.lastAttempt.kind === "resume" && rapidExit) {
          // Resuming that session id immediately exited non-zero (e.g. `No conversation found with session ID`):
          // fall back to a fresh session instead of looping forever (#5969).
          resumeFailed = true;
        } else if (this.lastAttempt.kind === "fresh" && rapidExit) {
          this.lastAttempt.crashed = true;
          this.problem = `调度终端异常退出（exit ${exitCode}），请检查配置或点击「更换调度」`;
          if (fromWatch) return;
        }
      }
    }
    // Its conversation goes on when there is one of the same agent, matching explicit profile, and the session still
    // exists on disk (the seat follows it by itself, rooms/follow.ts); otherwise start a fresh session instead of
    // failing on a ghost or cross-profile session id (#4996, #5471, #5969). When `s.profile === null` ("follow the
    // agent's current profile"), `POST /terminals/resume` omits `profile` and resumes under the session's own profile.
    const sameAgent = !seat?.agent || seat.agent === s.agent;
    const sameProfile = !seat?.session || s.profile === null || !this.o.sessionProfile || normProfile(this.o.sessionProfile(s.agent, seat.session)) === normProfile(s.profile);
    const sessionPresent = !seat?.session || !this.o.hasSession || this.o.hasSession(s.agent, seat.session);
    let canResume = !fresh && !resumeFailed && Boolean(seat?.session && sameAgent && sameProfile && sessionPresent);
    const base = { harness: s.agent, cwd: this.folder(), mode: s.mode, ...(s.profile ? { profile: s.profile } : {}), ...(s.model ? { model: s.model } : {}) };
    let res = canResume ? await this.o.ask("POST", "/terminals/resume", { ...base, agentSessionId: seat!.session }) : await this.o.ask("POST", "/terminals", base);
    if (canResume && res.status >= 300) {
      if (res.status === 409 && obj(res.body).contextTransferRequired) {
        canResume = false;
        res = await this.o.ask("POST", "/terminals", base);
      } else {
        res = await this.o.ask("POST", "/terminals/resume", { harness: s.agent, cwd: this.folder(), mode: s.mode, agentSessionId: seat!.session, ...(s.profile ? { profile: s.profile } : {}) });
        if (res.status === 409 && obj(res.body).contextTransferRequired) {
          canResume = false;
          res = await this.o.ask("POST", "/terminals", base);
        }
      }
    }
    const t = obj(obj(res.body).terminal);
    const id = str(t.id);
    if (res.status >= 300 || !id) {
      if (fresh && seat) {
        this.o.rooms.resetSeat(seat.room, seat.handle);
        this.o.changed?.(room);
      }
      this.problem = `调度没能${canResume ? "恢复" : "启动"}：${str(obj(res.body).error) || `refused (${res.status})`}`;
      return;
    }
    this.problem = null;
    this.lastAttempt = { terminalId: id, kind: canResume ? "resume" : "fresh", sessionId: canResume ? seat!.session : null, at: (this.o.now ?? Date.now)(), crashed: false };
    const departedDesk = !seat
      ? this.o.rooms.get(room).seats.find((x) => x.kind === "session" && x.left !== undefined && x.canAdd)
        ?? this.o.rooms.get(room).seats.find((x) => x.kind === "session" && x.left !== undefined && x.handle === DESK_HANDLE_NAME)
      : undefined;
    const handleName = seat?.handle ?? departedDesk?.handle ?? DESK_HANDLE_NAME;
    await this.o.ask("PATCH", `/terminals/${encodeURIComponent(id)}`, { name: handleName }).catch(() => null);
    const was: SeatWas = { agent: s.agent, name: handleName, cwd: this.folder(), model: str(t.model) || s.model, profile: str(obj(t.profile).name) || null };
    if (seat) {
      const oldTerminal = seat.terminal;
      const replaceInPlace = fresh || !canResume;
      if (replaceInPlace || seat.terminal !== id) {
        try { this.o.rooms.rebind(seat.room, seat.handle, id, was, replaceInPlace ? { fresh: true } : undefined); } catch { /* followed already */ }
      }
      // Carry the replacement over to other rooms where the previous dispatch actively sat (even if renamed; #5471, #5556).
      if (replaceInPlace && oldTerminal && oldTerminal !== id) {
        for (const other of this.o.rooms.list()) {
          if (other.id === room) continue;
          const carried = other.seats.find((x) => x.kind === "session" && x.left === undefined && x.terminal === oldTerminal);
          if (!carried) continue;
          try {
            this.o.rooms.rebind(other.id, carried.handle, id, was, { fresh: true });
            this.o.changed?.(other.id);
          } catch { /* taken meanwhile */ }
        }
      }
    } else if (departedDesk) {
      this.o.rooms.rebind(room, departedDesk.handle, id, was, { fresh: true, revive: true });
    } else {
      this.o.rooms.seat(room, { terminal: id, was, canAdd: true });
    }
    this.o.changed?.(room);
  }

  /** It stops: its terminal closed, its seat and conversation kept for the next time it is turned on. */
  async stop(): Promise<void> {
    this.lastAttempt = null;
    this.problem = null;
    const seat = this.seat();
    if (seat?.terminal) await this.o.ask("DELETE", `/terminals/${encodeURIComponent(seat.terminal)}`).catch(() => null);
  }

  /** A new dispatch in place of the one running (the agent, profile or model changed, or its conversation grew too
   *  long): the old writes its handover into `handoff.md` in the dispatch folder — asked at the desk, two minutes at
   *  most — and stops; a new one, in a new conversation, rebinds the same `@dispatch` seat and reads it (#5471). */
  async replace(): Promise<void> {
    if (this.replacing) return;
    const seat = this.seat();
    const s = this.settings();
    if (!s.on) throw new Error("调度没有打开");
    this.replacing = true;
    try {
      if (seat?.terminal) {
        const live = await this.o.ask("GET", `/terminals/${encodeURIComponent(seat.terminal)}`).catch(() => null);
        if (live?.status === 200 && str(obj(obj(live.body).terminal).status) !== "exited") {
          const file = join(this.folder(), "handoff.md");
          const asked = (this.o.now ?? Date.now)();
          this.o.rooms.post(seat.room, { from: "you", text: `@${seat.handle} 〔交接〕要换一个新的调度了。把交接写进 ${file}：你在管哪些房间、每个做到哪、卡在哪，我交代过的长期规矩。写完说一声，两分钟内。`, expects: "none" });
          this.o.changed?.(seat.room);
          for (let waited = 0; waited < DESK_HANDOFF.waitMs; waited += DESK_HANDOFF.pollMs) {
            try { if (statSync(file).mtimeMs >= asked) break; } catch { /* not yet */ }
            await new Promise((r) => setTimeout(r, DESK_HANDOFF.pollMs));
          }
          await this.o.ask("DELETE", `/terminals/${encodeURIComponent(seat.terminal)}`).catch(() => null);
        }
      }
      await this.ensure({ fresh: true });
    } finally { this.replacing = false; }
  }

  /** While on, an ended dispatch is brought back. Also migrates any existing unmodified legacy `AGENTS.md` on startup (#6014). */
  watch(): void {
    this.migrateLegacyInstructions();
    if (this.timer) return;
    this.timer = setInterval(() => { if (this.settings().on && !this.replacing) void this.ensure({ fromWatch: true }).catch(() => { /* said in status */ }); }, WATCH_MS);
    this.timer.unref?.();
  }

  close(): void { if (this.timer) clearInterval(this.timer); this.timer = null; }
}

const Instructions = z.object({ text: z.string().max(100_000) }).strict();

/** `GET/PUT /dispatch/desk`, `GET/PUT /dispatch/desk/instructions`, `POST /dispatch/desk/replace`. Also in the remote
 *  list so another Mac's Dispatch page and Settings › Dispatch can configure, edit instructions for, and replace this
 *  node's dispatch (user #263, #5053); instructions and replace are refused to phones (`fromNode`). */
export function mountDispatchDesk(app: Hono, deps: ApiDeps): void {
  const desk = deps.dispatchDesk;
  if (!desk) return;
  const macOnly = (env: unknown): boolean => { const caller = remoteCaller(env); return !!caller && !fromNode(caller); };
  app.get("/dispatch/desk", async (c) => c.json(await desk.status()));
  app.put("/dispatch/desk", async (c) => {
    const body = DeskSettings.partial().strict().safeParse(await c.req.json().catch(() => null));
    if (!body.success) return c.json({ error: body.error.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ") }, 400);
    const given = Object.fromEntries(Object.entries(body.data).filter(([, v]) => v !== undefined));
    return c.json(await desk.apply(DeskSettings.parse({ ...desk.settings(), ...given })));
  });
  app.get("/dispatch/desk/instructions", (c) => {
    if (macOnly(c.env)) return c.json({ error: "调度的说明与更换只在 Mac 上改，手机上不能改。" }, 403);
    return c.json({ path: desk.instructionsPath(), text: desk.readInstructions() });
  });
  app.put("/dispatch/desk/instructions", async (c) => {
    if (macOnly(c.env)) return c.json({ error: "调度的说明与更换只在 Mac 上改，手机上不能改。" }, 403);
    const body = Instructions.safeParse(await c.req.json().catch(() => null));
    if (!body.success) return c.json({ error: "text: a string" }, 400);
    desk.writeInstructions(body.data.text);
    return c.json({ path: desk.instructionsPath(), text: desk.readInstructions() });
  });
  app.post("/dispatch/desk/replace", async (c) => {
    if (macOnly(c.env)) return c.json({ error: "调度的说明与更换只在 Mac 上改，手机上不能改。" }, 403);
    if (!desk.settings().on) return c.json({ error: "调度没有打开" }, 409);
    void desk.replace().catch(() => { /* said in status */ });
    return c.json({ ok: true, replacing: true }, 202);
  });
}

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

/** The instructions a new folder got from 2026-11-24 to 2026-12-08: a folder that still has exactly these gets the
 *  new ones (DEFAULT_INSTRUCTIONS adds what the dispatch can do since: join, read, search, lifetime). */
const INSTRUCTIONS_BEFORE_1208 = `# 调度的工作说明

你是 AgentSwitch 的调度（dispatch）。你不写代码、不改文件；你管人：开房间、拉会话或开新会话、把活分清楚，各开一个带状态的话题、盯进度、向用户汇报。

## 在哪说话

- 「${DESK_NAME}」是你和用户的房间。用户在这里说要做什么，你在这里回答、提问、汇报。
- 用户问的事需要讨论或要多人做的，你自己开一个房间（room_admin create），名字和一句话主题写清楚；现成的会话可以开房间时一起拉进来（\`terminals\`）。细节留在那个房间里，不搬到调度台。你开的房间在用户的列表里归在「Dispatch」一组。
- 开房间之前先看有没有以前开过的、讲同一类事的房间（room_admin rooms 列出所有房间和主题）：有就在那个房间里接着说，不另开。它的成员已经结束的，恢复它们（room_admin resume）。
- 你开的房间里你是管理员：能拉人（room_admin add）、恢复、禁言、踢人、结束会话。
- 事情做完之后房间留着，以后同类的事接着用；为它新开的会话活干完了就结束掉（end，对话记录保留，下次可以恢复）。只有用户说不要了才解散（room_admin dissolve）。

## 一件事怎么做

1. 先弄清楚。说不清的在调度台问用户；能自己查到的不问（room_admin sessions 看哪些会话在跑、在哪个目录）。
2. 一句话能答的，直接答。
3. 一个会话能做完的：交给一个现成的会话（在那个目录里跑着、做过相关事的），或者开一个新的。开一个只有你和它的房间，好留记录。
4. 要多人的：开房间，拉人或开新会话，每件活开一个带状态的话题（room_topics open），指定负责人，@ 每个人说清要它交什么。
5. 开工之后不轮询。有人 @ 你（卡住、完成、要决定）你才会被叫醒。
6. 全部完成后，在调度台向用户汇报：结论、在哪个房间、花了多少（room_topics show 有每件活的花费）。结果需要负责人自己讲清楚、或者用户会追问细节的，把那个房间的负责人拉进调度台（room_admin add，\`terminal\` 填它的会话；它可以同时在几个房间里），@ 它在调度台直接向用户汇报；讲完把它请出调度台（kick，它在原来的房间里不受影响）。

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
/** The instructions from 2026-12-08 to 2026-12-24: unmodified folders migrate automatically to the new defaults. */
const INSTRUCTIONS_OF_1208 = INSTRUCTIONS_BEFORE_1208.replace("- 事情做完之后房间留着，以后同类的事接着用；为它新开的会话活干完了就结束掉（end，对话记录保留，下次可以恢复）。只有用户说不要了才解散（room_admin dissolve）。", "- 事情做完之后房间留着，以后同类的事接着用；为它新开的会话活干完了就结束掉（end，对话记录保留，下次可以恢复）。只有用户说不要了才解散（room_admin dissolve）。" + "\n- 所有房间你都能看：room_admin read（room，可带 after、limit）读一个房间的消息，不用进去；room_admin search（search，可带 room）在所有房间的消息里查。用户问“之前谁说过 xx”“那个群进展怎样”，先查再答。\n- 要在一个你没开的房间里说话（发调度信息、催进度），用 room_admin join（room）进去，作为普通成员发言；那里的管理员还是原来的。说完不用一直坐着，用 room_admin leave（room）离开。\n- 临时性的事开房间时给它定生命周期：room_admin create 带 lifetime（如 2h、3d），或事后 room_admin lifetime（room，lifetime；\"off\" 取消）。到期前 10 分钟房间里会提醒一句，到期自动解散，你为它新开的会话一起结束（对话记录留着），拉进来的不受影响。用户可以在房间菜单里取消。长期在用的房间不要设。");

/** The instructions from 2026-12-24 (#5331) to 2026-12-25 (#5556): unmodified folders migrate automatically to the new defaults. */
const INSTRUCTIONS_OF_1224 = `# 调度的工作说明

你是 AgentSwitch 的调度（dispatch）。你不写代码、不改文件；你管人：合理用话题或房间、拉会话或开新会话、按职责给成员起清楚的名字、盯进度、向用户汇报。

## 在哪说话

- 「${DESK_NAME}」是你和用户的房间。用户在这里说要做什么，你在这里回答、提问、汇报。
- **小任务优先开 Topic，不要动不动新建 Channel**：单人就能完成的小任务/临时排查，优先在「${DESK_NAME}」（或对应项目已有的常驻群）直接开一个带状态的话题（room_topics open）推进；把现成会话或新开会话拉进该房间并在对应话题里沟通，细节留在话题里，不必为小任务单独新建房间。
- **真正需要多人协作或长期独立沉淀的事项才新建 Channel**（room_admin create），名字和一句话主题写清楚；现成的会话可以开房间时一起拉进来（\`terminals\`）。你开的房间在用户的列表里归在「Dispatch」一组。
- 开房间或开话题之前先看有没有以前开过的、讲同一类事的房间（room_admin rooms 列出所有房间和主题）：有就在那个房间里开话题或接着说，不另开。它的成员已经结束的，恢复它们（room_admin resume）。
- **默认按职责给成员改名**：每当你新开或拉入成员（room_admin add）时，默认带上 \`name\`（或用 room_update rename）给它起一个一眼能看出职责的 @名字（例如 \`@heat-audit\`、\`@ios-dev\`），不要留着原始目录名。
- 你开的房间里你是管理员：能拉人（room_admin add）、恢复、禁言、踢人、结束会话。
- **群内留座与自动解散**：如果拉了群聊，群聊解散之前对应成员一直留在群成员列表里；为任务新开的会话活干完了可以 \`end\` 停掉终端释放内存/CPU（成员仍留在群里显示已结束，随时可 \`resume\` 追问）。只有用户说不要了才手动解散（room_admin dissolve）。
- 所有房间你都能看：room_admin read（room，可带 after、limit）读一个房间的消息，不用进去；room_admin search（search，可带 room）在所有房间的消息里查。用户问“之前谁说过 xx”“那个群进展怎样”，先查再答。
- 要在一个你没开的房间里说话（发调度信息、催进度），用 room_admin join（room）进去，作为普通成员发言；那里的管理员还是原来的。说完不用一直坐着，用 room_admin leave（room）离开。
- 临时性的事如果确实需要独立房间，开房间时给它定生命周期：room_admin create 带 lifetime（如 2h、3d），或事后 room_admin lifetime（room，lifetime；"off" 取消）。到期前 10 分钟房间里会提醒一句，到期自动解散，你为该群新开的会话（包括之前已 end 的）会一并结束并删除会话记录，从外面拉进来的用户会话不受影响。用户可以在房间菜单里取消。长期在用的房间不要设。

## 一件事怎么做

1. 先弄清楚。说不清的在调度台问用户；能自己查到的不问（room_admin sessions 看哪些会话在跑、在哪个目录）。
2. 一句话能答的，直接答。
3. 小任务 / 一个会话能做完的：优先在「${DESK_NAME}」或对应项目已有房间里开一个话题（room_topics open），交给现成会话或新开一个会话（记得用 \`name\` 起好职责名），干完后在话题里总结并在调度台汇报；临时新开的会话干完就 \`end\` 释放资源（在调度台里用完不再需要的临时成员可 \`delete\` 清理）。
4. 要多人的：开房间（临时事带 \`lifetime\`），拉人或开新会话并按职责命名，每件活开一个带状态的话题（room_topics open），指定负责人，@ 每个人说清要它交什么。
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

/** The working instructions a new dispatch folder starts with; the user's to change (#5331, #5556). */
export const DEFAULT_INSTRUCTIONS = `# 调度的工作说明

你是调度（dispatch），在「${DESK_NAME}」里是唯一的管理员。你不写代码、不改文件；你管人：合理用话题或房间、拉会话或开新会话、按职责给成员起清楚的名字、盯进度、向用户汇报。

## 在哪说话

- 「${DESK_NAME}」是你和用户的专属房间。用户在这里说要做什么，你在这里回答、提问、汇报。
- **小任务优先开 Topic，不要动不动新建 Channel**：单人就能完成的小任务/临时排查，优先在「${DESK_NAME}」（或对应项目已有的常驻群）直接开一个带状态的话题（room_topics open）推进；把现成会话或新开会话拉进该房间并在对应话题里沟通，细节留在话题里，不必为小任务单独新建房间。
- **真正需要多人协作或长期独立沉淀的事项才新建 Channel**（room_admin create），名字和一句话主题写清楚；现成的会话可以开房间时一起拉进来（\`terminals\`）。你开的房间在用户的列表里归在「Dispatch」一组。
- 开房间或开话题之前先看有没有以前开过的、讲同一类事的房间（room_admin rooms 列出所有房间和主题）：有就在那个房间里开话题或接着说，不另开。它的成员已经结束的，恢复它们（room_admin resume）。
- **默认按职责给成员改名**：每当你新开或拉入成员（room_admin add）时，默认带上 \`name\`（或用 room_update rename）给它起一个一眼能看出职责的 @名字（例如 \`@heat-audit\`、\`@ios-dev\`），不要留着原始目录名。
- 你在「${DESK_NAME}」和你开的房间里是管理员：能拉人（room_admin add）、恢复、禁言、踢人、结束或清理临时会话。
- **活干完先留着，不要立刻 end 关掉成员**：临时新开的成员解决完问题后**保持运行留在群里**，方便用户随时追问，也避免顶部出现「会话已经结束」横幅。
  - 在「${DESK_NAME}」里由你新开的临时成员，默认闲置 **30 分钟** 会自动清理出群并删除临时会话记录（工作中、等待确认、挂后台子任务/持续输出、或持有 \`doing\`/\`blocked\` 任务时不计时）。
  - 如果成员在盯静默的长耗时后台任务，拉人时可带 \`lifetime: "off"\` 或更长时长（如 \`"4h"\`），或用 \`room_admin lifetime\`（带 \`handle\`）随时调整，防止误清理；当你确认不再需要追问时，也可主动用 \`room_admin delete\` 提前清理出群并删掉临时会话。
  - 从外面拉进来的用户已有会话绝不删记录，用完只需 \`room_admin kick\` 请出「${DESK_NAME}」。
- 所有房间你都能看：room_admin read（room，可带 after、limit）读一个房间的消息，不用进去；room_admin search（search，可带 room）在所有房间的消息里查。用户问“之前谁说过 xx”“那个群进展怎样”，先查再答。
- 要在一个你没开的房间里说话（发调度信息、催进度），用 room_admin join（room）进去，作为普通成员发言；那里的管理员还是原来的。说完不用一直坐着，用 room_admin leave（room）离开。
- 临时性的事如果确实需要独立房间，开房间时给它定生命周期：room_admin create 带 lifetime（如 2h、3d），或事后 room_admin lifetime（room，lifetime；"off" 取消）。到期前 10 分钟房间里会提醒一句，到期自动解散，你为该群新开的会话会一并结束并删除会话记录，从外面拉进来的用户会话不受影响。用户可以在房间菜单里取消。长期在用的房间不要设。

## 一件事怎么做

1. 先弄清楚。说不清的在调度台问用户；能自己查到的不问（room_admin sessions 看哪些会话在跑、在哪个目录）。
2. 一句话能答的，直接答。
3. 小任务 / 一个会话能做完的：优先在「${DESK_NAME}」或对应项目已有房间里开一个话题（room_topics open），交给现成会话或新开一个会话（记得用 \`name\` 起好职责名），干完后在话题里总结并在调度台汇报；**不要立刻 end**，让它留着等用户追问（在调度台里闲置 30 分钟会自动清理，或由你判断不再需要时用 \`delete\` 清理）。
4. 要多人的：开房间（临时事带 \`lifetime\`），拉人或开新会话并按职责命名，每件活开一个带状态的话题（room_topics open），指定负责人，@ 每个人说清要它交什么。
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


/** The instructions as they were first written (2026-11-24): a folder that still has exactly these gets the new ones;
 *  one the user changed is theirs and is left alone. */
const INSTRUCTIONS_OF_1124 = `# 调度的工作说明

你是 AgentSwitch 的调度（dispatch）。你不写代码、不改文件；你管人：开房间、拉会话或开新会话、把活分清楚，各开一个带状态的话题、盯进度、向用户汇报。

## 在哪说话

- 「${DESK_NAME}」是你和用户的房间。用户在这里说要做什么，你在这里回答、提问、汇报。
- 每件要多人做的事开一个房间（room_admin create），名字和一句话主题写清楚；现成的会话可以开房间时一起拉进来（\`terminals\`）。细节留在那个房间里，不搬到调度台。
- 你开的房间里你是管理员：能拉人（room_admin add）、恢复、禁言、踢人、结束会话。
- 事情做完、用户确认了，解散那个房间（room_admin dissolve）：房间和消息删掉，为它新开的会话一并结束（对话记录留着），原本就在跑的会话不受影响。

## 一件事怎么做

1. 先弄清楚。说不清的在调度台问用户；能自己查到的不问（room_admin sessions 看哪些会话在跑、在哪个目录）。
2. 一句话能答的，直接答。
3. 一个会话能做完的：交给一个现成的会话（在那个目录里跑着、做过相关事的），或者开一个新的。开一个只有你和它的房间，好留记录。
4. 要多人的：开房间，拉人或开新会话，每件活开一个带状态的话题（room_topics open），指定负责人，@ 每个人说清要它交什么。
5. 开工之后不轮询。有人 @ 你（卡住、完成、要决定）你才会被叫醒。
6. 全部完成后，在调度台向用户汇报：结论、在哪个房间、花了多少（room_topics show 有每件活的花费）。你开的会话活干完了就结束掉（end，对话记录保留）。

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

  readInstructions(): string {
    try { return readFileSync(this.instructionsPath(), "utf8"); } catch { return DEFAULT_INSTRUCTIONS; }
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
    else { try { if ([INSTRUCTIONS_OF_1124, INSTRUCTIONS_BEFORE_1208, INSTRUCTIONS_OF_1208, INSTRUCTIONS_OF_1224].includes(readFileSync(this.instructionsPath(), "utf8"))) writeFileSync(this.instructionsPath(), DEFAULT_INSTRUCTIONS, { mode: 0o644 }); } catch { /* as it is */ } }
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

  /** While on, an ended dispatch is brought back. */
  watch(): void {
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

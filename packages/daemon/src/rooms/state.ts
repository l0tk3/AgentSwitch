/** A seat as it is now (docs/chatroom-v0.md §1 名片, §6.1). The rooms keep none of this: whoever knows the sessions
 *  says it (the terminals, through the composition root). */

import type { SeatWas } from "./store.js";

/** A seat's state in the room. The first four are the terminal's own; the rest say what is wrong with it. */
export type SeatState = "busy" | "waiting" | "idle" | "exited" | "reconnecting" | "limited" | "signed_out" | "blocked" | "error" | "offline";

/** A seat's card: no account, no address. */
export type SeatCard = SeatWas & {
  /** How it asks, in its agent's own word. */
  readonly mode: string | null;
  /** The node it runs on; null: this one. */
  readonly node: string | null;
  /** Current thinking/effort level (e.g. "xhigh"), when set or reported (#5259/#5260). */
  readonly effort?: string | null;
  /** Profile id (e.g. "default" or custom profile id), for looking up per-profile model lists (#5259). */
  readonly profileId?: string | null;
  /** Whether the running terminal supports live model/effort switching (#5259). */
  readonly sets?: boolean;
};

/** Strips live-only fields from a SeatCard when persisting SeatWas. */
export function cardWas(card: SeatCard): SeatWas {
  const { mode: _mode, node: _node, effort: _effort, profileId: _profileId, sets: _sets, ...was } = card;
  return was;
}

/** How a resting terminal's waiting hook program (`RoomDelivery.wait`) stands right now:
 *  - `"live"`: actively listening (messages deliver immediately via hook without typing)
 *  - `"grace"`: recently disconnected within `GONE_MS` (delivery waits for reconnect before falling back to typing)
 *  - `"none"`: no live waiting program (delivery uses `host.say`) */
export type WaiterState = "live" | "grace" | "none";

/** Reason shown when an idle seat's waiting hook program disconnected within `GONE_MS` and delivery is holding for it. */
export const WAITER_RECONNECTING = "等待接收程序重新连接";
/** Reason shown while an asynchronous companion delivery (`companion.say`) is currently in flight. */
export const SAY_SENDING = "正在尝试投递";

export type SeatLive = {
  readonly state: SeatState;
  readonly card: SeatCard;
  /** When `state === "idle"` yet delivery cannot go in right now: why (never contains terminal input text). */
  readonly sayBlocked?: string;
  /** True when `sayBlocked` does not prevent a live waiting hook program (`WaiterState = "live"`) from delivering. */
  readonly sayBlockedTypingOnly?: boolean;
  /** Opened via `claude attach <bgId>`: never joins or takes a room seat (#2939, review #3682). */
  readonly attachedBg?: true;
  /** Last PTY output timestamp (ms), used so idle worker cleanup never reaps an actively printing background job (#5560). */
  readonly lastOutputAt?: number;
  /** True while the terminal has active background subagents or a running Claude background session (#5560). */
  readonly activeBackground?: true;
  /** True when the terminal is driven over ACP (never poked over PTY stdin; #7055). */
  readonly acp?: true;
};

/** The session behind a terminal now; null: there is no such terminal any more. */
export type SeatLookup = (terminal: string) => SeatLive | null;

/** What a message addressed to a seat in this state meets (§6.1), for whoever sent it. */
export const STATE_MEETS: Readonly<Record<SeatState, string>> = {
  idle: "idle: it gets the message now",
  busy: "busy: it gets the message when its current turn ends",
  waiting: "waiting for the user's answer: it gets the message after the user has answered",
  exited: "its session has ended: the message can not be given to it",
  reconnecting: "reconnecting to its service: it gets the message once it is back",
  limited: "out of quota or rate limited: it gets the message when that passes",
  signed_out: "signed out: the message can not be given until the user signs it in again",
  blocked: "its last turn was stopped by a safeguard: it may not handle the message",
  error: "its last turn ended in an error: delivery is tried once more",
  offline: "its node is unreachable: it gets the message when the node is back",
};

/** What a message addressed to a seat in its current live state meets (including why an idle seat cannot take input). */
export function seatMeets(live: SeatLive | null): string {
  if (!live) return STATE_MEETS.exited;
  if (live.state === "idle" && live.sayBlocked) {
    return live.sayBlocked === SAY_SENDING ? `idle，${live.sayBlocked}` : `idle，但现在打不进去：${live.sayBlocked}`;
  }
  if (live.state === "waiting" && live.sayBlocked) {
    return `waiting: ${live.sayBlocked}`;
  }
  return STATE_MEETS[live.state];
}

const AGENTS: Readonly<Record<string, string>> = { "claude-code": "Claude Code", codex: "Codex", opencode: "OpenCode", pi: "pi", grok: "Grok", agy: "Antigravity" };
export const agentName = (agent: string): string => AGENTS[agent] ?? agent;

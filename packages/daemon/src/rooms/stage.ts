/** A room's stage (user #366-#368: 群里多一块浮动面板……直接做成通用舞台): what a member, or the user, puts up for everyone to
 *  look at beside the talk. Three kinds for now:
 *  - `tab`: one of a member's browser tabs (in the shared browser or its profile's own), its live picture;
 *  - `terminal`: a member's terminal, its screen as text;
 *  - `file`: a file of the room's shared folder, as it is.
 *  Here is what is put up worked out from what was asked: whose, which one, under what title. The store keeps the list
 *  (store.ts `stagePut`); the screens draw it. A member's tab and terminal leave the stage with the member. */

import { relative, sep } from "node:path";
import { RoomError, type Room, type RoomStore, type StageItem, type StageKind } from "./store.js";

/** A terminal's tabs as the browser has them: the one it is busy in or acted on last first. */
export type StageTab = { readonly id: string; readonly title: string; readonly url: string };
export type StageSources = {
  /** Terminal `terminal`'s tabs and their browser (a profile's own by its key, null the shared one); null when there is
   *  no such terminal. */
  tabsOf(terminal: string): { readonly browser: string | null; readonly tabs: readonly StageTab[] } | null;
};

export type StageAsk = { readonly kind: StageKind; readonly handle?: string | undefined; readonly tab?: string | undefined; readonly path?: string | undefined };

/** What `ask` puts up in room `id`. `self`: the member asking (its own tab or terminal when it names no one).
 *  `remoteTabs`: optional pre-fetched browser tabs when staging a cross-node remote seat's tab (#6229). */
export function stageItemFor(
  store: RoomStore,
  id: string,
  ask: StageAsk,
  sources: StageSources,
  self?: string,
  remoteTabs?: { readonly browser: string | null; readonly tabs: readonly StageTab[] } | null,
): Omit<StageItem, "id" | "by" | "at"> {
  const room = store.get(id);
  if (ask.kind === "file") return fileItem(store, room, ask.path ?? "");
  const handle = (ask.handle ?? self ?? "").replace(/^@/, "").toLowerCase();
  if (!handle) throw new RoomError(400, "Say whose: `handle`, a member of the room.");
  const seat = room.seats.find((s) => s.handle === handle && s.left === undefined);
  if (!seat || seat.kind !== "session") throw new RoomError(404, `There is no member @${handle} with a session in this room.`);
  const terminal = seat.terminal ?? seat.remote?.terminal;
  const nodeId = seat.remote?.nodeId;
  if (!terminal) throw new RoomError(409, `@${handle} has no terminal on this node.`);
  if (ask.kind === "terminal") return { kind: "terminal", handle, terminal, ...(nodeId ? { nodeId } : {}), title: `@${handle} · terminal` };
  const found = nodeId ? (remoteTabs ?? null) : sources.tabsOf(terminal);
  if (!found || !found.tabs.length) throw new RoomError(404, `@${handle} has no browser tab open.`);
  const want = (ask.tab ?? "").trim().toLowerCase();
  const tab = !want ? found.tabs[0]!
    : found.tabs.find((t) => t.id === ask.tab) ?? found.tabs.find((t) => t.title.toLowerCase().includes(want) || t.url.toLowerCase().includes(want));
  if (!tab) throw new RoomError(404, `None of @${handle}'s tabs is "${ask.tab}". Its tabs: ${found.tabs.map((t) => `"${t.title || t.url}"`).join(", ")}.`);
  return { kind: "tab", handle, terminal, ...(nodeId ? { nodeId } : {}), browser: found.browser, tab: tab.id, url: tab.url, title: tab.title || tab.url || `@${handle} · tab` };
}

/** A file of the shared folder: by its path under the folder, or its whole path inside it. */
function fileItem(store: RoomStore, room: Room, given: string): Omit<StageItem, "id" | "by" | "at"> {
  const raw = given.trim();
  if (!raw) throw new RoomError(400, "Say which file: `path`, in the room's shared folder.");
  const folder = store.folder(room.id);
  const under = raw.startsWith("/") ? relative(folder, raw) : raw;
  if (!under || under.startsWith("..") || under.startsWith(sep)) throw new RoomError(400, "Only a file of the room's shared folder goes on the stage: write the file there first.");
  const path = under.split(sep).join("/");
  const file = store.fileAt(room.id, path);
  return { kind: "file", path, title: file.name };
}

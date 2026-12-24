/** The rooms' own settings, one file for all of them (`room-settings.json`).
 *
 *  - `safeguardRewind` (user #2286): when a member Claude's safeguard flagged goes back to before the room's message it
 *    was answering (api/roomRewind.ts). `stop`: once the safeguard has stopped its reply (as before); `fallback`: as
 *    soon as Claude Code falls back to another model on the flag, and still when the safeguard stops one it could not
 *    fall back from.
 *  - `holdForDraft` (user #4150): a message waits while the member's input box has text not sent (as before). Off: it is
 *    typed in after that text, and both are sent as one.
 *  - `quietMentions` (user #5424): global default for reducing @you interruptions in channels (channels may override
 *    individually with `room.quiet`). */

import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";

export const SAFEGUARD_REWIND = ["stop", "fallback"] as const;
export type SafeguardRewind = (typeof SAFEGUARD_REWIND)[number];
export type RoomSettingsView = {
  readonly safeguardRewind: SafeguardRewind;
  readonly holdForDraft: boolean;
  readonly quietMentions: boolean;
};

const DEFAULTS: RoomSettingsView = { safeguardRewind: "stop", holdForDraft: true, quietMentions: false };

export class RoomSettings {
  private readonly file: string;
  private held: RoomSettingsView | null = null;

  constructor(private readonly home: string) { this.file = join(home, "room-settings.json"); }

  get(): RoomSettingsView {
    if (this.held) return this.held;
    let raw: Record<string, unknown> = {};
    try {
      const read = JSON.parse(readFileSync(this.file, "utf8")) as unknown;
      // Anything but an object (null, a list…) is as none set (review #2295).
      if (read && typeof read === "object" && !Array.isArray(read)) raw = read as Record<string, unknown>;
    } catch { /* none set yet */ }
    const rewind = SAFEGUARD_REWIND.find((v) => v === raw.safeguardRewind) ?? DEFAULTS.safeguardRewind;
    return (this.held = {
      safeguardRewind: rewind,
      holdForDraft: typeof raw.holdForDraft === "boolean" ? raw.holdForDraft : DEFAULTS.holdForDraft,
      quietMentions: typeof raw.quietMentions === "boolean" ? raw.quietMentions : DEFAULTS.quietMentions,
    });
  }

  set(change: Partial<RoomSettingsView>): RoomSettingsView {
    const next = { ...this.get(), ...change };
    mkdirSync(this.home, { recursive: true, mode: 0o700 });
    const tmp = `${this.file}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(next, null, 2), { mode: 0o600 });
    renameSync(tmp, this.file);
    return (this.held = next);
  }
}

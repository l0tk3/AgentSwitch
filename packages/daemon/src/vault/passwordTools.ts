/** The password book for the agents (2026-11-30, user #865: 我添加了密码本之后 ai 应该可以直接看到替换后的直接用才对，
 *  包括描述啥的，然后看不到密码原文): two tools beside the Chat Room's in every AgentSwitch terminal (the Chatroom
 *  Kit's server, which each agent is started with: rooms/kit.ts takes these as its `extra`).
 *
 *  - `passwords`: the book as the terminal may see it — the global book and the books of the rooms it sits in — each
 *    entry's name, sites, account, note and tags as they are, and its password as the placeholder the model traffic
 *    gateway puts in its place. The model works with the placeholder (in a command, a tool's arguments, a form to fill);
 *    on its way back to the agent the gateway puts the password there, so the agent on this Mac runs it with the real
 *    one, and the model's provider never has it. A note is given as it is: should it hold the password itself, the
 *    gateway replaces that too (the password is a replacement word).
 *  - `password_code`: an entry's current 2FA code, as a placeholder: the code is a replacement word for two minutes from
 *    when it is asked for (`codes`, which the gateway is given with the passwords).
 *
 *  Nothing is given unless the gateway covers the terminal now (modelGate.ts `covers`): without it a placeholder would
 *  never be put back, and a password given as it is would reach the model. Then the answer says what to turn on. */

import type { PasswordBook } from "./passwords.js";

/** As the Kit takes them (rooms/kit.ts `KitTool`, `KitAnswer`). */
export type PasswordTool = { readonly name: string; readonly description: string; readonly inputSchema: Record<string, unknown> };
export type PasswordAnswer = { readonly text: string; readonly isError?: true };

/** How long a 2FA code asked for stays a replacement word. */
export const CODE_KEPT_MS = 120_000;

export const NOT_COVERED = "The password book is given only to a terminal whose model traffic goes through AgentSwitch's gateway: turn on Settings › Redaction › Replace Words in Model Traffic, then start this terminal again. Nothing is given meanwhile.";

export const PASSWORD_TOOLS: readonly PasswordTool[] = [
  {
    name: "passwords",
    description: "The user's password book in AgentSwitch: each login's name, sites, account, note and tags, and its password as a placeholder (like h_abcd234567). Use the placeholder exactly as given wherever the password goes — a command, a config file, a form field, a tool's arguments: on its way to this computer it becomes the real password, which you never see. Pass `query` to look for a name, site, account or tag.",
    inputSchema: { type: "object", properties: { query: { type: "string", description: "Part of a name, site (github.com), account or tag; omit to list all." } }, additionalProperties: false },
  },
  {
    name: "password_code",
    description: "The current two-step (2FA/TOTP) code of a login in the password book, as a placeholder to use exactly as given within the next two minutes (it becomes the real code on its way to this computer). `id` is the entry's id from `passwords`.",
    inputSchema: { type: "object", properties: { id: { type: "string" } }, required: ["id"], additionalProperties: false },
  },
];

export class PasswordTools {
  /** 2FA codes asked for: each is a replacement word until it expires, scoped to global (`undefined`) or its room (#5237 H-9a). */
  private readonly asked = new Map<string, { until: number; rooms: Set<string | undefined> }>();

  constructor(private readonly o: {
    readonly book: () => PasswordBook | null;
    /** Whether the gateway covers terminal `t` now, and the placeholder it gives `value` there. */
    readonly covers: (terminal: string) => boolean;
    readonly placeholder: (terminal: string, value: string) => string | null;
    /** The rooms a terminal sits in (their own books are its too). */
    readonly roomsOf: (terminal: string) => readonly string[];
    /** The gateway's table changed (a code to put back). */
    readonly changed: () => void;
    readonly now?: () => number;
  }) {}

  /** The tools: there whenever there is a book, so an agent that lists its tools once has them (the answer says why
   *  nothing is given while the gateway does not cover the terminal). */
  tools(): readonly PasswordTool[] { return this.o.book() ? PASSWORD_TOOLS : []; }

  has(name: string): boolean { return PASSWORD_TOOLS.some((t) => t.name === name); }

  /** The 2FA codes that are replacement words now, optionally filtered to global + `rooms` (#5237 H-9a). */
  codes(rooms?: readonly string[]): string[] {
    const now = this.o.now?.() ?? Date.now();
    const out: string[] = [];
    for (const [code, entry] of this.asked) {
      if (entry.until <= now) { this.asked.delete(code); continue; }
      if (!rooms || entry.rooms.has(undefined) || rooms.some((r) => entry.rooms.has(r))) out.push(code);
    }
    return out;
  }

  call(terminal: string, name: string, args: Record<string, unknown>): PasswordAnswer {
    const book = this.o.book();
    if (!book) return { text: "There is no password book on this computer.", isError: true };
    if (!this.o.covers(terminal)) return { text: NOT_COVERED, isError: true };
    const rooms = this.o.roomsOf(terminal);
    if (name === "password_code") {
      const id = typeof args.id === "string" ? args.id : "";
      const code = book.codeFor(id, rooms);
      if (!code) return { text: `No entry ${id || "(none named)"} with a two-step code in the password book this terminal may see.`, isError: true };
      // A replacement word now, for long enough to be used; the gateway told before the placeholder is given.
      const until = (this.o.now?.() ?? Date.now()) + CODE_KEPT_MS;
      const prev = this.asked.get(code.code);
      if (prev) { prev.until = Math.max(prev.until, until); prev.rooms.add(code.room); }
      else this.asked.set(code.code, { until, rooms: new Set([code.room]) });
      this.o.changed();
      const ref = this.o.placeholder(terminal, code.code);
      if (!ref) return { text: NOT_COVERED, isError: true };
      return { text: `${ref}  (valid for about ${code.left} more seconds; use it as it is)` };
    }
    const query = typeof args.query === "string" ? args.query : undefined;
    const entries = book.forAgents(rooms, (value) => this.o.placeholder(terminal, value), query);
    if (!entries.length) return { text: query ? `Nothing in the password book matches "${query}".` : "The password book is empty." };
    const lines = entries.map((e) => [
      `- ${e.name}  (id ${e.id}${e.room ? `, this room's book` : ""})`,
      e.sites.length ? `  sites: ${e.sites.join(", ")}` : null,
      e.account ? `  account: ${e.account}` : null,
      `  password: ${e.password ?? "(not given: too short to be replaced safely — ask the user)"}`,
      e.hasTotp ? "  2FA: yes — password_code with this id gives the current code" : null,
      e.tags.length ? `  tags: ${e.tags.join(", ")}` : null,
      e.note ? `  note: ${e.note.replace(/\n/g, "\n        ")}` : null,
    ].filter(Boolean).join("\n"));
    return { text: `${lines.join("\n")}\n\nUse each password placeholder exactly as written; it becomes the real password on this computer.` };
  }
}

/** The password book for the agents (vault/passwordTools.ts, user #865): what a terminal's agent is given — names,
 *  sites, accounts, notes, and each password as the gateway's own placeholder, never the password — and when nothing
 *  is given. Made-up entries in a temporary vault only. */

import type { ChildProcess } from "node:child_process";
import { EventEmitter } from "node:events";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { PassThrough } from "node:stream";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { RoomKit } from "../src/rooms/kit.js";
import { RoomStore } from "../src/rooms/store.js";
import { NOT_COVERED, PasswordTools } from "../src/vault/passwordTools.js";
import { PasswordBook } from "../src/vault/passwords.js";
import { ModelGate } from "../src/vault/modelGate.js";
import { RedactionStore } from "../src/vault/words.js";

const KEY = Buffer.alloc(32, 5);
const SEED = "JBSWY3DPEHPK3PXP";

/** A book with one global entry and one of room r1's, the gateway's placeholders from a real word store. */
function world(covered = new Set(["t1", "t2"])) {
  const home = mkdtempSync(join(tmpdir(), "as-pwtools-"));
  let now = 1_700_000_000_000;
  const book = new PasswordBook(home, [KEY], () => now);
  book.add({ name: "GitHub", sites: ["github.com"], account: "me@example.com", password: "hunter2-very-secret", totp: SEED, note: "the work account; recovery codes in 1Password", tags: ["work"] });
  book.add({ name: "Staging DB", sites: ["db.staging.example"], account: "admin", password: "room-only-pass-99" }, "r1");
  const words = new RedactionStore(home, [KEY], () => 1, { user: "nobody-here" });
  const roomsOf = (t: string) => (t === "t2" ? ["r1"] : []);
  let changes = 0;
  // As the gateway does it (modelGate.ts placeholderOf): the pair it would replace and put back.
  const pairs = (t: string) => words.pairs("work", roomsOf(t), [...book.words(), ...tools.codes()]);
  const tools: PasswordTools = new PasswordTools({
    book: () => book, covers: (t) => covered.has(t), roomsOf, changed: () => { changes += 1; }, now: () => now,
    placeholder: (t, v) => (covered.has(t) ? pairs(t).find((p) => p.value === v && p.restore)?.ref ?? null : null),
  });
  return { book, words, tools, pairs, advance: (ms: number) => { now += ms; }, changes: () => changes };
}

describe("the password book as an agent reads it", () => {
  it("gives names, sites, accounts, notes and tags, and each password as the placeholder the gateway puts back — never the password", () => {
    const { tools, pairs } = world();
    const said = tools.call("t1", "passwords", {}).text;
    const ref = pairs("t1").find((p) => p.value === "hunter2-very-secret")!;
    expect(ref.restore).toBe(true);
    expect(said).toContain(`password: ${ref.ref}`);
    for (const shown of ["GitHub", "github.com", "me@example.com", "recovery codes in 1Password", "work", "2FA: yes"]) expect(said).toContain(shown);
    expect(said).not.toContain("hunter2-very-secret");
    expect(said).not.toContain(SEED);
    // A room's own book only to a terminal sitting in that room.
    expect(said).not.toContain("Staging DB");
    const inRoom = tools.call("t2", "passwords", {}).text;
    expect(inRoom).toContain("Staging DB");
    expect(inRoom).not.toContain("room-only-pass-99");
    // Looked for by site.
    expect(tools.call("t2", "passwords", { query: "staging" }).text).not.toContain("GitHub");
  });

  it("gives nothing where the gateway does not cover the terminal: the answer says what to turn on", () => {
    const { tools } = world(new Set());
    const answer = tools.call("t1", "passwords", {});
    expect(answer).toEqual({ text: NOT_COVERED, isError: true });
    expect(tools.call("t1", "password_code", { id: "x" }).text).toBe(NOT_COVERED);
  });

  it("a 2FA code is a replacement word for two minutes from when it is asked for, and given as its placeholder", () => {
    const { tools, book, pairs, advance, changes } = world();
    const id = book.list().find((e) => e.name === "GitHub")!.id;
    const code = book.codeFor(id, [])!.code;
    const answer = tools.call("t1", "password_code", { id });
    const pair = pairs("t1").find((p) => p.value === code)!;
    expect(answer.text.startsWith(pair.ref)).toBe(true);
    expect(answer.text).not.toContain(code);
    expect(changes()).toBe(1);   // the gateway told before the placeholder was given
    expect(tools.codes()).toEqual([code]);
    advance(121_000);
    expect(tools.codes()).toEqual([]);
    // Not one this terminal may see: none.
    expect(tools.call("t1", "password_code", { id: "nope" }).isError).toBe(true);
  });
});

describe("in the Chatroom Kit", () => {
  it("every terminal has the tools, in a room or not, and their calls go to the book", async () => {
    const { tools } = world();
    const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-pwkit-")));
    const kit = new RoomKit({ store, seat: () => null, delivery: new RoomDelivery({ store, seat: () => null, home: "/Users/x" }), extra: tools });
    expect(kit.tools("t1").map((t) => t.name)).toEqual(["passwords", "password_code"]);
    expect(kit.version("t1")).not.toBe("");
    expect((await kit.call("t1", "passwords", {})).text).toContain("GitHub");
    // Without a book (or without the tools), outside a room: none, as before.
    expect(new RoomKit({ store, seat: () => null, delivery: new RoomDelivery({ store, seat: () => null, home: "/Users/x" }) }).tools("t1")).toEqual([]);
  });
});

describe("the gateway's side", () => {
  it("covers a terminal only while replacing is on and the terminal was started through it; its placeholder is the pair it puts back", async () => {
    const home = mkdtempSync(join(tmpdir(), "as-pwgate-"));
    const words = new RedactionStore(home, [KEY], () => 1, { user: "nobody-here" });
    const fake = (_port: number, confdir: string): ChildProcess => {
      mkdirSync(confdir, { recursive: true });
      writeFileSync(join(confdir, "mitmproxy-ca-cert.pem"), "-----BEGIN CERTIFICATE-----\nFAKE\n-----END CERTIFICATE-----\n");
      return Object.assign(new EventEmitter(), { stdin: new PassThrough(), stderr: new PassThrough(), exitCode: null, kill: () => true }) as unknown as ChildProcess;
    };
    const gate = new ModelGate({ home, bin: "/bin/true", store: words, roomsOf: () => [], more: () => ["hunter2-very-secret"], start: fake });
    expect(gate.covers("t1")).toBe(false);
    expect(gate.placeholderOf("t1", "hunter2-very-secret")).toBeNull();
    const net = await import("node:net");
    const opened = gate.open({ terminal: "t1", profile: "work", upstream: null });
    for (let i = 0; i < 100 && !(gate as unknown as { port: number }).port; i++) await new Promise((r) => setTimeout(r, 5));
    const srv = net.createServer().listen(Number((gate as unknown as { port: number }).port), "127.0.0.1");
    await opened;
    srv.close();
    expect(gate.covers("t1")).toBe(true);
    const ref = gate.placeholderOf("t1", "hunter2-very-secret");
    expect(ref).toBe(gate.pairsOf("t1").find((p) => p.value === "hunter2-very-secret")?.ref);
    expect(ref).toMatch(/^h_[a-z2-7]{10}$/);
    expect(gate.placeholderOf("t1", "not-a-word")).toBeNull();
    words.setSettings({ enabled: false });
    expect(gate.covers("t1")).toBe(false);
    gate.stop();
  });
});

/** The password book (vault/passwords.ts; user #345-#351): this node's screens, and a paired Mac's (remote/routes.ts,
 *  user #356). The list goes out without its secrets; `POST /passwords/:id/reveal` gives one entry's password, note and
 *  current 2FA code, asked by the Mac once the user passed Touch ID. */

import type { Context, Hono } from "hono";
import { z } from "zod";
import { generatePassword, openBook, parseCsv, PasswordError, sealBook, SEALED_EXT, toCsv, type EntryInput } from "../vault/passwords.js";
import { parseBody, type ApiDeps } from "./shared.js";

const Entry = z.object({
  name: z.string().max(200), sites: z.array(z.string().max(500)).max(20), account: z.string().max(300), password: z.string().max(4000),
  totp: z.string().max(200), note: z.string().max(10_000), tags: z.array(z.string().max(50)).max(20),
}).partial().strict();

const clean = (d: z.infer<typeof Entry>): EntryInput => Object.fromEntries(Object.entries(d).filter(([, v]) => v !== undefined)) as EntryInput;

export function mountPasswords(app: Hono, deps: ApiDeps): void {
  const off = { error: "这个节点的服务没有密码本（需要更新 AgentSwitch）。" };
  const failed = (c: Context, err: unknown) => {
    if (err instanceof PasswordError) return c.json({ error: err.message }, err.status);
    throw err;
  };
  const changed = () => deps.redaction?.gate.changed();
  // `?room=<id>`: that room's own book (user #416); without it the book of everything.
  const roomOf = (c: Context): string | undefined => { const r = c.req.query("room"); return r && /^[A-Za-z0-9_-]{1,64}$/.test(r) ? r : undefined; };

  app.get("/passwords", (c) => {
    const b = deps.passwords;
    return b ? c.json({ entries: b.list(roomOf(c)) }) : c.json(off, 503);
  });
  app.post("/passwords", async (c) => {
    const b = deps.passwords;
    if (!b) return c.json(off, 503);
    const body = await parseBody(c, Entry);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { const entry = b.add(clean(body.data), roomOf(c)); changed(); return c.json({ entry }, 201); } catch (err) { return failed(c, err); }
  });
  app.patch("/passwords/:id", async (c) => {
    const b = deps.passwords;
    if (!b) return c.json(off, 503);
    const body = await parseBody(c, Entry);
    if (!body.ok) return c.json({ error: body.error }, 400);
    try { const entry = b.update(c.req.param("id"), clean(body.data)); changed(); return c.json({ entry }); } catch (err) { return failed(c, err); }
  });
  app.delete("/passwords/:id", (c) => {
    const b = deps.passwords;
    if (!b) return c.json(off, 503);
    try { b.remove(c.req.param("id")); changed(); return c.json({ ok: true }); } catch (err) { return failed(c, err); }
  });
  app.post("/passwords/:id/reveal", (c) => {
    const b = deps.passwords;
    if (!b) return c.json(off, 503);
    try { return c.json(b.reveal(c.req.param("id"))); } catch (err) { return failed(c, err); }
  });
  // The book out (user #346-#348: 都要): a password manager's CSV, in plain text, or sealed with a passphrase for
  // another node. The Mac asks Touch ID first, as for one password. The file comes back in base64 with its name.
  app.post("/passwords/export", async (c) => {
    const b = deps.passwords;
    if (!b) return c.json(off, 503);
    const body = await parseBody(c, z.object({ format: z.enum(["csv", "sealed"]), passphrase: z.string().max(1000).optional() }).strict());
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const room = roomOf(c);
      const entries = b.entriesOf(room);
      const day = new Date().toISOString().slice(0, 10);
      if (body.data.format === "csv") return c.json({ name: `AgentSwitch Passwords ${day}.csv`, data: Buffer.from(toCsv(entries), "utf8").toString("base64"), count: entries.length });
      return c.json({ name: `AgentSwitch Passwords ${day}.${SEALED_EXT}`, data: sealBook(entries, body.data.passphrase ?? "").toString("base64"), count: entries.length });
    } catch (err) { return failed(c, err); }
  });
  // A browser's or a password manager's CSV export, as text; or a book this app sealed (`sealed`, base64) with its
  // passphrase.
  app.post("/passwords/import", async (c) => {
    const b = deps.passwords;
    if (!b) return c.json(off, 503);
    const body = await parseBody(c, z.union([z.object({ csv: z.string().max(20_000_000) }).strict(), z.object({ sealed: z.string().max(30_000_000), passphrase: z.string().max(1000) }).strict()]));
    if (!body.ok) return c.json({ error: body.error }, 400);
    try {
      const { entries, skipped } = "csv" in body.data ? parseCsv(body.data.csv) : { entries: openBook(Buffer.from(body.data.sealed, "base64"), body.data.passphrase), skipped: 0 };
      const done = b.addMany(entries, roomOf(c));
      changed();
      return c.json({ ...done, skipped });
    } catch (err) { return failed(c, err); }
  });
  // A secret a screen is about to hand over (a profile's API key, a proxy's password, a session key), sealed under
  // the vault's key: what the profile then keeps (vault/seal.ts; user #369).
  app.post("/vault/seal", async (c) => {
    if (!deps.seal) return c.json({ error: "这个节点的服务没有加密存储（需要更新 AgentSwitch）。" }, 503);
    // `for`: what it is sealed for, when it is to open as that alone (a replacement word: api/redaction.ts).
    const body = await parseBody(c, z.object({ value: z.string().min(1).max(10_000), for: z.enum(["redaction"]).optional() }).strict());
    if (!body.ok) return c.json({ error: body.error }, 400);
    return c.json({ token: deps.seal(body.data.value, body.data.for) });
  });
  app.get("/passwords/generate", (c) => {
    const length = Number(c.req.query("length") ?? 20);
    return c.json({ password: generatePassword(Number.isFinite(length) ? length : 20, c.req.query("symbols") !== "0") });
  });
}

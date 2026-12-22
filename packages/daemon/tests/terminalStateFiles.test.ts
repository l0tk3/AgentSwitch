import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it } from "vitest";
import { AttachmentClaims, attachmentsMayGo, forgetTerminalFiles, heldTerminal, holdsPictures, sweepAttachments, sweepTerminalFiles } from "../src/terminals/stateFiles.js";

const roots: string[] = [];
afterEach(() => { for (const r of roots.splice(0)) rmSync(r, { recursive: true, force: true }); });
const owns = () => true;

function terminals(): string {
  const root = mkdtempSync(join(tmpdir(), "agentswitch-state-files-"));
  roots.push(root);
  for (const id of ["aaaaaaaa", "bbbbbbbb", "cccccccc", "not-an-id"]) { mkdirSync(join(root, id)); writeFileSync(join(root, id, "settings.json"), "{}"); }
  writeFileSync(join(root, "bbbbbbbb", "meta.json"), "{}");
  writeFileSync(join(root, "audit.jsonl"), "");
  return root;
}

it("sweeps the folders of ended terminals, keeping live ones, held ones and everything that is not a terminal's", () => {
  const dir = terminals();
  expect(sweepTerminalFiles(dir, new Set(["cccccccc"]))).toBe(1);
  expect(existsSync(join(dir, "aaaaaaaa"))).toBe(false);
  for (const kept of ["bbbbbbbb", "cccccccc", "not-an-id", "audit.jsonl"]) expect(existsSync(join(dir, kept))).toBe(true);
  expect(sweepTerminalFiles(join(dir, "missing"), new Set())).toBe(0);
});

it("forgets one terminal's folder when its program ended, and nothing a terminal id does not name", () => {
  const dir = terminals();
  forgetTerminalFiles(dir, "aaaaaaaa");
  forgetTerminalFiles(dir, "../aaaaaaaa");
  forgetTerminalFiles(dir, "not-an-id");
  expect(existsSync(join(dir, "aaaaaaaa"))).toBe(false);
  expect(existsSync(join(dir, "not-an-id"))).toBe(true);
});

it("sweeps what was sent to terminals that are no more, after its pictures are kept; a folder that could not be kept stays", () => {
  const dir = terminals();
  const kept: string[] = [];
  expect(sweepAttachments(dir, new Set(["cccccccc"]), { owns, keep: (folder) => { if (folder.endsWith("bbbbbbbb")) throw new Error("no"); kept.push(folder); return true; } })).toBe(1);
  expect(kept).toEqual([join(dir, "aaaaaaaa")]);
  expect(existsSync(join(dir, "aaaaaaaa"))).toBe(false);
  for (const stays of ["bbbbbbbb", "cccccccc", "not-an-id"]) expect(existsSync(join(dir, stays))).toBe(true);
});

it("leaves an attachment folder whose pictures could not be kept, for the next time", () => {
  const dir = terminals();
  expect(sweepAttachments(dir, new Set(["cccccccc"]), { owns, keep: (folder) => !folder.endsWith("aaaaaaaa") })).toBe(1);
  expect(existsSync(join(dir, "aaaaaaaa"))).toBe(true);
  expect(existsSync(join(dir, "bbbbbbbb"))).toBe(false);
});

it("leaves the attachments of a terminal held for a daemon to take up (review #1129)", () => {
  const dir = terminals();
  const kept: string[] = [];
  expect(sweepAttachments(dir, new Set(), { owns, held: (id) => id === "aaaaaaaa", keep: (folder) => { kept.push(folder); return true; } })).toBe(2);
  expect(existsSync(join(dir, "aaaaaaaa"))).toBe(true);
  expect(kept).not.toContain(join(dir, "aaaaaaaa"));
});

it("a terminal whose hold cannot be told is taken as held: its folder and attachments stay (review #1165)", () => {
  const dir = terminals();
  chmodSync(join(dir, "bbbbbbbb"), 0o000);   // meta.json there, not to be looked at now
  try {
    expect(heldTerminal(dir, "bbbbbbbb")).toBe(true);
    expect(heldTerminal(dir, "aaaaaaaa")).toBe(false);
    expect(sweepTerminalFiles(dir, new Set(["cccccccc"]))).toBe(1);
    const attach = terminals();
    expect(sweepAttachments(attach, new Set(["cccccccc"]), { owns, held: (id) => heldTerminal(dir, id) })).toBe(1);   // aaaaaaaa's only
    expect(existsSync(join(attach, "bbbbbbbb"))).toBe(true);
  } finally {
    chmodSync(join(dir, "bbbbbbbb"), 0o755);
  }
  expect(existsSync(join(dir, "bbbbbbbb", "meta.json"))).toBe(true);
});

it("with no copies made, a folder with pictures stays, whatever was tried before; one without goes (review #1188)", () => {
  const dir = terminals();
  writeFileSync(join(dir, "aaaaaaaa", "shot.png"), "png");
  writeFileSync(join(dir, "bbbbbbbb", "notes.txt"), "text");
  // A first try that failed (its folder read-only, say), then a start with no copies made: the picture stays.
  expect(sweepAttachments(dir, new Set(["cccccccc"]), { owns, keep: () => false })).toBe(0);
  expect(sweepAttachments(dir, new Set(["cccccccc"]), { owns })).toBe(1);
  expect(existsSync(join(dir, "aaaaaaaa", "shot.png"))).toBe(true);
  expect(existsSync(join(dir, "bbbbbbbb"))).toBe(false);
  // Kept at last: it goes.
  expect(sweepAttachments(dir, new Set(["cccccccc"]), { owns, keep: () => true })).toBe(1);
  expect(holdsPictures(join(dir, "gone"))).toBe(false);
  expect(attachmentsMayGo(join(dir, "gone"), undefined)).toBe(true);
});

it("another service's attachments, in the folder they share, are not this one's to delete (#4319)", () => {
  const dir = terminals();
  const home = mkdtempSync(join(tmpdir(), "agentswitch-claims-"));
  roots.push(home);
  const mine = new AttachmentClaims(home);
  const at = (id: string) => join(dir, id);
  mine.claim(at("aaaaaaaa"));
  mine.claim(at("not-an-id"));
  expect(mine.make(at("bbbbbbbb"))).toBe(false);   // already there: not made, so nobody's
  for (const id of ["dddddddd", "eeeeeeee", "ffffffff"]) expect(mine.make(at(id))).toBe(true);
  rmSync(at("dddddddd"), { recursive: true });   // cleared by the system since
  rmSync(at("ffffffff"), { recursive: true });   // cleared, and another made by that name (review #4349)
  mkdirSync(at("ffffffff"));
  writeFileSync(join(at("ffffffff"), "other.txt"), "other");
  expect(sweepAttachments(dir, new Set(["eeeeeeee"]), { owns: (folder) => mine.owns(folder) })).toBe(1);
  expect(existsSync(at("aaaaaaaa"))).toBe(false);
  for (const stays of ["bbbbbbbb", "cccccccc", "eeeeeeee", "ffffffff/other.txt"]) expect(existsSync(at(stays))).toBe(true);
  mine.prune(dir);
  expect(readdirSync(join(home, "attachments"))).toEqual(["eeeeeeee"]);
});

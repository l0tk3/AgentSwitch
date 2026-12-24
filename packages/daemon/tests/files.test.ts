import { createHash } from "node:crypto";
import { existsSync, mkdtempSync, readdirSync, readFileSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { sweepDir } from "../src/files/artifacts.js";
import { contentType, safeName } from "../src/files/names.js";
import { moveFile, reuseIn, Uploads } from "../src/files/uploads.js";
import { sameNameFamily } from "../src/util/sameFile.js";

const tmp = () => mkdtempSync(join(tmpdir(), "agentswitch-files-"));

describe("names", () => {
  it("keeps the basename, drops control chars and leading dots, caps length", () => {
    expect(safeName("../../etc/passwd")).toBe("passwd");
    expect(safeName("a b\u0000c.png")).toBe("a b_c.png");
    expect(safeName(".env")).toBe("_env");
    expect(safeName("")).toBe("file");
    expect(safeName("x".repeat(300) + ".txt").length).toBeLessThanOrEqual(120);
    expect(safeName("截图 2026-09-21.png")).toBe("截图 2026-09-21.png");
    expect(safeName("cafe\u0301.md")).toBe("caf\u00e9.md");
  });
  it("names content types", () => {
    expect(contentType("a.PNG")).toBe("image/png");
    expect(contentType("a.bin")).toBe("application/octet-stream");
  });
});

describe("uploads", () => {
  it("stages, moves into a folder under names of one word, de-duplicated, with absolute paths; rejects unknown ids", () => {
    const u = new Uploads(join(tmp(), "uploads"));
    const a = u.stage("shot.png", Buffer.from("png1"), "image/png");
    const b = u.stage("shot.png", Buffer.from("png2"), "image/png");
    expect(a.id).not.toBe(b.id);
    expect(a).toMatchObject({ name: "shot.png", size: 4, type: "image/png" });
    const c = u.stage("my notes.md", Buffer.from("n"), "text/markdown");
    const dir = join(tmp(), "attach");
    const attached = u.moveToDir([a.id, b.id, c.id], dir);
    expect(attached.map((x) => x.path)).toEqual([join(dir, "shot.png"), join(dir, "shot-2.png"), join(dir, "my-notes.md")]);
    expect(readFileSync(join(dir, "shot-2.png"), "utf8")).toBe("png2");
    expect(existsSync(join(u.dir, a.id))).toBe(false);
    expect(() => u.moveToDir(["nope"], dir)).toThrow(/unknown upload/);
  });
  it("the same file sent again is the one already there, not a copy beside it (user #1708)", () => {
    const u = new Uploads(join(tmp(), "uploads"));
    const dir = join(tmp(), "attach");
    const first = u.moveToDir([u.stage("pasted-1.png", Buffer.from("same"), "image/png").id], dir);
    const again = u.moveToDir([u.stage("pasted-2.png", Buffer.from("same"), "image/png").id, u.stage("pasted-1.png", Buffer.from("same"), "image/png").id], dir);
    expect(again.map((x) => x.path)).toEqual([first[0]!.path, first[0]!.path]);
    // Other bytes, or the same bytes as another kind of file: a file of its own.
    const other = u.moveToDir([u.stage("pasted-1.png", Buffer.from("else"), "image/png").id, u.stage("same.txt", Buffer.from("same"), "text/plain").id], dir);
    expect(other.map((x) => x.name)).toEqual(["pasted-1-2.png", "same.txt"]);
    expect(readdirSync(dir).sort()).toEqual(["pasted-1-2.png", "pasted-1.png", "same.txt"]);
    // Different names of the same bytes remain two distinct files (review #1731).
    expect(u.moveToDir([u.stage("a.md", Buffer.from(""), "text/markdown").id, u.stage("b.md", Buffer.from(""), "text/markdown").id], dir).map((x) => x.name)).toEqual(["a.md", "b.md"]);
    // Same non-picture file sent again reuses the existing copy instead of stacking -2/-3 (#5378).
    const docV1 = u.moveToDir([u.stage("spec.md", Buffer.from("v1"), "text/markdown").id], dir);
    expect(docV1.map((x) => x.name)).toEqual(["spec.md"]);
    expect(u.moveToDir([u.stage("spec.md", Buffer.from("v1"), "text/markdown").id], dir).map((x) => x.name)).toEqual(["spec.md"]);
    // Edited content under the same name gets -2 without clobbering v1; repeating v2 reuses -2 instead of making -3.
    expect(u.moveToDir([u.stage("spec.md", Buffer.from("v2"), "text/markdown").id], dir).map((x) => x.name)).toEqual(["spec-2.md"]);
    expect(u.moveToDir([u.stage("spec.md", Buffer.from("v2"), "text/markdown").id], dir).map((x) => x.name)).toEqual(["spec-2.md"]);
    // Repeating v1 again still prefers exact spec.md.
    expect(u.moveToDir([u.stage("spec.md", Buffer.from("v1"), "text/markdown").id], dir).map((x) => x.name)).toEqual(["spec.md"]);
    // User-named spec-2.md with v1 bytes does NOT merge into spec.md (different stem), nor does other.md with v2.
    expect(u.moveToDir([u.stage("other.md", Buffer.from("v2"), "text/markdown").id], dir).map((x) => x.name)).toEqual(["other.md"]);
    const reportDir = join(tmp(), "attach-report");
    expect(u.moveToDir([u.stage("report.md", Buffer.from("A"), "text/markdown").id], reportDir).map((x) => x.name)).toEqual(["report.md"]);
    expect(u.moveToDir([u.stage("report-2.md", Buffer.from("A"), "text/markdown").id], reportDir).map((x) => x.name)).toEqual(["report-2.md"]);
    // Spaces normalized to dashes, NFD normalized to NFC, and extensionless files all deduplicate cleanly.
    expect(u.moveToDir([u.stage("my notes.pdf", Buffer.from("%PDF"), "application/pdf").id], reportDir).map((x) => x.name)).toEqual(["my-notes.pdf"]);
    expect(u.moveToDir([u.stage("my notes.pdf", Buffer.from("%PDF"), "application/pdf").id], reportDir).map((x) => x.name)).toEqual(["my-notes.pdf"]);
    expect(u.moveToDir([u.stage("Makefile", Buffer.from("all:"), "application/octet-stream").id], reportDir).map((x) => x.name)).toEqual(["Makefile"]);
    expect(u.moveToDir([u.stage("Makefile", Buffer.from("all:"), "application/octet-stream").id], reportDir).map((x) => x.name)).toEqual(["Makefile"]);
    expect(u.moveToDir([u.stage("cafe\u0301.md", Buffer.from("hi"), "text/markdown").id], reportDir).map((x) => x.name)).toEqual(["caf\u00e9.md"]);
    expect(u.moveToDir([u.stage("caf\u00e9.md", Buffer.from("hi"), "text/markdown").id], reportDir).map((x) => x.name)).toEqual(["caf\u00e9.md"]);
    // A name with a space there (put by something else) is not typed into a terminal: a one-word copy beside it.
    writeFileSync(join(dir, "my img.png"), "shot");
    expect(u.moveToDir([u.stage("pasted.png", Buffer.from("shot"), "image/png").id], dir).map((x) => x.name)).toEqual(["pasted.png"]);
    // Where names keep their spaces, it is the one there.
    expect(u.moveToDir([u.stage("again.png", Buffer.from("shot"), "image/png").id], dir, false).map((x) => x.name)).toEqual(["my img.png"]);
  });

  it("sameNameFamily matches exact name and freeName -2/-3 copies only", () => {
    expect(sameNameFamily("spec.md", "spec.md")).toBe(true);
    expect(sameNameFamily("spec-2.md", "spec.md")).toBe(true);
    expect(sameNameFamily("spec-10.md", "spec.md")).toBe(true);
    expect(sameNameFamily("spec-1.md", "spec.md")).toBe(false);
    expect(sameNameFamily("spec-02.md", "spec.md")).toBe(false);
    expect(sameNameFamily("spec.md", "spec-2.md")).toBe(false);
    expect(sameNameFamily("other.md", "spec.md")).toBe(false);
    expect(sameNameFamily("Makefile-2", "Makefile")).toBe(true);
    expect(sameNameFamily("Makefile-2.txt", "Makefile")).toBe(false);
    expect(sameNameFamily("cafe\u0301-2.md", "caf\u00e9.md")).toBe(true);
  });

  it("reuseIn verifies exact filename and sha256 strictly inside dir without following symlinks (#5378)", () => {
    const dir = join(tmp(), "attach");
    const outside = join(tmp(), "secret.txt");
    const u = new Uploads(join(tmp(), "uploads"));
    const body = Buffer.from("unchanged payload");
    const digest = createHash("sha256").update(body).digest("hex");
    const [placed] = u.moveToDir([u.stage("report.pdf", body, "application/pdf").id], dir);
    expect(reuseIn(dir, placed!.name, digest)).toMatchObject({ name: "report.pdf", path: placed!.path, size: body.length, type: "application/pdf" });
    expect(reuseIn(dir, placed!.name, "0".repeat(64))).toBeNull();
    expect(reuseIn(dir, "missing.pdf", digest)).toBeNull();
    expect(reuseIn(dir, "../secret.txt", digest)).toBeNull();
    expect(reuseIn(dir, ".hidden", digest)).toBeNull();
    writeFileSync(join(dir, "has space.txt"), body);
    expect(reuseIn(dir, "has space.txt", digest, true)).toBeNull();
    expect(reuseIn(dir, "has space.txt", digest, false)?.name).toBe("has space.txt");
    writeFileSync(outside, body);
    symlinkSync(outside, join(dir, "link.txt"));
    expect(reuseIn(dir, "link.txt", digest)).toBeNull();
  });

  it("sweeps stale staging dirs", () => {
    const u = new Uploads(join(tmp(), "uploads"));
    const a = u.stage("x.txt", Buffer.from("x"), "text/plain");
    const old = new Date(Date.now() - 3 * 86400_000);
    utimesSync(join(u.dir, a.id), old, old);
    expect(sweepDir(u.dir, 86400_000)).toEqual([a.id]);
    expect(existsSync(join(u.dir, a.id))).toBe(false);
  });
});

describe("moving a file", () => {
  it("copies it across file systems where a rename cannot (EXDEV), never over a file already there", () => {
    const dir = mkdtempSync(join(tmpdir(), "agentswitch-move-"));
    const exdev = () => { throw Object.assign(new Error("EXDEV: cross-device link not permitted"), { code: "EXDEV" }); };
    writeFileSync(join(dir, "a.png"), "picture");
    moveFile(join(dir, "a.png"), join(dir, "b.png"), exdev);
    expect(readFileSync(join(dir, "b.png"), "utf8")).toBe("picture");
    expect(existsSync(join(dir, "a.png"))).toBe(false);
    writeFileSync(join(dir, "c.png"), "other");
    expect(() => moveFile(join(dir, "c.png"), join(dir, "b.png"), exdev)).toThrow(/EEXIST/);
    expect(readFileSync(join(dir, "b.png"), "utf8")).toBe("picture");
    // Any other failure is said as it is.
    expect(() => moveFile(join(dir, "c.png"), join(dir, "d.png"), () => { throw Object.assign(new Error("EACCES"), { code: "EACCES" }); })).toThrow("EACCES");
    expect(existsSync(join(dir, "c.png"))).toBe(true);
  });
});

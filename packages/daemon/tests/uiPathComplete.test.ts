/** Folder paths completed as zsh does (ui/lib/pathComplete.js, user #310); the Mac's PathCompletionTests and the
 *  phones' check the same rules. Made-up folder names only. */
import { join, resolve } from "node:path";
import { describe, expect, it } from "vitest";

type Split = { head: string; folder: string; word: string };
type Lib = {
  split: (typed: string) => Split;
  matches: (names: string[], word: string) => string[];
  commonPrefix: (names: string[]) => string;
  tab: (typed: string, found: string[]) => { write: string } | { cycle: true } | null;
};
const { commonPrefix, matches, split, tab } = (await import(join(resolve(import.meta.dirname, "..", "ui"), "lib/pathComplete.js"))) as Lib;

const home = ["Desktop", "Documents", "dev", "Downloads", ".config", "Music"];

describe("path completion", () => {
  it("splits what is typed at its last slash", () => {
    expect(split("~/Desktop/Pro")).toEqual({ head: "~/Desktop/", folder: "~/Desktop/", word: "Pro" });
    expect(split("/tmp/")).toEqual({ head: "/tmp/", folder: "/tmp/", word: "" });
    expect(split("~")).toEqual({ head: "~/", folder: "~", word: "" });
    expect(split("Des")).toEqual({ head: "~/", folder: "~", word: "Des" });
    expect(split("dev/ap")).toEqual({ head: "~/dev/", folder: "~/dev/", word: "ap" });
    expect(split("  /a/b")).toEqual({ head: "/a/", folder: "/a/", word: "b" });
  });

  it("matches in zsh's order", () => {
    expect(matches(home, "D")).toEqual(["Desktop", "Documents", "Downloads"]);
    expect(matches(home, "d")).toEqual(["dev"]);
    expect(matches(home, "do")).toEqual(["Documents", "Downloads"]);
    expect(matches(home, "sic")).toEqual(["Music"]);
    expect(matches(home, "zz")).toEqual([]);
    expect(matches(["b", "A", "c"], "")).toEqual(["A", "b", "c"]);
  });

  it("finds the start they share", () => {
    expect(commonPrefix(["Documents", "Downloads"])).toBe("Do");
    expect(commonPrefix(["app", "APPS"])).toBe("app");
    expect(commonPrefix([])).toBe("");
  });

  it("does on Tab what zsh does", () => {
    expect(tab("~/Des", ["Desktop"])).toEqual({ write: "~/Desktop/" });
    expect(tab("Des", ["Desktop"])).toEqual({ write: "~/Desktop/" });
    expect(tab("~/D", ["Documents", "Downloads"])).toEqual({ write: "~/Do" });
    expect(tab("~/do", ["Documents", "Downloads"])).toEqual({ write: "~/Do" });
    expect(tab("~/Do", ["Documents", "Downloads"])).toEqual({ cycle: true });
    expect(tab("~/o", ["Documents", "Downloads"])).toEqual({ write: "~/Do" });
    expect(tab("~/si", ["Music", "Basic"])).toEqual({ cycle: true });
    expect(tab("~/zz", [])).toBeNull();
  });
});

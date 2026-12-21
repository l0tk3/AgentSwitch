// Codex 0.177.3 marks its input with » instead of › while the reasoning effort is ultra (probe #3861, env -i, a throwaway
// CODEX_HOME, a fake key, nothing sent). Rows below are as that probe read them off a resumed session, dim kept: the old
// messages' own › is dim, the input's mark is not. Before the fix (7d272a06) all but the control failed (draft, missing,
// missing, null, draft, ""). The error block in the auto-retry case is put together by the shape that reader takes, not read
// off a real screen: no turn was run to make one.
import { describe, expect, it } from "vitest";
import { inputState, printedSince } from "../src/terminals/host.js";
import { codexErrorOnScreen } from "../src/terminals/autoRetry.js";

const row = (text: string, dim: (i: number) => boolean = () => false) => ({ text, dim: [...text].map((_, i) => dim(i)) });
const old = (text: string) => row(text, (i) => i < 2);                 // an old message: `› ` dim
const placeholder = (mark: string) => row(`${mark} Ask Codex to do anything`, (i) => i >= 2);
const rule = row("─".repeat(100));
const footer = [row("  GPT-6.3-Astra ultra · ~/work"), row("  ← for agents · ? for shortcuts")];
const history = [row("  >_ OpenAI Codex (v0.177.3)"), old("› first old message"), row("• ok: first old message"), old("› second old message"), row("• ok: second old message")];

describe("Codex at ultra effort (» for ›)", () => {
  it("control: the same screen at other efforts reads empty", () => {
    expect(inputState([...history, rule, placeholder("›"), rule, ...footer])).toBe("empty");
  });
  it("an empty input under old messages is empty, not a draft (user #3855: Ready · 打不进去：输入框里有字)", () => {
    expect(inputState([...history, rule, placeholder("»"), rule, ...footer])).toBe("empty");
  });
  it("an empty input on a fresh screen is empty, not missing", () => {
    expect(inputState([row("  >_ OpenAI Codex (v0.177.3)"), rule, placeholder("»"), rule, ...footer])).toBe("empty");
  });
  it("typing at ultra is a draft by the input's own row", () => {
    expect(inputState([row("  >_ OpenAI Codex (v0.177.3)"), rule, row("» hi"), rule, ...footer])).toBe("draft");
  });
  it("auto-retry reads an error above the » input", () => {
    const lines = ["• ok: first old message", "■ stream disconnected before completion: error sending request", "", "─".repeat(100), "» Ask Codex to do anything", "─".repeat(100), "  GPT-6.3-Astra ultra · ~/work", "  ← for agents · ? for shortcuts"];
    expect(codexErrorOnScreen(lines)).toBe("stream disconnected before completion: error sending request");
  });
  it("with no input on screen, an old message's dim › is not taken for one", () => {
    expect(inputState([...history, row("  Select a model"), row("  1. gpt-6.3-astra")])).toBe("missing");
  });
  it("Shell mode's ! below an answer that quotes a non-dim `› 示例` reads missing, not a draft (review #3907)", () => {
    expect(inputState([...history, row("› 示例"), rule, row("!"), rule, row("                                    Shell mode")])).toBe("missing");
    expect(inputState([...history, row("› 示例"), rule, row("! ls"), rule])).toBe("missing");
    expect(inputState([row("› 示例"), row("  │ ! ls")])).toBe("missing");
    // A `!` that is the start of an old line's words, dim, is not the shell.
    expect(inputState([rule, placeholder("»"), rule, row("! old", (i) => i < 1)])).toBe("empty");
  });

  it("a line of Shell mode's command under its ! reads missing, empty or not; the input's own second line does not (review #3918, #3919)", () => {
    const below = [rule, row("  GPT-6.3-Astra ultra · ~/work"), row("                                    Shell mode")];
    // As real Codex 0.177.3 drew it at 80 columns: `! example`, a pasted line `  › other` (#3918).
    expect(inputState([...history, rule, row("! example"), row("  › other"), ...below])).toBe("missing");
    // At 36 columns the pasted line held only `› `: `  ›` (#3919).
    expect(inputState([...history, rule, row("! example"), row("  ›"), ...below])).toBe("missing");
    // The agent's input on two lines is still its input, with something in it.
    expect(inputState([...history, rule, row("› first line"), row("  second line"), rule, ...footer])).toBe("draft");
  });

  it("old messages and Shell mode's ! (no input mark on screen) read missing", () => {
    expect(inputState([...history, rule, row("!"), rule, row("                                    Shell mode")])).toBe("missing");
  });
  it("a dim › below the input (an old message shown under it) is passed over for the input above", () => {
    expect(inputState([rule, placeholder("›"), rule, old("› first old message")])).toBe("empty");
    expect(inputState([rule, placeholder("»"), rule, old("› first old message")])).toBe("empty");
    expect(inputState([rule, row("» hi"), rule, old("› first old message")])).toBe("draft");
  });
  it("behind indent or a pane's border, the dim of the mark itself is what counts", () => {
    const behind = (text: string, dimMark: boolean) => row(text, (i) => (dimMark && text[i] === "›") || (!dimMark && i > text.indexOf("›") + 1));
    expect(inputState([behind("  │ › old message", true)])).toBe("missing");
    expect(inputState([behind("    › old message", true)])).toBe("missing");
    expect(inputState([behind("  │ › Ask Codex to do anything", false)])).toBe("empty");
    expect(inputState([row("  │ » hi")])).toBe("draft");
  });
  it("an indented old message under an error is not the error's wrapped tail (review #3892)", () => {
    for (const prefix of ["  › ", "  » ", "  │ › "]) {
      const text = `${prefix}old question`, at = prefix.search(/[›»]/u);
      const lines = [row("■ 503 Service Unavailable"), row(text, (i) => i === at), rule, placeholder("»"), rule];
      expect(codexErrorOnScreen(lines)).toBeNull();
    }
    expect(codexErrorOnScreen([row("■ 503 Service Unavailable"), row("  still offline"), rule, placeholder("»"), rule])).toBe("503 Service Unavailable still offline");
  });
  it("what a command printed stops at the » input", () => {
    const before = ["› old", "» Ask Codex to do anything"];
    const after = ["› old", "• Model changed to gpt-6.3-astra ultra", "» Ask Codex to do anything", "  ← for agents · ? for shortcuts"];
    expect(printedSince(before, after)).toBe("Model changed to gpt-6.3-astra ultra");
  });
});

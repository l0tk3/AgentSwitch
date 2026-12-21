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
  it("what a command printed stops at the » input", () => {
    const before = ["› old", "» Ask Codex to do anything"];
    const after = ["› old", "• Model changed to gpt-6.3-astra ultra", "» Ask Codex to do anything", "  ← for agents · ? for shortcuts"];
    expect(printedSince(before, after)).toBe("Model changed to gpt-6.3-astra ultra");
  });
});

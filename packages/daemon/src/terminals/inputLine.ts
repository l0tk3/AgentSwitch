/** An agent's own input line on its screen: its mark, then a space or nothing. `›` is Codex's, `❯` Claude Code's, and
 *  `»` Codex's while its reasoning effort is ultra (seen on 0.177.3; every other effort, max too, keeps `›`; #3861,
 *  user #3855: Ready · 打不进去：输入框里有字 — the `»` input was passed over and an old message above it taken for one).
 *  A mark may stand behind a pane's border (`│ ›`). */
const INPUT_MARK = /^\s*(?:[│|]\s*)?([›❯»])(?=\s|$)/u;

/** Where what follows the mark begins in `text` when `text` is an agent's input line; -1 when it is not. With `dim`
 *  (which of its characters are dim, as `screenRows` reads them), a row whose `›` or `»` is dim is not the input but
 *  one of Codex's earlier messages, which it draws with a dim mark (0.177.3); its input's mark is never dim. */
export function inputMarkEnd(text: string, dim?: readonly boolean[]): number {
  const m = INPUT_MARK.exec(text);
  if (!m) return -1;
  const end = m[0].length;
  if (m[1] !== "❯" && dim?.[end - 1]) return -1;
  return end;
}

/** Claude Code's first run in a folder of its own (an isolated profile's, made empty) is a setup of several screens —
 *  the text style, how to sign in, the code from the browser, the security notes — drawn on its screen alone, before
 *  it has a session. A screen that shows the record had nothing to show and turned (2026-12-12, user #486/#487, #490:
 *  say so and offer the terminal). Read off the rows the screen shows now: once it is through, they are gone. */

const SETUP = [
  /Choose the text style that looks best with your terminal/i,
  /Select login method/i,
  /Paste code here if prompted/i,
  /Browser didn't open\? Use the url below to sign in/i,
  /^\s*Security notes:/im,
  /Use Claude Code's terminal setup\?/i,
];

/** What a screen that shows the record says while Claude Code sets itself up; null when its screen shows no setup. */
export function setupOnScreen(lines: readonly string[], harness: string | undefined): string | null {
  if (harness !== "claude-code") return null;
  const text = lines.join("\n");
  return SETUP.some((r) => r.test(text)) ? "Claude Code 在做首次设置（选外观、登录），这几步只能在终端视图里完成。" : null;
}

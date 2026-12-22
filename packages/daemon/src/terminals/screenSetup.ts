/** An agent's first run in a folder of its own (an isolated profile's, made empty) is a setup of several screens, drawn
 *  on its screen alone before it has a session. A screen that shows the record had nothing to show and turned
 *  (2026-12-12, user #486/#487, #490: say so and offer the terminal). Read off the rows the screen shows now: once it
 *  is through, they are gone.
 *  - Claude Code: the text style, how to sign in, the code from the browser, the security notes.
 *  - Antigravity CLI (read off 1.5.26 and 1.5.31 in a pty, 2026-12-16, user #2535): the colour scheme, the terms of service and
 *    data use (a box to tick, Previous and Done), and, signed in to nothing, the way to sign in.
 *  - Codex (read off the installed one in a pty, 2026-12-16): signed in to nothing, its welcome and the ways to sign in,
 *    the same heading over each of them.
 *  - pi (read off 1.10.0 `FirstTimeSetupComponent`, 2026-12-22): anonymous usage data sharing opt-in on a fresh home. */

/** A screen of its setup: every one of `all` stands on it. Antigravity's and Codex's are read as a heading with what
 *  is done on that screen (a button, its keys): a reply that quotes a heading is not one (review #2608). A heading's
 *  words may be broken over rows on a narrow screen. */
type SetupScreen = { readonly all: readonly RegExp[] };
const one = (r: RegExp): SetupScreen => ({ all: [r] });

const SETUP: ReadonlyMap<string, { readonly screens: readonly SetupScreen[]; readonly says: string }> = new Map([
  ["claude-code", {
    screens: [
      /Choose the text style that looks best with your terminal/i,
      /Select login method/i,
      /Paste code here if prompted/i,
      /Browser didn't open\? Use the url below to sign in/i,
      /^\s*Security notes:/im,
      /Use Claude Code's terminal setup\?/i,
    ].map(one),
    says: "Claude Code 在做首次设置（选外观、登录），这几步只能在终端视图里完成",
  }],
  ["agy", {
    screens: [
      { all: [/^\s*Choose\s+your\s+color\s+scheme:/im, /\[Next\]/] },
      { all: [/^\s*Terms\s+of\s+Service\s+&\s+Data\s+Use\s*$/im, /\[Done\]/] },
      { all: [/You\s+are\s+currently\s+not\s+signed\s+in\./i, /^\s*Select\s+login\s+method:\s*$/im] },
    ],
    says: "Antigravity 在做首次设置（选配色、同意条款、登录），这几步只能在终端视图里完成",
  }],
  ["codex", {
    screens: [
      { all: [/^\s*Welcome\s+to\s+Codex,\s+OpenAI's\s+command-line\s+coding\s+agent\s*$/im, /^\s*Press\s+enter\s+to\s+continue\s*$/im] },
    ],
    says: "Codex 还没有登录，选登录方式和登录只能在终端视图里完成",
  }],
  ["pi", {
    screens: [
      {
        all: [
          /^\s*→\s+Share\s+anonymous\s+usage\s+data\s*\n\s+Don't\s+share\s*$/im,
          /↑↓\s+navigate\s+\S+\s+finish\s+\S+\s+skip\s+setup/i,
        ],
      },
      {
        all: [
          /^\s+Share\s+anonymous\s+usage\s+data\s*\n\s*→\s+Don't\s+share\s*$/im,
          /↑↓\s+navigate\s+\S+\s+finish\s+\S+\s+skip\s+setup/i,
        ],
      },
    ],
    says: "pi 在做首次设置（匿名用量数据选项），这一步只能在终端视图里完成",
  }],
]);

/** What a screen that shows the record says while the agent sets itself up; null when its screen shows no setup. */
export function setupOnScreen(lines: readonly string[], harness: string | undefined): string | null {
  const setup = harness === undefined ? undefined : SETUP.get(harness);
  if (!setup) return null;
  const text = lines.join("\n");
  return setup.screens.some((screen) => screen.all.every((r) => r.test(text))) ? setup.says : null;
}

/** 1-bit in-memory PTY input-dirty tracking & minimal slash-command detection (`#5730`).
 *
 *  Privacy & side-channel contract (user #5728/#5729):
 *  - `dirty` is a pure 1-bit in-memory boolean: no keystroke contents, lengths, or timestamps are recorded; nothing is
 *    ever persisted to `meta.json`, written to logs/audit, or exposed in any API field.
 *  - Ordinary typing (prompts, passwords, file paths, command arguments) is NEVER retained in memory: `cmdToken` only
 *    accumulates a leading `/[A-Za-z][\w:.-]*` command name (max 64 chars) so `host.byPerson` can distinguish user-opened
 *    `/model` menus from agent permission prompts; anything not starting with `/`, anything with a second `/`, and every
 *    argument character after the first space is discarded immediately.
 *  - Conservative default: starts `dirty = true` on `spawn` and `restore` so unknown/restored input boxes fall back to
 *    full screen draft detection. Cleared to `false` only when (a) a turn finishes cleanly (`ok === true`) with zero human
 *    input touches and zero interrupts (`Esc` / `Ctrl-C` / `poke` / `StopCancelled`) since it started, or (b) the screen
 *    positively reports `"empty"` while idle.
 *  - Safety boundary: when `dirty === false`, `TerminalHost` may only skip fragile screen `"draft"` false positives;
 *    screen checks for choices, first-run setup, `agy` rating prompts, `stillWaiting`, and `"missing"` (`!`/`:` shell
 *    mode or absent input box) ALWAYS remain enforced. */

import { isAgentCommand } from "./screenDetect.js";

/** Maximum length of a slash-command name token tracked in memory (e.g. `/model`, `/prompts:fix`). */
const MAX_CMD_TOKEN = 64;
const CMD_CHAR = /^[A-Za-z0-9_:.-]$/;

/** Named keys on `/terminals/:id/keys` that only scroll/refresh the viewport and never modify the input box. */
const VIEWPORT_ONLY_KEYS: ReadonlySet<string> = new Set(["wheel-up", "wheel-down", "pgup", "pgdn", "ctrl-l"]);

export type RawInputResult = {
  /** True when `data` contained any real keyboard/control input (ignoring focus `CSI I/O` and mouse reports). */
  readonly typing: boolean;
  /** One boolean per non-pasted Enter (`\r`, `\n`, Kitty Enter) in `data`: true if the entered line was a slash command. */
  readonly submits: readonly boolean[];
};

export type KeysInputResult = {
  /** True when `keys` contained any non-viewport key (for `userActed` / auto-retry cancellation). */
  readonly typing: boolean;
  /** True when `keys` included `enter`. */
  readonly submitted: boolean;
};

export class PtyInputTracker {
  /** 1-bit conservative flag: true whenever the user may have unsent text in the terminal input box (or we have not
   *  yet observed a clean untouched turn completion / positively empty idle screen). */
  private _dirty = true;
  /** True when human editing input entered the PTY without a subsequent submit or positively empty screen: survives
   *  hook/background-driven turns (e.g. Claude `wait` hook or `AgyStop` continuation) that do not consume the PTY box. */
  private pendingDraft = false;
  /** True if any human editing input touched the PTY since the current turn began. */
  private touchedInTurn = false;
  /** True if an interrupt (`Esc`, `Ctrl-C`, `poke`, `StopCancelled`, `USER_CANCELED`) happened during the current turn:
   *  the CLI may restore the interrupted prompt into the input box on stop (review #3975). */
  private interruptedInTurn = false;
  /** Tracks bracketed paste (`\x1b[200~` … `\x1b[201~`) so embedded newlines do not count as Enter. */
  private inBracketedPaste = false;
  /** Slash-command name buffer ONLY: `""` at line start (leading spaces skipped), `"/..."` while reading the command
   *  token before the first space, or `null` once the line cannot be a slash command. Never stores non-`/` text or args. */
  private cmdToken: string | null = "";
  /** True once a valid `/cmd` was followed by whitespace; subsequent argument bytes are completely ignored. */
  private cmdArgPhase = false;

  get dirty(): boolean { return this._dirty; }

  /** Conservative mark: terminal restored across daemon restart, or agent/learning may have left text in the box. */
  markDirty(): void {
    this._dirty = true;
    this.pendingDraft = true;
    this.touchedInTurn = true;
  }

  /** Interrupt (`Esc` from `poke`, `StopCancelled`, `USER_CANCELED`, Codex `state=idle`): CLI may restore prompt text. */
  onInterrupt(): void {
    this._dirty = true;
    this.pendingDraft = true;
    this.touchedInTurn = true;
    this.interruptedInTurn = true;
    this.resetCmd();
  }

  /** Daemon itself cleanly submitted a message into a verified-clear input box (`host.say`). */
  onSystemSubmit(): void {
    this.pendingDraft = false;
    this.touchedInTurn = false;
    this.interruptedInTurn = false;
    this.inBracketedPaste = false;
    this.resetCmd();
  }

  /** Main session entered `working`: start tracking touches/interrupts for this turn (preserving `pendingDraft` in case
   *  this turn was started by a hook or background event while an unsent draft sat in the PTY input box). */
  onTurnStarted(): void {
    this.touchedInTurn = false;
    this.interruptedInTurn = false;
    this.inBracketedPaste = false;
    this.resetCmd();
  }

  /** Main turn finished: clear `dirty` ONLY when it completed cleanly (`ok === true`) with zero user input, zero
   *  unsubmitted draft, and zero interrupts; a failed turn conservatively marks `dirty = true` in case the CLI restored the prompt. */
  onTurnEnded(ok: boolean): void {
    if (!ok) {
      this._dirty = true;
      this.pendingDraft = true;
      return;
    }
    if (!this.touchedInTurn && !this.interruptedInTurn && !this.pendingDraft) {
      this._dirty = false;
    }
  }

  /** Screen positively reported `"empty"` while idle (not learning commands): clear `dirty` and `pendingDraft`. */
  onScreenEmpty(): void {
    this._dirty = false;
    this.pendingDraft = false;
  }

  /** User acted through `POST /terminals/:id/input` (`submit: false`) or `/attach`. */
  onUserDraft(): void {
    this._dirty = true;
    this.pendingDraft = true;
    this.touchedInTurn = true;
    this.resetCmd();
  }

  /** User submitted through `POST /terminals/:id/input` (`submit: true`). */
  onUserSubmit(isCommand: boolean): void {
    this.resetCmd();
    if (isCommand) {
      this._dirty = true;
      this.pendingDraft = true;
      this.touchedInTurn = true;
    } else {
      this.pendingDraft = false;
    }
  }

  /** User pressed named keys through `POST /terminals/:id/keys`. */
  onUserKeys(keys: readonly string[]): KeysInputResult {
    let typing = false;
    let submitted = false;
    for (const key of keys) {
      if (VIEWPORT_ONLY_KEYS.has(key) || key.startsWith("click:")) continue;
      typing = true;
      if (key === "enter") {
        submitted = true;
        this.pendingDraft = false;
        this.resetCmd();
      } else if (key === "esc" || key === "ctrl-c") {
        this.onInterrupt();
      } else {
        this._dirty = true;
        this.pendingDraft = true;
        this.touchedInTurn = true;
        if (key === "backspace") this.cmdBackspace();
        else this.cmdToken = null;
      }
    }
    return { typing, submitted };
  }

  /** User typed raw bytes through `POST /terminals/:id/write`. Parses terminal control/escape sequences so focus and
   *  mouse reports are ignored, bracketed-paste newlines do not submit, and only leading `/cmd` tokens (never regular
   *  text or arguments) touch `cmdToken`. */
  onUserRaw(data: string): RawInputResult {
    let typing = false;
    const submits: boolean[] = [];
    for (let i = 0; i < data.length;) {
      const ch = data[i]!;
      if (ch === "\x1b") {
        const next = data[i + 1];
        if (next === undefined) {
          // Bare Esc at end of chunk.
          typing = true;
          this.onInterrupt();
          i += 1;
          continue;
        }
        if (next === "[") {
          // Legacy X10 mouse report: CSI M Cb Cx Cy (6 bytes).
          if (data[i + 2] === "M" && i + 5 < data.length) { i += 6; continue; }
          let j = i + 2;
          while (j < data.length) {
            const c = data.charCodeAt(j);
            if (c >= 0x40 && c <= 0x7e) { j += 1; break; }
            if (c < 0x20 || c > 0x3f) break;
            j += 1;
          }
          const seq = data.slice(i, j);
          i = j;
          // Ignore focus in/out (`CSI I`, `CSI O`) and SGR mouse reports (`CSI < ... M/m`).
          if (seq === "\x1b[I" || seq === "\x1b[O" || /^\x1b\[<[\d;]+[Mm]$/.test(seq)) continue;
          if (seq === "\x1b[200~") {
            typing = true;
            this.inBracketedPaste = true;
            this._dirty = true;
            this.pendingDraft = true;
            this.touchedInTurn = true;
            continue;
          }
          if (seq === "\x1b[201~") {
            typing = true;
            this.inBracketedPaste = false;
            continue;
          }
          typing = true;
          // PgUp / PgDn scroll without modifying the input box.
          if (seq === "\x1b[5~" || seq === "\x1b[6~") continue;
          // Kitty Enter (`CSI 13 u` / `CSI 13;1 u`) vs Shift+Enter (`CSI 13;2 u`).
          if (/^\x1b\[13(?:;1)?u$/.test(seq) && !this.inBracketedPaste) {
            const isCmd = this.finishCommandCheck();
            this.pendingDraft = isCmd;
            submits.push(isCmd);
            continue;
          }
          // Kitty Esc (`CSI 27 u` / `CSI 27;1 u`).
          if (/^\x1b\[27(?:;1)?u$/.test(seq)) {
            this.onInterrupt();
            continue;
          }
          // Arrows (history up/down), Delete, Home/End, Shift+Tab, Shift+Enter, etc.
          this._dirty = true;
          this.pendingDraft = true;
          this.touchedInTurn = true;
          continue;
        }
        if (next === "O") {
          typing = true;
          this._dirty = true;
          this.pendingDraft = true;
          this.touchedInTurn = true;
          i += Math.min(3, data.length - i);
          continue;
        }
        if (next === "\r" || next === "\n") {
          // Alt+Enter inserts a newline in the input box without submitting.
          typing = true;
          this._dirty = true;
          this.pendingDraft = true;
          this.touchedInTurn = true;
          this.cmdToken = null;
          i += 2;
          continue;
        }
        // Any other ESC sequence (or Esc + printable key).
        typing = true;
        this.onInterrupt();
        i += 2;
        continue;
      }

      i += 1;
      if (ch === "\r" || ch === "\n") {
        typing = true;
        if (this.inBracketedPaste) {
          this._dirty = true;
          this.pendingDraft = true;
          this.touchedInTurn = true;
          this.cmdToken = null;
        } else {
          const isCmd = this.finishCommandCheck();
          this.pendingDraft = isCmd;
          submits.push(isCmd);
        }
      } else if (ch === "\x03") {
        typing = true;
        this.inBracketedPaste = false;
        this.onInterrupt();
      } else if (ch === "\x15" || ch === "\x17" || ch === "\x0b") {
        typing = true;
        this._dirty = true;
        this.pendingDraft = true;
        this.touchedInTurn = true;
        this.inBracketedPaste = false;
        this.resetCmd();
      } else if (ch === "\x0c") {
        // Ctrl-L: screen redraw only, does not edit the input box.
        typing = true;
      } else if (ch === "\x7f" || ch === "\b") {
        typing = true;
        this._dirty = true;
        this.pendingDraft = true;
        this.touchedInTurn = true;
        this.cmdBackspace();
      } else if (ch >= " ") {
        typing = true;
        this._dirty = true;
        this.pendingDraft = true;
        this.touchedInTurn = true;
        this.cmdChar(ch);
      } else {
        // Tab or other control character.
        typing = true;
        this._dirty = true;
        this.pendingDraft = true;
        this.touchedInTurn = true;
        this.cmdToken = null;
      }
    }
    return { typing, submits };
  }

  private resetCmd(): void {
    this.cmdToken = "";
    this.cmdArgPhase = false;
  }

  private finishCommandCheck(): boolean {
    const ok = this.cmdToken !== null && isAgentCommand(this.cmdToken);
    this.resetCmd();
    return ok;
  }

  private cmdBackspace(): void {
    if (this.cmdToken === null || this.cmdArgPhase) return;
    if (this.cmdToken.length > 0) this.cmdToken = this.cmdToken.slice(0, -1);
  }

  private cmdChar(ch: string): void {
    if (this.cmdToken === null || this.cmdArgPhase) return;
    if (this.cmdToken === "") {
      if (ch === " ") return;
      if (ch === "/") { this.cmdToken = "/"; return; }
      this.cmdToken = null;
      return;
    }
    if (ch === " ") {
      if (isAgentCommand(this.cmdToken)) this.cmdArgPhase = true;
      else this.cmdToken = null;
      return;
    }
    if (this.cmdToken.length < MAX_CMD_TOKEN && CMD_CHAR.test(ch)) {
      this.cmdToken += ch;
      return;
    }
    this.cmdToken = null;
  }
}

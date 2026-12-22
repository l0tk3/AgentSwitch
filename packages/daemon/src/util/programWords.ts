/** What an agent's own program puts in the user's place in a conversation, known by how it opens (Claude Code's words,
 *  seen up to 2.1.354). One list for all who must tell it from what a person typed: the room (rooms/delivery.ts), 撤回
 *  (rooms/rewind.ts), the session lists (sessions/jsonl.ts). A program changing a word is put right here alone. */

/** Before a prompt entered after an Esc: `[Request interrupted by user]`, `… for tool use]`. */
const INTERRUPTED = String.raw`\[Request interrupted[^\]\n]*\]\s*`;
const PASTED = String.raw`<pasted_content[^>]*>\s*`;
const BEFORE = new RegExp(String.raw`^\s*(?:${INTERRUPTED}|${PASTED})*`);

/** `text` without what the program may put before a prompt: the word of an Esc, a paste's opening. */
export function pastProgramWords(text: string): string {
  return text.replace(BEFORE, "");
}

/** The same, and the tag a background task's end comes in, in whatever order they stand: before a room's message. */
const BEFORE_ROOM = new RegExp(String.raw`^\s*(?:${INTERRUPTED}|${PASTED}|<task-notification>\s*)*`);
export function pastAllWrapping(text: string): string {
  return text.replace(BEFORE_ROOM, "");
}

/** Opens with a tag only the program writes, an Esc's word before it at most. For what is done unasked (a member taken
 *  back by itself): words a person can type, `Stop hook …`, are theirs here (review #4282). */
const TAGGED = new RegExp(String.raw`^\s*(?:${INTERRUPTED})*<(?:task-notification|system-reminder)>`);
export function isProgramTagged(text: string): boolean {
  return TAGGED.test(text);
}

/** Opens as a turn the program starts by itself: a background task's end, a reminder, another session's message, a stop
 *  hook's words. */
const OWN_TURN = /^(?:<task-notification|<system-reminder|\[SYSTEM NOTIFICATION|<cross-session-message|Stop hook)/;
export function isProgramTurn(text: string): boolean {
  return OWN_TURN.test(pastProgramWords(text));
}

/** Opens as something the program keeps in the user's place that no one typed: the word of an Esc alone, the note over a
 *  command's output, the instructions files. */
const KEPT_NOTE = /^(?:Caveat:|\[Request interrupted|# AGENTS\.md|<environment_context|<user_instructions)/i;
export function isProgramNote(text: string): boolean {
  return KEPT_NOTE.test(text);
}

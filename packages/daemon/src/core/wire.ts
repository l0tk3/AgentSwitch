/** The API an address speaks (docs/profiles-v0.md §3.6.3): OpenAI's Chat Completions, its Responses, Anthropic's
 *  Messages. Kept with a key profile (profiles/store.ts) and told to its agent (terminals/keyedProviders.ts). */
export const WIRES = ["chat", "responses", "messages"] as const;
export type Wire = (typeof WIRES)[number];

/** An address of Anthropic's API without its `/v1`, however it was typed. */
export const anthropicRoot = (base: string): string => base.replace(/\/+$/, "").replace(/\/v1$/, "");

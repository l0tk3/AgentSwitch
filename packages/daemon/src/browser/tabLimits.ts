/** What an agent's tab keeps of its page (docs/browser-v0.md §10, #1368 step 3): no private Playwright MCP fields are
 *  patched. Bounded request and console records live in our own public-event store (heldTraffic.ts), Playwright MCP
 *  connections are closed after idle so Playwright's own Tab buffers are released, and each console message's argument
 *  handles are disposed as it arrives via the public `page.on("console")` event. */

/** The newest requests kept per tab since its last navigation (matching Playwright's own `page.requests()` cap). */
export const TAB_REQUESTS = 100;
/** The newest console and page-error messages kept per tab (matching Playwright's own `page.consoleMessages()` cap). */
export const TAB_EVENTS = 200;
/** How long an agent's Playwright MCP connection may sit idle before its inner server is closed to free Tab memory. */
export const IDLE_RECYCLE_MS = 5 * 60_000;

type ConsolePage = { on(event: "console", listener: (message: { args?(): readonly { dispose?(): Promise<void> }[] }) => void): unknown };

const isFunction = (f: unknown): boolean => typeof f === "function";

/** Lets go of each console message's argument handles as it arrives on `page`. */
export function releaseConsoleArgs(page: unknown): void {
  if (!page || typeof page !== "object" || !isFunction((page as Partial<ConsolePage>).on)) return;
  try {
    (page as ConsolePage).on("console", (message) => {
      for (const arg of message.args?.() ?? []) void arg.dispose?.().catch(() => undefined);
    });
  } catch { /* not a page that tells its console */ }
}

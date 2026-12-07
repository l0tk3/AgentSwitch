/** The line an agent's screen shows while it tries to reach its service again (terminals/screenTrouble.ts,
 *  docs/simple-view-v0.md §5.19). */

import { describe, expect, it } from "vitest";
import { retryOnScreen, spanMs, troubleOnScreen } from "../src/terminals/screenTrouble.js";

describe("an agent that tries to reach its service again", () => {
  it("reads Claude Code's and Codex's lines, without their marks", () => {
    expect(troubleOnScreen(["⏺ Reading the file", "", "✻ Working… (12s)", "  ⎿  API Error (Connection error.) · Retrying in 5 seconds… (attempt 4/10)", "", "─────", "❯ ", "─────"]))
      .toBe("API Error (Connection error.) · Retrying in 5 seconds… (attempt 4/10)");
    expect(troubleOnScreen(["■ stream disconnected before completion: error sending request; retrying 2/5 in 400ms…"]))
      .toBe("stream disconnected before completion: error sending request; retrying 2/5 in 400ms…");
    expect(troubleOnScreen(["• Reconnecting... 2/5", "", "› "])).toBe("Reconnecting... 2/5");
  });

  it("takes neither an answer that has the word in it nor a line far up the screen", () => {
    expect(troubleOnScreen(["⏺ I am retrying the build now and reconnecting the socket.", "❯ "])).toBeNull();
    expect(troubleOnScreen(["  ⎿  API Error · Retrying in 5 seconds… (attempt 4/10)", ...Array.from({ length: 12 }, (_, i) => `line ${i}`)])).toBeNull();
    expect(troubleOnScreen([])).toBeNull();
  });

  it("reads Claude Code's new line while the API is silent (user #943)", () => {
    expect(troubleOnScreen(["✻ Waiting for API response · will retry in 2m 7s · check your network", "", "❯ "]))
      .toBe("Waiting for API response · will retry in 2m 7s · check your network");
  });
});

describe("what the agent waits for before it tries again (user #943)", () => {
  const now = 1_000_000;
  const read = (...rows: string[]) => { const r = retryOnScreen([...rows, "", "─────", "❯ ", "─────", "  ⏵⏵ accept edits on"], now); return r && { text: r.text, in: r.retryAt === null ? null : r.retryAt - now, attempt: r.attempt }; };

  it("reads a span as the agents write one", () => {
    expect(spanMs("2m 7s")).toBe(127_000);
    expect(spanMs("45s")).toBe(45_000);
    expect(spanMs("5 seconds")).toBe(5_000);
    expect(spanMs("400ms")).toBe(400);
    expect(spanMs("1h 3m")).toBe(3_780_000);
    expect(spanMs("soon")).toBeNull();
  });

  it("reads Claude Code's lines", () => {
    expect(read("✻ Waiting for API response · will retry in 2m 7s · check your network")).toEqual({ text: "Waiting for API", in: 127_000, attempt: null });
    expect(read("✻ Waiting for API response · will retry in 6m · check your network")).toEqual({ text: "Waiting for API", in: 360_000, attempt: null });
    expect(read("✻ API error · retrying in 12s · attempt 2/10")).toEqual({ text: "API Error", in: 12_000, attempt: "2/10" });
    expect(read("✻ Usage limit reached · retrying in 3m 2s (resets 3pm) · attempt 4/10")).toEqual({ text: "Rate Limited", in: 182_000, attempt: "4/10" });
    expect(read("✻ Overloaded · retrying… · attempt 5/10")).toEqual({ text: "API Overloaded", in: null, attempt: "5/10" });
    expect(read("✻ Unable to connect to API (ECONNREFUSED) · retrying in 8s · attempt 3/10")).toEqual({ text: "Connection Error", in: 8_000, attempt: "3/10" });
    expect(read("✻ No response from the API after 30s · retrying, waiting up to 1m · attempt 2/10", "A proxy or gateway that buffers streaming responses can cause this")).toEqual({ text: "No Response", in: null, attempt: "2/10" });
    expect(read("✻ Auto mode check unavailable · next try in 5s · attempt 1/3 · esc to interrupt")).toEqual({ text: "Auto Mode Check", in: 5_000, attempt: "1/3" });
    expect(read("✻ Servers are busy, your request is queued · next try in 40s · attempt 2 · esc to interrupt")).toEqual({ text: "Waiting to Retry", in: 40_000, attempt: "2" });
    expect(read("  ⎿  API Error (Connection error.) · Retrying in 5 seconds… (attempt 4/10)")).toEqual({ text: "Connection Error", in: 5_000, attempt: "4/10" });
    expect(read("  ⎿  API Error (529 {\"type\":\"overloaded_error\"}) · Retrying in 10 seconds… (attempt 6/10)")).toEqual({ text: "API Overloaded", in: 10_000, attempt: "6/10" });
  });

  it("reads Codex's, pi's and OpenCode's lines", () => {
    expect(read("• Reconnecting... 2/5 (12s • esc to interrupt)")).toEqual({ text: "Reconnecting", in: null, attempt: "2/5" });
    expect(read("• Reconnecting... waiting for network (3s • esc to interrupt)")).toEqual({ text: "Waiting for Network", in: null, attempt: null });
    expect(read("■ stream disconnected before completion: error sending request; retrying 2/5 in 400ms…")).toEqual({ text: "Connection Error", in: 400, attempt: "2/5" });
    expect(read("⚠ stream disconnected - retrying sampling request (1/5 in 210ms)...")).toEqual({ text: "Connection Error", in: 210, attempt: "1/5" });
    expect(read("⠋ Retrying (1/3) in 4s... (escape to cancel)")).toEqual({ text: "Retrying", in: 4_000, attempt: "1/3" });
    expect(read("⚠ Retrying in 12s · attempt 2 · Rate limit exceeded")).toEqual({ text: "Rate Limited", in: 12_000, attempt: "2" });
    expect(read("⚠ Retry due · attempt 3 · fetch failed")).toEqual({ text: "Connection Error", in: null, attempt: "3" });
  });

  it("says nothing of an answer that has the words, nor of a screen at work", () => {
    expect(read("⏺ The client will retry the request after a timeout, and I am retrying the build now.")).toBeNull();
    expect(read("✻ Pondering… (1m 5s · ↓ 3.3k tokens · esc to interrupt)")).toBeNull();
    expect(retryOnScreen([], now)).toBeNull();
  });
});

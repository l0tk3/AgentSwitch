/** Real EdgeEngine + real PcProvider + mocked ssrf transport regressions (#6654 ①–②). */

import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { EdgeEngine } from "../src/edge/jobs.js";
import * as transport from "../src/edge/ssrf.js";

vi.mock("../src/edge/ssrf.js", async (orig) => ({
  ...(await orig<typeof import("../src/edge/ssrf.js")>()),
  pinnedHttpRequest: vi.fn(),
}));

const send = vi.mocked(transport.pinnedHttpRequest);
const request = {
  requesterScope: "local:terminal:t:s",
  requesterTerminalId: "t",
  requesterSessionEpoch: "s",
  target: "https://example.invalid",
  params: { path: "/fixture", method: "POST" },
  waitSec: 0,
  timeoutSec: 10,
  idempotencyKey: "one",
  providerId: "local",
  capabilityId: "pc.net.http",
};
const response = {
  status: 200,
  headers: { "content-type": "text/plain" },
  body: Buffer.from("ok"),
  connectedIp: "192.0.2.1",
  tlsIdentity: null,
  redirectBlocked: false,
};

describe("Edge PC Provider Transport Deadline & Withheld Side-Effect Regressions (#6654)", () => {
  const cleanup: (() => void)[] = [];

  afterEach(() => {
    for (const f of cleanup.splice(0)) f();
    send.mockReset();
  });

  async function fixture() {
    const home = mkdtempSync(join(tmpdir(), "as-edge-pc-tx-"));
    let now = 1000;
    const e = new EdgeEngine({ home, now: () => now });
    cleanup.push(() => { e.stop(); rmSync(home, { recursive: true, force: true }); });
    e.start();
    e.updateSettings({ localAutoApprove: false });
    const { job } = await e.invoke(request);
    expect(job.executionState).toBe("pending_approval");
    return {
      e,
      job,
      approve: () => e.adminDecide(job.id, { decision: "approve" }),
      at: (t: number) => { now = t; },
    };
  }

  it("control: approved POST with readable response succeeds", async () => {
    const { approve } = await fixture();
    send.mockResolvedValue(response);
    expect((await approve()).job.executionState).toBe("succeeded");
    expect(send).toHaveBeenCalledOnce();
  });

  it("control: approval at expiry never reaches transport", async () => {
    const { approve, job, at } = await fixture();
    at(job.deadlineAt);
    await expect(approve()).rejects.toMatchObject({ status: 409 });
    expect(send).not.toHaveBeenCalled();
  });

  it("#6654 ①: approval near deadline passes remaining lease time & absolute deadlineMs to transport without floor inflation", async () => {
    const { approve, job, at } = await fixture();
    at(job.deadlineAt - 100);
    send.mockResolvedValue(response);
    await approve();
    const wire = send.mock.calls[0]?.[0];
    expect(wire).toBeTruthy();
    expect(wire!.timeoutMs).toBeLessThanOrEqual(100);
    expect((wire!.deadlineMs ?? Infinity) - (job.deadlineAt - 100)).toBeLessThanOrEqual(100);
  });

  it("#6654 ②: confirmed HTTP 200 POST with withheld body records unknown + edge_withheld + null summary", async () => {
    const { approve } = await fixture();
    send.mockResolvedValue({ ...response, body: Buffer.from([255]) });
    const { job } = await approve();
    expect(send).toHaveBeenCalledOnce();
    expect(job.resultSummary).toBeNull();
    expect(job.errorCode).toBe("edge_withheld");
    expect(job.executionState).toBe("unknown");
  });
});

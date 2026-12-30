import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { EdgeStore } from "../src/edge/store.js";

describe("EdgeStore SQLite DDL, Split CAS & Snapshot/Stream Interleavings (§1.3, §5.2, #6621)", () => {
  it("isolates idempotency keys across requester_scope and returns 409 on same-scope digest mismatch", () => {
    const store = new EdgeStore({ dbPath: ":memory:", now: () => 10 });
    try {
      const a = store.createJob({
        requesterScope: "node:fpA:pe1:terminal:t1:s1",
        idempotencyKey: "k1",
        requestDigest: "rd1",
        providerId: "local",
        pairingEpoch: "pe1",
        capabilityId: "pc.net.http",
        manifestHash: "mh1",
        requesterTerminalId: "t1",
        requesterSessionEpoch: "s1",
        executionState: "pending_approval",
        deadlineAt: 100,
      });
      const c = store.createJob({
        requesterScope: "node:fpC:pe2:terminal:t1:s1",
        idempotencyKey: "k1",
        requestDigest: "rd1",
        providerId: "local",
        pairingEpoch: "pe2",
        capabilityId: "pc.net.http",
        manifestHash: "mh1",
        requesterTerminalId: "t1",
        requesterSessionEpoch: "s1",
        executionState: "pending_approval",
        deadlineAt: 100,
      });
      expect(a.created).toBe(true);
      expect(c.created).toBe(true);
      expect(a.job.id).not.toBe(c.job.id);

      // Same scope + same key + same digest -> idempotent replay
      const replay = store.createJob({
        requesterScope: "node:fpA:pe1:terminal:t1:s1",
        idempotencyKey: "k1",
        requestDigest: "rd1",
        providerId: "local",
        pairingEpoch: "pe1",
        capabilityId: "pc.net.http",
        manifestHash: "mh1",
        requesterTerminalId: "t1",
        requesterSessionEpoch: "s1",
        executionState: "pending_approval",
        deadlineAt: 100,
      });
      expect(replay.created).toBe(false);
      expect(replay.job.id).toBe(a.job.id);

      // Same scope + same key + different digest -> 409 edge_conflict
      expect(() => store.createJob({
        requesterScope: "node:fpA:pe1:terminal:t1:s1",
        idempotencyKey: "k1",
        requestDigest: "rd-DIFFERENT",
        providerId: "local",
        pairingEpoch: "pe1",
        capabilityId: "pc.net.http",
        manifestHash: "mh1",
        requesterTerminalId: "t1",
        requesterSessionEpoch: "s1",
        executionState: "pending_approval",
        deadlineAt: 100,
      })).toThrowError(expect.objectContaining({ status: 409, code: "edge_conflict" }));
    } finally {
      store.close();
    }
  });

  it("enforces split CAS time boundaries, concurrent dual-connection claim [1,0], late post-deadline convergence, and idempotent terminal ACK", () => {
    const dir = mkdtempSync(join(tmpdir(), "as-edge-cas-"));
    const dbPath = join(dir, "agentswitch.db");
    let clock = 10;
    const s1 = new EdgeStore({ dbPath, now: () => clock });
    const s2 = new EdgeStore({ dbPath, now: () => clock });
    try {
      // Create 3 jobs with deadline = 100
      const { job: j1 } = s1.createJob({
        requesterScope: "local:terminal:t1:s1",
        idempotencyKey: "k1",
        requestDigest: "r1",
        approvalDigest: "ad1",
        providerId: "device:d1",
        pairingEpoch: "pe1",
        capabilityId: "mobile.net.http",
        manifestHash: "mh1",
        requesterTerminalId: "t1",
        requesterSessionEpoch: "s1",
        executionState: "queued",
        deadlineAt: 100,
      });
      const { job: j2 } = s1.createJob({
        requesterScope: "local:terminal:t1:s1",
        idempotencyKey: "k2",
        requestDigest: "r2",
        providerId: "device:d1",
        pairingEpoch: "pe1",
        capabilityId: "mobile.net.http",
        manifestHash: "mh1",
        requesterTerminalId: "t1",
        requesterSessionEpoch: "s1",
        executionState: "pending_approval",
        deadlineAt: 100,
      });
      const { job: j3 } = s1.createJob({
        requesterScope: "local:terminal:t1:s1",
        idempotencyKey: "k3",
        requestDigest: "r3",
        approvalDigest: "ad3",
        providerId: "device:d1",
        pairingEpoch: "pe1",
        capabilityId: "mobile.net.http",
        manifestHash: "mh1",
        requesterTerminalId: "t1",
        requesterSessionEpoch: "s1",
        executionState: "queued",
        deadlineAt: 100,
      });

      // Dual-connection claim at t=99 -> [1, 0]
      clock = 99;
      const c1 = s1.claimQueued(j1.id, { dispatchEpoch: j1.dispatchEpoch, pairingEpoch: "pe1", now: 99 });
      const c2 = s2.claimQueued(j1.id, { dispatchEpoch: j1.dispatchEpoch, pairingEpoch: "pe1", now: 99 });
      expect([c1 ? 1 : 0, c2 ? 1 : 0]).toEqual([1, 0]);
      expect(c1!.lease.leaseExpiresAt).toBe(100);

      // Accepted -> running records evidence
      const running = s1.markRunning(j1.id, { dispatchEpoch: c1!.lease.dispatchEpoch, pairingEpoch: "pe1", now: 99 });
      expect(running?.executionState).toBe("running");

      // At t=100, j3 cannot be claimed, j2 & j3 expire, j1 (leased!) does NOT expire
      clock = 100;
      expect(s1.claimQueued(j3.id, { dispatchEpoch: j3.dispatchEpoch, pairingEpoch: "pe1", now: 100 })).toBeNull();
      expect(s1.expireTimedOut(100).count).toBe(2);
      expect(s1.getJob(j2.id)?.executionState).toBe("expired");
      expect(s1.getJob(j3.id)?.executionState).toBe("expired");
      expect(s1.getJob(j1.id)?.executionState).toBe("running");

      // At t=101 (past deadline=100), j1 transitions running -> reconciling -> succeeded
      const rec = s1.markReconciling(j1.id, { dispatchEpoch: c1!.lease.dispatchEpoch, now: 101 });
      expect(rec?.executionState).toBe("reconciling");

      const done = s1.completeTerminal(j1.id, {
        state: "succeeded",
        dispatchEpoch: c1!.lease.dispatchEpoch,
        pairingEpoch: "pe1",
        resultSummary: "ok",
        resultExpiresAt: 500,
        actor: "device:d1",
        now: 101,
      });
      expect(done.applied).toBe(true);
      expect(done.job?.executionState).toBe("succeeded");

      // Duplicate terminal callback at t=102 returns alreadyTerminal: true and does NOT overwrite succeeded
      const dup = s1.completeTerminal(j1.id, {
        state: "failed",
        dispatchEpoch: c1!.lease.dispatchEpoch,
        pairingEpoch: "pe1",
        errorCode: "edge_internal_error",
        actor: "device:d1",
        now: 102,
      });
      expect(dup.applied).toBe(false);
      expect(dup.alreadyTerminal).toBe(true);
      expect(s1.getJob(j1.id)?.executionState).toBe("succeeded");
    } finally {
      s1.close();
      s2.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("executes startup recovery CAS before deadline (#6621) and persists cancel_requested_at across restart", () => {
    const dir = mkdtempSync(join(tmpdir(), "as-edge-restart-"));
    const dbPath = join(dir, "agentswitch.db");
    let p1Id = "", q1Id = "", l1Id = "", c1Id = "";

    // Before restart (t=90, deadline=100)
    const before = new EdgeStore({ dbPath, now: () => 90 });
    try {
      p1Id = before.createJob({
        requesterScope: "local:t1:s1", idempotencyKey: "p1", requestDigest: "rp1",
        providerId: "device:d1", pairingEpoch: "pe1", capabilityId: "mobile.net.http",
        manifestHash: "mh1", requesterTerminalId: "t1", requesterSessionEpoch: "s1",
        executionState: "pending_approval", deadlineAt: 100,
      }).job.id;
      q1Id = before.createJob({
        requesterScope: "local:t1:s1", idempotencyKey: "q1", requestDigest: "rq1", approvalDigest: "aq1",
        providerId: "device:d1", pairingEpoch: "pe1", capabilityId: "mobile.net.http",
        manifestHash: "mh1", requesterTerminalId: "t1", requesterSessionEpoch: "s1",
        executionState: "queued", deadlineAt: 100,
      }).job.id;
      l1Id = before.createJob({
        requesterScope: "local:t1:s1", idempotencyKey: "l1", requestDigest: "rl1", approvalDigest: "al1",
        providerId: "device:d1", pairingEpoch: "pe1", capabilityId: "mobile.net.http",
        manifestHash: "mh1", requesterTerminalId: "t1", requesterSessionEpoch: "s1",
        executionState: "queued", deadlineAt: 100,
      }).job.id;
      expect(before.claimQueued(l1Id, { dispatchEpoch: 1, pairingEpoch: "pe1", now: 90 })).not.toBeNull();

      // Also test persisted cancel_requested_at on a future queued job
      c1Id = before.createJob({
        requesterScope: "local:t1:s1", idempotencyKey: "c1", requestDigest: "rc1", approvalDigest: "ac1",
        providerId: "device:d1", pairingEpoch: "pe1", capabilityId: "mobile.net.http",
        manifestHash: "mh1", requesterTerminalId: "t1", requesterSessionEpoch: "s1",
        executionState: "queued", deadlineAt: 200,
      }).job.id;
      before.requestCancel(c1Id, { actor: "local:t1:s1", now: 91 });
    } finally {
      before.close();
    }

    // Reopen after simulated Daemon restart at t=95 (< deadline=100)
    const after = new EdgeStore({ dbPath, now: () => 95 });
    try {
      const recovered = after.startupRecover(95);
      expect(recovered.expiredCount).toBe(2); // p1 + q1 (c1 already canceled)
      expect(recovered.reconcilingCount).toBe(1); // l1 moved accepted -> reconciling

      expect(after.getJob(p1Id)?.executionState).toBe("expired");
      expect(after.getJob(q1Id)?.executionState).toBe("expired");
      expect(after.getJob(c1Id)?.cancelRequestedAt).toBe(91);
      expect(after.getJob(c1Id)?.executionState).toBe("canceled");
      expect(after.getJob(l1Id)?.executionState).toBe("reconciling");

      // At t=96 (< deadline=100), claiming q1 or c1 hits 0
      expect(after.claimQueued(q1Id, { dispatchEpoch: 1, pairingEpoch: "pe1", now: 96 })).toBeNull();
      expect(after.claimQueued(c1Id, { dispatchEpoch: 1, pairingEpoch: "pe1", now: 96 })).toBeNull();

      // Leased l1 still accepts late completion at t=101
      const done = after.completeTerminal(l1Id, {
        state: "succeeded", dispatchEpoch: 1, pairingEpoch: "pe1", actor: "device:d1", now: 101,
      });
      expect(done.applied).toBe(true);
      expect(after.getJob(l1Id)?.executionState).toBe("succeeded");
    } finally {
      after.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("maintains exact state across all 6 snapshot/stream interleavings of [ADD_B, CANCEL_A] (#6617)", () => {
    const ops = ["SNAP", "STREAM", "ADD_B", "CANCEL_A"] as const;
    function perms<T>(arr: readonly T[]): T[][] {
      if (arr.length <= 1) return [[...arr]];
      const out: T[][] = [];
      for (let i = 0; i < arr.length; i++) {
        const rest = arr.filter((_, j) => j !== i);
        for (const p of perms(rest)) out.push([arr[i]!, ...p]);
      }
      return out;
    }
    const orders = perms(ops).filter((p) => p.indexOf("ADD_B") < p.indexOf("CANCEL_A") && p.indexOf("SNAP") < p.indexOf("STREAM"));
    expect(orders).toHaveLength(6);

    for (const order of orders) {
      const store = new EdgeStore({ dbPath: ":memory:", now: () => 50 });
      try {
        const dev = store.ensureDeviceSetting("dev1", { edgeEnabled: true, pairingEpoch: "pe1" });
        const { job: jobA } = store.createJob({
          requesterScope: "local:t1:s1", idempotencyKey: "A", requestDigest: "rA", approvalDigest: "aA",
          providerId: "device:dev1", pairingEpoch: dev.pairingEpoch, capabilityId: "mobile.net.http",
          manifestHash: "mh1", requesterTerminalId: "t1", requesterSessionEpoch: "s1",
          executionState: "queued", deadlineAt: 1000,
        });

        let snapCursor = 0;
        let clientState = new Map<string, string>();
        let streamCursor = 0;
        let jobBId = "";

        const applyEvents = () => {
          const replay = store.listEventsAfter("dev1", dev.pairingEpoch, streamCursor);
          expect(replay.gap).toBe(false);
          for (const ev of replay.events) {
            streamCursor = ev.seq;
            if (ev.jobId && typeof ev.payload.executionState === "string") {
              clientState.set(ev.jobId, ev.payload.executionState);
            }
          }
        };

        for (const step of order) {
          if (step === "ADD_B") {
            jobBId = store.createJob({
              requesterScope: "local:t1:s1", idempotencyKey: "B", requestDigest: "rB", approvalDigest: "aB",
              providerId: "device:dev1", pairingEpoch: dev.pairingEpoch, capabilityId: "mobile.net.http",
              manifestHash: "mh1", requesterTerminalId: "t1", requesterSessionEpoch: "s1",
              executionState: "queued", deadlineAt: 1000,
            }).job.id;
          } else if (step === "CANCEL_A") {
            store.requestCancel(jobA.id, { actor: "local:t1:s1", now: 60 });
          } else if (step === "SNAP") {
            const snap = store.getPendingSnapshot("dev1", dev.pairingEpoch);
            snapCursor = snap.cursor;
            clientState = new Map(snap.jobs.map((j) => [j.id, j.executionState]));
          } else if (step === "STREAM") {
            streamCursor = snapCursor;
            applyEvents();
          }
        }
        // Final stream drain for events occurring after STREAM attached
        applyEvents();

        expect(clientState.get(jobBId)).toBe("queued");
        expect(clientState.get(jobA.id)).not.toBe("queued"); // either absent (already canceled before SNAP) or 'canceled'
      } finally {
        store.close();
      }
    }
  });
});

/** SQLite persistence & split CAS state machine for Edge Capability Layer (§1.3, §5.2, #6621, #6635–#6639). */

import { randomBytes, randomUUID } from "node:crypto";
import { mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { DatabaseSync } from "node:sqlite";
import {
  EDGE_ERROR_CODE_SET,
  EdgeError,
  TERMINAL_STATES,
  sanitizeEdgeDeviceInfo,
  type EdgeAuditRow,
  type EdgeDeliveryState,
  type EdgeDeviceInfo,
  type EdgeDeviceSettingRow,
  type EdgeErrorCode,
  type EdgeEventRow,
  type EdgeExecutionState,
  type EdgeGrantRow,
  type EdgeJobRow,
  type EdgeSettings,
  type ExecLease,
  type RiskLevel,
} from "./types.js";

const SCHEMA = `
CREATE TABLE IF NOT EXISTS edge_device_settings (
  device_id TEXT PRIMARY KEY,
  edge_enabled INTEGER NOT NULL DEFAULT 0,
  explicit INTEGER NOT NULL DEFAULT 0,
  pairing_epoch TEXT NOT NULL,
  event_seq INTEGER NOT NULL DEFAULT 0,
  last_acked_event_seq INTEGER NOT NULL DEFAULT 0,
  trimmed_through_seq INTEGER NOT NULL DEFAULT 0,
  device_info_json TEXT,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS edge_settings (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS edge_peer_bindings (
  peer_id TEXT NOT NULL,
  peer_pairing_key TEXT NOT NULL,
  requester_scope TEXT NOT NULL,
  idempotency_key_hash TEXT NOT NULL,
  full_job_id TEXT,
  redaction_rooms_json TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (peer_id, peer_pairing_key, requester_scope, idempotency_key_hash)
);

CREATE INDEX IF NOT EXISTS idx_edge_peer_bindings_job ON edge_peer_bindings(full_job_id);

CREATE TABLE IF NOT EXISTS edge_grants (
  id TEXT PRIMARY KEY,
  requester_scope TEXT NOT NULL,
  provider_id TEXT NOT NULL,
  pairing_epoch TEXT NOT NULL,
  network_epoch TEXT,
  capability_id TEXT NOT NULL,
  manifest_hash TEXT NOT NULL,
  effective_risk TEXT NOT NULL,
  target_origin TEXT,
  target_identity TEXT,
  allowed_methods TEXT,
  action_path_scope TEXT,
  params_scope_digest TEXT,
  credential_ref TEXT NOT NULL,
  credential_version TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  revoked_at INTEGER
);

CREATE TABLE IF NOT EXISTS edge_jobs (
  id TEXT PRIMARY KEY,
  requester_scope TEXT NOT NULL,
  idempotency_key TEXT NOT NULL,
  request_digest TEXT NOT NULL,
  approval_digest TEXT,
  provider_id TEXT NOT NULL,
  pairing_epoch TEXT NOT NULL,
  dispatch_epoch INTEGER NOT NULL DEFAULT 0,
  exec_lease_issued INTEGER NOT NULL DEFAULT 0,
  capability_id TEXT NOT NULL,
  manifest_hash TEXT NOT NULL,
  requester_terminal_id TEXT NOT NULL,
  requester_session_epoch TEXT NOT NULL,
  requester_room_id TEXT,
  requester_handle TEXT,
  origin_device_id TEXT,
  origin_pairing_epoch TEXT,
  redaction_rooms_json TEXT NOT NULL DEFAULT '[]',
  grant_id TEXT,
  grant_expires_at INTEGER,
  target_origin TEXT,
  execution_state TEXT NOT NULL,
  delivery_state TEXT NOT NULL,
  cancel_requested_at INTEGER,
  last_completed_step TEXT,
  result_path TEXT,
  result_expires_at INTEGER,
  result_summary TEXT,
  error_code TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  deadline_at INTEGER NOT NULL,
  UNIQUE(requester_scope, idempotency_key)
);

CREATE TABLE IF NOT EXISTS edge_audit (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts INTEGER NOT NULL,
  job_id TEXT,
  actor TEXT NOT NULL,
  event TEXT NOT NULL,
  provider_id TEXT NOT NULL,
  capability_id TEXT NOT NULL,
  target_origin TEXT,
  error_code TEXT
);

CREATE TABLE IF NOT EXISTS edge_event_watermarks (
  device_id TEXT NOT NULL,
  pairing_epoch TEXT NOT NULL,
  last_seq INTEGER NOT NULL DEFAULT 0,
  trimmed_through_seq INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (device_id, pairing_epoch)
);

CREATE TABLE IF NOT EXISTS edge_events (
  device_id TEXT NOT NULL,
  pairing_epoch TEXT NOT NULL,
  seq INTEGER NOT NULL,
  event_type TEXT NOT NULL,
  job_id TEXT,
  payload TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (device_id, pairing_epoch, seq)
);

CREATE INDEX IF NOT EXISTS idx_edge_jobs_provider_state ON edge_jobs (provider_id, execution_state);
CREATE INDEX IF NOT EXISTS idx_edge_grants_scope_provider ON edge_grants (requester_scope, provider_id, capability_id);
`;

type RawRow = Record<string, unknown>;
export const MAX_EVENTS_PER_DEVICE = 1000;

export type GrantInsertInput = Omit<EdgeGrantRow, "id" | "createdAt" | "revokedAt"> & {
  readonly id?: string;
  readonly createdAt?: number;
};

function newEpoch(): string {
  return randomBytes(12).toString("hex");
}

function toDeviceSetting(r: RawRow): EdgeDeviceSettingRow {
  let deviceInfo: EdgeDeviceInfo | null = null;
  if (typeof r.device_info_json === "string" && r.device_info_json) {
    try {
      deviceInfo = sanitizeEdgeDeviceInfo(JSON.parse(r.device_info_json));
    } catch {
      deviceInfo = null;
    }
  }
  return {
    deviceId: String(r.device_id),
    edgeEnabled: Number(r.edge_enabled) === 1,
    explicit: Number(r.explicit ?? 0) === 1,
    pairingEpoch: String(r.pairing_epoch),
    eventSeq: Number(r.event_seq),
    lastAckedEventSeq: Number(r.last_acked_event_seq),
    trimmedThroughSeq: Number(r.trimmed_through_seq ?? 0),
    deviceInfo,
    updatedAt: Number(r.updated_at),
  };
}

function toGrant(r: RawRow): EdgeGrantRow {
  let allowedMethods: readonly string[] | null = null;
  if (typeof r.allowed_methods === "string" && r.allowed_methods) {
    try {
      const parsed = JSON.parse(r.allowed_methods);
      if (Array.isArray(parsed)) allowedMethods = parsed.map(String);
    } catch { /* ignore */ }
  }
  return {
    id: String(r.id),
    requesterScope: String(r.requester_scope),
    providerId: String(r.provider_id),
    pairingEpoch: String(r.pairing_epoch),
    networkEpoch: r.network_epoch == null ? null : String(r.network_epoch),
    capabilityId: String(r.capability_id),
    manifestHash: String(r.manifest_hash),
    effectiveRisk: String(r.effective_risk) as RiskLevel,
    targetOrigin: r.target_origin == null ? null : String(r.target_origin),
    targetIdentity: r.target_identity == null ? null : String(r.target_identity),
    allowedMethods,
    actionPathScope: r.action_path_scope == null ? null : String(r.action_path_scope),
    paramsScopeDigest: r.params_scope_digest == null ? null : String(r.params_scope_digest),
    credentialRef: String(r.credential_ref),
    credentialVersion: String(r.credential_version),
    createdAt: Number(r.created_at),
    expiresAt: Number(r.expires_at),
    revokedAt: r.revoked_at == null ? null : Number(r.revoked_at),
  };
}

function toJob(r: RawRow): EdgeJobRow {
  let redactionRooms: readonly string[] | null = [];
  if (typeof r.redaction_rooms_json === "string") {
    try {
      const parsed = JSON.parse(r.redaction_rooms_json);
      if (Array.isArray(parsed) && parsed.every((x) => typeof x === "string")) {
        redactionRooms = parsed as string[];
      } else {
        redactionRooms = null;
      }
    } catch {
      redactionRooms = null;
    }
  } else if (r.redaction_rooms_json !== undefined && r.redaction_rooms_json !== null) {
    redactionRooms = null;
  }
  return {
    id: String(r.id),
    requesterScope: String(r.requester_scope),
    idempotencyKey: String(r.idempotency_key),
    requestDigest: String(r.request_digest),
    approvalDigest: r.approval_digest == null ? null : String(r.approval_digest),
    providerId: String(r.provider_id),
    pairingEpoch: String(r.pairing_epoch),
    dispatchEpoch: Number(r.dispatch_epoch),
    execLeaseIssued: Number(r.exec_lease_issued) === 1,
    capabilityId: String(r.capability_id),
    manifestHash: String(r.manifest_hash),
    requesterTerminalId: String(r.requester_terminal_id),
    requesterSessionEpoch: String(r.requester_session_epoch),
    requesterRoomId: r.requester_room_id == null ? null : String(r.requester_room_id),
    requesterHandle: r.requester_handle == null ? null : String(r.requester_handle),
    originDeviceId: r.origin_device_id == null ? null : String(r.origin_device_id),
    originPairingEpoch: r.origin_pairing_epoch == null ? null : String(r.origin_pairing_epoch),
    redactionRooms,
    grantId: r.grant_id == null ? null : String(r.grant_id),
    grantExpiresAt: r.grant_expires_at == null ? null : Number(r.grant_expires_at),
    targetOrigin: r.target_origin == null ? null : String(r.target_origin),
    executionState: String(r.execution_state) as EdgeExecutionState,
    deliveryState: String(r.delivery_state) as EdgeDeliveryState,
    cancelRequestedAt: r.cancel_requested_at == null ? null : Number(r.cancel_requested_at),
    lastCompletedStep: r.last_completed_step == null ? null : String(r.last_completed_step),
    resultPath: r.result_path == null ? null : String(r.result_path),
    resultExpiresAt: r.result_expires_at == null ? null : Number(r.result_expires_at),
    resultSummary: r.result_summary == null ? null : String(r.result_summary),
    errorCode: r.error_code == null ? null : String(r.error_code),
    createdAt: Number(r.created_at),
    updatedAt: Number(r.updated_at),
    deadlineAt: Number(r.deadline_at),
  };
}

function toAudit(r: RawRow): EdgeAuditRow {
  return {
    id: Number(r.id),
    ts: Number(r.ts),
    jobId: r.job_id == null ? null : String(r.job_id),
    actor: String(r.actor),
    event: String(r.event),
    providerId: String(r.provider_id),
    capabilityId: String(r.capability_id),
    targetOrigin: r.target_origin == null ? null : String(r.target_origin),
    errorCode: r.error_code == null ? null : String(r.error_code),
  };
}

function toEvent(r: RawRow): EdgeEventRow {
  let payload: Record<string, unknown> = {};
  try {
    const parsed = JSON.parse(String(r.payload));
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) payload = parsed as Record<string, unknown>;
  } catch { /* ignore */ }
  return {
    seq: Number(r.seq),
    deviceId: String(r.device_id),
    pairingEpoch: String(r.pairing_epoch),
    eventType: String(r.event_type),
    jobId: r.job_id == null ? null : String(r.job_id),
    payload,
    createdAt: Number(r.created_at),
  };
}

export class EdgeStore {
  private readonly db: DatabaseSync;
  private readonly now: () => number;

  constructor(opts: { readonly dbPath: string; readonly now?: () => number }) {
    if (opts.dbPath !== ":memory:") mkdirSync(dirname(opts.dbPath), { recursive: true, mode: 0o700 });
    this.db = new DatabaseSync(opts.dbPath);
    this.db.exec("PRAGMA busy_timeout = 5000");
    if (opts.dbPath !== ":memory:") {
      try { this.db.exec("PRAGMA journal_mode = WAL"); } catch { /* ignore */ }
    }
    this.db.exec(SCHEMA);
    this.tx(() => this.migrateColumns());
    this.now = opts.now ?? Date.now;
  }

  private migrateColumns(): void {
    const devCols = new Set((this.db.prepare("PRAGMA table_info(edge_device_settings)").all() as RawRow[]).map((r) => String(r.name)));
    if (!devCols.has("trimmed_through_seq")) {
      this.db.exec("ALTER TABLE edge_device_settings ADD COLUMN trimmed_through_seq INTEGER NOT NULL DEFAULT 0");
    }
    if (!devCols.has("explicit")) {
      this.db.exec("ALTER TABLE edge_device_settings ADD COLUMN explicit INTEGER NOT NULL DEFAULT 0");
      // Preserve legacy rows that were explicitly toggled or disabled (`event_seq > 0` / trimmed / `device_disabled`)
      // so upgrading never silently re-enables a previously paused phone (#7198 ①).
      this.db.exec(`
        UPDATE edge_device_settings
        SET explicit = 1
        WHERE edge_enabled = 1
           OR event_seq > 0
           OR trimmed_through_seq > 0
           OR EXISTS (
             SELECT 1 FROM edge_events e
             WHERE e.device_id = edge_device_settings.device_id
               AND e.event_type = 'device_disabled'
           )
      `);
    }
    if (!devCols.has("device_info_json")) {
      this.db.exec("ALTER TABLE edge_device_settings ADD COLUMN device_info_json TEXT");
    }
    const jobCols = new Set((this.db.prepare("PRAGMA table_info(edge_jobs)").all() as RawRow[]).map((r) => String(r.name)));
    if (!jobCols.has("origin_device_id")) this.db.exec("ALTER TABLE edge_jobs ADD COLUMN origin_device_id TEXT");
    if (!jobCols.has("origin_pairing_epoch")) this.db.exec("ALTER TABLE edge_jobs ADD COLUMN origin_pairing_epoch TEXT");
    // Legacy rows created before `redaction_rooms_json` existed get `'null'` (unknown scope -> fail closed; #6660 ④)
    if (!jobCols.has("redaction_rooms_json")) this.db.exec("ALTER TABLE edge_jobs ADD COLUMN redaction_rooms_json TEXT NOT NULL DEFAULT 'null'");
    if (!jobCols.has("grant_id")) this.db.exec("ALTER TABLE edge_jobs ADD COLUMN grant_id TEXT");
    if (!jobCols.has("grant_expires_at")) this.db.exec("ALTER TABLE edge_jobs ADD COLUMN grant_expires_at INTEGER");
  }

  private closed = false;

  close(): void {
    if (this.closed) return;
    this.closed = true;
    this.db.close();
  }

  private tx<T>(fn: () => T): T {
    this.db.exec("BEGIN IMMEDIATE");
    try {
      const result = fn();
      this.db.exec("COMMIT");
      return result;
    } catch (err) {
      try { this.db.exec("ROLLBACK"); } catch { /* ignore */ }
      throw err;
    }
  }

  // ---------------------------------------------------------------------------
  // Startup recovery CAS (#6621, #6623) — MUST run BEFORE opening listeners
  // ---------------------------------------------------------------------------

  startupRecover(now = this.now()): { readonly expiredCount: number; readonly reconcilingCount: number; readonly revokedMutatingGrants: number } {
    return this.tx(() => {
      const exp = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = 'expired', error_code = COALESCE(error_code, 'edge_expired'), updated_at = ?
        WHERE execution_state IN ('pending_approval', 'queued') AND exec_lease_issued = 0
      `).run(now);
      const rec = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = 'reconciling', updated_at = ?
        WHERE execution_state IN ('accepted', 'running') AND exec_lease_issued = 1
      `).run(now);
      // §2.2 & #6647 ①: mutating short-window grants MUST expire on Daemon restart
      const revGrants = this.db.prepare(`
        UPDATE edge_grants
        SET revoked_at = ?
        WHERE effective_risk = 'mutating' AND revoked_at IS NULL
      `).run(now);
      return {
        expiredCount: Number(exp.changes),
        reconcilingCount: Number(rec.changes),
        revokedMutatingGrants: Number(revGrants.changes),
      };
    });
  }

  // ---------------------------------------------------------------------------
  // Global PC Edge settings (`edge_settings`)
  // ---------------------------------------------------------------------------

  getSettings(): EdgeSettings {
    const rRemote = this.db.prepare("SELECT value FROM edge_settings WHERE key = 'remotePhoneApprovals'").get() as RawRow | undefined;
    // Strict separate opt-in (#7198 ②): missing or unexpected values fail closed (`false`).
    const remotePhoneApprovals = rRemote !== undefined && String(rRemote.value) === "1";
    const rLocal = this.db.prepare("SELECT value FROM edge_settings WHERE key = 'localAutoApprove'").get() as RawRow | undefined;
    // Pre-authorized local PC execution (#7393): default `true` when unset; explicit `"1"` is true, `"0"` or unexpected values fail closed (`false`).
    const localAutoApprove = rLocal === undefined ? true : String(rLocal.value) === "1";
    return { localAutoApprove, remotePhoneApprovals };
  }

  updateSettings(patch: Partial<EdgeSettings>): EdgeSettings {
    return this.tx(() => {
      const now = this.now();
      if (patch.localAutoApprove !== undefined) {
        this.db.prepare(`
          INSERT INTO edge_settings (key, value, updated_at) VALUES ('localAutoApprove', ?, ?)
          ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
        `).run(patch.localAutoApprove ? "1" : "0", now);
      }
      if (patch.remotePhoneApprovals !== undefined) {
        this.db.prepare(`
          INSERT INTO edge_settings (key, value, updated_at) VALUES ('remotePhoneApprovals', ?, ?)
          ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
        `).run(patch.remotePhoneApprovals ? "1" : "0", now);
      }
      return this.getSettings();
    });
  }

  // ---------------------------------------------------------------------------
  // Device / node pairing epoch & enablement (`edge_device_settings`)
  // ---------------------------------------------------------------------------

  ensureDeviceSetting(deviceId: string, opts: { readonly role?: "phone" | "node"; readonly edgeEnabled?: boolean; readonly pairingEpoch?: string } = {}): EdgeDeviceSettingRow {
    const existing = this.getDeviceSetting(deviceId);
    if (existing) {
      // Provider-sovereign migration (#7191): paired phones default allowed on the PC consumer side unless explicitly paused/revoked.
      if (opts.role === "phone" && !existing.edgeEnabled && !existing.explicit) {
        const now = this.now();
        this.db.prepare("UPDATE edge_device_settings SET edge_enabled = 1, updated_at = ? WHERE device_id = ? AND explicit = 0").run(now, deviceId);
        return this.getDeviceSetting(deviceId)!;
      }
      return existing;
    }
    const now = this.now();
    const epoch = opts.pairingEpoch ?? newEpoch();
    const defaultEnabled = opts.edgeEnabled !== undefined ? opts.edgeEnabled : opts.role === "phone";
    this.db.prepare(`
      INSERT OR IGNORE INTO edge_device_settings (device_id, edge_enabled, explicit, pairing_epoch, event_seq, last_acked_event_seq, trimmed_through_seq, updated_at)
      VALUES (?, ?, 0, ?, 0, 0, 0, ?)
    `).run(deviceId, defaultEnabled ? 1 : 0, epoch, now);
    return this.getDeviceSetting(deviceId)!;
  }

  getDeviceSetting(deviceId: string): EdgeDeviceSettingRow | null {
    const r = this.db.prepare("SELECT * FROM edge_device_settings WHERE device_id = ?").get(deviceId) as RawRow | undefined;
    return r ? toDeviceSetting(r) : null;
  }

  listDeviceSettings(): EdgeDeviceSettingRow[] {
    return (this.db.prepare("SELECT * FROM edge_device_settings ORDER BY device_id").all() as RawRow[]).map(toDeviceSetting);
  }

  /** Persist validated non-PII hardware/OS metadata for a paired device (#7603). */
  setDeviceInfo(deviceId: string, rawInfo: EdgeDeviceInfo | null): EdgeDeviceSettingRow | null {
    const sanitized = rawInfo === null ? null : sanitizeEdgeDeviceInfo(rawInfo);
    if (rawInfo !== null && !sanitized) {
      throw new EdgeError(400, "edge_bad_request", "invalid deviceInfo");
    }
    return this.tx(() => {
      const cur = this.getDeviceSetting(deviceId);
      if (!cur) return null;
      const now = this.now();
      this.db.prepare("UPDATE edge_device_settings SET device_info_json = ?, updated_at = ? WHERE device_id = ?")
        .run(sanitized ? JSON.stringify(sanitized) : null, now, deviceId);
      return this.getDeviceSetting(deviceId);
    });
  }

  setDeviceEnabled(deviceId: string, enabled: boolean): EdgeDeviceSettingRow {
    return this.tx(() => {
      const cur = this.ensureDeviceSetting(deviceId);
      const now = this.now();
      this.db.prepare("UPDATE edge_device_settings SET edge_enabled = ?, explicit = 1, updated_at = ? WHERE device_id = ?").run(enabled ? 1 : 0, now, deviceId);
      if (!enabled) {
        const providerId = `device:${deviceId}`;
        this.db.prepare("UPDATE edge_grants SET revoked_at = ? WHERE (provider_id = ? OR requester_scope LIKE ?) AND revoked_at IS NULL")
          .run(now, providerId, `node:%:${cur.pairingEpoch}:%`);
        this.db.prepare(`
          UPDATE edge_jobs
          SET execution_state = 'canceled', cancel_requested_at = COALESCE(cancel_requested_at, ?), error_code = 'edge_disabled', updated_at = ?
          WHERE (provider_id = ? OR origin_device_id = ?) AND execution_state IN ('pending_approval', 'queued') AND exec_lease_issued = 0
        `).run(now, now, providerId, deviceId);
        this.appendEventInTx(deviceId, cur.pairingEpoch, "device_disabled", null, { reason: "edge_disabled" }, now);
      }
      return this.getDeviceSetting(deviceId)!;
    });
  }

  /** Rotate pairing epoch on re-pair or revocation; invalidates grants AND unleased jobs (both as provider AND as peer requester; #6636 ②). */
  revokeOrRotateDevice(deviceId: string, opts: { readonly disable?: boolean } = {}): EdgeDeviceSettingRow {
    return this.tx(() => {
      const prev = this.getDeviceSetting(deviceId);
      const now = this.now();
      const nextEpoch = newEpoch();
      const providerId = `device:${deviceId}`;
      const keepEnabled = opts.disable === false;
      if (prev) {
        this.db.prepare("UPDATE edge_device_settings SET edge_enabled = ?, explicit = ?, pairing_epoch = ?, event_seq = 0, trimmed_through_seq = 0, device_info_json = NULL, updated_at = ? WHERE device_id = ?")
          .run(keepEnabled ? (prev.edgeEnabled ? 1 : 0) : 0, keepEnabled ? (prev.explicit ? 1 : 0) : 1, nextEpoch, now, deviceId);
      } else {
        this.db.prepare(`
          INSERT INTO edge_device_settings (device_id, edge_enabled, explicit, pairing_epoch, event_seq, last_acked_event_seq, trimmed_through_seq, updated_at)
          VALUES (?, 0, ?, ?, 0, 0, 0, ?)
        `).run(deviceId, keepEnabled ? 0 : 1, nextEpoch, now);
      }
      this.db.prepare("UPDATE edge_grants SET revoked_at = ? WHERE provider_id = ? AND revoked_at IS NULL").run(now, providerId);
      if (prev) {
        const oldPe = prev.pairingEpoch;
        this.db.prepare("UPDATE edge_grants SET revoked_at = ? WHERE (pairing_epoch = ? OR requester_scope LIKE ?) AND revoked_at IS NULL")
          .run(now, oldPe, `node:%:${oldPe}:%`);
        this.db.prepare(`
          UPDATE edge_jobs
          SET execution_state = 'expired', error_code = 'edge_stale_epoch', updated_at = ?
          WHERE (provider_id = ? OR pairing_epoch = ? OR origin_device_id = ? OR origin_pairing_epoch = ?)
            AND execution_state IN ('pending_approval', 'queued') AND exec_lease_issued = 0
        `).run(now, providerId, oldPe, deviceId, oldPe);
        this.db.prepare(`
          UPDATE edge_jobs
          SET execution_state = 'reconciling', updated_at = ?
          WHERE (provider_id = ? OR pairing_epoch = ? OR origin_device_id = ? OR origin_pairing_epoch = ?)
            AND execution_state IN ('accepted', 'running') AND exec_lease_issued = 1
        `).run(now, providerId, oldPe, deviceId, oldPe);
      } else {
        this.db.prepare(`
          UPDATE edge_jobs
          SET execution_state = 'expired', error_code = 'edge_stale_epoch', updated_at = ?
          WHERE (provider_id = ? OR origin_device_id = ?) AND execution_state IN ('pending_approval', 'queued') AND exec_lease_issued = 0
        `).run(now, providerId, deviceId);
      }
      return this.getDeviceSetting(deviceId)!;
    });
  }

  /** True iff an origin peer's pairing epoch is still active and edge-enabled (used inside approval/claim CAS; #6636 ②, #7200). */
  private isOriginStillValidInTx(job: EdgeJobRow): boolean {
    if (job.originDeviceId) {
      const s = this.getDeviceSetting(job.originDeviceId);
      if (!s || !s.edgeEnabled || (job.originPairingEpoch && s.pairingEpoch !== job.originPairingEpoch)) return false;
    } else if (job.originPairingEpoch) {
      const row = this.db.prepare("SELECT device_id FROM edge_device_settings WHERE pairing_epoch = ? AND edge_enabled = 1").get(job.originPairingEpoch) as RawRow | undefined;
      if (!row) return false;
    }
    return true;
  }

  /** True iff an attached grant (when present) is still unrevoked and unexpired (#6635 ②, #6736). */
  private isGrantStillValidInTx(grantId: string | null, now: number): {
    readonly ok: boolean;
    readonly expiresAt: number | null;
    readonly networkEpoch: string | null;
  } {
    if (!grantId) return { ok: true, expiresAt: null, networkEpoch: null };
    const r = this.db.prepare("SELECT expires_at, revoked_at, network_epoch FROM edge_grants WHERE id = ?").get(grantId) as RawRow | undefined;
    if (!r || r.revoked_at !== null || Number(r.expires_at) <= now) {
      return { ok: false, expiresAt: null, networkEpoch: null };
    }
    return {
      ok: true,
      expiresAt: Number(r.expires_at),
      networkEpoch: r.network_epoch == null ? null : String(r.network_epoch),
    };
  }

  // ---------------------------------------------------------------------------
  // Grants (`edge_grants`)
  // ---------------------------------------------------------------------------

  private insertGrantInTx(input: GrantInsertInput): EdgeGrantRow {
    const id = input.id ?? `egr_${randomUUID().slice(0, 12)}`;
    const createdAt = input.createdAt ?? this.now();
    this.db.prepare(`
      INSERT INTO edge_grants (
        id, requester_scope, provider_id, pairing_epoch, network_epoch, capability_id, manifest_hash,
        effective_risk, target_origin, target_identity, allowed_methods, action_path_scope,
        params_scope_digest, credential_ref, credential_version, created_at, expires_at, revoked_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
    `).run(
      id,
      input.requesterScope,
      input.providerId,
      input.pairingEpoch,
      input.networkEpoch,
      input.capabilityId,
      input.manifestHash,
      input.effectiveRisk,
      input.targetOrigin,
      input.targetIdentity,
      input.allowedMethods ? JSON.stringify(input.allowedMethods) : null,
      input.actionPathScope,
      input.paramsScopeDigest,
      input.credentialRef,
      input.credentialVersion,
      createdAt,
      input.expiresAt,
    );
    return this.getGrant(id)!;
  }

  createGrant(input: GrantInsertInput): EdgeGrantRow {
    return this.tx(() => this.insertGrantInTx(input));
  }

  getGrant(id: string): EdgeGrantRow | null {
    const r = this.db.prepare("SELECT * FROM edge_grants WHERE id = ?").get(id) as RawRow | undefined;
    return r ? toGrant(r) : null;
  }

  listGrants(opts: { readonly includeRevoked?: boolean; readonly providerId?: string } = {}): EdgeGrantRow[] {
    const clauses: string[] = [];
    const args: (string | number)[] = [];
    if (!opts.includeRevoked) clauses.push("revoked_at IS NULL");
    if (opts.providerId) { clauses.push("provider_id = ?"); args.push(opts.providerId); }
    const where = clauses.length ? `WHERE ${clauses.join(" AND ")}` : "";
    return (this.db.prepare(`SELECT * FROM edge_grants ${where} ORDER BY created_at DESC`).all(...args) as RawRow[]).map(toGrant);
  }

  findActiveGrants(filter: {
    readonly requesterScope: string;
    readonly providerId: string;
    readonly pairingEpoch: string;
    readonly capabilityId: string;
    readonly manifestHash: string;
    readonly now?: number;
  }): EdgeGrantRow[] {
    const now = filter.now ?? this.now();
    return (this.db.prepare(`
      SELECT * FROM edge_grants
      WHERE requester_scope = ?
        AND provider_id = ?
        AND pairing_epoch = ?
        AND capability_id = ?
        AND manifest_hash = ?
        AND revoked_at IS NULL
        AND expires_at > ?
      ORDER BY created_at DESC
    `).all(
      filter.requesterScope,
      filter.providerId,
      filter.pairingEpoch,
      filter.capabilityId,
      filter.manifestHash,
      now,
    ) as RawRow[]).map(toGrant);
  }

  revokeGrant(id: string, now = this.now()): boolean {
    const res = this.db.prepare("UPDATE edge_grants SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL").run(now, id);
    return Number(res.changes) > 0;
  }

  revokeGrantsByNetworkChange(providerId: string, newNetworkEpoch: string, now = this.now()): number {
    const res = this.db.prepare(`
      UPDATE edge_grants
      SET revoked_at = ?
      WHERE provider_id = ? AND revoked_at IS NULL AND network_epoch IS NOT NULL AND network_epoch != ?
    `).run(now, providerId, newNetworkEpoch);
    return Number(res.changes);
  }

  /** Revoke all active local-terminal grants when that terminal exits or switches session (#7848, #7856). */
  revokeGrantsForTerminal(terminalId: string, opts?: { readonly exceptSessionEpoch?: string; readonly now?: number }): number {
    const now = opts?.now ?? this.now();
    const prefix = `local:terminal:${terminalId}:`;
    const rows = this.db.prepare(`
      SELECT id, requester_scope FROM edge_grants
      WHERE revoked_at IS NULL
    `).all() as RawRow[];
    let count = 0;
    const keepExact = opts?.exceptSessionEpoch !== undefined ? `${prefix}${opts.exceptSessionEpoch}` : null;
    const keepRoomPrefix = keepExact !== null ? `${keepExact}+room:` : null;
    for (const r of rows) {
      const scope = String(r.requester_scope);
      if (!scope.startsWith(prefix)) continue;
      if (keepExact !== null && (scope === keepExact || scope.startsWith(keepRoomPrefix!))) continue;
      const res = this.db.prepare("UPDATE edge_grants SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL").run(now, String(r.id));
      count += Number(res.changes);
    }
    return count;
  }

  // ---------------------------------------------------------------------------
  // Jobs (`edge_jobs`) & Split CAS State Machine
  // ---------------------------------------------------------------------------

  createJob(input: {
    readonly id?: string;
    readonly requesterScope: string;
    readonly idempotencyKey: string;
    readonly requestDigest: string;
    readonly approvalDigest?: string | null;
    readonly providerId: string;
    readonly pairingEpoch: string;
    readonly capabilityId: string;
    readonly manifestHash: string;
    readonly requesterTerminalId: string;
    readonly requesterSessionEpoch: string;
    readonly requesterRoomId?: string | null;
    readonly requesterHandle?: string | null;
    readonly originDeviceId?: string | null;
    readonly originPairingEpoch?: string | null;
    readonly redactionRooms?: readonly string[];
    readonly grantId?: string | null;
    readonly grantExpiresAt?: number | null;
    readonly targetOrigin?: string | null;
    readonly executionState: "pending_approval" | "queued";
    readonly deadlineAt: number;
    readonly eventPayload?: Record<string, unknown>;
  }): { readonly job: EdgeJobRow; readonly created: boolean } {
    return this.tx(() => {
      const existing = this.db.prepare(`
        SELECT * FROM edge_jobs WHERE requester_scope = ? AND idempotency_key = ?
      `).get(input.requesterScope, input.idempotencyKey) as RawRow | undefined;

      if (existing) {
        const row = toJob(existing);
        if (row.requestDigest !== input.requestDigest) {
          throw new EdgeError(409, "edge_conflict", "idempotency_key already used with different request parameters");
        }
        return { job: row, created: false };
      }

      const now = this.now();
      const id = input.id ?? `ejob_${randomUUID().slice(0, 12)}`;
      const dispatchEpoch = input.executionState === "queued" ? 1 : 0;
      this.db.prepare(`
        INSERT INTO edge_jobs (
          id, requester_scope, idempotency_key, request_digest, approval_digest,
          provider_id, pairing_epoch, dispatch_epoch, exec_lease_issued,
          capability_id, manifest_hash, requester_terminal_id, requester_session_epoch,
          requester_room_id, requester_handle, origin_device_id, origin_pairing_epoch,
          redaction_rooms_json, grant_id, grant_expires_at, target_origin,
          execution_state, delivery_state, cancel_requested_at,
          last_completed_step, result_path, result_expires_at, result_summary, error_code,
          created_at, updated_at, deadline_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', NULL, NULL, NULL, NULL, NULL, NULL, ?, ?, ?)
      `).run(
        id,
        input.requesterScope,
        input.idempotencyKey,
        input.requestDigest,
        input.approvalDigest ?? null,
        input.providerId,
        input.pairingEpoch,
        dispatchEpoch,
        input.capabilityId,
        input.manifestHash,
        input.requesterTerminalId,
        input.requesterSessionEpoch,
        input.requesterRoomId ?? null,
        input.requesterHandle ?? null,
        input.originDeviceId ?? null,
        input.originPairingEpoch ?? null,
        JSON.stringify([...new Set(input.redactionRooms ?? [])]),
        input.grantId ?? null,
        input.grantExpiresAt ?? null,
        input.targetOrigin ?? null,
        input.executionState,
        now,
        now,
        input.deadlineAt,
      );

      const deviceId = deviceIdFromProvider(input.providerId);
      if (deviceId) {
        this.appendEventInTx(
          deviceId,
          input.pairingEpoch,
          input.executionState === "pending_approval" ? "job_pending_approval" : "job_queued",
          id,
          {
            jobId: id,
            providerId: input.providerId,
            pairingEpoch: input.pairingEpoch,
            executionState: input.executionState,
            dispatchEpoch,
            deadlineAt: input.deadlineAt,
            createdAt: now,
            ...(input.grantId ? { grantId: input.grantId } : {}),
            ...(input.eventPayload ?? {}),
          },
          now,
        );
      }
      this.auditInTx(now, id, input.requesterScope, "job_created", input.providerId, input.capabilityId, input.targetOrigin ?? null, null);
      return { job: this.getJob(id)!, created: true };
    });
  }

  getJob(id: string): EdgeJobRow | null {
    const r = this.db.prepare("SELECT * FROM edge_jobs WHERE id = ?").get(id) as RawRow | undefined;
    return r ? toJob(r) : null;
  }

  listJobs(opts: { readonly providerId?: string; readonly states?: readonly EdgeExecutionState[]; readonly limit?: number } = {}): EdgeJobRow[] {
    const clauses: string[] = [];
    const args: (string | number)[] = [];
    if (opts.providerId) { clauses.push("provider_id = ?"); args.push(opts.providerId); }
    if (opts.states?.length) {
      clauses.push(`execution_state IN (${opts.states.map(() => "?").join(",")})`);
      args.push(...opts.states);
    }
    const where = clauses.length ? `WHERE ${clauses.join(" AND ")}` : "";
    const limit = Math.min(Math.max(opts.limit ?? 100, 1), 500);
    return (this.db.prepare(`SELECT * FROM edge_jobs ${where} ORDER BY created_at DESC LIMIT ?`).all(...args, limit) as RawRow[]).map(toJob);
  }

  /** List ALL non-terminal, not-yet-cancel-requested jobs without arbitrary row cap (for global/device disable; #7870). */
  listActiveUncanceledJobs(opts: { readonly providerId?: string; readonly states?: readonly EdgeExecutionState[] } = {}): EdgeJobRow[] {
    const clauses: string[] = [
      "cancel_requested_at IS NULL",
      "execution_state NOT IN ('succeeded','failed','denied','canceled','expired','interrupted','unknown')",
    ];
    const args: (string | number)[] = [];
    if (opts.providerId) { clauses.push("provider_id = ?"); args.push(opts.providerId); }
    if (opts.states?.length) {
      clauses.push(`execution_state IN (${opts.states.map(() => "?").join(",")})`);
      args.push(...opts.states);
    }
    return (this.db.prepare(`SELECT * FROM edge_jobs WHERE ${clauses.join(" AND ")} ORDER BY created_at ASC`).all(...args) as RawRow[]).map(toJob);
  }

  /** List all non-terminal, not-yet-cancel-requested jobs initiated by a local terminal on this daemon (never matches peer-node jobs; #7846, #7848, #7858). */
  listActiveLocalJobsForTerminal(terminalId: string, opts?: { readonly exceptSessionEpoch?: string }): EdgeJobRow[] {
    if (opts?.exceptSessionEpoch !== undefined) {
      return (this.db.prepare(`
        SELECT * FROM edge_jobs
        WHERE origin_device_id IS NULL
          AND requester_terminal_id = ?
          AND requester_session_epoch != ?
          AND cancel_requested_at IS NULL
          AND execution_state NOT IN ('succeeded','failed','denied','canceled','expired','interrupted','unknown')
        ORDER BY created_at ASC
      `).all(terminalId, opts.exceptSessionEpoch) as RawRow[]).map(toJob);
    }
    return (this.db.prepare(`
      SELECT * FROM edge_jobs
      WHERE origin_device_id IS NULL
        AND requester_terminal_id = ?
        AND cancel_requested_at IS NULL
        AND execution_state NOT IN ('succeeded','failed','denied','canceled','expired','interrupted','unknown')
      ORDER BY created_at ASC
    `).all(terminalId) as RawRow[]).map(toJob);
  }

  markNoticeAcked(jobId: string, providerId: string, pairingEpoch: string): EdgeJobRow | null {
    return this.tx(() => {
      const now = this.now();
      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET delivery_state = CASE WHEN delivery_state = 'pending' THEN 'delivered' ELSE delivery_state END,
            updated_at = ?
        WHERE id = ? AND provider_id = ? AND pairing_epoch = ?
      `).run(now, jobId, providerId, pairingEpoch);
      if (Number(res.changes) === 0) return null;
      return this.getJob(jobId);
    });
  }

  /** CAS 1 (atomic with optional grant insert; #6635 ①, #6636 ②): `pending_approval → queued`. */
  approveToQueued(jobId: string, opts: {
    readonly approvalDigest: string;
    readonly pairingEpoch: string;
    readonly actor: string;
    readonly grantInput?: GrantInsertInput;
    readonly now?: number;
  }): { readonly job: EdgeJobRow; readonly grant?: EdgeGrantRow } | null {
    return this.tx(() => {
      const now = opts.now ?? this.now();
      const existing = this.getJob(jobId);
      if (!existing || !this.isOriginStillValidInTx(existing)) return null;

      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = 'queued',
            approval_digest = ?,
            dispatch_epoch = dispatch_epoch + 1,
            updated_at = ?
        WHERE id = ?
          AND execution_state = 'pending_approval'
          AND deadline_at > ?
          AND cancel_requested_at IS NULL
          AND pairing_epoch = ?
      `).run(opts.approvalDigest, now, jobId, now, opts.pairingEpoch);
      if (Number(res.changes) !== 1) return null;

      let grant: EdgeGrantRow | undefined;
      if (opts.grantInput) {
        grant = this.insertGrantInTx(opts.grantInput);
        this.db.prepare("UPDATE edge_jobs SET grant_id = ?, grant_expires_at = ? WHERE id = ?")
          .run(grant.id, grant.expiresAt, jobId);
      }

      const job = this.getJob(jobId)!;
      const deviceId = deviceIdFromProvider(job.providerId);
      if (deviceId) {
        this.appendEventInTx(deviceId, job.pairingEpoch, "job_queued", job.id, {
          jobId: job.id,
          executionState: job.executionState,
          dispatchEpoch: job.dispatchEpoch,
          approvalDigest: job.approvalDigest,
          ...(job.grantId ? { grantId: job.grantId } : {}),
        }, now);
      }
      this.auditInTx(now, job.id, opts.actor, "job_approved_queued", job.providerId, job.capabilityId, job.targetOrigin, null);
      return { job, ...(grant ? { grant } : {}) };
    });
  }

  /** CAS 2a (atomic mobile self-approval + optional grant insert; #6635 ①): `pending_approval → accepted` + `ExecLease`. */
  approveAndIssueLease(jobId: string, opts: {
    readonly providerId: string;
    readonly pairingEpoch: string;
    readonly approvalDigest: string;
    readonly grantExpiresAt: number;
    readonly grantInput?: GrantInsertInput;
    readonly networkEpoch?: string | null;
    readonly params?: Record<string, unknown>;
    readonly canonicalParamsJson?: string;
    readonly actor: string;
    readonly now?: number;
  }): { readonly job: EdgeJobRow; readonly lease: ExecLease; readonly grant?: EdgeGrantRow } | null {
    return this.tx(() => {
      const now = opts.now ?? this.now();
      const existing = this.getJob(jobId);
      if (!existing || !this.isOriginStillValidInTx(existing)) return null;
      const cappedLeaseExpiresAt = Math.min(existing.deadlineAt, opts.grantExpiresAt);
      if (cappedLeaseExpiresAt <= now) return null;

      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = 'accepted',
            approval_digest = ?,
            dispatch_epoch = dispatch_epoch + 1,
            exec_lease_issued = 1,
            delivery_state = 'delivered',
            updated_at = ?
        WHERE id = ?
          AND provider_id = ?
          AND execution_state = 'pending_approval'
          AND deadline_at > ?
          AND cancel_requested_at IS NULL
          AND exec_lease_issued = 0
          AND pairing_epoch = ?
      `).run(opts.approvalDigest, now, jobId, opts.providerId, now, opts.pairingEpoch);
      if (Number(res.changes) !== 1) return null;

      let grant: EdgeGrantRow | undefined;
      if (opts.grantInput) {
        grant = this.insertGrantInTx(opts.grantInput);
        this.db.prepare("UPDATE edge_jobs SET grant_id = ?, grant_expires_at = ? WHERE id = ?")
          .run(grant.id, grant.expiresAt, jobId);
      }

      const job = this.getJob(jobId)!;
      // Strictly cap leaseExpiresAt to the tightest upper bound (existing deadline, snapshot expiresAt, grant expiresAt; #6646 ②)
      const finalLeaseExpiresAt = Math.min(cappedLeaseExpiresAt, grant?.expiresAt ?? cappedLeaseExpiresAt);
      const lease: ExecLease = {
        jobId: job.id,
        approvalDigest: opts.approvalDigest,
        pairingEpoch: job.pairingEpoch,
        dispatchEpoch: job.dispatchEpoch,
        ...(opts.networkEpoch !== undefined ? { networkEpoch: opts.networkEpoch } : {}),
        leaseExpiresAt: finalLeaseExpiresAt,
        ...(opts.params ? { params: opts.params } : {}),
        ...(opts.canonicalParamsJson !== undefined ? { canonicalParamsJson: opts.canonicalParamsJson } : {}),
      };
      this.auditInTx(now, job.id, opts.actor, "job_lease_issued", job.providerId, job.capabilityId, job.targetOrigin, null);
      return { job, lease, ...(grant ? { grant } : {}) };
    });
  }

  /** CAS 2b: `queued → accepted` (re-checks active origin, unrevoked grant, & grant networkEpoch before issuing `ExecLease`; #6635 ②, #6736). */
  claimQueued(jobId: string, opts: {
    readonly dispatchEpoch: number;
    readonly pairingEpoch: string;
    readonly grantExpiresAt?: number;
    readonly expectedNetworkEpoch?: string | null;
    readonly networkEpoch?: string | null;
    readonly params?: Record<string, unknown>;
    readonly canonicalParamsJson?: string;
    readonly now?: number;
  }): { readonly job: EdgeJobRow; readonly lease: ExecLease } | null {
    return this.tx(() => {
      const now = opts.now ?? this.now();
      const existing = this.getJob(jobId);
      if (!existing || !this.isOriginStillValidInTx(existing)) return null;
      const grantCheck = this.isGrantStillValidInTx(existing.grantId, now);
      if (!grantCheck.ok) return null;
      if (existing.targetOrigin !== null && existing.providerId.startsWith("device:")) {
        if (!opts.expectedNetworkEpoch || !opts.expectedNetworkEpoch.trim()) return null;
        if (existing.grantId !== null && grantCheck.networkEpoch !== opts.expectedNetworkEpoch) return null;
      }

      const capExpires = Math.min(
        existing.deadlineAt,
        existing.grantExpiresAt ?? existing.deadlineAt,
        grantCheck.expiresAt ?? existing.deadlineAt,
        opts.grantExpiresAt ?? existing.deadlineAt,
      );
      if (capExpires <= now) return null;

      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = 'accepted',
            exec_lease_issued = 1,
            delivery_state = 'delivered',
            updated_at = ?
        WHERE id = ?
          AND execution_state = 'queued'
          AND deadline_at > ?
          AND cancel_requested_at IS NULL
          AND exec_lease_issued = 0
          AND approval_digest IS NOT NULL
          AND dispatch_epoch = ?
          AND pairing_epoch = ?
      `).run(now, jobId, now, opts.dispatchEpoch, opts.pairingEpoch);
      if (Number(res.changes) !== 1) return null;
      const job = this.getJob(jobId)!;
      const lease: ExecLease = {
        jobId: job.id,
        approvalDigest: job.approvalDigest!,
        pairingEpoch: job.pairingEpoch,
        dispatchEpoch: job.dispatchEpoch,
        ...(opts.networkEpoch !== undefined ? { networkEpoch: opts.networkEpoch } : {}),
        leaseExpiresAt: capExpires,
        ...(opts.params ? { params: opts.params } : {}),
        ...(opts.canonicalParamsJson !== undefined ? { canonicalParamsJson: opts.canonicalParamsJson } : {}),
      };
      return { job, lease };
    });
  }

  /** CAS 3: `accepted → running` (records started-execution evidence ONLY; never grants authority). */
  markRunning(jobId: string, opts: {
    readonly dispatchEpoch: number;
    readonly pairingEpoch: string;
    readonly step?: string;
    readonly now?: number;
  }): EdgeJobRow | null {
    return this.tx(() => {
      const now = opts.now ?? this.now();
      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = 'running',
            last_completed_step = COALESCE(?, last_completed_step),
            updated_at = ?
        WHERE id = ?
          AND execution_state = 'accepted'
          AND exec_lease_issued = 1
          AND dispatch_epoch = ?
          AND pairing_epoch = ?
      `).run(opts.step ?? null, now, jobId, opts.dispatchEpoch, opts.pairingEpoch);
      return Number(res.changes) === 1 ? this.getJob(jobId) : null;
    });
  }

  updateProgress(jobId: string, opts: {
    readonly providerId: string;
    readonly dispatchEpoch: number;
    readonly pairingEpoch: string;
    readonly step: string;
    readonly now?: number;
  }): EdgeJobRow | null {
    return this.tx(() => {
      const now = opts.now ?? this.now();
      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = CASE WHEN execution_state = 'accepted' THEN 'running' ELSE execution_state END,
            last_completed_step = ?,
            updated_at = ?
        WHERE id = ?
          AND provider_id = ?
          AND execution_state IN ('accepted', 'running')
          AND exec_lease_issued = 1
          AND dispatch_epoch = ?
          AND pairing_epoch = ?
      `).run(opts.step, now, jobId, opts.providerId, opts.dispatchEpoch, opts.pairingEpoch);
      return Number(res.changes) === 1 ? this.getJob(jobId) : null;
    });
  }

  /** CAS 4: Normal timeout expiry for unstarted jobs; returns affected `(deviceId, pairingEpoch)` pairs for SSE push (#6638 ②). */
  expireTimedOut(now = this.now()): { readonly count: number; readonly affectedDevices: readonly { readonly deviceId: string; readonly pairingEpoch: string }[] } {
    return this.tx(() => {
      const rows = this.db.prepare(`
        SELECT id, provider_id, pairing_epoch, capability_id, target_origin
        FROM edge_jobs
        WHERE execution_state IN ('pending_approval', 'queued')
          AND deadline_at <= ?
          AND exec_lease_issued = 0
      `).all(now) as RawRow[];
      if (!rows.length) return { count: 0, affectedDevices: [] };

      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = 'expired',
            error_code = COALESCE(error_code, 'edge_expired'),
            updated_at = ?
        WHERE execution_state IN ('pending_approval', 'queued')
          AND deadline_at <= ?
          AND exec_lease_issued = 0
      `).run(now, now);

      const seen = new Map<string, { readonly deviceId: string; readonly pairingEpoch: string }>();
      for (const r of rows) {
        const providerId = String(r.provider_id);
        const pairingEpoch = String(r.pairing_epoch);
        const deviceId = deviceIdFromProvider(providerId);
        if (deviceId) {
          this.appendEventInTx(deviceId, pairingEpoch, "job_expired", String(r.id), {
            jobId: String(r.id),
            executionState: "expired",
          }, now);
          seen.set(`${deviceId}:${pairingEpoch}`, { deviceId, pairingEpoch });
        }
        this.auditInTx(now, String(r.id), "system", "job_expired", providerId, String(r.capability_id), r.target_origin == null ? null : String(r.target_origin), "edge_expired");
      }
      return { count: Number(res.changes), affectedDevices: [...seen.values()] };
    });
  }

  /** CAS 5: `accepted / running → reconciling` (does NOT check `deadline_at > now`). */
  markReconciling(jobId: string, opts: { readonly dispatchEpoch: number; readonly now?: number }): EdgeJobRow | null {
    return this.tx(() => {
      const now = opts.now ?? this.now();
      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = 'reconciling', updated_at = ?
        WHERE id = ?
          AND execution_state IN ('accepted', 'running')
          AND dispatch_epoch = ?
      `).run(now, jobId, opts.dispatchEpoch);
      return Number(res.changes) === 1 ? this.getJob(jobId) : null;
    });
  }

  /** CAS 5b: Bulk transition ALL active `accepted / running` jobs for a disconnected provider to `reconciling` (uncapped; #7885). */
  markProviderJobsReconciling(providerId: string, now = this.now()): number {
    return this.tx(() => {
      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = 'reconciling', updated_at = ?
        WHERE provider_id = ?
          AND execution_state IN ('accepted', 'running')
      `).run(now, providerId);
      return Number(res.changes);
    });
  }

  /** CAS 6: Terminal convergence (`accepted / running / reconciling → terminal`, NO `deadline_at > now` check!).
   *  Requires matching `(dispatchEpoch, pairingEpoch)` even on duplicate terminal ACK (#6636 ③). */
  completeTerminal(jobId: string, opts: {
    readonly state: "succeeded" | "failed" | "canceled" | "interrupted" | "unknown";
    readonly dispatchEpoch: number;
    readonly pairingEpoch: string;
    readonly providerId?: string;
    readonly resultPath?: string | null;
    readonly resultExpiresAt?: number | null;
    readonly resultSummary?: string | null;
    readonly errorCode?: string | null;
    readonly actor: string;
    readonly now?: number;
  }): { readonly applied: boolean; readonly alreadyTerminal: boolean; readonly job: EdgeJobRow | null } {
    return this.tx(() => {
      const existing = this.getJob(jobId);
      if (!existing) return { applied: false, alreadyTerminal: false, job: null };
      if (opts.providerId && existing.providerId !== opts.providerId) {
        return { applied: false, alreadyTerminal: false, job: null };
      }
      // Enforce epoch match BEFORE idempotent terminal ACK (#6636 ③)
      if (existing.dispatchEpoch !== opts.dispatchEpoch || existing.pairingEpoch !== opts.pairingEpoch) {
        return { applied: false, alreadyTerminal: false, job: existing };
      }
      if (TERMINAL_STATES.has(existing.executionState)) {
        return { applied: false, alreadyTerminal: true, job: existing };
      }
      if (!existing.execLeaseIssued) {
        return { applied: false, alreadyTerminal: false, job: existing };
      }
      const now = opts.now ?? this.now();
      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = ?,
            delivery_state = 'acked',
            result_path = COALESCE(?, result_path),
            result_expires_at = COALESCE(?, result_expires_at),
            result_summary = COALESCE(?, result_summary),
            error_code = COALESCE(?, error_code),
            updated_at = ?
        WHERE id = ?
          AND execution_state IN ('accepted', 'running', 'reconciling')
          AND exec_lease_issued = 1
          AND dispatch_epoch = ?
          AND pairing_epoch = ?
      `).run(
        opts.state,
        opts.resultPath ?? null,
        opts.resultExpiresAt ?? null,
        opts.resultSummary ?? null,
        opts.errorCode ?? null,
        now,
        jobId,
        opts.dispatchEpoch,
        opts.pairingEpoch,
      );
      if (Number(res.changes) !== 1) return { applied: false, alreadyTerminal: false, job: this.getJob(jobId) };
      const job = this.getJob(jobId)!;
      this.auditInTx(now, job.id, opts.actor, `job_${opts.state}`, job.providerId, job.capabilityId, job.targetOrigin, opts.errorCode ?? null);
      return { applied: true, alreadyTerminal: false, job };
    });
  }

  denyPending(jobId: string, opts: {
    readonly providerId?: string;
    readonly pairingEpoch: string;
    readonly actor: string;
    readonly now?: number;
  }): EdgeJobRow | null {
    return this.tx(() => {
      const now = opts.now ?? this.now();
      const sql = opts.providerId
        ? `UPDATE edge_jobs SET execution_state = 'denied', error_code = 'edge_denied', updated_at = ?
           WHERE id = ? AND provider_id = ? AND execution_state = 'pending_approval' AND pairing_epoch = ?`
        : `UPDATE edge_jobs SET execution_state = 'denied', error_code = 'edge_denied', updated_at = ?
           WHERE id = ? AND execution_state = 'pending_approval' AND pairing_epoch = ?`;
      const res = opts.providerId
        ? this.db.prepare(sql).run(now, jobId, opts.providerId, opts.pairingEpoch)
        : this.db.prepare(sql).run(now, jobId, opts.pairingEpoch);
      if (Number(res.changes) !== 1) return null;
      const job = this.getJob(jobId)!;
      this.auditInTx(now, job.id, opts.actor, "job_denied", job.providerId, job.capabilityId, job.targetOrigin, "edge_denied");
      return job;
    });
  }

  failPending(jobId: string, opts: {
    readonly providerId: string;
    readonly pairingEpoch: string;
    readonly errorCode: EdgeErrorCode;
    readonly actor: string;
    readonly now?: number;
  }): EdgeJobRow | null {
    if (!EDGE_ERROR_CODE_SET.has(opts.errorCode)) {
      throw new EdgeError(400, "edge_bad_request", "invalid errorCode");
    }
    return this.tx(() => {
      const now = opts.now ?? this.now();
      const res = this.db.prepare(`
        UPDATE edge_jobs
        SET execution_state = 'failed',
            delivery_state = 'acked',
            error_code = ?,
            updated_at = ?
        WHERE id = ?
          AND provider_id = ?
          AND execution_state = 'pending_approval'
          AND pairing_epoch = ?
      `).run(opts.errorCode, now, jobId, opts.providerId, opts.pairingEpoch);
      if (Number(res.changes) !== 1) return null;
      const job = this.getJob(jobId)!;
      this.auditInTx(now, job.id, opts.actor, "job_failed", job.providerId, job.capabilityId, job.targetOrigin, opts.errorCode);
      return job;
    });
  }

  requestCancel(jobId: string, opts: { readonly actor: string; readonly now?: number }): EdgeJobRow | null {
    return this.tx(() => {
      const existing = this.getJob(jobId);
      if (!existing) return null;
      if (TERMINAL_STATES.has(existing.executionState)) return existing;
      if (existing.cancelRequestedAt !== null) return existing;
      const now = opts.now ?? this.now();
      this.db.prepare(`
        UPDATE edge_jobs
        SET cancel_requested_at = COALESCE(cancel_requested_at, ?),
            execution_state = CASE
              WHEN execution_state IN ('pending_approval', 'queued') AND exec_lease_issued = 0 THEN 'canceled'
              ELSE execution_state
            END,
            updated_at = ?
        WHERE id = ? AND execution_state NOT IN ('succeeded','failed','denied','canceled','expired','interrupted','unknown')
      `).run(now, now, jobId);
      const job = this.getJob(jobId)!;
      const deviceId = deviceIdFromProvider(job.providerId);
      if (deviceId) {
        this.appendEventInTx(deviceId, job.pairingEpoch, "job_cancel_requested", job.id, {
          jobId: job.id,
          executionState: job.executionState,
          cancelRequestedAt: job.cancelRequestedAt,
        }, now);
      }
      this.auditInTx(now, job.id, opts.actor, "job_cancel_requested", job.providerId, job.capabilityId, job.targetOrigin, null);
      return job;
    });
  }

  // ---------------------------------------------------------------------------
  // Per-(device_id, pairing_epoch) Monotonic Event Cursor + Watermark (#6638 ②, A5 #3)
  // ---------------------------------------------------------------------------

  private ensureWatermarkInTx(deviceId: string, pairingEpoch: string): { readonly lastSeq: number; readonly trimmedThroughSeq: number } {
    const row = this.db.prepare(`
      SELECT last_seq, trimmed_through_seq FROM edge_event_watermarks
      WHERE device_id = ? AND pairing_epoch = ?
    `).get(deviceId, pairingEpoch) as RawRow | undefined;
    if (row) return { lastSeq: Number(row.last_seq), trimmedThroughSeq: Number(row.trimmed_through_seq) };
    this.db.prepare(`
      INSERT INTO edge_event_watermarks (device_id, pairing_epoch, last_seq, trimmed_through_seq)
      VALUES (?, ?, 0, 0)
    `).run(deviceId, pairingEpoch);
    return { lastSeq: 0, trimmedThroughSeq: 0 };
  }

  private appendEventInTx(
    deviceId: string,
    pairingEpoch: string,
    eventType: string,
    jobId: string | null,
    payload: Record<string, unknown>,
    now: number,
  ): number {
    const wm = this.ensureWatermarkInTx(deviceId, pairingEpoch);
    const nextSeq = wm.lastSeq + 1;
    this.db.prepare(`
      INSERT INTO edge_events (device_id, pairing_epoch, seq, event_type, job_id, payload, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    `).run(deviceId, pairingEpoch, nextSeq, eventType, jobId, JSON.stringify(payload), now);

    let nextTrimmed = wm.trimmedThroughSeq;
    const cutoff = nextSeq - MAX_EVENTS_PER_DEVICE;
    if (cutoff > nextTrimmed) {
      this.db.prepare(`
        DELETE FROM edge_events WHERE device_id = ? AND pairing_epoch = ? AND seq <= ?
      `).run(deviceId, pairingEpoch, cutoff);
      nextTrimmed = cutoff;
    }

    this.db.prepare(`
      UPDATE edge_event_watermarks SET last_seq = ?, trimmed_through_seq = ?
      WHERE device_id = ? AND pairing_epoch = ?
    `).run(nextSeq, nextTrimmed, deviceId, pairingEpoch);
    this.db.prepare(`
      UPDATE edge_device_settings SET event_seq = ?, trimmed_through_seq = ?, updated_at = ?
      WHERE device_id = ? AND pairing_epoch = ?
    `).run(nextSeq, nextTrimmed, now, deviceId, pairingEpoch);
    return nextSeq;
  }

  /** Atomic same-snapshot read of `{ cursor: S, jobs }` for `GET /edge/jobs/pending`. */
  getPendingSnapshot(deviceId: string, pairingEpoch: string): { readonly cursor: number; readonly jobs: EdgeJobRow[] } {
    return this.tx(() => {
      const wm = this.ensureWatermarkInTx(deviceId, pairingEpoch);
      const jobs = (this.db.prepare(`
        SELECT * FROM edge_jobs
        WHERE provider_id = ?
          AND pairing_epoch = ?
          AND execution_state NOT IN ('succeeded','failed','denied','canceled','expired','interrupted','unknown')
        ORDER BY created_at ASC
      `).all(`device:${deviceId}`, pairingEpoch) as RawRow[]).map(toJob);
      return { cursor: wm.lastSeq, jobs };
    });
  }

  /** Replay events strictly after cursor `S` (`GET /edge/stream?after=S`).
   *  Accurately detects truncation even from `afterSeq = 0` AND isolates per `(deviceId, pairingEpoch)` (#6638 ②, A5 #3). */
  listEventsAfter(deviceId: string, pairingEpoch: string, afterSeq: number): {
    readonly gap: boolean;
    readonly cursor: number;
    readonly events: EdgeEventRow[];
  } {
    return this.tx(() => {
      const wm = this.ensureWatermarkInTx(deviceId, pairingEpoch);
      if (afterSeq > wm.lastSeq || afterSeq < wm.trimmedThroughSeq) {
        return { gap: true, cursor: wm.lastSeq, events: [] };
      }
      const events = (this.db.prepare(`
        SELECT * FROM edge_events
        WHERE device_id = ? AND pairing_epoch = ? AND seq > ?
        ORDER BY seq ASC
      `).all(deviceId, pairingEpoch, afterSeq) as RawRow[]).map(toEvent);
      return { gap: false, cursor: wm.lastSeq, events };
    });
  }

  // ---------------------------------------------------------------------------
  // Audit & Result Expiry Sweep (#6637 ①)
  // ---------------------------------------------------------------------------

  audit(entry: Omit<EdgeAuditRow, "id" | "ts"> & { readonly ts?: number }): void {
    this.auditInTx(entry.ts ?? this.now(), entry.jobId, entry.actor, entry.event, entry.providerId, entry.capabilityId, entry.targetOrigin, entry.errorCode);
  }

  private auditInTx(
    ts: number,
    jobId: string | null,
    actor: string,
    event: string,
    providerId: string,
    capabilityId: string,
    targetOrigin: string | null,
    errorCode: string | null,
  ): void {
    this.db.prepare(`
      INSERT INTO edge_audit (ts, job_id, actor, event, provider_id, capability_id, target_origin, error_code)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?)
    `).run(ts, jobId, actor, event, providerId, capabilityId, targetOrigin, errorCode);
  }

  listAudit(limit = 100): EdgeAuditRow[] {
    return (this.db.prepare("SELECT * FROM edge_audit ORDER BY id DESC LIMIT ?").all(Math.min(Math.max(limit, 1), 500)) as RawRow[]).map(toAudit);
  }

  /** Persist & monotonically union local redaction rooms for a 1-hop peer invocation BEFORE dialing the peer (#7445 ②, #7446 ①). */
  upsertPeerBinding(input: {
    readonly peerId: string;
    readonly peerPairingKey: string;
    readonly requesterScope: string;
    readonly idempotencyKeyHash: string;
    readonly redactionRooms: readonly string[];
  }): readonly string[] {
    return this.tx(() => {
      const existing = this.db.prepare(`
        SELECT redaction_rooms_json FROM edge_peer_bindings
        WHERE peer_id = ? AND peer_pairing_key = ? AND requester_scope = ? AND idempotency_key_hash = ?
      `).get(input.peerId, input.peerPairingKey, input.requesterScope, input.idempotencyKeyHash) as RawRow | undefined;
      let merged: string[];
      if (existing) {
        const prevRooms = parseRedactionRoomsJson(existing.redaction_rooms_json);
        if (prevRooms === null) {
          throw new EdgeError(500, "edge_withheld", "corrupted peer redaction binding");
        }
        merged = [...new Set([...prevRooms, ...input.redactionRooms])];
        this.db.prepare(`
          UPDATE edge_peer_bindings SET redaction_rooms_json = ?, updated_at = ?
          WHERE peer_id = ? AND peer_pairing_key = ? AND requester_scope = ? AND idempotency_key_hash = ?
        `).run(JSON.stringify(merged), this.now(), input.peerId, input.peerPairingKey, input.requesterScope, input.idempotencyKeyHash);
      } else {
        merged = [...new Set(input.redactionRooms)];
        this.db.prepare(`
          INSERT INTO edge_peer_bindings (
            peer_id, peer_pairing_key, requester_scope, idempotency_key_hash, full_job_id, redaction_rooms_json, updated_at
          ) VALUES (?, ?, ?, ?, NULL, ?, ?)
        `).run(input.peerId, input.peerPairingKey, input.requesterScope, input.idempotencyKeyHash, JSON.stringify(merged), this.now());
      }
      return merged;
    });
  }

  /** Link the peer's returned `fullJobId` (`node:<peerId>:<remoteJobId>`) onto its durable binding row. */
  bindPeerJobId(input: {
    readonly peerId: string;
    readonly peerPairingKey: string;
    readonly requesterScope: string;
    readonly idempotencyKeyHash: string;
    readonly fullJobId: string;
  }): void {
    this.tx(() => {
      this.db.prepare(`
        UPDATE edge_peer_bindings SET full_job_id = ?, updated_at = ?
        WHERE peer_id = ? AND peer_pairing_key = ? AND requester_scope = ? AND idempotency_key_hash = ?
      `).run(input.fullJobId, this.now(), input.peerId, input.peerPairingKey, input.requesterScope, input.idempotencyKeyHash);
    });
  }

  getPeerBindingByKey(input: {
    readonly peerId: string;
    readonly peerPairingKey: string;
    readonly requesterScope: string;
    readonly idempotencyKeyHash: string;
  }): EdgePeerBindingRow | undefined {
    const r = this.db.prepare(`
      SELECT * FROM edge_peer_bindings
      WHERE peer_id = ? AND peer_pairing_key = ? AND requester_scope = ? AND idempotency_key_hash = ?
      LIMIT 1
    `).get(input.peerId, input.peerPairingKey, input.requesterScope, input.idempotencyKeyHash) as RawRow | undefined;
    if (!r) return undefined;
    return {
      peerId: String(r.peer_id),
      peerPairingKey: String(r.peer_pairing_key),
      requesterScope: String(r.requester_scope),
      idempotencyKeyHash: String(r.idempotency_key_hash),
      fullJobId: r.full_job_id == null ? null : String(r.full_job_id),
      redactionRooms: parseRedactionRoomsJson(r.redaction_rooms_json),
      updatedAt: Number(r.updated_at),
    };
  }

  getPeerBindingByJobId(fullJobId: string): EdgePeerBindingRow | undefined {
    const r = this.db.prepare("SELECT * FROM edge_peer_bindings WHERE full_job_id = ? LIMIT 1").get(fullJobId) as RawRow | undefined;
    if (!r) return undefined;
    return {
      peerId: String(r.peer_id),
      peerPairingKey: String(r.peer_pairing_key),
      requesterScope: String(r.requester_scope),
      idempotencyKeyHash: String(r.idempotency_key_hash),
      fullJobId: r.full_job_id == null ? null : String(r.full_job_id),
      redactionRooms: parseRedactionRoomsJson(r.redaction_rooms_json),
      updatedAt: Number(r.updated_at),
    };
  }

  /** Sweep expired result_path AND result_summary where `result_expires_at <= now` (#6637 ①). */
  takeExpiredResultPaths(now = this.now()): string[] {
    return this.tx(() => {
      const rows = this.db.prepare(`
        SELECT id, result_path FROM edge_jobs
        WHERE (result_path IS NOT NULL OR result_summary IS NOT NULL)
          AND result_expires_at IS NOT NULL AND result_expires_at <= ?
      `).all(now) as RawRow[];
      if (!rows.length) return [];
      this.db.prepare(`
        UPDATE edge_jobs SET result_path = NULL, result_summary = NULL
        WHERE (result_path IS NOT NULL OR result_summary IS NOT NULL)
          AND result_expires_at IS NOT NULL AND result_expires_at <= ?
      `).run(now);
      return rows.map((r) => (r.result_path == null ? "" : String(r.result_path))).filter(Boolean);
    });
  }
}

export type EdgePeerBindingRow = {
  readonly peerId: string;
  readonly peerPairingKey: string;
  readonly requesterScope: string;
  readonly idempotencyKeyHash: string;
  readonly fullJobId: string | null;
  readonly redactionRooms: readonly string[] | null;
  readonly updatedAt: number;
};

function parseRedactionRoomsJson(raw: unknown): readonly string[] | null {
  if (typeof raw !== "string") return null;
  try {
    const parsed = JSON.parse(raw);
    if (Array.isArray(parsed) && parsed.every((x) => typeof x === "string")) {
      return parsed as string[];
    }
    return null;
  } catch {
    return null;
  }
}

export function deviceIdFromProvider(providerId: string): string | null {
  return providerId.startsWith("device:") ? providerId.slice("device:".length) : null;
}

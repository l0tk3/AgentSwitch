import Foundation

/// Strictly privacy-minimized, in-memory lifecycle event emitted by `EdgeRuntime` for foreground UI feedback (`#8337`, `#8342`).
/// Contains ONLY internal `jobId`, safe fixed `capabilityId`, outcome `phase`, `durationMs`, and fixed `EdgeErrorCode`.
/// Never carries URLs, query parameters, IP addresses, credentials, or response payloads.
public struct EdgeJobActivityEvent: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case started
        case succeeded
        case blocked
        case failed
        case canceled
    }

    public let jobId: String
    public let capabilityId: String
    public let phase: Phase
    public let durationMs: Int64?
    public let reasonCode: EdgeErrorCode?
    public let timestampMs: Int64
    public let isPreProbeRejection: Bool

    public init(
        jobId: String,
        capabilityId: String,
        phase: Phase,
        durationMs: Int64? = nil,
        reasonCode: EdgeErrorCode? = nil,
        timestampMs: Int64,
        isPreProbeRejection: Bool = false
    ) {
        self.jobId = jobId
        self.capabilityId = capabilityId
        self.phase = phase
        self.durationMs = durationMs.map { max(0, min($0, 3_600_000)) }
        self.reasonCode = reasonCode
        self.timestampMs = timestampMs
        self.isPreProbeRejection = isPreProbeRejection
    }

    /// Classifies an `EdgeErrorCode` into `.blocked` (security/policy/permission refusal) vs `.failed`.
    public static func classifyError(_ code: EdgeErrorCode?) -> Phase {
        switch code {
        case .edgeSSRFBlocked, .edgeRedirectBlocked, .edgeDenied, .edgeForbidden,
             .edgePermissionDenied, .edgeWithheld, .edgeVpnLockdown, .edgeWifiUnavailable,
             .edgeDisabled:
            return .blocked
        default:
            return .failed
        }
    }

    /// Fixed short display tag derived strictly from `EdgeErrorCode` (never arbitrary free-form error text).
    public static func shortReasonTag(_ code: EdgeErrorCode?) -> String? {
        switch code {
        case .edgeSSRFBlocked: return "SSRF"
        case .edgeRedirectBlocked: return "Redirect"
        case .edgePermissionDenied: return "权限未开"
        case .edgeDenied, .edgeForbidden: return "策略拦截"
        case .edgeWithheld: return "结果超限"
        case .edgeVpnLockdown: return "VPN 限制"
        case .edgeWifiUnavailable: return "无 Wi-Fi"
        case .edgeDisabled: return "已停用"
        case .edgeExpired: return "超时"
        default: return nil
        }
    }

    /// Fixed human-readable explanation derived strictly from `EdgeErrorCode` (never arbitrary error text).
    public static func reasonDetail(_ code: EdgeErrorCode?) -> String? {
        switch code {
        case .edgeSSRFBlocked: return "目标地址命中安全拦截策略（回环/私网/云元数据或禁止端口）"
        case .edgeRedirectBlocked: return "跨源或非安全重定向已被拦截"
        case .edgePermissionDenied: return "本机本地网络权限未开启或已被拒绝"
        case .edgeDenied, .edgeForbidden: return "请求未通过端侧安全策略或已被拒绝"
        case .edgeWithheld: return "返回结果超出端侧安全限额，已中止回传"
        case .edgeVpnLockdown: return "当前 VPN 策略限制局域网直连访问"
        case .edgeWifiUnavailable: return "当前无可用 Wi-Fi 局域网连接"
        case .edgeDisabled: return "该节点的 Edge Tools 已停用"
        case .edgeExpired: return "任务执行或审批超时"
        default: return nil
        }
    }

    private static let knownCapabilities: [String: (id: String, label: String, title: String)] = [
        EdgeMobileCapabilities.pathId: (EdgeMobileCapabilities.pathId, "path", "Network Path Snapshot"),
        EdgeMobileCapabilities.tcpBatchId: (EdgeMobileCapabilities.tcpBatchId, "tcp_batch", "TCP Batch Probe"),
        EdgeMobileCapabilities.tcpId: (EdgeMobileCapabilities.tcpId, "tcp", "TCP Connect Probe"),
        EdgeMobileCapabilities.dnsId: (EdgeMobileCapabilities.dnsId, "dns", "DNS Resolve"),
        EdgeMobileCapabilities.udpId: (EdgeMobileCapabilities.udpId, "udp", "UDP Probe"),
        EdgeMobileCapabilities.diagId: (EdgeMobileCapabilities.diagId, "diag", "Network Diagnostic"),
        EdgeMobileCapabilities.httpId: (EdgeMobileCapabilities.httpId, "http", "HTTP/HTTPS Request"),
    ]

    /// Maps strictly against the 7 fixed `EdgeMobileCapabilities` identifiers; any unknown or malformed string
    /// (including query parameters or arbitrary suffixes) falls back to `"edge"` without echoing untrusted text.
    public static func sanitizeCapabilityId(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return knownCapabilities[key]?.id ?? "edge"
    }

    /// Compact fixed display label for the floating pill (strictly allowlisted; unknown falls back to `"edge"`).
    public static func shortCapabilityLabel(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return knownCapabilities[key]?.label ?? "edge"
    }

    /// Fixed human-readable capability title for the Plan C audit detail view (strictly allowlisted; unknown falls back to `"Edge Tool"`).
    public static func capabilityTitle(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return knownCapabilities[key]?.title ?? "Edge Tool"
    }

    /// Sanitizes a node display name for single-line pill rendering (strips control chars, caps length).
    public static func sanitizeNodeName(_ raw: String?) -> String {
        guard let raw else { return "Mac" }
        let scalars = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let trimmed = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Mac" }
        if trimmed.count <= 20 { return trimmed }
        return String(trimmed.prefix(19)) + "…"
    }
}

/// Strictly redacted, pure in-memory view model for the Plan A floating Edge feedback pill (`#8337`, `#8342`).
public struct EdgeJobFeedbackPillState: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case running
        case done
        case blocked
        case failed
    }

    public let kind: Kind
    public let nodeName: String
    public let capabilityId: String
    public let capabilityLabel: String
    public let activeCount: Int
    public let batchCount: Int
    public let startedAtMs: Int64
    public let durationMs: Int64?
    public let reasonTag: String?

    public init(
        kind: Kind,
        nodeName: String,
        capabilityId: String,
        capabilityLabel: String,
        activeCount: Int,
        batchCount: Int,
        startedAtMs: Int64,
        durationMs: Int64? = nil,
        reasonTag: String? = nil
    ) {
        self.kind = kind
        self.nodeName = nodeName
        self.capabilityId = capabilityId
        self.capabilityLabel = capabilityLabel
        self.activeCount = activeCount
        self.batchCount = batchCount
        self.startedAtMs = startedAtMs
        self.durationMs = durationMs
        self.reasonTag = reasonTag
    }

    /// Formats a clamped elapsed duration cleanly (`14ms`, `380ms`, `1.4s`).
    public static func formatDuration(ms: Int64) -> String {
        let clamped = max(0, ms)
        if clamped < 1_000 {
            return "\(clamped)ms"
        }
        let tenths = (clamped + 50) / 100
        let whole = tenths / 10
        let frac = tenths % 10
        return "\(whole).\(frac)s"
    }
}

/// Pure in-memory, deterministic state machine driving the Plan A floating Edge activity pill (`#8337`, `#8342`).
///
/// Invariants:
/// - **Zero disk persistence**: holds only volatile redacted metadata for the currently visible burst.
/// - **1.2s minimum running dwell**: ultra-fast jobs (`mobile.net.path` / `dns`) keep `.running` visible for at least
///   `minRunningDisplayMs` (1200ms) before transitioning to `.done`, preventing unreadable flicker.
/// - **Burst / concurrent merging (`×n`)**: overlapping or rapid sequential jobs merge smoothly into one pill without
///   re-animating layout or flashing between jobs.
/// - **Terminal linger**: `.done` holds for `doneLingerMs` (2000ms) then auto-dismisses; `.blocked` / `.failed` surfaces
///   immediately with severity precedence (`blocked > failed > done`) and holds for `alertLingerMs` (3500ms).
/// - **Clean isolation**: `reset()` immediately wipes all state on Mac switch, disable, lock, or runtime teardown.
public struct EdgeJobFeedbackTracker: Sendable, Equatable {
    public static let defaultMinRunningDisplayMs: Int64 = 1_200
    public static let defaultDoneLingerMs: Int64 = 2_000
    public static let defaultAlertLingerMs: Int64 = 3_500

    public let minRunningDisplayMs: Int64
    public let doneLingerMs: Int64
    public let alertLingerMs: Int64

    private enum WorstOutcome: Equatable, Sendable {
        case done(capabilityId: String, durationMs: Int64?)
        case failed(capabilityId: String, code: EdgeErrorCode?, durationMs: Int64?)
        case blocked(capabilityId: String, code: EdgeErrorCode?, durationMs: Int64?)

        var severity: Int {
            switch self {
            case .done: 1
            case .failed: 2
            case .blocked: 3
            }
        }
    }

    private static let recentFinishedCapacity = 128

    private var activeJobOrder: [String] = []
    private var activeCapabilities: [String: String] = [:]
    private var burstJobIds: Set<String> = []
    private var finishedJobIds: Set<String> = []
    private var recentFinishedOrder: [String] = []
    private var recentFinishedSet: Set<String> = []
    private var dismissedActiveJobIds: Set<String> = []
    private var burstNodeName: String = "Mac"
    private var burstStartedAtMs: Int64?
    private var runningPhaseStartedAtMs: Int64?
    private var runningCapabilityId: String = "edge"
    private var worstOutcome: WorstOutcome?
    private var completedCount: Int = 0
    private var pendingTerminalAtMs: Int64?
    private var dismissAtMs: Int64?

    public private(set) var pill: EdgeJobFeedbackPillState?

    public init(
        minRunningDisplayMs: Int64 = defaultMinRunningDisplayMs,
        doneLingerMs: Int64 = defaultDoneLingerMs,
        alertLingerMs: Int64 = defaultAlertLingerMs
    ) {
        self.minRunningDisplayMs = max(0, minRunningDisplayMs)
        self.doneLingerMs = max(0, doneLingerMs)
        self.alertLingerMs = max(0, alertLingerMs)
    }

    /// Next monotonic wall-clock deadline (`ms`) when `tick(nowMs:)` should be called, or `nil` when idle/steady.
    public var nextDeadlineMs: Int64? {
        if let pending = pendingTerminalAtMs { return pending }
        return dismissAtMs
    }

    /// Ingests a redacted lifecycle event from `EdgeRuntime`.
    @discardableResult
    public mutating func ingest(_ event: EdgeJobActivityEvent, nodeName: String?) -> EdgeJobFeedbackPillState? {
        let now = event.timestampMs
        // First advance any expired state before ingesting a new event so an already-faded burst doesn't inflate `batchCount`.
        if let deadline = nextDeadlineMs, now >= deadline {
            _ = tick(nowMs: now)
        }

        let safeNode = EdgeJobFeedbackTracker.resolvedNodeName(nodeName)
        let safeCap = EdgeJobActivityEvent.sanitizeCapabilityId(event.capabilityId)

        switch event.phase {
        case .started:
            // Out-of-order guard (#8367 ①): a late `.started` for a job that already reached any terminal phase
            // must NEVER resurrect `.running` (prevents stuck `activeCount = 1, nextDeadlineMs = nil`).
            if finishedJobIds.contains(event.jobId) || recentFinishedSet.contains(event.jobId) {
                return pill
            }
            dismissedActiveJobIds.remove(event.jobId)
            // Idempotent for duplicate `.started` on the same active jobId.
            if activeCapabilities[event.jobId] != nil {
                return pill
            }
            // If the visible pill is lingering on a terminal error/block (`.blocked`/`.failed`), start a fresh burst
            // so a new healthy job is never contaminated by the earlier block/failure outcome (#8367 ②).
            let shouldStartFresh = pill == nil || pill?.kind == .blocked || pill?.kind == .failed
            if shouldStartFresh {
                resetBurstFields()
                burstNodeName = safeNode
                burstStartedAtMs = now
                runningPhaseStartedAtMs = now
            } else {
                burstNodeName = safeNode
                if pill?.kind != .running || runningPhaseStartedAtMs == nil {
                    // Re-entering `.running` from `.done` linger seamlessly merges into the burst.
                    runningPhaseStartedAtMs = now
                }
            }
            pendingTerminalAtMs = nil
            dismissAtMs = nil
            activeJobOrder.append(event.jobId)
            activeCapabilities[event.jobId] = safeCap
            burstJobIds.insert(event.jobId)
            runningCapabilityId = safeCap
            publishRunningPill()
            return pill

        case .succeeded, .blocked, .failed:
            let wasDismissedWhileActive = dismissedActiveJobIds.remove(event.jobId) != nil
            if wasDismissedWhileActive && event.phase == .succeeded && activeCapabilities[event.jobId] == nil {
                rememberFinished(event.jobId)
                return pill
            }
            // Ignore duplicate terminal events for a job already finalized.
            if (finishedJobIds.contains(event.jobId) || recentFinishedSet.contains(event.jobId)) && activeCapabilities[event.jobId] == nil {
                return pill
            }
            let wasActive = activeCapabilities.removeValue(forKey: event.jobId) != nil
            if wasActive {
                activeJobOrder.removeAll { $0 == event.jobId }
            }

            if pill == nil {
                // Direct terminal event (e.g. pre-probe SSRF rejection without `.started`).
                resetBurstFields()
                burstNodeName = safeNode
                burstStartedAtMs = now
                runningPhaseStartedAtMs = nil
            } else {
                burstNodeName = safeNode
            }

            burstJobIds.insert(event.jobId)
            finishedJobIds.insert(event.jobId)
            rememberFinished(event.jobId)
            completedCount += 1

            let candidate: WorstOutcome
            switch event.phase {
            case .succeeded:
                candidate = .done(capabilityId: safeCap, durationMs: event.durationMs)
            case .failed:
                candidate = .failed(capabilityId: safeCap, code: event.reasonCode, durationMs: event.durationMs)
            case .blocked:
                candidate = .blocked(capabilityId: safeCap, code: event.reasonCode, durationMs: event.durationMs)
            default:
                candidate = .done(capabilityId: safeCap, durationMs: event.durationMs)
            }

            if let existing = worstOutcome {
                if candidate.severity >= existing.severity {
                    worstOutcome = candidate
                }
            } else {
                worstOutcome = candidate
            }

            if !activeJobOrder.isEmpty {
                // Other jobs are still actively executing in this burst: keep `.running` showing an active job's
                // capability without overwriting `worstOutcome`'s own attributed capability & duration.
                if let currentId = activeJobOrder.last, let currentCap = activeCapabilities[currentId] {
                    runningCapabilityId = currentCap
                }
                publishRunningPill()
                return pill
            }

            // All active jobs finished: determine whether to surface immediately or honor 1.2s minimum running floor.
            if let outcome = worstOutcome, outcome.severity >= 2 {
                // Security blocks / failures surface immediately with full 3.5s alert linger.
                pendingTerminalAtMs = nil
                publishTerminalPill(outcome: outcome, nowMs: now)
                return pill
            }

            // Successful completion: honor `minRunningDisplayMs` (1.2s) if we showed `.running` for < 1.2s.
            if let runStart = runningPhaseStartedAtMs, now < runStart + minRunningDisplayMs {
                pendingTerminalAtMs = runStart + minRunningDisplayMs
                dismissAtMs = nil
                publishRunningPill()
            } else {
                pendingTerminalAtMs = nil
                publishTerminalPill(outcome: worstOutcome ?? .done(capabilityId: safeCap, durationMs: event.durationMs), nowMs: now)
            }
            return pill

        case .canceled:
            if dismissedActiveJobIds.remove(event.jobId) != nil && activeCapabilities[event.jobId] == nil {
                rememberFinished(event.jobId)
                return pill
            }
            let wasActive = activeCapabilities.removeValue(forKey: event.jobId) != nil
            if wasActive {
                activeJobOrder.removeAll { $0 == event.jobId }
            }
            finishedJobIds.insert(event.jobId)
            rememberFinished(event.jobId)

            if !activeJobOrder.isEmpty {
                if let currentId = activeJobOrder.last, let currentCap = activeCapabilities[currentId] {
                    runningCapabilityId = currentCap
                }
                publishRunningPill()
                return pill
            }

            // If no job completed/failed/blocked in this burst, dismiss silently (no false green/red toast on cancel).
            if completedCount == 0 {
                resetBurstFields()
                pill = nil
                return nil
            }

            // Earlier jobs in this burst completed: transition cleanly to their outcome.
            if let outcome = worstOutcome, outcome.severity >= 2 {
                pendingTerminalAtMs = nil
                publishTerminalPill(outcome: outcome, nowMs: now)
            } else if let runStart = runningPhaseStartedAtMs, now < runStart + minRunningDisplayMs {
                pendingTerminalAtMs = runStart + minRunningDisplayMs
                dismissAtMs = nil
                publishRunningPill()
            } else {
                pendingTerminalAtMs = nil
                publishTerminalPill(outcome: worstOutcome ?? .done(capabilityId: safeCap, durationMs: nil), nowMs: now)
            }
            return pill
        }
    }

    /// Advances scheduled transitions (1.2s running floor -> terminal, or terminal linger -> dismiss).
    @discardableResult
    public mutating func tick(nowMs: Int64) -> EdgeJobFeedbackPillState? {
        if let pendingAt = pendingTerminalAtMs, nowMs >= pendingAt {
            pendingTerminalAtMs = nil
            if activeJobOrder.isEmpty {
                if let outcome = worstOutcome {
                    publishTerminalPill(outcome: outcome, nowMs: pendingAt)
                } else {
                    resetBurstFields()
                    pill = nil
                    return nil
                }
            }
        }
        if let dismissAt = dismissAtMs, nowMs >= dismissAt {
            resetBurstFields()
            pill = nil
            return nil
        }
        return pill
    }

    /// User manually tapped or swiped the pill away.
    public mutating func dismiss() {
        dismissedActiveJobIds.formUnion(activeJobOrder)
        resetBurstFields()
        pill = nil
    }

    /// Hard wipe on Mac switch, Edge disable, lock, or runtime teardown (prevents cross-node bleed).
    public mutating func reset() {
        dismissedActiveJobIds.removeAll()
        recentFinishedOrder.removeAll()
        recentFinishedSet.removeAll()
        resetBurstFields()
        pill = nil
    }

    private mutating func rememberFinished(_ jobId: String) {
        guard recentFinishedSet.insert(jobId).inserted else { return }
        recentFinishedOrder.append(jobId)
        if recentFinishedOrder.count > Self.recentFinishedCapacity {
            let evicted = recentFinishedOrder.removeFirst()
            recentFinishedSet.remove(evicted)
        }
    }

    private mutating func resetBurstFields() {
        activeJobOrder.removeAll()
        activeCapabilities.removeAll()
        burstJobIds.removeAll()
        finishedJobIds.removeAll()
        burstStartedAtMs = nil
        runningPhaseStartedAtMs = nil
        runningCapabilityId = "edge"
        worstOutcome = nil
        completedCount = 0
        pendingTerminalAtMs = nil
        dismissAtMs = nil
    }

    private mutating func publishRunningPill() {
        let count = max(1, burstJobIds.count)
        let capId = runningCapabilityId.isEmpty ? "edge" : runningCapabilityId
        pill = EdgeJobFeedbackPillState(
            kind: .running,
            nodeName: burstNodeName,
            capabilityId: capId,
            capabilityLabel: EdgeJobActivityEvent.shortCapabilityLabel(capId),
            activeCount: activeJobOrder.count,
            batchCount: count,
            startedAtMs: runningPhaseStartedAtMs ?? burstStartedAtMs ?? 0,
            durationMs: nil,
            reasonTag: nil
        )
    }

    private mutating func publishTerminalPill(outcome: WorstOutcome, nowMs: Int64) {
        let count = max(1, burstJobIds.count)
        switch outcome {
        case .done(let capId, let durationMs):
            pill = EdgeJobFeedbackPillState(
                kind: .done,
                nodeName: burstNodeName,
                capabilityId: capId,
                capabilityLabel: EdgeJobActivityEvent.shortCapabilityLabel(capId),
                activeCount: 0,
                batchCount: count,
                startedAtMs: burstStartedAtMs ?? nowMs,
                durationMs: durationMs,
                reasonTag: nil
            )
            dismissAtMs = nowMs + doneLingerMs

        case .failed(let capId, let code, let durationMs):
            pill = EdgeJobFeedbackPillState(
                kind: .failed,
                nodeName: burstNodeName,
                capabilityId: capId,
                capabilityLabel: EdgeJobActivityEvent.shortCapabilityLabel(capId),
                activeCount: 0,
                batchCount: count,
                startedAtMs: burstStartedAtMs ?? nowMs,
                durationMs: durationMs,
                reasonTag: EdgeJobActivityEvent.shortReasonTag(code)
            )
            dismissAtMs = nowMs + alertLingerMs

        case .blocked(let capId, let code, let durationMs):
            pill = EdgeJobFeedbackPillState(
                kind: .blocked,
                nodeName: burstNodeName,
                capabilityId: capId,
                capabilityLabel: EdgeJobActivityEvent.shortCapabilityLabel(capId),
                activeCount: 0,
                batchCount: count,
                startedAtMs: burstStartedAtMs ?? nowMs,
                durationMs: durationMs,
                reasonTag: EdgeJobActivityEvent.shortReasonTag(code) ?? "策略拦截"
            )
            dismissAtMs = nowMs + alertLingerMs
        }
    }

    private static func resolvedNodeName(_ raw: String?) -> String {
        EdgeJobActivityEvent.sanitizeNodeName(raw)
    }
}

/// Strictly redacted, pure in-memory audit row for `Settings › Edge Tools › Recent Activity` (Plan C, `#8394`).
///
/// Privacy invariants:
/// - Never conforms to `Codable` and is never persisted to disk, `UserDefaults`, Keychain, or logs.
/// - Never exposes raw `jobId`, URLs, query parameters, IP addresses, credentials, or response payloads.
/// - Capability identity, label, and title are strictly mapped from the 7-item `EdgeMobileCapabilities` allowlist.
/// - Reason tag is derived strictly from the fixed `EdgeErrorCode` enum.
public struct EdgeJobActivityRecord: Identifiable, Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case running
        case succeeded
        case blocked
        case failed
        case canceled
    }

    public let id: UInt64
    public let nodeName: String
    public let capabilityId: String
    public let capabilityLabel: String
    public let capabilityTitle: String
    public let status: Status
    public let durationMs: Int64?
    public let reasonCode: EdgeErrorCode?
    public let reasonTag: String?
    public let startedAtMs: Int64
    public let updatedAtMs: Int64

    public init(
        id: UInt64,
        nodeName: String,
        capabilityId: String,
        capabilityLabel: String,
        capabilityTitle: String,
        status: Status,
        durationMs: Int64? = nil,
        reasonCode: EdgeErrorCode? = nil,
        reasonTag: String? = nil,
        startedAtMs: Int64,
        updatedAtMs: Int64
    ) {
        self.id = id
        self.nodeName = nodeName
        self.capabilityId = capabilityId
        self.capabilityLabel = capabilityLabel
        self.capabilityTitle = capabilityTitle
        self.status = status
        self.durationMs = durationMs.map { max(0, min($0, 3_600_000)) }
        self.reasonCode = reasonCode
        self.reasonTag = reasonTag
        self.startedAtMs = startedAtMs
        self.updatedAtMs = updatedAtMs
    }
}

/// Pure in-memory bounded ring log keeping the most recent 30 redacted Edge tool invocations (Plan C, `#8394`).
///
/// Invariants:
/// - **Zero disk persistence**: volatile in-memory state only; wiped on Mac switch, disable, lock, background, or teardown.
/// - **Bounded capacity**: retains at most `maxRecords` (default 30) newest-first entries and a bounded `terminalJobIds` ring set.
/// - **In-place lifecycle updates**: `.started` inserts a `.running` row; its terminal event updates that row in place without duplicating.
/// - **Order & duplicate safety**: late `.started` or duplicate terminal events for finalized jobs are ignored, including after manual `clear()`.
/// - **Strict redaction**: strips raw `jobId`, clamps `durationMs` (never fabricating `0ms` when absent), and allowlists capability & error metadata.
public struct EdgeJobActivityLog: Sendable, Equatable {
    public static let defaultMaxRecords = 30
    private static let terminalJobCapacity = 256
    private static let activeJobCapacity = 256

    private struct ActiveJobMeta: Equatable, Sendable {
        let nodeName: String
        let capabilityId: String
        let capabilityLabel: String
        let capabilityTitle: String
        let startedAtMs: Int64
    }

    public let maxRecords: Int
    public private(set) var records: [EdgeJobActivityRecord] = []

    private var nextRecordId: UInt64 = 1
    /// Live in-flight jobs decoupled from the 30-row visible window so evicted running jobs still track completion & Clear suppression (#8425 ①).
    private var activeJobOrder: [String] = []
    private var activeJobMeta: [String: ActiveJobMeta] = [:]
    /// Mapping only for rows currently present inside `records`.
    private var visibleJobToRecordId: [String: UInt64] = [:]
    private var visibleRecordIdToJobId: [UInt64: String] = [:]
    private var terminalJobOrder: [String] = []
    private var terminalJobIds: Set<String> = []

    public init(maxRecords: Int = defaultMaxRecords) {
        self.maxRecords = max(1, maxRecords)
    }

    /// Ingests a redacted lifecycle event and returns the updated newest-first record list.
    @discardableResult
    public mutating func ingest(_ event: EdgeJobActivityEvent, nodeName: String?) -> [EdgeJobActivityRecord] {
        let safeNode = EdgeJobActivityEvent.sanitizeNodeName(nodeName)
        let safeCapId = EdgeJobActivityEvent.sanitizeCapabilityId(event.capabilityId)
        let safeCapLabel = EdgeJobActivityEvent.shortCapabilityLabel(event.capabilityId)
        let safeCapTitle = EdgeJobActivityEvent.capabilityTitle(event.capabilityId)
        let ts = max(0, event.timestampMs)

        switch event.phase {
        case .started:
            // Late `.started` for an already finalized/cleared job, or duplicate `.started` for an active job, is ignored.
            if terminalJobIds.contains(event.jobId) || activeJobMeta[event.jobId] != nil {
                return records
            }
            let meta = ActiveJobMeta(
                nodeName: safeNode,
                capabilityId: safeCapId,
                capabilityLabel: safeCapLabel,
                capabilityTitle: safeCapTitle,
                startedAtMs: ts
            )
            rememberActive(event.jobId, meta: meta)
            let recordId = allocateRecordId()
            let row = EdgeJobActivityRecord(
                id: recordId,
                nodeName: safeNode,
                capabilityId: safeCapId,
                capabilityLabel: safeCapLabel,
                capabilityTitle: safeCapTitle,
                status: .running,
                durationMs: nil,
                reasonCode: nil,
                reasonTag: nil,
                startedAtMs: ts,
                updatedAtMs: ts
            )
            records.insert(row, at: 0)
            visibleJobToRecordId[event.jobId] = recordId
            visibleRecordIdToJobId[recordId] = event.jobId
            trimToCapacity()
            return records

        case .succeeded, .blocked, .failed, .canceled:
            if terminalJobIds.contains(event.jobId) {
                return records
            }
            let trackedMeta = removeActive(event.jobId)
            let visibleId = visibleJobToRecordId.removeValue(forKey: event.jobId)
            if let visibleId {
                visibleRecordIdToJobId.removeValue(forKey: visibleId)
            }
            rememberTerminal(event.jobId)

            // Only allow startless terminal records for genuine pre-probe rejections (explicit flag, or direct
            // startless `.blocked` with `durationMs == nil` and a fixed `reasonCode`). Untracked normal completions
            // arriving after `reset()` (e.g., background->foreground late completion) are dropped (#8425 ②).
            let isDirectPreProbe = event.isPreProbeRejection
                || (event.phase == .blocked && event.durationMs == nil && event.reasonCode != nil)
            guard trackedMeta != nil || isDirectPreProbe else {
                return records
            }

            let status: EdgeJobActivityRecord.Status
            let reasonCode: EdgeErrorCode?
            let reasonTag: String?
            switch event.phase {
            case .succeeded:
                status = .succeeded
                reasonCode = nil
                reasonTag = nil
            case .blocked:
                status = .blocked
                reasonCode = event.reasonCode
                reasonTag = EdgeJobActivityEvent.shortReasonTag(event.reasonCode) ?? "策略拦截"
            case .failed:
                status = .failed
                reasonCode = event.reasonCode
                reasonTag = EdgeJobActivityEvent.shortReasonTag(event.reasonCode)
            case .canceled:
                status = .canceled
                reasonCode = nil
                reasonTag = nil
            case .started:
                return records
            }

            if let visibleId, let idx = records.firstIndex(where: { $0.id == visibleId }) {
                let prev = records[idx]
                let resolvedCapId = safeCapId == "edge" ? prev.capabilityId : safeCapId
                let resolvedCapLabel = safeCapId == "edge" ? prev.capabilityLabel : safeCapLabel
                let resolvedCapTitle = safeCapId == "edge" ? prev.capabilityTitle : safeCapTitle
                records[idx] = EdgeJobActivityRecord(
                    id: prev.id,
                    nodeName: prev.nodeName,
                    capabilityId: resolvedCapId,
                    capabilityLabel: resolvedCapLabel,
                    capabilityTitle: resolvedCapTitle,
                    status: status,
                    durationMs: event.durationMs,
                    reasonCode: reasonCode,
                    reasonTag: reasonTag,
                    startedAtMs: prev.startedAtMs,
                    updatedAtMs: max(prev.startedAtMs, ts)
                )
            } else {
                let recordId = allocateRecordId()
                let resolvedNode = trackedMeta?.nodeName ?? safeNode
                let resolvedCapId = (safeCapId == "edge" ? trackedMeta?.capabilityId : nil) ?? safeCapId
                let resolvedCapLabel = (safeCapId == "edge" ? trackedMeta?.capabilityLabel : nil) ?? safeCapLabel
                let resolvedCapTitle = (safeCapId == "edge" ? trackedMeta?.capabilityTitle : nil) ?? safeCapTitle
                let startedAt = trackedMeta?.startedAtMs ?? ts
                let row = EdgeJobActivityRecord(
                    id: recordId,
                    nodeName: resolvedNode,
                    capabilityId: resolvedCapId,
                    capabilityLabel: resolvedCapLabel,
                    capabilityTitle: resolvedCapTitle,
                    status: status,
                    durationMs: event.durationMs,
                    reasonCode: reasonCode,
                    reasonTag: reasonTag,
                    startedAtMs: startedAt,
                    updatedAtMs: max(startedAt, ts)
                )
                records.insert(row, at: 0)
                trimToCapacity()
            }
            return records
        }
    }

    /// Manual user Clear ("清空"): empties visible records immediately and suppresses resurrection of ALL
    /// already-finished and currently in-flight jobs (including active jobs evicted past the 30-row window),
    /// while allowing brand-new jobs and new pre-probe rejections afterwards.
    public mutating func clear() {
        for jobId in activeJobOrder {
            rememberTerminal(jobId)
        }
        records.removeAll()
        activeJobOrder.removeAll()
        activeJobMeta.removeAll()
        visibleJobToRecordId.removeAll()
        visibleRecordIdToJobId.removeAll()
    }

    /// Hard wipe on Mac switch, Edge disable, pairingEpoch change, lock, background, or runtime teardown.
    public mutating func reset() {
        records.removeAll()
        activeJobOrder.removeAll()
        activeJobMeta.removeAll()
        visibleJobToRecordId.removeAll()
        visibleRecordIdToJobId.removeAll()
        terminalJobOrder.removeAll()
        terminalJobIds.removeAll()
    }

    private mutating func allocateRecordId() -> UInt64 {
        let id = nextRecordId
        nextRecordId &+= 1
        if nextRecordId == 0 { nextRecordId = 1 }
        return id
    }

    private mutating func trimToCapacity() {
        while records.count > maxRecords {
            let evicted = records.removeLast()
            if let jobId = visibleRecordIdToJobId.removeValue(forKey: evicted.id) {
                visibleJobToRecordId.removeValue(forKey: jobId)
            }
        }
    }

    private mutating func rememberActive(_ jobId: String, meta: ActiveJobMeta) {
        activeJobMeta[jobId] = meta
        activeJobOrder.append(jobId)
        if activeJobOrder.count > Self.activeJobCapacity {
            let evicted = activeJobOrder.removeFirst()
            activeJobMeta.removeValue(forKey: evicted)
        }
    }

    private mutating func removeActive(_ jobId: String) -> ActiveJobMeta? {
        guard let meta = activeJobMeta.removeValue(forKey: jobId) else { return nil }
        activeJobOrder.removeAll { $0 == jobId }
        return meta
    }

    private mutating func rememberTerminal(_ jobId: String) {
        guard terminalJobIds.insert(jobId).inserted else { return }
        terminalJobOrder.append(jobId)
        if terminalJobOrder.count > Self.terminalJobCapacity {
            let evicted = terminalJobOrder.removeFirst()
            terminalJobIds.remove(evicted)
        }
    }
}

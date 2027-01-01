import Darwin
import Foundation

// MARK: - Sleep-Inclusive Monotonic Clock (Rev 5 §4.2)

/// Hardware sleep-inclusive, NTP-immune monotonic clock (`CLOCK_MONOTONIC_RAW`) in milliseconds.
/// Continues incrementing during system sleep and is unaffected by NTP/wall-clock steps (NEVER `ProcessInfo.systemUptime`).
public enum EdgeTunnelClock {
    public typealias BootMonoMsProvider = @Sendable () throws -> Int64

    /// Reads `CLOCK_MONOTONIC_RAW` in whole milliseconds. Throws if the clock syscall fails or returns 0.
    public static func bootMonoMs() throws -> Int64 {
        let ns = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        guard ns > 0 else {
            throw EdgeFailure(.edgeInternalError, localDetail: "CLOCK_MONOTONIC_RAW unavailable")
        }
        return Int64(ns / 1_000_000)
    }
}

// MARK: - Tunnel Constants (Rev 5 §1.5, §2.2, §4.2)

public enum EdgeTunnelConstants {
    public static let protocolVersion: UInt8 = 0x01
    public static let headerSize = 9
    public static let maxFramePayload = 32_768       // 32 KiB max DATA payload
    public static let maxWsMessageBytes = 65_536     // 64 KiB max WS message
    public static let initialWindowBytes = 65_536    // 64 KiB initial per-stream window
    public static let maxWindowBytes = 262_144       // 256 KiB tight window overflow cap
    public static let windowReplenishThreshold = 16_384 // >= 16 KiB batched WINDOW credit
    public static let maxConcurrentStreams = 16
    public static let maxNonTerminalTunnels = 2
    public static let approvalTimeoutMs: Int64 = 30_000
    public static let attachTimeoutMs: Int64 = 10_000
    public static let pingIntervalMs: Int64 = 10_000
    public static let pongDeadlineMs: Int64 = 25_000
    public static let openConnectTimeoutSec: TimeInterval = 10.0
    public static let minTtlSec = 60
    public static let maxTtlSec = 900
    public static let minIdleTimeoutSec = 30
    public static let maxIdleTimeoutSec = 600
    /// Hard maximum brief-background grace window on iOS when `beginBackgroundTask` succeeds (#8010 §2.1).
    public static let backgroundGraceMaxSec = 25
    public static let backgroundGraceMaxMs: Int64 = 25_000
}

// MARK: - Control-Plane Wire Types (Non-Secret SSE & Phone-Only Routes, Rev 5 §1.2 & §3.2)

public enum EdgeTunnelState: String, Codable, Sendable, Equatable, Hashable {
    case pendingApproval = "pending_approval"
    case accepted
    case opening
    case active
    case closing
    case closed

    public var isTerminal: Bool { self == .closed }
}

/// Physical LAN transport kind anchoring a jump tunnel's `allowedSubnet` (`#8485`, `#8533`).
public enum EdgeTunnelLanKind: String, Codable, Sendable, Equatable, Hashable {
    case none
    case wifi
    case hotspot
}

/// Authorized outbound egress scope for a reverse jump-host tunnel (`#8076`).
/// Defaults strictly to `.lanOnly` for 100% backward compatibility with `v1.8.8`.
public enum EdgeTunnelEgressMode: String, Codable, Sendable, Equatable, Hashable {
    case lanOnly = "lan_only"
    case publicOnly = "public_only"
    case lanAndPublic = "lan_and_public"

    public var allowsPublic: Bool { self != .lanOnly }
    public var allowsLan: Bool { self != .publicOnly }

    /// Human-readable unlocked in-app scope summary (NEVER used on Lock Screen Live Activity).
    public func displayScope(allowedSubnet: String?) -> String {
        switch self {
        case .lanOnly:
            return allowedSubnet ?? "LAN"
        case .publicOnly:
            return "仅公网出口"
        case .lanAndPublic:
            if let subnet = allowedSubnet, !subnet.isEmpty {
                return "\(subnet) + 公网"
            }
            return "局域网 + 公网"
        }
    }
}

/// Non-secret SSE `tunnel_open_requested` payload. NEVER contains `attachToken` (§1.2).
public struct EdgeTunnelOpenRequest: Codable, Sendable, Equatable, Identifiable {
    public var id: String { tunnelId }
    public let tunnelId: String
    public let deviceId: String?
    public let pairingEpoch: String
    public let networkEpoch: String?
    public let requesterName: String
    public let requesterLabel: String
    public let ttlSec: Int
    public let idleTimeoutSec: Int
    public let expiresAt: Int64
    public let dnsServer: String?

    public init(
        tunnelId: String,
        deviceId: String? = nil,
        pairingEpoch: String,
        networkEpoch: String? = nil,
        requesterName: String,
        requesterLabel: String,
        ttlSec: Int,
        idleTimeoutSec: Int,
        expiresAt: Int64,
        dnsServer: String? = nil
    ) {
        self.tunnelId = tunnelId
        self.deviceId = deviceId
        self.pairingEpoch = pairingEpoch
        self.networkEpoch = networkEpoch
        self.requesterName = requesterName
        self.requesterLabel = requesterLabel
        self.ttlSec = ttlSec
        self.idleTimeoutSec = idleTimeoutSec
        self.expiresAt = expiresAt
        self.dnsServer = dnsServer
    }
    public var hasValidDurations: Bool {
        ttlSec >= EdgeTunnelConstants.minTtlSec
            && ttlSec <= EdgeTunnelConstants.maxTtlSec
            && idleTimeoutSec >= EdgeTunnelConstants.minIdleTimeoutSec
            && idleTimeoutSec <= EdgeTunnelConstants.maxIdleTimeoutSec
            && idleTimeoutSec <= ttlSec
    }
}

/// Non-secret tunnel close/cancel SSE event payload.
public struct EdgeTunnelRemoteCloseEvent: Codable, Sendable, Equatable {
    public let tunnelId: String
    public let deviceId: String?
    public let pairingEpoch: String?
    public let reason: String?

    public init(tunnelId: String, deviceId: String? = nil, pairingEpoch: String? = nil, reason: String? = nil) {
        self.tunnelId = tunnelId
        self.deviceId = deviceId
        self.pairingEpoch = pairingEpoch
        self.reason = reason
    }
}

/// `POST /edge/tunnels/:id/accept` request body (§3.2, `#8076`).
public struct EdgeTunnelAcceptBody: Encodable, Sendable, Equatable {
    public let decision: String // "approve" | "deny"
    public let errorCode: String?
    public let pairingEpoch: String
    public let networkEpoch: String?
    public let allowedSubnet: String?
    public let egressMode: String?

    public init(
        decision: String,
        errorCode: String? = nil,
        pairingEpoch: String,
        networkEpoch: String? = nil,
        allowedSubnet: String? = nil,
        egressMode: String? = nil
    ) {
        self.decision = decision
        self.errorCode = errorCode
        self.pairingEpoch = pairingEpoch
        self.networkEpoch = networkEpoch
        self.allowedSubnet = allowedSubnet
        self.egressMode = egressMode
    }
}

/// `POST /edge/tunnels/:id/accept` response body (§3.2, `#8076`).
/// `attachToken` exists strictly in memory and is NEVER persisted, logged, or surfaced in UI/summaries.
public struct EdgeTunnelAcceptReply: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let tunnelId: String
    public let attachToken: String?
    public let wsPath: String?
    public let expiresAt: Int64?
    public let idleTimeoutSec: Int?
    public let egressMode: String?

    public init(
        ok: Bool,
        tunnelId: String,
        attachToken: String? = nil,
        wsPath: String? = nil,
        expiresAt: Int64? = nil,
        idleTimeoutSec: Int? = nil,
        egressMode: String? = nil
    ) {
        self.ok = ok
        self.tunnelId = tunnelId
        self.attachToken = attachToken
        self.wsPath = wsPath
        self.expiresAt = expiresAt
        self.idleTimeoutSec = idleTimeoutSec
        self.egressMode = egressMode
    }
}

/// `POST /edge/tunnels/:id/close` request body (§3.2).
public struct EdgeTunnelCloseBody: Encodable, Sendable, Equatable {
    public let reason: String?
    public let pairingEpoch: String?
    public let networkEpoch: String?

    public init(reason: String? = nil, pairingEpoch: String? = nil, networkEpoch: String? = nil) {
        self.reason = reason
        self.pairingEpoch = pairingEpoch
        self.networkEpoch = networkEpoch
    }
}

public struct EdgeTunnelCloseReply: Decodable, Sendable, Equatable {
    public let ok: Bool
    public init(ok: Bool = true) { self.ok = ok }
}

/// Strictly non-secret active/non-terminal tunnel summary for UI & state snapshots (§1.2, `#8076`).
public struct EdgeTunnelSummary: Sendable, Equatable, Identifiable {
    public var id: String { tunnelId }
    public let tunnelId: String
    public let state: EdgeTunnelState
    public let requesterName: String
    public let requesterLabel: String
    public let allowedSubnet: String?
    public let egressMode: EdgeTunnelEgressMode
    public let lanKind: EdgeTunnelLanKind
    public let pairingEpoch: String
    public let networkEpoch: String
    public let ttlSec: Int
    public let idleTimeoutSec: Int
    public let expiresAtWallMs: Int64
    public let activeStreams: Int
    public let bytesIn: Int64
    public let bytesOut: Int64
    public let dnsServer: String?

    public init(
        tunnelId: String,
        state: EdgeTunnelState,
        requesterName: String,
        requesterLabel: String,
        allowedSubnet: String?,
        egressMode: EdgeTunnelEgressMode = .lanOnly,
        lanKind: EdgeTunnelLanKind? = nil,
        pairingEpoch: String,
        networkEpoch: String,
        ttlSec: Int,
        idleTimeoutSec: Int,
        expiresAtWallMs: Int64,
        activeStreams: Int,
        bytesIn: Int64,
        bytesOut: Int64,
        dnsServer: String? = nil
    ) {
        self.tunnelId = tunnelId
        self.state = state
        self.requesterName = requesterName
        self.requesterLabel = requesterLabel
        self.allowedSubnet = allowedSubnet
        self.egressMode = egressMode
        self.lanKind = lanKind ?? (egressMode == .publicOnly ? .none : .wifi)
        self.pairingEpoch = pairingEpoch
        self.networkEpoch = networkEpoch
        self.ttlSec = ttlSec
        self.idleTimeoutSec = idleTimeoutSec
        self.expiresAtWallMs = expiresAtWallMs
        self.activeStreams = activeStreams
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.dnsServer = dnsServer
    }
}

/// Strictly in-memory snapshot emitted to `@MainActor EdgeCoordinator`.
public struct EdgeTunnelSnapshot: Sendable, Equatable {
    public let pendingRequests: [EdgeTunnelOpenRequest]
    public let pendingModes: [String: EdgeTunnelEgressMode]
    public let pendingLanKinds: [String: EdgeTunnelLanKind]
    public let activeTunnels: [EdgeTunnelSummary]
    public let lastCloseReason: String?
    public let lastClosedTunnelId: String?
    public let closeEventSeq: Int
    public let inBackgroundGrace: Bool
    public let graceEndsAtWallMs: Int64?
    public let allowPublicEgress: Bool
    public let publicEgressEpoch: Int

    public init(
        pendingRequests: [EdgeTunnelOpenRequest] = [],
        pendingModes: [String: EdgeTunnelEgressMode] = [:],
        pendingLanKinds: [String: EdgeTunnelLanKind] = [:],
        activeTunnels: [EdgeTunnelSummary] = [],
        lastCloseReason: String? = nil,
        lastClosedTunnelId: String? = nil,
        closeEventSeq: Int = 0,
        inBackgroundGrace: Bool = false,
        graceEndsAtWallMs: Int64? = nil,
        allowPublicEgress: Bool = false,
        publicEgressEpoch: Int = 0
    ) {
        self.pendingRequests = pendingRequests
        self.pendingModes = pendingModes
        self.pendingLanKinds = pendingLanKinds
        self.activeTunnels = activeTunnels
        self.lastCloseReason = lastCloseReason
        self.lastClosedTunnelId = lastClosedTunnelId
        self.closeEventSeq = closeEventSeq
        self.inBackgroundGrace = inBackgroundGrace
        self.graceEndsAtWallMs = graceEndsAtWallMs
        self.allowPublicEgress = allowPublicEgress
        self.publicEgressEpoch = publicEgressEpoch
    }
}

/// Maps non-silent tunnel rejection reasons to clear user-facing notices surfaced outside the approval sheet
/// (`RootView` + `EdgeSettingsView`) so rejections after `.accepted` dismiss are never swallowed (`#8084`, `#8093`, `#8104`).
public enum EdgeTunnelCloseNotice {
    public static func message(forCloseReason reason: String?) -> String? {
        switch reason {
        case "public_egress_rejected":
            return "公网/蜂窝跳板出口未获授权：Mac 端拒绝了本次请求，可能是 Mac 端版本较旧尚未支持公网出口，或请求参数未通过校验。"
        case "egress_unsupported":
            return "公网/蜂窝跳板出口未获授权：Mac 端未确认公网出口能力（可能版本较旧），已安全终止。"
        case "egress_mode_mismatch", "invalid_egress_mode":
            return "公网/蜂窝跳板出口未获授权：Mac 端返回的出口范围与本次确认不一致，已安全终止。"
        default:
            return nil
        }
    }
}

/// Pure, testable tracker preserving unacknowledged out-of-sheet rejection notices across unrelated subsequent
/// approval taps (e.g. A fails while B's sheet covers root -> user approves B -> returns to root -> A's notice
/// remains visible until explicitly dismissed via "知道了", `#8110`).
public struct EdgeTunnelNoticeTracker: Sendable, Equatable {
    public private(set) var tunnelNotice: String?
    public private(set) var tunnelNoticeTunnelId: String?
    public private(set) var lastCloseEventSeq: Int = 0
    private var dismissedTunnelIds: Set<String> = []
    private var dismissedTunnelOrder: [String] = []

    public init() {}

    public mutating func applySnapshot(_ snapshot: EdgeTunnelSnapshot) {
        guard snapshot.closeEventSeq != lastCloseEventSeq else { return }
        lastCloseEventSeq = snapshot.closeEventSeq
        // Do not resurface a notice the user already dismissed for this same tunnelId (reverse order: fallback -> dismiss -> late close snapshot, #8116/#8120)
        if let tid = snapshot.lastClosedTunnelId, dismissedTunnelIds.contains(tid) {
            return
        }
        if let msg = EdgeTunnelCloseNotice.message(forCloseReason: snapshot.lastCloseReason) {
            tunnelNotice = msg
            tunnelNoticeTunnelId = snapshot.lastClosedTunnelId
        }
    }

    /// Clears an existing notice ONLY if it belonged to the SAME `tunnelId` being retried;
    /// approving an unrelated tunnel B NEVER wipes A's unacknowledged notice (`#8110`).
    public mutating func willApprove(tunnelId: String) {
        if dismissedTunnelIds.remove(tunnelId) != nil {
            dismissedTunnelOrder.removeAll { $0 == tunnelId }
        }
        if let existingId = tunnelNoticeTunnelId, existingId == tunnelId {
            tunnelNotice = nil
            tunnelNoticeTunnelId = nil
        }
    }

    /// Fallback notice when `approve` fails after the sheet dismissed and no newer notice was recorded (`#8114`):
    /// - Never resurfaces a notice the user already acknowledged via `dismiss()` for this same `tunnelId`.
    /// - Only reads `snapshot.lastCloseReason` when `snapshot.lastClosedTunnelId == tunnelId` (never attributes A's
    ///   previous close reason to B when B's failure arrives ahead of B's close snapshot).
    public mutating func recordApproveFailureFallback(
        tunnelId: String,
        snapshot: EdgeTunnelSnapshot,
        errorMessage: String
    ) {
        guard !dismissedTunnelIds.contains(tunnelId) else { return }
        guard tunnelNotice == nil else { return }
        if snapshot.lastClosedTunnelId == tunnelId,
           let matchedReasonMsg = EdgeTunnelCloseNotice.message(forCloseReason: snapshot.lastCloseReason) {
            tunnelNotice = matchedReasonMsg
        } else if errorMessage.hasPrefix("公网/蜂窝跳板出口未获授权") || errorMessage.hasPrefix("跳板隧道未获授权") {
            tunnelNotice = errorMessage
        } else {
            tunnelNotice = "跳板隧道未获授权：\(errorMessage)"
        }
        tunnelNoticeTunnelId = tunnelId
    }

    public mutating func dismiss() {
        if let tid = tunnelNoticeTunnelId {
            if dismissedTunnelIds.insert(tid).inserted {
                dismissedTunnelOrder.append(tid)
                while dismissedTunnelOrder.count > 64 {
                    let oldest = dismissedTunnelOrder.removeFirst()
                    dismissedTunnelIds.remove(oldest)
                }
            }
        }
        tunnelNotice = nil
        tunnelNoticeTunnelId = nil
    }

    public mutating func reset() {
        tunnelNotice = nil
        tunnelNoticeTunnelId = nil
        lastCloseEventSeq = 0
        dismissedTunnelIds.removeAll()
        dismissedTunnelOrder.removeAll()
    }
}

/// Pure, testable idle-timer hold controller for `UIApplication.shared.isIdleTimerDisabled` (#8010 §2.2).
/// Transitions only on state change and unconditionally restores `false` when active tunnels empty,
/// app leaves foreground, or coordinator tears down.
public struct EdgeTunnelIdleTimerController {
    public private(set) var isHeld: Bool = false
    private let setDisabled: (Bool) -> Void

    public init(setDisabled: @escaping (Bool) -> Void) {
        self.setDisabled = setDisabled
    }

    public mutating func reconcile(keepScreenAwake: Bool, isForeground: Bool, hasActiveTunnels: Bool) {
        let shouldHold = keepScreenAwake && isForeground && hasActiveTunnels
        guard shouldHold != isHeld else { return }
        isHeld = shouldHold
        setDisabled(shouldHold)
    }

    public mutating func release() {
        guard isHeld else { return }
        isHeld = false
        setDisabled(false)
    }
}

/// Non-blocking bounded wait helper that returns promptly at `timeoutSeconds` even when `operation` ignores
/// cooperative Swift cancellation (unlike `withTaskGroup`, which always awaits every child task, #8029 ②).
public enum EdgeTunnelBoundedWait {
    public static func runWithTimeout(
        timeoutSeconds: Double,
        operation: @escaping @Sendable () async -> Void
    ) async {
        let clamped = max(0.01, timeoutSeconds)
        let shot = SingleShotContinuation<Void>()
        let opTask = Task {
            await operation()
            shot.finish(.success(()))
        }
        let timerQueue = DispatchQueue(label: "com.agentswitch.edge.tunnel.bounded.wait")
        timerQueue.asyncAfter(deadline: .now() + clamped) {
            if shot.finish(.success(())) {
                opTask.cancel()
            }
        }
        _ = try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                shot.install(cont)
                if Task.isCancelled {
                    if shot.finish(.success(())) {
                        opTask.cancel()
                    }
                }
            }
        } onCancel: {
            if shot.finish(.success(())) {
                opTask.cancel()
            }
        }
    }
}

/// One-shot guarded background-task release helper guaranteeing the OS handle is released promptly and strictly ONCE (#8029 ②).
public final class EdgeTunnelOneShotRelease<Handle: Equatable & Sendable>: @unchecked Sendable {
    private let box: LockedBox<Handle?>
    private let invalid: Handle
    private let releaseFn: @Sendable (Handle) -> Void

    public init(handle: Handle, invalid: Handle, release: @escaping @Sendable (Handle) -> Void) {
        self.box = LockedBox(handle == invalid ? nil : handle)
        self.invalid = invalid
        self.releaseFn = release
    }

    @discardableResult
    public func releaseOnce() -> Bool {
        let toRelease: Handle? = box.withLock { current in
            guard let h = current, h != invalid else { return nil }
            current = nil
            return h
        }
        guard let toRelease else { return false }
        releaseFn(toRelease)
        return true
    }
}

/// Pure, testable monotonic-generation coordinator for Live Activity sync/end ordering (#8030 J2, #8031):
/// - A late `sync(gen)` arriving after a newer `endAll(gen2 > gen)` NEVER creates/updates a zombie card (and immediately
///   ends any card that `request()` just returned if superseded mid-flight).
/// - A stale `endAll(gen)` running after a newer `sync(gen3 > gen)` NEVER tears down the new round's card.
public final class EdgeTunnelLiveActivityEpochGate: @unchecked Sendable {
    private struct State {
        var generation: UInt64 = 0
        var desiredActive: Bool = false
        var activeActivityId: String?
        var activeActivityGen: UInt64 = 0
        var lastSyncGen: UInt64 = 0
        /// Activity IDs for which `.end(..., dismissalPolicy: .immediate)` has already been invoked (#8053).
        /// Once ending, an ActivityKit instance can never be un-ended, so `sync` MUST NOT reuse it even if
        /// ActivityKit still lists it as `.active` until `.end()` resolves.
        var endingActivityIds: Set<String> = []
    }
    private let box = LockedBox(State())

    public init() {}

    /// Synchronously reserves the next generation for an active sync (call BEFORE spawning async Task).
    public func beginSync() -> UInt64 {
        box.withLock { s in
            s.generation &+= 1
            s.desiredActive = true
            s.lastSyncGen = s.generation
            return s.generation
        }
    }

    /// Synchronously reserves the next generation for teardown (call BEFORE spawning async Task).
    public func beginEndAll() -> UInt64 {
        box.withLock { s in
            s.generation &+= 1
            s.desiredActive = false
            s.activeActivityId = nil
            s.activeActivityGen = 0
            return s.generation
        }
    }

    public func isCurrentSync(_ gen: UInt64) -> Bool {
        box.withLock { $0.generation == gen && $0.desiredActive }
    }

    /// Valid as long as teardown is still desired and NO newer `beginSync()` occurred after `gen` (#8044):
    /// a second consecutive `beginEndAll()` (e.g. empty snapshot emitted mid-revoke) MUST NOT short-circuit
    /// the original teardown holding `UIBackgroundTaskIdentifier`.
    public func isCurrentEnd(_ gen: UInt64) -> Bool {
        box.withLock { !$0.desiredActive && gen >= $0.lastSyncGen }
    }

    /// Records the activity ID owned by `gen` if still current; returns `false` if superseded (caller MUST end it `.immediate`).
    @discardableResult
    public func registerStartedActivity(id: String, for gen: UInt64) -> Bool {
        box.withLock { s in
            guard s.generation == gen && s.desiredActive else { return false }
            s.activeActivityId = id
            s.activeActivityGen = gen
            return true
        }
    }

    /// Returns true if `endAll(gen)` is allowed to end `activityId` without clobbering a newer round's activity.
    public func shouldEnd(activityId: String, forEndGen gen: UInt64) -> Bool {
        box.withLock { s in
            guard !s.desiredActive, gen >= s.lastSyncGen else { return false }
            if let activeId = s.activeActivityId, s.activeActivityGen > gen, activeId == activityId {
                return false
            }
            return true
        }
    }

    /// Atomically checks `shouldEnd` and marks `activityId` as permanently ending so concurrent `sync` rounds
    /// NEVER reuse an activity whose `.end()` is already in flight (#8053).
    /// Idempotent across consecutive `endAll` calls so a caller holding `bgTask` still waits for dismissal (#8044).
    public func beginEnding(activityId: String, forEndGen gen: UInt64) -> Bool {
        box.withLock { s in
            guard !s.desiredActive, gen >= s.lastSyncGen else { return false }
            if let activeId = s.activeActivityId, s.activeActivityGen > gen, activeId == activityId {
                return false
            }
            if s.endingActivityIds.count >= 64 {
                s.endingActivityIds.removeAll(keepingCapacity: true)
            }
            s.endingActivityIds.insert(activityId)
            return true
        }
    }

    /// Marks `activityId` as ending before a non-`endAll` `.end()` call (duplicate cleanup or superseded sync).
    public func markEnding(activityId: String) {
        box.withLock { s in
            if s.endingActivityIds.count >= 64 {
                s.endingActivityIds.removeAll(keepingCapacity: true)
            }
            s.endingActivityIds.insert(activityId)
        }
    }

    /// Returns true if `.end()` has already been started on `activityId` (must never be reused by `sync`, #8053).
    public func isEnding(activityId: String) -> Bool {
        box.withLock { $0.endingActivityIds.contains(activityId) }
    }

    /// Returns true if a superseded `sync(gen)` MUST end `activityId` `.immediate` after an `await` (e.g. `update`/`request`):
    /// - True when a newer teardown (`!desiredActive`) superseded `gen` (kills zombie card).
    /// - True when a newer `sync` already owns a DIFFERENT activity ID (cleans duplicate).
    /// - False when a newer `sync` is active and reusing or about to reuse `activityId` (never kills live card).
    public func shouldEndAfterSupersededSync(activityId: String, forSyncGen gen: UInt64) -> Bool {
        box.withLock { s in
            guard s.generation > gen else { return false }
            if !s.desiredActive { return true }
            if let newerId = s.activeActivityId, s.activeActivityGen > gen, newerId != activityId {
                return true
            }
            return false
        }
    }
}

// MARK: - 9-Byte Binary Multiplex Framing Protocol (Rev 5 §2.2)

public enum EdgeTunnelMuxFrameType: UInt8, Sendable, Equatable {
    case open = 0x01
    case openOk = 0x02
    case openErr = 0x03
    case data = 0x04
    case window = 0x05
    case fin = 0x06
    case ping = 0x07
    case pong = 0x08
    case rst = 0x09
}

public enum EdgeTunnelRstReason: UInt8, Sendable, Equatable {
    case eof = 0x00
    case reset = 0x01
    case idleTimeout = 0x02
    case aclDenied = 0x03
    case tunnelClosing = 0x04
    case protocolError = 0x05
}

public enum EdgeTunnelOpenErrCode: String, Codable, Sendable, Equatable, Error {
    case aclDenied = "acl_denied"
    case wifiUnavailable = "wifi_unavailable"
    case vpnLockdown = "vpn_lockdown"
    case dnsFailed = "dns_failed"
    case refused = "refused"
    case timeout = "timeout"
    case unreachable = "unreachable"
    case permDenied = "perm_denied"
    case limitExceeded = "limit_exceeded"
    case `internal` = "internal"
}

public struct EdgeTunnelOpenPayload: Codable, Sendable, Equatable {
    public let host: String
    public let port: Int
    public let hostType: String // "ipv4" | "ipv6" | "domain"

    public init(host: String, port: Int, hostType: String) {
        self.host = host
        self.port = port
        self.hostType = hostType
    }
}

public struct EdgeTunnelOpenOkPayload: Codable, Sendable, Equatable {
    public let connectedIp: String
    public let connectedPort: Int

    public init(connectedIp: String, connectedPort: Int) {
        self.connectedIp = connectedIp
        self.connectedPort = connectedPort
    }
}

public struct EdgeTunnelOpenErrPayload: Codable, Sendable, Equatable {
    public let code: EdgeTunnelOpenErrCode

    public init(code: EdgeTunnelOpenErrCode) {
        self.code = code
    }
}

public enum EdgeTunnelMuxCodecError: Error, Equatable, Sendable {
    case tooShort
    case oversizedMessage
    case unknownVersion(UInt8)
    case unknownType(UInt8)
    case payloadLengthMismatch
    case payloadTooLarge
    case invalidControlPayload
}

public struct EdgeTunnelMuxFrame: Sendable, Equatable {
    public let version: UInt8
    public let type: EdgeTunnelMuxFrameType
    public let streamId: UInt32
    public let payload: Data

    public init(
        version: UInt8 = EdgeTunnelConstants.protocolVersion,
        type: EdgeTunnelMuxFrameType,
        streamId: UInt32,
        payload: Data = Data()
    ) {
        self.version = version
        self.type = type
        self.streamId = streamId
        self.payload = payload
    }

    public func encode() throws -> Data {
        let len = payload.count
        guard len <= 0xFFFFFF, EdgeTunnelConstants.headerSize + len <= EdgeTunnelConstants.maxWsMessageBytes else {
            throw EdgeTunnelMuxCodecError.payloadTooLarge
        }
        if type == .data && len > EdgeTunnelConstants.maxFramePayload {
            throw EdgeTunnelMuxCodecError.payloadTooLarge
        }
        var out = Data(capacity: EdgeTunnelConstants.headerSize + len)
        out.append(version)
        out.append(type.rawValue)
        out.append(UInt8((streamId >> 24) & 0xFF))
        out.append(UInt8((streamId >> 16) & 0xFF))
        out.append(UInt8((streamId >> 8) & 0xFF))
        out.append(UInt8(streamId & 0xFF))
        out.append(UInt8((len >> 16) & 0xFF))
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        out.append(payload)
        return out
    }

    public static func decode(_ data: Data) throws -> EdgeTunnelMuxFrame {
        guard data.count <= EdgeTunnelConstants.maxWsMessageBytes else {
            throw EdgeTunnelMuxCodecError.oversizedMessage
        }
        guard data.count >= EdgeTunnelConstants.headerSize else {
            throw EdgeTunnelMuxCodecError.tooShort
        }
        let bytes = [UInt8](data)
        let ver = bytes[0]
        guard ver == EdgeTunnelConstants.protocolVersion else {
            throw EdgeTunnelMuxCodecError.unknownVersion(ver)
        }
        guard let type = EdgeTunnelMuxFrameType(rawValue: bytes[1]) else {
            throw EdgeTunnelMuxCodecError.unknownType(bytes[1])
        }
        let streamId: UInt32 = (UInt32(bytes[2]) << 24)
            | (UInt32(bytes[3]) << 16)
            | (UInt32(bytes[4]) << 8)
            | UInt32(bytes[5])
        let payloadLen: Int = (Int(bytes[6]) << 16)
            | (Int(bytes[7]) << 8)
            | Int(bytes[8])
        guard data.count == EdgeTunnelConstants.headerSize + payloadLen else {
            throw EdgeTunnelMuxCodecError.payloadLengthMismatch
        }
        let payload = payloadLen > 0 ? Data(bytes[EdgeTunnelConstants.headerSize..<(EdgeTunnelConstants.headerSize + payloadLen)]) : Data()
        return EdgeTunnelMuxFrame(version: ver, type: type, streamId: streamId, payload: payload)
    }

    // Convenience builders & parsers
    public static func openOk(streamId: UInt32, ip: String, port: Int) throws -> EdgeTunnelMuxFrame {
        let json = try JSONEncoder().encode(EdgeTunnelOpenOkPayload(connectedIp: ip, connectedPort: port))
        return EdgeTunnelMuxFrame(type: .openOk, streamId: streamId, payload: json)
    }

    public static func openErr(streamId: UInt32, code: EdgeTunnelOpenErrCode) throws -> EdgeTunnelMuxFrame {
        let json = try JSONEncoder().encode(EdgeTunnelOpenErrPayload(code: code))
        return EdgeTunnelMuxFrame(type: .openErr, streamId: streamId, payload: json)
    }

    public static func data(streamId: UInt32, bytes: Data) -> EdgeTunnelMuxFrame {
        EdgeTunnelMuxFrame(type: .data, streamId: streamId, payload: bytes)
    }

    public static func window(streamId: UInt32, delta: UInt32) -> EdgeTunnelMuxFrame {
        var d = Data(capacity: 4)
        d.append(UInt8((delta >> 24) & 0xFF))
        d.append(UInt8((delta >> 16) & 0xFF))
        d.append(UInt8((delta >> 8) & 0xFF))
        d.append(UInt8(delta & 0xFF))
        return EdgeTunnelMuxFrame(type: .window, streamId: streamId, payload: d)
    }

    public static func fin(streamId: UInt32) -> EdgeTunnelMuxFrame {
        EdgeTunnelMuxFrame(type: .fin, streamId: streamId)
    }

    public static func ping(nonce: UInt64) -> EdgeTunnelMuxFrame {
        var d = Data(capacity: 8)
        for shift in stride(from: 56, through: 0, by: -8) {
            d.append(UInt8((nonce >> shift) & 0xFF))
        }
        return EdgeTunnelMuxFrame(type: .ping, streamId: 0, payload: d)
    }

    public static func pong(nonce: UInt64) -> EdgeTunnelMuxFrame {
        var d = Data(capacity: 8)
        for shift in stride(from: 56, through: 0, by: -8) {
            d.append(UInt8((nonce >> shift) & 0xFF))
        }
        return EdgeTunnelMuxFrame(type: .pong, streamId: 0, payload: d)
    }

    public static func rst(streamId: UInt32, reason: EdgeTunnelRstReason) -> EdgeTunnelMuxFrame {
        EdgeTunnelMuxFrame(type: .rst, streamId: streamId, payload: Data([reason.rawValue]))
    }

    public func decodeWindowDelta() -> UInt32? {
        guard type == .window, payload.count == 4 else { return nil }
        let b = [UInt8](payload)
        return (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
    }

    public func decodeNonce() -> UInt64? {
        guard (type == .ping || type == .pong), streamId == 0, payload.count == 8 else { return nil }
        let b = [UInt8](payload)
        var out: UInt64 = 0
        for byte in b {
            out = (out << 8) | UInt64(byte)
        }
        return out
    }

    public func decodeRstReason() -> EdgeTunnelRstReason? {
        guard type == .rst, payload.count == 1 else { return nil }
        return EdgeTunnelRstReason(rawValue: payload[payload.startIndex])
    }
}

// MARK: - Phone-Side Independent Hard ACL & DNS Rebinding Defense (Rev 5 §1.5)

/// Injectable RFC 1035 DNS resolver (queries A and AAAA strictly against `serverIp` over physical Wi-Fi).
/// NEVER uses system `getaddrinfo()` for `lan_only`.
public typealias EdgeTunnelDNSResolver = @Sendable (_ hostname: String, _ serverIp: String) async throws -> [EdgeResolvedAddress]

/// Injectable system DNS resolver used ONLY for `public_only` (and `lan_and_public` fallback when no Wi-Fi DNS
/// server is configured), with mandatory full-set ACL verification on every resolved IP (`#8076`, `#8083 #3`).
public typealias EdgeTunnelSystemDNSResolver = @Sendable (_ hostname: String) async throws -> [EdgeResolvedAddress]

public struct EdgeTunnelDialTarget: Sendable, Equatable {
    public let pinnedIp: String
    public let family: Int
    public let port: Int
    public let isTestLoopback: Bool
    public let requireWifi: Bool
    public let isPublicTarget: Bool
    public let dialBinding: EdgeFieldDialBinding

    public init(
        pinnedIp: String,
        family: Int,
        port: Int,
        isTestLoopback: Bool = false,
        requireWifi: Bool = true,
        isPublicTarget: Bool = false,
        dialBinding: EdgeFieldDialBinding? = nil
    ) {
        self.pinnedIp = pinnedIp
        self.family = family
        self.port = port
        self.isTestLoopback = isTestLoopback
        self.isPublicTarget = isPublicTarget
        let resolvedBinding: EdgeFieldDialBinding
        if let dialBinding {
            resolvedBinding = dialBinding
        } else if requireWifi && !isTestLoopback {
            resolvedBinding = .wifi()
        } else {
            resolvedBinding = .defaultRoute
        }
        self.dialBinding = resolvedBinding
        if case .wifi = resolvedBinding {
            self.requireWifi = true
        } else {
            self.requireWifi = false
        }
    }
}

public enum EdgeTunnelACL {
    /// Computes the exact active private Wi-Fi subnet displayed to the user & enforced on every `OPEN`:
    /// - IPv4 RFC-1918: clamps prefix `< 24` to `/24` around phone's own IPv4 (§1.5).
    /// - IPv6 ULA (`fc00::/7`, excluding `fd00:ec2::254`): `/64` prefix when no private IPv4 is present.
    public static func computeAllowedSubnet(wifi: EdgeWifiInterfaceInfo?) -> String? {
        guard let wifi, wifi.available, !wifi.vpnLockdown else { return nil }
        return computeClampedLanSubnet(ipv4: wifi.ipv4, prefixLength: wifi.prefixLength, ipv6: wifi.ipv6)
    }

    /// Computes the exact active Personal Hotspot subnet displayed to the user & enforced on every `OPEN` (`#8485`, `#8517 ④`, `#8533 ②`).
    public static func computeAllowedHotspotSubnet(hotspot: EdgeHotspotInterfaceInfo?) -> String? {
        guard let hotspot, hotspot.available else { return nil }
        return computeClampedLanSubnet(ipv4: hotspot.ipv4, prefixLength: hotspot.prefixLength, ipv6: hotspot.ipv6)
    }

    /// Selects the active private LAN kind & clamped CIDR (prefers physical Wi-Fi, else Personal Hotspot).
    public static func computeAllowedLanTarget(
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo?
    ) -> (kind: EdgeTunnelLanKind, subnet: String)? {
        if let wifiSubnet = computeAllowedSubnet(wifi: wifi) {
            return (.wifi, wifiSubnet)
        }
        if let hotspotSubnet = computeAllowedHotspotSubnet(hotspot: hotspot) {
            return (.hotspot, hotspotSubnet)
        }
        return nil
    }

    private static func computeClampedLanSubnet(ipv4: String?, prefixLength: Int?, ipv6: [String]) -> String? {
        if let ip4 = ipv4,
           let norm = EdgeSSRF.normalizeIp(ip4),
           norm.family == 4,
           !EdgeSSRF.isFakeIp(norm.ip),
           !EdgeSSRF.isCgnat(norm.ip),
           EdgeSSRF.isPrivateRfc1918OrUlaIp(norm.ip) {
            let rawPrefix = prefixLength ?? 24
            // Never widen /31 or /32 point-to-point/host masks into a /30 LAN subnet (#7939 I4)
            if rawPrefix >= 1 && rawPrefix <= 30 {
                let effPrefix = max(rawPrefix, 24)
                if let range = EdgeSSRF.ipv4SubnetRange(ip: norm.ip, prefixLength: effPrefix) {
                    return "\(EdgeSSRF.uint32ToIpv4(range.network))/\(effPrefix)"
                }
            }
        }
        for rawV6 in ipv6 {
            if let norm = EdgeSSRF.normalizeIp(rawV6),
               norm.family == 6,
               EdgeSSRF.isPrivateRfc1918OrUlaIp(norm.ip) {
                let groups = norm.ip.split(separator: ":")
                if groups.count == 8 {
                    let prefix = groups[0..<4].joined(separator: ":")
                    return "\(prefix)::/64"
                }
            }
        }
        return nil
    }

    private static func isAllowedPrivateLanIp(
        _ rawIp: String,
        lanIpv4: String?,
        lanPrefixLength: Int?,
        lanIpv6s: [String],
        wifiForBroadcast: EdgeWifiInterfaceInfo?,
        hotspotForBroadcast: EdgeHotspotInterfaceInfo?,
        localIps: Set<String>
    ) -> Bool {
        guard let norm = EdgeSSRF.normalizeIp(rawIp) else { return false }
        if EdgeSSRF.isFakeIp(norm.ip) || EdgeSSRF.isCgnat(norm.ip) { return false }
        let ownIps = EdgeSSRF.collectAllLocalIps(base: localIps, wifi: wifiForBroadcast, hotspot: hotspotForBroadcast)
        if ownIps.contains(norm.ip) { return false }
        if EdgeSSRF.isBroadcastOrDisallowedUdpIp(norm.ip, wifi: wifiForBroadcast, hotspot: hotspotForBroadcast, localIps: ownIps) {
            return false
        }
        guard EdgeSSRF.classifyIp(norm.ip, localIps: ownIps) == .privateLAN else { return false }
        guard EdgeSSRF.isPrivateRfc1918OrUlaIp(norm.ip) else { return false }

        if norm.family == 4 {
            guard let lanV4 = lanIpv4,
                  let lanNorm4 = EdgeSSRF.normalizeIp(lanV4),
                  lanNorm4.family == 4,
                  EdgeSSRF.isPrivateRfc1918OrUlaIp(lanNorm4.ip),
                  !EdgeSSRF.isFakeIp(lanNorm4.ip),
                  !EdgeSSRF.isCgnat(lanNorm4.ip),
                  let targetInt = EdgeSSRF.ipv4ToUInt32(norm.ip) else {
                return false
            }
            let rawPrefix = lanPrefixLength ?? 24
            // Strictly reject /31, /32, or invalid masks — NEVER widen to /30 (#7939 I4)
            guard rawPrefix >= 1 && rawPrefix <= 30 else { return false }
            let effectivePrefix = max(rawPrefix, 24)
            guard let clamped = EdgeSSRF.ipv4SubnetRange(ip: lanNorm4.ip, prefixLength: effectivePrefix) else {
                return false
            }
            guard targetInt > clamped.network && targetInt < clamped.broadcast else { return false }
            if rawPrefix < effectivePrefix,
               let actual = EdgeSSRF.ipv4SubnetRange(ip: lanNorm4.ip, prefixLength: rawPrefix) {
                guard targetInt > actual.network && targetInt < actual.broadcast else { return false }
            }
            return true
        } else {
            let targetGroups = norm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
            guard targetGroups.count == 8 else { return false }
            if targetGroups[4..<8].allSatisfy({ $0 == 0 }) { return false }
            for rawV6 in lanIpv6s {
                guard let wNorm = EdgeSSRF.normalizeIp(rawV6),
                      wNorm.family == 6,
                      EdgeSSRF.isPrivateRfc1918OrUlaIp(wNorm.ip) else { continue }
                let wGroups = wNorm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
                if wGroups.count == 8 && wGroups[0..<4] == targetGroups[0..<4] {
                    return true
                }
            }
            return false
        }
    }

    /// Returns true strictly when `rawIp` is a valid non-self, non-network, non-broadcast, non-Fake-IP,
    /// non-loopback, non-metadata, non-multicast, non-public target inside the phone's active private Wi-Fi subnet (§1.5).
    public static func isAllowedIp(
        _ rawIp: String,
        wifi: EdgeWifiInterfaceInfo,
        localIps: Set<String>
    ) -> Bool {
        guard wifi.available, !wifi.vpnLockdown else { return false }
        return isAllowedPrivateLanIp(
            rawIp,
            lanIpv4: wifi.ipv4,
            lanPrefixLength: wifi.prefixLength,
            lanIpv6s: wifi.ipv6,
            wifiForBroadcast: wifi,
            hotspotForBroadcast: nil,
            localIps: localIps
        )
    }

    /// Returns true strictly when `rawIp` is a valid non-self (non-gateway), non-network, non-broadcast,
    /// non-Fake-IP, non-CGNAT, non-loopback, non-metadata, non-multicast target inside the active Personal Hotspot subnet (`#8485`, `#8517 ④`).
    public static func isAllowedHotspotIp(
        _ rawIp: String,
        hotspot: EdgeHotspotInterfaceInfo,
        localIps: Set<String>
    ) -> Bool {
        guard hotspot.available else { return false }
        return isAllowedPrivateLanIp(
            rawIp,
            lanIpv4: hotspot.ipv4,
            lanPrefixLength: hotspot.prefixLength,
            lanIpv6s: hotspot.ipv6,
            wifiForBroadcast: nil,
            hotspotForBroadcast: hotspot,
            localIps: localIps
        )
    }

    /// Validates optional `dnsServer` from `tunnel_open_requested` (or `wifi.gateway` fallback):
    /// MUST be a strict literal IP (no hostname, no zone ID, no IPv4-mapped IPv6) inside the phone's active private Wi-Fi subnet.
    public static func validateDnsServerIp(
        _ raw: String,
        wifi: EdgeWifiInterfaceInfo,
        localIps: Set<String>
    ) -> String? {
        guard let norm = parseStrictLiteralDnsIp(raw) else { return nil }
        guard isAllowedIp(norm.ip, wifi: wifi, localIps: localIps) else { return nil }
        return norm.ip
    }

    /// Validates optional `dnsServer` inside the active Personal Hotspot subnet (blocks phone's own hotspot gateway IP & broadcasts).
    public static func validateHotspotDnsServerIp(
        _ raw: String,
        hotspot: EdgeHotspotInterfaceInfo,
        localIps: Set<String>
    ) -> String? {
        guard let norm = parseStrictLiteralDnsIp(raw) else { return nil }
        guard isAllowedHotspotIp(norm.ip, hotspot: hotspot, localIps: localIps) else { return nil }
        return norm.ip
    }

    private static func parseStrictLiteralDnsIp(_ raw: String) -> (ip: String, family: Int)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("%"), !trimmed.contains("[") else { return nil }
        if EdgeSSRF.hasAmbiguousIpSpelling(trimmed) { return nil }
        var a4 = in_addr()
        var a6 = in6_addr()
        let isV4 = inet_pton(AF_INET, trimmed, &a4) == 1
        let isV6 = !isV4 && inet_pton(AF_INET6, trimmed, &a6) == 1
        guard isV4 || isV6 else { return nil }
        guard let norm = EdgeSSRF.normalizeIp(trimmed) else { return nil }
        if isV6 && norm.family != 6 { return nil } // rejects ::ffff:...
        return norm
    }

    /// Validates strict ASCII DNS hostname (matches Daemon & `EdgeSSRF.parseHostPort`, rejects IP literals and numeric TLD).
    public static func isValidDomainHostname(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        guard !lower.isEmpty, lower.count <= 253, !lower.hasPrefix("."), !lower.hasSuffix(".") else {
            return false
        }
        for scalar in lower.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value >= 0x7F { return false }
        }
        if EdgeSSRF.hasAmbiguousIpSpelling(lower) { return false }
        if EdgeSSRF.normalizeIp(lower) != nil { return false }
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            guard !label.isEmpty, label.count <= 63, label.first != "-", label.last != "-" else {
                return false
            }
            guard label.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "-" }) else {
                return false
            }
        }
        if let last = labels.last, last.allSatisfy({ $0 >= "0" && $0 <= "9" }) {
            return false
        }
        return true
    }

    /// Returns true strictly when `rawIp` is a globally routable public unicast IPv4/IPv6 address,
    /// blocking loopback, link-local/cloud metadata, CGNAT (`100.64.0.0/10`), Fake-IP (`198.18.0.0/15`),
    /// multicast/broadcast/unspecified/reserved, RFC1918/ULA private LANs, IPv4-mapped IPv6, and ALL local
    /// interface IPs (cellular/Wi-Fi/VPN) (`#8076 §0.3`, `#8083 #2`).
    public static func isAllowedPublicIp(
        _ rawIp: String,
        localIps: Set<String>
    ) -> Bool {
        let trimmed = rawIp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("%"), !trimmed.contains("[") else { return false }
        if EdgeSSRF.hasAmbiguousIpSpelling(trimmed) { return false }
        var a4 = in_addr()
        var a6 = in6_addr()
        let isV4 = inet_pton(AF_INET, trimmed, &a4) == 1
        let isV6 = !isV4 && inet_pton(AF_INET6, trimmed.lowercased(), &a6) == 1
        guard isV4 || isV6 else { return false }
        guard let norm = EdgeSSRF.normalizeIp(trimmed) else { return false }
        // Explicitly reject IPv4-mapped IPv6 (`::ffff:...`)
        if isV6 && norm.family != 6 { return false }
        if EdgeSSRF.isFakeIp(norm.ip) { return false }
        if EdgeSSRF.isPrivateRfc1918OrUlaIp(norm.ip) { return false }
        if norm.ip == "255.255.255.255" { return false }
        if localIps.contains(norm.ip) { return false }
        // `classifyIp` strictly returns `.public` ONLY for global unicast (excludes loopback, link-local,
        // metadata, CGNAT 100.64/10, RFC1918, ULA, Fake-IP, multicast, reserved, NAT64/6to4/Teredo/etc.)
        return EdgeSSRF.classifyIp(norm.ip, localIps: localIps) == .public
    }

    /// Independent phone-side validation + DNS resolution for a mux `OPEN` frame (§1.5, `#8076`, `#8083 #2/#3`).
    /// - `.lanOnly`: strictly physical Wi-Fi CIDR + RFC 1035 over `.wifi` (NEVER calls `getaddrinfo()`).
    /// - `.publicOnly`: strictly public unicast IPv4/IPv6 over default route, rejects `.local` & `dnsServer`,
    ///   system DNS with full-set ACL check on every resolved IP.
    /// - `.lanAndPublic`: active Wi-Fi CIDR (bound to `.wifi`) OR public unicast (default route), rejects
    ///   private RFC1918/ULA outside `allowedSubnet` and all always-blocked classes; tries Wi-Fi RFC 1035 first
    ///   when available, else system DNS, with full-set ACL check on every resolved IP.
    public static func resolveAndVerifyOpen(
        _ open: EdgeTunnelOpenPayload,
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo? = nil,
        lanKind: EdgeTunnelLanKind? = nil,
        egressMode: EdgeTunnelEgressMode = .lanOnly,
        vpnLockdown: Bool = false,
        explicitDnsServer: String?,
        localIps: Set<String>,
        forbiddenPorts: Set<Int>,
        testAllowLoopbackHosts: Set<String> = [],
        dnsResolver: EdgeTunnelDNSResolver? = nil,
        systemDnsResolver: EdgeTunnelSystemDNSResolver? = nil
    ) async -> Result<EdgeTunnelDialTarget, EdgeTunnelOpenErrCode> {
        guard (1...65535).contains(open.port) else {
            return .failure(.aclDenied)
        }
        guard !forbiddenPorts.contains(open.port) else {
            return .failure(.aclDenied)
        }
        let effectiveLanKind: EdgeTunnelLanKind
        if let lanKind {
            effectiveLanKind = lanKind
        } else if egressMode == .publicOnly {
            effectiveLanKind = .none
        } else if wifi?.available == true {
            effectiveLanKind = .wifi
        } else if hotspot?.available == true {
            effectiveLanKind = .hotspot
        } else {
            effectiveLanKind = .none
        }

        if vpnLockdown || wifi?.vpnLockdown == true {
            return .failure(.vpnLockdown)
        }
        if egressMode.allowsLan {
            switch effectiveLanKind {
            case .wifi:
                guard let wifi, wifi.available else { return .failure(.wifiUnavailable) }
            case .hotspot:
                guard let hotspot, hotspot.available else { return .failure(.wifiUnavailable) }
            case .none:
                return .failure(.wifiUnavailable)
            }
        }
        if egressMode == .publicOnly,
           let rawDns = explicitDnsServer,
           !rawDns.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(.aclDenied)
        }

        let rawHost = open.host
        guard !rawHost.isEmpty, rawHost.count <= 253 else {
            return .failure(.aclDenied)
        }
        for scalar in rawHost.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value >= 0x7F {
                return .failure(.aclDenied)
            }
        }
        if rawHost.contains("%") || rawHost.contains("[") || rawHost.contains("]") || rawHost.contains("/") {
            return .failure(.aclDenied)
        }

        // Build complete local interface IP set (caller's full getifaddrs set + active Wi-Fi + Hotspot gateway IPs) (#8083 #2, #8485)
        let ownIps = EdgeSSRF.collectAllLocalIps(base: localIps, wifi: wifi, hotspot: hotspot)

        func classifyAllowedLanTarget(normIp: String, family: Int) -> EdgeTunnelDialTarget? {
            switch effectiveLanKind {
            case .wifi:
                guard let wifi, isAllowedIp(normIp, wifi: wifi, localIps: ownIps) else { return nil }
                let localIp = EdgeSSRF.matchingLocalIp(targetIp: normIp, family: family, lanIpv4: wifi.ipv4, lanIpv6s: wifi.ipv6)
                return EdgeTunnelDialTarget(
                    pinnedIp: normIp,
                    family: family,
                    port: open.port,
                    isTestLoopback: false,
                    requireWifi: true,
                    isPublicTarget: false,
                    dialBinding: .wifi(localIp: localIp)
                )
            case .hotspot:
                guard let hotspot,
                      isAllowedHotspotIp(normIp, hotspot: hotspot, localIps: ownIps),
                      let hsLocalIp = EdgeSSRF.matchingLocalIp(targetIp: normIp, family: family, lanIpv4: hotspot.ipv4, lanIpv6s: hotspot.ipv6) else {
                    return nil
                }
                return EdgeTunnelDialTarget(
                    pinnedIp: normIp,
                    family: family,
                    port: open.port,
                    isTestLoopback: false,
                    requireWifi: false,
                    isPublicTarget: false,
                    dialBinding: .hotspot(localIp: hsLocalIp)
                )
            case .none:
                return nil
            }
        }

        func classifyAllowedTarget(normIp: String, family: Int) -> EdgeTunnelDialTarget? {
            if testAllowLoopbackHosts.contains("\(normIp):\(open.port)") {
                return EdgeTunnelDialTarget(
                    pinnedIp: normIp,
                    family: family,
                    port: open.port,
                    isTestLoopback: true,
                    requireWifi: false,
                    isPublicTarget: egressMode == .publicOnly,
                    dialBinding: .defaultRoute
                )
            }
            switch egressMode {
            case .lanOnly:
                return classifyAllowedLanTarget(normIp: normIp, family: family)
            case .publicOnly:
                guard isAllowedPublicIp(normIp, localIps: ownIps) else { return nil }
                return EdgeTunnelDialTarget(
                    pinnedIp: normIp,
                    family: family,
                    port: open.port,
                    isTestLoopback: false,
                    requireWifi: false,
                    isPublicTarget: true,
                    dialBinding: .defaultRoute
                )
            case .lanAndPublic:
                if let lanTarget = classifyAllowedLanTarget(normIp: normIp, family: family) {
                    return lanTarget
                }
                if isAllowedPublicIp(normIp, localIps: ownIps) {
                    return EdgeTunnelDialTarget(
                        pinnedIp: normIp,
                        family: family,
                        port: open.port,
                        isTestLoopback: false,
                        requireWifi: false,
                        isPublicTarget: true,
                        dialBinding: .defaultRoute
                    )
                }
                return nil
            }
        }

        switch open.hostType {
        case "ipv4":
            if EdgeSSRF.hasAmbiguousIpSpelling(rawHost) {
                return .failure(.aclDenied)
            }
            var addr4 = in_addr()
            guard inet_pton(AF_INET, rawHost, &addr4) == 1,
                  let norm = EdgeSSRF.normalizeIp(rawHost),
                  norm.family == 4 else {
                return .failure(.aclDenied)
            }
            guard let target = classifyAllowedTarget(normIp: norm.ip, family: 4) else {
                return .failure(.aclDenied)
            }
            return .success(target)

        case "ipv6":
            var addr6 = in6_addr()
            guard inet_pton(AF_INET6, rawHost.lowercased(), &addr6) == 1,
                  let norm = EdgeSSRF.normalizeIp(rawHost),
                  norm.family == 6 else {
                // Rejects IPv4-mapped IPv6 (`::ffff:...`) and malformed IPv6
                return .failure(.aclDenied)
            }
            guard let target = classifyAllowedTarget(normIp: norm.ip, family: 6) else {
                return .failure(.aclDenied)
            }
            return .success(target)

        case "domain":
            let hostname = rawHost.lowercased()
            guard isValidDomainHostname(hostname) else {
                return .failure(.aclDenied)
            }
            // Always reject localhost / *.localhost in all modes (§0.3)
            if hostname == "localhost" || hostname.hasSuffix(".localhost") {
                return .failure(.aclDenied)
            }
            // In `public_only`, reject `.local` mDNS hostnames (#8083 #3)
            if egressMode == .publicOnly && (hostname == "local" || hostname.hasSuffix(".local")) {
                return .failure(.aclDenied)
            }

            let resolved: [EdgeResolvedAddress]
            do {
                switch egressMode {
                case .lanOnly:
                    switch effectiveLanKind {
                    case .wifi:
                        // Strictly Wi-Fi RFC 1035 ONLY (NEVER fall back to `getaddrinfo()`!)
                        guard let wifi else { return .failure(.wifiUnavailable) }
                        let chosenDnsServer: String?
                        if let explicit = explicitDnsServer {
                            if testAllowLoopbackHosts.contains("\(explicit):53") {
                                chosenDnsServer = explicit
                            } else {
                                chosenDnsServer = validateDnsServerIp(explicit, wifi: wifi, localIps: ownIps)
                            }
                        } else if let gw = wifi.gateway {
                            chosenDnsServer = validateDnsServerIp(gw, wifi: wifi, localIps: ownIps)
                        } else {
                            chosenDnsServer = nil
                        }
                        guard let dnsServerIp = chosenDnsServer else {
                            return .failure(.dnsFailed)
                        }
                        if let dnsResolver {
                            resolved = try await dnsResolver(hostname, dnsServerIp)
                        } else {
                            let fam = EdgeSSRF.normalizeIp(dnsServerIp)?.family ?? 4
                            let localIp = EdgeSSRF.matchingLocalIp(targetIp: dnsServerIp, family: fam, lanIpv4: wifi.ipv4, lanIpv6s: wifi.ipv6)
                            resolved = try await Self.defaultLanRfc1035Resolve(hostname: hostname, serverIp: dnsServerIp, binding: .wifi(localIp: localIp))
                        }

                    case .hotspot:
                        // Strictly Hotspot RFC 1035 ONLY against an explicit validated hotspot DNS peer (NEVER `getaddrinfo()` or `.wifi`!)
                        guard let hotspot else { return .failure(.wifiUnavailable) }
                        guard let explicit = explicitDnsServer else {
                            return .failure(.dnsFailed)
                        }
                        let chosenDnsServer: String?
                        if testAllowLoopbackHosts.contains("\(explicit):53") {
                            chosenDnsServer = explicit
                        } else {
                            chosenDnsServer = validateHotspotDnsServerIp(explicit, hotspot: hotspot, localIps: ownIps)
                        }
                        guard let dnsServerIp = chosenDnsServer else {
                            return .failure(.dnsFailed)
                        }
                        if let dnsResolver {
                            resolved = try await dnsResolver(hostname, dnsServerIp)
                        } else {
                            let fam = EdgeSSRF.normalizeIp(dnsServerIp)?.family ?? 4
                            guard let hsLocalIp = EdgeSSRF.matchingLocalIp(targetIp: dnsServerIp, family: fam, lanIpv4: hotspot.ipv4, lanIpv6s: hotspot.ipv6) else {
                                return .failure(.wifiUnavailable)
                            }
                            resolved = try await Self.defaultLanRfc1035Resolve(hostname: hostname, serverIp: dnsServerIp, binding: .hotspot(localIp: hsLocalIp))
                        }

                    case .none:
                        return .failure(.wifiUnavailable)
                    }

                case .publicOnly:
                    let sysResolve = systemDnsResolver ?? EdgeSSRF.systemLookupAll
                    resolved = try await sysResolve(hostname)

                case .lanAndPublic:
                    switch effectiveLanKind {
                    case .wifi:
                        guard let wifi else { return .failure(.wifiUnavailable) }
                        // Prefer Wi-Fi RFC 1035 DNS first (bypasses Fake-IP VPN!) if configured/available, else system DNS (§2.2)
                        let chosenWifiDns: String?
                        if let explicit = explicitDnsServer {
                            if testAllowLoopbackHosts.contains("\(explicit):53") {
                                chosenWifiDns = explicit
                            } else {
                                chosenWifiDns = validateDnsServerIp(explicit, wifi: wifi, localIps: ownIps)
                            }
                            if chosenWifiDns == nil {
                                return .failure(.dnsFailed)
                            }
                        } else if let lanDns = wifi.dnsServers.compactMap({ validateDnsServerIp($0, wifi: wifi, localIps: ownIps) }).first {
                            chosenWifiDns = lanDns
                        } else if let gw = wifi.gateway, let validGw = validateDnsServerIp(gw, wifi: wifi, localIps: ownIps) {
                            chosenWifiDns = validGw
                        } else {
                            chosenWifiDns = nil
                        }
                        if let dnsServerIp = chosenWifiDns {
                            if let dnsResolver {
                                resolved = try await dnsResolver(hostname, dnsServerIp)
                            } else {
                                let fam = EdgeSSRF.normalizeIp(dnsServerIp)?.family ?? 4
                                let localIp = EdgeSSRF.matchingLocalIp(targetIp: dnsServerIp, family: fam, lanIpv4: wifi.ipv4, lanIpv6s: wifi.ipv6)
                                resolved = try await Self.defaultLanRfc1035Resolve(hostname: hostname, serverIp: dnsServerIp, binding: .wifi(localIp: localIp))
                            }
                        } else {
                            let sysResolve = systemDnsResolver ?? EdgeSSRF.systemLookupAll
                            resolved = try await sysResolve(hostname)
                        }

                    case .hotspot:
                        guard let hotspot else { return .failure(.wifiUnavailable) }
                        if let explicit = explicitDnsServer {
                            let chosenHsDns: String?
                            if testAllowLoopbackHosts.contains("\(explicit):53") {
                                chosenHsDns = explicit
                            } else {
                                chosenHsDns = validateHotspotDnsServerIp(explicit, hotspot: hotspot, localIps: ownIps)
                            }
                            guard let dnsServerIp = chosenHsDns else {
                                return .failure(.dnsFailed)
                            }
                            if let dnsResolver {
                                resolved = try await dnsResolver(hostname, dnsServerIp)
                            } else {
                                let fam = EdgeSSRF.normalizeIp(dnsServerIp)?.family ?? 4
                                guard let hsLocalIp = EdgeSSRF.matchingLocalIp(targetIp: dnsServerIp, family: fam, lanIpv4: hotspot.ipv4, lanIpv6s: hotspot.ipv6) else {
                                    return .failure(.wifiUnavailable)
                                }
                                resolved = try await Self.defaultLanRfc1035Resolve(hostname: hostname, serverIp: dnsServerIp, binding: .hotspot(localIp: hsLocalIp))
                            }
                        } else {
                            let sysResolve = systemDnsResolver ?? EdgeSSRF.systemLookupAll
                            resolved = try await sysResolve(hostname)
                        }

                    case .none:
                        return .failure(.wifiUnavailable)
                    }
                }
            } catch is CancellationError {
                return .failure(.timeout)
            } catch let err as EdgeFailure where err.localNetworkPolicyDenied {
                return .failure(.permDenied)
            } catch let err as EdgeFailure where err.code == .edgeExpired {
                return .failure(.timeout)
            } catch {
                return .failure(.dnsFailed)
            }
            guard !resolved.isEmpty else {
                return .failure(.dnsFailed)
            }

            // Full-set DNS rebinding & Fake-IP defense (§1.5, #8083 #3):
            // Check EVERY resolved A/AAAA IP against the active mode's Hard ACL.
            // If ANY resolved IP is disallowed -> reject ENTIRE OPEN with `acl_denied`!
            var allowedTargets: [EdgeTunnelDialTarget] = []
            for entry in resolved {
                guard let norm = EdgeSSRF.normalizeIp(entry.address) else {
                    return .failure(.aclDenied)
                }
                guard let target = classifyAllowedTarget(normIp: norm.ip, family: norm.family) else {
                    return .failure(.aclDenied)
                }
                allowedTargets.append(target)
            }
            guard let first = allowedTargets.first else {
                return .failure(.dnsFailed)
            }
            return .success(first)

        default:
            return .failure(.aclDenied)
        }
    }

    /// Default iOS RFC 1035 A + AAAA resolution strictly over `.wifi` against `serverIp:53` (NEVER calls `getaddrinfo()`).
    public static func defaultWifiRfc1035Resolve(hostname: String, serverIp: String) async throws -> [EdgeResolvedAddress] {
        try await defaultLanRfc1035Resolve(hostname: hostname, serverIp: serverIp, binding: .wifi())
    }

    /// Direct RFC 1035 A + AAAA resolution over an explicit LAN binding (`.wifi` or `.hotspot`) against `serverIp:53`.
    public static func defaultLanRfc1035Resolve(
        hostname: String,
        serverIp: String,
        binding: EdgeFieldDialBinding
    ) async throws -> [EdgeResolvedAddress] {
        let client = EdgeFieldClient()
        let out = try await client.dnsQuery(
            name: hostname,
            recordTypes: [.A, .AAAA],
            serverIp: serverIp,
            serverPort: 53,
            transport: "udp",
            perQueryTimeoutMs: 3_000,
            totalBudgetSec: 5.0,
            binding: binding
        )
        var resolved: [EdgeResolvedAddress] = []
        var seen = Set<String>()
        if case .array(let queries) = out["queries"] {
            for q in queries {
                guard case .object(let qObj) = q,
                      case .array(let answers) = qObj["answers"] else { continue }
                for ans in answers {
                    guard case .object(let aObj) = ans,
                          case .string(let typeStr) = aObj["type"],
                          case .string(let valStr) = aObj["value"],
                          (typeStr == "A" || typeStr == "AAAA"),
                          let norm = EdgeSSRF.normalizeIp(valStr),
                          seen.insert(norm.ip).inserted else { continue }
                    resolved.append(EdgeResolvedAddress(address: norm.ip, family: norm.family))
                }
            }
        }
        return resolved
    }
}

import ActivityKit
import AgentSwitchKit
import AgentSwitchLive
import Foundation
import os

/// Nonisolated ActivityKit controller dedicated solely to `EdgeTunnelActivityAttributes` (#8010 §2.3, #8016 ②, #8030 J2).
/// Completely decoupled from `LiveActivities.swift` (`AgentActivityAttributes`):
/// - Uses monotonic `EdgeTunnelLiveActivityEpochGate` reserved synchronously BEFORE spawning async Tasks so:
///   (1) A stale `sync` arriving after `endAll` NEVER creates/updates a zombie Live Activity (and immediately ends any
///       just-started activity if superseded mid-flight).
///   (2) A stale `endAll` finishing after a newer `sync` NEVER kills the newer round's Live Activity.
/// - Ends any orphaned tunnel Live Activities on cold start without touching `AgentActivityAttributes`.
/// - Starts/updates strictly privacy-minimized `EdgeTunnelLiveState` from `.active` tunnels ONLY.
final class EdgeTunnelLiveActivityController: @unchecked Sendable {
    private static let log = Logger(subsystem: "com.agentswitch.ios", category: "edge-tunnel-live")

    private let lock = NSLock()
    private let epochGate = EdgeTunnelLiveActivityEpochGate()
    private var lastState: EdgeTunnelLiveState?
    private var lastActivityId: String?

    /// Synchronously reserves a monotonic sync generation (call on caller actor BEFORE spawning async Task).
    func reserveSyncGeneration() -> UInt64 {
        epochGate.beginSync()
    }

    /// Synchronously reserves a monotonic teardown generation (call on caller actor BEFORE spawning async Task).
    func reserveEndGeneration() -> UInt64 {
        lock.withLock {
            lastState = nil
            lastActivityId = nil
        }
        return epochGate.beginEndAll()
    }

    /// Cold-start orphan reconciliation: tunnels are strictly in-memory, so any surviving tunnel Live Activity
    /// from a prior terminated launch MUST be ended immediately (#8010 §0 #4, §2.3).
    func cleanupOrphanedOnLaunch() async {
        let gen = reserveEndGeneration()
        await endAll(generation: gen)
    }

    /// Builds privacy-minimized `EdgeTunnelLiveState` strictly from `.active` tunnels (never `.accepted`/`.opening`, #8029 ①).
    static func makeLiveState(from snapshot: EdgeTunnelSnapshot, classicLook: Bool) -> EdgeTunnelLiveState? {
        let liveActive = snapshot.activeTunnels.filter { $0.state == .active }
        guard !liveActive.isEmpty else { return nil }
        let maxExpMs = liveActive.map(\.expiresAtWallMs).max() ?? liveActive[0].expiresAtWallMs
        let expiresAt = Date(timeIntervalSince1970: Double(maxExpMs) / 1000.0)
        let graceEndsAt = snapshot.graceEndsAtWallMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
        return EdgeTunnelLiveState(
            tunnelCount: liveActive.count,
            expiresAt: expiresAt,
            inBackgroundGrace: snapshot.inBackgroundGrace,
            graceEndsAt: graceEndsAt,
            classicLook: classicLook
        )
    }

    func sync(snapshot: EdgeTunnelSnapshot, classicLook: Bool, generation: UInt64? = nil) async {
        guard let state = Self.makeLiveState(from: snapshot, classicLook: classicLook) else {
            let endGen = generation ?? reserveEndGeneration()
            if generation == nil {
                await endAll(generation: endGen)
            }
            return
        }
        let gen = generation ?? reserveSyncGeneration()
        guard epochGate.isCurrentSync(gen) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let existing = Activity<EdgeTunnelActivityAttributes>.activities.filter {
            ($0.activityState == .active || $0.activityState == .stale)
                && !epochGate.isEnding(activityId: $0.id)
        }
        let primaryActivity = existing.first
        for extra in existing.dropFirst() {
            guard epochGate.isCurrentSync(gen) else { return }
            epochGate.markEnding(activityId: extra.id)
            await extra.end(nil, dismissalPolicy: .immediate)
        }
        guard epochGate.isCurrentSync(gen) else { return }

        let unchanged: Bool = lock.withLock {
            primaryActivity != nil && primaryActivity?.id == lastActivityId && lastState == state
        }
        if unchanged { return }

        let staleDate = (state.inBackgroundGrace ? state.graceEndsAt : nil) ?? state.expiresAt
        let content = ActivityContent(state: state, staleDate: staleDate)

        if let primaryActivity {
            guard epochGate.registerStartedActivity(id: primaryActivity.id, for: gen) else { return }
            lock.withLock {
                lastState = state
                lastActivityId = primaryActivity.id
            }
            await primaryActivity.update(content)
            // Re-check after await: end ONLY if superseded by a teardown (never kill a newer sync's reused activity)
            if epochGate.shouldEndAfterSupersededSync(activityId: primaryActivity.id, forSyncGen: gen) {
                epochGate.markEnding(activityId: primaryActivity.id)
                await primaryActivity.end(nil, dismissalPolicy: .immediate)
            }
        } else {
            guard epochGate.isCurrentSync(gen) else { return }
            do {
                let started = try Activity.request(
                    attributes: EdgeTunnelActivityAttributes(),
                    content: content,
                    pushType: nil
                )
                // Re-check IMMEDIATELY after Activity.request: if superseded by `endAll` or duplicate, kill zombie `.immediate` (#8030 J2)!
                guard epochGate.registerStartedActivity(id: started.id, for: gen) else {
                    if epochGate.shouldEndAfterSupersededSync(activityId: started.id, forSyncGen: gen) {
                        epochGate.markEnding(activityId: started.id)
                        await started.end(nil, dismissalPolicy: .immediate)
                    }
                    return
                }
                lock.withLock {
                    lastState = state
                    lastActivityId = started.id
                }
                Self.log.notice("Edge tunnel Live Activity started: \(started.id, privacy: .public)")
            } catch {
                if epochGate.isCurrentSync(gen) {
                    lock.withLock {
                        lastState = nil
                        lastActivityId = nil
                    }
                }
                Self.log.error("Edge tunnel Live Activity start failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func endAll(generation: UInt64? = nil) async {
        let gen = generation ?? reserveEndGeneration()
        guard epochGate.isCurrentEnd(gen) else { return }
        for activity in Activity<EdgeTunnelActivityAttributes>.activities {
            guard epochGate.beginEnding(activityId: activity.id, forEndGen: gen) else { continue }
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// Bounded-timeout `.immediate` Live Activity teardown before ending `UIBackgroundTaskIdentifier` (#8018 #4, #8029 ②, #8030 J2).
    /// Returns promptly at `timeoutSeconds` even if ActivityKit's `end` ignores cooperative cancellation.
    func endAllWithShortTimeout(generation: UInt64? = nil, timeoutSeconds: Double = 1.0) async {
        let gen = generation ?? reserveEndGeneration()
        await EdgeTunnelBoundedWait.runWithTimeout(timeoutSeconds: timeoutSeconds) {
            await self.endAll(generation: gen)
        }
    }
}

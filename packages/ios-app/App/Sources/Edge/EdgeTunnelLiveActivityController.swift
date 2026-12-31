import ActivityKit
import AgentSwitchKit
import AgentSwitchLive
import Foundation
import os

/// Nonisolated ActivityKit controller dedicated solely to `EdgeTunnelActivityAttributes` (#8010 §2.3, #8016 ②).
/// Completely decoupled from `LiveActivities.swift` (`AgentActivityAttributes`):
/// - Ends any orphaned tunnel Live Activities on cold start without touching `AgentActivityAttributes`.
/// - Starts/updates strictly privacy-minimized `EdgeTunnelLiveState` (count, countdown, grace, look — ZERO names/subnets/tokens).
/// - Immediately ends all tunnel Live Activities (`.immediate`) when `activeTunnels` becomes empty or Edge turns off.
final class EdgeTunnelLiveActivityController: @unchecked Sendable {
    private static let log = Logger(subsystem: "com.agentswitch.ios", category: "edge-tunnel-live")

    private let lock = NSLock()
    private var lastState: EdgeTunnelLiveState?
    private var lastActivityId: String?

    /// Cold-start orphan reconciliation: tunnels are strictly in-memory, so any surviving tunnel Live Activity
    /// from a prior terminated launch MUST be ended immediately (#8010 §0 #4, §2.3).
    func cleanupOrphanedOnLaunch() async {
        await endAll()
    }

    /// Builds privacy-minimized `EdgeTunnelLiveState` from an `EdgeTunnelSnapshot` (pure helper).
    static func makeLiveState(from snapshot: EdgeTunnelSnapshot, classicLook: Bool) -> EdgeTunnelLiveState? {
        guard !snapshot.activeTunnels.isEmpty else { return nil }
        let maxExpMs = snapshot.activeTunnels.map(\.expiresAtWallMs).max() ?? snapshot.activeTunnels[0].expiresAtWallMs
        let expiresAt = Date(timeIntervalSince1970: Double(maxExpMs) / 1000.0)
        let graceEndsAt = snapshot.graceEndsAtWallMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
        return EdgeTunnelLiveState(
            tunnelCount: snapshot.activeTunnels.count,
            expiresAt: expiresAt,
            inBackgroundGrace: snapshot.inBackgroundGrace,
            graceEndsAt: graceEndsAt,
            classicLook: classicLook
        )
    }

    func sync(snapshot: EdgeTunnelSnapshot, classicLook: Bool) async {
        guard let state = Self.makeLiveState(from: snapshot, classicLook: classicLook) else {
            await endAll()
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            return
        }

        let existing = Activity<EdgeTunnelActivityAttributes>.activities.filter {
            $0.activityState == .active || $0.activityState == .stale
        }
        let primaryActivity = existing.first
        for extra in existing.dropFirst() {
            await extra.end(nil, dismissalPolicy: .immediate)
        }

        let unchanged: Bool = lock.withLock {
            primaryActivity != nil && primaryActivity?.id == lastActivityId && lastState == state
        }
        if unchanged { return }

        let staleDate = (state.inBackgroundGrace ? state.graceEndsAt : nil) ?? state.expiresAt
        let content = ActivityContent(state: state, staleDate: staleDate)

        if let primaryActivity {
            lock.withLock {
                lastState = state
                lastActivityId = primaryActivity.id
            }
            await primaryActivity.update(content)
        } else {
            do {
                let started = try Activity.request(
                    attributes: EdgeTunnelActivityAttributes(),
                    content: content,
                    pushType: nil
                )
                lock.withLock {
                    lastState = state
                    lastActivityId = started.id
                }
                Self.log.notice("Edge tunnel Live Activity started: \(started.id, privacy: .public)")
            } catch {
                lock.withLock {
                    lastState = nil
                    lastActivityId = nil
                }
                Self.log.error("Edge tunnel Live Activity start failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func endAll() async {
        lock.withLock {
            lastState = nil
            lastActivityId = nil
        }
        for activity in Activity<EdgeTunnelActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// Bounded-timeout `.immediate` Live Activity teardown before ending `UIBackgroundTaskIdentifier` (#8018 #4).
    func endAllWithShortTimeout(timeoutSeconds: Double = 1.0) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.endAll() }
            group.addTask { try? await Task.sleep(for: .seconds(timeoutSeconds)) }
            _ = await group.next()
            group.cancelAll()
        }
    }
}

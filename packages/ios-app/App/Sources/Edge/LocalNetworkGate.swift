import AgentSwitchKit
import Foundation
import Network
import Observation
import os

/// Apple TN3179 three-state local network availability manager (§1.2, §3.2, #6735 P1).
///
/// iOS provides no synchronous API to query Local Network permission without triggering the system prompt.
/// - `.undetermined`: maps to `needs_user_action` (default on launch so revocations in iOS Settings are never stuck `.granted`).
/// - `.granted`: maps to `available` ONLY when confirmed by real Bonjour browse results or a verified LAN Mac connection
///   (NEVER assumed from `NWBrowser.State.ready` timer).
/// - `.denied`: maps to `unavailable` with `reason = "permission_denied"` immediately when OS returns explicit policy denial
///   (`kDNSServiceErr_PolicyDenied` = -65570); plain timeouts stay `.undetermined`.
@MainActor
@Observable
final class LocalNetworkGate {
    private(set) var state: EdgeLocalNetworkAvailability = .undetermined
    private(set) var probing = false

    init() {}

    /// Call when a verified LAN connection to the paired Mac succeeds, confirming Local Network access is granted.
    func markGrantedFromLAN() {
        guard state != .granted else { return }
        state = .granted
    }

    /// Call if a LAN probe or connection observes explicit OS policy denial (`-65570`).
    func markPolicyDenied() {
        state = .denied
    }

    /// Trigger foreground Local Network permission probe via `NWBrowser` on declared `_agentswitch._tcp` (TN3179).
    /// Must ONLY be called from an explicit foreground user action.
    func requestForegroundPermission() async {
        guard !probing else { return }
        probing = true
        defer { probing = false }

        let outcome: EdgeLocalNetworkAvailability = await withCheckedContinuation { cont in
            let queue = DispatchQueue(label: "com.agentswitch.edge.tn3179")
            let browser = NWBrowser(for: .bonjour(type: "_agentswitch._tcp", domain: nil), using: .tcp)
            let done = OSAllocatedUnfairLock(initialState: false)

            @Sendable func finish(_ result: EdgeLocalNetworkAvailability) {
                let first = done.withLock { v -> Bool in
                    if v { return false }; v = true; return true
                }
                guard first else { return }
                browser.cancel()
                cont.resume(returning: result)
            }

            browser.stateUpdateHandler = { state in
                switch state {
                case .waiting(let err):
                    if case .dns(let code) = err, code == -65570 { // kDNSServiceErr_PolicyDenied
                        finish(.denied)
                    }
                case .failed(let err):
                    if case .dns(let code) = err, code == -65570 {
                        finish(.denied)
                    } else {
                        finish(.undetermined)
                    }
                default:
                    break
                }
            }

            browser.browseResultsChangedHandler = { results, _ in
                if !results.isEmpty {
                    finish(.granted)
                }
            }

            queue.asyncAfter(deadline: .now() + 3.0) {
                // Timeout without Bonjour results or policy denial stays `.undetermined` (never false `.granted` or `.denied`).
                finish(.undetermined)
            }
            browser.start(queue: queue)
        }

        state = outcome
    }

    #if DEBUG
    func setDemoState(_ demo: EdgeLocalNetworkAvailability) {
        state = demo
    }
    #endif
}

import AgentSwitchKit
import Foundation
import Network
import Observation
import os

/// Apple TN3179 three-state local network availability manager (§1.2, §3.2).
///
/// iOS provides no synchronous API to query Local Network permission without triggering the system prompt.
/// - `.undetermined`: maps to `needs_user_action` (allows jobs to enter `pending_approval` and prompts the user in foreground).
/// - `.granted`: maps to `available` (confirmed via `_agentswitch._tcp` Bonjour browse or active LAN connection).
/// - `.denied`: maps to `unavailable` with `reason = "permission_denied"` ONLY when OS returns explicit policy denial
///   (`kDNSServiceErr_PolicyDenied` = -65570); plain network timeouts NEVER misclassify as `.denied`.
@MainActor
@Observable
final class LocalNetworkGate {
    private static let key = "edgeLocalNetworkState"

    private(set) var state: EdgeLocalNetworkAvailability
    private(set) var probing = false

    init() {
        if let raw = UserDefaults.standard.string(forKey: Self.key),
           let saved = EdgeLocalNetworkAvailability(rawValue: raw) {
            state = saved
        } else {
            state = .undetermined
        }
    }

    /// Call when a verified LAN connection to the paired Mac succeeds, confirming Local Network access is granted.
    func markGrantedFromLAN() {
        guard state != .granted else { return }
        setState(.granted)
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
                case .ready:
                    // Browser became ready without policy denial; wait briefly for either denial or confirmation.
                    queue.asyncAfter(deadline: .now() + 1.2) {
                        finish(.granted)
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
                // Timeout alone never asserts `permission_denied` (TN3179 §1.2)
                finish(.undetermined)
            }
            browser.start(queue: queue)
        }

        setState(outcome)
    }

    #if DEBUG
    func setDemoState(_ demo: EdgeLocalNetworkAvailability) {
        state = demo
    }
    #endif

    private func setState(_ next: EdgeLocalNetworkAvailability) {
        state = next
        UserDefaults.standard.set(next.rawValue, forKey: Self.key)
    }
}

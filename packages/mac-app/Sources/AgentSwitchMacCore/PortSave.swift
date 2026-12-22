import Foundation
import Observation

/// Save & Restart of Settings › General › Ports, one at a time (review #4099). With terminals held and a new Local port
/// it counts them on the service the save began with, asks, ends them there, then applies — and gives up when the
/// ports or the service process have changed since it began (another save, a restart on the same port: review #4103),
/// at each step: before asking, before ending, before applying. Nothing else held, or the same Local port: applied at
/// once. One for the app (AppModel.portSave): a settings page made again keeps the same.
@MainActor @Observable
public final class PortSave {
    public private(set) var busy = false

    public init() {}

    /// The ports, and the service process (its pid) they are served by.
    public struct Source: Equatable, Sendable {
        public let ports: PortSettings
        public let service: Int32?

        public init(ports: PortSettings, service: Int32?) {
            self.ports = ports
            self.service = service
        }
    }

    /// What a save is done with: the ports and service as they are now, the service it began with (fixed at the start),
    /// the question.
    public struct Steps {
        public let current: @MainActor () -> Source
        public let count: @MainActor () async throws -> Int
        public let confirm: @MainActor (_ running: Int?) -> Bool
        public let end: @MainActor () async throws -> Void
        public let apply: @MainActor (PortSettings) -> Void
        public let failed: @MainActor (String) -> Void

        public init(current: @escaping @MainActor () -> Source, count: @escaping @MainActor () async throws -> Int,
                    confirm: @escaping @MainActor (Int?) -> Bool, end: @escaping @MainActor () async throws -> Void,
                    apply: @escaping @MainActor (PortSettings) -> Void, failed: @escaping @MainActor (String) -> Void) {
            self.current = current
            self.count = count
            self.confirm = confirm
            self.end = end
            self.apply = apply
            self.failed = failed
        }
    }

    public enum Outcome: Equatable, Sendable { case applied, cancelled, stale, failed, busy }

    @discardableResult
    public func save(to next: PortSettings, held: Bool, _ steps: Steps) async -> Outcome {
        guard !busy else { return .busy }
        let from = steps.current()
        guard held, next.local != from.ports.local else { steps.apply(next); return .applied }
        busy = true
        defer { busy = false }
        let running = try? await steps.count()
        guard steps.current() == from else { return .stale }
        guard HoldTerminals.portChangeAsks(applied: held, running: running, from: from.ports, to: next) else { steps.apply(next); return .applied }
        guard steps.confirm(running) else { return .cancelled }
        guard steps.current() == from else { return .stale }
        do { try await steps.end() } catch {
            steps.failed("Could not end the terminals kept running: \((error as? DaemonError)?.reason ?? error.localizedDescription)")
            return .failed
        }
        guard steps.current() == from else { return .stale }
        steps.apply(next)
        return .applied
    }
}

import Foundation

public struct NodeReleaseUpdate: Decodable, Sendable {
    public struct Progress: Decodable, Equatable, Sendable {
        public let stage: String
        public let downloaded: Int64
        public let total: Int64?

        public init(stage: String, downloaded: Int64, total: Int64? = nil) {
            self.stage = stage
            self.downloaded = downloaded
            self.total = total
        }

        public var isVerifying: Bool { stage == "verifying" }

        /// Fraction in `0...1` when `total > 0`, or `1` while verifying; `nil` when total size is unknown.
        public var fraction: Double? {
            if isVerifying { return 1 }
            guard let total, total > 0 else { return nil }
            return min(1, max(0, Double(downloaded) / Double(total)))
        }

        /// Rounded integer percentage `0...100` when `fraction` is known.
        public var percent: Int? {
            fraction.map { Int(($0 * 100).rounded()) }
        }
    }

    public let current: String
    public let supported: Bool
    public let reason: String?
    public let phase: String
    public let available: String?
    public let staged: String?
    public let progress: Progress?
    public let error: String?
    public struct Result: Decodable, Sendable {
        public let ok: Bool
        public let reverted: Bool
        public let version: String
        public let error: String?
    }
    public let last: Result?
}
extension DaemonClient {
    public func nodeReleaseUpdate(_ action: String? = nil, version: String? = nil) async throws -> NodeReleaseUpdate {
        let body = try version.map { try JSONEncoder().encode(["version": $0]) }
        return try decode(NodeReleaseUpdate.self, try await call(action == nil ? "GET" : "POST", "/update/release" + (action.map { "/\($0)" } ?? ""), body: body, timeout: 90))
    }
}

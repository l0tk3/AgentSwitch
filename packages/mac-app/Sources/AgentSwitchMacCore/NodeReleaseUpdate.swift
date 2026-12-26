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
    /// Concise Markdown changelog notes for `available` (`#5920`).
    public let notes: String?
    /// ISO-8601 publication timestamp of `available` (`#5920`).
    public let publishedAt: String?
    /// GitHub Release page URL for `available` (`#5920`).
    public let releaseUrl: String?
    public let progress: Progress?
    public let error: String?
    public struct Result: Decodable, Sendable {
        public let ok: Bool
        public let reverted: Bool
        public let version: String
        public let error: String?

        public init(ok: Bool, reverted: Bool, version: String, error: String? = nil) {
            self.ok = ok
            self.reverted = reverted
            self.version = version
            self.error = error
        }
    }
    public let last: Result?

    public init(
        current: String,
        supported: Bool,
        reason: String? = nil,
        phase: String,
        available: String? = nil,
        staged: String? = nil,
        notes: String? = nil,
        publishedAt: String? = nil,
        releaseUrl: String? = nil,
        progress: Progress? = nil,
        error: String? = nil,
        last: Result? = nil
    ) {
        self.current = current
        self.supported = supported
        self.reason = reason
        self.phase = phase
        self.available = available
        self.staged = staged
        self.notes = notes.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        self.publishedAt = publishedAt.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        self.releaseUrl = releaseUrl.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        self.progress = progress
        self.error = error
        self.last = last
    }

    private enum CodingKeys: String, CodingKey {
        case current, supported, reason, phase, available, staged, notes, publishedAt, releaseUrl, progress, error, last
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        current = try c.decode(String.self, forKey: .current)
        supported = try c.decode(Bool.self, forKey: .supported)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        phase = try c.decode(String.self, forKey: .phase)
        available = try c.decodeIfPresent(String.self, forKey: .available)
        staged = try c.decodeIfPresent(String.self, forKey: .staged)
        notes = (try? c.decodeIfPresent(String.self, forKey: .notes))
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        publishedAt = (try? c.decodeIfPresent(String.self, forKey: .publishedAt))
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        releaseUrl = (try? c.decodeIfPresent(String.self, forKey: .releaseUrl))
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        progress = try? c.decodeIfPresent(Progress.self, forKey: .progress)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        last = try? c.decodeIfPresent(Result.self, forKey: .last)
    }

    /// Validated `https://` GitHub release URL, or `nil` when absent or non-HTTPS.
    public var releaseURL: URL? {
        guard let raw = releaseUrl, let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Parsed release publication date when `publishedAt` is valid ISO-8601.
    public var publishedDate: Date? {
        guard let raw = publishedAt else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    /// Whether a newer release is available and has changelog notes or a release page URL to inspect.
    public var hasChangelog: Bool {
        guard let available, !available.isEmpty else { return false }
        return notes != nil || releaseURL != nil
    }
}
extension DaemonClient {
    public func nodeReleaseUpdate(_ action: String? = nil, version: String? = nil) async throws -> NodeReleaseUpdate {
        let body = try version.map { try JSONEncoder().encode(["version": $0]) }
        return try decode(NodeReleaseUpdate.self, try await call(action == nil ? "GET" : "POST", "/update/release" + (action.map { "/\($0)" } ?? ""), body: body, timeout: 90))
    }
}

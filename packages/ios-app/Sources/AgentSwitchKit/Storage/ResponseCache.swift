import CryptoKit
import Foundation

/// The last answers to the reads a page opens with (docs/app-v0.md §5, 慢网络; user #804): the terminals, the
/// sessions, the rooms, a room with its latest messages, a session's latest record. Kept as the Mac sent them, one file
/// each, under the app's Caches folder and the Mac's fingerprint, so a page shows the last copy at once — marked as old
/// — and takes the new one when it comes, and can still be read with no network. Other Macs' copies are not mixed in;
/// the system may clear Caches, which only costs the first paint.
public final class ResponseCache: Sendable {
    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    /// The Mac's own folder under Caches; nil where there is none.
    public convenience init?(fingerprint: String) {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        self.init(folder: caches.appendingPathComponent("responses", isDirectory: true)
            .appendingPathComponent(String(fingerprint.prefix(16)).lowercased(), isDirectory: true))
    }

    /// Whether a read is kept: a page's first read, not a later page of it (`before`) nor anything else.
    public static func keeps(_ path: [String], query: [URLQueryItem]) -> Bool {
        if query.contains(where: { $0.name == "before" || $0.name == "q" }) { return false }
        switch path.count {
        case 1: return ["terminals", "sessions", "rooms"].contains(path[0])
        case 2: return path[0] == "rooms" && !["attention", "search", "avatars"].contains(path[1])
        case 4: return path[0] == "sessions" && path[3] == "record"
        default: return false
        }
    }

    private func file(_ path: [String]) -> URL {
        let digest = SHA256.hash(data: Data(path.joined(separator: "/").utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(String(digest.prefix(32)) + ".json")
    }

    public func save(_ data: Data, for path: [String]) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: file(path), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// The bytes kept for `path` and when they came.
    public func load(_ path: [String]) -> (data: Data, at: Date)? {
        let url = file(path)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let at = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
        return (data, at)
    }

    /// A Mac removed or paired again: nothing of it stays.
    public func clear() { try? FileManager.default.removeItem(at: folder) }
}

/// Reads asked for again while the same one is on its way share its answer (user #804: 同一请求合并).
public actor ReadCoalescer {
    private var running: [String: Task<Answer, Error>] = [:]

    public struct Answer: @unchecked Sendable {
        let data: Data
        let response: HTTPURLResponse
    }

    public init() {}

    func run(_ key: String, _ body: @escaping @Sendable () async throws -> Answer) async throws -> Answer {
        if let task = running[key] { return try await task.value }
        let task = Task { try await body() }
        running[key] = task
        defer { running[key] = nil }
        return try await task.value
    }
}

extension AgentSwitchAPI {
    /// What the cache kept for a page's first read, decoded, and when it came; nil where nothing is kept or it no
    /// longer reads.
    public func cached<T: Decodable>(_ path: [String], as: T.Type = T.self) -> (value: T, at: Date)? {
        guard let kept = cache?.load(path), let value = try? JSONDecoder().decode(T.self, from: kept.data) else { return nil }
        return (value, kept.at)
    }
}

extension AgentSwitchAPI {
    /// The sessions list as last read.
    public func cachedSessions() -> [SessionSummary]? { cached(["sessions"], as: SessionList.self)?.value.sessions }
}

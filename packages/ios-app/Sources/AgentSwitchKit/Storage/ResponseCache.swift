import CryptoKit
import Foundation

/// The last answers to the reads a page opens with (docs/app-v0.md §5, 慢网络; user #804): the terminals, the
/// sessions, the rooms, a room with its latest messages, a session's latest record. Kept as the Mac sent them, one file
/// each, under the app's Caches folder and the Mac's fingerprint, so a page shows the last copy at once — marked as old
/// — and takes the new one when it comes, and can still be read with no network. Other Macs' copies are not mixed in;
/// the system may clear Caches, which only costs the first paint.
///
/// What the user cleared of a room (Clear Messages, user #4555) does not stay here (lead #4616): how far each room was
/// cleared is kept beside the copies, those kept are rid of it as it is told (`cleared`), and an answer read before the
/// clearing that comes after it is not written back.
public final class ResponseCache: Sendable {
    public let folder: URL
    /// One at a time: a late answer's write and a clearing's sweep. Every instance's: a Mac connected to again has a new
    /// one on the same folder, while the one before still writes what comes late (review #4668).
    private static let lock = NSLock()

    public init(folder: URL) {
        self.folder = folder
        // Kept by an app before: the followed topics' titles and last words, read by nothing.
        try? FileManager.default.removeItem(at: file(["rooms", "topics"]))
    }

    /// The Mac's own folder under Caches; nil where there is none.
    public convenience init?(fingerprint: String) {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        self.init(folder: caches.appendingPathComponent("responses", isDirectory: true)
            .appendingPathComponent(String(fingerprint.prefix(16)).lowercased(), isDirectory: true))
    }

    /// Whether a read is kept: a page's first read, not a later page of it (`before`), nor only what is new in it
    /// (`after`: the next start shows the room whole, as its last whole read had it), nor anything else.
    public static func keeps(_ path: [String], query: [URLQueryItem]) -> Bool {
        if query.contains(where: { ["before", "after", "q"].contains($0.name) }) { return false }
        switch path.count {
        case 1: return ["terminals", "sessions", "rooms"].contains(path[0])
        case 2: return path[0] == "rooms" && !["attention", "search", "avatars", "topics"].contains(path[1])
        case 4: return path[0] == "sessions" && path[3] == "record"
        default: return false
        }
    }

    private func file(_ path: [String]) -> URL {
        let digest = SHA256.hash(data: Data(path.joined(separator: "/").utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(String(digest.prefix(32)) + ".json")
    }

    public func save(_ data: Data, for path: [String]) {
        Self.lock.withLock { if let data = current(data, path) { write(data, path) } }
    }

    private func write(_ data: Data, _ path: [String]) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: file(path), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// The bytes kept for `path` and when they came.
    public func load(_ path: [String]) -> (data: Data, at: Date)? {
        Self.lock.withLock { read(path).flatMap { kept in current(kept.data, path).map { ($0, kept.at) } } }
    }

    private func read(_ path: [String]) -> (data: Data, at: Date)? {
        let url = file(path)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let at = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
        return (data, at)
    }

    /// A Mac removed or paired again: nothing of it stays.
    public func clear() { Self.lock.withLock { try? FileManager.default.removeItem(at: folder) } }

    // MARK: rooms cleared

    private var clearedFile: URL { folder.appendingPathComponent("cleared.json") }

    /// How far each room was cleared, as last told.
    private func clearings() -> [String: Int] {
        (try? Data(contentsOf: clearedFile)).flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) } ?? [:]
    }

    /// `room`'s messages up to `upTo` were cleared: nothing of them stays in what is kept, nor comes back into it.
    public func cleared(_ room: String, upTo: Int) {
        Self.lock.withLock {
            var all = clearings()
            if upTo > (all[room] ?? -1) {
                all[room] = upTo
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(all) { try? data.write(to: clearedFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
            }
            for path in [["rooms"], ["rooms", room]] {
                guard let kept = read(path) else { continue }
                guard let now = current(kept.data, path) else { try? FileManager.default.removeItem(at: file(path)); continue }
                guard now != kept.data else { continue }
                write(now, path)
                // As old as it was.
                try? FileManager.default.setAttributes([.modificationDate: kept.at], ofItemAtPath: file(path).path)
            }
        }
    }

    /// `data` without what was cleared: the list with no last words of it; nil: a room as it was before its clearing.
    private func current(_ data: Data, _ path: [String]) -> Data? {
        guard path.first == "rooms", path.count <= 2 else { return data }
        let all = clearings()
        guard !all.isEmpty else { return data }
        func seq(_ of: Any?) -> Int? { (of as? [String: Any])?["seq"] as? Int }
        if path.count == 2 {
            guard let upTo = all[path[1]] else { return data }
            guard let got = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let room = got["room"] as? [String: Any] else { return nil }
            return (seq(room["cleared"]) ?? -1) < upTo ? nil : data
        }
        guard var got = try? JSONSerialization.jsonObject(with: data) as? [String: Any], var rooms = got["rooms"] as? [[String: Any]] else { return data }
        var changed = false
        for i in rooms.indices {
            guard let id = rooms[i]["id"] as? String, let upTo = all[id], RoomClear.gone(seq(rooms[i]["last"]), upTo) else { continue }
            rooms[i]["last"] = nil
            rooms[i]["unread"] = 0
            rooms[i]["forYou"] = false
            changed = true
        }
        guard changed else { return data }
        got["rooms"] = rooms
        return try? JSONSerialization.data(withJSONObject: got)
    }
}

/// Reads asked for again while the same one is on its way share its answer (user #804: 同一请求合并).
public actor ReadCoalescer {
    private var running: [String: Task<Answer, Error>] = [:]
    /// Told the key of each read that shares one on its way, as it does: a test waits for that, not on a clock
    /// (lead #3088).
    private let joined: (@Sendable (String) -> Void)?

    public struct Answer: @unchecked Sendable {
        let data: Data
        let response: HTTPURLResponse
    }

    public init() { joined = nil }

    init(joined: @escaping @Sendable (String) -> Void) { self.joined = joined }

    func run(_ key: String, _ body: @escaping @Sendable () async throws -> Answer) async throws -> Answer {
        if let task = running[key] {
            joined?(key)
            return try await task.value
        }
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

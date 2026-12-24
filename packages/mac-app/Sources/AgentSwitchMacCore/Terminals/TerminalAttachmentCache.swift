import CryptoKit
import Foundation

/// Reference to an attachment already stored in a terminal's attachment folder on the target node (`#5378`).
public struct TerminalReusedAttachment: Codable, Sendable, Hashable {
    public let name: String
    public let sha256: String

    public init(name: String, sha256: String) {
        self.name = name
        self.sha256 = sha256
    }
}

/// One entry in `POST /terminals/:id/attach` (`{ items: [...] }`): either a freshly staged upload ID or a
/// reference to a previously uploaded file in the terminal's attachment folder. Mutually exclusive on the wire.
public enum TerminalAttachItem: Encodable, Sendable, Hashable {
    case upload(String)
    case reused(TerminalReusedAttachment)

    private enum CodingKeys: String, CodingKey { case upload, reused }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .upload(let id): try c.encode(id, forKey: .upload)
        case .reused(let ref): try c.encode(ref, forKey: .reused)
        }
    }
}

/// One file resolved by `POST /terminals/:id/input` (returned in optional `files[]` by daemons supporting reuse).
public struct TerminalInputReplyFile: Decodable, Sendable, Equatable {
    public let token: String
    public let name: String
    public let path: String
    public let size: Int64
}

/// One file resolved by `POST /terminals/:id/attach`.
public struct TerminalAttachReplyFile: Decodable, Sendable, Equatable {
    public let name: String
    public let path: String
    public let size: Int64
}

/// Response body of `POST /terminals/:id/attach`. `reusable == true` signals that the daemon supports
/// `{ items: [{ reused }] }` reuse for this terminal.
public struct TerminalAttachReply: Decodable, Sendable, Equatable {
    public let files: [TerminalAttachReplyFile]
    public let reusable: Bool?

    public init(files: [TerminalAttachReplyFile] = [], reusable: Bool? = nil) {
        self.files = files
        self.reusable = reusable
    }
}

/// `409` `{ code: "attachment-missing", tokens | indices }` returned when one or more `reused` attachments are no
/// longer present or changed in the terminal's attachment folder (staged uploads are left untouched by the daemon).
public enum TerminalAttachmentMissingError: LocalizedError, Equatable, Sendable {
    case tokens([String], message: String)
    case indices([Int], message: String)

    public var message: String {
        switch self {
        case .tokens(_, let message), .indices(_, let message): return message
        }
    }

    public var errorDescription: String? { message }
}

/// One file queued for upload or cache reuse in `POST /terminals/:id/input`.
public struct TerminalUploadAttachment: Sendable, Hashable {
    public let token: String
    public let file: DispatchUploadFile

    public init(token: String, file: DispatchUploadFile) {
        self.token = token
        self.file = file
    }
}

/// Pre-hashed and (for cache misses) pre-uploaded items ready for `DaemonClient.finishTerminalAttach` inside an
/// ordered terminal write queue.
public struct PreparedTerminalAttachments: Sendable {
    struct Entry: Sendable {
        let file: DispatchUploadFile
        let sha256: String
        var item: TerminalAttachItem
    }

    let entries: [Entry]
}

/// Bounded in-memory cache of attachments already stored in a terminal's attachment directory on a node (`#5378`).
/// Isolated by `(baseURL, nodePrefix, terminalId)`; pictures are keyed by `(sha256, lowercase ext)` matching the
/// daemon's `sameFile.ts` (`PICTURES`), while non-pictures are keyed by `(sha256, NFC basename)` so distinct
/// filenames with identical bytes are never merged (`#1731`).
public final class TerminalAttachmentCache: @unchecked Sendable {
    public static let shared = TerminalAttachmentCache()

    public struct Scope: Hashable, Sendable {
        public let baseURL: String
        public let nodePrefix: String
        public let terminalId: String

        public init(baseURL: String, nodePrefix: String, terminalId: String) {
            self.baseURL = baseURL
            self.nodePrefix = nodePrefix
            self.terminalId = terminalId
        }

        public init(client: DaemonClient, terminalId: String) {
            self.init(baseURL: client.baseURL.absoluteString, nodePrefix: client.nodePrefix, terminalId: terminalId)
        }
    }

    public enum Kind: Hashable, Sendable {
        case picture(sha256: String, ext: String)
        case file(sha256: String, nfcName: String)
    }

    public struct Key: Hashable, Sendable {
        public let scope: Scope
        public let kind: Kind

        public init(scope: Scope, kind: Kind) {
            self.scope = scope
            self.kind = kind
        }
    }

    /// Matches daemon `packages/daemon/src/util/sameFile.ts` `PICTURES`.
    private static let pictureExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "avif",
    ]

    private struct Entry {
        var remoteName: String
        var tick: UInt64
    }

    private let lock = NSLock()
    private let maxEntries: Int
    private var entries: [Key: Entry] = [:]
    private var tick: UInt64 = 0

    public init(maxEntries: Int = 256) {
        self.maxEntries = max(1, maxEntries)
    }

    /// Lowercase 64-char hex SHA-256 digest via `CryptoKit.SHA256`.
    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        let hex: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(64)
        for byte in digest {
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Canonical cache key: picture -> `(sha256, lowercase ext)`; non-picture -> `(sha256, NFC basename)`.
    public static func key(scope: Scope, name: String, sha256: String) -> Key {
        let base = (name as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
        let ext = (base as NSString).pathExtension.lowercased()
        if !ext.isEmpty, pictureExtensions.contains(ext) {
            return Key(scope: scope, kind: .picture(sha256: sha256, ext: ext))
        }
        return Key(scope: scope, kind: .file(sha256: sha256, nfcName: base))
    }

    public var count: Int {
        lock.withLock { entries.count }
    }

    public func lookup(scope: Scope, name: String, sha256: String) -> TerminalReusedAttachment? {
        let k = Self.key(scope: scope, name: name, sha256: sha256)
        return lock.withLock {
            guard var entry = entries[k] else { return nil }
            tick &+= 1
            entry.tick = tick
            entries[k] = entry
            return TerminalReusedAttachment(name: entry.remoteName, sha256: sha256)
        }
    }

    public func store(scope: Scope, originalName: String, sha256: String, remoteName: String) {
        guard !remoteName.isEmpty else { return }
        let k = Self.key(scope: scope, name: originalName, sha256: sha256)
        lock.withLock {
            tick &+= 1
            entries[k] = Entry(remoteName: remoteName, tick: tick)
            while entries.count > maxEntries,
                  let oldest = entries.min(by: { $0.value.tick < $1.value.tick })?.key {
                entries.removeValue(forKey: oldest)
            }
        }
    }

    public func remove(scope: Scope, name: String, sha256: String) {
        let k = Self.key(scope: scope, name: name, sha256: sha256)
        lock.withLock { _ = entries.removeValue(forKey: k) }
    }

    public func clear(scope: Scope) {
        lock.withLock {
            entries = entries.filter { $0.key.scope != scope }
        }
    }

    public func clearAll() {
        lock.withLock { entries.removeAll() }
    }
}

extension DaemonClient {
    /// Sends a reply to `POST /terminals/:id/input`, reusing cached terminal attachments without `POST /uploads` when
    /// available, storing returned `files[]` names (only when the daemon returns `files`, preserving old-daemon
    /// compatibility), and retrying once on `409 attachment-missing` by uploading only the missing tokens while keeping
    /// already-staged uploads intact (`#5378`).
    public func typeIntoTerminalWithReuse(
        id: String,
        text: String,
        pathFiles: [TerminalReplyFile] = [],
        uploadFiles: [TerminalUploadAttachment],
        cache: TerminalAttachmentCache = .shared
    ) async throws {
        if uploadFiles.isEmpty {
            _ = try await typeIntoTerminal(id: id, text: text, files: pathFiles)
            return
        }
        let scope = TerminalAttachmentCache.Scope(client: self, terminalId: id)
        struct Pending {
            let token: String
            let file: DispatchUploadFile
            let sha256: String
            var ref: TerminalReplyFile?
        }

        var items: [Pending] = uploadFiles.map { attachment in
            let sha = TerminalAttachmentCache.sha256Hex(attachment.file.data)
            let cached = cache.lookup(scope: scope, name: attachment.file.name, sha256: sha)
            return Pending(token: attachment.token, file: attachment.file, sha256: sha, ref: cached.map { TerminalReplyFile(token: attachment.token, reused: $0) })
        }

        let missIndices = items.indices.filter { items[$0].ref == nil }
        if !missIndices.isEmpty {
            let staged = try await upload(missIndices.map { items[$0].file })
            guard staged.count == missIndices.count else { throw DaemonError.unreachable("文件未能送达") }
            for (offset, idx) in missIndices.enumerated() {
                items[idx].ref = TerminalReplyFile(token: items[idx].token, upload: staged[offset].id)
            }
        }

        func recordReturned(_ returned: [TerminalInputReplyFile]?) {
            guard let returned else { return }
            let byToken = Dictionary(returned.map { ($0.token, $0) }, uniquingKeysWith: { _, last in last })
            for item in items {
                if let file = byToken[item.token] {
                    cache.store(scope: scope, originalName: item.file.name, sha256: item.sha256, remoteName: file.name)
                }
            }
        }

        let firstRefs = pathFiles + items.compactMap(\.ref)
        do {
            let returned = try await typeIntoTerminal(id: id, text: text, files: firstRefs)
            recordReturned(returned)
        } catch let TerminalAttachmentMissingError.tokens(rawTokens, message: message) {
            var seen: Set<String> = []
            let missingIndices: [Int] = rawTokens.compactMap { token in
                guard seen.insert(token).inserted,
                      let idx = items.firstIndex(where: { $0.token == token && $0.ref?.reused != nil }) else { return nil }
                return idx
            }
            guard !missingIndices.isEmpty else {
                throw DaemonError.http(status: 409, message: message)
            }
            for idx in missingIndices {
                cache.remove(scope: scope, name: items[idx].file.name, sha256: items[idx].sha256)
            }
            let reuploaded = try await upload(missingIndices.map { items[$0].file })
            guard reuploaded.count == missingIndices.count else { throw DaemonError.unreachable("文件未能送达") }
            for (offset, idx) in missingIndices.enumerated() {
                items[idx].ref = TerminalReplyFile(token: items[idx].token, upload: reuploaded[offset].id)
            }
            let retryRefs = pathFiles + items.compactMap(\.ref)
            do {
                let returned = try await typeIntoTerminal(id: id, text: text, files: retryRefs)
                recordReturned(returned)
            } catch let error as TerminalAttachmentMissingError {
                throw DaemonError.http(status: 409, message: error.message)
            }
        }
    }

    /// Phase 1 for `POST /terminals/:id/attach`: hashes files, looks up cached entries for `(client, id)`, and stages
    /// only cache misses via `POST /uploads` so slow uploads do not block the terminal's ordered write queue (`#5378`).
    public func prepareTerminalAttachments(
        id: String,
        files: [DispatchUploadFile],
        cache: TerminalAttachmentCache = .shared
    ) async throws -> PreparedTerminalAttachments {
        let scope = TerminalAttachmentCache.Scope(client: self, terminalId: id)
        var entries: [PreparedTerminalAttachments.Entry?] = Array(repeating: nil, count: files.count)
        var missIndices: [Int] = []
        var hashes: [String] = []
        hashes.reserveCapacity(files.count)

        for (i, file) in files.enumerated() {
            let sha = TerminalAttachmentCache.sha256Hex(file.data)
            hashes.append(sha)
            if let cached = cache.lookup(scope: scope, name: file.name, sha256: sha) {
                entries[i] = .init(file: file, sha256: sha, item: .reused(cached))
            } else {
                missIndices.append(i)
            }
        }

        if !missIndices.isEmpty {
            let staged = try await upload(missIndices.map { files[$0] })
            guard staged.count == missIndices.count else { throw DaemonError.unreachable("文件未能送达") }
            for (offset, idx) in missIndices.enumerated() {
                entries[idx] = .init(file: files[idx], sha256: hashes[idx], item: .upload(staged[offset].id))
            }
        }

        return PreparedTerminalAttachments(entries: entries.compactMap { $0 })
    }

    /// Phase 2 for `POST /terminals/:id/attach`: sends prepared items, caches returned names only when
    /// `reusable == true` (old-daemon compatible), and retries once on `409 attachment-missing` by uploading only the
    /// missing indices while preserving already-staged uploads (`#5378`).
    public func finishTerminalAttach(
        id: String,
        prepared: PreparedTerminalAttachments,
        cache: TerminalAttachmentCache = .shared
    ) async throws {
        guard !prepared.entries.isEmpty else { return }
        let scope = TerminalAttachmentCache.Scope(client: self, terminalId: id)
        var entries = prepared.entries

        func recordIfReusable(_ reply: TerminalAttachReply) {
            guard reply.reusable == true, reply.files.count == entries.count else { return }
            for (entry, returned) in zip(entries, reply.files) {
                cache.store(scope: scope, originalName: entry.file.name, sha256: entry.sha256, remoteName: returned.name)
            }
        }

        do {
            let reply = try await attachToTerminal(id: id, items: entries.map(\.item))
            recordIfReusable(reply)
        } catch let TerminalAttachmentMissingError.indices(rawIndices, message: message) {
            var seen: Set<Int> = []
            let missingIndices: [Int] = rawIndices.filter { idx in
                guard idx >= 0, idx < entries.count, seen.insert(idx).inserted else { return false }
                if case .reused = entries[idx].item { return true }
                return false
            }
            guard !missingIndices.isEmpty else {
                throw DaemonError.http(status: 409, message: message)
            }
            for idx in missingIndices {
                cache.remove(scope: scope, name: entries[idx].file.name, sha256: entries[idx].sha256)
            }
            let reuploaded = try await upload(missingIndices.map { entries[$0].file })
            guard reuploaded.count == missingIndices.count else { throw DaemonError.unreachable("文件未能送达") }
            for (offset, idx) in missingIndices.enumerated() {
                entries[idx].item = .upload(reuploaded[offset].id)
            }
            do {
                let reply = try await attachToTerminal(id: id, items: entries.map(\.item))
                recordIfReusable(reply)
            } catch let error as TerminalAttachmentMissingError {
                throw DaemonError.http(status: 409, message: error.message)
            }
        }
    }

    /// Convenience combining `prepareTerminalAttachments` and `finishTerminalAttach`.
    public func attachToTerminalWithReuse(
        id: String,
        files: [DispatchUploadFile],
        cache: TerminalAttachmentCache = .shared
    ) async throws {
        let prepared = try await prepareTerminalAttachments(id: id, files: files, cache: cache)
        try await finishTerminalAttach(id: id, prepared: prepared, cache: cache)
    }
}

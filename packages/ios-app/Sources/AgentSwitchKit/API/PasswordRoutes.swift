import Foundation

/// The password book from the phone (phone-passwords/brief.md; user #233-#235): the book of everything of the Mac the
/// phone is connected to (packages/daemon/src/api/passwords.ts, open to a paired phone). The list never holds a
/// password, a 2FA key or a note; `reveal` gives one entry's, asked once the user passed Face ID. Nothing of it is kept
/// on the phone: no answer here is cached (ResponseCache keeps no `passwords`), none is logged.
public struct PasswordEntry: Decodable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let sites: [String]
    public let account: String
    public let tags: [String]
    public let updatedAt: Double
    public let hasTotp: Bool
    public let hasNote: Bool
    /// The password's length: as many dots are shown for it.
    public let length: Int

    public init(id: String, name: String, sites: [String], account: String, tags: [String], updatedAt: Double, hasTotp: Bool, hasNote: Bool, length: Int) {
        self.id = id; self.name = name; self.sites = sites; self.account = account; self.tags = tags
        self.updatedAt = updatedAt; self.hasTotp = hasTotp; self.hasNote = hasNote; self.length = length
    }
}

/// One entry's secrets (`POST /passwords/:id/reveal`): held in memory while shown, never written anywhere.
public struct PasswordSecret: Decodable, Equatable, Sendable {
    public struct Code: Decodable, Equatable, Sendable {
        public let code: String
        /// Seconds until it changes.
        public let left: Int
        public init(code: String, left: Int) { self.code = code; self.left = left }
    }
    public let password: String
    public let note: String?
    public let totp: Code?
    public init(password: String, note: String?, totp: Code?) { self.password = password; self.note = note; self.totp = totp }
}

public struct PasswordImport: Decodable, Equatable, Sendable {
    public let added: Int
    public let replaced: Int
    public let skipped: Int
}

/// An exported book from `POST /passwords/export`: suggested filename, raw file bytes (decoded from base64), and entry count.
public struct PasswordExport: Decodable, Equatable, Sendable {
    public static let sealedExtension = "agentswitch-passwords"
    public let name: String
    public let data: Data
    public let count: Int

    private enum CodingKeys: String, CodingKey { case name, data, count }

    public init(name: String, data: Data, count: Int) {
        self.name = name; self.data = data; self.count = count
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        let b64 = try c.decode(String.self, forKey: .data)
        guard let decoded = Data(base64Encoded: b64) else {
            throw DecodingError.dataCorruptedError(forKey: .data, in: c, debugDescription: "invalid base64 export data")
        }
        data = decoded
        count = try c.decode(Int.self, forKey: .count)
    }
}

/// Passphrase rules for encrypted password book export/import (aligned with Mac `Passphrase`, #5045).
public enum Passphrase {
    public static let minimum = 8

    public static func problem(_ value: String, again: String?) -> String? {
        if value.isEmpty { return "请输入口令" }
        if value.count < minimum { return "口令至少 \(minimum) 个字符，刚才输入的只有 \(value.count) 个" }
        if let again, again != value { return again.isEmpty ? "请在第二个框里再输一遍同样的口令" : "两次输入的口令不一样，请重新输入" }
        return nil
    }
}

/// What a save sends: a field left nil is not sent, so the Mac keeps it as it is.
public struct PasswordChange: Encodable, Equatable, Sendable {
    public var name: String?
    public var sites: [String]?
    public var account: String?
    public var password: String?
    public var totp: String?
    public var note: String?
    public var tags: [String]?
    public init() {}
    public var isEmpty: Bool { self == PasswordChange() }
}

/// The form of a new entry, or of one being changed. A changed entry sends only what was changed; its password, 2FA
/// key and note are sent only when something was typed (or, once its own were shown, when they differ from them).
public struct PasswordDraft: Equatable, Sendable {
    public var name = ""
    /// A field a site; empty ones are dropped.
    public var sites: [String] = [""]
    public var account = ""
    public var password = ""
    public var totp = ""
    public var note = ""
    /// Written `a, b c`.
    public var tags = ""
    /// The entry being changed; nil: a new one.
    public private(set) var original: PasswordEntry?
    /// Its password and note as revealed into the form (Face ID first), to tell an edit of them from none.
    public private(set) var shownPassword: String?
    public private(set) var shownNote: String?

    public init() {}

    public init(editing e: PasswordEntry) {
        original = e
        name = e.name
        sites = e.sites.isEmpty ? [""] : e.sites
        account = e.account
        tags = e.tags.joined(separator: ", ")
    }

    public var isNew: Bool { original == nil }

    /// The entry's own password and note, put in the form to be seen and changed.
    public mutating func fill(with secret: PasswordSecret) {
        shownPassword = secret.password
        password = secret.password
        shownNote = secret.note ?? ""
        note = secret.note ?? ""
    }

    public var siteList: [String] { sites.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } }
    public var tagList: [String] {
        tags.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace }).map(String.init)
    }

    public var canSave: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return isNew ? !password.isEmpty : !change.isEmpty
    }

    public var change: PasswordChange {
        var c = PasswordChange()
        let name = self.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = self.account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let e = original else {
            c.name = name; c.sites = siteList; c.account = account; c.password = password; c.tags = tagList
            if !totp.isEmpty { c.totp = totp }
            if !note.isEmpty { c.note = note }
            return c
        }
        if name != e.name { c.name = name }
        if siteList != e.sites { c.sites = siteList }
        if account != e.account { c.account = account }
        if tagList != e.tags { c.tags = tagList }
        if let shown = shownPassword { if password != shown, !password.isEmpty { c.password = password } }
        else if !password.isEmpty { c.password = password }
        if !totp.isEmpty { c.totp = totp }
        if let shown = shownNote { if note != shown { c.note = note } }
        else if !note.isEmpty { c.note = note }
        return c
    }
}

/// Face ID passed on an entry's page: good for a minute, then asked again; leaving the page or the app ends it.
public struct PasswordUnlock: Equatable, Sendable {
    public static let grace: TimeInterval = 60
    public private(set) var provedAt: Date?
    public init() {}
    public func isValid(at now: Date = Date()) -> Bool { provedAt.map { now.timeIntervalSince($0) < Self.grace && now >= $0 } ?? false }
    public mutating func proved(at now: Date = Date()) { provedAt = now }
    public mutating func forget() { provedAt = nil }
}

public enum PasswordSearch {
    /// By name, account, site and tag, any case.
    public static func filter(_ entries: [PasswordEntry], _ query: String) -> [PasswordEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return entries }
        return entries.filter { e in
            ([e.name, e.account] + e.sites + e.tags).contains { $0.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    /// `123 456`.
    public static func spaced(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }
}

extension AgentSwitchAPI {
    /// A Mac from before the book answers 404: said so, in place of `not found`.
    public static let passwordsTooOld = "这台 Mac 的 AgentSwitch 还没有密码本：先把它更新到新版"

    private static func roomQuery(_ room: String?) -> [URLQueryItem] {
        guard let room, !room.isEmpty else { return [] }
        return [URLQueryItem(name: "room", value: room)]
    }

    public func passwords(room: String? = nil) async throws -> [PasswordEntry] {
        struct Answer: Decodable { let entries: [PasswordEntry] }
        do { return (try await get(["passwords"], query: Self.roomQuery(room)) as Answer).entries }
        catch APIError.http(404, let message) where message.isEmpty || message == "not found" {
            throw APIError.http(status: 404, message: Self.passwordsTooOld)
        }
    }

    public func addPassword(_ change: PasswordChange, room: String? = nil) async throws -> PasswordEntry {
        struct Answer: Decodable { let entry: PasswordEntry }
        return (try await send("POST", ["passwords"], query: Self.roomQuery(room), body: change) as Answer).entry
    }

    public func updatePassword(_ id: String, _ change: PasswordChange) async throws -> PasswordEntry {
        struct Answer: Decodable { let entry: PasswordEntry }
        return (try await send("PATCH", ["passwords", id], body: change) as Answer).entry
    }

    public func deletePassword(_ id: String) async throws {
        struct Answer: Decodable { let ok: Bool }
        let _: Answer = try await perform("DELETE", ["passwords", id], query: [], body: nil)
    }

    public func revealPassword(_ id: String) async throws -> PasswordSecret {
        try await perform("POST", ["passwords", id, "reveal"], query: [], body: nil)
    }

    public func generatePassword(length: Int = 20, symbols: Bool = true) async throws -> String {
        struct Answer: Decodable { let password: String }
        let answer: Answer = try await perform("GET", ["passwords", "generate"],
                                               query: [URLQueryItem(name: "length", value: "\(length)"), URLQueryItem(name: "symbols", value: symbols ? "1" : "0")], body: nil)
        return answer.password
    }

    /// A browser's or a password manager's CSV export, its text: what the book took.
    public func importPasswords(csv: String, room: String? = nil) async throws -> PasswordImport {
        try await send("POST", ["passwords", "import"], query: Self.roomQuery(room), body: ["csv": csv], timeout: 60)
    }

    /// An encrypted `.agentswitch-passwords` book with its passphrase.
    public func importPasswords(sealed: Data, passphrase: String, room: String? = nil) async throws -> PasswordImport {
        struct Body: Encodable { let sealed: String; let passphrase: String }
        return try await send("POST", ["passwords", "import"], query: Self.roomQuery(room),
                              body: Body(sealed: sealed.base64EncodedString(), passphrase: passphrase), timeout: 60)
    }

    /// Export the global or room password book as plaintext CSV or passphrase-sealed `.agentswitch-passwords`.
    public func exportPasswords(sealed: Bool, passphrase: String? = nil, room: String? = nil) async throws -> PasswordExport {
        struct Body: Encodable { let format: String; let passphrase: String? }
        return try await send("POST", ["passwords", "export"], query: Self.roomQuery(room),
                              body: Body(format: sealed ? "sealed" : "csv", passphrase: sealed ? passphrase : nil), timeout: 60)
    }
}

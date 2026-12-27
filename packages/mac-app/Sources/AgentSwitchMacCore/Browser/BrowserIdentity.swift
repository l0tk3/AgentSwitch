import Foundation

/// The browser's identity as the service has it (docs/browser-v0.md §7.2 第 5 条; `GET /browser/identity`): the
/// fingerprint Camoufox is started with, in a few words, and the proxy its traffic leaves through.
public struct BrowserIdentity: Sendable, Equatable, Decodable {
    public struct Fingerprint: Sendable, Equatable, Decodable {
        public let system: String
        public let browser: String
        public let cores: Int?
        public let language: String?
        public let timezone: String?
        /// The time zone is the proxy's exit's, not one the fingerprint names.
        public let timezoneFollowsExit: Bool
        public let since: Date
        /// `generated` here, or `imported`.
        public let source: String

        public init(system: String, browser: String, cores: Int? = nil, language: String? = nil, timezone: String? = nil, timezoneFollowsExit: Bool = false,
                    since: Date = Date(timeIntervalSince1970: 0), source: String = "generated") {
            self.system = system
            self.browser = browser
            self.cores = cores
            self.language = language
            self.timezone = timezone
            self.timezoneFollowsExit = timezoneFollowsExit
            self.since = since
            self.source = source
        }

        private enum Key: String, CodingKey { case summary, since, source }
        private enum Summary: String, CodingKey { case system, browser, cores, language, timezone, timezoneFrom }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            let s = try c.nestedContainer(keyedBy: Summary.self, forKey: .summary)
            system = (try? s.decode(String.self, forKey: .system)) ?? "—"
            browser = (try? s.decode(String.self, forKey: .browser)) ?? "—"
            cores = try? s.decodeIfPresent(Int.self, forKey: .cores)
            language = try? s.decodeIfPresent(String.self, forKey: .language)
            timezone = try? s.decodeIfPresent(String.self, forKey: .timezone)
            timezoneFollowsExit = (try? s.decodeIfPresent(String.self, forKey: .timezoneFrom)) == "exit"
            since = Date(timeIntervalSince1970: ((try? c.decode(Double.self, forKey: .since)) ?? 0) / 1000)
            source = (try? c.decode(String.self, forKey: .source)) ?? "generated"
        }
    }

    /// Where the proxy lets traffic out, as looked up; or why that is not known.
    public enum Exit: Sendable, Equatable {
        case found(ip: String, place: String?)
        case problem(String)
    }

    public let fingerprint: Fingerprint
    public let proxy: BrowserProxy?
    public let exit: Exit?
    /// The running browser was started with another configuration than it would be given now (the exit's time zone).
    public let restartNeeded: Bool

    public init(fingerprint: Fingerprint, proxy: BrowserProxy?, exit: Exit? = nil, restartNeeded: Bool = false) {
        self.fingerprint = fingerprint
        self.proxy = proxy
        self.exit = exit
        self.restartNeeded = restartNeeded
    }

    private enum Key: String, CodingKey { case fingerprint, proxy, exit, restartNeeded }
    private enum ExitKey: String, CodingKey { case ip, place, problem }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        fingerprint = try c.decode(Fingerprint.self, forKey: .fingerprint)
        proxy = try? c.decodeIfPresent(BrowserProxy.self, forKey: .proxy)
        restartNeeded = (try? c.decodeIfPresent(Bool.self, forKey: .restartNeeded)) ?? false
        if let e = try? c.nestedContainer(keyedBy: ExitKey.self, forKey: .exit) {
            if let ip = try? e.decode(String.self, forKey: .ip) {
                exit = .found(ip: ip, place: try? e.decodeIfPresent(String.self, forKey: .place))
            } else if let problem = try? e.decode(String.self, forKey: .problem) {
                exit = .problem(problem)
            } else {
                exit = nil
            }
        } else {
            exit = nil
        }
    }
}

/// The proxy as shown: its password is never sent back, only that there is one.
public struct BrowserProxy: Sendable, Equatable, Decodable {
    public let server: String
    public let username: String?
    public let sealed: Bool

    public init(server: String, username: String? = nil, sealed: Bool = false) {
        self.server = server
        self.username = username
        self.sealed = sealed
    }
}

/// A proxy to set: `password` is a ciphertext for the proxy's own host (the gate turns it into the value);
/// `keepPassword`: none is sent because the one the service has stays.
public struct BrowserProxyRequest: Sendable, Equatable, Encodable {
    public let server: String
    public let username: String?
    public let password: String?
    public let keepPassword: Bool?

    public init(server: String, username: String? = nil, password: String? = nil, keepPassword: Bool = false) {
        self.server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        self.username = username?.isEmpty == true ? nil : username
        self.password = password?.isEmpty == true ? nil : password
        self.keepPassword = keepPassword ? true : nil
    }
}

/// What the proxy's fields hold, and what `Apply` does with them.
public struct BrowserProxyDraft: Sendable, Equatable {
    public var server: String
    public var username: String
    /// As typed; sealed by this Mac's gate before anything is sent.
    public var password: String

    public init(server: String = "", username: String = "", password: String = "") {
        self.server = server
        self.username = username
        self.password = password
    }

    /// The fields as the proxy in force has them (the password is never sent back: its field starts empty).
    public init(_ proxy: BrowserProxy?) {
        self.init(server: proxy?.server ?? "", username: proxy?.username ?? "")
    }

    var user: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// What stands in the way of `Apply`, once something has been typed.
    public var problem: String? {
        if server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        if BrowserIdentityText.proxySite(server) == nil { return "代理地址须写作 scheme://host:port（http、https、socks4、socks5）" }
        if !password.isEmpty, user.isEmpty { return "带密码的代理需要用户名" }
        return nil
    }

    public var canApply: Bool { BrowserIdentityText.proxySite(server) != nil && problem == nil }

    /// No password was typed and the proxy in force has one under the same user: it stays.
    public func keepsPassword(of current: BrowserProxy?) -> Bool {
        password.isEmpty && !user.isEmpty && current?.sealed == true
    }

    /// The same with a proxy written whole in the server field taken apart (user, 2026-10-09: 这个代理要支持直接输入一个
    /// http代理（http 开头 带用户名密码 服务器的那种）): `http://user:pass@host:port` — the name and the password go
    /// to their own fields and the server keeps `http://host:port`. Also taken: the same without a scheme (`http` is
    /// meant), `host:port` alone, and the `host:port:user:pass` that proxy sellers hand out. A name or a password
    /// written with `%` escapes is read as what it stands for. Anything else is left as it is.
    public func split() -> BrowserProxyDraft {
        var text = server.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        let place = /(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.\-]+):(\d{1,5})/
        if let sold = text.wholeMatch(of: /(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.\-]+):(\d{1,5}):([^:\s]+):(\S+)/) {
            return BrowserProxyDraft(server: "http://\(sold.1):\(sold.2)", username: String(sold.3), password: String(sold.4))
        }
        var scheme = "http", rest = Substring(text)
        if let named = text.prefixMatch(of: /(?i)(https?|socks4|socks5):\/\//) {
            scheme = named.1.lowercased()
            rest = text[named.range.upperBound...]
        } else if text.contains("://") { return self }
        // What stands before the last `@` is who asks; the first `:` in it parts the name from the password.
        var name: String?, word: String?
        if let at = rest.lastIndex(of: "@") {
            let who = rest[..<at]
            let colon = who.firstIndex(of: ":")
            name = String(who[..<(colon ?? who.endIndex)])
            word = colon.map { String(who[who.index(after: $0)...]) }
            rest = rest[rest.index(after: at)...]
        }
        guard rest.wholeMatch(of: place) != nil else { return self }
        let plain = { (s: String?) -> String? in s.flatMap { $0.isEmpty ? nil : ($0.removingPercentEncoding ?? $0) } }
        return BrowserProxyDraft(server: "\(scheme)://\(rest)", username: plain(name) ?? username, password: plain(word) ?? password)
    }

    /// The request, with `ciphertext` for a typed password (nil: none was typed).
    public func request(ciphertext: String?, current: BrowserProxy?) -> BrowserProxyRequest {
        BrowserProxyRequest(server: server, username: user, password: ciphertext, keepPassword: ciphertext == nil && keepsPassword(of: current))
    }
}

public enum BrowserIdentityText {
    /// The status bar's right end on the Browser page: `macOS · Firefox 156 · direct`, `… · socks5 proxy.example.net`.
    public static func status(_ identity: BrowserIdentity?, engine: String) -> String {
        if engine != "camoufox" { return "Chrome · No Identity" }
        guard let identity else { return "Identity" }
        return "\(identity.fingerprint.system) · \(identity.fingerprint.browser) · \(route(identity.proxy, exit: identity.exit))"
    }

    /// `direct`, or the proxy's kind and the place it leaves at (its host until that is known).
    public static func route(_ proxy: BrowserProxy?, exit: BrowserIdentity.Exit? = nil) -> String {
        guard let proxy, let parts = parts(proxy.server) else { return "direct" }
        if case .found(_, let place?)? = exit { return "\(parts.scheme) \(place)" }
        return "\(parts.scheme) \(parts.host)"
    }

    /// The box's `exit` row: the address and the place, or why they are not known.
    public static func exit(_ exit: BrowserIdentity.Exit?) -> String {
        switch exit {
        case .found(let ip, let place)?: return place.map { "\(ip) · \($0)" } ?? ip
        case .problem(let text)?: return text
        case nil: return "—"
        }
    }

    /// The fingerprint's rows in the box: a word and its value (`System` where the Mac's own setting shows through).
    public static func rows(_ f: BrowserIdentity.Fingerprint) -> [(String, String)] {
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        return [("system", f.system), ("browser", f.browser), ("cores", f.cores.map(String.init) ?? "System"),
                ("language", f.language ?? "System"),
                ("time zone", f.timezone.map { f.timezoneFollowsExit ? "\($0)（随代理出口）" : $0 } ?? "System"), ("since", day.string(from: f.since))]
    }

    /// `host:port` of a proxy written `scheme://host:port`: the site its password's ciphertext is made for. Nil when it
    /// is not written so.
    public static func proxySite(_ server: String) -> String? {
        parts(server).map { "\($0.host):\($0.port)" }
    }

    private static func parts(_ server: String) -> (scheme: String, host: String, port: Int)? {
        let text = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: /(http|https|socks4|socks5):\/\/(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.\-]+):(\d{1,5})/),
              let port = Int(match.3), port > 0, port < 65_536 else { return nil }
        return (String(match.1), String(match.2), port)
    }

    public static let fingerprintHint = "更换指纹将重新启动浏览器，已打开的标签按网址恢复，页面内未保存的内容会丢失，指纹与配置绑定，不随每次启动变化"
    public static let proxyHint = "更换代理立即生效，无需重新启动浏览器，代理密码以密文保存；使用时由凭据网关解密，明文只在服务的内存中"
    /// The exit's time zone differs from the one the running browser was started in.
    public static let restartHint = "时区随代理出口变化，将在浏览器下次启动时生效"
    public static let sealedWord = "password sealed"
    /// The name a proxy's password is sealed under.
    public static let proxyLabel = "browser/proxy"
}

/// The browser engine as the service has it (docs/browser-v0.md §7.2 第 6 条; `GET /browser/engine`).
public struct BrowserEngine: Sendable, Equatable, Decodable {
    public struct Offer: Sendable, Equatable {
        public let version: String
        public let bytes: Int64
        public let prerelease: Bool

        public init(version: String, bytes: Int64, prerelease: Bool = false) {
            self.version = version
            self.bytes = bytes
            self.prerelease = prerelease
        }
    }

    public struct PlaywrightOffer: Sendable, Equatable, Decodable {
        public let version: String
        public let bytes: Int64

        public init(version: String, bytes: Int64 = 0) {
            self.version = version
            self.bytes = bytes
        }

        private enum CodingKeys: String, CodingKey { case version, bytes }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(String.self, forKey: .version)
            bytes = max(0, (try? c.decodeIfPresent(Int64.self, forKey: .bytes)) ?? 0)
        }
    }

    public struct Settings: Sendable, Equatable, Decodable {
        public let includePrerelease: Bool

        public init(includePrerelease: Bool = false) {
            self.includePrerelease = includePrerelease
        }

        private enum CodingKeys: String, CodingKey { case includePrerelease }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            includePrerelease = (try? c.decodeIfPresent(Bool.self, forKey: .includePrerelease)) ?? false
        }
    }

    public struct Cached: Sendable, Equatable, Decodable {
        public let unusedCount: Int
        public let unusedBytes: Int64

        public init(unusedCount: Int = 0, unusedBytes: Int64 = 0) {
            self.unusedCount = max(0, unusedCount)
            self.unusedBytes = max(0, unusedBytes)
        }

        private enum CodingKeys: String, CodingKey { case unusedCount, unusedBytes }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            unusedCount = max(0, (try? c.decodeIfPresent(Int.self, forKey: .unusedCount)) ?? 0)
            unusedBytes = max(0, (try? c.decodeIfPresent(Int64.self, forKey: .unusedBytes)) ?? 0)
        }
    }

    /// The installed Camoufox's version; nil: none.
    public let camoufox: String?
    public let ready: Bool
    /// The Playwright in use, and whether it is the one that came with the app.
    public let playwright: String
    public let bundled: Bool
    public let update: BrowserEngineUpdate
    /// A newer build for the Firefox in use, since the last check.
    public let available: Offer?
    /// Paired Playwright upgrade required for `available`, when present (`#6027`).
    public let availablePlaywright: PlaywrightOffer?
    public let problem: String?
    /// Engine channel settings persisted on the daemon (`#6027`; nil on older daemons).
    public let settings: Settings?
    /// Unused cached engine copies on disk (`#6027`; nil on older daemons).
    public let cached: Cached?

    public var includePrerelease: Bool { settings?.includePrerelease ?? false }
    public var unusedCachedCount: Int { cached?.unusedCount ?? 0 }
    public var unusedCachedBytes: Int64 { cached?.unusedBytes ?? 0 }

    private enum Key: String, CodingKey { case camoufox, playwright, update, available, settings, cached }
    private enum Fox: String, CodingKey { case installed, ready }
    private enum Installed: String, CodingKey { case version }
    private enum Play: String, CodingKey { case version, active }
    private enum Available: String, CodingKey { case camoufox, playwright, problem }
    private enum OfferKey: String, CodingKey { case version, bytes, prerelease }

    public init(
        camoufox: String?,
        ready: Bool,
        playwright: String,
        bundled: Bool = true,
        update: BrowserEngineUpdate = BrowserEngineUpdate(running: false),
        available: Offer? = nil,
        availablePlaywright: PlaywrightOffer? = nil,
        problem: String? = nil,
        settings: Settings? = nil,
        cached: Cached? = nil
    ) {
        self.camoufox = camoufox
        self.ready = ready
        self.playwright = playwright
        self.bundled = bundled
        self.update = update
        self.available = available
        self.availablePlaywright = availablePlaywright
        self.problem = problem
        self.settings = settings
        self.cached = cached
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let fox = try? c.nestedContainer(keyedBy: Fox.self, forKey: .camoufox)
        camoufox = try? fox?.nestedContainer(keyedBy: Installed.self, forKey: .installed).decode(String.self, forKey: .version)
        ready = (try? fox?.decode(Bool.self, forKey: .ready)) ?? false
        let play = try? c.nestedContainer(keyedBy: Play.self, forKey: .playwright)
        playwright = (try? play?.decode(String.self, forKey: .version)) ?? ""
        bundled = ((try? play?.decode(String.self, forKey: .active)) ?? "bundled") == "bundled"
        update = (try? c.decode(BrowserEngineUpdate.self, forKey: .update)) ?? BrowserEngineUpdate(running: false)
        let a = try? c.nestedContainer(keyedBy: Available.self, forKey: .available)
        if let o = try? a?.nestedContainer(keyedBy: OfferKey.self, forKey: .camoufox), let version = try? o.decode(String.self, forKey: .version) {
            available = Offer(version: version, bytes: (try? o.decode(Int64.self, forKey: .bytes)) ?? 0, prerelease: (try? o.decode(Bool.self, forKey: .prerelease)) ?? false)
        } else {
            available = nil
        }
        if let pw = try? a?.decodeIfPresent(PlaywrightOffer.self, forKey: .playwright), !pw.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            availablePlaywright = pw
        } else {
            availablePlaywright = nil
        }
        problem = try? a?.decodeIfPresent(String.self, forKey: .problem)
        settings = try? c.decodeIfPresent(Settings.self, forKey: .settings)
        cached = try? c.decodeIfPresent(Cached.self, forKey: .cached)
    }
}

/// The version table (`GET /browser/engine/versions`; camoufox-versions/brief.md): every Camoufox build the service
/// works with, newest first, and the Playwright each goes with.
public struct BrowserEngineVersions: Sendable, Equatable, Decodable {
    public struct Row: Sendable, Equatable, Hashable, Identifiable, Decodable {
        /// The Playwright a build goes with.
        public enum Pair: Sendable, Equatable, Hashable {
            /// The one in use drives its Firefox: nothing else changes.
            case current
            /// This released playwright-core, installed with it.
            case version(String)
            /// None drives its Firefox: it cannot be installed.
            case none
        }

        public let version: String
        public let firefox: Int
        public let prerelease: Bool
        /// Milliseconds since 1970.
        public let publishedAt: Double
        public let bytes: Int64
        public let installed: Bool
        /// Locally cached on disk and ready for instant switching without re-downloading (`#6027`).
        public let cached: Bool
        public let playwright: Pair
        public let playwrightBytes: Int64?
        /// Why this build cannot be installed yet (e.g. `等 Camoufox 支持`, #1368 step 4); nil when installable or no special reason.
        public let reason: String?
        public var id: String { version }

        private enum Key: String, CodingKey { case version, firefox, prerelease, publishedAt, bytes, installed, cached, playwright, playwrightBytes, reason }

        public init(version: String, firefox: Int, prerelease: Bool = false, publishedAt: Double = 0, bytes: Int64 = 0, installed: Bool = false,
                    cached: Bool = false, playwright: Pair = .current, playwrightBytes: Int64? = nil, reason: String? = nil) {
            self.version = version; self.firefox = firefox; self.prerelease = prerelease; self.publishedAt = publishedAt
            self.bytes = bytes; self.installed = installed; self.cached = cached; self.playwright = playwright; self.playwrightBytes = playwrightBytes; self.reason = reason
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            version = try c.decode(String.self, forKey: .version)
            firefox = (try? c.decode(Int.self, forKey: .firefox)) ?? Int(version.split(separator: ".").first ?? "") ?? 0
            prerelease = (try? c.decode(Bool.self, forKey: .prerelease)) ?? false
            publishedAt = (try? c.decode(Double.self, forKey: .publishedAt)) ?? 0
            bytes = (try? c.decode(Int64.self, forKey: .bytes)) ?? 0
            installed = (try? c.decode(Bool.self, forKey: .installed)) ?? false
            cached = (try? c.decodeIfPresent(Bool.self, forKey: .cached)) ?? false
            switch (try? c.decodeIfPresent(String.self, forKey: .playwright)).flatMap({ $0 }) {
            case "current": playwright = .current
            case let v? where !v.isEmpty: playwright = .version(v)
            default: playwright = .none
            }
            playwrightBytes = (try? c.decodeIfPresent(Int64.self, forKey: .playwrightBytes)).flatMap { $0 }
            let rawReason = (try? c.decodeIfPresent(String.self, forKey: .reason)).flatMap { $0 }?.trimmingCharacters(in: .whitespacesAndNewlines)
            reason = rawReason?.isEmpty == false ? rawReason : nil
        }

        /// It can be installed or switched from the table: a Playwright goes with it, and it is not the one active.
        public var installable: Bool { !installed && playwright != .none }
    }

    public let rows: [Row]
    /// The Playwright in use.
    public let playwright: String
    public let bundled: Bool
    public let problem: String?
    /// Whether prerelease/beta builds are enabled on the daemon (`#6027`; nil on older daemons).
    public let includePrerelease: Bool?

    private enum Key: String, CodingKey { case rows, playwright, problem, includePrerelease }
    private enum Play: String, CodingKey { case version, active }

    public init(rows: [Row], playwright: String = "", bundled: Bool = true, problem: String? = nil, includePrerelease: Bool? = nil) {
        self.rows = rows; self.playwright = playwright; self.bundled = bundled; self.problem = problem; self.includePrerelease = includePrerelease
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        rows = (try? c.decode([Row].self, forKey: .rows)) ?? []
        let play = try? c.nestedContainer(keyedBy: Play.self, forKey: .playwright)
        playwright = (try? play?.decode(String.self, forKey: .version)) ?? ""
        bundled = ((try? play?.decode(String.self, forKey: .active)) ?? "bundled") == "bundled"
        problem = (try? c.decodeIfPresent(String.self, forKey: .problem)).flatMap { $0 }
        includePrerelease = try? c.decodeIfPresent(Bool.self, forKey: .includePrerelease)
    }

    /// Visible rows for the version table: when `includePrerelease` is false, shows only stable builds plus any installed/cached row (`#6027`).
    public func visibleRows(includePrerelease showPrerelease: Bool) -> [Row] {
        if showPrerelease { return rows }
        return rows.filter { !$0.prerelease || $0.installed || $0.cached }
    }
}

public enum BrowserEngineVersionsText {
    /// The `Playwright` column: `自带` (the bundled one in use), `当前` (one installed earlier, in use), a version, a reason (`等 Camoufox 支持`), or `—`.
    public static func playwright(_ row: BrowserEngineVersions.Row, bundled: Bool) -> String {
        switch row.playwright {
        case .current: return bundled ? "自带" : "当前"
        case .version(let v): return v
        case .none: return row.reason ?? "—"
        }
    }

    public static func channel(_ row: BrowserEngineVersions.Row) -> String { row.prerelease ? "预发布" : "正式" }

    public static func date(_ row: BrowserEngineVersions.Row) -> String {
        guard row.publishedAt > 0 else { return "" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: row.publishedAt / 1000))
    }

    /// Why a row cannot be installed; nil when it can.
    public static func refusal(_ row: BrowserEngineVersions.Row) -> String? {
        if row.installed { return "这是当前安装的版本" }
        if row.playwright == .none {
            if let reason = row.reason { return "\(reason)，暂不能安装" }
            return "没有能驱动 Firefox \(row.firefox) 的 Playwright 正式版，无法安装"
        }
        return nil
    }

    /// Action button label for the selected version row (`Switch…` when locally cached, `Install…` otherwise, `#6027`).
    public static func actionLabel(_ row: BrowserEngineVersions.Row?) -> String {
        row?.cached == true ? "Switch…" : "Install…"
    }

    /// Confirmation action button label (`Switch` vs `Install`).
    public static func confirmAction(_ row: BrowserEngineVersions.Row) -> String {
        row.cached ? "Switch" : "Install"
    }

    /// The confirmation's title.
    public static func confirmTitle(_ row: BrowserEngineVersions.Row) -> String {
        row.cached ? "切换到 Camoufox \(row.version)？" : "安装 Camoufox \(row.version)？"
    }

    /// The confirmation's words: how much is downloaded (or cached), whether Playwright changes with it,
    /// that the browser restarts, and that a pair failing its own check changes nothing.
    public static func confirm(_ row: BrowserEngineVersions.Row, bundled: Bool) -> String {
        var lines: [String] = []
        if row.cached {
            lines.append("本地已有缓存，直接切换无需重新下载")
            switch row.playwright {
            case .version(let v):
                lines.append("Playwright 会一起换成 \(v)（Firefox \(row.firefox)）")
            default:
                lines.append("Playwright 不变，继续使用\(bundled ? "应用自带的" : "当前的")版本")
            }
            if row.prerelease { lines.append("这是预发布版本") }
            lines.append("切换后浏览器会重启，标签页随后恢复")
            lines.append("自检未通过时不切换，继续使用原来的版本")
            return lines.joined(separator: "\n")
        }
        switch row.playwright {
        case .version(let v):
            let total = row.bytes + (row.playwrightBytes ?? 0)
            lines.append("下载约 \(BrowserEngineText.size(total))：Camoufox \(BrowserEngineText.size(row.bytes))，Playwright \(v)\(row.playwrightBytes.map { " " + BrowserEngineText.size($0) } ?? "")")
            lines.append("Playwright 会一起换成 \(v)（Firefox \(row.firefox)）")
        default:
            lines.append("下载约 \(BrowserEngineText.size(row.bytes))")
            lines.append("Playwright 不变，继续使用\(bundled ? "应用自带的" : "当前的")版本")
        }
        if row.prerelease { lines.append("这是预发布版本") }
        lines.append("装好后浏览器会重启，标签页随后恢复")
        lines.append("自检未通过时不切换，继续使用原来的版本")
        return lines.joined(separator: "\n")
    }
}

public struct BrowserEngineUpdate: Sendable, Equatable, Decodable {
    public let running: Bool
    public let phase: String?
    public let part: String?
    public let received: Int64?
    public let total: Int64?
    public let ok: Bool?
    public let error: String?
    /// The versions it is to install, by part (`camoufox`, `playwright`).
    public let to: [String: String]?
    /// `tabs`: fetched and checked, it waits for every tab to be closed before it is switched to.
    public let held: String?

    public init(running: Bool, phase: String? = nil, part: String? = nil, received: Int64? = nil, total: Int64? = nil, ok: Bool? = nil, error: String? = nil,
                to: [String: String]? = nil, held: String? = nil) {
        self.to = to
        self.held = held
        self.running = running
        self.phase = phase
        self.part = part
        self.received = received
        self.total = total
        self.ok = ok
        self.error = error
    }
}

public enum BrowserEngineText {
    public enum StepState: Sendable, Equatable { case done, now, waiting }

    /// The update's steps in order, as the box lists them.
    static let order: [(phase: String, word: String)] = [("download", "download"), ("verify", "checksum matches the release"),
                                                            ("unpack", "unpack"), ("check", "self-check: launch · resize · frames · tools"),
                                                            ("switch", "switch over, remove the old copy")]

    public static func steps(_ update: BrowserEngineUpdate) -> [(word: String, state: StepState)] {
        let at = order.firstIndex { $0.phase == update.phase } ?? 0
        return order.enumerated().map { index, step in (step.word, index < at ? .done : (index == at ? .now : .waiting)) }
    }

    /// A download's share, 0…1; nil outside one.
    public static func fraction(_ update: BrowserEngineUpdate) -> Double? {
        guard update.running, update.phase == "download", let received = update.received, let total = update.total, total > 0 else { return nil }
        return min(1, Double(received) / Double(total))
    }

    /// The status bar's word while an update runs: `download 62%`, `checksum`, `unpack`, `self-check`, `switching`.
    public static func progress(_ update: BrowserEngineUpdate) -> String? {
        guard update.running else { return nil }
        switch update.phase {
        case "download": return fraction(update).map { "download \(Int(($0 * 100).rounded(.down)))%" } ?? "download"
        case "verify": return "checksum"
        case "unpack": return "unpack"
        case "check": return "self-check"
        case "switch": return update.held == nil ? "switching" : "waiting for tabs to close"
        default: return "starting"
        }
    }

    /// Under the steps while a build waits for the tabs.
    public static let heldHint = "新版本已下载并通过自检，所有标签页关闭后自动切换，立即切换会重启浏览器，标签页随后恢复"

    /// What a check found: `156.0.1-beta.36 · 1.29 GB` (or includes paired Playwright when upgrading both, `#6027`); nil: nothing newer.
    public static func offer(_ engine: BrowserEngine) -> String? {
        guard let avail = engine.available else { return nil }
        if let pw = engine.availablePlaywright {
            let total = avail.bytes + pw.bytes
            return "\(avail.version) + PW \(short(pw.version)) · \(size(total))"
        }
        return "\(avail.version) · \(size(avail.bytes))"
    }

    /// Quiet summary line for unused cached engine copies (`#6027`).
    public static func cacheSummary(count: Int, bytes: Int64) -> String {
        "\(count) 个旧版本缓存 · \(size(bytes))"
    }

    public static let pruneConfirmTitle = "清理旧版本引擎缓存？"

    public static func pruneConfirmMessage(count: Int, bytes: Int64) -> String {
        "将删除 \(count) 个未使用的旧版 Camoufox / Playwright 缓存，释放约 \(size(bytes)) 磁盘空间\n不会删除任何浏览器 Cookie、登录态、指纹或 Profile 数据"
    }

    /// The box's `camoufox` row: the version installed, or `Not Installed`.
    public static func camoufox(_ engine: BrowserEngine) -> String {
        engine.camoufox ?? "Not Installed"
    }

    /// The version an update under way is installing (the row under it, `to`); nil outside one or before it is known.
    public static func target(_ engine: BrowserEngine) -> String? {
        guard engine.update.running, let next = engine.update.to?["camoufox"], next != engine.camoufox, next != "latest" else { return nil }
        return next
    }

    public static func playwright(_ engine: BrowserEngine) -> String {
        engine.bundled ? "\(short(engine.playwright)) (bundled)" : short(engine.playwright)
    }

    /// A version without a build's stamp after it: `1.64.0-alpha-1759292000` → `1.64.0-alpha`.
    public static func short(_ version: String) -> String {
        guard let match = version.firstMatch(of: /^(\d+\.\d+\.\d+(?:-[A-Za-z]+(?:\.\d+)?)?)-\d/) else { return version }
        return String(match.1)
    }

    /// The status bar's word about the engine, in amber: an update under way, or Camoufox not there yet.
    public static func status(_ engine: BrowserEngine?) -> String? {
        guard let engine else { return nil }
        if let progress = progress(engine.update) { return "engine: \(progress)" }
        return engine.camoufox == nil ? "Camoufox Not Installed" : nil
    }

    /// The settings' Environment page's line about the engine.
    public static func environment(_ engine: BrowserEngine?) -> StatusLine {
        guard let engine else { return StatusLine("Unknown", .busy) }
        if let progress = progress(engine.update) { return StatusLine("Updating: \(progress)", .busy) }
        guard let camoufox = engine.camoufox else { return StatusLine("Camoufox Not Installed · Chrome in Use", .warning) }
        return StatusLine("Camoufox \(camoufox) · Playwright \(short(engine.playwright))", .ok)
    }

    public static let environmentHint = "共享浏览器的引擎，在主窗口 Browser 页状态栏右端下载或更新；未安装时使用本机的 Google Chrome"

    public static func size(_ bytes: Int64) -> String {
        bytes >= 1_000_000_000 ? String(format: "%.2f GB", Double(bytes) / 1e9) : String(format: "%.0f MB", Double(bytes) / 1e6)
    }

    public static let hint = "两者成对更新，自检未通过时不切换，继续使用原版本并说明原因，切换成功后立即删除旧版本，磁盘上只保留一份"
    public static let missingHint = "下载完成前使用本机的 Chrome（无指纹与代理设置，页面以画面显示在此页），下载后的文件按官方公布的校验值核对"
}

extension DaemonClient {
    /// `GET /browser/identity`.
    public func browserIdentity() async throws -> BrowserIdentity {
        try decode(BrowserIdentity.self, try await dispatchCall("GET", "/browser/identity", timeout: BrowserTimeouts.request))
    }

    /// `PUT /browser/identity {fingerprint: "new"}`: another fingerprint; the browser starts again with its tabs.
    public func newFingerprint() async throws -> BrowserIdentity {
        try decode(BrowserIdentity.self, try await dispatchCall("PUT", "/browser/identity", json: ["fingerprint": "new"], timeout: BrowserTimeouts.open))
    }

    /// `PUT /browser/identity {fingerprint: {config}}`: a fingerprint brought from elsewhere (a JSON object of Camoufox's
    /// properties); the browser starts again with its tabs.
    public func importFingerprint(json: Data) async throws -> BrowserIdentity {
        guard let config = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let body = try? JSONSerialization.data(withJSONObject: ["fingerprint": ["config": config]]) else {
            throw DaemonError.decoding("所选文件不是一组 Camoufox 的属性（JSON 对象）")
        }
        return try decode(BrowserIdentity.self, try await dispatchCall("PUT", "/browser/identity", body: body, timeout: BrowserTimeouts.open))
    }

    /// `PUT /browser/identity {proxy}`: in force at once; nil: straight out.
    public func setProxy(_ proxy: BrowserProxyRequest?) async throws -> BrowserIdentity {
        struct Body: Encodable {
            let proxy: BrowserProxyRequest?
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: Key.self)
                if let proxy { try c.encode(proxy, forKey: .proxy) } else { try c.encodeNil(forKey: .proxy) }
            }
            enum Key: String, CodingKey { case proxy }
        }
        return try decode(BrowserIdentity.self, try await dispatchCall("PUT", "/browser/identity", json: Body(proxy: proxy), timeout: BrowserTimeouts.identity))
    }

    /// `GET /browser/engine` (`check`: asks what could be installed first).
    public func browserEngine(check: Bool = false) async throws -> BrowserEngine {
        try decode(BrowserEngine.self, try await dispatchCall("GET", "/browser/engine" + (check ? "?check=1" : ""), timeout: BrowserTimeouts.open))
    }

    /// `POST /browser/engine/update`: starts it; its progress is in `browserEngine().update`.
    public func updateEngine(camoufox: String) async throws {
        _ = try await dispatchCall("POST", "/browser/engine/update", json: ["camoufox": camoufox], timeout: BrowserTimeouts.open)
    }

    /// `GET /browser/engine/versions`: the version table. Asks GitHub and npm; the first time it reads a few
    /// playwright-core packages for the Firefox they drive, so it is given time.
    public func engineVersions() async throws -> BrowserEngineVersions {
        try decode(BrowserEngineVersions.self, try await dispatchCall("GET", "/browser/engine/versions", timeout: 120))
    }

    /// `POST /browser/engine/update {camoufox, playwright?}`: one row of the table; `playwright` nil: the one in use stays.
    public func installEngine(camoufox: String, playwright: String?) async throws {
        var body = ["camoufox": camoufox]
        if let playwright { body["playwright"] = playwright }
        _ = try await dispatchCall("POST", "/browser/engine/update", json: body, timeout: BrowserTimeouts.open)
    }

    /// `POST /browser/engine/switch`: the build that waits for the tabs to be closed, switched to now.
    public func switchEngineNow() async throws {
        _ = try await dispatchCall("POST", "/browser/engine/switch", json: [String: String](), timeout: BrowserTimeouts.open)
    }

    /// `PUT /browser/engine/settings { includePrerelease }`: updates prerelease channel preference (`#6027`).
    public func setEngineSettings(includePrerelease: Bool) async throws {
        _ = try await dispatchCall("PUT", "/browser/engine/settings", json: ["includePrerelease": includePrerelease], timeout: BrowserTimeouts.request)
    }

    /// `POST /browser/engine/prune`: removes unused cached engine copies without touching Cookie/Fingerprint/Profile (`#6027`).
    public func pruneEngineCache() async throws {
        _ = try await dispatchCall("POST", "/browser/engine/prune", json: [String: String](), timeout: BrowserTimeouts.open)
    }

    public func cancelEngineUpdate() async throws {
        _ = try await dispatchCall("POST", "/browser/engine/cancel", json: [String: String](), timeout: BrowserTimeouts.request)
    }

    /// `POST /browser/identity/restart`: the browser again with what it would be given now; its tabs come back.
    public func restartBrowser() async throws -> BrowserIdentity {
        try decode(BrowserIdentity.self, try await dispatchCall("POST", "/browser/identity/restart", json: [String: String](), timeout: BrowserTimeouts.open))
    }
}

/// What the identity and engine box asks of the service; `DaemonClient` conforms, the design preview has a made-up one.
public protocol BrowserIdentityService: Sendable {
    func browserIdentity() async throws -> BrowserIdentity
    func newFingerprint() async throws -> BrowserIdentity
    func importFingerprint(json: Data) async throws -> BrowserIdentity
    func setProxy(_ proxy: BrowserProxyRequest?) async throws -> BrowserIdentity
    func browserEngine(check: Bool) async throws -> BrowserEngine
    func updateEngine(camoufox: String) async throws
    func engineVersions() async throws -> BrowserEngineVersions
    func installEngine(camoufox: String, playwright: String?) async throws
    func setEngineSettings(includePrerelease: Bool) async throws
    func pruneEngineCache() async throws
    func cancelEngineUpdate() async throws
    func switchEngineNow() async throws
    func restartBrowser() async throws -> BrowserIdentity
}

extension DaemonClient: BrowserIdentityService {}

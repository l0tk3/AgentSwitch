import Foundation

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    /// The one session every client shares unless it is given a transport of its own. The app makes a client each time
    /// it needs one (AppModel.client), several a second: a session each meant a new connection for every request.
    public static let shared = URLSessionTransport()

    let session: URLSession

    public init(timeout: TimeInterval = 5) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.connectionProxyDictionary = [:]   // loopback only; never through a system proxy
        session = URLSession(configuration: config)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DaemonError.unreachable("非 HTTP 响应") }
        return (data, http)
    }
}

public enum DaemonError: LocalizedError, Equatable, Sendable {
    case unreachable(String)
    case http(status: Int, message: String)
    /// 404 on a management route: the bundled daemon predates it (or remote mode is off).
    case notSupported(String)
    /// 404 with `code: "gone"`: the route is there, what it was asked about is no more (a terminal's Retry).
    case gone(String)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .unreachable(let why): return "无法连接服务：\(why)"
        case .http(let status, let message): return "服务返回 \(status)：\(message)"
        case .notSupported(let path): return "服务不支持 \(path)（404）：内置服务版本较旧，或 iPhone 连接已关闭。"
        case .gone(let path): return "已经不在了：\(path)"
        case .decoding(let why): return "无法解析服务的响应：\(why)"
        }
    }

    /// A refused request (400, 403, 409) in the daemon's own words, without the status; anything else as described.
    public var reason: String {
        if case .http(let status, let message) = self, (400..<500).contains(status) { return message }
        return errorDescription ?? ""
    }
}

/// What the service answered with, and the version to ask with next time (its `ETag`; nil when it names none).
public struct Versioned<Value: Sendable>: Sendable {
    public let value: Value
    public let version: String?

    public init(value: Value, version: String?) {
        self.value = value
        self.version = version
    }
}

/// Client of the daemon's loopback listener: the management routes only the Mac app uses (app-v0 §2).
public struct DaemonClient: Sendable {
    public let baseURL: URL
    /// Internal (not private) for the Dispatch routes' multipart, download and event-stream requests (Dispatch/).
    let transport: HTTPTransport
    /// The local API's token (daemon api/localAuth.ts): `$AGENTSWITCH_HOME/local-token`, written by the daemon on
    /// start-up. Read on every call, so a client made before the daemon's first start still gets it.
    private let tokenFile: URL?
    /// Which browser the browser routes are asked of (docs/profiles-v0.md §5.2): empty for the shared one; for a
    /// profile's own, `/profile-browser/<key>`, put before every `/browser/…` address (the engine's aside: it is one
    /// for all of them).
    public private(set) var browserPrefix = ""

    /// The same client, its browser routes those of profile `key`'s own browser; nil: the shared browser's.
    public func forBrowser(_ key: String?) -> DaemonClient {
        var copy = self
        copy.browserPrefix = key.map { "/profile-browser/\(Self.segment($0))" } ?? ""
        return copy
    }

    /// Which node the routes are asked of (docs/mesh-v0.md §5.2): empty for this Mac's own service; for another node
    /// this Mac is paired with, `/nodes/<id>`, put before every address — this Mac's service passes the request on to
    /// that node as it is and hands back its answer, streams included.
    public private(set) var nodePrefix = ""

    /// The same client, its routes those of node `id`; nil: this Mac's own. `device`: this Mac's device at that node,
    /// which its screens there are named after (TerminalSizeHolder.screen).
    public func onNode(_ id: String?, as device: String? = nil) -> DaemonClient {
        var copy = self
        copy.nodePrefix = id.map { "/nodes/\(Self.segment($0))" } ?? ""
        copy.nodeId = id
        copy.screenOwner = id.map { id in device.flatMap { $0.isEmpty ? nil : $0 } ?? id }
        return copy
    }

    /// The node whose routes these are (`onNode`); nil: this Mac's own.
    public private(set) var nodeId: String?

    /// What this Mac's screens on the node's terminals and tabs are named after; nil on this Mac's own service.
    public private(set) var screenOwner: String?

    /// True when the routes are another node's.
    public var isRemote: Bool { !nodePrefix.isEmpty }

    /// The nodes key (daemon nodes/book.ts): beside the local token, `nodes/key`. The routes that act on another node
    /// ask for it as well as the token; it is shown to those routes only.
    public static let nodesKeyHeader = "x-agentswitch-nodes"
    private var nodesKeyFile: URL? { tokenFile?.deletingLastPathComponent().appendingPathComponent("nodes").appendingPathComponent("key") }

    public init(port: Int, transport: HTTPTransport = URLSessionTransport.shared, tokenFile: URL? = nil) {
        baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.transport = transport
        self.tokenFile = tokenFile
    }

    public static let tokenFileName = "local-token"

    /// A one-time link that opens the web console signed in (valid for a minute, used once; never the token itself).
    /// `next`: the console page to land on (a `/ui/…` path; the daemon ignores anything else), e.g. the terminal page.
    public func consoleLink(next: String? = nil) async throws -> URL {
        struct Link: Decodable { let path: String }
        let query = next.flatMap { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) }.map { "?next=\($0)" } ?? ""
        let link = try decode(Link.self, try await call("POST", "/local/console-link" + query, body: Data("{}".utf8)))
        guard let url = URL(string: baseURL.absoluteString + link.path) else { throw DaemonError.decoding("console link \(link.path)") }
        return url
    }

    public func health() async throws -> Health {
        try decode(Health.self, try await call("GET", "/healthz"))
    }

    /// `POST /pairing`: a one-time code (8 Crockford base32, 5 minutes, one use). `back`: another node that pairs with
    /// it and offers itself in return is used back (docs/mesh-v0.md §2.2); a phone has nothing to offer either way.
    public func createPairing(back: Bool = true) async throws -> Pairing {
        try decode(Pairing.self, try await call("POST", "/pairing", body: Data((back ? "{}" : #"{"back":false}"#).utf8)))
    }

    public func devices() async throws -> [Device] {
        let data = try await call("GET", "/devices")
        do { return try Device.decodeList(data) } catch { throw DaemonError.decoding(String(describing: error)) }
    }

    public func revokeDevice(id: String) async throws {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.~"))) ?? id
        _ = try await call("DELETE", "/devices/\(escaped)")
    }

    public func remoteInfo() async throws -> RemoteInfo {
        try decode(RemoteInfo.self, try await call("GET", "/remote/info"))
    }

    /// `GET /settings/workdir` (control-v0 §2).
    public func workDir() async throws -> WorkDirSettings {
        try decode(WorkDirSettings.self, try await call("GET", "/settings/workdir"))
    }

    /// `PUT /settings/workdir {path}` (local only): the daemon checks the folder and creates it; a 400 says why not.
    public func saveWorkDir(_ update: WorkDirUpdate) async throws {
        _ = try await call("PUT", "/settings/workdir", body: try JSONEncoder().encode(update))
    }

    /// `GET /quota`: the daemon's cached readings (it reads again once they are a minute old). `refresh`: read every
    /// provider now (`?refresh=1`).
    public func quota(refresh: Bool = false) async throws -> [QuotaReading] {
        let data = try await call("GET", refresh ? "/quota?refresh=1" : "/quota")
        do { return try QuotaReading.decodeList(data) } catch { throw DaemonError.decoding(String(describing: error)) }
    }

    // MARK: the Live Activity (assistant-v0 §4)

    /// `GET /live`: what the menu bar's Live Activity shows.
    public func live() async throws -> LiveSnapshot {
        try decode(LiveSnapshot.self, try await call("GET", "/live"))
    }

    /// Allow or deny the terminal's permission request a row waits for (`POST /terminals/:id/permissions/:pid`).
    public func decide(_ row: LiveSnapshot.Row, allow: Bool) async throws {
        guard case .decide(let id, _, _, _)? = row.ask else { return }
        _ = try await call("POST", "/terminals/\(Self.segment(row.id))/permissions/\(Self.segment(id))",
                           body: try JSONEncoder().encode(["decision": allow ? "allow" : "deny"]))
    }

    /// The held terminals' programs ended, answered once they have (docs/terminal-v0.md §10): Quit with Keep Terminals
    /// Running turned off after the service started holding them. How many there were.
    @discardableResult
    public func endHeldTerminals() async throws -> Int {
        struct Ended: Decodable { let ended: Int }
        // Each program is given the service's kill grace and a moment more, all at once.
        return try JSONDecoder().decode(Ended.self, from: try await call("POST", "/terminals/held/end", timeout: 15)).ended
    }

    /// How many held terminals run, answered once the ones the service is still taking up are listed (review #4098:
    /// `GET /terminals` lists only those taken up so far). Asked before a new Local port.
    public func heldTerminalsRunning() async throws -> Int {
        struct Held: Decodable { let running: Int }
        return try JSONDecoder().decode(Held.self, from: try await call("GET", "/terminals/held", timeout: 30)).running
    }

    static func segment(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.~"))) ?? id
    }

    // MARK: plumbing

    /// A request to `path` with the local token (read afresh: the daemon may have written it since).
    func request(_ method: String, _ path: String) -> URLRequest {
        let scoped = !browserPrefix.isEmpty && path.hasPrefix("/browser/") && !path.hasPrefix("/browser/engine")
        let full = nodePrefix + (scoped ? browserPrefix : "") + path
        var request = URLRequest(url: URL(string: baseURL.absoluteString + full) ?? baseURL)
        request.httpMethod = method
        // Another node's, through this Mac's service: the session's 5 s is too short over a slow link (user #801).
        if isRemote { request.timeoutInterval = Self.remoteTimeout }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if full.hasPrefix("/nodes"), let nodesKeyFile, let key = try? String(contentsOf: nodesKeyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            request.setValue(key, forHTTPHeaderField: Self.nodesKeyHeader)
        }
        if let tokenFile, let token = try? String(contentsOf: tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// `timeout`: for a call the service answers only after work of its own (a subscription fetched, nodes tried);
    /// otherwise the session's short one. `refused`: what a refusal with more in it than words is thrown as.
    func call(_ method: String, _ path: String, body: Data? = nil, timeout: TimeInterval? = nil, refused: ((Int, Data) -> Error?)? = nil) async throws -> Data {
        guard URL(string: baseURL.absoluteString + path) != nil else { throw DaemonError.unreachable("无效路径 \(path)") }
        var request = request(method, path)
        if let timeout { request.timeoutInterval = isRemote ? max(timeout, Self.remoteTimeout) : timeout }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await answer(to: request)
        if let error = refused?(response.statusCode, data) { throw error }
        return try DaemonClient.body(data, response, of: "\(method) \(path)")
    }

    /// `GET path`, unless the service still has the list under `version` (`If-None-Match`): nil then, a 304 with
    /// nothing sent. A service that names no version answers whole each time.
    func callUnlessUnchanged(_ path: String, version: String?) async throws -> Versioned<Data>? {
        guard URL(string: baseURL.absoluteString + path) != nil else { throw DaemonError.unreachable("无效路径 \(path)") }
        var request = request("GET", path)
        // The service decides; nothing kept by the session answers in its place.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let version { request.setValue(version, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await answer(to: request)
        if response.statusCode == 304 { return nil }
        return Versioned(value: try DaemonClient.body(data, response, of: "GET \(path)"), version: response.value(forHTTPHeaderField: "ETag"))
    }

    /// The least a call to another node waits (docs/mesh-v0.md §5.2 慢网络): the service itself waits longer on a link
    /// whose round trip is long, and says a node is gone only after it failed three times running.
    public static let remoteTimeout: TimeInterval = 20

    private func answer(to request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as URLError where error.code == .timedOut && isRemote && ["GET", "HEAD"].contains(request.httpMethod ?? "GET") {
            // A read from another node that timed out is asked once more; a change is never sent twice.
            return try await retried(request)
        } catch let error as DaemonError {
            throw error
        } catch {
            throw DaemonError.unreachable("\(baseURL.host() ?? "127.0.0.1"):\(baseURL.port ?? 0) \(error.localizedDescription)")
        }
    }

    private func retried(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as DaemonError {
            throw error
        } catch {
            throw DaemonError.unreachable("\(baseURL.host() ?? "127.0.0.1"):\(baseURL.port ?? 0) \(error.localizedDescription)")
        }
    }

    private static func body(_ data: Data, _ response: HTTPURLResponse, of what: String) throws -> Data {
        switch response.statusCode {
        case 200..<300: return data
        case 404 where DaemonClient.jsonError(data) == nil: throw DaemonError.notSupported(what)
        case 404 where (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String == "gone": throw DaemonError.gone(what)
        default: throw DaemonError.http(status: response.statusCode, message: DaemonClient.errorMessage(data))
        }
    }

    /// The daemon answers errors as `{error: string | issues}`; a route that does not exist gets Hono's plain-text 404.
    static func jsonError(_ data: Data) -> Any? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"]
    }

    static func errorMessage(_ data: Data) -> String {
        if let error = jsonError(data) {
            if let text = error as? String { return text }
            if let json = try? JSONSerialization.data(withJSONObject: error), let text = String(data: json, encoding: .utf8) { return text }
        }
        let text = String(decoding: data.prefix(300), as: UTF8.self)
        return text.isEmpty ? emptyErrorMessage : text
    }

    /// `errorMessage` of an answer without a body.
    static let emptyErrorMessage = "（无内容）"

    func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch {
            throw DaemonError.decoding(String(describing: error))
        }
    }
}

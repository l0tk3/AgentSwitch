import Foundation
import Network

// MARK: - WebSocket Transport Abstraction (Zero Third-Party Dependencies, Rev 5 §2.1)

public protocol EdgeTunnelWebSocket: Sendable {
    func sendBinary(_ data: Data) async throws
    func receiveBinary() async throws -> Data
    func close(code: URLSessionWebSocketTask.CloseCode, reason: String?)
}

/// Per-task delegate awaiting true HTTP `101 Switching Protocols` completion while preserving
/// session-level `PinnedTrustDelegate` certificate pinning and blocking all HTTP redirects (#7939 I3).
private final class WebSocketHandshakeDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let shot: SingleShotContinuation<Void>

    init(shot: SingleShotContinuation<Void>) {
        self.shot = shot
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        shot.finish(.success(()))
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        shot.finish(.failure(EdgeFailure(.edgeConflict, localDetail: "WebSocket closed during handshake (\(closeCode.rawValue))")))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            shot.finish(.failure(error))
        } else {
            shot.finish(.failure(EdgeFailure(.edgeConflict, localDetail: "WebSocket completed without opening")))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Native `URLSessionWebSocketTask` wrapper backed by `PinnedSessionTransport`'s TLS-pinned `URLSession`.
public final class URLSessionEdgeTunnelWebSocket: EdgeTunnelWebSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let closedBox = LockedBox(false)

    /// Starts the WebSocket task and awaits true HTTP `101 Switching Protocols` completion (bounded by `timeoutSec`).
    /// Rejects HTTP 403/404, TLS pin mismatches, refused connections, and blackhole handshakes BEFORE returning (#7939 I3).
    public static func connect(
        task: URLSessionWebSocketTask,
        timeoutSec: TimeInterval = Double(EdgeTunnelConstants.attachTimeoutMs) / 1000.0
    ) async throws -> URLSessionEdgeTunnelWebSocket {
        task.maximumMessageSize = EdgeTunnelConstants.maxWsMessageBytes
        let shot = SingleShotContinuation<Void>()
        let delegate = WebSocketHandshakeDelegate(shot: shot)
        task.delegate = delegate
        let clampedTimeout = max(0.05, min(timeoutSec, Double(EdgeTunnelConstants.attachTimeoutMs) / 1000.0))

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    shot.install(cont)
                    if Task.isCancelled {
                        if shot.finish(.failure(CancellationError())) {
                            task.cancel(with: .goingAway, reason: nil)
                        }
                        return
                    }
                    let timerQueue = DispatchQueue(label: "com.agentswitch.edge.tunnel.ws.handshake")
                    timerQueue.asyncAfter(deadline: .now() + clampedTimeout) {
                        if shot.finish(.failure(EdgeFailure(.edgeExpired, localDetail: "WebSocket 101 handshake timed out"))) {
                            task.cancel(with: .goingAway, reason: Data("attach_timeout".utf8))
                        }
                    }
                    task.resume()
                }
            } onCancel: {
                if shot.finish(.failure(CancellationError())) {
                    task.cancel(with: .goingAway, reason: nil)
                }
            }
        } catch {
            task.cancel(with: .goingAway, reason: nil)
            throw error
        }

        return URLSessionEdgeTunnelWebSocket(alreadyOpenedTask: task)
    }

    private init(alreadyOpenedTask task: URLSessionWebSocketTask) {
        self.task = task
        self.task.maximumMessageSize = EdgeTunnelConstants.maxWsMessageBytes
    }

    public init(task: URLSessionWebSocketTask) {
        self.task = task
        self.task.maximumMessageSize = EdgeTunnelConstants.maxWsMessageBytes
        self.task.resume()
    }

    public func sendBinary(_ data: Data) async throws {
        guard !closedBox.withLock({ $0 }) else {
            throw CancellationError()
        }
        try await task.send(.data(data))
    }

    public func receiveBinary() async throws -> Data {
        while true {
            guard !closedBox.withLock({ $0 }) else {
                throw CancellationError()
            }
            let message = try await task.receive()
            switch message {
            case .data(let data):
                return data
            case .string:
                // Binary protocol ONLY (§2.2): reject text frames with protocol error
                close(code: .protocolError, reason: "text_frame_not_allowed")
                throw EdgeTunnelMuxCodecError.invalidControlPayload
            @unknown default:
                close(code: .protocolError, reason: "unknown_ws_message")
                throw EdgeTunnelMuxCodecError.invalidControlPayload
            }
        }
    }

    public func close(code: URLSessionWebSocketTask.CloseCode, reason: String?) {
        let shouldClose = closedBox.withLock { closed -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        let reasonData = reason.map { Data($0.utf8) }
        task.cancel(with: code, reason: reasonData)
    }

    deinit {
        close(code: .goingAway, reason: nil)
    }
}

// MARK: - Phone-Only Tunnel Control & WebSocket API Protocol (Rev 5 §3.2)

public protocol EdgeTunnelAPI: Sendable {
    func edgeTunnelAccept(tunnelId: String, body: EdgeTunnelAcceptBody) async throws -> EdgeTunnelAcceptReply
    func edgeTunnelClose(tunnelId: String, body: EdgeTunnelCloseBody) async throws -> EdgeTunnelCloseReply
    func edgeTunnelOpenWebSocket(
        tunnelId: String,
        attachToken: String,
        pairingEpoch: String,
        networkEpoch: String,
        wsPath: String
    ) async throws -> any EdgeTunnelWebSocket
}

extension AgentSwitchAPI: EdgeTunnelAPI {
    public func edgeTunnelAccept(tunnelId: String, body: EdgeTunnelAcceptBody) async throws -> EdgeTunnelAcceptReply {
        try await post(["edge", "tunnels", tunnelId, "accept"], body: body)
    }

    public func edgeTunnelClose(tunnelId: String, body: EdgeTunnelCloseBody) async throws -> EdgeTunnelCloseReply {
        try await post(["edge", "tunnels", tunnelId, "close"], body: body)
    }

    /// Opens a TLS-pinned `wss://` WebSocket to `/edge/tunnel/ws` with `attachToken` strictly in
    /// `X-Edge-Tunnel-Token` HTTP header (NEVER in URL query string, Rev 5 §1.2 & §2.1).
    /// Strictly validates `wsPath == "/edge/tunnel/ws"` and awaits HTTP `101 Switching Protocols` (#7939 I3).
    public func edgeTunnelOpenWebSocket(
        tunnelId: String,
        attachToken: String,
        pairingEpoch: String,
        networkEpoch: String,
        wsPath: String
    ) async throws -> any EdgeTunnelWebSocket {
        guard wsPath == "/edge/tunnel/ws" else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "wsPath must be exactly /edge/tunnel/ws")
        }
        guard let pinned = transport as? PinnedSessionTransport else {
            throw EdgeFailure(.edgeInternalError, localDetail: "WebSocket requires PinnedSessionTransport")
        }
        let lease = try await endpoints.lease()
        let httpUrl = lease.endpoint.url(["edge", "tunnel", "ws"], query: [])
        guard var components = URLComponents(url: httpUrl, resolvingAgainstBaseURL: false) else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "invalid tunnel WebSocket URL")
        }
        // Strictly clear any query/fragment so no secret can ever leak into URL
        components.query = nil
        components.fragment = nil
        if components.scheme?.lowercased() == "https" {
            components.scheme = "wss"
        } else if components.scheme?.lowercased() == "http" {
            components.scheme = "ws"
        }
        guard let wsUrl = components.url else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "invalid wss URL")
        }
        var req = URLRequest(
            url: wsUrl,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Double(EdgeTunnelConstants.attachTimeoutMs) / 1000.0
        )
        if let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue(tunnelId, forHTTPHeaderField: "X-Edge-Tunnel-Id")
        req.setValue(attachToken, forHTTPHeaderField: "X-Edge-Tunnel-Token")
        req.setValue(pairingEpoch, forHTTPHeaderField: "X-Edge-Pairing-Epoch")
        req.setValue(networkEpoch, forHTTPHeaderField: "X-Edge-Network-Epoch")
        let wsTask = pinned.webSocket(req, maxMessageSize: EdgeTunnelConstants.maxWsMessageBytes)
        return try await URLSessionEdgeTunnelWebSocket.connect(
            task: wsTask,
            timeoutSec: Double(EdgeTunnelConstants.attachTimeoutMs) / 1000.0
        )
    }
}

// MARK: - LAN TCP Stream Transport Abstraction (Physical Wi-Fi + Connected Peer Verification, Rev 5 §1.5)

public protocol EdgeTunnelStreamConnection: Sendable {
    var connectedIp: String { get }
    var connectedPort: Int { get }
    func write(_ data: Data) async throws
    func sendHalfClose() async throws
    func read(maxLength: Int) async throws -> (data: Data, isEOF: Bool)
    func cancel()
}

public protocol EdgeTunnelDialer: Sendable {
    func dial(
        target: EdgeTunnelDialTarget,
        timeoutSec: TimeInterval,
        onPolicyDenied: @escaping @Sendable () -> Void
    ) async -> Result<any EdgeTunnelStreamConnection, EdgeTunnelOpenErrCode>
}

/// Production `NWConnection` dialer enforcing explicit interface binding (`.wifi(localIp:)` for Wi-Fi LAN,
/// `.hotspot(localIp:)` with `requiredLocalEndpoint` + prohibited `.cellular` for Personal Hotspot LAN, and
/// `.defaultRoute` with `preferNoProxies = true` for authorized public targets, `#8076`, `#8485`, `#8533`),
/// post-connect `EdgeSSRF.verifyConnectedPeer` for ALL targets (`#8083 #3`), and `SHUT_WR` half-close.
public final class NWEdgeTunnelDialer: EdgeTunnelDialer, Sendable {
    public init() {}

    public func dial(
        target: EdgeTunnelDialTarget,
        timeoutSec: TimeInterval,
        onPolicyDenied: @escaping @Sendable () -> Void
    ) async -> Result<any EdgeTunnelStreamConnection, EdgeTunnelOpenErrCode> {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(target.port)) else {
            return .failure(.aclDenied)
        }
        let effectiveBinding: EdgeFieldDialBinding = target.isTestLoopback ? .defaultRoute : target.dialBinding
        let params: NWParameters
        do {
            params = try EdgeFieldClient.makeFieldTCPParameters(binding: effectiveBinding)
        } catch {
            return .failure(.wifiUnavailable)
        }
        let queue = DispatchQueue(label: "com.agentswitch.edge.tunnel.stream")
        let conn = NWConnection(host: NWEndpoint.Host(target.pinnedIp), port: nwPort, using: params)
        let deadline = ContinuousClock.now + .milliseconds(max(100, Int((min(timeoutSec, EdgeTunnelConstants.openConnectTimeoutSec) * 1000).rounded())))

        let connectOutcome: EdgeFieldClient.ConnectOutcome
        do {
            connectOutcome = try await EdgeFieldClient.waitForConnectOutcome(conn: conn, queue: queue, deadline: deadline)
        } catch is CancellationError {
            conn.cancel()
            return .failure(.timeout)
        } catch {
            conn.cancel()
            return .failure(.internal)
        }

        switch connectOutcome {
        case .ready:
            break
        case .failed(let status, let policyDenied, _):
            conn.cancel()
            if policyDenied {
                onPolicyDenied()
                return .failure(.permDenied)
            }
            switch status {
            case "refused": return .failure(.refused)
            case "timeout": return .failure(.timeout)
            case "unreachable": return .failure(.unreachable)
            case "vpn_lockdown": return .failure(.vpnLockdown)
            case "wifi_unavailable": return .failure(.wifiUnavailable)
            default: return .failure(.unreachable)
            }
        }

        // Mandatory post-connect peer verification BEFORE replying OPEN_OK or forwarding a single byte (§1.5)
        do {
            let verifiedIp = try EdgeSSRF.verifyConnectedPeer(
                connection: conn,
                expectedIp: target.pinnedIp,
                expectedPort: target.port
            )
            return .success(NWEdgeTunnelStreamConnection(conn: conn, connectedIp: verifiedIp, connectedPort: target.port))
        } catch {
            conn.cancel()
            return .failure(.aclDenied)
        }
    }
}

/// Live LAN TCP stream wrapper around `NWConnection` with strict half-close (`SHUT_WR`) and zero-leak cancel.
public final class NWEdgeTunnelStreamConnection: EdgeTunnelStreamConnection, @unchecked Sendable {
    private let conn: NWConnection
    public let connectedIp: String
    public let connectedPort: Int
    private let cancelledBox = LockedBox(false)

    public init(conn: NWConnection, connectedIp: String, connectedPort: Int) {
        self.conn = conn
        self.connectedIp = connectedIp
        self.connectedPort = connectedPort
    }

    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        if cancelledBox.withLock({ $0 }) { throw CancellationError() }
        let shot = SingleShotContinuation<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                shot.install(cont)
                if Task.isCancelled || cancelledBox.withLock({ $0 }) {
                    shot.finish(.failure(CancellationError()))
                    return
                }
                conn.send(content: data, completion: .contentProcessed { err in
                    if let err {
                        shot.finish(.failure(err))
                    } else {
                        shot.finish(.success(()))
                    }
                })
            }
        } onCancel: {
            if shot.finish(.failure(CancellationError())) {
                self.cancel()
            }
        }
    }

    /// Sends TCP FIN (`SHUT_WR`) without tearing down the reverse read half (§2.2).
    public func sendHalfClose() async throws {
        if cancelledBox.withLock({ $0 }) { throw CancellationError() }
        let shot = SingleShotContinuation<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                shot.install(cont)
                if Task.isCancelled || cancelledBox.withLock({ $0 }) {
                    shot.finish(.failure(CancellationError()))
                    return
                }
                conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { err in
                    if let err {
                        shot.finish(.failure(err))
                    } else {
                        shot.finish(.success(()))
                    }
                })
            }
        } onCancel: {
            if shot.finish(.failure(CancellationError())) {
                self.cancel()
            }
        }
    }

    public func read(maxLength: Int) async throws -> (data: Data, isEOF: Bool) {
        let cap = max(1, min(maxLength, EdgeTunnelConstants.maxFramePayload))
        if cancelledBox.withLock({ $0 }) { throw CancellationError() }
        let shot = SingleShotContinuation<(Data, Bool)>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, Bool), Error>) in
                shot.install(cont)
                if Task.isCancelled || cancelledBox.withLock({ $0 }) {
                    shot.finish(.failure(CancellationError()))
                    return
                }
                conn.receive(minimumIncompleteLength: 1, maximumLength: cap) { data, _, isComplete, err in
                    if let err {
                        // Graceful peer reset after EOF still delivers any trailing bytes first
                        if let data, !data.isEmpty {
                            shot.finish(.success((data, true)))
                        } else if isComplete {
                            shot.finish(.success((Data(), true)))
                        } else {
                            shot.finish(.failure(err))
                        }
                        return
                    }
                    shot.finish(.success((data ?? Data(), isComplete)))
                }
            }
        } onCancel: {
            if shot.finish(.failure(CancellationError())) {
                self.cancel()
            }
        }
    }

    public func cancel() {
        let shouldCancel = cancelledBox.withLock { c -> Bool in
            if c { return false }
            c = true
            return true
        }
        if shouldCancel {
            conn.cancel()
        }
    }

    deinit {
        cancel()
    }
}

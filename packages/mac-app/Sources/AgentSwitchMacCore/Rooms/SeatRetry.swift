import Foundation

/// Retry of members' failed turns (docs/terminal-v0.md, review #4301): `POST /terminals/:id/retry` with the session and
/// the failure the screen showed. The service looks at both, and at the input box, right before it types; what it
/// refuses is said by name. Never `/input` in its place: that types whatever is there.
public enum SeatRetry {
    public static let tooOld = "它那台 Mac 的服务版本较旧，请先更新"
    public static let gone = "它的终端已经不在了"

    /// One after another, all by the client given; nil when every one was taken, else who was not and why, those it is
    /// not known of first. Remote seats route through `POST /rooms/:id/seats/:handle/retry` (`#6229`).
    public static func run(_ seats: [RoomSeat], room: String? = nil, client: DaemonClient) async -> String? {
        var refused: [(why: String, who: [String])] = [], unsure: [String] = []
        func refuse(_ handle: String, _ why: String) {
            if let i = refused.firstIndex(where: { $0.why == why }) { refused[i].who.append("@" + handle) } else { refused.append((why, ["@" + handle])) }
        }
        for seat in seats {
            guard !seat.elsewhere, let terminal = seat.terminal, let failed = seat.visibleFailed else { continue }
            // A service that does not name the failure's session has no such route either.
            guard let session = failed.session else { refuse(seat.handle, tooOld); continue }
            do {
                if seat.isRemote {
                    guard let room else { refuse(seat.handle, tooOld); continue }
                    try await client.remoteSeatRetry(room: room, handle: seat.handle, session: session.id, failedAt: failed.at)
                } else {
                    try await client.retryFailedTurn(terminal: terminal, session: session.id, failedAt: failed.at)
                }
            }
            catch { if let why = why(error) { refuse(seat.handle, why) } else { unsure.append("@" + seat.handle) } }
        }
        let said = (unsure.isEmpty ? [] : ["没有收到确认，\(unsure.joined(separator: " ")) 可能已经重试，请先到终端里看一眼"])
            + (refused.isEmpty ? [] : ["没有重试 " + refused.map { "\($0.who.joined(separator: " "))：\($0.why)" }.joined(separator: "；")])
        return said.isEmpty ? nil : said.joined(separator: "。")
    }

    /// Why it was refused; nil: it is not known whether it was given — no answer, or one lost further on (a node's
    /// relay answers 502 then, the service 5xx where its agent did not confirm: reviews #4325, #4328).
    static func why(_ error: Error) -> String? {
        switch error as? DaemonError {
        case .unreachable, .http(status: 500..., _), nil: nil
        case .gone: gone
        // A node reached from here answers a route it does not know as "not found" too; a terminal that is no more has
        // a code of its own (review #4325, lead #4335).
        case .notSupported, .http(status: 404, _): tooOld
        case .http(status: 409, let message): message
        case .some(let other): other.errorDescription ?? String(describing: other)
        }
    }
}

/// The retries on their way: a failure pressed twice is asked for once, another's is not held up by it, in whichever
/// room or node it is (review #4325).
@MainActor
public final class SeatRetries {
    private var going: Set<String> = []
    public init() {}

    public func run(_ seats: [RoomSeat], room: String? = nil, node: String?, client: DaemonClient) async -> String? {
        func key(_ seat: RoomSeat) -> String { [node ?? "", room ?? "", seat.nodeId ?? "", seat.terminal ?? "", String(seat.failed?.at ?? 0)].joined(separator: "\u{0}") }
        let mine = seats.filter { going.insert(key($0)).inserted }
        defer { for seat in mine { going.remove(key(seat)) } }
        return await SeatRetry.run(mine, room: room, client: client)
    }
}

extension DaemonClient {
    /// `session` nil: the agent had not said its id, sent as null.
    func retryFailedTurn(terminal: String, session: String?, failedAt: Int64) async throws {
        struct Body: Encodable {
            let session: String?, failedAt: Int64
            enum Keys: String, CodingKey { case session, failedAt }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(session, forKey: .session)
                try c.encode(failedAt, forKey: .failedAt)
            }
        }
        // OpenCode is given it through its own service, which may take a moment.
        _ = try await call("POST", "/terminals/\(Self.segment(terminal))/retry", body: try JSONEncoder().encode(Body(session: session, failedAt: failedAt)), timeout: 15)
    }
}

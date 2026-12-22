import Foundation

/// Retry of members' failed turns (docs/terminal-v0.md, review #4301): `POST /terminals/:id/retry` with the session and
/// the failure the screen showed. The service looks at both, and at the input box, right before it types; what it
/// refuses is said by name. Never `/input` in its place: that types whatever is there.
public enum SeatRetry {
    public static let tooOld = "它那台 Mac 的服务版本较旧，请先更新"
    public static let gone = "它的终端已经不在了"

    /// One after another; nil when every one was taken, else who was not and why.
    public static func run(_ seats: [RoomSeat], client: DaemonClient) async -> String? {
        var refused: [String] = [], unsure: [String] = []
        for seat in seats {
            guard let terminal = seat.terminal, let failed = seat.failed else { continue }
            // A service that does not name the failure's session has no such route either.
            guard let session = failed.session else { refused.append("@\(seat.handle)：\(tooOld)"); continue }
            do { try await client.retryFailedTurn(terminal: terminal, session: session.id, failedAt: failed.at) }
            // No answer: it may have been given all the same, so it is not said to have been refused.
            catch DaemonError.unreachable { unsure.append("@\(seat.handle)") }
            catch { refused.append("@\(seat.handle)：\(why(error))") }
        }
        let said = (refused.isEmpty ? [] : ["没有重试 " + refused.joined(separator: "；")])
            + (unsure.isEmpty ? [] : ["服务没有回应，\(unsure.joined(separator: " ")) 可能已经重试，请到终端里看一眼"])
        return said.isEmpty ? nil : said.joined(separator: "。")
    }

    static func why(_ error: Error) -> String {
        switch error as? DaemonError {
        case .notSupported: tooOld
        case .http(status: 404, _): gone
        case .http(status: 409, let message): message
        default: (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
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

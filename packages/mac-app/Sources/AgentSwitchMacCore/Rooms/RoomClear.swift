import Foundation

/// Clear Messages (user #4555): `POST /rooms/:id/clear` takes away all that was said in a room, its topics too; the
/// members, tasks, notes and files stay, and the numbers go on from where they were. Which messages are gone is the
/// service's to say (`cleared.seq`: up to that number), never told from numbers grown smaller: the room may have been
/// cleared from another device, and more said in it since.
public enum RoomClear {
    public static let tooOld = "没有清空：这个群所在那台 Mac 的服务版本较旧，请先更新"
    public static let unsure = "没有收到确认，消息可能已经清空，请看一眼群里还有没有"

    public static func question(_ name: String) -> String { "清空“\(name)”的消息？" }
    public static let says = "群里的消息和话题都会删掉，找不回来；还没送到成员手里的消息也不再送。成员、任务、笔记和共享文件都留着。成员看过的内容，它们自己的会话里还记得。\n\n想留一份，先点 Export First… 导出。"

    /// Refused: the room was cleared since the question was asked, from another device. How far, and the service's words.
    public struct Already: Error, Decodable {
        public let cleared: RoomCleared
        public let error: String
    }

    /// Why it was not done. A service without the route answers 404, one reached through another node "not found".
    public static func why(_ error: Error) -> String { (error as? Already)?.error ?? why(error, not: "没有清空", tooOld: tooOld, unsure: unsure) }

    static func why(_ error: Error, not: String, tooOld: String, unsure: String) -> String {
        switch error as? DaemonError {
        case .notSupported, .http(status: 404, message: "not found"): tooOld
        case .unreachable, .http(status: 500..., _), nil: unsure
        case .http(status: 409, let message): "\(not)：\(message)"
        case .some(let other): "\(not)：\(other.errorDescription ?? String(describing: other))"
        }
    }

    /// Whether the service refused a message because what it answers, `n`, was cleared: in its own words for the user,
    /// which name it. Any other 409 is not that.
    public static func refused(answering n: Int, _ error: Error) -> String? {
        guard case .http(status: 409, let why)? = error as? DaemonError, why.contains("#\(n) 已随群消息一起清空") else { return nil }
        return why
    }

    /// Whether message `n` was taken away by a clearing up to `cleared`; nil: never cleared.
    public static func gone(_ n: Int?, _ cleared: Int?) -> Bool {
        guard let n, let cleared else { return false }
        return n <= cleared
    }
}

/// The room's last clearing, as the service writes it: when, and up to which message.
public struct RoomCleared: Decodable, Equatable, Sendable {
    public let at: Int64
    public let seq: Int
}

/// How far each room was cleared, as the service last said: what is held of a room is let go once for each clearing.
public struct RoomClearings: Sendable {
    private var known: [String: Int] = [:]
    public init() {}

    /// True when `cleared` is further than was known of `room`. An older answer come late takes nothing back.
    public mutating func take(_ cleared: Int?, room: String) -> Bool {
        guard let cleared, cleared > known[room] ?? -1 else { return false }
        known[room] = cleared
        return true
    }

    public func upTo(_ room: String?) -> Int? { room.flatMap { known[$0] } }
}

public extension DaemonClient {
    /// Up to where it is cleared now; nil: there was nothing to clear. `after`: how far it was cleared as the user was
    /// asked (nil: never). Cleared further since, it is refused (`RoomClear.Already`): what is there now was said after.
    @discardableResult
    func clearRoom(_ id: String, after: Int?) async throws -> RoomCleared? {
        struct Answer: Decodable { let cleared: RoomCleared? }
        let data = try await call("POST", "/rooms/\(DaemonClient.segment(id))/clear", body: try JSONEncoder().encode(["after": after ?? 0]), timeout: 30,
                                  refused: { status, data in status == 409 ? try? JSONDecoder().decode(RoomClear.Already.self, from: data) : nil })
        return try decode(Answer.self, data).cleared
    }
}

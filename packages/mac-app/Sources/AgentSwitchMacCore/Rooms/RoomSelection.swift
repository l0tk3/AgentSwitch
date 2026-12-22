import Foundation

/// Several messages of a room chosen, to be deleted or recalled together (user #4561): the messages themselves, kept
/// though the room's page moves on past them.
public struct RoomSelection: Equatable, Sendable {
    /// What is done with them: the three ways one message is deleted.
    public enum Way: String, Sendable, CaseIterable { case delete, tell, rewind }
    /// The service takes this many at once.
    public static let limit = 200

    public private(set) var messages: [Int: RoomMessage] = [:]
    public init() {}
    public init(_ first: RoomMessage) { toggle(first) }

    public var seqs: [Int] { messages.keys.sorted() }
    public var count: Int { messages.count }
    public func has(_ n: Int) -> Bool { messages[n] != nil }

    /// Chosen, or not any more; one deleted, or over the limit, is not.
    public mutating func toggle(_ m: RoomMessage) {
        if messages.removeValue(forKey: m.seq) != nil { return }
        guard !m.deleted, count < Self.limit else { return }
        messages[m.seq] = m
    }

    /// Those deleted meanwhile, or cleared, are left out. False when that leaves none of those chosen: the choosing is over.
    public mutating func follow(_ room: Room) -> Bool {
        guard count > 0 else { return true }
        for m in room.messages where m.deleted { messages[m.seq] = nil }
        messages = messages.filter { !RoomClear.gone($0.key, room.room.clearedSeq) }
        return count > 0
    }

    /// The ways there are: nobody but the user had them, there is none to tell or take back. A member that read one not
    /// addressed to it goes back too, as the service has it (review #4613).
    public func ways(in room: Room) -> [Way] {
        let to = messages.values.contains { $0.to.contains { $0 != Room.you } }
        let others = messages.values.contains { $0.from != Room.you }
        return [.delete] + (to ? [.tell] : []) + (to || others || !goingBack(in: room).isEmpty ? [.rewind] : [])
    }

    /// Who had any of them by being named: told to leave them aside.
    public func reached(in room: Room) -> [String] {
        var out: Set<String> = []
        for m in messages.values {
            let waiting = Set(room.receipts(of: m.seq).filter { $0.receipt == .sent || $0.receipt == .queued }.map(\.handle))
            out.formUnion(m.to.filter { !waiting.contains($0) })
        }
        return room.sessions.map(\.handle).filter(out.contains)
    }

    /// Who goes back: whoever said one of them, was given one, or read one itself.
    public func goingBack(in room: Room) -> [String] {
        var out = Set(reached(in: room))
        for m in messages.values { out.insert(m.from); out.formUnion(room.reads[String(m.seq)] ?? []) }
        return room.sessions.map(\.handle).filter(out.contains)
    }

    public func question(_ way: Way) -> String { way == .rewind ? "撤回这 \(count) 条消息，并让成员退回？" : "删除这 \(count) 条消息？" }

    /// What the question says of a way, in this room as it is now.
    public func says(_ way: Way, in room: Room) -> String {
        let gone = "文字和附件链接会删掉，原位置留「这条消息已删除」。还没送到的成员不会再收到。"
        func names(_ of: [String]) -> String { of.map { "@" + $0 }.joined(separator: " ") }
        switch way {
        case .delete: return gone
        case .tell:
            let who = reached(in: room)
            return gone + (who.isEmpty ? "" : "\n\n会发一句，让已收到的成员忽略它们：\(names(who))")
        case .rewind:
            let who = goingBack(in: room)
            return gone + (who.isEmpty ? "\n\n没有成员需要退回。" : "\n\n会退回的成员：\(names(who))\n每个成员退到它最早碰到其中一条之前，那之后的对话都会收回，没选中的消息会重新送给它；它改过的文件不动。有退不了的会告诉你是谁、为什么。可能要几十秒。")
        }
    }

    /// How what is said begins when nothing was done.
    public static let not = "没有删除"
    public static let tooOld = "没有删除：这个群所在那台 Mac 的服务版本较旧，请先更新"
    public static let unsure = "没有收到确认，可能已经删除，请先看一眼群里"
    public static let unsureBack = "没有收到确认，成员可能还在退回，请先看一眼群里，别急着再撤一次"

    public static func why(_ error: Error, _ way: Way) -> String {
        RoomClear.why(error, not: not, tooOld: tooOld, unsure: way == .rewind ? unsureBack : unsure)
    }
}

public extension DaemonClient {
    /// Several deleted together, all or none (`POST /rooms/:id/messages/delete`). Of `rewind`: who could not go back,
    /// and why. The members go back one after another, each in some tens of seconds: waited for, never sent again.
    func deleteMessages(_ seqs: [Int], _ way: RoomSelection.Way, in room: String) async throws -> [(handle: String, why: String)] {
        struct Body: Encodable { let seqs: [Int]; var tell: Bool?; var rewind: Bool? }
        struct Answer: Decodable { struct Back: Decodable { let handle: String; let ok: Bool; let error: String? }; let rewound: [Back]? }
        let body = Body(seqs: seqs, tell: way == .tell ? true : nil, rewind: way == .rewind ? true : nil)
        let data = try await call("POST", "/rooms/\(DaemonClient.segment(room))/messages/delete", body: try JSONEncoder().encode(body), timeout: way == .rewind ? 900 : 30)
        return (try decode(Answer.self, data).rewound ?? []).filter { !$0.ok }.map { ($0.handle, $0.error ?? "没退回") }
    }
}

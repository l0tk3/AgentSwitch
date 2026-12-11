import AgentSwitchLive
import Foundation

/// The terminals at work or waiting for you, as the Live Activity's state (assistant-v0 §4).
public enum LiveSummary {
    public static let maxRows = 3
    static let titleChars = 28
    static let stepChars = 60

    /// The terminals at work or waiting for you (terminal-v0 §1), the ones waiting first, then the newest; nil when
    /// there are none. A terminal at work counts (2026-09-30, user: 实时活动应该包括终端里的活动); an idle or ended one
    /// does not.
    ///
    /// With `GET /live` (user #418): each terminal's room and face, up to three rooms with something going on, and a
    /// room's new message for the user — never over a terminal waiting for you. Rooms alone keep the activity.
    public static func state(terminals: [TerminalInfo], feed: LiveFeed? = nil, message: LiveFeed.Room? = nil, now: Date = Date()) -> LiveState? {
        let rows = terminals.filter { $0.waitsForYou || $0.status == .working }.map { row($0, seat: feed?.seats[$0.id]) }
        let ordered = rows.sorted { ($0.needsYou ? 0 : 1, $1.startedAt) < ($1.needsYou ? 0 : 1, $0.startedAt) }
        let waiting = rows.filter(\.needsYou).count
        let shown = waiting == 0 ? message.map { room($0, text: messageChars) } : nil
        // Under a message on show only the rooms' counts are drawn: what they said waits for the next update.
        let rooms = (feed?.islandRooms(now: now) ?? []).prefix(maxRooms).map { room($0, text: lastChars, counts: shown != nil) }
        guard !rows.isEmpty || !rooms.isEmpty || shown != nil else { return nil }
        return LiveState(rows: Array(ordered.prefix(maxRows)), running: rows.count - waiting, waiting: waiting, rooms: Array(rooms), message: shown)
    }

    public static let maxRooms = 3
    static let nameChars = 20
    static let handleChars = 16
    static let lastChars = 40
    static let messageChars = 120
    static let roomFaces = 4

    /// A room as the activity carries it: short texts, faces without pictures.
    static func room(_ room: LiveFeed.Room, text: Int, counts: Bool = false) -> LiveState.Room {
        LiveState.Room(id: room.id, name: counts ? "" : clip(room.name, nameChars), unread: room.unread, forYou: room.forYou, questions: room.questions,
                       working: room.working,
                       last: counts ? nil : room.last.map { .init(from: clip($0.from, handleChars), text: clip(MessageDisplay.readable($0.text), text), at: $0.at,
                                                                  face: $0.from == "you" ? nil : avatar($0.from, $0.face, letter: true)) },
                       faces: counts ? [] : room.faces.prefix(roomFaces).map { avatar($0.handle, $0.face, letter: true) })
    }

    /// A face as 25 bits and its colour; a member without one, its letter on the colour its handle picks. `letter`: only
    /// the handle's first letter is kept (where the name is said beside it, or not at all).
    static func avatar(_ handle: String, _ face: RoomFace?, letter: Bool = false) -> LiveState.Avatar {
        let name = letter ? String(handle.prefix(1)) : clip(handle, handleChars)
        guard let face else { return LiveState.Avatar(handle: name, bits: nil, color: handle.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 10) }
        let bits = face.cells.reduce(0) { $0 | 1 << ($1.y * 5 + $1.x) }
        return LiveState.Avatar(handle: name, bits: bits, color: face.color)
    }

    /// A terminal waiting for you: its name, what it asks to run ("Bash: npm test"), its agent, since when it asks. At
    /// work: what it is using ("运行 npm test", else 进行中), since this turn began.
    static func row(_ terminal: TerminalInfo, seat: LiveFeed.Seat? = nil) -> LiveState.Row {
        let seat = seat.map { LiveState.Seat(room: $0.room, roomName: clip($0.roomName, nameChars), face: avatar($0.handle, $0.face)) }
        let agent = ModelName.harness(terminal.harness)
        guard terminal.waitsForYou else {
            return LiveState.Row(id: terminal.id, title: clip(terminal.name.isEmpty ? agent : terminal.name, titleChars),
                                 step: clip(terminal.activity.map { MessageDisplay.readable($0.phrase) } ?? "进行中", stepChars), model: agent,
                                 startedAt: Date(milliseconds: terminal.statusSince ?? terminal.lastOutputAt), needsYou: false,
                                 doing: terminal.activity.map { ToolDisplay.word($0.tool) } ?? "Think", seat: seat)
        }
        let ask = terminal.permissions.first
        let since = ask.map(\.at).flatMap { $0 > 0 ? $0 : nil } ?? terminal.statusSince ?? terminal.lastOutputAt
        return LiveState.Row(id: terminal.id, title: clip(terminal.name.isEmpty ? agent : terminal.name, titleChars),
                             step: clip(ask.map { MessageDisplay.readable($0.summary) } ?? "等你处理", stepChars), model: agent,
                             startedAt: Date(milliseconds: since), needsYou: true,
                             doing: ask?.tool == "AskUserQuestion" ? "Answer" : "Allow?", seat: seat)
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        let one = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return one.count > limit ? String(one.prefix(limit - 1)) + "…" : one
    }
}

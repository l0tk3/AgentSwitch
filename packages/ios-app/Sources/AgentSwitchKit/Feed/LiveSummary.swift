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
    /// `classic`: the look the members' chosen avatars are drawn in (`picture`); `drawn`: the pictures the app has in the
    /// app group — only those are named (none without a group: the faces as before).
    public static func state(terminals: [TerminalInfo], feed: LiveFeed? = nil, message: LiveFeed.Room? = nil, now: Date = Date(), classic: Bool = false,
                             drawn: Set<String> = []) -> LiveState? {
        let look = Look(classic: classic, drawn: drawn)
        let rows = terminals.filter { $0.waitsForYou || $0.status == .working }.map { row($0, seat: feed?.seats[$0.id], look: look) }
        let ordered = rows.sorted { ($0.needsYou ? 0 : 1, $1.startedAt) < ($1.needsYou ? 0 : 1, $0.startedAt) }
        let waiting = rows.filter(\.needsYou).count
        let shown = waiting == 0 ? message.map { room($0, text: messageChars, look: look) } : nil
        // Under a message on show only the rooms' counts are drawn: what they said waits for the next update.
        let rooms = (feed?.islandRooms(now: now) ?? []).prefix(maxRooms).map { room($0, text: lastChars, counts: shown != nil, look: look) }
        guard !rows.isEmpty || !rooms.isEmpty || shown != nil else { return nil }
        return LiveState(rows: Array(ordered.prefix(maxRows)), running: rows.count - waiting, waiting: waiting, rooms: Array(rooms), message: shown)
    }

    public static let maxRooms = 3
    static let nameChars = 20
    /// A member's room as the small tag beside its name.
    static let tagChars = 10
    static let handleChars = 12
    static let lastChars = 40
    static let messageChars = 100
    static let roomFaces = 4

    /// A room as the activity carries it: short texts, faces without pictures.
    /// The look the avatars are drawn in, and the pictures there are.
    struct Look {
        var classic = false
        var drawn: Set<String> = []
    }

    static func room(_ room: LiveFeed.Room, text: Int, counts: Bool = false, look: Look = Look()) -> LiveState.Room {
        LiveState.Room(id: room.id, name: counts ? "" : clip(room.name, nameChars), unread: room.unread, forYou: room.forYou, questions: room.questions,
                       working: room.working,
                       last: counts ? nil : room.last.map { .init(from: clip($0.from, handleChars), text: clip(MessageDisplay.readable($0.text), text), at: $0.at,
                                                                  face: $0.from == "you" ? nil : avatar($0.from, $0.face, $0.avatar, look: look, letter: true)) },
                       faces: counts ? [] : room.faces.prefix(roomFaces).map { avatar($0.handle, $0.face, $0.avatar, look: look, letter: true) })
    }

    /// A face as 25 bits and its colour; a member without one, its letter on the colour its handle picks. `letter`: only
    /// the handle's first letter is kept (where the name is said beside it, or not at all).
    ///
    /// A chosen avatar (user #432): a 5 × 5 one drawn is its bits; a 16 × 16 character or an emoji is a picture the app
    /// draws into the app group (`picture`), named in the state.
    static func avatar(_ handle: String, _ face: RoomFace?, _ chosen: RoomAvatar? = nil, look: Look = Look(), letter: Bool = false) -> LiveState.Avatar {
        let name = letter ? String(handle.prefix(1)) : clip(handle, handleChars)
        let pic = picture(chosen, classic: look.classic).map(\.name).flatMap { look.drawn.contains($0) ? $0 : nil }
        var face = face
        if !look.classic, case .face(_, let drawn)? = chosen?.pixel { face = drawn }
        guard let face else { return LiveState.Avatar(handle: name, bits: nil, color: handle.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 10, pic: pic) }
        // The face rides with a picture too: it is drawn where the widget cannot read the picture.
        let bits = face.cells.reduce(0) { $0 | 1 << ($1.y * 5 + $1.x) }
        return LiveState.Avatar(handle: name, bits: bits, color: face.color, pic: pic)
    }

    /// What of a chosen avatar is drawn as a picture in this look, and its name: the classic look's emoji, the pixel
    /// look's 16 × 16 character. Nil where the look draws a face (or nothing was chosen).
    public static func picture(_ chosen: RoomAvatar?, classic: Bool) -> (name: String, avatar: RoomAvatar)? {
        if classic {
            guard let c = chosen?.classic else { return nil }
            return (LivePictures.name(for: "v1|c|\(c.emoji)|\(c.bg)"), RoomAvatar(classic: c))
        }
        guard case .grid(let id, let palette, let rows)? = chosen?.pixel else { return nil }
        return (LivePictures.name(for: "v1|g|\(palette.joined(separator: ","))|\(rows.joined(separator: "/"))"),
                RoomAvatar(pixel: .grid(id: id, palette: palette, rows: rows)))
    }

    /// Every picture the activity may name for this feed in this look, by name.
    public static func pictures(_ feed: LiveFeed?, classic: Bool) -> [String: RoomAvatar] {
        guard let feed else { return [:] }
        let chosen = feed.seats.values.map(\.avatar) + feed.rooms.flatMap { [$0.last?.avatar] + $0.faces.prefix(roomFaces).map(\.avatar) }
        var all: [String: RoomAvatar] = [:]
        for avatar in chosen { if let p = picture(avatar, classic: classic) { all[p.name] = p.avatar } }
        return all
    }

    /// A terminal waiting for you: its name, what it asks to run ("Bash: npm test"), its agent, since when it asks. At
    /// work: what it is using ("运行 npm test", else 进行中), since this turn began.
    static func row(_ terminal: TerminalInfo, seat: LiveFeed.Seat? = nil, look: Look = Look()) -> LiveState.Row {
        let seat = seat.map { LiveState.Seat(room: $0.room, roomName: clip($0.roomName, tagChars), face: avatar($0.handle, $0.face, $0.avatar, look: look)) }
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

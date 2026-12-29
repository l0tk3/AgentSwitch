import AgentSwitchLive
import Foundation

/// The terminals at work or waiting for you, as the Live Activity's state (assistant-v0 §4).
public enum LiveSummary {
    public static let maxRows = 3
    static let titleChars = 28
    static let stepChars = 60

    /// The terminals at work or waiting for you (terminal-v0 §1), the ones waiting first, then the newest; nil when
    /// there are none. A terminal at work counts (2026-09-30, user: 实时活动应该包括终端里的活动); an idle or ended one
    /// does not. One a room's message set going (`forRoom`, user #2235) is the room's work, said on the room's line: it
    /// has no row of its own unless it waits for the user.
    ///
    /// With `GET /live` (user #418): each terminal's room and face, up to three rooms with something going on, and a
    /// room's new message for the user — never over a terminal waiting for you. Rooms alone keep the activity.
    /// `classic`: the look the members' chosen avatars are drawn in (`picture`); `drawn`: the pictures the app has in the
    /// app group — only those are named (none without a group: the faces as before), unless the state would be over
    /// `budget` bytes with them.
    ///
    /// With nothing at work nor waiting, the turns that ended in the last minute (the service's `ended`, by its clock;
    /// lead #2019): the card stays a minute after the last one ends. `result`: a terminal whose turn's end is shown by
    /// itself, as a message is — never over a terminal waiting for you.
    public static func state(terminals: [TerminalInfo], feed: LiveFeed? = nil, message: LiveFeed.Room? = nil, result: String? = nil, now: Date = Date(),
                             classic: Bool = false, drawn: Set<String> = [], budget: Int = maxBytes) -> LiveState? {
        // Over the budget (review #977, #1004): without the pictures' names, the faces as bits and letters; then the texts
        // shorter and shorter.
        var look = Look(classic: classic, drawn: drawn)
        while true {
            guard let state = state(terminals: terminals, feed: feed, message: message, result: result, now: now, look: look) else { return nil }
            if bytes(state, classic: classic) <= budget { return state }
            // Still over at an eighth (review #1064, #1106): what is there, without the faces, the steps and the words
            // said — the rooms named (under a message or an end on show they were counts only), and fewer till it fits.
            if look.shorter >= 3 {
                let named = state.message == nil && state.result == nil ? state
                    : self.state(terminals: terminals, feed: feed, message: nil, result: nil, now: now, look: look) ?? state
                var least = bare(named)
                // The terminals (or the ends, never both there) and the rooms, the longer list first, one at a time.
                while bytes(least, classic: classic) > budget, !least.rows.isEmpty || !least.roomList.isEmpty || !least.endedList.isEmpty {
                    let listed = max(least.rows.count, least.endedList.count)
                    least = least.roomList.count >= listed && !least.roomList.isEmpty
                        ? LiveState(rows: least.rows, running: least.running, waiting: least.waiting, rooms: Array(least.roomList.dropLast()), ended: least.endedList)
                        : LiveState(rows: Array(least.rows.dropLast()), running: least.running, waiting: least.waiting, rooms: least.roomList,
                                    ended: Array(least.endedList.dropLast()))
                }
                return least
            }
            if look.drawn.isEmpty { look.shorter += 1 } else { look.drawn = [] }
        }
    }

    /// The least a state says: each terminal's name and whether it waits, each room's counts, each end's name and how
    /// it ended.
    static func bare(_ state: LiveState) -> LiveState {
        LiveState(rows: state.rows.map { LiveState.Row(id: $0.id, title: $0.title, step: "", model: nil, startedAt: $0.startedAt, needsYou: $0.needsYou) },
                  running: state.running, waiting: state.waiting,
                  rooms: state.roomList.map { LiveState.Room(id: $0.id, name: $0.name, unread: $0.unread, forYou: $0.forYou, questions: $0.questions, working: $0.working) },
                  ended: state.endedList.map { LiveState.End(id: $0.id, title: $0.title, line: "", ok: $0.ok, at: $0.at) })
    }

    static func state(terminals: [TerminalInfo], feed: LiveFeed?, message: LiveFeed.Room?, result: String?, now: Date, look: Look) -> LiveState? {
        let rows = terminals.filter { $0.waitsForYou || ($0.status == .working && $0.forRoom == nil) }.map { row($0, seat: feed?.seats[$0.id], look: look) }
        let ordered = rows.sorted { ($0.needsYou ? 0 : 1, $1.startedAt) < ($1.needsYou ? 0 : 1, $0.startedAt) }
        let waiting = rows.filter(\.needsYou).count
        let shown = waiting == 0 ? message.map { room($0, text: messageChars, look: look) } : nil
        // The last minute's ends by the service's clock, the latest first (lead #2019).
        let ends = (feed.map { feed in feed.ended.filter { !($0.at < feed.now.addingTimeInterval(-endedFor)) } } ?? []).sorted { $0.at > $1.at }
        // The end on show by itself: one of those, its line as long as a message's.
        let popped = waiting == 0 && shown == nil ? result.flatMap { id in ends.first { $0.id == id } }.map { end($0, line: messageChars, look: look) } : nil
        // Under a message or an end on show only the rooms' counts are drawn: what they said waits for the next update.
        let rooms = (feed?.islandRooms(now: now) ?? []).prefix(maxRooms).map { room($0, text: lastChars, counts: shown != nil || popped != nil, look: look) }
        // The ends listed once nothing is at work nor waits.
        let ended = rows.isEmpty ? ends.prefix(maxEnded).map { end($0, line: stepChars, look: look) } : []
        guard !rows.isEmpty || !rooms.isEmpty || shown != nil || popped != nil || !ended.isEmpty else { return nil }
        return LiveState(rows: Array(ordered.prefix(maxRows)), running: rows.count - waiting, waiting: waiting, rooms: Array(rooms), message: shown,
                         ended: ended, result: popped)
    }

    /// How long a turn's end stays on the card (the service's ENDED_MS).
    public static let endedFor: TimeInterval = 60
    static let maxEnded = 3

    /// An end as the activity carries it: its name and its line short.
    static func end(_ end: LiveFeed.End, line: Int, look: Look) -> LiveState.End {
        LiveState.End(id: end.id, title: clip(end.title, look.chars(titleChars)), line: clip(MessageDisplay.readable(end.line), look.chars(line)), ok: end.ok, at: end.at)
    }

    /// What a state may take as the app sends it (its look with it): ActivityKit takes 4096 bytes at most.
    public static let maxBytes = 3_800

    static func bytes(_ state: LiveState, classic: Bool) -> Int {
        (try? JSONEncoder().encode(state.looking(classic: classic)).count) ?? .max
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
        /// Over the budget even without the pictures' names (review #1004): every text kept to half its length, a
        /// quarter, an eighth.
        var shorter = 0
        func chars(_ limit: Int) -> Int { max(4, limit >> shorter) }
    }

    static func room(_ room: LiveFeed.Room, text: Int, counts: Bool = false, look: Look = Look()) -> LiveState.Room {
        LiveState.Room(id: room.id, name: counts ? "" : clip(room.name, look.chars(nameChars)), unread: room.unread, forYou: room.forYou, questions: room.questions,
                       working: room.working,
                       last: counts ? nil : room.last.map { .init(from: clip($0.from, look.chars(handleChars)), text: clip(RoomMarkdown.stripFences(MessageDisplay.readable($0.text)), look.chars(text)), at: $0.at,
                                                                  face: $0.from == "you" ? nil : avatar($0.from, $0.face, $0.avatar, look: look, letter: true)) },
                       faces: counts ? [] : room.faces.prefix(roomFaces).map { avatar($0.handle, $0.face, $0.avatar, look: look, letter: true) })
    }

    /// A face as 25 bits and its colour; a member without one, its letter on the colour its handle picks. `letter`: only
    /// the handle's first letter is kept (where the name is said beside it, or not at all).
    ///
    /// Every member is a picture the app draws into the app group as the rooms draw it (`picture`; user #432, #944: the
    /// island's room picture as the Mac's), named in the state when it is there; the bits and the letter are drawn where
    /// it is not.
    static func avatar(_ handle: String, _ face: RoomFace?, _ chosen: RoomAvatar? = nil, look: Look = Look(), letter: Bool = false) -> LiveState.Avatar {
        let name = letter ? String(handle.prefix(1)) : clip(handle, look.chars(handleChars))
        let pic = Optional(picture(handle, face, chosen, classic: look.classic).name).flatMap { look.drawn.contains($0) ? $0 : nil }
        var face = face
        if !look.classic, case .face(_, let drawn)? = chosen?.pixel { face = drawn }
        guard let face else { return LiveState.Avatar(handle: name, bits: nil, color: handle.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 10, pic: pic) }
        // The face rides with a picture too: it is drawn where the widget cannot read the picture.
        let bits = face.cells.reduce(0) { $0 | 1 << ($1.y * 5 + $1.x) }
        return LiveState.Avatar(handle: name, bits: bits, color: face.color, pic: pic)
    }

    /// A member as the rooms draw it (the app's `RoomFaceView`): its handle, its face, what it chose.
    public struct Drawing: Sendable {
        public let handle: String
        public let face: RoomFace?
        public let avatar: RoomAvatar?
        public var you: Bool { handle == RoomSeat.you }
    }

    /// The picture of a member in this look, and its name — made from what is drawn, so two members drawn alike share
    /// one. The classic look: the chosen emoji, else the handle's two letters on its face's colour (as the rooms' list and
    /// the Mac's island). The pixel look: the chosen 16 × 16 character, else the chosen 5 × 5 face, else its own.
    public static func picture(_ handle: String, _ face: RoomFace?, _ chosen: RoomAvatar?, classic: Bool) -> (name: String, drawing: Drawing) {
        let drawing = Drawing(handle: handle, face: face, avatar: chosen)
        let what: String
        if classic {
            if let c = chosen?.classic { what = "c|\(c.emoji)|\(c.bg)" }
            else if drawing.you { what = "y|c" }
            else { what = "i|\(RoomAvatar.initials(handle))|\(face?.color ?? -1)" }
        } else {
            switch chosen?.pixel {
            case .grid(_, let palette, let rows)?: what = "g|\(palette.joined(separator: ","))|\(rows.joined(separator: "/"))"
            case .face(_, let drawn)?: what = "f|\(drawn.color)|\(drawn.rows.joined(separator: "/"))"
            case nil: what = drawing.you ? "y|p" : "f|\(face?.color ?? -1)|\(face?.rows.joined(separator: "/") ?? "-")"
            }
        }
        // v3: 8 bits in sRGB (user #1418; v2 as the renderer made it, which an iPhone's lock screen drew blank; v1 at 2×).
        return (LivePictures.name(for: "v3|" + what), drawing)
    }

    /// Every picture the activity may name for this feed in this look, by name.
    public static func pictures(_ feed: LiveFeed?, classic: Bool) -> [String: Drawing] {
        guard let feed else { return [:] }
        var members: [(String, RoomFace?, RoomAvatar?)] = feed.seats.values.map { ($0.handle, $0.face, $0.avatar) }
        for room in feed.rooms {
            if let last = room.last, last.from != RoomSeat.you { members.append((last.from, last.face, last.avatar)) }
            members += room.faces.prefix(roomFaces).map { ($0.handle, $0.face, $0.avatar) }
        }
        var all: [String: Drawing] = [:]
        for (handle, face, chosen) in members {
            let p = picture(handle, face, chosen, classic: classic)
            all[p.name] = p.drawing
        }
        return all
    }

    /// A terminal waiting for you: its name, what it asks to run ("Bash: npm test"), its agent, since when it asks. At
    /// work: what it is using ("运行 npm test", else 进行中), since this turn began.
    static func row(_ terminal: TerminalInfo, seat: LiveFeed.Seat? = nil, look: Look = Look()) -> LiveState.Row {
        let seat = seat.map { LiveState.Seat(room: $0.room, roomName: clip($0.roomName, look.chars(tagChars)), face: avatar($0.handle, $0.face, $0.avatar, look: look)) }
        let agent = ModelName.harness(terminal.harness)
        guard terminal.waitsForYou else {
            return LiveState.Row(id: terminal.id, title: clip(terminal.name.isEmpty ? agent : terminal.name, look.chars(titleChars)),
                                 step: clip(terminal.activity.map { MessageDisplay.readable($0.phrase) } ?? "进行中", look.chars(stepChars)), model: agent,
                                 startedAt: Date(milliseconds: terminal.statusSince ?? terminal.lastOutputAt), needsYou: false,
                                 doing: terminal.activity.map { ToolDisplay.word($0.tool) } ?? "Think", seat: seat)
        }
        let ask = terminal.permissions.first
        let since = ask.map(\.at).flatMap { $0 > 0 ? $0 : nil } ?? terminal.statusSince ?? terminal.lastOutputAt
        return LiveState.Row(id: terminal.id, title: clip(terminal.name.isEmpty ? agent : terminal.name, look.chars(titleChars)),
                             step: clip(ask.map { MessageDisplay.readable($0.summary) } ?? "等你处理", look.chars(stepChars)), model: agent,
                             startedAt: Date(milliseconds: since), needsYou: true,
                             doing: ask?.tool == "AskUserQuestion" ? "Answer" : "Allow?", seat: seat)
    }

    /// At most `limit` characters, and at most three bytes each on average (review #977: an emoji of several joined is one
    /// character of 25 bytes): the longest state is the one of three-byte characters the tests measure.
    static func clip(_ text: String, _ limit: Int) -> String {
        // No control characters (review #1004): JSON writes each as six bytes; a line break or a tab is a space.
        let spaced = String(String.UnicodeScalarView(text.unicodeScalars.compactMap { c -> Unicode.Scalar? in
            guard c.properties.generalCategory == .control else { return c }
            return c == "\n" || c == "\t" || c == "\r" ? " " : nil
        }))
        let one = spaced.trimmingCharacters(in: .whitespaces)
        let cut = one.count > limit ? String(one.prefix(limit - 1)) + "…" : one
        guard cut.utf8.count > limit * 3 else { return cut }
        var kept = "", bytes = 3   // the "…"
        for c in one {
            bytes += c.utf8.count
            if bytes > limit * 3 { break }
            kept.append(c)
        }
        return kept + "…"
    }
}

import Foundation

/// The pictures a picture viewer pages through, and the one it opens on (user #813, as the Mac's RoomPictureViewer of
/// user #554): every picture the loaded room's messages came with, in the order they were sent, each once; one tapped
/// that is not among them (named in a message's words, or in a topic's reply the room has not) after them.
public struct RoomPictureSet: Equatable, Identifiable, Sendable {
    public struct Item: Equatable, Sendable {
        public let path: String
        /// Who sent it and when, and in which message; 0 for one named by no message given.
        public let from: String
        public let at: Int64
        public let seq: Int
        public var date: Date { Date(timeIntervalSince1970: TimeInterval(at) / 1000) }
        /// Where the viewer opens out of and closes into: the picture in its message (review #1064: the same picture sent
        /// twice is two places).
        public var zoomID: String { RoomPictureSet.zoomID(seq: seq, path: path) }

        public init(path: String, from: String, at: Int64, seq: Int) {
            self.path = path
            self.from = from
            self.at = at
            self.seq = seq
        }
    }

    public let items: [Item]
    /// The one it opens on.
    public let start: Int
    public var id: String { items.indices.contains(start) ? "\(start)|\(items[start].zoomID)" : "" }

    public init(items: [Item], start: Int) {
        self.items = items
        self.start = items.isEmpty ? 0 : min(max(start, 0), items.count - 1)
    }

    /// A picture drawn small in the message `seq`.
    public static func zoomID(seq: Int, path: String) -> String { "\(seq)|\(path)" }

    /// The pictures shown under `messages` (deleted ones left out) — those they came with and those their words name, read
    /// from the folder their writer works in (`cwd`, by handle; lead #4225) — opened on `tapped` in the message `tappedIn`. A picture sent
    /// again is paged through once, where it first was — as the one tapped, when it is (review #1064, #1106: its sender
    /// and time, and where it opens out of, even from a topic's reply the room has not).
    public static func of(_ messages: [RoomMessage], tapped: String, in tappedIn: RoomMessage? = nil,
                          cwd: (String) -> String? = { _ in nil }) -> RoomPictureSet {
        var all: [Item] = []
        var place: [String: Int] = [:]
        for message in messages where !message.deleted {
            for file in RoomTextFiles.shown(under: message, cwd: cwd(message.from)) where RoomMessage.isPicture(file) && place[file] == nil {
                place[file] = all.count
                all.append(Item(path: file, from: message.from, at: message.at, seq: message.seq))
            }
        }
        let tappedItem = tappedIn.map { Item(path: tapped, from: $0.from, at: $0.at, seq: $0.seq) } ?? Item(path: tapped, from: "", at: 0, seq: 0)
        if let i = place[tapped] {
            if tappedIn != nil { all[i] = tappedItem }
        } else {
            place[tapped] = all.count
            all.append(tappedItem)
        }
        return RoomPictureSet(items: all, start: place[tapped] ?? 0)
    }
}

import AgentSwitchLive
import XCTest
@testable import AgentSwitchKit
@testable import AgentSwitchLiveUI

/// The rooms in the Live Activity (ios-island-chat-brief.md, user #418): `GET /live` read, a room's new message for you
/// picked out, the state built and kept under ActivityKit's 4 KB. Made-up rooms, members and nodes only.
final class LiveChatTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_765_400_000)
    private var ms: Int { Int(now.timeIntervalSince1970 * 1000) }
    private let face = "{\"rows\":[\"#...#\",\".###.\",\"#.#.#\",\"..#..\",\"#####\"],\"color\":3}"

    private func feed(_ rooms: String, rows: String = "[]", at: Int? = nil) throws -> LiveFeed {
        try JSONDecoder().decode(LiveFeed.self, from: Data(#"{"rows":\#(rows),"running":0,"waiting":0,"ended":[],"now":\#(at ?? ms),"rooms":\#(rooms)}"#.utf8))
    }

    private func room(_ id: String, seq: Int, toYou: Bool, at: Int? = nil, unread: Int = 1, node: String? = nil) -> String {
        #"{"id":"\#(id)","name":"Room \#(id)","unread":\#(unread),"forYou":\#(toYou),"questions":0,"working":0,"#
            + #""last":{"seq":\#(seq),"from":"api","text":"hello","toYou":\#(toYou),"at":\#(at ?? ms),"face":\#(face),"avatar":null},"faces":[]"#
            + (node.map { #","node":{"id":"\#($0)","name":"studio-mini"}"# } ?? "") + "}"
    }

    func testLiveIsReadWithoutOtherNodes() throws {
        let rows = #"""
        [{"kind":"terminal","id":"t1","title":"a","step":"","startedAt":1,"needsYou":false,
          "seat":{"room":"r1","roomName":"Launch","handle":"api","face":\#(face),"avatar":null}},
         {"kind":"terminal","id":"t2","title":"b","step":"","startedAt":1,"needsYou":false,"node":{"id":"n2","name":"studio-mini"},
          "seat":{"room":"r9","roomName":"Far","handle":"far","face":null}},
         {"kind":"terminal","id":"t3","title":"c","step":"","startedAt":1,"needsYou":false}]
        """#
        let got = try feed("[\(room("r1", seq: 4, toYou: true)),\(room("r2", seq: 1, toYou: false, node: "n2"))]", rows: rows)
        XCTAssertEqual(got.rooms.map(\.id), ["r1"], "another node's room is not this phone's to open")
        XCTAssertEqual(got.seats.keys.sorted(), ["t1"])
        XCTAssertEqual(got.seats["t1"]?.handle, "api")
        XCTAssertEqual(got.seats["t1"]?.face?.color, 3)
        XCTAssertEqual(got.rooms.first?.last?.toYou, true)
        XCTAssertEqual(got.now, now)
        // A service before rooms: none, and nothing fails.
        XCTAssertTrue(try JSONDecoder().decode(LiveFeed.self, from: Data(#"{"rows":[],"now":1}"#.utf8)).rooms.isEmpty)
    }

    func testAMessageForYouPopsOnceAndNotInTheRoomOnScreen() throws {
        var messages = LiveMessages()
        // What is there when the phone first reads is known, unless it was said just now.
        XCTAssertNil(messages.receive(try feed("[\(room("r1", seq: 4, toYou: true, at: ms - 60_000))]"), watching: nil))
        XCTAssertEqual(messages.receive(try feed("[\(room("r1", seq: 5, toYou: true))]"), watching: nil)?.id, "r1")
        XCTAssertNil(messages.receive(try feed("[\(room("r1", seq: 5, toYou: true))]"), watching: nil), "once")
        XCTAssertNil(messages.receive(try feed("[\(room("r1", seq: 6, toYou: false))]"), watching: nil), "not for you")
        XCTAssertNil(messages.receive(try feed("[\(room("r1", seq: 7, toYou: true))]"), watching: "r1"), "the room is on screen")
        // A room new to the list with a message said just now: shown; said long ago: not.
        XCTAssertEqual(messages.receive(try feed("[\(room("r1", seq: 7, toYou: true)),\(room("r2", seq: 1, toYou: true))]"), watching: nil)?.id, "r2")
        XCTAssertNil(messages.receive(try feed("[\(room("r3", seq: 9, toYou: true, at: ms - 120_000))]"), watching: nil))
    }

    func testTheStateCarriesRoomsAndTheMessage() throws {
        let rows = #"[{"kind":"terminal","id":"t1","title":"a","step":"","startedAt":1,"needsYou":false,"seat":{"room":"r1","roomName":"Room r1","handle":"api","face":\#(face)}}]"#
        let quiet = #"{"id":"q","name":"Quiet","unread":0,"forYou":false,"questions":0,"working":0,"last":null,"faces":[]}"#
        let got = try feed("[\(room("r1", seq: 4, toYou: true)),\(room("r2", seq: 1, toYou: false)),\(quiet),\(room("r3", seq: 1, toYou: false)),\(room("r4", seq: 1, toYou: false))]", rows: rows)
        let state = try XCTUnwrap(LiveSummary.state(terminals: [], feed: got, message: got.rooms[0], now: now))
        XCTAssertEqual(state.roomList.map(\.id), ["r1", "r2", "r3"], "a quiet room is left out; three at most")
        XCTAssertEqual(state.message?.id, "r1")
        XCTAssertEqual(state.phase, .message)
        XCTAssertEqual(state.face?.initial, "A", "who said it (its letter only: the name is said beside it)")
        XCTAssertNil(state.roomList.first?.last, "under the message only the rooms' counts ride")
        XCTAssertEqual(state.unread, 3)
        XCTAssertEqual(state.link, LiveLink.room("r1"))
        XCTAssertEqual(state.message?.last?.face?.lit(0, 0), true)
        XCTAssertEqual(state.message?.last?.face?.lit(1, 0), false)
        XCTAssertEqual(state.message?.last?.face?.lit(4, 4), true)
        // Rooms alone keep the activity; none at all ends it.
        let list = try XCTUnwrap(LiveSummary.state(terminals: [], feed: got, now: now))
        XCTAssertEqual(list.phase, .chat)
        XCTAssertEqual(list.roomList.first?.last?.text, "hello")
        XCTAssertEqual(list.roomList.first?.faces.count, 0)
        XCTAssertNil(LiveSummary.state(terminals: [], feed: try feed("[\(quiet)]"), now: now))
        XCTAssertNil(LiveSummary.state(terminals: []))
        // An old state, saved before the rooms, still reads.
        let old = #"{"rows":[],"running":0,"waiting":0}"#
        XCTAssertTrue(try JSONDecoder().decode(LiveState.self, from: Data(old.utf8)).roomList.isEmpty)
        // A face as 1.5.5 wrote it, with its long keys; and back and forth with the short ones.
        let long = try JSONDecoder().decode(LiveState.Avatar.self, from: Data(#"{"handle":"api","bits":1,"color":3}"#.utf8))
        XCTAssertEqual(long, LiveState.Avatar(handle: "api", bits: 1, color: 3))
        let short = LiveState.Avatar(handle: "api", bits: nil, color: 3, pic: "abc")
        XCTAssertEqual(try JSONDecoder().decode(LiveState.Avatar.self, from: JSONEncoder().encode(short)), short)
    }

    /// ActivityKit keeps a state under 4 KB: the longest it can be — three terminals and three rooms with every text at its
    /// longest in three-byte characters, and a message — fits.
    func testTheLongestStateIsUnderFourKilobytes() throws {
        let long = String(repeating: "群", count: 400)
        let member = (0..<6).map { RoomFace(rows: ["#####", "#####", "#####", "#####", "#####"], color: $0) }
        // Every one with a chosen avatar drawn as a picture: its name rides too (user #432).
        let chosen = (0..<6).map { RoomAvatar(classic: RoomClassicAvatar(emoji: "🦊", bg: $0)) }
        let drawn = Set(chosen.compactMap { LiveSummary.picture($0, classic: true)?.name })
        let rooms = (0..<6).map { i in
            LiveFeed.Room(id: String(repeating: "r", count: 30) + "\(i)", name: long, unread: 120, forYou: true, questions: 2, working: 3,
                          last: .init(seq: 1, from: long, text: long, at: now, toYou: true, face: member[i], avatar: chosen[i]),
                          faces: (0..<6).map { .init(handle: long, face: member[$0], avatar: chosen[$0]) })
        }
        let seats = Dictionary(uniqueKeysWithValues: (0..<3).map { ("t\($0)", LiveFeed.Seat(room: String(repeating: "r", count: 31), roomName: long, handle: long, face: member[0], avatar: chosen[$0])) })
        let state = try XCTUnwrap(LiveSummary.state(terminals: [], feed: LiveFeed(rooms: rooms, seats: seats, now: now), message: rooms[0], now: now, classic: true, drawn: drawn))
        let rows = (0..<3).map { i in
            LiveSummary.row(TerminalInfo(id: "t\(i)", harness: "claude-code", cwd: "/Users/me/p", name: long, status: .waiting, createdAt: 1, lastOutputAt: 1,
                                         permissions: [TerminalPermission(id: "p", tool: "Bash", summary: long, at: 1)]), seat: seats["t\(i)"], look: .init(classic: true, drawn: drawn))
        }
        let list = try XCTUnwrap(LiveSummary.state(terminals: [], feed: LiveFeed(rooms: rooms, seats: seats, now: now), now: now, classic: true, drawn: drawn))
        XCTAssertNotNil(list.roomList.first?.faces.first?.pic)
        for full in [LiveState(rows: rows, running: 3, waiting: 0, classic: true, rooms: state.roomList, message: state.message),
                     LiveState(rows: rows, running: 3, waiting: 0, classic: true, rooms: list.roomList)] {
            let bytes = try JSONEncoder().encode(full).count
            XCTAssertLessThan(bytes, 3700, "\(bytes) bytes: ActivityKit takes 4096 at most; room to spare")
        }
    }

    /// The list's three: one waiting and one at work beside the rooms, the rest to the rooms.
    func testTheListShareOfEach() {
        func row(_ id: String, asks: Bool) -> LiveState.Row { .init(id: id, title: id, step: "", model: nil, startedAt: now, needsYou: asks) }
        let rooms = (1...3).map { LiveState.Room(id: "r\($0)", name: "R\($0)", unread: 1) }
        func ids(_ s: LiveState) -> [String] { ChatList.entries(s).map(\.id) }
        XCTAssertEqual(ids(LiveState(rows: [row("w1", asks: true), row("w2", asks: true), row("b1", asks: false)], running: 1, waiting: 2, rooms: rooms)),
                       ["a:w1", "r:r1", "t:b1"])
        XCTAssertEqual(ids(LiveState(rows: [row("b1", asks: false), row("b2", asks: false)], running: 2, waiting: 0, rooms: rooms)), ["r:r1", "r:r2", "t:b1"])
        XCTAssertEqual(ids(LiveState(rows: [row("b1", asks: false), row("b2", asks: false)], running: 2, waiting: 0, rooms: [rooms[0]])), ["r:r1", "t:b1", "t:b2"])
        XCTAssertEqual(ids(LiveState(rows: [], running: 0, waiting: 0, rooms: rooms)), ["r:r1", "r:r2", "r:r3"])
        // The island's two: a room keeps its place beside what waits.
        func two(_ s: LiveState) -> [String] { ChatList.entries(s, limit: 2).map(\.id) }
        XCTAssertEqual(two(LiveState(rows: [row("w1", asks: true), row("b1", asks: false)], running: 1, waiting: 1, rooms: rooms)), ["a:w1", "r:r1"])
        XCTAssertEqual(two(LiveState(rows: [row("b1", asks: false)], running: 1, waiting: 0, rooms: rooms)), ["r:r1", "t:b1"])
        XCTAssertEqual(two(LiveState(rows: [row("w1", asks: true), row("w2", asks: true)], running: 0, waiting: 2, rooms: [])), ["a:w1", "a:w2"])
    }
}

/// The members' chosen avatars on the island (user #432): a picture's name in the state, never the picture; a 5 × 5 one
/// as its bits.
final class LivePictureTests: XCTestCase {
    private let grid = RoomAvatar(pixel: .grid(id: "p-cat", palette: ["ffffff", "000000"], rows: Array(repeating: "0101010101010101", count: 16)))
    private let emoji = RoomAvatar(classic: RoomClassicAvatar(emoji: "🦊", bg: 4))

    func testWhatIsDrawnAsAPictureInEachLook() throws {
        let pixel = try XCTUnwrap(LiveSummary.picture(grid, classic: false))
        XCTAssertEqual(pixel.name.count, 12)
        XCTAssertEqual(pixel.name, LiveSummary.picture(grid, classic: false)?.name, "the same picture, the same name")
        XCTAssertNil(LiveSummary.picture(grid, classic: true), "no emoji chosen: the classic look draws a face")
        XCTAssertNotEqual(LiveSummary.picture(emoji, classic: true)?.name, pixel.name)
        XCTAssertNil(LiveSummary.picture(emoji, classic: false))
        XCTAssertNil(LiveSummary.picture(nil, classic: false))
        // A 5 × 5 face chosen rides as bits.
        let drawn = RoomAvatar(pixel: .face(id: nil, face: RoomFace(rows: ["#....", ".....", ".....", ".....", "....#"], color: 7)))
        let a = LiveSummary.avatar("cat", RoomFace(rows: ["#####"], color: 1), drawn)
        XCTAssertNil(a.pic)
        XCTAssertEqual(a.color, 7)
        XCTAssertTrue(a.lit(0, 0) && a.lit(4, 4) && !a.lit(1, 0))
    }

    func testTheStateNamesThePicturesTheAppDraws() throws {
        let seat = LiveFeed.Seat(room: "r1", roomName: "Launch", handle: "cat", avatar: grid)
        let room = LiveFeed.Room(id: "r1", name: "Launch", unread: 1, last: .init(seq: 1, from: "fox", text: "hi", at: Date(), avatar: emoji),
                                 faces: [.init(handle: "cat", avatar: grid), .init(handle: "fox", avatar: emoji)])
        let feed = LiveFeed(rooms: [room], seats: ["t1": seat], now: Date())
        XCTAssertEqual(Set(LiveSummary.pictures(feed, classic: false).keys), [LiveSummary.picture(grid, classic: false)!.name])
        XCTAssertEqual(Set(LiveSummary.pictures(feed, classic: true).keys), [LiveSummary.picture(emoji, classic: true)!.name])
        let fox = try XCTUnwrap(LiveSummary.picture(emoji, classic: true)?.name)
        let state = try XCTUnwrap(LiveSummary.state(terminals: [], feed: feed, classic: true, drawn: [fox]))
        XCTAssertEqual(state.roomList.first?.last?.face?.pic, fox)
        XCTAssertEqual(state.roomList.first?.faces.map(\.pic), [nil, fox])
        // No app group (a free signature without it): nothing drawn, nothing named — the faces as before.
        let bare = try XCTUnwrap(LiveSummary.state(terminals: [], feed: feed, classic: true))
        XCTAssertEqual(bare.roomList.first?.faces.map(\.pic), [nil, nil])
        XCTAssertNil(LivePictures.url("../x", in: URL(fileURLWithPath: "/tmp")), "only a name the app made")
    }

    #if os(macOS)
    func testTheWidgetReadsThePictureAndOtherwiseDrawsTheFace() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-pictures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }
        let png = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent("abc123.png"))
        XCTAssertNotNil(LiveAvatar.picture("abc123", in: folder))
        XCTAssertNil(LiveAvatar.picture("missing", in: folder))
        XCTAssertNil(LiveAvatar.picture(nil, in: folder))
    }
    #endif
}

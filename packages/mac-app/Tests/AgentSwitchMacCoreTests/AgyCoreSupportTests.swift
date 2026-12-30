import XCTest
@testable import AgentSwitchMacCore

/// P1/P2 agy core support (#5081): antigravity aliases, tool word normalization, ScreenChoices.Option.key, and room recall excluding agy.
final class AgyCoreSupportTests: XCTestCase {
    func testAntigravityAliasesInBrowserModelsAndPixelIcons() {
        let owner = BrowserOwner(kind: .terminal, id: "t1", label: "Antigravity · AgentSwitch")
        XCTAssertEqual(owner.harness, "agy")
        XCTAssertEqual(PixelIcon.agent(for: "antigravity"), .agentAgy)
        XCTAssertEqual(PixelIcon.agent(for: "agy"), .agentAgy)
    }

    func testAgyToolNamesNormalized() {
        XCTAssertEqual(RecordDisplay.toolWord("run_command"), "Run")
        XCTAssertEqual(RecordDisplay.toolWord("view_file"), "Read")
        XCTAssertEqual(RecordDisplay.toolWord("read_file"), "Read")
        XCTAssertEqual(RecordDisplay.toolWord("write_to_file"), "Edit")
        XCTAssertEqual(RecordDisplay.toolWord("replace_file_content"), "Edit")
        XCTAssertEqual(RecordDisplay.toolWord("multi_replace_file_content"), "Edit")
        XCTAssertEqual(RecordDisplay.toolWord("grep_search"), "Search")
        XCTAssertEqual(RecordDisplay.toolWord("find_by_name"), "Search")
        XCTAssertEqual(RecordDisplay.toolWord("list_dir"), "Search")
        XCTAssertEqual(RecordDisplay.toolWord("search_web"), "Web")
        XCTAssertEqual(RecordDisplay.toolWord("read_url_content"), "Web")
    }

    func testScreenChoicesDecodesOptionKeyForZeroSkip() throws {
        let json = #"{"title":"评分","options":[{"label":"跳过","key":"0"},{"label":"满意","detail":"很好"}],"selected":0}"#
        let choices = try JSONDecoder().decode(ScreenChoices.self, from: Data(json.utf8))
        XCTAssertEqual(choices.options.count, 2)
        XCTAssertEqual(choices.options[0].key, "0")
        XCTAssertEqual(choices.options[0].label, "跳过")
        XCTAssertNil(choices.options[1].key)
    }

    func testRoomRecallSupportsAgyAndExcludesGrokSeats() throws {
        func seat(_ h: String, agent: String) -> String {
            #"{"handle":"\#(h)","kind":"session","terminal":"t-\#(h)","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","card":{"agent":"\#(agent)","name":"\#(h)","cwd":"/tmp","node":"Mac"}}"#
        }
        func msg(_ seq: Int, from: String, to: [String]) -> String {
            let toJSON = to.map { #""\#($0)""# }.joined(separator: ",")
            return #"{"seq":\#(seq),"from":"\#(from)","to":[\#(toJSON)],"text":"hi","at":1}"#
        }

        // Room with only agy seat: offers .rewind and includes @ag (#6813).
        let agyOnlyJSON = #"{"room":{"id":"r1","name":"n","topic":"","paused":false,"lastSeq":2,"readSeq":2},"seats":[\#(seat("ag", agent: "agy"))],"messages":[\#(msg(1, from: "you", to: ["ag"])),\#(msg(2, from: "ag", to: ["you"]))]}"#
        let agyOnly = try JSONDecoder().decode(Room.self, from: Data(agyOnlyJSON.utf8))
        XCTAssertTrue(RoomSelection.canRewind(agyOnly.sessions[0]))
        XCTAssertEqual(RoomSelection(agyOnly.messages[0]).ways(in: agyOnly), [.delete, .tell, .rewind])
        XCTAssertEqual(RoomSelection(agyOnly.messages[1]).ways(in: agyOnly), [.delete, .rewind])
        XCTAssertEqual(RoomSelection(agyOnly.messages[0]).goingBack(in: agyOnly), ["ag"])
        XCTAssertTrue(RoomSelection(agyOnly.messages[0]).says(.rewind, in: agyOnly).contains("会退回的成员：@ag"))

        // Room with only grok seat: never offers .rewind.
        let grokOnlyJSON = #"{"room":{"id":"r2","name":"n","topic":"","paused":false,"lastSeq":2,"readSeq":2},"seats":[\#(seat("gk", agent: "grok"))],"messages":[\#(msg(1, from: "you", to: ["gk"])),\#(msg(2, from: "gk", to: ["you"]))]}"#
        let grokOnly = try JSONDecoder().decode(Room.self, from: Data(grokOnlyJSON.utf8))
        XCTAssertFalse(RoomSelection.canRewind(grokOnly.sessions[0]))
        XCTAssertEqual(RoomSelection(grokOnly.messages[0]).ways(in: grokOnly), [.delete, .tell])
        XCTAssertEqual(RoomSelection(grokOnly.messages[1]).ways(in: grokOnly), [.delete])
        XCTAssertEqual(RoomSelection(grokOnly.messages[0]).goingBack(in: grokOnly), [])

        // Mixed room (grok + agy): message touching only grok omits .rewind; touching both rewinds only agy.
        let mixedJSON = #"{"room":{"id":"r3","name":"n","topic":"","paused":false,"lastSeq":2,"readSeq":2},"seats":[\#(seat("gk", agent: "grok")),\#(seat("ag", agent: "agy"))],"messages":[\#(msg(1, from: "you", to: ["gk"])),\#(msg(2, from: "gk", to: ["ag"]))]}"#
        let mixed = try JSONDecoder().decode(Room.self, from: Data(mixedJSON.utf8))
        XCTAssertEqual(RoomSelection(mixed.messages[0]).ways(in: mixed), [.delete, .tell])
        let both = RoomSelection(mixed.messages[1])
        XCTAssertEqual(both.ways(in: mixed), [.delete, .tell, .rewind])
        XCTAssertEqual(both.goingBack(in: mixed), ["ag"])
        XCTAssertTrue(both.says(.rewind, in: mixed).contains("会退回的成员：@ag"))
        XCTAssertFalse(both.says(.rewind, in: mixed).contains("@gk"))

        // Remote agy seat alone: omits .rewind and excludes from goingBack (#6834).
        let remoteSeat = #"{"handle":"ag-remote","kind":"session","terminal":"t-r","nodeId":"peer-b","from":"Mac B","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle","card":{"agent":"agy","name":"ag-remote","cwd":"/tmp","node":"Mac B"}}"#
        let remoteOnlyJSON = #"{"room":{"id":"r4","name":"n","topic":"","paused":false,"lastSeq":1,"readSeq":1},"seats":[\#(remoteSeat)],"messages":[\#(msg(1, from: "you", to: ["ag-remote"]))]}"#
        let remoteOnly = try JSONDecoder().decode(Room.self, from: Data(remoteOnlyJSON.utf8))
        XCTAssertTrue(remoteOnly.sessions[0].isRemote)
        XCTAssertFalse(RoomSelection.canRewind(remoteOnly.sessions[0]))
        XCTAssertEqual(RoomSelection(remoteOnly.messages[0]).ways(in: remoteOnly), [.delete, .tell])
        XCTAssertEqual(RoomSelection(remoteOnly.messages[0]).goingBack(in: remoteOnly), [])

        // Mixed local + remote agy seats: rewinds only the local agy seat.
        let mixedRemoteJSON = #"{"room":{"id":"r5","name":"n","topic":"","paused":false,"lastSeq":1,"readSeq":1},"seats":[\#(seat("ag", agent: "agy")),\#(remoteSeat)],"messages":[\#(msg(1, from: "you", to: ["ag", "ag-remote"]))]}"#
        let mixedRemote = try JSONDecoder().decode(Room.self, from: Data(mixedRemoteJSON.utf8))
        let bothNodes = RoomSelection(mixedRemote.messages[0])
        XCTAssertEqual(bothNodes.ways(in: mixedRemote), [.delete, .tell, .rewind])
        XCTAssertEqual(bothNodes.goingBack(in: mixedRemote), ["ag"])
        XCTAssertFalse(bothNodes.says(.rewind, in: mixedRemote).contains("@ag-remote"))
    }
}

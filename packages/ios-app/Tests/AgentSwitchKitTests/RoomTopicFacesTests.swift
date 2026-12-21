@testable import AgentSwitchKit
import XCTest

/// The followed topics' faces (lead #2362, user #2355): who wrote their last replies and their owner, with their faces
/// and avatars, the user's with the name they go by; a service without them drawn as before. Made-up names only.
final class RoomTopicFacesTests: XCTestCase {
    private func followed(_ json: String) throws -> RoomFollowedTopic {
        try JSONDecoder().decode(RoomFollowedTopic.self, from: Data(json.utf8))
    }

    func testFacesAreReadWithTheUsersName() throws {
        let topic = try followed(#"""
        {"room":"r","roomName":"设计","n":3,"title":"t","replies":2,"last":{"seq":9,"from":"you","at":9,"text":"好"},"unseen":false,"closed":false,
         "recent":[{"seq":8,"from":"api","text":"改好了","at":8},{"seq":9,"from":"you","text":"好","at":9}],
         "faces":[{"handle":"you","kind":"user","face":null,"avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🦊","bg":3}},"name":"小林"},
                  {"handle":"api","kind":"session","face":{"rows":["#...#",".###.","#.#.#","..#..","#####"],"color":3},"avatar":null},
                  {"handle":"broken","face":7},
                  {"kind":"session"}]}
        """#)
        XCTAssertEqual(topic.faces.map(\.handle), ["you", "api", "broken"], "one with no handle left out")
        let you = try XCTUnwrap(topic.face(of: "you"))
        XCTAssertTrue(you.isUser)
        XCTAssertEqual(you.name, "小林")
        XCTAssertTrue(you.saysName)
        XCTAssertEqual(you.avatar?.classic?.emoji, "🦊")
        XCTAssertNil(you.face)
        let api = try XCTUnwrap(topic.face(of: "api"))
        XCTAssertFalse(api.isUser)
        XCTAssertEqual(api.face?.color, 3)
        XCTAssertNil(api.avatar)
        XCTAssertNil(api.name)
        XCTAssertFalse(api.saysName, "a member's has no name")
        XCTAssertNil(topic.face(of: "broken")?.face, "a face that does not read: none, the rest kept")
        XCTAssertNil(topic.face(of: "web"), "not among them: drawn as before")
        XCTAssertEqual(topic.yourName, .some("小林"))
    }

    func testTheUserWithNoNameAndAnOldService() throws {
        let unnamed = try followed(#"{"room":"r","n":1,"faces":[{"handle":"you","kind":"user","face":null,"avatar":null,"name":null}]}"#)
        XCTAssertEqual(unnamed.face(of: "you")?.saysName, true)
        XCTAssertEqual(unnamed.yourName, .some(nil), "the Mac says the user has set none")
        let old = try followed(#"{"room":"r","n":1,"last":{"seq":1,"from":"you","at":1}}"#)
        XCTAssertTrue(old.faces.isEmpty)
        XCTAssertNil(old.yourName, "nothing said: what is known stays")
        XCTAssertNil(try followed(#"{"room":"r","n":1,"faces":"no"}"#).face(of: "you"))
    }

    /// The topics' list says the user's name for the Mac it came from: the first topic that says it.
    func testTheListSaysTheUsersName() {
        let named = RoomFollowedTopic(room: "r", roomName: "设计", n: 1, title: "t",
                                      faces: [RoomTopicFace(handle: "you", kind: "user", name: "小林", saysName: true)])
        let plain = RoomFollowedTopic(room: "r", roomName: "设计", n: 2, title: "t")
        XCTAssertEqual(RoomFollowedTopic.yourName(in: [plain, named]), .some("小林"))
        XCTAssertNil(RoomFollowedTopic.yourName(in: [plain]))
        XCTAssertNil(RoomFollowedTopic.yourName(in: []))
    }

    /// Review #2388: a rename taken while a read of the topics is on its way — the name that read says is the old one,
    /// and it is not written over the new.
    func testANameReadBeforeARenameIsNotWrittenOverIt() {
        let mac = "mac-rename-\(UUID().uuidString)"
        XCTAssertEqual(YourName.renames(mac), 0)
        XCTAssertEqual(YourName.renames(nil), 0)
        let began = YourName.renames(mac)
        YourName.note("小林", mac: mac, since: began)
        XCTAssertEqual(YourName.of(mac), "小林", "no rename since: written")
        let before = YourName.renames(mac)
        YourName.renamed("阿木", mac: mac)
        XCTAssertEqual(YourName.renames(mac), before + 1)
        YourName.note("小林", mac: mac, since: before)
        XCTAssertEqual(YourName.of(mac), "阿木", "read before the rename: not written")
        YourName.note("阿木二号", mac: mac, since: YourName.renames(mac))
        XCTAssertEqual(YourName.of(mac), "阿木二号", "read after it: written")
        YourName.note("房间里的", mac: mac)
        XCTAssertEqual(YourName.of(mac), "房间里的", "a room's read, as before")
        YourName.renamed(nil, mac: mac)
        XCTAssertNil(YourName.of(mac), "renamed to none")
        XCTAssertEqual(YourName.renames("mac-other-\(UUID().uuidString)"), 0, "by Mac")
    }

    /// Review #2388: the topics are read alone — one begun after a rename does not take the answer of one begun before.
    /// Both requests held and let go in order, not timed: on a slow CI runner sleeps let either one go first (#3960, #3963).
    func testTheTopicsAreReadAlone() async throws {
        let name = LockedBox("小林")
        let gates = ReadsInOrderTests.Gates()
        let transport = FakeTransport { req, n in
            let now = name.value
            await gates.pass(n, held: n < 2)
            let body = #"{"topics":[{"room":"r","n":1,"faces":[{"handle":"you","kind":"user","face":null,"avatar":null,"name":"\#(now)"}]}]}"#
            return (Data(body.utf8), httpResponse(req.url))
        }
        var built = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: transport, token: "tok")
        built.coalescer = ReadCoalescer(joined: { _ in gates.end() })
        let api = built
        async let before = api.followedTopics(etag: nil)
        guard await gates.out(0) else {
            gates.openAll()
            return XCTFail("First request never reached the transport")
        }
        name.withLock { $0 = "阿木" }
        async let second = api.followedTopics(etag: nil)
        let separate = await gates.out(1)
        gates.open(0)
        defer { gates.openAll() }
        XCTAssertTrue(separate, "The second request must reach the transport while the first is pending")
        let first = try await before
        gates.open(1)
        let after = try await second
        let said: (String??) = after.flatMap { RoomFollowedTopic.yourName(in: $0.topics) }
        let saidBefore: (String??) = first.flatMap { RoomFollowedTopic.yourName(in: $0.topics) }
        XCTAssertEqual(said, .some("阿木"))
        XCTAssertEqual(saidBefore, .some("小林"))
        XCTAssertEqual(transport.requests.count, 2)
    }
}

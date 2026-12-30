import AgentSwitchLive
import XCTest
@testable import AgentSwitchKit

/// Chat Room on the phone (docs/chatroom-v0.md): the Mac's answers read as given, a seat's state in the room's words,
/// what a message still has to reach, the timeline's rows, the `@name` being typed, and the calls as the service
/// takes them.
final class RoomTests: XCTestCase {
    private let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)

    /// `GET /rooms/:id` as the service answers (api/rooms.ts `whole`).
    private static let room = #"""
    {"room":{"id":"a1b2c3d4e5","name":"登录","topic":"先定接口","paused":false,"createdAt":1763800000000,"createdBy":"you","lastSeq":4,"readSeq":2},
     "seats":[
       {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":1763800000000,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
       {"handle":"daemon","kind":"session","terminal":"t1","face":{"rows":["#.#.#",".###.","##.##",".###.","#.#.#"],"color":3},"joinedAt":1763800000001,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"idle",
        "card":{"agent":"claude-code","name":"daemon","cwd":"/w/daemon","model":"fable","profile":"Work","color":"mint","mode":"default","node":null}},
       {"handle":"mac-app","kind":"session","terminal":"t2","face":{"rows":["##.##","#...#","..#..","#...#","##.##"],"color":12},"joinedAt":1763800000002,"addedBy":"daemon","canAdd":false,"byAgent":true,"left":null,"state":"reconnecting",
        "card":{"agent":"codex","name":"Mac App","cwd":"/w/Mac App","model":null,"profile":null,"mode":null,"node":null}},
       {"handle":"web","kind":"session","terminal":"t3","face":null,"joinedAt":1763800000003,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"signed_out","card":null},
       {"handle":"old","kind":"session","terminal":"t4","face":null,"joinedAt":1763800000004,"addedBy":"you","canAdd":false,"byAgent":false,"left":1763800009000,"state":"exited","card":null},
       {"handle":"new","kind":"session","terminal":"t5","face":null,"joinedAt":1763800000005,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"dreaming","card":null}],
     "messages":[
       {"seq":1,"from":"you","to":["daemon"],"text":"@daemon 接口改完了吗","at":1763800100000},
       {"seq":2,"from":"daemon","to":["you","mac-app"],"replyTo":1,"text":"改完了 @you，`/login` 多了 expiresAt。@mac-app 跟一下","at":1763800160000},
       {"seq":3,"from":"daemon","to":[],"text":"只是记一笔","at":1763800170000},
       {"seq":4,"from":"you","to":["mac-app","web"],"text":"@mac-app @web 先停","at":1763800900000}],
     "receipts":{"2":{"mac-app":"queued"},"4":{"web":"ended","mac-app":"sent","x":"flying"},"oops":{"a":"sent"}}}
    """#

    private static let list = #"""
    {"rooms":[
      {"id":"a1b2c3d4e5","name":"登录","topic":"先定接口","paused":false,"createdAt":1,"members":3,
       "faces":[{"handle":"daemon","face":{"rows":["#.#.#",".###.","##.##",".###.","#.#.#"],"color":3}}],
       "last":{"seq":4,"from":"daemon","text":"改完了\n见附注","at":1763800900000},"unread":2,"forYou":true},
      {"id":"ffffffffff","name":"空的","topic":"","paused":true,"createdAt":2,"members":1,"faces":[],"last":null,"unread":0,"forYou":false}]}
    """#

    func testARoomIsReadAsTheServiceGivesIt() throws {
        let room = try JSONDecoder().decode(RoomDetail.self, from: Data(Self.room.utf8))
        XCTAssertEqual(room.room.name, "登录")
        XCTAssertEqual([room.room.lastSeq, room.room.readSeq], [4, 2])
        XCTAssertEqual(room.seats.map(\.handle), ["you", "daemon", "mac-app", "web", "old", "new"])
        XCTAssertEqual(room.sessions.map(\.handle), ["daemon", "mac-app", "web", "new"])   // not the user, not one that left
        XCTAssertTrue(try XCTUnwrap(room.seat("you")).isUser)
        let daemon = try XCTUnwrap(room.seat("daemon"))
        XCTAssertEqual(daemon.state, .idle)
        XCTAssertEqual(daemon.card, SeatCard(agent: "claude-code", name: "daemon", cwd: "/w/daemon", model: "fable", profile: "Work", color: .mint, mode: "default"))
        XCTAssertEqual(daemon.face?.cells.count, 16)
        XCTAssertTrue([daemon.canAdd, !daemon.byAgent, daemon.here].allSatisfy { $0 })
        let mac = try XCTUnwrap(room.seat("mac-app"))
        XCTAssertEqual([mac.byAgent, mac.canAdd], [true, false])
        XCTAssertEqual(mac.addedBy, "daemon")
        XCTAssertNil(mac.card?.profile)
        // A colour out of the ten still names one of them.
        XCTAssertEqual(mac.face?.rgb(dark: true), RoomFace.colorsDark[2])
        XCTAssertEqual(room.seat("web")?.state, .signedOut)
        XCTAssertEqual(room.seat("old")?.here, false)
        // A state this app does not know is no state, not a failure to read the room.
        XCTAssertNil(room.seat("new")?.state)
        XCTAssertEqual(room.messages.map(\.seq), [1, 2, 3, 4])
        XCTAssertEqual(room.message(2)?.replyTo, 1)
        XCTAssertEqual(room.messages[0].date, Date(timeIntervalSince1970: 1_763_800_100))
        // Receipts by number; what is not a number or not a receipt is left out.
        XCTAssertEqual(room.receipts, [2: ["mac-app": .queued], 4: ["web": .ended, "mac-app": .sent]])
    }

    /// The user's name (user #591) on their seat, blank read as none; a message posted for a member that said nothing
    /// in the room (user #586) is `relayed`.
    func testTheUsersNameAndARelayedMessageAreRead() throws {
        let seat = { (json: String) in try JSONDecoder().decode(RoomSeat.self, from: Data(json.utf8)) }
        XCTAssertEqual(try seat(#"{"handle":"you","kind":"user","name":"小林"}"#).name, "小林")
        XCTAssertNil(try seat(#"{"handle":"you","kind":"user","name":null}"#).name)
        XCTAssertNil(try seat(#"{"handle":"you","kind":"user","name":""}"#).name)
        XCTAssertNil(try seat(#"{"handle":"you","kind":"user"}"#).name)
        let message = { (json: String) in try JSONDecoder().decode(RoomMessage.self, from: Data(json.utf8)) }
        XCTAssertTrue(try message(#"{"seq":5,"from":"daemon","text":"改好了","relayed":true}"#).relayed)
        XCTAssertFalse(try message(#"{"seq":5,"from":"daemon","text":"改好了"}"#).relayed)
        XCTAssertFalse(try message(#"{"seq":5,"from":"daemon","text":"改好了","relayed":null}"#).relayed)

        // Each Mac its own (review #1037): a name read late from one is not the other's.
        let was = YourName.mac
        defer { YourName.show(was) }
        YourName.show("mac-b")
        XCTAssertEqual(RoomSeat.youWord, "You")
        YourName.note("小林", mac: "mac-a")
        XCTAssertEqual(RoomSeat.youWord, "You", "Mac A's name, read after B was shown")
        YourName.note("阿B", mac: "mac-b")
        XCTAssertEqual(RoomSeat.youWord, "阿B")
        YourName.show("mac-a")
        XCTAssertEqual(RoomSeat.youWord, "小林")
        XCTAssertEqual(YourName.word("mac-b"), "阿B")
        YourName.show(nil)
        XCTAssertEqual(RoomSeat.youWord, "You")
        YourName.note(nil, mac: "mac-a")
        XCTAssertNil(YourName.of("mac-a"))
        // A room kept on the phone says an old name: not over one the Mac said, cleared or not (review #1159).
        YourName.note("旧名", mac: "mac-a", kept: true)
        XCTAssertNil(YourName.of("mac-a"), "the Mac said it has none")
        YourName.note("新名", mac: "mac-b")
        YourName.note("旧名", mac: "mac-b", kept: true)
        XCTAssertEqual(YourName.of("mac-b"), "新名")
        // Before the Mac has said anything, the kept one is shown, and gives way to the Mac's.
        YourName.note("旧名", mac: "mac-c", kept: true)
        XCTAssertEqual(YourName.of("mac-c"), "旧名")
        YourName.note("新名", mac: "mac-c")
        XCTAssertEqual(YourName.of("mac-c"), "新名")
    }

    /// Topics (the Mac's #568): read off the room and its messages, a topic's foot keeps the next message apart, and
    /// the calls go as the service takes them.
    func testTopicsAreReadAndTheirCallsGoAsTheServiceTakesThem() async throws {
        let detail = try JSONDecoder().decode(RoomDetail.self, from: Data(#"""
        {"room":{"id":"r1","name":"登录","topic":"","paused":false,"createdAt":1,"createdBy":"you","lastSeq":9,"readSeq":9},"seats":[],
         "messages":[{"seq":3,"from":"web","text":"根因在回调地址","at":1000},{"seq":4,"from":"web","text":"接着说","at":2000},
                     {"seq":9,"from":"daemon","text":"定了","at":3000,"topic":3,"alsoRoom":true}],
         "topics":{"3":{"replies":5,"last":{"seq":9,"from":"daemon","at":3000},"people":["web","daemon"],"followers":["you","web"],"seen":7},
                   "5":{"replies":2,"last":{"seq":8,"from":"you","at":2500},"people":["you"],"closed":{"at":2600,"by":"you","text":"不改了"}},
                   "x":{"replies":1}}}
        """#.utf8))
        XCTAssertEqual(detail.topics.keys.sorted(), [3, 5])
        let three = try XCTUnwrap(detail.topics[3])
        XCTAssertTrue(three.unseen)             // the last is another's, after what was read
        XCTAssertTrue(three.followed)
        XCTAssertNil(three.closed)
        XCTAssertFalse(try XCTUnwrap(detail.topics[5]).unseen)   // the user's own last word
        XCTAssertEqual(detail.topics[5]?.closed?.text, "不改了")
        XCTAssertEqual(RoomTopicInfo(replies: 1, last: .init(seq: 6, from: "web", at: 1), seen: 6).unseen, false)
        XCTAssertEqual(detail.messages[2].topic, 3)
        XCTAssertTrue(detail.messages[2].alsoRoom)
        XCTAssertNil(detail.messages[0].topic)
        XCTAssertFalse(detail.messages[0].alsoRoom)
        // A task's talk is a topic (c3827f79); a Mac before says none.
        XCTAssertEqual(try JSONDecoder().decode(RoomTask.self, from: Data(#"{"n":2,"title":"卡片","state":"doing","topic":33}"#.utf8)).topic, 33)
        XCTAssertNil(try JSONDecoder().decode(RoomTask.self, from: Data(#"{"n":2,"title":"卡片","state":"doing"}"#.utf8)).topic)
        // From a Mac without topics: none.
        XCTAssertTrue(try JSONDecoder().decode(RoomDetail.self, from: Data(Self.room.utf8)).topics.isEmpty)

        // The same speaker's next message does not run on under a topic's foot.
        XCTAssertEqual(RoomRow.rows(Array(detail.messages.prefix(2))).map(\.continues), [false, true])
        XCTAssertEqual(RoomRow.rows(Array(detail.messages.prefix(2)), apart: [3]).map(\.continues), [false, false])

        let transport = FakeTransport { req, _ in
            switch (req.httpMethod ?? "", req.url?.path ?? "") {
            case ("GET", "/rooms/r1/messages"):
                // A service before topics answers with the room's last page: only #3's are kept.
                return (Data(#"{"messages":[{"seq":2,"from":"web","text":"别的","at":1},{"seq":3,"from":"web","text":"根","at":1},{"seq":5,"from":"ios-app","text":"群里答","at":2,"replyTo":3},{"seq":6,"from":"daemon","text":"答","at":2,"topic":3},{"seq":7,"from":"daemon","text":"别的","at":3,"topic":4}],"byTask":{}}"#.utf8), httpResponse(req.url))
            case ("POST", "/rooms/r1/topics/3"):
                return (Data(#"{"topics":{"3":{"replies":1,"closed":{"at":1,"by":"you","text":"好"}}}}"#.utf8), httpResponse(req.url))
            case ("POST", "/rooms/r1/messages"):
                return (Data(#"{"message":{"seq":7,"from":"you","to":[],"text":"好","at":9,"topic":3},"receipts":{}}"#.utf8), httpResponse(req.url, status: 201))
            default:
                return (Data(Self.room.utf8), httpResponse(req.url))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        func sent(_ n: Int) -> String { String(data: transport.requests[n].httpBody ?? Data(), encoding: .utf8) ?? "" }
        func body(_ n: Int) throws -> NSDictionary { try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[n].httpBody)) as? NSDictionary) }

        _ = try await api.room("r1", etag: nil)
        XCTAssertEqual(transport.requests[0].url?.query, "main=1")   // the room's own talk
        let thread = try await api.topicMessages(3, in: "r1")
        XCTAssertEqual(thread.map(\.seq), [3, 5, 6])
        XCTAssertEqual(transport.requests[1].url?.query, "topic=3")
        let after = try await api.markTopic(3, in: "r1", closed: "好")
        XCTAssertEqual(after[3]?.closed?.text, "好")
        XCTAssertEqual(sent(2), #"{"closed":"好"}"#)
        try await api.markTopic(3, in: "r1", closed: "")
        XCTAssertEqual(sent(3), #"{"closed":null}"#)   // opened again
        try await api.markTopic(3, in: "r1", follow: false, seen: 6)
        XCTAssertEqual(try body(4), ["follow": false, "seen": 6] as NSDictionary)
        _ = try await api.say("好", in: "r1", topic: 3, alsoRoom: true)
        XCTAssertEqual(try body(5), ["text": "好", "topic": 3, "alsoRoom": true] as NSDictionary)
        _ = try await api.say("好", in: "r1", topic: 3)
        XCTAssertEqual(try body(6), ["text": "好", "topic": 3] as NSDictionary)
        _ = try await api.say("好", in: "r1")
        XCTAssertEqual(try body(7), ["text": "好"] as NSDictionary)
        _ = try await api.roomMessages("r1", before: 3, limit: 50, main: true)
        XCTAssertTrue(transport.requests[8].url?.query?.contains("main=1") == true)
    }

    /// A talk's first message is the service's `root` where it says one (lead #1832): a reply with a status of its own
    /// is its own talk's, though it answers another and a message in it says otherwise; from a Mac before, reckoned.
    func testATalksFirstMessageIsTheServicesRoot() async throws {
        func api(_ page: String) -> AgentSwitchAPI {
            AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: FakeTransport { req, _ in (Data(page.utf8), httpResponse(req.url)) }, token: "tok")
        }
        let got = try await api(#"{"messages":[{"seq":2,"from":"ios-app","text":"答","at":2,"replyTo":1,"thread":1},{"seq":7,"from":"daemon","text":"再答","at":3,"replyTo":2,"thread":1}],"root":2}"#).conversation(7, in: "r1")
        XCTAssertEqual(got.head, 2)
        XCTAssertEqual(got.messages.map(\.seq), [2, 7])
        let before = try await api(#"{"messages":[{"seq":1,"from":"web","text":"根","at":1},{"seq":7,"from":"daemon","text":"再答","at":3,"replyTo":1,"thread":1}]}"#).conversation(7, in: "r1")
        XCTAssertEqual(before.head, 1)
        XCTAssertEqual(before.messages.map(\.seq), [1, 7])
        // None such: no messages, the root only the one asked back.
        let none = try await api(#"{"messages":[],"root":99999}"#).conversation(99999, in: "r1")
        XCTAssertTrue(none.messages.isEmpty)
    }

    /// A message's replies and its topic, one foot (user #724): answers said in the room count with the topic's
    /// replies, all of them (user #765); with no topic, not when all stand straight under it; a closed topic is its
    /// own line.
    func testAMessagesThreadCountsItsTopicAndItsAnswersInTheRoom() {
        let m = { (seq: Int, from: String, replyTo: Int?) in RoomMessage(seq: seq, from: from, replyTo: replyTo, text: "x", at: Int64(seq)) }
        let talk = [m(1, "you", nil), m(2, "web", 1), m(3, "daemon", nil), m(4, "web", 3), m(5, "you", nil), m(6, "daemon", 1), m(7, "web", nil)]
        let topics = [3: RoomTopicInfo(replies: 2, last: .init(seq: 9, from: "you", at: 9), people: ["you", "daemon"], seen: 9),
                      7: RoomTopicInfo(replies: 1, last: .init(seq: 8, from: "web", at: 8), people: ["web"], closed: .init(text: "好"))]
        let threads = RoomThread.of(talk, topics: topics, readSeq: 5)
        // #1: an answer straight under it and one further down: both counted, both shown in a line; answers alone are
        // no topic followed, so nothing is new (user #782).
        XCTAssertEqual(threads[1], RoomThread(replies: 2, people: ["web", "daemon"], last: .init(seq: 6, from: "daemon", at: 6), unseen: false,
                                              recent: [.init(seq: 2, from: "web", text: "x", at: 2), .init(seq: 6, from: "daemon", text: "x", at: 6)]))
        // #3: its topic's two and the answer straight under it — with a topic, every answer counts, as its page holds
        // them (user #765); read up to #5.
        XCTAssertEqual(threads[3]?.replies, 3)
        XCTAssertEqual(threads[3]?.people, ["you", "daemon", "web"])
        XCTAssertEqual(threads[3]?.last?.seq, 9)
        XCTAssertEqual(threads[3]?.unseen, false)
        // Answers all straight under it say so themselves; a closed topic is its own line.
        XCTAssertNil(RoomThread.of([m(1, "you", nil), m(2, "web", 1)], topics: [:], readSeq: 0)[1])
        XCTAssertNil(threads[7])
        XCTAssertEqual(threads.keys.sorted(), [1, 3])
    }

    /// Topics, the second round (user #782): followed or not (a service before: followed), the last two replies in a
    /// line, the answers in the room; new only in one followed; the user's followed topics in every room.
    func testTopicsAreFollowedShowTheirLastRepliesAndAreListed() async throws {
        let info = { (json: String) in try JSONDecoder().decode(RoomTopicInfo.self, from: Data(json.utf8)) }
        let old = try info(#"{"replies":2,"last":{"seq":9,"from":"web","at":9}}"#)
        XCTAssertTrue(old.following)
        XCTAssertTrue(old.recent.isEmpty)
        XCTAssertNil(old.answers)
        let now = try info(#"""
        {"replies":3,"last":{"seq":9,"from":"web","at":9},"people":["web"],"following":false,"answers":1,
         "recent":[{"seq":7,"from":"daemon","text":"一","at":7},{"seq":8,"from":"web","text":"","at":8,"files":["a.png"]},{"seq":9,"from":"web","text":"x","at":9,"deleted":true}]}
        """#)
        XCTAssertFalse(now.following)
        XCTAssertFalse(now.followed)
        XCTAssertEqual(now.recent.map(\.seq), [8, 9])   // the last two
        XCTAssertEqual(now.recent.map(\.line), ["[文件]", "（已删除）"])
        XCTAssertEqual(now.answers, 1)

        let m = { (seq: Int, from: String, replyTo: Int?) in RoomMessage(seq: seq, from: from, replyTo: replyTo, text: "说 \(seq)", at: Int64(seq)) }
        let talk = [m(1, "you", nil), m(2, "web", nil), m(3, "daemon", 1), m(4, "web", 2)]
        let unfollowed = RoomTopicInfo(replies: 2, last: .init(seq: 9, from: "web", at: 9), seen: 0, following: false,
                                       recent: [.init(seq: 8, from: "daemon", text: "八"), .init(seq: 9, from: "web", text: "九")], answers: 3)
        let threads = RoomThread.of(talk, topics: [1: unfollowed], readSeq: 0)
        XCTAssertEqual(threads[1]?.unseen, false)                  // not followed: nothing new said
        XCTAssertEqual(threads[1]?.replies, 5)                     // the service's count of its answers in the room
        XCTAssertEqual(threads[1]?.recent.map(\.seq), [8, 9])
        let followed = RoomTopicInfo(replies: 2, last: .init(seq: 9, from: "web", at: 9), seen: 0, following: true)
        XCTAssertEqual(RoomThread.of(talk, topics: [1: followed], readSeq: 0)[1]?.unseen, true)
        // Answers alone: no topic to follow; their last two in lines.
        let alone = RoomThread.of([m(2, "web", nil), m(5, "you", nil), m(6, "daemon", 2), m(7, "web", 2)], topics: [:], readSeq: 0)
        XCTAssertEqual(alone[2]?.unseen, false)
        XCTAssertEqual(alone[2]?.recent.map(\.line), ["说 6", "说 7"])

        let transport = FakeTransport { req, _ in
            if req.url?.path == "/rooms/topics" {
                return (Data(#"{"topics":[{"room":"r1","roomName":"登录","n":3,"title":"根因在回调地址","replies":4,"last":{"seq":9,"from":"web","at":9,"text":"复测通过"},"unseen":true,"closed":false},{"room":"r2"}]}"#.utf8), httpResponse(req.url))
            }
            return (Data(#"{"error":"not found"}"#.utf8), httpResponse(req.url, status: 404))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let got = try await api.followedTopics(etag: nil)
        XCTAssertEqual(got?.topics.count, 1)                       // one that does not read is left out
        XCTAssertEqual(got?.topics.first?.id, "r1#3")
        XCTAssertEqual(got?.topics.first?.last?.text, "复测通过")
        XCTAssertTrue(got?.topics.first?.unseen == true)
    }

    func testTheListIsReadAndSaysItsLastLine() throws {
        let list = try JSONDecoder().decode(RoomList.self, from: Data(Self.list.utf8))
        XCTAssertEqual(list.rooms.map(\.id), ["a1b2c3d4e5", "ffffffffff"])
        XCTAssertEqual(list.unread, 2)
        XCTAssertEqual(list.rooms[0].lastLine, "daemon: 改完了 见附注")
        XCTAssertTrue(list.rooms[0].forYou)
        XCTAssertEqual(list.rooms[0].faces.first?.handle, "daemon")
        XCTAssertEqual(list.rooms[1].lastLine, "还没有消息")
        XCTAssertTrue(list.rooms[1].paused)
        XCTAssertEqual(RoomSummary(id: "x", name: "n", topic: "先定接口").lastLine, "先定接口")
        XCTAssertEqual(RoomSummary(id: "x", name: "n", last: .init(seq: 1, from: "you", text: "hi", at: 0)).lastLine, "You: hi")
    }

    func testAStateHasItsWordInEachLookItsMarkAndWhatItMeansForAMessage() {
        XCTAssertEqual(SeatState.allCases.map(\.word), ["Busy", "Waiting", "Idle", "Exited", "Reconnecting", "Limited", "Signed Out", "Blocked", "Error", "Offline"])
        XCTAssertEqual([SeatState.busy, .waiting, .idle, .exited, .signedOut].map { $0.word(in: .classic) }, ["Working", "Needs You", "Ready", "Ended", "Signed Out"])
        XCTAssertEqual(SeatState.busy.word(in: .pixel), "Busy")
        // Amber is what needs the user's hands, red what went wrong; what mends itself has no colour.
        XCTAssertEqual(SeatState.allCases.filter { $0.mark == .amber }, [.waiting, .signedOut])
        XCTAssertEqual(SeatState.allCases.filter { $0.mark == .red }, [.blocked, .error])
        XCTAssertEqual(SeatState.allCases.filter { $0.mark == .held }, [.limited, .offline])
        XCTAssertEqual(SeatState.allCases.filter { $0.mark == .spinner }, [.busy, .reconnecting])
        XCTAssertEqual(SeatState.allCases.filter { $0.says == nil }, [.busy, .waiting, .idle, .exited])
        XCTAssertEqual(SeatState(rawValue: "signed_out"), .signedOut)
    }

    func testAMessageSaysWhoItHasNotReachedAndWhy() throws {
        let room = try JSONDecoder().decode(RoomDetail.self, from: Data(Self.room.utf8))
        XCTAssertEqual(RoomReceiptLine.lines(room.messages[0], in: room), [])
        // Queued for a seat that is trying to reach its service again: its state says what it waits for.
        XCTAssertEqual(RoomReceiptLine.lines(room.messages[1], in: room), [RoomReceiptLine(handle: "mac-app", tick: "…", word: "Reconnecting", failed: false)])
        // In the seats' order; one that can not be given says why.
        XCTAssertEqual(RoomReceiptLine.lines(room.messages[3], in: room), [
            RoomReceiptLine(handle: "mac-app", tick: "·", word: "Sent", failed: false),
            RoomReceiptLine(handle: "web", tick: "×", word: "Signed Out", failed: true),
        ])
        XCTAssertEqual([RoomReceipt.sent, .queued, .delivered, .ended].map(\.word), ["Sent", "Queued", "Delivered", "Ended"])
    }

    func testTheTimelineRunsASpeakersMessagesTogether() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let day: Int64 = 86_400_000, base: Int64 = 1_763_800_000_000 / day * day + 10 * 3_600_000
        let messages = [
            RoomMessage(seq: 1, from: "daemon", text: "一", at: base),
            RoomMessage(seq: 2, from: "daemon", text: "二", at: base + 60_000),
            RoomMessage(seq: 3, from: "you", text: "三", at: base + 70_000),
            RoomMessage(seq: 4, from: "you", replyTo: 1, text: "四", at: base + 80_000),
            RoomMessage(seq: 5, from: "you", text: "五", at: base + 80_000 + 6 * 60_000),
            RoomMessage(seq: 6, from: "you", text: "六", at: base + day),
            RoomMessage(seq: 7, from: "you", replyTo: 99, text: "七", at: base + day + 1000),
        ]
        let rows = RoomRow.rows(messages, calendar: calendar)
        XCTAssertEqual(rows.map(\.continues), [false, true, false, false, false, false, false])
        XCTAssertEqual(rows.map(\.newDay), [true, false, false, false, false, true, false])
        XCTAssertEqual(rows[3].quoted?.seq, 1)
        XCTAssertNil(rows[6].quoted)   // the one it answers is not on the page
        XCTAssertEqual(RoomRow.quote("@daemon 看一下 `GET /clash`\n好吗"), "看一下 GET /clash 好吗")
    }

    func testAMessageIsAboutOneTaskAndTheTimelineNarrowsToIt() throws {
        let decoded = try JSONDecoder().decode([RoomMessage].self, from: Data(#"[{"seq":1,"from":"daemon","to":[],"text":"a","at":1,"task":3},{"seq":2,"from":"daemon","to":[],"text":"b","at":2},{"seq":3,"from":"daemon","to":[],"text":"c","at":3,"task":null}]"#.utf8))
        XCTAssertEqual(decoded.map(\.task), [3, nil, nil])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let base: Int64 = 1_763_800_000_000 / 86_400_000 * 86_400_000 + 10 * 3_600_000
        let messages = [
            RoomMessage(seq: 1, from: "daemon", text: "一", at: base, task: 3),
            RoomMessage(seq: 2, from: "daemon", text: "二", at: base + 1000, task: 3),
            RoomMessage(seq: 3, from: "daemon", text: "三", at: base + 2000),          // the task changes: a new head
            RoomMessage(seq: 4, from: "daemon", text: "四", at: base + 3000, task: 3),
            RoomMessage(seq: 5, from: "you", text: "五", at: base + 4000, task: 1),
        ]
        XCTAssertEqual(RoomRow.rows(messages, calendar: calendar).map(\.continues), [false, true, false, false, false])
        let only = RoomRow.rows(messages, task: 3, calendar: calendar)
        XCTAssertEqual(only.map(\.message.seq), [1, 2, 4])
        XCTAssertEqual(only.map(\.continues), [false, true, true])   // seq 3 is not shown: 4 runs on under 2
        XCTAssertEqual(only.map(\.newDay), [true, false, false])
        XCTAssertEqual(RoomRow.rows(messages, task: 9, calendar: calendar), [])
    }

    func testATextIsCutIntoWordsCodeAndTheNamesOfSeats() {
        let handles: Set<String> = ["daemon", "ios-app", "you", "all"]
        XCTAssertEqual(RoomText.pieces("@daemon 看 `a@b` 和 @ios-app，@Daemon；@nobody a@you.com @types/node", handles: handles), [
            .mention("daemon"), .text(" 看 "), .code("a@b"), .text(" 和 "), .mention("ios-app"), .text("，"), .mention("daemon"), .text("；@nobody a@you.com @types/node"),
        ])
        XCTAssertEqual(RoomText.pieces("(@all) x`", handles: handles), [.text("("), .mention("all"), .text(") x`")])
        XCTAssertEqual(RoomText.pieces("", handles: handles), [])
        XCTAssertEqual(RoomText.handles(of: [RoomSeat(handle: "you", isUser: true), RoomSeat(handle: "web")]), ["you", "web", "all"])
    }

    func testTheNameBeingTypedIsOfferedAndMadeWhole() {
        XCTAssertEqual(RoomMention.query("看一下 @da"), "da")
        XCTAssertEqual(RoomMention.query("@"), "")
        XCTAssertEqual(RoomMention.query("@IOS-"), "ios-")
        XCTAssertNil(RoomMention.query("a@b"))
        XCTAssertNil(RoomMention.query("@daemon 好"))
        XCTAssertNil(RoomMention.query("没有"))
        let seats = [RoomSeat(handle: "you", isUser: true), RoomSeat(handle: "daemon"), RoomSeat(handle: "docs"), RoomSeat(handle: "dead", left: 5), RoomSeat(handle: "android")]
        XCTAssertEqual(RoomMention.offers("d", seats: seats), ["daemon", "docs"])
        XCTAssertEqual(RoomMention.offers("", seats: seats), ["daemon", "docs", "android", "all"])
        XCTAssertEqual(RoomMention.offers("a", seats: seats), ["android", "all"])
        XCTAssertEqual(RoomMention.complete("看一下 @da", with: "daemon"), "看一下 @daemon ")
        XCTAssertEqual(RoomMention.complete("已经写完", with: "daemon"), "已经写完")
    }

    func testTheCallsGoAsTheServiceTakesThem() async throws {
        let room = Data(Self.room.utf8), list = Data(Self.list.utf8)
        let transport = FakeTransport { req, _ in
            let path = req.url?.path ?? "", method = req.httpMethod ?? ""
            func tagged(_ data: Data, _ tag: String) -> (Data, HTTPURLResponse) {
                if req.value(forHTTPHeaderField: "If-None-Match") == tag { return (Data(), httpResponse(req.url, status: 304)) }
                return (data, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json", "ETag": tag])!)
            }
            switch (method, path) {
            case ("GET", "/rooms"): return tagged(list, "\"l1\"")
            case ("GET", "/rooms/a1b2c3d4e5"): return tagged(room, "\"r1\"")
            case ("POST", "/rooms"):
                var object = try XCTUnwrap(JSONSerialization.jsonObject(with: room) as? [String: Any])
                object["problems"] = ["这个会话已经结束，恢复之后再拉进来"]
                return (json(object), httpResponse(req.url, status: 201))
            case ("PATCH", "/rooms/a1b2c3d4e5"): return (Data(#"{"room":{"id":"a1b2c3d4e5","name":"登录","topic":"新的","paused":true,"createdAt":1,"members":3,"faces":[],"last":null,"unread":0,"forYou":false}}"#.utf8), httpResponse(req.url))
            case ("POST", "/rooms/a1b2c3d4e5/seats"), ("PATCH", "/rooms/a1b2c3d4e5/seats/daemon"):
                return (Data(#"{"seat":{"handle":"daemon","kind":"session","terminal":"t1","face":null,"joinedAt":1,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"busy","card":null}}"#.utf8), httpResponse(req.url, status: method == "POST" ? 201 : 200))
            case ("POST", "/rooms/a1b2c3d4e5/messages"):
                return (Data(#"{"message":{"seq":5,"from":"you","to":["daemon"],"replyTo":2,"text":"@daemon 好","at":9},"receipts":{"daemon":"sent"}}"#.utf8), httpResponse(req.url, status: 201))
            case ("POST", "/rooms/a1b2c3d4e5/read"): return (Data(#"{"readSeq":4}"#.utf8), httpResponse(req.url))
            case ("DELETE", "/rooms/gone"): return (Data(#"{"error":"没有这个房间"}"#.utf8), httpResponse(req.url, status: 404))
            default: return (Data(#"{"ok":true}"#.utf8), httpResponse(req.url))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        func body(_ n: Int) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[n].httpBody)) as? [String: Any]) }

        let rooms = try await api.rooms(etag: nil)
        XCTAssertEqual(rooms?.list.rooms.count, 2)
        XCTAssertEqual(rooms?.etag, "\"l1\"")
        let same = try await api.rooms(etag: "\"l1\"")
        XCTAssertNil(same)   // unchanged: nothing new
        let got = try await api.room("a1b2c3d4e5", etag: nil)
        XCTAssertEqual(got?.room.seats.count, 6)
        let unchanged = try await api.room("a1b2c3d4e5", etag: got?.etag)
        XCTAssertNil(unchanged)

        let made = try await api.createRoom(name: "登录", topic: "", terminals: ["t1", "t3"])
        XCTAssertEqual(made.problems.count, 1)
        XCTAssertEqual(try body(4)["terminals"] as? [String], ["t1", "t3"])
        XCTAssertNil(try body(4)["topic"])

        let updated = try await api.updateRoom("a1b2c3d4e5", paused: true)
        XCTAssertTrue(updated.paused)
        XCTAssertEqual(try body(5) as NSDictionary, ["paused": true])   // only what changes is sent: the body is strict

        let seat = try await api.seat("t1", in: "a1b2c3d4e5")
        XCTAssertEqual(seat.state, .busy)
        XCTAssertEqual(try body(6) as NSDictionary, ["terminal": "t1"])
        _ = try await api.setSeat("daemon", in: "a1b2c3d4e5", canAdd: true)
        XCTAssertEqual(try body(7) as NSDictionary, ["canAdd": true])
        try await api.unseat("mac-app", in: "a1b2c3d4e5")

        let said = try await api.say("@daemon 好", in: "a1b2c3d4e5", replyTo: 2)
        XCTAssertEqual(said.message.seq, 5)
        XCTAssertEqual(said.receipts, ["daemon": .sent])
        XCTAssertEqual(try body(9) as NSDictionary, ["text": "@daemon 好", "replyTo": 2])
        _ = try await api.say("没有引用", in: "a1b2c3d4e5")
        XCTAssertEqual(try body(10) as NSDictionary, ["text": "没有引用"])
        _ = try await api.say("@daemon 接着", in: "a1b2c3d4e5", replyTo: 2, task: 3)
        XCTAssertEqual(try body(11) as NSDictionary, ["text": "@daemon 接着", "replyTo": 2, "task": 3])
        let seen = try await api.markRoomRead("a1b2c3d4e5", upTo: 9)
        XCTAssertEqual(seen, 4)
        try await api.deleteRoom("a1b2c3d4e5")

        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, [
            "GET /rooms", "GET /rooms", "GET /rooms/a1b2c3d4e5", "GET /rooms/a1b2c3d4e5", "POST /rooms", "PATCH /rooms/a1b2c3d4e5",
            "POST /rooms/a1b2c3d4e5/seats", "PATCH /rooms/a1b2c3d4e5/seats/daemon", "DELETE /rooms/a1b2c3d4e5/seats/mac-app",
            "POST /rooms/a1b2c3d4e5/messages", "POST /rooms/a1b2c3d4e5/messages", "POST /rooms/a1b2c3d4e5/messages", "POST /rooms/a1b2c3d4e5/read", "DELETE /rooms/a1b2c3d4e5",
        ])
        // The service's own words come back as the error.
        do { try await api.deleteRoom("gone"); XCTFail("deleted a room that is not there") } catch let error as APIError {
            XCTAssertEqual(error.errorDescription, "没有这个房间")
        }
    }

    /// What the service gained after the first pages: the rounds notice, a seat's Kit, the pinned notes, a message's files.
    func testRoundsKitNotesAndFilesAreRead() throws {
        let json = #"""
        {"room":{"id":"a1b2c3d4e5","name":"r","topic":"","paused":false,"createdAt":1,"createdBy":"you","lastSeq":2,"readSeq":2,"rounds":7,"roundsLimit":6},
         "seats":[
           {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":1,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null,"kit":null},
           {"handle":"new","kind":"session","terminal":"t1","face":null,"joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"idle","card":null,"kit":true},
           {"handle":"old","kind":"session","terminal":"t2","face":null,"joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"busy","card":null,"kit":false},
           {"handle":"over","kind":"session","terminal":"t3","face":null,"joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"exited","card":null,"kit":false},
           {"handle":"went","kind":"session","terminal":"t4","face":null,"joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":5,"state":"idle","card":null,"kit":false}],
         "messages":[{"seq":1,"from":"new","to":["old"],"text":"@old 看这个","at":1,"files":["/w/docs/api.md","/w/a b/图.png","/"]},{"seq":2,"from":"old","to":[],"text":"好","at":2}],
         "receipts":{},"notes":{"text":"接口：/login 返回 expiresAt","at":1763800000000,"by":"new"}}
        """#
        let room = try JSONDecoder().decode(RoomDetail.self, from: Data(json.utf8))
        XCTAssertEqual(room.room.rounds, 7)
        XCTAssertEqual(room.room.roundsLimit, 6)
        // Only a seat whose session goes on without the Kit needs the user: not the user, not one with it, not one
        // that is over or has left.
        XCTAssertEqual(room.seats.filter(\.needsResume).map(\.handle), ["old"])
        XCTAssertNil(room.seat("you")?.kit)
        XCTAssertEqual(room.notes, RoomNotes(text: "接口：/login 返回 expiresAt", at: 1_763_800_000_000, by: "new"))
        XCTAssertEqual(room.messages[0].files.map(RoomMessage.fileName), ["api.md", "图.png", "/"])
        XCTAssertEqual(room.messages[1].files, [])

        // An older Mac says none of it: no notice, no hint, no notes.
        let before = try JSONDecoder().decode(RoomDetail.self, from: Data(Self.room.utf8))
        XCTAssertNil(before.room.rounds)
        XCTAssertNil(before.notes)
        XCTAssertTrue(before.seats.allSatisfy { !$0.needsResume })

        let list = try JSONDecoder().decode(RoomList.self, from: Data(#"{"rooms":[{"id":"a","name":"a","members":2,"faces":[],"last":null,"unread":0,"forYou":false,"rounds":6},{"id":"b","name":"b","members":2,"faces":[],"last":null,"unread":3,"forYou":false,"rounds":null}]}"#.utf8))
        XCTAssertEqual(list.rooms.map(\.rounds), [6, nil])
        XCTAssertTrue(list.needsYou)   // rounds the user has not seen
        XCTAssertFalse(RoomList(rooms: [list.rooms[1]]).needsYou)   // unread, but none of it for the user
        XCTAssertTrue(try JSONDecoder().decode(RoomList.self, from: Data(Self.list.utf8)).needsYou)   // a message names the user
    }

    func testNotesCallsAreAsTheServiceTakesThem() async throws {
        let transport = FakeTransport { req, _ in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/notes") {
                let empty = (req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })?["text"] as? String == ""
                return (Data((empty ? #"{"notes":null}"# : #"{"notes":{"text":"约定","at":5,"by":"you"}}"#).utf8), httpResponse(req.url, status: 200))
            }
            return (Data(#"{"ok":true}"#.utf8), httpResponse(req.url, status: 200))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let notes = try await api.setRoomNotes("a1b2c3d4e5", text: "约定")
        XCTAssertEqual(notes, RoomNotes(text: "约定", at: 5, by: "you"))
        let none = try await api.setRoomNotes("a1b2c3d4e5", text: "")
        XCTAssertNil(none)
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, ["PUT /rooms/a1b2c3d4e5/notes", "PUT /rooms/a1b2c3d4e5/notes"])
        let sent = try XCTUnwrap(transport.requests[0].httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(sent as NSDictionary, ["text": "约定"])
    }

    func testAMembersAnswerBesideItsTurnIsMarkedAside() throws {
        let m = try JSONDecoder().decode(RoomMessage.self, from: Data(#"{"seq":5,"from":"daemon","to":["you"],"replyTo":4,"text":"〔快速回答 · /btw〕做到一半","at":1,"aside":true}"#.utf8))
        XCTAssertTrue(m.aside)
        XCTAssertFalse(try JSONDecoder().decode(RoomMessage.self, from: Data(#"{"seq":6,"from":"daemon","text":"x","at":1}"#.utf8)).aside)
    }

    func testAMacWithoutChatRoomIsSaidSo() async {
        for status in [403, 404] {
            let transport = FakeTransport { req, _ in (Data(#"{"error":"not allowed"}"#.utf8), httpResponse(req.url, status: status)) }
            let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
            do { _ = try await api.rooms(etag: nil); XCTFail("read rooms from a Mac that has none") } catch { XCTAssertTrue(error is RoomsUnsupported) }
        }
    }

    /// The room's work (§9; the service's `roomWork.test.ts`): its task list, its shared folder, who is changing which files.
    func testTasksTheFolderAndClaimsAreRead() throws {
        let json = #"""
        {"room":{"id":"a1b2c3d4e5","name":"r","topic":"","paused":false,"createdAt":1,"createdBy":"you","lastSeq":0,"readSeq":0,"rounds":null,"roundsLimit":6},
         "seats":[{"handle":"you","kind":"user"},{"handle":"daemon","kind":"session","terminal":"t1","state":"busy"},{"handle":"web","kind":"session","terminal":"t2","state":"idle"}],
         "messages":[],"receipts":{},"notes":null,"folder":"/Users/me/.agentswitch/room-files/a1b2c3d4e5",
         "tasks":[
           {"n":1,"title":"定接口","state":"done","owner":"daemon","by":"you","createdAt":10,"updatedAt":40,"note":"见置顶笔记"},
           {"n":2,"title":"卡片","detail":"局域网在前","state":"doing","owner":"web","by":"daemon","createdAt":20,"updatedAt":30,"after":[1]},
           {"n":3,"title":"文档","state":"todo","by":"you","createdAt":21,"updatedAt":21,"after":[1,2,9]},
           {"n":5,"title":"发布","state":"sleeping","by":"you","createdAt":22,"updatedAt":22,"after":[4]},
           {"n":6,"title":"早先做完的","state":"done","by":"web","createdAt":5,"updatedAt":6,"after":[2]}],
         "claims":[
           {"handle":"daemon","paths":["packages/daemon/src/clash/phone.ts","docs/clash-v0.md","packages/daemon/tests/"],"why":"改接口","at":1763800000000,"until":1763801800000},
           {"handle":"web","paths":["README.md"],"at":1763800000000,"until":1763800060000}]}
        """#
        let room = try JSONDecoder().decode(RoomDetail.self, from: Data(json.utf8))
        XCTAssertEqual(room.folder, "/Users/me/.agentswitch/room-files/a1b2c3d4e5")
        XCTAssertEqual(room.tasks.map(\.n), [1, 2, 3, 5, 6])
        XCTAssertEqual(room.tasks[0], RoomTask(n: 1, title: "定接口", state: .done, owner: "daemon", by: "you", createdAt: 10, updatedAt: 40, note: "见置顶笔记"))
        XCTAssertEqual(room.tasks[1], RoomTask(n: 2, title: "卡片", detail: "局域网在前", state: .doing, owner: "web", by: "daemon", createdAt: 20, updatedAt: 30, after: [1]))
        XCTAssertEqual(room.tasks[1].name, "T2")
        XCTAssertNil(room.tasks[2].owner)
        // A state this app does not know is to do, not a failure to read the room.
        XCTAssertEqual(room.tasks[3].state, .todo)
        // The list's three parts: by number; what is done, the last finished first.
        XCTAssertEqual(room.tasks(.doing).map(\.n), [2])
        XCTAssertEqual(room.tasks(.todo).map(\.n), [3, 5])
        XCTAssertEqual(room.tasks(.done).map(\.n), [1, 6])
        XCTAssertEqual(room.openTasks, 3)
        XCTAssertEqual(RoomTaskState.allCases.map(\.word), ["To Do", "Doing", "Blocked", "Done"])
        // It waits for what comes first and is not done: not for one that is done, nor one no longer on the list.
        XCTAssertEqual(room.waits(room.tasks[1]), [])
        XCTAssertNil(room.waitsWord(room.tasks[1]))
        XCTAssertEqual(room.waits(room.tasks[2]), [2])
        XCTAssertEqual(room.waitsWord(room.tasks[2]), "waits for T2")
        XCTAssertNil(room.waitsWord(room.tasks[3]))
        XCTAssertNil(room.waitsWord(room.tasks[4]))   // done: it waits for nothing any more
        XCTAssertEqual(RoomDetail(room: room.room, seats: [], tasks: [RoomTask(n: 1, title: "a"), RoomTask(n: 2, title: "b", state: .doing), RoomTask(n: 3, title: "c", after: [1, 2])]).waitsWord(RoomTask(n: 3, title: "c", after: [1, 2])), "waits for T1, T2")

        // Who is changing what, by name, and until when; one past its time says nothing any more.
        let during = Date(timeIntervalSince1970: 1_763_800_030), later = Date(timeIntervalSince1970: 1_763_800_090)
        let claim = try XCTUnwrap(room.claim(of: "daemon", now: during))
        XCTAssertEqual(claim.why, "改接口")
        XCTAssertEqual(claim.names(), "phone.ts, clash-v0.md +1")
        XCTAssertEqual(claim.names(limit: 5), "phone.ts, clash-v0.md, tests")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        XCTAssertEqual(claim.untilWord(calendar: utc), "until 08:56")
        XCTAssertEqual(room.claim(of: "web", now: during)?.names(), "README.md")
        XCTAssertNil(room.claim(of: "web", now: later))
        XCTAssertNotNil(room.claim(of: "daemon", now: later))
        XCTAssertNil(room.claim(of: "you", now: during))

        // An older Mac says none of it: no tasks, no folder, nobody changing anything.
        let before = try JSONDecoder().decode(RoomDetail.self, from: Data(Self.room.utf8))
        XCTAssertEqual(before.tasks, [])
        XCTAssertEqual(before.folder, "")
        XCTAssertEqual(before.claims, [])
        XCTAssertEqual(before.openTasks, 0)

        // The list of rooms says how each one's tasks stand; an older Mac's rooms have none.
        let list = try JSONDecoder().decode(RoomList.self, from: Data(#"{"rooms":[{"id":"a","name":"a","members":2,"faces":[],"last":null,"unread":0,"forYou":false,"tasks":{"todo":2,"doing":1,"done":4}}]}"#.utf8))
        XCTAssertEqual(list.rooms[0].tasks, RoomTaskCounts(todo: 2, doing: 1, done: 4))
        XCTAssertEqual(list.rooms[0].tasks.open, 3)
        XCTAssertEqual(try JSONDecoder().decode(RoomList.self, from: Data(Self.list.utf8)).rooms.map(\.tasks), [RoomTaskCounts(), RoomTaskCounts()])

        // The shared folder's files as `GET /rooms/:id/files` gives them.
        let files = try JSONDecoder().decode(RoomFiles.self, from: Data(#"{"folder":"/h/room-files/a1","files":[{"path":"report.md","size":2150,"modifiedAt":1763800900000},{"path":"shots/主页.png","size":48000000,"modifiedAt":1763800000000.5}],"more":true}"#.utf8))
        XCTAssertEqual(files.folder, "/h/room-files/a1")
        XCTAssertEqual(files.files.map(\.path), ["report.md", "shots/主页.png"])
        XCTAssertEqual(files.files[0], RoomFile(path: "report.md", size: 2150, modifiedAt: 1_763_800_900_000))
        XCTAssertEqual(files.files[0].modified, Date(timeIntervalSince1970: 1_763_800_900))
        XCTAssertTrue(files.more)
        XCTAssertEqual(RoomFiles.whole(files.files[1].path, in: files.folder), "/h/room-files/a1/shots/主页.png")
        XCTAssertEqual(try JSONDecoder().decode(RoomFiles.self, from: Data(#"{"folder":"/f"}"#.utf8)), RoomFiles(folder: "/f"))
    }

    func testTaskAndFolderCallsAreAsTheServiceTakesThem() async throws {
        let transport = FakeTransport { req, _ in
            let path = req.url?.path ?? "", method = req.httpMethod ?? ""
            switch (method, path) {
            case ("POST", "/rooms/a1b2c3d4e5/tasks"):
                return (Data(#"{"task":{"n":4,"title":"写文档","detail":"接口一节","state":"todo","owner":"web","by":"you","createdAt":7,"updatedAt":7,"after":[1]}}"#.utf8), httpResponse(req.url, status: 201))
            case ("PATCH", "/rooms/a1b2c3d4e5/tasks/4"):
                return (Data(#"{"task":{"n":4,"title":"写文档","state":"done","by":"you","createdAt":7,"updatedAt":9}}"#.utf8), httpResponse(req.url, status: 200))
            case ("PATCH", "/rooms/a1b2c3d4e5/tasks/2"):
                return (Data(#"{"error":"T2 is being done by @web. Take another, or ask @web in the room."}"#.utf8), httpResponse(req.url, status: 409))
            case ("DELETE", "/rooms/a1b2c3d4e5/tasks/9"):
                return (Data(#"{"error":"There is no task T9 in this room."}"#.utf8), httpResponse(req.url, status: 404))
            case ("GET", "/rooms/a1b2c3d4e5/files"):
                return (Data(#"{"folder":"/h/room-files/a1b2c3d4e5","files":[{"path":"a.md","size":3,"modifiedAt":5}],"more":false}"#.utf8), httpResponse(req.url, status: 200))
            default: return (Data(#"{"ok":true}"#.utf8), httpResponse(req.url, status: 200))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        func body(_ n: Int) throws -> NSDictionary { try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[n].httpBody)) as? NSDictionary) }

        let made = try await api.addRoomTask("a1b2c3d4e5", title: "写文档", detail: "接口一节", owner: "web", after: [1])
        XCTAssertEqual(made, RoomTask(n: 4, title: "写文档", detail: "接口一节", state: .todo, owner: "web", by: "you", createdAt: 7, updatedAt: 7, after: [1]))
        XCTAssertEqual(try body(0), ["title": "写文档", "detail": "接口一节", "owner": "web", "after": [1]])
        try await api.addRoomTask("a1b2c3d4e5", title: "只有标题", detail: "")
        XCTAssertEqual(try body(1), ["title": "只有标题"])   // what is not said is not sent

        let done = try await api.setRoomTask(4, in: "a1b2c3d4e5", state: .done)
        XCTAssertEqual(done.state, .done)
        XCTAssertEqual(try body(2), ["state": "done"])
        try await api.setRoomTask(4, in: "a1b2c3d4e5", owner: .seat("daemon"))
        XCTAssertEqual(try body(3), ["owner": "daemon"])
        // Nobody's any more: `null`, which is not the same as not saying.
        try await api.setRoomTask(4, in: "a1b2c3d4e5", owner: .nobody)
        XCTAssertEqual(try body(4), ["owner": NSNull()])
        try await api.setRoomTask(4, in: "a1b2c3d4e5", state: .todo, title: "新标题", detail: "", note: "重做")
        XCTAssertEqual(try body(5), ["state": "todo", "title": "新标题", "detail": "", "note": "重做"])
        try await api.deleteRoomTask(4, in: "a1b2c3d4e5")

        let files = try await api.roomFiles("a1b2c3d4e5")
        XCTAssertEqual(files, RoomFiles(folder: "/h/room-files/a1b2c3d4e5", files: [RoomFile(path: "a.md", size: 3, modifiedAt: 5)]))

        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, [
            "POST /rooms/a1b2c3d4e5/tasks", "POST /rooms/a1b2c3d4e5/tasks", "PATCH /rooms/a1b2c3d4e5/tasks/4", "PATCH /rooms/a1b2c3d4e5/tasks/4", "PATCH /rooms/a1b2c3d4e5/tasks/4",
            "PATCH /rooms/a1b2c3d4e5/tasks/4", "DELETE /rooms/a1b2c3d4e5/tasks/4", "GET /rooms/a1b2c3d4e5/files",
        ])
        // The service's own words come back as the error.
        do { try await api.setRoomTask(2, in: "a1b2c3d4e5", state: .done); XCTFail("changed a task the Mac refused") } catch let error as APIError {
            XCTAssertEqual(error.errorDescription, "T2 is being done by @web. Take another, or ask @web in the room.")
        }
        do { try await api.deleteRoomTask(9, in: "a1b2c3d4e5"); XCTFail("deleted a task that is not there") } catch let error as APIError {
            XCTAssertEqual(error.errorDescription, "There is no task T9 in this room.")
        }
    }

    func testAFileOfTheSharedFolderIsToldFromOneElsewhere() {
        let folder = "/h/room-files/a1b2c3d4e5"
        XCTAssertEqual(RoomFiles.relative("/h/room-files/a1b2c3d4e5/photo.jpg", in: folder), "photo.jpg")
        XCTAssertEqual(RoomFiles.relative("/h/room-files/a1b2c3d4e5/shots/主 页.png", in: folder), "shots/主 页.png")
        XCTAssertEqual(RoomFiles.relative("/h/room-files/a1b2c3d4e5/a.md", in: folder + "/"), "a.md")
        // Elsewhere on the Mac, a folder whose name only begins the same, the folder itself.
        XCTAssertNil(RoomFiles.relative("/w/docs/a.md", in: folder))
        XCTAssertNil(RoomFiles.relative("/h/room-files/a1b2c3d4e5-old/a.md", in: folder))
        XCTAssertNil(RoomFiles.relative(folder, in: folder))
        XCTAssertNil(RoomFiles.relative(folder + "/", in: folder))
        // What the room's route would not give: out of the folder again, a hidden part, an empty one.
        XCTAssertNil(RoomFiles.relative(folder + "/../x/a.md", in: folder))
        XCTAssertNil(RoomFiles.relative(folder + "/.git/config", in: folder))
        XCTAssertNil(RoomFiles.relative(folder + "/a//b.md", in: folder))
        // A Mac that gave no folder has nothing in it.
        XCTAssertNil(RoomFiles.relative("/a.md", in: ""))
        XCTAssertNil(RoomFiles.relative("/a.md", in: "/"))

        XCTAssertTrue(["/a/b.png", "/a/B.JPG", "c.jpeg", "/x/d.gif", "/x/e.heic", "/x/f.webp"].allSatisfy(RoomMessage.isPicture))
        XCTAssertFalse(["/a/b.md", "/a/png", "/a/b.png.txt", "/a/b.pdf", "/a/b.svg"].contains(where: RoomMessage.isPicture))
        XCTAssertEqual(RoomMessage.maxFiles, 10)
    }

    func testRoomFileCallsAreAsTheServiceTakesThem() async throws {
        let picture = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0xFF])
        let transport = FakeTransport { req, _ in
            let path = req.url?.path ?? "", method = req.httpMethod ?? ""
            switch (method, path) {
            case ("GET", "/rooms/a1b2c3d4e5/files/content"):
                if req.url?.query?.contains("big") == true { return (Data(#"{"error":"too-large","size":30000000,"limit":26214400}"#.utf8), httpResponse(req.url, status: 413)) }
                return (picture, httpResponse(req.url, contentType: "image/png"))
            case ("PUT", "/rooms/a1b2c3d4e5/files/content"):
                if req.httpBody?.isEmpty != false { return (Data(#"{"error":"empty file"}"#.utf8), httpResponse(req.url, status: 400)) }
                return (Data(#"{"path":"/h/room-files/a1b2c3d4e5/photo 1-2.jpg","name":"photo 1-2.jpg","size":6}"#.utf8), httpResponse(req.url, status: 201))
            case ("POST", "/rooms/a1b2c3d4e5/messages"):
                return (Data(#"{"message":{"seq":5,"from":"you","to":["daemon"],"text":"@daemon 看图","at":9,"files":["/h/room-files/a1b2c3d4e5/photo 1-2.jpg"]},"receipts":{"daemon":"queued"}}"#.utf8), httpResponse(req.url, status: 201))
            default: return (Data(#"{"ok":true}"#.utf8), httpResponse(req.url, status: 200))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")

        // A file of the folder, by where it is under it: the bytes as they are.
        let got = try await api.roomFile("a1b2c3d4e5", path: "shots/主 页+1&2.png")
        XCTAssertEqual(got, picture)
        let get = transport.requests[0]
        XCTAssertEqual(get.httpMethod, "GET")
        XCTAssertEqual(get.url?.path, "/rooms/a1b2c3d4e5/files/content")
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(get.url), resolvingAgainstBaseURL: false)?.queryItems, [URLQueryItem(name: "path", value: "shots/主 页+1&2.png")])
        // Written so the service reads it back the same: no bare `+` (a space to it), no bare `&`, no raw space.
        let query = try XCTUnwrap(URLComponents(url: try XCTUnwrap(get.url), resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        XCTAssertTrue(query.hasPrefix("path=shots/"))
        XCTAssertTrue(query.contains("%2B1%262.png"))
        XCTAssertFalse(query.contains("+") || query.contains(" "))
        XCTAssertEqual(get.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertNil(get.httpBody)

        // A picture picked here: its bytes as the body, its name in the query; where it landed comes back.
        let put = try await api.putRoomFile("a1b2c3d4e5", name: "photo 1.jpg", data: picture)
        XCTAssertEqual(put, MacUploaded(path: "/h/room-files/a1b2c3d4e5/photo 1-2.jpg", name: "photo 1-2.jpg", size: 6))
        let sent = transport.requests[1]
        XCTAssertEqual(sent.httpMethod, "PUT")
        XCTAssertEqual(sent.url?.path, "/rooms/a1b2c3d4e5/files/content")
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(sent.url), resolvingAgainstBaseURL: false)?.queryItems, [URLQueryItem(name: "name", value: "photo 1.jpg")])
        XCTAssertEqual(sent.httpBody, picture)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")

        // The message then comes with where the file is; one with no files says nothing of files.
        let said = try await api.say("@daemon 看图", in: "a1b2c3d4e5", files: [put.path])
        XCTAssertEqual(said.message.files, ["/h/room-files/a1b2c3d4e5/photo 1-2.jpg"])
        func body(_ n: Int) throws -> NSDictionary { try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[n].httpBody)) as? NSDictionary) }
        XCTAssertEqual(try body(2), ["text": "@daemon 看图", "files": ["/h/room-files/a1b2c3d4e5/photo 1-2.jpg"]])
        try await api.say("没有附件", in: "a1b2c3d4e5", replyTo: 5)
        XCTAssertEqual(try body(3), ["text": "没有附件", "replyTo": 5])

        // The service's refusals come back as they are.
        do { _ = try await api.roomFile("a1b2c3d4e5", path: "big.mov"); XCTFail("read a file the Mac refused") } catch APIError.http(let status, let message) {
            XCTAssertEqual(status, 413)
            XCTAssertEqual(message, "too-large")
        }
        do { _ = try await api.putRoomFile("a1b2c3d4e5", name: "empty.png", data: Data()); XCTFail("put an empty file") } catch APIError.http(let status, let message) {
            XCTAssertEqual(status, 400)
            XCTAssertEqual(message, "empty file")
        }
    }

    // MARK: - the box, the add-sessions search, a message's Markdown (the Mac's 2026-11-23 change)

    func testAttachTokensStandForFilesInTheBox() {
        var t = RoomAttachTokens()
        XCTAssertEqual(t.add("a", name: "photo-1.jpg"), "[Image #1]")
        XCTAssertEqual(t.add("b", name: "photo-2.PNG"), "[Image #2]")
        XCTAssertEqual(t.add("/a/notes.md"), "[File notes.md]")
        XCTAssertEqual(t.add("/b/notes.md"), "[File notes.md #2]")
        XCTAssertEqual(t.add("a", name: "photo-1.jpg"), "[Image #1]")
        XCTAssertEqual(t.gone(in: ""), [])
        XCTAssertEqual(t.gone(in: "看 [Image #1] [Image #2] [File notes.md] [File notes.md #2]"), [])
        XCTAssertEqual(t.gone(in: "看 [Image #1] [File notes.md] [File notes.md #2]"), ["b"])
        XCTAssertEqual(t.forget("/a/notes.md"), "[File notes.md]")
        XCTAssertEqual(t.add("c", name: "x.heic"), "[Image #2]")
        XCTAssertEqual(RoomAttachTokens.appended(["[Image #1]"], to: "看"), "看 [Image #1] ")
        XCTAssertEqual(RoomAttachTokens.appended(["[Image #1]", "[Image #2]"], to: ""), "[Image #1] [Image #2] ")
        XCTAssertEqual(RoomAttachTokens.removing("[Image #1]", from: "看 [Image #1] 这个"), "看 这个")
    }

    func testAddSessionsSearch() {
        let a = TerminalInfo(id: "t1", harness: "claude-code", cwd: "/Users/u/Work/api", model: "claude-opus-5-5", name: "修复登录", status: .idle,
                             createdAt: 1, lastOutputAt: 1, profile: TerminalProfile(name: "Work"))
        let b = TerminalInfo(id: "t2", harness: "codex", cwd: "/Users/u/Play/site", model: "gpt-6-luna", name: "Site", status: .idle, createdAt: 1, lastOutputAt: 1)
        let all = [a, b]
        XCTAssertEqual(RoomSessionSearch.filter(all, query: "  ").map(\.id), ["t1", "t2"])
        XCTAssertEqual(RoomSessionSearch.filter(all, query: "登录").map(\.id), ["t1"])
        XCTAssertEqual(RoomSessionSearch.filter(all, query: "CODEX").map(\.id), ["t2"])
        XCTAssertEqual(RoomSessionSearch.filter(all, query: "claude code").map(\.id), ["t1"])
        XCTAssertEqual(RoomSessionSearch.filter(all, query: "opus 5.5").map(\.id), ["t1"])
        XCTAssertEqual(RoomSessionSearch.filter(all, query: "luna").map(\.id), ["t2"])
        XCTAssertEqual(RoomSessionSearch.filter(all, query: "work").map(\.id), ["t1"])
        XCTAssertEqual(RoomSessionSearch.filter(all, query: "play/site").map(\.id), ["t2"])
        XCTAssertEqual(RoomSessionSearch.filter(all, query: "nothing").map(\.id), [])
    }

    func testMarkdownOfAMessage() {
        func bold(_ a: AttributedString) -> String {
            a.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }.map { String(a[$0.range].characters) }.joined(separator: "|")
        }
        let cjk = RoomMarkdown.attributed("**原因**：dpsk", lineStart: true)
        XCTAssertEqual(String(cjk.characters), "原因：dpsk")
        XCTAssertEqual(bold(cjk), "原因")
        let list = RoomMarkdown.attributed("# 结果\n- *过期*的令牌\n  * 二级\n+ ~~旧~~\n2 * 3 = 6", lineStart: true)
        XCTAssertEqual(String(list.characters), "结果\n• 过期的令牌\n  • 二级\n• 旧\n2 * 3 = 6")
        XCTAssertEqual(bold(list), "结果")
        XCTAssertTrue(list.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true && String(list[$0.range].characters) == "过期" })
        XCTAssertTrue(list.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })
        // An address written out ends where its own characters end, Chinese text right after it or not (user #458).
        let bare = RoomMarkdown.attributed("渲染图：http://127.0.0.1:18891/passwords-v2.html（经典暗夜 / 白天）", lineStart: true)
        XCTAssertEqual(bare.runs.compactMap { $0.link?.absoluteString }, ["http://127.0.0.1:18891/passwords-v2.html"])
        XCTAssertEqual(bare.runs.filter { $0.link != nil }.map { String(bare[$0.range].characters) }, ["http://127.0.0.1:18891/passwords-v2.html"])
        let link = RoomMarkdown.attributed("看 [文档](https://example.com/a)", lineStart: true)
        XCTAssertEqual(String(link.characters), "看 文档")
        XCTAssertEqual(link.runs.compactMap(\.link).first, URL(string: "https://example.com/a"))
        // A stretch after a mention does not start a line: its `-` stays.
        XCTAssertEqual(String(RoomMarkdown.attributed("- x", lineStart: false).characters), "- x")
        // An attachment token stays as typed.
        XCTAssertEqual(String(RoomMarkdown.attributed("看 [Image #1] ", lineStart: true).characters), "看 [Image #1] ")
    }

    /// Room list & mentions preview (#5186): renders inline Markdown (`**bold**`, `*italic*`, `` `code` ``),
    /// flattens newlines, and strips `.link` attributes so tapping a list row never triggers an external link.
    func testPreviewMarkdownRendersInlineAndStripsLinks() {
        let preview = RoomMarkdown.preview("第一行 **重要**\n见 `GET /clash`、*斜体*、[验证报告](https://example.com/a) 和 https://example.com/b")
        let plain = String(preview.characters)
        XCTAssertEqual(plain, "第一行 重要 见 GET /clash、斜体、验证报告 和 https://example.com/b")
        XCTAssertFalse(plain.contains("**") || plain.contains("`") || plain.contains("\n"))
        XCTAssertTrue(preview.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true && String(preview[$0.range].characters) == "重要" })
        XCTAssertTrue(preview.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true && String(preview[$0.range].characters) == "GET /clash" })
        XCTAssertTrue(preview.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true && String(preview[$0.range].characters) == "斜体" })
        XCTAssertTrue(preview.runs.allSatisfy { $0.link == nil }, "preview must strip every .link attribute")
    }

    /// Topic list/preview Markdown and Channel badge (#5333): handles multi-code topic titles (including truncated
    /// trailing unclosed backticks) without leaking links, and uses `"Channel"` instead of `"群里"`.
    func testTopicPreviewMarkdownAndChannelBadge() {
        XCTAssertEqual(RoomTopicList.channelBadge, "Channel")

        let truncated = RoomMarkdown.preview("@agy 请续审 Daemon 第 5 笔 `91465028`（分支 `sec-p0`，接 `a5f9fd11`，`$...\n补充 **重点** 和 [文档](https://example.com)")
        let plain = String(truncated.characters)
        XCTAssertFalse(plain.contains("\n"))
        XCTAssertFalse(plain.contains("**"))
        XCTAssertTrue(plain.contains("91465028") && plain.contains("sec-p0") && plain.contains("a5f9fd11"))
        let codeSpans = truncated.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }.map { String(truncated[$0.range].characters) }
        XCTAssertEqual(codeSpans, ["91465028", "sec-p0", "a5f9fd11"])
        XCTAssertTrue(truncated.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true && String(truncated[$0.range].characters) == "重点" })
        XCTAssertTrue(truncated.runs.allSatisfy { $0.link == nil })
    }

    /// Mentions default collapse (#5219): urgent items come first stably, >3 collapses to 3 + hidden count.
    func testMentionsCollapsePrioritizesUrgentAndSlicesAboveThree() {
        struct Item: Equatable { let id: String; let urgent: Bool }
        let items = [
            Item(id: "u1", urgent: true),
            Item(id: "n1", urgent: false),
            Item(id: "u2", urgent: true),
            Item(id: "n2", urgent: false),
            Item(id: "n3", urgent: false),
        ]
        let ordered = RoomMentionsLimit.ordered(items, isUrgent: \.urgent)
        XCTAssertEqual(ordered.map(\.id), ["u1", "u2", "n1", "n2", "n3"])

        let collapsed = RoomMentionsLimit.slice(ordered, expanded: false)
        XCTAssertEqual(collapsed.shown.map(\.id), ["u1", "u2", "n1"])
        XCTAssertEqual(collapsed.hidden, 2)

        let expanded = RoomMentionsLimit.slice(ordered, expanded: true)
        XCTAssertEqual(expanded.shown.map(\.id), ["u1", "u2", "n1", "n2", "n3"])
        XCTAssertEqual(expanded.hidden, 0)

        let small = RoomMentionsLimit.slice(Array(ordered.prefix(3)), expanded: false)
        XCTAssertEqual(small.shown.count, 3)
        XCTAssertEqual(small.hidden, 0)
    }

    /// SeatCard live switching metadata (#5259/#5260): decodes effort/profileId/sets (nil on older daemons) and gates
    /// Model (idle only) vs Effort (idle, plus busy for Claude Code).
    func testSeatCardDecodesEffortProfileSetsAndGatesSwitching() throws {
        func seat(_ json: String) throws -> RoomSeat { try JSONDecoder().decode(RoomSeat.self, from: Data(json.utf8)) }

        // Older daemon omits effort/profileId/sets
        let legacy = try seat(#"{"handle":"a","kind":"session","terminal":"t1","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"state":"idle","card":{"agent":"agy","name":"a","cwd":"/p","model":"gemini-4-neon-high","mode":"auto"}}"#)
        XCTAssertNil(legacy.card?.effort)
        XCTAssertNil(legacy.card?.profileId)
        XCTAssertNil(legacy.card?.sets)
        XCTAssertFalse(legacy.canSwitchModelLive)

        // Idle agy with sets: true -> can pick both model & effort
        let agyIdle = try seat(#"{"handle":"a","kind":"session","terminal":"t1","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"state":"idle","card":{"agent":"agy","name":"a","cwd":"/p","model":"gemini-4-neon-high","effort":"xhigh","profileId":"default","sets":true,"mode":"auto"}}"#)
        XCTAssertEqual(agyIdle.card?.effort, "xhigh")
        XCTAssertEqual(agyIdle.card?.profileId, "default")
        XCTAssertEqual(agyIdle.card?.sets, true)
        XCTAssertTrue(agyIdle.canSwitchModelLive && agyIdle.canPickModelNow && agyIdle.canPickEffortNow)

        // Busy agy -> neither model nor effort allowed
        let agyBusy = try seat(#"{"handle":"a","kind":"session","terminal":"t1","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"state":"busy","card":{"agent":"agy","name":"a","cwd":"/p","model":"gemini-4-neon-high","effort":"xhigh","sets":true}}"#)
        XCTAssertTrue(agyBusy.canSwitchModelLive)
        XCTAssertFalse(agyBusy.canPickModelNow)
        XCTAssertFalse(agyBusy.canPickEffortNow)

        // Busy Claude Code -> model disabled, effort still allowed; waiting Claude Code -> both disabled
        let claudeBusy = try seat(#"{"handle":"c","kind":"session","terminal":"t2","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"state":"busy","card":{"agent":"claude-code","name":"c","cwd":"/p","model":"claude-opus-5-5","effort":"high","sets":true}}"#)
        XCTAssertFalse(claudeBusy.canPickModelNow)
        XCTAssertTrue(claudeBusy.canPickEffortNow)

        let claudeWaiting = try seat(#"{"handle":"c","kind":"session","terminal":"t2","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"state":"waiting","card":{"agent":"claude-code","name":"c","cwd":"/p","model":"claude-opus-5-5","effort":"high","sets":true}}"#)
        XCTAssertFalse(claudeWaiting.canPickModelNow)
        XCTAssertFalse(claudeWaiting.canPickEffortNow)
    }

    /// Lead #2553: a message read in pieces (words, `code`, `@names`) first had no piece with both ends of a `**`
    /// around a code span or a mention, and showed the asterisks. Read whole, mentions standing in.
    func testBoldAroundCodeOrAMentionCloses() {
        func read(_ text: String) -> (AttributedString, [String]) {
            let (marked, names) = RoomText.markingMentions(text, handles: ["ios", "you"])
            return (RoomMarkdown.attributed(marked, lineStart: true), names)
        }
        func bold(_ a: AttributedString) -> String {
            a.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }.map { String(a[$0.range].characters) }.joined()
        }
        let (code, _) = read("**2. `env_start_failed` (abc)：「x 未收到启动请求」。**")
        XCTAssertEqual(String(code.characters), "2. env_start_failed (abc)：「x 未收到启动请求」。")
        XCTAssertEqual(bold(code), "2. env_start_failed (abc)：「x 未收到启动请求」。", "bold all through, the code too")
        XCTAssertTrue(code.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true && String(code[$0.range].characters) == "env_start_failed" })

        let (said, names) = read("**@ios 看一下** 和 `@you` 发给 @nobody")
        XCTAssertEqual(names, ["ios"], "a mention in code is none, nor a name not in the room")
        let first = try? XCTUnwrap(said.characters.first)
        XCTAssertEqual(first.flatMap { RoomText.mention($0, of: names) }, "ios")
        XCTAssertEqual(String(bold(said).dropFirst()), " 看一下", "the mention inside the bold")
        XCTAssertTrue(String(said.characters).hasSuffix(" 和 @you 发给 @nobody"))

        // Chinese punctuation by the `**`, as in an agent's answer (Markdown.cjkEmphasis).
        let (cjk, _) = read("**未解决阻塞。**本次")
        XCTAssertEqual(String(cjk.characters), "未解决阻塞。本次")
        XCTAssertEqual(bold(cjk), "未解决阻塞。")
    }

    /// A `@name` in an address is a part of it, kept as written; a name in a link's words still opens the link, and
    /// keeps the bold it stood in (review #2576, #2578).
    func testAMentionInAnAddressIsPartOfItAndOneInALinksWordsOpensIt() {
        func read(_ text: String) -> (AttributedString, [String]) {
            let (marked, names) = RoomText.markingMentions(text, handles: ["ios", "you"])
            return (RoomMarkdown.attributed(marked, lineStart: true), names)
        }
        func links(_ a: AttributedString) -> [String] { a.runs.compactMap { $0.link?.absoluteString } }

        // Where a link goes is not for the room's members to change (review #2614, #2641, #2644): with `@ios` a member
        // or not, read as the page reads a message.
        func page(_ text: String, _ handles: Set<String>) -> (AttributedString, [String]) {
            RoomText.reading(text, handles: handles) { RoomMarkdown.attributed($0, lineStart: true) }
        }
        for written in ["[docs](https://example.org/@ios/doc)", "[docs](https://example.org/a(b)/@ios/doc)",
                        "[docs](https://example.org/a\\)/@ios/doc)", "[docs](<https://example.org/a b/@ios>)",
                        "[docs](https://example.org/@ios \"t @ios\")", "https://example.org/@ios/doc", "看https://example.org/@ios/doc",
                        "<https://example.org/@ios/doc>", "www.example.org/@ios/doc", "[@ios](https://example.org/@ios)",
                        "[docs](/rooms/@ios?x=(1))", "**[docs](https://example.org/@IOS)**", "[a](https://x.org/A%20b/@ios)",
                        "`https://example.org/@ios`", "[docs](https://example.org/@ios/doc) 问 @ios",
                        "[a](\t/rooms/@ios)", "<ftp://example.org/@ios/doc>", "<mailto:x@ios>", "[a]( <ftp://x.org/@ios> 'b @ios')",
                        "https://example.org/a\\_b/@ios/doc", "https://example.org/a\\(b/@ios", "https://example.org/a\\*b/@ios",
                        "https://example.org/a\\[b\\]/@ios", "https&#58;//example.org/@ios", "https\\://example.org/@ios",
                        "www&#46;example.org/@ios", "&#119;ww.example.org/@ios", "[a](https://example.org/&#64;ios/@ios)",
                        "https://example.org/a&amp;b/@ios 问 @ios", "#12@ios"] {
            XCTAssertEqual(links(page(written, ["ios"]).0), links(page(written, []).0), written)
        }
        XCTAssertEqual(page("[a](\t/rooms/@ios) 问 @ios", ["ios"]).1, ["ios"], "the name in the target put back, the other still one")
        // Whatever the reading takes for a link (the phone's Foundation may read otherwise than this one): a reading
        // that takes `go:` and what follows for one, its name standing in put back, the other name still one…
        let goes: (String) -> AttributedString = { text in
            var run = AttributedString(text)
            if let go = run.range(of: "go:") {
                let rest = String(run[go.upperBound...].characters.prefix { !$0.isWhitespace })
                let end = run.characters.index(go.upperBound, offsetBy: rest.count)
                run[go.lowerBound..<end].link = URL(string: "https://x.org/" + (rest.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""))
            }
            return run
        }
        let went = RoomText.reading("go:@ios 问 @ios", handles: ["ios"], parse: goes)
        XCTAssertEqual(went.names, ["ios"])
        XCTAssertEqual(links(went.run), ["https://x.org/@ios"])
        // …and one whose links end at a character not an address's: where they go otherwise than as written, it is
        // read as written, its names as words.
        let cut: (String) -> AttributedString = { text in
            var run = AttributedString(text)
            if let at = run.range(of: "https://") {
                let rest = String(run[at.lowerBound...].characters.prefix { $0.isASCII && !$0.isWhitespace })
                run[at.lowerBound..<run.characters.index(at.lowerBound, offsetBy: rest.count)].link = URL(string: rest)
            }
            return run
        }
        let short = RoomText.reading("https://x.org/a\\b/@ios 问 @ios", handles: ["ios"], parse: cut)
        XCTAssertEqual(short.names, [])
        XCTAssertEqual(links(short.run), links(cut("https://x.org/a\\b/@ios 问 @ios")), "as written")
        XCTAssertNotEqual(links(short.run), [], "the reading here does link it")

        // Known as addresses before any reading: no second one needed.
        for address in ["[a](\t/rooms/@ios)", "<ftp://example.org/@ios/doc>"] {
            XCTAssertEqual(RoomText.markingMentions(address, handles: ["ios"]).names, [], address)
        }
        XCTAssertEqual(page("**@ios** 看 https://example.org/", ["ios"]).1, ["ios"], "a link elsewhere leaves the names as they are")

        let (docs, none) = read("[docs](https://example.org/@ios/doc)")
        XCTAssertEqual(none, [])
        XCTAssertEqual(String(docs.characters), "docs")
        XCTAssertEqual(links(docs), ["https://example.org/@ios/doc"])

        let (written, _) = read("看 https://example.org/@iOS/Doc。")
        XCTAssertEqual(links(written), ["https://example.org/@iOS/Doc"], "a bare address whole, its case kept")
        let (angled, _) = read("<https://example.org/@ios>")
        XCTAssertEqual(links(angled), ["https://example.org/@ios"])
        let (local, _) = read("[房间](/rooms/@ios?x=(1))")
        XCTAssertEqual(links(local), ["/rooms/@ios?x=(1)"], "a target that is not a web address, too")

        let (both, names) = read("[a](https://x.org/A%20b/@ios) 问 @ios，[1](and @you later)")
        XCTAssertEqual(names, ["ios", "you"], "after the address the name is one; not a link's target, either")
        XCTAssertEqual(links(both), ["https://x.org/A%20b/@ios"], "its %20 as written")

        let (label, labelled) = read("**[@ios](https://example.org/)** 看")
        XCTAssertEqual(labelled, ["ios"])
        var seen: [(String, InlinePresentationIntent)] = []
        let drawn = RoomText.unmarking(label, names: labelled) { name, around in
            seen.append((name, around))
            return AttributedString("@" + name)
        }
        XCTAssertEqual(String(drawn.characters), "@ios 看")
        XCTAssertEqual(seen.map(\.0), ["ios"])
        XCTAssertEqual(seen.first?.1.contains(.stronglyEmphasized), true)
        XCTAssertEqual(drawn.runs.first.map { String(drawn[$0.range].characters) }, "@ios")
        XCTAssertEqual(drawn.runs.first?.link?.absoluteString, "https://example.org/", "the name still opens the link")
        XCTAssertNil(drawn.runs.last?.link)
    }

    /// A text that writes one of the characters a name stands in as, or the `&#…;` the Markdown reads as one, draws no
    /// name it did not write; its mentions are words then (#2610).
    func testACharacterANameStandsInAsWrittenInTheTextDrawsNoName() {
        for written in ["&#x10F000; 问 @ios", "&#X10f000; 问 @ios", "&#1110016; 问 @ios", "&#01110016; 问 @ios", "&#x0010F000; 问 @ios",
                        "\u{10F000} 问 @ios"] {
            let (marked, names) = RoomText.markingMentions(written, handles: ["ios"])
            XCTAssertEqual(names, [], written)
            var drawn = 0
            _ = RoomText.unmarking(RoomMarkdown.attributed(marked, lineStart: true), names: names) { name, _ in
                drawn += 1
                return AttributedString("@" + name)
            }
            XCTAssertEqual(drawn, 0, written)
        }
        let (fine, names) = RoomText.markingMentions("&#x41; &#xE000; &#38; 问 @ios", handles: ["ios"])
        XCTAssertEqual(names, ["ios"], "other characters written so mark nothing")
        XCTAssertTrue(fine.hasPrefix("&#x41; &#xE000; &#38; 问 "))
    }

    // MARK: - the page's second version (design-room-ui-v2)

    func testAttentionTheSummaryCountAndBlockedTasksAreRead() throws {
        let attention = try JSONDecoder().decode(RoomAttention.self, from: Data(#"""
        {"items":[
          {"room":"r1","roomName":"登录","kind":"permission","handle":"ios","terminal":"t9","text":"","at":9},
          {"room":"r1","roomName":"登录","kind":"blocked","task":4,"topic":21,"handle":"ios","text":"iOS 表单：等字段名","at":8},
          {"room":"r2","roomName":"文档","kind":"question","seq":12,"handle":"api","task":3,"text":"字段叫\nexpiresAt 行吗？","at":7},
          {"room":"r2","roomName":"文档","kind":"rounds","text":"7","at":6},
          {"room":"r2","roomName":"文档","kind":"trust","handle":"web","terminal":"t3","text":"Do you trust the files in this folder?","at":5},
          {"room":"r3","roomName":"新","kind":"someday","text":"","at":1}]}
        """#.utf8))
        XCTAssertEqual(attention.items.map(\.line), ["⚠ ios 等你确认权限", "⚠ 卡住：iOS 表单：等字段名", "api 问你：字段叫 expiresAt 行吗？", "会话间已聊 7 条，没有你参与", "⚠ web 等你信任文件夹", "有事等你处理"])
        XCTAssertEqual(attention.items[2].seq, 12)
        XCTAssertEqual(attention.items[1].topic, 21)                      // a stuck topic opens there (user #837)
        XCTAssertNil(attention.items[2].topic)
        XCTAssertEqual(attention.items[0].terminal, "t9")
        XCTAssertEqual(attention.items.map(\.urgent), [true, true, false, false, true, false])
        XCTAssertEqual(Set(attention.items.map(\.id)).count, 6)

        let list = try JSONDecoder().decode(RoomList.self, from: Data(#"{"rooms":[{"id":"a","name":"a","attention":2,"unread":0,"forYou":false},{"id":"b","name":"b"}]}"#.utf8))
        XCTAssertEqual(list.rooms.map(\.attention), [2, 0])
        XCTAssertEqual(list.attention, 2)

        let room = try JSONDecoder().decode(RoomDetail.self, from: Data(#"""
        {"room":{"id":"r","name":"r","lastSeq":3,"readSeq":3},
         "seats":[{"handle":"you","kind":"user"},
                  {"handle":"api","kind":"session","state":"idle","muted":true,"mutedBy":"you"},
                  {"handle":"ios","kind":"session","state":"exited","muted":false,"mutedBy":null},
                  {"handle":"web","kind":"session","state":"idle"}],
         "messages":[{"seq":1,"from":"you","to":["api","ios","web"],"text":"@all 看一下","at":1},
                     {"seq":2,"from":"api","to":["you"],"text":"可以吗？","at":2,"expects":"answer","task":4},
                     {"seq":3,"from":"you","to":[],"text":"记一笔","at":3}],
         "tasks":[{"n":4,"title":"iOS 表单","state":"blocked","owner":"ios","note":"等字段名"}],
         "taskStats":{"4":{"wakes":3,"chars":12345,"posts":8,"calls":21},"x":{"wakes":1}},
         "reads":{"1":["api","web"],"2":["ios"]}}
        """#.utf8))
        XCTAssertEqual(room.tasks[0].state, .blocked)
        XCTAssertEqual(room.tasks[0].state.says, "卡住")
        XCTAssertEqual(room.taskStats, [4: RoomStats(wakes: 3, chars: 12345, posts: 8, calls: 21)])
        XCTAssertEqual(room.taskStats[4]?.line, "唤醒 3 次 · 1.2 万字 · 8 条消息 · 21 次调用")
        XCTAssertEqual(room.seat("api")?.muted, true)
        XCTAssertEqual(room.seat("api")?.mutedBy, "you")
        XCTAssertEqual(room.seat("web")?.muted, false)
        XCTAssertEqual(room.messages[1].expects, "answer")
        XCTAssertEqual(room.reads[1], ["api", "web"])

        // Of the user's own message for others: who read it. Not on another's, nor on one for nobody.
        let first = RoomReaders.of(room.messages[0], in: room)
        XCTAssertEqual(first.word, "2/3 已读")
        XCTAssertEqual(first.unread, ["ios"])
        XCTAssertEqual(RoomReaders.of(room.messages[1], in: room).total, 0)
        XCTAssertEqual(RoomReaders.of(room.messages[2], in: room).total, 0)
    }

    func testAQuoteASnippetAndATaskNamedAtTheStart() {
        XCTAssertEqual(RoomRow.quoteLine("接口改好了，\n字段见 **T3/api.md**"), "接口改好了， 字段见 **T3/api.md**")
        let long = String(repeating: "长", count: 55) + "**粗体在这里**"
        XCTAssertEqual(RoomRow.quoteLine(long), String(repeating: "长", count: 55) + "**粗体在**…")
        XCTAssertEqual(RoomRow.quoteLine(String(repeating: "a", count: 58) + "`code`"), String(repeating: "a", count: 58) + "`c`…")

        let s = RoomSnippet.of("前面说了很多很多很多很多很多很多很多很多很多话，然后 Login 接口改好了，后面还有", query: "login", around: 6)
        XCTAssertEqual(s.before, "…多话，然后 ")
        XCTAssertEqual(s.hit, "Login")
        XCTAssertEqual(s.after, " 接口改好了…")
        XCTAssertEqual(RoomSnippet.of("短", query: "x").after, "短")
        XCTAssertEqual(RoomSnippet.of("接口：**`GET /clash`**", query: "接口").after, "：GET /clash")

        let messages = [RoomMessage(seq: 1, from: "a", text: "x", task: 3), RoomMessage(seq: 2, from: "a", text: "x", task: 3), RoomMessage(seq: 3, from: "a", text: "x")]
        XCTAssertEqual(RoomMessagePage.byTask(messages, since: 1), [3: 1])
    }

    func testBrowseAndMemberCallsAreAsTheServiceTakesThem() async throws {
        let transport = FakeTransport { req, _ in
            let path = req.url?.path ?? "", method = req.httpMethod ?? ""
            switch (method, path) {
            case ("GET", "/rooms/attention"):
                return (Data(#"{"items":[{"room":"r","roomName":"R","kind":"rounds","text":"6","at":1}]}"#.utf8), httpResponse(req.url, status: 200))
            case ("GET", "/rooms/r/messages"):
                return (Data(#"{"messages":[{"seq":9,"from":"api","to":[],"text":"hi","at":1,"task":3}],"byTask":{"3":2,"5":1}}"#.utf8), httpResponse(req.url, status: 200))
            case ("PATCH", "/rooms/r/seats/api"):
                return (Data(#"{"seat":{"handle":"api","kind":"session","muted":true,"mutedBy":"you"}}"#.utf8), httpResponse(req.url, status: 200))
            case ("POST", "/rooms/r/seats/api/resume"):
                return (Data(#"{"seat":{"handle":"api","kind":"session","state":"busy"},"terminal":{"id":"t2"}}"#.utf8), httpResponse(req.url, status: 201))
            case ("DELETE", "/rooms/r/seats/api"):
                let ending = req.url?.query?.contains("close=end") == true
                return (Data((ending ? #"{"ok":true,"closed":false,"handingOver":true}"# : #"{"ok":true,"closed":false}"#).utf8), httpResponse(req.url, status: 200))
            default: return (Data(#"{"ok":true}"#.utf8), httpResponse(req.url, status: 200))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let attention = try await api.roomAttention()
        XCTAssertEqual(attention.items.first?.line, "会话间已聊 6 条，没有你参与")
        let page = try await api.roomMessages("r", task: 3, since: 7)
        XCTAssertEqual(page.messages.map(\.seq), [9])
        XCTAssertEqual(page.byTask, [3: 2, 5: 1])
        _ = try await api.roomMessages("r", task: 3, query: "登录")
        _ = try await api.roomMessages("r", before: 40, limit: 500)
        let muted = try await api.muteSeat("api", in: "r", muted: true)
        XCTAssertTrue(muted.muted)
        let back = try await api.resumeSeat("api", in: "r")
        XCTAssertEqual(back.state, .busy)
        let kicked = try await api.unseat("api", in: "r")
        XCTAssertFalse(kicked.handingOver)
        let ended = try await api.unseat("api", in: "r", close: .end)
        XCTAssertTrue(ended.handingOver)
        try await api.unseat("api", in: "r", close: .end, now: true)

        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")\($0.url?.query.map { "?" + $0 } ?? "")" }, [
            "GET /rooms/attention",
            "GET /rooms/r/messages?task=3&since=7&limit=200",
            "GET /rooms/r/messages?q=%E7%99%BB%E5%BD%95&task=3&limit=200",
            "GET /rooms/r/messages?before=40&limit=200",
            "PATCH /rooms/r/seats/api", "POST /rooms/r/seats/api/resume",
            "DELETE /rooms/r/seats/api", "DELETE /rooms/r/seats/api?close=end", "DELETE /rooms/r/seats/api?close=end&now=1",
        ])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[4].httpBody)) as? NSDictionary)
        XCTAssertEqual(body, ["muted": true])
    }

    /// A session's avatar (2026-11-24; the service's avatars.ts): one for each look, read off the seat; the library;
    /// the dispatch desk marked in the list and the room's head.
    func testAvatarsAndTheDeskAreRead() throws {
        let json = #"""
        {"room":{"id":"d","name":"调度台","desk":true,"lastSeq":0,"readSeq":0},
         "seats":[
           {"handle":"you","kind":"user","avatar":null},
           {"handle":"ios","kind":"session","face":{"rows":["#.#.#",".###.","##.##",".###.","#.#.#"],"color":3},
            "avatar":{"pixel":{"kind":"grid","id":"p1","palette":["611c17","ab7c51"],"rows":["0.1","..","Z0"]},"classic":{"kind":"emoji","id":"e1","emoji":"🦊","bg":4}}},
           {"handle":"api","kind":"session","avatar":{"pixel":{"kind":"face","id":"f2","rows":["#####","#...#","#...#","#...#","#####"],"color":7},"classic":null}},
           {"handle":"web","kind":"session","avatar":{"pixel":{"kind":"sprite"},"classic":{"kind":"emoji"}}},
           {"handle":"old","kind":"session"}]}
        """#
        let room = try JSONDecoder().decode(RoomDetail.self, from: Data(json.utf8))
        XCTAssertTrue(room.room.desk)
        XCTAssertNil(room.seat("you")?.avatar)
        let ios = try XCTUnwrap(room.seat("ios")?.avatar)
        XCTAssertEqual(ios.pixel, .grid(id: "p1", palette: ["611c17", "ab7c51"], rows: ["0.1", "..", "Z0"]))
        XCTAssertEqual(ios.classic, RoomClassicAvatar(id: "e1", emoji: "🦊", bg: 4))
        XCTAssertEqual(ios.classic?.rgb(dark: true), RoomFace.colorsDark[4])
        let api = try XCTUnwrap(room.seat("api")?.avatar)
        XCTAssertEqual(api.pixel, .face(id: "f2", face: RoomFace(rows: ["#####", "#...#", "#...#", "#...#", "#####"], color: 7)))
        XCTAssertNil(api.classic)
        // What this app can not read is unchosen, not a room it can not read.
        XCTAssertEqual(room.seat("web")?.avatar, RoomAvatar())
        XCTAssertNil(room.seat("old")?.avatar)

        // A character's cells: indices in 0-9a-zA-Z, `.` empty, an index past the palette left out.
        let cells = RoomGrid.cells(palette: ["611c17", "ab7c51"], rows: ["0.1", "..", "Z0"])
        XCTAssertEqual(cells.map { "\($0.x),\($0.y),\(String($0.rgb, radix: 16))" }, ["0,0,611c17", "2,0,ab7c51", "1,2,611c17"])
        XCTAssertEqual([RoomGrid.index("0"), RoomGrid.index("9"), RoomGrid.index("a"), RoomGrid.index("z"), RoomGrid.index("A"), RoomGrid.index("Z"), RoomGrid.index(".")], [0, 9, 10, 35, 36, 61, nil])
        XCTAssertEqual(RoomAvatar.initials("ios"), "IO")
        XCTAssertEqual(RoomAvatar.initials("a"), "A")
        XCTAssertEqual(RoomAvatar.initials("mac-app"), "MA")

        let list = try JSONDecoder().decode(RoomList.self, from: Data(#"{"rooms":[{"id":"a","name":"A"},{"id":"d","name":"调度台","desk":true},{"id":"b","name":"B"}]}"#.utf8))
        XCTAssertEqual(list.rooms.map(\.desk), [false, true, false])
        XCTAssertEqual(list.ordered.map(\.id), ["d", "a", "b"])

        let library = try JSONDecoder().decode(RoomAvatarLibrary.self, from: Data(#"""
        {"faces":[{"id":"f1","rows":["#.#.#",".###.","##.##",".###.","#.#.#"],"color":2}],"art":[{"id":"p1","palette":["ffffff"],"rows":["0"]}],"emoji":[{"id":"e1","emoji":"🦊"}]}
        """#.utf8))
        XCTAssertEqual(library.faces.first?.face.color, 2)
        XCTAssertEqual(library.art.map(\.id), ["p1"])
        XCTAssertEqual(library.emoji.first?.emoji, "🦊")
    }

    /// User #5877: the avatar picker opens on the tab matching the active InterfaceLook.
    func testAvatarPickerDefaultTabFollowsInterfaceLook() {
        XCTAssertEqual(RoomAvatarTab.defaultTab(for: .classic), .classic)
        XCTAssertEqual(RoomAvatarTab.defaultTab(for: .pixel), .pixel)
    }

    /// 等你处理 in a notification: no warning mark, the member with its `@`; its identity is what a new one is told by.
    func testAnAttentionItemIsToldInANotification() {
        let permission = RoomAttentionItem(room: "r", roomName: "登录", kind: .permission, handle: "ios")
        XCTAssertEqual(permission.noticeLine, "@ios 等你确认权限")
        XCTAssertEqual(RoomAttentionItem(room: "r", roomName: "登录", kind: .question, handle: "api", task: 3, seq: 9, text: "用哪个字段？").noticeLine, "@api 问你：用哪个字段？")
        XCTAssertEqual(RoomAttentionItem(room: "r", roomName: "登录", kind: .blocked, handle: "ios", task: 4, topic: 12, text: "等接口").noticeLine, "卡住：等接口")
        XCTAssertNotEqual(permission.id, RoomAttentionItem(room: "r", roomName: "登录", kind: .permission, handle: "web").id)
        XCTAssertEqual(permission.id, RoomAttentionItem(room: "r", roomName: "改名了", kind: .permission, handle: "ios", text: "x", at: 5).id)
    }

    func testAvatarCallsAreAsTheServiceTakesThem() async throws {
        let transport = FakeTransport { req, _ in
            if req.httpMethod == "GET" { return (Data(#"{"faces":[],"art":[],"emoji":[{"id":"e2","emoji":"🐼"}]}"#.utf8), httpResponse(req.url, status: 200)) }
            return (Data(#"{"avatar":{"pixel":{"kind":"grid","id":"p7","palette":["000000"],"rows":["0"]},"classic":null}}"#.utf8), httpResponse(req.url, status: 200))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let library = try await api.roomAvatars()
        XCTAssertEqual(library.emoji.map(\.id), ["e2"])
        let set = try await api.setAvatar("ios", in: "r", pixel: .id("p7"))
        XCTAssertEqual(set.pixel?.id, "p7")
        try await api.setAvatar("ios", in: "r", classic: .emoji(id: "e2", bg: 5))
        try await api.setAvatar("ios", in: "r", pixel: .reset, classic: .reset)
        try await api.setAvatar("ios", in: "r", classic: .emojiText("🦭", bg: nil))
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, ["GET /rooms/avatars"] + Array(repeating: "PUT /rooms/r/seats/ios/avatar", count: 4))
        let bodies = try transport.requests.dropFirst().map { try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap($0.httpBody)) as? NSDictionary) }
        XCTAssertEqual(bodies[0], ["pixel": ["id": "p7"]])
        XCTAssertEqual(bodies[1], ["classic": ["id": "e2", "bg": 5]])
        XCTAssertEqual(bodies[2], ["pixel": NSNull(), "classic": NSNull()])
        XCTAssertEqual(bodies[3], ["classic": ["emoji": "🦭"]])
    }

    /// A Mac from before the room's secrets went may still count them (`secrets`); with or without, a room reads.
    func testARoomReadsWithOrWithoutASecretsCount() throws {
        let with = try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r","name":"n"},"seats":[],"secrets":3}"#.utf8))
        let without = try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r","name":"n"},"seats":[]}"#.utf8))
        XCTAssertEqual(with, without)
        XCTAssertNoThrow(try JSONDecoder().decode(RoomList.self, from: Data(#"{"rooms":[{"id":"r","name":"n","secrets":2},{"id":"q","name":"m"}]}"#.utf8)))
    }

    /// 删除消息 (user #278) and folding (user #280): a deleted message reads as such; the call as the service takes it.
    func testMessageIsDeletedAndLongOnesFold() async throws {
        let gone = try JSONDecoder().decode(RoomMessage.self, from: Data(#"{"seq":3,"from":"you","to":[],"text":"","at":1,"deleted":{"at":2,"by":"you"}}"#.utf8))
        XCTAssertTrue(gone.deleted)
        XCTAssertFalse(try JSONDecoder().decode(RoomMessage.self, from: Data(#"{"seq":3,"from":"you","text":"x","deleted":null}"#.utf8)).deleted)
        XCTAssertFalse(try JSONDecoder().decode(RoomMessage.self, from: Data(#"{"seq":3,"from":"you","text":"x"}"#.utf8)).deleted)
        XCTAssertFalse(RoomMessage.isLong("短"))
        XCTAssertFalse(RoomMessage.isLong(Array(repeating: "x", count: 12).joined(separator: "\n")))
        XCTAssertTrue(RoomMessage.isLong(Array(repeating: "x", count: 13).joined(separator: "\n")))
        XCTAssertTrue(RoomMessage.isLong(String(repeating: "长", count: 800)))

        let transport = FakeTransport { req, _ in
            (Data(#"{"ok":true,"reached":["daemon"],"withdrawn":["web"],"told":9}"#.utf8), httpResponse(req.url, status: 200))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let told = try await api.deleteRoomMessage(room: "r", seq: 4, tell: true)
        XCTAssertEqual(told, RoomMessageDeleted(reached: ["daemon"], withdrawn: ["web"], told: 9))
        try await api.deleteRoomMessage(room: "r", seq: 5)
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "") \($0.url?.query ?? "")" },
                       ["DELETE /rooms/r/messages/4 tell=1", "DELETE /rooms/r/messages/5 "])
    }

    // MARK: - tables (user #191)

    func testATableBetweenWordsIsItsOwnStretch() {
        let text = "结果如下：\n| 模型 | 结果 |\n|---|:--:|\n| `opus` | **ok** |\n| sonnet | [日志](https://example.com) |\n以上。"
        XCTAssertEqual(RoomTable.stretches(text), [
            .text("结果如下："),
            .table(header: ["模型", "结果"], rows: [["`opus`", "**ok**"], ["sonnet", "[日志](https://example.com)"]]),
            .text("以上。"),
        ])
    }

    func testTwoTables() {
        let text = "a | b\n--- | ---\n1 | 2\n\n|x|\n|:---:|\n|y|"
        XCTAssertEqual(RoomTable.stretches(text), [
            .table(header: ["a", "b"], rows: [["1", "2"]]),
            .text(""),
            .table(header: ["x"], rows: [["y"]]),
        ])
    }

    func testPipesInACodeBlockAreNoTable() {
        let text = "看这段：\n```\n| a | b |\n|---|---|\n```\n完"
        XCTAssertEqual(RoomTable.stretches(text), [
            .text("看这段："),
            .code(language: nil, text: "| a | b |\n|---|---|"),
            .text("完"),
        ])
    }

    /// `#6411`: fenced code blocks in room messages (CommonMark `` ``` `` / `~~~`, language tag, longer fences,
    /// inline `` ```ls``` `` not misparsed, unclosed fence to EOF, CRLF, indented fences, and pipes/@/# staying literal).
    func testFencedCodeBlocksInRoomStretches() {
        // 1) Backtick fence with language, @mention and #ref literal inside, plus blank lines around fence
        let swiftMsg = "@you 看下对齐表和代码：\n\n```swift\nlet note = \"@daemon #35\"\nprint(note)\n```\n\n以上。"
        XCTAssertEqual(RoomTable.stretches(swiftMsg), [
            .text("@you 看下对齐表和代码："),
            .code(language: "swift", text: "let note = \"@daemon #35\"\nprint(note)"),
            .text("以上。"),
        ])

        // 2) Tilde fence (`~~~`) with pipe table inside must NOT be parsed as `.table`
        let tildeMsg = "~~~text\n| 平台 | 状态 |\n|---|---|\n| iOS | 通过 |\n~~~"
        XCTAssertEqual(RoomTable.stretches(tildeMsg), [
            .code(language: "text", text: "| 平台 | 状态 |\n|---|---|\n| iOS | 通过 |"),
        ])

        // 3) Four-backtick fence containing three backticks inside stays one code block
        let nested = "````md\n```bash\necho hi\n```\n````"
        XCTAssertEqual(RoomTable.stretches(nested), [
            .code(language: "md", text: "```bash\necho hi\n```"),
        ])

        // 4) Inline triple-backtick code span (` ```ls``` `) on one line must NOT be treated as a fence
        let inlineTriple = "运行 ```ls``` 查看当前目录"
        XCTAssertEqual(RoomTable.stretches(inlineTriple), [.text(inlineTriple)])

        // 5) Unclosed fence runs to the end of the message
        let unclosed = "日志：\n```bash\ncargo test\n#32 @ios-app"
        XCTAssertEqual(RoomTable.stretches(unclosed), [
            .text("日志："),
            .code(language: "bash", text: "cargo test\n#32 @ios-app"),
        ])

        // 6) Indented fence strips opening indent and handles CRLF line endings
        let indentedCRLF = "说明：\r\n  ```json extra\r\n  {\"ok\": true}\r\n  ```\r\n完"
        XCTAssertEqual(RoomTable.stretches(indentedCRLF), [
            .text("说明："),
            .code(language: "json", text: "{\"ok\": true}"),
            .text("完"),
        ])

        // 7) Mixed table and fenced code block in the same message
        let mixed = "| A | B |\n|---|---|\n| 1 | 2 |\n```text\n┌──────┬──────┐\n│ 端口 │ 状态 │\n└──────┴──────┘\n```"
        XCTAssertEqual(RoomTable.stretches(mixed), [
            .table(header: ["A", "B"], rows: [["1", "2"]]),
            .code(language: "text", text: "┌──────┬──────┐\n│ 端口 │ 状态 │\n└──────┴──────┘"),
        ])
    }

    /// `#6460`: single-line previews (`RoomSummary.lastLine`, `RoomMarkdown.preview`, `RoomTopicReply.line`,
    /// `RoomRow.quoteLine`, `RoomRow.quote`, `RoomSnippet.of`, `RoomAttentionItem.line`, `LiveSummary`, `ChannelsSnapshot`)
    /// strip CommonMark fence opener/closer lines BEFORE flattening `\n`, preserving code body and inline `` `code` `` / `` ```ls``` ``.
    func testSingleLinePreviewsStripFencedCodeDelimiters() {
        // 1) Fence-first message (```swift ... ```)
        let fenceFirst = "```swift\nlet x = 1\n```\n已通过 **测试**"
        XCTAssertEqual(RoomMarkdown.stripFences(fenceFirst), "let x = 1 已通过 **测试**")
        let summary1 = RoomSummary(id: "r1", name: "Dev", last: .init(seq: 1, from: "daemon", text: fenceFirst, at: 0))
        XCTAssertEqual(summary1.lastLine, "daemon: let x = 1 已通过 **测试**")
        XCTAssertFalse(summary1.lastLine.contains("```"))
        let preview1 = RoomMarkdown.preview(summary1.lastLine)
        XCTAssertEqual(String(preview1.characters), "daemon: let x = 1 已通过 测试")

        // 2) Truncated / unclosed fence (common when daemon truncates last.text)
        let truncated = "看日志：\n```bash\nnpm test -- clash"
        let summary2 = RoomSummary(id: "r2", name: "Dev", last: .init(seq: 2, from: "daemon", text: truncated, at: 0))
        XCTAssertEqual(summary2.lastLine, "daemon: 看日志： npm test -- clash")
        XCTAssertEqual(String(RoomMarkdown.preview(truncated).characters), "看日志： npm test -- clash")

        // 3) Tilde fence (`~~~`) + indented fence + CRLF
        let tilde = "~~~json\r\n{\"ok\": true}\r\n~~~"
        XCTAssertEqual(RoomMarkdown.stripFences(tilde), "{\"ok\": true}")
        let bareTruncated = "结果如下：\n```"
        XCTAssertEqual(RoomMarkdown.stripFences(bareTruncated), "结果如下：")

        // 4) Inline `code` and single-line ```ls``` are NOT stripped as fences
        let inlineCmd = "运行 ```ls``` 和 `git status`"
        XCTAssertEqual(RoomMarkdown.stripFences(inlineCmd), inlineCmd)
        let inlinePreview = RoomMarkdown.preview(inlineCmd)
        XCTAssertEqual(String(inlinePreview.characters), "运行 ls 和 git status")
        XCTAssertTrue(inlinePreview.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })

        // 5) Topic reply line, reply quote line, RoomRow.quote, RoomSnippet, RoomAttentionItem, and ChannelsSnapshot
        let reply = RoomTopicReply(seq: 5, from: "ios", text: "```text\n│ iOS │ OK │\n```", at: 0)
        XCTAssertEqual(reply.line, "│ iOS │ OK │")
        XCTAssertEqual(RoomRow.quoteLine("复测：\n```swift\nlet ok = true\n```"), "复测： let ok = true")
        XCTAssertEqual(RoomRow.quote("@you 看：\n```bash\necho hi\n```"), "看： echo hi")
        let snippet = RoomSnippet.of("说明：\n```swift\nlet ok = true\n```", query: "ok")
        XCTAssertFalse((snippet.before + snippet.hit + snippet.after).contains("```"))
        XCTAssertFalse((snippet.before + snippet.hit + snippet.after).contains("swift"))
        let attn = RoomAttentionItem(room: "r1", roomName: "Dev", kind: .question, handle: "ios", seq: 9, text: "看这段：\n```sh\nls -la\n```")
        XCTAssertEqual(attn.line, "ios 问你：看这段： ls -la")

        // 6) LiveSummary (LiveChat) & ChannelsSnapshot widget strip fences cleanly
        let feedRoom = LiveFeed.Room(id: "r1", name: "Dev", unread: 1, forYou: true, questions: 0, working: 0,
                                     last: .init(seq: 1, from: "daemon", text: "```swift\nlet a = 1\n```", at: Date(), face: nil, avatar: nil), faces: [])
        let liveRoom = LiveSummary.room(feedRoom, text: 80)
        XCTAssertEqual(liveRoom.last?.text, "let a = 1")
        let snapshot = ChannelsSnapshot(RoomList(rooms: [summary1]), classic: true, you: nil)
        XCTAssertEqual(snapshot.channels.first?.text, "let x = 1 已通过 测试")
    }

    func testAHeaderWithoutItsSeparatorIsNoTable() {
        for text in ["| a | b |\n| 1 | 2 |", "| a | b |", "a | b\n---", "@you 用 `a|b` 就行\n- 一\n> 引用"] {
            XCTAssertEqual(RoomTable.stretches(text), [.text(text)], text)
        }
    }

    /// 撤回与退回 on the phone (user #888; the Mac's user #288, #290): what the service says of taken-back members and
    /// messages, and the calls as it takes them.
    func testRecallAndRewindOnThePhone() async throws {
        let seat = try JSONDecoder().decode(RoomSeat.self, from: Data(#"{"handle":"api","kind":"session","rewound":{"at":5,"why":"safeguard","seq":7,"marked":true}}"#.utf8))
        XCTAssertEqual(seat.rewound, RoomSeat.Rewound(at: 5, why: "safeguard", seq: 7, marked: true))
        XCTAssertTrue(seat.rewound?.says.contains("safeguard") == true)
        XCTAssertNil(try JSONDecoder().decode(RoomSeat.self, from: Data(#"{"handle":"api","rewound":null}"#.utf8)).rewound)
        XCTAssertTrue(try JSONDecoder().decode(RoomMessage.self, from: Data(#"{"seq":3,"from":"api","text":"x","rewound":{"at":2}}"#.utf8)).rewound)
        XCTAssertFalse(try JSONDecoder().decode(RoomMessage.self, from: Data(#"{"seq":3,"from":"api","text":"x"}"#.utf8)).rewound)
        XCTAssertTrue(RoomMessage(seq: 1, from: "api", text: "x").recallable)
        XCTAssertTrue(RoomMessage(seq: 1, from: RoomSeat.you, to: ["api"], text: "x").recallable)
        XCTAssertFalse(RoomMessage(seq: 1, from: RoomSeat.you, text: "x").recallable, "the user's own, for nobody: nothing to take back")

        let transport = FakeTransport { req, _ in
            switch (req.httpMethod ?? "", req.url?.path ?? "") {
            case ("DELETE", _): return (Data(#"{"ok":true,"reached":["api"],"withdrawn":[],"rewound":[{"handle":"api","ok":true},{"handle":"web","ok":false,"error":"没有记录"}]}"#.utf8), httpResponse(req.url))
            case ("GET", _): return (Data(#"{"files":[{"path":"/w/a.ts","action":"restore","changed":false},{"path":"/w/b.ts","action":"remove","changed":true}]}"#.utf8), httpResponse(req.url))
            case ("POST", _): return (Data(#"{"restored":["/w/a.ts"]}"#.utf8), httpResponse(req.url))
            default: return (Data(#"{"seat":{"handle":"api"}}"#.utf8), httpResponse(req.url))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let recalled = try await api.recallRoomMessage(room: "r", seq: 4)
        XCTAssertEqual(recalled, RoomRecalled(back: ["api"], missed: [RoomRecallMiss(handle: "web", why: "没有记录")]))
        try await api.rewindSeen("api", in: "r")
        let shown = try await api.rewindFiles("api", as: nil, in: "r"), files = shown.files
        XCTAssertEqual(files.map(\.path), ["/w/a.ts", "/w/b.ts"])
        XCTAssertEqual(files[1].changed, true)
        let restored = try await api.putRewindFiles(shown, in: "r", force: false)
        XCTAssertEqual(restored, ["/w/a.ts"])
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "") \($0.url?.query ?? "")" },
                       ["DELETE /rooms/r/messages/4 rewind=1", "PATCH /rooms/r/seats/api ", "GET /rooms/r/seats/api/rewind/files ", "POST /rooms/r/seats/api/rewind/files "])
        XCTAssertEqual(String(data: transport.requests[1].httpBody ?? Data(), encoding: .utf8), #"{"rewindSeen":true}"#)
        XCTAssertEqual(String(data: transport.requests[3].httpBody ?? Data(), encoding: .utf8), #"{"force":false}"#)
    }

    /// Lead #4818, #4820: put back only of the member, and of the time it was taken back, that they were shown of.
    func testFilesArePutBackOnlyOfWhomTheyWereShown() async throws {
        let detail = try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r"},"seats":[{"handle":"api","kind":"session","member":"m1"}]}"#.utf8))
        let transport = FakeTransport { req, _ in
            if req.httpMethod == "GET" { return (Data(#"{"files":[],"rewound":170}"#.utf8), httpResponse(req.url)) }
            return (Data(#"{"error":"@api 又退回过一次，请重新预览"}"#.utf8), httpResponse(req.url, status: 409))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let shown = try await api.rewindFiles("api", as: detail, in: "r")
        do { _ = try await api.putRewindFiles(shown, in: "r", force: true); XCTFail("refused") }
        catch { XCTAssertEqual(error.localizedDescription, "@api 又退回过一次，请重新预览") }
        XCTAssertEqual(transport.requests.map { $0.url?.query ?? "" }, ["member=m1", "member=m1&rewound=170"])
        XCTAssertEqual(String(data: transport.requests[1].httpBody ?? Data(), encoding: .utf8), #"{"force":true}"#)
        // Asked of a room read before members were told apart, by a service that does: whoever has the name (review #4850).
        let anyones = try await api.rewindFiles("api", as: nil, in: "r")
        XCTAssertTrue(anyones.unsure)
        XCTAssertFalse(shown.unsure)
        do { _ = try await api.putRewindFiles(anyones, in: "r", force: false); XCTFail("refused") }
        catch { XCTAssertEqual(error.localizedDescription, RewindFiles.notYet) }
    }

    /// Lead #4871: shown by an older service, they are still those only while the member is as it was.
    func testFilesAnOlderServiceShowedAreOfTheMemberAsItWas() async throws {
        func room(_ joined: Int = 1, _ terminal: String = "t1", _ at: Int = 7, _ member: String = "") throws -> RoomDetail {
            try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r"},"seats":[{"handle":"api","kind":"session","joinedAt":\#(joined),"terminal":"\#(terminal)","rewound":{"at":\#(at),"why":"recall","seq":2,"marked":true}\#(member)}]}"#.utf8))
        }
        let transport = FakeTransport { req, _ in (Data(#"{"files":[]}"#.utf8), httpResponse(req.url)) }
        let shown = try await AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok").rewindFiles("api", as: room(), in: "r")
        XCTAssertTrue(shown.byNameAlone)
        XCTAssertTrue(shown.isStill(in: try room()))
        XCTAssertNil(shown.refusal(in: try room()))
        XCTAssertFalse(shown.isStill(in: try room(2)))
        XCTAssertEqual(shown.refusal(in: try room(2)), shown.changed)
        XCTAssertFalse(shown.isStill(in: try room(1, "t2")))
        XCTAssertEqual(shown.refusal(in: try room(1, "t2")), shown.changed)
        XCTAssertFalse(shown.isStill(in: try room(1, "t1", 8)), "taken back again")
        XCTAssertEqual(shown.refusal(in: try room(1, "t1", 8)), shown.changed)
        XCTAssertFalse(shown.isStill(in: try room(1, "t1", 7, #","member":"m1""#)), "updated since")
        XCTAssertEqual(shown.refusal(in: try room(1, "t1", 7, #","member":"m1""#)), RewindFiles.upgraded)
        XCTAssertEqual(shown.refusal(in: try room(1, "t1", 8, #","member":"m1""#)), shown.changed, "updated and taken back again")
        XCTAssertFalse(shown.isStill(in: nil))
        XCTAssertEqual(shown.refusal(in: nil), shown.changed)
    }

    func testThePictureViewerPagesThroughTheRoomsPicturesAsTheMacs() {
        let messages = [
            RoomMessage(seq: 1, from: "alpha", text: "a", at: 1000, files: ["/f/a.png", "/f/notes.md"]),
            RoomMessage(seq: 2, from: "beta", text: "gone", at: 2000, files: ["/f/b.png"], deleted: true),
            RoomMessage(seq: 3, from: "you", text: "c", at: 3000, files: ["/f/c.JPG", "/f/a.png"]),
            RoomMessage(seq: 4, from: "gamma", text: "d", at: 4000, files: ["/f/d.heic"]),
        ]
        let set = RoomPictureSet.of(messages, tapped: "/f/c.JPG")
        XCTAssertEqual(set.items.map(\.path), ["/f/a.png", "/f/c.JPG", "/f/d.heic"])
        XCTAssertEqual(set.items.map(\.seq), [1, 3, 4])
        XCTAssertEqual(set.start, 1)
        // One the room does not have (a picture named in words, a topic's own reply) comes last, and opens there.
        let named = RoomPictureSet.of(messages, tapped: "/w/shot.png")
        XCTAssertEqual(named.items.map(\.path), ["/f/a.png", "/f/c.JPG", "/f/d.heic", "/w/shot.png"])
        XCTAssertEqual(named.items.last?.seq, 0)
        XCTAssertEqual(named.start, 3)
        // Review #1064: the same picture sent again is one page, the one tapped — who sent it, when, where it opens from.
        let again = RoomPictureSet.of(messages, tapped: "/f/a.png", in: messages[2])
        XCTAssertEqual(again.items.map(\.path), ["/f/a.png", "/f/c.JPG", "/f/d.heic"])
        XCTAssertEqual(again.start, 0)
        XCTAssertEqual(again.items[0].from, "you")
        XCTAssertEqual(again.items[0].zoomID, "3|/f/a.png")
        XCTAssertEqual(RoomPictureSet.of(messages, tapped: "/f/a.png", in: messages[0]).items[0].zoomID, "1|/f/a.png")
        XCTAssertNotEqual(again.id, RoomPictureSet.of(messages, tapped: "/f/a.png", in: messages[0]).id)
        // One not among the room's opens out of the message it was tapped in, said by who sent it.
        let reply = RoomPictureSet.of(messages, tapped: "/w/shot.png", in: RoomMessage(seq: 9, from: "delta", text: "![](shot.png)", at: 9000, topic: 3))
        XCTAssertEqual(reply.items.last?.seq, 9)
        XCTAssertEqual(reply.items.last?.from, "delta")
        XCTAssertEqual(reply.items.last?.zoomID, "9|/w/shot.png")
        // Review #1106: a topic's reply the room has not, sending a picture the room has — one page, as the reply's.
        let topicReply = RoomMessage(seq: 12, from: "epsilon", text: "again", at: 12_000, files: ["/f/a.png"], topic: 1)
        let fromTopic = RoomPictureSet.of(messages, tapped: "/f/a.png", in: topicReply)
        XCTAssertEqual(fromTopic.items.map(\.path), ["/f/a.png", "/f/c.JPG", "/f/d.heic"])
        XCTAssertEqual(fromTopic.start, 0)
        XCTAssertEqual(fromTopic.items[0].from, "epsilon")
        XCTAssertEqual(fromTopic.items[0].at, 12_000)
        XCTAssertEqual(fromTopic.items[0].zoomID, "12|/f/a.png")
    }

    /// Topics v3 (user #833): the new fields read or not there, the Topics page's tabs, a room's list in its parts.
    func testTopicsAreListedOnTheirPageAndInTheirRoom() throws {
        let followed = { (json: String) in try JSONDecoder().decode(RoomFollowedTopic.self, from: Data(json.utf8)) }
        let old = try followed(#"{"room":"r","roomName":"设计","n":3,"title":"t","replies":4,"last":{"seq":9,"from":"web","at":9,"text":"x"},"unseen":true,"closed":false}"#)
        XCTAssertTrue(old.recent.isEmpty, "a service before 1.5.12: no replies, no task")
        XCTAssertNil(old.status)
        XCTAssertEqual(old.heading, "t")
        let carded = try followed(#"""
        {"room":"r","roomName":"设计","n":3,"title":"t","replies":4,"last":{"seq":9,"from":"web","at":9,"text":"x"},"unseen":true,"closed":false,
         "recent":[{"seq":7,"from":"web","text":"","at":7,"files":2},{"seq":8,"from":"daemon","text":"**好**","at":8}],
         "task":{"n":2,"title":"做","state":"blocked","owner":null}}
        """#)
        XCTAssertEqual(carded.recent.map(\.seq), [7, 8])
        XCTAssertEqual(carded.recent.map(\.line), ["[文件]", "**好**"])   // the service counts a reply's files
        XCTAssertEqual(carded.status, RoomTopicStatus(n: 2, title: "做", state: .blocked))
        XCTAssertEqual(carded.heading, "做")                      // no task numbers (user #837)
        XCTAssertEqual(carded.earlier, 2)
        XCTAssertEqual(try followed(#"{"room":"r","n":1,"last":{"seq":1,"from":"w","at":1},"task":{"n":4,"title":"x","state":"weird"}}"#).status?.state, .todo)
        let titled = try JSONDecoder().decode(RoomTopicInfo.self, from: Data(#"{"replies":1,"last":{"seq":2,"from":"web","at":2},"title":"首页跳转"}"#.utf8))
        XCTAssertEqual(titled.title, "首页跳转")
        XCTAssertNil(try JSONDecoder().decode(RoomTopicInfo.self, from: Data(#"{"replies":1}"#.utf8)).title)

        // The page's tabs: news is unread and going on; all is going on; closed.
        let t = { (n: Int, unseen: Bool, closed: Bool) in RoomFollowedTopic(room: "r", roomName: "设计", n: n, title: "\(n)", unseen: unseen, closed: closed) }
        let page = [t(1, true, false), t(2, false, false), t(3, true, true), t(4, false, true)]
        XCTAssertEqual(page.filter(RoomFollowedFilter.news.passes).map(\.n), [1])
        XCTAssertEqual(page.filter(RoomFollowedFilter.all.passes).map(\.n), [1, 2])
        XCTAssertEqual(page.filter(RoomFollowedFilter.closed.passes).map(\.n), [3, 4])
        XCTAssertEqual(RoomFollowedFilter.allCases.map { $0.count(page) }, [1, 2, 2])
        XCTAssertEqual(page.filter(\.hasNews).count, 1)                     // the entry's count

        // A room's list: titled by task, its first message on the page, the service's title, its number.
        let detail = try JSONDecoder().decode(RoomDetail.self, from: Data(#"""
        {"room":{"id":"r1","name":"登录","topic":"","paused":false,"createdAt":1,"createdBy":"you","lastSeq":30,"readSeq":30},"seats":[],
         "messages":[{"seq":3,"from":"web","text":"根因在**回调**地址\n第二行","at":1000},{"seq":5,"from":"web","text":"T1 的事","at":1100,"task":1}],
         "tasks":[{"n":1,"title":"定接口","state":"done","owner":"daemon","topic":5,"note":"返回 expiresAt"},{"n":2,"title":"模型","state":"doing","owner":"mac-app","topic":20}],
         "topics":{"3":{"replies":5,"last":{"seq":9,"from":"daemon","at":3000},"following":true,"seen":2},
                   "5":{"replies":2,"last":{"seq":8,"from":"you","at":2500},"following":false,"closed":{"at":2600,"by":"you","text":"不改了"}},
                   "11":{"replies":1,"last":{"seq":12,"from":"web","at":4000},"following":false,"title":"老的一条"},
                   "14":{"replies":1,"last":{"seq":15,"from":"web","at":2000},"following":false},
                   "20":{"replies":3,"last":{"seq":21,"from":"mac-app","at":5000},"following":true,"seen":21}}}
        """#.utf8))
        let items = RoomTopicList.items(detail)
        XCTAssertEqual(items.map(\.n), [20, 11, 3, 5, 14])                  // the last answered first
        XCTAssertEqual(items.map(\.title), ["模型", "老的一条", "根因在**回调**地址 第二行", "定接口", "#14"])
        XCTAssertEqual(detail.topicStatus(20), RoomTopicStatus(n: 2, title: "模型", state: .doing, owner: "mac-app"))
        XCTAssertEqual(detail.topicStatus(5), RoomTopicStatus(n: 1, title: "定接口", state: .done, owner: "daemon", note: "返回 expiresAt"))
        XCTAssertNil(detail.topicStatus(3))
        let all = RoomTopicList.sections(items, .all)
        XCTAssertEqual(all.open.map(\.n), [20, 11, 3, 14])
        XCTAssertEqual(all.closed.map(\.n), [5])
        XCTAssertEqual(RoomTopicList.sections(items, .following).open.map(\.n), [20, 3])
        XCTAssertEqual(RoomTopicList.sections(items, .status).open.map(\.n), [20])
        XCTAssertEqual(RoomTopicList.sections(items, .status).closed.map(\.n), [5])
        XCTAssertEqual(RoomTopicListFilter.allCases.map(\.title), ["全部", "我关注的", "有状态", "已结"])
        XCTAssertEqual(RoomTopicList.sections(items, .closed).open.map(\.n), [])
        XCTAssertEqual(RoomTopicList.sections(items, .closed).closed.map(\.n), [5])
        let badge = RoomTopicList.badge(detail)
        XCTAssertEqual(badge.open, 4)
        XCTAssertTrue(badge.news)                                            // #3: followed, another's after what was read
        XCTAssertTrue(try XCTUnwrap(detail.topics[3]).news)
        XCTAssertFalse(try XCTUnwrap(detail.topics[11]).news)               // unread, not followed
    }

    /// No tasks, only topics (user #837): a topic's status is the room's `tasks` item whose topic it is; a topic already
    /// there is given one by its number, no title; a message said in the room about one is tagged with it; the board is
    /// by state.
    func testATopicHasAStatusInPlaceOfATask() async throws {
        let detail = try JSONDecoder().decode(RoomDetail.self, from: Data(#"""
        {"room":{"id":"r1","name":"登录","topic":"","paused":false,"createdAt":1,"createdBy":"you","lastSeq":30,"readSeq":30},"seats":[],
         "messages":[{"seq":10,"from":"daemon","text":"模型要改","at":1000,"task":2},
                     {"seq":11,"from":"web","text":"我先看看","at":1100,"task":2},
                     {"seq":12,"from":"web","text":"话题里说的","at":1200,"task":2,"topic":10},
                     {"seq":13,"from":"web","text":"老任务的事","at":1300,"task":3},
                     {"seq":14,"from":"web","text":"没有的","at":1400,"task":9},
                     {"seq":15,"from":"you","text":"闲聊","at":1500}],
         "tasks":[{"n":2,"title":"Mac 的模型跟着改","state":"doing","owner":"mac-app","topic":10,"updatedAt":5},
                  {"n":3,"title":"一个没有话题的","state":"todo","updatedAt":9},
                  {"n":4,"title":"发一版","state":"todo","updatedAt":7,"topic":20},
                  {"n":5,"title":"iPhone","state":"blocked","owner":"ios","note":"等信任文件夹","topic":21,"updatedAt":6}]}
        """#.utf8))
        // The tag `↗ 标题`: said in the room about one with a status, not its own first message, not in a topic.
        XCTAssertEqual(detail.statusTopic(of: detail.messages[1]).map { [String($0.n), $0.title] }, ["10", "Mac 的模型跟着改"])
        XCTAssertNil(detail.statusTopic(of: detail.messages[0]))     // the topic's own first message
        XCTAssertNil(detail.statusTopic(of: detail.messages[2]))     // said in the topic
        XCTAssertNil(detail.statusTopic(of: detail.messages[3]))     // one with no topic: nothing to open
        XCTAssertNil(detail.statusTopic(of: detail.messages[4]))     // no such status
        XCTAssertNil(detail.statusTopic(of: detail.messages[5]))
        XCTAssertEqual(detail.topicStatus(21)?.note, "等信任文件夹")
        XCTAssertNil(detail.topicStatus(11))                          // a message about a status is not its topic
        // The board: by state, the last changed first; one without a topic stays on it.
        XCTAssertEqual(detail.board(.todo).map(\.n), [3, 4])
        XCTAssertEqual(detail.board(.doing).map(\.n), [2])
        XCTAssertEqual(detail.board(.blocked).map(\.n), [5])
        XCTAssertEqual(RoomTopicStatus(detail.tasks[3]).says, "卡住")

        // Given to a topic already there: its number and whose, no title; taken off by its own number.
        let transport = FakeTransport { req, _ in
            if req.httpMethod == "DELETE" { return (Data(#"{"ok":true}"#.utf8), httpResponse(req.url)) }
            return (Data(#"{"task":{"n":6,"title":"模型要改","state":"todo","topic":10}}"#.utf8), httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let made = try await api.trackTopic(10, in: "r1", owner: "web")
        XCTAssertEqual(made.topic, 10)
        try await api.trackTopic(10, in: "r1")
        try await api.deleteRoomTask(6, in: "r1")
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, ["POST /rooms/r1/tasks", "POST /rooms/r1/tasks", "DELETE /rooms/r1/tasks/6"])
        let body = { (i: Int) in try JSONSerialization.jsonObject(with: transport.requests[i].httpBody ?? Data()) as? [String: Any] ?? [:] }
        XCTAssertEqual(try body(0) as NSDictionary, ["topic": 10, "owner": "web"] as NSDictionary)
        XCTAssertEqual(try body(1) as NSDictionary, ["topic": 10] as NSDictionary)   // no title: the service takes its first message's
    }

    /// Per-channel Reduce Interruptions (`room.quiet`, user #5424): decodes optional `quiet` on both detail and summary
    /// (older daemon / unset -> `nil`), and `PATCH /rooms/:id` encodes explicit `null` for Default while omitting `quiet`
    /// when editing other fields.
    func testChannelQuietModeDecodingAndUpdateEncoding() async throws {
        let listJSON = #"""
        {"rooms":[
          {"id":"r-default","name":"默认","topic":"","paused":false,"createdAt":1,"members":2,"faces":[],"unread":0,"forYou":false},
          {"id":"r-null","name":"空值","topic":"","paused":false,"quiet":null,"createdAt":1,"members":2,"faces":[],"unread":0,"forYou":false},
          {"id":"r-on","name":"安静","topic":"","paused":false,"quiet":true,"createdAt":1,"members":2,"faces":[],"unread":0,"forYou":false},
          {"id":"r-off","name":"正常","topic":"","paused":false,"quiet":false,"createdAt":1,"members":2,"faces":[],"unread":0,"forYou":false}]}
        """#
        let list = try JSONDecoder().decode(RoomList.self, from: Data(listJSON.utf8))
        XCTAssertEqual(list.rooms.map(\.quiet), [nil, nil, true, false])
        XCTAssertEqual(list.rooms.map(\.quietMode), [.inherit, .inherit, .on, .off])

        let detailOn = try JSONDecoder().decode(RoomDetail.self, from: Data(#"""
        {"room":{"id":"r-on","name":"安静","topic":"","paused":false,"quiet":true,"createdAt":1,"createdBy":"you","lastSeq":0,"readSeq":0},"seats":[],"messages":[],"receipts":{}}
        """#.utf8))
        let detailOff = try JSONDecoder().decode(RoomDetail.self, from: Data(#"""
        {"room":{"id":"r-off","name":"正常","topic":"","paused":false,"quiet":false,"createdAt":1,"createdBy":"you","lastSeq":0,"readSeq":0},"seats":[],"messages":[],"receipts":{}}
        """#.utf8))
        let detailDefault = try JSONDecoder().decode(RoomDetail.self, from: Data(Self.room.utf8))
        XCTAssertEqual(detailOn.room.quiet, true)
        XCTAssertEqual(detailOn.room.quietMode, .on)
        XCTAssertEqual(detailOff.room.quiet, false)
        XCTAssertEqual(detailOff.room.quietMode, .off)
        XCTAssertNil(detailDefault.room.quiet)
        XCTAssertEqual(detailDefault.room.quietMode, .inherit)

        XCTAssertEqual(RoomQuietMode.allCases.map(\.label), ["Default", "On", "Off"])
        XCTAssertEqual(RoomQuietMode.allCases.map(\.quiet), [nil, true, false])
        XCTAssertTrue(RoomSettings.channelQuietSays(.inherit, global: true).contains("currently On"))
        XCTAssertTrue(RoomSettings.channelQuietSays(.inherit, global: false).contains("currently Off"))
        XCTAssertTrue(RoomSettings.channelQuietSays(.inherit, global: nil).contains("Settings"))

        let transport = FakeTransport { req, _ in
            return (Data(#"{"room":{"id":"r1","name":"频道","topic":"","paused":false,"createdAt":1,"members":2,"faces":[],"unread":0,"forYou":false}}"#.utf8), httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        func raw(_ i: Int) -> String { String(decoding: transport.requests[i].httpBody ?? Data(), as: UTF8.self) }
        func json(_ i: Int) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[i].httpBody)) as? [String: Any])
        }

        // Default -> explicit JSON `"quiet": null`.
        _ = try await api.updateRoom("r1", quiet: .inherit)
        XCTAssertEqual(raw(0), #"{"quiet":null}"#)
        XCTAssertTrue(try json(0)["quiet"] is NSNull)
        // On / Off -> boolean.
        _ = try await api.updateRoom("r1", quiet: .on)
        XCTAssertEqual(raw(1), #"{"quiet":true}"#)
        _ = try await api.updateRoom("r1", quiet: .off)
        XCTAssertEqual(raw(2), #"{"quiet":false}"#)
        // Editing other fields alone MUST NOT emit `"quiet"`.
        _ = try await api.updateRoom("r1", name: "新名", topic: "新主题")
        let other = try json(3)
        XCTAssertNil(other["quiet"])
        XCTAssertFalse(other.keys.contains("quiet"))
        XCTAssertEqual(other as NSDictionary, ["name": "新名", "topic": "新主题"] as NSDictionary)
        _ = try await api.updateRoom("r1", paused: false)
        XCTAssertFalse(try json(4).keys.contains("quiet"))
        _ = try await api.updateRoom("r1", pinned: true)
        XCTAssertFalse(try json(5).keys.contains("quiet"))
        // Combined edit with reset to Default keeps explicit null alongside other fields.
        _ = try await api.updateRoom("r1", name: "合改", quiet: .inherit)
        let combined = try json(6)
        XCTAssertEqual(combined["name"] as? String, "合改")
        XCTAssertTrue(combined["quiet"] is NSNull)
    }

    /// Cross-node group chat (#6064): `GET /rooms/peers` (with 404 fallback), `POST /rooms/:id/seats` optional `nodeId`
    /// (omitting `canAdd` for remote seats), remote `RoomSeat` classification, and `RoomSessionSearch` on peer terminals.
    func testCrossNodePeersRemoteSeatAndSearch() async throws {
        let peersJSON = """
        {
          "peers": [
            {
              "id": "peer-1",
              "name": "studio-mini",
              "kind": "mac",
              "online": true,
              "terminals": [
                {"id": "rt-1", "name": "build-bot", "harness": "codex", "workdir": "/srv/app", "status": "working", "model": "gpt-6-luna"},
                {"id": "rt-2", "name": "", "harness": "", "workdir": "", "status": "idle", "model": null}
              ]
            },
            {
              "id": "peer-2",
              "name": "linux-box",
              "kind": "linux",
              "online": false,
              "terminals": []
            }
          ]
        }
        """
        let remoteSeatReply = """
        {
          "seat": {
            "handle": "build-bot",
            "kind": "session",
            "terminal": "rt-1",
            "from": "studio-mini",
            "face": {"rows": ["#.#.#"], "color": 1},
            "joinedAt": 1000,
            "addedBy": "you",
            "canAdd": false,
            "byAgent": false,
            "left": null,
            "state": "offline",
            "kit": true,
            "card": {"agent": "codex", "name": "build-bot", "cwd": "/srv/app", "model": "gpt-6-luna", "node": "studio-mini", "sets": true}
          }
        }
        """
        let localSeatReply = """
        {
          "seat": {
            "handle": "local-bot",
            "kind": "session",
            "terminal": "lt-1",
            "from": null,
            "joinedAt": 1000,
            "addedBy": "you",
            "canAdd": true,
            "byAgent": false,
            "left": null,
            "state": "idle",
            "kit": true,
            "card": {"agent": "claude-code", "name": "local-bot", "cwd": "/tmp", "node": null, "sets": true}
          }
        }
        """

        let transport = FakeTransport { req, _ in
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/rooms/peers"):
                return (Data(peersJSON.utf8), httpResponse(req.url))
            case ("POST", "/rooms/r1/seats"):
                let obj = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data())) as? [String: Any] ?? [:]
                let reply = obj["nodeId"] != nil ? remoteSeatReply : localSeatReply
                return (Data(reply.utf8), httpResponse(req.url, status: 201))
            default:
                return (json(["error": "not found"]), httpResponse(req.url, status: 404))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4400, kind: .lan)), transport: transport, token: "tok")

        func lastBody() throws -> [String: Any] {
            let data = try XCTUnwrap(transport.requests.last?.httpBody)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // 1) Decode peers & lenient defaults
        let peers = try await api.roomPeers()
        XCTAssertEqual(peers.count, 2)
        XCTAssertEqual(peers[0].id, "peer-1")
        XCTAssertTrue(peers[0].online)
        XCTAssertEqual(peers[0].terminals.count, 2)
        XCTAssertEqual(peers[0].terminals[0].status, .working)
        XCTAssertEqual(peers[0].terminals[0].model, "gpt-6-luna")
        XCTAssertEqual(peers[0].terminals[1].name, "rt-2")
        XCTAssertEqual(peers[0].terminals[1].harness, "claude-code")
        XCTAssertFalse(peers[1].online)
        XCTAssertTrue(peers[1].terminals.isEmpty)

        // 2) Search over peer terminals
        XCTAssertEqual(RoomSessionSearch.filter(peers[0].terminals, query: "luna").map(\.id), ["rt-1"])
        XCTAssertEqual(RoomSessionSearch.filter(peers[0].terminals, query: "srv/app").map(\.id), ["rt-1"])
        XCTAssertEqual(RoomSessionSearch.filter(peers[0].terminals, query: "").count, 2)

        // 3) Remote seat POST omits `canAdd` even if passed, and decodes remote properties cleanly
        let remoteSeat = try await api.seat("rt-1", in: "r1", nodeId: "peer-1", canAdd: true)
        let remoteReq = try lastBody()
        XCTAssertEqual(remoteReq["terminal"] as? String, "rt-1")
        XCTAssertEqual(remoteReq["nodeId"] as? String, "peer-1")
        XCTAssertNil(remoteReq["canAdd"])
        XCTAssertTrue(remoteSeat.isRemote)
        XCTAssertFalse(remoteSeat.carried)
        XCTAssertEqual(remoteSeat.remoteNodeName, "studio-mini")
        XCTAssertEqual(remoteSeat.state, .offline)
        XCTAssertFalse(remoteSeat.canSetAdmin)
        XCTAssertFalse(remoteSeat.canSwitchModelLive)

        // 4) Local seat POST keeps `canAdd` and omits `nodeId`
        let localSeat = try await api.seat("lt-1", in: "r1", canAdd: true)
        let localReq = try lastBody()
        XCTAssertEqual(localReq["terminal"] as? String, "lt-1")
        XCTAssertNil(localReq["nodeId"])
        XCTAssertEqual(localReq["canAdd"] as? Bool, true)
        XCTAssertFalse(localSeat.isRemote)
        XCTAssertNil(localSeat.remoteNodeName)
        XCTAssertTrue(localSeat.canSetAdmin)
        XCTAssertTrue(localSeat.canSwitchModelLive)

        // 5) Carried seat (`from != nil`, `terminal == nil`) stays distinct from live remote seat
        let carried = RoomSeat(handle: "moved", terminal: nil, from: "old-mac")
        XCTAssertTrue(carried.carried)
        XCTAssertFalse(carried.isRemote)
        XCTAssertNil(carried.remoteNodeName)

        // 6) Older daemon 404 returns [] silently for GET /rooms/peers, while POST /rooms/:id/seats 404 surfaces error without retrying (#6152)
        let oldTransport = FakeTransport { req, _ in (json(["error": "not found"]), httpResponse(req.url, status: 404)) }
        let oldApi = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4400, kind: .lan)), transport: oldTransport, token: "tok")
        let emptyPeers = try await oldApi.roomPeers()
        XCTAssertTrue(emptyPeers.isEmpty)

        let beforeCount = oldTransport.requests.count
        do {
            _ = try await oldApi.seat("rt-gone", in: "r1", nodeId: "peer-1")
            XCTFail("POST /rooms/:id/seats 404 must surface error, never silently retry without nodeId")
        } catch APIError.http(let status, _) {
            XCTAssertEqual(status, 404)
        }
        XCTAssertEqual(oldTransport.requests.count, beforeCount + 1)

        // 7) Nullable peer.kind, online peer with 0 terminals, and remote seat with card: null (#6152, #6564)
        let nullKindJSON = """
        {"peers":[
          {"id":"p-null","name":"empty-node","kind":null,"online":true,"terminals":[]},
          {"id":"p-run","name":"linux-box","kind":null,"online":true,"terminals":[
            {"id":"t-1","name":"api","harness":"codex","workdir":"/srv/api","status":"waiting","model":null}
          ]}
        ]}
        """
        let nullKindList = try JSONDecoder().decode(RoomPeerList.self, from: Data(nullKindJSON.utf8))
        XCTAssertEqual(nullKindList.peers.count, 2)
        XCTAssertEqual(nullKindList.peers[0].kind, "mac")
        XCTAssertTrue(nullKindList.peers[0].online)
        XCTAssertTrue(nullKindList.peers[0].terminals.isEmpty)
        XCTAssertEqual(nullKindList.peers[1].terminals.count, 1)
        XCTAssertEqual(nullKindList.peers[1].terminals[0].status, .waiting)
        XCTAssertNil(nullKindList.peers[1].terminals[0].model)

        // 8) 403 returns [] silently while transient 503/timeout surface errors for Retry; cancellations stay quiet (#6564)
        let forbiddenApi = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4400, kind: .lan)),
                                          transport: FakeTransport { req, _ in (json(["error": "forbidden"]), httpResponse(req.url, status: 403)) },
                                          token: "tok")
        let forbiddenPeers = try await forbiddenApi.roomPeers()
        XCTAssertTrue(forbiddenPeers.isEmpty)

        let flakyApi = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4400, kind: .lan)),
                                      transport: FakeTransport { req, _ in (json(["error": "upstream timeout"]), httpResponse(req.url, status: 503)) },
                                      token: "tok")
        do {
            _ = try await flakyApi.roomPeers()
            XCTFail("503 on GET /rooms/peers must surface an error rather than silently returning []")
        } catch {
            if case .failed(let message) = RoomPeersOutcome.from(.failure(error)) {
                XCTAssertEqual(message, "upstream timeout")
            } else {
                XCTFail("Expected .failed outcome for 503")
            }
        }
        if case .failed(let timeoutMsg) = RoomPeersOutcome.from(.failure(APIError.transport("The request timed out."))) {
            XCTAssertTrue(timeoutMsg.contains("timed out"))
        } else {
            XCTFail("Expected .failed outcome for transport timeout")
        }
        XCTAssertEqual(RoomPeersOutcome.from(.failure(CancellationError())), .cancelled)
        XCTAssertEqual(RoomPeersOutcome.from(.failure(URLError(.cancelled))), .cancelled)
        XCTAssertEqual(RoomPeersOutcome.from(.success(nullKindList.peers)), .loaded(nullKindList.peers))

        let cardlessJSON = #"{"handle":"headless","kind":"session","terminal":"rt-9","from":"empty-node","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"offline","card":null}"#
        let cardless = try JSONDecoder().decode(RoomSeat.self, from: Data(cardlessJSON.utf8))
        XCTAssertTrue(cardless.isRemote)
        XCTAssertNil(cardless.card)
        XCTAssertEqual(cardless.remoteNodeName, "empty-node")
        XCTAssertEqual(cardless.state, .offline)
        XCTAssertFalse(cardless.canSetAdmin)
    }

    /// `#6229`: decodes `RoomSeat.nodeId` & `RoomAttentionItem.nodeId`, allows remote attention items on ID collision,
    /// lifts remote model/effort live switching gate while keeping Admin disabled, and verifies remote model/effort proxy routes.
    func testRemoteSeatNodeIdAttentionAndModelEffortProxy() async throws {
        // 1) RoomSeat.nodeId & lifted canSwitchModelLive (while offline/exited stay false and canSetAdmin stays false)
        let idleRemoteJSON = """
        {"handle":"rem","kind":"session","terminal":"rt-1","from":"studio-mini","nodeId":"peer-1","joinedAt":1,"addedBy":"you",
         "canAdd":false,"byAgent":false,"left":null,"state":"idle",
         "card":{"agent":"codex","name":"rem","cwd":"/srv/app","model":"gpt-6-luna","effort":"high","profileId":"default","sets":true,"node":"studio-mini"}}
        """
        let idleRemote = try JSONDecoder().decode(RoomSeat.self, from: Data(idleRemoteJSON.utf8))
        XCTAssertTrue(idleRemote.isRemote)
        XCTAssertEqual(idleRemote.nodeId, "peer-1")
        XCTAssertEqual(idleRemote.remoteNodeName, "studio-mini")
        XCTAssertFalse(idleRemote.canSetAdmin)
        XCTAssertTrue(idleRemote.canSwitchModelLive)
        XCTAssertTrue(idleRemote.canPickModelNow)
        XCTAssertTrue(idleRemote.canPickEffortNow)

        // 2) RoomAttentionItem.nodeId & pushedByLocalMac never drops remote items even when terminal ID collides
        let attentionJSON = """
        {"items":[
          {"room":"r1","roomName":"Dev","kind":"permission","handle":"rem","terminal":"t-shared","nodeId":"peer-1","text":"","at":1000},
          {"room":"r1","roomName":"Dev","kind":"asks","handle":"loc","terminal":"t-shared","text":"Choose","at":1000},
          {"room":"r1","roomName":"Dev","kind":"question","handle":"rem","seq":5,"text":"Hi","at":1000}
        ]}
        """
        let attention = try JSONDecoder().decode(RoomAttention.self, from: Data(attentionJSON.utf8))
        XCTAssertEqual(attention.items.count, 3)
        XCTAssertEqual(attention.items[0].nodeId, "peer-1")
        XCTAssertNil(attention.items[1].nodeId)
        XCTAssertFalse(attention.items[0].pushedByLocalMac(localTerminalIds: ["t-shared"]), "remote item must not be dropped as pushed by local Mac")
        XCTAssertTrue(attention.items[1].pushedByLocalMac(localTerminalIds: ["t-shared"]), "local terminal item is pushed by local Mac")
        XCTAssertTrue(attention.items[2].pushedByLocalMac(localTerminalIds: []))

        // 3) GET /rooms/:id/seats/:handle/models, POST .../model, POST .../effort
        let transport = FakeTransport { req, _ in
            let method = req.httpMethod ?? ""
            let path = req.url?.path ?? ""
            if method == "GET", path == "/rooms/r1/seats/rem/models" {
                return (json([
                    "terminal": ["id": "rt-1", "harness": "codex", "cwd": "/srv/app", "mode": "auto", "name": "rem",
                                 "customName": false, "status": "idle", "cols": 80, "rows": 24, "createdAt": 1,
                                 "lastOutputAt": 2, "model": "gpt-6-luna", "effort": "high", "sets": true, "forked": false, "permissions": []],
                    "models": ["codex": [["id": "gpt-6-luna", "name": "GPT-6 Luna", "efforts": ["low", "medium", "high", "xhigh"]]]],
                    "defaults": ["codex": "gpt-6-luna"],
                    "efforts": ["codex": ["low", "medium", "high", "xhigh"]],
                    "effortDefaults": ["codex": "high"],
                    "daybreak": [:],
                    "profileModels": [:],
                ]), httpResponse(req.url))
            }
            if method == "POST", path == "/rooms/r1/seats/rem/model" || path == "/rooms/r1/seats/rem/effort" {
                return (json(["ok": true]), httpResponse(req.url))
            }
            return (json(["error": "unexpected \(method) \(path)"]), httpResponse(req.url, status: 500))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4400, kind: .lan)), transport: transport, token: "tok")

        let catalog = try await api.remoteSeatModels("rem", in: "r1")
        XCTAssertEqual(catalog.terminal?.id, "rt-1")
        XCTAssertEqual(catalog.terminalList.offeredModels(for: "codex").map(\.id), ["gpt-6-luna"])
        XCTAssertEqual(EffortDisplay.levels(catalog.terminalList, harness: "codex", current: "gpt-6-luna"), ["low", "medium", "high", "xhigh"])

        try await api.setRemoteSeatModel("rem", in: "r1", model: "gpt-6-luna")
        let modelBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests.last?.httpBody)) as? NSDictionary)
        XCTAssertEqual(transport.requests.last?.url?.path, "/rooms/r1/seats/rem/model")
        XCTAssertEqual(modelBody, ["model": "gpt-6-luna"])

        try await api.setRemoteSeatEffort("rem", in: "r1", effort: "xhigh")
        let effortBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests.last?.httpBody)) as? NSDictionary)
        XCTAssertEqual(transport.requests.last?.url?.path, "/rooms/r1/seats/rem/effort")
        XCTAssertEqual(effortBody, ["effort": "xhigh"])
    }
}

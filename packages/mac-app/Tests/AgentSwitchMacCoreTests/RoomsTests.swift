import XCTest
@testable import AgentSwitchMacCore

/// Chat Room as the Mac reads it (docs/chatroom-v0.md; the service's `api/rooms.ts`): the shapes, a state's word and
/// tone, a receipt's line, the rows of a timeline, the `@names` of a text, and the calls.
final class RoomsTests: XCTestCase {
    private let roomJSON = """
    {"room":{"id":"ab12cd34ef","name":"登录","topic":"先定接口","paused":false,"createdAt":1000,"createdBy":"you","lastSeq":4,"readSeq":2},
     "seats":[
      {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":1000,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
      {"handle":"daemon","kind":"session","terminal":"t1","face":{"rows":["#.#.#",".###.","##.##",".###.","#.#.#"],"color":13},"joinedAt":1001.5,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"busy",
       "card":{"agent":"claude-code","name":"daemon","cwd":"/w/daemon","model":"fable","profile":"Work","color":"mint","mode":"default","node":null}},
      {"handle":"gate","kind":"session","terminal":"t2","face":{"rows":["#####"],"color":2},"joinedAt":1002,"addedBy":"daemon","canAdd":false,"byAgent":true,"left":null,"state":"reconnecting","card":null},
      {"handle":"web","kind":"session","terminal":"t3","face":null,"joinedAt":1003,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"signed_out","card":null},
      {"handle":"old","kind":"session","terminal":"t4","face":null,"joinedAt":1004,"addedBy":"you","canAdd":false,"byAgent":false,"left":2000,"state":"some_new_state","card":null}],
     "messages":[
      {"seq":1,"from":"you","to":["daemon"],"text":"@daemon 接口改完了吗","at":86400000},
      {"seq":2,"from":"daemon","to":["gate","web"],"text":"@gate @web 改完了","at":86460000},
      {"seq":3,"from":"daemon","to":[],"text":"测试也补了","at":86470000},
      {"seq":4,"from":"gate","to":["you"],"replyTo":2,"text":"@you 收到","at":172900000}],
     "receipts":{"2":{"web":"ended","gate":"queued"},"1":{"daemon":"delivered"},"9":{"x":"what"}}}
    """

    private func room() throws -> Room { try JSONDecoder().decode(Room.self, from: Data(roomJSON.utf8)) }

    func testARoomIsReadAsTheServiceWritesIt() throws {
        let room = try room()
        XCTAssertEqual(room.room.name, "登录")
        XCTAssertEqual(room.seats.map(\.handle), ["you", "daemon", "gate", "web", "old"])
        XCTAssertTrue(room.seats[0].isUser)
        XCTAssertNil(room.seats[0].state)
        XCTAssertEqual(room.sessions.map(\.handle), ["daemon", "gate", "web"], "the user and a seat that left are not sessions here")
        let daemon = try XCTUnwrap(room.seat("daemon"))
        XCTAssertEqual(daemon.state, .busy)
        XCTAssertEqual(daemon.joinedAt, 1002, "a time with a fraction is a whole number")
        XCTAssertEqual(daemon.card?.profileColor, .mint)
        XCTAssertEqual(daemon.face?.colorIndex, 3)
        XCTAssertEqual(daemon.face?.cells.count, 16)
        XCTAssertEqual(room.seat("gate")?.face?.cells.count, 0, "a face that is not five by five draws nothing")
        XCTAssertTrue(room.seat("gate")?.byAgent == true)
        XCTAssertEqual(room.seat("web")?.state, .signedOut)
        XCTAssertEqual(room.seat("old")?.state, .error, "a state this app does not know")
        XCTAssertEqual(room.messages[3].replyTo, 2)
        XCTAssertEqual(RoomFace.dark.count, 10)
        XCTAssertEqual(RoomFace.light.count, 10)
    }

    /// Topics (user #568), a message relayed from a terminal (#586) and the user's own name (#591), as the service writes them.
    func testAChainOfAnswersIsCountedUnderTheFirstOnly() throws {
        // #1 answered at once by #2 and #3; #4 answered by #5 at once and by #7 further down; #8 answers #5, #9 answers
        // #8 (user #1493: b answers a, c answers b — all a's); #10 is said in #4's topic answering #9.
        let m = { (seq: Int, reply: Int?, topic: Int?) in "{\"seq\":\(seq),\"from\":\"web\",\"to\":[],\"text\":\"t\",\"at\":\(seq * 1000)\(reply.map { ",\"replyTo\":\($0)" } ?? "")\(topic.map { ",\"topic\":\($0)" } ?? "")}" }
        let messages = [m(1, nil, nil), m(2, 1, nil), m(3, 1, nil), m(4, nil, nil), m(5, 4, nil), m(6, nil, nil), m(7, 4, nil),
                        m(8, 5, nil), m(9, 8, nil), m(10, 9, 4)].joined(separator: ",")
        let json = """
        {"room":{"id":"r","name":"r","topic":"","paused":false,"lastSeq":10,"readSeq":10},"seats":[],"messages":[\(messages)]}
        """
        let room = try JSONDecoder().decode(Room.self, from: Data(json.utf8))
        let rows = RoomRow.rows(room)
        // Not counted when all of the chain stands right under it (#669, kept: lead #1498); #4's goes further down.
        XCTAssertEqual(rows.map(\.answers), [0, 0, 0, 5, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(rows.map(\.answersInRoom), [2, 0, 0, 4, 0, 0, 0, 0, 0, 0], "a topic's count has them all but the one said in it")
        XCTAssertEqual(room.answerRoots(), [2: 1, 3: 1, 5: 4, 7: 4, 8: 4, 9: 4, 10: 4])
        for seq in [5, 8, 9, 10] { XCTAssertEqual(room.threadRoot(of: seq), 4, "#\(seq) opens #4's panel") }
    }

    func testTheServiceSaysWhichChainAnAnswerIsIn() throws {
        // lead #1496: `thread` is the message the chain begins with — taken as given, even when the one answered is not loaded.
        let json = """
        {"room":{"id":"r","name":"r","topic":"","paused":false,"lastSeq":9,"readSeq":9},"seats":[],"messages":[
        {"seq":3,"from":"web","to":[],"text":"a","at":3000},{"seq":4,"from":"web","to":[],"text":"x","at":4000},
        {"seq":7,"from":"web","to":[],"text":"c","at":7000,"replyTo":5,"thread":3},
        {"seq":8,"from":"web","to":[],"text":"d","at":8000,"thread":3},
        {"seq":9,"from":"web","to":[],"text":"e","at":9000,"replyTo":4,"thread":9}]}
        """
        let room = try JSONDecoder().decode(Room.self, from: Data(json.utf8))
        XCTAssertEqual(room.messages.map(\.thread), [nil, nil, 3, 3, nil], "a thread of itself is none")
        XCTAssertEqual(room.answerRoots(), [7: 3, 8: 3, 9: 4])
        XCTAssertEqual(room.threadRoot(of: 7), 3)
        XCTAssertEqual(RoomRow.rows(room).map(\.answers), [2, 1, 0, 0, 0])
        XCTAssertEqual(RoomThread.keep(room.messages, of: 3).map(\.seq), [3, 7, 8])
    }

    func testAChainIsOpenedWholeEvenFromOneATopicHangsFrom() throws {
        // lead #1504: the service opens the conversation a message is in (`threadOf`: topic ?? thread ?? itself) and gives
        // what is said in topics hanging from its messages. #2 answers #1 and has a topic of its own (#4 said in it).
        func room(thread: Bool) throws -> Room {
            let t = thread ? ",\"thread\":1" : ""
            return try JSONDecoder().decode(Room.self, from: Data("""
            {"room":{"id":"r","name":"r","topic":"","paused":false,"lastSeq":4,"readSeq":4},"seats":[],
             "topics":{"2":{"replies":1}},
             "messages":[{"seq":1,"from":"you","to":[],"text":"a","at":1},{"seq":2,"from":"web","to":[],"text":"b","at":2,"replyTo":1\(t)},
              {"seq":3,"from":"web","to":[],"text":"c","at":3,"replyTo":2\(t)},{"seq":4,"from":"web","to":[],"text":"d","at":4,"topic":2}]}
            """.utf8))
        }
        let now = try room(thread: true)
        XCTAssertNotNil(now.topics[2])
        XCTAssertEqual([1, 2, 3, 4].map(now.threadRoot(of:)), [1, 1, 1, 2], "#4 is #2's topic's; #2's topic is #1's conversation")
        XCTAssertEqual(RoomThread.keep(now.messages, of: 1).map(\.seq), [1, 2, 3, 4])
        // review #1812, lead #1832: #2 with a task of its own (an older version's) is a topic of its own, as the
        // service's `topicKey` has it; #3 is still in #1's chain.
        let own = try JSONDecoder().decode(Room.self, from: Data("""
            {"room":{"id":"r","name":"r","topic":"","paused":false,"lastSeq":4,"readSeq":4},"seats":[],"topics":{"2":{"replies":1}},
             "tasks":[{"n":1,"title":"t","state":"doing","by":"web","updatedAt":1,"after":[],"topic":2}],
             "messages":[{"seq":1,"from":"you","to":[],"text":"a","at":1},{"seq":2,"from":"web","to":[],"text":"b","at":2,"replyTo":1,"thread":1},
              {"seq":3,"from":"web","to":[],"text":"c","at":3,"replyTo":2,"thread":1},{"seq":4,"from":"web","to":[],"text":"d","at":4,"topic":2}]}
            """.utf8))
        XCTAssertEqual(own.tasks.map(\.topic), [2])
        XCTAssertEqual([1, 2, 3, 4].map(own.threadRoot(of:)), [1, 2, 1, 2])
        // review #1863: #2 open, its status taken away, the last message the same: read again.
        let first = RoomThread.owned(own, heads: [2], before: nil)
        XCTAssertEqual(first.owned, [2])
        XCTAssertFalse(first.moved)
        // Another topic's status does not count.
        XCTAssertFalse(RoomThread.owned(own, heads: [2], before: [2, 9]).moved)
        let gone = RoomThread.owned(now, heads: [2], before: first.owned)
        XCTAssertEqual(now.room.lastSeq, own.room.lastSeq)
        XCTAssertEqual(gone.owned, [])
        XCTAssertTrue(gone.moved)
        XCTAssertFalse(RoomThread.owned(now, heads: [2], before: gone.owned).moved)
        // The page says its first: as it is; one that does not (an older service), its own as before.
        let said = try RoomTopicPage.read(Data(#"{"root":2,"messages":[{"seq":2,"from":"web","to":[],"text":"b","at":2,"replyTo":1,"thread":1},{"seq":4,"from":"web","to":[],"text":"d","at":4,"topic":2}],"more":{"before":false,"after":true}}"#.utf8), of: 4, head: nil)
        XCTAssertEqual([said.root, said.messages.map(\.seq).count, said.later ? 1 : 0], [2, 2, 1])
        let old = try RoomTopicPage.read(Data(#"{"messages":[{"seq":1,"from":"you","to":[],"text":"a","at":1},{"seq":9,"from":"web","to":[],"text":"z","at":9}]}"#.utf8), of: 1, head: nil)
        XCTAssertEqual([old.root, old.later ? 1 : 0], [nil, 0])
        XCTAssertEqual(old.messages.map(\.seq), [1])
        // An older service, no `thread`: a topic hanging from #2 is #2's, as before.
        let before = try room(thread: false)
        XCTAssertEqual([1, 2, 3].map(before.threadRoot(of:)), [1, 2, 2])
    }

    func testTheChainsOfAnswersAreListedApartFromTheTopics() throws {
        // lead #1514: `threads` beside `topics`, the same fields; one a topic hangs from is that topic.
        let json = """
        {"room":{"id":"r","name":"r","topic":"","paused":false,"lastSeq":9,"readSeq":9},"seats":[],"messages":[],
         "topics":{"2":{"replies":1,"people":["web"]}},
         "threads":{"1":{"kind":"thread","replies":2,"last":{"seq":4,"from":"web","at":4000},"people":["you","daemon","web"],"title":"今晚能发吗？","recent":[{"seq":4,"from":"web","text":"可以","at":4000}]},
                    "2":{"kind":"thread","replies":5},"x":{"replies":1}}}
        """
        let room = try JSONDecoder().decode(Room.self, from: Data(json.utf8))
        XCTAssertEqual(Array(room.topics.keys), [2])
        XCTAssertEqual(Array(room.threads.keys), [1])
        XCTAssertEqual(room.threads[1]?.replies, 2)
        XCTAssertEqual(room.threads[1]?.last, .init(seq: 4, from: "web", at: 4000))
        XCTAssertEqual(room.threads[1]?.people, ["you", "daemon", "web"])
        XCTAssertEqual(room.threads[1]?.title, "今晚能发吗？")
        XCTAssertEqual(room.threads[1]?.recent.map(\.text), ["可以"])
        XCTAssertEqual(room.threads[1]?.saysFollowing, false, "5022bfeb gives no `following`")
        let said = try JSONDecoder().decode(RoomTopicInfo.self, from: Data(#"{"kind":"thread","replies":1,"following":false}"#.utf8))
        XCTAssertEqual([said.saysFollowing, said.following], [true, false], "45c5c9ae says it (lead #1523)")
        let before = try JSONDecoder().decode(Room.self, from: Data("""
        {"room":{"id":"r","name":"r","topic":"","paused":false,"lastSeq":0,"readSeq":0},"seats":[],"messages":[]}
        """.utf8))
        XCTAssertEqual(before.threads, [:], "a service before it: none")
    }

    func testAMessageNamedByNumberIsFound() {
        // lead #1582: `#n` standing alone — not after a letter, digit, /, _ or &, not followed by a letter or digit.
        func ns(_ s: String) -> [Int] { RoomText.numbers(s).map(\.n) }
        XCTAssertEqual(ns("见 #1572 和 #1573。"), [1572, 1573])
        XCTAssertEqual(ns("#12"), [12])
        XCTAssertEqual(ns("（#12）、#7，#8:"), [12, 7, 8])
        XCTAssertEqual(ns("C#2 issue#5 http://x.y/a/#123 &#123; a_#9 9#9"), [])
        XCTAssertEqual(ns("#12a #0 #"), [])
        XCTAssertEqual(ns("见#1572的，回#3了"), [1572, 3], "Chinese right against it is the words around it")
        XCTAssertEqual(ns("##12"), [12])
        XCTAssertEqual(ns("#123456789 #1234567890 #012 #0"), [123456789], "9 digits at most, none leading 0 (lead #1586)")
        XCTAssertEqual(ns("[Image #1] 见 #2，[Image #3 不算括号，Image #4]，[image #5]"), [2, 3, 4, 5], "only `[Image #n]` is a picture's place (lead #1707)")
        XCTAssertEqual(ns("[Image #1][Image #22]"), [])
        XCTAssertEqual(ns("[File #1] 见 #2，[File #3 不闭合，[file #5]"), [2, 3, 5], "`[File #n]` is a file's place too (lead #3223)")
        XCTAssertEqual(ns("[Image #1][File #2] [File #33]"), [])
        XCTAssertEqual(ns("[File notes.md #2] [File 周报 v2.pdf #3]"), [], "the second file of one name (RoomAttachTokens, ios #3225)")
        XCTAssertEqual(ns("[file #6] [Files #7] [File a #8 没闭合 [File a\n#9] [File a] #10] [File [b #11]"), [6, 7, 8, 9, 10, 11],
                       "the nearest `[` on its line starts `[File `, no `]` between (lead #3228)")
        // A long line is gone through once: the look back for `[File ` stops at a `]` or a line's end (review #3235,
        // lead #3237). No clock here (CI's Swift is older and slower); a look back to the line's start would walk
        // about 4000 × 8000 characters.
        XCTAssertEqual(ns(String(repeating: "#1] ", count: 4000)).count, 4000)
        XCTAssertEqual(ns(String(repeating: "[File a #1] ", count: 4000)), [])
        XCTAssertEqual(ns("[File " + String(repeating: "字", count: 20000) + " #1] #2"), [2])
        XCTAssertEqual(ns("[Pasted text #1 +12 lines] [Pasted text #2 +1 lines]"), [], "a pasted text's place (lead #1720)")
        XCTAssertEqual(ns("[Pasted text #3] [Pasted text #4 +x lines] Pasted text #5 +2 lines]"), [3, 4, 5])
        let found = RoomText.numbers("回 #3")
        XCTAssertEqual(found.map(\.range), [2..<4])
    }

    func testAChainLeadingUpIsKeptInThePanel() throws {
        let m = { (seq: Int, reply: Int?, topic: Int?) in try JSONDecoder().decode(RoomMessage.self, from: Data("{\"seq\":\(seq),\"from\":\"web\",\"to\":[],\"text\":\"t\",\"at\":\(seq)\(reply.map { ",\"replyTo\":\($0)" } ?? "")\(topic.map { ",\"topic\":\($0)" } ?? "")}".utf8)) }
        // An older service's whole page: #1 the topic, #2 answers it, #3 answers #2, #4 is said in it, #5 answers #4;
        // #6 stands alone, #7 answers #6, #8 answers one not on the page, #9 answers itself.
        let page = try [m(1, nil, nil), m(2, 1, nil), m(3, 2, nil), m(4, nil, 1), m(5, 4, nil), m(6, nil, nil), m(7, 6, nil), m(8, 99, nil), m(9, 9, nil)]
        XCTAssertEqual(RoomThread.keep(page, of: 1).map(\.seq), [1, 2, 3, 4, 5])
        XCTAssertEqual(RoomThread.keep(page, of: 6).map(\.seq), [6, 7])
        XCTAssertEqual(RoomThread.keep(page, of: 9).map(\.seq), [9])
    }

    func testAChainOpenedFromOneOfItsAnswersKeepsWhatIsSaidAtItsFirst() throws {
        // lead #1681: an old topic on #2 (it answers #1), opened from #2; the service gives #1's conversation, its first
        // first — #5 said in #1's topic, #6 answering #5 are kept too, not only what leads up to #2.
        let json = """
        [{"seq":1,"from":"you","to":[],"text":"a","at":1},{"seq":2,"from":"web","to":[],"text":"b","at":2,"replyTo":1,"thread":1},
         {"seq":3,"from":"web","to":[],"text":"c","at":3,"topic":2},{"seq":4,"from":"web","to":[],"text":"d","at":4,"replyTo":2,"thread":1},
         {"seq":5,"from":"you","to":[],"text":"e","at":5,"topic":1},{"seq":6,"from":"web","to":[],"text":"f","at":6,"replyTo":5,"topic":1}]
        """
        let page = try JSONDecoder().decode([RoomMessage].self, from: Data(json.utf8))
        XCTAssertEqual(RoomThread.keep(page, of: 2).map(\.seq), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(RoomThread.keep(page, of: 1).map(\.seq), [1, 2, 3, 4, 5, 6])
        // An older service's page that merely begins somewhere: #3 stands apart from #1, its first is no root of it.
        let older = try JSONDecoder().decode([RoomMessage].self, from: Data("""
        [{"seq":1,"from":"you","to":[],"text":"a","at":1},{"seq":2,"from":"web","to":[],"text":"b","at":2,"replyTo":1},
         {"seq":3,"from":"web","to":[],"text":"c","at":3},{"seq":4,"from":"web","to":[],"text":"d","at":4,"replyTo":3}]
        """.utf8))
        XCTAssertEqual(RoomThread.keep(older, of: 3).map(\.seq), [3, 4])
        XCTAssertEqual(RoomThread.keep(older, of: 2).map(\.seq), [2], "no `thread`: #2 is no answer of a chain it knows")
        // What is written of it goes to its first (review #1687).
        XCTAssertEqual([RoomThread.head(page, of: 2), RoomThread.head(page, of: 1), RoomThread.head(older, of: 2)], [1, 1, 2])
        // Opened from one said in #1's topic, asked by it (review #1716): #1 is its first too.
        XCTAssertEqual(RoomThread.head(page, of: 5), 1)
        XCTAssertEqual(RoomThread.keep(page, of: 5).map(\.seq), [1, 2, 3, 4, 5, 6])
        // A long one's last page, asked by its first (review #1703): #2 opened is not on it; its first, known before, is.
        let last = Array(page.dropFirst(4))
        XCTAssertEqual(RoomThread.keep(last, of: 2).map(\.seq), [], "not known: nothing on it leads to #2")
        XCTAssertEqual(RoomThread.keep(last, of: 2, head: 1).map(\.seq), [5, 6])
    }

    /// Audit #1069: the user's name is each node's own — two nodes read in turn say their own, and a node let go
    /// leaves nothing behind.
    func testTheUsersNameIsEachNodesOwn() throws {
        func room(_ name: String?) throws -> Room {
            let named = name.map { "\"\($0)\"" } ?? "null"
            return try JSONDecoder().decode(Room.self, from: Data("""
            {"room":{"id":"r","name":"r","topic":"","paused":false,"lastSeq":0,"readSeq":0},
             "seats":[{"handle":"you","kind":"user","joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"name":\(named)}],"messages":[]}
            """.utf8))
        }
        var mac = Room.You(), studio = Room.You()
        XCTAssertEqual(mac.word, "You")
        mac.read(try room("Ada"), fresh: true)
        studio.read(try room("Bo"), fresh: true)
        mac.read(try room("Ada"), fresh: true)
        XCTAssertEqual(mac.word, "Ada")
        XCTAssertEqual(studio.word, "Bo")
        studio.read(nil, fresh: true)
        XCTAssertEqual(studio.word, "Bo", "no room read: the name stays")
        studio.read(try room(nil), fresh: true)
        XCTAssertEqual(studio.word, "You", "the node says no name")
        studio.read(try room("Bo"), fresh: false)
        XCTAssertEqual(studio.word, "You", "no name said outright is known: an older kept room does not bring one back")
        mac.forget()
        XCTAssertEqual(mac.word, "You", "another node next: nothing of this one's")

        // Review #1197: renamed in room 1, then room 2 shown from what was kept before — the new name stays.
        var you = Room.You()
        you.read(try room("Old"), fresh: false)
        XCTAssertEqual(you.word, "Old", "nothing known yet: a kept room says it")
        you.read(try room("New"), fresh: true)
        you.read(try room("Old"), fresh: false)
        XCTAssertEqual(you.word, "New")
        you.forget()
        you.read(try room("Old"), fresh: false)
        XCTAssertEqual(you.word, "Old", "a node taken up afresh: its kept room may say it again")
        XCTAssertEqual(Room.youWord("  "), "You")
        XCTAssertEqual(Room.word("you", you: "Ada"), "Ada")
        XCTAssertEqual(Room.word("web", you: "Ada"), "@web")
        XCTAssertEqual(Room.word("web", you: "Ada", at: false), "web")
    }

    /// Review #1197, #1211: the slower of two asks for one room does not undo the newer; a node let go — even come back
    /// to — takes nothing asked before; rooms and the list are each their own.
    func testAnAnswerOvertakenOrFromANodeLeftIsLetGo() {
        var asks = Room.Asks()
        let old = asks.ask(), new = asks.ask()
        XCTAssertTrue(asks.take(new, for: "r1"))
        XCTAssertFalse(asks.take(old, for: "r1"), "old/v1 after new/v2: let go")
        XCTAssertFalse(asks.current(old, for: "r1"), "nor its failure told")
        XCTAssertTrue(asks.current(new, for: "r1"), "what follows the newer answer goes on")
        XCTAssertTrue(asks.take(old, for: "r2"), "another room's answer is its own")
        let list = asks.ask()
        XCTAssertTrue(asks.take(list, for: ""))

        let slow = asks.ask()
        asks.forget()  // node A → B (→ A)
        XCTAssertFalse(asks.take(slow, for: "r1"))
        XCTAssertFalse(asks.current(slow, for: ""))
        let fresh = asks.ask()
        XCTAssertTrue(asks.take(fresh, for: "r1"), "the node's own asks after: taken")
    }

    func testTopicsRelayedAndTheUsersNameAreRead() throws {
        let json = """
        {"room":{"id":"r","name":"r","topic":"","paused":false,"lastSeq":5,"readSeq":5},
         "seats":[{"handle":"you","kind":"user","joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"name":"Ada"},
                  {"handle":"web","kind":"session","joinedAt":0,"addedBy":"you","canAdd":false,"byAgent":false,"name":null}],
         "messages":[{"seq":1,"from":"you","to":["web"],"text":"登录","at":1000},
                     {"seq":3,"from":"web","to":["you"],"text":"好了","at":5000,"topic":1,"alsoRoom":true,"relayed":true},
                     {"seq":4,"from":"you","to":[],"text":"另一件事","at":4000}],
         "topics":{"1":{"replies":2,"last":{"seq":3,"from":"web","at":5000},"people":["you","web"],"followers":["you"],"seen":2},
                   "x":{"replies":1}}}
        """
        let room = try JSONDecoder().decode(Room.self, from: Data(json.utf8))
        XCTAssertEqual(room.seat("you")?.name, "Ada")
        XCTAssertNil(room.seat("web")?.name)
        XCTAssertEqual(room.messages[1].topic, 1)
        XCTAssertTrue(room.messages[1].alsoRoom)
        XCTAssertTrue(room.messages[1].relayed)
        XCTAssertFalse(room.messages[0].relayed)
        XCTAssertEqual(Array(room.topics.keys), [1], "a key that is not a number is left out")
        let topic = try XCTUnwrap(room.topics[1])
        XCTAssertEqual(topic.replies, 2)
        XCTAssertTrue(topic.unseen, "another's reply after where the user read to")
        XCTAssertEqual(topic.followers, ["you"])
        // By the latest reply, the topic's first message stands after what was said since it was started.
        XCTAssertEqual(RoomRow.rows(room).map(\.message.seq), [1, 3, 4])
        XCTAssertEqual(RoomRow.rows(room, byLatestReply: true).map(\.message.seq), [4, 1, 3])
    }

    func testATopicsLastRepliesAndWhetherTheUserFollowsItAreRead() throws {
        // user #782: its last two replies under its first message; news only in one the user follows.
        let json = """
        {"room":{"id":"r","name":"r","topic":"","paused":false,"lastSeq":9,"readSeq":9},"seats":[],
         "messages":[{"seq":1,"from":"you","to":[],"text":"a","at":1},{"seq":2,"from":"web","to":[],"text":"b","at":2,"replyTo":1},
                     {"seq":3,"from":"web","to":[],"text":"c","at":3,"replyTo":2},{"seq":5,"from":"web","to":[],"text":"d","at":5,"replyTo":4},
                     {"seq":6,"from":"web","to":[],"text":"e","at":6,"topic":1},{"seq":7,"from":"web","to":[],"text":"f","at":7,"replyTo":7}],
         "topics":{"1":{"replies":2,"last":{"seq":6,"from":"web","at":6},"following":false,
                        "recent":[{"seq":4,"from":"web","text":"**改好了**","at":4,"files":0},{"seq":6,"from":"you","text":"","at":6,"files":2,"deleted":true}]},
                   "2":{"replies":1,"last":{"seq":8,"from":"web","at":8}}}}
        """
        let room = try JSONDecoder().decode(Room.self, from: Data(json.utf8))
        let one = try XCTUnwrap(room.topics[1]), two = try XCTUnwrap(room.topics[2])
        XCTAssertEqual(one.recent.map(\.seq), [4, 6])
        XCTAssertEqual(one.recent[1].files, 2)
        XCTAssertTrue(one.recent[1].deleted)
        XCTAssertTrue(one.unseen)
        XCTAssertFalse(one.news, "not followed: no news")
        XCTAssertTrue(two.following, "a service that does not say: followed, as before")
        XCTAssertTrue(two.news)
        XCTAssertTrue(two.recent.isEmpty)
        // user #773: the topic a message's talk is in.
        XCTAssertEqual(room.threadRoot(of: 3), 2, "up the answers to one a topic hangs from")
        XCTAssertEqual(room.threadRoot(of: 2), 2, "one a topic hangs from: its own")
        XCTAssertEqual(room.threadRoot(of: 6), 1, "said in a topic: that one")
        XCTAssertEqual(room.threadRoot(of: 5), 4, "the one it answers, not on the page")
        XCTAssertEqual(room.threadRoot(of: 7), 7, "answering itself")
        XCTAssertEqual(room.threadRoot(of: 1), 1)
        let followed = try JSONDecoder().decode(FollowedTopic.self, from: Data(#"{"room":"r","roomName":"设计","n":3,"title":"t","replies":4,"last":{"seq":9,"from":"web","at":9,"text":"x"},"unseen":true,"closed":false}"#.utf8))
        XCTAssertEqual(followed.id, "r#3")
        XCTAssertTrue(followed.recent.isEmpty, "a service before 1.5.12: no replies, no task")
        XCTAssertNil(followed.task)
        XCTAssertNil(one.title)
        // user #833: the Topics page's cards and a channel's list.
        let carded = try JSONDecoder().decode(FollowedTopic.self, from: Data(#"{"room":"r","roomName":"设计","n":3,"title":"t","replies":4,"last":{"seq":9,"from":"web","at":9,"text":"x"},"unseen":true,"closed":false,"recent":[{"seq":8,"from":"web","text":"y","at":8,"files":0}],"task":{"n":2,"title":"做","state":"doing","owner":null}}"#.utf8))
        XCTAssertEqual(carded.recent.map(\.seq), [8])
        XCTAssertEqual(carded.task, FollowedTopic.Task(n: 2, title: "做", state: "doing"))
        let titled = try JSONDecoder().decode(RoomTopicInfo.self, from: Data(#"{"replies":1,"last":{"seq":2,"from":"web","at":2},"title":"首页跳转"}"#.utf8))
        XCTAssertEqual(titled.title, "首页跳转")
    }

    func testWhatWaitsOnTheUserIsReadAndSaid() throws {
        let items = try JSONDecoder().decode([RoomAttention].self, from: Data("""
        [{"room":"r1","roomName":"设计","kind":"blocked","task":4,"handle":"ios","text":"iOS 表单：等字段名","at":1},
         {"room":"r1","roomName":"设计","kind":"question","seq":12,"handle":"api","text":"字段叫\\nname 吗？","at":2},
         {"room":"r1","roomName":"设计","kind":"permission","handle":"ios","terminal":"t1","text":"","at":3},
         {"room":"r1","roomName":"设计","kind":"later","text":"新的一种","at":4}]
        """.utf8))
        XCTAssertEqual(items.map(\.line), ["T4 卡住：iOS 表单：等字段名", "@api 问你：字段叫 name 吗？", "@ios 等你确认权限", "新的一种"])
        XCTAssertEqual(Set(items.map(\.id)).count, 4)
        let costed = try JSONDecoder().decode(Room.self, from: Data(#"{"room":{"id":"r","name":"x","topic":"","paused":false,"lastSeq":0,"readSeq":0},"seats":[],"messages":[],"taskStats":{"3":{"wakes":2,"chars":1500,"posts":1,"calls":4},"x":{"wakes":1,"chars":1,"posts":1,"calls":1}}}"#.utf8))
        XCTAssertEqual(costed.taskStats[3]?.says, "Woken 2× · 1.5K chars · 1 posts · 4 calls")
        XCTAssertEqual(costed.taskStats.count, 1)
        let list = try JSONDecoder().decode([RoomSummary].self, from: Data(#"[{"id":"a","name":"x","attention":3},{"id":"b","name":"y"}]"#.utf8))
        XCTAssertEqual(list.map(\.attention), [3, 0])
    }

    func testTheDispatchDeskIsReadAndItsChoiceSaidWithNulls() throws {
        let desk = try JSONDecoder().decode(DispatchDesk.self, from: Data(#"{"settings":{"on":true,"agent":"codex","profile":null,"model":"gpt-6-sol","mode":"bypass","maxStarted":8},"folder":"/w/Dispatch","instructions":"/w/Dispatch/AGENTS.md","room":"r1","terminal":{"id":"t1","status":"idle","model":"gpt-6-sol"},"problem":null,"replacing":false}"#.utf8))
        XCTAssertEqual(desk.state, "空闲，在调度台等你说话")
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(desk.settings)) as? [String: Any]
        XCTAssertTrue(sent?["profile"] is NSNull)
        XCTAssertEqual(sent?["model"] as? String, "gpt-6-sol")
        let list = try JSONDecoder().decode([RoomSummary].self, from: Data(#"[{"id":"d","name":"调度台","desk":true},{"id":"b","name":"y"}]"#.utf8))
        XCTAssertEqual(list.map(\.desk), [true, false])
    }

    func testAQuotedMessageKeepsItsMarkdownOnOneLine() {
        XCTAssertEqual(RoomText.quoteHead("## 结论\n- **接口** 改好了，见 `T3/api.md`", handles: []), "结论 **接口** 改好了，见 `T3/api.md`")
        let cut = RoomText.quoteHead("开头 **" + String(repeating: "长", count: 80) + "** 结尾", handles: [])
        XCTAssertTrue(cut.hasSuffix("…**"))
        XCTAssertEqual(RoomText.quoteHead("`" + String(repeating: "a", count: 70) + "`", handles: []).suffix(2), "…`")
    }

    func testSingleLinePreviewsStripFencedCodeDelimitersAndKeepInlineCode() throws {
        // Opening/closing fences (` ``` `, ` ```lang `, `~~~`), leading fence, unclosed/truncated fence, empty fence.
        XCTAssertEqual(DispatchMarkdown.stripFenceLines("```swift\nlet x = 1\n```"), "let x = 1")
        XCTAssertEqual(DispatchMarkdown.stripFenceLines("```\nline 1\nline 2"), "line 1\nline 2")
        XCTAssertEqual(DispatchMarkdown.stripFenceLines("```swift\nlet x = 1\n```…"), "let x = 1")
        XCTAssertEqual(DispatchMarkdown.stripFenceLines("~~~bash\necho hi\n~~~"), "echo hi")
        XCTAssertEqual(DispatchMarkdown.stripFenceLines("```swift\n```"), "")
        XCTAssertEqual(DispatchMarkdown.stripFenceLines("直接跑 `ls` 和 ```ls```"), "直接跑 `ls` 和 ```ls```")

        // RoomSummary.lastLine strips leading/unclosed fences and keeps inline code spans.
        let list = try JSONDecoder().decode([RoomSummary].self, from: Data("""
        [{"id":"a","name":"代码","topic":"","paused":false,"createdAt":1,"members":2,"faces":[],"last":{"seq":1,"from":"daemon","text":"```swift\\nlet x = 1\\n```","at":5},"unread":1,"forYou":false},
         {"id":"b","name":"截断","topic":"","paused":false,"createdAt":1,"members":2,"faces":[],"last":{"seq":2,"from":"daemon","text":"~~~bash\\necho hi…","at":6},"unread":0,"forYou":false},
         {"id":"c","name":"行内","topic":"","paused":false,"createdAt":1,"members":2,"faces":[],"last":{"seq":3,"from":"daemon","text":"```ls```","at":7},"unread":0,"forYou":false}]
        """.utf8))
        XCTAssertEqual(list[0].lastLine(you: "You"), "daemon: let x = 1")
        XCTAssertEqual(list[1].lastLine(you: "You"), "daemon: echo hi…")
        XCTAssertEqual(list[2].lastLine(you: "You"), "daemon: ```ls```")

        // RoomText.quoteHead strips fences while preserving code body (including `#` comments) and inline spans.
        XCTAssertEqual(RoomText.quoteHead("看日志：\n```bash\n# run\nswift test\n```", handles: []), "看日志： # run swift test")
        XCTAssertEqual(RoomText.quoteHead("```json\n{\"ok\": true}\n```", handles: []), "{\"ok\": true}")
        XCTAssertEqual(RoomText.quoteHead("直接跑 ```ls``` 看看", handles: []), "直接跑 ```ls``` 看看")

        // DispatchMarkdown.preview strips fences before flattening newlines (including after pre-stripping prefixed conclusions).
        XCTAssertEqual(String(DispatchMarkdown.preview("```swift\nlet a = 1\n```").characters), "let a = 1")
        XCTAssertEqual(String(DispatchMarkdown.preview("说明\n~~~\necho hi\n~~~").characters), "说明 echo hi")
        XCTAssertEqual(String(DispatchMarkdown.preview("直接跑 ```ls``` 和 `git status`").characters), "直接跑 ls 和 git status")
        XCTAssertEqual(String(DispatchMarkdown.preview("结论：" + DispatchMarkdown.stripFenceLines("```swift\nlet ok = true\n```")).characters), "结论：let ok = true")
        XCTAssertEqual(String(DispatchMarkdown.preview("已结：" + DispatchMarkdown.stripFenceLines("~~~bash\nswift test…")).characters), "已结：swift test…")

        // RoomAttention.line strips fences across asks / blocked / question / other before adding prefixes (#6475).
        let attention = try JSONDecoder().decode([RoomAttention].self, from: Data("""
        [{"kind":"question","room":"r1","roomName":"dev","handle":"api","seq":1,"text":"```swift\\nlet a = 1\\n```","at":1},
         {"kind":"asks","room":"r1","roomName":"dev","handle":"cli","seq":2,"text":"~~~bash\\necho pick…","at":2},
         {"kind":"blocked","room":"r1","roomName":"dev","task":4,"text":"```\\nmissing env\\n```","at":3},
         {"kind":"future","room":"r1","roomName":"dev","text":"```json\\n{\\"ok\\":true}\\n```","at":4},
         {"kind":"question","room":"r1","roomName":"dev","handle":"mac","seq":5,"text":"直接跑 ```ls``` 吗","at":5}]
        """.utf8))
        XCTAssertEqual(attention.map(\.line), [
            "@api 问你：let a = 1",
            "@cli 在等你选：echo pick…",
            "T4 卡住：missing env",
            "{\"ok\":true}",
            "@mac 问你：直接跑 ```ls``` 吗",
        ])
    }

    func testTheListIsRead() throws {
        let list = try JSONDecoder().decode([RoomSummary].self, from: Data("""
        [{"id":"a","name":"登录","topic":"先定接口","paused":true,"createdAt":1,"members":3,"faces":[],"last":{"seq":1,"from":"you","text":"@daemon 好\\n第二行","at":5},"unread":2,"forYou":true},
         {"id":"b","name":"空","topic":"还没说话","paused":false,"createdAt":1,"members":1,"faces":[],"last":null,"unread":0,"forYou":false}]
        """.utf8))
        XCTAssertEqual(list[0].lastLine(you: "You"), "You: @daemon 好")
        XCTAssertEqual(list[0].lastLine(you: "Ann"), "Ann: @daemon 好")
        XCTAssertEqual(list[1].lastLine(you: "You"), "还没说话")
        XCTAssertTrue(list[0].forYou && list[0].paused)
    }

    func testAStateHasItsWordToneAndSentence() {
        XCTAssertEqual(SeatState.allCases.map(\.word), ["Busy", "Waiting", "Idle", "Exited", "Reconnecting", "Limited", "Signed Out", "Blocked", "Error", "Offline"])
        XCTAssertEqual(SeatState.allCases.map(\.rawValue), ["busy", "waiting", "idle", "exited", "reconnecting", "limited", "signed_out", "blocked", "error", "offline"])
        // The classic look's words for the four everyday states; the rest are the same in both.
        XCTAssertEqual(SeatState.allCases.map { ClassicWords.word($0.word, in: .classic) },
                       ["Working", "Needs You", "Ready", "Ended", "Reconnecting", "Limited", "Signed Out", "Blocked", "Error", "Offline"])
        // Amber is what needs the user's hands, red what went wrong; what mends itself has no colour.
        XCTAssertEqual(SeatState.allCases.filter { $0.tone == .needsYou }, [.waiting, .signedOut])
        XCTAssertEqual(SeatState.allCases.filter { $0.tone == .failed }, [.blocked, .error])
        XCTAssertEqual(SeatState.allCases.filter { $0.tone == .held }, [.limited, .offline])
        XCTAssertEqual(SeatState.reconnecting.tone, .retrying)
        XCTAssertEqual(SeatState.allCases.filter { $0.says == nil }, [.busy, .waiting, .idle, .exited])
    }

    func testReceiptsSayWhereAMessageIsAndWhy() throws {
        let room = try room()
        let open = room.receipts(of: 2)
        XCTAssertEqual(open.map(\.handle), ["gate", "web"], "in the seats' order; one the app does not know is left out")
        XCTAssertTrue(room.receipts(of: 9).isEmpty)
        XCTAssertTrue(room.receipts(of: 3).isEmpty)
        // One that waits for a seat that must mend says the seat's state; one that can not be given says why.
        XCTAssertEqual(RoomText.receipt(.queued, to: room.seat("gate"), handle: "gate", classic: false, you: "You"), "… gate · Reconnecting")
        XCTAssertEqual(RoomText.receipt(.ended, to: room.seat("web"), handle: "web", classic: false, you: "You"), "× web · Signed Out")
        XCTAssertEqual(RoomText.receipt(.delivered, to: room.seat("daemon"), handle: "daemon", classic: false, you: "You"), "✓ daemon · Delivered")
        XCTAssertEqual(RoomText.receipt(.queued, to: room.seat("daemon"), handle: "daemon", classic: true, you: "You"), "… daemon · Queued")
        XCTAssertEqual(RoomText.receipt(.ended, to: nil, handle: "gone", classic: false, you: "You"), "× gone · Ended")
        XCTAssertEqual(RoomText.receipt(.sent, to: nil, handle: "you", classic: false, you: "You"), "· You · Sent")
        XCTAssertEqual(RoomText.receipt(.sent, to: nil, handle: "you", classic: false, you: "Ann"), "· Ann · Sent")
        XCTAssertTrue(RoomText.failed(.ended))
        XCTAssertFalse(RoomText.failed(.queued))
    }

    func testRowsRunTogetherAndTheDayStandsBetweenDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let rows = RoomRow.rows(try room(), now: Date(timeIntervalSince1970: 172_900), calendar: calendar)
        XCTAssertEqual(rows.map(\.continues), [false, false, true, false], "the same seat soon after runs on; a reply and another day do not")
        XCTAssertEqual(rows.map(\.day), ["Yesterday", nil, nil, "Today"])
        XCTAssertEqual(rows.map(\.forYou), [false, false, false, true], "for the user and after what the user has seen")
    }

    func testATextIsCutIntoItsPieces() {
        let handles: Set<String> = ["daemon", "ios-app", "you"]
        XCTAssertEqual(RoomText.pieces("@daemon 看 `/login`，@nobody 和 a@daemon.com，@ALL @Ios-App", handles: handles),
                       [.mention("daemon"), .plain(" 看 "), .code("/login"), .plain("，@nobody 和 a@daemon.com，"), .mention("all"), .plain(" "), .mention("ios-app")])
        XCTAssertEqual(RoomText.pieces("a ` b", handles: handles), [.plain("a ` b")])
        XCTAssertEqual(RoomText.quote("@daemon 接口 `/login`\n改完了", handles: handles), "接口 /login 改完了")
    }

    /// A room's message as it is drawn (RoomRich): inline code stays with the words around it, so a bold that ends in
    /// code is one bold, and bold beside Chinese punctuation is bold (user #3826).
    func testABoldWithCodeInARoomIsOneBold() {
        let handles: Set<String> = ["daemon"]
        XCTAssertEqual(RoomText.pieces("@daemon 看 `a@daemon` **`x`**；", handles: handles, inlineCode: false),
                       [.mention("daemon"), .plain(" 看 `a@daemon` **`x`**；")])
        let options = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        for (source, bold, code) in [("编号 **`pbw-a8875ce8`**；下一步", "pbw-a8875ce8", "pbw-a8875ce8"),
                                     ("维护 **1 个 `config.yaml`**(放进", "1 个 config.yaml", "config.yaml"),
                                     ("**`a`**，**`b`**。", "ab", "ab"), ("**未解决阻塞。**本次", "未解决阻塞。", "")] {
            guard case .plain(let s) = RoomText.pieces(source, handles: handles, inlineCode: false).first else { return XCTFail(source) }
            let out = DispatchMarkdown.chineseMarkdown(s, options: options) ?? AttributedString(s)
            let text = String(out.characters)
            XCTAssertFalse(text.contains("*") || text.contains("`") || text.contains("\u{200B}"), text)
            func joined(_ f: (AttributedString.Runs.Run) -> Bool) -> String { out.runs.filter(f).map { String(out[$0.range].characters) }.joined() }
            XCTAssertEqual(joined { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }, bold, source)
            XCTAssertEqual(joined { $0.inlinePresentationIntent?.contains(.code) == true }, code, source)
        }
    }

    func testNamesAreOfferedForWhatIsTypedAfterAt() throws {
        let room = try room()
        XCTAssertEqual(RoomText.mentionQuery("看一下 @da"), "da")
        XCTAssertEqual(RoomText.mentionQuery("@"), "")
        XCTAssertNil(RoomText.mentionQuery("a@b"))
        XCTAssertNil(RoomText.mentionQuery("@daemon 好"))
        XCTAssertNil(RoomText.mentionQuery("没有"))
        // A fenced block (user #281), and links to copy (user #282).
        XCTAssertEqual(RoomText.pieces("看：\n```text\na@b.com\nc@d.com\n```\n好了", handles: []), [.plain("看：\n"), .code("a@b.com\nc@d.com"), .plain("\n好了")])
        XCTAssertEqual(RoomText.pieces("```\nx", handles: []), [.code("x")])
        XCTAssertEqual(RoomText.links("见 https://a.com/x，和 https://b.org."), ["https://a.com/x", "https://b.org"])
        // An address ends where its own characters end, Chinese text right after it (user #458).
        XCTAssertEqual(RoomText.address("http://127.0.0.1:18891/passwords-v2.html（经典暗夜"), "http://127.0.0.1:18891/passwords-v2.html")
        XCTAssertEqual(RoomText.links("渲染图：http://127.0.0.1:18891/p.html（经典 / 白天）"), ["http://127.0.0.1:18891/p.html"])
        XCTAssertEqual(RoomText.address("https://example.com/a_(b))."), "https://example.com/a_(b)")
        // Folding (user #280) and a deleted message (user #278).
        XCTAssertFalse(RoomText.isLong("短", lines: 12))
        XCTAssertTrue(RoomText.isLong(Array(repeating: "x", count: 13).joined(separator: "\n"), lines: 12))
        XCTAssertTrue(RoomText.isLong(String(repeating: "长", count: 800), lines: 12))
        let gone = try! JSONDecoder().decode(RoomMessage.self, from: Data(#"{"seq":3,"from":"you","to":[],"text":"","at":1,"deleted":{"at":2,"by":"you"}}"#.utf8))
        XCTAssertTrue(gone.deleted)
        XCTAssertFalse(gone.aside)   // what was said before the field existed decodes as before
        // A member at work's quick answer (user #529), marked beside its name.
        let aside = try! JSONDecoder().decode(RoomMessage.self, from: Data(#"{"seq":4,"from":"api","to":["you"],"replyTo":3,"text":"〔快速回答 · /btw〕在读接口。","at":2,"aside":true}"#.utf8))
        XCTAssertTrue(aside.aside)
        // Typed above lines already written (user #262).
        let text = "第一行 @da\n第二行\n第三行"
        let caret = ("第一行 @da" as NSString).length
        let found = RoomText.mention(in: text, caret: caret)
        XCTAssertEqual(found?.query, "da")
        XCTAssertEqual(found.map { (text as NSString).substring(with: $0.range) }, "@da")
        XCTAssertNil(RoomText.mention(in: text, caret: (text as NSString).length))
        XCTAssertNil(RoomText.mention(in: text, caret: 99))
        XCTAssertEqual(RoomText.offered("", in: room), ["daemon", "gate", "web", "all"])
        XCTAssertEqual(RoomText.offered("g", in: room), ["gate"])
        XCTAssertEqual(RoomText.offered("a", in: room), ["all"])
        XCTAssertEqual(RoomText.completing("看一下 @da", with: "daemon"), "看一下 @daemon ")
    }

    func testTheCallsAreTheServicesRoutes() async throws {
        let head = #"{"id":"r1","name":"n","topic":"","paused":false,"lastSeq":0,"readSeq":0}"#
        let transport = HeaderTransport { request in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("GET", "/rooms"):
                return request.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"" ? (304, "", [:]) : (200, #"{"rooms":[]}"#, ["ETag": "\"v1\""])
            case ("GET", "/rooms/r1"): return (200, #"{"room":\#(head),"seats":[],"messages":[],"receipts":{}}"#, ["ETag": "\"r\""])
            case ("POST", "/rooms"): return (201, #"{"room":\#(head),"seats":[],"messages":[],"receipts":{},"problems":["这个会话已经结束，恢复之后再拉进来"]}"#, [:])
            default: return (200, #"{"ok":true}"#, [:])
            }
        }
        let client = DaemonClient(port: 4811, transport: transport, tokenFile: TestSupport.tempDir().appendingPathComponent("none"))
        let first = try await client.rooms()
        XCTAssertEqual(first?.version, "\"v1\"")
        let again = try await client.rooms(version: first?.version)
        XCTAssertNil(again, "unchanged: nothing is sent")
        let room = try await client.room("r1")
        XCTAssertEqual(room?.value.room.id, "r1")
        let made = try await client.makeRoom(name: "n", topic: "t", terminals: ["t1"])
        XCTAssertEqual(made.problems.count, 1)
        try await client.updateRoom("r1", paused: true)
        try await client.seat(terminal: "t1", in: "r1")
        try await client.setCanAdd(true, seat: "daemon", in: "r1")
        try await client.unseat("daemon", in: "r1")
        try await client.say("@daemon hi", replyTo: 3, in: "r1")
        try await client.markRead(4, in: "r1")
        try await client.deleteRoom("r1")
        let sent = transport.requests.dropFirst(3).map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }
        XCTAssertEqual(sent, ["POST /rooms", "PATCH /rooms/r1", "POST /rooms/r1/seats", "PATCH /rooms/r1/seats/daemon", "DELETE /rooms/r1/seats/daemon",
                              "POST /rooms/r1/messages", "POST /rooms/r1/read", "DELETE /rooms/r1"])
        func body(_ index: Int) throws -> NSDictionary { try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[index].httpBody)) as? NSDictionary) }
        XCTAssertEqual(try body(3), ["name": "n", "topic": "t", "terminals": ["t1"]])
        XCTAssertEqual(try body(4), ["paused": true])
        XCTAssertEqual(try body(5), ["terminal": "t1"])
        XCTAssertEqual(try body(6), ["canAdd": true])
        XCTAssertEqual(try body(8), ["text": "@daemon hi", "replyTo": 3])
        XCTAssertEqual(try body(9), ["seq": 4])
    }

    func testTheRailHasItsPictureInBothLooks() {
        XCTAssertTrue(PixelArt.railRooms.allSatisfy { $0.count == 15 } && PixelArt.railRooms.count <= 15)
        XCTAssertTrue(PixelArt.toolbarPeople.allSatisfy { $0.count == 13 })
        XCTAssertEqual(ShadedSprite.standing(for: PixelArt.railRooms), .rooms)
        XCTAssertTrue(ShadedSprite.rooms.rows.allSatisfy { $0.count == 16 } && ShadedSprite.rooms.height <= 16)
        XCTAssertEqual(PixelArt.symbol(for: PixelArt.railRooms), "bubble.left")
        XCTAssertEqual(PixelArt.symbol(for: PixelArt.toolbarPeople), "person.2")
        XCTAssertEqual(MainShortcut.action(for: MainShortcut.Press(key: "m", keyCode: 46, command: true, control: false, option: false, shift: true), on: .terminals), .page(.rooms))
    }

    // MARK: rounds, the Kit, notes, files (docs/chatroom-v0.md §7, §6, §9, §3)

    func testRoundsTheKitNotesAndFilesAreReadAndAnOlderServiceReadsAsWithout() throws {
        let json = """
        {"room":{"id":"ab12cd34ef","name":"r","topic":"","paused":false,"lastSeq":2,"readSeq":2,"rounds":7,"roundsLimit":6},
         "seats":[
          {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":1,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null,"kit":null},
          {"handle":"old","kind":"session","terminal":"t1","face":null,"joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"idle","card":null,"kit":false},
          {"handle":"new","kind":"session","terminal":"t2","face":null,"joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"idle","card":null,"kit":true},
          {"handle":"gone","kind":"session","terminal":"t3","face":null,"joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"exited","card":null,"kit":false}],
         "messages":[{"seq":1,"from":"old","to":["new"],"text":"@new 看这个","at":1000,"files":["/w/api.md","/w/a b.txt"]},{"seq":2,"from":"new","to":[],"text":"好","at":2000}],
         "receipts":{},
         "notes":{"text":"接口：expiresAt（毫秒）","at":1500.4,"by":"old"}}
        """
        let room = try JSONDecoder().decode(Room.self, from: Data(json.utf8))
        XCTAssertEqual(room.room.rounds, 7)
        XCTAssertEqual(room.room.roundsLimit, 6)
        XCTAssertTrue(Room.roundsSays(7).contains("7"))
        XCTAssertEqual(room.seats.map(\.needsResume), [false, true, false, false], "the user, one with the Kit and one that has ended need no resume")
        XCTAssertEqual(room.messages[0].files, ["/w/api.md", "/w/a b.txt"])
        XCTAssertEqual(room.messages[1].files, [])
        XCTAssertEqual(room.notes, RoomNotes(text: "接口：expiresAt（毫秒）", at: 1500, by: "old"))
        XCTAssertEqual(room.notes?.who(you: "You"), "@old")
        XCTAssertEqual(RoomNotes(text: "x", at: 0, by: "you").who(you: "You"), "You")
        XCTAssertEqual(RoomNotes(text: "x", at: 0, by: "you").who(you: "Ann"), "Ann")

        // A service from before these: no rounds, no notes, no files, and a seat that does not say needs nothing.
        let older = try self.room()
        XCTAssertNil(older.room.rounds)
        XCTAssertNil(older.notes)
        XCTAssertNil(older.seat("daemon")?.kit)
        XCTAssertFalse(older.seat("daemon")?.needsResume ?? true)

        let list = try JSONDecoder().decode([RoomSummary].self, from: Data("""
        [{"id":"a","name":"A","topic":"t","paused":false,"members":2,"unread":0,"forYou":false,"rounds":6,"last":null},
         {"id":"b","name":"B","topic":"t","paused":false,"members":2,"unread":0,"forYou":false,"rounds":null,"last":null},
         {"id":"c","name":"C","topic":"t","paused":false,"members":2,"unread":0,"forYou":false,"last":null}]
        """.utf8))
        XCTAssertEqual(list.map(\.rounds), [6, nil, nil])
    }

    func testWhatTheUserSaysCarriesFilesOnlyWhenThereAreSome() {
        let plain = DaemonClient.sayBody("hi", replyTo: nil, files: [])
        XCTAssertEqual(Set(plain.keys), ["text"], "the service refuses a body with anything it does not know")
        let full = DaemonClient.sayBody("hi", replyTo: 3, files: ["/w/a.md"])
        XCTAssertEqual(full["replyTo"] as? Int, 3)
        XCTAssertEqual(full["files"] as? [String], ["/w/a.md"])
    }

    func testTheRoomsWorkIsReadAndAnOlderServiceHasNone() throws {
        let room = try JSONDecoder().decode(Room.self, from: Data("""
        {"room":{"id":"r","name":"R","topic":"","paused":false,"lastSeq":0,"readSeq":0},"seats":[],"messages":[],
         "folder":"/h/room-files/r",
         "tasks":[{"n":1,"title":"a","state":"done","owner":"api","by":"you","updatedAt":10.0,"note":"see a.md"},
                  {"n":2,"title":"b","state":"doing","owner":"ui","by":"api","updatedAt":20,"after":[1]},
                  {"n":3,"title":"c","state":"todo","by":"you","updatedAt":30,"after":[1,2]},
                  {"n":4,"title":"d","state":"done","by":"you","updatedAt":40},
                  {"n":5,"title":"e","state":"later","by":"you","updatedAt":50}],
         "claims":[{"handle":"ui","paths":["/w/src/form.ts","/w/src/app.ts","/w/x"],"why":"T2","at":1,"until":1800000}]}
        """.utf8))
        XCTAssertEqual(room.folder, "/h/room-files/r")
        XCTAssertEqual(room.tasks(.doing).map(\.n), [2])
        XCTAssertEqual(room.tasks(.todo).map(\.n), [3, 5], "a state this app does not know is to do")
        XCTAssertEqual(room.tasks(.done).map(\.n), [4, 1], "the last finished first")
        XCTAssertEqual(room.waits(room.tasks[2]), [2], "T1 is done; T2 is not")
        XCTAssertEqual(room.tasks[0].name, "T1")
        XCTAssertEqual(room.tasks[0].note, "see a.md")
        XCTAssertEqual(room.claim(of: "ui")?.names, "form.ts +2")
        XCTAssertNil(room.claim(of: "api"))

        let older = try self.room()
        XCTAssertEqual(older.tasks, [])
        XCTAssertEqual(older.claims, [])
        XCTAssertNil(older.folder)

        let files = try JSONDecoder().decode(RoomFiles.self, from: Data("""
        {"folder":"/h/room-files/r","files":[{"path":"api/interface.md","size":2048,"modifiedAt":1700000000000.4}],"more":true}
        """.utf8))
        XCTAssertEqual(files.files.map(\.path), ["api/interface.md"])
        XCTAssertEqual(files.files[0].size, 2048)
        XCTAssertTrue(files.more)
    }

    func testATaskTheUserAddsCarriesOnlyWhatWasGiven() {
        XCTAssertEqual(Set(DaemonClient.taskBody(title: "a", detail: "  ", owner: nil).keys), ["title"])
        let full = DaemonClient.taskBody(title: "a", detail: "how", owner: "ui")
        XCTAssertEqual(full["detail"] as? String, "how")
        XCTAssertEqual(full["owner"] as? String, "ui")
    }

    func testAttachTokensStandForFilesInTheBox() {
        var t = RoomAttachTokens()
        XCTAssertEqual(t.add("/a/shot.png"), "[Image #1]")
        XCTAssertEqual(t.add("/a/two.JPG"), "[Image #2]")
        XCTAssertEqual(t.add("/a/notes.md"), "[File notes.md]")
        XCTAssertEqual(t.add("/b/notes.md"), "[File notes.md #2]")
        XCTAssertEqual(t.add("/a/shot.png"), "[Image #1]")   // the same file: the same token
        // Not yet in the box: nothing is gone.
        XCTAssertEqual(t.gone(in: ""), [])
        XCTAssertEqual(t.gone(in: "看 [Image #1] [Image #2] [File notes.md] [File notes.md #2]"), [])
        XCTAssertEqual(t.gone(in: "看 [Image #1] [File notes.md] [File notes.md #2]"), ["/a/two.JPG"])
        XCTAssertEqual(t.forget("/a/notes.md"), "[File notes.md]")
        // A freed number is used again.
        XCTAssertEqual(t.add("/a/three.png"), "[Image #2]")
    }

    func testModelsOfAProfileAtAnotherAddress() throws {
        let json = """
        {"agents":{"claude-code":{"current":"default","models":[{"id":"opus","name":"Opus 5.5","description":"Opus 5.5 · Best"},{"id":"claude-opus-4-8","name":"Opus 4.8","older":true}],
          "profiles":[{"id":"default","name":"Default","off":[]},
                      {"id":"dpsk","name":"dpsk","off":[],"source":"profile","model":"deepseek-flash","baseUrl":"https://api.deepseek.com/anthropic","models":[{"id":"deepseek-flash","name":"deepseek-flash"}]}]}}}
        """
        let m = try JSONDecoder().decode(RoomModels.self, from: Data(json.utf8))
        let agent = try XCTUnwrap(m.agents["claude-code"])
        XCTAssertEqual(agent.profiles[0].models(agent).map(\.id), ["opus", "claude-opus-4-8"])
        XCTAssertEqual(agent.profiles[0].models(agent).filter(\.isOlder).map(\.name), ["Opus 4.8"])
        XCTAssertFalse(agent.profiles[0].elsewhere)
        XCTAssertEqual(agent.profiles[1].models(agent).map(\.id), ["deepseek-flash"])
        XCTAssertTrue(agent.profiles[1].elsewhere)
        XCTAssertEqual(agent.profiles[1].host, "api.deepseek.com")
    }

    /// Per-channel Reduce Interruptions override (#5424): decode `quiet: Bool?` (nil when absent/null),
    /// and PATCH sends explicit `"quiet": null` for Default without emitting `quiet` on unrelated updates.
    func testChannelQuietOverrideDecodeAndPatchEncoding() async throws {
        let summaries = try JSONDecoder().decode([RoomSummary].self, from: Data("""
        [{"id":"a","name":"A","topic":"","paused":false,"quiet":true,"members":2,"unread":0,"forYou":false,"last":null},
         {"id":"b","name":"B","topic":"","paused":false,"quiet":false,"members":2,"unread":0,"forYou":false,"last":null},
         {"id":"c","name":"C","topic":"","paused":false,"quiet":null,"members":2,"unread":0,"forYou":false,"last":null},
         {"id":"d","name":"D","topic":"","paused":false,"members":2,"unread":0,"forYou":false,"last":null}]
        """.utf8))
        XCTAssertEqual(summaries.map(\.quiet), [true, false, nil, nil])

        for (raw, expected): (String, Bool?) in [(#", "quiet": true"#, true), (#", "quiet": false"#, false), (#", "quiet": null"#, nil), ("", nil)] {
            let room = try JSONDecoder().decode(Room.self, from: Data("""
            {"room":{"id":"r1","name":"R","topic":"","paused":false\(raw),"lastSeq":0,"readSeq":0},"seats":[],"messages":[],"receipts":{}}
            """.utf8))
            XCTAssertEqual(room.room.quiet, expected)
            XCTAssertEqual(RoomQuietOverride(quiet: room.room.quiet).value, expected)
        }
        XCTAssertEqual(RoomQuietOverride.allCases.map(\.title), ["Default", "On", "Off"])
        XCTAssertEqual(RoomQuietOverride.on.says(), "Only @you for major decisions or blockers.")
        XCTAssertFalse(RoomQuietOverride.on.says().localizedCaseInsensitiveContains("direct replies"))

        let transport = HeaderTransport { _ in (200, #"{"ok":true}"#, [:]) }
        let client = DaemonClient(port: 4811, transport: transport, tokenFile: TestSupport.tempDir().appendingPathComponent("none"))

        // 1. Reset to Default -> explicit JSON `"quiet": null`
        try await client.updateRoom("r1", quiet: .inherit)
        // 2. Force On -> `"quiet": true`
        try await client.updateRoom("r1", quiet: .on)
        // 3. Force Off -> `"quiet": false`
        try await client.updateRoom("r1", quiet: .off)
        // 4. Edit other fields without quiet -> `"quiet"` key MUST be omitted
        try await client.updateRoom("r1", name: "Renamed", topic: "New topic")
        try await client.updateRoom("r1", paused: true)
        try await client.updateRoom("r1", pinned: true)
        // 5. Combined edit + reset to Default -> explicit `"quiet": null` alongside name/topic
        try await client.updateRoom("r1", name: "Both", topic: "T", quiet: .inherit)

        XCTAssertEqual(transport.requests.count, 7)
        func jsonDict(_ index: Int) throws -> NSDictionary {
            try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[index].httpBody)) as? NSDictionary)
        }
        func rawBody(_ index: Int) throws -> String {
            try XCTUnwrap(String(data: try XCTUnwrap(transport.requests[index].httpBody), encoding: .utf8))
        }

        let resetDict = try jsonDict(0)
        XCTAssertEqual(Set(resetDict.allKeys as? [String] ?? []), ["quiet"])
        XCTAssertTrue(resetDict["quiet"] is NSNull, "Default must send explicit JSON null")
        XCTAssertTrue(try rawBody(0).contains(#""quiet":null"#))

        XCTAssertEqual(try jsonDict(1), ["quiet": true])
        XCTAssertEqual(try jsonDict(2), ["quiet": false])

        for i in [3, 4, 5] {
            let dict = try jsonDict(i)
            XCTAssertNil(dict["quiet"], "Updating other fields must not send quiet (index \(i))")
            XCTAssertFalse(try rawBody(i).contains("quiet"))
        }

        let bothDict = try jsonDict(6)
        XCTAssertEqual(bothDict["name"] as? String, "Both")
        XCTAssertEqual(bothDict["topic"] as? String, "T")
        XCTAssertTrue(bothDict["quiet"] is NSNull)
        XCTAssertTrue(try rawBody(6).contains(#""quiet":null"#))
    }
}

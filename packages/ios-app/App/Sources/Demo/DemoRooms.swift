#if DEBUG
import AgentSwitchKit
import Foundation
import UIKit

/// The sample screens' rooms (`-uiDemo YES -uiDemoScreen rooms|room|roompaused|roomended|roomcarried|roomcarriedcard|roomrounds|roomnotes|roomtasks|roomtaskadd|roomfiles|roommembers|roomcard|roomturn|roomturnfailed|roomadd|roomnew`):
/// made up, as the Mac would give them.
enum DemoRooms {
    static let roomId = "a1b2c3d4e5"
    /// The dispatch desk (调度台): what the Dispatch tab shows.
    static let deskId = "desk000000"

    static var isDemo: Bool { UserDefaults.standard.bool(forKey: "uiDemo") }
    static var screen: String? { UserDefaults.standard.string(forKey: "uiDemoScreen") }
    /// `-uiDemoAsks YES` with `roomturn`: @daemon waits for a permission (user #1525).
    static var asks: Bool { UserDefaults.standard.bool(forKey: "uiDemoAsks") }

    static var list: RoomList {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let preview = screen == "roomspreview"
        let mainLast = preview
            ? #"```swift\nlet stretches = RoomTable.stretches(msg)\n```\n已验证 **全部通过**，见 `GET /clash`"#
            : #"@you 两个版本都用真的 **mihomo** 内核验过了，见 `GET /clash` 与 [验证报告](https://example.com)。"#
        let releaseLast = preview
            ? #"复测结果：\n```text\n│ iOS │ 通过 │"#
            : #"@all 先停一下，等我看完迁移脚本"#
        let androidLast = preview
            ? #"运行 ```ls``` 检查：\n~~~bash\n./gradlew test\n~~~"#
            : #"图标都换好了，菜单在键盘上面。"#
        return decode("""
        {"rooms":[
          {"id":"\(deskId)","name":"调度台","topic":"跟调度说要做什么","paused":false,"createdAt":0,"members":2,"faces":[],"desk":true,
           "last":{"seq":9,"from":"dispatch","text":"@you 已经开了 2 个会话去做订阅页，进度在「接口联调」里。","at":\(now - 60_000)},"unread":1,"forYou":true},
          {"id":"c1b2c3d4e5","name":"文档整理","topic":"把 v0 文档里过期的段落标出来","paused":false,"createdAt":3,"pinnedAt":\(now - 7_200_000),"members":2,"faces":[],"last":null,"unread":0,"forYou":false,"rounds":7,"attention":1},
          {"id":"\(roomId)","name":"接口联调","topic":"让手机上的 Stash 和 Clash 拉到适配的配置","paused":false,"createdAt":1,"members":7,"faces":[],
           "last":{"seq":38,"from":"daemon","text":"\(mainLast)","at":\(now - 120_000)},"unread":2,"forYou":true,"tasks":{"todo":3,"doing":1,"done":2},"attention":3},
          {"id":"b1b2c3d4e5","name":"demo-app 发布","topic":"","paused":true,"createdAt":2,"endsAt":\(now + 3 * 86_400_000 - 600_000),"members":3,"faces":[],
           "last":{"seq":12,"from":"you","text":"\(releaseLast)","at":\(now - 3_600_000)},"unread":0,"forYou":false},
          {"id":"d1b2c3d4e5","name":"安卓 Classic","topic":"","paused":false,"createdAt":4,"members":3,"faces":[],
           "last":{"seq":5,"from":"android","text":"\(androidLast)","at":\(now - 90_000_000)},"unread":3,"forYou":false}]}
        """)
    }

    static func detail(_ id: String) -> RoomDetail? {
        guard isDemo else { return nil }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if id == deskId {
            return decode("""
            {"room":{"id":"\(deskId)","name":"调度台","topic":"跟调度说要做什么","paused":false,"createdAt":0,"createdBy":"you","lastSeq":9,"readSeq":8,"rounds":null,"roundsLimit":6,"desk":true},
             "seats":[
              {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
              {"handle":"dispatch","kind":"session","terminal":"t-dispatch","face":{"rows":["#.#.#",".###.","#####",".###.","#.#.#"],"color":1},"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"idle","kit":true,
               "card":{"agent":"claude-code","name":"dispatch","cwd":"/Users/me/Projects","model":"claude-opus-5-5","profile":"Work","mode":"auto","node":null}}],
             "messages":[
              {"seq":7,"from":"you","to":[],"text":"手机上要能拉 Clash 订阅，iPhone 和安卓都做。","at":\(now - 900_000)},
              {"seq":8,"from":"dispatch","to":["you"],"replyTo":7,"text":"@you 好。开了房间「接口联调」，拉了 daemon、mac-app、ios-app、android 四个会话进去，先定接口。","at":\(now - 840_000)},
              {"seq":9,"from":"dispatch","to":["you"],"text":"@you 已经开了 2 个会话去做订阅页，进度在「接口联调」里。","at":\(now - 60_000)}]}
            """)
        }
        guard id == roomId else { return nil }
        func seat(_ handle: String, _ rows: String, _ color: Int, _ state: String, agent: String, model: String, profile: String?, dot: String?, canAdd: Bool = false, byAgent: Bool = false, by: String = "you", from: String? = nil, nodeId: String? = nil, remoteTerminal: String? = nil, cardExtra: String = "", extra: String = "") -> String {
            let face = rows.split(separator: " ").map { "\"\($0)\"" }.joined(separator: ",")
            let termJson: String = if let remoteTerminal { "\"\(remoteTerminal)\"" } else if from != nil { "null" } else { "\"\(handle == "daemon" ? "a1b2c3d4" : "t-\(handle)")\"" }
            let nodeIdJson = nodeId.map { ",\"nodeId\":\"\($0)\"" } ?? ""
            return """
            {"handle":"\(handle)","kind":"session","terminal":\(termJson),"from":\(from.map { "\"\($0)\"" } ?? "null")\(nodeIdJson),"face":{"rows":[\(face)],"color":\(color)},"joinedAt":1,"addedBy":"\(by)","canAdd":\(canAdd),"byAgent":\(byAgent),"left":null,"state":"\(state)","kit":\(handle != "ios-app"),
             "card":{"agent":"\(agent)","name":"\(handle)","cwd":"/Users/me/Projects/AgentSwitch/packages/\(handle)","model":"\(model)","profile":\(profile.map { "\"\($0)\"" } ?? "null"),\(dot.map { "\"color\":\"\($0)\"," } ?? "")"mode":"auto","node":\(from.map { "\"\($0)\"" } ?? "null")\(cardExtra)},"avatar":\(DemoAvatars.seat(handle))\(extra)}
            """
        }
        let paused = screen == "roompaused"
        let rounds = screen == "roomrounds" ? "7" : "null"
        // `roomended`: two sessions ended (the Resume All banner), and the room dissolved on its own in five hours.
        let ended = screen == "roomended"
        // `roomcarried`: moved here from another node (chatroom-v0 §13.5): two members came with it, no session here yet.
        let carried: String? = screen?.hasPrefix("roomcarried") == true ? "studio-mini" : nil
        let ends = ended ? ",\"endsAt\":\(now + 5 * 3_600_000 - 120_000)" : ""
        // `roomchain…`: a chain of answers (user #1493) — the user answers 33's picture, mac-app answers the user; both 33's.
        let chain = screen?.hasPrefix("roomchain") == true
        let chainSaid = !chain ? "" : """
        ,{"seq":44,"from":"you","to":["mac-app"],"replyTo":33,"thread":33,"text":"@mac-app 截图右上角那个按钮是做什么的？","at":\(now - 90_000)},\
        {"seq":45,"from":"mac-app","to":["you"],"replyTo":44,"thread":33,"text":"@you 切换局域网和 Tailscale 两个地址的，点一下就换。","at":\(now - 45_000)}
        """
        // `roomrefs…`: numbers in what is said (lead #1582) — one in the room's talk, one in a topic, one in code, one
        // the room has not.
        let refsSaid = screen?.hasPrefix("roomrefs") != true ? "" : """
        ,{"seq":44,"from":"daemon","to":["you"],"text":"@you 顺序在 #35 定的，Tailscale 那条见话题里的 #41；#32 是接口。`#36` 是代码，#99 还没有。\\n```\\nlet first = #33\\n```","at":\(now - 30_000)}
        """
        let lastSeq = screen == "roomcode" ? 44 : 43
        let readSeq = screen == "roomcode" ? 44 : 35
        let chainList = !chain ? "" : """
        "threads":{"33":{"kind":"thread","replies":2,"last":{"seq":45,"from":"mac-app","at":\(now - 45_000)},"people":["you","mac-app"],"following":true,"title":"收到，**订阅卡片**今天做完，见 `GET /clash` 与 [设计稿](https://example.com)"}},
        """
        let remoteSeats: String = (screen == "roommembersremote" || screen == "roomcardremote") ? """
          ,\(seat("linux-worker", "#.#.# .###. ##.## .###. #.#.#", 3, "idle", agent: "codex", model: "gpt-6-luna", profile: nil, dot: nil, from: "studio-mini", nodeId: "peer-studio-mini", remoteTerminal: "rt-1", cardExtra: #","effort":"high","sets":true"#, extra: #","failed":{"at":1,"session":"s-remote","line":"502 Bad Gateway — upstream timed out"}"#)),
          \(seat("other-room-agent", ".###. #.#.# ##### ..#.. ##.##", 7, "waiting", agent: "claude-code", model: "claude-opus-5-5", profile: nil, dot: nil, from: "studio-mini", nodeId: "peer-studio-mini", remoteTerminal: "rt-2", extra: #","elsewhere":true"#)),
          \(seat("gpu-runner", "..#.. .###. #.#.# ##.## #...#", 5, "offline", agent: "claude-code", model: "claude-opus-5-5", profile: nil, dot: nil, from: "linux-box", nodeId: "peer-linux-box", remoteTerminal: "rt-9"))
        """ : ""
        let messagesJson: String = screen == "roomcode" ? """
          {"seq":39,"from":"daemon","to":["you"],"aside":true,"text":"@you Markdown 管道表对比：\\n| 客户端 | 内核 | 结果 |\\n|---|---|:--:|\\n| Stash | `mihomo 1.19` | **通过** |","at":\(now - 120_000)},
          {"seq":44,"from":"daemon","to":["you"],"text":"@you 围栏代码块与中文宽对齐表（#39，块内 @daemon #39 保持字面）：\\n```text\\n┌─────────┬───────────┬──────────┐\\n│ 端侧    │ 组件      │ 复测状态 │\\n├─────────┼───────────┼──────────┤\\n│ iOS     │ CodeBlock │ 通过     │\\n│ Android │ CodeBlock │ 通过     │\\n└─────────┴───────────┴──────────┘\\n```\\n```swift\\nlet stretches = RoomTable.stretches(msg.text) // @daemon #39 | no-wrap horizontal scroll\\n```\\n行内 ```ls``` 不误判为代码块。","at":\(now - 15_000)}
        """ : """
          {"seq":31,"from":"you","to":["daemon"],"text":"@daemon 手机的订阅接口定了吗？","at":\(now - 86_400_000 - 600_000)},
          {"seq":32,"from":"daemon","to":["mac-app","ios-app"],"replyTo":31,"text":"接口定了：**`GET /clash` 多一个 `phone`**，里面是 `on`、`listening`、`links`、`problem`。@mac-app @ios-app 可以开始了。","at":\(now - 86_400_000 - 540_000),"task":1},
          {"seq":33,"from":"mac-app","to":[],"text":"收到，**订阅卡片**今天做完，见 `GET /clash` 与 [设计稿](https://example.com)：","at":\(now - 1_500_000),"files":["\(folder)/shots/stash-profile.png"],"task":2},
          {"seq":34,"from":"mac-app","to":["daemon"],"text":"@daemon `links` 里局域网和 Tailscale 的顺序固定吗？","at":\(now - 1_440_000),"task":2},
          {"seq":35,"from":"daemon","to":["mac-app"],"text":"固定，**局域网在前**。","at":\(now - 1_380_000),"task":1,"topic":34,"alsoRoom":true},
          {"seq":36,"from":"you","to":["web","gate","ios-app"],"text":"@web @gate @ios-app 文档里的地址也要跟着改","at":\(now - 900_000),"files":["/Users/me/Projects/AgentSwitch/docs/clash-v0.md","/Users/me/Projects/AgentSwitch/packages/daemon/src/clash/phone.ts"]},
          {"seq":37,"from":"ios-app","to":["you"],"replyTo":36,"text":"@you 订阅页的字段名还没定，`links` 是数组还是对象？定了我接着做。","at":\(now - 600_000),"task":4,"expects":"answer"},
          {"seq":38,"from":"daemon","to":["android","ios-app"],"relayed":true,"text":"@android @ios-app `PROCESS-NAME` 的规则手机上都去掉了，重新拉一次配置。","at":\(now - 300_000),"task":3},
          {"seq":39,"from":"daemon","to":["you"],"replyTo":34,"aside":true,"text":"@you 两个版本都用真的 mihomo 内核验过了：\\n| 客户端 | 内核 | 结果 |\\n|---|---|:--:|\\n| Stash | `mihomo 1.19` | **通过** |\\n| Clash Verge | `mihomo 1.18` | **通过** |\\n详见 [mihomo-check.md](https://example.com)。\\n规则页截图 ![规则页](out/rules-page.png)","at":\(now - 120_000),"files":["\(folder)/mihomo-check.md","\(folder)/shots/clash-rules.png"],"task":3}\(chainSaid)\(refsSaid)
        """
        return decode("""
        {"room":{"id":"\(roomId)","name":"接口联调","topic":"让手机上的 Stash 和 Clash 拉到适配的配置","paused":\(paused),"createdAt":1,"createdBy":"you","lastSeq":\(lastSeq),"readSeq":\(readSeq),"rounds":\(rounds),"roundsLimit":6\(ends)},
         "seats":[
          {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":1,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null,"name":"小林"},
          \(seat("daemon", "#.#.# .###. ##.## .###. #.#.#", 0, screen == "roomturnfailed" ? "idle" : asks ? "waiting" : "busy", agent: "claude-code", model: "claude-fable-5-2", profile: "Work", dot: "violet", canAdd: true, extra: screen == "roomturnfailed" ? #","failed":{"at":1,"session":"s-daemon","line":"API Error: 529 Overloaded — the service is busy, try again later."}"# : "")),
          \(seat("mac-app", "##.## #...# ..#.. #.#.# .###.", 2, ended || carried != nil ? "exited" : "idle", agent: "claude-code", model: "claude-opus-5-5", profile: "Work", dot: "violet", from: carried)),
          \(seat("ios-app", ".###. #.#.# ##### ..#.. ##.##", 6, "waiting", agent: "codex", model: "gpt-6-sol", profile: nil, dot: nil)),
          \(seat("android", "#...# .#.#. ##.## #.#.# .###.", 4, "limited", agent: "opencode", model: "deepseek-flash", profile: "Side", dot: "mint", byAgent: true, by: "daemon")),
          \(seat("web", "..#.. .###. #.#.# ##.## #...#", 8, ended || carried != nil ? "exited" : "signed_out", agent: "claude-code", model: "claude-sonnet-5-5", profile: "Old", dot: "sand", from: carried)),
          \(seat("gate", "##.## ..#.. #.#.# ##### .#.#.", 9, "reconnecting", agent: "pi", model: "deepseek-flash", profile: nil, dot: nil))\(remoteSeats)],
         "messages":[
          \(messagesJson)],
         "topics":{"34":{"replies":3,"last":{"seq":41,"from":"daemon","at":\(now - 120_000)},"people":["mac-app","daemon"],"followers":["mac-app","daemon"],"seen":35,"following":true,"answers":1,
                         "recent":[{"seq":40,"from":"mac-app","text":"好。那 Tailscale 没开的时候，`links` 里就只有一条？","at":\(now - 300_000)},{"seq":41,"from":"daemon","text":"对，只有**局域网**那条。卡片上照有几条画几条就行。","at":\(now - 120_000)}]},
                   "31":{"replies":2,"last":{"seq":43,"from":"you","at":\(now - 86_400_000 - 300_000)},"people":["you","daemon"],"followers":["you","daemon"],"seen":43,
                         "closed":{"at":\(now - 86_400_000 - 200_000),"by":"you","text":"`GET /clash` 多一个 **phone** 字段，三端照这个做"}},
                   "37":{"replies":1,"last":{"seq":42,"from":"ios-app","at":\(now - 240_000)},"people":["ios-app"],"followers":["ios-app"],"seen":35,"following":false,"title":"@you 订阅页的字段名还没定"},
                   "12":{"replies":3,"last":{"seq":20,"from":"web","at":\(now - 80_000_000)},"people":["web","you"],"followers":["you","web"],"seen":20,"following":true,"title":"订阅地址要不要带上 `token`？见 **clash-v0** 与 [说明](https://example.com)"}},
         \(chainList)
         "receipts":{"36":{"web":"ended","gate":"queued"},"38":{"android":"queued","ios-app":"delivered"}},
         "reads":{"31":["daemon"],"36":["ios-app"],"38":["ios-app"]},
         "taskStats":{"1":{"wakes":4,"chars":8210,"posts":6,"calls":19},"2":{"wakes":3,"chars":5120,"posts":4,"calls":12},"4":{"wakes":5,"chars":23400,"posts":7,"calls":41}},
         "notes":{"text":"接口\\n- GET /clash 多一个 phone：on、listening、links、problem\\n- links 里局域网在前，Tailscale 在后\\n\\n待办\\n- [ ] 文档里的地址跟着改（@web）\\n- [x] 手机上去掉 PROCESS-NAME 规则","at":\(now - 1_300_000),"by":"daemon"},
         "folder":"\(folder)",
         "tasks":[
          {"n":1,"topic":31,"title":"定下订阅接口","state":"done","owner":"daemon","by":"you","createdAt":\(now - 90_000_000),"updatedAt":\(now - 86_000_000),"note":"GET /clash 多一个 phone，写进置顶笔记了"},
          {"n":2,"topic":34,"title":"Mac 上的订阅卡片","detail":"局域网和 Tailscale 两个地址，局域网在前","state":"doing","owner":"mac-app","by":"daemon","createdAt":\(now - 86_000_000),"updatedAt":\(now - 1_500_000),"after":[1]},
          {"n":3,"topic":38,"title":"手机上去掉 PROCESS-NAME 规则","state":"done","owner":"daemon","by":"daemon","createdAt":\(now - 80_000_000),"updatedAt":\(now - 300_000)},
          {"n":4,"topic":37,"title":"iPhone 的订阅页","state":"blocked","owner":"ios-app","by":"you","createdAt":\(now - 70_000_000),"updatedAt":\(now - 600_000),"after":[1],"note":"等字段名：links 是数组还是对象"},
          {"n":5,"topic":25,"title":"文档里的地址跟着改","detail":"docs/clash-v0.md 的 §4 和 README","state":"todo","owner":"web","by":"you","createdAt":\(now - 900_000),"updatedAt":\(now - 900_000)},
          {"n":6,"title":"用真的 Stash 和 Clash 各拉一次配置","state":"todo","by":"daemon","createdAt":\(now - 600_000),"updatedAt":\(now - 600_000),"after":[2,4]},
          {"n":7,"topic":28,"title":"安卓的订阅页","state":"todo","owner":"android","by":"you","createdAt":\(now - 500_000),"updatedAt":\(now - 500_000),"after":[1,4]}],
         "claims":[
          {"handle":"daemon","paths":["packages/daemon/src/clash/phone.ts","packages/daemon/tests/clashPhone.test.ts","docs/clash-v0.md"],"why":"给 phone 加 problem 字段","at":\(now - 600_000),"until":\(now + 1_500_000)},
          {"handle":"mac-app","paths":["packages/mac-app/Sources/Settings/ClashCard.swift"],"at":\(now - 300_000),"until":\(now + 2_400_000)}]}
        """)
    }

    /// Demo mutually paired peer nodes (`#6064`, `-uiDemoScreen roomaddpeers`).
    static let peers: [RoomPeer] = [
        RoomPeer(
            id: "peer-studio-mini",
            name: "studio-mini",
            kind: "mac",
            online: true,
            terminals: [
                RoomPeerTerminal(id: "rt-build", name: "build-pipeline", harness: "claude-code", workdir: "/Users/me/Projects/AgentSwitch", status: .working, model: "claude-opus-5-5"),
                RoomPeerTerminal(id: "rt-audit", name: "security-audit", harness: "codex", workdir: "/Users/me/Projects/Infra", status: .idle, model: "gpt-6-luna"),
            ]
        ),
        RoomPeer(id: "peer-linux-box", name: "linux-box", kind: "linux", online: false, terminals: []),
    ]

    /// 等你处理, as `GET /rooms/attention` would give it.
    static var attention: [RoomAttentionItem] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if screen == "roomspreview" {
            let made: RoomAttention = decode("""
            {"items":[
              {"room":"\(roomId)","roomName":"接口联调","kind":"question","handle":"ios-app","seq":37,"task":4,"text":"@you 这段配置对吗：\\n```yaml\\nlinks: [lan, tailscale]\\n```","at":\(now - 600_000)}]}
            """)
            return made.items
        }
        let made: RoomAttention = decode("""
        {"items":[
          {"room":"\(roomId)","roomName":"接口联调","kind":"permission","handle":"ios-app","terminal":"t-ios-app","text":"","at":\(now - 60_000)},
          {"room":"\(roomId)","roomName":"接口联调","kind":"question","handle":"ios-app","seq":37,"task":4,"text":"@you 订阅页的字段名还没定，links 是数组还是对象？定了我接着做。","at":\(now - 600_000)},
          {"room":"\(roomId)","roomName":"接口联调","kind":"blocked","handle":"ios-app","task":4,"topic":37,"text":"iPhone 的订阅页：等字段名：links 是数组还是对象","at":\(now - 610_000)},
          {"room":"c1b2c3d4e5","roomName":"文档整理","kind":"rounds","text":"7","at":\(now - 1_800_000)}]}
        """)
        return made.items
    }

    static let folder = "/Users/me/.agentswitch/room-files/\(roomId)"

    /// The room's shared folder (`roomfiles`), as `GET /rooms/:id/files` would give it.
    static var files: RoomFiles {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return decode("""
        {"folder":"\(folder)","files":[
          {"path":"mihomo-check.md","size":4812,"modifiedAt":\(now - 130_000)},
          {"path":"shots/stash-profile.png","size":1843200,"modifiedAt":\(now - 1_200_000)},
          {"path":"shots/clash-rules.png","size":962560,"modifiedAt":\(now - 1_260_000)},
          {"path":"phone-config/stash.yaml","size":18432,"modifiedAt":\(now - 5_400_000)},
          {"path":"phone-config/clash.yaml","size":17920,"modifiedAt":\(now - 5_460_000)},
          {"path":"api-notes.md","size":731,"modifiedAt":\(now - 86_400_000 - 500_000)},
          {"path":"old/process-name-rules.patch","size":212,"modifiedAt":\(now - 4 * 86_400_000)}],"more":false}
        """)
    }

    /// The topics the user follows in every room (the Rooms list's 「话题」, user #782): made up.
    static var followedTopics: [RoomFollowedTopic] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // As the Mac sends them (lead #2362): the members' faces and avatars, the user's name.
        func face(_ handle: String, _ rows: String, _ color: Int) -> RoomTopicFace {
            let avatar = try? JSONDecoder().decode(RoomAvatar.self, from: Data(DemoAvatars.seat(handle).utf8))
            return RoomTopicFace(handle: handle, kind: "session", face: RoomFace(rows: rows.split(separator: " ").map(String.init), color: color), avatar: avatar)
        }
        let you = RoomTopicFace(handle: "you", kind: "user", name: "小林", saysName: true)
        let daemon = face("daemon", "#.#.# .###. ##.## .###. #.#.#", 0)
        let macApp = face("mac-app", "##.## #...# ..#.. #.#.# .###.", 2)
        return [
            RoomFollowedTopic(room: roomId, roomName: "接口联调", n: 34, title: "@daemon `links` 里局域网和 Tailscale 的顺序固定吗？", replies: 4,
                              last: .init(seq: 41, from: "daemon", at: now - 120_000, text: "对，只有局域网那条。卡片上照有几条画几条就行。"), unseen: true,
                              recent: [.init(seq: 40, from: "mac-app", text: "好。那 Tailscale 没开的时候，`links` 里就只有一条？", at: now - 300_000),
                                       .init(seq: 41, from: "daemon", text: "对，只有局域网那条。卡片上照有几条画几条就行。", at: now - 120_000)],
                              status: RoomTopicStatus(n: 2, title: "Mac 上的订阅卡片", state: .doing, owner: "mac-app"), faces: [macApp, daemon]),
            RoomFollowedTopic(room: "b1b2c3d4e5", roomName: "demo-app 发布", n: 9, title: "迁移脚本先在测试库跑一遍", replies: 2,
                              last: .init(seq: 11, from: "you", at: now - 3_900_000, text: "好，跑完我再看。"),
                              recent: [.init(seq: 10, from: "daemon", text: "测试库跑完了，**没有报错**。", at: now - 4_000_000),
                                       .init(seq: 11, from: "you", text: "好，跑完我再看。", at: now - 3_900_000)], faces: [daemon, you]),
            RoomFollowedTopic(room: roomId, roomName: "接口联调", n: 31, title: "@daemon 手机的订阅接口定了吗？", replies: 2,
                              last: .init(seq: 43, from: "you", at: now - 86_400_000 - 300_000, text: "好，就这么定。"), closed: true,
                              recent: [.init(seq: 42, from: "daemon", text: "定了，`phone` 里四个字段。", at: now - 86_400_000 - 400_000),
                                       .init(seq: 43, from: "you", text: "好，就这么定。", at: now - 86_400_000 - 300_000)], faces: [daemon, you]),
        ]
    }

    /// A sample topic whole, by the message it hangs from: that message first, then its replies.
    static func topicThread(_ n: Int) -> [RoomMessage] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let root = detail(roomId)?.message(n)
        let replies: [RoomMessage]
        switch n {
        case 34:
            replies = [
                RoomMessage(seq: 35, from: "daemon", to: ["mac-app"], text: "固定，**局域网在前**。", at: now - 1_380_000, task: 1, topic: 34, alsoRoom: true),
                RoomMessage(seq: 40, from: "mac-app", to: ["daemon"], text: "好。那 Tailscale 没开的时候，`links` 里就只有一条？", at: now - 300_000, topic: 34),
                RoomMessage(seq: 41, from: "daemon", to: ["mac-app"], text: "对，只有局域网那条。卡片上照有几条画几条就行。", at: now - 120_000, topic: 34),
            ] + (detail(roomId)?.message(39).map { [$0] } ?? [])   // answered in the room (user #724)
              // `roomrefs…`: a `#n` in the topic to one in the room's talk, and one to its own (lead #1582).
              + (screen?.hasPrefix("roomrefs") == true ? [RoomMessage(seq: 46, from: "mac-app", to: ["daemon"], text: "接口见 #32，顺序见上面 #40。", at: now - 60_000, topic: 34)] : [])
        case 33:
            replies = [44, 45].compactMap { detail(roomId)?.message($0) }
        case 31:
            replies = [
                RoomMessage(seq: 42, from: "daemon", to: ["you"], text: "@you 定了，`GET /clash` 多一个 `phone` 字段。", at: now - 86_400_000 - 400_000, topic: 31),
                RoomMessage(seq: 43, from: "you", to: ["daemon"], text: "好，三端照这个做。", at: now - 86_400_000 - 300_000, topic: 31),
            ]
        default: replies = []
        }
        return ((root.map { [$0] } ?? []) + replies).sorted { $0.seq < $1.seq }
    }

    /// A file of the sample room's shared folder as the room's file route would give it: a made-up screenshot for a
    /// picture, a few lines for the rest; nil for a file elsewhere on the Mac.
    static func bytes(_ path: String) -> Data? {
        // A picture a member names from its own folder (§9.3).
        guard let under = RoomFiles.relative(path, in: folder) else { return RoomMessage.isPicture(path) ? DemoData.picture(1) : nil }
        if RoomMessage.isPicture(path) { return DemoData.picture(under.contains("clash") ? 1 : 0) }
        return Data("# \(RoomMessage.fileName(path))\n\nStash 和 Clash 各拉了一次配置，都用真的 mihomo 内核验过：规则 412 条，没有 PROCESS-NAME。\n".utf8)
    }

    /// A member's turn on its card (`roomturn`: @daemon at work; `roomturnfailed`: its turn ended on an error;
    /// `roomcardremote`: @linux-worker cross-node Thinking + Retry): its terminal now and its record, made up.
    static func turn(_ handle: String) -> (info: TerminalInfo, record: SessionRecord)? {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func ago(_ seconds: Int64) -> Int64 { now - seconds * 1000 }
        if handle == "linux-worker" {
            let info = TerminalInfo(id: "rt-1", harness: "codex", cwd: "/Users/me/Projects/AgentSwitch/packages/linux-worker",
                                    model: "gpt-6-luna", name: "linux-worker", status: .idle, createdAt: ago(1800), lastOutputAt: ago(15),
                                    agentSessionId: "s-remote", modelNow: "gpt-6-luna", effort: "high", sets: true)
            let summary: SessionSummary = decode("""
            {"harness":"codex","id":"s-remote","cwd":"/Users/me/Projects/AgentSwitch/packages/linux-worker","title":"远端构建检查","lastText":"","updatedAt":\(ago(15)),"active":true}
            """)
            let items = [
                RecordItem(id: "r1", kind: .user, at: ago(95), text: "@linux-worker 检查一下 studio-mini 上跨节点代理路由和 ETag 304 响应。"),
                RecordItem(id: "r2", kind: .work, at: ago(80), seconds: 18, steps: [
                    RecordStep(kind: .think, text: "先跑 federation 集成测试，再核对 `/rooms/:id/seats/:handle/record` 的 304 缓存头。"),
                    RecordStep(kind: .run, text: "npm test -- roomFederation"),
                ]),
                RecordItem(id: "r3", kind: .answer, at: ago(30), text: "代理路由测试全部通过，上一轮上报结果时上游返回 502，点 Retry 可继续。"),
            ]
            return (info, SessionRecord(session: summary, items: items, rev: "demo-remote"))
        }
        guard handle == "daemon" else { return nil }
        let failed = screen == "roomturnfailed"
        let info = TerminalInfo(id: "a1b2c3d4", harness: "claude-code", cwd: "/Users/me/Projects/AgentSwitch/packages/daemon", name: "daemon",
                                status: failed ? .idle : asks ? .waiting : .working, createdAt: ago(3600), lastOutputAt: ago(2), agentSessionId: "s-daemon",
                                permissions: asks ? [TerminalPermission(id: "p1", tool: "Bash", summary: "Bash: npm publish --tag next", at: ago(20))] : [],
                                activity: failed || asks ? nil : TerminalActivity(tool: "Bash", target: "npm test -- clash", note: "Run the clash tests"),
                                statusSince: ago(failed ? 30 : 74), progress: nil)
        let summary: SessionSummary = decode("""
        {"harness":"claude-code","id":"s-daemon","cwd":"/Users/me/Projects/AgentSwitch/packages/daemon","title":"订阅接口","lastText":"","updatedAt":\(ago(2)),"active":true}
        """)
        var items = [
            RecordItem(id: "900", kind: .answer, at: ago(400), text: "接口定了，@mac-app @ios-app 可以开始了。"),
            RecordItem(id: "1000", kind: .user, at: ago(80), text: "@daemon `GET /clash` 的 phone 里 links 为空时，手机上该显示什么？顺便补上测试。"),
            RecordItem(id: "1100", kind: .work, at: ago(76), seconds: failed ? 41 : 0, steps: [
                RecordStep(kind: .think, text: "links 为空有两种：还没开监听，和开了但没有设备连过。前者 `listening` 是 false，后者是 true；手机按这个分开说。"),
                RecordStep(kind: .read, text: "packages/daemon/src/clash/phone.ts"),
                RecordStep(kind: .search, text: "listening"),
                RecordStep(kind: .edit, text: "packages/daemon/src/clash/phone.ts", added: 6, removed: 1),
                RecordStep(kind: .edit, text: "packages/daemon/tests/clashPhone.test.ts", added: 24, removed: 0),
            ]),
        ]
        if !failed {
            items.append(RecordItem(id: "1200", kind: .answer, at: ago(20), text: "两种情况分开了：没开监听时 `problem` 写明原因，开了没人连时 `links` 是空数组。正在跑测试。"))
        }
        return (info, SessionRecord(session: summary, items: items, rev: "demo"))
    }

    /// Demo remote seat model & effort catalog (`roomcardremote`, `#6229`).
    static func remoteModels(_ handle: String) -> RemoteSeatModels? {
        guard handle == "linux-worker" else { return nil }
        return RemoteSeatModels(
            terminal: turn(handle)?.info,
            models: [
                "codex": [
                    TerminalModelOption(id: "gpt-6-luna", name: "GPT-6 Luna", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high"),
                    TerminalModelOption(id: "gpt-6-sol", name: "GPT-6 Sol", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
                ],
            ],
            defaults: ["codex": "gpt-6-luna"],
            efforts: ["codex": ["low", "medium", "high", "xhigh"]],
            effortDefaults: ["codex": "high"]
        )
    }

    private static func decode<T: Decodable>(_ text: String) -> T {
        // Made up here: a mistake in it is a mistake in this file.
        try! JSONDecoder().decode(T.self, from: Data(text.utf8))
    }
}
#endif

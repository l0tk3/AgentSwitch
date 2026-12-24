import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

/// Dual-theme (Classic + Pixel) visual verification for `#5333`:
/// inline Markdown rendering in topic lists/previews and `Channel` badge replacing `群里`.
@MainActor
final class RoomTopicsPreviewTests: XCTestCase {
    func testTopicListAndPanelRenderMarkdownAndChannelBadgeInClassicAndPixel() throws {
        let shotsDir = ProcessInfo.processInfo.environment["AGENTSWITCH_TOPICS_SHOTS"]
        let savedAppearance = UserDefaults.standard.object(forKey: InterfaceLook.key)
        defer {
            if let savedAppearance { UserDefaults.standard.set(savedAppearance, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
        }

        let room = Self.sampleRoom()
        let model = RoomsModel()
        model.show(demo: [], room: room)
        model.topicList = true
        model.show(demoFollowed: Self.sampleFollowed())

        for (look, name) in [(InterfaceLook.classic, "classic"), (InterfaceLook.pixel, "pixel")] {
            UserDefaults.standard.set(look.rawValue, forKey: InterfaceLook.key)
            let appearance = NSAppearance(named: .aqua)

            // Side-by-side: channel Topic List panel (left) + open Topic Panel with `Channel` message badge (right).
            let topicPanelModel = RoomsModel()
            topicPanelModel.show(demo: [], room: room)
            topicPanelModel.topicList = true
            topicPanelModel.showTopic(demo: 10, thread: room.messages.filter { $0.seq == 10 || $0.seq == 11 || $0.seq == 12 })

            let combined = HStack(spacing: 1) {
                RoomTopicListPanel(model: model, room: room)
                    .frame(width: 380, height: 520)
                Rectangle().fill(Look.line).frame(width: 1)
                RoomTopicPanel(model: topicPanelModel, room: room, n: 10)
                    .frame(width: 440, height: 520)
            }
            .environment(\.interfaceLook, look)
            .background(Look.ground)

            try render(
                combined,
                size: NSSize(width: 822, height: 520),
                appearance: appearance,
                to: shotsDir.map { URL(fileURLWithPath: $0).appendingPathComponent("topics-5333-\(name).png") }
            )

            // Topics page (`RoomTopicsPage`) with Markdown titles & replies.
            let page = RoomTopicsPage(model: model)
                .frame(width: 720, height: 460)
                .environment(\.interfaceLook, look)
                .background(Look.ground)

            try render(
                page,
                size: NSSize(width: 720, height: 460),
                appearance: appearance,
                to: shotsDir.map { URL(fileURLWithPath: $0).appendingPathComponent("topics-page-5333-\(name).png") }
            )
        }
    }

    private static func sampleRoom() -> Room {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let seatsJSON = String(data: try! JSONSerialization.data(withJSONObject: RoomTopicDesign.seatsRaw), encoding: .utf8)!
        let json = """
        {"room":{"id":"dev","name":"AgentSwitch 开发组","topic":"v1.5.37","paused":false,"lastSeq":20,"readSeq":10},
         "seats":\(seatsJSON),
         "messages":[
           {"seq":10,"from":"you","to":["agy"],"text":\(RoomTopicDesign.j("@agy 请审 `next-1.5.36` 顶部 **3 笔**提交 `20e25adc`..`d2b147da` 与 [spec](https://example.com)")),"at":\(now - 300_000)},
           {"seq":11,"from":"daemon","to":["you"],"text":\(RoomTopicDesign.j("审完放行 `20e25adc`，*零越界*。")),"at":\(now - 240_000),"replyTo":10},
           {"seq":12,"from":"mac-app","to":["you"],"text":\(RoomTopicDesign.j("Mac 侧已补 `DispatchMarkdown.preview` 与 **Channel** 标签。")),"at":\(now - 120_000),"topic":10,"alsoRoom":true},
           {"seq":14,"from":"daemon","to":["mac-app"],"text":\(RoomTopicDesign.j("@mac-app 请续审第 5 笔 `91465028`（分支 `sec-p0`，接 `a5f9fd11`，`$AGENTSWITCH_HOME` 远端全锁）")),"at":\(now - 60_000)},
           {"seq":15,"from":"mac-app","to":["daemon"],"text":\(RoomTopicDesign.j("已核对 `RoomTopicLists.swift` 并跑过单测。")),"at":\(now - 30_000),"replyTo":14}
         ],
         "receipts":{},"reads":{},"notes":null,"folder":"/tmp/dev","tasks":[],"claims":[],
         "topics":{
           "10":{"recent":[{"seq":12,"from":"mac-app","text":\(RoomTopicDesign.j("Mac 侧已补 `DispatchMarkdown.preview` 与 **Channel** 标签。")),"at":\(now - 120_000),"files":0}],
                 "following":true,"replies":2,"last":{"seq":12,"from":"mac-app","at":\(now - 120_000)},"people":["you","daemon","mac-app"],"followers":["you"],"seen":10},
           "16":{"recent":[],"following":true,"replies":3,"last":{"seq":19,"from":"daemon","at":\(now - 900_000)},"people":["you","daemon"],
                 "closed":{"at":\(now - 900_000),"by":"daemon","text":\(RoomTopicDesign.j("`/login` 已补 `expiresAt`（见 **docs**）"))},
                 "title":\(RoomTopicDesign.j("排查 `login` 回调 **失效…")),
                 "followers":["you"],"seen":19}
         },
         "threads":{
           "14":{"recent":[{"seq":15,"from":"mac-app","text":\(RoomTopicDesign.j("已核对 `RoomTopicLists.swift` 并跑过单测。")),"at":\(now - 30_000),"files":0}],
                 "following":true,"replies":1,"last":{"seq":15,"from":"mac-app","at":\(now - 30_000)},"people":["daemon","mac-app"]}
         }}
        """
        return try! JSONDecoder().decode(Room.self, from: Data(json.utf8))
    }

    private static func sampleFollowed() -> [FollowedTopic] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return [
            FollowedTopic(
                room: "dev",
                roomName: "AgentSwitch 开发组",
                n: 10,
                title: "@agy 请审 `next-1.5.36` 顶部 **3 笔**提交 `20e25adc`..`d2b14…",
                replies: 2,
                last: .init(seq: 12, from: "mac-app", at: now - 120_000, text: "已补 `DispatchMarkdown.preview`"),
                unseen: true,
                recent: [
                    .init(seq: 12, from: "mac-app", text: "Mac 侧已补 `DispatchMarkdown.preview` 与 **Channel** 标签，详见 [文档](https://example.com)。", at: now - 120_000),
                ]
            ),
        ]
    }

    private func render<V: View>(_ view: V, size: NSSize, appearance: NSAppearance?, to file: URL?) throws {
        let host = NSHostingView(rootView: view)
        host.appearance = appearance
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.bounds.width, 0)
        XCTAssertGreaterThan(host.bounds.height, 0)

        if let file {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: file)
        }
        window.close()
    }
}

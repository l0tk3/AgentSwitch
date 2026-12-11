#if os(macOS)
import AgentSwitchLive
import AgentSwitchLiveUI
import AppKit
import SwiftUI
import XCTest

/// Renders the Live Activity's views to PNG for a look before a phone does (`AGENTSWITCH_RENDER_DIR=<dir> swift test
/// --filter LiveRenderTests`; also the showcase's, docs/showcase/build.sh). The island's regions are laid out the way
/// the expanded and compact island place them, black on a clear margin; the lock screen card on a busy background
/// standing in for a wallpaper.
@MainActor
final class LiveRenderTests: XCTestCase {
    private static let now = Date()

    static let states: [(String, LiveState)] = [
        ("routing", LiveState(rows: [.init(id: "a", title: "总结一下 AgentSwitch 最近的改动", step: "选择模型", model: nil,
                                             startedAt: now.addingTimeInterval(-8), needsYou: false, doing: "Route")], running: 1, waiting: 0)),
        ("running3", LiveState(rows: [
            .init(id: "a", title: "修 AgentSwitch 的 bug", step: "第 2 步：运行 npx vitest run tests/projects.test.ts", model: "Opus 5.5",
                  startedAt: now.addingTimeInterval(-640), needsYou: false),
            .init(id: "b", title: "整理下载目录", step: "交给 DeepSeek Flash", model: "DeepSeek Flash", startedAt: now.addingTimeInterval(-40), needsYou: false),
            .init(id: "c", title: "登录 x.com 看通知", step: "在用工具 browser_navigate", model: "Sonnet 4.6", startedAt: now.addingTimeInterval(-15), needsYou: false),
        ], running: 3, waiting: 0)),
        ("needsYou", LiveState(rows: [
            .init(id: "a", title: "登录财务平台", step: "短信验证码是多少？", model: "Sonnet 4.6", startedAt: now.addingTimeInterval(-95), needsYou: true,
                  doing: "Answer"),
            .init(id: "b", title: "修 AgentSwitch 的 bug", step: "第 2 步：交给 Opus 5.5", model: "Opus 5.5", startedAt: now.addingTimeInterval(-640), needsYou: false),
        ], running: 1, waiting: 1)),
        ("terminal", LiveState(rows: [
            .init(id: "a", title: "fix-login", step: "Bash: npm test -- --watch=false", model: "Claude Code",
                  startedAt: now.addingTimeInterval(-42), needsYou: true, doing: "Allow?"),
            .init(id: "b", title: "整理下载目录", step: "交给 DeepSeek Flash", model: "DeepSeek Flash", startedAt: now.addingTimeInterval(-40), needsYou: false),
        ], running: 1, waiting: 1)),
        ("rooms", chat(message: false, waits: false)),
        ("roomsWaiting", chat(message: false, waits: true)),
        ("roomsOnly", LiveState(rows: [], running: 0, waiting: 0, rooms: Array(chat(message: false, waits: false).roomList))),
        ("message", chat(message: true, waits: false)),
    ]

    /// The rooms on the island (user #418): made-up rooms and members.
    static func chat(message: Bool, waits: Bool) -> LiveState {
        func face(_ handle: String, _ bits: Int, _ color: Int) -> LiveState.Avatar { .init(handle: handle, bits: bits, color: color) }
        let api = face("api", 0b01110_10101_11111_01010_10001, 2), web = face("web", 0b10001_01110_11011_01110_00100, 6)
        let docs = face("docs", 0b00100_01110_11111_10101_01010, 0), ops = LiveState.Avatar(handle: "ops", bits: nil, color: 8)
        let launch = LiveState.Room(id: "r1", name: "接口联调", unread: 3, forYou: true, working: 2,
                                    last: .init(from: "api", text: "登录接口改好了，@你 看一下返回的字段名要不要改成驼峰？顺便把错误码也对一下。", at: now.addingTimeInterval(-40), face: api),
                                    faces: [api, web, docs, ops])
        let docsRoom = LiveState.Room(id: "r2", name: "文档整理", unread: 1, questions: 1,
                                      last: .init(from: "docs", text: "目录分三级还是两级？", at: now.addingTimeInterval(-300), face: docs), faces: [docs])
        let release = LiveState.Room(id: "r3", name: "发版", unread: 0, last: .init(from: "you", text: "好的，今晚发", at: now.addingTimeInterval(-900), face: nil), faces: [ops, web])
        var rows: [LiveState.Row] = [
            .init(id: "b", title: "api-refactor", step: "运行 npm test", model: "Codex", startedAt: now.addingTimeInterval(-640), needsYou: false,
                  doing: "Run", seat: .init(room: "r1", roomName: "接口联调", face: api)),
            .init(id: "c", title: "整理下载目录", step: "交给 DeepSeek Flash", model: "DeepSeek Flash", startedAt: now.addingTimeInterval(-40), needsYou: false),
        ]
        if waits {
            rows.insert(.init(id: "a", title: "fix-login", step: "Bash: npm test -- --watch=false", model: "Claude Code", startedAt: now.addingTimeInterval(-42),
                              needsYou: true, doing: "Allow?", seat: .init(room: "r1", roomName: "接口联调", face: web)), at: 0)
        }
        return LiveState(rows: rows, running: 2, waiting: waits ? 1 : 0, rooms: [launch, docsRoom, release], message: message ? launch : nil)
    }

    private func renderDir() throws -> URL {
        guard let dir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_DIR"], !dir.isEmpty else {
            throw XCTSkip("set AGENTSWITCH_RENDER_DIR to render the Live Activity views")
        }
        return URL(fileURLWithPath: dir)
    }

    private func write<V: View>(_ view: V, _ name: String, to dir: URL) throws {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .dark))
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.nsImage, name)
        let rep = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("\(name).png"))
    }

    /// The status word and the count in Apple's title case (ui-v0 §7.2.7), as in the app; no rendering needed.
    func testTheWordsAreInTitleCase() {
        let state = { (name: String) in Self.states.first { $0.0 == name }!.1 }
        XCTAssertEqual(["running3", "needsYou"].map { LiveLook.word(state($0)) }, ["Busy", "Waiting"])
        XCTAssertEqual(LiveLook.others(state("running3")), "+2 More")
        XCTAssertNil(LiveLook.others(state("routing")))
    }

    /// The look rides with the state (docs/ui-v0.md §8): the classic look has its own two words, the pixel look's are
    /// untouched; a state saved before the look existed reads as the pixel one.
    func testTheStateCarriesTheLook() throws {
        let state = Self.states.first { $0.0 == "needsYou" }!.1
        XCTAssertFalse(state.isClassic)
        XCTAssertTrue(state.looking(classic: true).isClassic)
        XCTAssertEqual(state.looking(classic: true).looking(classic: false), state, "back to the pixel look, the state is as it was")
        XCTAssertNotEqual(state.looking(classic: true), state, "a change of look is a change of state: the activity is drawn again")
        XCTAssertEqual(LiveLook.word(state.looking(classic: true)), "Needs You")
        XCTAssertEqual(LiveLook.word(Self.states.first { $0.0 == "running3" }!.1.looking(classic: true)), "Working")
        let saved = try JSONEncoder().encode(state)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("classic"), "the pixel look adds nothing to the state")
        XCTAssertFalse(try JSONDecoder().decode(LiveState.self, from: saved).isClassic)
        let classic = try JSONDecoder().decode(LiveState.self, from: JSONEncoder().encode(state.looking(classic: true)))
        XCTAssertTrue(classic.isClassic)
    }

    /// Either side of the camera is cut at its edge on the phone: what each holds fits, in every state and both looks
    /// (2026-10-07, user: 灵动岛有点遮挡问题).
    @MainActor func testWhatIsBesideTheCameraFitsItsSide() {
        for (name, state) in Self.states + Self.states.map({ ("\($0.0)-classic", $0.1.looking(classic: true)) }) {
            let leading = NSHostingView(rootView: IslandLeading(state: state)).fittingSize.width
            let trailing = NSHostingView(rootView: IslandTrailing(state: state)).fittingSize.width
            XCTAssertLessThanOrEqual(leading, LiveLook.islandSide, "\(name): left of the camera")
            XCTAssertLessThanOrEqual(trailing, LiveLook.islandSide, "\(name): right of the camera")
        }
        // The longest words there are, whatever the states above happen to hold.
        for word in ["Needs You", "Incomplete", "Working", "Waiting"] {
            for mono in [false, true] {
                let font = mono ? NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold) : NSFont.systemFont(ofSize: 13, weight: .semibold)
                XCTAssertLessThanOrEqual((word as NSString).size(withAttributes: [.font: font]).width + 8, LiveLook.islandSide, word)
            }
        }
        // The clock's room holds an hour and more in either look's digits.
        for font in [NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium), NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)] {
            XCTAssertLessThanOrEqual(("8:88:88" as NSString).size(withAttributes: [.font: font]).width, LiveLook.islandClock)
        }
    }

    /// The lock screen gives a Live Activity about 160 pt; what is taller is cut at its top, the title line first
    /// (user #445). Every state, in both looks and when stale, fits at the card's width.
    @MainActor func testTheLockScreenCardFitsItsHeight() {
        // The longest message the phone sends (LiveSummary's 100 characters, a 20-character room, a 12-character handle).
        let face = LiveState.Avatar(handle: "abcdefghijkl", bits: 0b01110_10101_11111_01010_10001, color: 2)
        let long = LiveState.Room(id: "r9", name: String(repeating: "长", count: 20), unread: 99, forYou: true, questions: 3, working: 9,
                                  last: .init(from: "abcdefghijkl", text: String(repeating: "很长的一句话，", count: 15).prefix(100).description,
                                              at: Self.now, face: face), faces: [face, face, face, face])
        let longest = LiveState(rows: [], running: 9, waiting: 9, rooms: [long, long], message: long)
        let states = Self.states + [("longest", longest)]
        for (name, state) in states + states.map({ ("\($0.0)-classic", $0.1.looking(classic: true)) }) {
            for stale in [false, true] {
                let card = LockScreenCard(state: state, mac: "Studio Mac", stale: stale, linked: false).frame(width: LiveLook.lockWidth)
                let height = NSHostingView(rootView: card).fittingSize.height
                XCTAssertLessThanOrEqual(height, LiveLook.lockHeight, "\(name)\(stale ? " (stale)" : "")")
            }
        }
    }

    func testRenderEveryStateForALook() throws {
        let dir = try renderDir()
        // Each state in the pixel look, then in the classic one (`…-classic`).
        let both = Self.states + Self.states.map { ("\($0.0)-classic", $0.1.looking(classic: true)) }
        for (name, state) in both {
            try write(ExpandedIsland(state: state), "island-expanded-\(name)", to: dir)
            try write(CompactIsland(state: state), "island-compact-\(name)", to: dir)
            try write(LockScreen(state: state), "lock-\(name)", to: dir)
            // The minimal island's 37 pt circle, to see the mark clear of its edge.
            try write(IslandMinimal(state: state).frame(width: 37, height: 37).background(.black, in: Circle()).padding(12), "island-minimal-\(name)", to: dir)
        }
    }
}

/// The expanded island as WidgetKit lays it out: leading and trailing beside the camera, the bottom across; black,
/// with rounded ends. Each side is as wide as the phone gives it and cut there, as on the phone: drawn with all the
/// room there was, the pictures showed a word and a clock the phone had no room for.
private struct ExpandedIsland: View {
    let state: LiveState
    var body: some View {
        VStack(spacing: 6) {
            HStack(alignment: .center, spacing: 0) {
                IslandLeading(state: state).frame(width: Self.side, alignment: .leading).clipped()
                Spacer(minLength: 0)   // the camera
                IslandTrailing(state: state).frame(width: Self.side, alignment: .trailing).clipped()
            }
            .frame(height: 36)
            IslandBottom(state: state, linked: false)
        }
        .padding(.top, 12).padding(.horizontal, 14).padding(.bottom, 14)
        .frame(width: 372)
        .background(.black, in: RoundedRectangle(cornerRadius: 44, style: .continuous))
        .padding(12)
    }

    /// One side of the camera on a 402 pt phone (an iPhone 17 Pro's screenshot, 2026-10-07).
    static let side: CGFloat = 110
}

private struct CompactIsland: View {
    let state: LiveState
    var body: some View {
        HStack {
            IslandCompactLeading(state: state).padding(.leading, 8)
            Spacer(minLength: 126)   // the camera
            IslandCompactTrailing(state: state).padding(.trailing, 10)
        }
        .frame(width: 250, height: 37)
        .background(.black, in: Capsule())
        .padding(12)
    }
}

private struct LockScreen: View {
    let state: LiveState
    var body: some View {
        LockScreenCard(state: state, mac: "Studio Mac", stale: false, linked: false)
            .frame(width: 370, alignment: .leading)
            .background(LiveLook.background, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(16)
            .background(LinearGradient(colors: [.pink, .orange, .yellow, .teal], startPoint: .topLeading, endPoint: .bottomTrailing))
    }
}
#endif

#if DEBUG
import AgentSwitchMacCore
import AppKit
import SwiftUI

/// The menu bar's Live Activity for `-designPreview` (docs/design/implemented/mac-live.html): the capsule in each state
/// on a strip of menu bar, and the card in each state, from made-up terminals. Always dark, so drawn once.
@MainActor
enum LivePreview {
    static func render(into directory: URL) throws {
        let now = Date()
        let s = Samples(now: now)
        let bars: [(String, LivePresenter)] = [
            ("busy", presenter([s.summary], now: now)),
            ("busy-3", presenter([s.bug, s.downloads, s.browse], now: now)),
            ("waiting", presenter([s.terminal], now: now)),
            ("waiting-2", presenter([s.terminal, s.approval, s.bug], now: now)),
            ("done", ended(s.done, now: now)),
            ("incomplete", ended(s.failed, now: now)),
        ]
        for (name, p) in bars {
            try write(Bar(presenter: p, now: now), to: directory.appendingPathComponent("live-bar-\(name).png"))
        }
        let cards: [(String, LivePresenter)] = [
            ("busy-3", presenter([s.bug, s.downloads, s.browse], now: now)),
            ("terminal", presenter([s.terminal, s.bug], now: now)),
            ("approval", presenter([s.approval], now: now)),
            ("more", presenter([s.terminal, s.approval, s.bug, s.downloads, s.browse], now: now)),
            // docs/mesh-v0.md §5.2 跨节点的提醒: a request on another node this Mac uses, beside this Mac's own.
            ("node", presenter([s.onNode, s.terminal], now: now)),
            ("done", ended(s.done, now: now)),
            ("incomplete", ended(s.failed, now: now)),
        ]
        for (name, p) in cards {
            try write(Wall { LiveCard(presenter: p) }, to: directory.appendingPathComponent("live-card-\(name).png"))
        }
        // The island around the notch (LiveIsland.swift, user #333, #338, #340): a MacBook's notch, and a screen
        // without one; members in rooms, the rooms, a room's message for you.
        let islands: [(String, LivePresenter)] = [
            ("busy", presenter([s.seated(s.bug, "alpha", 0), s.downloads], now: now)),
            ("waiting", presenter([s.seated(s.terminal, "beta", 3), s.bug], now: now)),
            ("mixed", presenter([s.seated(s.terminal, "beta", 3), s.seated(s.bug, "alpha", 0), s.downloads], now: now, rooms: [s.launch, s.docs])),
            ("rooms", presenter([], now: now, rooms: [s.launch, s.docs])),
            ("message", message(s, now: now)),
            ("done", ended(s.done, now: now)),
        ]
        let screens: [(String, IslandMetrics)] = [("notch", IslandMetrics(notchWidth: 185, barHeight: 32)), ("bar", IslandMetrics(notchWidth: 0, barHeight: 24))]
        for (screen, metrics) in screens {
            for (name, p) in islands {
                try write(Top(presenter: p, metrics: metrics, open: false), to: directory.appendingPathComponent("live-island-\(screen)-\(name).png"))
                try write(Top(presenter: p, metrics: metrics, open: true), to: directory.appendingPathComponent("live-island-\(screen)-open-\(name).png"))
            }
        }
    }

    /// A room's message for you just came: seen once before it, then with it.
    private static func message(_ s: Samples, now: Date) -> LivePresenter {
        var p = LivePresenter()
        p.receive(LiveSnapshot(rows: [], now: now, rooms: [s.launchBefore]), at: now)
        p.receive(LiveSnapshot(rows: [], now: now, rooms: [s.launch]), at: now)
        return p
    }

    /// The top of a screen: the island hanging from it over a wallpaper, compact or open.
    private struct Top: View {
        let presenter: LivePresenter
        let metrics: IslandMetrics
        let open: Bool

        var body: some View {
            let island = IslandState()
            island.metrics = metrics
            island.shown = true
            island.hovered = open
            if open {
                let card = NSHostingView(rootView: LiveCard(presenter: presenter, inIsland: true).fixedSize(horizontal: false, vertical: true))
                island.cardHeight = card.fittingSize.height
            }
            if !metrics.hasNotch {
                let bar = NSHostingView(rootView: HStack(spacing: 10) { LiveMark(look: presenter.look); Text("Allow?").font(.system(size: 12, weight: .semibold)) })
                island.contentWidth = bar.fittingSize.width
            }
            return ZStack(alignment: .top) {
                LinearGradient(colors: [Color(red: 0.36, green: 0.42, blue: 0.58), Color(red: 0.13, green: 0.16, blue: 0.27)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Rectangle().fill(Color.black.opacity(0.18)).frame(height: metrics.barHeight)
                IslandView(presenter: presenter, island: island, still: true)
            }
            .frame(width: 520, height: open || presenter.isOpen ? 560 : 70)
        }
    }

    /// Seen once empty (the app's start), then with these rows: nothing counts as new, the card is drawn as opened.
    private static func presenter(_ rows: [LiveSnapshot.Row], now: Date, rooms: [LiveSnapshot.RoomLine] = []) -> LivePresenter {
        var p = LivePresenter()
        p.receive(LiveSnapshot(rows: rows, now: now, rooms: rooms), at: now)
        return p
    }

    /// A terminal seen at work, its turn ended a second ago: the result on show.
    private static func ended(_ end: LiveSnapshot.End, now: Date) -> LivePresenter {
        var p = LivePresenter()
        p.receive(LiveSnapshot(rows: [LiveSnapshot.Row(id: end.id, title: end.title, step: "", startedAt: now)], now: now), at: now)
        p.receive(LiveSnapshot(rows: [], ended: [end], now: now), at: now)
        return p
    }

    private static func write<V: View>(_ view: V, to file: URL) throws {
        let renderer = ImageRenderer(content: view.environment(\.interfaceLook, InterfaceLook.current))
        renderer.scale = 2
        guard let image = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path])
        }
        try png.write(to: file)
    }

    /// Made-up work (names, folders, commands), never the user's.
    private struct Samples {
        let now: Date
        var summary: LiveSnapshot.Row { .init(id: "k4", title: "总结一下这周的提交", step: "Bash: git log --since=1.week", model: "Claude Code", agent: "claude-code", startedAt: now - 8, doing: "Run") }
        var bug: LiveSnapshot.Row {
            .init(id: "k3", title: "修 AgentSwitch 的 bug", step: "Bash: npx vitest run tests/projects.test.ts", model: "Claude Code", agent: "claude-code", startedAt: now - 640, doing: "Run")
        }
        var downloads: LiveSnapshot.Row { .init(id: "k2", title: "整理下载目录", step: "Bash: ls ~/Downloads", model: "OpenCode", agent: "opencode", startedAt: now - 40, doing: "Run") }
        var browse: LiveSnapshot.Row { .init(id: "k5", title: "登录 x.com 看通知", step: "浏览器 · 打开 https://x.com", model: "Codex", agent: "codex", startedAt: now - 15, doing: "Web") }
        var terminal: LiveSnapshot.Row {
            .init(id: "k1", title: "fix-login", step: "Bash: npm test -- --watch=false", model: "Claude Code", agent: "claude-code",
                  startedAt: now - 42, needsYou: true, ask: .decide(id: "p1", tool: "Bash", target: "npm test -- --watch=false", place: "~/Projects/web"), doing: "Allow?")
        }
        var onNode: LiveSnapshot.Row {
            .init(id: "k9", title: "整理发布脚本", step: "Bash: ./release.sh --dry-run", model: "Codex", agent: "codex",
                  startedAt: now - 17, needsYou: true, ask: .decide(id: "p9", tool: "Bash", target: "./release.sh --dry-run", place: "~/Projects/site"), doing: "Allow?",
                  node: .init(id: "7c1e5a90b3d2", name: "Studio"))
        }
        var approval: LiveSnapshot.Row {
            .init(id: "k6", title: "登录 x.com 发一条动态", step: "浏览器 · 点击", model: "Claude Code", agent: "claude-code", startedAt: now - 130, needsYou: true,
                  ask: .decide(id: "a1", tool: "浏览器 · 点击", target: "发布按钮", place: "~/Projects/x-post"), doing: "Allow?")
        }
        static let faces: [RoomFace] = [
            RoomFace(rows: [".#.#.", "#####", "#.#.#", "#####", ".#.#."], color: 0), RoomFace(rows: ["#...#", ".###.", "##.##", ".###.", "#...#"], color: 2),
            RoomFace(rows: ["..#..", ".###.", "#####", ".#.#.", "#...#"], color: 6), RoomFace(rows: ["#.#.#", ".#.#.", "#.#.#", ".#.#.", "#.#.#"], color: 4),
        ]
        static let fox = RoomAvatar(pixel: nil, classic: .init(id: nil, emoji: "🦊", bg: 2))
        /// A row whose terminal sits in the room `Launch` as `handle`.
        func seated(_ row: LiveSnapshot.Row, _ handle: String, _ face: Int) -> LiveSnapshot.Row {
            .init(id: row.id, title: row.title, step: row.step, model: row.model, agent: row.agent, startedAt: row.startedAt, needsYou: row.needsYou, ask: row.ask, doing: row.doing, node: row.node,
                  seat: .init(room: "r1", roomName: "Launch", handle: handle, face: Self.faces[face], avatar: face == 3 ? Self.fox : nil))
        }
        var launch: LiveSnapshot.RoomLine {
            .init(id: "r1", name: "Launch", unread: 3, forYou: true, questions: 0, working: 2,
                  last: .init(seq: 42, from: "beta", text: "登录页的测试都过了，截图放在 shots/login.png。要我现在把它合进 main 吗？", at: now - 20, toYou: true, face: Self.faces[3], avatar: Self.fox),
                  faces: [.init(handle: "alpha", face: Self.faces[0], working: true), .init(handle: "beta", face: Self.faces[3], avatar: Self.fox, working: true), .init(handle: "gamma", face: Self.faces[1]), .init(handle: "delta", face: Self.faces[2])])
        }
        var launchBefore: LiveSnapshot.RoomLine {
            .init(id: "r1", name: "Launch", unread: 2, forYou: false, working: 2, last: .init(seq: 41, from: "alpha", text: "我先跑一遍测试", at: now - 120), faces: launch.faces)
        }
        var docs: LiveSnapshot.RoomLine {
            .init(id: "r2", name: "文档整理", unread: 1, forYou: false, questions: 1, working: 0,
                  last: .init(seq: 7, from: "gamma", text: "目录按年份分还是按项目分？", at: now - 300, toYou: true, face: Self.faces[1]),
                  faces: [.init(handle: "gamma", face: Self.faces[1])])
        }
        var done: LiveSnapshot.End { .init(id: "k2", title: "整理下载目录", line: "下载目录整理好了，一共四十二个文件，重复的放进了“重复”文件夹。", ok: true, at: now - 1) }
        var failed: LiveSnapshot.End { .init(id: "k7", title: "登录财务平台", line: "登录页一直打不开，代理连不上。", ok: false, at: now - 1) }
    }

    /// The right end of a menu bar over a dark wallpaper: the capsule, AgentSwitch's own item, the clock.
    private struct Bar: View {
        let presenter: LivePresenter
        let now: Date

        var body: some View {
            HStack(spacing: 15) {
                Spacer(minLength: 0)
                LiveCapsule(look: presenter.look, trail: presenter.trail, now: now)
                Image(nsImage: MenuBarGlyph.image(.ok)).renderingMode(.template).foregroundStyle(.white)
                Text("周二 9:41").font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
            }
            .padding(.horizontal, 14)
            .frame(width: 460, height: 44)
            .background(LinearGradient(colors: [Color(red: 0.23, green: 0.29, blue: 0.43), Color(red: 0.13, green: 0.16, blue: 0.27)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }

    private struct Wall<Content: View>: View {
        @ViewBuilder let content: Content

        var body: some View {
            content
                .padding(20)
                .background(LinearGradient(colors: [Color(red: 0.23, green: 0.29, blue: 0.43), Color(red: 0.07, green: 0.09, blue: 0.15)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }
}
#endif

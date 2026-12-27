import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import SwiftUI

/// The `Rooms` tab (docs/chatroom-v0.md §10; 2026-11-22, user: 空出来的放这个chatroom): the rooms on the Mac shown, the
/// one talked in last first — its name, who said the last thing and what, how many messages are not seen yet (amber
/// when one of them names the user) — and from each its page. `New` makes one. The list is read by the tabs' root
/// (MainTabs), often while this tab is on screen. In three groups that fold, as on the Mac (user #488, #492, #625):
/// `Mentions` (what waits on the user's hand, a row each — the 等你处理 entry that was in the bar —, then the rooms
/// with a message for the user and nothing else waiting in them), `Dispatch` (the desk), `Channels`; over them the
/// Topics entry, to the page of the topics the user follows (user #833).
struct RoomsTab: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @Environment(\.activeHoliday) private var activeHoliday
    @State private var path: [RoomRoute] = []
    /// The row tapped: lit until its page is gone again, then faded (user #620, as a system list does).
    @State private var held: RoomRoute?
    @State private var creating = false
    @State private var importing = false
    /// nil: no import; "": one on its way; else what it came to.
    @State private var importedSays: String?
    /// The import under way: what a late answer may still clear is its own, not a later one's.
    @State private var importRun: UUID?
    @AppStorage("rooms.fold.mentions") private var mentionsFolded = false
    @State private var mentionsExpanded = false
    @AppStorage("rooms.fold.dispatch") private var dispatchFolded = false
    @AppStorage("rooms.fold.topics") private var topicsFolded = false
    @AppStorage(RoomTopicEntry.key) private var topicEntry = RoomTopicEntry.both.rawValue

    var body: some View {
        let store = model.rooms
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if model.showsConnectionLine {
                        ConnectionBanner(kept: store.keptAt).padding(.horizontal, Theme.Space.l).padding(.bottom, Theme.Space.m)
                    }
                    if let error = store.error {
                        Text(error).font(.footnote).foregroundStyle(Theme.failed).padding(.horizontal, Theme.Space.l).padding(.bottom, Theme.Space.m)
                    }
                    if store.unsupported {
                        Text("这台 Mac 上的 AgentSwitch 还没有 Chat Room。请先在 Mac 上更新。").font(.footnote).foregroundStyle(.secondary)
                            .padding(.horizontal, Theme.Space.l).padding(.top, 40)
                    } else if store.list != nil && store.rooms.isEmpty {
                        EmptyStateView(glyph: "#", symbol: "bubble.left.and.bubble.right", title: "No Channels", message: "点右上角新建频道，把正在运行的会话拉进来。")
                    }
                    groups(store)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Theme.Space.m)
            }
            .background { ChristmasPageBackground() }
            .christmasTopAtmosphere()
            .safeAreaInset(edge: .top, spacing: 0) { HairRule() }
            .navigationTitle("Rooms")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ChristmasToolbarBadge(active: activeHoliday.decorationsActive)
                ToolbarItem(placement: .principal) { MacTabTitle(title: "Rooms") }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("New Channel", systemImage: "plus") { creating = true }
                        // A room exported from a node (`.agentswitch-room.zip`), made a new room on this one (chatroom-v0 §13.5).
                        Button("Import Archive…", systemImage: "square.and.arrow.down") { importing = true }
                            .disabled(importedSays == "")
                    } label: {
                        if look.isClassic { Image(systemName: "plus") } else { Text("New").mono(15, weight: .medium) }
                    }
                    .accessibilityLabel("New")
                    .disabled(store.list == nil || store.unsupported)
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.zip]) { result in
                guard case .success(let url) = result else { return }
                importRoom(url)
            }
            .alert("Imported", isPresented: Binding(get: { (importedSays ?? "").isEmpty == false }, set: { if !$0 { importedSays = nil } }), presenting: importedSays) { _ in
                Button("OK", role: .cancel) {}
            } message: { text in Text(text) }
            .navigationDestination(for: RoomRoute.self) { route in
                switch route {
                case .room(let id, let open): RoomPage(id: id, detail: Self.sample(id), open: open)
                case .attention: RoomAttentionPage { path.append($0) }
                case .topics: RoomTopicsPage { route in open(route) }.followsLook()
                }
            }
            .refreshable { await store.refresh(model.api) }
            .onAppear {
                openRequested()
                #if DEBUG
                if DemoRooms.isDemo, DemoRooms.screen == "roomnew" { creating = true }
                if DemoRooms.isDemo, DemoRooms.screen == "roomattention" { path = [.attention] }
                if DemoRooms.isDemo, ["topics", "topicsclosed"].contains(DemoRooms.screen) { path = [.topics] }
                #endif
            }
            .onChange(of: model.openRoomRequest) { openRequested() }
            .onChange(of: path) { _, now in
                // Faded once the list is back in view (the page slides off it first).
                guard let gone = held, !now.contains(gone) else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    if held == gone, !path.contains(gone) { withAnimation(.easeOut(duration: 0.4)) { held = nil } }
                }
            }
            // Another Mac: its rooms, from the list.
            .onChange(of: model.profile?.fingerprint) { path = []; importedSays = nil; importRun = nil; mentionsExpanded = false }
        }
        .sheet(isPresented: $creating) {
            RoomSessionsSheet(purpose: .create) { made in path = [.room(made)] }.followsLook()
        }
    }

    @ViewBuilder
    private func groups(_ store: RoomsStore) -> some View {
        let mentions = Self.mentions(store)
        let desks = store.rooms.filter(\.desk), topics = store.rooms.filter { !$0.desk }
        // The topics the user follows in every room, on a page of their own (user #833), unless Settings say only the
        // room bar's button.
        if store.list != nil, !store.unsupported, RoomTopicEntry.load(topicEntry).list {
            card(Button { open(.topics) } label: { RoomTopicsEntryRow(count: store.topics.filter(\.hasNews).count) }
                .buttonStyle(RowPressStyle(held: held == .topics)))
                .padding(.bottom, Theme.Space.s)
        }
        if !mentions.isEmpty {
            let canCollapse = mentions.count > RoomMentionsLimit.defaultVisible
            let sliced = RoomMentionsLimit.slice(mentions, expanded: mentionsExpanded)
            RoomGroupHead(title: "Mentions", count: mentions.count, hot: true, folded: $mentionsFolded)
            if !mentionsFolded {
                card(VStack(spacing: 0) {
                    ForEach(Array(sliced.shown.enumerated()), id: \.element.id) { i, item in
                        Button { open(item.route) } label: { RoomMentionRow(item: item, last: !canCollapse && i == sliced.shown.count - 1) }
                            .buttonStyle(RowPressStyle(held: held == item.route))
                    }
                    if canCollapse {
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { mentionsExpanded.toggle() }
                        } label: {
                            HStack(spacing: 6) {
                                Text(mentionsExpanded ? "Show Less" : "Show \(sliced.hidden) More")
                                    .font(look.isClassic ? .system(size: 13.5, weight: .medium) : .system(size: 12.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(look.isClassic ? Theme.signal : Theme.secondaryInk)
                                LookGlyph(glyph: mentionsExpanded ? "▴" : "▾", symbol: mentionsExpanded ? "chevron.up" : "chevron.down", size: 11)
                                    .foregroundStyle(look.isClassic ? Theme.signal : Theme.secondaryInk)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, Theme.Space.l)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RowPressStyle(held: false))
                    }
                })
            }
        }
        if !desks.isEmpty {
            RoomGroupHead(title: "Dispatch", count: desks.reduce(0) { $0 + $1.unread }, hot: desks.contains(where: \.forYou), folded: $dispatchFolded)
            if !dispatchFolded { card(rows(desks)) }
        }
        // The rooms themselves (user #782: 原来的 Topics 组改名 Channels).
        if !topics.isEmpty {
            RoomGroupHead(title: "Channels", count: topics.reduce(0) { $0 + $1.unread }, hot: topics.contains(where: \.forYou), folded: $topicsFolded)
            if !topicsFolded { card(rows(topics)) }
        }
    }

    private func rows(_ rooms: [RoomSummary]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rooms.enumerated()), id: \.element.id) { index, room in
                Button { open(.room(room.id)) } label: { RoomListRow(room: room, index: index, last: index == rooms.count - 1) }
                    .buttonStyle(RowPressStyle(held: held == .room(room.id)))
                    // Pinned to the top for every device (the service keeps it and the order); not the desk, first anyway.
                    .contextMenu {
                        if !room.desk {
                            Button(room.pinned ? "Unpin" : "Pin to Top", systemImage: room.pinned ? "pin.slash" : "pin") { pin(room, !room.pinned) }
                        }
                    }
            }
        }
    }

    /// A group's rows on a card that floats on the page: a grouped list's card in the classic look, a deck with a
    /// frame and a hard shadow in the pixel look (docs/ui-v0.md §9.2, user #644).
    private func card(_ rows: some View) -> some View {
        // The classic card's round corners keep a lit first or last row in.
        rows.clipShape(RoundedRectangle(cornerRadius: look.isClassic ? 12 : 0, style: .continuous)).deck()
    }

    /// A row's page, the row kept lit until it is gone again.
    private func open(_ route: RoomRoute) {
        held = route
        path.append(route)
    }

    /// What waits on the user's hand, a row each, then the rooms with a message for the user and nothing else waiting
    /// in them (as the Mac's `Mentions`).
    static func mentions(_ store: RoomsStore) -> [RoomMentionItem] {
        let waiting = store.attention.filter { $0.kind != .rounds }.map { item in
            RoomMentionItem(id: item.id, roomId: item.room, room: item.roomName, line: item.line, urgent: item.urgent, route: .room(item.room, RoomAttentionPage.where(item)))
        }
        let held = Set(waiting.map(\.roomId))
        let said = store.rooms.filter { $0.forYou && $0.unread > 0 && !held.contains($0.id) }.map { room in
            RoomMentionItem(id: "said|\(room.id)", roomId: room.id, room: room.name, line: room.lastLine, urgent: false, route: .room(room.id))
        }
        return RoomMentionsLimit.ordered(waiting + said, isUrgent: \.urgent)
    }

    /// The sample screens' room; nil with a real Mac.
    private static func sample(_ id: String) -> RoomDetail? {
        #if DEBUG
        return DemoRooms.detail(id)
        #else
        return nil
        #endif
    }

    private func pin(_ room: RoomSummary, _ on: Bool) {
        guard let api = model.api else { return }
        let ticket = model.rooms.turn.ticket
        Task {
            do {
                try await api.updateRoom(room.id, pinned: on)
                await model.rooms.refresh(api, ticket: ticket)
            } catch {
                // Another Mac chosen meanwhile: not its error (review #1037 §5).
                guard model.rooms.turn.isNow(ticket) else { return }
                model.rooms.error = "\(on ? "置顶" : "取消置顶")失败：\(error.localizedDescription)"
            }
        }
    }

    /// The picked archive's bytes sent to this node; the new room opened.
    private func importRoom(_ url: URL) {
        guard let api = model.api else { return }
        let ticket = model.rooms.turn.ticket
        let id = UUID()
        importRun = id
        importedSays = ""
        // Another Mac chosen meanwhile (or this one paired again): nothing of this import is said, and the button
        // comes back unless a later import holds it (review #1169).
        func stale() { if importRun == id { importRun = nil; if importedSays == "" { importedSays = nil } } }
        Task {
            let open = url.startAccessingSecurityScopedResource()
            defer { if open { url.stopAccessingSecurityScopedResource() } }
            do {
                let archive = try Data(contentsOf: url)
                let done = try await api.importRoom(archive)
                // Brought into the Mac before: said and opened only while it is the one shown.
                guard model.rooms.turn.isNow(ticket) else { stale(); return }
                await model.rooms.refresh(api, ticket: ticket)
                // Nor when another was chosen while the list was read (review #1136).
                guard model.rooms.turn.isNow(ticket) else { stale(); return }
                importRun = nil
                importedSays = RoomCarry.imported(done, at: nil)
                path = [.room(done.room.id)]
            } catch {
                guard model.rooms.turn.isNow(ticket) else { stale(); return }
                importRun = nil
                importedSays = nil
                model.rooms.error = "导入 \(url.lastPathComponent) 失败：\(error.localizedDescription)"
            }
        }
    }

    private func openRequested() {
        guard let id = model.openRoomRequest else { return }
        let at = model.openRoomAt
        model.openRoomRequest = nil
        model.openRoomAt = nil
        path = [.room(id, at)]
    }
}

/// A row of `Mentions`: the room, and under it who waits and for what.
struct RoomMentionItem: Identifiable {
    let id: String
    let roomId: String
    let room: String
    let line: String
    let urgent: Bool
    let route: RoomRoute
}

/// A group's head in the room list: its name, how much is new in it (amber when something there is for the user), and
/// the mark that folds it.
private struct RoomGroupHead: View {
    let title: String
    let count: Int
    let hot: Bool
    @Binding var folded: Bool
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button { withAnimation(.easeOut(duration: 0.15)) { folded.toggle() } } label: {
            HStack(spacing: 6) {
                LookGlyph.fold(open: !folded, size: 11).foregroundStyle(.secondary).frame(width: 12)
                SectionLabel(title)
                Spacer(minLength: 4)
                if count > 0 {
                    if look.isClassic {
                        Text("\(count)").font(.system(size: 11, weight: .bold)).foregroundStyle(hot ? Color.white : Theme.ink)
                            .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18).background(hot ? Theme.waiting : Theme.panel, in: Capsule())
                    } else {
                        Text("[\(count)]").mono(12).foregroundStyle(hot ? Theme.waiting : Theme.secondaryInk)
                    }
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.top, Theme.Space.m).padding(.bottom, Theme.Space.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)\(count > 0 ? " \(count)" : "")")
        .accessibilityHint(folded ? "Expand" : "Collapse")
    }
}

/// A row of the list pressed (user #620: 点群聊卡片没有明显的反馈): lit the moment a finger is down, as a system
/// list's row is; let go of when the finger slides off; kept lit while `held` — tapped, until its page is gone again.
struct RowPressStyle: ButtonStyle {
    let held: Bool

    func makeBody(configuration: Configuration) -> some View {
        let lit = configuration.isPressed || held
        configuration.label
            .background { if lit { Color(uiColor: .systemFill) } }
            // On at once; off slowly, as a system list's.
            .animation(lit ? nil : .easeOut(duration: 0.25), value: lit)
    }
}

/// A row of `Mentions`: `@`, the room, and what waits.
private struct RoomMentionRow: View {
    let item: RoomMentionItem
    let last: Bool
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("@").font(.system(size: 15, weight: .semibold, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.waiting).frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.room).font(.system(size: 15.5, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                Text(RoomWords.preview(item.line, size: 13.5)).font(.system(size: 13.5)).foregroundStyle(item.urgent ? Theme.waiting : .secondary).lineLimit(2)
            }
            Spacer(minLength: 6)
            LookGlyph.onward().foregroundStyle(Theme.inkDim)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { if !(look.isClassic && last) { HairRule().padding(.leading, look.isClassic ? Theme.Space.l : 0) } }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// One room's line in the list.
private struct RoomListRow: View {
    let room: RoomSummary
    let index: Int
    let last: Bool
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                if room.desk {
                    RoomDeskMark()
                } else if !look.isClassic {
                    Text(String(format: "%02d", index + 1)).font(.system(size: 14, design: .monospaced)).foregroundStyle(Theme.inkDim)
                }
                Text(room.name).font(.system(size: 15.5, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                if room.desk { RoomDeskTag() }
                // Pinned to the top (the Mac's mark): a pin, said to VoiceOver.
                if room.pinned {
                    LookGlyph(glyph: "⊤", symbol: "pin.fill", size: look.isClassic ? 10 : 13, weight: .regular).foregroundStyle(Theme.inkDim)
                        .rotationEffect(.degrees(look.isClassic ? 45 : 0))
                        .accessibilityLabel("已置顶")
                }
                Spacer(minLength: 6)
                if room.paused { Text("Paused").mono(11).foregroundStyle(Theme.inkDim) }
                // Dissolved on its own at a date (dispatch-rooms/phones.md §2): a small hourglass, said in words to VoiceOver.
                if let endsAt = room.endsAt {
                    LookGlyph(glyph: "⧗", symbol: "hourglass", size: 11, weight: .regular).foregroundStyle(Theme.inkDim)
                        .accessibilityLabel(RoomLifetime.says(endsAt: endsAt))
                }
                if room.attention > 0 {
                    if look.isClassic {
                        Text("⚠ \(room.attention)").mono(11).foregroundStyle(Theme.waiting).accessibilityLabel("\(room.attention) 件事等你处理")
                    } else {
                        HStack(spacing: 3) {
                            PixelIconView(icon: .warning, tier: .micro, color: Theme.waiting)
                            Text("\(room.attention)").mono(11).foregroundStyle(Theme.waiting)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(room.attention) 件事等你处理")
                    }
                }
                if room.unread > 0 { count }
            }
            Text(RoomWords.preview(room.lastLine, size: 13.5)).font(.system(size: 13.5)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, room.desk ? 13 : 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The desk stands apart: a ground of the accent under it, a firmer rule below.
        .background { if room.desk { Theme.signal.opacity(look.isClassic ? 0.07 : 0.09) } }
        .overlay(alignment: .bottom) {
            if room.desk { Theme.line.frame(height: look.isClassic ? 0.5 : 2) }
            else if !(look.isClassic && last) { HairRule().padding(.leading, look.isClassic ? Theme.Space.l : 0) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// How many are not seen yet: amber when one of them names the user (amber is what waits for you), quiet otherwise.
    @ViewBuilder private var count: some View {
        if look.isClassic {
            Text("\(room.unread)").font(.system(size: 10.5, weight: .bold)).foregroundStyle(.white)
                .padding(.horizontal, 5).frame(minWidth: 17, minHeight: 17)
                .background(room.forYou ? Theme.waiting : Theme.inkDim, in: Capsule())
        } else {
            Text("[\(room.unread)]").font(.system(size: 11.5, design: .monospaced)).foregroundStyle(room.forYou ? Theme.waiting : Theme.secondaryInk)
        }
    }
}

/// The dispatch desk's mark (调度台): one source switched onto three lanes — the app's own mark, as the dispatch is the
/// one that sends work out; a system symbol in the classic look.
struct RoomDeskMark: View {
    @Environment(\.interfaceLook) private var look

    static let rows = PixelArt.markRows.map { String($0.map { $0 == "." ? "." : "#" }) }

    var body: some View {
        Group {
            if look.isClassic {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 24, height: 24).background(Theme.signal, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            } else {
                PixelIconView(icon: .desk, tier: .bar, color: Theme.signal)
            }
        }
        .accessibilityHidden(true)
    }
}

/// `Dispatch` beside the desk's name.
struct RoomDeskTag: View {
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            Text("Dispatch").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.signal)
                .padding(.horizontal, 6).padding(.vertical, 2).background(Theme.signal.opacity(0.14), in: Capsule())
        } else {
            Text("[DISPATCH]").mono(10.5, weight: .medium).foregroundStyle(Theme.signal)
        }
    }
}

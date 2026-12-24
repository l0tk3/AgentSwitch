import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import SwiftUI

// Topics found again (user #833, as the Mac's 335fbcbc): the Topics page of the topics the user follows in every room,
// each answered on its card; and a room's own topics, from the 话题 button on its bar. Settings say which of the two
// show.

/// Where the topics are found (user #833): the list's Topics entry, the room bar's 话题 button, or both (the default).
enum RoomTopicEntry: String, CaseIterable {
    case both
    case list
    case bar

    static let key = "rooms.topicEntry"

    var title: String {
        switch self {
        case .both: "Both"
        case .list: "Topics Entry Only"
        case .bar: "Channel Bar Only"
        }
    }

    var list: Bool { self != .bar }
    var bar: Bool { self != .list }

    static func load(_ word: String) -> RoomTopicEntry { RoomTopicEntry(rawValue: word) ?? .both }
}

/// The room page's bar, Settings › Topics (user #971): `compact` — the name in the middle, on the right only 话题 and
/// More (Search and Members at the top of More); `titleMenu` — the name is a button whose menu holds what More did, on
/// the right only 话题.
enum RoomHeaderStyle: String, CaseIterable {
    case compact
    case titleMenu

    static let key = "rooms.header"

    var title: String {
        switch self {
        case .compact: "Compact"
        case .titleMenu: "Title Menu"
        }
    }

    static func load(_ word: String) -> RoomHeaderStyle { RoomHeaderStyle(rawValue: word) ?? .compact }
}

/// A topic's status as the lists tag it (user #837): a dot and a word, in the colours of its state.
struct RoomStatusTag: View {
    let status: RoomTopicStatus
    @Environment(\.interfaceLook) private var look

    static func colour(_ state: RoomTaskState) -> Color {
        switch state {
        case .todo: Theme.secondaryInk
        case .doing: Theme.busy
        case .blocked: Theme.waiting
        case .done: Theme.done
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            PixelDot(color: Self.colour(status.state), size: 6)
            Text(status.says).font(.system(size: 11.5, weight: .medium, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.ink)
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Self.colour(status.state).opacity(0.14), in: RoundedRectangle(cornerRadius: look.isClassic ? 8 : 0, style: .continuous))
        .fixedSize()
    }
}

extension RoomWords {
    /// When, in a list of topics: the hour today, else its day before it (`昨天 23:46`, `11月24日 09:10`).
    static func at(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? time(date) : "\(day(date)) \(time(date))"
    }
}

// MARK: - the list's entry

/// The rooms list's Topics entry, on top (user #833): one row, how many followed topics have new replies.
struct RoomTopicsEntryRow: View {
    let count: Int
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if look.isClassic {
                    Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 17, weight: .regular)).foregroundStyle(Theme.signal)
                } else {
                    PixelIconView(icon: .topics, tier: .bar, color: Theme.ink)
                }
            }
            .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text("Topics").font(.system(size: 16, weight: .semibold, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.ink)
                Text("你关注的话题，所有群的都在这里").font(.system(size: 12.5)).foregroundStyle(Theme.secondaryInk).lineLimit(1)
            }
            Spacer(minLength: 6)
            if count > 0 {
                if look.isClassic {
                    Text("\(count)").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).frame(minWidth: 21, minHeight: 21).background(Theme.signal, in: Capsule())
                } else {
                    Text("[\(count)]").mono(13, weight: .semibold).foregroundStyle(Theme.signal)
                }
            }
            LookGlyph.onward().foregroundStyle(Theme.inkDim)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(count > 0 ? "\(count) 个话题有新回复" : "")
    }
}

// MARK: - the Topics page

/// The topics the user follows in every room (user #833): a card each with its last replies and a box to answer in;
/// 打开 takes it to its room, open on its page.
struct RoomTopicsPage: View {
    /// A room's page, pushed where the list is.
    let open: (RoomRoute) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @State private var filter = RoomFollowedFilter.all

    var body: some View {
        let topics = app.rooms.topics
        let shown = topics.filter(filter.passes)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if look.isClassic {
                    Picker("", selection: $filter) {
                        ForEach(RoomFollowedFilter.allCases, id: \.self) { f in
                            let n = f.count(topics)
                            Text(n > 0 ? "\(f.title) \(n)" : f.title).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.bottom, 2)
                } else {
                    PixelSegmentedSwitch(
                        options: RoomFollowedFilter.allCases.map { f in
                            let n = f.count(topics)
                            return (n > 0 ? "\(f.title) \(n)" : f.title, f)
                        },
                        selection: $filter
                    )
                    .padding(.bottom, 2)
                }
                if shown.isEmpty {
                    VStack(spacing: 8) {
                        Text(filter == .news ? "没有新回复" : filter == .closed ? "没有已结束的话题" : "还没有关注的话题")
                            .font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.secondaryInk)
                        Text("你发起或说过话的话题会自动出现在这里；在话题里点「关注」也行。")
                            .font(.system(size: 13)).foregroundStyle(Theme.inkDim).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60).padding(.horizontal, 20)
                } else {
                    // The Mac these are of, as they are drawn: a reply goes there or nowhere (review #4575).
                    let call = app.macCall
                    ForEach(shown) { topic in
                        RoomTopicCard(topic: topic, call: call) { open(.room(topic.room, .init(topic: topic.n))) }
                    }
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.m)
        }
        .scrollDismissesKeyboard(.interactively)
        .background { ZStack { Theme.base; if !look.isClassic { Scanlines() } }.ignoresSafeArea() }
        .safeAreaInset(edge: .top, spacing: 0) { HairRule() }
        .navigationTitle("Topics")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await app.rooms.refreshTopics(app.api) }
        .task { await app.rooms.refreshTopics(app.api) }
        #if DEBUG
        .onAppear { if DemoRooms.isDemo, DemoRooms.screen == "topicsclosed" { filter = .closed } }
        #endif
    }
}

/// One followed topic on the page: its room, its status, its title, its last replies, a box to answer in.
private struct RoomTopicCard: View {
    let topic: RoomFollowedTopic
    let call: MacCall?
    let open: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @State private var text = ""
    @State private var sending = false
    @State private var problem: String?
    @FocusState private var writing: Bool

    private var classic: Bool { look.isClassic }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("# " + topic.roomName).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.secondaryInk).lineLimit(1)
                if let status = topic.status {
                    RoomStatusTag(status: status)
                    if let owner = status.owner { Text("@" + owner).font(.system(size: 12)).foregroundStyle(Theme.secondaryInk).lineLimit(1) }
                }
                if topic.closed {
                    HStack(spacing: 3) {
                        LookGlyph(icon: .check, symbol: "checkmark.circle.fill", size: 11, tier: .micro).foregroundStyle(Theme.done)
                        Text("已结").font(.system(size: 12)).foregroundStyle(Theme.secondaryInk)
                    }
                    .fixedSize()
                }
                Spacer(minLength: 4)
                if topic.unseen {
                    Text("新回复").font(.system(size: 10.5, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Theme.signal, in: RoundedRectangle(cornerRadius: classic ? 8 : 0, style: .continuous))
                        .fixedSize()
                }
                if let at = topic.last?.date { Text(RoomWords.at(at)).mono(11).foregroundStyle(Theme.inkDim).fixedSize() }
            }
            Text(RoomWords.preview(topic.heading, size: 15.5))
                .font(.system(size: 15.5, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !topic.recent.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if topic.earlier > 0 {
                        Text("…前面还有 \(topic.earlier) 条").font(.system(size: 12)).foregroundStyle(Theme.inkDim)
                    }
                    ForEach(topic.recent) { reply in
                        let face = topic.face(of: reply.from)
                        HStack(spacing: 6) {
                            RoomFaceView(face: face?.face, you: reply.from == RoomSeat.you, side: 16, avatar: face?.avatar, handle: reply.from)
                            Text(RoomWords.who(reply.from)).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.secondaryInk).lineLimit(1).fixedSize()
                            Text(reply.deleted ? AttributedString(reply.line) : RoomWords.preview(reply.line, size: 13))
                                .font(.system(size: 13)).foregroundStyle(reply.deleted ? Theme.inkDim : Theme.ink)
                                .lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: open)
            }
            HStack(spacing: 8) {
                TextField("回复这个话题…", text: $text, axis: .vertical)
                    .lineLimit(1...4)
                    .font(.system(size: 14.5))
                    .focused($writing)
                    .submitLabel(.send)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(Theme.raised.opacity(classic ? 0.8 : 1), in: RoundedRectangle(cornerRadius: classic ? 9 : 0, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: classic ? 9 : 0, style: .continuous).strokeBorder(Theme.line, lineWidth: classic ? 0 : 1))
                    .disabled(sending)
                if classic {
                    Button(action: send) {
                        Group {
                            if sending { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.up.circle.fill").font(.system(size: 27)) }
                        }
                        .frame(minWidth: 32, minHeight: 32)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(empty ? Theme.inkDim : Theme.signal)
                    .disabled(sending || empty)
                    .accessibilityLabel("Send")
                } else {
                    Button(action: send) {
                        if sending { BrailleSpinner(color: Theme.base) } else { PixelIconView(icon: .send, tier: .inline) }
                    }
                    .buttonStyle(SquareIconButtonStyle(active: !empty && !sending, side: 32))
                    .disabled(sending || empty)
                    .accessibilityLabel("Send")
                }
                Button(action: open) {
                    Text("Open").font(.system(size: 14, weight: .medium, design: classic ? .default : .monospaced))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Theme.raised.opacity(classic ? 0.8 : 1), in: RoundedRectangle(cornerRadius: classic ? 9 : 0, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: classic ? 9 : 0, style: .continuous).strokeBorder(Theme.line, lineWidth: classic ? 0 : 1))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.ink)
                .accessibilityHint("到「\(topic.roomName)」里打开这个话题")
            }
            if let problem { Text(problem).font(.footnote).foregroundStyle(Theme.failed) }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: classic ? 14 : 0, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: classic ? 14 : 0, style: .continuous)
            .strokeBorder(topic.unseen ? Theme.signal.opacity(0.55) : (classic ? Color.clear : Theme.line), lineWidth: 1))
    }

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func send() {
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty, !sending else { return }
        sending = true
        problem = nil
        Task {
            defer { sending = false }
            do {
                try await app.rooms.reply(to: topic, said, call: call)
                if text.trimmingCharacters(in: .whitespacesAndNewlines) == said { text = "" }
                writing = false
            } catch is CancellationError {
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

// MARK: - a room's topics

/// The room's topics, from the 话题 button on its bar (user #833): going on, then the closed, the last answered first in
/// each; narrowed to those the user follows, those with a status or the closed. One tapped opens on its page; back from it, the
/// list is there again.
struct RoomTopicListPage: View {
    let model: RoomPageModel
    /// A `#n` on a topic opened here that is not in it: the room's page goes to it.
    var leave: ((Int) -> Void)? = nil
    @Environment(\.interfaceLook) private var look
    @State private var filter = RoomTopicListFilter.all
    @State private var openTopic: Int?

    var body: some View {
        let items = model.detail.map { detail in RoomTopicList.items(detail) { model.message($0) } } ?? []
        let parts = RoomTopicList.sections(items, filter)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(RoomTopicListFilter.allCases, id: \.self) { f in
                            Button { filter = f } label: {
                                Text(f.title).font(.system(size: 13.5, weight: filter == f ? .semibold : .regular, design: look.isClassic ? .default : .monospaced))
                                    .foregroundStyle(filter == f ? Theme.ink : Theme.secondaryInk)
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(filter == f ? Theme.raised : Color.clear, in: RoundedRectangle(cornerRadius: look.isClassic ? 15 : 0, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 15 : 0, style: .continuous).strokeBorder(filter == f ? Theme.line : Color.clear, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Theme.Space.l)
                }
                .scrollIndicators(.hidden)
                .padding(.vertical, 10)
                if parts.open.isEmpty && parts.closed.isEmpty {
                    Text(items.isEmpty ? "这个群还没有话题。回复一条消息，或在消息上点「在话题里回复」，就有了一个。" : "没有这样的话题")
                        .font(.system(size: 13.5)).foregroundStyle(Theme.inkDim).multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity).padding(.horizontal, 30).padding(.top, 60)
                } else {
                    if !parts.open.isEmpty {
                        if filter != .closed { part("进行中", parts.open.count) }
                        card(parts.open)
                    }
                    if !parts.closed.isEmpty {
                        part("已结", parts.closed.count)
                        card(parts.closed)
                    }
                }
            }
            .padding(.bottom, Theme.Space.l)
        }
        .background { ZStack { Theme.base; if !look.isClassic { Scanlines() } }.ignoresSafeArea() }
        .safeAreaInset(edge: .top, spacing: 0) { HairRule() }
        .navigationTitle("话题 \(items.count)")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $openTopic) { n in RoomTopicPage(room: model, n: n, leave: leave).followsLook() }
        #if DEBUG
        .onAppear {
            guard DemoRooms.isDemo else { return }
            if DemoRooms.screen == "roomtopicliststatus" { filter = .status }
            if DemoRooms.screen == "roomtopiclistopen" || DemoRooms.screen == "roomrefslist" { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { openTopic = 34 } }
        }
        #endif
    }

    private func part(_ title: String, _ count: Int) -> some View {
        HStack(spacing: 6) {
            SectionLabel(title)
            Text("\(count)").font(.system(size: 12)).foregroundStyle(Theme.inkDim)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.top, Theme.Space.m).padding(.bottom, Theme.Space.s)
    }

    private func card(_ items: [RoomTopicListItem]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                Button { openTopic = item.n } label: { RoomTopicListRow(item: item, last: i == items.count - 1) }
                    .buttonStyle(RowPressStyle(held: openTopic == item.n))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? 12 : 0, style: .continuous))
        .deck()
    }
}

/// One topic of a room's list: a dot when there is news in one followed, its title, then its status and owner (or a
/// bell when it is followed), how many replies, the last and when; a closed one says what it came to.
private struct RoomTopicListRow: View {
    let item: RoomTopicListItem
    let last: Bool
    @Environment(\.interfaceLook) private var look

    private var subtitle: AttributedString {
        if let closed = item.info.closed {
            return AttributedString("结论：") + RoomWords.preview(closed.text, size: 12.5)
        }
        guard let last = item.info.last else { return AttributedString("还没有回复") }
        return AttributedString("\(RoomTopicWords.replies(item.info.replies)) · 最后 \(last.from == RoomSeat.you ? RoomSeat.youWord : "@" + last.from) · \(RoomWords.at(last.date))")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            PixelDot(color: item.news ? Theme.signal : Color.clear, size: look.isClassic ? 8 : 6).padding(.top, 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(RoomWords.preview(item.title, size: 15))
                    .font(.system(size: 15, weight: item.news ? .semibold : .regular))
                    .foregroundStyle(item.closed ? Theme.secondaryInk : Theme.ink)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    if let status = item.status {
                        RoomStatusTag(status: status)
                        if let owner = status.owner { Text("@" + owner).font(.system(size: 12)).foregroundStyle(Theme.secondaryInk).lineLimit(1).fixedSize() }
                    } else if item.thread {
                        // A chain of answers: every one of it said in the channel (lead #1514, #5333).
                        Text(RoomTopicList.channelBadge).font(.system(size: 11, weight: .medium, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.secondaryInk)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 4 : 0, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
                            .fixedSize()
                    } else if item.following {
                        LookGlyph(icon: .bellFilled, symbol: "bell.fill", size: 10, tier: .micro).foregroundStyle(Theme.inkDim)
                    }
                    Text(subtitle).font(.system(size: 12.5)).foregroundStyle(Theme.inkDim).lineLimit(1).truncationMode(.tail)
                }
            }
            LookGlyph.onward().foregroundStyle(Theme.inkDim).padding(.top, 3)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { if !(look.isClassic && last) { HairRule().padding(.leading, look.isClassic ? 34 : 0) } }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(item.news ? "有新回复" : "")
    }
}

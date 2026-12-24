import AgentSwitchMacCore
import SwiftUI

/// How a member at work shows (user #595: 把你说的哪几种输入中的样式…都放进去; the three of #544).
enum RoomTypingStyle: String, CaseIterable {
    /// Three dots hopping one after another (#547's choice, as it was).
    case hop
    /// Three dots lighting one after another, in place.
    case glow
    /// 「正在输入…」 with a light passing over it.
    case shimmer
    /// Not shown.
    case off

    static let key = "rooms.typing"

    var title: String {
        switch self {
        case .hop: "Hopping Dots"
        case .glow: "Lighting Dots"
        case .shimmer: "Shimmering Text"
        case .off: "Off"
        }
    }

    static func load(_ word: String) -> RoomTypingStyle { RoomTypingStyle(rawValue: word) ?? .hop }
}

/// Where a topic stands in the room's talk (user #595: Topic 的排序方式).
enum RoomTopicOrder: String, CaseIterable {
    /// At the message it hangs from, where it was started.
    case started
    /// After its newest reply: a topic answered again comes down to the end, as a topic group does.
    case latest

    static let key = "rooms.topicOrder"

    var title: String {
        switch self {
        case .started: "Where It Was Started"
        case .latest: "By Latest Reply"
        }
    }

    static func load(_ word: String) -> RoomTopicOrder { RoomTopicOrder(rawValue: word) ?? .started }
}

/// The timeline's drawing (RoomTable): the stack of views, or the table of reused rows.
enum RoomTimeline {
    static let key = "rooms.timeline"
}

/// Settings › Channels: how this Mac shows the rooms — its own, nobody else's — and, at the end, the rooms' settings of
/// a node, for all its rooms (Safeguard Rewind, lead #2493: where the phone has it, Settings › Rooms).
struct RoomSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigation.self) private var navigation
    /// The window is open and not covered: the rooms' settings are read again each time it is (review #2521).
    @Environment(\.onScreen) private var onScreen
    @Environment(\.interfaceLook) private var look
    /// The node whose rooms' settings are shown; empty: this Mac.
    private var node: String { navigation.channelsNode ?? "" }
    @AppStorage(RoomLayout.key) private var layoutWord = RoomLayout.standard.rawValue
    @AppStorage(RoomTimeline.key) private var timelineWord = "stack"
    @AppStorage(RoomTypingStyle.key) private var typingWord = RoomTypingStyle.hop.rawValue
    @AppStorage(RoomTopicOrder.key) private var topicWord = RoomTopicOrder.started.rawValue
    @AppStorage(RoomTopicEntry.key) private var entryWord = RoomTopicEntry.both.rawValue

    var body: some View {
        Form {
            Section {
                if look.isClassic {
                    Picker("Layout", selection: $layoutWord) {
                        ForEach(RoomLayout.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                    }
                    Picker("Timeline", selection: $timelineWord) {
                        Text("Stack").tag("stack")
                        Text("Table (Beta)").tag("table")
                    }
                } else {
                    LabeledContent("Layout") {
                        PixelDropdownMenu(options: RoomLayout.allCases.map { ($0.title, $0.rawValue) }, selection: $layoutWord, minWidth: 210)
                    }
                    LabeledContent("Timeline") {
                        PixelDropdownMenu(options: [("Stack", "stack"), ("Table (Beta)", "table")], selection: $timelineWord, minWidth: 210)
                    }
                }
            } header: {
                SectionLabel("Messages")
            }
            Section {
                if look.isClassic {
                    Picker("Style", selection: $typingWord) {
                        ForEach(RoomTypingStyle.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                    }
                } else {
                    LabeledContent("Style") {
                        PixelDropdownMenu(options: RoomTypingStyle.allCases.map { ($0.title, $0.rawValue) }, selection: $typingWord, minWidth: 180)
                    }
                }
                if RoomTypingStyle.load(typingWord) != .off {
                    LabeledContent("Preview") {
                        TypingMark(style: RoomTypingStyle.load(typingWord))
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .background {
                                if look.isClassic {
                                    RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous).fill(Look.panel)
                                } else {
                                    Rectangle().fill(Look.ground).overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
                                }
                            }
                    }
                }
            } header: {
                SectionLabel("Typing")
            }
            Section {
                if look.isClassic {
                    Picker("Order", selection: $topicWord) {
                        ForEach(RoomTopicOrder.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.radioGroup)
                    // Where they are found (user #833: 开2还是开4还是同时开放到设置里).
                    Picker("Find Topics In", selection: $entryWord) {
                        ForEach(RoomTopicEntry.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.radioGroup)
                } else {
                    LabeledContent("Order") {
                        PixelRadioGroup(options: RoomTopicOrder.allCases.map { ($0.title, $0.rawValue) }, selection: $topicWord)
                    }
                    LabeledContent("Find Topics In") {
                        PixelRadioGroup(options: RoomTopicEntry.allCases.map { ($0.title, $0.rawValue) }, selection: $entryWord)
                    }
                }
                Text("Sidebar：频道列表最上面的 Topics，一页看完所有群里你关注的话题，能直接回复\nChannel Bar：群顶部的「话题」按钮，在右侧列出这个群的全部话题")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } header: {
                SectionLabel("Topics")
            }
            safeguard
            draftHold
            quietMentions
        }
        .settingsForm()
        .toolbar {
            if look.isClassic {
                ToolbarItem(placement: .primaryAction) { SettingsNodePicker(node: Bindable(navigation).channelsNode) }
            }
        }
        .task { await model.nodes.refresh(model) }
        // Read on showing, on another node picked, and whenever the window is seen again: closed and opened, the
        // window is kept and its page with it (review #2521), and the phone may have changed them meanwhile.
        .task(id: "\(node)|\(onScreen)") {
            guard onScreen else { return }
            let client = model.client(on: node.isEmpty ? nil : node)
            await model.roomSettings.load(node) { try await client.roomSettings() }
        }
        // A node no longer paired: back to this Mac (review #2522).
        .onChange(of: model.nodes.nodes.map(\.id)) { _, listed in
            if let current = navigation.channelsNode, !listed.contains(current) { navigation.channelsNode = nil }
        }
    }

    /// When a member Claude's safeguard flagged goes back to before the room's message it was answering (user #2286):
    /// the node's, kept by its service. Shown once read; a service from before it says so; a change on its way holds the
    /// choices until it is answered.
    @ViewBuilder private var safeguard: some View {
        let holder = model.roomSettings
        // Only what is of the node picked (review #2522): another node's, still there while this one is read, is not.
        let mine = holder.shown == node
        Section {
            if !mine {
                LabeledContent("Rewind") { ProgressView().controlSize(.small) }
            } else if holder.unsupported {
                Text("这个节点的服务版本较旧，更新后才能在这里设置")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
            } else if let picked = holder.picked {
                let rewindBinding = Binding(get: { picked }, set: { one in
                    // The node's client as it is clicked (review #2303).
                    let client = model.client(on: node.isEmpty ? nil : node)
                    holder.set(one, on: node) { try await client.setRoomSettings(safeguardRewind: one) }
                })
                if look.isClassic {
                    Picker("Rewind", selection: rewindBinding) {
                        ForEach(RoomSettings.SafeguardRewind.allCases, id: \.self) { Text($0.word).tag($0) }
                    }
                    .pickerStyle(.radioGroup)
                    .disabled(holder.saving)
                } else {
                    LabeledContent("Rewind") {
                        PixelRadioGroup(options: RoomSettings.SafeguardRewind.allCases.map { ($0.word, $0) }, selection: rewindBinding)
                            .disabled(holder.saving)
                    }
                }
                Text(picked.says)
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if holder.problem == nil {
                LabeledContent("Rewind") { ProgressView().controlSize(.small) }
            }
            if mine, let problem = holder.problem {
                Text(problem).font(.system(size: 11.5)).foregroundStyle(Color.failed).fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            SectionLabel("Safeguard Rewind")
        }
    }

    /// Wait for Unsent Text (user #4150, lead #4153): the node picked above's, one for all its rooms. A service from
    /// before it has no switch to show; a change on its way (this one or Rewind) holds it until answered.
    @ViewBuilder private var draftHold: some View {
        let holder = model.roomSettings
        if holder.shown == node, let on = holder.holdForDraft {
            Section {
                Toggle(HoldForDraft.title, isOn: Binding(get: { on }, set: { want in
                    // The node's client as it is clicked (review #2303).
                    let client = model.client(on: node.isEmpty ? nil : node)
                    holder.setHoldForDraft(want, on: node) { try await client.setRoomSettings(holdForDraft: want) }
                }))
                .disabled(holder.saving)
                Text(HoldForDraft.says(on))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } header: {
                SectionLabel("Delivery")
            }
        }
    }

    /// Reduce Interruptions (#5424): global default for reducing @you mentions across channels on the picked node;
    /// individual channels can override it.
    @ViewBuilder private var quietMentions: some View {
        let holder = model.roomSettings
        if holder.shown == node, let on = holder.quietMentions {
            Section {
                Toggle(QuietMentions.title, isOn: Binding(get: { on }, set: { want in
                    // The node's client as it is clicked (review #2303).
                    let client = model.client(on: node.isEmpty ? nil : node)
                    holder.setQuietMentions(want, on: node) { try await client.setRoomSettings(quietMentions: want) }
                }))
                .disabled(holder.saving)
                Text(QuietMentions.says)
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } header: {
                SectionLabel("Mentions")
            }
        }
    }
}

/// The mark of a member at work, in the style chosen.
struct TypingMark: View {
    var style: RoomTypingStyle
    var dot: CGFloat = 6
    var color: Color = Look.ink2

    var body: some View {
        switch style {
        case .shimmer: ShimmerText(text: "正在输入…", size: max(11, dot * 2), color: color)
        case .off: EmptyView()
        default: TypingDots(dot: dot, color: color, glow: style == .glow)
        }
    }
}

/// Words with a light passing over them, every 1.6 s; still where motion is turned down or the page is away.
struct ShimmerText: View {
    let text: String
    var size: CGFloat = 12
    var color: Color = Look.ink2
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onScreen) private var onScreen

    var body: some View {
        let label = Text(text).font(.system(size: size)).foregroundStyle(color)
        if reduceMotion || !onScreen {
            label
        } else {
            TimelineView(.animation) { t in
                let phase = t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                label
                    .opacity(0.55)
                    .overlay {
                        label.mask {
                            GeometryReader { g in
                                LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
                                    .frame(width: g.size.width * 0.5)
                                    .offset(x: (phase * 1.5 - 0.5) * g.size.width)
                            }
                        }
                    }
            }
        }
    }
}

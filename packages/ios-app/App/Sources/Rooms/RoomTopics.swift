import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import Observation
import SwiftUI

// Topics (the Mac's 04a200ef, user #568 and #633): a message the talk about it hangs from, read and answered on a
// page of its own. Under the message, a foot says who has spoken, how many replies, whether there is something new
// and who spoke last; closed, the message and its foot fold into one line with what it came to. A reply sent to the
// room as well says which topic it came from.

/// What the timeline and the topic page call a topic: its status's title, or the first words of the message it hangs
/// from.
enum RoomTopicWords {
    static func title(_ root: RoomMessage?, n: Int, detail: RoomDetail?) -> String {
        if let status = detail?.topicStatus(n) { return status.title }
        guard let root, !root.deleted else { return "#\(n)" }
        let head = RoomRow.quote(root.text)
        guard !head.isEmpty else { return "#\(n)" }
        return head.count > 24 ? String(head.prefix(23)) + "…" : head
    }

    /// `N 条回复`.
    static func replies(_ n: Int) -> String { "\(n) 条回复" }
}

/// A topic's status at the top of its page (user #837: no tasks, only topics): its state, which a tap changes or takes
/// away; whose it is, which a tap gives to another; what it is stuck on. One without a status, still going on: `＋ 设状态`,
/// to do, or given to someone at once.
struct RoomTopicStatusBar: View {
    let room: RoomPageModel
    let n: Int
    let detail: RoomDetail
    let closed: Bool
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if let status = detail.topicStatus(n) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Menu {
                        ForEach(RoomStatusMenus.order, id: \.self) { state in
                            Button { set(status, state: state) } label: {
                                if status.state == state { Label(RoomStatusMenus.word(state), systemImage: "checkmark") } else { Text(RoomStatusMenus.word(state)) }
                            }
                        }
                        Divider()
                        Button("去掉状态", systemImage: "minus.circle", role: .destructive) { drop(status) }
                    } label: {
                        HStack(spacing: look.isClassic ? 3 : 4) {
                            RoomStatusTag(status: status)
                            LookGlyph(icon: .chevronDown, symbol: "chevron.down", size: 8, weight: .bold, tier: .micro).foregroundStyle(Theme.inkDim)
                        }
                    }
                    .accessibilityLabel("状态：\(status.says)")
                    Text("负责").font(.system(size: 12.5)).foregroundStyle(Theme.inkDim)
                    Menu {
                        Button { owner(status, .nobody) } label: { if status.owner == nil { Label("没人负责", systemImage: "checkmark") } else { Text("没人负责") } }
                        ForEach(RoomStatusMenus.owners(detail), id: \.self) { h in
                            Button { owner(status, .seat(h)) } label: {
                                if status.owner == h { Label(RoomStatusMenus.ownerWord(h), systemImage: "checkmark") } else { Text(RoomStatusMenus.ownerWord(h)) }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if let owner = status.owner { RoomFaceView(seat: detail.seat(owner), handle: owner, side: 18) }
                            Text(RoomStatusMenus.ownerWord(status.owner)).font(.system(size: 13, design: look.isClassic ? .default : .monospaced))
                                .foregroundStyle(status.owner == nil ? Theme.inkDim : Theme.ink).lineLimit(1)
                            LookGlyph(icon: .chevronDown, symbol: "chevron.down", size: 8, weight: .bold, tier: .micro).foregroundStyle(Theme.inkDim)
                        }
                    }
                    .accessibilityLabel("负责：\(RoomStatusMenus.ownerWord(status.owner))")
                    Spacer(minLength: 0)
                }
                if status.state == .blocked, let note = status.note, !note.isEmpty {
                    Text("卡在：" + note).font(.system(size: 12.5)).foregroundStyle(Theme.waiting).lineLimit(3)
                        .padding(.leading, 8).overlay(alignment: .leading) { Theme.waiting.frame(width: 2) }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) { HairRule() }
        } else if !closed {
            HStack {
                Menu {
                    Button("设为待办", systemImage: "circle") { track(owner: nil) }
                    Divider()
                    ForEach(RoomStatusMenus.owners(detail), id: \.self) { h in
                        Button("交给 " + RoomStatusMenus.ownerWord(h)) { track(owner: h) }
                    }
                } label: {
                    Group {
                        if look.isClassic {
                            Label("设状态", systemImage: "plus.circle")
                        } else {
                            HStack(spacing: 5) {
                                PixelIconView(icon: .plusCircle, tier: .inline)
                                Text("设状态")
                            }
                        }
                    }
                    .font(.system(size: 13.5, weight: .medium, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(Theme.signal)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .overlay(alignment: .bottom) { HairRule() }
        }
    }

    private func set(_ status: RoomTopicStatus, state: RoomTaskState) {
        guard state != status.state else { return }
        Task { await room.run(app.api) { try await $0.setRoomTask(status.n, in: room.id, state: state) } }
    }

    private func owner(_ status: RoomTopicStatus, _ owner: RoomTaskOwner) {
        guard owner != status.owner.map(RoomTaskOwner.seat) else { return }
        Task { await room.run(app.api) { try await $0.setRoomTask(status.n, in: room.id, owner: owner) } }
    }

    private func drop(_ status: RoomTopicStatus) {
        Task { await room.run(app.api) { try await $0.deleteRoomTask(status.n, in: room.id) } }
    }

    private func track(owner: String?) {
        Task { await room.run(app.api) { try await $0.trackTopic(n, in: room.id, owner: owner) } }
    }
}

/// A topic's foot under its first message: its last two replies a line each (user #782), then who has spoken, how many
/// replies, a mark for what is new in one followed, the last. A tap on any of it opens it.
struct RoomTopicFoot: View {
    let info: RoomThread
    let detail: RoomDetail
    let open: () -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.activeHoliday) private var activeHoliday

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 5) {
            ForEach(info.recent) { reply in
                HStack(spacing: 6) {
                    RoomFaceView(seat: detail.seat(reply.from), handle: reply.from, side: 16)
                    Text(RoomWords.who(reply.from)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.secondaryInk).lineLimit(1).fixedSize()
                    Text(reply.deleted ? AttributedString(reply.line) : RoomWords.preview(reply.line, size: 12.5)).font(.system(size: 12.5)).foregroundStyle(reply.deleted ? Theme.inkDim : Theme.ink).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
            }
            HStack(spacing: 7) {
                HStack(spacing: -5) {
                    ForEach(faces, id: \.self) { handle in
                        RoomFaceView(seat: detail.seat(handle), handle: handle, side: 18)
                            .overlay { if look.isClassic { Circle().stroke(Theme.panel, lineWidth: 1.5) } }
                    }
                }
                Text(RoomTopicWords.replies(info.replies)).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.signal).fixedSize()
                if info.unseen {
                    if look.isClassic {
                        Text("新").font(.system(size: 10.5, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(Theme.signal))
                    } else {
                        PixelBadge(text: "新")
                    }
                }
                if let last = info.last {
                    Text("最后 \(RoomWords.who(last.from)) · \(RoomWords.time(last.date))")
                        .font(.system(size: 12)).foregroundStyle(Theme.inkDim).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                }
                Spacer(minLength: 0)
                LookGlyph.onward().foregroundStyle(Theme.inkDim)
            }
            }
            .padding(.horizontal, 9)
            .padding(.top, activeHoliday.decorationsActive ? 9 : 6)
            .padding(.bottom, 6)
            .background {
                if look.isClassic { RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.raised.opacity(0.7)) }
                else { Rectangle().fill(Theme.raised).overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 3)
        .accessibilityLabel("话题，\(RoomTopicWords.replies(info.replies))\(info.unseen ? "，有新回复" : "")")
    }

    /// Who has spoken in it, the user left out when there are others; four at most.
    private var faces: [String] {
        let others = info.people.filter { $0 != RoomSeat.you }
        return Array((others.isEmpty ? info.people : others).prefix(4))
    }
}

/// A closed topic in the talk: the message it hung from and its replies folded into one line — what it came to, how
/// many replies. A tap opens it.
struct RoomTopicClosedLine: View {
    let root: RoomMessage
    let info: RoomTopicInfo
    let conclusion: String
    let detail: RoomDetail
    let open: () -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: open) {
            HStack(spacing: 7) {
                LookGlyph(glyph: "✓", symbol: "checkmark.circle.fill", size: 13, weight: .semibold).foregroundStyle(Theme.done)
                RoomFaceView(seat: detail.seat(root.from), handle: root.from, side: 16)
                Text(RoomWords.preview(conclusion, size: 13.5)).font(.system(size: 13.5)).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                Spacer(minLength: 4)
                Text("\(RoomTopicWords.replies(info.replies)) · 已结").font(.system(size: 11.5)).foregroundStyle(Theme.inkDim).fixedSize()
                LookGlyph.onward().foregroundStyle(Theme.inkDim)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background {
                if look.isClassic { RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.done.opacity(0.08)) }
                else { Rectangle().fill(Theme.done.opacity(0.1)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 2)
        .accessibilityLabel("已结的话题：\(conclusion)，\(RoomTopicWords.replies(info.replies))")
    }
}

/// Over a reply given in a topic and sent to the room as well: which topic. A tap opens it.
struct RoomFromTopicLine: View {
    let title: String
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 4) {
                LookGlyph(icon: .arrowTurnDownRight, symbol: "arrow.turn.down.right", size: 10, weight: .semibold, tier: .micro)
                Text(AttributedString("回复了话题「") + RoomWords.preview(title, size: 12) + AttributedString("」")).font(.system(size: 12)).lineLimit(1)
            }
            .foregroundStyle(Theme.inkDim)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开这个话题")
    }
}

/// A topic open on its page: the message it hangs from and its replies, as read from the Mac; what is being written.
@MainActor
@Observable
final class RoomTopicModel {
    let room: String
    let n: Int
    /// The message it hangs from first, then its replies.
    private(set) var thread: [RoomMessage] = []
    private(set) var loaded = false
    /// The box: the room's page keeps it for this topic (lead #3215), so what is written here is there again when the
    /// topic is opened again.
    let box: RoomTopicBox<RoomAttachment>
    /// What is written; a picture's `[Image #1]` deleted from it takes the picture off, as in the room's box.
    var draft: String {
        get { box.draft }
        set { box.draft = newValue }
    }
    /// The pictures and files picked to go with the reply (user #3113), as the room's box has them (`RoomAttaching`).
    var files: RoomDraftFiles<RoomAttachment> {
        get { box.files }
        set { box.files = newValue }
    }
    /// Why a file was not taken: said above the box while this page is open.
    var sendError: String? {
        get { box.sendError }
        set { box.sendError = newValue }
    }
    /// The reply goes to the room's own talk as well (「同时发送到群」; user #573: 默认不勾).
    var alsoRoom: Bool {
        get { box.alsoRoom }
        set { box.alsoRoom = newValue }
    }
    var error: String?
    /// A read of the talk: the outbox takes off what it holds (`RoomOutbox.seen`).
    @ObservationIgnored var read: (@MainActor (String, [RoomMessage]) -> Void)?

    /// How far its room is known to be cleared, as it is when asked.
    @ObservationIgnored var clearedUpTo: (@MainActor () -> Int?)?

    /// Read around this message, not the latest of the talk (a `#n` followed into a long one, review #1695): the
    /// page with it in, until something is said here.
    private(set) var around: Int?
    /// The talk's first message as the service gave it last.
    private(set) var head: Int?

    /// The Mac its room is on (`RoomPageModel.mac`): nothing of it is asked of another (lead #4416).
    let mac: String?

    init(room: String, mac: String? = YourName.mac, n: Int, around: Int? = nil, box: RoomTopicBox<RoomAttachment> = RoomTopicBox()) {
        self.room = room
        self.mac = mac
        self.n = n
        self.around = around
        self.box = box
    }

    /// The talk's first message: the service's word once read (`root`, lead #1832), what was opened till then — what
    /// is closed, followed and answered.
    var topic: Int { head ?? n }
    /// A talk read with something in it: an empty page (a topic none such) is nothing to write to, though the service
    /// says a root for it too (review #1836).
    var writable: Bool { loaded && !thread.isEmpty }

    /// Words, or files alone; none while some are still being read.
    var canSend: Bool { writable && !preparing && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) }

    /// The talk with those of its messages the Mac said back to the outbox that this page's read has not yet — after
    /// what it has, when it is the talk's latest page (not one read around an older message).
    func shown(with said: [RoomMessage]) -> [RoomMessage] {
        guard around == nil else { return thread }
        let last = thread.last?.seq ?? 0
        let more = said.filter { $0.seq > last && $0.topic == topic }
        return more.isEmpty ? thread : thread + more.sorted { $0.seq < $1.seq }
    }

    /// Another Mac is in use than its room's.
    private func elsewhere(_ api: AgentSwitchAPI?) -> Bool { api != nil && mac != nil && mac != YourName.mac }

    /// A name in the room is another's now (lead #4778): what was read, or is being, says it of the one before.
    func startOver() {
        asked += 1
        thread = []
        loaded = false
    }

    /// Read again; what the user has now seen of it marked so.
    func load(_ api: AgentSwitchAPI?, seen: Int?) async {
        guard !elsewhere(api) else { return }
        guard let api else {
            #if DEBUG
            if !loaded { thread = DemoRooms.topicThread(n) }
            loaded = true
            #endif
            return
        }
        // Read for what was asked now: let go of where another `#n` is asked, or another page read, meanwhile (review
        // #1726, #1741).
        let ask = asked, at = around
        do {
            var got = try await api.conversation(at ?? n, in: room)
            // Another Mac chosen while it was on its way: nothing of it is that one's (lead #4614).
            guard ask == asked, at == around, !elsewhere(api) else { return }
            var missing: Int?
            if let at, !got.messages.contains(where: { $0.seq == at }) {
                // Not in this talk after all: its latest read, and said so.
                got = try await api.conversation(n, in: room)
                guard ask == asked, at == around, !elsewhere(api) else { return }
                around = nil
                missing = at
            }
            // Read before a clearing known by now (lead #4614): its page is closing, or only what was said since is left.
            if RoomClear.gone(n, clearedUpTo?()) { return }
            error = missing.map { "话题里找不到 #\($0)" }
            head = got.head
            thread = got.messages.filter { !RoomClear.gone($0.seq, clearedUpTo?()) }
            loaded = true
            read?(room, got.messages)
            // Seen only unlocked (review #2969), asked as the answer is in: the next reading after the unlock marks it.
            if let last = got.messages.last?.seq, last > (seen ?? 0), !LockCover.shared.locked {
                _ = try? await api.markTopic(got.head, in: room, seen: last)
            }
        } catch {
            guard ask == asked, at == around, !elsewhere(api) else { return }
            self.error = error.localizedDescription
        }
    }

    /// The `#n` asked for here, counted (review #1726): a page read for one asked before another is let go of.
    private(set) var asked = 0
    /// A `#n` asked for now — on the page or not: its count, to be checked with `still`.
    func ask() -> Int { asked += 1; return asked }
    func still(_ ask: Int) -> Bool { ask == asked }

    /// Message `seq` of this talk, not on the page read, brought in: the page around it read (review #1695). False where
    /// it is of another talk (the page read stays), nil where it could not be read.
    /// Asked as `ask`: nothing written where another is asked since — the caller checks `still` before it acts.
    func bring(_ seq: Int, api: AgentSwitchAPI?, ask: Int) async -> Bool? {
        guard let api, !elsewhere(api) else { return false }
        guard let got = try? await api.conversation(seq, in: room) else { return nil }
        guard ask == asked, !elsewhere(api), got.messages.contains(where: { $0.seq == seq }), got.head == head || got.head == n else { return false }
        guard !RoomClear.gone(seq, clearedUpTo?()) else { return false }
        around = seq
        head = got.head
        thread = got.messages.filter { !RoomClear.gone($0.seq, clearedUpTo?()) }
        return true
    }

    /// The reply goes (batch2-send.md): the box emptied at once and the reply at the talk's end as the user's own,
    /// Sending until the Mac has it, in its room's line of the outbox — its pictures put into the room's shared folder
    /// first, as the room's messages' are.
    func send(into rooms: RoomsStore, api: AgentSwitchAPI?) {
        guard canSend, !elsewhere(api) else { return }
        let words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = words.isEmpty ? RoomPageModel.wordsForFiles(attachments) : words
        guard api != nil else {
            #if DEBUG
            thread.append(RoomMessage(seq: (thread.last?.seq ?? n) + 1, from: RoomSeat.you, text: text, at: Int64(Date().timeIntervalSince1970 * 1000), topic: topic, alsoRoom: alsoRoom))
            files.clear()
            draft = ""
            alsoRoom = false
            #endif
            return
        }
        rooms.submit(RoomOutgoing(room: room, text: text, topic: topic, alsoRoom: alsoRoom, files: attachments.count), files: attachments)
        // The box kept for the topic (lead #3215) is emptied; 「同时发送到群」 is for the one reply, as Android's.
        files.clear()
        draft = ""
        alsoRoom = false
        error = nil
        sendError = nil
        // Said at the talk's end: its latest read — what was asked before let go of.
        around = nil
        asked += 1
    }

    /// Closed with what it came to (`""`: opened again), followed or not.
    func mark(_ api: AgentSwitchAPI?, closed: String? = nil, follow: Bool? = nil) async -> Bool {
        guard let api, !elsewhere(api), writable else { return false }
        do {
            try await api.markTopic(topic, in: room, closed: closed, follow: follow)
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

/// A topic on a page of its own: the message it hangs from, its replies under it, and the box to answer in with
/// 「同时发送到群」 under it. Followed or not, closed with a conclusion and opened again from the top.
struct RoomTopicPage: View {
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.dismiss) private var dismiss
    /// The room's page: its topics as last read, read again after a change here.
    let room: RoomPageModel
    @State private var model: RoomTopicModel
    @State private var closing = false
    @State private var conclusion = ""
    /// The pictures being looked at (user #813): the topic's.
    @State private var viewing: RoomPictureSet?
    /// The pictures drawn small, for the viewer to open out of (user #978).
    @Namespace private var pictureZoom
    /// The box has the keyboard: a plain state, the box being UIKit's text view (it takes pasted pictures).
    @State private var writing = false
    /// Placeholders for the box to put in where its caret is (`ReplyTextView`).
    @State private var pending: [String] = []
    /// The message to be shown once the topic is read (a `#n` followed into it, lead #1582); then the one standing out.
    @State private var focus: Int?
    @State private var flash: Int?
    /// A `#n` tapped that is not in this topic: the room's page goes to it.
    private let leave: ((Int) -> Void)?
    /// A face or a name tapped (user #2016), as on the room's page: a member's card over its members, the user's own
    /// avatar to choose; `Add` on the members, sessions brought in.
    @State private var members: RoomPage.MembersRequest?
    @State private var ownAvatar = false
    @State private var adding = false
    /// The member whose messages are to be shown alone, over this page (user #4742).
    @State private var onlyOf: RoomMember?

    init(room: RoomPageModel, n: Int, focus: Int? = nil, leave: ((Int) -> Void)? = nil) {
        self.room = room
        self.leave = leave
        let model = RoomTopicModel(room: room.id, mac: room.mac, n: n, around: focus, box: room.topicBoxes.box(n))
        #if DEBUG
        // `-uiDemoScreen roomtopicmention`: a `@` typed in the box, the members offered (lead #2656).
        if DemoRooms.screen == "roomtopicmention", model.draft.isEmpty { model.draft = "看一下 @" }
        #endif
        _model = State(initialValue: model)
        _focus = State(initialValue: focus)
    }

    private var detail: RoomDetail? { room.detail }
    private var info: RoomTopicInfo? { detail?.topics[model.topic] }
    /// A chain of answers, no topic yet (lead #1548): nothing to follow nor close — its following is the service's
    /// reckoning — but a status may be set, which makes it a topic.
    private var chain: Bool { detail.map { $0.threads[model.topic] != nil && $0.topics[model.topic] == nil } ?? false }
    private var root: RoomMessage? { model.thread.first { $0.seq == model.topic } ?? room.message(model.topic) }

    var body: some View {
        VStack(spacing: 0) {
            HairRule()
            if let detail {
                // Its status set on the talk the service says, once read (lead #1832, review #1836).
                RoomTopicStatusBar(room: room, n: model.topic, detail: detail, closed: info?.closed != nil)
                    .disabled(!model.writable)
                thread(detail)
            } else { Spacer(minLength: 0) }
        }
        .background { ChristmasPageBackground(fireworks: false) }
        .christmasTopAtmosphere()
        .safeAreaInset(edge: .bottom, spacing: 0) { writer }
        // What was said above the box goes with the page; the words and files stay in the box (lead #3215).
        .onDisappear { model.sendError = nil }
        .environment(\.roomPictureZoom, pictureZoom)
        .environment(\.roomMac, room.mac)
        // `#1572` in what is said, a link to it (lead #1582): here when it is this topic's, else the room's page.
        .environment(\.roomRefs, detail.map { d in
            RoomRefs.Known(last: max(d.room.lastSeq, model.thread.last?.seq ?? 0),
                           deleted: Set((model.thread + room.shown).lazy.filter(\.deleted).map(\.seq)), cleared: room.clearedUpTo)
        })
        .modifier(RoomRefTaps { seq in
            // Counted on the page too: one asked before and read later does not go over it (review #1726).
            let ask = model.ask()
            if model.thread.contains(where: { $0.seq == seq }) { focus = seq; return }
            // One of this talk not on the page read (a long one, review #1695): that page read; else the room's.
            Task {
                let brought = await model.bring(seq, api: app.api, ask: ask)
                guard model.still(ask) else { return }
                switch brought {
                case true?: focus = seq
                case false?: leave?(seq)
                case nil: app.banner = "没能读到 #\(seq)，稍后再试"
                }
            }
        })
        .fullScreenCover(item: $viewing) { set in
            if let detail { RoomPictureViewer(set: set, mac: room.mac, room: detail.room.id, folder: detail.folder, zoom: pictureZoom).followsLook() }
        }
        .sheet(isPresented: $ownAvatar) { RoomAvatarPicker(model: room, handle: RoomSeat.you, initialLook: look).followsLook() }
        .sheet(item: $members) { asked in
            RoomMembersSheet(model: room, opening: asked.card, add: { adding = true }, mention: { mention($0) },
                             only: room.only == nil ? { member in DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { if let said = room.notStill(member) { app.banner = said } else { onlyOf = member } } } : nil).followsLook()
        }
        .sheet(isPresented: $adding) {
            let localSeated = Set(detail?.sessions.filter { !$0.isRemote }.compactMap(\.terminal) ?? [])
            let remoteSeated = Set(detail?.sessions.compactMap { s in s.remoteNodeName.flatMap { n in s.terminal.map { "\(n)|\($0)" } } } ?? [])
            RoomSessionsSheet(purpose: .add(room: room.id, seated: localSeated, seatedRemote: remoteSeated)) { _ in
                Task { await room.run(app.api) { _ in } }
            }
            .followsLook()
        }
        .modifier(RoomOnlyDestination(member: $onlyOf, room: room) { seq in onlyOf = nil; leave?(seq) })
        .onChange(of: room.membersMoved) {
            members = nil
            onlyOf = nil
            model.startOver()
            Task { await model.load(app.api, seen: info?.seen) }
        }
        // The room's page behind reads nothing meanwhile: a clearing is heard of from the list here (user #4555).
        .modifier(HearsClearing(model: room))
        .onChange(of: room.clearedUpTo) { _, upTo in
            // Gone with the room's messages, here or on another device: so is its page, and what is over it.
            guard RoomClear.gone(model.topic, upTo) else { return }
            viewing = nil; members = nil; ownAvatar = false; adding = false; closing = false
            app.banner = RoomClear.topicGone
            dismiss()
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(RoomWords.preview(RoomTopicWords.title(root, n: model.topic, detail: detail), size: 15)).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                    Text("话题 · " + RoomTopicWords.replies(model.loaded ? max(model.thread.count - 1, 0) : info?.replies ?? detail?.threads[model.topic]?.replies ?? 0)).font(.system(size: 11)).foregroundStyle(Theme.inkDim)
                }
            }
            if !chain { ToolbarItem(placement: .primaryAction) {
                let following = info?.followed ?? false
                Button { Task { if await model.mark(app.api, follow: !following) { await room.refresh(app.api) } } } label: {
                    if look.isClassic {
                        Image(systemName: following ? "bell.fill" : "bell")
                    } else {
                        PixelIconView(icon: following ? .bellFilled : .bell, tier: .bar)
                    }
                }
                .tint(look.isClassic ? Theme.signal : Theme.ink)
                .disabled(!model.writable)
                .accessibilityLabel(following ? "取消关注" : "关注")
            } }
            if !chain { ToolbarItem(placement: .primaryAction) {
                Menu {
                    let following = info?.followed ?? false
                    Button(following ? "取消关注" : "关注", systemImage: following ? "bell.slash" : "bell") {
                        Task { if await model.mark(app.api, follow: !following) { await room.refresh(app.api) } }
                    }
                    if info?.closed == nil {
                        Button("结束话题…", systemImage: "checkmark.circle") { conclusion = ""; closing = true }
                    } else {
                        Button("重新打开", systemImage: "arrow.uturn.backward") { reopen() }
                    }
                } label: { LookGlyph.more }
                .tint(look.isClassic ? Theme.signal : Theme.ink)
                .disabled(!model.writable)
                .accessibilityLabel("More")
            } }
        }
        .alert("结束话题", isPresented: $closing) {
            TextField("结论，一句话", text: $conclusion)
            Button("结束") { close() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("写一句结论。结束后群里只留一行结论，点开还能看原话。")
        }
        .task(id: app.connection.endpoint) {
            model.read = { [weak rooms = app.rooms, page = room] room, messages in rooms?.outbox.seen(room, messages); page.choice.heard(messages) }
            model.clearedUpTo = { [weak rooms = app.rooms, id = room.id] in rooms?.clearings.upTo(id) }
            while !Task.isCancelled {
                await model.load(app.api, seen: info?.seen)
                try? await Task.sleep(for: RoomPageModel.pollInterval)
            }
        }
    }

    private func thread(_ detail: RoomDetail) -> some View {
        let handles = RoomText.handles(of: detail.seats)
        // What the user sent here that the Mac has not said back yet: at the talk's end (batch2-send.md).
        let waiting = app.profile?.fingerprint == room.mac ? app.rooms.outbox.items.filter { $0.room == model.room && $0.topic == model.topic } : []
        let outgoing = Dictionary(waiting.map { ($0.shownSeq, $0) }, uniquingKeysWith: { a, _ in a })
        let shown = model.shown(with: app.rooms.said[model.room] ?? [])
        let after = model.around == nil ? waiting : []
        let rows = RoomRow.rows(shown + after.map(\.standIn))
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let first = rows.first {
                        row(first, detail: detail, handles: handles, outgoing: outgoing[first.id]).id(first.id)
                        HStack(spacing: 8) {
                            Text(RoomTopicWords.replies(rows.count - 1 - after.count)).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.inkDim).fixedSize()
                            Rectangle().fill(Theme.line).frame(height: 1)
                        }
                        .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 2)
                        ForEach(rows.dropFirst()) { row($0, detail: detail, handles: handles, outgoing: outgoing[$0.id]).id($0.id) }
                    } else if !model.loaded {
                        PixelSpinner(color: Theme.secondaryInk).frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    if let error = model.error {
                        Text(error).font(.system(size: 13)).foregroundStyle(Theme.failed).padding(.horizontal, 14).padding(.top, 10)
                    }
                    Color.clear.frame(height: 8).id("end")
                }
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: rows.last?.id) {
                // Not over the message asked for, once it is there.
                guard focus == nil else { return }
                withAnimation(nil) { proxy.scrollTo("end", anchor: .bottom) }
            }
            // The Mac said a reply of the user's back: the talk read again, the reply shown meanwhile.
            .onChange(of: app.rooms.said[model.room]?.last?.seq) { _, seq in
                if seq != nil, app.profile?.fingerprint == room.mac { Task { await model.load(app.api, seen: nil); await room.refresh(app.api) } }
            }
            // The message asked for, once the topic has it: brought into view, standing out a moment.
            .onChange(of: FocusAt(seq: focus, loaded: model.thread.contains { $0.seq == focus }), initial: true) { _, now in
                guard let seq = now.seq, now.loaded else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    // Another asked meanwhile: that one's.
                    guard focus == seq else { return }
                    withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(seq, anchor: .center) }
                    flash = seq
                    focus = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { if flash == seq { flash = nil } }
                }
            }
        }
    }

    private struct FocusAt: Equatable {
        let seq: Int?
        let loaded: Bool
    }

    private func row(_ row: RoomRow, detail: RoomDetail, handles: Set<String>, outgoing: RoomOutgoing? = nil) -> some View {
        // As on the room's page: a tap from before a name became another's does nothing (lead #4780).
        let mark = room.membersMoved
        let stands = { room.membersMoved == mark }
        return RoomMessageRow(row: row, detail: detail, handles: handles,
                       quoted: row.message.replyTo.flatMap { n in model.thread.first { $0.seq == n } ?? room.message(n) },
                       forMe: false, flashing: flash == row.id,
                       openCard: { guard stands() else { return }; if $0 == RoomSeat.you { ownAvatar = true } else { members = RoomPage.MembersRequest(card: $0) } },
                       reply: nil,
                       mention: { handle in if stands() { mention(handle) } },
                       // As the room's page: a file in its folder, on the Files page (lead #4198).
                       openFile: { if room.isHere { app.showInFiles(MacPath.parent($0) ?? $0) } },
                       jump: { _ in },
                       poke: { handles in Task { if stands() { await room.poke(handles, api: app.api) } } },
                       delete: nil,
                       threadRoot: model.topic,
                       // An answer said in the room, or a reply sent there as well (user #725).
                       inRoom: row.message.seq != model.topic && (row.message.topic == nil || row.message.alsoRoom),
                       // Paged through: the topic's pictures as this page has them, not the room's.
                       viewPicture: { openRoomPictures(RoomPictureSet.of(model.shown(with: app.rooms.said[model.room] ?? []), tapped: $1, in: $0, cwd: detail.cwd(of:)), into: $viewing) },
                       outgoing: outgoing, rooms: app.rooms)
    }

    /// Closed: what it came to, and the way to open it again; then the box, and whether the room hears it too.
    private var writer: some View {
        // The `@name` being typed offers the members, as the room's box does (lead #2656).
        let offers = RoomMention.query(model.draft).map { RoomMention.offers($0, seats: detail?.seats ?? []) } ?? []
        return VStack(alignment: .leading, spacing: 8) {
            if !offers.isEmpty {
                RoomMentionPicker(offers: offers, seats: detail?.seats ?? []) {
                    model.draft = RoomMention.complete(model.draft, with: $0)
                    writing = true
                }
            }
            if let closed = info?.closed {
                HStack(spacing: 6) {
                    LookGlyph(glyph: "✓", symbol: "checkmark.circle.fill", size: 12, weight: .semibold).foregroundStyle(Theme.done)
                    Text(AttributedString("已结：") + RoomWords.preview(closed.text, size: 13)).font(.system(size: 13)).foregroundStyle(Theme.secondaryInk).lineLimit(2)
                    Spacer(minLength: 4)
                    Button("重新打开") { reopen() }.font(.system(size: 13)).tint(Theme.signal).disabled(!model.writable)
                }
            }
            if model.sendError != nil { ErrorText(message: $model.sendError) }
            RoomAttachmentStrip(model: model)
            HStack(alignment: .bottom, spacing: 8) {
                // `+` and a pasted picture, as in the room's box (user #3113).
                RoomAttachMenu(model: model, room: room.id, seats: detail?.seats ?? [], writing: $writing)
                    .disabled(!model.writable)
                ReplyTextView(prompt: "回复话题…", text: $model.draft, pending: $pending, focused: $writing, lines: 1...5,
                              onImages: model.attachmentRoom == 0 ? nil : { images in model.attach(pasted: images) })
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background {
                        if look.isClassic { RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.panel) }
                        else { Rectangle().fill(Theme.panel).overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1)) }
                    }
                if look.isClassic {
                    Button {
                        model.send(into: app.rooms, api: app.api)
                        Task { await model.load(app.api, seen: nil) }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)).foregroundStyle(model.canSend ? Theme.signal : Theme.inkDim)
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canSend)
                    .accessibilityLabel("Send")
                } else {
                    Button {
                        model.send(into: app.rooms, api: app.api)
                        Task { await model.load(app.api, seen: nil) }
                    } label: {
                        PixelIconView(icon: .send, tier: .bar)
                    }
                    .buttonStyle(SquareIconButtonStyle(active: model.canSend, side: 34))
                    .disabled(!model.canSend)
                    .accessibilityLabel("Send")
                }
            }
            Toggle(isOn: $model.alsoRoom) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("同时发送到群").font(.system(size: 14)).foregroundStyle(Theme.ink)
                    Text("群里的人都能看到这条，但不会叫醒没被 @ 的成员").font(.system(size: 11.5)).foregroundStyle(Theme.inkDim)
                }
            }
            .tint(Theme.signal)
        }
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 8)
        .background { Theme.base.ignoresSafeArea(edges: .bottom) }
        .overlay(alignment: .top) { HairRule() }
    }

    private func mention(_ handle: String) {
        guard handle != RoomSeat.you else { return }
        let draft = model.draft
        model.draft = draft + (draft.isEmpty || draft.hasSuffix(" ") || draft.hasSuffix("\n") ? "" : " ") + "@\(handle) "
        writing = true
    }

    private func close() {
        let text = conclusion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        Task { if await model.mark(app.api, closed: text) { await room.refresh(app.api) } }
    }

    private func reopen() {
        Task { if await model.mark(app.api, closed: "") { await room.refresh(app.api) } }
    }
}

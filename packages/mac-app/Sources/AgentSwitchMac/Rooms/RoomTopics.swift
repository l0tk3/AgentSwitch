import AgentSwitchMacCore
import SwiftUI

// Topics (user #564–#568: 感觉 as 得搞个类似飞书的 topic 机制 · 还得有 task tracker · 你先出设计稿让我审批): a message
// the talk about it hangs from, read and answered at the side; a task is a topic with a state and an owner. The
// tasks are topics too (user #633): RoomTasksSheet is their board. RoomTopicDesign is the design's made-up room (DEBUG).

/// What the timeline shows of a topic under its first message.
struct RoomTopicPeek {
    var replies: Int
    /// Who has spoken in it, first to last.
    var faces: [String]
    var last: String
    var lastAt: String
    /// Replies the user has not read.
    var unread = 0
    var task: RoomTask?
    var following = true
    /// Closed, with its conclusion: one line in the talk.
    var closed: String?
    /// Its last replies, shown above the foot (user #782: 消息下面直接露出最近 2 条回复, as Feishu does).
    var recent: [RoomTopicInfo.Reply] = []
}

/// A closed topic in the talk: who began it, what it was, what it came to, how many replies — one line.
struct RoomTopicClosedRow: View {
    let message: RoomMessage
    let room: Room
    let peek: RoomTopicPeek
    let conclusion: String
    var open: () -> Void = {}
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                LookGlyph(icon: .check, symbol: "checkmark.circle.fill", size: 12).foregroundStyle(Color.ok)
                if let task = peek.task {
                    Text(DispatchMarkdown.preview(task.title)).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Look.ink2).lineLimit(1).fixedSize()
                } else {
                    RoomFaceView(seat: room.seat(message.from), side: 16, cell: 2.4)
                    Text(DispatchMarkdown.preview(RoomText.quoteHead(message.text, handles: Set(room.seats.map(\.handle))))).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Look.ink2).lineLimit(1)
                        .frame(maxWidth: 220, alignment: .leading)
                }
                Text(DispatchMarkdown.preview("结论：" + DispatchMarkdown.stripFenceLines(conclusion))).font(.system(size: 12.5)).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                Spacer(minLength: 6)
                Text(verbatim: "\(peek.replies) 条回复 · 已结").font(.system(size: 11.5)).foregroundStyle(Look.faint).fixedSize()
                LookGlyph(icon: .chevronRight, symbol: "chevron.right", size: 10).foregroundStyle(Look.faint)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? 8 : 0, style: .continuous).fill(Color.ok.opacity(0.07)))
            .frame(maxWidth: 760, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, look.isClassic ? 60 : 54).padding(.trailing, 18).padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A task's state as a small coloured word (the board, a topic's foot and its panel).
struct RoomTaskStateChip: View {
    let state: String
    var menu = false
    @Environment(\.interfaceLook) private var look

    static func colour(_ state: String) -> Color {
        switch state {
        case "doing": return .busy
        case "blocked": return .waiting
        case "done": return .ok
        default: return Look.faint
        }
    }

    static func word(_ state: String) -> String {
        switch state {
        case "doing": return "进行中"
        case "blocked": return "卡住"
        case "done": return "完成"
        default: return "待办"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            if look.isClassic {
                Circle().fill(Self.colour(state)).frame(width: 7, height: 7)
            } else {
                Rectangle().fill(Self.colour(state)).frame(width: 6, height: 6)
            }
            Text(Self.word(state)).font(.system(size: 11.5, weight: .medium, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.ink)
            if menu { LookGlyph(icon: .chevronDown, symbol: "chevron.down", size: 9).foregroundStyle(Look.faint) }
        }
        .padding(.horizontal, 7).padding(.vertical, 2.5)
        .background(RoundedRectangle(cornerRadius: look.isClassic ? 999 : 0, style: .continuous).fill(Self.colour(state).opacity(0.13)))
        .fixedSize()
    }
}

/// A topic's foot under its first message: who spoke, how many replies, the last; a task's state and owner before
/// them. A click opens it at the side.
struct RoomTopicFooter: View {
    let peek: RoomTopicPeek
    let room: Room
    var open: () -> Void = {}
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !peek.recent.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(peek.recent, id: \.seq) { reply in RoomTopicReplyLine(reply: reply, room: room, open: open) }
                }
                .padding(.leading, 2)
            }
            pill
        }
        .padding(.top, 3)
    }

    private var pill: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                if let task = peek.task {
                    RoomTaskStateChip(state: task.state.rawValue)
                    if let owner = task.owner {
                        Text("@" + owner).font(.system(size: 11.5)).foregroundStyle(Look.ink2).fixedSize()
                    }
                    Text("·").foregroundStyle(Look.faint)
                }
                HStack(spacing: -5) {
                    ForEach(Array(peek.faces.prefix(4).enumerated()), id: \.offset) { _, handle in
                        RoomFaceView(seat: room.seat(handle), side: 18, cell: 2.6)
                            .overlay(Circle().stroke(Look.panel, lineWidth: look.isClassic ? 1.5 : 0))
                    }
                }
                Text(verbatim: "\(peek.replies) 条回复").font(.system(size: 12, weight: .semibold, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Color.signal).fixedSize()
                if peek.unread > 0 {
                    Text(verbatim: "\(peek.unread) 条新").font(.system(size: 10.5, weight: .bold, design: look.isClassic ? .default : .monospaced)).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1).background(RoundedRectangle(cornerRadius: look.isClassic ? 999 : 0, style: .continuous).fill(Color.signal))
                }
                Text("最后 @\(peek.last) · \(peek.lastAt)").font(.system(size: 11.5)).foregroundStyle(Look.faint).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                LookGlyph(icon: .chevronRight, symbol: "chevron.right", size: 10).foregroundStyle(Look.faint)
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? 8 : 0, style: .continuous).fill(Look.raised.opacity(look.isClassic ? 0.7 : 1)))
            .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 8 : 0, style: .continuous).strokeBorder(Look.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// One of a topic's last replies under the message it hangs from: who, and their words in a line; a click opens the
/// topic.
struct RoomTopicReplyLine: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    let reply: RoomTopicInfo.Reply
    /// The channel it is in, when it is the one read (its members' faces); nil on the Topics page.
    let room: Room?
    var open: () -> Void = {}
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    private var words: String {
        if reply.deleted { return "（已删除）" }
        if !reply.text.isEmpty { return RoomText.quoteHead(reply.text, handles: Set(room?.seats.map(\.handle) ?? []), limit: 160) }
        return reply.files > 0 ? "[文件]" : ""
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                RoomFaceView(seat: room?.seat(reply.from), side: 16, cell: 2.4)
                Text(reply.from == Room.you ? youWord : reply.from).font(.system(size: 12, weight: .semibold)).foregroundStyle(Look.ink2).fixedSize()
                // Its Markdown as it reads (`code`, **bold**), links stripped so clicking opens the topic (#5333).
                Text(DispatchMarkdown.preview(words))
                    .font(.system(size: 12.5)).foregroundStyle(Look.ink2).lineLimit(1).truncationMode(.tail)
            }
            .padding(.horizontal, 6).padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0, style: .continuous).fill(hovering ? Look.hover : Color.clear))
            .frame(maxWidth: 760, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("打开话题")
    }
}

/// A reply given in a topic and sent to the whole room as well: which topic, above it; a click opens it.
struct RoomFromTopicLine: View {
    let title: String
    /// Sent to the room as well; else said in the topic alone.
    var also = true
    var open: () -> Void = {}
    private var label: AttributedString {
        var out = AttributedString("回复了话题「")
        out.append(DispatchMarkdown.preview(title))
        out.append(AttributedString(also ? "」· 同时发到群" : "」"))
        return out
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 5) {
                LookGlyph(icon: .arrowTurnDownRight, symbol: "arrow.turn.down.right", size: 10)
                Text(label).font(.system(size: 11.5)).lineLimit(1)
            }
            .foregroundStyle(Look.faint)
        }
        .buttonStyle(.plain)
        .help("打开这个话题")
    }
}

extension RoomTopicPeek {
    /// What the timeline shows of the topic hanging from `root`.
    /// `you`: what the user is called on the room's node (`\.youWord`).
    static func of(_ info: RoomTopicInfo, root: RoomMessage, room: Room, you: String) -> RoomTopicPeek {
        let lastAt = info.last.map { TimeText.at(Date(timeIntervalSince1970: Double($0.at) / 1000)) } ?? ""
        return RoomTopicPeek(replies: info.replies, faces: info.people.filter { $0 != Room.you || info.people.count == 1 }, last: info.last.map { Room.word($0.from, you: you, at: false) } ?? "", lastAt: lastAt,
                             unread: info.news ? 1 : 0, task: taskOf(root, room: room),
                             following: info.following, closed: info.closed?.text, recent: info.recent)
    }

    /// A topic's status (user #837): the one given to it. (A first message about a status of another topic is not
    /// this one's.)
    static func taskOf(_ root: RoomMessage, room: Room) -> RoomTask? {
        room.tasks.first { $0.topic == root.seq } ?? root.task.flatMap { n in room.tasks.first { $0.n == n && $0.topic == nil } }
    }

    /// A topic's title: its status's (user #837), or the first words of the message it hangs from.
    static func title(_ root: RoomMessage?, n: Int, room: Room) -> String {
        if let task = room.tasks.first(where: { $0.topic == n }) ?? root.flatMap({ taskOf($0, room: room) }) { return task.title }
        guard let root, !root.deleted else { return "#\(n)" }
        let head = RoomText.quoteHead(root.text, handles: Set(room.seats.map(\.handle)))
        return head.isEmpty ? "#\(n)" : head
    }
}

/// A topic at the side of the room: its first message, the replies under it, the box to answer in. A task's topic
/// has its state, owner and what it waits for at the top. Closed, it says what it came to; a reply opens it again.
struct RoomTopicPanel: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    @Bindable var model: RoomsModel
    let room: Room
    let n: Int
    @State private var conclusion = ""
    @State private var draftHeight: CGFloat = ComposeField.minHeight
    @Environment(\.interfaceLook) private var look
    private static var boxHeight: CGFloat { ComposeField.minHeight + 12 }

    /// The conversation's first, which its state is of (review #1687): opened from an answer of a chain, the chain's.
    private var head: Int { model.topicHead ?? n }
    private var info: RoomTopicInfo? { room.topics[head] ?? room.topics[n] }
    /// A chain of answers no topic hangs from yet (lead #1548): nothing to follow (the service counts the user's by
    /// who began it or answered) nor to end — its state can be set, and a reply here makes it a topic.
    /// A message of it gone to: brought to the middle, lit a moment (as the timeline's).
    private func light(_ seq: Int, _ proxy: ScrollViewProxy) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(seq, anchor: .center) }
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(.easeOut(duration: 0.4)) { if model.topicLit == seq { model.topicLit = nil } }
        }
    }

    private var isThread: Bool { room.threads[head] != nil && room.topics[head] == nil }
    /// The message it hangs from: the conversation's first (review #1717), opened from an answer of its chain.
    private var root: RoomMessage? { model.topicThread.first { $0.seq == head } ?? room.messages.first { $0.seq == head } }
    /// The room with the topic's messages: its reads kept (user #707: 0/1 已读 on what had been read).
    private var thread: Room { room.with(messages: model.topicThread) }
    private var peek: RoomTopicPeek? { info.flatMap { i in root.map { RoomTopicPeek.of(i, root: $0, room: room, you: youWord) } } }

    var body: some View {
        VStack(spacing: 0) {
            header
            HairRule(color: Look.line)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        let rows = RoomRow.rows(thread, task: nil)
                        if let first = rows.first {
                            RoomMessageRow(row: first, room: thread, actions: RoomRowActions(card: model.opensCard(you: false), lit: model.topicLit == first.id, threadRoot: n).withFiles(of: model, inTopic: true))
                                .id(first.id)
                        }
                        HStack(spacing: 8) {
                            Text("\(max(rows.count - 1, 0)) 条回复").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Look.faint)
                            Rectangle().fill(Look.line).frame(height: 1)
                        }
                        .padding(.horizontal, 18).padding(.vertical, 8)
                        ForEach(rows.dropFirst()) { row in
                            // An answer said in the room, or a reply sent there as well: marked Channel (#5333).
                            let m = row.message
                            RoomMessageRow(row: row, room: thread, actions: RoomRowActions(card: model.opensCard(you: false), lit: model.topicLit == row.id, threadRoot: n, inRoom: m.topic == nil || m.alsoRoom).withFiles(of: model, inTopic: true))
                                .id(row.id)
                        }
                        Color.clear.frame(height: 1).id("topicEnd")
                    }
                    .padding(.bottom, 10)
                }
                .onChange(of: model.topicThread.last?.seq) {
                    // A message gone to by its number (lead #1582) is brought into sight, not the end.
                    if let lit = model.topicLit, model.topicThread.contains(where: { $0.seq == lit }) { light(lit, proxy) }
                    else { DispatchQueue.main.async { proxy.scrollTo("topicEnd", anchor: .bottom) } }
                }
                .onChange(of: model.topicLit) { if let lit = model.topicLit, model.topicThread.contains(where: { $0.seq == lit }) { light(lit, proxy) } }
                .onAppear { if let lit = model.topicLit, model.topicThread.contains(where: { $0.seq == lit }) { light(lit, proxy) } }
            }
            HairRule(color: look.isClassic ? .clear : Look.line)
            if let closed = info?.closed { closedLine(closed) }
            writer
        }
        .background(Look.panel)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                // Opened from the channel's list: back to it (user #833).
                if model.topicList {
                    Button { model.openTopic = nil } label: { LookGlyph(icon: .back, symbol: "chevron.left", size: 12).foregroundStyle(Look.ink2) }
                        .buttonStyle(.plain).help("回到话题列表")
                }
                Text("话题").mono(12, weight: .semibold).foregroundStyle(Look.faint)
                Text(DispatchMarkdown.preview(RoomTopicPeek.title(root, n: head, room: room))).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Look.ink).lineLimit(1)
                Spacer(minLength: 4)
                if !isThread {
                    let following = peek?.following ?? false
                    Button { model.followTopic(!following) } label: {
                        HStack(spacing: 4) {
                            LookGlyph(icon: following ? .bellFilled : .bell, symbol: following ? "bell.fill" : "bell", size: 11)
                            Text(following ? "已关注" : "关注").font(.system(size: 11.5))
                        }
                        .foregroundStyle(Look.ink2)
                    }
                    .buttonStyle(.plain)
                    .help("关注的话题有新回复时提醒你")
                }
                if !isThread, info?.closed == nil {
                    Button { model.closingTopic.toggle(); conclusion = "" } label: { Text("结束").font(.system(size: 11.5)).foregroundStyle(Look.ink2) }
                        .buttonStyle(.plain).help("写一句结论，结束这个话题：群里只留一行")
                }
                Button { model.openTopic = nil } label: { LookGlyph(icon: .close, symbol: "xmark", size: 12).foregroundStyle(Look.faint) }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction).help("关上话题")
            }
            if let task = room.tasks.first(where: { $0.topic == head }) ?? room.tasks.first(where: { $0.topic == n }) {
                HStack(spacing: 10) {
                    // Changed here as on the board (user #633); the status taken away, a topic as any other (#837).
                    Menu {
                        ForEach([RoomTask.State.todo, .doing, .blocked, .done], id: \.self) { state in
                            Button(RoomTaskStateChip.word(state.rawValue)) { model.setTask(task.n, state: state) }.disabled(task.state == state)
                        }
                        Divider()
                        Button("去掉状态") { model.deleteTask(task.n) }
                    } label: { RoomTaskStateChip(state: task.state.rawValue, menu: true) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    // Its first not known yet (being read, or an empty page): nothing changed by it (review #1864).
                    .disabled(model.topicHead == nil)
                    Menu {
                        Button("没人负责") { model.setTask(task.n, owner: nil) }
                        Divider()
                        Button(youWord) { model.setTask(task.n, owner: Room.you) }
                        ForEach(room.sessions, id: \.handle) { seat in Button("@\(seat.handle)") { model.setTask(task.n, owner: seat.handle) } }
                    } label: {
                        HStack(spacing: 5) {
                            Text("负责").font(.system(size: 11.5)).foregroundStyle(Look.faint)
                            if let owner = task.owner {
                                RoomFaceView(seat: room.seat(owner), side: 16, cell: 2.4)
                                Text(owner == Room.you ? youWord : "@" + owner).font(.system(size: 12)).foregroundStyle(Look.ink)
                            } else {
                                Text("没人").font(.system(size: 12)).foregroundStyle(Look.faint)
                            }
                        }
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .disabled(model.topicHead == nil)
                    .help("交给谁做")
                    if task.state == .blocked, let note = task.note {
                        Text(note).font(.system(size: 11.5)).foregroundStyle(Color.waiting).lineLimit(1).truncationMode(.tail)
                    }
                    Spacer()
                }
            } else if info?.closed == nil {
                // Any topic may be worked on (user #837): given a status, to do, and someone to do it.
                Menu {
                    Button("设为待办") { model.track(topic: n, owner: nil) }
                    Divider()
                    Button("交给 \(youWord)") { model.track(topic: n, owner: Room.you) }
                    ForEach(room.sessions, id: \.handle) { seat in Button("交给 @\(seat.handle)") { model.track(topic: n, owner: seat.handle) } }
                } label: {
                    HStack(spacing: 4) {
                        LookGlyph(icon: .plusCircle, symbol: "plus.circle", size: 11)
                        Text("设状态").font(.system(size: 11.5))
                    }
                    .foregroundStyle(Look.ink2)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("给这个话题加上状态（待办、进行中、卡住、完成）和负责人，它就是一件要做的事")
            }
            if let people = info?.people, !people.isEmpty {
                HStack(spacing: 6) {
                    HStack(spacing: -4) {
                        ForEach(people, id: \.self) { handle in RoomFaceView(seat: room.seat(handle), side: 16, cell: 2.4) }
                    }
                    Text("只有参与的人会收到这里的消息；@ 别人会把他拉进来").font(.system(size: 11.5)).foregroundStyle(Look.faint)
                }
            }
            if model.closingTopic, !isThread {
                HStack(spacing: 6) {
                    RoomField(prompt: "结论，一句话", text: $conclusion, submit: { if !conclusion.trimmingCharacters(in: .whitespaces).isEmpty { model.closeTopic(conclusion) } })
                    Button { model.closeTopic(conclusion) } label: { BracketLabel(word: "Close Topic", key: "↩") }
                        .buttonStyle(BracketButtonStyle(role: .primary)).disabled(conclusion.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func closedLine(_ closed: RoomTopicInfo.Closed) -> some View {
        HStack(spacing: 6) {
            LookGlyph(icon: .check, symbol: "checkmark.circle.fill", size: 11).foregroundStyle(Color.ok)
            Text(DispatchMarkdown.preview("已结：" + DispatchMarkdown.stripFenceLines(closed.text))).font(.system(size: 12)).foregroundStyle(Look.ink2).lineLimit(2)
            Spacer(minLength: 4)
            Button { model.closeTopic("") } label: { Text("重新打开").font(.system(size: 11.5)).foregroundStyle(Color.signal) }.buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.top, 8)
    }

    private var writer: some View {
        VStack(alignment: .leading, spacing: 7) {
            // What goes with the reply (user #707: 话题里不能粘贴图片): pasted, dropped or picked, as in the room's box.
            if !model.topicFiles.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(model.topicFiles, id: \.self) { path in
                        HStack(spacing: 6) {
                            if let image = model.attachedThumb(path) {
                                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: 28, height: 28).clipped()
                                    .framed(Look.line, radius: 0).onTapGesture { model.previewAttached(path) }
                            } else {
                                LookGlyph(glyph: "⎘", symbol: "paperclip", size: 12)
                            }
                            Text((path as NSString).lastPathComponent).mono(12).lineLimit(1).truncationMode(.middle).help(path)
                            Button { model.detachFromTopic(path) } label: { LookGlyph(glyph: "×", symbol: "xmark", size: 12) }.buttonStyle(.plain).help("Remove")
                        }
                        .foregroundStyle(Look.ink2)
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button { model.pickFiles(to: .topic) } label: {
                    LookGlyph(glyph: "+", symbol: "plus", size: 14).foregroundStyle(Look.ink2).frame(width: 22, height: Self.boxHeight).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.uploading > 0 ? "正在上传…" : "Attach Files")
                // `@` offers the members, as the room's box does (user #2520).
                ComposeField(text: $model.topicDraft, height: $draftHeight, focusRequests: model.topicFocusRequests, insert: nil, label: "Topic Reply",
                             placeholder: "回复话题…  @ 唤醒成员", replace: model.topicReplace, onKey: { model.topicKey($0) },
                             onCaret: { model.topicCaretMoved($0, $1) }, onSubmit: { model.sendInTopic() }, onFiles: { model.attach(urls: $0, to: .topic) },
                             onPasteAttachments: { model.pasteFromClipboard(to: .topic) }, onFocus: { _ in })
                    .frame(height: min(max(draftHeight, ComposeField.minHeight), ComposeField.maxHeight))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .grounded(Look.raised, radius: Look.controlRadius)
                    .framed(Look.line, radius: Look.controlRadius)
                Button { model.sendInTopic() } label: {
                    if look.isClassic {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 22))
                            .foregroundStyle(model.canSendInTopic ? Color.signal : Look.faint)
                            .frame(height: Self.boxHeight)
                    } else {
                        PixelIconView(icon: .send, color: model.canSendInTopic ? Look.ground : Look.faint)
                            .frame(width: 26, height: Self.boxHeight)
                            .background(model.canSendInTopic ? Look.ink : Look.raised)
                            .overlay(Rectangle().strokeBorder(model.canSendInTopic ? Color.clear : Look.line, lineWidth: 1))
                    }
                }
                .buttonStyle(.plain).disabled(!model.canSendInTopic)
            }
            // The names over the box, their foot on its top edge (as over the room's box).
            .overlay(alignment: .top) {
                Color.clear.frame(maxWidth: .infinity).frame(height: 0)
                    .overlay(alignment: .bottomLeading) {
                        if !model.topicNames.names.isEmpty {
                            RoomNamesList(room: room, names: model.topicNames.names, index: model.topicNames.index) { model.takeInTopic($0) }
                                .padding(.leading, 30).padding(.bottom, 4)
                        }
                    }
            }
            .zIndex(model.topicNames.names.isEmpty ? 0 : 2)
            Toggle(isOn: $model.topicAlso) {
                HStack(spacing: 6) {
                    Text("同时发送到群").font(.system(size: 12)).foregroundStyle(Look.ink)
                    Text("群里的人都能看到这条，但不会叫醒没被 @ 的成员").font(.system(size: 11)).foregroundStyle(Look.faint).lineLimit(1)
                }
            }
            .toggleStyle(.checkbox)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

#if DEBUG
/// The made-up room the design is drawn on.
@MainActor
enum RoomTopicDesign {
    static var on = false
    /// The topic open at the side, by its first message.
    static var open: Int?
    static var board = false
    /// The channel's topics listed at its side; the Topics page in place of the channel.
    static var list = false
    static var page = false

    static func at(_ minutes: Int64) -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) - minutes * 60_000 }
    static func hm(_ minutes: Int64) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: Date(timeIntervalSince1970: Double(at(minutes)) / 1000))
    }
    static func j(_ s: String) -> String { String(data: try! JSONEncoder().encode(s), encoding: .utf8)! }

    static func task(_ n: Int, _ title: String, _ state: String, owner: String?, after: [Int] = [], note: String? = nil) -> RoomTask {
        try! JSONDecoder().decode(RoomTask.self, from: Data("""
        {"n":\(n),"title":\(j(title)),"state":"\(state)","owner":\(owner.map { "\"\($0)\"" } ?? "null"),"by":"you","updatedAt":\(at(5)),"after":\(after),"note":\(note.map(j) ?? "null")}
        """.utf8))
    }

    static func room(id: String, messages: [String], tasks: String = "[]", topics: String = "{}", receipts: String = "{}", reads: String = "{}") -> Room {
        let seatsJSON = String(data: try! JSONSerialization.data(withJSONObject: seatsRaw), encoding: .utf8)!
        let json = """
        {"room":{"id":"\(id)","name":"重构登录模块","topic":"接口先定，三端跟着改","paused":false,"lastSeq":40,"readSeq":40},
         "seats":\(seatsJSON),"messages":[\(messages.joined(separator: ","))],"receipts":\(receipts),"reads":\(reads),"notes":null,
         "folder":"/Users/you/Library/Application Support/AgentSwitch/room-files/login","tasks":\(tasks),"claims":[],"topics":\(topics)}
        """
        return try! JSONDecoder().decode(Room.self, from: Data(json.utf8))
    }

    static let seatsRaw: [[String: Any]] = [
        ["handle": "you", "kind": "user", "joinedAt": 0, "addedBy": "you", "canAdd": true, "byAgent": false],
        ["handle": "daemon", "kind": "session", "terminal": "t1", "avatar": ["classic": ["kind": "emoji", "emoji": "🦊", "bg": 2]], "face": ["rows": ["#.#.#", ".###.", "##.##", ".#.#.", "#...#"], "color": 0], "joinedAt": 0, "addedBy": "you", "canAdd": true, "byAgent": false, "state": "busy",
         "card": ["agent": "claude-code", "name": "daemon", "cwd": "/Users/you/Projects/Shop/server", "model": "claude-opus-5-5", "mode": "default"]],
        ["handle": "mac-app", "kind": "session", "terminal": "t2", "avatar": ["classic": ["kind": "emoji", "emoji": "🐼", "bg": 4]], "face": ["rows": [".###.", "#.#.#", "#####", "..#..", ".#.#."], "color": 6], "joinedAt": 0, "addedBy": "you", "canAdd": false, "byAgent": false, "state": "busy",
         "card": ["agent": "codex", "name": "Mac App", "cwd": "/Users/you/Projects/Shop/mac", "model": "gpt-6-sol", "mode": "default"]],
        ["handle": "ios-app", "kind": "session", "terminal": "t3", "avatar": ["classic": ["kind": "emoji", "emoji": "🐙", "bg": 7]], "face": ["rows": ["##.##", "#...#", ".###.", "#.#.#", "##.##"], "color": 3], "joinedAt": 0, "addedBy": "you", "canAdd": false, "byAgent": false, "state": "idle",
         "card": ["agent": "opencode", "name": "ios-app", "cwd": "/Users/you/Projects/Shop/ios", "model": "deepseek-flash", "mode": "default"]],
        ["handle": "web", "kind": "session", "terminal": "t4", "avatar": ["classic": ["kind": "emoji", "emoji": "🐨", "bg": 5]], "face": ["rows": ["#...#", ".#.#.", "#####", "#.#.#", ".###."], "color": 8], "joinedAt": 0, "addedBy": "you", "canAdd": false, "byAgent": false, "state": "idle",
         "card": ["agent": "claude-code", "name": "web", "cwd": "/Users/you/Projects/Shop/web", "model": "claude-sonnet-5-5", "mode": "default"]],
    ]

    static func m(_ seq: Int, _ from: String, _ text: String, _ minutes: Int64, task: Int? = nil, to: [String] = [], topic: Int? = nil, also: Bool = false, replyTo: Int? = nil) -> String {
        "{\(replyTo.map { "\"replyTo\":\($0)," } ?? "")\"seq\":\(seq),\"from\":\"\(from)\",\"to\":[\(to.map { "\"\($0)\"" }.joined(separator: ","))],\(task.map { "\"task\":\($0)," } ?? "")\(topic.map { "\"topic\":\($0)," } ?? "")\(also ? "\"alsoRoom\":true," : "")\"text\":\(j(text)),\"at\":\(at(minutes))}"
    }

    static func r(_ seq: Int, _ from: String, _ text: String, _ minutes: Int64) -> String {
        "{\"seq\":\(seq),\"from\":\"\(from)\",\"text\":\(j(text)),\"at\":\(at(minutes)),\"files\":0}"
    }

    static func t(_ replies: Int, last: (Int, String, Int64), people: [String], closed: String? = nil, follow: Bool = true, seen: Int = 0, recent: [String] = []) -> String {
        "{\"recent\":[\(recent.joined(separator: ","))],\"following\":\(follow),\"replies\":\(replies),\"last\":{\"seq\":\(last.0),\"from\":\"\(last.1)\",\"at\":\(at(last.2))},\"people\":[\(people.map { "\"\($0)\"" }.joined(separator: ","))],\(closed.map { "\"closed\":{\"at\":\(at(60)),\"by\":\"daemon\",\"text\":\(j($0))}," } ?? "")\"followers\":\(follow ? "[\"you\"]" : "[]"),\"seen\":\(seen)}"
    }

    static let tasksJSON = """
    [{"n":1,"title":"定登录接口","state":"done","owner":"daemon","by":"you","updatedAt":\(at(60)),"topic":1,"note":"/login 返回加 expiresAt"},
     {"n":2,"title":"Mac 的模型跟着改","state":"doing","owner":"mac-app","by":"daemon","updatedAt":\(at(12)),"after":[1],"topic":8},
     {"n":3,"title":"iPhone 的模型跟着改","state":"blocked","owner":"ios-app","by":"daemon","updatedAt":\(at(12)),"after":[1],"note":"等你信任文件夹","topic":9},
     {"n":4,"title":"发一版","state":"todo","owner":null,"by":"you","updatedAt":\(at(5)),"after":[2,3]}]
    """

    /// The room's talk: the topics' first messages, what was said to all, a reply sent to the room as well.
    static var main: Room {
        room(id: "login", messages: [
            m(1, "you", "@daemon 登录接口的返回里加一个 `expiresAt`，改完告诉另外两边。", 95, task: 1, to: ["daemon"]),
            m(8, "daemon", "接口定了，Mac 和 iPhone 两边的模型要跟着加 `expiresAt`（毫秒）。我开了两个话题，各自领走。", 58, task: 2, to: ["mac-app"]),
            m(9, "daemon", "iPhone 这边同样加 `expiresAt`，注意旧缓存里没有这个字段，要给默认值。", 57, task: 3, to: ["ios-app"]),
            m(14, "web", "首页登录后跳回原页面的问题，根因在回调地址，我开个话题单独说，免得刷屏。", 40, to: ["daemon"]),
            m(19, "ios-app", "iPhone 上也是这样，登录后回到了首页。", 34, replyTo: 14),
            m(21, "you", "大家注意：今晚 8 点前不要动 main 分支，我在打包。", 20),
            m(30, "mac-app", "@you 模型加好了，测试都过了。要不要现在就发一版？", 3, task: 2, to: ["you"], topic: 8, also: true),
        ], tasks: tasksJSON, topics: """
        {"1":\(t(6, last: (7, "daemon", 62), people: ["you", "daemon", "mac-app", "ios-app"], closed: "/login 返回加 expiresAt（Unix 毫秒），见 interface.md", seen: 7)),
         "8":\(t(5, last: (30, "mac-app", 3), people: ["daemon", "mac-app"], seen: 13, recent: [r(22, "mac-app", "改完了：`Session.swift` 加字段，`LoginTests` 新增 3 个用例，全过。", 12), r(30, "mac-app", "@you 模型加好了，测试都过了。要不要现在就发一版？", 3)])),
         "9":\(t(3, last: (20, "ios-app", 12), people: ["daemon", "ios-app"], seen: 20, recent: [r(17, "daemon", "旧缓存没有这个字段时，按 0 处理，下次登录会刷新。", 30), r(20, "ios-app", "要先信任 iOS 那个文件夹我才能改。", 12)])),
         "14":\(t(6, last: (27, "daemon", 14), people: ["web", "daemon", "you"], seen: 16, recent: [r(26, "you", "@web @daemon 好，那我先合进去。回调地址迁移的事记得也写进交接文档里，下次换域名的时候别再漏了。", 14), r(27, "daemon", "好，这个话题可以结了。结论我写到 `notes` 里。", 14)]))}
        """, receipts: #"{"26":{"web":"queued"}}"#, reads: #"{"26":["daemon"]}"#)
    }

    static let peeks: [Int: RoomTopicPeek] = [
        1: RoomTopicPeek(replies: 6, faces: ["daemon", "mac-app", "ios-app"], last: "daemon", lastAt: hm(62), task: task(1, "定登录接口", "done", owner: "daemon"), closed: "/login 返回加 expiresAt（Unix 毫秒），见 interface.md"),
        8: RoomTopicPeek(replies: 5, faces: ["mac-app", "daemon"], last: "mac-app", lastAt: hm(3), unread: 2, task: task(2, "Mac 的模型跟着改", "doing", owner: "mac-app", after: [1])),
        9: RoomTopicPeek(replies: 3, faces: ["ios-app", "daemon"], last: "ios-app", lastAt: hm(12), task: task(3, "iPhone 的模型跟着改", "blocked", owner: "ios-app", after: [1], note: "等你信任文件夹")),
        14: RoomTopicPeek(replies: 5, faces: ["web", "daemon"], last: "daemon", lastAt: hm(14), unread: 2),
    ]

    /// Replies given in a topic and sent to the room as well.
    static let fromTopic: [Int: String] = [30: "Mac 的模型跟着改"]

    /// The topics the user follows, in this room and another.
    static var followed: [FollowedTopic] {
        [FollowedTopic(room: "login", roomName: "重构登录模块", n: 8, title: "接口定了，Mac 和 iPhone 两边的模型要跟着加 expiresAt（毫秒）。", replies: 5,
                       last: .init(seq: 30, from: "mac-app", at: at(3), text: "@you 模型加好了，测试都过了。要不要现在就发一版？"), unseen: true,
                       recent: [.init(seq: 22, from: "mac-app", text: "改完了：`Session.swift` 加字段，`LoginTests` 新增 3 个用例，全过。", at: at(12)),
                                .init(seq: 30, from: "mac-app", text: "@you 模型加好了，测试都过了。要不要现在就发一版？", at: at(3))],
                       task: .init(n: 2, title: "Mac 的模型跟着改", state: "doing", owner: "mac-app")),
         FollowedTopic(room: "release", roomName: "发布检查", n: 4, title: "1.6 的发布清单", replies: 9,
                       last: .init(seq: 31, from: "daemon", at: at(25), text: "签名和公证都过了，等你点头。"), unseen: true,
                       recent: [.init(seq: 29, from: "web", text: "网页的更新说明写好了，放在 `release-notes.md`。", at: at(31)),
                                .init(seq: 31, from: "daemon", text: "签名和公证都过了，等你点头。", at: at(25))]),
         FollowedTopic(room: "login", roomName: "重构登录模块", n: 14, title: "首页登录后跳回原页面的问题，根因在回调地址，我开个话题单独说，免得刷屏。", replies: 7,
                       last: .init(seq: 27, from: "daemon", at: at(14), text: "好，这个话题可以结了。结论我写到 notes 里。"), unseen: false,
                       recent: [.init(seq: 26, from: "you", text: "@web @daemon 好，那我先合进去。回调地址迁移的事记得也写进交接文档里。", at: at(14)),
                                .init(seq: 27, from: "daemon", text: "好，这个话题可以结了。结论我写到 `notes` 里。", at: at(14))]),
         FollowedTopic(room: "login", roomName: "重构登录模块", n: 1, title: "@daemon 登录接口的返回里加一个 expiresAt，改完告诉另外两边。", replies: 6,
                       last: .init(seq: 7, from: "daemon", at: at(62), text: "接口定了。"), unseen: false, closed: true,
                       task: .init(n: 1, title: "定登录接口", state: "done", owner: "daemon"))]
    }

    /// The topic open at the side: its first message and the replies.
    static func thread(_ root: Int) -> (Room, RoomTopicPeek, String)? {
        guard let peek = peeks[root] else { return nil }
        switch root {
        case 8:
            return (room(id: "t2", messages: [
                m(8, "daemon", "接口定了，Mac 和 iPhone 两边的模型要跟着加 `expiresAt`（毫秒）。我开了两个话题，各自领走。", 58, task: 2),
                m(10, "mac-app", "领了。先改 `Session`，再补解析的测试。", 55, topic: 8),
                m(12, "mac-app", "@daemon `expiresAt` 是绝对时间还是剩余毫秒数？", 50, topic: 8),
                m(13, "daemon", "绝对时间，Unix 毫秒。", 49, topic: 8),
                m(22, "mac-app", "改完了：`Session.swift` 加字段，`LoginTests` 新增 3 个用例，全过。", 12, topic: 8),
                m(30, "mac-app", "@you 模型加好了，测试都过了。要不要现在就发一版？", 3, topic: 8, also: true),
            ], tasks: tasksJSON), peek, "T2 Mac 的模型跟着改")
        case 14:
            return (room(id: "topic14", messages: [
                m(14, "web", "首页登录后跳回原页面的问题，根因在回调地址，我开个话题单独说，免得刷屏。", 40),
                m(15, "daemon", "说吧。现在线上回调地址是什么？", 39, topic: 14),
                m(16, "web", "还是 `auth.old.example.test`，迁移后没改。", 38, topic: 14),
                m(18, "daemon", "我只改这一项，其他字段不动。改完你复测。", 33, topic: 14),
                m(19, "ios-app", "iPhone 上也是这样，登录后回到了首页。", 34, replyTo: 14),
                m(25, "web", "复测通过：设置页、订单页、首页都跳回原页面了。", 15, topic: 14),
                m(26, "you", "@web @daemon 好，那我先合进去。回调地址迁移的事记得也写进交接文档里，下次换域名的时候别再漏了。", 14, to: ["web", "daemon"], topic: 14),
                m(27, "daemon", "好，这个话题可以结了。结论我写到 `notes` 里。", 14, topic: 14),
            ]), peek, "首页登录后跳回原页面")
        default: return nil
        }
    }
}
#endif

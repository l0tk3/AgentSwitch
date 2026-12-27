import AgentSwitchMacCore
import SwiftUI

/// A member's thinking, at hand in the room (2026-12-10, user #350: 这里有没有办法显示一个快捷的入口看思考过程，然后网络失败的
/// 时候点一下重试): its session's last turn as its record has it — what it was asked, what it thought, the steps it took,
/// what it said — and what it is doing now, read again every two seconds while open. A turn that failed says so, with
/// Retry.
struct RoomThinkingSheet: View {
    @Bindable var model: RoomsModel
    let handle: String
    @State private var read = SeatTurnRead()
    @State private var info: TerminalInfo?
    @Environment(\.interfaceLook) private var look

    private var record: SessionRecord? { read.record }
    private var seat: RoomSeat? { model.room?.seat(handle) }
    /// The design preview's made-up turn: shown as it is, nothing asked.
    @MainActor static var demoItems: [RecordItem]?

    /// The items from the last thing it was asked on: its last turn.
    private var turn: [RecordItem] {
        let items = record?.items ?? Self.demoItems ?? []
        guard let start = items.lastIndex(where: { $0.kind == .user }) else { return Array(items.suffix(6)) }
        return Array(items[start...])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                RoomFaceView(seat: seat, side: 22)
                Text("@\(handle)").mono(look.isClassic ? 14 : 12.5, weight: .semibold).foregroundStyle(Look.ink)
                Text("Thinking").mono(11.5).foregroundStyle(Look.faint)
                Spacer()
                if let seat, let id = seat.terminal, (!seat.isRemote || (model.nodeId == nil && seat.nodeId != nil)) {
                    Button { model.sheet = nil; model.openTerminal?(id, seat.isRemote ? seat.nodeId : nil) } label: { BracketLabel(word: "Terminal") }.buttonStyle(BracketButtonStyle(size: 12))
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(look.isClassic ? Color.clear : Look.raised)
            HairRule(color: Look.line)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let problem = read.problem { Text(problem).font(.system(size: 12.5)).foregroundStyle(Color.failed) }
                        else if record == nil && !read.nothingYet && Self.demoItems == nil { BrailleSpinner().frame(maxWidth: .infinity) }
                        else if turn.isEmpty { Text("它还没有做过什么。").font(.system(size: 12.5)).foregroundStyle(Look.faint) }
                        if let stale = read.stale { Text(stale).font(.system(size: 12)).foregroundStyle(Color.waiting).fixedSize(horizontal: false, vertical: true) }
                        ForEach(turn) { item in itemView(item) }
                        now.id("end")
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 420)
                .onChange(of: record?.rev) { proxy.scrollTo("end", anchor: .bottom) }
            }
            HairRule(color: Look.line)
            HStack(spacing: 10) {
                Spacer()
                Button { model.sheet = nil } label: { BracketLabel(word: "Close", key: "esc") }.buttonStyle(BracketButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 640)
        .roomFloat()
        .task(id: handle) { await follow() }
    }

    /// What it is doing now, or what went wrong.
    @ViewBuilder private var now: some View {
        if let seat, let failed = seat.visibleFailed {
            RoomFailedBox(failed: failed) { model.retry([seat]) }
            // The page says it too, behind this sheet.
            if let said = model.problem { Text(said).font(.system(size: 12)).foregroundStyle(Color.failed).fixedSize(horizontal: false, vertical: true) }
        } else if let retry = seat?.visibleRetrying {
            TimelineView(.periodic(from: .now, by: 1)) { t in
                Label(retry.line(at: t.date), systemImage: "arrow.clockwise").font(.system(size: 12.5)).foregroundStyle(Color.waiting)
            }
        } else if info?.status == "working", seat?.elsewhere != true {
            HStack(spacing: 8) {
                BrailleSpinner()
                Text(seat?.visibleCompacting == true ? "正在压缩上下文…" : "工作中…").font(.system(size: 12.5)).foregroundStyle(Look.ink2)
            }
        }
    }

    @ViewBuilder private func itemView(_ item: RecordItem) -> some View {
        switch item.kind {
        case .user:
            Text(item.text).font(.system(size: 12.5)).foregroundStyle(Look.ink2).lineLimit(6)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous).fill(Look.raised))
        case .answer:
            // Model output, read as the simple view reads it: its Markdown drawn, not shown as marks (user #467).
            MarkdownBlocks(text: item.text, size: 13, color: item.thinking ? Look.ink2 : Look.ink, lineSpacing: 3, blockSpacing: 6)
                .fixedSize(horizontal: false, vertical: true)
        case .note:
            RecordNoteView(item: item, isLatestUnrecovered: false, retrying: false, onRetry: nil, own: {})
        case .work:
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(item.steps.enumerated()), id: \.offset) { _, step in stepView(step) }
                if item.seconds > 0 { Text("用时 \(RecordDisplay.clock(item.seconds))").mono(11).foregroundStyle(Look.faint) }
            }
        }
    }

    @ViewBuilder private func stepView(_ step: RecordStep) -> some View {
        if step.kind == .think {
            // What it thought: the point of this sheet, in full — set off by a quiet line at its side, as a quote is
            // (user #354: 脑子有点难看).
            HStack(alignment: .top, spacing: 10) {
                Capsule().fill(Look.ink2.opacity(0.35)).frame(width: 2)
                MarkdownBlocks(text: step.text, size: 12.5, color: Look.ink2, lineSpacing: 2, blockSpacing: 6).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 7)
            .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: RecordDisplay.symbol(step.kind)).font(.system(size: 11)).foregroundStyle(step.failed ? Color.failed : Look.faint).frame(width: 16)
                Text(step.note ?? step.text).font(.system(size: 12, design: .monospaced)).foregroundStyle(step.failed ? Color.failed : Look.ink2).lineLimit(2).truncationMode(.middle)
            }
        }
    }

    /// Read again every two seconds while the sheet is up. Remote seats proxy through Host A with ETag/304 (`#6229`).
    private func follow() async {
        if Self.demoItems != nil { return }
        guard let seat, let id = seat.terminal else { read.say("它在这个节点上没有终端。"); return }
        let isRemote = seat.isRemote
        let roomId = model.selected
        var recordVersion: String?
        while !Task.isCancelled {
            var reading = false
            do {
                if isRemote {
                    guard let roomId else { return }
                    let now = try await model.client().remoteSeatTerminal(room: roomId, handle: handle)
                    if info?.agentSessionId != now.agentSessionId { recordVersion = nil }
                    info = now
                    read.turn(to: now.agentSessionId)
                    if now.agentSessionId != nil {
                        reading = true
                        if let got = try await model.client().remoteSeatRecord(room: roomId, handle: handle, limit: 40, version: recordVersion) {
                            recordVersion = got.version
                            read.took(got.value)
                        }
                    } else { read.say("它的会话还没开始。") }
                } else {
                    let now = try await model.client().terminal(id: id)
                    info = now
                    read.turn(to: now.agentSessionId)
                    if let session = now.agentSessionId {
                        reading = true
                        read.took(try await model.client().sessionRecord(harness: now.harness, id: session, limit: 40))
                    } else { read.say("它的会话还没开始。") }
                }
            } catch { read.failed(error, reading: reading) }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}

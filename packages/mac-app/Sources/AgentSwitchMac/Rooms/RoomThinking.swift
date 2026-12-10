import AgentSwitchMacCore
import SwiftUI

/// A member's thinking, at hand in the room (2026-12-10, user #350: 这里有没有办法显示一个快捷的入口看思考过程，然后网络失败的
/// 时候点一下重试): its session's last turn as its record has it — what it was asked, what it thought, the steps it took,
/// what it said — and what it is doing now, read again every two seconds while open. A turn that failed says so, with
/// Retry.
struct RoomThinkingSheet: View {
    @Bindable var model: RoomsModel
    let handle: String
    @State private var record: SessionRecord?
    @State private var info: TerminalInfo?
    @State private var problem: String?
    @Environment(\.interfaceLook) private var look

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
                if let id = seat?.terminal {
                    Button { model.sheet = nil; model.openTerminal?(id) } label: { BracketLabel(word: "Terminal") }.buttonStyle(BracketButtonStyle(size: 12))
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(look.isClassic ? Color.clear : Look.raised)
            HairRule(color: Look.line)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let problem { Text(problem).font(.system(size: 12.5)).foregroundStyle(Color.failed) }
                        else if record == nil && Self.demoItems == nil { BrailleSpinner().frame(maxWidth: .infinity) }
                        else if turn.isEmpty { Text("它还没有做过什么。").font(.system(size: 12.5)).foregroundStyle(Look.faint) }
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
        if let failed = seat?.failed {
            VStack(alignment: .leading, spacing: 8) {
                Text("上一轮出错结束：\(failed.line)").font(.system(size: 12.5)).foregroundStyle(Color.failed).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Button { model.retry(seat: handle) } label: { BracketLabel(word: "Retry", key: "↩") }
                    .buttonStyle(BracketButtonStyle(role: .primary)).keyboardShortcut(.return, modifiers: [])
                    .help("让它接着做：在它的终端里发一句 continue。")
            }
        } else if let retry = seat?.retrying {
            TimelineView(.periodic(from: .now, by: 1)) { t in
                Label(retry.line(at: t.date), systemImage: "arrow.clockwise").font(.system(size: 12.5)).foregroundStyle(Color.waiting)
            }
        } else if info?.status == "working" {
            HStack(spacing: 8) {
                BrailleSpinner()
                Text(seat?.compacting == true ? "正在压缩上下文…" : "在干活…").font(.system(size: 12.5)).foregroundStyle(Look.ink2)
            }
        }
    }

    @ViewBuilder private func itemView(_ item: RecordItem) -> some View {
        switch item.kind {
        case .user:
            Text(item.text).font(.system(size: 12.5)).foregroundStyle(Look.ink2).lineLimit(6)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Look.raised))
        case .answer, .note:
            Text(item.text).font(.system(size: 13, design: item.thinking ? .default : .default)).italic(item.thinking)
                .foregroundStyle(item.thinking ? Look.ink2 : Look.ink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        case .work:
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(item.steps.enumerated()), id: \.offset) { _, step in stepView(step) }
                if item.seconds > 0 { Text("用时 \(RecordDisplay.clock(item.seconds))").mono(11).foregroundStyle(Look.faint) }
            }
        }
    }

    @ViewBuilder private func stepView(_ step: RecordStep) -> some View {
        if step.kind == .think {
            // What it thought: the point of this sheet, in full.
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "brain").font(.system(size: 11)).foregroundStyle(Look.faint).frame(width: 16)
                Text(step.text).font(.system(size: 12.5)).italic().foregroundStyle(Look.ink2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: RecordDisplay.symbol(step.kind)).font(.system(size: 11)).foregroundStyle(step.failed ? Color.failed : Look.faint).frame(width: 16)
                Text(step.note ?? step.text).font(.system(size: 12, design: .monospaced)).foregroundStyle(step.failed ? Color.failed : Look.ink2).lineLimit(2).truncationMode(.middle)
            }
        }
    }

    /// Read again every two seconds while the sheet is up.
    private func follow() async {
        if Self.demoItems != nil { return }
        guard let id = seat?.terminal else { problem = "它在这个节点上没有终端。"; return }
        while !Task.isCancelled {
            do {
                let now = try await model.client().terminal(id: id)
                info = now
                if let session = now.agentSessionId {
                    record = try await model.client().sessionRecord(harness: now.harness, id: session, limit: 40)
                    problem = nil
                } else if record == nil { problem = "它的会话还没开始。" }
            } catch { if record == nil { problem = (error as? LocalizedError)?.errorDescription ?? String(describing: error) } }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}

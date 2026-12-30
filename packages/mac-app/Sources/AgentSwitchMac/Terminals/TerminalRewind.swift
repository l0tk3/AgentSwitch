import AgentSwitchMacCore
import SwiftUI

/// A terminal taken back from its own page (2026-12-10, user #395: 我可以在终端页里单独rewind某个session吗？rewind节点除了我的
/// 输入还有chatroom stop hook; #397: 全部agent都做，rewind之后对chatroom透明): its points — what the user typed and each
/// room's message it was given — one picked, and its conversation goes on from before it. The rooms it sits in see
/// nothing change (the service keeps the seat, name and avatar, and hands again what the stretch taken back held).
struct TerminalRewind: Equatable {
    static let agents: Set<String> = ["claude-code", "codex", "pi", "opencode", "agy"]

    let terminal: TerminalInfo
    var points: RewindPoints?
    var picked: String?
    /// Its own edits since put back too (Claude Code's).
    var files = false
    var problem: String?
    var busy = false
}

extension TerminalsModel {
    func startRewind(_ terminal: TerminalInfo) {
        rewinding = TerminalRewind(terminal: terminal)
        let c = client()
        Task {
            do {
                let points = try await c.rewindPoints(terminal: terminal.id)
                guard rewinding?.terminal.id == terminal.id else { return }
                rewinding?.points = points
                rewinding?.picked = points.points.last?.id
            } catch {
                guard rewinding?.terminal.id == terminal.id else { return }
                rewinding?.problem = Self.reason(error)
            }
        }
    }

    func moveRewindPick(_ by: Int) {
        guard let r = rewinding, let points = r.points?.points, !points.isEmpty else { return }
        let at = points.firstIndex { $0.id == r.picked } ?? points.count - 1
        rewinding?.picked = points[min(max(at + by, 0), points.count - 1)].id
    }

    func finishRewind() {
        guard let r = rewinding, !r.busy, let point = r.picked else { return }
        rewinding?.busy = true
        rewinding?.problem = nil
        let c = client()
        Task {
            select(r.terminal.id)
            let previousLayout = layout
            let previousPane = focusPane
            do {
                let done = try await c.rewindTerminal(r.terminal.id, to: point, files: r.files && (r.points?.files ?? false))
                rewinding = nil
                await refresh()
                if done.terminal != r.terminal.id {
                    focusPane = previousPane
                    setLayout(TerminalPanes.show(previousLayout, previousPane, done.terminal))
                    select(done.terminal)
                }
                if !done.restored.isEmpty { say("已退回 \(done.restored.count) 个文件。") }
            } catch {
                rewinding?.busy = false
                rewinding?.problem = Self.reason(error)
            }
        }
    }
}

struct TerminalRewindPanel: View {
    @Bindable var model: TerminalsModel
    @Environment(\.interfaceLook) private var look

    private var r: TerminalRewind? { model.rewinding }

    var body: some View {
        ZStack {
            Button { model.rewinding = nil } label: { Color.black.opacity(0.55) }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel")
            VStack(alignment: .leading, spacing: 0) {
                Text("Rewind \(r?.terminal.name ?? "")").font(.system(size: 14, weight: .bold)).foregroundStyle(Look.ink).lineLimit(1)
                    .padding(.bottom, 4)
                Text("从选中的那一条之前接着做：它和之后的对话都不要了。它在群里的名字和头像不变，被退掉的群消息会再送给它（选中的那条除外）。")
                    .font(.system(size: 12)).foregroundStyle(Look.ink2).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 10)
                list
                if r?.points?.files == true {
                    Button { model.rewinding?.files.toggle() } label: {
                        HStack(spacing: 8) {
                            LookChoice(on: r?.files == true, multi: true, size: 12.5).foregroundStyle(r?.files == true ? Color.signal : Look.ink2)
                            Text("代码也退回（只退它自己改的，别人后来改过的不动）").font(.system(size: 12.5)).foregroundStyle(Look.ink2)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)
                }
                if let problem = r?.problem {
                    Text(problem).font(.system(size: 12)).foregroundStyle(Color.failed).fixedSize(horizontal: false, vertical: true).padding(.top, 8)
                }
                HStack(spacing: 12) {
                    if r?.busy == true { BrailleSpinner(); Text("正在退回…").font(.system(size: 12)).foregroundStyle(Look.ink2) }
                    Spacer()
                    Button { model.rewinding = nil } label: { BracketLabel(word: "Cancel", key: "esc") }
                        .buttonStyle(BracketButtonStyle(size: 12.5))
                    Button { model.finishRewind() } label: { BracketLabel(word: "Rewind", key: "↩") }
                        .buttonStyle(BracketButtonStyle(role: .destructive, size: 12.5))
                        .disabled(r?.picked == nil || r?.busy == true)
                }
                .padding(.top, 14)
            }
            .padding(EdgeInsets(top: 16, leading: 18, bottom: 14, trailing: 18))
            .frame(width: 560)
            .background(look.isClassic ? Look.panel : Look.ground)
            .framed(look.isClassic ? Look.line : Look.ink, radius: 12)
            .background(Group { if !look.isClassic { Checker().offset(x: 6, y: 6) } })
            .shadow(color: .black.opacity(look.isClassic ? 0.4 : 0), radius: 16, y: 6)
        }
    }

    @ViewBuilder private var list: some View {
        if let points = r?.points?.points {
            if points.isEmpty {
                Text("还没有可以退回的地方：它只收到过一条消息。").font(.system(size: 12.5)).foregroundStyle(Look.faint).padding(.vertical, 12)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(points) { point in row(point).id(point.id) }
                        }
                    }
                    .frame(height: min(CGFloat(points.count) * 44, 340))
                    .onAppear { if let last = points.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                    .onChange(of: r?.picked) { _, picked in if let picked { proxy.scrollTo(picked) } }
                }
            }
        } else if r?.problem == nil {
            HStack { Spacer(); BrailleSpinner(); Spacer() }.padding(.vertical, 16)
        }
    }

    private func row(_ point: RewindPoint) -> some View {
        let on = r?.picked == point.id
        return Button { model.rewinding?.picked = point.id } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(point.kind == "room" ? "#\(point.seqs?.map(String.init).joined(separator: ",#") ?? "")" : "you")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(point.kind == "room" ? Color.signal : Look.ink2)
                    .frame(width: 64, alignment: .leading)
                VStack(alignment: .leading, spacing: 1) {
                    Text(point.text.isEmpty ? "（无文字）" : point.text).font(.system(size: 12.5)).foregroundStyle(Look.ink).lineLimit(2)
                    if let room = point.room { Text(room).font(.system(size: 11)).foregroundStyle(Look.faint).lineLimit(1) }
                }
                Spacer(minLength: 4)
                if let at = point.at {
                    Text(Date(timeIntervalSince1970: at / 1000), format: .dateTime.hour().minute())
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Look.faint)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous).fill(on ? Look.ink.opacity(0.12) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

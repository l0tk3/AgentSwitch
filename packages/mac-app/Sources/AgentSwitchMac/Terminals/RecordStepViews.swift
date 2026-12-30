import AgentSwitchMacCore
import SwiftUI

// A step of a run of work in a pane's simple view (docs/simple-view-v0.md §5.1): on its line what the agent said it is
// for, where it said; opened, a command as it was written — whole, in colour — and all it printed.

/// The steps read whole so far: a step that has ended does not change (one still running is asked again when it has
/// printed).
@MainActor
final class RecordStepStore {
    static let shared = RecordStepStore()
    private var held: [String: RecordStepDetail] = [:]

    func held(_ key: String) -> RecordStepDetail? { held[key] }

    func detail(_ source: RecordSource, work: String, n: Int, key: String) async -> RecordStepDetail? {
        if let detail = held[key] { return detail }
        let fetched: RecordStepDetail?
        if let subId = source.subagentId {
            fetched = await source.client().subagentStep(harness: source.harness, id: source.session, subId: subId, work: work, n: n)
        } else {
            fetched = await source.client().sessionStep(harness: source.harness, id: source.session, work: work, n: n)
        }
        guard let detail = fetched else { return nil }
        if held.count > 400 { held.removeAll() }
        held[key] = detail
        return detail
    }

    #if DEBUG
    /// The design preview's: a step without a service.
    func stage(_ key: String, _ detail: RecordStepDetail) { held[key] = detail }
    #endif
}

struct RecordStepLine: View {
    let step: RecordStep
    let verbose: Bool
    /// Where the step is read whole, the run it is of and its place in it (absent: its line is all there is).
    let source: RecordSource?
    let work: String
    let index: Int
    /// The design preview opens one.
    var opened = false
    /// When inside the left-railed expanded work container (`#6951`), outer container supplies the indent.
    var indented = true
    /// The reader is opening or closing it (the record's length changes by their doing).
    var own: () -> Void = {}
    /// Optional drill-down action when this step is a subagent (`kind == .agent`).
    var onOpenSubagent: ((RecordStep) -> Void)? = nil
    @State private var whole = false
    @State private var detail: RecordStepDetail?
    @Environment(\.interfaceLook) private var look

    /// A command opens into itself whole, a step that brought pictures back into them (2026-10-07, user: 这种readpng
    /// 能不能展开后看到真的png内容呢); the other steps say all there is on their line.
    private var opens: Bool {
        guard let source else { return false }
        return step.kind == .run || (step.images > 0 && source.supportsPictures)
    }
    private var opensSubagent: Bool { step.kind == .agent && onOpenSubagent != nil }
    private var isCommand: Bool { step.kind == .run }
    /// Asked again once it has printed (a command still running has not).
    private var key: String { "\(source?.key(work, index) ?? "")/\(step.out?.count ?? -1)" }

    private var parsedTasks: RecordTaskSummary? {
        guard step.kind == .todo else { return nil }
        return RecordDisplay.parseTasks(step.text)
    }

    var body: some View {
        let shown = whole || opened
        let tasks = parsedTasks
        VStack(alignment: .leading, spacing: 4) {
            if opens {
                Button { own(); whole.toggle() } label: { head(open: shown, tasks: tasks).contentShape(Rectangle()) }.buttonStyle(.plain)
            } else if opensSubagent, let onOpenSubagent {
                Button { onOpenSubagent(step) } label: { head(open: false, chevron: true, tasks: tasks).contentShape(Rectangle()) }.buttonStyle(.plain)
            } else {
                head(open: false, tasks: tasks)
            }
            if let tasks {
                taskChecklist(tasks)
            }
            if shown, opens {
                if isCommand {
                    RecordCommandBlock(command: detail?.text ?? step.text)
                    if let out = detail?.out ?? step.out, !out.isEmpty { output(out, lines: nil) }
                    if detail?.clipped == true { Text("很长：只有命令的开头和输出的末尾。").font(.system(size: Look.size(11, look))).foregroundStyle(Look.faint) }
                }
                if step.images > 0, let source, source.supportsPictures { RecordPictures(source: source, item: work, count: step.images, step: index, height: 150).padding(.top, 2) }
            } else {
                // Under what it is for, the command itself on a line.
                if step.note != nil, step.kind == .run {
                    Text(step.text).font(.system(size: Look.size(11, look), design: .monospaced)).foregroundStyle(Look.faint).lineLimit(verbose ? 6 : 1).truncationMode(.tail)
                }
                // What it printed, at a glance: where nothing says what the step was for, or it failed.
                if let out = step.out, !out.isEmpty, step.note == nil || step.failed || verbose { output(out, lines: verbose ? 14 : 4) }
            }
        }
        .padding(.leading, indented ? 17 : 0)
        .task(id: shown && opens && isCommand ? key : "") {
            guard shown, opens, isCommand, let source else { return }
            detail = RecordStepStore.shared.held(key)
            if detail == nil { detail = await RecordStepStore.shared.detail(source, work: work, n: index, key: key) }
        }
    }

    private func head(open: Bool, chevron: Bool = false, tasks: RecordTaskSummary? = nil) -> some View {
        let file = RecordDisplay.namesFile(step)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            // The classic look puts a small picture of the kind before the line; the pixel look's word is its mark.
            if look.isClassic {
                Image(systemName: RecordDisplay.symbol(step.kind)).font(.system(size: 11.5)).foregroundStyle(step.failed ? Color.failed : Look.ink2)
                    .frame(width: 16, alignment: .center)
            }
            Text(RecordDisplay.label(step)).mono(Look.size(11.5, look), weight: .medium).foregroundStyle(step.failed ? Color.failed : Look.ink.opacity(0.75)).lineLimit(1)
                .layoutPriority(1)
            if let tasks {
                Text(tasks.headline)
                    .font(look.isClassic ? .system(size: Look.size(11.5, look)) : .system(size: Look.size(11, look), design: .monospaced))
                    .foregroundStyle(Look.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if let note = step.note {
                Text(note).font(.system(size: Look.size(12.5, look))).foregroundStyle(Look.ink.opacity(0.85)).lineLimit(2)
            } else if opens, isCommand {
                Text(step.text).font(.system(size: Look.size(11.5, look), design: .monospaced)).foregroundStyle(Look.ink2).lineLimit(verbose ? 6 : 2).truncationMode(.tail)
            } else {
                // A file by the end of its path (its name); a command or a query from its start.
                Text(step.text).font(.system(size: Look.size(11.5, look), design: .monospaced)).foregroundStyle(Look.ink2)
                    .lineLimit(verbose ? 6 : file ? 1 : 2).truncationMode(file ? .head : .tail).textSelection(.enabled)
            }
            if opens { RecordFold(open: open) }
            Spacer(minLength: 0)
            if step.added != nil || step.removed != nil { RecordDiffStat(added: step.added ?? 0, removed: step.removed ?? 0, plain: true) }
            if chevron {
                LookGlyph(glyph: ">", symbol: "chevron.right", size: 9.5).foregroundStyle(Look.faint)
            }
        }
    }

    private func taskChecklist(_ summary: RecordTaskSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(summary.items) { task in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    taskMark(task.status)
                    Text(task.title)
                        .font(look.isClassic ? .system(size: Look.size(11.5, look)) : .system(size: Look.size(11, look), design: .monospaced))
                        .foregroundStyle(taskColor(task.status))
                        .lineLimit(2)
                }
            }
            if summary.truncated {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(look.isClassic ? "…" : "[…]")
                        .font(.system(size: Look.size(10.5, look), design: .monospaced))
                        .foregroundStyle(Look.faint)
                        .frame(width: look.isClassic ? 12 : nil)
                    Text(summary.trailingInProgress ? "More steps in progress…" : "More steps…")
                        .font(look.isClassic ? .system(size: Look.size(11, look)) : .system(size: Look.size(10.5, look), design: .monospaced))
                        .foregroundStyle(Look.faint)
                }
            }
        }
        .padding(.leading, look.isClassic ? 22 : 12)
        .padding(.top, 1)
    }

    @ViewBuilder
    private func taskMark(_ status: RecordTaskItem.Status) -> some View {
        if look.isClassic {
            switch status {
            case .done:
                Image(systemName: "checkmark").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Color.ok).frame(width: 12)
            case .inProgress:
                Image(systemName: "arrowtriangle.right.fill").font(.system(size: 8.5)).foregroundStyle(Color.signal).frame(width: 12)
            case .failed:
                Image(systemName: "xmark").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Color.failed).frame(width: 12)
            case .skipped:
                Image(systemName: "minus").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Look.faint).frame(width: 12)
            case .pending:
                Image(systemName: "circle").font(.system(size: 8.5)).foregroundStyle(Look.faint).frame(width: 12)
            }
        } else {
            let glyph: String = switch status {
            case .done: "[x]"
            case .inProgress: "[>]"
            case .failed: "[!]"
            case .skipped: "[-]"
            case .pending: "[ ]"
            }
            let color: Color = switch status {
            case .done: Color.ok
            case .inProgress: Color.signal
            case .failed: Color.failed
            case .skipped, .pending: Look.faint
            }
            Text(glyph).font(.system(size: Look.size(10.5, look), design: .monospaced)).foregroundStyle(color)
        }
    }

    private func taskColor(_ status: RecordTaskItem.Status) -> Color {
        switch status {
        case .done, .skipped: return Look.faint
        case .inProgress: return Look.ink
        case .failed: return Color.failed
        case .pending: return Look.ink2
        }
    }

    private func output(_ out: String, lines: Int?) -> some View {
        Text(out).font(.system(size: Look.size(11, look), design: .monospaced)).foregroundStyle(step.failed ? Color.failed : Look.ink2)
            .lineSpacing(2).lineLimit(lines).textSelection(.enabled)
            .padding(.horizontal, 9).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Look.code, in: RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0, style: .continuous))
    }
}

/// A command as it was written: its lines kept and wrapped where the block ends, the word each command begins with,
/// what is quoted and comments in colour, `Copy` beside it.
struct RecordCommandBlock: View {
    let command: String
    @State private var copied = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text("$").font(.system(size: Look.size(11.5, look), design: .monospaced)).foregroundStyle(Look.faint)
            Text(Self.coloured(command)).font(.system(size: Look.size(11.5, look), design: .monospaced)).lineSpacing(3).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: copy) { Text(copied ? "Copied" : "Copy") }
                .buttonStyle(QuietButtonStyle(active: copied))
                .mono(Look.size(10.5, look))
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .background(Look.code, in: RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0, style: .continuous))
        .framed(Look.line, radius: look.isClassic ? 6 : 0)
    }

    /// The command's parts, each in its colour: the signal for the word a command begins with, green for what is
    /// quoted (a here-document's body with it), faint for a comment.
    static func coloured(_ command: String) -> AttributedString {
        var text = AttributedString()
        for run in ShellHighlight.runs(command) {
            var part = AttributedString(run.text)
            switch run.kind {
            case .command: part.foregroundColor = Color.signal
            case .string: part.foregroundColor = Color.ok
            case .comment: part.foregroundColor = Look.faint
            case .plain: part.foregroundColor = Look.ink
            }
            text += part
        }
        return text
    }

    private func copy() {
        Clipboard.copy(command)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            copied = false
        }
    }
}

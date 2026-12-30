import AgentSwitchKit
import SwiftUI

// The rows of a session's record (docs/simple-view-v0.md §2, §5; docs/design/concepts/simple-view.html): what you said on
// the right, the agent's answers as Markdown, a run of work as one line that opens into its steps, with what it changed
// beside it. The read-only page of an earlier session and a running terminal's simple view draw the same rows.

/// One item of the record.
struct RecordItemRow: View {
    let item: RecordItem
    /// The verbose transcript: every run open, thinking shown.
    var verbose = false
    /// This run of work is the one still going.
    var running = false
    /// Opens what this run changed (absent where there is nothing to open it with).
    var changes: (() -> Void)?
    /// Which session the pictures sent with a message are asked of (absent before it is known).
    var pictures: RecordPictureSource?
    /// True only for the latest unrecovered turn error in a live terminal's Simple View (`#5617`).
    var isLatestUnrecovered = false
    /// True while a retry send is currently in flight.
    var isRetrying = false
    /// Invokes `"continue"` retry when eligible (always `nil` in read-only transcripts).
    var onRetry: (() -> Void)? = nil
    /// Discovered sub-agents for inline `.agent` timeline rows (`#5887`).
    var subagents: [SubagentSummary] = []
    /// Opens the Option A sub-agent viewer with its narrowed modal scope (`#5887`, `#5984`).
    var onOpenSubagent: ((String, SubagentScope) -> Void)? = nil

    var body: some View {
        switch item.kind {
        case .user where item.from != nil: PeerRow(item: item)
        case .user: UserRow(item: item, pictures: pictures)
        case .answer: AnswerRow(item: item)
        case .work: WorkRow(item: item, verbose: verbose, running: running, changes: changes, source: pictures, subagents: subagents, onOpenSubagent: onOpenSubagent)
        case .note:
            RecordNoteRow(item: item, isLatestUnrecovered: isLatestUnrecovered, isRetrying: isRetrying, onRetry: onRetry)
        }
    }
}

private struct UserRow: View {
    let item: RecordItem
    let pictures: RecordPictureSource?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Group {
                // Typed while it worked: it has not read it yet.
                if item.queued { LookWord("Queued") } else { Text(item.date.relative) }
            }
            .mono(11).foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .trailing)
            if !item.text.isEmpty { UserBubble(text: item.text, faded: item.queued) }
            if item.images > 0 {
                if let pictures {
                    RecordPictures(source: pictures, item: item.id, count: item.images)
                } else {
                    Text(item.images == 1 ? "1 image" : "\(item.images) images").mono(11).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.top, Theme.Space.s)
    }
}

/// Another session's message (docs/talk-v0.md §10.5): not yours, so not your bubble — on the agent's side, under who
/// sent it.
private struct PeerRow: View {
    let item: RecordItem
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("From \(item.from?.isEmpty == false ? item.from! : "Another Session") · \(item.date.relative)").mono(11).foregroundStyle(.tertiary)
            TypedText(text: item.text)
                .foregroundStyle(Theme.ink)
                .padding(.leading, 12).padding(.trailing, 14).padding(.vertical, look.isClassic ? 9 : 10)
                .overlay(alignment: .leading) { Rectangle().fill(Theme.signal).frame(width: look.isClassic ? 3 : 2) }
                .grounded(Theme.raised, radius: look.isClassic ? 10 : 0)
                .framed(look.isClassic ? Color.clear : Theme.line, radius: look.isClassic ? 10 : 0)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, Theme.Space.s)
    }
}

/// Process summary (`thinking`) rendered behind a subtle left guide rail and slight indent so it reads cleanly
/// distinct from both the `Worked` bar above and the full-contrast final reply below (`c5081095`, `#7037`).
struct RecordThinkingBlock: View {
    let text: String
    var selectable = true

    var body: some View {
        let base = MarkdownView(text: text)
            .font(.footnote)
            .foregroundStyle(Theme.secondaryInk)
            .padding(.leading, 11)
            .padding(.vertical, 2)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Theme.line)
                    .frame(width: 1.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        if selectable {
            base.textSelection(.enabled).linkMenu(for: text)
        } else {
            base
        }
    }
}

private struct AnswerRow: View {
    let item: RecordItem
    @State private var whole = false
    @Environment(AppModel.self) private var model
    @Environment(\.openMacFile) private var openMacFile

    var body: some View {
        let head = whole ? nil : RecordDisplay.preview(item.text)
        VStack(alignment: .leading, spacing: 8) {
            // Process summary (`thinking`) sits behind a subtle left guide rail and slight indent (`c5081095`).
            if !item.text.isEmpty {
                if item.thinking {
                    RecordThinkingBlock(text: head ?? item.text)
                } else {
                    MarkdownView(text: head ?? item.text).textSelection(.enabled).linkMenu(for: item.text)
                }
            }
            if !item.files.isEmpty { RecordFileChips(files: item.files) { file in (openMacFile ?? { model.showInFiles($0.folder) })(file) } }
            if head != nil {
                Button { whole = true } label: { Text("Show More").mono(13, weight: .medium) }
                    .buttonStyle(.plain).foregroundStyle(Theme.signal)
            } else if item.clipped {
                Text("这条回答很长，Mac 只发来了开头。").font(.footnote).foregroundStyle(.tertiary)
            }
        }
    }
}

/// Compact, restrained clickable bar for a `Worked ...` tool run (`c5081095`, `#7037`): clearly separated from
/// process summary prose without heavy color fills (Classic: subtle rounded chip; Pixel: square hairline bar).
private struct RecordWorkSummaryBar: View {
    let summary: String
    let open: Bool
    let running: Bool
    let expandable: Bool
    let toggle: () -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let radius: CGFloat = look.isClassic ? Theme.Radius.control : 0
        Button(action: toggle) {
            HStack(spacing: 6) {
                if !look.isClassic {
                    LookGlyph.fold(open: open).foregroundStyle(Theme.inkDim)
                } else {
                    Image(systemName: running ? "gearshape" : "wrench.and.screwdriver")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.inkDim)
                }
                Text(summary)
                    .mono(12, weight: .medium)
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                    .shimmer(running)
                if look.isClassic, expandable {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Theme.inkDim)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(open ? Theme.ink.opacity(look.isClassic ? 0.22 : 0.45) : Theme.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!expandable)
    }
}

/// A run of work: one line (`Worked 1m 12s · Read 1 · Ran 2 · Edited 1`) with the lines it added and took away beside
/// it; opened, each step on a line.
private struct WorkRow: View {
    let item: RecordItem
    let verbose: Bool
    let running: Bool
    let changes: (() -> Void)?
    /// Where a step is read whole (absent before the session is known).
    let source: RecordPictureSource?
    let subagents: [SubagentSummary]
    let onOpenSubagent: ((String, SubagentScope) -> Void)?
    @Environment(\.interfaceLook) private var look
    @State private var open = false

    private var linkedSubagents: [(offset: Int, summary: SubagentSummary)] {
        guard onOpenSubagent != nil else { return [] }
        var seenIds = Set<String>()
        var out: [(offset: Int, summary: SubagentSummary)] = []
        for (offset, step) in item.steps.enumerated() where step.kind == .agent {
            if let matched = SubagentResolver.match(step: step, in: subagents) {
                if seenIds.insert(matched.id).inserted { out.append((offset, matched)) }
            } else if let subId = step.subagentId, !subId.isEmpty, seenIds.insert(subId).inserted {
                let fallbackName = (step.note?.isEmpty == false ? step.note! : step.text).trimmingCharacters(in: .whitespacesAndNewlines)
                let fallback = SubagentSummary(
                    id: subId,
                    parentId: source?.session ?? "",
                    name: fallbackName.isEmpty ? subId : fallbackName,
                    type: "subagent",
                    status: step.failed ? .error : (running ? .running : .done)
                )
                out.append((offset, fallback))
            }
        }
        return out
    }

    var body: some View {
        // Each with its place among the run's steps: that is how one is asked for whole.
        let linked = linkedSubagents
        let linkedOffsets = Set(linked.map(\.offset))
        let steps = Array(item.steps.enumerated()).filter {
            (verbose || $0.element.kind != .think) && !linkedOffsets.contains($0.offset)
        }
        let shown = open || verbose
        let containerRadius: CGFloat = look.isClassic ? Theme.Radius.control : 0
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                RecordWorkSummaryBar(
                    summary: RecordDisplay.summary(item, running: running),
                    open: shown,
                    running: running,
                    expandable: !verbose && !steps.isEmpty
                ) {
                    withAnimation(.snappy(duration: 0.2)) { open.toggle() }
                }
                if let stat = RecordDisplay.stat(item.steps) {
                    Button { changes?() } label: { DiffStat(added: stat.added, removed: stat.removed) }
                        .buttonStyle(.plain)
                        .disabled(changes == nil)
                        .accessibilityLabel("changes")
                }
                Spacer(minLength: 0)
            }
            if !linked.isEmpty, let onOpenSubagent {
                let peerIds = linked.map(\.summary.id)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(linked, id: \.summary.id) { entry in
                        SubagentTimelineRow(summary: entry.summary) { onOpenSubagent(entry.summary.id, .turn(peerIds: peerIds)) }
                    }
                }
            }
            if shown, !steps.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(steps, id: \.offset) { index, step in
                        StepRow(step: step, verbose: verbose, source: source, work: item.id, index: index, indented: false)
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.panel.opacity(look.isClassic ? 0.55 : 0.75))
                .overlay(alignment: .leading) {
                    Rectangle().fill(Theme.line).frame(width: 2)
                }
                .clipShape(RoundedRectangle(cornerRadius: containerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: containerRadius, style: .continuous)
                        .strokeBorder(Theme.line.opacity(look.isClassic ? 0.65 : 1), lineWidth: 1)
                )
                .padding(.leading, 4)
            }
        }
        #if DEBUG
        .onAppear {
            if UserDefaults.standard.bool(forKey: "uiDemoOpenTools")
                || (UserDefaults.standard.string(forKey: "uiDemoScreen") == "simplerecordui" && item.id == "ru-work-open") {
                open = true
            }
        }
        #endif
    }
}

/// One step: on its line what the agent said it is for, where it said; a command opens into itself — as it was
/// written, whole, in colour — and all it printed.
private struct StepRow: View {
    let step: RecordStep
    let verbose: Bool
    let source: RecordPictureSource?
    let work: String
    let index: Int
    /// When inside the left-railed expanded work container (`c5081095`), outer container supplies the indent.
    var indented = true
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @State private var whole = false
    @State private var detail: RecordStepDetail?

    private var isFile: Bool { [.read, .edit, .write, .list].contains(step.kind) }
    /// A command opens into itself whole, a step that brought pictures back into them (2026-10-07, user: 这种readpng
    /// 能不能展开后看到真的png内容呢).
    private var opens: Bool { (step.kind == .run || step.images > 0) && source != nil }
    private var isCommand: Bool { step.kind == .run }
    private var parsedTasks: RecordTaskSummary? {
        guard step.kind == .todo else { return nil }
        return RecordDisplay.parseTasks(step.text)
    }

    var body: some View {
        let tasks = parsedTasks
        VStack(alignment: .leading, spacing: 4) {
            if opens {
                Button { withAnimation(.snappy(duration: 0.18)) { whole.toggle() } } label: { head(tasks: tasks).contentShape(Rectangle()) }.buttonStyle(.plain)
            } else {
                head(tasks: tasks)
            }
            if let tasks {
                taskChecklist(tasks)
            }
            if whole, opens {
                if isCommand {
                    CommandBlock(command: detail?.text ?? step.text)
                    if let out = detail?.out ?? step.out, !out.isEmpty { output(out, lines: nil) }
                    if detail?.clipped == true { Text("很长：只有命令的开头和输出的末尾。").font(.caption2).foregroundStyle(.tertiary) }
                }
                if step.images > 0, let source { RecordPictures(source: source, item: work, count: step.images, step: index, height: 140).padding(.top, 2) }
            } else {
                // Under what it is for, the command itself on a line.
                if step.note != nil, step.kind == .run {
                    Text(MessageDisplay.readable(step.text)).font(.caption2.monospaced()).foregroundStyle(.tertiary).lineLimit(verbose ? 6 : 1)
                }
                // What it printed, at a glance: where nothing says what the step was for, or it failed.
                if let out = step.out, !out.isEmpty, step.note == nil || step.failed || verbose { output(out, lines: verbose ? 14 : 4) }
            }
        }
        .padding(.leading, indented ? 18 : 0)
        // Asked again once it has printed (a command still running has not).
        .task(id: whole && opens && isCommand ? "\(work)/\(index)/\(step.out?.count ?? -1)" : "") {
            guard whole, opens, isCommand, let source else { return }
            guard let api = model.api else {
                #if DEBUG
                detail = DemoData.stepDetail
                #endif
                return
            }
            if let subId = source.subagentId {
                if let read = try? await api.subagentStep(harness: source.harness, id: source.session, subId: subId, work: work, n: index) { detail = read }
            } else if let read = try? await api.sessionStep(harness: source.harness, id: source.session, work: work, n: index) {
                detail = read
            }
        }
        #if DEBUG
        .onAppear { if opens, step.note != nil || step.images > 0, UserDefaults.standard.bool(forKey: "uiDemoOpenTools") { whole = true } }
        #endif
    }

    private func head(tasks: RecordTaskSummary?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            // The classic look puts a small picture of the kind before the line; the pixel look's word is its mark.
            if look.isClassic {
                Image(systemName: RecordDisplay.symbol(step.kind)).font(.system(size: 13)).foregroundStyle(step.failed ? Theme.failed : Color.secondary)
                    .frame(width: 20, alignment: .center)
            }
            Text(RecordDisplay.label(step)).mono(12, weight: .medium).foregroundStyle(step.failed ? Theme.failed : Theme.ink.opacity(0.72)).lineLimit(1)
                .layoutPriority(1)
            if let tasks {
                Text(tasks.headline)
                    .font(look.isClassic ? .caption : .caption.monospaced())
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if let note = step.note {
                Text(note).font(.footnote).foregroundStyle(Theme.ink.opacity(0.85)).lineLimit(2)
            } else if opens, isCommand {
                Text(MessageDisplay.readable(step.text)).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(verbose ? 6 : 2)
            } else {
                // A file by the end of its path (its name); a command or a query from its start.
                Text(MessageDisplay.readable(step.text)).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(verbose ? 6 : isFile ? 1 : 2).truncationMode(isFile ? .head : .tail).textSelection(.enabled)
            }
            if opens { LookGlyph.fold(open: whole).foregroundStyle(.tertiary) }
            Spacer(minLength: 0)
            if step.added != nil || step.removed != nil {
                DiffStat(added: step.added ?? 0, removed: step.removed ?? 0, plain: true)
            }
        }
    }

    private func taskChecklist(_ summary: RecordTaskSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(summary.items) { task in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    taskMark(task.status)
                    Text(task.title)
                        .font(look.isClassic ? .caption : .caption2.monospaced())
                        .foregroundStyle(taskColor(task.status))
                        .lineLimit(2)
                }
            }
            if summary.truncated {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(look.isClassic ? "…" : "[…]")
                        .font(.caption2.monospaced())
                        .foregroundStyle(Theme.inkDim)
                        .frame(width: look.isClassic ? 12 : nil)
                    Text(summary.trailingInProgress ? "More steps in progress…" : "More steps…")
                        .font(look.isClassic ? .caption2 : .caption2.monospaced())
                        .foregroundStyle(Theme.inkDim)
                }
            }
        }
        .padding(.leading, look.isClassic ? 26 : 12)
        .padding(.top, 1)
    }

    @ViewBuilder
    private func taskMark(_ status: RecordTaskItem.Status) -> some View {
        if look.isClassic {
            switch status {
            case .done:
                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.done).frame(width: 12)
            case .inProgress:
                Image(systemName: "arrowtriangle.right.fill").font(.system(size: 8.5)).foregroundStyle(Theme.signal).frame(width: 12)
            case .failed:
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.failed).frame(width: 12)
            case .skipped:
                Image(systemName: "minus").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.inkDim).frame(width: 12)
            case .pending:
                Image(systemName: "circle").font(.system(size: 8.5)).foregroundStyle(Theme.inkDim).frame(width: 12)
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
            case .done: Theme.done
            case .inProgress: Theme.signal
            case .failed: Theme.failed
            case .skipped, .pending: Theme.inkDim
            }
            Text(glyph).font(.caption2.monospaced()).foregroundStyle(color)
        }
    }

    private func taskColor(_ status: RecordTaskItem.Status) -> Color {
        switch status {
        case .done, .skipped: return Theme.inkDim
        case .inProgress: return Theme.ink
        case .failed: return Theme.failed
        case .pending: return Theme.secondaryInk
        }
    }

    private func output(_ out: String, lines: Int?) -> some View {
        Text(out).font(.caption2.monospaced()).foregroundStyle(step.failed ? Theme.failed : .secondary)
            .lineLimit(lines).textSelection(.enabled)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.code, in: RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0, style: .continuous))
    }
}

/// A command as it was written: its lines kept and wrapped where the block ends, the word each command begins with,
/// what is quoted and comments in colour, `Copy` under it.
private struct CommandBlock: View {
    let command: String
    @State private var copied = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("$").font(.caption.monospaced()).foregroundStyle(.tertiary)
                Text(Self.coloured(command)).font(.caption.monospaced()).lineSpacing(2).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button {
                UIPasteboard.general.string = command
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.6)); copied = false }
            } label: { LookWord(copied ? "Copied" : "Copy").mono(11, weight: .medium) }
                .buttonStyle(.plain).foregroundStyle(copied ? Theme.done : Theme.signal)
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .background(Theme.code, in: RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
    }

    static func coloured(_ command: String) -> AttributedString {
        var text = AttributedString()
        for run in ShellHighlight.runs(command) {
            var part = AttributedString(run.text)
            switch run.kind {
            case .command: part.foregroundColor = Theme.signal
            case .string: part.foregroundColor = Theme.done
            case .comment: part.foregroundColor = Theme.ink.opacity(0.4)
            case .plain: part.foregroundColor = Theme.ink
            }
            text += part
        }
        return text
    }
}

/// Lines in and out: `+14 −2`.
struct DiffStat: View {
    let added: Int
    let removed: Int
    /// Without its ground (inside a row that has one).
    var plain = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(spacing: 5) {
            Text("+\(added)").foregroundStyle(Theme.done)
            Text("−\(removed)").foregroundStyle(Theme.failed)
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .padding(.horizontal, plain ? 0 : 7).padding(.vertical, plain ? 0 : 3)
        .background(plain ? Color.clear : Theme.code, in: RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0, style: .continuous))
    }
}

/// What it is doing now: the tool, what on, and for how long; each sub-agent on a line of its own under it.
struct NowLine: View {
    @Environment(\.interfaceLook) private var look
    let activity: TerminalActivity?
    let subagents: [TerminalSubagent]
    /// When this began (the activity, else the turn).
    let since: Date?
    /// How far the turn has come, as the agent's own screen counts it: the number moves while it thinks, which a
    /// clock alone does not say (2026-10-08, user: working 建议加上token数量，不然都不知道是不是卡死了).
    var progress: TurnProgress? = nil
    /// What it waits for before it tries its service again: said in place of the tool, with the countdown, in the
    /// waiting colour (user #943: 只看到它在转、不知道卡在网络重试).
    var retry: TerminalRetry? = nil
    /// Opens Option A sub-agent viewer when tapping a running sub-agent row (`#5887`, `#5984`).
    var onOpenSubagent: ((String, SubagentScope) -> Void)? = nil

    var body: some View {
        let runningIds = subagents.map(\.id)
        return VStack(alignment: .leading, spacing: 6) {
            if let retry { retryRow(retry) } else { workRow }
            ForEach(subagents) { agent in
                if let onOpenSubagent {
                    SubagentTimelineRow(
                        summary: SubagentSummary(
                            id: agent.id,
                            parentId: "",
                            name: agent.name.isEmpty ? agent.type : agent.name,
                            type: agent.type,
                            status: .running,
                            summary: agent.doing.isEmpty ? nil : agent.doing
                        ),
                        onOpen: { onOpenSubagent(agent.id, .running(initialIds: runningIds)) }
                    )
                } else {
                    HStack(spacing: 7) {
                        if look.isClassic {
                            Image(systemName: RecordDisplay.symbol(.agent)).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 20, alignment: .center)
                        }
                        HStack(spacing: 7) {
                            Text(agent.name).mono(12, weight: .medium).lineLimit(1)
                            Text(agent.doing).font(.caption.monospaced()).lineLimit(1)
                        }
                        .foregroundStyle(Theme.secondaryInk)
                        .shimmer()
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 18)
                }
            }
        }
    }

    private var workRow: some View {
        HStack(spacing: 7) {
            // Still going: its words are quiet, a band of light running across them — and that says it, so no
            // spinner turns beside them (2026-10-07, user: 加载图标实际上转圈圈可以去掉了，有流光特效的话). The classic
            // look has the small picture a step of that kind has; the pixel look, its words alone.
            if look.isClassic, let symbol = RecordDisplay.toolSymbol(activity?.tool) {
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 20, alignment: .center)
            }
            HStack(spacing: 7) {
                if let activity {
                    Text(ToolDisplay.word(activity.tool)).mono(12, weight: .semibold).lineLimit(1)
                    if let note = activity.note, !note.isEmpty {
                        Text(note).font(.footnote).lineLimit(1)
                    } else {
                        Text(MessageDisplay.readable(activity.target)).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    }
                } else {
                    LookWord("Busy").mono(12, weight: .semibold)
                }
            }
            .foregroundStyle(Theme.secondaryInk)
            .shimmer()
            Spacer(minLength: 4)
            if let tokens = RecordDisplay.turnTokens(progress) {
                Text(tokens).mono(11).foregroundStyle(.tertiary).monospacedDigit().lineLimit(1).fixedSize()
                    .contentTransition(.numericText())
            }
            if let since {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(RecordDisplay.clock(Int(context.date.timeIntervalSince(since)))).mono(11).foregroundStyle(.tertiary).monospacedDigit()
                }
            }
        }
    }

    private func retryRow(_ retry: TerminalRetry) -> some View {
        HStack(spacing: 7) {
            if look.isClassic {
                Image(systemName: "arrow.clockwise").font(.system(size: 13)).frame(width: 20, alignment: .center)
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(retry.line(at: context.date)).mono(12, weight: .semibold).lineLimit(1).truncationMode(.middle).monospacedDigit()
            }
            Spacer(minLength: 4)
            if let since {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(RecordDisplay.clock(Int(context.date.timeIntervalSince(since)))).mono(11).foregroundStyle(.tertiary).monospacedDigit()
                }
            }
        }
        .foregroundStyle(Theme.waiting)
        .accessibilityElement(children: .combine)
    }
}

/// What a run of work, or the last turn, changed: each file with its lines in and out, then its hunks.
struct ChangesSheet: View {
    let harness: String
    let session: String
    /// The run of work, or nil for the last turn.
    let work: String?
    /// Optional sub-agent id when showing diffs for a sub-agent (`#5887`).
    var subagentId: String? = nil
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var look
    @State private var files: [FileDiff]?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.l) {
                    if let error { Text(error).font(.footnote).foregroundStyle(Theme.failed) }
                    if let files {
                        if files.isEmpty { Text("没有记录到改动。").font(.footnote).foregroundStyle(.tertiary) }
                        ForEach(files) { file in FileDiffView(file: file) }
                    } else if error == nil {
                        BrailleSpinner(color: .secondary).frame(maxWidth: .infinity).padding(.top, Theme.Space.xl)
                    }
                }
                .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m)
            }
            .background(Theme.base)
            .navigationTitle("Changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        Text("Changes").font(.headline)
                        if let files, !files.isEmpty {
                            DiffStat(added: files.reduce(0) { $0 + $1.added }, removed: files.reduce(0) { $0 + $1.removed })
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .followsLook()
        .task {
            guard let api = model.api else {
                #if DEBUG
                files = DemoData.changes
                #endif
                return
            }
            do {
                if let subagentId {
                    files = try await api.subagentChanges(harness: harness, id: session, subId: subagentId, work: work)
                } else {
                    files = try await api.sessionChanges(harness: harness, id: session, work: work)
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct FileDiffView: View {
    let file: FileDiff
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(file.path).font(.caption.monospaced().weight(.medium)).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 4)
                DiffStat(added: file.added, removed: file.removed, plain: true)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            HairRule()
            // Code keeps its lines: a long one scrolls sideways, with the whole file's hunks.
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(file.hunks.enumerated()), id: \.offset) { _, hunk in
                        if !hunk.header.isEmpty { line(hunk.header, color: .secondary, ground: Theme.code) }
                        ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, text in
                            line(text, color: text.hasPrefix("+") ? Theme.done : text.hasPrefix("-") ? Theme.failed : Theme.ink.opacity(0.75),
                                 ground: text.hasPrefix("+") ? Theme.done.opacity(0.1) : text.hasPrefix("-") ? Theme.failed.opacity(0.1) : .clear)
                        }
                    }
                }
                .frame(minWidth: 0, alignment: .leading)
            }
            if file.clipped {
                HairRule()
                Text("改动很长，只显示开头。").font(.caption).foregroundStyle(.tertiary).padding(.horizontal, 10).padding(.vertical, 6)
            }
        }
        .grounded(Theme.panel, radius: Theme.Radius.card)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .framed(Theme.line, radius: Theme.Radius.card)
    }

    private func line(_ text: String, color: Color, ground: Color) -> some View {
        Text(text.isEmpty ? " " : text).font(.caption.monospaced()).foregroundStyle(color).lineLimit(1).fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 1.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ground)
    }
}

/// The agent's own task list, pinned quietly above the reply capsule (`Tasks 2/4 · ...`); opened, the list.
struct TasksRow: View {
    let plan: [PlanEntry]
    @State private var open = false
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        if let line = RecordDisplay.plan(plan) {
            VStack(alignment: .leading, spacing: 6) {
                Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                    HStack(spacing: 6) {
                        LookGlyph.fold(open: open).foregroundStyle(Theme.inkDim)
                        Text("Tasks \(line.done)/\(line.total)").mono(12, weight: .semibold).foregroundStyle(Theme.ink).fixedSize()
                        if !line.now.isEmpty {
                            Text("·").mono(12).foregroundStyle(Theme.inkDim)
                            Text(line.now).font(.footnote).foregroundStyle(Theme.secondaryInk).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if open {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(plan.enumerated()), id: \.offset) { _, entry in
                                HStack(alignment: .firstTextBaseline, spacing: 7) {
                                    mark(entry.state)
                                    Text(entry.text).font(.footnote)
                                        .foregroundStyle(entry.state == .done ? Theme.inkDim : Theme.ink)
                                        .strikethrough(entry.state == .done, color: Theme.inkDim)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .padding(.leading, 18)
                        .padding(.bottom, 6)
                    }
                    .frame(maxHeight: 180)
                    .fixedSize(horizontal: false, vertical: plan.count <= 7)
                }
            }
            .padding(.horizontal, Theme.Space.l + 4)
        }
    }

    @ViewBuilder private func mark(_ state: PlanEntry.State) -> some View {
        if look.isClassic {
            switch state {
            case .done: Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(Theme.done.opacity(0.85))
            case .doing: Image(systemName: "circle.dotted.circle").font(.system(size: 13)).foregroundStyle(Theme.signal)
            case .todo: Image(systemName: "circle").font(.system(size: 13)).foregroundStyle(Theme.inkDim)
            }
        } else {
            Text(state == .done ? "[x]" : state == .doing ? "[>]" : "[ ]").mono(12)
                .foregroundStyle(state == .doing ? Theme.busy : state == .done ? Theme.done : Theme.inkDim)
        }
    }
}

/// Where an answer's file opens (docs/simple-view-v0.md §5.16): the terminal page lays its Files browser over itself
/// with the file's preview on top; elsewhere (a past session's page) the Files tab goes to its folder.
struct OpenMacFileKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (RecordFile) -> Void)? = nil
}

extension EnvironmentValues {
    var openMacFile: (@MainActor @Sendable (RecordFile) -> Void)? {
        get { self[OpenMacFileKey.self] }
        set { self[OpenMacFileKey.self] = newValue }
    }
}

/// The files an answer points at (Codex's file citations): each a chip — a sheet, its name, its kind in the agent's
/// word — a tap opening it; a long press copies its path.
private struct RecordFileChips: View {
    let files: [RecordFile]
    let open: (RecordFile) -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(files) { file in
                Button { open(file) } label: {
                    HStack(spacing: 6) {
                        LookGlyph(icon: .doc, symbol: "doc", size: 12, weight: .regular, tier: .inline)
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                        if let kind = file.kindWord { Text(kind).foregroundStyle(.secondary) }
                    }
                    .mono(12)
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.line, lineWidth: look.isClassic ? 0 : 1))
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Show in Files", systemImage: "folder") { open(file) }
                    Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = file.path }
                }
            }
        }
    }
}

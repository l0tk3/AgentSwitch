import AgentSwitchMacCore
import SwiftUI

/// Renders a Simple View `.note` item using Option B (Linear Inline Stream, `#5617`):
/// - Turn errors (`Error:` / `API Error:`) render as zero-box semantic inline notices (active vs. ultra-quiet historical)
/// - Lifecycle notes (`Compacted · ...`, `Interrupted`, screen notices) render as centered hairline dividers
struct RecordNoteView: View {
    let item: RecordItem
    let isLatestUnrecovered: Bool
    let retrying: Bool
    let onRetry: (() -> Void)?
    let own: () -> Void
    var initialDetailsOpen: Bool = false

    var body: some View {
        switch RecordNoteDisplay.classify(item.text) {
        case .error(let error):
            RecordErrorNoticeView(
                error: error,
                at: item.at,
                isHistorical: !isLatestUnrecovered,
                retrying: retrying,
                onRetry: (isLatestUnrecovered && error.retryable) ? onRetry : nil,
                own: own,
                initialDetailsOpen: initialDetailsOpen
            )
        case .lifecycle(let kind, let text):
            RecordLifecycleNoteView(kind: kind, text: text)
        }
    }
}

/// Quiet centered lifecycle separator (`Compacted · 899k → 15k`, `Interrupted`, or non-error screen notice).
struct RecordLifecycleNoteView: View {
    let kind: RecordNoteDisplay.LifecycleKind
    let text: String
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(spacing: 10) {
            HairRule(color: look.isClassic ? Look.line.opacity(0.55) : Look.line)
            if look.isClassic {
                Text(text)
                    .mono(Look.size(11, look))
                    .foregroundStyle(Look.faint)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
            } else {
                Text("[ \(text.uppercased()) ]")
                    .mono(10.5)
                    .foregroundStyle(Look.faint)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
            }
            HairRule(color: look.isClassic ? Look.line.opacity(0.55) : Look.line)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
    }
}

/// Option B (Linear Inline Stream) error notice: zero outer card chrome, semantic leading indicator,
/// `2pt` left guide rail, folded verbatim raw details + Copy, and one-tap Retry on the latest unrecovered turn error.
struct RecordErrorNoticeView: View {
    let error: RecordNoteDisplay.TurnError
    let at: Int64
    let isHistorical: Bool
    let retrying: Bool
    let onRetry: (() -> Void)?
    let own: () -> Void
    @State private var detailsOpen: Bool
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?
    @Environment(\.interfaceLook) private var look

    init(
        error: RecordNoteDisplay.TurnError,
        at: Int64,
        isHistorical: Bool,
        retrying: Bool,
        onRetry: (() -> Void)?,
        own: @escaping () -> Void,
        initialDetailsOpen: Bool = false
    ) {
        self.error = error
        self.at = at
        self.isHistorical = isHistorical
        self.retrying = retrying
        self.onRetry = onRetry
        self.own = own
        self._detailsOpen = State(initialValue: initialDetailsOpen)
    }

    private var toneColor: Color {
        error.tone == .waiting ? Color.waiting : Color.failed
    }

    private var retryTint: Color {
        error.tone == .waiting ? Color.waiting : Color.signal
    }

    private var timeLabel: String? {
        RecordNoteDisplay.timestampText(ms: at, classic: look.isClassic)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isHistorical {
                historicalHeader
                if detailsOpen {
                    guidedBody(showToggle: false, showRawBox: true)
                }
            } else {
                activeHeader
                guidedBody(showToggle: true, showRawBox: detailsOpen)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear { copyResetTask?.cancel() }
    }

    // MARK: - Active Header

    private var activeHeader: some View {
        HStack(alignment: .center, spacing: 7) {
            if look.isClassic {
                Circle()
                    .fill(toneColor)
                    .frame(width: 6, height: 6)
                Text(error.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Look.ink)
                    .lineLimit(1)
                if let code = error.statusCode {
                    Text(code)
                        .mono(11, weight: .medium)
                        .foregroundStyle(Look.ink2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Look.line.opacity(0.35)))
                }
                if let meta = error.resetHint ?? timeLabel {
                    Text(meta)
                        .mono(11)
                        .foregroundStyle(Look.faint)
                        .lineLimit(1)
                }
            } else {
                Text(error.tone == .waiting ? "[~]" : "[!]")
                    .mono(11.5, weight: .bold)
                    .foregroundStyle(toneColor)
                Text(error.title.uppercased())
                    .mono(11.5, weight: .bold)
                    .foregroundStyle(Look.ink)
                    .lineLimit(1)
                if let code = error.statusCode {
                    Text(code)
                        .mono(10.5, weight: .medium)
                        .foregroundStyle(Look.ink2)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .grounded(Look.panel, radius: 0)
                        .framed(Look.line, radius: 0)
                }
                if let meta = error.resetHint ?? timeLabel {
                    Text(meta)
                        .mono(10.5)
                        .foregroundStyle(Look.faint)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let onRetry {
                retryButton(action: onRetry)
            }
        }
    }

    @ViewBuilder
    private func retryButton(action: @escaping () -> Void) -> some View {
        if look.isClassic {
            Button(action: action) {
                HStack(spacing: 4) {
                    if retrying {
                        BrailleSpinner(size: 10)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    Text("Retry")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(retryTint)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(retryTint.opacity(error.tone == .waiting ? 0.16 : 0.14)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(retrying)
            .opacity(retrying ? 0.6 : 1)
            .fixedSize()
        } else {
            Button(action: action) {
                Text(retrying ? "[ ... ]" : "[ Retry ]")
                    .mono(11, weight: .medium)
                    .foregroundStyle(retryTint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .framed(retryTint, radius: 0)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(retrying)
            .opacity(retrying ? 0.6 : 1)
            .fixedSize()
        }
    }

    // MARK: - Historical Single-Line Header

    private var historicalHeader: some View {
        HStack(alignment: .center, spacing: 6) {
            if look.isClassic {
                Circle()
                    .fill(toneColor.opacity(0.55))
                    .frame(width: 5.5, height: 5.5)
                Text(error.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Look.ink2)
                    .lineLimit(1)
                if let code = error.statusCode {
                    Text(code)
                        .mono(11)
                        .foregroundStyle(Look.faint)
                }
                if let time = timeLabel {
                    Text("· \(time)")
                        .mono(11)
                        .foregroundStyle(Look.faint)
                }
            } else {
                Text(error.tone == .waiting ? "[~]" : "[!]")
                    .mono(11)
                    .foregroundStyle(toneColor.opacity(0.65))
                Text(error.title.uppercased())
                    .mono(11, weight: .medium)
                    .foregroundStyle(Look.ink2)
                    .lineLimit(1)
                if let code = error.statusCode {
                    Text(code)
                        .mono(10.5)
                        .foregroundStyle(Look.faint)
                }
                if let time = timeLabel {
                    Text("· \(time)")
                        .mono(10.5)
                        .foregroundStyle(Look.faint)
                }
            }
            Spacer(minLength: 8)
            Button {
                own()
                detailsOpen.toggle()
            } label: {
                Text(look.isClassic ? (detailsOpen ? "Details ▾" : "Details ▸") : (detailsOpen ? "v" : ">"))
                    .mono(Look.size(11, look))
                    .foregroundStyle(Look.faint)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
    }

    // MARK: - Indented Body & Raw Details

    private func guidedBody(showToggle: Bool, showRawBox: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(look.isClassic ? toneColor.opacity(0.45) : toneColor)
                .frame(width: 2)
                .padding(.leading, look.isClassic ? 2 : 8)
            VStack(alignment: .leading, spacing: 6) {
                Text(error.summary)
                    .font(.system(size: Look.size(12.5, look)))
                    .foregroundStyle(Look.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                if showToggle {
                    Button {
                        own()
                        detailsOpen.toggle()
                    } label: {
                        Text(toggleLabel)
                            .mono(look.isClassic ? 11.5 : 10.5)
                            .foregroundStyle(Look.faint)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
                if showRawBox {
                    rawDetailsBox
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var toggleLabel: String {
        if look.isClassic {
            return detailsOpen ? "Details ▾" : "Details ▸"
        }
        return detailsOpen ? "v DETAILS" : "> DETAILS"
    }

    private var rawDetailsBox: some View {
        HStack(alignment: .top, spacing: 8) {
            ViewThatFits(in: .vertical) {
                rawText
                ScrollView(.vertical) {
                    rawText
                }
                .frame(maxHeight: 180)
            }
            copyButton
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .grounded(Look.code, radius: Look.controlRadius)
        .framed(Look.line, radius: Look.controlRadius)
    }

    private var rawText: some View {
        Text(error.raw)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Look.ink2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var copyButton: some View {
        if look.isClassic {
            Button(action: copyRaw) {
                Text(copied ? "Copied" : "Copy")
                    .mono(11, weight: .medium)
                    .foregroundStyle(copied ? Color.signal : Look.ink2)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .grounded(Look.panel, radius: Look.controlRadius)
                    .framed(Look.line, radius: Look.controlRadius)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
        } else {
            Button(action: copyRaw) {
                Text(copied ? "[ Copied ]" : "[ Copy ]")
                    .mono(10.5, weight: .medium)
                    .foregroundStyle(copied ? Color.signal : Look.ink2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
    }

    private func copyRaw() {
        Clipboard.copy(error.raw)
        copied = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// Above-composer dismissible banner for transient local Simple View action errors (`record.error`, `#5617`).
struct DockErrorBanner: View {
    let message: String
    let onDismiss: () -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if look.isClassic {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Color.failed)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(colorScheme == .dark ? Look.ink : Color.failed)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(colorScheme == .dark ? Look.ink2 : Color.failed.opacity(0.75))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .fixedSize()
            } else {
                Text("[!]")
                    .mono(11.5, weight: .bold)
                    .foregroundStyle(Color.failed)
                Text(message)
                    .mono(11.5)
                    .foregroundStyle(Color.failed)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(action: onDismiss) {
                    Text("[×]")
                        .mono(11, weight: .medium)
                        .foregroundStyle(Color.failed)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .grounded(
            look.isClassic ? Color.failed.opacity(colorScheme == .dark ? 0.14 : 0.08) : Look.deck,
            radius: look.isClassic ? Look.cardRadius : 0
        )
        .framed(
            look.isClassic ? Color.failed.opacity(0.30) : Color.failed,
            radius: look.isClassic ? Look.cardRadius : 0
        )
    }
}

import AgentSwitchKit
import SwiftUI
import UIKit

/// Simple View `.note` row (`#5617`): routes turn errors to Option B (`RecordErrorNoticeView`) and quiet lifecycle
/// notices (`Compacted · ...`, `Interrupted`, other notes) to centered flanked hairlines (`RecordLifecycleNoteRow`).
struct RecordNoteRow: View {
    let item: RecordItem
    let isLatestUnrecovered: Bool
    let isRetrying: Bool
    let onRetry: (() -> Void)?

    var body: some View {
        switch RecordErrorClassifier.classify(item) {
        case .error(let info):
            RecordErrorNoticeView(
                item: item,
                info: info,
                isHistorical: !isLatestUnrecovered,
                isRetrying: isRetrying,
                onRetry: onRetry
            )
        case .lifecycle(let kind, let text):
            RecordLifecycleNoteRow(kind: kind, text: text)
        }
    }
}

/// Quiet centered lifecycle divider (`Compacted · 899k → 15k`, `Interrupted`, etc.).
struct RecordLifecycleNoteRow: View {
    let kind: RecordLifecycleKind
    let text: String
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        let ruleColor = look.isClassic ? Theme.line.opacity(0.55) : Theme.line
        HStack(spacing: 10) {
            Rectangle().fill(ruleColor).frame(height: 1)
            if look.isClassic {
                LookWord(text)
                    .mono(11)
                    .foregroundStyle(Theme.inkDim)
                    .lineLimit(1)
                    .layoutPriority(1)
            } else {
                Text("[ \(text.uppercased()) ]")
                    .mono(11)
                    .foregroundStyle(Theme.inkDim)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            Rectangle().fill(ruleColor).frame(height: 1)
        }
        .padding(.vertical, 2)
    }
}

/// Option B (Linear Inline Stream) turn error notice (`#5617`, `#5668`, `#5744`):
/// - Zero outer card box, zero Details/Copy boxes; token-only softened palette across all Light/Dark/Custom/Holiday themes.
/// - Active (`!isHistorical`): softened semantic dot/`[!]` header + optional code & reset/time + right-aligned neutral `Retry`
///   (when eligible) + `1.5pt` left guide rail with concise summary and borderless collapsible verbatim `Details` + `Copy`.
/// - Historical (`isHistorical`): single ultra-quiet collapsed line with `Details ▸` expansion and no `Retry` button.
struct RecordErrorNoticeView: View {
    let item: RecordItem
    let info: RecordErrorInfo
    let isHistorical: Bool
    let isRetrying: Bool
    let onRetry: (() -> Void)?

    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @State private var expanded = false
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    private var toneColor: Color {
        info.tone == .waiting ? Theme.waiting : Theme.failed
    }

    private var timestampText: String? {
        RecordErrorClassifier.validTimestamp(ms: item.at)?.relative
    }

    private var canShowRetry: Bool {
        !isHistorical && info.retryable && onRetry != nil
    }

    var body: some View {
        let _ = paletteSignature
        VStack(alignment: .leading, spacing: 6) {
            if isHistorical {
                historicalHeader
                if expanded {
                    guidedBody(showDisclosure: false)
                }
            } else {
                activeHeader
                guidedBody(showDisclosure: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear { copyResetTask?.cancel() }
        #if DEBUG
        .onAppear {
            if !isHistorical, UserDefaults.standard.bool(forKey: "uiDemoExpandError") {
                expanded = true
            }
        }
        #endif
    }

    // MARK: - Active Header

    private var activeHeader: some View {
        HStack(alignment: .center, spacing: 6) {
            if look.isClassic {
                Circle()
                    .fill(toneColor.opacity(0.72))
                    .frame(width: 6, height: 6)
                Text(info.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.ink.opacity(0.90))
                    .lineLimit(1)
                if let code = info.code {
                    Text(code)
                        .code(11.5, weight: .medium)
                        .foregroundStyle(toneColor.opacity(0.74))
                }
                if let meta = info.resetHint ?? timestampText {
                    Text(meta)
                        .mono(11)
                        .foregroundStyle(Theme.inkDim)
                        .lineLimit(1)
                }
            } else {
                Text(info.tone == .waiting ? "[~]" : "[!]")
                    .mono(12, weight: .semibold)
                    .foregroundStyle(toneColor.opacity(0.78))
                Text(info.title.uppercased())
                    .mono(12, weight: .semibold)
                    .foregroundStyle(Theme.ink.opacity(0.90))
                    .lineLimit(1)
                if let code = info.code {
                    Text(code)
                        .code(11, weight: .medium)
                        .foregroundStyle(toneColor.opacity(0.76))
                }
                if let meta = info.resetHint ?? timestampText {
                    Text(meta)
                        .mono(10.5)
                        .foregroundStyle(Theme.inkDim)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if canShowRetry, let onRetry {
                retryButton(action: onRetry)
            }
        }
    }

    private func retryButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if look.isClassic {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Retry")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(Theme.secondaryInk)
                .padding(.vertical, 3)
                .padding(.leading, 4)
                .contentShape(Rectangle())
            } else {
                Text(isRetrying ? "[ ... ]" : "[ Retry ]")
                    .mono(11.5, weight: .medium)
                    .foregroundStyle(Theme.secondaryInk)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .disabled(isRetrying)
        .opacity(isRetrying ? 0.5 : 1)
        .accessibilityLabel("Retry turn")
    }

    // MARK: - Historical Single-Line Header

    private var historicalHeader: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
        } label: {
            HStack(alignment: .center, spacing: 6) {
                if look.isClassic {
                    Circle()
                        .fill(toneColor.opacity(0.42))
                        .frame(width: 5.5, height: 5.5)
                    Text(info.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                    if let code = info.code {
                        Text(code)
                            .code(11)
                            .foregroundStyle(Theme.inkDim)
                    }
                    if let time = timestampText {
                        Text("· \(time)")
                            .mono(11)
                            .foregroundStyle(Theme.inkDim)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(expanded ? "Details ▾" : "Details ▸")
                        .mono(11)
                        .foregroundStyle(Theme.inkDim)
                } else {
                    Text(info.tone == .waiting ? "[~]" : "[!]")
                        .mono(11)
                        .foregroundStyle(toneColor.opacity(0.50))
                    Text(info.title.uppercased())
                        .mono(11, weight: .medium)
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                    if let code = info.code {
                        Text(code)
                            .code(10.5)
                            .foregroundStyle(Theme.inkDim)
                    }
                    if let time = timestampText {
                        Text("· \(time)")
                            .mono(10.5)
                            .foregroundStyle(Theme.inkDim)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(expanded ? "v" : ">")
                        .mono(11)
                        .foregroundStyle(Theme.inkDim)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 1.5pt Left Semantic Guide Rail & Inline Details

    private func guidedBody(showDisclosure: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(info.summary)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
            if showDisclosure {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
                } label: {
                    if look.isClassic {
                        Text(expanded ? "Details ▾" : "Details ▸")
                            .mono(11.5)
                            .foregroundStyle(Theme.inkDim)
                    } else {
                        Text(expanded ? "v DETAILS" : "> DETAILS")
                            .mono(11)
                            .foregroundStyle(Theme.inkDim)
                    }
                }
                .buttonStyle(.plain)
            }
            if expanded {
                rawDetailsBox
            }
        }
        .padding(.leading, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(toneColor.opacity(look.isClassic ? 0.28 : 0.52))
                .frame(width: 1.5)
                .padding(.leading, 2.25)
        }
    }

    private var rawDetailsBox: some View {
        HStack(alignment: .top, spacing: 8) {
            ViewThatFits(in: .vertical) {
                rawText
                ScrollView(.vertical) {
                    rawText
                }
                .frame(height: 180)
            }
            Button { copyRaw() } label: {
                if look.isClassic {
                    Text(copied ? "Copied" : "Copy")
                        .mono(11, weight: .medium)
                        .foregroundStyle(copied ? Theme.signal.opacity(0.80) : Theme.inkDim)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .contentShape(Rectangle())
                } else {
                    Text(copied ? "[ Copied ]" : "[ Copy ]")
                        .mono(10.5, weight: .medium)
                        .foregroundStyle(copied ? Theme.signal.opacity(0.80) : Theme.inkDim)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Copy raw error")
        }
        .padding(.top, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rawText: some View {
        Text(info.raw)
            .code(11)
            .foregroundStyle(Theme.inkDim)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func copyRaw() {
        UIPasteboard.general.string = info.raw
        copied = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// Above-composer dismissible inline strip (`page.error`, `#5617` §3, `#5668`, `#5744`):
/// borderless inline strip with softened semantic leading mark, crisp ink text, and instant dismiss.
struct DockErrorBanner: View {
    let message: String
    let dismiss: () -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        HStack(alignment: .center, spacing: 8) {
            if look.isClassic {
                Circle()
                    .fill(Theme.failed.opacity(0.72))
                    .frame(width: 6, height: 6)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.ink.opacity(0.88))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Theme.inkDim)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            } else {
                Text("[!]")
                    .mono(11.5, weight: .semibold)
                    .foregroundStyle(Theme.failed.opacity(0.78))
                Text(message)
                    .mono(11.5)
                    .foregroundStyle(Theme.ink.opacity(0.88))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: dismiss) {
                    Text("[×]")
                        .mono(11, weight: .medium)
                        .foregroundStyle(Theme.inkDim)
                        .padding(.horizontal, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }
        }
        .padding(.horizontal, look.isClassic ? 4 : 2)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

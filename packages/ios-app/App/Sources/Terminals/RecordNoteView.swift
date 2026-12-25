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

/// Option B (Linear Inline Stream) turn error notice (`#5617`):
/// - Zero outer card box, zero red/amber card fill; token-only palette adaptation across all Light/Dark/Custom/Holiday themes.
/// - Active (`!isHistorical`): semantic dot/`[!]` header + optional code & reset/time + right-aligned `Retry` pill (when eligible)
///   + `2px` left guide rail with concise summary and collapsible verbatim `Details` + `Copy`.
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

    private var retryTint: Color {
        info.tone == .waiting ? Theme.waiting : Theme.signal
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
                    .fill(toneColor)
                    .frame(width: 6, height: 6)
                Text(info.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                if let code = info.code {
                    Text(code)
                        .code(11, weight: .medium)
                        .foregroundStyle(Theme.secondaryInk)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Theme.line.opacity(0.35), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                if let meta = info.resetHint ?? timestampText {
                    Text(meta)
                        .mono(11)
                        .foregroundStyle(Theme.inkDim)
                        .lineLimit(1)
                }
            } else {
                Text(info.tone == .waiting ? "[~]" : "[!]")
                    .mono(12, weight: .bold)
                    .foregroundStyle(toneColor)
                Text(info.title.uppercased())
                    .mono(12, weight: .bold)
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                if let code = info.code {
                    Text(code)
                        .code(10.5, weight: .medium)
                        .foregroundStyle(Theme.secondaryInk)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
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
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("Retry")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(retryTint)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    (info.tone == .waiting ? Theme.waiting.opacity(0.16) : Theme.signal.opacity(0.14)),
                    in: Capsule()
                )
            } else {
                Text("[ Retry ]")
                    .mono(11.5, weight: .medium)
                    .foregroundStyle(retryTint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .overlay(Rectangle().strokeBorder(retryTint, lineWidth: 1))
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
                        .fill(toneColor.opacity(0.55))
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
                        .mono(11, weight: .semibold)
                        .foregroundStyle(toneColor.opacity(0.65))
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

    // MARK: - 2px Left Semantic Guide Rail & Details Box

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
                .fill(look.isClassic ? toneColor.opacity(0.45) : toneColor)
                .frame(width: 2)
                .padding(.leading, 2)
        }
    }

    private var rawDetailsBox: some View {
        let radius: CGFloat = look.isClassic ? 6 : 0
        return VStack(alignment: .leading, spacing: 6) {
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
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(copied ? Theme.done : Theme.secondaryInk)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
                    } else {
                        Text(copied ? "[ Copied ]" : "[ Copy ]")
                            .mono(10.5, weight: .medium)
                            .foregroundStyle(copied ? Theme.done : Theme.secondaryInk)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy raw error")
            }
        }
        .padding(look.isClassic ? 9 : 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.code, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
    }

    private var rawText: some View {
        Text(info.raw)
            .code(11)
            .foregroundStyle(Theme.secondaryInk)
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

/// Above-composer dismissible dock error bar (`page.error`, `#5617` §3):
/// replaces bare floating red text with a crisp single-row banner in Classic & Pixel.
struct DockErrorBanner: View {
    let message: String
    let dismiss: () -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        if look.isClassic {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.failed)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.failed)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.failed.opacity(0.85))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(
                Theme.failed.opacity(scheme == .dark ? 0.14 : 0.08),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Theme.failed.opacity(0.30), lineWidth: 1)
            )
        } else {
            HStack(spacing: 8) {
                Text("[!]")
                    .mono(12, weight: .bold)
                    .foregroundStyle(Theme.failed)
                Text(message)
                    .mono(12)
                    .foregroundStyle(Theme.failed)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: dismiss) {
                    Text("[×]")
                        .mono(12, weight: .medium)
                        .foregroundStyle(Theme.failed)
                        .padding(.horizontal, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Theme.deck)
            .overlay(Rectangle().strokeBorder(Theme.failed, lineWidth: 1))
        }
    }
}

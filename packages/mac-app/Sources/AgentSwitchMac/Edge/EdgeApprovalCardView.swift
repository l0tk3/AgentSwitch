import AgentSwitchMacCore
import SwiftUI

/// Foreground approval card for local PC Edge jobs (`GET /edge/admin/pending` → `POST /edge/admin/jobs/:id/decision`).
/// Shared between `Settings › Edge Tools` and the standalone foreground `EdgeApprovalPanelController`.
///
/// Security invariants:
/// - Displays all frozen approval fields (`capabilityId`, `effectiveRisk`, `readOnlyUnverified`, `targetOrigin`,
///   `targetIdentity`, `method`, `canonicalActionPath`, `impactSummary`, `credentialRef`, `credentialVersion`,
///   `requesterScope`, `requesterHandle`, `paramsDigest`, `deadlineAt`).
/// - `allowApprovedPrivate` starts strictly `false` per `jobId` (keyed by `.id(pending.jobId)`) and is NEVER defaulted on.
/// - `Grant TTL` options appear ONLY when `EdgeApprovalPolicy.supportsGrant(for: pending)` allows persistent grants.
struct EdgeApprovalCardView: View {
    let pending: EdgePendingApproval
    let draft: EdgeToolsStore.ApprovalDraft
    let busy: Bool
    var fixedNow: Date? = nil
    var onDismissLater: (() -> Void)? = nil
    let onAllowPrivateChanged: @MainActor (Bool) -> Void
    let onGrantTtlChanged: @MainActor (Int?) -> Void
    let onDecide: @MainActor (_ approve: Bool, _ grantTtlSec: Int?, _ allowApprovedPrivate: Bool) -> Void

    @Environment(\.interfaceLook) private var look

    init(
        pending: EdgePendingApproval,
        draft: EdgeToolsStore.ApprovalDraft = .init(),
        busy: Bool,
        fixedNow: Date? = nil,
        onDismissLater: (() -> Void)? = nil,
        onAllowPrivateChanged: @escaping @MainActor (Bool) -> Void = { _ in },
        onGrantTtlChanged: @escaping @MainActor (Int?) -> Void = { _ in },
        onDecide: @escaping @MainActor (_ approve: Bool, _ grantTtlSec: Int?, _ allowApprovedPrivate: Bool) -> Void
    ) {
        self.pending = pending
        self.draft = draft
        self.busy = busy
        self.fixedNow = fixedNow
        self.onDismissLater = onDismissLater
        self.onAllowPrivateChanged = onAllowPrivateChanged
        self.onGrantTtlChanged = onGrantTtlChanged
        self.onDecide = onDecide
    }

    private var allowApprovedPrivate: Bool { draft.allowApprovedPrivate }
    private var selectedGrantTtl: Int? { draft.selectedGrantTtl }

    private var grantPresets: [Int] {
        EdgeApprovalPolicy.grantTtlPresets(for: pending)
    }

    private var accentColor: Color {
        if pending.effectiveRisk == .mutating { return Color.failed }
        if pending.effectiveRisk == .scopedRead || pending.readOnlyUnverified { return Color.waiting }
        return Color.ok
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            Text(pending.impactSummary)
                .font(look.isClassic ? .callout.weight(.medium) : .system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(look.isClassic ? .primary : Look.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if pending.readOnlyUnverified {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    StatusDot(level: .warning)
                    Text("Read-Only Unverified — target service semantics are not verified as read-only.")
                        .font(look.isClassic ? .caption : .system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.waiting)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            frozenMetadataGrid

            if pending.targetOrigin != nil {
                privateTargetOptIn
            }

            if !grantPresets.isEmpty {
                grantSelector
            }

            actionBar
        }
        .padding(.leading, 12)
        .padding(.trailing, 12)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(look.isClassic ? Look.panel : Look.ground)
        .overlay(alignment: .leading) {
            Rectangle().fill(accentColor).frame(width: look.isClassic ? 2 : 2.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.cardRadius : 0, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: look.isClassic ? Look.cardRadius : 0, style: .continuous)
                .strokeBorder(Look.line, lineWidth: 1)
        )
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            StatusDot(level: riskStatusLevel)
            Text(pending.capabilityId)
                .font(look.isClassic ? .headline.monospaced() : .system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(look.isClassic ? .primary : Look.ink)
                .textSelection(.enabled)
            Text("·")
                .foregroundStyle(Look.faint)
            Text(pending.effectiveRisk.label)
                .font(look.isClassic ? .caption.weight(.medium) : .system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(accentColor)
            if pending.readOnlyUnverified {
                Text("· Read-Only Unverified")
                    .font(look.isClassic ? .caption.weight(.medium) : .system(size: 11, design: .monospaced))
                    .foregroundStyle(Color.waiting)
            }
            Spacer(minLength: 8)
            deadlineBadge
        }
    }

    @ViewBuilder
    private var deadlineBadge: some View {
        if let fixedNow {
            deadlineLabel(now: fixedNow)
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                deadlineLabel(now: context.date)
            }
        }
    }

    private func deadlineLabel(now: Date) -> some View {
        let text = EdgeApprovalPolicy.remainingText(deadlineAtMs: pending.deadlineAt, now: now)
        let expired = text == "Expired"
        return Text(text)
            .font(look.isClassic ? .caption.monospacedDigit() : .system(size: 11, design: .monospaced))
            .foregroundStyle(expired ? Color.failed : Look.ink2)
            .fixedSize()
    }

    private var frozenMetadataGrid: some View {
        VStack(alignment: .leading, spacing: 5) {
            metaRow("Target Origin", value: pending.targetOrigin ?? "None (Local PC)")
            metaRow("Target Identity", value: pending.targetIdentity ?? "Unpinned")
            metaRow("Method", value: pending.method ?? "—")
            metaRow("Action Path", value: pending.canonicalActionPath)
            metaRow("Credential", value: "\(pending.credentialRef) · \(pending.credentialVersion)")
            metaRow("Requester", value: requesterDisplay)
            metaRow("Params Digest", value: pending.paramsDigest)
            metaRow("Deadline", value: Self.formatTimestamp(ms: pending.deadlineAt))
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(look.isClassic ? Look.ground : Look.panel)
        .overlay(
            RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
                .strokeBorder(Look.line, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous))
    }

    private func metaRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                .foregroundStyle(look.isClassic ? .secondary : Look.faint)
                .frame(width: 104, alignment: .leading)
            Text(value)
                .font(look.isClassic ? .caption.monospaced() : .system(size: 11, design: .monospaced))
                .foregroundStyle(look.isClassic ? .primary : Look.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var privateTargetOptIn: some View {
        VStack(alignment: .leading, spacing: 4) {
            if look.isClassic {
                Button {
                    onAllowPrivateChanged(!allowApprovedPrivate)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: allowApprovedPrivate ? "checkmark.square.fill" : "square")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(allowApprovedPrivate ? Color.accentColor : Color.secondary)
                        Text("Allow Private / LAN Target (allowApprovedPrivate)")
                            .font(.callout)
                            .foregroundStyle(.primary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel("Allow Private / LAN Target")
                .accessibilityValue(allowApprovedPrivate ? "On" : "Off")
            } else {
                Button {
                    onAllowPrivateChanged(!allowApprovedPrivate)
                } label: {
                    HStack(spacing: 8) {
                        Text(allowApprovedPrivate ? "[x]" : "[ ]")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(allowApprovedPrivate ? Color.signal : Look.ink2)
                        Text("Allow Private / LAN Target (allowApprovedPrivate)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Look.ink)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel("Allow Private / LAN Target")
                .accessibilityValue(allowApprovedPrivate ? "On" : "Off")
            }
            Text(allowApprovedPrivate
                 ? "Explicitly permits private/LAN IP access for this approval only."
                 : "Off by default — private/LAN targets remain blocked unless explicitly checked.")
                .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                .foregroundStyle(allowApprovedPrivate ? Color.waiting : Look.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(look.isClassic ? Look.ground : Look.panel)
        .overlay(
            RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
                .strokeBorder(allowApprovedPrivate ? Color.waiting : Look.line, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous))
    }

    private var grantSelector: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("Grant TTL")
                .font(look.isClassic ? .caption : .system(size: 11, design: .monospaced))
                .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
            grantOptionButton(label: "Once", ttl: nil)
            ForEach(grantPresets, id: \.self) { ttl in
                grantOptionButton(label: EdgeApprovalPolicy.formatDuration(seconds: ttl), ttl: ttl)
            }
            Spacer(minLength: 0)
        }
    }

    private func grantOptionButton(label: String, ttl: Int?) -> some View {
        let active = selectedGrantTtl == ttl
        return Button {
            onGrantTtlChanged(ttl)
        } label: {
            Text(label)
                .font(look.isClassic ? .caption.weight(active ? .semibold : .regular) : .system(size: 11, weight: active ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(active ? (look.isClassic ? Color.accentColor : Color.signal) : (look.isClassic ? .secondary : Look.ink2))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .overlay(alignment: .bottom) {
                    if active {
                        Rectangle().fill(look.isClassic ? Color.accentColor : Color.signal).frame(height: 1.5)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            if let onDismissLater {
                if look.isClassic {
                    Button("Later", action: onDismissLater)
                        .disabled(busy)
                } else {
                    Button("Later", action: onDismissLater)
                        .buttonStyle(PixelSettingsButtonStyle())
                        .disabled(busy)
                }
            }
            Spacer(minLength: 8)
            if look.isClassic {
                Button("Deny", role: .destructive) {
                    onDecide(false, nil, false)
                }
                .disabled(busy)
                Button(approveButtonLabel) {
                    onDecide(true, selectedGrantTtl, allowApprovedPrivate)
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
            } else {
                Button("Deny") {
                    onDecide(false, nil, false)
                }
                .buttonStyle(PixelSettingsButtonStyle(destructive: true))
                .disabled(busy)
                Button(approveButtonLabel) {
                    onDecide(true, selectedGrantTtl, allowApprovedPrivate)
                }
                .buttonStyle(PixelSettingsButtonStyle(prominent: true))
                .disabled(busy)
            }
        }
        .padding(.top, 2)
    }

    private var approveButtonLabel: String {
        if let ttl = selectedGrantTtl {
            return "Approve & Grant (\(EdgeApprovalPolicy.formatDuration(seconds: ttl)))"
        }
        return "Approve Once"
    }

    private var requesterDisplay: String {
        if let handle = pending.requesterHandle, !handle.isEmpty {
            return "\(handle) · \(pending.requesterScope)"
        }
        return pending.requesterScope
    }

    private var riskStatusLevel: StatusLevel {
        switch pending.effectiveRisk {
        case .observe: return .ok
        case .scopedRead: return .warning
        case .mutating: return .error
        }
    }

    private static func formatTimestamp(ms: Double) -> String {
        let date = Date(timeIntervalSince1970: ms / 1000.0)
        return date.formatted(date: .abbreviated, time: .standard)
    }
}

import AgentSwitchKit
import SwiftUI

/// Remote approval sheet for a paired Mac's local `pc.*` Edge request (`#7191`).
///
/// Strict isolation guarantees:
/// - Never mixed with mobile `EdgePendingJob` or `EdgeRuntime`.
/// - Never claims an `ExecLease` or runs mobile TLS certificate probes (`EdgeFieldClient.diagnose`).
/// - Always passes the exact 11-field `frozenSnapshot` untouched and omits `grantTtlSec` for one-time approval.
/// - Uses `@State` directly without inline custom closures in `body`.
struct EdgeRemoteLocalApprovalSheet: View {
    let item: EdgeLocalPendingApproval
    let nodeName: String
    let originBindingGen: Int
    let originFingerprint: String?

    @Environment(AppModel.self) private var model
    @Environment(AppLock.self) private var lock
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @Environment(\.dismiss) private var dismiss

    @State private var allowApprovedPrivate = false

    private var edge: EdgeCoordinator { model.edge }
    private var busy: Bool { edge.busyRemoteLocalJobId == item.jobId }

    private var isPublicIpLiteral: Bool {
        guard let origin = item.targetOrigin,
              let parsed = try? EdgeSSRF.parseStructuredTarget(origin: origin, relativePath: "/", allowHttp: true),
              let norm = EdgeSSRF.normalizeIp(parsed.hostname) else { return false }
        return EdgeSSRF.classifyIp(norm.ip) == .public
    }

    private var isPrivateIpLiteral: Bool {
        guard let origin = item.targetOrigin,
              let parsed = try? EdgeSSRF.parseStructuredTarget(origin: origin, relativePath: "/", allowHttp: true),
              let norm = EdgeSSRF.normalizeIp(parsed.hostname) else { return false }
        return EdgeSSRF.classifyIp(norm.ip) == .privateLAN
    }

    private var showPrivateTargetToggle: Bool {
        item.allowApprovedPrivate || (item.targetOrigin != nil && !isPublicIpLiteral)
    }

    var body: some View {
        let _ = paletteSignature
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let nowMs = Int64(context.date.timeIntervalSince1970 * 1000)
                let expired = nowMs >= item.deadlineAt
                let remainingSec = max(0, Int((item.deadlineAt - nowMs) / 1000))
                let approveDisabled = busy || lock.locked || expired || (isPrivateIpLiteral && !allowApprovedPrivate)

                LookForm {
                    statusSection(remainingSec: remainingSec, expired: expired)
                    requestSection
                    targetSection
                    auditSection(remainingSec: remainingSec, expired: expired)
                    if showPrivateTargetToggle || expired {
                        guardsSection(expired: expired)
                    }
                    if let err = edge.remoteLocalError {
                        Section {
                            Text(err).font(.footnote).foregroundStyle(Theme.failed)
                        }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    pinnedActionBar(expired: expired, approveDisabled: approveDisabled)
                }
            }
            .navigationTitle("Mac Approval")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        if look.isClassic { Text("Close") } else { Text("Close").mono(15) }
                    }
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
            }
        }
        .presentationDetents([.large])
        .onChange(of: item.jobId) { _, _ in
            allowApprovedPrivate = false
        }
    }

    private func statusSection(remainingSec: Int, expired: Bool) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(expired ? Theme.failed : Theme.waiting.opacity(0.85))
                        .frame(width: 7, height: 7)
                    Text("Mac · \(nodeName) · \(item.capabilityId)")
                        .font(look.isClassic ? .subheadline.weight(.semibold) : .system(size: 13.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(2)
                }
                Text("This request runs on \(nodeName), not on this iPhone. Approving grants a one-time execution on your Mac using the frozen parameters below.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                Text(expired ? "Expired" : "Expires in \(remainingSec)s")
                    .mono(12)
                    .foregroundStyle(expired ? Theme.failed : Theme.inkDim)
            }
            .padding(.vertical, 2)
        }
    }

    private var requestSection: some View {
        Section {
            detailRow("Capability", value: item.capabilityId, mono: true)
            detailRow("Risk Level", value: riskLabel, mono: true, tone: riskTone)
            if item.readOnlyUnverified == true {
                Text("Read-only behavior is unverified for this endpoint; treat with caution.")
                    .font(.footnote)
                    .foregroundStyle(Theme.waiting)
            }
            if let method = item.method {
                detailRow("Method", value: method, mono: true)
            }
            detailRow("Action Path", value: item.canonicalActionPath, mono: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Impact Summary")
                    .font(.caption)
                    .foregroundStyle(Theme.inkDim)
                Text(item.impactSummary)
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        } header: {
            SectionLabel("Action")
        }
    }

    private var targetSection: some View {
        Section {
            detailRow("Target Origin", value: item.targetOrigin ?? "None (local on Mac)", mono: true)
            if let tid = item.targetIdentity {
                detailRow("Target Identity", value: tid, mono: true)
            }
            detailRow("Credential", value: "\(item.credentialRef) (\(item.credentialVersion))", mono: true)
        } header: {
            SectionLabel("Target & Credentials")
        }
    }

    private func auditSection(remainingSec: Int, expired: Bool) -> some View {
        Section {
            detailRow("Requester", value: item.requesterHandle ?? "Session", mono: true)
            detailRow("Scope", value: item.requesterScope, mono: true)
            detailRow("Provider", value: "\(item.providerId) (\(nodeName))", mono: true)
            detailRow("Pairing Epoch", value: item.pairingEpoch, mono: true)
            detailRow("Params SHA-256", value: item.paramsDigest, mono: true)
            detailRow("Deadline", value: expired ? "Expired" : "in \(remainingSec)s", mono: true, tone: expired ? Theme.failed : Theme.secondaryInk)
        } header: {
            SectionLabel("Frozen Snapshot")
        }
    }

    private func guardsSection(expired: Bool) -> some View {
        Section {
            if expired {
                Text("This request has expired and can no longer be approved.")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
            }
            if showPrivateTargetToggle {
                Toggle(
                    isPrivateIpLiteral ? "Allow Private / LAN Target (Required)" : "Allow Private / LAN Target",
                    isOn: $allowApprovedPrivate
                )
                .tint(look.isClassic ? Theme.signal : Theme.ink)
            }
        } header: {
            SectionLabel("Pre-Execution Checks")
        }
    }

    private func pinnedActionBar(expired: Bool, approveDisabled: Bool) -> some View {
        VStack(spacing: 8) {
            Divider().overlay(Theme.line)
            if lock.locked {
                Text("Unlock AgentSwitch before approving or denying Mac requests.")
                    .font(.footnote)
                    .foregroundStyle(Theme.waiting)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            } else if expired {
                Text("Request expired")
                    .font(.caption)
                    .foregroundStyle(Theme.failed)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            } else if isPrivateIpLiteral && !allowApprovedPrivate {
                Text("Enable Allow Private / LAN Target to approve private LAN access on Mac.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
            HStack(spacing: 12) {
                Button(role: .destructive) {
                    Task {
                        await edge.denyRemoteLocal(
                            item: item,
                            expectedGen: originBindingGen,
                            expectedFingerprint: originFingerprint
                        )
                    }
                } label: {
                    Text("Deny")
                        .font(look.isClassic ? .subheadline.weight(.medium) : .system(size: 14, weight: .medium, design: .monospaced))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .overlay {
                            RoundedRectangle(cornerRadius: look.isClassic ? 10 : 0)
                                .stroke(Theme.line, lineWidth: look.isClassic ? 0.5 : 1)
                        }
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.failed)
                .disabled(busy || lock.locked)

                Button {
                    Task {
                        await edge.approveRemoteLocal(
                            item: item,
                            allowApprovedPrivate: allowApprovedPrivate,
                            expectedGen: originBindingGen,
                            expectedFingerprint: originFingerprint
                        )
                    }
                } label: {
                    HStack(spacing: 6) {
                        if busy {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Approve Once")
                                .font(look.isClassic ? .subheadline.weight(.semibold) : .system(size: 14, weight: .semibold, design: .monospaced))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(approveDisabled ? Theme.line.opacity(0.4) : (look.isClassic ? Theme.signal : Theme.ink))
                    .foregroundStyle(approveDisabled ? Theme.inkDim : Theme.base)
                    .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? 10 : 0))
                }
                .buttonStyle(.plain)
                .disabled(approveDisabled)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .background(Theme.panel)
    }

    private func detailRow(_ title: String, value: String, mono: Bool = false, tone: Color = Theme.secondaryInk) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Theme.inkDim)
            Text(value)
                .font(mono ? .system(size: 12.5, design: .monospaced) : .subheadline)
                .foregroundStyle(tone)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 1)
    }

    private var riskLabel: String {
        switch item.effectiveRisk {
        case .observe: "observe (low)"
        case .scopedRead: "scoped_read (medium)"
        case .mutating: "mutating (high)"
        }
    }

    private var riskTone: Color {
        switch item.effectiveRisk {
        case .observe: Theme.done
        case .scopedRead: Theme.waiting
        case .mutating: Theme.failed
        }
    }
}

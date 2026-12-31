import AgentSwitchKit
import SwiftUI

/// Foreground approval card for mobile Edge Tool requests (§1.2, §2.2, `docs/design-rules.md`).
///
/// - Clearly distinguishes "Notice Received" from "Approved to Execute".
/// - Displays every frozen approval field without hiding (`capabilityId`, `effectiveRisk`, `readOnlyUnverified`,
///   `targetOrigin`, `targetIdentity`, `method`, `canonicalActionPath`, `impactSummary`, `credentialRef`,
///   `credentialVersion`, `requesterScope`, `requesterHandle`, `paramsDigest`, `deadlineAt`, `providerId`, `pairingEpoch`).
/// - Avoids `Binding(get:set:)` in `body` (Xcode 26.6 IRGen rule).
struct EdgeApprovalSheet: View {
    let job: EdgePendingJob
    @Environment(AppModel.self) private var model
    @Environment(AppLock.self) private var lock
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @Environment(\.dismiss) private var dismiss

    @State private var allowApprovedPrivate = false
    @State private var selectedGrantTTL: Int? = nil
    @State private var frozenCredentialVersion: String? = nil

    private var edge: EdgeCoordinator { model.edge }
    private var busy: Bool { edge.busyJobId == job.jobId }
    private var resolvedIdentity: String? { job.targetIdentity ?? edge.probedCertByJob[job.jobId] }
    private var isHttpsTarget: Bool { job.targetOrigin?.lowercased().hasPrefix("https://") == true }
    private var isPublicIpLiteral: Bool {
        guard let origin = job.targetOrigin,
              let parsed = try? EdgeSSRF.parseStructuredTarget(origin: origin, relativePath: "/", allowHttp: true),
              let norm = EdgeSSRF.normalizeIp(parsed.hostname) else { return false }
        return EdgeSSRF.classifyIp(norm.ip) == .public
    }
    private var isPrivateIpLiteral: Bool {
        guard let origin = job.targetOrigin,
              let parsed = try? EdgeSSRF.parseStructuredTarget(origin: origin, relativePath: "/", allowHttp: true),
              let norm = EdgeSSRF.normalizeIp(parsed.hostname) else { return false }
        return EdgeSSRF.classifyIp(norm.ip) == .privateLAN
    }
    /// Show private/LAN opt-in for private IP literals AND non-IP hostnames (e.g. `nas.local`) so LAN domains can be authorized (#6735 B2).
    private var showPrivateTargetToggle: Bool { job.targetOrigin != nil && !isPublicIpLiteral }
    private var isExpired: Bool { Int64(Date().timeIntervalSince1970 * 1000) >= job.deadlineAt }
    private var displayedCredentialVersion: String {
        if job.resolvedCredentialVersion == "pending_device" {
            return frozenCredentialVersion ?? edge.credentialVersion(ref: job.resolvedCredentialRef) ?? "Not enrolled on device"
        }
        return job.resolvedCredentialVersion
    }
    private var missingLocalCredential: Bool {
        job.resolvedCredentialVersion == "pending_device"
            && (frozenCredentialVersion ?? edge.credentialVersion(ref: job.resolvedCredentialRef)) == nil
    }
    private var needsCertProbe: Bool { isHttpsTarget && (resolvedIdentity?.lowercased().hasPrefix("tls_sha256:") != true) }
    private var needsLocalNetAuth: Bool {
        EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: job.capabilityId, targetOrigin: job.targetOrigin)
            && edge.localNetwork.state == .undetermined
    }
    private var localNetDenied: Bool {
        EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: job.capabilityId, targetOrigin: job.targetOrigin)
            && edge.localNetwork.state == .denied
    }
    private var canGrantTTL: Bool {
        // Queued manual confirmation never creates a new TTL grant (#6789 P0-3); plaintext http:// and raw L4/DNS capabilities never get a grant (§1.3)
        guard job.executionState == .pendingApproval else { return false }
        guard !EdgeMobileCapabilities.isRawL4NoCredentialOnly(job.capabilityId) else { return false }
        guard job.targetOrigin == nil || (isHttpsTarget && resolvedIdentity?.lowercased().hasPrefix("tls_sha256:") == true) else {
            return false
        }
        return true
    }
    private var ttlChoices: [(label: String, sec: Int?)] {
        if job.resolvedRisk == .mutating {
            return [("Once", nil), ("5m", 300), ("10m", 600)]
        }
        return [("Once", nil), ("10m", 600), ("30m", 1800)]
    }
    private var approveDisabled: Bool {
        busy || lock.locked || !edge.currentGate.canAcceptNewJob || !edge.snapshot.canAcceptNewJob
            || edge.snapshot.disabledByMac || edge.snapshot.pairingEpoch != job.pairingEpoch
            || isExpired || missingLocalCredential
            || needsCertProbe || localNetDenied
            || (isPrivateIpLiteral && !allowApprovedPrivate)
    }

    var body: some View {
        let _ = paletteSignature
        NavigationStack {
            LookForm {
                statusSection
                requestSection
                targetAndAuthSection
                auditMetadataSection
                if showPrivateTargetToggle || needsLocalNetAuth || localNetDenied || needsCertProbe || missingLocalCredential || isExpired {
                    guardsSection
                }
                if canGrantTTL {
                    grantSection
                }
                if let err = edge.lastError {
                    Section {
                        Text(err).font(.footnote).foregroundStyle(Theme.failed)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                pinnedActionBar
            }
            .onAppear {
                if job.resolvedCredentialVersion == "pending_device" {
                    frozenCredentialVersion = edge.credentialVersion(ref: job.resolvedCredentialRef)
                }
            }
            .onDisappear {
                edge.cancelProbe(for: job.jobId)
            }
            .navigationTitle("Edge Approval")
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
    }

    private var statusSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Theme.waiting.opacity(0.85))
                        .frame(width: 7, height: 7)
                    Text(job.executionState == .queued ? "Confirmation Required · Not Yet Executed" : "Notice Received · Not Yet Executed")
                        .font(look.isClassic ? .subheadline.weight(.semibold) : .system(size: 13.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                }
                Text(job.executionState == .queued
                     ? "No matching local grant is available on this device. Confirm once in foreground to claim and run this job without creating a reusable grant."
                     : "Receiving this notice does not authorize execution. Review the frozen parameters below and approve in foreground to issue a one-time execution lease.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        }
    }

    private var requestSection: some View {
        Section {
            detailRow("Capability", value: job.capabilityId, mono: true)
            detailRow("Risk Level", value: riskLabel, mono: true, tone: riskTone)
            if job.readOnlyUnverified == true {
                Text("Read-only behavior is unverified for this endpoint; treat with caution.")
                    .font(.footnote)
                    .foregroundStyle(Theme.waiting)
            }
            if let method = job.method {
                detailRow("Method", value: method, mono: true)
            }
            detailRow("Action Path", value: job.resolvedActionPath, mono: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Impact Summary")
                    .font(.caption)
                    .foregroundStyle(Theme.inkDim)
                Text(job.resolvedImpactSummary)
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        } header: {
            SectionLabel("Action")
        }
    }

    private var targetAndAuthSection: some View {
        Section {
            detailRow("Target Origin", value: job.targetOrigin ?? "None (local observation)", mono: true)
            detailRow("Target Identity", value: resolvedIdentity ?? (isHttpsTarget ? "Unpinned (verify required)" : "None"), mono: true, tone: needsCertProbe ? Theme.waiting : Theme.secondaryInk)
            detailRow("Credential Ref", value: job.resolvedCredentialRef, mono: true)
            detailRow("Credential Ver.", value: displayedCredentialVersion, mono: true, tone: missingLocalCredential ? Theme.failed : Theme.secondaryInk)
            detailRow("Network Epoch", value: edge.pathSnapshot.networkEpoch ?? "Unknown", mono: true)
        } header: {
            SectionLabel("Target & Credentials")
        }
    }

    private var auditMetadataSection: some View {
        Section {
            detailRow("Requester", value: job.requesterHandle ?? "Session", mono: true)
            detailRow("Scope", value: job.requesterScope, mono: true)
            detailRow("Provider", value: job.providerId, mono: true)
            detailRow("Pairing Epoch", value: job.pairingEpoch, mono: true)
            detailRow("Params SHA-256", value: job.paramsDigest ?? "Missing", mono: true)
            detailRow("Deadline", value: deadlineLabel, mono: true)
        } header: {
            SectionLabel("Frozen Snapshot")
        }
    }

    private var guardsSection: some View {
        Section {
            if needsLocalNetAuth {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Local Network Permission")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.ink)
                        Text("iOS requires foreground Local Network access before probing LAN targets.")
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                    Spacer(minLength: 8)
                    Button {
                        Task { await edge.requestLocalNetworkPermission() }
                    } label: {
                        Text(edge.localNetwork.probing ? "Checking…" : "Allow")
                            .mono(13, weight: .medium)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(look.isClassic ? Theme.signal : Theme.ink)
                    .disabled(edge.localNetwork.probing)
                }
            } else if localNetDenied {
                Text("Local Network permission is denied in iOS Settings. Enable it before approving LAN tools.")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
            }

            if isExpired {
                Text("This request has expired and can no longer be approved.")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
            }

            if missingLocalCredential {
                Text("Local credential \"\(job.resolvedCredentialRef)\" is not enrolled on this phone. Add it in Edge Tools › Local Field Credentials first.")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
            }

            if showPrivateTargetToggle {
                Toggle(isPrivateIpLiteral ? "Allow Private / LAN Target (Required)" : "Allow Private / LAN Target (If DNS Resolves Locally)", isOn: $allowApprovedPrivate)
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
            }

            if needsCertProbe {
                Button {
                    Task { await edge.probeCertificate(for: job, allowApprovedPrivate: allowApprovedPrivate) }
                } label: {
                    HStack {
                        Text(edge.probingCertJobId == job.jobId ? "Verifying TLS Certificate…" : "Verify TLS Certificate (tls_sha256)")
                            .font(look.isClassic ? .subheadline.weight(.medium) : .system(size: 13.5, weight: .medium, design: .monospaced))
                        Spacer()
                        if edge.probingCertJobId == job.jobId {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .tint(look.isClassic ? Theme.signal : Theme.ink)
                .disabled(
                    edge.probingCertJobId != nil
                        || isExpired
                        || localNetDenied
                        || lock.locked
                        || !edge.currentGate.canAcceptNewJob
                        || !edge.snapshot.canAcceptNewJob
                        || edge.snapshot.disabledByMac
                        || edge.snapshot.pairingEpoch != job.pairingEpoch
                        || (isPrivateIpLiteral && !allowApprovedPrivate)
                )
            }
        } header: {
            SectionLabel("Pre-Execution Checks")
        }
    }

    private var grantSection: some View {
        Section {
            HStack(spacing: 8) {
                Text("Lease / Grant")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                ForEach(ttlChoices, id: \.label) { item in
                    let selected = selectedGrantTTL == item.sec
                    Button {
                        selectedGrantTTL = item.sec
                    } label: {
                        Text(item.label)
                            .mono(12.5, weight: selected ? .semibold : .regular)
                            .foregroundStyle(selected ? (look.isClassic ? Theme.signal : Theme.ink) : Theme.inkDim)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .overlay(alignment: .bottom) {
                                if selected {
                                    Rectangle()
                                        .fill(look.isClassic ? Theme.signal : Theme.ink)
                                        .frame(height: 1.5)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            SectionLabel("Authorization Duration")
        }
    }

    private var approveDisabledHint: String? {
        if busy || lock.locked { return nil }
        if isExpired { return "Request expired" }
        if localNetDenied { return "Enable Local Network in iOS Settings to approve" }
        if missingLocalCredential { return "Enroll local credential \"\(job.resolvedCredentialRef)\" in Edge Tools first" }
        if isPrivateIpLiteral && !allowApprovedPrivate { return "Scroll down to enable Allow Private / LAN Target" }
        if needsCertProbe { return "Scroll down to verify TLS certificate (tls_sha256)" }
        if !edge.currentGate.canAcceptNewJob { return "Foreground unlocked state required" }
        return nil
    }

    /// Pinned bottom action bar so Approve/Deny are always visible above the fold (#6735 P1, #6819 hint).
    private var pinnedActionBar: some View {
        VStack(spacing: 8) {
            Divider().overlay(Theme.line)
            if lock.locked {
                Text("Unlock AgentSwitch before approving or denying Edge requests.")
                    .font(.footnote)
                    .foregroundStyle(Theme.waiting)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            } else if let hint = approveDisabledHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
            HStack(spacing: 12) {
                Button(role: .destructive) {
                    Task { await edge.deny(job: job) }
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
                        await edge.approve(
                            job: job,
                            grantTtlSec: canGrantTTL ? selectedGrantTTL : nil,
                            allowApprovedPrivate: allowApprovedPrivate,
                            expectedCredentialVersion: frozenCredentialVersion
                        )
                    }
                } label: {
                    HStack(spacing: 6) {
                        if busy {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(selectedGrantTTL == nil ? "Approve Once" : "Approve & Grant")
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
        switch job.resolvedRisk {
        case .observe: return "observe"
        case .scopedRead: return job.readOnlyUnverified == true ? "scoped_read · unverified" : "scoped_read"
        case .mutating: return "mutating"
        }
    }

    private var riskTone: Color {
        switch job.resolvedRisk {
        case .observe: return Theme.done
        case .scopedRead: return job.readOnlyUnverified == true ? Theme.waiting : Theme.ink
        case .mutating: return Theme.failed
        }
    }

    private var deadlineLabel: String {
        let date = Date(timeIntervalSince1970: TimeInterval(job.deadlineAt) / 1000.0)
        let rem = Int(date.timeIntervalSinceNow.rounded())
        let formatted = date.formatted(date: .omitted, time: .standard)
        if rem > 0 { return "\(formatted) (\(rem)s left)" }
        return "\(formatted) (expired)"
    }
}

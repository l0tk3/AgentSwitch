import AgentSwitchMacCore
import AppKit
import SwiftUI

/// The versions of an agent there are (docs/agents-v0.md §8): a line per install, the radio on the left saying which one
/// AgentSwitch runs; the offer of one that is not there; `Install Version…`.
struct AgentVersionSection: View {
    @Environment(\.agentsAct) private var act
    let board: AgentsBoard
    let report: AgentReport
    let delete: (AgentInstall) -> Void
    let clean: () -> Void
    let pin: () -> Void
    let restart: () -> Void

    var body: some View {
        let agent = report.agent
        let channels = board.releases?.channels(agent)
        let used = board.inUse(report)
        let job = board.job(agent)
        // A job that failed holds only its own line until it is read; the others can be used again.
        let busy = job.map { !$0.failed } ?? false
        let rows = AgentRow.rows(report, channels: channels)
        Section {
            ForEach(rows) { row in
                switch row {
                case .install(let install):
                    let newer = board.newer(for: install)
                    let managed = install.source == .stable || install.source == .beta || install.source == .pinned
                    InstallRow(install: install, used: used?.key == install.key, newer: newer, detail: AgentText.detail(install, home: board.home),
                               checkedAt: board.stableCheckedAt(for: install),
                               checking: install.source == .stable ? board.checking : false,
                               job: job?.row == install.key ? job : nil, busy: busy,
                               use: { act.run(AgentsAction(.use, agent: agent, key: install.key)) },
                               check: install.source == .stable ? { act.run(AgentsAction(.check)) } : nil,
                               update: install.source == .stable || install.source == .beta ? newer.map { version in { act.run(AgentsAction(.update, agent: agent, key: install.key, version: version)) } } : nil,
                               delete: managed ? { delete(install) } : nil)
                case .missing(let source, let available):
                    // The vendor's installer picks its own newest where the channel was not read; a beta needs its number.
                    let can = source == .stable || available != nil
                    MissingRow(agent: agent, source: source, available: available, job: job?.row == row.id ? job : nil, busy: busy,
                               install: can ? { act.run(AgentsAction(.install, agent: agent, source: source, version: available, row: row.id)) } : nil)
                case .leftovers(let leftovers):
                    LeftoversRow(leftovers: leftovers, job: job?.row == row.id ? job : nil, busy: busy, clean: clean)
                }
            }
            // The choice made here is not what the service runs yet: said here, where it was made, with the way to
            // make it so (on 2026-10-06 the line at the top of the page alone went unseen).
            if board.pending.contains(agent) {
                RestartRow(detail: AgentText.pendingRestart(report, chosen: used, applied: board.applied(agent)), restart: restart)
            }
            // A pinned version on its way has no line of its own yet.
            if let job, !rows.contains(where: { $0.id == job.row }) {
                HStack(spacing: 10) {
                    LookChoice(on: false, multi: false, size: 12).foregroundStyle(Look.faint).opacity(0.45)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(job.source.title)
                        Text(job.version ?? "").foregroundStyle(.secondary).monospacedDigit()
                    }
                    Spacer(minLength: 12)
                    JobProgress(job: job)
                }
                .jobFooter(active: !job.failed, fraction: AgentText.effectiveFraction(phase: job.phase, fraction: job.fraction), error: job.error)
                .padding(.vertical, 2)
            }
            if let note { Text(note).settingsDetail().fixedSize(horizontal: false, vertical: true) }
            if agent.betaCommand != nil {
                SettingsActionRow("Other Version") { Button("Install Version…", action: pin).disabled(busy) }
            }
        } header: {
            SectionLabel("Version")
        }
    }

    private var note: String? {
        if AgentSelection.lost(report, saved: board.use[report.agent.rawValue]) {
            let now = board.inUse(report).map { ". AgentSwitch now uses \($0.source.title) \($0.version ?? "")" } ?? ""
            return "The version you chose is no longer there\(now)"
        }
        return report.agent == .pi && report.install("stable") == nil ? "pi needs Node.js 22.19 or later" : nil
    }
}

/// Grok's or Antigravity's version (docs/agents-v0.md §13, `#5816`, `#5817`): `Stable 1.6.4` over `agy · ~/.local/bin`
/// and `Up to Date · Checked …`, with `Check for Updates` when no newer version is known (removing the misleading
/// permanent `Update` button on Antigravity) and `Update → <newer>` only when a newer release is confirmed. Active
/// updates render live stages and a full-width linear progress bar underneath.
struct AgentExtraSection: View {
    @Environment(AppModel.self) private var model
    let extra: AgentExtra
    var home: String? = nil
    let job: AgentExtraJob?
    var checking = false
    var check: () -> Void = {}
    var install: () -> Void = {}
    let update: () -> Void

    private var detail: String {
        guard let binary = extra.binary else { return extra.command }
        let resolvedHome = home ?? model.paths.userHome.path
        let folder = DisplayPath.short((binary as NSString).deletingLastPathComponent, home: resolvedHome)
        return "\(extra.command) · \(folder)"
    }

    private var statusSubtitle: String? {
        guard extra.installed, job == nil, extra.problem == nil else { return nil }
        if let newer = extra.newer {
            if let checkedAt = extra.checkedAt {
                return "Version \(newer) available · Checked \(checkedAt.formatted(date: .abbreviated, time: .shortened))"
            }
            return "Version \(newer) available"
        }
        if let checkedAt = extra.checkedAt {
            return "Up to Date · Checked \(checkedAt.formatted(date: .abbreviated, time: .shortened))"
        }
        if extra.canCheck, extra.latest != nil {
            return "Up to Date"
        }
        return nil
    }

    var body: some View {
        Section {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 10) {
                    leadingInfo.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 12)
                    trailingControls.layoutPriority(1)
                }
                HStack(alignment: .center, spacing: 10) {
                    leadingInfo.frame(minWidth: 160, alignment: .leading)
                    Spacer(minLength: 8)
                    trailingControls.layoutPriority(1)
                }
                VStack(alignment: .leading, spacing: 8) {
                    leadingInfo
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        trailingControls
                    }
                }
            }
            .jobFooter(active: job != nil && job?.failed == false,
                       fraction: job.flatMap { AgentText.effectiveFraction(phase: $0.phase, fraction: $0.fraction) },
                       error: job?.error)
            .padding(.vertical, 2)
        } header: {
            SectionLabel("Version")
        }
    }

    private var leadingInfo: some View {
        HStack(alignment: .center, spacing: 10) {
            LookChoice(on: false, multi: false, size: 12).foregroundStyle(Look.faint).opacity(0.45)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Stable").mono12().lineLimit(1).fixedSize()
                    Text(extra.version ?? (extra.installed ? "…" : "Not Installed")).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                Text(detail).font(.caption.monospaced()).foregroundStyle(extra.installed ? .secondary : .tertiary)
                    .lineLimit(1).truncationMode(.middle).help(extra.binary ?? extra.command)
                if let problem = extra.problem {
                    SaidText(problem).font(.caption).foregroundStyle(Color.waiting)
                } else if let statusSubtitle {
                    Text(statusSubtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        if let job {
            ExtraJobProgress(job: job)
        } else if extra.installed {
            if let newer = extra.newer {
                Button("Update → \(newer)", action: update).controlSize(.small).fixedSize()
            } else if extra.canCheck {
                Button(checking ? "Checking…" : "Check for Updates", action: check)
                    .controlSize(.small)
                    .disabled(checking)
                    .fixedSize()
            } else {
                Button("Check for Updates", action: update)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Check for and install \(extra.title) updates")
            }
        } else {
            Button("Install", action: install)
                .controlSize(.small)
                .fixedSize()
        }
    }
}

/// Shared full-width linear progress bar for Settings › Agents (`#5816`), matching `ReleaseProgressBar` height/tokens:
/// determinate fill when `fraction` is known, active linear indeterminate bar otherwise (never a circular spinner).
struct AgentProgressBar: View {
    let fraction: Double?
    var height: CGFloat = 5
    @Environment(\.interfaceLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onScreen) private var onScreen

    var body: some View {
        let radius: CGFloat = look.isClassic ? height / 2 : 0
        let trackOpacity: Double = look.isClassic ? 0.65 : 0.9
        if let fraction {
            let clamped = min(1, max(0, fraction))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(Look.line.opacity(trackOpacity))
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(Color.signal)
                        .frame(width: min(geo.size.width, max(clamped > 0 ? height : 0, geo.size.width * clamped)))
                }
            }
            .frame(height: height)
            .animation(.linear(duration: 0.25), value: clamped)
            .accessibilityValue("\(Int((clamped * 100).rounded()))%")
        } else {
            IndeterminateProgressBar(height: height, cornerRadius: radius, trackOpacity: trackOpacity,
                                     animate: onScreen && !reduceMotion)
                .accessibilityValue("In progress")
        }
    }
}

/// Sliding linear indeterminate progress bar (rounded in Classic, square in Pixel; GPU-driven Core Animation, paused off-screen / Reduce Motion).
private struct IndeterminateProgressBar: View {
    let height: CGFloat
    let cornerRadius: CGFloat
    let trackOpacity: Double
    let animate: Bool
    @State private var atEnd = false

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let runner = max(32, min(110, width * 0.28))
            let travel = max(0, width - runner)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Look.line.opacity(trackOpacity))
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.signal)
                    .frame(width: runner, height: height)
                    .offset(x: animate ? (atEnd ? travel : 0) : travel * 0.35)
            }
            .clipped()
            .onAppear { startAnimationIfNeeded() }
            .onChange(of: animate) { _, _ in startAnimationIfNeeded() }
        }
        .frame(height: height)
    }

    private func startAnimationIfNeeded() {
        if animate {
            atEnd = false
            withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                atEnd = true
            }
        } else {
            withAnimation(.none) { atEnd = false }
        }
    }
}

private extension View {
    /// Places a full-width linear progress bar underneath an active job row, or the failure message once stopped (`#5816`).
    func jobFooter(active: Bool, fraction: Double?, error: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            self
            if active {
                AgentProgressBar(fraction: fraction, height: 5)
                    .padding(.top, 2)
            }
            if let error {
                SaidText(error).font(.caption).foregroundStyle(Color.failed).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }
}

/// Their updater on its row: live stage text while running (linear progress bar sits full-width beneath), or Show Log + OK on failure.
private struct ExtraJobProgress: View {
    @Environment(AppModel.self) private var model
    @Environment(\.agentsAct) private var act
    let job: AgentExtraJob

    var body: some View {
        if job.failed {
            HStack(spacing: 8) {
                if act.local { Button("Show Log") { NSWorkspace.shared.open(model.agentExtraLogFile(job.id)) }.controlSize(.small).fixedSize() }
                Button("OK") { act.run(AgentsAction(.dismiss, extra: job.id)) }.controlSize(.small).fixedSize()
            }
        } else {
            Text(AgentText.status(phase: job.phase, detail: job.detail, fraction: job.fraction))
                .mono(12)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// `◉ Stable 2.1.291`, under it `claude · ~/.local/bin · Follows Latest`; on the right its size and what can be done
/// with it, or the job at work on it.
private struct InstallRow: View {
    let install: AgentInstall
    let used: Bool
    let newer: String?
    let detail: String
    var checkedAt: Date? = nil
    var checking = false
    let job: AgentJob?
    /// Another job runs for this agent: the buttons wait.
    let busy: Bool
    let use: () -> Void
    var check: (() -> Void)? = nil
    let update: (() -> Void)?
    let delete: (() -> Void)?

    private var upToDateLine: String? {
        guard install.source == .stable, newer == nil, job == nil, let checkedAt else { return nil }
        return "Up to Date · Checked \(checkedAt.formatted(date: .abbreviated, time: .shortened))"
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                leadingInfo.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                trailingControls(showSize: true).layoutPriority(1)
            }
            HStack(alignment: .center, spacing: 10) {
                leadingInfo.frame(minWidth: 170, alignment: .leading)
                Spacer(minLength: 8)
                trailingControls(showSize: false).layoutPriority(1)
            }
            VStack(alignment: .leading, spacing: 8) {
                leadingInfo
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    trailingControls(showSize: true)
                }
            }
        }
        .jobFooter(active: job != nil && job?.failed == false,
                   fraction: job.flatMap { AgentText.effectiveFraction(phase: $0.phase, fraction: $0.fraction) },
                   error: job?.error)
        .padding(.vertical, 2)
    }

    private var leadingInfo: some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: use) {
                LookChoice(on: used, multi: false, size: 12)
                    .foregroundStyle(used ? Color.brand : Look.faint)
            }
            .buttonStyle(.plain)
            .disabled(!install.selectable)
            .opacity(install.selectable ? 1 : 0.3)
            .help(used ? "AgentSwitch uses this version" : install.selectable ? "Use this version in AgentSwitch" : "AgentSwitch can’t use this version")
            .accessibilityLabel("Use \(install.source.title) \(install.version ?? "")")
            .accessibilityAddTraits(used ? .isSelected : [])
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(install.source.title).mono12().lineLimit(1).fixedSize()
                    Text(install.version ?? "…").foregroundStyle(.secondary).monospacedDigit().lineLimit(1).truncationMode(.middle).help(install.version ?? "")
                }
                Text(detail).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(install.location)
                if let caution = AgentText.caution(install) {
                    Text(caution).font(.caption).foregroundStyle(Color.waiting)
                }
                if let upToDateLine {
                    Text(upToDateLine).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }

    @ViewBuilder
    private func trailingControls(showSize: Bool) -> some View {
        if let job {
            JobProgress(job: job)
        } else {
            HStack(spacing: 8) {
                // An update's button is as long as its version: the size gives way to it.
                if showSize, let bytes = install.bytes, newer == nil {
                    Text(AgentText.size(bytes)).mono(12).foregroundStyle(.secondary).frame(minWidth: 54, alignment: .trailing).fixedSize()
                }
                if let newer {
                    if let update {
                        Button("Update → \(newer)", action: update).controlSize(.small).disabled(busy).fixedSize()
                    } else {
                        HStack(spacing: 5) {
                            StatusDot(level: .warning)
                            Text("\(newer) Available").mono(12).foregroundStyle(.secondary)
                        }
                        .fixedSize()
                        .help("\(newer) is available")
                    }
                } else if install.source == .stable, let check {
                    Button(checking ? "Checking…" : "Check for Updates", action: check)
                        .controlSize(.small)
                        .disabled(busy || checking)
                        .fixedSize()
                }
                if let delete {
                    SettingsDeleteButton("Delete…", action: delete).controlSize(.small).disabled(busy).fixedSize()
                }
            }
        }
    }
}

/// `Stable  Not Installed`, the command it would answer to, and `Install 2.1.285`.
private struct MissingRow: View {
    let agent: AgentCLI
    let source: AgentSource
    let available: String?
    let job: AgentJob?
    let busy: Bool
    let install: (() -> Void)?

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            LookChoice(on: false, multi: false, size: 12).foregroundStyle(Look.faint).opacity(0.45)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(source.title)
                    Text("Not Installed")
                }
                .foregroundStyle(.secondary)
                Text(source == .beta ? agent.betaCommand ?? "" : agent.command).font(.caption.monospaced()).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 12)
            if let job {
                JobProgress(job: job)
            } else if let install {
                Button(available.map { "Install \($0)" } ?? "Install", action: install).controlSize(.small).disabled(busy).fixedSize()
            }
        }
        .jobFooter(active: job != nil && job?.failed == false,
                   fraction: job.flatMap { AgentText.effectiveFraction(phase: $0.phase, fraction: $0.fraction) },
                   error: job?.error)
        .padding(.vertical, 2)
    }
}

/// A job on its row: live stage text + `Cancel` while active (full-width linear progress bar sits beneath the row);
/// or `Show Log` + `OK` once stopped on failure.
private struct JobProgress: View {
    @Environment(AppModel.self) private var model
    @Environment(\.agentsAct) private var act
    let job: AgentJob

    var body: some View {
        if job.failed {
            HStack(spacing: 8) {
                // The log is a file on the Mac the job ran on.
                if act.local { Button("Show Log") { NSWorkspace.shared.open(model.agentLogFile(job.agent)) }.controlSize(.small).fixedSize() }
                Button("OK") { act.run(AgentsAction(.dismiss, agent: job.agent)) }.controlSize(.small).fixedSize()
            }
        } else {
            HStack(spacing: 8) {
                Text(AgentText.status(phase: job.phase, detail: job.detail, fraction: job.fraction))
                    .mono(12)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Button("Cancel") { act.run(AgentsAction(.cancel, agent: job.agent)) }
                    .controlSize(.small)
                    .disabled(!job.cancellable)
                    .fixedSize()
            }
        }
    }
}

/// `Old Versions  2.1.288 · 2.1.289`: what the vendor's own install keeps beside the current one, and `Clean Up…`.
private struct LeftoversRow: View {
    let leftovers: AgentLeftovers
    let job: AgentJob?
    let busy: Bool
    let clean: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            LookChoice(on: false, multi: false, size: 12).hidden()
            Text("Old Versions").foregroundStyle(.secondary)
            Text(leftovers.versions.joined(separator: " · ")).mono(12).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 12)
            if let job {
                JobProgress(job: job)
            } else {
                if let bytes = leftovers.bytes {
                    Text(AgentText.size(bytes)).mono(12).foregroundStyle(.secondary).frame(minWidth: 58, alignment: .trailing)
                }
                Button("Clean Up…", action: clean).controlSize(.small).disabled(busy).fixedSize()
            }
        }
        .jobFooter(active: job != nil && job?.failed == false,
                   fraction: job.flatMap { AgentText.effectiveFraction(phase: $0.phase, fraction: $0.fraction) },
                   error: job?.error)
        .padding(.vertical, 2)
    }
}

/// `Install Version…`: one version by its number, into the store as a pinned version — for AgentSwitch to run, not on
/// the command line, never updated (agents-v0 §2).
struct PinSheet: View {
    @Environment(\.dismiss) private var dismiss
    let agent: AgentCLI
    let install: (String) -> Void
    @State private var version = ""

    var body: some View {
        let text = version.trimmingCharacters(in: .whitespaces)
        let valid = AgentVersion.isWellFormed(text)
        VStack(alignment: .leading, spacing: 14) {
            Text("Install Version").font(.headline)
            Text("Installs one version of \(agent.title) for AgentSwitch only. It is not on the command line and is never updated").font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Version", text: $version, prompt: Text(example))
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .onSubmit { if valid { submit(text) } }
            if !text.isEmpty && !valid {
                Text("A version looks like \(example)").font(.caption).foregroundStyle(Color.waiting)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Install") { submit(text) }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private var example: String {
        switch agent {
        case .claude: return "2.1.285"
        case .codex: return "0.160.1"
        case .opencode: return "2.0.24"
        case .pi: return "1.0.4"
        }
    }

    private func submit(_ text: String) {
        install(text)
        dismiss()
    }
}

/// The page's buttons, for the rows under it: done on this Mac, or asked of the node whose installs are shown.
struct AgentsAct: @unchecked Sendable {
    var local = true
    var run: (AgentsAction) -> Void = { _ in }
}
private struct AgentsActKey: EnvironmentKey { static let defaultValue = AgentsAct() }
extension EnvironmentValues {
    var agentsAct: AgentsAct {
        get { self[AgentsActKey.self] }
        set { self[AgentsActKey.self] = newValue }
    }
}

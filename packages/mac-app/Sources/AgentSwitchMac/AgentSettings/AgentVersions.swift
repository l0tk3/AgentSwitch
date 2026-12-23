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
                               job: job?.row == install.key ? job : nil, busy: busy,
                               use: { act.run(AgentsAction(.use, agent: agent, key: install.key)) },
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
                .jobError(job.error)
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

/// Grok's or Antigravity's version (docs/agents-v0.md §13): `Stable 1.0.92` over `grok · ~/.grok/bin`, and on the right
/// what its own updater can do — `Update → 1.0.93` when Grok says there is one, `Update` for Antigravity (it does not
/// say), `Up to Date` when there is not; `Not Installed` with no button.
struct AgentExtraSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.agentsAct) private var act
    let extra: AgentExtra
    let job: AgentExtraJob?
    let update: () -> Void

    private var detail: String {
        guard let binary = extra.binary else { return extra.command }
        let folder = DisplayPath.short((binary as NSString).deletingLastPathComponent, home: model.paths.userHome.path)
        return "\(extra.command) · \(folder)"
    }

    var body: some View {
        Section {
            HStack(alignment: .center, spacing: 10) {
                LookChoice(on: false, multi: false, size: 12).foregroundStyle(Look.faint).opacity(0.45)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("Stable")
                        Text(extra.version ?? (extra.installed ? "…" : "Not Installed")).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Text(detail).font(.caption.monospaced()).foregroundStyle(extra.installed ? .secondary : .tertiary)
                        .lineLimit(1).truncationMode(.middle).help(extra.binary ?? extra.command)
                    if let problem = extra.problem { SaidText(problem).font(.caption).foregroundStyle(Color.waiting) }
                }
                Spacer(minLength: 12)
                if let job {
                    ExtraJobProgress(job: job)
                } else if extra.installed {
                    if let newer = extra.newer {
                        Button("Update → \(newer)", action: update).controlSize(.small)
                    } else if extra.canCheck {
                        HStack(spacing: 5) {
                            StatusDot(level: .ok)
                            Text("Up to Date").mono(12).foregroundStyle(.secondary)
                        }
                    } else {
                        Button("Update", action: update).controlSize(.small)
                    }
                }
            }
            .jobError(job?.error)
            .padding(.vertical, 2)
        } header: {
            SectionLabel("Version")
        }
    }
}

private extension View {
    /// Why the row's job stopped, on a line of its own under it, as wide as the row: beside the buttons it had room for
    /// a few words.
    func jobError(_ error: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            self
            if let error { SaidText(error).font(.caption).foregroundStyle(Color.failed).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
        }
    }
}

/// Their updater on its row: what it is doing, or why it stopped, with the log of what it did.
private struct ExtraJobProgress: View {
    @Environment(AppModel.self) private var model
    @Environment(\.agentsAct) private var act
    let job: AgentExtraJob

    var body: some View {
        if job.failed {
            HStack(spacing: 8) {
                if act.local { Button("Show Log") { NSWorkspace.shared.open(model.agentExtraLogFile(job.id)) }.controlSize(.small) }
                Button("OK") { act.run(AgentsAction(.dismiss, extra: job.id)) }.controlSize(.small)
            }
        } else {
            HStack(spacing: 8) {
                Text(AgentText.phase(job.phase)).mono(12).foregroundStyle(.secondary)
                ProgressView().controlSize(.small)
            }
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
    let job: AgentJob?
    /// Another job runs for this agent: the buttons wait.
    let busy: Bool
    let use: () -> Void
    let update: (() -> Void)?
    let delete: (() -> Void)?

    var body: some View {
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
            }
            Spacer(minLength: 12)
            if let job {
                JobProgress(job: job)
            } else {
                // An update's button is as long as its version: the size gives way to it.
                if let bytes = install.bytes, newer == nil {
                    Text(AgentText.size(bytes)).mono(12).foregroundStyle(.secondary).frame(minWidth: 58, alignment: .trailing)
                }
                if let newer {
                    if let update {
                        Button("Update → \(newer)", action: update).controlSize(.small).disabled(busy)
                    } else {
                        HStack(spacing: 5) {
                            StatusDot(level: .warning)
                            Text("\(newer) Available").mono(12).foregroundStyle(.secondary)
                        }
                        .help("\(newer) is available")
                    }
                }
                if let delete {
                    SettingsDeleteButton("Delete…", action: delete).controlSize(.small).disabled(busy)
                }
            }
        }
        .jobError(job?.error)
        .padding(.vertical, 2)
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
                Button(available.map { "Install \($0)" } ?? "Install", action: install).controlSize(.small).disabled(busy)
            }
        }
        .jobError(job?.error)
        .padding(.vertical, 2)
    }
}

/// A job on its row: what it is doing and how far, `Cancel` while it can be called off; or why it stopped, with the
/// log of what it did.
private struct JobProgress: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var profileNodeID
    private var profileClient: DaemonClient { model.client(on: profileNodeID) }
    @Environment(\.agentsAct) private var act
    let job: AgentJob

    var body: some View {
        if job.failed {
            HStack(spacing: 8) {
                // The log is a file on the Mac the job ran on.
                if act.local { Button("Show Log") { NSWorkspace.shared.open(model.agentLogFile(job.agent)) }.controlSize(.small) }
                Button("OK") { act.run(AgentsAction(.dismiss, agent: job.agent)) }.controlSize(.small)
            }
        } else {
            HStack(spacing: 8) {
                Text(AgentText.phase(job.phase)).mono(12).foregroundStyle(.secondary)
                if let fraction = AgentText.fraction(job.phase) {
                    ProgressView(value: fraction).progressViewStyle(.linear).frame(width: 90)
                } else {
                    ProgressView().controlSize(.small)
                }
                Button("Cancel") { act.run(AgentsAction(.cancel, agent: job.agent)) }.controlSize(.small).disabled(!job.cancellable)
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
                Button("Clean Up…", action: clean).controlSize(.small).disabled(busy)
            }
        }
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

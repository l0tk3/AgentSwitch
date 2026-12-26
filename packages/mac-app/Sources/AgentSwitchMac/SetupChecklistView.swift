import AgentSwitchMacCore
import AppKit
import SwiftUI

/// 环境 › 设置清单 (docs/control-v0.md §6): each missing piece with the one action that fixes it; what is done folds into
/// one line, so a finished setup takes a single row.
struct SetupChecklistSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let items = model.setupItems
        let failed = items.filter { $0.state == .failed }
        let working = items.filter { $0.state == .working }
        let todo = items.filter { $0.state == .todo }
        let checking = items.filter { $0.state == .checking }
        let done = items.filter { $0.state == .done }
        let unmet = failed.count + todo.count
        Section {
            ForEach(failed + working + todo) { SetupItemRow(item: $0) }
            if !checking.isEmpty {
                SetupSummaryRow(level: .busy, label: "Checking", names: checking.map(\.title))
            }
            if !done.isEmpty {
                SetupSummaryRow(level: .ok, label: unmet == 0 && working.isEmpty && checking.isEmpty ? "All Set" : "Done", names: done.map(\.title))
            }
        } header: {
            HStack {
                SectionLabel("Setup")
                Spacer()
                if unmet > 0 { Text("\(unmet) Left").font(.callout).foregroundStyle(.secondary) }
            }
        }
    }
}

/// `■ Done   Claude Code, Codex, iPhone`
private struct SetupSummaryRow: View {
    let level: StatusLevel
    let label: String
    let names: [String]

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StatusDot(level: level).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            Text(label)
            Spacer(minLength: 12)
            Text(names.joined(separator: ", ")).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 2)
    }
}

/// One checklist row: status dot + title on the left, live stage/status and action buttons on the right, with a
/// full-width `AgentProgressBar` underneath while installing or a `Color.failed` `SaidText` error when failed (`#5855`).
struct SetupItemRow: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigation.self) private var navigation
    let item: SetupItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                StatusDot(level: level)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).lineLimit(1)
                    if let detail = item.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 12)
                trailingControls
            }
            if item.state == .working, let progress = item.progress {
                AgentProgressBar(fraction: progress.fraction, height: 5)
                    .padding(.top, 2)
            }
            if item.state == .failed, let error = item.error {
                SaidText(error)
                    .font(.caption)
                    .foregroundStyle(Color.failed)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var trailingControls: some View {
        switch item.state {
        case .working:
            HStack(spacing: 8) {
                Text(item.status)
                    .mono(12)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let progress = item.progress {
                    Button("Cancel") { model.cancelAgentJob(progress.harness.agent) }
                        .controlSize(.small)
                        .disabled(!progress.cancellable)
                        .fixedSize()
                }
            }
        case .failed:
            HStack(spacing: 8) {
                Text(item.status)
                    .mono(12)
                    .foregroundStyle(Color.failed)
                    .lineLimit(1)
                    .fixedSize()
                if let harness = item.failedHarness {
                    Button("Show Log") { NSWorkspace.shared.open(model.agentLogFile(harness.agent)) }
                        .controlSize(.small)
                        .fixedSize()
                }
                if let action = item.action {
                    Button("Retry") { perform(action) }
                        .controlSize(.small)
                        .fixedSize()
                }
            }
        case .done, .todo, .checking:
            HStack(spacing: 8) {
                Text(item.status)
                    .mono(12)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let action = item.action {
                    Button(action.title) { perform(action) }
                        .controlSize(.small)
                        .fixedSize()
                }
            }
        }
    }

    private var level: StatusLevel {
        switch item.state {
        case .done: return .ok
        case .todo: return .warning
        case .checking, .working: return .busy
        case .failed: return .error
        }
    }

    private func perform(_ action: SetupAction) {
        switch action {
        case .login(let harness):
            model.login(harness)
        case .installAgent(let harness):
            // Install in place without hijacking the Settings tab behind the wizard or checklist (#5855).
            model.installAgent(harness.agent, .stable, version: model.agentReleases?.channels(harness.agent)?.stable,
                               row: AgentRow.missing(.stable, available: nil).id)
        case .showAgents:
            navigation.select(.agents)
        case .pair:
            navigation.tab = .pairing
        case .openTailscale:
            openTailscale()
        case .installTailscale:
            if let url = URL(string: "https://tailscale.com/download/mac") { NSWorkspace.shared.open(url) }
        case .chooseWorkDir:
            model.chooseWorkDir()
        }
    }

    /// The app the CLI belongs to (`…/Tailscale.app/Contents/MacOS/Tailscale`), else the download page.
    private func openTailscale() {
        if let app = SetupChecklist.tailscaleApp(binary: model.tailscale?.binary) {
            NSWorkspace.shared.open(URL(fileURLWithPath: app))
        } else if let url = URL(string: "https://tailscale.com/download/mac") {
            NSWorkspace.shared.open(url)
        }
    }
}

extension AppModel {
    /// Choose…: a folder from the open panel, checked and saved by the daemon.
    func chooseWorkDir() {
        guard let url = FolderPanel.choose(message: "Tasks without a folder will create subfolders here.", startingAt: control.workDir.settings?.path) else { return }
        Task { await control.setWorkDir(url.path, client) }
    }
}

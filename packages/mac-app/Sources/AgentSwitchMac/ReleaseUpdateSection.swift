import AgentSwitchMacCore
import SwiftUI

/// Settings › General › App Updates (user #638: 在设置里加上安装更新的功能): a newer local build waiting in `build/next`,
/// installed as the menu bar does; and the newest GitHub release, checked, downloaded and verified by this Mac's
/// service (the flow a remote node's update sheet uses), installed only after the user confirms. The release's state is
/// the app's (`ReleaseUpdates`), as the window's strip and the menu show it; the toggle turns the looking every six
/// hours on and off (lead #3512, user #3522: `Don't Remind Me` turns it off).
struct ReleaseUpdateSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @State private var confirm = false
    @State private var showingChangelog = false

    private var releases: ReleaseUpdates { model.releases }
    private var state: NodeReleaseUpdate? { releases.state }
    private var busy: Bool { releases.busy }
    private var problem: String? { releases.problem }
    private var checkedAt: Date? { releases.checkedAt }

    private var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? model.runtimeVersions["daemon"] ?? "Unknown"
    }

    private var downloading: Bool { state?.phase == "downloading" }
    private var installing: Bool { state?.phase == "installing" || model.updating }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 10) {
                        versionTitle.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 12)
                        actionControls
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        versionTitle
                        HStack(spacing: 10) {
                            Spacer(minLength: 0)
                            actionControls
                        }
                    }
                }
                if let subtitle {
                    Text(subtitle.text)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(subtitle.bad ? Color.red : Color.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.vertical, 2)
            if downloading {
                ReleaseProgressBar(progress: state?.progress, height: 5)
                    .padding(.vertical, 2)
            }
            if let built = model.stagedUpdate {
                LabeledContent("New Build") {
                    HStack(spacing: 8) {
                        Text(TimeText.build(built)).foregroundStyle(.secondary)
                        Button("Install…") { model.askToInstallUpdate(built) }.disabled(installing)
                    }
                }
            }
            Toggle("Check for Updates Automatically", isOn: Binding(get: { releases.autoCheck }, set: { releases.autoCheck = $0 }))
        } header: {
            SectionLabel("App Updates")
        }
        .confirmationDialog("Install AgentSwitch \(state?.staged ?? "")?", isPresented: $confirm) {
            Button("Install & Restart") { if let staged = state?.staged { releases.install(staged) } }
        } message: {
            Text(ReleaseUpdates.confirmText)
        }
        .sheet(isPresented: $showingChangelog) {
            if let state {
                ReleaseChangelogSheet(state: state)
                    .environment(\.interfaceLook, look)
            }
        }
        // Downloading, the app's model follows it every two seconds.
        .task { await releases.refresh() }
    }

    private var versionTitle: some View {
        Text("AgentSwitch \(current)").lineLimit(1)
    }

    @ViewBuilder
    private var actionControls: some View {
        HStack(spacing: 8) {
            if state?.hasChangelog == true {
                ReleaseChangelogButton { showingChangelog = true }.fixedSize()
            } else {
                PixelSettingsLink(title: "View Releases…", destination: ReleaseCheck.releasesURL).fixedSize()
            }
            if state?.phase == "ready", let staged = state?.staged {
                if look.isClassic {
                    Button("Install \(staged)…") { confirm = true }.disabled(busy || installing).fixedSize()
                } else {
                    Button("Install \(staged)…") { confirm = true }
                        .buttonStyle(PixelSettingsButtonStyle(prominent: true))
                        .disabled(busy || installing)
                        .fixedSize()
                }
            } else if let version = state?.available, state?.supported == true, !["ready", "installing"].contains(state?.phase ?? "") {
                Button(downloading ? "Downloading…" : "Download") { releases.prepare(version) }
                    .disabled(busy || downloading || installing)
                    .fixedSize()
            }
            Button(busy && state?.phase != "ready" ? "Checking…" : "Check for Updates") { releases.check() }
                .disabled(busy || downloading || installing)
                .fixedSize()
        }
    }

    /// Merged single subtitle line under `AgentSwitch <version>`: status/error + check timestamp (#5206).
    private var subtitle: (text: String, bad: Bool)? {
        if let line {
            if !line.bad, !downloading, !installing, let checkedAt {
                return ("\(line.text) · Checked \(checkedAt.formatted(date: .abbreviated, time: .shortened))", false)
            }
            return line
        }
        if let checkedAt, problem == nil {
            return ("Checked \(checkedAt.formatted(date: .abbreviated, time: .shortened))", false)
        }
        return nil
    }

    /// One line under the buttons: what the service is doing, what it found, or what went wrong.
    private var line: (text: String, bad: Bool)? {
        if let problem { return (problem, true) }
        guard let state else { return nil }
        if let error = state.error { return (error, true) }
        if state.phase == "checked", !state.supported, let reason = state.reason { return (reason, true) }
        switch state.phase {
        case "downloading":
            if let progress = state.progress { return (ReleaseOffer.englishProgressSummary(progress), false) }
            return ("Downloading and verifying update…", false)
        case "ready": return ("Update \(state.staged ?? "") verified and ready to install", false)
        case "installing": return ("Installing update, AgentSwitch will restart shortly…", false)
        case "checked": return (state.available.map { "Version \($0) available" } ?? "Up to Date", false)
        default: break
        }
        if let last = state.last, !last.ok { return (last.reverted ? "Last update to \(last.version) failed and was reverted" : "Last update to \(last.version) failed", true) }
        return nil
    }
}

/// Linear download progress bar shared by Settings › App Updates, the main window's update strip, the menu bar, and
/// the remote node update sheet (#5406). Determinate when total bytes are known; indeterminate otherwise.
struct ReleaseProgressBar: View {
    let progress: NodeReleaseUpdate.Progress?
    var height: CGFloat = 4
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if let fraction = progress?.fraction {
            let clamped = min(1, max(0, fraction))
            GeometryReader { geo in
                let radius: CGFloat = look.isClassic ? height / 2 : 0
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(Look.line.opacity(look.isClassic ? 0.65 : 0.9))
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(Color.signal)
                        .frame(width: min(geo.size.width, max(clamped > 0 ? height : 0, geo.size.width * clamped)))
                }
            }
            .frame(height: height)
            .animation(.linear(duration: 0.25), value: clamped)
            .accessibilityValue(progress?.isVerifying == true ? "Verifying" : "\(Int((clamped * 100).rounded()))%")
        } else {
            ProgressView()
                .progressViewStyle(.linear)
                .controlSize(.small)
                .tint(Color.signal)
                .frame(height: max(height, 4))
        }
    }
}

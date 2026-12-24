import AgentSwitchMacCore
import SwiftUI

/// 环境: the setup checklist (installed and signed in is on each agent's own page), the service and the network in detail, the browser's
/// engine, file access and the PATH the service gets.
struct EnvironmentView: View {
    @Environment(AppModel.self) private var model
    /// The shared browser's engine, read when the page comes up (docs/browser-v0.md §7.2 第 6 条).
    @State private var engine: BrowserEngine?

    var body: some View {
        Form {
            SetupChecklistSection()

            Section {
                StatusRow(label: "Service", line: model.daemonLine)
                StatusRow(label: "Remote", line: model.remoteLine)
                StatusRow(label: "Bonjour", line: model.bonjourLine)
                StatusRow(label: "LAN", line: model.lanAddresses.isEmpty ? StatusLine("No Private Address", .warning)
                                                                        : StatusLine(model.lanAddresses.joined(separator: ", "), .ok))
                StatusRow(label: "Tailscale", line: tailscaleLine)
            } header: {
                SectionLabel("Service & Network")
            } footer: {
                if let note = networkFooter { Footer(note) }
            }

            Section {
                StatusRow(label: "Engine", line: BrowserEngineText.environment(engine))
            } header: {
                SectionLabel("Browser")
            }
            .task { engine = try? await model.client.browserEngine(check: false) }

            Section {
                LabeledContent("System Settings") {
                    HStack(spacing: 8) {
                        Button("Files & Folders") { openPrivacyPane("Privacy_FilesAndFolders") }
                        Button("Full Disk Access") { openPrivacyPane("Privacy_AllFiles") }
                    }
                }
                .help("Grant file access when projects live in Desktop, Documents, or Downloads")
            } header: {
                SectionLabel("File Access")
            }

            Section {
                if let lp = model.loginPath {
                    LabeledContent("Source") {
                        if lp.source == .loginShell {
                            Text("Login Shell").foregroundStyle(.secondary)
                        } else {
                            HStack(spacing: 6) {
                                StatusDot(level: .warning)
                                Text("Common Folders").foregroundStyle(.secondary)
                            }
                            .help(lp.note ?? "")
                        }
                    }
                    Text(lp.path.split(separator: ":").map { model.shortPath(String($0)) }.joined(separator: ":"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } else {
                    Text("Loading").foregroundStyle(.secondary)
                }
            } header: {
                SectionLabel("PATH")
            } footer: {
                if let note = model.loginPath?.note { Footer("Couldn’t read PATH from login shell: \(note)") }
            }
        }
        .settingsForm()
        .pixelSettingsRefresh(help: "Check Again", disabled: model.detecting) { model.detectEnvironment() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { model.detectEnvironment() } label: { Label("Check Again", systemImage: "arrow.clockwise") }
                    .help("Check Again")
                    .disabled(model.detecting)
            }
        }
    }

    private var tailscaleLine: StatusLine {
        guard let ts = model.tailscale else { return StatusLine("Checking", .busy) }
        switch ts.state {
        case .notInstalled: return StatusLine("Not Installed", .off)
        case .stopped: return StatusLine("Disconnected · \(ts.backendState ?? "Unknown")", .warning)
        case .running: return StatusLine((ts.ipv4 + [ts.dnsName].compactMap { $0 }).joined(separator: " · "), .ok)
        }
    }

    private var networkFooter: String? {
        switch model.tailscale?.state {
        case .notInstalled: return "Without Tailscale, iPhone connects on the same LAN only. Sign in to the same Tailscale account on Mac and iPhone to connect remotely."
        case .stopped: return "Open and sign in to Tailscale to connect from outside your LAN."
        default: return nil
        }
    }
}

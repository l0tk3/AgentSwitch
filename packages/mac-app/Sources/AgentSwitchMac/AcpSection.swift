import AgentSwitchMacCore
import SwiftUI

/// Settings › Agents › an agent › New Sessions Use ACP (acp-build/brief.md, 2026-11-29, user #145): its switch on the node
/// the page shows (this Mac's, or a paired node's through it). An agent whose adapter is not installed has Install
/// beside its switch, which stays off until it is.
struct AcpRow: View {
    let agent: String
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var node

    @State private var settings: AcpSettings?
    @State private var said: String?
    /// The agents a change or an install was asked for, until answered.
    @State private var asking: Set<String> = []
    /// What went wrong with an agent's last change or install.
    @State private var failed: [String: String] = [:]

    /// The design preview's: shown as it is, nothing asked.
    static var demo: AcpSettings?

    /// The agents that support ACP mode (`#8394`: includes `grok` via `grok agent stdio`).
    static let agents: Set<String> = ["claude-code", "codex", "opencode", "pi", "agy", "grok"]
    private static let title = "New Sessions Use ACP"

    var body: some View {
        Group {
            if let settings {
                // A service that does not know this agent over ACP yet.
                if let mine = settings.agents[agent] { row(agent, mine) } else { SettingsActionRow(Self.title, "Not Available on This Node") { EmptyView() } }
            } else if let said {
                SettingsActionRow(Self.title, said) { EmptyView() }
            } else {
                SettingsActionRow(Self.title) { ProgressView().controlSize(.small) }
            }
        }
        .task(id: node) { await follow() }
        .help("On: sessions opened from now on run over ACP. Terminals already open stay as they are")
    }

    private func row(_ id: String, _ agent: AcpAgent) -> some View {
        let installing = asking.contains(id) && agent.needsInstall || agent.installing == true
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title).mono12()
                if let why = failed[id] ?? agent.error { SaidText(why).font(.caption).foregroundStyle(Color.failed).fixedSize(horizontal: false, vertical: true) }
                else { Text(caption(agent)).settingsDetail() }
            }
            Spacer(minLength: 12)
            if installing {
                ProgressView().controlSize(.small)
                Text("Installing…").settingsDetail()
            } else if agent.needsInstall {
                Button("Install") { install(id) }.controlSize(.small).disabled(asking.contains(id))
            }
            Toggle(Self.title, isOn: Binding(get: { agent.on }, set: { set(id, $0) }))
                .labelsHidden().toggleStyle(.settingsSwitch).fixedSize()
                .disabled(!agent.ready || asking.contains(id))
        }
        .padding(.vertical, 1)
    }

    private func caption(_ agent: AcpAgent) -> String {
        switch agent.needs {
        case "install": return "Needs the ACP Adapter"
        case "agent": return "Agent Not Installed"
        // Its protected paths are not yet checked over ACP (review r152): not offered until they are.
        case "later": return "Not Available Yet: Protected Paths Are Not Checked over ACP"
        default: break
        }
        if let version = agent.version { return "Adapter \(version)" }
        return agent.ready ? "Built In" : "Not Available"
    }

    /// Read now, and again every moment while an install goes on.
    private func follow() async {
        let expectedNode = node
        settings = nil
        said = nil
        asking = []
        failed = [:]
        if let demo = Self.demo { settings = demo; return }
        while !Task.isCancelled, node == expectedNode {
            await load(for: expectedNode)
            guard !Task.isCancelled, node == expectedNode else { return }
            let installing = settings?.agents[agent]?.installing == true
            guard installing else { return }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func load(for expectedNode: String?) async {
        let api = model.client(on: expectedNode)
        do {
            let fresh = try await api.acpSettings()
            guard !Task.isCancelled, node == expectedNode else { return }
            settings = fresh
            said = nil
        } catch {
            guard !Task.isCancelled, node == expectedNode else { return }
            settings = nil
            said = explain(error)
        }
    }

    private func set(_ id: String, _ on: Bool) {
        let expectedNode = node
        let api = model.client(on: expectedNode)
        asking.insert(id)
        failed[id] = nil
        Task {
            defer { if node == expectedNode { asking.remove(id) } }
            do {
                let fresh = try await api.setAcp(agent: id, on: on)
                guard node == expectedNode else { return }
                settings = fresh
            } catch {
                guard node == expectedNode else { return }
                failed[id] = explain(error)
            }
        }
    }

    private func install(_ id: String) {
        let expectedNode = node
        let api = model.client(on: expectedNode)
        asking.insert(id)
        failed[id] = nil
        Task {
            defer { if node == expectedNode { asking.remove(id) } }
            do {
                let fresh = try await api.installAcp(agent: id)
                guard node == expectedNode else { return }
                settings = fresh
                if settings?.agents[id]?.installing == true { await follow() }
            } catch {
                guard node == expectedNode else { return }
                failed[id] = explain(error)
            }
        }
    }

    private func explain(_ error: Error) -> String {
        if let tooOld = AcpSettings.problem(error) { return tooOld }
        return (error as? DaemonError)?.reason ?? error.localizedDescription
    }
}

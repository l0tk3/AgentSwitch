import AgentSwitchMacCore
import SwiftUI

/// 设置 › Agents › New Sessions Use ACP (acp-build/brief.md, 2026-11-29, user #145): a switch per agent, of the node
/// the page shows (this Mac's, or a paired node's through it). An agent whose adapter is not installed has Install
/// beside its switch, which stays off until it is.
struct AcpSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var node
    private var client: DaemonClient { model.client(on: node) }

    @State private var settings: AcpSettings?
    @State private var said: String?
    /// The agents a change or an install was asked for, until answered.
    @State private var asking: Set<String> = []
    /// What went wrong with an agent's last change or install.
    @State private var failed: [String: String] = [:]

    /// The design preview's: shown as it is, nothing asked.
    static var demo: AcpSettings?

    private static let order = ["claude-code", "codex", "opencode", "pi", "agy"]
    private static let titles = Dictionary(uniqueKeysWithValues: ProfileAgent.shown.map { ($0.id, $0.title) })

    var body: some View {
        Section {
            if let said { Text(said).foregroundStyle(.secondary) }
            if let settings {
                ForEach(settings.ordered(Self.order), id: \.id) { row($0.id, $0.agent) }
            } else if said == nil {
                ProgressView().controlSize(.small)
            }
        } header: {
            SectionLabel("New Sessions Use ACP")
        } footer: {
            Footer("打开后，这个 agent 之后新开的会话改用 ACP 运行；已经打开的终端不受影响。")
        }
        .task { await follow() }
    }

    private func row(_ id: String, _ agent: AcpAgent) -> some View {
        let installing = asking.contains(id) && agent.needsInstall || agent.installing == true
        return LabeledContent {
            HStack(spacing: 8) {
                if installing {
                    ProgressView().controlSize(.small)
                    Text("Installing…").foregroundStyle(.secondary)
                } else if agent.needsInstall {
                    Button("Install") { install(id) }.controlSize(.small).disabled(asking.contains(id))
                }
                Toggle("New Sessions Use ACP", isOn: Binding(get: { agent.on }, set: { set(id, $0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .disabled(!agent.ready || asking.contains(id))
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.titles[id] ?? id)
                if let why = failed[id] ?? agent.error {
                    Text(why).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(caption(agent)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func caption(_ agent: AcpAgent) -> String {
        switch agent.needs {
        case "install": return "需要先安装 ACP 适配程序。"
        case "agent": return "这台机器上没有装这个 agent。"
        // Its protected paths are not yet checked over ACP (review r152): not offered until they are.
        case "later": return "还不能用：经 ACP 时的禁区检查还没接上。"
        default: break
        }
        if let version = agent.version { return "Adapter \(version)" }
        return agent.ready ? "Built In" : "暂时不能用 ACP。"
    }

    /// Read now, and again every moment while an install goes on.
    private func follow() async {
        if let demo = Self.demo { settings = demo; return }
        while !Task.isCancelled {
            await load()
            let installing = settings?.agents.values.contains { $0.installing == true } ?? false
            guard installing else { return }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func load() async {
        do { settings = try await client.acpSettings(); said = nil }
        catch { settings = nil; said = explain(error) }
    }

    private func set(_ id: String, _ on: Bool) {
        asking.insert(id)
        failed[id] = nil
        Task {
            defer { asking.remove(id) }
            do { settings = try await client.setAcp(agent: id, on: on) }
            catch { failed[id] = explain(error) }
        }
    }

    private func install(_ id: String) {
        asking.insert(id)
        failed[id] = nil
        Task {
            defer { asking.remove(id) }
            do {
                settings = try await client.installAcp(agent: id)
                if settings?.agents[id]?.installing == true { await follow() }
            } catch { failed[id] = explain(error) }
        }
    }

    private func explain(_ error: Error) -> String {
        if let tooOld = AcpSettings.problem(error) { return tooOld }
        return (error as? DaemonError)?.reason ?? error.localizedDescription
    }
}

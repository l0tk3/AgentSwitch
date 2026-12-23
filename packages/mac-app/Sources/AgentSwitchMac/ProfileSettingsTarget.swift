import AgentSwitchMacCore
import SwiftUI

private struct ProfileNodeKey: EnvironmentKey { static let defaultValue: String? = nil }
extension EnvironmentValues {
    var profileNodeID: String? {
        get { self[ProfileNodeKey.self] }
        set { self[ProfileNodeKey.self] = newValue }
    }
}

/// 设置 › Redaction with the node whose replacement it is (2026-11-28, user #89-#91): this Mac's, or a paired node's
/// — its switches and its words; its logs stay on it.
struct RedactionSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @State private var node: String
    /// `node`: the one shown first (the design preview's); empty: this Mac.
    init(node: String = "") { _node = State(initialValue: node) }
    var body: some View {
        VStack(spacing: 0) {
            if !model.nodes.nodes.isEmpty {
                HStack(spacing: 10) {
                    if look.isClassic {
                        Picker("Node", selection: $node) {
                            Text("This Mac").tag("")
                            ForEach(model.nodes.nodes) { peer in
                                Text(peer.name + (peer.state == .online ? "" : " · Offline")).tag(peer.id)
                            }
                        }
                        .fixedSize()
                    } else {
                        Text("Node").font(.system(size: 12, design: .monospaced)).foregroundStyle(Look.ink2)
                        PixelDropdownMenu(
                            options: [("This Mac", "")] + model.nodes.nodes.map { ($0.name + ($0.state == .online ? "" : " · Offline"), $0.id) },
                            selection: $node,
                            minWidth: 180
                        )
                    }
                    Spacer()
                }
                .padding(.horizontal, look.isClassic ? 16 : 24)
                .padding(.vertical, look.isClassic ? 16 : 12)
                .background(look.isClassic ? Color.clear : Look.ground)
                if !look.isClassic { HairRule(color: Look.line) }
                if !node.isEmpty {
                    Text("正在设置所选节点的替换：开关和替换词都是那个节点的，日志留在那个节点上，这里不显示")
                        .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                }
            }
            RedactionView(node: node.isEmpty ? nil : node)
                .id(node)
        }
        .task { await model.nodes.refresh(model) }
    }
}

extension AppModel {
    /// Sealed by the node that keeps it, under its own vault key (2026-11-25, user #369: secret-gate 弃用); the
    /// gate's keypair is no part of it.
    func sealProfile(_ request: GateSealRequest, on node: String?) async throws -> String {
        if let problem = request.problem { throw CommandError(problem) }
        return try await client(on: node).vaultSeal(request.value)
    }
}


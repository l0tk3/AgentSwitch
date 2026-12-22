import AgentSwitchMacCore
import SwiftUI

/// Settings › Agents › Claude Code in Bypass (user #4673, lead #4681): of the node the page shows, read by the page.
/// Nothing until it is read, nor of a service from before it.
struct BypassAllowSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var node
    let holder: BypassAllowHolder

    /// The design preview's: shown as it is, nothing asked.
    static var demo: Bool?

    var body: some View {
        if holder.on != nil || holder.problem != nil {
            Section {
                if let on = holder.on {
                    Toggle(BypassAllow.title, isOn: Binding(get: { holder.setting ?? on }, set: { want in
                        // The node's client as it is clicked.
                        let client = model.client(on: node)
                        Task { await holder.set(want, client) }
                    }))
                    .disabled(holder.setting != nil)
                    Text(BypassAllow.says)
                        .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let problem = holder.problem {
                    Text(problem).font(.system(size: 11.5)).foregroundStyle(Color.failed).fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                SectionLabel("Claude Code in Bypass")
            }
        }
    }
}

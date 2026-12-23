import AgentSwitchMacCore
import SwiftUI

/// Settings › Agents › Claude Code › Options, in Bypass (user #4673, lead #4681): of the node the page shows, read by the page.
/// Nothing until it is read, nor of a service from before it.
struct BypassAllowRows: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var node

    /// The design preview's: shown as it is, nothing asked.
    static var demo: Bool?

    var body: some View {
        let state = model.bypassAllow.state(node ?? "")
        if state.on != nil || state.problem != nil {
                if let on = state.on {
                    // The node's client as it is clicked.
                    Toggle(BypassAllow.title, isOn: Binding(get: { state.setting ?? on }, set: { model.bypassAllow.set($0, on: node ?? "", model.client(on: node)) }))
                        .disabled(state.setting != nil)
                    Text(BypassAllow.says)
                        .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let problem = state.problem {
                    SaidText(problem).font(.system(size: 11.5)).foregroundStyle(Color.failed).fixedSize(horizontal: false, vertical: true)
                }
        }
    }
}

/// The switch read again whenever the window is seen again: it may have been changed from another node.
struct BypassAllowReading: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var node
    @Environment(\.onScreen) private var onScreen
    let on: Bool

    func body(content: Content) -> some View {
        content.task(id: onScreen) {
            guard on else { return }
            if let demo = BypassAllowRows.demo { model.bypassAllow.demo(demo); return }
            if onScreen { await model.bypassAllow.load(node ?? "", model.client(on: node)) }
        }
    }
}

import AgentSwitchMacCore
import SwiftUI

/// Every Camoufox build the service works with and the Playwright each goes with (camoufox-versions/brief.md, user
/// #265/#302): pick one, `Install…`, said first what it downloads and changes; it is installed as the box's own update
/// is — fetched, checked against the published digest, checked itself, switched to, or left as it was.
struct EngineVersionsSheet: View {
    @Bindable var model: BrowserIdentityModel
    @State private var selected: BrowserEngineVersions.Row.ID?
    @State private var confirming: BrowserEngineVersions.Row?
    @Environment(\.dismiss) private var dismiss

    init(model: BrowserIdentityModel, initial: BrowserEngineVersions.Row.ID? = nil) {
        self.model = model
        _selected = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Camoufox Versions").font(.system(size: 15, weight: .semibold)).foregroundStyle(Look.ink)
                Spacer()
                if let versions = model.versions {
                    Text("Playwright \(BrowserEngineText.short(versions.playwright))\(versions.bundled ? " (bundled)" : "")").mono(11.5).foregroundStyle(Look.ink2)
                }
            }
            table
                .frame(minHeight: 220)
            if let problem = model.versionsProblem ?? model.versions?.problem {
                Text(problem).font(.system(size: 12)).foregroundStyle(Color.waiting).fixedSize(horizontal: false, vertical: true)
            }
            if let row = chosen, let why = BrowserEngineVersionsText.refusal(row) {
                Text(why).font(.system(size: 12)).foregroundStyle(Look.ink2)
            } else {
                Text("只列出 beta.39 及以后的构建。需要另一版 Playwright 的会一起安装；两者装好后自检，不通过就保持原样。")
                    .font(.system(size: 12)).foregroundStyle(Look.ink2).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button { Task { await model.loadVersions() } } label: { BracketLabel(word: "Refresh") }
                    .buttonStyle(BracketButtonStyle())
                    .disabled(model.loadingVersions)
                if model.loadingVersions { BrailleSpinner() }
                Spacer()
                Button { dismiss() } label: { BracketLabel(word: "Close") }
                    .buttonStyle(BracketButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button { confirming = chosen } label: { BracketLabel(word: "Install…") }
                    .buttonStyle(BracketButtonStyle(role: .primary))
                    .disabled(chosen?.installable != true || model.updating || model.working != nil)
            }
        }
        .padding(16)
        .frame(width: 720, height: 440)
        .background(Look.panel)
        .task { if model.versions == nil { await model.loadVersions() } }
        .alert(confirming.map(BrowserEngineVersionsText.confirmTitle) ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { row in
            Button("Install") { model.install(row) }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text(BrowserEngineVersionsText.confirm(row, bundled: model.versions?.bundled ?? true))
        }
    }

    private var chosen: BrowserEngineVersions.Row? { model.versions?.rows.first { $0.id == selected } }

    private var table: some View {
        let bundled = model.versions?.bundled ?? true
        return Table(model.versions?.rows ?? [], selection: $selected) {
            TableColumn("Version") { row in
                Text(row.version).mono(12).foregroundStyle(row.playwright == .none ? Look.ink2 : Look.ink)
            }
            .width(min: 140, ideal: 160)
            TableColumn("Firefox") { row in Text("\(row.firefox)").mono(12) }
                .width(56)
            TableColumn("Channel") { row in
                Text(BrowserEngineVersionsText.channel(row)).font(.system(size: 12)).foregroundStyle(row.prerelease ? Color.waiting : Look.ink2)
            }
            .width(60)
            TableColumn("Date") { row in Text(BrowserEngineVersionsText.date(row)).mono(12).foregroundStyle(Look.ink2) }
                .width(84)
            TableColumn("Size") { row in Text(BrowserEngineText.size(row.bytes)).mono(12).foregroundStyle(Look.ink2) }
                .width(68)
            TableColumn("Installed") { row in
                if row.installed { Image(systemName: "checkmark").foregroundStyle(Color.signal).accessibilityLabel("Installed") }
            }
            .width(60)
            TableColumn("Playwright") { row in
                Text(BrowserEngineVersionsText.playwright(row, bundled: bundled)).mono(12)
                    .foregroundStyle(row.playwright == .none ? Look.ink2 : Look.ink)
                    .help(row.playwright == .none ? (row.reason ?? "没有能驱动 Firefox \(row.firefox) 的 Playwright 正式版") : "")
            }
            .width(min: 92, ideal: 118)
        }
        .overlay {
            if model.versions == nil, model.loadingVersions { BrailleSpinner() }
        }
    }
}

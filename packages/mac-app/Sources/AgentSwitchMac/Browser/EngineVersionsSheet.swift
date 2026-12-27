import AgentSwitchMacCore
import SwiftUI

/// Restrained single-line strip shown when unused cached engine versions exist on disk (`#6027`).
struct EngineCacheStrip: View {
    let count: Int
    let bytes: Int64
    let pruning: Bool
    let disabled: Bool
    let onClean: () -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(Look.line)
                .frame(width: 1.5, height: 14)
            Text(BrowserEngineText.cacheSummary(count: count, bytes: bytes))
                .font(look.isClassic ? .system(size: 11.5) : .system(size: 11, design: .monospaced))
                .foregroundStyle(Look.ink2)
                .lineLimit(1)
            Spacer(minLength: 6)
            if pruning { BrailleSpinner() }
            Button(action: onClean) { BracketLabel(word: "Clean Old…") }
                .buttonStyle(BracketButtonStyle(size: 11.5))
                .disabled(disabled)
        }
        .padding(.vertical, 2)
    }
}

/// Every Camoufox build the service works with and the Playwright each goes with (camoufox-versions/brief.md, user
/// #265/#302, `#6027`): pick one, `Install…` (or `Switch…` when cached locally), said first what it downloads and
/// changes; supports toggling prerelease/Beta visibility and cleaning old unused engine caches safely.
struct EngineVersionsSheet: View {
    @Bindable var model: BrowserIdentityModel
    @State private var selected: BrowserEngineVersions.Row.ID?
    @State private var confirming: BrowserEngineVersions.Row?
    @State private var showInstallConfirm = false
    @State private var confirmPrune = false
    @State private var showPrerelease = false
    @State private var hoveredRow: BrowserEngineVersions.Row.ID?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var look

    init(model: BrowserIdentityModel, initial: BrowserEngineVersions.Row.ID? = nil) {
        self.model = model
        _selected = State(initialValue: initial)
    }

    private var visibleRows: [BrowserEngineVersions.Row] {
        model.versions?.visibleRows(includePrerelease: model.includePrerelease) ?? []
    }

    private var chosen: BrowserEngineVersions.Row? {
        visibleRows.first { $0.id == selected }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Text("Camoufox Versions")
                    .font(look.isClassic ? .system(size: 15, weight: .semibold) : .system(size: 13.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Look.ink)
                if let versions = model.versions {
                    Text("Playwright \(BrowserEngineText.short(versions.playwright))\(versions.bundled ? " (bundled)" : "")")
                        .mono(11.5)
                        .foregroundStyle(Look.faint)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Toggle("显示预发布 / Beta", isOn: $showPrerelease)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: Look.size(12, look)))
                    .foregroundStyle(Look.ink2)
                    .disabled(model.savingSettings || model.updating || model.working != nil)
                if model.savingSettings { BrailleSpinner() }
            }

            versionTable
                .frame(minHeight: 240, maxHeight: .infinity)

            if let engine = model.engine, engine.unusedCachedCount > 0 {
                EngineCacheStrip(
                    count: engine.unusedCachedCount,
                    bytes: engine.unusedCachedBytes,
                    pruning: model.pruningCache,
                    disabled: model.working != nil || model.pruningCache || model.updating
                ) {
                    confirmPrune = true
                }
            }

            if let problem = model.versionsProblem ?? model.versions?.problem {
                Text(problem)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.waiting)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let row = chosen, let why = BrowserEngineVersionsText.refusal(row) {
                Text(why)
                    .font(.system(size: 12))
                    .foregroundStyle(Look.ink2)
            } else {
                Text("需要另一版 Playwright 的会一起安装；已缓存版本可直接切换；两者装好后自检，不通过就保持原样")
                    .font(.system(size: 12))
                    .foregroundStyle(Look.ink2)
                    .fixedSize(horizontal: false, vertical: true)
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
                Button {
                    guard let row = chosen, row.installable else { return }
                    confirming = row
                    showInstallConfirm = true
                } label: {
                    BracketLabel(word: BrowserEngineVersionsText.actionLabel(chosen))
                }
                .buttonStyle(BracketButtonStyle(role: .primary))
                .disabled(chosen?.installable != true || model.updating || model.working != nil || model.pruningCache)
            }
        }
        .padding(16)
        .frame(width: 800, height: 470)
        .background(Look.panel)
        .onAppear { showPrerelease = model.includePrerelease }
        .onChange(of: model.includePrerelease) { _, next in
            if showPrerelease != next { showPrerelease = next }
        }
        .onChange(of: showPrerelease) { _, next in
            if next != model.includePrerelease { model.setIncludePrerelease(next) }
        }
        .onChange(of: visibleRows) { _, next in
            if let sel = selected, !next.contains(where: { $0.id == sel }) {
                selected = nil
            }
        }
        .task { if model.versions == nil { await model.loadVersions() } }
        .alert(confirming.map(BrowserEngineVersionsText.confirmTitle) ?? "", isPresented: $showInstallConfirm, presenting: confirming) { row in
            Button(BrowserEngineVersionsText.confirmAction(row)) {
                confirming = nil
                model.install(row)
            }
            Button("Cancel", role: .cancel) { confirming = nil }
        } message: { row in
            Text(BrowserEngineVersionsText.confirm(row, bundled: model.versions?.bundled ?? true))
        }
        .alert(BrowserEngineText.pruneConfirmTitle, isPresented: $confirmPrune) {
            Button("Clean", role: .destructive) { model.pruneCache() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(BrowserEngineText.pruneConfirmMessage(
                count: model.engine?.unusedCachedCount ?? 0,
                bytes: model.engine?.unusedCachedBytes ?? 0
            ))
        }
    }

    // MARK: - High-Contrast Dual-Theme Version Table

    private var versionTable: some View {
        let bundled = model.versions?.bundled ?? true
        let radius: CGFloat = look.isClassic ? Look.controlRadius : 0
        return VStack(spacing: 0) {
            tableHeader
            HairRule(color: Look.line)
            if model.versions == nil, model.loadingVersions {
                BrailleSpinner()
                    .foregroundStyle(Look.ink2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleRows.isEmpty {
                Text(model.includePrerelease ? "暂无可用版本" : "暂无正式版，可勾选「显示预发布 / Beta」查看")
                    .font(.system(size: Look.size(12, look)))
                    .foregroundStyle(Look.faint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visibleRows) { row in
                            versionRow(row, bundled: bundled)
                        }
                    }
                    .padding(.vertical, 3)
                }
                .background(ThinScrollers())
            }
        }
        .grounded(Look.ground, radius: radius)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .framed(Look.line, radius: radius)
    }

    private var tableHeader: some View {
        HStack(spacing: 10) {
            Text("Version")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Firefox")
                .frame(width: 54, alignment: .leading)
            Text("Channel")
                .frame(width: 60, alignment: .leading)
            Text("Date")
                .frame(width: 84, alignment: .leading)
            Text("Size")
                .frame(width: 68, alignment: .trailing)
            Text("Status")
                .frame(width: 72, alignment: .center)
            Text("Playwright")
                .frame(width: 168, alignment: .leading)
        }
        .mono(11, weight: .medium)
        .foregroundStyle(Look.faint)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Look.panel)
    }

    private func versionRow(_ row: BrowserEngineVersions.Row, bundled: Bool) -> some View {
        let isSelected = (selected == row.id)
        let isHovered = (hoveredRow == row.id)
        let primaryColor: Color = isSelected
            ? (look.isClassic ? Color.white : Look.ground)
            : (row.playwright == .none ? Look.ink2 : Look.ink)
        let secondaryColor: Color = isSelected
            ? (look.isClassic ? Color.white.opacity(0.85) : Look.ground.opacity(0.82))
            : Look.ink2
        let channelColor: Color = isSelected
            ? (look.isClassic ? Color.white.opacity(0.92) : Look.ground.opacity(0.9))
            : (row.prerelease ? Color.waiting : Look.ink2)
        let statusColor: Color = isSelected
            ? (look.isClassic ? Color.white : Look.ground)
            : (row.installed ? Color.signal : Look.ink2)
        let rowBg: Color = isSelected
            ? (look.isClassic ? Color.signal : Look.ink)
            : (isHovered ? Look.code.opacity(0.55) : Color.clear)
        let pwText = BrowserEngineVersionsText.playwright(row, bundled: bundled)

        return HStack(spacing: 10) {
            Text(row.version)
                .mono(12, weight: isSelected || row.installed ? .medium : .regular)
                .foregroundStyle(primaryColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text("\(row.firefox)")
                .mono(12)
                .foregroundStyle(secondaryColor)
                .frame(width: 54, alignment: .leading)

            Text(BrowserEngineVersionsText.channel(row))
                .font(.system(size: 12))
                .foregroundStyle(channelColor)
                .lineLimit(1)
                .frame(width: 60, alignment: .leading)

            Text(BrowserEngineVersionsText.date(row))
                .mono(12)
                .foregroundStyle(secondaryColor)
                .lineLimit(1)
                .frame(width: 84, alignment: .leading)

            Text(BrowserEngineText.size(row.bytes))
                .mono(12)
                .foregroundStyle(secondaryColor)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 68, alignment: .trailing)

            Group {
                if row.installed {
                    if look.isClassic {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(statusColor)
                            .accessibilityLabel("Installed")
                    } else {
                        Text("[ON]")
                            .mono(11, weight: .semibold)
                            .foregroundStyle(statusColor)
                            .accessibilityLabel("Installed")
                    }
                } else if row.cached {
                    Text(look.isClassic ? "Cached" : "CACHED")
                        .mono(11, weight: .medium)
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                } else {
                    Text("")
                }
            }
            .frame(width: 72, alignment: .center)

            Text(pwText)
                .mono(12)
                .foregroundStyle(primaryColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 168, alignment: .leading)
                .help(row.playwright == .none ? (row.reason ?? "没有能驱动 Firefox \(row.firefox) 的 Playwright 正式版") : pwText)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
                .fill(rowBg)
                .padding(.horizontal, look.isClassic ? 4 : 0)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            hoveredRow = hovering ? row.id : (hoveredRow == row.id ? nil : hoveredRow)
        }
        .onTapGesture {
            selected = row.id
        }
    }
}

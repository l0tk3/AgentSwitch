import AgentSwitchMacCore
import AppKit
import SwiftUI

/// Standalone foreground approval window for local PC Edge jobs (`GET /edge/admin/pending`).
/// Surfaces when an agent requests a local PC capability requiring explicit local owner approval,
/// without forcing the user to navigate into Settings manually.
@MainActor
final class EdgeApprovalPanelController {
    private let model: AppModel
    private let openSettings: () -> Void
    private(set) var window: NSWindow?
    var onVisibilityChange: (Bool) -> Void = { _ in }
    private var closeObserver: NSObjectProtocol?

    static let contentSize = NSSize(width: 560, height: 520)

    init(model: AppModel, openSettings: @escaping () -> Void) {
        self.model = model
        self.openSettings = openSettings
    }

    func show() {
        let panel = window ?? makeWindow()
        window = panel
        onVisibilityChange(true)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.orderOut(nil)
        onVisibilityChange(false)
    }

    static func makeWindow(
        model: AppModel,
        openSettings: @escaping () -> Void,
        closePanel: @escaping () -> Void,
        windowClass: NSWindow.Type = NSWindow.self,
        appearance: NSAppearance? = nil
    ) -> NSWindow {
        let root = EdgeApprovalPanelView(openSettings: openSettings, closePanel: closePanel)
            .environment(model)
            .followsWindow()
        let window = windowClass.init(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        let classic = InterfaceLook.current.isClassic
        window.title = "Edge Approval Request"
        window.titleVisibility = classic ? .visible : .hidden
        window.titlebarAppearsTransparent = !classic
        window.contentViewController = NSHostingController(rootView: root)
        window.setContentSize(contentSize)
        window.isReleasedWhenClosed = false
        window.level = .floating
        return window
    }

    private func makeWindow() -> NSWindow {
        let panel = Self.makeWindow(
            model: model,
            openSettings: { [weak self] in
                self?.close()
                self?.openSettings()
            },
            closePanel: { [weak self] in
                guard let self else { return }
                let ids = self.model.edgeTools.popupPending.map(\.jobId)
                self.model.edgeTools.dismissPopup(for: ids)
                self.close()
            }
        )
        panel.center()
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let ids = self.model.edgeTools.popupPending.map(\.jobId)
                self.model.edgeTools.dismissPopup(for: ids)
                self.onVisibilityChange(false)
            }
        }
        return panel
    }
}

/// Content of the standalone foreground PC approval window (Classic + Pixel).
struct EdgeApprovalPanelView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteStamp) private var paletteStamp
    let openSettings: () -> Void
    let closePanel: () -> Void

    private var store: EdgeToolsStore { model.edgeTools }

    var body: some View {
        let _ = paletteStamp
        VStack(spacing: 0) {
            header
            HairRule(color: Look.line)
            if let err = store.errorMessage {
                HStack(spacing: 8) {
                    StatusDot(level: .error)
                    Text(err)
                        .font(look.isClassic ? .caption : .system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.failed)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                HairRule(color: Look.line)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if store.popupPending.isEmpty {
                        Text("No pending local approval requests.")
                            .font(look.isClassic ? .callout : .system(size: 12, design: .monospaced))
                            .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 32)
                    } else {
                        ForEach(store.popupPending) { item in
                            EdgeApprovalCardView(
                                pending: item,
                                draft: store.draft(for: item.jobId),
                                busy: store.busyJobs.contains(item.jobId),
                                fixedNow: demoNow,
                                onDismissLater: {
                                    store.dismissPopup(for: [item.jobId])
                                    if store.shouldCloseApprovalPanel {
                                        closePanel()
                                    }
                                },
                                onAllowPrivateChanged: { store.setAllowApprovedPrivate($0, for: item.jobId) },
                                onGrantTtlChanged: { store.setSelectedGrantTtl($0, for: item.jobId) }
                            ) { approve, ttl, allowPrivate in
                                Task {
                                    await store.submitDecision(
                                        for: item,
                                        approve: approve,
                                        grantTtlSec: ttl,
                                        allowApprovedPrivate: allowPrivate,
                                        client: model.client
                                    )
                                    if store.shouldCloseApprovalPanel {
                                        closePanel()
                                    }
                                }
                            }
                            .id(item.jobId)
                        }
                    }
                }
                .padding(16)
            }
            HairRule(color: Look.line)
            footer
        }
        .background(Look.ground)
        .frame(minWidth: 500, minHeight: 380)
        .onChange(of: store.popupPending.isEmpty) { _, empty in
            if empty, !store.isDemo { closePanel() }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            LookGlyph(icon: .sparkle, symbol: "cpu", size: 13)
                .foregroundStyle(look.isClassic ? Color.accentColor : Color.signal)
            Text("Local PC Edge Approval")
                .font(look.isClassic ? .headline : .system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(look.isClassic ? .primary : Look.ink)
            Spacer(minLength: 8)
            Text("\(store.popupPending.count) pending")
                .font(look.isClassic ? .caption.monospacedDigit() : .system(size: 11, design: .monospaced))
                .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(look.isClassic ? Look.panel : Look.deck)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if look.isClassic {
                Button("Open Edge Tools Settings…", action: openSettings)
                    .buttonStyle(.borderless)
                Spacer()
                Button("Close", action: closePanel)
            } else {
                Button("Edge Tools Settings", action: openSettings)
                    .buttonStyle(PixelSettingsButtonStyle())
                Spacer()
                Button("Close", action: closePanel)
                    .buttonStyle(PixelSettingsButtonStyle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(look.isClassic ? Look.panel : Look.deck)
    }

    private var demoNow: Date? {
        #if DEBUG
        return store.demoNow
        #else
        return nil
        #endif
    }
}

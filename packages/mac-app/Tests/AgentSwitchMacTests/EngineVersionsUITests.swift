import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

private actor MockBrowserIdentityService: BrowserIdentityService {
    var engine: BrowserEngine
    var versions: BrowserEngineVersions
    var rejectSettings = false
    private(set) var calls: [String] = []

    init(engine: BrowserEngine, versions: BrowserEngineVersions) {
        self.engine = engine
        self.versions = versions
    }

    func browserIdentity() async throws -> BrowserIdentity {
        BrowserIdentity(fingerprint: .init(system: "macOS", browser: "Firefox 156", cores: 8), proxy: nil)
    }
    func newFingerprint() async throws -> BrowserIdentity { try await browserIdentity() }
    func importFingerprint(json: Data) async throws -> BrowserIdentity { try await browserIdentity() }
    func setProxy(_ proxy: BrowserProxyRequest?) async throws -> BrowserIdentity { try await browserIdentity() }
    func browserEngine(check: Bool) async throws -> BrowserEngine {
        calls.append("engine(check:\(check))")
        return engine
    }
    func updateEngine(camoufox: String) async throws {
        calls.append("update(\(camoufox))")
    }
    func engineVersions() async throws -> BrowserEngineVersions {
        calls.append("versions")
        return versions
    }
    func installEngine(camoufox: String, playwright: String?) async throws {
        calls.append("install(\(camoufox),pw:\(playwright ?? "nil"))")
    }
    func setEngineSettings(includePrerelease: Bool) async throws {
        calls.append("settings(\(includePrerelease))")
        if rejectSettings { throw DaemonError.notSupported("old daemon") }
        engine = BrowserEngine(
            camoufox: engine.camoufox,
            ready: engine.ready,
            playwright: engine.playwright,
            bundled: engine.bundled,
            update: engine.update,
            available: engine.available,
            availablePlaywright: engine.availablePlaywright,
            problem: engine.problem,
            settings: .init(includePrerelease: includePrerelease),
            cached: engine.cached
        )
        versions = BrowserEngineVersions(rows: versions.rows, playwright: versions.playwright, bundled: versions.bundled, problem: versions.problem, includePrerelease: includePrerelease)
    }
    func pruneEngineCache() async throws {
        calls.append("prune")
        engine = BrowserEngine(
            camoufox: engine.camoufox,
            ready: engine.ready,
            playwright: engine.playwright,
            bundled: engine.bundled,
            update: engine.update,
            available: engine.available,
            availablePlaywright: engine.availablePlaywright,
            problem: engine.problem,
            settings: engine.settings,
            cached: .init(unusedCount: 0, unusedBytes: 0)
        )
        versions = BrowserEngineVersions(
            rows: versions.rows.map {
                BrowserEngineVersions.Row(
                    version: $0.version, firefox: $0.firefox, prerelease: $0.prerelease, publishedAt: $0.publishedAt,
                    bytes: $0.bytes, installed: $0.installed, cached: false, playwright: $0.playwright,
                    playwrightBytes: $0.playwrightBytes, reason: $0.reason
                )
            },
            playwright: versions.playwright,
            bundled: versions.bundled,
            problem: versions.problem,
            includePrerelease: versions.includePrerelease
        )
    }
    func cancelEngineUpdate() async throws {}
    func switchEngineNow() async throws {}
    func restartBrowser() async throws -> BrowserIdentity { try await browserIdentity() }
}

@MainActor
final class EngineVersionsUITests: XCTestCase {
    func testUpdateEngineSendsPairedPlaywrightAndSettingsAndPruneRefreshState() async throws {
        let initialEngine = BrowserEngine(
            camoufox: "156.0.1-beta.39",
            ready: true,
            playwright: "1.64.0",
            bundled: true,
            available: .init(version: "159.0-beta.45", bytes: 1_400_000_000, prerelease: true),
            availablePlaywright: .init(version: "1.65.2", bytes: 13_500_000),
            settings: .init(includePrerelease: false),
            cached: .init(unusedCount: 2, unusedBytes: 2_600_000_000)
        )
        let initialVersions = BrowserEngineVersions(
            rows: [
                .init(version: "159.0-beta.45", firefox: 159, prerelease: true, bytes: 1_400_000_000, playwright: .version("1.65.2"), playwrightBytes: 13_500_000),
                .init(version: "156.0.1-beta.40", firefox: 156, prerelease: true, bytes: 1_290_000_000, cached: true, playwright: .current),
                .init(version: "156.0.1-beta.39", firefox: 156, prerelease: true, bytes: 1_289_000_000, installed: true, playwright: .current),
            ],
            playwright: "1.64.0",
            bundled: true,
            includePrerelease: false
        )
        let mock = MockBrowserIdentityService(engine: initialEngine, versions: initialVersions)
        let model = BrowserIdentityModel(service: { mock }, sealer: nil)
        await model.refresh()
        await model.loadVersions()

        // 1. Clicking Update sends BOTH camoufox + paired playwright.
        model.updateEngine()
        for _ in 0..<40 {
            if model.working == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        var calls = await mock.calls
        XCTAssertTrue(calls.contains("install(159.0-beta.45,pw:1.65.2)"), "Expected paired install call, got \(calls)")

        // 2. Toggling prerelease calls PUT /browser/engine/settings and refreshes versions.
        XCTAssertFalse(model.includePrerelease)
        model.setIncludePrerelease(true)
        for _ in 0..<40 {
            if !model.savingSettings, model.versions?.includePrerelease == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.includePrerelease)
        calls = await mock.calls
        XCTAssertTrue(calls.contains("settings(true)"), "Expected settings call, got \(calls)")

        // 3. Pruning cache calls POST /browser/engine/prune and clears unused counts & cached flags.
        XCTAssertEqual(model.engine?.unusedCachedCount, 2)
        model.pruneCache()
        for _ in 0..<40 {
            if !model.pruningCache, model.engine?.unusedCachedCount == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.engine?.unusedCachedCount, 0)
        XCTAssertEqual(model.versions?.rows.filter(\.cached).count, 0)
        calls = await mock.calls
        XCTAssertTrue(calls.contains("prune"), "Expected prune call, got \(calls)")
    }

    // MARK: - Real Component UI Rendering & Visual Verification

    private func host<V: View>(_ view: V, appearance: NSAppearance.Name, size: NSSize) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let root = view.frame(width: size.width, height: size.height, alignment: .topLeading)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: appearance)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    private func snapshot(_ view: NSView, to url: URL) throws {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: url)
        }
    }

    func testEngineVersionsSheetAndIdentityBoxRenderCleanlyAcrossThemes() async throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_6027_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }

        let savedLook = UserDefaults.standard.string(forKey: InterfaceLook.key)
        let savedLight = PaletteStore.loadLightID()
        let savedDark = PaletteStore.loadDarkID()
        let savedHoliday = UserDefaults.standard.string(forKey: HolidayTheme.activeKey)
        defer {
            if let savedLook { UserDefaults.standard.set(savedLook, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
            PaletteStore.setLightID(savedLight)
            PaletteStore.setDarkID(savedDark)
            if let savedHoliday { UserDefaults.standard.set(savedHoliday, forKey: HolidayTheme.activeKey) }
            else { UserDefaults.standard.removeObject(forKey: HolidayTheme.activeKey) }
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        func configureLook(_ look: InterfaceLook) {
            UserDefaults.standard.set(look.rawValue, forKey: InterfaceLook.key)
            PaletteStore.setLightID(.default)
            PaletteStore.setDarkID(.default)
            UserDefaults.standard.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        let day = { (d: String) -> Double in (ISO8601DateFormatter().date(from: d + "T00:00:00Z")?.timeIntervalSince1970 ?? 0) * 1000 }
        let sampleEngine = BrowserEngine(
            camoufox: "156.0.1-beta.39",
            ready: true,
            playwright: "1.64.0",
            bundled: true,
            available: .init(version: "159.0-beta.45", bytes: 1_402_000_000, prerelease: true),
            availablePlaywright: .init(version: "1.65.2", bytes: 13_480_000),
            settings: .init(includePrerelease: true),
            cached: .init(unusedCount: 2, unusedBytes: 2_580_000_000)
        )
        let sampleVersions = BrowserEngineVersions(
            rows: [
                .init(version: "159.0-beta.45", firefox: 159, prerelease: true, publishedAt: day("2026-12-26"), bytes: 1_402_000_000, playwright: .version("1.65.2"), playwrightBytes: 13_480_000),
                .init(version: "159.0", firefox: 159, prerelease: false, publishedAt: day("2026-12-20"), bytes: 1_398_000_000, cached: true, playwright: .version("1.65.2"), playwrightBytes: 13_480_000),
                .init(version: "158.0.1", firefox: 158, prerelease: false, publishedAt: day("2026-12-08"), bytes: 1_351_000_000, playwright: .none, reason: "等 Camoufox 支持"),
                .init(version: "156.0.1-beta.40", firefox: 156, prerelease: true, publishedAt: day("2026-11-18"), bytes: 1_291_000_000, cached: true, playwright: .current),
                .init(version: "156.0.1-beta.39", firefox: 156, prerelease: true, publishedAt: day("2026-11-10"), bytes: 1_289_764_252, installed: true, playwright: .current),
            ],
            playwright: "1.64.0",
            bundled: true,
            includePrerelease: true
        )
        let identity = BrowserIdentity(
            fingerprint: .init(system: "macOS", browser: "Firefox 156", cores: 8, timezone: "Asia/Tokyo", timezoneFollowsExit: true),
            proxy: BrowserProxy(server: "socks5://proxy.example.net:1080", username: "demo", sealed: true),
            exit: .found(ip: "203.0.113.24", place: "Tokyo")
        )

        func makeModel() -> BrowserIdentityModel {
            let model = BrowserIdentityModel(service: { nil }, sealer: nil)
            model.preview(identity: identity, engine: sampleEngine, inUse: "camoufox", open: true, versions: sampleVersions, includePrerelease: true)
            return model
        }

        // 1. Classic Light: EngineVersionsSheet with cached row `159.0` selected (white-on-blue contrast + Switch… + wide Playwright column)
        configureLook(.classic)
        let (w1, v1) = host(
            EngineVersionsSheet(model: makeModel(), initial: "159.0")
                .environment(\.interfaceLook, .classic),
            appearance: .aqua,
            size: NSSize(width: 800, height: 470)
        )
        defer { w1.close() }
        try await Task.sleep(for: .milliseconds(50))
        v1.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v1, to: renderDir.appendingPathComponent("mac-6027-classic-light-sheet.png")) }

        // 2. Classic Light: BrowserIdentityBox with paired Playwright offer, beta toggle, and Clean Old… strip
        let (w2, v2) = host(
            BrowserIdentityBox(model: makeModel())
                .padding(16)
                .background(Look.ground)
                .environment(\.interfaceLook, .classic),
            appearance: .aqua,
            size: NSSize(width: 404, height: 670)
        )
        defer { w2.close() }
        try await Task.sleep(for: .milliseconds(50))
        v2.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v2, to: renderDir.appendingPathComponent("mac-6027-classic-light-box.png")) }

        // 3. Classic Dark: EngineVersionsSheet with cached row `159.0` selected
        let (w3, v3) = host(
            EngineVersionsSheet(model: makeModel(), initial: "159.0")
                .environment(\.interfaceLook, .classic),
            appearance: .darkAqua,
            size: NSSize(width: 800, height: 470)
        )
        defer { w3.close() }
        try await Task.sleep(for: .milliseconds(50))
        v3.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v3, to: renderDir.appendingPathComponent("mac-6027-classic-dark-sheet.png")) }

        // 4. Pixel Dark: EngineVersionsSheet with cached row `159.0` selected (inverted Pixel highlight)
        configureLook(.pixel)
        let (w4, v4) = host(
            EngineVersionsSheet(model: makeModel(), initial: "159.0")
                .environment(\.interfaceLook, .pixel),
            appearance: .darkAqua,
            size: NSSize(width: 800, height: 470)
        )
        defer { w4.close() }
        try await Task.sleep(for: .milliseconds(50))
        v4.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v4, to: renderDir.appendingPathComponent("mac-6027-pixel-dark-sheet.png")) }
    }
}

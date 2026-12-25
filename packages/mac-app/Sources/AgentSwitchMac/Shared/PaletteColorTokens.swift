import AgentSwitchMacCore
import AppKit
import Observation
import SwiftUI

/// Live-updating, versioned palette token store backing `Color.*`, `Look.*`, and palette-driven `NSColor.*` tokens (`#5749`).
///
/// AppKit caches named dynamic colors (`NSColor(name: "...")`) per `(name, NSAppearance)`, and `static let Color(nsColor: ...)`
/// keeps the exact same identity forever. Switching a Light/Dark palette without changing `NSAppearance` therefore left
/// SwiftUI views and `NSWindow.backgroundColor` stale until the user toggled `System / Light / Dark`.
///
/// Storing pre-built `NSColor(name: nil) { ... }` tokens in a cached `TokenSet` per `(paletteStamp, interfaceLook)`:
/// - bypasses AppKit's named-color cache and produces distinct `NSColor`/`Color` identities on each palette switch;
/// - captures resolved hex values directly (zero `UserDefaults` or lock reads inside AppKit draw closures) while still
///   adapting automatically to system Light ↔ Dark appearance changes;
/// - exposes an `@Observable` `version` counter so every SwiftUI view reading `Look.*` / `Color.*` re-evaluates in place
///   without `.id(...)` rebuilds (preserving open sheets, Settings subpages, scroll position, and keyboard focus).
@Observable
final class PaletteColorTokens: @unchecked Sendable {
    struct TokenSet: @unchecked Sendable {
        let stamp: String

        let nsSignal: NSColor
        let nsOnSignal: NSColor
        let nsBusy: NSColor
        let nsWaiting: NSColor
        let nsOK: NSColor
        let nsFailed: NSColor
        let nsInkDim: NSColor
        let nsPixelShadow: NSColor
        let nsGround: NSColor
        let nsTerminalGround: NSColor
        let nsInk: NSColor
        let nsInk2: NSColor
        let nsLine: NSColor
        let nsPanel: NSColor
        let nsRaised: NSColor
        let nsHover: NSColor
        let nsSaid: NSColor
        let nsChrome: NSColor
        let nsDeck: NSColor
        let nsRing: NSColor
        let nsTop: NSColor
        let nsTopDeep: NSColor
        let nsPixelShadowLight: NSColor
        let nsPixelShadowDark: NSColor

        let signal: Color
        let onSignal: Color
        let busy: Color
        let waiting: Color
        let ok: Color
        let failed: Color
        let inkDim: Color
        let pixelShadow: Color
        let ground: Color
        let ink: Color
        let ink2: Color
        let line: Color
        let panel: Color
        let raised: Color
        let hover: Color
        let said: Color
        let code: Color
        let chrome: Color
        let deck: Color
        let ring: Color
        let top: Color
        let topDeep: Color
        let pixelShadowLight: Color
        let pixelShadowDark: Color

        init(snapshot: PaletteCache.Snapshot, classic: Bool, stamp: String) {
            self.stamp = stamp
            let light = snapshot.resolved(classic: classic, dark: false)
            let dark = snapshot.resolved(classic: classic, dark: true)

            func pair(_ lightHex: UInt32, _ darkHex: UInt32) -> NSColor {
                NSColor(name: nil) { appearance in
                    NSColor.rgb(appearance.isDark ? darkHex : lightHex)
                }
            }

            func optionalAccent(_ lightHex: UInt32?, _ darkHex: UInt32?) -> NSColor {
                NSColor(name: nil) { appearance in
                    let hex = appearance.isDark ? darkHex : lightHex
                    return hex.map(NSColor.rgb) ?? .controlAccentColor
                }
            }

            let nsSignal = optionalAccent(light.signal, dark.signal)
            let nsOnSignal = pair(light.onFill, dark.onFill)
            let nsBusy = optionalAccent(light.busy, dark.busy)
            let nsWaiting = pair(light.waiting, dark.waiting)
            let nsOK = pair(light.ok, dark.ok)
            let nsFailed = pair(light.failed, dark.failed)
            let nsInkDim = pair(light.inkDim, dark.inkDim)
            let nsPixelShadow = pair(light.pixelShadow, dark.pixelShadow)
            let nsGround = pair(light.ground, dark.ground)
            let nsTerminalGround = pair(light.terminalGround, dark.terminalGround)
            let nsInk = pair(light.ink, dark.ink)
            let nsInk2 = pair(light.ink2, dark.ink2)
            let nsLine = pair(light.line, dark.line)
            let nsPanel = pair(light.panel, dark.panel)
            let nsRaised = pair(light.raised, dark.raised)
            let nsHover = pair(light.hover, dark.hover)
            let nsSaid = pair(light.said, dark.said)
            let nsChrome = pair(light.chrome, dark.chrome)
            let nsDeck = pair(light.deck, dark.deck)
            let nsRing = pair(light.ring, dark.ring)
            let nsTop = pair(classic ? 0x8E5CF7 : 0x7A3CF0, classic ? 0xA58BFF : 0xA98BFF)
            let nsTopDeep = pair(classic ? 0x2F3DC8 : 0x3B3FD8, classic ? 0x3D4BE0 : 0x4B4FE0)
            let nsPixelShadowLight = NSColor.rgb(light.pixelShadow)
            let nsPixelShadowDark = NSColor.rgb(dark.pixelShadow)

            self.nsSignal = nsSignal
            self.nsOnSignal = nsOnSignal
            self.nsBusy = nsBusy
            self.nsWaiting = nsWaiting
            self.nsOK = nsOK
            self.nsFailed = nsFailed
            self.nsInkDim = nsInkDim
            self.nsPixelShadow = nsPixelShadow
            self.nsGround = nsGround
            self.nsTerminalGround = nsTerminalGround
            self.nsInk = nsInk
            self.nsInk2 = nsInk2
            self.nsLine = nsLine
            self.nsPanel = nsPanel
            self.nsRaised = nsRaised
            self.nsHover = nsHover
            self.nsSaid = nsSaid
            self.nsChrome = nsChrome
            self.nsDeck = nsDeck
            self.nsRing = nsRing
            self.nsTop = nsTop
            self.nsTopDeep = nsTopDeep
            self.nsPixelShadowLight = nsPixelShadowLight
            self.nsPixelShadowDark = nsPixelShadowDark

            let inkColor = Color(nsColor: nsInk)
            self.signal = Color(nsColor: nsSignal)
            self.onSignal = Color(nsColor: nsOnSignal)
            self.busy = Color(nsColor: nsBusy)
            self.waiting = Color(nsColor: nsWaiting)
            self.ok = Color(nsColor: nsOK)
            self.failed = Color(nsColor: nsFailed)
            self.inkDim = Color(nsColor: nsInkDim)
            self.pixelShadow = Color(nsColor: nsPixelShadow)
            self.ground = Color(nsColor: nsGround)
            self.ink = inkColor
            self.ink2 = Color(nsColor: nsInk2)
            self.line = Color(nsColor: nsLine)
            self.panel = Color(nsColor: nsPanel)
            self.raised = Color(nsColor: nsRaised)
            self.hover = Color(nsColor: nsHover)
            self.said = Color(nsColor: nsSaid)
            self.code = inkColor.opacity(0.07)
            self.chrome = Color(nsColor: nsChrome)
            self.deck = Color(nsColor: nsDeck)
            self.ring = Color(nsColor: nsRing)
            self.top = Color(nsColor: nsTop)
            self.topDeep = Color(nsColor: nsTopDeep)
            self.pixelShadowLight = Color(nsColor: nsPixelShadowLight)
            self.pixelShadowDark = Color(nsColor: nsPixelShadowDark)
        }
    }

    static let shared = PaletteColorTokens()

    /// Monotonically increasing revision tracked by SwiftUI Observation whenever effective palette or look changes.
    private(set) var version: Int = 0

    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var built: TokenSet
    @ObservationIgnored private var notifiedStamp: String
    @ObservationIgnored private var pendingMainBump = false
    @ObservationIgnored private let center: NotificationCenter
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(center: NotificationCenter = .default) {
        self.center = center
        let snap = PaletteCache.shared.snapshot
        let classic = InterfaceLook.current.isClassic
        let stamp = Self.makeStamp(snap: snap, classic: classic)
        self.built = TokenSet(snapshot: snap, classic: classic, stamp: stamp)
        self.notifiedStamp = stamp

        let names: [Notification.Name] = [
            UserDefaults.didChangeNotification,
            AppTheme.changed,
            PaletteStore.changed,
            HolidayTheme.changed,
        ]
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.syncIfNeeded()
            }
        }
    }

    deinit {
        for observer in observers { center.removeObserver(observer) }
    }

    /// Current palette token set. Accessing this property registers SwiftUI Observation tracking on `version`.
    var current: TokenSet {
        _ = version
        return currentWithoutTracking()
    }

    /// Returns the up-to-date `TokenSet`, lazily rebuilding if palette/holiday/look changed without mutating `version`.
    func currentWithoutTracking() -> TokenSet {
        let snap = PaletteCache.shared.snapshot
        let classic = InterfaceLook.current.isClassic
        let stamp = Self.makeStamp(snap: snap, classic: classic)
        lock.lock()
        defer { lock.unlock() }
        if built.stamp != stamp {
            built = TokenSet(snapshot: snap, classic: classic, stamp: stamp)
        }
        return built
    }

    /// Invalidates upstream caches, rebuilds the token bundle if needed, and bumps `version` on the main thread when
    /// the effective palette/holiday/look stamp changed. Unrelated `UserDefaults` writes are no-ops.
    func syncIfNeeded() {
        InterfaceLook.forgetCache()
        PaletteCache.shared.forget()
        let snap = PaletteCache.shared.snapshot
        let classic = InterfaceLook.current.isClassic
        let stamp = Self.makeStamp(snap: snap, classic: classic)

        enum BumpAction { case none, immediate, scheduleMain }
        let action: BumpAction
        lock.lock()
        if built.stamp != stamp {
            built = TokenSet(snapshot: snap, classic: classic, stamp: stamp)
        }
        if notifiedStamp != stamp {
            notifiedStamp = stamp
            if Thread.isMainThread {
                pendingMainBump = false
                action = .immediate
            } else if !pendingMainBump {
                pendingMainBump = true
                action = .scheduleMain
            } else {
                action = .none
            }
        } else {
            action = .none
        }
        lock.unlock()

        switch action {
        case .none:
            break
        case .immediate:
            version &+= 1
        case .scheduleMain:
            DispatchQueue.main.async { [weak self] in
                self?.flushPendingBump()
            }
        }
    }

    private func flushPendingBump() {
        lock.lock()
        let shouldBump = pendingMainBump
        pendingMainBump = false
        lock.unlock()
        if shouldBump {
            version &+= 1
        }
    }

    private static func makeStamp(snap: PaletteCache.Snapshot, classic: Bool) -> String {
        "\(snap.stamp)|\(classic ? 1 : 0)"
    }
}

import LocalAuthentication
import SwiftUI

/// The Face ID gate in front of the whole app (app-v0 §6: a lost phone must not send tasks). Off by default; when on,
/// the app locks at launch and whenever it goes to the background.
@MainActor
@Observable
final class AppLock {
    private static let key = "faceIDLockEnabled"

    private(set) var enabled: Bool
    private(set) var locked: Bool
    var lastError: String?
    /// A check is on the screen: a second one would make the system cancel the first.
    private var checking = false
    /// The lock asked by itself once since it locked (a cancel does not ask again; the button is there).
    private var askedOnArrival = false

    init() {
        let on = UserDefaults.standard.bool(forKey: Self.key)
        enabled = on
        locked = on
    }

    /// "Face ID", "Touch ID" or the passcode, for labels.
    var biometryName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "设备密码"
        }
    }

    func lockIfEnabled() {
        if enabled { locked = true; askedOnArrival = false }
    }

    func unlock() async {
        if await authenticate(reason: "解锁 AgentSwitch") { locked = false }
    }

    /// Face ID as soon as the locked app is in front, as Telegram does (user #208/#210, 2026-12-04). Asked from the
    /// lock view's `.task` before, it could start while the app was still coming to the front: the system refused it
    /// (com.apple.LocalAuthentication 错误 6 on the screen) and only the button worked. Now asked when the scene is
    /// active, once per lock, and a failure here says nothing: the button is there.
    func unlockOnArrival() async {
        guard locked, !askedOnArrival, !checking else { return }
        askedOnArrival = true
        if await authenticate(reason: "解锁 AgentSwitch", quiet: true) { locked = false }
    }

    /// Turning the lock on or off both need the owner, so a borrowed unlocked phone cannot switch it off.
    func setEnabled(_ on: Bool) async {
        guard on != enabled else { return }
        guard await authenticate(reason: on ? "开启解锁保护" : "关闭解锁保护") else { return }
        enabled = on
        UserDefaults.standard.set(on, forKey: Self.key)
    }

    private func authenticate(reason: String, quiet: Bool = false) async -> Bool {
        guard !checking else { return false }
        checking = true
        defer { checking = false }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            lastError = quiet ? nil : Self.said(error)
            return false
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            lastError = nil
            return ok
        } catch {
            lastError = quiet ? nil : Self.said(error)
            return false
        }
    }

    /// A failed check in words, not the system's own (`未能完成操作。(com.apple.LocalAuthentication 错误 6。)`); nil
    /// when the user or the system just stopped it.
    nonisolated static func said(_ error: Error?) -> String? {
        guard let error else { return "没能解锁，再点一次试试。" }
        switch (error as? LAError)?.code {
        case .userCancel?, .appCancel?, .systemCancel?, .notInteractive?: return nil
        case .authenticationFailed?: return "没有认出来，再点一次试试。"
        case .biometryLockout?: return "面容 ID 试错太多次，暂时被锁了，请用设备密码解锁。"
        case .biometryNotAvailable?: return "AgentSwitch 现在用不了面容 ID：到 设置 › AgentSwitch 里打开“面容 ID”。"
        case .passcodeNotSet?: return "这台设备没设密码，开不了解锁保护。"
        default: return "没能解锁，再点一次试试。"
        }
    }
}

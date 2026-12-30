import AgentSwitchKit
import Foundation
import UserNotifications

/// Notifications the phone posts itself (docs/app-v0.md §5 “通知”, 2026-11-11): a terminal that newly waits for you,
/// a terminal whose turn ended. There were none at all before — only the Live Activity — so nothing ever came, with
/// the app open or not (user: 就算我开着app 也不会给我推送通知).
///
/// Local ones: the app posts them when it learns of the change, which it does while it runs — in front, and for the
/// short while iOS lets it go on behind. With the app closed nothing is learnt here: the Mac pushes them, through its
/// relay (push-v2-plan.md; the notification extension opens them), and while it does the app does not post them too.
///
/// Shown as a banner with the app in front too (`willPresent`) — not one about the terminal or the room on screen;
/// tapping one opens its terminal or its room.
final class Notifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let terminalKey = "terminal"
    /// A notification was tapped: its terminal's id.
    var opened: (@MainActor (String) -> Void)?
    static let roomKey = "room"
    /// A room's notification was tapped (等你处理): the room, and where in it — a task, a message, a member's card.
    var openedRoom: (@MainActor (_ room: String, _ topic: Int?, _ seq: Int?, _ card: String?) -> Void)?
    /// An Edge approval wakeup notification (`route == "edge_job"`, `#6592`) was tapped: carries `jobId` & `nodeFingerprint`.
    var openedEdgeJob: (@MainActor (_ jobId: String, _ nodeFingerprint: String) -> Void)?
    /// A tapped notification's opening, with the Mac it came from (its `mac`, lead #1662; nil from a Mac before):
    /// done there, or not at all (review #1694). None set: opened at once.
    var onMac: (@MainActor (_ mac: String?, _ open: @escaping @MainActor () -> Void) -> Void)?
    /// The terminal and the room on screen with the app in front: nothing about them pops up.
    var onScreen: (@MainActor () -> (terminal: String?, room: String?))?
    private let center: UNUserNotificationCenter?

    override init() {
        // No notification centre in a test host or a preview without a bundle.
        center = Bundle.main.bundleIdentifier == nil ? nil : .current()
        super.init()
        center?.delegate = self
    }

    /// Asked once, the first time there is something to say (the system remembers the answer).
    private func allowed() async -> Bool {
        guard let center else { return false }
        #if DEBUG
        // The sample screens (`-uiDemo YES`) never ask: the system's question would stand over the picture.
        if UserDefaults.standard.bool(forKey: "uiDemo") { return false }
        // Quiet notifications without the system's question, for a push tried in the simulator: `-notifyQuietly YES`.
        if UserDefaults.standard.bool(forKey: "notifyQuietly") {
            return (try? await center.requestAuthorization(options: [.alert, .sound, .provisional])) ?? false
        }
        #endif
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return true
        case .notDetermined: return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        default: return false
        }
    }

    /// The system's question is put now, not at the first thing to say (a terminal's page was opened).
    func prepare() { Task { _ = await allowed() } }

    /// One notification about terminal `id`; a later one about the same terminal takes its place. `ring` false: shown
    /// with no sound — a turn that ended well (review #2171: the Mac lights the island for it with no ring), where one
    /// that went wrong or waits on the user rings.
    func post(terminal id: String, title: String, body: String, ring: Bool = true) {
        Task {
            guard await allowed(), let center else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = ring ? .default : nil
            content.userInfo = [Self.terminalKey: id]
            content.threadIdentifier = id
            try? await center.add(UNNotificationRequest(identifier: "terminal:\(id)", content: content, trigger: nil))
        }
    }

    /// Something in a room newly waits on the user (等你处理): `id` its identity — one notification for each, kept
    /// until another of the same takes its place.
    /// `mac`: the one it is of, as a pushed one says it.
    func post(room: String, id: String, title: String, body: String, topic: Int?, seq: Int?, card: String?, mac: String?) {
        Task {
            guard await allowed(), let center else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            var info: [String: Any] = [Self.roomKey: room]
            if let topic { info["topic"] = topic }
            if let seq { info["seq"] = seq }
            if let card { info["card"] = card }
            if let mac { info["mac"] = mac }
            content.userInfo = info
            content.threadIdentifier = "room:\(room)"
            // Cleared while the system was asked, or while it takes this one: not left in the shade (review #4669). Its
            // identifier says its Mac and its message: another Mac's, or a later one, is not taken for it.
            let request = UNNotificationRequest(identifier: "room:\(mac ?? "")|\(id)", content: content, trigger: nil)
            guard !cleared.took(info) else { return }
            try? await center.add(request)
            if cleared.took(info) { center.removeDeliveredNotifications(withIdentifiers: [request.identifier]) }
        }
    }

    /// What was said about terminal `id` is taken back (it is on screen now).
    func clear(terminal id: String) {
        center?.removeDeliveredNotifications(withIdentifiers: ["terminal:\(id)"])
    }

    /// How far each Mac's rooms were cleared.
    let cleared = RoomNoticesCleared()

    /// `room`'s messages up to `upTo` were cleared on `mac` (user #4555): what was told of them goes, the app's own and the
    /// pushed alike — not another Mac's room of the same number, nor one that names no Mac.
    func clear(room: String, upTo: Int, mac: String?) {
        guard let center, let mac else { return }
        // Before the shade is looked at: one on its way is weighed against it.
        cleared.note(room, upTo: upTo, mac: mac)
        Task {
            let gone = await center.deliveredNotifications().filter { RoomClear.told($0.request.content.userInfo, room: room, upTo: upTo, mac: mac) }
            if !gone.isEmpty { center.removeDeliveredNotifications(withIdentifiers: gone.map(\.request.identifier)) }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let info = notification.request.content.userInfo
        if let onScreen {
            let shown = await MainActor.run { onScreen() }
            if let terminal = info[Self.terminalKey] as? String, terminal == shown.terminal { return [] }
            if let room = info[Self.roomKey] as? String, room == shown.room { return [] }
        }
        // Last, after the wait: as things are when it is shown.
        return cleared.took(info) ? [] : [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let mac = (info["nodeFingerprint"] as? String) ?? (info["mac"] as? String)
        if let route = info["route"] as? String, route == "edge_job",
           let jobId = info["jobId"] as? String, !jobId.isEmpty,
           let nodeFp = mac, !nodeFp.isEmpty {
            await MainActor.run {
                let open: @MainActor () -> Void = { [weak self] in
                    self?.openedEdgeJob?(jobId, nodeFp)
                }
                if let onMac { onMac(nodeFp, open) } else { open() }
            }
            return
        }
        let room = info[Self.roomKey] as? String, terminal = info[Self.terminalKey] as? String
        let topic = info["topic"] as? Int, seq = info["seq"] as? Int, card = info["card"] as? String
        guard room != nil || terminal != nil else { return }
        await MainActor.run {
            let open: @MainActor () -> Void = { [weak self] in
                if let room { self?.openedRoom?(room, topic, seq, card) } else if let terminal { self?.opened?(terminal) }
            }
            if let onMac { onMac(mac, open) } else { open() }
        }
    }
}

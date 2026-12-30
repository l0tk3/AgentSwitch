import AgentSwitchLive
import os
import UserNotifications

/// Opens what the Mac pushed through the relay (push-v2-plan.md §2.4): the title, subtitle and body sealed in `e2e`, put
/// in place of the fixed "有新提醒" Apple and the relay saw; the terminal or the room it is of kept for the tap (the
/// app's Notifier reads the same keys). One that cannot be opened — its key gone, the phone not yet unlocked since it
/// started — is shown as it came.
final class NotificationService: UNNotificationServiceExtension {
    private static let log = Logger(subsystem: "com.agentswitch.ios", category: "push")

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent,
              let alert = PushAlert.open(request.content.userInfo, keys: PushKeyStore.load()?.all() ?? []) else {
            Self.log.notice("notification kept as it came")
            contentHandler(request.content)
            return
        }
        content.title = alert.title
        content.subtitle = alert.subtitle ?? ""
        content.body = alert.body
        var info = content.userInfo
        info.removeValue(forKey: "e2e")
        if let terminal = alert.terminal { info["terminal"] = terminal }
        if let room = alert.room { info["room"] = room }
        if let seq = alert.seq { info["seq"] = seq }
        if let topic = alert.topic { info["topic"] = topic }
        if let mac = alert.mac { info["mac"] = mac }
        if let route = alert.route { info["route"] = route }
        if let jobId = alert.jobId { info["jobId"] = jobId }
        if let nodeFingerprint = alert.nodeFingerprint { info["nodeFingerprint"] = nodeFingerprint }
        content.userInfo = info
        Self.log.notice("notification opened")
        contentHandler(content)
    }
}

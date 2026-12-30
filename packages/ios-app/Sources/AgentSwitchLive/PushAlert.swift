import Foundation

/// A notification the Mac pushed through the relay (push-v2-plan.md §2.4): Apple shows a fixed text ("有新提醒") unless
/// the notification extension opens `e2e` with the phone's key and puts in what it says; the terminal or the room it is
/// of rides along for the tap.
public struct PushAlert: Codable, Equatable, Sendable {
    /// `result`: a turn of the user's own ended, where no card of the Mac's shows it (lead #2267). One this build does not
    /// know is `other`: the notification still says what the Mac wrote (else the whole is not opened: "有新提醒").
    public enum Kind: String, Codable, Sendable {
        case needsYou, mention, result, other

        public init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
        }
    }

    public let kind: Kind
    public let title: String
    public let subtitle: String?
    public let body: String
    public let terminal: String?
    public let room: String?
    public let seq: Int?
    /// The topic the message is in (the number it hangs from): opened there (lead #1662); nil from a Mac before it.
    public let topic: Int?
    /// The Mac it came from, by its certificate's fingerprint as the phone paired with it: that Mac's terminal or room
    /// (lead #1662); nil from a Mac before it.
    public let mac: String?
    /// Optional APNs wakeup route for Edge approval requests (`route == "edge_job"`, `#6592`).
    public let route: String?
    public let jobId: String?
    public let nodeFingerprint: String?
    /// When, ms since 1970.
    public let at: Double

    public init(kind: Kind, title: String, subtitle: String? = nil, body: String, terminal: String? = nil, room: String? = nil, seq: Int? = nil,
                topic: Int? = nil, mac: String? = nil, route: String? = nil, jobId: String? = nil, nodeFingerprint: String? = nil, at: Double) {
        self.kind = kind; self.title = title; self.subtitle = subtitle; self.body = body
        self.terminal = terminal; self.room = room; self.seq = seq; self.topic = topic; self.mac = mac
        self.route = route; self.jobId = jobId; self.nodeFingerprint = nodeFingerprint; self.at = at
    }

    /// The `e2e` of a notification's payload, opened; nil where there is none or it cannot be opened.
    public static func open(_ userInfo: [AnyHashable: Any], keys: [Data]) -> PushAlert? {
        guard let sealed = userInfo["e2e"], JSONSerialization.isValidJSONObject(sealed),
              let data = try? JSONSerialization.data(withJSONObject: sealed),
              let envelope = try? JSONDecoder().decode(PushSeal.Envelope.self, from: data),
              let plain = try? PushSeal.open(envelope, keys: keys, purpose: .alert) else { return nil }
        return try? JSONDecoder().decode(PushAlert.self, from: plain)
    }
}

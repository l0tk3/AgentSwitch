import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// Strictly privacy-minimized Live Activity / Dynamic Island state for active Edge v1b reverse jump tunnels (#8010 §2.3, #8016 ②).
/// ZERO `requesterName`, ZERO `allowedSubnet`, ZERO tokens, ZERO pairingEpoch, ZERO target IPs/hostnames.
public struct EdgeTunnelLiveState: Codable, Hashable, Sendable {
    public let tunnelCount: Int
    public let expiresAt: Date
    public let inBackgroundGrace: Bool
    public let graceEndsAt: Date?
    public let classicLook: Bool

    public init(
        tunnelCount: Int,
        expiresAt: Date,
        inBackgroundGrace: Bool,
        graceEndsAt: Date?,
        classicLook: Bool
    ) {
        self.tunnelCount = tunnelCount
        self.expiresAt = expiresAt
        self.inBackgroundGrace = inBackgroundGrace
        self.graceEndsAt = graceEndsAt
        self.classicLook = classicLook
    }

    public var titleText: String {
        tunnelCount > 1 ? "LAN 跳板活跃 (\(tunnelCount))" : "LAN 跳板活跃"
    }

    public var stopLabel: String {
        tunnelCount > 1 ? "全部停止" : "停止"
    }
}

/// Deep links emitted by `EdgeTunnelLiveActivity` (strictly non-secret stop/focus actions, #8010 §2.3).
public enum EdgeTunnelLink {
    public static let focusURL = URL(string: "agentswitch://edge-tunnel")!
    public static let stopURL = URL(string: "agentswitch://edge-tunnel/stop")!

    public enum Route: Equatable, Sendable {
        case focus
        case stop
    }

    public static func route(from url: URL) -> Route? {
        guard url.scheme?.lowercased() == LiveLink.scheme,
              url.host?.lowercased() == "edge-tunnel" else {
            return nil
        }
        let path = url.path.lowercased()
        if path.isEmpty || path == "/" {
            return .focus
        }
        if path == "/stop" || path == "/stop/" {
            return .stop
        }
        return nil
    }
}

#if canImport(ActivityKit) && os(iOS)
/// Independent ActivityAttributes for Edge jump tunnels — completely decoupled from `AgentActivityAttributes` (#8010 §2.3).
public struct EdgeTunnelActivityAttributes: ActivityAttributes {
    public typealias ContentState = EdgeTunnelLiveState

    public init() {}
}
#endif

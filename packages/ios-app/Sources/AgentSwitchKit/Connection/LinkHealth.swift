import Foundation

/// How the address in use is faring (docs/app-v0.md §5, 慢网络; user #801, #804): how long the Mac takes to answer,
/// smoothed, and the failures since the last answer. A Tailscale path relayed through DERP answers in one or two
/// seconds where a LAN answers in milliseconds; one late answer is not a lost Mac.
/// - Timeouts grow with the time answers take (`timeout`): eight round trips' worth, never under the base, at most 60 s.
/// - An address is given up only after `strikesToDrop` failures in a row, or failures for `dropAfter`; before that
///   the same address is tried again, and the line says Slow, not Offline.
/// - Slow: a failure since the last answer, or answers taking over `slowAbove`.
public struct LinkHealth: Sendable, Equatable {
    public private(set) var rtt: TimeInterval?
    public private(set) var strikes = 0
    public private(set) var firstStrike: Date?

    public static let strikesToDrop = 3
    public static let dropAfter: TimeInterval = 45
    public static let slowAbove: TimeInterval = 1.2
    public static let longest: TimeInterval = 60

    public init(rtt: TimeInterval? = nil) { self.rtt = rtt }

    /// An answer that took `seconds`.
    public mutating func answered(in seconds: TimeInterval) {
        let s = max(0, seconds)
        rtt = rtt.map { 0.7 * $0 + 0.3 * s } ?? s
        strikes = 0
        firstStrike = nil
    }

    /// A request that got no answer; true when the address is to be given up.
    public mutating func failed(at now: Date = Date()) -> Bool {
        strikes += 1
        let since = firstStrike ?? now
        firstStrike = since
        return strikes >= Self.strikesToDrop || now.timeIntervalSince(since) >= Self.dropAfter
    }

    public var slow: Bool { strikes > 0 || (rtt ?? 0) > Self.slowAbove }

    /// The time to wait for an answer to a request whose own limit is `base`.
    public func timeout(_ base: TimeInterval) -> TimeInterval {
        guard let rtt else { return base }
        return min(max(base, rtt * 8), max(base, Self.longest))
    }
}

import Foundation

/// Which of a room's rows its page draws (user #4245, lead #4253). The page lays out every row it draws, so it draws a
/// stretch: the last `first` at first, `more` above or below as that edge comes near. A message jumped to is drawn with
/// `around` on each side, not all the way down to the newest — up to 2000 rows, and all of them from then on.
public struct RoomDrawn: Equatable, Sendable {
    public static let first = 40
    public static let more = 30
    public static let around = 30

    /// How many, up from the last one drawn.
    public var rows = Self.first
    /// The last one drawn; nil: the newest, whichever that is by then.
    public private(set) var last: Int?

    public init() {}

    /// The stretch of `all`. The last one drawn no longer there (the page read anew): up from the newest.
    public func range<Row: Identifiable>(in all: [Row]) -> Range<Int> where Row.ID == Int {
        let end = last.flatMap { id in all.lastIndex { $0.id == id } }.map { $0 + 1 } ?? all.count
        return max(0, end - rows)..<end
    }

    public mutating func above() { rows += Self.more }

    public mutating func below<Row: Identifiable>(in all: [Row]) where Row.ID == Int {
        let now = range(in: all)
        let end = min(all.count, now.upperBound + Self.more)
        rows = end - now.lowerBound
        last = end == all.count ? nil : all[end - 1].id
    }

    /// Row `id` is to be brought to the middle: what is drawn stays when it has enough on both sides of it, else it is
    /// what is around it — to the newest when that is not much further.
    public mutating func bring<Row: Identifiable>(_ id: Int, in all: [Row]) where Row.ID == Int {
        guard let at = all.firstIndex(where: { $0.id == id }) else { return }
        let now = range(in: all), side = Self.around / 2
        if now.contains(at), now.lowerBound == 0 || at - now.lowerBound >= side, now.upperBound == all.count || now.upperBound - at > side { return }
        var end = at + Self.around + 1
        if end + Self.around >= all.count { end = all.count }
        rows = end - max(0, at - Self.around)
        last = end == all.count ? nil : all[end - 1].id
    }

    /// Back at the newest: as the page opened.
    public mutating func newest() { self = RoomDrawn() }
}

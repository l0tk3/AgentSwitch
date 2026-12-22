import Foundation

/// Work done one at a time, in the order asked (review #4384, lead #4523). Where each change sends the settings whole,
/// two on their way at once both start from what was there before either, and the one kept last undoes the other: here
/// the later one begins — and reads what it starts from — only once the earlier one's answer is in.
@MainActor
public final class OneAtATime {
    private var last: Task<Void, Never>?

    public init() {}

    /// `work` once all asked before it is done, whether that came to anything or not.
    public func run<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        let before = last
        let mine = Task { @MainActor in
            await before?.value
            return await work()
        }
        last = Task { _ = await mine.value }
        return await mine.value
    }
}

/// Rows deleted or moved in a list as it was shown, by what they are and not where: the list they are done to, when
/// their turn comes, may be another by then, and the same place in it another row.
public struct RowsMoved: Sendable, Equatable {
    public let rows: [String]
    /// The row they go before; nil: last.
    public let before: String?

    /// As SwiftUI's `onMove` says it of `list`.
    public init(_ from: IndexSet, to: Int, in list: [String]) {
        rows = from.filter(list.indices.contains).map { list[$0] }
        before = list.indices.first { $0 >= to && !from.contains($0) }.map { list[$0] }
    }

    /// Those still there, put where they were moved to; last, where the row they go before is gone.
    public func apply(to list: inout [String]) {
        let moving = rows.filter(list.contains)
        list.removeAll(where: moving.contains)
        list.insert(contentsOf: moving, at: before.flatMap(list.firstIndex(of:)) ?? list.endIndex)
    }
}

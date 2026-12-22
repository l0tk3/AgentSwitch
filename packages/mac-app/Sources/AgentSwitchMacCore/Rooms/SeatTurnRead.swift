import Foundation

/// What a member's Thinking sheet has read of its session. A session just begun has its id before its record: until
/// something is said in it the service answers 404 `no such session`, which is nothing done yet, not a fault (lead
/// #4445). Once a record was read, a read that fails leaves it as it is.
public struct SeatTurnRead: Sendable {
    public private(set) var record: SessionRecord?
    public private(set) var problem: String?
    /// The session is there and nothing has been said in it.
    public private(set) var nothingYet = false

    public init() {}

    public mutating func took(_ next: SessionRecord) {
        record = next
        problem = nil
        nothingYet = false
    }

    /// Something the sheet says itself, while it has nothing to show.
    public mutating func say(_ words: String) {
        guard record == nil else { return }
        problem = words
        nothingYet = false
    }

    /// `reading`: it was the record that was asked for (a terminal that is gone is said as it is).
    public mutating func failed(_ error: Error, reading: Bool) {
        if reading, record == nil, case .http(404, "no such session")? = error as? DaemonError {
            problem = nil
            nothingYet = true
        } else {
            say((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }
}

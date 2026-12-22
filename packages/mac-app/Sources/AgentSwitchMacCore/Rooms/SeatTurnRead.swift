import Foundation

/// What a member's Thinking sheet has read of its session. A session just begun has its id before its record: until
/// something is said in it the service answers 404 `no such session`, which is nothing done yet, not a fault (lead
/// #4445). Once a record was read, a read that fails leaves it and says so beside it, as the phones do (lead #4484).
public struct SeatTurnRead: Sendable {
    public private(set) var record: SessionRecord?
    public private(set) var problem: String?
    /// The last read failed, and what is shown is from one before it.
    public private(set) var stale: String?
    /// The session is there and nothing has been said in it.
    public private(set) var nothingYet = false
    private var session: String?

    public init() {}

    /// The session its terminal is in now, before it is read: another than the one read (a /clear, a /resume) has the
    /// other's turn gone at once, not kept as this one's.
    public mutating func turn(to session: String?) {
        guard session != self.session else { return }
        self = SeatTurnRead()
        self.session = session
    }

    public mutating func took(_ next: SessionRecord) {
        record = next
        problem = nil
        stale = nil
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
            let why = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            if record == nil { say(why) } else { stale = "刷新失败，显示的是上次读到的：\(why)" }
        }
    }
}

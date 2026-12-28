import AgentSwitchKit
import Foundation
import Observation

/// A session's record on the phone (docs/simple-view-v0.md §2, §4): the latest page, the earlier ones the user asked
/// for, the agent's own task list, how full its context is and the mode it last named. Read again when the Mac says
/// the record changed, and on a timer as a fallback (OpenCode, an older Mac).
@MainActor
@Observable
final class SessionRecordModel {
    private(set) var items: [RecordItem] = []
    private(set) var plan: [PlanEntry] = []
    private(set) var usage: RecordUsage?
    private(set) var mode: String?
    private(set) var session: SessionSummary?
    /// There is more before what is shown.
    private(set) var more = false
    /// Read at least once (an empty record is then really empty).
    private(set) var loaded = false
    private(set) var loadingEarlier = false
    var error: String?
    @ObservationIgnored private var cursor: Int64 = 0
    @ObservationIgnored private var harness = ""
    @ObservationIgnored private var sessionId: String?
    @ObservationIgnored private var etag: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var again = false

    /// Which session this is the record of. A terminal just started has none until its agent says; one that changes
    /// (a `/clear`, a fork) starts the record over.
    func follow(harness: String, session: String?) {
        guard harness != self.harness || session != sessionId else { return }
        self.harness = harness
        sessionId = session
        etag = nil
        generation += 1
        reading = false
        again = false
        items = []
        plan = []
        usage = nil
        mode = nil
        self.session = nil
        more = false
        cursor = 0
        loaded = session == nil
        error = nil
    }

    var hasSession: Bool { sessionId != nil }

    /// The latest page (using ETag/`304` so unchanged polls do no redundant decoding or view churn, `#6312`).
    /// Asked for again while one is on its way, it is read once more after that one.
    func refresh(_ api: AgentSwitchAPI?) async {
        guard let id = sessionId else { return }
        let gen = generation
        if reading { again = true; return }
        reading = true
        defer { if gen == generation { reading = false } }
        repeat {
            again = false
            guard gen == generation else { return }
            guard let api else {
                #if DEBUG
                take(DemoData.sessionRecord(harness: harness, id: id))
                #endif
                return
            }
            // The record as it was last time, while this read is on its way (ResponseCache).
            if !loaded, let kept = api.cached(["sessions", harness, id, "record"], as: SessionRecord.self) { take(kept.value) }
            do {
                if let got = try await api.sessionRecordVersioned(harness: harness, id: id, etag: etag) {
                    guard gen == generation, id == sessionId else { return }
                    etag = got.etag
                    take(got.record)
                } else {
                    guard gen == generation, id == sessionId else { return }
                    loaded = true
                }
                error = nil
            } catch APIError.http(status: 404, message: _) {
                guard gen == generation, id == sessionId else { return }
                // Not listed yet (a session seconds old), or gone.
                loaded = true
            } catch is CancellationError {
                return
            } catch {
                guard gen == generation, id == sessionId else { return }
                if !loaded { self.error = error.localizedDescription }
            }
        } while again && gen == generation
    }

    /// The page before the earliest shown.
    func earlier(_ api: AgentSwitchAPI?) async {
        guard let api, let id = sessionId, more, !loadingEarlier else { return }
        let gen = generation
        loadingEarlier = true
        defer { if gen == generation { loadingEarlier = false } }
        do {
            let page = try await api.sessionRecord(harness: harness, id: id, limit: 80, before: cursor)
            guard gen == generation, id == sessionId else { return }
            let known = Set(items.map(\.id))
            items = page.items.filter { !known.contains($0.id) } + items
            cursor = page.cursor
            more = page.more
        } catch {
            if gen == generation { self.error = error.localizedDescription }
        }
    }

    /// The latest page over what is held: earlier pages stay, the page's own stretch is replaced (its last run of work
    /// may have grown, a queued message may have been read).
    private func take(_ page: SessionRecord) {
        session = page.session
        plan = page.plan
        usage = page.usage
        mode = page.mode
        defer { loaded = true }
        guard let first = page.items.first?.offset, let earliest = items.first?.offset, earliest < first,
              let last = items.last(where: { $0.offset != nil })?.offset, last >= first else {
            // Nothing earlier held (or a gap, or a record without places in a file): the page is the record.
            items = page.items
            cursor = page.cursor
            more = page.more
            return
        }
        items = items.filter { ($0.offset ?? .max) < first } + page.items
    }
}

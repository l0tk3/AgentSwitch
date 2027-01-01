import AgentSwitchMacCore
import AppKit
import SwiftUI

/// A pane's simple view (docs/simple-view-v0.md §1, §5.2): the record of the terminal's session — the latest page, the
/// earlier ones asked for, the agent's task list, how full its context is — what the agent is doing now, and the reply
/// being written. While a pane shows it, the pane's screen has no stream of its own and holds no size: the terminal's
/// events (its status, the requests it waits on) come with this one's, which also says when the record changed.
@MainActor
@Observable
final class PaneRecord {
    private(set) var items: [RecordItem] = []
    private(set) var plan: [PlanEntry] = []
    private(set) var usage: RecordUsage?
    private(set) var mode: String?
    /// There is more before what is shown.
    private(set) var more = false
    /// The earliest item the pane shows (nil: the latest ones; `SessionRecord.shownFrom`).
    private(set) var start: String?
    /// The reader is at the record's end, as the pane last said.
    @ObservationIgnored var atEnd = true
    /// Read at least once (an empty record is then really empty).
    private(set) var loaded = false
    private(set) var loadingEarlier = false
    private(set) var activity: TerminalActivity?
    private(set) var subagents: [TerminalSubagent] = []
    /// Historical + live subagent summaries fetched from `GET /sessions/:harness/:id/subagents` (`#5887`).
    private(set) var fetchedSubagents: [SubagentSummary] = []
    /// Currently open subagent id in the Option A modal overlay (`nil` when closed).
    private(set) var openSubagentId: String?
    /// Top-bar tab scope for the open Option A subagent modal (`#5984`).
    private(set) var openSubagentScope: SubagentModalScope = .running(pinnedIds: [])
    /// When what it is doing now began.
    private(set) var activitySince: Date?
    /// How far the turn has come, as the agent's own screen counts it (nil: it says nothing).
    private(set) var progress: TurnProgress?
    /// What it waits for before it tries its service again (nil: nothing); said on the working row.
    private(set) var retry: TerminalRetry?
    /// Replies sent that the record does not hold yet: shown at its end meanwhile (`shown`).
    private(set) var sent: [SentReply] = []
    /// The list the agent's own screen shows to choose from (nil: none).
    private(set) var choices: ScreenChoices?
    /// What its screen said to commands sent from a screen.
    private(set) var notices: [ScreenNotice] = []
    /// The reply being written to each terminal, kept while the pane shows something else (its other view, another
    /// terminal): coming back finds it (2026-10-08, user: 我切过去切回来聊天框内容就没了).
    @ObservationIgnored private static var kept: [String: (text: String, files: [DraftFile])] = [:]
    /// The model the agent says it is on now (Claude Code), once it has said.
    private(set) var modelNow: String?
    /// Codex's Daybreak switch as its stream said last (nil: nothing said yet — the terminal's own word stands).
    private(set) var daybreakNow: Bool?
    /// How it asks now, as the terminal's stream said or as a change asked for here left it.
    private(set) var modeNow: String?
    /// What Claude Code offers as your next message (its prompt suggestion), while it shows one; said in the empty
    /// reply box, taken with tab.
    private(set) var suggestion: String?
    /// How full its context and the allowances are, as its status line said last (docs/simple-view-v0.md §5.25); nil:
    /// not said on this stream yet — the terminal's own word stands.
    private(set) var meter: TerminalMeter?
    /// The thinking level just asked for here, until the record says one of its own.
    private(set) var effortAsked: String?
    /// What it is writing now (docs/simple-view-v0.md §5.14), drawn at the record's end. Once the service says the part
    /// is done it stays until the record has it — the next read of the record, or `writingKeep` — so nothing goes blank
    /// between the two.
    private(set) var writing: AgentWriting?
    @ObservationIgnored private var writingDone = false
    @ObservationIgnored private var writingTimer: Task<Void, Never>?
    static let writingKeep: Duration = .milliseconds(1500)
    /// A change of model or level is on its way to the agent.
    private(set) var changing = false
    private(set) var error: String?

    // The reply being written.
    var draft = ""
    var draftHeight = ComposeField.minHeight
    private(set) var sending = false
    /// Each change puts the keyboard in the reply box.
    private(set) var focusRequests = 0
    /// The reply's files (docs/terminal-v0.md §4): each stands in the text as its placeholder, where it was dropped.
    private(set) var draftFiles: [DraftFile] = []
    /// Shared attachment reuse cache for avoiding redundant `/uploads` on repeat drags (`#5378`).
    @ObservationIgnored var attachmentCache: TerminalAttachmentCache = .shared
    /// Placeholders to type at the box's caret, once.
    private(set) var insert: InsertRequest?

    // What the box offers for what is being typed (docs/simple-view-v0.md §5.5): rows to take, or a line on what a
    // first character does.
    private(set) var hints: [ReplyHintRow] = []
    private(set) var hintPick = 0
    private(set) var hintMark: ReplyHints.Mark?
    /// A row taken: typed in place of what asked for it, once.
    private(set) var replace: ReplaceRequest?
    var hintsOpen: Bool { !hints.isEmpty || hintMark != nil }
    /// The agent's commands, asked for once per terminal (a list is narrowed here as the name is typed).
    @ObservationIgnored private var commands: (terminal: String, all: [SlashCommand])?
    @ObservationIgnored private var hinting: Task<Void, Never>?
    /// The text at which esc put the list away: it stays away until the text is another.
    @ObservationIgnored private var hintsPutAway: String?

    /// One file of the reply being written.
    struct DraftFile: Identifiable, Equatable {
        let id = UUID()
        let token: String
        let number: Int
        let isImage: Bool
        let name: String
        let thumbnail: NSImage?
        /// Where it is on this Mac: its path is typed, nothing is copied. Nil for a picture off the clipboard, which has
        /// no file behind it: `pasted` goes to the service first.
        let path: String?
        let pasted: DispatchUploadFile?
        /// `path` is the terminal's node's own (the Files column's): given as it is there, never sent.
        var onNode = false
        /// It may hold a password or a key (docs/files-v0.md §4): its chip says so.
        var sensitive = false

        static func == (a: DraftFile, b: DraftFile) -> Bool { a.id == b.id }
    }
    /// The transcript in full: every run of work open, thinking shown.
    var verbose = false
    /// The side's files shown with their diff.
    var openFiles: Set<String> = []
    /// What a run of work changed, by its item's id, once asked for.
    private(set) var diffs: [String: [FileDiff]] = [:]

    /// The design preview's: the step (`<run's id>/<its place>`) drawn opened.
    static var previewOpenStep: String?

    @ObservationIgnored private var terminal: String?
    @ObservationIgnored private var harness = ""
    @ObservationIgnored private var session: String?
    /// The session the record's own stream last named: the terminals' list, read every few seconds, may still name the
    /// one before it.
    @ObservationIgnored private var toldSession: String?
    @ObservationIgnored private var cursor: Int64 = 0
    /// Monotonic generation incremented on full tail replacement, session begin, and stop/reset
    /// so late `earlier()` responses cannot splice removed items back (`#8141`).
    @ObservationIgnored private var pageEpoch = 0
    @ObservationIgnored private var earlierTask: Task<Void, Never>?
    @ObservationIgnored private var earlierToken = 0
    /// The record's pages read one at a time, started over with each session (review #2552).
    @ObservationIgnored private let reads = RecordReads()
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var subagentsVersion: String?
    @ObservationIgnored private var subagentsFetchGen = 0
    @ObservationIgnored private var subagentsTask: Task<Void, Never>?
    @ObservationIgnored private var client: () -> DaemonClient = { DaemonClient(port: 1) }
    /// The design preview put a record here: nothing is asked of a service.
    @ObservationIgnored private var staged = false
    #if DEBUG
    /// Staged subagent transcripts for design previews & UI tests (`#5887`).
    private(set) var stagedSubagentRecords: [String: SubagentRecordResponse] = [:]
    #endif

    /// The pane is viewing an externally-occupied session in read-only live mode (`#6312`).
    private(set) var readOnly = false
    /// Last ETag returned by `GET /sessions/:harness/:id/record` for 304 conditional polling (`#6312`).
    @ObservationIgnored private var recordVersion: String?
    /// Monotonic generation guarding read-only ETag refreshes against session/pane switches.
    @ObservationIgnored private var readOnlyGen = 0

    var isStaged: Bool { staged }
    var hasSession: Bool { session != nil }
    var sessionId: String? { session }
    var agent: String { harness }

    /// Merged live + fetched subagent summaries in deterministic chronological order.
    var allSubagents: [SubagentSummary] {
        SubagentTree.merge(live: subagents, fetched: fetchedSubagents, rootSessionId: session)
    }

    /// Currently running subagents (for the pinned above-composer bar).
    var runningSubagents: [SubagentSummary] {
        allSubagents.filter { $0.status == .running }
    }

    /// Opens the Option A modal viewer in `running` scope (pinned running bar or sidebar row, `#5984`).
    func openRunningSubagent(_ id: String) {
        guard !id.isEmpty else { return }
        let pinned = Set(runningSubagents.map(\.id)).union([id])
        openSubagentScope = .running(pinnedIds: pinned)
        openSubagentId = id
        refreshSubagents()
    }

    /// Opens the Option A modal viewer in `turn` scope from a timeline `.agent` step (`#5984`).
    func openTurnSubagent(_ id: String, itemSubagentIds: Set<String>) {
        guard !id.isEmpty else { return }
        openSubagentScope = .turn(itemSubagentIds: itemSubagentIds.union([id]))
        openSubagentId = id
        refreshSubagents()
    }

    /// Navigates to `id` within an already-open modal while preserving its active scope (`#5984`).
    func selectOpenSubagent(_ id: String) {
        guard !id.isEmpty else { return }
        if case .running(var pinned) = openSubagentScope {
            pinned.formUnion(runningSubagents.map(\.id))
            pinned.insert(id)
            openSubagentScope = .running(pinnedIds: pinned)
        }
        openSubagentId = id
        refreshSubagents()
    }

    /// Compatibility entry point defaulting to `running` scope.
    func openSubagent(_ id: String) {
        openRunningSubagent(id)
    }

    /// Closes the Option A modal viewer without disturbing scroll position or parent state.
    func closeSubagent() {
        if openSubagentId != nil { openSubagentId = nil }
        openSubagentScope = .running(pinnedIds: [])
    }

    private func absorbRunningSubagentsIntoScope() {
        guard openSubagentId != nil, case .running(var pinned) = openSubagentScope else { return }
        let before = pinned.count
        pinned.formUnion(runningSubagents.map(\.id))
        if pinned.count != before {
            openSubagentScope = .running(pinnedIds: pinned)
        }
    }

    /// Conditionally fetches `GET /sessions/:harness/:id/subagents` (304 ETag) and merges into `fetchedSubagents`.
    func refreshSubagents() {
        guard !staged, let id = session else { return }
        subagentsFetchGen += 1
        let gen = subagentsFetchGen
        let harness = harness
        let version = subagentsVersion
        let fetchClient = client
        subagentsTask?.cancel()
        subagentsTask = Task { [weak self] in
            do {
                guard let answer = try await fetchClient().sessionSubagents(harness: harness, id: id, unless: version) else { return }
                guard let self, !Task.isCancelled, gen == self.subagentsFetchGen, id == self.session else { return }
                self.subagentsVersion = answer.version
                if self.fetchedSubagents != answer.value { self.fetchedSubagents = answer.value }
                self.absorbRunningSubagentsIntoScope()
            } catch {
                // Older daemons or brand-new sessions may return 404/notSupported; fail quietly.
            }
        }
    }

    /// Follows `terminal` (already following it: only what the list now knows of it is taken). `frame`: each of the
    /// stream's frames, for the terminal's own model (status, requests, exit).
    func follow(_ info: TerminalInfo, client: @escaping () -> DaemonClient, frame: @escaping (_ event: String, _ data: String) -> Void) {
        if staged { return }
        self.client = client
        let newTerminal = terminal != info.id
        if newTerminal {
            stop()
            terminal = info.id
            if info.status == "working", !info.subagents.isEmpty {
                subagents = info.subagents
            }
            if let kept = Self.kept.removeValue(forKey: info.id) { draft = kept.text; draftFiles = kept.files }
            let id = info.id
            following = Task { [weak self] in
                for await message in client().recordEvents(id: id) {
                    guard let self, !Task.isCancelled else { return }
                    frame(message.event, message.data)
                    self.took(message.event, message.data)
                }
            }
        }
        if info.status != "working" { stillNow() }
        // A terminal just turned to begins, with a session or not yet (lead #2539: agy and Codex have none before their
        // first message, and the pane spun for good); then the session the list or the record's stream names.
        let step = RecordFollow.step(newTerminal: newTerminal, told: toldSession, followed: session, followedHarness: harness,
                                     listed: info.agentSessionId, listedHarness: info.harness)
        if case .begin(let harness, let id) = step { begin(harness: harness, session: id) }
    }

    /// Follows an externally-occupied session in read-only live record mode (no PTY stream; polled while visible, `#6312`).
    func followReadOnly(harness: String, session id: String, client: @escaping () -> DaemonClient) {
        if staged { return }
        self.client = client
        if readOnly, terminal == nil, self.harness == harness, self.session == id { return }
        stop()
        readOnly = true
        begin(harness: harness, session: id)
    }

    /// Conditional ETag refresh (`304 Not Modified` is a no-op) used by read-only live polling (`#6312`).
    func refreshReadOnlyIfChanged() async {
        guard !staged, readOnly, let id = session else { return }
        let gen = readOnlyGen
        let harness = harness
        let version = recordVersion
        let fetchClient = client
        do {
            let answer = try await fetchClient().sessionRecord(harness: harness, id: id, unless: version)
            guard !Task.isCancelled, gen == readOnlyGen, readOnly, id == session else { return }
            if let answer {
                recordVersion = answer.version
                take(answer.value)
                refreshSubagents()
            } else if !loaded {
                loaded = true
            }
        } catch {
            guard !Task.isCancelled, gen == readOnlyGen, readOnly, id == session else { return }
            if !loaded { loaded = true }
        }
    }

    /// Sets or clears a transient error banner above the dock.
    func setError(_ message: String?) {
        error = message
    }

    /// Invalidates any in-flight `earlier()` pagination request when the timeline resets or is replaced (`#8141`).
    private func invalidateEarlier() {
        pageEpoch &+= 1
        earlierToken &+= 1
        earlierTask?.cancel()
        earlierTask = nil
        loadingEarlier = false
    }

    /// The record of `session` from its start: what was shown of another is gone.
    private func begin(harness: String, session id: String?) {
        self.harness = harness
        session = id
        recordVersion = nil
        readOnlyGen += 1
        invalidateEarlier()
        items = []; plan = []; usage = nil; mode = nil; more = false; cursor = 0; error = nil; effortAsked = nil; start = nil
        openFiles = []; diffs = [:]
        fetchedSubagents = []; openSubagentId = nil; openSubagentScope = .running(pinnedIds: []); subagentsVersion = nil; subagentsFetchGen += 1
        subagentsTask?.cancel(); subagentsTask = nil
        loaded = session == nil
        // What was being read was of the record before: let go, and this one read at once (review #2552).
        reads.restart()
        refresh()
        refreshSubagents()
    }

    func stop() {
        if !staged, let terminal { Self.kept[terminal] = draft.isEmpty && draftFiles.isEmpty ? nil : (draft, draftFiles) }
        following?.cancel()
        following = nil
        subagentsTask?.cancel()
        subagentsTask = nil
        subagentsFetchGen += 1
        subagentsVersion = nil
        recordVersion = nil
        readOnlyGen += 1
        readOnly = false
        invalidateEarlier()
        reads.restart()
        terminal = nil
        session = nil
        toldSession = nil
        items = []; plan = []; usage = nil; mode = nil; more = false; cursor = 0; loaded = false; error = nil; start = nil
        activity = nil; subagents = []; fetchedSubagents = []; openSubagentId = nil; openSubagentScope = .running(pinnedIds: []); activitySince = nil; modelNow = nil; effortAsked = nil; modeNow = nil; suggestion = nil; meter = nil; daybreakNow = nil
        progress = nil; retry = nil; sent = []; choices = nil; notices = []
        writingTimer?.cancel(); writingTimer = nil; writing = nil; writingDone = false
        draft = ""
        draftFiles = []
        insert = nil
        openFiles = []; diffs = [:]
    }

    /// What the run of work `work` changed, read again (it may still be going).
    func loadChanges(work: String) async {
        guard !staged, let id = session else { return }
        let files = (try? await client().sessionChanges(harness: harness, id: id, work: work)) ?? []
        guard id == session else { return }
        if diffs[work] != files { diffs[work] = files }
    }

    private func took(_ event: String, _ data: String) {
        switch TerminalRecordEvent.decode(event: event, data: data) {
        case .activity(let now, let agents):
            if now != activity { activity = now; activitySince = Date() }
            if subagents != agents {
                subagents = agents
                absorbRunningSubagentsIntoScope()
                refreshSubagents()
            }
        case .progress(let now):
            if progress != now { progress = now }
        case .retry(let now):
            if retry != now { retry = now }
        case .sent(let replies):
            if sent != replies { sent = replies }
        case .choices(let now):
            if choices != now { choices = now }
        case .notices(let now):
            if notices != now { notices = now }
        case .record(_, let named):
            // Another session (a `/clear`, another one resumed): followed now, not when the list next says so.
            if let named { toldSession = named }
            if let named, named != session { begin(harness: harness, session: named) } else { refresh() }
        case .model(let model):
            modelNow = model
        case .mode(let mode):
            modeNow = mode
        case .suggestion(let text):
            suggestion = text
        case .meter(let now):
            if meter != now { meter = now }
        case .daybreak(let on):
            daybreakNow = on
        case .writing(let now):
            writes(now)
        case nil:
            // A turn began or ended: its clock starts over, and what the record holds may have moved on.
            if event == "status" { activitySince = Date(); refresh() }
        }
    }

    /// The questions its last answer still asks (Codex), for the screen to offer.
    var openQuestions: [RecordQuestion] { SessionRecord.openQuestions(items: items, sent: sent) }

    /// Dismisses the transient above-composer error banner (`#5617`).
    func dismissError() {
        error = nil
    }

    /// One of the answers a question offers, sent as your reply.
    func answer(_ option: String) {
        guard let terminal, !sending else { return }
        sending = true
        let client = client
        Task { [weak self] in
            defer { self?.sending = false }
            do { try await client().typeIntoTerminal(id: terminal, text: option); self?.error = nil }
            catch { self?.error = (error as? DaemonError)?.reason ?? error.localizedDescription }
        }
    }

    /// A row of the list on the agent's own screen, taken as the terminal would take it.
    func choose(_ pick: Int) {
        guard let terminal, let option = choices?.options[safe: pick] else { return }
        let client = client
        Task { [weak self] in
            do { try await client().chooseOnTerminal(id: terminal, pick: pick, label: option.label); self?.error = nil }
            catch { self?.error = (error as? DaemonError)?.reason ?? error.localizedDescription }
        }
    }

    /// What the pane shows: the record's items from the earliest it has opened, and at their end what was sent and is
    /// not in them yet.
    /// The notice that says it tries again stands on the working row instead while `retry` does.
    func shown(working: Bool) -> [RecordItem] {
        SessionRecord.shown(items: items, start: start, notices: (retry == nil ? notices : notices.filter { $0.id != "trouble" }).filter { $0.id != "setup" }, sent: sent, working: working)
    }

    /// There is more before what is shown: held here, or with the service.
    var earlierWaits: Bool { more || SessionRecord.shownFrom(items: items, start: start) > 0 }

    private func stillNow() {
        if progress != nil { progress = nil }
        if retry != nil { retry = nil }
        if activity != nil { activity = nil }
        if !subagents.isEmpty {
            subagents = []
            refreshSubagents()
        } else if openSubagentId != nil || fetchedSubagents.contains(where: { $0.status == .running }) {
            refreshSubagents()
        }
    }

    /// The latest page. Asked for again while one is on its way, it is read once more after that one; a reading of the
    /// session before is let go (`reads`).
    func refresh() {
        guard let id = session else { return }
        let harness = harness, client = client
        reads.ask { [weak self] current in
            do {
                let page = try await client().sessionRecord(harness: harness, id: id)
                guard let self, current(), id == self.session else { return }
                self.take(page)
            } catch {
                guard let self, current(), id == self.session else { return }
                // Not listed yet (a session seconds old) reads as an empty record, not as an error.
                if !self.loaded { self.loaded = true }
            }
        }
    }

    /// What it is writing now; nil: the part is done, kept until the record has it.
    private func writes(_ now: AgentWriting?) {
        writingTimer?.cancel()
        writingTimer = nil
        if let now {
            writingDone = false
            if writing != now { writing = now }
            return
        }
        guard writing != nil else { return }
        writingDone = true
        writingTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.writingKeep)
            guard !Task.isCancelled, let self, self.writingDone else { return }
            self.writing = nil
            self.writingDone = false
        }
    }

    private func take(_ page: SessionRecord) {
        // The part that was being written is in the record now: its last answer begins as it did.
        if writingDone, let w = writing, SessionRecord.holds(page.items, written: w.text) { writingTimer?.cancel(); writingTimer = nil; writing = nil; writingDone = false }
        if plan != page.plan { plan = page.plan }
        // The record names a level of its own again (changed on the agent's own screen): that is the one in force.
        if usage?.effort != page.usage?.effort, usage != nil { effortAsked = nil }
        if usage != page.usage { usage = page.usage }
        if mode != page.mode { mode = page.mode }
        let prevItems = items
        let (next, replaced) = SessionRecord.merged(held: items, page: page.items)
        let itemsChanged = items != next
        if itemsChanged {
            let kept = SessionRecord.shownStart(items: items, start: start, atEnd: atEnd)
            if start != kept { start = kept }
            items = next
        }
        if replaced {
            let paginationChanged = itemsChanged || cursor != page.cursor || more != page.more
            // An active turn updating the latest item in place on the first tail window (`earliest == first`,
            // same offset/id/at/kind, non-shrinking, same cursor/more) is NOT a rewind/reset (#8168, #8178).
            let sameTailWindow = prevItems.first?.offset != nil
                && prevItems.first?.offset == page.items.first?.offset
                && prevItems.first?.id == page.items.first?.id
                && prevItems.first?.at == page.items.first?.at
                && prevItems.first?.kind == page.items.first?.kind
                && page.items.count >= prevItems.count
                && cursor == page.cursor
                && more == page.more
            cursor = page.cursor
            more = page.more
            if let currentStart = start, !items.contains(where: { $0.id == currentStart }) {
                start = nil
            }
            if paginationChanged && !sameTailWindow {
                invalidateEarlier()
            }
        }
        loaded = true
        error = nil
        if !subagents.isEmpty || !fetchedSubagents.isEmpty || openSubagentId != nil
            || page.items.contains(where: { $0.kind == .work && $0.steps.contains(where: { $0.kind == .agent }) }) {
            refreshSubagents()
        }
    }

    /// What is before the earliest shown: what the pane holds first, then the service's page before that.
    func earlier() {
        if let before = SessionRecord.shownEarlier(items: items, start: start) { start = before; return }
        guard let id = session, more, !loadingEarlier else { return }
        loadingEarlier = true
        let harness = harness, client = client, before = cursor
        let epoch = pageEpoch
        earlierToken &+= 1
        let token = earlierToken
        earlierTask?.cancel()
        earlierTask = Task { [weak self] in
            defer {
                if let self, self.earlierToken == token {
                    self.loadingEarlier = false
                    self.earlierTask = nil
                }
            }
            guard let page = try? await client().sessionRecord(harness: harness, id: id, limit: 80, before: before),
                  !Task.isCancelled,
                  let self,
                  epoch == self.pageEpoch,
                  id == self.session,
                  harness == self.harness,
                  before == self.cursor,
                  self.more else { return }
            let known = Set(self.items.map(\.id))
            self.items = page.items.filter { !known.contains($0.id) } + self.items
            self.start = self.items.first?.id
            self.cursor = page.cursor
            self.more = page.more
        }
    }

    // MARK: replying

    func focusReply() { focusRequests += 1 }

    var canSend: Bool { !sending && terminal != nil && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The reply typed into the terminal as it is and entered, as the keyboard would; each file's path where its
    /// placeholder stands, as a terminal types a file dragged onto it (a picture's path is a picture to the agent).
    private struct PendingUpload: Sendable {
        let token: String
        let name: String
        let isImage: Bool
        let path: String?
        let pasted: DispatchUploadFile?
    }

    func send() {
        guard canSend, let terminal else { return }
        let text = draft
        let files = draftFiles.filter { text.contains($0.token) }
        sending = true
        let client = client()
        let cache = attachmentCache
        let remote = client.isRemote
        let pathFiles = files.filter { !remote || $0.onNode }.compactMap { file in file.path.map { TerminalReplyFile(token: file.token, path: $0) } }
        let pending = files
            .filter { (remote && !$0.onNode) || $0.path == nil }
            .map { PendingUpload(token: $0.token, name: $0.name, isImage: $0.isImage, path: $0.path, pasted: $0.pasted) }
        Task { [weak self] in
            defer { self?.sending = false }
            do {
                // On this Mac a file is named by its path; another node cannot read this Mac's disk, so there every
                // file of this Mac's is sent (reusing cached attachments when unchanged, #5378) — while one from that
                // node's own Files column is named by its path there (docs/files-v0.md §4).
                let uploadFiles: [TerminalUploadAttachment]
                if pending.isEmpty {
                    uploadFiles = []
                } else {
                    uploadFiles = try await Task.detached {
                        try pending.map { TerminalUploadAttachment(token: $0.token, file: try Self.upload($0)) }
                    }.value
                }
                try await client.typeIntoTerminalWithReuse(id: terminal, text: text, pathFiles: pathFiles, uploadFiles: uploadFiles, cache: cache)
                guard let self else { return }
                if self.draft == text { self.draft = ""; self.draftFiles = []; self.hinting?.cancel(); self.closeHints() }
                self.suggestion = nil   // it was for the message before this one
                self.error = nil
            } catch {
                self?.error = (error as? DaemonError)?.reason ?? error.localizedDescription
            }
        }
    }

    // MARK: what the box offers

    /// The reply's text or its caret changed: what it asks for now.
    func typing(_ text: String, caret: Int) {
        hinting?.cancel()
        guard let terminal, !staged else { return }
        if text == hintsPutAway { return closeHints() }
        hintsPutAway = nil
        switch ReplyHints.ask(text: text, caret: caret, harness: harness) {
        case nil:
            closeHints()
        case .mark(let mark):
            hints = []; hintPick = 0
            hintMark = mark
        case .commands(let typed):
            hintMark = nil
            let range = NSRange(location: 0, length: caret)
            let rows = { (all: [SlashCommand]) in
                ReplyHints.matching(typed, in: all).map { c in
                    ReplyHintRow(kind: .command, title: c.name, detail: c.description, tag: c.source == "builtin" ? nil : c.source, range: range, typed: ReplyHints.typed(command: c))
                }
            }
            if let commands, commands.terminal == terminal { return offer(rows(commands.all)) }
            let client = client
            hinting = Task { [weak self] in
                guard let all = try? await client().terminalCommands(id: terminal), !Task.isCancelled, let self else { return }
                self.commands = (terminal, all)
                self.offer(rows(all))
            }
        case .files(let query, let at):
            hintMark = nil
            let range = NSRange(location: at, length: caret - at)
            let harness = harness, client = client
            hinting = Task { [weak self] in
                // Not a request per key: the list is asked for once the typing has paused a moment.
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled, let files = try? await client().terminalFiles(id: terminal, query: query), !Task.isCancelled else { return }
                self?.offer(files.prefix(ReplyHints.shown).map { path in
                    let parts = ReplyHints.parts(of: path)
                    return ReplyHintRow(kind: .file, title: parts.name, detail: parts.folder, range: range, typed: ReplyHints.typed(file: path, harness: harness))
                })
            }
        }
    }

    private func offer(_ rows: [ReplyHintRow]) {
        if rows != hints { hints = rows }
        hintPick = min(hintPick, max(0, rows.count - 1))
    }

    private func closeHints() {
        if !hints.isEmpty { hints = [] }
        if hintMark != nil { hintMark = nil }
        hintPick = 0
    }

    /// A key while the list is open: ↑ ↓ move, tab or return takes the row picked, esc puts the list away. False: the
    /// key is the field's own.
    func hintKey(_ key: ComposeKey) -> Bool {
        guard !hints.isEmpty else {
            if key == .escape, hintMark != nil { hintsPutAway = draft; closeHints(); return true }
            // What it offers as your next message, in the empty box: tab writes it in, yours to change or send.
            if key == .tab, draft.isEmpty, let suggestion {
                replace = ReplaceRequest(range: NSRange(location: 0, length: 0), text: suggestion)
                return true
            }
            return false
        }
        switch key {
        case .up: hintPick = (hintPick + hints.count - 1) % hints.count
        case .down: hintPick = (hintPick + 1) % hints.count
        case .tab, .enter: take(hints[min(hintPick, hints.count - 1)])
        case .escape: hintsPutAway = draft; closeHints()
        }
        return true
    }

    func take(_ row: ReplyHintRow) {
        hinting?.cancel()
        replace = ReplaceRequest(range: row.range, text: row.typed)
        closeHints()
        focusRequests += 1
    }

    // MARK: the reply's files

    /// Home directory root used when classifying macOS app-sandbox paths (overridable in unit tests, `#5620`).
    @ObservationIgnored var sandboxHome: String = NSHomeDirectory()

    /// Files from this Mac's disk (dragged in, `Files…`, copied in Finder): offered to the pane, which asks about one
    /// that may hold a password (docs/files-v0.md §4), then kept for the reply, their placeholders typed where the caret
    /// is. Non-sensitive app-sandbox container files (e.g. WeChat) are read immediately while drag permissions are active
    /// and staged in-memory (`pasted:`) so `send()` copies them into readable terminal attachment storage (`#5620`).
    func attach(urls: [URL]) {
        attach(urls: urls, fallbackImage: nil)
    }

    func attach(urls: [URL], fallbackImage: (() -> DispatchUploadFile?)?) {
        guard terminal != nil else { return }
        let remote = client().isRemote
        var picks: [FilesPick] = []
        var unreadableSandbox: [String] = []
        var problems: [String] = []
        var stagedSandboxCount = 0

        for url in urls where url.isFileURL {
            let path = url.standardizedFileURL.path
            let name = url.lastPathComponent
            let sensitive = FilesSensitive.reason(path, home: sandboxHome) != nil

            if AppContainerPath.needsLocalCopy(path, home: sandboxHome) {
                if sensitive {
                    // Never read a sensitive file before user confirmation.
                    picks.append(FilesPick(path: path, name: name, folder: SandboxFileReader.isDirectory(url), sensitive: true, onNode: !remote))
                    continue
                }
                switch SandboxFileReader.readImmediately(url, maxBytes: DispatchUploadFile.maxFileBytes) {
                case .directory:
                    picks.append(FilesPick(path: path, name: name, folder: true, sensitive: false, onNode: !remote))
                case .data(let data, let mime, let fileName):
                    stagedSandboxCount += 1
                    let uploadFile = DispatchUploadFile(name: fileName, type: mime, data: data)
                    picks.append(FilesPick(path: path, name: fileName, folder: false, sensitive: false, onNode: false, staged: uploadFile))
                case .tooLarge(let fileName):
                    problems.append("\(fileName) 超过 50 MB")
                case .unreadable(let fileName):
                    unreadableSandbox.append(fileName)
                }
            } else {
                var folder: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &folder) else {
                    problems.append("\(name) 无法读取")
                    continue
                }
                picks.append(FilesPick(path: path, name: name, folder: folder.boolValue, sensitive: sensitive, onNode: !remote))
            }
        }

        if !unreadableSandbox.isEmpty {
            if stagedSandboxCount == 0, let picture = fallbackImage?() {
                if picture.data.count <= DispatchUploadFile.maxFileBytes {
                    picks.append(FilesPick(path: "", name: picture.name, folder: false, sensitive: false, onNode: false, staged: picture))
                } else {
                    problems.append("图片超过 50 MB")
                }
            } else {
                problems.append(contentsOf: unreadableSandbox.map { "\($0) 无法读取" })
            }
        }

        if !problems.isEmpty { error = problems.joined(separator: "；") }
        guard !picks.isEmpty else { return }
        if let onFiles { return onFiles(picks) }
        if picks.contains(where: \.sensitive) {
            // No pane to ask over (a terminal's own window): the window's alert.
            Task { [weak self] in
                let kept = Set(await FilesAsking.kept(picks.map { URL(fileURLWithPath: $0.path) }).map(\.path))
                self?.attach(picks: picks.filter { !$0.sensitive || kept.contains($0.path) })
            }
        } else {
            attach(picks: picks)
        }
    }

    /// The pane's hand: what is offered goes through it (the question), then comes back to `attach(picks:)`.
    @ObservationIgnored var onFiles: (([FilesPick]) -> Void)?

    /// Files kept for the reply (the Files column's, or this Mac's once offered): their placeholders typed at the caret.
    func attach(picks: [FilesPick]) {
        guard terminal != nil else { return }
        var tokens: [String] = []
        for pick in picks {
            if let staged = pick.staged {
                if draftFiles.contains(where: { $0.pasted == staged }) { continue }
                let thumbnail = pick.image ? RecordPictureStore.image(staged.data, side: 104) : nil
                guard let token = add(name: staged.name, image: pick.image, thumbnail: thumbnail, path: nil, pasted: staged,
                                      onNode: false, sensitive: pick.sensitive) else { break }
                tokens.append(token)
                continue
            }
            if !pick.folder && AppContainerPath.needsLocalCopy(pick.path, home: sandboxHome) {
                switch SandboxFileReader.readImmediately(URL(fileURLWithPath: pick.path), maxBytes: DispatchUploadFile.maxFileBytes) {
                case .data(let data, let mime, let fileName):
                    let uploadFile = DispatchUploadFile(name: fileName, type: mime, data: data)
                    if draftFiles.contains(where: { $0.pasted == uploadFile }) { continue }
                    let thumbnail = pick.image ? RecordPictureStore.image(data, side: 104) : nil
                    guard let token = add(name: fileName, image: pick.image, thumbnail: thumbnail, path: nil, pasted: uploadFile,
                                          onNode: false, sensitive: pick.sensitive) else { break }
                    tokens.append(token)
                    continue
                case .tooLarge(let fileName):
                    error = "\(fileName) 超过 50 MB"
                    continue
                case .unreadable(let fileName):
                    error = "\(fileName) 无法读取"
                    continue
                case .directory:
                    break
                }
            }
            if draftFiles.contains(where: { $0.path == pick.path }) { continue }
            let thumbnail = pick.image && pick.onNode && !client().isRemote ? RecordPictureStore.image(url: URL(fileURLWithPath: pick.path), side: 104) : nil
            guard let token = add(name: pick.name + (pick.folder ? "/" : ""), image: pick.image, thumbnail: thumbnail, path: pick.path, pasted: nil,
                                  onNode: pick.onNode && client().isRemote, sensitive: pick.sensitive) else { break }
            tokens.append(token)
        }
        type(tokens)
    }

    /// `Paste Image` (⌘V with files or a picture on the clipboard).
    func pasteFromClipboard() {
        pasteFromClipboard(from: .general)
    }

    func pasteFromClipboard(from board: NSPasteboard) {
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return attach(urls: urls, fallbackImage: { DispatchModel.pastedImage(board) })
        }
        guard terminal != nil else { return }
        guard let picture = DispatchModel.pastedImage(board) else { error = "剪贴板中无图片"; return }
        guard picture.data.count <= DispatchUploadFile.maxFileBytes else { error = "图片超过 50 MB"; return }
        guard let token = add(name: picture.name, image: true, thumbnail: RecordPictureStore.image(picture.data, side: 104), path: nil, pasted: picture) else { return }
        type([token])
    }

    /// A reply's file as what is sent: the picture off the clipboard, or the file read from this Mac's disk (a folder
    /// cannot be sent).
    private nonisolated static func upload(_ file: PendingUpload) throws -> DispatchUploadFile {
        if let pasted = file.pasted { return pasted }
        guard let path = file.path else { throw DaemonError.unreachable("\(file.name) 无法读取") }
        var folder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &folder), !folder.boolValue else {
            throw DaemonError.http(status: 400, message: "\(file.name) 是文件夹，无法发送到另一个节点")
        }
        guard let data = FileManager.default.contents(atPath: path) else { throw DaemonError.unreachable("\(file.name) 无法读取") }
        guard data.count <= DispatchUploadFile.maxFileBytes else { throw DaemonError.http(status: 400, message: "\(file.name) 超过 50 MB") }
        return DispatchUploadFile(name: file.name, type: file.isImage ? "image/*" : "application/octet-stream", data: data)
    }

    /// `Files…`: the system's open panel, several files or folders.
    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Attach"
        guard panel.runModal() == .OK else { return }
        attach(urls: panel.urls)
    }

    /// Takes a file out, its placeholder with it.
    func remove(_ file: DraftFile) {
        draftFiles.removeAll { $0.id == file.id }
        draft = TerminalDraft.remove(file.token, from: draft)
    }

    /// A placeholder deleted from the box: its file goes too.
    func keepDraftFiles() {
        // What was just added is typed into the box a moment later: it is not gone.
        let waiting = Set(insert?.tokens ?? [])
        let kept = draftFiles.filter { draft.contains($0.token) || waiting.contains($0.token) }
        if kept.count != draftFiles.count { draftFiles = kept }
        if !waiting.isEmpty, waiting.allSatisfy({ draft.contains($0) }) { insert = nil }
    }

    private func add(name: String, image: Bool, thumbnail: NSImage?, path: String?, pasted: DispatchUploadFile?, onNode: Bool = false, sensitive: Bool = false) -> String? {
        guard draftFiles.count < TerminalDraft.maxFiles else { error = "每次最多 \(TerminalDraft.maxFiles) 个附件"; return nil }
        let number = (draftFiles.map(\.number).max() ?? 0) + 1
        let token = TerminalDraft.token(image: image, number: number)
        var file = DraftFile(token: token, number: number, isImage: image, name: name, thumbnail: thumbnail, path: path, pasted: pasted)
        file.onNode = onNode
        file.sensitive = sensitive
        draftFiles.append(file)
        return token
    }

    private func type(_ tokens: [String]) {
        guard !tokens.isEmpty else { return }
        error = nil
        insert = InsertRequest(text: "", tokens: tokens)
        focusReply()
    }

    // MARK: its model, how hard it thinks

    /// Another model for the Claude Code in the terminal, while it rests (it keeps it as the default for new sessions).
    func setModel(_ id: String) {
        guard let terminal, !changing else { return }
        changing = true
        let client = client
        Task { [weak self] in
            defer { self?.changing = false }
            do {
                try await client().setTerminalModel(id: terminal, model: id)
                self?.error = nil
            } catch {
                self?.error = Self.refused(error, busy: "它正在工作或等待回答，结束后再切换模型。")
            }
        }
    }

    /// Another way of asking for the Claude Code in the terminal, while it rests: the service presses its ⇧Tab until its
    /// screen names the mode. A mode this session does not offer (skipping permissions in one started without it) is
    /// said as such.
    func setMode(_ raw: String, name: String) {
        guard let terminal, !changing else { return }
        changing = true
        let client = client
        Task { [weak self] in
            defer { self?.changing = false }
            do {
                let reached = try await client().setTerminalMode(id: terminal, mode: raw)
                self?.modeNow = reached
                self?.error = nil
            } catch {
                if case .http(status: 400, message: _)? = error as? DaemonError {
                    self?.error = "这个会话不能切到 \(name)：它启动时没有开放这种方式。"
                } else {
                    self?.error = Self.refused(error, busy: "它正在工作或等待回答，结束后再切换。")
                }
            }
        }
    }

    /// Codex's Daybreak switch turned (docs/simple-view-v0.md §5.8): the service types Codex's own command and waits
    /// until Codex says so, which takes a moment.
    func setDaybreak(_ on: Bool) {
        guard let terminal, !changing else { return }
        changing = true
        let client = client
        Task { [weak self] in
            defer { self?.changing = false }
            do {
                self?.daybreakNow = try await client().setTerminalDaybreak(id: terminal, on: on)
                self?.error = nil
            } catch {
                self?.error = Self.refused(error, busy: "Codex 没有切换：它正在等待回答，或它的屏幕上写着原因。")
            }
        }
    }

    /// Another thinking level for it (it takes one while it works too: the next request of the turn runs at it).
    func setEffort(_ level: String) {
        guard let terminal, !changing else { return }
        changing = true
        let was = effortAsked
        effortAsked = level
        let client = client
        Task { [weak self] in
            defer { self?.changing = false }
            do {
                try await client().setTerminalEffort(id: terminal, effort: level)
                self?.error = nil
            } catch {
                self?.effortAsked = was
                self?.error = Self.refused(error, busy: "它正在等待回答，回答后再调整。")
            }
        }
    }

    /// Why a change was not made, as the page says it: the service's 409 (the agent is busy — the menu and the slider
    /// say so beforehand, this is for the moment in between) in the page's own words, anything else as the service put it.
    private static func refused(_ error: Error, busy: String) -> String {
        if case .http(status: 409, message: _)? = error as? DaemonError { return busy }
        let reason = (error as? DaemonError)?.reason ?? error.localizedDescription
        return RecordDisplay.refusal(reason) ?? reason
    }

    /// Types a command of the agent's own (`/model`): its picker opens on its screen.
    func type(command: String) {
        guard let terminal else { return }
        let client = client
        Task { [weak self] in
            do { try await client().typeIntoTerminal(id: terminal, text: command) } catch { self?.error = (error as? DaemonError)?.reason ?? error.localizedDescription }
        }
    }

    /// While it works: stop it (esc, as in the terminal).
    func interrupt() {
        guard let terminal else { return }
        let client = client
        Task { try? await client().terminalKeys(id: terminal, ["esc"]) }
    }

    #if DEBUG
    /// The design preview's: a record from made-up work, without a service.
    func stage(terminal: TerminalInfo, items: [RecordItem], plan: [PlanEntry], usage: RecordUsage?, mode: String?, activity: TerminalActivity?, since: Date?,
               progress: TurnProgress? = nil, sent: [SentReply] = [], choices: ScreenChoices? = nil, retry: TerminalRetry? = nil) {
        following?.cancel()
        following = nil
        staged = true
        readOnly = false
        self.terminal = terminal.id
        harness = terminal.harness
        session = terminal.agentSessionId ?? "preview"
        self.items = items
        self.plan = plan
        self.usage = usage
        self.mode = mode
        self.activity = activity
        activitySince = since
        self.progress = progress
        self.retry = retry
        self.sent = sent
        self.choices = choices
        more = true
        loaded = true
    }

    /// The design preview's: a read-only externally-occupied session record (`#6312`).
    func stageReadOnly(session: SessionSummary, items: [RecordItem], plan: [PlanEntry] = [], usage: RecordUsage? = nil) {
        following?.cancel()
        following = nil
        staged = true
        readOnly = true
        self.terminal = nil
        harness = session.harness
        self.session = session.sessionId
        self.items = items
        self.plan = plan
        self.usage = usage
        self.mode = session.mode
        activity = nil
        activitySince = nil
        progress = nil
        retry = nil
        sent = []
        choices = nil
        more = false
        loaded = true
    }

    /// The probe's: the record as a read would leave it now.
    func stageItems(_ items: [RecordItem], loaded: Bool = true, session: String? = "preview", activity: TerminalActivity? = nil) {
        self.session = session
        let kept = SessionRecord.shownStart(items: self.items, start: start, atEnd: atEnd)
        if start != kept { start = kept }
        self.items = items
        self.loaded = loaded
        self.activity = activity
        if activity == nil { activitySince = nil }
    }

    /// The design preview's: what it offers as the next message.
    func stageSuggestion(_ text: String?) { suggestion = text }

    /// The design preview's: transient dock error shown above the reply box (`#5617`).
    func stageError(_ message: String?) { error = message }

    /// The design preview's: what the agent's screen said to commands (user #940: pi's, before and after).
    func stageNotices(_ now: [ScreenNotice]) { notices = now }
    /// The design preview's: what its status line said (docs/simple-view-v0.md §5.25), and the record's usage beside it.
    func stageMeter(_ now: TerminalMeter?, usage: RecordUsage? = nil) { meter = now; if let usage { self.usage = usage } }

    /// The design preview's: what it is writing now.
    func stageWriting(_ now: AgentWriting?) { writing = now }

    /// The design preview's: the box offering rows for what is typed.
    func stageHints(_ rows: [ReplyHintRow], pick: Int = 0, mark: ReplyHints.Mark? = nil) {
        hints = rows
        hintPick = pick
        hintMark = mark
    }

    /// The design preview's: the side with a file open on its diff.
    func stageChanges(_ diffs: [String: [FileDiff]], open: Set<String>) {
        self.diffs = diffs
        openFiles = open
    }

    /// The design preview's: a reply being written, with files.
    func stageDraft(_ text: String, files: [(name: String, thumbnail: NSImage?)]) {
        draftFiles = files.enumerated().map { n, file in
            let image = TerminalDraft.isImage(name: file.name)
            return DraftFile(token: TerminalDraft.token(image: image, number: n + 1), number: n + 1, isImage: image, name: file.name, thumbnail: file.thumbnail, path: "/tmp/\(file.name)", pasted: nil)
        }
        draft = text
    }

    /// The design preview's: staged subagent summaries, live list, transcripts, and optional open modal id/scope (`#5887`, `#5984`).
    func stageSubagents(
        _ fetched: [SubagentSummary],
        live: [TerminalSubagent] = [],
        records: [String: SubagentRecordResponse] = [:],
        open: String? = nil,
        scope: SubagentModalScope? = nil
    ) {
        fetchedSubagents = fetched
        subagents = live
        stagedSubagentRecords = records
        openSubagentId = open
        if let scope {
            openSubagentScope = scope
        } else if let open {
            openSubagentScope = .running(pinnedIds: Set(runningSubagents.map(\.id)).union([open]))
        } else {
            openSubagentScope = .running(pinnedIds: [])
        }
    }
    #endif
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

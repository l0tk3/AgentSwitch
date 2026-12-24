import Foundation
import Observation

public extension RoomSettings.SafeguardRewind {
    /// The choice's name (ui-v0 §7: short words in English).
    var word: String {
        switch self {
        case .stop: "After Stop"
        case .fallback: "On Fallback"
        }
    }

    /// What it does, the phone's words too.
    var says: String {
        switch self {
        case .stop: "群成员的 Claude Code 被 safeguard 拦下这一轮之后，退回到它在回的那条群消息之前，那条消息不再送给它（默认）"
        case .fallback: "群成员的 Claude Code 一因 safeguard 自动换模型，就停下并退回到它在回的那条群消息之前，用换之前的模型接着做；换不了模型的照旧在拦下之后退回"
        }
    }
}

/// Wait for Unsent Text: its words (lead #4153), the switch's and the line under it as it is.
public enum HoldForDraft {
    public static let title = "Wait for Unsent Text"

    public static func says(_ on: Bool) -> String {
        on ? "Messages wait while an agent's input box has text you haven't sent."
           : "Messages are typed in right away, and text you haven't sent goes out with them. An unsent / command still holds them."
    }
}

/// Reduce Interruptions (#5424): global default for reducing @you mentions in channels.
public enum QuietMentions {
    public static let title = "Reduce Interruptions"
    public static let says = "Only @you for major decisions, blockers, or direct replies. Individual channels can override this."
}

/// A change to one of a node's rooms' settings.
public enum RoomSettingChange: Equatable, Sendable {
    case rewind(RoomSettings.SafeguardRewind)
    case holdForDraft(Bool)
    case quietMentions(Bool)
}

/// The rooms' settings of a node ("" this Mac) as Settings › Channels shows and sets them (lead #2493: where the phone
/// has them, Settings › Rooms), kept by the app past the page that shows them: a page made anew still knows a change on
/// its way (as the phone's, review #2331). What comes back is taken only while its node is the one shown and nothing
/// was asked of that node since (review #2302, #2303); one change at a time on a node, waited for by that node's next
/// reading (review #2304, #2317). A service from before them (404) has none: `unsupported`; any other failure is said.
@MainActor @Observable
public final class RoomSettingsHolder {
    /// As last read or set on the node shown; nil: not yet, or not to be.
    public private(set) var settings: RoomSettings?
    /// The node's service has none (404).
    public private(set) var unsupported = false
    /// What went wrong reading or setting them; gone once either works.
    public private(set) var problem: String?
    /// Each node's change on its way, and the way it goes.
    private var changing: [String: (to: RoomSettingChange, task: Task<Void, Never>)] = [:]
    /// The node shown.
    public private(set) var shown: String?
    /// Each node's asking, counted up as it is read or set: an answer to one before is not taken.
    @ObservationIgnored private var asked: [String: Int] = [:]
    /// The design preview's: nothing asked of a service.
    @ObservationIgnored private var demoing = false

    public init() {}

    /// The way being set on the node shown, till it answers — one asked before it was left and come back to included.
    public var setting: RoomSettings.SafeguardRewind? {
        if case .rewind(let to)? = shown.flatMap({ changing[$0]?.to }) { return to }
        return nil
    }
    /// The choice shown: the one on its way, else the one read.
    public var picked: RoomSettings.SafeguardRewind? { setting ?? settings?.safeguardRewind }
    /// Wait for Unsent Text as shown: the one on its way, else the one read; nil from a service from before it.
    public var holdForDraft: Bool? {
        if case .holdForDraft(let to)? = shown.flatMap({ changing[$0]?.to }) { return to }
        return settings?.holdForDraft
    }
    /// Reduce Interruptions as shown: the one on its way, else the one read; nil until read.
    public var quietMentions: Bool? {
        if case .quietMentions(let to)? = shown.flatMap({ changing[$0]?.to }) { return to }
        return settings?.quietMentions
    }
    /// A change on its way on the node shown: every choice waits for its answer, one change at a time.
    public var saving: Bool { shown.flatMap { changing[$0] } != nil }

    /// What is shown is node `node`'s: nothing of another's.
    public func show(_ node: String) {
        guard shown != node else { return }
        shown = node
        guard !demoing else { return }
        settings = nil
        unsupported = false
        problem = nil
    }

    /// Read from node `node` with `read`, after any change on its way to it: what it answers then is what is there.
    /// Read again whenever its page is seen again (review #2521: closed, changed on the phone, opened — still the old
    /// way); the node shown keeps what it shows meanwhile. A reading given up (its page gone) says nothing.
    public func load(_ node: String, read: @escaping @MainActor () async throws -> RoomSettings) async {
        show(node)
        guard !demoing else { return }
        await changing[node]?.task.value
        guard !Task.isCancelled, shown == node, changing[node] == nil else { return }
        let mine = next(node)
        do {
            let got = try await read()
            guard shown == node, asked[node] == mine else { return }
            settings = got
            unsupported = false
            problem = nil
        } catch {
            guard !Task.isCancelled, shown == node, asked[node] == mine else { return }
            settings = nil
            unsupported = Self.predates(error)
            problem = unsupported ? nil : Self.say(error)
        }
    }

    /// `rewind` set on node `node` with `write`, the node shown and nothing on its way to it.
    public func set(_ rewind: RoomSettings.SafeguardRewind, on node: String, write: @escaping @MainActor () async throws -> RoomSettings) {
        guard shown == node, changing[node] == nil, let now = settings, now.safeguardRewind != rewind else { return }
        if demoing { settings?.safeguardRewind = rewind; return }
        change(.rewind(rewind), on: node, write: write)
    }

    /// Wait for Unsent Text set on node `node` with `write`: the node shown, a service that has it, nothing on its way.
    public func setHoldForDraft(_ on: Bool, on node: String, write: @escaping @MainActor () async throws -> RoomSettings) {
        guard shown == node, changing[node] == nil, let now = settings?.holdForDraft, now != on else { return }
        if demoing { settings?.holdForDraft = on; return }
        change(.holdForDraft(on), on: node, write: write)
    }

    /// Reduce Interruptions set on node `node` with `write`: the node shown, loaded, nothing on its way.
    public func setQuietMentions(_ on: Bool, on node: String, write: @escaping @MainActor () async throws -> RoomSettings) {
        guard shown == node, changing[node] == nil, let now = settings?.quietMentions, now != on else { return }
        if demoing { settings?.quietMentions = on; return }
        change(.quietMentions(on), on: node, write: write)
    }

    private func change(_ to: RoomSettingChange, on node: String, write: @escaping @MainActor () async throws -> RoomSettings) {
        problem = nil
        let mine = next(node)
        let task = Task { [weak self] in
            let answer: Result<RoomSettings, Error>
            do { answer = .success(try await write()) } catch { answer = .failure(error) }
            guard let self else { return }
            self.changing[node] = nil
            guard self.shown == node, self.asked[node] == mine else { return }
            switch answer {
            case .success(let now):
                self.settings = now
                self.problem = nil
            case .failure(let error):
                self.problem = Self.say(error)
            }
        }
        changing[node] = (to, task)
    }

    /// The design preview's, with no service.
    public func demo(_ settings: RoomSettings) {
        demoing = true
        self.settings = settings
        unsupported = false
        problem = nil
    }

    /// The node to show: `node` while it is this Mac ("") or still paired, else this Mac (review #2522: a node taken out
    /// of the list stayed shown, and a pick went to it). One offline but still listed stays.
    public static func kept(_ node: String, among listed: [String]) -> String {
        node.isEmpty || listed.contains(node) ? node : ""
    }

    /// A service from before a route: 404, whether a route that took the path for another thing said why or not.
    public static func predates(_ error: Error) -> Bool {
        switch error as? DaemonError {
        case .notSupported?: true
        case .http(let status, _)?: status == 404
        default: false
        }
    }

    private static func say(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? String(describing: error) }

    private func next(_ node: String) -> Int {
        asked[node, default: 0] += 1
        return asked[node]!
    }
}

import Observation
/// Which Mac the app is on, as a count moved on at each change (review #1037 §5): an action takes its ticket before its
/// first wait, and what it brings back — a list, a widget's copy, an alert, an error, a page to open — is kept only
/// while the ticket is still the one now. A Mac's answer coming late, after another was chosen, goes nowhere.
@MainActor
@Observable
public final class MacTurn {
    public private(set) var ticket = 0

    public init() {}

    /// Another Mac: every ticket taken before is spent.
    public func next() { ticket += 1 }

    public func isNow(_ ticket: Int) -> Bool { ticket == self.ticket }
}

/// The Mac an action was begun on (lead #4187, review #4185): its API and the turn it had then. Every step of the
/// action — the questions in between, each request, what comes back — goes through this one, not through the Mac the
/// app is on by then: once another is chosen nothing more is sent, and a late answer or error goes nowhere.
@MainActor
public struct MacCall: Hashable {
    public let api: AgentSwitchAPI
    private let turn: MacTurn
    private let ticket: Int

    public init(_ api: AgentSwitchAPI, turn: MacTurn) {
        self.api = api
        self.turn = turn
        ticket = turn.ticket
    }

    public var isNow: Bool { turn.isNow(ticket) }

    /// Asks that Mac; nil when it is not the one now, before asking (nothing is sent) or by the time it answers.
    public func ask<T: Sendable>(_ work: (AgentSwitchAPI) async throws -> T) async -> Result<T, any Error>? {
        guard isNow else { return nil }
        let got: Result<T, any Error>
        do { got = .success(try await work(api)) } catch { got = .failure(error) }
        return isNow ? got : nil
    }

    public nonisolated static func == (a: MacCall, b: MacCall) -> Bool { a.turn === b.turn && a.ticket == b.ticket }
    public nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(turn))
        hasher.combine(ticket)
    }
}

/// One continuing of a session, from the tap to the terminal it opens: the Mac it was asked on and the request as it
/// stands — its profile, whether its old context may go along, its mode, fork and folder, each question's answer
/// changing just that (lead #4187; the profile was kept by the session's id alone, which another Mac could share).
@MainActor
public struct ResumeOperation: Equatable {
    public let call: MacCall
    public private(set) var request: ResumeTerminalRequest

    public init(call: MacCall, request: ResumeTerminalRequest) {
        self.call = call
        self.request = request
    }

    public func inMode(_ mode: String) -> ResumeOperation { with(request.changed(mode: mode)) }
    public func forked() -> ResumeOperation { with(request.changed(fork: true)) }
    public func inFolder(_ folder: String) -> ResumeOperation { with(request.continuing(in: folder)) }

    private func with(_ request: ResumeTerminalRequest) -> ResumeOperation { ResumeOperation(call: call, request: request) }

    /// Nil when another Mac was chosen: nothing sent, or its answer let go.
    public func run() async -> Result<ResumeOutcome, any Error>? {
        await call.ask { [request] api in try await api.resumeTerminal(request) }
    }
}

import AgentSwitchKit
import SwiftUI

// A member's turn on its card (#1045, as the Mac's thinking sheet, user #350: 这里有没有办法显示一个快捷的入口看思考过程，
// 然后网络失败的时候点一下重试): what it was last asked and all it did after — what it thought, the steps it took, what
// it said — and what it is at now, read again every two seconds while the card is up. A turn that failed says so, with
// Retry. On the card it is a few lines; tapped, its terminal's own page opens over the card, in the room (user #1522:
// every step in one row of the card's form could be neither tapped into nor scrolled to its end; #1525: a permission
// it waits for is answered there).

/// The card's This Turn: what it was last asked, the last thing it did, what it is doing now, and what waits for you.
struct SeatTurnSection: View {
    let model: RoomPageModel
    let seat: RoomSeat
    @Environment(AppModel.self) private var app
    /// Its last turn as read, with the session it is of (`TurnRead`): never shown under another session's terminal.
    @State private var read: TurnRead?
    @State private var info: TerminalInfo?
    @State private var problem: String?
    /// The last reading again failed: what is shown is from before (review #1205).
    @State private var stale: String?

    /// The failure shown, as the room says it and Retry gives it back; nil: it does not say when.
    /// Remote seats include their peer node identifier so RetryLedger keys never collide with local terminals (`#6229`).
    private var failureKey: RetryLedger.Key? {
        guard let terminal = seat.terminal, let at = seat.failedAt else { return nil }
        let node = seat.isRemote ? (seat.nodeId ?? seat.from) : nil
        return RetryLedger.Key(mac: model.mac, failure: RoomTurn.Failure(terminal: terminal, session: seat.failedSession?.id, at: at), node: node)
    }

    /// What became of a Retry on this failure, from this card or an earlier one (review #1238).
    private var pressed: RetryLedger.State? { failureKey.flatMap { app.rooms.retries.state($0) } }

    private var pressedSays: String? {
        switch pressed {
        case .unsure: seat.isRemote ? "可能已经重试，请稍候刷新查看。" : "可能已经重试，请先打开终端查看。"
        case .sent: "已重试。"
        case .refused(let why): why
        case .sending, nil: nil
        }
    }

    /// The turn read, while it is of the session its terminal is in now.
    private var shown: TurnRead? {
        guard let read, let info, read.isOf(harness: info.harness, session: info.agentSessionId) else { return nil }
        return read
    }
    private var turn: [RecordItem] { shown?.items ?? [] }
    private var working: Bool { !seat.elsewhere && info?.status == .working }
    /// The Mac's turn (`MacTurn`) when the card came up: once another Mac is chosen — or this one paired again —
    /// nothing more is read or sent from this card (review #1204).
    @State private var ticket: Int?

    private func live(_ ticket: Int?) -> Bool {
        guard let ticket else { return false }
        return app.rooms.turn.isNow(ticket) && app.profile?.fingerprint == model.mac
    }

    /// The connection to the Mac the card came up on; nil once that is not the one.
    private var api: AgentSwitchAPI? { live(ticket) ? app.api : nil }

    /// Retry can go: the Mac is still the one (the sample screens: shown as it would be, nothing sent).
    private var reachable: Bool {
        #if DEBUG
        if DemoRooms.isDemo { return true }
        #endif
        return api != nil
    }

    /// Its local terminal as last read (or as the list has it), while the Mac is the one the card came up on: its own page
    /// opens from here (user #1522, #1525). Always `nil` for remote seats (`#6229`).
    private var terminal: TerminalInfo? {
        guard !seat.isRemote, reachable, let id = seat.terminal else { return nil }
        if let info, info.id == id { return info }
        return app.terminals.terminals.first { $0.id == id }
    }

    /// What waits for the user in its terminal (a permission, a question), as last read; suppressed when `elsewhere` (`#6229`).
    private var asks: [TerminalPermission] {
        guard !seat.elsewhere, let info, info.id == seat.terminal else { return [] }
        return info.permissions
    }

    private var followKey: String {
        "\(seat.isRemote ? "r" : "l")|\(seat.handle)|\(seat.terminal ?? "")"
    }

    var body: some View {
        Section {
            if let line = seat.roomFailedLine, seat.state != .exited {
                FailedTurnRow(line: line, said: pressedSays, busy: failureKey == nil || pressed == .sending || !reachable) { retry() }
            }
            // Waiting for the user: said first, answered at the end of its terminal's page (user #1525: 群里不能批准权限).
            if let first = asks.first {
                openingAsks { AsksRow(permission: first, more: asks.count - 1, remoteNode: seat.remoteNodeName) }
            }
            // The turn in a few lines; local seats push TerminalPage, remote seats push a read-only turn detail (#6229).
            openingTurn { preview }
        } header: {
            SectionLabel("This Turn")
        }
        // Bound to the Mac the room was opened on: another chosen ends the reading, it does not move to that one.
        .task(id: followKey) { await follow() }
    }

    /// Asked of the service, which looks right before it types that it is still this failure (`retryFailedTurn`), once
    /// at a time, and only of the Mac the card came up on (review #1204). What it refuses is said; what got no answer
    /// may have gone, and is not sent again by itself (lead #4335).
    private func retry() {
        guard let api, let ticket, let key = failureKey else { return }
        guard app.rooms.retries.begin(key) else { return }
        // A service that does not name the failure's session has no such route either.
        guard seat.failedSession != nil else { app.rooms.retries.end(key, .refused(RoomTurn.tooOld)); return }
        let isRemote = seat.isRemote
        let handle = seat.handle
        let roomId = model.id
        Task {
            guard live(ticket) else { app.rooms.retries.end(key, nil); return }
            let result = isRemote
                ? await api.retryRemoteFailedTurn(handle, in: roomId, failure: key.failure)
                : await api.retryFailedTurn(key.failure)
            switch result {
            case .sent: app.rooms.retries.end(key, .sent)
            case .unsure: app.rooms.retries.end(key, .unsure)
            case .refused(let why): app.rooms.retries.end(key, .refused(why))
            }
            guard live(ticket) else { return }
            await model.refresh(api)
        }
    }

    /// Local seat asks open its terminal's page; remote seat asks stay inline (no local terminal to jump to).
    @ViewBuilder private func openingAsks<Label: View>(@ViewBuilder _ label: () -> Label) -> some View {
        if let terminal {
            NavigationLink { TerminalPage(terminal: terminal) } label: { label() }
        } else {
            label()
        }
    }

    /// Local seat opens its terminal's page; remote seat opens a read-only view of this turn (`#6229`).
    @ViewBuilder private func openingTurn<Label: View>(@ViewBuilder _ label: () -> Label) -> some View {
        if let terminal {
            NavigationLink { TerminalPage(terminal: terminal) } label: { label() }
        } else if seat.isRemote, shown != nil, !turn.isEmpty {
            NavigationLink {
                RemoteTurnDetailView(handle: seat.handle, remoteNode: seat.remoteNodeName, items: turn, cut: shown?.cut == true,
                                     working: working, compacting: seat.roomCompacting, info: info)
            } label: {
                label()
            }
        } else {
            label()
        }
    }

    /// The turn in a few lines: what it was asked, the last thing it did or said, what it is at now.
    private var preview: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(Theme.failed)
            } else if shown == nil {
                BrailleSpinner().frame(maxWidth: .infinity, alignment: .center)
            } else if turn.isEmpty {
                Text("它还没有做过什么。").font(.footnote).foregroundStyle(.secondary)
            }
            if let stale { Text(stale).font(.footnote).foregroundStyle(Theme.waiting).fixedSize(horizontal: false, vertical: true) }
            if let asked = turn.first(where: { $0.kind == .user }), !asked.text.isEmpty {
                Text(Self.flat(asked.text)).font(.subheadline).foregroundStyle(Theme.ink).lineLimit(2)
            }
            if let last = turn.last(where: { $0.kind == .answer || $0.kind == .work }) {
                if last.kind == .work {
                    Text(RecordDisplay.summary(last, running: working && last.id == turn.last?.id)).mono(12).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(Self.flat(last.text)).font(.footnote).foregroundStyle(Theme.secondaryInk).lineLimit(3)
                }
            }
            now
            if terminal != nil, shown != nil {
                Text(turn.count > 2 ? "这一轮共 \(turn.count) 项 · 点开看全部" : "点开看它的终端").mono(11).foregroundStyle(.tertiary)
            } else if seat.isRemote, shown != nil, !turn.isEmpty {
                Text(turn.count > 2 ? "这一轮共 \(turn.count) 项 · 点开看思考过程" : "点开看思考过程").mono(11).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, Theme.Space.xs)
    }

    /// Text on one line: a few lines of a preview are not the place for its breaks.
    private static func flat(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// What it is at now: trying its service again, compacting, or the tool in hand — nothing once it has stopped or works elsewhere.
    @ViewBuilder private var now: some View {
        if let info, working {
            if seat.roomCompacting && info.retry == nil {
                HStack(spacing: 7) {
                    BrailleSpinner()
                    Text("正在压缩上下文…").font(.footnote).foregroundStyle(Theme.secondaryInk)
                }
            } else {
                NowLine(activity: info.activity, subagents: info.subagents,
                        since: info.statusSince.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }, progress: info.progress, retry: info.retry)
            }
        }
    }

    /// Read again every two seconds while the card is up; what came back for another Mac, or another terminal, is
    /// not kept. Remote seats poll via Host A proxy routes with `If-None-Match` / `304` (`#6229`).
    private func follow() async {
        read = nil
        info = nil
        problem = nil
        stale = nil
        #if DEBUG
        if DemoRooms.isDemo {
            if let demo = DemoRooms.turn(seat.handle) {
                info = demo.info
                read = TurnRead(harness: demo.info.harness, session: demo.record.session.sessionId, items: RoomTurn.last(demo.record.items), cut: false)
            }
            return
        }
        #endif
        guard let id = seat.terminal else { problem = "它在这个节点上没有终端。"; return }
        // The Mac the card came up on: once it is not the one any more, reading stops.
        if ticket == nil, app.profile?.fingerprint == model.mac { ticket = app.rooms.turn.ticket }
        let ticket = self.ticket ?? (app.profile?.fingerprint == model.mac ? app.rooms.turn.ticket : nil)
        guard let ticket, live(ticket), let api = app.api else { return }
        let isRemote = seat.isRemote
        let handle = seat.handle
        let roomId = model.id
        var recordEtag: String?
        while !Task.isCancelled, live(ticket) {
            do {
                let now = isRemote
                    ? try await api.remoteSeatTerminal(handle, in: roomId)
                    : try await api.terminal(id)
                guard !Task.isCancelled, live(ticket) else { return }
                info = now
                // Another session in the terminal (a /resume): the other's turn goes at once, before this one is read.
                if let read, !read.isOf(harness: now.harness, session: now.agentSessionId) {
                    self.read = nil
                    recordEtag = nil
                    stale = nil
                }
                if let session = now.agentSessionId {
                    let fresh: TurnRead
                    if isRemote {
                        let got = try await api.remoteLastTurn(handle: handle, room: roomId, harness: now.harness, session: session, previous: read, etag: recordEtag)
                        fresh = got.turn
                        recordEtag = got.etag
                    } else {
                        fresh = try await api.lastTurn(harness: now.harness, session: session, previous: read)
                    }
                    guard !Task.isCancelled, live(ticket) else { return }
                    // Kept only while its terminal is still in that session.
                    if info?.agentSessionId == session {
                        read = fresh
                        problem = nil
                        stale = nil
                    }
                } else {
                    problem = "它的会话还没开始。"
                    stale = nil
                }
            } catch {
                if !Task.isCancelled, live(ticket) {
                    if shown == nil { problem = error.localizedDescription } else { stale = "刷新失败，显示的是上次读到的：\(error.localizedDescription)" }
                }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}

/// Read-only view of a cross-node remote seat's current turn (`#6229`): renders all fetched `RecordItem`s without
/// attempting local-host `/sessions/*` fetches or terminal navigation.
private struct RemoteTurnDetailView: View {
    let handle: String
    let remoteNode: String?
    let items: [RecordItem]
    let cut: Bool
    let working: Bool
    let compacting: Bool
    let info: TerminalInfo?
    @Environment(\.interfaceLook) private var look

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.l) {
                if cut {
                    Text("这一轮较长，这里只显示最近读取到的部分。").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(items) { item in
                    RecordItemRow(item: item, verbose: true, running: working && item.id == items.last?.id)
                }
                if let info, working {
                    if compacting && info.retry == nil {
                        HStack(spacing: 7) {
                            BrailleSpinner()
                            Text("正在压缩上下文…").font(.footnote).foregroundStyle(Theme.secondaryInk)
                        }
                    } else {
                        NowLine(activity: info.activity, subagents: info.subagents,
                                since: info.statusSince.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) },
                                progress: info.progress, retry: info.retry)
                    }
                }
            }
            .padding(Theme.Space.l)
        }
        .background { ZStack { Theme.base; if !look.isClassic { Scanlines() } }.ignoresSafeArea() }
        .navigationTitle("@\(handle)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let remoteNode {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("@\(handle)").font(.headline)
                        Text(remoteNode).mono(11).foregroundStyle(Theme.inkDim)
                    }
                }
            }
        }
    }
}

/// Its last turn ended on an error: what the error said, and Retry.
private struct FailedTurnRow: View {
    let line: String
    /// What became of the last Retry, when it did not go.
    let said: String?
    let busy: Bool
    let retry: () -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text("上一轮出错结束").font(.system(size: 14, weight: .semibold, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.failed)
                if !line.isEmpty { Text(line).font(.footnote).foregroundStyle(Theme.ink).lineLimit(3).fixedSize(horizontal: false, vertical: true) }
                if let said { Text(said).font(.footnote).foregroundStyle(Theme.waiting).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: Theme.Space.s)
            Button(action: retry) { Text("Retry") }
                .buttonStyle(SquareButtonStyle(prominent: true, expand: false))
                .disabled(busy)
                .accessibilityHint("让它接着做上一轮没做完的事。")
        }
    }
}

/// Its terminal waits for the user (user #1525): what it asks, on its terminal's page to be answered — allowed or denied,
/// or the question's picks.
private struct AsksRow: View {
    let permission: TerminalPermission
    /// How many more wait after it.
    let more: Int
    /// Non-nil when this seat runs on a remote peer (answered on that peer rather than a local terminal page).
    var remoteNode: String? = nil
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(permission.isQuestion ? "等你回答" : "等你确认权限")
                .font(.system(size: 14, weight: .semibold, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.waiting)
            if !permission.summary.isEmpty {
                Text(permission.summary).font(.footnote).foregroundStyle(Theme.ink).lineLimit(3)
            }
            if let remoteNode {
                Text(more > 0 ? "还有 \(more) 个 · 请在 \(remoteNode) 上处理" : "请在 \(remoteNode) 上处理").mono(11).foregroundStyle(.tertiary)
            } else {
                Text(more > 0 ? "还有 \(more) 个 · 点开处理" : "点开处理").mono(11).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, Theme.Space.xs)
        .accessibilityElement(children: .combine)
    }
}

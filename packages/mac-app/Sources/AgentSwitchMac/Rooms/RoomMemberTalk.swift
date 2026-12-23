import AgentSwitchMacCore
import SwiftUI

// One member's messages alone (user #4742: 单独看某个群成员发的消息): in the talk's place, the oldest first, earlier ones
// come in as the top is reached; chosen among as in the talk, or all of them at once.

/// The room's bar while one member's messages are shown: whose, how many, all of them chosen, and the way back.
struct RoomMemberTalkBar: View {
    @Environment(\.youWord) private var youWord
    @Environment(\.interfaceLook) private var look
    @Bindable var model: RoomsModel
    let room: Room
    let talk: MemberTalk

    private var name: String { talk.handle == Room.you ? youWord : "@" + talk.handle }

    var body: some View {
        HStack(spacing: 8) {
            if let seat = room.seat(talk.handle) { RoomFaceView(seat: seat, side: 20, cell: 3) }
            Text("Messages from \(name)").mono(13, weight: .semibold).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.middle)
            if let total = talk.total { Text(verbatim: "\(total)").mono(11.5).foregroundStyle(Look.faint).monospacedDigit() }
            Spacer(minLength: 8)
            if model.choosingMore { BrailleSpinner() }
            // An older service does not say which there are: no `Select All` (lead #4744).
            if model.canSelectAll {
                Button { model.selectAll() } label: { BracketLabel(word: "Select All").fixedSize() }.buttonStyle(BracketButtonStyle(size: 12))
                    .disabled(model.choosingMore || model.isRecalling || talk.total == 0)
                    .help("选中这个成员的所有消息，没加载的也算")
            }
            // Esc is the choosing's while there is one.
            let done = Button { model.closeOnly() } label: { BracketLabel(word: "Done").fixedSize() }.buttonStyle(BracketButtonStyle(size: 12)).help("回到全部消息")
            if model.selection == nil { done.keyboardShortcut(.cancelAction) } else { done }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }
}

struct RoomMemberTalkList: View {
    @Environment(\.youWord) private var youWord
    @Bindable var model: RoomsModel
    let room: Room
    let talk: MemberTalk
    /// Come to rest at its end since it opened: only then does the top reached ask for more.
    @State private var rested = false
    /// Whether the view is past the list's end, as it was last laid out.
    private final class Place { var past = false }
    @State private var place = Place()

    var body: some View {
        if talk.messages.isEmpty {
            VStack(spacing: 10) {
                if let failed = model.onlyFailed { retry(failed) }
                else if !talk.isRead || talk.more { ProgressView().controlSize(.small) }
                else { Text("没有这个成员的消息。").font(.system(size: 13)).foregroundStyle(Look.ink2) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // Laid out whole, as the talk is: a lazy one left rows undrawn when the bar under it grew, or many
                    // went at once. Past `RoomView`'s limit it is lazy again.
                    EagerOrLazy(eager: talk.messages.count <= RoomView.eagerRows) {
                        if let failed = model.onlyFailed { retry(failed).frame(maxWidth: .infinity).padding(.vertical, 8) }
                        else if talk.more {
                            Button { earlier(proxy) } label: {
                                Text("Earlier Messages").font(.system(size: 12)).foregroundStyle(Color.signal).frame(maxWidth: .infinity).padding(.vertical, 8)
                            }
                            .buttonStyle(.plain).disabled(model.onlyReading)
                        }
                        ForEach(RoomRow.rows(room.with(messages: talk.messages))) { row in
                            if let day = row.day { RoomDayLine(day: day) }
                            RoomMessageRow(row: alone(row), room: room, actions: actions(row.message)).id(row.id)
                        }
                        Color.clear.frame(height: 14).id("end")
                    }
                    .padding(.top, 10)
                    .background(GeometryReader { g in
                        let seen = g.bounds(of: .scrollView), past = (seen?.maxY ?? 0) > g.size.height + 1
                        // The top come to, by scrolling: the page before it. One that all fits is left to the button.
                        let top = g.size.height > (seen?.height ?? 0) && (seen?.minY ?? .infinity) < 40
                        Color.clear.onChange(of: past, initial: true) { place.past = past }
                            .onChange(of: top) { if top, rested, talk.more, model.onlyFailed == nil { earlier(proxy) } }
                    })
                }
                .defaultScrollAnchor(.bottom)
                // Many deleted at once: a view left past the end of what remains shows nothing (seen once).
                .onChange(of: talk.messages.count) { old, new in
                    guard new < old else { return }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(100))
                        if place.past { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
                .task {
                    for wait in [30, 150, 300] {
                        proxy.scrollTo("end", anchor: .bottom)
                        try? await Task.sleep(for: .milliseconds(wait))
                    }
                    rested = true
                }
                // Check older pages for deletions elsewhere every 30 s while this member's view is open (lead #4940).
                .task(id: "\(room.room.id)|\(talk.handle)|\(talk.member ?? "")") {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(30))
                        guard !Task.isCancelled else { return }
                        await model.checkOnlyNumbers()
                    }
                }
            }
        }
    }

    private func retry(_ why: String) -> some View {
        HStack(spacing: 8) {
            Text(why).font(.system(size: 12)).foregroundStyle(Color.failed).lineLimit(2)
            Button { Task { if talk.isRead { await model.readOnlyEarlier() } else { await model.readOnly() } } } label: { BracketLabel(word: "Retry") }.buttonStyle(BracketButtonStyle(size: 12))
        }
        .padding(.horizontal, 14)
    }

    /// The page before, the message that was first held where it is.
    private func earlier(_ proxy: ScrollViewProxy) {
        guard let first = talk.messages.first?.seq else { return }
        Task { @MainActor in
            await model.readOnlyEarlier()
            guard let now = model.only?.messages.first?.seq, now != first else { return }
            // Where it stands is known once those above it are laid out.
            for wait in [0, 30, 60] {
                try? await Task.sleep(for: .milliseconds(wait))
                proxy.scrollTo(first, anchor: .top)
            }
        }
    }

    /// Its answers are not counted here: only this member's messages are at hand.
    private func alone(_ row: RoomRow) -> RoomRow { RoomRow(message: row.message, continues: row.continues, day: row.day, forYou: row.forYou) }

    private func actions(_ m: RoomMessage) -> RoomRowActions {
        var a = RoomRowActions()
        a.card = model.opensCard()
        a.jump = { model.goTo(number: $0) }
        // Answered in the talk, where what it answers can be shown.
        if room.messages.contains(where: { $0.seq == m.seq }) { a.reply = { model.closeOnly(); model.reply(to: $0) } } else { a.canReply = false }
        a.openTopic = { model.openTopic = model.topicFor($0) }
        if let n = m.topic { a.fromTopic = RoomTopicPeek.title(room.messages.first { $0.seq == n }, n: n, room: room); a.topicAlone = !m.alsoRoom }
        a.chosen = model.selection.map { $0.has(m.seq) }
        if !model.isRecalling {
            a.delete = model.ofRow { model.askDelete($0) }
            a.select = model.ofRow { model.select($0) }
            if model.canSelect(to: m) { a.selectTo = model.ofRow { model.select(to: $0) } }
        }
        return a.withFiles(of: model)
    }
}

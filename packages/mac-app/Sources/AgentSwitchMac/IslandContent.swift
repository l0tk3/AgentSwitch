import AgentSwitchMacCore
import SwiftUI

// What the island says (2026-12-10, user #338: 不是形态难看，是里面的内容难看，还有就是群聊完全没体现; #340: 在群里说话、它在群里
// 回复我，就提示群组消息；在终端里说话、它在终端里回复，就显示终端消息；群消息做成 Discord、微信那样的通知).
// Drawn as a chat app's, not as a terminal's: avatars, names in full weight, what was said in the system font, counts as
// badges, buttons as capsules. Open, it lists what waits for you, then the rooms (as a chat list: the room's faces,
// what was said last and by whom, the unread), then what is at work; a room's message for you is a banner of its own.

/// A member's face as the rooms draw it (its avatar, else its 5 × 5 face), in a circle; an agent's logo where a terminal
/// sits in no room.
struct IslandAvatar: View {
    var handle: String = ""
    var face: RoomFace? = nil
    var avatar: RoomAvatar? = nil
    var agent: String? = nil
    var side: CGFloat = 28

    var body: some View {
        Group {
            if face != nil || avatar != nil || agent == nil {
                RoomFaceView(seat: RoomSeat(handle: handle.isEmpty ? "?" : handle, face: face, avatar: avatar), side: side, cell: max(2, (side - 6) / 5))
                    .environment(\.interfaceLook, .classic)
            } else if let agent {
                AgentLogo(harness: agent, size: side * 0.62, bare: true)
                    .frame(width: side, height: side)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
        }
        .frame(width: side, height: side)
        .clipShape(Circle())
    }
}

/// A room's picture: its first members' faces, as the room list draws a group (one, or up to four in a square).
struct IslandRoomPicture: View {
    let room: LiveSnapshot.RoomLine
    var side: CGFloat = 34

    var body: some View {
        let faces = Array(room.faces.prefix(4))
        Group {
            if faces.count <= 1 {
                IslandAvatar(handle: faces.first?.handle ?? room.name, face: faces.first?.face, avatar: faces.first?.avatar, side: side)
            } else {
                let cell = (side - 2) / 2
                VStack(spacing: 2) {
                    HStack(spacing: 2) { tile(faces, 0, cell); tile(faces, 1, cell) }
                    HStack(spacing: 2) { tile(faces, 2, cell); tile(faces, 3, cell) }
                }
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: side * 0.28, style: .continuous))
            }
        }
    }

    @ViewBuilder private func tile(_ faces: [LiveSnapshot.RoomLine.Member], _ i: Int, _ cell: CGFloat) -> some View {
        if i < faces.count {
            RoomFaceView(seat: RoomSeat(handle: faces[i].handle, face: faces[i].face, avatar: faces[i].avatar), side: cell, cell: max(1.5, (cell - 4) / 5))
                .environment(\.interfaceLook, .classic)
                .clipShape(RoundedRectangle(cornerRadius: Look.controlRadius / 2, style: .continuous))
        } else {
            Color.white.opacity(0.08).frame(width: cell, height: cell).clipShape(RoundedRectangle(cornerRadius: Look.controlRadius / 2, style: .continuous))
        }
    }
}

/// At work: three bars rising and falling, as a player's "now playing". Still when drawn into a picture.
struct IslandBars: View {
    var color: Color = LiveLook.busy
    var still = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if still || reduceMotion {
            bars(at: 0.3)
        } else {
            TimelineView(.animation(minimumInterval: 1 / 20)) { t in bars(at: t.date.timeIntervalSinceReferenceDate) }
        }
    }

    private func bars(at t: Double) -> some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<3, id: \.self) { i in
                let h = 0.35 + 0.65 * abs(sin(t * 3.1 + Double(i) * 1.3))
                Capsule().fill(color).frame(width: 2.6, height: 11 * h)
            }
        }
        .frame(width: 13, height: 12)
    }
}

/// A count as a chat app's badge: red when it is the user's, grey otherwise.
struct IslandBadge: View {
    let count: Int
    var hot = true

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: 11, weight: .bold)).monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, count > 9 ? 5 : 0)
            .frame(minWidth: 17, minHeight: 17)
            .background(Capsule().fill(hot ? LiveLook.failed : Color.white.opacity(0.22)))
    }
}

/// `刚刚`, `3 分钟前`, `14:02`.
enum IslandTime {
    static func ago(_ at: Date, now: Date) -> String {
        let s = now.timeIntervalSince(at)
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDate(at, inSameDayAs: now) ? "HH:mm" : "M/d"
        return f.string(from: at)
    }
}

/// What the island does when something on it is clicked, besides the card's own.
struct IslandActions {
    var card = LiveCardActions()
    var openRoom: (String, LiveSnapshot.Node?) -> Void = { _, _ in }
}

/// The open island: a room's message for you on its own, or the list.
struct IslandContent: View {
    let presenter: LivePresenter
    var actions = IslandActions()
    var pending: Set<String> = []
    var still = false
    var now = Date()

    var body: some View {
        Group {
            if presenter.opener == .message, let room = presenter.message {
                banner(room)
            } else {
                list
            }
        }
        .padding(EdgeInsets(top: 4, leading: 16, bottom: 16, trailing: 16))
        .frame(width: IslandMetrics.openWidth, alignment: .leading)
        .environment(\.colorScheme, .dark)
    }

    // MARK: a room's message for you (Discord's, WeChat's notification)

    private func banner(_ room: LiveSnapshot.RoomLine) -> some View {
        Button { actions.openRoom(room.id, room.node) } label: {
            HStack(alignment: .top, spacing: 12) {
                IslandAvatar(handle: room.last?.from ?? "", face: room.last?.face, avatar: room.last?.avatar, side: 40)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(room.name).font(.system(size: 12, weight: .medium)).foregroundStyle(LiveLook.ink3).lineLimit(1)
                        if let node = room.node { Text("· \(node.name)").font(.system(size: 12)).foregroundStyle(LiveLook.ink3).lineLimit(1) }
                        Spacer(minLength: 4)
                        if let at = room.last?.at { Text(IslandTime.ago(at, now: now)).font(.system(size: 11.5)).foregroundStyle(LiveLook.ink3) }
                    }
                    Text("@\(room.last?.from ?? "")").font(.system(size: 14.5, weight: .semibold)).foregroundStyle(LiveLook.ink).lineLimit(1)
                    Text(room.last?.text ?? "").font(.system(size: 13.5)).foregroundStyle(LiveLook.ink2).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    if room.unread > 1 {
                        Text("还有 \(room.unread - 1) 条未读").font(.system(size: 12)).foregroundStyle(LiveLook.ink3).padding(.top, 2)
                    }
                }
            }
            .padding(.top, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: the list

    private var waiting: [LiveSnapshot.Row] { presenter.snapshot?.rows.filter(\.needsYou) ?? [] }
    private var running: [LiveSnapshot.Row] { presenter.snapshot?.rows.filter { !$0.needsYou } ?? [] }
    private var rooms: [LiveSnapshot.RoomLine] { presenter.snapshot?.islandRooms(now: now) ?? [] }

    private var list: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !presenter.cardEnds.isEmpty {
                section(nil) { ForEach(presenter.cardEnds, id: \.key) { end in endRow(end) } }
            }
            if !waiting.isEmpty {
                section("等你处理") { ForEach(waiting.prefix(2), id: \.key) { row in askRow(row) } }
            }
            if !rooms.isEmpty {
                section("群聊") { ForEach(rooms.prefix(waiting.isEmpty ? 4 : 2), id: \.key) { room in roomRow(room) } }
            }
            if !running.isEmpty {
                section("正在进行") {
                    ForEach(running.prefix(waiting.isEmpty && rooms.isEmpty ? 4 : 2), id: \.key) { row in runRow(row) }
                    let more = running.count - (waiting.isEmpty && rooms.isEmpty ? 4 : 2)
                    if more > 0 { Text("还有 \(more) 个").font(.system(size: 12)).foregroundStyle(LiveLook.ink3).padding(.leading, 40) }
                }
            }
        }
    }

    private func section<C: View>(_ title: String?, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title { Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(LiveLook.ink3) }
            content()
        }
    }

    /// Who a row is: its seat's avatar in its room, else its agent's logo.
    private func avatar(_ row: LiveSnapshot.Row, side: CGFloat = 30) -> some View {
        IslandAvatar(handle: row.seat?.handle ?? "", face: row.seat?.face, avatar: row.seat?.avatar, agent: row.seat == nil ? (row.agent ?? "") : nil, side: side)
    }

    /// `@alpha · Launch` for a member, the terminal's name otherwise; and the node, when not this Mac.
    private func who(_ row: LiveSnapshot.Row) -> some View {
        HStack(spacing: 6) {
            Text(row.seat.map { "@\($0.handle)" } ?? row.title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(LiveLook.ink).lineLimit(1)
            if let seat = row.seat {
                Button { actions.openRoom(seat.room, row.node) } label: {
                    Text("# \(seat.roomName)").font(.system(size: 11, weight: .medium)).foregroundStyle(LiveLook.ink2).lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
            }
            if let node = row.node { Text(node.name).font(.system(size: 11, weight: .medium)).foregroundStyle(LiveLook.busy).lineLimit(1) }
        }
    }

    private func askRow(_ row: LiveSnapshot.Row) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                avatar(row)
                VStack(alignment: .leading, spacing: 1) {
                    who(row)
                    Text("等你批准 · \(LiveLook.clock(since: row.startedAt, now: now))").font(.system(size: 12)).foregroundStyle(LiveLook.waiting)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture { actions.card.open(row) }
            if case .decide(_, let tool, let target, let place)? = row.ask {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tool).font(.system(size: 11, weight: .semibold)).foregroundStyle(LiveLook.ink3)
                    Text(target).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(LiveLook.ink).lineLimit(3).truncationMode(.tail)
                    if !place.isEmpty { Text(place).font(.system(size: 11)).foregroundStyle(LiveLook.ink3).lineLimit(1).truncationMode(.middle) }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous).fill(Color.white.opacity(0.08)))
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    IslandButton(title: "拒绝") { actions.card.decide(row, false) }
                    IslandButton(title: "允许", primary: true) { actions.card.decide(row, true) }
                }
                .disabled(pending.contains(row.ask?.id ?? row.id))
            } else {
                HStack {
                    Text(row.step).font(.system(size: 12.5)).foregroundStyle(LiveLook.ink2).lineLimit(2)
                    Spacer(minLength: 8)
                    IslandButton(title: "打开", primary: true) { actions.card.open(row) }
                }
            }
        }
    }

    private func roomRow(_ room: LiveSnapshot.RoomLine) -> some View {
        Button { actions.openRoom(room.id, room.node) } label: {
            HStack(alignment: .center, spacing: 10) {
                IslandRoomPicture(room: room, side: 32)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(room.name).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(LiveLook.ink).lineLimit(1)
                        if let node = room.node { Text(node.name).font(.system(size: 11, weight: .medium)).foregroundStyle(LiveLook.busy).lineLimit(1) }
                        Spacer(minLength: 4)
                        if let at = room.last?.at { Text(IslandTime.ago(at, now: now)).font(.system(size: 11)).foregroundStyle(LiveLook.ink3) }
                    }
                    HStack(spacing: 6) {
                        if room.questions > 0 {
                            Text("等你回答").font(.system(size: 11, weight: .semibold)).foregroundStyle(.black)
                                .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(LiveLook.waiting))
                        } else if room.working > 0 {
                            HStack(spacing: 4) { IslandBars(color: LiveLook.busy, still: still).scaleEffect(0.8); Text("\(room.working) 个在干活").font(.system(size: 11.5)).foregroundStyle(LiveLook.busy) }
                        }
                        if let last = room.last {
                            Text("\(last.from == "you" ? "你" : "@" + last.from)：\(last.text)").font(.system(size: 12.5)).foregroundStyle(LiveLook.ink2).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if room.unread > 0 { IslandBadge(count: room.unread, hot: room.forYou) }
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func runRow(_ row: LiveSnapshot.Row) -> some View {
        Button { actions.card.open(row) } label: {
            HStack(alignment: .center, spacing: 10) {
                avatar(row)
                VStack(alignment: .leading, spacing: 1) {
                    who(row)
                    Text(row.step).font(.system(size: 12.5)).foregroundStyle(LiveLook.ink2).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 3) {
                    IslandBars(still: still)
                    Text(LiveLook.clock(since: row.startedAt, now: now)).font(.system(size: 11)).monospacedDigit().foregroundStyle(LiveLook.ink3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func endRow(_ end: LiveSnapshot.End) -> some View {
        Button { actions.card.openEnd(end) } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: end.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: 22)).foregroundStyle(end.ok ? LiveLook.done : LiveLook.failed)
                    .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(end.title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(LiveLook.ink).lineLimit(1)
                        Text(end.ok ? "完成了" : "出错了").font(.system(size: 12)).foregroundStyle(end.ok ? LiveLook.done : LiveLook.failed)
                        if let node = end.node { Text(node.name).font(.system(size: 11, weight: .medium)).foregroundStyle(LiveLook.busy) }
                    }
                    Text(end.line).font(.system(size: 12.5)).foregroundStyle(LiveLook.ink2).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A capsule button: white for the main action, glass for the other.
struct IslandButton: View {
    let title: String
    var primary = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(primary ? Color.black : Color.white)
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(Capsule().fill(primary ? Color.white.opacity(hover ? 0.85 : 1) : Color.white.opacity(hover ? 0.24 : 0.15)))
                .opacity(enabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 && enabled }
    }
}

/// The compact island's two sides: who (the message's sender, a member at work, else the app's mark) and what (bars at
/// work, a count waiting, a badge of unread, the result).
struct IslandLead: View {
    let presenter: LivePresenter
    var side: CGFloat = 20

    var body: some View {
        if let m = presenter.message?.last {
            IslandAvatar(handle: m.from, face: m.face, avatar: m.avatar, side: side)
        } else if let row = presenter.snapshot?.rows.first, row.seat != nil || row.agent != nil {
            IslandAvatar(handle: row.seat?.handle ?? "", face: row.seat?.face, avatar: row.seat?.avatar, agent: row.seat == nil ? row.agent : nil, side: side)
        } else if let room = presenter.snapshot?.islandRooms(now: Date()).first {
            // Who spoke last there: a group's four faces are too small to read at this size.
            if let last = room.last { IslandAvatar(handle: last.from, face: last.face, avatar: last.avatar, side: side) } else { IslandRoomPicture(room: room, side: side) }
        } else {
            LiveMark(look: presenter.look)
        }
    }
}

struct IslandTrail: View {
    let presenter: LivePresenter
    var still = false

    var body: some View {
        switch presenter.trail {
        case .word(_, let waiting)?:
            if waiting {
                Text("1").font(.system(size: 11, weight: .bold)).foregroundStyle(.black).frame(minWidth: 17, minHeight: 17).background(Capsule().fill(LiveLook.waiting))
            } else { IslandBars(still: still) }
        case .tally(let waiting, let running)?:
            HStack(spacing: 6) {
                if waiting > 0 {
                    Text("\(waiting)").font(.system(size: 11, weight: .bold)).foregroundStyle(.black)
                        .frame(minWidth: 17, minHeight: 17).background(Capsule().fill(LiveLook.waiting))
                }
                if running > 0 { HStack(spacing: 3) { IslandBars(still: still); Text("\(running)").font(.system(size: 12, weight: .semibold)).foregroundStyle(LiveLook.ink2) } }
            }
        case .result(let ok)?:
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill").font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ok ? LiveLook.done : LiveLook.failed)
        case .chat(let unread)?:
            if unread > 0 { IslandBadge(count: unread, hot: true) }
            else { Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 12)).foregroundStyle(LiveLook.ink2) }
        case nil:
            EmptyView()
        }
    }
}

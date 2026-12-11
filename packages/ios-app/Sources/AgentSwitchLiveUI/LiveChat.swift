import AgentSwitchLive
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// The rooms in the Live Activity (2026-12-11, user #418: 聊天风格的群聊列表和群消息弹窗 改进胶囊里和iPhone的灵动岛里; the Mac's
// capsule card, LiveChat.swift there). Drawn as a chat app's: faces in circles, names in full weight, what was said in the
// system font, counts as badges. A room's message for you is a banner by itself; otherwise the list — what waits for you,
// the rooms (the room's faces, who said what last, the unread, who is at work or that it waits for your answer), what is
// at work.

extension LiveLook {
    /// An unread badge's red, a chat app's.
    public static let unreadRed = Color(red: 1, green: 0.27, blue: 0.23)

    /// The rooms' ten face colours on a dark ground (RoomFace.colorsDark).
    static let faceColors: [UInt32] = [0xB18CFF, 0xE2C48D, 0x7FE3C0, 0xE08CE8, 0xC3C95A, 0x9DB2D9, 0xF0A585, 0xA3A9F5, 0xEDA0B8, 0x86BFC9]

    static func faceColor(_ index: Int) -> Color {
        let rgb = faceColors[((index % faceColors.count) + faceColors.count) % faceColors.count]
        return Color(red: Double(rgb >> 16 & 0xFF) / 255, green: Double(rgb >> 8 & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }

    /// `@alpha`, or `你` for the user.
    static func who(_ handle: String) -> String { handle == "you" ? "你" : "@\(handle)" }
}

/// A member's face in a circle: its 5 × 5 face lit in its colour on a dark ground, else its letter on the colour.
public struct LiveAvatar: View {
    let avatar: LiveState.Avatar
    let side: CGFloat

    public init(avatar: LiveState.Avatar, side: CGFloat = 28) {
        self.avatar = avatar
        self.side = side
    }

    public var body: some View {
        let color = LiveLook.faceColor(avatar.color)
        Group {
            if let picture = LiveAvatar.picture(avatar.pic) {
                // The member's chosen avatar as the app drew it (user #432); the face where it is not there.
                picture.resizable().interpolation(.none).scaledToFill().background(Color.white.opacity(0.1))
            } else if avatar.bits != nil {
                Canvas { context, size in
                    let cell = (size.width * 0.62 / 5).rounded(.down)
                    let origin = CGPoint(x: ((size.width - 5 * cell) / 2).rounded(), y: ((size.height - 5 * cell) / 2).rounded())
                    for y in 0..<5 { for x in 0..<5 where avatar.lit(x, y) {
                        context.fill(Path(CGRect(x: origin.x + CGFloat(x) * cell, y: origin.y + CGFloat(y) * cell, width: cell, height: cell)), with: .color(color))
                    } }
                }
                .background(color.opacity(0.2))
            } else {
                Text(avatar.initial).font(.system(size: side * 0.5, weight: .bold)).foregroundStyle(.black.opacity(0.75))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(color)
            }
        }
        .frame(width: side, height: side)
        .clipShape(Circle())
        .accessibilityLabel(LiveLook.who(avatar.handle))
    }
}

extension LiveAvatar {
    /// The picture the app drew into the app group, if it is there.
    static func picture(_ name: String?, in folder: URL? = LivePictures.folder) -> Image? {
        guard let name, let url = LivePictures.url(name, in: folder), let data = try? Data(contentsOf: url) else { return nil }
        #if canImport(UIKit)
        return UIImage(data: data).map { Image(uiImage: $0) }
        #elseif canImport(AppKit)
        return NSImage(data: data).map { Image(nsImage: $0) }
        #else
        return nil
        #endif
    }
}

/// A room's picture: its one face, or its first four in a square, as a chat app draws a group.
struct LiveRoomPicture: View {
    let room: LiveState.Room
    var side: CGFloat = 30

    var body: some View {
        let faces = Array(room.faces.prefix(4))
        if faces.count <= 1 {
            LiveAvatar(avatar: faces.first ?? LiveState.Avatar(handle: room.name, bits: nil, color: 5), side: side)
        } else {
            let cell = (side - 2) / 2
            VStack(spacing: 2) {
                HStack(spacing: 2) { tile(faces, 0, cell); tile(faces, 1, cell) }
                HStack(spacing: 2) { tile(faces, 2, cell); tile(faces, 3, cell) }
            }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: side * 0.28, style: .continuous))
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func tile(_ faces: [LiveState.Avatar], _ i: Int, _ cell: CGFloat) -> some View {
        if i < faces.count {
            LiveAvatar(avatar: faces[i], side: cell * 1.3).frame(width: cell, height: cell).clipped()
        } else {
            Color.white.opacity(0.08).frame(width: cell, height: cell)
        }
    }
}

/// A count as a chat app's badge: red when it is for you, grey otherwise.
struct LiveBadge: View {
    let count: Int
    var hot = true

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: 11, weight: .bold)).monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, count > 9 ? 5 : 0)
            .frame(minWidth: 17, minHeight: 17)
            .background(Capsule().fill(hot ? LiveLook.unreadRed : Color.white.opacity(0.22)))
    }
}

/// At work: three bars as a player's "now playing", still (the island does not animate).
struct LiveBars: View {
    var color: Color

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach([0.55, 1.0, 0.75], id: \.self) { h in Capsule().fill(color).frame(width: 2.4, height: 10 * h) }
        }
        .frame(width: 12, height: 11)
        .accessibilityHidden(true)
    }
}

/// Right of the camera with the rooms on: how many wait for you and how many run, and a red dot while something is
/// unread.
struct ChatTally: View {
    let state: LiveState

    var body: some View {
        let classic = state.isClassic
        let waiting = state.waiting + state.questions
        HStack(spacing: 8) {
            if waiting > 0 {
                HStack(spacing: 4) {
                    if classic { Circle().fill(LiveLook.waiting(in: true)).frame(width: 8, height: 8) } else { LiveKey(color: LiveLook.waiting) }
                    Text("\(waiting)")
                }
            }
            if state.running > 0 {
                HStack(spacing: 3) {
                    LiveBars(color: LiveLook.busy(in: classic))
                    Text("\(state.running)")
                }
            }
            if state.unread > 0 || state.message != nil {
                Circle().fill(LiveLook.unreadRed).frame(width: 8, height: 8)
            } else if waiting == 0 && state.running == 0 {
                Image(systemName: "bubble.left.fill").font(.system(size: 11)).foregroundStyle(LiveLook.faint)
            }
        }
        .font(LiveLook.mono(12, .medium, classic: classic))
        .foregroundStyle(LiveLook.secondary)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([waiting > 0 ? "\(waiting) waiting" : nil, state.running > 0 ? "\(state.running) busy" : nil,
                             state.unread > 0 ? "\(state.unread) unread" : nil].compactMap { $0 }.joined(separator: ", "))
    }
}

/// A tap target in the activity: a link, or only its face for a picture.
struct LiveTap<Content: View>: View {
    let link: URL
    let linked: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if linked { Link(destination: link) { content } } else { content }
    }
}

/// A room's new message for you, by itself (Discord's, WeChat's notification): who said it, the room, `@who`, what was
/// said in up to two lines (three cut the lock screen's title, user #445), and how many more are unread.
struct MessageBanner: View {
    let room: LiveState.Room
    let linked: Bool

    var body: some View {
        LiveTap(link: room.link, linked: linked) {
            HStack(alignment: .top, spacing: 11) {
                if let face = room.last?.face { LiveAvatar(avatar: face, side: 38) } else { LiveRoomPicture(room: room, side: 38) }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(room.name).font(.system(size: 12, weight: .medium)).foregroundStyle(LiveLook.faint).lineLimit(1)
                        Spacer(minLength: 4)
                        if let at = room.last?.at { Text(at, style: .time).font(.system(size: 11.5)).foregroundStyle(LiveLook.faint) }
                    }
                    Text(LiveLook.who(room.last?.from ?? "")).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(LiveLook.text).lineLimit(1)
                    Text(room.last?.text ?? "").font(.system(size: 13.5)).foregroundStyle(LiveLook.secondary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if room.unread > 1 {
                        Text("还有 \(room.unread - 1) 条未读").font(.system(size: 12)).foregroundStyle(LiveLook.faint).padding(.top, 1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The list with the rooms on: what waits for you, then the rooms, then what is at work — two at most, on the lock
/// screen as in the island (each is 160 pt high at most; three cut the lock screen's title line, user #445); a room is never
/// crowded out by terminals, nor are they all by rooms.
struct ChatList: View {
    let state: LiveState
    /// The expanded island: a little tighter.
    let island: Bool
    let linked: Bool

    enum Entry: Identifiable {
        case asks(LiveState.Row), room(LiveState.Room), runs(LiveState.Row)
        var id: String {
            switch self {
            case .asks(let r): return "a:\(r.id)"
            case .room(let r): return "r:\(r.id)"
            case .runs(let r): return "t:\(r.id)"
            }
        }
    }

    /// The first few of each, in order: at most one waiting and one at work beside the rooms, the rest to the rooms.
    static func entries(_ state: LiveState, limit: Int = 3) -> [Entry] {
        let waiting = state.rows.filter(\.needsYou)
        let running = state.rows.filter { !$0.needsYou }
        let rooms = state.roomList
        let asks = min(waiting.count, rooms.isEmpty ? limit : 1)
        let roomCount = min(rooms.count, max(limit - asks - (running.isEmpty ? 0 : 1), limit > asks ? 1 : 0))
        let runs = min(running.count, limit - asks - roomCount)
        return waiting.prefix(asks).map(Entry.asks) + rooms.prefix(roomCount).map(Entry.room) + running.prefix(runs).map(Entry.runs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: island ? 8 : 10) {
            ForEach(Self.entries(state, limit: island ? 2 : LiveLook.lockEntries)) { entry in
                switch entry {
                case .asks(let row): rowLine(row, asks: true)
                case .room(let room): roomLine(room)
                case .runs(let row): rowLine(row, asks: false)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A terminal: its member's face (`@handle · # room`), else its agent's mark and its name; what it asks in amber, or
    /// what it is doing; its clock.
    private func rowLine(_ row: LiveState.Row, asks: Bool) -> some View {
        let classic = state.isClassic
        return LiveTap(link: row.link, linked: linked) {
            HStack(alignment: .center, spacing: 10) {
                Group {
                    if let seat = row.seat {
                        LiveAvatar(avatar: seat.face, side: 28)
                    } else if let model = row.model, let harness = LiveArt.harness(named: model) {
                        LiveSprite(harness: harness).frame(width: 28, height: 28).background(Circle().fill(Color.white.opacity(0.1)))
                    } else {
                        RowGlyph(color: LiveLook.waiting(in: classic), busy: !asks).frame(width: 28, height: 28)
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(row.seat.map { LiveLook.who($0.face.handle) } ?? row.title).font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(LiveLook.text).lineLimit(1)
                        if let seat = row.seat, !seat.roomName.isEmpty {
                            Text("# \(seat.roomName)").font(.system(size: 11, weight: .medium)).foregroundStyle(LiveLook.secondary).lineLimit(1)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Capsule().fill(Color.white.opacity(0.1)))
                        }
                    }
                    Text(row.step).font(.system(size: 12.5)).foregroundStyle(asks ? LiveLook.waiting(in: classic) : LiveLook.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 3) {
                    if asks {
                        Text(row.doing ?? "Waiting").font(.system(size: 11, weight: .semibold)).foregroundStyle(.black)
                            .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(LiveLook.waiting(in: classic)))
                    } else {
                        LiveBars(color: LiveLook.busy(in: classic))
                    }
                    LiveClock(since: row.startedAt, width: 44).font(.system(size: 11)).foregroundStyle(LiveLook.faint)
                }
            }
        }
    }

    /// A room: its picture, its name and when it was last spoken in; that it waits for your answer, or how many are at
    /// work; who said what last; the unread.
    private func roomLine(_ room: LiveState.Room) -> some View {
        let classic = state.isClassic
        return LiveTap(link: room.link, linked: linked) {
            HStack(alignment: .center, spacing: 10) {
                LiveRoomPicture(room: room, side: 28)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(room.name).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(LiveLook.text).lineLimit(1)
                        Spacer(minLength: 4)
                        if let at = room.last?.at { Text(at, style: .time).font(.system(size: 11)).foregroundStyle(LiveLook.faint) }
                    }
                    HStack(spacing: 6) {
                        if room.questions > 0 {
                            Text("等你回答").font(.system(size: 11, weight: .semibold)).foregroundStyle(.black).fixedSize()
                                .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(LiveLook.waiting(in: classic)))
                        } else if room.working > 0 {
                            HStack(spacing: 3) {
                                LiveBars(color: LiveLook.busy(in: classic))
                                Text("\(room.working) 个在干活").font(.system(size: 11.5)).foregroundStyle(LiveLook.busy(in: classic))
                            }
                            .fixedSize()
                        }
                        if let last = room.last {
                            Text("\(LiveLook.who(last.from))：\(last.text)").font(.system(size: 12.5)).foregroundStyle(LiveLook.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if room.unread > 0 { LiveBadge(count: room.unread, hot: room.forYou) }
                    }
                }
            }
        }
    }
}

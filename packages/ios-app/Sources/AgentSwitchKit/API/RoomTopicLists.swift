import Foundation

// Topics found again (user #833, the Mac's 335fbcbc): the Topics page of the topics the user follows in every room,
// and a room's own topics listed from its bar. No tasks, only topics (user #837): a topic may have a status — to do,
// doing, blocked, done — and an owner, kept by the service as the room's `tasks` were.

/// A topic's status (user #837): how far it is and whose it is. The service keeps it as an item of the room's `tasks`
/// whose `topic` is the topic's number; it is read for a topic here and nowhere else.
public struct RoomTopicStatus: Decodable, Sendable, Hashable {
    /// The service's own number for it (`PATCH`/`DELETE /rooms/:id/tasks/:n`); never shown.
    public let n: Int
    public let title: String
    /// `todo`, `doing`, `blocked`, `done`; one this app does not know reads as to do.
    public let state: RoomTaskState
    public let owner: String?
    /// Blocked: on what.
    public let note: String?

    private enum CodingKeys: String, CodingKey { case n, title, state, owner, note }

    public init(n: Int, title: String, state: RoomTaskState = .todo, owner: String? = nil, note: String? = nil) {
        self.n = n; self.title = title; self.state = state; self.owner = owner; self.note = note
    }

    public init(_ task: RoomTask) { self.init(n: task.n, title: task.title, state: task.state, owner: task.owner, note: task.note) }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        n = try c.decode(Int.self, forKey: .n)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)).flatMap { $0 } ?? ""
        state = (try? c.decodeIfPresent(String.self, forKey: .state)).flatMap { $0 }.flatMap(RoomTaskState.init(rawValue:)) ?? .todo
        owner = (try? c.decodeIfPresent(String.self, forKey: .owner)).flatMap { $0 }
        note = (try? c.decodeIfPresent(String.self, forKey: .note)).flatMap { $0 }
    }

    /// The state in a word, as the lists' tag says it.
    public var says: String {
        switch state {
        case .todo: return "待办"
        case .doing: return "进行中"
        case .blocked: return "卡住"
        case .done: return "完成"
        }
    }
}

extension RoomDetail {
    /// Topic `n`'s status: the item of the room's `tasks` whose topic it is (user #837).
    public func topicStatus(_ n: Int) -> RoomTopicStatus? {
        tasks.first { $0.topic == n }.map(RoomTopicStatus.init)
    }

    /// The topics with a status, for the board: the state's own, the last changed first. One without a topic (a
    /// service that could not give it one) is still on the board.
    public func board(_ state: RoomTaskState) -> [RoomTask] {
        tasks.filter { $0.state == state }.sorted { $0.updatedAt > $1.updatedAt }
    }
}

extension RoomDetail {
    /// The topic with a status a message said in the room is about (user #837): it is tagged with it, `↗ 标题`, and a
    /// tap opens it. Not one in a topic, nor the topic's own first message.
    public func statusTopic(of m: RoomMessage) -> (n: Int, title: String)? {
        guard m.topic == nil, let t = m.task, let task = tasks.first(where: { $0.n == t }), let n = task.topic, n != m.seq else { return nil }
        return (n, task.title)
    }
}

extension RoomFollowedTopic {
    /// It has replies the user has not read, and goes on: counted on the Topics entry.
    public var hasNews: Bool { unseen && !closed }
    /// What its card is called: its task's, or its first message's line.
    public var heading: String { status?.title ?? title }
    /// Replies before the last ones its card shows.
    public var earlier: Int { max(0, replies - recent.count) }
}

/// The Topics page's tabs: those with news, every one followed that goes on (the default), the closed.
public enum RoomFollowedFilter: String, CaseIterable, Sendable {
    case news, all, closed

    public var title: String {
        switch self {
        case .news: return "有新回复"
        case .all: return "全部关注"
        case .closed: return "已结束"
        }
    }

    public func passes(_ topic: RoomFollowedTopic) -> Bool {
        switch self {
        case .news: return topic.hasNews
        case .all: return !topic.closed
        case .closed: return topic.closed
        }
    }

    public func count(_ topics: [RoomFollowedTopic]) -> Int { topics.filter(passes).count }
}

/// A room's topics as its list shows them, from the 话题 button on its bar (user #833).
public struct RoomTopicListItem: Sendable, Hashable, Identifiable {
    public let n: Int
    public let info: RoomTopicInfo
    public let title: String
    public let status: RoomTopicStatus?
    /// A chain of answers said in the room, no topic hanging from it (user #1508, lead #1514): not closed, the user's
    /// if they began it or answered in it.
    public let thread: Bool
    /// The user follows it: a topic as the service says; a chain as the service says (lead #1523), else when they began
    /// it or answered in it.
    public let following: Bool
    /// Something new in it for the user: a followed topic's unread reply; a chain's answer past where the room is read.
    public let news: Bool
    public var id: Int { n }
    public var closed: Bool { info.closed != nil }

    public init(n: Int, info: RoomTopicInfo, title: String, status: RoomTopicStatus?, thread: Bool = false, following: Bool? = nil, news: Bool? = nil) {
        self.n = n; self.info = info; self.title = title; self.status = status; self.thread = thread
        self.following = following ?? info.following
        self.news = news ?? info.news
    }
}

/// The room list's tabs.
public enum RoomTopicListFilter: String, CaseIterable, Sendable {
    case all, following, status, closed

    public var title: String {
        switch self {
        case .all: return "全部"
        case .following: return "我关注的"
        case .status: return "有状态"
        case .closed: return "已结"
        }
    }

    public func passes(_ item: RoomTopicListItem) -> Bool {
        switch self {
        case .all: return true
        case .following: return item.following
        case .status: return item.status != nil
        case .closed: return item.closed
        }
    }
}

public enum RoomTopicList {
    /// Badge text for a reply chain / message that lives in the main channel (replaces `群里`, #5333).
    public static let channelBadge = "Channel"

    /// Every topic of the room, the last answered first. Each is called by its status's title; else by its first
    /// message when the page has it, else as the service has it, else by its number.
    /// The room's chains of answers are listed with them (lead #1514).
    public static func items(_ detail: RoomDetail, message: (Int) -> RoomMessage? = { _ in nil }) -> [RoomTopicListItem] {
        func title(_ n: Int, _ info: RoomTopicInfo, _ status: RoomTopicStatus?) -> String {
            let root = message(n) ?? detail.message(n)
            let head = root.flatMap { $0.deleted ? nil : RoomRow.quote($0.text) }.flatMap { $0.isEmpty ? nil : $0 }
            return status?.title ?? head ?? info.title.flatMap { $0.isEmpty ? nil : $0 } ?? "#\(n)"
        }
        let topics = detail.topics.map { n, info in
            let status = detail.topicStatus(n)
            return RoomTopicListItem(n: n, info: info, title: title(n, info, status), status: status)
        }
        let threads = detail.threads.map { n, info in
            RoomTopicListItem(n: n, info: info, title: title(n, info, nil), status: nil, thread: true,
                              following: threadFollowed(n, info, detail: detail, message: message), news: threadNews(info, detail: detail))
        }
        return (topics + threads).sorted { a, b in
            let x = a.info.last?.at ?? 0, y = b.info.last?.at ?? 0
            return x != y ? x > y : a.n > b.n
        }
    }

    /// Those the tab passes, in two parts: going on, and closed.
    public static func sections(_ items: [RoomTopicListItem], _ filter: RoomTopicListFilter) -> (open: [RoomTopicListItem], closed: [RoomTopicListItem]) {
        let shown = items.filter(filter.passes)
        return (shown.filter { !$0.closed }, shown.filter(\.closed))
    }

    /// The bar's button: how many go on, and whether one the user follows has news.
    /// The chains of answers count too (lead #1514).
    public static func badge(_ detail: RoomDetail) -> (open: Int, news: Bool) {
        (detail.topics.values.filter { $0.closed == nil }.count + detail.threads.count,
         detail.topics.values.contains { $0.news } || detail.threads.values.contains { threadNews($0, detail: detail) })
    }

    /// A chain's answer from another past where the user has read the room to.
    static func threadNews(_ info: RoomTopicInfo, detail: RoomDetail) -> Bool {
        guard let last = info.last, info.replies > 0 else { return false }
        return last.from != RoomSeat.you && last.seq > detail.room.readSeq
    }

    /// As the service says (lead #1523); a service before: the user began it (its first message on the page) or
    /// answered in it (`people` are those who answered).
    static func threadFollowed(_ n: Int, _ info: RoomTopicInfo, detail: RoomDetail, message: (Int) -> RoomMessage?) -> Bool {
        if info.saysFollowing { return info.following }
        return (message(n) ?? detail.message(n))?.from == RoomSeat.you || info.people.contains(RoomSeat.you)
    }
}

package com.agentswitch.kit.api

// Topics v3 (user #833; the Mac's 335fbcbc, room-files topics-v3-spec.md): the page of the topics the user follows in
// every room, a room's own topics listed from its bar, and which of the two Settings shows.

/**
 * A topic's status (user #837: no tasks, only topics) — 待办 / 进行中 / 卡住 / 完成, and whose it is — as the lists and its
 * page show it. The one place a topic's status is read: in a room, the item of `tasks` whose `topic` is the topic's
 * number (`n` is the service's own number for it, never shown).
 */
data class RoomTopicTask(val n: Int, val title: String, val state: RoomTaskState, val owner: String?) {
    /** What a list calls the topic: its title, no number. */
    val label: String get() = title

    companion object {
        /** As `GET /rooms/topics` says it. */
        fun of(task: RoomFollowedTopic.Task?): RoomTopicTask? =
            task?.let { RoomTopicTask(it.n, it.title, RoomTaskState.of(it.state) ?: RoomTaskState.Todo, it.owner) }

        /** In a room: the status given to topic `n`; else one from before topics had them, that its first message is
         *  about (the Mac's taskOf — not another topic's). */
        fun of(n: Int, root: RoomMessage?, tasks: List<RoomTask>): RoomTopicTask? {
            val task = status(n, tasks) ?: root?.task?.let { k -> tasks.firstOrNull { it.n == k && it.topic == null } } ?: return null
            return RoomTopicTask(task.n, task.title, task.state, task.owner)
        }

        /** The item of `tasks` that is topic `n`'s status, to change or take away. */
        fun status(n: Int, tasks: List<RoomTask>): RoomTask? = tasks.firstOrNull { it.topic == n }

        /**
         * The topic a message said in the room is about (user #837: the tag `↗ 标题`, a tap opens it): its `task` is a
         * topic's status, the message is not in a topic and is not that topic's first message.
         */
        fun about(m: RoomMessage, tasks: List<RoomTask>): RoomTask? {
            val n = m.task ?: return null
            if (m.topic != null) return null
            val task = tasks.firstOrNull { it.n == n } ?: return null
            val topic = task.topic ?: return null
            return if (topic == m.seq) null else task
        }

        /** `↗ 登录接口`, the title cut to what fits beside a name. */
        fun tag(title: String?): String {
            if (title.isNullOrEmpty()) return "↗ 话题"
            return "↗ " + if (title.length > 20) title.take(19) + "…" else title
        }

        /** The state as a topic's line says it: 待办 / 进行中 / 卡住 / 完成. */
        fun word(state: RoomTaskState): String = when (state) {
            RoomTaskState.Todo -> "待办"
            RoomTaskState.Doing -> "进行中"
            RoomTaskState.Blocked -> "卡住"
            RoomTaskState.Done -> "完成"
        }
    }
}

/** The Topics page's filters: those with new replies, all followed (the first shown), the closed. */
enum class RoomFollowedFilter(val word: String) {
    News("有新回复"), All("全部关注"), Closed("已结束");

    fun pick(topics: List<RoomFollowedTopic>): List<RoomFollowedTopic> = topics.filter {
        when (this) {
            News -> it.unseen && !it.closed
            All -> !it.closed
            Closed -> it.closed
        }
    }

    companion object {
        val first = All
    }
}

/** What the Topics page and its entry say of a followed topic. */
object RoomFollowedWords {
    /** The entry's count: those with new replies, not closed. */
    fun news(topics: List<RoomFollowedTopic>): Int = RoomFollowedFilter.News.pick(topics).size

    /** Its title: its task's, else its first message's words. */
    fun title(t: RoomFollowedTopic): String = RoomTopicTask.of(t.task)?.label ?: t.title.ifEmpty { "#${t.n}" }

    /**
     * The name a reply's line gives the user (user #2355): the one the list says they go by; null for a member, or when
     * the list says none (then as the rooms last said it, else "You").
     */
    fun name(t: RoomFollowedTopic, handle: String): String? =
        if (handle == RoomSeat.you) t.face(handle)?.name?.takeIf { it.isNotBlank() } else null

    /** The user's seat as the lists give it, the first that has one; null: none does (or a service before `faces`). */
    fun you(topics: List<RoomFollowedTopic>): RoomSeat? = topics.firstNotNullOfOrNull { it.face(RoomSeat.you) }

    /** `…前面还有 N 条` above its last replies; null when they are all of them. */
    fun earlier(t: RoomFollowedTopic): String? = (t.replies - t.recent.size).takeIf { it > 0 && t.recent.isNotEmpty() }?.let { "…前面还有 $it 条" }

    const val empty = "还没有关注的话题"
    const val emptyHint = "你发起或说过话的话题会自动出现在这里；在话题里点「关注」也行。"
}

/** One of a room's topics as its list shows it. */
data class RoomTopicItem(val n: Int, val info: RoomTopicInfo, val title: String, val task: RoomTopicTask?)

/** A room's topic list's filters. */
enum class RoomTopicFilter(val word: String) {
    All("全部"), Following("我关注的"), Tasks("有状态"), Closed("已结");

    fun passes(item: RoomTopicItem): Boolean = when (this) {
        All -> true
        Following -> item.info.followed
        Tasks -> item.task != null
        Closed -> item.info.closed != null
    }
}

/** A room's topics, as the list from its bar has them (the Mac's RoomTopicListPanel). */
object RoomTopicList {
    /**
     * Every topic of the room, the latest reply first. Its title: its task's; else its first message's words when the
     * page has it, the service's `title` when not, `#n` when neither says.
     */
    fun items(detail: RoomDetail, message: (Int) -> RoomMessage?): List<RoomTopicItem> =
        detail.topics.map { (n, info) ->
            val root = message(n)
            val task = RoomTopicTask.of(n, root, detail.tasks)
            val head = root?.takeIf { !it.deleted }?.let { RoomRow.quoteLine(it.text) }?.ifEmpty { null }
            RoomTopicItem(n, info, task?.label ?: head ?: info.title?.ifEmpty { null } ?: "#$n", task)
        }.sortedByDescending { it.info.last?.at ?: 0 }

    /** Those the filter lets through, in two parts: going on, and closed. */
    fun sections(items: List<RoomTopicItem>, filter: RoomTopicFilter): Pair<List<RoomTopicItem>, List<RoomTopicItem>> =
        items.filter(filter::passes).partition { it.info.closed == null }

    /** Its second line's words: `5 条回复 · 最后 @daemon · 16:15`; closed, `结论：…`. */
    fun line(info: RoomTopicInfo, time: (Long) -> String): String {
        info.closed?.let { return "结论：" + RoomText.singleLine(it.text) }
        val last = info.last?.takeIf { info.replies > 0 } ?: return "还没有回复"
        return "${info.replies} 条回复 · 最后 ${if (last.from == RoomSeat.you) RoomYou.word else "@" + last.from} · ${time(last.at)}"
    }

    /** The bar's `话题 N`: those not closed. */
    fun open(detail: RoomDetail): Int = detail.topics.values.count { it.closed == null }

    /** The bar's dot: one the user follows has something unread. */
    fun news(detail: RoomDetail): Boolean = detail.topics.values.any { it.news }
}

/** Where the topics are found (Settings › Rooms, the Mac's RoomTopicEntry): the list's Topics, the room's bar, or both. */
enum class RoomTopicEntry(val rawValue: String, val word: String) {
    Both("both", "两个都要"), List("sidebar", "只要 Topics 入口"), Bar("header", "只要群顶部按钮");

    /** The rooms list has its Topics entry. */
    val inList: Boolean get() = this != Bar

    /** A room's bar has its 话题 button. */
    val inBar: Boolean get() = this != List

    companion object {
        const val key = "rooms.topicEntry"
        fun load(raw: String?): RoomTopicEntry = entries.firstOrNull { it.rawValue == raw } ?: Both
    }
}

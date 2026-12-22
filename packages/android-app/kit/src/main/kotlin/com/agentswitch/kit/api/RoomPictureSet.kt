package com.agentswitch.kit.api

/**
 * The pictures the viewer pages through, and the one it opens on (user #813; the iPhone's and the Mac's `RoomPictureSet`
 * are the same rules): every picture drawn under the messages given, in the order they were sent, each once; one tapped
 * that is not among them after them.
 */
class RoomPictureSet(val items: List<Item>, start: Int) {
    /** [seq]: the message it is in, [from] and [at] who sent it and when. */
    data class Item(val path: String, val from: String, val at: Long, val seq: Int)

    val start: Int = if (items.isEmpty()) 0 else start.coerceIn(0, items.size - 1)

    companion object {
        /**
         * Of [messages] (a deleted one has none), opened on [tapped] in the message [tappedIn]; [cwd]: the folder a member
         * works in, where a path in its words is read from. A picture sent again has one page, where it first was — with
         * the sender and time of the one tapped, when it is that (review #1064, #1106).
         */
        fun of(messages: List<RoomMessage>, tapped: String, tappedIn: RoomMessage, cwd: (String) -> String?): RoomPictureSet {
            val all = LinkedHashMap<String, Item>()
            for (m in messages) for (path in RoomTextFiles.shown(m, cwd(m.from))) {
                if (RoomFilePath.isPicture(path) && path !in all) all[path] = Item(path, m.from, m.at, m.seq)
            }
            // Its place kept when it has one.
            all[tapped] = Item(tapped, tappedIn.from, tappedIn.at, tappedIn.seq)
            return RoomPictureSet(all.values.toList(), all.keys.indexOf(tapped))
        }
    }
}

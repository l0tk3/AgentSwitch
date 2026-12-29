package com.agentswitch.android.demo

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import com.agentswitch.kit.api.ClassicAvatar
import com.agentswitch.kit.api.RemoteSeatModels
import com.agentswitch.kit.api.RoomAvatar
import com.agentswitch.kit.api.RoomAvatarLibrary
import com.agentswitch.kit.api.RoomClaim
import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomFace
import com.agentswitch.kit.api.RoomFile
import com.agentswitch.kit.api.RoomFiles
import com.agentswitch.kit.api.RoomInfo
import com.agentswitch.kit.api.RoomList
import com.agentswitch.kit.api.RoomMessage
import com.agentswitch.kit.api.RoomNotes
import com.agentswitch.kit.api.RoomPeer
import com.agentswitch.kit.api.RoomPeerTerminal
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomStats
import com.agentswitch.kit.api.RoomAttentionItem
import com.agentswitch.kit.api.RoomSummary
import com.agentswitch.kit.api.RoomTask
import com.agentswitch.kit.api.RoomTaskCounts
import com.agentswitch.kit.api.RoomTopicInfo
import com.agentswitch.kit.api.RecordItem
import com.agentswitch.kit.api.RecordStep
import com.agentswitch.kit.api.SeatAsks
import com.agentswitch.kit.api.SeatCard
import com.agentswitch.kit.api.TerminalActivity
import com.agentswitch.kit.api.TerminalInfo
import com.agentswitch.kit.api.TerminalModelOption
import com.agentswitch.kit.api.TerminalPermission
import com.agentswitch.kit.api.TerminalStatus

/**
 * The Rooms tab's sample rooms (docs/chatroom-v0.md §9, §10), for looking at the screens with no Mac: `rooms` (the
 * list), `room` (one room's page), `roommembers` and `roomcard` (who is changing which files), `roomtasks`, `roomtask`
 * and `roomtasknew` (the task list, one task, a new one), `roomfiles` (the shared folder). The room's messages come
 * with files: two pictures (one the user's, one a session's) and two text files, read from [bytes].
 */
object DemoRooms {
    const val room = "ab12cd34ef"
    private const val repo = "/Users/me/Projects/AgentSwitch"
    private const val folder = "/Users/me/.agentswitch/room-files/$room"
    private fun ago(minutes: Int): Long = DemoData.now - minutes * 60_000L

    private val daemonFace = RoomFace(listOf("#.#.#", ".###.", "##.##", ".###.", "#.#.#"), 3)
    private val webFace = RoomFace(listOf("##.##", "#...#", "..#..", "#...#", "##.##"), 2)
    private val docsFace = RoomFace(listOf(".###.", "#.#.#", "#####", "#...#", ".#.#."), 6)

    /** The avatar library as the pickers have it (`GET /rooms/avatars`), a few of each. */
    val avatars = RoomAvatarLibrary(
        faces = listOf(
            RoomAvatarLibrary.Face("f1", listOf("#.#.#", ".###.", "##.##", ".###.", "#.#.#"), 0),
            RoomAvatarLibrary.Face("f2", listOf("##.##", "#...#", "..#..", "#...#", "##.##"), 1),
            RoomAvatarLibrary.Face("f3", listOf(".###.", "#.#.#", "#####", "#...#", ".#.#."), 2),
            RoomAvatarLibrary.Face("f4", listOf("#...#", ".#.#.", "#####", ".#.#.", "#...#"), 4),
            RoomAvatarLibrary.Face("f5", listOf("..#..", ".###.", "##.##", ".###.", "..#.."), 7),
            RoomAvatarLibrary.Face("f6", listOf("#####", "#.#.#", "#####", ".#.#.", "##.##"), 9),
        ),
        art = listOf(
            RoomAvatarLibrary.Art("p1", listOf("611c17", "ab7c51", "ffffff", "876658", "dcd2ce", "d29985", "a26d3d", "44c585", "7dd6aa"), listOf("................", "....00000000....", "...0000000000...", "...0000000000...", "...1111111111...", "...1222112221...", "..112341123411..", "..112221122211..", "...1111111111...", "...1111551111...", "...1115111111...", "....11111111....", ".......66.......", "...6766666676...", "..667777777766..", "..667777788766..")),
            RoomAvatarLibrary.Art("p2", listOf("bd1700", "99673b", "323232", "5b5b5b", "b2b2b2", "405761", "fdfde9", "d29985", "8d5524", "ffeead"), listOf("................", "..000000000000..", ".00000000000000.", ".00000001110100.", ".00000011111100.", ".00000233222200.", ".00004522445210.", ".00022211222260.", ".00111111111100.", ".00111177111100.", ".00111177111100.", ".00.11111111.00.", ".0.....88.....0.", "...8988888898...", "..889988889988..", "..889998899988..")),
            RoomAvatarLibrary.Art("p3", listOf("2e1e05", "6d6251", "cab188", "d0a87d", "ffffff", "d1d8de", "647b90", "c98276", "cb9e6e", "ff6f69"), listOf("....00000010....", "...0000001001...", "..000000100100..", "..000001001000..", "..223333333322..", "..224443344422..", "..335643356433..", "..334443344433..", "...3333333333...", "...3333337333...", "...3337773333...", "....33333333....", ".......88.......", "...8988888898...", "..889988889988..", "..889998899988..")),
            RoomAvatarLibrary.Art("p4", listOf("cab188", "e3bd93", "ffffff", "876658", "c98276", "e0b687", "ff6f69"), listOf("................", "...0000000000...", "..000000000000..", ".00000000000000.", ".00111111111100.", ".00122211222100.", ".00122311223100.", ".00111111111100.", ".00111111111100.", ".00111144111100.", ".00111111411100.", ".00.11111111.00.", ".00....55....00.", ".00665555556600.", "..666655556666..", "..666666666666..")),
        ),
        emoji = listOf("🦊", "🐼", "🐨", "🐯", "🦁", "🐸", "🐙", "🦉", "🐧", "🐢", "🤖", "👾", "👻", "🧠", "🚀", "🔭", "🧪", "⚙️").mapIndexed { i, e -> RoomAvatarLibrary.Emoji("e${i + 1}", e) },
    )

    private val seats = listOf(
        RoomSeat(handle = RoomSeat.you, kind = "user", joinedAt = ago(300), canAdd = true),
        RoomSeat(
            handle = "daemon", terminal = "a1b2c3d4", face = daemonFace,
            avatar = RoomAvatar(avatars.art[1].avatar, ClassicAvatar(id = "e1", emoji = "🦊", bg = 6)), joinedAt = ago(299), canAdd = true, stateName = "busy", kit = true,
            card = SeatCard(agent = "claude-code", name = "daemon", cwd = "$repo/packages/daemon", model = "claude-opus-5-5", effort = "high", profile = "Work", colorName = "mint", mode = "default", sets = true),
        ),
        RoomSeat(
            handle = "web", terminal = "t2", face = webFace,
            avatar = RoomAvatar(avatars.faces[4].avatar, ClassicAvatar(id = "e2", emoji = "🐼", bg = 5)), joinedAt = ago(298), stateName = "idle", kit = true,
            card = SeatCard(agent = "codex", name = "web", cwd = "$repo/packages/web", model = "gpt-6-luna", effort = "medium", mode = "auto", sets = true),
        ),
        RoomSeat(
            handle = "docs", terminal = "t3", face = docsFace, joinedAt = ago(120), addedBy = "daemon", byAgent = true, stateName = "exited", kit = true,
            card = SeatCard(agent = "claude-code", name = "docs", cwd = "$repo/docs", model = "claude-sonnet-4-6", mode = "default"),
        ),
    )

    /**
     * The first member's turn on its card (`roomcard`), as it failed (`roomturnfailed`) or waits for a permission
     * (`roomturnasks`), plus the cross-node remote seat's turn (`roomcardremote`; #6229): its terminal and record items.
     */
    fun turn(handle: String, screen: String?): Pair<TerminalInfo, List<RecordItem>>? {
        fun ago(seconds: Int): Long = System.currentTimeMillis() - seconds * 1000L
        if (handle == "gpu-worker" && screen == "roomcardremote") {
            val info = TerminalInfo(
                id = "term-9a", harness = "claude-code", cwd = "/Users/dev/ml-train", name = "gpu-worker",
                status = TerminalStatus.Idle, createdAt = ago(2700), lastOutputAt = ago(12),
                agentSessionId = "s-gpu", statusSince = ago(45),
            )
            val items = listOf(
                RecordItem(id = "r1", kind = RecordItem.Kind.User, at = ago(95), text = "@gpu-worker 跑一轮 eval benchmark，把延迟分位数发回频道。"),
                RecordItem(id = "r2", kind = RecordItem.Kind.Work, at = ago(50), seconds = 42, steps = listOf(
                    RecordStep(kind = RecordStep.Kind.Read, text = "scripts/eval_bench.py"),
                    RecordStep(kind = RecordStep.Kind.Run, text = "python3 scripts/eval_bench.py --batch 32"),
                )),
            )
            return info to items
        }
        if (handle != "daemon") return null
        val failed = screen == "roomturnfailed"
        val asks = screen == "roomturnasks"
        val info = TerminalInfo(
            id = "a1b2c3d4", harness = "claude-code", cwd = "$repo/packages/daemon", name = "daemon",
            status = if (failed) TerminalStatus.Idle else if (asks) TerminalStatus.Waiting else TerminalStatus.Working,
            createdAt = ago(3600), lastOutputAt = ago(2), agentSessionId = "s-daemon",
            permissions = if (asks) listOf(TerminalPermission(id = "p1", tool = "Bash", summary = "Bash: npm publish --tag next", at = ago(20))) else emptyList(),
            activity = if (failed || asks) null else TerminalActivity(tool = "Bash", target = "npm test -- login", note = "Run the login tests"),
            statusSince = ago(if (failed) 30 else 74),
        )
        val items = listOfNotNull(
            RecordItem(id = "900", kind = RecordItem.Kind.Answer, at = ago(400), text = "接口定了，可以开始了。"),
            RecordItem(id = "1000", kind = RecordItem.Kind.User, at = ago(80), text = "@daemon 密码错误五次后锁十分钟，手机上该显示什么？顺便补上测试。"),
            RecordItem(id = "1100", kind = RecordItem.Kind.Work, at = ago(76), seconds = if (failed) 41 else 0, steps = listOf(
                RecordStep(kind = RecordStep.Kind.Read, text = "packages/daemon/src/api/login.ts"),
                RecordStep(kind = RecordStep.Kind.Edit, text = "packages/daemon/src/api/login.ts", added = 6, removed = 1),
                RecordStep(kind = RecordStep.Kind.Edit, text = "packages/daemon/tests/login.test.ts", added = 24, removed = 0),
            )),
            if (failed) null else RecordItem(id = "1200", kind = RecordItem.Kind.Answer, at = ago(20), text = "锁住时返回 423 和 `retryAfter`，页面按它写还要等几分钟。正在跑测试。"),
        )
        return info to items
    }

    /** [detail] with that member's last turn failed (`roomturnfailed`). */
    val failedDetail: RoomDetail
        get() = detail.copy(seats = detail.seats.map {
            if (it.handle == "daemon") it.copy(stateName = "idle", failed = RoomSeat.Failed(at = ago(1), line = "API Error: 529 overloaded_error", session = RoomSeat.Failed.Session("demo"))) else it
        })

    /** Sample remote model/effort offers (`GET /rooms/:id/seats/:handle/models`; #6229) for `roomcardremote`. */
    fun remoteModels(handle: String): RemoteSeatModels? {
        if (handle != "gpu-worker") return null
        return RemoteSeatModels(
            models = mapOf(
                "claude-code" to listOf(
                    TerminalModelOption(id = "claude-opus-5-5", name = "Opus 5.5", efforts = listOf("low", "medium", "high", "xhigh", "max")),
                    TerminalModelOption(id = "claude-sonnet-4-6", name = "Sonnet 4.6", efforts = listOf("low", "medium", "high")),
                ),
            ),
            efforts = mapOf("claude-code" to listOf("low", "medium", "high", "xhigh", "max")),
        )
    }

    /** [detail] with fenced code blocks (CJK-aligned table, bash, tilde fence, inline triple-backtick) for `roomcode` (#6411). */
    val codeDetail: RoomDetail
        get() = detail.copy(
            room = detail.room.copy(lastSeq = 8, readSeq = 8),
            messages = listOf(
                RoomMessage(
                    seq = 6, from = "daemon", to = listOf("web", RoomSeat.you),
                    text = "@web 对齐清单放代码块里，宽表可横向滚动且内部 `@web` / `#2` 不误解析：\n```text\n模块          | 负责人    | 状态     | 说明\n--------------+-----------+----------+-------------------------------------\nMac 端        | @mac-agy  | 已完成   | RoomText.segments + CodeBlockView\niOS 端        | @ios-agy  | 已完成   | RoomTable.stretches + 横滚等宽\nAndroid 端    | @ui-agy   | 验收中   | RoomTables.segments + CodeBlock #6411\n```",
                    at = ago(6),
                ),
                RoomMessage(
                    seq = 7, from = RoomSeat.you, to = listOf("daemon"),
                    text = "@daemon 本地跑一下 ```ls``` 确认产物，顺便用这个命令验证：\n```bash\n# 验证单测与 Release 构建\n./gradlew --no-daemon :kit:test :app:assembleRelease\n```",
                    at = ago(3),
                ),
                RoomMessage(
                    seq = 8, from = "web", to = listOf(RoomSeat.you),
                    text = "波浪线围栏也一起测了：\n~~~kotlin\nval segments = RoomTables.segments(raw)\nassertTrue(segments.any { it is RoomTables.Segment.Code })\n~~~",
                    at = ago(1),
                ),
            ),
        )

    /** [detail] with live & offline cross-node remote seats plus an `elsewhere` seat (`roommembersremote`, `roomcardremote`; #6064, #6229). */
    val remoteDetail: RoomDetail
        get() = detail.copy(
            seats = detail.seats.map {
                if (it.handle == "web") it.copy(stateName = "waiting", elsewhere = true, asks = SeatAsks(title = "Other room permission"))
                else it
            } + listOf(
                RoomSeat(
                    handle = "gpu-worker", terminal = "term-9a", face = webFace, joinedAt = ago(45),
                    from = "Mac Studio", nodeId = "node-studio", stateName = "idle", kit = true,
                    failed = RoomSeat.Failed(at = ago(1), line = "API Error: 529 overloaded_error", session = RoomSeat.Failed.Session("s-gpu")),
                    card = SeatCard(agent = "claude-code", name = "gpu-worker", cwd = "/Users/dev/ml-train", model = "claude-opus-5-5", effort = "high", node = "Mac Studio", sets = true),
                ),
                RoomSeat(
                    handle = "linux-eval", terminal = "term-8b", face = docsFace, joinedAt = ago(90),
                    from = "Linux GPU", nodeId = "node-linux", stateName = "offline", kit = true,
                    card = SeatCard(agent = "codex", name = "linux-eval", cwd = "/srv/eval", model = "gpt-6-luna", node = "Linux GPU"),
                ),
            ),
        )

    /** Sample mutually-paired peers (`GET /rooms/peers`; #6064) for `roomaddpeers`. */
    fun peers(screen: String?): List<RoomPeer> {
        if (screen != "roomaddpeers") return emptyList()
        return listOf(
            RoomPeer(
                id = "node-studio", name = "Mac Studio", kind = "mac", online = true,
                terminals = listOf(
                    RoomPeerTerminal(id = "term-9a", name = "gpu-trainer", harness = "claude-code", workdir = "/Users/dev/ml-train", status = "working", model = "claude-opus-5-5"),
                    RoomPeerTerminal(id = "term-9b", name = "eval-codex", harness = "codex", workdir = "/Users/dev/eval", status = "idle", model = "gpt-6-luna"),
                ),
            ),
            RoomPeer(id = "node-linux", name = "Linux GPU", kind = "linux", online = false, terminals = emptyList()),
        )
    }

    private val tasks = listOf(
        RoomTask(n = 1, title = "定登录接口", stateName = "done", owner = "daemon", topic = 40, by = RoomSeat.you, createdAt = ago(280), updatedAt = ago(200), note = "接口写在 api.md：POST /login，返回 token 和过期时间"),
        RoomTask(n = 2, title = "服务端实现 /login 和刷新 token", detail = "按 api.md。密码错误五次后锁十分钟；刷新 token 只能用一次。", stateName = "doing", owner = "daemon", by = RoomSeat.you, createdAt = ago(270), updatedAt = ago(35), after = listOf(1), topic = 2),
        RoomTask(n = 3, title = "登录页：表单、错误提示、记住我", stateName = "doing", owner = "web", by = "daemon", createdAt = ago(260), updatedAt = ago(50), after = listOf(1), topic = 3),
        RoomTask(n = 4, title = "联调：登录页接上真实接口", stateName = "blocked", note = "等刷新接口定下字段名", owner = "web", by = RoomSeat.you, createdAt = ago(250), updatedAt = ago(250), after = listOf(2, 3), topic = 1),
        RoomTask(n = 5, title = "写登录流程的说明文档", detail = "放到共享文件夹，给之后接手的人看。", stateName = "todo", by = "daemon", createdAt = ago(110), updatedAt = ago(110), after = listOf(4)),
        RoomTask(n = 6, title = "补登录失败的测试", stateName = "todo", by = "web", createdAt = ago(40), updatedAt = ago(40)),
        RoomTask(n = 7, title = "把旧的 session cookie 逻辑标成废弃", stateName = "done", owner = "docs", by = "daemon", createdAt = ago(100), updatedAt = ago(60), note = "见 deprecations.md"),
    )

    private val claims = listOf(
        RoomClaim(handle = "daemon", paths = listOf("packages/daemon/src/api/login.ts", "packages/daemon/src/auth/", "packages/daemon/tests/login.test.ts", "packages/daemon/src/api/app.ts"), why = "实现 /login", at = ago(30), until = DemoData.now + 25 * 60_000L),
        RoomClaim(handle = "web", paths = listOf("packages/web/src/pages/Login.tsx"), at = ago(12), until = DemoData.now + 18 * 60_000L),
    )

    private val messages = listOf(
        // A table in a message (user #191): seq 2 shows one between its text.
        RoomMessage(seq = 1, from = RoomSeat.you, to = listOf("daemon", "web"), text = "@daemon @web 这周把登录做完。先定接口，要做的事我各开了一个话题，页面草图见图。", at = ago(280), files = listOf("$folder/sketch.jpg")),
        RoomMessage(seq = 2, from = "daemon", to = listOf("web", RoomSeat.you), replyTo = 1, text = "接口定好了 @web @you，见 `api.md`。接口这件完成了，我接着做服务端。\n| 字段 | 类型 | 说明 |\n|---|:--:|---|\n| `token` | string | 登录后的令牌 |\n| `expiresAt` | number | 过期时间，**毫秒** |\n页面那边按这个接。", at = ago(200), files = listOf("$folder/api.md")),
        RoomMessage(seq = 3, from = "web", to = listOf("daemon"), text = "@daemon 收到。登录页我来负责，在改 `Login.tsx`，现在的样子见截图。", at = ago(50), files = listOf("$folder/screens/login.png"), task = 3),
        // A quick answer through its own /btw while busy (docs/chatroom-v0.md §13): `Aside` beside its name.
        RoomMessage(seq = 4, from = "daemon", to = listOf(RoomSeat.you), replyTo = 3, text = "〔快速回答 · /btw〕我在改 `src/auth/` 和 `login.ts`，改完之前先别动这两处。", at = ago(30), task = 2, aside = true),
        // What it said only in its terminal, posted for it (user #586): 「转自终端」 beside its name.
        RoomMessage(seq = 5, from = "docs", to = listOf(RoomSeat.you), text = "@you 旧 cookie 逻辑已标成废弃，清单在共享文件夹的 `deprecations.md`。", at = ago(8), files = listOf("$folder/deprecations.md"), relayed = true),
    )

    /** The sample's room dissolves by itself in a little over five hours (dispatch-rooms/phones.md §2). */
    private val ends = DemoData.now + (5 * 60 + 12) * 60_000L

    val detail = RoomDetail(
        room = RoomInfo(id = room, name = "登录", topic = "这周把登录做完：先定接口，再分头实现。", createdAt = ago(300), lastSeq = 5, readSeq = 4, endsAt = ends, pinnedAt = ago(200)),
        seats = seats, messages = messages,
        notes = RoomNotes(text = "接口：POST /login → { token, expiresAt }\n约定：改公共文件前先在房间里说一声。", at = ago(190), by = "daemon"),
        folder = folder, tasks = tasks, claims = claims,
        // Who has read the user's first message (2026-11-24: `1/2 已读`), and what the work has cost so far.
        reads = mapOf("1" to listOf("daemon"), "2" to listOf("web"), "3" to listOf("daemon")),
        rawTaskStats = mapOf("2" to RoomStats(wakes = 6, chars = 8_400, posts = 4, calls = 11), "3" to RoomStats(wakes = 3, chars = 2_100, posts = 2, calls = 5)),
        // A topic under seq 3 (user #568): its foot says 3 replies, one the user has not read.
        rawTopics = mapOf(
            // Closed with what it came to (one line in the room), and one answered by the user only (user #833's list).
            "40" to RoomTopicInfo(replies = 2, last = RoomTopicInfo.Last(seq = 42, from = "daemon", at = ago(190)), people = listOf(RoomSeat.you, "daemon"), following = true, seen = 42,
                closed = RoomTopicInfo.Closed(at = ago(185), by = RoomSeat.you, text = "接口按 api.md：POST /login → { token, expiresAt }"), title = "登录接口的字段怎么定"),
            "5" to RoomTopicInfo(replies = 1, last = RoomTopicInfo.Last(seq = 10, from = RoomSeat.you, at = ago(6)), people = listOf(RoomSeat.you), following = true, title = "@you 旧 cookie 逻辑已标成废弃"),
            "3" to RoomTopicInfo(replies = 3, last = RoomTopicInfo.Last(seq = 8, from = "daemon", at = ago(12)), people = listOf("web", "daemon", RoomSeat.you), followers = listOf("web", RoomSeat.you), seen = 7,
            // Its last two replies under the message, and the user follows it (user #782).
            following = true, recent = listOf(
                RoomTopicInfo.Reply(seq = 7, from = RoomSeat.you, text = "错误提示放在输入框下面，不要弹窗。", at = ago(30)),
                RoomTopicInfo.Reply(seq = 8, from = "daemon", text = "好，`Login.tsx` 里改成行内提示了，截图稍后发。", at = ago(12)),
            ))),
    )

    /** The seats `GET /rooms/topics` gives a followed topic (user #2355): the members', and the user with a made-up name and avatar. */
    private fun followedFaces(vararg handles: String): List<RoomSeat> = handles.map { h ->
        if (h == RoomSeat.you) RoomSeat(handle = RoomSeat.you, kind = "user", name = "Ada", avatar = RoomAvatar(avatars.art[3].avatar, ClassicAvatar(id = "e9", emoji = "🐧", bg = 2)))
        else seats.first { it.handle == h }.let { RoomSeat(handle = it.handle, kind = it.kind, face = it.face, avatar = it.avatar) }
    }

    /** The topics the user follows (`GET /rooms/topics`, the Topics page, user #782, #833): one unseen with its task, one in another room, one closed. */
    val followed = listOf(
        com.agentswitch.kit.api.RoomFollowedTopic(
            room = room, roomName = "登录", n = 3, title = "@daemon 收到。登录页我来负责，在改 `Login.tsx`，现在的样子见截图。", replies = 4,
            last = com.agentswitch.kit.api.RoomFollowedTopic.Last(8, "daemon", ago(12), "好，`Login.tsx` 里改成行内提示了，截图稍后发。"), unseen = true,
            recent = listOf(
                RoomTopicInfo.Reply(seq = 7, from = RoomSeat.you, text = "错误提示放在输入框下面，不要弹窗。", at = ago(30)),
                RoomTopicInfo.Reply(seq = 8, from = "daemon", text = "好，`Login.tsx` 里改成行内提示了，截图稍后发。", at = ago(12)),
            ),
            task = com.agentswitch.kit.api.RoomFollowedTopic.Task(n = 3, title = "登录页：表单、错误提示、记住我", state = "doing", owner = "web"),
            faces = followedFaces(RoomSeat.you, "daemon", "web"),
        ),
        com.agentswitch.kit.api.RoomFollowedTopic(
            room = "cd34ef56ab", roomName = "文档整理", n = 9, title = "换主题之后构建报的那个警告", replies = 2,
            last = com.agentswitch.kit.api.RoomFollowedTopic.Last(11, RoomSeat.you, ago(1500), "[文件]"),
            recent = listOf(
                RoomTopicInfo.Reply(seq = 10, from = "docs", text = "是 `docusaurus` 的旧配置，换成 `themeConfig` 就好。", at = ago(1520)),
                RoomTopicInfo.Reply(seq = 11, from = RoomSeat.you, text = "", at = ago(1500), files = 1),
            ),
            faces = followedFaces("docs", RoomSeat.you),
        ),
        com.agentswitch.kit.api.RoomFollowedTopic(
            room = room, roomName = "登录", n = 40, title = "登录接口的字段怎么定", replies = 2,
            last = com.agentswitch.kit.api.RoomFollowedTopic.Last(42, "daemon", ago(190), "接口写进 `api.md` 了。"), closed = true,
            recent = listOf(RoomTopicInfo.Reply(seq = 42, from = "daemon", text = "接口写进 `api.md` 了。", at = ago(190))),
            faces = followedFaces("daemon"),
        ),
    )

    /** The topic under seq 3 whole, as `GET /rooms/:id/messages?topic=3` gives it: the message first, then its replies
     *  and the answer to it said in the room (seq 4, user #724), each where it falls. */
    val topics: Map<Int, List<RoomMessage>> = mapOf(3 to listOf(
        messages[2],
        messages[3],
        RoomMessage(seq = 6, from = "daemon", to = listOf("web"), text = "@web 登录按钮的禁用态用 `opacity: 0.4`，和设置页一致。", at = ago(44), topic = 3),
        RoomMessage(seq = 7, from = RoomSeat.you, to = listOf("web", "daemon"), text = "错误提示放在输入框下面，不要弹窗。", at = ago(30), topic = 3),
        RoomMessage(seq = 8, from = "daemon", to = listOf(RoomSeat.you), text = "好，`Login.tsx` 里改成行内提示了，截图稍后发。", at = ago(12), topic = 3),
    ))

    val files = RoomFiles(
        folder = folder,
        files = listOf(
            RoomFile("deprecations.md", size = 1_840, modifiedAt = ago(9)),
            RoomFile("screens/login-error.png", size = 284_112, modifiedAt = ago(48)),
            RoomFile("screens/login.png", size = 301_577, modifiedAt = ago(52)),
            RoomFile("api.md", size = 4_206, modifiedAt = ago(201)),
            RoomFile("sketch.jpg", size = 96_420, modifiedAt = ago(281)),
            RoomFile("data/users-sample.json", size = 12_403_200, modifiedAt = ago(60 * 26)),
        ),
    )

    /** A made-up picture: a page with a form on it — a title, two fields, a button in `accent`. */
    private fun picture(width: Int, height: Int, ground: Int, accent: Int, format: Bitmap.CompressFormat): ByteArray {
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val c = Canvas(bitmap)
        val paint = Paint()
        fun fill(color: Int, x: Float, y: Float, w: Float, h: Float) { paint.color = color; c.drawRect(x, y, x + w, y + h, paint) }
        val light = Color.red(ground) > 128
        val ink = if (light) Color.rgb(40, 40, 46) else Color.rgb(232, 232, 236)
        val field = if (light) Color.rgb(226, 226, 232) else Color.rgb(52, 52, 60)
        fill(ground, 0f, 0f, width.toFloat(), height.toFloat())
        val left = width * 0.14f
        val wide = width * 0.72f
        fill(ink, left, height * 0.14f, wide * 0.45f, height * 0.05f)
        fill(field, left, height * 0.3f, wide, height * 0.1f)
        fill(field, left, height * 0.46f, wide, height * 0.1f)
        fill(accent, left, height * 0.66f, wide, height * 0.11f)
        val out = java.io.ByteArrayOutputStream()
        bitmap.compress(format, 85, out)
        bitmap.recycle()
        return out.toByteArray()
    }

    /** The room's files as their bytes, by where each would be on the Mac: the timeline's pictures and what a tap opens. */
    val bytes: Map<String, ByteArray> by lazy {
        mapOf(
            "$folder/sketch.jpg" to picture(640, 480, Color.rgb(246, 244, 238), Color.rgb(60, 60, 68), Bitmap.CompressFormat.JPEG),
            "$folder/screens/login.png" to picture(390, 720, Color.rgb(22, 22, 26), Color.rgb(255, 45, 85), Bitmap.CompressFormat.PNG),
            "$folder/screens/login-error.png" to picture(390, 720, Color.rgb(22, 22, 26), Color.rgb(255, 159, 10), Bitmap.CompressFormat.PNG),
            "$folder/api.md" to "# 登录接口\n\n## POST /login\n\n请求：`{ \"name\": string, \"password\": string }`\n\n返回：`{ \"token\": string, \"expiresAt\": number }`\n\n- 密码错误五次后锁十分钟。\n- 刷新 token 只能用一次。\n".toByteArray(),
            "$folder/deprecations.md" to "# 废弃清单\n\n- `session` cookie：改用 token，下个版本删除。\n- `GET /whoami`：改用 `GET /me`。\n".toByteArray(),
        )
    }

    /** 等你处理 in the sample: a task stuck, a question to the user. */
    val attention = listOf(
        RoomAttentionItem(room = room, roomName = "登录", kind = "blocked", task = 4, topic = 1, handle = "web", text = "联调：登录页接上真实接口：等刷新接口定下字段名", at = ago(20)),
        RoomAttentionItem(room = room, roomName = "登录", kind = "question", handle = "docs", seq = 5, text = "旧 cookie 逻辑已标成废弃，清单在共享文件夹的 `deprecations.md`。", at = ago(8)),
    )

    /** Sample with >3 mentions (`roomsmany`, #5219) to verify urgent-first ordering and `Show N More` collapse. */
    val manyAttention = listOf(
        RoomAttentionItem(room = room, roomName = "登录", kind = "question", handle = "docs", seq = 5, text = "旧 cookie 逻辑已标成废弃，清单在 `deprecations.md`。", at = ago(8)),
        RoomAttentionItem(room = room, roomName = "登录", kind = "blocked", task = 4, topic = 1, handle = "web", text = "联调：登录页接上真实接口：等刷新接口定下字段名", at = ago(20)),
        RoomAttentionItem(room = room, roomName = "登录", kind = "permission", handle = "daemon", text = "Bash: npm test", at = ago(5)),
        RoomAttentionItem(room = "cd34ef56ab", roomName = "文档整理", kind = "question", handle = "docs", seq = 12, text = "确认一下 **v1.5.34** 的发布说明是否保留旧链接", at = ago(14)),
        RoomAttentionItem(room = desk, roomName = "调度台", kind = "question", handle = "dispatch", seq = 31, text = "是否现在切到下一个任务？", at = ago(3)),
    )

    const val desk = "de5k000001"

    /** The dispatch desk (调度台): the user and the dispatch session; what the user says there is for it, no `@`. */
    val deskDetail = RoomDetail(
        room = RoomInfo(id = desk, name = "调度台", topic = "你和调度", createdAt = ago(4000), lastSeq = 2, readSeq = 1, desk = true),
        seats = listOf(
            RoomSeat(handle = RoomSeat.you, kind = "user", joinedAt = ago(4000), canAdd = true),
            RoomSeat(
                handle = "dispatch", terminal = "d1", face = RoomFace(listOf("#...#", ".#.#.", "#####", ".#.#.", "#...#"), 4), joinedAt = ago(4000), canAdd = true, stateName = "idle", kit = true,
                avatar = RoomAvatar(avatars.art[2].avatar, ClassicAvatar(id = "e11", emoji = "🤖", bg = 7)),
                card = SeatCard(agent = "claude-code", name = "dispatch", cwd = "/Users/me/AgentSwitch/Dispatch", model = "claude-opus-5-5", profile = "Work", colorName = "mint", mode = "default"),
            ),
        ),
        messages = listOf(
            RoomMessage(seq = 1, from = RoomSeat.you, to = listOf("dispatch"), text = "登录这周要做完，盯一下进度。", at = ago(30)),
            RoomMessage(seq = 2, from = "dispatch", to = listOf(RoomSeat.you), replyTo = 1, text = "登录那边联调卡住了，等刷新接口定字段名；我去问 @daemon。", at = ago(6)),
        ),
    )

    val list = RoomList(listOf(
        // The dispatch desk, listed first (调度台).
        RoomSummary(
            id = desk, name = "调度台", topic = "你和调度", createdAt = ago(4000), members = 2, desk = true,
            last = RoomSummary.Last(seq = 31, from = "dispatch", text = "登录那边联调卡住了，等刷新接口定字段名；我去问 @daemon。", at = ago(6)), unread = 1,
        ),
        RoomSummary(
            id = room, name = "登录", topic = detail.room.topic, createdAt = ago(300), members = 4,
            faces = listOf(RoomSummary.Sitter("daemon", daemonFace), RoomSummary.Sitter("web", webFace), RoomSummary.Sitter("docs", docsFace)),
            last = RoomSummary.Last(seq = 5, from = "docs", text = messages.last().text, at = ago(8)), unread = 1, forYou = true,
            tasks = RoomTaskCounts(todo = 3, doing = 2, done = 2), attention = 2, endsAt = ends, pinnedAt = ago(200),
        ),
        RoomSummary(id = "cd34ef56ab", name = "文档整理", topic = "换主题之后的构建问题", paused = true, createdAt = ago(3000), members = 2, last = RoomSummary.Last(seq = 12, from = RoomSeat.you, text = "先停一下，明天再说", at = ago(1400))),
    ))

    /** Sample rooms list & mentions with fenced code blocks for `roomsfencepreview` (#6460). */
    val fencePreviewList = RoomList(listOf(
        RoomSummary(
            id = desk, name = "调度台", topic = "你和调度", createdAt = ago(4000), members = 2, desk = true,
            last = RoomSummary.Last(seq = 31, from = "dispatch", text = "```bash\n./gradlew :kit:test :app:assembleRelease\n```", at = ago(4)), unread = 1,
        ),
        RoomSummary(
            id = room, name = "登录", topic = detail.room.topic, createdAt = ago(300), members = 4,
            faces = listOf(RoomSummary.Sitter("daemon", daemonFace), RoomSummary.Sitter("web", webFace), RoomSummary.Sitter("docs", docsFace)),
            last = RoomSummary.Last(seq = 9, from = "daemon", text = "跑一下 ```ls```，命令：\n```kotlin\nval clean = RoomText.singleLine(raw)", at = ago(2)), unread = 2, forYou = true,
            tasks = RoomTaskCounts(todo = 3, doing = 2, done = 2), attention = 1, endsAt = ends, pinnedAt = ago(200),
        ),
        RoomSummary(
            id = "cd34ef56ab", name = "文档整理", topic = "换主题之后的构建问题", createdAt = ago(3000), members = 2,
            last = RoomSummary.Last(seq = 15, from = "web", text = "波浪线围栏：\n~~~diff\n- oldLine\n+ newLine\n~~~", at = ago(15)),
        ),
    ))

    val fencePreviewAttention = listOf(
        RoomAttentionItem(
            room = room, roomName = "登录", kind = "question", handle = "daemon", seq = 9,
            text = "请核对 `api.md`：\n```json\n{\"status\": \"ok\"}\n```", at = ago(2),
        ),
    )
}

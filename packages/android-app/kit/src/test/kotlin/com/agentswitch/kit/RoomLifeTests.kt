package com.agentswitch.kit

import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomInfo
import com.agentswitch.kit.api.RoomLife
import com.agentswitch.kit.api.RoomResumed
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomList
import com.agentswitch.kit.support.KitJson
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/** A room's life on the phone (dispatch-rooms/phones.md): Resume / Resume All, and `x 后解散`. */
class RoomLifeTests {
    private val now = 1_800_000_000_000L
    private val min = 60_000L

    @Test
    fun dissolvesInMinutesHoursOrDaysRoundedAsTheMacSaysIt() {
        assertNull(RoomLife.says(null, now))
        assertEquals("23 分钟后解散", RoomLife.says(now + 23 * min, now))
        assertEquals("23 分钟后解散", RoomLife.says(now + 22 * min + 31_000, now))
        assertEquals("1 分钟后解散", RoomLife.says(now + 5_000, now))
        assertEquals("1 分钟后解散", RoomLife.says(now - 1, now))
        assertEquals("59 分钟后解散", RoomLife.says(now + 59 * min, now))
        assertEquals("1 小时后解散", RoomLife.says(now + 60 * min - 1, now))
        assertEquals("2 小时后解散", RoomLife.says(now + 119 * min, now))
        assertEquals("5 小时后解散", RoomLife.says(now + 5 * 60 * min, now))
        assertEquals("3 天后解散", RoomLife.says(now + 3 * 24 * 60 * min, now))
    }

    @Test
    fun endsAtIsReadWhereItIsAndAbsentWhereNot() {
        val list = KitJson.decodeFromString(RoomList.serializer(), """{"rooms":[{"id":"a","endsAt":1800000600000},{"id":"b"}]}""")
        assertEquals(1_800_000_600_000L, list.rooms[0].endsAt)
        assertNull(list.rooms[1].endsAt)
        val detail = KitJson.decodeFromString(RoomDetail.serializer(), """{"room":{"id":"a","endsAt":1800000600000}}""")
        assertEquals(1_800_000_600_000L, detail.room.endsAt)
    }

    @Test
    fun theBannerNamesEveryEndedMember() {
        fun seat(h: String, state: String) = RoomSeat(handle = h, terminal = "t-$h", stateName = state)
        val one = RoomDetail(RoomInfo("r"), seats = listOf(RoomSeat(handle = RoomSeat.you, kind = "user"), seat("a", "exited"), seat("b", "idle")))
        assertEquals("@a 的会话已经结束。", RoomLife.endedSays(one))
        assertEquals("Resume", RoomLife.resumeWord(RoomLife.ended(one).size))
        val two = one.copy(seats = one.seats + seat("c", "exited"))
        assertEquals("@a @c 的会话已经结束。", RoomLife.endedSays(two))
        assertEquals("Resume All", RoomLife.resumeWord(RoomLife.ended(two).size))
        assertNull(RoomLife.endedSays(one.copy(seats = one.seats.take(1) + seat("b", "idle"))))
    }

    @Test
    fun aResumeSaysEachFailureAndNothingWhenAllWent() {
        val r = KitJson.decodeFromString(RoomResumed.serializer(), """{"resumed":["a"],"failed":[{"handle":"b","error":"会话记录不在了"},{"handle":"c","error":"目录不存在"}]}""")
        assertEquals("@b：会话记录不在了\n@c：目录不存在", r.problem)
        assertNull(KitJson.decodeFromString(RoomResumed.serializer(), """{"resumed":["a","b"],"failed":[]}""").problem)
    }
}

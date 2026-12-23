package com.agentswitch.kit

import com.agentswitch.kit.api.*
import com.agentswitch.kit.storage.ResponseCache
import com.agentswitch.kit.support.KitJson
import kotlin.test.*
import kotlinx.coroutines.test.runTest

/**
 * A room's page reads only what is new, the room whole now and then (user #2488, connection-2476 plan §5;
 * batch2-item5.md, agreed in #2711 and #2718).
 */
class RoomReadsTests {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)
    private val info = KitJson.decodeFromString(RoomInfo.serializer(), """{"id":"r","name":"dev","createdAt":1,"lastSeq":0,"readSeq":0}""")

    private fun message(seq: Int, text: String = "m$seq") = RoomMessage(seq = seq, from = "web", text = text, at = 1)
    private fun room(vararg seqs: Int, text: (Int) -> String = { "m$it" }) = RoomDetail(room = info, messages = seqs.map { message(it, text(it)) })
    private fun range(from: Int, count: Int) = RoomDetail(room = info, messages = (from until from + count).map { message(it) })

    @Test
    fun withMessagesReadOnlyThoseAfterAreAskedForAndAddedInOrderOnce() {
        val reads = RoomReads(now = { 0 })
        val first = reads.next()
        assertNull(first.after, "the first read is whole")
        val whole = reads.took(first, room(1, 2, 3) to "W", null) as RoomReads.Take.Room
        assertEquals(listOf(1, 2, 3), whole.detail.messages.map { it.seq })
        val next = reads.next()
        assertEquals(3, next.after)
        assertNull(next.etag, "a whole read's version is not an after's")
        val added = reads.took(next, room(3, 4, 5) to "X", whole.detail) as RoomReads.Take.Room
        assertEquals(listOf(1, 2, 3, 4, 5), added.detail.messages.map { it.seq })
        assertFalse(added.startOver)
        // After 5 now: the version of "after 3" is not this one's.
        val then = reads.next()
        assertEquals(5, then.after)
        assertNull(then.etag)
        assertEquals(listOf(1, 2, 3, 4, 5), (reads.took(then, room() to "Y", added.detail) as RoomReads.Take.Room).detail.messages.map { it.seq })
        assertEquals(RoomReads.Ask(4, 5, "Y"), reads.next(), "the same after: its own version")
        // At most the last 200 stand in the room the page has (the rest is in what the page kept).
        val long = reads.took(reads.next(), range(6, 300) to "Z", added.detail) as RoomReads.Take.Room
        assertEquals(RoomReads.whole, long.detail.messages.size)
        assertEquals(305, long.detail.messages.last().seq)
        assertEquals((6..305).toList(), long.messages.map { it.seq }, "every one that came, for the page to keep (review #2754)")
    }

    @Test
    fun wholeEveryThirtySecondsAfterAFailureAndWhenAskedAndItSeesWhatChangedOnOlderOnes() {
        var clock = 0L
        val reads = RoomReads(now = { clock })
        val shown = (reads.took(reads.next(), room(1, 2, 3) to "W", null) as RoomReads.Take.Room).detail
        clock = 29_999
        assertEquals(3, reads.next().after)
        clock = 30_000
        val due = reads.next()
        assertEquals(RoomReads.Ask(3, null, "W"), due, "whole, with its own version")
        // Message 2 deleted meanwhile: only a whole read says so.
        val seen = reads.took(due, room(1, 2, 3) { if (it == 2) "" else "m$it" } to "W2", shown) as RoomReads.Take.Room
        assertEquals("", seen.detail.messages[1].text)
        // Unchanged since: a whole read all the same (the clock starts over).
        clock = 60_000
        val same = reads.next()
        assertNull(same.after)
        assertEquals(RoomReads.Take.Same, reads.took(same, null, seen.detail))
        clock = 60_001
        assertEquals(3, reads.next().after)
        // A read that failed (the connection gone and back): the next is whole.
        val failing = reads.next()
        reads.failed(failing)
        assertNull(reads.next().after)
        assertNull(reads.next().after, "until a whole one is taken")
        reads.took(reads.next(), null, seen.detail)
        assertEquals(3, reads.next().after)
        // Back on screen, another address: whole.
        reads.again()
        assertNull(reads.next().after)
    }

    @Test
    fun exactlyAsManyAsComeAtMostMeansThereMayBeMoreAndTheRoomIsReadWholeAtOnce() {
        val reads = RoomReads(now = { 0 })
        val shown = (reads.took(reads.next(), room(1, 2, 3) to "W", null) as RoomReads.Take.Room).detail
        val after = reads.next()
        val many = reads.took(after, range(4, RoomReads.most) to "X", shown)
        assertEquals((4..1003).toList(), (many as RoomReads.Take.Again).messages.map { it.seq }, "said to what waits to be sent (review #2777)")
        val whole = reads.next()
        assertNull(whole.after)
        val again = reads.took(whole, range(1100, RoomReads.whole) to "W2", null) as RoomReads.Take.Room
        assertEquals(1299, reads.next().after)
        assertEquals(1100, again.detail.messages.first().seq)
        // One fewer: all there is.
        val fewer = reads.took(reads.next(), range(1300, RoomReads.most - 1) to "Y", again.detail)
        assertTrue(fewer is RoomReads.Take.Room)
    }

    @Test
    fun aWholeReadThatDoesNotReachWhatThePageHasStartsItOver() {
        var clock = 0L
        val reads = RoomReads(now = { clock })
        reads.took(reads.next(), room(1, 2, 3) to "W", null)
        reads.again()
        // Long gone: the last 200 all after 3 — what lies between is not known.
        val far = reads.took(reads.next(), range(500, RoomReads.whole) to "W2", null) as RoomReads.Take.Room
        assertTrue(far.startOver)
        assertEquals(699, reads.next().after)
        // The last 200 reach back over what the page has: it goes on from there.
        reads.again()
        val near = reads.took(reads.next(), range(600, RoomReads.whole) to "W3", null) as RoomReads.Take.Room
        assertFalse(near.startOver)
        reads.again()
        val fewer = reads.took(reads.next(), range(900, 10) to "W4", null) as RoomReads.Take.Room
        assertFalse(fewer.startOver, "fewer than 200: all there is in the room")
    }

    @Test
    fun answersAreTakenInTheOrderTheReadsWentWholeOrNot() {
        val reads = RoomReads(now = { 0 })
        val shown = (reads.took(reads.next(), room(1, 2, 3) to "W", null) as RoomReads.Take.Room).detail
        val early = reads.next()
        reads.again()
        val later = reads.next()
        assertEquals(3, early.after)
        assertNull(later.after)
        assertTrue(reads.took(later, room(1, 2, 3, 4) to "W2", shown) is RoomReads.Take.Room)
        assertEquals(RoomReads.Take.Late, reads.took(early, room(4) to "X", shown), "late: let go")
        // A failure of a read before the one taken says nothing of the connection now, nor is it the page's.
        assertFalse(reads.failed(early))
        assertEquals(4, reads.next().after)
        // A failure taken in its turn (review #2760): an answer to a read before it is late, the page keeps saying so.
        val before = reads.next()
        reads.again()
        val failing = reads.next()
        assertTrue(reads.failed(failing))
        assertEquals(RoomReads.Take.Late, reads.took(before, room(5) to "X2", shown))
    }

    @Test
    fun anAnswerToAReadSentBeforeTheRoomWasWantedWholeDoesNotStandForIt() {
        val reads = RoomReads(now = { 0 })
        val shown = (reads.took(reads.next(), room(1, 2, 3) to "W", null) as RoomReads.Take.Room).detail
        val out = reads.next()
        reads.again()
        reads.took(out, room(4) to "X", shown)
        assertNull(reads.next().after, "still whole")
    }

    @Test
    fun aReadOfTheNewGoesWithAfterAndIsNotKeptForTheNextStart() = runTest {
        val transport = FakeTransport({ req, _ ->
            val body = if (req.url.contains("after=")) """{"room":{"id":"r","name":"dev","createdAt":1,"lastSeq":4,"readSeq":0},"messages":[{"seq":4,"from":"web","text":"new","at":1}]}"""
            else """{"room":{"id":"r","name":"dev","createdAt":1,"lastSeq":3,"readSeq":0},"messages":[{"seq":3,"from":"web","text":"old","at":1}]}"""
            body.toByteArray() to com.agentswitch.kit.api.HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to "E"))
        })
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "t")
        api.cache = ResponseCache(java.nio.file.Files.createTempDirectory("reads").toFile())
        api.room("r", null)
        api.room("r", "E", after = 3)
        assertEquals(listOf("main=1", "main=1&after=3"), transport.requests.map { java.net.URI(it.url).rawQuery })
        assertEquals("E", transport.requests.last().headers["If-None-Match"])
        val kept = api.cached(listOf("rooms", "r"), RoomDetail.serializer())
        assertEquals(listOf(3), kept?.first?.messages?.map { it.seq }, "the whole read is kept, not the new only")
        assertFalse(ResponseCache.keeps(listOf("rooms", "r"), listOf(URLQueryItem("main", "1"), URLQueryItem("after", "3"))))
    }

    /**
     * Review #2756: each kind's 304 says the room is as that kind's last answer had it — not as the other kind's that
     * came since.
     */
    @Test
    fun anUnchangedOfOneKindBringsBackTheRoomAsThatKindLastHadIt() {
        var clock = 0L
        val reads = RoomReads(now = { clock })
        fun named(name: String, vararg seqs: Int) = RoomDetail(room = info.copy(name = name), messages = seqs.map { message(it) })
        val a = (reads.took(reads.next(), named("A", 1, 2, 3) to "W", null) as RoomReads.Take.Room).detail
        val afterB = reads.next()
        val b = (reads.took(afterB, named("B") to "X", a) as RoomReads.Take.Room).detail
        assertEquals("B", b.room.name)
        assertEquals(listOf(1, 2, 3), b.messages.map { it.seq })
        // Named A again: the whole read's version is the one again.
        clock = 30_000
        val whole = reads.next()
        assertEquals("W", whole.etag)
        val back = reads.took(whole, null, b) as RoomReads.Take.Room
        assertEquals("A", back.detail.room.name)
        assertEquals(listOf(1, 2, 3), back.detail.messages.map { it.seq })
        // And B again: the after's version.
        val after = reads.next()
        assertEquals(RoomReads.Ask(after.ticket, 3, "X"), after)
        assertEquals("B", (reads.took(after, null, back.detail) as RoomReads.Take.Room).detail.room.name)
        // Unchanged since what the page shows: nothing.
        assertEquals(RoomReads.Take.Same, reads.took(reads.next(), null, b))
    }

    /** Review #2759: what the page kept from the last time counts as read: a whole read that does not reach it starts over. */
    @Test
    fun whatThePageKeptFromTheLastTimeCountsAsRead() {
        val reads = RoomReads(now = { 0 })
        reads.known(range(1, RoomReads.whole).messages)
        val far = reads.took(reads.next(), range(501, RoomReads.whole) to "W", range(1, RoomReads.whole)) as RoomReads.Take.Room
        assertTrue(far.startOver)
        val near = RoomReads(now = { 0 }).also { it.known(range(1, RoomReads.whole).messages) }
        assertFalse((near.took(near.next(), range(150, RoomReads.whole) to "W", null) as RoomReads.Take.Room).startOver)
    }

    /** Names are other members' now (lead #4780): nothing read or on its way counts, the next is whole with no version. */
    @Test
    fun anewNothingOnItsWayIsTakenAndTheNextIsWhole() {
        val reads = RoomReads(now = { 0 })
        val shown = (reads.took(reads.next(), room(1, 2, 3) to "W", null) as RoomReads.Take.Room).detail
        val whole = reads.next(); val fails = reads.next()
        reads.anew()
        assertNull(reads.reached)
        assertEquals(RoomReads.Take.Late, reads.took(whole, room(1, 2, 3, 4) to "X", shown))
        assertEquals(RoomReads.Take.Late, reads.took(whole, null, shown))
        assertFalse(reads.failed(fails))
        val next = reads.next()
        assertNull(next.after); assertNull(next.etag)
        assertEquals(listOf(1, 2), (reads.took(next, room(1, 2) to "Y", shown) as RoomReads.Take.Room).detail.messages.map { it.seq })
        assertEquals(2, reads.next().after)
    }

    @Test
    fun aNameIsTheSameMembersByItsNumberElseByWhenItCameAndItsTerminal() {
        fun seat(handle: String, member: String?, terminal: String? = "t", at: Long = 1, left: Long? = null) = RoomSeat(handle = handle, terminal = terminal, joinedAt = at, left = left, member = member)
        fun same(was: List<RoomSeat>, now: List<RoomSeat>) = RoomDetail(room = info, seats = now).sameNames(RoomDetail(room = info, seats = was))
        val web = seat("web", "A")
        assertTrue(same(listOf(web), listOf(web, seat("new", "N"))))
        assertTrue(same(listOf(web), listOf(seat("web", "A", terminal = "t9", left = 5))))
        assertFalse(same(listOf(web), listOf(seat("web", "B"))), "taken back, or another of the same time")
        assertFalse(same(listOf(web), listOf(seat("bo", "A"))), "renamed")
        // A service without numbers, and one updated meanwhile.
        val old = seat("web", null)
        assertTrue(same(listOf(old), listOf(seat("web", null, terminal = "t9"))))
        assertTrue(same(listOf(old), listOf(web)))
        assertFalse(same(listOf(old), listOf(seat("web", "A", terminal = "t9"))), "not known to be the same one")
        assertFalse(same(listOf(old), listOf(seat("web", null, at = 2))))
        assertFalse(same(listOf(old), listOf(seat("bo", null), seat("web", null, terminal = "t2"))))
        // Brought with a room, neither has a terminal, both of one time: nothing changed.
        val brought = listOf(seat("a", null, terminal = null), seat("b", null, terminal = null))
        assertTrue(same(brought, brought))
    }
}

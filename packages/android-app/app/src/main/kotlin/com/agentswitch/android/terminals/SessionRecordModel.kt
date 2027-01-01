package com.agentswitch.android.terminals

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.PlanEntry
import com.agentswitch.kit.api.RecordItem
import com.agentswitch.kit.api.RecordUsage
import com.agentswitch.kit.api.SessionRecord
import com.agentswitch.kit.api.SessionSummary
import com.agentswitch.kit.api.sessionRecord
import com.agentswitch.kit.api.sessionRecordVersioned
import kotlinx.coroutines.CancellationException

/**
 * A session's record on the phone (docs/simple-view-v0.md §2, §4): the latest page, the earlier ones the user asked
 * for, the agent's own task list, how full its context is and the mode it last named. Read again when the Mac says
 * the record changed, and on a timer as a fallback (OpenCode, an older Mac). Main thread only.
 *
 * `demo`: what a page without a Mac shows (the iPhone's `DemoData.sessionRecord(harness:id:)` in a debug build); null
 * in the app, where a page without a Mac reads nothing.
 */
@Stable
class SessionRecordModel(private val demo: ((harness: String, id: String) -> SessionRecord)? = null) {
    var items: List<RecordItem> by mutableStateOf(emptyList())
        private set
    var plan: List<PlanEntry> by mutableStateOf(emptyList())
        private set
    var usage: RecordUsage? by mutableStateOf(null)
        private set
    var mode: String? by mutableStateOf(null)
        private set
    var session: SessionSummary? by mutableStateOf(null)
        private set

    /** There is more before what is shown. */
    var more: Boolean by mutableStateOf(false)
        private set

    /** Read at least once (an empty record is then really empty). */
    var loaded: Boolean by mutableStateOf(false)
        private set
    var loadingEarlier: Boolean by mutableStateOf(false)
        private set
    var error: String? by mutableStateOf(null)

    private var cursor: Long = 0
    private var etag: String? = null
    private var harness = ""
    private var sessionId: String? = null
    private var pageEpoch: Long = 0
    private var earlierReqSeq: Long = 0
    private var activeEarlierReqId: Long = 0
    private var reading = false
    private var again = false

    /**
     * Which session this is the record of. A terminal just started has none until its agent says; one that changes
     * (a `/clear`, a fork) starts the record over.
     */
    fun follow(harness: String, session: String?) {
        if (harness == this.harness && session == sessionId) return
        pageEpoch += 1
        activeEarlierReqId = 0
        this.harness = harness
        sessionId = session
        items = emptyList()
        plan = emptyList()
        usage = null
        mode = null
        this.session = null
        more = false
        cursor = 0
        etag = null
        loaded = session == null
        loadingEarlier = false
        error = null
    }

    val hasSession: Boolean get() = sessionId != null

    /**
     * The latest page (with ETag / `304 Not Modified`; #6312). Asked for again while one is on its way, it is read
     * once more after that one. Returns `true` when new data was applied, `false` on `304` or no update.
     */
    suspend fun refresh(api: AgentSwitchAPI?): Boolean {
        val id = sessionId ?: return false
        val h = harness
        if (reading) { again = true; return false }
        reading = true
        var updated = false
        try {
            do {
                again = false
                if (h != harness || id != sessionId) return updated
                if (api == null) {
                    demo?.let { take(it(h, id)); updated = true }
                    return updated
                }
                // The record as it was last time, while this read is on its way (ResponseCache).
                if (!loaded) api.cached(listOf("sessions", h, id, "record"), com.agentswitch.kit.api.SessionRecord.serializer())?.let { take(it.first) }
                try {
                    val reply = api.sessionRecordVersioned(h, id, etag = etag)
                    if (h != harness || id != sessionId) return updated
                    if (reply == null) {
                        // 304 Not Modified: keep current items and clear any transient error.
                        loaded = true
                        error = null
                    } else {
                        etag = reply.second
                        take(reply.first)
                        error = null
                        updated = true
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: APIError.Http) {
                    // Not listed yet (a session seconds old), or gone.
                    if (h == harness && id == sessionId) {
                        if (e.status == 404) loaded = true else if (!loaded) error = e.message
                    }
                } catch (e: Exception) {
                    if (h == harness && id == sessionId && !loaded) error = e.message ?: e.toString()
                }
            } while (again)
        } finally {
            reading = false
        }
        return updated
    }

    /** The page before the earliest shown. */
    suspend fun earlier(api: AgentSwitchAPI?) {
        val id = sessionId
        val h = harness
        if (api == null || id == null || !more || loadingEarlier) return
        val before = cursor
        val epoch = pageEpoch
        val reqId = ++earlierReqSeq
        activeEarlierReqId = reqId
        loadingEarlier = true
        try {
            val page = api.sessionRecord(h, id, limit = 80, before = before)
            if (h != harness || id != sessionId || epoch != pageEpoch || before != cursor || reqId != activeEarlierReqId) return
            val known = items.mapTo(HashSet()) { it.id }
            items = page.items.filter { it.id !in known } + items
            cursor = page.cursor
            more = page.more
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (h == harness && id == sessionId && epoch == pageEpoch && before == cursor && reqId == activeEarlierReqId) {
                error = e.message ?: e.toString()
            }
        } finally {
            if (epoch == pageEpoch && reqId == activeEarlierReqId) {
                activeEarlierReqId = 0
                loadingEarlier = false
            }
        }
    }

    /**
     * The latest page over what is held: earlier pages stay, the page's own stretch is replaced (its last run of work
     * may have grown, a queued message may have been read).
     */
    private fun take(page: SessionRecord) {
        session = page.session
        plan = page.plan
        usage = page.usage
        mode = page.mode
        try {
            val first = page.items.firstOrNull()?.offset
            val earliest = items.firstOrNull()?.offset
            val last = items.lastOrNull { it.offset != null }?.offset
            val sameHeadInPlace = first != null &&
                earliest == first &&
                items.firstOrNull()?.id == page.items.firstOrNull()?.id &&
                items.firstOrNull()?.at == page.items.firstOrNull()?.at &&
                cursor == page.cursor &&
                more == page.more
            if (sameHeadInPlace) {
                // In-place tail update on the same start anchor (#8168/#8179): update items without invalidating an in-flight first `earlier()`.
                items = page.items
                return
            }
            if (first == null || earliest == null || earliest >= first || last == null || last < first) {
                // Nothing earlier held (or a gap, or a record without places in a file): the page is the record.
                pageEpoch += 1
                activeEarlierReqId = 0
                loadingEarlier = false
                items = page.items
                cursor = page.cursor
                more = page.more
                return
            }
            items = items.filter { (it.offset ?: Long.MAX_VALUE) < first } + page.items
        } finally {
            loaded = true
        }
    }
}

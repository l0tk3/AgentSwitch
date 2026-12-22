package com.agentswitch.android

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.MutableTransitionState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.staticCompositionLocalOf

/**
 * The pages over the tabs: a page of one thing (a terminal, a task) pushed from the right, and a sheet (pairing, a new
 * terminal) risen from the bottom — both cover the whole screen, tab bar included, as on the iPhone. The system's back
 * gesture takes the top one away.
 */
@Stable
class Nav {
    /** `stays`: another Mac chosen, it stays and begins anew ([anotherMac]): it has the way to switch on it. */
    class Entry(val key: String, val sheet: Boolean, val stays: Boolean = false, val content: @Composable () -> Unit) {
        /** Seen coming in, and going out before it is taken off the stack. */
        val visible = MutableTransitionState(false).apply { targetState = true }
    }

    val stack = mutableStateListOf<Entry>()

    /**
     * Before a page or sheet comes over what is there: the box being written in lets go of the keyboard, or it would
     * stand over the new page (a member's card opened while writing in the room). Before, not after: a page that has a
     * box of its own to write in takes the keyboard as it comes.
     */
    var covering: () -> Unit = {}

    /** A page of one thing, pushed over what is there. A page with the same key already on top is left as it is. */
    fun push(key: String, stays: Boolean = false, content: @Composable () -> Unit) {
        if (stack.lastOrNull()?.let { it.key == key && it.visible.targetState } == true) return
        covering()
        stack.add(Entry(key, sheet = false, stays, content))
    }

    /** A sheet, risen over what is there. */
    fun present(key: String, stays: Boolean = false, content: @Composable () -> Unit) {
        if (stack.any { it.key == key && it.visible.targetState }) return
        covering()
        stack.add(Entry(key, sheet = true, stays, content))
    }

    /** Takes the top page or sheet away; false when nothing is over the tabs. */
    fun pop(): Boolean {
        val top = top ?: return false
        top.visible.targetState = false
        return true
    }

    /** Takes the page or sheet with this key away, wherever it is, and everything over it. */
    fun dismiss(key: String) {
        val at = stack.indexOfLast { it.key == key }
        if (at < 0) return
        for (i in at until stack.size) stack[i].visible.targetState = false
    }

    /** Takes away everything over the page with this key; over the tabs when it is not there (a tab's own page). */
    fun backTo(key: String) {
        val at = stack.indexOfLast { it.key == key && it.visible.targetState }
        for (i in at + 1 until stack.size) stack[i].visible.targetState = false
    }

    /** The page with this key is there and not on its way out. */
    fun shows(key: String): Boolean = stack.any { it.key == key && it.visible.targetState }

    /** Takes the page with this key away and the sheets right over it (they are its own); another page over it stays. */
    fun close(key: String) = close(stack.indexOfLast { it.key == key && it.visible.targetState })

    /**
     * Takes the page that is on top now away later, when what it asked for is done: that page, or none when it was left
     * meanwhile — never the one that is on top by then. [still]: the Mac it asked is the one connected; after a switch
     * the page is the same one here but shows the other Mac's, and an earlier Mac's answer does not close it (review #4421).
     */
    fun leaveLater(still: () -> Boolean): () -> Unit {
        val page = top
        return { if (still()) close(stack.indexOfFirst { it === page && it.visible.targetState }) }
    }

    private fun close(at: Int) {
        if (at < 0) return
        stack[at].visible.targetState = false
        for (i in at + 1 until stack.size) if (stack[i].sheet) stack[i].visible.targetState = false else break
    }

    /** Back to the tabs. */
    fun popToRoot() {
        for (entry in stack) entry.visible.targetState = false
    }

    /**
     * Another Mac is the current one now: the pages and sheets of the one before go, whatever they were in the middle of,
     * so that nothing on them is done to this one (lead #4416). Those that stay: Files, which has the Macs to
     * switch by on it, and pairing's own, which brought it and close themselves. At once, not sliding out: while it did,
     * a page would read what it shows, a path of the one before, from this one (review #4455).
     */
    fun anotherMac() {
        stack.removeAll { !it.stays }
    }

    /** An entry that has finished going out is dropped. */
    fun settled(entry: Entry) {
        if (!entry.visible.targetState && entry.visible.isIdle) stack.remove(entry)
    }

    /** The page or sheet on top; null: the tabs. */
    val top: Entry? get() = stack.lastOrNull { it.visible.targetState }
    val isEmpty: Boolean get() = stack.none { it.visible.targetState }
}

val LocalNav = staticCompositionLocalOf<Nav> { error("no Nav in this composition") }
val LocalAppModel = staticCompositionLocalOf<AppModel> { error("no AppModel in this composition") }
val LocalSettings = staticCompositionLocalOf<AppSettings> { error("no AppSettings in this composition") }

/** Another page or sheet is over this one, or this one is on its way out: the system's back gesture is not its. */
val LocalCovered = compositionLocalOf { false }

/** This page is on its way out: it takes no more touches and shows no box. */
val LocalLeaving = compositionLocalOf { false }

/**
 * The back gesture within a page that has steps of its own (a member's card over the list of them): only while the page
 * is the top one. Without that, it took the gesture made on a page over it, and stepped back unseen (gap 3.2).
 */
@Composable
fun PageBackHandler(enabled: Boolean = true, onBack: () -> Unit) = BackHandler(enabled && !LocalCovered.current, onBack)

/** The page's own way back: its bar's `Back` or `Cancel` calls this. */
@Composable
fun rememberBack(): () -> Unit {
    val nav = LocalNav.current
    return { nav.pop() }
}

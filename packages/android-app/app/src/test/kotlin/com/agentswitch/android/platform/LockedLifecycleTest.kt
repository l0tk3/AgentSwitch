package com.agentswitch.android.platform

import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * The pages' lifecycle under the lock (user #2945; review #2969, #2978 on the iPhone's): locked, they are as behind —
 * stopped — and they start again only when the app is both in front and unlocked.
 */
class LockedLifecycleTest {
    private class Activity : LifecycleOwner {
        val registry = LifecycleRegistry.createUnsafe(this)
        override val lifecycle: Lifecycle get() = registry
    }

    private fun events(owner: LifecycleOwner): MutableList<Lifecycle.Event> {
        val seen = mutableListOf<Lifecycle.Event>()
        owner.lifecycle.addObserver(LifecycleEventObserver { _, e -> seen += e })
        return seen
    }

    @Test
    fun lockedThePagesAreStoppedAndStartAgainOnlyInFrontAndUnlocked() {
        val activity = Activity().apply { registry.currentState = Lifecycle.State.RESUMED }
        val pages = LockedLifecycle(activity, mainThread = false)
        assertEquals(Lifecycle.State.RESUMED, pages.lifecycle.currentState)
        val seen = events(pages)
        seen.clear()
        // Behind: as the activity; and it locks.
        activity.registry.currentState = Lifecycle.State.CREATED
        pages.lock(true)
        assertEquals(listOf(Lifecycle.Event.ON_PAUSE, Lifecycle.Event.ON_STOP), seen)
        seen.clear()
        // In front again, still locked: the pages stay stopped.
        activity.registry.currentState = Lifecycle.State.RESUMED
        assertEquals(Lifecycle.State.CREATED, pages.lifecycle.currentState)
        assertEquals(emptyList(), seen)
        // Unlocked: they start, as when the app comes back.
        pages.lock(false)
        assertEquals(listOf(Lifecycle.Event.ON_START, Lifecycle.Event.ON_RESUME), seen)
        seen.clear()
        // Locked in front (the switch turned on and the app put behind and back is the usual way; this is any lock).
        pages.lock(true)
        assertEquals(listOf(Lifecycle.Event.ON_PAUSE, Lifecycle.Event.ON_STOP), seen)
        seen.clear()
        // Unlocked while behind: still stopped until the app is in front.
        activity.registry.currentState = Lifecycle.State.CREATED
        pages.lock(false)
        assertEquals(Lifecycle.State.CREATED, pages.lifecycle.currentState)
        activity.registry.currentState = Lifecycle.State.STARTED
        assertEquals(listOf(Lifecycle.Event.ON_START), seen)
    }

    @Test
    fun aPageOpenedUnderTheLockIsNotStartedUntilUnlocked() {
        val activity = Activity().apply { registry.currentState = Lifecycle.State.RESUMED }
        val pages = LockedLifecycle(activity, mainThread = false)
        pages.lock(true)
        val seen = events(pages)
        assertEquals(listOf(Lifecycle.Event.ON_CREATE), seen, "a notification opened it: not started")
        pages.lock(false)
        assertEquals(listOf(Lifecycle.Event.ON_CREATE, Lifecycle.Event.ON_START, Lifecycle.Event.ON_RESUME), seen)
    }

    @Test
    fun theActivityGoneThePagesAreGoneAndReleasedTheyFollowNoMore() {
        val activity = Activity().apply { registry.currentState = Lifecycle.State.RESUMED }
        val pages = LockedLifecycle(activity, mainThread = false)
        pages.lock(true)
        activity.registry.currentState = Lifecycle.State.DESTROYED
        assertEquals(Lifecycle.State.DESTROYED, pages.lifecycle.currentState)

        val again = Activity().apply { registry.currentState = Lifecycle.State.RESUMED }
        val left = LockedLifecycle(again, mainThread = false)
        left.release()
        assertEquals(Lifecycle.State.DESTROYED, left.lifecycle.currentState)
        again.registry.currentState = Lifecycle.State.CREATED
        assertEquals(Lifecycle.State.DESTROYED, left.lifecycle.currentState)
    }

    @Test
    fun neverLockedTheyAreTheActivitys() {
        val activity = Activity().apply { registry.currentState = Lifecycle.State.CREATED }
        val pages = LockedLifecycle(activity, mainThread = false)
        for (state in listOf(Lifecycle.State.STARTED, Lifecycle.State.RESUMED, Lifecycle.State.STARTED, Lifecycle.State.CREATED, Lifecycle.State.RESUMED)) {
            activity.registry.currentState = state
            assertEquals(state, pages.lifecycle.currentState)
        }
    }

    /** What goes after a moment of being seen (the banner, a lit message): the moment starts again after the lock (review #4248). */
    @Test
    fun aMomentSeenIsCountedAnewAfterTheLock() = runBlocking {
        val activity = Activity().apply { registry.currentState = Lifecycle.State.RESUMED }
        val pages = LockedLifecycle(activity, mainThread = false)
        val seen = launch(start = CoroutineStart.UNDISPATCHED) { seenFor(pages.lifecycle, 400) }
        delay(50)
        pages.lock(true)
        delay(600)
        assertEquals(true, seen.isActive)
        val again = System.nanoTime()
        pages.lock(false)
        seen.join()
        assertEquals(true, System.nanoTime() - again >= 390_000_000L)
    }
}

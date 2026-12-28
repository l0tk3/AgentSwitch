package com.agentswitch.kit.api

import kotlinx.serialization.Serializable

/** External program holding a session's lock (`GET /sessions/:harness/:id/elsewhere` & 409 `elsewhere`; #6312). */
@Serializable
data class SessionElsewherePlace(
    val app: String? = null,
    val pid: Int? = null,
)

/** Response of `GET /sessions/:harness/:id/elsewhere` (#6312). */
@Serializable
data class SessionElsewhereStatus(
    val elsewhere: SessionElsewherePlace? = null,
    val openTerminalId: String? = null,
    val forkable: Boolean? = null,
    val checked: Boolean = false,
) {
    fun canFork(harness: String): Boolean = forkable ?: SessionLockState.defaultForkable(harness)
}

/**
 * Pure state machine for an externally-occupied session's read-only live view (#6312).
 *
 * - [Locked]: external app holds the session (`Running in <app> · Read-only`). When [unsupported] is true (older
 *   daemon returned 404 for `/elsewhere`, or harness cannot probe locks), read-only viewing stays active and offers
 *   manual `Try Take Over` + optional `Fork`.
 * - [Available]: external lock was released (`elsewhere == null && openTerminalId == null && checked == true`) ->
 *   `Available to take over` + primary `Take Over` + optional `Fork`.
 * - [Opened]: session is already open in an AgentSwitch terminal ([terminalId]) -> switch to that live terminal.
 */
sealed class SessionLockState {
    abstract val forkable: Boolean

    data class Locked(
        val app: String?,
        override val forkable: Boolean,
        val unsupported: Boolean = false,
    ) : SessionLockState() {
        val statusText: String
            get() {
                val where = app?.takeIf { it.isNotBlank() } ?: "another app"
                return "Running in $where · Read-only"
            }
    }

    data class Available(
        override val forkable: Boolean,
    ) : SessionLockState() {
        val statusText: String get() = "Available to take over"
    }

    data class Opened(
        val terminalId: String,
        override val forkable: Boolean,
    ) : SessionLockState()

    companion object {
        /** Fallback when an older daemon omits `forkable` (#6312 spec §1.1). */
        fun defaultForkable(harness: String): Boolean = harness != "agy" && harness != "antigravity" && harness != "opencode"

        fun fromElsewhere409(harness: String, app: String?, forkable: Boolean?): Locked =
            Locked(app = app?.takeIf { it.isNotBlank() }, forkable = forkable ?: defaultForkable(harness), unsupported = false)

        /**
         * Reduces a `GET /sessions/:harness/:id/elsewhere` poll result against [current].
         * [status] == null indicates HTTP 404 from an older daemon.
         */
        fun reduce(current: SessionLockState?, harness: String, status: SessionElsewhereStatus?): SessionLockState? {
            if (status == null) {
                return when (current) {
                    is Locked -> current.copy(unsupported = true)
                    else -> current
                }
            }
            val canFork = status.canFork(harness)
            val openId = status.openTerminalId?.takeIf { it.isNotBlank() }
            if (openId != null) return Opened(terminalId = openId, forkable = canFork)
            if (status.elsewhere != null) {
                return Locked(
                    app = status.elsewhere.app?.takeIf { it.isNotBlank() },
                    forkable = canFork,
                    unsupported = false,
                )
            }
            if (status.checked) {
                return if (current != null) Available(forkable = canFork) else null
            }
            return when (current) {
                is Locked -> current.copy(forkable = canFork, unsupported = true)
                else -> current
            }
        }
    }
}

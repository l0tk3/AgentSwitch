package com.agentswitch.kit.api

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject

/**
 * A newer AgentSwitch.app waiting on the Mac, and how the last switch went (assistant-v0 §5). Build times are the ISO
 * strings of the Mac's build script.
 */
@Serializable
data class AppUpdateInfo(
    val running: String? = null,
    val staged: String? = null,
    val last: UpdateOutcome? = null,
) {
    val canInstall: Boolean get() = staged != null
}

@Serializable
data class UpdateOutcome(
    val ok: Boolean,
    val reverted: Boolean,
    val from: String,
    val to: String,
    val reason: String,
)

@Serializable
data class InstallRequested(val requested: Boolean)

/**
 * GitHub Release update state for the paired Mac (`GET /update/release`, `POST /update/release/check|prepare|install`),
 * including optional changelog fields (`notes`, `publishedAt`, `releaseUrl`; #5920).
 */
@Serializable(with = ReleaseUpdateInfoSerializer::class)
data class ReleaseUpdateInfo(
    val current: String,
    val supported: Boolean = true,
    val reason: String? = null,
    val phase: String = "idle",
    val available: String? = null,
    val staged: String? = null,
    val notes: String? = null,
    val publishedAt: String? = null,
    val releaseUrl: String? = null,
    val progress: Progress? = null,
    val error: String? = null,
    val last: Result? = null,
) {
    @Serializable(with = ReleaseProgressSerializer::class)
    data class Progress(
        val stage: String,
        val downloaded: Long,
        val total: Long? = null,
    ) {
        val isVerifying: Boolean get() = stage == "verifying"

        val fraction: Double?
            get() {
                if (isVerifying) return 1.0
                val t = total ?: return null
                if (t <= 0L) return null
                return (downloaded.toDouble() / t.toDouble()).coerceIn(0.0, 1.0)
            }

        val percent: Int? get() = fraction?.let { Math.round(it * 100.0).toInt() }
    }

    @Serializable(with = ReleaseResultSerializer::class)
    data class Result(
        val ok: Boolean,
        val reverted: Boolean,
        val version: String,
        val error: String? = null,
    )

    val hasAvailable: Boolean get() = !available.isNullOrBlank()
    val hasChangelog: Boolean get() = hasAvailable && (!notes.isNullOrBlank() || !releaseUrl.isNullOrBlank())

    /** YYYY-MM-DD portion of ISO `publishedAt`, when present. */
    val publishedDate: String?
        get() = publishedAt?.takeIf { it.length >= 10 && it[4] == '-' && it[7] == '-' }?.substring(0, 10)
}

internal object ReleaseProgressSerializer : ObjectReader<ReleaseUpdateInfo.Progress>("ReleaseUpdateInfo.Progress") {
    override fun read(o: JsonObject) = ReleaseUpdateInfo.Progress(
        stage = o.lenientString("stage") ?: "downloading",
        downloaded = o.lenientLong("downloaded") ?: 0L,
        total = o.lenientLong("total")?.takeIf { it > 0L },
    )
}

internal object ReleaseResultSerializer : ObjectReader<ReleaseUpdateInfo.Result>("ReleaseUpdateInfo.Result") {
    override fun read(o: JsonObject) = ReleaseUpdateInfo.Result(
        ok = o.lenientBool("ok") ?: false,
        reverted = o.lenientBool("reverted") ?: false,
        version = o.lenientString("version") ?: "",
        error = o.lenientString("error")?.takeIf { it.isNotBlank() },
    )
}

internal object ReleaseUpdateInfoSerializer : ObjectReader<ReleaseUpdateInfo>("ReleaseUpdateInfo") {
    override fun read(o: JsonObject) = ReleaseUpdateInfo(
        current = o.lenientString("current") ?: "",
        supported = o.lenientBool("supported") ?: true,
        reason = o.lenientString("reason")?.takeIf { it.isNotBlank() },
        phase = o.lenientString("phase") ?: "idle",
        available = o.lenientString("available")?.takeIf { it.isNotBlank() },
        staged = o.lenientString("staged")?.takeIf { it.isNotBlank() },
        notes = o.lenientString("notes")?.takeIf { it.isNotBlank() },
        publishedAt = o.lenientString("publishedAt")?.takeIf { it.isNotBlank() },
        releaseUrl = o.lenientString("releaseUrl")?.takeIf { it.isNotBlank() },
        progress = o.lenient("progress", ReleaseUpdateInfo.Progress.serializer()),
        error = o.lenientString("error")?.takeIf { it.isNotBlank() },
        last = o.lenient("last", ReleaseUpdateInfo.Result.serializer()),
    )
}

@Serializable
internal data class ReleaseVersionBody(val version: String)

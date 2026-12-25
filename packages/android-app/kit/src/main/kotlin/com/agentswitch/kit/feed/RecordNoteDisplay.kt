package com.agentswitch.kit.feed

import com.agentswitch.kit.api.RecordItem

/**
 * Semantic classification of a Simple View `.note` item (`#5617`):
 * - [Lifecycle]: quiet timeline markers (`Compacted · ...`, `Interrupted`, screen notices).
 * - [TurnError]: structured, human-readable error notice derived from raw `Error:` / `API Error:` notes
 *   across all harnesses (`agy`, Claude Code, Codex, OpenCode, Grok, Pi) with zero schema changes.
 */
sealed class RecordNoteKind {
    data class Lifecycle(val kind: Kind, val text: String) : RecordNoteKind() {
        enum class Kind { Compacted, Interrupted, Notice }
    }

    data class TurnError(
        val category: Category,
        val tone: Tone,
        val title: String,
        val summary: String,
        val code: String?,
        val resetHint: String?,
        val retryable: Boolean,
        val raw: String,
    ) : RecordNoteKind() {
        enum class Category { Auth, ContextLimit, RateLimit, Network, Generic }
        enum class Tone { Failed, Waiting }
    }
}

/**
 * Pure classifier and recovery detector for Simple View `.note` items (`error-notice-5617-impl-spec.md` §1).
 */
object RecordNoteDisplay {
    /** Post-2001 epoch floor (ms) so `0` / missing timestamps never render as `"56y ago"`. */
    const val validEpochFloorMs: Long = 1_000_000_000_000L

    private val errorPrefix = Regex("^(?:API\\s+)?Error\\s*:\\s*", RegexOption.IGNORE_CASE)
    private val statusCode = Regex("(?<![0-9A-Za-z])(400|401|402|403|404|408|413|422|429|500|502|503|504|529)(?![0-9A-Za-z])")
    private val resetPattern = Regex("(?:resets?\\s+in|try\\s+again\\s+in)\\s+([0-9]+[smhd](?:\\s*[0-9]+[smhd])?)", RegexOption.IGNORE_CASE)

    private val authPattern = Regex(
        "invalid_api_key|invalid x-api-key|unauthorized|unauthenticated|expired token|authentication|permission_denied",
        RegexOption.IGNORE_CASE,
    )
    private val contextPattern = Regex(
        "context_length_exceeded|maximum context|prompt is too long|token limit|too many tokens|context window|request too large",
        RegexOption.IGNORE_CASE,
    )
    private val rateLimitPattern = Regex(
        "rate[\\s_-]?limit|resource_exhausted|quota|too many requests|overloaded",
        RegexOption.IGNORE_CASE,
    )
    private val networkPattern = Regex(
        "bad gateway|service unavailable|gateway timeout|upstream|econnreset|etimedout|fetch failed|socket hang up|connection termination|tls handshake|dial tcp|(?<![a-z])eof(?![a-z])|unavailable",
        RegexOption.IGNORE_CASE,
    )
    private val timeoutPattern = Regex("timeout|etimedout", RegexOption.IGNORE_CASE)
    private val rpcNoisePrefix = Regex("^(?:rpc error:\\s*code\\s*=\\s*\\w+\\s+desc\\s*=\\s*)+", RegexOption.IGNORE_CASE)

    private const val fallbackSummary = "The turn ended with an unexpected error."
    private const val genericFallbackMarker = "这一轮出错结束"
    private const val maxSummaryChars = 140

    fun hasValidTimestamp(at: Long): Boolean = at > validEpochFloorMs

    fun classify(item: RecordItem): RecordNoteKind = classify(item.text)

    fun classify(text: String): RecordNoteKind {
        val raw = text.trim()
        val match = errorPrefix.find(raw)
        if (match == null) {
            val kind = when {
                raw.startsWith("Compacted") -> RecordNoteKind.Lifecycle.Kind.Compacted
                raw == "Interrupted" -> RecordNoteKind.Lifecycle.Kind.Interrupted
                else -> RecordNoteKind.Lifecycle.Kind.Notice
            }
            return RecordNoteKind.Lifecycle(kind = kind, text = text)
        }

        val body = raw.substring(match.range.last + 1).trim()
        val code = statusCode.find(body)?.groupValues?.get(1)
        val resetHint = resetPattern.find(body)?.groupValues?.get(1)?.trim()?.let { "Resets in $it" }

        // 1. Auth (401/403 or credential rejection)
        if (code == "401" || code == "403" || authPattern.containsMatchIn(body)) {
            return RecordNoteKind.TurnError(
                category = RecordNoteKind.TurnError.Category.Auth,
                tone = RecordNoteKind.TurnError.Tone.Failed,
                title = "Authentication Failed",
                summary = "API key or session credentials were rejected. Check your Profile or sign in again in Raw Terminal.",
                code = code,
                resetHint = null,
                retryable = false,
                raw = raw,
            )
        }

        // 2. Context Limit (413 or window exceeded)
        if (code == "413" || contextPattern.containsMatchIn(body)) {
            return RecordNoteKind.TurnError(
                category = RecordNoteKind.TurnError.Category.ContextLimit,
                tone = RecordNoteKind.TurnError.Tone.Failed,
                title = "Context Limit",
                summary = "Prompt exceeded the model's context window. Send /compact or start a new session.",
                code = code,
                resetHint = null,
                retryable = false,
                raw = raw,
            )
        }

        // 3. Rate Limit / Overloaded (429/529, amber Waiting tone)
        if (code == "429" || code == "529" || rateLimitPattern.containsMatchIn(body)) {
            val overloaded = code == "529" || body.contains("overloaded", ignoreCase = true)
            val title = if (overloaded) "Model Overloaded" else "Rate Limit"
            val summary = when {
                resetHint != null -> "Quota temporarily exhausted. $resetHint or switch model."
                overloaded -> "Model service is temporarily overloaded. Retry in a moment or switch model."
                else -> "Quota temporarily exhausted. Wait a moment or switch model."
            }
            return RecordNoteKind.TurnError(
                category = RecordNoteKind.TurnError.Category.RateLimit,
                tone = RecordNoteKind.TurnError.Tone.Waiting,
                title = title,
                summary = summary,
                code = code,
                resetHint = resetHint,
                retryable = true,
                raw = raw,
            )
        }

        // 4. Gateway / Network (502/503/504/408 or transport failures)
        if (code == "502" || code == "503" || code == "504" || code == "408" || networkPattern.containsMatchIn(body)) {
            val title = when {
                code == "502" || body.contains("bad gateway", ignoreCase = true) -> "Bad Gateway"
                code == "504" || code == "408" || timeoutPattern.containsMatchIn(body) -> "Gateway Timeout"
                code == "503" || body.contains("service unavailable", ignoreCase = true) -> "Service Unavailable"
                else -> "Connection Error"
            }
            return RecordNoteKind.TurnError(
                category = RecordNoteKind.TurnError.Category.Network,
                tone = RecordNoteKind.TurnError.Tone.Failed,
                title = title,
                summary = "Upstream model server dropped the connection. Usually temporary.",
                code = code,
                resetHint = null,
                retryable = true,
                raw = raw,
            )
        }

        // 5. Generic Turn Error fallback
        val cleaned = body.replace(rpcNoisePrefix, "")
            .lineSequence()
            .map { it.trim() }
            .firstOrNull { it.isNotEmpty() }
            .orEmpty()
        val summary = when {
            cleaned.isEmpty() || cleaned == genericFallbackMarker -> fallbackSummary
            cleaned.length > maxSummaryChars -> cleaned.take(maxSummaryChars - 1).trimEnd() + "…"
            else -> cleaned
        }
        return RecordNoteKind.TurnError(
            category = RecordNoteKind.TurnError.Category.Generic,
            tone = RecordNoteKind.TurnError.Tone.Failed,
            title = "Turn Failed",
            summary = summary,
            code = code,
            resetHint = null,
            retryable = true,
            raw = raw,
        )
    }

    /**
     * Returns the ID of the latest unrecovered error note in [items], or `null` if none.
     * Any error occurring before the last `.user`, `.answer`, or `.work` item is considered recovered/historical.
     */
    fun latestUnrecoveredErrorId(items: List<RecordItem>): String? {
        val lastProgressIdx = items.indexOfLast {
            it.kind == RecordItem.Kind.User || it.kind == RecordItem.Kind.Answer || it.kind == RecordItem.Kind.Work
        }
        var latest: String? = null
        for (i in (lastProgressIdx + 1) until items.size) {
            val item = items[i]
            if (item.kind == RecordItem.Kind.Note && classify(item.text) is RecordNoteKind.TurnError) {
                latest = item.id
            }
        }
        return latest
    }
}

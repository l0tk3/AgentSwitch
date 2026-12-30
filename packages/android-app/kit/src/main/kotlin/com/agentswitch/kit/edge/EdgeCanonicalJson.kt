package com.agentswitch.kit.edge

import com.agentswitch.kit.support.KitJson
import java.math.BigDecimal
import java.security.MessageDigest
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull

/**
 * Deterministic canonical JSON & SHA-256 aligned byte-for-byte with `packages/daemon/src/edge/types.ts`
 * (`edge-params-vectors-6641.json` 7 shared cross-platform vectors):
 * - Object keys sorted by UTF-16 code unit order (Kotlin `String.compareTo`, identical to JS `<`).
 * - Strings escaped identically to `JSON.stringify` without Unicode normalization (NFC vs NFD preserved) and without escaping `/`.
 * - Finite numbers formatted identically to ECMA-262 §6.1.6.1.20 `Number::toString(m, 10)`.
 */
object EdgeCanonicalJson {
    fun stringify(element: JsonElement): String {
        val out = StringBuilder()
        writeElement(element, out)
        return out.toString()
    }

    fun sha256Hex(utf8: String): String = sha256Hex(utf8.toByteArray(Charsets.UTF_8))

    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        val hex = StringBuilder(digest.size * 2)
        for (b in digest) {
            val v = b.toInt() and 0xff
            hex.append(HEX[v ushr 4]).append(HEX[v and 0x0f])
        }
        return hex.toString()
    }

    /** Constant-time lowercase hex digest equality check. */
    fun digestEquals(a: String, b: String): Boolean {
        val ab = a.lowercase().toByteArray(Charsets.UTF_8)
        val bb = b.lowercase().toByteArray(Charsets.UTF_8)
        return MessageDigest.isEqual(ab, bb)
    }

    /**
     * Static-only manifest hash (§1.1, #6615): excludes dynamic `runtimeAvailability`, sorts capabilities by `id`
     * in UTF-16 order, and returns `sha256Hex(canonicalJson(staticCaps))`.
     */
    fun computeManifestHash(capabilities: List<EdgeCapabilityManifest>): String {
        val staticCaps = capabilities
            .sortedWith { a, b -> a.id.compareTo(b.id) }
            .map { cap ->
                val raw = KitJson.encodeToJsonElement(EdgeCapabilityManifest.serializer(), cap).jsonObject
                JsonObject(raw.filterKeys { it != "runtimeAvailability" })
            }
        return sha256Hex(stringify(JsonArray(staticCaps)))
    }

    private fun writeElement(element: JsonElement, out: StringBuilder) {
        when (element) {
            is JsonNull -> out.append("null")
            is JsonPrimitive -> writePrimitive(element, out)
            is JsonArray -> {
                out.append('[')
                for (i in element.indices) {
                    if (i > 0) out.append(',')
                    writeElement(element[i], out)
                }
                out.append(']')
            }
            is JsonObject -> {
                out.append('{')
                val sortedKeys = element.keys.sortedWith { a, b -> a.compareTo(b) }
                for (i in sortedKeys.indices) {
                    if (i > 0) out.append(',')
                    val k = sortedKeys[i]
                    writeString(k, out)
                    out.append(':')
                    writeElement(element.getValue(k), out)
                }
                out.append('}')
            }
        }
    }

    private fun writePrimitive(p: JsonPrimitive, out: StringBuilder) {
        if (p.isString) {
            writeString(p.content, out)
            return
        }
        p.booleanOrNull?.let {
            out.append(if (it) "true" else "false")
            return
        }
        val d = p.doubleOrNull
        if (d != null) {
            if (!d.isFinite()) {
                out.append("null")
            } else {
                // Exact safe integer shortcut matches JS Number.toString for all integers <= 2^53 - 1.
                val l = p.longOrNull
                if (l != null && l >= -9_007_199_254_740_991L && l <= 9_007_199_254_740_991L && l.toDouble() == d) {
                    out.append(l)
                } else {
                    out.append(formatEcmaNumber(d))
                }
            }
            return
        }
        out.append(p.content)
    }

    /** ECMA-262 §6.1.6.1.20 `Number::toString(m, 10)` for finite IEEE-754 doubles. */
    fun formatEcmaNumber(value: Double): String {
        if (!value.isFinite()) return "null"
        if (value == 0.0) return "0"
        if (value < 0.0) return "-" + formatEcmaNumber(-value)

        // `Double.toString(value)` uses IEEE-754 shortest round-trip digits (matching V8/ECMA-262).
        val bd = BigDecimal(java.lang.Double.toString(value)).stripTrailingZeros()
        val digits = bd.unscaledValue().toString()
        val k = digits.length
        val n = k - bd.scale()

        return when {
            k <= n && n <= 21 -> digits + "0".repeat(n - k)
            n in 1 until k -> digits.substring(0, n) + "." + digits.substring(n)
            n in -5..0 -> "0." + "0".repeat(-n) + digits
            k == 1 -> {
                val exp = n - 1
                digits + "e" + (if (exp >= 0) "+" else "") + exp
            }
            else -> {
                val exp = n - 1
                digits[0] + "." + digits.substring(1) + "e" + (if (exp >= 0) "+" else "") + exp
            }
        }
    }

    private fun writeString(s: String, out: StringBuilder) {
        out.append('"')
        for (i in s.indices) {
            val ch = s[i]
            when (ch) {
                '"' -> out.append("\\\"")
                '\\' -> out.append("\\\\")
                '\b' -> out.append("\\b")
                '\u000C' -> out.append("\\f")
                '\n' -> out.append("\\n")
                '\r' -> out.append("\\r")
                '\t' -> out.append("\\t")
                else -> {
                    val code = ch.code
                    if (code < 0x20) {
                        out.append("\\u00")
                            .append(HEX[(code ushr 4) and 0x0f])
                            .append(HEX[code and 0x0f])
                    } else {
                        out.append(ch)
                    }
                }
            }
        }
        out.append('"')
    }

    private const val HEX = "0123456789abcdef"
}

/**
 * Single-source `ExecLease` verifier (#6641 / #6649 / #6661).
 *
 * Execution MUST verify `SHA-256(UTF-8(lease.canonicalParamsJson)) == expectedParamsDigest` and parse ONLY
 * `lease.canonicalParamsJson` (NEVER reading `lease.params`). Any mismatch, missing canonical JSON, expired lease,
 * stale epoch, or known cancellation immediately rejects execution.
 */
object EdgeLeaseVerifier {
    fun verifyAndParseParams(
        lease: EdgeExecLease,
        expectedJobId: String,
        expectedPairingEpoch: String,
        expectedDispatchEpoch: Int,
        expectedParamsDigest: String,
        nowMs: Long,
        isCanceled: Boolean = false,
    ): JsonObject {
        if (isCanceled) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "job already canceled before execution")
        }
        if (lease.jobId != expectedJobId) {
            throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "lease jobId mismatch")
        }
        if (lease.pairingEpoch != expectedPairingEpoch) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "lease pairingEpoch mismatch")
        }
        if (lease.dispatchEpoch != expectedDispatchEpoch) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "lease dispatchEpoch mismatch")
        }
        if (nowMs >= lease.leaseExpiresAt) {
            throw EdgeException(EdgeErrorCode.EDGE_EXPIRED, "lease expired before execution")
        }
        val canonical = lease.canonicalParamsJson
            ?: throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "lease missing canonicalParamsJson")
        if (expectedParamsDigest.isBlank()) {
            throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "saved approval missing paramsDigest")
        }
        val computed = EdgeCanonicalJson.sha256Hex(canonical)
        if (!EdgeCanonicalJson.digestEquals(computed, expectedParamsDigest)) {
            throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "canonicalParamsJson digest does not match approved paramsDigest")
        }
        val parsed = try {
            KitJson.parseToJsonElement(canonical)
        } catch (_: Exception) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "canonicalParamsJson is not valid JSON")
        }
        return (parsed as? JsonObject)
            ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "canonicalParamsJson must decode to JSON object")
    }
}

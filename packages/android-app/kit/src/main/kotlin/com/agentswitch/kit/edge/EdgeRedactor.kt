package com.agentswitch.kit.edge

import java.net.URLEncoder
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.util.Base64
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * Client-side local redactor (`docs/edge-tools-v0.md §2.4`, aligned with `packages/daemon/src/edge/redact.ts`).
 *
 * Runs BEFORE caching, uploading, logging, or surfacing any mobile Edge output:
 * - Single-pass span collection + overlap merge on the original string (never re-scans placeholders).
 * - Unified code-point case folding (`toLowerCase` + Greek final sigma `ς -> σ`) with exact UTF-16 offset mapping.
 * - Derives multi-encoding rules (raw, URL-encoded, form-encoded, hex, Base64 std/url/shifted, Basic `account:value`,
 *   and 4-char fragments for secrets >= 6 chars) strictly from the current job's injected secrets.
 * - Structured recursive `redactJson` detects post-redaction key collisions fail-closed (`edge_withheld`).
 * - Rejects non-identity `Content-Encoding`, invalid UTF-8, oversize payloads, or binary bodies with injected secrets
 *   fail-closed (`edge_withheld`).
 */
class EdgeRedactor(
    secrets: List<InjectedSecret> = emptyList(),
    extraWords: List<WordRule> = emptyList(),
    maxBytes: Int = EdgeConstants.HARD_EDGE_REDACT_CAP_BYTES,
) {
    data class InjectedSecret(
        val label: String,
        val value: String,
        val account: String? = null,
    )

    data class WordRule(
        val value: String,
        val replacement: String = "[REDACTED:word]",
        val regex: Boolean = false,
    )

    sealed interface Outcome<out T> {
        data class Ok<T>(val value: T, val redactedCount: Int) : Outcome<T>
        data class Withheld(val errorCode: EdgeErrorCode = EdgeErrorCode.EDGE_WITHHELD) : Outcome<Nothing>
    }

    private data class LiteralRule(val needleLower: String, val replacement: String)
    private data class RegexRule(val regex: Regex, val replacement: String)
    private data class Span(val start: Int, val end: Int, val replacement: String)
    private data class FoldedText(val folded: String, val mapStart: IntArray, val mapEnd: IntArray)

    val hasInjectedSecrets: Boolean = secrets.any { it.value.isNotEmpty() }
    private val capBytes: Int = minOf(maxBytes, EdgeConstants.HARD_EDGE_REDACT_CAP_BYTES)
    private val rawLowerSecrets: List<Pair<String, String>>
    private val keyLiterals: List<LiteralRule>
    private val literals: List<LiteralRule>
    private val regexes: List<RegexRule>

    init {
        val wholeMap = LinkedHashMap<String, String>()
        val fragMap = LinkedHashMap<String, String>()
        val rawLowers = ArrayList<Pair<String, String>>()

        fun addWhole(needle: String, tag: String) {
            if (needle.isEmpty()) return
            val lo = foldNeedle(needle)
            if (lo.isNotEmpty() && lo !in wholeMap) wholeMap[lo] = tag
        }

        for (s in secrets) {
            if (s.value.isEmpty()) continue
            val tag = "[REDACTED:${s.label}]"
            val lowerVal = foldNeedle(s.value)
            if (lowerVal.isNotEmpty()) rawLowers.add(lowerVal to tag)
            addWhole(s.value, tag)

            val formEncoded = try { URLEncoder.encode(s.value, "UTF-8") } catch (_: Exception) { s.value }
            val pctEncoded = formEncoded.replace("+", "%20")
            if (pctEncoded != s.value) addWhole(pctEncoded, tag)
            if (formEncoded != pctEncoded && formEncoded != s.value) addWhole(formEncoded, tag)

            val hex = s.value.toByteArray(Charsets.UTF_8).joinToString("") { "%02x".format(it.toInt() and 0xff) }
            if (hex.length >= 6) addWhole(hex, tag)

            val b64Inputs = if (!s.account.isNullOrEmpty()) listOf(s.value, "${s.account}:${s.value}") else listOf(s.value)
            val b64Enc = Base64.getEncoder()
            for (raw in b64Inputs) {
                val std = b64Enc.encodeToString(raw.toByteArray(Charsets.UTF_8))
                val unpadded = std.trimEnd('=')
                val urlSafe = unpadded.replace('+', '-').replace('/', '_')
                addWhole(std, tag)
                addWhole(unpadded, tag)
                addWhole(urlSafe, tag)
                if (raw.length >= 6) {
                    for (prefix in listOf("A", "AA")) {
                        val shifted = b64Enc.encodeToString((prefix + raw).toByteArray(Charsets.UTF_8))
                        if (shifted.length > 8) {
                            val core = shifted.substring(4, shifted.length - 4)
                            if (core.length >= 6) {
                                addWhole(core, tag)
                                addWhole(core.replace('+', '-').replace('/', '_'), tag)
                            }
                        }
                    }
                }
            }

            if (s.value.length >= 6 && lowerVal.length >= MIN_FRAGMENT_LEN) {
                for (i in 0..(lowerVal.length - MIN_FRAGMENT_LEN)) {
                    val frag = lowerVal.substring(i, i + MIN_FRAGMENT_LEN)
                    if (frag !in wholeMap && frag !in fragMap) fragMap[frag] = tag
                }
            }
        }

        val regexList = ArrayList<RegexRule>()
        for (w in extraWords) {
            if (w.value.isEmpty()) continue
            if (w.regex) {
                runCatching { Regex(w.value) }.getOrNull()?.let { regexList.add(RegexRule(it, w.replacement)) }
            } else {
                addWhole(w.value, w.replacement)
            }
        }

        val allMap = LinkedHashMap<String, String>(wholeMap)
        for ((k, v) in fragMap) if (k !in allMap) allMap[k] = v

        rawLowerSecrets = rawLowers
        keyLiterals = wholeMap.entries
            .sortedByDescending { it.key.length }
            .map { LiteralRule(it.key, it.value) }
        literals = allMap.entries
            .sortedByDescending { it.key.length }
            .map { LiteralRule(it.key, it.value) }
        regexes = regexList
    }

    fun redactText(input: String): Outcome<String> = redactWithRules(input, literals)

    /** Decode raw HTTP response bytes with strict UTF-8, NUL-byte rejection, and fail-closed binary / Content-Encoding checks (U3). */
    fun redactHttpBody(
        bytes: ByteArray,
        contentType: String?,
        contentEncoding: String?,
    ): Outcome<String> {
        val enc = contentEncoding?.trim()?.lowercase()
        if (!enc.isNullOrEmpty() && enc != "identity") {
            return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
        }
        if (bytes.size > capBytes) {
            return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
        }
        val ct = contentType?.substringBefore(';')?.trim()?.lowercase().orEmpty()
        // Fail closed on non-textual Content-Type regardless of whether secrets were injected (parity with daemon redact.ts:259; U3).
        if (ct.isNotEmpty() && !isTextualContentType(ct)) {
            return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
        }
        // Reject raw NUL bytes (0x00) as binary payload (Java UTF-8 decoder allows 0x00; U3).
        for (b in bytes) {
            if (b == 0.toByte()) return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
        }
        val text = decodeStrictUtf8(bytes)
            ?: return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
        return redactText(text)
    }

    fun redactJson(element: JsonElement): Outcome<JsonElement> = try {
        var total = 0
        fun walk(el: JsonElement): JsonElement? = when (el) {
            is JsonNull -> JsonNull
            is JsonPrimitive -> {
                if (!el.isString) el
                else when (val r = redactText(el.content)) {
                    is Outcome.Ok -> {
                        total += r.redactedCount
                        JsonPrimitive(r.value)
                    }
                    is Outcome.Withheld -> null
                }
            }
            is JsonArray -> {
                val out = ArrayList<JsonElement>(el.size)
                for (item in el) {
                    val next = walk(item) ?: return null
                    out.add(next)
                }
                JsonArray(out)
            }
            is JsonObject -> {
                val out = LinkedHashMap<String, JsonElement>(el.size)
                for ((k, v) in el) {
                    val rk = redactWithRules(k, keyLiterals)
                    if (rk !is Outcome.Ok) return null
                    total += rk.redactedCount
                    // Fail closed on key collision after redaction (#6653).
                    if (rk.value in out) return null
                    val rv = walk(v) ?: return null
                    out[rk.value] = rv
                }
                JsonObject(out)
            }
        }
        val walked = walk(element) ?: return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
        if (EdgeCanonicalJson.stringify(walked).toByteArray(Charsets.UTF_8).size > capBytes) {
            return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
        }
        Outcome.Ok(walked, total)
    } catch (_: Exception) {
        Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
    }

    private fun redactWithRules(input: String, rules: List<LiteralRule>): Outcome<String> {
        return try {
            if (input.toByteArray(Charsets.UTF_8).size > capBytes) {
                return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
            }
            if (input.isEmpty()) return Outcome.Ok("", 0)

            val spans = ArrayList<Span>()

            if (rawLowerSecrets.isNotEmpty()) {
                for (m in BASE64_TOKEN.findAll(input)) {
                    val decoded = tryDecodeBase64(m.value) ?: continue
                    val decodedLower = foldNeedle(decoded)
                    for ((lowerSecret, tag) in rawLowerSecrets) {
                        if (lowerSecret in decodedLower) {
                            spans.add(Span(m.range.first, m.range.last + 1, tag))
                            break
                        }
                    }
                }
            }

            for (r in regexes) {
                for (m in r.regex.findAll(input)) {
                    if (m.range.last >= m.range.first) {
                        spans.add(Span(m.range.first, m.range.last + 1, r.replacement))
                    }
                }
            }

            if (rules.isNotEmpty()) {
                val folded = foldForMatch(input)
                for (rule in rules) {
                    val needle = rule.needleLower
                    if (needle.isEmpty()) continue
                    var pos = folded.folded.indexOf(needle)
                    while (pos >= 0) {
                        val endIdx = pos + needle.length - 1
                        if (pos >= folded.mapStart.size || endIdx >= folded.mapEnd.size) {
                            return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
                        }
                        val origStart = folded.mapStart[pos]
                        val origEnd = folded.mapEnd[endIdx]
                        if (origEnd < origStart || origEnd > input.length) {
                            return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
                        }
                        spans.add(Span(origStart, origEnd, rule.replacement))
                        pos = folded.folded.indexOf(needle, pos + 1)
                    }
                }
            }

            if (spans.isEmpty()) return Outcome.Ok(input, 0)

            // Sort by start asc, longer end first, then merge overlapping spans in one pass.
            spans.sortWith(compareBy<Span> { it.start }.thenByDescending { it.end })
            val merged = ArrayList<Span>(spans.size)
            for (sp in spans) {
                val last = merged.lastOrNull()
                if (last == null || sp.start >= last.end) {
                    merged.add(sp)
                } else if (sp.end > last.end) {
                    merged[merged.lastIndex] = Span(last.start, sp.end, last.replacement)
                }
            }

            val out = StringBuilder(input.length)
            var cursor = 0
            for (sp in merged) {
                if (sp.start > cursor) out.append(input, cursor, sp.start)
                out.append(sp.replacement)
                cursor = sp.end
            }
            if (cursor < input.length) out.append(input, cursor, input.length)
            val result = out.toString()
            if (result.toByteArray(Charsets.UTF_8).size > capBytes) {
                return Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
            }
            Outcome.Ok(result, merged.size)
        } catch (_: Exception) {
            Outcome.Withheld(EdgeErrorCode.EDGE_WITHHELD)
        }
    }

    companion object {
        private val BASE64_TOKEN = Regex("[A-Za-z0-9+/_-]{8,}={0,2}")
        private const val MIN_FRAGMENT_LEN = 4

        private fun foldCodePointUnit(s: String): String =
            s.lowercase(java.util.Locale.ROOT).replace('ς', 'σ')

        private fun foldForMatch(s: String): FoldedText {
            val folded = StringBuilder(s.length)
            val starts = ArrayList<Int>(s.length)
            val ends = ArrayList<Int>(s.length)
            var i = 0
            while (i < s.length) {
                val cp = s.codePointAt(i)
                val unitLen = Character.charCount(cp)
                val lo = foldCodePointUnit(s.substring(i, i + unitLen))
                for (k in lo.indices) {
                    starts.add(i)
                    ends.add(i + unitLen)
                }
                folded.append(lo)
                i += unitLen
            }
            return FoldedText(folded.toString(), starts.toIntArray(), ends.toIntArray())
        }

        private fun foldNeedle(s: String): String = foldForMatch(s).folded

        private fun tryDecodeBase64(token: String): String? {
            val norm = token.replace('-', '+').replace('_', '/')
            val pad = if (norm.length % 4 == 0) "" else "=".repeat(4 - (norm.length % 4))
            return try {
                val buf = Base64.getDecoder().decode(norm + pad)
                if (buf.isEmpty()) null else String(buf, Charsets.UTF_8)
            } catch (_: Exception) {
                null
            }
        }

        private fun decodeStrictUtf8(bytes: ByteArray): String? = try {
            val decoder = Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
            decoder.decode(ByteBuffer.wrap(bytes)).toString()
        } catch (_: Exception) {
            null
        }

        private fun isTextualContentType(ct: String): Boolean =
            ct.startsWith("text/") ||
                ct == "application/json" ||
                ct.endsWith("+json") ||
                ct == "application/xml" ||
                ct.endsWith("+xml") ||
                ct == "application/javascript" ||
                ct == "application/x-www-form-urlencoded"
    }
}

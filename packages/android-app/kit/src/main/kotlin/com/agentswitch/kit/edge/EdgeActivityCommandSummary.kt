package com.agentswitch.kit.edge

import java.net.URI
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.intOrNull

/**
 * Pure, strictly allowlisted structured command summary builder for Edge Tools UI (`#8474`, `#8477`).
 *
 * Security invariants:
 * - Strictly allowlists ONLY the 7 fixed [EdgeCapabilities] IDs; any unknown/malformed capability falls back to `"edge"`.
 * - Rebuilds URLs from parsed scheme + host + optional non-default port + sanitized path, discarding userinfo, query,
 *   fragment, encoded delimiters (`%3f`/`%23`/`%40`/`%0a`/`%0d`/etc.), headers, body, and credentials.
 * - Unparseable inputs or unvalidated pre-probe rejections fall back strictly to the fixed short capability label.
 * - Single-line, zero control characters, UTF-8 code-point-safe truncation (`<= 80` code points).
 */
object EdgeActivityCommandSummary {
    private const val MAX_SUMMARY_CODE_POINTS = 80
    private const val MAX_PATH_CHARS = 44
    private const val MAX_HOST_CHARS = 63

    private val ALLOWED_HTTP_METHODS = setOf("GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS")
    private val ALLOWED_DNS_KEYS = setOf("name", "recordTypes", "server", "transport", "timeoutMs")
    private val ALLOWED_TCP_BATCH_KEYS = setOf("targets", "timeoutMs", "concurrency", "grabBannerBytes", "probeTls")
    private val ALLOWED_TCP_BATCH_TARGET_KEYS = setOf("ip", "port")
    private val ALLOWED_TCP_KEYS = setOf("tls", "sni", "expectedTlsIdentity", "connectTimeoutMs", "exchanges")
    private val ALLOWED_UDP_KEYS = setOf("payloadBase64", "readTimeoutMs", "maxResponseBytes")
    private val HOSTNAME_RE = Regex("^[a-zA-Z0-9]([a-zA-Z0-9.-]{0,61}[a-zA-Z0-9])?$")
    private val DNS_NAME_RE = Regex("^[a-zA-Z0-9_]([a-zA-Z0-9._-]{0,61}[a-zA-Z0-9_])?$")

    /**
     * Build a structured desensitized command summary from validated job inputs.
     * For unvalidated pre-probe rejections (`validated = false`), ALWAYS returns the fixed short capability label (#8477).
     */
    fun build(
        capabilityId: String,
        targetOrigin: String? = null,
        method: String? = null,
        relativePath: String? = null,
        params: JsonObject? = null,
        validated: Boolean = true,
    ): String {
        val cap = capabilityId.trim()
        val fallback = EdgeActivityPillController.shortCapabilityLabel(cap)
        if (fallback == "edge") return "edge"
        if (!validated) return fallback

        return when (cap) {
            EdgeCapabilities.MOBILE_NET_PATH -> "PATH"
            EdgeCapabilities.MOBILE_NET_HTTP -> buildHttpSummary(targetOrigin, method, relativePath) ?: fallback
            EdgeCapabilities.MOBILE_NET_DIAG -> buildDiagSummary(targetOrigin) ?: fallback
            EdgeCapabilities.MOBILE_NET_DNS -> buildDnsSummary(params) ?: fallback
            EdgeCapabilities.MOBILE_NET_TCP -> buildTcpSummary(targetOrigin, params) ?: fallback
            EdgeCapabilities.MOBILE_NET_UDP -> buildUdpSummary(targetOrigin, params) ?: fallback
            EdgeCapabilities.MOBILE_NET_TCP_BATCH -> buildTcpBatchSummary(params) ?: fallback
            else -> "edge"
        }.let(::clampSingleLine)
    }

    /**
     * Defense-in-depth sanitizer applied inside both [EdgeActivityPillController] and [EdgeActivityLogController] so
     * even directly injected `EdgeActivityEvent.commandSummary` strings can never bypass the 7-item allowlist or leak
     * userinfo, query params, fragments, encoded delimiters, newlines, or control chars (#8477).
     */
    fun sanitizeForDisplay(capabilityId: String, rawSummary: String?): String {
        val cap = capabilityId.trim()
        val fallback = EdgeActivityPillController.shortCapabilityLabel(cap)
        if (fallback == "edge") return "edge"
        if (cap == EdgeCapabilities.MOBILE_NET_PATH) return "PATH"
        val raw = rawSummary?.trim() ?: return fallback
        if (raw.isEmpty()) return fallback
        if (containsUnsafeChars(raw)) {
            return when (cap) {
                EdgeCapabilities.MOBILE_NET_HTTP -> reparseHttpSummary(raw) ?: fallback
                EdgeCapabilities.MOBILE_NET_DIAG -> reparseDiagSummary(raw) ?: fallback
                else -> fallback
            }
        }
        return when (cap) {
            EdgeCapabilities.MOBILE_NET_HTTP -> reparseHttpSummary(raw) ?: fallback
            EdgeCapabilities.MOBILE_NET_DIAG -> reparseDiagSummary(raw) ?: fallback
            EdgeCapabilities.MOBILE_NET_DNS -> reparseDnsSummary(raw) ?: fallback
            EdgeCapabilities.MOBILE_NET_TCP -> {
                if ('@' in raw) return fallback
                val prefix = when {
                    raw.startsWith("TCP+TLS ") -> "TCP+TLS"
                    raw.startsWith("TCP ") -> "TCP"
                    else -> return fallback
                }
                val hp = sanitizeHostPort(raw.substringAfter(' ')) ?: return fallback
                clampSingleLine("$prefix $hp")
            }
            EdgeCapabilities.MOBILE_NET_UDP -> {
                if ('@' in raw || !raw.startsWith("UDP ")) return fallback
                val hp = sanitizeHostPort(raw.substringAfter(' ')) ?: return fallback
                clampSingleLine("UDP $hp")
            }
            EdgeCapabilities.MOBILE_NET_TCP_BATCH -> {
                if ('@' in raw || !raw.startsWith("TCP_BATCH ")) return fallback
                val rest = raw.substringAfter(' ').trim()
                val firstToken = rest.substringBefore(' ')
                val hp = sanitizeHostPort(firstToken) ?: return fallback
                val suffix = rest.substringAfter(' ', "").trim()
                if (suffix.isEmpty()) {
                    clampSingleLine("TCP_BATCH $hp")
                } else {
                    val m = Regex("^\\(\\+([1-9][0-9]{0,3})\\)$").matchEntire(suffix) ?: return fallback
                    clampSingleLine("TCP_BATCH $hp (+${m.groupValues[1]})")
                }
            }
            else -> "edge"
        }
    }

    private fun buildHttpSummary(targetOrigin: String?, method: String?, relativePath: String?): String? {
        val verb = (method?.trim()?.uppercase()?.ifEmpty { "GET" }) ?: "GET"
        if (verb !in ALLOWED_HTTP_METHODS) return null
        val origin = sanitizeHttpOrigin(targetOrigin) ?: return null
        val path = sanitizeHttpPath(relativePath)
        return "$verb $origin$path"
    }

    private fun reparseHttpSummary(raw: String): String? {
        val firstLine = raw.substringBefore('\n').substringBefore('\r').trim()
        val sp = firstLine.indexOf(' ')
        if (sp <= 0) return null
        val verb = firstLine.substring(0, sp).trim().uppercase()
        if (verb !in ALLOWED_HTTP_METHODS) return null
        val urlPart = firstLine.substring(sp + 1).trim()
        val rebuilt = parseAndRebuildHttpUrl(urlPart) ?: return null
        return "$verb $rebuilt"
    }

    private fun buildDiagSummary(targetOrigin: String?): String? {
        val origin = sanitizeHttpOrigin(targetOrigin) ?: return null
        return "DIAG $origin"
    }

    private fun reparseDiagSummary(raw: String): String? {
        val firstLine = raw.substringBefore('\n').substringBefore('\r').trim()
        if (!firstLine.startsWith("DIAG ")) return null
        val origin = sanitizeHttpOrigin(firstLine.substring(5).trim()) ?: return null
        return "DIAG $origin"
    }

    private fun reparseDnsSummary(raw: String): String? {
        val firstLine = raw.substringBefore('\n').substringBefore('\r').trim()
        if (!firstLine.startsWith("DNS ")) return null
        val body = firstLine.substring(4).trim()
        val parts = body.split(" @ ")
        if (parts.size > 2) return null
        val normServer = if (parts.size == 2) {
            EdgeSsrfGuard.normalizeIp(parts[1].trim())?.ip ?: return null
        } else {
            null
        }
        val left = parts[0].trim()
        if ('@' in left) return null
        val tokens = left.split(' ').filter { it.isNotEmpty() }
        if (tokens.size != 2) return null
        val rawTypes = tokens[0].split(',')
        if (rawTypes.isEmpty() || rawTypes.size > 6) return null
        val validTypes = ArrayList<String>(rawTypes.size)
        for (t in rawTypes) {
            val rt = EdgeDnsCodec.RecordType.fromWire(t) ?: return null
            if (rt.wire !in validTypes) validTypes.add(rt.wire)
        }
        val validName = sanitizeDnsName(tokens[1]) ?: return null
        val typesStr = validTypes.joinToString(",")
        return if (normServer != null) "DNS $typesStr $validName @ $normServer" else "DNS $typesStr $validName"
    }

    private fun buildDnsSummary(params: JsonObject?): String? {
        if (params == null) return null
        if (params.keys.any { it !in ALLOWED_DNS_KEYS }) return null
        val rawName = rawStringParam(params, "name", 1, 253) ?: return null
        val validatedName = runCatching { EdgeDnsCodec.validateQueryName(rawName) }.getOrNull() ?: return null
        val name = sanitizeDnsName(validatedName) ?: return null

        // Strictly align with EdgeNetPrimitives.executeNetDns: ONLY omitted key defaults to [A, AAAA];
        // explicit `recordTypes: null` or malformed/empty/unsupported entries fall back to `"net.dns"` (#8489, #8499).
        val typesEl = params["recordTypes"]
        val types: String = if (typesEl == null) {
            "A,AAAA"
        } else {
            val arr = typesEl as? JsonArray ?: return null
            if (arr.isEmpty() || arr.size > 6) return null
            val parsed = ArrayList<String>(arr.size)
            for (el in arr) {
                val s = (el as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
                val rt = EdgeDnsCodec.RecordType.fromWire(s) ?: return null
                if (rt.wire !in parsed) parsed.add(rt.wire)
            }
            parsed.joinToString(",")
        }

        // Match optionalString(params, "transport", 3, 3): check raw length BEFORE normalizing (#8499).
        val transportEl = params["transport"]
        if (transportEl != null && transportEl !is kotlinx.serialization.json.JsonNull) {
            val rawTransport = (transportEl as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
            if (rawTransport.length != 3) return null
            val t = rawTransport.lowercase()
            if (t != "udp" && t != "tcp") return null
        }

        val timeoutEl = params["timeoutMs"]
        if (timeoutEl != null && timeoutEl !is kotlinx.serialization.json.JsonNull) {
            val ms = (timeoutEl as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull ?: return null
            if (ms !in 200..5000) return null
        }

        // Match optionalString(params, "server", 3, 64): check raw length & canonical IP without trimming (#8499).
        val serverEl = params["server"]
        val server: String? = if (serverEl == null || serverEl is kotlinx.serialization.json.JsonNull) {
            null
        } else {
            val rawServer = (serverEl as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
            if (rawServer.length !in 3..64 || rawServer.any { it.isWhitespace() || it.isISOControl() }) return null
            if ('%' in rawServer || EdgeSsrfGuard.hasAmbiguousIpSpelling(rawServer)) return null
            EdgeSsrfGuard.normalizeIp(rawServer)?.ip ?: return null
        }
        return if (server != null) "DNS $types $name @ $server" else "DNS $types $name"
    }

    private fun buildTcpSummary(targetOrigin: String?, params: JsonObject?): String? {
        if (params != null && params.keys.any { it !in ALLOWED_TCP_KEYS }) return null
        val tlsEl = params?.get("tls")
        val tls = when {
            tlsEl == null || tlsEl is kotlinx.serialization.json.JsonNull -> false
            else -> (tlsEl as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull ?: return null
        }
        val hp = sanitizeHostPort(targetOrigin) ?: return null
        val prefix = if (tls) "TCP+TLS" else "TCP"
        return "$prefix $hp"
    }

    private fun buildUdpSummary(targetOrigin: String?, params: JsonObject?): String? {
        if (params != null && params.keys.any { it !in ALLOWED_UDP_KEYS }) return null
        val hp = sanitizeHostPort(targetOrigin) ?: return null
        return "UDP $hp"
    }

    private fun buildTcpBatchSummary(params: JsonObject?): String? {
        if (params == null) return null
        if (params.keys.any { it !in ALLOWED_TCP_BATCH_KEYS }) return null
        val arr = params["targets"] as? JsonArray ?: return null
        if (arr.isEmpty() || arr.size > 256) return null

        // Validate optional top-level params strictly so malformed batch requests fall back cleanly (#8489).
        val timeoutEl = params["timeoutMs"]
        if (timeoutEl != null && timeoutEl !is kotlinx.serialization.json.JsonNull) {
            val v = (timeoutEl as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull ?: return null
            if (v !in 150..2000) return null
        }
        val concEl = params["concurrency"]
        if (concEl != null && concEl !is kotlinx.serialization.json.JsonNull) {
            val v = (concEl as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull ?: return null
            if (v !in 1..32) return null
        }
        val grabEl = params["grabBannerBytes"]
        if (grabEl != null && grabEl !is kotlinx.serialization.json.JsonNull) {
            val v = (grabEl as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull ?: return null
            if (v !in 0..512) return null
        }
        val probeEl = params["probeTls"]
        if (probeEl != null && probeEl !is kotlinx.serialization.json.JsonNull) {
            (probeEl as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull ?: return null
        }

        // Strict all-or-nothing target validation: ANY malformed entry rejects the whole batch to `"tcp_batch"` (#8489, #8499).
        var firstHostPort: String? = null
        for (el in arr) {
            val obj = el as? JsonObject ?: return null
            if (obj.keys.any { it !in ALLOWED_TCP_BATCH_TARGET_KEYS }) return null
            val rawIp = rawStringParam(obj, "ip", 3, 64) ?: return null
            if (rawIp.any { it.isWhitespace() || it.isISOControl() } || '%' in rawIp || EdgeSsrfGuard.hasAmbiguousIpSpelling(rawIp)) return null
            val ip = EdgeSsrfGuard.normalizeIp(rawIp) ?: return null
            val port = (obj["port"] as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull ?: return null
            if (port !in 1..65535) return null
            if (firstHostPort == null) {
                firstHostPort = formatHostPort(ip.ip, port, ip.family == 6)
            }
        }
        val first = firstHostPort ?: return null
        return if (arr.size == 1) "TCP_BATCH $first" else "TCP_BATCH $first (+${arr.size - 1})"
    }

    /** Parse an HTTP(S) URL or origin and rebuild strictly as `scheme://host[:nonDefaultPort]` (discarding userinfo/query/fragment/path). */
    internal fun sanitizeHttpOrigin(raw: String?): String? {
        val trimmed = raw?.trim() ?: return null
        if (trimmed.isEmpty() || trimmed.any { it.isISOControl() || it.isWhitespace() }) return null
        val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
        val scheme = uri.scheme?.lowercase() ?: return null
        if (scheme != "http" && scheme != "https") return null
        val rawHost = uri.host?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val (safeHost, isIpv6) = validateHost(rawHost) ?: return null
        val port = uri.port
        if (port != -1 && port !in 1..65535) return null
        val includePort = port != -1 && !((scheme == "http" && port == 80) || (scheme == "https" && port == 443))
        val hostLit = if (isIpv6) "[$safeHost]" else safeHost
        return if (includePort) "$scheme://$hostLit:$port" else "$scheme://$hostLit"
    }

    private fun parseAndRebuildHttpUrl(rawUrl: String): String? {
        val clean = rawUrl.trim()
        if (clean.isEmpty() || clean.any { it.isISOControl() || it.isWhitespace() }) return null
        val uri = runCatching { URI(clean) }.getOrNull() ?: return null
        val origin = sanitizeHttpOrigin(clean) ?: return null
        val path = sanitizeHttpPath(uri.rawPath)
        return "$origin$path"
    }

    /**
     * Strictly sanitize an HTTP relative path:
     * - Strips raw `?`, `#`, `;`, `@`, whitespace, control chars, AND `%` (which automatically strips encoded
     *   delimiters like `%3F`, `%23`, `%40`, `%0D`, `%0A`, `%00`).
     * - Preserves only `[a-zA-Z0-9._~/-]`, normalized with a single leading `/` and capped at [MAX_PATH_CHARS].
     */
    internal fun sanitizeHttpPath(rawPath: String?): String {
        if (rawPath.isNullOrBlank()) return "/"
        val s = rawPath.trim()
        val cut = StringBuilder()
        for (ch in s) {
            if (ch == '?' || ch == '#' || ch == ';' || ch == '@' || ch == '%' || ch.isISOControl() || ch.isWhitespace()) {
                break
            }
            if (ch in 'a'..'z' || ch in 'A'..'Z' || ch in '0'..'9' || ch == '/' || ch == '.' || ch == '_' || ch == '-' || ch == '~') {
                cut.append(ch)
            } else {
                break
            }
        }
        val cleaned = cut.toString().replace(Regex("/{2,}"), "/")
        if (cleaned.isEmpty()) return "/"
        val normalized = if (cleaned.startsWith("/")) cleaned else "/$cleaned"
        return if (normalized.length <= MAX_PATH_CHARS) normalized else "${normalized.substring(0, MAX_PATH_CHARS - 1)}…"
    }

    internal fun sanitizeHostPort(raw: String?): String? {
        val s = raw?.trim() ?: return null
        if (s.isEmpty() || s.any { it.isISOControl() || it.isWhitespace() }) return null
        if ("://" in s || '?' in s || '#' in s || '/' in s || '@' in s || '%' in s) return null
        val hostRaw: String
        val portStr: String
        if (s.startsWith("[")) {
            val close = s.indexOf(']')
            if (close <= 1 || close + 2 >= s.length || s[close + 1] != ':') return null
            hostRaw = s.substring(1, close)
            portStr = s.substring(close + 2)
        } else {
            val colon = s.lastIndexOf(':')
            if (colon <= 0 || colon != s.indexOf(':') || colon + 1 >= s.length) return null
            hostRaw = s.substring(0, colon)
            portStr = s.substring(colon + 1)
        }
        val port = portStr.toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
        val (safeHost, isIpv6) = validateHost(hostRaw) ?: return null
        return formatHostPort(safeHost, port, isIpv6)
    }

    private fun sanitizeDnsName(raw: String): String? {
        val trimmed = raw.trim().removeSuffix(".")
        if (trimmed.isEmpty() || trimmed.length > MAX_HOST_CHARS) return null
        if (trimmed.any { it.isISOControl() || it.isWhitespace() }) return null
        if (!DNS_NAME_RE.matches(trimmed)) return null
        return trimmed.lowercase()
    }

    private fun validateHost(rawHost: String): Pair<String, Boolean>? {
        val unbracketed = if (rawHost.startsWith("[") && rawHost.endsWith("]") && rawHost.length > 2) {
            rawHost.substring(1, rawHost.length - 1)
        } else {
            rawHost
        }
        if (unbracketed.isEmpty() || unbracketed.any { it.isISOControl() || it.isWhitespace() }) return null
        if ('%' in unbracketed || '@' in unbracketed || '?' in unbracketed || '#' in unbracketed || '/' in unbracketed) return null
        EdgeSsrfGuard.normalizeIp(unbracketed)?.let { norm ->
            return norm.ip to (norm.family == 6)
        }
        if (unbracketed.length > MAX_HOST_CHARS || !HOSTNAME_RE.matches(unbracketed)) return null
        return unbracketed.lowercase() to false
    }

    private fun formatHostPort(host: String, port: Int, isIpv6: Boolean): String =
        if (isIpv6) "[$host]:$port" else "$host:$port"

    private fun containsUnsafeChars(s: String): Boolean =
        s.any { it == '?' || it == '#' || it == '%' || it == ';' || it.isISOControl() }

    private fun rawStringParam(obj: JsonObject, key: String, minLen: Int, maxLen: Int): String? {
        val raw = (obj[key] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
        return if (raw.length in minLen..maxLen) raw else null
    }

    private fun clampSingleLine(raw: String): String {
        val cleaned = raw.filter { !it.isISOControl() }.trim()
        if (cleaned.codePointCount(0, cleaned.length) <= MAX_SUMMARY_CODE_POINTS) return cleaned
        val endIdx = cleaned.offsetByCodePoints(0, MAX_SUMMARY_CODE_POINTS - 1)
        return "${cleaned.substring(0, endIdx)}…"
    }
}

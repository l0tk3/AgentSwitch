package com.agentswitch.kit.edge

import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.net.URI
import java.net.URLDecoder

/**
 * Final-dialer SSRF protection for Android Edge capabilities (`docs/edge-tools-v0.md §2.3`, aligned 1:1 with
 * `packages/daemon/src/edge/ssrf.ts`).
 *
 * Enforces:
 * - Structured `origin` + relative `path` only; rejects ambiguous IP spellings, userinfo, fragments, and path traversal.
 * - Full A/AAAA DNS validation on the execution network: ANY forbidden address rejects the entire request.
 * - Blocks loopback, all active local interface IPs, unspecified, multicast, link-local, cloud metadata,
 *   IPv6 transition/reserved blocks (NAT64, 6to4, Teredo, IPv4-translated, IPv4-compat, Discard, Doc),
 *   and AgentSwitch control ports.
 * - Private/LAN ranges require explicit `allowApprovedPrivate = true`.
 */
object EdgeSsrfGuard {
    data class ParsedTarget(
        val scheme: String,
        val hostname: String,
        val port: Int,
        val origin: String,
        val relativePath: String,
    )

    data class ParsedHostPort(
        val hostname: String,
        val port: Int,
        val canonical: String,
        val isIpLiteral: Boolean,
        val normalizedIp: NormalizedIp?,
    )

    data class NormalizedIp(
        val ip: String,
        val family: Int,
    )

    enum class IpClass { FORBIDDEN, PRIVATE_LAN, PUBLIC }

    data class Policy(
        val forbiddenPorts: Set<Int> = DEFAULT_CONTROL_PORTS,
        val allowApprovedPrivate: Boolean = false,
        val allowHttp: Boolean = false,
        val localInterfaceIps: Set<String> = collectLocalInterfaceIps(),
        /** Tests ONLY: allow loopback hosts against a local MockWebServer on non-control ports. */
        val testAllowLoopbackHosts: Set<String> = emptySet(),
    )

    val DEFAULT_CONTROL_PORTS: Set<Int> = setOf(4713, 4714)

    private val AMBIGUOUS_NUMERIC_HOST = Regex("^(?:0x[0-9a-f]+|0[0-7]+|\\d+)$", RegexOption.IGNORE_CASE)
    private val OCTET_OR_HEX = Regex("^(?:0x[0-9a-f]+|\\d+)$", RegexOption.IGNORE_CASE)
    private val ORIGIN_PATTERN = Regex("^(https?)://([^/?#]+)$", RegexOption.IGNORE_CASE)
    private val SCHEME_PREFIX = Regex("^[a-z][a-z0-9+.-]*://", RegexOption.IGNORE_CASE)
    private val ENCODED_TRAVERSAL = Regex("%2e|%5c|%00", RegexOption.IGNORE_CASE)
    private val IPV4_DOTTED = Regex("^(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})$")
    private val IPV4_MAPPED_V6 = Regex("^::ffff:(\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}\\.\\d{1,3})$", RegexOption.IGNORE_CASE)
    private val STRICT_PORT = Regex("^[1-9][0-9]{0,4}$")
    private val DNS_LABEL = Regex("^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")

    /** Detect ambiguous IPv4 spellings like `0177.0.0.1`, `0x7f.0.0.1`, `127.1`, `2130706433`. */
    fun hasAmbiguousIpSpelling(rawHost: String): Boolean {
        val h = rawHost.trim().lowercase()
        if (h.isEmpty()) return true
        if (h.startsWith("[") && h.endsWith("]")) return false
        if (AMBIGUOUS_NUMERIC_HOST.matches(h)) return true
        val parts = h.split('.')
        if (parts.size in 2..4 && parts.all { OCTET_OR_HEX.matches(it) }) {
            if (parts.size != 4) return true
            if (parts.any { it.startsWith("0x") || (it.length > 1 && it.startsWith("0")) }) return true
        }
        return false
    }

    /** Reject path traversal segments (`.`, `..`, `%2e`, `%5c`, `%00`, backslashes, fragments, scheme prefixes). */
    fun assertSafeRelativePath(relativePath: String): String {
        val rel = relativePath.ifEmpty { "/" }
        if (!rel.startsWith("/") || rel.startsWith("//") || rel.any { it == '\r' || it == '\n' || it == '\u0000' || it == '\\' } || SCHEME_PREFIX.containsMatchIn(rel)) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "path must be a relative path starting with single /")
        }
        if ('#' in rel) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "fragment is not allowed in relative path")
        }
        val qIdx = rel.indexOf('?')
        val pathname = if (qIdx >= 0) rel.substring(0, qIdx) else rel
        if (ENCODED_TRAVERSAL.containsMatchIn(pathname)) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "encoded traversal or null bytes in path are forbidden")
        }
        for (seg in pathname.split('/')) {
            if (seg == "." || seg == "..") {
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "dot-segment traversal in path is forbidden")
            }
            val decoded = try {
                // Use percent-decoding without converting `+` to space.
                URLDecoder.decode(seg.replace("+", "%2B"), "UTF-8")
            } catch (_: Exception) {
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "malformed percent encoding in path")
            }
            if (decoded == "." || decoded == ".." || '/' in decoded || '\\' in decoded || '\u0000' in decoded) {
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "decoded path traversal is forbidden")
            }
        }
        return rel
    }

    /** Parse and strictly validate structured `origin` + relative `path`. */
    fun parseStructuredTarget(origin: String, relativePath: String = "/", allowHttp: Boolean = false): ParsedTarget {
        val rawOrigin = origin.trim()
        if (rawOrigin.isEmpty() || rawOrigin.any { it.isWhitespace() || it == '\r' || it == '\n' || it == '\u0000' }) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "invalid target origin")
        }
        val match = ORIGIN_PATTERN.matchEntire(rawOrigin)
            ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "origin must be scheme://host[:port] with no path/query/fragment")
        val scheme = match.groupValues[1].lowercase()
        if (scheme == "http" && !allowHttp) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "plaintext http is not allowed for this request")
        }
        val authority = match.groupValues[2]
        if ('@' in authority) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "userinfo in origin is forbidden")
        }
        val hostPart = if (authority.startsWith("[")) {
            val close = authority.indexOf(']')
            if (close < 0) throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "unclosed IPv6 literal")
            authority.substring(0, close + 1)
        } else {
            authority.substringBefore(':')
        }
        if (hasAmbiguousIpSpelling(hostPart)) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "ambiguous IP spelling is forbidden")
        }

        val uri = try {
            URI(rawOrigin)
        } catch (_: Exception) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "malformed origin URI")
        }
        val host = uri.host?.lowercase()?.removePrefix("[")?.removeSuffix("]")
            ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "missing host in origin")
        if (host.isEmpty() || uri.userInfo != null || !uri.rawPath.isNullOrEmpty() || uri.rawQuery != null || uri.rawFragment != null) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "origin must not contain path, query, fragment, or userinfo")
        }
        val defaultPort = if (scheme == "https") 443 else 80
        val port = if (uri.port == -1) defaultPort else uri.port
        if (port !in 1..65535) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "invalid port")
        }
        val safePath = assertSafeRelativePath(relativePath)
        val formattedHost = if (':' in host) "[$host]" else host
        val canonicalOrigin = if (port == defaultPort) "$scheme://$formattedHost" else "$scheme://$formattedHost:$port"
        return ParsedTarget(
            scheme = scheme,
            hostname = host,
            port = port,
            origin = canonicalOrigin,
            relativePath = safePath,
        )
    }

    /**
     * Parse and strictly validate canonical `host_port` targets (`Edge-v1a-Contract-7846.md` §1.2):
     * - IPv4: `192.168.31.10:22` (rejects ambiguous spellings `0177.0.0.1`, `127.1`, `0x7f000001`, decimal integers)
     * - IPv6: `[fd00::10]:22` (brackets required; zone ID `%en0` rejected)
     * - Hostname: `printer.local:9100` (ASCII DNS hostname 1..253 chars, no scheme/path/query/fragment/userinfo/whitespace/control)
     * - Port: required integer `1..65535` (no leading `+` or leading zeroes)
     */
    fun parseHostPortTarget(raw: String): ParsedHostPort {
        if (raw.isEmpty() || raw != raw.trim() || raw.any { it.isWhitespace() || it.isISOControl() }) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "invalid host_port target")
        }
        if ("://" in raw || '/' in raw || '?' in raw || '#' in raw || '@' in raw || '\\' in raw || '%' in raw) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "host_port must not contain scheme, path, query, fragment, userinfo, or zone id")
        }
        if (raw.startsWith("[")) {
            val close = raw.indexOf(']')
            if (close < 2 || close + 2 >= raw.length || raw[close + 1] != ':') {
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "malformed bracketed IPv6 host_port")
            }
            val rawHost = raw.substring(1, close).lowercase()
            val portStr = raw.substring(close + 2)
            val port = parseStrictPort(portStr)
            if (':' !in rawHost || '%' in rawHost) {
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "bracketed host_port must contain an IPv6 literal without zone id")
            }
            val groups = expandIpv6(rawHost)
                ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "invalid IPv6 literal in host_port")
            val norm = normalizeIp(rawHost)
                ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "invalid IPv6 literal in host_port")
            // Reject IPv4-mapped IPv6 (`[::ffff:...]`) for strict parity with Daemon `parseHostPortTarget`.
            if (norm.family != 6) {
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "IPv4-mapped IPv6 is not allowed in host_port")
            }
            val canonicalHost = formatCanonicalIpv6(groups)
            return ParsedHostPort(
                hostname = canonicalHost,
                port = port,
                canonical = "[$canonicalHost]:$port",
                isIpLiteral = true,
                normalizedIp = norm,
            )
        }

        val firstColon = raw.indexOf(':')
        val lastColon = raw.lastIndexOf(':')
        if (firstColon <= 0 || firstColon != lastColon || firstColon == raw.length - 1) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "host_port must be <host>:<port> (IPv6 requires brackets)")
        }
        val rawHost = raw.substring(0, firstColon).lowercase()
        val portStr = raw.substring(firstColon + 1)
        val port = parseStrictPort(portStr)

        if (hasAmbiguousIpSpelling(rawHost)) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "ambiguous IP spelling is forbidden")
        }
        val ipv4 = parseValidIpv4(rawHost)
        if (ipv4 != null) {
            return ParsedHostPort(
                hostname = ipv4,
                port = port,
                canonical = "$ipv4:$port",
                isIpLiteral = true,
                normalizedIp = NormalizedIp(ipv4, 4),
            )
        }
        if (!isValidAsciiHostname(rawHost)) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "invalid ASCII DNS hostname in host_port")
        }
        return ParsedHostPort(
            hostname = rawHost,
            port = port,
            canonical = "$rawHost:$port",
            isIpLiteral = false,
            normalizedIp = null,
        )
    }

    fun isValidAsciiHostname(host: String): Boolean {
        val h = host.lowercase()
        if (h.isEmpty() || h.length > 253 || h.startsWith(".") || h.endsWith(".")) return false
        val labels = h.split('.')
        if (labels.any { it.isEmpty() || !DNS_LABEL.matches(it) }) return false
        // Reject all-numeric last label to prevent numeric TLD / decimal IP ambiguity.
        if (labels.last().all { it in '0'..'9' }) return false
        return true
    }

    fun isFakeIp(rawIp: String): Boolean {
        val norm = normalizeIp(rawIp) ?: return false
        if (norm.family != 4) return false
        return inCidr4(ipv4ToLong(norm.ip), "198.18.0.0", 15)
    }

    /** True for Carrier-Grade NAT (`100.64.0.0/10`, RFC 6598). */
    fun isCgnat(rawIp: String): Boolean {
        val norm = normalizeIp(rawIp) ?: return false
        if (norm.family != 4) return false
        return inCidr4(ipv4ToLong(norm.ip), "100.64.0.0", 10)
    }

    /**
     * True if [targetIp] is strictly inside the actual private RFC-1918 IPv4 subnet (`lanIpv4/lanPrefixLength`)
     * or `/64` IPv6 ULA prefix (`lanIpv6s`), excluding the interface's own IP, network address, directed broadcast,
     * subnet-router anycast, and Fake-IP.
     */
    fun isInActualPrivateSubnet(
        targetIp: String,
        lanIpv4: String?,
        lanPrefixLength: Int?,
        lanIpv6s: List<String>,
    ): Boolean {
        val target = normalizeIp(targetIp) ?: return false
        if (target.family == 4) {
            if (lanIpv4 == null || lanPrefixLength == null || lanPrefixLength !in 1..30) return false
            val lanNorm = normalizeIp(lanIpv4)?.takeIf { it.family == 4 } ?: return false
            if (!isPrivateRfc1918OrUla(lanNorm.ip) || isFakeIp(lanNorm.ip)) return false
            if (!isPrivateRfc1918OrUla(target.ip) || isFakeIp(target.ip)) return false
            val lanLong = ipv4ToLong(lanNorm.ip)
            val targetLong = ipv4ToLong(target.ip)
            if (targetLong == lanLong) return false
            val mask = (0xffffffffL shl (32 - lanPrefixLength)) and 0xffffffffL
            val net = lanLong and mask
            val bcast = net or (mask.inv() and 0xffffffffL)
            if ((targetLong and mask) != net) return false
            if (targetLong == net || targetLong == bcast) return false
            return true
        }
        return isInEffectiveScanSubnet(targetIp, null, null, lanIpv6s)
    }

    /** True for RFC-1918 IPv4 (`10/8`, `172.16/12`, `192.168/16`) or IPv6 ULA (`fc00::/7`, excluding AWS IMDS). */
    fun isPrivateRfc1918OrUla(rawIp: String): Boolean {
        val norm = normalizeIp(rawIp) ?: return false
        if (norm.family == 4) {
            val n = ipv4ToLong(norm.ip)
            return inCidr4(n, "10.0.0.0", 8) ||
                inCidr4(n, "172.16.0.0", 12) ||
                inCidr4(n, "192.168.0.0", 16)
        }
        val g = norm.ip.split(':').map { it.toInt(16) }
        val isAwsImds6 = g[0] == 0xfd00 && g[1] == 0x0ec2 && g[2] == 0 && g[3] == 0 && g[4] == 0 && g[5] == 0 && g[6] == 0 && g[7] == 0x0254
        return !isAwsImds6 && (g[0] and 0xfe00) == 0xfc00
    }

    /** Compute canonical IPv4 subnet CIDR (e.g. `192.168.31.42`, `24` -> `192.168.31.0/24`). */
    fun ipv4SubnetCidr(ipv4: String, prefixLength: Int): String? {
        if (prefixLength !in 0..32) return null
        val norm = normalizeIp(ipv4)?.takeIf { it.family == 4 } ?: return null
        val n = ipv4ToLong(norm.ip)
        val mask = if (prefixLength == 0) 0L else (0xffffffffL shl (32 - prefixLength)) and 0xffffffffL
        val net = n and mask
        return "${longToIpv4(net)}/$prefixLength"
    }

    /** Compute canonical IPv6 /64 prefix CIDR (e.g. `fd00::42` -> `fd00::/64`). */
    fun ipv6Prefix64Cidr(ipv6: String): String? {
        val norm = normalizeIp(ipv6)?.takeIf { it.family == 6 } ?: return null
        val groups = norm.ip.split(':').map { it.toInt(16) }.toIntArray()
        for (i in 4..7) groups[i] = 0
        return "${formatCanonicalIpv6(groups)}/64"
    }

    /** True if [targetIp] equals `255.255.255.255`, the Wi-Fi IPv4 directed broadcast address, or the Wi-Fi IPv4 network address. */
    fun isDirectedBroadcast(targetIp: String, wifiIpv4: String?, wifiPrefixLength: Int?): Boolean {
        val norm = normalizeIp(targetIp) ?: return true
        if (norm.family != 4) return false
        if (norm.ip == "255.255.255.255") return true
        if (wifiIpv4 == null || wifiPrefixLength == null || wifiPrefixLength !in 1..30) return false
        val wifiNorm = normalizeIp(wifiIpv4)?.takeIf { it.family == 4 } ?: return false
        val mask = (0xffffffffL shl (32 - wifiPrefixLength)) and 0xffffffffL
        val net = ipv4ToLong(wifiNorm.ip) and mask
        val bcast = net or (mask.inv() and 0xffffffffL)
        val ipLong = ipv4ToLong(norm.ip)
        return ipLong == bcast || ipLong == net
    }

    /**
     * Hard ACL for `mobile.net.tcp_batch` (§2.2):
     * - Target must be strictly inside the phone's active Wi-Fi private RFC-1918 subnet (clamped to `/24` around the
     *   phone's IPv4 when Wi-Fi prefix < 24) OR inside the `/64` prefix of one of the phone's Wi-Fi IPv6 ULA addresses.
     * - Rejects IPv4 network address and directed broadcast address (both actual Wi-Fi prefix and effective `/24`),
     *   as well as phone's own interface IP.
     */
    fun isInEffectiveScanSubnet(
        targetIp: String,
        wifiIpv4: String?,
        wifiPrefixLength: Int?,
        wifiIpv6s: List<String>,
    ): Boolean {
        val target = normalizeIp(targetIp) ?: return false
        if (target.family == 4) {
            if (wifiIpv4 == null || wifiPrefixLength == null || wifiPrefixLength !in 1..30) return false
            val wifiNorm = normalizeIp(wifiIpv4)?.takeIf { it.family == 4 } ?: return false
            if (!isPrivateRfc1918OrUla(wifiNorm.ip) || isFakeIp(wifiNorm.ip)) return false
            if (!isPrivateRfc1918OrUla(target.ip) || isFakeIp(target.ip)) return false
            val wifiLong = ipv4ToLong(wifiNorm.ip)
            val targetLong = ipv4ToLong(target.ip)
            if (targetLong == wifiLong) return false
            // Actual Wi-Fi network & broadcast rejection
            val actualMask = (0xffffffffL shl (32 - wifiPrefixLength)) and 0xffffffffL
            val actualNet = wifiLong and actualMask
            val actualBcast = actualNet or (actualMask.inv() and 0xffffffffL)
            if (targetLong == actualNet || targetLong == actualBcast) return false
            // Effective scan prefix clamped to >= /24
            val effPrefix = maxOf(wifiPrefixLength, 24)
            val effMask = (0xffffffffL shl (32 - effPrefix)) and 0xffffffffL
            val effNet = wifiLong and effMask
            val effBcast = effNet or (effMask.inv() and 0xffffffffL)
            if ((targetLong and effMask) != effNet) return false
            if (targetLong == effNet || targetLong == effBcast) return false
            return true
        }

        // IPv6 ULA /64 scan scope
        if (!isPrivateRfc1918OrUla(target.ip)) return false
        val targetGroups = target.ip.split(':').map { it.toInt(16) }
        // Reject subnet-router anycast (::0 suffix)
        if (targetGroups[4] == 0 && targetGroups[5] == 0 && targetGroups[6] == 0 && targetGroups[7] == 0) return false
        for (rawV6 in wifiIpv6s) {
            val w = normalizeIp(rawV6)?.takeIf { it.family == 6 } ?: continue
            if (!isPrivateRfc1918OrUla(w.ip)) continue
            if (w.ip == target.ip) return false
            val wGroups = w.ip.split(':').map { it.toInt(16) }
            if (wGroups[0] == targetGroups[0] &&
                wGroups[1] == targetGroups[1] &&
                wGroups[2] == targetGroups[2] &&
                wGroups[3] == targetGroups[3]
            ) {
                return true
            }
        }
        return false
    }

    /** Validate ALL resolved addresses for a `host_port` target (`mobile.net.tcp` / `mobile.net.udp`). */
    fun validateHostPortResolvedAddresses(
        target: ParsedHostPort,
        addresses: List<InetAddress>,
        policy: Policy,
    ): List<InetAddress> {
        if (target.port in policy.forbiddenPorts) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "target port is a protected control port")
        }
        if (addresses.isEmpty()) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "DNS resolution returned no addresses")
        }
        for (addr in addresses) {
            val norm = normalizeIp(addr)
                ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "unparseable resolved IP")
            if (norm.ip in policy.testAllowLoopbackHosts && (norm.ip == "127.0.0.1" || norm.ip == "0000:0000:0000:0000:0000:0000:0000:0001")) {
                continue
            }
            when (classifyIp(norm.ip, policy.localInterfaceIps)) {
                IpClass.FORBIDDEN -> throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "resolved address is forbidden")
                IpClass.PRIVATE_LAN -> {
                    if (!policy.allowApprovedPrivate) {
                        throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "private LAN destination requires explicit approval")
                    }
                }
                IpClass.PUBLIC -> Unit
            }
        }
        return addresses
    }

    /** RFC 5952 compressed lowercase IPv6 formatter. */
    fun formatCanonicalIpv6(groups: IntArray): String {
        var bestStart = -1
        var bestLen = 0
        var curStart = -1
        var curLen = 0
        for (i in 0 until 8) {
            if (groups[i] == 0) {
                if (curStart < 0) curStart = i
                curLen++
                if (curLen > bestLen) {
                    bestStart = curStart
                    bestLen = curLen
                }
            } else {
                curStart = -1
                curLen = 0
            }
        }
        if (bestLen < 2) {
            return groups.joinToString(":") { it.toString(16) }
        }
        val sb = StringBuilder()
        var i = 0
        while (i < 8) {
            if (i == bestStart) {
                sb.append("::")
                i += bestLen
            } else {
                if (sb.isNotEmpty() && !sb.endsWith(":")) sb.append(':')
                sb.append(groups[i].toString(16))
                i++
            }
        }
        return sb.toString()
    }

    private fun parseStrictPort(portStr: String): Int {
        if (!STRICT_PORT.matches(portStr)) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "invalid port")
        }
        val port = portStr.toIntOrNull()
            ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "invalid port")
        if (port !in 1..65535) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "port out of range")
        }
        return port
    }

    private fun longToIpv4(v: Long): String =
        "${(v ushr 24) and 0xff}.${(v ushr 16) and 0xff}.${(v ushr 8) and 0xff}.${v and 0xff}"

    /** Expand IPv4-mapped IPv6 (`::ffff:127.0.0.1` / `::ffff:7f00:1`) to IPv4, or canonical 8-group IPv6. */
    fun normalizeIp(raw: String): NormalizedIp? {
        val trimmed = raw.trim().removePrefix("[").removeSuffix("]").substringBefore('%').lowercase()
        if (trimmed.isEmpty()) return null

        parseValidIpv4(trimmed)?.let { return NormalizedIp(it, 4) }

        val mapped = IPV4_MAPPED_V6.matchEntire(trimmed)
        if (mapped != null) {
            val v4 = parseValidIpv4(mapped.groupValues[1]) ?: return null
            return NormalizedIp(v4, 4)
        }

        if (':' !in trimmed) return null
        val groups = expandIpv6(trimmed) ?: return null
        if (groups[0] == 0 && groups[1] == 0 && groups[2] == 0 && groups[3] == 0 && groups[4] == 0 && groups[5] == 0xffff) {
            val a = (groups[6] ushr 8) and 0xff
            val b = groups[6] and 0xff
            val c = (groups[7] ushr 8) and 0xff
            val d = groups[7] and 0xff
            return NormalizedIp("$a.$b.$c.$d", 4)
        }
        return NormalizedIp(groups.joinToString(":") { it.toString(16).padStart(4, '0') }, 6)
    }

    fun normalizeIp(address: InetAddress): NormalizedIp? = when (address) {
        is Inet4Address -> normalizeIp(address.hostAddress ?: "")
        is Inet6Address -> normalizeIp(address.hostAddress ?: "")
        else -> normalizeIp(address.hostAddress ?: "")
    }

    /** Classify a normalized IP against SSRF safety rules (`ssrf.ts` 1:1 parity). */
    fun classifyIp(rawIp: String, localIps: Set<String> = emptySet()): IpClass {
        val norm = normalizeIp(rawIp) ?: return IpClass.FORBIDDEN
        if (norm.ip in localIps) return IpClass.FORBIDDEN

        if (norm.family == 4) {
            val n = ipv4ToLong(norm.ip)
            if (
                inCidr4(n, "0.0.0.0", 8) ||
                inCidr4(n, "127.0.0.0", 8) ||
                inCidr4(n, "169.254.0.0", 16) ||
                norm.ip == "100.100.100.200" ||
                inCidr4(n, "192.0.0.0", 24) ||
                inCidr4(n, "192.0.2.0", 24) ||
                inCidr4(n, "198.18.0.0", 15) ||
                inCidr4(n, "198.51.100.0", 24) ||
                inCidr4(n, "203.0.113.0", 24) ||
                inCidr4(n, "224.0.0.0", 4) ||
                inCidr4(n, "240.0.0.0", 4)
            ) {
                return IpClass.FORBIDDEN
            }
            if (
                inCidr4(n, "10.0.0.0", 8) ||
                inCidr4(n, "172.16.0.0", 12) ||
                inCidr4(n, "192.168.0.0", 16) ||
                inCidr4(n, "100.64.0.0", 10)
            ) {
                return IpClass.PRIVATE_LAN
            }
            return IpClass.PUBLIC
        }

        val g = norm.ip.split(':').map { it.toInt(16) }
        val isAllZero = g.all { it == 0 }
        val isLoopback = g.subList(0, 7).all { it == 0 } && g[7] == 1
        val isMulticast = (g[0] and 0xff00) == 0xff00
        val isLinkLocal = (g[0] and 0xffc0) == 0xfe80
        val isSiteLocalDeprecated = (g[0] and 0xffc0) == 0xfec0
        val isAwsImds6 = g[0] == 0xfd00 && g[1] == 0x0ec2 && g[2] == 0 && g[3] == 0 && g[4] == 0 && g[5] == 0 && g[6] == 0 && g[7] == 0x0254
        val isNat64 = g[0] == 0x0064 && g[1] == 0xff9b && ((g[2] == 0 && g[3] == 0 && g[4] == 0 && g[5] == 0) || g[2] == 0x0001)
        val is6to4 = g[0] == 0x2002
        val isTeredo = g[0] == 0x2001 && g[1] == 0x0000
        val isIpv4Translated = g[0] == 0 && g[1] == 0 && g[2] == 0 && g[3] == 0 && g[4] == 0xffff && g[5] == 0
        val isIpv4Compat = g[0] == 0 && g[1] == 0 && g[2] == 0 && g[3] == 0 && g[4] == 0 && g[5] == 0
        val isDiscard = g[0] == 0x0100 && g[1] == 0 && g[2] == 0 && g[3] == 0
        val isDoc6 = g[0] == 0x2001 && g[1] == 0x0db8

        if (
            isAllZero || isLoopback || isMulticast || isLinkLocal || isSiteLocalDeprecated || isAwsImds6 ||
            isNat64 || is6to4 || isTeredo || isIpv4Translated || isIpv4Compat || isDiscard || isDoc6
        ) {
            return IpClass.FORBIDDEN
        }
        if ((g[0] and 0xfe00) == 0xfc00) return IpClass.PRIVATE_LAN
        return IpClass.PUBLIC
    }

    /**
     * Validate ALL resolved A/AAAA addresses for [target]:
     * - Rejects forbidden AgentSwitch control ports.
     * - Rejects empty resolution.
     * - If ANY single address is forbidden (mixed dual-stack attack), rejects the entire request.
     * - If ANY address is private LAN and `policy.allowApprovedPrivate == false`, rejects the request.
     */
    fun validateResolvedAddresses(
        target: ParsedTarget,
        addresses: List<InetAddress>,
        policy: Policy,
    ): List<InetAddress> {
        if (target.port in policy.forbiddenPorts) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "target port is a protected control port")
        }
        if (addresses.isEmpty()) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "DNS resolution returned no addresses")
        }
        for (addr in addresses) {
            val norm = normalizeIp(addr)
                ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "unparseable resolved IP")
            if (norm.ip in policy.testAllowLoopbackHosts && (norm.ip == "127.0.0.1" || norm.ip == "0000:0000:0000:0000:0000:0000:0000:0001")) {
                continue
            }
            when (classifyIp(norm.ip, policy.localInterfaceIps)) {
                IpClass.FORBIDDEN -> throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "resolved address is forbidden")
                IpClass.PRIVATE_LAN -> {
                    if (!policy.allowApprovedPrivate) {
                        throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "private LAN destination requires explicit approval")
                    }
                }
                IpClass.PUBLIC -> Unit
            }
        }
        return addresses
    }

    fun collectLocalInterfaceIps(): Set<String> {
        val result = LinkedHashSet<String>()
        try {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return result
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    normalizeIp(addrs.nextElement())?.let { result.add(it.ip) }
                }
            }
        } catch (_: Exception) {
            // Fall through with whatever was collected.
        }
        return result
    }

    private fun parseValidIpv4(s: String): String? {
        val m = IPV4_DOTTED.matchEntire(s) ?: return null
        val octets = IntArray(4)
        for (i in 0 until 4) {
            val part = m.groupValues[i + 1]
            if (part.length > 1 && part.startsWith("0")) return null
            val v = part.toIntOrNull() ?: return null
            if (v !in 0..255) return null
            octets[i] = v
        }
        return "${octets[0]}.${octets[1]}.${octets[2]}.${octets[3]}"
    }

    private fun expandIpv6(addr: String): IntArray? {
        var work = addr
        val lastColon = work.lastIndexOf(':')
        if (lastColon >= 0 && '.' in work.substring(lastColon + 1)) {
            val v4 = parseValidIpv4(work.substring(lastColon + 1)) ?: return null
            val o = v4.split('.').map { it.toInt() }
            val hi = ((o[0] shl 8) or o[1]).toString(16)
            val lo = ((o[2] shl 8) or o[3]).toString(16)
            work = work.substring(0, lastColon) + ":$hi:$lo"
        }
        val halves = work.split("::")
        if (halves.size > 2) return null
        val left = if (halves[0].isNotEmpty()) halves[0].split(':').map { it.toIntOrNull(16) ?: return null } else emptyList()
        val right = if (halves.size == 2 && halves[1].isNotEmpty()) halves[1].split(':').map { it.toIntOrNull(16) ?: return null } else emptyList()
        if (left.any { it !in 0..0xffff } || right.any { it !in 0..0xffff }) return null
        if (halves.size == 1) {
            return if (left.size == 8) left.toIntArray() else null
        }
        val missing = 8 - (left.size + right.size)
        if (missing < 1) return null
        val out = IntArray(8)
        for (i in left.indices) out[i] = left[i]
        for (i in right.indices) out[left.size + missing + i] = right[i]
        return out
    }

    private fun ipv4ToLong(ip: String): Long {
        val parts = ip.split('.').map { it.toLong() }
        return ((parts[0] shl 24) or (parts[1] shl 16) or (parts[2] shl 8) or parts[3]) and 0xffffffffL
    }

    private fun inCidr4(ip: Long, base: String, bits: Int): Boolean {
        val mask = if (bits == 0) 0L else (0xffffffffL shl (32 - bits)) and 0xffffffffL
        return (ip and mask) == (ipv4ToLong(base) and mask)
    }
}

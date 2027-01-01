package com.agentswitch.kit.edge

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.SocketFactory
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.X509TrustManager
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import okhttp3.ConnectionPool
import okhttp3.CookieJar
import okhttp3.Dns
import okhttp3.EventListener
import okhttp3.Headers
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody

/** Non-PII physical Wi-Fi metadata for `mobile.net.path` and Wi-Fi-bound LAN ACLs (`Edge-v1a-Contract-7846.md` §2.1). */
data class EdgeWifiInfo(
    val available: Boolean,
    val interfaceName: String?,
    val ipv4: String?,
    val prefixLength: Int?,
    val cidr: String?,
    val ipv6: List<String>,
    val gateway: String?,
    val dnsServers: List<String>,
    val vpnActive: Boolean,
    val vpnLockdown: Boolean,
) {
    fun toJson(): JsonObject = buildJsonObject {
        put("available", JsonPrimitive(available))
        put("interfaceName", interfaceName?.let { JsonPrimitive(it) } ?: JsonNull)
        put("ipv4", ipv4?.let { JsonPrimitive(it) } ?: JsonNull)
        put("prefixLength", prefixLength?.let { JsonPrimitive(it) } ?: JsonNull)
        put("cidr", cidr?.let { JsonPrimitive(it) } ?: JsonNull)
        put("ipv6", JsonArray(ipv6.map { JsonPrimitive(it) }))
        put("gateway", gateway?.let { JsonPrimitive(it) } ?: JsonNull)
        put("dnsServers", JsonArray(dnsServers.map { JsonPrimitive(it) }))
        put("vpnActive", JsonPrimitive(vpnActive))
        put("vpnLockdown", JsonPrimitive(vpnLockdown))
    }
}

/** Non-PII local hotspot / tethering LAN metadata for `mobile.net.path`, LAN primitives, and jump tunnels (`#8485`, `#8515`). */
data class EdgeHotspotInfo(
    val available: Boolean,
    val interfaceName: String?,
    val ipv4: String?,
    val prefixLength: Int?,
    val cidr: String?,
    val ipv6: List<String> = emptyList(),
) {
    fun toJson(): JsonObject = buildJsonObject {
        put("available", JsonPrimitive(available))
        put("interfaceName", interfaceName?.let { JsonPrimitive(it) } ?: JsonNull)
        put("ipv4", ipv4?.let { JsonPrimitive(it) } ?: JsonNull)
        put("prefixLength", prefixLength?.let { JsonPrimitive(it) } ?: JsonNull)
        put("cidr", cidr?.let { JsonPrimitive(it) } ?: JsonNull)
        put("ipv6", JsonArray(ipv6.map { JsonPrimitive(it) }))
    }
}

/**
 * Isolated single-network binding for on-site Android Edge execution (`docs/edge-tools-v0.md §2.3`).
 *
 * On Android, DNS (`network.getAllByName`) and sockets (`network.socketFactory`) are strictly bound to one
 * `android.net.Network`. If that network is lost, [isLost] becomes true and execution aborts immediately — NEVER
 * falling back to default routing or retrying GET/HEAD like `HTTPTransport.kt`.
 */
interface EdgeNetworkBinding {
    val networkEpoch: String?
    val socketFactory: SocketFactory
    fun resolveAll(hostname: String): List<InetAddress>
    fun isLost(): Boolean
    fun localInterfaceIps(): Set<String> = EdgeSsrfGuard.collectLocalInterfaceIps()
    /** Optional hook so losing the bound network actively aborts in-flight sockets/calls (#6706). */
    fun registerCancelable(cancel: () -> Unit): () -> Unit = {}
    /** Read-only snapshot of existing network observations for `mobile.net.path` (ZERO implicit probing). */
    fun observeNetPath(): JsonObject
    /** Non-PII physical `TRANSPORT_WIFI` snapshot (`null` when no active Wi-Fi interface). */
    fun wifiInfo(): EdgeWifiInfo? = null
    /** Whether OS VPN lockdown has refused direct non-VPN socket binding on this network (#8083). */
    fun isVpnLockdown(): Boolean = wifiInfo()?.vpnLockdown == true
    /** Non-PII OS transport label for the bound network (`"wifi"`, `"cellular"`, `"ethernet"`, `"vpn"`, `"other"`, `"none"`, or `"unknown"`). */
    fun networkTransport(): String = "unknown"
    /** OS local-network permission state: `"granted" | "undetermined" | "denied"`. */
    fun localNetworkPermission(): String = "granted"
    /** Physical `TRANSPORT_WIFI` socket factory bypassing VPN/Fake-IP (`null` if Wi-Fi unavailable). */
    val wifiSocketFactory: SocketFactory? get() = null
    /** Bind a `DatagramSocket` to the active physical `TRANSPORT_WIFI` network (throws `EDGE_WIFI_UNAVAILABLE` / `EDGE_VPN_LOCKDOWN`). */
    fun bindWifiDatagramSocket(socket: DatagramSocket) {
        throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "physical Wi-Fi interface unavailable")
    }
    /** Bind a `DatagramSocket` to this bound network (for public unicast DNS/UDP). */
    fun bindDatagramSocket(socket: DatagramSocket) {}
    /** Whether the physical Wi-Fi network has dropped. */
    fun isWifiLost(): Boolean = isLost()
    /** Non-PII local hotspot / tethering LAN snapshot (`null` when no active private hotspot interface). */
    fun hotspotInfo(): EdgeHotspotInfo? = null
    /**
     * Hotspot-interface-bound socket factory that explicitly binds the hotspot's own local source IP with
     * `Proxy.NO_PROXY` and fails closed on bind error (NEVER falls back to default/cellular or `wifiNetwork`).
     */
    val hotspotSocketFactory: SocketFactory? get() = null
    /** Family-specific hotspot socket factory (`family == 4` for IPv4, `6` for IPv6 ULA); defaults to [hotspotSocketFactory]. */
    fun hotspotSocketFactoryForFamily(family: Int): SocketFactory? = hotspotSocketFactory
    /**
     * Create a `DatagramSocket` explicitly bound to the active hotspot local source IP for [family] (`4` or `6`).
     * Must fail closed with `EDGE_WIFI_UNAVAILABLE` if hotspot is lost or bind fails (NEVER falls back to default/cellular).
     */
    fun createHotspotDatagramSocket(family: Int = 4): DatagramSocket {
        throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "hotspot interface unavailable")
    }
    /** Whether the bound hotspot interface has dropped or drifted. */
    fun isHotspotLost(): Boolean = isLost() || hotspotInfo()?.available != true
    /** Non-PII system DNS server IPs from active network LinkProperties for `mobile.net.dns` fallback when no Wi-Fi DNS exists. */
    fun systemDnsServers(): List<String> = emptyList()
}

/**
 * Deferred credential provider: plaintext secret is revealed ONLY AFTER DNS, single-network binding, peer IP/port,
 * and TLS `tls_sha256` identity verification all succeed (§2.4).
 */
interface EdgeFieldCredentialProvider {
    data class RevealedSecret(
        val label: String,
        val secret: String,
        val account: String? = null,
        val version: String,
    )

    /** Whether at least one local on-site credential is enrolled so manifests advertise auth modes only when ready (#6742). */
    fun hasEnrolledCredentials(): Boolean = false

    /** Non-secret version lookup for approval snapshots (must NOT require unsealing plaintext if avoidable). */
    fun versionOf(credentialRef: String): String?

    /** Unseal plaintext ONLY when device is unlocked and version still matches [expectedVersion]. */
    fun revealAfterVerify(credentialRef: String, expectedVersion: String): RevealedSecret
}

object EdgeFieldTransport {
    data class NetDiagResult(
        val origin: String,
        val resolvedIps: List<String>,
        val connectedIp: String,
        val port: Int,
        val dnsMs: Long,
        val tcpMs: Long,
        val tlsMs: Long?,
        val tlsIdentity: String?,
    ) {
        fun toJson(): JsonObject = buildJsonObject {
            put("origin", JsonPrimitive(origin))
            put("resolvedIps", JsonArray(resolvedIps.map { JsonPrimitive(it) }))
            put("connectedIp", JsonPrimitive(connectedIp))
            put("port", JsonPrimitive(port))
            put("dnsMs", JsonPrimitive(dnsMs))
            put("tcpMs", JsonPrimitive(tcpMs))
            put("tlsMs", tlsMs?.let { JsonPrimitive(it) } ?: JsonNull)
            put("tlsIdentity", tlsIdentity?.let { JsonPrimitive(it) } ?: JsonNull)
        }
    }

    data class NetHttpResult(
        val status: Int,
        val headers: Map<String, String>,
        val body: String,
        val connectedIp: String,
        val tlsIdentity: String?,
        val redirectBlocked: Boolean,
        val redactedCount: Int,
    ) {
        fun toJson(): JsonObject = buildJsonObject {
            put("status", JsonPrimitive(status))
            put("headers", JsonObject(headers.mapValues { JsonPrimitive(it.value) }))
            put("body", JsonPrimitive(body))
            put("connectedIp", JsonPrimitive(connectedIp))
            put("tlsIdentity", tlsIdentity?.let { JsonPrimitive(it) } ?: JsonNull)
            put("redirectBlocked", JsonPrimitive(redirectBlocked))
            put("redactedCount", JsonPrimitive(redactedCount))
        }
    }

    data class TlsConfig(
        val sslSocketFactory: SSLSocketFactory,
        val trustManager: X509TrustManager,
        val verifyHostname: (String, javax.net.ssl.SSLSession) -> Boolean = { host, session ->
            HttpsURLConnection.getDefaultHostnameVerifier().verify(host, session)
        },
    )

    private val FORBIDDEN_CALLER_HEADERS = setOf(
        "authorization",
        "proxy-authorization",
        "cookie",
        "host",
        "content-length",
        "accept-encoding",
        "connection",
        "transfer-encoding",
    )

    /** Compute `tls_sha256:<lowercase-hex>` from a leaf X.509 certificate. */
    fun tlsIdentityOf(cert: X509Certificate): String =
        "tls_sha256:${EdgeCanonicalJson.sha256Hex(cert.encoded)}"

    /**
     * Create an unconnected socket that strictly bypasses JVM/system HTTP & SOCKS proxies (`Proxy.NO_PROXY`, #7589).
     * When [factory] is a custom/network-bound factory (e.g. `AndroidEdgeNetwork`'s `BoundAndroidNetwork`, which
     * constructs `Socket(Proxy.NO_PROXY)` + `network.bindSocket(it)`), delegates directly so network pinning is kept.
     */
    internal fun createDirectSocket(factory: SocketFactory): Socket =
        if (factory === SocketFactory.getDefault()) Socket(Proxy.NO_PROXY) else factory.createSocket()

    private fun createDirectConnectedSocket(
        factory: SocketFactory,
        address: InetAddress,
        port: Int,
        localAddress: InetAddress? = null,
        localPort: Int = 0,
    ): Socket {
        if (factory !== SocketFactory.getDefault()) {
            return if (localAddress != null) {
                factory.createSocket(address, port, localAddress, localPort)
            } else {
                factory.createSocket(address, port)
            }
        }
        val sock = Socket(Proxy.NO_PROXY)
        try {
            if (localAddress != null) {
                sock.bind(InetSocketAddress(localAddress, localPort))
            }
            sock.connect(InetSocketAddress(address, port))
            return sock
        } catch (e: Throwable) {
            runCatching { sock.close() }
            throw e
        }
    }

    internal enum class PrivateLanRoute {
        WIFI,
        HOTSPOT,
    }

    /** Collect all own interface IPs including Wi-Fi and hotspot local gateway IPs so self-connection is impossible (#8485, #8515). */
    internal fun collectAllLocalIps(
        binding: EdgeNetworkBinding,
        policyLocalIps: Set<String> = emptySet(),
        wifi: EdgeWifiInfo? = binding.wifiInfo(),
        hotspot: EdgeHotspotInfo? = binding.hotspotInfo(),
    ): Set<String> {
        val out = LinkedHashSet<String>(policyLocalIps.ifEmpty { binding.localInterfaceIps() })
        wifi?.ipv4?.let { EdgeSsrfGuard.normalizeIp(it)?.ip?.let(out::add) }
        wifi?.ipv6?.forEach { EdgeSsrfGuard.normalizeIp(it)?.ip?.let(out::add) }
        hotspot?.ipv4?.let { EdgeSsrfGuard.normalizeIp(it)?.ip?.let(out::add) }
        hotspot?.ipv6?.forEach { EdgeSsrfGuard.normalizeIp(it)?.ip?.let(out::add) }
        return out
    }

    internal fun isDirectedBroadcastOnAnyLan(
        ip: String,
        wifi: EdgeWifiInfo?,
        hotspot: EdgeHotspotInfo?,
    ): Boolean =
        EdgeSsrfGuard.isDirectedBroadcast(ip, wifi?.ipv4, wifi?.prefixLength) ||
            EdgeSsrfGuard.isDirectedBroadcast(ip, hotspot?.ipv4, hotspot?.prefixLength)

    internal fun hasValidPrivateWifi(wifi: EdgeWifiInfo?): Boolean {
        if (wifi == null || !wifi.available) return false
        val hasV4 = wifi.ipv4 != null &&
            wifi.prefixLength != null &&
            wifi.prefixLength in 1..30 &&
            EdgeSsrfGuard.isPrivateRfc1918OrUla(wifi.ipv4) &&
            !EdgeSsrfGuard.isFakeIp(wifi.ipv4)
        val hasV6 = wifi.ipv6.any { EdgeSsrfGuard.isPrivateRfc1918OrUla(it) }
        return hasV4 || hasV6
    }

    internal fun hasValidPrivateHotspot(hotspot: EdgeHotspotInfo?): Boolean {
        if (hotspot == null || !hotspot.available) return false
        val hasV4 = hotspot.ipv4 != null &&
            hotspot.prefixLength != null &&
            hotspot.prefixLength in 1..30 &&
            EdgeSsrfGuard.isPrivateRfc1918OrUla(hotspot.ipv4) &&
            !EdgeSsrfGuard.isFakeIp(hotspot.ipv4)
        val hasV6 = hotspot.ipv6.any { EdgeSsrfGuard.isPrivateRfc1918OrUla(it) }
        return hasV4 || hasV6
    }

    /**
     * Select the exact physical LAN route (`WIFI` vs `HOTSPOT`) for a private RFC-1918 / IPv6 ULA destination [norm].
     * - Matches target subnet against physical Wi-Fi and active hotspot FIRST (critical on dual STA+AP devices).
     * - Falls back to routed Wi-Fi ONLY if physical Wi-Fi is active and [allowWifiGatewayRoute] is true.
     * - NEVER silently falls back to default/cellular routing for private targets.
     */
    internal fun selectPrivateLanRoute(
        norm: EdgeSsrfGuard.NormalizedIp,
        binding: EdgeNetworkBinding,
        allowWifiGatewayRoute: Boolean = true,
    ): Pair<PrivateLanRoute, SocketFactory> {
        val wifi = binding.wifiInfo()?.takeIf { it.available && !binding.isWifiLost() }
        val hotspot = binding.hotspotInfo()?.takeIf { it.available && !binding.isHotspotLost() }

        if (wifi != null && EdgeSsrfGuard.isInActualPrivateSubnet(norm.ip, wifi.ipv4, wifi.prefixLength, wifi.ipv6)) {
            if (wifi.vpnLockdown) {
                throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown blocks physical Wi-Fi binding")
            }
            val wf = binding.wifiSocketFactory
                ?: throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "physical Wi-Fi socket factory unavailable")
            return PrivateLanRoute.WIFI to wf
        }

        if (hotspot != null && EdgeSsrfGuard.isInActualPrivateSubnet(norm.ip, hotspot.ipv4, hotspot.prefixLength, hotspot.ipv6)) {
            val hf = binding.hotspotSocketFactoryForFamily(norm.family)
                ?: throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "hotspot socket factory unavailable for IP family")
            return PrivateLanRoute.HOTSPOT to hf
        }

        if (allowWifiGatewayRoute && wifi != null) {
            if (wifi.vpnLockdown) {
                throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown blocks physical Wi-Fi binding")
            }
            val wf = binding.wifiSocketFactory
                ?: throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "physical Wi-Fi socket factory unavailable")
            return PrivateLanRoute.WIFI to wf
        }

        throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "active Wi-Fi or hotspot LAN required for private LAN destination")
    }

    /**
     * Resolve [hostname] for `mobile.net.diag` / `mobile.net.http`:
     * - Canonical IPv4/IPv6 literals bypass `binding.resolveAll` so pure-hotspot (`network == null`) literal IP
     *   requests work identically to `tcp`/`udp` (`#8535` ①), while rejecting IPv4-mapped IPv6 (`::ffff:...`).
     * - Preserves `binding.resolveAll` for DNS hostnames (and test-only `testAllowLoopbackHosts` mocks).
     */
    private fun resolveTargetAddresses(
        hostname: String,
        binding: EdgeNetworkBinding,
        policy: EdgeSsrfGuard.Policy,
    ): List<InetAddress> {
        if (!EdgeSsrfGuard.hasAmbiguousIpSpelling(hostname)) {
            val norm = EdgeSsrfGuard.normalizeIp(hostname)
            if (norm != null) {
                if (':' in hostname && norm.family != 6) {
                    throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "IPv4-mapped IPv6 literal is forbidden")
                }
                if (norm.ip !in policy.testAllowLoopbackHosts) {
                    return listOf(InetAddress.getByName(norm.ip))
                }
            }
        }
        return try {
            binding.resolveAll(hostname)
        } catch (e: CancellationException) {
            throw e
        } catch (e: EdgeException) {
            throw e
        } catch (e: Exception) {
            throw EdgeException(
                EdgeErrorCode.EDGE_INTERNAL_ERROR,
                "DNS lookup failed: ${e.javaClass.simpleName}",
                targetUnreachable = !binding.isLost(),
            )
        }
    }

    /**
     * Perform SSRF-guarded DNS, TCP, and TLS diagnostic (`mobile.net.diag`) strictly bound to [binding].
     * No connection reuse; missing TLS handshake on `http://` reports `tlsMs = null`, `tlsIdentity = null`.
     */
    fun executeNetDiag(
        targetOrigin: String,
        binding: EdgeNetworkBinding,
        policy: EdgeSsrfGuard.Policy,
        timeoutMs: Int,
        deadlineMs: Long,
        expectedTlsIdentity: String? = null,
        nowMs: () -> Long = System::currentTimeMillis,
        onStep: (EdgeProgressStep) -> Unit = {},
        customTls: TlsConfig? = null,
    ): NetDiagResult {
        ensureNetworkAlive(binding, deadlineMs, nowMs)
        val target = EdgeSsrfGuard.parseStructuredTarget(targetOrigin, "/", allowHttp = policy.allowHttp)
        val wifi = binding.wifiInfo()
        val hotspot = binding.hotspotInfo()
        val effectivePolicy = policy.copy(localInterfaceIps = collectAllLocalIps(binding, policy.localInterfaceIps, wifi, hotspot))

        val dnsStart = System.nanoTime()
        val rawAddresses = resolveTargetAddresses(target.hostname, binding, effectivePolicy)
        val dnsMs = elapsedMs(dnsStart)
        val validated = EdgeSsrfGuard.validateResolvedAddresses(target, rawAddresses, effectivePolicy)
        val pinnedAddr = validated.first()
        val pinnedNormObj = EdgeSsrfGuard.normalizeIp(pinnedAddr)
            ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "unable to normalize pinned IP")
        val pinnedNorm = pinnedNormObj.ip
        if (isDirectedBroadcastOnAnyLan(pinnedNorm, wifi, hotspot)) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "broadcast or network destination is forbidden")
        }
        onStep(EdgeProgressStep.DNS_RESOLVED)

        ensureNetworkAlive(binding, deadlineMs, nowMs)
        val remainingTcp = remainingTimeoutMs(timeoutMs, deadlineMs, nowMs)

        val tcpStart = System.nanoTime()
        val isPrivateDest = EdgeSsrfGuard.isPrivateRfc1918OrUla(pinnedNorm) &&
            pinnedNorm !in effectivePolicy.testAllowLoopbackHosts
        val chosenFactory = if (isPrivateDest) {
            selectPrivateLanRoute(pinnedNormObj, binding, allowWifiGatewayRoute = true).second
        } else {
            if (pinnedNorm !in effectivePolicy.testAllowLoopbackHosts && binding.isVpnLockdown()) {
                throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown blocks direct socket binding")
            }
            binding.socketFactory
        }
        val rawSocket = createDirectSocket(chosenFactory)
        var sslSocket: SSLSocket? = null
        val unregisterSocket = binding.registerCancelable {
            runCatching { sslSocket?.close() }
            runCatching { rawSocket.close() }
        }
        try {
            rawSocket.soTimeout = remainingTcp
            rawSocket.connect(InetSocketAddress(pinnedAddr, target.port), remainingTcp)
            val tcpMs = elapsedMs(tcpStart)
            verifyConnectedPeer(rawSocket, pinnedNorm, target.port, binding)
            onStep(EdgeProgressStep.TCP_CONNECTED)

            if (target.scheme != "https") {
                return NetDiagResult(
                    origin = target.origin,
                    resolvedIps = validated.mapNotNull { EdgeSsrfGuard.normalizeIp(it)?.ip }.distinct(),
                    connectedIp = pinnedNorm,
                    port = target.port,
                    dnsMs = dnsMs,
                    tcpMs = tcpMs,
                    tlsMs = null,
                    tlsIdentity = null,
                )
            }

            ensureNetworkAlive(binding, deadlineMs, nowMs)
            val remainingTls = remainingTimeoutMs(timeoutMs, deadlineMs, nowMs)
            val sslFactory = customTls?.sslSocketFactory ?: (SSLSocketFactory.getDefault() as SSLSocketFactory)
            val tlsStart = System.nanoTime()
            sslSocket = (sslFactory.createSocket(rawSocket, target.hostname, target.port, true) as SSLSocket).apply {
                soTimeout = remainingTls
                if (EdgeSsrfGuard.normalizeIp(target.hostname) == null) {
                    val params = sslParameters
                    params.serverNames = listOf(SNIHostName(target.hostname))
                    sslParameters = params
                }
            }
            sslSocket.startHandshake()
            val session = sslSocket.session
            val verifyHost = customTls?.verifyHostname ?: { h, s -> HttpsURLConnection.getDefaultHostnameVerifier().verify(h, s) }
            if (!verifyHost(target.hostname, session)) {
                throw EdgeException(EdgeErrorCode.EDGE_DENIED, "TLS hostname verification failed")
            }
            val leaf = session.peerCertificates.firstOrNull() as? X509Certificate
                ?: throw EdgeException(EdgeErrorCode.EDGE_DENIED, "missing TLS peer certificate")
            val tlsIdentity = tlsIdentityOf(leaf)
            if (!expectedTlsIdentity.isNullOrBlank() && !EdgeCanonicalJson.digestEquals(tlsIdentity, expectedTlsIdentity)) {
                throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "TLS certificate identity mismatch")
            }
            val tlsMs = elapsedMs(tlsStart)
            onStep(EdgeProgressStep.TLS_VERIFIED)

            return NetDiagResult(
                origin = target.origin,
                resolvedIps = validated.mapNotNull { EdgeSsrfGuard.normalizeIp(it)?.ip }.distinct(),
                connectedIp = pinnedNorm,
                port = target.port,
                dnsMs = dnsMs,
                tcpMs = tcpMs,
                tlsMs = tlsMs,
                tlsIdentity = tlsIdentity,
            )
        } catch (e: CancellationException) {
            throw e
        } catch (e: EdgeException) {
            throw e
        } catch (e: Exception) {
            throw EdgeException(
                EdgeErrorCode.EDGE_INTERNAL_ERROR,
                "net.diag failed: ${e.javaClass.simpleName}",
                targetUnreachable = !binding.isLost(),
            )
        } finally {
            unregisterSocket()
            runCatching { sslSocket?.close() }
            runCatching { rawSocket.close() }
        }
    }

    /**
     * Perform one SSRF-guarded, single-network-bound, no-redirect, no-retry, no-proxy HTTP(S) request (`mobile.net.http`).
     *
     * Deferred credential unseal happens strictly inside OkHttp's network interceptor AFTER DNS validation, peer IP/port
     * verification, and TLS `tls_sha256` identity verification succeed. Response is projected and redacted locally
     * BEFORE returning; any redaction/size/encoding failure fails closed with [EdgeErrorCode.EDGE_WITHHELD].
     */
    fun executeNetHttp(
        targetOrigin: String,
        method: String,
        relativePath: String,
        headers: Map<String, String>,
        body: String?,
        binding: EdgeNetworkBinding,
        policy: EdgeSsrfGuard.Policy,
        expectedTlsIdentity: String?,
        credentialRef: String,
        expectedCredentialVersion: String,
        authScheme: String?,
        credentialProvider: EdgeFieldCredentialProvider?,
        maxRequestBytes: Int,
        maxResponseBytes: Int,
        timeoutMs: Int,
        deadlineMs: Long,
        nowMs: () -> Long = System::currentTimeMillis,
        onStep: (EdgeProgressStep) -> Unit = {},
        verifyBeforeSend: () -> Unit = {},
        customTls: TlsConfig? = null,
    ): NetHttpResult {
        ensureNetworkAlive(binding, deadlineMs, nowMs)
        val upperMethod = method.trim().uppercase()
        if (upperMethod !in setOf("GET", "HEAD", "POST", "PUT", "PATCH", "DELETE")) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "unsupported HTTP method")
        }
        val allowHttp = policy.allowHttp && credentialRef == "none"
        val target = EdgeSsrfGuard.parseStructuredTarget(targetOrigin, relativePath, allowHttp = allowHttp)
        if (credentialRef != "none" && target.scheme != "https") {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "credentials require https origin")
        }
        if (credentialRef != "none" && expectedTlsIdentity.isNullOrBlank()) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "credentials require tls_sha256 target identity pinning")
        }
        val bodyBytes = body?.toByteArray(Charsets.UTF_8)
        if (bodyBytes != null && bodyBytes.size > maxRequestBytes) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "request body exceeds limit")
        }

        val wifi = binding.wifiInfo()
        val hotspot = binding.hotspotInfo()
        val effectivePolicy = policy.copy(localInterfaceIps = collectAllLocalIps(binding, policy.localInterfaceIps, wifi, hotspot))
        val rawAddresses = resolveTargetAddresses(target.hostname, binding, effectivePolicy)
        val validated = EdgeSsrfGuard.validateResolvedAddresses(target, rawAddresses, effectivePolicy)
        val pinnedAddr = validated.first()
        val pinnedNormObj = EdgeSsrfGuard.normalizeIp(pinnedAddr)
            ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "unable to normalize pinned IP")
        val pinnedNorm = pinnedNormObj.ip
        if (isDirectedBroadcastOnAnyLan(pinnedNorm, wifi, hotspot)) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "broadcast or network destination is forbidden")
        }
        onStep(EdgeProgressStep.DNS_RESOLVED)

        val remaining = remainingTimeoutMs(timeoutMs, deadlineMs, nowMs)
        var verifiedTlsIdentity: String? = null
        val injectedSecrets = ArrayList<EdgeRedactor.InjectedSecret>()
        var requestSent = false
        var responseSeen = false
        // One-shot send gate: OkHttp's RetryAndFollowUpInterceptor can retry 503 + Retry-After: 0 even with
        // retryOnConnectionFailure(false); strictly reject any second network attempt or credential reveal (#6701).
        val sentOnce = AtomicBoolean(false)
        var originalRetryAfter: String? = null
        var activeCall: okhttp3.Call? = null

        val pinnedDns = Dns { host ->
            if (!host.equals(target.hostname, ignoreCase = true)) {
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "unexpected DNS host re-resolution")
            }
            listOf(pinnedAddr)
        }

        val isPrivateDest = EdgeSsrfGuard.isPrivateRfc1918OrUla(pinnedNorm) &&
            pinnedNorm !in effectivePolicy.testAllowLoopbackHosts
        val chosenSocketFactory = if (isPrivateDest) {
            selectPrivateLanRoute(pinnedNormObj, binding, allowWifiGatewayRoute = true).second
        } else {
            if (pinnedNorm !in effectivePolicy.testAllowLoopbackHosts && binding.isVpnLockdown()) {
                throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown blocks direct socket binding")
            }
            binding.socketFactory
        }
        val guardedSocketFactory = object : SocketFactory() {
            private fun checkAlive() {
                if (binding.isLost()) throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "bound network lost")
            }
            override fun createSocket(): Socket {
                checkAlive()
                return createDirectSocket(chosenSocketFactory)
            }
            override fun createSocket(host: String?, port: Int): Socket {
                checkAlive()
                return createDirectConnectedSocket(chosenSocketFactory, pinnedAddr, port)
            }
            override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket {
                checkAlive()
                return createDirectConnectedSocket(chosenSocketFactory, pinnedAddr, port, localHost, localPort)
            }
            override fun createSocket(host: InetAddress?, port: Int): Socket {
                checkAlive()
                return createDirectConnectedSocket(chosenSocketFactory, pinnedAddr, port)
            }
            override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket {
                checkAlive()
                return createDirectConnectedSocket(chosenSocketFactory, pinnedAddr, port, localAddress, localPort)
            }
        }

        // NetworkInterceptor runs AFTER TCP + TLS handshake and BEFORE writing HTTP headers/body to the wire.
        val postVerifyInterceptor = Interceptor { chain ->
            if (!sentOnce.compareAndSet(false, true)) {
                throw EdgeException(
                    EdgeErrorCode.EDGE_CONFLICT,
                    "duplicate HTTP follow-up blocked",
                    responseReceived = responseSeen,
                    requestSent = requestSent,
                )
            }
            ensureNetworkAlive(binding, deadlineMs, nowMs)
            verifyBeforeSend()
            val conn = chain.connection()
                ?: throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "missing connection")
            verifyConnectedPeer(conn.socket(), pinnedNorm, target.port, binding)
            onStep(EdgeProgressStep.TCP_CONNECTED)

            if (target.scheme == "https") {
                val handshake = conn.handshake()
                    ?: throw EdgeException(EdgeErrorCode.EDGE_DENIED, "missing TLS handshake")
                val leaf = handshake.peerCertificates.firstOrNull() as? X509Certificate
                    ?: throw EdgeException(EdgeErrorCode.EDGE_DENIED, "missing TLS peer certificate")
                val tlsId = tlsIdentityOf(leaf)
                if (!expectedTlsIdentity.isNullOrBlank() && !EdgeCanonicalJson.digestEquals(tlsId, expectedTlsIdentity)) {
                    throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "TLS certificate identity mismatch")
                }
                verifiedTlsIdentity = tlsId
                onStep(EdgeProgressStep.TLS_VERIFIED)
            }

            val reqBuilder = chain.request().newBuilder()
                .header("Accept-Encoding", "identity")
                .removeHeader("Authorization")
                .removeHeader("Proxy-Authorization")
                .removeHeader("Cookie")

            if (credentialRef != "none") {
                val provider = credentialProvider
                    ?: throw EdgeException(EdgeErrorCode.EDGE_DENIED, "credential provider unavailable")
                val revealed = provider.revealAfterVerify(credentialRef, expectedCredentialVersion)
                if (revealed.version != expectedCredentialVersion) {
                    throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "credential version mismatch after reveal")
                }
                val authValue = when {
                    authScheme.equals("basic", ignoreCase = true) || (!revealed.account.isNullOrEmpty() && !authScheme.equals("bearer", ignoreCase = true)) -> {
                        val user = revealed.account.orEmpty()
                        val b64 = Base64.getEncoder().encodeToString("$user:${revealed.secret}".toByteArray(Charsets.UTF_8))
                        "Basic $b64"
                    }
                    else -> "Bearer ${revealed.secret}"
                }
                injectedSecrets.add(EdgeRedactor.InjectedSecret(label = revealed.label, value = revealed.secret, account = revealed.account))
                reqBuilder.header("Authorization", authValue)
            }

            // Re-verify bound network liveness, absolute deadline, and coordinator preconditions AFTER credential
            // reveal and IMMEDIATELY BEFORE writing any application bytes to the wire (#6703).
            try {
                ensureNetworkAlive(binding, deadlineMs, nowMs)
                verifyBeforeSend()
            } catch (e: EdgeException) {
                activeCall?.cancel()
                throw e
            }

            requestSent = true
            onStep(EdgeProgressStep.REQUEST_SENT)
            val response = chain.proceed(reqBuilder.build())
            // Strip `Retry-After` on 503/408 responses so OkHttp's RetryAndFollowUpInterceptor never issues a follow-up
            // retry while preserving the exact first response status & body (#6701).
            if (response.code == 503 || response.code == 408) {
                originalRetryAfter = response.header("Retry-After")
                if (originalRetryAfter != null) {
                    return@Interceptor response.newBuilder().removeHeader("Retry-After").build()
                }
            }
            response
        }

        val clientBuilder = OkHttpClient.Builder()
            .dns(pinnedDns)
            .socketFactory(guardedSocketFactory)
            .proxy(Proxy.NO_PROXY)
            .cookieJar(CookieJar.NO_COOKIES)
            .cache(null)
            .connectionPool(ConnectionPool(0, 1, TimeUnit.MILLISECONDS))
            .followRedirects(false)
            .followSslRedirects(false)
            .retryOnConnectionFailure(false)
            .connectTimeout(remaining.toLong(), TimeUnit.MILLISECONDS)
            .readTimeout(remaining.toLong(), TimeUnit.MILLISECONDS)
            .writeTimeout(remaining.toLong(), TimeUnit.MILLISECONDS)
            .callTimeout(remaining.toLong(), TimeUnit.MILLISECONDS)
            .addNetworkInterceptor(postVerifyInterceptor)
            .eventListener(object : EventListener() {})

        if (customTls != null) {
            clientBuilder.sslSocketFactory(customTls.sslSocketFactory, customTls.trustManager)
            clientBuilder.hostnameVerifier { h, s -> customTls.verifyHostname(h, s) }
        }

        val client = clientBuilder.build()
        val reqHeaders = Headers.Builder().apply {
            for ((k, v) in headers) {
                val lk = k.trim().lowercase()
                if (lk.isEmpty() || lk in FORBIDDEN_CALLER_HEADERS) continue
                if (k.any { it == '\r' || it == '\n' } || v.any { it == '\r' || it == '\n' }) {
                    throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "invalid header characters")
                }
                add(k.trim(), v)
            }
            set("Accept-Encoding", "identity")
        }.build()

        val reqBody = when {
            upperMethod == "GET" || upperMethod == "HEAD" -> null
            bodyBytes != null -> bodyBytes.toRequestBody(reqHeaders["Content-Type"]?.toMediaTypeOrNull())
            else -> ByteArray(0).toRequestBody(null)
        }

        val request = Request.Builder()
            .url("${target.origin}${target.relativePath}")
            .headers(reqHeaders)
            .method(upperMethod, reqBody)
            .build()

        val call = client.newCall(request)
        activeCall = call
        val unregisterCall = binding.registerCancelable { runCatching { call.cancel() } }
        try {
            call.execute().use { response ->
                responseSeen = true
                onStep(EdgeProgressStep.RESPONSE_RECEIVED)
                if (response.code in 300..399 && !response.header("Location").isNullOrBlank()) {
                    throw EdgeException(EdgeErrorCode.EDGE_REDIRECT_BLOCKED, "automatic redirects are disabled", responseReceived = true, requestSent = requestSent)
                }

                // Read bounded response bytes; oversize fails closed (`edge_withheld`) preserving `responseReceived = true`.
                val rawBytes = readBoundedBytes(response.body.byteStream(), maxResponseBytes, binding, deadlineMs, nowMs)
                    ?: throw EdgeException(EdgeErrorCode.EDGE_WITHHELD, "response exceeded maxResponseBytes", responseReceived = true, requestSent = requestSent)

                onStep(EdgeProgressStep.REDACTING)
                val redactor = EdgeRedactor(secrets = injectedSecrets, maxBytes = maxResponseBytes)
                val bodyOut = if ((upperMethod == "HEAD" || response.code == 204 || response.code == 304) && rawBytes.isEmpty()) {
                    EdgeRedactor.Outcome.Ok("", 0)
                } else {
                    redactor.redactHttpBody(
                        bytes = rawBytes,
                        contentType = response.header("Content-Type"),
                        contentEncoding = response.header("Content-Encoding"),
                    )
                }
                if (bodyOut !is EdgeRedactor.Outcome.Ok) {
                    throw EdgeException(EdgeErrorCode.EDGE_WITHHELD, "response body withheld by redactor", responseReceived = true, requestSent = requestSent)
                }

                // Project & redact BOTH response header names AND values (drop header if name matches secret; U3 / daemon redact.ts:278).
                var redactedCount = bodyOut.redactedCount
                val safeHeaders = LinkedHashMap<String, String>()
                for (name in response.headers.names()) {
                    val lower = name.lowercase()
                    if (lower == "set-cookie" || lower == "authorization" || lower == "www-authenticate") continue
                    val nameCheck = redactor.redactText(name)
                    if (nameCheck !is EdgeRedactor.Outcome.Ok || nameCheck.redactedCount > 0) {
                        redactedCount++
                        continue
                    }
                    val joined = response.headers.values(name).joinToString(", ")
                    val rh = redactor.redactText(joined)
                    if (rh !is EdgeRedactor.Outcome.Ok) {
                        throw EdgeException(EdgeErrorCode.EDGE_WITHHELD, "response header withheld by redactor", responseReceived = true, requestSent = requestSent)
                    }
                    redactedCount += rh.redactedCount
                    safeHeaders[lower] = rh.value
                }
                originalRetryAfter?.let { ra ->
                    val rh = redactor.redactText(ra)
                    if (rh !is EdgeRedactor.Outcome.Ok) {
                        throw EdgeException(
                            EdgeErrorCode.EDGE_WITHHELD,
                            "response header withheld by redactor",
                            responseReceived = true,
                            requestSent = requestSent,
                        )
                    }
                    redactedCount += rh.redactedCount
                    safeHeaders["retry-after"] = rh.value
                }

                return NetHttpResult(
                    status = response.code,
                    headers = safeHeaders,
                    body = bodyOut.value,
                    connectedIp = pinnedNorm,
                    tlsIdentity = verifiedTlsIdentity,
                    redirectBlocked = false,
                    redactedCount = redactedCount,
                )
            }
        } catch (e: EdgeException) {
            throw e
        } catch (e: IOException) {
            // Unwrap EdgeException thrown inside NetworkInterceptor or SocketFactory.
            (e.cause as? EdgeException)?.let { throw it }
            throw EdgeException(
                EdgeErrorCode.EDGE_INTERNAL_ERROR,
                "HTTP transport failed: ${e.javaClass.simpleName}",
                responseReceived = responseSeen,
                requestSent = requestSent,
                targetUnreachable = !responseSeen && !binding.isLost(),
            )
        } finally {
            unregisterCall()
            client.connectionPool.evictAll()
            client.dispatcher.executorService.shutdown()
        }
    }

    private fun readBoundedBytes(
        stream: java.io.InputStream?,
        maxBytes: Int,
        binding: EdgeNetworkBinding,
        deadlineMs: Long,
        nowMs: () -> Long,
    ): ByteArray? {
        if (stream == null) return ByteArray(0)
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        while (true) {
            if (binding.isLost()) throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "bound network lost during body read", responseReceived = true)
            if (nowMs() >= deadlineMs) throw EdgeException(EdgeErrorCode.EDGE_EXPIRED, "deadline exceeded during body read", responseReceived = true)
            val n = stream.read(buf)
            if (n < 0) break
            if (out.size() + n > maxBytes) return null
            out.write(buf, 0, n)
        }
        return out.toByteArray()
    }

    private fun ensureNetworkAlive(binding: EdgeNetworkBinding, deadlineMs: Long, nowMs: () -> Long) {
        if (binding.isLost()) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "bound network lost")
        }
        if (nowMs() >= deadlineMs) {
            throw EdgeException(EdgeErrorCode.EDGE_EXPIRED, "execution deadline exceeded")
        }
    }

    private fun remainingTimeoutMs(timeoutMs: Int, deadlineMs: Long, nowMs: () -> Long): Int {
        val left = deadlineMs - nowMs()
        if (left <= 0L) throw EdgeException(EdgeErrorCode.EDGE_EXPIRED, "execution deadline exceeded")
        return minOf(timeoutMs.toLong(), left).coerceAtLeast(1L).toInt()
    }

    private fun verifyConnectedPeer(socket: Socket, expectedIp: String, expectedPort: Int, binding: EdgeNetworkBinding) {
        if (binding.isLost()) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "bound network lost after connect")
        }
        val actualIp = socket.inetAddress?.let { EdgeSsrfGuard.normalizeIp(it)?.ip }
        val actualPort = socket.port
        if (actualIp != expectedIp || actualPort != expectedPort) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "connected peer IP/port mismatch")
        }
    }

    private fun elapsedMs(startNano: Long): Long =
        ((System.nanoTime() - startNano) / 1_000_000L).coerceAtLeast(0L)
}

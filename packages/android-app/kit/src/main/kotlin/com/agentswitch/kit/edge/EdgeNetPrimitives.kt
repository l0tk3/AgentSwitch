package com.agentswitch.kit.edge

import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.EOFException
import java.io.IOException
import java.net.ConnectException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NoRouteToHostException
import java.net.PortUnreachableException
import java.net.Socket
import java.net.SocketTimeoutException
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import javax.net.SocketFactory
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.intOrNull

/**
 * Edge v1a composable L4/DNS network primitives (`Edge-v1a-Contract-7846.md` §2.2–§2.5):
 * - `mobile.net.tcp_batch`
 * - `mobile.net.tcp`
 * - `mobile.net.dns`
 * - `mobile.net.udp`
 *
 * Security & lifecycle invariants:
 * - Strictly `authModes = ["none"]` only (caller must never pass credentials).
 * - Private LAN destinations MUST bind physical `TRANSPORT_WIFI` interface (fail `edge_wifi_unavailable` / `edge_vpn_lockdown`).
 * - Every open `Socket`/`SSLSocket`/`DatagramSocket` is tracked and closed unconditionally on completion, error,
 *   budget expiry, network loss, or coroutine cancellation (0 leaked FDs).
 */
object EdgeNetPrimitives {
    private val ALLOWED_TCP_BATCH_KEYS = setOf("targets", "timeoutMs", "concurrency", "grabBannerBytes", "probeTls")
    private val ALLOWED_TCP_BATCH_TARGET_KEYS = setOf("ip", "port")
    private val ALLOWED_TCP_KEYS = setOf("tls", "sni", "expectedTlsIdentity", "connectTimeoutMs", "exchanges")
    private val ALLOWED_TCP_EXCHANGE_KEYS = setOf("sendBase64", "readMaxBytes", "readTimeoutMs", "delimiterBase64", "idleMs")
    private val ALLOWED_DNS_KEYS = setOf("name", "recordTypes", "server", "transport", "timeoutMs")
    private val ALLOWED_UDP_KEYS = setOf("payloadBase64", "readTimeoutMs", "maxResponseBytes")

    private const val TCP_BATCH_MAX_TARGETS = 256
    const val TCP_BATCH_MAX_PUBLIC_TARGETS = 32
    private const val TCP_BATCH_MAX_CONCURRENCY = 32
    private const val TCP_BATCH_DEFAULT_CONCURRENCY = 24
    private const val TCP_BATCH_MAX_BUDGET_MS = 20_000L
    private const val TCP_MAX_BUDGET_MS = 15_000L
    private const val TCP_MAX_TOTAL_BYTES = 65_536
    private const val DNS_MAX_BUDGET_MS = 10_000L
    private const val DNS_MAX_TCP_RESPONSE_BYTES = 32_768
    private const val UDP_MAX_BUDGET_MS = 10_000L
    private const val UDP_MAX_PAYLOAD_BYTES = 1_400

    private data class BatchTargetInput(val ip: String, val port: Int)
    private enum class BatchTargetRoute {
        WIFI,
        HOTSPOT,
        PUBLIC,
        TEST_LOOPBACK,
        BLOCKED,
    }
    private data class ClassifiedBatchTarget(
        val input: BatchTargetInput,
        val norm: EdgeSsrfGuard.NormalizedIp?,
        val route: BatchTargetRoute,
    )
    private data class TcpExchangeInput(
        val sendBytes: ByteArray,
        val readMaxBytes: Int,
        val readTimeoutMs: Int,
        val delimiterBytes: ByteArray?,
        val idleMs: Int,
    )

    // Read-only leaf-certificate-inspecting SSLSocketFactory used ONLY for TLS SHA-256 fingerprint inspection
    // (`tcp_batch.probeTls` and `tcp` with explicit `expectedTlsIdentity` pinning). Never sends credentials.
    private val inspectOnlySslFactory: SSLSocketFactory by lazy {
        val tm = object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {}
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {}
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        SSLContext.getInstance("TLS").apply {
            init(null, arrayOf<TrustManager>(tm), SecureRandom())
        }.socketFactory
    }

    // =========================================================================
    // 1. `mobile.net.tcp_batch` (§2.2)
    // =========================================================================

    suspend fun executeTcpBatch(
        params: JsonObject,
        binding: EdgeNetworkBinding,
        policy: EdgeSsrfGuard.Policy,
        deadlineMs: Long,
        nowMs: () -> Long = System::currentTimeMillis,
        ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
        customTls: EdgeFieldTransport.TlsConfig? = null,
        allowPublicTargets: Boolean = false,
        publicEgressAuthorized: () -> Boolean = { allowPublicTargets },
        registerPublicEgressCancelable: ((() -> Unit) -> () -> Unit)? = null,
    ): JsonObject {
        rejectUnknownKeys(params, ALLOWED_TCP_BATCH_KEYS, "mobile.net.tcp_batch")
        val rawTargets = params["targets"] as? JsonArray
            ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "targets array is required")
        if (rawTargets.isEmpty() || rawTargets.size > TCP_BATCH_MAX_TARGETS) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "targets must contain 1..$TCP_BATCH_MAX_TARGETS items")
        }
        val targets = rawTargets.map { el ->
            val obj = el as? JsonObject
                ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "target entry must be an object")
            rejectUnknownKeys(obj, ALLOWED_TCP_BATCH_TARGET_KEYS, "mobile.net.tcp_batch.targets[]")
            val ip = requireString(obj, "ip", 3, 64)
            val port = requireInt(obj, "port", 1, 65535)
            BatchTargetInput(ip, port)
        }
        val timeoutMs = optionalInt(params, "timeoutMs", 150, 2000) ?: 800
        val requestedConc = optionalInt(params, "concurrency", 1, TCP_BATCH_MAX_CONCURRENCY) ?: TCP_BATCH_DEFAULT_CONCURRENCY
        val concurrency = minOf(requestedConc, TCP_BATCH_MAX_CONCURRENCY).coerceAtLeast(1)
        val grabBannerBytes = optionalInt(params, "grabBannerBytes", 0, 512) ?: 0
        val probeTls = optionalBool(params, "probeTls") ?: false

        ensureAlive(binding, deadlineMs, nowMs)
        val wifi = binding.wifiInfo()?.takeIf { it.available && !binding.isWifiLost() }
        val hotspot = binding.hotspotInfo()?.takeIf { it.available && !binding.isHotspotLost() }
        val testLoopbackMode = policy.testAllowLoopbackHosts.isNotEmpty()

        val wifiHasPrivate = wifi != null && EdgeFieldTransport.hasValidPrivateWifi(wifi) && binding.wifiSocketFactory != null
        val hotspotHasPrivate = hotspot != null && EdgeFieldTransport.hasValidPrivateHotspot(hotspot) && binding.hotspotSocketFactory != null
        val hasAnyLan = (wifiHasPrivate && !wifi.vpnLockdown) || hotspotHasPrivate

        val localIps = EdgeFieldTransport.collectAllLocalIps(binding, policy.localInterfaceIps, wifi, hotspot)

        val effectiveAllowPublic = allowPublicTargets && publicEgressAuthorized()
        var publicTargetCount = 0
        var wifiLockdownNeeded = false
        val classifiedTargets = targets.map { target ->
            classifyBatchTarget(
                target = target,
                wifi = wifi,
                hotspot = hotspot,
                binding = binding,
                localIps = localIps,
                policy = policy,
                allowPublicTargets = effectiveAllowPublic,
                onPublicSeen = { publicTargetCount += 1 },
                onWifiVpnLockdown = { wifiLockdownNeeded = true },
            )
        }

        val anyNonHotspotRoute = classifiedTargets.any {
            it.route == BatchTargetRoute.WIFI || it.route == BatchTargetRoute.PUBLIC
        }
        val anyPublicRoute = classifiedTargets.any { it.route == BatchTargetRoute.PUBLIC }
        val anyLanOrTestRoute = classifiedTargets.any {
            it.route == BatchTargetRoute.WIFI ||
                it.route == BatchTargetRoute.HOTSPOT ||
                it.route == BatchTargetRoute.TEST_LOOPBACK
        }

        if (!testLoopbackMode) {
            if (wifiLockdownNeeded ||
                (binding.isVpnLockdown() && (anyNonHotspotRoute || !hotspotHasPrivate)) ||
                (wifi != null && wifi.vpnLockdown && !hotspotHasPrivate && !effectiveAllowPublic)
            ) {
                throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown blocks non-hotspot socket binding")
            }
            if (effectiveAllowPublic && publicTargetCount > TCP_BATCH_MAX_PUBLIC_TARGETS) {
                throw EdgeException(
                    EdgeErrorCode.EDGE_BAD_REQUEST,
                    "public targets in mobile.net.tcp_batch cannot exceed $TCP_BATCH_MAX_PUBLIC_TARGETS",
                )
            }
            if (!hasAnyLan) {
                if (!effectiveAllowPublic || publicTargetCount == 0) {
                    throw EdgeException(
                        EdgeErrorCode.EDGE_WIFI_UNAVAILABLE,
                        "active Wi-Fi or hotspot LAN required for mobile.net.tcp_batch",
                    )
                }
            }
        }

        val wifiCidr = when {
            wifiHasPrivate -> resolveLanCidr(wifi.ipv4, wifi.prefixLength, wifi.cidr, wifi.ipv6)
            hotspotHasPrivate -> resolveLanCidr(hotspot.ipv4, hotspot.prefixLength, hotspot.cidr, hotspot.ipv6)
            testLoopbackMode -> wifi?.cidr ?: hotspot?.cidr ?: "127.0.0.0/24"
            else -> "public"
        }

        val startMs = nowMs()
        val budgetDeadlineMs = minOf(deadlineMs, startMs + TCP_BATCH_MAX_BUDGET_MS)
        val activeSockets = ConcurrentHashMap.newKeySet<Closeable>()
        val activePublicSockets = ConcurrentHashMap.newKeySet<Closeable>()
        val fatalError = AtomicReference<EdgeException?>(null)
        val budgetHit = AtomicBoolean(false)
        val publicRevoked = AtomicBoolean(false)

        fun closeAllSockets() {
            val snapshot = activeSockets.toList()
            for (s in snapshot) {
                runCatching { s.close() }
                activeSockets.remove(s)
                activePublicSockets.remove(s)
            }
        }

        fun closePublicSocketsOnly() {
            publicRevoked.set(true)
            val snapshot = activePublicSockets.toList()
            for (s in snapshot) {
                runCatching { s.close() }
                activePublicSockets.remove(s)
                activeSockets.remove(s)
            }
        }

        val unregisterNet = binding.registerCancelable { closeAllSockets() }
        val unregisterPublicEgress = if (anyPublicRoute && registerPublicEgressCancelable != null) {
            registerPublicEgressCancelable { closePublicSocketsOnly() }
        } else {
            {}
        }

        val resultsByIndex = arrayOfNulls<JsonObject>(targets.size)
        val semaphore = Semaphore(concurrency)
        val redactor = EdgeRedactor()

        try {
            withCancellableClose(onClose = ::closeAllSockets) {
                coroutineScope {
                    val budgetWatchdog = launch(ioDispatcher) {
                        val waitMs = (budgetDeadlineMs - nowMs()).coerceAtLeast(1L)
                        delay(waitMs)
                        budgetHit.set(true)
                        closeAllSockets()
                    }
                    try {
                        val jobs = classifiedTargets.mapIndexed { idx, item ->
                            async(ioDispatcher) {
                                val target = item.input
                                val norm = item.norm
                                val route = item.route
                                // 1) Pure local ACL check BEFORE semaphore/dialing (ZERO DNS lookups!).
                                if (route == BatchTargetRoute.BLOCKED || norm == null) {
                                    resultsByIndex[idx] = buildJsonObject {
                                        put("ip", JsonPrimitive(target.ip))
                                        put("port", JsonPrimitive(target.port))
                                        put("status", JsonPrimitive("blocked"))
                                    }
                                    return@async
                                }

                                semaphore.withPermit {
                                    if (fatalError.get() != null || budgetHit.get()) return@withPermit
                                    val remaining = budgetDeadlineMs - nowMs()
                                    if (remaining <= 0L) {
                                        budgetHit.set(true)
                                        return@withPermit
                                    }
                                    if (binding.isLost() ||
                                        (route == BatchTargetRoute.WIFI && binding.isWifiLost()) ||
                                        (route == BatchTargetRoute.HOTSPOT && binding.isHotspotLost())
                                    ) {
                                        fatalError.compareAndSet(null, EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost"))
                                        closeAllSockets()
                                        return@withPermit
                                    }
                                    if (route == BatchTargetRoute.PUBLIC && (publicRevoked.get() || !publicEgressAuthorized())) {
                                        publicRevoked.set(true)
                                        resultsByIndex[idx] = buildJsonObject {
                                            put("ip", JsonPrimitive(norm.ip))
                                            put("port", JsonPrimitive(target.port))
                                            put("status", JsonPrimitive("blocked"))
                                        }
                                        return@withPermit
                                    }
                                    if (route != BatchTargetRoute.HOTSPOT && route != BatchTargetRoute.TEST_LOOPBACK && binding.isVpnLockdown()) {
                                        fatalError.compareAndSet(
                                            null,
                                            EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown blocks non-hotspot socket binding"),
                                        )
                                        closeAllSockets()
                                        return@withPermit
                                    }

                                    val targetFactory = when (route) {
                                        BatchTargetRoute.WIFI -> binding.wifiSocketFactory
                                            ?: run {
                                                fatalError.compareAndSet(
                                                    null,
                                                    EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "physical Wi-Fi socket factory unavailable"),
                                                )
                                                closeAllSockets()
                                                return@withPermit
                                            }
                                        BatchTargetRoute.HOTSPOT -> binding.hotspotSocketFactoryForFamily(norm.family)
                                            ?: run {
                                                fatalError.compareAndSet(
                                                    null,
                                                    EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "hotspot socket factory unavailable"),
                                                )
                                                closeAllSockets()
                                                return@withPermit
                                            }
                                        BatchTargetRoute.PUBLIC -> binding.socketFactory
                                        BatchTargetRoute.TEST_LOOPBACK ->
                                            binding.wifiSocketFactory ?: binding.hotspotSocketFactory ?: binding.socketFactory
                                        BatchTargetRoute.BLOCKED -> return@withPermit
                                    }

                                    val addr = InetAddress.getByName(norm.ip)
                                    val dialTimeout = minOf(timeoutMs.toLong(), remaining).coerceAtLeast(1L).toInt()
                                    val dialStart = System.nanoTime()
                                    var rawSocket: Socket? = null
                                    var sslSocket: SSLSocket? = null
                                    try {
                                        // Re-check public egress epoch immediately before creating/dialing a public socket (#8536 ①).
                                        if (route == BatchTargetRoute.PUBLIC && (publicRevoked.get() || !publicEgressAuthorized())) {
                                            publicRevoked.set(true)
                                            resultsByIndex[idx] = buildJsonObject {
                                                put("ip", JsonPrimitive(norm.ip))
                                                put("port", JsonPrimitive(target.port))
                                                put("status", JsonPrimitive("blocked"))
                                            }
                                            return@withPermit
                                        }
                                        rawSocket = createBoundSocket(targetFactory)
                                        activeSockets.add(rawSocket)
                                        if (route == BatchTargetRoute.PUBLIC) activePublicSockets.add(rawSocket)
                                        if (route == BatchTargetRoute.PUBLIC && (publicRevoked.get() || !publicEgressAuthorized())) {
                                            publicRevoked.set(true)
                                            resultsByIndex[idx] = buildJsonObject {
                                                put("ip", JsonPrimitive(norm.ip))
                                                put("port", JsonPrimitive(target.port))
                                                put("status", JsonPrimitive("blocked"))
                                            }
                                            return@withPermit
                                        }
                                        rawSocket.soTimeout = dialTimeout
                                        rawSocket.connect(InetSocketAddress(addr, target.port), dialTimeout)
                                        val rttMs = elapsedMs(dialStart)
                                        // Re-verify public egress epoch AFTER connect callback before banner/TLS/reporting open (#8536 ①).
                                        if (route == BatchTargetRoute.PUBLIC && (publicRevoked.get() || !publicEgressAuthorized())) {
                                            publicRevoked.set(true)
                                            resultsByIndex[idx] = buildJsonObject {
                                                put("ip", JsonPrimitive(norm.ip))
                                                put("port", JsonPrimitive(target.port))
                                                put("status", JsonPrimitive("blocked"))
                                            }
                                            return@withPermit
                                        }
                                        // Verify connected peer IP & port.
                                        val peerIp = rawSocket.inetAddress?.let { EdgeSsrfGuard.normalizeIp(it)?.ip }
                                        if (peerIp != norm.ip || rawSocket.port != target.port) {
                                            resultsByIndex[idx] = buildJsonObject {
                                                put("ip", JsonPrimitive(norm.ip))
                                                put("port", JsonPrimitive(target.port))
                                                put("status", JsonPrimitive("blocked"))
                                            }
                                            return@withPermit
                                        }

                                        var bannerB64: String? = null
                                        var bannerEof = false
                                        var tlsIdentity: String? = null

                                        if (grabBannerBytes > 0) {
                                            val bannerRem = minOf(300L, budgetDeadlineMs - nowMs())
                                            if (bannerRem > 10L) {
                                                rawSocket.soTimeout = bannerRem.toInt()
                                                val buf = ByteArray(grabBannerBytes)
                                                val read = try {
                                                    rawSocket.getInputStream().read(buf)
                                                } catch (_: SocketTimeoutException) {
                                                    0
                                                } catch (_: IOException) {
                                                    currentCoroutineContext().ensureActive()
                                                    -1
                                                }
                                                if (read < 0) {
                                                    bannerEof = true
                                                } else if (read > 0) {
                                                    val slice = buf.copyOf(read)
                                                    bannerB64 = redactBytesToBase64(slice, redactor)
                                                }
                                            }
                                        }

                                        if (probeTls) {
                                            if (route == BatchTargetRoute.PUBLIC && (publicRevoked.get() || !publicEgressAuthorized())) {
                                                publicRevoked.set(true)
                                                resultsByIndex[idx] = buildJsonObject {
                                                    put("ip", JsonPrimitive(norm.ip))
                                                    put("port", JsonPrimitive(target.port))
                                                    put("status", JsonPrimitive("blocked"))
                                                }
                                                return@withPermit
                                            }
                                            val tlsRem = (budgetDeadlineMs - nowMs()).coerceAtMost(timeoutMs.toLong())
                                            if (tlsRem > 20L) {
                                                val sf = customTls?.sslSocketFactory ?: inspectOnlySslFactory
                                                var tlsBaseSocket: Socket? = null
                                                try {
                                                    val base = if (bannerB64 != null || bannerEof) {
                                                        val fresh = createBoundSocket(targetFactory)
                                                        tlsBaseSocket = fresh
                                                        activeSockets.add(fresh)
                                                        if (route == BatchTargetRoute.PUBLIC) {
                                                            activePublicSockets.add(fresh)
                                                            // Re-check epoch & cancel flag AFTER registering fresh socket and BEFORE connect() (#8543).
                                                            if (publicRevoked.get() || !publicEgressAuthorized()) {
                                                                publicRevoked.set(true)
                                                                resultsByIndex[idx] = buildJsonObject {
                                                                    put("ip", JsonPrimitive(norm.ip))
                                                                    put("port", JsonPrimitive(target.port))
                                                                    put("status", JsonPrimitive("blocked"))
                                                                }
                                                                return@withPermit
                                                            }
                                                        }
                                                        fresh.soTimeout = tlsRem.toInt()
                                                        fresh.connect(InetSocketAddress(addr, target.port), tlsRem.toInt())
                                                        fresh
                                                    } else {
                                                        rawSocket
                                                    }
                                                    if (route == BatchTargetRoute.PUBLIC && (publicRevoked.get() || !publicEgressAuthorized())) {
                                                        publicRevoked.set(true)
                                                        resultsByIndex[idx] = buildJsonObject {
                                                            put("ip", JsonPrimitive(norm.ip))
                                                            put("port", JsonPrimitive(target.port))
                                                            put("status", JsonPrimitive("blocked"))
                                                        }
                                                        return@withPermit
                                                    }
                                                    sslSocket = (sf.createSocket(base, norm.ip, target.port, true) as SSLSocket).apply {
                                                        soTimeout = tlsRem.toInt()
                                                    }
                                                    activeSockets.add(sslSocket)
                                                    if (route == BatchTargetRoute.PUBLIC) {
                                                        activePublicSockets.add(sslSocket)
                                                        // Re-check epoch & cancel flag AFTER registering SSLSocket and BEFORE startHandshake() (#8543).
                                                        if (publicRevoked.get() || !publicEgressAuthorized()) {
                                                            publicRevoked.set(true)
                                                            resultsByIndex[idx] = buildJsonObject {
                                                                put("ip", JsonPrimitive(norm.ip))
                                                                put("port", JsonPrimitive(target.port))
                                                                put("status", JsonPrimitive("blocked"))
                                                            }
                                                            return@withPermit
                                                        }
                                                    }
                                                    sslSocket.startHandshake()
                                                    val leaf = sslSocket.session.peerCertificates.firstOrNull() as? X509Certificate
                                                    tlsIdentity = leaf?.let { EdgeFieldTransport.tlsIdentityOf(it) }
                                                } catch (ce: CancellationException) {
                                                    throw ce
                                                } catch (_: Exception) {
                                                    currentCoroutineContext().ensureActive()
                                                    // Non-TLS service on open TCP port -> tlsIdentity remains null, status stays "open".
                                                    tlsIdentity = null
                                                } finally {
                                                    tlsBaseSocket?.let {
                                                        runCatching { it.close() }
                                                        activePublicSockets.remove(it)
                                                        activeSockets.remove(it)
                                                    }
                                                }
                                            }
                                        }

                                        if (route == BatchTargetRoute.PUBLIC && (publicRevoked.get() || !publicEgressAuthorized())) {
                                            publicRevoked.set(true)
                                            resultsByIndex[idx] = buildJsonObject {
                                                put("ip", JsonPrimitive(norm.ip))
                                                put("port", JsonPrimitive(target.port))
                                                put("status", JsonPrimitive("blocked"))
                                            }
                                            return@withPermit
                                        }

                                        resultsByIndex[idx] = buildJsonObject {
                                            put("ip", JsonPrimitive(norm.ip))
                                            put("port", JsonPrimitive(target.port))
                                            put("status", JsonPrimitive("open"))
                                            put("rttMs", JsonPrimitive(rttMs))
                                            if (grabBannerBytes > 0 && bannerB64 != null) {
                                                put("bannerBase64", JsonPrimitive(bannerB64))
                                            }
                                            if (probeTls) {
                                                put("tlsIdentity", tlsIdentity?.let { JsonPrimitive(it) } ?: JsonNull)
                                            }
                                        }
                                    } catch (e: CancellationException) {
                                        throw e
                                    } catch (e: EdgeException) {
                                        if (e.code == EdgeErrorCode.EDGE_VPN_LOCKDOWN ||
                                            e.code == EdgeErrorCode.EDGE_WIFI_UNAVAILABLE ||
                                            e.code == EdgeErrorCode.EDGE_STALE_EPOCH
                                        ) {
                                            fatalError.compareAndSet(null, e)
                                            closeAllSockets()
                                        } else {
                                            resultsByIndex[idx] = buildJsonObject {
                                                put("ip", JsonPrimitive(norm.ip))
                                                put("port", JsonPrimitive(target.port))
                                                put("status", JsonPrimitive("error"))
                                                put("rttMs", JsonPrimitive(elapsedMs(dialStart)))
                                            }
                                        }
                                    } catch (t: Throwable) {
                                        currentCoroutineContext().ensureActive()
                                        if (route == BatchTargetRoute.PUBLIC && (publicRevoked.get() || !publicEgressAuthorized())) {
                                            publicRevoked.set(true)
                                            resultsByIndex[idx] = buildJsonObject {
                                                put("ip", JsonPrimitive(norm.ip))
                                                put("port", JsonPrimitive(target.port))
                                                put("status", JsonPrimitive("blocked"))
                                            }
                                            return@withPermit
                                        }
                                        if (budgetHit.get() || nowMs() >= budgetDeadlineMs) {
                                            budgetHit.set(true)
                                            return@withPermit
                                        }
                                        val status = mapConnectErrorStatus(t)
                                        resultsByIndex[idx] = buildJsonObject {
                                            put("ip", JsonPrimitive(norm.ip))
                                            put("port", JsonPrimitive(target.port))
                                            put("status", JsonPrimitive(status))
                                            put("rttMs", JsonPrimitive(elapsedMs(dialStart)))
                                        }
                                    } finally {
                                        sslSocket?.let {
                                            runCatching { it.close() }
                                            activePublicSockets.remove(it)
                                            activeSockets.remove(it)
                                        }
                                        rawSocket?.let {
                                            runCatching { it.close() }
                                            activePublicSockets.remove(it)
                                            activeSockets.remove(it)
                                        }
                                    }
                                }
                            }
                        }
                        // Wait for all workers cleanly; if budget expires while workers are mid-dial, watchdog closes in-flight sockets.
                        jobs.awaitAll()
                    } finally {
                        budgetWatchdog.cancel()
                    }
                }
            }
        } finally {
            closeAllSockets()
            unregisterPublicEgress()
            unregisterNet()
        }

        fatalError.get()?.let { throw it }
        if (publicRevoked.get() && !anyLanOrTestRoute) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "public egress permission revoked during tcp_batch")
        }

        val completed = resultsByIndex.filterNotNull()
        val truncated = budgetHit.get() || completed.size < targets.size
        return buildJsonObject {
            put("networkEpoch", binding.networkEpoch?.let { JsonPrimitive(it) } ?: JsonNull)
            put("wifiCidr", JsonPrimitive(wifiCidr))
            put("durationMs", JsonPrimitive((nowMs() - startMs).coerceAtLeast(0L)))
            put("completedCount", JsonPrimitive(completed.size))
            put("totalCount", JsonPrimitive(targets.size))
            put("truncated", JsonPrimitive(truncated))
            if (truncated) {
                put("truncationReason", JsonPrimitive("budget_exceeded"))
            }
            put("results", JsonArray(completed))
        }
    }

    private fun resolveLanCidr(ipv4: String?, prefixLength: Int?, cidr: String?, ipv6: List<String>): String {
        val hasV4 = ipv4 != null && prefixLength != null && prefixLength in 1..30 &&
            EdgeSsrfGuard.isPrivateRfc1918OrUla(ipv4) && !EdgeSsrfGuard.isFakeIp(ipv4)
        if (hasV4) {
            return cidr ?: EdgeSsrfGuard.ipv4SubnetCidr(ipv4, prefixLength) ?: "unknown"
        }
        val firstV6 = ipv6.firstOrNull { EdgeSsrfGuard.isPrivateRfc1918OrUla(it) }
        if (firstV6 != null) {
            return EdgeSsrfGuard.ipv6Prefix64Cidr(firstV6) ?: "unknown"
        }
        return cidr ?: "unknown"
    }

    private fun classifyBatchTarget(
        target: BatchTargetInput,
        wifi: EdgeWifiInfo?,
        hotspot: EdgeHotspotInfo?,
        binding: EdgeNetworkBinding,
        localIps: Set<String>,
        policy: EdgeSsrfGuard.Policy,
        allowPublicTargets: Boolean,
        onPublicSeen: () -> Unit,
        onWifiVpnLockdown: () -> Unit,
    ): ClassifiedBatchTarget {
        if (target.port !in 1..65535 || target.port in policy.forbiddenPorts) {
            return ClassifiedBatchTarget(target, null, BatchTargetRoute.BLOCKED)
        }
        val rawIp = target.ip.trim()
        if (rawIp.isEmpty() || '%' in rawIp || EdgeSsrfGuard.hasAmbiguousIpSpelling(rawIp)) {
            return ClassifiedBatchTarget(target, null, BatchTargetRoute.BLOCKED)
        }
        val norm = EdgeSsrfGuard.normalizeIp(rawIp)
            ?: return ClassifiedBatchTarget(target, null, BatchTargetRoute.BLOCKED)
        // Test-only loopback allowance (never set in production).
        if (norm.ip in policy.testAllowLoopbackHosts &&
            (norm.ip == "127.0.0.1" || norm.ip == "0000:0000:0000:0000:0000:0000:0000:0001")
        ) {
            return ClassifiedBatchTarget(target, norm, BatchTargetRoute.TEST_LOOPBACK)
        }
        if (norm.ip in localIps) {
            return ClassifiedBatchTarget(target, norm, BatchTargetRoute.BLOCKED)
        }
        if (EdgeSsrfGuard.isFakeIp(norm.ip) || EdgeSsrfGuard.isCgnat(norm.ip)) {
            return ClassifiedBatchTarget(target, norm, BatchTargetRoute.BLOCKED)
        }
        return when (EdgeSsrfGuard.classifyIp(norm.ip, localIps)) {
            EdgeSsrfGuard.IpClass.FORBIDDEN -> ClassifiedBatchTarget(target, norm, BatchTargetRoute.BLOCKED)
            EdgeSsrfGuard.IpClass.PRIVATE_LAN -> {
                if (!EdgeSsrfGuard.isPrivateRfc1918OrUla(norm.ip) ||
                    EdgeFieldTransport.isDirectedBroadcastOnAnyLan(norm.ip, wifi, hotspot)
                ) {
                    return ClassifiedBatchTarget(target, norm, BatchTargetRoute.BLOCKED)
                }
                if (wifi != null && EdgeSsrfGuard.isInEffectiveScanSubnet(norm.ip, wifi.ipv4, wifi.prefixLength, wifi.ipv6)) {
                    if (wifi.vpnLockdown) {
                        onWifiVpnLockdown()
                        return ClassifiedBatchTarget(target, norm, BatchTargetRoute.BLOCKED)
                    }
                    if (binding.wifiSocketFactory != null) {
                        return ClassifiedBatchTarget(target, norm, BatchTargetRoute.WIFI)
                    }
                }
                if (hotspot != null &&
                    EdgeSsrfGuard.isInEffectiveScanSubnet(norm.ip, hotspot.ipv4, hotspot.prefixLength, hotspot.ipv6) &&
                    binding.hotspotSocketFactoryForFamily(norm.family) != null
                ) {
                    return ClassifiedBatchTarget(target, norm, BatchTargetRoute.HOTSPOT)
                }
                ClassifiedBatchTarget(target, norm, BatchTargetRoute.BLOCKED)
            }
            EdgeSsrfGuard.IpClass.PUBLIC -> {
                if (norm.ip == "255.255.255.255") {
                    return ClassifiedBatchTarget(target, norm, BatchTargetRoute.BLOCKED)
                }
                onPublicSeen()
                if (allowPublicTargets) {
                    ClassifiedBatchTarget(target, norm, BatchTargetRoute.PUBLIC)
                } else {
                    ClassifiedBatchTarget(target, norm, BatchTargetRoute.BLOCKED)
                }
            }
        }
    }

    // =========================================================================
    // 2. `mobile.net.tcp` (§2.3)
    // =========================================================================

    suspend fun executeNetTcp(
        targetHostPort: String,
        params: JsonObject,
        binding: EdgeNetworkBinding,
        policy: EdgeSsrfGuard.Policy,
        deadlineMs: Long,
        nowMs: () -> Long = System::currentTimeMillis,
        ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
        customTls: EdgeFieldTransport.TlsConfig? = null,
    ): JsonObject {
        rejectUnknownKeys(params, ALLOWED_TCP_KEYS, "mobile.net.tcp")
        val target = EdgeSsrfGuard.parseHostPortTarget(targetHostPort)
        val useTls = optionalBool(params, "tls") ?: false
        val sni = optionalString(params, "sni", 1, 253)?.also {
            if (!EdgeSsrfGuard.isValidAsciiHostname(it)) {
                throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "invalid SNI hostname")
            }
        }
        val expectedTlsIdentity = optionalString(params, "expectedTlsIdentity", 1, 128)?.also {
            if (!it.startsWith("tls_sha256:")) {
                throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "expectedTlsIdentity must use tls_sha256: prefix")
            }
        }
        val connectTimeoutMs = optionalInt(params, "connectTimeoutMs", 150, 10_000) ?: 5_000

        val rawExchanges = params["exchanges"]?.let { el ->
            el as? JsonArray ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "exchanges must be an array")
        } ?: JsonArray(emptyList())
        if (rawExchanges.size > 4) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "exchanges supports at most 4 steps")
        }
        var totalSendBytes = 0
        val exchanges = rawExchanges.map { el ->
            val obj = el as? JsonObject
                ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "exchange item must be an object")
            rejectUnknownKeys(obj, ALLOWED_TCP_EXCHANGE_KEYS, "mobile.net.tcp.exchanges[]")
            val sendB64 = optionalString(obj, "sendBase64", 0, 87_384)
            val sendBytes = if (sendB64.isNullOrEmpty()) ByteArray(0) else decodeStrictBase64(sendB64)
            totalSendBytes += sendBytes.size
            if (totalSendBytes > TCP_MAX_TOTAL_BYTES) {
                throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "total sendBase64 exceeds 65536 bytes")
            }
            val readMaxBytes = optionalInt(obj, "readMaxBytes", 0, TCP_MAX_TOTAL_BYTES) ?: 4096
            val readTimeoutMs = optionalInt(obj, "readTimeoutMs", 50, 10_000) ?: 2000
            val delimB64 = optionalString(obj, "delimiterBase64", 1, 128)
            val delimBytes = delimB64?.let { decodeStrictBase64(it) }?.also {
                if (it.isEmpty()) throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "delimiterBase64 must decode to >= 1 byte")
            }
            val idleMs = optionalInt(obj, "idleMs", 20, 3000) ?: 250
            TcpExchangeInput(sendBytes, readMaxBytes, readTimeoutMs, delimBytes, idleMs)
        }

        val startMs = nowMs()
        val effectiveDeadlineMs = minOf(deadlineMs, startMs + TCP_MAX_BUDGET_MS)
        ensureAlive(binding, effectiveDeadlineMs, nowMs)

        val wifi = binding.wifiInfo()
        val hotspot = binding.hotspotInfo()
        val effectivePolicy = policy.copy(localInterfaceIps = EdgeFieldTransport.collectAllLocalIps(binding, policy.localInterfaceIps, wifi, hotspot))
        val resolvedAddrs = withContext(ioDispatcher) {
            if (target.isIpLiteral && target.normalizedIp != null) {
                listOf(InetAddress.getByName(target.normalizedIp.ip))
            } else {
                try {
                    binding.resolveAll(target.hostname)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: EdgeException) {
                    throw e
                } catch (e: Exception) {
                    throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS lookup failed: ${e.javaClass.simpleName}", targetUnreachable = !binding.isLost())
                }
            }
        }
        val validated = EdgeSsrfGuard.validateHostPortResolvedAddresses(target, resolvedAddrs, effectivePolicy)
        val pinnedAddr = validated.first()
        val pinnedNormObj = EdgeSsrfGuard.normalizeIp(pinnedAddr)
            ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "unable to normalize pinned IP")
        val pinnedNorm = pinnedNormObj.ip
        if (EdgeFieldTransport.isDirectedBroadcastOnAnyLan(pinnedNorm, wifi, hotspot)) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "broadcast or network TCP destination is forbidden")
        }

        val isPrivateDest = EdgeSsrfGuard.isPrivateRfc1918OrUla(pinnedNorm) &&
            pinnedNorm !in effectivePolicy.testAllowLoopbackHosts
        val lanRoute: EdgeFieldTransport.PrivateLanRoute?
        val socketFactory: SocketFactory
        if (isPrivateDest) {
            val (route, factory) = EdgeFieldTransport.selectPrivateLanRoute(pinnedNormObj, binding, allowWifiGatewayRoute = true)
            lanRoute = route
            socketFactory = factory
        } else {
            if (pinnedNorm !in effectivePolicy.testAllowLoopbackHosts && binding.isVpnLockdown()) {
                throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown blocks direct socket binding")
            }
            lanRoute = null
            socketFactory = binding.socketFactory
        }

        fun isChosenRouteLost(): Boolean = when (lanRoute) {
            EdgeFieldTransport.PrivateLanRoute.WIFI -> binding.isLost() || binding.isWifiLost()
            EdgeFieldTransport.PrivateLanRoute.HOTSPOT -> binding.isLost() || binding.isHotspotLost()
            null -> binding.isLost()
        }

        return withContext(ioDispatcher) {
            var rawSocket: Socket? = null
            var sslSocket: SSLSocket? = null
            val closeSockets = {
                runCatching { sslSocket?.close() }
                runCatching { rawSocket?.close() }
                Unit
            }
            val unregisterNet = binding.registerCancelable(closeSockets)
            try {
                withCancellableClose(onClose = closeSockets) {
                    ensureAlive(binding, effectiveDeadlineMs, nowMs)
                    val connectBudget = remainingMs(connectTimeoutMs, effectiveDeadlineMs, nowMs)
                    val connectStart = System.nanoTime()
                    rawSocket = createBoundSocket(socketFactory)
                    try {
                        rawSocket.soTimeout = connectBudget
                        rawSocket.connect(InetSocketAddress(pinnedAddr, target.port), connectBudget)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: EdgeException) {
                        throw e
                    } catch (t: Throwable) {
                        currentCoroutineContext().ensureActive()
                        if (isChosenRouteLost()) {
                            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost during TCP connect")
                        }
                        val connectMs = elapsedMs(connectStart)
                        return@withCancellableClose buildJsonObject {
                            put("connected", JsonPrimitive(false))
                            put("status", JsonPrimitive(mapConnectErrorStatus(t)))
                            put("connectedIp", JsonPrimitive(pinnedNorm))
                            put("port", JsonPrimitive(target.port))
                            put("connectMs", JsonPrimitive(connectMs))
                            put("tlsMs", JsonNull)
                            put("tlsIdentity", JsonNull)
                            put("exchanges", JsonArray(emptyList()))
                        }
                    }
                val connectMs = elapsedMs(connectStart)

                // Verify connected peer IP & port BEFORE writing any byte (§2.3).
                verifyPeer(rawSocket, pinnedNorm, target.port, binding)

                var tlsMs: Long? = null
                var tlsIdentity: String? = null
                val ioSocket: Socket = if (useTls) {
                    ensureAlive(binding, effectiveDeadlineMs, nowMs)
                    val tlsBudget = remainingMs(connectTimeoutMs, effectiveDeadlineMs, nowMs)
                    val tlsHost = sni ?: target.hostname
                    val sf = when {
                        customTls != null -> customTls.sslSocketFactory
                        expectedTlsIdentity != null -> inspectOnlySslFactory
                        else -> SSLSocketFactory.getDefault() as SSLSocketFactory
                    }
                    val tlsStart = System.nanoTime()
                    val ss = (sf.createSocket(rawSocket, tlsHost, target.port, true) as SSLSocket).apply {
                        soTimeout = tlsBudget
                        if (EdgeSsrfGuard.normalizeIp(tlsHost) == null) {
                            val p = sslParameters
                            p.serverNames = listOf(SNIHostName(tlsHost))
                            sslParameters = p
                        }
                    }
                    sslSocket = ss
                    try {
                        ss.startHandshake()
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: EdgeException) {
                        throw e
                    } catch (e: Exception) {
                        currentCoroutineContext().ensureActive()
                        if (isChosenRouteLost()) {
                            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost during TLS handshake")
                        }
                        throw EdgeException(EdgeErrorCode.EDGE_DENIED, "TLS handshake failed: ${e.javaClass.simpleName}")
                    }
                    val session = ss.session
                    val leaf = session.peerCertificates.firstOrNull() as? X509Certificate
                        ?: throw EdgeException(EdgeErrorCode.EDGE_DENIED, "missing TLS peer certificate")
                    val actualIdentity = EdgeFieldTransport.tlsIdentityOf(leaf)
                    if (expectedTlsIdentity != null) {
                        if (!EdgeCanonicalJson.digestEquals(actualIdentity, expectedTlsIdentity)) {
                            throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "TLS certificate identity mismatch")
                        }
                    } else {
                        val verifier = customTls?.verifyHostname ?: { h, s ->
                            HttpsURLConnection.getDefaultHostnameVerifier().verify(h, s)
                        }
                        if (!verifier(tlsHost, session)) {
                            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "TLS hostname verification failed")
                        }
                    }
                    tlsMs = elapsedMs(tlsStart)
                    tlsIdentity = actualIdentity
                    ss
                } else {
                    rawSocket
                }

                val outStream = ioSocket.getOutputStream()
                val inStream = ioSocket.getInputStream()
                val redactor = EdgeRedactor()
                var totalReceived = 0
                val exchangeResults = ArrayList<JsonObject>(exchanges.size)

                for (step in exchanges) {
                    ensureAlive(binding, effectiveDeadlineMs, nowMs)
                    val stepStart = System.nanoTime()
                    var bytesSent = 0
                    if (step.sendBytes.isNotEmpty()) {
                        outStream.write(step.sendBytes)
                        outStream.flush()
                        bytesSent = step.sendBytes.size
                    }
                    val stepCap = minOf(step.readMaxBytes, (TCP_MAX_TOTAL_BYTES - totalReceived).coerceAtLeast(0))
                    val receivedBuf = ByteArrayOutputStream()
                    var eof = false
                    var stopReason = "max_bytes"

                    if (stepCap > 0) {
                        val stepDeadline = minOf(effectiveDeadlineMs, nowMs() + step.readTimeoutMs)
                        val chunk = ByteArray(minOf(4096, stepCap))
                        while (receivedBuf.size() < stepCap) {
                            if (isChosenRouteLost()) {
                                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost during TCP exchange")
                            }
                            val now = nowMs()
                            val rem = stepDeadline - now
                            if (rem <= 0L) {
                                stopReason = "timeout"
                                break
                            }
                            val waitMs = if (receivedBuf.size() > 0) minOf(step.idleMs.toLong(), rem) else rem
                            ioSocket.soTimeout = waitMs.coerceAtLeast(1L).toInt()
                            val toRead = minOf(chunk.size, stepCap - receivedBuf.size())
                            val n = try {
                                inStream.read(chunk, 0, toRead)
                            } catch (_: SocketTimeoutException) {
                                currentCoroutineContext().ensureActive()
                                stopReason = if (receivedBuf.size() > 0 && nowMs() < stepDeadline) "idle" else "timeout"
                                break
                            } catch (ioe: IOException) {
                                currentCoroutineContext().ensureActive()
                                throw ioe
                            }
                            if (n < 0) {
                                eof = true
                                stopReason = "eof"
                                break
                            }
                            if (n > 0) {
                                receivedBuf.write(chunk, 0, n)
                                val delim = step.delimiterBytes
                                if (delim != null && containsSubarray(receivedBuf.toByteArray(), delim)) {
                                    stopReason = "delimiter"
                                    break
                                }
                            }
                        }
                    }

                    val rawBytes = receivedBuf.toByteArray()
                    totalReceived += rawBytes.size
                    val b64 = redactBytesToBase64(rawBytes, redactor)
                    exchangeResults.add(
                        buildJsonObject {
                            put("bytesSent", JsonPrimitive(bytesSent))
                            put("receivedBase64", JsonPrimitive(b64))
                            put("eof", JsonPrimitive(eof))
                            put("stopReason", JsonPrimitive(stopReason))
                            put("durationMs", JsonPrimitive(elapsedMs(stepStart)))
                        },
                    )
                    if (eof) break
                }

                    buildJsonObject {
                        put("connected", JsonPrimitive(true))
                        put("status", JsonPrimitive("open"))
                        put("connectedIp", JsonPrimitive(pinnedNorm))
                        put("port", JsonPrimitive(target.port))
                        put("connectMs", JsonPrimitive(connectMs))
                        put("tlsMs", tlsMs?.let { JsonPrimitive(it) } ?: JsonNull)
                        put("tlsIdentity", tlsIdentity?.let { JsonPrimitive(it) } ?: JsonNull)
                        put("exchanges", JsonArray(exchangeResults))
                    }
                }
            } finally {
                closeSockets()
                unregisterNet()
            }
        }
    }

    // =========================================================================
    // 3. `mobile.net.dns` (§2.4)
    // =========================================================================

    suspend fun executeNetDns(
        params: JsonObject,
        binding: EdgeNetworkBinding,
        policy: EdgeSsrfGuard.Policy,
        deadlineMs: Long,
        nowMs: () -> Long = System::currentTimeMillis,
        ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
        dnsPort: Int = 53,
    ): JsonObject {
        rejectUnknownKeys(params, ALLOWED_DNS_KEYS, "mobile.net.dns")
        val rawName = requireString(params, "name", 1, 253)
        val queryName = EdgeDnsCodec.validateQueryName(rawName)
        val recordTypes: List<EdgeDnsCodec.RecordType> = params["recordTypes"]?.let { el ->
            val arr = el as? JsonArray ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "recordTypes must be an array")
            if (arr.isEmpty() || arr.size > 6) {
                throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "recordTypes must contain 1..6 items")
            }
            arr.map { item ->
                val str = (item as? JsonPrimitive)?.takeIf { it.isString }?.content
                    ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "recordTypes entries must be strings")
                EdgeDnsCodec.RecordType.fromWire(str)
                    ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "unsupported DNS record type")
            }
        } ?: listOf(EdgeDnsCodec.RecordType.A, EdgeDnsCodec.RecordType.AAAA)

        val requestedTransport = optionalString(params, "transport", 3, 3)?.lowercase()?.also {
            if (it != "udp" && it != "tcp") {
                throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "transport must be udp or tcp")
            }
        } ?: "udp"
        val timeoutMs = optionalInt(params, "timeoutMs", 200, 5000) ?: 2000
        val explicitServer = optionalString(params, "server", 3, 64)

        val startMs = nowMs()
        val effectiveDeadlineMs = minOf(deadlineMs, startMs + DNS_MAX_BUDGET_MS)
        ensureAlive(binding, effectiveDeadlineMs, nowMs)

        val wifi = binding.wifiInfo()
        val hotspot = binding.hotspotInfo()
        val effectivePolicy = policy.copy(localInterfaceIps = EdgeFieldTransport.collectAllLocalIps(binding, policy.localInterfaceIps, wifi, hotspot))
        if (dnsPort in effectivePolicy.forbiddenPorts) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "DNS port is forbidden")
        }

        val serverNorm: EdgeSsrfGuard.NormalizedIp
        val dnsLanRoute: EdgeFieldTransport.PrivateLanRoute?
        if (explicitServer != null) {
            if ('%' in explicitServer || EdgeSsrfGuard.hasAmbiguousIpSpelling(explicitServer)) {
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "DNS server must be a canonical literal IP")
            }
            val norm = EdgeSsrfGuard.normalizeIp(explicitServer)
                ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "DNS server must be a literal IP")
            if (EdgeSsrfGuard.isCgnat(norm.ip) || EdgeFieldTransport.isDirectedBroadcastOnAnyLan(norm.ip, wifi, hotspot)) {
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "DNS server IP is forbidden")
            }
            validateLiteralServerIp(norm, effectivePolicy)
            serverNorm = norm
            val isPrivate = EdgeSsrfGuard.isPrivateRfc1918OrUla(norm.ip) && norm.ip !in effectivePolicy.testAllowLoopbackHosts
            dnsLanRoute = if (isPrivate) {
                EdgeFieldTransport.selectPrivateLanRoute(norm, binding, allowWifiGatewayRoute = true).first
            } else {
                null
            }
        } else {
            val activeWifi = wifi?.takeIf { it.available && !binding.isWifiLost() }
            val chosen = selectDefaultDnsServer(activeWifi, hotspot, binding, effectivePolicy)
                ?: throw EdgeException(
                    EdgeErrorCode.EDGE_BAD_REQUEST,
                    "no usable DNS server available; pass server explicitly",
                )
            serverNorm = chosen.first
            dnsLanRoute = chosen.second
        }

        val serverAddr = InetAddress.getByName(serverNorm.ip)
        if (dnsLanRoute != EdgeFieldTransport.PrivateLanRoute.HOTSPOT &&
            serverNorm.ip !in effectivePolicy.testAllowLoopbackHosts &&
            binding.isVpnLockdown()
        ) {
            throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown blocks non-hotspot DNS binding")
        }

        return withContext(ioDispatcher) {
            var effectiveTransport = requestedTransport
            val queryResults = ArrayList<JsonObject>(recordTypes.size)
            for (rt in recordTypes) {
                ensureAlive(binding, effectiveDeadlineMs, nowMs)
                val remMs = remainingMs(timeoutMs, effectiveDeadlineMs, nowMs)
                val encoded = EdgeDnsCodec.encodeQuery(queryName, rt)
                var response: EdgeDnsCodec.DecodedResponse = if (requestedTransport == "tcp") {
                    sendDnsTcp(encoded, serverAddr, serverNorm.family, dnsPort, dnsLanRoute, binding, remMs)
                } else {
                    sendDnsUdp(encoded, serverAddr, serverNorm.family, dnsPort, dnsLanRoute, binding, remMs)
                }
                if (requestedTransport == "udp" && response.truncated) {
                    val tcpRem = remainingMs(timeoutMs, effectiveDeadlineMs, nowMs)
                    val tcpEncoded = EdgeDnsCodec.encodeQuery(queryName, rt)
                    response = sendDnsTcp(tcpEncoded, serverAddr, serverNorm.family, dnsPort, dnsLanRoute, binding, tcpRem)
                    effectiveTransport = "tcp"
                }
                queryResults.add(
                    buildJsonObject {
                        put("type", JsonPrimitive(rt.wire))
                        put("rcode", JsonPrimitive(response.rcode))
                        put(
                            "answers",
                            buildJsonArray {
                                for (ans in response.answers) {
                                    add(
                                        buildJsonObject {
                                            put("name", JsonPrimitive(ans.name))
                                            put("type", JsonPrimitive(ans.type))
                                            put("ttl", JsonPrimitive(ans.ttl))
                                            put("value", JsonPrimitive(ans.value))
                                        },
                                    )
                                }
                            },
                        )
                    },
                )
            }
            val rawJson = buildJsonObject {
                put("server", JsonPrimitive(serverNorm.ip))
                put("transport", JsonPrimitive(effectiveTransport))
                put("name", JsonPrimitive(queryName))
                put("durationMs", JsonPrimitive((nowMs() - startMs).coerceAtLeast(0L)))
                put("queries", JsonArray(queryResults))
            }
            val redacted = EdgeRedactor().redactJson(rawJson)
            if (redacted !is EdgeRedactor.Outcome.Ok) {
                throw EdgeException(EdgeErrorCode.EDGE_WITHHELD, "DNS result withheld by redactor")
            }
            redacted.value as JsonObject
        }
    }

    private fun selectDefaultDnsServer(
        activeWifi: EdgeWifiInfo?,
        hotspot: EdgeHotspotInfo?,
        binding: EdgeNetworkBinding,
        effectivePolicy: EdgeSsrfGuard.Policy,
    ): Pair<EdgeSsrfGuard.NormalizedIp, EdgeFieldTransport.PrivateLanRoute?>? {
        fun tryPick(rawList: List<String>, requirePublicUnlessRoutableLan: Boolean): Pair<EdgeSsrfGuard.NormalizedIp, EdgeFieldTransport.PrivateLanRoute?>? {
            for (raw in rawList) {
                val trimmed = raw.trim()
                if (trimmed.isEmpty() || '%' in trimmed || EdgeSsrfGuard.hasAmbiguousIpSpelling(trimmed)) continue
                val norm = EdgeSsrfGuard.normalizeIp(trimmed) ?: continue
                if (':' in trimmed && norm.family != 6) continue
                if (EdgeSsrfGuard.isFakeIp(norm.ip) || EdgeSsrfGuard.isCgnat(norm.ip)) continue
                if (EdgeFieldTransport.isDirectedBroadcastOnAnyLan(norm.ip, activeWifi, hotspot)) continue
                val valid = runCatching {
                    validateLiteralServerIp(norm, effectivePolicy)
                    true
                }.getOrDefault(false)
                if (!valid) continue
                val isPrivate = EdgeSsrfGuard.isPrivateRfc1918OrUla(norm.ip) && norm.ip !in effectivePolicy.testAllowLoopbackHosts
                if (!isPrivate) {
                    return norm to null
                }
                val route = runCatching {
                    EdgeFieldTransport.selectPrivateLanRoute(norm, binding, allowWifiGatewayRoute = true).first
                }.getOrNull()
                if (route != null) {
                    return norm to route
                }
                if (!requirePublicUnlessRoutableLan) {
                    // Preserve explicit VPN lockdown error if physical Wi-Fi is locked down.
                    if (activeWifi != null && activeWifi.vpnLockdown) {
                        throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown blocks physical Wi-Fi binding")
                    }
                }
            }
            return null
        }

        if (activeWifi != null) {
            tryPick(activeWifi.dnsServers, requirePublicUnlessRoutableLan = false)?.let { return it }
        }
        return tryPick(binding.systemDnsServers(), requirePublicUnlessRoutableLan = true)
    }

    private suspend fun sendDnsUdp(
        encoded: EdgeDnsCodec.EncodedQuery,
        serverAddr: InetAddress,
        serverFamily: Int,
        port: Int,
        lanRoute: EdgeFieldTransport.PrivateLanRoute?,
        binding: EdgeNetworkBinding,
        timeoutMs: Int,
    ): EdgeDnsCodec.DecodedResponse {
        var sock: DatagramSocket? = null
        val closeSock = { runCatching { sock?.close() }; Unit }
        val unregisterNet = binding.registerCancelable(closeSock)
        try {
            return withCancellableClose(onClose = closeSock) {
                val created = try {
                    when (lanRoute) {
                        EdgeFieldTransport.PrivateLanRoute.HOTSPOT -> binding.createHotspotDatagramSocket(serverFamily)
                        EdgeFieldTransport.PrivateLanRoute.WIFI -> DatagramSocket().also { s ->
                            sock = s
                            binding.bindWifiDatagramSocket(s)
                        }
                        null -> DatagramSocket().also { s ->
                            sock = s
                            binding.bindDatagramSocket(s)
                        }
                    }
                } catch (e: EdgeException) {
                    throw e
                } catch (t: Throwable) {
                    if (isVpnLockdownFailure(t)) {
                        throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown refused Wi-Fi UDP bind")
                    }
                    throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "UDP bind failed: ${t.javaClass.simpleName}")
                }
                sock = created
                created.soTimeout = timeoutMs
                created.connect(serverAddr, port)
                created.send(DatagramPacket(encoded.packet, encoded.packet.size))
                val recvBuf = ByteArray(4096)
                val recvPkt = DatagramPacket(recvBuf, recvBuf.size)
                created.receive(recvPkt)
                val payload = recvBuf.copyOf(recvPkt.length)
                EdgeDnsCodec.decodeResponse(payload, encoded.transactionId)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: EdgeException) {
            throw e
        } catch (e: SocketTimeoutException) {
            currentCoroutineContext().ensureActive()
            throw EdgeException(EdgeErrorCode.EDGE_EXPIRED, "DNS UDP query timed out", targetUnreachable = !binding.isLost())
        } catch (t: Throwable) {
            currentCoroutineContext().ensureActive()
            if (isVpnLockdownFailure(t)) {
                throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown refused Wi-Fi UDP send")
            }
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS UDP failed: ${t.javaClass.simpleName}", targetUnreachable = !binding.isLost())
        } finally {
            closeSock()
            unregisterNet()
        }
    }

    private suspend fun sendDnsTcp(
        encoded: EdgeDnsCodec.EncodedQuery,
        serverAddr: InetAddress,
        serverFamily: Int,
        port: Int,
        lanRoute: EdgeFieldTransport.PrivateLanRoute?,
        binding: EdgeNetworkBinding,
        timeoutMs: Int,
    ): EdgeDnsCodec.DecodedResponse {
        val factory = when (lanRoute) {
            EdgeFieldTransport.PrivateLanRoute.WIFI -> binding.wifiSocketFactory
                ?: throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "physical Wi-Fi socket factory unavailable")
            EdgeFieldTransport.PrivateLanRoute.HOTSPOT -> binding.hotspotSocketFactoryForFamily(serverFamily)
                ?: throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "hotspot socket factory unavailable")
            null -> binding.socketFactory
        }
        var sock: Socket? = null
        val closeSock = { runCatching { sock?.close() }; Unit }
        val unregisterNet = binding.registerCancelable(closeSock)
        try {
            return withCancellableClose(onClose = closeSock) {
                val s = createBoundSocket(factory)
                sock = s
                s.soTimeout = timeoutMs
                s.connect(InetSocketAddress(serverAddr, port), timeoutMs)
                val out = s.getOutputStream()
                val len = encoded.packet.size
                val framed = ByteArray(2 + len)
                framed[0] = ((len ushr 8) and 0xff).toByte()
                framed[1] = (len and 0xff).toByte()
                System.arraycopy(encoded.packet, 0, framed, 2, len)
                out.write(framed)
                out.flush()

                val inp = s.getInputStream()
                val hdr = readExactBytes(inp, 2)
                val respLen = ((hdr[0].toInt() and 0xff) shl 8) or (hdr[1].toInt() and 0xff)
                if (respLen < 12 || respLen > DNS_MAX_TCP_RESPONSE_BYTES) {
                    throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "invalid DNS TCP response length")
                }
                val respBytes = readExactBytes(inp, respLen)
                EdgeDnsCodec.decodeResponse(respBytes, encoded.transactionId)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: EdgeException) {
            throw e
        } catch (e: SocketTimeoutException) {
            currentCoroutineContext().ensureActive()
            throw EdgeException(EdgeErrorCode.EDGE_EXPIRED, "DNS TCP query timed out", targetUnreachable = !binding.isLost())
        } catch (t: Throwable) {
            currentCoroutineContext().ensureActive()
            if (isVpnLockdownFailure(t)) {
                throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown refused Wi-Fi TCP DNS")
            }
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS TCP failed: ${t.javaClass.simpleName}", targetUnreachable = !binding.isLost())
        } finally {
            closeSock()
            unregisterNet()
        }
    }

    private fun validateLiteralServerIp(norm: EdgeSsrfGuard.NormalizedIp, policy: EdgeSsrfGuard.Policy) {
        if (norm.ip in policy.testAllowLoopbackHosts && (norm.ip == "127.0.0.1" || norm.ip == "0000:0000:0000:0000:0000:0000:0000:0001")) {
            return
        }
        when (EdgeSsrfGuard.classifyIp(norm.ip, policy.localInterfaceIps)) {
            EdgeSsrfGuard.IpClass.FORBIDDEN ->
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "DNS server IP is forbidden")
            EdgeSsrfGuard.IpClass.PRIVATE_LAN -> {
                if (!policy.allowApprovedPrivate) {
                    throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "private DNS server requires private LAN approval")
                }
            }
            EdgeSsrfGuard.IpClass.PUBLIC -> Unit
        }
    }

    // =========================================================================
    // 4. `mobile.net.udp` (§2.5)
    // =========================================================================

    suspend fun executeNetUdp(
        targetHostPort: String,
        params: JsonObject,
        binding: EdgeNetworkBinding,
        policy: EdgeSsrfGuard.Policy,
        deadlineMs: Long,
        nowMs: () -> Long = System::currentTimeMillis,
        ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    ): JsonObject {
        rejectUnknownKeys(params, ALLOWED_UDP_KEYS, "mobile.net.udp")
        val target = EdgeSsrfGuard.parseHostPortTarget(targetHostPort)
        val payloadB64 = requireString(params, "payloadBase64", 1, 2048)
        val payload = decodeStrictBase64(payloadB64)
        if (payload.isEmpty() || payload.size > UDP_MAX_PAYLOAD_BYTES) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "decoded payloadBase64 must be 1..$UDP_MAX_PAYLOAD_BYTES bytes")
        }
        val readTimeoutMs = optionalInt(params, "readTimeoutMs", 100, 5000) ?: 1500
        val maxResponseBytes = optionalInt(params, "maxResponseBytes", 0, 8192) ?: 4096

        val startMs = nowMs()
        val effectiveDeadlineMs = minOf(deadlineMs, startMs + UDP_MAX_BUDGET_MS)
        ensureAlive(binding, effectiveDeadlineMs, nowMs)

        val wifi = binding.wifiInfo()
        val hotspot = binding.hotspotInfo()
        val effectivePolicy = policy.copy(localInterfaceIps = EdgeFieldTransport.collectAllLocalIps(binding, policy.localInterfaceIps, wifi, hotspot))
        val resolvedAddrs = withContext(ioDispatcher) {
            if (target.isIpLiteral && target.normalizedIp != null) {
                listOf(InetAddress.getByName(target.normalizedIp.ip))
            } else {
                try {
                    binding.resolveAll(target.hostname)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: EdgeException) {
                    throw e
                } catch (e: Exception) {
                    throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "DNS lookup failed: ${e.javaClass.simpleName}", targetUnreachable = !binding.isLost())
                }
            }
        }
        val validated = EdgeSsrfGuard.validateHostPortResolvedAddresses(target, resolvedAddrs, effectivePolicy)
        val pinnedAddr = validated.first()
        val pinnedNormObj = EdgeSsrfGuard.normalizeIp(pinnedAddr)
            ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "unable to normalize pinned IP")
        val pinnedNorm = pinnedNormObj.ip

        // Unicast ONLY: explicitly reject 255.255.255.255, active Wi-Fi/hotspot directed broadcast, and network addresses across ALL resolved IPs (§2.5, #8485).
        for (addr in validated) {
            val ip = EdgeSsrfGuard.normalizeIp(addr)?.ip
                ?: throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "unable to normalize resolved IP")
            if (EdgeFieldTransport.isDirectedBroadcastOnAnyLan(ip, wifi, hotspot)) {
                throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "broadcast or network UDP destinations are forbidden")
            }
        }

        val isPrivateDest = EdgeSsrfGuard.isPrivateRfc1918OrUla(pinnedNorm) &&
            pinnedNorm !in effectivePolicy.testAllowLoopbackHosts
        val udpLanRoute: EdgeFieldTransport.PrivateLanRoute? = if (isPrivateDest) {
            EdgeFieldTransport.selectPrivateLanRoute(pinnedNormObj, binding, allowWifiGatewayRoute = true).first
        } else {
            if (pinnedNorm !in effectivePolicy.testAllowLoopbackHosts && binding.isVpnLockdown()) {
                throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown blocks direct UDP binding")
            }
            null
        }

        return withContext(ioDispatcher) {
            var sock: DatagramSocket? = null
            val closeSock = { runCatching { sock?.close() }; Unit }
            val unregisterNet = binding.registerCancelable(closeSock)
            val sendStart = System.nanoTime()
            try {
                withCancellableClose(onClose = closeSock) {
                    ensureAlive(binding, effectiveDeadlineMs, nowMs)
                    val created = try {
                        when (udpLanRoute) {
                            EdgeFieldTransport.PrivateLanRoute.HOTSPOT -> binding.createHotspotDatagramSocket(pinnedNormObj.family)
                            EdgeFieldTransport.PrivateLanRoute.WIFI -> DatagramSocket().also { s ->
                                sock = s
                                binding.bindWifiDatagramSocket(s)
                            }
                            null -> DatagramSocket().also { s ->
                                sock = s
                                binding.bindDatagramSocket(s)
                            }
                        }
                    } catch (e: EdgeException) {
                        throw e
                    } catch (t: Throwable) {
                        if (isVpnLockdownFailure(t)) {
                            throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown refused physical Wi-Fi UDP bind")
                        }
                        throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "UDP bind failed: ${t.javaClass.simpleName}")
                    }
                    sock = created

                    created.send(DatagramPacket(payload, payload.size, pinnedAddr, target.port))

                    if (maxResponseBytes == 0) {
                        return@withCancellableClose buildJsonObject {
                            put("status", JsonPrimitive("sent"))
                            put("connectedIp", JsonPrimitive(pinnedNorm))
                            put("port", JsonPrimitive(target.port))
                            put("rttMs", JsonPrimitive(elapsedMs(sendStart)))
                            put("receivedBase64", JsonNull)
                            put("peerIp", JsonNull)
                            put("peerPort", JsonNull)
                        }
                    }

                    val remMs = remainingMs(readTimeoutMs, effectiveDeadlineMs, nowMs)
                    created.soTimeout = remMs
                    val recvBuf = ByteArray(maxResponseBytes)
                    val recvPkt = DatagramPacket(recvBuf, recvBuf.size)
                    try {
                        created.receive(recvPkt)
                    } catch (_: SocketTimeoutException) {
                        currentCoroutineContext().ensureActive()
                        return@withCancellableClose buildJsonObject {
                            put("status", JsonPrimitive("timeout"))
                            put("connectedIp", JsonPrimitive(pinnedNorm))
                            put("port", JsonPrimitive(target.port))
                            put("rttMs", JsonPrimitive(elapsedMs(sendStart)))
                            put("receivedBase64", JsonNull)
                            put("peerIp", JsonNull)
                            put("peerPort", JsonNull)
                        }
                    } catch (_: PortUnreachableException) {
                        return@withCancellableClose buildJsonObject {
                            put("status", JsonPrimitive("unreachable"))
                            put("connectedIp", JsonPrimitive(pinnedNorm))
                            put("port", JsonPrimitive(target.port))
                            put("rttMs", JsonPrimitive(elapsedMs(sendStart)))
                            put("receivedBase64", JsonNull)
                            put("peerIp", JsonNull)
                            put("peerPort", JsonNull)
                        }
                    } catch (_: NoRouteToHostException) {
                        return@withCancellableClose buildJsonObject {
                            put("status", JsonPrimitive("unreachable"))
                            put("connectedIp", JsonPrimitive(pinnedNorm))
                            put("port", JsonPrimitive(target.port))
                            put("rttMs", JsonPrimitive(elapsedMs(sendStart)))
                            put("receivedBase64", JsonNull)
                            put("peerIp", JsonNull)
                            put("peerPort", JsonNull)
                        }
                    } catch (_: SecurityException) {
                        return@withCancellableClose buildJsonObject {
                            put("status", JsonPrimitive("perm_denied"))
                            put("connectedIp", JsonPrimitive(pinnedNorm))
                            put("port", JsonPrimitive(target.port))
                            put("rttMs", JsonPrimitive(elapsedMs(sendStart)))
                            put("receivedBase64", JsonNull)
                            put("peerIp", JsonNull)
                            put("peerPort", JsonNull)
                        }
                    }

                    val slice = recvBuf.copyOf(recvPkt.length)
                    val redactedB64 = redactBytesToBase64(slice, EdgeRedactor())
                    val peerIp = recvPkt.address?.let { EdgeSsrfGuard.normalizeIp(it)?.ip }
                    val peerPort = recvPkt.port.takeIf { it in 1..65535 }

                    buildJsonObject {
                        put("status", JsonPrimitive("received"))
                        put("connectedIp", JsonPrimitive(pinnedNorm))
                        put("port", JsonPrimitive(target.port))
                        put("rttMs", JsonPrimitive(elapsedMs(sendStart)))
                        put("receivedBase64", JsonPrimitive(redactedB64))
                        put("peerIp", peerIp?.let { JsonPrimitive(it) } ?: JsonNull)
                        put("peerPort", peerPort?.let { JsonPrimitive(it) } ?: JsonNull)
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: EdgeException) {
                throw e
            } catch (t: Throwable) {
                currentCoroutineContext().ensureActive()
                val routeLost = when (udpLanRoute) {
                    EdgeFieldTransport.PrivateLanRoute.WIFI -> binding.isLost() || binding.isWifiLost()
                    EdgeFieldTransport.PrivateLanRoute.HOTSPOT -> binding.isLost() || binding.isHotspotLost()
                    null -> binding.isLost()
                }
                if (routeLost) {
                    throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost during UDP exchange")
                }
                if (isVpnLockdownFailure(t)) {
                    throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown refused physical Wi-Fi UDP")
                }
                val status = when (t) {
                    is PortUnreachableException, is NoRouteToHostException -> "unreachable"
                    is SecurityException -> "perm_denied"
                    else -> throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "UDP exchange failed: ${t.javaClass.simpleName}", targetUnreachable = !binding.isLost())
                }
                buildJsonObject {
                    put("status", JsonPrimitive(status))
                    put("connectedIp", JsonPrimitive(pinnedNorm))
                    put("port", JsonPrimitive(target.port))
                    put("rttMs", JsonPrimitive(elapsedMs(sendStart)))
                    put("receivedBase64", JsonNull)
                    put("peerIp", JsonNull)
                    put("peerPort", JsonNull)
                }
            } finally {
                closeSock()
                unregisterNet()
            }
        }
    }

    // =========================================================================
    // Shared helpers
    // =========================================================================

    /**
     * Immediately invokes [onClose] when the enclosing coroutine is cancelled — even while [block] is parked in
     * synchronous Java `Socket`/`DatagramSocket` I/O — guaranteeing instant unblock and 0 leaked FDs (#7852).
     */
    private suspend fun <T> withCancellableClose(
        onClose: () -> Unit,
        block: suspend () -> T,
    ): T = coroutineScope {
        val watcher = launch(start = CoroutineStart.UNDISPATCHED) {
            try {
                awaitCancellation()
            } finally {
                onClose()
            }
        }
        try {
            block()
        } finally {
            watcher.cancel()
            onClose()
        }
    }

    private fun createBoundSocket(factory: SocketFactory): Socket {
        return try {
            EdgeFieldTransport.createDirectSocket(factory)
        } catch (e: EdgeException) {
            throw e
        } catch (t: Throwable) {
            if (isVpnLockdownFailure(t)) {
                throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown refused physical Wi-Fi socket binding")
            }
            throw t
        }
    }

    internal fun isVpnLockdownFailure(t: Throwable): Boolean {
        var cur: Throwable? = t
        while (cur != null) {
            if (cur is EdgeException && cur.code == EdgeErrorCode.EDGE_VPN_LOCKDOWN) return true
            if (cur is SecurityException) return true
            val msg = cur.message?.lowercase().orEmpty()
            if ("eperm" in msg || "operation not permitted" in msg) return true
            cur = cur.cause
        }
        return false
    }

    private fun mapConnectErrorStatus(t: Throwable): String {
        if (t is SocketTimeoutException) return "timeout"
        if (t is NoRouteToHostException) return "unreachable"
        if (t is SecurityException) return "perm_denied"
        val msg = t.message?.lowercase().orEmpty()
        return when {
            t is ConnectException && ("refused" in msg || "econnrefused" in msg) -> "refused"
            "timed out" in msg || "timeout" in msg -> "timeout"
            "unreachable" in msg || "enetunreach" in msg || "ehostunreach" in msg -> "unreachable"
            "eacces" in msg || "permission denied" in msg -> "perm_denied"
            t is ConnectException -> "refused"
            else -> "error"
        }
    }

    private fun verifyPeer(socket: Socket, expectedIp: String, expectedPort: Int, binding: EdgeNetworkBinding) {
        if (binding.isLost()) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost after connect")
        }
        val actualIp = socket.inetAddress?.let { EdgeSsrfGuard.normalizeIp(it)?.ip }
        if (actualIp != expectedIp || socket.port != expectedPort) {
            throw EdgeException(EdgeErrorCode.EDGE_SSRF_BLOCKED, "connected peer IP/port mismatch")
        }
    }

    private fun ensureAlive(binding: EdgeNetworkBinding, deadlineMs: Long, nowMs: () -> Long) {
        if (binding.isLost()) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost")
        }
        if (nowMs() >= deadlineMs) {
            throw EdgeException(EdgeErrorCode.EDGE_EXPIRED, "execution deadline exceeded")
        }
    }

    private fun remainingMs(requestedMs: Int, deadlineMs: Long, nowMs: () -> Long): Int {
        val left = deadlineMs - nowMs()
        if (left <= 0L) throw EdgeException(EdgeErrorCode.EDGE_EXPIRED, "execution deadline exceeded")
        return minOf(requestedMs.toLong(), left).coerceAtLeast(1L).toInt()
    }

    private fun readExactBytes(stream: java.io.InputStream, count: Int): ByteArray {
        val out = ByteArray(count)
        var pos = 0
        while (pos < count) {
            val n = stream.read(out, pos, count - pos)
            if (n < 0) throw EOFException("unexpected EOF")
            pos += n
        }
        return out
    }

    private fun redactBytesToBase64(bytes: ByteArray, redactor: EdgeRedactor): String {
        if (bytes.isEmpty()) return ""
        val hasNul = bytes.any { it == 0.toByte() }
        if (!hasNul) {
            val decoded = try {
                Charsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                    .decode(ByteBuffer.wrap(bytes))
                    .toString()
            } catch (_: Exception) {
                null
            }
            if (decoded != null) {
                val res = redactor.redactText(decoded)
                if (res !is EdgeRedactor.Outcome.Ok) {
                    throw EdgeException(EdgeErrorCode.EDGE_WITHHELD, "received payload withheld by redactor")
                }
                return Base64.getEncoder().encodeToString(res.value.toByteArray(Charsets.UTF_8))
            }
        }
        if (redactor.hasInjectedSecrets) {
            throw EdgeException(EdgeErrorCode.EDGE_WITHHELD, "binary payload withheld when secrets present")
        }
        return Base64.getEncoder().encodeToString(bytes)
    }

    private fun decodeStrictBase64(raw: String): ByteArray = try {
        Base64.getDecoder().decode(raw)
    } catch (_: Exception) {
        throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "invalid base64 payload")
    }

    private fun containsSubarray(haystack: ByteArray, needle: ByteArray): Boolean {
        if (needle.isEmpty() || needle.size > haystack.size) return false
        outer@ for (i in 0..(haystack.size - needle.size)) {
            for (j in needle.indices) {
                if (haystack[i + j] != needle[j]) continue@outer
            }
            return true
        }
        return false
    }

    private fun rejectUnknownKeys(obj: JsonObject, allowed: Set<String>, context: String) {
        for (k in obj.keys) {
            if (k !in allowed) {
                throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "unknown parameter '$k' for $context")
            }
        }
    }

    private fun requireString(obj: JsonObject, key: String, minLen: Int, maxLen: Int): String {
        val p = obj[key] as? JsonPrimitive
        if (p == null || !p.isString) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "missing string parameter '$key'")
        }
        val v = p.content
        if (v.length < minLen || v.length > maxLen) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "parameter '$key' length out of range")
        }
        return v
    }

    private fun optionalString(obj: JsonObject, key: String, minLen: Int, maxLen: Int): String? {
        val el: JsonElement = obj[key] ?: return null
        if (el is JsonNull) return null
        val p = el as? JsonPrimitive
        if (p == null || !p.isString) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "parameter '$key' must be a string")
        }
        val v = p.content
        if (v.length < minLen || v.length > maxLen) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "parameter '$key' length out of range")
        }
        return v
    }

    private fun requireInt(obj: JsonObject, key: String, min: Int, max: Int): Int {
        return optionalInt(obj, key, min, max)
            ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "missing integer parameter '$key'")
    }

    private fun optionalInt(obj: JsonObject, key: String, min: Int, max: Int): Int? {
        val el: JsonElement = obj[key] ?: return null
        if (el is JsonNull) return null
        val p = el as? JsonPrimitive
        if (p == null || p.isString) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "parameter '$key' must be an integer")
        }
        val v = p.intOrNull
            ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "parameter '$key' must be an integer")
        if (v !in min..max) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "parameter '$key' out of range ($min..$max)")
        }
        return v
    }

    private fun optionalBool(obj: JsonObject, key: String): Boolean? {
        val el: JsonElement = obj[key] ?: return null
        if (el is JsonNull) return null
        val p = el as? JsonPrimitive
        if (p == null || p.isString) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "parameter '$key' must be a boolean")
        }
        return p.booleanOrNull
            ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "parameter '$key' must be a boolean")
    }

    private fun elapsedMs(startNano: Long): Long =
        ((System.nanoTime() - startNano) / 1_000_000L).coerceAtLeast(0L)
}

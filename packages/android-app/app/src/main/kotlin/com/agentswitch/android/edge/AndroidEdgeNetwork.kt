package com.agentswitch.android.edge

import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.system.ErrnoException
import android.system.OsConstants
import androidx.core.content.ContextCompat
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeErrorCode
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeSsrfGuard
import com.agentswitch.kit.edge.EdgeWifiInfo
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.SocketFactory
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject

/**
 * Isolated single-`Network` on-site binding & `targetSdk 36/37` local-network permission observer for Android Edge
 * (`docs/edge-tools-v0.md §2.3, §3.2`, `Edge-v1a-Contract-7846.md §2.1`).
 *
 * - Strictly binds DNS (`network.getAllByName`) and sockets (`network.socketFactory`) to ONE selected `android.net.Network`.
 * - Tracks the active physical `TRANSPORT_WIFI` `Network` independently so private LAN probes bind directly to physical
 *   Wi-Fi (bypassing VPN/Fake-IP) and detect OS VPN Lockdown (`EPERM`/`SecurityException` -> `edge_vpn_lockdown`).
 * - Tracks `onLost(network)` on both the bound network and physical Wi-Fi so field execution aborts immediately with 0
 *   leaked sockets/FDs (NEVER falling back to default routing).
 * - `observeNetPath()` reads ONLY existing `ConnectivityManager` state (ZERO implicit probing, ZERO SSID/BSSID/MAC,
 *   ZERO Location permission; excludes Fake-IP `198.18.0.0/15`).
 */
class AndroidEdgeNetwork(
    context: Context,
    private val onNetworkEpochChanged: () -> Unit = {},
) {
    private val appContext = context.applicationContext
    private val connectivity: ConnectivityManager? = appContext.getSystemService(ConnectivityManager::class.java)

    private val lock = Any()
    private var preferredNetworkHandle: Long? = null
    private var currentNetwork: Network? = null
    private var currentWifiNetwork: Network? = null
    private var currentBinding: BoundAndroidNetwork? = null
    private var currentEpoch: String? = null
    private var callbackRegistered = false
    private var userDeniedLocalNetwork = false

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            refreshSelection()
        }

        override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
            refreshSelection()
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            refreshSelection()
        }

        override fun onLost(network: Network) {
            val notify: Boolean
            synchronized(lock) {
                if (currentNetwork == network) {
                    currentBinding?.markLost()
                    currentNetwork = null
                    currentBinding = null
                }
                if (currentWifiNetwork == network) {
                    currentBinding?.markWifiLost()
                    currentWifiNetwork = null
                }
                val prevEpoch = currentEpoch
                updateSelectionLocked()
                notify = prevEpoch != currentEpoch
            }
            if (notify) onNetworkEpochChanged()
        }
    }

    fun startMonitoring() {
        val cm = connectivity ?: return
        synchronized(lock) {
            if (callbackRegistered) return
            val req = NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
                .build()
            runCatching {
                cm.registerNetworkCallback(req, callback)
                callbackRegistered = true
            }
            updateSelectionLocked()
        }
    }

    fun stopMonitoring() {
        val cm = connectivity ?: return
        synchronized(lock) {
            if (!callbackRegistered) return
            runCatching { cm.unregisterNetworkCallback(callback) }
            callbackRegistered = false
            currentBinding?.markLost()
            currentBinding?.markWifiLost()
            currentBinding = null
            currentNetwork = null
            currentWifiNetwork = null
            currentEpoch = null
        }
    }

    fun markLocalNetworkPermissionDenied(denied: Boolean) {
        userDeniedLocalNetwork = denied
    }

    fun currentBinding(): EdgeNetworkBinding? {
        synchronized(lock) {
            if (currentBinding == null || currentBinding?.isLost() == true) {
                updateSelectionLocked()
            }
            return currentBinding
        }
    }

    private fun currentLocalNetworkPermission(): String {
        val targetSdk = appContext.applicationInfo?.targetSdkVersion ?: 36
        val granted = if (Build.VERSION.SDK_INT >= 37 && targetSdk >= 37) {
            ContextCompat.checkSelfPermission(appContext, PERMISSION_ACCESS_LOCAL_NETWORK) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        return evaluateLocalNetworkPermission(
            sdkInt = Build.VERSION.SDK_INT,
            targetSdk = targetSdk,
            permissionGranted = granted,
            permanentlyDenied = userDeniedLocalNetwork,
        )
    }

    /** Compute `(mobile.net.path availability, local-network capabilities availability)` for registration (#6783). */
    fun runtimeAvailabilities(): Pair<EdgeRuntimeAvailability, EdgeRuntimeAvailability> {
        val cm = connectivity
        val binding: EdgeNetworkBinding?
        val chosenNet: Network?
        val pinnedHandle: Long?
        synchronized(lock) {
            if (currentBinding == null || currentBinding?.isLost() == true) {
                updateSelectionLocked()
            }
            binding = currentBinding
            chosenNet = currentNetwork
            pinnedHandle = preferredNetworkHandle
        }
        val selectedMissing = pinnedHandle != null && binding == null
        val pathAvail = when {
            binding != null -> EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
            selectedMissing -> EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "selected_network_unavailable")
            else -> EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "no_active_network")
        }
        val caps = if (cm != null && chosenNet != null) runCatching { cm.getNetworkCapabilities(chosenNet) }.getOrNull() else null
        val isVpnOnly = caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        val isLanCapable = caps == null || (!isVpnOnly &&
            (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)))
        val targetSdk = appContext.applicationInfo?.targetSdkVersion ?: 36
        val granted = if (Build.VERSION.SDK_INT >= 37 && targetSdk >= 37) {
            ContextCompat.checkSelfPermission(appContext, PERMISSION_ACCESS_LOCAL_NETWORK) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        val localAvail = when {
            selectedMissing -> EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "selected_network_unavailable")
            binding != null && isVpnOnly -> EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "vpn_only_network")
            binding != null && !isLanCapable -> EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "no_lan_network")
            else -> EdgeCapabilities.evaluateLocalNetworkAvailability(
                sdkInt = Build.VERSION.SDK_INT,
                targetSdk = targetSdk,
                permissionGranted = granted,
                permanentlyDenied = userDeniedLocalNetwork,
                hasActiveNetwork = binding != null,
            )
        }
        return pathAvail to localAvail
    }

    private fun refreshSelection() {
        val changed: Boolean
        synchronized(lock) {
            val prevEpoch = currentEpoch
            updateSelectionLocked()
            changed = prevEpoch != currentEpoch
        }
        if (changed) onNetworkEpochChanged()
    }

    private fun updateSelectionLocked() {
        val cm = connectivity ?: return
        val chosen = selectFieldNetwork(cm)
        val wifiNet = selectPhysicalWifiNetwork(cm)
        if (chosen == null) {
            currentBinding?.markLost()
            currentBinding?.markWifiLost()
            currentNetwork = null
            currentWifiNetwork = null
            currentBinding = null
            currentEpoch = null
            return
        }
        val caps = runCatching { cm.getNetworkCapabilities(chosen) }.getOrNull()
        val links = runCatching { cm.getLinkProperties(chosen) }.getOrNull()
        val wifiLinks = wifiNet?.takeIf { it != chosen }?.let { runCatching { cm.getLinkProperties(it) }.getOrNull() }
        val nextEpoch = computeNetworkEpoch(chosen, caps, links, wifiNet, wifiLinks)
        val wifiChanged = currentWifiNetwork != wifiNet
        if (currentNetwork != chosen || wifiChanged || currentEpoch != nextEpoch || currentBinding?.isLost() == true) {
            // Mark the previous binding lost even when the SAME Network object changes epoch (#6700).
            currentBinding?.markLost()
            if (wifiChanged) currentBinding?.markWifiLost()
            currentNetwork = chosen
            currentWifiNetwork = wifiNet
            currentEpoch = nextEpoch
            currentBinding = BoundAndroidNetwork(
                cm = cm,
                network = chosen,
                wifiNetwork = wifiNet,
                networkEpoch = nextEpoch,
                permissionProvider = { currentLocalNetworkPermission() },
            )
        }
    }

    /** Explicitly select one candidate field Wi-Fi/Ethernet network handle when multiple exist (#6706). */
    fun selectFieldNetworkHandle(handle: Long?) {
        val changed: Boolean
        synchronized(lock) {
            preferredNetworkHandle = handle
            val prevEpoch = currentEpoch
            updateSelectionLocked()
            changed = prevEpoch != currentEpoch
        }
        if (changed) onNetworkEpochChanged()
    }

    /** Candidate non-VPN Wi-Fi/Ethernet field networks currently visible to ConnectivityManager (#6706). */
    fun candidateFieldNetworks(): List<Pair<Long, String>> {
        val cm = connectivity ?: return emptyList()
        @Suppress("DEPRECATION")
        return runCatching { cm.allNetworks }.getOrNull().orEmpty().mapNotNull { net ->
            val caps = runCatching { cm.getNetworkCapabilities(net) }.getOrNull() ?: return@mapNotNull null
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return@mapNotNull null
            if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) && !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) return@mapNotNull null
            val iface = runCatching { cm.getLinkProperties(net)?.interfaceName }.getOrNull() ?: transportLabel(caps)
            net.networkHandle to "${transportLabel(caps)} ($iface)"
        }
    }

    /**
     * Prefer an explicit non-VPN Wi-Fi/Ethernet field network FIRST — even when cellular is the default active network
     * alongside a no-internet field Wi-Fi (#6706). Respects explicit [preferredNetworkHandle] when multiple exist.
     */
    private fun selectFieldNetwork(cm: ConnectivityManager): Network? {
        @Suppress("DEPRECATION")
        val all = runCatching { cm.allNetworks }.getOrNull().orEmpty()
        val lanCandidates = all.filter { net ->
            val caps = runCatching { cm.getNetworkCapabilities(net) }.getOrNull() ?: return@filter false
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
                (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))
        }
        preferredNetworkHandle?.let { handle ->
            // Explicit pinned selection stays unavailable when disconnected; NEVER silently fall back to Wi-Fi/cellular/VPN (#6783).
            return lanCandidates.firstOrNull { it.networkHandle == handle }
        }
        if (lanCandidates.isNotEmpty()) return lanCandidates.first()
        return runCatching { cm.activeNetwork }.getOrNull()
    }

    /** Active non-VPN physical `TRANSPORT_WIFI` `Network` for LAN Wi-Fi binding & `mobile.net.path` (`wifi`). */
    private fun selectPhysicalWifiNetwork(cm: ConnectivityManager): Network? {
        @Suppress("DEPRECATION")
        val all = runCatching { cm.allNetworks }.getOrNull().orEmpty()
        val wifiCandidates = all.filter { net ->
            val caps = runCatching { cm.getNetworkCapabilities(net) }.getOrNull() ?: return@filter false
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
        }
        preferredNetworkHandle?.let { handle ->
            return wifiCandidates.firstOrNull { it.networkHandle == handle }
        }
        return wifiCandidates.firstOrNull()
    }

    private fun computeNetworkEpoch(
        network: Network,
        caps: NetworkCapabilities?,
        links: LinkProperties?,
        wifiNetwork: Network? = null,
        wifiLinks: LinkProperties? = null,
    ): String {
        val transport = transportLabel(caps)
        val iface = links?.interfaceName.orEmpty()
        val addrs = links?.linkAddresses
            ?.mapNotNull { la -> EdgeSsrfGuard.normalizeIp(la.address)?.let { "${it.ip}/${la.prefixLength}" } }
            ?.sorted()
            ?.joinToString(",")
            .orEmpty()
        val wifiPart = if (wifiNetwork != null && wifiNetwork != network) {
            val wAddrs = wifiLinks?.linkAddresses
                ?.mapNotNull { la -> EdgeSsrfGuard.normalizeIp(la.address)?.let { "${it.ip}/${la.prefixLength}" } }
                ?.sorted()
                ?.joinToString(",")
                .orEmpty()
            "|wifi:${wifiNetwork.networkHandle}:${wifiLinks?.interfaceName.orEmpty()}:$wAddrs"
        } else {
            ""
        }
        val digest = EdgeCanonicalJson.sha256Hex("${network.networkHandle}|$transport|$iface|$addrs$wifiPart").take(16)
        return "net:$transport:$digest"
    }

    private class BoundAndroidNetwork(
        private val cm: ConnectivityManager,
        private val network: Network,
        private val wifiNetwork: Network?,
        override val networkEpoch: String?,
        private val permissionProvider: () -> String,
    ) : EdgeNetworkBinding {
        private val lost = AtomicBoolean(false)
        private val wifiLost = AtomicBoolean(wifiNetwork == null)
        private val vpnLockdownObserved = AtomicBoolean(false)
        private val cancelables = LinkedHashSet<() -> Unit>()

        fun markLost() {
            lost.set(true)
            cancelAll()
        }

        fun markWifiLost() {
            wifiLost.set(true)
            cancelAll()
        }

        private fun cancelAll() {
            val toCancel = synchronized(cancelables) {
                cancelables.toList().also { cancelables.clear() }
            }
            for (c in toCancel) runCatching { c() }
        }

        override fun registerCancelable(cancel: () -> Unit): () -> Unit {
            if (isLost()) {
                runCatching { cancel() }
                return {}
            }
            synchronized(cancelables) {
                if (isLost()) {
                    runCatching { cancel() }
                    return {}
                }
                cancelables.add(cancel)
            }
            return {
                synchronized(cancelables) { cancelables.remove(cancel) }
            }
        }

        /** Merge OS NetworkInterface IPs AND ConnectivityManager LinkProperties IPs so Android 11+ SELinux never hides local IPs (U2). */
        override fun localInterfaceIps(): Set<String> {
            val out = LinkedHashSet(EdgeSsrfGuard.collectLocalInterfaceIps())
            runCatching { cm.getLinkProperties(network)?.linkAddresses }.getOrNull()?.forEach { la ->
                EdgeSsrfGuard.normalizeIp(la.address)?.let { out.add(it.ip) }
            }
            @Suppress("DEPRECATION")
            runCatching { cm.allNetworks }.getOrNull()?.forEach { net ->
                runCatching { cm.getLinkProperties(net)?.linkAddresses }.getOrNull()?.forEach { la ->
                    EdgeSsrfGuard.normalizeIp(la.address)?.let { out.add(it.ip) }
                }
            }
            return out
        }

        private fun createNetworkBoundSocketFactory(targetNet: Network, detectLockdown: Boolean): SocketFactory =
            object : SocketFactory() {
                override fun createSocket(): Socket {
                    val sock = Socket(Proxy.NO_PROXY)
                    try {
                        targetNet.bindSocket(sock)
                        return sock
                    } catch (e: Throwable) {
                        runCatching { sock.close() }
                        if (detectLockdown && isBindEperm(e)) {
                            vpnLockdownObserved.set(true)
                            throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown refused physical Wi-Fi socket binding")
                        }
                        throw e
                    }
                }

                override fun createSocket(host: String?, port: Int): Socket =
                    createConnected(targetNet.getByName(host), port)

                override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket =
                    createConnected(targetNet.getByName(host), port, localHost, localPort)

                override fun createSocket(host: InetAddress?, port: Int): Socket =
                    createConnected(host, port)

                override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket =
                    createConnected(address, port, localAddress, localPort)

                private fun createConnected(
                    address: InetAddress?,
                    port: Int,
                    localAddress: InetAddress? = null,
                    localPort: Int = 0,
                ): Socket {
                    val sock = createSocket()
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
            }

        private val networkIsVpn: Boolean = runCatching {
            cm.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        }.getOrDefault(false)

        override val socketFactory: SocketFactory = createNetworkBoundSocketFactory(network, detectLockdown = !networkIsVpn)

        override val wifiSocketFactory: SocketFactory? = wifiNetwork?.let { wn ->
            createNetworkBoundSocketFactory(wn, detectLockdown = true)
        }

        override fun bindWifiDatagramSocket(socket: DatagramSocket) {
            val wn = wifiNetwork
            if (wn == null || isWifiLost()) {
                throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "physical Wi-Fi interface unavailable")
            }
            try {
                wn.bindSocket(socket)
            } catch (e: Throwable) {
                if (isBindEperm(e)) {
                    vpnLockdownObserved.set(true)
                    throw EdgeException(EdgeErrorCode.EDGE_VPN_LOCKDOWN, "OS VPN lockdown refused physical Wi-Fi UDP bind")
                }
                throw e
            }
        }

        override fun bindDatagramSocket(socket: DatagramSocket) {
            if (isLost()) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost before UDP bind")
            }
            network.bindSocket(socket)
        }

        override fun resolveAll(hostname: String): List<InetAddress> {
            if (isLost()) return emptyList()
            return network.getAllByName(hostname).toList()
        }

        override fun isLost(): Boolean = lost.get()

        override fun isWifiLost(): Boolean = lost.get() || wifiLost.get()

        override fun isVpnLockdown(): Boolean = vpnLockdownObserved.get()

        override fun networkTransport(): String {
            val caps = runCatching { cm.getNetworkCapabilities(network) }.getOrNull()
            return transportLabel(caps)
        }

        override fun localNetworkPermission(): String = permissionProvider()

        override fun wifiInfo(): EdgeWifiInfo? {
            val wn = wifiNetwork ?: return null
            if (wifiLost.get()) return null
            val links = runCatching { cm.getLinkProperties(wn) }.getOrNull() ?: return null
            val vpnActive = detectVpnActive(cm, network)
            val ipv4Links = links.linkAddresses.mapNotNull { la ->
                val addr = la.address as? Inet4Address ?: return@mapNotNull null
                val host = addr.hostAddress ?: return@mapNotNull null
                host to la.prefixLength
            }
            val ipv6Addrs = links.linkAddresses.mapNotNull { la ->
                val addr = la.address as? Inet6Address ?: return@mapNotNull null
                addr.hostAddress
            }
            val gateways = links.routes.mapNotNull { route ->
                if (!route.isDefaultRoute) return@mapNotNull null
                route.gateway?.hostAddress
            }
            val dnsList = links.dnsServers.mapNotNull { it.hostAddress }
            return buildWifiInfo(
                interfaceName = links.interfaceName,
                ipv4Links = ipv4Links,
                ipv6Addrs = ipv6Addrs,
                gateways = gateways,
                dnsServers = dnsList,
                vpnActive = vpnActive,
                vpnLockdown = vpnLockdownObserved.get(),
            )
        }

        override fun observeNetPath(): JsonObject {
            val caps = runCatching { cm.getNetworkCapabilities(network) }.getOrNull()
            val links = runCatching { cm.getLinkProperties(network) }.getOrNull()
            val hasVpn = detectVpnActive(cm, network)
            val ifaces = links?.linkAddresses?.mapNotNull { la ->
                val norm = EdgeSsrfGuard.normalizeIp(la.address) ?: return@mapNotNull null
                val scope = EdgeSsrfGuard.classifyIp(norm.ip, emptySet()).name.lowercase()
                buildJsonObject {
                    put("name", JsonPrimitive(links.interfaceName ?: "unknown"))
                    put("family", JsonPrimitive(if (norm.family == 4) "IPv4" else "IPv6"))
                    put("prefixLength", JsonPrimitive(la.prefixLength))
                    put("scope", JsonPrimitive(scope))
                }
            } ?: emptyList()

            val wifi = wifiInfo()

            return buildJsonObject {
                put("transport", JsonPrimitive(transportLabel(caps)))
                put("metered", JsonPrimitive(caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) != true))
                put("validated", JsonPrimitive(caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true))
                put("hasVpn", JsonPrimitive(hasVpn))
                put("networkEpoch", networkEpoch?.let { JsonPrimitive(it) } ?: JsonNull)
                put("interfaces", JsonArray(ifaces))
                put("observedAt", JsonPrimitive(System.currentTimeMillis()))
                put("localNetworkPermission", JsonPrimitive(localNetworkPermission()))
                put("wifi", wifi?.toJson() ?: JsonNull)
            }
        }
    }

    companion object {
        const val PERMISSION_ACCESS_LOCAL_NETWORK = "android.permission.ACCESS_LOCAL_NETWORK"

        internal fun evaluateLocalNetworkPermission(
            sdkInt: Int,
            targetSdk: Int,
            permissionGranted: Boolean,
            permanentlyDenied: Boolean,
        ): String {
            if (sdkInt >= 37 && targetSdk >= 37) {
                return when {
                    permissionGranted -> "granted"
                    permanentlyDenied -> "denied"
                    else -> "undetermined"
                }
            }
            return "granted"
        }

        /**
         * Pure non-PII `EdgeWifiInfo` builder (`Edge-v1a-Contract-7846.md` §2.1):
         * - Excludes Fake-IP `198.18.0.0/15` from `ipv4`, `cidr`, `gateway`, and `dnsServers`.
         * - Excludes loopback & link-local (`169.254.0.0/16`, `fe80::/10`) from interface IP summaries.
         * - NEVER accepts or returns SSID, BSSID, MAC, or location fields.
         */
        internal fun buildWifiInfo(
            interfaceName: String?,
            ipv4Links: List<Pair<String, Int>>,
            ipv6Addrs: List<String>,
            gateways: List<String>,
            dnsServers: List<String>,
            vpnActive: Boolean,
            vpnLockdown: Boolean,
        ): EdgeWifiInfo {
            val chosenV4 = ipv4Links.firstNotNullOfOrNull { (raw, prefix) ->
                val norm = EdgeSsrfGuard.normalizeIp(raw)?.takeIf { it.family == 4 } ?: return@firstNotNullOfOrNull null
                if (EdgeSsrfGuard.isFakeIp(norm.ip)) return@firstNotNullOfOrNull null
                if (norm.ip.startsWith("127.") || norm.ip.startsWith("169.254.") || norm.ip == "0.0.0.0") return@firstNotNullOfOrNull null
                norm.ip to prefix.coerceIn(0, 32)
            }
            val ipv4 = chosenV4?.first
            val prefixLength = chosenV4?.second
            val cidr = if (ipv4 != null && prefixLength != null) EdgeSsrfGuard.ipv4SubnetCidr(ipv4, prefixLength) else null

            val cleanV6 = ipv6Addrs.mapNotNull { raw ->
                val norm = EdgeSsrfGuard.normalizeIp(raw)?.takeIf { it.family == 6 } ?: return@mapNotNull null
                val groups = norm.ip.split(':').map { it.toInt(16) }.toIntArray()
                val isAllZero = groups.all { it == 0 }
                val isLoopback = groups.take(7).all { it == 0 } && groups[7] == 1
                val isLinkLocal = (groups[0] and 0xffc0) == 0xfe80
                if (isAllZero || isLoopback || isLinkLocal) return@mapNotNull null
                EdgeSsrfGuard.formatCanonicalIpv6(groups)
            }.distinct()

            val cleanGateways = gateways.mapNotNull { raw ->
                val norm = EdgeSsrfGuard.normalizeIp(raw) ?: return@mapNotNull null
                if (EdgeSsrfGuard.isFakeIp(norm.ip)) return@mapNotNull null
                if (norm.family == 4) {
                    if (norm.ip == "0.0.0.0" || norm.ip.startsWith("127.")) return@mapNotNull null
                    norm.ip
                } else {
                    val groups = norm.ip.split(':').map { it.toInt(16) }.toIntArray()
                    if (groups.all { it == 0 }) return@mapNotNull null
                    EdgeSsrfGuard.formatCanonicalIpv6(groups)
                }
            }
            val gateway = cleanGateways.firstOrNull { '.' in it } ?: cleanGateways.firstOrNull()

            val cleanDns = dnsServers.mapNotNull { raw ->
                val norm = EdgeSsrfGuard.normalizeIp(raw) ?: return@mapNotNull null
                if (EdgeSsrfGuard.isFakeIp(norm.ip)) return@mapNotNull null
                if (norm.family == 4) {
                    if (norm.ip == "0.0.0.0") return@mapNotNull null
                    norm.ip
                } else {
                    val groups = norm.ip.split(':').map { it.toInt(16) }.toIntArray()
                    if (groups.all { it == 0 }) return@mapNotNull null
                    EdgeSsrfGuard.formatCanonicalIpv6(groups)
                }
            }.distinct()

            return EdgeWifiInfo(
                available = true,
                interfaceName = interfaceName?.takeIf { it.isNotBlank() },
                ipv4 = ipv4,
                prefixLength = prefixLength,
                cidr = cidr,
                ipv6 = cleanV6,
                gateway = gateway,
                dnsServers = cleanDns,
                vpnActive = vpnActive,
                vpnLockdown = vpnLockdown,
            )
        }

        private fun detectVpnActive(cm: ConnectivityManager, currentNet: Network): Boolean {
            val curCaps = runCatching { cm.getNetworkCapabilities(currentNet) }.getOrNull()
            if (curCaps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true) return true
            val activeCaps = runCatching { cm.activeNetwork?.let { cm.getNetworkCapabilities(it) } }.getOrNull()
            if (activeCaps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true) return true
            @Suppress("DEPRECATION")
            val all = runCatching { cm.allNetworks }.getOrNull().orEmpty()
            return all.any { net ->
                runCatching { cm.getNetworkCapabilities(net)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true }.getOrDefault(false)
            }
        }

        private fun isBindEperm(t: Throwable): Boolean {
            var cur: Throwable? = t
            while (cur != null) {
                if (cur is SecurityException) return true
                if (cur is ErrnoException && (cur.errno == OsConstants.EPERM || cur.errno == OsConstants.EACCES)) return true
                val msg = cur.message?.lowercase().orEmpty()
                if ("eperm" in msg || "operation not permitted" in msg) return true
                cur = cur.cause
            }
            return false
        }

        private fun transportLabel(caps: NetworkCapabilities?): String = when {
            caps == null -> "none"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "vpn"
            else -> "other"
        }
    }
}

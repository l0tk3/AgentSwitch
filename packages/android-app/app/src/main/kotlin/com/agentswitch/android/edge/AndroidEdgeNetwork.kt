package com.agentswitch.android.edge

import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import androidx.core.content.ContextCompat
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeSsrfGuard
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
 * (`docs/edge-tools-v0.md §2.3, §3.2`).
 *
 * - Strictly binds DNS (`network.getAllByName`) and sockets (`network.socketFactory`) to ONE selected `android.net.Network`.
 * - Tracks `onLost(network)` on that exact `Network` so field execution aborts immediately when the network drops
 *   (NEVER falling back to default routing or retrying GET/HEAD).
 * - `observeNetPath()` reads ONLY existing `ConnectivityManager` state (ZERO implicit probing, ZERO SSID/BSSID/MAC).
 * - On `targetSdk <= 36`, does NOT prematurely request `ACCESS_LOCAL_NETWORK`; on `targetSdk >= 37` (Android 17+),
 *   dynamically checks `android.permission.ACCESS_LOCAL_NETWORK` and reports `available`/`needs_user_action`/`unavailable`.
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
            currentBinding = null
            currentNetwork = null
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
        if (chosen == null) {
            currentBinding?.markLost()
            currentNetwork = null
            currentBinding = null
            currentEpoch = null
            return
        }
        val caps = runCatching { cm.getNetworkCapabilities(chosen) }.getOrNull()
        val links = runCatching { cm.getLinkProperties(chosen) }.getOrNull()
        val nextEpoch = computeNetworkEpoch(chosen, caps, links)
        if (currentNetwork != chosen || currentEpoch != nextEpoch || currentBinding?.isLost() == true) {
            // Mark the previous binding lost even when the SAME Network object changes epoch (#6700).
            currentBinding?.markLost()
            currentNetwork = chosen
            currentEpoch = nextEpoch
            currentBinding = BoundAndroidNetwork(cm, chosen, nextEpoch)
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

    private fun computeNetworkEpoch(network: Network, caps: NetworkCapabilities?, links: LinkProperties?): String {
        val transport = transportLabel(caps)
        val iface = links?.interfaceName.orEmpty()
        val addrs = links?.linkAddresses
            ?.mapNotNull { la -> EdgeSsrfGuard.normalizeIp(la.address)?.let { "${it.ip}/${la.prefixLength}" } }
            ?.sorted()
            ?.joinToString(",")
            .orEmpty()
        val digest = EdgeCanonicalJson.sha256Hex("${network.networkHandle}|$transport|$iface|$addrs").take(16)
        return "net:$transport:$digest"
    }

    private class BoundAndroidNetwork(
        private val cm: ConnectivityManager,
        private val network: Network,
        override val networkEpoch: String?,
    ) : EdgeNetworkBinding {
        private val lost = AtomicBoolean(false)
        private val cancelables = LinkedHashSet<() -> Unit>()

        fun markLost() {
            lost.set(true)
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

        /**
         * Network-pinned `SocketFactory` that ALWAYS constructs `Socket(Proxy.NO_PROXY)` before calling
         * `network.bindSocket(socket)`, guaranteeing both HTTP and raw TCP/TLS diag probes bypass system HTTP/SOCKS
         * proxies while remaining strictly bound to this `android.net.Network` (#7589).
         */
        override val socketFactory: SocketFactory = object : SocketFactory() {
            override fun createSocket(): Socket {
                val sock = Socket(Proxy.NO_PROXY)
                try {
                    network.bindSocket(sock)
                    return sock
                } catch (e: Throwable) {
                    runCatching { sock.close() }
                    throw e
                }
            }

            override fun createSocket(host: String?, port: Int): Socket =
                createConnected(network.getByName(host), port)

            override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket =
                createConnected(network.getByName(host), port, localHost, localPort)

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

        override fun resolveAll(hostname: String): List<InetAddress> {
            if (isLost()) return emptyList()
            return network.getAllByName(hostname).toList()
        }

        override fun isLost(): Boolean = lost.get()

        override fun observeNetPath(): JsonObject {
            val caps = runCatching { cm.getNetworkCapabilities(network) }.getOrNull()
            val links = runCatching { cm.getLinkProperties(network) }.getOrNull()
            val activeCaps = runCatching { cm.activeNetwork?.let { cm.getNetworkCapabilities(it) } }.getOrNull()
            val hasVpn = activeCaps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true ||
                caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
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

            return buildJsonObject {
                put("transport", JsonPrimitive(transportLabel(caps)))
                put("metered", JsonPrimitive(caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) != true))
                put("validated", JsonPrimitive(caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true))
                put("hasVpn", JsonPrimitive(hasVpn))
                put("networkEpoch", networkEpoch?.let { JsonPrimitive(it) } ?: JsonNull)
                put("interfaces", JsonArray(ifaces))
                put("observedAt", JsonPrimitive(System.currentTimeMillis()))
            }
        }
    }

    companion object {
        const val PERMISSION_ACCESS_LOCAL_NETWORK = "android.permission.ACCESS_LOCAL_NETWORK"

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

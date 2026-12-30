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

    /** Compute `(mobile.net.path availability, local-network capabilities availability)` for registration. */
    fun runtimeAvailabilities(): Pair<EdgeRuntimeAvailability, EdgeRuntimeAvailability> {
        val hasNet = currentBinding() != null
        val pathAvail = if (hasNet) {
            EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
        } else {
            EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "no_active_network")
        }
        val targetSdk = appContext.applicationInfo?.targetSdkVersion ?: 36
        val granted = if (Build.VERSION.SDK_INT >= 37 && targetSdk >= 37) {
            ContextCompat.checkSelfPermission(appContext, PERMISSION_ACCESS_LOCAL_NETWORK) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        val localAvail = EdgeCapabilities.evaluateLocalNetworkAvailability(
            sdkInt = Build.VERSION.SDK_INT,
            targetSdk = targetSdk,
            permissionGranted = granted,
            permanentlyDenied = userDeniedLocalNetwork,
            hasActiveNetwork = hasNet,
        )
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
            if (currentNetwork != chosen) currentBinding?.markLost()
            currentNetwork = chosen
            currentEpoch = nextEpoch
            currentBinding = BoundAndroidNetwork(cm, chosen, nextEpoch)
        }
    }

    /**
     * Prefer a non-VPN Wi-Fi/Ethernet network for on-site LAN execution; otherwise bind to the active network.
     * Never silently mixes multiple networks.
     */
    private fun selectFieldNetwork(cm: ConnectivityManager): Network? {
        val active = runCatching { cm.activeNetwork }.getOrNull()
        val activeCaps = active?.let { runCatching { cm.getNetworkCapabilities(it) }.getOrNull() }
        if (active != null && activeCaps != null && !activeCaps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
            return active
        }
        @Suppress("DEPRECATION")
        val nonVpnLan = runCatching { cm.allNetworks }.getOrNull()?.firstOrNull { net ->
            val caps = runCatching { cm.getNetworkCapabilities(net) }.getOrNull() ?: return@firstOrNull false
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
                (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))
        }
        return nonVpnLan ?: active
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

        fun markLost() {
            lost.set(true)
        }

        override val socketFactory: SocketFactory
            get() = network.socketFactory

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

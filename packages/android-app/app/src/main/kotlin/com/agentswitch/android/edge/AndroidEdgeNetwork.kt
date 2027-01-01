package com.agentswitch.android.edge

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.SystemClock
import android.system.ErrnoException
import android.system.OsConstants
import androidx.core.content.ContextCompat
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeErrorCode
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeHotspotInfo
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
import java.net.NetworkInterface
import java.net.Proxy
import java.net.Socket
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import javax.net.SocketFactory
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject

/**
 * Isolated single-`Network` + personal hotspot/tethering LAN binding & `targetSdk 36/37` local-network permission
 * observer for Android Edge (`docs/edge-tools-v0.md §2.3, §3.2`, `Edge-v1a-Contract-7846.md §2.1`, `#8485`, `#8515`).
 *
 * - Strictly binds DNS (`network.getAllByName`) and sockets (`network.socketFactory`) to ONE selected `android.net.Network`.
 * - Tracks the active physical `TRANSPORT_WIFI` `Network` independently so Wi-Fi LAN probes bind directly to physical
 *   Wi-Fi (bypassing VPN/Fake-IP) and detect OS VPN Lockdown (`EPERM`/`SecurityException` -> `edge_vpn_lockdown`).
 * - Scans non-VPN SoftAP/tethering interfaces (`ap*`/`swlan*`/`softap*`/`rndis*`/`usb*` and non-STA `wlan*`), hashes
 *   hotspot state into `networkEpoch`, and exposes `hotspotSocketFactory` / `createHotspotDatagramSocket` explicitly
 *   bound to the hotspot's local source IP with `Proxy.NO_PROXY` (fail-closed; NEVER falls back to default/cellular or `wifiNetwork`).
 * - Tracks `onLost(network)` and hotspot enable/disable/IP changes so field execution and jump tunnels abort
 *   immediately with 0 leaked sockets/FDs.
 * - `observeNetPath()` reads ONLY existing OS network state (ZERO implicit probing, ZERO SSID/BSSID/MAC,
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
    private var currentHotspot: EdgeHotspotInfo? = null
    private var currentBinding: BoundAndroidNetwork? = null
    private var currentEpoch: String? = null
    private var callbackRegistered = false
    private var tetherReceiverRegistered = false
    private var userDeniedLocalNetwork = false
    private val lastHotspotScanMonoMs = AtomicLong(0L)
    private val asyncHotspotRefreshPending = AtomicBoolean(false)

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            refreshSelection(forceHotspotScan = true)
        }

        override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
            refreshSelection(forceHotspotScan = true)
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            refreshSelection(forceHotspotScan = true)
        }

        override fun onLost(network: Network) {
            val notify: Boolean
            val toCancel = ArrayList<BoundAndroidNetwork>()
            synchronized(lock) {
                if (currentNetwork == network) {
                    currentBinding?.let {
                        it.markLostFlagOnly()
                        toCancel.add(it)
                    }
                    currentNetwork = null
                    currentBinding = null
                }
                if (currentWifiNetwork == network) {
                    currentBinding?.let {
                        it.markWifiLostFlagOnly()
                        toCancel.add(it)
                    }
                    currentWifiNetwork = null
                }
                val prevEpoch = currentEpoch
                updateSelectionLocked(forceHotspotScan = true, toCancel = toCancel)
                notify = prevEpoch != currentEpoch
            }
            for (b in toCancel.distinct()) b.cancelAll()
            if (notify) onNetworkEpochChanged()
        }
    }

    private val tetherReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            refreshSelection(forceHotspotScan = true)
        }
    }

    fun startMonitoring() {
        val cm = connectivity ?: return
        val toCancel = ArrayList<BoundAndroidNetwork>()
        synchronized(lock) {
            if (!callbackRegistered) {
                val req = NetworkRequest.Builder()
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
                    .build()
                runCatching {
                    cm.registerNetworkCallback(req, callback)
                    callbackRegistered = true
                }
            }
            if (!tetherReceiverRegistered) {
                val filter = IntentFilter().apply {
                    addAction(ACTION_WIFI_AP_STATE_CHANGED)
                    addAction(ACTION_TETHER_STATE_CHANGED)
                }
                runCatching {
                    ContextCompat.registerReceiver(appContext, tetherReceiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
                    tetherReceiverRegistered = true
                }
            }
            updateSelectionLocked(forceHotspotScan = true, toCancel = toCancel)
        }
        for (b in toCancel.distinct()) b.cancelAll()
    }

    fun stopMonitoring() {
        val cm = connectivity ?: return
        val prevBinding: BoundAndroidNetwork?
        synchronized(lock) {
            if (callbackRegistered) {
                runCatching { cm.unregisterNetworkCallback(callback) }
                callbackRegistered = false
            }
            if (tetherReceiverRegistered) {
                runCatching { appContext.unregisterReceiver(tetherReceiver) }
                tetherReceiverRegistered = false
            }
            prevBinding = currentBinding
            prevBinding?.markLostFlagOnly()
            prevBinding?.markWifiLostFlagOnly()
            prevBinding?.markHotspotLostFlagOnly()
            currentBinding = null
            currentNetwork = null
            currentWifiNetwork = null
            currentHotspot = null
            currentEpoch = null
        }
        prevBinding?.cancelAll()
    }

    fun markLocalNetworkPermissionDenied(denied: Boolean) {
        userDeniedLocalNetwork = denied
    }

    fun currentBinding(): EdgeNetworkBinding? {
        var epochChanged = false
        val toCancel = ArrayList<BoundAndroidNetwork>()
        val binding = synchronized(lock) {
            val nowMono = runCatching { SystemClock.elapsedRealtime() }.getOrDefault(System.nanoTime() / 1_000_000L)
            val staleHotspotScan = (nowMono - lastHotspotScanMonoMs.get()) >= HOTSPOT_RESCAN_INTERVAL_MS
            val hotspotFlagDropped = currentHotspot != null && currentBinding?.isHotspotFlagLost() == true
            if (currentBinding == null || currentBinding?.isLost() == true || hotspotFlagDropped || staleHotspotScan) {
                val prevEpoch = currentEpoch
                updateSelectionLocked(forceHotspotScan = true, toCancel = toCancel)
                epochChanged = prevEpoch != currentEpoch
            }
            currentBinding
        }
        for (b in toCancel.distinct()) b.cancelAll()
        if (epochChanged) onNetworkEpochChanged()
        return binding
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

    /** Compute `(mobile.net.path availability, field-network capabilities availability)` for registration (#6783, #8485). */
    fun runtimeAvailabilities(): Pair<EdgeRuntimeAvailability, EdgeRuntimeAvailability> {
        val cm = connectivity
        val binding: EdgeNetworkBinding?
        val chosenNet: Network?
        val hotspot: EdgeHotspotInfo?
        val pinnedHandle: Long?
        var epochChanged = false
        val toCancel = ArrayList<BoundAndroidNetwork>()
        synchronized(lock) {
            val prevEpoch = currentEpoch
            updateSelectionLocked(forceHotspotScan = true, toCancel = toCancel)
            epochChanged = prevEpoch != currentEpoch
            binding = currentBinding
            chosenNet = currentNetwork
            hotspot = currentHotspot
            pinnedHandle = preferredNetworkHandle
        }
        for (b in toCancel.distinct()) b.cancelAll()
        if (epochChanged) onNetworkEpochChanged()
        val selectedMissing = pinnedHandle != null && binding == null
        val pathAvail = when {
            binding != null -> EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
            selectedMissing -> EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "selected_network_unavailable")
            else -> EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "no_active_network")
        }
        val caps = if (cm != null && chosenNet != null) runCatching { cm.getNetworkCapabilities(chosenNet) }.getOrNull() else null
        val isVpnOnly = caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        val hasWifiOrEthernet = caps != null && !isVpnOnly &&
            (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))
        val hasCellular = caps != null && !isVpnOnly && caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
        val hasHotspot = hotspot != null && hotspot.available
        val targetSdk = appContext.applicationInfo?.targetSdkVersion ?: 36
        val granted = if (Build.VERSION.SDK_INT >= 37 && targetSdk >= 37) {
            ContextCompat.checkSelfPermission(appContext, PERMISSION_ACCESS_LOCAL_NETWORK) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        val localAvail = evaluateFieldNetworkAvailability(
            hasBinding = binding != null,
            selectedMissing = selectedMissing,
            isVpnOnly = isVpnOnly,
            hasWifiOrEthernet = hasWifiOrEthernet,
            hasCellular = hasCellular,
            hasHotspot = hasHotspot,
            sdkInt = Build.VERSION.SDK_INT,
            targetSdk = targetSdk,
            permissionGranted = granted,
            permanentlyDenied = userDeniedLocalNetwork,
        )
        return pathAvail to localAvail
    }

    private fun refreshSelection(forceHotspotScan: Boolean = false) {
        val changed: Boolean
        val toCancel = ArrayList<BoundAndroidNetwork>()
        synchronized(lock) {
            val prevEpoch = currentEpoch
            updateSelectionLocked(forceHotspotScan = forceHotspotScan, toCancel = toCancel)
            changed = prevEpoch != currentEpoch
        }
        for (b in toCancel.distinct()) b.cancelAll()
        if (changed) onNetworkEpochChanged()
    }

    private fun updateSelectionLocked(
        forceHotspotScan: Boolean = false,
        toCancel: MutableList<BoundAndroidNetwork>,
    ) {
        val cm = connectivity ?: return
        val rawChosen = selectFieldNetwork(cm)
        val wifiNet = selectPhysicalWifiNetwork(cm)
        val hotspot = if (forceHotspotScan || currentHotspot == null) {
            lastHotspotScanMonoMs.set(runCatching { SystemClock.elapsedRealtime() }.getOrDefault(System.nanoTime() / 1_000_000L))
            detectActiveHotspot(cm)
        } else {
            currentHotspot
        }

        // Never expose a VPN-only network as the upstream of an active hotspot (#8535 ②):
        // drop `chosen` to `null` (hotspot-only binding) when the only remaining upstream candidate is VPN.
        val rawChosenIsVpn = rawChosen != null && runCatching {
            cm.getNetworkCapabilities(rawChosen)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        }.getOrDefault(false)
        val hasActiveHotspot = hotspot != null && hotspot.available
        val chosen = if (shouldDropVpnUpstreamForHotspot(rawChosenIsVpn, hasActiveHotspot, preferredNetworkHandle != null)) {
            null
        } else {
            rawChosen
        }

        // Allow hotspot-only binding when no non-VPN upstream ConnectivityManager network exists and user has not pinned a missing interface.
        val allowHotspotOnly = chosen == null && preferredNetworkHandle == null && hasActiveHotspot
        if (chosen == null && !allowHotspotOnly) {
            currentBinding?.let {
                it.markLostFlagOnly()
                it.markWifiLostFlagOnly()
                it.markHotspotLostFlagOnly()
                toCancel.add(it)
            }
            currentNetwork = null
            currentWifiNetwork = null
            currentHotspot = null
            currentBinding = null
            currentEpoch = null
            return
        }

        val caps = chosen?.let { runCatching { cm.getNetworkCapabilities(it) }.getOrNull() }
        val links = chosen?.let { runCatching { cm.getLinkProperties(it) }.getOrNull() }
        val wifiLinks = wifiNet?.takeIf { it != chosen }?.let { runCatching { cm.getLinkProperties(it) }.getOrNull() }
        val nextEpoch = computeNetworkEpoch(chosen, caps, links, wifiNet, wifiLinks, hotspot)
        val wifiChanged = currentWifiNetwork != wifiNet
        val hotspotChanged = currentHotspot != hotspot
        if (currentNetwork != chosen || wifiChanged || hotspotChanged || currentEpoch != nextEpoch || currentBinding?.isLost() == true) {
            // Mark the previous binding lost even when the SAME Network object changes epoch (#6700, #8515).
            currentBinding?.let {
                it.markLostFlagOnly()
                if (wifiChanged) it.markWifiLostFlagOnly()
                if (hotspotChanged) it.markHotspotLostFlagOnly()
                toCancel.add(it)
            }
            currentNetwork = chosen
            currentWifiNetwork = wifiNet
            currentHotspot = hotspot
            currentEpoch = nextEpoch
            currentBinding = BoundAndroidNetwork(
                cm = cm,
                network = chosen,
                wifiNetwork = wifiNet,
                hotspotSnapshot = hotspot,
                networkEpoch = nextEpoch,
                permissionProvider = { currentLocalNetworkPermission() },
                hotspotVerifier = { verifyHotspotStillPresent(hotspot) },
            )
        }
    }

    /**
     * Lock-free throttled liveness verification so turning off hotspot revokes active tunnels even on ROMs that omit
     * AP broadcasts, without ever acquiring `AndroidEdgeNetwork.lock` or invoking external callbacks under caller locks.
     * On drift, clears the throttle timestamp AND triggers coalesced async epoch rotation + socket cancellation (#8535 ④, #8536).
     */
    private fun verifyHotspotStillPresent(expected: EdgeHotspotInfo?): Boolean {
        if (expected == null || !expected.available) return false
        val cm = connectivity ?: return false
        val nowMono = runCatching { SystemClock.elapsedRealtime() }.getOrDefault(System.nanoTime() / 1_000_000L)
        if ((nowMono - lastHotspotScanMonoMs.get()) < HOTSPOT_RESCAN_INTERVAL_MS) {
            return true
        }
        val live = detectActiveHotspot(cm)
        if (live == expected) {
            lastHotspotScanMonoMs.set(nowMono)
            return true
        }
        // Hotspot dropped or changed: clear throttle timestamp and schedule lock-free async epoch rotation + cancelAll()!
        lastHotspotScanMonoMs.set(0L)
        scheduleAsyncHotspotRefresh()
        return false
    }

    private fun scheduleAsyncHotspotRefresh() {
        if (!asyncHotspotRefreshPending.compareAndSet(false, true)) return
        Thread(
            {
                try {
                    refreshSelection(forceHotspotScan = true)
                } finally {
                    asyncHotspotRefreshPending.set(false)
                }
            },
            "EdgeHotspotDriftRefresh",
        ).apply { isDaemon = true }.start()
    }

    private fun detectActiveHotspot(cm: ConnectivityManager): EdgeHotspotInfo? {
        @Suppress("DEPRECATION")
        val all = runCatching { cm.allNetworks }.getOrNull().orEmpty()
        val staWifiInterfaces = LinkedHashSet<String>()
        val vpnInterfaces = LinkedHashSet<String>()
        for (net in all) {
            val caps = runCatching { cm.getNetworkCapabilities(net) }.getOrNull() ?: continue
            val iface = runCatching { cm.getLinkProperties(net)?.interfaceName }.getOrNull()?.trim()?.lowercase()
                ?.takeIf { it.isNotEmpty() } ?: continue
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                vpnInterfaces.add(iface)
            } else if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                staWifiInterfaces.add(iface)
            }
        }
        val candidates = scanSystemHotspotCandidates()
        return selectHotspotInfo(candidates, staWifiInterfaces = staWifiInterfaces, vpnInterfaces = vpnInterfaces)
    }

    /** Explicitly select one candidate field Wi-Fi/Ethernet network handle when multiple exist (#6706). */
    fun selectFieldNetworkHandle(handle: Long?) {
        val changed: Boolean
        val toCancel = ArrayList<BoundAndroidNetwork>()
        synchronized(lock) {
            preferredNetworkHandle = handle
            val prevEpoch = currentEpoch
            updateSelectionLocked(forceHotspotScan = true, toCancel = toCancel)
            changed = prevEpoch != currentEpoch
        }
        for (b in toCancel.distinct()) b.cancelAll()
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
     * Prefer an explicit non-VPN Wi-Fi/Ethernet field network FIRST, then non-VPN cellular BEFORE falling back to
     * `cm.activeNetwork` (so VPN active alongside cellular never shadows non-VPN cellular; #6706, #8535 ②).
     * Respects explicit [preferredNetworkHandle] when multiple LAN networks exist.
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
        val cellularCandidates = all.filter { net ->
            val caps = runCatching { cm.getNetworkCapabilities(net) }.getOrNull() ?: return@filter false
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) && caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
        }
        if (cellularCandidates.isNotEmpty()) return cellularCandidates.first()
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
        network: Network?,
        caps: NetworkCapabilities?,
        links: LinkProperties?,
        wifiNetwork: Network? = null,
        wifiLinks: LinkProperties? = null,
        hotspot: EdgeHotspotInfo? = null,
    ): String {
        val transport = if (network != null) transportLabel(caps) else "hotspot"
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
        return computeNetworkEpochFromParts(
            networkHandle = network?.networkHandle ?: 0L,
            transport = transport,
            iface = iface,
            addrs = addrs,
            wifiPart = wifiPart,
            hotspot = hotspot,
        )
    }

    private class BoundAndroidNetwork(
        private val cm: ConnectivityManager,
        private val network: Network?,
        private val wifiNetwork: Network?,
        private val hotspotSnapshot: EdgeHotspotInfo?,
        override val networkEpoch: String?,
        private val permissionProvider: () -> String,
        private val hotspotVerifier: () -> Boolean,
    ) : EdgeNetworkBinding {
        private val lost = AtomicBoolean(false)
        private val wifiLost = AtomicBoolean(wifiNetwork == null)
        private val hotspotLost = AtomicBoolean(hotspotSnapshot == null || !hotspotSnapshot.available)
        private val vpnLockdownObserved = AtomicBoolean(false)
        private val cancelables = LinkedHashSet<() -> Unit>()

        fun markLostFlagOnly() {
            lost.set(true)
        }

        fun markWifiLostFlagOnly() {
            wifiLost.set(true)
        }

        fun markHotspotLostFlagOnly() {
            hotspotLost.set(true)
        }

        fun isHotspotFlagLost(): Boolean = hotspotLost.get()

        fun cancelAll() {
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

        /** Merge OS NetworkInterface IPs, ConnectivityManager LinkProperties IPs, AND hotspot local IPs (U2, #8515). */
        override fun localInterfaceIps(): Set<String> {
            val out = LinkedHashSet(EdgeSsrfGuard.collectLocalInterfaceIps())
            network?.let { net ->
                runCatching { cm.getLinkProperties(net)?.linkAddresses }.getOrNull()?.forEach { la ->
                    EdgeSsrfGuard.normalizeIp(la.address)?.let { out.add(it.ip) }
                }
            }
            @Suppress("DEPRECATION")
            runCatching { cm.allNetworks }.getOrNull()?.forEach { net ->
                runCatching { cm.getLinkProperties(net)?.linkAddresses }.getOrNull()?.forEach { la ->
                    EdgeSsrfGuard.normalizeIp(la.address)?.let { out.add(it.ip) }
                }
            }
            hotspotSnapshot?.ipv4?.let { EdgeSsrfGuard.normalizeIp(it)?.let { n -> out.add(n.ip) } }
            hotspotSnapshot?.ipv6?.forEach { v6 -> EdgeSsrfGuard.normalizeIp(v6)?.let { n -> out.add(n.ip) } }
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

        private val networkIsVpn: Boolean = network != null && runCatching {
            cm.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        }.getOrDefault(false)

        override val socketFactory: SocketFactory = if (network != null) {
            createNetworkBoundSocketFactory(network, detectLockdown = !networkIsVpn)
        } else {
            object : SocketFactory() {
                private fun fail(): Nothing =
                    throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "no upstream network available on hotspot-only binding")
                override fun createSocket(): Socket = fail()
                override fun createSocket(host: String?, port: Int): Socket = fail()
                override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket = fail()
                override fun createSocket(host: InetAddress?, port: Int): Socket = fail()
                override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket = fail()
            }
        }

        override val wifiSocketFactory: SocketFactory? = wifiNetwork?.let { wn ->
            createNetworkBoundSocketFactory(wn, detectLockdown = true)
        }

        private val hotspotIpv4Factory: SocketFactory? = hotspotSnapshot?.let { hs ->
            selectHotspotSourceIp(hs, family = 4)?.let { ip ->
                createSourceIpBoundSocketFactory(ip) { isHotspotLost() }
            }
        }

        private val hotspotIpv6Factory: SocketFactory? = hotspotSnapshot?.let { hs ->
            selectHotspotSourceIp(hs, family = 6)?.let { ip ->
                createSourceIpBoundSocketFactory(ip) { isHotspotLost() }
            }
        }

        override val hotspotSocketFactory: SocketFactory? = hotspotIpv4Factory ?: hotspotIpv6Factory

        override fun hotspotSocketFactoryForFamily(family: Int): SocketFactory? = when (family) {
            4 -> hotspotIpv4Factory
            6 -> hotspotIpv6Factory
            else -> null
        }

        override fun createHotspotDatagramSocket(family: Int): DatagramSocket {
            val hs = hotspotSnapshot
            if (hs == null || isHotspotLost()) {
                throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "hotspot interface unavailable")
            }
            val localIp = selectHotspotSourceIp(hs, family)
                ?: throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "hotspot lacks matching IP family local address")
            return createSourceIpBoundDatagramSocket(localIp) { isHotspotLost() }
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
            val net = network
            if (isLost() || net == null) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost before UDP bind")
            }
            net.bindSocket(socket)
        }

        override fun resolveAll(hostname: String): List<InetAddress> {
            val net = network ?: return emptyList()
            if (isLost()) return emptyList()
            return net.getAllByName(hostname).toList()
        }

        override fun isLost(): Boolean = lost.get()

        override fun isWifiLost(): Boolean = lost.get() || wifiLost.get()

        override fun isHotspotLost(): Boolean {
            if (lost.get() || hotspotLost.get() || hotspotSnapshot == null || !hotspotSnapshot.available) return true
            if (!hotspotVerifier()) {
                hotspotLost.set(true)
                return true
            }
            return false
        }

        override fun isVpnLockdown(): Boolean = vpnLockdownObserved.get()

        override fun networkTransport(): String {
            val net = network ?: return "hotspot"
            val caps = runCatching { cm.getNetworkCapabilities(net) }.getOrNull()
            return transportLabel(caps)
        }

        override fun localNetworkPermission(): String = permissionProvider()

        override fun hotspotInfo(): EdgeHotspotInfo? =
            if (isHotspotLost()) null else hotspotSnapshot

        /**
         * Return filtered DNS servers strictly from THIS bound non-VPN `network` only (`#8535` ③).
         * NEVER reads `cm.activeNetwork` so pure-hotspot, pinned-interface, and VPN-only bindings stay strictly isolated.
         */
        override fun systemDnsServers(): List<String> {
            val net = network
            if (isLost() || net == null || networkIsVpn) return emptyList()
            val raw = runCatching { cm.getLinkProperties(net)?.dnsServers }.getOrNull()
                ?.mapNotNull { it.hostAddress }
                .orEmpty()
            return filterSystemDnsServers(raw, localInterfaceIps())
        }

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
            val caps = network?.let { runCatching { cm.getNetworkCapabilities(it) }.getOrNull() }
            val links = network?.let { runCatching { cm.getLinkProperties(it) }.getOrNull() }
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
            val hotspot = hotspotInfo()

            return buildJsonObject {
                put("transport", JsonPrimitive(if (network != null) transportLabel(caps) else "hotspot"))
                put("metered", JsonPrimitive(network != null && caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) != true))
                put("validated", JsonPrimitive(network != null && caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true))
                put("hasVpn", JsonPrimitive(hasVpn))
                put("networkEpoch", networkEpoch?.let { JsonPrimitive(it) } ?: JsonNull)
                put("interfaces", JsonArray(ifaces))
                put("observedAt", JsonPrimitive(System.currentTimeMillis()))
                put("localNetworkPermission", JsonPrimitive(localNetworkPermission()))
                put("wifi", wifi?.toJson() ?: JsonNull)
                put("hotspot", hotspot?.toJson() ?: JsonNull)
            }
        }
    }

    /** Pure, non-PII snapshot of one local OS network interface for deterministic hotspot selection tests. */
    internal data class HotspotInterfaceCandidate(
        val name: String,
        val isUp: Boolean,
        val isLoopback: Boolean,
        val isPointToPoint: Boolean,
        val ipv4Links: List<Pair<String, Int>>,
        val ipv6Addrs: List<String>,
    )

    /**
     * Pure testable broadcast-less hotspot drift state machine matching [AndroidEdgeNetwork] (`#8535` ④, `#8536`):
     * - Refreshes throttle timestamp ONLY when live hotspot still matches expected.
     * - On drift/stop, clears throttle timestamp to `0L` (zero lag on subsequent `currentBinding()`), marks the
     *   old binding lost, and triggers unified epoch rotation + cancelables + `onEpochChanged`.
     */
    internal class HotspotDriftCoordinator(
        private val nowMonoMs: () -> Long,
        private val scanHotspot: () -> EdgeHotspotInfo?,
        private val onEpochChanged: () -> Unit,
        private val rescanIntervalMs: Long = HOTSPOT_RESCAN_INTERVAL_MS,
    ) {
        private val lastScanMono = AtomicLong(0L)
        private var currentHotspot: EdgeHotspotInfo? = null
        private var currentEpoch: String = computeNetworkEpochFromParts(1L, "cellular", "rmnet0", "10.0.0.2/32", hotspot = null)
        private var hotspotFlagLost = false
        private val cancelables = LinkedHashSet<() -> Unit>()

        val epoch: String get() = currentEpoch
        val hotspot: EdgeHotspotInfo? get() = currentHotspot

        fun registerCancelable(cancel: () -> Unit) {
            cancelables.add(cancel)
        }

        fun refreshNow(): Boolean {
            val live = scanHotspot()
            lastScanMono.set(nowMonoMs())
            val nextEpoch = computeNetworkEpochFromParts(1L, "cellular", "rmnet0", "10.0.0.2/32", hotspot = live)
            val changed = live != currentHotspot || nextEpoch != currentEpoch
            if (changed) {
                currentHotspot = live
                currentEpoch = nextEpoch
                hotspotFlagLost = live == null
                val toCancel = cancelables.toList().also { cancelables.clear() }
                for (c in toCancel) runCatching { c() }
                onEpochChanged()
            }
            return changed
        }

        fun currentBindingEpoch(): String {
            val now = nowMonoMs()
            val stale = (now - lastScanMono.get()) >= rescanIntervalMs
            if (stale || (currentHotspot != null && hotspotFlagLost)) {
                refreshNow()
            }
            return currentEpoch
        }

        fun verifyHotspotStillPresent(expected: EdgeHotspotInfo?): Boolean {
            if (expected == null || !expected.available) return false
            val now = nowMonoMs()
            if ((now - lastScanMono.get()) < rescanIntervalMs) return true
            val live = scanHotspot()
            if (live == expected) {
                lastScanMono.set(now)
                return true
            }
            lastScanMono.set(0L)
            hotspotFlagLost = true
            refreshNow()
            return false
        }
    }

    companion object {
        const val PERMISSION_ACCESS_LOCAL_NETWORK = "android.permission.ACCESS_LOCAL_NETWORK"
        private const val ACTION_WIFI_AP_STATE_CHANGED = "android.net.wifi.WIFI_AP_STATE_CHANGED"
        private const val ACTION_TETHER_STATE_CHANGED = "android.net.conn.TETHER_STATE_CHANGED"
        private const val HOTSPOT_RESCAN_INTERVAL_MS = 500L

        private val EXCLUDED_INTERFACE_PREFIXES = listOf(
            "tun", "tap", "wg", "ppp", "utun", "ipsec", "xfrm", "vti",
            "lo", "rmnet", "ccmni", "clat", "v4-", "dummy", "sit", "p2p", "aware", "bt-",
        )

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
         * When the only remaining ConnectivityManager network is VPN and an active hotspot exists (with no pinned handle),
         * drop the VPN upstream so the binding stays strictly hotspot-only and never leaks VPN egress (`#8535` ②).
         */
        internal fun shouldDropVpnUpstreamForHotspot(
            rawChosenIsVpn: Boolean,
            hasActiveHotspot: Boolean,
            hasPinnedHandle: Boolean,
        ): Boolean = rawChosenIsVpn && hasActiveHotspot && !hasPinnedHandle

        /**
         * Pure runtime availability classifier for field capabilities (`#6783`, `#8485`):
         * Wi-Fi, Ethernet, Cellular, AND active Hotspot are all field-capable (`AVAILABLE`, subject to Android 17+ permission).
         * Only missing pinned interface, no active network, or VPN-only without hotspot report `UNAVAILABLE`.
         */
        internal fun evaluateFieldNetworkAvailability(
            hasBinding: Boolean,
            selectedMissing: Boolean,
            isVpnOnly: Boolean,
            hasWifiOrEthernet: Boolean,
            hasCellular: Boolean,
            hasHotspot: Boolean,
            sdkInt: Int,
            targetSdk: Int,
            permissionGranted: Boolean,
            permanentlyDenied: Boolean,
        ): EdgeRuntimeAvailability {
            if (selectedMissing) {
                return EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "selected_network_unavailable")
            }
            if (!hasBinding) {
                return EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "no_active_network")
            }
            if (isVpnOnly && !hasHotspot) {
                return EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "vpn_only_network")
            }
            val isFieldCapable = (!isVpnOnly && (hasWifiOrEthernet || hasCellular)) || hasHotspot
            if (!isFieldCapable) {
                return EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "no_lan_network")
            }
            return EdgeCapabilities.evaluateLocalNetworkAvailability(
                sdkInt = sdkInt,
                targetSdk = targetSdk,
                permissionGranted = permissionGranted,
                permanentlyDenied = permanentlyDenied,
                hasActiveNetwork = true,
            )
        }

        /**
         * Pure non-PII hotspot / tethering interface selector (`#8485`, `#8515`, `#8517`):
         * - Accepts ONLY `ap*`, `swlan*`, `softap*`, `rndis*`, `usb*`, and non-STA `wlan*` (`name !in staWifiInterfaces`).
         * - Rejects down, loopback, point-to-point, VPN (`tun*`/`wg*`/`ppp*`/`vpnInterfaces`), cellular, and any
         *   interface lacking a valid private RFC-1918 IPv4 (`prefixLength in 1..30`) or IPv6 ULA address.
         * - Excludes Fake-IP (`198.18.0.0/15`), CGNAT (`100.64.0.0/10`), loopback, link-local, and multicast.
         * - ZERO PII (never SSID, BSSID, MAC, or client list).
         */
        internal fun selectHotspotInfo(
            candidates: List<HotspotInterfaceCandidate>,
            staWifiInterfaces: Set<String> = emptySet(),
            vpnInterfaces: Set<String> = emptySet(),
        ): EdgeHotspotInfo? {
            val staLower = staWifiInterfaces.map { it.trim().lowercase() }.toSet()
            val vpnLower = vpnInterfaces.map { it.trim().lowercase() }.toSet()

            val matched = candidates.mapNotNull { cand ->
                if (!cand.isUp || cand.isLoopback || cand.isPointToPoint) return@mapNotNull null
                val rawName = cand.name.trim()
                val lower = rawName.lowercase()
                if (lower.isEmpty() || lower in vpnLower) return@mapNotNull null
                if (EXCLUDED_INTERFACE_PREFIXES.any { lower.startsWith(it) }) return@mapNotNull null

                val priority = when {
                    lower.startsWith("ap") || lower.startsWith("swlan") || lower.startsWith("softap") -> 0
                    lower.startsWith("rndis") || lower.startsWith("usb") -> 1
                    lower.startsWith("wlan") && lower !in staLower -> 2
                    else -> return@mapNotNull null
                }

                val chosenV4 = cand.ipv4Links.firstNotNullOfOrNull { (rawIp, prefix) ->
                    if (prefix !in 1..30) return@firstNotNullOfOrNull null
                    val norm = EdgeSsrfGuard.normalizeIp(rawIp)?.takeIf { it.family == 4 } ?: return@firstNotNullOfOrNull null
                    if (EdgeSsrfGuard.isFakeIp(norm.ip) || EdgeSsrfGuard.isCgnat(norm.ip)) return@firstNotNullOfOrNull null
                    if (!EdgeSsrfGuard.isPrivateRfc1918OrUla(norm.ip)) return@firstNotNullOfOrNull null
                    norm.ip to prefix
                }
                val ipv4 = chosenV4?.first
                val prefixLength = chosenV4?.second
                val cidr = if (ipv4 != null && prefixLength != null) EdgeSsrfGuard.ipv4SubnetCidr(ipv4, prefixLength) else null

                val cleanUlaV6 = cand.ipv6Addrs.mapNotNull { rawV6 ->
                    val norm = EdgeSsrfGuard.normalizeIp(rawV6)?.takeIf { it.family == 6 } ?: return@mapNotNull null
                    if (!EdgeSsrfGuard.isPrivateRfc1918OrUla(norm.ip)) return@mapNotNull null
                    val groups = norm.ip.split(':').map { it.toInt(16) }.toIntArray()
                    EdgeSsrfGuard.formatCanonicalIpv6(groups)
                }.distinct().sorted()

                if (ipv4 == null && cleanUlaV6.isEmpty()) return@mapNotNull null

                Triple(
                    priority,
                    if (ipv4 != null) 0 else 1,
                    EdgeHotspotInfo(
                        available = true,
                        interfaceName = rawName,
                        ipv4 = ipv4,
                        prefixLength = prefixLength,
                        cidr = cidr,
                        ipv6 = cleanUlaV6,
                    ),
                )
            }

            return matched
                .sortedWith(compareBy<Triple<Int, Int, EdgeHotspotInfo>>({ it.first }, { it.second }, { it.third.interfaceName.orEmpty() }))
                .firstOrNull()
                ?.third
        }

        private fun scanSystemHotspotCandidates(): List<HotspotInterfaceCandidate> {
            val out = ArrayList<HotspotInterfaceCandidate>()
            val ifaces = runCatching { NetworkInterface.getNetworkInterfaces() }.getOrNull() ?: return out
            while (ifaces.hasMoreElements()) {
                val nif = ifaces.nextElement()
                val up = runCatching { nif.isUp }.getOrDefault(false)
                val loop = runCatching { nif.isLoopback }.getOrDefault(true)
                val ptp = runCatching { nif.isPointToPoint }.getOrDefault(false)
                val v4 = ArrayList<Pair<String, Int>>()
                val v6 = ArrayList<String>()
                runCatching { nif.interfaceAddresses }.getOrNull()?.forEach { ia ->
                    val addr = ia.address ?: return@forEach
                    val host = addr.hostAddress ?: return@forEach
                    when (addr) {
                        is Inet4Address -> v4.add(host to ia.networkPrefixLength.toInt())
                        is Inet6Address -> v6.add(host)
                    }
                }
                out.add(
                    HotspotInterfaceCandidate(
                        name = nif.name.orEmpty(),
                        isUp = up,
                        isLoopback = loop,
                        isPointToPoint = ptp,
                        ipv4Links = v4,
                        ipv6Addrs = v6,
                    ),
                )
            }
            return out
        }

        internal fun selectHotspotSourceIp(hotspot: EdgeHotspotInfo, family: Int): String? = when (family) {
            4 -> hotspot.ipv4?.takeIf { it.isNotBlank() }
            6 -> hotspot.ipv6.firstOrNull { it.isNotBlank() }
            else -> null
        }

        /**
         * Create a hotspot TCP [SocketFactory] that explicitly calls `sock.bind(InetSocketAddress(localAddr, 0))` on
         * `Socket(Proxy.NO_PROXY)` and FAILS CLOSED with `EDGE_WIFI_UNAVAILABLE` if lost or bind fails (`#8517` ①).
         * NEVER falls back to default/cellular routing or `wifiNetwork`.
         */
        internal fun createSourceIpBoundSocketFactory(
            localIp: String,
            isLostCheck: () -> Boolean,
        ): SocketFactory {
            val localAddr = InetAddress.getByName(localIp)
            return object : SocketFactory() {
                override fun createSocket(): Socket {
                    if (isLostCheck()) {
                        throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "hotspot interface lost")
                    }
                    val sock = Socket(Proxy.NO_PROXY)
                    try {
                        sock.bind(InetSocketAddress(localAddr, 0))
                        return sock
                    } catch (e: Throwable) {
                        runCatching { sock.close() }
                        throw EdgeException(
                            EdgeErrorCode.EDGE_WIFI_UNAVAILABLE,
                            "hotspot local IP bind failed: ${e.javaClass.simpleName}",
                        )
                    }
                }

                override fun createSocket(host: String?, port: Int): Socket =
                    createConnected(InetAddress.getByName(host), port)

                override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket =
                    throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "custom local bind is disallowed on hotspot socket")

                override fun createSocket(host: InetAddress?, port: Int): Socket =
                    createConnected(host, port)

                override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket =
                    throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "custom local bind is disallowed on hotspot socket")

                private fun createConnected(address: InetAddress?, port: Int): Socket {
                    val sock = createSocket()
                    try {
                        sock.connect(InetSocketAddress(address, port))
                        return sock
                    } catch (e: Throwable) {
                        runCatching { sock.close() }
                        throw e
                    }
                }
            }
        }

        /**
         * Create an unbound `DatagramSocket(null)` and explicitly bind it to [localIp] on an ephemeral port;
         * fails closed with `EDGE_WIFI_UNAVAILABLE` on loss or bind failure (NEVER falls back to default/cellular).
         */
        internal fun createSourceIpBoundDatagramSocket(
            localIp: String,
            isLostCheck: () -> Boolean,
        ): DatagramSocket {
            if (isLostCheck()) {
                throw EdgeException(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, "hotspot interface lost")
            }
            val localAddr = InetAddress.getByName(localIp)
            val sock = DatagramSocket(null)
            try {
                sock.bind(InetSocketAddress(localAddr, 0))
                return sock
            } catch (e: Throwable) {
                runCatching { sock.close() }
                throw EdgeException(
                    EdgeErrorCode.EDGE_WIFI_UNAVAILABLE,
                    "hotspot UDP local IP bind failed: ${e.javaClass.simpleName}",
                )
            }
        }

        /**
         * Filter system DNS servers for `mobile.net.dns` fallback (`#8485`, `#8515`, `#8517` ③):
         * strictly strips loopback, link-local/cloud metadata, CGNAT (`100.64.0.0/10`), Fake-IP (`198.18.0.0/15`),
         * unspecified, multicast, reserved, and own interface IPs.
         */
        internal fun filterSystemDnsServers(
            rawDnsServers: List<String>,
            localIps: Set<String> = emptySet(),
        ): List<String> {
            val out = LinkedHashSet<String>()
            for (raw in rawDnsServers) {
                val trimmed = raw.trim()
                if (trimmed.isEmpty() || '%' in trimmed || EdgeSsrfGuard.hasAmbiguousIpSpelling(trimmed)) continue
                val norm = EdgeSsrfGuard.normalizeIp(trimmed) ?: continue
                if (':' in trimmed && norm.family != 6) continue
                if (EdgeSsrfGuard.isFakeIp(norm.ip) || EdgeSsrfGuard.isCgnat(norm.ip)) continue
                if (norm.ip in localIps) continue
                if (EdgeSsrfGuard.classifyIp(norm.ip, localIps) == EdgeSsrfGuard.IpClass.FORBIDDEN) continue
                val canonical = if (norm.family == 6) {
                    EdgeSsrfGuard.formatCanonicalIpv6(norm.ip.split(':').map { it.toInt(16) }.toIntArray())
                } else {
                    norm.ip
                }
                out.add(canonical)
            }
            return out.toList()
        }

        /** Pure deterministic `networkEpoch` builder including hotspot state so hotspot on/off/subnet changes rotate epoch (`#8515`). */
        internal fun computeNetworkEpochFromParts(
            networkHandle: Long,
            transport: String,
            iface: String,
            addrs: String,
            wifiPart: String = "",
            hotspot: EdgeHotspotInfo? = null,
        ): String {
            val hotspotPart = if (hotspot != null && hotspot.available) {
                val v4 = hotspot.ipv4?.let { "$it/${hotspot.prefixLength ?: 0}" }.orEmpty()
                val v6 = hotspot.ipv6.sorted().joinToString(",")
                "|hotspot:${hotspot.interfaceName.orEmpty()}:$v4:$v6"
            } else {
                ""
            }
            val digest = EdgeCanonicalJson.sha256Hex("$networkHandle|$transport|$iface|$addrs$wifiPart$hotspotPart").take(16)
            return "net:$transport:$digest"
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

        private fun detectVpnActive(cm: ConnectivityManager, currentNet: Network?): Boolean {
            val curCaps = currentNet?.let { runCatching { cm.getNetworkCapabilities(it) }.getOrNull() }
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

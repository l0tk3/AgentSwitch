package com.agentswitch.android.edge

import android.content.Context
import android.os.Build
import android.os.SystemClock
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.android.AppModel
import com.agentswitch.android.AppSettings
import com.agentswitch.android.platform.Follower
import com.agentswitch.android.platform.Notifier
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.connection.ConnectionState
import com.agentswitch.kit.edge.EdgeActivityEvent
import com.agentswitch.kit.edge.EdgeActivityLogController
import com.agentswitch.kit.edge.EdgeActivityLogEntry
import com.agentswitch.kit.edge.EdgeActivityLogStatus
import com.agentswitch.kit.edge.EdgeActivityPillController
import com.agentswitch.kit.edge.EdgeActivityPillItem
import com.agentswitch.kit.edge.EdgeActivityPillState
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeCoordinator
import com.agentswitch.kit.edge.EdgeDeviceInfo
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeGateState
import com.agentswitch.kit.edge.EdgeLocalApprovalDecisionRequest
import com.agentswitch.kit.edge.EdgeLocalPendingApproval
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgeNodeAllowList
import com.agentswitch.kit.edge.EdgeNodePermission
import com.agentswitch.kit.edge.EdgePendingJob
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeSsrfGuard
import com.agentswitch.kit.edge.EdgeStreamEvent
import com.agentswitch.kit.edge.EdgeTunnelManager
import com.agentswitch.kit.edge.EdgeTunnelSnapshot
import com.agentswitch.kit.edge.EdgeTunnelState
import com.agentswitch.kit.edge.EdgeTunnelUiItem
import com.agentswitch.kit.edge.EdgeTunnelWebSocketConnector
import com.agentswitch.kit.edge.EdgeUiSnapshot
import com.agentswitch.kit.edge.FileEdgePartitionStore
import com.agentswitch.kit.edge.MemoryEdgePartitionStore
import com.agentswitch.kit.edge.OkHttpEdgeTunnelWebSocketConnector
import com.agentswitch.kit.edge.edgeLocalApprovalDecide
import com.agentswitch.kit.edge.edgeLocalApprovalsPending
import com.agentswitch.kit.pairing.ServerProfile
import java.io.File
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Android Edge lifecycle controller bridging [EdgeCoordinator], [AndroidEdgeNetwork], [EdgeCredentialStore],
 * per-node provider-sovereign authorization ([EdgeNodeAllowList]), and isolated remote Mac local-approval polling (`#7191`).
 *
 * - Every paired Mac defaults to OFF (`edge.nodeAllowList`); upgrades from legacy `edge.enabled` stay fail-closed.
 * - Strictly requires foreground + system device unlocked + app unlocked to approve or accept new mobile jobs.
 * - Remote Mac local approvals (`/edge/local-approvals/...`) are completely isolated from mobile `EdgeCoordinator`
 *   leases/probes and work even when this phone's outgoing `mobile.*` tools for that Mac are OFF.
 */
@Stable
class AndroidEdgeController(
    context: Context?,
    private val settings: AppSettings?,
    private val scope: CoroutineScope,
    storageDir: File? = null,
    private val readSetting: (String) -> String? = { key -> settings?.string(key) },
    private val writeSetting: (String, String?) -> Unit = { key, value -> settings?.putString(key, value) },
    private val mobileDisabledRetryMs: Long = MOBILE_DISABLED_RETRY_MS,
    private val remoteLocalPollMs: Long = REMOTE_LOCAL_POLL_MS,
    private val remoteLocalDisabledBackoffMs: Long = REMOTE_LOCAL_DISABLED_BACKOFF_MS,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
    private val bootMonoMs: () -> Long = if (context != null) {
        { SystemClock.elapsedRealtime() }
    } else {
        { System.nanoTime() / 1_000_000L }
    },
    private val tunnelWsConnector: EdgeTunnelWebSocketConnector = OkHttpEdgeTunnelWebSocketConnector(),
    private val networkProviderOverride: (() -> EdgeNetworkBinding?)? = null,
    private val deviceInfoOverride: (() -> EdgeDeviceInfo?)? = null,
    private val notificationsAllowedOverride: (() -> Boolean)? = null,
) {
    private val network: AndroidEdgeNetwork? = context?.let {
        AndroidEdgeNetwork(it) {
            // Switching or losing field network invalidates cached TLS fingerprints (#6738) and active jump tunnels (§4.3).
            verifiedIdentities = emptyMap()
            tunnelManager.onNetworkChanged()
            scope.launch { coordinator.onNetworkChanged() }
        }
    }
    private val credentials: EdgeCredentialStore? = context?.let { EdgeCredentialStore(it) }
    internal val store = if (storageDir != null) FileEdgePartitionStore(storageDir) else MemoryEdgePartitionStore()

    private val allowListLock = Any()

    // Per-node allow-list keyed by normalized lowercase nodeFingerprint (fail-closed on upgrade; ignores legacy edge.enabled).
    var nodePermissions: Map<String, EdgeNodePermission> by mutableStateOf(
        EdgeNodeAllowList.decode(readSetting(KEY_NODE_ALLOW_LIST)),
    )
        private set

    /** Master Settings opt-in allowing jump tunnels and bounded public tcp_batch on cellular/public egress (`#8076`, `#8485`; default false). */
    var allowPublicTunnelEgress: Boolean by mutableStateOf(
        readSetting(KEY_ALLOW_PUBLIC_TUNNEL_EGRESS) == "true",
    )
        private set
    private val publicEgressEpochCounter = AtomicLong(0L)

    var activeNodeFingerprint: String? by mutableStateOf(null)
        private set
    var activeNodeDeviceId: String? by mutableStateOf(null)
        private set
    var activeNodeName: String? by mutableStateOf(null)
        private set
    /** True ONLY when the active Mac's mobile provider endpoints returned 403 (`edge_disabled`); never set by `/edge/local-approvals/...`. */
    var disabledByMac: Boolean by mutableStateOf(false)
        private set

    /** True iff the currently active paired Mac is authorized in this phone's per-node allow-list. */
    val enabled: Boolean
        get() {
            val fp = activeNodeFingerprint ?: return false
            val did = activeNodeDeviceId ?: return false
            return EdgeNodeAllowList.isNodeEnabled(nodePermissions, fp, did)
        }

    var snapshot: EdgeUiSnapshot by mutableStateOf(EdgeUiSnapshot())
        private set
    var tunnelSnapshot: EdgeTunnelSnapshot by mutableStateOf(EdgeTunnelSnapshot())
        private set
    /** Pure in-memory foreground Edge activity pill state (`#8338`, `#8342`); cleared on lock/background/switch/disable. */
    var activityPill: EdgeActivityPillState? by mutableStateOf(null)
        private set
    /** Pure in-memory Plan C recent 30 Edge activity records (`#8394`); zero persistence, cleared on Clear/Mac switch/disable/lock. */
    var activityLog: List<EdgeActivityLogEntry> by mutableStateOf(emptyList())
        private set
    /** Monotonic counter bumped when tapping the floating pill to scroll EdgeSettingsPage directly to Recent Activity (`#8394`). */
    var activityLogFocusRequestSeq: Long by mutableLongStateOf(0L)
        private set
    var pendingActivityLogFocus: Boolean by mutableStateOf(false)
        private set
    var activeApproval: EdgePendingJob? by mutableStateOf(null)
    var verifiedIdentities: Map<String, String> by mutableStateOf(emptyMap())
        private set
    var actionBusy: Boolean by mutableStateOf(false)
        private set
    var actionError: String? by mutableStateOf(null)
        private set

    // Isolated remote Mac local-approvals state (`/edge/local-approvals/*`; NEVER mixed with mobile EdgePendingJob/ExecLease).
    var remoteLocalApprovals: List<EdgeLocalPendingApproval> by mutableStateOf(emptyList())
        private set
    var activeRemoteLocalApproval: EdgeLocalPendingApproval? by mutableStateOf(null)
    var remoteLocalBusy: Boolean by mutableStateOf(false)
        private set
    var remoteLocalError: String? by mutableStateOf(null)
        private set
    var remoteLocalServerName: String by mutableStateOf("")
        private set
    var remoteLocalBindingEpoch: Long by mutableStateOf(0L)
        private set

    private var streamJob: Job? = null
    private var currentMacFp: String? = null
    private var currentMacDeviceId: String? = null
    private var currentApi: AgentSwitchAPI? = null
    private var unsupportedMobileApi: AgentSwitchAPI? = null
    private var revokedMobileApi: AgentSwitchAPI? = null

    private val remoteLocalEpoch = AtomicLong(0L)
    private val remoteLocalReadGen = AtomicLong(0L)
    private var remoteLocalJob: Job? = null
    private var remoteLocalApi: AgentSwitchAPI? = null
    private var remoteLocalMacFp: String? = null
    private var remoteLocalDeviceId: String? = null
    private var remoteLocalUnsupportedApi: AgentSwitchAPI? = null
    private var remoteLocalRevokedApi: AgentSwitchAPI? = null
    private val dismissedRemoteLocalIds = HashSet<String>()

    private var isForeground: Boolean = false
    private var isAppUnlocked: Boolean = true
    @Volatile
    private var pairedServerPorts: Set<Int> = emptySet()
    @Volatile
    private var boundFollower: Follower? = null
    @Volatile
    private var boundNotifier: Notifier? = null

    val isDeviceUnlocked: Boolean
        get() = credentials?.isDeviceUnlocked != false

    /** True iff notification permission is currently granted so background/screen-off keep-alive can be opted in (§1.1). */
    val canKeepTunnelAliveInBackground: Boolean
        get() = notificationsAllowedOverride?.invoke()
            ?: boundFollower?.notificationsAllowed
            ?: boundNotifier?.allowed
            ?: false

    /** Strictly in-memory reverse jump-host L4 TCP tunnel manager (`Edge-v1b-Contract-7846.md` Rev 5, `#8010`, `#8076`). */
    val tunnelManager: EdgeTunnelManager = EdgeTunnelManager(
        scope = scope,
        networkProvider = { networkProviderOverride?.invoke() ?: network?.currentBinding() },
        forbiddenPortsProvider = { EdgeSsrfGuard.DEFAULT_CONTROL_PORTS + pairedServerPorts },
        bootMonoMs = bootMonoMs,
        wsConnector = tunnelWsConnector,
        onStateChanged = { next ->
            tunnelSnapshot = next
            syncTunnelKeepAliveService(next)
        },
    ).also { mgr ->
        mgr.updateAllowPublicEgress(allowPublicTunnelEgress)
    }

    /** Toggle phone Settings master switch for cellular/public egress; turning OFF/ON bumps epoch and revokes in-flight public tunnels & tcp_batch (#8076, #8536). */
    fun updateAllowPublicTunnelEgress(on: Boolean) {
        if (allowPublicTunnelEgress == on) return
        allowPublicTunnelEgress = on
        publicEgressEpochCounter.incrementAndGet()
        writeSetting(KEY_ALLOW_PUBLIC_TUNNEL_EGRESS, if (on) "true" else "false")
        tunnelManager.updateAllowPublicEgress(on)
        coordinator.onPublicEgressChanged()
    }

    fun attachFollower(follower: Follower?) {
        boundFollower?.let { prev ->
            if (prev !== follower) {
                prev.onEdgeTunnelStopRequested = null
                prev.onEdgeTunnelServiceStateChanged = null
                prev.syncEdgeTunnel(null)
            }
        }
        boundFollower = follower
        if (follower == null) {
            tunnelManager.updateBackgroundService(false)
            return
        }
        follower.onEdgeTunnelStopRequested = { stopAllTunnels() }
        follower.onEdgeTunnelServiceStateChanged = { active ->
            tunnelManager.updateBackgroundService(active && canKeepTunnelAliveInBackground)
        }
        tunnelManager.updateBackgroundService(follower.foregroundActive && canKeepTunnelAliveInBackground)
        syncTunnelKeepAliveService(tunnelSnapshot)
    }

    fun attachNotifier(notifier: Notifier?) {
        boundNotifier = notifier
        if (!canKeepTunnelAliveInBackground) {
            boundFollower?.syncEdgeTunnel(null)
            tunnelManager.updateBackgroundService(false)
        }
    }

    private fun syncTunnelKeepAliveService(snap: EdgeTunnelSnapshot) {
        val follower = boundFollower ?: return
        // Only start/show the active keep-alive notification once at least one opted-in tunnel is truly `ACTIVE`
        // (ACCEPTED/OPENING are strictly foreground-only and never described as active; #8035).
        val activeOptedIn = snap.activeTunnels.filter { it.state == EdgeTunnelState.ACTIVE && it.keepAliveInBackground }
        if (activeOptedIn.isEmpty()) {
            follower.syncEdgeTunnel(null)
            return
        }
        if (!canKeepTunnelAliveInBackground) {
            follower.syncEdgeTunnel(null)
            tunnelManager.updateBackgroundService(false)
            return
        }
        val trulyActiveCount = snap.activeTunnels.count { it.state == EdgeTunnelState.ACTIVE }
        val stopScopeCount = snap.activeTunnels.size
        val maxExpiry = activeOptedIn.maxOf { it.expiresAt }
        follower.syncEdgeTunnel(
            Follower.EdgeTunnelNotice(
                activeCount = trulyActiveCount,
                stopCount = stopScopeCount,
                expiresAtEpochMs = maxExpiry,
            ),
        )
    }

    /** Strictly in-memory foreground activity pill state machine (`#8338`, `#8342`). */
    internal val activityPillController: EdgeActivityPillController = EdgeActivityPillController(
        scope = scope,
        nowMs = nowMs,
        onStateChanged = { next -> activityPill = next },
    )

    /** Strictly in-memory Plan C recent 30 calls log controller (`#8394`). */
    internal val activityLogController: EdgeActivityLogController = EdgeActivityLogController(
        onStateChanged = { next -> activityLog = next },
    )

    fun dismissActivityPill() {
        activityPillController.dismiss()
    }

    fun setActivityPillExpanded(expanded: Boolean) {
        activityPillController.setExpanded(expanded)
    }

    fun collapseOrDismissActivityPill() {
        activityPillController.collapseOrDismiss()
    }

    fun clearActivityLog() {
        activityLogController.clear()
    }

    private fun resetActivityLog() {
        pendingActivityLogFocus = false
        activityLogController.reset()
    }

    fun requestFocusActivityLog() {
        pendingActivityLogFocus = true
        activityLogFocusRequestSeq += 1L
    }

    fun consumeActivityLogFocusRequest(): Boolean {
        if (!pendingActivityLogFocus) return false
        pendingActivityLogFocus = false
        return true
    }

    val coordinator: EdgeCoordinator = EdgeCoordinator(
        store = store,
        networkProvider = { networkProviderOverride?.invoke() ?: network?.currentBinding() },
        availabilityProvider = {
            network?.runtimeAvailabilities()
                ?: (EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) to EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire))
        },
        credentialProvider = credentials,
        forbiddenPortsProvider = { EdgeSsrfGuard.DEFAULT_CONTROL_PORTS + pairedServerPorts },
        onPairingEpochObserved = { fp, did, serverEpoch -> handleObservedPairingEpoch(fp, did, serverEpoch) },
        autoApproveNonCredentialed = true,
        deviceInfoProvider = { deviceInfoOverride?.invoke() ?: context?.let { detectAndroidDeviceInfo(it) } },
        onTunnelStreamEvent = { api, key, event ->
            when (event) {
                is EdgeStreamEvent.TunnelOpenRequested -> {
                    tunnelManager.onTunnelOpenRequested(
                        api = api,
                        nodeFingerprint = key.nodeFingerprint,
                        pairingEpoch = key.pairingEpoch,
                        request = event.request,
                    )
                }
                is EdgeStreamEvent.TunnelClosed -> {
                    tunnelManager.onTunnelClosedFromServer(event.tunnelId, event.reason)
                }
                else -> Unit
            }
        },
        onTunnelSessionInvalidated = { reason ->
            activityPillController.reset()
            resetActivityLog()
            tunnelManager.closeAll(reason, notifyServer = false)
        },
        allowPublicEgressProvider = { allowPublicTunnelEgress },
        publicEgressEpochProvider = { publicEgressEpochCounter.get() },
        onActivityEvent = { event ->
            val curFp = activeNodeFingerprint?.let(EdgeNodeAllowList::normalizeFingerprint)
            val curEpoch = snapshot.pairingEpoch
            val eventFp = event.nodeFingerprint?.let(EdgeNodeAllowList::normalizeFingerprint)
            val sameNode = eventFp == null || (curFp != null && eventFp == curFp)
            val sameEpoch = event.pairingEpoch == null || (curEpoch != null && event.pairingEpoch == curEpoch)
            val commonAllowed = isAppUnlocked && isDeviceUnlocked && enabled && !disabledByMac && curEpoch != null && sameNode && sameEpoch
            if (commonAllowed && isForeground) {
                activityPillController.onEvent(event, nodeName = activeNodeName)
                activityLogController.onEvent(event, nodeName = activeNodeName)
            } else if (commonAllowed && event is EdgeActivityEvent.Finished && !event.preProbeDeny) {
                // Unlocked background: let ONLY already-tracked same-node/same-epoch jobs finalize in-place
                // (never start new rows or append untracked pre-probe denials while backgrounded; #8412).
                activityLogController.onFinished(
                    jobId = event.jobId,
                    capabilityId = event.capabilityId,
                    outcome = event.outcome,
                    errorCode = event.errorCode,
                    nodeName = activeNodeName,
                    atMs = event.atMs,
                    allowUntracked = false,
                )
            }
        },
        onStateChanged = { next ->
            snapshot = next
            if (next.pairingEpoch != null && disabledByMac) {
                disabledByMac = false
            }
            if (next.pairingEpoch == null) {
                activityPillController.reset()
                resetActivityLog()
                activeApproval = null
                verifiedIdentities = emptyMap()
            } else {
                // Only surface manual-approval-required jobs (credentialed, pending_device credential, or unverified QUEUED) to EdgeApprovalSheet (#7393/#7435).
                val manualPending = next.pendingJobs.filter {
                    it.state == com.agentswitch.kit.edge.EdgeExecutionState.QUEUED ||
                        (it.credentialRef.isNotBlank() && it.credentialRef != "none") ||
                        it.credentialVersion == "pending_device"
                }
                val currentId = activeApproval?.jobId
                if (currentId != null && manualPending.none { it.jobId == currentId }) {
                    activeApproval = manualPending.firstOrNull()
                } else if (currentId == null && next.canAcceptNewJob && manualPending.isNotEmpty()) {
                    activeApproval = manualPending.first()
                }
            }
        },
    )

    fun isNodeEnabled(nodeFingerprint: String, deviceId: String): Boolean =
        EdgeNodeAllowList.isNodeEnabled(nodePermissions, nodeFingerprint, deviceId)

    fun enabledNodeCount(servers: List<ServerProfile>): Int =
        servers.count { isNodeEnabled(it.fingerprint, it.deviceId) }

    /** Toggle outgoing mobile Edge Tools authorization for a specific paired Mac/PC node (`#7191`). */
    fun setNodeEnabled(nodeFingerprint: String, deviceId: String, on: Boolean, model: AppModel) {
        updateNodeEnabled(nodeFingerprint, deviceId, on)
        syncGateAndStream(model)
    }

    internal fun updateNodeEnabled(nodeFingerprint: String, deviceId: String, on: Boolean) {
        val updated = synchronized(allowListLock) {
            val next = EdgeNodeAllowList.setNodeEnabled(nodePermissions, nodeFingerprint, deviceId, on)
            nodePermissions = next
            writeSetting(KEY_NODE_ALLOW_LIST, EdgeNodeAllowList.encode(next))
            next
        }
        val norm = EdgeNodeAllowList.normalizeFingerprint(nodeFingerprint)
        val isActive = activeNodeFingerprint?.let(EdgeNodeAllowList::normalizeFingerprint) == norm
        if (isActive) {
            disabledByMac = false
            unsupportedMobileApi = null
            revokedMobileApi = null
            if (!on) {
                activityPillController.reset()
                resetActivityLog()
                tunnelManager.closeAll("edge_disabled", notifyServer = true)
                stopStream()
                network?.stopMonitoring()
                activeApproval = null
            } else if (EdgeNodeAllowList.isNodeEnabled(updated, nodeFingerprint, deviceId)) {
                network?.startMonitoring()
                // Force a fresh stream start so prior 403/paused loop resumes immediately (#7191).
                stopStream()
            }
        }
    }

    /** Clean up allow-list entry, partitioned disk state, and live streams when forgetting a paired Mac (`#7191`/`#7239`). */
    fun forgetNode(nodeFingerprint: String) {
        val norm = EdgeNodeAllowList.normalizeFingerprint(nodeFingerprint)
        synchronized(allowListLock) {
            val next = EdgeNodeAllowList.removeNode(nodePermissions, norm)
            nodePermissions = next
            writeSetting(KEY_NODE_ALLOW_LIST, EdgeNodeAllowList.encode(next))
        }
        // Increment node purge epoch synchronously BEFORE deleting files so late in-flight callbacks cannot write back (#7239).
        if (activeNodeFingerprint?.let(EdgeNodeAllowList::normalizeFingerprint) == norm ||
            currentMacFp?.let(EdgeNodeAllowList::normalizeFingerprint) == norm
        ) {
            activityPillController.reset()
            resetActivityLog()
        }
        tunnelManager.closeForNode(norm, reason = "node_forgotten")
        val purgeGen = coordinator.purgeNodeNow(norm)
        if (activeNodeFingerprint?.let(EdgeNodeAllowList::normalizeFingerprint) == norm ||
            currentMacFp?.let(EdgeNodeAllowList::normalizeFingerprint) == norm
        ) {
            disabledByMac = false
            stopStream()
            network?.stopMonitoring()
        }
        if (remoteLocalMacFp?.let(EdgeNodeAllowList::normalizeFingerprint) == norm) {
            stopRemoteLocalPolling(clearState = true)
        }
        store.clearNode(norm)
        scope.launch { coordinator.purgeNode(norm, expectedPurgeGen = purgeGen) }
    }

    /** Called by RootView / AppModel whenever foreground, lock, Mac profile, allow-list, or connection state changes. */
    fun syncGateAndStream(model: AppModel, inFrontOverride: Boolean? = null, lockedOverride: Boolean? = null) {
        syncRuntime(
            api = model.api,
            profile = model.profile,
            connected = model.connection is ConnectionState.Connected,
            inFront = inFrontOverride ?: model.inFront,
            locked = lockedOverride ?: model.locked,
            pairedPorts = model.macs.servers.mapTo(LinkedHashSet()) { it.port },
        )
    }

    internal fun syncRuntime(
        api: AgentSwitchAPI?,
        profile: ServerProfile?,
        connected: Boolean,
        inFront: Boolean,
        locked: Boolean,
        pairedPorts: Set<Int> = emptySet(),
    ) {
        pairedServerPorts = pairedPorts
        isForeground = inFront
        isAppUnlocked = !locked
        val deviceUnlocked = isDeviceUnlocked

        val nextFp = profile?.fingerprint
        val nextNormFp = nextFp?.let(EdgeNodeAllowList::normalizeFingerprint)
        val prevNormFp = activeNodeFingerprint?.let(EdgeNodeAllowList::normalizeFingerprint)
        val nextDeviceId = profile?.deviceId
        val switchedNode = (prevNormFp != null && nextNormFp != prevNormFp) ||
            (activeNodeDeviceId != null && nextDeviceId != activeNodeDeviceId)
        if (switchedNode) {
            activityPillController.reset()
            resetActivityLog()
            tunnelManager.closeAll("node_switched", notifyServer = true)
            disabledByMac = false
            unsupportedMobileApi = null
            revokedMobileApi = null
            activeApproval = null
            verifiedIdentities = emptyMap()
            actionError = null
            stopStream()
            stopRemoteLocalPolling(clearState = true)
        }

        activeNodeFingerprint = nextFp
        activeNodeDeviceId = profile?.deviceId
        activeNodeName = profile?.name

        val nodeAllowed = profile != null && isNodeEnabled(profile.fingerprint, profile.deviceId)
        val gate = EdgeGateState(
            enabled = nodeAllowed,
            isForeground = isForeground,
            isDeviceUnlocked = deviceUnlocked,
            isAppUnlocked = isAppUnlocked,
        )
        // Re-check notification permission fail-closed BEFORE gate transitions so revoked notifications cannot keep tunnels alive (§1.2).
        if (!canKeepTunnelAliveInBackground) {
            boundFollower?.syncEdgeTunnel(null)
            tunnelManager.updateBackgroundService(false)
        }
        // Synchronously gate jump tunnels BEFORE async coordinator updates so lock/background/OFF closes non-opted-in sockets immediately (§1.2).
        tunnelManager.onGateChanged(gate)
        if (!connected || api == null) {
            activityPillController.reset()
            resetActivityLog()
            tunnelManager.closeAll("disconnected", notifyServer = false)
        }
        if (!nodeAllowed || !isForeground || !isAppUnlocked || !deviceUnlocked) {
            activityPillController.reset()
        }
        if (!nodeAllowed || !isAppUnlocked || !deviceUnlocked) {
            resetActivityLog()
        }
        scope.launch { coordinator.updateGate(gate) }

        // 1) Isolated remote Mac local-approvals polling (independent of whether outgoing mobile.* is enabled!).
        syncRemoteLocalPolling(api, profile, connected, deviceUnlocked)

        // 2) Outgoing mobile Edge provider stream (strictly gated by per-node allow-list & deviceId match!).
        if (!nodeAllowed || !connected || api == null || !isForeground || !isAppUnlocked || !deviceUnlocked) {
            if (!nodeAllowed || api == null || !connected) {
                stopStream()
                if (!nodeAllowed) network?.stopMonitoring()
            }
            return
        }
        if (api === unsupportedMobileApi || api === revokedMobileApi) {
            return
        }
        val alreadyRunningSame = streamJob?.isActive == true &&
            currentApi === api &&
            currentMacFp?.let(EdgeNodeAllowList::normalizeFingerprint) == nextNormFp &&
            currentMacDeviceId == profile.deviceId
        if (alreadyRunningSame) {
            return
        }
        startStream(api, profile.fingerprint, profile.deviceId)
    }

    /** Handle Android 17 (`targetSdk >= 37`) `ACCESS_LOCAL_NETWORK` permission result & re-register capabilities (#6706, #7938, #8076). */
    fun onLocalNetworkPermissionResult(granted: Boolean, permanentlyDenied: Boolean) {
        network?.markLocalNetworkPermissionDenied(!granted && permanentlyDenied)
        if (!granted) {
            tunnelManager.onLocalNetworkPermissionDenied()
        }
        scope.launch { coordinator.onCapabilitiesChanged() }
    }

    /** Enumerate active candidate field networks (Wi-Fi/Ethernet) as `(networkHandle, label)` for multi-network selection (#6742). */
    fun candidateFieldNetworks(): List<Pair<Long, String>> =
        network?.candidateFieldNetworks().orEmpty()

    /** Pin a specific field network handle (or `null` for automatic Wi-Fi/Ethernet preference) (#6742). */
    fun selectFieldNetwork(networkHandle: Long?) {
        selectedFieldNetworkHandle = networkHandle
        network?.selectFieldNetworkHandle(networkHandle)
    }

    var selectedFieldNetworkHandle: Long? by mutableStateOf(null)
        private set

    /** Resolve concrete local credential version for approval UI display without unsealing plaintext (#6703). */
    fun resolveCredentialVersion(job: EdgePendingJob): String {
        if (job.credentialRef == "none" || job.credentialVersion != "pending_device") {
            return job.credentialVersion.ifBlank { "none" }
        }
        return credentials?.versionOf(job.credentialRef) ?: "pending_device"
    }

    fun verifyTlsIdentity(job: EdgePendingJob) {
        val origin = job.targetOrigin ?: return
        if (actionBusy || !origin.startsWith("https://")) return
        if (!snapshot.canAcceptNewJob || !isDeviceUnlocked) return
        val startedEpoch = snapshot.networkEpoch
        val startedPairing = snapshot.pairingEpoch
        scope.launch {
            actionBusy = true
            actionError = null
            try {
                // Never treat remote `job.allowApprovedPrivate` as local approval; explicit LAN literals are handled locally (#6804).
                val id = coordinator.probeTargetIdentity(origin, allowApprovedPrivate = false)
                // Cache probed identity ONLY if session, gate, and network did not change mid-probe (#6738).
                if (snapshot.canAcceptNewJob && isDeviceUnlocked &&
                    snapshot.networkEpoch == startedEpoch &&
                    snapshot.pairingEpoch == startedPairing
                ) {
                    verifiedIdentities = verifiedIdentities + (job.jobId to id)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: EdgeException) {
                actionError = e.localDetail ?: e.code.wire
            } catch (e: Exception) {
                actionError = e.message ?: e.javaClass.simpleName
            } finally {
                actionBusy = false
            }
        }
    }

    fun approve(jobId: String, grantTtlSec: Int? = null) {
        if (actionBusy) return
        scope.launch {
            actionBusy = true
            actionError = null
            try {
                coordinator.approveJob(
                    jobId = jobId,
                    scope = scope,
                    grantTtlSec = grantTtlSec,
                    confirmedTargetIdentity = verifiedIdentities[jobId],
                )
                verifiedIdentities = verifiedIdentities - jobId
                if (activeApproval?.jobId == jobId) {
                    activeApproval = snapshot.pendingJobs.firstOrNull { it.jobId != jobId }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: EdgeException) {
                actionError = e.localDetail ?: e.code.wire
            } catch (e: Exception) {
                actionError = e.message ?: e.javaClass.simpleName
            } finally {
                actionBusy = false
            }
        }
    }

    fun deny(jobId: String) {
        if (actionBusy) return
        scope.launch {
            actionBusy = true
            actionError = null
            try {
                coordinator.denyJob(jobId)
                if (activeApproval?.jobId == jobId) {
                    activeApproval = snapshot.pendingJobs.firstOrNull { it.jobId != jobId }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: EdgeException) {
                actionError = e.localDetail ?: e.code.wire
            } catch (e: Exception) {
                actionError = e.message ?: e.javaClass.simpleName
            } finally {
                actionBusy = false
            }
        }
    }

    fun dismissApprovalCard() {
        activeApproval = null
        actionError = null
    }

    /** Synchronous wake expiry check ahead of periodic timers (`ON_RESUME`, screen-on, unlock; §4.2). */
    fun onWake() {
        tunnelManager.onWake()
    }

    /**
     * Explicit foreground user approval (`Allow` button) for a pending jump tunnel (§1.1, `#8076`).
     * - Forces [keepAliveInBackground] to `false` when notification permission is not granted (fail-closed).
     * - Passes [allowPublicEgress] and [expectedPublicEgressEpoch] directly to [EdgeTunnelManager.approveTunnel] so
     *   stale UI clicks after a Settings toggle bounce are rejected rather than silently downgraded (`#8081 ①`).
     */
    fun approveTunnel(
        tunnelId: String,
        keepAliveInBackground: Boolean = false,
        allowPublicEgress: Boolean = false,
        expectedPublicEgressEpoch: Long? = null,
    ): Boolean {
        val effectiveKeepAlive = keepAliveInBackground && canKeepTunnelAliveInBackground
        return tunnelManager.approveTunnel(
            tunnelId = tunnelId,
            keepAliveInBackground = effectiveKeepAlive,
            allowPublicEgress = allowPublicEgress,
            expectedPublicEgressEpoch = expectedPublicEgressEpoch,
        )
    }

    /** Explicit foreground user denial (`Deny` button) for a pending jump tunnel (§1.1). */
    fun denyTunnel(tunnelId: String) = tunnelManager.denyTunnel(tunnelId)

    /** Explicit user `Stop` action on one active jump tunnel — closes immediately and never auto-reopens (§1.1). */
    fun stopTunnel(tunnelId: String) = tunnelManager.closeTunnel(tunnelId, reason = "user_stopped", notifyServer = true)

    /** Explicit user `Stop All` action when multiple jump tunnels are active concurrently (`#7942 ②`). */
    fun stopAllTunnels() = tunnelManager.closeAll(reason = "user_stopped", notifyServer = true)

    // -------------------------------------------------------------------------
    // Remote Mac Local Approvals (`/edge/local-approvals/*`, isolated from mobile runtime)
    // -------------------------------------------------------------------------

    fun openRemoteLocalApproval(approval: EdgeLocalPendingApproval) {
        if (remoteLocalApprovals.none { it === approval }) return
        remoteLocalError = null
        activeRemoteLocalApproval = approval
    }

    fun dismissRemoteLocalApprovalCard() {
        activeRemoteLocalApproval?.let { dismissedRemoteLocalIds.add(it.jobId) }
        activeRemoteLocalApproval = null
        remoteLocalError = null
    }

    fun decideRemoteLocalApproval(
        approval: EdgeLocalPendingApproval,
        approve: Boolean,
        allowApprovedPrivate: Boolean = false,
        grantTtlSec: Int? = null,
        expectedBindingEpoch: Long? = null,
    ) {
        if (remoteLocalBusy) return
        if (!isForeground || !isAppUnlocked || !isDeviceUnlocked) return
        val api = remoteLocalApi ?: return
        val myEpoch = remoteLocalEpoch.get()
        if (expectedBindingEpoch != null && myEpoch != expectedBindingEpoch) return
        // Require exact reference identity of the active card on THIS binding epoch (#7260/#7262/#7282/#7285).
        if (activeRemoteLocalApproval !== approval || remoteLocalApprovals.none { it === approval && it == approval }) return
        // Enforce deadline client-side BEFORE submitting remote approve (`#7257`/`#7262`).
        if (approve && approval.deadlineAt > 0L && nowMs() >= approval.deadlineAt) {
            remoteLocalError = "Approval expired"
            return
        }
        val myMacFp = remoteLocalMacFp
        val myDeviceId = remoteLocalDeviceId
        // Set busy synchronously BEFORE launch to block double-tap concurrency (#7266);
        // stopRemoteLocalPolling rotates `remoteLocalEpoch` and clears `remoteLocalBusy` on lock/switch.
        remoteLocalBusy = true
        remoteLocalError = null
        scope.launch {
            try {
                // Re-verify binding epoch, exact card identity, foreground+unlock, and expiry inside coroutine (#7260/#7262/#7282).
                if (remoteLocalEpoch.get() != myEpoch ||
                    remoteLocalApi !== api ||
                    remoteLocalMacFp != myMacFp ||
                    remoteLocalDeviceId != myDeviceId ||
                    !isForeground ||
                    !isAppUnlocked ||
                    !isDeviceUnlocked ||
                    activeRemoteLocalApproval !== approval ||
                    remoteLocalApprovals.none { it === approval && it == approval }
                ) {
                    return@launch
                }
                if (approve && approval.deadlineAt > 0L && nowMs() >= approval.deadlineAt) {
                    remoteLocalError = "Approval expired"
                    return@launch
                }
                val request = if (approve) {
                    EdgeLocalApprovalDecisionRequest(
                        decision = "approve",
                        grantTtlSec = grantTtlSec?.takeIf { it > 0 },
                        targetIdentity = approval.targetIdentity,
                        allowApprovedPrivate = allowApprovedPrivate,
                        snapshot = approval.toFrozenSnapshot(),
                    )
                } else {
                    EdgeLocalApprovalDecisionRequest(decision = "deny")
                }
                api.edgeLocalApprovalDecide(approval.jobId, request)
                if (remoteLocalEpoch.get() != myEpoch) return@launch
                // Invalidate any in-flight GET /pending started BEFORE this decision settled (#7262/#7265).
                remoteLocalReadGen.incrementAndGet()
                dismissedRemoteLocalIds.remove(approval.jobId)
                val remaining = remoteLocalApprovals.filter { it.jobId != approval.jobId }
                remoteLocalApprovals = remaining
                activeRemoteLocalApproval = remaining.firstOrNull { it.jobId !in dismissedRemoteLocalIds }
            } catch (e: CancellationException) {
                throw e
            } catch (e: APIError.Unauthorized) {
                if (remoteLocalEpoch.get() != myEpoch) return@launch
                remoteLocalReadGen.incrementAndGet()
                remoteLocalRevokedApi = api
                stopRemoteLocalPolling(clearState = true)
            } catch (e: APIError.Http) {
                if (remoteLocalEpoch.get() != myEpoch) return@launch
                when (e.status) {
                    403 -> {
                        remoteLocalReadGen.incrementAndGet()
                        remoteLocalApprovals = emptyList()
                        activeRemoteLocalApproval = null
                        remoteLocalError = null
                    }
                    404, 409 -> {
                        // Item-level 404 (`edge_not_found`) or 409 (`edge_stale_epoch`/`edge_expired`) only clears this card;
                        // ONLY GET `/edge/local-approvals/pending` 404 marks an older Daemon unsupported (#7262).
                        remoteLocalReadGen.incrementAndGet()
                        dismissedRemoteLocalIds.remove(approval.jobId)
                        val remaining = remoteLocalApprovals.filter { it.jobId != approval.jobId }
                        remoteLocalApprovals = remaining
                        activeRemoteLocalApproval = remaining.firstOrNull { it.jobId !in dismissedRemoteLocalIds }
                        remoteLocalError = null
                    }
                    else -> {
                        remoteLocalError = e.message ?: "HTTP ${e.status}"
                    }
                }
            } catch (e: Exception) {
                if (remoteLocalEpoch.get() != myEpoch) return@launch
                remoteLocalError = e.message ?: e.javaClass.simpleName
            } finally {
                if (remoteLocalEpoch.get() == myEpoch) {
                    remoteLocalBusy = false
                }
            }
        }
    }

    private fun syncRemoteLocalPolling(
        api: AgentSwitchAPI?,
        profile: ServerProfile?,
        connected: Boolean,
        deviceUnlocked: Boolean,
    ) {
        if (!connected || api == null || profile == null || !isForeground || !isAppUnlocked || !deviceUnlocked) {
            stopRemoteLocalPolling(clearState = !connected || api == null || profile == null)
            return
        }
        val normFp = EdgeNodeAllowList.normalizeFingerprint(profile.fingerprint)
        val sameTarget = remoteLocalJob?.isActive == true &&
            remoteLocalApi === api &&
            remoteLocalMacFp == normFp &&
            remoteLocalDeviceId == profile.deviceId
        if (sameTarget) return
        if (api === remoteLocalUnsupportedApi || api === remoteLocalRevokedApi) return

        val identityChanged = (remoteLocalMacFp != null && remoteLocalMacFp != normFp) ||
            (remoteLocalDeviceId != null && remoteLocalDeviceId != profile.deviceId)
        stopRemoteLocalPolling(clearState = identityChanged)
        val myEpoch = remoteLocalEpoch.incrementAndGet()
        remoteLocalBindingEpoch = myEpoch
        remoteLocalApi = api
        remoteLocalMacFp = normFp
        remoteLocalDeviceId = profile.deviceId
        remoteLocalServerName = profile.name
        remoteLocalJob = scope.launch {
            while (remoteLocalEpoch.get() == myEpoch) {
                var nextDelayMs = remoteLocalPollMs
                val myReadGen = remoteLocalReadGen.get()
                try {
                    val reply = api.edgeLocalApprovalsPending()
                    if (remoteLocalEpoch.get() != myEpoch) return@launch
                    // Discard stale pre-decision GET /pending response without stopping future polls (#7262/#7265).
                    if (remoteLocalReadGen.get() != myReadGen) {
                        delay(nextDelayMs)
                        continue
                    }
                    // Explicitly accept ONLY local PC (`providerId == "local"` & `pc.*`) approvals (#7260),
                    // preserving object reference identity across same-epoch refreshes while rebinds produce fresh instances (#7282).
                    val prevById = remoteLocalApprovals.associateBy { it.jobId }
                    val list = if (reply.enabled) {
                        reply.pending
                            .filter { it.providerId == "local" && it.capabilityId.startsWith("pc.") }
                            .map { item -> prevById[item.jobId]?.takeIf { it == item } ?: item }
                    } else {
                        emptyList()
                    }
                    if (!reply.enabled) nextDelayMs = remoteLocalDisabledBackoffMs
                    remoteLocalApprovals = list
                    val ids = list.mapTo(HashSet()) { it.jobId }
                    dismissedRemoteLocalIds.retainAll(ids)
                    val cur = activeRemoteLocalApproval
                    if (cur != null && list.none { it === cur }) {
                        activeRemoteLocalApproval = list.firstOrNull { it.jobId !in dismissedRemoteLocalIds }
                    } else if (cur == null && activeApproval == null) {
                        activeRemoteLocalApproval = list.firstOrNull { it.jobId !in dismissedRemoteLocalIds }
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: APIError.Unauthorized) {
                    if (remoteLocalEpoch.get() != myEpoch) return@launch
                    remoteLocalRevokedApi = api
                    remoteLocalApprovals = emptyList()
                    activeRemoteLocalApproval = null
                    remoteLocalError = null
                    return@launch
                } catch (e: APIError.Http) {
                    if (remoteLocalEpoch.get() != myEpoch) return@launch
                    when (e.status) {
                        404 -> {
                            // Older Daemon without `/edge/local-approvals/*`: degrade quietly without spinning.
                            remoteLocalUnsupportedApi = api
                            remoteLocalApprovals = emptyList()
                            activeRemoteLocalApproval = null
                            remoteLocalError = null
                            return@launch
                        }
                        403 -> {
                            // Either `remotePhoneApprovals == false` on Mac or phone paused: clear quietly & back off.
                            // NEVER set mobile `disabledByMac` from `/edge/local-approvals/*` (#7191).
                            remoteLocalApprovals = emptyList()
                            activeRemoteLocalApproval = null
                            remoteLocalError = null
                            nextDelayMs = remoteLocalDisabledBackoffMs
                        }
                        else -> {
                            nextDelayMs = REMOTE_LOCAL_ERROR_BACKOFF_MS
                        }
                    }
                } catch (_: Exception) {
                    nextDelayMs = REMOTE_LOCAL_ERROR_BACKOFF_MS
                }
                delay(nextDelayMs)
            }
        }
    }

    private fun stopRemoteLocalPolling(clearState: Boolean) {
        val nextEpoch = remoteLocalEpoch.incrementAndGet()
        remoteLocalBindingEpoch = nextEpoch
        remoteLocalReadGen.incrementAndGet()
        remoteLocalJob?.cancel()
        remoteLocalJob = null
        remoteLocalApi = null
        remoteLocalBusy = false
        if (clearState) {
            remoteLocalMacFp = null
            remoteLocalDeviceId = null
            remoteLocalApprovals = emptyList()
            activeRemoteLocalApproval = null
            remoteLocalError = null
            dismissedRemoteLocalIds.clear()
        }
    }

    private fun handleObservedPairingEpoch(
        nodeFingerprint: String,
        deviceId: String,
        serverPairingEpoch: String,
    ): Boolean {
        val outcome = synchronized(allowListLock) {
            when (val res = EdgeNodeAllowList.verifyOrBindPairingEpoch(nodePermissions, nodeFingerprint, deviceId, serverPairingEpoch)) {
                is EdgeNodeAllowList.PairingEpochOutcome.Allowed -> {
                    if (res.persistedChange) {
                        nodePermissions = res.entries
                        writeSetting(KEY_NODE_ALLOW_LIST, EdgeNodeAllowList.encode(res.entries))
                    }
                    res
                }
                is EdgeNodeAllowList.PairingEpochOutcome.RotatedReset -> {
                    nodePermissions = res.entries
                    writeSetting(KEY_NODE_ALLOW_LIST, EdgeNodeAllowList.encode(res.entries))
                    res
                }
                EdgeNodeAllowList.PairingEpochOutcome.NotEnabled -> res
            }
        }
        return when (outcome) {
            is EdgeNodeAllowList.PairingEpochOutcome.Allowed -> {
                disabledByMac = false
                true
            }
            is EdgeNodeAllowList.PairingEpochOutcome.RotatedReset -> {
                activityPillController.reset()
                resetActivityLog()
                tunnelManager.closeAll("pairing_epoch_rotated", notifyServer = false)
                disabledByMac = false
                streamJob?.cancel()
                streamJob = null
                currentApi = null
                currentMacFp = null
                currentMacDeviceId = null
                activeApproval = null
                verifiedIdentities = emptyMap()
                network?.stopMonitoring()
                false
            }
            EdgeNodeAllowList.PairingEpochOutcome.NotEnabled -> false
        }
    }

    /** Populate deterministic sample state for debug demo screenshots (`edgesettings`, `edgeapproval`, `edgelocalapproval`). */
    fun setDemo(screen: String?) {
        val sampleJob = DemoEdge.pendingHttpJob
        val sampleLocal = DemoEdge.pendingRemoteLocalApproval
        val macMiniFp = "ab".repeat(32)
        val macBookFp = "cd".repeat(32)
        activeNodeFingerprint = macMiniFp
        activeNodeDeviceId = "dev-preview"
        activeNodeName = "Mac mini"
        disabledByMac = false
        nodePermissions = mapOf(
            macMiniFp to EdgeNodePermission(
                enabled = true,
                deviceId = "dev-preview",
                pairingEpoch = "pe-demo-01",
                updatedAt = System.currentTimeMillis() - 60_000L,
            ),
            macBookFp to EdgeNodePermission(
                enabled = false,
                deviceId = "dev-preview-2",
                pairingEpoch = null,
                updatedAt = System.currentTimeMillis() - 120_000L,
            ),
        )
        snapshot = EdgeUiSnapshot(
            enabled = true,
            backhaulReady = "ready",
            canAcceptNewJob = true,
            pairingEpoch = "pe-demo-01",
            connectionEpoch = "conn-demo-9a2f",
            networkEpoch = "net:wifi:7c4b9e12a0f183d2",
            lastHeartbeatAt = System.currentTimeMillis() - 4_000L,
            capabilities = EdgeCapabilities.phase1Manifests(
                pathAvailability = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire),
                localNetworkAvailability = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire),
            ),
            pendingJobs = listOf(sampleJob),
            activeJobIds = emptyList(),
        )
        remoteLocalServerName = "Mac mini"
        remoteLocalApprovals = listOf(sampleLocal)
        activeApproval = if (screen == "edgeapproval") sampleJob else null
        activeRemoteLocalApproval = if (screen == "edgelocalapproval") sampleLocal else null
        tunnelSnapshot = when (screen) {
            "edgetunnelapproval" -> EdgeTunnelSnapshot(pendingApproval = DemoEdge.pendingTunnel)
            "edgetunnelactive" -> EdgeTunnelSnapshot(activeTunnels = listOf(DemoEdge.activeTunnel))
            else -> EdgeTunnelSnapshot()
        }
        val demoNow = System.currentTimeMillis()
        activityPill = when (screen) {
            "edgepillrunning" -> EdgeActivityPillState(
                phase = com.agentswitch.kit.edge.EdgePillPhase.RUNNING,
                nodeName = "Mac mini",
                capabilityShort = "tcp_batch",
                commandSummary = "TCP_BATCH 192.168.1.10:22 (+7)",
                batchCount = 1,
                startedAtMs = demoNow - 400L,
                batchItems = listOf(
                    EdgeActivityPillItem(
                        id = 1L,
                        capabilityShort = "tcp_batch",
                        commandSummary = "TCP_BATCH 192.168.1.10:22 (+7)",
                        status = EdgeActivityLogStatus.RUNNING,
                        startedAtMs = demoNow - 400L,
                    ),
                ),
            )
            "edgepillmulti" -> EdgeActivityPillState(
                phase = com.agentswitch.kit.edge.EdgePillPhase.RUNNING,
                nodeName = "Mac mini",
                capabilityShort = "tcp_batch",
                commandSummary = "TCP_BATCH 192.168.1.10:22 (+7)",
                batchCount = 2,
                startedAtMs = demoNow - 600L,
                batchItems = listOf(
                    EdgeActivityPillItem(
                        id = 2L,
                        capabilityShort = "tcp_batch",
                        commandSummary = "TCP_BATCH 192.168.1.10:22 (+7)",
                        status = EdgeActivityLogStatus.RUNNING,
                        startedAtMs = demoNow - 200L,
                    ),
                    EdgeActivityPillItem(
                        id = 1L,
                        capabilityShort = "net.dns",
                        commandSummary = "DNS A example.com @ 223.5.5.5",
                        status = EdgeActivityLogStatus.SUCCEEDED,
                        startedAtMs = demoNow - 600L,
                        durationMs = 18L,
                    ),
                ),
            )
            "edgepillexpanded" -> EdgeActivityPillState(
                phase = com.agentswitch.kit.edge.EdgePillPhase.DONE,
                nodeName = "Mac mini",
                capabilityShort = "net.http",
                commandSummary = "GET https://1.1.1.1/cdn-cgi/trace",
                batchCount = 3,
                startedAtMs = demoNow - 1_500L,
                durationMs = 82L,
                expanded = true,
                batchItems = listOf(
                    EdgeActivityPillItem(
                        id = 3L,
                        capabilityShort = "net.http",
                        commandSummary = "GET https://1.1.1.1/cdn-cgi/trace",
                        status = EdgeActivityLogStatus.SUCCEEDED,
                        startedAtMs = demoNow - 1_500L,
                        durationMs = 82L,
                    ),
                    EdgeActivityPillItem(
                        id = 2L,
                        capabilityShort = "net.dns",
                        commandSummary = "DNS A example.com @ 223.5.5.5",
                        status = EdgeActivityLogStatus.SUCCEEDED,
                        startedAtMs = demoNow - 1_650L,
                        durationMs = 18L,
                    ),
                    EdgeActivityPillItem(
                        id = 1L,
                        capabilityShort = "net.path",
                        commandSummary = "PATH",
                        status = EdgeActivityLogStatus.SUCCEEDED,
                        startedAtMs = demoNow - 1_700L,
                        durationMs = 9L,
                    ),
                ),
            )
            "edgepilldone" -> EdgeActivityPillState(
                phase = com.agentswitch.kit.edge.EdgePillPhase.DONE,
                nodeName = "Mac mini",
                capabilityShort = "net.path",
                commandSummary = "PATH",
                batchCount = 1,
                startedAtMs = demoNow - 1_500L,
                durationMs = 14L,
                batchItems = listOf(
                    EdgeActivityPillItem(
                        id = 1L,
                        capabilityShort = "net.path",
                        commandSummary = "PATH",
                        status = EdgeActivityLogStatus.SUCCEEDED,
                        startedAtMs = demoNow - 1_500L,
                        durationMs = 14L,
                    ),
                ),
            )
            "edgepillblocked" -> EdgeActivityPillState(
                phase = com.agentswitch.kit.edge.EdgePillPhase.BLOCKED,
                nodeName = "Mac mini",
                capabilityShort = "net.http",
                commandSummary = "net.http",
                batchCount = 1,
                startedAtMs = demoNow - 1_500L,
                durationMs = 12L,
                blockTag = "SSRF",
                batchItems = listOf(
                    EdgeActivityPillItem(
                        id = 1L,
                        capabilityShort = "net.http",
                        commandSummary = "net.http",
                        status = EdgeActivityLogStatus.BLOCKED,
                        startedAtMs = demoNow - 1_500L,
                        durationMs = 12L,
                        blockTag = "SSRF",
                    ),
                ),
            )
            else -> null
        }
        activityLog = if (screen == "edgesettings" || screen == "edgeactivitylog") {
            listOf(
                EdgeActivityLogEntry(
                    id = 4L,
                    nodeName = "Mac mini",
                    capabilityShort = "tcp_batch",
                    commandSummary = "TCP_BATCH 192.168.1.10:22 (+7)",
                    status = EdgeActivityLogStatus.RUNNING,
                    startedAtMs = demoNow - 400L,
                ),
                EdgeActivityLogEntry(
                    id = 3L,
                    nodeName = "Mac mini",
                    capabilityShort = "net.http",
                    commandSummary = "GET https://1.1.1.1/cdn-cgi/trace",
                    status = EdgeActivityLogStatus.SUCCEEDED,
                    startedAtMs = demoNow - 12_082L,
                    finishedAtMs = demoNow - 12_000L,
                    durationMs = 82L,
                ),
                EdgeActivityLogEntry(
                    id = 2L,
                    nodeName = "Mac mini",
                    capabilityShort = "net.http",
                    commandSummary = "net.http",
                    status = EdgeActivityLogStatus.BLOCKED,
                    startedAtMs = demoNow - 38_000L,
                    finishedAtMs = demoNow - 38_000L,
                    durationMs = null,
                    blockTag = "SSRF",
                ),
                EdgeActivityLogEntry(
                    id = 1L,
                    nodeName = "Mac mini",
                    capabilityShort = "net.dns",
                    commandSummary = "DNS A example.com @ 223.5.5.5",
                    status = EdgeActivityLogStatus.FAILED,
                    startedAtMs = demoNow - 65_300L,
                    finishedAtMs = demoNow - 64_000L,
                    durationMs = 1_300L,
                    blockTag = "失败",
                ),
            )
        } else {
            emptyList()
        }
    }

    private fun startStream(api: AgentSwitchAPI, nodeFingerprint: String, deviceId: String) {
        stopStream()
        if (!isNodeEnabled(nodeFingerprint, deviceId)) return
        network?.startMonitoring()
        currentApi = api
        currentMacFp = nodeFingerprint
        currentMacDeviceId = deviceId
        streamJob = scope.launch {
            var backoffMs = 1_500L
            while (isNodeEnabled(nodeFingerprint, deviceId) && currentApi === api) {
                try {
                    coordinator.runSession(api, nodeFingerprint, deviceId, scope)
                    disabledByMac = false
                    backoffMs = 1_500L
                } catch (e: CancellationException) {
                    throw e
                } catch (e: APIError.Unauthorized) {
                    activityPillController.reset()
                    resetActivityLog()
                    revokedMobileApi = api
                    break
                } catch (e: APIError.Http) {
                    if (e.status == 404) {
                        // Older Mac without Edge routes: stop cleanly for this API without spinning.
                        activityPillController.reset()
                        resetActivityLog()
                        unsupportedMobileApi = api
                        break
                    }
                    if (e.status == 403) {
                        // Mac temporarily disabled this phone: reflect `Paused by Mac` and probe gently so re-enabling on Mac recovers cleanly (#7191).
                        activityPillController.reset()
                        resetActivityLog()
                        disabledByMac = true
                        delay(mobileDisabledRetryMs)
                        continue
                    }
                } catch (e: EdgeException) {
                    if (e.code == com.agentswitch.kit.edge.EdgeErrorCode.EDGE_STALE_EPOCH && !isNodeEnabled(nodeFingerprint, deviceId)) {
                        break
                    }
                } catch (_: Exception) {
                    // Transient reconnect backoff.
                }
                delay(backoffMs)
                backoffMs = (backoffMs * 2).coerceAtMost(30_000L)
            }
        }
    }

    private fun stopStream() {
        activityPillController.reset()
        resetActivityLog()
        tunnelManager.closeAll("stream_stopped", notifyServer = false)
        streamJob?.cancel()
        streamJob = null
        currentApi = null
        currentMacFp = null
        currentMacDeviceId = null
        activeApproval = null
        verifiedIdentities = emptyMap()
        actionError = null
        // Rotate coordinator session generation & cancel any queued/running work immediately (#6733).
        coordinator.invalidateSessionNow()
        scope.launch { coordinator.invalidateSession() }
    }

    companion object {
        const val KEY_NODE_ALLOW_LIST = "edge.nodeAllowList"
        const val KEY_ALLOW_PUBLIC_TUNNEL_EGRESS = "edge.allowPublicTunnelEgress"
        const val LOCAL_NETWORK_PERMISSION = "android.permission.ACCESS_LOCAL_NETWORK"
        private const val MOBILE_DISABLED_RETRY_MS = 30_000L
        private const val REMOTE_LOCAL_POLL_MS = 4_000L
        private const val REMOTE_LOCAL_DISABLED_BACKOFF_MS = 20_000L
        private const val REMOTE_LOCAL_ERROR_BACKOFF_MS = 10_000L

        internal fun detectAndroidDeviceInfo(context: Context): EdgeDeviceInfo {
            val swDp = runCatching { context.resources?.configuration?.smallestScreenWidthDp ?: 0 }.getOrDefault(0)
            val manufacturer = runCatching { Build.MANUFACTURER }.getOrNull()
            val model = runCatching { Build.MODEL }.getOrNull()
            val release = runCatching { Build.VERSION.RELEASE }.getOrNull()
            return EdgeDeviceInfo.android(
                isTablet = swDp >= 600,
                manufacturer = manufacturer,
                model = model,
                osRelease = release,
            )
        }
    }
}

object DemoEdge {
    val pendingHttpJob: EdgePendingJob = EdgePendingJob(
        jobId = "ej-demo-4f91a2",
        providerId = "device:dev-preview",
        pairingEpoch = "pe-demo-01",
        dispatchEpoch = 1,
        execLeaseIssued = false,
        capabilityId = EdgeCapabilities.MOBILE_NET_HTTP,
        manifestHash = "8c4b1a92e0d4137a89c1b3d2f04e5a67c9d1e2f3a4b5c6d7e8f9a0b1c2d3e4f5",
        requesterScope = "local:terminal:a1b2c3d4:se-04",
        requesterHandle = "codex",
        targetOrigin = "https://192.168.1.42:8443",
        executionState = "pending_approval",
        deliveryState = "delivered",
        createdAt = System.currentTimeMillis() - 12_000L,
        deadlineAt = System.currentTimeMillis() + 180_000L,
        effectiveRisk = "mutating",
        method = "GET",
        targetIdentity = "tls_sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
        canonicalActionPath = "GET /api/v1/health",
        impactSummary = "Single GET request to local LAN service on current Wi-Fi",
        credentialRef = "none",
        credentialVersion = "none",
        paramsDigest = "66c222dbbed34b5e8a6bb09d96b4fa57a8caa37d8ab8b85d54325c59191eda44",
        readOnlyUnverified = true,
    )

    val pendingRemoteLocalApproval: EdgeLocalPendingApproval = EdgeLocalPendingApproval(
        jobId = "ejob_4a53708d-6b1",
        providerId = "local",
        capabilityId = "pc.net.diag",
        effectiveRisk = "scoped_read",
        targetOrigin = "https://192.168.1.10:8443",
        targetIdentity = null,
        method = null,
        canonicalActionPath = "pc.net.diag",
        impactSummary = "PC Network Diagnostic (scoped_read) · target=https://192.168.1.10:8443 · action=pc.net.diag · credential=none",
        credentialRef = "none",
        credentialVersion = "none",
        requesterScope = "local:terminal:a1b2c3d4:se-04",
        requesterHandle = "agentswitch-dev-agy",
        pairingEpoch = "local-5124c239c8f8df49",
        manifestHash = "9569166caffc2985af2c6660f0aa9aab02715ef7853c1f3c69242adf27670da0",
        paramsDigest = "ecb592976fbd6f2b85159238d47ccdf6321a064d2ca9dd349fe4bc22462e3d0a",
        createdAt = System.currentTimeMillis() - 8_000L,
        deadlineAt = System.currentTimeMillis() + 52_000L,
        allowApprovedPrivate = false,
        readOnlyUnverified = false,
    )

    val pendingTunnel: EdgeTunnelUiItem = EdgeTunnelUiItem(
        tunnelId = "etun_demo_7a91c3",
        state = EdgeTunnelState.PENDING_APPROVAL,
        requesterName = "Mac mini",
        requesterLabel = "Terminal · ssh-lan",
        allowedSubnet = "192.168.31.0/24",
        networkEpoch = "net:wifi:7c4b9e12a0f183d2",
        ttlSec = 300,
        idleTimeoutSec = 180,
        dnsServer = "192.168.31.1",
        activeStreams = 0,
        bytesIn = 0L,
        bytesOut = 0L,
        approvalRemainingMs = 24_000L,
        expiresAt = System.currentTimeMillis() + 300_000L,
    )

    val activeTunnel: EdgeTunnelUiItem = pendingTunnel.copy(
        state = EdgeTunnelState.ACTIVE,
        activeStreams = 2,
        bytesIn = 48_120L,
        bytesOut = 192_400L,
        approvalRemainingMs = 0L,
    )
}

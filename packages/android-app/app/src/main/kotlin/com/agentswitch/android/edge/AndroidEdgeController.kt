package com.agentswitch.android.edge

import android.content.Context
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.android.AppModel
import com.agentswitch.android.AppSettings
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.connection.ConnectionState
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeCoordinator
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeGateState
import com.agentswitch.kit.edge.EdgePendingJob
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeSsrfGuard
import com.agentswitch.kit.edge.EdgeUiSnapshot
import com.agentswitch.kit.edge.FileEdgePartitionStore
import com.agentswitch.kit.edge.MemoryEdgePartitionStore
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Android Edge lifecycle controller bridging [EdgeCoordinator], [AndroidEdgeNetwork], [EdgeCredentialStore],
 * and [AppModel]'s foreground/lock gates.
 *
 * - Default OFF (`edge.enabled = false`).
 * - Strictly requires foreground + system device unlocked + app unlocked to approve or accept new jobs.
 * - Never relies on `FollowService` to wake an offline phone (§1.1 #4).
 */
@Stable
class AndroidEdgeController(
    context: Context?,
    private val settings: AppSettings?,
    private val scope: CoroutineScope,
    storageDir: File? = null,
) {
    private val network: AndroidEdgeNetwork? = context?.let {
        AndroidEdgeNetwork(it) {
            // Switching or losing field network invalidates cached TLS fingerprints (#6738).
            verifiedIdentities = emptyMap()
            scope.launch { coordinator.onNetworkChanged() }
        }
    }
    private val credentials: EdgeCredentialStore? = context?.let { EdgeCredentialStore(it) }
    private val store = if (storageDir != null) FileEdgePartitionStore(storageDir) else MemoryEdgePartitionStore()

    var enabled: Boolean by mutableStateOf(settings?.bool(KEY_ENABLED, false) == true)
        private set
    var snapshot: EdgeUiSnapshot by mutableStateOf(EdgeUiSnapshot())
        private set
    var activeApproval: EdgePendingJob? by mutableStateOf(null)
    var verifiedIdentities: Map<String, String> by mutableStateOf(emptyMap())
        private set
    var actionBusy: Boolean by mutableStateOf(false)
        private set
    var actionError: String? by mutableStateOf(null)
        private set

    private var streamJob: Job? = null
    private var currentMacFp: String? = null
    private var currentApi: AgentSwitchAPI? = null
    private var isForeground: Boolean = false
    private var isAppUnlocked: Boolean = true
    @Volatile
    private var pairedServerPorts: Set<Int> = emptySet()

    val isDeviceUnlocked: Boolean
        get() = credentials?.isDeviceUnlocked != false

    val coordinator: EdgeCoordinator = EdgeCoordinator(
        store = store,
        networkProvider = { network?.currentBinding() },
        availabilityProvider = {
            network?.runtimeAvailabilities()
                ?: (EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) to EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire))
        },
        credentialProvider = credentials,
        forbiddenPortsProvider = { EdgeSsrfGuard.DEFAULT_CONTROL_PORTS + pairedServerPorts },
        onStateChanged = { next ->
            snapshot = next
            if (next.pairingEpoch == null) {
                activeApproval = null
                verifiedIdentities = emptyMap()
            } else {
                val currentId = activeApproval?.jobId
                if (currentId != null && next.pendingJobs.none { it.jobId == currentId }) {
                    activeApproval = next.pendingJobs.firstOrNull()
                } else if (currentId == null && next.canAcceptNewJob && next.pendingJobs.isNotEmpty()) {
                    activeApproval = next.pendingJobs.first()
                }
            }
        },
    )

    fun setEnabled(on: Boolean, model: AppModel) {
        enabled = on
        settings?.putBool(KEY_ENABLED, on)
        if (on) {
            network?.startMonitoring()
        } else {
            stopStream()
            network?.stopMonitoring()
            activeApproval = null
        }
        syncGateAndStream(model)
    }

    /** Called by RootView / AppModel whenever foreground, lock, Mac profile, or connection state changes. */
    fun syncGateAndStream(model: AppModel) {
        pairedServerPorts = model.macs.servers.mapTo(LinkedHashSet()) { it.port }
        isForeground = model.inFront
        isAppUnlocked = !model.locked
        val deviceUnlocked = isDeviceUnlocked
        val gate = EdgeGateState(
            enabled = enabled,
            isForeground = isForeground,
            isDeviceUnlocked = deviceUnlocked,
            isAppUnlocked = isAppUnlocked,
        )
        scope.launch { coordinator.updateGate(gate) }

        val api = model.api
        val profile = model.profile
        val connected = model.connection is ConnectionState.Connected
        // Switching Mac invalidates any previous Mac's pending approval card and probed TLS cache (#6701).
        if (currentMacFp != null && profile?.fingerprint != currentMacFp) {
            activeApproval = null
            verifiedIdentities = emptyMap()
            actionError = null
        }
        if (!enabled || !connected || api == null || profile == null || !isForeground || !isAppUnlocked || !deviceUnlocked) {
            if (!enabled || api == null || profile == null || !connected) {
                stopStream()
            }
            return
        }

        if (streamJob?.isActive == true && currentApi === api && currentMacFp == profile.fingerprint) {
            return
        }
        startStream(api, profile.fingerprint, profile.deviceId)
    }

    /** Handle Android 17 (`targetSdk >= 37`) `ACCESS_LOCAL_NETWORK` permission result & re-register capabilities (#6706). */
    fun onLocalNetworkPermissionResult(granted: Boolean, permanentlyDenied: Boolean) {
        network?.markLocalNetworkPermissionDenied(!granted && permanentlyDenied)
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

    /** Populate deterministic sample state for debug demo screenshots (`edgeapproval`, `edgesettings`). */
    fun setDemo(screen: String?) {
        val sampleJob = DemoEdge.pendingHttpJob
        enabled = true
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
        activeApproval = if (screen == "edgeapproval") sampleJob else null
    }

    private fun startStream(api: AgentSwitchAPI, nodeFingerprint: String, deviceId: String) {
        stopStream()
        network?.startMonitoring()
        currentApi = api
        currentMacFp = nodeFingerprint
        streamJob = scope.launch {
            var backoffMs = 1_500L
            while (enabled) {
                try {
                    coordinator.runSession(api, nodeFingerprint, deviceId, scope)
                    backoffMs = 1_500L
                } catch (e: CancellationException) {
                    throw e
                } catch (e: APIError.Http) {
                    // Older Mac (404) or Edge disabled on Mac (403 edge_disabled): pause quietly instead of spinning.
                    if (e.status == 403 || e.status == 404) break
                } catch (_: Exception) {
                    // Transient reconnect backoff.
                }
                delay(backoffMs)
                backoffMs = (backoffMs * 2).coerceAtMost(30_000L)
            }
        }
    }

    private fun stopStream() {
        streamJob?.cancel()
        streamJob = null
        currentApi = null
        currentMacFp = null
        activeApproval = null
        verifiedIdentities = emptyMap()
        actionError = null
        // Rotate coordinator session generation & cancel any queued/running work immediately (#6733).
        coordinator.invalidateSessionNow()
        scope.launch { coordinator.invalidateSession() }
    }

    companion object {
        const val KEY_ENABLED = "edge.enabled"
        const val LOCAL_NETWORK_PERMISSION = "android.permission.ACCESS_LOCAL_NETWORK"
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
}

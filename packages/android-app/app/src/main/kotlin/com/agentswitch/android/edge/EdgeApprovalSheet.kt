package com.agentswitch.android.edge

import android.app.Activity
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInParent
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.app.ActivityCompat
import kotlinx.coroutines.delay
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.DitherShadow
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.design.LabeledRow
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.NavBar
import com.agentswitch.android.design.SquareButton
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.floatingShadow
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.design.reduceMotion
import com.agentswitch.android.settings.NavRow
import com.agentswitch.android.settings.NoteRow
import com.agentswitch.android.settings.SettingsPage
import com.agentswitch.android.settings.ToggleRow
import com.agentswitch.kit.edge.EdgeConstants
import com.agentswitch.kit.edge.EdgeExecutionState
import com.agentswitch.kit.edge.EdgeLocalPendingApproval
import com.agentswitch.kit.edge.EdgeNodeAllowList
import com.agentswitch.kit.edge.EdgePendingJob
import com.agentswitch.kit.edge.EdgeRiskLevel
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeTunnelEgressMode
import com.agentswitch.kit.edge.EdgeTunnelState
import com.agentswitch.kit.edge.EdgeTunnelUiItem
import com.agentswitch.kit.edge.EdgeUiSnapshot
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter

/**
 * Settings › This Phone › Edge Tools (`docs/edge-tools-v0.md §1–§3`, Classic + Pixel dual-theme).
 * Shows the Edge provider toggle (default Off), four-dimensional status, Phase 1 capabilities, and pending approvals.
 */
@Composable
internal fun EdgeSettingsPage(
    onOpenApproval: (EdgePendingJob) -> Unit,
    onOpenRemoteLocalApproval: (EdgeLocalPendingApproval) -> Unit = {},
) {
    val model = LocalAppModel.current
    val edge = model.edge
    val snap = edge.snapshot
    val context = LocalContext.current
    val activity = context as? Activity
    // Android 17+ (`targetSdk >= 37`) local network permission request callback (#6738).
    val askLocalNetwork = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        val permanentlyDenied = !granted && activity != null &&
            !ActivityCompat.shouldShowRequestPermissionRationale(activity, AndroidEdgeController.LOCAL_NETWORK_PERMISSION)
        edge.onLocalNetworkPermissionResult(granted = granted, permanentlyDenied = permanentlyDenied)
    }
    val needsLocalNetworkAction = snap.capabilities.any {
        EdgeRuntimeStatus.fromWire(it.runtimeAvailability.status) == EdgeRuntimeStatus.NEEDS_USER_ACTION
    }
    val servers = model.macs.servers
    val activeFpNorm = model.profile?.fingerprint?.let(EdgeNodeAllowList::normalizeFingerprint)
    val scroll = rememberScrollState()
    val still = reduceMotion()
    var recentSectionTopPx by remember { mutableIntStateOf(-1) }
    var focusedFromPill by remember { mutableStateOf(edge.pendingActivityLogFocus) }
    if (edge.pendingActivityLogFocus) focusedFromPill = true
    val focusSeq = edge.activityLogFocusRequestSeq
    LaunchedEffect(focusSeq, recentSectionTopPx) {
        if (recentSectionTopPx >= 0 && edge.consumeActivityLogFocusRequest()) {
            if (still) scroll.scrollTo(recentSectionTopPx) else scroll.animateScrollTo(recentSectionTopPx)
        }
    }

    SettingsPage("Edge Tools", scroll = scroll) {
        FormSection(
            "Share Edge Tools With Nodes",
            footer = "Choose which paired Macs may run mobile Edge Tools automatically while AgentSwitch is open. Each Mac starts Off by default, resets to Off if re-paired, and stops immediately when turned Off. Credentialed requests still ask before running.",
        ) {
            if (servers.isEmpty()) {
                NoteRow("Pair a Mac to share this phone's Edge Tools.", first = true, color = Theme.secondaryInk)
            } else {
                servers.forEachIndexed { idx, server ->
                    val isActiveMac = activeFpNorm != null && EdgeNodeAllowList.normalizeFingerprint(server.fingerprint) == activeFpNorm
                    val nodeOn = edge.isNodeEnabled(server.fingerprint, server.deviceId)
                    val statusText = when {
                        isActiveMac && nodeOn && edge.disabledByMac -> "Paused by Mac"
                        isActiveMac && nodeOn && snap.backhaulReady == "ready" -> "Active"
                        isActiveMac && nodeOn -> "Connecting"
                        isActiveMac -> "Connected · Off"
                        nodeOn -> "Enabled (not connected)"
                        else -> "Off"
                    }
                    val statusColor = when {
                        isActiveMac && nodeOn && edge.disabledByMac -> Theme.waiting
                        isActiveMac && nodeOn && snap.backhaulReady == "ready" -> Theme.done
                        nodeOn -> Theme.secondaryInk
                        else -> Theme.inkDim
                    }
                    FormRow(
                        Modifier.toggleable(
                            value = nodeOn,
                            role = Role.Switch,
                            onValueChange = { on ->
                                edge.setNodeEnabled(server.fingerprint, server.deviceId, on, model)
                                if (on && isActiveMac && Build.VERSION.SDK_INT >= 37 && needsLocalNetworkAction) {
                                    askLocalNetwork.launch(AndroidEdgeController.LOCAL_NETWORK_PERMISSION)
                                }
                            },
                        ),
                        first = idx == 0,
                    ) {
                        Column(Modifier.weight(1f).padding(end = 10.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(server.name, color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(statusText, color = statusColor, style = mono(12), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                        com.agentswitch.android.design.LookSwitch(
                            checked = nodeOn,
                            onCheckedChange = null,
                            decorative = true,
                        )
                    }
                }
            }
            if (edge.enabled && needsLocalNetworkAction) {
                NavRow(
                    label = "Allow Local Network",
                    value = "Grant",
                    valueColor = Theme.waiting,
                ) {
                    askLocalNetwork.launch(AndroidEdgeController.LOCAL_NETWORK_PERMISSION)
                }
            }
        }

        FormSection(
            "Cellular & Public Network",
            footer = "默认关闭（局域网探测与跳板隧道仅限当前 Wi-Fi 或个人热点局域网段）。开启后允许蜂窝/公网批量探测（单批≤32）及每次前台授权的公网跳板出口；始终拦截回环、本机 IP、云元数据、CGNAT、Fake-IP 与配对控制口。",
        ) {
            ToggleRow(
                label = "允许公网 / 蜂窝网络（探测与跳板隧道）",
                checked = edge.allowPublicTunnelEgress,
                first = true,
            ) { on ->
                edge.updateAllowPublicTunnelEgress(on)
            }
            tunnelCloseNotice(edge.tunnelSnapshot.lastCloseReason)?.let { notice ->
                NoteRow(
                    notice,
                    color = Theme.failed,
                )
            }
        }

        if (edge.remoteLocalApprovals.isNotEmpty()) {
            val macLabel = edge.remoteLocalServerName.ifBlank { model.profile?.name ?: "Mac" }
            FormSection(
                "Mac Local Approvals (${edge.remoteLocalApprovals.size})",
                footer = "Local requests running on $macLabel awaiting your remote approval.",
            ) {
                edge.remoteLocalApprovals.forEachIndexed { idx, item ->
                    NavRow(
                        label = "$macLabel · ${item.capabilityId}",
                        first = idx == 0,
                        value = item.method ?: item.effectiveRisk,
                        valueColor = Theme.waiting,
                    ) { onOpenRemoteLocalApproval(item) }
                }
            }
        }

        if (snap.pendingJobs.isNotEmpty()) {
            FormSection("Phone Pending Approvals (${snap.pendingJobs.size})") {
                snap.pendingJobs.forEachIndexed { idx, job ->
                    NavRow(
                        label = job.capabilityId,
                        first = idx == 0,
                        value = job.method ?: job.effectiveRisk,
                        valueColor = Theme.waiting,
                    ) { onOpenApproval(job) }
                }
            }
        }

        if (edge.enabled) {
            FormSection("Active Node Status") {
                val (backhaulWord, backhaulColor) = when {
                    edge.disabledByMac -> "Paused by Mac" to Theme.waiting
                    snap.backhaulReady == "ready" -> "Ready" to Theme.done
                    snap.backhaulReady == "unknown" -> "Checking" to Theme.waiting
                    else -> "Offline" to Theme.secondaryInk
                }
                FormRow(first = true) {
                    Text("Backhaul", Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1)
                    Text(backhaulWord, color = backhaulColor, style = mono(13))
                }
                FormRow {
                    Text("Accept New Jobs", Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1)
                    Text(
                        if (snap.canAcceptNewJob && !edge.disabledByMac) "Ready (Unlocked)" else "Paused",
                        color = if (snap.canAcceptNewJob && !edge.disabledByMac) Theme.done else Theme.secondaryInk,
                        style = mono(13),
                    )
                }
                LabeledRow("Network Epoch", snap.networkEpoch ?: "None", monoValue = true)
                snap.pairingEpoch?.let { pe ->
                    LabeledRow("Pairing Epoch", pe, monoValue = true)
                }
                snap.lastErrorCode?.let { err ->
                    NoteRow("Last error: $err", color = Theme.failed)
                }
            }
        }

        if (edge.enabled || edge.activityLog.isNotEmpty() || focusedFromPill) {
            EdgeActivityLogSection(
                entries = edge.activityLog,
                onClear = { edge.clearActivityLog() },
                modifier = Modifier.onGloballyPositioned { coords ->
                    recentSectionTopPx = coords.positionInParent().y.toInt().coerceAtLeast(0)
                },
            )
        }

        val candidates = if (edge.enabled) edge.candidateFieldNetworks() else emptyList()
        val selectedHandle = edge.selectedFieldNetworkHandle
        if (edge.enabled && (candidates.size > 1 || selectedHandle != null)) {
            val selectedOffline = selectedHandle != null && candidates.none { it.first == selectedHandle }
            FormSection("Field Network", footer = "Pinned interface stays unavailable if disconnected until reconnected or switched back to Auto.") {
                NavRow(
                    label = "Auto (Wi-Fi / LAN)",
                    first = true,
                    value = if (selectedHandle == null) "Active" else "",
                    valueColor = Theme.done,
                ) { edge.selectFieldNetwork(null) }
                if (selectedOffline) {
                    FormRow {
                        Text("Selected Interface", Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1)
                        Text("Offline", color = Theme.failed, style = mono(13))
                    }
                }
                candidates.forEach { (handle, label) ->
                    NavRow(
                        label = label,
                        value = if (selectedHandle == handle) "Active" else "",
                        valueColor = Theme.done,
                    ) { edge.selectFieldNetwork(handle) }
                }
            }
        }

        if (edge.enabled && snap.capabilities.isNotEmpty()) {
            FormSection("Capabilities") {
                snap.capabilities.forEachIndexed { idx, cap ->
                    val status = EdgeRuntimeStatus.fromWire(cap.runtimeAvailability.status)
                    val (statusLabel, statusColor) = when (status) {
                        EdgeRuntimeStatus.AVAILABLE -> "Available" to Theme.done
                        EdgeRuntimeStatus.NEEDS_USER_ACTION -> "Needs Action" to Theme.waiting
                        EdgeRuntimeStatus.UNAVAILABLE -> "Unavailable" to Theme.secondaryInk
                    }
                    FormRow(first = idx == 0) {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(cap.id, color = Theme.ink, style = code(13, FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text("${cap.riskFloor} · ${cap.title}", color = Theme.secondaryInk, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                        Text(statusLabel, color = statusColor, style = mono(12))
                    }
                }
            }
        }

        if (snap.activeJobIds.isNotEmpty()) {
            FormSection("Active Jobs") {
                snap.activeJobIds.forEachIndexed { idx, id ->
                    FormRow(first = idx == 0) {
                        Text(id, Modifier.weight(1f), color = Theme.ink, style = code(13), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text("Running", color = Theme.busy, style = mono(12))
                    }
                }
            }
        }

        val activeTunnels = edge.tunnelSnapshot.activeTunnels
        if (activeTunnels.isNotEmpty()) {
            val activeCount = activeTunnels.count { it.state == EdgeTunnelState.ACTIVE }
            val connectingCount = activeTunnels.size - activeCount
            val sectionTitle = when {
                connectingCount == 0 -> "Active Jump Tunnels ($activeCount)"
                activeCount == 0 -> "Connecting Jump Tunnels ($connectingCount)"
                else -> "Jump Tunnels ($activeCount active · $connectingCount connecting)"
            }
            FormSection(
                sectionTitle,
                footer = "Stopping a jump tunnel closes all proxied connections immediately and never auto-reopens.",
            ) {
                activeTunnels.forEachIndexed { idx, tunnel ->
                    val stateLabel = if (tunnel.state == EdgeTunnelState.ACTIVE) {
                        "${tunnel.activeStreams} stream${if (tunnel.activeStreams == 1) "" else "s"}"
                    } else {
                        "Connecting…"
                    }
                    FormRow(first = idx == 0) {
                        Column(Modifier.weight(1f).padding(end = 10.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(
                                "${tunnel.requesterName} · ${formatTunnelScope(tunnel)}",
                                color = Theme.ink,
                                style = code(13, FontWeight.SemiBold),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Text(
                                "${tunnel.requesterLabel} · $stateLabel" +
                                    if (tunnel.keepAliveInBackground) " · Keep-Alive" else "",
                                color = Theme.secondaryInk,
                                style = mono(12),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        SquareButton(
                            word = "Stop",
                            onClick = { edge.stopTunnel(tunnel.tunnelId) },
                            destructive = true,
                        )
                    }
                }
            }
        }
    }
}

/**
 * Foreground Edge Approval Sheet (`docs/edge-tools-v0.md §1.2, §2.2`, Classic + Pixel dual-theme).
 *
 * Clearly distinguishes "Notice Received (Not Approved Yet)" from explicit execution approval, and displays ALL
 * mandatory frozen approval fields (never hidden): providerId, capabilityId, effectiveRisk (+ readOnlyUnverified),
 * targetOrigin, targetIdentity, method, canonicalActionPath, impactSummary, credentialRef + credentialVersion,
 * requesterScope/Handle, paramsDigest, and deadlineAt.
 */
@Composable
fun EdgeApprovalSheet(
    job: EdgePendingJob,
    snapshot: EdgeUiSnapshot,
    verifiedIdentity: String? = null,
    resolvedCredentialVersion: String? = null,
    busy: Boolean,
    error: String?,
    onVerifyIdentity: () -> Unit = {},
    onApproveOnce: () -> Unit,
    onGrant: (Int) -> Unit,
    onDeny: () -> Unit,
    onDismiss: () -> Unit,
) {
    val classic = LocalLook.current.isClassic
    val effectiveIdentity = verifiedIdentity ?: job.targetIdentity
    val effectiveCredVersion = resolvedCredentialVersion ?: job.credentialVersion.ifBlank { "none" }
    val needsTlsVerify = job.targetOrigin?.startsWith("https://") == true && effectiveIdentity.isNullOrBlank()
    val needsCredentialResolve = job.credentialRef != "none" && effectiveCredVersion == "pending_device"
    val canVerifyTls = snapshot.canAcceptNewJob && !busy
    // Require concrete TLS identity and concrete credential version BEFORE enabling Approve (#6703).
    val canApprove = snapshot.canAcceptNewJob && !busy && !needsTlsVerify && !needsCredentialResolve
    val canGrant = canApprove && canOfferGrant(job.copy(targetIdentity = effectiveIdentity))
    val grantSec = if (job.risk == EdgeRiskLevel.MUTATING) EdgeConstants.MAX_MUTATING_GRANT_TTL_SEC else 3600
    val grantLabel = if (job.risk == EdgeRiskLevel.MUTATING) "Grant 10m" else "Grant 1h"

    Column(Modifier.fillMaxSize().background(Theme.base)) {
        NavBar(
            title = "Edge Approval",
            leading = { BarWord("Close", onDismiss, enabled = !busy) },
        )
        Column(
            Modifier
                .weight(1f)
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))
                .padding(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 16.dp),
        ) {
            // Explicit distinction: receiving a notification does NOT grant execution authority (§1.1 #3).
            val isQueuedConfirmation = job.state == EdgeExecutionState.QUEUED
            FormSection(
                footer = if (isQueuedConfirmation) {
                    "Local grant could not be verified — confirm once to execute on this phone, or deny to skip."
                } else {
                    "Notice delivered only — nothing executes on this phone until you explicitly approve below."
                },
            ) {
                FormRow(first = true) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text(
                                when {
                                    isQueuedConfirmation && classic -> "Confirm Execution"
                                    isQueuedConfirmation -> "[CONFIRM EXECUTION]"
                                    classic -> "Awaiting Approval"
                                    else -> "[AWAITING APPROVAL]"
                                },
                                color = Theme.waiting,
                                style = mono(12, FontWeight.SemiBold),
                            )
                            if (job.readOnlyUnverified) {
                                Text(
                                    "Read-only unverified",
                                    color = Theme.secondaryInk,
                                    style = mono(11),
                                )
                            }
                        }
                        Text(
                            job.impactSummary.ifBlank { job.canonicalActionPath.ifBlank { job.capabilityId } },
                            color = Theme.ink,
                            style = plain(15, FontWeight.Medium),
                        )
                    }
                }
            }

            FormSection("Request Details") {
                DetailField("Capability", job.capabilityId, first = true, monospace = true)
                DetailField("Provider", job.providerId, monospace = true)
                DetailField(
                    "Risk",
                    if (job.readOnlyUnverified) "${job.effectiveRisk} (read-only unverified)" else job.effectiveRisk,
                    valueColor = when (job.risk) {
                        EdgeRiskLevel.MUTATING -> Theme.failed
                        EdgeRiskLevel.SCOPED_READ -> Theme.waiting
                        EdgeRiskLevel.OBSERVE -> Theme.done
                    },
                    monospace = true,
                )
                DetailField("Target Origin", job.targetOrigin ?: "None", monospace = true)
                DetailField("Target Identity", effectiveIdentity ?: if (needsTlsVerify) "Unverified (inspect TLS before approve)" else "None", monospace = true)
                // Daemon's `canonicalActionPath` already includes the HTTP method (e.g. `GET /api/v1/health`; U1/#6706).
                DetailField("Action", job.canonicalActionPath.ifBlank { job.method ?: "/" }, monospace = true)
                DetailField("Credential", "${job.credentialRef.ifBlank { "none" }} ($effectiveCredVersion)", monospace = true)
                DetailField(
                    "Requester",
                    listOfNotNull(job.requesterHandle?.let { "@$it" }, job.requesterScope.takeIf { it.isNotBlank() }).joinToString(" · "),
                    monospace = true,
                )
                DetailField("Params Digest", job.paramsDigest.ifBlank { "missing" }, monospace = true)
                DetailField("Expires", formatDeadline(job.deadlineAt), monospace = true)
            }

            if (!snapshot.canAcceptNewJob) {
                FormSection {
                    NoteRow("Unlock device and keep AgentSwitch in foreground to approve.", first = true, color = Theme.waiting)
                }
            }

            if (needsCredentialResolve) {
                FormSection {
                    NoteRow("Local credential \"${job.credentialRef}\" is not enrolled on this phone.", first = true, color = Theme.failed)
                }
            }

            error?.let { msg ->
                FormSection {
                    NoteRow(msg, first = true, color = Theme.failed)
                }
            }
        }

        // Pinned action bar with navigationBarsPadding() so Deny / Approve / Grant are NEVER clipped by gesture nav (U1).
        HairRule()
        Column(
            Modifier
                .fillMaxWidth()
                .background(Theme.base)
                .navigationBarsPadding()
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))
                .padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            if (needsTlsVerify) {
                SquareButton(
                    word = if (busy) "Verifying TLS…" else "Verify TLS Identity",
                    onClick = onVerifyIdentity,
                    modifier = Modifier.fillMaxWidth(),
                    prominent = true,
                    enabled = canVerifyTls,
                )
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                SquareButton(
                    word = "Deny",
                    onClick = onDeny,
                    modifier = Modifier.weight(1f),
                    destructive = true,
                    enabled = !busy,
                )
                SquareButton(
                    word = if (busy) "Approving…" else "Approve Once",
                    onClick = onApproveOnce,
                    modifier = Modifier.weight(1f),
                    prominent = true,
                    enabled = canApprove,
                )
            }
            if (canGrant) {
                SquareButton(
                    word = grantLabel,
                    onClick = { onGrant(grantSec) },
                    modifier = Modifier.fillMaxWidth(),
                    enabled = canApprove,
                )
            }
        }
    }
}

@Composable
private fun DetailField(
    label: String,
    value: String,
    first: Boolean = false,
    monospace: Boolean = false,
    valueColor: androidx.compose.ui.graphics.Color = Theme.secondaryInk,
) {
    FormRow(first = first) {
        Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(label, color = Theme.inkDim, style = mono(11))
            Text(
                value,
                color = valueColor,
                style = if (monospace) code(12) else plain(14),
                maxLines = 3,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

/** Persistent grants are disallowed for non-HTTPS raw L4 / host_port / plaintext HTTP targets (§1.3, §2.2) and queued single-use confirmations (#6911). */
internal fun canOfferGrant(job: EdgePendingJob): Boolean {
    if (job.state == EdgeExecutionState.QUEUED) return false
    if (job.capabilityId in com.agentswitch.kit.edge.EdgeCapabilities.NON_GRANTABLE_CAPABILITIES) return false
    val origin = job.targetOrigin ?: return true
    if (!origin.startsWith("https://")) return false
    return job.targetIdentity?.startsWith("tls_sha256:") == true
}

private fun formatDeadline(deadlineAt: Long): String {
    if (deadlineAt <= 0L) return "None"
    return runCatching {
        DateTimeFormatter.ofPattern("HH:mm:ss").withZone(ZoneId.systemDefault()).format(Instant.ofEpochMilli(deadlineAt))
    }.getOrDefault(deadlineAt.toString())
}

/**
 * Remote approval sheet for a local PC (`providerId == "local"`) Edge request on the connected Mac (`#7191`).
 * Clearly badged with the Mac name so the user knows this executes on the Mac, NEVER on this phone.
 */
@Composable
fun RemoteMacApprovalSheet(
    approval: EdgeLocalPendingApproval,
    serverName: String,
    bindingEpoch: Long = 0L,
    busy: Boolean,
    error: String?,
    onApproveOnce: (allowApprovedPrivate: Boolean) -> Unit,
    onDeny: () -> Unit,
    onDismiss: () -> Unit,
) {
    val classic = LocalLook.current.isClassic
    val macName = serverName.ifBlank { "Mac" }
    // Default false — explicit user opt-in isolated per `(bindingEpoch, jobId)` (#7191/#7282).
    var allowPrivate by remember(bindingEpoch, approval.jobId) { mutableStateOf(false) }
    var nowMsState by remember(bindingEpoch, approval.jobId, approval.deadlineAt) { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(bindingEpoch, approval.jobId, approval.deadlineAt) {
        if (approval.deadlineAt <= 0L) return@LaunchedEffect
        while (nowMsState < approval.deadlineAt) {
            delay(1_000L)
            nowMsState = System.currentTimeMillis()
        }
    }
    val expired = approval.deadlineAt > 0L && nowMsState >= approval.deadlineAt
    val remainingSec = if (approval.deadlineAt > 0L) ((approval.deadlineAt - nowMsState) / 1000L).coerceAtLeast(0L) else null

    Column(Modifier.fillMaxSize().background(Theme.base)) {
        NavBar(
            title = "Mac Local Approval",
            leading = { BarWord("Close", onDismiss, enabled = !busy) },
        )
        Column(
            Modifier
                .weight(1f)
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))
                .padding(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 16.dp),
        ) {
            FormSection(
                footer = "This request will execute locally on $macName — not on this phone.",
            ) {
                FormRow(first = true) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text(
                                if (classic) "Mac · $macName · ${approval.capabilityId}" else "[MAC · $macName · ${approval.capabilityId}]",
                                color = Theme.waiting,
                                style = mono(12, FontWeight.SemiBold),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        Text(
                            approval.impactSummary.ifBlank { approval.canonicalActionPath.ifBlank { approval.capabilityId } },
                            color = Theme.ink,
                            style = plain(15, FontWeight.Medium),
                        )
                    }
                }
            }

            // Pending `allowApprovedPrivate` starts false on Daemon (`jobs.ts:378,618`): always offer explicit opt-in for PC network requests (#7231).
            if (approval.capabilityId.startsWith("pc.net.") || approval.targetOrigin != null) {
                FormSection(
                    footer = "Off by default. Turn on only if you intentionally allow $macName to reach this private/LAN target.",
                ) {
                    ToggleRow("Allow Private / LAN Target", allowPrivate, first = true) { allowPrivate = it }
                }
            }

            FormSection("Request Details") {
                DetailField("Mac", macName, first = true)
                DetailField("Capability", approval.capabilityId, monospace = true)
                DetailField(
                    "Risk",
                    if (approval.readOnlyUnverified) "${approval.effectiveRisk} (read-only unverified)" else approval.effectiveRisk,
                    valueColor = when (approval.risk) {
                        EdgeRiskLevel.MUTATING -> Theme.failed
                        EdgeRiskLevel.SCOPED_READ -> Theme.waiting
                        EdgeRiskLevel.OBSERVE -> Theme.done
                    },
                    monospace = true,
                )
                DetailField("Target Origin", approval.targetOrigin ?: "None", monospace = true)
                DetailField("Target Identity", approval.targetIdentity ?: "None", monospace = true)
                DetailField("Action", approval.canonicalActionPath.ifBlank { approval.method ?: "/" }, monospace = true)
                DetailField("Credential", "${approval.credentialRef.ifBlank { "none" }} (${approval.credentialVersion.ifBlank { "none" }})", monospace = true)
                DetailField(
                    "Requester",
                    listOfNotNull(approval.requesterHandle?.let { if (it.startsWith("@")) it else "@$it" }, approval.requesterScope.takeIf { it.isNotBlank() }).joinToString(" · "),
                    monospace = true,
                )
                DetailField("Params Digest", approval.paramsDigest.ifBlank { "missing" }, monospace = true)
                DetailField(
                    "Expires",
                    when {
                        expired -> "Expired (${formatDeadline(approval.deadlineAt)})"
                        remainingSec != null -> "${formatDeadline(approval.deadlineAt)} · ${remainingSec}s left"
                        else -> formatDeadline(approval.deadlineAt)
                    },
                    valueColor = if (expired) Theme.failed else Theme.secondaryInk,
                    monospace = true,
                )
            }

            if (expired) {
                FormSection {
                    NoteRow("This approval request has expired on $macName.", first = true, color = Theme.failed)
                }
            }

            error?.let { msg ->
                FormSection {
                    NoteRow(msg, first = true, color = Theme.failed)
                }
            }
        }

        HairRule()
        Column(
            Modifier
                .fillMaxWidth()
                .background(Theme.base)
                .navigationBarsPadding()
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))
                .padding(horizontal = 16.dp, vertical = 12.dp),
        ) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                SquareButton(
                    word = "Deny",
                    onClick = onDeny,
                    modifier = Modifier.weight(1f),
                    destructive = true,
                    enabled = !busy,
                )
                SquareButton(
                    word = when {
                        expired -> "Expired"
                        busy -> "Approving…"
                        else -> "Approve Once"
                    },
                    onClick = { onApproveOnce(allowPrivate) },
                    modifier = Modifier.weight(1f),
                    prominent = true,
                    enabled = !busy && !expired,
                )
            }
        }
    }
}

/**
 * Foreground Jump Tunnel Approval Sheet (`Edge-v1b-Contract-7846.md` §1.1, `Edge-Public-Egress-Spec-8076.md` §0/§3,
 * `#8081 ①–②`, Classic + Pixel dual-theme).
 *
 * Jump tunnels are default OFF / never auto-accepted. Clearly displays requesting Mac name & session, whether public
 * egress is included (with honest network-type wording and potential mobile-data cost notice), duration & idle timeout,
 * how to stop immediately, and explicit **Allow** / **Deny** controls.
 */
@Composable
fun EdgeTunnelApprovalSheet(
    tunnel: EdgeTunnelUiItem,
    notificationsAllowed: Boolean = false,
    onAllow: (keepAliveInBackground: Boolean, allowPublicEgress: Boolean, publicEgressEpoch: Long) -> Unit,
    onDeny: () -> Unit,
) {
    val classic = LocalLook.current.isClassic
    // Always defaults to `false` per new `tunnelId` — never silently carries over across requests or permission restores (#8016 ①).
    var keepAliveInBackground by remember(tunnel.tunnelId) { mutableStateOf(false) }
    LaunchedEffect(notificationsAllowed) {
        if (!notificationsAllowed) keepAliveInBackground = false
    }
    // Always defaults to `false` per `(tunnelId, publicEgressEpoch)` so turning master switch OFF -> ON clears prior opt-in (#8081 ①).
    var allowPublicThisTunnel by remember(tunnel.tunnelId, tunnel.publicEgressEpoch) { mutableStateOf(false) }
    LaunchedEffect(tunnel.canOptIntoPublicEgress, tunnel.publicEgressEpoch) {
        if (!tunnel.canOptIntoPublicEgress) allowPublicThisTunnel = false
    }
    val effectivePublicOptIn = allowPublicThisTunnel && tunnel.canOptIntoPublicEgress
    val copy = tunnelApprovalCopy(tunnel, allowPublicChecked = effectivePublicOptIn, classic = classic)

    var remainingMs by remember(tunnel.tunnelId) { mutableLongStateOf(tunnel.approvalRemainingMs.coerceAtLeast(0L)) }
    LaunchedEffect(tunnel.tunnelId) {
        while (remainingMs > 0L) {
            delay(1_000L)
            remainingMs = (remainingMs - 1_000L).coerceAtLeast(0L)
        }
    }
    val expired = remainingMs <= 0L
    val remainingSec = (remainingMs + 999L) / 1_000L

    Column(Modifier.fillMaxSize().background(Theme.base)) {
        NavBar(
            title = "Jump Tunnel Approval",
            leading = { BarWord("Deny", onDeny) },
        )
        Column(
            Modifier
                .weight(1f)
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))
                .padding(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 16.dp),
        ) {
            FormSection(
                footer = copy.stopInstruction,
            ) {
                FormRow(first = true) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(
                            copy.badge,
                            color = if (copy.includesPublic) Theme.failed else Theme.waiting,
                            style = mono(12, FontWeight.SemiBold),
                        )
                        Text(
                            copy.headline,
                            color = Theme.ink,
                            style = plain(15, FontWeight.Medium),
                            maxLines = 4,
                            overflow = TextOverflow.Ellipsis,
                        )
                        copy.costNotice?.let { notice ->
                            Text(
                                notice,
                                color = Theme.failed,
                                style = plain(13, FontWeight.Medium),
                            )
                        }
                    }
                }
            }

            if (tunnel.egressMode == EdgeTunnelEgressMode.LAN_ONLY && tunnel.canOptIntoPublicEgress) {
                FormSection(
                    footer = "默认关闭，仅对本次隧道生效。开启后本次允许同时访问公网地址（如经热点或计费网络可能产生流量费用）；始终拦截回环、本机 IP、云元数据、Fake-IP 与非当前子网私网。",
                ) {
                    ToggleRow(
                        label = "本次同时放行公网出口",
                        checked = effectivePublicOptIn,
                        first = true,
                        onChange = { allowPublicThisTunnel = it && tunnel.canOptIntoPublicEgress },
                    )
                }
            }

            FormSection("Tunnel Scope") {
                DetailField("Requesting Mac", tunnel.requesterName, first = true)
                DetailField("Terminal / Session", tunnel.requesterLabel, monospace = true)
                DetailField(
                    "Allowed Scope",
                    copy.scopeDetail,
                    valueColor = if (copy.includesPublic) Theme.failed else Theme.ink,
                    monospace = true,
                )
                tunnel.dnsServer?.let { dns ->
                    DetailField(if (tunnel.isHotspotLan) "Hotspot DNS Server" else "Wi-Fi DNS Server", dns, monospace = true)
                }
                DetailField("Duration Limit", formatSeconds(tunnel.ttlSec), monospace = true)
                DetailField("Idle Timeout", formatSeconds(tunnel.idleTimeoutSec), monospace = true)
                DetailField(
                    "How to Stop",
                    "随时可在应用顶栏、设置 › Edge Tools 或保活通知栏点击「停止」立即断开",
                )
                DetailField(
                    "Approval Expires",
                    if (expired) "Expired" else "${remainingSec}s remaining",
                    valueColor = if (expired) Theme.failed else Theme.waiting,
                    monospace = true,
                )
            }

            FormSection(
                footer = if (notificationsAllowed) {
                    "默认关闭，仅对本次隧道生效。开启后切后台或息屏将通过常驻通知保持在线（App 主动上锁仍立即断开），随时可在应用顶栏或通知栏一键停止。"
                } else {
                    "需先开启通知权限才可后台保活；未授权时此开关强制关闭，切后台或锁屏将立即断开。"
                },
            ) {
                ToggleRow(
                    label = "后台/息屏保活（通过常驻通知，含一键停止）",
                    checked = keepAliveInBackground && notificationsAllowed,
                    first = true,
                    enabled = notificationsAllowed,
                    onChange = { keepAliveInBackground = it && notificationsAllowed },
                )
            }

            if (expired) {
                FormSection {
                    NoteRow("This jump tunnel request has expired and will not activate.", first = true, color = Theme.failed)
                }
            }
        }

        HairRule()
        Column(
            Modifier
                .fillMaxWidth()
                .background(Theme.base)
                .navigationBarsPadding()
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))
                .padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(
                copy.pinnedSummary,
                color = if (copy.includesPublic) Theme.failed else Theme.secondaryInk,
                style = mono(11, FontWeight.SemiBold),
            )
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                SquareButton(
                    word = "Deny",
                    onClick = onDeny,
                    modifier = Modifier.weight(1f),
                    destructive = true,
                )
                SquareButton(
                    word = if (expired) "Expired" else "Allow",
                    onClick = {
                        onAllow(
                            keepAliveInBackground && notificationsAllowed,
                            effectivePublicOptIn,
                            tunnel.publicEgressEpoch,
                        )
                    },
                    modifier = Modifier.weight(1f),
                    prominent = true,
                    enabled = !expired,
                )
            }
        }
    }
}

/**
 * Persistent top banner shown while one or more jump tunnels are active (`Edge-v1b-Contract-7846.md` §1.1, `#7942 ②`,
 * Classic + Pixel). Explicitly displays total active count, every active tunnel row with its own **Stop** button, and
 * a clearly scoped **Stop All** action whenever 2 tunnels are active concurrently so stopping one never hides the other.
 */
@Composable
fun EdgeActiveTunnelBanner(
    tunnels: List<EdgeTunnelUiItem>,
    onStopOne: (String) -> Unit,
    onStopAll: () -> Unit,
    modifier: Modifier = Modifier,
    applyStatusBarsPadding: Boolean = true,
) {
    if (tunnels.isEmpty()) return
    val classic = LocalLook.current.isClassic
    val shape = RoundedCornerShape(if (classic) 14.dp else 0.dp)
    val multiple = tunnels.size > 1

    Box(
        modifier
            .fillMaxWidth()
            .then(if (applyStatusBarsPadding) Modifier.statusBarsPadding().padding(top = 6.dp) else Modifier)
            .padding(horizontal = 16.dp),
        contentAlignment = Alignment.TopCenter,
    ) {
        Box(Modifier.widthIn(max = 480.dp)) {
            if (!classic) DitherShadow(Modifier.matchParentSize().offset(4.dp, 4.dp))
            Column(
                (if (classic) {
                    Modifier
                        .floatingShadow(shape)
                        .background(Theme.panel, shape)
                        .border(1.dp, Theme.waiting.copy(alpha = 0.45f), shape)
                        .padding(horizontal = 12.dp, vertical = 8.dp)
                } else {
                    Modifier
                        .background(Theme.base)
                        .border(1.dp, Theme.ink)
                        .padding(horizontal = 10.dp, vertical = 7.dp)
                }),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (multiple) {
                    val activeCount = tunnels.count { it.state == EdgeTunnelState.ACTIVE }
                    val connectingCount = tunnels.size - activeCount
                    val headerText = when {
                        connectingCount == 0 && classic -> "Jump Tunnels ($activeCount active)"
                        connectingCount == 0 -> "[TUNNELS · $activeCount ACTIVE]"
                        activeCount == 0 && classic -> "Jump Tunnels ($connectingCount connecting)"
                        activeCount == 0 -> "[TUNNELS · $connectingCount CONNECTING]"
                        classic -> "Jump Tunnels ($activeCount active · $connectingCount connecting)"
                        else -> "[TUNNELS · $activeCount ACTIVE · $connectingCount CONNECTING]"
                    }
                    Row(
                        Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Text(
                            headerText,
                            Modifier.weight(1f),
                            color = Theme.waiting,
                            style = mono(11, FontWeight.SemiBold),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        TunnelStopChip(
                            label = if (classic) "Stop All" else "STOP ALL",
                            classic = classic,
                            onClick = onStopAll,
                        )
                    }
                }
                tunnels.forEachIndexed { idx, tunnel ->
                    if (idx > 0) HairRule()
                    val stateLabel = when (tunnel.state) {
                        EdgeTunnelState.ACTIVE -> "${tunnel.activeStreams} stream${if (tunnel.activeStreams == 1) "" else "s"}"
                        else -> "Connecting…"
                    }
                    Row(
                        Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(
                                if (multiple) {
                                    "${tunnel.requesterName} · ${tunnel.requesterLabel}"
                                } else if (classic) {
                                    "Jump Tunnel (1) · ${tunnel.requesterName}"
                                } else {
                                    "[TUNNEL 1/1 · ${tunnel.requesterName}]"
                                },
                                color = if (multiple) Theme.ink else Theme.waiting,
                                style = mono(11, FontWeight.SemiBold),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Text(
                                "${formatTunnelScope(tunnel)} · $stateLabel" +
                                    if (tunnel.keepAliveInBackground) " · Keep-Alive" else "",
                                color = if (multiple) Theme.secondaryInk else Theme.ink,
                                style = code(12),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        TunnelStopChip(
                            label = if (classic) "Stop" else "STOP",
                            classic = classic,
                            onClick = { onStopOne(tunnel.tunnelId) },
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun TunnelStopChip(
    label: String,
    classic: Boolean,
    onClick: () -> Unit,
) {
    Box(
        Modifier
            .background(Theme.failed, RoundedCornerShape(if (classic) 8.dp else 0.dp))
            .clickable(
                interactionSource = remember { MutableInteractionSource() },
                indication = null,
                role = Role.Button,
                onClick = onClick,
            )
            .padding(horizontal = 10.dp, vertical = 5.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            label,
            color = Theme.base,
            style = mono(12, FontWeight.SemiBold),
        )
    }
}

internal data class TunnelApprovalCopy(
    val badge: String,
    val headline: String,
    val costNotice: String?,
    val scopeDetail: String,
    val stopInstruction: String,
    val pinnedSummary: String,
    val includesPublic: Boolean,
)

/**
 * Pure, unit-testable consent copy builder (`Edge-Public-Egress-Spec-8076.md` §0/§3, `#8081 ②`):
 * - Never labels an unconfirmed non-Wi-Fi network as confirmed cellular.
 * - Keeps scope, public-egress status, potential data cost, duration, and stop instructions unambiguous even with long
 *   custom requester names or large system font sizes.
 */
internal fun tunnelApprovalCopy(
    tunnel: EdgeTunnelUiItem,
    allowPublicChecked: Boolean,
    classic: Boolean = true,
): TunnelApprovalCopy {
    val requesterShort = truncateCodePoints(tunnel.requesterName, 36)
    val ttlText = formatSeconds(tunnel.ttlSec)
    val stopLine = "默认关闭；点击 Allow 前不会建立连接。未开后台保活时切后台或锁屏立即断开，随时可在应用顶栏或设置一键停止。"

    if (tunnel.egressMode == EdgeTunnelEgressMode.PUBLIC_ONLY) {
        val isConfirmedCellular = tunnel.networkTransport == "cellular"
        val badge = when {
            isConfirmedCellular && classic -> "蜂窝网络 · 仅公网出口（可能消耗移动流量）"
            isConfirmedCellular -> "[蜂窝网络 · 仅公网出口 · 可能计费]"
            classic -> "非 Wi-Fi 网络 · 仅公网出口（如经移动网络可能产生流量费用）"
            else -> "[非 Wi-Fi · 仅公网出口 · 可能计费]"
        }
        val headline = if (isConfirmedCellular) {
            "$requesterShort 请求通过本机蜂窝网络访问公网地址（不含局域网），最长 $ttlText。"
        } else {
            "$requesterShort 请求通过本机非 Wi-Fi 网络访问公网地址（不含局域网），最长 $ttlText。"
        }
        val costNotice = if (isConfirmedCellular) {
            "当前为移动蜂窝网络，放行公网出口可能产生移动流量费用；始终拦截回环、本机 IP、云元数据、Fake-IP 与私网。"
        } else {
            "当前未连接私有 Wi-Fi（未确认为蜂窝或以太网，如经移动网络或热点可能产生流量费用）；始终拦截回环、本机 IP、云元数据、Fake-IP 与私网。"
        }
        val pinned = if (isConfirmedCellular) {
            "本次范围：仅公网出口（蜂窝 · 可能计费）· 最长 $ttlText · 顶栏可随时停止"
        } else {
            "本次范围：仅公网出口（非 Wi-Fi · 可能计费）· 最长 $ttlText · 顶栏可随时停止"
        }
        return TunnelApprovalCopy(
            badge = badge,
            headline = headline,
            costNotice = costNotice,
            scopeDetail = "仅公网出口（无局域网访问）",
            stopInstruction = stopLine,
            pinnedSummary = pinned,
            includesPublic = true,
        )
    }

    val isHotspot = tunnel.isHotspotLan
    val subnet = tunnel.allowedSubnet ?: if (isHotspot) "当前个人热点局域网" else "当前 Wi-Fi 局域网"
    val includesPublic = allowPublicChecked && tunnel.canOptIntoPublicEgress
    return if (includesPublic) {
        if (isHotspot) {
            TunnelApprovalCopy(
                badge = if (classic) "热点局域网 + 公网出口" else "[热点局域网 + 公网出口]",
                headline = "$requesterShort 请求访问个人热点 $subnet 并同时放行公网出口，最长 $ttlText。",
                costNotice = "已勾选本次放行公网出口：经个人热点与移动网络可能产生流量费用；仍严格拦截非当前子网私网、本机热点网关、回环、云元数据与 Fake-IP。",
                scopeDetail = "$subnet + 公网出口",
                stopInstruction = stopLine,
                pinnedSummary = "本次范围：$subnet + 公网出口（可能计费）· 最长 $ttlText · 顶栏可随时停止",
                includesPublic = true,
            )
        } else {
            TunnelApprovalCopy(
                badge = if (classic) "Wi-Fi 局域网 + 公网出口" else "[WI-FI 局域网 + 公网出口]",
                headline = "$requesterShort 请求访问 $subnet 并同时放行公网出口，最长 $ttlText。",
                costNotice = "已勾选本次放行公网出口：如当前 Wi-Fi 为个人热点或计费网络可能产生流量费用；仍严格拦截非当前子网私网、回环、云元数据与 Fake-IP。",
                scopeDetail = "$subnet + 公网出口",
                stopInstruction = stopLine,
                pinnedSummary = "本次范围：$subnet + 公网出口（可能计费）· 最长 $ttlText · 顶栏可随时停止",
                includesPublic = true,
            )
        }
    } else {
        if (isHotspot) {
            TunnelApprovalCopy(
                badge = if (classic) "Temporary Hotspot Jump Tunnel" else "[HOTSPOT TUNNEL REQUEST]",
                headline = "$requesterShort 请求仅访问当前个人热点局域网 $subnet（不含公网），最长 $ttlText。",
                costNotice = null,
                scopeDetail = "$subnet（仅当前个人热点局域网，不含公网）",
                stopInstruction = stopLine,
                pinnedSummary = "本次范围：仅热点局域网 $subnet（不含公网）· 最长 $ttlText · 顶栏可随时停止",
                includesPublic = false,
            )
        } else {
            TunnelApprovalCopy(
                badge = if (classic) "Temporary Wi-Fi Jump Tunnel" else "[JUMP TUNNEL REQUEST]",
                headline = "$requesterShort 请求仅访问当前 Wi-Fi 局域网 $subnet（不含公网），最长 $ttlText。",
                costNotice = null,
                scopeDetail = "$subnet（仅当前 Wi-Fi 局域网，不含公网）",
                stopInstruction = stopLine,
                pinnedSummary = "本次范围：仅局域网 $subnet（不含公网）· 最长 $ttlText · 顶栏可随时停止",
                includesPublic = false,
            )
        }
    }
}

/** Unicode code-point-safe truncation so surrogate-pair emoji are never split mid-character (#8093). */
internal fun truncateCodePoints(raw: String, maxCodePoints: Int): String {
    val trimmed = raw.trim()
    if (maxCodePoints <= 0) return ""
    if (trimmed.codePointCount(0, trimmed.length) <= maxCodePoints) return trimmed
    val keep = (maxCodePoints - 1).coerceAtLeast(1)
    val endIdx = trimmed.offsetByCodePoints(0, keep)
    return "${trimmed.substring(0, endIdx)}…"
}

/**
 * User-facing rejection notice for failed jump-tunnel authorization (`#8084`, `#8093`):
 * - Clearly tells the user authorization was NOT granted and the tunnel was stopped.
 * - For HTTP 400 on `PUBLIC_ONLY` (`public_egress_rejected`), notes that the Mac version may be older without falsely
 *   claiming every 400 is strictly a version mismatch; generic `accept_failed` does not blame Mac version.
 */
internal fun tunnelCloseNotice(lastCloseReason: String?): String? = when (lastCloseReason) {
    "egress_unsupported" ->
        "跳板隧道未获授权：Mac 端未确认公网出口范围（可能是 Mac 端版本过旧），已终止；请检查并升级 Mac 端。"
    "public_egress_rejected" ->
        "跳板隧道未获授权：Mac 端拒绝了本次仅公网出口请求（可能因 Mac 端版本较旧暂不支持无 Wi-Fi 公网出口，或参数未通过校验），已终止；请检查 Mac 端版本后重试。"
    "accept_failed", "accept_rejected" ->
        "跳板隧道未获授权：Mac 端未接受本次授权请求，已终止。"
    else -> null
}

internal fun formatTunnelScope(tunnel: EdgeTunnelUiItem): String = when (tunnel.egressMode) {
    EdgeTunnelEgressMode.LAN_ONLY -> tunnel.allowedSubnet ?: "LAN"
    EdgeTunnelEgressMode.PUBLIC_ONLY -> "仅公网出口"
    EdgeTunnelEgressMode.LAN_AND_PUBLIC -> "${tunnel.allowedSubnet ?: "LAN"} + 公网"
}

private fun formatSeconds(sec: Int): String = when {
    sec >= 60 && sec % 60 == 0 -> "${sec / 60}m (${sec}s)"
    sec >= 60 -> "${sec / 60}m ${sec % 60}s (${sec}s)"
    else -> "${sec}s"
}

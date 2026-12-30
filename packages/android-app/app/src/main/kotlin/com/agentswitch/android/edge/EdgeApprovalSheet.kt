package com.agentswitch.android.edge

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.FormPage
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.LabeledRow
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.SquareButton
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.settings.NavRow
import com.agentswitch.android.settings.NoteRow
import com.agentswitch.android.settings.SettingsPage
import com.agentswitch.android.settings.ToggleRow
import com.agentswitch.kit.edge.EdgeConstants
import com.agentswitch.kit.edge.EdgePendingJob
import com.agentswitch.kit.edge.EdgeRiskLevel
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeUiSnapshot
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter

/**
 * Settings › This Phone › Edge Tools (`docs/edge-tools-v0.md §1–§3`, Classic + Pixel dual-theme).
 * Shows the Edge provider toggle (default Off), four-dimensional status, Phase 1 capabilities, and pending approvals.
 */
@Composable
internal fun EdgeSettingsPage(onOpenApproval: (EdgePendingJob) -> Unit) {
    val model = LocalAppModel.current
    val edge = model.edge
    val snap = edge.snapshot

    SettingsPage("Edge Tools") {
        FormSection(footer = "Allows the connected Mac to request foreground-approved network diagnostics and scoped HTTPS calls on this phone. Never runs while locked or in background for new jobs.") {
            ToggleRow("Enable Edge Tools", edge.enabled, first = true) { on ->
                edge.setEnabled(on, model)
            }
        }

        FormSection("Status") {
            val (backhaulWord, backhaulColor) = when (snap.backhaulReady) {
                "ready" -> "Ready" to Theme.done
                "unknown" -> "Checking" to Theme.waiting
                else -> "Offline" to Theme.secondaryInk
            }
            FormRow(first = true) {
                Text("Backhaul", Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1)
                Text(backhaulWord, color = backhaulColor, style = mono(13))
            }
            FormRow {
                Text("Accept New Jobs", Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1)
                Text(
                    if (snap.canAcceptNewJob) "Ready (Unlocked)" else "Paused",
                    color = if (snap.canAcceptNewJob) Theme.done else Theme.secondaryInk,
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

        if (snap.pendingJobs.isNotEmpty()) {
            FormSection("Pending Approvals (${snap.pendingJobs.size})") {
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

        if (snap.capabilities.isNotEmpty()) {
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
    val needsTlsVerify = job.targetOrigin?.startsWith("https://") == true && effectiveIdentity.isNullOrBlank()
    val canApprove = snapshot.canAcceptNewJob && !busy
    val canGrant = canOfferGrant(job.copy(targetIdentity = effectiveIdentity))
    val grantSec = if (job.risk == EdgeRiskLevel.MUTATING) EdgeConstants.MAX_MUTATING_GRANT_TTL_SEC else 3600
    val grantLabel = if (job.risk == EdgeRiskLevel.MUTATING) "Grant 10m" else "Grant 1h"

    FormPage(
        title = "Edge Approval",
        leading = { BarWord("Close", onDismiss, enabled = !busy) },
    ) {
        // Explicit distinction: receiving a notification does NOT grant execution authority (§1.1 #3).
        FormSection(footer = "Notice delivered only — nothing executes on this phone until you explicitly approve below.") {
            FormRow(first = true) {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(
                            if (classic) "Awaiting Approval" else "[AWAITING APPROVAL]",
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
                        job.impactSummary.ifBlank { "${job.method ?: "RUN"} ${job.targetOrigin.orEmpty()}${job.canonicalActionPath}" },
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
            DetailField("Action", listOfNotNull(job.method, job.canonicalActionPath.takeIf { it.isNotBlank() }).joinToString(" ").ifBlank { "/" }, monospace = true)
            DetailField("Credential", "${job.credentialRef.ifBlank { "none" }} (${job.credentialVersion.ifBlank { "none" }})", monospace = true)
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

        error?.let { msg ->
            FormSection {
                NoteRow(msg, first = true, color = Theme.failed)
            }
        }

        Column(
            Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            if (needsTlsVerify) {
                SquareButton(
                    word = if (busy) "Verifying TLS…" else "Verify TLS Identity",
                    onClick = onVerifyIdentity,
                    modifier = Modifier.fillMaxWidth(),
                    enabled = canApprove,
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

/** Persistent grants are disallowed for unpinned / plaintext HTTP targets (§2.2). */
internal fun canOfferGrant(job: EdgePendingJob): Boolean {
    val origin = job.targetOrigin ?: return true
    if (origin.startsWith("http://")) return false
    return job.targetIdentity?.startsWith("tls_sha256:") == true
}

private fun formatDeadline(deadlineAt: Long): String {
    if (deadlineAt <= 0L) return "None"
    return runCatching {
        DateTimeFormatter.ofPattern("HH:mm:ss").withZone(ZoneId.systemDefault()).format(Instant.ofEpochMilli(deadlineAt))
    }.getOrDefault(deadlineAt.toString())
}

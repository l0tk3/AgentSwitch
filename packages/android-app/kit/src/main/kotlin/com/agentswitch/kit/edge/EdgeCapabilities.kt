package com.agentswitch.kit.edge

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject

/**
 * Phase 1 Android built-in mobile capability manifests (`docs/edge-tools-v0.md §3.2`):
 * - `mobile.net.path` (`observe`)
 * - `mobile.net.diag` (`scoped_read`)
 * - `mobile.net.http` (`scoped_read` / `mutating`)
 *
 * Static contract fields are hashed into `manifestHash` (excluding dynamic `runtimeAvailability`).
 */
object EdgeCapabilities {
    const val MOBILE_NET_PATH = "mobile.net.path"
    const val MOBILE_NET_DIAG = "mobile.net.diag"
    const val MOBILE_NET_HTTP = "mobile.net.http"

    fun phase1Manifests(
        pathAvailability: EdgeRuntimeAvailability = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire),
        localNetworkAvailability: EdgeRuntimeAvailability = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire),
        hasLocalDeviceSecrets: Boolean = false,
    ): List<EdgeCapabilityManifest> = listOf(
        EdgeCapabilityManifest(
            id = MOBILE_NET_PATH,
            version = "1",
            title = "Mobile Network Path",
            summary = "Return existing OS network path observations (transport, interface scope, backhaul status) without implicit probing.",
            riskFloor = EdgeRiskLevel.OBSERVE.wire,
            modes = listOf("oneshot"),
            cancelable = false,
            supportsStream = false,
            targetSpec = EdgeCapabilityTargetSpec(required = false, kind = "none"),
            authModes = listOf("none"),
            limits = EdgeCapabilityLimits(maxTimeoutSec = 10, maxRequestBytes = 4096, maxResponseBytes = 32768),
            runtimeAvailability = pathAvailability,
            paramsSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put("properties", JsonObject(emptyMap()))
                put("additionalProperties", JsonPrimitive(false))
            },
            resultSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put(
                    "properties",
                    buildJsonObject {
                        put("transport", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("metered", buildJsonObject { put("type", JsonPrimitive("boolean")) })
                        put("validated", buildJsonObject { put("type", JsonPrimitive("boolean")) })
                        put("hasVpn", buildJsonObject { put("type", JsonPrimitive("boolean")) })
                        put("networkEpoch", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("string"), JsonPrimitive("null")))) })
                        put("interfaces", buildJsonObject { put("type", JsonPrimitive("array")) })
                        put("observedAt", buildJsonObject { put("type", JsonPrimitive("number")) })
                    },
                )
            },
            approvalTemplate = EdgeApprovalTemplate(
                action = "Read current mobile network path summary",
                extraFields = listOf("impactSummary"),
            ),
        ),
        EdgeCapabilityManifest(
            id = MOBILE_NET_DIAG,
            version = "1",
            title = "Mobile Network Diagnostic",
            summary = "Perform SSRF-guarded single-network DNS, TCP, and TLS SHA-256 certificate diagnostic with staged timings.",
            riskFloor = EdgeRiskLevel.SCOPED_READ.wire,
            modes = listOf("oneshot"),
            cancelable = true,
            supportsStream = false,
            targetSpec = EdgeCapabilityTargetSpec(
                required = true,
                kind = "origin",
                schemes = listOf("https", "http"),
                identityPinning = listOf("tls_sha256"),
            ),
            authModes = listOf("none"),
            limits = EdgeCapabilityLimits(maxTimeoutSec = 30, maxRequestBytes = 4096, maxResponseBytes = 65536),
            runtimeAvailability = localNetworkAvailability,
            paramsSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put(
                    "properties",
                    buildJsonObject {
                        put(
                            "timeoutSec",
                            buildJsonObject {
                                put("type", JsonPrimitive("number"))
                                put("minimum", JsonPrimitive(1))
                                put("maximum", JsonPrimitive(30))
                            },
                        )
                    },
                )
                put("additionalProperties", JsonPrimitive(false))
            },
            resultSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put(
                    "properties",
                    buildJsonObject {
                        put("origin", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("resolvedIps", buildJsonObject { put("type", JsonPrimitive("array")) })
                        put("connectedIp", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("port", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("dnsMs", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("tcpMs", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("tlsMs", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("number"), JsonPrimitive("null")))) })
                        put("tlsIdentity", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("string"), JsonPrimitive("null")))) })
                    },
                )
            },
            approvalTemplate = EdgeApprovalTemplate(
                action = "Diagnose DNS/TCP/TLS connectivity to {{target.origin}}",
                extraFields = listOf("impactSummary"),
            ),
        ),
        EdgeCapabilityManifest(
            id = MOBILE_NET_HTTP,
            version = "1",
            title = "Mobile Scoped HTTPS Request",
            summary = "Send one SSRF-guarded HTTPS request bound to one network with no automatic redirects and local redaction.",
            riskFloor = EdgeRiskLevel.SCOPED_READ.wire,
            modes = listOf("oneshot"),
            cancelable = true,
            supportsStream = false,
            targetSpec = EdgeCapabilityTargetSpec(
                required = true,
                kind = "origin",
                schemes = listOf("https"),
                identityPinning = listOf("tls_sha256"),
            ),
            // Do not advertise `local_device_secret` unless the device has enrolled field credentials (#6703).
            authModes = if (hasLocalDeviceSecrets) listOf("none", "local_device_secret") else listOf("none"),
            limits = EdgeCapabilityLimits(
                maxTimeoutSec = 30,
                maxRequestBytes = 65536,
                maxResponseBytes = EdgeConstants.MAX_EDGE_RESULT_BYTES,
            ),
            runtimeAvailability = localNetworkAvailability,
            paramsSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put("required", buildJsonArray { add(JsonPrimitive("method")); add(JsonPrimitive("path")) })
                put(
                    "properties",
                    buildJsonObject {
                        put(
                            "method",
                            buildJsonObject {
                                put("type", JsonPrimitive("string"))
                                put(
                                    "enum",
                                    buildJsonArray {
                                        add(JsonPrimitive("GET"))
                                        add(JsonPrimitive("HEAD"))
                                        add(JsonPrimitive("POST"))
                                        add(JsonPrimitive("PUT"))
                                        add(JsonPrimitive("PATCH"))
                                        add(JsonPrimitive("DELETE"))
                                    },
                                )
                            },
                        )
                        put(
                            "path",
                            buildJsonObject {
                                put("type", JsonPrimitive("string"))
                                put("minLength", JsonPrimitive(1))
                                put("maxLength", JsonPrimitive(2048))
                            },
                        )
                        put("headers", buildJsonObject { put("type", JsonPrimitive("object")) })
                        put(
                            "body",
                            buildJsonObject {
                                put("type", JsonPrimitive("string"))
                                put("maxLength", JsonPrimitive(65536))
                            },
                        )
                        put("expectedTlsIdentity", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("credentialRef", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put(
                            "authScheme",
                            buildJsonObject {
                                put("type", JsonPrimitive("string"))
                                put("enum", buildJsonArray { add(JsonPrimitive("bearer")); add(JsonPrimitive("basic")) })
                            },
                        )
                    },
                )
                put("additionalProperties", JsonPrimitive(false))
            },
            resultSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put(
                    "properties",
                    buildJsonObject {
                        put("status", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("headers", buildJsonObject { put("type", JsonPrimitive("object")) })
                        put("body", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("connectedIp", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("tlsIdentity", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("string"), JsonPrimitive("null")))) })
                        put("redirectBlocked", buildJsonObject { put("type", JsonPrimitive("boolean")) })
                        put("redactedCount", buildJsonObject { put("type", JsonPrimitive("number")) })
                    },
                )
            },
            approvalTemplate = EdgeApprovalTemplate(
                action = "Send {{method}} request to {{target.origin}}{{path}}",
                extraFields = listOf("impactSummary"),
            ),
        ),
    )

    /** Pure policy helper for Android `targetSdk 36 / 37` local network runtime availability (§3.2). */
    fun evaluateLocalNetworkAvailability(
        sdkInt: Int,
        targetSdk: Int,
        permissionGranted: Boolean,
        permanentlyDenied: Boolean,
        hasActiveNetwork: Boolean,
    ): EdgeRuntimeAvailability {
        if (!hasActiveNetwork) {
            return EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "no_active_network")
        }
        // Android 17+ (`targetSdk >= 37` & running on API 37+) requires explicit `ACCESS_LOCAL_NETWORK`.
        if (sdkInt >= 37 && targetSdk >= 37) {
            return when {
                permissionGranted -> EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
                permanentlyDenied -> EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "permission_denied")
                else -> EdgeRuntimeAvailability(EdgeRuntimeStatus.NEEDS_USER_ACTION.wire, reason = "android_local_network_permission_required")
            }
        }
        // On targetSdk <= 36 (Android 10-16), do NOT prematurely request ACCESS_LOCAL_NETWORK (§3.2).
        return EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
    }
}

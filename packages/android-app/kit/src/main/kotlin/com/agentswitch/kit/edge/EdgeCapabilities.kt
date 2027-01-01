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
    const val MOBILE_NET_TCP_BATCH = "mobile.net.tcp_batch"
    const val MOBILE_NET_TCP = "mobile.net.tcp"
    const val MOBILE_NET_DNS = "mobile.net.dns"
    const val MOBILE_NET_UDP = "mobile.net.udp"

    /** Capabilities that strictly declare `authModes = ["none"]` and hard-reject any credentialRef != "none" (§1.3). */
    val NO_CREDENTIAL_CAPABILITIES: Set<String> = setOf(
        MOBILE_NET_PATH,
        MOBILE_NET_DIAG,
        MOBILE_NET_TCP_BATCH,
        MOBILE_NET_TCP,
        MOBILE_NET_DNS,
        MOBILE_NET_UDP,
    )

    /** Capabilities using `targetSpec.kind == "host_port"` (§1.2). */
    val HOST_PORT_CAPABILITIES: Set<String> = setOf(
        MOBILE_NET_TCP,
        MOBILE_NET_UDP,
    )

    /** Non-HTTPS raw L4 / host_port primitives that MUST NOT receive persistent grants (§1.3). */
    val NON_GRANTABLE_CAPABILITIES: Set<String> = setOf(
        MOBILE_NET_TCP_BATCH,
        MOBILE_NET_TCP,
        MOBILE_NET_DNS,
        MOBILE_NET_UDP,
    )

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
                        put("localNetworkPermission", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("wifi", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("object"), JsonPrimitive("null")))) })
                        put("hotspot", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("object"), JsonPrimitive("null")))) })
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
        EdgeCapabilityManifest(
            id = MOBILE_NET_TCP_BATCH,
            version = "1",
            title = "Mobile LAN TCP Batch Probe",
            summary = "Concurrently probe literal IP:port targets inside the active Wi-Fi private subnet via physical Wi-Fi binding with optional banner grab and TLS SHA-256 inspection.",
            riskFloor = EdgeRiskLevel.SCOPED_READ.wire,
            modes = listOf("oneshot"),
            cancelable = true,
            supportsStream = false,
            targetSpec = EdgeCapabilityTargetSpec(required = false, kind = "none"),
            authModes = listOf("none"),
            limits = EdgeCapabilityLimits(maxTimeoutSec = 20, maxRequestBytes = 32768, maxResponseBytes = 262144),
            runtimeAvailability = localNetworkAvailability,
            paramsSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put("required", buildJsonArray { add(JsonPrimitive("targets")) })
                put("additionalProperties", JsonPrimitive(false))
                put(
                    "properties",
                    buildJsonObject {
                        put(
                            "targets",
                            buildJsonObject {
                                put("type", JsonPrimitive("array"))
                                put("minItems", JsonPrimitive(1))
                                put("maxItems", JsonPrimitive(256))
                                put(
                                    "items",
                                    buildJsonObject {
                                        put("type", JsonPrimitive("object"))
                                        put("required", buildJsonArray { add(JsonPrimitive("ip")); add(JsonPrimitive("port")) })
                                        put("additionalProperties", JsonPrimitive(false))
                                        put(
                                            "properties",
                                            buildJsonObject {
                                                put(
                                                    "ip",
                                                    buildJsonObject {
                                                        put("type", JsonPrimitive("string"))
                                                        put("minLength", JsonPrimitive(3))
                                                        put("maxLength", JsonPrimitive(64))
                                                    },
                                                )
                                                put(
                                                    "port",
                                                    buildJsonObject {
                                                        put("type", JsonPrimitive("integer"))
                                                        put("minimum", JsonPrimitive(1))
                                                        put("maximum", JsonPrimitive(65535))
                                                    },
                                                )
                                            },
                                        )
                                    },
                                )
                            },
                        )
                        put(
                            "timeoutMs",
                            buildJsonObject {
                                put("type", JsonPrimitive("integer"))
                                put("minimum", JsonPrimitive(150))
                                put("maximum", JsonPrimitive(2000))
                            },
                        )
                        put(
                            "concurrency",
                            buildJsonObject {
                                put("type", JsonPrimitive("integer"))
                                put("minimum", JsonPrimitive(1))
                                put("maximum", JsonPrimitive(32))
                            },
                        )
                        put(
                            "grabBannerBytes",
                            buildJsonObject {
                                put("type", JsonPrimitive("integer"))
                                put("minimum", JsonPrimitive(0))
                                put("maximum", JsonPrimitive(512))
                            },
                        )
                        put("probeTls", buildJsonObject { put("type", JsonPrimitive("boolean")) })
                    },
                )
            },
            resultSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put(
                    "properties",
                    buildJsonObject {
                        put("networkEpoch", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("string"), JsonPrimitive("null")))) })
                        put("wifiCidr", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("durationMs", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("completedCount", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("totalCount", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("truncated", buildJsonObject { put("type", JsonPrimitive("boolean")) })
                        put("truncationReason", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("string"), JsonPrimitive("null")))) })
                        put("results", buildJsonObject { put("type", JsonPrimitive("array")) })
                    },
                )
            },
            approvalTemplate = EdgeApprovalTemplate(
                action = "Probe TCP ports on the current Wi-Fi LAN subnet",
                extraFields = listOf("impactSummary"),
            ),
        ),
        EdgeCapabilityManifest(
            id = MOBILE_NET_TCP,
            version = "1",
            title = "Mobile Scoped TCP Exchange",
            summary = "Open one SSRF-guarded TCP/TLS connection to a host:port target (bound to physical Wi-Fi for private IPs) and run bounded send/receive exchanges.",
            riskFloor = EdgeRiskLevel.SCOPED_READ.wire,
            modes = listOf("oneshot"),
            cancelable = true,
            supportsStream = false,
            targetSpec = EdgeCapabilityTargetSpec(
                required = true,
                kind = "host_port",
                identityPinning = listOf("tls_sha256"),
            ),
            authModes = listOf("none"),
            limits = EdgeCapabilityLimits(maxTimeoutSec = 15, maxRequestBytes = 65536, maxResponseBytes = 65536),
            runtimeAvailability = localNetworkAvailability,
            paramsSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put("additionalProperties", JsonPrimitive(false))
                put(
                    "properties",
                    buildJsonObject {
                        put("tls", buildJsonObject { put("type", JsonPrimitive("boolean")) })
                        put("sni", buildJsonObject { put("type", JsonPrimitive("string")); put("maxLength", JsonPrimitive(253)) })
                        put("expectedTlsIdentity", buildJsonObject { put("type", JsonPrimitive("string")); put("maxLength", JsonPrimitive(128)) })
                        put(
                            "connectTimeoutMs",
                            buildJsonObject {
                                put("type", JsonPrimitive("integer"))
                                put("minimum", JsonPrimitive(150))
                                put("maximum", JsonPrimitive(10000))
                            },
                        )
                        put(
                            "exchanges",
                            buildJsonObject {
                                put("type", JsonPrimitive("array"))
                                put("maxItems", JsonPrimitive(4))
                                put(
                                    "items",
                                    buildJsonObject {
                                        put("type", JsonPrimitive("object"))
                                        put("additionalProperties", JsonPrimitive(false))
                                        put(
                                            "properties",
                                            buildJsonObject {
                                                put("sendBase64", buildJsonObject { put("type", JsonPrimitive("string")); put("maxLength", JsonPrimitive(87384)) })
                                                put("readMaxBytes", buildJsonObject { put("type", JsonPrimitive("integer")); put("minimum", JsonPrimitive(0)); put("maximum", JsonPrimitive(65536)) })
                                                put("readTimeoutMs", buildJsonObject { put("type", JsonPrimitive("integer")); put("minimum", JsonPrimitive(50)); put("maximum", JsonPrimitive(10000)) })
                                                put("delimiterBase64", buildJsonObject { put("type", JsonPrimitive("string")); put("maxLength", JsonPrimitive(128)) })
                                                put("idleMs", buildJsonObject { put("type", JsonPrimitive("integer")); put("minimum", JsonPrimitive(20)); put("maximum", JsonPrimitive(3000)) })
                                            },
                                        )
                                    },
                                )
                            },
                        )
                    },
                )
            },
            resultSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put(
                    "properties",
                    buildJsonObject {
                        put("connected", buildJsonObject { put("type", JsonPrimitive("boolean")) })
                        put("status", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("connectedIp", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("string"), JsonPrimitive("null")))) })
                        put("port", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("connectMs", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("tlsMs", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("number"), JsonPrimitive("null")))) })
                        put("tlsIdentity", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("string"), JsonPrimitive("null")))) })
                        put("exchanges", buildJsonObject { put("type", JsonPrimitive("array")) })
                    },
                )
            },
            approvalTemplate = EdgeApprovalTemplate(
                action = "Open TCP connection to {{target.origin}}",
                extraFields = listOf("impactSummary"),
            ),
        ),
        EdgeCapabilityManifest(
            id = MOBILE_NET_DNS,
            version = "1",
            title = "Mobile Unicast DNS Query",
            summary = "Send RFC 1035 unicast DNS queries (UDP with TCP fallback) to the active Wi-Fi DNS server or an explicit SSRF-guarded server IP.",
            riskFloor = EdgeRiskLevel.SCOPED_READ.wire,
            modes = listOf("oneshot"),
            cancelable = true,
            supportsStream = false,
            targetSpec = EdgeCapabilityTargetSpec(required = false, kind = "none"),
            authModes = listOf("none"),
            limits = EdgeCapabilityLimits(maxTimeoutSec = 10, maxRequestBytes = 4096, maxResponseBytes = 32768),
            runtimeAvailability = localNetworkAvailability,
            paramsSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put("required", buildJsonArray { add(JsonPrimitive("name")) })
                put("additionalProperties", JsonPrimitive(false))
                put(
                    "properties",
                    buildJsonObject {
                        put(
                            "name",
                            buildJsonObject {
                                put("type", JsonPrimitive("string"))
                                put("minLength", JsonPrimitive(1))
                                put("maxLength", JsonPrimitive(253))
                            },
                        )
                        put(
                            "recordTypes",
                            buildJsonObject {
                                put("type", JsonPrimitive("array"))
                                put("minItems", JsonPrimitive(1))
                                put("maxItems", JsonPrimitive(6))
                                put(
                                    "items",
                                    buildJsonObject {
                                        put("type", JsonPrimitive("string"))
                                        put(
                                            "enum",
                                            buildJsonArray {
                                                add(JsonPrimitive("A"))
                                                add(JsonPrimitive("AAAA"))
                                                add(JsonPrimitive("PTR"))
                                                add(JsonPrimitive("SRV"))
                                                add(JsonPrimitive("TXT"))
                                                add(JsonPrimitive("CNAME"))
                                            },
                                        )
                                    },
                                )
                            },
                        )
                        put(
                            "server",
                            buildJsonObject {
                                put("type", JsonPrimitive("string"))
                                put("minLength", JsonPrimitive(3))
                                put("maxLength", JsonPrimitive(64))
                            },
                        )
                        put(
                            "transport",
                            buildJsonObject {
                                put("type", JsonPrimitive("string"))
                                put("enum", buildJsonArray { add(JsonPrimitive("udp")); add(JsonPrimitive("tcp")) })
                            },
                        )
                        put(
                            "timeoutMs",
                            buildJsonObject {
                                put("type", JsonPrimitive("integer"))
                                put("minimum", JsonPrimitive(200))
                                put("maximum", JsonPrimitive(5000))
                            },
                        )
                    },
                )
            },
            resultSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put(
                    "properties",
                    buildJsonObject {
                        put("server", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("transport", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("name", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("durationMs", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("queries", buildJsonObject { put("type", JsonPrimitive("array")) })
                    },
                )
            },
            approvalTemplate = EdgeApprovalTemplate(
                action = "Send DNS query from this phone",
                extraFields = listOf("impactSummary"),
            ),
        ),
        EdgeCapabilityManifest(
            id = MOBILE_NET_UDP,
            version = "1",
            title = "Mobile Unicast UDP Exchange",
            summary = "Send one unicast UDP datagram to a host:port target (physical Wi-Fi bound for private IPs, blocking multicast/broadcast) and optionally wait for one reply.",
            riskFloor = EdgeRiskLevel.SCOPED_READ.wire,
            modes = listOf("oneshot"),
            cancelable = true,
            supportsStream = false,
            targetSpec = EdgeCapabilityTargetSpec(required = true, kind = "host_port"),
            authModes = listOf("none"),
            limits = EdgeCapabilityLimits(maxTimeoutSec = 10, maxRequestBytes = 4096, maxResponseBytes = 16384),
            runtimeAvailability = localNetworkAvailability,
            paramsSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put("required", buildJsonArray { add(JsonPrimitive("payloadBase64")) })
                put("additionalProperties", JsonPrimitive(false))
                put(
                    "properties",
                    buildJsonObject {
                        put(
                            "payloadBase64",
                            buildJsonObject {
                                put("type", JsonPrimitive("string"))
                                put("minLength", JsonPrimitive(1))
                                put("maxLength", JsonPrimitive(2048))
                            },
                        )
                        put(
                            "readTimeoutMs",
                            buildJsonObject {
                                put("type", JsonPrimitive("integer"))
                                put("minimum", JsonPrimitive(100))
                                put("maximum", JsonPrimitive(5000))
                            },
                        )
                        put(
                            "maxResponseBytes",
                            buildJsonObject {
                                put("type", JsonPrimitive("integer"))
                                put("minimum", JsonPrimitive(0))
                                put("maximum", JsonPrimitive(8192))
                            },
                        )
                    },
                )
            },
            resultSchema = buildJsonObject {
                put("type", JsonPrimitive("object"))
                put(
                    "properties",
                    buildJsonObject {
                        put("status", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("connectedIp", buildJsonObject { put("type", JsonPrimitive("string")) })
                        put("port", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("rttMs", buildJsonObject { put("type", JsonPrimitive("number")) })
                        put("receivedBase64", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("string"), JsonPrimitive("null")))) })
                        put("peerIp", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("string"), JsonPrimitive("null")))) })
                        put("peerPort", buildJsonObject { put("type", JsonArray(listOf(JsonPrimitive("number"), JsonPrimitive("null")))) })
                    },
                )
            },
            approvalTemplate = EdgeApprovalTemplate(
                action = "Send unicast UDP datagram to {{target.origin}}",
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

package com.agentswitch.android.edge

import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgePendingJob
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class EdgeApprovalPolicyTest {
    private fun baseJob(targetOrigin: String?, targetIdentity: String?): EdgePendingJob = EdgePendingJob(
        jobId = "j1",
        providerId = "device:d1",
        pairingEpoch = "pe-1",
        capabilityId = EdgeCapabilities.MOBILE_NET_HTTP,
        manifestHash = "mh",
        requesterScope = "local:terminal:t1:se1",
        targetOrigin = targetOrigin,
        targetIdentity = targetIdentity,
        paramsDigest = "pd",
    )

    @Test
    fun grantRequiresTlsSha256IdentityForNetworkTargetsAndRejectsPlaintextHttp() {
        assertTrue(canOfferGrant(baseJob(null, null)))
        assertFalse(canOfferGrant(baseJob("http://192.168.1.42:8080", null)))
        assertFalse(canOfferGrant(baseJob("http://192.168.1.42:8080", "tls_sha256:abc")))
        assertFalse(canOfferGrant(baseJob("https://192.168.1.42:8443", null)))
        assertFalse(canOfferGrant(baseJob("https://192.168.1.42:8443", "service_id:unverified")))
        assertTrue(canOfferGrant(baseJob("https://192.168.1.42:8443", "tls_sha256:9f86d081")))
        // Foreground single-use confirmation for an unverified queued job MUST NEVER offer TTL grants (#6911).
        assertFalse(canOfferGrant(baseJob(null, null).copy(executionState = "queued")))
        assertFalse(canOfferGrant(baseJob("https://192.168.1.42:8443", "tls_sha256:9f86d081").copy(executionState = "queued")))
        // Edge v1a raw L4 & host_port primitives MUST NEVER offer persistent TTL grants (§1.3).
        assertFalse(canOfferGrant(baseJob("192.168.31.10:22", "tls_sha256:9f86d081").copy(capabilityId = EdgeCapabilities.MOBILE_NET_TCP)))
        assertFalse(canOfferGrant(baseJob("192.168.31.10:5353", null).copy(capabilityId = EdgeCapabilities.MOBILE_NET_UDP)))
        assertFalse(canOfferGrant(baseJob(null, null).copy(capabilityId = EdgeCapabilities.MOBILE_NET_TCP_BATCH)))
        assertFalse(canOfferGrant(baseJob(null, null).copy(capabilityId = EdgeCapabilities.MOBILE_NET_DNS)))
    }

    @Test
    fun wifiInfoFiltersFakeIpAndContainsOnlyNonPiiFields() {
        val info = AndroidEdgeNetwork.buildWifiInfo(
            interfaceName = "wlan0",
            ipv4Links = listOf("198.18.0.1" to 15, "192.168.31.42" to 24),
            ipv6Addrs = listOf("fe80::1234", "::1", "fd00:0000::0042"),
            gateways = listOf("198.18.0.2", "192.168.31.1"),
            dnsServers = listOf("198.18.0.2", "192.168.31.1", "1.1.1.1"),
            vpnActive = true,
            vpnLockdown = false,
        )
        assertTrue(info.available)
        assertEquals("wlan0", info.interfaceName)
        assertEquals("192.168.31.42", info.ipv4)
        assertEquals(24, info.prefixLength)
        assertEquals("192.168.31.0/24", info.cidr)
        assertEquals(listOf("fd00::42"), info.ipv6)
        assertEquals("192.168.31.1", info.gateway)
        assertEquals(listOf("192.168.31.1", "1.1.1.1"), info.dnsServers)
        assertTrue(info.vpnActive)
        assertFalse(info.vpnLockdown)
        val json = info.toJson()
        assertFalse("ssid" in json.keys)
        assertFalse("bssid" in json.keys)
        assertFalse("mac" in json.keys)

        // When only Fake-IP is present, ipv4/cidr/gateway/dnsServers are excluded cleanly.
        val fakeOnly = AndroidEdgeNetwork.buildWifiInfo(
            interfaceName = "wlan0",
            ipv4Links = listOf("198.18.0.5" to 15),
            ipv6Addrs = emptyList(),
            gateways = listOf("198.18.0.1"),
            dnsServers = listOf("198.18.0.2"),
            vpnActive = true,
            vpnLockdown = false,
        )
        assertNull(fakeOnly.ipv4)
        assertNull(fakeOnly.cidr)
        assertNull(fakeOnly.gateway)
        assertTrue(fakeOnly.dnsServers.isEmpty())
    }

    @Test
    fun localNetworkPermissionMapsExactOsStates() {
        assertEquals("granted", AndroidEdgeNetwork.evaluateLocalNetworkPermission(sdkInt = 36, targetSdk = 36, permissionGranted = false, permanentlyDenied = true))
        assertEquals("granted", AndroidEdgeNetwork.evaluateLocalNetworkPermission(sdkInt = 37, targetSdk = 36, permissionGranted = false, permanentlyDenied = false))
        assertEquals("undetermined", AndroidEdgeNetwork.evaluateLocalNetworkPermission(sdkInt = 37, targetSdk = 37, permissionGranted = false, permanentlyDenied = false))
        assertEquals("denied", AndroidEdgeNetwork.evaluateLocalNetworkPermission(sdkInt = 37, targetSdk = 37, permissionGranted = false, permanentlyDenied = true))
        assertEquals("granted", AndroidEdgeNetwork.evaluateLocalNetworkPermission(sdkInt = 37, targetSdk = 37, permissionGranted = true, permanentlyDenied = false))
    }

    @Test
    fun opaqueCredentialVersionIsRandomAndUniquePerSave() {
        val v1 = EdgeCredentialStore.generateOpaqueVersion()
        val v2 = EdgeCredentialStore.generateOpaqueVersion()
        assertTrue(v1.startsWith("v1:"))
        assertTrue(v1.length == 35)
        assertNotEquals(v1, v2)
    }
}

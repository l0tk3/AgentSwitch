package com.agentswitch.android.edge

import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgePendingJob
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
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

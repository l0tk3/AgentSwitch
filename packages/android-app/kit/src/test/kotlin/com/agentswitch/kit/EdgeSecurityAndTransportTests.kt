package com.agentswitch.kit

import com.agentswitch.kit.edge.EdgeErrorCode
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeFieldCredentialProvider
import com.agentswitch.kit.edge.EdgeFieldTransport
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgeRedactor
import com.agentswitch.kit.edge.EdgeSsrfGuard
import java.net.InetAddress
import java.security.cert.X509Certificate
import java.util.Base64
import javax.net.SocketFactory
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import okio.Buffer
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/**
 * Security tests for Android Edge SSRF guard, isolated single-network field transport (TLS pinning, no redirects,
 * network-lost abort, deferred credential injection), and local fail-closed redaction.
 */
class EdgeSecurityAndTransportTests {
    @Test
    fun ssrfGuardBlocksAmbiguousIpsTraversalIpv6TransitionsControlPortsAndMixedDualStack() {
        // Ambiguous IPv4 spellings & userinfo.
        for (bad in listOf("https://0177.0.0.1", "https://0x7f.0.0.1", "https://127.1", "https://2130706433", "https://user@example.com", "https://example.com/path")) {
            val err = assertFailsWith<EdgeException>("Expected block for $bad") {
                EdgeSsrfGuard.parseStructuredTarget(bad, "/")
            }
            assertEquals(EdgeErrorCode.EDGE_SSRF_BLOCKED, err.code)
        }
        // Path traversal & fragments.
        for (badPath in listOf("../secret", "/a/../b", "/%2e%2e/secret", "/a%5cb", "/ok#frag", "//evil.com/x", "http://evil.com")) {
            val err = assertFailsWith<EdgeException>("Expected path block for $badPath") {
                EdgeSsrfGuard.assertSafeRelativePath(badPath)
            }
            assertEquals(EdgeErrorCode.EDGE_SSRF_BLOCKED, err.code)
        }
        // IP classifications.
        assertEquals(EdgeSsrfGuard.IpClass.FORBIDDEN, EdgeSsrfGuard.classifyIp("127.0.0.1"))
        assertEquals(EdgeSsrfGuard.IpClass.FORBIDDEN, EdgeSsrfGuard.classifyIp("::ffff:127.0.0.1"))
        assertEquals(EdgeSsrfGuard.IpClass.FORBIDDEN, EdgeSsrfGuard.classifyIp("::ffff:7f00:1"))
        assertEquals(EdgeSsrfGuard.IpClass.FORBIDDEN, EdgeSsrfGuard.classifyIp("169.254.169.254"))
        assertEquals(EdgeSsrfGuard.IpClass.FORBIDDEN, EdgeSsrfGuard.classifyIp("fd00:ec2::254"))
        assertEquals(EdgeSsrfGuard.IpClass.FORBIDDEN, EdgeSsrfGuard.classifyIp("64:ff9b::7f00:1"))
        assertEquals(EdgeSsrfGuard.IpClass.FORBIDDEN, EdgeSsrfGuard.classifyIp("2002:7f00:1::1"))
        assertEquals(EdgeSsrfGuard.IpClass.FORBIDDEN, EdgeSsrfGuard.classifyIp("2001::1"))
        assertEquals(EdgeSsrfGuard.IpClass.FORBIDDEN, EdgeSsrfGuard.classifyIp("fe80::1"))
        assertEquals(EdgeSsrfGuard.IpClass.FORBIDDEN, EdgeSsrfGuard.classifyIp("192.168.1.10", localIps = setOf("192.168.1.10")))
        assertEquals(EdgeSsrfGuard.IpClass.PRIVATE_LAN, EdgeSsrfGuard.classifyIp("192.168.1.42"))
        assertEquals(EdgeSsrfGuard.IpClass.PRIVATE_LAN, EdgeSsrfGuard.classifyIp("10.1.2.3"))
        assertEquals(EdgeSsrfGuard.IpClass.PRIVATE_LAN, EdgeSsrfGuard.classifyIp("fc00::1234"))
        assertEquals(EdgeSsrfGuard.IpClass.PUBLIC, EdgeSsrfGuard.classifyIp("93.184.216.34"))

        // Mixed dual-stack (1 public + 1 loopback) -> whole request blocked.
        val target = EdgeSsrfGuard.parseStructuredTarget("https://example.com", "/ok")
        val mixedErr = assertFailsWith<EdgeException> {
            EdgeSsrfGuard.validateResolvedAddresses(
                target,
                listOf(InetAddress.getByName("93.184.216.34"), InetAddress.getByName("127.0.0.1")),
                EdgeSsrfGuard.Policy(allowApprovedPrivate = true, localInterfaceIps = emptySet()),
            )
        }
        assertEquals(EdgeErrorCode.EDGE_SSRF_BLOCKED, mixedErr.code)

        // Private LAN blocked unless explicitly allowApprovedPrivate = true.
        val lanTarget = EdgeSsrfGuard.parseStructuredTarget("https://192.168.1.42:8443", "/health")
        assertFailsWith<EdgeException> {
            EdgeSsrfGuard.validateResolvedAddresses(
                lanTarget,
                listOf(InetAddress.getByName("192.168.1.42")),
                EdgeSsrfGuard.Policy(allowApprovedPrivate = false, localInterfaceIps = emptySet()),
            )
        }
        EdgeSsrfGuard.validateResolvedAddresses(
            lanTarget,
            listOf(InetAddress.getByName("192.168.1.42")),
            EdgeSsrfGuard.Policy(allowApprovedPrivate = true, localInterfaceIps = emptySet()),
        )

        // Control ports always blocked.
        val ctrlTarget = EdgeSsrfGuard.parseStructuredTarget("https://93.184.216.34:4713", "/health")
        assertFailsWith<EdgeException> {
            EdgeSsrfGuard.validateResolvedAddresses(
                ctrlTarget,
                listOf(InetAddress.getByName("93.184.216.34")),
                EdgeSsrfGuard.Policy(allowApprovedPrivate = true, localInterfaceIps = emptySet()),
            )
        }
    }

    @Test
    fun fieldTransportBlocksRedirectsVerifiesTlsPinDefersCredentialsAndAbortsOnNetworkLoss() {
        val heldCert = HeldCertificate.Builder()
            .commonName("127.0.0.1")
            .addSubjectAlternativeName("127.0.0.1")
            .build()
        val serverCerts = HandshakeCertificates.Builder().heldCertificate(heldCert).build()
        val clientCerts = HandshakeCertificates.Builder().addTrustedCertificate(heldCert.certificate).build()
        val expectedPin = EdgeFieldTransport.tlsIdentityOf(heldCert.certificate)
        val customTls = EdgeFieldTransport.TlsConfig(
            sslSocketFactory = clientCerts.sslSocketFactory(),
            trustManager = clientCerts.trustManager,
            verifyHostname = { host, _ -> host == "127.0.0.1" },
        )

        val server = MockWebServer()
        server.useHttps(serverCerts.sslSocketFactory())
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val origin = "https://127.0.0.1:${server.port}"
            var networkLost = false
            val binding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:wifi:test"
                override val socketFactory: SocketFactory = SocketFactory.getDefault()
                override fun resolveAll(hostname: String): List<InetAddress> = listOf(InetAddress.getByName("127.0.0.1"))
                override fun isLost(): Boolean = networkLost
                override fun localInterfaceIps(): Set<String> = emptySet()
                override fun observeNetPath(): JsonObject = buildJsonObject { put("transport", JsonPrimitive("wifi")) }
            }
            val policy = EdgeSsrfGuard.Policy(
                forbiddenPorts = EdgeSsrfGuard.DEFAULT_CONTROL_PORTS,
                allowApprovedPrivate = true,
                allowHttp = false,
                localInterfaceIps = emptySet(),
                testAllowLoopbackHosts = setOf("127.0.0.1"),
            )

            // 1. mobile.net.diag returns staged timings + tls_sha256 identity (pure TCP+TLS handshake, no HTTP request).
            val diag = EdgeFieldTransport.executeNetDiag(
                targetOrigin = origin,
                binding = binding,
                policy = policy,
                timeoutMs = 5_000,
                deadlineMs = System.currentTimeMillis() + 10_000L,
                expectedTlsIdentity = expectedPin,
                customTls = customTls,
            )
            assertEquals(expectedPin, diag.tlsIdentity)
            assertNotNull(diag.tlsMs)
            assertEquals("127.0.0.1", diag.connectedIp)

            // 2. 3xx redirect MUST be blocked (no redirect followed).
            server.enqueue(MockResponse.Builder().code(302).addHeader("Location", "https://127.0.0.1:${server.port}/next").build())
            val redirErr = assertFailsWith<EdgeException> {
                EdgeFieldTransport.executeNetHttp(
                    targetOrigin = origin,
                    method = "GET",
                    relativePath = "/start",
                    headers = emptyMap(),
                    body = null,
                    binding = binding,
                    policy = policy,
                    expectedTlsIdentity = expectedPin,
                    credentialRef = "none",
                    expectedCredentialVersion = "none",
                    authScheme = null,
                    credentialProvider = null,
                    maxRequestBytes = 4096,
                    maxResponseBytes = 65536,
                    timeoutMs = 5_000,
                    deadlineMs = System.currentTimeMillis() + 10_000L,
                    customTls = customTls,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_REDIRECT_BLOCKED, redirErr.code)
            assertEquals(1, server.requestCount)
            server.takeRequest()

            // 3. Deferred credential unseal: NEVER unsealed if TLS pin mismatches!
            var revealCalls = 0
            val credProvider = object : EdgeFieldCredentialProvider {
                override fun versionOf(credentialRef: String): String = "v1:abc"
                override fun revealAfterVerify(credentialRef: String, expectedVersion: String): EdgeFieldCredentialProvider.RevealedSecret {
                    revealCalls++
                    return EdgeFieldCredentialProvider.RevealedSecret("local:router", "SuperSecretToken99", null, "v1:abc")
                }
            }
            val pinErr = assertFailsWith<EdgeException> {
                EdgeFieldTransport.executeNetHttp(
                    targetOrigin = origin,
                    method = "GET",
                    relativePath = "/secret",
                    headers = emptyMap(),
                    body = null,
                    binding = binding,
                    policy = policy,
                    expectedTlsIdentity = "tls_sha256:" + "0".repeat(64),
                    credentialRef = "local:router",
                    expectedCredentialVersion = "v1:abc",
                    authScheme = "bearer",
                    credentialProvider = credProvider,
                    maxRequestBytes = 4096,
                    maxResponseBytes = 65536,
                    timeoutMs = 5_000,
                    deadlineMs = System.currentTimeMillis() + 10_000L,
                    customTls = customTls,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_CONFLICT, pinErr.code)
            assertEquals(0, revealCalls, "Credential MUST NOT be unsealed when TLS identity pin mismatches")

            // 4. Matching TLS pin: injects Bearer after verify, forces Accept-Encoding: identity, and locally redacts echoed secret!
            val b64Secret = Base64.getEncoder().encodeToString("SuperSecretToken99".toByteArray())
            server.enqueue(
                MockResponse.Builder()
                    .code(200)
                    .addHeader("Content-Type", "application/json")
                    .addHeader("X-Echo", "SuperSecretToken99")
                    .addHeader("Set-Cookie", "sid=should-be-stripped")
                    .body("""{"ok":true,"leaked":"SuperSecretToken99","encoded":"$b64Secret"}""")
                    .build(),
            )
            val okRes = EdgeFieldTransport.executeNetHttp(
                targetOrigin = origin,
                method = "GET",
                relativePath = "/status",
                headers = mapOf("Authorization" to "Bearer caller-forged", "Accept-Encoding" to "gzip"),
                body = null,
                binding = binding,
                policy = policy,
                expectedTlsIdentity = expectedPin,
                credentialRef = "local:router",
                expectedCredentialVersion = "v1:abc",
                authScheme = "bearer",
                credentialProvider = credProvider,
                maxRequestBytes = 4096,
                maxResponseBytes = 65536,
                timeoutMs = 5_000,
                deadlineMs = System.currentTimeMillis() + 10_000L,
                customTls = customTls,
            )
            assertEquals(1, revealCalls)
            val recorded = server.takeRequest()
            assertEquals("identity", recorded.headers["Accept-Encoding"])
            assertEquals("Bearer SuperSecretToken99", recorded.headers["Authorization"])
            assertEquals(200, okRes.status)
            assertFalse(okRes.body.contains("SuperSecretToken99"))
            assertFalse(okRes.body.contains(b64Secret))
            assertFalse("set-cookie" in okRes.headers)
            assertFalse(okRes.headers["x-echo"]?.contains("SuperSecretToken99") == true)
            assertTrue(okRes.redactedCount >= 3)

            // 5. Fail-closed `edge_withheld` on non-identity Content-Encoding & binary body with credential.
            server.enqueue(MockResponse.Builder().code(200).addHeader("Content-Encoding", "gzip").body("compressed").build())
            val gzipErr = assertFailsWith<EdgeException> {
                EdgeFieldTransport.executeNetHttp(
                    targetOrigin = origin,
                    method = "GET",
                    relativePath = "/gz",
                    headers = emptyMap(),
                    body = null,
                    binding = binding,
                    policy = policy,
                    expectedTlsIdentity = expectedPin,
                    credentialRef = "none",
                    expectedCredentialVersion = "none",
                    authScheme = null,
                    credentialProvider = null,
                    maxRequestBytes = 4096,
                    maxResponseBytes = 65536,
                    timeoutMs = 5_000,
                    deadlineMs = System.currentTimeMillis() + 10_000L,
                    customTls = customTls,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_WITHHELD, gzipErr.code)
            assertTrue(gzipErr.responseReceived)
            server.takeRequest()

            // 6. Binary response with injected credential fails closed `edge_withheld`.
            server.enqueue(
                MockResponse.Builder()
                    .code(200)
                    .addHeader("Content-Type", "application/octet-stream")
                    .body(Buffer().write(byteArrayOf(0x00, 0x01, 0x02, 0x03)))
                    .build(),
            )
            val binErr = assertFailsWith<EdgeException> {
                EdgeFieldTransport.executeNetHttp(
                    targetOrigin = origin,
                    method = "GET",
                    relativePath = "/bin",
                    headers = emptyMap(),
                    body = null,
                    binding = binding,
                    policy = policy,
                    expectedTlsIdentity = expectedPin,
                    credentialRef = "local:router",
                    expectedCredentialVersion = "v1:abc",
                    authScheme = "bearer",
                    credentialProvider = credProvider,
                    maxRequestBytes = 4096,
                    maxResponseBytes = 65536,
                    timeoutMs = 5_000,
                    deadlineMs = System.currentTimeMillis() + 10_000L,
                    customTls = customTls,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_WITHHELD, binErr.code)
            assertTrue(binErr.responseReceived)
            server.takeRequest()

            // 7. Bound network lost aborts immediately (no default-route fallback).
            networkLost = true
            val lostErr = assertFailsWith<EdgeException> {
                EdgeFieldTransport.executeNetHttp(
                    targetOrigin = origin,
                    method = "GET",
                    relativePath = "/status",
                    headers = emptyMap(),
                    body = null,
                    binding = binding,
                    policy = policy,
                    expectedTlsIdentity = expectedPin,
                    credentialRef = "none",
                    expectedCredentialVersion = "none",
                    authScheme = null,
                    credentialProvider = null,
                    maxRequestBytes = 4096,
                    maxResponseBytes = 65536,
                    timeoutMs = 5_000,
                    deadlineMs = System.currentTimeMillis() + 10_000L,
                    customTls = customTls,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_INTERNAL_ERROR, lostErr.code)
        } finally {
            server.close()
        }
    }

    @Test
    fun redactorHandlesGreekSigmaKeyCollisionsAndStrictUtf8FailClosed() {
        val redactor = EdgeRedactor(
            secrets = listOf(EdgeRedactor.InjectedSecret(label = "tok", value = "ΚΟΣΜΟΣ")),
        )
        val out = redactor.redactText("hello κοσμος world")
        assertTrue(out is EdgeRedactor.Outcome.Ok)
        assertEquals("hello [REDACTED:tok] world", out.value)

        // Key collision after redaction fails closed.
        val colliding = buildJsonObject {
            put("ΚΟΣΜΟΣ", JsonPrimitive(1))
            put("κοσμος", JsonPrimitive(2))
        }
        assertTrue(redactor.redactJson(colliding) is EdgeRedactor.Outcome.Withheld)

        // Invalid UTF-8 bytes fail closed.
        assertTrue(
            redactor.redactHttpBody(byteArrayOf(0xFF.toByte(), 0xFE.toByte()), "text/plain", null) is EdgeRedactor.Outcome.Withheld,
        )
    }
}

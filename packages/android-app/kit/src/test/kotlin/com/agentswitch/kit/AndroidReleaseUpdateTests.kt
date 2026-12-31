package com.agentswitch.kit

import com.agentswitch.kit.storage.PhoneStorage
import com.agentswitch.kit.update.AndroidReleaseClient
import com.agentswitch.kit.update.AndroidReleaseUpdate
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.InetAddress
import java.nio.file.Files
import java.security.MessageDigest
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlin.coroutines.cancellation.CancellationException
import kotlin.io.path.createTempDirectory
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockResponseBody
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import okhttp3.OkHttpClient
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import okio.BufferedSink

class AndroidReleaseUpdateTests {
    private val tempDir: File = createTempDirectory("android-release-update").toFile()

    @AfterTest
    fun tearDown() {
        tempDir.deleteRecursively()
    }

    private fun fakeApkBytes(extraPayload: ByteArray = ByteArray(1024) { (it % 251).toByte() }): ByteArray {
        val baos = ByteArrayOutputStream()
        ZipOutputStream(baos).use { zos ->
            zos.putNextEntry(ZipEntry("AndroidManifest.xml"))
            zos.write("manifest-binary".toByteArray())
            zos.closeEntry()
            zos.putNextEntry(ZipEntry("classes.dex"))
            zos.write(extraPayload)
            zos.closeEntry()
        }
        return baos.toByteArray()
    }

    private fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun tlsPair(): Pair<HeldCertificate, HandshakeCertificates> {
        val localhost = InetAddress.getByName("127.0.0.1").canonicalHostName
        val cert = HeldCertificate.Builder()
            .addSubjectAlternativeName("localhost")
            .addSubjectAlternativeName("127.0.0.1")
            .addSubjectAlternativeName(localhost)
            .build()
        val serverCerts = HandshakeCertificates.Builder().heldCertificate(cert).build()
        val clientCerts = HandshakeCertificates.Builder().addTrustedCertificate(cert.certificate).build()
        return cert to clientCerts
    }

    private fun tlsServer(): Triple<MockWebServer, OkHttpClient, AndroidReleaseUpdate.EndpointPolicy> {
        val localhost = InetAddress.getByName("127.0.0.1").canonicalHostName
        val cert = HeldCertificate.Builder()
            .addSubjectAlternativeName("localhost")
            .addSubjectAlternativeName("127.0.0.1")
            .addSubjectAlternativeName(localhost)
            .build()
        val serverCerts = HandshakeCertificates.Builder().heldCertificate(cert).build()
        val clientCerts = HandshakeCertificates.Builder().addTrustedCertificate(cert.certificate).build()
        val server = MockWebServer()
        server.useHttps(serverCerts.sslSocketFactory())
        server.start()
        val base = server.url("").toString().trimEnd('/')
        val host = server.url("").host
        val port = server.url("").port
        val client = OkHttpClient.Builder()
            .sslSocketFactory(clientCerts.sslSocketFactory(), clientCerts.trustManager)
            .build()
        val policy = AndroidReleaseUpdate.EndpointPolicy(
            latestReleaseUrl = "$base/repos/l0tk3/AgentSwitch/releases/latest",
            downloadBaseUrl = "$base/l0tk3/AgentSwitch/releases/download",
            releasePageBaseUrl = "$base/l0tk3/AgentSwitch/releases/tag",
            requiredScheme = "https",
            allowedHosts = setOf(host.lowercase()),
            allowedPorts = setOf(port),
        )
        return Triple(server, client, policy)
    }

    // MARK: - SemVer & tag parsing

    @Test
    fun semVerAndTagParsing() {
        assertEquals(AndroidReleaseUpdate.SemVer(1, 8, 8), AndroidReleaseUpdate.parseSemVer("1.8.8"))
        assertEquals(AndroidReleaseUpdate.SemVer(0, 0, 0), AndroidReleaseUpdate.parseSemVer("0.0.0"))
        assertNull(AndroidReleaseUpdate.parseSemVer("01.8.8"))
        assertNull(AndroidReleaseUpdate.parseSemVer("1.08.8"))
        assertNull(AndroidReleaseUpdate.parseSemVer("1.8"))
        assertNull(AndroidReleaseUpdate.parseSemVer("1.8.8.1"))
        assertNull(AndroidReleaseUpdate.parseSemVer("1.8.8-beta.1"))
        assertNull(AndroidReleaseUpdate.parseSemVer("v1.8.8"))
        assertNull(AndroidReleaseUpdate.parseSemVer(" 1.8.8 "))

        assertEquals("1.8.8", AndroidReleaseUpdate.parseReleaseTag("v1.8.8"))
        assertNull(AndroidReleaseUpdate.parseReleaseTag("1.8.8"))
        assertNull(AndroidReleaseUpdate.parseReleaseTag("v1.8.8-rc1"))

        assertTrue(AndroidReleaseUpdate.isNewer("1.8.8", "1.8.7"))
        assertTrue(AndroidReleaseUpdate.isNewer("1.10.0", "1.9.9"))
        assertTrue(AndroidReleaseUpdate.isNewer("2.0.0", "1.99.99"))
        assertFalse(AndroidReleaseUpdate.isNewer("1.8.7", "1.8.7"))
        assertFalse(AndroidReleaseUpdate.isNewer("1.8.6", "1.8.7"))
        assertFalse(AndroidReleaseUpdate.isNewer("1.8.8-rc1", "1.8.7"))
    }

    // MARK: - SHA256SUMS & digest parsing

    @Test
    fun sha256SumsAndApiDigestParsing() {
        val hashA = "a".repeat(64)
        val hashB = "B".repeat(64)
        val sums = """
            $hashA  AgentSwitch-mac-arm64.zip
            $hashB  AgentSwitch-android.apk
            $hashA  agentswitch-install.sh
        """.trimIndent()
        assertEquals("b".repeat(64), AndroidReleaseUpdate.parseSha256Sums(sums))
        assertEquals("b".repeat(64), AndroidReleaseUpdate.parseSha256Sums("$hashB *AgentSwitch-android.apk\r\n"))
        assertEquals("b".repeat(64), AndroidReleaseUpdate.parseSha256Sums("\uFEFF$hashB  AgentSwitch-android.apk\n"))
        assertEquals("b".repeat(64), AndroidReleaseUpdate.parseSha256Sums("$hashB\tAgentSwitch-android.apk\n"))

        assertFailsWith<AndroidReleaseUpdate.UpdateException.MissingChecksum> {
            AndroidReleaseUpdate.parseSha256Sums("$hashA  AgentSwitch-mac-arm64.zip\n")
        }
        assertFailsWith<AndroidReleaseUpdate.UpdateException.InvalidRelease> {
            AndroidReleaseUpdate.parseSha256Sums("$hashA  AgentSwitch-android.apk\n$hashB  AgentSwitch-android.apk\n")
        }

        assertEquals("b".repeat(64), AndroidReleaseUpdate.parseApiDigest("sha256:$hashB"))
        assertNull(AndroidReleaseUpdate.parseApiDigest(null))
        assertNull(AndroidReleaseUpdate.parseApiDigest("   "))
        assertFailsWith<AndroidReleaseUpdate.UpdateException.InvalidRelease> {
            AndroidReleaseUpdate.parseApiDigest("md5:$hashA")
        }
        assertFailsWith<AndroidReleaseUpdate.UpdateException.InvalidRelease> {
            AndroidReleaseUpdate.parseApiDigest("sha256:short")
        }
    }

    // MARK: - URL allowlist validation

    @Test
    fun urlAllowlistRejectsUnsafeUrls() {
        for (host in AndroidReleaseUpdate.DEFAULT_ALLOWED_HOSTS) {
            AndroidReleaseUpdate.validateUrl("https://$host/path/file.apk")
        }
        assertFailsWith<AndroidReleaseUpdate.UpdateException.UnsafeUrl> {
            AndroidReleaseUpdate.validateUrl("http://github.com/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk")
        }
        assertFailsWith<AndroidReleaseUpdate.UpdateException.UnsafeUrl> {
            AndroidReleaseUpdate.validateUrl("https://evil.example.com/AgentSwitch-android.apk")
        }
        assertFailsWith<AndroidReleaseUpdate.UpdateException.UnsafeUrl> {
            AndroidReleaseUpdate.validateUrl("https://objects.githubusercontent.com.evil.com/AgentSwitch-android.apk")
        }
        assertFailsWith<AndroidReleaseUpdate.UpdateException.UnsafeUrl> {
            AndroidReleaseUpdate.validateUrl("https://raw.githubusercontent.com/l0tk3/AgentSwitch/main/a.apk")
        }
        assertFailsWith<AndroidReleaseUpdate.UpdateException.UnsafeUrl> {
            AndroidReleaseUpdate.validateUrl("https://user:pass@github.com/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk")
        }
        assertFailsWith<AndroidReleaseUpdate.UpdateException.UnsafeUrl> {
            AndroidReleaseUpdate.validateUrl("https://github.com:8443/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk")
        }
    }

    // MARK: - Release JSON parsing & notes normalization

    @Test
    fun releaseJsonParsingHandlesAllCases() {
        val digest = "c".repeat(64)
        val validJson = """
            {
              "tag_name": "v1.8.8",
              "draft": false,
              "prerelease": false,
              "published_at": "2026-12-31T12:00:00Z",
              "html_url": "https://evil.example.com/phish",
              "body": "Packages built and tested from this version tag:\n- mac\nDownloading or publishing this release does not update an existing installation automatically.\n\n### Highlights\n- Android auto update\n\n**Full Changelog**: https://github.com/foo/bar",
              "assets": [
                {
                  "name": "AgentSwitch-android.apk",
                  "browser_download_url": "https://github.com/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk",
                  "size": 123456,
                  "digest": "sha256:$digest"
                },
                {
                  "name": "SHA256SUMS.txt",
                  "browser_download_url": "https://github.com/l0tk3/AgentSwitch/releases/download/v1.8.8/SHA256SUMS.txt",
                  "size": 256
                }
              ]
            }
        """.trimIndent()

        val available = assertIs<AndroidReleaseUpdate.CheckOutcome.UpdateAvailable>(
            AndroidReleaseUpdate.parseReleaseJson(validJson, "1.8.7"),
        )
        assertEquals("1.8.8", available.offer.version)
        assertEquals(123456L, available.offer.apkSize)
        assertEquals(digest, available.offer.apiDigestSha256)
        assertEquals("https://github.com/l0tk3/AgentSwitch/releases/tag/v1.8.8", available.offer.releaseUrl)
        assertEquals("### Highlights\n- Android auto update", available.offer.notes)

        val upToDate = assertIs<AndroidReleaseUpdate.CheckOutcome.UpToDate>(
            AndroidReleaseUpdate.parseReleaseJson(validJson, "1.8.8"),
        )
        assertEquals("1.8.8", upToDate.latestVersion)

        // Newer release without Android APK asset returns ReleaseWithoutApk cleanly.
        val noApkJson = """{"tag_name":"v1.8.8","draft":false,"prerelease":false,"body":"Notes","assets":[{"name":"AgentSwitch-mac-arm64.zip","browser_download_url":"https://github.com/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-mac-arm64.zip"}]}"""
        val withoutApk = assertIs<AndroidReleaseUpdate.CheckOutcome.ReleaseWithoutApk>(
            AndroidReleaseUpdate.parseReleaseJson(noApkJson, "1.8.7"),
        )
        assertEquals("1.8.8", withoutApk.version)
        assertEquals("Notes", withoutApk.notes)

        // Draft / prerelease rejected.
        assertFailsWith<AndroidReleaseUpdate.UpdateException.InvalidRelease> {
            AndroidReleaseUpdate.parseReleaseJson("""{"tag_name":"v1.8.8","draft":true,"prerelease":false,"assets":[]}""", "1.8.7")
        }
        assertFailsWith<AndroidReleaseUpdate.UpdateException.InvalidRelease> {
            AndroidReleaseUpdate.parseReleaseJson("""{"tag_name":"v1.8.8","draft":false,"prerelease":true,"assets":[]}""", "1.8.7")
        }

        // Missing both digest and SHA256SUMS.txt rejected.
        val noHashJson = """{"tag_name":"v1.8.8","draft":false,"prerelease":false,"assets":[{"name":"AgentSwitch-android.apk","browser_download_url":"https://github.com/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk","size":100}]}"""
        assertFailsWith<AndroidReleaseUpdate.UpdateException.MissingChecksum> {
            AndroidReleaseUpdate.parseReleaseJson(noHashJson, "1.8.7")
        }

        // Spoofed download URL rejected.
        val spoofedUrlJson = """{"tag_name":"v1.8.8","draft":false,"prerelease":false,"assets":[{"name":"AgentSwitch-android.apk","browser_download_url":"https://github.com/attacker/repo/releases/download/v1.8.8/AgentSwitch-android.apk","digest":"sha256:$digest"}]}"""
        assertFailsWith<AndroidReleaseUpdate.UpdateException.UnsafeUrl> {
            AndroidReleaseUpdate.parseReleaseJson(spoofedUrlJson, "1.8.7")
        }

        // Null size field is accepted (treated as unknown size) while quoted string size is rejected.
        val nullSizeJson = """{"tag_name":"v1.8.8","draft":false,"prerelease":false,"assets":[{"name":"AgentSwitch-android.apk","browser_download_url":"https://github.com/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk","size":null,"digest":"sha256:$digest"}]}"""
        val nullSizeOffer = assertIs<AndroidReleaseUpdate.CheckOutcome.UpdateAvailable>(
            AndroidReleaseUpdate.parseReleaseJson(nullSizeJson, "1.8.7"),
        ).offer
        assertNull(nullSizeOffer.apkSize)

        val stringSizeJson = """{"tag_name":"v1.8.8","draft":false,"prerelease":false,"assets":[{"name":"AgentSwitch-android.apk","browser_download_url":"https://github.com/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk","size":"123","digest":"sha256:$digest"}]}"""
        assertFailsWith<AndroidReleaseUpdate.UpdateException.InvalidRelease> {
            AndroidReleaseUpdate.parseReleaseJson(stringSizeJson, "1.8.7")
        }

        // Duplicate APK asset rejected.
        val dupApkJson = """{"tag_name":"v1.8.8","draft":false,"prerelease":false,"assets":[
            {"name":"AgentSwitch-android.apk","browser_download_url":"https://github.com/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk","digest":"sha256:$digest"},
            {"name":"AgentSwitch-android.apk","browser_download_url":"https://github.com/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk","digest":"sha256:$digest"}
        ]}"""
        assertFailsWith<AndroidReleaseUpdate.UpdateException.InvalidRelease> {
            AndroidReleaseUpdate.parseReleaseJson(dupApkJson, "1.8.7")
        }
    }

    // MARK: - HTTPS MockWebServer end-to-end tests

    @Test
    fun checkAndDownloadThroughHttpsRedirectWithSha256CrossCheckAndCacheReuse() = runBlocking {
        val (server, okClient, policy) = tlsServer()
        try {
            val apkBytes = fakeApkBytes(ByteArray(32 * 1024) { (it * 7).toByte() })
            val hash = sha256(apkBytes)
            val base = server.url("").toString().trimEnd('/')
            var apkHits = 0
            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse = when (request.target) {
                    "/repos/l0tk3/AgentSwitch/releases/latest" -> MockResponse.Builder()
                        .code(200)
                        .body(
                            """
                            {
                              "tag_name": "v1.8.8",
                              "draft": false,
                              "prerelease": false,
                              "published_at": "2026-12-31T17:30:00Z",
                              "body": "### Android\n- Self update",
                              "assets": [
                                {
                                  "name": "AgentSwitch-android.apk",
                                  "browser_download_url": "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk",
                                  "size": ${apkBytes.size},
                                  "digest": "sha256:$hash"
                                },
                                {
                                  "name": "SHA256SUMS.txt",
                                  "browser_download_url": "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/SHA256SUMS.txt",
                                  "size": 120
                                }
                              ]
                            }
                            """.trimIndent(),
                        )
                        .build()
                    "/l0tk3/AgentSwitch/releases/download/v1.8.8/SHA256SUMS.txt" -> MockResponse.Builder()
                        .code(302)
                        .addHeader("Location", "$base/cdn/sums.txt")
                        .build()
                    "/cdn/sums.txt" -> MockResponse.Builder()
                        .code(200)
                        .body("$hash  AgentSwitch-android.apk\n")
                        .build()
                    "/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk" -> {
                        apkHits++
                        MockResponse.Builder()
                            .code(302)
                            .addHeader("Location", "$base/cdn/release.apk")
                            .build()
                    }
                    "/cdn/release.apk" -> MockResponse.Builder()
                        .code(200)
                        .addHeader("Content-Length", apkBytes.size.toString())
                        .body(okio.Buffer().write(apkBytes))
                        .build()
                    else -> MockResponse.Builder().code(404).build()
                }
            }

            val updatesDir = File(tempDir, "app-updates").apply { mkdirs() }
            // Plant stale files that should be cleaned up after staging 1.8.8.
            File(updatesDir, "AgentSwitch-1.8.7.apk").writeText("old")
            File(updatesDir, "AgentSwitch-1.8.8-stale.apk.partial").writeText("partial")

            val client = AndroidReleaseClient(okClient, policy)
            val outcome = assertIs<AndroidReleaseUpdate.CheckOutcome.UpdateAvailable>(client.checkLatest("1.8.7"))
            val stages = mutableListOf<AndroidReleaseUpdate.Progress.Stage>()
            val downloaded = client.downloadVerified(outcome.offer, updatesDir) { stages += it.stage }

            assertEquals("1.8.8", downloaded.version)
            assertEquals(hash, downloaded.sha256)
            assertEquals(apkBytes.size.toLong(), downloaded.bytes)
            assertTrue(downloaded.file.isFile)
            assertEquals(1, apkHits)
            assertTrue(AndroidReleaseUpdate.Progress.Stage.Downloading in stages)
            assertTrue(AndroidReleaseUpdate.Progress.Stage.Verifying in stages)
            assertFalse(File(updatesDir, "AgentSwitch-1.8.7.apk").exists())
            assertFalse(File(updatesDir, "AgentSwitch-1.8.8-stale.apk.partial").exists())
            assertTrue(client.verifyStagedFile(updatesDir, downloaded.file, hash, apkBytes.size.toLong()))

            // Second call reuses verified APK on disk without downloading APK again.
            val reused = client.downloadVerified(outcome.offer, updatesDir)
            assertEquals(1, apkHits)
            assertEquals(downloaded.file.canonicalPath, reused.file.canonicalPath)

            // If staged file is tampered on disk, verifyStagedFile returns false and next download re-fetches.
            downloaded.file.writeBytes(apkBytes.copyOf().apply { this[size - 1] = (this[size - 1].toInt() xor 1).toByte() })
            assertFalse(client.verifyStagedFile(updatesDir, downloaded.file, hash, apkBytes.size.toLong()))
            val refetched = client.downloadVerified(outcome.offer, updatesDir)
            assertEquals(2, apkHits)
            assertTrue(client.verifyStagedFile(updatesDir, refetched.file, hash, apkBytes.size.toLong()))
        } finally {
            server.close()
        }
    }

    @Test
    fun rejectsChecksumMismatchInvalidApkUnsafeRedirectsAndOversizedStream() = runBlocking {
        val (server, okClient, basePolicy) = tlsServer()
        try {
            val base = server.url("").toString().trimEnd('/')
            val apkBytes = fakeApkBytes()
            val goodHash = sha256(apkBytes)
            val wrongHash = "f".repeat(64)
            val htmlBytes = "<html>not an apk</html>".toByteArray()
            val htmlHash = sha256(htmlBytes)

            var mode = "api_sums_mismatch"
            var apkDownloads = 0
            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    return when {
                        request.target.endsWith("/SHA256SUMS.txt") -> when (mode) {
                            "api_sums_mismatch" -> MockResponse.Builder().code(200).body("$wrongHash  AgentSwitch-android.apk\n").build()
                            "html_apk" -> MockResponse.Builder().code(200).body("$htmlHash  AgentSwitch-android.apk\n").build()
                            else -> MockResponse.Builder().code(200).body("$goodHash  AgentSwitch-android.apk\n").build()
                        }
                        request.target.endsWith("/AgentSwitch-android.apk") -> {
                            apkDownloads++
                            when (mode) {
                                "tampered_apk" -> MockResponse.Builder().code(200).body(okio.Buffer().write(apkBytes + byteArrayOf(1))).build()
                                "html_apk" -> MockResponse.Builder().code(200).body(okio.Buffer().write(htmlBytes)).build()
                                "bad_host_redirect" -> MockResponse.Builder().code(302).addHeader("Location", "https://evil.example.com/a.apk").build()
                                "http_downgrade_redirect" -> MockResponse.Builder().code(302).addHeader("Location", "http://${server.hostName}:${server.port}/a.apk").build()
                                "redirect_loop" -> MockResponse.Builder().code(302).addHeader("Location", "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk").build()
                                "oversized" -> MockResponse.Builder().code(200).body(okio.Buffer().write(ByteArray(4096))).build()
                                else -> MockResponse.Builder().code(200).body(okio.Buffer().write(apkBytes)).build()
                            }
                        }
                        else -> MockResponse.Builder().code(404).build()
                    }
                }
            }

            val updatesDir = File(tempDir, "reject-tests").apply { mkdirs() }
            val client = AndroidReleaseClient(okClient, basePolicy)
            fun makeOffer(apiDigest: String? = goodHash, size: Long? = null) = AndroidReleaseUpdate.Offer(
                version = "1.8.8",
                apkUrl = "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk",
                apkSize = size,
                apiDigestSha256 = apiDigest,
                checksumsUrl = "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/SHA256SUMS.txt",
                notes = null,
                publishedAt = null,
                releaseUrl = "$base/l0tk3/AgentSwitch/releases/tag/v1.8.8",
            )

            // 1. Mismatch between GitHub API digest and SHA256SUMS.txt fails BEFORE downloading APK.
            mode = "api_sums_mismatch"
            assertFailsWith<AndroidReleaseUpdate.UpdateException.ChecksumMismatch> {
                client.downloadVerified(makeOffer(apiDigest = goodHash), updatesDir)
            }
            assertEquals(0, apkDownloads)

            // 2. Tampered APK bytes fail SHA-256 and leave no files on disk.
            mode = "tampered_apk"
            assertFailsWith<AndroidReleaseUpdate.UpdateException.ChecksumMismatch> {
                client.downloadVerified(makeOffer(apiDigest = goodHash), updatesDir)
            }
            assertEquals(emptyList(), updatesDir.listFiles().orEmpty().toList())

            // 3. Matching SHA-256 of non-APK HTML content fails ZIP/APK verification and leaves no files.
            mode = "html_apk"
            assertFailsWith<AndroidReleaseUpdate.UpdateException.InvalidApk> {
                client.downloadVerified(makeOffer(apiDigest = htmlHash), updatesDir)
            }
            assertEquals(emptyList(), updatesDir.listFiles().orEmpty().toList())

            // 4. Redirect to untrusted host fails with UnsafeUrl.
            mode = "bad_host_redirect"
            assertFailsWith<AndroidReleaseUpdate.UpdateException.UnsafeUrl> {
                client.downloadVerified(makeOffer(apiDigest = goodHash), updatesDir)
            }

            // 5. Redirect downgrading HTTPS -> HTTP fails with UnsafeUrl.
            mode = "http_downgrade_redirect"
            assertFailsWith<AndroidReleaseUpdate.UpdateException.UnsafeUrl> {
                client.downloadVerified(makeOffer(apiDigest = goodHash), updatesDir)
            }

            // 6. Redirect loop (> MAX_REDIRECTS) fails with UnsafeUrl.
            mode = "redirect_loop"
            assertFailsWith<AndroidReleaseUpdate.UpdateException.UnsafeUrl> {
                client.downloadVerified(makeOffer(apiDigest = goodHash), updatesDir)
            }

            // 7. Oversized stream rejected and partial deleted.
            mode = "oversized"
            val smallCapClient = AndroidReleaseClient(okClient, basePolicy.copy(maxApkBytes = 512L))
            assertFailsWith<AndroidReleaseUpdate.UpdateException.SizeLimitExceeded> {
                smallCapClient.downloadVerified(makeOffer(apiDigest = goodHash), updatesDir)
            }
            assertEquals(emptyList(), updatesDir.listFiles().orEmpty().toList())
        } finally {
            server.close()
        }
    }

    @Test
    fun httpErrorMappingAndCancellationCleansPartialAndReleasesPhoneStorageHold() = runBlocking {
        val (server, okClient, policy) = tlsServer()
        try {
            val base = server.url("").toString().trimEnd('/')
            val started = CompletableDeferred<Unit>()
            val releaseStream = CompletableDeferred<Unit>()
            val hash = "a".repeat(64)

            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse = when (request.target) {
                    "/repos/l0tk3/AgentSwitch/releases/latest" -> MockResponse.Builder().code(429).build()
                    "/l0tk3/AgentSwitch/releases/download/v1.8.8/SHA256SUMS.txt" ->
                        MockResponse.Builder().code(200).body("$hash  AgentSwitch-android.apk\n").build()
                    "/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk" -> MockResponse.Builder()
                        .code(200)
                        .body(
                            object : MockResponseBody {
                                override val contentLength: Long = -1L
                                override fun writeTo(sink: BufferedSink) {
                                    sink.write(ByteArray(4096) { 1 })
                                    sink.flush()
                                    started.complete(Unit)
                                    runBlocking { releaseStream.await() }
                                }
                            },
                        )
                        .build()
                    else -> MockResponse.Builder().code(404).build()
                }
            }

            val client = AndroidReleaseClient(okClient, policy)
            assertFailsWith<AndroidReleaseUpdate.UpdateException.RateLimited> {
                client.checkLatest("1.8.7")
            }

            val caches = File(tempDir, "caches").apply { mkdirs() }
            val updatesDir = File(caches, AndroidReleaseUpdate.UPDATES_DIR_NAME)
            val offer = AndroidReleaseUpdate.Offer(
                version = "1.8.8",
                apkUrl = "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk",
                apkSize = null,
                apiDigestSha256 = hash,
                checksumsUrl = "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/SHA256SUMS.txt",
                notes = null,
                publishedAt = null,
                releaseUrl = "$base/l0tk3/AgentSwitch/releases/tag/v1.8.8",
            )

            var caughtCancellation = false
            val job = launch {
                try {
                    client.downloadVerified(offer, updatesDir)
                } catch (e: CancellationException) {
                    caughtCancellation = true
                    throw e
                }
            }
            kotlinx.coroutines.withTimeout(5_000L) {
                started.await()
                while (updatesDir.listFiles().orEmpty().none { it.name.endsWith(".partial") && it.length() >= 4096L }) {
                    kotlinx.coroutines.delay(5L)
                }
            }
            // While download is active, PhoneStorage.clear must NOT delete updatesDir.
            PhoneStorage.clear(PhoneStorage.folders(PhoneStorage.Part.Temporary, caches))
            assertTrue(updatesDir.isDirectory)

            // Cancel download: MUST throw CancellationException (never UpdateException.Network), clean partial, release hold.
            job.cancelAndJoin()
            releaseStream.complete(Unit)
            assertTrue(caughtCancellation)
            assertEquals(emptyList(), updatesDir.listFiles().orEmpty().toList())

            // Now that download finished & hold is released, PhoneStorage.clear reclaims app-updates/.
            File(updatesDir, "AgentSwitch-1.8.8.apk").writeBytes(ByteArray(128))
            assertTrue(PhoneStorage.bytes(PhoneStorage.folders(PhoneStorage.Part.Temporary, caches)) >= 128L)
            PhoneStorage.clear(PhoneStorage.folders(PhoneStorage.Part.Temporary, caches))
            assertFalse(updatesDir.exists())
        } finally {
            server.close()
        }
    }

    @Test
    fun clearTemporaryCacheDuringSumsFetchDoesNotRaceWithDownload() = runBlocking {
        val (server, okClient, policy) = tlsServer()
        try {
            val apkBytes = fakeApkBytes()
            val hash = sha256(apkBytes)
            val base = server.url("").toString().trimEnd('/')
            val caches = File(tempDir, "race-caches").apply { mkdirs() }
            val updatesDir = File(caches, AndroidReleaseUpdate.UPDATES_DIR_NAME)

            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    if (request.target.endsWith("/SHA256SUMS.txt")) {
                        // Simulate user running Settings › Storage › Clear Caches while SHA256SUMS.txt is in flight.
                        PhoneStorage.clear(PhoneStorage.folders(PhoneStorage.Part.Temporary, caches))
                        return MockResponse.Builder().code(200).body("$hash  AgentSwitch-android.apk\n").build()
                    }
                    if (request.target.endsWith("/AgentSwitch-android.apk")) {
                        PhoneStorage.clear(PhoneStorage.folders(PhoneStorage.Part.Temporary, caches))
                        return MockResponse.Builder()
                            .code(200)
                            .addHeader("Content-Length", apkBytes.size.toString())
                            .body(okio.Buffer().write(apkBytes))
                            .build()
                    }
                    return MockResponse.Builder().code(404).build()
                }
            }

            val offer = AndroidReleaseUpdate.Offer(
                version = "1.8.8",
                apkUrl = "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk",
                apkSize = apkBytes.size.toLong(),
                apiDigestSha256 = hash,
                checksumsUrl = "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/SHA256SUMS.txt",
                notes = null,
                publishedAt = null,
                releaseUrl = "$base/l0tk3/AgentSwitch/releases/tag/v1.8.8",
            )
            val client = AndroidReleaseClient(okClient, policy)
            val downloaded = client.downloadVerified(offer, updatesDir)
            assertTrue(downloaded.file.isFile)
            assertEquals(hash, downloaded.sha256)
            assertTrue(client.verifyStagedFile(updatesDir, downloaded.file, hash, apkBytes.size.toLong()))
        } finally {
            server.close()
        }
    }

    @Test
    fun midReadCancellationAlwaysThrowsCancellationExceptionNotNetworkError() = runBlocking {
        val (server, okClient, policy) = tlsServer()
        try {
            val base = server.url("").toString().trimEnd('/')
            val hash = "a".repeat(64)
            val chunkSent = CompletableDeferred<Unit>()
            val finishBody = CompletableDeferred<Unit>()
            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse = when {
                    request.target.endsWith("/SHA256SUMS.txt") ->
                        MockResponse.Builder().code(200).body("$hash  AgentSwitch-android.apk\n").build()
                    request.target.endsWith("/AgentSwitch-android.apk") -> MockResponse.Builder()
                        .code(200)
                        .body(
                            object : MockResponseBody {
                                override val contentLength: Long = -1L
                                override fun writeTo(sink: BufferedSink) {
                                    sink.write(ByteArray(2048) { 7 })
                                    sink.flush()
                                    chunkSent.complete(Unit)
                                    runBlocking { finishBody.await() }
                                }
                            },
                        )
                        .build()
                    else -> MockResponse.Builder().code(404).build()
                }
            }
            val updatesDir = File(tempDir, "cancel-read")
            val offer = AndroidReleaseUpdate.Offer(
                version = "1.8.8",
                apkUrl = "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/AgentSwitch-android.apk",
                apkSize = null,
                apiDigestSha256 = hash,
                checksumsUrl = "$base/l0tk3/AgentSwitch/releases/download/v1.8.8/SHA256SUMS.txt",
                notes = null,
                publishedAt = null,
                releaseUrl = "$base/l0tk3/AgentSwitch/releases/tag/v1.8.8",
            )
            val client = AndroidReleaseClient(okClient, policy)
            var caught: Throwable? = null
            val dl = launch {
                try {
                    client.downloadVerified(offer, updatesDir)
                } catch (t: Throwable) {
                    caught = t
                    throw t
                }
            }
            chunkSent.await()
            // Wait briefly so the reader is actively blocked inside input.read(buf) when cancelled.
            kotlinx.coroutines.delay(50)
            dl.cancelAndJoin()
            finishBody.complete(Unit)
            assertIs<CancellationException>(caught, "Expected CancellationException, got $caught")
            assertEquals(emptyList(), updatesDir.listFiles().orEmpty().toList())
        } finally {
            server.close()
        }
    }

    @Test
    fun verifyStagedFileRejectsSymlinkAndCleanupRemovesObsoleteOnly() {
        val updatesDir = File(tempDir, "app-updates").apply { mkdirs() }
        val outside = File(tempDir, "outside.apk").apply { writeBytes(fakeApkBytes()) }
        val link = File(updatesDir, "AgentSwitch-1.8.8.apk")
        Files.createSymbolicLink(link.toPath(), outside.toPath())

        assertFalse(AndroidReleaseUpdate.isSafeChildFile(updatesDir, link))
        runBlocking {
            val client = AndroidReleaseClient()
            assertFalse(client.verifyStagedFile(updatesDir, link, sha256(outside.readBytes())))
        }

        val oldApk = File(updatesDir, "AgentSwitch-1.8.7.apk").apply { writeText("old") }
        val equalApk = File(updatesDir, "AgentSwitch-1.8.8.apk.partial").apply { writeText("partial") }
        val newerApk = File(updatesDir, "AgentSwitch-1.8.9.apk").apply { writeText("newer") }
        AndroidReleaseUpdate.cleanupObsoleteApks(updatesDir, currentVersion = "1.8.7")

        assertFalse(link.exists())
        assertTrue(outside.exists(), "cleaning symlink must never delete target outside updatesDir")
        assertFalse(oldApk.exists())
        assertFalse(equalApk.exists())
        assertTrue(newerApk.exists())
    }
}

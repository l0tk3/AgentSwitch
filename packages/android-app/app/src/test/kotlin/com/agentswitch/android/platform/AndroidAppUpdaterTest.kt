package com.agentswitch.android.platform

import com.agentswitch.kit.update.AndroidReleaseUpdate
import java.io.File
import kotlin.io.path.createTempDirectory
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

class AndroidAppUpdaterTest {
    private val tempDir: File = createTempDirectory("android-app-updater").toFile()

    @AfterTest
    fun tearDown() {
        tempDir.deleteRecursively()
    }

    private fun run(block: suspend CoroutineScope.(CoroutineScope) -> Unit) = runBlocking {
        val scope = CoroutineScope(coroutineContext + SupervisorJob(coroutineContext[Job]))
        try {
            withTimeout(5_000) { block(scope) }
        } finally {
            scope.cancel()
        }
    }

    private suspend fun until(what: () -> Boolean) {
        while (!what()) yield()
    }

    private fun sampleOffer(version: String = "1.8.8", digest: String = "a".repeat(64)) = AndroidReleaseUpdate.Offer(
        version = version,
        apkUrl = "https://github.com/l0tk3/AgentSwitch/releases/download/v$version/AgentSwitch-android.apk",
        apkSize = 1024L,
        apiDigestSha256 = digest,
        checksumsUrl = "https://github.com/l0tk3/AgentSwitch/releases/download/v$version/SHA256SUMS.txt",
        notes = "### Highlights\n- New updater",
        publishedAt = "2026-12-31T17:00:00Z",
        releaseUrl = "https://github.com/l0tk3/AgentSwitch/releases/tag/v$version",
    )

    private class FakeInstaller(
        var canInstall: Boolean = true,
        var inspection: ApkArchiveInspection? = ApkArchiveInspection("com.agentswitch.android", "1.8.8", 88L, ApkSignatureCheck.Compatible),
        var launchOk: Boolean = true,
        var openSettingsOk: Boolean = true,
    ) : AndroidApkInstaller {
        val launched = mutableListOf<File>()
        var settingsOpened = 0
        override fun canRequestPackageInstalls(): Boolean = canInstall
        override fun inspectArchive(apkFile: File): ApkArchiveInspection? = inspection
        override fun launchInstall(apkFile: File): Boolean {
            launched += apkFile
            return launchOk
        }

        override fun openUnknownSourcesSettings(): Boolean {
            settingsOpened++
            return openSettingsOk
        }
    }

    private class FakeClient(
        var onCheck: suspend (String) -> AndroidReleaseUpdate.CheckOutcome = {
            AndroidReleaseUpdate.CheckOutcome.UpToDate(it, it)
        },
        var onDownload: suspend (AndroidReleaseUpdate.Offer, File, (AndroidReleaseUpdate.Progress) -> Unit) -> AndroidReleaseUpdate.DownloadedApk = { offer, dir, cb ->
            dir.mkdirs()
            val file = File(dir, "AgentSwitch-${offer.version}.apk").apply { writeBytes(ByteArray(1024) { 1 }) }
            cb(AndroidReleaseUpdate.Progress(AndroidReleaseUpdate.Progress.Stage.Downloading, 512L, 1024L))
            cb(AndroidReleaseUpdate.Progress(AndroidReleaseUpdate.Progress.Stage.Verifying, 1024L, 1024L))
            AndroidReleaseUpdate.DownloadedApk(offer.version, file, offer.apiDigestSha256 ?: "a".repeat(64), 1024L)
        },
        var onVerifyStaged: suspend (File, File, String, Long?) -> Boolean = { _, file, _, _ -> file.isFile },
    ) : AndroidUpdateClient {
        var checkCalls = 0
        override suspend fun checkLatest(currentVersion: String): AndroidReleaseUpdate.CheckOutcome {
            checkCalls++
            return onCheck(currentVersion)
        }

        override suspend fun downloadVerified(
            offer: AndroidReleaseUpdate.Offer,
            updatesDir: File,
            userAgentVersion: String,
            onProgress: (AndroidReleaseUpdate.Progress) -> Unit,
        ): AndroidReleaseUpdate.DownloadedApk = onDownload(offer, updatesDir, onProgress)

        override suspend fun verifyStagedFile(
            updatesDir: File,
            file: File,
            expectedSha256: String,
            expectedSize: Long?,
        ): Boolean = onVerifyStaged(updatesDir, file, expectedSha256, expectedSize)
    }

    @Test
    fun checkDownloadAndInstallHappyPathAndRecheckPreservesStaged() = run { scope ->
        val offer = sampleOffer()
        val client = FakeClient(onCheck = { AndroidReleaseUpdate.CheckOutcome.UpdateAvailable(offer) })
        val installer = FakeInstaller(canInstall = true)
        var savedCheck: Long? = null
        val updater = AndroidAppUpdater(
            currentVersion = "1.8.7",
            currentVersionCode = 87L,
            expectedPackageName = "com.agentswitch.android",
            scope = scope,
            updatesDir = File(tempDir, "app-updates"),
            installer = installer,
            readLastCheckedMs = { savedCheck },
            writeLastCheckedMs = { savedCheck = it },
            client = client,
            clock = { 10_000L },
        )

        updater.check(manual = true)
        until { updater.phase == AndroidAppUpdater.Phase.Available }
        assertEquals("1.8.8", updater.availableVersion)
        assertEquals(10_000L, savedCheck)
        assertNotNull(updater.changelogInfo())

        updater.download()
        until { updater.phase == AndroidAppUpdater.Phase.Ready }
        assertEquals("1.8.8", updater.stagedVersion)
        assertFalse(updater.signatureMismatch)

        // Checking again for the same version preserves Ready without losing the staged APK.
        updater.check(manual = true)
        until { updater.phase == AndroidAppUpdater.Phase.Ready }
        assertEquals("1.8.8", updater.stagedVersion)

        updater.install()
        until { !updater.installing && installer.launched.size == 1 }
        assertEquals(updater.stagedFile, installer.launched.single())
        assertNull(updater.error)
    }

    @Test
    fun unknownSourcesPermissionFlowAutoResumesOnceWhenGranted() = run { scope ->
        val offer = sampleOffer()
        val client = FakeClient(onCheck = { AndroidReleaseUpdate.CheckOutcome.UpdateAvailable(offer) })
        val installer = FakeInstaller(canInstall = false)
        val updater = AndroidAppUpdater(
            currentVersion = "1.8.7",
            currentVersionCode = 87L,
            expectedPackageName = "com.agentswitch.android",
            scope = scope,
            updatesDir = File(tempDir, "app-updates"),
            installer = installer,
            client = client,
        )

        updater.check(manual = true)
        until { updater.phase == AndroidAppUpdater.Phase.Available }
        updater.download()
        until { updater.phase == AndroidAppUpdater.Phase.Ready }

        updater.install()
        until { !updater.installing && updater.phase == AndroidAppUpdater.Phase.NeedsInstallPermission }
        assertEquals(1, installer.settingsOpened)
        assertEquals(0, installer.launched.size)

        // Returning without granting keeps NeedsInstallPermission.
        updater.onResume()
        assertEquals(AndroidAppUpdater.Phase.NeedsInstallPermission, updater.phase)

        // Granting permission and resuming triggers install once.
        installer.canInstall = true
        updater.onResume()
        until { !updater.installing && installer.launched.size == 1 }
        assertEquals(AndroidAppUpdater.Phase.Ready, updater.phase)

        // Another resume does not loop installer launches.
        updater.onResume()
        yield()
        assertEquals(1, installer.launched.size)
    }

    @Test
    fun detectsSignatureMismatchAndRejectsInvalidArchiveOrToctouTampering() = run { scope ->
        val offer = sampleOffer()
        val client = FakeClient(onCheck = { AndroidReleaseUpdate.CheckOutcome.UpdateAvailable(offer) })
        val installer = FakeInstaller(
            inspection = ApkArchiveInspection("com.other.app", "1.8.8", 88L, ApkSignatureCheck.Compatible),
        )
        val updatesDir = File(tempDir, "app-updates")
        val updater = AndroidAppUpdater(
            currentVersion = "1.8.7",
            currentVersionCode = 87L,
            expectedPackageName = "com.agentswitch.android",
            scope = scope,
            updatesDir = updatesDir,
            installer = installer,
            client = client,
        )

        updater.check(manual = true)
        until { updater.phase == AndroidAppUpdater.Phase.Available }

        // 1. Wrong packageName -> file deleted, returns to Available with clear error.
        updater.download()
        until { updater.phase == AndroidAppUpdater.Phase.Available && updater.error != null }
        assertTrue(updater.error!!.contains("package ID"))
        assertNull(updater.stagedFile)
        assertFalse(File(updatesDir, "AgentSwitch-1.8.8.apk").exists())

        // 2. Downgrade versionCode -> rejected & deleted.
        installer.inspection = ApkArchiveInspection("com.agentswitch.android", "1.8.8", 87L, ApkSignatureCheck.Compatible)
        updater.download()
        until { updater.phase == AndroidAppUpdater.Phase.Available && updater.error != null }
        assertTrue(updater.error!!.contains("not newer"))

        // 3. Signature mismatch -> Ready with signatureMismatch = true; install() refuses to launch.
        installer.inspection = ApkArchiveInspection("com.agentswitch.android", "1.8.8", 88L, ApkSignatureCheck.Mismatch)
        updater.download()
        until { updater.phase == AndroidAppUpdater.Phase.Ready }
        assertTrue(updater.signatureMismatch)
        updater.install()
        yield()
        assertEquals(0, installer.launched.size)

        // 4. Compatible signature, then TOCTOU file deletion before install -> reverts to Available, 0 launches.
        installer.inspection = ApkArchiveInspection("com.agentswitch.android", "1.8.8", 88L, ApkSignatureCheck.Compatible)
        updater.download()
        until { updater.phase == AndroidAppUpdater.Phase.Ready }
        assertFalse(updater.signatureMismatch)
        updater.stagedFile!!.delete()
        updater.install()
        until { !updater.installing && updater.phase == AndroidAppUpdater.Phase.Available }
        assertNotNull(updater.error)
        assertEquals(0, installer.launched.size)
    }

    @Test
    fun failsClosedOnIncompleteArchiveInspectionOrUnknownSignerBeforeAndAfterPermission() = run { scope ->
        val good = ApkArchiveInspection("com.agentswitch.android", "1.8.8", 88L, ApkSignatureCheck.Compatible)
        val badInspections: List<ApkArchiveInspection?> = listOf(
            null,
            good.copy(packageName = null),
            good.copy(versionName = null),
            good.copy(versionCode = null),
            good.copy(signature = ApkSignatureCheck.Unknown),
        )
        val offer = sampleOffer()

        for ((idx, bad) in badInspections.withIndex()) {
            val client = FakeClient(onCheck = { AndroidReleaseUpdate.CheckOutcome.UpdateAvailable(offer) })
            val installer = FakeInstaller(canInstall = true, inspection = bad)
            val dir = File(tempDir, "fail-closed-$idx")
            val updater = AndroidAppUpdater("1.8.7", 87L, "com.agentswitch.android", scope, dir, installer, client = client)
            updater.check(manual = true)
            until { updater.phase == AndroidAppUpdater.Phase.Available }
            updater.download()
            until { updater.phase == AndroidAppUpdater.Phase.Available && updater.error != null }
            assertNull(updater.stagedFile)
            assertFalse(File(dir, "AgentSwitch-1.8.8.apk").exists())
            updater.install()
            yield()
            assertEquals(0, installer.launched.size)
        }

        // Also fail closed when inspection degrades to null or Unknown after returning from Unknown Sources settings.
        for ((idx, degraded) in listOf(null, good.copy(signature = ApkSignatureCheck.Unknown)).withIndex()) {
            val client = FakeClient(onCheck = { AndroidReleaseUpdate.CheckOutcome.UpdateAvailable(offer) })
            val installer = FakeInstaller(canInstall = false, inspection = good)
            val dir = File(tempDir, "fail-closed-return-$idx")
            val updater = AndroidAppUpdater("1.8.7", 87L, "com.agentswitch.android", scope, dir, installer, client = client)
            updater.check(manual = true)
            until { updater.phase == AndroidAppUpdater.Phase.Available }
            updater.download()
            until { updater.phase == AndroidAppUpdater.Phase.Ready }
            updater.install()
            until { !updater.installing && updater.phase == AndroidAppUpdater.Phase.NeedsInstallPermission }

            installer.inspection = degraded
            installer.canInstall = true
            updater.onResume()
            until { !updater.installing && updater.phase == AndroidAppUpdater.Phase.Available }
            assertNotNull(updater.error)
            assertNull(updater.stagedFile)
            assertEquals(0, installer.launched.size)
        }
    }

    @Test
    fun silentThrottleBackoffAndRaceCancellationSafety() = run { scope ->
        var now = 1_000_000L
        var persisted: Long? = null
        val slowCheck = CompletableDeferred<AndroidReleaseUpdate.CheckOutcome>()
        var failSilent = true
        val offer = sampleOffer()
        val client = FakeClient(
            onCheck = {
                if (failSilent) throw AndroidReleaseUpdate.UpdateException.Network("offline")
                else slowCheck.await()
            },
        )
        val installer = FakeInstaller()
        val updater = AndroidAppUpdater(
            currentVersion = "1.8.7",
            currentVersionCode = 87L,
            expectedPackageName = "com.agentswitch.android",
            scope = scope,
            updatesDir = File(tempDir, "app-updates"),
            installer = installer,
            readLastCheckedMs = { persisted },
            writeLastCheckedMs = { persisted = it },
            client = client,
            clock = { now },
        )

        // Silent failure backs off 1h and never sets UI error.
        updater.checkIfDue()
        until { client.checkCalls == 1 }
        repeat(3) { yield() }
        assertEquals(AndroidAppUpdater.Phase.Idle, updater.phase)
        assertNull(updater.error)
        assertNull(persisted)

        // Within 1h backoff, checkIfDue does not hit network again.
        now += 30L * 60L * 1000L
        updater.checkIfDue()
        repeat(3) { yield() }
        assertEquals(1, client.checkCalls)

        // After backoff, silent check starts; if manual check supersedes it, stale silent result is ignored.
        now += 31L * 60L * 1000L
        failSilent = false
        updater.checkIfDue()
        until { client.checkCalls == 2 }

        // ReleaseWithoutApk works cleanly too.
        client.onCheck = {
            AndroidReleaseUpdate.CheckOutcome.ReleaseWithoutApk(
                version = "1.8.8",
                notes = "Desktop only",
                publishedAt = "2026-12-31T17:00:00Z",
                releaseUrl = "https://github.com/l0tk3/AgentSwitch/releases/tag/v1.8.8",
            )
        }
        updater.check(manual = true)
        until { updater.phase == AndroidAppUpdater.Phase.ReleaseWithoutApk }
        assertEquals("1.8.8", updater.availableVersion)
        assertNotNull(updater.changelogInfo())
        assertEquals(now, persisted)

        // Completing the superseded silent check does not overwrite ReleaseWithoutApk.
        slowCheck.complete(AndroidReleaseUpdate.CheckOutcome.UpdateAvailable(offer))
        repeat(5) { yield() }
        assertEquals(AndroidAppUpdater.Phase.ReleaseWithoutApk, updater.phase)

        // Within 6h throttle window, checkIfDue is a no-op.
        now += AndroidAppUpdater.AUTO_CHECK_INTERVAL_MS - 1_000L
        val callsBefore = client.checkCalls
        updater.checkIfDue()
        repeat(3) { yield() }
        assertEquals(callsBefore, client.checkCalls)

        // Cancellation returns cleanly to Available.
        val blockDownload = CompletableDeferred<AndroidReleaseUpdate.DownloadedApk>()
        client.onCheck = { AndroidReleaseUpdate.CheckOutcome.UpdateAvailable(offer) }
        client.onDownload = { _, _, _ -> blockDownload.await() }
        updater.check(manual = true)
        until { updater.phase == AndroidAppUpdater.Phase.Available }
        updater.download()
        until { updater.phase == AndroidAppUpdater.Phase.Downloading }
        updater.cancelDownload()
        assertEquals(AndroidAppUpdater.Phase.Available, updater.phase)
        assertNull(updater.progress)
        assertNull(updater.error)
    }
}

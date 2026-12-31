package com.agentswitch.android.platform

import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.FileProvider
import androidx.core.content.pm.PackageInfoCompat
import com.agentswitch.android.AppSettings
import com.agentswitch.kit.api.ReleaseUpdateInfo
import com.agentswitch.kit.storage.PhoneStorage
import com.agentswitch.kit.update.AndroidReleaseClient
import com.agentswitch.kit.update.AndroidReleaseUpdate
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

enum class ApkSignatureCheck { Compatible, Mismatch, Unknown }

data class ApkArchiveInspection(
    val packageName: String?,
    val versionName: String?,
    val versionCode: Long?,
    val signature: ApkSignatureCheck,
)

/** Platform boundary for APK inspection, unknown-sources permission, and system installer handoff. */
interface AndroidApkInstaller {
    fun canRequestPackageInstalls(): Boolean
    fun inspectArchive(apkFile: File): ApkArchiveInspection?
    fun launchInstall(apkFile: File): Boolean
    fun openUnknownSourcesSettings(): Boolean
}

/** Testable network/storage boundary over [AndroidReleaseClient]. */
interface AndroidUpdateClient {
    suspend fun checkLatest(currentVersion: String): AndroidReleaseUpdate.CheckOutcome

    suspend fun downloadVerified(
        offer: AndroidReleaseUpdate.Offer,
        updatesDir: File,
        userAgentVersion: String,
        onProgress: (AndroidReleaseUpdate.Progress) -> Unit,
    ): AndroidReleaseUpdate.DownloadedApk

    suspend fun verifyStagedFile(
        updatesDir: File,
        file: File,
        expectedSha256: String,
        expectedSize: Long?,
    ): Boolean
}

class DefaultAndroidUpdateClient(
    private val delegate: AndroidReleaseClient = AndroidReleaseClient(),
) : AndroidUpdateClient {
    override suspend fun checkLatest(currentVersion: String): AndroidReleaseUpdate.CheckOutcome =
        delegate.checkLatest(currentVersion)

    override suspend fun downloadVerified(
        offer: AndroidReleaseUpdate.Offer,
        updatesDir: File,
        userAgentVersion: String,
        onProgress: (AndroidReleaseUpdate.Progress) -> Unit,
    ): AndroidReleaseUpdate.DownloadedApk =
        delegate.downloadVerified(offer, updatesDir, userAgentVersion, onProgress)

    override suspend fun verifyStagedFile(
        updatesDir: File,
        file: File,
        expectedSha256: String,
        expectedSize: Long?,
    ): Boolean =
        delegate.verifyStagedFile(updatesDir, file, expectedSha256, expectedSize)
}

/** Real Android platform implementation using [PackageManager] and [FileProvider]. */
class SystemApkInstaller(context: Context) : AndroidApkInstaller {
    private val appContext = context.applicationContext

    override fun canRequestPackageInstalls(): Boolean = try {
        appContext.packageManager.canRequestPackageInstalls()
    } catch (_: Exception) {
        false
    }

    override fun inspectArchive(apkFile: File): ApkArchiveInspection? = try {
        val pm = appContext.packageManager
        val archiveInfo = packageArchiveInfo(pm, apkFile.path) ?: return null
        val archiveCert = currentSingleSignerDigest(archiveInfo)
        val installedCert = try {
            currentSingleSignerDigest(installedPackageInfo(pm, appContext.packageName))
        } catch (_: Exception) {
            null
        }
        val sigCheck = when {
            installedCert == null || archiveCert == null -> ApkSignatureCheck.Unknown
            AndroidReleaseUpdate.constantTimeEqualsHex(installedCert, archiveCert) -> ApkSignatureCheck.Compatible
            else -> ApkSignatureCheck.Mismatch
        }
        ApkArchiveInspection(
            packageName = archiveInfo.packageName,
            versionName = archiveInfo.versionName,
            versionCode = PackageInfoCompat.getLongVersionCode(archiveInfo),
            signature = sigCheck,
        )
    } catch (_: Exception) {
        null
    }

    override fun launchInstall(apkFile: File): Boolean = try {
        // Keep the APK protected from `Settings › Storage › Clear Caches…` while the package installer reads it.
        PhoneStorage.lend(apkFile)
        val uri = FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", apkFile)
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        appContext.startActivity(intent)
        true
    } catch (_: Exception) {
        false
    }

    override fun openUnknownSourcesSettings(): Boolean = try {
        val intent = Intent(
            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
            Uri.parse("package:${appContext.packageName}"),
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        appContext.startActivity(intent)
        true
    } catch (_: Exception) {
        false
    }

    @Suppress("DEPRECATION")
    private fun packageArchiveInfo(pm: PackageManager, path: String): PackageInfo? =
        if (Build.VERSION.SDK_INT >= 33) {
            pm.getPackageArchiveInfo(path, PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong()))
        } else {
            pm.getPackageArchiveInfo(path, PackageManager.GET_SIGNING_CERTIFICATES)
        }

    @Suppress("DEPRECATION")
    private fun installedPackageInfo(pm: PackageManager, packageName: String): PackageInfo? =
        if (Build.VERSION.SDK_INT >= 33) {
            pm.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong()))
        } else {
            pm.getPackageInfo(packageName, PackageManager.GET_SIGNING_CERTIFICATES)
        }

    /** Extracts the single current APK signer SHA-256 digest (matches CI's fixed single-signer policy; #7779). */
    private fun currentSingleSignerDigest(info: PackageInfo?): String? {
        val signingInfo = info?.signingInfo ?: return null
        if (signingInfo.hasMultipleSigners()) return null
        val signers = signingInfo.apkContentsSigners
        if (signers == null || signers.size != 1) return null
        return AndroidReleaseUpdate.sha256Hex(signers[0].toByteArray())
    }
}

/**
 * App-wide controller for Android GitHub Release update checking, SHA-256 verified APK download, and system installer
 * handoff (`Settings › About`). Touched on the main thread; all I/O runs on [Dispatchers.IO].
 */
@Stable
class AndroidAppUpdater(
    val currentVersion: String,
    val currentVersionCode: Long,
    private val expectedPackageName: String,
    private val scope: CoroutineScope,
    private val updatesDir: File?,
    private val installer: AndroidApkInstaller?,
    private val readLastCheckedMs: () -> Long? = { null },
    private val writeLastCheckedMs: (Long) -> Unit = {},
    private val client: AndroidUpdateClient = DefaultAndroidUpdateClient(),
    private val clock: () -> Long = System::currentTimeMillis,
) {
    constructor(
        currentVersion: String,
        currentVersionCode: Long,
        expectedPackageName: String,
        scope: CoroutineScope,
        cacheDir: File?,
        context: Context?,
        settings: AppSettings?,
    ) : this(
        currentVersion = currentVersion,
        currentVersionCode = currentVersionCode,
        expectedPackageName = expectedPackageName,
        scope = scope,
        updatesDir = cacheDir?.let { File(it, AndroidReleaseUpdate.UPDATES_DIR_NAME) },
        installer = context?.let(::SystemApkInstaller),
        readLastCheckedMs = { settings?.string(LAST_CHECKED_KEY)?.toLongOrNull() },
        writeLastCheckedMs = { ts -> settings?.putString(LAST_CHECKED_KEY, ts.toString()) },
    )

    enum class Phase {
        Idle,
        Checking,
        UpToDate,
        Available,
        Downloading,
        Verifying,
        Ready,
        NeedsInstallPermission,
        ReleaseWithoutApk,
        Failed,
    }

    var phase: Phase by mutableStateOf(Phase.Idle)
        private set

    var offer: AndroidReleaseUpdate.Offer? by mutableStateOf(null)
        private set

    var releaseWithoutApk: AndroidReleaseUpdate.CheckOutcome.ReleaseWithoutApk? by mutableStateOf(null)
        private set

    var progress: AndroidReleaseUpdate.Progress? by mutableStateOf(null)
        private set

    var stagedVersion: String? by mutableStateOf(null)
        private set

    var stagedFile: File? by mutableStateOf(null)
        private set

    var stagedSha256: String? by mutableStateOf(null)
        private set

    var signatureMismatch: Boolean by mutableStateOf(false)
        private set

    var error: String? by mutableStateOf(null)
        private set

    var installing: Boolean by mutableStateOf(false)
        private set

    /** The newer version string when an update is known (with or without an APK asset). */
    val availableVersion: String? get() = offer?.version ?: releaseWithoutApk?.version

    val hasAvailableUpdate: Boolean get() = availableVersion != null

    val isBusy: Boolean get() = phase == Phase.Checking || phase == Phase.Downloading || phase == Phase.Verifying || installing

    /** Adapter for reusing [com.agentswitch.android.settings.ReleaseChangelogSheet]. */
    fun changelogInfo(): ReleaseUpdateInfo? {
        offer?.let { o ->
            if (!o.hasChangelog) return null
            return ReleaseUpdateInfo(
                current = currentVersion,
                supported = true,
                phase = "checked",
                available = o.version,
                notes = o.notes,
                publishedAt = o.publishedAt,
                releaseUrl = o.releaseUrl,
            )
        }
        releaseWithoutApk?.let { r ->
            if (r.notes.isNullOrBlank() && r.releaseUrl.isBlank()) return null
            return ReleaseUpdateInfo(
                current = currentVersion,
                supported = false,
                phase = "checked",
                available = r.version,
                notes = r.notes,
                publishedAt = r.publishedAt,
                releaseUrl = r.releaseUrl,
            )
        }
        return null
    }

    private var op = 0L
    private var checkJob: Job? = null
    private var checkIsManual = false
    private var downloadJob: Job? = null
    private var autoInstallAfterPermission = false
    private var lastSilentFailureAtMs = 0L

    /** Removes obsolete `.partial` files and old APKs (`<= currentVersion`) from the updates cache directory. */
    fun cleanupObsolete() {
        val dir = updatesDir ?: return
        if (downloadJob?.isActive == true) return
        val keep = stagedFile
        scope.launch {
            withContext(Dispatchers.IO) {
                AndroidReleaseUpdate.cleanupObsoleteApks(dir, currentVersion, keepFile = keep)
            }
        }
    }

    /** Throttled silent foreground check (at most once per [AUTO_CHECK_INTERVAL_MS], 1h backoff on failure). */
    fun checkIfDue() {
        if (updatesDir == null) return
        if (isBusy || phase == Phase.Ready || phase == Phase.NeedsInstallPermission) return
        val now = clock()
        if (lastSilentFailureAtMs > 0L && now - lastSilentFailureAtMs in 0 until SILENT_RETRY_BACKOFF_MS) return
        val last = readLastCheckedMs()
        if (last != null && now - last in 0 until AUTO_CHECK_INTERVAL_MS) return
        check(manual = false)
    }

    /** Checks GitHub Releases for a newer Android release. Manual checks report errors; silent checks do not. */
    fun check(manual: Boolean = true) {
        if (phase == Phase.Downloading || phase == Phase.Verifying || installing) return
        if (checkJob?.isActive == true) {
            if (!manual || checkIsManual) return
            checkJob?.cancel()
        }
        val prevPhase = phase
        val prevOffer = offer
        val prevStagedVersion = stagedVersion
        val prevStagedFile = stagedFile
        val prevStagedSha256 = stagedSha256
        val prevSigMismatch = signatureMismatch

        val myOp = ++op
        checkIsManual = manual
        if (manual) {
            error = null
            phase = Phase.Checking
        }

        checkJob = scope.launch {
            try {
                val outcome = client.checkLatest(currentVersion)
                if (myOp != op) return@launch
                writeLastCheckedMs(clock())
                lastSilentFailureAtMs = 0L
                when (outcome) {
                    is AndroidReleaseUpdate.CheckOutcome.UpToDate -> {
                        offer = null
                        releaseWithoutApk = null
                        clearStaged()
                        error = null
                        phase = Phase.UpToDate
                    }
                    is AndroidReleaseUpdate.CheckOutcome.ReleaseWithoutApk -> {
                        offer = null
                        releaseWithoutApk = outcome
                        clearStaged()
                        error = null
                        phase = Phase.ReleaseWithoutApk
                    }
                    is AndroidReleaseUpdate.CheckOutcome.UpdateAvailable -> {
                        val next = outcome.offer
                        offer = next
                        releaseWithoutApk = null
                        error = null
                        val dir = updatesDir
                        val canKeepStaged = dir != null &&
                            prevStagedVersion == next.version &&
                            prevStagedFile != null &&
                            prevStagedSha256 != null &&
                            next.apiDigestSha256 != null &&
                            AndroidReleaseUpdate.constantTimeEqualsHex(next.apiDigestSha256!!, prevStagedSha256) &&
                            client.verifyStagedFile(dir, prevStagedFile, prevStagedSha256, next.apkSize)
                        if (myOp != op) return@launch
                        if (canKeepStaged) {
                            stagedVersion = prevStagedVersion
                            stagedFile = prevStagedFile
                            stagedSha256 = prevStagedSha256
                            signatureMismatch = prevSigMismatch
                            phase = if (prevPhase == Phase.NeedsInstallPermission && installer?.canRequestPackageInstalls() == false) {
                                Phase.NeedsInstallPermission
                            } else {
                                Phase.Ready
                            }
                        } else {
                            clearStaged()
                            phase = Phase.Available
                        }
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (myOp != op) return@launch
                if (manual) {
                    error = e.message ?: e.javaClass.simpleName
                    phase = when {
                        prevStagedVersion != null && prevStagedFile != null && prevOffer?.version == prevStagedVersion -> prevPhase
                        offer != null -> Phase.Available
                        releaseWithoutApk != null -> Phase.ReleaseWithoutApk
                        else -> Phase.Failed
                    }
                } else {
                    lastSilentFailureAtMs = clock()
                }
            } finally {
                if (myOp == op) {
                    checkIsManual = false
                }
            }
        }
    }

    /** Downloads and SHA-256 verifies the currently offered APK into the app updates cache directory. */
    fun download() {
        val currentOffer = offer ?: return
        val dir = updatesDir ?: run {
            error = "App cache directory is unavailable."
            return
        }
        val inst = installer ?: run {
            error = "Package installer is unavailable."
            return
        }
        if (phase == Phase.Downloading || phase == Phase.Verifying || installing) return
        checkJob?.cancel()
        checkJob = null

        val myOp = ++op
        error = null
        signatureMismatch = false
        autoInstallAfterPermission = false
        progress = AndroidReleaseUpdate.Progress(AndroidReleaseUpdate.Progress.Stage.Downloading, 0L, currentOffer.apkSize)
        phase = Phase.Downloading

        downloadJob = scope.launch {
            try {
                val downloaded = client.downloadVerified(currentOffer, dir, currentVersion) { p ->
                    scope.launch {
                        if (myOp == op && (phase == Phase.Downloading || phase == Phase.Verifying)) {
                            progress = p
                            phase = if (p.isVerifying) Phase.Verifying else Phase.Downloading
                        }
                    }
                }
                if (myOp != op) return@launch

                val inspection = withContext(Dispatchers.IO) { inst.inspectArchive(downloaded.file) }
                if (myOp != op) return@launch

                val verdict = evaluateInspection(inspection, currentOffer.version)
                if (verdict is InspectionVerdict.Rejected) {
                    withContext(Dispatchers.IO) { runCatching { downloaded.file.delete() } }
                    clearStaged()
                    progress = null
                    error = verdict.reason
                    phase = Phase.Available
                    return@launch
                }

                stagedVersion = downloaded.version
                stagedFile = downloaded.file
                stagedSha256 = downloaded.sha256
                signatureMismatch = verdict is InspectionVerdict.SignatureMismatch
                progress = null
                error = null
                phase = Phase.Ready
            } catch (e: CancellationException) {
                if (myOp == op) {
                    progress = null
                    error = null
                    phase = if (offer != null) Phase.Available else Phase.Idle
                }
                throw e
            } catch (e: Exception) {
                if (myOp != op) return@launch
                progress = null
                error = e.message ?: e.javaClass.simpleName
                phase = if (offer != null) Phase.Available else Phase.Failed
            }
        }
    }

    /** Cancels an active download and discards any partial temporary file. */
    fun cancelDownload() {
        if (phase != Phase.Downloading && phase != Phase.Verifying) return
        op++
        downloadJob?.cancel()
        downloadJob = null
        progress = null
        error = null
        phase = if (offer != null) Phase.Available else Phase.Idle
    }

    /** Re-verifies the staged APK on disk and hands it off to Android's package installer. */
    fun install() {
        if (installing) return
        if (phase != Phase.Ready && phase != Phase.NeedsInstallPermission) return
        if (signatureMismatch) return
        val file = stagedFile ?: return
        val sha256 = stagedSha256 ?: return
        val version = stagedVersion ?: return
        val dir = updatesDir ?: return
        val inst = installer ?: run {
            error = "Package installer is unavailable."
            return
        }

        val myOp = ++op
        installing = true
        error = null

        scope.launch {
            try {
                val stillValid = client.verifyStagedFile(dir, file, sha256, offer?.apkSize)
                if (myOp != op) return@launch
                if (!stillValid) {
                    withContext(Dispatchers.IO) { runCatching { file.delete() } }
                    clearStaged()
                    autoInstallAfterPermission = false
                    phase = if (offer != null) Phase.Available else Phase.Failed
                    error = "Downloaded APK is no longer valid on disk. Please download v$version again."
                    return@launch
                }

                val inspection = withContext(Dispatchers.IO) { inst.inspectArchive(file) }
                if (myOp != op) return@launch
                when (val verdict = evaluateInspection(inspection, version)) {
                    is InspectionVerdict.Rejected -> {
                        withContext(Dispatchers.IO) { runCatching { file.delete() } }
                        clearStaged()
                        autoInstallAfterPermission = false
                        phase = if (offer != null) Phase.Available else Phase.Failed
                        error = verdict.reason
                        return@launch
                    }
                    InspectionVerdict.SignatureMismatch -> {
                        signatureMismatch = true
                        autoInstallAfterPermission = false
                        phase = Phase.Ready
                        error = null
                        return@launch
                    }
                    InspectionVerdict.Compatible -> Unit
                }

                if (!inst.canRequestPackageInstalls()) {
                    phase = Phase.NeedsInstallPermission
                    val opened = inst.openUnknownSourcesSettings()
                    autoInstallAfterPermission = opened
                    error = if (opened) null else "Unable to open Android's 'Install unknown apps' settings."
                    return@launch
                }

                autoInstallAfterPermission = false
                phase = Phase.Ready
                val launched = inst.launchInstall(file)
                if (!launched) {
                    error = "Unable to open the system package installer."
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (myOp == op) {
                    error = e.message ?: e.javaClass.simpleName
                }
            } finally {
                if (myOp == op) {
                    installing = false
                }
            }
        }
    }

    /** Opens Android's per-app "Install unknown apps" permission screen. */
    fun openInstallPermissionSettings() {
        val inst = installer ?: return
        val opened = inst.openUnknownSourcesSettings()
        autoInstallAfterPermission = opened
        error = if (opened) null else "Unable to open Android's 'Install unknown apps' settings."
    }

    /** Called when `AboutPage` resumes (e.g., returning from Android's Unknown App Sources settings screen). */
    fun onResume() {
        if (phase != Phase.NeedsInstallPermission) return
        if (installer?.canRequestPackageInstalls() == true) {
            phase = Phase.Ready
            error = null
            if (autoInstallAfterPermission) {
                autoInstallAfterPermission = false
                install()
            }
        }
    }

    private sealed class InspectionVerdict {
        data object Compatible : InspectionVerdict()
        data object SignatureMismatch : InspectionVerdict()
        data class Rejected(val reason: String) : InspectionVerdict()
    }

    /** Fail-closed APK archive validation shared by post-download and pre-install checks (review #7779). */
    private fun evaluateInspection(inspection: ApkArchiveInspection?, expectedVersion: String): InspectionVerdict {
        if (inspection == null) {
            return InspectionVerdict.Rejected("Unable to inspect the downloaded APK archive.")
        }
        val pkg = inspection.packageName?.takeIf { it.isNotBlank() }
            ?: return InspectionVerdict.Rejected("Downloaded APK is missing package ID metadata.")
        if (pkg != expectedPackageName) {
            return InspectionVerdict.Rejected("Downloaded APK package ID ($pkg) does not match AgentSwitch.")
        }
        val verName = inspection.versionName?.takeIf { it.isNotBlank() }
            ?: return InspectionVerdict.Rejected("Downloaded APK is missing version name metadata.")
        if (verName != expectedVersion) {
            return InspectionVerdict.Rejected("Downloaded APK version ($verName) does not match v$expectedVersion.")
        }
        val verCode = inspection.versionCode
            ?: return InspectionVerdict.Rejected("Downloaded APK is missing build version metadata.")
        if (verCode <= currentVersionCode) {
            return InspectionVerdict.Rejected("Downloaded APK build ($verCode) is not newer than this build ($currentVersionCode).")
        }
        return when (inspection.signature) {
            ApkSignatureCheck.Compatible -> InspectionVerdict.Compatible
            ApkSignatureCheck.Mismatch -> InspectionVerdict.SignatureMismatch
            ApkSignatureCheck.Unknown -> InspectionVerdict.Rejected("Unable to verify the downloaded APK signing certificate.")
        }
    }

    private fun clearStaged() {
        stagedVersion = null
        stagedFile = null
        stagedSha256 = null
        signatureMismatch = false
        autoInstallAfterPermission = false
    }

    companion object {
        const val LAST_CHECKED_KEY = "android.update.lastCheckedAtMs"
        const val AUTO_CHECK_INTERVAL_MS = 6L * 60L * 60L * 1000L
        const val SILENT_RETRY_BACKOFF_MS = 60L * 60L * 1000L
    }
}

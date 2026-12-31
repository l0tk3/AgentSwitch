package com.agentswitch.kit.update

import com.agentswitch.kit.storage.PhoneStorage
import com.agentswitch.kit.support.KitJson
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.ZipFile
import kotlin.coroutines.cancellation.CancellationException
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.asExecutor
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response

/**
 * Pure-JVM GitHub Releases self-update logic for the Android app:
 * - Strict stable 3-part SemVer comparison (drafts and prereleases ignored).
 * - Strict HTTPS + exact host/port allowlist validated on every manual redirect hop.
 * - Cross-checked SHA-256 verification (`SHA256SUMS.txt` and GitHub Release asset `digest`).
 * - Bounded streaming download with atomic staging, APK archive validation, and `PhoneStorage` hold protection.
 */
object AndroidReleaseUpdate {
    const val REPOSITORY = "l0tk3/AgentSwitch"
    const val APK_ASSET_NAME = "AgentSwitch-android.apk"
    const val CHECKSUMS_ASSET_NAME = "SHA256SUMS.txt"
    const val UPDATES_DIR_NAME = "app-updates"
    const val MAX_APK_BYTES = 250L * 1024L * 1024L
    const val MAX_JSON_BYTES = 2L * 1024L * 1024L
    const val MAX_CHECKSUMS_BYTES = 256L * 1024L
    const val MAX_REDIRECTS = 5
    const val MAX_NOTES_CHARS = 8_000

    val DEFAULT_ALLOWED_HOSTS: Set<String> = setOf(
        "api.github.com",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
    )

    private val API_DIGEST_PATTERN = Regex("^sha256:([0-9a-fA-F]{64})$")
    private val SHA256_LINE_PATTERN = Regex("^([0-9a-fA-F]{64})(?:  | \\*|\\t)(.+)$")
    private val ISO_DATE_PREFIX = Regex("^\\d{4}-\\d{2}-\\d{2}T")
    private val LEGACY_BOILERPLATE = Regex(
        "^Packages built and tested from this version tag:[\\s\\S]*?Downloading or publishing this release does not update an existing installation automatically\\.\\s*",
        setOf(RegexOption.IGNORE_CASE),
    )
    private val FULL_CHANGELOG_LINE = Regex("^\\*\\*Full Changelog\\*\\*:.*$", setOf(RegexOption.IGNORE_CASE, RegexOption.MULTILINE))
    private val EXCESS_BLANK_LINES = Regex("\\n{3,}")
    private val APK_FILENAME_PATTERN = Regex("^AgentSwitch-([0-9]+\\.[0-9]+\\.[0-9]+)\\.apk$")
    private val ZIP_LOCAL_HEADER_MAGIC = byteArrayOf(0x50, 0x4B, 0x03, 0x04)

    data class SemVer(val major: Int, val minor: Int, val patch: Int) : Comparable<SemVer> {
        override fun compareTo(other: SemVer): Int {
            if (major != other.major) return major.compareTo(other.major)
            if (minor != other.minor) return minor.compareTo(other.minor)
            return patch.compareTo(other.patch)
        }

        override fun toString(): String = "$major.$minor.$patch"
    }

    data class EndpointPolicy(
        val repository: String = REPOSITORY,
        val latestReleaseUrl: String = "https://api.github.com/repos/$REPOSITORY/releases/latest",
        val downloadBaseUrl: String = "https://github.com/$REPOSITORY/releases/download",
        val releasePageBaseUrl: String = "https://github.com/$REPOSITORY/releases/tag",
        val requiredScheme: String = "https",
        val allowedHosts: Set<String> = DEFAULT_ALLOWED_HOSTS,
        val allowedPorts: Set<Int>? = setOf(443),
        val maxApkBytes: Long = MAX_APK_BYTES,
    ) {
        fun expectedDownloadUrl(version: String, assetName: String): String =
            "${downloadBaseUrl.trimEnd('/')}/v$version/$assetName"

        fun releasePageUrl(version: String): String =
            "${releasePageBaseUrl.trimEnd('/')}/v$version"

        companion object {
            fun default(): EndpointPolicy = EndpointPolicy()
        }
    }

    data class Offer(
        val version: String,
        val apkUrl: String,
        val apkSize: Long?,
        val apiDigestSha256: String?,
        val checksumsUrl: String?,
        val notes: String?,
        val publishedAt: String?,
        val releaseUrl: String,
    ) {
        val hasChangelog: Boolean get() = !notes.isNullOrBlank() || releaseUrl.isNotBlank()
    }

    data class Progress(
        val stage: Stage,
        val downloaded: Long,
        val total: Long? = null,
    ) {
        enum class Stage { Downloading, Verifying }

        val isVerifying: Boolean get() = stage == Stage.Verifying

        val fraction: Double?
            get() {
                if (isVerifying) return 1.0
                val t = total ?: return null
                if (t <= 0L) return null
                return (downloaded.toDouble() / t.toDouble()).coerceIn(0.0, 1.0)
            }

        val percent: Int? get() = fraction?.let { Math.round(it * 100.0).toInt() }
    }

    sealed class CheckOutcome {
        data class UpToDate(val currentVersion: String, val latestVersion: String) : CheckOutcome()
        data class UpdateAvailable(val offer: Offer) : CheckOutcome()
        data class ReleaseWithoutApk(
            val version: String,
            val notes: String?,
            val publishedAt: String?,
            val releaseUrl: String,
        ) : CheckOutcome()
    }

    data class DownloadedApk(
        val version: String,
        val file: File,
        val sha256: String,
        val bytes: Long,
    )

    sealed class UpdateException(message: String, cause: Throwable? = null) : Exception(message, cause) {
        class NoRelease : UpdateException("No official release found on GitHub.")
        class RateLimited : UpdateException("GitHub rate limit reached. Try again later or open Releases.")
        class HttpStatus(val code: Int) : UpdateException("Update request failed (HTTP $code).")
        class InvalidRelease(detail: String) : UpdateException(detail)
        class UnsafeUrl(detail: String) : UpdateException(detail)
        class MissingChecksum(detail: String) : UpdateException(detail)
        class ChecksumMismatch(val expected: String, val actual: String) :
            UpdateException("Downloaded APK failed SHA-256 verification and was discarded.")
        class InvalidApk(detail: String) : UpdateException(detail)
        class SizeLimitExceeded(val limitBytes: Long) : UpdateException("Release file exceeds maximum allowed size.")
        class Network(detail: String, cause: Throwable? = null) : UpdateException(detail, cause)
    }

    /** Parses strict stable 3-part ASCII `MAJOR.MINOR.PATCH` (no leading zeroes, no prerelease suffix). */
    fun parseSemVer(raw: String): SemVer? {
        val parts = raw.split('.')
        if (parts.size != 3) return null
        val nums = IntArray(3)
        for (i in 0 until 3) {
            val part = parts[i]
            if (part.isEmpty()) return null
            if (part.length > 1 && part[0] == '0') return null
            if (!part.all { it in '0'..'9' }) return null
            val v = part.toIntOrNull() ?: return null
            if (v < 0) return null
            nums[i] = v
        }
        return SemVer(nums[0], nums[1], nums[2])
    }

    /** Parses a stable GitHub tag (`vX.Y.Z`) and returns `X.Y.Z`, or null if invalid. */
    fun parseReleaseTag(tagName: String?): String? {
        if (tagName == null || !tagName.startsWith("v")) return null
        val version = tagName.substring(1)
        return if (parseSemVer(version) != null) version else null
    }

    /** True iff both versions are valid 3-part SemVer and [candidate] is strictly greater than [current]. */
    fun isNewer(candidate: String, current: String): Boolean {
        val next = parseSemVer(candidate) ?: return false
        val own = parseSemVer(current) ?: return false
        return next > own
    }

    /** Parses GitHub release asset `digest` (`sha256:<64 hex>`) into lowercase 64-char hex. */
    fun parseApiDigest(raw: String?): String? {
        if (raw == null || raw.isBlank()) return null
        val match = API_DIGEST_PATTERN.matchEntire(raw.trim())
            ?: throw UpdateException.InvalidRelease("Release asset carries an invalid SHA-256 digest.")
        return match.groupValues[1].lowercase()
    }

    /** Parses `SHA256SUMS.txt` strictly for [targetFilename], rejecting missing or duplicate entries. */
    fun parseSha256Sums(content: String, targetFilename: String = APK_ASSET_NAME): String {
        var found: String? = null
        for (rawLine in content.removePrefix("\uFEFF").lineSequence()) {
            val line = rawLine.trimEnd('\r')
            if (line.isBlank()) continue
            val match = SHA256_LINE_PATTERN.matchEntire(line) ?: continue
            val digest = match.groupValues[1].lowercase()
            val filename = match.groupValues[2]
            if (filename == targetFilename) {
                if (found != null) {
                    throw UpdateException.InvalidRelease("SHA256SUMS.txt lists $targetFilename more than once.")
                }
                found = digest
            }
        }
        return found ?: throw UpdateException.MissingChecksum("SHA256SUMS.txt does not contain $targetFilename.")
    }

    /** Normalizes GitHub Release body into concise markdown (aligned with Daemon `summarizeReleaseNotes`). */
    fun summarizeReleaseNotes(raw: String?): String? {
        if (raw == null) return null
        val cleaned = raw
            .replace("\r\n", "\n")
            .replace("\r", "\n")
            .replace(LEGACY_BOILERPLATE, "")
            .replace(FULL_CHANGELOG_LINE, "")
            .replace(EXCESS_BLANK_LINES, "\n\n")
            .trim()
        if (cleaned.isEmpty()) return null
        return if (cleaned.length > MAX_NOTES_CHARS) {
            cleaned.take(MAX_NOTES_CHARS - 1).trimEnd() + "…"
        } else {
            cleaned
        }
    }

    /** Validates scheme, host allowlist, port allowlist, and absence of embedded credentials. */
    fun validateUrl(rawUrl: String, policy: EndpointPolicy = EndpointPolicy.default()): HttpUrl {
        val url = rawUrl.toHttpUrlOrNull() ?: throw UpdateException.UnsafeUrl("Invalid release URL.")
        if (url.username.isNotEmpty() || url.password.isNotEmpty()) {
            throw UpdateException.UnsafeUrl("Release URL must not contain credentials.")
        }
        if (url.scheme != policy.requiredScheme) {
            throw UpdateException.UnsafeUrl("Release URL must use ${policy.requiredScheme.uppercase()}.")
        }
        val normalizedHost = url.host.lowercase().trimEnd('.')
        if (normalizedHost !in policy.allowedHosts) {
            throw UpdateException.UnsafeUrl("Release URL host is not allowed: $normalizedHost")
        }
        val ports = policy.allowedPorts
        if (ports != null && url.port !in ports) {
            throw UpdateException.UnsafeUrl("Release URL port is not allowed: ${url.port}")
        }
        return url
    }

    /** Parses GitHub `/releases/latest` JSON payload against [currentVersion] and [policy]. */
    fun parseReleaseJson(
        body: String,
        currentVersion: String,
        policy: EndpointPolicy = EndpointPolicy.default(),
    ): CheckOutcome {
        if (parseSemVer(currentVersion) == null) {
            throw UpdateException.InvalidRelease("Current app version is invalid: $currentVersion")
        }
        val root = try {
            KitJson.parseToJsonElement(body) as? JsonObject
        } catch (e: Exception) {
            throw UpdateException.InvalidRelease("Unable to parse GitHub release metadata.")
        } ?: throw UpdateException.InvalidRelease("GitHub release metadata is not a JSON object.")

        val draft = (root["draft"] as? JsonPrimitive)?.booleanOrNull ?: false
        val prerelease = (root["prerelease"] as? JsonPrimitive)?.booleanOrNull ?: false
        val tagName = (root["tag_name"] as? JsonPrimitive)?.contentOrNull
        val version = parseReleaseTag(tagName)
        if (draft || prerelease || version == null) {
            throw UpdateException.InvalidRelease("Latest GitHub release is not a valid stable version.")
        }

        if (!isNewer(version, currentVersion)) {
            return CheckOutcome.UpToDate(currentVersion = currentVersion, latestVersion = version)
        }

        val notes = summarizeReleaseNotes((root["body"] as? JsonPrimitive)?.contentOrNull)
        val publishedAt = (root["published_at"] as? JsonPrimitive)?.contentOrNull
            ?.takeIf { ISO_DATE_PREFIX.containsMatchIn(it) }
        val releaseUrl = policy.releasePageUrl(version)

        val assets = (root["assets"] as? JsonArray).orEmpty().mapNotNull { it as? JsonObject }
        val apkMatches = assets.filter { (it["name"] as? JsonPrimitive)?.contentOrNull == APK_ASSET_NAME }
        if (apkMatches.isEmpty()) {
            return CheckOutcome.ReleaseWithoutApk(
                version = version,
                notes = notes,
                publishedAt = publishedAt,
                releaseUrl = releaseUrl,
            )
        }
        if (apkMatches.size > 1) {
            throw UpdateException.InvalidRelease("Release lists $APK_ASSET_NAME more than once.")
        }
        val apkAsset = apkMatches.single()
        val apkUrl = (apkAsset["browser_download_url"] as? JsonPrimitive)?.contentOrNull
            ?: throw UpdateException.InvalidRelease("Release APK asset is missing a download URL.")
        val expectedApkUrl = policy.expectedDownloadUrl(version, APK_ASSET_NAME)
        if (apkUrl != expectedApkUrl) {
            throw UpdateException.UnsafeUrl("Release APK download URL does not match expected repository release path.")
        }
        validateUrl(apkUrl, policy)

        val sizeElem = apkAsset["size"]
        val apkSize = when {
            sizeElem == null || sizeElem is JsonNull -> null
            sizeElem is JsonPrimitive && !sizeElem.isString && sizeElem.longOrNull != null -> {
                val n = sizeElem.longOrNull!!
                if (n <= 0L) throw UpdateException.InvalidRelease("Release APK asset size must be positive.")
                if (n > policy.maxApkBytes) throw UpdateException.SizeLimitExceeded(policy.maxApkBytes)
                n
            }
            else -> throw UpdateException.InvalidRelease("Release APK asset size is invalid.")
        }

        val apiDigest = parseApiDigest((apkAsset["digest"] as? JsonPrimitive)?.contentOrNull)

        val sumsMatches = assets.filter { (it["name"] as? JsonPrimitive)?.contentOrNull == CHECKSUMS_ASSET_NAME }
        if (sumsMatches.size > 1) {
            throw UpdateException.InvalidRelease("Release lists $CHECKSUMS_ASSET_NAME more than once.")
        }
        val checksumsUrl = sumsMatches.singleOrNull()?.let { sumsAsset ->
            val url = (sumsAsset["browser_download_url"] as? JsonPrimitive)?.contentOrNull
                ?: throw UpdateException.InvalidRelease("SHA256SUMS.txt asset is missing a download URL.")
            val expectedSumsUrl = policy.expectedDownloadUrl(version, CHECKSUMS_ASSET_NAME)
            if (url != expectedSumsUrl) {
                throw UpdateException.UnsafeUrl("SHA256SUMS.txt download URL does not match expected repository release path.")
            }
            validateUrl(url, policy)
            url
        }

        if (apiDigest == null && checksumsUrl == null) {
            throw UpdateException.MissingChecksum("Release is missing SHA-256 verification metadata.")
        }

        return CheckOutcome.UpdateAvailable(
            Offer(
                version = version,
                apkUrl = apkUrl,
                apkSize = apkSize,
                apiDigestSha256 = apiDigest,
                checksumsUrl = checksumsUrl,
                notes = notes,
                publishedAt = publishedAt,
                releaseUrl = releaseUrl,
            ),
        )
    }

    /** Computes lowercase hex SHA-256 of [bytes]. */
    fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).toLowerHex()

    /** Computes lowercase hex SHA-256 of [file] in streaming 64 KB chunks. */
    fun sha256Hex(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64 * 1024)
        FileInputStream(file).use { input ->
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                digest.update(buf, 0, n)
            }
        }
        return digest.digest().toLowerHex()
    }

    /** Constant-time equality for two lowercase/uppercase 64-character hex SHA-256 strings. */
    fun constantTimeEqualsHex(a: String, b: String): Boolean {
        val left = hexToBytesOrNull(a) ?: return false
        val right = hexToBytesOrNull(b) ?: return false
        return MessageDigest.isEqual(left, right)
    }

    /** Validates that [file] is a regular non-symlink ZIP/APK containing AndroidManifest.xml and classes.dex. */
    fun verifyApkArchive(file: File, maxBytes: Long = MAX_APK_BYTES) {
        if (!file.exists() || !file.isFile || Files.isSymbolicLink(file.toPath())) {
            throw UpdateException.InvalidApk("APK file is missing or invalid.")
        }
        val len = file.length()
        if (len <= 4L) throw UpdateException.InvalidApk("Downloaded APK is empty or truncated.")
        if (len > maxBytes) throw UpdateException.SizeLimitExceeded(maxBytes)

        val magic = ByteArray(4)
        val read = FileInputStream(file).use { it.read(magic) }
        if (read != 4 || !magic.contentEquals(ZIP_LOCAL_HEADER_MAGIC)) {
            throw UpdateException.InvalidApk("Downloaded file is not a valid APK archive.")
        }
        try {
            ZipFile(file).use { zip ->
                val manifest = zip.getEntry("AndroidManifest.xml")
                val dex = zip.getEntry("classes.dex")
                if (manifest == null || manifest.isDirectory || dex == null || dex.isDirectory) {
                    throw UpdateException.InvalidApk("Downloaded archive is missing required APK entries.")
                }
            }
        } catch (e: UpdateException) {
            throw e
        } catch (e: Exception) {
            throw UpdateException.InvalidApk("Downloaded APK archive is corrupted.")
        }
    }

    /** Ensures [child] resolves strictly inside [parentDir] and is not a symbolic link. */
    fun isSafeChildFile(parentDir: File, child: File): Boolean {
        if (Files.isSymbolicLink(parentDir.toPath()) || Files.isSymbolicLink(child.toPath())) return false
        val parentCanonical = runCatching { parentDir.canonicalPath }.getOrNull() ?: return false
        val childCanonical = runCatching { child.canonicalPath }.getOrNull() ?: return false
        return childCanonical.startsWith(parentCanonical + File.separator)
    }

    /** Canonical target APK path inside [updatesDir] for a validated SemVer [version]. */
    fun apkFileFor(updatesDir: File, version: String): File {
        require(parseSemVer(version) != null) { "Invalid version: $version" }
        return File(updatesDir, "AgentSwitch-$version.apk")
    }

    /**
     * Removes stale `.partial` downloads and APKs whose version is `<= currentVersion` (or any non-matching APK when
     * [keepFile] is specified). Never follows symbolic links.
     */
    fun cleanupObsoleteApks(updatesDir: File, currentVersion: String, keepFile: File? = null) {
        if (!updatesDir.isDirectory || Files.isSymbolicLink(updatesDir.toPath())) return
        val current = parseSemVer(currentVersion)
        val keepName = keepFile?.name
        for (entry in updatesDir.listFiles().orEmpty()) {
            val name = entry.name
            if (keepName != null && name == keepName) continue
            if (Files.isSymbolicLink(entry.toPath())) {
                runCatching { entry.delete() }
                continue
            }
            if (name.endsWith(".partial")) {
                runCatching { entry.delete() }
                continue
            }
            val match = APK_FILENAME_PATTERN.matchEntire(name)
            val version = match?.groupValues?.get(1)?.let(::parseSemVer)
            val obsolete = when {
                keepName != null -> true
                version == null -> true
                current != null && version <= current -> true
                else -> false
            }
            if (obsolete) {
                runCatching { if (entry.isDirectory) PhoneStorage.delete(entry) else entry.delete() }
            }
        }
    }

    internal fun ByteArray.toLowerHex(): String = buildString(size * 2) {
        val hex = "0123456789abcdef"
        for (b in this@toLowerHex) {
            val v = b.toInt() and 0xFF
            append(hex[v ushr 4])
            append(hex[v and 0x0F])
        }
    }

    private fun hexToBytesOrNull(hex: String): ByteArray? {
        if (hex.length != 64) return null
        val out = ByteArray(32)
        for (i in 0 until 32) {
            val hi = Character.digit(hex[i * 2], 16)
            val lo = Character.digit(hex[i * 2 + 1], 16)
            if (hi < 0 || lo < 0) return null
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }
}

/** Network client for checking, verifying, and downloading Android GitHub Releases. */
class AndroidReleaseClient(
    baseClient: OkHttpClient = OkHttpClient(),
    val policy: AndroidReleaseUpdate.EndpointPolicy = AndroidReleaseUpdate.EndpointPolicy.default(),
) {
    private val client: OkHttpClient = baseClient.newBuilder()
        .followRedirects(false)
        .followSslRedirects(false)
        .cache(null)
        .retryOnConnectionFailure(false)
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .writeTimeout(20, TimeUnit.SECONDS)
        .build()

    /** Checks GitHub's latest stable release against [currentVersion]. */
    suspend fun checkLatest(currentVersion: String): AndroidReleaseUpdate.CheckOutcome = withContext(Dispatchers.IO) {
        val headers = mapOf(
            "Accept" to "application/vnd.github+json",
            "User-Agent" to "AgentSwitch-Android/$currentVersion",
            "Cache-Control" to "no-cache",
        )
        val (status, bytes) = getBounded(policy.latestReleaseUrl, headers, AndroidReleaseUpdate.MAX_JSON_BYTES, callTimeoutMs = 20_000L)
        when (status) {
            404 -> throw AndroidReleaseUpdate.UpdateException.NoRelease()
            403, 429 -> throw AndroidReleaseUpdate.UpdateException.RateLimited()
            200 -> AndroidReleaseUpdate.parseReleaseJson(bytes.decodeToString(), currentVersion, policy)
            else -> throw AndroidReleaseUpdate.UpdateException.HttpStatus(status)
        }
    }

    /** Resolves and cross-checks the expected SHA-256 hex digest for [offer]. */
    suspend fun resolveExpectedSha256(offer: AndroidReleaseUpdate.Offer, userAgentVersion: String = offer.version): String =
        withContext(Dispatchers.IO) {
            val apiDigest = offer.apiDigestSha256?.let {
                if (it.length == 64 && it.all { c -> c in '0'..'9' || c in 'a'..'f' || c in 'A'..'F' }) it.lowercase()
                else throw AndroidReleaseUpdate.UpdateException.InvalidRelease("Invalid release API digest.")
            }
            val checksumsUrl = offer.checksumsUrl
            if (checksumsUrl != null) {
                val expectedSumsUrl = policy.expectedDownloadUrl(offer.version, AndroidReleaseUpdate.CHECKSUMS_ASSET_NAME)
                if (checksumsUrl != expectedSumsUrl) {
                    throw AndroidReleaseUpdate.UpdateException.UnsafeUrl("SHA256SUMS.txt URL does not match release policy.")
                }
                val headers = mapOf(
                    "User-Agent" to "AgentSwitch-Android/$userAgentVersion",
                    "Cache-Control" to "no-cache",
                )
                val (status, bytes) = getBounded(checksumsUrl, headers, AndroidReleaseUpdate.MAX_CHECKSUMS_BYTES, callTimeoutMs = 20_000L)
                when (status) {
                    403, 429 -> throw AndroidReleaseUpdate.UpdateException.RateLimited()
                    200 -> {
                        val sumsDigest = AndroidReleaseUpdate.parseSha256Sums(bytes.decodeToString(), AndroidReleaseUpdate.APK_ASSET_NAME)
                        if (apiDigest != null && !AndroidReleaseUpdate.constantTimeEqualsHex(apiDigest, sumsDigest)) {
                            throw AndroidReleaseUpdate.UpdateException.ChecksumMismatch(expected = apiDigest, actual = sumsDigest)
                        }
                        return@withContext sumsDigest
                    }
                    else -> throw AndroidReleaseUpdate.UpdateException.HttpStatus(status)
                }
            }
            apiDigest ?: throw AndroidReleaseUpdate.UpdateException.MissingChecksum("Release is missing SHA-256 verification metadata.")
        }

    /**
     * Downloads, SHA-256 verifies, validates ZIP/APK structure, and atomically stages [offer] into [updatesDir].
     * Reuses an already-staged APK in [updatesDir] if its SHA-256 and archive structure still match.
     */
    suspend fun downloadVerified(
        offer: AndroidReleaseUpdate.Offer,
        updatesDir: File,
        userAgentVersion: String = offer.version,
        onProgress: (AndroidReleaseUpdate.Progress) -> Unit = {},
    ): AndroidReleaseUpdate.DownloadedApk = withContext(Dispatchers.IO) {
        if (AndroidReleaseUpdate.parseSemVer(offer.version) == null) {
            throw AndroidReleaseUpdate.UpdateException.InvalidRelease("Invalid target version: ${offer.version}")
        }
        val expectedApkUrl = policy.expectedDownloadUrl(offer.version, AndroidReleaseUpdate.APK_ASSET_NAME)
        if (offer.apkUrl != expectedApkUrl) {
            throw AndroidReleaseUpdate.UpdateException.UnsafeUrl("APK URL does not match release policy.")
        }
        AndroidReleaseUpdate.validateUrl(offer.apkUrl, policy)
        if (Files.isSymbolicLink(updatesDir.toPath())) {
            throw AndroidReleaseUpdate.UpdateException.InvalidApk("Unsafe updates directory.")
        }

        // Hold updatesDir BEFORE mkdirs() and resolving SHA256SUMS.txt so concurrent `Settings › Storage` cache
        // clears cannot move app-updates aside while checksum resolution is in flight (review #7781).
        PhoneStorage.hold(updatesDir)
        try {
            if (Files.isSymbolicLink(updatesDir.toPath())) {
                throw AndroidReleaseUpdate.UpdateException.InvalidApk("Unsafe updates directory.")
            }
            if (!updatesDir.exists() && !updatesDir.mkdirs()) {
                throw AndroidReleaseUpdate.UpdateException.InvalidApk("Unable to create updates directory.")
            }
            val expectedSha256 = resolveExpectedSha256(offer, userAgentVersion)
            val targetFile = AndroidReleaseUpdate.apkFileFor(updatesDir, offer.version)
            // Reuse a previously verified APK on disk if intact and matching expected SHA-256.
            if (targetFile.exists()) {
                if (verifyStagedFileSync(updatesDir, targetFile, expectedSha256, offer.apkSize)) {
                    val len = targetFile.length()
                    onProgress(AndroidReleaseUpdate.Progress(AndroidReleaseUpdate.Progress.Stage.Verifying, len, len))
                    AndroidReleaseUpdate.cleanupObsoleteApks(updatesDir, offer.version, keepFile = targetFile)
                    return@withContext AndroidReleaseUpdate.DownloadedApk(offer.version, targetFile, expectedSha256, len)
                }
                runCatching { targetFile.delete() }
            }

            val tempFile = File(updatesDir, "AgentSwitch-${offer.version}-${UUID.randomUUID()}.apk.partial")
            if (!AndroidReleaseUpdate.isSafeChildFile(updatesDir, tempFile)) {
                throw AndroidReleaseUpdate.UpdateException.InvalidApk("Unsafe staging file path.")
            }

            try {
                val headers = mapOf(
                    "User-Agent" to "AgentSwitch-Android/$userAgentVersion",
                    "Cache-Control" to "no-cache",
                )
                val (call, response) = openValidatedGet(offer.apkUrl, headers, callTimeoutMs = 0L)
                var downloaded = 0L
                val actualSha256: String
                val effectiveTotal: Long?
                val headerLen: Long?
                try {
                    when (response.code) {
                        403, 429 -> throw AndroidReleaseUpdate.UpdateException.RateLimited()
                        200 -> Unit
                        else -> throw AndroidReleaseUpdate.UpdateException.HttpStatus(response.code)
                    }
                    val encoding = response.header("Content-Encoding")?.trim()?.lowercase()
                    headerLen = if (encoding.isNullOrEmpty() || encoding == "identity") {
                        response.header("Content-Length")?.trim()?.toLongOrNull()?.takeIf { it > 0L }
                    } else null
                    if (headerLen != null && headerLen > policy.maxApkBytes) {
                        throw AndroidReleaseUpdate.UpdateException.SizeLimitExceeded(policy.maxApkBytes)
                    }
                    if (offer.apkSize != null && headerLen != null && headerLen != offer.apkSize) {
                        throw AndroidReleaseUpdate.UpdateException.InvalidApk("Server Content-Length does not match release asset size.")
                    }
                    effectiveTotal = headerLen ?: offer.apkSize
                    onProgress(AndroidReleaseUpdate.Progress(AndroidReleaseUpdate.Progress.Stage.Downloading, 0L, effectiveTotal))

                    val digest = MessageDigest.getInstance("SHA-256")
                    val buf = ByteArray(64 * 1024)
                    var lastEmitBytes = 0L
                    var lastEmitAt = System.nanoTime()

                    cancelling(call) {
                        response.body.byteStream().use { input ->
                            FileOutputStream(tempFile).use { output ->
                                while (true) {
                                    currentCoroutineContext().ensureActive()
                                    val n = input.read(buf)
                                    if (n < 0) break
                                    downloaded += n
                                    if (downloaded > policy.maxApkBytes) {
                                        throw AndroidReleaseUpdate.UpdateException.SizeLimitExceeded(policy.maxApkBytes)
                                    }
                                    output.write(buf, 0, n)
                                    digest.update(buf, 0, n)
                                    val nowNs = System.nanoTime()
                                    if (downloaded - lastEmitBytes >= 128 * 1024 || nowNs - lastEmitAt >= 100_000_000L) {
                                        lastEmitBytes = downloaded
                                        lastEmitAt = nowNs
                                        val knownTotal = effectiveTotal?.takeIf { downloaded <= it }
                                        onProgress(AndroidReleaseUpdate.Progress(AndroidReleaseUpdate.Progress.Stage.Downloading, downloaded, knownTotal))
                                    }
                                }
                                output.flush()
                                runCatching { output.fd.sync() }
                            }
                        }
                    }
                    actualSha256 = with(AndroidReleaseUpdate) { digest.digest().toLowerHex() }
                } finally {
                    withContext(NonCancellable + Dispatchers.IO) { runCatching { response.close() } }
                }

                if (downloaded <= 0L) {
                    throw AndroidReleaseUpdate.UpdateException.InvalidApk("Downloaded APK was empty.")
                }
                if (headerLen != null && downloaded != headerLen) {
                    throw AndroidReleaseUpdate.UpdateException.InvalidApk("Downloaded APK was truncated before completion.")
                }
                if (offer.apkSize != null && downloaded != offer.apkSize) {
                    throw AndroidReleaseUpdate.UpdateException.InvalidApk("Downloaded APK size does not match expected asset size.")
                }

                val verifyTotal = effectiveTotal?.takeIf { downloaded <= it } ?: downloaded
                onProgress(AndroidReleaseUpdate.Progress(AndroidReleaseUpdate.Progress.Stage.Verifying, downloaded, verifyTotal))

                if (!AndroidReleaseUpdate.constantTimeEqualsHex(expectedSha256, actualSha256)) {
                    throw AndroidReleaseUpdate.UpdateException.ChecksumMismatch(expected = expectedSha256, actual = actualSha256)
                }
                AndroidReleaseUpdate.verifyApkArchive(tempFile, policy.maxApkBytes)
                currentCoroutineContext().ensureActive()

                if (Files.isSymbolicLink(targetFile.toPath())) {
                    runCatching { targetFile.delete() }
                }
                try {
                    Files.move(tempFile.toPath(), targetFile.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
                } catch (_: AtomicMoveNotSupportedException) {
                    Files.move(tempFile.toPath(), targetFile.toPath(), StandardCopyOption.REPLACE_EXISTING)
                }
                AndroidReleaseUpdate.cleanupObsoleteApks(updatesDir, offer.version, keepFile = targetFile)
                AndroidReleaseUpdate.DownloadedApk(offer.version, targetFile, expectedSha256, downloaded)
            } catch (e: AndroidReleaseUpdate.UpdateException) {
                runCatching { tempFile.delete() }
                currentCoroutineContext().ensureActive()
                throw e
            } catch (e: CancellationException) {
                runCatching { tempFile.delete() }
                throw e
            } catch (e: Throwable) {
                runCatching { tempFile.delete() }
                // Cancelling an active OkHttp read throws IOException("Canceled" / "Socket closed") before the next
                // loop check: always rethrow CancellationException when the coroutine is no longer active (#7780).
                currentCoroutineContext().ensureActive()
                throw AndroidReleaseUpdate.UpdateException.Network(
                    "Download failed: ${e.message ?: e.javaClass.simpleName}",
                    e,
                )
            }
        } finally {
            PhoneStorage.release(updatesDir)
        }
    }

    /** Re-verifies an already-staged APK file on disk before handing it to the system installer. */
    suspend fun verifyStagedFile(
        updatesDir: File,
        file: File,
        expectedSha256: String,
        expectedSize: Long? = null,
    ): Boolean = withContext(Dispatchers.IO) {
        verifyStagedFileSync(updatesDir, file, expectedSha256, expectedSize)
    }

    private fun verifyStagedFileSync(
        updatesDir: File,
        file: File,
        expectedSha256: String,
        expectedSize: Long?,
    ): Boolean {
        if (!AndroidReleaseUpdate.isSafeChildFile(updatesDir, file)) return false
        if (!file.isFile) return false
        if (expectedSize != null && file.length() != expectedSize) return false
        return try {
            AndroidReleaseUpdate.verifyApkArchive(file, policy.maxApkBytes)
            AndroidReleaseUpdate.constantTimeEqualsHex(expectedSha256, AndroidReleaseUpdate.sha256Hex(file))
        } catch (_: Exception) {
            false
        }
    }

    private suspend fun getBounded(
        url: String,
        headers: Map<String, String>,
        maxBytes: Long,
        callTimeoutMs: Long,
    ): Pair<Int, ByteArray> {
        val (call, response) = openValidatedGet(url, headers, callTimeoutMs)
        return try {
            val code = response.code
            val encoding = response.header("Content-Encoding")?.trim()?.lowercase()
            val contentLength = if (encoding.isNullOrEmpty() || encoding == "identity") {
                response.header("Content-Length")?.trim()?.toLongOrNull()
            } else null
            if (contentLength != null && contentLength > maxBytes) {
                throw AndroidReleaseUpdate.UpdateException.SizeLimitExceeded(maxBytes)
            }
            val out = ByteArrayOutputStream()
            val buf = ByteArray(8 * 1024)
            var total = 0L
            cancelling(call) {
                response.body.byteStream().use { input ->
                    while (true) {
                        currentCoroutineContext().ensureActive()
                        val n = input.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > maxBytes) {
                            throw AndroidReleaseUpdate.UpdateException.SizeLimitExceeded(maxBytes)
                        }
                        out.write(buf, 0, n)
                    }
                }
            }
            code to out.toByteArray()
        } catch (e: AndroidReleaseUpdate.UpdateException) {
            currentCoroutineContext().ensureActive()
            throw e
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            currentCoroutineContext().ensureActive()
            throw AndroidReleaseUpdate.UpdateException.Network("Network error: ${e.message ?: e.javaClass.simpleName}", e)
        } finally {
            withContext(NonCancellable + Dispatchers.IO) { runCatching { response.close() } }
        }
    }

    private suspend fun openValidatedGet(
        initialUrl: String,
        headers: Map<String, String>,
        callTimeoutMs: Long,
    ): Pair<Call, Response> {
        var current = initialUrl
        for (hop in 0..AndroidReleaseUpdate.MAX_REDIRECTS) {
            val validated: HttpUrl = AndroidReleaseUpdate.validateUrl(current, policy)
            val reqBuilder = Request.Builder().url(validated).get()
            for ((k, v) in headers) {
                if (hop > 0 && k.equals("Accept", ignoreCase = true)) continue
                reqBuilder.header(k, v)
            }
            val call = client.newCall(reqBuilder.build())
            if (callTimeoutMs > 0L) {
                call.timeout().timeout(callTimeoutMs, TimeUnit.MILLISECONDS)
            }
            val response = try {
                call.await()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                currentCoroutineContext().ensureActive()
                throw AndroidReleaseUpdate.UpdateException.Network("Network error: ${e.message ?: e.javaClass.simpleName}", e)
            }
            if (response.code in REDIRECT_CODES) {
                val location = response.header("Location")
                withContext(NonCancellable + Dispatchers.IO) { runCatching { response.close() } }
                if (hop == AndroidReleaseUpdate.MAX_REDIRECTS) {
                    throw AndroidReleaseUpdate.UpdateException.UnsafeUrl("Too many redirects while fetching release.")
                }
                if (location.isNullOrBlank()) {
                    throw AndroidReleaseUpdate.UpdateException.UnsafeUrl("Redirect response is missing Location header.")
                }
                val resolved = validated.resolve(location)
                    ?: throw AndroidReleaseUpdate.UpdateException.UnsafeUrl("Invalid redirect target.")
                current = resolved.toString()
                continue
            }
            return call to response
        }
        throw AndroidReleaseUpdate.UpdateException.UnsafeUrl("Too many redirects while fetching release.")
    }

    companion object {
        private val REDIRECT_CODES = setOf(301, 302, 303, 307, 308)
    }
}

private suspend fun Call.await(): Response = suspendCancellableCoroutine { cont ->
    cont.invokeOnCancellation { cancel() }
    enqueue(object : Callback {
        override fun onFailure(call: Call, e: IOException) {
            cont.resumeWithException(e)
        }

        override fun onResponse(call: Call, response: Response) {
            cont.resume(response) { _, value, _ ->
                Dispatchers.IO.asExecutor().execute { runCatching { value.close() } }
            }
        }
    })
}

private suspend fun <T> cancelling(call: Call, block: suspend () -> T): T = coroutineScope {
    val done = AtomicBoolean(false)
    val guard = launch(start = CoroutineStart.UNDISPATCHED) {
        try {
            awaitCancellation()
        } finally {
            if (!done.get()) call.cancel()
        }
    }
    try {
        block()
    } catch (e: IOException) {
        // OkHttp can resume a blocked read with HTTP/2 CANCEL after the parent job is cancelled.
        // Preserve coroutine cancellation while still surfacing real peer resets on active jobs (#7782).
        currentCoroutineContext().ensureActive()
        throw e
    } finally {
        done.set(true)
        guard.cancel()
    }
}

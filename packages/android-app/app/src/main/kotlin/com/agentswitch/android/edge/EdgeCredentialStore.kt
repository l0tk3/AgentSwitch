package com.agentswitch.android.edge

import android.app.KeyguardManager
import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.util.Base64
import com.agentswitch.kit.edge.EdgeErrorCode
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeFieldCredentialProvider
import com.agentswitch.kit.support.KitJson
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlinx.serialization.Serializable

/**
 * Dedicated Android Keystore credential vault for on-site Edge capabilities (`docs/edge-tools-v0.md §2.4`).
 *
 * Strictly isolated from `KeystoreTokenVault` (separate Keystore alias & separate SharedPreferences file):
 * - Enforces `setUnlockedDeviceRequired(true)` on its AES-256-GCM Keystore key (API 28+, app `minSdk = 29`).
 * - Verifies `KeyguardManager.isDeviceLocked == false` before sealing or unsealing.
 * - Generates a fresh random opaque `credentialVersion` on every save and persists `(version, account, sealed)`
 *   atomically in a single JSON record so rotation never creates a version/ciphertext TOCTOU mismatch (#6703).
 * - Plaintext is unsealed ONLY via [revealAfterVerify] after DNS + peer IP/port + TLS identity verification succeed.
 */
class EdgeCredentialStore(
    context: Context,
    private val alias: String = DEFAULT_ALIAS,
) : EdgeFieldCredentialProvider {
    @Serializable
    private data class StoredRecord(
        val version: String,
        val account: String? = null,
        val sealed: String,
    )

    private val appContext = context.applicationContext
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val keyguard: KeyguardManager? = appContext.getSystemService(KeyguardManager::class.java)

    val isDeviceUnlocked: Boolean
        get() = keyguard?.isDeviceLocked != true

    /** Whether at least one local field credential is enrolled on this device. */
    override fun hasEnrolledCredentials(): Boolean = prefs.all.keys.any { it.startsWith(RECORD_PREFIX) }

    /** Store or rotate a local on-site credential (`local:<id>`). Requires device to be unlocked. */
    fun save(credentialRef: String, secret: String, account: String? = null): String {
        val id = normalizeLocalRef(credentialRef)
        requireUnlocked()
        val version = generateOpaqueVersion()
        try {
            val cipher = Cipher.getInstance(TRANSFORMATION).apply { init(Cipher.ENCRYPT_MODE, key()) }
            val sealed = cipher.doFinal(secret.toByteArray(Charsets.UTF_8))
            val encoded = Base64.encodeToString(cipher.iv + sealed, Base64.NO_WRAP)
            val record = StoredRecord(version = version, account = account?.takeIf { it.isNotEmpty() }, sealed = encoded)
            val json = KitJson.encodeToString(StoredRecord.serializer(), record)
            val ok = prefs.edit().putString(recordKey(id), json).commit()
            if (!ok) throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "failed to persist edge credential")
            return version
        } catch (e: EdgeException) {
            throw e
        } catch (_: UserNotAuthenticatedException) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "device unlock required for edge credential")
        } catch (e: Exception) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "edge keystore save failed: ${e.javaClass.simpleName}")
        }
    }

    fun delete(credentialRef: String) {
        val id = normalizeLocalRef(credentialRef)
        prefs.edit().remove(recordKey(id)).commit()
    }

    /** Non-secret version lookup for approval snapshots (does NOT unseal plaintext). */
    override fun versionOf(credentialRef: String): String? {
        if (!credentialRef.startsWith(LOCAL_PREFIX)) return null
        val id = credentialRef.removePrefix(LOCAL_PREFIX).trim()
        if (id.isEmpty()) return null
        return readRecord(id)?.version
    }

    /** Unseal plaintext atomically from the same record ONLY when unlocked and [expectedVersion] matches. */
    override fun revealAfterVerify(credentialRef: String, expectedVersion: String): EdgeFieldCredentialProvider.RevealedSecret {
        val id = normalizeLocalRef(credentialRef)
        requireUnlocked()
        val record = readRecord(id)
            ?: throw EdgeException(EdgeErrorCode.EDGE_NOT_FOUND, "edge credential not found")
        if (record.version != expectedVersion) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "edge credential rotated since approval")
        }
        try {
            val bytes = Base64.decode(record.sealed, Base64.NO_WRAP)
            if (bytes.size <= NONCE_BYTES) {
                throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "corrupt edge credential")
            }
            val cipher = Cipher.getInstance(TRANSFORMATION).apply {
                init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(TAG_BITS, bytes, 0, NONCE_BYTES))
            }
            val plaintext = String(cipher.doFinal(bytes, NONCE_BYTES, bytes.size - NONCE_BYTES), Charsets.UTF_8)
            return EdgeFieldCredentialProvider.RevealedSecret(
                label = "$LOCAL_PREFIX$id",
                secret = plaintext,
                account = record.account,
                version = record.version,
            )
        } catch (e: EdgeException) {
            throw e
        } catch (_: UserNotAuthenticatedException) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "device unlock required for edge credential")
        } catch (e: Exception) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "edge credential unavailable while locked: ${e.javaClass.simpleName}")
        }
    }

    private fun readRecord(id: String): StoredRecord? {
        val raw = prefs.getString(recordKey(id), null) ?: return null
        return runCatching { KitJson.decodeFromString(StoredRecord.serializer(), raw) }.getOrNull()
    }

    private fun requireUnlocked() {
        if (!isDeviceUnlocked) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "device must be unlocked to access field credentials")
        }
    }

    private fun key(): SecretKey {
        val store = KeyStore.getInstance(KEYSTORE).apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setUnlockedDeviceRequired(true)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE).apply { init(spec) }.generateKey()
    }

    private fun normalizeLocalRef(ref: String): String {
        if (!ref.startsWith(LOCAL_PREFIX)) {
            throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "only local:<id> credentials are supported on device")
        }
        val id = ref.removePrefix(LOCAL_PREFIX).trim()
        if (id.isEmpty()) throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "empty local credential id")
        return id
    }

    private fun recordKey(id: String) = "$RECORD_PREFIX$id"

    companion object {
        const val DEFAULT_ALIAS = "com.agentswitch.android.edge-field-secret"
        const val LOCAL_PREFIX = "local:"
        private const val RECORD_PREFIX = "rec:"
        private const val PREFS_NAME = "edge-field-secrets"
        private const val KEYSTORE = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val NONCE_BYTES = 12
        private const val TAG_BITS = 128
        private val random = SecureRandom()

        /** Fresh random opaque version token generated on each save (zero plaintext derivation; #6703). */
        fun generateOpaqueVersion(): String {
            val bytes = ByteArray(16)
            random.nextBytes(bytes)
            return "v1:" + bytes.joinToString("") { "%02x".format(it.toInt() and 0xff) }
        }
    }
}

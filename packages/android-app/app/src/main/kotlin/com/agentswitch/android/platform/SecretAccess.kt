package com.agentswitch.android.platform

import android.app.Activity
import android.app.KeyguardManager
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import java.util.UUID
import java.util.concurrent.Executor

// What the password book (settings/PasswordsScreen.kt) needs of the phone: its owner, asked before a secret is shown
// or copied (BiometricPrompt, the screen lock's PIN or pattern allowed: the iPhone's `.deviceOwnerAuthentication`),
// and a clipboard that forgets a copied secret after a minute.

/**
 * Asks the phone's owner (fingerprint, face, or the screen lock's PIN / pattern / password). [done]: true when passed;
 * false and a sentence when it could not be asked or failed, false and null when the owner cancelled.
 */
fun confirmOwner(activity: Activity?, title: String, done: (Boolean, String?) -> Unit) {
    if (activity == null) { done(false, "此设备不支持系统解锁。"); return }
    val keyguard = activity.getSystemService(KeyguardManager::class.java)
    if (keyguard?.isDeviceSecure != true) { done(false, "这台手机没有设锁屏密码：先在系统设置里设一个，才能看和复制密码。"); return }
    val executor = Executor { r -> activity.runOnUiThread(r) }
    val builder = BiometricPrompt.Builder(activity).setTitle(title)
    if (Build.VERSION.SDK_INT >= 30) {
        builder.setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG or BiometricManager.Authenticators.DEVICE_CREDENTIAL)
    } else {
        @Suppress("DEPRECATION") builder.setDeviceCredentialAllowed(true)
    }
    try {
        builder.build().authenticate(CancellationSignal(), executor, object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) = done(true, null)
            override fun onAuthenticationError(errorCode: Int, errString: CharSequence?) {
                val cancelled = errorCode == BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED || errorCode == BiometricPrompt.BIOMETRIC_ERROR_CANCELED ||
                    errorCode == 13 // the negative button
                done(false, if (cancelled) null else errString?.toString())
            }
        })
    } catch (e: Exception) {
        done(false, e.message ?: "没能打开系统解锁。")
    }
}

/**
 * A secret on the clipboard for a minute: marked sensitive (Android 13+ leaves it out of the copy preview), and taken
 * off after [keepMs] — only while what is there is still the one copied here, never something copied since. The app
 * may not read the clipboard from behind: a minute that ends there is finished when the app is next in front.
 */
object SecretClipboard {
    const val keepMs = 60_000L

    private val main = Handler(Looper.getMainLooper())
    /** The label of the clip put there last, and when it is due to go. */
    private var mine: String? = null
    private var due = 0L
    private var watching = false

    fun copy(context: Context, text: String) {
        val app = context.applicationContext
        val manager = app.getSystemService(ClipboardManager::class.java) ?: return
        val label = "AgentSwitch " + UUID.randomUUID().toString().take(8)
        val clip = ClipData.newPlainText(label, text)
        clip.description.extras = PersistableBundle().apply {
            putBoolean(if (Build.VERSION.SDK_INT >= 33) ClipDescription.EXTRA_IS_SENSITIVE else "android.content.extra.IS_SENSITIVE", true)
        }
        manager.setPrimaryClip(clip)
        mine = label
        due = System.currentTimeMillis() + keepMs
        main.postDelayed({ forget(app) }, keepMs)
        if (!watching) {
            watching = true
            ProcessLifecycleOwner.get().lifecycle.addObserver(object : DefaultLifecycleObserver {
                override fun onStart(owner: LifecycleOwner) { forget(app) }
            })
        }
    }

    /** Takes the secret off once its minute is up, if it is still the clipboard's. */
    private fun forget(context: Context) {
        val label = mine ?: return
        if (System.currentTimeMillis() < due) return
        // From behind the clipboard reads as empty: tried again when the app is in front.
        if (!ProcessLifecycleOwner.get().lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED)) return
        val manager = context.getSystemService(ClipboardManager::class.java) ?: return
        val now = try { manager.primaryClipDescription } catch (_: Exception) { null }
        if (now == null) { mine = null; return }
        if (now.label?.toString() == label) {
            if (Build.VERSION.SDK_INT >= 28) manager.clearPrimaryClip() else manager.setPrimaryClip(ClipData.newPlainText("", ""))
        }
        mine = null
    }
}

package com.agentswitch.android.platform

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.runtime.DisposableEffect
import android.view.Window
import android.view.WindowManager
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import androidx.activity.compose.BackHandler
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.agentswitch.android.AppSettings
import com.agentswitch.android.design.DitherShadow
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.PixelSprite
import com.agentswitch.android.design.Scanlines
import com.agentswitch.android.design.SectionLabel
import com.agentswitch.android.design.SquareButton
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.kit.design.PixelArt
import com.agentswitch.kit.design.PixelIcon
import java.util.concurrent.Executor

/**
 * The gate in front of the whole app (the iPhone's Face ID lock; app-v0 §6: a lost phone must not send tasks), with the
 * phone's own fingerprint, face or screen lock. Off by default; when on, the app locks at launch and whenever it goes
 * behind. The setting is kept in [AppSettings]. One per process: the activity may be made again while the app is locked.
 */
class AppLock internal constructor(
    on: Boolean,
    private val save: (Boolean) -> Unit,
    /** The phone's own question (for tests, an answer of their own): `done` gets whether the owner passed. */
    private val authenticate: (activity: Activity?, reason: String, fail: (String?) -> Unit, done: (Boolean) -> Unit) -> Unit = ::systemPrompt,
) {
    var enabled: Boolean by mutableStateOf(on)
        private set
    var locked: Boolean by mutableStateOf(on)
        private set
    var lastError: String? by mutableStateOf(null)
        private set

    /** The phone's question was put for this lock already: once each time it locks, not each time the app is back. */
    private var asked = false

    /** A question of the phone's is out; [behind]: the app went behind meanwhile (its PIN screen, or the owner left). */
    private var out = false
    private var behind = false

    /** For labels: the phone's own lock, whichever way it is opened. */
    val biometryName: String get() = "Screen Lock"

    /**
     * Gone behind: locked, and asked again when it is in front. Not while the phone's question is out — its PIN screen
     * puts the app behind too; if that question is not passed, the app locks then.
     */
    fun lockIfEnabled() {
        if (out) { behind = true; return }
        if (!enabled) return
        locked = true
        asked = false
    }

    /**
     * In front: the phone's question, once for each lock — put while behind, the phone only cancels it (user #2945:
     * back to「Authentication canceled」); cancelled, the button asks again.
     */
    fun ask(activity: Activity?) {
        if (!locked || asked || out) return
        asked = true
        unlock(activity)
    }

    fun unlock(activity: Activity?) {
        put(activity, "解锁 AgentSwitch") { if (it) locked = false }
    }

    /** Turning the lock on or off both need the owner, so a borrowed unlocked phone cannot switch it off. */
    fun setEnabled(on: Boolean, activity: Activity?) {
        if (on == enabled) return
        put(activity, if (on) "开启解锁保护" else "关闭解锁保护") { ok -> if (ok) { enabled = on; save(on) } }
    }

    private fun put(activity: Activity?, reason: String, then: (Boolean) -> Unit) {
        if (out) return
        out = true
        behind = false
        authenticate(activity, reason, { lastError = it }) { ok ->
            out = false
            if (ok) lastError = null
            then(ok)
            // Behind meanwhile and not passed: as it would have been (no question of its own again until it is back).
            if (behind && !ok && enabled && !locked) { locked = true; asked = false }
            behind = false
        }
    }

    companion object {
        const val KEY = "faceIDLockEnabled"
        private var shared: AppLock? = null
        fun of(settings: AppSettings): AppLock =
            shared ?: AppLock(settings.bool(KEY, false), { settings.putBool(KEY, it) }).also { shared = it }
    }
}

private fun systemPrompt(activity: Activity?, reason: String, fail: (String?) -> Unit, done: (Boolean) -> Unit) {
    if (activity == null || Build.VERSION.SDK_INT < 30) {
        fail("此设备不支持系统解锁"); done(false); return
    }
    val manager = activity.getSystemService(BiometricManager::class.java)
    val allowed = BiometricManager.Authenticators.BIOMETRIC_STRONG or BiometricManager.Authenticators.DEVICE_CREDENTIAL
    if (manager?.canAuthenticate(allowed) != BiometricManager.BIOMETRIC_SUCCESS) {
        fail("此设备未设置密码或生物识别"); done(false); return
    }
    val executor = Executor { r -> activity.runOnUiThread(r) }
    val prompt = BiometricPrompt.Builder(activity)
        .setTitle(reason)
        .setAllowedAuthenticators(allowed)
        .build()
    prompt.authenticate(CancellationSignal(), executor, object : BiometricPrompt.AuthenticationCallback() {
        override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) { done(true) }
        override fun onAuthenticationError(errorCode: Int, errString: CharSequence?) {
            val cancelled = errorCode == 10 || errorCode == 13 // user cancelled, negative button
            fail(if (cancelled) null else errString?.toString())
            done(false)
        }
    })
}

/**
 * The app's pages under the lock (user #2945; review #2969, #2978 on the iPhone's): to them the app is behind while it is
 * locked — their lifecycle stops at CREATED — so nothing that is only for a user who sees it happens: a room or topic
 * is not marked read, a terminal neither streams nor takes the size, a Browser tab is not taken, the camera is let go.
 * Unlocked, they start again as when the app comes back. What the app does from every page (the notifications) follows
 * the activity itself.
 */
class LockedLifecycle internal constructor(private val parent: LifecycleOwner, mainThread: Boolean) : LifecycleOwner {
    constructor(parent: LifecycleOwner) : this(parent, mainThread = true)

    private val registry = if (mainThread) LifecycleRegistry(this) else LifecycleRegistry.createUnsafe(this)
    private var locked = false
    private val follow = LifecycleEventObserver { _, _ -> update() }

    override val lifecycle: Lifecycle get() = registry

    init {
        parent.lifecycle.addObserver(follow)
        update()
    }

    fun lock(on: Boolean) {
        if (on == locked) return
        locked = on
        update()
    }

    fun release() {
        parent.lifecycle.removeObserver(follow)
        if (registry.currentState != Lifecycle.State.INITIALIZED) registry.currentState = Lifecycle.State.DESTROYED
    }

    private fun update() {
        val outer = parent.lifecycle.currentState
        if (registry.currentState == Lifecycle.State.DESTROYED || outer == Lifecycle.State.INITIALIZED) return
        registry.currentState = if (outer == Lifecycle.State.DESTROYED) outer
            else if (locked && outer.isAtLeast(Lifecycle.State.STARTED)) Lifecycle.State.CREATED else outer
    }
}

/** [content] with [LockedLifecycle] for a lifecycle; the activity's own stays [LocalAppLifecycle]. */
@Composable
fun UnderTheLock(locked: Boolean, content: @Composable () -> Unit) {
    val parent = LocalLifecycleOwner.current
    val owner = remember(parent) { LockedLifecycle(parent) }
    DisposableEffect(owner) { onDispose { owner.release() } }
    SideEffect { owner.lock(locked) }
    CompositionLocalProvider(LocalLifecycleOwner provides owner, LocalAppLifecycle provides parent) { content() }
}

/** The activity's lifecycle, past the lock: for what the app does from every page while it is in front. */
val LocalAppLifecycle = staticCompositionLocalOf<LifecycleOwner?> { null }

/**
 * With the lock on, the app switcher shows no page of the app (user #2945; the iPhone covers its snapshot): from
 * Android 13 the system takes no picture of it; before, the only way is to keep the window off pictures altogether.
 */
@Composable
fun AppSwitcherCover(on: Boolean) {
    val activity = rememberActivity()
    DisposableEffect(on, activity) {
        if (!on || activity == null) return@DisposableEffect onDispose { }
        if (Build.VERSION.SDK_INT >= 33) {
            activity.setRecentsScreenshotEnabled(false)
            onDispose { activity.setRecentsScreenshotEnabled(true) }
        } else {
            val window = activity.window
            SecureWindow.hold(window)
            onDispose { SecureWindow.release(window) }
        }
    }
}

/**
 * FLAG_SECURE on a window, for whoever needs it (a secret on screen; the lock's cover before Android 13): off again only
 * when the last one lets go, so one leaving does not lift another's. Main thread only.
 */
object SecureWindow {
    private val holds = java.util.WeakHashMap<Window, Int>()

    fun hold(window: Window) {
        val n = (holds[window] ?: 0) + 1
        holds[window] = n
        if (n == 1) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
    }

    fun release(window: Window) {
        val n = (holds[window] ?: return) - 1
        if (n > 0) { holds[window] = n; return }
        holds.remove(window)
        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
    }
}

/** The activity a composition lives in. */
@Composable
fun rememberActivity(): Activity? {
    var c: Context = LocalContext.current
    while (c is ContextWrapper) { if (c is Activity) return c; c = c.baseContext }
    return null
}

/**
 * While the app is locked: a window of its own over the app's (user #2945, the iPhone's #2859). Under it every page,
 * sheet, box, draft and place in a list stays as it was; it is above any dialog the app had open, takes every touch and
 * key, and Back puts the app behind as on the app's first page.
 */
@Composable
fun LockWindow(lock: AppLock) {
    val activity = rememberActivity()
    Dialog(
        onDismissRequest = { },
        properties = DialogProperties(dismissOnBackPress = false, dismissOnClickOutside = false, usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        // Put while the app is behind: no fade in, no dimming of what is under it; the bars' icons as the app's own.
        val view = LocalView.current
        val window = (view.parent as? DialogWindowProvider)?.window
        val dark = Theme.isDark
        SideEffect {
            window?.setWindowAnimations(0)
            window?.setDimAmount(0f)
            window?.let { w -> WindowCompat.getInsetsController(w, view).run { isAppearanceLightStatusBars = !dark; isAppearanceLightNavigationBars = !dark } }
        }
        BackHandler { activity?.moveTaskToBack(true) }
        LockView(lock)
    }
}

/** The lock's face, the whole screen (the Swift's `LockView`). */
@Composable
fun LockView(lock: AppLock) {
    val activity = rememberActivity()
    if (LocalLook.current.isClassic) {
        Column(
            Modifier.fillMaxSize().background(Theme.base).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(20.dp, Alignment.CenterVertically),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            PixelSprite(PixelArt.lock, pixel = 6.dp, color = Theme.secondaryInk, strength = 0.9f, cell = 7.0 / 3)
            Text("AgentSwitch Locked", color = Theme.ink, style = plain(20, FontWeight.Bold))
            SquareButton("Unlock with ${lock.biometryName}", { lock.unlock(activity) }, expand = false, prominent = true)
            lock.lastError?.let { Text(it, color = Theme.failed, style = plain(13), textAlign = TextAlign.Center) }
        }
        return
    }
    Box(Modifier.fillMaxSize().background(Theme.base), contentAlignment = Alignment.Center) {
        Scanlines(Modifier.fillMaxSize())
        Box(Modifier.padding(horizontal = 24.dp).widthIn(max = 320.dp)) {
            DitherShadow(Modifier.matchParentSize().offset(6.dp, 6.dp))
            Column(
                Modifier.fillMaxWidth().background(Theme.panel, RectangleShape).border(1.dp, Theme.line, RectangleShape).padding(24.dp),
                verticalArrangement = Arrangement.spacedBy(18.dp, Alignment.CenterVertically),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                SectionLabel("LOCKED")
                PixelIconView(PixelIcon.lock, tier = PixelIcon.Tier.Hero, color = Theme.ink)
                Text("AgentSwitch Locked", color = Theme.ink, style = mono(18, FontWeight.Bold))
                SquareButton("Unlock with ${lock.biometryName}", { lock.unlock(activity) }, expand = true, prominent = true)
                lock.lastError?.let { Text(it, color = Theme.failed, style = mono(12), textAlign = TextAlign.Center) }
            }
        }
    }
}

package com.agentswitch.android.platform

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.android.AgentSwitchApp
import com.agentswitch.android.AppSettings
import com.agentswitch.android.MainActivity
import com.agentswitch.kit.live.LiveState
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

// Following the Mac from behind (docs/app-v0.md §5b “后台跟随”, 2026-11-12) and compliant Edge jump-tunnel keep-alive
// (`Edge-Tunnel-Keepalive-Spec-8010.md` §1.3).
//
// Android freezes an app within seconds of its leaving the screen. While something is in progress — a terminal at work
// or an explicitly opted-in LAN jump tunnel — a single `connectedDevice` foreground service keeps the process alive and
// displays a non-secret ongoing notification. When neither terminals nor tunnels need it, the service and WakeLocks stop
// immediately.

/**
 * When the Mac is followed, given what is in progress: while anything runs; and for [lingerMs] after the last of it
 * stopped to wait for you — you may answer on the Mac, and work goes on — but not for as long as you leave it waiting:
 * a question left overnight must not keep the phone awake until morning (the notification about it stays).
 */
class FollowRule(private val lingerMs: Long = defaultLingerMs) {
    private var waitingSince: Long? = null

    /** `ending`: the last of it came to rest and the Mac has not said yet how it went (`TurnEnds.waits`, seconds). */
    fun follows(state: LiveState?, now: Long, ending: Boolean = false): Boolean {
        if (state == null) {
            waitingSince = null
            return ending
        }
        if (state.running > 0) {
            waitingSince = null
            return true
        }
        val since = waitingSince ?: now.also { waitingSince = it }
        // (A clock set back does not keep it following for longer than the linger.)
        return now - since in 0 until lingerMs
    }

    companion object {
        const val defaultLingerMs = 10 * 60_000L
    }
}

/** What is in progress as the ongoing notification says it, and whether the service that owns it should be running. */
class Follower internal constructor(
    context: Context?,
    private val settings: AppSettings?,
    private val notifier: Notifier?,
    private val notifierAllowed: () -> Boolean,
    private val startService: () -> Boolean,
) {
    constructor(context: Context, settings: AppSettings, notifier: Notifier) : this(
        context = context.applicationContext,
        settings = settings,
        notifier = notifier,
        notifierAllowed = { notifier.allowed },
        startService = {
            try {
                context.applicationContext.startForegroundService(Intent(context.applicationContext, FollowService::class.java))
                true
            } catch (_: Exception) {
                false
            }
        },
    )

    private val context: Context? = context?.applicationContext
    private val manager: NotificationManager? = this.context?.getSystemService(NotificationManager::class.java)
    private val rule = FollowRule()

    /** What the notification shows for terminal following: the summary and the Mac's name. */
    data class Shown(val state: LiveState?, val mac: String)

    /**
     * Strictly privacy-minimized ongoing-notification summary for explicitly opted-in ACTIVE background Edge jump
     * tunnels (`Edge-Tunnel-Keepalive-Spec-8010.md` Rev 2 §0.3, §1.3, `#8035`).
     * - [activeCount] counts strictly `ACTIVE` tunnels (NEVER `ACCEPTED`/`OPENING`).
     * - [stopCount] counts all non-terminal tunnels that tapping Stop will terminate so action copy ("停止" vs "全部停止")
     *   always matches actual scope even when 1 `ACTIVE` + 1 `OPENING` coexist.
     * - NEVER carries tokens, epochs, credentials, `requesterName`, `allowedSubnet`, or target hosts.
     */
    data class EdgeTunnelNotice(
        val activeCount: Int,
        val stopCount: Int = activeCount,
        val expiresAtEpochMs: Long,
    )

    /** Pure privacy-minimized lock-screen notification copy for unit-test canary assertions (§1.3, §1.4 #6). */
    internal data class TunnelNotificationCopy(
        val title: String,
        val text: String,
        val actionLabel: String,
    )

    /** What the service shows for terminal following; null: no terminal following active. */
    val shown = MutableStateFlow<Shown?>(null)

    /** Active opted-in Edge jump tunnel hold; null: no tunnel hold active. */
    val edgeTunnel = MutableStateFlow<EdgeTunnelNotice?>(null)

    /** Invoked immediately when user taps "停止 / Stop" on the ongoing tunnel notification. */
    var onEdgeTunnelStopRequested: (() -> Unit)? = null

    /**
     * Fail-closed foreground-service liveness callback:
     * - `true` ONLY after `FollowService.startForeground(...)` actually succeeds.
     * - `false` on `startForegroundService` failure, `startForeground` failure, missing notification permission, or `onDestroy()`.
     */
    var onEdgeTunnelServiceStateChanged: ((Boolean) -> Unit)? = null

    /** Set as the service is asked for and cleared as it ends: it is asked for once. */
    internal var running = false

    /** True ONLY while `FollowService.startForeground(...)` has succeeded and that instance has not started stopping/destroying. */
    @Volatile
    internal var foregroundActive = false

    private val serviceLock = Any()
    private var serviceTokenCounter = 0L
    private var activeServiceToken = 0L

    private var last: Pair<LiveState?, String> = null to "Mac"

    val notificationsAllowed: Boolean
        get() = notifierAllowed()

    val shouldKeepServiceRunning: Boolean
        get() = shown.value != null || edgeTunnel.value != null

    /** Terminal/room polling runs ONLY when terminal following is active — NEVER solely for an Edge tunnel (§1.3). */
    val shouldPollTerminals: Boolean
        get() = shown.value != null

    /** Settings › Alerts & Voice › Follow in Background. */
    var enabled: Boolean by mutableStateOf(settings?.bool(KEY, true) ?: true)
        private set

    fun choose(on: Boolean) {
        enabled = on
        settings?.putBool(KEY, on)
        sync(last.first, last.second)
    }

    init {
        manager?.createNotificationChannel(
            NotificationChannel(CHANNEL, "In Progress", NotificationManager.IMPORTANCE_LOW).apply {
                description = "有终端在工作或反向隧道保活时显示；这期间应用在后台保持连接。"
                setShowBadge(false)
            },
        )
    }

    /**
     * What is in progress now (`LiveSummary.state`; null: nothing). Called at every change and at every asking, so
     * the linger runs out by itself. Without leave to notify nothing is followed: there would be nothing to show and
     * nothing to tell.
     */
    fun sync(state: LiveState?, mac: String, ending: Boolean = false) {
        last = state to mac
        // An end still to come only keeps a following going, it starts none.
        val follows = enabled && notifierAllowed() && rule.follows(state, System.currentTimeMillis(), ending = ending && shown.value != null)
        shown.value = if (follows) Shown(state, mac) else null
        val shouldStart = synchronized(serviceLock) { shown.value != null && !running }
        if (shouldStart) start(forEdgeTunnel = false)
    }

    /**
     * Sync the Edge jump-tunnel foreground-service hold (`Edge-Tunnel-Keepalive-Spec-8010.md` §1.3).
     * Fail-closed when notifications are disallowed or service startup throws.
     */
    fun syncEdgeTunnel(notice: EdgeTunnelNotice?) {
        if (notice == null) {
            edgeTunnel.value = null
            return
        }
        if (!notifierAllowed()) {
            edgeTunnel.value = null
            onEdgeTunnelServiceStateChanged?.invoke(false)
            return
        }
        edgeTunnel.value = notice
        val action = synchronized(serviceLock) {
            when {
                foregroundActive -> 1
                !running -> 2
                else -> 0
            }
        }
        when (action) {
            1 -> onEdgeTunnelServiceStateChanged?.invoke(true)
            2 -> start(forEdgeTunnel = true)
        }
    }

    internal fun onServiceForegroundStarted(): Long {
        val token = synchronized(serviceLock) {
            val next = ++serviceTokenCounter
            activeServiceToken = next
            running = true
            foregroundActive = true
            next
        }
        onEdgeTunnelServiceStateChanged?.invoke(true)
        return token
    }

    /**
     * Synchronously mark this service instance as stopping BEFORE `stopForeground`/`stopSelf` so a newly approved
     * keep-alive tunnel immediately spawns a fresh service instead of racing with async `onDestroy()` (#8023 K2).
     */
    internal fun onServiceStopping(token: Long) {
        val owned = synchronized(serviceLock) {
            if (activeServiceToken != token) {
                false
            } else {
                activeServiceToken = 0L
                running = false
                foregroundActive = false
                true
            }
        }
        if (owned) {
            onEdgeTunnelServiceStateChanged?.invoke(false)
        }
    }

    internal fun onServiceForegroundFailed() {
        val shouldNotify = synchronized(serviceLock) {
            if (activeServiceToken != 0L) {
                false
            } else {
                running = false
                foregroundActive = false
                edgeTunnel.value = null
                true
            }
        }
        if (shouldNotify) {
            onEdgeTunnelServiceStateChanged?.invoke(false)
        }
    }

    internal fun onServiceDestroyed(token: Long = activeServiceToken) {
        val owned = synchronized(serviceLock) {
            if (token == 0L || activeServiceToken != token) {
                false
            } else {
                activeServiceToken = 0L
                running = false
                foregroundActive = false
                edgeTunnel.value = null
                true
            }
        }
        if (owned) {
            onEdgeTunnelServiceStateChanged?.invoke(false)
        }
    }

    internal fun onNotificationsRevoked() {
        edgeTunnel.value = null
        onEdgeTunnelServiceStateChanged?.invoke(false)
    }

    internal fun handleStopEdgeTunnelsAction() {
        val cb = onEdgeTunnelStopRequested
        if (cb != null) {
            cb.invoke()
        } else {
            edgeTunnel.value = null
        }
    }

    private fun start(forEdgeTunnel: Boolean) {
        synchronized(serviceLock) {
            if (running) return
            running = true
        }
        val started = startService()
        if (!started) {
            // Asked for from behind, later than Android allows, or blocked by OS: fail closed for tunnels!
            val notifyFail = synchronized(serviceLock) {
                if (activeServiceToken != 0L) {
                    false
                } else {
                    running = false
                    foregroundActive = false
                    if (forEdgeTunnel || edgeTunnel.value != null) {
                        edgeTunnel.value = null
                        true
                    } else {
                        false
                    }
                }
            }
            if (notifyFail) {
                onEdgeTunnelServiceStateChanged?.invoke(false)
            }
        }
    }

    /** The ongoing notification for `shown` and/or active opted-in `tunnel` (strictly non-secret). */
    internal fun notification(shown: Shown?, tunnel: EdgeTunnelNotice? = edgeTunnel.value): Notification {
        val ctx = requireNotNull(context) { "Follower.notification requires Android Context" }
        val state = shown?.state
        val lead = state?.lead
        val single = state?.rows?.singleOrNull()
        val open = if (tunnel == null && single != null) {
            Intent(Intent.ACTION_VIEW, Uri.parse(single.link), ctx, MainActivity::class.java)
        } else {
            Intent(ctx, MainActivity::class.java)
        }
        open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val builder = Notification.Builder(ctx, CHANNEL)
            .setSmallIcon(StatusIcon.of(ctx))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(if (tunnel != null) Notification.CATEGORY_SERVICE else Notification.CATEGORY_PROGRESS)
            .setContentIntent(PendingIntent.getActivity(ctx, 0, open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
        // Shown at once: by default Android holds a service's notification back for ten seconds.
        if (Build.VERSION.SDK_INT >= 31) builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)

        if (tunnel != null) {
            val copy = tunnelNotificationCopy(tunnel)
            val stopIntent = Intent(ctx, FollowService::class.java).setAction(ACTION_STOP_EDGE_TUNNELS)
            val stopPending = PendingIntent.getService(
                ctx,
                STOP_TUNNEL_REQUEST_CODE,
                stopIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            builder
                .setContentTitle(copy.title)
                .setContentText(copy.text)
                .addAction(Notification.Action.Builder(null, copy.actionLabel, stopPending).build())
            if (tunnel.expiresAtEpochMs > 0L) {
                builder.setShowWhen(true).setWhen(tunnel.expiresAtEpochMs).setUsesChronometer(true).setChronometerCountDown(true)
            }
            return builder.build()
        }

        if (state == null || lead == null) return builder.setContentTitle(if (shown == null) "AgentSwitch" else "Finishing").build()
        builder.setSubText(shown.mac)
        if (single != null) {
            builder.setContentTitle("${single.title} · ${word(single)}").setContentText(single.step)
            // The running clock of the one thing in progress, as the Live Activity has it.
            if (!single.needsYou) builder.setShowWhen(true).setWhen(single.startedAt).setUsesChronometer(true)
        } else {
            val lines = state.rows.map { "${it.title} · ${it.step}" }
            builder.setContentTitle(counts(state)).setContentText(lines.first())
            builder.setStyle(Notification.InboxStyle().also { style -> lines.forEach { style.addLine(it) } })
        }
        return builder.build()
    }

    companion object {
        const val CHANNEL = "following"
        const val ID = 1
        const val KEY = "followInBackground"
        const val ACTION_STOP_EDGE_TUNNELS = "com.agentswitch.android.action.STOP_EDGE_TUNNELS"
        private const val STOP_TUNNEL_REQUEST_CODE = 4719

        /** How often the Mac is asked from behind. In front the pages ask (every 4 seconds); behind, less often. */
        const val pollMs = 5_000L

        /** Bounded WakeLock window for opted-in background Edge jump tunnels (30s hold, renewed every 20s). */
        const val TUNNEL_WAKE_HOLD_MS = 30_000L
        const val TUNNEL_WAKE_RENEW_MS = 20_000L

        /**
         * Build strictly privacy-minimized lock-screen notification copy (`Edge-Tunnel-Keepalive-Spec-8010.md` Rev 2 §0.3, §1.3, `#8024 ③`, `#8035`):
         * shows ONLY truly `ACTIVE` tunnel count (`activeCount`) and exact stop scope (`停止` when `stopCount == 1`,
         * `全部停止` when `stopCount > 1`) — NEVER `requesterName`, `allowedSubnet`, tokens, target hosts, or unrelated terminal activity.
         */
        internal fun tunnelNotificationCopy(tunnel: EdgeTunnelNotice): TunnelNotificationCopy {
            val active = tunnel.activeCount.coerceAtLeast(1)
            val stopTotal = maxOf(active, tunnel.stopCount)
            val title = if (active > 1) "LAN 跳板活跃 ($active)" else "LAN 跳板活跃"
            val actionLabel = if (stopTotal > 1) "全部停止" else "停止"
            val text = "后台保活中 · 解锁应用查看详情或点击「$actionLabel」"
            return TunnelNotificationCopy(title = title, text = text, actionLabel = actionLabel)
        }

        private fun word(row: LiveState.Row): String = if (row.needsYou) "Needs You" else "Busy"

        /** "1 Needs You · 2 Busy": the ones waiting for you first, as the rows are ordered. */
        internal fun counts(state: LiveState): String =
            listOfNotNull(
                if (state.waiting > 0) "${state.waiting} Needs You" else null,
                if (state.running > 0) "${state.running} Busy" else null,
            ).joinToString(" · ")
    }
}

/**
 * The service behind [Follower]:
 * - Keeps the app unfrozen while either terminal following (`follower.shown != null`) OR an explicitly opted-in Edge
 *   jump tunnel (`follower.edgeTunnel != null`) is active, and stops immediately once BOTH become null.
 * - Terminal/room polling runs ONLY when `follower.shown != null` (zero terminal polling when holding solely for a
 *   jump tunnel).
 * - Holds a bounded `PARTIAL_WAKE_LOCK` (`30s` acquired, renewed every `20s`) while `follower.edgeTunnel != null` and
 *   releases it immediately when `edgeTunnel` clears or `onDestroy()` runs.
 * - Handles one-tap notification Stop (`ACTION_STOP_EDGE_TUNNELS`) immediately via `follower.handleStopEdgeTunnelsAction()`.
 */
class FollowService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var wake: PowerManager.WakeLock? = null
    private var tunnelWake: PowerManager.WakeLock? = null
    private var serviceToken: Long = 0L

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == Follower.ACTION_STOP_EDGE_TUNNELS) {
            (application as AgentSwitchApp).follower.handleStopEdgeTunnelsAction()
        }
        return START_NOT_STICKY
    }

    override fun onCreate() {
        super.onCreate()
        val app = application as AgentSwitchApp
        val follower = app.follower
        try {
            startForeground(
                Follower.ID,
                follower.notification(follower.shown.value, follower.edgeTunnel.value),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            )
        } catch (_: Exception) {
            follower.onServiceForegroundFailed()
            stopSelf()
            return
        }
        serviceToken = follower.onServiceForegroundStarted()
        val power = getSystemService(PowerManager::class.java)
        wake = power?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "AgentSwitch:follow")?.apply { setReferenceCounted(false) }
        tunnelWake = power?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "AgentSwitch:edgeTunnel")?.apply { setReferenceCounted(false) }
        val manager = getSystemService(NotificationManager::class.java)
        scope.launch {
            combine(follower.shown, follower.edgeTunnel) { shown, tunnel -> shown to tunnel }.collect { (shown, tunnel) ->
                if (shown == null && tunnel == null) {
                    releaseTunnelWake()
                    // Clear foregroundActive/running synchronously BEFORE stopSelf so a rapid new approval never races with async onDestroy (#8023 K2).
                    follower.onServiceStopping(serviceToken)
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                } else {
                    if (tunnel == null) releaseTunnelWake()
                    manager?.notify(Follower.ID, follower.notification(shown, tunnel))
                }
            }
        }
        // Bounded PARTIAL_WAKE_LOCK strictly while an opted-in Edge tunnel is active (re-checks notificationsAllowed on every renewal; #8023 K2).
        scope.launch {
            while (true) {
                if (follower.edgeTunnel.value != null) {
                    if (!follower.notificationsAllowed) {
                        releaseTunnelWake()
                        follower.onNotificationsRevoked()
                    } else {
                        tunnelWake?.acquire(Follower.TUNNEL_WAKE_HOLD_MS)
                        delay(Follower.TUNNEL_WAKE_RENEW_MS)
                    }
                } else {
                    releaseTunnelWake()
                    follower.edgeTunnel.first { it != null }
                }
            }
        }
        // Terminal/room polling runs ONLY when `follower.shouldPollTerminals` (`shown != null`), never solely for tunnels.
        scope.launch {
            val model = app.model
            while (true) {
                if (follower.shouldPollTerminals) {
                    if (!model.inFront) {
                        wake?.acquire(Follower.pollMs * 6)
                        try {
                            model.refreshTerminals()
                            model.refreshRoomAttention()
                            model.refreshLive()
                        } catch (e: CancellationException) {
                            throw e
                        } catch (_: Exception) {
                        }
                    }
                    delay(Follower.pollMs)
                } else {
                    wake?.let { if (it.isHeld) it.release() }
                    follower.shown.first { it != null }
                }
            }
        }
    }

    private fun releaseTunnelWake() {
        tunnelWake?.let { if (it.isHeld) it.release() }
    }

    override fun onDestroy() {
        scope.cancel()
        wake?.let { if (it.isHeld) it.release() }
        releaseTunnelWake()
        (application as AgentSwitchApp).follower.onServiceDestroyed(serviceToken)
        super.onDestroy()
    }
}

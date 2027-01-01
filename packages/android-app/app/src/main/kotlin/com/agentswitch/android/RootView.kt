package com.agentswitch.android

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import androidx.activity.compose.BackHandler
import androidx.core.content.ContextCompat
import androidx.compose.ui.platform.LocalContext
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.design.Palette
import com.agentswitch.kit.design.HolidaySchedule
import java.time.Duration
import java.time.ZonedDateTime
import kotlinx.coroutines.delay
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.tween
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.ui.Alignment
import androidx.compose.ui.unit.dp
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import com.agentswitch.android.browser.LinkedPage
import com.agentswitch.android.browser.rememberOpenLink
import com.agentswitch.android.components.BannerStrip
import com.agentswitch.android.components.LocalOpenLink
import com.agentswitch.android.design.AgentSwitchTheme
import com.agentswitch.android.design.PixelBoxHost
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.reduceMotion
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.agentswitch.android.onboarding.AddMacSheet
import com.agentswitch.android.onboarding.OnboardingView
import com.agentswitch.android.onboarding.PairConfirmView
import com.agentswitch.android.platform.AppLock
import com.agentswitch.android.platform.AppSwitcherCover
import com.agentswitch.android.platform.LockWindow
import com.agentswitch.android.platform.UnderTheLock
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.platform.LocalView
import androidx.core.view.WindowCompat
import com.agentswitch.android.platform.rememberActivity
import com.agentswitch.kit.design.AppTheme
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.clearAndSetSemantics

/**
 * Onboarding until a Mac is paired, then the tabs; the pages and sheets over them; the floating boxes over everything.
 * Drawn in the look kept in the settings (docs/ui-v0.md §8), and again when it changes.
 */
@Composable
fun RootView(model: AppModel, settings: AppSettings) {
    val nav = remember { Nav() }
    val focus = androidx.compose.ui.platform.LocalFocusManager.current
    DisposableEffect(nav, focus) {
        nav.covering = { focus.clearFocus() }
        onDispose { nav.covering = {} }
    }
    DisposableEffect(model, nav) {
        val stop = model.onReset { nav.anotherMac() }
        onDispose { stop() }
    }
    val dark = when (settings.theme) {
        AppTheme.System -> isSystemInDarkTheme()
        AppTheme.Light -> false
        AppTheme.Dark -> true
    }
    val activeHoliday = settings.activeHoliday
    val palette = remember(
        settings.look,
        dark,
        settings.lightPalette,
        settings.darkPalette,
        settings.customLightPalette,
        settings.customDarkPalette,
        settings.activeHoliday,
        settings.holidayDecorationsOnly,
    ) {
        Palette.fromTokens(settings.resolvedTokens(settings.look, dark))
    }
    val demo = LocalDemo.current
    val context = LocalContext.current
    // Automatic Holiday schedule: reconcile on resume, date/time/timezone changes, and exact local boundaries.
    if (!demo) {
        LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { settings.reconcileHoliday() }
        DisposableEffect(context, settings) {
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(ctx: Context?, intent: Intent?) {
                    settings.reconcileHoliday()
                }
            }
            val filter = IntentFilter().apply {
                addAction(Intent.ACTION_DATE_CHANGED)
                addAction(Intent.ACTION_TIME_CHANGED)
                addAction(Intent.ACTION_TIMEZONE_CHANGED)
            }
            ContextCompat.registerReceiver(context, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
            onDispose { runCatching { context.unregisterReceiver(receiver) } }
        }
        LaunchedEffect(settings) {
            while (true) {
                val now = ZonedDateTime.now()
                val next = HolidaySchedule.nextBoundary(now)
                val waitMs = Duration.between(now, next).toMillis().coerceAtLeast(1_000L)
                // Sleep in <= 1h chunks so deep sleep or wall-clock jumps never overshoot a holiday boundary.
                delay(minOf(waitMs, 3_600_000L))
                settings.reconcileHoliday()
            }
        }
    }
    val view = LocalView.current
    val rootActivity = rememberActivity()
    SideEffect {
        val window = rootActivity?.window ?: return@SideEffect
        val controller = WindowCompat.getInsetsController(window, view)
        controller.isAppearanceLightStatusBars = !dark
        controller.isAppearanceLightNavigationBars = !dark
    }
    AgentSwitchTheme(settings.look, dark = dark, holiday = activeHoliday, palette = palette) {
        // The lock (Settings › Security): it locks when the app goes behind, and asks for the owner when it is in front.
        // Locked, the app stays as it was under a window of its own (LockWindow; user #2945, the iPhone's #2859): not
        // drawn, nothing of it read out, every page, sheet, draft and place kept for when it opens.
        val lock = remember { AppLock.of(settings) }
        val activity = rememberActivity()
        AppSwitcherCover(lock.enabled)
        SideEffect { model.locked = lock.locked }
        LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
            lock.ask(activity)
            model.locked = lock.locked
            if (!demo) {
                model.edge.onWake()
                model.edge.syncGateAndStream(model, lockedOverride = lock.locked)
            }
        }
        LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) {
            model.locked = lock.locked
            if (!demo) model.edge.syncGateAndStream(model, lockedOverride = lock.locked)
        }
        LifecycleEventEffect(Lifecycle.Event.ON_STOP) {
            // Sync `model.locked` synchronously BEFORE gating Edge tunnels so App Lock revokes keep-alive tunnels even without recomposition (#8023 K1, #8027).
            handleRootOnStop(
                lock = lock,
                onLockedSynced = { model.locked = it },
                onEdgeSync = { inFront, locked ->
                    model.edge.syncGateAndStream(model, inFrontOverride = inFront, lockedOverride = locked)
                },
                demo = demo,
            )
        }
        if (!demo) {
            DisposableEffect(context, model, lock) {
                val lockReceiver = object : BroadcastReceiver() {
                    override fun onReceive(ctx: Context?, intent: Intent?) {
                        model.locked = lock.locked
                        if (intent?.action == Intent.ACTION_SCREEN_ON || intent?.action == Intent.ACTION_USER_PRESENT) {
                            model.edge.onWake()
                        }
                        model.edge.syncGateAndStream(model, lockedOverride = lock.locked)
                    }
                }
                val filter = IntentFilter().apply {
                    addAction(Intent.ACTION_SCREEN_OFF)
                    addAction(Intent.ACTION_SCREEN_ON)
                    addAction(Intent.ACTION_USER_PRESENT)
                }
                ContextCompat.registerReceiver(context, lockReceiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
                onDispose { runCatching { context.unregisterReceiver(lockReceiver) } }
            }
            LaunchedEffect(model.inFront, model.locked, model.api, model.profile, model.connection, model.edge.nodePermissions, model.macs.servers) {
                model.edge.syncGateAndStream(model)
            }
            LaunchedEffect(model.inFront, model.locked) {
                if (model.inFront && !model.locked) {
                    model.appUpdater.checkIfDue()
                }
            }
            val tunnelCloseSeq = model.edge.tunnelSnapshot.closeEventSeq
            LaunchedEffect(tunnelCloseSeq) {
                if (tunnelCloseSeq > 0L) {
                    com.agentswitch.android.edge.tunnelCloseNotice(model.edge.tunnelSnapshot.lastCloseReason)?.let { notice ->
                        model.banner = notice
                    }
                }
            }
        }
        val hidden = if (lock.locked) Modifier.clearAndSetSemantics { } else Modifier
        // Only web links open from model output (Markdown's inline parser also drops other schemes): an agentswitch://
        // link in a result must not start pairing with a Mac someone else chose. They open in the Mac's shared browser,
        // the page over where the link was (browser-v0 §1 入口; LinkOpener); without it, in the phone's browser.
        UnderTheLock(lock.locked) {
        CompositionLocalProvider(LocalAppModel provides model, LocalSettings provides settings, LocalNav provides nav, LocalOpenLink provides rememberOpenLink(model)) {
            // Not drawn while locked, too: the frame the app is back in, before the lock's window is, shows none of it.
            Box(Modifier.fillMaxSize().background(Theme.base).drawWithContent { if (!lock.locked) drawContent() }.then(hidden)) {
                PixelBoxHost {
                    Box(Modifier.fillMaxSize().background(Theme.base)) {
                        if (model.isPaired) MainTabs() else OnboardingView()
                        Pages(nav)
                        // A tapped link's page, over where the link was (LinkOpener).
                        model.linkedPage?.let { tab -> key(tab.id) { LinkedPage(tab) } }
                        // Top floating Edge overlays: active jump tunnel banner + Plan A Edge activity pill (in-place
                        // expandable command card) stacked safely below status bar with zero layout shift (#7942 ②, #8342, #8474).
                        if (model.isPaired && !lock.locked) {
                            if (model.edge.activityPill?.expanded == true) {
                                // Click-outside scrim ONLY while expanded: collapses/closes without disturbing underlying view (#8474).
                                Box(
                                    Modifier
                                        .fillMaxSize()
                                        .clickable(
                                            interactionSource = remember { MutableInteractionSource() },
                                            indication = null,
                                            onClick = { model.edge.collapseOrDismissActivityPill() },
                                        ),
                                )
                            }
                            Column(
                                Modifier
                                    .fillMaxWidth()
                                    .statusBarsPadding()
                                    .padding(top = 6.dp),
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                if (model.edge.tunnelSnapshot.activeTunnels.isNotEmpty()) {
                                    com.agentswitch.android.edge.EdgeActiveTunnelBanner(
                                        tunnels = model.edge.tunnelSnapshot.activeTunnels,
                                        onStopOne = { id -> model.edge.stopTunnel(id) },
                                        onStopAll = { model.edge.stopAllTunnels() },
                                        applyStatusBarsPadding = false,
                                    )
                                }
                                com.agentswitch.android.edge.EdgeActivityPill(
                                    state = model.edge.activityPill,
                                    onToggleExpand = {
                                        if (model.edge.activityPill?.expanded == true) {
                                            model.edge.collapseOrDismissActivityPill()
                                        } else {
                                            model.edge.setActivityPillExpanded(true)
                                        }
                                    },
                                    onOpenAllLogs = {
                                        model.edge.dismissActivityPill()
                                        model.edge.requestFocusActivityLog()
                                        if (nav.top?.key != "edge-tools") {
                                            nav.push("edge-tools") {
                                                com.agentswitch.android.edge.EdgeSettingsPage(
                                                    onOpenApproval = { job -> model.edge.activeApproval = job },
                                                    onOpenRemoteLocalApproval = { item -> model.edge.openRemoteLocalApproval(item) },
                                                )
                                            }
                                        }
                                    },
                                    onDismiss = { model.edge.dismissActivityPill() },
                                )
                            }
                        }
                        // What the app says in passing, over all of them; the pairing page shows it itself.
                        if (model.isPaired) model.banner?.let { BannerStrip(it) { model.banner = null } }
                    }
                }
            }
            // A pairing link from a tap or a scan: who it says it is, before anything is sent.
            val link = model.incomingPairingLink
            LaunchedEffect(link) {
                if (link != null) nav.present("pair", stays = true) { PairConfirmView(link) }
            }
            LaunchedEffect(model.addingMac) {
                if (model.addingMac) nav.present("addmac", stays = true) { AddMacSheet() }
            }
            val pendingTunnel = model.edge.tunnelSnapshot.pendingApproval
            val pendingEdge = model.edge.activeApproval
            val pendingRemoteLocal = model.edge.activeRemoteLocalApproval
            if (!lock.locked && pendingTunnel != null && (demo || (model.edge.isDeviceUnlocked && model.inFront && model.edge.enabled))) {
                Box(Modifier.fillMaxSize().background(Theme.base).clickable(remember { MutableInteractionSource() }, null) { }) {
                    com.agentswitch.android.edge.EdgeTunnelApprovalSheet(
                        tunnel = pendingTunnel,
                        notificationsAllowed = demo || model.edge.canKeepTunnelAliveInBackground,
                        onAllow = { keepAlive, allowPublic, publicEpoch ->
                            model.edge.approveTunnel(
                                tunnelId = pendingTunnel.tunnelId,
                                keepAliveInBackground = keepAlive,
                                allowPublicEgress = allowPublic,
                                expectedPublicEgressEpoch = publicEpoch,
                            )
                        },
                        onDeny = { model.edge.denyTunnel(pendingTunnel.tunnelId) },
                    )
                }
                BackHandler { model.edge.denyTunnel(pendingTunnel.tunnelId) }
            } else if (!lock.locked && pendingEdge != null && (demo || (model.edge.isDeviceUnlocked && model.edge.snapshot.canAcceptNewJob))) {
                Box(Modifier.fillMaxSize().background(Theme.base).clickable(remember { MutableInteractionSource() }, null) { }) {
                    com.agentswitch.android.edge.EdgeApprovalSheet(
                        job = pendingEdge,
                        snapshot = model.edge.snapshot,
                        verifiedIdentity = model.edge.verifiedIdentities[pendingEdge.jobId],
                        resolvedCredentialVersion = model.edge.resolveCredentialVersion(pendingEdge),
                        busy = model.edge.actionBusy,
                        error = model.edge.actionError,
                        onVerifyIdentity = { model.edge.verifyTlsIdentity(pendingEdge) },
                        onApproveOnce = { model.edge.approve(pendingEdge.jobId) },
                        onGrant = { ttl -> model.edge.approve(pendingEdge.jobId, grantTtlSec = ttl) },
                        onDeny = { model.edge.deny(pendingEdge.jobId) },
                        onDismiss = { model.edge.dismissApprovalCard() },
                    )
                }
                BackHandler { if (!model.edge.actionBusy) model.edge.dismissApprovalCard() }
            } else if (!lock.locked && pendingRemoteLocal != null && (demo || model.edge.isDeviceUnlocked)) {
                val remoteBindingEpoch = model.edge.remoteLocalBindingEpoch
                Box(Modifier.fillMaxSize().background(Theme.base).clickable(remember { MutableInteractionSource() }, null) { }) {
                    com.agentswitch.android.edge.RemoteMacApprovalSheet(
                        approval = pendingRemoteLocal,
                        serverName = model.edge.remoteLocalServerName.ifBlank { model.profile?.name ?: "Mac" },
                        bindingEpoch = remoteBindingEpoch,
                        busy = model.edge.remoteLocalBusy,
                        error = model.edge.remoteLocalError,
                        onApproveOnce = { allowPrivate ->
                            model.edge.decideRemoteLocalApproval(
                                pendingRemoteLocal,
                                approve = true,
                                allowApprovedPrivate = allowPrivate,
                                expectedBindingEpoch = remoteBindingEpoch,
                            )
                        },
                        onDeny = {
                            model.edge.decideRemoteLocalApproval(
                                pendingRemoteLocal,
                                approve = false,
                                expectedBindingEpoch = remoteBindingEpoch,
                            )
                        },
                        onDismiss = { model.edge.dismissRemoteLocalApprovalCard() },
                    )
                }
                BackHandler { if (!model.edge.remoteLocalBusy) model.edge.dismissRemoteLocalApprovalCard() }
            }
            BackHandler(enabled = !nav.isEmpty) { nav.pop() }
        }
        }
        if (lock.locked) LockWindow(lock)
    }
}

/** The pages and sheets over the tabs, each coming in from its side and going out the way it came. */
@Composable
private fun Pages(nav: Nav) {
    val still = reduceMotion()
    for (entry in nav.stack.toList()) {
        key(entry) {
            val spec = if (still) snap() else tween<androidx.compose.ui.unit.IntOffset>(220)
            AnimatedVisibility(
                visibleState = entry.visible,
                enter = if (entry.sheet) slideInVertically(spec) { it } else slideInHorizontally(spec) { it },
                exit = if (entry.sheet) slideOutVertically(spec) { it } else slideOutHorizontally(spec) { it },
            ) {
                // A page takes every touch on it: nothing under it is tapped through its gaps.
                val leaving = !entry.visible.targetState
                Box(Modifier.fillMaxSize().background(Theme.base).clickable(remember { MutableInteractionSource() }, null) { }.then(if (leaving) Modifier.untouched() else Modifier)) {
                    CompositionLocalProvider(LocalCovered provides (entry !== nav.top), LocalLeaving provides leaving) { entry.content() }
                }
            }
            LaunchedEffect(entry.visible.currentState, entry.visible.targetState) { nav.settled(entry) }
        }
    }
}

/** Touches on it reach nothing in it: a page sliding out is not one to tap on. */
private fun Modifier.untouched() = pointerInput(Unit) {
    awaitPointerEventScope { while (true) awaitPointerEvent(PointerEventPass.Initial).changes.forEach { it.consume() } }
}

/**
 * Synchronous `ON_STOP` gate for `RootView` (`#8023 K1`, `#8027`):
 * engages `AppLock` if enabled, mirrors `lock.locked` immediately without waiting for Compose `SideEffect`
 * recomposition or any extra broadcast, and gates Edge tunnels with `inFront = false`.
 */
internal fun handleRootOnStop(
    lock: AppLock,
    onLockedSynced: (Boolean) -> Unit,
    onEdgeSync: (inFront: Boolean, locked: Boolean) -> Unit,
    demo: Boolean,
) {
    lock.lockIfEnabled()
    val nowLocked = lock.locked
    onLockedSynced(nowLocked)
    if (!demo) {
        onEdgeSync(false, nowLocked)
    }
}

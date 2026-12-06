package com.carlink

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Rect
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.KeyEvent
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.lifecycleScope
import com.carlink.logging.Logger
import com.carlink.logging.logInfo
import com.carlink.logging.logWarn
import com.carlink.media.MediaSessionManager
import com.carlink.ocbm.Ocbm
import com.carlink.protocol.AdapterConfig
import com.carlink.protocol.KnownDevices
import com.carlink.ui.MainScreen
import com.carlink.ui.SettingsActions
import com.carlink.ui.SettingsScreen
import com.carlink.ui.components.VideoSurfaceState
import com.carlink.ui.components.captureSurfaceBitmap
import com.carlink.ui.components.rememberVideoSurfaceState
import com.carlink.ui.settings.DisplayMode
import com.carlink.ui.settings.DisplayModeStore
import com.carlink.ui.settings.SafeAreaPreference
import com.carlink.ui.theme.CarlinkTheme
import com.carlink.util.DisplayProfile
import com.carlink.util.EdgeInsets
import com.carlink.voice.VoiceKeys
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** Wait between applying the display mode and re-detecting the display in [MainActivity.reinitialize]. */
private const val REINIT_SETTLE_MS = 200L

/**
 * Main Activity — Entry Point for Carlink Native.
 *
 * The sole Activity in the app; owns every long-lived session object.
 *
 * Responsibilities:
 *  - Boot sequencing (logging → immersive → deferred CarlinkManager init) on the main thread.
 *  - Ownership of [CarlinkManager] (nullable to survive being destroyed before init completes).
 *  - Microphone runtime permission (denial is survivable).
 *  - The persisted [DisplayMode] applied to the window ([applyDisplayMode]); the content area it leaves is what the session declares.
 *  - In-place session rebuild via [reinitialize] (display-mode / content-area changes; the user-facing
 *    Reset Connection is `CarlinkManager.cleanSlateReset`, not a rebuild).
 *  - USB attach (onNewIntent, via manifest intent-filter) + detach (BroadcastReceiver)
 *    handling for faster disconnect detection than USB-transfer error paths provide.
 *  - Compose UI host: the top-level [CarlinkApp] composable keeps [MainScreen]
 *    continuously composed (to preserve the VideoSurface / HWC plane) and draws the
 *    [SettingsScreen] dashboard over it whenever video is not on screen (one-page app).
 */
class MainActivity : ComponentActivity() {
    // Nullable to prevent UninitializedPropertyAccessException if Activity
    // is destroyed before initialization completes (e.g., low memory kill)
    private var carlinkManager: CarlinkManager? = null

    /** The display the live manager was built for; a configuration change that moves its content area rebuilds. */
    private var activeProfile: DisplayProfile? = null

    /**
     * Which system bars the projection keeps — the user's persisted choice ([DisplayModeStore]),
     * read once here. It decides the content area, so it is applied to the window BEFORE the
     * display is detected and a change of it rebuilds the session like a panel change does.
     */
    private lateinit var displayModeStore: DisplayModeStore

    /** The user's own safe area (Fullscreen on a non-rectangular panel only, see [customSafeAreaAllowed]). */
    private lateinit var safeAreaStore: SafeAreaPreference
    private var displayMode: DisplayMode = DisplayMode.DEFAULT

    /**
     * App-scope MediaSession reference. Owned and lifecycle-managed by
     * [CarlinkMediaBrowserService] — this Activity only reads the live singleton via
     * [MediaSessionManager.instance] / [MediaSessionManager.getOrCreate] to pass into
     * [CarlinkManager]. Never released from here; the MBS releases on its own
     * `onDestroy`. Survival across tier-2 CarlinkManager rebuilds is now a property of
     * the Service lifecycle (Service stays alive across Activity destruction), not a
     * property of this field.
     *
     * Boot-race fix (2026-05-03): previously this Activity created the manager, which
     * meant the session didn't exist until the user tapped the launcher icon — AAOS
     * auto-launches the MBS at boot and probes onGetSession within ~50ms, so the
     * Activity-scoped initialize never won the race. The MBS creates it in its onCreate;
     * on a cold launch where the MBS is not running yet this Activity creates it first
     * (see [applyAudioTransferModeToMediaSession]) and the MBS adopts the same instance.
     */
    private var mediaSessionManager: MediaSessionManager? = null

    // Observable state for Compose — replacement triggers recomposition of CarlinkApp
    private val carlinkManagerState = mutableStateOf<CarlinkManager?>(null)

    // The in-flight rebuild ([reinitialize]): release of the old manager, settle delay, new manager.
    private var reinitJob: Job? = null

    // Microphone permission launcher. Denial is survivable — CarlinkManager still constructs;
    // mic features (Siri, phone-call capture) just fail silently.
    private val micPermissionLauncher =
        registerForActivityResult(
            ActivityResultContracts.RequestPermission(),
        ) { isGranted ->
            logInfo("Microphone permission ${if (isGranted) "granted" else "denied"}", tag = "MAIN")
        }

    /**
     * BroadcastReceiver for USB device detachment events.
     *
     * Provides immediate detection when the Carlinkit adapter is physically
     * disconnected, enabling faster recovery than waiting for USB transfer errors
     * to surface. Filters to known Carlinkit VID/PID pairs before signaling
     * [CarlinkManager.onUsbDeviceDetached] — other USB device events are ignored.
     */
    private val usbDetachReceiver =
        object : BroadcastReceiver() {
            override fun onReceive(
                context: Context,
                intent: Intent,
            ) {
                if (UsbManager.ACTION_USB_DEVICE_DETACHED == intent.action) {
                    val device =
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            intent.getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice::class.java)
                        } else {
                            @Suppress("DEPRECATION")
                            intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
                        }

                    device?.let {
                        // Only handle if it's a known Carlinkit device
                        if (KnownDevices.isKnownDevice(it.vendorId, it.productId)) {
                            logWarn(
                                "[USB_DETACH] Carlinkit device detached: VID=0x${it.vendorId.toString(16)} " +
                                    "PID=0x${it.productId.toString(16)} path=${it.deviceName}",
                                tag = "MAIN",
                            )
                            // Notify CarlinkManager of the detachment (null-safe)
                            carlinkManager?.onUsbDeviceDetached()
                        }
                    }
                }
            }
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Enable edge-to-edge display
        enableEdgeToEdge()

        // Keep screen on during projection
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        // Initialize logging
        initializeLogging()

        // The persisted display mode is applied to the window before the display is detected, so
        // the content area DisplayProfile.detect() derives matches the bars actually on screen.
        displayModeStore = DisplayModeStore(this)
        safeAreaStore = SafeAreaPreference(this)
        displayMode = displayModeStore.get()
        appliedDisplayMode = displayMode
        applyDisplayMode()

        // Defer CarlinkManager creation to the next main-looper tick so the decorView is
        // attached before DisplayProfile.detect() reads insets; before attachment
        // currentWindowMetrics.windowInsets comes back CONSUMED (all-zero) and the content
        // area silently equals the whole window.
        // NOTE: currentWindowMetrics.bounds is the FULL window (2400x960 on the emulator)
        // regardless of decorFitsSystemWindows — verified via dumpsys (mBounds/mAppBounds =
        // 2400x960 in SYSTEM_UI_VISIBLE). The content area comes from subtracting the stable
        // insets of the bars the mode leaves visible exactly ONCE, inside detect().
        // Compose renders `if (manager != null)` while we wait, so the UI boots with
        // the loading overlay and swaps in as soon as the manager is ready.
        window.decorView.post {
            if (!isDestroyed && !isFinishing) {
                initializeCarlinkManager()
            }
        }

        // Request microphone permission (for Siri / phone-call capture)
        requestMicrophonePermission()

        // Register USB detachment receiver for immediate disconnect detection
        registerUsbDetachReceiver()

        // Set up Compose UI
        // CarlinkManager is observed via mutableStateOf — replacement during display mode
        // reinit triggers full recomposition without Activity restart.
        setContent {
            val manager = carlinkManagerState.value
            CarlinkTheme {
                Surface(modifier = Modifier.fillMaxSize()) {
                    if (manager != null) {
                        CarlinkApp(
                            carlinkManager = manager,
                            displayMode = displayMode,
                            onDisplayModeSelected = { onDisplayModeSelected(it) },
                            onSafeAreaApplied =
                                if (customSafeAreaAllowed(manager.displayProfile)) {
                                    { onSafeAreaApplied(it) }
                                } else {
                                    null
                                },
                        )
                    }
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        // Re-assert the display mode — the system may have shown bars while backgrounded.
        applyDisplayMode()
    }

    override fun onStart() {
        super.onStart()
        // Resume video decoding when app returns to foreground
        // On AAOS, Surface may remain valid while app is in background, but
        // BufferQueue can stall. Resume codec and request keyframe for immediate video.
        logInfo("[LIFECYCLE] onStart - resuming video", tag = "MAIN")
        carlinkManager?.resumeVideo()
    }

    override fun onStop() {
        super.onStop()
        // Pause video decoding when app goes to background
        // On AAOS, when another app covers this app (Maps, Phone, etc.), the Surface
        // may remain valid but SurfaceFlinger stops consuming frames. This causes
        // BufferQueue to fill up, stalling the decoder. Flushing prevents this.
        // USB connection and audio continue unaffected.
        logInfo("[LIFECYCLE] onStop - pausing video", tag = "MAIN")
        carlinkManager?.pauseVideo()
    }

    /**
     * Voice keys that reach the foreground activity go to Siri ([VoiceKeys]). Measured on the AAOS 14
     * emulator: `KEYCODE_SEARCH` reaches this handler and activates Siri; `KEYCODE_VOICE_ASSIST` is
     * intercepted by `CarInputService` and `KEYCODE_ASSIST` by the window manager, so on a head unit
     * those arrive only through [com.carlink.voice.CarlinkVoiceInteractionService] once the user has
     * selected this app as the digital assistant. Cheap and harmless where it never fires.
     */
    override fun onKeyDown(
        keyCode: Int,
        event: KeyEvent,
    ): Boolean {
        if (VoiceKeys.triggers(keyCode, event.repeatCount)) {
            val sent = carlinkManager?.requestSiri() ?: false
            logInfo("[KEY] voice key $keyCode -> Siri ${if (sent) "sent" else "dropped"}", tag = "MAIN")
            return true
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // Only re-launch cluster binding for actual USB re-attach events.
        // The "bring back" REORDER_TO_FRONT intent from launchCarAppActivity()
        // also arrives here (singleTop) — must NOT re-trigger the launch cycle.
        if (intent.action == UsbManager.ACTION_USB_DEVICE_ATTACHED) {
            // Auto-connect when adapter re-enumerates (e.g., after reboot or replug)
            val manager = carlinkManager
            if (manager != null && manager.state == CarlinkManager.State.DISCONNECTED) {
                logInfo("[LIFECYCLE] Manager disconnected — auto-starting connection", tag = "MAIN")
                // lifecycleScope (not an unowned CoroutineScope): an unowned launch outlived
                // reinitialize()/onDestroy and could drive a released manager through a full
                // start() against torn-down state. Activity destruction now cancels it.
                lifecycleScope.launch(Dispatchers.IO) {
                    manager.start()
                }
            }
        }
    }

    override fun onDestroy() {
        super.onDestroy()

        // Unregister USB detachment receiver
        unregisterUsbDetachReceiver()

        // Release the CarlinkManager (it detaches its transport callback from the
        // MediaSession but does NOT release it — see CarlinkManager.release KDoc).
        // The MediaSession itself is owned by CarlinkMediaBrowserService; it releases
        // on its own onDestroy. Just drop the local reference here.
        carlinkManager?.release()
        mediaSessionManager = null

        logInfo("MainActivity destroyed", tag = "MAIN")
    }

    private fun initializeLogging() {
        val packageInfo = packageManager.getPackageInfo(packageName, 0)
        val appVersion = "${packageInfo.versionName}+${packageInfo.longVersionCode}"

        // DEBUG builds: full logcat output. RELEASE builds: WARN/ERROR only (enforced in
        // Logger.log) and verbose pipeline tags disabled. The log-to-file feature was removed
        // in this build — `adb logcat` is the only sink.
        val isDebugBuild = BuildConfig.DEBUG
        Logger.setDebugLoggingEnabled(isDebugBuild)

        logInfo("Carlink Native starting - version $appVersion", tag = "MAIN")
        logInfo("[LOGGING] Debug logging: ${if (isDebugBuild) "ENABLED" else "DISABLED (release build)"}", tag = "MAIN")
    }

    private fun initializeCarlinkManager() {
        // Launch-time display detection: the content area under the active display mode (window
        // minus the bars it leaves visible), refresh rate, density, cutouts/waterfall/rounded
        // corners. This — not a stored setting — is what the CT_SUBSCRIBE config declares, what
        // the decoder is sized to, and what the video surface is laid out to (MainScreen pads by
        // the same barInsets), so touch is normalised over the rectangle iOS encodes for.
        val profile = detectProfile()
        activeProfile = profile
        val g = profile.geometry
        val cutout = profile.cutout

        // Hardcoded adapter config (cp-stripped): adapter audio, 48kHz, app mic, 5GHz, 60fps,
        // 1000ms media delay, LHD. AdapterConfig defaults bake the rest. width/height are the
        // declared panel (= the content area, even, inside PanelRule's envelope) so the decoder
        // and the pushed config are one number.
        val config =
            AdapterConfig(
                width = g.width,
                height = g.height,
                fps = 60,
                dpi = g.dpi,
                // Show the CarPlay OEM "Exit" host-UI icon (airplay.conf oemIconVisible=1).
                oemIconVisible = true,
            )

        logInfo(
            "[WINDOW] mode=${appliedDisplayMode.name} physical ${profile.physicalWidthPx}x${profile.physicalHeightPx}, " +
                "window ${profile.windowWidthPx}x${profile.windowHeightPx}, bars ${profile.barInsets}, " +
                "content ${profile.widthPx}x${profile.heightPx} -> video ${g.width}x${g.height}, " +
                "cutout T:${cutout.top} B:${cutout.bottom} L:${cutout.left} R:${cutout.right}",
            tag = "MAIN",
        )
        logInfo("Display config: ${config.width}x${config.height}@${config.fps}fps, ${config.dpi}dpi", tag = "MAIN")

        // Adapter audio mode (hardcoded false) — acquire the app-scope MediaSession singleton.
        applyAudioTransferModeToMediaSession(false)

        carlinkManager =
            CarlinkManager(this, config, mediaSessionManager, profile)
        carlinkManagerState.value = carlinkManager
    }

    /**
     * Re-detect on a configuration change (the manifest keeps screenSize/density/orientation changes
     * in-process; Compose re-lays the dashboard on its own from the window size — see
     * `ui/adaptive/WindowLayout.kt`). A content area that actually moved — the panel, the window
     * (split-screen), the bars around it or the safe area — needs a new CT_SUBSCRIBE: the box only
     * knows the geometry it was pushed. The manager is then rebuilt exactly as Reset Connection does.
     * A live mid-session resize (`CMD_VIEW_AREA`) is NOT used: this app declares a single view area.
     */
    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        val before = activeProfile ?: return
        if (carlinkManager == null || reinitJob?.isActive == true) return
        val now = detectProfile()
        if (now.geometry == before.geometry && now.barInsets == before.barInsets) return
        logInfo(
            "[DISPLAY] content area changed ${before.widthPx}x${before.heightPx} -> ${now.widthPx}x${now.heightPx} " +
                "(window ${now.windowWidthPx}x${now.windowHeightPx}, bars ${now.barInsets}) — rebuilding session",
            tag = "MAIN",
        )
        reinitialize()
    }

    /**
     * The user pressed Apply & Restart on a display mode (App Control > Display Mode): persist it and
     * rebuild the session NOW — the bars the mode leaves visible change the content area, which is a
     * new CT_SUBSCRIBE, a new decoder size and a new surface rect, exactly like a panel change.
     * [reinitialize] applies the mode to the window before it re-detects. A live phone session is
     * rebuilt too: applying on the press is the point of the button (owner, 2026-11-30); the phone
     * reconnects into the new geometry.
     */
    private fun onDisplayModeSelected(mode: DisplayMode) {
        if (mode == displayMode && mode == appliedDisplayMode) return
        logInfo(
            "[DISPLAY] mode ${displayMode.name} -> ${mode.name} — applying now" +
                if (phoneSessionActive()) " (rebuilding the live ${Ocbm.pmName(carlinkManager?.projectionMode ?: Ocbm.PM_NONE)} session)" else "",
            tag = "MAIN",
        )
        displayModeStore.set(mode)
        displayMode = mode
        reinitialize()
    }

    /**
     * The custom safe area is offered only in Fullscreen, on a panel with a cutout, waterfall edges or
     * rounded corners, and when the stream is not scaled. Every other display mode keeps the detected
     * offsets: a visible status bar or dock already decides those edges, and a user offset would
     * fight them. A stored value is kept (not deleted) while the mode is not Fullscreen.
     */
    private fun customSafeAreaAllowed(p: DisplayProfile?): Boolean =
        p != null && appliedDisplayMode == DisplayMode.FULLSCREEN_IMMERSIVE && p.hasNonRectangularEdges && !p.panelClamped

    /** [DisplayProfile.detect] for the applied mode, with the user's safe area applied where it is allowed. */
    private fun detectProfile(): DisplayProfile {
        val p = DisplayProfile.detect(this, appliedDisplayMode.visibleBarTypes)
        if (!customSafeAreaAllowed(p)) return p
        val custom = safeAreaStore.get(p.panelWidth, p.panelHeight) ?: return p
        val withCustom = p.copy(customSafeInsets = custom)
        if (!withCustom.safeAreaIsCustom && custom != p.detectedSafeAreaInsets) {
            logWarn(
                "[DISPLAY] stored safe area $custom is not legal for ${p.panelWidth}x${p.panelHeight} " +
                    "(outside the detected ${p.detectedSafeAreaInsets}, odd, or below the floor) — using the detected one",
                tag = "MAIN",
            )
            return p
        }
        logInfo(
            "[DISPLAY] custom safe area $custom -> ${withCustom.safeArea} (detected ${p.detectedSafeArea})",
            tag = "MAIN",
        )
        return withCustom
    }

    /**
     * The user applied a safe area in the editor (null = Reset to detected): persist it and rebuild the
     * session now, like [onDisplayModeSelected] — a live phone session included.
     */
    private fun onSafeAreaApplied(insets: EdgeInsets?) {
        val p = activeProfile ?: return
        if (insets == null) {
            safeAreaStore.clear()
            logInfo("[DISPLAY] safe area reset to detected ${p.detectedSafeArea}", tag = "MAIN")
        } else {
            safeAreaStore.set(p.panelWidth, p.panelHeight, insets)
            logInfo("[DISPLAY] safe area set to $insets for ${p.panelWidth}x${p.panelHeight}", tag = "MAIN")
        }
        reinitialize()
    }

    /** A phone session owns the box right now (the box's own word, not the app's state machine). */
    private fun phoneSessionActive(): Boolean {
        val m = carlinkManager?.projectionMode ?: return false
        return m == Ocbm.PM_WIRED_CP || m == Ocbm.PM_WIRELESS_CP
    }

    /** The display mode the window and the current manager were BUILT with ([reinitialize] sets it from [displayMode]). */
    private var appliedDisplayMode: DisplayMode = DisplayMode.DEFAULT

    /**
     * Map the new config's `audioTransferMode` onto the app-scope [MediaSessionManager]
     * singleton (owned by [CarlinkMediaBrowserService]).
     *
     * - ADAPTER mode: take a reference to the singleton so [CarlinkManager] can publish
     *   metadata, creating it when the MBS has not done so yet (below).
     * - BLUETOOTH mode: drop our local reference and flip the session to placeholder
     *   via [MediaSessionManager.setInactive]. Crucially we do NOT call `release()` —
     *   destroying the session token here would re-trigger the boot-race-equivalent
     *   stale-card bug if the user toggles back to ADAPTER.
     *
     * Creation from here is the normal path on a cold launch from the launcher: nothing has
     * started [CarlinkMediaBrowserService] yet (CarlinkManager first starts it at its CONNECTING
     * transition, and AAOS binds it on its own schedule), so the singleton does not exist and
     * [MediaSessionManager.getOrCreate] + `initialize()` create it. The MBS's `onCreate` then
     * gets the same instance back. When the MBS ran first (AAOS bound it at boot) the instance
     * already exists and is only referenced.
     *
     * @param audioTransferMode `false` = ADAPTER (audio routed via USB, media session
     *   actively published), `true` = BLUETOOTH (audio via phone BT, session stays
     *   registered but inactive).
     */
    private fun applyAudioTransferModeToMediaSession(audioTransferMode: Boolean) {
        if (!audioTransferMode) {
            if (mediaSessionManager == null) {
                mediaSessionManager = MediaSessionManager.instance()
                    ?: try {
                        // applicationContext and the process-scoped log callback: the singleton
                        // outlives this Activity and must retain nothing Activity-scoped.
                        MediaSessionManager
                            .getOrCreate(applicationContext, MediaSessionManager.processLogCallback)
                            .apply {
                                initialize()
                            }.also {
                                logInfo(
                                    "[MEDIA_SESSION] singleton created by the Activity (browser service not started yet; " +
                                        "its onCreate adopts this instance)",
                                    tag = "MAIN",
                                )
                            }
                    } catch (e: Exception) {
                        logWarn(
                            "[MEDIA_SESSION] bootstrap failed — running without AAOS media integration: ${e.message}",
                            tag = "MAIN",
                        )
                        null
                    }
                if (mediaSessionManager != null) {
                    logInfo("[MEDIA_SESSION] Singleton acquired (ADAPTER mode)", tag = "MAIN")
                }
            }
        } else {
            mediaSessionManager?.let {
                logInfo("[MEDIA_SESSION] Audio mode switched to BLUETOOTH — flipping session inactive", tag = "MAIN")
                it.setInactive()
            }
            mediaSessionManager = null
        }
    }

    /**
     * Rebuild the CarlinkManager in place (a display-mode change and a configuration change that
     * moved the content area; NOT the user's Reset Connection / Reset Device, which are the
     * manager's own clean-slate reset). Tears down the current adapter session,
     * re-asserts the display mode, and reconstructs the manager against fresh WindowMetrics once
     * the system-UI transition settles. End state equals kill+relaunch: new SurfaceView, fresh HWC
     * plane, renegotiated Open().
     *
     * The blocking teardown ([CarlinkManager.releaseOffMain]: CT_STOP, thread joins, USB close) runs
     * off the main thread. Ordering it keeps:
     *  - The replacement manager is constructed only after the old one's release has returned, so the
     *    USB interface is released before anything can claim it again and the old MediaSession
     *    transport callback is detached before the new one attaches.
     *  - The Compose reference is cleared before the release starts, so no UI action reaches the old
     *    manager. Its SurfaceView is disposed while the teardown runs; the old manager's
     *    `onSurfaceDestroyed` and the teardown retire the video epoch under the same monitor, so the
     *    codec is released before the surface callback returns, whichever gets there first.
     *  - A rebuild requested while one is in flight waits for the in-flight release, drops the
     *    superseded rebuild at its settle delay, and builds once.
     */
    fun reinitialize() {
        logInfo("[REINIT] Begin — rebuilding CarlinkManager", tag = "MAIN")

        // 1. Detach the current manager. Clear the Compose reference FIRST — stops surface callbacks
        //    and UI actions into the old manager.
        val oldManager = carlinkManager
        carlinkManagerState.value = null
        carlinkManager = null

        // 2. Re-assert the display mode (a mode change lands here with the new mode already set).
        appliedDisplayMode = displayMode
        applyDisplayMode()

        // 3. Release the old manager off the main thread, let the system-bar/WindowMetrics transition
        //    settle, then rebuild.
        val superseded = reinitJob
        reinitJob =
            lifecycleScope.launch {
                superseded?.cancelAndJoin()
                if (oldManager != null) {
                    val startedAt = SystemClock.elapsedRealtime()
                    oldManager.releaseOffMain()
                    logInfo(
                        "[REINIT] Old CarlinkManager released (${SystemClock.elapsedRealtime() - startedAt} ms, off the main thread)",
                        tag = "MAIN",
                    )
                }
                delay(REINIT_SETTLE_MS)
                if (!isDestroyed && !isFinishing) {
                    logInfo("[REINIT] Rebuilding CarlinkManager with fresh metrics", tag = "MAIN")
                    initializeCarlinkManager()
                    logInfo("[REINIT] Complete", tag = "MAIN")
                }
            }
    }

    private fun requestMicrophonePermission() {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO)
            == PackageManager.PERMISSION_GRANTED
        ) {
            logInfo("Microphone permission already granted", tag = "MAIN")
        } else {
            logInfo("Requesting microphone permission", tag = "MAIN")
            micPermissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
        }
    }

    /**
     * Applies the active [DisplayMode] to the window: hide the bars it hides, show the ones it
     * keeps, draw edge-to-edge into the cutout, and reveal hidden bars transiently on swipe. The
     * window stays edge-to-edge in every mode; a visible bar is kept OUT of the video by the
     * content area the profile derives (`barInsets`), not by letting the decor fit it — that keeps
     * the surface, the pushed config and the touch basis one rectangle.
     */
    private fun applyDisplayMode() {
        val windowInsetsController = WindowCompat.getInsetsController(window, window.decorView)
        val lp = window.attributes
        // Draw edge-to-edge into the cutout (gminfo3.7 has none, so this is a no-op there).
        lp.layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
        window.attributes = lp
        WindowCompat.setDecorFitsSystemWindows(window, false)
        val hidden = appliedDisplayMode.hiddenBarTypes
        val shown = appliedDisplayMode.visibleBarTypes
        if (shown != 0) windowInsetsController.show(shown)
        if (hidden != 0) windowInsetsController.hide(hidden)
        windowInsetsController.systemBarsBehavior =
            WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        logInfo("[DISPLAY] Applied display mode ${appliedDisplayMode.name}", tag = "MAIN")
    }

    /**
     * Registers the USB detachment BroadcastReceiver.
     *
     * This enables immediate detection of physical adapter removal,
     * providing faster recovery than waiting for USB transfer errors.
     */
    private fun registerUsbDetachReceiver() {
        val filter = IntentFilter(UsbManager.ACTION_USB_DEVICE_DETACHED)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(usbDetachReceiver, filter, RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(usbDetachReceiver, filter)
        }
        logInfo("[USB_DETACH] Registered USB detachment receiver", tag = "MAIN")
    }

    /**
     * Unregisters the USB detachment BroadcastReceiver.
     */
    private fun unregisterUsbDetachReceiver() {
        try {
            unregisterReceiver(usbDetachReceiver)
            logInfo("[USB_DETACH] Unregistered USB detachment receiver", tag = "MAIN")
        } catch (e: IllegalArgumentException) {
            // Receiver was not registered or already unregistered
            logWarn("[USB_DETACH] Receiver already unregistered: ${e.message}", tag = "MAIN")
        }
    }
}

/**
 * Root composable — ONE page, carlink_native's model. [MainScreen] (the projection SurfaceView) is
 * ALWAYS composed, because disposing it destroys the Surface under a running MediaCodec; the
 * dashboard ([SettingsScreen]) is drawn over it whenever video is not meant to be on screen — at
 * cold start, while connecting, after a session ends — and removed while the projection covers it.
 * The dashboard lifts on the first rendered frame (MainScreen's `projecting`, not OCBM's
 * metadata-stamped STREAMING).
 *
 * Mid-session, CarPlay's OEM "Exit" icon (`requestUI`) dismisses the projection so the dashboard
 * shows over the still-running session, with a blurred frozen frame of the video under it (the
 * SurfaceView is an HWC overlay and cannot be blurred live). "Return to CarPlay" and Back return to
 * the projection, asking the manager to recover the video (a keyframe, then a decoder rebuild only
 * if frames still do not flow). The dismissal clears itself when the session stops projecting.
 */
@Composable
fun CarlinkApp(
    carlinkManager: CarlinkManager,
    displayMode: DisplayMode = DisplayMode.DEFAULT,
    onDisplayModeSelected: (DisplayMode) -> Unit = {},
    onSafeAreaApplied: ((EdgeInsets?) -> Unit)? = null,
) {
    var connectionState by remember(carlinkManager) { mutableStateOf(CarlinkManager.State.DISCONNECTED) }
    var statusText by remember(carlinkManager) { mutableStateOf("") }
    var projecting by remember(carlinkManager) { mutableStateOf(false) }
    var projectionDismissed by remember(carlinkManager) { mutableStateOf(false) }
    val aaShowingNativeUi by carlinkManager.aaShowingNativeUi.collectAsState()
    // An Android Auto link with no box data (AaLinkWatchdog) must not keep its last frame on screen: the
    // dashboard covers it, with the manager's "Phone not responding..." status line, until data resumes
    // or the session ends. No snapshot backdrop and no Return action in that state (canReturn is unchanged).
    val aaLinkStale by carlinkManager.aaLinkStale.collectAsState()
    val showProjection = projecting && !projectionDismissed && !aaShowingNativeUi && !aaLinkStale
    val canReturn = aaShowingNativeUi || (projecting && projectionDismissed)
    val surfaceState = rememberVideoSurfaceState()
    val sessionBackdrop = rememberSessionBackdrop(carlinkManager, canReturn, surfaceState)

    val returnToProjection = {
        logInfo(
            "[UI_NAV] Returning to projection (state=${carlinkManager.state}, frames=${carlinkManager.videoFramesRendered()})",
            tag = "UI",
        )
        projectionDismissed = false
        // Same return path as carlink_native (flush + one keyframe request); see recoverVideoFromOverlay.
        carlinkManager.recoverVideoFromOverlay()
    }

    // Session stopped projecting (ended, reset, rebuilt): clear the dismissal so the next session's
    // video shows on its own.
    LaunchedEffect(projecting) {
        if (!projecting && projectionDismissed) projectionDismissed = false
    }

    // Log both the visible screen and whether the decoder still has a rendered frame.
    LaunchedEffect(showProjection, projecting) {
        logInfo("[UI_NAV] Active screen: ${if (showProjection) "Projection" else "Dashboard"} (projecting=$projecting)", tag = "UI")
    }

    // Back over a hidden live session returns to it; otherwise Back keeps its default (leave the app).
    BackHandler(enabled = canReturn) { returnToProjection() }

    Box(modifier = Modifier.fillMaxSize()) {
        MainScreen(
            carlinkManager = carlinkManager,
            onHostUiRequested = {
                // Only meaningful while the projection covers the dashboard; never latches otherwise.
                if (showProjection) {
                    logInfo("[UI_NAV] Host UI requested — revealing dashboard over the live session", tag = "UI")
                    projectionDismissed = true
                }
            },
            onStateChanged = { connectionState = it },
            onStatusTextChanged = { statusText = it },
            onProjectingChanged = { projecting = it },
            surfaceState = surfaceState,
        )
        if (!showProjection) {
            SettingsScreen(
                carlinkManager = carlinkManager,
                connectionState = connectionState,
                statusText = statusText,
                displayMode = displayMode,
                actions =
                    SettingsActions(
                        onReturnToProjection = if (canReturn) returnToProjection else null,
                        onDisplayModeSelected = onDisplayModeSelected,
                        onSafeAreaApplied = onSafeAreaApplied,
                    ),
                sessionBackdrop = sessionBackdrop,
            )
        }
    }
}

/**
 * The blurred-backdrop source for the dashboard over a live session: a snapshot of the projection surface
 * taken when [canReturn] turns true, dropped when it turns false. AA stops its video channel after Exit, so
 * the snapshot is kept for the entire dashboard visit.
 */
@Composable
private fun rememberSessionBackdrop(
    carlinkManager: CarlinkManager,
    canReturn: Boolean,
    surfaceState: VideoSurfaceState,
): ImageBitmap? {
    var sessionBackdrop by remember(carlinkManager) { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(carlinkManager, canReturn) {
        sessionBackdrop =
            if (canReturn) {
                val crop =
                    carlinkManager.aaVideoMode.value?.let { mode ->
                        val x = (mode.resolution.w - mode.visibleWidth) / 2
                        val y = (mode.resolution.h - mode.visibleHeight) / 2
                        Rect(x, y, x + mode.visibleWidth, y + mode.visibleHeight)
                    }
                captureSurfaceBitmap(surfaceState, crop)
            } else {
                null
            }
    }
    return sessionBackdrop
}

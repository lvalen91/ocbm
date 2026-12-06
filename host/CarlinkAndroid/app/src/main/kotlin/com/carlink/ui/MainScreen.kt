package com.carlink.ui

import android.view.MotionEvent
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import com.carlink.BuildConfig
import com.carlink.CarlinkManager
import com.carlink.aa.AaCapability
import com.carlink.logging.logDebug
import com.carlink.logging.logInfo
import com.carlink.protocol.MessageSerializer
import com.carlink.protocol.MultiTouchAction
import com.carlink.protocol.PhoneType
import com.carlink.ui.adaptive.asWindowInsets
import com.carlink.ui.components.VideoSurface
import com.carlink.ui.components.VideoSurfaceState
import com.carlink.ui.components.rememberVideoSurfaceState
import com.carlink.util.EdgeInsets
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first

/** Poll period for the first-frame watch while DEVICE_CONNECTED. */
private const val FIRST_FRAME_POLL_MS = 100L

/**
 * Session-scoped UI state, one instance per [CarlinkManager] (a Reset Device rebuild replaces the
 * manager and therefore this too, so stale callbacks / touch state from the old manager can never
 * leak into the new session).
 */
@Stable
private class SessionUiState {
    var connectionState by mutableStateOf(CarlinkManager.State.DISCONNECTED)
    var statusText by mutableStateOf("Connect Adapter")

    /** Container (content-area) dimensions, used for the adapter OPEN / declared-panel resolution. */
    var containerSize by mutableStateOf(IntSize.Zero)

    /** Set once initialize() has run with a real surface + size; gates the one-shot start effect. */
    var initializedForStart by mutableStateOf(false)

    /** True once the decoder has put a frame on the Surface in DEVICE_CONNECTED (polled; see [SessionEffects]). */
    var videoOnScreen by mutableStateOf(false)

    /** The wireless pairing code awaiting Pair / Cancel (CT_PAIRING_CODE), or null. */
    var pairingCode by mutableStateOf<String?>(null)

    /**
     * carlink_native hid its loading overlay (and forwarded touch) from the FIRST VIDEO FRAME, which
     * was its STREAMING edge. OCBM stamps STREAMING on the first media metadata instead, so the same
     * behaviour needs the frame counter as well: projecting = STREAMING, or DEVICE_CONNECTED with
     * video already on screen.
     */
    val projecting: Boolean
        get() = connectionState == CarlinkManager.State.STREAMING || (connectionState == CarlinkManager.State.DEVICE_CONNECTED && videoOnScreen)

    // Plain fields, not snapshot state: only the touch handler reads/mutates them on the UI thread.
    var lastTouchTime = 0L
    val activeTouches = mutableMapOf<Int, TouchPoint>()
}

/**
 * Projection layer: the CarPlay video (SurfaceView / HWC overlay) with touch forwarding, the
 * manager bound to its Surface, and the wireless pairing prompt. It has NO idle presentation of its
 * own: the app is one page (carlink_native's model), and the dashboard ([SettingsScreen]) is drawn
 * over this layer whenever it is not [projecting][SessionUiState.projecting] — see `CarlinkApp`.
 * MainScreen stays composed for the whole life of its manager regardless of visibility: disposing
 * it destroys the Surface under a running MediaCodec.
 *
 * Reported up: the manager state ([onStateChanged]), its status line ([onStatusTextChanged]),
 * whether video is on screen ([onProjectingChanged] — STREAMING, or DEVICE_CONNECTED with a frame
 * already rendered), and CarPlay's OEM "Exit" icon (`requestUI`, [onHostUiRequested]).
 *
 * The video surface is laid out to the DECLARED PANEL the session was built for
 * ([CarlinkManager.displayProfile]`.surfaceInsets` off the edge-to-edge window: the visible bars
 * plus the parity pixel): the same rectangle that went out in CT_SUBSCRIBE and that the decoder is
 * sized to, so touch — normalised over the surface — lands where iOS drew.
 */
@Suppress("LongParameterList")
@Composable
fun MainScreen(
    carlinkManager: CarlinkManager,
    onHostUiRequested: () -> Unit,
    onStateChanged: (CarlinkManager.State) -> Unit = {},
    onStatusTextChanged: (String) -> Unit = {},
    onProjectingChanged: (Boolean) -> Unit = {},
    // Hoistable so CarlinkApp can PixelCopy the live surface for the dashboard backdrop
    // (components/SurfaceSnapshot.kt). Defaults to a local holder.
    surfaceState: VideoSurfaceState = rememberVideoSurfaceState(),
) {
    val ui = remember(carlinkManager) { SessionUiState() }
    SessionEffects(carlinkManager, ui, surfaceState, onHostUiRequested, onStateChanged)
    // The dashboard header shows the status line; the dashboard lifts on the first rendered frame.
    val statusSink by rememberUpdatedState(onStatusTextChanged)
    val projectingSink by rememberUpdatedState(onProjectingChanged)
    LaunchedEffect(ui.statusText) { statusSink(ui.statusText) }
    LaunchedEffect(ui.projecting) { projectingSink(ui.projecting) }

    // The surface rect comes from the SAME profile the config was built from — the bars the
    // session's display mode keeps visible plus the parity pixel — not from the live Compose
    // insets, which flip with transient bar reveals and would move the surface out from under
    // the pushed geometry. (The safe area — cutout / waterfall / corners — pads the dashboard.)
    val profile = carlinkManager.displayProfile
    val surfaceInsets = profile?.surfaceInsets ?: EdgeInsets.NONE

    Box(modifier = Modifier.fillMaxSize().background(Color.Black)) {
        ProjectionSurface(
            carlinkManager,
            ui,
            surfaceState,
            Modifier.fillMaxSize().windowInsetsPadding(surfaceInsets.asWindowInsets()).clipToBounds(),
        )
    }

    // The box published an SSP Numeric-Comparison code: the user must confirm on BOTH ends.
    ui.pairingCode?.let { code ->
        PairingCodeDialog(
            code = code,
            onAnswer = { accept ->
                logInfo("[UI_ACTION] Pairing ${if (accept) "PAIR" else "CANCEL"} for code $code", tag = "UI")
                carlinkManager.answerPairing(accept)
            },
        )
    }
}

/**
 * Wireless pairing prompt. The code is matched against the one on the iPhone; Pair sends
 * `CT_PAIR_CONFIRM 1`, Cancel `CT_PAIR_CONFIRM 0`. Not dismissable by scrim/back: an unanswered
 * prompt is cancelled by the box itself after ~55 s, and a stray tap must not be read as either.
 */
@Composable
private fun PairingCodeDialog(
    code: String,
    onAnswer: (Boolean) -> Unit,
) {
    val colorScheme = MaterialTheme.colorScheme
    AlertDialog(
        onDismissRequest = {},
        title = { Text("Pair with iPhone?") },
        text = {
            Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.fillMaxWidth()) {
                Text("Confirm that this code matches the one shown on the iPhone.")
                Spacer(modifier = Modifier.height(16.dp))
                Text(
                    text = code.chunked((code.length + 1) / 2).joinToString(" "),
                    style = MaterialTheme.typography.displayMedium,
                    color = colorScheme.primary,
                )
            }
        },
        confirmButton = { TextButton(onClick = { onAnswer(true) }) { Text("Pair") } },
        dismissButton = { TextButton(onClick = { onAnswer(false) }) { Text("Cancel", color = colorScheme.error) } },
    )
}

/** The effects that bind the manager to the surface: init, one-shot start, night mode, state fan-out. */
@Composable
private fun SessionEffects(
    carlinkManager: CarlinkManager,
    ui: SessionUiState,
    surfaceState: VideoSurfaceState,
    onHostUiRequested: () -> Unit,
    onStateChanged: (CarlinkManager.State) -> Unit,
) {
    // The callback object below is registered once per surface/size; read the latest lambdas
    // through rememberUpdatedState so a recomposed caller never leaves a stale capture inside it.
    val hostUi by rememberUpdatedState(onHostUiRequested)
    val stateSink by rememberUpdatedState(onStateChanged)

    LaunchedEffect(ui.connectionState) {
        logInfo("[UI_STATE] MainScreen connection state: ${ui.connectionState}", tag = "UI")
        stateSink(ui.connectionState)
        // Streaming gate drops UP/CANCEL while paused — clear stale pointers when the session
        // leaves STREAMING so they can't resurface as phantom MOVE pointers on resume.
        if (ui.connectionState != CarlinkManager.State.STREAMING) ui.activeTouches.clear()
    }

    // First-frame watch: while DEVICE_CONNECTED (video may already be decoding, STREAMING not yet
    // stamped) poll the frame counter so the overlay lifts on the first rendered frame, as the
    // carlink_native STREAMING edge did. Cancelled by the state change that keys it.
    // It FOLLOWS the counter rather than latching once: the manager swaps in a fresh epoch (0 frames) when
    // the phone session ends without a state change (wireless iPhone gone, video stalled), and that has to
    // bring the dashboard back instead of leaving the last frame on screen with touch live (2026-11-30).
    LaunchedEffect(ui.connectionState) {
        ui.videoOnScreen = false
        if (ui.connectionState != CarlinkManager.State.DEVICE_CONNECTED) return@LaunchedEffect
        while (true) {
            val onScreen = carlinkManager.videoFramesRendered() > 0L
            if (onScreen != ui.videoOnScreen) {
                ui.videoOnScreen = onScreen
                logInfo(
                    if (onScreen) {
                        "[UI_STATE] First video frame on screen in DEVICE_CONNECTED — lifting loading overlay"
                    } else {
                        "[UI_STATE] Video epoch reset (phone session ended) — dashboard back"
                    },
                    tag = "UI",
                )
            }
            delay(FIRST_FRAME_POLL_MS)
        }
    }

    // Forward the AAOS day/night state to CarPlay: on reaching STREAMING and on every mid-session
    // theme flip (MainActivity handles the uiMode config change without recreating).
    val darkTheme = isSystemInDarkTheme()
    LaunchedEffect(darkTheme, ui.projecting) {
        if (ui.projecting) carlinkManager.setNightMode(darkTheme)
    }

    // Surface init for the adapter — uses container (content-area) dimensions. Idempotent across
    // Surface recreations; start() runs once per manager (the decoupled effect below).
    LaunchedEffect(surfaceState.surface, ui.containerSize) {
        val surface = surfaceState.surface ?: return@LaunchedEffect
        val size = ui.containerSize
        if (size.width <= 0 || size.height <= 0) return@LaunchedEffect
        val adapterWidth = size.width and 1.inv()
        val adapterHeight = size.height and 1.inv()
        logInfo(
            "[CARLINK_RESOLUTION] Container size: ${adapterWidth}x$adapterHeight (surface: ${surfaceState.width}x${surfaceState.height})",
            tag = "UI",
        )
        carlinkManager.initialize(
            surface = surface,
            surfaceWidth = adapterWidth,
            surfaceHeight = adapterHeight,
            callback =
                object : CarlinkManager.Callback {
                    override fun onStateChanged(state: CarlinkManager.State) {
                        ui.connectionState = state
                    }

                    override fun onStatusTextChanged(text: String) {
                        ui.statusText = text
                    }

                    override fun onHostUIPressed() {
                        // OEM "Exit" icon pressed in CarPlay → reveal the dashboard over the live video.
                        logInfo("[UI_NAV] Host UI requested — revealing dashboard", tag = "UI")
                        hostUi()
                    }

                    override fun onPhoneTypeChanged(phoneType: PhoneType) {
                        logInfo("[UI_SURFACE] Phone type changed: $phoneType", tag = "UI")
                    }

                    override fun onPairingCodeChanged(code: String?) {
                        ui.pairingCode = code
                    }
                },
        )
        ui.initializedForStart = true
    }

    // One-shot start per manager, DECOUPLED from the surface/size effect above: a surface swap or
    // late layout pass mid-connect must not cancel start(), and surface/size churn can't cancel
    // this effect because it is keyed only on the manager.
    LaunchedEffect(carlinkManager) {
        snapshotFlow { ui.initializedForStart }.first { it }
        carlinkManager.start()
    }
}

/** The phone encodes the full tier with centered black margins. Size the layer so its
 * declared visible rectangle fills the clipped panel. Touch uses the same centered origin.
 */
private fun projectionSize(
    mode: AaCapability.VideoMode?,
    width: Dp,
    height: Dp,
): Modifier =
    if (mode == null) {
        Modifier.fillMaxSize()
    } else {
        Modifier.requiredSize(
            width * (mode.resolution.w.toFloat() / mode.visibleWidth),
            height * (mode.resolution.h.toFloat() / mode.visibleHeight),
        )
    }

/** The SurfaceView, keyed on the manager so a rebuild inflates a fresh one (and a fresh HWC plane). */
@Composable
private fun ProjectionSurface(
    carlinkManager: CarlinkManager,
    ui: SessionUiState,
    surfaceState: VideoSurfaceState,
    modifier: Modifier = Modifier,
) {
    val density = LocalDensity.current
    val aaVideo by carlinkManager.aaVideoMode.collectAsState()
    BoxWithConstraints(modifier = modifier.clipToBounds(), contentAlignment = Alignment.Center) {
        // Track the content area for the adapter OPEN resolution.
        val containerPx = with(density) { IntSize(maxWidth.roundToPx(), maxHeight.roundToPx()) }
        LaunchedEffect(containerPx) {
            if (containerPx.width > 0 && containerPx.height > 0) ui.containerSize = containerPx
        }
        key(carlinkManager) {
            VideoSurface(
                modifier = projectionSize(aaVideo, maxWidth, maxHeight),
                onSurfaceAvailable = { surface, width, height ->
                    logInfo("[UI_SURFACE] Surface available: ${width}x$height", tag = "UI")
                    surfaceState.onSurfaceAvailable(surface, width, height)
                },
                onSurfaceDestroyed = {
                    logInfo("[UI_SURFACE] Surface destroyed", tag = "UI")
                    surfaceState.onSurfaceDestroyed()
                    carlinkManager.onSurfaceDestroyed()
                },
                onSurfaceSizeChanged = { width, height ->
                    logInfo("[UI_SURFACE] Surface size changed: ${width}x$height", tag = "UI")
                    surfaceState.onSurfaceSizeChanged(width, height)
                },
                onTouchEvent = { event ->
                    // Read state through the holder — this lambda is captured once in the
                    // AndroidView factory; a pre-computed val would snapshot DISCONNECTED forever.
                    if (ui.projecting) {
                        if (BuildConfig.DEBUG) {
                            val now = System.currentTimeMillis()
                            if (now - ui.lastTouchTime > 1000) {
                                logDebug(
                                    "[UI_TOUCH] touch: action=${event.actionMasked}, pointers=${event.pointerCount}" +
                                        ", surface=${surfaceState.width}x${surfaceState.height}" +
                                        ", container=${ui.containerSize.width}x${ui.containerSize.height}",
                                    tag = "UI",
                                )
                                ui.lastTouchTime = now
                            }
                        }
                        handleTouchEvent(
                            event,
                            ui.activeTouches,
                            carlinkManager,
                            surfaceState.width,
                            surfaceState.height,
                            ui.containerSize.width,
                            ui.containerSize.height,
                        )
                    }
                    true
                },
            )
        }
    }
}

// ==================== Touch forwarding ====================

/** In-memory per-pointer touch record (normalized 0..1 coords + last action) for deduping MOVE spam. */
private data class TouchPoint(
    val x: Float,
    val y: Float,
    val action: MultiTouchAction,
)

/**
 * Handle touch on the SurfaceView. CarPlay multitouch (type 0x17): normalize to 0..1 of the
 * SurfaceView. A deadband suppresses sub-pixel MOVE spam.
 */
private fun handleTouchEvent(
    event: MotionEvent,
    activeTouches: MutableMap<Int, TouchPoint>,
    carlinkManager: CarlinkManager,
    surfaceWidth: Int,
    surfaceHeight: Int,
    containerWidth: Int,
    containerHeight: Int,
) {
    if (surfaceWidth == 0 || surfaceHeight == 0 || containerWidth == 0 || containerHeight == 0) return

    // ACTION_CANCEL terminates ALL pointers of the gesture, not just actionIndex (which is
    // always 0 for CANCEL). Marking only one pointer UP left the rest in the map forever —
    // re-sent as phantom held fingers in every later frame until Reset Connection.
    if (event.actionMasked == MotionEvent.ACTION_CANCEL) {
        if (activeTouches.isEmpty()) return
        val touchList =
            activeTouches.entries.map { entry ->
                MessageSerializer.TouchPoint(
                    x = entry.value.x,
                    y = entry.value.y,
                    action = MultiTouchAction.UP,
                    id = entry.key,
                )
            }
        activeTouches.clear()
        carlinkManager.sendMultiTouch(touchList)
        return
    }

    val pointerIndex = event.actionIndex
    val pointerId = event.getPointerId(pointerIndex)

    val action =
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> MultiTouchAction.DOWN
            MotionEvent.ACTION_MOVE -> MultiTouchAction.MOVE
            MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP -> MultiTouchAction.UP
            else -> return
        }

    // Clamp: MotionEvent coords legitimately go outside the view during drags that exit
    // the surface; out-of-range values (-0.01, 1.03) must not reach the wire.
    // MotionEvent coordinates are local to the full SurfaceView. AA input starts at
    // the top-left of the clipped viewport, in the same visible rectangle we declared.
    val cropped = carlinkManager.aaVideoMode.value != null
    val visibleW = if (cropped) containerWidth else surfaceWidth
    val visibleH = if (cropped) containerHeight else surfaceHeight

    fun xAt(i: Int) = ((event.getX(i) - (surfaceWidth - visibleW) / 2f) / visibleW).coerceIn(0f, 1f)

    fun yAt(i: Int) = ((event.getY(i) - (surfaceHeight - visibleH) / 2f) / visibleH).coerceIn(0f, 1f)
    val x = xAt(pointerIndex)
    val y = yAt(pointerIndex)

    var changed = false
    when (action) {
        MultiTouchAction.DOWN -> {
            activeTouches[pointerId] = TouchPoint(x, y, action)
            changed = true
        }

        MultiTouchAction.MOVE -> {
            for (i in 0 until event.pointerCount) {
                val id = event.getPointerId(i)
                val px = xAt(i)
                val py = yAt(i)
                activeTouches[id]?.let { existing ->
                    // Deadband ≈ 0.3% of the normalized surface — suppresses sub-pixel MOVE spam.
                    val dx = kotlin.math.abs(existing.x - px) * 1000
                    val dy = kotlin.math.abs(existing.y - py) * 1000
                    if (dx > 3 || dy > 3) {
                        activeTouches[id] = TouchPoint(px, py, MultiTouchAction.MOVE)
                        changed = true
                    }
                }
            }
        }

        MultiTouchAction.UP -> {
            // Only announce UP for pointers we actually announced DOWN for — a pointer
            // whose DOWN was swallowed (zero-size guard, mid-gesture stream start) would
            // otherwise emit a spurious lone UP for an id the peer never saw.
            if (activeTouches.containsKey(pointerId)) {
                activeTouches[pointerId] = TouchPoint(x, y, action)
                changed = true
            }
        }

        else -> {}
    }

    // Send only when something actually changed. Before, a MOVE where no pointer beat the
    // deadband still re-sent identical coordinates at input rate (the deadband saved
    // nothing on the USB path), and a MOVE with an empty map (DOWN swallowed by the
    // zero-size guard) emitted an empty 0x17 frame.
    if (!changed || activeTouches.isEmpty()) return

    val touchList =
        activeTouches.entries.map { entry ->
            MessageSerializer.TouchPoint(
                x = entry.value.x,
                y = entry.value.y,
                action = entry.value.action,
                id = entry.key,
            )
        }

    carlinkManager.sendMultiTouch(touchList)
    activeTouches.entries.removeIf { it.value.action == MultiTouchAction.UP }
    // DOWN is an edge event: demote to MOVE after its first send so a stationary finger
    // in a multi-touch gesture is not re-announced as a fresh DOWN dozens of times/sec.
    for (entry in activeTouches.entries) {
        if (entry.value.action == MultiTouchAction.DOWN) {
            entry.setValue(entry.value.copy(action = MultiTouchAction.MOVE))
        }
    }
}

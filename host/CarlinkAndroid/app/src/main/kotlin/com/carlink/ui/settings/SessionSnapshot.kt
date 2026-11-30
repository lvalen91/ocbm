package com.carlink.ui.settings

import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import com.carlink.CarlinkManager
import com.carlink.protocol.PhoneType
import kotlinx.coroutines.delay

/**
 * Point-in-time view of the connection-related [CarlinkManager] fields the Settings dashboard
 * renders from. Immutable so one `State<SessionSnapshot>` write per poll tick recomposes only
 * what actually changed.
 */
@Immutable
data class SessionSnapshot(
    val state: CarlinkManager.State,
    val phoneType: PhoneType?,
    /** Adapter-reported transport: 1 = wireless, 0 = USB, -1 = not reported (treated as USB). */
    val wifi: Int,
    val connectedBtMac: String?,
    /** The decoder has put at least one frame on the Surface this session. */
    val videoOnScreen: Boolean,
) {
    val isAdapterConnected: Boolean
        get() = state != CarlinkManager.State.DISCONNECTED

    /**
     * wifi=0 means explicit USB; wifi=-1 (null) with an active phoneType means the adapter didn't
     * send the wifi field — treat as USB since wireless always sends wifi=1 explicitly.
     */
    val isUsbPhoneConnected: Boolean
        get() = phoneType != null && wifi != 1

    /** The wireless device currently projecting, if any (btMac). */
    val activeWirelessMac: String?
        get() =
            connectedBtMac?.takeIf {
                wifi == 1 && (state == CarlinkManager.State.STREAMING || state == CarlinkManager.State.DEVICE_CONNECTED)
            }

    /**
     * Live video is behind the Settings overlay: STREAMING, or DEVICE_CONNECTED with frames already
     * on screen (OCBM stamps STREAMING on the first media metadata, not the first frame — the same
     * rule MainScreen lifts its loading overlay on).
     */
    val isProjecting: Boolean
        get() = state == CarlinkManager.State.STREAMING || (state == CarlinkManager.State.DEVICE_CONNECTED && videoOnScreen)

    companion object {
        fun read(manager: CarlinkManager): SessionSnapshot =
            SessionSnapshot(
                state = manager.state,
                phoneType = manager.currentPhoneType,
                wifi = manager.currentWifi ?: -1,
                connectedBtMac = manager.connectedBtMac,
                videoOnScreen = manager.videoFramesRendered() > 0L,
            )
    }
}

/**
 * Poll [CarlinkManager] connection state at [intervalMs] while in composition.
 *
 * CarlinkManager.callback is single-slot and already consumed by MainScreen, and DeviceListener
 * only fires on device-list changes — neither surfaces state/phoneType/wifi/btMac transitions to
 * secondary observers. A 1 Hz poll is the pragmatic workaround; one poller serves the whole
 * dashboard (device list and the control popups' enabled-gating).
 */
@Composable
fun rememberSessionSnapshot(
    manager: CarlinkManager,
    intervalMs: Long = 1_000L,
): State<SessionSnapshot> {
    val snapshot = remember(manager) { mutableStateOf(SessionSnapshot.read(manager)) }
    LaunchedEffect(manager) {
        while (true) {
            val next = SessionSnapshot.read(manager)
            if (next != snapshot.value) snapshot.value = next
            delay(intervalMs)
        }
    }
    return snapshot
}

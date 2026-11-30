package com.carlink.ui.settings

import android.app.Activity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import com.carlink.CarlinkManager
import com.carlink.logging.logInfo
import com.carlink.logging.logWarn
import com.carlink.util.EdgeInsets
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

/**
 * Which modal (if any) the Settings dashboard is showing. EXACTLY ONE is ever in composition, so
 * moving from one value to another closes the first window before opening the second — sequenced,
 * not stacked (carlink_native's rule: never more than one scrim, and back always means "one step
 * up"). Dismissing (Cancel / scrim / back) steps to [parent], the popup you came from; committing
 * an action returns to the dashboard because the task is done.
 */
enum class DashboardModal {
    NONE,
    ADAPTER_ACTIONS,
    APP_CONTROL_ACTIONS,
    RESTART_WIRELESS_CONFIRM,
    REBOOT_CONFIRM,
    DISCONNECT_ADAPTER_CONFIRM,
    DISPLAY_MODE,
    RESET_CONNECTION_CONFIRM,
    CLOSE_APP_CONFIRM,
    SAFE_AREA,
    ;

    /** Where a dismiss (Cancel / scrim tap / back) lands. */
    val parent: DashboardModal
        get() =
            when (this) {
                NONE, ADAPTER_ACTIONS, APP_CONTROL_ACTIONS, RESET_CONNECTION_CONFIRM -> NONE
                RESTART_WIRELESS_CONFIRM, REBOOT_CONFIRM, DISCONNECT_ADAPTER_CONFIRM -> ADAPTER_ACTIONS
                DISPLAY_MODE, CLOSE_APP_CONFIRM, SAFE_AREA -> APP_CONTROL_ACTIONS
            }
}

/**
 * The dashboard's modal state and the manager calls its controls make. One per [CarlinkManager]
 * (a session rebuild replaces both). The coroutine scope is the Settings screen's, so leaving a
 * popup mid-reset does not cancel the reset the way a dialog-local scope would.
 */
@Stable
internal class DashboardController(
    val carlinkManager: CarlinkManager,
    private val scope: CoroutineScope,
) {
    var modal by mutableStateOf(DashboardModal.NONE)
    var isRestarting by mutableStateOf(carlinkManager.resetInFlight)
        private set
    var closing by mutableStateOf(false)
        private set

    fun dismiss() {
        modal = modal.parent
    }

    fun disconnectPhone() {
        logWarn("[UI_ACTION] Disconnect Phone button clicked", tag = "UI")
        modal = DashboardModal.NONE
        carlinkManager.disconnectPhone()
    }

    fun restartWireless() {
        logWarn("[UI_ACTION] Restart Wireless confirmed", tag = "UI")
        modal = DashboardModal.NONE
        carlinkManager.restartWireless()
    }

    fun rebootAdapter() {
        logWarn("[UI_ACTION] Reboot Adapter confirmed", tag = "UI")
        modal = DashboardModal.NONE
        scope.launch(Dispatchers.IO) { carlinkManager.rebootAdapter() }
    }

    fun disconnectAdapter() {
        logWarn("[UI_ACTION] Disconnect Adapter confirmed", tag = "UI")
        modal = DashboardModal.NONE
        scope.launch { carlinkManager.disconnect() }
    }

    fun resetDecoder() {
        logWarn("[UI_ACTION] Reset Decoder button clicked", tag = "UI")
        modal = DashboardModal.NONE
        carlinkManager.resetVideoDecoder()
    }

    fun resetConnection() {
        logWarn("[UI_ACTION] Reset Connection confirmed", tag = "UI")
        modal = DashboardModal.NONE
        isRestarting = true
        scope.launch {
            try {
                carlinkManager.cleanSlateReset()
            } finally {
                isRestarting = false
            }
        }
    }

    /**
     * Tear the session down (a suspend call, off the main thread under the lifecycle mutex) and
     * finish the Activity only once it has returned, so onDestroy's own synchronous `release()`
     * never overlaps a teardown still in flight.
     */
    fun closeApp(activity: Activity?) {
        logWarn("[UI_ACTION] Close App confirmed", tag = "UI")
        closing = true
        scope.launch {
            try {
                carlinkManager.disconnect()
            } finally {
                activity?.finishAffinity()
            }
        }
    }
}

@Composable
internal fun rememberDashboardController(carlinkManager: CarlinkManager): DashboardController {
    val scope = rememberCoroutineScope()
    val controller = remember(carlinkManager, scope) { DashboardController(carlinkManager, scope) }
    LaunchedEffect(controller.modal) { logInfo("[UI_STATE] Settings modal: ${controller.modal}", tag = "UI") }
    return controller
}

/** Renders whichever [DashboardModal] is current. [connected] gates the session-bound controls. */
@Composable
internal fun DashboardModals(
    controller: DashboardController,
    connected: Boolean,
    displayMode: DisplayMode,
    onDisplayModeSelected: (DisplayMode) -> Unit,
    onSafeAreaApplied: ((EdgeInsets?) -> Unit)? = null,
) {
    val activity = LocalContext.current as? Activity
    val open: (DashboardModal) -> Unit = { controller.modal = it }
    val dismiss: () -> Unit = { controller.dismiss() }
    when (controller.modal) {
        DashboardModal.NONE -> Unit

        DashboardModal.ADAPTER_ACTIONS ->
            AdapterActionsDialog(
                carlinkManager = controller.carlinkManager,
                connected = connected,
                onDisconnectPhone = controller::disconnectPhone,
                onConfirm = open,
                onDismiss = dismiss,
            )

        DashboardModal.APP_CONTROL_ACTIONS ->
            AppControlActionsDialog(
                displayMode = displayMode,
                safeAreaAvailable = safeAreaAvailable(controller, onSafeAreaApplied),
                controller = controller,
                onDismiss = dismiss,
            )

        DashboardModal.RESTART_WIRELESS_CONFIRM ->
            ConfirmDialog(RESTART_WIRELESS_CONFIRM, onConfirm = controller::restartWireless, onDismiss = dismiss)

        DashboardModal.REBOOT_CONFIRM ->
            ConfirmDialog(REBOOT_CONFIRM, onConfirm = controller::rebootAdapter, onDismiss = dismiss)

        DashboardModal.DISCONNECT_ADAPTER_CONFIRM ->
            ConfirmDialog(DISCONNECT_ADAPTER_CONFIRM, onConfirm = controller::disconnectAdapter, onDismiss = dismiss)

        DashboardModal.DISPLAY_MODE ->
            DisplayModeDialog(
                currentMode = displayMode,
                onDismiss = dismiss,
                onApply = { mode ->
                    logInfo("[DISPLAY] User applied display mode: ${mode.name}", tag = "UI")
                    controller.modal = DashboardModal.NONE
                    onDisplayModeSelected(mode)
                },
            )

        DashboardModal.RESET_CONNECTION_CONFIRM -> ResetConnectionDialog(onConfirm = controller::resetConnection, onDismiss = dismiss)

        DashboardModal.SAFE_AREA -> SafeAreaModals(controller, onSafeAreaApplied)

        DashboardModal.CLOSE_APP_CONFIRM ->
            CloseAppDialog(closing = controller.closing, onConfirm = { controller.closeApp(activity) }, onDismiss = dismiss)
    }
}

/** The editor button exists only when MainActivity offers the editor and a profile was detected. */
private fun safeAreaAvailable(
    controller: DashboardController,
    onSafeAreaApplied: ((EdgeInsets?) -> Unit)?,
): Boolean = onSafeAreaApplied != null && controller.carlinkManager.displayProfile != null

/** [DashboardModal.SAFE_AREA]: the editor. */
@Composable
private fun SafeAreaModals(
    controller: DashboardController,
    onSafeAreaApplied: ((EdgeInsets?) -> Unit)?,
) {
    val dismiss: () -> Unit = { controller.dismiss() }
    val profile = controller.carlinkManager.displayProfile
    if (profile == null || onSafeAreaApplied == null) {
        LaunchedEffect(Unit) { controller.modal = DashboardModal.NONE }
        return
    }
    SafeAreaEditor(
        profile = profile,
        onApply = { insets ->
            logInfo("[DISPLAY] User applied safe area: ${insets ?: "detected"}", tag = "UI")
            controller.modal = DashboardModal.NONE
            onSafeAreaApplied(insets)
        },
        onDismiss = dismiss,
    )
}

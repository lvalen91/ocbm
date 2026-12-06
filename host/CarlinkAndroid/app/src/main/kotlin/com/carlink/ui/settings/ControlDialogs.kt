package com.carlink.ui.settings

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Crop
import androidx.compose.material.icons.filled.DisplaySettings
import androidx.compose.material.icons.filled.PhoneDisabled
import androidx.compose.material.icons.filled.PowerOff
import androidx.compose.material.icons.filled.RestartAlt
import androidx.compose.material.icons.filled.SettingsInputComponent
import androidx.compose.material.icons.filled.Usb
import androidx.compose.material.icons.filled.VideoSettings
import androidx.compose.material.icons.filled.Wifi
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import com.carlink.CarlinkManager
import com.carlink.ui.components.BoxStatusLine
import com.carlink.ui.components.ButtonSeverity
import com.carlink.ui.components.ControlAction
import com.carlink.ui.components.ControlButton
import com.carlink.ui.theme.AutomotiveDimens

internal val DISCONNECT_PHONE = ControlAction("Disconnect Phone", Icons.Default.PhoneDisabled, ButtonSeverity.WARNING)
internal val RESTART_WIRELESS = ControlAction("Restart Wireless", Icons.Default.Wifi, ButtonSeverity.WARNING)
internal val REBOOT_ADAPTER = ControlAction("Reboot Adapter", Icons.Default.RestartAlt, ButtonSeverity.WARNING)
internal val DISCONNECT_ADAPTER = ControlAction("Disconnect Adapter", Icons.Default.PowerOff, ButtonSeverity.DESTRUCTIVE)
internal val RESET_DECODER = ControlAction("Reset Decoder", Icons.Default.VideoSettings, ButtonSeverity.WARNING)
internal val CLOSE_APP = ControlAction("Close App", Icons.Default.Close, ButtonSeverity.DESTRUCTIVE)

/** Why Disconnect Phone is disabled on every box today — see [CarlinkManager.phoneDisconnectSupported]. */
private const val DISCONNECT_PHONE_UNSUPPORTED = "Requires adapter firmware support"

/**
 * Titled action popup (carlink_native's `ActionDialog`): one surface holding a card's former
 * button set. Width tracks the window (60 %, clamped) like the Display Mode dialog so every modal
 * shares one footprint; content scrolls if a short panel can't fit it.
 */
@Composable
internal fun ActionDialog(
    title: String,
    icon: ImageVector,
    onDismiss: () -> Unit,
    content: @Composable ColumnScope.() -> Unit,
) {
    val colorScheme = MaterialTheme.colorScheme
    val containerWidthPx = LocalWindowInfo.current.containerSize.width
    val containerWidthDp = with(LocalDensity.current) { containerWidthPx.toDp() }
    val dialogMaxWidth = (containerWidthDp * 0.6f).coerceIn(280.dp, 480.dp)

    Dialog(onDismissRequest = onDismiss) {
        Surface(
            shape = MaterialTheme.shapes.extraLarge,
            color = colorScheme.surfaceContainerHigh,
            tonalElevation = 6.dp,
            modifier = Modifier.widthIn(max = dialogMaxWidth).fillMaxWidth(),
        ) {
            Column(modifier = Modifier.padding(24.dp).verticalScroll(rememberScrollState())) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(imageVector = icon, contentDescription = null, tint = colorScheme.primary, modifier = Modifier.size(28.dp))
                    Spacer(modifier = Modifier.width(16.dp))
                    Text(
                        text = title,
                        style = MaterialTheme.typography.headlineSmall.copy(fontWeight = FontWeight.Bold),
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                }
                Spacer(modifier = Modifier.height(20.dp))
                content()
            }
        }
    }
}

/**
 * "Adapter" popup: box status (CT_PROJ_MODE · CT_BOX_HEALTH), Disconnect Phone, Restart Wireless,
 * Reboot Adapter, Disconnect Adapter. What each sends (docs/ui-and-controls.md, "Dashboard actions"):
 *  - Disconnect Phone: NOTHING today — shown disabled with its reason until the box advertises a
 *    phone-disconnect verb; enabling it is the manager's capability flag flipping, no UI edit.
 *  - Restart Wireless: `MGMT_RESTART_WIRELESS`, confirmed; does not touch a wired phone.
 *  - Reboot Adapter: `MGMT_REBOOT`, confirmed; ~50 s absence and a USB permission prompt after.
 *  - Disconnect Adapter: CT_STOP + release USB, confirmed, off the main thread.
 */
@Composable
internal fun AdapterActionsDialog(
    carlinkManager: CarlinkManager,
    connected: Boolean,
    onDisconnectPhone: () -> Unit,
    onConfirm: (DashboardModal) -> Unit,
    onDismiss: () -> Unit,
) {
    // Read once per composition; the box cannot gain the capability mid-session (a HELLO_ACK caps bit).
    val phoneDisconnectSupported = carlinkManager.phoneDisconnectSupported
    ActionDialog(title = "Adapter", icon = Icons.Default.SettingsInputComponent, onDismiss = onDismiss) {
        BoxStatusLine(carlinkManager, Modifier.fillMaxWidth().padding(bottom = 16.dp))
        ControlButton(DISCONNECT_PHONE, enabled = connected && phoneDisconnectSupported, onClick = onDisconnectPhone)
        if (!phoneDisconnectSupported) {
            Text(
                text = DISCONNECT_PHONE_UNSUPPORTED,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(top = 4.dp),
            )
        }
        Spacer(modifier = Modifier.height(DashboardDimens.ButtonGap))
        ControlButton(RESTART_WIRELESS, enabled = connected, onClick = { onConfirm(DashboardModal.RESTART_WIRELESS_CONFIRM) })
        Spacer(modifier = Modifier.height(DashboardDimens.ButtonGap))
        ControlButton(REBOOT_ADAPTER, enabled = true, onClick = { onConfirm(DashboardModal.REBOOT_CONFIRM) })
        Spacer(modifier = Modifier.height(DashboardDimens.ButtonGap))
        ControlButton(DISCONNECT_ADAPTER, enabled = connected, onClick = { onConfirm(DashboardModal.DISCONNECT_ADAPTER_CONFIRM) })
    }
}

/**
 * "App Control" popup: Display Mode (opens [DisplayModeDialog]), Reset Decoder
 * (`resetVideoDecoder()`, held off while a clean-slate reset runs — [isRestarting]) and Close App
 * (confirmed). Reset Connection is the dashboard's own red button, as carlink_native's Reset Box is.
 */
@Composable
internal fun AppControlActionsDialog(
    displayMode: DisplayMode,
    safeAreaAvailable: Boolean,
    controller: DashboardController,
    onDismiss: () -> Unit,
) {
    val onOpen: (DashboardModal) -> Unit = { controller.modal = it }
    ActionDialog(title = "App Control", icon = Icons.Default.DisplaySettings, onDismiss = onDismiss) {
        FilledTonalButton(
            onClick = { onOpen(DashboardModal.DISPLAY_MODE) },
            modifier = Modifier.fillMaxWidth().heightIn(min = AutomotiveDimens.ButtonMinHeight),
            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
        ) {
            Icon(imageVector = displayMode.icon, contentDescription = "Configure display mode", modifier = Modifier.size(AutomotiveDimens.IconSize))
            Spacer(modifier = Modifier.width(8.dp))
            Text(
                text = "Display Mode",
                style = MaterialTheme.typography.titleMedium,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f, fill = false),
            )
        }
        if (safeAreaAvailable) {
            // Fullscreen on a panel with a cutout / curved edges only (MainActivity.customSafeAreaAllowed).
            Spacer(modifier = Modifier.height(DashboardDimens.ButtonGap))
            FilledTonalButton(
                onClick = { onOpen(DashboardModal.SAFE_AREA) },
                modifier = Modifier.fillMaxWidth().heightIn(min = AutomotiveDimens.ButtonMinHeight),
                contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
            ) {
                Icon(imageVector = Icons.Default.Crop, contentDescription = "Adjust the CarPlay safe area", modifier = Modifier.size(AutomotiveDimens.IconSize))
                Spacer(modifier = Modifier.width(8.dp))
                Text(text = "Safe Area", style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        Spacer(modifier = Modifier.height(DashboardDimens.ButtonGap))
        ControlButton(RESET_DECODER, enabled = !controller.isRestarting, onClick = controller::resetDecoder)
        Spacer(modifier = Modifier.height(DashboardDimens.ButtonGap))
        ControlButton(CLOSE_APP, enabled = true, onClick = { onOpen(DashboardModal.CLOSE_APP_CONFIRM) })
    }
}

/** Text of one confirmation dialog. */
internal class ConfirmSpec(
    val icon: ImageVector,
    val title: String,
    val text: String,
    val confirmLabel: String,
)

internal val RESTART_WIRELESS_CONFIRM =
    ConfirmSpec(
        icon = Icons.Default.Wifi,
        title = "Restart wireless stack?",
        text =
            "The adapter restarts its Bluetooth and Wi-Fi and advertises again. " +
                "A wirelessly connected phone will drop and reconnect; a phone on the USB cable is not affected.",
        confirmLabel = "Restart Wireless",
    )

internal val REBOOT_CONFIRM =
    ConfirmSpec(
        icon = Icons.Default.RestartAlt,
        title = "Reboot Adapter?",
        text =
            "The adapter will reboot and any live projection session will drop. " +
                "It is gone for about 50 seconds while it restarts and re-enumerates on USB; " +
                "Android may then ask for USB permission again before the app reconnects.",
        confirmLabel = "Reboot",
    )

internal val DISCONNECT_ADAPTER_CONFIRM =
    ConfirmSpec(
        icon = Icons.Default.PowerOff,
        title = "Disconnect Adapter?",
        text =
            "Ends the session with the adapter and releases it. Any live projection drops; " +
                "the app stays open and reconnects when you use Reset Connection or replug the adapter.",
        confirmLabel = "Disconnect",
    )

private val RESET_CONNECTION_CONFIRM =
    ConfirmSpec(
        icon = Icons.Default.Usb,
        title = "Reset Connection?",
        text =
            "Ends the current phone session and the link to the adapter, waits for the adapter to " +
                "finish shutting the session down, then reconnects and starts a new session. " +
                "The phone reconnects on its own; expect about 10 seconds without projection.",
        confirmLabel = "Reset",
    )

private val CLOSE_APP_CONFIRM =
    ConfirmSpec(
        icon = Icons.Default.Close,
        title = "Close App?",
        text = "This will stop all connections and close the app.",
        confirmLabel = "Close",
    )

/** One confirmation shape for every destructive action. [confirmEnabled] false greys the confirm button (in flight). */
@Composable
internal fun ConfirmDialog(
    spec: ConfirmSpec,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
    confirmEnabled: Boolean = true,
) {
    val colorScheme = MaterialTheme.colorScheme
    AlertDialog(
        onDismissRequest = onDismiss,
        icon = { Icon(imageVector = spec.icon, contentDescription = null, tint = colorScheme.tertiary) },
        title = { Text(spec.title) },
        text = { Text(spec.text) },
        confirmButton = {
            TextButton(onClick = onConfirm, enabled = confirmEnabled) { Text(spec.confirmLabel, color = colorScheme.error) }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

/** Confirmation for the dashboard's Reset Connection ([CarlinkManager.cleanSlateReset]). */
@Composable
internal fun ResetConnectionDialog(
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
) {
    ConfirmDialog(RESET_CONNECTION_CONFIRM, onConfirm = onConfirm, onDismiss = onDismiss)
}

/** Close-app confirmation; the confirm greys out while the teardown runs ([closing]). */
@Composable
internal fun CloseAppDialog(
    closing: Boolean,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
) {
    ConfirmDialog(CLOSE_APP_CONFIRM, onConfirm = onConfirm, onDismiss = onDismiss, confirmEnabled = !closing)
}

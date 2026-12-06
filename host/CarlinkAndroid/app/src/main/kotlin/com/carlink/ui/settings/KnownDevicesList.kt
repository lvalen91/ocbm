package com.carlink.ui.settings

import android.view.HapticFeedbackConstants
import androidx.annotation.DrawableRes
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Usb
import androidx.compose.material.icons.filled.UsbOff
import androidx.compose.material.icons.filled.Wifi
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.carlink.CarlinkManager
import com.carlink.R
import com.carlink.protocol.PhoneType
import com.carlink.ui.theme.AutomotiveDimens

// ==================== Protocol mapping ====================

/**
 * Projection protocol of a known device, resolved once at the UI boundary from the device
 * record's `type` string or the live [PhoneType]. Under OCBM the box's link-key store carries no
 * type. A bond stays generic until connection history or the live session identifies its protocol.
 */
enum class DeviceProtocol(
    val label: String,
    @param:DrawableRes val iconRes: Int,
) {
    CARPLAY("CarPlay", R.drawable.ic_carplay),
    ANDROID_AUTO("Android Auto", R.drawable.ic_android_auto),
    UNKNOWN("Phone", R.drawable.ic_phone_projection),
    ;

    companion object {
        fun fromDeviceType(raw: String?): DeviceProtocol {
            val key = raw.orEmpty().lowercase().filter { it.isLetterOrDigit() }
            return when {
                key.startsWith("carplay") -> CARPLAY
                key.startsWith("androidauto") -> ANDROID_AUTO
                else -> UNKNOWN
            }
        }

        fun fromPhoneType(type: PhoneType?): DeviceProtocol =
            when (type) {
                PhoneType.CARPLAY, PhoneType.CARPLAY_WIRELESS -> CARPLAY
                PhoneType.ANDROID_AUTO -> ANDROID_AUTO
                else -> UNKNOWN
            }
    }
}

// Active card background tints.
private val CarPlayActiveColor = Color(0xFF1B3A1F) // Dark green tint
private val AndroidAutoActiveColor = Color(0xFF1A2A3D) // Dark blue tint

// ==================== Item model + ordering ====================

/** One entry in the known-devices list. [key] is stable across reorders for Lazy* keying. */
sealed interface KnownDeviceItem {
    val key: String

    /** The wired slot. Always present; non-interactive (the adapter owns USB sessions). */
    data class Usb(
        val connected: Boolean,
        val protocol: DeviceProtocol?,
    ) : KnownDeviceItem {
        override val key: String get() = "usb"
    }

    /** A known wireless phone: the box's bonded MACs merged with the app's own history. */
    data class Wireless(
        val device: CarlinkManager.DeviceInfo,
        val protocol: DeviceProtocol,
        val connected: Boolean,
    ) : KnownDeviceItem {
        override val key: String get() = "bt:${device.btMac}"
    }

    /** Placeholder shown when there are no known wireless devices. */
    data object Empty : KnownDeviceItem {
        override val key: String get() = "empty"
    }
}

/**
 * Order the list so the ACTIVE device is first (leftmost in a row / topmost in a column), then the
 * USB slot if it isn't the active one, then the remaining wireless devices in manager order, then
 * the empty placeholder if there are no wireless devices at all.
 */
fun buildKnownDeviceItems(
    devices: List<CarlinkManager.DeviceInfo>,
    session: SessionSnapshot,
): List<KnownDeviceItem> {
    val usb =
        KnownDeviceItem.Usb(
            connected = session.isUsbPhoneConnected,
            protocol = if (session.isUsbPhoneConnected) DeviceProtocol.fromPhoneType(session.phoneType) else null,
        )
    val activeMac = session.activeWirelessMac
    val wireless =
        devices.map { device ->
            KnownDeviceItem.Wireless(
                device = device,
                protocol =
                    if (device.btMac == activeMac && session.phoneType != null) {
                        DeviceProtocol.fromPhoneType(session.phoneType)
                    } else {
                        DeviceProtocol.fromDeviceType(device.type)
                    },
                connected = activeMac != null && device.btMac == activeMac,
            )
        }
    val (active, inactive) = wireless.partition { it.connected }
    return buildList {
        if (usb.connected) {
            add(usb)
            addAll(active) // defensive: both flags true should be impossible, but never drop a card
        } else {
            addAll(active)
            add(usb)
        }
        addAll(inactive)
        if (wireless.isEmpty()) add(KnownDeviceItem.Empty)
    }
}

// ==================== List composable ====================

/**
 * Known-devices list, orientation-aware (carlink_native's dashboard list): a [LazyRow] of tall
 * tiles when [DashboardLayout.devicesScrollHorizontally], else a plain column of full-width row
 * cards. Data, ordering and actions are identical in both.
 *
 * OCBM semantics: every card is INFORMATION-ONLY plus Remove. There is no targeted-connect verb
 * and no phone-disconnect verb in OCBM (both box-side TODOs, docs/ops/04_OPEN_ITEMS.md), so a tap
 * does nothing and the cards are not clickable. A record the box no longer holds a link key for
 * ([CarlinkManager.DeviceInfo.bonded] false) reads "Not paired with adapter", is drawn dimmed, and
 * its Remove is a local history delete.
 *
 * Sizing contract: the horizontal case sizes each tile [tileHeight] tall (clamped to at least
 * [rememberDeviceTileMinHeight]), takes only the width its tiles need and centres in whatever
 * width [modifier] gives it; the vertical case does not scroll by itself — the caller's column does.
 *
 * @param header composed directly above the tiles / rows (horizontal: NOT inset by [contentPadding]).
 */
@Suppress("LongMethod", "LongParameterList")
@Composable
fun KnownDevicesList(
    carlinkManager: CarlinkManager,
    session: SessionSnapshot,
    layout: DashboardLayout,
    modifier: Modifier = Modifier,
    contentPadding: PaddingValues = PaddingValues(0.dp),
    tileHeight: Dp? = null,
    header: (@Composable () -> Unit)? = null,
) {
    val view = LocalView.current

    var pairedDevices by remember(carlinkManager) { mutableStateOf(carlinkManager.pairedDevices) }
    DisposableEffect(carlinkManager) {
        val listener = CarlinkManager.DeviceListener { devices -> pairedDevices = devices }
        carlinkManager.addDeviceListener(listener)
        // Request a fresh device list when the dashboard opens.
        carlinkManager.refreshDeviceList()
        onDispose { carlinkManager.removeDeviceListener(listener) }
    }

    // Hoisted remove-dialog state (stable device reference across recompositions).
    var deviceToRemove by remember { mutableStateOf<CarlinkManager.DeviceInfo?>(null) }
    val items = remember(pairedDevices, session) { buildKnownDeviceItems(pairedDevices, session) }
    val onRemove: (KnownDeviceItem) -> Unit = { item -> (item as? KnownDeviceItem.Wireless)?.let { deviceToRemove = it.device } }

    if (layout.devicesScrollHorizontally) {
        val minTileHeight = rememberDeviceTileMinHeight()
        val resolvedTileHeight =
            (tileHeight ?: minTileHeight).coerceIn(minTileHeight, maxOf(minTileHeight, DashboardDimens.TileMaxHeight))
        val density = LocalDensity.current
        BoxWithConstraints(modifier = modifier, contentAlignment = Alignment.TopCenter) {
            val leftInset = contentPadding.calculateLeftPadding(LayoutDirection.Ltr)
            val rightInset = contentPadding.calculateRightPadding(LayoutDirection.Ltr)
            val tileWidth = deviceTileWidth(maxWidth - leftInset - rightInset, items.size)
            // Only as wide as its tiles (whole px, exactly as LazyRow lays them out, so a row that
            // fits never scrolls by a rounding pixel), capped at the available width.
            val rowWidth =
                with(density) {
                    val neededPx =
                        tileWidth.roundToPx() * items.size +
                            DashboardDimens.Gap.roundToPx() * (items.size - 1).coerceAtLeast(0) +
                            leftInset.roundToPx() + rightInset.roundToPx()
                    neededPx.coerceAtMost(constraints.maxWidth).toDp()
                }
            Column(modifier = Modifier.width(rowWidth)) {
                header?.invoke()
                LazyRow(
                    modifier = Modifier.fillMaxWidth().height(resolvedTileHeight),
                    contentPadding = contentPadding,
                    horizontalArrangement = Arrangement.spacedBy(DashboardDimens.Gap),
                ) {
                    items(items, key = { it.key }) { item ->
                        DeviceTile(
                            item = item,
                            onRemove = { onRemove(item) },
                            modifier = Modifier.width(tileWidth).height(resolvedTileHeight),
                        )
                    }
                }
            }
        }
    } else {
        Column(modifier = modifier.fillMaxWidth().padding(contentPadding)) {
            header?.invoke()
            Column(verticalArrangement = Arrangement.spacedBy(DashboardDimens.ButtonGap)) {
                items.forEach { item ->
                    key(item.key) {
                        DeviceRow(item = item, onRemove = { onRemove(item) }, modifier = Modifier.fillMaxWidth())
                    }
                }
            }
        }
    }

    deviceToRemove?.let { device ->
        RemoveDeviceDialog(
            deviceName = device.name,
            bonded = device.bonded,
            onConfirm = {
                view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                carlinkManager.forgetDevice(device.btMac)
                deviceToRemove = null
            },
            onDismiss = { deviceToRemove = null },
        )
    }
}

private val TilePadding = 20.dp
private val TileIconSize = 48.dp
private val RowPadding = 16.dp
private val RowIconSize = 40.dp
private val RowRemoveButtonSize = 56.dp

/**
 * Minimum tile height that fits the tallest tile content without clipping, derived from the
 * CURRENT typography (so it scales with the font size): padding + icon + 2-line name + protocol
 * line + 2-line status + Remove button.
 */
@Composable
fun rememberDeviceTileMinHeight(): Dp {
    val typography = MaterialTheme.typography
    val density = LocalDensity.current
    return remember(typography, density) {
        with(density) {
            TilePadding * 2 +
                TileIconSize + 12.dp +
                typography.titleLarge.lineHeight.toDp() * 2 + 4.dp +
                typography.bodyMedium.lineHeight.toDp() + 4.dp +
                typography.bodySmall.lineHeight.toDp() * 2 + 16.dp +
                AutomotiveDimens.ButtonMinHeight
        }
    }
}

// ==================== Card visuals ====================

/** Presentation values shared by the tile and row renderings of one [KnownDeviceItem]. */
private class DeviceVisual(
    val title: String,
    val protocol: DeviceProtocol?,
    val status: String,
    val connected: Boolean,
    val removable: Boolean,
    val dimmed: Boolean,
)

private fun KnownDeviceItem.visual(): DeviceVisual =
    when (this) {
        is KnownDeviceItem.Usb ->
            DeviceVisual(
                title = "USB",
                protocol = protocol,
                status = if (connected) "Connected" else "No device",
                connected = connected,
                removable = false,
                dimmed = !connected,
            )

        is KnownDeviceItem.Wireless ->
            DeviceVisual(
                title = device.name,
                protocol = protocol,
                status =
                    when {
                        connected -> "Connected"
                        !device.bonded -> "Not paired with adapter"
                        else -> device.lastConnected?.let { "Last seen: $it" } ?: "Disconnected"
                    },
                connected = connected,
                removable = true,
                dimmed = !connected && !device.bonded,
            )

        KnownDeviceItem.Empty ->
            DeviceVisual(
                title = "No paired wireless devices",
                protocol = null,
                status = "Connect a phone to the adapter to get started",
                connected = false,
                removable = false,
                dimmed = true,
            )
    }

/** Container / primary text / secondary text colours for a card. */
private class DeviceColors(
    val container: Color,
    val text: Color,
    val secondary: Color,
)

@Composable
private fun DeviceVisual.colors(): DeviceColors {
    val colorScheme = MaterialTheme.colorScheme
    return when {
        connected ->
            DeviceColors(
                container =
                    when (protocol) {
                        DeviceProtocol.CARPLAY -> CarPlayActiveColor
                        DeviceProtocol.ANDROID_AUTO -> AndroidAutoActiveColor
                        else -> colorScheme.surfaceContainerHighest
                    },
                text = Color.White,
                secondary = Color.White.copy(alpha = 0.85f),
            )
        dimmed -> DeviceColors(colorScheme.surfaceContainerLow, colorScheme.onSurface.copy(alpha = 0.38f), colorScheme.onSurfaceVariant)
        else -> DeviceColors(colorScheme.surfaceContainer, colorScheme.onSurface, colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun DeviceGlyph(
    item: KnownDeviceItem,
    tint: Color,
    size: Dp,
) {
    when (item) {
        is KnownDeviceItem.Usb ->
            Icon(
                imageVector = if (item.connected) Icons.Default.Usb else Icons.Default.UsbOff,
                contentDescription = null,
                tint = tint,
                modifier = Modifier.size(size),
            )

        is KnownDeviceItem.Wireless ->
            Image(
                painter = painterResource(id = item.protocol.iconRes),
                contentDescription = item.protocol.label,
                modifier = Modifier.size(size),
                alpha = if (item.device.bonded || item.connected) 1f else 0.38f,
            )

        KnownDeviceItem.Empty ->
            Icon(imageVector = Icons.Default.Wifi, contentDescription = null, tint = tint, modifier = Modifier.size(size))
    }
}

/** Tall tile for the horizontally scrolling list (LANDSCAPE / BOXY). Not clickable — see [KnownDevicesList]. */
@Suppress("LongMethod")
@Composable
private fun DeviceTile(
    item: KnownDeviceItem,
    onRemove: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colorScheme = MaterialTheme.colorScheme
    val visual = item.visual()
    val colors = visual.colors()
    Card(
        modifier = modifier,
        elevation = CardDefaults.cardElevation(defaultElevation = 1.dp),
        colors = CardDefaults.cardColors(containerColor = colors.container),
    ) {
        Column(modifier = Modifier.padding(TilePadding).fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
            DeviceGlyph(item, tint = colors.text, size = TileIconSize)
            Spacer(modifier = Modifier.height(12.dp))
            Text(
                text = visual.title,
                style = MaterialTheme.typography.titleLarge.copy(fontWeight = FontWeight.SemiBold),
                color = colors.text,
                textAlign = TextAlign.Center,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            Spacer(modifier = Modifier.height(4.dp))
            // Protocol line: always reserved (even when blank) so tiles keep a uniform rhythm.
            Text(
                text = visual.protocol?.label ?: "",
                style = MaterialTheme.typography.bodyMedium,
                color = colors.secondary,
                textAlign = TextAlign.Center,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Spacer(modifier = Modifier.height(4.dp))
            Text(
                text = visual.status,
                style = MaterialTheme.typography.bodySmall,
                color = colors.secondary,
                textAlign = TextAlign.Center,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            Spacer(modifier = Modifier.weight(1f))
            if (item is KnownDeviceItem.Usb && item.connected && item.protocol != null) {
                // Wired slot in use: branded protocol badge where a wireless tile has Remove.
                Spacer(modifier = Modifier.height(16.dp))
                Image(
                    painter = painterResource(id = item.protocol.iconRes),
                    contentDescription = item.protocol.label,
                    modifier = Modifier.size(TileIconSize),
                )
            }
            if (visual.removable) {
                Spacer(modifier = Modifier.height(16.dp))
                Button(
                    onClick = onRemove,
                    modifier = Modifier.heightIn(min = AutomotiveDimens.ButtonMinHeight),
                    colors = ButtonDefaults.buttonColors(containerColor = colorScheme.error, contentColor = colorScheme.onError),
                ) {
                    Icon(imageVector = Icons.Default.Delete, contentDescription = null, modifier = Modifier.size(20.dp))
                    Spacer(modifier = Modifier.width(8.dp))
                    Text(text = "Remove", style = MaterialTheme.typography.titleMedium)
                }
            }
        }
    }
}

/** Full-width row card for the vertical list (PORTRAIT). Not clickable — see [KnownDevicesList]. */
@Composable
private fun DeviceRow(
    item: KnownDeviceItem,
    onRemove: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colorScheme = MaterialTheme.colorScheme
    val visual = item.visual()
    val colors = visual.colors()
    Card(
        modifier = modifier,
        elevation = CardDefaults.cardElevation(defaultElevation = 1.dp),
        colors = CardDefaults.cardColors(containerColor = colors.container),
    ) {
        Row(
            modifier = Modifier.padding(RowPadding).fillMaxWidth().heightIn(min = RowRemoveButtonSize),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            DeviceGlyph(item, tint = colors.text, size = RowIconSize)
            Spacer(modifier = Modifier.width(16.dp))
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = visual.title,
                    style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.SemiBold),
                    color = colors.text,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = listOfNotNull(visual.protocol?.label, visual.status).joinToString(" · "),
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.secondary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            if (visual.removable) {
                Spacer(modifier = Modifier.width(12.dp))
                FilledTonalIconButton(
                    onClick = onRemove,
                    modifier = Modifier.size(RowRemoveButtonSize),
                    colors =
                        IconButtonDefaults.filledTonalIconButtonColors(
                            containerColor = colorScheme.errorContainer,
                            contentColor = colorScheme.onErrorContainer,
                        ),
                ) {
                    Icon(imageVector = Icons.Default.Delete, contentDescription = "Remove ${visual.title}", modifier = Modifier.size(24.dp))
                }
            }
        }
    }
}

// ==================== Dialogs ====================

/**
 * Confirmation dialog for forgetting a known wireless device. For a [bonded] record Remove clears
 * the phone from the app's history AND the box (link key + AirPlay peer store), so the next
 * connection from that phone is a fresh pairing. For an unbonded one the box holds nothing, so
 * only the app's history entry goes — nothing is sent (`CarlinkManager.forgetDevice`).
 */
@Composable
private fun RemoveDeviceDialog(
    deviceName: String,
    bonded: Boolean,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Remove Device") },
        text = {
            Text(
                if (bonded) {
                    "Remove \"$deviceName\" from the known device list? " +
                        "The adapter will forget it and the phone will need to be paired again."
                } else {
                    "Remove \"$deviceName\" from this app's history? " +
                        "The adapter is not paired with it, so nothing is sent to the adapter."
                },
            )
        },
        confirmButton = {
            TextButton(onClick = onConfirm, colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)) {
                Text("Remove")
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

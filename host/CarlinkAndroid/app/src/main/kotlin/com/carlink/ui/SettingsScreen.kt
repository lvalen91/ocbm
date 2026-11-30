package com.carlink.ui

import android.view.HapticFeedbackConstants
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Cast
import androidx.compose.material.icons.filled.DisplaySettings
import androidx.compose.material.icons.filled.SettingsInputComponent
import androidx.compose.material.icons.filled.Usb
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.carlink.CarlinkManager
import com.carlink.logging.logInfo
import com.carlink.protocol.PhoneType
import com.carlink.ui.adaptive.asWindowInsets
import com.carlink.ui.components.ActionGrid
import com.carlink.ui.components.ActionTone
import com.carlink.ui.components.DashboardAction
import com.carlink.ui.components.DashboardCard
import com.carlink.ui.components.DashboardHeader
import com.carlink.ui.components.VersionLabel
import com.carlink.ui.components.rememberAppVersion
import com.carlink.ui.settings.DashboardDimens
import com.carlink.ui.settings.DashboardLayout
import com.carlink.ui.settings.DashboardModal
import com.carlink.ui.settings.DashboardModals
import com.carlink.ui.settings.DisplayMode
import com.carlink.ui.settings.KnownDevicesList
import com.carlink.ui.settings.SessionSnapshot
import com.carlink.ui.settings.classifyDashboardLayout
import com.carlink.ui.settings.rememberDashboardController
import com.carlink.ui.settings.rememberDeviceTileMinHeight
import com.carlink.ui.settings.rememberSessionSnapshot
import com.carlink.util.EdgeInsets

/** Blur radius for the frozen-frame backdrop (see components/SurfaceSnapshot.kt). */
private val BACKDROP_BLUR_RADIUS = 24.dp

/** Surface-coloured scrim over the blurred frame so cards and text keep their contrast. */
private const val BACKDROP_SCRIM_ALPHA = 0.62f

/**
 * The dashboard — this app's one page (carlink_native's model), drawn over [MainScreen] by
 * `CarlinkApp` whenever video is not on screen. It re-composes itself from the measured content
 * area ([classifyDashboardLayout]: LANDSCAPE / BOXY / PORTRAIT) and holds two cards:
 *  - controls: the live status header ("Connect Phone to:" / adapter name / status line / box
 *    status line), then the actions — "Return to CarPlay" (primary; only while a live projection
 *    is hidden behind the dashboard), "Adapter" and "App Control" (each opens a popup with that
 *    group's OCBM controls, see [DashboardModals]) and "Reset Connection" (the clean-slate reset,
 *    confirmed) — and the app version;
 *  - known devices: [KnownDevicesList], tiles or rows by layout.
 *
 * Over a hidden live session [sessionBackdrop] (a frozen frame of the projection) is drawn blurred
 * under the cards; otherwise the base is opaque.
 *
 * @param connectionState the manager state as MainScreen last reported it (immediate, not polled).
 * @param statusText the manager's status line as MainScreen last reported it.
 */
@Suppress("LongParameterList", "LongMethod")
@Composable
fun SettingsScreen(
    carlinkManager: CarlinkManager,
    connectionState: CarlinkManager.State,
    statusText: String,
    displayMode: DisplayMode,
    actions: SettingsActions,
    sessionBackdrop: ImageBitmap? = null,
) {
    val view = LocalView.current
    val session by rememberSessionSnapshot(carlinkManager)
    val controller = rememberDashboardController(carlinkManager)
    val appVersion = rememberAppVersion()

    LaunchedEffect(Unit) {
        logInfo(
            "[UI_STATE] Dashboard visible" +
                if (actions.onReturnToProjection != null) " (live session hidden behind it)" else " (no projection)",
            tag = "UI",
        )
    }

    val tap: (() -> Unit) -> () -> Unit = { action ->
        {
            view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
            action()
        }
    }
    val dashboardActions =
        buildList {
            actions.onReturnToProjection?.let { add(DashboardAction(returnToProjectionLabel(session.phoneType), Icons.Default.Cast, tap(it), ActionTone.PRIMARY)) }
            add(DashboardAction("Adapter", Icons.Default.SettingsInputComponent, tap { controller.modal = DashboardModal.ADAPTER_ACTIONS }))
            add(DashboardAction("App Control", Icons.Default.DisplaySettings, tap { controller.modal = DashboardModal.APP_CONTROL_ACTIONS }))
            // Re-taps while a reset runs are dropped (the button has no disabled state; the status line shows progress).
            add(
                DashboardAction(
                    if (controller.isRestarting) "Resetting…" else "Reset Connection",
                    Icons.Default.Usb,
                    tap { if (!controller.isRestarting) controller.modal = DashboardModal.RESET_CONNECTION_CONFIRM },
                    ActionTone.DESTRUCTIVE,
                ),
            )
        }
    val model = DashboardModel(carlinkManager, session, statusText, appVersion, dashboardActions)

    // The detected safe area (cutout / waterfall / corner arcs) pads in addition to the live bars.
    val safeArea = carlinkManager.displayProfile?.safeAreaInsets ?: EdgeInsets.NONE

    // Surface (not a plain Box) so LocalContentColor resolves to onSurface; it is also the opaque
    // base that hides the projection.
    Surface(modifier = Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surface) {
        Box(modifier = Modifier.fillMaxSize()) {
            if (sessionBackdrop != null) {
                Image(
                    bitmap = sessionBackdrop,
                    contentDescription = null,
                    modifier = Modifier.fillMaxSize().blur(BACKDROP_BLUR_RADIUS),
                    contentScale = ContentScale.Crop,
                )
                Box(
                    modifier =
                        Modifier
                            .fillMaxSize()
                            .background(MaterialTheme.colorScheme.surface.copy(alpha = BACKDROP_SCRIM_ALPHA)),
                )
            }
            DashboardHome(model, Modifier.windowInsetsPadding(WindowInsets.safeDrawing.union(safeArea.asWindowInsets())))
        }
    }

    DashboardModals(
        controller = controller,
        connected = connectionState != CarlinkManager.State.DISCONNECTED,
        displayMode = displayMode,
        onDisplayModeSelected = actions.onDisplayModeSelected,
        onSafeAreaApplied = actions.onSafeAreaApplied,
    )
}

/** Everything the dashboard layouts render. */
@Stable
private class DashboardModel(
    val carlinkManager: CarlinkManager,
    val session: SessionSnapshot,
    val statusText: String,
    val appVersion: String,
    val actions: List<DashboardAction>,
)

/** Label for the return-to-projection action, naming the protocol when it is known. */
private fun returnToProjectionLabel(phoneType: PhoneType?): String =
    when (phoneType) {
        PhoneType.ANDROID_AUTO -> "Return to Android Auto"
        null -> "Return to projection"
        else -> "Return to CarPlay"
    }

/**
 * Measures the inset-padded content area and composes one of the three [DashboardLayout]
 * variants. Panel SHAPE (full window) picks the class; the measured area drives every dimension.
 */
@Composable
private fun DashboardHome(
    model: DashboardModel,
    modifier: Modifier = Modifier,
) {
    val windowSize = LocalWindowInfo.current.containerSize
    val panelAspect = if (windowSize.width > 0 && windowSize.height > 0) windowSize.width.toFloat() / windowSize.height else 0f
    BoxWithConstraints(modifier = modifier.fillMaxSize()) {
        val layout = classifyDashboardLayout(maxWidth, maxHeight, panelAspect)
        val gutter = DashboardDimens.gutter(maxWidth)
        LaunchedEffect(layout, maxWidth, maxHeight) {
            logInfo(
                "[UI_LAYOUT] Settings dashboard layout=$layout for $maxWidth x $maxHeight " +
                    "(panel ${windowSize.width}x${windowSize.height}, aspect=$panelAspect)",
                tag = "UI",
            )
        }
        when (layout) {
            DashboardLayout.LANDSCAPE -> LandscapeDashboard(model, maxWidth, maxHeight, gutter)
            DashboardLayout.BOXY -> BoxyDashboard(model, maxWidth, maxHeight, gutter)
            DashboardLayout.PORTRAIT -> PortraitDashboard(model, maxWidth, maxHeight, gutter)
        }
    }
}

/**
 * LANDSCAPE: the controls rail card beside the known-devices card, both vertically centred and
 * centred horizontally as one group while the tiles fit (the device pane only takes the width its
 * tiles need; once they overflow it takes the rest and scrolls). The devices pane balances its
 * "Known devices" label with an equal spacer under the card, out of slack only, and the rail
 * mirrors it, so both cards share one centre line.
 */
@Composable
private fun LandscapeDashboard(
    model: DashboardModel,
    contentWidth: Dp,
    contentHeight: Dp,
    gutter: Dp,
) {
    val railWidth = (contentWidth * DashboardDimens.RAIL_WIDTH_FRACTION).coerceIn(DashboardDimens.RailMinWidth, DashboardDimens.RailMaxWidth)
    val labelLineHeight = MaterialTheme.typography.titleMedium.lineHeight
    val sectionLabelBlock = with(LocalDensity.current) { labelLineHeight.toDp() } + 12.dp
    val paneHeight = contentHeight - gutter * 2
    val cardInnerHeight = paneHeight - DashboardDimens.CardPadding * 2
    val minTileHeight = rememberDeviceTileMinHeight()
    val tileHeight = (cardInnerHeight - sectionLabelBlock).coerceIn(minTileHeight, maxOf(minTileHeight, DashboardDimens.TileMaxHeight))
    val labelBalance = (cardInnerHeight - sectionLabelBlock - tileHeight).coerceIn(0.dp, sectionLabelBlock)

    Row(modifier = Modifier.fillMaxSize().padding(gutter), horizontalArrangement = Arrangement.Center) {
        LandscapeRail(model, railWidth, paneHeight, labelBalance)
        Spacer(modifier = Modifier.width(gutter))
        Column(
            modifier = Modifier.weight(1f, fill = false).fillMaxHeight().verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.Center,
        ) {
            DashboardCard {
                KnownDevicesList(
                    carlinkManager = model.carlinkManager,
                    session = model.session,
                    layout = DashboardLayout.LANDSCAPE,
                    modifier = Modifier.padding(vertical = DashboardDimens.CardPadding),
                    contentPadding = PaddingValues(horizontal = DashboardDimens.CardPadding),
                    tileHeight = tileHeight,
                    header = { DevicesSectionLabel(inset = DashboardDimens.CardPadding) },
                )
            }
            Spacer(modifier = Modifier.height(labelBalance))
        }
    }
}

/**
 * LANDSCAPE rail: status header, stacked actions and version in one card that hugs them and is
 * vertically centred; capped at the pane height (scrolling inside) when the panel is short.
 * [centreBalance] is the devices pane's spacer, mirrored here only out of the rail's own slack.
 */
@Composable
private fun LandscapeRail(
    model: DashboardModel,
    railWidth: Dp,
    paneHeight: Dp,
    centreBalance: Dp,
) {
    val density = LocalDensity.current
    var contentPx by remember { mutableIntStateOf(0) }
    val balance = if (contentPx > 0) (paneHeight - with(density) { contentPx.toDp() }).coerceIn(0.dp, centreBalance) else 0.dp

    Column(modifier = Modifier.fillMaxHeight(), verticalArrangement = Arrangement.Center) {
        DashboardCard(modifier = Modifier.width(railWidth + DashboardDimens.CardPadding * 2).weight(1f, fill = false)) {
            Column(
                modifier =
                    Modifier
                        .verticalScroll(rememberScrollState())
                        .onSizeChanged { contentPx = it.height }
                        .padding(DashboardDimens.CardPadding),
            ) {
                DashboardHeader(model.carlinkManager, model.statusText, Modifier.fillMaxWidth())
                Box(modifier = Modifier.padding(vertical = DashboardDimens.Gap)) {
                    ActionGrid(actions = model.actions, perRow = 1)
                }
                VersionLabel(model.appVersion)
            }
        }
        Spacer(modifier = Modifier.height(balance))
    }
}

/**
 * BOXY (≈4:3 / 3:2): one column — the full-width controls card (header with the version at its
 * end, then a strip of actions, one row while each button keeps [DashboardDimens.TileMinWidth],
 * else two) and the known-devices card with its tile row sized to the remaining height and
 * centred. The whole column scrolls if the panel is too short for the minimum tile.
 */
@Composable
private fun BoxyDashboard(
    model: DashboardModel,
    contentWidth: Dp,
    contentHeight: Dp,
    gutter: Dp,
) {
    val density = LocalDensity.current
    var controlsPx by remember { mutableIntStateOf(0) }
    val controlsDp = with(density) { controlsPx.toDp() }
    val labelLineHeight = MaterialTheme.typography.titleMedium.lineHeight
    val sectionLabelBlock = with(density) { labelLineHeight.toDp() } + 12.dp
    val paneHeight = contentHeight - gutter * 2
    val devicesCardChrome = DashboardDimens.CardPadding * 2
    val minTileHeight = rememberDeviceTileMinHeight()
    val measured = controlsPx > 0
    val tileHeight =
        (paneHeight - controlsDp - devicesCardChrome - sectionLabelBlock)
            .coerceIn(minTileHeight, maxOf(minTileHeight, DashboardDimens.TileMaxHeight))
    val controlsBalance =
        if (measured) (paneHeight - controlsDp - devicesCardChrome - sectionLabelBlock - tileHeight).coerceIn(0.dp, controlsDp) else 0.dp
    val stripWidth = contentWidth - gutter * 2 - DashboardDimens.CardPadding * 2
    val perButton = (stripWidth - DashboardDimens.ButtonGap * (model.actions.size - 1)) / model.actions.size
    val rows = if (perButton >= DashboardDimens.TileMinWidth) 1 else 2

    Column(
        modifier = Modifier.fillMaxSize().padding(gutter).verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(modifier = Modifier.fillMaxWidth().onSizeChanged { controlsPx = it.height }) {
            DashboardCard(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(DashboardDimens.CardPadding)) {
                    CardHeaderRow(model)
                    Spacer(modifier = Modifier.height(DashboardDimens.Gap))
                    ActionGrid(actions = model.actions, perRow = (model.actions.size + rows - 1) / rows)
                }
            }
            Spacer(modifier = Modifier.height(DashboardDimens.Gap))
        }
        Box(modifier = Modifier.fillMaxWidth(), contentAlignment = Alignment.TopCenter) {
            DashboardCard {
                KnownDevicesList(
                    carlinkManager = model.carlinkManager,
                    session = model.session,
                    layout = DashboardLayout.BOXY,
                    modifier = Modifier.padding(vertical = DashboardDimens.CardPadding),
                    contentPadding = PaddingValues(horizontal = DashboardDimens.CardPadding),
                    tileHeight = if (measured) tileHeight else null,
                    header = { DevicesSectionLabel(inset = DashboardDimens.CardPadding) },
                )
            }
        }
        Spacer(modifier = Modifier.height(controlsBalance))
    }
}

/**
 * PORTRAIT: one vertically scrolling column of two full-width cards — controls (header with the
 * version at its end, actions one or two abreast by width) and the known devices as row cards.
 * Nothing is weighted, so a short panel can never crush either card; when everything fits, the
 * devices card is centred on the content area's vertical centre.
 */
@Composable
private fun PortraitDashboard(
    model: DashboardModel,
    contentWidth: Dp,
    contentHeight: Dp,
    gutter: Dp,
) {
    val columns = if (contentWidth - DashboardDimens.CardPadding * 2 >= DashboardDimens.TwoColumnActionsMinWidth) 2 else 1
    val density = LocalDensity.current
    var controlsPx by remember { mutableIntStateOf(0) }
    var devicesPx by remember { mutableIntStateOf(0) }
    val controlsBalance =
        if (controlsPx > 0 && devicesPx > 0) {
            val controlsDp = with(density) { controlsPx.toDp() }
            val devicesDp = with(density) { devicesPx.toDp() }
            (contentHeight - gutter * 2 - controlsDp - devicesDp).coerceIn(0.dp, controlsDp)
        } else {
            0.dp
        }

    Column(
        modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(gutter),
        verticalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(modifier = Modifier.fillMaxWidth().onSizeChanged { controlsPx = it.height }) {
            DashboardCard(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(DashboardDimens.CardPadding)) {
                    CardHeaderRow(model)
                    Spacer(modifier = Modifier.height(DashboardDimens.Gap))
                    ActionGrid(actions = model.actions, perRow = columns)
                }
            }
            Spacer(modifier = Modifier.height(DashboardDimens.Gap))
        }
        DashboardCard(modifier = Modifier.fillMaxWidth().onSizeChanged { devicesPx = it.height }) {
            KnownDevicesList(
                carlinkManager = model.carlinkManager,
                session = model.session,
                layout = DashboardLayout.PORTRAIT,
                contentPadding = PaddingValues(DashboardDimens.CardPadding),
                header = { DevicesSectionLabel() },
            )
        }
        Spacer(modifier = Modifier.height(controlsBalance))
    }
}

/**
 * BOXY/PORTRAIT controls-card header: the status block centred on the card's width with the
 * version tag top-right; a leading spacer as wide as the MEASURED tag keeps the block centred on
 * the whole card rather than on the space left of the tag.
 */
@Composable
private fun CardHeaderRow(model: DashboardModel) {
    var versionPx by remember { mutableIntStateOf(0) }
    val versionWidth = with(LocalDensity.current) { versionPx.toDp() }
    Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.Top) {
        Spacer(modifier = Modifier.width(versionWidth + DashboardDimens.Gap))
        DashboardHeader(model.carlinkManager, model.statusText, Modifier.weight(1f))
        Spacer(modifier = Modifier.width(DashboardDimens.Gap))
        Box(modifier = Modifier.onSizeChanged { versionPx = it.width }) {
            VersionLabel(model.appVersion)
        }
    }
}

/** "Known devices" label + gap inside the devices card; [inset] lines it up with the first tile. */
@Composable
private fun DevicesSectionLabel(inset: Dp = 0.dp) {
    Column(modifier = Modifier.padding(horizontal = inset)) {
        Text(
            text = "Known devices",
            style = MaterialTheme.typography.titleMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
        Spacer(modifier = Modifier.height(12.dp))
    }
}

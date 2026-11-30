package com.carlink.ui.components

import android.content.pm.PackageManager
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.carlink.CarlinkManager
import com.carlink.logging.logWarn
import com.carlink.ui.settings.DashboardDimens
import com.carlink.ui.theme.AutomotiveDimens

/*
 * Building blocks shared by the loading overlay's card (MainScreen) and the Settings dashboard
 * (SettingsScreen). Visual language ported from carlink_native's dashboard: section cards on
 * surfaceContainerHigh with an outlineVariant hairline, a "Connect Phone to:" status header, and
 * full-width pill action buttons in three tones.
 */

/**
 * Background card for one dashboard section (the controls, or the known devices).
 *
 * Fill: surfaceContainerHigh — a clear step up from the base surface without colliding with what
 * sits inside: device tiles use surfaceContainer (dimmed: surfaceContainerLow) and read as darker
 * wells set into the card, while the tonal action buttons (secondaryContainer) stay lighter than
 * it. The outlineVariant hairline keeps the edge crisp over the frozen-frame backdrop, whose
 * brightness varies. Shape: extraLarge (28 dp), concentric with the 12 dp device-tile corners at
 * the 16 dp [DashboardDimens.CardPadding]; Surface clips to it, so scrolled content is cut there.
 */
@Composable
fun DashboardCard(
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    Surface(
        modifier = modifier,
        shape = MaterialTheme.shapes.extraLarge,
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
        content = content,
    )
}

/**
 * Live connection block: "Connect Phone to:" / the adapter's advertised name / the current status
 * line (CarlinkManager's status text — "Connect Adapter", "Phone connected", ...) / the box status
 * line (CT_PROJ_MODE · CT_BOX_HEALTH, see [BoxStatusLine]). The status line reserves two lines so a
 * phase flipping between one and two lines never re-measures the card around it.
 *
 * [centered]: each line is centred on its own (a left-aligned block centred as a whole would slide
 * sideways whenever the widest line changed).
 */
@Composable
fun DashboardHeader(
    carlinkManager: CarlinkManager,
    statusText: String,
    modifier: Modifier = Modifier,
    centered: Boolean = true,
) {
    val textAlign = if (centered) TextAlign.Center else TextAlign.Start
    Column(
        modifier = modifier,
        horizontalAlignment = if (centered) Alignment.CenterHorizontally else Alignment.Start,
    ) {
        Text(
            text = "Connect Phone to:",
            textAlign = textAlign,
            style = MaterialTheme.typography.titleMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
        Text(
            text = carlinkManager.adapterName,
            textAlign = textAlign,
            style = MaterialTheme.typography.headlineSmall.copy(fontWeight = FontWeight.SemiBold),
            color = MaterialTheme.colorScheme.primary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
        Spacer(modifier = Modifier.height(4.dp))
        Text(
            text = statusText,
            textAlign = textAlign,
            style = MaterialTheme.typography.titleMedium,
            color = MaterialTheme.colorScheme.onSurface,
            minLines = 2,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
        BoxStatusLine(carlinkManager)
    }
}

/** "v1.0+42" — the installed package's versionName+versionCode, or nothing if it can't be read. */
@Composable
fun rememberAppVersion(): String {
    val context = LocalContext.current
    return remember {
        try {
            val pi = context.packageManager.getPackageInfo(context.packageName, 0)
            "${pi.versionName}+${pi.longVersionCode}"
        } catch (e: PackageManager.NameNotFoundException) {
            logWarn("[Dashboard] Failed to get package info: ${e.message}", tag = "UI")
            ""
        }
    }
}

@Composable
fun VersionLabel(
    appVersion: String,
    modifier: Modifier = Modifier,
) {
    if (appVersion.isEmpty()) return
    Text(
        text = "v$appVersion",
        modifier = modifier,
        style = MaterialTheme.typography.bodySmall.copy(fontWeight = FontWeight.SemiBold),
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        maxLines = 1,
        overflow = TextOverflow.Ellipsis,
    )
}

/** Visual weight of a dashboard action button. */
enum class ActionTone {
    /** Default tonal button. */
    NEUTRAL,

    /** The one thing the user most likely wants right now (return to the live projection). */
    PRIMARY,

    /** Error-tinted. */
    DESTRUCTIVE,
}

/** One dashboard-level entry point. */
@Immutable
class DashboardAction(
    val label: String,
    val icon: ImageVector,
    val onClick: () -> Unit,
    val tone: ActionTone = ActionTone.NEUTRAL,
)

/** A full-width pill button styled per [ActionTone]; grows with a two-line label instead of clipping. */
@Composable
fun DashboardActionButton(
    action: DashboardAction,
    modifier: Modifier = Modifier,
) {
    val colorScheme = MaterialTheme.colorScheme
    FilledTonalButton(
        onClick = action.onClick,
        modifier = modifier.heightIn(min = AutomotiveDimens.ButtonMinHeight),
        colors =
            when (action.tone) {
                ActionTone.NEUTRAL -> ButtonDefaults.filledTonalButtonColors()
                ActionTone.PRIMARY ->
                    ButtonDefaults.filledTonalButtonColors(
                        containerColor = colorScheme.primary,
                        contentColor = colorScheme.onPrimary,
                    )
                ActionTone.DESTRUCTIVE ->
                    ButtonDefaults.filledTonalButtonColors(
                        containerColor = colorScheme.errorContainer,
                        contentColor = colorScheme.onErrorContainer,
                    )
            },
        contentPadding = PaddingValues(horizontal = 20.dp, vertical = 12.dp),
    ) {
        Icon(imageVector = action.icon, contentDescription = null, modifier = Modifier.size(AutomotiveDimens.IconSize))
        Spacer(modifier = Modifier.width(12.dp))
        Text(
            text = action.label,
            style = MaterialTheme.typography.titleMedium,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f, fill = false),
        )
    }
}

/**
 * Full-width grid of equal-width action buttons, [perRow] abreast. Every button gets the width a
 * FULL row would give it; a partial last row keeps that width and is centred under the rows above.
 */
@Composable
fun ActionGrid(
    actions: List<DashboardAction>,
    perRow: Int,
    modifier: Modifier = Modifier,
) {
    val columns = perRow.coerceIn(1, actions.size.coerceAtLeast(1))
    BoxWithConstraints(modifier = modifier.fillMaxWidth()) {
        val buttonWidth = (maxWidth - DashboardDimens.ButtonGap * (columns - 1)) / columns
        Column(
            modifier = Modifier.fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(DashboardDimens.ButtonGap),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            actions.chunked(columns).forEach { rowActions ->
                Row(horizontalArrangement = Arrangement.spacedBy(DashboardDimens.ButtonGap)) {
                    rowActions.forEach { action ->
                        DashboardActionButton(action = action, modifier = Modifier.width(buttonWidth))
                    }
                }
            }
        }
    }
}

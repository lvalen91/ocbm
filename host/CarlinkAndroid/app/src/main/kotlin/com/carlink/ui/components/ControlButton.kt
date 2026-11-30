package com.carlink.ui.components

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.carlink.ui.theme.AutomotiveDimens

/** Visual severity of a [ControlButton]: WARNING = tertiary/amber tonal, DESTRUCTIVE = solid error red. */
enum class ButtonSeverity { WARNING, DESTRUCTIVE }

/** What a [ControlButton] shows: label, leading icon and its colour class. */
@Immutable
data class ControlAction(
    val label: String,
    val icon: ImageVector,
    val severity: ButtonSeverity,
)

/**
 * Action button inside the Settings control popups (carlink_native's `ControlButton`). Swaps its
 * leading icon for a spinner while [isProcessing]; colours come from [ControlAction.severity]:
 * DESTRUCTIVE is a solid error [Button], WARNING a tertiary-container [FilledTonalButton]. Fills the
 * width; the automotive touch height is a MINIMUM, so a label that wraps grows the button instead
 * of clipping.
 */
@Composable
fun ControlButton(
    action: ControlAction,
    enabled: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    isProcessing: Boolean = false,
) {
    val colorScheme = MaterialTheme.colorScheme
    val spinnerColor =
        when (action.severity) {
            ButtonSeverity.DESTRUCTIVE -> colorScheme.onError
            ButtonSeverity.WARNING -> colorScheme.onTertiaryContainer
        }
    val content: @Composable RowScope.() -> Unit = {
        AnimatedContent(
            targetState = isProcessing,
            transitionSpec = { (fadeIn() + scaleIn()).togetherWith(fadeOut() + scaleOut()) },
            label = "iconTransition",
        ) { processing ->
            if (processing) {
                LoadingSpinner(size = 24.dp, color = spinnerColor)
            } else {
                Icon(imageVector = action.icon, contentDescription = action.label, modifier = Modifier.size(24.dp))
            }
        }
        Spacer(modifier = Modifier.width(8.dp))
        Text(
            text = action.label,
            style = MaterialTheme.typography.titleMedium,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f, fill = false),
        )
    }
    val buttonModifier = modifier.fillMaxWidth().heightIn(min = AutomotiveDimens.ButtonMinHeight)
    val padding = PaddingValues(horizontal = 20.dp, vertical = 12.dp)

    when (action.severity) {
        ButtonSeverity.DESTRUCTIVE ->
            Button(
                onClick = onClick,
                enabled = enabled && !isProcessing,
                modifier = buttonModifier,
                colors = ButtonDefaults.buttonColors(containerColor = colorScheme.error, contentColor = colorScheme.onError),
                contentPadding = padding,
                content = content,
            )

        ButtonSeverity.WARNING ->
            FilledTonalButton(
                onClick = onClick,
                enabled = enabled && !isProcessing,
                modifier = buttonModifier,
                colors =
                    ButtonDefaults.filledTonalButtonColors(
                        containerColor = colorScheme.tertiaryContainer,
                        contentColor = colorScheme.onTertiaryContainer,
                    ),
                contentPadding = padding,
                content = content,
            )
    }
}

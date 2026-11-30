package com.carlink.ui.settings

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Remove
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.carlink.ocbm.PixelRect
import com.carlink.ui.theme.AutomotiveDimens
import com.carlink.util.DisplayProfile
import com.carlink.util.Edge
import com.carlink.util.EdgeInsets
import com.carlink.util.SafeAreaMath

/** Fine and coarse steps, both even (every safe-area value must be). */
private const val FINE_STEP = 2
private const val COARSE_STEP = 20

/**
 * The CarPlay safe-area editor: Fullscreen on a non-rectangular panel only (the App Control button
 * exists only then). Drawn 1:1 over the content area the video occupies, so what the user sees IS
 * the panel: the cutout / waterfall bands (red), the detected safe area (dashed) and their own (filled).
 * The control card has no prose: a Fine/Coarse step toggle, a compass pad of +/- per edge with its
 * pixel offset, and
 * Reset / Cancel / Apply & Restart.
 * Every step goes through [SafeAreaMath.step], so an illegal value (odd, outside the panel, below the
 * 800x480 floor) cannot be entered. Apply with the detected values clears the custom one.
 */
@Composable
internal fun SafeAreaEditor(
    profile: DisplayProfile,
    onApply: (EdgeInsets?) -> Unit,
    onDismiss: () -> Unit,
) {
    val panelW = profile.panelWidth
    val panelH = profile.panelHeight
    val detected = profile.detectedSafeAreaInsets
    var insets by remember(profile) { mutableStateOf(profile.safeAreaInsets) }
    var coarse by remember { mutableStateOf(true) }
    val rect = SafeAreaMath.fromInsets(panelW, panelH, insets, detected) ?: profile.detectedSafeArea
    val colors = MaterialTheme.colorScheme

    BackHandler(onBack = onDismiss)

    Box(modifier = Modifier.fillMaxSize()) {
        SafeAreaCanvas(profile, rect, colors.primary)
        Surface(
            modifier = Modifier.align(Alignment.Center).padding(16.dp),
            shape = MaterialTheme.shapes.extraLarge,
            color = colors.surfaceContainerHigh.copy(alpha = 0.94f),
            tonalElevation = 6.dp,
        ) {
            Column(modifier = Modifier.padding(20.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                StepToggle(coarse) { coarse = it }
                Spacer(Modifier.height(16.dp))
                CardinalPad(profile, insets, if (coarse) COARSE_STEP else FINE_STEP) { insets = it }
                Spacer(Modifier.height(20.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    OutlinedButton(onClick = { insets = detected }, enabled = insets != detected) { Text("Reset") }
                    TextButton(onClick = onDismiss) { Text("Cancel") }
                    FilledTonalButton(onClick = { onApply(if (insets == detected) null else insets) }) { Text("Apply & Restart") }
                }
            }
        }
    }
}

/** Fine (2 px) / Coarse (20 px) step size. */
@Composable
private fun StepToggle(
    coarse: Boolean,
    onChange: (Boolean) -> Unit,
) {
    SingleChoiceSegmentedButtonRow {
        SegmentedButton(selected = !coarse, onClick = { onChange(false) }, shape = SegmentedButtonDefaults.itemShape(0, 2)) { Text("Fine") }
        SegmentedButton(selected = coarse, onClick = { onChange(true) }, shape = SegmentedButtonDefaults.itemShape(1, 2)) { Text("Coarse") }
    }
}

/**
 * Four +/- pairs at the compass points of the edge they move: north = top, east = right, south =
 * bottom, west = left, each pair with that edge's offset in pixels between its buttons. "+" sits on the
 * outer side and grows the safe area toward that edge (never past the detected one); "-" sits on the
 * inner side and shrinks it. A button that cannot move is disabled.
 */
@Composable
private fun CardinalPad(
    profile: DisplayProfile,
    insets: EdgeInsets,
    step: Int,
    onChange: (EdgeInsets) -> Unit,
) {
    // "+" lowers the inset (the area grows outward), "-" raises it.
    val pad: @Composable (Edge, Boolean) -> Unit = { edge, grow ->
        val next = SafeAreaMath.step(profile, insets, edge, if (grow) -step else step)
        PadButton(edge, grow, enabled = next != insets) { onChange(next) }
    }
    val value: @Composable (Edge) -> Unit = { edge ->
        Text(
            "${insets.get(edge)} px",
            modifier = Modifier.widthIn(min = 64.dp),
            style = MaterialTheme.typography.titleMedium,
            textAlign = TextAlign.Center,
            maxLines = 1,
        )
    }
    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        pad(Edge.TOP, true)
        value(Edge.TOP)
        pad(Edge.TOP, false)
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            pad(Edge.LEFT, true)
            value(Edge.LEFT)
            pad(Edge.LEFT, false)
            Box(
                modifier =
                    Modifier
                        .padding(horizontal = 10.dp)
                        .size(width = 96.dp, height = 56.dp)
                        .border(2.dp, MaterialTheme.colorScheme.primary, MaterialTheme.shapes.small),
            )
            pad(Edge.RIGHT, false)
            value(Edge.RIGHT)
            pad(Edge.RIGHT, true)
        }
        pad(Edge.BOTTOM, false)
        value(Edge.BOTTOM)
        pad(Edge.BOTTOM, true)
    }
}

@Composable
private fun PadButton(
    edge: Edge,
    grow: Boolean,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    FilledTonalIconButton(onClick = onClick, enabled = enabled, modifier = Modifier.size(AutomotiveDimens.ButtonMinHeight)) {
        Icon(
            imageVector = if (grow) Icons.Default.Add else Icons.Default.Remove,
            contentDescription = "${if (grow) "Grow" else "Shrink"} the safe area at the ${edge.name.lowercase()} edge",
        )
    }
}

/** The panel 1:1 in window pixels: cutout / waterfall bands, the detected safe area (dashed), the edited one (filled). */
@Composable
private fun SafeAreaCanvas(
    profile: DisplayProfile,
    rect: PixelRect,
    accent: Color,
) {
    Canvas(modifier = Modifier.fillMaxSize()) {
        val w = profile.panelWidth
        val h = profile.panelHeight
        drawRect(Color.Black.copy(alpha = 0.88f))
        val o = Offset(profile.barInsets.left.toFloat(), profile.barInsets.top.toFloat())
        drawRect(Color.White.copy(alpha = 0.06f), topLeft = o, size = Size(w.toFloat(), h.toFloat()))
        drawEdgeBands(profile.cutout, o, w, h, Color.Red.copy(alpha = 0.35f))
        drawEdgeBands(profile.waterfall, o, w, h, Color.Red.copy(alpha = 0.25f))
        val r = o + Offset(rect.x.toFloat(), rect.y.toFloat())
        drawRect(accent.copy(alpha = 0.22f), topLeft = r, size = rect.size())
        drawRect(accent, topLeft = r, size = rect.size(), style = Stroke(width = 4f))
        val d = profile.detectedSafeArea
        drawRect(
            Color.White.copy(alpha = 0.8f),
            topLeft = o + Offset(d.x.toFloat(), d.y.toFloat()),
            size = d.size(),
            style = Stroke(width = 3f, pathEffect = PathEffect.dashPathEffect(floatArrayOf(18f, 12f))),
        )
    }
}

private fun PixelRect.size() = Size(width.toFloat(), height.toFloat())

/** Bands along each edge where [b] is non-zero (cutout / waterfall insets of the content area). */
private fun DrawScope.drawEdgeBands(
    b: EdgeInsets,
    o: Offset,
    w: Int,
    h: Int,
    color: Color,
) {
    if (b.left > 0) drawRect(color, topLeft = o, size = Size(b.left.toFloat(), h.toFloat()))
    if (b.top > 0) drawRect(color, topLeft = o, size = Size(w.toFloat(), b.top.toFloat()))
    if (b.right > 0) drawRect(color, topLeft = o + Offset((w - b.right).toFloat(), 0f), size = Size(b.right.toFloat(), h.toFloat()))
    if (b.bottom > 0) drawRect(color, topLeft = o + Offset(0f, (h - b.bottom).toFloat()), size = Size(w.toFloat(), b.bottom.toFloat()))
}

package com.carlink.ui

import androidx.compose.runtime.Immutable
import com.carlink.ui.settings.DisplayMode
import com.carlink.util.EdgeInsets

/**
 * What the dashboard can ask of its host (MainActivity via [CarlinkApp]).
 *
 * @property onReturnToProjection re-show the live projection the dashboard is covering; null when
 *   no video is live behind it (the "Return to CarPlay" button is then absent).
 * @property onDisplayModeSelected persist a new [DisplayMode] and rebuild the session for it now
 *   (Apply & Restart), a live phone session included.
 * @property onSafeAreaApplied save a custom safe area (null = reset to detected) and rebuild the
 *   session now; null when the editor is not offered (not Fullscreen, or a rectangular panel),
 *   which also hides its button.
 */
@Immutable
class SettingsActions(
    val onReturnToProjection: (() -> Unit)?,
    val onDisplayModeSelected: (DisplayMode) -> Unit,
    val onSafeAreaApplied: ((EdgeInsets?) -> Unit)? = null,
)

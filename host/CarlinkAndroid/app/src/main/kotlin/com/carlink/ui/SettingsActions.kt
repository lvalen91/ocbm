package com.carlink.ui

import androidx.compose.runtime.Immutable
import com.carlink.ui.settings.DisplayMode

/**
 * What the dashboard can ask of its host (MainActivity via [CarlinkApp]).
 *
 * @property onReturnToProjection re-show the live projection the dashboard is covering; null when
 *   no video is live behind it (the "Return to CarPlay" button is then absent).
 * @property onDisplayModeSelected persist a new [DisplayMode] and rebuild the session for it — or,
 *   while a phone session owns the box, only persist it ([DisplayModeOutcome.DEFERRED]).
 */
@Immutable
class SettingsActions(
    val onReturnToProjection: (() -> Unit)?,
    val onDisplayModeSelected: (DisplayMode) -> DisplayModeOutcome,
)

/** What happened to a display-mode choice (MacHost's mid-session rule, `OCBMClient.swift`). */
enum class DisplayModeOutcome {
    /** Applied now: the session was rebuilt for the new content area. */
    APPLIED,

    /** Persisted only; applies at the next connection because a phone session is active. */
    DEFERRED,
}

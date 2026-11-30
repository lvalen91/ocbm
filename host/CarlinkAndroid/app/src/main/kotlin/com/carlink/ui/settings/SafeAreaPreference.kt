package com.carlink.ui.settings

import android.content.Context
import com.carlink.util.EdgeInsets

/**
 * The user's own CarPlay safe area, persisted. Offered ONLY in Fullscreen on a panel that reports a
 * cutout, waterfall edges or rounded corners (`MainActivity.customSafeAreaAllowed`): every other
 * display mode uses the detected offsets, because there the visible status bar and dock already
 * decide the edges and a stored offset would fight them.
 *
 * Stored as four insets off the declared panel, TOGETHER WITH that panel's size: a value set for one
 * panel is never applied to another (a different head unit, or a geometry change), it simply reads
 * back as "none" and the detected safe area stands. Clearing it is "Reset to detected".
 *
 * PERSISTENCE CONTRACT: renaming the file or a key orphans every stored value.
 */
class SafeAreaPreference(
    context: Context,
) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    /** The custom insets for a [panelW] x [panelH] panel, or null when none were set for that size. */
    fun get(
        panelW: Int,
        panelH: Int,
    ): EdgeInsets? {
        if (prefs.getInt(KEY_PANEL_W, -1) != panelW || prefs.getInt(KEY_PANEL_H, -1) != panelH) return null
        return EdgeInsets(
            left = prefs.getInt(KEY_LEFT, 0),
            top = prefs.getInt(KEY_TOP, 0),
            right = prefs.getInt(KEY_RIGHT, 0),
            bottom = prefs.getInt(KEY_BOTTOM, 0),
        )
    }

    fun set(
        panelW: Int,
        panelH: Int,
        insets: EdgeInsets,
    ) {
        prefs
            .edit()
            .putInt(KEY_PANEL_W, panelW)
            .putInt(KEY_PANEL_H, panelH)
            .putInt(KEY_LEFT, insets.left)
            .putInt(KEY_TOP, insets.top)
            .putInt(KEY_RIGHT, insets.right)
            .putInt(KEY_BOTTOM, insets.bottom)
            .apply()
    }

    fun clear() {
        prefs.edit().clear().apply()
    }

    private companion object {
        const val PREFS_NAME = "carlink_safe_area"
        const val KEY_PANEL_W = "panel_w"
        const val KEY_PANEL_H = "panel_h"
        const val KEY_LEFT = "left"
        const val KEY_TOP = "top"
        const val KEY_RIGHT = "right"
        const val KEY_BOTTOM = "bottom"
    }
}

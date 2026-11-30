package com.carlink.ui.adaptive

import androidx.compose.foundation.layout.WindowInsets
import com.carlink.util.EdgeInsets

/** Pixel insets as Compose window insets, so a detected safe area pads exactly (no dp round-trip). */
fun EdgeInsets.asWindowInsets(): WindowInsets = WindowInsets(left = left, top = top, right = right, bottom = bottom)

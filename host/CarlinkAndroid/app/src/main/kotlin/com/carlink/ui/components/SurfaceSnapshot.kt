package com.carlink.ui.components

import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import com.carlink.logging.logDebug
import com.carlink.logging.logWarn
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume

/**
 * Downscale factor applied when snapshotting the video surface for the settings backdrop.
 *
 * 8x (2400x960 -> 300x120, ~144 KB ARGB) does two jobs: it keeps the PixelCopy cheap, and —
 * because the bitmap is later drawn back at full size with bilinear filtering — it already
 * reads as a soft blur on its own. `Modifier.blur` (RenderEffect) adds the
 * real blur on top; the downscale keeps the copy cheap enough to run on every Settings open.
 */
const val SURFACE_SNAPSHOT_DOWNSCALE: Int = 8

/**
 * Capture one frame of [state]'s video [android.view.Surface] via [PixelCopy] as a downscaled
 * [ImageBitmap], or null if the surface isn't ready, the copy fails, or the surface has no
 * buffer yet (PixelCopy.ERROR_SOURCE_NO_DATA — e.g. STREAMING state reached but no frame
 * decoded yet). Suspends until PixelCopy's async completion.
 *
 * Why a snapshot instead of blurring the live view: the video is a SurfaceView on an HWC
 * overlay plane; Compose's `Modifier.blur` (RenderEffect) only affects content drawn by the
 * app's own render thread, so it can't touch the overlay. A static bitmap drawn by Compose
 * CAN be blurred — and a frozen frame is also what the user expects a "paused behind
 * settings" backdrop to look like. Ported from carlink_native (which took it from
 * carlink_native_personal, verified there on real hardware).
 *
 * Failed captures recycle their bitmap immediately instead of leaving a multi-MB object for GC.
 */
suspend fun captureSurfaceBitmap(
    state: VideoSurfaceState,
    sourceRect: Rect? = null,
): ImageBitmap? {
    val surface = state.surface ?: return null
    val w = (sourceRect?.width() ?: state.width) / SURFACE_SNAPSHOT_DOWNSCALE
    val h = (sourceRect?.height() ?: state.height) / SURFACE_SNAPSHOT_DOWNSCALE
    if (w <= 0 || h <= 0 || !surface.isValid) return null
    val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
    val result =
        suspendCancellableCoroutine { cont ->
            try {
                PixelCopy.request(
                    surface,
                    sourceRect,
                    bitmap,
                    { code -> if (cont.isActive) cont.resume(code) },
                    Handler(Looper.getMainLooper()),
                )
            } catch (e: IllegalArgumentException) {
                // Surface not backed by a usable buffer (rare race when the overlay opens
                // right as the surface is torn down) — degrade to no backdrop, never crash.
                logWarn("[SNAPSHOT] PixelCopy rejected surface: ${e.message}", tag = "UI")
                if (cont.isActive) cont.resume(PixelCopy.ERROR_SOURCE_INVALID)
            }
        }
    if (result != PixelCopy.SUCCESS) {
        logDebug("[SNAPSHOT] PixelCopy failed: code=$result (${w}x$h)", tag = "UI")
        bitmap.recycle()
        return null
    }
    logDebug("[SNAPSHOT] Captured ${w}x$h backdrop", tag = "UI")
    return bitmap.asImageBitmap()
}

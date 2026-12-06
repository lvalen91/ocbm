package com.carlink.aa

import android.media.AudioAttributes
import com.carlink.ocbm.PixelRect
import com.carlink.util.EdgeInsets

/**
 * What this head unit tells Android Auto about itself — the AA projection of the same panel facts the
 * CarPlay config is rendered from. Port of the macOS host's `AA/AACapability.swift` without its `AA_*`
 * bench levers (Android has no process environment to read them from).
 *
 * AA takes a resolution ENUM, not free pixels, so an arbitrary panel is expressed as the smallest tier
 * whose panel-aspect fit contains it, plus `width_margin`/`height_margin`: gearhead lays its UI out in
 * `codec size − margins` (split evenly), the head unit crops the margins and scales the visible rect to
 * the panel, and touch is sent in VISIBLE coordinates (docs/androidauto/01_SESSION_AND_AV.md, T4).
 */
@Suppress("LongParameterList") // the panel facts the SD response needs, as plain values
class AaCapability(
    val video: VideoMode,
    val contentInsets: EdgeInsets,
    dpi: Int,
    val name: String,
    val nightMode: Boolean,
    val driverSeat: DriverSeat,
) {
    /** gal `VideoCodecResolutionType`. */
    enum class Resolution(
        val wire: Int,
        val w: Int,
        val h: Int,
    ) {
        R800X480(1, 800, 480),
        R1280X720(2, 1280, 720),
        R1920X1080(3, 1920, 1080),
        R2560X1440(4, 2560, 1440),
        R3840X2160(5, 3840, 2160),
        P720X1280(6, 720, 1280),
        P1080X1920(7, 1080, 1920),
        P1440X2560(8, 1440, 2560),
        P2160X3840(9, 2160, 3840),
        ;

        /** gearhead caps H.264 at 1080p in either orientation: tiers 4/5/8/9 must be declared H.265. */
        val needsHevc: Boolean get() = wire == 4 || wire == 5 || wire == 8 || wire == 9

        companion object {
            private val LANDSCAPE = listOf(R3840X2160, R2560X1440, R1920X1080, R1280X720, R800X480)
            private val PORTRAIT = listOf(P2160X3840, P1440X2560, P1080X1920, P720X1280)

            fun candidates(portrait: Boolean): List<Resolution> = if (portrait) PORTRAIT else LANDSCAPE
        }
    }

    /** gal `VideoFrameRateType`: only these two exist. */
    enum class FrameRate(
        val wire: Int,
        val fps: Int,
    ) {
        FPS60(1, 60),
        FPS30(2, 30),
    }

    enum class DriverSeat(
        val wire: Long,
    ) {
        // gal DriverPosition: 1 = RIGHT and 2 = LEFT device-verified (the app rail follows); 3 = CENTER unverified.
        LEFT(2),
        RIGHT(1),
        CENTER(3),
    }

    /** aasdk `ButtonCode` — the keys declared in the input service, and therefore the only ones we may send. */
    enum class Key(
        val code: Int,
    ) {
        MICROPHONE2(0x01),
        MENU(0x02),
        HOME(0x03),
        BACK(0x04),
        PHONE(0x05),
        CALL_END(0x06),
        DPAD_UP(0x13),
        DPAD_DOWN(0x14),
        DPAD_LEFT(0x15),
        DPAD_RIGHT(0x16),
        DPAD_CENTER(0x17),

        /** MICROPHONE_1: the mic button, what actually triggers the Assistant. */
        MICROPHONE1(0x54),
        MEDIA_PLAY_PAUSE(0x55),
        MEDIA_NEXT(0x57),
        MEDIA_PREVIOUS(0x58),
        MEDIA_PLAY(0x7E),
        MEDIA_PAUSE(0x7F),
        SCROLL_WHEEL(65536),
    }

    /**
     * One AA audio sink: what we DECLARE and therefore must PLAY — one table for both, so a declared
     * format and a played format cannot drift apart. [usage] is the AAOS bus the sink plays on.
     */
    data class AudioSink(
        val channel: Int,
        val streamType: Int,
        val rate: Int,
        val channels: Int,
        val usage: Int,
        val label: String,
    )

    data class MicSource(
        val rate: Int = 16000,
        val channels: Int = 1,
    )

    data class VideoMode(
        val resolution: Resolution,
        val frameRate: FrameRate,
        val visibleWidth: Int,
        val visibleHeight: Int,
        val decoder: String,
    ) {
        /** The safe rectangle is relative to the projection panel after system bars were removed.
         * AA consumes inset distances inside its visible video area. Round inward at every edge.
         */
        fun contentInsets(
            panelWidth: Int,
            panelHeight: Int,
            safe: PixelRect,
        ): EdgeInsets {
            fun inset(
                edge: Int,
                visible: Int,
                panel: Int,
            ) = ((edge.toLong() * visible + panel - 1) / panel).toInt()
            return EdgeInsets(
                left = inset(safe.x, visibleWidth, panelWidth),
                top = inset(safe.y, visibleHeight, panelHeight),
                right = inset(panelWidth - safe.x - safe.width, visibleWidth, panelWidth),
                bottom = inset(panelHeight - safe.y - safe.height, visibleHeight, panelHeight),
            )
        }
    }

    val resolution get() = video.resolution
    val frameRate get() = video.frameRate
    val visibleWidth get() = video.visibleWidth
    val visibleHeight get() = video.visibleHeight
    val marginWidth: Int get() = resolution.w - visibleWidth
    val marginHeight: Int get() = resolution.h - visibleHeight
    val hasMargins: Boolean get() = marginWidth > 0 || marginHeight > 0

    /** Touch is sent relative to the visible rect (gearhead adds dispLeft/dispTop itself). */
    val touchWidth: Int get() = visibleWidth
    val touchHeight: Int get() = visibleHeight
    val density = dpi.coerceIn(80, 640)
    val videoCodecHevc get() = resolution.needsHevc
    val driverPosition: Long get() = driverSeat.wire

    /** Guidance/system at 48 kHz: the reference 16 kHz made prompts sound call-like (owner-confirmed, macOS). */
    val audioSinks: List<AudioSink> =
        listOf(
            AudioSink(AaWire.CH_MEDIA_AUDIO, 3, 48000, 2, AudioAttributes.USAGE_MEDIA, "media"),
            AudioSink(AaWire.CH_GUIDANCE_AUDIO, 1, 48000, 1, AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE, "guidance"),
            AudioSink(AaWire.CH_SYSTEM_AUDIO, 2, 48000, 1, AudioAttributes.USAGE_ASSISTANT, "system"),
        )

    fun audioSink(channel: Int): AudioSink? = audioSinks.firstOrNull { it.channel == channel }

    /** The `driving_status` bits sent when driving: no keyboard, no config, limited message length (26). */
    val drivingMask: Long = 2L or 8L or 16L

    companion object {
        val MIC = MicSource()

        /** Smallest decodable tier that covers the panel. Otherwise upscale the largest usable
         * visible rectangle. Probe the whole encoded frame at its actual frame rate.
         */
        fun selectVideo(
            width: Int,
            height: Int,
            maxFps: Int,
            decoderFor: (Resolution, FrameRate) -> String?,
        ): VideoMode? {
            require(width > 0 && height > 0)
            var largest: VideoMode? = null
            for (tier in Resolution.candidates(height > width).asReversed()) {
                val w = minOf(tier.w.toLong(), tier.h.toLong() * width / height).toInt() and -2
                val h = minOf(tier.h.toLong(), tier.w.toLong() * height / width).toInt() and -2
                val rates = if (maxFps >= 60) FrameRate.entries else listOf(FrameRate.FPS30)
                val mode =
                    rates.firstNotNullOfOrNull { rate ->
                        decoderFor(tier, rate)?.let { VideoMode(tier, rate, w, h, it) }
                    } ?: continue
                if (w >= (width and -2) && h >= (height and -2)) return mode
                largest = mode
            }
            return largest
        }
    }
}

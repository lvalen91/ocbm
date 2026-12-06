package com.carlink.aa

import com.carlink.ocbm.PixelRect
import com.carlink.util.EdgeInsets
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AaWireTest {
    private fun geometry(
        width: Int,
        height: Int,
        allowHevc: Boolean,
    ): Triple<AaCapability.Resolution, Int, Int> {
        val mode =
            requireNotNull(
                AaCapability.selectVideo(width, height, 60) { tier, _ ->
                    if (tier.needsHevc && !allowHevc) null else "decoder"
                },
            )
        return Triple(mode.resolution, mode.visibleWidth, mode.visibleHeight)
    }

    @Test
    fun `GM cutout insets use visible video pixels and preserve the codec margins`() {
        val video = requireNotNull(AaCapability.selectVideo(2914, 968, 60) { tier, _ -> if (tier.needsHevc) null else "avc" })
        val edges = video.contentInsets(2914, 968, PixelRect(0, 2, 2628, 966))
        assertEquals(EdgeInsets(left = 0, top = 2, right = 189, bottom = 0), edges)
        val cap = AaCapability(video, edges, 200, "HU", false, AaCapability.DriverSeat.LEFT)
        val config = AaWire.videoConfiguration(cap).bytes()
        assertEquals(444L, AaWire.fieldVarint(config, 4))
        // VideoConfiguration field 11 > UiConfig field 2 > top, bottom, left, right.
        val suffix =
            byteArrayOf(
                0x5A,
                23,
                10,
                10,
                8,
                0xDE.toByte(),
                1,
                16,
                0xDE.toByte(),
                1,
                24,
                0,
                32,
                0,
                0x12,
                9,
                8,
                2,
                16,
                0,
                24,
                0,
                32,
                0xBD.toByte(),
                1,
            )
        assertArrayEquals(suffix, config.takeLast(suffix.size).toByteArray())
        assertEquals(EdgeInsets.NONE, video.contentInsets(2914, 968, PixelRect(0, 0, 2914, 968)))
    }

    @Test
    fun `4K panel retains 1440p HEVC when only that tier is decodable at 30 fps`() {
        val mode =
            AaCapability.selectVideo(2914, 968, 60) { tier, rate ->
                when {
                    tier == AaCapability.Resolution.R2560X1440 && rate == AaCapability.FrameRate.FPS30 -> "hevc"
                    !tier.needsHevc -> "avc"
                    else -> null
                }
            }
        assertEquals(AaCapability.VideoMode(AaCapability.Resolution.R2560X1440, AaCapability.FrameRate.FPS30, 2560, 850, "hevc"), mode)
        assertNull(AaCapability.selectVideo(1280, 720, 60) { _, _ -> null })
    }

    @Test
    fun `varint and field encode like protobuf`() {
        // field 1, varint 300 -> 08 ac 02
        assertArrayEquals(byteArrayOf(0x08, 0xAC.toByte(), 0x02), AaWire.Proto().field(1, 300).bytes())
        // field 2, bytes "hi" -> 12 02 68 69
        assertArrayEquals(byteArrayOf(0x12, 0x02, 0x68, 0x69), AaWire.Proto().field(2, "hi").bytes())
    }

    @Test
    fun `fieldVarint finds a field past length-delimited ones and rejects malformed bodies`() {
        val body =
            AaWire
                .Proto()
                .field(2, "skip me")
                .field(1, 42)
                .bytes()
        assertEquals(42L, AaWire.fieldVarint(body, 1))
        assertNull(AaWire.fieldVarint(body, 3))
        // A length that runs past the buffer is malformed: null, never a crash.
        assertNull(AaWire.fieldVarint(byteArrayOf(0x12, 0x7F, 0x00), 1))
    }

    @Test
    fun `media config is READY with a 64-frame window and one configuration index`() {
        assertArrayEquals(byteArrayOf(0x08, 0x02, 0x10, 0x40, 0x18, 0x00), AaWire.mediaConfigReady())
    }

    @Test
    fun `bulk frame header carries channel, flags and big-endian length`() {
        val f = AaWire.encodeFrame(3, encrypted = true, control = true, payload = ByteArray(300))
        assertEquals(3, f[0].toInt())
        assertEquals(AaWire.FT_BULK or AaWire.ENC_ENCRYPTED or AaWire.MT_CONTROL, f[1].toInt())
        assertEquals(300, ((f[2].toInt() and 0xFF) shl 8) or (f[3].toInt() and 0xFF))
        assertEquals(304, f.size)
    }

    @Test
    fun `a non-tier panel declares the device-proven tier and margins`() {
        // docs/androidauto/01_SESSION_AND_AV.md T4: panel 2400x960 -> 2560x1440 (H.265) with height_margin 416,
        // the phone answering dispWidth=2560 dispHeight=1024.
        val (tier, w, h) = geometry(2400, 960, allowHevc = true)
        assertEquals(AaCapability.Resolution.R2560X1440, tier)
        assertEquals(2560, w)
        assertEquals(1024, h)
        assertTrue(tier.needsHevc)
    }

    @Test
    fun `without HEVC the tier is clamped to 1080p and the visible rect keeps the panel aspect`() {
        // This VM's GM panel: 2992x1130 has no hardware H.265, so 1920x1080 with a 1920x724 visible rect.
        val (tier, w, h) = geometry(2992, 1130, allowHevc = false)
        assertEquals(AaCapability.Resolution.R1920X1080, tier)
        assertEquals(1920, w)
        assertEquals(724, h)
    }

    @Test
    fun `an exact tier declares no margins`() {
        val (tier, w, h) = geometry(1280, 720, allowHevc = false)
        assertEquals(AaCapability.Resolution.R1280X720, tier)
        assertEquals(1280 to 720, w to h)
    }
}

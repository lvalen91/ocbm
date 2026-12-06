package com.carlink.av

import android.media.MediaCodec
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadow.api.Shadow
import java.nio.ByteBuffer

@RunWith(RobolectricTestRunner::class)
@Config(shadows = [MediaCodecAacDecoderTest.BusyCodec::class])
class MediaCodecAacDecoderTest {
    @Implements(MediaCodec::class)
    class BusyCodec {
        var busyWaits = 3
        var waits = 0
        var heldOutput = false
        var outputPending = false
        var outputBytes = byteArrayOf(0, 41, 42)
        val input = ByteBuffer.allocate(32)
        val submitted = mutableListOf<ByteArray>()

        @Implementation
        fun dequeueInputBuffer(timeoutUs: Long): Int {
            check(timeoutUs in 1..5_000)
            return if (waits++ < busyWaits) MediaCodec.INFO_TRY_AGAIN_LATER else 0
        }

        @Implementation
        fun getInputBuffer(index: Int): ByteBuffer = input

        @Implementation
        fun queueInputBuffer(
            index: Int,
            offset: Int,
            size: Int,
            timeUs: Long,
            flags: Int,
        ) {
            submitted.add(input.array().copyOfRange(offset, offset + size))
            outputPending = true
        }

        @Implementation
        fun dequeueOutputBuffer(
            info: MediaCodec.BufferInfo,
            timeoutUs: Long,
        ): Int {
            check(!heldOutput)
            if (!outputPending) return MediaCodec.INFO_TRY_AGAIN_LATER
            outputPending = false
            heldOutput = true
            info.set(1, 2, 0, 0)
            return 1
        }

        @Implementation
        fun getOutputBuffer(index: Int): ByteBuffer = ByteBuffer.wrap(outputBytes)

        @Implementation
        fun releaseOutputBuffer(
            index: Int,
            render: Boolean,
        ) {
            check(heldOutput)
            heldOutput = false
        }
    }

    private val codec = Shadow.newInstanceOf(MediaCodec::class.java)
    private val busy: BusyCodec = Shadow.extract(codec)

    @Test
    fun `media keeps the same AU across transient stalls and returns output before the track write`() {
        val decoder = MediaCodecAacDecoder(codec, "test", MediaCodecAacDecoder.MEDIA_INPUT_ATTEMPTS)
        val au = byteArrayOf(9, 1, 2, 8)
        var writes = 0
        decoder.decode(au, 1, 2) { pcm, off, len ->
            assertFalse(busy.heldOutput)
            assertArrayEquals(byteArrayOf(41, 42), pcm.copyOfRange(off, off + len))
            writes++
        }
        assertEquals(1, writes)
        assertEquals(4, busy.waits)
        assertArrayEquals(byteArrayOf(1, 2), busy.submitted.single())
        assertEquals(0L, decoder.droppedAus)
    }

    @Test
    fun `a failed PCM copy still returns the codec output slot`() {
        busy.busyWaits = 0
        busy.outputBytes = byteArrayOf(0)
        val decoder = MediaCodecAacDecoder(codec, "test")
        assertThrows(java.nio.BufferUnderflowException::class.java) {
            decoder.decode(byteArrayOf(1), 0, 1) { _, _, _ -> error("unexpected PCM") }
        }
        assertFalse(busy.heldOutput)
    }

    @Test
    fun `a wedged media codec eventually drops once and voice retains its shorter budget`() {
        busy.busyWaits = Int.MAX_VALUE
        for (attempts in listOf(MediaCodecAacDecoder.MEDIA_INPUT_ATTEMPTS, MediaCodecAacDecoder.VOICE_INPUT_ATTEMPTS)) {
            busy.waits = 0
            val decoder = MediaCodecAacDecoder(codec, "test", attempts)
            decoder.decode(byteArrayOf(1), 0, 1) { _, _, _ -> error("unexpected output") }
            assertEquals(attempts, busy.waits)
            assertEquals(1L, decoder.droppedAus)
        }
    }

    @Test
    fun `stop during an input wait cancels retry without counting a dropped packet`() {
        val decoder = MediaCodecAacDecoder(codec, "test", MediaCodecAacDecoder.MEDIA_INPUT_ATTEMPTS) { busy.waits == 0 }
        decoder.decode(byteArrayOf(1), 0, 1) { _, _, _ -> error("unexpected output") }
        assertEquals(1, busy.waits)
        assertEquals(0L, decoder.droppedAus)
    }
}

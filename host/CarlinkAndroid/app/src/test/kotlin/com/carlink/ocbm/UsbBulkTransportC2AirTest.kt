package com.carlink.ocbm

import com.carlink.protocol.KnownDevices
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** C2Air identity and its paced OUT chunking, matching host/MacHost and ocbm-host (511-byte packets). */
class UsbBulkTransportC2AirTest {
    @Test
    fun `claims the CCPA and the C2Air OCBM identities only`() {
        assertTrue(UsbBulkTransport.isOcbmAccessory(0x1314, 0x2d00))
        assertTrue(UsbBulkTransport.isOcbmAccessory(0x1f3a, 0xace2))
        assertFalse(UsbBulkTransport.isOcbmAccessory(0x1f3a, 0xefe8)) // Allwinner FEL
        assertFalse(UsbBulkTransport.isOcbmAccessory(0x0525, 0xa4a1)) // C2Air NCM maintenance
        assertTrue(KnownDevices.isKnownDevice(0x1f3a, 0xace2))
    }

    @Test
    fun `C2Air frames above one short packet go out in 511-byte chunks`() {
        val size = 36_312
        var off = 0
        val chunks = mutableListOf<Int>()
        while (off < size) {
            val n = UsbBulkTransport.outChunkLen(paceC2Air = true, frameSize = size, remaining = size - off)
            chunks += n
            off += n
        }
        assertEquals(size, chunks.sum())
        assertTrue(chunks.dropLast(1).all { it == 511 })
        assertEquals(size % 511, chunks.last())
    }

    @Test
    fun `small C2Air frames and all CCPA frames are not split`() {
        assertEquals(511, UsbBulkTransport.outChunkLen(paceC2Air = true, frameSize = 511, remaining = 511))
        assertEquals(16_384, UsbBulkTransport.outChunkLen(paceC2Air = false, frameSize = 36_312, remaining = 36_312))
    }
}

package zeno.gmccpa.ocbm

import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OcbmClientMfiTest {
    private val transport = FakeTransport()
    private var client: OcbmClient? = null

    private fun ctrl(vararg payload: Byte) =
        transport.feed(Framing.frame(Ocbm.CH_CTRL, Ocbm.F_BOTH, 0, payload))

    private fun mfiResponse(length: Int, tag: Byte? = null) {
        val payload = ByteArray(Mfi.HDR_LEN + length + if (tag == null) 0 else 1)
        payload[1] = (length shr 8).toByte()
        payload[2] = length.toByte()
        if (tag != null) payload[payload.lastIndex] = tag
        transport.feed(Framing.frame(Ocbm.CH_MFI, Ocbm.F_BOTH, 0, payload))
    }

    private fun link(caps: Int, testSigner: Boolean = false): OcbmClient {
        transport.writeHook = { frame ->
            val body = Ocbm.HDR_LEN
            when (frame[8].toInt()) {
                Ocbm.CH_CTRL -> when (frame[body]) {
                    Ocbm.CT_HELLO -> ctrl(Ocbm.CT_HELLO_ACK, 1, caps.toByte(), 0, 0, 0, Ocbm.MODE_PROJECTION)
                    Ocbm.CT_SETTIME -> ctrl(Ocbm.CT_SETTIME, *ByteArray(9))
                    else -> Unit
                }
                Ocbm.CH_MFI -> when (frame[body]) {
                    Mfi.OP_COPY_CERTIFICATE -> mfiResponse(415, frame.last())
                    Mfi.OP_CREATE_SIGNATURE -> {
                        val digestLength = frame[body + 2].toInt()
                        // A stale untagged RSA response must not be mistaken for an AuthV3 reply.
                        if (digestLength == 32) mfiResponse(128)
                        mfiResponse(requireNotNull(Mfi.signatureLength(digestLength)), frame.last())
                    }
                    else -> Unit
                }
                else -> Unit
            }
        }
        return OcbmClient(transport, zeno.gmccpa.ProbeLog.silent(), 1, trace = false,
            monoMs = { System.nanoTime() / 1_000_000L }, boxAuthV3 = testSigner).also {
            client = it
            transport.start()
            it.start()
            assertTrue(it.hello(500))
        }
    }

    @After fun close() { client?.stop() }

    @Test fun hardwareRelayAcceptsBothDigestShapes() {
        val c = link(Ocbm.CAP_MFI)
        assertArrayEquals(ByteArray(128), c.mfiSign(ByteArray(20), 500)?.payload)
        assertArrayEquals(ByteArray(64), c.mfiSign(ByteArray(32), 500)?.payload)
        assertFalse(c.mfiSign(ByteArray(21), 500)!!.ok)
    }

    @Test fun hardwareSelectionOnSignerCapableBoxWaitsForItsOwnSubscription() {
        val c = link(Ocbm.CAP_MFI or Ocbm.CAP_MFI_TEST_SIGNER)
        assertNull(c.mfiCertificate(500))
        assertTrue(c.subscribe(SubscribeConfig.build("TestNet", "test-pass-1")))
        assertArrayEquals(ByteArray(128), c.mfiSign(ByteArray(20), 500)?.payload)
    }

    @Test fun testSignerRequiresCapabilityAndSubscriptionAndInvalidatesCacheOnLoss() {
        val c = link(Ocbm.CAP_MFI_TEST_SIGNER, testSigner = true)
        assertNull(c.mfiCertificate(500))
        assertTrue(c.subscribe(SubscribeConfig.build("TestNet", "test-pass-1", boxAuthV3 = true)))
        assertArrayEquals(ByteArray(415), c.mfiCertificate(500)?.payload)
        assertArrayEquals(ByteArray(415), c.cachedCertificate())
        assertArrayEquals(ByteArray(64), c.mfiSign(ByteArray(32), 500)?.payload)
        assertFalse(c.mfiSign(ByteArray(20), 500)!!.ok)
        ctrl(Ocbm.CT_SESSION_EVENT, Ocbm.SEV_HOST_GONE)
        assertNull(c.cachedCertificate())
        assertNull(c.mfiSign(ByteArray(32), 500))
    }

    @Test fun testSignerDoesNotFallBackToHardwareWhenCapabilityIsMissing() {
        val c = link(Ocbm.CAP_MFI, testSigner = true)
        assertFalse(c.subscribe(SubscribeConfig.build("TestNet", "test-pass-1", boxAuthV3 = true)))
        assertFalse(c.subscribed)
        assertNull(c.mfiCertificate(500))
        assertFalse(transport.attempts.any {
            it[8].toInt() == Ocbm.CH_MFI ||
                (it[8].toInt() == Ocbm.CH_CTRL && it[Ocbm.HDR_LEN] == Ocbm.CT_SUBSCRIBE)
        })
    }
}

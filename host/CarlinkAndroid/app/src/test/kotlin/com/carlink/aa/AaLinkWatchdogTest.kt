package com.carlink.aa

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.TimeUnit

/** [AaLinkWatchdog] on an injected clock: transitions only, any byte counts, time before arm() never counts. */
class AaLinkWatchdogTest {
    private var nowNs = 1_000_000_000L
    private val thresholdMs = AaLinkWatchdog.STALE_AFTER_MS
    private val w = AaLinkWatchdog(clock = { nowNs })

    private fun advanceMs(ms: Long) {
        nowNs += TimeUnit.MILLISECONDS.toNanos(ms)
    }

    @Test
    fun `the default threshold is three seconds`() {
        assertEquals(3_000L, AaLinkWatchdog.STALE_AFTER_MS)
    }

    @Test
    fun `a disarmed watchdog never reports`() {
        advanceMs(60_000)
        assertNull(w.poll())
        assertFalse(w.isStale)
    }

    @Test
    fun `silence shorter than the threshold is not stale`() {
        w.arm()
        advanceMs(thresholdMs - 1)
        assertNull(w.poll())
        assertFalse(w.isStale)
    }

    @Test
    fun `silence for the threshold reports stale exactly once`() {
        w.arm()
        advanceMs(thresholdMs)
        assertEquals(true, w.poll())
        assertTrue(w.isStale)
        advanceMs(10_000)
        assertNull(w.poll())
        assertTrue(w.isStale)
    }

    @Test
    fun `any inbound bytes clear the stale state exactly once`() {
        w.arm()
        advanceMs(thresholdMs + 500)
        assertEquals(true, w.poll())
        w.onRx()
        assertEquals(false, w.poll())
        assertFalse(w.isStale)
        advanceMs(100)
        assertNull(w.poll())
    }

    @Test
    fun `the handshake gap before arm does not count`() {
        // The wireless VERSION_RESPONSE took 1.9 s in the GM VM log; arm() runs after the handshake.
        advanceMs(10_000)
        w.arm()
        advanceMs(thresholdMs - 1)
        assertNull(w.poll())
    }

    @Test
    fun `a static screen with pings only is never stale`() {
        // No video at all for a minute; the phone's ~1 Hz PING_REQUEST is the only traffic.
        w.arm()
        repeat(60) {
            advanceMs(1_000)
            w.onRx()
            assertNull(w.poll())
        }
        assertFalse(w.isStale)
    }

    @Test
    fun `sparse video alone at one frame per two seconds is never stale`() {
        w.arm()
        repeat(30) {
            advanceMs(2_000)
            w.onRx()
            assertNull(w.poll())
        }
        assertFalse(w.isStale)
    }

    @Test
    fun `polling between sparse frames does not report stale`() {
        w.arm()
        repeat(10) {
            repeat(7) {
                advanceMs(AaLinkWatchdog.POLL_MS)
                assertNull(w.poll())
            }
            advanceMs(AaLinkWatchdog.POLL_MS)
            w.onRx()
        }
    }

    @Test
    fun `phone loss is reported within one poll period after the threshold`() {
        w.arm()
        w.onRx()
        var reportedAtMs = -1L
        var elapsed = 0L
        while (reportedAtMs < 0 && elapsed < 10_000) {
            advanceMs(AaLinkWatchdog.POLL_MS)
            elapsed += AaLinkWatchdog.POLL_MS
            if (w.poll() == true) reportedAtMs = elapsed
        }
        assertTrue(reportedAtMs in thresholdMs..(thresholdMs + AaLinkWatchdog.POLL_MS))
    }

    @Test
    fun `disarm clears a stale state and reports that it did`() {
        w.arm()
        advanceMs(thresholdMs)
        assertEquals(true, w.poll())
        assertTrue(w.disarm())
        assertFalse(w.isStale)
        assertNull(w.poll())
        assertFalse(w.disarm())
    }

    @Test
    fun `re-arming starts fresh`() {
        w.arm()
        advanceMs(thresholdMs)
        assertEquals(true, w.poll())
        w.arm()
        assertFalse(w.isStale)
        advanceMs(thresholdMs - 1)
        assertNull(w.poll())
        advanceMs(1)
        assertEquals(true, w.poll())
    }

    @Test
    fun `a custom threshold is honoured`() {
        val fast = AaLinkWatchdog(thresholdNs = TimeUnit.MILLISECONDS.toNanos(500), clock = { nowNs })
        fast.arm()
        advanceMs(499)
        assertNull(fast.poll())
        advanceMs(1)
        assertEquals(true, fast.poll())
    }
}

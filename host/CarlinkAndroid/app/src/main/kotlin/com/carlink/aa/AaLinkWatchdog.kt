package com.carlink.aa

import java.util.concurrent.TimeUnit

/**
 * Staleness of the AA byte stream (CH_IP box->host): stale when no inbound bytes of any kind arrived for
 * [thresholdNs] while armed. Any byte counts — video, audio, the phone's PING_REQUEST, control traffic —
 * so a static screen with a low video frame rate is not stale while the link is alive.
 *
 * [onRx] is the read-thread hot path (one volatile write). [poll] is called periodically by one watcher
 * thread and reports transitions only. The hard session end stays with `AaOcbmTransport.READ_STALL_S`.
 */
class AaLinkWatchdog(
    private val thresholdNs: Long = TimeUnit.MILLISECONDS.toNanos(STALE_AFTER_MS),
    private val clock: () -> Long = System::nanoTime,
) {
    @Volatile private var lastRxNs = 0L
    private var armed = false
    private var stale = false

    val isStale: Boolean
        @Synchronized get() = stale

    /** Start timing from now (session ready). Time before this call never counts. */
    @Synchronized
    fun arm() {
        lastRxNs = clock()
        stale = false
        armed = true
    }

    /** Stop timing. True when this cleared a stale state. */
    @Synchronized
    fun disarm(): Boolean {
        val was = stale
        armed = false
        stale = false
        return was
    }

    /** Inbound bytes arrived. Any thread. */
    fun onRx() {
        lastRxNs = clock()
    }

    /** The new state on a transition (true = became stale, false = data resumed), null when unchanged or disarmed. */
    @Synchronized
    fun poll(): Boolean? {
        if (!armed) return null
        val now = clock() - lastRxNs >= thresholdNs
        if (now == stale) return null
        stale = now
        return now
    }

    companion object {
        /**
         * No inbound bytes for this long hides the last frame. Basis (GM VM log 2026-12-06, protocol 6.2,
         * media acks off): on a static screen the host's AA tx grew by a constant 380 B per 10 s, i.e.
         * ten 38-byte encrypted PING_RESPONSE frames, so the phone's PING_REQUEST cadence was ~1 Hz; video
         * was ~1 frame per 2 s. The cadence is the phone's own (this host sends no ping configuration).
         */
        const val STALE_AFTER_MS = 3_000L

        /** Watcher poll period; bounds both detection and recovery latency beyond the threshold. */
        const val POLL_MS = 250L
    }
}

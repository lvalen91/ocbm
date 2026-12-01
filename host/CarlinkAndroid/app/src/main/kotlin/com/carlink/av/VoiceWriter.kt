package com.carlink.av

import android.media.AudioTrack

/**
 * One voice sink's playout: a bounded PCM queue drained by its own URGENT_AUDIO thread with BLOCKING
 * writes, so no voice audio is dropped for being early, and one stream's decoder setup (a nav prompt
 * rebuilding its sink) can no longer stall another stream's playback.
 *
 * Ported from the other hosts (2026-11-30): gm_ccpa runs one URGENT_AUDIO worker per purpose and
 * primes each device buffer with silence (`PurposeEngine`, `VoiceLatency`); carlink_native retries
 * the residual instead of dropping it (`DualStreamAudioManager`); MacHost caps its voice queue at
 * 250 ms. The previous code wrote non-blocking from the shared consume thread and discarded whatever
 * did not fit — the clipped voice measured on the AAOS emulator.
 *
 * The track's only writer is this thread (the Siri keep-alive goes through [offerSilence]).
 */
internal class VoiceWriter(
    private val track: AudioTrack,
    rate: Int,
    channels: Int,
    label: String,
) {
    private val bytesPerMs = rate * maxOf(channels, 1) * 2 / 1000
    private val maxQueuedBytes = bytesPerMs * MAX_QUEUE_MS
    private val queue = ArrayDeque<ByteArray>()
    private var queuedBytes = 0
    private val lock = Object()

    @Volatile private var stopping = false

    /** True once a write failed (dead track): the owner releases and rebuilds the sink. */
    @Volatile var dead = false
        private set

    /** Chunks discarded because the queue exceeded [MAX_QUEUE_MS] (oldest first). */
    @Volatile var trimmed = 0L
        private set

    private val thread =
        Thread({ run() }, "cp-voice-$label").apply {
            isDaemon = true
            start()
        }

    val isIdle: Boolean get() = synchronized(lock) { queuedBytes == 0 }

    /** Queue a COPY of [len] bytes (decoder output buffers are reused). */
    fun offer(
        pcm: ByteArray,
        off: Int,
        len: Int,
    ) {
        if (len <= 0 || stopping) return
        enqueue(pcm.copyOfRange(off, off + len))
    }

    /** Queue [ms] of silence (the Siri keep-alive), only when nothing real is waiting. */
    fun offerSilence(ms: Long) {
        if (stopping) return
        synchronized(lock) { if (queuedBytes > 0) return }
        enqueue(ByteArray(((bytesPerMs * ms).toInt() / FRAME_ALIGN) * FRAME_ALIGN))
    }

    private fun enqueue(b: ByteArray) {
        synchronized(lock) {
            queue.addLast(b)
            queuedBytes += b.size
            // Bound the latency: a burst beyond MAX_QUEUE_MS drops the OLDEST audio (gm_ccpa
            // "Discard Excess"), never the newest.
            while (queuedBytes > maxQueuedBytes && queue.size > 1) {
                queuedBytes -= queue.removeFirst().size
                trimmed++
            }
            lock.notify()
        }
    }

    private fun run() {
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO)
        // Prime the device buffer with silence: a jitter cushion before the first real frame.
        if (!writeAll(ByteArray(((bytesPerMs * PRIME_MS).toInt() / FRAME_ALIGN) * FRAME_ALIGN))) return
        while (!stopping) {
            val b =
                synchronized(lock) {
                    while (queue.isEmpty() && !stopping) lock.wait(WAIT_MS)
                    if (stopping) return
                    queue.removeFirst().also { queuedBytes -= it.size }
                }
            if (!writeAll(b)) return
        }
    }

    private fun writeAll(b: ByteArray): Boolean {
        var o = 0
        while (o < b.size && !stopping) {
            val w = track.write(b, o, b.size - o, AudioTrack.WRITE_BLOCKING)
            if (w < 0) {
                dead = true
                return false
            }
            if (w == 0) {
                // pause() interrupted the write (release in progress) — or a paused track.
                if (stopping) return false
                Thread.sleep(PAUSED_POLL_MS)
            }
            o += w
        }
        return !stopping
    }

    /** Stop the thread before the track is released; pause() unblocks a blocking write. */
    fun stop() {
        stopping = true
        synchronized(lock) {
            queue.clear()
            queuedBytes = 0
            lock.notifyAll()
        }
        runCatching { track.pause() }
        runCatching { thread.join(JOIN_MS) }
    }

    private companion object {
        /** MacHost's voice queue cap. Above it the oldest audio is trimmed to bound latency. */
        const val MAX_QUEUE_MS = 250
        const val PRIME_MS = 60L
        const val WAIT_MS = 100L
        const val PAUSED_POLL_MS = 5L
        const val JOIN_MS = 300L

        /** Keep silence buffers whole stereo S16 frames. */
        const val FRAME_ALIGN = 4
    }
}

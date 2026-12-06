package com.carlink.media

/**
 * Fixed-window coalescer for [UsbAdapterPlayer] metadata. The first [offer] opens a window of [windowMs];
 * offers inside the window replace the pending value; the window's end publishes the latest value once.
 * A burst therefore costs one publish, at most [windowMs] after its first update, and the last writer wins.
 *
 * Single-threaded by contract: [offer], [flush], [cancel] and the scheduled task all run on one thread
 * (the player's application looper).
 */
internal class MetadataCoalescer<T : Any>(
    private val windowMs: Long,
    private val scheduler: Scheduler,
    private val publish: (T) -> Unit,
) {
    /** The timer the window runs on (a main-looper Handler in production). */
    interface Scheduler {
        fun postDelayed(
            delayMs: Long,
            task: Runnable,
        )

        fun cancel(task: Runnable)
    }

    private var pending: T? = null
    private var scheduled = false
    private val windowEnd =
        Runnable {
            scheduled = false
            flush()
        }

    val hasPending: Boolean get() = pending != null

    fun offer(value: T) {
        pending = value
        if (!scheduled) {
            scheduled = true
            scheduler.postDelayed(windowMs, windowEnd)
        }
    }

    /** Publish the pending value now, if any, and close the window. */
    fun flush() {
        closeWindow()
        val value = pending ?: return
        pending = null
        publish(value)
    }

    /** Drop the pending value without publishing it. */
    fun cancel() {
        closeWindow()
        pending = null
    }

    private fun closeWindow() {
        if (scheduled) {
            scheduled = false
            scheduler.cancel(windowEnd)
        }
    }
}

/**
 * Identity of the player's single media item. Status-only (placeholder) metadata keeps one stable id whatever
 * its text, so a status change is a metadata update and never a media-item transition; a real track's id is
 * derived from title, artist and album and changes with the track.
 */
internal object MediaItemIds {
    const val PLACEHOLDER = "carlink-placeholder"

    fun uidFor(
        title: String,
        artist: String,
        album: String,
        placeholder: Boolean,
    ): String {
        if (placeholder) return PLACEHOLDER
        if (title.isEmpty() && artist.isEmpty() && album.isEmpty()) return PLACEHOLDER
        // Delimited concatenation, not XOR of per-field hashes: XOR is commutative and would collapse
        // field permutations (title="X" artist="" vs title="" artist="X"). The T/A/B prefixes prevent
        // value-boundary collisions ("ab|c" vs "a|bc").
        val hash = "T|$title|A|$artist|B|$album".hashCode().toLong() and 0xFFFFFFFFL
        return "carlink-$hash"
    }
}

package com.carlink.media

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** [MetadataCoalescer] on a fake timer, and the media-item identity rule ([MediaItemIds]). */
class MetadataCoalescerTest {
    /** A virtual clock with one-shot tasks, like a single-threaded Handler. */
    private class FakeScheduler : MetadataCoalescer.Scheduler {
        var nowMs = 0L
        private val tasks = mutableListOf<Pair<Long, Runnable>>()
        val scheduledCount: Int get() = tasks.size

        override fun postDelayed(
            delayMs: Long,
            task: Runnable,
        ) {
            tasks += (nowMs + delayMs) to task
        }

        override fun cancel(task: Runnable) {
            tasks.removeAll { it.second === task }
        }

        fun advance(ms: Long) {
            val end = nowMs + ms
            while (true) {
                val next = tasks.filter { it.first <= end }.minByOrNull { it.first } ?: break
                tasks.remove(next)
                nowMs = next.first
                next.second.run()
            }
            nowMs = end
        }
    }

    private val timer = FakeScheduler()
    private val published = mutableListOf<String>()
    private val c = MetadataCoalescer<String>(WINDOW_MS, timer) { published += it }

    @Test
    fun `a burst publishes once with the latest value`() {
        // The measured burst: five status lines within 18 ms at session start.
        for (text in listOf("Searching for adapter...", "Adapter found — opening...", "Connecting to adapter...", "Starting projection...", "Waiting for phone...")) {
            c.offer(text)
            timer.advance(4)
        }
        assertTrue(published.isEmpty())
        timer.advance(WINDOW_MS)
        assertEquals(listOf("Waiting for phone..."), published)
    }

    @Test
    fun `nothing is published before the window ends`() {
        c.offer("a")
        timer.advance(WINDOW_MS - 1)
        assertTrue(published.isEmpty())
        assertTrue(c.hasPending)
        timer.advance(1)
        assertEquals(listOf("a"), published)
        assertFalse(c.hasPending)
    }

    @Test
    fun `the window runs from the first offer and later offers do not extend it`() {
        c.offer("a")
        timer.advance(WINDOW_MS - 10)
        c.offer("b")
        timer.advance(10)
        assertEquals(listOf("b"), published)
    }

    @Test
    fun `one timer per window`() {
        c.offer("a")
        c.offer("b")
        c.offer("c")
        assertEquals(1, timer.scheduledCount)
    }

    @Test
    fun `separate bursts publish separately`() {
        c.offer("a")
        timer.advance(WINDOW_MS)
        c.offer("b")
        c.offer("c")
        timer.advance(WINDOW_MS)
        assertEquals(listOf("a", "c"), published)
    }

    @Test
    fun `flush publishes now and cancels the timer`() {
        c.offer("a")
        c.flush()
        assertEquals(listOf("a"), published)
        assertEquals(0, timer.scheduledCount)
        timer.advance(WINDOW_MS * 2)
        assertEquals(listOf("a"), published)
    }

    @Test
    fun `flush with nothing pending is a no-op`() {
        c.flush()
        assertTrue(published.isEmpty())
    }

    @Test
    fun `cancel drops the pending value`() {
        c.offer("a")
        c.cancel()
        timer.advance(WINDOW_MS * 2)
        assertTrue(published.isEmpty())
        assertFalse(c.hasPending)
        assertEquals(0, timer.scheduledCount)
    }

    @Test
    fun `an offer after a flush opens a new window`() {
        c.offer("a")
        c.flush()
        c.offer("b")
        timer.advance(WINDOW_MS)
        assertEquals(listOf("a", "b"), published)
    }

    @Test
    fun `an offer made while publishing opens a new window`() {
        val seen = mutableListOf<String>()
        lateinit var reentrant: MetadataCoalescer<String>
        reentrant =
            MetadataCoalescer(WINDOW_MS, timer) {
                seen += it
                if (it == "a") reentrant.offer("b")
            }
        reentrant.offer("a")
        timer.advance(WINDOW_MS)
        assertEquals(listOf("a"), seen)
        timer.advance(WINDOW_MS)
        assertEquals(listOf("a", "b"), seen)
    }

    // ---- media item identity ---------------------------------------------------------------------

    @Test
    fun `status-only metadata keeps one id whatever its text`() {
        val ids =
            listOf("Searching for adapter...", "Connecting to adapter...", "Waiting for phone...", "Phone connected")
                .map { MediaItemIds.uidFor(title = "Carlink", artist = it, album = "", placeholder = true) }
                .toSet()
        assertEquals(setOf(MediaItemIds.PLACEHOLDER), ids)
    }

    @Test
    fun `empty metadata is the placeholder`() {
        assertEquals(MediaItemIds.PLACEHOLDER, MediaItemIds.uidFor("", "", "", placeholder = false))
    }

    @Test
    fun `a track id is stable for the same track and changes with the track`() {
        val a1 = MediaItemIds.uidFor("Song", "Artist", "Album", placeholder = false)
        val a2 = MediaItemIds.uidFor("Song", "Artist", "Album", placeholder = false)
        val b = MediaItemIds.uidFor("Other", "Artist", "Album", placeholder = false)
        assertEquals(a1, a2)
        assertNotEquals(a1, b)
        assertNotEquals(MediaItemIds.PLACEHOLDER, a1)
    }

    @Test
    fun `fields do not collide across positions`() {
        assertNotEquals(
            MediaItemIds.uidFor("X", "", "", placeholder = false),
            MediaItemIds.uidFor("", "X", "", placeholder = false),
        )
    }

    @Test
    fun `a track id keeps the pre-existing derivation`() {
        val expected = "carlink-" + ("T|Song|A|Artist|B|Album".hashCode().toLong() and 0xFFFFFFFFL)
        assertEquals(expected, MediaItemIds.uidFor("Song", "Artist", "Album", placeholder = false))
    }

    private companion object {
        const val WINDOW_MS = 100L
    }
}

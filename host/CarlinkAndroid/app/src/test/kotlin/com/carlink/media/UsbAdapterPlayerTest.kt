package com.carlink.media

import android.os.Looper
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import java.time.Duration

/**
 * What a controller observes from [UsbAdapterPlayer] for bursts of metadata updates: status-only
 * (placeholder) updates never transition the media item, and a burst is one metadata change.
 */
@RunWith(RobolectricTestRunner::class)
class UsbAdapterPlayerTest {
    private val noControls =
        object : UsbAdapterPlayer.Callback {
            override fun onPlay() = Unit

            override fun onPause() = Unit

            override fun onStop() = Unit

            override fun onSkipToNext() = Unit

            override fun onSkipToPrevious() = Unit
        }

    private val transitions = mutableListOf<String?>()
    private val metadataChanges = mutableListOf<MediaMetadata>()
    private lateinit var player: UsbAdapterPlayer

    private fun idle(ms: Long) = shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(ms))

    private fun status(text: String): MediaMetadata =
        MediaMetadata
            .Builder()
            .setTitle("Carlink")
            .setDisplayTitle("Carlink")
            .setArtist(text)
            .setSubtitle(text)
            .build()

    private fun track(
        title: String,
        artist: String? = null,
        album: String? = null,
    ): MediaMetadata =
        MediaMetadata
            .Builder()
            .setTitle(title)
            .setArtist(artist)
            .setAlbumTitle(album)
            .build()

    @Before
    fun setUp() {
        player = UsbAdapterPlayer(noControls)
        player.addListener(
            object : Player.Listener {
                override fun onMediaItemTransition(
                    mediaItem: MediaItem?,
                    reason: Int,
                ) {
                    transitions += mediaItem?.mediaId
                }

                override fun onMediaMetadataChanged(mediaMetadata: MediaMetadata) {
                    metadataChanges += mediaMetadata
                }
            },
        )
        // The session-start sequence of MediaSessionManager.setProjectionActive.
        player.setSessionActive(true)
        player.updatePlaybackState(Player.STATE_BUFFERING, true, 0L, C.TIME_UNSET)
        player.updateMediaMetadata(status("Connecting to phone..."), placeholder = true)
        idle(SETTLE_MS)
        transitions.clear()
        metadataChanges.clear()
    }

    @Test
    fun `a burst of status lines is one metadata change and no media item transition`() {
        for (text in listOf("Searching for adapter...", "Adapter found — opening...", "Connecting to adapter...", "Starting projection...", "Waiting for phone...")) {
            player.updateMediaMetadata(status(text), placeholder = true)
            idle(4)
        }
        idle(SETTLE_MS)
        assertTrue("transitions: $transitions", transitions.isEmpty())
        assertEquals(1, metadataChanges.size)
        assertEquals("Waiting for phone...", metadataChanges.single().artist.toString())
        assertEquals(MediaItemIds.PLACEHOLDER, player.currentMediaItem?.mediaId)
    }

    @Test
    fun `status lines in separate windows change metadata each time and never the media item`() {
        for (text in listOf("Waiting for phone...", "Phone detected on adapter", "Phone connected")) {
            player.updateMediaMetadata(status(text), placeholder = true)
            idle(SETTLE_MS)
        }
        assertTrue("transitions: $transitions", transitions.isEmpty())
        assertEquals(3, metadataChanges.size)
    }

    @Test
    fun `an incremental track burst is one media item transition`() {
        player.updateMediaMetadata(track("Song"))
        idle(10)
        player.updateMediaMetadata(track("Song", artist = "Artist"))
        idle(10)
        player.updateMediaMetadata(track("Song", artist = "Artist", album = "Album"))
        idle(SETTLE_MS)
        assertEquals(1, transitions.size)
        assertEquals(MediaItemIds.uidFor("Song", "Artist", "Album", placeholder = false), transitions.single())
        assertEquals(1, metadataChanges.size)
        assertEquals("Album", metadataChanges.single().albumTitle.toString())
    }

    @Test
    fun `a playback state update does not publish pending metadata early`() {
        player.updateMediaMetadata(track("Song", artist = "Artist"))
        player.updatePlaybackState(Player.STATE_READY, true, 0L, 200_000L)
        assertTrue(metadataChanges.isEmpty())
        idle(SETTLE_MS)
        assertEquals(1, metadataChanges.size)
        assertEquals(1, transitions.size)
    }

    @Test
    fun `flush publishes pending metadata immediately`() {
        player.updateMediaMetadata(status("Phone connected"), placeholder = true)
        assertTrue(metadataChanges.isEmpty())
        player.flushMediaMetadata()
        assertEquals(1, metadataChanges.size)
        idle(SETTLE_MS)
        assertEquals(1, metadataChanges.size)
    }

    @Test
    fun `a track change after a status line transitions once`() {
        player.updateMediaMetadata(track("Song", artist = "Artist"))
        idle(SETTLE_MS)
        transitions.clear()
        player.updateMediaMetadata(status("Waiting for phone..."), placeholder = true)
        idle(SETTLE_MS)
        assertEquals(listOf<String?>(MediaItemIds.PLACEHOLDER), transitions)
    }

    private companion object {
        /** Longer than the player's 100 ms coalescing window. */
        const val SETTLE_MS = 150L
    }
}

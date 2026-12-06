package com.carlink.media

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * The field placement of a track's metadata. Media3 builds the legacy description (title / subtitle /
 * description, read by AVRCP and queue consumers as title / artist / album) from displayTitle / subtitle /
 * description, so those three must carry the track's title, artist and album.
 */
@RunWith(RobolectricTestRunner::class)
class TrackMetadataTest {
    private val info =
        NowPlayingInfo(
            title = "Song",
            artist = "Artist",
            album = "Album",
            appName = "Music",
            genre = "Genre",
            composer = "Composer",
            trackNumber = 3,
            trackCount = 12,
            durationMs = 200_000L,
        )

    @Test
    fun `the description triple is title, artist, album`() {
        val m = trackMetadataBuilder(info).build()
        assertEquals("Song", m.displayTitle.toString())
        assertEquals("Artist", m.subtitle.toString())
        assertEquals("Album", m.description.toString())
    }

    @Test
    fun `the primary keys are unchanged`() {
        val m = trackMetadataBuilder(info).build()
        assertEquals("Song", m.title.toString())
        assertEquals("Artist", m.artist.toString())
        assertEquals("Album", m.albumTitle.toString())
        assertEquals("Genre", m.genre.toString())
        assertEquals("Composer", m.composer.toString())
        assertEquals(3, m.trackNumber)
        assertEquals(12, m.totalTrackCount)
        assertEquals(200_000L, m.durationMs)
    }

    @Test
    fun `the app name is in station only`() {
        val m = trackMetadataBuilder(info).build()
        assertEquals("Music", m.station.toString())
        for (field in listOf(m.title, m.displayTitle, m.artist, m.albumTitle, m.subtitle, m.description)) {
            assertEquals(false, field.toString() == "Music")
        }
    }

    @Test
    fun `missing fields fall back without inventing an app name`() {
        val m = trackMetadataBuilder(NowPlayingInfo(title = null, artist = null, album = null, appName = null)).build()
        assertEquals("Unknown", m.title.toString())
        assertEquals("Unknown", m.displayTitle.toString())
        assertEquals("Unknown", m.artist.toString())
        assertEquals("Unknown", m.subtitle.toString())
        assertEquals("", m.albumTitle.toString())
        assertEquals("", m.description.toString())
        assertNull(m.station)
        assertNull(m.trackNumber)
        assertNull(m.durationMs)
    }
}

package com.carlink.ui.settings

import androidx.compose.ui.unit.dp
import com.carlink.CarlinkManager
import com.carlink.protocol.PhoneType
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The dashboard's layout classifier, tile sizing and device ordering, on the panels the app targets. */
class DashboardLayoutTest {
    /** Classify a [pxW] x [pxH] panel at [dpi] with no insets (content area == panel). */
    private fun classify(
        pxW: Int,
        pxH: Int,
        dpi: Int,
    ): DashboardLayout {
        val w = (pxW * 160 / dpi).dp
        val h = (pxH * 160 / dpi).dp
        return classifyDashboardLayout(w, h, pxW.toFloat() / pxH)
    }

    @Test
    fun `wide landscape panels get the two-card landscape layout`() {
        assertEquals(DashboardLayout.LANDSCAPE, classify(2400, 960, 160)) // ultrawide emulator
        assertEquals(DashboardLayout.LANDSCAPE, classify(2400, 960, 200)) // gminfo37: 1920x768 dp
        assertEquals(DashboardLayout.LANDSCAPE, classify(1920, 720, 160))
        assertEquals(DashboardLayout.LANDSCAPE, classify(1280, 720, 160))
    }

    @Test
    fun `boxy and medium-width landscape panels get the single-column boxy layout`() {
        assertEquals(DashboardLayout.BOXY, classify(1280, 960, 160)) // 4:3
        assertEquals(DashboardLayout.BOXY, classify(1440, 960, 160)) // 3:2
        assertEquals(DashboardLayout.BOXY, classify(1024, 600, 240)) // 682x400 dp: below expanded width
    }

    @Test
    fun `portrait and compact panels get the portrait layout`() {
        assertEquals(DashboardLayout.PORTRAIT, classify(800, 1280, 120)) // portrait AVD, expanded both axes
        assertEquals(DashboardLayout.PORTRAIT, classify(1080, 1920, 160))
        assertEquals(DashboardLayout.PORTRAIT, classifyDashboardLayout(560.dp, 400.dp, 1.4f)) // compact width
    }

    @Test
    fun `panel shape, not the inset content area, picks the class`() {
        // 1280x960 panel with bars visible: content ~1280x788 dp (aspect 1.62) must stay BOXY.
        assertEquals(DashboardLayout.BOXY, classifyDashboardLayout(1280.dp, 788.dp, 1280f / 960f))
    }

    @Test
    fun `device tiles fill the row when they fit and peek when they overflow`() {
        // A wide row fits six ~300 dp columns: two tiles get the column width, not the whole row.
        assertEquals(320.dp, deviceTileWidth(2000.dp, 2))
        // Overflow: half of the next tile peeks in, never below the minimum.
        val w = deviceTileWidth(1000.dp, 10)
        assertTrue(w >= DashboardDimens.TileMinWidth && w <= DashboardDimens.TileMaxWidth)
        assertEquals(DashboardDimens.TileMinWidth, deviceTileWidth(0.dp, 3))
    }

    private fun session(
        state: CarlinkManager.State = CarlinkManager.State.DISCONNECTED,
        phoneType: PhoneType? = null,
        wifi: Int = -1,
        mac: String? = null,
    ) = SessionSnapshot(state, phoneType, wifi, mac, videoOnScreen = false)

    private val iphone = CarlinkManager.DeviceInfo(btMac = "AA", name = "iPhone", type = "CarPlay")
    private val old = CarlinkManager.DeviceInfo(btMac = "BB", name = "Old iPhone", type = "CarPlay", bonded = false)

    @Test
    fun `idle list is USB first, then known devices, and an empty list shows the placeholder`() {
        val items = buildKnownDeviceItems(listOf(iphone, old), session())
        assertEquals(listOf("usb", "bt:AA", "bt:BB"), items.map { it.key })
        assertEquals(listOf("usb", "empty"), buildKnownDeviceItems(emptyList(), session()).map { it.key })
    }

    @Test
    fun `the active wireless phone moves first and a wired session marks the USB slot`() {
        val wireless = session(CarlinkManager.State.STREAMING, PhoneType.CARPLAY, wifi = 1, mac = "BB")
        assertEquals(listOf("bt:BB", "usb", "bt:AA"), buildKnownDeviceItems(listOf(iphone, old), wireless).map { it.key })

        val wired = session(CarlinkManager.State.STREAMING, PhoneType.CARPLAY, wifi = 0)
        val usb = buildKnownDeviceItems(listOf(iphone), wired).first() as KnownDeviceItem.Usb
        assertTrue(usb.connected)
        assertEquals(DeviceProtocol.CARPLAY, usb.protocol)
    }

    @Test
    fun `projecting means streaming, or connected with video already on screen`() {
        assertTrue(session(CarlinkManager.State.STREAMING).isProjecting)
        assertEquals(false, session(CarlinkManager.State.DEVICE_CONNECTED).isProjecting)
        assertTrue(session(CarlinkManager.State.DEVICE_CONNECTED).copy(videoOnScreen = true).isProjecting)
    }
}

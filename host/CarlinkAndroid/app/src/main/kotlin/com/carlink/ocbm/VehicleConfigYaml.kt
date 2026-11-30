package com.carlink.ocbm

/**
 * The vehicle config pushed on `CT_SUBSCRIBE`.
 *
 * ## Why this file is dangerous out of proportion to its size
 *
 * A malformed document does not fail loudly. serde rejects the WHOLE document and the box falls back to
 * its compiled defaults — 1920x720, H.264, `wired_pcm`, the baseline metadata tier — and nothing tells
 * the host. Video simply comes up at the wrong resolution with HEVC off.
 *
 * That is a recorded incident, not a hypothetical: `tools/regen_app_yaml_fixture.py:1-14` describes a
 * hand-typed fixture certifying a broken emitter because one Swift literal lacked a trailing newline,
 * gluing the next key onto `drawUIOutsideSafeArea: false` and "silently revert[ing] resolution, HEVC,
 * appDrivenSetup, audio and the metadata tier at once."
 *
 * So: the shape below is byte-derived from the schema fixture `APP_DOC` in
 * `crates/vendor/receiver/tests/r4_c2_schema.rs:30-113` — a 2026-08-10 SNAPSHOT of the macOS emitter,
 * not its current output (which has since dropped `version`/`nightMode`; that file says so) — plus
 * this host's own `wifi_ap:` / `android_auto:` lines, and `VehicleConfigYamlTest` pins the rendered
 * output byte for byte. *(Corrected 2026-10-19: the cited range was 20-103 and the fixture was
 * implied to track the macOS app.)* **If you edit the emitter, update the golden test in the same commit** — a
 * fixture nobody regenerates is hand-typed by definition, which is exactly how the incident happened.
 *
 * ## Values that are load-bearing
 *
 * - `touchScreenMode: High Fidelty` — Apple's own misspelling. Matched literally, unquoted.
 * - `primaryInput: Touchpad` — Apple's configs only ever use `Touchpad` or `Knobs`. `Touchscreen`
 *   appears nowhere in their bundle and a strict decoder would throw on it.
 * - `dPadSupport: false` — touch still binds (it rides the `hidDevices[]` Digitizer, not the D-Pad).
 *   Advertising a HID device we do not serve has broken session reconnect before, so every unused
 *   input device stays false. The cost is that `INPUT_NAV` becomes a box-side no-op.
 * - `enablesMainBufferedAudio: false` — advertising a buffered stream we do not serve silences
 *   wireless media entirely.
 * - `wireless: true` — this build uses the adapter's own radios, which is also why the negotiated media
 *   format is AAC-LC 48 kHz stereo (`preset: wireless_8`) rather than the wired PCM path.
 * - `wifi_ap: true` — the box raises its own SoftAP. Emitted EXPLICITLY (2026-10-19) rather than left
 *   to the box's absent-means-enabled default, so this host states what it wants; the box keeps that
 *   default only for older hosts.
 * - `android_auto:` — `true` when this build can run the app-side Android Auto engine (it carries the
 *   head-unit credential, `com.carlink.aa`), else `false`. Android Auto is explicit opt-in on the box
 *   (absent = OFF since 2026-10-19, docs/androidauto/02_ARBITRATION.md); `false` out loud keeps the box
 *   from AOAP-switching a plugged Android phone, advertising the AA SDP record, or holding wireless
 *   CarPlay down for it.
 */
data class VehicleConfigSpec(
    val name: String = "CarLink GM 2400x960",
    val width: Int = 2400,
    val height: Int = 960,
    /** The box accepts 30 or 60 only; anything else is dropped and the compiled default stands. */
    val maxFps: Int = 60,
    /** Safe area, defaulting to the full panel. Derive from display-cutout insets when they exist. */
    val safeOriginX: Int = 0,
    val safeOriginY: Int = 0,
    val safeWidth: Int = width,
    val safeHeight: Int = height,
    val drawUIOutsideSafeArea: Boolean = false,
    val wireless: Boolean = true,
    /** `wifi_ap` — the box's own SoftAP. `false` is the BT-only bridge role. Always emitted. */
    val wifiAp: Boolean = true,
    /** `android_auto` — opt-in on the box. Default `false`; CarlinkManager sets it when the AA engine can run. */
    val androidAuto: Boolean = false,
    val pairing: String = "just_works",
    val enablesHevc: Boolean = true,
    /** Steering-wheel media keys reach CarPlay through this HID, not a steering-wheel device. */
    val mediaButtonsSupport: Boolean = true,
    val dPadSupport: Boolean = false,
    /**
     * `touchScreenSupportsMultiTouch` — advertise Apple's TWO-finger touchscreen descriptor
     * (`HIDTouchScreenMultiCreateDescriptor`) instead of the single-finger one.
     *
     * This is what makes pinch/zoom/rotate work. It changes the uid-1 HID descriptor and therefore
     * the report LAYOUT (12 bytes vs 5), so the box gates its report builder on the same flag — the
     * two must never disagree.
     */
    val touchScreenSupportsMultiTouch: Boolean = true,
    val appDrivenSetup: Boolean = false,
    val metadataTier: String = "proven",
    /**
     * Apple `limitedUIConfig` — WHICH elements iOS restricts once `setLimitedUI(true)` is sent.
     *
     * This is a DECLARATION, not the switch. The runtime on/off is `CMD_LIMITED_UI_ON/OFF` on
     * CH_INPUT. Leaving this section out entirely does NOT mean "restrict everything" — the box
     * then omits `limitedUIElements` from `/info` and iOS falls back to its own default set, which
     * was measured on device to leave the Maps search keyboard visible. So the drive-state feature
     * is inert without these.
     *
     * Only these six reach the wire; `pairedDevices`/`themeCustomization`/`automakerSettings`/
     * `automakerSettingsInfoButton` are real Apple CodingKeys that `airPlayElements` never emits.
     */
    val limitedUiSoftKeyboard: Boolean = true,
    val limitedUiSoftPhoneKeypad: Boolean = true,
    val limitedUiNonMusicLists: Boolean = true,
    val limitedUiMusicLists: Boolean = true,
    /** Japan-market Maps restriction; off outside that market. */
    val limitedUiJapanMaps: Boolean = false,
    val limitedUiLongAlerts: Boolean = true,
    /**
     * Apple `oemIconConfig` — the tile on the CarPlay home screen that returns the driver to this
     * app. Empty list = the whole section is omitted, which is how the box expresses "no icon".
     *
     * Must carry ALL of [OemIcon.SIZES]: iOS renders only the label for a single-size set
     * (device-confirmed, box notes 2026-08-02).
     */
    val oemIconImages: List<OemIcon.Image> = emptyList(),
    val oemIconLabel: String = "",
    val oemIconVisible: Boolean = true,
    /**
     * Panel density and physical diagonal, DETECTED at launch and carried for the density check and
     * the subscribe log line. Deliberately NOT emitted: the box's CarPlay schema
     * (`vehicle_config.rs`) has no slot for either, its `/info` hard-codes `widthPhysical: 0`, and
     * the macOS host's own field help says `diagonalInches` is "not sent to either phone" (`dpi`
     * is its Android Auto density field). Emitting an unread key here would only widen the
     * document the golden fixture guards. 0 = unknown.
     */
    val dpi: Int = 0,
    val diagonalInches: Double = 0.0,
) {
    init {
        require(maxFps == 30 || maxFps == 60) { "maxFPS must be 30 or 60; the box ignores anything else" }
        require(width > 0 && height > 0) { "pixelDimensions must be positive" }
        require(metadataTier in LEGAL_TIERS) { "metadata tier must be one of $LEGAL_TIERS" }
        // Legality, ported from the macOS host (VehicleConfig.swift PanelRule / ViewArea2Rule): a
        // config that iOS tears the session down for must never be constructible. Callers clamp
        // BEFORE constructing (DisplayProfile.toGeometry); this is the last line, not the policy.
        PanelRule.verdict(width, height)?.let { throw IllegalArgumentException(it) }
        ViewAreaRule.teardownVerdict(PixelRect(safeOriginX, safeOriginY, safeWidth, safeHeight), width, height)?.let {
            throw IllegalArgumentException("safeArea: $it")
        }
    }

    companion object {
        /**
         * `rx-only` is deliberately absent: it is a refuted dead end that the box's app-pushed path
         * rejects outright. `all` is refuted on this hardware — it draws an unrecoverable `0x1D03`
         * Identify reject that costs the whole CarPlay session, not just the metadata.
         */
        val LEGAL_TIERS = setOf("proven", "extended", "all")
    }
}

/** An axis-aligned pixel rectangle as CarPlay wants it: origin + size. */
data class PixelRect(
    val x: Int,
    val y: Int,
    val width: Int,
    val height: Int,
)

/**
 * What a view area (and therefore the safe area, which iOS treats the same way) may be. Ported from
 * `host/MacHost/carlink_macOS/App/VehicleConfig.swift` `ViewArea2Rule`; every rule below is
 * device-proven there, so do not relax one against a "measured" smaller value.
 *
 * Severity order: containment, parity and positivity END THE SESSION; the product floor only locks
 * the area out black ("CarPlay does not support this display resolution") with the session alive.
 */
object ViewAreaRule {
    /** PRODUCT FLOOR: 800 x 480 landscape, 480 x 800 portrait — the documented CarPlay minimum. */
    const val LANDSCAPE_FLOOR_W = 800
    const val LANDSCAPE_FLOOR_H = 480
    const val PORTRAIT_FLOOR_W = 480
    const val PORTRAIT_FLOOR_H = 800

    /** The floor for an area of this aspect: `w >= h` is landscape. */
    fun minimumSize(
        w: Int,
        h: Int,
    ): Pair<Int, Int> = if (w >= h) LANDSCAPE_FLOOR_W to LANDSCAPE_FLOOR_H else PORTRAIT_FLOOR_W to PORTRAIT_FLOOR_H

    /**
     * Null = legal for the session. Otherwise the FIRST teardown rule violated:
     *  1. containment — `x + w <= panelW && y + h <= panelH` (device-proven teardown).
     *  2. parity — x, y, w, h all even; HEVC 4:2:0 cannot express an odd extent
     *     (`kFigEndpointError_InvalidParameter -16720`, one-pixel-isolated on hardware).
     *  3. positive dimensions, non-negative origin (a zero trips iOS's own validator).
     */
    fun teardownVerdict(
        a: PixelRect,
        panelW: Int,
        panelH: Int,
    ): String? {
        val right = a.x.toLong() + a.width
        val bottom = a.y.toLong() + a.height
        if (right > panelW || bottom > panelH) {
            return "area extends to ${right}x$bottom px, outside the ${panelW}x$panelH panel — CarPlay tears the session down"
        }
        val odd = listOf("X" to a.x, "Y" to a.y, "width" to a.width, "height" to a.height).filter { it.second and 1 != 0 }
        if (odd.isNotEmpty()) {
            return "odd value: ${odd.joinToString { "${it.first} ${it.second}" }} — all four must be even (HEVC 4:2:0); an odd value tears the session down"
        }
        if (a.width <= 0 || a.height <= 0) return "width and height must be positive — a zero dimension is a session teardown"
        if (a.x < 0 || a.y < 0) return "the origin must be non-negative"
        return null
    }

    /** Null = at or above the product floor. Otherwise the LOCKOUT (not teardown) message. */
    fun floorVerdict(
        w: Int,
        h: Int,
    ): String? {
        val (mw, mh) = minimumSize(w, h)
        if (w >= mw && h >= mh) return null
        val orientation = if (w >= h) "landscape" else "portrait"
        return "area ${w}x$h is below the $orientation floor of ${mw}x$mh — CarPlay locks it out black"
    }
}

/**
 * The envelope a PANEL may occupy and the one clamp that enforces it — `VehicleConfig.swift`
 * `PanelRule`, orientation-agnostic: each side admits `MIN_SIDE`..`MAX_SIDE`, and the product floor
 * applies by the panel's OWN aspect, so a clamp never flips it. 3840 is device-proven on the wire,
 * not a measured iOS limit.
 */
object PanelRule {
    const val MAX_SIDE = 3840
    val MIN_SIDE: Int = minOf(ViewAreaRule.LANDSCAPE_FLOOR_H, ViewAreaRule.PORTRAIT_FLOOR_W)

    /** The size to DECLARE for a requested size: floor by orientation, then each axis into range. */
    fun clamped(
        w: Int,
        h: Int,
    ): Pair<Int, Int> {
        val (fw, fh) = ViewAreaRule.minimumSize(w, h)
        return w.coerceIn(fw, MAX_SIDE) to h.coerceIn(fh, MAX_SIDE)
    }

    /** Null = inside the envelope AND legal as the panel's own (full) view area. */
    fun verdict(
        w: Int,
        h: Int,
    ): String? {
        val (cw, ch) = clamped(w, h)
        if (cw != w || ch != h) {
            val (fw, fh) = ViewAreaRule.minimumSize(w, h)
            val orientation = if (w >= h) "landscape" else "portrait"
            return "a $orientation panel must be ${fw}x$fh to ${MAX_SIDE}x$MAX_SIDE px (got ${w}x$h) — clamp stores ${cw}x$ch"
        }
        return ViewAreaRule.teardownVerdict(PixelRect(0, 0, w, h), w, h)
    }
}

object VehicleConfigYaml {
    /** Render the document. Ends with a trailing newline — see the class doc for why that matters. */
    fun render(s: VehicleConfigSpec): String {
        val b = StringBuilder(2048)
        header(b, s)
        displayPanels(b, s)
        videoStreams(b, s)
        accessoryConfig(b, s)
        limitedUiConfig(b, s)
        oemIconConfig(b, s)
        audioAndMetadata(b, s)
        return b.toString()
    }

    private fun StringBuilder.line(v: String) = append(v).append('\n')

    private fun header(
        b: StringBuilder,
        s: VehicleConfigSpec,
    ) = with(b) {
        line("name: \"${escape(s.name)}\"")
        line("version: 1")
        line("wireless: ${s.wireless}")
        line("wifi_ap: ${s.wifiAp}")
        line("hot_handover: false")
        line("pairing: ${s.pairing}")
        line("android_auto: ${s.androidAuto}")
        line("rightHandDrive: false")
        // Emitted for shape parity with the pinned fixture; the box does not read it. Night mode is a
        // runtime /command (CMD_NIGHT_MODE), not a config value.
        line("nightMode: false")
    }

    private fun displayPanels(
        b: StringBuilder,
        s: VehicleConfigSpec,
    ) = with(b) {
        line("displayPanelsConfig:")
        line("  mainDisplayPanel:")
        line("    displayPanelID: DisplayPanel.Main")
        line("    pixelDimensions:")
        line("      width: ${s.width}")
        line("      height: ${s.height}")
        line("  altDisplayPanels: []")
    }

    private fun videoStreams(
        b: StringBuilder,
        s: VehicleConfigSpec,
    ) = with(b) {
        line("videoStreamsConfig:")
        line("  mainVideoStream:")
        line("    videoStreamID: VideoStream.Main")
        line("    pixelDimensions:")
        line("      width: ${s.width}")
        line("      height: ${s.height}")
        line("    maxFPS: ${s.maxFps}")
        line("    viewAreas:")
        line("    - viewArea:")
        line("        originX: 0")
        line("        originY: 0")
        line("        width: ${s.width}")
        line("        height: ${s.height}")
        line("      safeArea:")
        line("        originX: ${s.safeOriginX}")
        line("        originY: ${s.safeOriginY}")
        line("        width: ${s.safeWidth}")
        line("        height: ${s.safeHeight}")
        line("      drawUIOutsideSafeArea: ${s.drawUIOutsideSafeArea}")
        line("    hidConfig:")
        line("      dPadSupport: ${s.dPadSupport}")
        line("      knobSupport: false")
        line("      knobSupportsHomeAndBackButton: false")
        line("      knobSupportsNudge: false")
        line("      mediaButtonsSupport: ${s.mediaButtonsSupport}")
        line("      telephonyButtonsSupport: false")
        line("      touchpadSupport: false")
        line("      touchpadButtonsSupport: false")
        line("      touchScreenMode: High Fidelty")
        line("      touchScreenSupportsCancel: true")
        line("      touchScreenSupportsMultiTouch: ${s.touchScreenSupportsMultiTouch}")
        // Emitted LAST in hidConfig, matching the reference emitter's order.
        line("      steeringWheelSupport: false")
        line("    primaryInput: Touchpad")
        line("  altVideoStreams: []")
    }

    private fun accessoryConfig(
        b: StringBuilder,
        s: VehicleConfigSpec,
    ) = with(b) {
        line("accessoryConfig:")
        line("  enablesMainBufferedAudio: false")
        line("  enablesHEVC: ${s.enablesHevc}")
        line("  enablesUIAppearance: true")
        line("  enablesMapAppearance: true")
        line("  enablesCornerMasks: false")
        line("  enablesVideoPlayback: true")
        line("  enablesViewAreas: false")
        line("  enablesEnhancedSiri: false")
        line("  enablesFocusTransfer: false")
        line("  enablesUIContext: false")
        line("  enablesUISync: false")
        line("  enablesFileTransfer: false")
        line("  enablesLogTransfer: false")
        line("  enablesVehicleDataProtocol: false")
        line("  enablesDCX: false")
        line("  appDrivenSetup: ${s.appDrivenSetup}")
    }

    /**
     * `limitedUIConfig` — a top-level sibling of `accessoryConfig`, emitted between it and `audio`
     * to match the box's own struct order (`vehicle_config.rs:62-68`).
     *
     * Key names are the YAML spellings, which differ from the wire strings the box derives: the
     * `longAlerts` key is emitted to iOS as `longUserAlert`, and `musicLists` precedes
     * `nonMusicLists` on the wire even though Apple's own header declares them the other way round.
     * Both are the box's problem, not ours — we emit the config spellings.
     */
    private fun limitedUiConfig(
        b: StringBuilder,
        s: VehicleConfigSpec,
    ) = with(b) {
        line("limitedUIConfig:")
        line("  softKeyboard: ${s.limitedUiSoftKeyboard}")
        line("  softPhoneKeypad: ${s.limitedUiSoftPhoneKeypad}")
        line("  nonMusicLists: ${s.limitedUiNonMusicLists}")
        line("  musicLists: ${s.limitedUiMusicLists}")
        line("  japanMaps: ${s.limitedUiJapanMaps}")
        line("  longAlerts: ${s.limitedUiLongAlerts}")
    }

    /**
     * `oemIconConfig` — top-level, between `limitedUIConfig` and `audio` to match the box's struct
     * order (`vehicle_config.rs:62-72`).
     *
     * Emitted ONLY when there are images. The box treats an absent section as "no icon" and omits
     * the `/info` keys entirely, keeping the document byte-identical for anyone who sets none — so
     * an empty section would be a meaningful change, not a no-op.
     *
     * Per-image key order is the box's own fixture: width, height, imageBase64.
     */
    private fun oemIconConfig(
        b: StringBuilder,
        s: VehicleConfigSpec,
    ) = with(b) {
        if (s.oemIconImages.isEmpty()) return@with
        line("oemIconConfig:")
        line("  images:")
        for (img in s.oemIconImages) {
            line("    - width: ${img.width}")
            line("      height: ${img.height}")
            // Base64 is [A-Za-z0-9+/=] only, so it needs no escaping — quoted anyway because a bare
            // scalar starting with certain characters would need care, and the box's fixture quotes it.
            line("      imageBase64: \"${img.base64}\"")
        }
        if (s.oemIconLabel.isNotEmpty()) line("  label: \"${escape(s.oemIconLabel)}\"")
        line("  visible: ${s.oemIconVisible}")
    }

    private fun audioAndMetadata(
        b: StringBuilder,
        s: VehicleConfigSpec,
    ) = with(b) {
        // Both transport arms are always emitted; the box selects by the live transport. `wireless_8`
        // is what makes media AAC-LC 48 kHz stereo on this build.
        line("audio:")
        line("  wired:")
        line("    preset: wired_pcm")
        line("  wireless:")
        line("    preset: wireless_8")

        line("metadata:")
        line("  tier: ${s.metadataTier}")
    }

    fun renderBytes(s: VehicleConfigSpec): ByteArray = render(s).toByteArray(Charsets.UTF_8)

    /**
     * Render [v] as the BODY of a double-quoted YAML scalar (the caller supplies the quotes).
     *
     * Two distinct hazards, and each takes out the WHOLE document rather than just this field, because
     * the box then falls back to its compiled defaults for resolution, HEVC, audio and the metadata
     * tier at once:
     *
     *  1. `"` and `\` must be escaped. An unescaped `"` closes the scalar early. An unescaped `\` is
     *     worse than it looks — `\s` is an invalid escape and fails loudly, but `\b` is a *valid* one
     *     and silently yields a backspace, corrupting the value with no error at all.
     *  2. **Cc control characters are rejected at the YAML stream level, which no escaping here can
     *     fix.** They must be STRIPPED, not escaped.
     *
     * The stripped set is Cc only — C0 (`0x00`-`0x1F`), DEL and C1 (`0x7F`-`0x9F`) — matching the
     * reference emitter (`host/MacHost/carlink_macOS/App/VehicleConfig.swift`, `YamlEmit`), whose
     * comment records the set as verified codepoint-by-codepoint against the box's own `serde_yaml` 0.9
     * and libyaml rather than reasoned about.
     *
     * Two deliberate properties, both easy to "fix" back into a bug:
     *  - The set is a SUPERSET of what the parser strictly rejects. Tab, LF, CR and NEL parse fine —
     *    they fold to spaces — but these are single-line display fields where a folded newline is never
     *    what the user meant, so they go too. Do not narrow it to the truly fatal list.
     *  - **Cf is preserved.** Every format character (ZWJ, ZWSP, soft hyphen, LRM/RLM, BOM) parses
     *    fine, and stripping them silently mangles real content — an emoji ZWJ sequence collapses into
     *    separate glyphs, an RTL label reorders. Do not reach for a blanket control-plus-format test.
     *
     * Escaping each character in one pass also sidesteps the ordering hazard the Swift documents:
     * with chained replacements, backslash must be escaped before quote or the quote pass
     * double-escapes the backslashes the first pass introduced.
     */
    private fun escape(v: String): String =
        buildString(v.length + 8) {
            for (c in v) {
                val code = c.code
                when {
                    // Cc — STRIP. Escaping cannot save these; see the KDoc.
                    code <= 0x1F || code in 0x7F..0x9F -> Unit
                    c == '\\' -> append("\\\\")
                    c == '"' -> append("\\\"")
                    else -> append(c)
                }
            }
        }
}

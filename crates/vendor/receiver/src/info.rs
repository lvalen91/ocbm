//! The `/info` response — a binary plist describing the receiver, returned by `GET/POST /info`.
//! Faithful port of the proven C `AirPlayCopyServerInfo` (AirPlayReceiverServer.c) + the harness
//! `_Build{Display,HID,AudioFormats,AudioLatencies}InfoArray` (airplay_receiver_main.c). Every key
//! string + value + structure matches the C exactly — the iPhone validates this capability set at
//! RECORD/activation and tears down if it's incomplete (missing displays / audioFormats / hidDevices
//! / audioLatencies, or a display whose `uuid` doesn't match the HID `displayUUID`).

use plist::{Dictionary, Value};

/// The display UUID shared by the display and its HID devices (C `kHIDDisplayUUIDStr`). The iPhone
/// binds touch input to the display by matching these, so they MUST be identical.
pub const DISPLAY_UUID: &str = "E0CB6FB0-0000-0000-0000-0000C0FFEE01";
/// Distinct UUID for the ALT / cluster display (docs/carplay/06_AV_PIPELINE.md) — must differ from the main display's.
pub const ALT_DISPLAY_UUID: &str = "E0CB6FB0-0000-0000-0000-0000C0FFEE02";

/// App-pushed replacement of the two display uuids (`display_uuids: {main, alt}`, armed per
/// control connection by carplayd; `None` = the two constants above, the default wire).
///
/// Step D8 groundwork: [3P] LIVI names `/info` `displays[].uuid` after the display ids of the
/// configured theme (`livi-cp/src/info.rs` `display_uuids`); no Apple source for that rule was
/// found. Every place that names a display on the wire (`displays[].uuid`, `hidDevices[].displayUUID`,
/// `showUI` / `stopUI` / `forceKeyFrame` / appearance / `updateViewArea` / `changeMapZoomLevel`)
/// reads [`display_uuid`] / [`alt_display_uuid`], so the declaration and its uses stay one value.
static DISPLAY_UUIDS: std::sync::Mutex<Option<(String, String)>> = std::sync::Mutex::new(None);

/// Longest pushed display uuid.
pub const MAX_DISPLAY_UUID_LEN: usize = 64;

/// Arm the display uuids for the connection about to be served (`None` = the constants).
pub fn set_display_uuids(pair: Option<(String, String)>) {
    *crate::plock(&DISPLAY_UUIDS) = pair;
}

/// `displays[].uuid` of the main (type-110) display.
pub fn display_uuid() -> String {
    crate::plock(&DISPLAY_UUIDS).as_ref().map_or_else(|| DISPLAY_UUID.to_string(), |p| p.0.clone())
}

/// `displays[].uuid` of the alt / cluster (type-111) display.
pub fn alt_display_uuid() -> String {
    crate::plock(&DISPLAY_UUIDS).as_ref().map_or_else(|| ALT_DISPLAY_UUID.to_string(), |p| p.1.clone())
}

/// Validate a pushed `display_uuids` block: a mapping with exactly `main` and `alt`, each 1 to
/// [`MAX_DISPLAY_UUID_LEN`] characters of `[A-Za-z0-9._-]`, different from each other. `Ok(None)` =
/// a null block. `Err` = why the block is refused (the constants stay in force).
pub fn parse_display_uuids(v: &serde_yaml::Value) -> Result<Option<(String, String)>, String> {
    if v.is_null() {
        return Ok(None);
    }
    let map = v.as_mapping().ok_or_else(|| "not a mapping".to_string())?;
    let (mut main, mut alt) = (None, None);
    for (k, val) in map {
        let key = k.as_str().ok_or_else(|| format!("non-string key {k:?}"))?;
        let s = val.as_str().ok_or_else(|| format!("{key} is not a string"))?;
        let ok = !s.is_empty()
            && s.len() <= MAX_DISPLAY_UUID_LEN
            && s.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'));
        if !ok {
            return Err(format!("{key} {s:?} is not a display id"));
        }
        match key {
            "main" => main = Some(s.to_string()),
            "alt" => alt = Some(s.to_string()),
            other => return Err(format!("unknown key {other:?}")),
        }
    }
    match (main, alt) {
        (Some(m), Some(a)) if m != a => Ok(Some((m, a))),
        (Some(_), Some(_)) => Err("main and alt are the same id".to_string()),
        _ => Err("both main and alt are required".to_string()),
    }
}

// HID constants (airplay_receiver_main.c).
const HID_VENDOR_ID: i64 = 0x05AC;
const HID_UID_TOUCHSCREEN: u32 = 0x01;
const HID_UID_MEDIA_BUTTONS: u32 = 0x02;
const HID_UID_DPAD: u32 = 0x03; // CarPlay D-Pad (uid 3) — gated behind CARPLAY_DPAD (incident guard)
const HID_UID_KNOB: u32 = 0x04; // CarPlay rotary Knob (uid 4) — gated behind CARPLAY_KNOB; this is the
                                // device the CarPlay Simulator drives ALL of its "hardware" navigation
                                // through (wheel rotation AND the four arrows AND select), not the D-Pad.
const HID_UID_CLUSTER_KNOB: u32 = 0x06; // Cluster knob (uid 6) — gated behind the pushed `cluster_knob`
                                        // flag (`ultraprobe.clusterknob`); bound to the ALT/cluster
                                        // display uuid, emitted only when the alt display is present.
const HID_UID_TELEPHONY: u32 = 0x05; // CarPlay Telephony (uid 5) — gated behind CARPLAY_TELEPHONY;
                                     // Hook Switch / Flash / Drop / Mute / DTMF keypad (Apple HIDTelephony).
const HID_PRODUCT_TOUCHSCREEN: i64 = 0x0001;
const HID_PRODUCT_MEDIA_BUTTONS: i64 = 0x0002;
const HID_PRODUCT_DPAD: i64 = 0x0003;
const HID_PRODUCT_KNOB: i64 = 0x0004;
const HID_PRODUCT_TELEPHONY: i64 = 0x0005;
const HID_PRODUCT_CLUSTER_KNOB: i64 = 0x0006;
const HID_COUNTRY_CODE: i64 = 0;

/// Static description of this receiver.
#[derive(Debug, Clone)]
pub struct DeviceConfig {
    pub device_id: String,
    pub name: String,
    pub model: String,
    pub source_version: String,
    pub firmware_revision: String,
    pub manufacturer: String,
    /// HomeKit pairing identity (`pi`) — the accessory identifier used in pairing.
    pub pairing_identity: String,
    /// 64-bit AirPlay feature bitmap.
    pub features: u64,
    /// AirPlay status flags.
    pub status_flags: u64,
    pub display_width: i64,
    pub display_height: i64,
    /// Negotiated max frame rate advertised in `displays[].maxFPS` (host YAML `maxFPS`; iOS caps its
    /// encode at this). Default 60.
    pub max_fps: i64,
    /// Main-stream **safe area** — the inset rectangle inside the coded resolution where CarPlay keeps
    /// its interactive UI (for curved/occluded panels). Absolute px `(originX, originY, width, height)`.
    /// `None` = full-bleed (safeArea == the whole panel, the default). Set from the host YAML
    /// `mainVideoStream.viewAreas[0].safeArea`; iOS honors it only if `viewAreas` is echoed in the
    /// SETUP `enabledFeatures` (the `CARPLAY_VIEWAREAS` lever). See [`view_areas`].
    pub main_safe_area: Option<(i64, i64, i64, i64)>,
    /// `drawUIOutsideSafeArea` for the main stream (true = UI may draw in the viewArea↔safeArea gap).
    pub main_draw_outside_safe: bool,
    /// A SECOND main view area (the CarPlay Dock "resize" button), in panel pixels, from the host
    /// YAML `mainVideoStream.viewAreas[1].viewArea` (+ our `initial` extension key). MAIN stream
    /// only — `view_areas` gates the second-area block on the type-110 display and Apple's
    /// `_AirPlayScreenDictSetViewAreas` gates the per-area flags on `type == 110`, so the alt/cluster
    /// stream never carries one. `None` = the shipped single-area declaration (or, with NO host
    /// config in force — [`Self::host_configured`] false — the `CARPLAY_VIEWAREA2` bench lever,
    /// which [`view_area_2`] consults only then).
    /// Carried here POSITIVE-ONLY (`ViewArea2::is_positive`); containment against the panel is
    /// checked — and refused loudly — in [`view_area_2`], the same gate the lever goes through.
    pub main_view_area_2: Option<ViewArea2>,
    /// `viewAreaStatusBarEdge` for the main display's first view area (0 Auto / 1 Bottom / 2 Driver),
    /// from the pushed `viewAreas[0].statusBarEdge`. Type-110 only; never emitted on the alt display.
    pub main_status_bar_edge: i64,
    /// The same for the second main view area (`viewAreas[1].statusBarEdge`).
    pub main_status_bar_edge_2: i64,
    /// `(widthPhysical, heightPhysical)` in mm for the main display, from the pushed
    /// `mainDisplayPanel.physicalDimensions`. `(0, 0)` = unknown.
    pub main_physical_mm: (i64, i64),
    /// The same for the alt display (`altDisplayPanels[0].physicalDimensions`).
    pub alt_physical_mm: (i64, i64),
    /// Alt/cluster-stream safe area + draw-outside flag (same semantics, applied to the type-111 display).
    pub alt_safe_area: Option<(i64, i64, i64, i64)>,
    pub alt_draw_outside_safe: bool,
    /// Alt/cluster-stream `maxFPS`. Separate from [`Self::max_fps`] because the host YAML has a
    /// per-stream `altVideoStreams[0].maxFPS` — which was PARSED AND THEN IGNORED until 2026-07-30:
    /// the alt display's `maxFPS` was written from the MAIN stream's value, so the alt-FPS picker in
    /// the Settings window did nothing. 0 = fall back to `max_fps` (prior behaviour).
    pub alt_max_fps: i64,
    /// The advertised CarPlay audio capability set — exactly what `/info` `audioFormats` emits. Defaults
    /// transport-gated (see [`default_audio_formats`]); a host YAML `audio.preset`/`audio.formats`
    /// section overrides it (see [`crate::vehicle_config`]). This is the YAML-driven HU audio config.
    pub audio_formats: Vec<AudioFormatSpec>,
    /// `/info` `limitedUIElements` — which UI elements iOS restricts when limited-UI mode is on
    /// (R14G17 `AirPlayCommon.h:1007`, "[Array] List of UI elements that are affected in limited UI
    /// mode"). Set from the host YAML `limitedUIConfig`; see
    /// [`crate::vehicle_config::LimitedUiConfig`] for the six valid names and their exact order.
    ///
    /// EMPTY = omit the key entirely, which is the pre-2026-07-30 behaviour: iOS then applies its own
    /// default restriction set. This list does NOT enable limited UI — that is the runtime
    /// `/command setLimitedUI {limitedUI:bool}` ([`crate::events::send_set_limited_ui`]), which works
    /// with or without this key.
    pub limited_ui_elements: Vec<String>,
    /// OEM icon (the vehicle-maker logo on the CarPlay home screen), as a MULTI-RESOLUTION set —
    /// `(decoded PNG bytes, widthPixels, heightPixels)` per entry. Apple's `AppStub` emits 120/180/256
    /// ("for each required size"); a single size renders the label but not the image on-device
    /// (2026-08-02). Empty ⇒ emit no icon keys (byte-identical `/info`).
    /// See [`crate::vehicle_config::OemIconConfig`]. Emitted as `oemIcons`/`oemIconLabel`/`oemIconVisible`.
    pub oem_icons: Vec<(Vec<u8>, i64, i64)>,
    pub oem_icon_label: String,
    pub oem_icon_visible: bool,
    /// `rightHandDrive` — the steering side, as an `/info` BOOLEAN.
    ///
    /// This is an **Info Message key**, not a `VehicleConfig` key, which is the whole reason it was
    /// missing: the app used to emit `rightHandDrive` inside the pushed VehicleConfig YAML, nothing
    /// here parsed it, and on 2026-09-02 it was dropped as dead weight — the premise ("no consumer")
    /// was right and the conclusion ("CarPlay has no key for it") was wrong. Apple's licensed
    /// R14G17 source is explicit (`AppleCarPlay/Sources/AirPlayCommon.h`):
    ///     `// [Boolean] Whether or not to use right-hand drive mode.`
    ///     `#define kAirPlayKey_RightHandDrive "rightHandDrive"`
    /// and the Integration Guide lists it among the Info Message keys beside `oemIconVisible` and
    /// `OSInfo`. Default `false` (left-hand drive), and emitted UNCONDITIONALLY like Apple's own
    /// stack — it is a plain boolean, so there is no absent-means-default subtlety to preserve.
    pub right_hand_drive: bool,
    /// A host-pushed `VehicleConfig` is IN FORCE for this connection — set by
    /// [`crate::vehicle_config::VehicleConfig::apply`], which runs only on carplayd's parse-SUCCESS
    /// path. `false` on every no-config / rejected-config path (carplayd's `base_device_config`).
    ///
    /// Read by the second-view-area resolution ([`view_area_2`]): the `CARPLAY_VIEWAREA2` /
    /// `/tmp/carplay_viewarea2` bench lever is consulted ONLY when this is `false`, i.e. when there
    /// is genuinely no app-pushed config to be subordinate to (docs/carplay/04_CAPABILITIES_AND_CONFIG.md
    /// §2, D3 2026-10-19). Before that a pushed config that declared ONE area still picked the
    /// lever's rect up off the box.
    pub host_configured: bool,
    /// Pushed `cluster_knob` ([`crate::vehicle_config`], `ultraprobe.clusterknob`): advertise a
    /// cluster knob `hidDevices[]` entry (uid 6, Apple's exact [`knob_descriptor`] bytes) bound to
    /// the ALT/cluster display uuid. [3P] LIVI binds a "LIVI Cluster Knob" to the cluster display
    /// uuid (`livi-cp/src/info.rs` `add_display_panels`, `hid.rs` `cluster_knob_device`); it emits
    /// that device only alongside a cluster display, which is why the box emits it ONLY when the
    /// alt display is present (no dangling `displayUUID` foreign key). Default `false` ⇒ no entry,
    /// byte-identical `/info`.
    pub cluster_knob: bool,
}

impl Default for DeviceConfig {
    /// The values the proven C stack advertises (conf + AirPlayGetFeatures/Name).
    fn default() -> Self {
        Self {
            device_id: "00:11:22:33:44:55".into(),
            name: "CarPlay".into(), // AirPlayGetDeviceName is hardcoded to "CarPlay"
            model: "carlink_linux-1.00".into(),
            source_version: "320.17".into(),
            firmware_revision: "1.0".into(),
            manufacturer: "carlink_linux".into(),
            pairing_identity: "00:11:22:33:44:55".into(),
            // `/info` features = 0x44440B80,0x61 — the EXACT genuine CCPA head-unit value, and identical
            // to the proven-working C carplayd (`AirPlayGetFeatures`). Low word already carries the audio
            // capability bits: Audio(9) | RedundantAudio(11) | AudioPCM(18) | AudioUnencrypted(22) |
            // AudioAES_128_MFi_SAPv1(26); high word 0x61 = Car(32) | CarPlayControl(37) | HKPairing(38).
            // REVERTED 2026-07-02 (7-agent reconciliation): a prior edit added AAC-LC bit 20 (→0x44540B80)
            // on an ipsw-trace hypothesis, but the ACTUAL working CCPA capture ran WITHOUT bit 20 and still
            // routed AAC-LC media — AAC-LC is advertised via the audioFormats `media` entry, not this bit.
            // Match the proven value exactly; do not re-add bit 20 without a grounded, tested reason.
            features: 0x0000_0061_4444_0B80,
            status_flags: 0x4,
            display_width: 1920,
            display_height: 720,
            max_fps: 60,
            main_safe_area: None,
            main_draw_outside_safe: false,
            main_view_area_2: None,
            main_status_bar_edge: 0,
            main_status_bar_edge_2: 0,
            main_physical_mm: (0, 0),
            alt_physical_mm: (0, 0),
            alt_safe_area: None,
            alt_draw_outside_safe: false,
            alt_max_fps: 0, // 0 = inherit max_fps
            // Transport-gated default (PCM wired / 8-entry AAC wireless). A YAML `audio:` section
            // overrides this in `VehicleConfig::apply`. Kept a live env check (not a const) so the wired
            // vs wireless launcher picks the right default with no YAML — the proven behavior.
            audio_formats: default_audio_formats(),
            // Empty by default: omit `limitedUIElements` and let iOS use its own default set.
            limited_ui_elements: Vec::new(),
            // Empty by default: no OEM icon → the oemIcon* keys are omitted from `/info`.
            oem_icons: Vec::new(),
            oem_icon_label: String::new(),
            oem_icon_visible: false,
            right_hand_drive: false,
            host_configured: false,
            cluster_knob: false,
        }
    }
}

/// HID touchscreen report descriptor (C `HIDTouchScreenSingleCreateDescriptor`): a fixed template
/// with the X/Y logical maxima patched to `width`/`height` (little-endian) at offsets 39/40 + 52/53.
fn touchscreen_descriptor(width: u16, height: u16) -> Vec<u8> {
    let mut d: Vec<u8> = vec![
        0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01, // Digitizer / Touch Screen / Collection(App)
        0x05, 0x0D, 0x09, 0x22, 0xA1, 0x02, // Digitizer / Finger / Collection(Logical)
        0x05, 0x0D, 0x09, 0x33, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81,
        0x02, // Touch bit
        0x75, 0x07, 0x95, 0x01, 0x81, 0x01, // 7-bit constant pad
        0x05, 0x01, 0x09, 0x30, 0x15, 0x00, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x01, 0x81,
        0x02, // X
        0x09, 0x31, 0x15, 0x00, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x01, 0x81, 0x02, // Y
        0xC0, 0xC0, // End, End
    ];
    d[39] = width as u8;
    d[40] = (width >> 8) as u8;
    d[52] = height as u8;
    d[53] = (height >> 8) as u8;
    d
}

/// HID two-finger touchscreen descriptor (C `HIDTouchScreenMultiCreateDescriptor`,
/// `Platform/HIDTouchScreen.c:140`), transcribed byte for byte from the licensed R14G17 source.
///
/// It is the single-finger template with a second `Finger` logical collection appended, and a
/// `Usage (Transducer Index)` byte (0x09 0x38, Report Size 8) added ahead of each finger's touch
/// bit. That index is how iOS tracks a contact's identity across reports.
///
/// Apple declares exactly TWO fingers. That is the whole capability — enough for pinch, zoom and
/// rotate, which is what Maps needs — and it is deliberately not extended: there is no licensed
/// reference for a wider shape, and a guessed HID descriptor is what broke this box on 2026-07-06.
///
/// The four geometry patch sites are Apple's own offsets (`HIDTouchScreen.c:232-238`): width at
/// 0x2F/0x30 and 0x6E/0x6F, height at 0x3C/0x3D and 0x7B/0x7C — each finger carries its own
/// logical maxima, so all four must be patched or the second contact reports in a different
/// coordinate space than the first.
fn touchscreen_multi_descriptor(width: u16, height: u16) -> Vec<u8> {
    let finger: [u8; 63] = [
        0x05, 0x0D, 0x09, 0x22, 0xA1, 0x02, // Digitizer / Finger / Collection(Logical)
        0x05, 0x0D, 0x09, 0x38, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02, // Transducer Index (8 bit)
        0x09, 0x33, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02, // Touch bit
        0x75, 0x07, 0x95, 0x01, 0x81, 0x01, // 7-bit constant pad
        0x05, 0x01, 0x09, 0x30, 0x15, 0x00, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x01, 0x81,
        0x02, // X
        0x09, 0x31, 0x15, 0x00, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x01, 0x81, 0x02, // Y
        0xC0, // End Collection (Finger)
    ];
    let mut d: Vec<u8> = vec![0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01]; // Digitizer / Touch Screen / Collection(App)
    d.extend_from_slice(&finger);
    d.extend_from_slice(&finger);
    d.push(0xC0); // End Collection (Application)

    // Apple's literal offsets, asserted rather than computed so a transcription slip cannot silently
    // patch the wrong byte. Each site must be the 0xFF of a `Logical Maximum (0x7FFF)` placeholder.
    for (lo, hi, v) in [
        (0x2F, 0x30, width),
        (0x3C, 0x3D, height),
        (0x6E, 0x6F, width),
        (0x7B, 0x7C, height),
    ] {
        debug_assert_eq!(
            (d[lo], d[hi]),
            (0xFF, 0x7F),
            "multi descriptor patch site {lo:#x} is not a 0x7FFF placeholder"
        );
        d[lo] = v as u8;
        d[hi] = (v >> 8) as u8;
    }
    d
}

/// HID media-buttons report descriptor (C `HIDMediaButtonsCreateDescriptor`), fixed.
fn media_buttons_descriptor() -> Vec<u8> {
    // Consumer-Control ARRAY device (uid 2) — MEDIA TRANSPORT ONLY. Report = a single byte index into
    // this usage list (0 = released). This is the proven, device-verified media descriptor; Home /
    // Back / D-pad navigation live on the separate uid-3 D-Pad device (HIDDPadCreateDescriptor) instead,
    // because CarPlay's list Select needs a Generic-Desktop Button which a Consumer array can't express
    // (2026-07-12: a Consumer-array Home+Menu extension made the focus
    // overlay appear but Up/Down didn't scroll and Menu-Pick didn't select).
    vec![
        0x05, 0x0C, 0x09, 0x01, 0xA1, 0x01, // Consumer / Consumer Control / Collection(App)
        0x15, 0x00, 0x25, 0x05, 0x05, 0x0C, // Logical Min 0 / Max 5 / Consumer
        0x0A, 0x00, 0x00, // Usage 0 (unassigned)
        0x0A, 0xB0, 0x00, // Play
        0x0A, 0xB1, 0x00, // Pause
        0x0A, 0xCD, 0x00, // Play/Pause
        0x0A, 0xB5, 0x00, // Next
        0x0A, 0xB6, 0x00, // Previous
        0x75, 0x08, 0x95, 0x01, 0x81, 0x00, // Report Size 8 / Count 1 / Input(Array)
        0xC0, // End
    ]
}

/// The CarPlay **D-Pad** HID device (uid 3) — Apple's EXACT `HIDDPadCreateDescriptor` bytes
/// (0x27 = 39 B), read verbatim from the Xcode-local CarPlaySDK (`_HIDDPadCreateDescriptor.
/// kDescriptorTemplate` @ file offset 0x2dd6ec). This is the DISCRETE directional pad — distinct
/// from the rotary Knob (`HIDKnobCreateDescriptor`, a relative wheel + nudge), which is a SEPARATE
/// device for a physical rotating encoder and is NOT what a Up/Down/Left/Right/Select pad is.
///
/// A Consumer **variable bitfield** (NOT an array), report = **2 bytes**. Bit map verified against
/// `HIDDPadFillReport` disassembly:
///   byte0: bit0 = AC Home (0x0223) · bit1 = AC Back (0x0224) · bits 2-7 pad
///   byte1: bit0 = Menu (0x40) · bit1 = Menu Pick/**Select** (0x41) · bit2 = Menu Up (0x42)
///          bit3 = Menu Down (0x43) · bit4 = Menu Left (0x44) · bit5 = Menu Right (0x45) · bits 6-7 pad
///
/// The earlier attempt put these usages in the media Consumer ARRAY (report = one index); CarPlay's
/// HID parser only routes them as D-pad navigation from THIS exact variable-bitfield device — which
/// is why Menu Up/Down and Menu-Pick did nothing from the array (2026-07-12).
///
/// ⚠️ This is a THIRD hidDevices entry. The 2026-07-06 INCIDENT (a GUESSED knob descriptor broke
/// reconnect) is why this uses Apple's exact bytes; hardware-validate that the session still
/// establishes, and if it ever regresses, drop this device (return to 2) as the first step.
fn dpad_descriptor() -> Vec<u8> {
    vec![
        0x05, 0x0C, 0x09, 0x01, 0xA1, 0x01, // Consumer / Consumer Control / Collection(App)
        0x15, 0x00, 0x25, 0x01, 0x75, 0x01, // Logical Min 0 / Max 1 / Report Size 1
        0x0A, 0x23, 0x02, 0x0A, 0x24, 0x02, // Usage AC Home (0x0223) / AC Back (0x0224)
        0x95, 0x02, 0x81, 0x02, // Count 2 / Input(Var) — byte0 bits 0-1
        0x95, 0x06, 0x81, 0x01, // Count 6 / Input(Const) — byte0 pad
        0x19, 0x40, 0x29,
        0x45, // Usage Min 0x40 / Max 0x45 (Menu / Pick / Up / Down / Left / Right)
        0x95, 0x06, 0x81, 0x02, // Count 6 / Input(Var) — byte1 bits 0-5
        0x95, 0x02, 0x81, 0x01, // Count 2 / Input(Const) — byte1 pad
        0xC0, // End
    ]
}

/// Apple's exact `HIDKnobCreateDescriptor` (70 bytes, byte-for-byte from the shipping
/// CarPlaySDK.framework — the "full" knob, logged length 70). This is the device the CarPlay Simulator
/// drives ALL of its hardware navigation through: rotation moves the selector, the two signed X/Y axes
/// carry the four arrows (±127 = a nudge), and the Select button picks the highlighted item.
///
/// Report = 4 bytes: [0] bit0 Select · bit1 AC-Home · bit2 AC-Back (+5 pad); [1] X (signed −127..127,
/// left/right nudge); [2] Y (signed, down/up nudge); [3] Wheel (RELATIVE signed, ±1 per detent).
///
/// ⚠️ FOURTH hidDevices entry — same reconnect-incident class as the D-Pad (2026-07-06). These are
/// Apple's EXACT bytes (the incident was a GUESSED descriptor) — **VERIFIED byte-for-byte against
/// R14G17 `Platform/HIDKnob.c::HIDKnobCreateDescriptor` on 2026-08-10: all 70 bytes identical**, so
/// this is no longer a claim. Gated behind CARPLAY_KNOB, default off,
/// instantly revertible (drop back to the proven 2-device set). Hardware-validate reconnect before use.
#[rustfmt::skip]
fn knob_descriptor() -> Vec<u8> {
    vec![
        0x05, 0x01, 0x09, 0x08, 0xA1, 0x01, // Generic Desktop / Multi-axis Controller / Collection(App)
        0x05, 0x09, 0x09, 0x01, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02, // Button 1 (Select) → byte0 bit0
        0x05, 0x0C, 0x0A, 0x23, 0x02, 0x0A, 0x24, 0x02, 0x95, 0x02, 0x81, 0x02, // Consumer AC Home/Back → byte0 bits 1-2
        0x95, 0x05, 0x81, 0x01, // byte0 pad (5 bits)
        0x05, 0x01, 0x09, 0x01, 0xA1, 0x00, // Generic Desktop / Pointer / Collection(Physical)
        0x09, 0x30, 0x09, 0x31, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x02, 0x81, 0x02, 0xC0, // X,Y signed 8-bit → bytes 1,2
        0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06, 0xC0, // Wheel signed RELATIVE → byte3
    ]
}

/// Apple's EXACT telephony HID descriptor (R14G17 `HIDTelephony.c` `HIDTelephonyCreateDescriptor`)
/// — **VERIFIED byte-for-byte 2026-08-10: all 57 bytes identical.** One 8-bit ARRAY report: the value is a 1-based index into the usage list —
/// 0 = release, 1 = Hook Switch (answer/off-hook), 2 = Flash, 3 = Drop (end/hang-up), 4 = Mute,
/// 5..14 = DTMF 0..9, 15 = `*`, 16 = `#`, 17 = Delete. Gated behind CARPLAY_TELEPHONY (a FIFTH
/// hidDevices entry — same reconnect-incident class as the D-Pad/Knob; default off, instantly revertible).
#[rustfmt::skip]
fn telephony_descriptor() -> Vec<u8> {
    vec![
        0x05, 0x0B, 0x09, 0x07, 0xA1, 0x01, // Usage Page (Telephony) / Telephony Keypad / Collection(App)
        0x15, 0x00, 0x25, 0x11,             // Logical min 0, max 17
        0x05, 0x0B,                         // Usage Page (Telephony)
        0x09, 0x00, 0x09, 0x20, 0x09, 0x21, 0x09, 0x26, 0x09, 0x2F, // Unassigned/HookSwitch/Flash/Drop/Mute
        0x09, 0xB0, 0x09, 0xB1, 0x09, 0xB2, 0x09, 0xB3, 0x09, 0xB4, // PhoneKey 0-4
        0x09, 0xB5, 0x09, 0xB6, 0x09, 0xB7, 0x09, 0xB8, 0x09, 0xB9, // PhoneKey 5-9
        0x09, 0xBA, 0x09, 0xBB,             // PhoneKey Star / Pound
        0x05, 0x07, 0x09, 0x2A,             // Usage Page (Keyboard) / Keyboard DELETE
        0x75, 0x08, 0x95, 0x01, 0x81, 0x00, // Report Size 8, Count 1, Input (Data,Array,Absolute)
        0xC0,                               // End Collection
    ]
}

/// One HID-device dict (C `AirPlayInfoArrayAddHIDDevice`): `uuid` is the UID as uppercase hex.
/// ⚠️ EVERY HID device binds to the single `DISPLAY_UUID`, and that is a ONE-WAY DOOR.
///
/// `hidDevices[].displayUUID` is a foreign key into `displays[].uuid`, and the association is
/// established EXACTLY ONCE, at `/info` time. `AirPlayReceiverSessionSendHIDReport`
/// (R14G17 `AirPlayReceiverSession.c:5404-5422`) puts only the HID uid and the report bytes on the
/// wire — there is no display or stream selector. So if every declared HID device points at the main
/// display, no report can EVER reach an alt display, and no later message or config can recover it
/// (docs/carplay/03_SDK_GROUND_TRUTH.md §2, established by disassembling all seven `_AirPlayInfoArrayAddHIDDevice` call sites).
///
/// This is CORRECT as things stand — we advertise one display (type 110) and the alt/cluster stream
/// (111) is forward-gated default-OFF, so there is no second input target. It becomes a REAL limit
/// the moment anyone wants input on the cluster (a knob driving cluster content, say).
///
/// Two further traps from the same source, for whoever does that work:
///   * Apple builds HID PER VIDEO STREAM — each stream gets a complete independent device set, and
///     the binding key is the VIDEO-STREAM uuid (the `type: 111` entry's `uuid`), NOT
///     `displayPanels[].uid`.
///   * IDs are allocated at RUNTIME by a counter carried across streams, and `steeringWheelID`
///     consumes an id while emitting NO device — so the emitted ids are not dense. Replicate the
///     allocator; never hardcode `1..4 / 5..8`, and bind by id rather than array index (Apple's own
///     emission order is not stable).
fn hid_device(uid: u32, name: &str, product_id: i64, descriptor: Vec<u8>) -> Value {
    hid_device_on(uid, name, product_id, descriptor, display_uuid())
}

/// As [`hid_device`] but bound to an explicit `displayUUID`. The ONLY caller that passes a
/// non-main display is the cluster knob (`ultraprobe.clusterknob`), which binds to
/// [`alt_display_uuid`] — the type-111 entry's uuid, i.e. the cluster VIDEO-STREAM uuid Apple keys
/// HID by (the trap documented on [`hid_device`]). It is emitted only when the alt display exists,
/// so the foreign key never dangles.
fn hid_device_on(uid: u32, name: &str, product_id: i64, descriptor: Vec<u8>, display: String) -> Value {
    let mut d = Dictionary::new();
    d.insert("uuid".into(), Value::String(format!("{uid:X}")));
    d.insert("name".into(), Value::String(name.into()));
    d.insert("displayUUID".into(), Value::String(display));
    d.insert("hidProductID".into(), Value::Integer(product_id.into()));
    d.insert("hidVendorID".into(), Value::Integer(HID_VENDOR_ID.into()));
    d.insert(
        "hidCountryCode".into(),
        Value::Integer(HID_COUNTRY_CODE.into()),
    );
    d.insert("hidDescriptor".into(), Value::Data(descriptor));
    Value::Dictionary(d)
}


/// A second MAIN view area, as resolved from the pushed config or the bench lever AFTER validation
/// against the panel.
///
/// APP-DRIVEN SINCE 2026-09-05 (docs/carplay/04_CAPABILITIES_AND_CONFIG.md doctrine): the pushed
/// YAML's `videoStreamsConfig.mainVideoStream.viewAreas[1].viewArea` is the SOURCE
/// ([`DeviceConfig::main_view_area_2`], filled by `vehicle_config::VehicleConfig::apply`). The bench
/// lever below is the APP-LESS fallback and is consulted only when NO host config is in force
/// ([`DeviceConfig::host_configured`] false) — a pushed config that declares one area declares one
/// area, whatever is on the box (corrected 2026-10-19, D3: until then the lever was read whenever
/// the config merely carried no second area, i.e. with the app connected). A config-sourced area
/// gets the SAME containment check ([`view_area_2`]), and a REFUSED config area declares one area
/// rather than falling through to stale on-box lever state.
///
/// BENCH LEVER (2026-09-05): a SECOND main view area, so the CarPlay Dock's resize button can be
/// exercised on real hardware on an app-less box. With the app connected use its door instead
/// (`viewarea arm <WxH@X,Y>` + `save` on the macOS ControlServer); the one thing only the lever can
/// express is `:initial`, which is therefore app-less-only.
///
/// `CARPLAY_VIEWAREA2=WxH@X,Y` (env, or the on-box file `/tmp/carplay_viewarea2`) declares a second
/// area at that rect and sets `viewAreaTransitionControl: true` on BOTH areas, which is what makes
/// iOS offer the button (`CARScreenViewArea.displaysTransitionControl`; WWDC 2019-252: "CarPlay can
/// provide an Always Available button for the user to trigger a resize request from within the
/// CarPlay UI"). A trailing `:initial` makes it the STARTING area (`initialViewArea: 1`), so the
/// session begins collapsed and the first press enlarges to the full panel.
///
/// UNSET IS THE DEFAULT AND EMITS EXACTLY WHAT IT DID BEFORE — one area, `transitionControl: false`,
/// `initialViewArea: 0`, `adjacentViewAreas: []`. That matters: the single-area `/info` is byte-pinned
/// by a fixture test and by a live session that works. A lever that fails validation ALSO emits the
/// default (and says so) — never a half-armed shape.
///
/// DEVICE-PROVEN GOOD (2026-09-05, `box-20260905-033634.log`, 2400x960 panel, wireless):
/// `1600x960@800,0` — two areas, `initialViewArea: 0`, `adjacentViewAreas: [1]`, cornerMasks on.
/// iOS negotiated `viewAreas`, showed the Dock button, sent `requestViewArea` per press, and the
/// answer (`events::request_view_area`) moved the picture — 255 rect updates, coded size constant.
///
/// DEVICE-PROVEN BAD, SAME NIGHT (`box-20260905-034729.log` wireless, `-035236.log` wired):
/// `1416x842@492,59:initial`. Both arms: iOS TEARDOWN in the same millisecond as RECORD's
/// session-focus handshake, BEFORE iOS sent its own screen SETUP (wired sent nothing after RECORD at
/// all; wireless got only the DataStream-130 SETUP out). The `RTSP/1.0 400` logged by `events` is
/// one of the two handshake commands (`requestUI`/`changeModes`) being answered by an endpoint that
/// was already tearing down — the same two commands succeeded in the good run — so the 400 is a
/// SYMPTOM of the declaration being refused, not a command problem. The wired run's config CRC was
/// identical to the good run's (`cfg_crc=0xc10656bd`), so the lever spec is the only variable.
///
/// Three things were wrong with what that spec declared, and this type now makes each impossible:
///  1. On the wireless arm the panel was 1416x842, so the area extended to 1908x901 — OUTSIDE the
///     panel. The old parser checked only `w>0 && h>0 && x>=0 && y>=0`. Containment is now
///     enforced against the panel ([`view_area_2`]) and a refusal is logged.
///  2. `adjacentViewAreas` was the constant `[1]` regardless of which area was initial, so with
///     `:initial` the starting area was declared adjacent to ITSELF and nothing else — no area to
///     go to. CarKit models this as a single `CARScreenInfo.adjacentViewArea` next to
///     `currentViewArea` (`reference/ios27_extract/headers/CarKit/CarKit/CARScreenInfo.h:39-40`);
///     current == adjacent is degenerate. Adjacency is now DERIVED from the initial area
///     ([`ViewArea2::adjacent_from_initial`]) and can never contain it.
///  3. ~~1416x842 is below a CarPlay minimum area size.~~ **SOLVED 2026-09-05: it was the ODD
///     ORIGIN Y (59).** All four values — x, y, width, height — must be EVEN, or iOS returns
///     `-16720 kFigEndpointError_InvalidParameter` from `carEndpoint_copyScreenInfo:7001` and tears
///     the session down (HEVC 4:2:0 cannot express an odd extent). One-pixel proof: `356x400@240,760`
///     renders, `357x400@240,760` tears down; `600x400@240,761` (odd Y only) tears down.
///     The `385 * 0.65 * scale` floor this item used to cite is REFUTED as the gate — it
///     mispredicts `480x400`, `400x400` and `384x400`, all of which render. A real but much smaller
///     floor exists (measured 350x304 on 1080x1920) and produces a `viewAreaTooSmall` LOCKOUT, NOT a
///     teardown — a different failure class. The SHIPPING minimum is the owner's product floor,
///     800x480 landscape / 480x800 portrait (`ViewArea2Rule` in the macOS app).
///
/// DEVICE-PROVEN, PORTRAIT + cornerMasks OFF (2026-09-05, `box-20260905-051923.log`, 1080x1920
/// wireless): `1080x1600@0,160` — declared, projected, button pressed, picture resized. This is the
/// first hardware run of the `masks == false` branch below, where BOTH areas carry their own nested
/// panel-coordinate `safeArea`; iOS accepts it. So cornerMasks is orthogonal to view-area
/// acceptance. The area touches no panel edge, which also refutes the "must touch a vertical edge"
/// rule that had been inferred from three landscape points.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ViewArea2 {
    pub x: i64,
    pub y: i64,
    pub w: i64,
    pub h: i64,
    /// `:initial` (lever) / `initial: true` (YAML entry) — the session STARTS in this area (index 1)
    /// rather than the full panel (index 0).
    pub initial: bool,
}

impl ViewArea2 {
    /// Is the rect declarable at all? `w > 0 && h > 0 && x >= 0 && y >= 0`. A zero dimension trips
    /// iOS's `Pixel display view dimension(s) set to 0` validator — a teardown, not a warning. The
    /// lever parser applies this before constructing; `vehicle_config::apply` applies it to decide
    /// whether a YAML entry carries an area at all (an all-zero `viewArea` is "absent", not a fault).
    pub fn is_positive(&self) -> bool {
        self.w > 0 && self.h > 0 && self.x >= 0 && self.y >= 0
    }
}

impl ViewArea2 {
    /// Display-level `initialViewArea`: 1 only with `:initial`, else 0.
    pub fn initial_index(&self) -> i64 {
        if self.initial { 1 } else { 0 }
    }

    /// Display-level `adjacentViewAreas`: the ONE other area, reachable from the initial one. Derived,
    /// never hardcoded — the failing declaration listed the starting area as adjacent to itself
    /// (see the type doc, item 2). With two areas this is simply "the other index", the same rule
    /// `events::request_view_area` applies when it answers a switch.
    pub fn adjacent_from_initial(&self) -> Vec<i64> {
        vec![1 - self.initial_index()]
    }
}

/// Parse a lever spec `WxH@X,Y[:initial]`. Pure — no env, no panel — so it is unit-testable; the
/// panel-containment check lives in [`ViewArea2::contained_in`], applied by [`view_area_2`].
/// Returns `None` for anything malformed or with a zero/negative dimension (the `Pixel display view
/// dimension(s) set to 0` validator failure is a teardown, not a warning).
fn parse_view_area_2(spec: &str) -> Option<ViewArea2> {
    let spec = spec.trim();
    let (spec, initial) = match spec.strip_suffix(":initial") {
        Some(s) => (s.trim(), true),
        None => (spec, false),
    };
    let (size, origin) = spec.split_once('@')?;
    let (w, h) = size.split_once('x')?;
    let (x, y) = origin.split_once(',')?;
    let (w, h, x, y) = (
        w.trim().parse::<i64>().ok()?,
        h.trim().parse::<i64>().ok()?,
        x.trim().parse::<i64>().ok()?,
        y.trim().parse::<i64>().ok()?,
    );
    (w > 0 && h > 0 && x >= 0 && y >= 0).then_some(ViewArea2 { x, y, w, h, initial })
}

impl ViewArea2 {
    /// Does the area sit entirely inside a `panel_w` x `panel_h` panel? `checked_add`, not `+`, for
    /// the same reason as the safeArea filter in [`view_areas`]: the release profile has overflow
    /// checks off, and a wrapped extent would pass the very bound meant to reject it.
    pub fn contained_in(&self, panel_w: i64, panel_h: i64) -> bool {
        self.x.checked_add(self.w).is_some_and(|e| e <= panel_w)
            && self.y.checked_add(self.h).is_some_and(|e| e <= panel_h)
    }
}

/// The raw lever spec, if armed: env first, then the on-box file. The file form is what makes this
/// testable without redeploying session_supervisor.sh: write it, reconnect the phone, and carplayd
/// picks it up on its next control connection — on an APP-LESS box only (no host config in force;
/// see [`resolve_view_area_2`]). `/tmp` is tmpfs, so a box reboot reverts to the shipped
/// single-area behaviour on its own. A file left behind while an app runs is now inert rather than
/// silently mixed into the app's declaration.
fn view_area_2_spec() -> Option<String> {
    std::env::var("CARPLAY_VIEWAREA2")
        .ok()
        .or_else(|| std::fs::read_to_string("/tmp/carplay_viewarea2").ok())
}

/// Resolve the second MAIN view area against the MAIN panel: the pushed config's
/// [`DeviceConfig::main_view_area_2`] first, else — only with no host config in force — the bench
/// lever. `None` = neither source set, a host config in force that declares one area,
/// lever malformed, or refused (does not fit the panel) — every one of those emits the
/// byte-identical single-area default. Resolved ONCE per `/info` build (`build_info`) and threaded
/// through, so the refusal is logged once and every consumer (`viewAreas`, `initialViewArea`,
/// `adjacentViewAreas`, the answer policy's declared count) sees the SAME decision — the old shape
/// re-read the file from three places and the count consulted by the answer path could disagree
/// with what `/info` declared.
fn view_area_2(cfg: &DeviceConfig) -> Option<ViewArea2> {
    resolve_view_area_2(cfg, view_area_2_spec())
}

/// [`view_area_2`] with the lever spec already read, so the precedence rule is unit-testable
/// without touching the process environment or `/tmp`:
///
/// 1. A config-sourced area WINS, and a refused one declares ONE area — it does NOT fall through to
///    the lever. App intent must never mix with stale on-box state (the same rule the metadata
///    `skip` list follows): with an app connected, what the app pushed is what the phone sees.
/// 2. A host config in force ([`DeviceConfig::host_configured`]) that carries no second area
///    declares ONE area. The lever is IGNORED (and that is logged) — the same subordinate rule as
///    `levers::SubordinateLevers`. Corrected 2026-10-19: this step used to read the lever, which
///    the old comment called "app-less" although it ran with the app connected.
/// 3. Only with NO host config in force (absent / rejected — the genuinely app-less box) is the
///    lever consulted.
fn resolve_view_area_2(cfg: &DeviceConfig, lever: Option<String>) -> Option<ViewArea2> {
    let (panel_w, panel_h) = (cfg.display_width, cfg.display_height);
    if let Some(a) = cfg.main_view_area_2 {
        // `apply()` only carries positive rects, but `DeviceConfig` is a plain pub struct — keep the
        // validator here so a directly constructed config gets the same refusal as the lever.
        if !a.is_positive() {
            eprintln!(
                "[carplayd] *** pushed viewAreas[1] REFUSED — {}x{}@{},{} has a zero/negative \
                 dimension or a negative origin; declaring ONE view area ***",
                a.w, a.h, a.x, a.y
            );
            return None;
        }
        let a = refuse_unless_contained(a, panel_w, panel_h, "pushed viewAreas[1]")?;
        eprintln!(
            "[carplayd] second main view area {}x{}@{},{} initial={} from the pushed config \
             (viewAreas[1]); CARPLAY_VIEWAREA2 bench lever {}",
            a.w,
            a.h,
            a.x,
            a.y,
            a.initial,
            if lever.is_some() { "ignored" } else { "unset" }
        );
        return Some(a);
    }
    if cfg.host_configured {
        if let Some(spec) = lever {
            eprintln!(
                "[carplayd] CARPLAY_VIEWAREA2 bench lever {:?} IGNORED — a pushed config is in \
                 force and declares no second area (bench levers are no-config-only); declaring ONE \
                 view area. Arm it through the app (`viewarea arm`)",
                spec.trim()
            );
        }
        return None;
    }
    let spec = lever?;
    let Some(a) = parse_view_area_2(&spec) else {
        eprintln!(
            "[carplayd] *** CARPLAY_VIEWAREA2 REFUSED — cannot parse {:?} (want WxH@X,Y[:initial]); \
             declaring ONE view area ***",
            spec.trim()
        );
        return None;
    };
    refuse_unless_contained(a, panel_w, panel_h, "CARPLAY_VIEWAREA2")
}

/// The containment gate both sources share. `what` names the source in the refusal line — for the
/// lever it is `CARPLAY_VIEWAREA2`, which keeps that log byte-identical to what the bench matrix
/// has been grepping for.
fn refuse_unless_contained(
    a: ViewArea2,
    panel_w: i64,
    panel_h: i64,
    what: &str,
) -> Option<ViewArea2> {
    if !a.contained_in(panel_w, panel_h) {
        // 2026-09-05: `1416x842@492,59` was accepted against a 1416x842 panel and put a 1908x901
        // extent on the wire; iOS tore the session down right after RECORD.
        eprintln!(
            "[carplayd] *** {what} REFUSED — {}x{}@{},{} extends to {}x{}, outside the \
             {panel_w}x{panel_h} panel; declaring ONE view area ***",
            a.w,
            a.h,
            a.x,
            a.y,
            a.x.saturating_add(a.w),
            a.y.saturating_add(a.h)
        );
        return None;
    }
    Some(a)
}

/// How many MAIN view areas the most recently built `/info` DECLARED (1, or 2 with the bench lever
/// armed AND accepted). Published by `build_info`, not re-derived from the lever, so the answer
/// policy cannot disagree with the declaration the phone actually saw (a refused lever declares 1).
///
/// The answer policy needs this so it can refuse an index we never declared: iOS CLAMPS an
/// out-of-range `viewAreaIndex` to 0 rather than rejecting it (CarKit `Resetting to first view area …
/// out of range`), so passing a bad index through would look like a successful switch to the WRONG
/// area — the worst shape of failure, since it neither errors nor does what was asked.
pub fn declared_view_area_count() -> usize {
    DECLARED_MAIN_VIEW_AREAS.load(std::sync::atomic::Ordering::Acquire)
}

static DECLARED_MAIN_VIEW_AREAS: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(1);

/// `viewAreas` array (one entry; two on the MAIN display with a pushed `viewAreas[1]` or the bench
/// lever, see [`ViewArea2`]) for a display: a full-panel `viewArea` (the whole coded frame is
/// visible content — the video always fills the rectangle) with a `safeArea` that MAY be inset —
/// the rectangle CarPlay keeps its interactive UI inside, for curved/occluded panels.
///
/// Structure + KEY NAMES are locked to the genuine wired session
/// (`research/ios27_sdk_inventory/CAPTURE_VALIDATION_04_info_keys.md` §1.1): the entry is FLAT (rect
/// fields directly on it) with a nested `safeArea`, and the rect keys are
/// `originXPixels/originYPixels/widthPixels/heightPixels` — NOT the SDK-YAML `originX/width` names.
/// The captured cluster display showed exactly this: a full 1920-wide viewArea with a 100px-inset
/// (originX 100, width 1720) safeArea.
///
/// `safe` = the requested safe rectangle (absolute px) or `None` for full-bleed. It is VALIDATED to
/// sit within the panel; an out-of-bounds or degenerate rect falls back to full-bleed rather than
/// emitting a config iOS would reject.
/// `is_main` = this is the type-110 MAIN screen.
///
/// ⚠️ TYPE-GATING ADDED 2026-07-30. `_AirPlayScreenDictSetViewAreas` (CarPlaySDK @0x26d340) reads the
/// screen dict's `type` and emits `viewAreaTransitionControl`, `viewAreaStatusBarEdge`,
/// `viewAreaSupportsFocusTransfer` and the safeArea's `drawUIOutsideSafeArea` **only when
/// `type == 110`** (`cmp x19,#0x6e` @0x26d420 and @0x26d4e0). We were emitting the first two on the
/// type-111 ALT screen as well, where Apple emits none of them — an alt entry gets the four rect keys
/// plus a bare four-key `safeArea` and nothing else.
///
/// Also added: `viewAreaSupportsFocusTransfer`, which Apple writes UNCONDITIONALLY on every type-110
/// entry (as `false` when the feature is off). We omitted it entirely. Our knob HID device is
/// config-gated (uid-4, `levers::knob()` below) and off unless the pushed `hidConfig.knobSupport`
/// asks for it, so
/// nothing of ours needs focus transfer, but the key belongs in the shape.
fn view_areas(
    width: i64,
    height: i64,
    safe: Option<(i64, i64, i64, i64)>,
    draw_outside: bool,
    is_main: bool,
    second: Option<ViewArea2>,
    status_bar_edges: (i64, i64),
) -> Value {
    // `viewAreaStatusBarEdge` ordinals are 0..=2; anything else in a directly constructed
    // `DeviceConfig` is emitted as 0.
    let edge = |n: i64| if (0..=2).contains(&n) { n } else { 0 };
    // cornerMasks (Phase 1 experiment) is a DISPLAY-level flag (set on the `disp` dict, not here — iOS's
    // validator reads it only from displays[], never from a viewArea entry). Its ONE viewArea consequence:
    // the display that declares cornerMasks must NOT carry a `safeArea` in its viewArea, or the validator
    // hard-fails "cornerMasks flag set but a safeArea defined in viewAreas" (device-confirmed; AirPlaySender
    // disasm @0x2516d0030). So on the main view, when the lever is on, we simply OMIT safeArea. Main-only
    // (matches the type-110 gating); the alt view keeps its safeArea (it has no cornerMasks flag).
    let masks = is_main && crate::levers::cornermasks();

    let (sx, sy, sw, sh) = safe
        // `checked_add`, not `+`: the host YAML is the source of these, and an absurd `originX` near
        // i64::MAX wraps in the release profile (overflow checks off) — admitting a bogus rect through
        // the very bound that is supposed to reject it.
        .filter(|&(x, y, w, h)| {
            x >= 0
                && y >= 0
                && w > 0
                && h > 0
                && x.checked_add(w).is_some_and(|e| e <= width)
                && y.checked_add(h).is_some_and(|e| e <= height)
        })
        .unwrap_or((0, 0, width, height));

    let mut area = Dictionary::new();
    area.insert("originXPixels".into(), Value::Integer(0.into()));
    area.insert("originYPixels".into(), Value::Integer(0.into()));
    area.insert("widthPixels".into(), Value::Integer(width.into()));
    area.insert("heightPixels".into(), Value::Integer(height.into()));
    if is_main {
        // type-110 only — see the type-gating note above. `viewAreaStatusBarEdge: 0` = Auto
        // (`StatusBarEdge` ordinals: Auto=0, Bottom=1, Driver=2).
        area.insert("viewAreaTransitionControl".into(), Value::Boolean(false));
        area.insert(
            "viewAreaStatusBarEdge".into(),
            Value::Integer(edge(status_bar_edges.0).into()),
        );
        // docs/carplay/04_CAPABILITIES_AND_CONFIG.md #25: was hardcoded `false` while the app carried an `enablesFocusTransfer` toggle.
        // The lever defaults `false`, so this is byte-identical unless the owner opts in — and opting
        // in is a NEW advertisement, unvalidated on hardware, not a byte-neutral plumbing change.
        area.insert(
            "viewAreaSupportsFocusTransfer".into(),
            Value::Boolean(crate::levers::focus_transfer()),
        );
    }
    if masks {
        // cornerMasks is declared at the DISPLAY level (see the disp `cornerMasks` insert); this view
        // just OMITS safeArea, which is mandatory — iOS's carEndpoint_checkCarPlayFeatureAcceptance
        // hard-fails "cornerMasks flag set but a safeArea defined in viewAreas" if a cornerMasks display
        // has a viewArea safeArea (device-confirmed + AirPlaySender disasm @0x2516d0030). No per-view
        // cornerMasks key exists — the validator never reads one from a viewArea entry.
    } else {
        let mut safe_d = Dictionary::new();
        safe_d.insert("originXPixels".into(), Value::Integer(sx.into()));
        safe_d.insert("originYPixels".into(), Value::Integer(sy.into()));
        safe_d.insert("widthPixels".into(), Value::Integer(sw.into()));
        safe_d.insert("heightPixels".into(), Value::Integer(sh.into()));
        if is_main {
            safe_d.insert("drawUIOutsideSafeArea".into(), Value::Boolean(draw_outside));
        }
        area.insert("safeArea".into(), Value::Dictionary(safe_d));
    }

    // Second area (pushed config `viewAreas[1]`, else the bench lever — see `ViewArea2`; resolved by
    // the caller so this stays pure).
    // Main/type-110 only: the three per-area flags are gated on `type == 110` in Apple's own SDK
    // (`_AirPlayScreenDictSetViewAreas`, cmp x8,0x6e), so a cluster never carries them and must not
    // gain a second area here.
    if is_main {
        if let Some(a) = second {
            let ViewArea2 { x: x2, y: y2, w: w2, h: h2, .. } = a;
            // Both areas advertise the control: iOS offers the button per area, and an area you can
            // leave but not return to is a trap.
            area.insert("viewAreaTransitionControl".into(), Value::Boolean(true));

            let mut a2 = Dictionary::new();
            a2.insert("originXPixels".into(), Value::Integer(x2.into()));
            a2.insert("originYPixels".into(), Value::Integer(y2.into()));
            a2.insert("widthPixels".into(), Value::Integer(w2.into()));
            a2.insert("heightPixels".into(), Value::Integer(h2.into()));
            a2.insert("viewAreaTransitionControl".into(), Value::Boolean(true));
            a2.insert(
                "viewAreaStatusBarEdge".into(),
                Value::Integer(edge(status_bar_edges.1).into()),
            );
            a2.insert(
                "viewAreaSupportsFocusTransfer".into(),
                Value::Boolean(crate::levers::focus_transfer()),
            );
            if !masks {
                // The safe area is NESTED INSIDE its own view area and is expressed in PANEL
                // coordinates, like the area itself (Apple's Widescreen template: area at originX 640
                // carries a safeArea at originX 640). Full-bleed for the test — a wrong safe rect is
                // the `safeArea exceeds viewArea` class of fault and would confound the result.
                let mut sd = Dictionary::new();
                sd.insert("originXPixels".into(), Value::Integer(x2.into()));
                sd.insert("originYPixels".into(), Value::Integer(y2.into()));
                sd.insert("widthPixels".into(), Value::Integer(w2.into()));
                sd.insert("heightPixels".into(), Value::Integer(h2.into()));
                sd.insert("drawUIOutsideSafeArea".into(), Value::Boolean(draw_outside));
                a2.insert("safeArea".into(), Value::Dictionary(sd));
            }
            // Log initial + adjacency too: the 2026-09-05 regression logs recorded the rects but not
            // which area the session started in, and that was the variable under test.
            eprintln!(
                "[carplayd] view areas: 2 declared — [0] {width}x{height}@0,0, [1] {w2}x{h2}@{x2},{y2}, \
                 transitionControl=true, initialViewArea={} adjacentViewAreas={:?}",
                a.initial_index(),
                a.adjacent_from_initial()
            );
            return Value::Array(vec![Value::Dictionary(area), Value::Dictionary(a2)]);
        }
    }

    Value::Array(vec![Value::Dictionary(area)])
}

/// Declare per-display **appearance support** in a `/info` `displays[]` entry. CarPlaySDK's
/// `_AirPlayScreenDictAddUIAppearance` (@0x26d5bc) / `_AirPlayScreenDictAddMapAppearance` (@0x26d604)
/// add exactly these four int keys — `uiAppearanceMode` / `uiAppearanceSetting` / `mapAppearanceMode` /
/// `mapAppearanceSetting` — to the screen dict. WITHOUT them iOS never learns the display supports
/// appearance, so it **silently drops** the runtime `uiAppearanceUpdate` / `mapAppearanceUpdate` commands
/// for that display.
///
/// HISTORY, because the failure and the fix are easy to conflate: on 2026-08-02 the per-display
/// sun/moon did nothing while the *global* `setNightMode` (which has no per-display gate) worked —
/// that is the symptom of these four keys being absent. **CORRECTED 2026-08-11, owner-confirmed on
/// hardware: the per-display sun/moon WORKS.** So read the 08-02 line as the historical symptom of a
/// missing declaration, NOT as a standing statement that per-display appearance is broken. Anyone
/// removing these keys re-creates the 08-02 behaviour; note docs/carplay/04_CAPABILITIES_AND_CONFIG.md #25 now gates their emission on
/// `enablesUIAppearance` / `enablesMapAppearance`, so turning those toggles OFF is the supported way
/// to reproduce it deliberately.
///
/// Initial state = Light(0) / Automatic(0); the
/// runtime command then drives the live appearance. (Enum values match `events.rs`: mode Light=0/Dark=1,
/// setting Automatic=0.)
///
/// GATED SINCE docs/carplay/04_CAPABILITIES_AND_CONFIG.md #25. These were emitted unconditionally while the app shipped owner toggles
/// for both — the box deciding a value the app owns. Both levers default `true`, so an unconfigured
/// box emits exactly what it always did; only an owner deliberately turning a toggle off changes the
/// wire. The runtime senders in `events.rs` are unaffected either way.
fn add_appearance_keys(d: &mut Dictionary) {
    if crate::levers::ui_appearance() {
        d.insert("uiAppearanceMode".into(), Value::Integer(0.into()));
        d.insert("uiAppearanceSetting".into(), Value::Integer(0.into()));
    }
    if crate::levers::map_appearance() {
        d.insert("mapAppearanceMode".into(), Value::Integer(0.into()));
        d.insert("mapAppearanceSetting".into(), Value::Integer(0.into()));
    }
}

/// Build the `/info` binary plist bytes from `cfg`.
///
/// Resolves the second main view area (pushed config first, then — with no host config in force
/// only — the `CARPLAY_VIEWAREA2` bench lever) against the MAIN panel exactly once here and publishes how many main view areas the
/// result declares (see [`declared_view_area_count`]).
pub fn build_info(cfg: &DeviceConfig) -> Vec<u8> {
    let second = view_area_2(cfg);
    DECLARED_MAIN_VIEW_AREAS.store(
        if second.is_some() { 2 } else { 1 },
        std::sync::atomic::Ordering::Release,
    );
    build_info_with_view_area_2(cfg, second)
}

/// One log line with the `viewAreaStatusBarEdge` and physical-size values the last [`build_info`]
/// put on the wire for `cfg` (call after it: the second-area value is reported only when two main
/// areas were declared, the alt size only when the alt display is declared).
pub fn display_extras_log(cfg: &DeviceConfig) -> String {
    let edge = |n: i64| if (0..=2).contains(&n) { n } else { 0 };
    let mut line = format!(
        "/info display extras: main viewAreaStatusBarEdge={}",
        edge(cfg.main_status_bar_edge)
    );
    if declared_view_area_count() == 2 {
        line.push_str(&format!(" area[1]={}", edge(cfg.main_status_bar_edge_2)));
    }
    line.push_str(&format!(
        " main physical={}x{} mm",
        cfg.main_physical_mm.0, cfg.main_physical_mm.1
    ));
    if crate::levers::altscreen() {
        line.push_str(&format!(
            " alt physical={}x{} mm (alt viewAreaStatusBarEdge not emitted)",
            cfg.alt_physical_mm.0, cfg.alt_physical_mm.1
        ));
    }
    line
}

/// `build_info` with the second main view area already resolved (`None` = the shipped single-area
/// declaration). Split out so tests can drive both shapes without touching the environment.
fn build_info_with_view_area_2(cfg: &DeviceConfig, second: Option<ViewArea2>) -> Vec<u8> {
    let alt = crate::levers::altscreen().then(|| {
        (crate::levers::alt_w().unwrap_or(800), crate::levers::alt_h().unwrap_or(480))
    });
    build_info_parts(cfg, second, alt)
}

/// [`build_info_with_view_area_2`] with the alt-display lever already read (`Some((w, h))` = declare
/// the type-111 display at that size), so tests can drive the alt shape without mutating the
/// process-wide levers.
fn build_info_parts(
    cfg: &DeviceConfig,
    second: Option<ViewArea2>,
    alt: Option<(i64, i64)>,
) -> Vec<u8> {
    build_info_parts_ext(cfg, second, alt, crate::info_ext::info_extensions().as_ref())
}

/// [`build_info_parts`] with the app-pushed `/info` additions already read (`info_ext`; `None` =
/// none), so tests can drive both shapes without the process-wide state.
fn build_info_parts_ext(
    cfg: &DeviceConfig,
    second: Option<ViewArea2>,
    alt: Option<(i64, i64)>,
    extensions: Option<&Dictionary>,
) -> Vec<u8> {
    let mut d = Dictionary::new();

    // audioFormats — the 8 wireless-CarPlay entries (C `_BuildAudioFormatsArray`).
    d.insert("audioFormats".into(), Value::Array(audio_formats(cfg)));

    // modes — the InitialMode. iOS reads this at endpoint activation; without it the screen resource
    // is type=N/A → StartupFailed -17483 → teardown right after RECORD/modesChanged.
    //
    // Declare the accessory TAKES MainScreen(1) + MainAudio(2). (C: AirPlayCreateModesDictionary;
    // transferType Take=1, transferPriority NiceToHave=100, constraint Anytime=100.) Matches carplayd.
    //
    // AUDIO INVESTIGATION 2026-07-02 (DISPROVEN, kept as Take): a live decoded modesChanged showed
    // MainScreen→entity 1 (iOS owns → video) but MainAudio STAYS entity=2/permanentEntity=2 (accessory)
    // → no media routing. Hypothesis: declaring Take makes the car the permanent audio owner. Tested
    // MainAudio=Untake(2) → NO change (MainAudio still entity=2), and the working CCPA capture ALSO had
    // MainAudio permanentEntity=2 yet routed audio — so permanentEntity=2 is NORMAL and the seed
    // transferType is NOT the lever. Reverted to Take(1) to match carplayd. The real blocker is iOS's
    // routing decision (it sends disableBluetooth but never borrows our MainAudio) — see docs/ writeup.
    let mode_resource = |rid: i64| -> Value {
        let mut r = Dictionary::new();
        r.insert("resourceID".into(), Value::Integer(rid.into()));
        r.insert("transferType".into(), Value::Integer(1.into())); // Take
        r.insert("transferPriority".into(), Value::Integer(100.into())); // NiceToHave
        r.insert("takeConstraint".into(), Value::Integer(100.into())); // Anytime
        r.insert("borrowConstraint".into(), Value::Integer(100.into())); // Anytime
        Value::Dictionary(r)
    };
    let mut modes = Dictionary::new();
    modes.insert(
        "resources".into(),
        Value::Array(vec![mode_resource(1), mode_resource(2)]),
    );
    d.insert("modes".into(), Value::Dictionary(modes));

    // audioLatencies — one catch-all entry (type/audioType/sr/ss/ch omitted ⇒ applies to all).
    let mut lat = Dictionary::new();
    lat.insert("inputLatencyMicros".into(), Value::Integer(0.into()));
    lat.insert("outputLatencyMicros".into(), Value::Integer(0.into()));
    d.insert(
        "audioLatencies".into(),
        Value::Array(vec![Value::Dictionary(lat)]),
    );

    d.insert("deviceID".into(), Value::String(cfg.device_id.clone()));

    // displays — one main display (type 110) carrying a full-panel `viewAreas`+`safeArea` (matches the
    // genuine wired receiver, CAPTURE_VALIDATION_04 §1.1/Q3 — Apple always ships them). This is advertised
    // as a *capability*; it is only *activated* once the SETUP response echoes "viewAreas" in
    // `enabledFeatures` (Phase 3, with on-device validation). Advertising the structure without echoing is
    // harmless — the teardown risk runs the other way (echoing a feature whose /info structure is missing).
    // uuid == the HID displayUUID.
    let mut disp = Dictionary::new();
    disp.insert("uuid".into(), Value::String(display_uuid()));
    // Display feature bits gate which HID inputs iOS ROUTES to this display.
    //
    // ⚠️ THE BIT NAMES HERE WERE WRONG UNTIL 2026-07-30, and docs/carplay/05_METADATA_AND_CONTROLS.md §2.7.4 still needs the same
    // correction. The authoritative mapping, confirmed independently by BOTH normative sources —
    // R14G17 `AppleCarPlay/Sources/AirPlayCommon.h:210-213`, and the Simulator's
    // `DisplayFeatures.init(airPlayValue:)` / `.rawValue` in CarPlaySDK — is:
    //
    //     0x02 Knobs   0x04 LowFidelityTouch   0x08 HighFidelityTouch
    //     0x10 Touchpad                        0x20 DirectionButtons
    //
    // So the old comment ("HighFidelityTouch 0x02 + Knobs 0x08 + Direction Buttons 0x10") had all
    // three labels permuted, and 0x10 is **Touchpad**, not Direction Buttons. The claim that D-pad
    // routing REQUIRES 0x10 is unfounded: in `HIDConfig.displayFeatures` the 0x10 bit is ORed from
    // `touchpadSupport` and 0x20 from `steeringWheelSupport`, while `dPadSupport` contributes
    // NOTHING to this word — it only gates the D-Pad `hidDevices[]` entry. docs/carplay/05_METADATA_AND_CONTROLS.md §2.7.4 misread
    // `[HIDConfig+0x24]` as the D-pad bool; +0x24 is `touchpadSupport`.
    //
    // ⚠️ CONFIRMED 2026-07-30: BOTH bits we set are unbacked by a device.
    //   `HIDConfig.displayFeatures` (@0x1002ca40c) drives the word from four properties, and Apple
    //   pairs two of them with an actual `hidDevices[]` entry:
    //     0x02 Knobs    <- knobSupport (+0x18)        -> ALSO registers a "Knob" device
    //                                                    (`HIDController.reset` @0x10007f514 allocates
    //                                                     knobID; `airPlayHID` @0x10007f8c0 calls
    //                                                     addKnobDevice @0x100080184 FIRST)
    //     0x04 / 0x08   <- touchScreenMode (+0x21)    -> "Touch Screen"
    //     0x10 Touchpad <- touchpadSupport (+0x24)    -> "Touchpad" (addTouchpadDevice @0x1000833f8)
    //     0x20 DirBtns  <- steeringWheelSupport(+0x39)-> no device of its own
    //   `telephonyButtonsSupport` and `mediaButtonsSupport` contribute NO bit at all — so our media
    //   device correctly needs none.
    //   We therefore claim **Knobs (0x02) with no knob device** on the DEFAULT build, and additionally
    //   **Touchpad (0x10) with no touchpad device** under CARPLAY_DPAD. The honest value for what we
    //   actually ship (touchscreen + media buttons, optional D-Pad) is 0x08 alone.
    //
    // WHAT WE EMIT IS DELIBERATELY UNCHANGED. 0x0A/0x1A is hardware-validated (clean session with
    // the D-Pad advertised), and the wired path is the proven baseline. Note the
    // value is defensible by accident: Apple's own `Standard.yaml` (knobSupport + High Fidelty +
    // touchpadSupport + dPadSupport) also yields 0x1A. But be clear about what it now means —
    // 0x0A = Knobs|HighFidelityTouch, and 0x1A additionally claims **Touchpad**, a capability we
    // back with no `hidDevices[]` entry. Correcting that (drop 0x10; add 0x20 only if a steering
    // wheel is ever declared) is a wire change and needs a hardware session, not a desk edit.
    let disp_features: i64 = if crate::levers::dpad() { 0x1A } else { 0x0A };
    disp.insert("features".into(), Value::Integer(disp_features.into()));
    // primaryInputDevice: value 0 = **Undeclared** (NOT "touchscreen"). The genuine wired session runs
    // with `primaryInputDevice: 0` and touch still binds via the hidDevices[] Digitizer (displayUUID
    // match), so KEEP 0 — the capture overrides the SDK-based facet-11 suggestion to set it to 1.
    disp.insert("primaryInputDevice".into(), Value::Integer(0.into()));
    disp.insert("maxFPS".into(), Value::Integer(cfg.max_fps.into()));
    disp.insert(
        "widthPixels".into(),
        Value::Integer(cfg.display_width.into()),
    );
    disp.insert(
        "heightPixels".into(),
        Value::Integer(cfg.display_height.into()),
    );
    // Physical dims (mm): 0/0 = unknown, the genuine wired MAIN display's value and the default.
    // Non-zero only from a pushed `mainDisplayPanel.physicalDimensions`.
    disp.insert("widthPhysical".into(), Value::Integer(cfg.main_physical_mm.0.into()));
    disp.insert("heightPhysical".into(), Value::Integer(cfg.main_physical_mm.1.into()));
    // `initialViewArea` / `adjacentViewAreas` are DISPLAY-level siblings of `viewAreas`. Default
    // (lever unset or refused): `0` / `[]` — the genuine box's shape, byte-pinned below. With the
    // lever: the initial index comes from `:initial`, and the adjacency is DERIVED from it, never a
    // constant. Until 2026-09-05 it was the constant `[1]`, so `:initial` declared the starting area
    // adjacent to itself and nothing else — see `ViewArea2`, item 2.
    //
    // Only areas listed in the adjacency may be requested. Empty means "no runtime switching", which
    // is why the button never appeared before — declaring transitionControl without an adjacency is a
    // button with nowhere to go.
    disp.insert(
        "initialViewArea".into(),
        Value::Integer(second.map_or(0, |a| a.initial_index()).into()),
    );
    disp.insert(
        "adjacentViewAreas".into(),
        Value::Array(
            second
                .map(|a| a.adjacent_from_initial())
                .unwrap_or_default()
                .into_iter()
                .map(|i| Value::Integer(i.into()))
                .collect(),
        ),
    );
    disp.insert(
        "viewAreas".into(),
        view_areas(
            cfg.display_width,
            cfg.display_height,
            cfg.main_safe_area,
            cfg.main_draw_outside_safe,
            true, // type-110 main screen
            second,
            (cfg.main_status_bar_edge, cfg.main_status_bar_edge_2),
        ),
    );
    // cornerMasks at the DISPLAY (screen) level — `CARScreenInfo.wantsCornerMasks` is a screen-level
    // BOOL, and iOS's `carEndpoint_checkCarPlayFeatureAcceptance` iterates screens for the flag ("not set
    // for any view" fired when it was only on the viewArea entry). Set on the main screen under the lever.
    if crate::levers::cornermasks() {
        disp.insert("cornerMasks".into(), Value::Boolean(true));
    }
    add_appearance_keys(&mut disp);
    disp.insert("type".into(), Value::Integer(110.into()));

    // ALT / cluster display (docs/carplay/06_AV_PIPELINE.md), gated behind CARPLAY_ALTSCREEN (host YAML altVideoStreams).
    // A 2nd displays[] entry of the instrument-cluster type (111 / Cluster_Display) so iOS offers the
    // type-111 screen stream. Mirrors the main dict shape with a DISTINCT uuid + alt pixel size.
    // ⚠️ Advertising a capability whose /info is incomplete risks RECORD→TEARDOWN (docs/carplay/06_AV_PIPELINE.md) — this is
    // the flag-gated, hardware-validated lever; if a session tears down with it on, unset the flag.
    let mut displays = vec![Value::Dictionary(disp)];
    if let Some((aw, ah)) = alt {
        let mut alt = Dictionary::new();
        alt.insert("uuid".into(), Value::String(alt_display_uuid()));
        alt.insert("features".into(), Value::Integer(0.into()));
        alt.insert("primaryInputDevice".into(), Value::Integer(0.into()));
        // Use the alt stream's OWN maxFPS when the YAML supplied one; 0 = inherit the main stream's.
        let afps = if cfg.alt_max_fps > 0 { cfg.alt_max_fps } else { cfg.max_fps };
        alt.insert("maxFPS".into(), Value::Integer(afps.into()));
        alt.insert("widthPixels".into(), Value::Integer(aw.into()));
        alt.insert("heightPixels".into(), Value::Integer(ah.into()));
        alt.insert("widthPhysical".into(), Value::Integer(cfg.alt_physical_mm.0.into()));
        alt.insert("heightPhysical".into(), Value::Integer(cfg.alt_physical_mm.1.into()));
        alt.insert("initialViewArea".into(), Value::Integer(0.into()));
        alt.insert("adjacentViewAreas".into(), Value::Array(Vec::new()));
        alt.insert(
            "viewAreas".into(),
            view_areas(aw, ah, cfg.alt_safe_area, cfg.alt_draw_outside_safe, false, None, (0, 0)),
        );
        add_appearance_keys(&mut alt);
        alt.insert("type".into(), Value::Integer(111.into())); // Cluster / AltScreen
        alt.insert("showsInstruments".into(), Value::Boolean(true));
        alt.insert(
            "initialURL".into(),
            Value::String("maps:/car/instrumentcluster/map".into()),
        );
        displays.push(Value::Dictionary(alt));
        // Supported cluster content-type URLs. iOS only encodes content types the cluster DECLARES it
        // supports (`setAllowedContentTypes:`), so advertising only `/map` told iOS the cluster is
        // map-only and it never rendered the maneuver/ETA INSTRUCTION CARD. Match the genuine CCPA box
        // on this same hardware, which advertised all three (WIRED capture ttylog:4507-4511): map +
        // instructioncard + the base cluster URL. Now iOS can composite the maneuver banner / card.
        let cluster_urls = || {
            vec![
                Value::String("maps:/car/instrumentcluster/map".into()),
                Value::String("maps:/car/instrumentcluster/instructioncard".into()),
                Value::String("maps:/car/instrumentcluster".into()),
            ]
        };
        d.insert("altScreenURLs".into(), Value::Array(cluster_urls()));
        // The genuine box also advertised a suggest-UI list (ttylog:4677-4680).
        d.insert(
            "altScreenSuggestUIURLs".into(),
            Value::Array(cluster_urls()),
        );
    }
    d.insert("displays".into(), Value::Array(displays));

    // HEVC (env-gated, CORRECTED 2026-07-04 vs a reference /info from `f-io` that reports HEVC working
    // — likely WIRELESS; credit f-io; see docs/carplay/06_AV_PIPELINE.md). Corrections from that comparison:
    //   • `hevcInfo = {}` (empty dict, presence-only) — already correct; the reference sets ONLY this.
    //   • `extendedFeatures` MUST be `["vocoderInfo","enhancedRequestCarUI"]` (the reference + GM r17
    //     always send this pair). Our old `["hevc"]` was a CATEGORY ERROR — `"hevc"` is a SETUP feature
    //     token, not an extended feature — and it overwrote the real values.
    //   • `enabledFeatures` is NOT a valid `/info` key at all (it is the SETUP-RESPONSE field, carrying
    //     e.g. ["altScreen","viewAreas"]); removed.
    //   • The base `features` u64 has NO HEVC bit — do not touch it for HEVC.
    // Reconciliation with our wired block (docs/carplay/06_AV_PIPELINE.md): `hevcInfo` alone is sufficient ONLY IF iOS's
    // NEGOTIATED feature list also carries `hevc`. The reference gets that coupling on its (wireless)
    // transport; on WIRED it must be seeded via the SETUP-response `enabledFeatures` array (session.rs,
    // still the wired-specific unproven lever). So on wired, expect this may still RECORD→TEARDOWN;
    // test WIRELESS first (the reference's proven transport). Requires a FRESH pair. Default = H.264.
    if crate::levers::hevc() {
        d.insert("hevcInfo".into(), Value::Dictionary(Dictionary::new()));
    }
    // `extendedFeatures` — HOISTED OUT OF THE HEVC BLOCK 2026-07-30. It was previously inserted only
    // when `CARPLAY_HEVC` was set, so on a default (H.264) build we sent NO `extendedFeatures` key at
    // all. Apple sets it UNCONDITIONALLY: `AirPlayCopyServerInfo` queries the platform property with
    // no gate (CarPlaySDK 509.11 @0x580c-0x5848), and the Simulator's InfoRequest asks for it on every
    // session (cp.log:1251, :5657) — in a capture where HEVC was DISABLED. It has nothing to do with
    // HEVC; the two were only ever adjacent in our code.
    //
    // The pair itself is confirmed correct: `VehicleConfig.extendedFeaturesArray` (Simulator app
    // @0x10010d3a0) builds exactly `["enhancedRequestCarUI", "vocoderInfo"]` from two independent
    // Bools. We emit the same pair (order differs; it is an unordered capability array).
    d.insert(
        "extendedFeatures".into(),
        Value::Array(vec![
            Value::String("vocoderInfo".into()),
            Value::String("enhancedRequestCarUI".into()),
        ]),
    );
    // iAPChannel (docs/wireless/00_WIRELESS_CARPLAY.md, docs/carplay/03_SDK_GROUND_TRUTH.md §"SETUP feature-intersection gate"): the iAP2-over-AirPlay tunnel
    // (`iAPSendMessage`, events.rs) is itself a SETUP-feature-intersection-gated capability, exactly
    // like `hevc` above — `/info` must advertise `iAPChannelInfo = {}` (presence-only, same shape as
    // `hevcInfo`) AND the SETUP-response `enabledFeatures` (session.rs) must echo `"iAPChannel"` back,
    // or iOS never negotiates the channel. The token is a real CarPlay SETUP feature key: CarPlaySDK
    // 509.11 has `enabledFeatures` -> `AirPlayCopyAccessoryEnabledFeatures` -> "Enabling iAP Channel
    // support" -> `iAPChannel`, and iOS 27's `carEndpoint_createSetupRequestFeatureList` proposes the
    // pair `iAPChannel`/`enableiAPChannel` one entry below `logTransfer` (docs/carplay/03_SDK_GROUND_TRUTH.md §3 correction).
    // The ECHO is the load-bearing half: `carEndpoint_createiAPChannelIfNeeded` is what opens the
    // stream-130 RCS channel. `iAPChannelInfo` itself is NOT in the phone's validated-info-key cluster
    // (`carEndpoint_validateInfoResponseKeyPresentForFeature`) — kept for both-sides-present symmetry,
    // not because anything checks it. NOTE: the "3/3 uniform 400 (2026-07-22)" previously cited here is
    // WITHDRAWN — that run also carried the capital-`Data` bug (docs/wireless/00_WIRELESS_CARPLAY.md:33, events.rs), so it could not
    // discriminate. Same env gate as the tunnel send itself so this stays a single on/off lever.
    if std::env::var("CARPLAY_WIRELESS_METADATA").is_ok() {
        d.insert("iAPChannelInfo".into(), Value::Dictionary(Dictionary::new()));
    }
    // logTransfer (docs/carplay/04_CAPABILITIES_AND_CONFIG.md Half A): presence-only dict, same shape as `hevcInfo`/`iAPChannelInfo`.
    // iOS polls this key every session ("AirPlay Requesting Server Value For - logTransferInfo") and
    // validates it via `carEndpoint_validateInfoResponseKeyPresentForFeature`; the other half of the
    // gate is the SETUP `enabledFeatures` `"logTransfer"` echo (session.rs), both on the same lever.
    if crate::levers::logtransfer() {
        d.insert("logTransferInfo".into(), Value::Dictionary(Dictionary::new()));
    }
    // mainBufferedAudio (docs/carplay/04_CAPABILITIES_AND_CONFIG.md Phase A; docs/carplay/04_CAPABILITIES_AND_CONFIG.md B4) — config-primary: the lever is armed per
    // connection from the pushed `enablesMainBufferedAudio` (app default OFF — the old
    // every-session-firing concern is solved app-side), with `CARPLAY_MAINBUFFERED` presence only
    // as the app-less bench fallback. Presence-only {} (leading hypothesis, mirrors hevcInfo; the
    // dict shape is unpinned). Paired with the SETUP enabledFeatures "mainBuffered" echo
    // (session.rs) — both gate on the SAME lever so the coupling validator passes.
    if crate::levers::mainbuffered() {
        d.insert("mainBufferedInfo".into(), Value::Dictionary(Dictionary::new()));
    }
    // App-pushed `/info` additions (plan G5, `info_extensions`): content authored by the app,
    // checked by `info_ext::parse_info_extensions`, merged here. Absent = nothing is added.
    if let Some(ext) = extensions {
        crate::info_ext::merge_into(&mut d, ext);
    }
    // sessionManagementInfo (docs/carplay/02_SESSION_LIFECYCLE.md, docs/carplay/05_METADATA_AND_CONTROLS.md §7, docs/carplay/05_METADATA_AND_CONTROLS.md): a SEPARATE experiment from iAPChannel
    // above, deliberately gated on its OWN env var rather than reused — docs/carplay/05_METADATA_AND_CONTROLS.md cross-referenced Apple's
    // own validated-`/info`-key cluster (`carEndpoint_validateInfoResponseKeyPresentForFeature`) and
    // found `sessionManagementInfo` IS in it while `iAPChannelInfo` is NOT, i.e. this may be the actual
    // capability gate the phone-side ACC-transport connection/endpoint registration checks before
    // `iAPSendMessage` delivery works at all. A shared flag would make it impossible to ever test
    // "sessionManagement without iAPChannel," the one experiment that discriminates between the two.
    // `stopSessionReasons` vocabulary: GM CT5's real, shipped 5-value shape (docs/carplay/05_METADATA_AND_CONTROLS.md) reused as our own
    // reason codes — 0=unspecified, 1=received-teardown, 2=out-of-range-active, 3=out-of-range-idle,
    // 4=network-change — not an assertion that GM's exact semantics apply here.
    if std::env::var("CARPLAY_SESSION_MGMT").is_ok() {
        let mut smi = Dictionary::new();
        smi.insert(
            "stopSessionReasons".into(),
            Value::Array(
                [0i64, 1, 2, 3, 4]
                    .iter()
                    .map(|&r| Value::Integer(r.into()))
                    .collect(),
            ),
        );
        d.insert("sessionManagementInfo".into(), Value::Dictionary(smi));
    }

    if cfg.features != 0 {
        d.insert(
            "features".into(),
            Value::Integer((cfg.features as i64).into()),
        );
    }
    d.insert(
        "firmwareRevision".into(),
        Value::String(cfg.firmware_revision.clone()),
    );

    // hidDevices — touchscreen (index 0) + media buttons, sharing the display UUID. The D-Pad (uid 3)
    // is appended only when `CARPLAY_DPAD` is set (carplayd arms it from the host YAML
    // `accessoryConfig.enablesDPad`), so the safe two-device set is the default and a third device is
    // opt-in + instantly revertible — the guard against the 2026-07-06 reconnect incident.
    // The descriptors patch a 2-byte HID **Logical Maximum** (`0x26 FF 7F`), which HID reads as
    // SIGNED: a configured dimension above 32767 goes negative on the wire and one above 65535
    // truncates silently under a bare `as u16`. `vehicle_config::apply` bounds these only by `> 0`, so
    // guard here — an out-of-range dimension falls back to the default resolution rather than
    // advertising a descriptor whose extent iOS reads as negative.
    let hid_dim = |v: i64, dflt: u16| u16::try_from(v).ok().filter(|d| *d <= 0x7FFF).unwrap_or(dflt);
    // Fallbacks are `DeviceConfig::default()`'s 1920x720 (spelled out rather than constructed, since
    // building a whole `DeviceConfig` here would also re-run its env-sensitive audio-format default).
    let hid_w = hid_dim(cfg.display_width, 1920);
    let hid_h = hid_dim(cfg.display_height, 720);
    let mut hids = vec![
        hid_device(
            HID_UID_TOUCHSCREEN,
            "CarLink Touchscreen",
            HID_PRODUCT_TOUCHSCREEN,
            if crate::levers::multi_touch() {
                touchscreen_multi_descriptor(hid_w, hid_h)
            } else {
                touchscreen_descriptor(hid_w, hid_h)
            },
        ),
        hid_device(
            HID_UID_MEDIA_BUTTONS,
            "CarLink Media Buttons",
            HID_PRODUCT_MEDIA_BUTTONS,
            media_buttons_descriptor(),
        ),
    ];
    if crate::levers::dpad() {
        hids.push(hid_device(
            HID_UID_DPAD,
            "CarLink D-Pad",
            HID_PRODUCT_DPAD,
            dpad_descriptor(),
        ));
    }
    // The knob (uid 4) is the Simulator's real navigation device. Opt-in + revertible like the D-Pad;
    // the display-features `0x02 Knobs` bit is ALREADY claimed above, so this makes it truthful.
    if crate::levers::knob() {
        hids.push(hid_device(
            HID_UID_KNOB,
            "CarLink Knob",
            HID_PRODUCT_KNOB,
            knob_descriptor(),
        ));
    }
    // Telephony (uid 5) — Answer/End/Flash/Mute + DTMF keypad (Apple HIDTelephony). Opt-in + revertible.
    if crate::levers::telephony() {
        hids.push(hid_device(
            HID_UID_TELEPHONY,
            "CarLink Telephony",
            HID_PRODUCT_TELEPHONY,
            telephony_descriptor(),
        ));
    }
    // Cluster knob (uid 6) — a knob for the instrument cluster, bound to the ALT/cluster display
    // uuid (the type-111 entry's uuid, i.e. the cluster VIDEO-STREAM uuid Apple keys HID by), [3P]
    // LIVI's "LIVI Cluster Knob". Pushed by `ultraprobe.clusterknob`. Emitted ONLY when the alt
    // display is present, so its `displayUUID` foreign key always resolves; default off ⇒ absent.
    // Apple's EXACT `knob_descriptor` bytes (the 2026-07-06 incident was a GUESSED descriptor).
    if cfg.cluster_knob && alt.is_some() {
        hids.push(hid_device_on(
            HID_UID_CLUSTER_KNOB,
            "CarLink Cluster Knob",
            HID_PRODUCT_CLUSTER_KNOB,
            knob_descriptor(),
            alt_display_uuid(),
        ));
    }
    d.insert("hidDevices".into(), Value::Array(hids));

    // `limitedUIElements` — which UI elements iOS restricts when limited-UI mode is on. Emitted ONLY
    // when the host YAML's `limitedUIConfig` selects at least one, matching Apple: in
    // `AirPlayCopyServerInfo` every one of these optional keys is guarded by `if( obj )`, and the
    // Simulator's own `LimitedUIConfig.airPlayElements` returns an empty array when nothing is
    // selected. Omitting it leaves iOS on its default restriction set — the behaviour every build
    // before 2026-07-30 had, so a YAML that doesn't ask for this produces a byte-identical `/info`.
    //
    // This does NOT turn limited UI on. That is the runtime `/command setLimitedUI {limitedUI:bool}`
    // (`events::send_set_limited_ui`, driven from the host Controls window over OCBM 0x08/0x09),
    // which needs no reconnect and works with or without this key.
    if !cfg.limited_ui_elements.is_empty() {
        d.insert(
            "limitedUIElements".into(),
            Value::Array(
                cfg.limited_ui_elements.iter().map(|s| Value::String(s.clone())).collect(),
            ),
        );
    }

    // `limitedUI` — the INITIAL limited-UI state. NOT the gate; `limitedUIElements` above is.
    //
    // R14G17 `AirPlayReceiverServer.c:473-480` emits this from `AirPlayCopyServerInfo` right after
    // `limitedUIElements`, and the current SDK still requests it during the InfoRequest phase. We
    // emitted NEITHER key, which is the only material difference found between us and Apple's
    // Simulator on this feature: the `/command setLimitedUI {limitedUI:bool}` we send is byte-identical
    // to `AirPlayReceiverSessionSetLimitedUI` (`AirPlayReceiverSession.c:5311-5316`), it reaches the
    // encrypted event channel (`sent=true` verified on hardware 2026-07-30), and iOS does nothing.
    //
    // RESOLVED 2026-09-08 — the element list WAS the gate, and the paragraph that used to sit here
    // ruling it out was wrong. `limitedUI` is a BOOLEAN; `limitedUIElements` is the SET it applies to.
    // iOS 27 CarKit carries both on `CARScreenInfo` (`B _limitedUI`, `Q _limitedUIElements`, a
    // bitmask) and builds `CARSessionConfiguration._limitableUserInterfaces` from the /info STRING
    // ARRAY via `+_limitableUserInterfacesFromLimitedUIValues:`. With no array the mask is 0, so
    // `setLimitedUI(true)` faithfully restricts the empty set — 2xx, no error, no effect.
    //
    // Device-proven on the AAOS app 2026-09-08 (owner-observed both directions): declare
    // `["softKeyboard","softPhoneKeypad","musicLists","longUserAlert"]` and the Apple Maps keyboard
    // icon disappears on shift out of Park and returns in Park, with these same command bytes.
    //
    // The old reasoning failed twice over: the 07-30 run served NO element list (the `limitedUIConfig`
    // feature landed the same day), so the key was never under test; and "Apple's own is empty in a
    // working session" was never observed — the Simulator logs show /info being REQUESTED and no
    // toggle exercised. A 2xx ack proves the TRANSPORT, never the SEMANTICS.
    //
    // Emitted unconditionally as `false`: CarPlay starts unrestricted and the runtime command moves
    // it, matching Apple's own emission whenever the platform supplies a value. Whether this key is
    // independently REQUIRED is still untested — every working and non-working path carried it, so it
    // was never the differentiator.
    d.insert("limitedUI".into(), Value::Boolean(false));

    // `buttonInfo` — an EMPTY BUT PRESENT array, which is literally what Apple's reference accessory
    // sends. ADDED 2026-07-30.
    //
    // Recovered from the Simulator's `AirPlayProperty.serverValue` @0x10002f8dc: the `buttonInfo` arm
    // loads `__swiftEmptyArrayStorage` and returns `([] as [Any]).asCFArray` — **non-nil**. So
    // `AirPlayCopyServerInfo`'s `if(obj)` guard passes and the key IS emitted, carrying zero button
    // declarations. Corroborated by cp.log: `oemIcon` (:1340) and `sessionManagementInfo` (:1351) log
    // `Unknown Property` at error level, while `buttonInfo` (:1353) does not — it is a handled arm.
    //
    // Why this matters and why it is NOT over-claiming: the captured session proves an *empty*
    // `buttonInfo` does not block classic `requestSiri`. It does NOT prove that OMITTING the key is
    // equally safe — the Simulator never exercises that path, and any real gate lives on the iOS
    // sender, which is not observable from these binaries. Matching Apple's reference emission
    // key-for-key is the evidence-backed choice; treating the key as optional is a guess.
    //
    // The array is deliberately empty: it declares physical hardware buttons, and we ship none.
    d.insert("buttonInfo".into(), Value::Array(Vec::new()));
    d.insert("keepAliveLowPower".into(), Value::Boolean(true)); // always set by the C
    d.insert("keepAliveSendStatsAsBody".into(), Value::Boolean(true)); // always set by the C
    d.insert(
        "manufacturer".into(),
        Value::String(cfg.manufacturer.clone()),
    );
    d.insert("model".into(), Value::String(cfg.model.clone()));
    d.insert("name".into(), Value::String(cfg.name.clone()));
    // `rightHandDrive` — Info Message key, Apple R14G17 `AirPlayCommon.h`
    // (`kAirPlayKey_RightHandDrive`, "[Boolean] Whether or not to use right-hand drive mode") and the
    // Integration Guide's Info Message list, where it sits beside `oemIconVisible` and `OSInfo`.
    // ADDED 2026-09-05: the app had been emitting this key inside the pushed VehicleConfig YAML,
    // where nothing parsed it, so it was dropped on 2026-09-02 as unused. It was in the wrong
    // document, not unsupported — this is its actual home. Unconditional: a plain boolean whose
    // false value is meaningful (left-hand drive), so there is no omit-means-default case.
    d.insert(
        "rightHandDrive".into(),
        Value::Boolean(cfg.right_hand_drive),
    );
    // OEM icon (vehicle-maker logo on the CarPlay home screen). Emitted ONLY when the host YAML sets it
    // — mirrors Apple's guarded block (AirPlayReceiverServer.c:551-607); absent = these keys omitted so
    // `/info` stays byte-identical. `oemIcons` is an ARRAY of one dict per resolution — Apple's AppStub
    // emits 120/180/256 ("for each required size", AppStub.c:597-649); a single size renders the label but
    // NOT the image on-device (2026-08-02), so the host scales the source to all three sizes.
    if !cfg.oem_icons.is_empty() {
        let mut arr = Vec::with_capacity(cfg.oem_icons.len());
        for (png, w, h) in &cfg.oem_icons {
            let mut icon = Dictionary::new();
            icon.insert("imageData".into(), Value::Data(png.clone()));
            icon.insert("widthPixels".into(), Value::Integer((*w).into()));
            icon.insert("heightPixels".into(), Value::Integer((*h).into()));
            icon.insert("prerendered".into(), Value::Boolean(true));
            arr.push(Value::Dictionary(icon));
        }
        d.insert("oemIcons".into(), Value::Array(arr));
        d.insert("oemIconVisible".into(), Value::Boolean(cfg.oem_icon_visible));
        if !cfg.oem_icon_label.is_empty() {
            d.insert("oemIconLabel".into(), Value::String(cfg.oem_icon_label.clone()));
        }
    }
    d.insert("pi".into(), Value::String(cfg.pairing_identity.clone()));
    d.insert(
        "sourceVersion".into(),
        Value::String(cfg.source_version.clone()),
    );
    if cfg.status_flags != 0 {
        d.insert(
            "statusFlags".into(),
            Value::Integer((cfg.status_flags as i64).into()),
        );
    }
    // protocolVersion is omitted (the C omits it when == "1.0").

    let mut buf = Vec::new();
    Value::Dictionary(d)
        .to_writer_binary(&mut buf)
        .expect("binary plist serialize");
    buf
}

/// One advertised `audioFormats` entry — a single CarPlay audio capability the box offers for iOS to
/// select. The full matrix (codec × rate × channels × stream type × audioType) is expressible here, so a
/// YAML `audio.formats` list can describe ANY head-unit audio configuration for testing, and the set the
/// box advertises is exactly what the YAML says. `audio_type: None` = no `audioType` key (the wired PCM
/// catch-all style that lets iOS map `audioType:"media"` onto a type-100 PCM entry). `input_formats == 0`
/// omits the `audioInputFormats` key (output-only, no mic capture on that stream).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AudioFormatSpec {
    pub stream_type: i64,
    pub audio_type: Option<String>,
    pub input_formats: i64,
    pub output_formats: i64,
}

// --- CarPlay `audioFormat` bitmask constants (1<<index). The full codec/rate/channel matrix the box +
// app support. Names here are the YAML `in:`/`out:` tokens (see `audio_format_bit`). ---
const AF_PCM_16K_MONO: i64 = 0x10; // 1<<4  — S16LE 16 kHz mono
const AF_PCM_48K_STEREO: i64 = 0x8000; // 1<<15 — S16LE 48 kHz stereo
const AF_AAC_LC_44K_STEREO: i64 = 1 << 22;
const AF_AAC_LC_48K_STEREO: i64 = 1 << 23;
const AF_AAC_ELD_44K_STEREO: i64 = 1 << 24;
const AF_AAC_ELD_48K_STEREO: i64 = 1 << 25;
const AF_AAC_ELD_16K_MONO: i64 = 1 << 26;
const AF_AAC_ELD_24K_MONO: i64 = 1 << 27;
const AF_AAC_ELD_44K_MONO: i64 = 1 << 31;
const AF_AAC_ELD_48K_MONO: i64 = 1 << 32;
const AF_AAC_ELD_32K_MONO: i64 = 1 << 43;

/// Map a YAML audio-format NAME (the `in:`/`out:` tokens) to its `audioFormat` bitmask, or `None` if the
/// name is unrecognized. `0` / `"none"` is a valid "omit" for `in:`. This table is the box's DOCUMENTED
/// audio capability surface — every codec/rate/channel it can advertise. PCM and AAC (AAC-LC, AAC-ELD)
/// only: Opus (bits 28-30) is not supported and never advertised; `opus_*` tokens are refused in
/// [`crate::vehicle_config`]. Multiple names may be OR'd in
/// YAML with `|` (see [`crate::vehicle_config`]).
pub fn audio_format_bit(name: &str) -> Option<i64> {
    Some(match name.trim() {
        "none" | "0" => 0,
        "pcm_16k_mono" => AF_PCM_16K_MONO,
        "pcm_48k_stereo" => AF_PCM_48K_STEREO,
        "aac_lc_44k_stereo" => AF_AAC_LC_44K_STEREO,
        "aac_lc_48k_stereo" => AF_AAC_LC_48K_STEREO,
        "aac_eld_44k_stereo" => AF_AAC_ELD_44K_STEREO,
        "aac_eld_48k_stereo" => AF_AAC_ELD_48K_STEREO,
        "aac_eld_16k_mono" => AF_AAC_ELD_16K_MONO,
        "aac_eld_24k_mono" => AF_AAC_ELD_24K_MONO,
        "aac_eld_32k_mono" => AF_AAC_ELD_32K_MONO,
        "aac_eld_44k_mono" => AF_AAC_ELD_44K_MONO,
        "aac_eld_48k_mono" => AF_AAC_ELD_48K_MONO,
        _ => return None,
    })
}

/// The known named presets a YAML `audio.preset:` can request. `None` if the name is unknown.
pub fn audio_preset(name: &str) -> Option<Vec<AudioFormatSpec>> {
    Some(match name.trim() {
        "wired_pcm" => preset_wired_pcm(),
        "wireless_8" | "wireless_full" => preset_wireless_8(),
        _ => return None,
    })
}

/// WIRED default: PCM only, types 100/101, NO `audioType` (the catch-all that lets iOS map
/// `audioType:"media"` onto a type-100 PCM entry over the USB link). Byte-exact to the stock CCPA's
/// `WiredAudioFormats` (live-captured working wired session). Advertising AAC over wired makes iOS find
/// no usable PCM media format and borrow no MainAudio → no audio, so this is the wired default.
pub fn preset_wired_pcm() -> Vec<AudioFormatSpec> {
    vec![
        AudioFormatSpec {
            stream_type: 100,
            audio_type: None,
            input_formats: AF_PCM_16K_MONO,
            output_formats: AF_PCM_48K_STEREO | AF_PCM_16K_MONO,
        },
        AudioFormatSpec {
            stream_type: 101,
            audio_type: None,
            input_formats: AF_PCM_16K_MONO,
            output_formats: AF_PCM_48K_STEREO,
        },
    ]
}

/// WIRELESS default: the 8-entry set the working carplayd-rs reference advertises
/// (`_BuildAudioFormatsArray`). Media rides **type-102 `media` AAC-LC 48k stereo** (Apple Music etc.);
/// voice/Siri/mic rides **type-100 AAC-ELD 16k mono**; alerts AAC-ELD 48k stereo. Device-verified:
/// media plays through the box + Siri mic captures.
pub fn preset_wireless_8() -> Vec<AudioFormatSpec> {
    let e = |t: i64, at: &str, i: i64, o: i64| AudioFormatSpec {
        stream_type: t,
        audio_type: Some(at.into()),
        input_formats: i,
        output_formats: o,
    };
    vec![
        e(
            100,
            "compatibility",
            AF_PCM_16K_MONO,
            AF_PCM_48K_STEREO | AF_PCM_16K_MONO,
        ),
        e(101, "compatibility", 0, AF_PCM_48K_STEREO),
        e(100, "alert", 0, AF_AAC_ELD_48K_STEREO),
        e(100, "default", AF_AAC_ELD_16K_MONO, AF_AAC_ELD_16K_MONO),
        e(100, "telephony", AF_AAC_ELD_16K_MONO, AF_AAC_ELD_16K_MONO),
        e(
            100,
            "speechRecognition",
            AF_AAC_ELD_16K_MONO,
            AF_AAC_ELD_16K_MONO,
        ),
        e(101, "default", 0, AF_AAC_ELD_48K_STEREO),
        e(102, "media", 0, AF_AAC_LC_48K_STEREO), // ← Apple Music / media, high-latency AAC-LC
    ]
}

/// The DEFAULT audio set when a YAML doesn't specify `audio:` — resolved by transport so the proven
/// behavior is preserved with no YAML: wireless (the `CARPLAY_WIRELESS_AUDIO` env av.rs sets) → the
/// 8-entry AAC set; wired → PCM only. A YAML `audio.preset`/`audio.formats` OVERRIDES this (see
/// [`crate::vehicle_config::VehicleConfig::apply`]).
pub fn default_audio_formats() -> Vec<AudioFormatSpec> {
    if std::env::var("CARPLAY_WIRELESS_AUDIO").is_ok() {
        preset_wireless_8()
    } else {
        preset_wired_pcm()
    }
}

/// Build the `/info` `audioFormats` array from the resolved capability set on `cfg` (YAML-driven; see
/// [`AudioFormatSpec`]). `audioType` omitted when `None`; `audioInputFormats` omitted when `0`.
fn audio_formats(cfg: &DeviceConfig) -> Vec<Value> {
    cfg.audio_formats
        .iter()
        .map(|s| {
            let mut e = Dictionary::new();
            e.insert("type".into(), Value::Integer(s.stream_type.into()));
            if let Some(at) = &s.audio_type {
                e.insert("audioType".into(), Value::String(at.clone()));
            }
            if s.input_formats != 0 {
                e.insert(
                    "audioInputFormats".into(),
                    Value::Integer(s.input_formats.into()),
                );
            }
            e.insert(
                "audioOutputFormats".into(),
                Value::Integer(s.output_formats.into()),
            );
            Value::Dictionary(e)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn info_plist_has_full_capability_set() {
        let cfg = DeviceConfig::default();
        let v = Value::from_reader(Cursor::new(build_info(&cfg))).unwrap();
        let d = v.as_dictionary().unwrap();
        // the keys the iPhone validates at activation
        for k in [
            "audioFormats",
            "audioLatencies",
            "deviceID",
            "displays",
            "features",
            "hidDevices",
            "keepAliveLowPower",
            "keepAliveSendStatsAsBody",
            "model",
            "name",
            "pi",
            "sourceVersion",
            "statusFlags",
        ] {
            assert!(d.contains_key(k), "missing /info key: {k}");
        }
        assert_eq!(d["name"].as_string().unwrap(), "CarPlay");
        assert_eq!(d["audioFormats"].as_array().unwrap().len(), 2); // wired build emits 2 (PCM type 100/101)
                                                                    // display.uuid must equal the hidDevices' displayUUID (touch binding)
        let disp = &d["displays"].as_array().unwrap()[0];
        let hids = d["hidDevices"].as_array().unwrap();
        assert_eq!(hids.len(), 2);
        assert_eq!(
            disp.as_dictionary().unwrap()["uuid"].as_string().unwrap(),
            DISPLAY_UUID
        );
        assert_eq!(
            hids[0].as_dictionary().unwrap()["displayUUID"]
                .as_string()
                .unwrap(),
            DISPLAY_UUID
        );
        // Full-panel viewAreas structure present (capture-locked shape): one entry, flat rect keys +
        // nested safeArea (CAPTURE_VALIDATION_04 §1.1).
        let disp_d = disp.as_dictionary().unwrap();
        let vareas = disp_d["viewAreas"].as_array().expect("viewAreas array");
        assert_eq!(vareas.len(), 1);
        let va0 = vareas[0].as_dictionary().unwrap();
        assert!(va0.contains_key("widthPixels") && va0.contains_key("safeArea"));
        assert!(va0["safeArea"]
            .as_dictionary()
            .unwrap()
            .contains_key("drawUIOutsideSafeArea"));
        // protocolVersion omitted (1.0)
        assert!(!d.contains_key("protocolVersion"));
    }

    #[test]
    fn multi_touchscreen_descriptor_matches_apple_template() {
        let d = touchscreen_multi_descriptor(2400, 960);
        // 6 B application collection + two 63 B finger collections + 1 B end.
        assert_eq!(d.len(), 133, "HIDTouchScreenMultiCreateDescriptor is 133 B");

        // Apple's four literal patch sites (HIDTouchScreen.c:232-238), asserted at their absolute
        // offsets rather than recomputed, so a layout slip cannot move them silently.
        assert_eq!((d[0x2F], d[0x30]), (2400u16 as u8, (2400u16 >> 8) as u8));
        assert_eq!((d[0x3C], d[0x3D]), (960u16 as u8, (960u16 >> 8) as u8));
        assert_eq!((d[0x6E], d[0x6F]), (2400u16 as u8, (2400u16 >> 8) as u8));
        assert_eq!((d[0x7B], d[0x7C]), (960u16 as u8, (960u16 >> 8) as u8));

        // Two Finger collections, each carrying a Transducer Index (0x09 0x38) — the field the
        // single-finger descriptor lacks and the whole reason a second contact is addressable.
        assert_eq!(d.windows(2).filter(|w| w == b"\x09\x22").count(), 2, "two Finger usages");
        assert_eq!(d.windows(2).filter(|w| w == b"\x09\x38").count(), 2, "two Transducer Index usages");

        // Both fingers are byte-identical apart from the patched geometry, so the second contact
        // reports in the same coordinate space as the first.
        assert_eq!(&d[6..69], &d[69..132]);
        assert_eq!(d[132], 0xC0);
    }

    #[test]
    fn touchscreen_descriptor_patches_geometry() {
        let d = touchscreen_descriptor(1920, 720);
        assert_eq!(d.len(), 62);
        assert_eq!(u16::from_le_bytes([d[39], d[40]]), 1920); // X logical max
        assert_eq!(u16::from_le_bytes([d[52], d[53]]), 720); // Y logical max
    }

    /// HID Logical Maximum is signed 16-bit: a dimension past 32767 (or past u16 entirely) must not
    /// reach the descriptor, or the advertised extent is negative/truncated. Nothing upstream clamps.
    #[test]
    fn out_of_range_display_dims_fall_back_instead_of_wrapping() {
        let cfg = DeviceConfig {
            display_width: 40_000,  // > i16::MAX, still fits u16 → would go negative on the wire
            display_height: 70_000, // > u16::MAX → would truncate to 4464
            ..DeviceConfig::default()
        };
        let v = Value::from_reader(Cursor::new(build_info(&cfg))).unwrap();
        let hids = v.as_dictionary().unwrap()["hidDevices"].as_array().unwrap();
        let desc = hids[0].as_dictionary().unwrap()["hidDescriptor"].as_data().unwrap();
        assert_eq!(u16::from_le_bytes([desc[39], desc[40]]), 1920);
        assert_eq!(u16::from_le_bytes([desc[52], desc[53]]), 720);
    }

    /// `safeArea` comes from host YAML; an extreme origin used to wrap `origin + extent` in the
    /// release profile and slip a bogus rect past the very bound meant to reject it.
    #[test]
    fn safe_area_rejects_a_rect_whose_extent_overflows() {
        let bogus = Some((i64::MAX, 0, 100, 100));
        let v = view_areas(1920, 720, bogus, false, false, None, (0, 0));
        let area = v.as_array().unwrap()[0].as_dictionary().unwrap();
        let safe = area["safeArea"].as_dictionary().unwrap();
        // Rejected → falls back to the full panel, not to a wrapped rect.
        assert_eq!(safe["originXPixels"].as_signed_integer().unwrap(), 0);
        assert_eq!(safe["widthPixels"].as_signed_integer().unwrap(), 1920);
    }

    // ---- CARPLAY_VIEWAREA2 bench lever (2026-09-05 regression) -------------------------------
    // The device-proven-good spec and the device-proven-bad spec from the same night, so the tests
    // pin the exact shapes that were on the wire, not invented ones.
    const GOOD: &str = "1600x960@800,0";
    const BAD: &str = "1416x842@492,59:initial";

    #[test]
    fn view_area_2_spec_parses_both_forms() {
        assert_eq!(
            parse_view_area_2(GOOD),
            Some(ViewArea2 { x: 800, y: 0, w: 1600, h: 960, initial: false })
        );
        assert_eq!(
            parse_view_area_2(BAD),
            Some(ViewArea2 { x: 492, y: 59, w: 1416, h: 842, initial: true })
        );
        // The on-box file form arrives with a trailing newline and may carry spaces.
        assert_eq!(parse_view_area_2(" 1600x960 @ 800 , 0 :initial\n").map(|a| a.initial), Some(true));
        for bad in ["", "1600x960", "1600x960@800", "0x960@0,0", "1600x0@0,0", "1600x960@-1,0", "wxh@x,y"] {
            assert_eq!(parse_view_area_2(bad), None, "{bad:?} must be refused");
        }
    }

    #[test]
    fn view_area_2_must_fit_the_panel() {
        let good = parse_view_area_2(GOOD).unwrap();
        let bad = parse_view_area_2(BAD).unwrap();
        // Known-good: 800+1600 == 2400 exactly — the boundary is inclusive.
        assert!(good.contained_in(2400, 960));
        // The wireless failing run: a 1416x842 area at 492,59 on a 1416x842 PANEL extends to
        // 1908x901. The old parser let this through.
        assert!(!bad.contained_in(1416, 842));
        // The wired failing run: the same rect DOES fit a 2400x960 panel (1908 <= 2400, 901 <= 960),
        // so containment alone does not explain that arm — see `ViewArea2` item 3.
        assert!(bad.contained_in(2400, 960));
        // Overflow must not wrap into a pass (release profile: overflow checks off).
        let wrap = ViewArea2 { x: i64::MAX, y: 0, w: 100, h: 100, initial: false };
        assert!(!wrap.contained_in(2400, 960));
    }

    #[test]
    fn view_area_2_adjacency_is_derived_from_the_initial_area() {
        let from0 = parse_view_area_2(GOOD).unwrap();
        let from1 = parse_view_area_2(BAD).unwrap();
        assert_eq!((from0.initial_index(), from0.adjacent_from_initial()), (0, vec![1]));
        assert_eq!((from1.initial_index(), from1.adjacent_from_initial()), (1, vec![0]));
        // The failing declaration was initial=1 with adjacency [1]: the start area adjacent to
        // itself and nowhere to go. Derived adjacency can never contain the initial index.
        for a in [from0, from1] {
            assert!(!a.adjacent_from_initial().contains(&a.initial_index()));
        }
    }

    /// The Android client's cutout push (chevy12: 2914x1134, framework safe insets top 167 / right
    /// 285, even-aligned to 2628x966@0,168): the pushed `drawUIOutsideSafeArea` must reach the main
    /// display's `safeArea` dict verbatim, both ways. With it false iOS paints the inset band black;
    /// with it true the wallpaper fills it (hardware 2026-09-09). No safe area at all keeps the
    /// full-bleed shape (`safeArea` == the panel, flag false).
    #[test]
    fn pushed_draw_ui_outside_safe_area_reaches_the_main_safe_area_both_ways() {
        let yaml = |draw: &str| {
            format!(
                "displayPanelsConfig:\n  mainDisplayPanel:\n    pixelDimensions: {{ width: 2914, height: 1134 }}\n\
                 videoStreamsConfig:\n  mainVideoStream:\n    pixelDimensions: {{ width: 2914, height: 1134 }}\n\
                 \x20   viewAreas:\n    - viewArea: {{ originX: 0, originY: 0, width: 2914, height: 1134 }}\n\
                 \x20     safeArea: {{ originX: 0, originY: 168, width: 2628, height: 966 }}\n\
                 \x20     drawUIOutsideSafeArea: {draw}\n"
            )
        };
        for (draw, want) in [("true", true), ("false", false)] {
            let vc = crate::vehicle_config::VehicleConfig::from_yaml(yaml(draw).as_bytes()).expect("parse");
            assert!(vc.view_areas_enabled(), "a real inset arms viewAreas without the toggle");
            let cfg = vc.apply(DeviceConfig::default());
            assert_eq!(cfg.main_safe_area, Some((0, 168, 2628, 966)));
            assert_eq!(cfg.main_draw_outside_safe, want, "draw={draw}");
            let disp = main_display(&build_info(&cfg));
            let areas = disp["viewAreas"].as_array().unwrap();
            assert_eq!(areas.len(), 1);
            let safe = areas[0].as_dictionary().unwrap()["safeArea"].as_dictionary().unwrap();
            assert_eq!(safe["originXPixels"].as_signed_integer(), Some(0));
            assert_eq!(safe["originYPixels"].as_signed_integer(), Some(168));
            assert_eq!(safe["widthPixels"].as_signed_integer(), Some(2628));
            assert_eq!(safe["heightPixels"].as_signed_integer(), Some(966));
            assert_eq!(safe["drawUIOutsideSafeArea"].as_boolean(), Some(want), "draw={draw}");
        }
        // No safe area in the push: full-bleed, flag false — today's behaviour, byte-identical.
        let none = "displayPanelsConfig:\n  mainDisplayPanel:\n    pixelDimensions: { width: 2914, height: 1134 }\n";
        let vc = crate::vehicle_config::VehicleConfig::from_yaml(none.as_bytes()).expect("parse");
        assert!(!vc.view_areas_enabled());
        let cfg = vc.apply(DeviceConfig::default());
        assert_eq!(cfg.main_safe_area, None);
        let disp = main_display(&build_info(&cfg));
        let safe = disp["viewAreas"].as_array().unwrap()[0].as_dictionary().unwrap()["safeArea"].as_dictionary().unwrap();
        assert_eq!(safe["originYPixels"].as_signed_integer(), Some(0));
        assert_eq!(safe["heightPixels"].as_signed_integer(), Some(1134));
        assert_eq!(safe["drawUIOutsideSafeArea"].as_boolean(), Some(false));
    }

    fn main_display(info: &[u8]) -> Dictionary {
        let d: Value = plist::from_bytes(info).unwrap();
        d.as_dictionary().unwrap()["displays"].as_array().unwrap()[0]
            .as_dictionary()
            .unwrap()
            .clone()
    }

    #[test]
    fn info_with_lever_declares_two_areas_and_a_consistent_initial_adjacency_pair() {
        let cfg = DeviceConfig { display_width: 2400, display_height: 960, ..DeviceConfig::default() };
        for (spec, initial, adjacent) in [(GOOD, 0, 1), (BAD, 1, 0)] {
            let a = parse_view_area_2(spec).unwrap();
            assert!(a.contained_in(cfg.display_width, cfg.display_height));
            let disp = main_display(&build_info_with_view_area_2(&cfg, Some(a)));
            assert_eq!(disp["initialViewArea"].as_signed_integer().unwrap(), initial, "{spec}");
            let adj = disp["adjacentViewAreas"].as_array().unwrap();
            assert_eq!(adj.len(), 1, "{spec}");
            assert_eq!(adj[0].as_signed_integer().unwrap(), adjacent, "{spec}");
            let areas = disp["viewAreas"].as_array().unwrap();
            assert_eq!(areas.len(), 2, "{spec}");
            for v in areas {
                let v = v.as_dictionary().unwrap();
                assert_eq!(v["viewAreaTransitionControl"].as_boolean(), Some(true), "{spec}");
            }
            let a1 = areas[1].as_dictionary().unwrap();
            assert_eq!(a1["originXPixels"].as_signed_integer().unwrap(), a.x);
            assert_eq!(a1["originYPixels"].as_signed_integer().unwrap(), a.y);
            assert_eq!(a1["widthPixels"].as_signed_integer().unwrap(), a.w);
            assert_eq!(a1["heightPixels"].as_signed_integer().unwrap(), a.h);
        }
    }

    #[test]
    fn info_without_lever_is_the_single_area_default() {
        // `None` is what a refused lever resolves to, so this is also the "refusal emits the
        // byte-identical default" guarantee — the same shape the /info fixture test pins.
        let cfg = DeviceConfig::default();
        let disp = main_display(&build_info_with_view_area_2(&cfg, None));
        assert_eq!(disp["initialViewArea"].as_signed_integer().unwrap(), 0);
        assert!(disp["adjacentViewAreas"].as_array().unwrap().is_empty());
        let areas = disp["viewAreas"].as_array().unwrap();
        assert_eq!(areas.len(), 1);
        assert_eq!(
            areas[0].as_dictionary().unwrap()["viewAreaTransitionControl"].as_boolean(),
            Some(false)
        );
    }

    // ---- pushed config vs bench lever precedence (app-driven since 2026-09-05; the lever is
    // ---- no-config-only since 2026-10-19) -----------------------------------------------------
    // Driven through `resolve_view_area_2` with the lever spec passed in, so no test here touches
    // the process environment or `/tmp` — the other tests in this module call `build_info`, which
    // reads both, and a `set_var` from a parallel test thread would race them.

    const PANEL: (i64, i64) = (2400, 960);
    const CONFIG_AREA: ViewArea2 = ViewArea2 { x: 0, y: 0, w: 1200, h: 960, initial: true };

    fn cfg_with(second: Option<ViewArea2>) -> DeviceConfig {
        DeviceConfig {
            display_width: PANEL.0,
            display_height: PANEL.1,
            main_view_area_2: second,
            ..DeviceConfig::default()
        }
    }

    #[test]
    fn pushed_config_area_wins_over_the_bench_lever() {
        // Both sources armed with DIFFERENT rects (GOOD is 1600x960@800,0): the config's must be the
        // one declared, initial flag included.
        let got = resolve_view_area_2(&cfg_with(Some(CONFIG_AREA)), Some(GOOD.into()));
        assert_eq!(got, Some(CONFIG_AREA));
        assert_ne!(got, parse_view_area_2(GOOD), "the lever rect must not leak through");
    }

    #[test]
    fn bench_lever_is_the_fallback_only_when_no_host_config_is_in_force() {
        // `cfg_with` builds `host_configured: false` — the no-config / rejected-config box.
        let got = resolve_view_area_2(&cfg_with(None), Some(GOOD.into()));
        assert_eq!(got, parse_view_area_2(GOOD));
        assert_eq!(resolve_view_area_2(&cfg_with(None), None), None);
    }

    /// D3 (2026-10-19): a pushed config that declares ONE area declares one area. A stale
    /// `/tmp/carplay_viewarea2` used to be picked up here with the app connected, so an app that
    /// had switched the second area OFF still got one.
    #[test]
    fn host_config_in_force_ignores_the_bench_lever() {
        let configured = DeviceConfig { host_configured: true, ..cfg_with(None) };
        assert_eq!(resolve_view_area_2(&configured, Some(GOOD.into())), None);
        assert_eq!(resolve_view_area_2(&configured, None), None);
        // ...and a configured area still wins exactly as before.
        let both = DeviceConfig { host_configured: true, ..cfg_with(Some(CONFIG_AREA)) };
        assert_eq!(resolve_view_area_2(&both, Some(GOOD.into())), Some(CONFIG_AREA));
    }

    /// `apply()` is the only place `host_configured` is set, and it runs only on carplayd's
    /// parse-success path — so the flag tracks "a host config is in force" exactly.
    #[test]
    fn apply_marks_the_config_host_configured() {
        assert!(!DeviceConfig::default().host_configured, "the compiled base is not host config");
        let vc = crate::vehicle_config::VehicleConfig::from_yaml(b"name: X\n").unwrap();
        assert!(vc.apply(DeviceConfig::default()).host_configured);
    }

    #[test]
    fn refused_config_area_declares_one_area_and_does_not_fall_back_to_the_lever() {
        // Extends to 2401 on a 2400-wide panel — the device-proven teardown class.
        let spill = ViewArea2 { x: 801, y: 0, w: 1600, h: 960, initial: false };
        assert!(!spill.contained_in(PANEL.0, PANEL.1));
        assert_eq!(resolve_view_area_2(&cfg_with(Some(spill)), Some(GOOD.into())), None);
        // A non-positive config rect is refused the same way, lever or no lever.
        let flat = ViewArea2 { x: 0, y: 0, w: 1600, h: 0, initial: false };
        assert_eq!(resolve_view_area_2(&cfg_with(Some(flat)), Some(GOOD.into())), None);
        assert_eq!(resolve_view_area_2(&cfg_with(Some(flat)), None), None);
    }

    #[test]
    fn pushed_config_area_reaches_the_wire_with_the_same_shape_as_the_lever() {
        // The config path feeds the SAME `view_areas` builder as the lever, so the wire shape is
        // one shape: two entries, both with transitionControl, initial/adjacency from the flag.
        let cfg = cfg_with(Some(CONFIG_AREA));
        let second = resolve_view_area_2(&cfg, None).expect("contained + positive");
        let disp = main_display(&build_info_with_view_area_2(&cfg, Some(second)));
        assert_eq!(disp["initialViewArea"].as_signed_integer().unwrap(), 1);
        assert_eq!(disp["adjacentViewAreas"].as_array().unwrap()[0].as_signed_integer().unwrap(), 0);
        let areas = disp["viewAreas"].as_array().unwrap();
        assert_eq!(areas.len(), 2);
        let a1 = areas[1].as_dictionary().unwrap();
        assert_eq!(a1["widthPixels"].as_signed_integer().unwrap(), 1200);
        assert_eq!(a1["heightPixels"].as_signed_integer().unwrap(), 960);
        assert_eq!(a1["viewAreaTransitionControl"].as_boolean(), Some(true));
    }

    // ---- statusBarEdge / physicalDimensions ---------------------------------------------------
    // The two goldens were written by the code as it stood BEFORE these keys existed, from
    // `DeviceConfig::default()` and from `GOLDEN_YAML` (two main areas, alt display 800x480).

    const GOLDEN_DEFAULT: &[u8] = include_bytes!("../tests/fixtures_info_default.bin");
    const GOLDEN_PUSHED_ALT: &[u8] = include_bytes!("../tests/fixtures_info_pushed_alt.bin");

    const GOLDEN_YAML: &str = r#"
name: Golden
displayPanelsConfig:
  mainDisplayPanel:
    displayPanelID: DisplayPanel.Main
    pixelDimensions: { width: 2400, height: 960 }
  altDisplayPanels:
  - displayPanelID: DisplayPanel.Alt1
    pixelDimensions: { width: 800, height: 480 }
    displayProperties:
    - showsInstruments
videoStreamsConfig:
  mainVideoStream:
    maxFPS: 30
    viewAreas:
    - viewArea: { originX: 0, originY: 0, width: 2400, height: 960 }
      safeArea: { originX: 100, originY: 0, width: 2200, height: 960 }
      drawUIOutsideSafeArea: true
    - viewArea: { originX: 800, originY: 0, width: 1600, height: 960 }
      safeArea: { originX: 800, originY: 0, width: 1600, height: 960 }
  altVideoStreams:
  - pixelDimensions: { width: 800, height: 480 }
    maxFPS: 30
    viewAreas:
    - viewArea: { originX: 0, originY: 0, width: 800, height: 480 }
      safeArea: { originX: 50, originY: 0, width: 700, height: 480 }
"#;

    /// `/info` (alt display declared) from `GOLDEN_YAML` with the given lines inserted after main
    /// `viewAreas[0]`, main `viewAreas[1]`, the main panel and the alt panel. Empty strings leave
    /// the document byte-identical to `GOLDEN_YAML`.
    fn pushed(edge0: &str, edge1: &str, main_mm: &str, alt_mm: &str) -> Vec<u8> {
        let y = GOLDEN_YAML
            .replace("      drawUIOutsideSafeArea: true\n", &format!("      drawUIOutsideSafeArea: true\n{edge0}"))
            .replace(
                "      safeArea: { originX: 800, originY: 0, width: 1600, height: 960 }\n",
                &format!("      safeArea: {{ originX: 800, originY: 0, width: 1600, height: 960 }}\n{edge1}"),
            )
            .replace(
                "    pixelDimensions: { width: 2400, height: 960 }\n",
                &format!("    pixelDimensions: {{ width: 2400, height: 960 }}\n{main_mm}"),
            )
            .replace(
                "    displayProperties:\n",
                &format!("{alt_mm}    displayProperties:\n"),
            );
        let vc = crate::vehicle_config::VehicleConfig::from_yaml(y.as_bytes()).expect("parse");
        let cfg = vc.apply(DeviceConfig::default());
        let second = resolve_view_area_2(&cfg, None);
        assert!(second.is_some());
        build_info_parts(&cfg, second, Some((800, 480)))
    }

    fn displays(info: &[u8]) -> Vec<Dictionary> {
        let d: Value = plist::from_bytes(info).unwrap();
        d.as_dictionary().unwrap()["displays"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_dictionary().unwrap().clone())
            .collect()
    }

    fn int(d: &Dictionary, k: &str) -> i64 {
        d[k].as_signed_integer().unwrap()
    }

    #[test]
    fn absent_keys_leave_info_byte_identical_to_the_pre_change_golden() {
        assert_eq!(build_info_parts(&DeviceConfig::default(), None, None), GOLDEN_DEFAULT);
        assert_eq!(pushed("", "", "", ""), GOLDEN_PUSHED_ALT);
    }

    #[test]
    fn cluster_knob_emits_a_uid6_device_bound_to_the_alt_display_only_when_both_hold() {
        let hids = |info: &[u8]| -> Vec<Dictionary> {
            let d: Value = plist::from_bytes(info).unwrap();
            d.as_dictionary().unwrap()["hidDevices"]
                .as_array()
                .unwrap()
                .iter()
                .map(|v| v.as_dictionary().unwrap().clone())
                .collect()
        };
        let uid6 = |hs: &[Dictionary]| hs.iter().find(|h| h["uuid"].as_string() == Some("6")).cloned();

        // Default (cluster_knob off): no uid-6 device, with or without an alt display.
        assert!(uid6(&hids(&build_info_parts(&DeviceConfig::default(), None, None))).is_none());
        assert!(uid6(&hids(&build_info_parts(&DeviceConfig::default(), None, Some((800, 480))))).is_none());

        let knob = DeviceConfig { cluster_knob: true, ..DeviceConfig::default() };
        // cluster_knob on but NO alt display: still absent (its displayUUID foreign key would dangle).
        assert!(uid6(&hids(&build_info_parts(&knob, None, None))).is_none());
        // cluster_knob on WITH an alt display: present, bound to the alt/cluster display uuid, with
        // Apple's exact 70-byte knob descriptor.
        let dev = uid6(&hids(&build_info_parts(&knob, None, Some((800, 480))))).expect("uid-6 emitted");
        assert_eq!(dev["displayUUID"].as_string(), Some(alt_display_uuid().as_str()));
        assert_eq!(dev["name"].as_string(), Some("CarLink Cluster Knob"));
        assert_eq!(dev["hidDescriptor"].as_data().map(<[u8]>::len), Some(knob_descriptor().len()));
    }

    #[test]
    fn status_bar_edge_is_emitted_on_main_areas_and_never_on_alt() {
        for (name, want) in [("auto", 0), ("bottom", 1), ("driver", 2), ("DRIVER", 2), ("Bottom", 1)] {
            let info = pushed(
                &format!("      statusBarEdge: {name}\n"),
                "      statusBarEdge: bottom\n",
                "",
                "",
            );
            let d = displays(&info);
            let main = d[0]["viewAreas"].as_array().unwrap();
            assert_eq!(int(main[0].as_dictionary().unwrap(), "viewAreaStatusBarEdge"), want, "{name}");
            assert_eq!(int(main[1].as_dictionary().unwrap(), "viewAreaStatusBarEdge"), 1);
            assert_eq!(int(&d[1], "type"), 111);
            for a in d[1]["viewAreas"].as_array().unwrap() {
                assert!(!a.as_dictionary().unwrap().contains_key("viewAreaStatusBarEdge"));
            }
        }
        // The builder itself never writes the key for a non-main display, whatever it is handed.
        let v = view_areas(800, 480, None, false, false, None, (2, 2));
        assert!(!v.as_array().unwrap()[0].as_dictionary().unwrap().contains_key("viewAreaStatusBarEdge"));
        // An out-of-range ordinal in a directly constructed config is emitted as 0.
        let v = view_areas(800, 480, None, false, true, None, (7, 0));
        assert_eq!(int(v.as_array().unwrap()[0].as_dictionary().unwrap(), "viewAreaStatusBarEdge"), 0);
    }

    #[test]
    fn refused_status_bar_edge_is_byte_identical_to_absent() {
        for bad in ["top", "3", "[driver]", "\"\"", "{ edge: driver }"] {
            let info = pushed(&format!("      statusBarEdge: {bad}\n"), "", "", "");
            assert_eq!(info, GOLDEN_PUSHED_ALT, "{bad}");
        }
    }

    #[test]
    fn physical_dimensions_are_emitted_on_main_and_alt() {
        let info = pushed(
            "",
            "",
            "    physicalDimensions: { width: 300, height: 120 }\n",
            "    physicalDimensions: { width: 304, height: 76 }\n",
        );
        let d = displays(&info);
        assert_eq!((int(&d[0], "widthPhysical"), int(&d[0], "heightPhysical")), (300, 120));
        assert_eq!((int(&d[1], "widthPhysical"), int(&d[1], "heightPhysical")), (304, 76));
        // The bounds themselves are accepted.
        let info = pushed("", "", "    physicalDimensions: { width: 1, height: 2000 }\n", "");
        let d = displays(&info);
        assert_eq!((int(&d[0], "widthPhysical"), int(&d[0], "heightPhysical")), (1, 2000));
        assert_eq!((int(&d[1], "widthPhysical"), int(&d[1], "heightPhysical")), (0, 0));
    }

    #[test]
    fn refused_physical_dimensions_are_byte_identical_to_absent() {
        for bad in [
            "{ width: 300 }",
            "{ height: 120 }",
            "{ width: 0, height: 120 }",
            "{ width: 300, height: 0 }",
            "{ width: -300, height: 120 }",
            "{ width: 2001, height: 120 }",
            "{ width: 300, height: 2001 }",
            "{ width: 300.5, height: 120 }",
            "{ width: wide, height: 120 }",
            "300",
            "[300, 120]",
        ] {
            let main = pushed("", "", &format!("    physicalDimensions: {bad}\n"), "");
            assert_eq!(main, GOLDEN_PUSHED_ALT, "main {bad}");
            let alt = pushed("", "", "", &format!("    physicalDimensions: {bad}\n"));
            assert_eq!(alt, GOLDEN_PUSHED_ALT, "alt {bad}");
        }
    }

    // ---- app-pushed /info additions (plan G5) --------------------------------------------------

    #[test]
    fn no_extension_is_byte_identical_to_the_goldens() {
        assert_eq!(
            build_info_parts_ext(&DeviceConfig::default(), None, None, None),
            GOLDEN_DEFAULT
        );
        let vc = crate::vehicle_config::VehicleConfig::from_yaml(GOLDEN_YAML.as_bytes()).expect("parse");
        let cfg = vc.apply(DeviceConfig::default());
        let second = resolve_view_area_2(&cfg, None);
        assert_eq!(
            build_info_parts_ext(&cfg, second, Some((800, 480)), None),
            GOLDEN_PUSHED_ALT
        );
    }

    /// The macOS app pushes the `vehicleStateProtocolInfo` tree in flow style (one line per
    /// characteristic). With every Ultra lever on, the compact document and the block-style form
    /// of the same tree (both written by the app's tests, `VDPTests.swift`) give byte-identical
    /// `/info`, and the compact one fits the SUBSCRIBE limit with the app's base document beside it.
    #[test]
    fn compact_and_block_pushed_documents_give_identical_info_bytes() {
        use crate::vehicle_config::{tests::APP_EMITTED_DOCUMENT, VehicleConfig};
        const COMPACT: &str = include_str!("../tests/fixtures_vdp/pushed_ultra_all_on.yaml");
        const BLOCK: &str = include_str!("../tests/fixtures_vdp/pushed_ultra_all_on_block.yaml");
        // host/MacHost OCBM.maxSubscribeYAML: 65536 - opcode - newline - "mic_host_eld: false\n".
        const MAX_SUBSCRIBE_YAML: usize = 65_514;
        let info = |pushed: &str| {
            let doc = format!("{APP_EMITTED_DOCUMENT}{pushed}");
            let vc = VehicleConfig::from_yaml(doc.as_bytes()).expect("parse");
            let ext = vc.info_extensions();
            assert_eq!(
                ext.keys().collect::<Vec<_>>(),
                ["vehicleStateProtocolInfo", "uiSyncInfo", "fileTransferInfo", "displayPanels", "showsInstrumentsIdentifier"],
                "accepted whole"
            );
            (doc.len(), build_info_parts_ext(&vc.apply(DeviceConfig::default()), None, None, Some(&ext)), ext)
        };
        let (compact_len, compact, ext) = info(COMPACT);
        let (block_len, block, block_ext) = info(BLOCK);
        assert!(COMPACT != BLOCK && COMPACT.contains("- {iid: 258,type: 1157628163,"));
        assert_eq!(ext, block_ext);
        assert_eq!(compact, block, "identical /info bytes");
        // Navigation + every catalog accessory (16 with the add-ons, clusterContent and the
        // gasoline `engine` set: InternalCombustionEngine, Fuel, UIControl).
        let accs = ext["vehicleStateProtocolInfo"].as_dictionary().unwrap()["pluginConfigs"].as_array().unwrap()[0]
            .as_dictionary()
            .unwrap()["accessories"]
            .as_array()
            .unwrap()
            .len();
        assert_eq!(accs, 17);
        assert!(block_len > MAX_SUBSCRIBE_YAML / 2, "{block_len} B");
        // Base document + every Ultra lever: at most 36 KiB, so at least 28 KiB of the limit remain
        // for the OEM icon set and free text.
        assert!(compact_len <= 36 * 1024 && MAX_SUBSCRIBE_YAML - compact_len >= 28 * 1024, "{compact_len} B");
    }

    #[test]
    fn a_pushed_extension_adds_exactly_its_keys() {
        let parse = |b: &[u8]| {
            Value::from_reader(std::io::Cursor::new(b))
                .expect("plist")
                .into_dictionary()
                .expect("dict")
        };
        let ext = crate::info_ext::tests::navigation();
        let off = parse(&build_info_parts_ext(&DeviceConfig::default(), None, None, None));
        let mut on = parse(&build_info_parts_ext(&DeviceConfig::default(), None, None, Some(&ext)));
        // No allowed extension key is one the box writes itself.
        for key in crate::info_ext::ALLOWED_INFO_KEYS {
            assert!(!off.contains_key(key), "{key}");
        }
        let added = on.remove("vehicleStateProtocolInfo").expect("key present when pushed");
        assert_eq!(Some(&added), ext.get("vehicleStateProtocolInfo"), "the app's value, unchanged");
        assert_eq!(on, off, "no other key changes");

        // Steps D6 / D7: `displayPanels` and `uiSyncInfo` are added the same way and change nothing else.
        let doc: serde_yaml::Value = serde_yaml::from_str(
            "info_extensions:\n  uiSyncInfo: {}\n  displayPanels:\n    - uid: \"p\"\n      widthPixels: 800\n",
        )
        .unwrap();
        let ext2 = crate::info_ext::parse_info_extensions(&doc["info_extensions"]).expect("accepted");
        let mut on2 = parse(&build_info_parts_ext(&DeviceConfig::default(), None, None, Some(&ext2)));
        assert_eq!(on2.remove("uiSyncInfo").as_ref(), ext2.get("uiSyncInfo"));
        assert_eq!(on2.remove("displayPanels").as_ref(), ext2.get("displayPanels"));
        assert_eq!(on2, off, "no other key changes");
        // The bytes with no extension are the bytes of the plain builder.
        assert_eq!(
            build_info_parts_ext(&DeviceConfig::default(), None, None, None),
            build_info_parts_ext(&DeviceConfig::default(), None, None, Some(&plist::Dictionary::new()))
        );
    }

    #[test]
    fn pushed_display_uuids_are_validated() {
        let y = |s: &str| parse_display_uuids(&serde_yaml::from_str::<serde_yaml::Value>(s).unwrap());
        assert_eq!(y("~"), Ok(None));
        assert_eq!(
            y("{main: Center-1, alt: Cluster_1.a}"),
            Ok(Some(("Center-1".to_string(), "Cluster_1.a".to_string())))
        );
        for bad in [
            "[a, b]",
            "{main: a}",
            "{alt: a}",
            "{main: a, alt: a}",
            "{main: \"\", alt: b}",
            "{main: \"a b\", alt: c}",
            "{main: 1, alt: b}",
            "{main: a, alt: b, other: c}",
        ] {
            assert!(y(bad).is_err(), "{bad}");
        }
        let long = "x".repeat(MAX_DISPLAY_UUID_LEN + 1);
        assert!(y(&format!("{{main: {long}, alt: b}}")).is_err());
        assert!(y(&format!("{{main: {}, alt: b}}", &long[..MAX_DISPLAY_UUID_LEN])).is_ok());
    }

    /// `CarPlayStartSession` (0x4301) param 5 defaults to this receiver's `/info` `sourceVersion`.
    #[test]
    fn default_source_version_is_the_start_session_default() {
        assert_eq!(DeviceConfig::default().source_version, iap2_core::session::DEFAULT_SOURCE_VERSION);
    }
}

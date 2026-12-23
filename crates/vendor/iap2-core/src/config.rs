//! The iAP2 side's reader for the app-pushed `VehicleConfig` YAML (docs/carplay/04_CAPABILITIES_AND_CONFIG.md: anything configurable is
//! app-driven; the box presents what the app pushed).
//!
//! The macOS app ships one YAML at OCBM SUBSCRIBE and ocbmd lands it at `/tmp/carplay_cfg.yaml`
//! BEFORE it flips `/tmp/host_present` — and the supervisor only starts the phone-facing daemons on
//! that presence edge, so the document is always on disk before any Identify is built. The receiver
//! parses the same file for the `/info`-facing half (`receiver::vehicle_config`); this module reads
//! only the subtrees the iAP2 layer needs, and serde ignores everything else.
//!
//! ONE file, ONE schema, TWO readers with disjoint interests — deliberately not a second
//! representation of the same config (a derived side-file would be a divergence waiting to happen,
//! and would make ocbmd a config interpreter when it is defined as a dumb byte pipe, docs/ocbm/00_PROTOCOL.md).
//!
//! FOOTPRINT NOTE: serde + serde_yaml cost a MEASURED +66 KB packed / +132 KB unpacked on iap2d
//! (armv7-musl release, UPX-3.96: 200,784 -> 268,160 B packed). An earlier minimal probe predicted
//! +59 KB — real derive on these structs costs ~13% more, so quote the 66 KB figure. Accepted
//! because it is paid once for the whole iAP2 side and collapses into a single copy if the CarPlay
//! daemons are ever consolidated into one multi-applet binary.

use serde::Deserialize;

/// Where ocbmd lands the app-pushed document — the same hardcoded path the receiver and ocbmd use.
/// Deliberately NOT overridable by an environment variable: a per-reader override would let one
/// process read its `/info` half from one document and its iAP2 half from another, breaking this
/// module's whole point. [`Iap2Config::load_from`] is the test/bench seam instead.
pub const CFG_FILE: &str = "/tmp/carplay_cfg.yaml";

/// Refuse to read an implausibly large document rather than allocate on a corrupt/hostile file —
/// the same bound the receiver applies.
const MAX_CFG_BYTES: u64 = 256 * 1024;

/// The iAP2-relevant slice of the app's YAML. Every field is optional: a document that omits them
/// (or a missing file) yields the default, which leaves every existing compiled behaviour in place.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct Iap2Config {
    /// Our extension (not a stock Apple `VehicleConfig` key): which metadata declaration tier the
    /// accessory advertises, and which features to drop from it.
    #[serde(default)]
    pub metadata: MetadataConfig,
    /// `iapConfig:` — the Simulator's own compiled-schema naming for the iAP2 subtree (docs/carplay/03_SDK_GROUND_TRUTH.md §7
    /// records `iapConfig.enablementConfig.appDiscovery`, so this is Apple's key, not ours).
    #[serde(rename = "iapConfig", default)]
    pub iap_config: IapConfigSection,
    /// `theme_asset` — OUR extension (top-level, snake_case): the theme asset the app's settings
    /// name, for `CarPlayStartSession` (0x4301) params 6 / 7. Kept raw and validated at the point
    /// of use ([`Self::theme_asset`]). Absent = none. It reaches the wire only in a 0x4301 sent
    /// under the `carplay_start_session` lever.
    #[serde(default)]
    pub theme_asset: Option<serde_yaml::Value>,
    /// `carplay_start_session` — OUR extension (top-level, snake_case): the
    /// `CarPlayAvailability` (0x4300) / `CarPlayStartSession` (0x4301) lever. Kept raw and
    /// validated at the point of use ([`Self::start_session_lever`]). Absent = everything off.
    #[serde(default)]
    pub carplay_start_session: Option<serde_yaml::Value>,
}

/// The pushed `carplay_start_session: {wired, wireless, source_version?, sdk_version?,
/// security_type?, mutual_auth, theme_assets}` block. Default = all off: no Identify declares the 0x4300 / 0x4301 pair and no
/// 0x4301 is sent.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct StartSessionLever {
    /// Wired Identify declares the pair; `iap2d` answers 0x4300 with 0x4301 WiredAttributes.
    pub wired: bool,
    /// Bluetooth Identify declares the pair; `btd` answers 0x4300 with 0x4301 WirelessAttributes.
    pub wireless: bool,
    /// Param 5 override. `None` = the receiver's `/info` `sourceVersion`.
    pub source_version: Option<String>,
    /// Param 6 override, used only with a theme asset. `None` = the theme asset's `sdk_version`.
    pub sdk_version: Option<String>,
    /// Param 8 `SupportsMutualAuthentication` = true. Off = param 8 absent.
    pub mutual_auth: bool,
    /// Identify `TransportSupportsThemeAssets` (sub 5 of param 16 `USBHostTransportComponent` on
    /// the wired arm, of param 24 `WirelessCarPlayTransportComponent` on the Bluetooth arm), on
    /// the arms whose lever is on. Off = sub 5 absent.
    pub theme_assets: bool,
    /// WirelessAttributes sub 4 `SecurityType` value. `None` = sub 4 absent. Apple's table: 0-2
    /// Reserved, 3 WPA3 Personal Transition, 4 WPA3 Personal Only; the references differ for a
    /// WPA2 access point (absent, or 2), so the value is the app's.
    pub security_type: Option<u8>,
}

impl StartSessionLever {
    /// Validate a pushed block. A null block is the default. `Err` = why it is refused.
    pub fn parse(v: &serde_yaml::Value) -> Result<Self, String> {
        if v.is_null() {
            return Ok(Self::default());
        }
        let map = v.as_mapping().ok_or_else(|| "not a mapping".to_string())?;
        let mut out = Self::default();
        let flag = |k: &str, val: &serde_yaml::Value| val.as_bool().ok_or_else(|| format!("{k} is not a boolean"));
        let text = |k: &str, val: &serde_yaml::Value| -> Result<Option<String>, String> {
            if val.is_null() {
                return Ok(None);
            }
            let s = val.as_str().ok_or_else(|| format!("{k} is not a string"))?;
            if !ThemeAsset::text_ok(s) {
                return Err(format!("{k} {s:?} is not 1 to {MAX_THEME_ASSET_STR} printable ASCII characters"));
            }
            Ok(Some(s.to_string()))
        };
        for (k, val) in map {
            match k.as_str() {
                Some("wired") => out.wired = flag("wired", val)?,
                Some("wireless") => out.wireless = flag("wireless", val)?,
                Some("mutual_auth") => out.mutual_auth = flag("mutual_auth", val)?,
                Some("theme_assets") => out.theme_assets = flag("theme_assets", val)?,
                Some("security_type") if val.is_null() => out.security_type = None,
                Some("security_type") => {
                    let n = val.as_u64().ok_or_else(|| "security_type is not an integer".to_string())?;
                    out.security_type =
                        Some(u8::try_from(n).map_err(|_| format!("security_type {n} does not fit uint8"))?);
                }
                Some("source_version") => out.source_version = text("source_version", val)?,
                Some("sdk_version") => out.sdk_version = text("sdk_version", val)?,
                Some(other) => return Err(format!("unknown key {other:?}")),
                None => return Err(format!("non-string key {k:?}")),
            }
        }
        Ok(out)
    }
}

/// A pushed theme asset (`theme_asset: {identifier, version, sdk_version?}`).
///
/// Field meaning is Apple's (`iap2messages-external` 0x4301 param 7 `AssetInformation` {0
/// `AssetIdentifier` utf8, 1 `AssetVersion` int32}, param 6 `CarPlaySDKVersion` utf8). Which
/// values an iPhone accepts for a given accessory is unknown.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ThemeAsset {
    pub identifier: String,
    pub version: i32,
    pub sdk_version: Option<String>,
}

/// Longest pushed theme asset identifier / SDK version string.
pub const MAX_THEME_ASSET_STR: usize = 64;

impl ThemeAsset {
    fn text_ok(s: &str) -> bool {
        !s.is_empty() && s.len() <= MAX_THEME_ASSET_STR && s.bytes().all(|b| b.is_ascii_graphic())
    }

    /// Validate a pushed `theme_asset` block. `Ok(None)` = a null block. `Err` = why it is refused.
    pub fn parse(v: &serde_yaml::Value) -> Result<Option<Self>, String> {
        if v.is_null() {
            return Ok(None);
        }
        let map = v.as_mapping().ok_or_else(|| "not a mapping".to_string())?;
        let (mut identifier, mut version, mut sdk_version) = (None, None, None);
        for (k, val) in map {
            match k.as_str() {
                Some("identifier") => {
                    let s = val.as_str().ok_or_else(|| "identifier is not a string".to_string())?;
                    if !Self::text_ok(s) {
                        return Err(format!("identifier {s:?} is not 1 to {MAX_THEME_ASSET_STR} printable ASCII characters"));
                    }
                    identifier = Some(s.to_string());
                }
                Some("version") => {
                    let n = val.as_i64().ok_or_else(|| "version is not an integer".to_string())?;
                    version = Some(i32::try_from(n).map_err(|_| format!("version {n} does not fit int32"))?);
                }
                Some("sdk_version") => {
                    let s = val.as_str().ok_or_else(|| "sdk_version is not a string".to_string())?;
                    if !Self::text_ok(s) {
                        return Err(format!("sdk_version {s:?} is not 1 to {MAX_THEME_ASSET_STR} printable ASCII characters"));
                    }
                    sdk_version = Some(s.to_string());
                }
                Some(other) => return Err(format!("unknown key {other:?}")),
                None => return Err(format!("non-string key {k:?}")),
            }
        }
        match (identifier, version) {
            (Some(identifier), Some(version)) => Ok(Some(Self { identifier, version, sdk_version })),
            _ => Err("identifier and version are both required".to_string()),
        }
    }

    /// The `CarPlayStartSession` (0x4301) carrying this asset: Port (param 2, required), param 6
    /// `CarPlaySDKVersion` when an SDK version was pushed, param 7 `AssetInformation`. Param 8
    /// `SupportsMutualAuthentication` is left unset. The caller adds the bearer group.
    pub fn start_session(&self, port: u32) -> crate::session::CarPlayStartSession<'_> {
        crate::session::CarPlayStartSession {
            port,
            car_play_sdk_version: self.sdk_version.as_deref(),
            asset: Some(crate::session::AssetInformation {
                asset_identifier: &self.identifier,
                asset_version: self.version,
            }),
            ..Default::default()
        }
    }
}

/// `iapConfig:` — vehicle identity for Identify params 20/21 (docs/carplay/04_CAPABILITIES_AND_CONFIG.md C6).
#[derive(Debug, Clone, Default, Deserialize)]
pub struct IapConfigSection {
    #[serde(rename = "vehicleInfo", default)]
    pub vehicle_info: Option<VehicleInfoConfig>,
    /// PRESENCE of this block is what arms param 21 at all — an absent block leaves the historical
    /// emission (no param 21) byte-for-byte intact. Note the three-way distinction, which is standard
    /// serde and fails safe: the key omitted entirely AND a null block (`vehicleStatus:` with nothing
    /// under it) both read as `None` (param 21 OFF); `vehicleStatus: {}` reads as `Some` with no
    /// capabilities and DOES arm it.
    #[serde(rename = "vehicleStatus", default)]
    pub vehicle_status: Option<VehicleStatusConfig>,
    /// `iapConfig.location:` — Identify param 22 `LocationInformationComponent` capability flags.
    /// Absent = param 22 is not declared.
    #[serde(default)]
    pub location: Option<LocationConfig>,
    /// `iapConfig.routeGuidanceDisplay:` — Identify param 30 `RouteGuidanceDisplayComponent` limit
    /// subs 2-8 (plan F-14). Absent = param 30 carries only subs 0/1 (the historical bytes).
    #[serde(rename = "routeGuidanceDisplay", default)]
    pub route_guidance_display: Option<RouteGuidanceDisplayConfig>,
}

/// `iapConfig.routeGuidanceDisplay:` — the uint16 limit subs of Identify param 30. Names and ids from
/// `tools/i2mspec_dump.py --message 0x1D01 --text` (param 30): 2 MaxCurrentRoadNameLength,
/// 3 MaxDestinationNameLength, 4 MaxAfterManeuverRoadNameLength, 5 MaxManeuverDescriptionLength,
/// 6 MaxGuidanceManeuverStorageCapacity ("Set to 0 to receive all maneuvers"), 7 MaxLaneGuidance-
/// DescriptionLength, 8 MaxLaneGuidanceStorageCapacity ("Must be included to receive Lane Guidance
/// instructions. Set to 0 to receive all"). Each key absent = that sub is not emitted.
///
/// ```yaml
/// iapConfig:
///   routeGuidanceDisplay:
///     maxCurrentRoadNameLength: 40
///     maxGuidanceManeuverStorageCapacity: 0
/// ```
#[derive(Debug, Clone, Default, Deserialize)]
pub struct RouteGuidanceDisplayConfig {
    #[serde(rename = "maxCurrentRoadNameLength", default)]
    pub max_current_road_name_length: Option<u16>,
    #[serde(rename = "maxDestinationNameLength", default)]
    pub max_destination_name_length: Option<u16>,
    #[serde(rename = "maxAfterManeuverRoadNameLength", default)]
    pub max_after_maneuver_road_name_length: Option<u16>,
    #[serde(rename = "maxManeuverDescriptionLength", default)]
    pub max_maneuver_description_length: Option<u16>,
    #[serde(rename = "maxGuidanceManeuverStorageCapacity", default)]
    pub max_guidance_maneuver_storage_capacity: Option<u16>,
    #[serde(rename = "maxLaneGuidanceDescriptionLength", default)]
    pub max_lane_guidance_description_length: Option<u16>,
    #[serde(rename = "maxLaneGuidanceStorageCapacity", default)]
    pub max_lane_guidance_storage_capacity: Option<u16>,
}

impl RouteGuidanceDisplayConfig {
    /// `(param-30 sub id, value)` for each key present, ascending by sub id.
    pub fn limits(&self) -> Vec<(u16, u16)> {
        use crate::spec::ident::route_guidance as sub;
        [
            (sub::MAX_CURRENT_ROAD_NAME_LENGTH, self.max_current_road_name_length),
            (sub::MAX_DESTINATION_NAME_LENGTH, self.max_destination_name_length),
            (sub::MAX_AFTER_MANEUVER_ROAD_NAME_LENGTH, self.max_after_maneuver_road_name_length),
            (sub::MAX_MANEUVER_DESCRIPTION_LENGTH, self.max_maneuver_description_length),
            (sub::MAX_GUIDANCE_MANEUVER_STORAGE_CAPACITY, self.max_guidance_maneuver_storage_capacity),
            (sub::MAX_LANE_GUIDANCE_DESCRIPTION_LENGTH, self.max_lane_guidance_description_length),
            (sub::MAX_LANE_GUIDANCE_STORAGE_CAPACITY, self.max_lane_guidance_storage_capacity),
        ]
        .into_iter()
        .filter_map(|(id, v)| v.map(|v| (id, v)))
        .collect()
    }
}

/// `iapConfig.location:` — which NMEA sentence types the accessory declares it can generate.
///
/// ```yaml
/// iapConfig:
///   location:
///     sentences: [gga, rmc]
/// ```
#[derive(Debug, Clone, Default, Deserialize)]
pub struct LocationConfig {
    /// Apple's param-22 field names, lowerCamelCased, or the NMEA sentence names Apple's notes give
    /// for subs 17/18/20 (`gga`/`gpgga`, `rmc`/`gprmc`, `pascd`). See [`location_cap_id`].
    #[serde(default)]
    pub sentences: Vec<String>,
}

/// `iapConfig.vehicleInfo:` — Identify param 20 `VehicleInformationComponent` content.
///
/// ```yaml
/// iapConfig:
///   vehicleInfo:
///     engineTypes: [gasoline, electric]      # hybrid = two entries; sub 2 is [0+] in Apple's spec
///     chargingConnectors:
///       - type: ccs2
///         powerWatts: 150000
/// ```
#[derive(Debug, Clone, Default, Deserialize)]
pub struct VehicleInfoConfig {
    #[serde(rename = "engineTypes", default)]
    pub engine_types: Vec<String>,
    #[serde(rename = "chargingConnectors", default)]
    pub charging_connectors: Vec<ChargingConnectorConfig>,
    /// Sub 10, `utf8`. Free extra found while dumping Apple's table for C-0.
    #[serde(rename = "vehicleColorHexCode", default)]
    pub vehicle_color_hex_code: Option<String>,
}

/// One `chargingConnectors[]` entry: the connector enum (sub 11) plus its optional power rating,
/// which Apple models as a SEPARATE per-type sub (12-20), not as a field of the connector.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct ChargingConnectorConfig {
    #[serde(rename = "type", default)]
    pub connector_type: String,
    #[serde(rename = "powerWatts", default)]
    pub power_watts: Option<u32>,
}

/// `iapConfig.vehicleStatus:` — Identify param 21 `VehicleStatusComponent` capability flags.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct VehicleStatusConfig {
    /// Apple's own field names, lowerCamelCased (`range`, `rangeElectric`, `electricChargeInfo`, …)
    /// so this list can be diffed directly against `tools/i2mspec_dump.py --message 0x1D01`.
    #[serde(default)]
    pub capabilities: Vec<String>,
}

/// `metadata:` — the app-pushed replacement for the `CARPLAY_METADATA` / `/tmp/carplay_metadata`
/// bench levers (docs/carplay/04_CAPABILITIES_AND_CONFIG.md B3).
///
/// ```yaml
/// metadata:
///   tier: extended          # proven | extended | all   (`rx-only` is REFUSED — docs/carplay/05_METADATA_AND_CONTROLS.md §6.2)
///   skip: [call_history]    # optional feature names to drop from the declaration
/// ```
///
/// The `skip` list REPLACES the bench levers' lists rather than concatenating with them: app intent
/// must not be silently mixed with stale on-box experiment state.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct MetadataConfig {
    #[serde(default)]
    pub tier: Option<String>,
    #[serde(default)]
    pub skip: Vec<String>,
    /// Opt-in feature rows to declare in addition to the tier (`location`, `vehicle_status`).
    /// Unknown names are refused with a log line (`features::resolve_add`). Absent = none.
    #[serde(default)]
    pub add: Vec<String>,
}

/// The RESOLVED vehicle identity the Identify builder consumes: YAML names already mapped to Apple's
/// wire enums/sub-ids, so `message.rs` never does string matching on the hot path and an unknown name
/// is reported ONCE at parse time rather than silently dropped at emit time.
///
/// [`VehicleIdentity::baseline`] is exactly today's hardcoded emission, so every existing call site
/// keeps its bytes by construction. The proof is `message.rs::baseline_param20_is_byte_pinned`, a
/// HARDCODED param-20 byte fixture — deliberately not a comparison between two builder calls, which
/// would move together under any edit to `baseline()` and prove only that the wrappers delegate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VehicleIdentity {
    /// Param 20 sub 2, one TLV per entry. Apple's spec marks this `[0+]` (verified from the compiled
    /// spec archive, C-0), so a hybrid legitimately emits two.
    pub engine_types: Vec<u8>,
    /// Param 20: `(connector enum for sub 11, optional power in W for the matching sub 12-20)`.
    pub connectors: Vec<(u8, Option<u32>)>,
    /// Param 20 sub 10.
    pub color_hex: Option<String>,
    /// Param 21 capability sub-ids. `None` = do not emit param 21 at all (the historical default).
    pub status_caps: Option<Vec<u16>>,
    /// Param 22 capability sub-ids (ascending, deduped, non-empty). `None` = no
    /// `iapConfig.location` resolved; param 22 is then never emitted.
    pub location_caps: Option<Vec<u16>>,
    /// Param 30 limit subs `(sub id 2-8, value)`, ascending. Empty = subs 0/1 only (historical).
    /// Never applied to the BT-time `Wireless` arm.
    pub route_guidance_limits: Vec<(u16, u16)>,
}

impl Default for VehicleIdentity {
    fn default() -> Self {
        Self::baseline()
    }
}

impl VehicleIdentity {
    /// Today's compiled emission: EngineType=Gasoline, nothing else. Any call site passing this
    /// produces byte-identical Identify bytes to the pre-C6 builder.
    pub fn baseline() -> Self {
        Self {
            engine_types: vec![crate::spec::ident::vehicle_info::ENGINE_TYPE_GASOLINE],
            connectors: Vec::new(),
            color_hex: None,
            status_caps: None,
            location_caps: None,
            route_guidance_limits: Vec::new(),
        }
    }

    /// Does this identity carry the content of Identify component `param` (21 or 22)? Other ids:
    /// `false`.
    pub fn has_component(&self, param: u16) -> bool {
        match param {
            crate::spec::ident::VEHICLE_STATUS_COMPONENT => self.status_caps.is_some(),
            crate::spec::ident::LOCATION_INFORMATION_COMPONENT => {
                self.location_caps.as_ref().is_some_and(|c| !c.is_empty())
            }
            _ => false,
        }
    }

    /// Is this the untouched baseline? WILL be used for iap2d's one-line startup log when C-3 wires
    /// the config in (nothing calls it yet); also keeps the
    /// "config present but empty" case from looking like a configured EV.
    pub fn is_baseline(&self) -> bool {
        *self == Self::baseline()
    }
}

/// `engineTypes` name -> param-20 sub-2 enum. Apple's four values; matched case-insensitively.
fn engine_type_id(name: &str) -> Option<u8> {
    use crate::spec::ident::vehicle_info as sub;
    Some(match name.trim().to_ascii_lowercase().as_str() {
        "gasoline" | "petrol" => sub::ENGINE_TYPE_GASOLINE,
        "diesel" => sub::ENGINE_TYPE_DIESEL,
        "electric" | "ev" => sub::ENGINE_TYPE_ELECTRIC,
        "cng" => sub::ENGINE_TYPE_CNG,
        _ => return None,
    })
}

/// `chargingConnectors[].type` -> the param-20 sub-11 `SupportedChargingConnectors` enum.
///
/// Separators are STRIPPED, not folded to `_`. An earlier revision replaced `-`/space with `_`, which
/// worked for `nacs-dc` -> `nacs_dc` but silently turned `CCS-2` into `ccs_2`, matching no arm — so a
/// perfectly ordinary spelling of a Type-2 connector was dropped as "unknown". Stripping normalizes
/// every spelling of every name uniformly (`CCS-2`, `ccs 2`, `CCS_2` -> `ccs2`; `NACS-DC` -> `nacsdc`),
/// which also matters for dedup: two spellings of one connector must collapse to one enum, because
/// Apple's per-connector power subs are single-valued.
fn connector_enum(name: &str) -> Option<u8> {
    use crate::spec::ident::vehicle_info as sub;
    let norm: String = name
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .flat_map(|c| c.to_lowercase())
        .collect();
    Some(match norm.as_str() {
        "ccs1" => sub::SUPPORTED_CHARGING_CONNECTORS_CCS1,
        "ccs2" => sub::SUPPORTED_CHARGING_CONNECTORS_CCS2,
        "j1772" => sub::SUPPORTED_CHARGING_CONNECTORS_J1772,
        "chademo" => sub::SUPPORTED_CHARGING_CONNECTORS_CH_ADE_MO,
        "mennekes" => sub::SUPPORTED_CHARGING_CONNECTORS_MENNEKES,
        "gbtdc" => sub::SUPPORTED_CHARGING_CONNECTORS_GB_T_DC_,
        "gbtac" => sub::SUPPORTED_CHARGING_CONNECTORS_GB_T_AC_,
        "nacsdc" => sub::SUPPORTED_CHARGING_CONNECTORS_NACS_DC_,
        "nacsac" => sub::SUPPORTED_CHARGING_CONNECTORS_NACS_AC_,
        _ => return None,
    })
}

/// Connector enum (sub 11 value) -> the matching `PowerForConnectorType*` sub id (12-20).
///
/// Apple models a connector's power rating as a SEPARATE per-type sub rather than a field of the
/// connector, so this pairing is what keeps `{type, powerWatts}` in the YAML honest on the wire.
/// Written as an explicit table rather than `12 + enum`: the arithmetic holds for Apple's current
/// nine, but it is a coincidence of their ordering, not a rule, and a connector added out of order
/// would silently mis-assign power to the wrong type. `power_sub_matches_the_current_arithmetic`
/// pins the coincidence so the day it breaks is visible.
pub fn power_sub_for_connector(enum_v: u8) -> Option<u16> {
    use crate::spec::ident::vehicle_info as sub;
    Some(match enum_v {
        sub::SUPPORTED_CHARGING_CONNECTORS_CCS1 => sub::POWER_FOR_CONNECTOR_TYPE_CCS1,
        sub::SUPPORTED_CHARGING_CONNECTORS_CCS2 => sub::POWER_FOR_CONNECTOR_TYPE_CCS2,
        sub::SUPPORTED_CHARGING_CONNECTORS_J1772 => sub::POWER_FOR_CONNECTOR_TYPE_J1772,
        sub::SUPPORTED_CHARGING_CONNECTORS_CH_ADE_MO => sub::POWER_FOR_CONNECTOR_TYPE_CH_ADE_MO,
        sub::SUPPORTED_CHARGING_CONNECTORS_MENNEKES => sub::POWER_FOR_CONNECTOR_TYPE_MENNEKES,
        sub::SUPPORTED_CHARGING_CONNECTORS_GB_T_DC_ => sub::POWER_FOR_CONNECTOR_TYPE_GBT_DC,
        sub::SUPPORTED_CHARGING_CONNECTORS_GB_T_AC_ => sub::POWER_FOR_CONNECTOR_TYPE_GBT_AC,
        sub::SUPPORTED_CHARGING_CONNECTORS_NACS_DC_ => sub::POWER_FOR_CONNECTOR_TYPE_NACS_DC,
        sub::SUPPORTED_CHARGING_CONNECTORS_NACS_AC_ => sub::POWER_FOR_CONNECTOR_TYPE_NACS_AC,
        _ => return None,
    })
}

/// Validate `vehicleColorHexCode` down to the one shape Apple's field can mean: `#RRGGBB` (the `#`
/// optional on input, always emitted). Returns `None` — drop the sub — for anything else.
///
/// This is NOT the box overriding the app's choice: `#GGHHII` is not a colour the owner picked, it is
/// a malformed value, and dropping one optional sub is strictly better than putting it on the wire.
/// The concrete hazard is that sub 10 is free text landing in a NUL-terminated TLV: a YAML `"\0"`
/// escape survives into the string, and the phone's parser then reads a value whose length disagrees
/// with its declared length. Free text reaching a parser unsanitized is a mistake this project has
/// already paid for once (the app's YAML emitter, docs/carplay/04_CAPABILITIES_AND_CONFIG.md E). Length is bounded here too — the
/// `Tlv` length guards are `debug_assert!`s and are compiled out of the box's release build.
fn sanitize_color_hex(s: &str) -> Option<String> {
    let t = s.trim().trim_start_matches('#');
    if t.len() == 6 && t.bytes().all(|b| b.is_ascii_hexdigit()) {
        Some(format!("#{}", t.to_ascii_uppercase()))
    } else {
        if !s.trim().is_empty() {
            eprintln!(
                "[iap2-config] vehicleColorHexCode {s:?} is not #RRGGBB — dropped (sub 10 omitted)"
            );
        }
        None
    }
}

/// `vehicleStatus.capabilities[]` name -> param-21 presence-flag sub id (Apple's own field names).
fn status_cap_id(name: &str) -> Option<u16> {
    use crate::message::vehicle_status as sub;
    Some(match name.trim().to_ascii_lowercase().as_str() {
        "range" => sub::RANGE,
        "outsidetemperature" => sub::OUTSIDE_TEMPERATURE,
        "insidetemperature" => sub::INSIDE_TEMPERATURE,
        "rangewarning" => sub::RANGE_WARNING,
        "rangegasoline" => sub::RANGE_GASOLINE,
        "rangediesel" => sub::RANGE_DIESEL,
        "rangeelectric" => sub::RANGE_ELECTRIC,
        "rangecng" => sub::RANGE_CNG,
        "rangewarninggasoline" => sub::RANGE_WARNING_GASOLINE,
        "rangewarningdiesel" => sub::RANGE_WARNING_DIESEL,
        "rangewarningelectric" => sub::RANGE_WARNING_ELECTRIC,
        "rangewarningcng" => sub::RANGE_WARNING_CNG,
        "wiperstatus" => sub::WIPER_STATUS,
        "barometricpressure" => sub::BAROMETRIC_PRESSURE,
        "alerts" => sub::ALERTS,
        "passengerseatstatus" => sub::PASSENGER_SEAT_STATUS,
        "electricchargeinfo" => sub::ELECTRIC_CHARGE_INFO,
        "maxrangeinfo" => sub::MAX_RANGE_INFO,
        _ => return None,
    })
}

/// `location.sentences[]` name -> param-22 presence-flag sub id. Sub ids and field names from
/// `tools/i2mspec_dump.py --message 0x1D01 --text` (param 22); the `gga`/`rmc`/`pascd` aliases are
/// the sentence names in that dump's notes for subs 17, 18 and 20. No alias exists for 19, 21, 22,
/// 23: the dump names no sentence for them.
fn location_cap_id(name: &str) -> Option<u16> {
    use crate::message::location_info as sub;
    Some(match name.trim().to_ascii_lowercase().as_str() {
        "globalpositioningsystemfixdata" | "gga" | "gpgga" => sub::GLOBAL_POSITIONING_SYSTEM_FIX_DATA,
        "recommendedminimumspecificgpstransitdata" | "rmc" | "gprmc" => {
            sub::RECOMMENDED_MINIMUM_SPECIFIC_GPS_TRANSIT_DATA
        }
        "gpssatellitesinview" => sub::GPS_SATELLITES_IN_VIEW,
        "vehiclespeeddata" | "pascd" => sub::VEHICLE_SPEED_DATA,
        "vehiclegyrodata" => sub::VEHICLE_GYRO_DATA,
        "vehicleaccelerometerdata" => sub::VEHICLE_ACCELEROMETER_DATA,
        "vehicleheadingdata" => sub::VEHICLE_HEADING_DATA,
        _ => return None,
    })
}

impl Iap2Config {
    /// Resolve the pushed `iapConfig:` into the wire-ready [`VehicleIdentity`].
    ///
    /// Falls back to [`VehicleIdentity::baseline`] whenever the config says nothing usable, so an
    /// absent, empty or wholly-unrecognised block can never change the Identify bytes. Unknown names
    /// are logged and skipped rather than failing the parse — a typo in one connector must not cost
    /// the owner a handshake (`0x1D03` is unrecoverable within a session).
    ///
    /// EVERY list is DEDUPED here, and that is a correctness requirement rather than tidiness.
    /// Apple's own cardinalities (C-0, from the compiled spec archive) are mixed: sub 2 `EngineType`
    /// and sub 11 `SupportedChargingConnectors` are `[0+]`, but the per-connector power subs (12-20)
    /// and every param-21 capability flag are `[optional]` — i.e. **zero or one**. Two
    /// `chargingConnectors` rows of the same type (an ordinary copy-paste, and one this module's own
    /// forgiving name matching actively manufactures by folding `ccs2`/`CCS2`/`CCS-2` together) would
    /// otherwise emit sub 13 TWICE with contradictory values: a malformed component on the one
    /// message whose rejection cannot be recovered from. `message.rs`'s `union()` applies the same
    /// rule to params 6/7 for the same reason.
    ///
    /// Deduping also BOUNDS the emission by construction, which is the only real defence the box has:
    /// engines cap at 4, connectors at 9, capabilities at 18, so no pushed list can drive param 20
    /// past the ~4 KB wired `MaxRcvPacketLength` or the 64 KB u16 group-length ceiling (whose
    /// overflow guards are `debug_assert!`s, compiled OUT of the box's release build).
    /// The pushed `theme_asset`. A refused block is none, with one log line.
    pub fn theme_asset(&self) -> Option<ThemeAsset> {
        match self.theme_asset.as_ref().map(ThemeAsset::parse) {
            None => None,
            Some(Ok(a)) => a,
            Some(Err(why)) => {
                eprintln!("[iap2-config] *** theme_asset REFUSED ({why}) — no theme asset ***");
                None
            }
        }
    }

    /// The pushed `carplay_start_session` lever. A refused block is all off, with one log line.
    pub fn start_session_lever(&self) -> StartSessionLever {
        match self.carplay_start_session.as_ref().map(StartSessionLever::parse) {
            None => StartSessionLever::default(),
            Some(Ok(l)) => l,
            Some(Err(why)) => {
                eprintln!("[iap2-config] *** carplay_start_session REFUSED ({why}) — the lever stays off ***");
                StartSessionLever::default()
            }
        }
    }

    pub fn vehicle_identity(&self) -> VehicleIdentity {
        let mut id = VehicleIdentity::baseline();
        if let Some(vi) = self.iap_config.vehicle_info.as_ref() {
            // Only REPLACE the baseline engine list if at least one name resolved; a block listing
            // only typos must not emit an Identify with zero EngineType subs.
            let mut engines: Vec<u8> = Vec::new();
            for n in &vi.engine_types {
                match engine_type_id(n) {
                    Some(v) if engines.contains(&v) => {
                        eprintln!("[iap2-config] duplicate engineType {n:?} — dropped")
                    }
                    Some(v) => engines.push(v),
                    None => eprintln!("[iap2-config] unknown engineType {n:?} — skipped"),
                }
            }
            if !engines.is_empty() {
                id.engine_types = engines;
            } else if !vi.engine_types.is_empty() {
                eprintln!("[iap2-config] no engineTypes resolved — keeping the gasoline baseline");
            }
            for c in &vi.charging_connectors {
                match connector_enum(&c.connector_type) {
                    // First row wins. Apple's power sub for a type is single-valued, so a second row
                    // for the same connector cannot be represented at all — dropping it is the only
                    // well-formed option, and the owner needs to be told which rating survived.
                    Some(enum_v) if id.connectors.iter().any(|(e, _)| *e == enum_v) => eprintln!(
                        "[iap2-config] duplicate chargingConnector {:?} — dropped (first row wins; \
                         Apple's PowerForConnectorType* subs are single-valued)",
                        c.connector_type
                    ),
                    Some(enum_v) => id.connectors.push((enum_v, c.power_watts)),
                    None => eprintln!(
                        "[iap2-config] unknown chargingConnector type {:?} — skipped",
                        c.connector_type
                    ),
                }
            }
            // Ascending by connector enum, which is also ascending by power sub id (the two run in
            // lockstep — `power_sub_matches_the_current_arithmetic` pins that). Config order must not
            // decide wire order: a Tesla owner listing `nacs_dc` before `ccs2` would otherwise emit
            // sub 19 before sub 13. Apple's spec archive does not state an ordering REQUIREMENT and
            // R14G17 carries no iAP2 Identify encoder to cite, so this is grounded in the project's
            // own standing decision, not in a claim about Apple: see `message.rs`'s param-16 comment
            // ("Wire order matters here ... untested whether iOS's parser is truly order-independent,
            // so this doesn't take the risk").
            id.connectors.sort_by_key(|(e, _)| *e);
            id.color_hex = vi
                .vehicle_color_hex_code
                .as_ref()
                .and_then(|s| sanitize_color_hex(s));
        }
        if let Some(vs) = self.iap_config.vehicle_status.as_ref() {
            let mut caps: Vec<u16> = Vec::new();
            for n in &vs.capabilities {
                match status_cap_id(n) {
                    Some(v) if caps.contains(&v) => {
                        eprintln!("[iap2-config] duplicate vehicleStatus capability {n:?} — dropped")
                    }
                    Some(v) => caps.push(v),
                    None => {
                        eprintln!("[iap2-config] unknown vehicleStatus capability {n:?} — skipped")
                    }
                }
            }
            // Apple's own rule (spec notes, C-0): the unified RangeWarning is mutually exclusive with
            // the per-engine RangeWarning* flags — "Do not include if vehicle reports unified range
            // warning for all EngineTypes." That is imperative, not advisory, so we REFUSE the
            // combination rather than relaying it. docs/carplay/04_CAPABILITIES_AND_CONFIG.md directive 2 gives the app the choice among
            // VALID options; it does not make the box a conduit for output Apple's table forbids (the
            // same reason the pushed metadata path refuses `rx-only`). Keeping the unified flag is the
            // conservative half: it is the one Apple says covers every engine type.
            use crate::message::vehicle_status as sub;
            const PER_ENGINE: [u16; 4] = [
                sub::RANGE_WARNING_GASOLINE,
                sub::RANGE_WARNING_DIESEL,
                sub::RANGE_WARNING_ELECTRIC,
                sub::RANGE_WARNING_CNG,
            ];
            if caps.contains(&sub::RANGE_WARNING) && caps.iter().any(|c| PER_ENGINE.contains(c)) {
                eprintln!(
                    "[iap2-config] vehicleStatus declares BOTH rangeWarning and a per-engine \
                     rangeWarning*; Apple's spec forbids that combination — dropping the per-engine \
                     flags and keeping the unified rangeWarning"
                );
                caps.retain(|c| !PER_ENGINE.contains(c));
            }
            // A per-engine range/warning flag for an engine type the vehicle does not declare
            // contradicts Apple's note ("Include for vehicles that support <X> EngineType"). Warn
            // only — the owner may be mid-edit, and this is not malformed, just inconsistent.
            for (flag, engine, label) in [
                (sub::RANGE_ELECTRIC, crate::spec::ident::vehicle_info::ENGINE_TYPE_ELECTRIC, "electric"),
                (sub::RANGE_DIESEL, crate::spec::ident::vehicle_info::ENGINE_TYPE_DIESEL, "diesel"),
                (sub::RANGE_CNG, crate::spec::ident::vehicle_info::ENGINE_TYPE_CNG, "cng"),
            ] {
                if caps.contains(&flag) && !id.engine_types.contains(&engine) {
                    eprintln!(
                        "[iap2-config] vehicleStatus declares a {label} range flag but engineTypes \
                         does not include {label} — emitting as configured"
                    );
                }
            }
            // Ascending by sub id, for the SAME reason connectors are sorted above: config order
            // must not decide wire order. The app's capability list is a UI grouping (range flags
            // together, then temperatures, ...), which maps to sub ids 3, 9, 10, 11, 12, 6, 13 ...
            // — emitting in that order would put sub 6 after sub 12. Framing is box-owned; only the
            // VALUES are the app's to choose.
            caps.sort_unstable();
            // PRESENCE of the block arms param 21, even with an empty capability list: an empty
            // component is a meaningful (if minimal) declaration, and silently dropping it would
            // hide a config mistake.
            id.status_caps = Some(caps);
        }
        if let Some(loc) = self.iap_config.location.as_ref() {
            let mut caps: Vec<u16> = Vec::new();
            for n in &loc.sentences {
                match location_cap_id(n) {
                    Some(v) if caps.contains(&v) => {
                        eprintln!("[iap2-config] duplicate location sentence {n:?} — dropped")
                    }
                    Some(v) => caps.push(v),
                    None => eprintln!("[iap2-config] unknown location sentence {n:?} — refused"),
                }
            }
            caps.sort_unstable();
            if caps.is_empty() {
                eprintln!("[iap2-config] iapConfig.location resolved no sentence — param 22 not declared");
            } else {
                id.location_caps = Some(caps);
            }
        }
        if let Some(rg) = self.iap_config.route_guidance_display.as_ref() {
            id.route_guidance_limits = rg.limits();
        }
        id
    }

    /// Read + parse the pushed config. Returns the default on ANY failure (absent file, oversize,
    /// unreadable, malformed YAML) — a bad document must never be worse than no document, since the
    /// compiled `proven` floor behind it is the device-accepted baseline.
    pub fn load() -> Self {
        Self::load_from(CFG_FILE)
    }

    /// Parse bytes already in hand. Preferred by any caller that has just read the document itself
    /// (carplayd reads it per control connection and reports a CRC over exactly those bytes) — a
    /// second read could see a different generation than the one that CRC describes.
    pub fn from_slice(bytes: &[u8]) -> Self {
        if bytes.is_empty() {
            return Self::default(); // empty == absent, not a parse error
        }
        match serde_yaml::from_slice::<Self>(bytes) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("[iap2-config] pushed config parse failed ({e}) — using defaults");
                Self::default()
            }
        }
    }

    /// [`Self::load`] against an explicit path (the test/bench seam).
    pub fn load_from(path: &str) -> Self {
        match std::fs::metadata(path) {
            Ok(m) if m.len() > MAX_CFG_BYTES => {
                eprintln!("[iap2-config] {path} is {} B (> {MAX_CFG_BYTES}) — ignoring", m.len());
                return Self::default();
            }
            Ok(_) => {}
            Err(_) => return Self::default(), // absent = the normal idle case, not an error
        }
        let bytes = match std::fs::read(path) {
            Ok(b) => b,
            Err(e) => {
                eprintln!("[iap2-config] {path} unreadable ({e}) — using defaults");
                return Self::default();
            }
        };
        match serde_yaml::from_slice::<Self>(&bytes) {
            Ok(c) => c,
            Err(e) => {
                // Say the CONSEQUENCE, not just the failure (docs/carplay/04_CAPABILITIES_AND_CONFIG.md #26). This parser is
                // independent of the receiver's — the receiver can accept a document this one
                // rejects — so "using defaults" here means the pushed METADATA TIER is dropped and
                // the compiled floor declares instead. That is a wire-visible change to the
                // Identify, and it previously read like routine housekeeping.
                eprintln!(
                    "[iap2-config] *** {path} REJECTED ({e}) — the pushed metadata tier and skip \
                     list are DISCARDED; the compiled floor will declare instead ***"
                );
                Self::default()
            }
        }
    }

    /// Arm the process-wide metadata policy from this config, if it names a tier.
    ///
    /// Returns whether the policy was armed by this call. Safe (and expected) to call more than
    /// once — [`crate::features::arm_pushed_policy`] is first-arm-wins, so a later call cannot
    /// change a declaration out from under a live link.
    pub fn arm_metadata_policy(&self) -> bool {
        match self.metadata.tier.as_deref() {
            Some(t) if !t.trim().is_empty() => crate::features::arm_pushed_policy_with_add(
                t,
                &self.metadata.skip,
                &self.metadata.add,
            ),
            _ => {
                if !self.metadata.add.is_empty() {
                    eprintln!(
                        "[iap2-config] metadata.add {:?} REFUSED — no metadata.tier in the pushed config",
                        self.metadata.add
                    );
                }
                false
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The shared-fixture guard: this is the exact `metadata:` shape the macOS app emits, asserted
    /// here so the iAP2 reader and the app's emitter can never drift apart silently.
    const APP_EMITTED: &str = "name: CarLink Widescreen\nmetadata:\n  tier: extended\n  skip: [call_history]\naccessoryConfig:\n  enablesHEVC: true\n";

    #[test]
    fn parses_the_app_emitted_metadata_section() {
        let c: Iap2Config = serde_yaml::from_slice(APP_EMITTED.as_bytes()).unwrap();
        assert_eq!(c.metadata.tier.as_deref(), Some("extended"));
        assert_eq!(c.metadata.skip, vec!["call_history".to_string()]);
    }

    /// The multi-name rendering the app produces for two or more skips (`", "` join inside a flow
    /// sequence). Pinned separately because the single-name fixture above cannot catch a change to
    /// the separator — and this is the app/box drift guard.
    #[test]
    fn parses_the_app_emitted_multi_name_skip() {
        let c: Iap2Config =
            serde_yaml::from_slice(b"metadata:\n  tier: all\n  skip: [call_history, power]\n").unwrap();
        assert_eq!(c.metadata.tier.as_deref(), Some("all"));
        assert_eq!(c.metadata.skip, vec!["call_history".to_string(), "power".to_string()]);
    }

    #[test]
    fn unrelated_keys_and_absent_section_are_harmless() {
        // A full VehicleConfig with no metadata section: serde ignores the receiver-facing keys.
        let y = "name: X\ndisplayPanelsConfig:\n  mainDisplayPanel:\n    pixelDimensions: {width: 1920, height: 720}\n";
        let c: Iap2Config = serde_yaml::from_slice(y.as_bytes()).unwrap();
        assert!(c.metadata.tier.is_none());
        assert!(c.metadata.skip.is_empty());
        assert!(!c.arm_metadata_policy()); // nothing to arm
    }

    #[test]
    fn theme_asset_is_absent_unless_pushed_and_refused_whole_when_malformed() {
        let parse = |y: &str| serde_yaml::from_slice::<Iap2Config>(y.as_bytes()).unwrap();
        assert_eq!(parse(APP_EMITTED).theme_asset(), None, "the default document carries none");
        assert_eq!(parse("theme_asset:\n").theme_asset(), None);
        let a = parse("theme_asset:\n  identifier: \"44C9FA31EC\"\n  version: 985\n  sdk_version: \"19.0\"\n")
            .theme_asset()
            .expect("accepted");
        assert_eq!(
            a,
            ThemeAsset { identifier: "44C9FA31EC".into(), version: 985, sdk_version: Some("19.0".into()) }
        );
        // The 0x4301 body: Port, CarPlaySDKVersion (6), AssetInformation (7) {0 utf8, 1 int32}; no param 8.
        let body = a.start_session(7000).build();
        let mut exp = vec![0x00, 0x08, 0x00, 0x02, 0x00, 0x00, 0x1B, 0x58];
        exp.extend_from_slice(&[0x00, 0x09, 0x00, 0x06]);
        exp.extend_from_slice(b"19.0\0");
        let mut g = vec![0x00, 0x0F, 0x00, 0x00];
        g.extend_from_slice(b"44C9FA31EC\0");
        g.extend_from_slice(&[0x00, 0x08, 0x00, 0x01, 0x00, 0x00, 0x03, 0xD9]);
        exp.extend_from_slice(&[0x00, (4 + g.len()) as u8, 0x00, 0x07]);
        exp.extend_from_slice(&g);
        assert_eq!(body, exp);
        // Without an SDK version param 6 is absent.
        let b = parse("theme_asset: {identifier: A1, version: 1}\n").theme_asset().unwrap();
        assert!(b.sdk_version.is_none());
        assert_eq!(&b.start_session(1).build()[8..12], &[0x00, 0x13, 0x00, 0x07]);
        for bad in [
            "theme_asset: 1\n",
            "theme_asset: {identifier: A1}\n",
            "theme_asset: {version: 1}\n",
            "theme_asset: {identifier: \"\", version: 1}\n",
            "theme_asset: {identifier: \"a b\", version: 1}\n",
            "theme_asset: {identifier: A1, version: 2147483648}\n",
            "theme_asset: {identifier: A1, version: x}\n",
            "theme_asset: {identifier: A1, version: 1, other: 2}\n",
            "theme_asset: {identifier: A1, version: 1, sdk_version: 19}\n",
        ] {
            assert_eq!(parse(bad).theme_asset(), None, "{bad}");
        }
        // A refused theme asset leaves the rest of the document in force.
        let c = parse("metadata:\n  tier: all\ntheme_asset: 1\n");
        assert_eq!(c.metadata.tier.as_deref(), Some("all"));
    }

    /// The macOS app's full Ultra probe blocks (the receiver crate's fixture): the theme asset is
    /// read from it and nothing else in the document disturbs this parser.
    #[test]
    fn the_apps_theme_asset_block_is_read() {
        const FULL: &str = include_str!("../../receiver/tests/fixtures_vdp/pushed_ultra_full.yaml");
        let c: Iap2Config = serde_yaml::from_slice(FULL.as_bytes()).unwrap();
        assert_eq!(
            c.theme_asset(),
            Some(ThemeAsset { identifier: "44C9FA31EC".into(), version: 985, sdk_version: Some("19.0".into()) })
        );
        assert!(c.metadata.tier.is_none());
        assert!(c.vehicle_identity().is_baseline());
    }

    /// The macOS app's `carplay_start_session` block with every option set (written and compared
    /// by the app's tests, `HostDiagnosticsTests.swift`).
    #[test]
    fn the_apps_start_session_block_is_read() {
        const BLOCK: &str = include_str!("../../receiver/tests/fixtures_vdp/pushed_start_session.yaml");
        let c: Iap2Config = serde_yaml::from_slice(BLOCK.as_bytes()).unwrap();
        assert_eq!(
            c.start_session_lever(),
            StartSessionLever {
                wired: true,
                wireless: true,
                source_version: Some("950.7.1".into()),
                sdk_version: Some("19.0".into()),
                mutual_auth: true,
                theme_assets: true,
                security_type: Some(2),
            }
        );
        // The app's Ultra probe document (no lever block) leaves it off.
        const FULL: &str = include_str!("../../receiver/tests/fixtures_vdp/pushed_ultra_full.yaml");
        let full: Iap2Config = serde_yaml::from_slice(FULL.as_bytes()).unwrap();
        assert_eq!(full.start_session_lever(), StartSessionLever::default());
    }

    #[test]
    fn missing_file_and_garbage_yield_defaults() {
        let c = Iap2Config::load_from("/nonexistent/carplay_cfg.yaml");
        assert!(c.metadata.tier.is_none());

        let dir = std::env::temp_dir().join("iap2cfg_garbage_test");
        let _ = std::fs::create_dir_all(&dir);
        let p = dir.join("bad.yaml");
        std::fs::write(&p, b"\t\tthis: is: not: yaml: [[[").unwrap();
        let c = Iap2Config::load_from(p.to_str().unwrap());
        assert!(c.metadata.tier.is_none());
        let _ = std::fs::remove_file(&p);
    }

    // ---- C6: vehicle identity (iapConfig) ----

    /// The shape the app emits for a plug-in hybrid. Doubles as the app/box drift guard for the
    /// `iapConfig` subtree, the same role `APP_EMITTED` plays for `metadata:`.
    ///
    /// NOTE the `vehicleStatus:` half is DELIBERATELY ahead of the app: since C-2 the macOS app
    /// gates that block behind a compile-time `vehicleStatusUnlocked = false` (it must not ship
    /// before C-4 declares 0xA100/0xA101/0xA102), so the app cannot currently emit it. This fixture
    /// pins the shape in advance on purpose — do not "reconcile" the difference by deleting it. The
    /// `vehicleInfo:` half is byte-faithful to today's emitter.
    const APP_EMITTED_IAPCONFIG: &str = "\
name: CarLink Widescreen
iapConfig:
  vehicleInfo:
    engineTypes: [gasoline, electric]
    chargingConnectors:
      - type: ccs2
        powerWatts: 150000
      - type: nacs_dc
  vehicleStatus:
    capabilities: [range, rangeElectric, electricChargeInfo]
";

    #[test]
    fn parses_the_app_emitted_iap_config() {
        use crate::message::vehicle_status as vs;
        use crate::spec::ident::vehicle_info as sub;
        let c: Iap2Config = serde_yaml::from_slice(APP_EMITTED_IAPCONFIG.as_bytes()).unwrap();
        let id = c.vehicle_identity();
        assert_eq!(
            id.engine_types,
            vec![sub::ENGINE_TYPE_GASOLINE, sub::ENGINE_TYPE_ELECTRIC]
        );
        assert_eq!(
            id.connectors,
            vec![
                (sub::SUPPORTED_CHARGING_CONNECTORS_CCS2, Some(150_000)),
                (sub::SUPPORTED_CHARGING_CONNECTORS_NACS_DC_, None),
            ]
        );
        assert_eq!(
            id.status_caps,
            Some(vec![vs::RANGE, vs::RANGE_ELECTRIC, vs::ELECTRIC_CHARGE_INFO])
        );
        assert!(!id.is_baseline());
    }

    /// A document with no `iapConfig:` must resolve to the exact pre-C6 emission. This is what makes
    /// the whole workstream absent-off, and it is the config-level rollback path (docs/carplay/04_CAPABILITIES_AND_CONFIG.md): push a
    /// YAML without the block and the next Identify is byte-baseline, with no rebuild.
    #[test]
    fn absent_iap_config_is_the_baseline() {
        let c: Iap2Config = serde_yaml::from_slice(b"name: X\n").unwrap();
        assert!(c.vehicle_identity().is_baseline());
        assert!(Iap2Config::default().vehicle_identity().is_baseline());
    }

    /// A typo must cost the owner a skipped field, never a handshake: `0x1D03` is unrecoverable
    /// within a session, so an unresolvable engine list falls back to the gasoline baseline rather
    /// than emitting an Identify with zero EngineType subs.
    #[test]
    fn unknown_names_are_skipped_not_fatal() {
        use crate::spec::ident::vehicle_info as sub;
        let y = "iapConfig:\n  vehicleInfo:\n    engineTypes: [plutonium]\n    chargingConnectors:\n      - type: banana\n        powerWatts: 5\n";
        let c: Iap2Config = serde_yaml::from_slice(y.as_bytes()).unwrap();
        let id = c.vehicle_identity();
        assert_eq!(id.engine_types, vec![sub::ENGINE_TYPE_GASOLINE], "baseline kept");
        assert!(id.connectors.is_empty(), "unknown connector dropped");
        // One good + one bad keeps the good one only.
        let y2 = "iapConfig:\n  vehicleInfo:\n    engineTypes: [plutonium, electric]\n";
        let c2: Iap2Config = serde_yaml::from_slice(y2.as_bytes()).unwrap();
        assert_eq!(
            c2.vehicle_identity().engine_types,
            vec![sub::ENGINE_TYPE_ELECTRIC]
        );
    }

    /// PRESENCE of `vehicleStatus:` arms param 21 even with no capabilities — an empty component is
    /// a real (if minimal) declaration, and silently dropping it would hide a config mistake.
    #[test]
    fn vehicle_status_presence_arms_param21_even_when_empty() {
        let c: Iap2Config =
            serde_yaml::from_slice(b"iapConfig:\n  vehicleStatus:\n    capabilities: []\n").unwrap();
        assert_eq!(c.vehicle_identity().status_caps, Some(Vec::new()));
        // ...while its ABSENCE leaves param 21 off, which is the session-critical default.
        let c2: Iap2Config = serde_yaml::from_slice(b"iapConfig:\n  vehicleInfo:\n    engineTypes: [diesel]\n").unwrap();
        assert_eq!(c2.vehicle_identity().status_caps, None);
    }

    /// Names are matched case-insensitively and tolerate the separators a human might type.
    #[test]
    fn name_matching_is_forgiving() {
        use crate::spec::ident::vehicle_info as sub;
        let y = "iapConfig:\n  vehicleInfo:\n    engineTypes: [ Electric ]\n    chargingConnectors:\n      - type: \"NACS-DC\"\n";
        let c: Iap2Config = serde_yaml::from_slice(y.as_bytes()).unwrap();
        let id = c.vehicle_identity();
        assert_eq!(id.engine_types, vec![sub::ENGINE_TYPE_ELECTRIC]);
        assert_eq!(id.connectors, vec![(sub::SUPPORTED_CHARGING_CONNECTORS_NACS_DC_, None)]);
    }

    /// THE cardinality guard. Apple marks each `PowerForConnectorType*` sub `[optional]` = zero-or-one,
    /// so two rows of the same connector would emit sub 13 twice with contradictory values — malformed,
    /// on the one message whose rejection is unrecoverable. This module's own forgiving name matching
    /// manufactures the case from an ordinary copy-paste (`ccs2` / `CCS2` / `CCS-2` all fold together).
    #[test]
    fn duplicate_connectors_are_deduped_first_row_wins() {
        use crate::spec::ident::vehicle_info as sub;
        // Plain repetition of the SAME spelling: this must be caught by dedup, not by anything else.
        let y = "iapConfig:\n  vehicleInfo:\n    chargingConnectors:\n      - type: ccs2\n        powerWatts: 150000\n      - type: ccs2\n        powerWatts: 50000\n";
        let c: Iap2Config = serde_yaml::from_slice(y.as_bytes()).unwrap();
        assert_eq!(
            c.vehicle_identity().connectors,
            vec![(sub::SUPPORTED_CHARGING_CONNECTORS_CCS2, Some(150_000))],
            "the second row for the same connector must be dropped, first rating kept"
        );

        // And via DIFFERENT spellings, which is the copy-paste case the forgiving matcher creates.
        // An earlier revision passed this test for the wrong reason: `CCS-2` normalized to `ccs_2`,
        // matched no arm, and was dropped as UNKNOWN rather than deduped. Mutation testing caught it.
        //
        // The separator spelling is FIRST on purpose. With it second, "collapsed by dedup" and
        // "discarded as unknown" both yield `[(CCS2, Some(150_000))]`, so the assertion could not
        // tell them apart and the test still passed under a reverted normalizer (R4 mutation D3b).
        // Leading with `CCS-2` makes the two outcomes differ in the surviving power rating:
        // 150 kW if it resolved and won as the first row, 50 kW if it was silently dropped.
        let y2 = "iapConfig:\n  vehicleInfo:\n    chargingConnectors:\n      - type: \"CCS-2\"\n        powerWatts: 150000\n      - type: ccs2\n        powerWatts: 50000\n      - type: \"ccs 2\"\n";
        let c2: Iap2Config = serde_yaml::from_slice(y2.as_bytes()).unwrap();
        assert_eq!(
            c2.vehicle_identity().connectors,
            vec![(sub::SUPPORTED_CHARGING_CONNECTORS_CCS2, Some(150_000))],
            "every spelling of one connector must collapse to a single enum"
        );
    }

    /// Every separator spelling of every connector name resolves — the regression guard for the
    /// `CCS-2` -> `ccs_2` bug above, checked across the whole vocabulary rather than one example.
    #[test]
    fn connector_spellings_all_resolve() {
        use crate::spec::ident::vehicle_info as sub;
        for (spellings, want) in [
            (vec!["ccs1", "CCS-1", "ccs 1", "CCS_1"], sub::SUPPORTED_CHARGING_CONNECTORS_CCS1),
            (vec!["ccs2", "CCS-2", "ccs 2"], sub::SUPPORTED_CHARGING_CONNECTORS_CCS2),
            (vec!["j1772", "J-1772"], sub::SUPPORTED_CHARGING_CONNECTORS_J1772),
            (vec!["chademo", "CHAdeMO"], sub::SUPPORTED_CHARGING_CONNECTORS_CH_ADE_MO),
            (vec!["mennekes", "Mennekes"], sub::SUPPORTED_CHARGING_CONNECTORS_MENNEKES),
            (vec!["gbt_dc", "GBT-DC", "gbt dc"], sub::SUPPORTED_CHARGING_CONNECTORS_GB_T_DC_),
            (vec!["gbt_ac", "GBT-AC"], sub::SUPPORTED_CHARGING_CONNECTORS_GB_T_AC_),
            (vec!["nacs_dc", "NACS-DC"], sub::SUPPORTED_CHARGING_CONNECTORS_NACS_DC_),
            (vec!["nacs_ac", "NACS-AC"], sub::SUPPORTED_CHARGING_CONNECTORS_NACS_AC_),
        ] {
            for s in spellings {
                assert_eq!(connector_enum(s), Some(want), "spelling {s:?} failed to resolve");
            }
        }
        assert_eq!(connector_enum("banana"), None);
    }

    /// Same cardinality rule for param 21's flags (all `[optional]`) and, for consistency, engines.
    #[test]
    fn duplicate_capabilities_and_engines_are_deduped() {
        use crate::message::vehicle_status as vs;
        use crate::spec::ident::vehicle_info as sub;
        let y = "iapConfig:\n  vehicleInfo:\n    engineTypes: [electric, electric, ev]\n  vehicleStatus:\n    capabilities: [range, range, rangeElectric]\n";
        let c: Iap2Config = serde_yaml::from_slice(y.as_bytes()).unwrap();
        let id = c.vehicle_identity();
        assert_eq!(id.engine_types, vec![sub::ENGINE_TYPE_ELECTRIC]);
        assert_eq!(id.status_caps, Some(vec![vs::RANGE, vs::RANGE_ELECTRIC]));
    }

    /// Config order must not decide wire order: a Tesla owner listing `nacs_dc` first would otherwise
    /// emit power sub 19 before sub 13. Sorting at resolve time keeps the group ascending.
    #[test]
    fn connectors_are_sorted_so_the_wire_order_is_ascending() {
        use crate::spec::ident::vehicle_info as sub;
        let y = "iapConfig:\n  vehicleInfo:\n    chargingConnectors:\n      - type: nacs_dc\n        powerWatts: 250000\n      - type: ccs2\n        powerWatts: 150000\n";
        let c: Iap2Config = serde_yaml::from_slice(y.as_bytes()).unwrap();
        let got = c.vehicle_identity().connectors;
        assert_eq!(
            got,
            vec![
                (sub::SUPPORTED_CHARGING_CONNECTORS_CCS2, Some(150_000)),
                (sub::SUPPORTED_CHARGING_CONNECTORS_NACS_DC_, Some(250_000)),
            ]
        );
        // ...and therefore the power subs ascend too.
        let subs: Vec<u16> = got
            .iter()
            .filter_map(|(e, w)| w.map(|_| power_sub_for_connector(*e).unwrap()))
            .collect();
        assert!(subs.windows(2).all(|w| w[0] < w[1]), "power subs must ascend: {subs:?}");
    }

    /// Sub 10 is free text landing in a NUL-terminated TLV, so it is validated to `#RRGGBB` and
    /// dropped otherwise. The NUL case is the one that actually corrupts the frame.
    #[test]
    fn color_hex_is_validated_and_normalized() {
        let id = |y: &str| {
            serde_yaml::from_slice::<Iap2Config>(y.as_bytes())
                .unwrap()
                .vehicle_identity()
                .color_hex
        };
        assert_eq!(
            id("iapConfig:\n  vehicleInfo:\n    vehicleColorHexCode: \"1a2b3c\"\n").as_deref(),
            Some("#1A2B3C"),
            "the leading # is optional on input and always emitted"
        );
        assert_eq!(
            id("iapConfig:\n  vehicleInfo:\n    vehicleColorHexCode: \"#1a2b3c\"\n").as_deref(),
            Some("#1A2B3C")
        );
        for bad in [
            "\"ab\\0cd\"",       // embedded NUL — would desync a NUL-terminated TLV
            "\"#12345\"",         // too short
            "\"#1234567\"",       // too long
            "\"#GGHHII\"",        // not hex
            "\"\"",               // empty
        ] {
            let y = format!("iapConfig:\n  vehicleInfo:\n    vehicleColorHexCode: {bad}\n");
            assert_eq!(id(&y), None, "expected {bad} to be dropped");
        }
    }

    /// Apple's note makes the unified RangeWarning mutually exclusive with the per-engine flags, and
    /// it is imperative ("Do not include if..."). We drop the per-engine half rather than relay a
    /// combination Apple's own table forbids — the same stance as refusing a pushed `rx-only` tier.
    #[test]
    fn conflicting_range_warnings_drop_the_per_engine_flags() {
        use crate::message::vehicle_status as vs;
        let y = "iapConfig:\n  vehicleStatus:\n    capabilities: [range, rangeWarning, rangeWarningElectric, rangeWarningDiesel]\n";
        let c: Iap2Config = serde_yaml::from_slice(y.as_bytes()).unwrap();
        assert_eq!(
            c.vehicle_identity().status_caps,
            Some(vec![vs::RANGE, vs::RANGE_WARNING]),
            "unified kept, per-engine dropped"
        );
        // Per-engine flags ALONE are legal and must survive untouched.
        let y2 = "iapConfig:\n  vehicleStatus:\n    capabilities: [rangeWarningElectric]\n";
        let c2: Iap2Config = serde_yaml::from_slice(y2.as_bytes()).unwrap();
        assert_eq!(c2.vehicle_identity().status_caps, Some(vec![vs::RANGE_WARNING_ELECTRIC]));
    }

    /// Dedup is what BOUNDS the emission: no pushed list can exceed Apple's own vocabulary, so
    /// param 20 cannot be driven past the wired ~4 KB MaxRcvPacketLength or the 64 KB u16 group
    /// ceiling (whose `debug_assert!` guards are compiled out of the box's release build).
    #[test]
    fn absurd_repetition_cannot_grow_the_emission() {
        let engines = vec!["electric"; 20_000].join(", ");
        let conns = "      - type: ccs2\n        powerWatts: 1\n".repeat(5_000);
        let y = format!(
            "iapConfig:\n  vehicleInfo:\n    engineTypes: [{engines}]\n    chargingConnectors:\n{conns}"
        );
        let c: Iap2Config = serde_yaml::from_slice(y.as_bytes()).unwrap();
        let id = c.vehicle_identity();
        assert_eq!(id.engine_types.len(), 1, "20k duplicate engines collapse to one");
        assert_eq!(id.connectors.len(), 1, "5k duplicate connectors collapse to one");
        // Hard ceilings, independent of the input: Apple's vocabulary is 4 engines, 9 connectors.
        assert!(id.engine_types.len() <= 4 && id.connectors.len() <= 9);
    }

    /// THE BYTE CEILING, asserted in CI rather than defended at runtime.
    ///
    /// Deliberately chosen over a release-mode length check inside the emitter: that would cost every
    /// Identify a check for a condition dedup + colour validation already make structurally
    /// impossible, and it would fail on the box mid-handshake instead of here. This fails the day
    /// someone adds an UNBOUNDED field to param 20/21 — which is the real residual risk, since the
    /// `Tlv` length guards are `debug_assert!`s and are compiled out of the box's release profile.
    ///
    /// The maximal LEGAL pushed config: every engine type, every connector at max power, a colour,
    /// and the full capability list. Measured 501 B wired vs a 279 B baseline — ~12% of the wired
    /// ~4 KB `MaxRcvPacketLength`. The 1 KB bound leaves headroom without being a rubber stamp.
    ///
    /// NOTE `name` is NOT bounded here and is not part of `iapConfig`. C-2's `accessoryName` makes it
    /// app-pushed and lands it in THREE TLV positions (param 0, param 20 sub 1, param 20 sub 6, plus
    /// param 21 sub 1 once armed) — bounding it at the iap2d call site is a C-2/C-3 prerequisite.
    #[test]
    fn a_maximal_legal_config_stays_far_inside_the_packet_budget() {
        use crate::message::{build_ident_info, build_ident_info_with, TransportComponent};
        let conns: String = ["ccs1", "ccs2", "j1772", "chademo", "mennekes", "gbt_dc", "gbt_ac", "nacs_dc", "nacs_ac"]
            .iter()
            .map(|t| format!("      - type: {t}\n        powerWatts: 4294967295\n"))
            .collect();
        let y = format!(
            "iapConfig:\n  vehicleInfo:\n    engineTypes: [gasoline, diesel, electric, cng]\n    \
             vehicleColorHexCode: \"#1A2B3C\"\n    chargingConnectors:\n{conns}  vehicleStatus:\n    \
             capabilities: [range, outsideTemperature, insideTemperature, rangeWarning, rangeGasoline, \
             rangeDiesel, rangeElectric, rangeCNG, wiperStatus, barometricPressure, alerts, \
             passengerSeatStatus, electricChargeInfo, maxRangeInfo]\n"
        );
        let transport = TransportComponent::Usb { cp_iface: 1 };
        let baseline = build_ident_info("CarLink", transport, true);
        let emit = |doc: &str| {
            let id = serde_yaml::from_slice::<Iap2Config>(doc.as_bytes())
                .unwrap()
                .vehicle_identity();
            build_ident_info_with("CarLink", transport, true, &id)
        };

        let maximal = emit(&y);
        assert!(
            maximal.len() < 1024,
            "a maximal legal pushed config must stay far inside the wired packet budget, got {} B \
             (baseline {} B)",
            maximal.len(),
            baseline.len()
        );
        assert!(maximal.len() > baseline.len(), "the maximal config must actually emit more");

        // THE MUTATION-KILLING HALF, and the reason this test earns its keep. The same maximal config
        // with a 60 KB colour: validation must DROP it, so the emission stays at the ceiling above.
        // If any future edit lets an unbounded string through — the exact residual risk, since the
        // `Tlv` length guards are `debug_assert!`s compiled out of the box's release build — this
        // assertion fires in CI instead of the box emitting a silently truncated 0x1D01 mid-handshake.
        let hostile = y.replace(
            "vehicleColorHexCode: \"#1A2B3C\"",
            &format!("vehicleColorHexCode: \"{}\"", "A".repeat(60_000)),
        );
        assert_eq!(
            emit(&hostile).len(),
            maximal.len() - 12, // the dropped colour sub: 4-byte TLV header + "#1A2B3C\0"
            "an oversized value must be dropped, not emitted — the packet budget is not negotiable"
        );
    }

    /// THE APP→BOX VOCABULARY GUARD. Every name the macOS app's Vehicle Identity panel can put in a
    /// pushed document must resolve to a wire id here.
    ///
    /// These three lists are mirrored from `SettingsWindow.swift` (`engineTypeNames`,
    /// `connectorNames`, `vehicleStatusCapNames`) and MUST be kept in step with it. The app can only
    /// emit names from those static arrays, so if every one resolves, no UI selection can produce a
    /// silently-dropped field. This is the drift class that has bitten this project repeatedly — three
    /// `hidConfig` keys the app emitted were discarded by the box for months before C-2 — and the
    /// capability list was the last app-side vocabulary with no guard on either side.
    #[test]
    fn every_name_the_app_can_emit_resolves_to_a_wire_id() {
        // SettingsWindow.swift: engineTypeNames
        for n in ["gasoline", "diesel", "electric", "cng"] {
            assert!(engine_type_id(n).is_some(), "app engine type {n:?} does not resolve");
        }
        // SettingsWindow.swift: connectorNames
        for n in [
            "ccs1", "ccs2", "j1772", "chademo", "mennekes", "gbt_dc", "gbt_ac", "nacs_dc", "nacs_ac",
        ] {
            assert!(connector_enum(n).is_some(), "app connector {n:?} does not resolve");
            assert!(
                power_sub_for_connector(connector_enum(n).unwrap()).is_some(),
                "app connector {n:?} has no power sub"
            );
        }
        // SettingsWindow.swift: vehicleStatusCapNames — all 18.
        let app_caps = [
            "range", "rangeGasoline", "rangeDiesel", "rangeElectric", "rangeCNG",
            "rangeWarning",
            "rangeWarningGasoline", "rangeWarningDiesel", "rangeWarningElectric", "rangeWarningCNG",
            "outsideTemperature", "insideTemperature", "wiperStatus", "barometricPressure",
            "alerts", "passengerSeatStatus", "electricChargeInfo", "maxRangeInfo",
        ];
        assert_eq!(app_caps.len(), 18, "the app's capability list changed size — re-mirror it");
        for n in app_caps {
            assert!(status_cap_id(n).is_some(), "app capability {n:?} does not resolve");
        }
        // ...and the ids are distinct, so no two app names collapse onto one flag.
        let mut ids: Vec<u16> = app_caps.iter().filter_map(|n| status_cap_id(n)).collect();
        ids.sort_unstable();
        let before = ids.len();
        ids.dedup();
        assert_eq!(before, ids.len(), "two app capability names map to the same sub id");
    }

    /// Param-21 capability flags must reach the wire in ASCENDING sub-id order, whatever order the
    /// app lists them in. The app's vocabulary is a UI grouping (all the range flags together, then
    /// temperatures, …) which maps to sub ids 3, 9, 10, 11, 12, 6, 13, … — so emitting in config
    /// order would put sub 6 after sub 12. Same rule, and same reason, as the connector sort: the app
    /// owns the VALUES, the box owns the FRAMING.
    #[test]
    fn status_capabilities_reach_the_wire_in_ascending_sub_order() {
        use crate::message::vehicle_status as vs;
        // Deliberately listed in the app's UI order, which is NOT ascending by sub id.
        let y = "iapConfig:\n  vehicleStatus:\n    capabilities: [range, rangeElectric, rangeWarning, outsideTemperature, maxRangeInfo, alerts]\n";
        let caps = serde_yaml::from_slice::<Iap2Config>(y.as_bytes())
            .unwrap()
            .vehicle_identity()
            .status_caps
            .expect("block present");
        assert_eq!(
            caps,
            vec![
                vs::RANGE,               // 3
                vs::OUTSIDE_TEMPERATURE, // 4
                vs::RANGE_WARNING,       // 6
                vs::RANGE_ELECTRIC,      // 11
                vs::ALERTS,              // 19
                vs::MAX_RANGE_INFO,      // 30
            ]
        );
        assert!(caps.windows(2).all(|w| w[0] < w[1]), "must be strictly ascending: {caps:?}");
    }

    /// Pins the coincidence that Apple's power subs (12-20) run in the same order as the connector
    /// enums (0-8). [`power_sub_for_connector`] is a table precisely so the day this stops holding is
    /// a visible test failure rather than power silently attributed to the wrong connector.
    #[test]
    fn power_sub_matches_the_current_arithmetic() {
        for enum_v in 0u8..=8 {
            assert_eq!(
                power_sub_for_connector(enum_v),
                Some(12 + enum_v as u16),
                "connector enum {enum_v}"
            );
        }
        assert_eq!(power_sub_for_connector(9), None, "unknown connector has no power sub");
    }

    /// An empty/whitespace tier must not reach `arm_pushed_policy` as a "word" at all.
    #[test]
    fn blank_tier_arms_nothing() {
        let c: Iap2Config = serde_yaml::from_slice(b"metadata:\n  tier: \"   \"\n").unwrap();
        assert!(!c.arm_metadata_policy());
    }

    /// `metadata.add` is parsed beside tier/skip; absent = empty.
    #[test]
    fn parses_metadata_add() {
        let c: Iap2Config = serde_yaml::from_slice(
            b"metadata:\n  tier: proven\n  skip: []\n  add: [location, vehicle_status, bogus]\n",
        )
        .unwrap();
        assert_eq!(c.metadata.add, vec!["location", "vehicle_status", "bogus"]);
        // Unknown names are refused at resolution.
        assert_eq!(
            crate::features::resolve_add(&c.metadata.add),
            vec!["location".to_string(), "vehicle_status".to_string()]
        );
        let none: Iap2Config = serde_yaml::from_slice(APP_EMITTED.as_bytes()).unwrap();
        assert!(none.metadata.add.is_empty());
        // `add` without a tier arms nothing.
        let no_tier: Iap2Config = serde_yaml::from_slice(b"metadata:\n  add: [location]\n").unwrap();
        assert!(!no_tier.arm_metadata_policy());
    }

    /// F-14: `iapConfig.routeGuidanceDisplay` -> param-30 subs 2-8, ascending; absent keys absent.
    #[test]
    fn route_guidance_display_limits_resolve_to_param30_subs() {
        let c: Iap2Config = serde_yaml::from_slice(
            b"iapConfig:\n  routeGuidanceDisplay:\n    maxLaneGuidanceStorageCapacity: 0\n    maxCurrentRoadNameLength: 40\n    maxGuidanceManeuverStorageCapacity: 12\n",
        )
        .unwrap();
        assert_eq!(c.vehicle_identity().route_guidance_limits, vec![(2, 40), (6, 12), (8, 0)]);
        let all: Iap2Config = serde_yaml::from_slice(
            b"iapConfig:\n  routeGuidanceDisplay:\n    maxCurrentRoadNameLength: 1\n    maxDestinationNameLength: 2\n    maxAfterManeuverRoadNameLength: 3\n    maxManeuverDescriptionLength: 4\n    maxGuidanceManeuverStorageCapacity: 5\n    maxLaneGuidanceDescriptionLength: 6\n    maxLaneGuidanceStorageCapacity: 7\n",
        )
        .unwrap();
        assert_eq!(
            all.vehicle_identity().route_guidance_limits,
            vec![(2, 1), (3, 2), (4, 3), (5, 4), (6, 5), (7, 6), (8, 7)]
        );
        assert!(Iap2Config::default().vehicle_identity().route_guidance_limits.is_empty());
        assert!(Iap2Config::default().vehicle_identity().is_baseline());
        // Out-of-range value: the document fails to parse (load() then yields the default).
        assert!(serde_yaml::from_slice::<Iap2Config>(
            b"iapConfig:\n  routeGuidanceDisplay:\n    maxCurrentRoadNameLength: 70000\n"
        )
        .is_err());
    }

    /// `iapConfig.location.sentences` -> param-22 sub ids (ascending, deduped); unknown refused;
    /// nothing resolved = no component; absent block = baseline.
    #[test]
    fn location_sentences_resolve_to_param22_subs() {
        use crate::message::location_info as sub;
        let c: Iap2Config = serde_yaml::from_slice(
            b"iapConfig:\n  location:\n    sentences: [rmc, GGA, gprmc, vehicleSpeedData, nope]\n",
        )
        .unwrap();
        let id = c.vehicle_identity();
        assert_eq!(
            id.location_caps,
            Some(vec![
                sub::GLOBAL_POSITIONING_SYSTEM_FIX_DATA,
                sub::RECOMMENDED_MINIMUM_SPECIFIC_GPS_TRANSIT_DATA,
                sub::VEHICLE_SPEED_DATA
            ])
        );
        assert!(id.has_component(crate::spec::ident::LOCATION_INFORMATION_COMPONENT));
        assert!(!id.has_component(crate::spec::ident::VEHICLE_STATUS_COMPONENT));
        let empty: Iap2Config =
            serde_yaml::from_slice(b"iapConfig:\n  location:\n    sentences: [nope]\n").unwrap();
        assert_eq!(empty.vehicle_identity().location_caps, None);
        assert!(empty.vehicle_identity().is_baseline());
        assert_eq!(Iap2Config::default().vehicle_identity().location_caps, None);
        for (name, want) in [
            ("globalPositioningSystemFixData", 17u16),
            ("recommendedMinimumSpecificGPSTransitData", 18),
            ("gpsSatellitesInView", 19),
            ("pascd", 20),
            ("vehicleGyroData", 21),
            ("vehicleAccelerometerData", 22),
            ("vehicleHeadingData", 23),
        ] {
            assert_eq!(location_cap_id(name), Some(want), "{name}");
        }
    }

    #[test]
    fn start_session_lever_is_off_unless_pushed_and_refused_whole_when_malformed() {
        let parse = |y: &str| Iap2Config::from_slice(y.as_bytes());
        let off = StartSessionLever::default();
        assert!(!off.wired && !off.wireless && !off.mutual_auth && !off.theme_assets);
        assert!(off.source_version.is_none() && off.sdk_version.is_none());
        assert_eq!(
            parse("carplay_start_session: {wired: true, theme_assets: true}\n").start_session_lever(),
            StartSessionLever { wired: true, theme_assets: true, ..Default::default() }
        );
        assert_eq!(parse(APP_EMITTED).start_session_lever(), off, "the default document carries none");
        assert_eq!(parse("carplay_start_session:\n").start_session_lever(), off);
        assert_eq!(parse("carplay_start_session: {}\n").start_session_lever(), off);

        assert_eq!(
            parse("carplay_start_session:\n  wired: true\n").start_session_lever(),
            StartSessionLever { wired: true, ..Default::default() }
        );
        assert_eq!(
            parse(
                "carplay_start_session:\n  wired: false\n  wireless: true\n  source_version: \"950.7.1\"\n  sdk_version: \"19.0\"\n  mutual_auth: true\n"
            )
            .start_session_lever(),
            StartSessionLever {
                wired: false,
                wireless: true,
                source_version: Some("950.7.1".into()),
                sdk_version: Some("19.0".into()),
                mutual_auth: true,
                theme_assets: false,
                security_type: None,
            }
        );
        assert_eq!(
            parse("carplay_start_session: {wireless: true, source_version: null}\n").start_session_lever(),
            StartSessionLever { wireless: true, ..Default::default() }
        );
        for bad in [
            "carplay_start_session: 1\n",
            "carplay_start_session: {wired: 1}\n",
            "carplay_start_session: {wired: \"true\"}\n",
            "carplay_start_session: {wired: true, other: 2}\n",
            "carplay_start_session: {wired: true, source_version: 950}\n",
            "carplay_start_session: {wired: true, source_version: \"\"}\n",
            "carplay_start_session: {wired: true, sdk_version: \"a b\"}\n",
            "carplay_start_session: {wireless: true, mutual_auth: yes please}\n",
            "carplay_start_session: {wireless: true, security_type: 256}\n",
            "carplay_start_session: {wireless: true, security_type: -1}\n",
            "carplay_start_session: {wireless: true, security_type: wpa2}\n",
        ] {
            assert_eq!(parse(bad).start_session_lever(), off, "{bad}");
        }
        // A refused lever leaves the rest of the document in force.
        let c = parse("metadata:\n  tier: all\ncarplay_start_session: 1\ntheme_asset: {identifier: A1, version: 1}\n");
        assert_eq!(c.metadata.tier.as_deref(), Some("all"));
        assert!(c.theme_asset().is_some());
    }
}

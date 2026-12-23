//! App-pushed additions to `/info` and to the SETUP `enabledFeatures` answer (plan item G5,
//! "infoExtensions"). The box authors none of this content: it checks type, size and key names and
//! merges what the app pushed.
//!
//! * `info_extensions: {<key>: <value>, …}` — each value is added to `/info` under `<key>`.
//!   `<key>` must be in [`ALLOWED_INFO_KEYS`] (keys the box does not author itself). Values are
//!   YAML mappings / lists / strings / booleans / integers / reals, converted one to one to a
//!   property list. The block is refused as a whole when anything in it fails a check.
//! * `setup_features: {if_proposed: [<token>, …]}` — the box-driven SETUP answer adds `<token>`
//!   to `enabledFeatures` only when the phone's request proposed it. (With app-driven SETUP the
//!   app authors the answer; this list is the box fallback.)
//!
//! Both are armed per control connection and cleared on every no-config path.

use std::sync::Mutex;

use plist::{Dictionary, Value};

/// `/info` keys an extension may add (none is a key the box authors itself).
/// * `vehicleStateProtocolInfo` — [APPLE] CarPlaySDK `AirPlayCopyServerInfo`. A mapping.
/// * `uiSyncInfo` — iOS 27 `AirPlaySender` string (the sender checks for the key); absent from
///   CarPlaySDK. A mapping (may be empty). Step D7.
/// * `displayPanels` — [APPLE] CarPlaySDK `AirPlayCopyServerInfo` key. A list of mappings. Step D6.
/// * `fileTransferInfo` — iOS 27 `AirPlaySender` string (`carEndpoint_validateInfoResponseKeyPresentForFeature`
///   checks the key for the negotiated `fileTransfer` feature) and `CarKit` string; absent from
///   CarPlaySDK. A mapping; its content is unknown (the app pushes an empty one).
/// * `showsInstrumentsIdentifier` — iOS 27 `CarKit` string (`CarKit.strings:1142`), read by
///   `-[CARDisplayInfo _showsInstrumentsFromCapabilitiesWithIdentifier:defaultValue:]`
///   (`CARDisplayInfo.h:30`): CarKit compares each screen's identifier against
///   `capabilities[showsInstrumentsIdentifier]` and, when equal, takes the "Found a cluster display
///   identifier … setting showsInstruments to YES" branch (`CarKit.strings:562`) instead of the
///   per-session "No cluster display identifier found in capabilities …" line (`:561`). A top-level
///   `/info` STRING (the cluster screen's identifier), unlike the mapping/list keys above (see
///   [`SCALAR_INFO_KEYS`]). Pushed by `ultraprobe.clusteridentifier info`; the exact `/info` field
///   carkitd copies into its global capabilities could not be pinned (no carkitd binary), so this
///   top-level placement and the per-panel `displayPanels[].showsInstrumentsIdentifier`
///   (`ultraprobe.clusteridentifier panel`) are two probe candidates tested one per session.
///
/// The box needs the added names because the allowlist is the box's only check on which
/// `/info` keys an app may add; their content is authored by the app.
pub const ALLOWED_INFO_KEYS: &[&str] =
    &["vehicleStateProtocolInfo", "uiSyncInfo", "displayPanels", "fileTransferInfo", "showsInstrumentsIdentifier"];
/// Feature-paired keys. Each is served in `/info` whenever the app pushed it; the app pushes it
/// only while the matching Ultra probe lever is on, so the levers are explicit probes. `/info` is
/// answered before the phase-1 SETUP (recorded 2026-12-09, iOS 27.3, wireless), so the phone's
/// proposal is not known when these keys are served; only the SETUP answer token (pushed
/// `setup_features.if_proposed`) is conditional on the proposal.
/// * `fileTransferInfo`: withheld until SETUP, the phone set `updateDataChannel = 1` and failed with
///   "Info response validation failed; entry for fileTransferInfo expected but not found".
/// * `uiSyncInfo`: recorded 2026-12-08 (iOS 27.3, wireless, build 18), `uiSyncInfo` served to a
///   phone whose SETUP did not propose `uiSync` (no theme set) was followed by two
///   `RTSP/1.0 400 Bad Request` answers on the event channel and TEARDOWN before any A/V.
///   Turning the `uiSync` lever on without a theme is that probe.
pub const FEATURE_PAIRED_INFO_KEYS: &[(&str, &str)] =
    &[("uiSyncInfo", "uiSync"), ("fileTransferInfo", "fileTransfer")];
/// The allowed keys whose value is a list of mappings.
pub const LIST_INFO_KEYS: &[&str] = &["displayPanels"];
/// The allowed keys whose value is a plain string; every allowed key that is neither here nor in
/// [`LIST_INFO_KEYS`] is a mapping. 1 to [`MAX_SCALAR_LEN`] characters.
pub const SCALAR_INFO_KEYS: &[&str] = &["showsInstrumentsIdentifier"];
/// Longest string value a [`SCALAR_INFO_KEYS`] key may carry.
pub const MAX_SCALAR_LEN: usize = 256;
/// Largest binary property list one pushed `info_extensions` block may serialize to.
pub const MAX_INFO_BYTES: usize = 64 * 1024;
/// Container nesting limit of a pushed value.
pub const MAX_DEPTH: usize = 16;
/// Values (scalars and containers) a pushed block may hold.
pub const MAX_NODES: usize = 8192;
/// Entries `setup_features.if_proposed` may hold.
pub const MAX_FEATURES: usize = 8;
pub const MAX_FEATURE_LEN: usize = 64;

fn convert(v: &serde_yaml::Value, depth: usize, nodes: &mut usize) -> Result<Value, String> {
    *nodes += 1;
    if *nodes > MAX_NODES {
        return Err(format!("more than {MAX_NODES} values"));
    }
    match v {
        serde_yaml::Value::Bool(b) => Ok(Value::Boolean(*b)),
        serde_yaml::Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                Ok(Value::Integer(i.into()))
            } else if let Some(u) = n.as_u64() {
                Ok(Value::Integer(u.into()))
            } else {
                match n.as_f64() {
                    Some(f) if f.is_finite() => Ok(Value::Real(f)),
                    _ => Err(format!("number {n} is not finite")),
                }
            }
        }
        serde_yaml::Value::String(s) => Ok(Value::String(s.clone())),
        serde_yaml::Value::Sequence(items) => {
            if depth >= MAX_DEPTH {
                return Err(format!("nested deeper than {MAX_DEPTH}"));
            }
            items.iter().map(|i| convert(i, depth + 1, nodes)).collect::<Result<Vec<_>, _>>().map(Value::Array)
        }
        serde_yaml::Value::Mapping(map) => {
            if depth >= MAX_DEPTH {
                return Err(format!("nested deeper than {MAX_DEPTH}"));
            }
            let mut d = Dictionary::new();
            for (k, val) in map {
                let key = k.as_str().ok_or_else(|| format!("non-string key {k:?}"))?;
                d.insert(key.to_string(), convert(val, depth + 1, nodes)?);
            }
            Ok(Value::Dictionary(d))
        }
        serde_yaml::Value::Null => Err("null value".to_string()),
        serde_yaml::Value::Tagged(_) => Err("tagged value".to_string()),
    }
}

/// Validate a pushed `info_extensions` block. `Ok` = the keys to add to `/info`, in the order
/// given. `Err` = why the whole block is refused. A null block is empty.
pub fn parse_info_extensions(v: &serde_yaml::Value) -> Result<Dictionary, String> {
    let mut out = Dictionary::new();
    if v.is_null() {
        return Ok(out);
    }
    let map = v.as_mapping().ok_or_else(|| "not a mapping".to_string())?;
    let mut nodes = 0usize;
    for (k, val) in map {
        let key = k.as_str().ok_or_else(|| format!("non-string key {k:?}"))?;
        if !ALLOWED_INFO_KEYS.contains(&key) {
            return Err(format!("key {key:?} is not an allowed /info extension"));
        }
        let value = convert(val, 1, &mut nodes).map_err(|why| format!("{key}: {why}"))?;
        if LIST_INFO_KEYS.contains(&key) {
            match &value {
                Value::Array(items) if items.iter().all(|i| matches!(i, Value::Dictionary(_))) => {}
                _ => return Err(format!("{key}: not a list of mappings")),
            }
        } else if SCALAR_INFO_KEYS.contains(&key) {
            match &value {
                Value::String(s) if (1..=MAX_SCALAR_LEN).contains(&s.chars().count()) => {}
                Value::String(_) => return Err(format!("{key}: not 1 to {MAX_SCALAR_LEN} characters")),
                _ => return Err(format!("{key}: not a string")),
            }
        } else if !matches!(value, Value::Dictionary(_)) {
            return Err(format!("{key}: not a mapping"));
        }
        out.insert(key.to_string(), value);
    }
    let mut buf = Vec::new();
    Value::Dictionary(out.clone())
        .to_writer_binary(&mut buf)
        .map_err(|e| format!("does not serialize ({e})"))?;
    if buf.len() > MAX_INFO_BYTES {
        return Err(format!("{} B serialized (limit {MAX_INFO_BYTES})", buf.len()));
    }
    Ok(out)
}

/// Validate a pushed `setup_features` block. `Ok` = the tokens answered when proposed.
pub fn parse_setup_features(v: &serde_yaml::Value) -> Result<Vec<String>, String> {
    if v.is_null() {
        return Ok(Vec::new());
    }
    let map = v.as_mapping().ok_or_else(|| "not a mapping".to_string())?;
    let mut out: Vec<String> = Vec::new();
    for (k, val) in map {
        match k.as_str() {
            Some("if_proposed") => {
                if val.is_null() {
                    continue;
                }
                let list = val.as_sequence().ok_or_else(|| "if_proposed is not a list".to_string())?;
                if list.len() > MAX_FEATURES {
                    return Err(format!("if_proposed lists {} tokens (limit {MAX_FEATURES})", list.len()));
                }
                for item in list {
                    let s = item.as_str().ok_or_else(|| format!("if_proposed entry is not a string ({item:?})"))?;
                    if s.is_empty() || s.len() > MAX_FEATURE_LEN || !s.bytes().all(|b| b.is_ascii_alphanumeric()) {
                        return Err(format!("if_proposed entry {s:?} is not a feature token"));
                    }
                    if out.iter().any(|t| t == s) {
                        return Err(format!("if_proposed lists {s:?} twice"));
                    }
                    out.push(s.to_string());
                }
            }
            Some(other) => return Err(format!("unknown key {other:?}")),
            None => return Err(format!("non-string key {k:?}")),
        }
    }
    Ok(out)
}

static INFO: Mutex<Option<Dictionary>> = Mutex::new(None);
static FEATURES: Mutex<Vec<String>> = Mutex::new(Vec::new());

/// Arm the `/info` additions for the connection about to be served (empty = none).
pub fn set_info_extensions(d: Dictionary) {
    *crate::plock(&INFO) = (!d.is_empty()).then_some(d);
}

/// The armed `/info` additions, as pushed (see [`FEATURE_PAIRED_INFO_KEYS`]).
pub fn info_extensions() -> Option<Dictionary> {
    let d = crate::plock(&INFO).clone()?;
    eprintln!("[info] extensions served: {:?}", d.keys().collect::<Vec<_>>());
    Some(d)
}

/// Arm the conditional SETUP tokens for the connection about to be served.
pub fn set_setup_features(tokens: Vec<String>) {
    *crate::plock(&FEATURES) = tokens;
}

/// Add each pushed token the request proposed to `feats`, once, in pushed order.
pub fn echo_proposed(feats: &mut Vec<Value>, proposed: &[String]) {
    echo_proposed_from(feats, proposed, &crate::plock(&FEATURES));
}

fn echo_proposed_from(feats: &mut Vec<Value>, proposed: &[String], pushed: &[String]) {
    for token in pushed {
        if proposed.iter().any(|p| p == token) && !feats.iter().any(|f| f.as_string() == Some(token)) {
            feats.push(Value::String(token.clone()));
        }
    }
}

/// Drop repeated tokens from an `enabledFeatures` list, keeping the first of each, in order.
pub fn dedupe_features(feats: &mut Vec<Value>) {
    let mut seen: Vec<Value> = Vec::with_capacity(feats.len());
    feats.retain(|v| {
        if seen.contains(v) {
            false
        } else {
            seen.push(v.clone());
            true
        }
    });
}

/// Merge `ext` into the `/info` dictionary being built. A key already present is left as the box
/// wrote it.
pub fn merge_into(d: &mut Dictionary, ext: &Dictionary) {
    for (k, v) in ext {
        if d.contains_key(k) {
            eprintln!("[info] extension key {k:?} is already in /info — not replaced");
        } else {
            d.insert(k.clone(), v.clone());
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    fn yaml(s: &str) -> serde_yaml::Value {
        serde_yaml::from_str(s).expect("yaml")
    }

    /// The document the macOS app emits for the Navigation accessory (`VDPInfo.yaml`, host tests
    /// compare the emitter against this same file).
    pub(crate) const NAVIGATION: &str = include_str!("../tests/fixtures_vdp/info_extensions_navigation.yaml");

    pub(crate) fn navigation() -> Dictionary {
        let doc = yaml(NAVIGATION);
        parse_info_extensions(&doc["info_extensions"]).expect("the app's block is accepted")
    }

    #[test]
    fn the_apps_block_converts_one_to_one() {
        let d = navigation();
        assert_eq!(d.keys().collect::<Vec<_>>(), ["vehicleStateProtocolInfo"]);
        let info = d["vehicleStateProtocolInfo"].as_dictionary().unwrap();
        assert_eq!(
            info.keys().map(String::as_str).collect::<Vec<_>>(),
            ["protocolVersion", "pluginCount", "pluginMapping", "pluginConfigs"]
        );
        assert_eq!(info["protocolVersion"].as_string(), Some("1.0"), "a quoted YAML scalar stays a string");
        assert_eq!(info["pluginCount"].as_signed_integer(), Some(1));
        let plugin = info["pluginConfigs"].as_array().unwrap()[0].as_dictionary().unwrap();
        assert_eq!(plugin["pluginID"].as_signed_integer(), Some(0));
        let accessory = plugin["accessories"].as_array().unwrap()[0].as_dictionary().unwrap();
        assert_eq!(accessory["type"].as_signed_integer(), Some(0x0E00_0002));
        assert_eq!(accessory["version"].as_string(), Some("1.0"));
        let services = accessory["services"].as_array().unwrap();
        assert_eq!(services.len(), 3);
        let mut iids = Vec::new();
        for s in services {
            for c in s.as_dictionary().unwrap()["characteristics"].as_array().unwrap() {
                let c = c.as_dictionary().unwrap();
                iids.push(c["iid"].as_signed_integer().unwrap());
                assert!(c["writable"].as_boolean().is_some() && c["mutable"].as_boolean() == Some(true));
            }
        }
        let expect: Vec<i64> = (258..=264).chain(266..=271).chain(273..=275).collect();
        assert_eq!(iids, expect);
        // u32 maximum survives as an integer.
        let leg = services[0].as_dictionary().unwrap()["characteristics"].as_array().unwrap()[1].as_dictionary().unwrap();
        assert_eq!(leg["maximumValue"].as_signed_integer(), Some(4_294_967_295));
    }

    /// The feature-paired keys are served as pushed, before any SETUP: `/info` precedes the
    /// phase-1 SETUP, so the proposal cannot gate them. (The only test touching the armed block.)
    #[test]
    fn pushed_feature_paired_keys_are_served_before_any_setup() {
        let d = parse_info_extensions(&yaml(
            "vehicleStateProtocolInfo: {a: 1}\nuiSyncInfo: {}\nfileTransferInfo: {}\ndisplayPanels:\n  - uid: \"p\"\n",
        ))
        .expect("accepted");
        set_info_extensions(d.clone());
        let served = info_extensions().expect("armed");
        assert_eq!(
            served.keys().collect::<Vec<_>>(),
            ["vehicleStateProtocolInfo", "uiSyncInfo", "fileTransferInfo", "displayPanels"]
        );
        assert_eq!(served, d, "served as pushed");
        set_info_extensions(Dictionary::new());
        assert_eq!(info_extensions(), None, "nothing pushed: nothing served");
        for (key, _) in FEATURE_PAIRED_INFO_KEYS {
            assert!(ALLOWED_INFO_KEYS.contains(key));
        }
    }

    #[test]
    fn malformed_blocks_are_refused_whole() {
        assert_eq!(parse_info_extensions(&yaml("~")), Ok(Dictionary::new()));
        assert_eq!(parse_info_extensions(&yaml("{}")), Ok(Dictionary::new()));
        for bad in [
            "true",
            "[vehicleStateProtocolInfo]",
            "features: {a: 1}",                         // a key the box authors
            "deviceID: {a: 1}",
            "someOtherInfo: {a: 1}",                    // not in the allowlist
            "vehicleStateProtocolInfo: 1",              // not a mapping
            "vehicleStateProtocolInfo: [1]",
            "vehicleStateProtocolInfo: {a: ~}",         // null
            "vehicleStateProtocolInfo: {1: a}",         // non-string key
            "vehicleStateProtocolInfo: {a: .nan}",
            "vehicleStateProtocolInfo: {a: !x 1}",      // tagged
            "vehicleStateProtocolInfo: {a: 1}\nfeatures: 1", // one bad key refuses the block
        ] {
            assert!(parse_info_extensions(&yaml(bad)).is_err(), "{bad}");
        }
        // Depth, node count and size limits.
        let deep = format!("vehicleStateProtocolInfo: {}1{}", "{a: ".repeat(MAX_DEPTH), "}".repeat(MAX_DEPTH));
        assert!(parse_info_extensions(&yaml(&deep)).is_err());
        let ok_depth = format!("vehicleStateProtocolInfo: {}1{}", "{a: ".repeat(MAX_DEPTH - 1), "}".repeat(MAX_DEPTH - 1));
        assert!(parse_info_extensions(&yaml(&ok_depth)).is_ok());
        let many = format!("vehicleStateProtocolInfo: {{a: [{}]}}", vec!["1"; MAX_NODES].join(","));
        assert!(parse_info_extensions(&yaml(&many)).unwrap_err().contains("values"));
        let big = format!("vehicleStateProtocolInfo: {{a: \"{}\"}}", "x".repeat(MAX_INFO_BYTES));
        assert!(parse_info_extensions(&yaml(&big)).unwrap_err().contains("serialized"));
    }

    /// `fileTransferInfo` (a mapping, empty as pushed) is accepted; the `fileTransfer` SETUP token
    /// is answered only when the phone proposed it.
    #[test]
    fn file_transfer_info_is_a_mapping_and_the_token_follows_the_proposal() {
        let d = parse_info_extensions(&yaml("fileTransferInfo: {}\n")).expect("accepted");
        assert_eq!(d["fileTransferInfo"].as_dictionary().map(|x| x.len()), Some(0));
        for bad in ["fileTransferInfo: []", "fileTransferInfo: 1", "fileTransferInfo: [{a: 1}]"] {
            assert!(parse_info_extensions(&yaml(bad)).is_err(), "{bad}");
        }
        let without: Vec<String> = ["viewAreas", "hevc", "uiSync", "logTransfer"].iter().map(|s| s.to_string()).collect();
        // The 2026-12-09 SETUP (iOS 27.3, wireless) proposed `fileTransfer`.
        let with: Vec<String> = ["viewAreas", "hevc", "fileTransfer", "uiSync"].iter().map(|s| s.to_string()).collect();

        let pushed = parse_setup_features(&yaml("if_proposed: [fileTransfer]")).unwrap();
        let mut feats = vec![Value::String("hevc".into())];
        echo_proposed_from(&mut feats, &without, &pushed);
        assert_eq!(feats.len(), 1, "not proposed: not answered");
        echo_proposed_from(&mut feats, &with, &pushed);
        assert_eq!(feats.last().and_then(|v| v.as_string()), Some("fileTransfer"));
    }

    #[test]
    fn display_panels_is_a_list_of_mappings_and_ui_sync_info_a_mapping() {
        let d = parse_info_extensions(&yaml(
            "uiSyncInfo: {}\ndisplayPanels:\n  - uid: \"a\"\n    widthPixels: 800\n    properties: []\n",
        ))
        .expect("accepted");
        assert_eq!(d.keys().collect::<Vec<_>>(), ["uiSyncInfo", "displayPanels"]);
        assert_eq!(d["uiSyncInfo"].as_dictionary().map(|x| x.len()), Some(0));
        let panels = d["displayPanels"].as_array().unwrap();
        assert_eq!(panels[0].as_dictionary().unwrap()["widthPixels"].as_signed_integer(), Some(800));
        for bad in [
            "displayPanels: {a: 1}",          // a mapping, not a list
            "displayPanels: [1]",             // list of scalars
            "displayPanels: [[{a: 1}]]",      // list of lists
            "uiSyncInfo: []",                 // a list, not a mapping
            "uiSyncInfo: 1",
            "vehicleStateProtocolInfo: [{a: 1}]",
            "displays: [{a: 1}]",             // a key the box authors
        ] {
            assert!(parse_info_extensions(&yaml(bad)).is_err(), "{bad}");
        }
        assert!(parse_info_extensions(&yaml("displayPanels: []")).is_ok());
    }

    #[test]
    fn shows_instruments_identifier_is_a_scalar_string() {
        let d = parse_info_extensions(&yaml("showsInstrumentsIdentifier: Cluster_Display")).expect("accepted");
        assert_eq!(d["showsInstrumentsIdentifier"], Value::String("Cluster_Display".into()));
        for bad in [
            "showsInstrumentsIdentifier: {}",      // a mapping, not a string
            "showsInstrumentsIdentifier: [a]",     // a list
            "showsInstrumentsIdentifier: 1",       // an integer
            "showsInstrumentsIdentifier: true",    // a boolean
            "showsInstrumentsIdentifier: \"\"",    // empty
            &format!("showsInstrumentsIdentifier: {}", "x".repeat(MAX_SCALAR_LEN + 1)),
        ] {
            assert!(parse_info_extensions(&yaml(bad)).is_err(), "{bad}");
        }
    }

    #[test]
    fn scalars_keep_their_yaml_type() {
        let d = parse_info_extensions(&yaml(
            "vehicleStateProtocolInfo: {b: true, i: -3, u: 18446744073709551615, r: 1.5, s: \"1\", l: [1, x]}",
        ))
        .unwrap();
        let v = d["vehicleStateProtocolInfo"].as_dictionary().unwrap();
        assert_eq!(v["b"], Value::Boolean(true));
        assert_eq!(v["i"].as_signed_integer(), Some(-3));
        assert_eq!(v["u"].as_unsigned_integer(), Some(u64::MAX));
        assert_eq!(v["r"], Value::Real(1.5));
        assert_eq!(v["s"], Value::String("1".into()));
        assert_eq!(v["l"], Value::Array(vec![Value::Integer(1.into()), Value::String("x".into())]));
    }

    #[test]
    fn setup_tokens_are_validated_and_echoed_only_when_proposed() {
        assert_eq!(parse_setup_features(&yaml("~")), Ok(vec![]));
        assert_eq!(parse_setup_features(&yaml("if_proposed: []")), Ok(vec![]));
        assert_eq!(
            parse_setup_features(&yaml("if_proposed: [vehicleStateProtocol, uiSync]")),
            Ok(vec!["vehicleStateProtocol".to_string(), "uiSync".to_string()])
        );
        for bad in [
            "true",
            "if_proposed: x",
            "if_proposed: [1]",
            "if_proposed: [\"\"]",
            "if_proposed: [\"a b\"]",
            "if_proposed: [a, a]",
            "if_proposed: [a]\nalways: [b]",
            &format!("if_proposed: [{}]", "a".repeat(MAX_FEATURE_LEN + 1)),
            "if_proposed: [a, b, c, d, e, f, g, h, i]",
        ] {
            assert!(parse_setup_features(&yaml(bad)).is_err(), "{bad}");
        }
        let s = |v: &[&str]| v.iter().map(|t| t.to_string()).collect::<Vec<_>>();
        let names = |f: &[Value]| f.iter().map(|v| v.as_string().unwrap().to_string()).collect::<Vec<_>>();
        let pushed = s(&["vehicleStateProtocol", "uiSync"]);
        let mut feats = vec![Value::String("hevc".into())];
        echo_proposed_from(&mut feats, &s(&["hevc", "vehicleStateProtocol", "videoPlayback"]), &pushed);
        assert_eq!(names(&feats), ["hevc", "vehicleStateProtocol"], "only a pushed AND proposed token is added");
        echo_proposed_from(&mut feats, &s(&["vehicleStateProtocol"]), &pushed);
        assert_eq!(names(&feats), ["hevc", "vehicleStateProtocol"], "never twice");
        let mut none = vec![Value::String("hevc".into())];
        echo_proposed_from(&mut none, &s(&["vehicleStateProtocol"]), &[]);
        assert_eq!(names(&none), ["hevc"], "nothing pushed: nothing added");
        echo_proposed_from(&mut none, &[], &pushed);
        assert_eq!(names(&none), ["hevc"], "nothing proposed: nothing added");
    }

    #[test]
    fn repeated_features_are_dropped_in_order() {
        let v = |t: &[&str]| t.iter().map(|x| Value::String(x.to_string())).collect::<Vec<_>>();
        let mut f = v(&["hevc", "vehicleStateProtocol", "fileTransfer", "fileTransfer", "iAPChannel", "hevc"]);
        dedupe_features(&mut f);
        assert_eq!(f, v(&["hevc", "vehicleStateProtocol", "fileTransfer", "iAPChannel"]));
        let mut once = v(&["altScreen", "viewAreas"]);
        dedupe_features(&mut once);
        assert_eq!(once, v(&["altScreen", "viewAreas"]));
    }

    #[test]
    fn a_key_the_box_already_wrote_is_not_replaced() {
        let mut d = Dictionary::new();
        d.insert("vehicleStateProtocolInfo".into(), Value::Integer(1.into()));
        merge_into(&mut d, &navigation());
        assert_eq!(d["vehicleStateProtocolInfo"], Value::Integer(1.into()));
        let mut d = Dictionary::new();
        d.insert("deviceID".into(), Value::String("x".into()));
        merge_into(&mut d, &navigation());
        assert_eq!(d.keys().collect::<Vec<_>>(), ["deviceID", "vehicleStateProtocolInfo"]);
    }
}

//! DataStream relay admission and the conditional SETUP echo, end to end through `AvSession`
//! (session.rs): both follow the app-pushed lists and nothing else.
//!
//! Own integration binary: the relay list (`ds_relay::set_relay_types`), the pushed token list
//! (`info_ext::set_setup_features`) and the `CARPLAY_WIRELESS_METADATA` env var are
//! process-global, so arming them in the unit-test binary would leak into its sibling tests (same
//! reasoning as `setup_stream_130.rs`).

use std::io::Cursor;

use plist::{Dictionary, Value};
use receiver::ds_relay::IAP_CLIENT_TYPE;
use receiver::session::{AvSession, SessionDelegate};
use receiver::vehicle_config::VehicleConfig;

const VDP_CLIENT_TYPE: &str = "3E2F3C61-AAD0-42CB-A8AA-BF22186DA62E";
const VDP_HIGH_CLIENT_TYPE: &str = "FF4A6720-F2BE-4F56-A3E1-DB3B4E37D634";
const OTHER_CLIENT_TYPE: &str = "75AD9926-0000-4000-8000-000000000000";

fn bin(d: Dictionary) -> Vec<u8> {
    let mut buf = Vec::new();
    Value::Dictionary(d).to_writer_binary(&mut buf).expect("plist");
    buf
}

fn dict(resp: &[u8]) -> Dictionary {
    Value::from_reader(Cursor::new(resp))
        .expect("binary plist")
        .into_dictionary()
        .expect("dict")
}

fn phase1(features: Option<&[&str]>) -> Vec<u8> {
    let mut req = Dictionary::new();
    req.insert("deviceID".into(), Value::String("AA:BB:CC:DD:EE:FF".into()));
    if let Some(f) = features {
        req.insert(
            "features".into(),
            Value::Array(f.iter().map(|s| Value::String((*s).into())).collect()),
        );
    }
    bin(req)
}

/// `enabledFeatures` of a fresh session's phase-1 answer.
fn echoed(features: Option<&[&str]>) -> Vec<String> {
    let mut s = AvSession::new();
    let resp = s.setup(&phase1(features)).unwrap();
    let out = dict(&resp)
        .get("enabledFeatures")
        .and_then(|v| v.as_array())
        .expect("enabledFeatures array")
        .iter()
        .map(|v| v.as_string().unwrap().to_string())
        .collect();
    s.teardown(&[]);
    out
}

/// Phase-1 answer with the box-bound port values zeroed, for whole-response comparison.
fn phase1_shape(features: Option<&[&str]>) -> Dictionary {
    let mut s = AvSession::new();
    let mut d = dict(&s.setup(&phase1(features)).unwrap());
    s.teardown(&[]);
    for k in ["timingPort", "eventPort", "keepAlivePort"] {
        if d.contains_key(k) {
            d.insert(k.into(), Value::Integer(0i64.into()));
        }
    }
    d
}

fn rcs_request(client_type: &str) -> Vec<u8> {
    let mut s = Dictionary::new();
    s.insert("type".into(), Value::Integer(130i64.into()));
    s.insert("channelID".into(), Value::String(format!("AA:BB-RCS-{client_type}")));
    s.insert("clientTypeUUID".into(), Value::String(client_type.into()));
    s.insert("controlType".into(), Value::Integer(2i64.into()));
    s.insert("seed".into(), Value::Integer(1234567i64.into()));
    s.insert("wantsDedicatedSocket".into(), Value::Boolean(true));
    let mut req = Dictionary::new();
    req.insert("streams".into(), Value::Array(vec![Value::Dictionary(s)]));
    bin(req)
}

/// The `streams` entries answered for one type-130 request of `client_type`.
fn answered(client_type: &str) -> Vec<Dictionary> {
    let mut s = AvSession::new();
    let resp = s.setup(&rcs_request(client_type)).unwrap();
    let out = dict(&resp)
        .get("streams")
        .and_then(|v| v.as_array())
        .expect("streams array")
        .iter()
        .map(|v| v.as_dictionary().unwrap().clone())
        .collect();
    s.teardown(&[]);
    out
}

/// Arm the process-wide state the way carplayd does from a pushed document.
fn arm(yaml: &str) {
    let vc = VehicleConfig::from_yaml(yaml.as_bytes()).expect("document parses");
    receiver::ds_relay::set_relay_types(vc.relay_client_types());
    receiver::ds_relay::set_relay_unlisted_except(vc.relay_unlisted_except());
    receiver::info_ext::set_setup_features(vc.setup_features_if_proposed());
    receiver::info_ext::set_info_extensions(vc.info_extensions());
}

/// One test, one process: the lists and the env var are process-global.
#[test]
fn the_pushed_lists_gate_the_setup_echo_and_the_130_client_types() {
    // SAFETY: single-threaded test-process setup, before any `AvSession` exists.
    unsafe {
        std::env::remove_var("CARPLAY_WIRELESS_METADATA");
    }
    let with: &[&str] = &["hevc", "vehicleStateProtocol", "uiSync", "videoPlayback"];
    let without: &[&str] = &["hevc", "uiSync"];
    let all = [VDP_CLIENT_TYPE, VDP_HIGH_CLIENT_TYPE, IAP_CLIENT_TYPE, OTHER_CLIENT_TYPE];

    // ---- nothing pushed (the default): nothing about the request changes the answer ------------
    arm("name: x\n");
    assert!(receiver::ds_relay::relay_types().is_empty());
    let baseline = phase1_shape(None);
    assert_eq!(phase1_shape(Some(with)), baseline, "a proposed token is not echoed unless pushed");
    assert_eq!(phase1_shape(Some(without)), baseline);
    for uuid in all {
        assert!(answered(uuid).is_empty(), "{uuid}: type 130 stays unanswered (env unset, no list)");
    }

    // ---- pushed: one relayed client type, one conditional token ---------------------------------
    arm(&format!(
        "data_streams:\n  relay:\n    - {VDP_HIGH_CLIENT_TYPE}\nsetup_features:\n  if_proposed:\n    - vehicleStateProtocol\n"
    ));
    let on = echoed(Some(with));
    assert_eq!(on.iter().filter(|f| *f == "vehicleStateProtocol").count(), 1, "{on:?}");
    assert!(
        !on.iter().any(|f| f == "uiSync" || f == "videoPlayback"),
        "only the pushed token is echoed: {on:?}"
    );
    // Not proposed (or no features array at all): the answer is the baseline answer.
    assert_eq!(phase1_shape(Some(without)), baseline);
    assert_eq!(phase1_shape(None), baseline);
    // The echo follows the LAST phase-1 request of a session, not an earlier one.
    let mut s = AvSession::new();
    let _ = s.setup(&phase1(Some(with))).unwrap();
    let second = dict(&s.setup(&phase1(Some(without))).unwrap());
    assert!(!second
        .get("enabledFeatures")
        .and_then(|v| v.as_array())
        .unwrap()
        .iter()
        .any(|v| v.as_string() == Some("vehicleStateProtocol")));
    s.teardown(&[]);

    // Type 130: exactly the listed client type is answered with a transport token and a bound
    // port (any letter case); the unlisted VDP type, the iAP type and an unknown type are not.
    for uuid in [VDP_HIGH_CLIENT_TYPE, &VDP_HIGH_CLIENT_TYPE.to_lowercase()] {
        let streams = answered(uuid);
        assert_eq!(streams.len(), 1, "{uuid}");
        let e = &streams[0];
        assert_eq!(e.get("type").and_then(|v| v.as_signed_integer()), Some(130));
        assert!(e.get("streamID").and_then(|v| v.as_signed_integer()).unwrap_or(0) != 0);
        assert!(e.get("dataPort").and_then(|v| v.as_signed_integer()).unwrap_or(0) > 0);
    }
    for uuid in [VDP_CLIENT_TYPE, IAP_CLIENT_TYPE, OTHER_CLIENT_TYPE] {
        assert!(answered(uuid).is_empty(), "{uuid} is not listed");
    }

    // A second pushed list replaces the first: any client type can be listed, not only VDP ones.
    arm(&format!("data_streams:\n  relay: [{VDP_CLIENT_TYPE}, {OTHER_CLIENT_TYPE}]\n"));
    assert_eq!(answered(VDP_CLIENT_TYPE).len(), 1);
    assert_eq!(answered(OTHER_CLIENT_TYPE).len(), 1);
    assert!(answered(VDP_HIGH_CLIENT_TYPE).is_empty());
    assert!(answered(IAP_CLIENT_TYPE).is_empty(), "iAP on the wired arm stays unanswered");
    assert!(!echoed(Some(with)).iter().any(|f| f == "vehicleStateProtocol"), "the token list was not pushed again");

    // A malformed list is refused whole: nothing is relayed.
    arm(&format!("data_streams:\n  relay: [{VDP_CLIENT_TYPE}, {IAP_CLIENT_TYPE}]\n"));
    for uuid in all {
        assert!(answered(uuid).is_empty(), "{uuid}");
    }

    // ---- probe mode (step D7): `relay_unlisted_except` admits client types no list names ---------
    const UI_SYNC_3P: &str = "07D9F906-8D64-4B54-A808-A20BCA2C51C2";
    const LOG_TRANSFER: &str = "75AD9926-4777-42B2-A7D8-823EBEECF7AA";
    arm(&format!(
        "data_streams:\n  relay:\n    - {VDP_HIGH_CLIENT_TYPE}\n  relay_unlisted_except:\n    - {VDP_CLIENT_TYPE}\n    - {LOG_TRANSFER}\n"
    ));
    // The listed type, and any client type nobody named (two different ones, either letter case).
    for uuid in [VDP_HIGH_CLIENT_TYPE, UI_SYNC_3P, OTHER_CLIENT_TYPE, &UI_SYNC_3P.to_lowercase()] {
        let streams = answered(uuid);
        assert_eq!(streams.len(), 1, "{uuid}");
        assert!(streams[0].get("streamID").and_then(|v| v.as_signed_integer()).unwrap_or(0) != 0);
        assert!(streams[0].get("dataPort").and_then(|v| v.as_signed_integer()).unwrap_or(0) > 0);
    }
    assert!(receiver::ds_relay::listed(VDP_HIGH_CLIENT_TYPE) && !receiver::ds_relay::listed(UI_SYNC_3P));
    // Excepted types, the iAP type and a `clientTypeUUID` that is no UUID stay unanswered.
    for uuid in [VDP_CLIENT_TYPE, LOG_TRANSFER, IAP_CLIENT_TYPE, "not-a-uuid", ""] {
        assert!(answered(uuid).is_empty(), "{uuid:?}");
    }
    // Probe mode alone (no `relay` list) admits unlisted types as well.
    arm("data_streams:\n  relay_unlisted_except: []\n");
    assert_eq!(answered(UI_SYNC_3P).len(), 1);
    assert!(answered(IAP_CLIENT_TYPE).is_empty());
    // A malformed exception list refuses the whole block: nothing is relayed.
    arm(&format!("data_streams:\n  relay: [{VDP_HIGH_CLIENT_TYPE}]\n  relay_unlisted_except: [x]\n"));
    for uuid in [VDP_HIGH_CLIENT_TYPE, UI_SYNC_3P] {
        assert!(answered(uuid).is_empty(), "{uuid}");
    }
    // The next document without the key ends probe mode.
    arm(&format!("data_streams:\n  relay: [{VDP_HIGH_CLIENT_TYPE}]\n"));
    assert_eq!(answered(VDP_HIGH_CLIENT_TYPE).len(), 1);
    assert!(answered(UI_SYNC_3P).is_empty());

    // ---- nothing pushed again: back to the baseline ----------------------------------------------
    arm("name: x\n");
    assert_eq!(phase1_shape(Some(with)), baseline);
    assert!(answered(VDP_HIGH_CLIENT_TYPE).is_empty());
}

#[test]
fn the_proposed_feature_list_is_logged_verbatim() {
    use receiver::session::{proposed_features, proposed_log_line};
    let mut d = Dictionary::new();
    assert_eq!(proposed_features(&d), None);
    d.insert("features".into(), Value::String("x".into()));
    assert_eq!(proposed_features(&d), None, "not an array");
    d.insert(
        "features".into(),
        Value::Array(vec![Value::String("viewAreas".into()), Value::String("vehicleStateProtocol".into())]),
    );
    let p = proposed_features(&d).expect("array");
    assert_eq!(p, ["viewAreas", "vehicleStateProtocol"]);
    assert_eq!(
        proposed_log_line(Some(&p)),
        "SETUP proposed features: [\"viewAreas\", \"vehicleStateProtocol\"]"
    );
    assert_eq!(proposed_log_line(Some(&[])), "SETUP proposed features: []");
    assert_eq!(
        proposed_log_line(None),
        "SETUP proposed features: [] [request has no features array]"
    );
}

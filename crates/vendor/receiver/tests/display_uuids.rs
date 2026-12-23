//! App-pushed display uuids (`display_uuids: {main, alt}`, step D8 groundwork): `/info` names the
//! displays and binds the HID devices with the pushed ids, and with none pushed the bytes are the
//! bytes of the compiled constants.
//!
//! Own integration binary: the pair (`info::set_display_uuids`) and the alt-screen lever are
//! process-global (same reasoning as `ds_relay_setup.rs`).

use std::io::Cursor;

use plist::{Dictionary, Value};
use receiver::info::{self, DeviceConfig, ALT_DISPLAY_UUID, DISPLAY_UUID};
use receiver::vehicle_config::VehicleConfig;

fn info_dict() -> (Vec<u8>, Dictionary) {
    let bytes = info::build_info(&DeviceConfig::default());
    let d = Value::from_reader(Cursor::new(&bytes)).expect("plist").into_dictionary().expect("dict");
    (bytes, d)
}

fn display_uuids(d: &Dictionary) -> Vec<String> {
    d["displays"]
        .as_array()
        .unwrap()
        .iter()
        .map(|x| x.as_dictionary().unwrap()["uuid"].as_string().unwrap().to_string())
        .collect()
}

fn hid_display_uuids(d: &Dictionary) -> Vec<String> {
    d.get("hidDevices")
        .and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .map(|x| x.as_dictionary().unwrap()["displayUUID"].as_string().unwrap().to_string())
                .collect()
        })
        .unwrap_or_default()
}

#[test]
fn pushed_display_uuids_replace_the_constants_everywhere_and_nowhere_else() {
    receiver::levers::set_altscreen(true);
    info::set_display_uuids(None);
    let (default_bytes, default) = info_dict();
    assert_eq!(display_uuids(&default), [DISPLAY_UUID, ALT_DISPLAY_UUID]);
    assert_eq!(info::display_uuid(), DISPLAY_UUID);
    assert_eq!(receiver::events::cluster_stream_id(), ALT_DISPLAY_UUID);
    let hid = hid_display_uuids(&default);
    assert!(!hid.is_empty() && hid.iter().all(|u| u == DISPLAY_UUID));

    // Armed the way carplayd does it, from a pushed document.
    let vc = VehicleConfig::from_yaml(b"display_uuids:\n  main: \"Center\"\n  alt: \"Cluster\"\n").unwrap();
    info::set_display_uuids(vc.display_uuids());
    let (_, themed) = info_dict();
    assert_eq!(display_uuids(&themed), ["Center", "Cluster"]);
    assert!(hid_display_uuids(&themed).iter().all(|u| u == "Center"), "HID devices follow the main display");
    assert_eq!(receiver::events::cluster_stream_id(), "Cluster", "cluster commands address the pushed id");
    // Nothing but the uuids differs.
    let strip = |mut d: Dictionary| {
        for key in ["displays", "hidDevices"] {
            if let Some(Value::Array(items)) = d.get_mut(key) {
                for item in items {
                    let e = item.as_dictionary_mut().unwrap();
                    e.remove("uuid");
                    e.remove("displayUUID");
                }
            }
        }
        d
    };
    // HID entries carry their own `uuid` (the device uid): compare those separately.
    let hid_uids = |d: &Dictionary| -> Vec<String> {
        d.get("hidDevices")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().map(|x| x.as_dictionary().unwrap()["uuid"].as_string().unwrap().to_string()).collect())
            .unwrap_or_default()
    };
    assert_eq!(hid_uids(&themed), hid_uids(&default));
    assert_eq!(strip(themed), strip(default));

    // A refused block and an absent block both leave the constants: byte-identical /info.
    let bad = VehicleConfig::from_yaml(b"display_uuids: {main: a, alt: a}\n").unwrap();
    info::set_display_uuids(bad.display_uuids());
    assert_eq!(info_dict().0, default_bytes);
    info::set_display_uuids(VehicleConfig::from_yaml(b"name: x\n").unwrap().display_uuids());
    assert_eq!(info_dict().0, default_bytes);
    receiver::levers::set_altscreen(false);
}

//! Read-only radio identification for OCBM logs. No probe loads a driver or changes its settings.

use std::fs;
use std::path::Path;

fn token(path: &Path) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    let value = text.trim();
    (!value.is_empty()
        && value.len() <= 64
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b)))
    .then(|| value.to_owned())
}

fn driver(path: &Path) -> Option<String> {
    let link = fs::read_link(path.join("driver")).ok()?;
    let name = link.file_name()?.to_str()?;
    (!name.is_empty()
        && name.len() <= 64
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b)))
    .then(|| name.to_owned())
}

fn has_compatible(path: &Path, compatible: &[u8]) -> bool {
    fs::read(path).is_ok_and(|data| data.split(|&b| b == 0).any(|v| v == compatible))
}

fn board_family(compatible: &[u8], model: &[u8]) -> &'static str {
    let mut values = compatible.split(|&b| b == 0);
    if values
        .clone()
        .any(|v| matches!(v, b"fsl,imx6ul" | b"fsl,imx6ull"))
    {
        if model.split(|&b| b == 0).next() == Some(b"CPC200-CCPA vanilla baseline (i.MX6ULL)") {
            "ccpa-mainline"
        } else {
            "imx6ul"
        }
    } else if values.any(|v| {
        matches!(
            v,
            b"allwinner,sun300i" | b"allwinner,sun300iw1p1" | b"allwinner,v821"
        )
    }) {
        "v821"
    } else {
        "unknown"
    }
}

fn hardware_match(
    board: &str,
    radios: &[(String, String, String)],
    bt_driver: &str,
    nxp_bt_node: bool,
) -> &'static str {
    match radios {
        [(vendor, device, driver)]
            if board == "ccpa-mainline"
                && vendor == "02df"
                && device == "9159"
                && driver == "mwifiex_sdio"
                && bt_driver == "btnxpuart"
                && nxp_bt_node =>
        {
            "ccpa-iw416"
        }
        _ => "unverified",
    }
}

fn wlan_variant(vendor: &str, device: &str, driver: &str) -> &'static str {
    match (vendor, device) {
        ("02df", "9159") => "iw416",
        ("024c", "c822") => "rtl8822cs",
        ("024c", "b822") => "rtl8822bs",
        ("024c", "b733") => "rtl8733bs",
        ("02df", "9149" | "9141") => "sd8987-family",
        ("02d0", "4354" | "4335" | "4358" | "aa31") => "broadcom-43xx",
        _ if driver.starts_with("aic8800") => "aic8800-family",
        _ => "unknown",
    }
}

/// Monotonic time shared by box processes, at the precision exposed by Linux.
pub fn uptime() -> String {
    fs::read_to_string("/proc/uptime")
        .ok()
        .and_then(|line| {
            line.split_whitespace()
                .next()
                .filter(|v| v.parse::<f64>().is_ok_and(|n| n.is_finite() && n >= 0.0))
                .map(str::to_owned)
        })
        .unwrap_or_else(|| "unknown".into())
}

struct RadioObservation {
    board: &'static str,
    radios: Vec<(String, String, String)>,
    hci_present: bool,
    bt_driver: String,
    bt_binding: &'static str,
    matched: &'static str,
}

fn system_board_family() -> &'static str {
    board_family(
        &fs::read("/proc/device-tree/compatible").unwrap_or_default(),
        &fs::read("/proc/device-tree/model").unwrap_or_default(),
    )
}

pub(crate) fn is_ccpa_mainline() -> bool {
    system_board_family() == "ccpa-mainline"
}

fn observe(hci: &str) -> RadioObservation {
    let sys = Path::new("/sys");
    let board = system_board_family();
    let mut radios: Vec<_> = fs::read_dir(sys.join("bus/sdio/devices"))
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            let wlan_driver = driver(&path).unwrap_or_else(|| "unbound".into());
            Some((
                token(&path.join("vendor"))?
                    .trim_start_matches("0x")
                    .to_owned(),
                token(&path.join("device"))?
                    .trim_start_matches("0x")
                    .to_owned(),
                wlan_driver,
            ))
        })
        .collect();
    radios.sort_unstable();

    let hci_path = sys.join("class/bluetooth").join(hci);
    let transport = fs::canonicalize(hci_path.join("device"))
        .or_else(|_| fs::canonicalize(&hci_path))
        .ok();
    let ancestors = transport.iter().flat_map(|path| path.ancestors().take(5));
    let bt_driver = ancestors
        .clone()
        .find_map(driver)
        .unwrap_or_else(|| "unknown".into());
    let nxp_bt_node = ancestors
        .clone()
        .any(|path| has_compatible(&path.join("of_node/compatible"), b"nxp,88w8987-bt"));
    let realtek_bt_node = ancestors
        .clone()
        .any(|path| has_compatible(&path.join("of_node/compatible"), b"realtek,rtl8822cs-bt"));
    let bt_binding = if nxp_bt_node {
        "nxp,88w8987-bt"
    } else if realtek_bt_node {
        "realtek,rtl8822cs-bt"
    } else {
        "unknown"
    };
    let matched = hardware_match(board, &radios, &bt_driver, nxp_bt_node);
    RadioObservation {
        board,
        radios,
        hci_present: transport.is_some(),
        bt_driver,
        bt_binding,
        matched,
    }
}

/// Require the same complete board, WLAN and Bluetooth evidence used in radio logs.
pub fn is_ccpa_iw416(hci: &str) -> bool {
    observe(hci).matched == "ccpa-iw416"
}

/// Return an identity event and the effective optimization policy. Report unknown
/// devices without choosing a tuning profile from an incomplete hardware match.
pub fn event(hci: &str) -> String {
    let RadioObservation {
        board,
        radios,
        hci_present,
        bt_driver,
        bt_binding,
        matched,
    } = observe(hci);
    let sdio = radios
        .into_iter()
        .map(|(vendor, device, driver)| {
            let variant = wlan_variant(&vendor, &device, &driver);
            format!("{vendor}:{device}/{driver}/{variant}")
        })
        .collect::<Vec<_>>()
        .join(",");
    let sdio = if sdio.is_empty() { "unobserved" } else { &sdio };

    format!(
        "[radio_profile] uptime_s={} board={board} arch={} sdio={sdio} hci={hci} hci_present={hci_present} bt_driver={bt_driver} bt_binding={bt_binding} hardware_match={matched} profile=baseline tuning=off",
        uptime(),
        std::env::consts::ARCH,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iw416_match_requires_independent_wlan_and_bluetooth_evidence() {
        let wlan = ("02df".into(), "9159".into(), "mwifiex_sdio".into());
        assert_eq!(
            hardware_match("ccpa-mainline", &[wlan.clone()], "btnxpuart", true),
            "ccpa-iw416"
        );
        assert_eq!(
            hardware_match("ccpa-mainline", &[wlan.clone()], "hci_uart", true),
            "unverified"
        );
        assert_eq!(
            hardware_match("ccpa-mainline", &[wlan.clone()], "btnxpuart", false),
            "unverified"
        );
        assert_eq!(
            hardware_match("v821", &[wlan.clone()], "btnxpuart", true),
            "unverified"
        );
        let other = ("024c".into(), "c822".into(), "rtw88_8822cs".into());
        assert_eq!(
            hardware_match("ccpa-mainline", &[wlan, other], "btnxpuart", true),
            "unverified"
        );
    }

    #[test]
    fn board_name_requires_a_known_compatible() {
        assert_eq!(board_family(b"custom,ccpa\0fsl,imx6ul\0", b""), "imx6ul");
        assert_eq!(
            board_family(
                b"fsl,imx6ull\0",
                b"CPC200-CCPA vanilla baseline (i.MX6ULL)\0"
            ),
            "ccpa-mainline"
        );
        assert_eq!(board_family(b"allwinner,sun300i\0", b""), "v821");
        assert_eq!(board_family(b"", b""), "unknown");
    }
}

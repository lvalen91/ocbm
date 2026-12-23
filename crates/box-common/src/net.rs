//! Box-side network constants that more than one crate has to agree on.
//!
//! One definition, deliberately. Before this module the SoftAP gateway address existed as three
//! independent literals — `btd`'s `av.rs`, `aa-wireless`'s `AAW_IP` default, and the
//! shell AP bring-up — and the wireless Android Auto bootstrap ADVERTISES it to the phone in
//! `WifiStartRequest.ip_address`. A drift between the address we advertise and the address the
//! pump binds is invisible on the box and fatal on the phone: it associates, dials an endpoint
//! nobody is listening on, and the head unit waits forever with no error anywhere.

/// The gateway address the box's own SoftAP serves on the WLAN interface.
///
/// Field-confirmed three ways: `boards/ccpa-imx6ul/rootfs/script/start_bluetooth_wifi.sh` (`WLANIP`), the AirPlay
/// receiver bind in `crates/vendor/wireless/src/av.rs`, and the stock CCPA's own working wireless
/// Android Auto capture (`ip: 192.168.43.1`). NOT `192.168.4.1`, which an earlier cut used.
///
/// This is an ADDRESS, not an interface name — the interface name is an insmod parameter on this
/// hardware and must never be hardcoded (see the radio rules in CLAUDE.md). The shell AP layer owns
/// the address, so if that ever changes, change it here and the Rust side follows in one place.
pub const AP_IP: &str = "192.168.43.1";

/// The unit's Wi-Fi interface, whatever its driver named it: `wlan0` (rtw88, the vendor 3.14 kernel's
/// drivers), `mlan0` (mainline mwifiex on the baseline image), `sta0` (vendor Realtek `if2name=`). The
/// name is an insmod parameter, so it is ENUMERATED (`/sys/class/net/*/phy80211`), never assumed
/// (CLAUDE.md radio rules). `wlan0` keeps precedence among several, so a box that has it behaves as
/// before; with none at all the answer is `wlan0`, the historical constant, for callers that only
/// pass the name on.
#[must_use]
pub fn wlan_iface() -> String {
    wlan_iface_in(std::path::Path::new("/sys/class/net"))
}

/// [`wlan_iface`] against an arbitrary sysfs `class/net` directory (tests).
#[must_use]
pub fn wlan_iface_in(net: &std::path::Path) -> String {
    let mut names: Vec<String> = std::fs::read_dir(net)
        .map(|rd| {
            rd.filter_map(Result::ok)
                .filter(|e| e.path().join("phy80211").exists())
                .filter_map(|e| e.file_name().into_string().ok())
                .collect()
        })
        .unwrap_or_default();
    names.sort();
    names.sort_by_key(|n| n != "wlan0");
    names.into_iter().next().unwrap_or_else(|| "wlan0".to_string())
}

/// The interface index of [`wlan_iface`], or `None` when it cannot be read.
#[must_use]
pub fn wlan_ifindex() -> Option<u32> {
    let iface = wlan_iface();
    std::fs::read_to_string(format!("/sys/class/net/{iface}/ifindex")).ok()?.trim().parse().ok()
}

/// Whether a TCP peer arrived over the Wi-Fi access point. Two forms:
/// * IPv4 on the AP subnet (192.168.43.0/24), bare or IPv4-mapped (`::ffff:192.168.43.x`);
/// * an IPv6 link-local (`fe80::/10`) peer whose scope id is the AP interface index
///   (`ap_ifindex`, from [`wlan_ifindex`]) — the phone dialling the AP interface's link-local
///   address it was handed in `CarPlayStartSession` (0x4301).
///
/// A link-local peer scoped to any other interface (USB-NCM), or with the AP index unknown, is not.
/// The check is on parsed octets / segments, never on the rendered string.
#[must_use]
pub fn peer_is_on_ap(peer: &std::net::SocketAddr, ap_ifindex: Option<u32>) -> bool {
    let on_ap_subnet = |ip: std::net::Ipv4Addr| {
        let o = ip.octets();
        o[0] == 192 && o[1] == 168 && o[2] == 43
    };
    match peer {
        std::net::SocketAddr::V4(a) => on_ap_subnet(*a.ip()),
        std::net::SocketAddr::V6(a) => match a.ip().to_ipv4_mapped() {
            Some(v4) => on_ap_subnet(v4),
            None => {
                (a.ip().segments()[0] & 0xffc0) == 0xfe80 && a.scope_id() != 0 && ap_ifindex == Some(a.scope_id())
            }
        },
    }
}

/// Marker read by the owned AP layer (`radio_ap_up.sh`): present = leave IPv6 enabled on the AP
/// interface, so it carries a link-local address. Written only by [`set_ap_ipv6`].
pub const AP_IPV6_FLAG: &str = "/tmp/carplay_ap_ipv6";

/// Apply the app-pushed `carplay_start_session.wireless` lever to the AP interface's IPv6 state.
///
/// * `on`: create [`AP_IPV6_FLAG`] and enable IPv6 on `iface` now (the AP may already be up).
/// * off: only when the marker exists (a previous `on`), remove it and disable IPv6 on `iface`
///   again, the state `radio_ap_up.sh` sets by default. With no marker nothing is touched.
///
/// Returns a log line when something changed.
pub fn set_ap_ipv6(on: bool, iface: &str) -> Option<String> {
    set_ap_ipv6_in(
        on,
        std::path::Path::new(AP_IPV6_FLAG),
        std::path::Path::new("/proc/sys/net/ipv6/conf"),
        iface,
    )
}

/// [`set_ap_ipv6`] against an arbitrary marker path and `net/ipv6/conf` directory (tests).
pub fn set_ap_ipv6_in(on: bool, flag: &std::path::Path, conf: &std::path::Path, iface: &str) -> Option<String> {
    let knob = conf.join(iface).join("disable_ipv6");
    let had = flag.exists();
    if !on && !had {
        return None;
    }
    let want = if on { "0" } else { "1" };
    let current = std::fs::read_to_string(&knob).ok().map(|s| s.trim().to_string());
    let flag_changed = if on {
        !had && std::fs::write(flag, iface).is_ok()
    } else {
        std::fs::remove_file(flag).is_ok()
    };
    let knob_changed = current.as_deref() != Some(want) && std::fs::write(&knob, want).is_ok();
    (flag_changed || knob_changed).then(|| {
        format!(
            "AP interface {iface}: IPv6 {} (disable_ipv6 {} -> {want}, marker {})",
            if on { "enabled" } else { "disabled" },
            current.as_deref().unwrap_or("?"),
            if on { "set" } else { "removed" },
        )
    })
}

#[cfg(test)]
mod tests {
    use super::{peer_is_on_ap, set_ap_ipv6_in, wlan_iface_in};

    fn sysfs(ifaces: &[(&str, bool)]) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!(
            "box-common-net-{}-{}",
            std::process::id(),
            ifaces.iter().map(|(n, _)| *n).collect::<Vec<_>>().join("-")
        ));
        let _ = std::fs::remove_dir_all(&d);
        for (name, wireless) in ifaces {
            let i = d.join(name);
            std::fs::create_dir_all(&i).unwrap();
            if *wireless {
                std::fs::create_dir_all(i.join("phy80211")).unwrap();
            }
        }
        d
    }

    #[test]
    fn wlan_iface_enumerates_the_wireless_interface() {
        assert_eq!(wlan_iface_in(&sysfs(&[("lo", false), ("usb0", false), ("mlan0", true)])), "mlan0");
        assert_eq!(wlan_iface_in(&sysfs(&[("mlan0", true), ("wlan0", true)])), "wlan0");
        assert_eq!(wlan_iface_in(&sysfs(&[("lo", false), ("ncm0", false)])), "wlan0");
        assert_eq!(wlan_iface_in(std::path::Path::new("/nonexistent-box-common")), "wlan0");
    }

    #[test]
    fn ap_peer_classification() {
        let p = |s: &str| s.parse::<std::net::SocketAddr>().unwrap();
        let ll = |scope: u32| {
            std::net::SocketAddr::V6(std::net::SocketAddrV6::new(
                "fe80::1c90:2a30:9ebd:9775".parse().unwrap(),
                56044,
                0,
                scope,
            ))
        };
        // IPv4 AP subnet, bare and mapped; independent of the interface index.
        assert!(peer_is_on_ap(&p("192.168.43.100:50000"), None));
        assert!(peer_is_on_ap(&p("[::ffff:192.168.43.100]:50000"), Some(2)));
        assert!(!peer_is_on_ap(&p("192.168.50.2:50000"), Some(2)));
        assert!(!peer_is_on_ap(&p("[::ffff:192.168.50.2]:50000"), Some(2)));
        // Link-local peer: the scope id decides (recorded 0x4301 run: `fe80::…%2` on the AP interface).
        assert!(peer_is_on_ap(&ll(2), Some(2)));
        assert!(!peer_is_on_ap(&ll(3), Some(2)), "another interface (USB-NCM)");
        assert!(!peer_is_on_ap(&ll(2), None), "AP index unknown");
        assert!(!peer_is_on_ap(&ll(0), Some(0)), "no scope");
        // Not link-local.
        let global = std::net::SocketAddr::V6(std::net::SocketAddrV6::new("2001:db8::1".parse().unwrap(), 1, 0, 2));
        assert!(!peer_is_on_ap(&global, Some(2)));
    }

    #[test]
    fn ap_ipv6_follows_the_lever_and_leaves_the_default_alone() {
        let d = std::env::temp_dir().join(format!("box-common-apv6-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        let conf = d.join("conf");
        std::fs::create_dir_all(conf.join("wlan0")).unwrap();
        let knob = conf.join("wlan0/disable_ipv6");
        let flag = d.join("flag");
        std::fs::write(&knob, "1\n").unwrap();
        let read = || std::fs::read_to_string(&knob).unwrap();

        // Lever off, never on: nothing is written.
        assert_eq!(set_ap_ipv6_in(false, &flag, &conf, "wlan0"), None);
        assert_eq!(read(), "1\n");
        assert!(!flag.exists());

        // Lever on: marker + IPv6 enabled; repeated arming reports nothing new.
        assert!(set_ap_ipv6_in(true, &flag, &conf, "wlan0").unwrap().contains("1 -> 0"));
        assert_eq!(read(), "0");
        assert!(flag.exists());
        assert_eq!(set_ap_ipv6_in(true, &flag, &conf, "wlan0"), None);
        // Disabled again behind the marker (an AP start that predates it): enabled again.
        std::fs::write(&knob, "1\n").unwrap();
        assert!(set_ap_ipv6_in(true, &flag, &conf, "wlan0").is_some());
        assert_eq!(read(), "0");

        // Lever back off: marker removed, default state restored, then quiet.
        assert!(set_ap_ipv6_in(false, &flag, &conf, "wlan0").unwrap().contains("0 -> 1"));
        assert_eq!(read(), "1");
        assert!(!flag.exists());
        assert_eq!(set_ap_ipv6_in(false, &flag, &conf, "wlan0"), None);

        // No such interface: the marker is still set for the AP layer.
        assert!(set_ap_ipv6_in(true, &flag, &conf, "mlan0").is_some());
        assert!(flag.exists());
        let _ = std::fs::remove_dir_all(&d);
    }
}

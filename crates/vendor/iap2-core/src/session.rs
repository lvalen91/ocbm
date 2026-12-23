//! iap2/session.rs — the CarPlay session-start handshake pair: the `CarPlayStartSession` (0x4301)
//! body BUILDER and the `CarPlayAvailability` (0x4300) body PARSER.
//!
//! These are the two messages Apple defines for negotiating a CarPlay session start over iAP2 once
//! identify + auth complete. Names/ids/types are Apple-authoritative (decoded from
//! `CarPlaySimulator.devicekitplugin`, `iap2messages.json`):
//!
//! - `CarPlayAvailability` (0x4300, source=Device): the iPhone tells the accessory which CarPlay
//!   bearers are available (Wired / Wireless / ThemeAssets), each an `Available` bool plus the
//!   transport identifier the accessory advertised in its IdentificationInformation transport
//!   component. We PARSE this.
//! - `CarPlayStartSession` (0x4301, source=Accessory): the accessory asks the device to start a
//!   CarPlay session on a specific bearer, carrying the WirelessAttributes (SSID/passphrase/channel/
//!   IP/security), Port, DeviceIdentifier, PublicKey, versions, AssetInformation, and the
//!   SupportsMutualAuthentication flag. We BUILD this.
//!
//! Default: neither arm declares the pair or sends `0x4301`. The app-pushed
//! `carplay_start_session` lever (`config::StartSessionLever`) turns each arm on:
//! wired (`iap2d`) and Bluetooth (`btd`). [`StartSessionFlow`] is the shared RX `0x4300` -> wait
//! for a link-local address -> TX `0x4301` sequence; it never yields a message without an address.
//! Recorded device results for the pair (wired 2026-07-02 / 2026-07-05, Bluetooth "Use CarPlay"
//! offer suppressed) were taken without a conformant `0x4301` reply; see `message.rs`.
//!
//! Param ids below are Apple's (`docs/carplay/02_SESSION_LIFECYCLE.md` §4.1 / §4.2).

use crate::message::Tlv;

/// Parameter ids of `CarPlayStartSession` (0x4301, source=Accessory). Apple's authoritative names.
pub mod start_session {
    /// WiredAttributes — `group`.
    pub const WIRED_ATTRIBUTES: u16 = 0;
    /// WirelessAttributes — `group`.
    pub const WIRELESS_ATTRIBUTES: u16 = 1;
    /// Port — `uint32`.
    pub const PORT: u16 = 2;
    /// DeviceIdentifier — `utf8`.
    pub const DEVICE_IDENTIFIER: u16 = 3;
    /// PublicKey — `utf8`.
    pub const PUBLIC_KEY: u16 = 4;
    /// SourceVersion — `utf8`.
    pub const SOURCE_VERSION: u16 = 5;
    /// CarPlaySDKVersion — `utf8`.
    pub const CAR_PLAY_SDK_VERSION: u16 = 6;
    /// AssetInformation — `group`.
    pub const ASSET_INFORMATION: u16 = 7;
    /// SupportsMutualAuthentication — `bool`.
    pub const SUPPORTS_MUTUAL_AUTHENTICATION: u16 = 8;

    /// Sub-parameter ids of WiredAttributes (param 0).
    pub mod wired {
        /// IPAddress — `utf8` (accessory link-local IPv6 for the wired interface, no zone index).
        pub const IP_ADDRESS: u16 = 0;
    }
    /// Sub-parameter ids of WirelessAttributes (param 1).
    pub mod wireless {
        /// WiFiSSID — `utf8`.
        pub const WIFI_SSID: u16 = 0;
        /// Passphrase — `utf8`.
        pub const PASSPHRASE: u16 = 1;
        /// Channel — `uint8` (primary Wi-Fi channel for 40/80MHz, operating channel for 20MHz).
        pub const CHANNEL: u16 = 2;
        /// IPAddress — `utf8` (accessory link-local IPv6 for the Wi-Fi interface, no zone index).
        pub const IP_ADDRESS: u16 = 3;
        /// SecurityType — `enum` (`CarPlayStartSessionWiFiSecurityType`).
        pub const SECURITY_TYPE: u16 = 4;
        /// SecurityType::WPA3 Personal Transition Mode (values 0..=2 are Reserved).
        pub const SECURITY_TYPE_WPA3_PERSONAL_TRANSITION: u8 = 3;
        /// SecurityType::WPA3 Personal Only.
        pub const SECURITY_TYPE_WPA3_PERSONAL_ONLY: u8 = 4;
    }
    /// Sub-parameter ids of AssetInformation (param 7).
    pub mod asset {
        /// AssetIdentifier — `utf8`.
        pub const ASSET_IDENTIFIER: u16 = 0;
        /// AssetVersion — `int32`.
        pub const ASSET_VERSION: u16 = 1;
    }
}

/// Parameter ids of `CarPlayAvailability` (0x4300, source=Device). Apple's authoritative names.
pub mod availability {
    /// WiredAttributes — `group`.
    pub const WIRED_ATTRIBUTES: u16 = 0;
    /// WirelessAttributes — `group`.
    pub const WIRELESS_ATTRIBUTES: u16 = 1;
    /// ThemeAssetsAttributes — `group`.
    pub const THEME_ASSETS_ATTRIBUTES: u16 = 2;

    /// Sub-parameter ids of WiredAttributes (param 0).
    pub mod wired {
        /// Available — `bool`.
        pub const AVAILABLE: u16 = 0;
        /// USBTransportIdentifier — `utf8`.
        pub const USB_TRANSPORT_IDENTIFIER: u16 = 1;
    }
    /// Sub-parameter ids of WirelessAttributes (param 1).
    pub mod wireless {
        /// Available — `bool`.
        pub const AVAILABLE: u16 = 0;
        /// BluetoothTransportIdentifier — `utf8`.
        pub const BLUETOOTH_TRANSPORT_IDENTIFIER: u16 = 1;
    }
    /// Sub-parameter ids of ThemeAssetsAttributes (param 2).
    pub mod theme_assets {
        /// Available — `bool`.
        pub const AVAILABLE: u16 = 0;
    }
}

// ============================================================================================
// CarPlayStartSession (0x4301) BUILDER.
// ============================================================================================

/// WirelessAttributes group (`CarPlayStartSession` param 1) — the Wi-Fi bearer the accessory offers.
#[derive(Debug, Clone)]
pub struct WirelessAttributes<'a> {
    /// WiFiSSID (sub 0).
    pub wifi_ssid: &'a str,
    /// Passphrase (sub 1).
    pub passphrase: &'a str,
    /// Channel (sub 2) — primary/operating Wi-Fi channel.
    pub channel: u8,
    /// IPAddress (sub 3) — accessory link-local IPv6 for the Wi-Fi interface (no zone index).
    pub ip_address: &'a str,
    /// SecurityType (sub 4) — one of `start_session::wireless::SECURITY_TYPE_*`. `None` = the
    /// sub-parameter is not emitted (a WPA2 Personal AP: Apple's table names no WPA2 value).
    pub security_type: Option<u8>,
}

/// AssetInformation group (`CarPlayStartSession` param 7).
#[derive(Debug, Clone)]
pub struct AssetInformation<'a> {
    /// AssetIdentifier (sub 0).
    pub asset_identifier: &'a str,
    /// AssetVersion (sub 1).
    pub asset_version: i32,
}

/// A fully specified `CarPlayStartSession` (0x4301). Per Apple's iAP2 spec, **Port (param 2) is
/// REQUIRED** and the remaining fields are optional (#140 — the previous "every field is optional" was
/// wrong; a session-start without Port is malformed). Set only the optional fields the chosen bearer
/// needs. `wired_ip_address` populates the WiredAttributes group (param 0) and `wireless` the
/// WirelessAttributes group (param 1) — for a wireless session-start, set `wireless` and leave
/// `wired_ip_address` `None`.
#[derive(Debug, Clone, Default)]
pub struct CarPlayStartSession<'a> {
    /// WiredAttributes.IPAddress (param 0 → sub 0), if declaring a wired bearer.
    pub wired_ip_address: Option<&'a str>,
    /// WirelessAttributes (param 1), if declaring a wireless bearer.
    pub wireless: Option<WirelessAttributes<'a>>,
    /// Port (param 2) — REQUIRED, always emitted (see struct doc / #140).
    pub port: u32,
    /// DeviceIdentifier (param 3).
    pub device_identifier: Option<&'a str>,
    /// PublicKey (param 4).
    pub public_key: Option<&'a str>,
    /// SourceVersion (param 5).
    pub source_version: Option<&'a str>,
    /// CarPlaySDKVersion (param 6).
    pub car_play_sdk_version: Option<&'a str>,
    /// AssetInformation (param 7).
    pub asset: Option<AssetInformation<'a>>,
    /// SupportsMutualAuthentication (param 8).
    pub supports_mutual_authentication: Option<bool>,
}

impl CarPlayStartSession<'_> {
    /// Serialize to the `CarPlayStartSession` (0x4301) body. Params are emitted in ascending id
    /// order; absent options are skipped.
    pub fn build(&self) -> Vec<u8> {
        use start_session as p;
        let mut body = Tlv::new();

        if let Some(ip) = self.wired_ip_address {
            let mut g = Tlv::new();
            g.str(p::wired::IP_ADDRESS, ip); // sub 0
            body.bytes(p::WIRED_ATTRIBUTES, &g.0); // param 0
        }
        if let Some(w) = &self.wireless {
            let mut g = Tlv::new();
            g.str(p::wireless::WIFI_SSID, w.wifi_ssid); // sub 0
            g.str(p::wireless::PASSPHRASE, w.passphrase); // sub 1
            g.u8v(p::wireless::CHANNEL, w.channel); // sub 2
            g.str(p::wireless::IP_ADDRESS, w.ip_address); // sub 3
            if let Some(sec) = w.security_type {
                g.u8v(p::wireless::SECURITY_TYPE, sec); // sub 4 (enum → 1 byte)
            }
            body.bytes(p::WIRELESS_ATTRIBUTES, &g.0); // param 1
        }
        body.u32v(p::PORT, self.port); // param 2 — REQUIRED, always emitted
        if let Some(v) = self.device_identifier {
            body.str(p::DEVICE_IDENTIFIER, v); // param 3
        }
        if let Some(v) = self.public_key {
            body.str(p::PUBLIC_KEY, v); // param 4
        }
        if let Some(v) = self.source_version {
            body.str(p::SOURCE_VERSION, v); // param 5
        }
        if let Some(v) = self.car_play_sdk_version {
            body.str(p::CAR_PLAY_SDK_VERSION, v); // param 6
        }
        if let Some(a) = &self.asset {
            let mut g = Tlv::new();
            g.str(p::asset::ASSET_IDENTIFIER, a.asset_identifier); // sub 0
            g.i32v(p::asset::ASSET_VERSION, a.asset_version); // sub 1
            body.bytes(p::ASSET_INFORMATION, &g.0); // param 7
        }
        if let Some(b) = self.supports_mutual_authentication {
            body.boolv(p::SUPPORTS_MUTUAL_AUTHENTICATION, b); // param 8
        }
        body.0
    }
}

// ============================================================================================
// CarPlayAvailability (0x4300) PARSER.
// ============================================================================================

/// One CarPlay bearer's availability as reported by the device (`Available` + its transport id).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct BearerAvailability {
    /// The `Available` bool (sub 0). `None` if the device omitted it.
    pub available: Option<bool>,
    /// The transport identifier string (WiredAttributes.USBTransportIdentifier /
    /// WirelessAttributes.BluetoothTransportIdentifier). `None` for the wired/wireless groups if
    /// omitted; always `None` for the theme-assets group (which carries no identifier).
    pub transport_identifier: Option<String>,
}

/// Parsed `CarPlayAvailability` (0x4300) body. Each group is present only if the device sent it.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CarPlayAvailability {
    /// WiredAttributes (param 0).
    pub wired: Option<BearerAvailability>,
    /// WirelessAttributes (param 1).
    pub wireless: Option<BearerAvailability>,
    /// ThemeAssetsAttributes (param 2) — only an `Available` bool, no transport identifier.
    pub theme_assets: Option<BearerAvailability>,
    /// Every parameter Apple's table does not name, kept raw: `("3", value)` for a top-level
    /// param 3, `("2.1", value)` for sub-param 1 of group 2. Logged and reported, never acted on.
    pub unknown: Vec<(String, Vec<u8>)>,
}

fn hex(v: &[u8]) -> String {
    v.iter().map(|b| format!("{b:02x}")).collect()
}

/// Failure reason for `parse_carplay_availability`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ParseError {
    /// A TLV group's declared length is < 4 or overruns the buffer at the given offset.
    Truncated(usize),
}

/// Walk a flat TLV buffer (`[group_len BE16][pid BE16][value(group_len-4)]`…) yielding
/// `(param_id, value)` pairs. Returns `Err` on a malformed length.
fn walk_tlvs(buf: &[u8]) -> Result<Vec<(u16, &[u8])>, ParseError> {
    let mut out = Vec::new();
    let mut i = 0;
    while i + 4 <= buf.len() {
        let glen = u16::from_be_bytes([buf[i], buf[i + 1]]) as usize;
        let pid = u16::from_be_bytes([buf[i + 2], buf[i + 3]]);
        if glen < 4 || i + glen > buf.len() {
            return Err(ParseError::Truncated(i));
        }
        out.push((pid, &buf[i + 4..i + glen]));
        i += glen;
    }
    Ok(out)
}

/// Decode an iAP2 `bool` value (single byte, non-zero = true). Empty value decodes as `None`.
fn decode_bool(v: &[u8]) -> Option<bool> {
    v.first().map(|&b| b != 0)
}

/// Decode an iAP2 NUL-terminated `utf8` value into an owned `String` (lossy on invalid UTF-8),
/// stripping the trailing NUL if present.
fn decode_str(v: &[u8]) -> String {
    let end = v.iter().position(|&b| b == 0).unwrap_or(v.len());
    String::from_utf8_lossy(&v[..end]).into_owned()
}

/// Parse a `CarPlayAvailability` (0x4300) body. Unknown top-level params and unknown sub-params are
/// kept raw in `unknown` (forward-compatible); a malformed TLV length is a hard error.
pub fn parse_carplay_availability(body: &[u8]) -> Result<CarPlayAvailability, ParseError> {
    let mut out = CarPlayAvailability::default();
    for (pid, value) in walk_tlvs(body)? {
        match pid {
            availability::WIRED_ATTRIBUTES => {
                let mut b = BearerAvailability::default();
                for (sub, sv) in walk_tlvs(value)? {
                    match sub {
                        availability::wired::AVAILABLE => b.available = decode_bool(sv),
                        availability::wired::USB_TRANSPORT_IDENTIFIER => {
                            b.transport_identifier = Some(decode_str(sv))
                        }
                        _ => out.unknown.push((format!("{pid}.{sub}"), sv.to_vec())),
                    }
                }
                out.wired = Some(b);
            }
            availability::WIRELESS_ATTRIBUTES => {
                let mut b = BearerAvailability::default();
                for (sub, sv) in walk_tlvs(value)? {
                    match sub {
                        availability::wireless::AVAILABLE => b.available = decode_bool(sv),
                        availability::wireless::BLUETOOTH_TRANSPORT_IDENTIFIER => {
                            b.transport_identifier = Some(decode_str(sv))
                        }
                        _ => out.unknown.push((format!("{pid}.{sub}"), sv.to_vec())),
                    }
                }
                out.wireless = Some(b);
            }
            availability::THEME_ASSETS_ATTRIBUTES => {
                let mut b = BearerAvailability::default();
                for (sub, sv) in walk_tlvs(value)? {
                    if sub == availability::theme_assets::AVAILABLE {
                        b.available = decode_bool(sv);
                    } else {
                        out.unknown.push((format!("{pid}.{sub}"), sv.to_vec()));
                    }
                }
                out.theme_assets = Some(b);
            }
            _ => out.unknown.push((pid.to_string(), value.to_vec())),
        }
    }
    Ok(out)
}

// ============================================================================================
// Lever-driven session start: RX 0x4300 -> wait for a link-local address -> TX 0x4301.
// ============================================================================================

/// The AirPlay control listener port (`carplayd` binds `[::]:5000` on the box, on every
/// interface; `carplayd`'s `discovery::PORT` is pinned to this by a test there).
pub const AIRPLAY_CONTROL_PORT: u32 = 5000;
/// `/info` `sourceVersion` and Bonjour TXT `srcvers` of the box receiver (pinned by a `carplayd`
/// test).
pub const DEFAULT_SOURCE_VERSION: &str = "320.17";
/// The AirPlay device id `carplayd` advertises when `CARPLAY_DEVICE_ID` is unset (the wired arm).
pub const WIRED_DEVICE_ID_FALLBACK: &str = "AA:BB:CC:DD:EE:01";
/// The pairing identity (`pi`) `carplayd` advertises when `CARPLAY_PI` is unset (the wired arm).
pub const WIRED_PI_FALLBACK: &str = "dd52a0b0-5435-42ea-99dc-0a6b96bb433b";
/// Longest wait for the phone-facing NCM interface's link-local address (wired arm).
pub const WIRED_ADDRESS_WAIT: std::time::Duration = std::time::Duration::from_secs(5);
/// Longest wait for the access point and its link-local address (Bluetooth arm).
pub const WIRELESS_AP_WAIT: std::time::Duration = std::time::Duration::from_secs(30);
/// Interval between two address lookups while waiting.
const POLL_INTERVAL: std::time::Duration = std::time::Duration::from_millis(250);

/// The body of a control-session message payload `[40 40][total u16 BE][msg id u16 BE][body][cksum]`,
/// bounded by `total` so the trailing payload checksum byte is not part of it.
pub fn message_body(payload: &[u8]) -> &[u8] {
    if payload.len() < 6 {
        return &[];
    }
    let total = u16::from_be_bytes([payload[2], payload[3]]) as usize;
    payload.get(6..total.clamp(6, payload.len())).unwrap_or(&[])
}

/// Whether `s` is a link-local IPv6 address (`fe80::/10`) in text form without a zone index.
pub fn is_link_local_no_zone(s: &str) -> bool {
    s.parse::<std::net::Ipv6Addr>().map(|a| a.segments()[0] & 0xffc0 == 0xfe80).unwrap_or(false)
}

/// The link-local address of `iface` in `/proc/net/if_inet6` text (`<32 hex> <ifindex> <prefix>
/// <scope> <flags> <name>`), without a zone index. Tentative (`0x40`) and DAD-failed (`0x08`)
/// addresses are skipped.
pub fn link_local_in(if_inet6: &str, iface: &str) -> Option<String> {
    for line in if_inet6.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() != 6 || f[5] != iface || f[0].len() != 32 {
            continue;
        }
        let (Ok(scope), Ok(flags), Ok(raw)) =
            (u8::from_str_radix(f[3], 16), u8::from_str_radix(f[4], 16), u128::from_str_radix(f[0], 16))
        else {
            continue;
        };
        if scope != 0x20 || flags & (0x40 | 0x08) != 0 {
            continue;
        }
        let text = std::net::Ipv6Addr::from(raw).to_string();
        if is_link_local_no_zone(&text) {
            return Some(text);
        }
    }
    None
}

/// [`link_local_in`] on the live `/proc/net/if_inet6`.
pub fn link_local(iface: &str) -> Option<String> {
    link_local_in(&std::fs::read_to_string("/proc/net/if_inet6").ok()?, iface)
}

/// Which iAP2 link runs the flow.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartArm {
    /// `iap2d`, USB.
    Wired,
    /// `btd`, Bluetooth RFCOMM.
    Wireless,
}

impl StartArm {
    /// The `arm` value of the host records.
    pub fn name(self) -> &'static str {
        match self {
            StartArm::Wired => "usb",
            StartArm::Wireless => "bt",
        }
    }

    /// The wait bound for this arm's address.
    pub fn budget(self) -> std::time::Duration {
        match self {
            StartArm::Wired => WIRED_ADDRESS_WAIT,
            StartArm::Wireless => WIRELESS_AP_WAIT,
        }
    }
}

/// The bearer facts read on the box at send time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Bearer {
    /// Param 0: the link-local address of the box interface that faces the phone.
    Wired { ip: String },
    /// Param 1: the running access point and the link-local address of its interface.
    Wireless {
        ssid: String,
        passphrase: String,
        channel: u8,
        ip: String,
        /// `None` = sub 4 absent (WPA2 Personal).
        security_type: Option<u8>,
    },
}

impl Bearer {
    fn ip(&self) -> &str {
        match self {
            Bearer::Wired { ip } | Bearer::Wireless { ip, .. } => ip,
        }
    }
}

/// The receiver identity the phone is pointed at: the Bonjour `deviceid` and pairing id `pi`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceiverIdentity {
    pub device_identifier: String,
    pub pairing_id: String,
}

/// Every value of one `CarPlayStartSession` (0x4301).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StartSessionValues {
    pub bearer: Bearer,
    pub port: u32,
    pub device_identifier: String,
    pub public_key: String,
    pub source_version: String,
    pub sdk_version: Option<String>,
    pub asset: Option<(String, i32)>,
    pub mutual_auth: bool,
}

impl StartSessionValues {
    /// Policy values from the pushed lever / theme asset, box facts from `bearer` / `identity`.
    /// Params 6 and 7 only with a theme asset; param 8 only with `mutual_auth`; WirelessAttributes
    /// sub 4 only with `security_type`. `Err` = the reason nothing may be sent.
    ///
    /// With the lever's defaults the message carries the bearer group and params 2, 3, 4, 5 —
    /// the field set a shipping head unit sends (GM `GMCarPlay` `CarPlayStartSession.java`:
    /// PublicKey = its pairing identity, Port, SourceVersion, DeviceIdentifier, and the Wired or
    /// Wireless attributes; no param 6, 7 or 8). That reference always sets the wireless
    /// SecurityType; the other reference read (LIVI) omits it for WPA2.
    pub fn compose(
        lever: &crate::config::StartSessionLever,
        theme: Option<&crate::config::ThemeAsset>,
        mut bearer: Bearer,
        identity: &ReceiverIdentity,
    ) -> Result<Self, String> {
        if let Bearer::Wireless { security_type, .. } = &mut bearer {
            *security_type = lever.security_type;
        }
        if !is_link_local_no_zone(bearer.ip()) {
            return Err(format!("no address ({:?} is not a link-local IPv6 address without zone)", bearer.ip()));
        }
        if identity.device_identifier.is_empty() || identity.pairing_id.is_empty() {
            return Err("no receiver identity".to_string());
        }
        Ok(Self {
            bearer,
            port: AIRPLAY_CONTROL_PORT,
            device_identifier: identity.device_identifier.clone(),
            public_key: identity.pairing_id.clone(),
            source_version: lever.source_version.clone().unwrap_or_else(|| DEFAULT_SOURCE_VERSION.to_string()),
            sdk_version: theme.and_then(|t| lever.sdk_version.clone().or_else(|| t.sdk_version.clone())),
            asset: theme.map(|t| (t.identifier.clone(), t.version)),
            mutual_auth: lever.mutual_auth,
        })
    }

    /// The 0x4301 body.
    pub fn build(&self) -> Vec<u8> {
        let (wired_ip_address, wireless) = match &self.bearer {
            Bearer::Wired { ip } => (Some(ip.as_str()), None),
            Bearer::Wireless { ssid, passphrase, channel, ip, security_type } => (
                None,
                Some(WirelessAttributes {
                    wifi_ssid: ssid,
                    passphrase,
                    channel: *channel,
                    ip_address: ip,
                    security_type: *security_type,
                }),
            ),
        };
        CarPlayStartSession {
            wired_ip_address,
            wireless,
            port: self.port,
            device_identifier: Some(&self.device_identifier),
            public_key: Some(&self.public_key),
            source_version: Some(&self.source_version),
            car_play_sdk_version: self.sdk_version.as_deref(),
            asset: self
                .asset
                .as_ref()
                .map(|(id, v)| AssetInformation { asset_identifier: id, asset_version: *v }),
            supports_mutual_authentication: self.mutual_auth.then_some(true),
        }
        .build()
    }

    fn asset_text(&self) -> String {
        match &self.asset {
            Some((id, v)) => format!("{id}:{v}"),
            None => "-".to_string(),
        }
    }

    /// `TX 0x4301 CarPlayStartSession ip=… port=… device_id=… pk=… src=… asset=… (N B)`; `n` =
    /// body length. The passphrase is not logged.
    pub fn log_line(&self, n: usize) -> String {
        let mut extra = String::new();
        if let Bearer::Wireless { ssid, channel, security_type, .. } = &self.bearer {
            let sec = match security_type {
                Some(v) => v.to_string(),
                None => "-".to_string(),
            };
            extra.push_str(&format!(" ssid={ssid:?} ch={channel} sec={sec}"));
        }
        if let Some(sdk) = &self.sdk_version {
            extra.push_str(&format!(" sdk={sdk}"));
        }
        if self.mutual_auth {
            extra.push_str(" mutual_auth=1");
        }
        format!(
            "TX 0x4301 CarPlayStartSession ip={} port={} device_id={} pk={} src={} asset={}{extra} ({n} B)",
            self.bearer.ip(),
            self.port,
            self.device_identifier,
            self.public_key,
            self.source_version,
            self.asset_text(),
        )
    }

    /// `{"kind":"carPlayStartSession","arm":…,"sent":true,…}` for the host.
    pub fn record(&self, arm: StartArm, n: usize) -> String {
        use crate::metadata::esc;
        let mut j = format!(
            "{{\"kind\":\"carPlayStartSession\",\"arm\":\"{}\",\"sent\":true,\"ip\":\"{}\",\"port\":{},\"deviceId\":\"{}\",\"publicKey\":\"{}\",\"sourceVersion\":\"{}\",\"asset\":\"{}\",\"mutualAuth\":{},\"bytes\":{n}",
            arm.name(),
            esc(self.bearer.ip()),
            self.port,
            esc(&self.device_identifier),
            esc(&self.public_key),
            esc(&self.source_version),
            esc(&self.asset.as_ref().map(|(id, v)| format!("{id}:{v}")).unwrap_or_default()),
            self.mutual_auth,
        );
        if let Some(sdk) = &self.sdk_version {
            j.push_str(&format!(",\"sdkVersion\":\"{}\"", esc(sdk)));
        }
        if let Bearer::Wireless { ssid, channel, security_type, .. } = &self.bearer {
            j.push_str(&format!(",\"ssid\":\"{}\",\"channel\":{channel}", esc(ssid)));
            if let Some(sec) = security_type {
                j.push_str(&format!(",\"securityType\":{sec}"));
            }
        }
        j.push('}');
        j
    }
}

fn bearer_log(name: &str, b: &Option<BearerAvailability>) -> String {
    match b {
        None => format!("{name}{{-}}"),
        Some(b) => {
            let avail = match b.available {
                Some(true) => "1",
                Some(false) => "0",
                None => "-",
            };
            match &b.transport_identifier {
                Some(id) => format!("{name}{{available={avail} id={id:?}}}"),
                None => format!("{name}{{available={avail}}}"),
            }
        }
    }
}

fn bearer_json(b: &Option<BearerAvailability>) -> String {
    match b {
        None => "null".to_string(),
        Some(b) => {
            let mut j = String::from("{");
            if let Some(a) = b.available {
                j.push_str(&format!("\"available\":{a}"));
            }
            if let Some(id) = &b.transport_identifier {
                if j.len() > 1 {
                    j.push(',');
                }
                j.push_str(&format!("\"id\":\"{}\"", crate::metadata::esc(id)));
            }
            j.push('}');
            j
        }
    }
}

impl CarPlayAvailability {
    /// `RX 0x4300 CarPlayAvailability wired{…} wireless{…} (N B)`; `n` = body length. A
    /// ThemeAssetsAttributes group is appended when the phone sent one, and `unknown{id=hex …}`
    /// when it sent parameters Apple's table does not name.
    pub fn log_line(&self, n: usize) -> String {
        let theme = match &self.theme_assets {
            Some(_) => format!(" {}", bearer_log("themeAssets", &self.theme_assets)),
            None => String::new(),
        };
        let unknown = if self.unknown.is_empty() {
            String::new()
        } else {
            let items: Vec<String> = self.unknown.iter().map(|(id, v)| format!("{id}={}", hex(v))).collect();
            format!(" unknown{{{}}}", items.join(" "))
        };
        format!(
            "RX 0x4300 CarPlayAvailability {} {}{theme}{unknown} ({n} B)",
            bearer_log("wired", &self.wired),
            bearer_log("wireless", &self.wireless),
        )
    }

    /// `{"kind":"carPlayAvailability","arm":…,"wired":…,"wireless":…,"themeAssets":…,"bytes":N}`.
    pub fn record(&self, arm: StartArm, n: usize) -> String {
        let unknown = if self.unknown.is_empty() {
            String::new()
        } else {
            let items: Vec<String> = self.unknown.iter().map(|(id, v)| format!("\"{id}\":\"{}\"", hex(v))).collect();
            format!(",\"unknown\":{{{}}}", items.join(","))
        };
        format!(
            "{{\"kind\":\"carPlayAvailability\",\"arm\":\"{}\",\"wired\":{},\"wireless\":{},\"themeAssets\":{}{unknown},\"bytes\":{n}}}",
            arm.name(),
            bearer_json(&self.wired),
            bearer_json(&self.wireless),
            bearer_json(&self.theme_assets),
        )
    }
}

/// What a caller does after [`StartSessionFlow::on_availability`] / [`StartSessionFlow::poll`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FlowStep {
    /// Write `line` to the daemon log and emit `record` to the host. Nothing goes on the link.
    Report { line: String, record: String },
    /// Send `body` as 0x4301 on the control session, then log `line` and emit `record`.
    Send { body: Vec<u8>, line: String, record: String },
}

/// One link's RX 0x4300 -> TX 0x4301 sequence. Owns no I/O: the daemon feeds it the received body
/// and polls it from its read loop with a resolver for the bearer facts.
#[derive(Debug)]
pub struct StartSessionFlow {
    arm: StartArm,
    enabled: bool,
    lever: crate::config::StartSessionLever,
    theme: Option<crate::config::ThemeAsset>,
    identity: ReceiverIdentity,
    /// `(deadline, next lookup)` while a reply is owed.
    waiting: Option<(std::time::Instant, std::time::Instant)>,
}

impl StartSessionFlow {
    pub fn new(
        arm: StartArm,
        lever: crate::config::StartSessionLever,
        theme: Option<crate::config::ThemeAsset>,
        identity: ReceiverIdentity,
    ) -> Self {
        let enabled = match arm {
            StartArm::Wired => lever.wired,
            StartArm::Wireless => lever.wireless,
        };
        Self { arm, enabled, lever, theme, identity, waiting: None }
    }

    /// Whether this arm's lever is on: the Identify declares the pair and 0x4300 is answered.
    pub fn enabled(&self) -> bool {
        self.enabled
    }

    /// Whether the Identify transport component carries `TransportSupportsThemeAssets`: this
    /// arm's lever on and `theme_assets` pushed.
    pub fn declares_theme_assets(&self) -> bool {
        self.enabled && self.lever.theme_assets
    }

    /// Whether a reply is owed and [`Self::poll`] must be called.
    pub fn waiting(&self) -> bool {
        self.waiting.is_some()
    }

    /// The report for a 0x4301 that is not sent (also used by the daemon when its write fails).
    pub fn not_sent(&self, why: &str) -> FlowStep {
        FlowStep::Report {
            line: format!("0x4301 CarPlayStartSession not sent: {why}"),
            record: format!(
                "{{\"kind\":\"carPlayStartSession\",\"arm\":\"{}\",\"sent\":false,\"reason\":\"{}\"}}",
                self.arm.name(),
                crate::metadata::esc(why)
            ),
        }
    }

    /// A received 0x4300 body. Always reports the parsed fields; arms the reply when the lever
    /// is on and the phone does not report this arm's bearer unavailable.
    pub fn on_availability(&mut self, body: &[u8], now: std::time::Instant) -> Vec<FlowStep> {
        let parsed = match parse_carplay_availability(body) {
            Ok(p) => p,
            Err(e) => {
                self.waiting = None;
                return vec![FlowStep::Report {
                    line: format!("RX 0x4300 CarPlayAvailability undecodable: {e:?} ({} B)", body.len()),
                    record: format!(
                        "{{\"kind\":\"carPlayAvailability\",\"arm\":\"{}\",\"error\":\"undecodable\",\"bytes\":{}}}",
                        self.arm.name(),
                        body.len()
                    ),
                }];
            }
        };
        let mut out = vec![FlowStep::Report {
            line: parsed.log_line(body.len()),
            record: parsed.record(self.arm, body.len()),
        }];
        let group = match self.arm {
            StartArm::Wired => &parsed.wired,
            StartArm::Wireless => &parsed.wireless,
        };
        if !self.enabled {
            self.waiting = None;
        } else if group.as_ref().and_then(|g| g.available) == Some(false) {
            self.waiting = None;
            out.push(self.not_sent("the phone reports this bearer unavailable"));
        } else {
            self.waiting = Some((now + self.arm.budget(), now));
        }
        out
    }

    /// Look the bearer up when one is owed and due. `resolve` returns the bearer facts or the
    /// reason they are not available yet. `None` = nothing to do now.
    pub fn poll(
        &mut self,
        now: std::time::Instant,
        resolve: &mut dyn FnMut() -> Result<Bearer, String>,
    ) -> Option<FlowStep> {
        let (deadline, next) = self.waiting?;
        if now < next {
            return None;
        }
        let composed = resolve()
            .and_then(|b| StartSessionValues::compose(&self.lever, self.theme.as_ref(), b, &self.identity));
        let why = match composed {
            Ok(v) => {
                self.waiting = None;
                let body = v.build();
                let n = body.len();
                return Some(FlowStep::Send { line: v.log_line(n), record: v.record(self.arm, n), body });
            }
            Err(why) => why,
        };
        if now >= deadline {
            self.waiting = None;
            return Some(self.not_sent(&why));
        }
        self.waiting = Some((deadline, (now + POLL_INTERVAL).min(deadline)));
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn start_session_wireless_body_byte_layout() {
        let msg = CarPlayStartSession {
            wireless: Some(WirelessAttributes {
                wifi_ssid: "AP",
                passphrase: "pw",
                channel: 36,
                ip_address: "fe80::1",
                security_type: Some(start_session::wireless::SECURITY_TYPE_WPA3_PERSONAL_ONLY),
            }),
            port: 7000,
            device_identifier: Some("dev"),
            supports_mutual_authentication: Some(true),
            ..Default::default()
        };
        let body = msg.build();

        // Expected, param by param (ascending id).
        let mut exp = Vec::new();

        // param 1 WirelessAttributes group.
        let mut g = Vec::new();
        g.extend_from_slice(&[0x00, 0x07, 0x00, 0x00, b'A', b'P', 0x00]); // str(0,"AP")
        g.extend_from_slice(&[0x00, 0x07, 0x00, 0x01, b'p', b'w', 0x00]); // str(1,"pw")
        g.extend_from_slice(&[0x00, 0x05, 0x00, 0x02, 36]); // u8v(2,36)
        g.extend_from_slice(&[0x00, 0x0C, 0x00, 0x03]); // str(3,"fe80::1"): len 4+8=12
        g.extend_from_slice(b"fe80::1\0");
        g.extend_from_slice(&[0x00, 0x05, 0x00, 0x04, 0x04]); // u8v(4, WPA3 Only=4)
        exp.extend_from_slice(&[0x00, (4 + g.len()) as u8, 0x00, 0x01]); // group hdr, param 1
        exp.extend_from_slice(&g);

        // param 2 Port uint32 = 7000 (0x00001B58).
        exp.extend_from_slice(&[0x00, 0x08, 0x00, 0x02, 0x00, 0x00, 0x1B, 0x58]);
        // param 3 DeviceIdentifier "dev".
        exp.extend_from_slice(&[0x00, 0x08, 0x00, 0x03, b'd', b'e', b'v', 0x00]);
        // param 8 SupportsMutualAuthentication = true.
        exp.extend_from_slice(&[0x00, 0x05, 0x00, 0x08, 0x01]);

        assert_eq!(body, exp);
    }

    #[test]
    fn start_session_with_wired_and_asset_groups() {
        let msg = CarPlayStartSession {
            wired_ip_address: Some("fe80::2"),
            port: 7000,
            asset: Some(AssetInformation { asset_identifier: "a", asset_version: -1 }),
            ..Default::default()
        };
        let body = msg.build();

        let mut exp = Vec::new();
        // param 0 WiredAttributes { IPAddress "fe80::2" }.
        let mut g0 = Vec::new();
        g0.extend_from_slice(&[0x00, 0x0C, 0x00, 0x00]); // str(0,"fe80::2") len 12
        g0.extend_from_slice(b"fe80::2\0");
        exp.extend_from_slice(&[0x00, (4 + g0.len()) as u8, 0x00, 0x00]);
        exp.extend_from_slice(&g0);
        // param 2 Port uint32 = 7000 (0x00001B58) — REQUIRED, always emitted (#140/L5).
        exp.extend_from_slice(&[0x00, 0x08, 0x00, 0x02, 0x00, 0x00, 0x1B, 0x58]);
        // param 7 AssetInformation { AssetIdentifier "a", AssetVersion -1 }.
        let mut g7 = Vec::new();
        g7.extend_from_slice(&[0x00, 0x06, 0x00, 0x00, b'a', 0x00]); // str(0,"a") len 6
        g7.extend_from_slice(&[0x00, 0x08, 0x00, 0x01, 0xFF, 0xFF, 0xFF, 0xFF]); // i32(1,-1)
        exp.extend_from_slice(&[0x00, (4 + g7.len()) as u8, 0x00, 0x07]);
        exp.extend_from_slice(&g7);

        assert_eq!(body, exp);
    }

    #[test]
    fn availability_roundtrip_all_bearers() {
        // Hand-build a 0x4300 body: wired{available=true, usbId="USB0"},
        // wireless{available=false, btId="BT1"}, themeAssets{available=true}.
        let mut body = Tlv::new();
        {
            let mut g = Tlv::new();
            g.boolv(availability::wired::AVAILABLE, true);
            g.str(availability::wired::USB_TRANSPORT_IDENTIFIER, "USB0");
            body.bytes(availability::WIRED_ATTRIBUTES, &g.0);
        }
        {
            let mut g = Tlv::new();
            g.boolv(availability::wireless::AVAILABLE, false);
            g.str(availability::wireless::BLUETOOTH_TRANSPORT_IDENTIFIER, "BT1");
            body.bytes(availability::WIRELESS_ATTRIBUTES, &g.0);
        }
        {
            let mut g = Tlv::new();
            g.boolv(availability::theme_assets::AVAILABLE, true);
            body.bytes(availability::THEME_ASSETS_ATTRIBUTES, &g.0);
        }

        let parsed = parse_carplay_availability(&body.0).expect("well-formed body parses");
        assert_eq!(
            parsed.wired,
            Some(BearerAvailability {
                available: Some(true),
                transport_identifier: Some("USB0".to_string()),
            })
        );
        assert_eq!(
            parsed.wireless,
            Some(BearerAvailability {
                available: Some(false),
                transport_identifier: Some("BT1".to_string()),
            })
        );
        assert_eq!(
            parsed.theme_assets,
            Some(BearerAvailability { available: Some(true), transport_identifier: None })
        );
    }

    #[test]
    fn availability_absent_groups_are_none() {
        // Only the wireless group present.
        let mut body = Tlv::new();
        let mut g = Tlv::new();
        g.boolv(availability::wireless::AVAILABLE, true);
        body.bytes(availability::WIRELESS_ATTRIBUTES, &g.0);

        let parsed = parse_carplay_availability(&body.0).unwrap();
        assert!(parsed.wired.is_none());
        assert!(parsed.theme_assets.is_none());
        assert_eq!(parsed.wireless.unwrap().available, Some(true));
    }

    #[test]
    fn availability_truncated_length_is_error() {
        // group_len says 0x0020 but only a few bytes follow.
        let bad = [0x00, 0x20, 0x00, 0x00, 0x01];
        assert!(matches!(
            parse_carplay_availability(&bad),
            Err(ParseError::Truncated(0))
        ));
    }

    #[test]
    fn availability_ignores_unknown_params() {
        let mut body = Tlv::new();
        body.u16v(0x00FF, 0x1234); // unknown top-level param
        let parsed = parse_carplay_availability(&body.0).unwrap();
        assert_eq!(
            parsed,
            CarPlayAvailability { unknown: vec![("255".to_string(), vec![0x12, 0x34])], ..Default::default() }
        );
    }

    #[test]
    fn availability_unknown_params_are_kept_raw_and_logged() {
        // themeAssets{available=1, unknown sub 1}, wired{available=1, unknown sub 7}, unknown group 3.
        let mut body = Tlv::new();
        {
            let mut g = Tlv::new();
            g.boolv(availability::wired::AVAILABLE, true);
            g.u16v(7, 0xBEEF);
            body.bytes(availability::WIRED_ATTRIBUTES, &g.0);
        }
        {
            let mut g = Tlv::new();
            g.boolv(availability::theme_assets::AVAILABLE, true);
            g.str(1, "x");
            body.bytes(availability::THEME_ASSETS_ATTRIBUTES, &g.0);
        }
        body.bytes(3, &[0x00, 0x05, 0x00, 0x00, 0x01]);
        let a = parse_carplay_availability(&body.0).unwrap();
        assert_eq!(a.wired.as_ref().unwrap().available, Some(true));
        assert_eq!(a.theme_assets.as_ref().unwrap().available, Some(true));
        assert_eq!(
            a.unknown,
            vec![
                ("0.7".to_string(), vec![0xBE, 0xEF]),
                ("2.1".to_string(), vec![b'x', 0]),
                ("3".to_string(), vec![0x00, 0x05, 0x00, 0x00, 0x01]),
            ]
        );
        let n = body.0.len();
        assert_eq!(
            a.log_line(n),
            format!(
                "RX 0x4300 CarPlayAvailability wired{{available=1}} wireless{{-}} themeAssets{{available=1}} \
                 unknown{{0.7=beef 2.1=7800 3=0005000001}} ({n} B)"
            )
        );
        assert!(a
            .record(StartArm::Wireless, n)
            .contains(",\"themeAssets\":{\"available\":true},\"unknown\":{\"0.7\":\"beef\",\"2.1\":\"7800\",\"3\":\"0005000001\"},\"bytes\":"));
    }

    // ---- lever-driven flow (RX 0x4300 -> TX 0x4301) ----

    use crate::config::{StartSessionLever, ThemeAsset};
    use std::time::{Duration, Instant};

    const PI: &str = "dd52a0b0-5435-42ea-99dc-0a6b96bb433b";
    const DEVICE_ID: &str = "AA:BB:CC:DD:EE:01";

    fn identity() -> ReceiverIdentity {
        ReceiverIdentity { device_identifier: DEVICE_ID.into(), pairing_id: PI.into() }
    }

    fn tlv_str(pid: u16, s: &str) -> Vec<u8> {
        let mut v = ((4 + s.len() + 1) as u16).to_be_bytes().to_vec();
        v.extend_from_slice(&pid.to_be_bytes());
        v.extend_from_slice(s.as_bytes());
        v.push(0);
        v
    }

    fn tlv_group(pid: u16, inner: &[u8]) -> Vec<u8> {
        let mut v = ((4 + inner.len()) as u16).to_be_bytes().to_vec();
        v.extend_from_slice(&pid.to_be_bytes());
        v.extend_from_slice(inner);
        v
    }

    fn wired_lever() -> StartSessionLever {
        StartSessionLever { wired: true, ..Default::default() }
    }

    fn wired_bearer() -> Bearer {
        Bearer::Wired { ip: "fe80::a8bb:ccff:fedd:ee02".into() }
    }

    fn wpa2_bearer() -> Bearer {
        Bearer::Wireless {
            ssid: "CarLink-b0df".into(),
            passphrase: "12345678".into(),
            channel: 36,
            ip: "fe80::1234:56ff:fe78:9abc".into(),
            security_type: None,
        }
    }

    fn theme() -> ThemeAsset {
        ThemeAsset { identifier: "44C9FA31EC".into(), version: 985, sdk_version: Some("19.0".into()) }
    }

    /// The recorded wired 0x4300 (device record, 2026-07-02): the logged byte layout
    /// `40 40 004b 4300 | 0026 0000{0005 0000 01 | 001d 0001 <id\0>} | 001f 0001{0005 0000 01 |
    /// 0016 0001 <mac\0>}`. Its header total is 0x4b = 75; the logged "76 B" is that message plus
    /// the link payload checksum byte.
    fn recorded_availability_payload() -> Vec<u8> {
        let mut wired = vec![0x00, 0x05, 0x00, 0x00, 0x01];
        wired.extend_from_slice(&tlv_str(1, "000081500001343C2EC0401C"));
        let mut wireless = vec![0x00, 0x05, 0x00, 0x00, 0x01];
        wireless.extend_from_slice(&tlv_str(1, "64:31:35:8c:29:69"));
        let mut p = vec![0x40, 0x40, 0x00, 0x4b, 0x43, 0x00];
        p.extend_from_slice(&tlv_group(0, &wired));
        p.extend_from_slice(&tlv_group(1, &wireless));
        assert_eq!(&p[6..10], &[0x00, 0x26, 0x00, 0x00], "wired group header as logged");
        assert_eq!(&p[15..19], &[0x00, 0x1d, 0x00, 0x01], "usb transport identifier header as logged");
        assert_eq!(&p[44..48], &[0x00, 0x1f, 0x00, 0x01], "wireless group header as logged");
        assert_eq!(&p[53..57], &[0x00, 0x16, 0x00, 0x01], "bt transport identifier header as logged");
        assert_eq!(p.len(), 0x4b);
        p.push(0x5a); // link payload checksum byte (value not recorded)
        assert_eq!(p.len(), 76);
        p
    }

    #[test]
    fn recorded_wired_availability_parses() {
        let payload = recorded_availability_payload();
        let body = message_body(&payload);
        assert_eq!(body.len(), 69, "the checksum byte is not part of the body");
        let a = parse_carplay_availability(body).unwrap();
        assert_eq!(
            a,
            CarPlayAvailability {
                wired: Some(BearerAvailability {
                    available: Some(true),
                    transport_identifier: Some("000081500001343C2EC0401C".into()),
                }),
                wireless: Some(BearerAvailability {
                    available: Some(true),
                    transport_identifier: Some("64:31:35:8c:29:69".into()),
                }),
                theme_assets: None,
                unknown: vec![],
            }
        );
        assert_eq!(
            a.log_line(body.len()),
            "RX 0x4300 CarPlayAvailability wired{available=1 id=\"000081500001343C2EC0401C\"} \
             wireless{available=1 id=\"64:31:35:8c:29:69\"} (69 B)"
        );
        assert_eq!(
            a.record(StartArm::Wired, body.len()),
            "{\"kind\":\"carPlayAvailability\",\"arm\":\"usb\",\"wired\":{\"available\":true,\"id\":\"000081500001343C2EC0401C\"},\
             \"wireless\":{\"available\":true,\"id\":\"64:31:35:8c:29:69\"},\"themeAssets\":null,\"bytes\":69}"
        );
    }

    #[test]
    fn message_body_is_bounded_by_the_header_total() {
        assert_eq!(message_body(&[0x40, 0x40, 0x00, 0x06, 0x43, 0x00, 0x99]), &[] as &[u8]);
        assert_eq!(message_body(&[0x40, 0x40]), &[] as &[u8]);
        // A total beyond the buffer is clamped; one below the header is empty.
        assert_eq!(message_body(&[0x40, 0x40, 0x00, 0x40, 0x43, 0x00, 1, 2]), &[1, 2]);
        assert_eq!(message_body(&[0x40, 0x40, 0x00, 0x02, 0x43, 0x00, 1, 2]), &[] as &[u8]);
    }

    #[test]
    fn availability_theme_assets_group_is_logged_when_present() {
        let mut body = tlv_group(1, &[0x00, 0x05, 0x00, 0x00, 0x00]);
        body.extend_from_slice(&tlv_group(2, &[0x00, 0x05, 0x00, 0x00, 0x01]));
        let a = parse_carplay_availability(&body).unwrap();
        assert_eq!(
            a.log_line(body.len()),
            "RX 0x4300 CarPlayAvailability wired{-} wireless{available=0} themeAssets{available=1} (18 B)"
        );
    }

    /// E2: wired body, one assertion per field.
    #[test]
    fn wired_start_session_bytes_per_field() {
        let v = StartSessionValues::compose(&wired_lever(), None, wired_bearer(), &identity()).unwrap();
        let body = v.build();
        let params = walk_tlvs(&body).unwrap();
        assert_eq!(params.iter().map(|(id, _)| *id).collect::<Vec<_>>(), vec![0, 2, 3, 4, 5], "no 1, 6, 7, 8");
        // 0 WiredAttributes { 0 IPAddress utf8 }.
        assert_eq!(params[0].1, tlv_str(0, "fe80::a8bb:ccff:fedd:ee02").as_slice());
        // 2 Port uint32 = 5000.
        assert_eq!(params[1].1, &[0x00, 0x00, 0x13, 0x88]);
        // 3 DeviceIdentifier = the Bonjour deviceid string.
        assert_eq!(params[2].1, b"AA:BB:CC:DD:EE:01\0");
        // 4 PublicKey = the pairing-id UUID as NUL-terminated utf8 (37 bytes), not 32 raw bytes.
        assert_eq!(params[3].1, b"dd52a0b0-5435-42ea-99dc-0a6b96bb433b\0");
        assert_eq!(params[3].1.len(), 37);
        // 5 SourceVersion = /info sourceVersion.
        assert_eq!(params[4].1, b"320.17\0");

        let mut exp = tlv_group(0, &tlv_str(0, "fe80::a8bb:ccff:fedd:ee02"));
        exp.extend_from_slice(&[0x00, 0x08, 0x00, 0x02, 0x00, 0x00, 0x13, 0x88]);
        exp.extend_from_slice(&tlv_str(3, DEVICE_ID));
        exp.extend_from_slice(&tlv_str(4, PI));
        exp.extend_from_slice(&tlv_str(5, "320.17"));
        assert_eq!(body, exp);
        assert_eq!(body.len(), 116);
        assert_eq!(
            v.log_line(body.len()),
            "TX 0x4301 CarPlayStartSession ip=fe80::a8bb:ccff:fedd:ee02 port=5000 device_id=AA:BB:CC:DD:EE:01 \
             pk=dd52a0b0-5435-42ea-99dc-0a6b96bb433b src=320.17 asset=- (116 B)"
        );
        assert_eq!(
            v.record(StartArm::Wired, body.len()),
            "{\"kind\":\"carPlayStartSession\",\"arm\":\"usb\",\"sent\":true,\"ip\":\"fe80::a8bb:ccff:fedd:ee02\",\"port\":5000,\
             \"deviceId\":\"AA:BB:CC:DD:EE:01\",\"publicKey\":\"dd52a0b0-5435-42ea-99dc-0a6b96bb433b\",\
             \"sourceVersion\":\"320.17\",\"asset\":\"\",\"mutualAuth\":false,\"bytes\":116}"
        );
    }

    /// E7: wireless body; sub 4 absent for WPA2, present for a WPA3 value.
    #[test]
    fn wireless_start_session_bytes_per_field() {
        let lever = StartSessionLever { wireless: true, ..Default::default() };
        let v = StartSessionValues::compose(&lever, None, wpa2_bearer(), &identity()).unwrap();
        let body = v.build();
        let params = walk_tlvs(&body).unwrap();
        assert_eq!(params.iter().map(|(id, _)| *id).collect::<Vec<_>>(), vec![1, 2, 3, 4, 5], "no 0, 6, 7, 8");
        let subs = walk_tlvs(params[0].1).unwrap();
        assert_eq!(subs.iter().map(|(id, _)| *id).collect::<Vec<_>>(), vec![0, 1, 2, 3], "sub 4 absent for WPA2");
        assert_eq!(subs[0].1, b"CarLink-b0df\0");
        assert_eq!(subs[1].1, b"12345678\0");
        assert_eq!(subs[2].1, &[36], "channel is one byte");
        assert_eq!(subs[3].1, b"fe80::1234:56ff:fe78:9abc\0");
        assert_eq!(params[1].1, &[0x00, 0x00, 0x13, 0x88]);
        let line = v.log_line(body.len());
        assert!(line.starts_with("TX 0x4301 CarPlayStartSession ip=fe80::1234:56ff:fe78:9abc port=5000 "), "{line}");
        assert!(line.contains(" ssid=\"CarLink-b0df\" ch=36 sec=- "), "{line}");
        assert!(!line.contains("12345678") && !v.record(StartArm::Wireless, 1).contains("12345678"), "passphrase is not reported");

        // The pushed `security_type` is sub 4, whatever its value (2 = the GM head unit's WPA2 value).
        for sec in [2u8, start_session::wireless::SECURITY_TYPE_WPA3_PERSONAL_TRANSITION] {
            let lever = StartSessionLever { wireless: true, security_type: Some(sec), ..Default::default() };
            let v3 = StartSessionValues::compose(&lever, None, wpa2_bearer(), &identity()).unwrap();
            let body3 = v3.build();
            let subs3 = walk_tlvs(walk_tlvs(&body3).unwrap()[0].1).unwrap();
            assert_eq!(subs3.last().unwrap(), &(4u16, &[sec][..]));
            assert_eq!(body3.len(), body.len() + 5);
            assert!(v3.log_line(1).contains(&format!(" sec={sec} ")));
        }
        // It does not reach a wired message.
        let wired = StartSessionLever { wired: true, security_type: Some(2), ..Default::default() };
        assert_eq!(
            StartSessionValues::compose(&wired, None, wired_bearer(), &identity()).unwrap().build(),
            StartSessionValues::compose(&wired_lever(), None, wired_bearer(), &identity()).unwrap().build()
        );
    }

    #[test]
    fn params_6_7_only_with_a_theme_asset_and_8_only_with_the_lever() {
        let base = StartSessionValues::compose(&wired_lever(), None, wired_bearer(), &identity()).unwrap().build();

        // sdk_version in the lever without a theme asset: no param 6.
        let sdk_only = StartSessionLever { wired: true, sdk_version: Some("19.0".into()), ..Default::default() };
        assert_eq!(StartSessionValues::compose(&sdk_only, None, wired_bearer(), &identity()).unwrap().build(), base);

        // Theme asset: 6 (the asset's sdk version) and 7 {0 utf8, 1 int32}; no 8.
        let t = theme();
        let with_theme = StartSessionValues::compose(&wired_lever(), Some(&t), wired_bearer(), &identity()).unwrap();
        let mut exp = base.clone();
        exp.extend_from_slice(&tlv_str(6, "19.0"));
        let mut g7 = tlv_str(0, "44C9FA31EC");
        g7.extend_from_slice(&[0x00, 0x08, 0x00, 0x01, 0x00, 0x00, 0x03, 0xD9]);
        exp.extend_from_slice(&tlv_group(7, &g7));
        assert_eq!(with_theme.build(), exp);
        assert!(with_theme.log_line(1).contains(" asset=44C9FA31EC:985 sdk=19.0 "));

        // The lever's sdk_version overrides the theme asset's.
        let over = StartSessionLever { wired: true, sdk_version: Some("20.1".into()), ..Default::default() };
        let b = StartSessionValues::compose(&over, Some(&t), wired_bearer(), &identity()).unwrap().build();
        assert!(b.windows(9).any(|w| w == tlv_str(6, "20.1").as_slice()));

        // A theme asset without an sdk version: 7 without 6.
        let bare = ThemeAsset { sdk_version: None, ..theme() };
        let b = StartSessionValues::compose(&wired_lever(), Some(&bare), wired_bearer(), &identity()).unwrap().build();
        assert_eq!(walk_tlvs(&b).unwrap().iter().map(|(id, _)| *id).collect::<Vec<_>>(), vec![0, 2, 3, 4, 5, 7]);

        // mutual_auth: param 8 = true appended, nothing else changes.
        let mutual = StartSessionLever { wired: true, mutual_auth: true, ..Default::default() };
        let mut exp = base.clone();
        exp.extend_from_slice(&[0x00, 0x05, 0x00, 0x08, 0x01]);
        assert_eq!(StartSessionValues::compose(&mutual, None, wired_bearer(), &identity()).unwrap().build(), exp);

        // source_version override replaces param 5 only.
        let src = StartSessionLever { wired: true, source_version: Some("950.7.1".into()), ..Default::default() };
        let b = StartSessionValues::compose(&src, None, wired_bearer(), &identity()).unwrap().build();
        assert_eq!(walk_tlvs(&b).unwrap()[4], (5u16, &b"950.7.1\0"[..]));
        assert_eq!(&b[..b.len() - 12], &base[..base.len() - 11]);
    }

    #[test]
    fn compose_refuses_anything_but_a_zoneless_link_local_address() {
        for bad in ["", "fe80::1%ncm0", "192.168.43.1", "2001:db8::1", "::1", "fe80", "fec0::1"] {
            let r = StartSessionValues::compose(&wired_lever(), None, Bearer::Wired { ip: bad.into() }, &identity());
            assert!(r.as_ref().is_err_and(|e| e.starts_with("no address")), "{bad:?}: {r:?}");
        }
        assert!(is_link_local_no_zone("fe80::1") && is_link_local_no_zone("febf::1"));
        let no_id = ReceiverIdentity { device_identifier: String::new(), pairing_id: PI.into() };
        assert_eq!(
            StartSessionValues::compose(&wired_lever(), None, wired_bearer(), &no_id).unwrap_err(),
            "no receiver identity"
        );
    }

    #[test]
    fn link_local_is_read_from_if_inet6_text() {
        let text = "\
00000000000000000000000000000001 01 80 10 80       lo
fe80000000000000a8bbccfffeddee02 05 40 20 80     ncm0
20010db8000000000000000000000001 05 40 00 80     ncm0
fe800000000000001234567890abcdef 03 40 20 c0    wlan0
fe80000000000000000000000000beef 04 40 20 08    mlan0
";
        assert_eq!(link_local_in(text, "ncm0").as_deref(), Some("fe80::a8bb:ccff:fedd:ee02"));
        assert_eq!(link_local_in(text, "wlan0"), None, "a tentative address is not used");
        assert_eq!(link_local_in(text, "mlan0"), None, "a DAD-failed address is not used");
        assert_eq!(link_local_in(text, "ncm1"), None);
        assert_eq!(link_local_in(text, "lo"), None);
        assert_eq!(link_local_in("garbage\n", "ncm0"), None);
    }

    fn body_4300() -> Vec<u8> {
        message_body(&recorded_availability_payload()).to_vec()
    }

    #[test]
    fn flow_lever_off_reports_and_never_sends() {
        let now = Instant::now();
        for arm in [StartArm::Wired, StartArm::Wireless] {
            let mut f = StartSessionFlow::new(arm, StartSessionLever::default(), Some(theme()), identity());
            assert!(!f.enabled());
            let steps = f.on_availability(&body_4300(), now);
            assert_eq!(steps.len(), 1);
            assert!(matches!(&steps[0], FlowStep::Report { line, .. } if line.starts_with("RX 0x4300 CarPlayAvailability wired{")));
            assert!(!f.waiting());
            let mut calls = 0;
            let mut resolve = || -> Result<Bearer, String> {
                calls += 1;
                Ok(wired_bearer())
            };
            assert_eq!(f.poll(now + Duration::from_secs(60), &mut resolve), None);
            assert_eq!(calls, 0, "the bearer is not even looked up");
        }
        // One arm's lever does not turn the other on.
        assert!(!StartSessionFlow::new(StartArm::Wireless, wired_lever(), None, identity()).enabled());
    }

    #[test]
    fn flow_no_address_is_never_sent() {
        let t0 = Instant::now();
        let mut f = StartSessionFlow::new(StartArm::Wired, wired_lever(), None, identity());
        assert!(f.enabled());
        f.on_availability(&body_4300(), t0);
        assert!(f.waiting());
        let mut lookups = 0;
        let mut resolve = || -> Result<Bearer, String> {
            lookups += 1;
            Err("no address (no link-local address on \"ncm0\")".to_string())
        };
        let mut ms = 0u64;
        while ms < 5000 {
            assert_eq!(f.poll(t0 + Duration::from_millis(ms), &mut resolve), None, "{ms} ms");
            ms += 50;
        }
        let step = f.poll(t0 + WIRED_ADDRESS_WAIT, &mut resolve).expect("the wait is bounded");
        assert_eq!(
            step,
            FlowStep::Report {
                line: "0x4301 CarPlayStartSession not sent: no address (no link-local address on \"ncm0\")".into(),
                record: "{\"kind\":\"carPlayStartSession\",\"arm\":\"usb\",\"sent\":false,\
                         \"reason\":\"no address (no link-local address on \\\"ncm0\\\")\"}"
                    .into(),
            }
        );
        assert!(!f.waiting());
        assert_eq!(f.poll(t0 + Duration::from_secs(9), &mut resolve), None);
        assert!((20..=22).contains(&lookups), "lookups are spaced 250 ms apart: {lookups}");

        // An address that is not a zoneless link-local one is the same as none.
        let mut f = StartSessionFlow::new(StartArm::Wired, wired_lever(), None, identity());
        f.on_availability(&body_4300(), t0);
        let mut bad = || -> Result<Bearer, String> { Ok(Bearer::Wired { ip: "fe80::1%ncm0".into() }) };
        assert_eq!(f.poll(t0, &mut bad), None);
        let step = f.poll(t0 + WIRED_ADDRESS_WAIT, &mut bad).unwrap();
        assert!(matches!(&step, FlowStep::Report { line, .. } if line.starts_with("0x4301 CarPlayStartSession not sent: no address")));
    }

    #[test]
    fn flow_sends_once_the_address_appears() {
        let t0 = Instant::now();
        let mut f = StartSessionFlow::new(StartArm::Wired, wired_lever(), None, identity());
        f.on_availability(&body_4300(), t0);
        assert_eq!(f.poll(t0, &mut || Err("no address".into())), None);
        // Inside the 250 ms spacing nothing is looked up.
        assert_eq!(f.poll(t0 + Duration::from_millis(100), &mut || Ok(wired_bearer())), None);
        let step = f.poll(t0 + Duration::from_millis(1200), &mut || Ok(wired_bearer())).unwrap();
        let expect = StartSessionValues::compose(&wired_lever(), None, wired_bearer(), &identity()).unwrap();
        match step {
            FlowStep::Send { body, line, record } => {
                assert_eq!(body, expect.build());
                assert_eq!(line, expect.log_line(body.len()));
                assert_eq!(record, expect.record(StartArm::Wired, body.len()));
            }
            other => panic!("{other:?}"),
        }
        assert!(!f.waiting(), "one 0x4301 per 0x4300");
        assert_eq!(f.poll(t0 + Duration::from_secs(2), &mut || Ok(wired_bearer())), None);
        // A second 0x4300 is answered again.
        f.on_availability(&body_4300(), t0 + Duration::from_secs(3));
        assert!(matches!(f.poll(t0 + Duration::from_secs(3), &mut || Ok(wired_bearer())), Some(FlowStep::Send { .. })));
    }

    #[test]
    fn flow_wireless_waits_up_to_30_s_and_uses_wireless_attributes() {
        let t0 = Instant::now();
        let lever = StartSessionLever { wireless: true, ..Default::default() };
        let mut f = StartSessionFlow::new(StartArm::Wireless, lever.clone(), None, identity());
        f.on_availability(&body_4300(), t0);
        assert_eq!(f.poll(t0 + Duration::from_secs(29), &mut || Err("no address (access point down)".into())), None);
        match f.poll(t0 + Duration::from_millis(29_500), &mut || Ok(wpa2_bearer())).unwrap() {
            FlowStep::Send { body, record, .. } => {
                assert_eq!(walk_tlvs(&body).unwrap()[0].0, start_session::WIRELESS_ATTRIBUTES);
                assert!(record.contains("\"arm\":\"bt\"") && record.contains("\"ssid\":\"CarLink-b0df\",\"channel\":36}"), "{record}");
            }
            other => panic!("{other:?}"),
        }
        f.on_availability(&body_4300(), t0);
        assert_eq!(f.poll(t0, &mut || Err("no address (access point down)".into())), None);
        assert!(matches!(
            f.poll(t0 + WIRELESS_AP_WAIT, &mut || Err("no address (access point down)".into())),
            Some(FlowStep::Report { line, .. }) if line == "0x4301 CarPlayStartSession not sent: no address (access point down)"
        ));
    }

    #[test]
    fn flow_does_not_answer_a_bearer_the_phone_reports_unavailable_or_an_undecodable_body() {
        let t0 = Instant::now();
        let mut f = StartSessionFlow::new(StartArm::Wired, wired_lever(), None, identity());
        let body = tlv_group(0, &[0x00, 0x05, 0x00, 0x00, 0x00]);
        let steps = f.on_availability(&body, t0);
        assert_eq!(steps.len(), 2);
        assert!(matches!(&steps[1], FlowStep::Report { line, .. }
            if line == "0x4301 CarPlayStartSession not sent: the phone reports this bearer unavailable"));
        assert!(!f.waiting());

        let steps = f.on_availability(&[0x00, 0x20, 0x00, 0x00, 0x01], t0);
        assert!(matches!(&steps[..], [FlowStep::Report { line, .. }] if line.starts_with("RX 0x4300 CarPlayAvailability undecodable")));
        assert!(!f.waiting());

        // A 0x4300 without this arm's group is answered (the phone asked; nothing says unavailable).
        let only_wireless = tlv_group(1, &[0x00, 0x05, 0x00, 0x00, 0x01]);
        f.on_availability(&only_wireless, t0);
        assert!(f.waiting());
    }
}

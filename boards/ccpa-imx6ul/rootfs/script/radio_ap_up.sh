#!/bin/sh
########################
# radio_ap_up.sh - the OWNED SoftAP layer. Chipset-neutral by construction: it loads no driver,
# names no module, reads no firmware tree. It configures hostapd + udhcpd on whatever interface
# the seam hands it, and returns only once the AP is actually up.
#
# WHY THIS FILE EXISTS UNDER THIS NAME. Every CCPA already ships a VENDOR file at
# /script/start_bluetooth_wifi.sh, so testing that path for existence proves the file is there,
# not that it is ours - and running the vendor copy on a stripped box is destructive:
#
#   * it reads config through `riddleBoxCfg`, which the OCBM base install removes, and the calls
#     are NOT existence-guarded. With it gone `passwd` comes back empty and the script seds an
#     EMPTY wpa_passphrase into /etc/hostapd.conf. That is persistent, on flash, and hostapd
#     refuses to start with a zero-length WPA passphrase - so the AP is broken for every future
#     bring-up, not just this one.
#   * its WLANIP default is 192.168.50.2 - the box's OWN NCM address - and it then repoints the
#     DHCP pool at 192.168.50.100-200, which is the pool the NCM link is handing out. On a unit
#     with no UART that is the control channel you are standing on.
#   * its teardown (`close_bluetooth_wifi.sh`) does `EnsureProcessKill udhcpd`, a killall that
#     takes the NCM DHCP server down with it.
#
# An unambiguous name is the guard. radio_hal.sh calls THIS path and explicitly refuses to fall
# back to the vendor one. Do not "simplify" that by pointing the seam at start_bluetooth_wifi.sh.
#
# WHAT IS CHIPSET-NEUTRAL HERE. The interface name arrives in RADIO_WLAN_IF (radio_hal.sh
# enumerates it - it is an insmod parameter, not a constant: Realtek if2name=sta0, Broadcom
# iface_name=sta, and on Broadcom wlan0 does not exist until something creates it on top of
# sta0). The device-unique SSID is derived from that interface's own MAC in sysfs rather than
# from the vendor's `set_wifi_mac` output, so no vendor helper is required.
#
# USAGE  RADIO_WLAN_IF=<iface> sh radio_ap_up.sh [AP]
# EXIT   0 AP converged   1 failed to converge
########################
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/tmp/bin:$PATH
L="[radio_ap_up]"

vht20_event() {
  _event="[radio_profile] event=$1 name=ccpa-rtl8822cs-vht20 reason=$2"
  echo "$_event"
  (echo "$_event" >> /tmp/box.log) 2>/dev/null || :
}

vht20_phy_channel() {
  # Exit 2 only for a VHT-capable channel blocked solely by a no-IR rule.
  LC_ALL=C iw phy "$1" info 2>/dev/null | LC_ALL=C awk -v freq="$_freq" -v ch="$ch" '
    $1 == "Band" { vht=0 }
    /VHT Capabilities/ { vht=1 }
    $1 == "*" && $2 == freq && $3 == "MHz" && $4 == "[" ch "]" {
      flags=tolower($0)
      status=1
      if (vht && flags !~ /(disabled|radar detection|indoor only|no ibss|no 20 mhz|no ofdm)/)
        status=(flags ~ /(no ir|passive scan)/) ? 2 : 0
      found=1
    }
    END { exit (found ? status : 1) }
  '
}

vht20_global_country() {
  LC_ALL=C iw reg get 2>/dev/null | LC_ALL=C awk '
    /^global$/ { global=1; next }
    /^phy#/ { global=0 }
    global && $1 == "country" { sub(/:$/, "", $2); print $2; exit }
  '
}

vht20_channel_ready() {
  vht20_phy_channel "$1"
  case $? in 0) return 0 ;; 2) ;; *) return 1 ;; esac

  # On a cold boot, request the same country hostapd would apply before checking channels.
  _configured_country=$(LC_ALL=C awk '
    /^country_code=/ { country=substr($0, 14) }
    END { if (country ~ /^[A-Z][A-Z]$/) print country }
  ' /etc/hostapd.conf)
  [ -n "$_configured_country" ] && [ "$(vht20_global_country)" = 00 ] || return 1
  LC_ALL=C iw reg set "$_configured_country" >/dev/null 2>&1 || return 1
  vht20_event profile_wait regdomain_requested

  _reg_wait=0
  while [ "$_reg_wait" -lt 10 ]; do
    sleep 0.2
    [ "$(vht20_global_country)" = "$_configured_country" ] && vht20_phy_channel "$1" && return 0
    _reg_wait=$((_reg_wait + 1))
  done
  return 1
}

vht20_config() {
  [ "${BOX_WIFI_AP:-0}" = 1 ] && [ "${ONDEMAND_WIFI:-0}" = 1 ] || return 1
  _enabled=0
  for _marker in /tmp/ocbm_rtl8822cs_vht20 /run/persist/ocbm/rtl8822cs-vht20; do
    [ -f "$_marker" ] && [ ! -L "$_marker" ] &&
      [ "$(stat -c %u "$_marker" 2>/dev/null)" = 0 ] || continue
    _enabled=1
    break
  done
  [ "$_enabled" = 1 ] || return 1

  _dt=/sys/firmware/devicetree/base
  _device=$(readlink -f "/sys/class/net/$IF/phy80211/device" 2>/dev/null)
  _driver=$(readlink -f "$_device/driver" 2>/dev/null)
  if [ -z "$_device" ] ||
    [ "$(tr -d '\000' 2>/dev/null < "$_dt/model")" != 'CPC200-CCPA vanilla baseline (i.MX6ULL)' ] ||
    ! tr '\000' '\n' 2>/dev/null < "$_dt/compatible" | grep -qxF fsl,imx6ull ||
    [ "$(cat "$_device/vendor" 2>/dev/null):$(cat "$_device/device" 2>/dev/null)" != 0x024c:0xc822 ] ||
    [ "${_driver##*/}" != rtw88_8822cs ]; then
    vht20_event profile_skipped hardware_mismatch
    return 1
  fi

  # Only the configured non-DFS primary is eligible. Keep HT20 and legacy station support.
  case "$ch" in
    36|40|44|48|149|153|157|161|165) _freq=$((5000 + ch * 5)) ;;
    *) vht20_event profile_skipped channel_not_eligible; return 1 ;;
  esac
  if ! awk -F= '
     /^bss=/ { multi_bss=1 }
     { cfg[$1]=$2 }
     END { exit !(cfg["hw_mode"] == "a" && cfg["ieee80211n"] == "1" &&
              cfg["wmm_enabled"] == "1" && cfg["ht_capab"] !~ /\[HT40[+-]\]/ && !multi_bss) }
    ' /etc/hostapd.conf; then
    vht20_event profile_skipped requires_single_5ghz_ht20_wmm_ap
    return 1
  fi

  _phy=$(readlink -f "/sys/class/net/$IF/phy80211" 2>/dev/null)
  if ! vht20_channel_ready "${_phy##*/}"; then
    vht20_event profile_skipped phy_channel_unavailable
    return 1
  fi

  ( umask 077; {
    awk '!/^(ieee80211ac|require_vht|vht_oper_chwidth|vht_oper_centr_freq_seg[01]_idx)=/' /etc/hostapd.conf &&
    printf 'ieee80211ac=1\nrequire_vht=0\nvht_oper_chwidth=0\n'
  } > "$LOCK/hostapd.conf" ) || {
    vht20_event profile_fallback config_write_failed
    return 1
  }
}

vht20_hostapd_pid() {
  IFS= read -r _hostapd_comm 2>/dev/null < "/proc/$1/comm" && [ "$_hostapd_comm" = hostapd ]
}

vht20_hostapd_running() {
  # Read kernel process names. BusyBox pgrep can compare argv[0], which can be an absolute path.
  for _proc in /proc/[0-9]*; do
    vht20_hostapd_pid "${_proc##*/}" && return 0
  done
  return 1
}

vht20_own_hostapd() {
  _trial_pid=$(cat "$LOCK/hostapd.pid" 2>/dev/null)
  case "$_trial_pid" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_trial_pid" -gt 1 ] 2>/dev/null && vht20_hostapd_pid "$_trial_pid" &&
    tr '\000' '\n' 2>/dev/null < "/proc/$_trial_pid/cmdline" | grep -qxF "$LOCK/hostapd.conf"
}

vht20_stop() {
  vht20_own_hostapd || return 0
  kill "$_trial_pid" 2>/dev/null || :
  _wait=0
  while vht20_own_hostapd && [ "$_wait" -lt 10 ]; do
    sleep 0.2
    _wait=$((_wait + 1))
  done
  ! vht20_own_hostapd
}

vht20_start() {
  vht20_config || return 1
  _trial_pending=1
  if hostapd -B -P "$LOCK/hostapd.pid" "$LOCK/hostapd.conf" > "$LOCK/hostapd.log" 2>&1; then
    _wait=0
    # The daemonizing parent can return before its child writes the PID file.
    while [ "$_wait" -lt 20 ]; do
      if vht20_own_hostapd && LC_ALL=C iw dev "$IF" info 2>/dev/null | LC_ALL=C awk -v expected="$ch ($_freq MHz), width: 20 MHz," '
        $1 == "type" && $2 == "AP" { ap=1 }
        $1 == "channel" && index($0, "channel " expected) { width=1 }
        END { exit !(ap && width) }
      '; then
        _trial_pending=0
        vht20_event profile_applied hostapd_vht20_ready
        return 0
      fi
      sleep 0.2
      _wait=$((_wait + 1))
    done
    _reason=channel_readback_failed
  elif grep -q "unknown configuration item 'ieee80211ac'" "$LOCK/hostapd.log"; then
    _reason=hostapd_vht_unsupported
  else
    _reason=hostapd_start_failed
  fi
  if ! vht20_stop || vht20_hostapd_running; then
    vht20_event profile_failed trial_process_still_running
    return 2
  fi
  _trial_pending=0
  vht20_event profile_fallback "$_reason"
  return 1
}

# ---- per-band HT settings from the phy's own report (a board's opt-in) -----------------------------
# RADIO_AP_HT_CAPAB=phy comes from the seam (radio_detect.sh, the board's /etc/baseline/radio.conf
# AP_HT_CAPAB=phy: the C2Air). The band the configured channel lies in, as `iw phy` reports it for the
# phy behind $IF, decides: ieee80211n=1 only where that band reports HT capabilities, and
# ht_capab=[SHORT-GI-20] only where it reports "RX HT20 SGI". The width stays 20 MHz: no HT40, VHT or HE
# here (the C2Air's wider modes are trials, docs/wireless/01_BT_AND_RADIO.md "C2Air radio tests"), and no
# capability the phy does not report reaches hostapd, which refuses an ht_capab the driver lacks. The
# channel is the host app's: one the band lists as disabled, no-IR or radar, or not at all, is reported
# and left to hostapd, never replaced. Unset (every CCPA): this does nothing and the file is untouched.
ap_ht_from_phy() {
  [ "${RADIO_AP_HT_CAPAB:-}" = phy ] || return 0
  _hphy=$(readlink -f "/sys/class/net/$IF/phy80211" 2>/dev/null); _hphy=${_hphy##*/}
  if [ -z "$_hphy" ] || ! command -v iw >/dev/null 2>&1; then
    echo "$L per-band HT: no phy or no iw for $IF - the HT settings stay as configured"; return 0
  fi
  if [ "$ch" -le 13 ]; then _hfreq=$((2407 + ch * 5))
  elif [ "$ch" = 14 ]; then _hfreq=2484
  else _hfreq=$((5000 + ch * 5)); fi
  # One line for the band holding the channel: "<ht 0|1> <sgi20 0|1> <ok|disabled|no-ir|radar>".
  # iw prints a frequency as "5180 MHz" or "5180.0 MHz" depending on its version: both are read.
  _hband=$(LC_ALL=C iw phy "$_hphy" info 2>/dev/null | LC_ALL=C awk -v freq="$_hfreq" -v ch="$ch" '
    function emit() { if (hit && !done) { print ht " " sgi " " st; done = 1 } }
    $1 == "Band" { emit(); ht = 0; sgi = 0; hit = 0 }
    $1 == "Capabilities:" { ht = 1 }
    $1 == "RX" && $2 == "HT20" && $3 == "SGI" { sgi = 1 }
    $1 == "*" && $3 == "MHz" && $4 == "[" ch "]" {
      f = $2; sub(/\.0+$/, "", f)
      if (f == freq) {
        hit = 1; l = tolower($0); st = "ok"
        if (l ~ /disabled/) st = "disabled"
        else if (l ~ /no ir|passive scan/) st = "no-ir"
        else if (l ~ /radar detection/) st = "radar"
      }
    }
    END { emit() }')
  _hn=""; _hs=""; _hst=""
  read -r _hn _hs _hst <<EOF
$_hband
EOF
  if [ -z "$_hn" ]; then
    echo "$L per-band HT: channel $ch ($_hfreq MHz) is in no band $_hphy reports - the HT settings stay as configured"
    return 0
  fi
  [ "$_hst" = ok ] || echo "$L per-band HT: channel $ch on $_hphy is $_hst (iw phy) - hostapd may refuse it"
  _hcap=""; [ "$_hs" = 1 ] && _hcap="[SHORT-GI-20]"
  if ( umask 077; {
         grep -vE '^(ieee80211n|ht_capab)=' /etc/hostapd.conf
         echo "ieee80211n=$_hn"
         if [ -n "$_hcap" ]; then echo "ht_capab=$_hcap"; fi
       } > /etc/hostapd.conf.ht ); then
    cat /etc/hostapd.conf.ht > /etc/hostapd.conf
  fi
  rm -f /etc/hostapd.conf.ht
  echo "$L per-band HT: $IF ($_hphy) channel $ch: ieee80211n=$_hn${_hcap:+ ht_capab=$_hcap} (iw phy)"
}

IF=${RADIO_WLAN_IF:-wlan0}
[ -e "/sys/class/net/$IF" ] || { echo "$L interface $IF does not exist - the driver must be up first"; exit 1; }
# AND IT MUST ACTUALLY BE A WIRELESS INTERFACE. Existence alone is not enough: this script
# unconditionally reconfigures whatever it is handed, so `RADIO_WLAN_IF=ncm0` would sail through
# the check above and then `ifconfig ncm0 192.168.43.1` - re-addressing the NCM management link
# out from under the only way into a unit with no UART, before hostapd ever gets a chance to
# fail. The seam always passes an enumerated wireless interface, but "the caller is careful" is
# exactly the guarantee this file refuses to accept from anyone else, so it does not accept it
# for itself either. A cfg80211/wext netdev is identifiable without knowing the driver.
if [ ! -e "/sys/class/net/$IF/wireless" ] && [ ! -e "/sys/class/net/$IF/phy80211" ]; then
  echo "$L $IF is not a wireless interface - refusing to reconfigure it"; exit 1
fi

# Single-flight. NOT the original's `[ -f lock ] && exit 0`: a crash between touch and rm left a
# stale file that suppressed every later bring-up until reboot. mkdir is atomic, and a lock older
# than 120s is treated as abandoned.
# Same discipline as radio_hal.sh's lock, and for the same reasons. Reclaim on the holder being
# GONE rather than on age; check the reclaim mkdir actually succeeded, because two contenders can
# both observe one stale lock and the loser would otherwise proceed unlocked and then delete the
# winner's lock on its way out; and make the signal trap EXIT, because in ash a trapped signal
# runs the handler and then RESUMES - releasing the lock while the bring-up carries on is worse
# than never having taken it.
LOCK=/tmp/.radio_ap_lock
if ! mkdir "$LOCK" 2>/dev/null; then
  _holder=$(cat "$LOCK/pid" 2>/dev/null)
  if { [ -n "$_holder" ] && [ ! -d "/proc/$_holder" ]; } \
     || { [ -z "$_holder" ] && [ -n "$(find "$LOCK" -maxdepth 0 -mmin +20 2>/dev/null)" ]; }; then
    echo "$L lock held by ${_holder:-no live process} - reclaiming"
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || { echo "$L lost the reclaim race - refusing to stack"; exit 1; }
  else
    echo "$L another AP bring-up is in flight (pid ${_holder:-unknown}) - refusing to stack"; exit 1
  fi
fi
echo $$ > "$LOCK/pid" 2>/dev/null
_trial_pending=0
trap '[ "$_trial_pending" = 0 ] || vht20_stop; rm -rf "$LOCK"' EXIT
trap 'exit 143' INT TERM HUP

[ -f /etc/hostapd.conf ] || { echo "$L /etc/hostapd.conf missing"; exit 1; }

# ---- device-unique name ---------------------------------------------------------------------
# ccpa-<last 4 hex of the AP interface MAC>, matching the BT name so one box presents one
# identity on both radios. Falls back to the serial when the MAC is unreadable. Read from sysfs,
# not from `set_wifi_mac`, so this works on a unit where that vendor helper was stripped.
#
# THIS OVERWRITES ssid= IN /etc/hostapd.conf, AND THAT IS ONLY SAFE BECAUSE OF WHO CALLS US.
# In the BT-only bridge role (wifi_ap:false — the GM head-unit deployment, where the adapter is
# just the Bluetooth radio and the MFi coprocessor) that same file holds the VEHICLE's ssid,
# written by the supervisor's apply_host_wifi_creds(), and it is what the box hands the phone in
# the iAP2 0x5703 handoff. Clobbering it there would point the phone at an AP that is never
# raised — a documented, session-killing failure that also poisons the next attempt.
# We are safe only because session_supervisor skips wifi_ap_on entirely when BOX_WIFI_AP=0.
# So: do NOT make radio_hal call this verb unconditionally, and do NOT "fix" the supervisor's
# wifi_ap:false branch to fall through to here.
# The seam resolves the identity once and passes it in, so the SSID and the Bluetooth name come
# from ONE decision. The local derivation below is only for a direct/bench invocation; it reads
# the same persisted /etc/carplay_ident first, so the two paths cannot diverge.
NAME="${RADIO_BOX_NAME:-}"
if [ -z "$NAME" ] && [ -s /etc/carplay_ident ]; then NAME=$(head -1 /etc/carplay_ident); fi
if [ -z "$NAME" ]; then
  SUF=$(cat "/sys/class/net/$IF/address" 2>/dev/null | tr -d ':' | tr 'A-F' 'a-f' | sed 's/.*\(....\)$/\1/')
  case "$SUF" in ''|*[!0-9a-f]*) SUF="" ;; esac
  [ -n "$SUF" ] || SUF=$(cat /etc/serial_number 2>/dev/null | tr -cd '0-9a-fA-F' | tr 'A-F' 'a-f' | sed 's/.*\(....\)$/\1/')
  _pfx=$(sed -n 's/^BOX_NAME_PREFIX=\([a-z0-9-]*\)$/\1/p' /etc/baseline/board.env 2>/dev/null | head -n 1)
  _pfx=${_pfx:-ccpa}
  if [ -n "$SUF" ]; then NAME="$_pfx-$SUF"; echo "$NAME" > /etc/carplay_ident 2>/dev/null
  else NAME="$_pfx-0000"; fi
fi
SUF=${NAME#ccpa-}
# Rebuilt, not sed-substituted: the name can be an app-supplied SSID (RADIO_AP_SSID via the seam,
# AirPlay-only mode), and / & \ in one would be read as sed syntax. Same content for a ccpa-<4hex>
# name; the ssid= line moves to the end, which hostapd does not care about (no bss= section here).
# `cat >` keeps the file's mode and inode; the copy is 0600 because the file holds the passphrase.
if ( umask 077; { grep -v '^ssid=' /etc/hostapd.conf; printf 'ssid=%s\n' "$NAME"; } > /etc/hostapd.conf.ssid ); then
  cat /etc/hostapd.conf.ssid > /etc/hostapd.conf
fi
rm -f /etc/hostapd.conf.ssid
printf '%s\n' "$NAME" > /etc/wifi_name

# ---- passphrase: set only if MISSING, never blanked ------------------------------------------
# The vendor bug this guards against is unconditional rewriting from a config oracle that no
# longer exists. We only ever fill in an absent or too-short key, and never overwrite a good one.
PSK=$(sed -n 's/^wpa_passphrase=//p' /etc/hostapd.conf | head -1)
if [ "${#PSK}" -lt 8 ]; then
  PSK=$(cat /etc/wifi_password 2>/dev/null | tr -cd '[:print:]' | head -c 63)
  [ "${#PSK}" -lt 8 ] && PSK="carplay$SUF"
  if grep -q '^wpa_passphrase=' /etc/hostapd.conf; then
    sed -i "s/^wpa_passphrase=.*/wpa_passphrase=$PSK/" /etc/hostapd.conf
  else
    echo "wpa_passphrase=$PSK" >> /etc/hostapd.conf
  fi
  echo "$L wpa_passphrase was absent/too short - set a device-derived one"
fi

# ---- channel + band ---------------------------------------------------------------------------
ch=$(sed -n 's/^channel=//p' /etc/hostapd.conf | head -1)
[ -e /etc/wifi_use_24G ] && ch=6
case "$ch" in ''|*[!0-9]*) ch=36 ;; esac
# hostapd of this vintage has no ACS and refuses to start with no channel, so it is always pinned.
if [ "$ch" -ge 1 ] && [ "$ch" -le 14 ]; then
  grep -q "^hw_mode=a" /etc/hostapd.conf && sed -i "s/^hw_mode=a/hw_mode=g/" /etc/hostapd.conf
else
  grep -q "^hw_mode=g" /etc/hostapd.conf && sed -i "s/^hw_mode=g/hw_mode=a/" /etc/hostapd.conf
fi
sed -i "s/^channel=.*/channel=${ch}/" /etc/hostapd.conf
# The AP must serve the interface we were handed, whatever it is called.
if grep -q '^interface=' /etc/hostapd.conf; then
  sed -i "s/^interface=.*/interface=$IF/" /etc/hostapd.conf
else
  sed -i "1i interface=$IF" /etc/hostapd.conf
fi
ap_ht_from_phy

# ---- AP address -------------------------------------------------------------------------------
# HARD RULE: never 192.168.50.x. That is the NCM management subnet; colliding with it takes out
# the only way into a unit that has no UART. An override that lands there is refused, not obeyed.
# CANONICALISE BEFORE COMPARING. The first version tested `case $_w in 192.168.50.*) refuse`
# against an accept pattern of `[0-9]*.[0-9]*.[0-9]*.[0-9]*`. In shell globbing `[0-9]*` is "one
# digit followed by ANYTHING", so that accept pattern admits almost anything - and, worse, the
# refusal is a literal string match while the kernel parses the address numerically. inet_aton()
# reads a leading-zero octet as OCTAL and an 0x octet as HEX, so `192.168.062.1` and
# `192.168.0x32.1` both sail past the refusal and both resolve to 192.168.50.1 - the NCM
# management subnet, on a unit that may have no other way in. Comparing the text was never going
# to be sound; parse it into canonical octets first and compare THAT.
_ip_canon() {  # echoes the canonical dotted quad, or nothing if it is not a plain IPv4 literal
  case "$1" in *.*.*.*) ;; *) return 1 ;; esac
  IFS=. read -r _a _b _c _d <<EOF
$1
EOF
  for _o in "$_a" "$_b" "$_c" "$_d"; do
    case "$_o" in
      ''|*[!0-9]*) return 1 ;;          # empty, hex, octal-with-x, or trailing junk
      0|[1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;;   # no leading zeros => no octal reinterpretation
      *) return 1 ;;
    esac
    [ "$_o" -le 255 ] 2>/dev/null || return 1
  done
  echo "$_a.$_b.$_c.$_d"
}

WLANIP=192.168.43.1
if [ -e /etc/wifi_ip ]; then
  _w=$(_ip_canon "$(cat /etc/wifi_ip 2>/dev/null)")
  if [ -z "$_w" ]; then
    echo "$L /etc/wifi_ip is not a plain IPv4 address - ignoring it"
  else
    case "$_w" in
      192.168.50.*) echo "$L /etc/wifi_ip resolves to $_w - that is NCM's subnet; ignoring it" ;;
      *) WLANIP=$_w ;;
    esac
  fi
fi
base=${WLANIP%.*}
sed -i "s/192\.168\.[0-9]*\.100/${base}.100/; s/192\.168\.[0-9]*\.200/${base}.200/" /etc/udhcpd.conf 2>/dev/null
# Point udhcpd at the interface we are actually serving.
grep -q '^interface' /etc/udhcpd.conf 2>/dev/null && sed -i "s/^interface.*/interface	$IF/" /etc/udhcpd.conf
rm -f /var/lib/udhcpd.leases

# IPv6 is off on the AP interface, except while /tmp/carplay_ap_ipv6 exists: btd creates that marker
# when the app-pushed `carplay_start_session.wireless` lever is on (box_common::net::set_ap_ipv6),
# because CarPlayStartSession (0x4301) hands the phone this interface's fe80:: link-local address.
# No marker (the default) = disabled as before.
if [ -e /tmp/carplay_ap_ipv6 ]; then
  echo 0 > "/proc/sys/net/ipv6/conf/$IF/disable_ipv6" 2>/dev/null
  echo "$L IPv6 link-local kept on $IF (carplay_start_session.wireless)"
else
  echo 1 > "/proc/sys/net/ipv6/conf/$IF/disable_ipv6" 2>/dev/null
fi
ifconfig "$IF" "$WLANIP" netmask 255.255.255.0 mtu 1500 up || {
  echo "$L could not configure $IF"; exit 1; }

# ---- bring up ---------------------------------------------------------------------------------
test -e /tmp/bin/hostapd || cp /usr/sbin/hostapd /tmp/bin/hostapd 2>/dev/null
# Nothing reads /tmp/radio_ap_hostapd.log back (checked: no tail/cat/grep of it anywhere in the
# scripts), so it folds straight into the universal log with a source prefix.
echo "[radio] hostapd starting on $IF" >> /tmp/box.log
# Options BEFORE the config file: hostapd parses them with getopt, and musl's getopt (the mainline
# baseline's static hostapd) does not permute, so the old `hostapd /etc/hostapd.conf -B` read "-B" as a
# second config file and never started (2026-10-30). This order works with every libc.
if ! ps | grep -v grep | grep -qw hostapd; then
  vht20_start
  case "$?" in
    0) ;;
    1) hostapd -B /etc/hostapd.conf >>/tmp/box.log 2>&1 ;;
    *) exit 1 ;;
  esac
fi

# The AP's DHCP server, explicitly scoped. The stock script masked this behind a global udhcpd
# check, so the always-running NCM instance satisfied it and the AP's own server never started -
# the phone then associates and never gets an address. Match on the CONFIG PATH, not the process
# name: the NCM server is `busybox udhcpd -f /tmp/udhcpd_ncm.conf` and must never be mistaken for
# this one, nor killed with it.
#
# Redirect and detach. This udhcpd does not daemonise on this build (v0.9.9-pre, not busybox's),
# so left alone it inherits the caller's stdout and holds the pipe open - which makes an ssh
# invocation of the seam hang long after the script itself has finished, and would break the
# HAL's convergent-on-return contract for any caller that reads our output.
if ! ps | grep -v grep | grep -q "udhcpd .*etc/udhcpd.conf"; then
  # radio_ap_dhcp.log stays a small `>`-truncated status file: this udhcpd is a setsid-backgrounded
  # daemon (it does not fork/daemonise itself on this build), so piping its own stdout to tee would
  # change its lifecycle. Only the readback below (on failure) is universal-logged.
  setsid udhcpd /etc/udhcpd.conf </dev/null >/tmp/radio_ap_dhcp.log 2>&1 &
fi

# ---- converge ---------------------------------------------------------------------------------
# Return only when the AP is really serving: the seam's contract is that a 0 means up, so a
# caller may start its advertiser immediately afterwards.
# DHCP IS PART OF CONVERGENCE, NOT A FOOTNOTE. The first version gated only on hostapd and the
# address, and merely COUNTED udhcpd in the closing log line. A DHCP server that died on a config
# error therefore still produced "AP up" and exit 0 - and the caller, trusting that, would start
# its advertiser. The phone then associates and never gets an address, which is verbatim the
# stock-script failure the udhcpd block above exists to fix. Anything the AP needs in order to
# actually serve a client belongs in the predicate.
ap_serving() {
  ps | grep -v grep | grep -qw hostapd || return 1
  ifconfig "$IF" 2>/dev/null | grep -q "inet addr:$WLANIP" || return 1
  ps | grep -v grep | grep -q "udhcpd .*etc/udhcpd.conf" || return 1
  return 0
}
n=0
while [ "$n" -lt 50 ]; do ap_serving && break; n=$((n+1)); sleep 0.2; done
# Re-test the FULL predicate after the loop: falling out of it on the bound is not success, and
# re-checking only hostapd here would let a missing address or a dead DHCP server report as up.
if ! ap_serving; then
  echo "$L AP did not converge (ssid=$NAME ch=$ch if=$IF):"
  ps | grep -v grep | grep -qw hostapd \
    || echo "$L   hostapd is not running"
  ifconfig "$IF" 2>/dev/null | grep -q "inet addr:$WLANIP" \
    || echo "$L   $IF does not hold $WLANIP"
  ps | grep -v grep | grep -q "udhcpd .*etc/udhcpd.conf" \
    || { echo "$L   the AP DHCP server is not running - a phone would associate and get no address"
         tail -3 /tmp/radio_ap_dhcp.log 2>/dev/null | sed "s|^|$L     |" | tee -a /tmp/box.log; }
  exit 1
fi
echo "$L AP up: ssid=$NAME ip=$WLANIP ch=$ch if=$IF dhcp=yes"
exit 0

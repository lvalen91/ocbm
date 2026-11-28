#!/bin/sh
# Wireless projection lifecycle for the C2Air mainline root. ocbmd owns the host flags.
set -u
umask 077
export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

home=${OCBM_HOME:-/opt/ocbm}
run=/tmp/ocbm-c2air-radio
config=/tmp/carplay_cfg.yaml
present=/tmp/host_present
interface=wlan0
gateway=192.168.43.1
bt_pid=
ap_pid=
dhcp_pid=
radio_started=
active_token=

mkdir -p "$run" /etc/carplay || exit 1
chmod 700 "$run" || exit 1

log() {
    up=unknown
    if [ -r /proc/uptime ]; then read -r up _ </proc/uptime || :; fi
    printf '[c2air-radio] uptime=%s %s\n' "$up" "$*"
}

# ocbmd atomically replaces the config before raising presence. Include the inode
# so a replacement subscription carrying identical content still retires the old stack.
wanted() {
    [ "$(cat "$present" 2>/dev/null)" = 1 ] &&
        [ ! -e /tmp/radio_off ] &&
        [ -s "$config" ] &&
        ! grep -qiE '^wireless:[[:space:]]*false([[:space:]]|$)' "$config" &&
        stat -c '%i' "$config" 2>/dev/null
}

current() {
    [ "$(wanted)" = "$active_token" ] && [ -n "$active_token" ]
}

value() {
    sed -n "s/^$1:[[:space:]]*//p" "$run/settings.yaml" | head -n 1 |
        sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

running() {
    [ -n "$1" ] && kill -0 "$1" 2>/dev/null
}

stop_children() {
    for child in "$bt_pid" "$ap_pid" "$dhcp_pid"; do
        [ -z "$child" ] || kill "$child" 2>/dev/null || :
    done
    attempts=0
    while running "$bt_pid" || running "$ap_pid" || running "$dhcp_pid"; do
        [ "$attempts" -lt 15 ] || break
        attempts=$((attempts + 1))
        sleep 0.2
    done
    for child in "$bt_pid" "$ap_pid" "$dhcp_pid"; do
        if [ -n "$child" ]; then
            if running "$child"; then kill -KILL "$child" 2>/dev/null || :; fi
            wait "$child" 2>/dev/null || :
        fi
    done
    bt_pid=
    ap_pid=
    dhcp_pid=

    # A failed btd may have exited before reaping its carplayd child.
    for exe in /proc/[0-9]*/exe; do
        [ "$(readlink "$exe" 2>/dev/null)" = "$home/bin/carplayd" ] || continue
        child=${exe#/proc/}
        kill -KILL "${child%/exe}" 2>/dev/null || :
    done
}

teardown() {
    rm -f "$run/settings.yaml"
    [ -n "$radio_started" ] || return 0
    stop_children
    /bin/busybox timeout 15 radio-down both >>"$run/radio.log" 2>&1 || log 'radio-down did not complete'
    rm -f "$run/hostapd.conf" "$run/lease" \
        /tmp/bt_phase /tmp/pairing_code /tmp/carplay_transport
    radio_started=
    log 'wireless stopped'
}

trap 'teardown' EXIT
trap 'exit 0' HUP INT TERM

write_ap_config() {
    ssid=$(value wifi_ssid)
    pass=$(value wifi_pass)
    channel=$(value wifi_channel)
    if [ -z "$ssid" ] && [ "$role" = ap ]; then
        suffix=$(tr -d ':' <"/sys/class/net/$interface/address" | sed 's/.*\(....\)$/\1/')
        ssid=CarLink-$suffix
    fi
    if [ -z "$pass" ] && [ "$role" = ap ]; then
        pass=$(od -A n -N 16 -t x1 /dev/urandom | tr -d ' \n')
    fi
    case "$channel" in
        '') channel=36 ;;
        *[!0-9]*|????*) return 1 ;;
    esac
    [ "$channel" -ge 1 ] && [ "$channel" -le 196 ] || return 1
    [ "${#ssid}" -ge 1 ] && [ "${#ssid}" -le 32 ] || return 1
    [ "${#pass}" -ge 8 ] && [ "${#pass}" -le 63 ] || return 1
    if printf '%s\n' "$ssid" "$pass" | grep -q '[[:cntrl:]]'; then return 1; fi
    mode=a
    if [ "$channel" -le 14 ]; then mode=g; fi
    {
        printf 'interface=%s\ndriver=nl80211\nctrl_interface=%s/hostapd\n' "$interface" "$run"
        printf 'ssid=%s\nwpa_passphrase=%s\nchannel=%s\nhw_mode=%s\n' "$ssid" "$pass" "$channel" "$mode"
        printf 'wpa=2\nwpa_key_mgmt=WPA-PSK\nrsn_pairwise=CCMP\nieee80211n=1\nwmm_enabled=1\n'
    } >"$run/hostapd.conf"
}

start_ap() {
    ip addr replace "$gateway/24" dev "$interface" && ip link set "$interface" up || return 1
    hostapd "$run/hostapd.conf" >"$run/ap.log" 2>&1 &
    ap_pid=$!
    attempts=0
    until /bin/busybox timeout 1 hostapd_cli -p "$run/hostapd" -i "$interface" status 2>/dev/null |
        grep -qx 'state=ENABLED'; do
        current && running "$ap_pid" && [ "$attempts" -lt 20 ] || return 1
        attempts=$((attempts + 1))
        sleep 0.25
    done
    cat >"$run/udhcpd.conf" <<EOF
start ${gateway%.*}.100
end ${gateway%.*}.200
interface $interface
lease_file $run/lease
pidfile $run/udhcpd.pid
option subnet 255.255.255.0
option router $gateway
EOF
    : >"$run/lease"
    /bin/busybox udhcpd -f "$run/udhcpd.conf" >"$run/dhcp.log" 2>&1 &
    dhcp_pid=$!
    sleep 0.25
    running "$dhcp_pid"
}

startup() {
    cp "$config" "$run/settings.yaml" && [ -s "$run/settings.yaml" ] && current || return 1
    role=ap
    case "$(value wifi_ap)" in false) role=external ;; esac
    radio_started=1
    radio_mode=both
    [ "$role" != external ] || radio_mode=bt
    log 'committed host configuration present'
    current && /bin/busybox timeout 20 radio-up "$radio_mode" >>"$run/radio.log" 2>&1 && current || return 1
    write_ap_config || { log 'invalid or missing AP configuration'; return 1; }
    if [ "$role" = ap ]; then
        current && start_ap || { log 'access point did not become ready'; return 1; }
    fi
    current || return 1
    pairing=just_works
    interactive=0
    case "$(value pairing)" in
        numeric|numeric_comparison) pairing=numeric_comparison ;;
        numeric_comparison_interactive) pairing=numeric_comparison; interactive=1 ;;
    esac
    unset OCBM_MFI_TEST_SIGNER
    if [ "$(value mfi_test_signer)" = true ]; then
        signer="$home/bin/authv3-sign"
        [ -x "$signer" ] || { log 'requested AuthV3 signer unavailable'; return 1; }
        export OCBM_MFI_TEST_SIGNER="$signer"
    fi
    app_receiver=1
    [ "$role" != external ] || app_receiver=0
    BT_HCI_BACKEND=native BT_PAIRING_MODE="$pairing" BT_SSP_INTERACTIVE="$interactive" \
        BOX_HOSTAPD_CONF="$run/hostapd.conf" BOX_WIFI_AP="$app_receiver" \
        AIRPLAYD_BIN="$home/bin/carplayd" \
        "$home/bin/btd" </dev/null >/tmp/wl.log 2>&1 &
    bt_pid=$!
    rm -f "$run/settings.yaml"
    log 'wireless stack started'
}

while :; do
    token=$(wanted) || token=
    if [ -e /tmp/wireless_restart ]; then
        rm -f /tmp/wireless_restart
        teardown
    fi
    if [ -n "$radio_started" ]; then
        if [ "$token" != "$active_token" ] || ! running "$bt_pid" ||
            { [ "$role" = ap ] && { ! running "$ap_pid" || ! running "$dhcp_pid"; }; }; then
            teardown
        fi
    fi
    if [ -n "$token" ] && [ -z "$radio_started" ]; then
        active_token=$token
        if ! startup; then
            teardown
            sleep 2
        fi
    fi
    sleep 0.25
done

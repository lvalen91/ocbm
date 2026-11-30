# CarPlay-specific AOSP patches

Patches to the AAOS source tree that belong to **this** project, not to the
board.

The platform corrections — `miniuart-bt`, the Wi-Fi country code and the
`setCountryCode` HAL fallback, USB audio, `/dev/media0` sepolicy, the HEVC
decoder fast path, `CONFIG_BT_RFCOMM=y` — are **not** here. They are board facts
with no CarPlay content and live in the platform repo:

> **github.com/lvalen91/RPi_AAOS16** → `patches/`

Apply the platform patches first, then these.

```sh
# platform
git clone https://github.com/lvalen91/RPi_AAOS16
RPi_AAOS16/patches/apply.sh "$AOSP"   # $AOSP: your AOSP checkout, outside the repo
RPi_AAOS16/patches/build_kernel_rpi4.sh "$AOSP"

# then this project's bits
git -C "$AOSP/device/brcm/rpi4" apply boards/rpi4-aaos/patches/device_brcm_rpi4/*.patch
```

## What's in here

**`device_brcm_rpi4/`**

- `carlink/privapp-permissions-com.carlink.projection.xml` — the privileged
  permission allowlist for the projection app. It must be in the image
  **before** the APK reaches `/system/priv-app`: an unallowlisted privileged
  permission blocks boot; it is not a silent denial. Without it
  `addKeyEventHandler` is denied, and the steering-wheel voice and call keys
  never reach CarPlay.
- `carlink/carlink_boot.sh` + `carlink_eth0.rc` — static address on `eth0`.
  Nothing runs DHCP on the direct link to the workstation and Android's
  `EthernetManager` never claims `eth0`, so adb-over-TCP on the wire is
  otherwise unreachable. The init service needs `seclabel u:r:su:s0`: init
  refuses to start a shell service because `shell_exec` has no domain transition
  from init. **The check applies even under permissive SELinux**: without the
  seclabel the service does not run, and the log shows no obvious error.

Both are bench/product specific, so they live here, not in the platform repo.

## Image provenance

The image these were built against:

| | |
|---|---|
| Built | 2026-08-22 |
| Base | `android-16.0.0_r4` + raspberry-vanilla `android-16.0` |
| Kernel | `6.12.73-v8-gb9c076007b21` (`8af794a959ec` + `CONFIG_BT_RFCOMM=y`) |
| Target | `aosp_rpi4_car-bp4a-userdebug` |

**Open:** record the platform repo commit here once it is tagged, so this image
is reproducible from the two repos alone.

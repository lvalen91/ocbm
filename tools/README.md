# tools/ — dev / ops helpers

Helpers for working on the adapter. Some files here are also installed on the box: the OCBM set
lines `session_supervisor.sh`, `projection_up.sh`, `phone_reset.sh`, `peer_store.sh`,
`carplay-status.sh` and `airplay_mode.sh` (sourced from `tools/` by
`../baseline/common/shared/ocbm-set`), and the stock-layout boot glue `run_ocbmd.sh` and
`run_supervisor.sh`. The rest of `tools/` is host-side dev/ops tooling.

| File | What it does |
|---|---|
| `ncm_base_install.sh` | take an NCM-capable CPC200-CCPA to the owned NCM base over the NCM link: preflight → backup → owned boot path → cold test → strip the Carlinkit stack → audit. Chipset-safe: the install lists never carry another chip's bring-up (the IW416-only `wlan_on`/`bt_on`/`attach_bluetooth`/`start_bluetooth_wifi` are never pushed), and `is_radio()` re-checks every candidate immediately before deleting it, printing `SKIP (WLAN/BT guard)`, so no unit gets the wrong radio support or loses its own (see `../docs/wireless/01_BT_AND_RADIO.md`). The base is not an OCBM install; OCBM is installed on it next, as the complete set, with `ocbm_install.sh`. The base carries the three radio seam scripts (`radio_detect.sh`, `radio_hal.sh`, `radio_ap_up.sh`, also part of that set; the only owner-approved exception), so a unit left at the base is **INCOMPLETE and must not be distributed**. |
| `build_fdk_aac_riscv32.sh` | cross-build the pinned, sha256-checked libfdk-aac 2.0.3 for riscv32 musl (zig) into `$OCBM_CACHE/fdk-aac/riscv32-linux-musl`, the prefix `../build.sh --target riscv32` links carplayd's AAC-ELD mic uplink against. Never downloads; reads the release tarball from `FDK_AAC_TARBALL`, `$OCBM_CACHE/src/` or `scratchpad/fdk/`. |
| `audit_scripts.sh` | run on the box: `sh -n` syntax-check every script + scan for dead references to removed components + dangling file refs. |
| `uart_beacon.sh` | run on the box: emit a low-churn 1 Hz marker on `/dev/ttymxc0` to find the UART TX pad (watch the counters in `/proc/tty/driver/IMX-uart`). |
| `cold_start2.sh` | run on the box: phone-side wired-CarPlay cold start. Polls for an iPhone replug, issues Apple's standard `0x51` host-role USB control request (`../boards/ccpa-imx6ul/tools/iap_role_switch.armv7`) so the iPhone enters accessory host mode, presents the `iap2,ncm` gadget, and runs `iap2d` through iAP2 auth + identify. Requires a unit with the complete OCBM set installed (`ocbm_install.sh`); it runs the installed `/usr/sbin/iap2d` + `/usr/bin/iap_role_switch` by default (`IAP2D`/`TRIGGER` override the paths). Pointing them at hand-copied binaries is a manual development step, only with the owner's direct authorization, and a unit with hand-copied parts is **INCOMPLETE and must not be distributed**. **Do not run any host CH_MFI/`ocbm-host mfi` traffic during the sign window** (I2C contention drops the iPhone mid-auth). See [`../docs/carplay/07_PHONE_SIDE.md`](../docs/carplay/07_PHONE_SIDE.md) and HANDOFF "RESUME HERE". |
| `uart_push.sh` | MANUAL single-file transfer to the box over the UART root console when OCBM is unavailable (app closed → accessory de-enumerated), for owner-directed development: gzip + base64 stream with XON/XOFF flow control, decode + gunzip on the box, md5-verify end-to-end. Slow, reliable. `uart_push.sh LOCAL REMOTE [mode]`. **Not an install/update path:** OCBM is installed and updated only as the complete set (`ocbm_install.sh`, `ocbm_overlay.sh`). Copying OCBM parts with it needs the owner's direct authorization, and a unit with hand-copied parts is **INCOMPLETE and must not be distributed**. |
| `va_wired_sweep.sh` | WIRED CarPlay view-area resize matrix (panel + area, both orientations, even-centred origin). No phone log exists in a wired session, so each case is judged Mac-side: control socket (`viewarea arm`/`save`, `viewarea request 1` or `TAP="x y"` on the Dock button, `shot`), app log, and the pixels of the armed rect → ACCEPTED / LOCKOUT / TEARDOWN / REFUSED-LOCALLY / INCONCLUSIVE, PNGs per case under `/tmp/valog/wired/`. App door only: the `/tmp/carplay_viewarea2` box lever is no-config-only since 2026-10-19 and ignored while the app is connected, so there is no lever fallback; `INITIAL=1` (`:initial`, no app equivalent) is an app-less, judge-by-hand case and needs exactly one named case (`--case` or a single `--only`). Run from a plain Terminal (a sandboxed shell's launch kills the app). |
| `sync_mirror.sh` | copy the COMMITTED tree (`git archive HEAD`) into the publication mirror and commit it there; `--dry-run`, explicit `--push`. Requires `OCBM_MIRROR` (the mirror checkout, outside the repo; exits 2 when unset). Keeps three credential-bearing stock images published that this repo no longer tracks (`PROTECTED`: `rootfs.tar.gz`, `mtd2.bin`, `CPC200-CCPA_full_nor_16MB.bin` under `boards/ccpa-imx6ul/stock/`). **Mirror prerequisite (`OCBM_MIRROR` must be set):** the script exits 2 while the mirror still has any file under `ccpa/backup/` (the stock images' old location), because `rsync --delete` would remove them and this repo cannot restore them. Move them inside the mirror first and commit: `cd "$OCBM_MIRROR" && mkdir -p boards/ccpa-imx6ul/stock`, then `git ls-files ccpa/backup \| while IFS= read -r f; do git mv "$f" boards/ccpa-imx6ul/stock/; done`, then `git commit -m "Move the CCPA stock images from ccpa/backup/base/ to boards/ccpa-imx6ul/stock/"`; then `--dry-run` must show no `*deleting` line for a protected file (design note 6 in the script). |
| `sync_baseline_copy.sh` / `busybox_upgrade.sh` / `dropbear_upgrade.sh` | Outside-the-repo inputs come from environment variables with no default: `RESOURCES_BASELINE` (`custom/kernel_rootfs/baseline` in a `CPC200-CCPA_resources` checkout) and `SRC_TAR` (the vanilla-state `rootfs.tar.gz` of the 20260708_042628 CCPA backup). `busybox_upgrade.sh` and `dropbear_upgrade.sh` write their run logs and extracted binaries to a timestamped directory under the repo's gitignored `scratchpad/`; see [`docs/ops/03_REFERENCE_INDEX.md`](../docs/ops/03_REFERENCE_INDEX.md). |
| `run_tests.sh` | the Rust test suite (the vendor crates are excluded from the root workspace). `receiver` runs in three configurations, all `--no-default-features`: none, `local-mfi` (box chip path), `mic-uplink` (`uplink.rs` and its tests; no fdk-aac needed). Swift harness: `host/MacHost/tests/run_tests.sh`. |
| `winshot.swift` / `winshot.sh` | capture a macOS window by OWNER PID via `screencapture -o -l<CGWindowID>` (the window's own content, even under another window — never a screen region), plus `stats`/`diff` luminance numbers over a `--rect` in panel coordinates. `winshot.sh list <pid> \| shot <pid> out.png \| stats png --rect WxH@X,Y --src WxH [--top 96]`. Builds into /tmp on first use. |

## Installing or updating OCBM on a box

1. Cross-build with **`../build.sh`** (C2Air: `../build.sh --target riscv32`, after `build_fdk_aac_riscv32.sh`;
   pack with `ocbm_overlay.sh --target riscv32`). It exits 1 without an fdk-aac prefix: set `FDK_AAC_PREFIX`, or
   `SKIP_CARPLAYD=1` to build all but carplayd. A build without carplayd is not a complete set and must not
   be installed. Never use a bare `cargo zigbuild`: Homebrew's `rustc` shadows rustup's and has no armv7-musl
   std, and carplayd's eld-codec needs the `CC`/`AR` zig pair `build.sh` sets.
2. Optional, manual: UPX **3.96** pack with `upx_pack.sh` (runs in the Lima `ccpa-build` VM; host UPX 5.x
   segfaults the box's 3.14 kernel; verifies with `upx -t`). The installers do not apply it.
3. Install the **complete set** (`../baseline/common/shared/ocbm-set`) with `ocbm_install.sh` (stock
   firmware, from the NCM base made by `ncm_base_install.sh`) or `ocbm_overlay.sh` (baseline image).
4. `reboot`.

Pushing single binaries (`uart_push.sh`, or `ocbm-host push` over the protocol's `CH_FILE` with no other OCBM host holding the link) and `mv`-ing them over the
running binary in `/usr/sbin` is a manual
development step, only with the owner's direct authorization; a unit with hand-copied parts is
**INCOMPLETE and must not be distributed**.

Revert gadget/boot experiments with `reboot -f` (never `echo 0 > enable` with transfers pending; see
[`../docs/carplay/00_ARCHITECTURE.md`](../docs/carplay/00_ARCHITECTURE.md)).

## `i2mspec_dump.py` — Apple's iAP2 message spec, decoded

Decodes `iap2messages-internal.i2mspecarchive` from Xcode's CarPlaySimulator plug-in: 144 messages with
ids, names, source, and the full parameter tree (ids, types, cardinality, enum values, Apple's notes).
The authority for TLV parameter ids — `crates/vendor/iap2-core/src/spec.rs` was generated from it.

    tools/i2mspec_dump.py --message 0x4158 --text     # one message, readable table
    tools/i2mspec_dump.py --message 0x4170            # JSON
    tools/i2mspec_dump.py > spec.json                 # all 144

No network or device access; reads the local Xcode install.

## Getting started

| Step | Where |
|---|---|
| Verify a change before committing | `tools/docs_check.py`, `tools/proto_check.py`, and the test plans in [`docs/ops/02_TESTING.md`](../docs/ops/02_TESTING.md) |

# Build, footprint and deployment

> **STATUS:** CURRENT · single owner for this topic. Consolidated 2026-08-31 from pre-consolidation docs 05; the originals are in git history and in the 2026-08-31 backup. Correct this file in place — do not add a sibling.

How the box binaries are built, what they cost in flash/RAM, and how they are installed (always as the whole OCBM set). Scope: the CCPA
(armv7, stock firmware plus the OCBM userspace, installed by `tools/ocbm_install.sh`). Other build trees live elsewhere:
- `baseline/README.md` (build order section 4, install flow section 5): the mainline-kernel recovery + busybox
  rootfs image for the CCPA, built with `baseline/build.sh`.
  - Since revision 6 (2026-10-30, `baseline/README.md` §2.8/§7.0c) it has an OCBM mode (`ocbm-accessory`
    serves ocbmd's `/dev/usb_accessory` over FunctionFS).
  - Since revision 8 (§2.8, §7.0e) **OCBM is its boot default**. The whole OCBM set
    (`baseline/common/shared/ocbm-set`: every box binary and every script, no profiles or options) ships as
    ONE separate **OCBM overlay** image, built by `tools/ocbm_overlay.sh` (output `ocbm-overlay-<stamp>.img`
    under `$OCBM_CACHE/carlink-artifacts/ocbm-overlay/`; refuses the working tree; runs
    `tools/pkill_selfmatch_check.py` on the packed scripts).
  - The overlay is written on the unit with `ocbm-overlay write <img> <sha256>` into the last 0x460000 B of
    its rootfs MTD, outside the GPL image. The rootfs verifies it by sha256 and unpacks it into RAM at boot.
    The last overlay written to flash supplies the deployed daemons.
  - `--authv3-signer FILE` (optional): use only for a private bench overlay. See the
    [signer installation guide](../../box/software-authv3/README.md).
  - Copying single files into `/opt/ocbm` is a manual development step taken only with the owner's direct
    authorization, not an install or update: such a unit is INCOMPLETE and must not be distributed (the
    copies are lost at the next boot anyway).
- The C2Air (Allwinner V821B, riscv32), a different box on the same baseline structure: image
  `baseline/build.sh BOARD=riscv-v821b`; the complete OCBM set `./build.sh --target riscv32` (carplayd with
  default features, riscv32 libfdk-aac from `tools/build_fdk_aac_riscv32.sh`), packed by
  `tools/ocbm_overlay.sh --target riscv32` (overlay region 0x430000 B) and written with `ocbm-overlay write`.
  `boards/c2air-v821b/README.md`, `docs/boards/05_C2AIR_BASELINE.md`.
- `docs/boards/00_PI_AAOS_PORT.md`: the Raspberry Pi / AAOS arm64 port of the box daemons.
- Research repo `CPC200-CCPA_resources` (a separate checkout outside the repo; `custom/kernel_rootfs/`):
  baseline hardware test records, backups, handoff.

## Bench SSH access

### Switch USB modes

1. Close the host app to release the USB interface. Run `ocbm-host ncm 1314 2d00`. The
   command sends `MGMT_ENTER_NCM` and waits for its acknowledgment. The box reboots.
2. Connect with `ssh ccpa-ncm`. On the baseline, return to OCBM with
   `usb-mode default ocbm && reboot`. On the stock overlay, clear `/script/ncm_only`
   and reboot.
3. Verify the returned box with `ocbm-host hello 1314 2d00`.

### Bench credentials

For the local CCPA bench checkout, `.bench-ssh-password` holds the root test password. Keep the
file local with mode `0600` and exclude it from Git. Set a unit-specific password before using a
board in production.

The local `.bench-ssh-authorized-keys` contains the bench Mac's OpenSSH public key. To provision
another bench unit, transfer the public key file and run `persist add-key <public-key-file>` on
the baseline root filesystem, or pass `AUTHORIZED_KEYS=<public-key-file>` to `baseline/build.sh`.
Keep the private key in the tester's SSH client configuration.

## Build footprint

<!-- absorbed: ../ops/00_BUILD_AND_DEPLOY.md -->

### Toolchain

- **Box (armv7)** — target `armv7-unknown-linux-musleabihf`, **static (musl)**. The Rust daemons
  cross-build with `cargo zigbuild --release --target armv7-unknown-linux-musleabihf` (zig serves as
  the C cross-linker); `carplayd` additionally needs `FDK_AAC_PREFIX=$PWD/scratchpad/fdk/install` for
  its eld-codec. C probes use `zig cc -target arm-linux-musleabihf -static -Os -s`. Size profile below.
- **Host** — macOS/Linux native, or Android. The OCBM full-stack host *apps* are
  `host/MacHost/carlink_macOS` (Swift/Xcode, shipping) and `host/CarlinkAndroid` (Kotlin/Gradle,
  AAOS 12L / API 32 min; **no NDK and no Rust inside the app**; on `main`:
  `git ls-tree -d --name-only main host/` lists `host/CarlinkAndroid`). `host/ocbm-host` is native
  **Rust** (`rusb`); "`ocbm-rescue`" is a *role* of that same binary (`ocbm-host console`), not a
  separate build. The only `clang` + `libusb` artifact in the tree is `host/accbench.c` (hand-built,
  see `host/README.md`). The `aarch64-linux-android` NDK target is used by the AAOS/Pi port of
  the **box** daemons (`boards/rpi4-aaos/`) and by the arm64-v8a emulator bench build of the `host/gm_ccpa`
  JNI core (`GMCCPA_ANDROID_ABI=arm64-v8a`, which installs as `zeno.gmccpa`); the
  `box/software-authv3` signer also has an `android-arm64` target. `host/gm_ccpa` (a separate Android
  app that uses the box for MFi and Bluetooth) carries a Rust JNI core whose head-unit build (the default)
  is cross-built for `x86_64-linux-android`; its build is described in `host/gm_ccpa/README.md`.
  - **Gate:** `./gradlew :app:assembleSideloadDebug :app:testSideloadDebugUnitTest :app:detekt
    :app:ktlintCheck` from `host/CarlinkAndroid`; run `python3 tools/proto_check.py` from the repo
    root whenever `OcbmProto.kt` changes. The gate is client-only: it does not rebuild or redeploy
    any box daemon.
  - **Emulator constraint:** exactly ONE AVD instance may run at a time. It holds the USB
    passthrough claim on the adapter (vendor id `0x1314`); a second instance contends for the
    claim. Reshape the running device with `wm size` / `wm density` instead of booting a second AVD.

### Build output location

Build output and caches never live in the working tree.

- **Reason:** a checkout can sit in a cloud-synced folder (the maintainer's is in iCloud "Desktop & Documents").
  Sync drops conflict copies (`classes 2.jar`, `Foo$Bar 2.dex`) into build trees; toolchains consume them as real
  inputs, causing nondeterministic duplicate-class failures that a clean fixes only until sync catches up.
- **Output location:** point every build system's output outside the tree (`CARGO_TARGET_DIR`, `$OCBM_CACHE`,
  which scripts default to `${TMPDIR:-/tmp}/ocbm-cache`, or `mktemp -d` under `/tmp`).
- **`.gitignore`:** ignore those paths too, so nothing reaches a commit or the mirror. Patterns are slashless
  (`apk`, not `apk/`): a trailing slash matches directories only, and these paths are often symlinks into the
  cache. `.gitignore` also drops sync conflict copies (`* [0-9].*`, `* [0-9]`).

Rust size profile (`Cargo.toml`): size-first everywhere **except** the per-frame hot paths:
```toml
[profile.release]
opt-level = "z"      # optimize for size
lto = true
panic = "abort"      # no unwinding
codegen-units = 1
strip = true

## Five per-package overrides opt OUT of size-first because they sit on the per-frame
## critical path (ChaCha20-Poly1305 on every 4K video + audio frame, ocbm-proto's
## Reassembler, receiver's A/V forwarding). Paired with target-cpu=cortex-a7 in
## .cargo/config.toml. NOTE this is SCALAR: the armv7 musl target spec carries an
## explicit -neon that target-cpu does not override, so nothing we ship is vectorized.
[profile.release.package.chacha20]
opt-level = 2
[profile.release.package.poly1305]
opt-level = 2
[profile.release.package.chacha20poly1305]
opt-level = 2
[profile.release.package.ocbm-proto]
opt-level = 2
[profile.release.package.receiver]
opt-level = 2
```
The size cost of those five lands almost entirely in `carplayd`, the only binary carrying crypto
**and** full A/V forwarding. `Cargo.toml` is the authority; this is a quote of it.

### Storage budget (the CCPA has very little)

- Flash: **16 MB** SPI NOR. On the stock 3.14.52 kernel: `mtd0` uboot 256 K / `mtd1` kernel 3328 K / `mtd2`
  **rootfs 12800 K (jffs2)**, fixed by the vendor kernel/U-Boot. The baseline's DTS defines its own map
  (`baseline/README.md`), and its rootfs is squashfs.
- Live free after stripping riddleBox: **~6 MB** on the jffs2 rootfs. jffs2 **compresses on write**,
  so compressible binaries consume less on-media than their raw size.
- RAM: **MemTotal 124,552–124,600 kB** (runtime), ~107 MB free (tmpfs); usable for staging.

### Component footprint

Every box daemon is Rust. The only measured per-binary sizes recorded in this file are the UPX figures
in the next section.

### Fitting the heavy case (stackable)

1. **Rust size profile** (above): often 2–4× smaller than default release.
2. **UPX**: an *optional manual* shrink, NOT applied by the installer; ~50% further shrink. Use UPX **3.96**
   in the Lima `ccpa-build` VM (host UPX 5.x segfaults the box's 3.14 kernel) and `upx -t`-verify the
   packed output. **`tools/upx_pack.sh <binary>...`** (added 2026-08-25) runs this procedure as one
   command: starts the VM if needed, packs with 3.96, `upx -t`-verifies, prints the packed path under
   `/tmp/upxout/`. (The former `ocbm_push.sh` that consumed its output pushed only part of the set and
   has been removed.) Measured 2026-08-25: ocbmd 454,864 → 230,316 B, aa-bridge 399,568 → 201,952 B.
3. **jffs2 auto-compression**: free on-media reduction.
4. **Run from `/tmp` (RAM)**: persist a small `.tar.xz` of binaries in rootfs, unpack to the 107 MB
   tmpfs at boot via a tiny loader; running binaries never touch flash. **Done on the mainline baseline
   (revision 8, 2026-10-30)** as the OCBM overlay: a gzip'd tar in the rootfs MTD's last 0x460000 B,
   sha256-checked and unpacked into a tmpfs at `/opt/ocbm` by the rootfs's `ocbm-overlay`
   (`baseline/README.md` §2.8). Today's overlay carries the whole set. The measurement taken then
   (1,683,792 B, 3.1 MiB unpacked, for ocbmd + btd + carplayd + the scripts) was of an incomplete overlay
   that predates Rule #1 and is not a supported configuration; the complete overlay is larger.
5. **Lean custom `mtd2`**: reflash a rootfs that drops more vendor cruft.

### What the size plan got right, and what it did not

The original recommendation was "keep the low-level glue in C, write OCBM in Rust". **The C half was
not taken**: every box daemon is Rust. The "hard measured number" it deferred now exists for ocbmd and
aa-bridge (UPX figures above). What held: the Rust size profile, UPX packing, and the box's scope
(pairing + key-derivation + the RTSP relay, no decode on the box).

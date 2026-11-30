# AuthV3 bench signer

Test and debugging tool: a developer compiles it manually with their own private certificate and key. It is not part of the OCBM set and is never shipped.

Rust signer, its build script, and a Python equivalent. Supply your own P-256 private key (PKCS#8) and matching PKCS#7 certificate bundle; the default filenames are `certificate.p7b` and `identity.pk8` beside the scripts. The Rust build embeds both inputs in the executable: keep the inputs and the executable private.

## Build

From this directory:

```sh
./build-rust-signer.sh imx --certificate /path/to/certificate.p7b --key /path/to/identity.pk8
```

| Build argument | Target |
|---|---|
| `native` (default) | Current host, output `authv3-sign` |
| `arm` | Apple Silicon macOS |
| `mac-x86_64` | Intel macOS |
| `x86_64` | x86-64 Linux musl |
| `android-x86_64` | Android x86-64 |
| `android-arm64` | Android arm64-v8a |
| `imx` or `imux` | CCPA i.MX6UL/i.MX6ULL ARMv7 hard-float Linux musl |
| `risc` | C2Air V821 32-bit RISC-V Linux musl |

Explicit targets produce `authv3-sign-<target-triple>` in this directory. The build uses Rust and OpenSSL. Linux x86-64 and ARMv7 use Zig and cargo-zigbuild. C2Air uses Zig and nightly Rust with the `rust-src` component.

The Android targets produce standalone executables. Besides bench use, one of
them is the signer for `gm_ccpa`'s experimental Mode B (`AppMode.BT_DIRECT`):
placed at `host/gm_ccpa/app/src/main/jniLibs/<ABI>/libauthv3_sign.so`, it is
packaged into the APK by `host/gm_ccpa/tools/build_apk.sh`. They use
the Android NDK and default to API 32, matching the GM head-unit build. Install
the Rust targets with `rustup target add --toolchain stable x86_64-linux-android aarch64-linux-android`.
Set `ANDROID_NDK_HOME` to your NDK directory if it differs from the default SDK
installation, or `ANDROID_API_LEVEL` if the bench device needs another API level.

## Signer interface

Both the executable and `python3 sign-challenge.py` support these commands:

- `cert` writes the PKCS#7 DER bundle to stdout. The length depends on the supplied certificate.
- `sign <64 hex characters>` accepts a 32-byte SHA-256 digest and writes a 64-byte P-256 signature as fixed-width `r || s`.
- `--hex` is for manual inspection. OCBM consumes raw stdout bytes.

The Python script uses OpenSSL at runtime and accepts `--certificate` and `--key` to override its inputs. MFi-SAP with AuthV3 requires the compact certificate described in the [MFi source documentation](../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md).

## Install on a mainline CCPA

The box expects the Linux ARMv7 build at `/opt/ocbm/bin/authv3-sign`, executable by root. From the repository root, with the macOS app closed and the adapter in OCBM mode, install for the current boot:

```sh
target/release/ocbm-host push 1314 2d00 \
  box/software-authv3/authv3-sign-armv7-unknown-linux-musleabihf \
  /opt/ocbm/bin/authv3-sign 700
target/release/ocbm-host mfi 1314 2d00 --test-signer
```

The second command probes the signer through `CH_MFI` and releases its diagnostic subscription. A push into `/opt/ocbm` is lost on reboot.

The signer is a private bench add-on, not part of the OCBM set. `push` transfers this one file only; it is not a way to install or update OCBM. A box whose OCBM parts were pushed or hand-copied individually is INCOMPLETE and must not be distributed.

To keep the signer across reboots, build the box software, then add the signer to a private, device-specific overlay. The overlay always carries the complete OCBM set; the signer is added beside it:

```sh
tools/ocbm_overlay.sh --out /path/outside/repo/bench-overlay.img \
  --authv3-signer box/software-authv3/authv3-sign-armv7-unknown-linux-musleabihf
```

1. Transfer the image into `/tmp` on the box.
2. Run `ocbm-overlay write /tmp/bench-overlay.img <sha256>` with the printed image SHA-256, per the [overlay deploy procedure](../../docs/ops/00_BUILD_AND_DEPLOY.md).
3. Reboot and verify that `/opt/ocbm/bin/authv3-sign` was restored with mode `0700`.

The image contains the embedded key: keep it private, remove temporary copies after deployment, and include the signer again when replacing the overlay. This overlay procedure applies to mainline CCPA only. The C2Air cross-build target (`risc`) does not imply a C2Air installation procedure.

In the macOS host, select **Settings → Adapter → MFi Authentication → Use AuthV3 test signer**, save, and reconnect. Hardware MFi is the default. The host checks the box capability before selecting the binary for that subscription. The signer is available to `CH_MFI` and the projection daemons as described in the [MFi source documentation](../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md).

In `gm_ccpa`, select **Adapter & logs → Use adapter AuthV3 test signer** and
choose **Restart Session**. The app uses the signer installed on the box over
`CH_MFI` in the default (OCBM) mode. The Android builds (`android-x86_64` /
`android-arm64`) are not used in that mode; `gm_ccpa`'s experimental Mode B
(`AppMode.BT_DIRECT`) bundles one as described above. See the
[GM app guide](../../host/gm_ccpa/README.md#adapter-mfi-source).

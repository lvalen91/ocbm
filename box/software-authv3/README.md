# AuthV3 bench signer

This directory contains the Rust signer, its build script, and a Python equivalent for bench testing. Supply your own matching P-256 private key in PKCS#8 and PKCS#7 certificate bundle. The default filenames are `certificate.p7b` and `identity.pk8` beside the scripts. Keep the inputs and the compiled executable private. The Rust build embeds both inputs in the executable.

## Build

From this directory, run:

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

The Android targets produce standalone executables for bench testing. They use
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

The second command probes the signer through `CH_MFI` and releases its diagnostic subscription. A push into `/opt/ocbm` alone is lost on reboot.

To provision across reboots, build the box software, then include the signer in a private, device-specific overlay:

```sh
tools/ocbm_overlay.sh --full --out /path/outside/repo/bench-overlay.img \
  --authv3-signer box/software-authv3/authv3-sign-armv7-unknown-linux-musleabihf
```

Transfer the image into `/tmp` on the box and use `ocbm-overlay write /tmp/bench-overlay.img <sha256>` with the printed image SHA-256, following the [overlay deploy procedure](../../docs/ops/00_BUILD_AND_DEPLOY.md). Reboot and verify that `/opt/ocbm/bin/authv3-sign` was restored with mode `0700`. The image contains the embedded key. Keep it private, remove temporary copies after deployment, and include the signer again when replacing the overlay. The overlay procedure above is specific to mainline CCPA. A C2Air cross-build target alone does not establish an equivalent installation procedure.

In the macOS host select **Settings → Adapter → MFi Authentication → Use AuthV3 test signer**, save, and reconnect. Hardware MFi is the default. The host checks the box capability before selecting the binary for that subscription. The signer is available to `CH_MFI` and the projection daemons as described in the [MFi source documentation](../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md).

In `gm_ccpa`, select **Adapter & logs → Use adapter AuthV3 test signer** and
choose **Restart Session**. The app uses the signer installed on the box over
`CH_MFI`. The standalone Android builds are separate bench tools. See the
[GM app guide](../../host/gm_ccpa/README.md#adapter-mfi-source).

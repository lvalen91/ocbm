#!/bin/sh
set -eu
umask 077

usage() {
    cat <<'USAGE'
Usage: ./build-rust-signer.sh [TARGET] [--certificate FILE.p7b --key FILE.pk8]
  native       Current host, preserves ./authv3-sign (default)
  arm          Apple Silicon macOS
  x86_64       x86-64 Linux (musl)
  mac-x86_64   Intel macOS
  android-x86_64   Android x86-64
  android-arm64    Android arm64-v8a
  risc         C2Air V821, 32-bit RISC-V Linux (musl)
  imx          CCPA i.MX6UL, ARMv7 hard-float Linux (musl)

Explicit targets write ./authv3-sign-<target-triple>.
The default inputs are certificate.p7b and identity.pk8 beside this script.
The build requires OpenSSL and embeds the selected certificate and private key.
Android uses API 32 by default (override with ANDROID_API_LEVEL).
Set ANDROID_NDK_HOME to the NDK installation to override SDK discovery.
USAGE
}

selected_target=native
case "${1:-native}" in
    -h|--help) usage; exit 0 ;;
    --certificate|--key) ;;
    *) if [ "$#" -gt 0 ]; then selected_target=$1; shift; fi ;;
esac
while [ "$#" -gt 0 ]; do
    case "$1" in
        --certificate) variable=AUTHV3_CERTIFICATE ;;
        --key) variable=AUTHV3_PRIVATE_KEY ;;
        *) usage >&2; exit 2 ;;
    esac
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        usage >&2
        exit 2
    fi
    case "$2" in
        /*) export "$variable=$2" ;;
        *) export "$variable=$PWD/$2" ;;
    esac
    shift 2
done
cd "$(dirname "$0")"

case "$selected_target" in
    native) target=; method=native ;;
    arm|arm64|aarch64-apple-darwin) target=aarch64-apple-darwin; method=cargo ;;
    x86_64|x86_64-unknown-linux-musl) target=x86_64-unknown-linux-musl; method=zig ;;
    mac-x86_64|x86_64-apple-darwin) target=x86_64-apple-darwin; method=cargo ;;
    android-x86_64|x86_64-linux-android) target=x86_64-linux-android; method=android ;;
    android-arm64|aarch64-linux-android) target=aarch64-linux-android; method=android ;;
    risc|riscv32|c2air|riscv32gc-unknown-linux-musl)
        target=riscv32gc-unknown-linux-musl; method=riscv32 ;;
    imx|imux|iMux|imx6ul|ccpa|armv7-unknown-linux-musleabihf)
        target=armv7-unknown-linux-musleabihf; method=zig ;;
    *) usage >&2; exit 2 ;;
esac

build() {
    if [ -x "$HOME/.Codex/bin/bt" ]; then
        "$HOME/.Codex/bin/bt" "$@"
    else
        log=$(mktemp)
        if "$@" >"$log" 2>&1; then
            rm -f "$log"
        else
            status=$?
            tail -50 "$log" >&2
            rm -f "$log"
            exit "$status"
        fi
    fi
}

manifest=rust-signer/Cargo.toml
target_dir=${CARGO_TARGET_DIR:-"$PWD/rust-signer/target"}
export CARGO_TARGET_DIR="$target_dir"

case "$method" in
    native)
        build cargo build --locked --release --manifest-path "$manifest"
        install -m 700 "$target_dir/release/authv3-sign" ./authv3-sign
        exit 0
        ;;
    cargo)
        build rustup run stable cargo build --locked --release --manifest-path "$manifest" --target "$target"
        ;;
    android)
        api=${ANDROID_API_LEVEL:-32}
        case "$api" in
            *[!0-9]*) echo "ANDROID_API_LEVEL must be a numeric Android API level" >&2; exit 2 ;;
        esac
        case "$(uname -s)" in
            Darwin) sdk_default="$HOME/Library/Android/sdk" ;;
            *) sdk_default="$HOME/Android/Sdk" ;;
        esac
        sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-"$sdk_default"}}
        ndk=${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-"$sdk/ndk/30.0.15729638"}}
        linker=
        for candidate in "$ndk"/toolchains/llvm/prebuilt/*/bin/"$target$api-clang"; do
            if [ -x "$candidate" ]; then linker="$candidate"; break; fi
        done
        if [ -z "$linker" ]; then
            echo "Android NDK linker $target$api-clang not found in $ndk; set ANDROID_NDK_HOME and check ANDROID_API_LEVEL" >&2
            exit 2
        fi
        cargo_target=$(printf '%s' "$target" | tr 'a-z-' 'A-Z_')
        export "CARGO_TARGET_${cargo_target}_LINKER=$linker"
        build rustup run stable cargo build --locked --release --manifest-path "$manifest" --target "$target"
        ;;
    zig)
        build rustup run stable cargo zigbuild --locked --release --manifest-path "$manifest" --target "$target"
        ;;
    riscv32)
        # Rust ships no prebuilt std for the C2Air's 32-bit RISC-V target.
        linker_dir=$(mktemp -d)
        trap 'rm -f "$linker_dir/zigcc"; rmdir "$linker_dir"' EXIT
        cat > "$linker_dir/zigcc" <<'LINKER'
#!/bin/sh
exec zig cc -target riscv32-linux-musl -Wno-unused-command-line-argument -Wno-ignored-optimization-argument "$@"
LINKER
        chmod +x "$linker_dir/zigcc"
        export CARGO_TARGET_RISCV32GC_UNKNOWN_LINUX_MUSL_LINKER="$linker_dir/zigcc"
        export CARGO_TARGET_RISCV32GC_UNKNOWN_LINUX_MUSL_RUSTFLAGS="--cfg libc_unstable_musl_v1_2_3"
        build rustup run nightly cargo build -Z build-std=std,panic_abort --locked --release --manifest-path "$manifest" --target "$target"
        ;;
esac
install -m 700 "$target_dir/$target/release/authv3-sign" "./authv3-sign-$target"

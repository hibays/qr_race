#!/usr/bin/env bash
# Build the macOS desktop app. Requires Xcode command line tools and Flutter macOS.
# Intel/x86_64 is no longer shipped (deprecated by Flutter and Apple); only
# Apple Silicon (arm64) is produced.
# Usage: build_macos.sh [arm64]  (default: arm64)
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gui="$root/crates/qr_race_gui"
target_arch="${1:-arm64}"
case "$target_arch" in
    arm64) ;;
    *) echo "macOS x86_64 is no longer supported; use arm64" >&2; exit 2 ;;
esac
# Tagged CI releases override this with the tag version (v0.1.0 -> 0.1.0).
version="${QR_RACE_VERSION:-$(sed -n 's/^version:[[:space:]]*//p' "$gui/pubspec.yaml" | head -1 | cut -d+ -f1)}"
version="${version#v}"
dist="$root/dist/macos"
mkdir -p "$dist"

cargo build --release --locked -p qr_race_ffi -p qr_race_server
(cd "$gui" && flutter pub get && flutter build macos --release)

app="$gui/build/macos/Build/Products/Release/qr_race_gui.app"
[[ -d "$app" ]] || { echo "Flutter macOS app not found: $app" >&2; exit 1; }
cp "$root/target/release/libqr_race_ffi.dylib" "$app/Contents/Frameworks/"
cp "$root/target/release/qr_race_server" "$app/Contents/MacOS/"
ort="$root/.refs/ort129-root/lib/libonnxruntime.dylib"
[[ -f "$ort" ]] || { echo "missing $ort; run scripts/ci_fetch_ort.sh osx-arm64" >&2; exit 1; }
cp "$ort" "$app/Contents/Frameworks/"

# ort loads libonnxruntime.dylib dynamically; make it discoverable from the
# embedded FFI library and the app binary.
for binary in "$app/Contents/MacOS/qr_race_gui" "$app/Contents/Frameworks/libqr_race_ffi.dylib"; do
    [[ -f "$binary" ]] || continue
    install_name_tool -add_rpath @executable_path/../Frameworks "$binary" 2>/dev/null || true
done

artifact="$dist/qr_race-$version-macos-$target_arch.zip"
ditto -c -k --keepParent "$app" "$artifact"
echo "macOS artifact: $artifact"

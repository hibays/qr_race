#!/usr/bin/env bash
# Build an unsigned arm64 iOS app and bundle the Rust FFI + ONNX Runtime
# dylibs. No signing assets live in the repo, so the archive must be re-signed
# by whoever installs it. macOS x86_64 is intentionally not targeted.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gui="$root/crates/qr_race_gui"
dist="$root/dist/ios"
# Tagged CI releases override this with the tag version (v0.1.0 -> 0.1.0).
version="${QR_RACE_VERSION:-$(sed -n 's/^version:[[:space:]]*//p' "$gui/pubspec.yaml" | head -1 | cut -d+ -f1)}"
version="${version#v}"
mkdir -p "$dist"

rustup target add aarch64-apple-ios

echo "[1/3] Building Rust FFI for aarch64-apple-ios..."
# Desktop camera capture is not available on iOS; the scanner uses the
# platform camera path and the shared QR decoder.
cargo build --release --locked --target aarch64-apple-ios \
    -p qr_race_ffi --no-default-features

echo "[2/3] Building Flutter iOS app (no codesign)..."
(
    cd "$gui"
    flutter pub get
    flutter build ios --release --no-codesign
)

app="$gui/build/ios/iphoneos/Runner.app"
if [[ ! -d "$app" ]]; then
    app="$(find "$gui/build/ios" -type d -name Runner.app -print -quit 2>/dev/null || true)"
fi
[[ -d "$app" ]] || { echo "Flutter iOS app not found under $gui/build/ios" >&2; exit 1; }

echo "[3/3] Bundling native libraries..."
ffi="$root/target/aarch64-apple-ios/release/libqr_race_ffi.dylib"
ort="$root/.refs/ort129-root/lib/libonnxruntime.dylib"
[[ -f "$ffi" ]] || { echo "missing $ffi" >&2; exit 1; }
[[ -f "$ort" ]] || { echo "missing $ort (run ci_fetch_ort.sh osx-arm64)" >&2; exit 1; }

# ffi_library.dart resolves the library next to the executable, i.e. the app
# bundle root on iOS.
cp -f "$ffi" "$app/libqr_race_ffi.dylib"
cp -f "$ort" "$app/libonnxruntime.dylib"

install_name_tool -id @rpath/libqr_race_ffi.dylib "$app/libqr_race_ffi.dylib"
for binary in "$app/Runner" "$app/libqr_race_ffi.dylib" "$app/libonnxruntime.dylib"; do
    [[ -f "$binary" ]] || continue
    install_name_tool -add_rpath @executable_path "$binary" 2>/dev/null || true
done
# Ad-hoc sign so the embedded dylibs can be loaded; replace with a real
# development/distribution identity when sideloading.
codesign --force --sign - --deep "$app" || echo "ad-hoc codesign skipped; archive remains unsigned"

zip="$dist/qr_race-$version-ios-arm64-unsigned.zip"
ditto -c -k --keepParent "$app" "$zip"
echo "iOS artifact: $zip"

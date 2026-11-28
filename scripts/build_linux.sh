#!/usr/bin/env bash
# Build the Linux desktop app for x64 or ARM64. Run from any directory.
# Usage: build_linux.sh [x64|arm64]  (default: x64)
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gui="$root/crates/qr_race_gui"
target_arch="${1:-x64}"
case "$target_arch" in
    x64|arm64) ;;
    *) echo "usage: build_linux.sh [x64|arm64]" >&2; exit 2 ;;
esac
# Tagged CI releases override this with the tag version (v0.1.0 -> 0.1.0).
version="${QR_RACE_VERSION:-$(sed -n 's/^version:[[:space:]]*//p' "$gui/pubspec.yaml" | head -1 | cut -d+ -f1)}"
version="${version#v}"
dist="$root/dist/linux"
mkdir -p "$dist"

cargo build --release --locked -p qr_race_ffi -p qr_race_server
(cd "$gui" && flutter pub get && flutter build linux --release)

bundle="$gui/build/linux/$target_arch/release/bundle"
[[ -d "$bundle" ]] || { echo "Flutter bundle not found: $bundle" >&2; exit 1; }
cp "$root/target/release/libqr_race_ffi.so" "$bundle/"
cp "$root/target/release/qr_race_server" "$bundle/"
ort="$root/.refs/ort129-root/lib/libonnxruntime.so"
[[ -f "$ort" ]] || { echo "missing $ort; run scripts/ci_fetch_ort.sh linux-$target_arch" >&2; exit 1; }
cp "$ort" "$bundle/"
providers="$root/.refs/ort129-root/lib/libonnxruntime_providers_shared.so"
[[ -f "$providers" ]] && cp "$providers" "$bundle/" || true

artifact="$dist/qr_race-$version-linux-$target_arch.tar.gz"
tar -C "$bundle" -czf "$artifact" .
echo "Linux artifact: $artifact"

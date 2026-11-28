#!/usr/bin/env bash
# CI equivalent of build_web.ps1 + build_lele_wasm.ps1.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gui="$root/crates/qr_race_gui"
dist="$root/dist/web"
# Tagged CI releases override this with the tag version (v0.1.0 -> 0.1.0).
version="${QR_RACE_VERSION:-$(sed -n 's/^version:[[:space:]]*//p' "$gui/pubspec.yaml" | head -1 | cut -d+ -f1)}"
version="${version#v}"
mkdir -p "$dist"

rustup target add wasm32-unknown-unknown

# wasm-bindgen's CLI schema must match the crate version in Cargo.lock exactly.
required="$(sed -n '/^name = "wasm-bindgen"$/,/^$/ s/^version = "\(.*\)"/\1/p' "$root/Cargo.lock" | head -1)"
[[ -n "$required" ]] || { echo "wasm-bindgen not found in Cargo.lock" >&2; exit 1; }
installed=""
if command -v wasm-bindgen >/dev/null 2>&1; then
    installed="$(wasm-bindgen --version | awk '{print $2}')"
fi
if [[ "$installed" != "$required" ]]; then
    echo "Installing wasm-bindgen-cli $required (found: ${installed:-none})..."
    cargo install wasm-bindgen-cli --version "$required" --locked --force
fi

echo "[1/2] Building lele WASM detector..."
cargo build --locked --release -p qr_race_detect_lele \
    --target wasm32-unknown-unknown --features wasm
out="$gui/web/scan/lele"
mkdir -p "$out"
wasm-bindgen --target web --out-dir "$out" --no-typescript \
    "$root/target/wasm32-unknown-unknown/release/qr_race_detect_lele.wasm"

echo "[2/2] Building Flutter web bundle..."
(
    cd "$gui"
    flutter pub get
    flutter build web --release
)

zip="$dist/qr_race-$version-web.zip"
rm -f "$zip"
(cd "$gui/build/web" && zip -rq "$zip" .)
echo "Web artifact: $zip"

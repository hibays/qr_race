# Build the lele WASM detector used by web/scan/camera_scan.js.
# Pitfall: wasm-bindgen's CLI schema must EXACTLY match the crate version in
# Cargo.lock. `cargo update` bumps the crate but leaves the installed CLI behind,
# producing "it looks like the Rust project used to create this Wasm file was
# linked against version of wasm-bindgen that uses a different bindgen format".
# Align the CLI automatically so this script stays safe after any dependency bump.
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$out = Join-Path $root "crates/qr_race_gui/web/scan/lele"

$lock = Get-Content (Join-Path $root "Cargo.lock") -Raw
$required = [regex]::Match($lock, '(?m)^name = "wasm-bindgen"\r?\nversion = "([^"]+)"').Groups[1].Value
if (-not $required) { throw "wasm-bindgen not found in Cargo.lock" }

$cliRaw = & wasm-bindgen --version 2>$null
$cli = if ($cliRaw -match '(\d+\.\d+\.\d+)') { $Matches[1] } else { '' }
if ($cli -ne $required) {
    Write-Host "  wasm-bindgen CLI $cli != crate $required; installing matching CLI" -ForegroundColor Yellow
    & cargo install wasm-bindgen-cli --version $required --force
    if ($LASTEXITCODE -ne 0) { throw "failed to install wasm-bindgen-cli $required" }
}

cargo build -p qr_race_detect_lele --target wasm32-unknown-unknown --features wasm --release
if ($LASTEXITCODE -ne 0) { throw "qr_race_detect_lele wasm build failed" }
New-Item -ItemType Directory $out -Force | Out-Null
wasm-bindgen --target web --out-dir $out --no-typescript `
    (Join-Path $root "target/wasm32-unknown-unknown/release/qr_race_detect_lele.wasm")
if ($LASTEXITCODE -ne 0) { throw "wasm-bindgen failed" }
Write-Host "lele wasm -> $out"

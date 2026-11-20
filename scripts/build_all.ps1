# Build every artifact this Windows host can produce.
# Linux/macOS use the shell scripts in this directory.
#
# Known environment pitfalls are handled inside the child scripts, not here:
#  * build_android.ps1  - reuses a cached Gradle distribution when the wrapper
#                         download hits the proxy PKIX error; the Maven mirrors
#                         in android/{settings,build}.gradle.kts cover the
#                         unreachable dl.google.com.
#  * build_windows.ps1  - clears a stale CMake compiler cache left behind by an
#                         MSVC toolset upgrade.
#  * build_web.ps1      - build_lele_wasm.ps1 aligns the wasm-bindgen CLI with
#                         the crate version pinned in Cargo.lock.
# Run with -SkipAndroid / -SkipWindows / -SkipWeb to build a subset.
param(
    [switch]$SkipAndroid,
    [switch]$SkipWindows,
    [switch]$SkipWeb
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot

if (-not $SkipAndroid) {
    & (Join-Path $PSScriptRoot "build_android.ps1")
    if ($LASTEXITCODE -ne 0) { throw "Android packaging failed" }
}
if (-not $SkipWindows) {
    & (Join-Path $PSScriptRoot "build_windows.ps1")
    if ($LASTEXITCODE -ne 0) { throw "Windows packaging failed" }
}
if (-not $SkipWeb) {
    & (Join-Path $PSScriptRoot "build_web.ps1")
    if ($LASTEXITCODE -ne 0) { throw "Web packaging failed" }
}
Write-Host "Artifacts under $root\dist" -ForegroundColor Cyan

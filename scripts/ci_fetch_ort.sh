#!/usr/bin/env bash
# Fetch the ONNX Runtime native library from the same NuGet package this repo
# already uses locally (GitHub release assets for ORT 1.29 are no longer hosted).
# Usage: ci_fetch_ort.sh <win-x64|win-arm64|linux-x64|linux-arm64|osx-arm64>
set -euo pipefail

rid="${1:?usage: ci_fetch_ort.sh <rid>}"
version="${ORT_VERSION:-1.29.0}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cache="$root/.refs/downloads"
extract="$cache/ort-nuget-$version"
mkdir -p "$cache" "$extract"

nupkg="$cache/Microsoft.ML.OnnxRuntime.$version.nupkg"
if [[ ! -s "$nupkg" ]]; then
    echo "Fetching ONNX Runtime $version NuGet package..."
    curl -fsSL "https://www.nuget.org/api/v2/package/Microsoft.ML.OnnxRuntime/$version" -o "$nupkg"
fi

if [[ ! -f "$extract/build/native/include/onnxruntime_c_api.h" ]]; then
    rm -rf "$extract"
    mkdir -p "$extract"
    # A .nupkg is a ZIP. GNU tar (Linux runners) cannot read it; bsdtar
    # (Windows/macOS) can, so prefer unzip and fall back to tar.
    if command -v unzip >/dev/null 2>&1; then
        unzip -oq "$nupkg" -d "$extract"
    else
        tar -xf "$nupkg" -C "$extract"
    fi
fi

libdir="$root/.refs/ort129-root/lib"
mkdir -p "$libdir"

case "$rid" in
    win-*)
        src="$extract/runtimes/$rid/native/onnxruntime.dll"
        dst="$libdir/onnxruntime.dll"
        cp "$extract/runtimes/$rid/native/onnxruntime.lib" "$libdir/" 2>/dev/null || true
        cp "$extract/runtimes/$rid/native/onnxruntime_providers_shared.dll" "$libdir/" 2>/dev/null || true
        ;;
    linux-*)
        src="$extract/runtimes/$rid/native/libonnxruntime.so"
        dst="$libdir/libonnxruntime.so"
        cp "$extract/runtimes/$rid/native/libonnxruntime_providers_shared.so" "$libdir/" 2>/dev/null || true
        ;;
    osx-*)
        src="$extract/runtimes/$rid/native/libonnxruntime.dylib"
        dst="$libdir/libonnxruntime.dylib"
        ;;
    *)
        echo "unknown RID: $rid" >&2
        exit 2
        ;;
esac

[[ -f "$src" ]] || { echo "missing ONNX Runtime library: $src" >&2; exit 1; }
cp -f "$src" "$dst"
echo "ONNX Runtime ready: $dst"

if [[ -n "${GITHUB_ENV:-}" ]]; then
    echo "ORT_DYLIB_PATH=$dst" >> "$GITHUB_ENV"
fi
